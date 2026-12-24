import Foundation
import CloudDriveContracts
import CloudDrivePersistence

extension OfflineSyncQueue {
    public func removeItem(id: String) {
        do {
            try checkMigrationIfNeeded()
            try conn.withTransaction {
                // Manual cancellation cannot retire a receipt, a scheduler gate or
                // the independently identified legacy half of a WAL operation.
                guard try !hasProtectedCompletion(operationId: id),
                      try walOperationId(forLegacyItem: id) == nil,
                      try relocationGateIDs(legacyItemId: id, walOperationId: nil).isEmpty else { return }
                let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
                    SELECT 1 FROM sync_queue WHERE id = ? AND started_at IS NULL
                      AND create_acceptance_ready = 1 AND create_acceptance_id IS NULL;
                    """)
                stmt.bindText(id, at: 1)
                guard try hasRow(stmt) else { return }
                try removeUnstartedItemsPersistent(ids: [id])
            }
        } catch { log(error) }
    }

    /// Gated create acceptance mirrors are owned by their pending journal until
    /// both tracks activate; a generic cleanup/cancel must never remove them out
    /// from under crash recovery. Only the acceptance itself retires that row.
    private static let gatedCreateGuard = "NOT (create_acceptance_id IS NOT NULL AND create_acceptance_ready = 0)"

    /// Cleanup never carries a path-key revision to another operation.
    public func removeItemsPersistent(ids: [String]) throws {
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            for id in ids {
                let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: "DELETE FROM sync_queue WHERE id = ? AND \(Self.gatedCreateGuard);")
                stmt.bindText(id, at: 1)
                guard stmt.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot remove sync operation") }
            }
        }
    }

    private func completionQueueItem(_ id: String) throws -> SyncQueueItem? {
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
            SELECT id,vault_id,file_id,operation_json,retry_count,last_error,created_at,started_at,next_attempt_at,blocked_by_conflict,is_auth_failure,is_permanent_failure,expected_etag,source_stable_id,accepted_size,accepted_modified_at FROM sync_queue WHERE id=?;
            """)
        stmt.bindText(id, at: 1)
        guard try hasRow(stmt) else { return nil }
        guard let item = parseItem(stmt: stmt) else { throw SyncError.operationFailed("Cannot decode exact completion row") }
        return item
    }

    private func completionEdgeSuccessors(_ id: String) throws -> [SyncQueueItem] {
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: "SELECT item_id FROM sync_queue_dependency_edges WHERE predecessor_id=?;")
        stmt.bindText(id, at: 1)
        var ids: [String] = []
        while try hasRow(stmt) { ids.append(stmt.columnText(at: 0)) }
        return try ids.compactMap { try completionQueueItem($0) }
    }

    private func sameAcceptedIdentity(_ lhs: SyncQueueItem, _ rhs: SyncQueueItem) -> Bool {
        guard let stable = lhs.sourceStableId, !stable.isEmpty, let nextStable = rhs.sourceStableId, !nextStable.isEmpty else { return false }
        return stable == nextStable && lhs.vaultId == rhs.vaultId
    }

    private func carriesFileRevision(_ op: SyncOperation) -> Bool {
        switch op { case .upload, .encryptedUpload, .move: return true; default: return false }
    }
    private func receivesFileRevision(_ op: SyncOperation) -> Bool {
        switch op { case .upload, .encryptedUpload, .move, .delete, .deleteItem: return true; default: return false }
    }

    private func carryRevision(_ tag: String?, from predecessor: SyncQueueItem, into successors: [SyncQueueItem], cancelling: Bool = false) throws {
        guard carriesFileRevision(predecessor.operation) else { return }
        for successor in successors where receivesFileRevision(successor.operation) {
            guard sameAcceptedIdentity(predecessor, successor) else {
                // A different identified object owns its own baseline. Unknown
                // ownership on the actual same-file edge cannot authorize a write
                // with the prior revision; leave the successor protected for review.
                // Explicit deletes already retain their acceptance-time revision;
                // historically they do not have a live stable identity after retirement.
                switch successor.operation { case .delete, .deleteItem: continue; default: break }
                if predecessor.operation.fileId == successor.operation.fileId,
                   predecessor.sourceStableId == nil || successor.sourceStableId == nil || predecessor.sourceStableId == "" || successor.sourceStableId == "" {
                    let hold = try SQLiteStatement(db: try conn.getHandle(), sql: "UPDATE sync_queue SET is_permanent_failure=1,last_error=? WHERE id=? AND started_at IS NULL;")
                    hold.bindText("Unverified revision predecessor identity; retained for review", at: 1)
                    hold.bindText(successor.id, at: 2)
                    guard hold.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot retain ambiguous revision successor") }
                }
                continue
            }
            // A successful write without a strong revision cannot authorize
            // an overwrite or turn the next local save into an unverified create.
            if !cancelling && ContentRevision.canonicalStrongETag(tag) == nil {
                let hold = try SQLiteStatement(db: try conn.getHandle(), sql: "UPDATE sync_queue SET is_permanent_failure=1,last_error=? WHERE id=? AND started_at IS NULL;")
                hold.bindText("Confirmed predecessor has no strong revision; retained for review", at: 1); hold.bindText(successor.id, at: 2)
                guard hold.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot retain unverified revision successor") }
                continue
            }
            // A successor already submitted is not mutable, even with valid ID.
            guard successor.startedAt == nil else { throw SyncError.operationFailed("Revision successor was already claimed") }
            let update = try SQLiteStatement(db: try conn.getHandle(), sql: "UPDATE sync_queue SET expected_etag=? WHERE id=? AND started_at IS NULL AND source_stable_id=?;")
            update.bindOptionalText(tag, at: 1); update.bindText(successor.id, at: 2); update.bindText(successor.sourceStableId!, at: 3)
            guard update.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: try conn.getHandle()) == 1 else { throw SyncError.operationFailed("Cannot carry confirmed revision to exact successor") }
        }
    }

    /// Cancellation carries only the already-known base on exact same-identity
    /// edges, preserving transitive ordering through the deletion trigger.
    @discardableResult
    public func removeUnstartedItemsPersistent(ids: [String]) throws -> Set<String> {
        try checkMigrationIfNeeded()
        return try conn.withTransaction {
            var removed = Set<String>()
            for id in ids {
                let select = try SQLiteStatement(db: try conn.getHandle(), sql: "SELECT 1 FROM sync_queue WHERE id=? AND started_at IS NULL AND \(Self.gatedCreateGuard);")
                select.bindText(id, at: 1)
                if try hasRow(select), let old = try completionQueueItem(id) {
                    try carryRevision(old.expectedETag, from: old, into: completionEdgeSuccessors(id), cancelling: true)
                }
                let statement = try SQLiteStatement(db: try conn.getHandle(), sql: "DELETE FROM sync_queue WHERE id=? AND started_at IS NULL AND \(Self.gatedCreateGuard);")
                statement.bindText(id, at: 1)
                guard statement.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot cancel unstarted sync operation") }
                if SQLiteConnection.changesCount(on: try conn.getHandle()) == 1 { removed.insert(id) }
            }
            return removed
        }
    }

    private func hasCompletionSuccessor(fileId: String) throws -> Bool {
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: "SELECT 1 FROM sync_queue WHERE file_id=? LIMIT 1;")
        stmt.bindText(fileId, at: 1)
        return try hasRow(stmt)
    }

    func completeItem(id: String, fileId: String, etag: String?, replacement: VirtualFileItem? = nil, receiptItem: SyncQueueItem? = nil) throws -> Bool {
        try checkMigrationIfNeeded()
        return try conn.withTransaction {
            let effectiveId = replacement?.id ?? fileId
            guard let predecessor = try completionQueueItem(id) else {
                // Missing predecessor row also means its exact dependency edges
                // are gone. Recovery must not guess a successor from a path key.
                let hasSuccessor = try hasCompletionSuccessor(fileId: effectiveId)
                if hasSuccessor { log(SyncError.operationFailed("Completion predecessor missing; no revision was handed off")) }
                return hasSuccessor
            }
            if let receiptItem {
                guard predecessor.operation.fileId == receiptItem.operation.fileId,
                      predecessor.sourceStableId == receiptItem.sourceStableId,
                      predecessor.vaultId == receiptItem.vaultId else { throw SyncError.operationFailed("Completion receipt no longer names the exact queue row") }
            }
            let edges = try completionEdgeSuccessors(id)
            // A S→M reconciliation may report the source key reused; the caller
            // then supplies M as fileId, deliberately prohibiting old-S bulk rewrite.
            if effectiveId != fileId, let replacement, fileId == predecessor.operation.fileId {
                let sameOwner = try itemsForFilesPersistent(fileIds: [fileId], excludeId: id).filter { sameAcceptedIdentity(predecessor, $0) }
                let rewritten = sameOwner.map { item -> SyncQueueItem in
                    var changed = item
                    changed.operation = Self.rewrite(item.operation, oldId: fileId, newId: effectiveId, remotePath: replacement.remotePath ?? effectiveId, name: replacement.name, parentId: replacement.parentId)
                    return changed
                }
                try persistBatchItems(rewritten, affectedFileIds: [fileId, effectiveId])
            }
            try carryRevision(etag, from: predecessor, into: edges)
            let del = try SQLiteStatement(db: try conn.getHandle(), sql: "DELETE FROM sync_queue WHERE id=?;")
            del.bindText(id, at: 1)
            guard del.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot complete sync operation") }
            return try hasCompletionSuccessor(fileId: effectiveId)
        }
    }

    public func updateItem(id: String, retryCount: Int, lastError: String?) {
        do {
            try checkMigrationIfNeeded()
            try conn.withTransaction {
                let sql = "UPDATE sync_queue SET retry_count = ?, last_error = ? WHERE id = ?;"
                let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
                stmt.bindInt64(Int64(retryCount), at: 1)
                stmt.bindOptionalText(lastError, at: 2)
                stmt.bindText(id, at: 3)
                guard stmt.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist sync operation state") }
            }
        } catch { log(error) }
    }

    public func recordFailure(
        id: String,
        message: String,
        conflict: Bool,
        nextAttemptAt: Date?,
        isAuthFailure: Bool = false,
        isPermanentFailure: Bool = false
    ) throws {
        try checkMigrationIfNeeded()
        if try hasProtectedCompletion(operationId: id) { return }
        try conn.withTransaction {
            // Recheck beside the write so a just-confirmed operation cannot be
            // converted into a retry/conflict after its remote success.
            if try hasProtectedCompletion(operationId: id) { return }
            let sql = """
            UPDATE sync_queue
            SET retry_count = retry_count + 1,
                last_error = ?,
                blocked_by_conflict = ?,
                next_attempt_at = ?,
                is_auth_failure = ?,
                is_permanent_failure = ?,
                started_at = NULL
            WHERE id = ?;
            """
            let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
            stmt.bindText(message, at: 1)
            stmt.bindBool(conflict, at: 2)
            stmt.bindOptionalDouble(nextAttemptAt?.timeIntervalSince1970, at: 3)
            stmt.bindBool(isAuthFailure, at: 4)
            stmt.bindBool(isPermanentFailure, at: 5)
            stmt.bindText(id, at: 6)
            guard stmt.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist sync operation state") }
        }
    }

    public func recordUploadProofRequired(id: String, message: String, nextAttemptAt: Date) throws {
        try checkMigrationIfNeeded()
        if try hasProtectedCompletion(operationId: id) { return }
        try conn.withTransaction {
            if try hasProtectedCompletion(operationId: id) { return }
            // The request may have committed. Keep the original claim as the
            // recovery lease; only receipt replay or strict content proof may retire it.
            let statement = try SQLiteStatement(db: try conn.getHandle(), sql: """
                UPDATE sync_queue
                SET retry_count = retry_count + 1, last_error = ?, next_attempt_at = ?
                WHERE id = ? AND started_at IS NOT NULL;
                """)
            statement.bindText(message, at: 1)
            statement.bindDouble(nextAttemptAt.timeIntervalSince1970, at: 2)
            statement.bindText(id, at: 3)
            guard statement.step() == SQLiteStatement.doneCode,
                  SQLiteConnection.changesCount(on: try conn.getHandle()) == 1 else {
                throw SyncError.operationFailed("Cannot retain upload for content-proof recovery")
            }
        }
    }

    /// Keep the exact claim un-runnable until independent absence proof.
    func deferDeletionProof(id: String, message: String, nextAttemptAt: Date) throws {
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            if try hasProtectedCompletion(operationId: id) { return }
            let statement = try SQLiteStatement(db: try conn.getHandle(), sql: "UPDATE sync_queue SET last_error = ?, next_attempt_at = ? WHERE id = ? AND started_at IS NOT NULL;")
            statement.bindText("[delete-proof-required] " + message, at: 1)
            statement.bindDouble(nextAttemptAt.timeIntervalSince1970, at: 2)
            statement.bindText(id, at: 3)
            guard statement.step() == SQLiteStatement.doneCode,
                  SQLiteConnection.changesCount(on: try conn.getHandle()) == 1 else {
                throw SyncError.operationFailed("Cannot retain claimed delete for absence verification")
            }
        }
    }

    public func retryFailedOperations() {
        do {
            try checkMigrationIfNeeded()
            try conn.execute(sql: """
            UPDATE sync_queue
            SET next_attempt_at = NULL,
                blocked_by_conflict = 0,
                is_auth_failure = 0,
                is_permanent_failure = 0
            WHERE started_at IS NULL
              AND NOT EXISTS (
                  SELECT 1 FROM sync_commit_journal
                  WHERE id = 'completion:' || sync_queue.id
              );
            """)
        } catch { log(error) }
    }

    public func recoverFailedAndAbandonedOperations() {
        do {
            try checkMigrationIfNeeded()
            try resetAbandonedItems(olderThan: 0)
            try conn.execute(sql: """
            UPDATE sync_queue
            SET next_attempt_at = NULL,
                blocked_by_conflict = 0,
                is_auth_failure = 0,
                is_permanent_failure = 0,
                retry_count = 0
            WHERE started_at IS NULL
              AND NOT EXISTS (
                  SELECT 1 FROM sync_commit_journal
                  WHERE id = 'completion:' || sync_queue.id
              );
            """)
        } catch { log(error) }
    }

    /// REQ001-A.1.4（AD-35 R-4）：重连后复位鉴权失败队列项。
    /// 将指定 vault 下所有 is_auth_failure=1 的队列项复位为可执行态
    ///（is_auth_failure=0 + next_attempt_at=now），不改 schema 不加列。
    /// 等价于 RetryWait→Sending 既有转移，不引新状态枚举。
    /// 语义守护：仅复位 auth 失败，不触碰 permanentFailure / blocked_by_conflict。
    public func resetAuthFailures(vaultId: String) {
        do {
            try checkMigrationIfNeeded()
            try conn.withTransaction {
                let sql = """
                UPDATE sync_queue
                SET is_auth_failure = 0,
                    next_attempt_at = ?,
                    started_at = NULL
                WHERE vault_id = ? AND is_auth_failure = 1
                  AND started_at IS NULL
                  AND NOT EXISTS (
                      SELECT 1 FROM sync_commit_journal
                      WHERE id = 'completion:' || sync_queue.id
                  );
                """
                let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
                stmt.bindDouble(Date().timeIntervalSince1970, at: 1)
                stmt.bindText(vaultId, at: 2)
                guard stmt.step() == SQLiteStatement.doneCode else {
                    throw SyncError.operationFailed("Cannot reset auth failures")
                }
            }
        } catch { log(error) }
    }

    func retryTransientOperations() {
        do {
            try checkMigrationIfNeeded()
            try conn.execute(sql: """
            UPDATE sync_queue
            SET next_attempt_at = NULL
            WHERE blocked_by_conflict = 0
              AND is_auth_failure = 0
              AND is_permanent_failure = 0
              AND started_at IS NULL
              AND NOT EXISTS (
                  SELECT 1 FROM sync_commit_journal
                  WHERE id = 'completion:' || sync_queue.id
              );
            """)
        } catch { log(error) }
    }
}
