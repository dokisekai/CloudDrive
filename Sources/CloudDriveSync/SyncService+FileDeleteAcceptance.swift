import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

extension SyncService {
    /// Read retained deletion authority, including a completed receipt after WAL GC.
    /// An existing stable ID must never be silently treated as absent while its
    /// durable cloud deletion is still pending or failed.
    func providerDeletionReceipt(stableId: String, operationId: String?) throws -> SyncManager.ProviderDeletionReceipt? {
        guard let db = syncDatabase, let vaultId, !stableId.isEmpty else {
            throw SyncError.operationFailed("Deletion receipt authority unavailable")
        }
        let q = try SQLiteStatement(db: db.getHandle(), sql: """
            SELECT a.operation_id,a.object_id,a.accepted_parent_id,a.state,w.phase,w.last_error_code,a.legacy_item_id,w.last_error_message
            FROM sync_namespace_acceptances a LEFT JOIN sync_operations_wal w
              ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id
            WHERE a.vault_id=? AND a.source_stable_id=? AND a.operation_type='delete'
              AND (? IS NULL OR a.operation_id=?) ORDER BY a.sequence DESC LIMIT 1;
            """)
        q.bindText(vaultId, at: 1); q.bindText(stableId, at: 2)
        q.bindOptionalText(operationId, at: 3); q.bindOptionalText(operationId, at: 4)
        let code = q.step()
        if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot read deletion receipt") }
        let state = q.columnText(at: 3), phase = q.columnOptionalText(at: 4)
        // A cancelled conflict may intentionally retain an unknown namespace
        // state. The WAL's terminal phase must still report an error, not wait.
        var effective = phase == "cancelled" || phase == "blocked" || phase == "failed" ? phase! : state
        guard effective != "confirmed" || phase == nil || phase == "succeeded" else {
            throw SyncError.operationFailed("Deletion receipt is inconsistent")
        }
        let id = q.columnText(at: 0), object = q.columnText(at: 1), parent = q.columnOptionalText(at: 2) ?? "ROOT"
        var error = q.columnOptionalText(at: 5)
        let legacy = q.columnOptionalText(at: 6), walMessage = q.columnOptionalText(at: 7)
        _ = q.step()
        // A structural proof hold is neither a network outage nor completion.
        // The legacy queue may own proof status while WAL is still committed.
        if ["sending", "unknown", "committed"].contains(effective) {
            var structural = SingleWriterDeletionFailure.isStructureMessage(walMessage)
            if !structural, let legacy {
                structural = try queue.itemsForFilePersistent(fileId: object).contains {
                    $0.id == legacy && $0.sourceStableId == stableId && SingleWriterDeletionFailure.isStructureMessage($0.lastError)
                }
            }
            if structural { effective = "paused"; error = "directoryStructure" }
        }
        return .init(operationId: id, objectId: object, parentId: parent, state: effective, errorCode: error)
    }

    /// Record before reporting a resolvable error to Finder. The short grace
    /// period prevents a fast completion worker from signalling resolution
    /// before the original request has returned its error. A crash does not
    /// erase this outbox; tokens prevent deleting newer concurrent reports.
    func recordProviderDeletionError(stableId: String, operationId: String, code: String) throws {
        guard let db = syncDatabase, let vaultId,
              ["serverUnreachable", "notAuthenticated", "cannotSynchronize"].contains(code),
              try providerDeletionReceipt(stableId: stableId, operationId: operationId) != nil else {
            throw SyncError.operationFailed("Deletion error has no exact receipt")
        }
        let q = try SQLiteStatement(db: db.getHandle(), sql: """
            INSERT INTO sync_provider_delete_errors(vault_id,operation_id,stable_id,error_code,token,not_before)
            VALUES(?,?,?,?,?,?) ON CONFLICT(vault_id,operation_id,error_code) DO UPDATE SET token=excluded.token,not_before=excluded.not_before;
            """)
        q.bindText(vaultId, at: 1); q.bindText(operationId, at: 2); q.bindText(stableId, at: 3)
        q.bindText(code, at: 4); q.bindText(UUID().uuidString, at: 5)
        q.bindDouble(Date().addingTimeInterval(2).timeIntervalSince1970, at: 6)
        guard q.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist Finder deletion error") }
    }

    /// Read only proven terminal identities. Signal once per resolved error code,
    /// retaining markers until the OS accepts the signal. Pending or corrupt
    /// owners never authorize an error-resolved notification. The system will
    /// reissue a request if needed; the original callback is never reused.
    func flushProviderDeletionErrorResolutions(now: Date = Date(), notify: ((String, String) async -> Bool)? = nil) async -> Date? {
        guard let db = syncDatabase, let vaultId, notifiesFileProvider || notify != nil else { return nil }
        struct Marker { let id: String; let code: String; let token: String; let due: Date }
        do {
            let q = try SQLiteStatement(db: db.getHandle(), sql: """
                SELECT e.operation_id,e.error_code,e.token,e.not_before FROM sync_provider_delete_errors e
                JOIN sync_namespace_acceptances a ON a.operation_id=e.operation_id AND a.vault_id=e.vault_id AND a.source_stable_id=e.stable_id AND a.operation_type='delete'
                LEFT JOIN sync_operations_wal w ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id
                WHERE e.vault_id=? AND ((a.state='confirmed' AND (w.phase='succeeded' OR w.phase IS NULL))
                    OR (a.state='cancelled' AND w.phase='cancelled' AND w.last_error_code='delete-conflict-restored'));
                """)
            q.bindText(vaultId, at: 1)
            var markers: [Marker] = []
            while true {
                let step = q.step(); if step == SQLiteStatement.doneCode { break }
                guard step == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot read deletion error outbox") }
                markers.append(Marker(id: q.columnText(at: 0), code: q.columnText(at: 1), token: q.columnText(at: 2), due: Date(timeIntervalSince1970: q.columnDouble(at: 3))))
            }
            var next = markers.filter { $0.due > now }.map(\.due).min()
            for (code, ready) in Dictionary(grouping: markers.filter { $0.due <= now }, by: \.code) {
                guard !Task.isCancelled else { return next }
                let deliver = notify ?? providerDeletionErrorResolvedNotifier
                if await deliver(vaultId, code) {
                    try db.withTransaction {
                        for marker in ready {
                            let remove = try SQLiteStatement(db: db.getHandle(), sql: "DELETE FROM sync_provider_delete_errors WHERE vault_id=? AND operation_id=? AND error_code=? AND token=?;")
                            remove.bindText(vaultId, at: 1); remove.bindText(marker.id, at: 2); remove.bindText(code, at: 3); remove.bindText(marker.token, at: 4)
                            guard remove.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot retire sent deletion error marker") }
                        }
                    }
                } else {
                    let retry = Date().addingTimeInterval(10); next = min(next ?? retry, retry)
                }
            }
            return next
        } catch {
            Logger.shared.warning(.sync, "Deletion error recovery outbox deferred: \(error.localizedDescription)")
            return Date().addingTimeInterval(10)
        }
    }

    /// Ordinary path-based reconciliation cannot prove which owner of a reused
    /// slot is present. Exclude those slots; VFS owner-specific overlay handles them.
    func isProtectedManagedFileSlot(remotePath: String) throws -> Bool {
        if let vfs = contextLock.withLock({ configuredVFS }), try vfs.isManagedFileSlot(remotePath: remotePath) { return true }
        guard let db = syncDatabase, let vaultId else { return false }
        let s = try SQLiteStatement(db: db.getHandle(), sql: "SELECT 1 FROM sync_namespace_file_deletions d JOIN sync_namespace_acceptances a ON a.operation_id=d.operation_id WHERE d.vault_id=? AND d.target_path=? AND a.state NOT IN ('confirmed','cancelled') UNION ALL SELECT 1 FROM sync_namespace_file_moves m JOIN sync_namespace_acceptances a ON a.operation_id=m.operation_id WHERE m.vault_id=? AND (m.source_path=? OR m.target_path=?) AND a.state NOT IN ('confirmed','cancelled') LIMIT 1;")
        s.bindText(vaultId, at: 1); s.bindText(remotePath, at: 2); s.bindText(vaultId, at: 3); s.bindText(remotePath, at: 4); s.bindText(remotePath, at: 5)
        let code = s.step(); if code == SQLiteStatement.doneCode { return false }
        guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect managed slot") }
        return true
    }

    /// Ordinary-file admission while an exact upload is pending or in flight.
    /// No remote I/O occurs here, and an independently owned slot is never reused.
    func acceptQueuedFileDeletion(objectId: String, stableId: String, parentId: String, name: String,
                                  canonicalRemotePath: String, baseETag: String?) throws -> String {
        guard FileSlotTimelineFeature.isEnabled(forVaultId: vaultId, qualifiedEncryptedStorage: productionQualifiedEncryptedAdmission) else { throw SyncError.operationFailed("Continuous file-slot admission is not enabled") }
        return try withJournalCommit {
            guard let db = syncDatabase, let vaultId,
                  let vfs = contextLock.withLock({ configuredVFS }), vfs.vaultId == vaultId, vfs.isEncrypted,
                  !stableId.isEmpty, canonicalRemotePath.hasSuffix(".c9r"),
                  try vfs.resolveItemIdentifier(stableId) == objectId,
                  try vfs.recoveryUploadTarget(name: name, parentId: parentId) == canonicalRemotePath else {
                throw SyncError.operationFailed("File deletion owner is unavailable")
            }
            if let existing = try fileDeletionIntent(objectId: objectId, stableId: stableId) {
                guard existing.targetPath == canonicalRemotePath, existing.parentId == parentId, existing.name == name,
                      try vfs.isHiddenFileDeletion(objectId: objectId, stableId: stableId) else {
                    throw SyncError.operationFailed("File deletion intent is not yet converged")
                }
                return existing.acceptanceId
            }
            guard let metadata = try metadataStore.getMetadataPersistent(fileId: objectId),
                  !metadata.isDirectory, metadata.name == name, metadata.parentId == parentId,
                  metadata.remotePath == canonicalRemotePath else {
                throw SyncError.operationFailed("File deletion presentation changed")
            }
            let latest = try fileOwnerPredecessor(objectId: objectId, stableId: stableId, canonicalPath: canonicalRemotePath)
            let baseline = try? StorageContentVerification.mutationETag(baseETag, required: true)
            guard latest != nil || baseline != nil else { throw SyncError.operationFailed("No exact confirmed file revision") }
            var intent = SyncFileDeleteAcceptance(acceptanceId: UUID().uuidString, vaultId: vaultId,
                objectId: objectId, stableId: stableId, parentId: parentId, name: name, targetPath: canonicalRemotePath,
                baseETag: baseline ?? nil, predecessorOperationId: latest, operationId: UUID().uuidString,
                generationId: UUID().uuidString, legacyItemId: UUID().uuidString, createdAt: Date())
            if baseline == nil, metadata.etag == nil, metadata.remoteETag == nil {
                intent.cancelledUnsentCreate = try captureUnsentSingleMutation(intent.cancellationOwner, kind: "createFile")
            } else if let baseline, ContentRevision.sameStrongETag(metadata.etag, baseline),
                      metadata.remoteETag == nil || ContentRevision.sameStrongETag(metadata.remoteETag, baseline) {
                intent.cancelledUnsentEdit = try captureUnsentSingleMutation(intent.cancellationOwner, kind: "modifyContent")
            }
            try queue.persistCommitEntry(SyncCommitEntry(id: intent.journalId, kind: .fileDeleteAcceptance, fileDeleteAcceptance: intent))
            try replayFileDeleteAcceptance(intent, vfs: vfs)
            return intent.acceptanceId
        }
    }

    /// Optimize only a single pristine create, not an attempted upload or
    /// an unknown historical counterpart. Ineligible cases retain the ordered
    /// predecessor-and-exact-remote-revision deletion route.
    func captureUnsentSingleMutation(_ intent: UnsentUploadOwnerContext, kind: String) throws -> UnsentMutationCancellation? {
        guard let db = syncDatabase, let predecessor = intent.predecessorOperationId,
              ["createFile", "modifyContent", "createDir"].contains(kind) else { return nil }
        let isCreation = kind == "createFile" || kind == "createDir"
        let rows = try queue.itemsForFilePersistent(fileId: intent.objectId)
        guard rows.count == 1, let row = rows.first, row.sourceStableId == intent.stableId,
              row.vaultId == intent.vaultId,
              isCreation ? row.expectedETag == nil : ContentRevision.sameStrongETag(row.expectedETag, intent.baseETag),
              row.startedAt == nil, row.retryCount == 0, row.lastError == nil,
              row.blockedByConflict != true, row.isAuthFailure != true, row.isPermanentFailure != true,
              let twin = try (kind == "createDir" ? legacyDirectoryCreateWALTwin(for: row) : legacyUploadWALTwin(for: row)),
              twin.operationId == predecessor, twin.operationType == kind,
              try !queue.hasProtectedCompletion(operationId: row.id), try !queue.hasProtectedCompletion(operationId: predecessor),
              (try? verifyLegacyDeleteCancellation(items: [row], afterCommit: false)) == true else { return nil }
        let q = try SQLiteStatement(db: db.getHandle(), sql: """
            SELECT 1 FROM sync_namespace_acceptances a JOIN sync_operations_wal w ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id
            WHERE a.operation_id=? AND a.vault_id=? AND a.object_id=? AND a.source_stable_id=? AND a.current_target_path=?
              AND a.operation_type=? AND a.attempted=0 AND a.state IN ('prepared','committed')
              AND w.generation=? AND w.expected_base_etag IS ? AND w.retry_count=0 AND w.phase IN ('prepared','committed')
              AND NOT EXISTS (SELECT 1 FROM sync_namespace_acceptances other WHERE other.vault_id=a.vault_id AND other.operation_id<>a.operation_id
                AND (other.object_id=a.object_id OR other.source_stable_id=a.source_stable_id OR other.current_target_path=a.current_target_path)
                AND (? IN ('createFile','createDir') OR other.state NOT IN ('confirmed','cancelled')));
            """)
        q.bindText(predecessor, at: 1); q.bindText(intent.vaultId, at: 2); q.bindText(intent.objectId, at: 3)
        q.bindText(intent.stableId, at: 4); q.bindText(intent.targetPath, at: 5); q.bindText(kind, at: 6)
        q.bindText(twin.generationId, at: 7); q.bindOptionalText(intent.baseETag, at: 8); q.bindText(kind, at: 9)
        guard q.step() == SQLiteStatement.rowCode else { return nil }
        return UnsentMutationCancellation(operationId: predecessor, generationId: twin.generationId, legacyItemId: row.id)
    }

    private func verifyDurableUnsentUploadCancellation(_ intent: SyncFileDeleteAcceptance) throws {
        let kind = intent.cancelledUnsentCreate != nil ? "createFile" : "modifyContent"
        guard let c = intent.cancelledUnsentCreate ?? intent.cancelledUnsentEdit,
              intent.cancelledUnsentCreate == nil || intent.cancelledUnsentEdit == nil else {
            throw SyncError.operationFailed("Unsent upload cancellation intent ambiguous")
        }
        try verifyDurableUnsentUploadCancellation(intent.cancellationOwner, upload: c, kind: kind)
    }

    func verifyDurableUnsentUploadCancellation(_ intent: UnsentUploadOwnerContext,
                                               upload c: UnsentMutationCancellation, kind: String) throws {
        guard let db = syncDatabase, ["createFile", "modifyContent", "createDir"].contains(kind),
              (kind != "modifyContent" ? intent.baseETag == nil : ContentRevision.canonicalStrongETag(intent.baseETag) != nil),
              intent.predecessorOperationId == c.operationId else {
            throw SyncError.operationFailed("Unsent upload cancellation identity absent")
        }
        let q = try SQLiteStatement(db: db.getHandle(), sql: """
            SELECT 1 FROM sync_namespace_acceptances a WHERE a.operation_id=? AND a.vault_id=? AND a.object_id=?
              AND a.source_stable_id=? AND a.current_target_path=? AND a.operation_type=? AND a.attempted=0 AND a.state='cancelled'
              AND EXISTS (SELECT 1 FROM sync_tombstones t JOIN sync_items i ON i.vault_id=t.vault_id AND i.object_id=t.object_id AND i.remote_path=t.remote_path
                WHERE t.vault_id=a.vault_id AND t.object_id=a.object_id AND t.remote_path=a.current_target_path AND t.base_etag IS ? AND i.sync_status IN ('pendingDelete','deleted'))
              AND NOT EXISTS (SELECT 1 FROM sync_operations_wal w WHERE w.operation_id=a.operation_id AND
                (w.generation<>? OR w.retry_count<>0 OR w.phase<>'failed' OR COALESCE(w.last_error_code,'')<>'superseded-by-delete'));
            """)
        q.bindText(c.operationId, at: 1); q.bindText(intent.vaultId, at: 2); q.bindText(intent.objectId, at: 3)
        q.bindText(intent.stableId, at: 4); q.bindText(intent.targetPath, at: 5); q.bindText(kind, at: 6)
        q.bindOptionalText(intent.baseETag, at: 7); q.bindText(c.generationId, at: 8)
        guard q.step() == SQLiteStatement.rowCode else { throw StorageError.indeterminateMutation("Unsent upload cancellation authority not terminal") }
    }

    func removeCancelledLegacyUpload(_ owner: UnsentUploadOwnerContext, upload c: UnsentMutationCancellation, kind: String) throws {
        try verifyDurableUnsentUploadCancellation(owner, upload: c, kind: kind)
        if let stale = try queue.itemsForFilePersistent(fileId: owner.objectId).first(where: { $0.id == c.legacyItemId }) {
            guard stale.sourceStableId == owner.stableId, try queue.walOperationId(forLegacyItem: stale.id) == c.operationId,
                  try verifyLegacyDeleteCancellation(items: [stale], afterCommit: true),
                  try queue.removeUnstartedItemsPersistent(ids: [stale.id]) == Set([stale.id]) else {
                throw SyncError.operationFailed("Cannot remove exactly cancelled legacy upload")
            }
        }
        guard try queue.legacyItemId(forWALOperation: c.operationId) == nil else {
            throw SyncError.operationFailed("Cancelled legacy upload mirror retained")
        }
    }

    /// A cancelled never-dispatched generation has no owned remote revision.
    /// This is a local-only receipt, never permission to DELETE the path.
    func localOnlyAcceptedDeletionResult(_ item: SyncQueueItem) throws -> QueueResult? {
        guard Self.isDeletionOperation(item.operation), let intent = try acceptedFileDeletion(item: item),
              let cancelled = intent.cancelledUnsentCreate else { return nil }
        try verifyDurableUnsentUploadCancellation(intent)
        guard let vfs = activeVFS, vfs.vaultId == intent.vaultId,
              try vfs.isHiddenFileDeletion(objectId: intent.objectId, stableId: intent.stableId),
              try !queue.itemsForFilePersistent(fileId: intent.objectId).contains(where: { $0.id == cancelled.legacyItemId }),
              try queue.legacyItemId(forWALOperation: cancelled.operationId) == nil else {
            throw SyncError.operationFailed("Cancelled create owner has not reached durable local deletion")
        }
        var result = QueueResult(); result.deleted = true; result.remotePath = intent.targetPath
        return result
    }

    /// Latest accepted visible state, rather than the earliest row ordered by
    /// wall-clock timestamp. Older receipts must not resurrect a later delete.
    func durableOwnerSuccessorStatus(item: SyncQueueItem) throws -> SyncStatus? {
        guard let db = syncDatabase, let vaultId, let stable = item.sourceStableId, !stable.isEmpty else { return nil }
        let operationId = try queue.walOperationId(forLegacyItem: item.id) ?? item.id
        let s = try SQLiteStatement(db: db.getHandle(), sql: """
            SELECT successor.operation_type FROM sync_namespace_acceptances current
            JOIN sync_namespace_acceptances successor ON successor.vault_id=current.vault_id AND successor.source_stable_id=current.source_stable_id AND successor.sequence>current.sequence
            WHERE current.operation_id=? AND current.vault_id=? AND current.source_stable_id=? AND successor.state NOT IN ('confirmed','cancelled')
            ORDER BY successor.sequence DESC LIMIT 1;
            """)
        s.bindText(operationId, at: 1); s.bindText(vaultId, at: 2); s.bindText(stable, at: 3)
        let code = s.step()
        if code == SQLiteStatement.doneCode {
            return try directoryDeletionOwnsCurrentSuccessor(item:item) ? .pendingDelete : nil
        }
        guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot determine ordered successor state") }
        switch s.columnText(at: 0) { case "delete": return .pendingDelete; case "move": return .pendingMove; default: return .pendingUpload }
    }

    /// Every unresolved mutation must have an exact durable legacy mirror. The
    /// latest accepted operation determines the presentation's physical target;
    /// earlier exact moves/uploads may refer to their original slots.
    func fileOwnerPredecessor(objectId: String, stableId: String, canonicalPath: String) throws -> String? {
        guard let db = syncDatabase, let vaultId else { throw SyncError.operationFailed("Operation authority unavailable") }
        let rows = try queue.itemsForFilesPersistent(fileIds: [objectId], excludeId: "")
        var matched = Set<String>()
        for row in rows {
            switch row.operation {
            case .download: continue
            case .upload, .encryptedUpload:
                guard row.sourceStableId == stableId, let twin = try legacyUploadWALTwin(for: row, allowInFlightTwin: true) else { throw SyncError.operationFailed("Unverified pending upload predecessor") }
                matched.insert(twin.operationId)
            case .move:
                guard row.sourceStableId == stableId, let movement = try acceptedFileMove(item: row),
                      try queue.walOperationId(forLegacyItem: row.id) == movement.operationId else { throw SyncError.operationFailed("Unverified pending move predecessor") }
                matched.insert(movement.operationId)
            default: throw SyncError.operationFailed("Unverified predecessor blocks ordinary-file mutation")
            }
        }
        let statement = try SQLiteStatement(db: db.getHandle(), sql: "SELECT operation_id,source_stable_id,current_target_path,state,operation_type FROM sync_namespace_acceptances WHERE vault_id=? AND object_id=? ORDER BY sequence DESC;")
        statement.bindText(vaultId, at: 1); statement.bindText(objectId, at: 2)
        var latest: String?
        while true {
            let code = statement.step(); if code == SQLiteStatement.doneCode { break }
            guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot prove owner predecessor") }
            guard statement.columnText(at: 1) == stableId else { throw SyncError.operationFailed("Different owner in operation timeline") }
            let op = statement.columnText(at: 0), state = statement.columnText(at: 3), kind = statement.columnText(at: 4)
            if ["createFile","modifyContent","move"].contains(kind) {
                if latest == nil {
                    guard statement.columnText(at: 2) == canonicalPath else { throw SyncError.operationFailed("Latest accepted destination differs") }
                    latest = op
                }
                if !["confirmed","cancelled"].contains(state), matched.remove(op) == nil { throw SyncError.operationFailed("Pending predecessor has no exact legacy mirror") }
                _ = matched.remove(op)
            } else if !["confirmed","cancelled"].contains(state) { throw SyncError.operationFailed("Other predecessor blocks file mutation") }
        }
        guard matched.isEmpty else { throw SyncError.operationFailed("Historical mutation has no durable acceptance sequence") }
        return latest
    }

    func replayFileDeleteAcceptance(_ intent: SyncFileDeleteAcceptance, vfs: any SyncVaultAccess) throws {
        guard let db = syncDatabase, vaultId == intent.vaultId, vfs.vaultId == intent.vaultId, vfs.isEncrypted,
              try vfs.resolveItemIdentifier(intent.stableId) == intent.objectId else {
            throw SyncError.operationFailed("File delete acceptance owner changed")
        }
        try SyncGenerationCommitter(syncDatabase: db, vaultId: intent.vaultId).prepareFileDeleteAcceptance(intent)
        if let cancelled = intent.cancelledUnsentCreate ?? intent.cancelledUnsentEdit {
            try removeCancelledLegacyUpload(intent.cancellationOwner, upload: cancelled,
                kind: intent.cancelledUnsentCreate != nil ? "createFile" : "modifyContent")
        }
        guard var metadata = try metadataStore.getMetadataPersistent(fileId: intent.objectId),
              !metadata.isDirectory, metadata.name == intent.name, metadata.parentId == intent.parentId,
              metadata.remotePath == intent.targetPath else { throw SyncError.operationFailed("File delete metadata changed") }
        metadata.syncStatus = .pendingDelete
        try metadataStore.updateMetadataPersistent(metadata)
        let operation = SyncOperation.deleteItem(fileId: intent.objectId, remotePath: intent.targetPath, isDirectory: false, directoryId: nil, vaultId: intent.vaultId)
        let item = SyncQueueItem(id: intent.legacyItemId, operation: operation, createdAt: intent.createdAt,
                                 expectedETag: intent.baseETag, vaultId: intent.vaultId, sourceStableId: intent.stableId)
        try queue.conn.withTransaction {
            if let existing = try queue.itemsForFilesPersistent(fileIds: [intent.objectId], excludeId: "").first(where: { $0.id == intent.legacyItemId }) {
                guard existing.sourceStableId == intent.stableId, existing.startedAt == nil,
                      existing.operation.remotePath == intent.targetPath, try queue.walOperationId(forLegacyItem: existing.id) == intent.operationId else {
                    throw SyncError.operationFailed("File delete mirror identity changed")
                }
            } else { try queue.insertAcceptedItem(item, explicitWALOperationId: intent.operationId) }
        }
        try vfs.hideAcceptedFileDeletion(objectId: intent.objectId, stableId: intent.stableId,
                                         acceptanceToken: intent.acceptanceId, canonicalRemotePath: intent.targetPath)
        try SyncGenerationCommitter(syncDatabase: db, vaultId: intent.vaultId).activateFileDeleteAcceptance(intent)
        try queue.conn.withTransaction {
            try queue.removeCommitEntry(id: intent.journalId)
            try queue.removeRelocationGate(relocationId: intent.acceptanceId)
        }
    }

    private func fileDeletionIntent(objectId: String, stableId: String) throws -> SyncFileDeleteAcceptance? {
        guard let db = syncDatabase, let vaultId else { return nil }
        let s = try SQLiteStatement(db: db.getHandle(), sql: "SELECT intent_json FROM sync_namespace_file_deletions WHERE vault_id=? AND object_id=? AND stable_id=?;")
        s.bindText(vaultId, at: 1); s.bindText(objectId, at: 2); s.bindText(stableId, at: 3)
        let code = s.step(); if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot read deletion intent") }
        let intent = try JSONDecoder().decode(SyncFileDeleteAcceptance.self, from: Data(s.columnText(at: 0).utf8))
        guard s.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Multiple deletion intents for one owner") }
        return intent
    }

    func acceptedFileDeletion(item: SyncQueueItem) throws -> SyncFileDeleteAcceptance? {
        guard let db = syncDatabase, let vaultId else { return nil }
        let s = try SQLiteStatement(db: db.getHandle(), sql: "SELECT intent_json FROM sync_namespace_file_deletions WHERE vault_id=? AND (legacy_item_id=? OR operation_id=?);")
        s.bindText(vaultId, at: 1); s.bindText(item.id, at: 2); s.bindText(item.id, at: 3)
        let code = s.step(); if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect exact file deletion") }
        let intent = try JSONDecoder().decode(SyncFileDeleteAcceptance.self, from: Data(s.columnText(at: 0).utf8))
        guard intent.objectId == item.operation.fileId, intent.stableId == item.sourceStableId,
              intent.targetPath == item.operation.remotePath else { throw SyncError.operationFailed("File deletion identity mismatch") }
        return intent
    }

    /// The host and Finder extension share the persistent consumer queue.
    /// A process without the accepted vault must not write a remote-proof
    /// retry delay that prevents the correct extension from recovering.
    func requireAcceptedDeletionRecoveryOwner(_ item: SyncQueueItem) throws {
        if let file = try acceptedFileDeletion(item: item) {
            guard let vfs = activeVFS, vfs.vaultId == file.vaultId, vfs.isEncrypted,
                  try vfs.isHiddenFileDeletion(objectId: file.objectId, stableId: file.stableId) else {
                throw AcceptedDeletionRecoveryAwaitingOwner()
            }
        } else if let directory = try acceptedDirectoryDeletion(item: item) {
            guard let vfs = activeVFS as? any DirectorySnapshotVaultAccess,
                  vfs.vaultId == directory.snapshot.vaultId, vfs.isEncrypted else {
                throw AcceptedDeletionRecoveryAwaitingOwner()
            }
        }
    }

    /// Previously persisted delays for a wrong process are not remote
    /// failures. Permit the actual owner to recover them immediately.
    func isPriorDeletionOwnerDeferral(_ message: String?) -> Bool {
        guard let message else { return false }
        return message.hasSuffix("Cannot resolve a confirmed item identity without its vault")
            || message.hasSuffix("Accepted directory deletion awaits its original vault")
            || message.hasSuffix("Accepted delete owner is not hidden")
    }

    /// Only a fully identified ordinary-file intent may continue after its
    /// consumer dies. Under single-writer semantics, the same observed strong
    /// revision is still the same requested deletion; an old untyped claim or
    /// a partially deleted wrapper is never dispatched again by this route.
    func resumeInterruptedAcceptedOrdinaryDeletion(_ item: SyncQueueItem,
        legacyItemId: String? = nil) async throws -> QueueResult? {
        guard let intent = try acceptedFileDeletion(item: item),
              Self.shortenedFileWrapper(intent.targetPath) == nil,
              intent.targetPath.hasSuffix(".c9r"),
              case .deleteItem(_, _, false, nil, let operationVault) = item.operation,
              operationVault == intent.vaultId,
              syncDatabase != nil, let vfs = activeVFS, vfs.isEncrypted,
              vfs.vaultId == intent.vaultId, let storage = getStorageClient(),
              try vfs.isHiddenFileDeletion(objectId: intent.objectId, stableId: intent.stableId),
              try matchesAcceptedDeletionOwner(item, walOperationId: intent.operationId),
              try !queue.hasReplayableCompletion(operationId: item.id) else { return nil }

        let admission = try vfs.acquireQueuedNamespaceAdmission(operation: item.operation, sourceStableId: item.sourceStableId)
        defer { admission?.release() }
        guard try vfs.isHiddenFileDeletion(objectId: intent.objectId, stableId: intent.stableId),
              try matchesAcceptedDeletionOwner(item, walOperationId: intent.operationId) else { return nil }
        try assertNoDeletionProofMutations(item: item, descendants: [],
            legacyItemId: legacyItemId, walOperationId: intent.operationId)
        let tag = try exactAcceptedDeletionRevision(intent)
        do {
            try await StorageContentVerification.deleteSingleWriterResource(storage: storage,
                path: intent.targetPath, expectedETag: tag, isDirectory: false)
        } catch StorageError.serverError(let status, let message)
            where status == 412 && message == "Accepted deletion revision changed" {
            // A new version is not the accepted delete target. Retain the
            // exact blocked intent and use the ordinary conflict restoration.
            try blockVerifiedFileDeletionRevisionConflict(intent, item: item, legacyItemId: legacyItemId)
            throw InterruptedOrdinaryDeleteBlocked()
        }
        return try await proveDeletionAbsent(item, directory: false, legacyItemId: legacyItemId)
    }

    /// Only callers which have independently proved the current revision
    /// differs before a destructive dispatch may transition the exact intent.
    func blockVerifiedFileDeletionRevisionConflict(_ intent: SyncFileDeleteAcceptance,
        item: SyncQueueItem, legacyItemId: String? = nil) throws {
        guard let db = syncDatabase, try acceptedFileDeletion(item: item) == intent else {
            throw SyncError.operationFailed("Deletion conflict lost exact acceptance")
        }
        try withJournalCommit {
            let message = "Accepted deletion revision changed"
            let mirrorId = legacyItemId ?? intent.legacyItemId
            if try queue.allItemsPersistent().contains(where: { $0.id == mirrorId }) {
                try queue.recordFailure(id: mirrorId, message: message, conflict: true, nextAttemptAt: nil)
            }
            _ = try SyncOperationsWALQueue(syncDatabase: db, vaultId: intent.vaultId, legacyQueue: queue)
                .recordWALFailure(operationId: intent.operationId, errorMessage: message,
                    conflict: true, isAuth: false, isPermanent: false,
                    retryCount: item.retryCount, updateItemState: false)
        }
    }

    /// The only alternative to a full predecessor receipt is a dedicated
    /// exact interrupted-upload cancellation bound to this accepted file DELETE.
    func interruptedUploadObservationForFileDelete(_ intent:SyncFileDeleteAcceptance) throws -> AbortedUploadObservation? {
        guard let db=syncDatabase,let predecessor=intent.predecessorOperationId else {return nil}
        let s=try SQLiteStatement(db:db.getHandle(),sql:"""
            SELECT p.proof_json,p.legacy_item_id,a.operation_type FROM sync_interrupted_upload_deletions p
            JOIN sync_namespace_acceptances a ON a.operation_id=p.operation_id AND a.vault_id=p.vault_id
            WHERE p.operation_id=? AND p.deletion_operation_id=? AND p.deletion_kind='file' AND p.vault_id=? AND p.object_id=? AND p.stable_id=?
              AND p.target_path=? AND p.acceptance_token=? AND a.object_id=p.object_id AND a.source_stable_id=p.stable_id
              AND a.current_target_path=p.target_path AND a.legacy_item_id=p.legacy_item_id
              AND a.operation_type IN ('createFile','modifyContent') AND a.attempted=1 AND a.state='cancelled';
            """)
        for (idx,value) in [predecessor,intent.operationId,intent.vaultId,intent.objectId,intent.stableId,intent.targetPath,intent.acceptanceId].enumerated(){s.bindText(value,at:Int32(idx+1))}
        let step=s.step();if step==SQLiteStatement.doneCode{return nil}
        guard step==SQLiteStatement.rowCode,try !queue.itemsForFilePersistent(fileId:intent.objectId).contains(where:{$0.id==s.columnText(at:1)}) else {
            throw StorageError.indeterminateMutation("Interrupted upload mirror cleanup unavailable")
        }
        let observation=try JSONDecoder().decode(AbortedUploadObservation.self,from:Data(s.columnText(at:0).utf8))
        guard (observation.etag==nil && observation.ciphertextSize==nil && observation.retainedBaseRevision != true) ||
              (ContentRevision.canonicalStrongETag(observation.etag) != nil && (observation.ciphertextSize ?? -1)>=0 &&
                  (observation.retainedBaseRevision != true || (s.columnText(at:2)=="modifyContent" && ContentRevision.sameStrongETag(observation.etag,intent.baseETag)))) else {
            throw SyncError.operationFailed("Malformed interrupted upload deletion observation")
        }
        return observation
    }

    func exactAcceptedDeletionRevision(_ intent: SyncFileDeleteAcceptance) throws -> String {
        if let observed=try interruptedUploadObservationForFileDelete(intent) {
            guard let tag=ContentRevision.canonicalStrongETag(observed.etag) else {
                throw StorageError.indeterminateMutation("Interrupted upload is absent; requires independent absence proof")
            }
            return tag
        }
        if intent.cancelledUnsentEdit != nil {
            try verifyDurableUnsentUploadCancellation(intent)
            guard let base = try? StorageContentVerification.mutationETag(intent.baseETag, required: true) else {
                throw StorageError.indeterminateMutation("Cancelled edit has no exact confirmed base revision")
            }
            return base
        }
        return try exactOwnerRevision(predecessor: intent.predecessorOperationId, vaultId: intent.vaultId,
            objectId: intent.objectId, stableId: intent.stableId, canonicalPath: intent.targetPath, baseETag: intent.baseETag)
    }

    func exactOwnerRevision(predecessor: String?, vaultId: String, objectId: String, stableId: String,
                            canonicalPath: String, baseETag: String?) throws -> String {
        guard let db = syncDatabase else { throw SyncError.operationFailed("Missing operation authority") }
        if let predecessor {
            let s = try SQLiteStatement(db: db.getHandle(), sql: "SELECT confirmed_etag FROM sync_namespace_acceptances WHERE operation_id=? AND vault_id=? AND object_id=? AND source_stable_id=? AND current_target_path=? AND state='confirmed';")
            s.bindText(predecessor, at: 1); s.bindText(vaultId, at: 2); s.bindText(objectId, at: 3); s.bindText(stableId, at: 4); s.bindText(canonicalPath, at: 5)
            guard s.step() == SQLiteStatement.rowCode, let tag = try? StorageContentVerification.mutationETag(s.columnOptionalText(at: 0), required: true) else { throw StorageError.indeterminateMutation("Prior accepted mutation has no verified revision") }
            return tag
        }
        guard let tag = try? StorageContentVerification.mutationETag(baseETag, required: true) else { throw StorageError.indeterminateMutation("Accepted mutation has no strong baseline") }
        return tag
    }
}

struct InterruptedOrdinaryDeleteBlocked: Error {}
struct AcceptedDeletionRecoveryAwaitingOwner: Error {}
