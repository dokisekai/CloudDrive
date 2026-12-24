import Foundation
import CloudDriveContracts
// DEF-088：移除未用 `import CloudDriveSupport`——DEF-033 删除幻影 enqueue 后，
// 本文件唯一的 CloudDriveSupport 直接消费者（Logger.shared）已不存；`log(_:)` 助手定义于
// OfflineSyncQueue+Schema.swift 同类型内部方法，其 Logger.shared 调用在该文件上下文编译，本文件无需重复导入。
import CloudDrivePersistence

extension OfflineSyncQueue {
    public func saveSyncQueue() {
        // SQLite transactions commit synchronously with WAL; no whole-file rewrite needed.
    }

    @discardableResult
    public func enqueuePersistent(_ operation: SyncOperation, expectedETag: String? = nil, vaultId: String? = nil, sourceStableId: String? = nil) throws -> SyncQueueItem {
        try checkMigrationIfNeeded()
        let acceptedSnapshot: (size: Int64?, modifiedAt: Date?)
        switch operation {
        case .upload(_, let localPath, _), .encryptedUpload(_, _, _, let localPath, _):
            let attributes = try? FileManager.default.attributesOfItem(atPath: localPath)
            acceptedSnapshot = ((attributes?[.size] as? NSNumber)?.int64Value,
                                attributes?[.modificationDate] as? Date)
        default:
            acceptedSnapshot = (nil, nil)
        }
        let item = SyncQueueItem(operation: operation, expectedETag: expectedETag, vaultId: vaultId,
                                 sourceStableId: sourceStableId, acceptedSize: acceptedSnapshot.size,
                                 acceptedModifiedAt: acceptedSnapshot.modifiedAt)
        try conn.withTransaction {
            try insertAcceptedItem(item)
        }
        return item
    }

    public func hasPendingUpload(fileId: String) -> Bool {
        do {
            try checkMigrationIfNeeded()
            let altId = fileId.hasPrefix("/") ? String(fileId.dropFirst()) : "/\(fileId)"
            // DEF-089: 解码 SyncOperation 后按 .upload/.encryptedUpload 过滤，对齐 removePendingUploads(:52-60) 已解码风格。
            // 旧实现用 operation_json LIKE '%"upload"%' 字符串匹配，会把名称/路径含 "upload" 子串的非上传操作
            // （delete/move/createDirectory 等）误判为待上传——方向 fail-closed（保守多扫）但语义不准。
            let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
            SELECT id, operation_json FROM sync_queue WHERE (file_id = ? OR file_id = ?);
            """)
            stmt.bindText(fileId, at: 1)
            stmt.bindText(altId, at: 2)
            while stmt.step() == SQLiteStatement.rowCode {
                let json = stmt.columnText(at: 1)
                if let data = json.data(using: .utf8),
                   let op = try? JSONDecoder().decode(SyncOperation.self, from: data) {
                    switch op {
                    case .upload, .encryptedUpload:
                        return true
                    default:
                        break
                    }
                }
            }
            return false
        } catch { log(error); return true } // Protect local bytes if the journal is unavailable.
    }

    public func removePendingUploads(for fileId: String) {
        do {
            try checkMigrationIfNeeded()
            let altId = fileId.hasPrefix("/") ? String(fileId.dropFirst()) : "/\(fileId)"
            try conn.withTransaction {
                let sql = "SELECT id, operation_json FROM sync_queue WHERE file_id = ? OR file_id = ?;"
                let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
                stmt.bindText(fileId, at: 1)
                stmt.bindText(altId, at: 2)
                var idsToDelete: [String] = []
                while stmt.step() == SQLiteStatement.rowCode {
                    let itemId = stmt.columnText(at: 0)
                    let json = stmt.columnText(at: 1)
                    if let data = json.data(using: .utf8),
                       let op = try? JSONDecoder().decode(SyncOperation.self, from: data) {
                        switch op {
                        case .upload, .encryptedUpload:
                            idsToDelete.append(itemId)
                        default:
                            break
                        }
                    }
                }
                for id in idsToDelete {
                    // A gated create acceptance mirror belongs to its pending journal
                    // until both tracks activate; generic cleanup must not remove it.
                    let delSQL = "DELETE FROM sync_queue WHERE id = ? AND NOT (create_acceptance_id IS NOT NULL AND create_acceptance_ready = 0);"
                    let delStmt = try SQLiteStatement(db: try conn.getHandle(), sql: delSQL)
                    delStmt.bindText(id, at: 1)
                    // DEF-088（fail-open 吞错族）：检查 DELETE 步进返回码，SQLITE_DONE 才算删除完成；
                    // 否则抛错由外层 catch { log(error) } 记录，不再 `_ = delStmt.step()` 静默吞删败。
                    guard delStmt.step() == SQLiteStatement.doneCode else {
                        throw SyncError.operationFailed("Cannot remove pending upload (SQLite DELETE did not return SQLiteStatement.doneCode)")
                    }
                }
            }
        } catch { log(error) }
    }

    public func removeItemsForFile(fileId: String) {
        do {
            try checkMigrationIfNeeded()
            let altId = fileId.hasPrefix("/") ? String(fileId.dropFirst()) : "/\(fileId)"
            try conn.withTransaction {
                let sql = "DELETE FROM sync_queue WHERE (file_id = ? OR file_id = ?) AND NOT (create_acceptance_id IS NOT NULL AND create_acceptance_ready = 0);"
                let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
                stmt.bindText(fileId, at: 1)
                stmt.bindText(altId, at: 2)
                // DEF-088（fail-open 吞错族）：检查 DELETE 步进返回码，SQLITE_DONE 才算删除完成；
                // 否则抛错由外层 catch { log(error) } 记录，不再 `_ = stmt.step()` 静默吞删败。
                guard stmt.step() == SQLiteStatement.doneCode else {
                    throw SyncError.operationFailed("Cannot remove items for file (SQLite DELETE did not return SQLiteStatement.doneCode)")
                }
            }
        } catch { log(error) }
    }

    public func hasPendingOperation(fileId: String) -> Bool {
        do {
            try checkMigrationIfNeeded()
            let altId = fileId.hasPrefix("/") ? String(fileId.dropFirst()) : "/\(fileId)"
            let sql = "SELECT 1 FROM sync_queue WHERE file_id = ? OR file_id = ? LIMIT 1;"
            let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
            stmt.bindText(fileId, at: 1)
            stmt.bindText(altId, at: 2)
            let code = stmt.step()
            if code == SQLiteStatement.rowCode { return true }
            if code == SQLiteStatement.doneCode { return false }
            throw SyncError.operationFailed("Cannot check pending operation (SQLite \(code))")
        } catch {
            log(error)
            return true // A database failure must never authorize cache eviction.
        }
    }
}
