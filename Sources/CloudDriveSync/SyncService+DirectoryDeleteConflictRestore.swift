import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

extension SyncService {
    /// Old exact-snapshot plans may have never dispatched any DELETE but be
    /// permanently blocked by a changed leaf revision. Do not convert the old
    /// delete into a new one. Authenticate the current tree without mutations,
    /// cancel the old receipt, and let Finder enumerate fresh stable owners.
    func recoverUndispatchedDirectoryRevisionConflict(_ item: SyncQueueItem, error: Error) async throws -> Bool {
        guard error.localizedDescription.contains("Directory physical member strong revision differs from accepted version"),
              let intent = try acceptedDirectoryDeletion(item: item),
              let vfs = activeVFS as? any SingleWriterDirectoryTraversalVaultAccess,
              try !queue.hasReplayableCompletion(operationId: item.id),
              vfs.isEncrypted, vfs.vaultId == intent.snapshot.vaultId else { return false }
        let admission = try vfs.acquireQueuedNamespaceAdmission(operation: item.operation, sourceStableId: item.sourceStableId)
        defer { admission?.release() }
        try validateUndispatchedDirectoryRestore(intent, allowCancelled: false)
        try vfs.validateHiddenDirectoryDeletion(snapshot: intent.snapshot, acceptanceToken: intent.acceptanceId)
        try verifyDirectoryMetadataSnapshot(intent.snapshot, allowMissing: false)
        let entries = Dictionary(uniqueKeysWithValues: intent.snapshot.entries.map { ($0.entryPath, $0) })
        let root = intent.snapshot.root
        var todo = [SingleWriterDeleteNode(name: root.name, parentId: root.parentId, entryPath: root.entryPath, directoryId: root.objectId)]
        var visited = Set<String>(), changed = false
        let legacy = try confirmedLegacyDirectoryBackupEvidence(snapshot: intent.snapshot)
        while let node = todo.popLast() {
            guard let entry = entries[node.entryPath], visited.insert(node.entryPath).inserted,
                  entry.name == node.name, entry.parentId == node.parentId,
                  node.directoryId == (entry.isDirectory ? entry.objectId : nil) else {
                throw SyncError.operationFailed("Directory conflict current tree differs from exact owner")
            }
            var parents = legacy.parents[entry.objectId] ?? []
            let strict = legacy.strictOwners.contains(entry.objectId)
            if entry.isDirectory && !strict { parents.insert(entry.parentId) }
            let frame = try await vfs.prepareSingleWriterDeleteFrame(node: node, allowedLegacyParents: parents, requireBackup: strict)
            guard frame.node == node, !frame.actions.isEmpty else { throw SyncError.operationFailed("Directory conflict current tree incomplete") }
            if !entry.isDirectory, let revision = ContentRevision.canonicalStrongETag(frame.actions.first(where: { $0.path == entry.entryPath })?.observedRevision),
               !ContentRevision.sameStrongETag(revision, entry.acceptedETag) { changed = true }
            todo.append(contentsOf: frame.children)
        }
        guard visited == Set(entries.keys), changed else { return false }
        try withJournalCommit {
            try validateUndispatchedDirectoryRestore(intent, allowCancelled: false)
            let id = "directoryDeleteConflictRestore:" + intent.acceptanceId
            try queue.persistCommitEntry(SyncCommitEntry(id: id, kind: .directoryDeleteConflictRestore, directoryDeleteConflictRestore: intent))
            try replayDirectoryDeleteConflictRestore(intent, readyToRelease: false, vfs: vfs)
        }
        return true
    }

    private func validateUndispatchedDirectoryRestore(_ intent: SyncDirectoryDeleteAcceptance, allowCancelled: Bool) throws {
        guard let db = syncDatabase, intent.snapshot.vaultId == vaultId,
              intent.singleWriterTraversal != true, (intent.deferredPredecessors ?? []).isEmpty,
              (intent.cancelledChildUploads ?? []).isEmpty, (intent.moveDeltas ?? []).isEmpty,
              (intent.snapshot.excludedOwners ?? []).isEmpty,
              intent.snapshot.entries.allSatisfy({ !$0.localOnly && $0.stableId.hasPrefix("fp_") }) else {
            throw SyncError.operationFailed("Directory conflict is not a settled undispatched snapshot")
        }
        try validateDirectorySnapshotShape(intent.snapshot)
        let h = try db.getHandle(), root = intent.snapshot.root
        let authority = try SQLiteStatement(db: h, sql: """
            SELECT a.state,w.phase,w.last_error_code,p.intent_json FROM sync_namespace_acceptances a
            JOIN sync_operations_wal w ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id AND w.object_id=a.object_id AND w.source_stable_id=a.source_stable_id
            JOIN sync_directory_delete_plans p ON p.operation_id=a.operation_id AND p.vault_id=a.vault_id
            WHERE a.vault_id=? AND a.operation_id=? AND a.object_id=? AND a.source_stable_id=? AND w.generation=? AND w.operation_type='delete';
            """)
        authority.bindText(intent.snapshot.vaultId, at: 1); authority.bindText(intent.operationId, at: 2)
        authority.bindText(root.objectId, at: 3); authority.bindText(root.stableId, at: 4); authority.bindText(intent.generationId, at: 5)
        guard authority.step() == SQLiteStatement.rowCode,
              try JSONDecoder().decode(SyncDirectoryDeleteAcceptance.self, from: Data(authority.columnText(at: 3).utf8)) == intent else {
            throw SyncError.operationFailed("Directory conflict lost exact acceptance")
        }
        let cancelled = authority.columnText(at: 0) == "cancelled" && authority.columnText(at: 1) == "cancelled" && authority.columnText(at: 2) == "delete-conflict-restored"
        guard (allowCancelled && cancelled) || (["sending", "unknown", "committed", "blocked"].contains(authority.columnText(at: 0)) && ["sending", "committed", "blocked"].contains(authority.columnText(at: 1))) else {
            throw SyncError.operationFailed("Directory conflict receipt is not eligible")
        }
        _ = authority.step()
        let attempted = try SQLiteStatement(db: h, sql: """
            SELECT 1 FROM sync_directory_delete_actions WHERE operation_id=? AND phase<>'planned'
            UNION ALL SELECT 1 FROM sync_single_writer_delete_nodes WHERE operation_id=?
            LIMIT 1;
            """)
        attempted.bindText(intent.operationId, at: 1); attempted.bindText(intent.operationId, at: 2)
        guard attempted.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Directory deletion may have partially executed; retain") }
        for e in intent.snapshot.entries {
            let competing = try SQLiteStatement(db: h, sql: "SELECT 1 FROM sync_namespace_acceptances WHERE vault_id=? AND operation_id<>? AND (object_id=? OR current_target_path=?) AND state NOT IN ('confirmed','cancelled') LIMIT 1;")
            competing.bindText(intent.snapshot.vaultId, at: 1); competing.bindText(intent.operationId, at: 2); competing.bindText(e.objectId, at: 3); competing.bindText(e.entryPath, at: 4)
            guard competing.step() == SQLiteStatement.doneCode,
                  try queue.itemsForFilePersistent(fileId: e.objectId).allSatisfy({ $0.id == intent.legacyItemId && $0.sourceStableId == root.stableId }) else {
                throw SyncError.operationFailed("Independent local mutation prevents directory restoration")
            }
            let pending = try SQLiteStatement(db: h, sql: "SELECT 1 FROM sync_operations_wal WHERE vault_id=? AND object_id=? AND operation_id<>? AND phase NOT IN ('succeeded','cancelled') LIMIT 1;")
            pending.bindText(intent.snapshot.vaultId, at: 1); pending.bindText(e.objectId, at: 2); pending.bindText(intent.operationId, at: 3)
            let dirty = try SQLiteStatement(db: h, sql: "SELECT 1 FROM item_generations WHERE vault_id=? AND object_id=? AND is_dirty<>0 LIMIT 1;")
            dirty.bindText(intent.snapshot.vaultId, at: 1); dirty.bindText(e.objectId, at: 2)
            guard pending.step() == SQLiteStatement.doneCode, dirty.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Directory conflict has independent WAL or locally dirty generation")
            }
            let proof = try SQLiteStatement(db: h, sql: "SELECT 1 FROM sync_tombstones WHERE vault_id=? AND object_id=? AND remote_confirmed<>0 LIMIT 1;")
            proof.bindText(intent.snapshot.vaultId, at: 1); proof.bindText(e.objectId, at: 2)
            guard proof.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Directory member has confirmed deletion evidence") }
        }
    }

    func replayDirectoryDeleteConflictRestore(_ intent: SyncDirectoryDeleteAcceptance, readyToRelease: Bool, vfs: any DirectorySnapshotVaultAccess) throws {
        guard let db = syncDatabase, vfs.vaultId == intent.snapshot.vaultId, vfs.isEncrypted else { throw SyncError.operationFailed("Directory restore awaits vault") }
        let id = "directoryDeleteConflictRestore:" + intent.acceptanceId, root = intent.snapshot.root
        if !readyToRelease {
            try validateUndispatchedDirectoryRestore(intent, allowCancelled: true)
            try verifyDirectoryMetadataSnapshot(intent.snapshot, allowMissing: true)
            try vfs.retireAcceptedDirectoryDeletion(snapshot: intent.snapshot, acceptanceToken: intent.acceptanceId)
            try db.withTransaction {
                let h = try db.getHandle()
                let cancel = try SQLiteStatement(db: h, sql: "UPDATE sync_operations_wal SET phase='cancelled',last_error_code='delete-conflict-restored',last_error_message='Verified directory revision conflict restored',next_retry_at=NULL,updated_at=? WHERE operation_id=? AND vault_id=? AND object_id=? AND source_stable_id=? AND generation=? AND phase IN ('sending','committed','blocked','cancelled');")
                cancel.bindDouble(Date().timeIntervalSince1970, at: 1); cancel.bindText(intent.operationId, at: 2); cancel.bindText(intent.snapshot.vaultId, at: 3); cancel.bindText(root.objectId, at: 4); cancel.bindText(root.stableId, at: 5); cancel.bindText(intent.generationId, at: 6)
                guard cancel.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: h) == 1 else { throw SyncError.operationFailed("Cannot cancel exact old directory WAL") }
                let a = try SQLiteStatement(db: h, sql: "UPDATE sync_namespace_acceptances SET state='cancelled' WHERE operation_id=? AND vault_id=? AND object_id=? AND source_stable_id=? AND state IN ('sending','unknown','committed','blocked','cancelled');")
                a.bindText(intent.operationId, at: 1); a.bindText(intent.snapshot.vaultId, at: 2); a.bindText(root.objectId, at: 3); a.bindText(root.stableId, at: 4)
                guard a.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: h) == 1 else { throw SyncError.operationFailed("Cannot cancel exact old directory acceptance") }
                for e in intent.snapshot.entries {
                    let t = try SQLiteStatement(db: h, sql: "DELETE FROM sync_tombstones WHERE vault_id=? AND object_id=? AND remote_path=? AND remote_confirmed=0;")
                    t.bindText(intent.snapshot.vaultId, at: 1); t.bindText(e.objectId, at: 2); t.bindText(e.entryPath, at: 3)
                    guard t.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot remove unconfirmed directory tombstone") }
                    // Do not DELETE the mirror: the stable-ID acceptance history
                    // and WAL are foreign-key children of this logical UUID.
                    // A new online observation will populate the current ETag.
                    let m = try SQLiteStatement(db: h, sql: "UPDATE sync_items SET sync_status=?,current_generation=NULL,etag=NULL,updated_at=? WHERE vault_id=? AND object_id=? AND remote_path=? AND sync_status IN ('pendingDelete','deleted','synced','cloudOnly');")
                    m.bindText(e.isDirectory ? "synced" : "cloudOnly", at: 1); m.bindDouble(Date().timeIntervalSince1970, at: 2)
                    m.bindText(intent.snapshot.vaultId, at: 3); m.bindText(e.objectId, at: 4); m.bindText(e.entryPath, at: 5)
                    guard m.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: h) == 1 else { throw SyncError.operationFailed("Cannot reset exact obsolete directory metadata mirror") }
                }
            }
            for e in intent.snapshot.entries { try metadataStore.removeMetadataPersistent(fileId: e.objectId) }
            try queue.conn.withTransaction {
                try queue.removeItemsPersistent(ids: [intent.legacyItemId])
                // Persist the release phase BEFORE permitting any online
                // enumeration to reuse the same Cryptomator directory UUIDs.
                try queue.persistCommitEntry(SyncCommitEntry(id: id, kind: .directoryDeleteConflictRestore,
                    directoryDeleteConflictRestore: intent, directoryDeleteConflictReadyToRelease: true))
            }
        }
        let terminal = try SQLiteStatement(db: db.getHandle(), sql: "SELECT 1 FROM sync_namespace_acceptances a JOIN sync_operations_wal w ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id AND w.object_id=a.object_id AND w.source_stable_id=a.source_stable_id WHERE a.vault_id=? AND a.operation_id=? AND a.object_id=? AND a.source_stable_id=? AND a.state='cancelled' AND w.phase='cancelled' AND w.last_error_code='delete-conflict-restored';")
        terminal.bindText(intent.snapshot.vaultId, at: 1); terminal.bindText(intent.operationId, at: 2); terminal.bindText(root.objectId, at: 3); terminal.bindText(root.stableId, at: 4)
        guard terminal.step() == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Directory restore lacks cancelled authority") }
        _ = terminal.step()
        try vfs.releaseRestoredDirectoryDeletion(snapshot: intent.snapshot, acceptanceToken: intent.acceptanceId)
        try queue.conn.withTransaction {
            try queue.removeCommitEntry(id: id)
            try queue.removeRelocationGate(relocationId: id)
        }
        if notifiesFileProvider { notifyVaultReconciled(vaultId: intent.snapshot.vaultId) }
        Logger.shared.info(.sync, "Verified directory revision conflict cancelled; current cloud tree may be re-enumerated")
    }
}
