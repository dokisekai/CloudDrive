//
//  SyncService+PendingRelocation.swift
//  CloudDriveSync
//
//  Accepting a rename/move of an **unstarted** pending upload.
//
//  The legacy queue row and the exactly linked WAL operation/generation are one
//  acceptance. Rewriting only one track makes the other upload the old source key
//  (WAL-first) or leaves a stale committed row that uploads later (legacy-first).
//  This coordinator serializes against both claim paths, classifies the exact
//  state, records a durable relocation intent and rolls every store forward by
//  exact identity. No move successor, no PUT of S, exactly one conditional PUT M.
//

import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

/// A rename acceptance that cannot safely proceed right now. The caller must
/// leave VFS, legacy queue, WAL and metadata untouched and let Finder retry.
public struct PendingRelocationRetryableError: Error, LocalizedError, CustomStringConvertible {
    public let reason: String
    public init(reason: String) { self.reason = reason }
    public var errorDescription: String? { reason }
    public var description: String { "PendingRelocationRetryableError(\(reason))" }
}

public enum PendingRelocationOutcome {
    /// The exact unstarted pair was (or already had been) accepted at M.
    case relocated(VirtualFileItem)
    /// A coherent in-flight upload keeps S and receives a real move successor;
    /// the caller continues with the established claimed-path flow.
    case claimedInFlight
    /// No pending upload evidence matched this object; the caller keeps its
    /// existing (online/local) rename behaviour.
    case notApplicable
}

extension SyncService {
    // MARK: - Public acceptance entry point

    /// Coordinate S→M for an accepted-but-unstarted pending upload.
    ///
    /// Ordering: consumer lease (same file as Replay/WALExecution) → commit lease
    /// (withJournalCommit, which replays local journals first) → classify → intent
    /// journal → cross-store roll-forward. Any mixed/unknown ownership throws a
    /// retryable error before any store is changed.
    public func relocatePendingUploadForRename(
        oldObjectId: String,
        newObjectId: String,
        oldRemotePath: String?,
        newParentId: String,
        newName: String,
        newRemotePath: String,
        isEncrypted: Bool
    ) throws -> PendingRelocationOutcome {
        guard let vaultId, syncDatabase != nil else {
            throw PendingRelocationRetryableError(reason: "Relocation requires a vault-scoped sync service")
        }
        guard let vfs = activeVFS else {
            throw PendingRelocationRetryableError(reason: "Relocation is waiting for its vault")
        }
        guard oldObjectId != newObjectId else { return .notApplicable }
        guard vfs.isEncrypted == isEncrypted else {
            throw PendingRelocationRetryableError(reason: "Relocation vault mode changed")
        }
        guard let lease = try queue.acquireConsumerLease() else {
            throw PendingRelocationRetryableError(reason: "A sync consumer is running; retry the rename")
        }
        defer { lease.release() }

        return try withJournalCommit {
            guard let stableId = try vfs.uploadSourceStableIdentifier(for: oldObjectId), !stableId.isEmpty else {
                throw PendingRelocationRetryableError(
                    reason: "Pending upload has no stable Finder identity; cannot prove relocation ownership")
            }
            let currentKey = try vfs.resolveItemIdentifier(stableId)
            if currentKey == newObjectId {
                // A prior attempt (or a retried save) already applied S→M. This is
                // the same acceptance, not a second rename.
                return .relocated(try relocatedItem(intent: nil, oldObjectId: oldObjectId,
                                                    newObjectId: newObjectId, newName: newName,
                                                    newParentId: newParentId, newRemotePath: newRemotePath,
                                                    acceptedSize: nil, modifiedAt: nil,
                                                    etag: nil, payloadPath: nil))
            }
            guard currentKey == oldObjectId else {
                throw PendingRelocationRetryableError(
                    reason: "The object's current identity is neither its source nor the requested destination")
            }

            switch try classifyPendingRelocation(
                oldObjectId: oldObjectId, newObjectId: newObjectId,
                oldRemotePath: oldRemotePath, newParentId: newParentId,
                newName: newName, newRemotePath: newRemotePath,
                isEncrypted: isEncrypted, stableId: stableId, vfs: vfs) {
            case .notApplicable:
                return .notApplicable
            case .claimedInFlight:
                return .claimedInFlight
            case .relocate(let intent):
                // A second intent for the same exact participants would orphan the
                // first gate if it finished independently. Let the earlier intent
                // recover first; a gate without a journal is an orphan and is safe
                // to discard.
                for gateId in try queue.relocationGateIDs(
                    legacyItemId: intent.legacyItemId,
                    walOperationId: intent.operationId) {
                    if try queue.pendingRelocation(id: gateId) != nil {
                        throw PendingRelocationRetryableError(
                            reason: "An earlier relocation intent for this upload must recover first")
                    }
                    try queue.removeRelocationGate(relocationId: gateId)
                }
                // First durable write of the relocation.
                try queue.persistCommitEntry(SyncCommitEntry(
                    id: intent.journalId, kind: .relocation, relocation: intent))
                try journalFaultInjector?(.relocationJournaled)
                let item = try applyPendingRelocation(intent, vfs: vfs, injectFaults: true)
                return .relocated(item)
            }
        }
    }

    /// Resume a durable relocation intent. Called from journal replay before any
    /// scheduler can claim or verify remote work. Idempotent by exact identities.
    func replayPendingRelocation(_ intent: SyncPendingRelocation,
                                 vfs: any SyncVaultAccess) throws -> VirtualFileItem {
        guard intent.vaultId == vaultId else {
            throw SyncError.operationFailed("Pending relocation belongs to another vault")
        }
        try queue.ensureRelocationGate(intent)
        let item = try applyPendingRelocation(intent, vfs: vfs, injectFaults: false)
        return item
    }

    // MARK: - Classification

    private enum Classification {
        case notApplicable
        case claimedInFlight
        case relocate(SyncPendingRelocation)
    }

    private struct WALUploadRow {
        let operationId: String
        let objectId: String
        let parentId: String?
        let operationType: String
        let generationId: String
        let phase: String
        let targetPath: String
        let expectedBaseETag: String?
        let sourceStableId: String?
        let createAcceptanceId: String?
        let payloadPath: String
        let payloadSize: Int64
        let payloadHash: String?
        let acceptedName: String?
        let acceptedModifiedAt: Date?
    }

    private func classifyPendingRelocation(
        oldObjectId: String, newObjectId: String, oldRemotePath: String?,
        newParentId: String, newName: String, newRemotePath: String,
        isEncrypted: Bool, stableId: String, vfs: any SyncVaultAccess
    ) throws -> Classification {
        guard let db = syncDatabase, let vaultId else { return .notApplicable }

        let oldRows = try queue.itemsForFilePersistent(fileId: oldObjectId)
        let newRows = try queue.itemsForFilePersistent(fileId: newObjectId)
        guard newRows.isEmpty else {
            throw PendingRelocationRetryableError(
                reason: "The rename destination is independently owned by another queued operation")
        }
        let oldUploads = oldRows.filter { isUpload($0.operation) }
        // Pending directories/non-upload rows are handled by the established
        // updatePendingOperation/commitMove paths, not by upload relocation.
        guard !oldUploads.isEmpty else { return .notApplicable }
        let otherOldRows = oldRows.filter { !isUpload($0.operation) }
        guard otherOldRows.isEmpty else {
            throw PendingRelocationRetryableError(
                reason: "The source object has an unrelated queued move/delete operation")
        }
        guard oldUploads.count <= 1 else {
            throw PendingRelocationRetryableError(
                reason: "Multiple pending uploads own the source object; relocation is ambiguous")
        }
        let legacy = oldUploads.first

        // A destination with an independent durable presentation or metadata row
        // must fail before the first relocation intent write.
        let destinationItem = try SQLiteStatement(db: try db.getHandle(), sql: """
            SELECT 1 FROM sync_items WHERE vault_id = ? AND object_id = ? LIMIT 1;
            """)
        destinationItem.bindText(vaultId, at: 1)
        destinationItem.bindText(newObjectId, at: 2)
        let destinationCode = destinationItem.step()
        if destinationCode == SQLiteStatement.rowCode {
            throw PendingRelocationRetryableError(
                reason: "The rename destination already has independent sync_v2 ownership")
        }
        guard destinationCode == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Cannot inspect relocation destination ownership")
        }
        if try metadataStore.getMetadataPersistent(fileId: newObjectId) != nil {
            throw PendingRelocationRetryableError(
                reason: "The rename destination already has independent metadata ownership")
        }
        if try vfs.hasIndependentItemKey(newObjectId) {
            throw PendingRelocationRetryableError(
                reason: "The rename destination already has independent VFS ownership")
        }

        var walRows = try walUploadRows(db: db, vaultId: vaultId, objectId: oldObjectId)
        let walAtDestination = try walUploadRows(db: db, vaultId: vaultId, objectId: newObjectId)
        guard walAtDestination.isEmpty else {
            throw PendingRelocationRetryableError(
                reason: "The rename destination is independently owned by another sync_v2 operation")
        }
        guard walRows.count <= 1, let wal = walRows.first else {
            if walRows.isEmpty {
                return try classifyLegacyOnlyRelocation(
                    legacy: legacy, oldObjectId: oldObjectId, newObjectId: newObjectId,
                    oldRemotePath: oldRemotePath, newParentId: newParentId, newName: newName,
                    newRemotePath: newRemotePath, isEncrypted: isEncrypted, stableId: stableId)
            }
            throw PendingRelocationRetryableError(
                reason: "Multiple pending WAL uploads own the source object; relocation is ambiguous")
        }

        let legacyClaimed = legacy?.startedAt != nil
        switch wal.phase {
        case "sending":
            if legacyClaimed {
                // Coherent in-flight on both tracks: keep S and let the caller add
                // the dependent move successor; M stays pending until that MOVE.
                return .claimedInFlight
            }
            throw PendingRelocationRetryableError(
                reason: "The WAL upload is already in flight while its legacy mirror is unstarted")
        case "committed":
            if legacyClaimed {
                // Production legacy-only scheduling leaves the WAL twin committed
                // while the legacy row is claimed. That is one coherent in-flight
                // upload, not a mixed state: keep S and use a move successor.
                return .claimedInFlight
            }
        default:
            throw PendingRelocationRetryableError(
                reason: "The pending WAL operation is not uploadable (phase=\(wal.phase))")
        }

        // A durable receipt owns a confirmed remote result; replay must finish it
        // before any relocation can rewrite the source key.
        if try queue.hasProtectedCompletion(operationId: wal.operationId) {
            throw PendingRelocationRetryableError(
                reason: "A confirmed upload receipt is still awaiting local completion")
        }
        if let acceptanceId = wal.createAcceptanceId,
           try queue.hasCommitEntry(id: "createAcceptance:" + acceptanceId) {
            throw PendingRelocationRetryableError(
                reason: "The upload's create acceptance is still journal-pending")
        }

        // Exact reverse link is the only proof that the two tracks are one
        // acceptance. Without it the legacy row must not be rewritten alone.
        if let legacy {
            guard try queue.legacyItemId(forWALOperation: wal.operationId) == legacy.id else {
                throw PendingRelocationRetryableError(
                    reason: "Legacy upload and WAL operation are not exactly linked")
            }
            if let legacyStable = legacy.sourceStableId, legacyStable != stableId {
                throw PendingRelocationRetryableError(
                    reason: "Legacy upload stable identity differs from the VFS identity")
            }
            guard legacy.expectedETag == wal.expectedBaseETag else {
                throw PendingRelocationRetryableError(
                    reason: "Legacy upload and WAL operation disagree on their conditional base")
            }
        } else {
            // Pure-WAL compatibility: only rows that never had a legacy mirror may
            // relocate without a link. A link to a missing row is corruption.
            if let linked = try queue.legacyItemId(forWALOperation: wal.operationId) {
                throw PendingRelocationRetryableError(
                    reason: "WAL operation is linked to a missing legacy upload \(linked)")
            }
        }
        if let walStable = wal.sourceStableId, walStable != stableId {
            throw PendingRelocationRetryableError(
                reason: "WAL operation stable identity differs from the VFS identity")
        }
        let payloadURL = URL(fileURLWithPath: wal.payloadPath)
        guard fileManager.fileExists(atPath: payloadURL.path) else {
            throw PendingRelocationRetryableError(reason: "The accepted payload bytes are missing")
        }
        let attributes = try fileManager.attributesOfItem(atPath: payloadURL.path)
        guard let payloadSize = (attributes[.size] as? NSNumber)?.int64Value,
              payloadSize == wal.payloadSize else {
            throw PendingRelocationRetryableError(reason: "The accepted payload size changed")
        }
        guard let acceptedModifiedAt = wal.acceptedModifiedAt else {
            throw PendingRelocationRetryableError(reason: "The accepted generation has no modification snapshot")
        }
        let oldParent = try acceptedSourceParent(legacy: legacy, wal: wal)

        let intent = SyncPendingRelocation(
            relocationId: UUID().uuidString, vaultId: vaultId,
            oldObjectId: oldObjectId, newObjectId: newObjectId,
            oldParentId: oldParent, newParentId: newParentId, newName: newName,
            oldRemotePath: oldRemotePath ?? legacy?.operation.remotePath,
            newRemotePath: newRemotePath, isEncrypted: isEncrypted,
            sourceStableId: stableId,
            operationId: wal.operationId, generationId: wal.generationId,
            legacyItemId: legacy?.id,
            payloadPath: wal.payloadPath, payloadSHA256: wal.payloadHash,
            acceptedSize: wal.payloadSize, acceptedModifiedAt: acceptedModifiedAt,
            expectedETag: wal.expectedBaseETag ?? legacy?.expectedETag,
            createdAt: Date())
        return .relocate(intent)
    }

    private func classifyLegacyOnlyRelocation(
        legacy: SyncQueueItem?, oldObjectId: String, newObjectId: String,
        oldRemotePath: String?, newParentId: String, newName: String,
        newRemotePath: String, isEncrypted: Bool, stableId: String
    ) throws -> Classification {
        guard let legacy else { return .notApplicable }
        guard legacy.startedAt == nil else { return .claimedInFlight }
        if let legacyStable = legacy.sourceStableId, legacyStable != stableId {
            throw PendingRelocationRetryableError(
                reason: "Legacy upload stable identity differs from the VFS identity")
        }
        let snapshot = try acceptedUploadSnapshot(for: legacy)
        let attributes = try fileManager.attributesOfItem(atPath: snapshot.localURL.path)
        guard let size = (attributes[.size] as? NSNumber)?.int64Value, size == snapshot.size else {
            throw PendingRelocationRetryableError(reason: "The accepted payload size changed")
        }
        let oldParent = try acceptedSourceParent(legacy: legacy, wal: nil)
        let intent = SyncPendingRelocation(
            relocationId: UUID().uuidString, vaultId: try requiredVaultId(),
            oldObjectId: oldObjectId, newObjectId: newObjectId,
            oldParentId: oldParent, newParentId: newParentId, newName: newName,
            oldRemotePath: oldRemotePath ?? legacy.operation.remotePath,
            newRemotePath: newRemotePath, isEncrypted: isEncrypted,
            sourceStableId: stableId,
            operationId: nil, generationId: nil, legacyItemId: legacy.id,
            payloadPath: snapshot.localURL.path, payloadSHA256: nil,
            acceptedSize: snapshot.size, acceptedModifiedAt: snapshot.modifiedAt,
            expectedETag: legacy.expectedETag, createdAt: Date())
        return .relocate(intent)
    }

    // MARK: - Durable roll-forward

    private func applyPendingRelocation(_ intent: SyncPendingRelocation,
                                        vfs: any SyncVaultAccess,
                                        injectFaults: Bool) throws -> VirtualFileItem {
        guard let db = syncDatabase else {
            throw PendingRelocationRetryableError(reason: "The vault's sync database is unavailable")
        }
        // 1. Legacy metadata presentation (idempotent).
        try metadataStore.presentPendingRelocation(intent)
        if injectFaults { try journalFaultInjector?(.relocationMetadataWritten) }

        // 2. VFS rekey, replayable through the exact stable identity.
        let currentKey = try vfs.resolveItemIdentifier(intent.sourceStableId)
        if currentKey == intent.oldObjectId {
            let replayItem = VirtualFileItem(
                id: intent.newObjectId, name: intent.newName, isDirectory: false,
                size: intent.acceptedSize,
                modifiedAt: intent.acceptedModifiedAt ?? intent.createdAt,
                parentId: intent.newParentId, syncStatus: .pendingUpload,
                localPath: intent.payloadPath, remotePath: intent.newRemotePath,
                etag: intent.expectedETag)
            try vfs.reconcileOfflineItem(
                oldId: intent.oldObjectId, item: replayItem,
                expectedSourceStableId: intent.sourceStableId)
        } else if currentKey != intent.newObjectId {
            throw PendingRelocationRetryableError(
                reason: "The object moved to a third identity before relocation replay")
        }
        if injectFaults { try journalFaultInjector?(.relocationVFSRekeyed) }

        // 3. Authoritative sync_v2 mirror + WAL + generation + change event.
        try applySyncV2Relocation(intent, db: db)
        if injectFaults { try journalFaultInjector?(.relocationSyncWritten) }

        // 4. Legacy queue row (no move successor, exact identity retained).
        if let legacyItemId = intent.legacyItemId {
            let operation = try relocatedLegacyOperation(intent)
            try queue.relocateUnstartedUploadItem(
                id: legacyItemId, oldFileId: intent.oldObjectId,
                newFileId: intent.newObjectId, operation: operation)
        }
        if injectFaults { try journalFaultInjector?(.relocationLegacyWritten) }

        // 5. Only retire the intent once every store is observed at M.
        try verifyRelocationConverged(intent, db: db, vfs: vfs)
        try queue.finishRelocationIntent(intent)
        return try relocatedItem(intent: intent, oldObjectId: intent.oldObjectId,
                                 newObjectId: intent.newObjectId, newName: intent.newName,
                                 newParentId: intent.newParentId,
                                 newRemotePath: intent.newRemotePath,
                                 acceptedSize: intent.acceptedSize,
                                 modifiedAt: intent.acceptedModifiedAt,
                                 etag: intent.expectedETag, payloadPath: intent.payloadPath)
    }

    private func relocatedLegacyOperation(_ intent: SyncPendingRelocation) throws -> SyncOperation {
        let row = try (queue.itemsForFilePersistent(fileId: intent.oldObjectId)
            + queue.itemsForFilePersistent(fileId: intent.newObjectId))
            .first { $0.id == intent.legacyItemId }
        guard let row else {
            throw PendingRelocationRetryableError(
                reason: "Relocation lost its exact legacy upload row")
        }
        return relocatedLegacyOperation(intent, row: row)
    }

    private func relocatedLegacyOperation(_ intent: SyncPendingRelocation,
                                          row: SyncQueueItem) -> SyncOperation {
        switch row.operation {
        case .encryptedUpload(_, _, _, let localPath, let vaultId):
            return .encryptedUpload(fileId: intent.newObjectId, fileName: intent.newName,
                                    parentId: intent.newParentId, localPath: localPath,
                                    vaultId: vaultId)
        case .upload(_, let localPath, _):
            return .upload(fileId: intent.newObjectId, localPath: localPath,
                           remotePath: intent.newRemotePath)
        default:
            return row.operation
        }
    }

    private func applySyncV2Relocation(_ intent: SyncPendingRelocation,
                                       db: SQLiteConnection) throws {
        let now = Date().timeIntervalSince1970
        try db.withTransaction {
            let handle = try db.getHandle()
            // Parent keys are updated in the same transaction as child references.
            try db.execute(sql: "PRAGMA defer_foreign_keys = ON;")
            let parent = try normalizedParent(handle: handle, vaultId: intent.vaultId,
                                              parentId: intent.newParentId)
            // sync_items.parent_id is a nullable presentation mirror, but WAL
            // execution must keep the real accepted parent even when that parent
            // directory has no sync_v2 row (offline-created destination).
            let acceptedParent: String? = ["ROOT", "/", ""].contains(intent.newParentId)
                ? "ROOT" : intent.newParentId

            let itemRow = try SQLiteStatement(db: handle, sql: """
                SELECT object_id, parent_id, name, remote_path, sync_status, current_generation
                FROM sync_items WHERE vault_id = ? AND object_id IN (?, ?);
                """)
            itemRow.bindText(intent.vaultId, at: 1)
            itemRow.bindText(intent.oldObjectId, at: 2)
            itemRow.bindText(intent.newObjectId, at: 3)
            var itemRows: [(id: String, parent: String?, name: String, remotePath: String,
                            status: String, generation: String?)] = []
            while true {
                let code = itemRow.step()
                if code == SQLiteStatement.doneCode { break }
                guard code == SQLiteStatement.rowCode else {
                    throw SyncError.operationFailed("Cannot inspect relocation sync_items (SQLite \(code))")
                }
                itemRows.append((itemRow.columnText(at: 0), itemRow.columnOptionalText(at: 1),
                                 itemRow.columnText(at: 2), itemRow.columnText(at: 3),
                                 itemRow.columnText(at: 4), itemRow.columnOptionalText(at: 5)))
            }
            guard itemRows.count <= 1 else {
                throw PendingRelocationRetryableError(
                    reason: "Both the source and destination have independent sync_items rows")
            }
            if let row = itemRows.first {
                if row.id == intent.oldObjectId {
                    let update = try SQLiteStatement(db: handle, sql: """
                        UPDATE sync_items
                        SET object_id = ?, parent_id = ?, name = ?, remote_path = ?,
                            sync_status = 'localCommitted', updated_at = ?
                        WHERE vault_id = ? AND object_id = ?;
                        """)
                    update.bindText(intent.newObjectId, at: 1)
                    update.bindOptionalText(parent, at: 2)
                    update.bindText(intent.newName, at: 3)
                    update.bindText(intent.newRemotePath, at: 4)
                    update.bindDouble(now, at: 5)
                    update.bindText(intent.vaultId, at: 6)
                    update.bindText(intent.oldObjectId, at: 7)
                    guard update.step() == SQLiteStatement.doneCode else {
                        throw SyncError.operationFailed("Cannot relocate sync_items")
                    }
                } else {
                    guard row.parent == parent, row.name == intent.newName,
                          row.remotePath == intent.newRemotePath else {
                        throw PendingRelocationRetryableError(
                            reason: "Destination sync_items row has independent presentation")
                    }
                    if row.status != "localCommitted" {
                        let update = try SQLiteStatement(db: handle, sql: """
                            UPDATE sync_items SET sync_status = 'localCommitted', updated_at = ?
                            WHERE vault_id = ? AND object_id = ?;
                            """)
                        update.bindDouble(now, at: 1)
                        update.bindText(intent.vaultId, at: 2)
                        update.bindText(intent.newObjectId, at: 3)
                        guard update.step() == SQLiteStatement.doneCode else {
                            throw SyncError.operationFailed("Cannot restore sync_items pending state")
                        }
                    }
                }
            } else if intent.operationId != nil {
                throw PendingRelocationRetryableError(
                    reason: "The WAL upload has no sync_items mirror to relocate")
            }

            if let operationId = intent.operationId, let generationId = intent.generationId {
                let wal = try SQLiteStatement(db: handle, sql: """
                    UPDATE sync_operations_wal
                    SET object_id = ?, parent_id = ?, target_path = ?, updated_at = ?
                    WHERE operation_id = ? AND vault_id = ? AND generation = ?
                      AND object_id IN (?, ?);
                    """)
                wal.bindText(intent.newObjectId, at: 1)
                wal.bindOptionalText(acceptedParent, at: 2)
                wal.bindText(intent.newRemotePath, at: 3)
                wal.bindDouble(now, at: 4)
                wal.bindText(operationId, at: 5)
                wal.bindText(intent.vaultId, at: 6)
                wal.bindText(generationId, at: 7)
                wal.bindText(intent.oldObjectId, at: 8)
                wal.bindText(intent.newObjectId, at: 9)
                guard wal.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: handle) == 1 else {
                    throw PendingRelocationRetryableError(
                        reason: "The exact WAL upload row changed while relocating")
                }

                let generation = try SQLiteStatement(db: handle, sql: """
                    UPDATE item_generations
                    SET object_id = ?, accepted_name = ?
                    WHERE generation_id = ? AND vault_id = ? AND object_id IN (?, ?);
                    """)
                generation.bindText(intent.newObjectId, at: 1)
                generation.bindText(intent.newName, at: 2)
                generation.bindText(generationId, at: 3)
                generation.bindText(intent.vaultId, at: 4)
                generation.bindText(intent.oldObjectId, at: 5)
                generation.bindText(intent.newObjectId, at: 6)
                guard generation.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: handle) == 1 else {
                    throw PendingRelocationRetryableError(
                        reason: "The exact upload generation changed while relocating")
                }

                let leases = try SQLiteStatement(db: handle, sql: """
                    UPDATE cache_leases SET object_id = ?
                    WHERE vault_id = ? AND object_id = ?;
                    """)
                leases.bindText(intent.newObjectId, at: 1)
                leases.bindText(intent.vaultId, at: 2)
                leases.bindText(intent.oldObjectId, at: 3)
                guard leases.step() == SQLiteStatement.doneCode else {
                    throw SyncError.operationFailed("Cannot relocate cache leases")
                }
            }

            try recordRelocationChangeEvent(intent, handle: handle, now: now, parent: parent)
        }
    }

    /// One deterministic presentation event per intent. Replay must never append a
    /// second event for the same relocation.
    private func recordRelocationChangeEvent(_ intent: SyncPendingRelocation,
                                             handle: OpaquePointer, now: Double,
                                             parent: String?) throws {
        let eventId = intent.journalId
        let existing = try SQLiteStatement(db: handle, sql: """
            SELECT object_id FROM sync_change_log WHERE vault_id = ? AND event_id = ? LIMIT 1;
            """)
        existing.bindText(intent.vaultId, at: 1)
        existing.bindText(eventId, at: 2)
        let code = existing.step()
        if code == SQLiteStatement.rowCode {
            guard existing.columnText(at: 0) == intent.newObjectId else {
                throw SyncError.operationFailed("Relocation change event belongs to another object")
            }
            return
        }
        guard code == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Cannot inspect relocation change event (SQLite \(code))")
        }
        let oldParent = intent.oldParentId
            ?? SyncChangeLogFeed.rootContainerSentinel
        let insert = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at,
                                        old_parent_id, event_id)
            VALUES (?, ?, 'updated', ?, ?, ?);
            """)
        insert.bindText(intent.vaultId, at: 1)
        insert.bindText(intent.newObjectId, at: 2)
        insert.bindDouble(now, at: 3)
        insert.bindText(oldParent, at: 4)
        insert.bindText(eventId, at: 5)
        guard insert.step() == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Cannot record relocation change event")
        }
        _ = parent
    }

    private func verifyRelocationConverged(_ intent: SyncPendingRelocation,
                                           db: SQLiteConnection,
                                           vfs: any SyncVaultAccess) throws {
        guard try vfs.resolveItemIdentifier(intent.sourceStableId) == intent.newObjectId else {
            throw SyncError.operationFailed("Relocation did not converge the VFS key")
        }
        let handle = try db.getHandle()
        func scalar(_ sql: String, binds: [String]) throws -> String? {
            let statement = try SQLiteStatement(db: handle, sql: sql)
            for (index, value) in binds.enumerated() { statement.bindText(value, at: Int32(index + 1)) }
            let code = statement.step()
            if code == SQLiteStatement.doneCode { return nil }
            guard code == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Cannot verify relocation (SQLite \(code))")
            }
            return statement.columnOptionalText(at: 0)
        }
        if intent.operationId != nil {
            guard try scalar("""
                SELECT object_id FROM sync_operations_wal WHERE operation_id = ? AND vault_id = ?;
                """, binds: [intent.operationId ?? "", intent.vaultId]) == intent.newObjectId else {
                throw SyncError.operationFailed("Relocation did not converge the WAL object identity")
            }
            guard try scalar("""
                SELECT object_id FROM item_generations WHERE generation_id = ? AND vault_id = ?;
                """, binds: [intent.generationId ?? "", intent.vaultId]) == intent.newObjectId else {
                throw SyncError.operationFailed("Relocation did not converge the generation identity")
            }
        }
        if let legacyItemId = intent.legacyItemId {
            let legacyStatement = try SQLiteStatement(db: try queue.conn.getHandle(), sql: """
                SELECT file_id FROM sync_queue WHERE id = ?;
                """)
            legacyStatement.bindText(legacyItemId, at: 1)
            guard legacyStatement.step() == SQLiteStatement.rowCode,
                  legacyStatement.columnOptionalText(at: 0) == intent.newObjectId else {
                throw SyncError.operationFailed("Relocation did not converge the legacy upload row")
            }
        }
    }

    // MARK: - Helpers

    private func relocatedItem(intent: SyncPendingRelocation?, oldObjectId: String,
                               newObjectId: String, newName: String, newParentId: String,
                               newRemotePath: String, acceptedSize: Int64?,
                               modifiedAt: Date?, etag: String?, payloadPath: String?) throws -> VirtualFileItem {
        let metadata = try metadataStore.getMetadataPersistent(fileId: newObjectId)
        return VirtualFileItem(
            id: newObjectId, name: metadata?.name ?? newName, isDirectory: false,
            size: metadata?.size ?? acceptedSize ?? 0,
            modifiedAt: metadata?.localModifiedAt ?? modifiedAt ?? Date(),
            parentId: metadata?.parentId ?? newParentId,
            syncStatus: .pendingUpload,
            localPath: metadata?.localPath ?? payloadPath,
            remotePath: metadata?.remotePath ?? newRemotePath,
            etag: metadata?.etag ?? etag)
    }

    private func acceptedSourceParent(legacy: SyncQueueItem?, wal: WALUploadRow?) throws -> String? {
        if let legacy {
            switch legacy.operation {
            case .encryptedUpload(_, _, let parentId, _, _):
                return ["ROOT", "/", ""].contains(parentId) ? nil : parentId
            case .upload(_, _, let remotePath):
                let parent = (remotePath as NSString).deletingLastPathComponent
                return parent.isEmpty || parent == "/" ? nil : parent
            default: break
            }
        }
        if let wal {
            return wal.parentId
        }
        return nil
    }

    private func normalizedParent(handle: OpaquePointer, vaultId: String,
                                  parentId: String) throws -> String? {
        if parentId.isEmpty || parentId == "ROOT" || parentId == "/" { return nil }
        let statement = try SQLiteStatement(db: handle, sql: """
            SELECT 1 FROM sync_items WHERE vault_id = ? AND object_id = ? LIMIT 1;
            """)
        statement.bindText(vaultId, at: 1)
        statement.bindText(parentId, at: 2)
        switch statement.step() {
        case SQLiteStatement.rowCode: return parentId
        case SQLiteStatement.doneCode:
            // DirectMapping/WebDAV may have a legitimately accepted parent that was
            // never mirrored in sync_v2 (offline-created directory). The VFS and
            // legacy metadata retain the real parent; the mirror binds NULL exactly
            // like journal-first create, never substituting ROOT as presentation.
            return nil
        default:
            throw SyncError.operationFailed("Cannot verify relocation parent")
        }
    }

    private func walUploadRows(db: SQLiteConnection, vaultId: String,
                               objectId: String) throws -> [WALUploadRow] {
        let statement = try SQLiteStatement(db: try db.getHandle(), sql: """
            SELECT w.operation_id, w.object_id, w.parent_id, w.operation_type, w.generation,
                   w.phase, w.target_path, w.expected_base_etag, w.source_stable_id,
                   w.create_acceptance_id, g.payload_path, g.size, g.sha256,
                   g.accepted_name, g.accepted_modified_at
            FROM sync_operations_wal w
            JOIN item_generations g ON g.generation_id = w.generation
            WHERE w.vault_id = ? AND w.object_id = ?
            ORDER BY w.created_at, w.rowid;
            """)
        statement.bindText(vaultId, at: 1)
        statement.bindText(objectId, at: 2)
        var rows: [WALUploadRow] = []
        while true {
            let code = statement.step()
            if code == SQLiteStatement.doneCode { break }
            guard code == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Cannot inspect pending WAL uploads (SQLite \(code))")
            }
            let type = statement.columnText(at: 3)
            guard type == "createFile" || type == "modifyContent" else { continue }
            rows.append(WALUploadRow(
                operationId: statement.columnText(at: 0),
                objectId: statement.columnText(at: 1),
                parentId: statement.columnOptionalText(at: 2),
                operationType: type,
                generationId: statement.columnText(at: 4),
                phase: statement.columnText(at: 5),
                targetPath: statement.columnText(at: 6),
                expectedBaseETag: statement.columnOptionalText(at: 7),
                sourceStableId: statement.columnOptionalText(at: 8),
                createAcceptanceId: statement.columnOptionalText(at: 9),
                payloadPath: statement.columnText(at: 10),
                payloadSize: statement.columnInt64(at: 11),
                payloadHash: statement.columnOptionalText(at: 12),
                acceptedName: statement.columnOptionalText(at: 13),
                acceptedModifiedAt: statement.columnOptionalDouble(at: 14)
                    .map { Date(timeIntervalSince1970: $0) }))
        }
        return rows
    }

    private func isUpload(_ operation: SyncOperation) -> Bool {
        switch operation {
        case .upload, .encryptedUpload: return true
        default: return false
        }
    }

    private func requiredVaultId() throws -> String {
        guard let vaultId else {
            throw PendingRelocationRetryableError(reason: "Relocation requires a vault identity")
        }
        return vaultId
    }

    // MARK: - Legacy-first exact reverse link

    /// Resolve the exact WAL twin of a legacy upload through the durable reverse
    /// link. The receipt then carries SyncWALCompletion(O) so a legacy-first upload
    /// also completes the WAL track and never leaves a stale committed PUT behind.
    /// Nil means this legacy row has no twin (single-track upload). Ambiguous or
    /// mismatched twins fail closed before any network request.
    func legacyUploadWALTwin(for item: SyncQueueItem,
                             allowInFlightTwin: Bool = false) throws -> SyncWALCompletion? {
        guard let db = syncDatabase, let vaultId else { return nil }
        guard isUpload(item.operation) else { return nil }
        guard let operationId = try queue.walOperationId(forLegacyItem: item.id) else { return nil }
        let statement = try SQLiteStatement(db: try db.getHandle(), sql: """
            SELECT w.object_id, w.parent_id, w.operation_type, w.generation, w.phase,
                   w.target_path, w.source_stable_id, g.accepted_name
            FROM sync_operations_wal w
            LEFT JOIN item_generations g ON g.generation_id = w.generation
            WHERE w.operation_id = ? AND w.vault_id = ? LIMIT 1;
            """)
        statement.bindText(operationId, at: 1)
        statement.bindText(vaultId, at: 2)
        let code = statement.step()
        if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else {
            throw SyncError.operationFailed("Cannot resolve the exact legacy WAL twin (SQLite \(code))")
        }
        let operationType = statement.columnText(at: 2)
        guard operationType == "createFile" || operationType == "modifyContent" else {
            throw PendingRelocationRetryableError(reason: "Legacy upload is linked to a non-upload WAL row")
        }
        let objectId = statement.columnText(at: 0)
        guard objectId == item.operation.fileId else {
            throw PendingRelocationRetryableError(
                reason: "Legacy upload and its WAL twin disagree on the object identity")
        }
        let phase = statement.columnText(at: 4)
        guard phase == "committed" || (allowInFlightTwin && phase == "sending") else {
            throw PendingRelocationRetryableError(
                reason: "Legacy upload's WAL twin is not uploadable (phase=\(phase))")
        }
        let walStable = statement.columnOptionalText(at: 6)
        guard walStable == item.sourceStableId else {
            throw PendingRelocationRetryableError(
                reason: "Legacy upload and its WAL twin disagree on the stable identity")
        }
        switch item.operation {
        case .upload(_, _, let remotePath):
            guard statement.columnText(at: 5) == remotePath else {
                throw PendingRelocationRetryableError(
                    reason: "Legacy upload and its WAL twin disagree on the target path")
            }
        case .encryptedUpload(_, let fileName, let parentId, _, _):
            if let acceptedName = statement.columnOptionalText(at: 7) {
                guard acceptedName == fileName else {
                    throw PendingRelocationRetryableError(
                        reason: "Legacy upload and its WAL twin disagree on the accepted name")
                }
            }
            let walParent = statement.columnOptionalText(at: 1)
            let normalizedLegacyParent = ["ROOT", "/", ""].contains(parentId) ? "ROOT" : parentId
            let parentMatches: Bool
            if let walParent {
                let normalizedWALParent = ["ROOT", "/", ""].contains(walParent) ? "ROOT" : walParent
                parentMatches = normalizedWALParent == normalizedLegacyParent
            } else {
                // Prior schema bound NULL for both ROOT and missing nested
                // mirrors. Only the exact legacy identity plus independently
                // derived canonical target can recover that parent.
                let vfs = contextLock.withLock { configuredVFS }
                parentMatches = try vfs?.recoveryUploadTarget(name: fileName, parentId: parentId) == statement.columnText(at: 5)
            }
            guard parentMatches else {
                throw PendingRelocationRetryableError(
                    reason: "Legacy upload and its WAL twin disagree on the accepted parent")
            }
        default:
            return nil
        }
        return SyncWALCompletion(operationId: operationId, objectId: objectId,
                                 generationId: statement.columnText(at: 3),
                                 operationType: operationType)
    }
}
