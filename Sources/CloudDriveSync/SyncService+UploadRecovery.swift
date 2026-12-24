import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence

extension SyncService {
    struct AcceptedUploadSnapshot {
        let name: String
        let parentId: String
        let size: Int64
        let modifiedAt: Date
        let localURL: URL
    }

    /// Resolve metadata owned by this exact WAL generation. Pre-v4 rows may use
    /// sync_items only while current_generation still names that same generation.
    func acceptedUploadSnapshot(for item: WALQueueItem) throws -> AcceptedUploadSnapshot {
        let generationOwnsCurrentItem = item.currentGeneration == item.generation
        guard let name = item.acceptedName ?? (generationOwnsCurrentItem ? item.name : nil),
              let modifiedAt = item.localModifiedAt,
              let payloadPath = item.payloadPath, !payloadPath.isEmpty,
              item.contentSize >= 0, item.payloadSize == item.contentSize else {
            throw SyncError.operationFailed("Accepted WAL upload metadata is unavailable for its generation")
        }
        return AcceptedUploadSnapshot(
            name: name, parentId: try acceptedWALUploadParent(item), size: item.contentSize,
            modifiedAt: modifiedAt, localURL: URL(fileURLWithPath: payloadPath))
    }

    func acceptedUploadSnapshot(for item: SyncQueueItem) throws -> AcceptedUploadSnapshot {
        let localPath: String
        let name: String
        let parentId: String
        switch item.operation {
        case .upload(_, let path, let remotePath):
            localPath = path
            name = URL(fileURLWithPath: remotePath).lastPathComponent
            parentId = URL(fileURLWithPath: remotePath).deletingLastPathComponent().path
        case .encryptedUpload(_, let acceptedName, let acceptedParentId, let path, _):
            localPath = path
            name = acceptedName
            parentId = acceptedParentId
        default:
            throw SyncError.operationFailed("Accepted upload metadata is valid only for uploads")
        }
        guard let size = item.acceptedSize, size >= 0,
              let modifiedAt = item.acceptedModifiedAt else {
            throw SyncError.operationFailed("Accepted legacy upload metadata is unavailable")
        }
        return AcceptedUploadSnapshot(
            name: name, parentId: parentId, size: size, modifiedAt: modifiedAt,
            localURL: URL(fileURLWithPath: localPath))
    }

    /// Validate the immutable local payload before using it as proof input. WAL
    /// rows always have an acceptance-time SHA-256; legacy rows predate that field
    /// and rely on their immutable staging contract plus the accepted size.
    func validateAcceptedPayload(_ snapshot: AcceptedUploadSnapshot,
                                 payloadHash: String?, hashRequired: Bool) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: snapshot.localURL.path)
        guard let size = (attributes[.size] as? NSNumber)?.int64Value,
              size == snapshot.size else {
            throw SyncError.operationFailed("Accepted upload payload size changed")
        }
        guard let expectedHash = payloadHash?.lowercased(), !expectedHash.isEmpty else {
            if hashRequired {
                throw SyncError.operationFailed("Accepted WAL upload payload hash is missing")
            }
            return
        }
        let bytes = try Data(contentsOf: snapshot.localURL, options: .mappedIfSafe)
        let actualHash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard actualHash == expectedHash else {
            throw SyncError.operationFailed("Accepted upload payload hash changed")
        }
    }

    /// Prove the accepted bytes against exactly one strong remote revision. Nil is
    /// not a negative remote probe: it means ownership is unproven and the claimed
    /// operation must remain untouched. No VFS/cache/metadata publication occurs here.
    func proveAcceptedUpload(operation: SyncOperation, snapshot: AcceptedUploadSnapshot,
                             payloadHash: String?, hashRequired: Bool) async throws -> QueueResult? {
        try validateAcceptedPayload(snapshot, payloadHash: payloadHash, hashRequired: hashRequired)
        let context = contextLock.withLock { (storageClient, configuredVFS) }
        var result = QueueResult()
        switch operation {
        case .upload(let fileId, _, let remotePath):
            guard let storage = context.0,
                  let provenETag = try await storage.verifyUploadedContent(
                    localURL: snapshot.localURL, remotePath: remotePath),
                  Self.isStrongProvenETag(provenETag) else { return nil }
            let confirmed = VirtualFileItem(
                id: fileId, name: snapshot.name, isDirectory: false,
                size: snapshot.size, modifiedAt: snapshot.modifiedAt,
                parentId: snapshot.parentId, syncStatus: .pendingUpload,
                localPath: snapshot.localURL.path, remotePath: remotePath, etag: provenETag)
            result.etag = provenETag
            result.remotePath = remotePath
            result.replacement = confirmed
        case .encryptedUpload(let fileId, _, _, _, let operationVaultId):
            guard let vfs = context.1, vfs.isEncrypted, vfs.vaultId == operationVaultId,
                  let proven = try await vfs.verifyUploadForSync(
                    localURL: snapshot.localURL, name: snapshot.name, parentId: snapshot.parentId,
                    acceptedSize: snapshot.size, acceptedModifiedAt: snapshot.modifiedAt),
                  let provenETag = proven.etag, Self.isStrongProvenETag(provenETag),
                  let remotePath = proven.remotePath, !remotePath.isEmpty,
                  !proven.isDirectory, proven.name == snapshot.name,
                  proven.parentId == snapshot.parentId, proven.size == snapshot.size,
                  proven.modifiedAt == snapshot.modifiedAt else { return nil }
            // The proof API itself is remote-only. Once proof succeeds, the receipt
            // may truthfully retain the already-existing immutable local payload.
            let confirmed = VirtualFileItem(
                id: proven.id, name: proven.name, isDirectory: false,
                size: proven.size, modifiedAt: proven.modifiedAt,
                parentId: proven.parentId, syncStatus: .pendingUpload,
                localPath: snapshot.localURL.path, remotePath: remotePath, etag: provenETag)
            _ = fileId // Ownership is reconciled only from sourceStableId in the receipt.
            result.etag = provenETag
            result.remotePath = remotePath
            result.replacement = confirmed
        default:
            throw SyncError.operationFailed("Remote content proof is valid only for uploads")
        }
        result.stagedPath = stagedPath(snapshot.localURL.path)
        return result
    }

    private static func isStrongProvenETag(_ tag: String) -> Bool {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        return !trimmed.isEmpty && !trimmed.hasPrefix("W/") && trimmed != "*"
    }

    func acceptedMetadataFallback(for operation: SyncOperation,
                                  snapshot: AcceptedUploadSnapshot) -> FileMetadata {
        let remotePath: String?
        switch operation {
        case .upload(_, _, let path): remotePath = path
        default: remotePath = nil
        }
        return FileMetadata(
            fileId: operation.fileId, name: snapshot.name, parentId: snapshot.parentId,
            isDirectory: false, syncStatus: .pendingUpload,
            localPath: snapshot.localURL.path, remotePath: remotePath,
            size: snapshot.size, localModifiedAt: snapshot.modifiedAt)
    }

    /// Immutable, exact generation proof. The path key is insufficient: the
    /// durable reverse link, stable identity, and accepted generation must agree.
    private struct RecoveryGeneration {
        let target: String
        let payloadHash: String
        let payloadPath: String
        let size: Int64
        let phase: String
        let current: String?
        let expected: String?
    }

    private func recoveryGeneration(_ wal: SyncWALCompletion, stable: String) throws -> RecoveryGeneration? {
        guard let db = syncDatabase, let vid = vaultId else { return nil }
        let stmt = try SQLiteStatement(db: db.getHandle(), sql: """
            SELECT w.target_path, g.sha256, g.payload_path, g.size, w.phase,
                   s.current_generation, w.expected_base_etag
            FROM sync_operations_wal w JOIN item_generations g
              ON g.generation_id=w.generation AND g.vault_id=w.vault_id AND g.object_id=w.object_id
            LEFT JOIN sync_items s ON s.vault_id=w.vault_id AND s.object_id=w.object_id
            WHERE w.vault_id=? AND w.operation_id=? AND w.object_id=? AND w.generation=?
              AND w.operation_type=? AND w.source_stable_id=?;
            """)
        stmt.bindText(vid, at: 1); stmt.bindText(wal.operationId, at: 2)
        stmt.bindText(wal.objectId, at: 3); stmt.bindText(wal.generationId, at: 4)
        stmt.bindText(wal.operationType, at: 5); stmt.bindText(stable, at: 6)
        let rc = stmt.step()
        if rc == SQLiteStatement.doneCode { return nil }
        guard rc == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot read upload recovery generation") }
        return RecoveryGeneration(target: stmt.columnText(at: 0), payloadHash: stmt.columnText(at: 1),
            payloadPath: stmt.columnText(at: 2), size: stmt.columnInt64(at: 3), phase: stmt.columnText(at: 4),
            current: stmt.columnOptionalText(at: 5), expected: stmt.columnOptionalText(at: 6))
    }

    /// Exact linked immutable generation protection for legacy-first upload.
    /// Both legacy staging and content-addressed WAL payload are independently
    /// checked against the committed hash before any wire/proof access.
    func validateLegacyLinkedUpload(_ item: SyncQueueItem, wal: SyncWALCompletion?, snapshot: AcceptedUploadSnapshot) throws -> String? {
        guard let wal, let stable = item.sourceStableId, !stable.isEmpty else { return nil }
        guard let gen = try recoveryGeneration(wal, stable: stable), gen.size == snapshot.size else {
            throw SyncError.operationFailed("Exact linked generation payload is unavailable")
        }
        try validateAcceptedPayload(snapshot, payloadHash: gen.payloadHash, hashRequired: true)
        let walPayload = AcceptedUploadSnapshot(name: snapshot.name, parentId: snapshot.parentId, size: gen.size,
            modifiedAt: snapshot.modifiedAt, localURL: URL(fileURLWithPath: gen.payloadPath))
        try validateAcceptedPayload(walPayload, payloadHash: gen.payloadHash, hashRequired: true)
        return gen.payloadHash
    }

    private func noOtherUploadMutation(_ item: SyncQueueItem, wal: SyncWALCompletion, stable: String) throws -> Bool {
        guard let db = syncDatabase, let vid = vaultId,
              try queue.itemsForFilesPersistent(fileIds: [wal.objectId], excludeId: item.id).isEmpty else { return false }
        let stmt = try SQLiteStatement(db: db.getHandle(), sql: """
            SELECT 1 FROM sync_operations_wal WHERE vault_id=? AND operation_id!=?
              AND (object_id=? OR source_stable_id=?) AND phase NOT IN ('succeeded','cancelled') LIMIT 1;
            """)
        stmt.bindText(vid, at: 1); stmt.bindText(wal.operationId, at: 2)
        stmt.bindText(wal.objectId, at: 3); stmt.bindText(stable, at: 4)
        let code = stmt.step()
        guard code == SQLiteStatement.rowCode || code == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot check competing upload operations") }
        return code == SQLiteStatement.doneCode
    }

    private func recoveryCreateHasNoTombstone(_ wal: SyncWALCompletion) throws -> Bool {
        guard let db = syncDatabase, let vid = vaultId else { return false }
        let stmt = try SQLiteStatement(db: db.getHandle(), sql:
            "SELECT 1 FROM sync_tombstones WHERE vault_id=? AND object_id=? LIMIT 1;")
        stmt.bindText(vid, at: 1); stmt.bindText(wal.objectId, at: 2)
        let rc = stmt.step()
        guard rc == SQLiteStatement.rowCode || rc == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot verify upload against tombstones") }
        return rc == SQLiteStatement.doneCode
    }

    /// A retained ordinary-file successor is not an independent replacement.
    /// Prove its exact durable dependency before allowing an original absent
    /// create to finish with create-if-absent. Other historical/mixed successors
    /// keep the older conservative refusal intact.
    private func orderedNamespaceSuccessorAllowsAbsentCreate(_ item: SyncQueueItem, wal: SyncWALCompletion,
                                                              stable: String, target: String, current: FileMetadata,
                                                              vfs: any SyncVaultAccess) throws -> Bool {
        guard let db = syncDatabase, let vid = vaultId else { return false }
        let successors = try queue.itemsForFilesPersistent(fileIds: [wal.objectId], excludeId: item.id)
        if successors.isEmpty {
            guard let original=try recoveryGeneration(wal,stable:stable),original.current==wal.generationId,
                  current.syncStatus == .pendingDelete,current.remotePath==target,
                  current.size == (try acceptedUploadSnapshot(for:item)).size else { return false }
            return try directoryDeletionOwnsCurrentSuccessor(item:item)
        }
        var ordered: [(sequence: Int64, operationId: String, item: SyncQueueItem)] = []
        for next in successors {
            guard next.sourceStableId == stable, next.startedAt == nil,
                  try !queue.hasProtectedCompletion(operationId: next.id),
                  let operationId = try queue.walOperationId(forLegacyItem: next.id) else { return false }
            let row = try SQLiteStatement(db: db.getHandle(), sql: "SELECT sequence FROM sync_namespace_acceptances WHERE operation_id=? AND vault_id=? AND source_stable_id=? AND object_id=? AND state='committed' AND attempted=0;")
            row.bindText(operationId, at: 1); row.bindText(vid, at: 2); row.bindText(stable, at: 3); row.bindText(wal.objectId, at: 4)
            guard row.step() == SQLiteStatement.rowCode else { return false }
            ordered.append((row.columnInt64(at: 0), operationId, next))
        }
        ordered.sort { $0.sequence < $1.sequence }
        let unresolved = try SQLiteStatement(db: db.getHandle(), sql: "SELECT operation_id FROM sync_operations_wal WHERE vault_id=? AND operation_id<>? AND (object_id=? OR source_stable_id=?) AND phase NOT IN ('succeeded','cancelled');")
        unresolved.bindText(vid, at: 1); unresolved.bindText(wal.operationId, at: 2); unresolved.bindText(wal.objectId, at: 3); unresolved.bindText(stable, at: 4)
        var mirrored = Set(ordered.map { $0.operationId })
        while true { let code = unresolved.step(); if code == SQLiteStatement.doneCode { break }; guard code == SQLiteStatement.rowCode, mirrored.remove(unresolved.columnText(at: 0)) != nil else { return false } }
        guard mirrored.isEmpty else { return false }
        var predecessorId = wal.operationId
        var previousPath = target
        var lastMove: SyncFileMoveAcceptance?
        var lastDeletion: SyncFileDeleteAcceptance?
        var lastUpload: AcceptedUploadSnapshot?
        var lastGeneration = wal.generationId
        var finalKind = "createFile"
        for next in ordered {
            guard lastDeletion == nil else { return false }
            let dependency = try SQLiteStatement(db: db.getHandle(), sql: """
                SELECT 1 FROM sync_namespace_acceptance_dependencies d
                JOIN sync_namespace_acceptances predecessor ON predecessor.sequence=d.predecessor_sequence
                JOIN sync_namespace_acceptances successor ON successor.sequence=d.sequence
                WHERE predecessor.operation_id=? AND successor.operation_id=? AND predecessor.vault_id=?
                  AND successor.vault_id=predecessor.vault_id AND predecessor.source_stable_id=?
                  AND successor.source_stable_id=predecessor.source_stable_id AND predecessor.current_target_path=?
                  AND successor.state='committed' LIMIT 1;
                """)
            dependency.bindText(predecessorId, at: 1); dependency.bindText(next.operationId, at: 2)
            dependency.bindText(vid, at: 3); dependency.bindText(stable, at: 4); dependency.bindText(previousPath, at: 5)
            guard dependency.step() == SQLiteStatement.rowCode else { return false }
            if let d = try acceptedFileDeletion(item: next.item) {
                guard d.predecessorOperationId == predecessorId, d.targetPath == previousPath,
                      d.objectId == wal.objectId else { return false }
                lastDeletion = d
                finalKind = "delete"
            } else if let m = try acceptedFileMove(item: next.item) {
                guard m.predecessorOperationId == predecessorId, m.sourcePath == previousPath,
                      m.objectId == wal.objectId else { return false }
                previousPath = m.targetPath
                lastMove = m
                finalKind = "move"
            } else if let twin = try legacyUploadWALTwin(for: next.item), twin.operationType == "modifyContent",
                      let gen = try recoveryGeneration(twin, stable: stable), gen.phase == "committed", gen.target == previousPath {
                let accepted = try acceptedUploadSnapshot(for: next.item)
                guard gen.size == accepted.size,
                      try vfs.recoveryUploadTarget(name: accepted.name, parentId: accepted.parentId) == previousPath else { return false }
                // Native modify acceptance owns an independent immutable WAL
                // payload and legacy staging URL. Prove both against the exact
                // accepted generation hash, never require the physical paths equal.
                try validateAcceptedPayload(accepted, payloadHash: gen.payloadHash, hashRequired: true)
                let walPayload = AcceptedUploadSnapshot(name: accepted.name, parentId: accepted.parentId, size: gen.size,
                    modifiedAt: accepted.modifiedAt, localURL: URL(fileURLWithPath: gen.payloadPath))
                try validateAcceptedPayload(walPayload, payloadHash: gen.payloadHash, hashRequired: true)
                lastUpload = accepted; lastGeneration = twin.generationId; finalKind = "modify"
            } else { return false }
            predecessorId = next.operationId
        }
        guard let original = try recoveryGeneration(wal, stable: stable), original.current == lastGeneration else { return false }
        if let latest = lastUpload { guard current.size == latest.size else { return false } }
        if let d = lastDeletion {
            let hidden = try vfs.isHiddenFileDeletion(objectId: d.objectId, stableId: stable)
            return current.syncStatus == .pendingDelete && current.remotePath == d.targetPath && hidden
        }
        if finalKind == "modify", let accepted = lastUpload {
            let directoryOwns:Bool
            if current.syncStatus == .pendingDelete,let latest=ordered.last {
                directoryOwns=try directoryDeletionOwnsCurrentSuccessor(item:latest.item)
            } else { directoryOwns=false }
            return (current.syncStatus == .pendingUpload || directoryOwns) && current.remotePath == previousPath
                && current.name == accepted.name && current.parentId == accepted.parentId
        }
        if let m = lastMove {
            return current.syncStatus == .pendingMove && current.remotePath == m.targetPath
                && current.name == m.newName && current.parentId == m.newParentId
        }
        return false
    }

    /// Only a still-owned, first-create generation with no previous remote
    /// validator can resume after an authoritative absent target. Historical
    /// missing identity or competing mutation remains ineligible; later exact
    /// ordered immutable successors are permitted only by the explicit proof above. The actual upload uses the existing create-if-absent contract;
    /// a server-side object appearing after proof can never be overwritten.
    private func resumeVerifiedAbsentCreate(_ item: SyncQueueItem, snapshot: AcceptedUploadSnapshot) async throws -> Bool {
        guard case .encryptedUpload = item.operation,
              let vfs = activeVFS, vfs.isEncrypted, vfs.vaultId == vaultId,
              let storage = getStorageClient(),
              let stable = item.sourceStableId, item.expectedETag == nil, item.isActionable,
              let wal = try legacyUploadWALTwin(for: item), wal.operationType == "createFile",
              let generation = try recoveryGeneration(wal, stable: stable),
              generation.phase == "committed", generation.expected == nil,
              generation.size == snapshot.size, generation.payloadPath == snapshot.localURL.path,
              try vfs.recoveryUploadTarget(name: snapshot.name, parentId: snapshot.parentId) == generation.target,
              try vfs.resolveItemIdentifier(stable) == wal.objectId,
              let current = try metadataStore.getMetadataPersistent(fileId: wal.objectId),
              ContentRevision.canonicalStrongETag(current.etag) == nil,
              ContentRevision.canonicalStrongETag(current.remoteETag) == nil,
              try !queue.hasProtectedCompletion(operationId: item.id),
              !storage.legacyAbsolutePathAmbiguous(generation.target) else { return false }
        let ordinary = generation.current == wal.generationId && current.size == snapshot.size && current.syncStatus == .pendingUpload && current.name == snapshot.name
            && current.parentId == snapshot.parentId && current.remotePath == generation.target
        let successor = try orderedNamespaceSuccessorAllowsAbsentCreate(item, wal: wal, stable: stable,
            target: generation.target, current: current, vfs: vfs)
        if !successor { guard ordinary, try noOtherUploadMutation(item, wal: wal, stable: stable), try recoveryCreateHasNoTombstone(wal) else { return false } }
        try validateAcceptedPayload(snapshot, payloadHash: generation.payloadHash, hashRequired: true)
        // A missing parent, server error, or a same-name object is not proof.
        let parentPath = (generation.target as NSString).deletingLastPathComponent
        guard let parent = try await storage.currentResource(path: parentPath), parent.isDirectory,
              try await storage.currentResource(path: generation.target) == nil else { return false }
        let stillOwned = try withJournalCommit {
            guard let fresh = try queue.allItemsPersistent().first(where: { $0.id == item.id }),
                  fresh.startedAt != nil, fresh.sourceStableId == stable, fresh.expectedETag == nil, fresh.isActionable,
                  try vfs.recoveryUploadTarget(name: snapshot.name, parentId: snapshot.parentId) == generation.target,
                  try !queue.hasProtectedCompletion(operationId: item.id),
                  let now = try recoveryGeneration(wal, stable: stable),
                  now.current == generation.current, now.phase == "committed", now.target == generation.target,
                  now.payloadHash == generation.payloadHash, now.payloadPath == generation.payloadPath,
                  try vfs.resolveItemIdentifier(stable) == wal.objectId,
                  try metadataStore.getMetadataPersistent(fileId: wal.objectId) == current else { return false }
            let stillSuccessor = try orderedNamespaceSuccessorAllowsAbsentCreate(item, wal: wal, stable: stable,
                target: generation.target, current: current, vfs: vfs)
            if !stillSuccessor { guard ordinary, try noOtherUploadMutation(item, wal: wal, stable: stable), try recoveryCreateHasNoTombstone(wal) else { return false } }
            try validateAcceptedPayload(snapshot, payloadHash: now.payloadHash, hashRequired: true)
            return true
        }
        guard stillOwned else { return false }
        let result: QueueResult
        do { result = try await processQueueItem(item) }
        catch {
            // Keep the original claim. Conditional creation can itself lose
            // its reply; the next pass must re-prove content/absence and obey
            // a bounded backoff rather than spinning on an unreachable server.
            let delay = max(30, min(300, pow(2, Double(min(item.retryCount + 1, 8)))), storage.retryAfter(for: error) ?? 0)
            try queue.recordUploadProofRequired(id: item.id, message: error.localizedDescription,
                                                nextAttemptAt: Date().addingTimeInterval(delay))
            throw error
        }
        guard result.remotePath == generation.target, let tag = result.etag, Self.isStrongProvenETag(tag) else {
            throw SyncError.operationFailed("Conditional recovery upload returned an unverified destination")
        }
        _ = try withJournalCommit {
            try commitCompletedOperation(item, result: result,
                metadataFallback: acceptedMetadataFallback(for: item.operation, snapshot: snapshot),
                wal: wal, legacyItemId: item.id, sourceStableId: stable)
        }
        result.liveTransfer?.finish(succeeded: true)
        Logger.shared.info(.sync, "Recovered accepted create using conditional create-if-absent after exact remote absence")
        return true
    }

    /// An old successful receipt may outlive its logical identity. Prove that
    /// exact confirmed ciphertext still exists; retire ONLY its operation and
    /// generation, never the independent object now occupying the path key.
    @discardableResult
    private func recoverRetiredUploadReceipts() async throws -> Bool {
        guard let db = syncDatabase, let vid = vaultId, let vfs = activeVFS,
              vfs.vaultId == vid, let storage = getStorageClient() else { return false }
        var recovered = false
        for entry in try queue.pendingCommitEntries() {
            do {
            guard entry.kind == .completion, let receipt = entry.receipt, !receipt.deleted,
                  let wal = receipt.wal, ["createFile","modifyContent"].contains(wal.operationType),
                  let stable = receipt.sourceStableId, receipt.item.sourceStableId == stable,
                  let legacyId = receipt.legacyItemId, legacyId == receipt.item.id,
                  let confirmedPath = receipt.remotePath, let tag = ContentRevision.canonicalStrongETag(receipt.etag),
                  let generation = try recoveryGeneration(wal, stable: stable),
                  generation.target == confirmedPath, ["committed","sending","succeeded"].contains(generation.phase),
                  try noOtherUploadMutation(receipt.item, wal: wal, stable: stable) else { continue }
            do { _ = try vfs.resolveItemIdentifier(stable); continue }
            catch ItemIdentityError.retired { /* only an actual retired stable ID */ }
            catch { continue }
            guard let resource = try await storage.currentResource(path: confirmedPath), !resource.isDirectory,
                  ContentRevision.sameStrongETag(resource.etag, tag) else { continue }
            let snapshot = try acceptedUploadSnapshot(for: receipt.item)
            guard snapshot.size == generation.size, snapshot.localURL.path == generation.payloadPath else { continue }
            try validateAcceptedPayload(snapshot, payloadHash: generation.payloadHash, hashRequired: true)
            let completed = try withJournalCommit {
                try queue.validateCompletionReceiptIdentity(receipt, entryId: entry.id)
                guard let currentEntry = try queue.pendingCommitEntries().first(where: { $0.id == entry.id }),
                      let currentReceipt = currentEntry.receipt, currentReceipt.sourceStableId == stable,
                      currentReceipt.etag == receipt.etag, currentReceipt.remotePath == confirmedPath,
                      currentReceipt.wal?.operationId == wal.operationId,
                      let oldRow = try queue.allItemsPersistent().first(where: { $0.id == legacyId }),
                      oldRow.sourceStableId == stable, oldRow.startedAt != nil,
                      try noOtherUploadMutation(oldRow, wal: wal, stable: stable) else { return false }
                do { _ = try vfs.resolveItemIdentifier(stable); return false }
                catch ItemIdentityError.retired {}
                catch { return false }
                // The past operation and generation are independently owned;
                // do not call ordinary recordWALSuccess (it updates sync_items).
                try db.withTransaction {
                    let handle = try db.getHandle()
                    let op = try SQLiteStatement(db: handle, sql: """
                        UPDATE sync_operations_wal SET phase='succeeded', next_retry_at=NULL,
                          retry_count=0,last_error_code=NULL,last_error_message=NULL,updated_at=?
                        WHERE vault_id=? AND operation_id=? AND object_id=? AND generation=? AND source_stable_id=?
                          AND phase IN ('committed','sending','succeeded');
                        """)
                    op.bindDouble(Date().timeIntervalSince1970, at: 1); op.bindText(vid, at: 2)
                    op.bindText(wal.operationId, at: 3); op.bindText(wal.objectId, at: 4)
                    op.bindText(wal.generationId, at: 5); op.bindText(stable, at: 6)
                    guard op.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: handle) == 1 else {
                        throw SyncError.operationFailed("Retired upload identity changed")
                    }
                    let gen = try SQLiteStatement(db: handle, sql: """
                        UPDATE item_generations SET is_dirty=0,confirmed_at=COALESCE(confirmed_at,?),etag_received=?
                        WHERE vault_id=? AND generation_id=? AND object_id=? AND sha256=?;
                        """)
                    gen.bindDouble(Date().timeIntervalSince1970, at: 1); gen.bindText(tag, at: 2)
                    gen.bindText(vid, at: 3); gen.bindText(wal.generationId, at: 4)
                    gen.bindText(wal.objectId, at: 5); gen.bindText(generation.payloadHash, at: 6)
                    guard gen.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: handle) == 1 else {
                        throw SyncError.operationFailed("Retired upload generation changed")
                    }
                }
                // Preserve the original receipt for audit, atomically with the
                // removal of only the exact old legacy row and live journal.
                try queue.conn.withTransaction {
                    try queue.conn.execute(sql: """
                        CREATE TABLE IF NOT EXISTS sync_retired_upload_receipts(
                          entry_id TEXT PRIMARY KEY,entry_json TEXT NOT NULL,verified_etag TEXT NOT NULL,verified_at REAL NOT NULL);
                        """)
                    let handle = try queue.conn.getHandle()
                    let archive = try SQLiteStatement(db: handle, sql: """
                        INSERT OR IGNORE INTO sync_retired_upload_receipts(entry_id,entry_json,verified_etag,verified_at)
                        SELECT id,entry_json,?,? FROM sync_commit_journal WHERE id=?;
                        """)
                    archive.bindText(tag, at: 1); archive.bindDouble(Date().timeIntervalSince1970, at: 2); archive.bindText(entry.id, at: 3)
                    guard archive.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot archive retired receipt") }
                    let remove = try SQLiteStatement(db: handle, sql: "DELETE FROM sync_queue WHERE id=? AND source_stable_id=? AND started_at IS NOT NULL;")
                    remove.bindText(legacyId, at: 1); remove.bindText(stable, at: 2)
                    guard remove.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: handle) == 1 else { throw SyncError.operationFailed("Cannot retire exact legacy receipt") }
                    try queue.removeCommitEntry(id: entry.id)
                }
                try? queue.removeQuarantinedJournal(entryId: entry.id)
                return true
            }
            if completed {
                Logger.shared.info(.sync, "Archived verified completed upload of retired stable identity; current object untouched")
                recovered = true
            }
            } catch {
                Logger.shared.warning(.sync, "Retired upload receipt remains pending proof: \(error.localizedDescription)")
            }
        }
        return recovered
    }

    private func removeInterruptedUploadMirrorIfRecorded(_ item: SyncQueueItem) throws -> Bool {
        guard let db = syncDatabase, let vid = vaultId, let stable = item.sourceStableId,
              item.startedAt != nil, try !hasProtectedInterruptedUploadCompletion(item) else { return false }
        let row = try SQLiteStatement(db: db.getHandle(), sql: """
            SELECT p.operation_id FROM sync_interrupted_upload_deletions p
            JOIN sync_operations_wal w ON w.operation_id=p.operation_id AND w.vault_id=p.vault_id
            JOIN sync_namespace_acceptances a ON a.operation_id=p.operation_id AND a.vault_id=p.vault_id
            WHERE p.legacy_item_id=? AND p.vault_id=? AND p.object_id=? AND p.stable_id=?
              AND w.object_id=p.object_id AND w.source_stable_id=p.stable_id AND w.generation=p.generation_id
              AND w.target_path=p.target_path AND w.phase='cancelled' AND w.last_error_code IN ('aborted-create-directory-delete','interrupted-upload-delete')
              AND a.object_id=p.object_id AND a.source_stable_id=p.stable_id AND a.current_target_path=p.target_path
              AND a.legacy_item_id=p.legacy_item_id AND a.attempted=1 AND a.state='cancelled';
            """)
        row.bindText(item.id,at:1);row.bindText(vid,at:2);row.bindText(item.operation.fileId,at:3);row.bindText(stable,at:4)
        guard row.step()==SQLiteStatement.rowCode else { return false }
        let operationId=row.columnText(at:0)
        guard try queue.walOperationId(forLegacyItem:item.id)==operationId else { throw SyncError.operationFailed("Aborted upload mirror identity differs") }
        try queue.removeItemsPersistent(ids:[item.id])
        guard try !queue.itemsForFilePersistent(fileId:item.operation.fileId).contains(where:{$0.id==item.id}) else {
            throw SyncError.operationFailed("Aborted upload mirror removal awaits recovery")
        }
        return true
    }

    private func hasProtectedInterruptedUploadCompletion(_ item:SyncQueueItem) throws -> Bool {
        if try queue.hasProtectedCompletion(operationId:item.id) { return true }
        if let op=try queue.walOperationId(forLegacyItem:item.id) { return try queue.hasProtectedCompletion(operationId:op) }
        return false
    }

    /// Only the pinned fresh format observation is deletion evidence. A cached
    /// remote ETag can be stale even while showing the same truncated length;
    /// it never overrides proof of the current ciphertext and exact owner.
    static func validInterruptedUploadDeletionObservation(base:String?,observation:AbortedUploadObservation) -> Bool {
        if observation.etag==nil && observation.ciphertextSize==nil {return observation.retainedBaseRevision != true}
        guard ContentRevision.canonicalStrongETag(observation.etag) != nil,(observation.ciphertextSize ?? -1)>=0 else {return false}
        return observation.retainedBaseRevision != true || (base != nil && ContentRevision.sameStrongETag(observation.etag,base))
    }

    /// Only an exact later accepted DELETE can supersede an interrupted upload.
    /// This is cancellation evidence, never a fabricated successful upload.
    private func recoverInterruptedUploadForDeletion(_ item:SyncQueueItem,snapshot:AcceptedUploadSnapshot,
                                                      wal:SyncWALCompletion?) async throws -> Bool {
        guard case .encryptedUpload = item.operation,let db=syncDatabase,let vid=vaultId,
              let vfs=activeVFS,vfs.isEncrypted,vfs.vaultId==vid,
              let stable=item.sourceStableId,let wal,["createFile","modifyContent"].contains(wal.operationType),
              let generation=try recoveryGeneration(wal,stable:stable),generation.current==wal.generationId,
              ["committed","sending"].contains(generation.phase),generation.size==snapshot.size,
              try vfs.recoveryUploadTarget(name:snapshot.name,parentId:snapshot.parentId)==generation.target,
              try vfs.resolveItemIdentifier(stable)==wal.objectId,
              let current=try metadataStore.getMetadataPersistent(fileId:wal.objectId),current.syncStatus == .pendingDelete,
              current.remotePath==generation.target,current.size==snapshot.size else {return false}
        let base=ContentRevision.canonicalStrongETag(generation.expected)
        if wal.operationType=="createFile" {
            guard generation.expected==nil,item.expectedETag==nil,ContentRevision.canonicalStrongETag(current.etag)==nil else {return false}
        } else {
            guard let base,ContentRevision.sameStrongETag(item.expectedETag,base),
                  current.etag==nil || ContentRevision.sameStrongETag(current.etag,base) else {return false}
        }
        func matchingOptionalBase(_ observed:String?) -> Bool {
            observed==nil || (base != nil && ContentRevision.sameStrongETag(observed,base))
        }
        // Both branches prove the latest exact accepted owner and preserve the
        // original sync timeline. No matching by filename, time or raw path alone.
        func exactOwner() throws -> (id:String,token:String,kind:String)? {
            guard try !hasProtectedInterruptedUploadCompletion(item) else {return nil}
            let successors=try queue.itemsForFilesPersistent(fileIds:[wal.objectId],excludeId:item.id)
            if successors.count==1,let next=successors.first,let deletion=try acceptedFileDeletion(item:next),
               deletion.predecessorOperationId==wal.operationId,deletion.vaultId==vid,deletion.objectId==wal.objectId,
               deletion.stableId==stable,deletion.targetPath==generation.target,deletion.name==snapshot.name,
               deletion.parentId==snapshot.parentId,matchingOptionalBase(deletion.baseETag),
               deletion.cancelledUnsentCreate==nil,deletion.cancelledUnsentEdit==nil,
               try orderedNamespaceSuccessorAllowsAbsentCreate(item,wal:wal,stable:stable,target:generation.target,current:current,vfs:vfs) {
                return (deletion.operationId,deletion.acceptanceId,"file")
            }
            guard successors.isEmpty,let typed=vfs as? any DirectoryTimelineVaultAccess,
                  let permit=try directoryPredecessorPermit(item:item),permit.priorMoveOperationId==nil,
                  permit.excludedOwner==nil,permit.operationId==wal.operationId,permit.generationId==wal.generationId,
                  permit.objectId==wal.objectId,permit.stableId==stable,permit.targetPath==generation.target,
                  let member=permit.snapshot.entries.first(where:{$0.objectId==wal.objectId && $0.stableId==stable}),
                  !member.isDirectory,!member.localOnly,matchingOptionalBase(member.acceptedETag),member.predecessorOperationId==wal.operationId,
                  member.entryPath==generation.target,member.name==snapshot.name,member.parentId==snapshot.parentId else {return nil}
            try typed.validateHiddenDirectoryDeletion(snapshot:permit.snapshot,acceptanceToken:permit.acceptanceToken)
            return (permit.directoryDeleteOperationId,permit.acceptanceToken,"directory")
        }
        guard let permit=try exactOwner() else {return false}
        try validateAcceptedPayload(snapshot,payloadHash:generation.payloadHash,hashRequired:true)
        guard let observed=try await vfs.observeAbortedUploadForDeletion(localURL:snapshot.localURL,name:snapshot.name,
            parentId:snapshot.parentId,targetPath:generation.target,acceptedSize:snapshot.size,expectedBaseETag:base) else {return false}
        guard Self.validInterruptedUploadDeletionObservation(base:base,observation:observed) else {return false}
        let json=String(decoding:try JSONEncoder().encode(observed),as:UTF8.self)
        return try withJournalCommit {
            guard let fresh=try queue.itemsForFilePersistent(fileId:wal.objectId).first(where:{$0.id==item.id}),
                  fresh.startedAt != nil,fresh.sourceStableId==stable,fresh.expectedETag==item.expectedETag,
                  let now=try recoveryGeneration(wal,stable:stable), now.current==generation.current, now.phase==generation.phase,
                  now.payloadHash==generation.payloadHash,now.target==generation.target,
                  try metadataStore.getMetadataPersistent(fileId:wal.objectId)==current,
                  let again=try exactOwner(),again.id==permit.id,again.token==permit.token,again.kind==permit.kind else {return false}
            try db.withTransaction {
                let h=try db.getHandle()
                let authority=try SQLiteStatement(db:h,sql:"""
                    SELECT 1 FROM sync_namespace_acceptances a JOIN sync_tombstones t ON t.vault_id=a.vault_id AND t.object_id=a.object_id AND t.remote_path=a.current_target_path
                    WHERE a.operation_id=? AND a.vault_id=? AND a.object_id=? AND a.source_stable_id=? AND a.current_target_path=?
                      AND a.legacy_item_id=? AND a.operation_type=? AND a.attempted=1
                      AND a.state IN ('committed','sending','unknown') AND t.remote_confirmed=0;
                    """)
                authority.bindText(wal.operationId,at:1);authority.bindText(vid,at:2);authority.bindText(wal.objectId,at:3)
                authority.bindText(stable,at:4);authority.bindText(generation.target,at:5);authority.bindText(item.id,at:6);authority.bindText(wal.operationType,at:7)
                guard authority.step()==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Aborted create has no attempted exact tombstone authority")}
                let record=try SQLiteStatement(db:h,sql:"INSERT INTO sync_interrupted_upload_deletions(operation_id,legacy_item_id,deletion_operation_id,vault_id,object_id,stable_id,generation_id,target_path,acceptance_token,proof_json,deletion_kind) VALUES(?,?,?,?,?,?,?,?,?,?,?);")
                for (idx,value) in [wal.operationId,item.id,permit.id,vid,wal.objectId,stable,wal.generationId,generation.target,permit.token,json,permit.kind].enumerated(){record.bindText(value,at:Int32(idx+1))}
                guard record.step()==SQLiteStatement.doneCode else {throw SyncError.operationFailed("Cannot persist abandoned create proof")}
                let cancel=try SQLiteStatement(db:h,sql:"UPDATE sync_operations_wal SET phase='cancelled',last_error_code='interrupted-upload-delete',last_error_message='Exact accepted delete owns interrupted upload',next_retry_at=NULL,updated_at=? WHERE operation_id=? AND vault_id=? AND object_id=? AND source_stable_id=? AND generation=? AND phase IN ('committed','sending');")
                cancel.bindDouble(Date().timeIntervalSince1970,at:1);cancel.bindText(wal.operationId,at:2);cancel.bindText(vid,at:3);cancel.bindText(wal.objectId,at:4);cancel.bindText(stable,at:5);cancel.bindText(wal.generationId,at:6)
                guard cancel.step()==SQLiteStatement.doneCode, SQLiteConnection.changesCount(on:h)==1 else {throw SyncError.operationFailed("Cannot cancel exact interrupted create")}
                let a=try SQLiteStatement(db:h,sql:"UPDATE sync_namespace_acceptances SET state='cancelled' WHERE operation_id=? AND vault_id=? AND object_id=? AND source_stable_id=? AND attempted=1;")
                a.bindText(wal.operationId,at:1);a.bindText(vid,at:2);a.bindText(wal.objectId,at:3);a.bindText(stable,at:4)
                guard a.step()==SQLiteStatement.doneCode, SQLiteConnection.changesCount(on:h)==1 else {throw SyncError.operationFailed("Cannot release exact interrupted create dependency")}
            }
            guard try removeInterruptedUploadMirrorIfRecorded(item) else {throw SyncError.operationFailed("Interrupted create cancellation remains pending mirror cleanup")}
            Logger.shared.info(.sync,"Interrupted upload superseded by exact accepted deletion; no reupload")
            return true
        }
    }

    /// Cold-restart legacy recovery: durable/volatile receipts have already been
    /// replayed by the caller. Every still-claimed upload requires strict proof;
    /// failure, mismatch, a missing backend capability and local-commit errors all
    /// leave started_at intact so no blind second PUT can be scheduled.
    @discardableResult
    func recoverClaimedLegacyUploadsWithRemoteVerification() async throws -> Bool {
        _ = try await recoverRetiredUploadReceipts()
        let claimed = try queue.allItemsPersistent().filter { item in
            guard item.startedAt != nil else { return false }
            switch item.operation {
            case .upload, .encryptedUpload: return true
            default: return false
            }
        }
        var awaitingProof = false
        for item in claimed {
            if try queue.hasReplayableCompletion(operationId: item.id) { continue }
            do {
                if try withJournalCommit({ try removeInterruptedUploadMirrorIfRecorded(item) }) { continue }
                let snapshot = try acceptedUploadSnapshot(for: item)
                let linked = try legacyUploadWALTwin(for: item, allowInFlightTwin: true)
                let hash = try validateLegacyLinkedUpload(item, wal: linked, snapshot: snapshot)
                guard let result = try await proveAcceptedUpload(
                    operation: item.operation, snapshot: snapshot,
                    payloadHash: hash, hashRequired: hash != nil) else {
                    if try await recoverInterruptedUploadForDeletion(item, snapshot: snapshot, wal: linked) { continue }
                    if try await resumeVerifiedAbsentCreate(item, snapshot: snapshot) { continue }
                    awaitingProof = true
                    continue
                }
                let fallback = acceptedMetadataFallback(for: item.operation, snapshot: snapshot)
                let walTwin = linked
                _ = try withJournalCommit {
                    try commitCompletedOperation(
                        item, result: result, metadataFallback: fallback,
                        wal: walTwin, legacyItemId: walTwin == nil ? nil : item.id,
                        sourceStableId: item.sourceStableId)
                }
            } catch {
                awaitingProof = true
                Logger.shared.error(.sync, "Claimed upload remains pending receipt/content recovery: \(error.localizedDescription)")
            }
        }
        return awaitingProof
    }
}
