import Foundation
import CloudDriveContracts
import CloudDrivePersistence
extension OfflineSyncQueue {
    /// 重定位挂起操作（目录/文件重命名后级联更新队列）。
    ///
    /// DEF-035-1：返回 `Bool` 指示重定位是否成功（false=事务回滚或前置条件不满足）。
    /// 调用链上层（SyncService+Enqueue / SyncManager）当前返回 Void 忽略此值；
    /// 若需让 VFS Provider 感知失败并回滚重命名，须将整链改为 `throws`（涉 5 文件，属范围外跟进）。
    /// DEF-035-2②：后继 `.move` 与在途 `.upload` 之间的依赖序依赖 `indexDependencies` 的 root 重叠
    /// ——路径型 fileId（WebDAV）天然共享 source root 故自动建边；加密 fileId（UUID）不共享，
    /// move 可能先于 upload 完成。完整修复需显式注入依赖边，属范围外跟进。
    @discardableResult
    public func updatePendingOperation(oldFileId: String, newFileId: String, newRemotePath: String, newName: String, newParentId: String, sourceRemotePath: String? = nil) -> Bool {
        do {
            try checkMigrationIfNeeded()
            try conn.withTransaction {
                let items = try allItemsPersistent()
                var successors: [SyncQueueItem] = []
                var rewritten: [SyncQueueItem] = []
                var affectedFileIds: Set<String> = [oldFileId, newFileId]
                let oldPrefix = oldFileId.hasSuffix("/") ? oldFileId : oldFileId + "/"
                let newPrefix = newFileId.hasSuffix("/") ? newFileId : newFileId + "/"
                
                for item in items {
                    let fId = item.operation.fileId
                    if fId == oldFileId && item.startedAt != nil {
                        let source: String?
                        switch item.operation {
                        case .upload(_, _, let path): source = path
                        case .encryptedUpload: source = sourceRemotePath
                        default: source = nil
                        }
                        if let source {
                            successors.append(SyncQueueItem(operation: .move(itemId: newFileId, sourceRemotePath: source, targetRemotePath: newRemotePath), vaultId: item.vaultId, sourceStableId: item.sourceStableId))
                            continue
                        }
                        if case .encryptedUpload = item.operation {
                            throw SyncError.operationFailed("A rename of an uploading encrypted file requires its original remote path")
                        }
                    }
                    var updated = item
                    if fId == oldFileId {
                        updated.operation = Self.rewrite(item.operation, oldId: oldFileId, newId: newFileId, remotePath: newRemotePath, name: newName, parentId: newParentId, oldRemotePrefix: sourceRemotePath, newRemotePrefix: newRemotePath)
                        rewritten.append(updated)
                        affectedFileIds.insert(fId)
                    } else if fId.hasPrefix(oldPrefix) {
                        // Cascading update for descendants in directory move
                        let subSuffix = String(fId.dropFirst(oldPrefix.count))
                        let newChildId = newPrefix + subSuffix
                        let newChildRemotePath = (item.operation.remotePath != nil) ? (newPrefix + subSuffix) : newRemotePath
                        let childParent = (item.operation.parentId == oldFileId) ? newFileId : (item.operation.parentId.map { Self.replacePrefix($0, oldPrefix, newPrefix) } ?? newFileId)
                        updated.operation = Self.rewriteChild(item.operation, newId: newChildId, newRemotePath: newChildRemotePath, newParentId: childParent, oldRemotePrefix: sourceRemotePath, newRemotePrefix: newRemotePath)
                        rewritten.append(updated)
                        affectedFileIds.insert(fId)
                    } else if item.operation.parentId == oldFileId {
                        // DEF-035-2①：UUID 型 fileId 子项（parentId 命中但无路径前缀）的 remotePath
                        // 此前原样保留旧值（目录移动后过期）；当 sourceRemotePath 可用时做前缀替换。
                        let childRemotePath: String
                        if let rp = item.operation.remotePath, let oldSrc = sourceRemotePath {
                            childRemotePath = Self.replacePrefix(rp, oldSrc, newRemotePath)
                        } else {
                            childRemotePath = item.operation.remotePath ?? newRemotePath
                        }
                        updated.operation = Self.rewriteChild(item.operation, newId: fId, newRemotePath: childRemotePath, newParentId: newFileId, oldRemotePrefix: sourceRemotePath, newRemotePrefix: newRemotePath)
                        rewritten.append(updated)
                        affectedFileIds.insert(fId)
                    }
                }
                try persistBatchItems(rewritten, affectedFileIds: affectedFileIds)
                for successor in successors {
                    try insertItemInternal(successor)
                }
            }
            return true
        } catch { log(error); return false }
    }

    /// Rewrite exactly one unstarted upload row S→M for the relocation intent.
    /// Nothing else in the row changes: identity, accepted snapshots, ETag base,
    /// create-acceptance ownership and the durable WAL link stay intact. Replay is
    /// idempotent when the exact row already carries M and the same operation.
    @discardableResult
    func relocateUnstartedUploadItem(id: String, oldFileId: String, newFileId: String,
                                     operation: SyncOperation) throws -> SyncQueueItem {
        try checkMigrationIfNeeded()
        return try conn.withTransaction {
            let handle = try conn.getHandle()
            let select = try SQLiteStatement(db: handle, sql: """
                SELECT id, vault_id, file_id, operation_json, retry_count, last_error,
                       created_at, started_at, next_attempt_at, blocked_by_conflict,
                       is_auth_failure, is_permanent_failure, expected_etag, source_stable_id,
                       accepted_size, accepted_modified_at
                FROM sync_queue WHERE id = ? LIMIT 1;
                """)
            select.bindText(id, at: 1)
            guard select.step() == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Pending relocation lost its exact legacy upload row")
            }
            guard let existing = parseItem(stmt: select) else {
                throw SyncError.operationFailed("Pending relocation legacy upload row is corrupted")
            }
            guard existing.startedAt == nil else {
                throw PendingRelocationRetryableError(
                    reason: "The legacy upload started before its relocation could be accepted")
            }
            switch existing.operation {
            case .upload(let fileId, _, _), .encryptedUpload(let fileId, _, _, _, _):
                guard fileId == oldFileId || fileId == newFileId else {
                    throw SyncError.operationFailed("Pending relocation legacy row belongs to another object")
                }
            default:
                throw SyncError.operationFailed("Pending relocation target is not an upload")
            }
            let encoded = String(decoding: try JSONEncoder().encode(operation), as: UTF8.self)
            if existing.operation.fileId == newFileId,
               String(decoding: try JSONEncoder().encode(existing.operation), as: UTF8.self) == encoded {
                let updated = SyncQueueItem(
                    id: existing.id, operation: existing.operation,
                    createdAt: existing.createdAt, retryCount: existing.retryCount,
                    lastError: existing.lastError, expectedETag: existing.expectedETag,
                    nextAttemptAt: existing.nextAttemptAt,
                    blockedByConflict: existing.blockedByConflict,
                    startedAt: existing.startedAt, vaultId: existing.vaultId,
                    isPermanentFailure: existing.isPermanentFailure,
                    isAuthFailure: existing.isAuthFailure,
                    sourceStableId: existing.sourceStableId,
                    acceptedSize: existing.acceptedSize,
                    acceptedModifiedAt: existing.acceptedModifiedAt)
                return updated
            }
            let update = try SQLiteStatement(db: handle, sql: """
                UPDATE sync_queue SET file_id = ?, operation_json = ?
                WHERE id = ? AND started_at IS NULL;
                """)
            update.bindText(newFileId, at: 1)
            update.bindText(encoded, at: 2)
            update.bindText(id, at: 3)
            guard update.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: handle) == 1 else {
                throw PendingRelocationRetryableError(
                    reason: "The legacy upload was claimed while its relocation was being accepted")
            }
            let updated = SyncQueueItem(
                id: existing.id, operation: operation, createdAt: existing.createdAt,
                retryCount: existing.retryCount, lastError: existing.lastError,
                expectedETag: existing.expectedETag, nextAttemptAt: existing.nextAttemptAt,
                blockedByConflict: existing.blockedByConflict, startedAt: existing.startedAt,
                vaultId: existing.vaultId, isPermanentFailure: existing.isPermanentFailure,
                isAuthFailure: existing.isAuthFailure, sourceStableId: existing.sourceStableId,
                acceptedSize: existing.acceptedSize, acceptedModifiedAt: existing.acceptedModifiedAt)
            try indexDependencies(updated)
            return updated
        }
    }

    static func rewrite(_ operation: SyncOperation, oldId: String, newId: String, remotePath: String, name: String, parentId: String, oldRemotePrefix: String? = nil, newRemotePrefix: String? = nil) -> SyncOperation {
        guard operation.fileId == oldId else { return operation }
        switch operation {
        case .upload(_, let localPath, _): return .upload(fileId: newId, localPath: localPath, remotePath: remotePath)
        case .encryptedUpload(_, _, _, let localPath, let vaultId): return .encryptedUpload(fileId: newId, fileName: name, parentId: parentId, localPath: localPath, vaultId: vaultId)
        case .createDirectory: return .createDirectory(directoryId: newId, name: name, parentId: parentId, remotePath: remotePath)
        case .encryptedCreateDirectory(_, _, _, _, let vaultId): return .encryptedCreateDirectory(directoryId: newId, name: name, parentId: parentId, remotePath: remotePath, vaultId: vaultId)
        case .delete: return .delete(fileId: newId, remotePath: remotePath)
        case .deleteItem(_, _, let isDirectory, let directoryId, let vaultId): return .deleteItem(fileId: newId, remotePath: remotePath, isDirectory: isDirectory, directoryId: directoryId, vaultId: vaultId)
        // DEF-035-3：祖先目录移动后，待执行 move 的 source 路径同样需前缀替换（否则执行时 404）。
        case .move(_, let source, _):
            let rewrittenSource = Self.rewriteMoveSource(source, oldRemotePrefix: oldRemotePrefix, newRemotePrefix: newRemotePrefix)
            return .move(itemId: newId, sourceRemotePath: rewrittenSource, targetRemotePath: remotePath)
        case .download(_, _, let localPath): return .download(fileId: newId, remotePath: remotePath, localPath: localPath)
        }
    }

    static func replacePrefix(_ string: String, _ oldPrefix: String, _ newPrefix: String) -> String {
        if string.hasPrefix(oldPrefix) {
            return newPrefix + string.dropFirst(oldPrefix.count)
        }
        return string
    }

    /// DEF-035-3：祖先目录移动后，待执行 `.move` 的 source 路径需前缀替换（否则执行时远端 404）。
    /// `oldRemotePrefix`/`newRemotePrefix` 均非空时做替换，任一为 nil 则原样返回（无重定位上下文）。
    static func rewriteMoveSource(_ source: String, oldRemotePrefix: String?, newRemotePrefix: String?) -> String {
        guard let oldRemotePrefix, let newRemotePrefix else { return source }
        return replacePrefix(source, oldRemotePrefix, newRemotePrefix)
    }

    static func rewriteChild(_ operation: SyncOperation, newId: String, newRemotePath: String, newParentId: String, oldRemotePrefix: String? = nil, newRemotePrefix: String? = nil) -> SyncOperation {        switch operation {
        case .upload(_, let localPath, _):
            return .upload(fileId: newId, localPath: localPath, remotePath: newRemotePath)
        case .encryptedUpload(_, let fileName, _, let localPath, let vaultId):
            return .encryptedUpload(fileId: newId, fileName: fileName, parentId: newParentId, localPath: localPath, vaultId: vaultId)
        case .createDirectory(_, let name, _, _):
            return .createDirectory(directoryId: newId, name: name, parentId: newParentId, remotePath: newRemotePath)
        case .encryptedCreateDirectory(_, let name, _, _, let vaultId):
            return .encryptedCreateDirectory(directoryId: newId, name: name, parentId: newParentId, remotePath: newRemotePath, vaultId: vaultId)
        case .delete:
            return .delete(fileId: newId, remotePath: newRemotePath)
        case .deleteItem(_, _, let isDirectory, let directoryId, let vaultId):
            return .deleteItem(fileId: newId, remotePath: newRemotePath, isDirectory: isDirectory, directoryId: directoryId, vaultId: vaultId)
        case .move(_, let source, _):
            // DEF-035-3：子孙 .move 的 source 路径同样需前缀替换（祖先目录移动后旧路径失效）。
            return .move(itemId: newId, sourceRemotePath: Self.rewriteMoveSource(source, oldRemotePrefix: oldRemotePrefix, newRemotePrefix: newRemotePrefix), targetRemotePath: newRemotePath)
        case .download(_, _, let localPath):
            return .download(fileId: newId, remotePath: newRemotePath, localPath: localPath)
        }
    }
}
