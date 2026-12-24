import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence

extension OfflineSyncQueue {
    /// DEF-034（B9-F13）：查询失败改为「显式降级 + 带稳定标记的 Logger.error」，不再静默吞错。
    /// 保留非 throws 签名因其调用点为跨文件公开非 throws API（SyncService+Enqueue.getSyncQueueCount
    /// 等），单文件范围内无法上抛；此处以 `[queue-degraded]` 标记落可观测日志，使「DB 损坏降级为 0」
    /// 与「队列确实为空（无此日志）」可区分。调度器实际取活走 nextReadyItem() throws 路径（fail-closed），
    /// 本计数仅用于 UI/状态展示。
    public func getCount() -> Int {
        do {
            try checkMigrationIfNeeded()
            let sql = "SELECT COUNT(*) FROM sync_queue;"
            let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
            if stmt.step() == SQLiteStatement.rowCode {
                return Int(stmt.columnInt64(at: 0))
            }
            return 0
        } catch {
            Logger.shared.error(.sync, "[queue-degraded] getCount: sync_queue COUNT query failed; database corruption or migration failure degraded count to 0 (not a verified empty queue): \(error.localizedDescription)")
            return 0
        }
    }

    /// DEF-034（B9-F13）：同 getCount——查询失败显式降级 + `[queue-degraded]` 标记日志，
    /// 使降级空集与真实空队列可区分。throws 化需联动 SyncManager.getQueuedOperations、
    /// SyncService+Status.detectSyncStatus、SyncService+Scheduling.recoverQueueOnUnlock
    /// 等跨文件非 throws 调用点，超出单文件范围（详见 impl-notes §2）。
    public func getAllItems() -> [SyncQueueItem] {
        do {
            return try allItemsPersistent()
        } catch {
            Logger.shared.error(.sync, "[queue-degraded] getAllItems: sync_queue enumeration failed; database corruption or migration failure returned an empty set (not a verified empty queue): \(error.localizedDescription)")
            return []
        }
    }

    public func allItemsPersistent() throws -> [SyncQueueItem] {
        try checkMigrationIfNeeded()
        let sql = """
        SELECT id, vault_id, file_id, operation_json, retry_count, last_error,
               created_at, started_at, next_attempt_at, blocked_by_conflict,
               is_auth_failure, is_permanent_failure, expected_etag, source_stable_id,
               accepted_size, accepted_modified_at
        FROM sync_queue ORDER BY created_at ASC;
        """
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
        var items: [SyncQueueItem] = []
        while try hasRow(stmt) {
            guard let item = parseItem(stmt: stmt) else { throw SyncError.operationFailed("Corrupted sync journal operation") }
            items.append(item)
        }
        return items
    }

    /// Only decode one eligible operation. Earlier operations on the same file,
    /// a parent directory or a move source must complete first, even after failure.
    func nextReadyItem(now: Date = Date(), excluding: Set<String> = []) throws -> SyncQueueItem? {
        try checkMigrationIfNeeded()
        let exclusions = Array(excluding)
        let exclusionSQL = exclusions.isEmpty ? "" : "AND q.id NOT IN (" + exclusions.map { _ in "?" }.joined(separator: ",") + ")"
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
        SELECT q.id, q.vault_id, q.file_id, q.operation_json, q.retry_count, q.last_error,
               q.created_at, q.started_at, q.next_attempt_at, q.blocked_by_conflict,
               q.is_auth_failure, q.is_permanent_failure, q.expected_etag, q.source_stable_id,
               q.accepted_size, q.accepted_modified_at
        FROM sync_queue q INDEXED BY idx_sync_queue_runnable
        WHERE q.started_at IS NULL
          AND COALESCE(q.blocked_by_conflict, 0) = 0
          AND COALESCE(q.is_auth_failure, 0) = 0
          AND COALESCE(q.is_permanent_failure, 0) = 0
          AND (q.next_attempt_at IS NULL OR q.next_attempt_at <= ?)
          AND q.dependency_count = 0
          AND q.create_acceptance_ready = 1
          AND q.id NOT IN (
              SELECT legacy_item_id FROM sync_relocation_gates
              WHERE legacy_item_id IS NOT NULL)
        \(exclusionSQL)
        ORDER BY q.created_at, q.rowid LIMIT 1;
        """)
        stmt.bindDouble(now.timeIntervalSince1970, at: 1)
        for (index, id) in exclusions.enumerated() { stmt.bindText(id, at: Int32(index + 2)) }
        let code = stmt.step()
        if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot query sync scheduler (SQLite \(code))") }
        guard let item = parseItem(stmt: stmt) else {
            throw SyncError.operationFailed("Corrupted sync journal operation")
        }
        return item
    }

    func nextRetryDate() throws -> Date? {
        try checkMigrationIfNeeded()
        let now = Date()
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
        SELECT MIN(next_attempt_at) FROM sync_queue
        WHERE next_attempt_at > ? AND create_acceptance_ready = 1 AND COALESCE(blocked_by_conflict, 0) = 0
          AND COALESCE(is_auth_failure, 0) = 0 AND COALESCE(is_permanent_failure, 0) = 0
          AND id NOT IN (
              SELECT legacy_item_id FROM sync_relocation_gates
              WHERE legacy_item_id IS NOT NULL);
        """)
        stmt.bindDouble(now.timeIntervalSince1970, at: 1)
        let code = stmt.step()
        if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot query sync scheduler (SQLite \(code))") }
        var earliest = stmt.columnOptionalDouble(at: 0).map { Date(timeIntervalSince1970: $0) }

        // Claimed uploads are recovery work, not runnable queue items. Include
        // their proof wakeup without changing started_at or claim eligibility.
        let proof = try SQLiteStatement(db: try conn.getHandle(), sql: """
        SELECT operation_json, next_attempt_at FROM sync_queue WHERE started_at IS NOT NULL;
        """)
        while try hasRow(proof) {
            let operation = try JSONDecoder().decode(
                SyncOperation.self, from: Data(proof.columnText(at: 0).utf8))
            switch operation {
            case .upload, .encryptedUpload, .delete, .deleteItem: break
            default: continue
            }
            let candidate = proof.columnOptionalDouble(at: 1).map {
                Date(timeIntervalSince1970: $0)
            } ?? now.addingTimeInterval(30)
            if earliest == nil || candidate < earliest! { earliest = candidate }
        }
        return earliest
    }

    func hasPendingMoveAtPaths(_ paths:Set<String>) throws -> Bool {
        try checkMigrationIfNeeded()
        guard !paths.isEmpty else{return false}
        let values=paths.sorted(), marks=values.map{_ in "?"}.joined(separator:",")
        let q=try SQLiteStatement(db:conn.getHandle(),sql:"""
            SELECT 1 FROM sync_queue_move_sources m JOIN sync_queue q ON q.id=m.item_id
            WHERE m.source_path IN (\(marks)) OR m.target_path IN (\(marks)) LIMIT 1;
            """)
        for (i,path) in (values+values).enumerated(){q.bindText(path,at:Int32(i+1))}
        return try hasRow(q)
    }

    func findMoveSuccessor(sourcePath: String, excludeId: String) throws -> (movedId: String, targetPath: String)? {
        try checkMigrationIfNeeded()
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: """
        SELECT q.file_id, move.target_path FROM sync_queue_move_sources move
        JOIN sync_queue q ON q.id = move.item_id
        JOIN sync_queue_dependency_edges edge ON edge.item_id=q.id
        JOIN sync_queue predecessor ON predecessor.id=edge.predecessor_id
        WHERE move.source_path = ? AND predecessor.id = ? AND q.id != predecessor.id
          AND predecessor.source_stable_id IS NOT NULL AND predecessor.source_stable_id<>''
          AND q.source_stable_id=predecessor.source_stable_id
          AND q.vault_id IS predecessor.vault_id
        ORDER BY q.rowid LIMIT 2;
        """)
        statement.bindText(sourcePath, at: 1)
        statement.bindText(excludeId, at: 2)
        guard try hasRow(statement) else { return nil }
        let candidate = (statement.columnText(at: 0), statement.columnText(at: 1))
        guard try !hasRow(statement) else { throw SyncError.operationFailed("Ambiguous exact move successor dependency") }
        return candidate
    }

    func successorStatus(fileIds: Set<String>, excludeId: String, sourceStableId: String? = nil) throws -> SyncStatus? {
        try checkMigrationIfNeeded()
        guard !fileIds.isEmpty else { return nil }
        let placeholders = fileIds.map { _ in "?" }.joined(separator: ",")
        let stableFilter = sourceStableId.map { $0.isEmpty ? "" : " AND source_stable_id=?" } ?? ""
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: "SELECT operation_json FROM sync_queue WHERE file_id IN (\(placeholders)) AND id != ?\(stableFilter) ORDER BY rowid LIMIT 1;")
        var index: Int32 = 1
        for fileId in fileIds { statement.bindText(fileId, at: index); index += 1 }
        statement.bindText(excludeId, at: index); index += 1
        if let sourceStableId, !sourceStableId.isEmpty { statement.bindText(sourceStableId, at:index) }
        guard try hasRow(statement) else { return nil }
        let operation = try JSONDecoder().decode(SyncOperation.self, from: Data(statement.columnText(at: 0).utf8))
        switch operation {
        case .move: return .pendingMove
        case .delete, .deleteItem: return .pendingDelete
        case .download: return .downloading
        default: return .pendingUpload
        }
    }

    public func itemsForFilePersistent(fileId: String) throws -> [SyncQueueItem] {
        let alternateId = fileId.hasPrefix("/") ? String(fileId.dropFirst()) : "/\(fileId)"
        return try itemsForFilesPersistent(fileIds: [fileId, alternateId], excludeId: "")
    }

    /// DEF-034（B9-F13）：原非 throws 版吞错返回空集（fail-open）。全仓库普查无调用点
    /// （grep `itemsForFiles(fileIds:` 仅命中本定义），直接改为 throws 消除 fail-open 路径，
    /// 零级联。调用方请改用本方法或 itemsForFilesPersistent。
    func itemsForFiles(fileIds: Set<String>, excludeId: String) throws -> [SyncQueueItem] {
        guard !fileIds.isEmpty else { return [] }
        return try itemsForFilesPersistent(fileIds: fileIds, excludeId: excludeId)
    }

    func itemsForFilesPersistent(fileIds: Set<String>, excludeId: String) throws -> [SyncQueueItem] {
        guard !fileIds.isEmpty else { return [] }
        try checkMigrationIfNeeded()
        let placeholders = fileIds.map { _ in "?" }.joined(separator: ", ")
        let sql = """
        SELECT id, vault_id, file_id, operation_json, retry_count, last_error,
               created_at, started_at, next_attempt_at, blocked_by_conflict,
               is_auth_failure, is_permanent_failure, expected_etag, source_stable_id,
               accepted_size, accepted_modified_at
        FROM sync_queue WHERE file_id IN (\(placeholders)) AND id != ?;
        """
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
        var index: Int32 = 1
        for fid in fileIds {
            stmt.bindText(fid, at: index)
            index += 1
        }
        stmt.bindText(excludeId, at: index)
        var items: [SyncQueueItem] = []
        while try hasRow(stmt) {
            guard let item = parseItem(stmt: stmt) else {
                throw SyncError.operationFailed("Corrupted sync journal operation")
            }
            items.append(item)
        }
        return items
    }
}
