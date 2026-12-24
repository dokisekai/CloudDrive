//
//  SyncService.swift
//  CloudDriveSync
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  同步子系统统一门面服务
//

import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

extension SyncService {
    // MARK: - 队列管理转发

    /// DEF-087（fail-open 吞错族）：失败可见——不再 `do/catch` 吞掉 `enqueuePersistent` 持久化失败仅记日志。
    /// 持久化失败（DB 不可写/校验失败/租约获取失败等）时向上 throws 传播，让调用方感知并决定降级策略，
    /// 避免「入队成功」的虚假语义（同违 sync-spec §1.2 先落盘原则，危害弱于 DEF-033 幻影 return 但同族）。
    public func addToSyncQueue(_ operation: SyncOperation) throws {
        try enqueuePersistent(operation)
    }
    
    public func enqueuePersistent(_ operation: SyncOperation, startProcessing: Bool = true, expectedETag: String? = nil, sourceStableId: String? = nil, deletionReceipt: CommitReceipt? = nil, deletionMetadata: FileMetadata? = nil) throws {
        try validate(operation)
        if let deletionMetadata {
            guard Self.isDeletionOperation(operation), deletionMetadata.fileId == operation.fileId else {
                throw SyncError.operationFailed("Deletion metadata does not identify the accepted operation")
            }
        }
        try withJournalCommit { try prepareEnqueueLocked(operation, suppliedMetadata: deletionMetadata, expectedETag: expectedETag, sourceStableId: sourceStableId, deletionReceipt: deletionReceipt) }
        if startProcessing { processSyncQueue() }
    }

    /// Revalidate the caller's generation and accept its metadata/payload under
    /// the same cross-process commit lease. The validation closure is synchronous.
    public func acceptSavePersistent(metadata: FileMetadata, operation: SyncOperation?, expectedETag: String? = nil, sourceStableId: String? = nil, validation: () throws -> Void) throws {
        if let operation {
            try validate(operation)
            guard operation.fileId == metadata.fileId else { throw SyncError.operationFailed("Save metadata and operation identities differ") }
        }
        try withJournalCommit {
            try validation()
            if let operation {
                try prepareEnqueueLocked(operation, suppliedMetadata: metadata, expectedETag: expectedETag, sourceStableId: sourceStableId)
            } else {
                try metadataStore.updateMetadataPersistent(metadata)
            }
        }
        if operation != nil { processSyncQueue() }
    }

    private func prepareEnqueueLocked(_ operation: SyncOperation, suppliedMetadata: FileMetadata?, expectedETag: String?, sourceStableId: String?, deletionReceipt: CommitReceipt? = nil) throws {
        let previous = try metadataStore.getMetadataPersistent(fileId: operation.fileId)
        let baseline = suppliedMetadata ?? previous
        let implicitTag: String?
        switch operation {
        case .upload, .encryptedUpload: implicitTag = baseline?.etag
        default: implicitTag = baseline?.remoteETag ?? baseline?.etag
        }
        let conditionalTag = expectedETag ?? implicitTag
        let registeredSourceStableId: String?
        switch operation {
        case .upload, .encryptedUpload:
            if let suppliedMetadata {
                registeredSourceStableId = try registerUploadSourceForSync(suppliedMetadata)
            } else {
                registeredSourceStableId = nil
            }
        default:
            registeredSourceStableId = nil
        }
        if let sourceStableId, let registeredSourceStableId,
           sourceStableId != registeredSourceStableId {
            throw SyncError.operationFailed("WAL and legacy upload identities differ")
        }
        let acceptedSourceStableId = try sourceStableId ?? registeredSourceStableId
            ?? uploadSourceStableIdentifier(for: operation)
        let acceptedSnapshot: (size: Int64?, modifiedAt: Date?)
        switch operation {
        case .upload(_, let localPath, _), .encryptedUpload(_, _, _, let localPath, _):
            let attributes = try? fileManager.attributesOfItem(atPath: localPath)
            let payloadSize = (attributes?[.size] as? NSNumber)?.int64Value
            let payloadModifiedAt = attributes?[.modificationDate] as? Date
            acceptedSnapshot = (payloadSize ?? baseline?.size,
                                baseline?.localModifiedAt ?? payloadModifiedAt)
        default:
            acceptedSnapshot = (nil, nil)
        }
        let item = SyncQueueItem(operation: operation, expectedETag: conditionalTag, vaultId: self.vaultId,
                                 sourceStableId: acceptedSourceStableId,
                                 acceptedSize: acceptedSnapshot.size,
                                 acceptedModifiedAt: acceptedSnapshot.modifiedAt)
        let deleteWAL: SyncWALCompletion?
        if let deletionReceipt {
            guard Self.isDeletionOperation(operation) else {
                throw SyncError.operationFailed("Deletion receipt supplied for a non-delete operation")
            }
            deleteWAL = try validateAcceptedDeleteWAL(item, operationId: deletionReceipt.operationId,
                                                      generation: deletionReceipt.generationId)
        } else if Self.isDeletionOperation(operation), let exact = SyncWALLegacyLinkHandoff.consume(item) {
            deleteWAL = try validateAcceptedDeleteWAL(item, operationId: exact, generation: nil)
        } else {
            deleteWAL = nil
        }
        let entryId = "enqueue:" + item.id
        var prepared = suppliedMetadata ?? previous
        switch operation {
        case .delete, .deleteItem: prepared?.syncStatus = .pendingDelete
        case .move: prepared?.syncStatus = .pendingMove
        case .download: prepared?.syncStatus = .downloading
        default: prepared?.syncStatus = .pendingUpload
        }
        try queue.persistCommitEntry(SyncCommitEntry(id: entryId, kind: .enqueue, item: item, metadataBefore: previous, metadataPrepared: prepared, acceptedDeleteWAL: deleteWAL))
        do {
            try journalFaultInjector?(.enqueuePrepared)
            if let prepared { try metadataStore.updateMetadataPersistent(prepared) }
            try journalFaultInjector?(.enqueueMetadataWritten)
            try queue.finalizeEnqueue(item, entryId: entryId, explicitWALOperationId: deleteWAL?.operationId)
        } catch {
            // Fault injection models abrupt process death. Real write failures
            // attempt immediate CAS rollback; the intent remains if that fails.
            if journalFaultInjector == nil { try? recoverJournalCommits() }
            throw error
        }
    }

    /// Validate the explicit accepted WAL receipt; path alone never chooses an operation.
    func validateAcceptedDeleteWAL(_ item: SyncQueueItem, operationId: String, generation: String?) throws -> SyncWALCompletion {
        guard let db = syncDatabase, let vaultId, Self.isDeletionOperation(item.operation) else {
            throw SyncError.operationFailed("Deletion receipt belongs to no active WAL")
        }
        let path: String
        let directory: Bool?
        switch item.operation {
        case .delete(_, let remote): path = remote; directory = nil
        case .deleteItem(_, let remote, let isDir, _, _): path = remote; directory = isDir
        default: throw SyncError.operationFailed("Invalid deletion receipt operation")
        }
        let statement = try SQLiteStatement(db: try db.getHandle(), sql: "SELECT w.object_id, w.generation, w.target_path, w.phase, w.source_stable_id, s.is_directory FROM sync_operations_wal w LEFT JOIN sync_items s ON s.object_id=w.object_id AND s.vault_id=w.vault_id WHERE w.operation_id=? AND w.vault_id=? AND w.operation_type='delete';")
        statement.bindText(operationId, at: 1)
        statement.bindText(vaultId, at: 2)
        guard statement.step() == SQLiteStatement.rowCode,
              statement.columnText(at: 0) == item.operation.fileId,
              generation == nil || statement.columnText(at: 1) == generation,
              statement.columnText(at: 2) == path,
              ["committed", "sending"].contains(statement.columnText(at: 3)),
              statement.columnOptionalText(at: 4) == item.sourceStableId,
              directory == nil || statement.columnBool(at: 5) == directory else {
            throw SyncError.operationFailed("Accepted deletion WAL identity did not verify")
        }
        return SyncWALCompletion(operationId: operationId, objectId: item.operation.fileId,
                                 generationId: statement.columnText(at: 1), operationType: "delete")
    }

    func withJournalCommit<Result>(_ action: () throws -> Result, file: String = #fileID, line: Int = #line) throws -> Result {
        try withCommitLease(recover: true, action, file:file, line:line)
    }

    // Diagnostics need the same exclusion without replaying unrelated writes
    // before the stores have been validated and backed up.
    func withCommitLease<Result>(recover: Bool = false, nonBlocking: Bool = false, unavailableError: Error? = nil, _ action: () throws -> Result, file:String = #fileID, line:Int = #line) throws -> Result {
        let url = queue.persistenceURL.appendingPathExtension("commit.lock").standardizedFileURL.resolvingSymlinksInPath()
        let scopeKey = "CloudDrive.sync.commit." + url.path
        let scopes = Thread.current.threadDictionary
        if scopes[scopeKey] != nil { return try action() }
        let leaseStarted=Date()
        guard let lease = try SyncFileLease(url: url, nonBlocking: nonBlocking) else {
            throw unavailableError ?? SyncError.operationFailed("Cannot acquire sync commit lease")
        }
        let waited=Date().timeIntervalSince(leaseStarted)
        if waited>0.1 { Logger.shared.info(.sync,"Journal commit lease wait seconds=\(waited)") }
        let heldStarted=Date()
        scopes[scopeKey] = true
        defer {
            scopes.removeObject(forKey: scopeKey)
            lease.release()
            let held=Date().timeIntervalSince(heldStarted)
            if held>0.1 { Logger.shared.info(.sync,"Journal commit lease held seconds=\(held) caller=\(file):\(line)") }
        }
        return try SyncWALLegacyLinkHandoff.withScope {
            if recover {
                let recoveryStarted=Date()
                try recoverJournalCommits()
                let elapsed=Date().timeIntervalSince(recoveryStarted)
                if elapsed>0.1 { Logger.shared.info(.sync,"Journal commit recovery seconds=\(elapsed)") }
            }
            return try action()
        }
    }

    func validate(_ operation: SyncOperation) throws {
        if let root = activeVFS?.directMappingRootPath {
            switch operation {
            case .move(_, let source, let target):
                try DirectMappingBoundary.validate(source, root: root)
                try DirectMappingBoundary.validate(target, root: root)
            case .encryptedUpload, .encryptedCreateDirectory:
                throw SyncError.operationFailed("Encrypted operations are not allowed in a direct mount")
            default:
                if let path = operation.remotePath { try DirectMappingBoundary.validate(path, root: root) }
            }
        }
        let operationVault = operation.vaultId
        if let vaultId, let operationVault, operationVault != vaultId {
            throw SyncError.operationFailed("Operation belongs to a different vault: \(operationVault) vs \(vaultId)")
        }
    }

    func validate(_ item: SyncQueueItem) throws {
        try validate(item.operation)
        let itemVault = item.vaultId ?? item.operation.vaultId
        if let vaultId, let itemVault, itemVault != vaultId {
            throw SyncError.operationFailed("Item belongs to a different vault: \(itemVault) vs \(vaultId)")
        }
    }

    public func updatePendingOperation(oldFileId: String, newFileId: String, newRemotePath: String, newName: String, newParentId: String, sourceRemotePath: String? = nil) {
        queue.updatePendingOperation(oldFileId: oldFileId, newFileId: newFileId, newRemotePath: newRemotePath, newName: newName, newParentId: newParentId, sourceRemotePath: sourceRemotePath)
    }
    
    public func hasPendingUpload(fileId: String) -> Bool {
        queue.hasPendingUpload(fileId: fileId)
    }

    public func removePendingUploads(for fileId: String) {
        queue.removePendingUploads(for: fileId)
    }

    public func hasPendingOperation(fileId: String) -> Bool {
        queue.hasPendingOperation(fileId: fileId)
    }

    /// Returns true if any object in `objectIds` has a non-terminal v2 WAL row
    /// (`phase NOT IN ('succeeded', 'cancelled')` — covers `prepared`, `committed`,
    /// `sending`, `blocked`, `failed`, and any unknown future phase). Fails closed
    /// (returns true) when `sync_operations_wal` cannot be read so warnings are never masked.
    public func hasUnresolvedWALOperation(objectIds: Set<String>) -> Bool {
        guard !objectIds.isEmpty, let vaultId, let db = syncDatabase else { return false }
        var normalized = Set<String>()
        normalized.reserveCapacity(objectIds.count * 2)
        for id in objectIds {
            normalized.insert(id)
            normalized.insert(id.hasPrefix("/") ? String(id.dropFirst()) : "/\(id)")
        }
        do {
            // The overwhelmingly common per-object check (including listing
            // reconciliation) must not scan every outstanding upload. Preserve
            // one SQLite snapshot for larger subtree sets via the original scan.
            if normalized.count <= 256 {
                let ids = Array(normalized)
                let placeholders = Array(repeating: "?", count: ids.count).joined(separator: ",")
                let exact = try SQLiteStatement(db: try db.getHandle(), sql: """
                    SELECT 1 FROM sync_operations_wal INDEXED BY idx_wal_object
                    WHERE vault_id = ? AND object_id IN (\(placeholders))
                      AND phase NOT IN ('succeeded', 'cancelled') LIMIT 1;
                    """)
                exact.bindText(vaultId, at: 1)
                for (offset, id) in ids.enumerated() { exact.bindText(id, at: Int32(offset + 2)) }
                let code = exact.step()
                if code == SQLiteStatement.rowCode { return true }
                if code == SQLiteStatement.doneCode { return false }
                Logger.shared.error(.sync, "Cannot inspect indexed exact unresolved WAL operations (SQLite \(code)); failing closed")
                return true
            }
            let stmt = try SQLiteStatement(db: try db.getHandle(), sql: """
                SELECT object_id FROM sync_operations_wal
                WHERE vault_id = ? AND phase NOT IN ('succeeded', 'cancelled');
                """)
            stmt.bindText(vaultId, at: 1)
            while true {
                let code = stmt.step()
                if code == SQLiteStatement.doneCode { return false }
                guard code == SQLiteStatement.rowCode else {
                    Logger.shared.error(.sync, "Cannot inspect unresolved WAL operations (SQLite \(code)); failing closed")
                    return true
                }
                let objectId = stmt.columnText(at: 0)
                if normalized.contains(objectId) { return true }
            }
        } catch {
            Logger.shared.error(.sync, "Cannot inspect unresolved WAL operations: \(error.localizedDescription); failing closed")
            return true
        }
    }
    
    public func getSyncQueueCount() -> Int {
        queue.getCount()
    }
    

}
