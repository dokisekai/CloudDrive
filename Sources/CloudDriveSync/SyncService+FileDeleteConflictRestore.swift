import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

extension SyncService {
    /// Only the precise pre-dispatch version check authorizes restoration.
    /// Other 412s, type changes, incomplete directory deletes and ambiguous
    /// remote outcomes remain blocked for review, never interpreted as a
    /// successful deletion or a new version.
    private func restorableFileDeleteConflicts() throws -> [SyncFileDeleteAcceptance] {
        guard let db = syncDatabase, let vaultId else { return [] }
        let row = try SQLiteStatement(db: db.getHandle(), sql: """
            SELECT d.intent_json FROM sync_namespace_file_deletions d
            JOIN sync_namespace_acceptances a ON a.operation_id=d.operation_id AND a.vault_id=d.vault_id
            JOIN sync_operations_wal w ON w.operation_id=d.operation_id AND w.vault_id=d.vault_id
            WHERE d.vault_id=? AND a.state='blocked' AND w.phase='blocked'
              AND w.last_error_code='conflict'
              AND w.last_error_message LIKE '%Accepted deletion revision changed'
            LIMIT 32;
            """)
        row.bindText(vaultId, at: 1)
        var result: [SyncFileDeleteAcceptance] = []
        while true {
            let code = row.step()
            if code == SQLiteStatement.doneCode { return result }
            guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect delete conflicts") }
            result.append(try JSONDecoder().decode(SyncFileDeleteAcceptance.self, from: Data(row.columnText(at: 0).utf8)))
        }
    }

    /// Called by the already-leased queue consumer. No file bytes are fetched
    /// and no network mutation is permitted during conflict recovery.
    func recoverFileDeleteRevisionConflicts() async {
        guard let vfs = activeVFS, vfs.isEncrypted, vfs.vaultId == vaultId else { return }
        do {
            for deletion in try restorableFileDeleteConflicts() {
                if Task.isCancelled { return }
                do {
                    // Recreated same-name local successors must never be displaced.
                    let hidden = try vfs.hiddenFileSlotOwners(remotePath: deletion.targetPath)
                    guard hidden.count == 1, hidden[0].objectId == deletion.objectId,
                          hidden[0].stableId == deletion.stableId,
                          hidden[0].acceptedDeleteToken == deletion.acceptanceId else { continue }
                    let oldRevision = try exactAcceptedDeletionRevision(deletion)
                    guard let remote = try await vfs.readFileDeletionConflict(name: deletion.name,
                        parentId: deletion.parentId, remotePath: deletion.targetPath),
                        !remote.isDirectory, remote.remotePath == deletion.targetPath,
                        let newRevision = ContentRevision.canonicalStrongETag(remote.etag),
                        !ContentRevision.sameStrongETag(oldRevision, newRevision) else { continue }
                    let freshId = "file_pending_" + UUID().uuidString
                    let metadata = FileMetadata(fileId: freshId, name: deletion.name, parentId: deletion.parentId,
                        isDirectory: false, syncStatus: .cloudOnly, remotePath: deletion.targetPath,
                        size: remote.size, remoteModifiedAt: remote.modifiedAt, etag: newRevision, remoteETag: newRevision)
                    let restore = SyncFileDeleteConflictRestore(deletion: deletion, observed: metadata,
                        restoredStableId: "fp_" + UUID().uuidString)
                    try withJournalCommit {
                        guard try !queue.hasCommitEntry(id: restore.journalId) else { return }
                        // Capture only one replacement identity for this exact old operation.
                        guard try restorableFileDeleteConflicts().contains(deletion) else { return }
                        try validateFileDeleteConflictRestore(restore)
                        try queue.persistCommitEntry(SyncCommitEntry(id: restore.journalId,
                            kind: .fileDeleteConflictRestore, fileDeleteConflictRestore: restore))
                        try replayFileDeleteConflictRestore(restore, vfs: vfs)
                    }
                } catch {
                    Logger.shared.warning(.sync, "Delete conflict remains safely paused: \(error.localizedDescription)")
                }
            }
        } catch {
            Logger.shared.warning(.sync, "Cannot inspect blocked delete conflicts: \(error.localizedDescription)")
        }
    }

    private func validateFileDeleteConflictRestore(_ restore: SyncFileDeleteConflictRestore) throws {
        let d = restore.deletion
        guard vaultId == d.vaultId, restore.observed.remotePath == d.targetPath,
              restore.observed.name == d.name, restore.observed.parentId == d.parentId,
              restore.observed.syncStatus == .cloudOnly, restore.observed.localPath == nil,
              !restore.observed.isDirectory, restore.observed.fileId != d.objectId,
              let revision = restore.observed.etag,
              ContentRevision.canonicalStrongETag(revision) != nil,
              !ContentRevision.sameStrongETag(try exactAcceptedDeletionRevision(d), revision),
              let db = syncDatabase else {
            throw SyncError.operationFailed("Delete conflict restoration proof invalid")
        }
        let q = try SQLiteStatement(db: db.getHandle(), sql: """
            SELECT a.state,w.phase,w.last_error_code,w.last_error_message
            FROM sync_namespace_acceptances a JOIN sync_operations_wal w
              ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id
            WHERE a.operation_id=? AND a.vault_id=? AND a.object_id=? AND a.source_stable_id=?
              AND a.current_target_path=? AND w.generation=? AND w.operation_type='delete';
            """)
        q.bindText(d.operationId, at: 1); q.bindText(d.vaultId, at: 2); q.bindText(d.objectId, at: 3)
        q.bindText(d.stableId, at: 4); q.bindText(d.targetPath, at: 5); q.bindText(d.generationId, at: 6)
        guard q.step() == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Delete conflict lost exact operation proof") }
        let alreadyCancelled = q.columnText(at: 0) == "cancelled" && q.columnText(at: 1) == "cancelled"
            && q.columnText(at: 2) == "delete-conflict-restored"
        guard alreadyCancelled || (q.columnText(at: 0) == "blocked" && q.columnText(at: 1) == "blocked"
            && q.columnText(at: 2) == "conflict" && q.columnOptionalText(at: 3)?.hasSuffix("Accepted deletion revision changed") == true) else {
            throw SyncError.operationFailed("Delete conflict is not a verified pre-dispatch mismatch")
        }
        guard try queue.itemsForFilePersistent(fileId: d.objectId).allSatisfy({ $0.id == d.legacyItemId && $0.sourceStableId == d.stableId }) else {
            throw SyncError.operationFailed("Delete conflict has independent local work")
        }
        let other = try SQLiteStatement(db: db.getHandle(), sql: """
            SELECT 1 FROM sync_namespace_acceptances
            WHERE vault_id=? AND operation_id<>? AND (object_id=? OR current_target_path=?)
              AND state NOT IN ('confirmed','cancelled') LIMIT 1;
            """)
        other.bindText(d.vaultId, at: 1); other.bindText(d.operationId, at: 2)
        other.bindText(d.objectId, at: 3); other.bindText(d.targetPath, at: 4)
        guard other.step() == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Delete conflict has a namespace successor")
        }
    }

    /// Journal replay is local only. The cancelled operation is never reported
    /// as a remote DELETE receipt, and the new visible identity owns no upload.
    func replayFileDeleteConflictRestore(_ restore: SyncFileDeleteConflictRestore, vfs: any SyncVaultAccess) throws {
        guard vfs.vaultId == restore.deletion.vaultId, vfs.isEncrypted, let db = syncDatabase else {
            throw SyncError.operationFailed("Delete conflict recovery awaits its vault")
        }
        let d = restore.deletion
        try validateFileDeleteConflictRestore(restore)
        try vfs.restoreFileDeletionConflict(objectId: d.objectId, stableId: d.stableId,
            acceptanceToken: d.acceptanceId, replacement: restore.observed, replacementStableId: restore.restoredStableId)
        if let existing = try metadataStore.getMetadataPersistent(fileId: restore.observed.fileId) {
            // A read-only listing may have refreshed observation timestamps
            // between local journal phases. Never overwrite independently
            // materialized content or user edits on the replacement.
            guard existing.name == restore.observed.name, existing.parentId == restore.observed.parentId,
                  existing.remotePath == restore.observed.remotePath, !existing.isDirectory,
                  existing.syncStatus == .cloudOnly, existing.localPath == nil,
                  ContentRevision.sameStrongETag(existing.etag, restore.observed.etag) else {
                throw SyncError.operationFailed("Restored file metadata changed")
            }
        } else {
            try metadataStore.updateMetadataPersistent(restore.observed)
        }
        try db.withTransaction {
            let handle = try db.getHandle()
            let cancelWAL = try SQLiteStatement(db: handle, sql: """
                UPDATE sync_operations_wal SET phase='cancelled',last_error_code='delete-conflict-restored',
                    last_error_message=NULL,next_retry_at=NULL,updated_at=?
                WHERE vault_id=? AND operation_id=? AND object_id=? AND source_stable_id=? AND generation=?
                  AND phase IN ('blocked','cancelled');
                """)
            cancelWAL.bindDouble(Date().timeIntervalSince1970, at: 1)
            cancelWAL.bindText(d.vaultId, at: 2); cancelWAL.bindText(d.operationId, at: 3)
            cancelWAL.bindText(d.objectId, at: 4); cancelWAL.bindText(d.stableId, at: 5); cancelWAL.bindText(d.generationId, at: 6)
            guard cancelWAL.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: handle) == 1 else {
                throw SyncError.operationFailed("Cannot cancel exact conflicted delete WAL")
            }
            // The generic cancellation trigger correctly marks an attempted
            // operation unknown. This exact journal proves a pre-dispatch
            // revision mismatch, so terminalize only its verified WAL row here,
            // in the same transaction; never relax the generic trigger.
            let cancel = try SQLiteStatement(db: handle, sql: """
                UPDATE sync_namespace_acceptances SET state='cancelled'
                WHERE vault_id=? AND operation_id=? AND object_id=? AND source_stable_id=?
                  AND state IN ('blocked','unknown','cancelled')
                  AND EXISTS (SELECT 1 FROM sync_operations_wal w
                    WHERE w.vault_id=sync_namespace_acceptances.vault_id
                      AND w.operation_id=sync_namespace_acceptances.operation_id
                      AND w.object_id=sync_namespace_acceptances.object_id
                      AND w.source_stable_id=sync_namespace_acceptances.source_stable_id
                      AND w.phase='cancelled' AND w.last_error_code='delete-conflict-restored');
                """)
            cancel.bindText(d.vaultId, at: 1); cancel.bindText(d.operationId, at: 2)
            cancel.bindText(d.objectId, at: 3); cancel.bindText(d.stableId, at: 4)
            guard cancel.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: handle) == 1 else {
                throw SyncError.operationFailed("Cannot cancel exact conflicted deletion authority")
            }
            // An obsolete unconfirmed tombstone must not follow the new owner.
            let tombstone = try SQLiteStatement(db: handle, sql: "DELETE FROM sync_tombstones WHERE vault_id=? AND object_id=? AND remote_path=? AND remote_confirmed=0;")
            tombstone.bindText(d.vaultId, at: 1); tombstone.bindText(d.objectId, at: 2); tombstone.bindText(d.targetPath, at: 3)
            guard tombstone.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot retire conflicted tombstone") }
            let retire = try SQLiteStatement(db: handle, sql: "UPDATE sync_items SET sync_status='deleted' WHERE vault_id=? AND object_id=? AND remote_path=? AND sync_status IN ('pendingDelete','deleted');")
            retire.bindText(d.vaultId, at: 1); retire.bindText(d.objectId, at: 2); retire.bindText(d.targetPath, at: 3)
            guard retire.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: handle) == 1 else {
                throw SyncError.operationFailed("Cannot retire obsolete logical metadata")
            }
        }
        try metadataStore.removeMetadataPersistent(fileId: d.objectId)
        try queue.conn.withTransaction {
            try queue.removeItemsPersistent(ids: [d.legacyItemId])
            try queue.removeCommitEntry(id: restore.journalId)
            try queue.removeRelocationGate(relocationId: restore.gateId)
        }
        if notifiesFileProvider {
            notifyFileChanged(vaultId: d.vaultId, fileId: restore.observed.fileId, parentId: d.parentId)
            notifyVaultReconciled(vaultId: d.vaultId)
            // The existing background app receives this local system-notice
            // event. No cleartext filename or vault name goes into the notice.
            let language = LocalizationCatalog.shared.systemLanguage()
            DistributedNotificationCenter.default().postNotificationName(
                NSNotification.Name("net.aabg.CloudDrive.userNotice"), object: nil,
                userInfo: ["title": LocalizationCatalog.shared.text("notice_file_changed_not_deleted", language: language),
                           "message": LocalizationCatalog.shared.text("notice_current_version_restored", language: language)],
                deliverImmediately: true)
        }
        Logger.shared.info(.sync, "Verified stale deletion cancelled; cloud-only replacement projected")
    }
}
