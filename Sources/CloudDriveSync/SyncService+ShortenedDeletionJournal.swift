import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

private struct ShortenedDeleteIntent: Codable, Equatable {
    let operationId: String
    let legacyItemId: String?
    let generationId: String?
    let vaultId: String
    let objectId: String
    let stableId: String?
    let proof: ShortenedDeletionProof
}

extension SyncService {
    private func exactShortenedDeletionTag(_ item:SyncQueueItem) throws -> String? {
        if let accepted=try acceptedFileDeletion(item:item) { return try exactAcceptedDeletionRevision(accepted) }
        guard item.expectedETag != "*" else {return nil}
        return ContentRevision.canonicalStrongETag(item.expectedETag)
    }

    private func shortenedIntent(for item: SyncQueueItem) throws -> (ShortenedDeleteIntent, String)? {
        guard let db = syncDatabase, let vaultId else { return nil }
        let s = try SQLiteStatement(db: db.getHandle(), sql: "SELECT intent_json,phase FROM sync_shortened_delete_proofs WHERE vault_id=? AND (operation_id=? OR legacy_item_id=?);")
        s.bindText(vaultId, at: 1); s.bindText(item.id, at: 2); s.bindText(item.id, at: 3)
        let code = s.step(); if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect shortened file delete proof") }
        let intent = try JSONDecoder().decode(ShortenedDeleteIntent.self, from: Data(s.columnText(at: 0).utf8))
        let phase = s.columnText(at: 1)
        guard s.step() == SQLiteStatement.doneCode, intent.vaultId == vaultId,
              intent.objectId == item.operation.fileId, intent.stableId == item.sourceStableId,
              intent.proof.contentsPath == item.operation.remotePath,
              try exactShortenedDeletionTag(item) == intent.proof.contentETag else {
            throw SyncError.operationFailed("Shortened delete exact operation ownership changed")
        }
        if item.id != intent.operationId, let gen = intent.generationId {
            guard let twin = try legacyDeleteWALTwin(for: item), twin.operationId == intent.operationId,
                  twin.generationId == gen else { throw SyncError.operationFailed("Shortened delete WAL linkage changed") }
        }
        return (intent, phase)
    }

    func acceptedShortenedStageUnused(_ item: SyncQueueItem) throws -> Bool {
        try shortenedIntent(for: item)?.0.proof.externalStageUnused == true
    }

    /// Capture immutable sidecar evidence before a single content DELETE. This
    /// method is used only for a newly selected intentional deletion; a historic
    /// unknown claim with no saved proof never creates one retroactively.
    private func prepareShortenedDeleteIntent(_ item: SyncQueueItem, vfs: any SyncVaultAccess) async throws -> (ShortenedDeleteIntent, String) {
        guard let db = syncDatabase, let vaultId, let path = item.operation.remotePath,
              Self.shortenedFileWrapper(path) != nil,
              let tag = try exactShortenedDeletionTag(item),
              vfs.isEncrypted, vfs.vaultId == vaultId else { throw StorageError.indeterminateMutation("Shortened file deletion has no exact accepted contents revision") }
        let identity: (operationId: String, legacyId: String?, generationId: String?)
        if let twin = try legacyDeleteWALTwin(for: item) {
            identity = (twin.operationId, item.id, twin.generationId)
        } else {
            let w = try SQLiteStatement(db: db.getHandle(), sql: "SELECT generation,object_id,target_path,source_stable_id,operation_type FROM sync_operations_wal WHERE operation_id=? AND vault_id=?;")
            w.bindText(item.id, at: 1); w.bindText(vaultId, at: 2)
            let code = w.step()
            if code == SQLiteStatement.rowCode {
                guard w.columnText(at: 1) == item.operation.fileId, w.columnText(at: 2) == path,
                      w.columnOptionalText(at: 3) == item.sourceStableId, w.columnText(at: 4) == "delete" else { throw SyncError.operationFailed("Shortened delete WAL owner mismatch") }
                identity = (item.id, try queue.legacyItemId(forWALOperation: item.id), w.columnText(at: 0))
            } else if code == SQLiteStatement.doneCode {
                guard try queue.itemsForFilesPersistent(fileIds: [item.operation.fileId], excludeId: "").contains(where: { $0.id == item.id && $0.sourceStableId == item.sourceStableId }) else { throw SyncError.operationFailed("Shortened delete accepted row missing") }
                identity = (item.id, item.id, nil)
            } else { throw SyncError.operationFailed("Cannot inspect shortened deletion WAL identity") }
        }
        let proof = try await vfs.prepareShortenedDeletionProof(contentsPath: path, expectedETag: tag)
        guard proof.contentsPath == path, proof.contentETag == tag else { throw SyncError.operationFailed("Shortened delete proof does not match accepted contents") }
        let intent = ShortenedDeleteIntent(operationId: identity.operationId, legacyItemId: identity.legacyId, generationId: identity.generationId,
            vaultId: vaultId, objectId: item.operation.fileId, stableId: item.sourceStableId, proof: proof)
        try withJournalCommit {
            try db.withTransaction {
                let s = try SQLiteStatement(db: db.getHandle(), sql: "INSERT INTO sync_shortened_delete_proofs(operation_id,legacy_item_id,vault_id,object_id,source_stable_id,contents_path,intent_json,phase) VALUES (?,?,?,?,?,?,?,'prepared');")
                s.bindText(identity.operationId, at: 1); s.bindOptionalText(identity.legacyId, at: 2); s.bindText(vaultId, at: 3)
                s.bindText(intent.objectId, at: 4); s.bindOptionalText(intent.stableId, at: 5); s.bindText(path, at: 6)
                s.bindText(String(decoding: try JSONEncoder().encode(intent), as: UTF8.self), at: 7)
                guard s.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist accepted shortened deletion proof") }
            }
        }
        return (intent, "prepared")
    }

    private func advanceShortenedDelete(_ intent: ShortenedDeleteIntent, from old: String, to new: String) throws {
        guard let db = syncDatabase else { throw SyncError.operationFailed("Shortened delete proof store unavailable") }
        try withJournalCommit {
            try db.withTransaction {
                let handle = try db.getHandle()
                let s = try SQLiteStatement(db: handle, sql: "UPDATE sync_shortened_delete_proofs SET phase=? WHERE operation_id=? AND vault_id=? AND contents_path=? AND phase=?;")
                s.bindText(new, at: 1); s.bindText(intent.operationId, at: 2); s.bindText(intent.vaultId, at: 3); s.bindText(intent.proof.contentsPath, at: 4); s.bindText(old, at: 5)
                guard s.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: handle) == 1 else { throw SyncError.operationFailed("Shortened delete proof phase changed") }
            }
        }
    }

    private func shortenedPathAbsent(_ path: String, storage: StorageClient) async throws -> Bool {
        do { return try await storage.currentResource(path: path) == nil }
        catch StorageError.notFound { return true }
        catch StorageError.serverError(let code, _) where code == 404 { return true }
    }

    private func executeShortenedDeletion(_ intent: ShortenedDeleteIntent, phase: String, vfs: any SyncVaultAccess, storage: StorageClient) async throws {
        var current = phase
        if current == "prepared" {
            // Durable before first DELETE. Once attempted, a process restart may
            // prove absence but cannot issue a blind second content deletion.
            try advanceShortenedDelete(intent, from: "prepared", to: "contentAttempted")
            try await vfs.deleteShortenedContents(proof: intent.proof)
            guard try await shortenedPathAbsent(intent.proof.contentsPath, storage: storage) else { throw StorageError.indeterminateMutation("Original shortened contents deletion not confirmed") }
            try advanceShortenedDelete(intent, from: "contentAttempted", to: "contentConfirmed")
            current = "contentConfirmed"
        } else if current == "contentAttempted" {
            guard try await shortenedPathAbsent(intent.proof.contentsPath, storage: storage) else { throw StorageError.indeterminateMutation("Original shortened contents remain; no repeated DELETE") }
            try advanceShortenedDelete(intent, from: "contentAttempted", to: "contentConfirmed")
            current = "contentConfirmed"
        }
        if current == "contentConfirmed" || current == "cleanupAttempted" {
            let first = current == "contentConfirmed"
            if first { try advanceShortenedDelete(intent, from: "contentConfirmed", to: "cleanupAttempted") }
            // Only the stored sidecar revision/exact bytes and deterministic
            // cleanup stage are authorized. A cold attempt does not repeat the
            // sidecar DELETE even if its current tag happens to match.
            try await vfs.cleanupShortenedDeletion(proof: intent.proof, allowSidecarDelete: first)
            guard try await shortenedPathAbsent(intent.proof.contentsPath, storage: storage),
                  try await shortenedPathAbsent(intent.proof.wrapperPath, storage: storage),
                  try await storage.isExternalCleanupStageClear(path: intent.proof.stagePath, knownUnusedByAcceptedDriver: intent.proof.externalStageUnused == true) else { throw StorageError.indeterminateMutation("Shortened deletion cleanup remains unverified") }
            try advanceShortenedDelete(intent, from: "cleanupAttempted", to: "finished")
            current = "finished"
        }
        guard current == "finished" else { throw SyncError.operationFailed("Unknown shortened deletion proof phase") }
    }

    func executeNewShortenedDeletion(_ item: SyncQueueItem, vfs: any SyncVaultAccess, storage: StorageClient) async throws {
        if let (intent, phase) = try shortenedIntent(for: item) {
            try await executeShortenedDeletion(intent, phase: phase, vfs: vfs, storage: storage)
            return
        }
        let (intent, phase) = try await prepareShortenedDeleteIntent(item, vfs: vfs)
        try await executeShortenedDeletion(intent, phase: phase, vfs: vfs, storage: storage)
    }

    /// A cold claim may resume ONLY the recorded original proof. No evidence
    /// means the pre-existing read-only deletion reconciliation remains in charge.
    func resumeShortenedDeletionIfJournaled(_ item: SyncQueueItem) async throws {
        guard let path = item.operation.remotePath, Self.shortenedFileWrapper(path) != nil else {return}
        if let (intent,phase)=try shortenedIntent(for:item) {
            guard let vfs=activeVFS,vfs.isEncrypted,vfs.vaultId==intent.vaultId,let storage=getStorageClient() else {throw SyncError.operationFailed("Shortened deletion proof awaits vault")}
            let admission=try vfs.acquireQueuedNamespaceAdmission(operation:item.operation,sourceStableId:item.sourceStableId)
            defer{admission?.release()}
            try await executeShortenedDeletion(intent,phase:phase,vfs:vfs,storage:storage)
            return
        }
        // Experimental same-owner shortened deletes were never accepted by
        // the old generic path. Their newly required phase proof precedes every
        // network DELETE; absence of that proof is safe only on this exact
        // typed acceptance, and never on historical ordinary rows.
        if let accepted=try acceptedFileDeletion(item:item) {
            guard let vfs=activeVFS,vfs.vaultId==accepted.vaultId,vfs.isEncrypted,
                  try vfs.isHiddenFileDeletion(objectId:accepted.objectId,stableId:accepted.stableId),
                  let storage=getStorageClient() else {throw SyncError.operationFailed("Accepted shortened deletion awaits owner")}
            let admission=try vfs.acquireQueuedNamespaceAdmission(operation:item.operation,sourceStableId:item.sourceStableId)
            defer{admission?.release()}
            try await blockRestorableShortenedDeletionConflictIfPresent(item, accepted: accepted, vfs: vfs, storage: storage)
            try await executeNewShortenedDeletion(item,vfs:vfs,storage:storage)
        }
    }

    /// An accepted shortened-file delete cannot dispatch any remote mutation
    /// before it durably records its wrapper proof. If that proof is absent,
    /// authenticate the complete *current* wrapper and exact canonical logical
    /// name read-only. A newer revision is then safe to restore, never delete.
    /// If a proof or cleanup stage exists, keep the old task paused instead.
    func blockRestorableShortenedDeletionConflictIfPresent(_ item: SyncQueueItem,
        accepted: SyncFileDeleteAcceptance, vfs: any SyncVaultAccess, storage: StorageClient) async throws {
        guard try shortenedIntent(for: item) == nil,
              try acceptedFileDeletion(item: item) == accepted,
              try matchesAcceptedDeletionOwner(item, walOperationId: accepted.operationId),
              try vfs.isHiddenFileDeletion(objectId: accepted.objectId, stableId: accepted.stableId),
              try !queue.hasReplayableCompletion(operationId: item.id) else { return }
        let old = try exactAcceptedDeletionRevision(accepted)
        guard let current = try await storage.currentResource(path: accepted.targetPath), !current.isDirectory,
              let fresh = ContentRevision.canonicalStrongETag(current.etag), fresh != "\"*\"",
              !ContentRevision.sameStrongETag(old, fresh) else { return }
        try assertNoDeletionProofMutations(item: item, descendants: [], legacyItemId: accepted.legacyItemId,
                                           walOperationId: accepted.operationId)
        guard let oldStage = try vfs.shortenedDeletionStagePath(contentsPath: accepted.targetPath, expectedETag: old),
              try await storage.isExternalCleanupStageClear(path: oldStage, knownUnusedByAcceptedDriver: storage.externalCleanupStageUnused) else {
            throw StorageError.indeterminateMutation("Shortened delete conflict has a retained cleanup stage")
        }
        let proof = try await vfs.prepareShortenedDeletionProof(contentsPath: accepted.targetPath, expectedETag: fresh)
        guard proof.contentsPath == accepted.targetPath, proof.contentETag == fresh,
              let observed = try await vfs.readFileDeletionConflict(name: accepted.name, parentId: accepted.parentId, remotePath: accepted.targetPath),
              !observed.isDirectory, observed.remotePath == accepted.targetPath,
              ContentRevision.sameStrongETag(observed.etag, fresh),
              try shortenedIntent(for: item) == nil,
              try matchesAcceptedDeletionOwner(item, walOperationId: accepted.operationId) else {
            throw StorageError.indeterminateMutation("Current shortened file owner cannot be safely restored")
        }
        try blockVerifiedFileDeletionRevisionConflict(accepted, item: item)
        throw InterruptedOrdinaryDeleteBlocked()
    }
}
