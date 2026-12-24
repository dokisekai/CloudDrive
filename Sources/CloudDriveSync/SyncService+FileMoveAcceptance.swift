import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

struct FileMoveRevisionPendingError: Error, LocalizedError {
    let detail: String
    init(detail: String = "Remote move committed; destination revision remains unverified (read-only proof pending)") { self.detail = detail }
    var errorDescription: String? { detail }
}

extension SyncService {
    func committedMoveSourceRevision(_ m: SyncFileMoveAcceptance) throws -> String? {
        guard let db = syncDatabase else { throw SyncError.operationFailed("Move proof database unavailable") }
        let s = try SQLiteStatement(db: db.getHandle(), sql: "SELECT committed_source_etag FROM sync_namespace_file_moves WHERE vault_id=? AND operation_id=? AND acceptance_id=? AND stable_id=? AND source_path=? AND target_path=?;")
        s.bindText(m.vaultId, at: 1); s.bindText(m.operationId, at: 2); s.bindText(m.acceptanceId, at: 3)
        s.bindText(m.stableId, at: 4); s.bindText(m.sourcePath, at: 5); s.bindText(m.targetPath, at: 6)
        guard s.step() == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Move proof identity unavailable") }
        return s.columnOptionalText(at: 0)
    }

    func recordMoveCommittedWithoutRevision(_ m: SyncFileMoveAcceptance, sourceRevision: String) throws {
        guard let db = syncDatabase else { throw SyncError.operationFailed("Move proof database unavailable") }
        try withJournalCommit {
            try db.withTransaction {
                let handle = try db.getHandle()
                let s = try SQLiteStatement(db: handle, sql: "UPDATE sync_namespace_file_moves SET committed_source_etag=? WHERE vault_id=? AND operation_id=? AND acceptance_id=? AND stable_id=? AND source_path=? AND target_path=? AND (committed_source_etag IS NULL OR committed_source_etag=?);")
                s.bindText(sourceRevision, at: 1); s.bindText(m.vaultId, at: 2); s.bindText(m.operationId, at: 3); s.bindText(m.acceptanceId, at: 4)
                s.bindText(m.stableId, at: 5); s.bindText(m.sourcePath, at: 6); s.bindText(m.targetPath, at: 7); s.bindText(sourceRevision, at: 8)
                guard s.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: handle) == 1 else { throw SyncError.operationFailed("Cannot preserve committed move proof") }
            }
        }
        Logger.shared.warning(.sync, "MOVE server confirmed operation=\(m.operationId); destination revision missing, no reissue")
    }

    /// Only a confirmed predecessor upload for the exact old owner/path may
    /// provide the authenticated cleartext generation for an opaque-tag MOVE.
    func confirmedMoveSourcePayload(_ m:SyncFileMoveAcceptance,sourceRevision:String) throws -> (size:Int64,sha256:String)? {
        guard let predecessor=m.predecessorOperationId,let db=syncDatabase else {return nil}
        let s=try SQLiteStatement(db:db.getHandle(),sql:"""
            SELECT w.payload_size,w.payload_hash,a.confirmed_etag FROM sync_namespace_acceptances a
            JOIN sync_operations_wal w ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id AND w.object_id=a.object_id AND w.source_stable_id=a.source_stable_id
            WHERE a.operation_id=? AND a.vault_id=? AND a.object_id=? AND a.source_stable_id=?
              AND a.current_target_path=? AND w.target_path=? AND a.state='confirmed' AND w.phase='succeeded'
              AND a.operation_type IN ('createFile','modifyContent') AND w.operation_type=a.operation_type;
            """)
        s.bindText(predecessor,at:1);s.bindText(m.vaultId,at:2);s.bindText(m.objectId,at:3);s.bindText(m.stableId,at:4)
        s.bindText(m.sourcePath,at:5);s.bindText(m.sourcePath,at:6)
        guard s.step()==SQLiteStatement.rowCode,let hash=s.columnOptionalText(at:1),hash.count==64,
              hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              ContentRevision.sameStrongETag(s.columnOptionalText(at:2),sourceRevision) else {return nil}
        let size=s.columnInt64(at:0);guard size>=0,s.step()==SQLiteStatement.doneCode else {return nil}
        return (size,hash)
    }

    func proveCommittedFileMoveRevision(_ movement: SyncFileMoveAcceptance, sourceRevision: String, storage: StorageClient) async throws -> String {
        // This is only a read-only recovery of our durable successful MOVE
        // receipt; never infer ownership from path, size or opaque ETag alone.
        guard ContentRevision.sameStrongETag(try committedMoveSourceRevision(movement),sourceRevision),
              try await storage.currentResource(path: movement.sourcePath) == nil,
              let target = try await storage.currentResource(path: movement.targetPath), !target.isDirectory,
              let tag = try? StorageContentVerification.mutationETag(target.etag, required: true) else {throw FileMoveRevisionPendingError()}
        if storage.hasPathIndependentStrongContentRevision,sourceRevision.hasPrefix("\"sha256-"),sourceRevision.count==73,tag==sourceRevision {return tag}
        guard let payload=try confirmedMoveSourcePayload(movement,sourceRevision:sourceRevision),
              let vfs=activeVFS,vfs.vaultId==movement.vaultId,vfs.isEncrypted,
              try vfs.resolveItemIdentifier(movement.stableId)==movement.objectId,
              try await vfs.verifyCommittedMovePayload(remotePath:movement.targetPath,expectedETag:tag,cleartextSize:payload.size,sha256:payload.sha256),
              try await storage.currentResource(path:movement.sourcePath)==nil,
              let after=try await storage.currentResource(path:movement.targetPath),!after.isDirectory,
              ContentRevision.sameStrongETag(after.etag,tag),vfs.vaultId==movement.vaultId else {throw FileMoveRevisionPendingError()}
        return tag
    }

    func acceptQueuedFileMove(objectId: String, stableId: String, oldParentId: String, oldName: String,
                              sourcePath: String, newCanonicalId: String, newParentId: String, newName: String,
                              targetPath: String, baseETag: String?) throws -> String {
        guard FileSlotTimelineFeature.isEnabled(forVaultId: vaultId, qualifiedEncryptedStorage: productionQualifiedEncryptedAdmission) else { throw SyncError.operationFailed("Continuous file-slot admission is not enabled") }
        return try withJournalCommit {
            guard let db = syncDatabase, let vaultId, let vfs = activeVFS, vfs.vaultId == vaultId, vfs.isEncrypted,
                  sourcePath != targetPath, sourcePath.hasSuffix(".c9r"), targetPath.hasSuffix(".c9r"),
                  !stableId.isEmpty, try vfs.resolveItemIdentifier(stableId) == objectId,
                  try !vfs.isHiddenFileDeletion(objectId: objectId, stableId: stableId),
                  try vfs.recoveryUploadTarget(name: oldName, parentId: oldParentId) == sourcePath,
                  try vfs.recoveryUploadTarget(name: newName, parentId: newParentId) == targetPath else {
                throw SyncError.operationFailed("Move requires an exact visible encrypted-file owner and canonical paths")
            }
            if let existing = try fileMoveIntent(objectId: objectId, stableId: stableId, sourcePath: sourcePath, targetPath: targetPath) {
                guard let metadata = try metadataStore.getMetadataPersistent(fileId: objectId), metadata.remotePath == targetPath,
                      metadata.name == newName, metadata.parentId == newParentId else { throw SyncError.operationFailed("Accepted file move not yet converged") }
                return existing.acceptanceId
            }
            guard let current = try metadataStore.getMetadataPersistent(fileId: objectId), !current.isDirectory,
                  current.name == oldName, current.parentId == oldParentId, current.remotePath == sourcePath else {
                throw SyncError.operationFailed("Move source presentation changed")
            }
            let managedTarget=try vfs.isManagedFileSlot(remotePath:targetPath)
            let hidden=try vfs.hiddenFileSlotOwners(remotePath:targetPath)
            let targetReleases=try FileMoveTargetAuthority(db:db,vaultId:vaultId).capture(targetPath:targetPath,
                sourceOwner:objectId,sourceStable:stableId,managedTarget:managedTarget,hidden:hidden)
            let latest = try fileOwnerPredecessor(objectId: objectId, stableId: stableId, canonicalPath: sourcePath)
            let baseline = StorageContentVerification.managedMoveBaseline(accepted: baseETag, observed: current.remoteETag)
            guard latest != nil || baseline != nil else { throw SyncError.operationFailed("No verified source revision for move") }
            let movement = SyncFileMoveAcceptance(acceptanceId: UUID().uuidString, vaultId: vaultId, objectId: objectId, stableId: stableId,
                oldParentId: oldParentId, oldName: oldName, sourcePath: sourcePath, newCanonicalId: newCanonicalId,
                newParentId: newParentId, newName: newName, targetPath: targetPath, baseETag: baseline, predecessorOperationId: latest,
                operationId: UUID().uuidString, generationId: UUID().uuidString, legacyItemId: UUID().uuidString, createdAt: Date(),
                targetReleases: targetReleases.isEmpty ? nil : targetReleases)
            try queue.persistCommitEntry(SyncCommitEntry(id: movement.journalId, kind: .fileMoveAcceptance, fileMoveAcceptance: movement))
            try replayFileMoveAcceptance(movement, vfs: vfs)
            return movement.acceptanceId
        }
    }

    func replayFileMoveAcceptance(_ m: SyncFileMoveAcceptance, vfs: any SyncVaultAccess) throws {
        guard let db = syncDatabase, vaultId == m.vaultId, vfs.vaultId == m.vaultId, vfs.isEncrypted,
              try vfs.resolveItemIdentifier(m.stableId) == m.objectId else { throw SyncError.operationFailed("Accepted file move owner changed") }
        try SyncGenerationCommitter(syncDatabase: db, vaultId: m.vaultId).prepareFileMoveAcceptance(m)
        guard let metadata = try metadataStore.getMetadataPersistent(fileId: m.objectId), !metadata.isDirectory else { throw SyncError.operationFailed("File move metadata unavailable") }
        if metadata.remotePath == m.sourcePath, metadata.name == m.oldName, metadata.parentId == m.oldParentId {
            let moved = FileMetadata(fileId: m.objectId, name: m.newName, parentId: m.newParentId, isDirectory: false,
                syncStatus: .pendingMove, localPath: metadata.localPath, remotePath: m.targetPath, size: metadata.size,
                localModifiedAt: metadata.localModifiedAt, remoteModifiedAt: metadata.remoteModifiedAt,
                etag: metadata.etag, remoteETag: metadata.remoteETag, downloadProgress: metadata.downloadProgress,
                uploadProgress: metadata.uploadProgress, transferSpeed: metadata.transferSpeed, lastSyncTime: metadata.lastSyncTime)
            try metadataStore.updateMetadataPersistent(moved)
        } else if metadata.remotePath != m.targetPath || metadata.name != m.newName || metadata.parentId != m.newParentId {
            throw SyncError.operationFailed("File move metadata belongs to a different presentation")
        }
        let operation = SyncOperation.move(itemId: m.objectId, sourceRemotePath: m.sourcePath, targetRemotePath: m.targetPath)
        let item = SyncQueueItem(id: m.legacyItemId, operation: operation, createdAt: m.createdAt, expectedETag: m.baseETag,
                                 vaultId: m.vaultId, sourceStableId: m.stableId)
        try queue.conn.withTransaction {
            if let existing = try queue.itemsForFilesPersistent(fileIds: [m.objectId], excludeId: "").first(where: { $0.id == m.legacyItemId }) {
                guard try acceptedFileMove(item: existing) == m, existing.startedAt == nil,
                      try queue.walOperationId(forLegacyItem: existing.id) == m.operationId else { throw SyncError.operationFailed("File move mirror identity changed") }
            } else { try queue.insertAcceptedItem(item, explicitWALOperationId: m.operationId) }
        }
        try vfs.moveManagedFileOwner(id: m.objectId, expectedStableId: m.stableId, oldRemotePath: m.sourcePath,
            newCanonicalId: m.newCanonicalId, newParentId: m.newParentId, newName: m.newName, newRemotePath: m.targetPath,
            targetHiddenOwners:m.targetHiddenOwners)
        try SyncGenerationCommitter(syncDatabase: db, vaultId: m.vaultId).activateFileMoveAcceptance(m)
        try queue.conn.withTransaction {
            try queue.removeCommitEntry(id: m.journalId)
            try queue.removeRelocationGate(relocationId: m.acceptanceId)
        }
    }

    private func fileMoveIntent(objectId: String, stableId: String, sourcePath: String, targetPath: String) throws -> SyncFileMoveAcceptance? {
        guard let db = syncDatabase, let vaultId else { return nil }
        let s = try SQLiteStatement(db: db.getHandle(), sql: "SELECT m.intent_json FROM sync_namespace_file_moves m JOIN sync_namespace_acceptances a ON a.operation_id=m.operation_id WHERE m.vault_id=? AND m.object_id=? AND m.stable_id=? AND m.source_path=? AND m.target_path=? AND a.state NOT IN ('confirmed','cancelled');")
        s.bindText(vaultId, at: 1); s.bindText(objectId, at: 2); s.bindText(stableId, at: 3); s.bindText(sourcePath, at: 4); s.bindText(targetPath, at: 5)
        let code = s.step(); if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect file move intent") }
        let movement = try JSONDecoder().decode(SyncFileMoveAcceptance.self, from: Data(s.columnText(at: 0).utf8))
        guard s.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Multiple matching move intents") }
        return movement
    }

    func acceptedFileMove(item: SyncQueueItem) throws -> SyncFileMoveAcceptance? {
        guard let db = syncDatabase, let vaultId else { return nil }
        let s = try SQLiteStatement(db: db.getHandle(), sql: "SELECT intent_json FROM sync_namespace_file_moves WHERE vault_id=? AND (legacy_item_id=? OR operation_id=?);")
        s.bindText(vaultId, at: 1); s.bindText(item.id, at: 2); s.bindText(item.id, at: 3)
        let code = s.step(); if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect exact file move") }
        let m = try JSONDecoder().decode(SyncFileMoveAcceptance.self, from: Data(s.columnText(at: 0).utf8))
        guard case .move(let object, let source, let target) = item.operation,
              object == m.objectId, item.sourceStableId == m.stableId, source == m.sourcePath, target == m.targetPath else { throw SyncError.operationFailed("File move identity mismatch") }
        return m
    }

    func legacyFileMoveWALTwin(for item: SyncQueueItem) throws -> SyncWALCompletion? {
        guard let movement = try acceptedFileMove(item: item), let db = syncDatabase else { return nil }
        guard try queue.walOperationId(forLegacyItem: item.id) == movement.operationId else { throw SyncError.operationFailed("File move WAL link changed") }
        let s = try SQLiteStatement(db: db.getHandle(), sql: "SELECT 1 FROM sync_operations_wal WHERE vault_id=? AND operation_id=? AND generation=? AND object_id=? AND source_stable_id=? AND source_path=? AND target_path=? AND operation_type='move' AND phase IN ('committed','sending');")
        s.bindText(movement.vaultId, at: 1); s.bindText(movement.operationId, at: 2); s.bindText(movement.generationId, at: 3); s.bindText(movement.objectId, at: 4); s.bindText(movement.stableId, at: 5); s.bindText(movement.sourcePath, at: 6); s.bindText(movement.targetPath, at: 7)
        guard s.step() == SQLiteStatement.rowCode else { throw SyncError.operationFailed("File move WAL identity changed") }
        return SyncWALCompletion(operationId: movement.operationId, objectId: movement.objectId, generationId: movement.generationId, operationType: "move")
    }
}
