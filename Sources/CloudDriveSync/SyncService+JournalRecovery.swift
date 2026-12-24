import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import CloudDriveSystem

extension SyncService {
    enum JournalFaultPoint { case enqueuePrepared, enqueueMetadataWritten, completionReceiptPersisting, completionReceiptWritten, completionMetadataWritten, completionWALWritten, completionChangeLogWritten, completionQueueCommitted, createAcceptanceBeforeJournal, createAcceptanceJournaled, createAcceptancePayloadPublished, createAcceptanceVFSRegistered, createAcceptanceWALPrepared, createAcceptanceLegacyPrepared, createAcceptanceWALActivated, relocationJournaled, relocationMetadataWritten, relocationVFSRekeyed, relocationSyncWritten, relocationLegacyWritten }

    /// Runs under commit.lock before accepting another intent or contacting storage.
    func recoverJournalCommits() throws {
        let journal = try queue.commitJournalContents()
        // A malformed or unsatisfiable create acceptance must not wedge unrelated
        // intents. Its journal stays durable (and its scheduler gates stay closed)
        // while the remaining entries continue; non-create corruption still fails
        // explicitly because there is no safe replay path for it.
        let liveAcceptanceIDs = Set(journal.entries.compactMap { entry -> String? in
            guard entry.kind == .createAcceptance else { return nil }
            return entry.createAcceptance?.acceptanceId
        })
        let liveEntryIDs = Set(journal.entries.map(\.id) + journal.malformedEntryIDs)
        let persistedQuarantined = (try? queue.allQuarantinedJournals()) ?? []
        let persistedLiveIDs = Set(persistedQuarantined.compactMap { liveAcceptanceIDs.contains($0.acceptanceId) ? $0.acceptanceId : nil })
        try? queue.pruneQuarantinedJournals(keepingLiveEntryIds: liveEntryIDs)
        createAcceptanceQuarantineLock.withLock {
            quarantinedCreateAcceptances.formIntersection(liveAcceptanceIDs)
            quarantinedCreateAcceptances.formUnion(persistedLiveIDs)
        }
        for entryId in journal.malformedEntryIDs.sorted() {
            if entryId.hasPrefix("createAcceptance:") {
                quarantineCreateAcceptanceJournal(entryId: entryId, reason: "Malformed create acceptance journal entry")
                continue
            }
            guard try canRebuildMalformedCompletion(entryId: entryId) else {
                throw SyncError.operationFailed("Corrupted sync commit journal entry: \(entryId)")
            }
        }
        for entry in journal.entries {
            switch entry.kind {
            case .enqueue:
                guard let item = entry.item else { throw SyncError.operationFailed("Invalid prepared enqueue journal") }
                if let accepted = entry.acceptedDeleteWAL {
                    _ = try validateAcceptedDeleteWAL(item, operationId: accepted.operationId, generation: accepted.generationId)
                    if let prepared = entry.metadataPrepared { try metadataStore.updateMetadataPersistent(prepared) }
                    try queue.finalizeEnqueue(item, entryId: entry.id, explicitWALOperationId: accepted.operationId)
                    continue
                }
                // Final queue insertion and removal of this intent share one SQLite
                // transaction. A remaining intent was never accepted by the queue.
                try metadataStore.restorePreparedMetadata(fileId: item.operation.fileId, previous: entry.metadataBefore, prepared: entry.metadataPrepared)
                try queue.conn.withTransaction { try queue.removeCommitEntry(id: entry.id) }
            case .completion:
                guard let receipt = entry.receipt else { throw SyncError.operationFailed("Invalid completion journal") }
                do {
                    _ = try finalizeCompletion(receipt, entryId: entry.id, injectFaults: false)
                    try? queue.removeQuarantinedJournal(entryId: entry.id)
                } catch let identityError as ItemIdentityError {
                    // An exact, already-confirmed upload whose local identity was
                    // retired/unmapped must retain its receipt and payload. Do
                    // not reissue PUT or bind it to another object. Other objects
                    // in this vault can still progress; its two queue tracks
                    // remain gated by this durable receipt.
                    switch receipt.item.operation {
                    case .upload, .encryptedUpload:
                        guard receipt.sourceStableId != nil else { throw identityError }
                        try queue.validateCompletionReceiptIdentity(receipt, entryId: entry.id)
                        if !persistedQuarantined.contains(where: { $0.entryId == entry.id }) {
                            try queue.recordQuarantinedJournal(
                                entryId: entry.id, acceptanceId: receipt.item.id,
                                objectId: receipt.item.operation.fileId,
                                name: receipt.metadataFallback?.name,
                                reason: "Confirmed upload awaiting local identity recovery (\(identityError))")
                            Logger.shared.error(.sync, "Confirmed upload retained for local identity recovery: \(entry.id)")
                        }
                    default: throw identityError
                    }
                }
            case .createAcceptance:
                guard let acceptance = entry.createAcceptance else {
                    quarantineCreateAcceptanceJournal(entryId: entry.id, reason: "Missing create acceptance payload")
                    continue
                }
                // Initialization runs before the vault is installed. Keep the
                // immutable intent untouched; configure() replays it locally
                // after VFS configuration and before any queue scheduling.
                guard activeVFS != nil else { continue }
                let retryForThisObject = CreateAcceptanceRetryScope.current()?.objectId
                    == acceptance.metadata.fileId
                if isCreateAcceptanceQuarantined(acceptance.acceptanceId) && !retryForThisObject {
                    continue
                }
                do {
                    _ = try replayCreateAcceptance(acceptance)
                    try? queue.removeQuarantinedJournal(entryId: entry.id)
                    createAcceptanceQuarantineLock.withLock {
                        quarantinedCreateAcceptances.remove(acceptance.acceptanceId)
                    }
                } catch {
                    let retry = CreateAcceptanceRetryScope.current()
                    let sameRetryObject = retry?.objectId == acceptance.metadata.fileId
                    if sameRetryObject,
                       retry?.payloadHash == acceptance.payloadSHA256,
                       retry?.size == acceptance.metadata.size {
                        // The caller still owns a verified byte-identical replacement.
                        // Leave the immutable plan in place so that retry can publish
                        // it without allocating new identities.
                        try? queue.removeQuarantinedJournal(entryId: entry.id)
                        createAcceptanceQuarantineLock.withLock {
                            quarantinedCreateAcceptances.remove(acceptance.acceptanceId)
                        }
                        continue
                    }
                    if sameRetryObject {
                        do {
                            if try canRetireUnanchoredCreateAcceptance(acceptance) {
                                try queue.removeCommitEntry(id: entry.id)
                                try? queue.removeQuarantinedJournal(entryId: entry.id)
                                createAcceptanceQuarantineLock.withLock {
                                    quarantinedCreateAcceptances.remove(acceptance.acceptanceId)
                                }
                                Logger.shared.warning(.sync, "Create acceptance \(acceptance.acceptanceId) retired before publishing any VFS/sync owner: \(error.localizedDescription)")
                                continue
                            }
                        } catch {
                            Logger.shared.error(.sync, "Cannot classify unanchored create acceptance \(acceptance.acceptanceId): \(error.localizedDescription)")
                        }
                    }
                    if Self.isTransientQuarantineError(error) {
                        Logger.shared.warning(.sync, "Create acceptance \(acceptance.acceptanceId) hit transient error; skipping persistent quarantine: \(error.localizedDescription)")
                        continue
                    }
                    if quarantineCreateAcceptanceJournal(entryId: entry.id, acceptance: acceptance, reason: error.localizedDescription) {
                        Logger.shared.error(.sync, "Create acceptance \(acceptance.acceptanceId) quarantined after failed replay (journal and WAL gate retained): \(error.localizedDescription)")
                    }
                }
            case .directoryMoveAcceptance:
                guard let movement=entry.directoryMoveAcceptance else {throw SyncError.operationFailed("Invalid directory MOVE journal")}
                guard let vfs=activeVFS else {continue}
                do {try replayDirectoryMoveAcceptance(movement,vfs:vfs)}
                catch {Logger.shared.error(.sync,"Directory MOVE acceptance retained for recovery: \(error.localizedDescription)")}
            case .directoryCreateAcceptance:
                guard let creation = entry.directoryCreateAcceptance else { throw SyncError.operationFailed("Invalid directory create acceptance") }
                guard let vfs = activeVFS else { continue }
                do { try replayDirectoryCreateAcceptance(creation, vfs: vfs) }
                catch { Logger.shared.error(.sync, "Directory create acceptance retained for recovery: \(error.localizedDescription)") }
            case .directoryDeleteAcceptance:
                guard let directory = entry.directoryDeleteAcceptance else { throw SyncError.operationFailed("Invalid directory delete snapshot acceptance") }
                guard let vfs = activeVFS else { continue }
                do { try replayDirectoryDeleteAcceptance(directory, vfs: vfs) }
                catch { Logger.shared.error(.sync, "Directory delete acceptance retained for recovery: \(error.localizedDescription)") }
            case .fileMoveAcceptance:
                guard let movement = entry.fileMoveAcceptance else { throw SyncError.operationFailed("Invalid file move acceptance") }
                guard let vfs = activeVFS else { continue }
                do { try replayFileMoveAcceptance(movement, vfs: vfs) }
                catch { Logger.shared.error(.sync, "File move acceptance retained for recovery: \(error.localizedDescription)") }
            case .directoryDeleteConflictRestore:
                guard let restore = entry.directoryDeleteConflictRestore, let vfs = activeVFS as? any DirectorySnapshotVaultAccess else { continue }
                do { try replayDirectoryDeleteConflictRestore(restore, readyToRelease: entry.directoryDeleteConflictReadyToRelease == true, vfs: vfs) }
                catch { Logger.shared.warning(.sync, "Directory conflict restore retained: \(error.localizedDescription)") }
            case .fileDeleteConflictRestore:
                guard let restore = entry.fileDeleteConflictRestore else { throw SyncError.operationFailed("Invalid delete conflict restoration journal") }
                guard let vfs = activeVFS else { continue }
                do { try replayFileDeleteConflictRestore(restore, vfs: vfs) }
                catch { Logger.shared.warning(.sync, "Delete conflict restore retained for recovery: \(error.localizedDescription)") }
            case .fileDeleteAcceptance:
                guard let deletion = entry.fileDeleteAcceptance else { throw SyncError.operationFailed("Invalid file deletion acceptance") }
                guard let vfs = activeVFS else { continue }
                do { try replayFileDeleteAcceptance(deletion, vfs: vfs) }
                catch { Logger.shared.error(.sync, "File deletion acceptance retained for recovery: \(error.localizedDescription)") }
            case .relocation:
                guard let relocation = entry.relocation else {
                    throw SyncError.operationFailed("Invalid pending relocation journal")
                }
                // A relocation rewrites the VFS key, so it can only be replayed once
                // the vault is installed. The intent stays durable until then and
                // blocks both schedulers from claiming the old-key upload.
                guard let vfs = activeVFS else { continue }
                do {
                    _ = try replayPendingRelocation(relocation, vfs: vfs)
                } catch {
                    // The intent and its scheduler gate stay durable. Both tracks
                    // remain unclaimable while this entry waits for a later retry or
                    // operator resolution, but one poisoned relocation must not doom
                    // every unrelated commit in the vault.
                    Logger.shared.error(.sync, "Pending relocation \(relocation.relocationId) retained after failed replay (both tracks gated): \(error.localizedDescription)")
                }
            }
        }
        // Durable receipts win and retire their volatile counterparts above. Only
        // then replay results whose very first receipt write failed in this process.
        for entryId in volatileCompletionEntryIDs() {
            guard let receipt = volatileCompletionReceipt(entryId: entryId) else { continue }
            if try queue.hasValidCommitEntry(id: entryId) { continue }
            // Another process can finish a durable directory deletion while
            // this process retains its volatile result after a vault switch.
            // Retire only the duplicate volatile receipt proven terminal in
            // all durable stores, never recreate its already-retired mirror.
            if try isAlreadyCompletedDirectoryReceipt(receipt, entryId: entryId) {
                retireVolatileCompletion(receipt: receipt, entryId: entryId)
                continue
            }
            // A failed first receipt write is recoverable only while this process
            // retains the result. Durably persist it before any VFS/metadata/WAL
            // finalization so a crash in that finalization cannot lose the receipt.
            try queue.persistCommitEntry(SyncCommitEntry(id: entryId, kind: .completion, receipt: receipt))
            _ = try finalizeCompletion(receipt, entryId: entryId, injectFaults: false)
        }
    }

    private func isAlreadyCompletedDirectoryReceipt(_ receipt: SyncCompletionReceipt, entryId: String) throws -> Bool {
        guard receipt.deleted, entryId == "completion:" + receipt.item.id,
              try !queue.hasCommitEntry(id: entryId),
              let plan = try acceptedDirectoryDeletion(item: receipt.item),
              let wal = receipt.wal, wal.operationId == plan.operationId, wal.generationId == plan.generationId,
              wal.objectId == plan.snapshot.root.objectId, wal.operationType == "delete",
              receipt.legacyItemId == plan.legacyItemId, receipt.sourceStableId == plan.snapshot.root.stableId,
              let db = syncDatabase, let vfs = activeVFS as? any DirectorySnapshotVaultAccess,
              vfs.vaultId == plan.snapshot.vaultId, plan.snapshot.vaultId == vaultId,
              try queue.legacyItemId(forWALOperation: wal.operationId) == nil,
              try !queue.itemsForFilePersistent(fileId: wal.objectId).contains(where: { $0.id == plan.legacyItemId }) else { return false }
        let terminal = try SQLiteStatement(db: db.getHandle(), sql: """
            SELECT 1 FROM sync_namespace_acceptances a
            WHERE a.operation_id=? AND a.vault_id=? AND a.object_id=? AND a.source_stable_id=?
              AND a.operation_type='delete' AND a.current_target_path=? AND a.legacy_item_id=? AND a.state='confirmed'
              AND NOT EXISTS (SELECT 1 FROM sync_operations_wal w WHERE w.operation_id=a.operation_id
                  AND (w.vault_id<>a.vault_id OR w.object_id<>a.object_id OR w.generation<>? OR w.phase<>'succeeded'));
            """)
        terminal.bindText(wal.operationId, at: 1); terminal.bindText(plan.snapshot.vaultId, at: 2)
        terminal.bindText(wal.objectId, at: 3); terminal.bindText(plan.snapshot.root.stableId, at: 4)
        terminal.bindText(plan.snapshot.root.entryPath, at: 5); terminal.bindText(plan.legacyItemId, at: 6)
        terminal.bindText(wal.generationId, at: 7)
        guard terminal.step() == SQLiteStatement.rowCode else { return false }
        try vfs.validateHiddenDirectoryDeletion(snapshot: plan.snapshot, acceptanceToken: plan.acceptanceId)
        for entry in plan.snapshot.entries {
            guard try metadataStore.getMetadataPersistent(fileId: entry.objectId) == nil else { return false }
            do { _ = try vfs.resolveItemIdentifier(entry.stableId); return false }
            catch ItemIdentityError.retired { }
            catch { return false }
            let proof = try SQLiteStatement(db: db.getHandle(), sql: """
                SELECT 1 FROM sync_directory_delete_entries e WHERE e.operation_id=? AND e.object_id=? AND e.stable_id=?
                  AND e.phase='confirmed' AND NOT EXISTS (SELECT 1 FROM sync_directory_delete_actions a
                    WHERE a.operation_id=e.operation_id AND a.object_id=e.object_id AND a.phase<>'confirmed');
                """)
            proof.bindText(plan.operationId, at: 1); proof.bindText(entry.objectId, at: 2); proof.bindText(entry.stableId, at: 3)
            guard proof.step() == SQLiteStatement.rowCode else { return false }
        }
        Logger.shared.info(.sync, "Retired duplicate volatile directory completion after exact durable terminal receipt")
        return true
    }

    /// A malformed durable receipt is recoverable only while its exact claimed
    /// upload can undergo strict content proof. Other corruption has no safe replay
    /// path and must remain an explicit recovery error instead of a silent skip.
    private func canRebuildMalformedCompletion(entryId: String) throws -> Bool {
        guard entryId.hasPrefix("completion:") else { return false }
        let operationId = String(entryId.dropFirst("completion:".count))
        if let legacy = try queue.allItemsPersistent().first(where: { $0.id == operationId }),
           legacy.startedAt != nil {
            switch legacy.operation {
            case .upload, .encryptedUpload: return true
            default: return false
            }
        }
        guard let database = syncDatabase, let vaultId else { return false }
        let walQueue = SyncOperationsWALQueue(syncDatabase: database, vaultId: vaultId)
        return try walQueue.abandonedSendingWAL().contains {
            $0.operationId == operationId && ($0.operationType == "createFile" || $0.operationType == "modifyContent")
        }
    }

    /// Persist the accepted VFS snapshot before capturing the identity shared by
    /// sync_v2 and legacy. Existing rows retain their identity; new rows become
    /// resolvable without guessing from a path key after a later rename.
    func registerUploadSourceForSync(_ metadata: FileMetadata) throws -> String? {
        guard let vfs = activeVFS else { return nil }
        return try vfs.registerUploadSourceForSync(metadata)
    }

    /// Capture only while accepting an operation, before its first remote attempt.
    /// Workers consume SyncQueueItem.sourceStableId/WALQueueItem.sourceStableId and
    /// must never infer ownership from a path key after the operation has been claimed.
    func uploadSourceStableIdentifier(for operation: SyncOperation) throws -> String? {
        switch operation {
        case .upload, .encryptedUpload:
            guard let vfs = activeVFS else { return nil }
            if let operationVaultId = operation.vaultId, vfs.vaultId != operationVaultId {
                throw SyncError.operationFailed("Upload operation belongs to a different vault")
            }
            return try vfs.uploadSourceStableIdentifier(for: operation.fileId)
        default:
            return nil
        }
    }

    /// Resolve only through the identity captured at acceptance. Pre-v2 rows use
    /// alias-shadowing verification; a reused current key is never a fallback.
    func resolveAcceptedItemIdentifier(fileId: String, sourceStableId: String?) throws -> String {
        if let sourceStableId {
            guard let vfs = activeVFS else {
                throw SyncError.operationFailed("Cannot resolve a confirmed item identity without its vault")
            }
            return try vfs.resolveItemIdentifier(sourceStableId)
        }
        if let vfs = activeVFS {
            return try vfs.resolveLegacyItemIdentifier(fileId)
        }
        // Non-rekeying storage/test implementations have no alias database.
        // Production VirtualFileSystem always overrides legacy resolution.
        return fileId
    }

    /// Resolve object-level failure writes through the identity captured at
    /// acceptance. The failed queue row itself is always updated by its exact ID;
    /// a missing VFS/ambiguous legacy alias must never fall back to the source key.
    func resolveOperationFailureTarget(fileId: String, sourceStableId: String?,
                                       legacyItemId: String?) throws -> (fileId: String, hasSuccessor: Bool) {
        let resolvedId = try resolveAcceptedItemIdentifier(fileId: fileId, sourceStableId: sourceStableId)
        let successor = try queue.successorStatus(fileIds: [resolvedId], excludeId: legacyItemId ?? "")
        return (resolvedId, successor != nil)
    }

    /// Capture fallback metadata from the accepted object's current key before
    /// the first remote attempt, never from a potentially reused source key.
    func acceptedMetadataFallback(fileId: String, sourceStableId: String?) throws -> FileMetadata? {
        let currentId = try resolveAcceptedItemIdentifier(fileId: fileId, sourceStableId: sourceStableId)
        return try metadataStore.getMetadataPersistent(fileId: currentId)
    }

    /// Quarantine a create acceptance by its journal identity. Returns true only the
    /// first time so the error is logged once per process. The journal entry and the
    /// WAL/legacy gates stay untouched: nothing can be uploaded for this object.
    static func isTransientQuarantineError(_ error: Error) -> Bool {
        let lower = error.localizedDescription.lowercased()
        return lower.contains("database is locked")
            || lower.contains("sqlite_busy")
            || lower.contains("(sqlite 5)")
            || lower.contains("waiting for its vault")
            || lower.contains("waiting for its original vault mode")
            || lower.contains("cannot acquire sync commit lease")
    }

    @discardableResult
    func quarantineCreateAcceptanceJournal(entryId: String, acceptance: SyncCreateAcceptance? = nil, reason: String = "Quarantined after failed replay") -> Bool {
        let prefix = "createAcceptance:"
        let acceptanceId = entryId.hasPrefix(prefix) ? String(entryId.dropFirst(prefix.count)) : entryId
        do {
            try queue.recordQuarantinedJournal(
                entryId: entryId, acceptanceId: acceptanceId,
                objectId: acceptance?.metadata.fileId, name: acceptance?.metadata.name,
                reason: reason)
        } catch {
            Logger.shared.error(.sync, "Cannot persist quarantined journal diagnostic for \(acceptanceId): \(error.localizedDescription)")
        }
        return createAcceptanceQuarantineLock.withLock {
            quarantinedCreateAcceptances.insert(acceptanceId).inserted
        }
    }

    func isCreateAcceptanceQuarantined(_ acceptanceId: String) -> Bool {
        createAcceptanceQuarantineLock.withLock {
            quarantinedCreateAcceptances.contains(acceptanceId)
        }
    }

    private func volatileCompletionEntryIDs() -> [String] {        completionReceiptLock.withLock { volatileCompletionReceipts.keys.sorted() }
    }

    private func volatileCompletionReceipt(entryId: String) -> SyncCompletionReceipt? {
        completionReceiptLock.withLock { volatileCompletionReceipts[entryId] }
    }

    func hasVolatileCompletion(operationId: String) -> Bool {
        volatileCompletionReceipt(entryId: "completion:" + operationId) != nil
    }

    private func preserveVolatileCompletion(_ receipt: SyncCompletionReceipt, entryId: String) throws {
        // Install the queue reset guard first. A concurrent unlock may defer this
        // operation for one pass, but can never authorize another remote write.
        queue.protectVolatileCompletion(operationId: receipt.item.id)
        let inserted = completionReceiptLock.withLock { () -> Bool in
            guard volatileCompletionReceipts[entryId] == nil else { return false }
            volatileCompletionReceipts[entryId] = receipt
            return true
        }
        guard inserted else {
            throw SyncError.operationFailed("A confirmed remote result is already awaiting local completion")
        }
    }

    private func retireVolatileCompletion(receipt: SyncCompletionReceipt, entryId: String) {
        completionReceiptLock.withLock { volatileCompletionReceipts.removeValue(forKey: entryId) }
        queue.unprotectVolatileCompletion(operationId: receipt.item.id)
    }

    func commitCompletedOperation(_ item: SyncQueueItem, result: QueueResult, metadataFallback: FileMetadata? = nil,
                                  wal: SyncWALCompletion? = nil, legacyItemId: String? = nil,
                                  sourceStableId: String? = nil) throws -> String {
        let replacement = result.replacement.map { replacement in
            FileMetadata(fileId: replacement.id, name: replacement.name, parentId: replacement.parentId, isDirectory: replacement.isDirectory, syncStatus: replacement.syncStatus, localPath: replacement.localPath, remotePath: replacement.remotePath, size: replacement.size, localModifiedAt: replacement.modifiedAt, etag: replacement.etag)
        }
        if let proof = result.deletionProof {
            try validateDeletionProofLocalScope(item, snapshot: proof, legacyItemId: legacyItemId,
                                               walOperationId: wal?.operationId, replayingReceipt: false)
        }
        let receipt = SyncCompletionReceipt(item: item, etag: result.etag, remotePath: result.remotePath, replacement: replacement, stagedPath: result.stagedPath, deleted: result.deleted, metadataFallback: metadataFallback, wal: wal, legacyItemId: legacyItemId, sourceStableId: sourceStableId, deletionProof: result.deletionProof, directoryCreationProof: result.directoryCreationProof, directoryMoveProof: result.directoryMoveProof)
        let entryId = "completion:" + item.id
        try queue.validateCompletionReceiptIdentity(receipt, entryId: entryId)
        try preserveVolatileCompletion(receipt, entryId: entryId)
        try journalFaultInjector?(.completionReceiptPersisting)
        try queue.persistCommitEntry(SyncCommitEntry(id: entryId, kind: .completion, receipt: receipt))
        try journalFaultInjector?(.completionReceiptWritten)
        return try finalizeCompletion(receipt, entryId: entryId, injectFaults: true)
    }

    private func finalizeCompletion(_ receipt: SyncCompletionReceipt, entryId: String, injectFaults: Bool) throws -> String {
        // This guard precedes VFS reconciliation, metadata reads/writes, WAL
        // success, queue completion, journal retirement and payload cleanup.
        try queue.validateCompletionReceiptIdentity(receipt, entryId: entryId)
        let item = receipt.item
        // Legacy completions already carry their real row ID. WAL completions use
        // the exact identity captured before execution; a pure-WAL receipt has no
        // legacy row to complete and must not treat the WAL operationId as one.
        let legacyItemId = receipt.legacyItemId ?? (receipt.wal == nil ? item.id : nil)
        let legacyExclusionId = legacyItemId ?? ""
        let originalId = item.operation.fileId
        var uploadReconciliation: UploadReconciliationResult?
        let confirmedUpload: VirtualFileItem?
        if let confirmed = receipt.replacement.map(Self.virtualItem) {
            confirmedUpload = confirmed
        } else if case .upload = item.operation {
            // Direct uploads also finish as T==S. Run the same ownership proof as
            // encrypted uploads instead of treating the captured source key as the
            // current object after an in-flight rename or source-key reuse.
            let base = receipt.metadataFallback
                ?? Self.fallbackMetadata(for: item.operation, remotePath: receipt.remotePath)
            confirmedUpload = VirtualFileItem(
                id: originalId, name: base.name, isDirectory: false, size: base.size,
                modifiedAt: base.localModifiedAt ?? item.createdAt, parentId: base.parentId,
                syncStatus: .pendingUpload, localPath: base.localPath,
                remotePath: receipt.remotePath ?? base.remotePath, etag: receipt.etag)
        } else {
            confirmedUpload = nil
        }
        if let confirmed = confirmedUpload {
            // The receipt is already durable. A missing/locked VFS or a failed VFS
            // transaction therefore leaves local recovery pending, never another PUT.
            if let vfs = activeVFS {
                let shouldReconcile: Bool
                switch item.operation {
                case .encryptedUpload(_, _, _, _, let operationVaultId):
                    guard vfs.isEncrypted, vfs.vaultId == operationVaultId else {
                        throw SyncError.operationFailed("The confirmed upload is waiting for its original vault to reopen")
                    }
                    shouldReconcile = true
                case .upload:
                    guard !vfs.isEncrypted,
                          item.vaultId == nil || vfs.vaultId == item.vaultId else {
                        throw SyncError.operationFailed("The confirmed upload is waiting for its original vault to reopen")
                    }
                    shouldReconcile = true
                default:
                    shouldReconcile = false
                }
                if shouldReconcile {
                    uploadReconciliation = try vfs.reconcileOfflineItem(
                        oldId: originalId, item: confirmed, expectedSourceStableId: receipt.sourceStableId)
                }
            } else {
                switch item.operation {
                case .encryptedUpload:
                    throw SyncError.operationFailed("The confirmed upload is waiting for its original vault to reopen")
                case .upload where receipt.sourceStableId != nil:
                    throw SyncError.operationFailed("Cannot reconcile a confirmed upload without its identity provider")
                default:
                    break
                }
            }
        }
        let sourceKeyReused = uploadReconciliation?.sourceKeyReused ?? false
        // Capture the old container before replacement/deletion removes its metadata. The durable
        // receipt fallback also covers journal replay after a partially completed local commit.
        let previousParentId = receipt.metadataFallback?.parentId
            ?? (sourceKeyReused ? nil : (try? metadataStore.getMetadataPersistent(fileId: originalId))?.parentId)
        var effectiveId = uploadReconciliation?.currentItem.id ?? receipt.replacement?.fileId ?? originalId
        var replacement = uploadReconciliation?.currentItem ?? receipt.replacement.map(Self.virtualItem)
        var remotePath = uploadReconciliation?.currentItem.remotePath ?? receipt.remotePath
        // A rename accepted while PUT was in flight remains the current successor.
        // For S→M→T, VFS has already retained M; never rewrite that successor to T.
        if !receipt.deleted,let movement=try acceptedDirectoryMove(item:item) {
            let p=movement.projection
            guard let typed=activeVFS as? any DirectoryMoveVaultAccess,try typed.resolveItemIdentifier(p.stableId)==p.objectId,
                  let current=try metadataStore.getMetadataPersistent(fileId:p.objectId) else {throw SyncError.operationFailed("Directory MOVE current exact projection unavailable")}
            try typed.validateDirectoryMoveProjection(p)
            effectiveId=p.objectId;remotePath=current.remotePath
        }
        if !receipt.deleted, let movement = try acceptedFileMove(item: item) {
            // An accepted later move/delete may already own the local view. The
            // completed move's transport target must not rewind that view.
            guard let vfs = activeVFS, try vfs.resolveItemIdentifier(movement.stableId) == movement.objectId,
                  let current = try metadataStore.getMetadataPersistent(fileId: movement.objectId) else { throw SyncError.operationFailed("Cannot reconcile exact managed move owner") }
            effectiveId = movement.objectId
            remotePath = current.remotePath
        }
        if !receipt.deleted, !sourceKeyReused, let uploadedPath = receipt.remotePath,
           try acceptedDirectoryMove(item:item)==nil,
           try !isProtectedManagedFileSlot(remotePath: uploadedPath),
           let successor = try queue.findMoveSuccessor(sourcePath: uploadedPath, excludeId: legacyExclusionId) {
            if let reconciliation = uploadReconciliation, reconciliation.currentItem.id != successor.movedId {
                throw SyncError.operationFailed("Upload successor does not match the reconciled VFS item")
            }
            let moved = try metadataStore.getMetadataPersistent(fileId: successor.movedId)
            let reconciled = uploadReconciliation?.currentItem.id == successor.movedId
                ? uploadReconciliation?.currentItem : nil
            let name = moved?.name ?? reconciled?.name
            let isDirectory = moved?.isDirectory ?? reconciled?.isDirectory
            let size = moved?.size ?? reconciled?.size
            let modifiedAt = moved?.localModifiedAt ?? reconciled?.modifiedAt
            let parentId = moved?.parentId ?? reconciled?.parentId
            if let name, let isDirectory, let size, let modifiedAt, let parentId {
                effectiveId = successor.movedId
                replacement = VirtualFileItem(
                    id: successor.movedId,
                    name: name,
                    isDirectory: isDirectory,
                    size: size,
                    modifiedAt: modifiedAt,
                    parentId: parentId,
                    syncStatus: .pendingMove,
                    localPath: moved?.localPath ?? reconciled?.localPath,
                    remotePath: successor.targetPath,
                    etag: receipt.etag)
                remotePath = successor.targetPath
            }
        }
        if replacement != nil, effectiveId != originalId, !sourceKeyReused {
            try metadataStore.removeMetadataPersistent(fileId: originalId)
        }
        let successorFileIds: Set<String> = sourceKeyReused ? [effectiveId] : [originalId, effectiveId]
        let successorStatus = try durableOwnerSuccessorStatus(item: item) ?? queue.successorStatus(fileIds: successorFileIds, excludeId: legacyExclusionId, sourceStableId: receipt.sourceStableId)
        // Completion invariant backstop: the receipt is owned by the captured source
        // identity, so it may only mark the current object synced when its confirmed
        // path is the object's current destination, or when an independent successor
        // MOVE owns that destination (the receipt then never asserts `.synced`).
        // `successorStatus == nil` is deliberately NOT destination proof.
        if !receipt.deleted, let confirmedPath = receipt.remotePath {
            let successorOwnsDestination = successorStatus != nil
            let destinationConfirmed = confirmedPath == remotePath
            if !successorOwnsDestination && !destinationConfirmed {
                throw PendingRelocationRetryableError(
                    reason: "Upload receipt path \(confirmedPath) does not confirm the current destination \(remotePath ?? "nil")")
            }
        }
        if receipt.deleted, let plan = try acceptedDirectoryDeletion(item: item) {
            try finalizeAcceptedDirectoryDeletion(plan)
        } else if receipt.deleted {
            if let accepted = try acceptedFileDeletion(item: item) {
                guard let vfs = activeVFS, vfs.vaultId == accepted.vaultId else { throw SyncError.operationFailed("Accepted deletion awaits its original vault") }
                if try vfs.isHiddenFileDeletion(objectId: accepted.objectId, stableId: accepted.stableId) {
                    vfs.deleteFromLocalDatabaseOnly(itemId: accepted.objectId)
                } else {
                    // A replay following local retirement must prove that the
                    // old stable owner cannot still resolve to a live key.
                    do { _ = try vfs.resolveItemIdentifier(accepted.stableId); throw SyncError.operationFailed("Delete owner unexpectedly visible") }
                    catch ItemIdentityError.retired { }
                }
            }
            if let proof = receipt.deletionProof {
                try validateDeletionProofLocalScope(item, snapshot: proof, legacyItemId: legacyItemId,
                                                   walOperationId: receipt.wal?.operationId, replayingReceipt: true)
                if let vfs = activeVFS, vfs.isEncrypted,
                   try metadataStore.getMetadataPersistent(fileId: item.operation.fileId) != nil {
                    // The confirmed receipt is durable. Mirror the original
                    // encrypted deletion local cleanup only after proof ownership.
                    vfs.deleteFromLocalDatabaseOnly(itemId: item.operation.fileId)
                }
                for child in proof.descendants where child.syncStatus != .localOnly {
                    try confirmExactRemoteDeletion(objectId: child.fileId)
                }
            }
            // REQ001-C.4.5（AD-52 方案 B）+ REQ001-D.5.1（🟡-2 收口）：远端删除确认翻转——同一 finalizeCompletion
            // 窗口内幂等 UPDATE sync_tombstones.remote_confirmed=1 + sync_items.sync_status='deleted'。
            // do/catch 降级对齐 FP 三入口先例（DeleteItem:77/ReparentItem:80/ModifyItem:86）：确认落库失败
            // 不阻断 legacy 完成语义（removeMetadataPersistent 照常执行），墓碑滞留 remote_confirmed=0 由
            // D.5.1 reconcileStaleTombstones 对账兜底。
            do {
                // The encrypted directory worker has already confirmed each exact
                // parent_id descendant. A final remote_path cascade here would
                // re-widen that verified snapshot and could mark an explicit
                // tree-outside sibling deleted merely for sharing a path prefix.
                let exactDirectoryCompletion: Bool
                if case .deleteItem(_, _, let isDirectory, let directoryId, _) = item.operation {
                    exactDirectoryCompletion = isDirectory && directoryId != nil
                } else {
                    exactDirectoryCompletion = false
                }
                try confirmTombstoneRemoteDeleted(objectId: item.operation.fileId,
                                                  cascadeDirectory: !exactDirectoryCompletion)
            } catch {
                Logger.shared.warning(.sync, "🟥 confirmTombstoneRemoteDeleted failed (tombstone will be reconciled by D.5.1): \(error.localizedDescription)")
            }
            if case .deleteItem(_, _, let isDirectory, _, _) = item.operation, isDirectory {
                try metadataStore.removeDirectoryMetadataPersistent(forDirectoryPrefix: item.operation.fileId)
            } else {
                try metadataStore.removeMetadataPersistent(fileId: item.operation.fileId)
            }
        } else {
            if try metadataStore.getMetadataPersistent(fileId: effectiveId) == nil {
                var restored = receipt.replacement ?? receipt.metadataFallback ?? Self.fallbackMetadata(for: item.operation, remotePath: remotePath)
                if restored.fileId != effectiveId {
                    restored = FileMetadata(fileId: effectiveId, name: replacement?.name ?? restored.name, parentId: replacement?.parentId ?? restored.parentId, isDirectory: replacement?.isDirectory ?? restored.isDirectory, syncStatus: .pendingUpload, localPath: replacement?.localPath, remotePath: remotePath, size: restored.size, localModifiedAt: restored.localModifiedAt, etag: receipt.etag)
                }
                try metadataStore.updateMetadataPersistent(restored)
            }
            try metadataStore.mutateMetadata(fileId: effectiveId) { metadata in
                let localAvailable = metadata.isDirectory || metadata.localPath.map { fileManager.fileExists(atPath: $0) } == true
                let confirmedTag = receipt.etag ?? metadata.etag
                // A listing may observe a later remote edit while the confirmed
                // PUT/GET waits for its local commit. Do not erase that observation.
                let observedLaterRevision = !metadata.isDirectory && metadata.remoteETag.map {
                    $0 != confirmedTag && $0 != receipt.item.expectedETag
                } == true
                // Release only the exact accepted upload's own temporary reference.
                // This does not delete the Finder file and cannot supersede a later save.
                var releasedStageReference = false
                if activeVFS?.systemManagedLocalStorage == true, confirmedUpload != nil,
                   successorStatus == nil, !sourceKeyReused, !observedLaterRevision,
                   !metadata.isDirectory, metadata.syncStatus != .localOnly,
                   let size = item.acceptedSize, let modified = item.acceptedModifiedAt,
                   metadata.size == size, metadata.localModifiedAt == modified,
                   ContentRevision.canonicalStrongETag(receipt.etag) != nil,
                   let vid = vaultId, let path = metadata.localPath {
                    let scopedRoot = CloudDrivePaths.vaultDirectory(for: vid)
                    let stageRoot = scopedRoot.appendingPathComponent("pending_uploads").resolvingSymlinksInPath().standardizedFileURL.path
                    let url = URL(fileURLWithPath: path).standardizedFileURL
                    let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
                    let hashName = url.lastPathComponent
                    let isHashPayload = hashName.count == 64 && hashName.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } &&
                        url.resolvingSymlinksInPath() == URL(fileURLWithPath: SyncGenerationCommitter.payloadPath(forSha: hashName, vaultId: vid)).standardizedFileURL
                    let submittedPath: String?
                    switch item.operation {
                    case .upload(_, let originalPath, _), .encryptedUpload(_, _, _, let originalPath, _): submittedPath = originalPath
                    default: submittedPath = nil
                    }
                    if (parent == stageRoot || isHashPayload),
                       let submittedPath, path == submittedPath || path == receipt.metadataFallback?.localPath {
                        metadata.localPath = nil
                        releasedStageReference = true
                    }
                }
                let currentLocalAvailable = localAvailable && !observedLaterRevision && !releasedStageReference
                metadata.syncStatus = successorStatus ?? (currentLocalAvailable ? .synced : .cloudOnly)
                if successorStatus == nil {
                    metadata.uploadProgress = 1
                    metadata.downloadProgress = currentLocalAvailable ? 1 : 0
                }
                if let path = remotePath { metadata.remotePath = path }
                if let etag = receipt.etag {
                    metadata.etag = etag
                    if !observedLaterRevision { metadata.remoteETag = etag }
                }
                metadata.lastSyncTime = Date()
            }
        }
        if let creation = try acceptedDirectoryCreate(item: item) {
            guard let physicalProof = receipt.directoryCreationProof else { throw SyncError.operationFailed("Confirmed directory create lacks typed physical receipt") }
            try persistDirectoryCreationReceipt(creation, proof: physicalProof, wal: receipt.wal)
        }
        if let movement=try acceptedDirectoryMove(item:item) {
            guard let proof=receipt.directoryMoveProof else {throw SyncError.operationFailed("Directory MOVE typed physical receipt missing")}
            try persistDirectoryMoveReceipt(movement,proof:proof,wal:receipt.wal)
        }
        if injectFaults { try journalFaultInjector?(.completionMetadataWritten) }
        if let wal = receipt.wal {
            guard let db = syncDatabase, let vid = vaultId else {
                throw SyncError.operationFailed("Invalid WAL completion receipt")
            }
            let walQueue = SyncOperationsWALQueue(syncDatabase: db, vaultId: vid, legacyQueue: queue)
            try walQueue.recordWALSuccess(operationId: wal.operationId, objectId: wal.objectId,
                                          generationId: wal.generationId, etag: receipt.etag,
                                          operationType: wal.operationType, replacement: replacement,
                                          cleanupLegacyCounterpart: false,
                                          sourceKeyReused: sourceKeyReused,
                                          hasExternalSuccessor: successorStatus != nil)
        }
        if injectFaults { try journalFaultInjector?(.completionWALWritten) }
        let completingMove = try acceptedDirectoryMove(item:item)
        if let movement = completingMove {
            guard let typed=activeVFS as? any DirectoryMoveVaultAccess else {throw SyncError.operationFailed("Directory MOVE awaits original slot projection")}
            try typed.releaseDirectoryMoveProjection(movement.projection)
        }
        if !receipt.deleted, let db = syncDatabase, let vaultId {
            // Completion presentation is part of receipt recovery, not a best-effort
            // post-commit notification. Persist it before retiring the receipt;
            // event_id makes a crash between these two commits exactly-once.
            try recordCompletionEnumerationChange(
                database: db, vaultId: vaultId, objectId: effectiveId, eventId: entryId,
                sourceStableId: receipt.sourceStableId, move: completingMove?.projection)
        }
        if injectFaults { try journalFaultInjector?(.completionChangeLogWritten) }
        try queue.conn.withTransaction {
            if let legacyItemId {
                // M 获胜或 S 已复用时，只按 L_U 删除原上传并向后继传递 revision；
                // 禁止 completeItem 以 S 为键重写新对象操作，也禁止把 V_M 改成 T。
                let queueCompletionFileId = sourceKeyReused
                    || (uploadReconciliation != nil && effectiveId != receipt.replacement?.fileId)
                    ? effectiveId : originalId
                _ = try queue.completeItem(id: legacyItemId, fileId: queueCompletionFileId,
                                           etag: receipt.etag, replacement: replacement, receiptItem: receipt.item)
            }
            try queue.removeCommitEntry(id: entryId)
        }
        // The queue row/receipt transaction is the exact durable completion
        // boundary. Later cleanup is best-effort and needs no remote replay.
        retireVolatileCompletion(receipt: receipt, entryId: entryId)
        if injectFaults { try journalFaultInjector?(.completionQueueCommitted) }
        if !receipt.deleted, let movement = try acceptedFileMove(item: item),
           (Self.shortenedFileWrapper(movement.sourcePath) != nil || Self.shortenedFileWrapper(movement.targetPath) != nil),
           let vfs = activeVFS {
            do { try releaseCompletedLongMovePayload(movement, etag: receipt.etag, vfs: vfs) }
            catch { Logger.shared.warning(.sync, "Retained MOVE payload cleanup deferred: \(error.localizedDescription)") }
        }
        // Orphaned staged files after a crash are safe; deletion only follows both
        // durable commits, and never precedes acceptance of the remote receipt.
        if let path = receipt.stagedPath {
            var possibleReferences: Set<String> = [path]
            switch receipt.item.operation {
            case .upload(_, let originalPath, _), .encryptedUpload(_, _, _, let originalPath, _): possibleReferences.insert(originalPath)
            default: break
            }
            // A cache publication failure can leave this immutable payload as the
            // latest clean local replica. Keep it until metadata points elsewhere;
            // an unavailable metadata DB must never authorize removing the bytes.
            let isReferenced = (try? metadataStore.referencesLocalPathsPersistent(possibleReferences)) ?? true
            if !isReferenced {
                if activeVFS?.systemManagedLocalStorage == true {
                    if let db = syncDatabase, let vid = vaultId {
                        let janitor = PayloadJanitor(syncDatabase: db, vaultId: vid,
                            legacyMetadataStore: metadataStore, createAcceptanceQueue: queue)
                        if (try? janitor.canRemoveCompletedStage(URL(fileURLWithPath: path))) == true {
                            try? fileManager.removeItem(atPath: path)
                        }
                    }
                } else {
                    try? fileManager.removeItem(atPath: path)
                }
            }
        }
        if notifiesFileProvider, let targetVault = vaultId ?? activeVFS?.vaultId {
            // All authoritative metadata and queue commits are durable at this point. Resolve the
            // current parent after persistence, while retaining the old parent for delete/move.
            let currentParentId: String? = receipt.deleted ? nil : ((try? metadataStore.getMetadataPersistent(fileId: effectiveId))?.parentId
                ?? replacement?.parentId
                ?? previousParentId)
            let oldParentId = currentParentId == previousParentId ? nil : previousParentId
            notifyFileChanged(vaultId: targetVault, fileId: effectiveId,
                              parentId: currentParentId, oldParentId: oldParentId)
            if effectiveId != originalId, !sourceKeyReused {
                notifyFileChanged(vaultId: targetVault, fileId: originalId,
                                  parentId: previousParentId)
            }
        }
        return effectiveId
    }

    private func recordCompletionEnumerationChange(database: SQLiteConnection, vaultId: String,
                                                    objectId: String, eventId: String,
                                                    sourceStableId: String?, move: AcceptedDirectoryMoveProjection?) throws {
        try database.withTransaction {
            let handle = try database.getHandle()
            if let move {
                try SyncGenerationCommitter.refreshMoveDescendants(move, handle: handle, phase: "confirmed")
            }
            let existing = try SQLiteStatement(db: handle, sql: """
                SELECT object_id, change_type FROM sync_change_log
                WHERE vault_id = ? AND event_id = ? LIMIT 1;
                """)
            existing.bindText(vaultId, at: 1)
            existing.bindText(eventId, at: 2)
            let code = existing.step()
            if code == SQLiteStatement.rowCode {
                let historicalObjectId = existing.columnText(at: 0)
                guard existing.columnText(at: 1) == "updated" else {
                    throw SyncError.operationFailed("Completion change event has a different type")
                }
                if historicalObjectId != objectId {
                    // M→N may be accepted after the event commit but before the
                    // receipt is retired. The historical key stays immutable;
                    // prove both keys belong to the receipt's logical identity.
                    guard let sourceStableId, let vfs = activeVFS,
                          vfs.vaultId == nil || vfs.vaultId == vaultId,
                          try vfs.uploadSourceStableIdentifier(for: historicalObjectId) == sourceStableId,
                          try vfs.resolveItemIdentifier(sourceStableId) == objectId else {
                        throw SyncError.operationFailed("Completion change event belongs to a different object")
                    }
                }
                return
            }
            guard code == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot verify completion change event (SQLite \(code))")
            }
            let statement = try SQLiteStatement(db: handle, sql: """
                INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at, event_id)
                VALUES (?, ?, 'updated', ?, ?);
                """)
            statement.bindText(vaultId, at: 1)
            statement.bindText(objectId, at: 2)
            statement.bindDouble(Date().timeIntervalSince1970, at: 3)
            statement.bindText(eventId, at: 4)
            guard statement.step() == SQLiteStatement.doneCode else {
                throw DatabaseError.stepFailed(
                    sql: "INSERT sync_change_log (completion)", code: 0, message: "step did not return DONE")
            }
        }
    }

    /// REQ001-C.4.5（AD-52 方案 B）：远端删除确认翻转——幂等 UPDATE sync_tombstones.remote_confirmed=1
    /// + sync_items.sync_status='deleted'（目录级联子孙 + 子孙墓碑）。同一 finalizeCompletion 窗口内调用，
    /// journal 重放安全（幂等 UPDATE 已确认行空转，不增殖不报错）。
    /// vault-scoped（syncDatabase/vaultId 非 nil）执行；shared singleton 空转返回。
    /// `cascadeDirectory=false` 仅供已逐项确认精确 parent_id 子树的加密目录 worker：
    /// 根墓碑与根 sync_items 仍原子翻转，但不再执行 remote_path 前缀级联。
    // internal for regression tests (C.4.5)
    func confirmTombstoneRemoteDeleted(objectId: String, cascadeDirectory: Bool = true) throws {
        guard let db = syncDatabase, let vid = vaultId else { return }
        let now = Date().timeIntervalSince1970
        try db.withTransaction {
            let handle = try db.getHandle()
            // 查询 is_directory + remote_path（确定是否级联子孙）
            let meta = try SQLiteStatement(db: handle, sql: """
                SELECT is_directory, remote_path FROM sync_items WHERE vault_id = ? AND object_id = ? LIMIT 1;
                """)
            meta.bindText(vid, at: 1)
            meta.bindText(objectId, at: 2)
            var isDir = false
            var remotePath = ""
            if meta.step() == SQLiteStatement.rowCode {
                isDir = meta.columnBool(at: 0)
                remotePath = meta.columnText(at: 1)
            }
            // 幂等 UPDATE 墓碑 remote_confirmed=1（已确认行空转）
            let tomb = try SQLiteStatement(db: handle, sql: """
                UPDATE sync_tombstones SET remote_confirmed = 1 WHERE vault_id = ? AND object_id = ? AND remote_confirmed = 0;
                """)
            tomb.bindText(vid, at: 1)
            tomb.bindText(objectId, at: 2)
            guard tomb.step() == SQLiteStatement.doneCode else {
                throw DatabaseError.stepFailed(sql: "UPDATE sync_tombstones remote_confirmed", code: 0, message: "step did not return DONE")
            }
            // sync_items → deleted（DEF-228 ① 断数据丢失链：sync_status 谓词排除在途上传/活动编辑行——
            // 'localCommitted'/'sending'/'staging' 承载未同步本地修改，禁止翻转否则 archive CASCADE 删 WAL+payload
            // 造成不可逆数据丢失。谓词不命中=在途上传行保守不翻转（墓碑滞留 remote_confirmed=0 下轮对账兜底，不丢失）。
            // 正常路径（commitDelete 'pendingDelete'→'deleted' / reconcile 'synced'/'cloudOnly' localOnly 删除）均命中。
            let item = try SQLiteStatement(db: handle, sql: """
                UPDATE sync_items SET sync_status = 'deleted', updated_at = ?
                WHERE vault_id = ? AND object_id = ?
                  AND sync_status IN ('synced','cloudOnly','pendingDelete','downloading');
                """)
            item.bindDouble(now, at: 1)
            item.bindText(vid, at: 2)
            item.bindText(objectId, at: 3)
            guard item.step() == SQLiteStatement.doneCode else {
                throw DatabaseError.stepFailed(sql: "UPDATE sync_items deleted", code: 0, message: "step did not return DONE")
            }
            // 目录级联子孙 → deleted + 子孙墓碑 remote_confirmed=1
            if cascadeDirectory && isDir && !remotePath.isEmpty {
                let pattern = Self.escapeLikePattern(remotePath) + "/%"
                // DEF-236：与主路径 :167-171 同款 4 态白名单——脏态 localCommitted/sending/staging/conflict/deleted/evicted
                // 子孙不翻转（保留原 sync_status，WAL 仍按 committed→sending 正常队列流转）；谓词不命中→archive delItem
                // changes==0 skip（DEF-227 guard）→物理墓碑保留下轮对账（reconcileStaleTombstones / 启动对账兜底）。
                let cascItem = try SQLiteStatement(db: handle, sql: """
                    UPDATE sync_items SET sync_status = 'deleted', updated_at = ?
                    WHERE vault_id = ? AND remote_path LIKE ? ESCAPE '\\'
                      AND sync_status IN ('synced','cloudOnly','pendingDelete','downloading');
                    """)
                cascItem.bindDouble(now, at: 1)
                cascItem.bindText(vid, at: 2)
                cascItem.bindText(pattern, at: 3)
                guard cascItem.step() == SQLiteStatement.doneCode else {
                    throw DatabaseError.stepFailed(sql: "UPDATE sync_items cascade deleted", code: 0, message: "step did not return DONE")
                }
                let cascTomb = try SQLiteStatement(db: handle, sql: """
                    UPDATE sync_tombstones SET remote_confirmed = 1
                    WHERE vault_id = ? AND remote_path LIKE ? ESCAPE '\\' AND remote_confirmed = 0;
                    """)
                cascTomb.bindText(vid, at: 1)
                cascTomb.bindText(pattern, at: 2)
                guard cascTomb.step() == SQLiteStatement.doneCode else {
                    throw DatabaseError.stepFailed(sql: "UPDATE sync_tombstones cascade remote_confirmed", code: 0, message: "step did not return DONE")
                }
            }
        }
    }

    /// REQ001-D.5.1（G-5 对账消费墓碑）：消费 sync_tombstones.remote_confirmed=0 滞留墓碑。
    ///
    /// 滞留场景：①confirmTombstoneRemoteDeleted 失败（L61 do/catch 吞错）→ 墓碑 remote_confirmed=0；
    /// ②WAL delete 行 phase='committed' 滞留（flag=false 不消费）+ 墓碑 remote_confirmed=0；
    /// ③崩溃发生在 legacy delete 远端已成功但 receipt 未落 journal → 墓碑 remote_confirmed=0 + sync_items 'pendingDelete'。
    ///
    /// 对账逻辑（spec §5 崩溃恢复兜底补全，与 D.4.1 HEAD 核对互补不重叠）：
    /// SELECT remote_confirmed=0 滞留墓碑 → 逐行 storageClient.exists(path:) 二元探测（R-6A，公开方法）
    /// → 远端已不存在→复用 confirmTombstoneRemoteDeleted 幂等翻转（remote_confirmed=1 + sync_items='deleted'）；
    /// 远端仍存在→跳过（等 WAL delete 行执行或 legacy 重试）；throw→跳过（保守不翻转，等下轮）。
    ///
    /// 仅 UPDATE 不 INSERT/DELETE（O-07 墓碑最小集零改）；单行异常不中止其余行（per-row do-catch）。
    /// vault-scoped（syncDatabase/vaultId 非 nil）执行；shared singleton 空转返回。
    /// flag 无关（legacy 滞留墓碑兜底，flag=false 也可对账）。
    // internal for regression tests (D.5.1)
    /// An unresolved delete owns its tombstone until the exact proof/receipt
    /// pipeline finishes. Independent absence sweeps must not archive that WAL
    /// row (or cascade its descendants) while ownership is still uncertain.
    private func unresolvedDeletionScope() throws -> Set<String> {
        var roots = Set(try queue.allItemsPersistent().filter { Self.isDeletionOperation($0.operation) }.map { $0.operation.fileId })
        if let db = syncDatabase, let vaultId {
            let stmt = try SQLiteStatement(db: try db.getHandle(), sql: "SELECT object_id FROM sync_operations_wal WHERE vault_id = ? AND operation_type IN ('delete','deleteItem') AND \(SyncGenerationCommitter.unresolvedWALPredicate);")
            stmt.bindText(vaultId, at: 1)
            while true {
                let code = stmt.step()
                if code == SQLiteStatement.doneCode { break }
                guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect unresolved deletion intents") }
                roots.insert(stmt.columnText(at: 0))
            }
        }
        var scope = roots
        for root in roots {
            if try metadataStore.getMetadataPersistent(fileId: root)?.isDirectory != false {
                scope.formUnion(try metadataStore.directoryDescendantsPersistent(forDirectoryId: root).map(\.fileId))
            }
        }
        return scope
    }

    func reconcileStaleTombstones() async {
        guard let db = syncDatabase, let vid = vaultId else { return }
        // 查询 remote_confirmed=0 滞留墓碑（object_id + remote_path）
        guard let rows = try? Self.fetchStaleTombstones(db: db, vaultId: vid), !rows.isEmpty,
              let pendingScope = try? unresolvedDeletionScope() else { return }
        // For encrypted pending directories the legacy parent tree may already
        // be incomplete. Preserve other tombstones instead of guessing ancestry.
        if contextLock.withLock({ configuredVFS?.isEncrypted == true }) && !pendingScope.isEmpty { return }
        // storageClient 快照（contextLock 保护，同 Execution L113 范式）
        let client = contextLock.withLock { storageClient }
        for row in rows {
            if pendingScope.contains(row.objectId) { continue }
            // 无 storage→全部跳过（无探测能力，等下轮；flag=true 时 WAL 轨道自有翻转路径）
            guard let storage = client else { break }
            do {
                let absent: Bool
                if Self.shortenedFileWrapper(row.remotePath) != nil {
                    absent = try await provenRemoteDeletionAbsent(path: row.remotePath, baseline: row.baseETag, storage: storage,
                        vfs: contextLock.withLock({ configuredVFS }))
                } else { absent = try await !storage.exists(path: row.remotePath) }
                if absent {
                    // 远端已删→幂等翻转（confirmTombstoneRemoteDeleted 内含 remote_confirmed=0 守卫，双轨安全网 R-7A）
                    try confirmTombstoneRemoteDeleted(objectId: row.objectId)
                }
                // stillExists==true：远端仍存在→跳过（等 WAL delete 行执行或 legacy 重试）
            } catch {
                // 探测/翻转异常→保守跳过（不翻转，等下轮对账），不中止其余行
                Logger.shared.warning(.sync, "🟥 reconcileStaleTombstones row failed (objectId=\(row.objectId), will retry next cycle): \(error.localizedDescription)")
            }
        }
    }

    /// REQ001-D.5.2（AD-89 R-a①）：墓碑最小集物理清理 pass——过期判定=remote_confirmed=1 AND
    /// retention_until<=now（O-07 零窗口=确认即过期，禁加宽限期）。专用 pass 非同事务即删：
    /// 确认翻转（confirmTombstoneRemoteDeleted / recordWALSuccess delete 特化）只翻转标记，
    /// 物理清理由本 pass 承担（WALExecution drain 单行接线，reconcileStaleTombstones 相邻区）。
    ///
    /// 三段式：
    ///   ① SELECT 过期已确认墓碑（R-e WHERE 互斥：只命中 remote_confirmed=1；cancelled/ignore
    ///      WAL 行不在本 pass 谓词内=D.6.1.3 领土零触碰），ORDER BY length(remote_path) DESC
    ///      子孙优先排序——sync_items.parent_id FK ON DELETE RESTRICT 约束下必须先删子孙行
    ///      再删父行（目录级联删除场景，实证 fix：先删父行触发 RESTRICT 违例）；
    ///   ② 单事务 per-object 容错：先收集 item_generations sha256（AD-89 R-d：删除前收集），
    ///      DELETE sync_items（守卫 sync_status='deleted'，FK ON DELETE CASCADE 级联
    ///      item_generations/sync_operations_wal/cache_leases；sync_change_log 无 FK 保留），
    ///      失败（RESTRICT 阻塞=子孙行未确认滞留等）→跳过该对象下轮重试，不中止其余对象；
    ///      DELETE sync_tombstones（过期谓词复审）；
    ///      G-4 镜像消费（R1 返修 DEC-02）：removeMetadataPersistent/removeDirectoryMetadataPersistent
    ///      清 legacy sync_metadata '.pendingDelete' 镜像行（键=objectId 同 WALExecution L193 置位键，
    ///      AD-86 既定后果/分析 §2.6 钉死消费点）——镜像消费位于权威行 DELETE 之后、cleanedCount++ 之前，
    ///      单对象失败 skippedCount+continue 不回滚已成功清理（fail-closed，不中止 pass）；
    ///   ③ 事务后逐 sha deletePayloadIfUnreferenced（Committer 既有 AD-83 R-2 通道）：
    ///      引用计数归零才物理删 content-addressed payload（sha256 寻址，vault 隔离分目录），共享安全。
    ///
    /// 幂等：已清理墓碑不再命中 SELECT=空转；崩溃安全：事务内删除原子提交，payload 清理
    /// 失败仅留孤儿物理文件（spec §5 >2h 孤儿清理兜底）。无网络依赖（纯 DB+本地文件），
    /// 断网/离线安全。shared singleton（nil syncDatabase/vaultId）空转返回。
    // internal for regression tests (D.5.2)
    func archiveConfirmedTombstones() {
        guard let db = syncDatabase, let vid = vaultId else { return }
        let now = Date().timeIntervalSince1970
        do {
            let pendingScope = try unresolvedDeletionScope()
            let handle = try db.getHandle()
            // ① 过期判定（AD-89 R-a①）：remote_confirmed=1 AND retention_until<=now（零窗口=确认即过期）。
            // ORDER BY length(remote_path) DESC 子孙优先——parent_id FK RESTRICT 下先删子孙再删父。
            let select = try SQLiteStatement(db: handle, sql: """
                SELECT object_id, remote_path FROM sync_tombstones
                WHERE vault_id = ? AND remote_confirmed = 1 AND retention_until <= ?
                ORDER BY length(remote_path) DESC;
                """)
            select.bindText(vid, at: 1)
            select.bindDouble(now, at: 2)
            var expiredObjectIds: [String] = []
            while select.step() == SQLiteStatement.rowCode { expiredObjectIds.append(select.columnText(at: 0)) }
            guard !expiredObjectIds.isEmpty else { return }  // 零命中幂等空转

            // ② 单事务 per-object 容错：sha 收集（R-d 删除前）→ sync_items 守卫删除（FK 级联）→ 墓碑删除
            var shas: Set<String> = []
            var cleanedCount = 0
            var skippedCount = 0
            try db.withTransaction {
                let txnHandle = try db.getHandle()
                for objectId in expiredObjectIds {
                    if pendingScope.contains(objectId) { skippedCount += 1; continue }
                    let shaStmt = try SQLiteStatement(db: txnHandle, sql: """
                        SELECT sha256 FROM item_generations WHERE vault_id = ? AND object_id = ?;
                        """)
                    shaStmt.bindText(vid, at: 1)
                    shaStmt.bindText(objectId, at: 2)
                    var objectShas: [String] = []
                    while shaStmt.step() == SQLiteStatement.rowCode { objectShas.append(shaStmt.columnText(at: 0)) }

                    // G-4 镜像消费路由判定（R1 返修 DEC-02）：取 sync_items.is_directory——须在 DELETE 前读
                    // （行删除后 is_directory 信息丢失），目录→removeDirectoryMetadataPersistent 前缀级联子孙镜像，
                    // 文件→removeMetadataPersistent altId 双形态。行缺失=RESTRICT 残留形态，默认文件消费（isDir=false）。
                    let dirStmt = try SQLiteStatement(db: txnHandle, sql: """
                        SELECT is_directory FROM sync_items WHERE vault_id = ? AND object_id = ? LIMIT 1;
                        """)
                    dirStmt.bindText(vid, at: 1)
                    dirStmt.bindText(objectId, at: 2)
                    var isDir = false
                    if dirStmt.step() == SQLiteStatement.rowCode { isDir = dirStmt.columnBool(at: 0) }

                    // R-e 守卫：只清理 sync_status='deleted' 行（FK ON DELETE CASCADE 级联
                    // item_generations/sync_operations_wal/cache_leases；sync_change_log 无 FK 保留）。
                    // 逐对象容错：RESTRICT 阻塞（子孙行未确认滞留）/其他错误→跳过下轮重试，不中止其余对象。
                    let delItem = try SQLiteStatement(db: txnHandle, sql: """
                        DELETE FROM sync_items
                        WHERE vault_id = ? AND object_id = ? AND sync_status = 'deleted'
                          AND NOT EXISTS (SELECT 1 FROM sync_operations_wal w
                            WHERE w.vault_id = sync_items.vault_id AND w.object_id = sync_items.object_id
                              AND w.phase<>'succeeded'
                              AND (w.phase<>'cancelled' OR EXISTS (SELECT 1 FROM sync_namespace_acceptances a
                                WHERE a.operation_id=w.operation_id AND a.vault_id=w.vault_id AND a.state NOT IN ('confirmed','cancelled')))
                              AND NOT (w.phase = 'failed' AND COALESCE(w.last_error_code, '') = 'superseded-by-delete' AND w.retry_count=0
                                AND EXISTS (SELECT 1 FROM sync_namespace_acceptances a WHERE a.operation_id=w.operation_id
                                  AND a.vault_id=w.vault_id AND a.object_id=w.object_id AND a.source_stable_id IS w.source_stable_id
                                  AND a.current_target_path=w.target_path AND a.state='cancelled' AND a.attempted=0)));
                        """)
                    delItem.bindText(vid, at: 1)
                    delItem.bindText(objectId, at: 2)
                    let itemStep = delItem.step()
                    // DEF-227 选项 A：sqlite3_changes==1 判定——桥 recordTombstone(remoteConfirmed:true) 写墓碑
                    // 但不触碰 sync_items 行（保持 'synced'/'cloudOnly'），DELETE 匹配 0 行仍返 SQLITE_DONE，
                    // 旧 guard 仅判 DONE 致墓碑被提前物理删而 sync_items 行残留（削桥空转+防复活窗间隙重开）。
                    // changes==0=桥墓碑未配对（sync_items 非 'deleted'）→ skip 物理墓碑 DELETE，保留至 reconciliation
                    // 重建 sync_items='deleted'（confirm/WAL delete 翻转）后才归档（CAS 范式：DirectoryReconciliation:472/492、WALQueue:150）。
                    // 既有 'deleted' 行（confirm/WAL delete 翻转）changes==1 正常归档，零回归。
                    guard itemStep == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: txnHandle) == 1 else {
                        skippedCount += 1
                        Logger.shared.warning(.sync, "🟥 archiveConfirmedTombstones skip object (objectId=\(objectId), step=\(itemStep), changes=\(SQLiteConnection.changesCount(on: txnHandle)), will retry next cycle)")
                        continue
                    }
                    shas.formUnion(objectShas)

                    // 墓碑删除（过期谓词复审：并发翻转/时钟回拨防御，不命中=0 行删除不报错）
                    let delTomb = try SQLiteStatement(db: txnHandle, sql: """
                        DELETE FROM sync_tombstones
                        WHERE vault_id = ? AND object_id = ? AND remote_confirmed = 1 AND retention_until <= ?;
                        """)
                    delTomb.bindText(vid, at: 1)
                    delTomb.bindText(objectId, at: 2)
                    delTomb.bindDouble(now, at: 3)
                    let tombStep = delTomb.step()
                    guard tombStep == SQLiteStatement.doneCode else {
                        skippedCount += 1
                        Logger.shared.warning(.sync, "🟥 archiveConfirmedTombstones tombstone delete skip (objectId=\(objectId), step=\(tombStep), will retry next cycle)")
                        continue
                    }

                    // G-4 镜像消费（R1 返修 DEC-02 / AD-86 既定后果）：legacy sync_metadata '.pendingDelete' 镜像行随
                    // 权威 'deleted' 行物理清理同步清除。位于 sync_items+tombstone DELETE 成功之后、cleanedCount++ 之前
                    // （工单 PRIMARY 位置：绝不让镜像失败回滚已成功清理）。键=objectId（与 WALExecution L193
                    // `mutateMetadata(fileId: item.objectId)` 置位键严格一致）。目录→removeDirectoryMetadataPersistent
                    // 级联子孙镜像；文件→removeMetadataPersistent 双 altId 形态。per-object do/catch：单对象失败
                    // skippedCount+warning+continue，不回滚已成功清理、不中止 pass（对齐函数既有 guard 容错范式）。
                    do {
                        if isDir {
                            try metadataStore.removeDirectoryMetadataPersistent(forDirectoryPrefix: objectId)
                        } else {
                            try metadataStore.removeMetadataPersistent(fileId: objectId)
                        }
                    } catch {
                        skippedCount += 1
                        Logger.shared.warning(.sync, "🟥 archiveConfirmedTombstones mirror cleanup stranded (objectId=\(objectId), mirror stranded: authoritative rows already removed, no archive retry; legacy mirror orphaned): \(error.localizedDescription)")
                        continue
                    }
                    cleanedCount += 1
                }
            }

            // ③ 事务后 payload 物理清理（R-d：FK 级联删除后逐 sha；文件 IO 不入事务）
            // Pending create journals and local-only owners live outside sync_v2.
            // If their ownership set cannot be read, skip deletion entirely rather
            // than mistaking a live payload for an orphan.
            try withJournalCommit {
                let protectedBasenames = try queue.createAcceptancePayloadBasenames()
                let committer = SyncGenerationCommitter(syncDatabase: db, vaultId: vid)
                for sha in shas {
                    do {
                        try committer.deletePayloadIfUnreferenced(
                            sha: sha, vaultId: vid, protecting: protectedBasenames)
                    } catch {
                        Logger.shared.warning(.sync, "🟥 archiveConfirmedTombstones payload cleanup failed (sha=\(sha.prefix(12))…, orphan payload fallback per spec §5): \(error.localizedDescription)")
                    }
                }
            }
            Logger.shared.info(.sync, "🪦 archiveConfirmedTombstones: removed expired tombstones: \(cleanedCount); skipped: \(skippedCount); candidate payload hashes: \(shas.count)")
        } catch {
            Logger.shared.warning(.sync, "🟥 archiveConfirmedTombstones failed (will retry next cycle): \(error.localizedDescription)")
        }
    }

    /// DEF-144（R-7 收口·崩溃恢复族 D.2.1 双轨窗口）：启动对账补扫——WAL 通道 `phase='succeeded'`
    /// 行对应的 legacy `sync_queue` 残留行幂等清理。
    ///
    /// **缺陷现场**（triage 表方案 ①）：`recordWALSuccess`（WALQueue.swift:187）在 sync_v2.db 事务内
    /// 提交 `phase='succeeded'` 后，事务**之外**调用 `deleteLegacyCounterpart`（WALQueue.swift:263/706）
    /// 跨 db 文件删 legacy `sync_queue` 对应项——两步非原子。崩溃恰落两步之间时：
    ///   ① WAL 行已 `succeeded`（权威，远端已确认）；
    ///   ② legacy `sync_queue` 行残留（跨 db 删除未执行）。
    /// flag 回切 false 后 legacy `processQueueAsync` 拾起残留行重复上传 → 远端已有（WAL 已成功）→
    /// 412 Precondition Failed → 误 fork 冲突噪音（后果=噪音非数据丢失，双轨切换期窗口）。
    ///
    /// **对账逻辑**（与 DEF-228 reconcileStaleTombstones 同址启动对账范式）：
    ///   ① SELECT `phase='succeeded'` 的具体 WAL operationId；
    ///   ② 在 legacy DB 的 `sync_wal_legacy_links` 中解析其真实 mirror UUID，仅按该主键删除。
    ///      不再使用 created_at、路径或操作类型推断关联；历史 unlinked 行及 legacy-only
    ///      后续操作一律保守保留，避免误删尚未上传的本地修改。
    ///
    /// **flag 无关**（drainPendingOperations 启动对账接入点，与 reconcileStaleTombstones 同一
    /// 「flag 无关双轨统一兜底」理由 AD-87 R-4A）：flag=true 时 WAL 轨道自有 deleteLegacyCounterpart
    /// 即时清理（本 pass 兜底崩溃缝隙残留）；flag=false 时 legacy 轨道不清理 WAL succeeded 行
    /// （本 pass 是唯一清理路径，防止 legacy 重复上传 412 噪音）。
    ///
    /// **幂等**：已清理行二次执行找不到同一 operationId 的持久链接→空转不报错。
    /// 扫描和删除持有与 enqueue 相同的 commit lease，避免双写在扫描与删除之间变化。
    /// 无网络依赖（纯双 db 本地操作），断网/离线安全。shared singleton（syncDatabase/vaultId 任一 nil）
    /// 空转返回；queue 恒非 nil（SyncService.swift:22 `public let`）。单 pass 异常仅记日志不阻塞 drain
    /// （fail-closed，残留留下轮对账兜底，与 archiveConfirmedTombstones 同范式）。
    // internal for regression tests (DEF-144)
    func reconcileLegacyCounterpartResiduals() {
        guard let db = syncDatabase, let vid = vaultId else { return }
        do {
            // 与 recordWALSuccess 的即时清理共用同一精确关联器：operationId →
            // 持久链接中的真实 legacy UUID；禁止按 object_id、路径或时间窗推断删除。
            let cleanedCount = try SyncOperationsWALQueue(
                syncDatabase: db, vaultId: vid, legacyQueue: queue
            ).deleteLegacyCounterparts()
            if cleanedCount > 0 {
                Logger.shared.info(.sync, "🧹 reconcileLegacyCounterpartResiduals: removed legacy residuals linked to succeeded WAL rows: \(cleanedCount) (DEF-144 dual-track transition fallback)")
            }
        } catch {
            // fail-closed：残留留下轮对账兜底，不阻塞 drain（与 archiveConfirmedTombstones 同范式）。
            Logger.shared.warning(.sync, "🟥 reconcileLegacyCounterpartResiduals correlated cleanup failed (will retry next cycle): \(error.localizedDescription)")
        }
    }

    /// DEF-171（AD-89 R-b 撤销恢复窗口通道后 dormant 数据 sweep）：既有磁盘 DeletedPayloads/ 目录
    /// 一次性物理清理。恢复备份存储通道经 AD-89 R-b 裁决全撤销后，磁盘上既有备份残留
    /// 无生产引用=dormant 数据（6 生产调用点+helper+VFS 三死 API+套件经 D.5.2 R-b① 全撤销，
    /// store dormant 保留）。本 sweep 清空 vault 作用域 DeletedPayloads/ 目录并移除目录
    /// （幂等：目录不存在=空转，存在=清空+移除，下次不命中）。
    ///
    /// 无网络依赖（纯本地文件 IO）；vault-scoped（vaultId 非 nil）执行；shared singleton 空转返回。
    /// fail-open 接线（WALExecution try? 包裹）——任何抛错仅记日志不阻塞 WAL 消费循环。
    // DEF-171
    func sweepDormantDeletedPayloadBackups() throws {
        guard let vid = vaultId else { return }
        let dir = CloudDrivePaths.vaultDirectory(for: vid)
            .appendingPathComponent("DeletedPayloads", isDirectory: true)
        // 目录不存在=幂等空转（无 dormant 数据可清）
        guard fileManager.fileExists(atPath: dir.path) else { return }
        // dormant 数据零生产引用：递归移除整个目录（payload+manifest+.lock 一并清理）。
        // 下次 sweep 目录不命中=幂等空转；store dormant 保留（不摘模块，Package.swift 不动）。
        try fileManager.removeItem(at: dir)
        Logger.shared.info(.sync, "🧹 DEF-171 sweepDormantDeletedPayloadBackups: removed dormant DeletedPayloads directory (vaultId=\(vid.prefix(8))…)")
    }

    /// DEF-176（滞留镜像行对账 sweep）：扫 legacy sync_metadata 表 `.pendingDelete` 镜像行 vs
    /// sync_v2 sync_items 存在性，权威行已不存的 orphan 镜像移除（fail-safe 滞留非丢失）。
    ///
    /// 滞留场景：archiveConfirmedTombstones 镜像消费 do/catch 块吞错（权威 sync_items/sync_tombstones
    /// 行已在该事务内物理删除成功）→ 镜像行滞留 sync_metadata；下轮 archive SELECT 谓词
    /// （remote_confirmed=1 AND retention_until<=now）不再命中已删墓碑=镜像行永不重试
    /// （warning 文案已修正为实义，见上方 mirror cleanup stranded 文案）。
    /// 本 sweep 兜底：pendingDelete 镜像行 → 探测权威 sync_items.object_id 存在性 →
    /// 不存=orphan → removeMetadataPersistent（altId 双形态，幂等）；存=保留（fail-safe）。
    ///
    /// vault-scoped（syncDatabase/vaultId 非 nil）执行；shared singleton 空转返回。
    /// fail-open 接线（WALExecution try? 包裹）；无网络依赖（纯 DB）。
    // DEF-176
    func reconcileStrandedMirrorRows() throws {
        guard let db = syncDatabase, let vid = vaultId else { return }
        // legacy 镜像 .pendingDelete 行 file_id 枚举（SyncMetadataStore 新增 internal 查询）
        let mirrorFileIds = try metadataStore.pendingDeleteMirrorFileIds()
        guard !mirrorFileIds.isEmpty else { return }
        let handle = try db.getHandle()
        var removedCount = 0
        for fileId in mirrorFileIds {
            // 权威 sync_items 行存在性探测（vault-scoped；file_id 即 object_id，与 WALExecution
            // `mutateMetadata(fileId: item.objectId)` 置位同键）。空串跳过（防御）。
            guard !fileId.isEmpty else { continue }
            let stmt = try SQLiteStatement(db: handle, sql: """
                SELECT 1 FROM sync_items WHERE vault_id = ? AND object_id = ? LIMIT 1;
                """)
            stmt.bindText(vid, at: 1)
            stmt.bindText(fileId, at: 2)
            if stmt.step() == SQLiteStatement.rowCode { continue }   // 权威行仍存=保留（fail-safe 不误删）
            // 权威行已不存=orphan 镜像→移除（removeMetadataPersistent altId 双形态，幂等）
            try metadataStore.removeMetadataPersistent(fileId: fileId)
            removedCount += 1
        }
        if removedCount > 0 {
            Logger.shared.info(.sync, "🧹 DEF-176 reconcileStrandedMirrorRows: removed stranded mirror rows: \(removedCount) (authoritative rows complete; legacy orphan cleanup)")
        }
    }

    /// 查询 sync_tombstones WHERE remote_confirmed=0 的滞留墓碑（object_id + remote_path）。
    /// DEF-228 ③ 存量双保险：排除 remote_path 空串——桥空路径墓碑（remotePath `?? ""` fallback 源）不进入
    /// reconcile 探测链（exists("") 后端行为不定）。与 fetchCleanDirectories:217/339「remote_path 空串行排除」先例对齐。
    private static func fetchStaleTombstones(db: SQLiteConnection, vaultId vid: String) throws -> [(objectId: String, remotePath: String, baseETag: String?)] {
        let handle = try db.getHandle()
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT object_id, remote_path, base_etag FROM sync_tombstones
            WHERE vault_id = ? AND remote_confirmed = 0 AND remote_path != '';
            """)
        stmt.bindText(vid, at: 1)
        var rows: [(objectId: String, remotePath: String, baseETag: String?)] = []
        while stmt.step() == SQLiteStatement.rowCode {
            rows.append((objectId: stmt.columnText(at: 0), remotePath: stmt.columnText(at: 1), baseETag: stmt.columnOptionalText(at: 2)))
        }
        return rows
    }

    /// LIKE 模式转义（与 SyncGenerationCommitter.escapeLike 同口径：`\`→`\\`、`%`→`\%`、`_`→`\_`）。
    private static func escapeLikePattern(_ value: String) -> String {
        var out = ""
        out.reserveCapacity(value.count)
        for ch in value {
            if ch == "\\" || ch == "%" || ch == "_" { out.append("\\") }
            out.append(ch)
        }
        return out
    }

    private static func fallbackMetadata(for operation: SyncOperation, remotePath: String?) -> FileMetadata {
        let path = remotePath ?? operation.remotePath ?? operation.fileId
        switch operation {
        case .createDirectory(let id, let name, let parent, _), .encryptedCreateDirectory(let id, let name, let parent, _, _):
            return FileMetadata(fileId: id, name: name, parentId: parent, isDirectory: true, syncStatus: .pendingUpload, remotePath: path)
        case .encryptedUpload(let id, let name, let parent, _, _):
            return FileMetadata(fileId: id, name: name, parentId: parent, isDirectory: false, syncStatus: .pendingUpload, remotePath: path)
        default:
            return FileMetadata(fileId: operation.fileId, name: (path as NSString).lastPathComponent, parentId: (path as NSString).deletingLastPathComponent, isDirectory: false, syncStatus: .pendingUpload, remotePath: path)
        }
    }

    private static func virtualItem(_ metadata: FileMetadata) -> VirtualFileItem {
        VirtualFileItem(id: metadata.fileId, name: metadata.name, isDirectory: metadata.isDirectory, size: metadata.size, modifiedAt: metadata.localModifiedAt ?? Date(), parentId: metadata.parentId, syncStatus: metadata.syncStatus, localPath: metadata.localPath, remotePath: metadata.remotePath, etag: metadata.etag)
    }
}
