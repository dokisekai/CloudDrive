import Foundation
import CloudDriveContracts
import CloudDrivePersistence

extension OfflineSyncQueue {
    public func claimItem(id: String, expected: SyncQueueItem? = nil) throws -> SyncQueueItem? {
        try checkMigrationIfNeeded()
        return try conn.withTransaction {
            if let expected {
                let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
                guard expected.id == id, let actual = try selectItem(id: id),
                      try encoder.encode(actual.operation) == encoder.encode(expected.operation),
                      actual.vaultId == expected.vaultId, actual.sourceStableId == expected.sourceStableId,
                      actual.expectedETag == expected.expectedETag, actual.acceptedSize == expected.acceptedSize,
                      actual.acceptedModifiedAt == expected.acceptedModifiedAt else { return nil }
            }
            let now = Date().timeIntervalSince1970
            let updateSQL = "UPDATE sync_queue SET started_at = ? WHERE id = ? AND started_at IS NULL AND dependency_count = 0 AND create_acceptance_ready = 1 AND COALESCE(blocked_by_conflict, 0) = 0 AND COALESCE(is_auth_failure, 0) = 0 AND COALESCE(is_permanent_failure, 0) = 0 AND (next_attempt_at IS NULL OR next_attempt_at <= ?) AND id NOT IN (SELECT legacy_item_id FROM sync_relocation_gates WHERE legacy_item_id IS NOT NULL);"
            let updateStmt = try SQLiteStatement(db: try conn.getHandle(), sql: updateSQL)
            updateStmt.bindDouble(now, at: 1)
            updateStmt.bindText(id, at: 2)
            updateStmt.bindDouble(now, at: 3)
            let updateCode = updateStmt.step()
            guard updateCode == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot claim sync operation (SQLite \(updateCode))") }
            guard SQLiteConnection.changesCount(on: try conn.getHandle()) == 1 else { return nil }
            guard let item = try selectItem(id: id) else { return nil }

            // Pre-upgrade rows have no acceptance snapshot. Only the successful
            // first-claim CAS above authorizes deriving one, and the sole source is
            // the operation's immutable payload — never current path-key metadata.
            // Rows already claimed without a snapshot remain fail-closed.
            if item.acceptedSize == nil || item.acceptedModifiedAt == nil,
               let snapshot = try payloadSnapshot(for: item.operation) {
                let snapshotStmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
                    UPDATE sync_queue SET accepted_size = ?, accepted_modified_at = ?
                    WHERE id = ? AND started_at = ?;
                    """)
                snapshotStmt.bindInt64(snapshot.size, at: 1)
                snapshotStmt.bindDouble(snapshot.modifiedAt.timeIntervalSince1970, at: 2)
                snapshotStmt.bindText(id, at: 3)
                snapshotStmt.bindDouble(now, at: 4)
                guard snapshotStmt.step() == SQLiteStatement.doneCode,
                      SQLiteConnection.changesCount(on: try conn.getHandle()) == 1 else {
                    throw SyncError.operationFailed("Cannot persist first-claim upload snapshot")
                }
                return try selectItem(id: id)
            }
            return item
        }
    }

    /// Legacy live upload proof by exact queue identity and immutable accepted
    /// generation. A started row alone is not proof that network IO is active.
    func matchesActiveUpload(operationId: String, vaultId: String, stableId: String, metadata: FileMetadata) throws -> Bool {
        try checkMigrationIfNeeded()
        guard let item = try selectItem(id: operationId), item.startedAt != nil,
              item.vaultId == vaultId, item.sourceStableId == stableId,
              item.operation.fileId == metadata.fileId, let size = item.acceptedSize,
              let modifiedAt = item.acceptedModifiedAt, size == metadata.size,
              modifiedAt == metadata.localModifiedAt else { return false }
        switch item.operation {
        case .upload(_, let path, _), .encryptedUpload(_, _, _, let path, _):
            return metadata.localPath == path
        default:
            return false
        }
    }

    private func selectItem(id: String) throws -> SyncQueueItem? {
        let selectSQL = """
        SELECT id, vault_id, file_id, operation_json, retry_count, last_error,
               created_at, started_at, next_attempt_at, blocked_by_conflict,
               is_auth_failure, is_permanent_failure, expected_etag, source_stable_id,
               accepted_size, accepted_modified_at
        FROM sync_queue WHERE id = ? LIMIT 1;
        """
        let selectStmt = try SQLiteStatement(db: try conn.getHandle(), sql: selectSQL)
        selectStmt.bindText(id, at: 1)
        let code = selectStmt.step()
        if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode, let item = parseItem(stmt: selectStmt) else {
            throw SyncError.operationFailed("Cannot read claimed sync operation (SQLite \(code))")
        }
        return item
    }

    private func payloadSnapshot(for operation: SyncOperation) throws -> (size: Int64, modifiedAt: Date)? {
        let localPath: String
        switch operation {
        case .upload(_, let path, _), .encryptedUpload(_, _, _, let path, _):
            localPath = path
        default:
            return nil
        }
        guard let attributes = try? FileManager.default.attributesOfItem(atPath: localPath),
              let size = (attributes[.size] as? NSNumber)?.int64Value, size >= 0,
              let modifiedAt = attributes[.modificationDate] as? Date else {
            // The worker's pre-network accepted-snapshot validation remains
            // fail-closed. Claiming itself stays compatible with journal fixtures
            // and unavailable payloads; neither case can reach a remote PUT.
            return nil
        }
        return (size, modifiedAt)
    }

    private func requiresRemoteOutcomeProof(_ operation: SyncOperation) -> Bool {
        switch operation {
        case .upload, .encryptedUpload, .delete, .deleteItem: return true
        default: return false
        }
    }

    public func resetAbandonedItems(olderThan interval: TimeInterval = 60.0) throws {
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            let threshold = Date().addingTimeInterval(-interval)
            // An interrupted upload has no durable evidence about whether the
            // request reached storage. Only idempotent non-upload operations may
            // be reset blindly; confirmed receipts remain protected as well.
            let candidates = try allItemsPersistent().filter {
                guard let startedAt = $0.startedAt else { return false }
                return startedAt < threshold && !requiresRemoteOutcomeProof($0.operation)
            }
            for item in candidates {
                if try hasProtectedCompletion(operationId: item.id) { continue }
                let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
                    UPDATE sync_queue SET started_at = NULL
                    WHERE id = ? AND started_at IS NOT NULL;
                    """)
                stmt.bindText(item.id, at: 1)
                let code = stmt.step()
                guard code == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist sync lease state (SQLite \(code))") }
            }
        }
    }

    public func resetStartedAt(id: String) throws {
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            guard let item = try allItemsPersistent().first(where: { $0.id == id }),
                  !requiresRemoteOutcomeProof(item.operation),
                  try !hasProtectedCompletion(operationId: id) else { return }
            let sql = "UPDATE sync_queue SET started_at = NULL WHERE id = ?;"
            let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
            stmt.bindText(id, at: 1)
            let code = stmt.step()
            guard code == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist sync lease state (SQLite \(code))") }
        }
    }

    /// 动态刷新长耗时任务的心跳时间，防止超大文件上传中途被误判为假死
    public func touchStartedAt(id: String) throws {
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            let now = Date().timeIntervalSince1970
            let sql = "UPDATE sync_queue SET started_at = ? WHERE id = ?;"
            let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
            stmt.bindDouble(now, at: 1)
            stmt.bindText(id, at: 2)
            let code = stmt.step()
            guard code == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist sync lease state (SQLite \(code))") }
        }
    }

    func acquireConsumerLease() throws -> SyncFileLease? {
        try SyncFileLease(url: dbURL.appendingPathExtension("consumer.lock"), nonBlocking: true)
    }
}
