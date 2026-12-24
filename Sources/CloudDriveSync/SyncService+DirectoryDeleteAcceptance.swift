import Foundation
import CloudDriveContracts
import CloudDriveStorage
import CloudDrivePersistence
import CloudDriveSupport

extension SyncService {
    /// Historical CloudDrive wrote parentDirId into the encrypted backup.
    /// A prior parent is admissible only through a continuous, confirmed,
    /// stable-owner directory-MOVE chain ending at this exact presentation.
    /// No physical mutation and no inference from a clear name or timestamp.
    func confirmedLegacyDirectoryBackupEvidence(snapshot: AcceptedDirectoryDeleteSnapshot) throws -> (parents: [String: Set<String>], strictOwners: Set<String>) {
        guard let db = syncDatabase, snapshot.vaultId == vaultId else { return ([:], []) }
        var result = [String: Set<String>]()
        var strictOwners = Set<String>()
        for entry in snapshot.entries where entry.isDirectory && !entry.localOnly {
            guard let content = entry.contentDirectoryPath else { continue }
            // Any modern typed creation receipt permanently disallows the
            // historical parent-ID compatibility exception for this UUID.
            // The directory's original content address is invariant on MOVE.
            let creationProof = try SQLiteStatement(db: db.getHandle(), sql: """
                SELECT c.receipt_json FROM sync_namespace_directory_creates c
                WHERE c.vault_id=? AND c.object_id=? AND c.stable_id=? AND c.receipt_json IS NOT NULL;
                """)
            creationProof.bindText(snapshot.vaultId, at: 1); creationProof.bindText(entry.objectId, at: 2); creationProof.bindText(entry.stableId, at: 3)
            let creationProofCode = creationProof.step()
            if creationProofCode == SQLiteStatement.rowCode {
                let proof = try JSONDecoder().decode(DirectoryCreationPhysicalReceipt.self, from: Data(creationProof.columnText(at: 0).utf8))
                guard proof.directoryId == entry.objectId, proof.contentDirectoryPath == content,
                      creationProof.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Modern directory backup receipt identity differs") }
                strictOwners.insert(entry.objectId)
                continue
            }
            guard creationProofCode == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot inspect historical directory creation evidence") }
            let q = try SQLiteStatement(db: db.getHandle(), sql: """
                SELECT m.intent_json,m.receipt_json FROM sync_namespace_directory_moves m
                  JOIN sync_namespace_acceptances a ON a.operation_id=m.operation_id AND a.vault_id=m.vault_id
                WHERE m.vault_id=? AND m.object_id=? AND m.stable_id=? AND a.object_id=m.object_id
                  AND a.source_stable_id=m.stable_id AND a.operation_type='move' AND a.state='confirmed'
                  AND a.current_target_path=m.target_path AND m.receipt_json IS NOT NULL
                ORDER BY a.sequence DESC;
                """)
            q.bindText(snapshot.vaultId, at: 1); q.bindText(entry.objectId, at: 2); q.bindText(entry.stableId, at: 3)
            var path = entry.entryPath, parent = entry.parentId, name = entry.name
            var parents = Set<String>()
            while true {
                let code = q.step()
                if code == SQLiteStatement.doneCode { break }
                guard code == SQLiteStatement.rowCode, let receiptJSON = q.columnOptionalText(at: 1) else {
                    throw SyncError.operationFailed("Cannot verify historical directory parent receipts")
                }
                let move = try JSONDecoder().decode(SyncDirectoryMoveAcceptance.self, from: Data(q.columnText(at: 0).utf8))
                let proof = try JSONDecoder().decode(DirectoryCreationPhysicalReceipt.self, from: Data(receiptJSON.utf8))
                let p = move.projection
                // Break at an unproven/discontinuous historical edge; never
                // assume that an older unrelated parent owned these bytes.
                guard p.vaultId == snapshot.vaultId, p.objectId == entry.objectId, p.stableId == entry.stableId,
                      p.contentDirectoryPath == content, p.targetPath == path, p.newParentId == parent, p.newName == name,
                      proof.directoryId == entry.objectId, proof.contentDirectoryPath == content,
                      proof.entryPath == path, proof.parentId == parent, proof.name == name else { break }
                parents.insert(p.oldParentId); path = p.sourcePath; parent = p.oldParentId; name = p.oldName
            }
            // A legacy create may precede the typed MOVE journal. Its exact
            // stable owner + immutable directory UUID and confirmed original
            // parent are durable evidence, unlike an arbitrary backup UUID.
            let creation = try SQLiteStatement(db: db.getHandle(), sql: """
                SELECT accepted_parent_id FROM sync_namespace_acceptances
                WHERE vault_id=? AND object_id=? AND source_stable_id=? AND operation_type='createDir'
                  AND state='confirmed' AND accepted_parent_id IS NOT NULL ORDER BY sequence;
                """)
            creation.bindText(snapshot.vaultId, at: 1); creation.bindText(entry.objectId, at: 2); creation.bindText(entry.stableId, at: 3)
            let creationCode = creation.step()
            if creationCode == SQLiteStatement.rowCode, let originalParent = creation.columnOptionalText(at: 0), !originalParent.isEmpty {
                // Do not infer an original parent if multiple create events
                // claim the same UUID; that would be ambiguous ownership.
                if creation.step() == SQLiteStatement.doneCode { parents.insert(originalParent) }
            } else if creationCode != SQLiteStatement.doneCode { throw SyncError.operationFailed("Cannot inspect exact original create authority") }
            if !parents.isEmpty { result[entry.objectId] = parents }
        }
        return (result, strictOwners)
    }

    /// Settled, fully captured directory tree only. Pending child generations,
    /// unknown ancestry and incomplete cached listings remain conservative.
    func acceptDirectoryDeletion(snapshot: AcceptedDirectoryDeleteSnapshot, recursive: Bool = true) async throws -> String {
        guard FileSlotTimelineFeature.isEnabled(forVaultId: vaultId, qualifiedEncryptedStorage: productionQualifiedEncryptedAdmission) else { throw SyncError.operationFailed("Directory snapshot admission is not enabled") }
        // Capture before acceptance or any write. Do not hold SQLite journal
        // lock across network await; the local namespace admission lease is held
        // by the caller, and all owner evidence is rechecked below.
        guard let currentVFS = activeVFS as? any DirectorySnapshotVaultAccess, currentVFS.isEncrypted,
              currentVFS.vaultId == vaultId, snapshot.vaultId == vaultId else { throw SyncError.operationFailed("Directory snapshot-aware vault unavailable") }
        try validateDirectorySnapshotShape(snapshot)
        if let existing: String = try withJournalCommit({
            guard let db = syncDatabase else { throw SyncError.operationFailed("Directory snapshot store unavailable") }
            let s = try SQLiteStatement(db: db.getHandle(), sql: "SELECT intent_json FROM sync_directory_delete_plans WHERE vault_id=? AND root_stable_id=?;")
            s.bindText(snapshot.vaultId, at: 1); s.bindText(snapshot.root.stableId, at: 2)
            let code = s.step(); if code == SQLiteStatement.doneCode { return nil }
            guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect prior directory snapshot") }
            let m = try JSONDecoder().decode(SyncDirectoryDeleteAcceptance.self, from: Data(s.columnText(at: 0).utf8))
            let requested = m.singleWriterTraversal == true ? identityOnlyDirectorySnapshot(snapshot) : snapshot
            guard m.snapshot == requested else { throw SyncError.operationFailed("Directory deletion already owns a different snapshot") }
            try currentVFS.validateHiddenDirectoryDeletion(snapshot: m.snapshot, acceptanceToken: m.acceptanceId)
            return m.acceptanceId
        }) { return existing }
        try currentVFS.validateSettledDirectoryDeleteSnapshot(snapshot)
        let (predecessors,deltas)=try withJournalCommit {
            (try captureDirectoryPredecessors(snapshot),try captureDirectoryMoveDeltas(snapshot,vfs:currentVFS))
        }
        try validateDirectoryExcludedOwners(snapshot,requireConfirmed:false)
        let extraPaths=directoryMoveExtraPaths(snapshot:snapshot,deltas:deltas).merging(directoryExcludedExtraPaths(snapshot:snapshot)){$0.union($1)}
        let deferred = Set(predecessors.map(\.objectId))
        // Explicitly journal a local tree before any network access for modern
        // WebDAV directories and mixed upload state. Existing unproven legacy
        // directories retain strict online proof before acceptance; pending
        // MOVE deltas / independent hidden owners retain their existing barriers.
        let webDAV = getStorageClient() is WebDAVStorageClient
        // No network is needed to accept a normal WebDAV directory deletion.
        // Pending independent moves retain their existing special admission
        // barriers; the ordinary single-writer tree follows current cloud layout.
        let deferAll = webDAV && extraPaths.isEmpty && deltas.isEmpty &&
            (snapshot.excludedOwners ?? []).isEmpty
        let freshTraversal = recursive && deferAll && predecessors.isEmpty && !snapshot.root.localOnly
            && currentVFS is any SingleWriterDirectoryTraversalVaultAccess
        let initialDeferred = deferAll ? Set(snapshot.entries.map(\.objectId)) : deferred
        let operationId = UUID().uuidString
        let proofs: [AcceptedDirectoryPhysicalDeleteProof]
        if deferAll {
            proofs = []
        } else if deferred == Set(snapshot.entries.map(\.objectId)),
           predecessors.contains(where:{$0.objectId==snapshot.root.objectId && $0.kind=="createDir"}) {
            // Entire tree is an exact accepted mkdir/upload chain, not a
            // settled remote tree. Freeze the local intent without waiting
            // on network; the worker must resolve every predecessor and any
            // excluded-owner receipts, then capture the full physical proof
            // before it can issue a single DELETE.
            proofs=[]
        } else if deferred.isEmpty && extraPaths.isEmpty {
            proofs = try await currentVFS.prepareSettledDirectoryDeletePhysicalProofs(snapshot: snapshot, operationId: operationId)
        } else {
            guard let typed = currentVFS as? any DirectoryTimelineVaultAccess else { throw SyncError.operationFailed("Pending directory proof provider unavailable") }
            proofs = try await typed.prepareDirectoryDeletePhysicalProofs(snapshot:snapshot,operationId:operationId,
                deferredObjectIDs:deferred,directoryCreationReceipts:[:],additionalKnownEntryPaths:extraPaths)
        }
        try validateDirectoryPhysicalProofs(proofs, snapshot: snapshot, deferredObjectIDs:initialDeferred)
        return try withJournalCommit {
            guard let db = syncDatabase, let vaultId, let vfs = activeVFS as? any DirectorySnapshotVaultAccess,
                  vfs.isEncrypted, vfs.vaultId == vaultId, snapshot.vaultId == vaultId else { throw SyncError.operationFailed("Directory snapshot-aware vault unavailable") }
            try validateDirectorySnapshotShape(snapshot)
            let old = try SQLiteStatement(db: db.getHandle(), sql: "SELECT intent_json FROM sync_directory_delete_plans WHERE vault_id=? AND root_stable_id=?;")
            old.bindText(vaultId, at: 1); old.bindText(snapshot.root.stableId, at: 2)
            let oldCode = old.step()
            if oldCode == SQLiteStatement.rowCode {
                let accepted = try JSONDecoder().decode(SyncDirectoryDeleteAcceptance.self, from: Data(old.columnText(at: 0).utf8))
                let requested = accepted.singleWriterTraversal == true ? identityOnlyDirectorySnapshot(snapshot) : snapshot
                guard accepted.snapshot == requested, old.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Directory deletion already owns a different snapshot") }
                try vfs.validateHiddenDirectoryDeletion(snapshot: accepted.snapshot, acceptanceToken: accepted.acceptanceId)
                return accepted.acceptanceId
            }
            guard oldCode == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot inspect prior directory snapshot") }
            try vfs.validateSettledDirectoryDeleteSnapshot(snapshot)
            guard try captureDirectoryPredecessors(snapshot)==predecessors,
                  try captureDirectoryMoveDeltas(snapshot,vfs:vfs)==deltas else { throw SyncError.operationFailed("Directory predecessor or MOVE delta changed during physical proof capture") }
            try validateDirectoryExcludedOwners(snapshot,requireConfirmed:false)
            try verifyDirectoryMetadataSnapshot(snapshot, allowMissing: false)
            for entry in snapshot.entries {
                guard try vfs.resolveItemIdentifier(entry.stableId) == entry.objectId,
                      let metadata = try metadataStore.getMetadataPersistent(fileId: entry.objectId),
                      directorySnapshotMetadataMatches(entry, metadata) else { throw SyncError.operationFailed("Directory acceptance owner/presentation changed") }
                if deferred.contains(entry.objectId) {
                    let exactMove=predecessors.contains(where:{$0.objectId==entry.objectId && $0.stableId==entry.stableId && $0.kind=="move"})
                    guard !entry.localOnly, ![.conflict,.error,.localOnly,.pendingDelete].contains(metadata.syncStatus),
                          metadata.syncStatus != .pendingMove || exactMove else {
                        throw SyncError.operationFailed("Pending directory member cannot be accepted against unresolved conflict or namespace state")
                    }
                } else if entry.localOnly {
                    guard metadata.syncStatus == .localOnly,
                          entry.acceptedETag == nil, metadata.etag == nil, metadata.remoteETag == nil,
                          deferAll || proofs.contains(where: { $0.objectId == entry.objectId && $0.stableId == entry.stableId && $0.actions.isEmpty }) else {
                        throw SyncError.operationFailed("Local-only directory member gained remote or pending state")
                    }
                } else {
                    // Explicit recursive deletion of a remote-backed local-only
                    // file is legal only when the captured strong base revision
                    // is still exact. Checks below also verify physical proof,
                    // queue/WAL absence, stable ID and canonical destination.
                    let remoteBackedLocalOnly = !entry.localOnly && metadata.syncStatus == .localOnly &&
                        (entry.isDirectory ? (deferAll || proofs.contains(where: { $0.objectId == entry.objectId && $0.stableId == entry.stableId })) :
                         (freshTraversal || ContentRevision.sameStrongETag(metadata.etag ?? metadata.remoteETag, entry.acceptedETag)))
                    guard metadata.syncStatus == .synced || metadata.syncStatus == .cloudOnly || remoteBackedLocalOnly else {
                        throw SyncError.operationFailed("Directory member became pending during physical proof capture")
                    }
                    if !entry.isDirectory && !freshTraversal {
                        guard let accepted = ContentRevision.canonicalStrongETag(entry.acceptedETag),
                              ContentRevision.sameStrongETag(metadata.etag ?? metadata.remoteETag, accepted),
                              metadata.remoteETag == nil || ContentRevision.sameStrongETag(metadata.remoteETag, accepted) else {
                            throw SyncError.operationFailed("Directory member accepted revision changed during proof capture")
                        }
                    }
                }
                if entry.isDirectory {
                    guard try vfs.encryptedDirectoryContentPath(directoryId: entry.objectId) == entry.contentDirectoryPath else { throw SyncError.operationFailed("Directory content address cannot be verified") }
                } else {
                    guard try vfs.recoveryUploadTarget(name: entry.name, parentId: entry.parentId) == entry.entryPath else { throw SyncError.operationFailed("Directory child canonical address cannot be verified") }
                    if !entry.localOnly && !deferred.contains(entry.objectId) && !freshTraversal { guard entry.acceptedETag != "*", ContentRevision.canonicalStrongETag(entry.acceptedETag) != nil else { throw SyncError.operationFailed("Directory child has no accepted strong revision") } }
                }
                if !deferred.contains(entry.objectId) {
                    guard try queue.itemsForFilesPersistent(fileIds: [entry.objectId], excludeId: "").isEmpty else { throw SyncError.operationFailed("Settled directory snapshot requires child mutations to finish") }
                    let pending = try SQLiteStatement(db: db.getHandle(), sql: "SELECT 1 FROM sync_operations_wal WHERE vault_id=? AND (object_id=? OR source_stable_id=?) AND phase NOT IN ('succeeded','cancelled') LIMIT 1;")
                    pending.bindText(vaultId, at: 1); pending.bindText(entry.objectId, at: 2); pending.bindText(entry.stableId, at: 3)
                    guard pending.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Directory child has unresolved durable mutation") }
                }
            }
            var m = SyncDirectoryDeleteAcceptance(acceptanceId: UUID().uuidString, operationId: operationId,
                generationId: UUID().uuidString, legacyItemId: UUID().uuidString,
                snapshot: freshTraversal ? identityOnlyDirectorySnapshot(snapshot) : snapshot, physicalProofs: proofs,
                deferredPredecessors: predecessors, moveDeltas:deltas, createdAt: Date())
            if freshTraversal { m.singleWriterTraversal = true }
            if deferAll {
                m.deferAllPhysicalProof = true
                var cancelled = [DirectoryUnsentMutationCancellation]()
                for predecessor in predecessors where ["createFile", "modifyContent", "createDir"].contains(predecessor.kind) {
                    guard let entry = snapshot.entries.first(where: { $0.objectId == predecessor.objectId && $0.stableId == predecessor.stableId }),
                          entry.isDirectory == (predecessor.kind == "createDir"),
                          let metadata = try metadataStore.getMetadataPersistent(fileId: entry.objectId) else { continue }
                    let base = ContentRevision.canonicalStrongETag(entry.acceptedETag)
                    if predecessor.kind != "modifyContent" {
                        guard base == nil, metadata.etag == nil, metadata.remoteETag == nil else { continue }
                    } else {
                        guard let base, ContentRevision.sameStrongETag(metadata.etag, base),
                              metadata.remoteETag == nil || ContentRevision.sameStrongETag(metadata.remoteETag, base) else { continue }
                    }
                    // Capture under final commit lease, after all exact owner
                    // checks. The worker must wait for any non-pristine predecessor.
                    let owner = UnsentUploadOwnerContext(vaultId: vaultId, objectId: entry.objectId, stableId: entry.stableId,
                        targetPath: entry.entryPath, baseETag: entry.acceptedETag, predecessorOperationId: predecessor.operationId)
                    if let upload = try captureUnsentSingleMutation(owner, kind: predecessor.kind) {
                        cancelled.append(DirectoryUnsentMutationCancellation(owner: owner, kind: predecessor.kind, upload: upload))
                    }
                }
                // A pristine mkdir may be cancelled only if every captured
                // descendant is likewise locally unowned or a cancelled
                // create. Otherwise keep the parent predecessor ordered and
                // prove the actual directory before deleting the remote tree.
                let byID = Dictionary(uniqueKeysWithValues: snapshot.entries.map { ($0.objectId, $0) })
                let cancellableCreations = Set(cancelled.filter { $0.kind != "modifyContent" }.map { $0.owner.objectId })
                cancelled.removeAll { c in
                    guard c.kind == "createDir" else { return false }
                    return snapshot.entries.contains { child in
                        guard child.objectId != c.owner.objectId, !child.localOnly, !cancellableCreations.contains(child.objectId) else { return false }
                        var parent=child.parentId, seen=Set<String>()
                        while seen.insert(parent).inserted {
                            if parent==c.owner.objectId { return true }
                            guard let next=byID[parent] else { return false }; parent=next.parentId
                        }
                        return false
                    }
                }
                m.cancelledChildUploads = cancelled
            }
            try queue.persistCommitEntry(SyncCommitEntry(id: m.journalId, kind: .directoryDeleteAcceptance, directoryDeleteAcceptance: m))
            try replayDirectoryDeleteAcceptance(m, vfs: vfs)
            return m.acceptanceId
        }
    }

    private func identityOnlyDirectorySnapshot(_ snapshot: AcceptedDirectoryDeleteSnapshot) -> AcceptedDirectoryDeleteSnapshot {
        func identity(_ e: AcceptedDirectoryDeleteEntry) -> AcceptedDirectoryDeleteEntry {
            .init(objectId:e.objectId,stableId:e.stableId,parentId:e.parentId,name:e.name,
                  isDirectory:e.isDirectory,entryPath:e.entryPath,contentDirectoryPath:e.contentDirectoryPath,
                  acceptedETag:nil,localOnly:e.localOnly,predecessorOperationId:e.predecessorOperationId)
        }
        return .init(vaultId:snapshot.vaultId,root:identity(snapshot.root),children:snapshot.children.map(identity),
                     snapshotComplete:snapshot.snapshotComplete,excludedOwners:snapshot.excludedOwners)
    }

    func validateDirectorySnapshotShape(_ snapshot: AcceptedDirectoryDeleteSnapshot) throws {
        let entries = snapshot.entries
        guard snapshot.snapshotComplete, snapshot.root.isDirectory, snapshot.root.objectId != "ROOT", !snapshot.vaultId.isEmpty,
              Set(entries.map(\.objectId)).count == entries.count, Set(entries.map(\.stableId)).count == entries.count,
              Set(entries.map(\.entryPath)).count == entries.count,
              entries.allSatisfy({ !$0.objectId.isEmpty && !$0.stableId.isEmpty && !$0.entryPath.isEmpty && !$0.name.isEmpty }) else {
            throw SyncError.operationFailed("Directory accepted snapshot incomplete or ambiguous")
        }
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.objectId, $0) })
        guard byID[snapshot.root.parentId] == nil else { throw SyncError.operationFailed("Accepted root parent is inside its own subtree") }
        let excluded = snapshot.excludedOwners ?? []
        let excludedIDs=Set(excluded.map(\.objectId)),excludedStable=Set(excluded.map(\.stableId))
        guard excludedIDs.count==excluded.count,excludedStable.count==excluded.count,
              excludedIDs.isDisjoint(with:Set(entries.map(\.objectId))),excludedStable.isDisjoint(with:Set(entries.map(\.stableId))) else {
            throw SyncError.operationFailed("Excluded deletion owner is ambiguous or visible")
        }
        let excludedByID=Dictionary(uniqueKeysWithValues:excluded.map{($0.objectId,$0)})
        for e in excluded {
            var parent=e.parentId,seen=Set([e.objectId])
            while byID[parent]==nil {
                guard seen.insert(parent).inserted,let peer=excludedByID[parent],peer.isDirectory else {throw SyncError.operationFailed("Excluded owner falls outside accepted tree")}
                parent=peer.parentId
            }
            guard byID[parent]?.isDirectory==true else {throw SyncError.operationFailed("Excluded owner parent invalid")}
        }
        var paths = Set(entries.map(\.entryPath))
        for entry in entries {
            if entry.isDirectory {
                guard let content = entry.contentDirectoryPath, !content.isEmpty, paths.insert(content).inserted else { throw SyncError.operationFailed("Directory content path not unique") }
            } else if entry.contentDirectoryPath != nil { throw SyncError.operationFailed("File has a directory content address") }
            if entry.objectId == snapshot.root.objectId { continue }
            var seen = Set([entry.objectId]); var parent = entry.parentId
            while parent != snapshot.root.objectId {
                guard seen.insert(parent).inserted, let p = byID[parent], p.isDirectory else { throw SyncError.operationFailed("Directory child outside accepted root or cycle") }
                parent = p.parentId
            }
        }
    }

    /// Independent persistent metadata cross-check: VFS capture cannot silently
    /// omit a known child. Final local receipt permits only already-retired rows.
    func verifyDirectoryMetadataSnapshot(_ snapshot: AcceptedDirectoryDeleteSnapshot, allowMissing: Bool) throws {
        // Accepted encrypted directory IDs use parent_id, not a cleartext or
        // absolute path prefix. Avoid the legacy fallback scan for large trees.
        let actual = Set(try metadataStore.directoryDescendantsPersistent(forDirectoryId: snapshot.root.objectId, includeLegacyPathFallback: false).map(\.fileId))
        let expected = Set(snapshot.children.map(\.objectId))
        let excluded=Set((snapshot.excludedOwners ?? []).map(\.objectId))
        guard actual.isSubset(of:expected.union(excluded)),allowMissing || expected.isSubset(of:actual) else { throw SyncError.operationFailed("Directory metadata subtree differs from accepted snapshot") }
        for e in snapshot.excludedOwners ?? [] {
            if let row=try metadataStore.getMetadataPersistent(fileId:e.objectId) {
                guard row.parentId==e.parentId,row.name==e.name,row.isDirectory==e.isDirectory,row.remotePath==e.entryPath,row.syncStatus == .pendingDelete else {
                    throw SyncError.operationFailed("Excluded owner metadata changed")
                }
            }
        }
        for entry in snapshot.entries {
            if let metadata = try metadataStore.getMetadataPersistent(fileId: entry.objectId) {
                guard directorySnapshotMetadataMatches(entry, metadata) else { throw SyncError.operationFailed("Directory snapshot metadata owner/presentation changed") }
            } else if !allowMissing { throw SyncError.operationFailed("Directory snapshot metadata missing") }
        }
    }

    private func directorySnapshotMetadataMatches(_ e: AcceptedDirectoryDeleteEntry, _ m: FileMetadata) -> Bool {
        e.objectId == m.fileId && e.name == m.name && e.parentId == m.parentId && e.isDirectory == m.isDirectory && e.entryPath == m.remotePath
    }

    func replayDirectoryDeleteAcceptance(_ m: SyncDirectoryDeleteAcceptance, vfs: any SyncVaultAccess) throws {
        guard let typed = vfs as? any DirectorySnapshotVaultAccess, let db = syncDatabase,
              vaultId == m.snapshot.vaultId, vfs.vaultId == vaultId else { throw SyncError.operationFailed("Directory snapshot-aware vault unavailable") }
        try validateDirectorySnapshotShape(m.snapshot)
        guard let proofs = m.physicalProofs else { throw SyncError.operationFailed("No immutable physical proof captured at directory acceptance") }
        let initialDeferred = m.deferAllPhysicalProof == true ? Set(m.snapshot.entries.map(\.objectId)) : Set((m.deferredPredecessors ?? []).map(\.objectId))
        try validateDirectoryPhysicalProofs(proofs, snapshot: m.snapshot, deferredObjectIDs:initialDeferred)
        try validateDirectoryExcludedOwners(m.snapshot,requireConfirmed:false)
        try verifyDirectoryMetadataSnapshot(m.snapshot, allowMissing: false)
        try SyncGenerationCommitter(syncDatabase: db, vaultId: m.snapshot.vaultId).prepareDirectoryDeleteAcceptance(m)
        for cancellation in m.cancelledChildUploads ?? [] {
            try removeCancelledLegacyUpload(cancellation.owner, upload: cancellation.upload, kind: cancellation.kind)
        }
        var pendingMetadata: [FileMetadata] = []
        pendingMetadata.reserveCapacity(m.snapshot.entries.count)
        for entry in m.snapshot.entries {
            guard var metadata = try metadataStore.getMetadataPersistent(fileId: entry.objectId), directorySnapshotMetadataMatches(entry, metadata) else { throw SyncError.operationFailed("Directory child metadata changed during acceptance") }
            metadata.syncStatus = .pendingDelete
            pendingMetadata.append(metadata)
        }
        // Keep the same journal-first exact identity checks, but commit the
        // status transition in one transaction rather than 10k fsyncs.
        try metadataStore.updateMetadataBatch(pendingMetadata)
        let root = m.snapshot.root
        let operation = SyncOperation.deleteItem(fileId: root.objectId, remotePath: root.entryPath, isDirectory: true, directoryId: root.objectId, vaultId: m.snapshot.vaultId)
        let item = SyncQueueItem(id: m.legacyItemId, operation: operation, createdAt: m.createdAt, expectedETag: root.acceptedETag,
                                 vaultId: m.snapshot.vaultId, sourceStableId: root.stableId)
        try queue.conn.withTransaction {
            if let found = try queue.itemsForFilesPersistent(fileIds: [root.objectId], excludeId: "").first(where: { $0.id == m.legacyItemId }) {
                guard found.sourceStableId == root.stableId, found.operation.remotePath == root.entryPath, found.startedAt == nil,
                      try queue.walOperationId(forLegacyItem: found.id) == m.operationId else { throw SyncError.operationFailed("Directory deletion mirror identity changed") }
            } else { try queue.insertAcceptedItem(item, explicitWALOperationId: m.operationId) }
        }
        try typed.hideAcceptedDirectoryDeletion(snapshot: m.snapshot, acceptanceToken: m.acceptanceId)
        try SyncGenerationCommitter(syncDatabase: db, vaultId: m.snapshot.vaultId).activateDirectoryDeleteAcceptance(m)
        try queue.conn.withTransaction { try queue.removeCommitEntry(id: m.journalId); try queue.removeRelocationGate(relocationId: m.acceptanceId) }
    }

    func acceptedDirectoryDeletion(item: SyncQueueItem) throws -> SyncDirectoryDeleteAcceptance? {
        guard let db = syncDatabase, let vaultId else { return nil }
        let s = try SQLiteStatement(db: db.getHandle(), sql: "SELECT intent_json FROM sync_directory_delete_plans WHERE vault_id=? AND (operation_id=? OR legacy_item_id=?);")
        s.bindText(vaultId, at: 1); s.bindText(item.id, at: 2); s.bindText(item.id, at: 3)
        let code = s.step(); if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect directory deletion plan") }
        let m = try JSONDecoder().decode(SyncDirectoryDeleteAcceptance.self, from: Data(s.columnText(at: 0).utf8))
        guard case .deleteItem(let id, let path, let directory, let directoryId, let opVault) = item.operation,
              directory, directoryId == id, id == m.snapshot.root.objectId, path == m.snapshot.root.entryPath,
              item.sourceStableId == m.snapshot.root.stableId, opVault == vaultId else { throw SyncError.operationFailed("Directory deletion plan identity mismatch") }
        try validateDirectorySnapshotShape(m.snapshot)
        return m
    }
}
