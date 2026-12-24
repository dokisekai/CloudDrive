import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

extension SyncService {
    private typealias PhysicalAction = AcceptedDirectoryPhysicalDeleteAction

    private func directoryEntryDepthOrder(_ snapshot: AcceptedDirectoryDeleteSnapshot) -> [AcceptedDirectoryDeleteEntry] {
        let byID = Dictionary(uniqueKeysWithValues: snapshot.entries.map { ($0.objectId, $0) })
        func depth(_ e: AcceptedDirectoryDeleteEntry) -> Int {
            var count = 0; var id = e.objectId
            while id != snapshot.root.objectId, let row = byID[id] { count += 1; id = row.parentId }
            return count
        }
        return snapshot.entries.sorted { a,b in let d1=depth(a), d2=depth(b); return d1 == d2 ? a.objectId < b.objectId : d1 > d2 }
    }

    private func directoryActionResource(_ path: String, storage: StorageClient) async throws -> StorageResource? {
        do { return try await storage.currentResource(path: path) }
        catch StorageError.notFound { return nil }
        catch StorageError.serverError(let code, _) where code == 404 { return nil }
    }

    private func directoryCollectionEmpty(_ path: String, storage: StorageClient) async throws -> Bool {
        do { return try await storage.listDirectoryPhysicalMetadata(path: path).isEmpty }
        catch StorageError.notFound { return true }
        catch StorageError.serverError(let code, _) where code == 404 { return true }
    }

    private func directoryActionAbsent(_ action: PhysicalAction, storage: StorageClient) async throws -> Bool {
        guard try await directoryActionResource(action.path, storage: storage) == nil else { return false }
        if action.kind == .emptyCollection {
            guard let stage = action.stagePath, try await directoryCollectionEmpty(action.path, storage: storage),
                  try await storage.isExternalCleanupStageClear(path: stage, knownUnusedByAcceptedDriver: action.externalStageUnused == true) else { return false }
        }
        return true
    }

    func validateDirectoryPhysicalProof(_ proof: AcceptedDirectoryPhysicalDeleteProof, entry: AcceptedDirectoryDeleteEntry) throws {
        guard proof.objectId == entry.objectId, proof.stableId == entry.stableId,
              Set(proof.actions.map(\.path)).count == proof.actions.count else { throw SyncError.operationFailed("Directory child physical proof identity invalid") }
        if entry.localOnly {
            guard proof.actions.isEmpty, entry.acceptedETag == nil, entry.predecessorOperationId == nil else {
                throw SyncError.operationFailed("Local-only proof must authorize zero physical mutations")
            }
            return
        }
        guard !proof.actions.isEmpty else { throw SyncError.operationFailed("Remote-owned directory child lacks physical actions") }
        var allowedMembers: Set<String> = []
        var requiredCollections: Set<String> = []
        if entry.isDirectory {
            guard let content = entry.contentDirectoryPath else { throw SyncError.operationFailed("Directory proof missing content path") }
            allowedMembers = [entry.entryPath + "/dir.c9r", entry.entryPath + "/name.c9s", content + "/dirid.c9r"]
            requiredCollections = [entry.entryPath, content]
        } else if let wrapper = Self.shortenedFileWrapper(entry.entryPath) {
            allowedMembers = [entry.entryPath, wrapper + "/name.c9s"]; requiredCollections = [wrapper]
        } else { allowedMembers = [entry.entryPath] }
        let collections = Set(proof.actions.filter { $0.kind == .emptyCollection }.map(\.path))
        guard collections == requiredCollections else { throw SyncError.operationFailed("Directory proof physical collection scope differs") }
        let stages = proof.actions.compactMap(\.stagePath)
        guard Set(stages).count == stages.count, Set(stages).isDisjoint(with: Set(proof.actions.map(\.path))) else { throw SyncError.operationFailed("Directory proof external cleanup scope conflicts") }
        for action in proof.actions {
            switch action.kind {
            case .member:
                guard allowedMembers.contains(action.path), action.stagePath == nil,
                      (entry.localOnly && action.etag == nil || (action.etag != "*" && ContentRevision.canonicalStrongETag(action.etag) != nil)) else { throw SyncError.operationFailed("Directory proof member outside accepted scope or revision missing") }
            case .emptyCollection:
                guard let stage = action.stagePath, !stage.isEmpty, stage.contains("/.clouddrive-transactions/"), action.etag == nil else { throw SyncError.operationFailed("Directory proof external stage invalid") }
            }
        }
        // Require the complete expected action list before the first DELETE.
        // A malformed proof omitting a pointer/name cannot partially unlink
        // another accepted member and discover the omission only afterwards.
        if entry.isDirectory, let content = entry.contentDirectoryPath {
            var expected = [content + "/dirid.c9r", content, entry.entryPath + "/dir.c9r"]
            if entry.entryPath.hasSuffix(".c9s") { expected.append(entry.entryPath + "/name.c9s") }
            expected.append(entry.entryPath)
            guard proof.actions.map(\.path) == expected else { throw SyncError.operationFailed("Directory pointer/member proof incomplete or out of order") }
        } else if let wrapper = Self.shortenedFileWrapper(entry.entryPath) {
            guard proof.actions.map(\.path) == [entry.entryPath, wrapper + "/name.c9s", wrapper],
                  ContentRevision.sameStrongETag(proof.actions[0].etag, entry.acceptedETag) else { throw SyncError.operationFailed("Shortened child physical proof incomplete or stale") }
        }
        if !entry.isDirectory, Self.shortenedFileWrapper(entry.entryPath) == nil {
            guard proof.actions.count == 1, proof.actions[0].path == entry.entryPath else { throw SyncError.operationFailed("Ordinary file deletion proof changed") }
            if !entry.localOnly { guard ContentRevision.sameStrongETag(entry.acceptedETag, proof.actions[0].etag) else { throw SyncError.operationFailed("File deletion proof revision changed") } }
        }
    }

    func validateDirectoryPhysicalProofs(_ proofs: [AcceptedDirectoryPhysicalDeleteProof], snapshot: AcceptedDirectoryDeleteSnapshot, deferredObjectIDs:Set<String>=[]) throws {
        let allIDs=Set(snapshot.entries.map(\.objectId)),proofIDs=Set(proofs.map(\.objectId))
        guard deferredObjectIDs.isSubset(of:allIDs),proofIDs==allIDs.subtracting(deferredObjectIDs),
              proofIDs.count==proofs.count else { throw SyncError.operationFailed("Accepted directory physical proof set incomplete") }
        let byID = Dictionary(uniqueKeysWithValues: proofs.map { ($0.objectId, $0) })
        var physicalPaths = Set<String>(), stages = Set<String>()
        for entry in snapshot.entries where !deferredObjectIDs.contains(entry.objectId) {
            guard let proof = byID[entry.objectId] else { throw SyncError.operationFailed("Accepted directory child physical proof absent") }
            try validateDirectoryPhysicalProof(proof, entry: entry)
            for action in proof.actions {
                guard physicalPaths.insert(action.path).inserted else { throw SyncError.operationFailed("Directory physical action reused") }
                if let stage = action.stagePath { guard stages.insert(stage).inserted else { throw SyncError.operationFailed("Directory external stage reused") } }
            }
        }
        guard stages.isDisjoint(with: physicalPaths) else { throw SyncError.operationFailed("Directory stage intersects accepted paths") }
    }

    private func loadDirectoryEntryProof(_ intent: SyncDirectoryDeleteAcceptance, entry: AcceptedDirectoryDeleteEntry) throws -> AcceptedDirectoryPhysicalDeleteProof? {
        guard let db = syncDatabase else { throw SyncError.operationFailed("Directory deletion store unavailable") }
        let s = try SQLiteStatement(db: db.getHandle(), sql: "SELECT entry_json,proof_json FROM sync_directory_delete_entries WHERE operation_id=? AND object_id=? AND stable_id=?;")
        s.bindText(intent.operationId, at: 1); s.bindText(entry.objectId, at: 2); s.bindText(entry.stableId, at: 3)
        guard s.step() == SQLiteStatement.rowCode,
              try JSONDecoder().decode(AcceptedDirectoryDeleteEntry.self, from: Data(s.columnText(at: 0).utf8)) == entry else { throw SyncError.operationFailed("Accepted directory child identity evidence missing") }
        guard let json = s.columnOptionalText(at: 1) else { return nil }
        return try JSONDecoder().decode(AcceptedDirectoryPhysicalDeleteProof.self, from: Data(json.utf8))
    }

    private func isDirectoryFinalProofReady(_ intent:SyncDirectoryDeleteAcceptance) throws -> Bool {
        guard let db=syncDatabase else{throw SyncError.operationFailed("Directory final proof store unavailable")}
        let s=try SQLiteStatement(db:db.getHandle(),sql:"SELECT final_proof_ready FROM sync_directory_delete_plans WHERE operation_id=? AND acceptance_id=? AND generation_id=? AND vault_id=?;")
        s.bindText(intent.operationId,at:1);s.bindText(intent.acceptanceId,at:2);s.bindText(intent.generationId,at:3);s.bindText(intent.snapshot.vaultId,at:4)
        guard s.step()==SQLiteStatement.rowCode else{throw SyncError.operationFailed("Directory final proof acceptance missing")}
        return s.columnBool(at:0)
    }

    private func persistDeferredDirectoryProofs(_ intent:SyncDirectoryDeleteAcceptance,
        originalEntries:[AcceptedDirectoryDeleteEntry],proofs:[AcceptedDirectoryPhysicalDeleteProof]) throws {
        guard let db=syncDatabase else { throw SyncError.operationFailed("Directory deferred proof store unavailable") }
        try withJournalCommit {
            try db.withTransaction {
                let h=try db.getHandle()
                for proof in proofs {
                    guard let entry=originalEntries.first(where:{$0.objectId==proof.objectId && $0.stableId==proof.stableId}),
                          intent.deferAllPhysicalProof == true || intent.deferredPredecessors?.contains(where:{$0.objectId==entry.objectId && $0.stableId==entry.stableId})==true else {
                        throw SyncError.operationFailed("Unaccepted deferred physical directory proof")
                    }
                    let s=try SQLiteStatement(db:h,sql:"UPDATE sync_directory_delete_entries SET proof_json=?,phase='executing' WHERE operation_id=? AND object_id=? AND stable_id=? AND proof_json IS NULL AND phase='planned';")
                    s.bindText(String(decoding:try JSONEncoder().encode(proof),as:UTF8.self),at:1);s.bindText(intent.operationId,at:2)
                    s.bindText(entry.objectId,at:3);s.bindText(entry.stableId,at:4)
                    guard s.step()==SQLiteStatement.doneCode,SQLiteConnection.changesCount(on:h)==1 else { throw SyncError.operationFailed("Deferred directory proof changed") }
                    for (index,action) in proof.actions.enumerated() {
                        let a=try SQLiteStatement(db:h,sql:"INSERT INTO sync_directory_delete_actions(operation_id,object_id,action_index,action_json,phase) VALUES (?,?,?,?,'planned');")
                        a.bindText(intent.operationId,at:1);a.bindText(entry.objectId,at:2);a.bindInt64(Int64(index),at:3)
                        a.bindText(String(decoding:try JSONEncoder().encode(action),as:UTF8.self),at:4)
                        guard a.step()==SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist exact deferred directory action") }
                    }
                }
                let ready=try SQLiteStatement(db:h,sql:"UPDATE sync_directory_delete_plans SET final_proof_ready=1 WHERE operation_id=? AND acceptance_id=? AND generation_id=? AND vault_id=? AND final_proof_ready=0;")
                ready.bindText(intent.operationId,at:1);ready.bindText(intent.acceptanceId,at:2);ready.bindText(intent.generationId,at:3);ready.bindText(intent.snapshot.vaultId,at:4)
                guard ready.step()==SQLiteStatement.doneCode,SQLiteConnection.changesCount(on:h)==1 else {throw SyncError.operationFailed("Cannot freeze complete directory final proof")}
            }
        }
    }

    private func directoryActionPhase(_ intent: SyncDirectoryDeleteAcceptance, entry: AcceptedDirectoryDeleteEntry,
                                      index: Int, action: PhysicalAction) throws -> String {
        guard let db = syncDatabase else { throw SyncError.operationFailed("Directory action store unavailable") }
        let s = try SQLiteStatement(db: db.getHandle(), sql: "SELECT action_json,phase FROM sync_directory_delete_actions WHERE operation_id=? AND object_id=? AND action_index=?;")
        s.bindText(intent.operationId, at: 1); s.bindText(entry.objectId, at: 2); s.bindInt64(Int64(index), at: 3)
        guard s.step() == SQLiteStatement.rowCode,
              try JSONDecoder().decode(PhysicalAction.self, from: Data(s.columnText(at: 0).utf8)) == action else { throw SyncError.operationFailed("Directory physical action evidence changed") }
        return s.columnText(at: 1)
    }

    private func advanceDirectoryAction(_ intent: SyncDirectoryDeleteAcceptance, entry: AcceptedDirectoryDeleteEntry,
                                        index: Int, from: String, to: String) throws {
        guard let db = syncDatabase else { throw SyncError.operationFailed("Directory action store unavailable") }
        try withJournalCommit {
            try db.withTransaction {
                let h = try db.getHandle()
                let s = try SQLiteStatement(db: h, sql: "UPDATE sync_directory_delete_actions SET phase=? WHERE operation_id=? AND object_id=? AND action_index=? AND phase=?;")
                s.bindText(to, at: 1); s.bindText(intent.operationId, at: 2); s.bindText(entry.objectId, at: 3); s.bindInt64(Int64(index), at: 4); s.bindText(from, at: 5)
                guard s.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: h) == 1 else { throw SyncError.operationFailed("Directory action phase changed") }
            }
        }
    }

    private func executeDirectoryPhysicalAction(_ intent: SyncDirectoryDeleteAcceptance, entry: AcceptedDirectoryDeleteEntry,
                                                index: Int, action: PhysicalAction, storage: StorageClient) async throws {
        let phase = try directoryActionPhase(intent, entry: entry, index: index, action: action)
        if try await directoryActionAbsent(action, storage: storage) {
            if phase != "confirmed" { try advanceDirectoryAction(intent, entry: entry, index: index, from: phase, to: "confirmed") }
            return
        }
        // A prior confirmed or uncertain network action never authorizes a
        // second mutation of a path that may now contain another object.
        guard phase == "planned" else { throw StorageError.indeterminateMutation("Previously attempted directory entry path remains or was recreated") }
        guard !entry.localOnly else { throw StorageError.indeterminateMutation("Local-only directory entry unexpectedly has remote contents") }
        switch action.kind {
        case .member:
            guard let expected = ContentRevision.canonicalStrongETag(action.etag), action.etag != "*",
                  let current = try await directoryActionResource(action.path, storage: storage), !current.isDirectory,
                  ContentRevision.sameStrongETag(current.etag, expected) else { throw StorageError.indeterminateMutation("Accepted directory member revision changed") }
            try advanceDirectoryAction(intent, entry: entry, index: index, from: "planned", to: "attempted")
            do { try await StorageContentVerification.deleteSingleWriterResource(storage: storage, path: action.path, expectedETag: expected, isDirectory: false) }
            catch StorageError.notFound { }
            catch StorageError.serverError(let code, _) where code == 404 { }
        case .emptyCollection:
            guard let stage = action.stagePath, try await storage.isExternalCleanupStageClear(path: stage, knownUnusedByAcceptedDriver: action.externalStageUnused == true),
                  try await directoryCollectionEmpty(action.path, storage: storage) else { throw StorageError.indeterminateMutation("Accepted directory collection gained unknown members or stage occupancy") }
            try advanceDirectoryAction(intent, entry: entry, index: index, from: "planned", to: "attempted")
            try await StorageContentVerification.deleteSingleWriterResource(storage: storage, path: action.path, expectedETag: nil, isDirectory: true)
        }
        guard try await directoryActionAbsent(action, storage: storage) else { throw StorageError.indeterminateMutation("Directory physical deletion remains unverified") }
        try advanceDirectoryAction(intent, entry: entry, index: index, from: "attempted", to: "confirmed")
    }

    private func confirmDirectoryEntryProgress(_ intent: SyncDirectoryDeleteAcceptance, entry: AcceptedDirectoryDeleteEntry) throws {
        guard let db = syncDatabase else { throw SyncError.operationFailed("Directory entry store unavailable") }
        try withJournalCommit {
            let s = try SQLiteStatement(db: db.getHandle(), sql: "UPDATE sync_directory_delete_entries SET phase='confirmed' WHERE operation_id=? AND object_id=? AND stable_id=? AND phase IN ('executing','confirmed') AND NOT EXISTS(SELECT 1 FROM sync_directory_delete_actions a WHERE a.operation_id=? AND a.object_id=? AND a.phase<>'confirmed');")
            s.bindText(intent.operationId, at: 1); s.bindText(entry.objectId, at: 2); s.bindText(entry.stableId, at: 3); s.bindText(intent.operationId, at: 4); s.bindText(entry.objectId, at: 5)
            guard s.step() == SQLiteStatement.doneCode, (try SQLiteConnection.changesCount(on: db.getHandle())) == 1 else { throw SyncError.operationFailed("Directory child actions not all confirmed") }
        }
    }

    func executeAcceptedDirectoryDeletionIfPresent(_ item: SyncQueueItem, namespaceAdmission: (any SyncNamespaceAdmission)? = nil) async throws -> QueueResult? {
        guard let intent = try acceptedDirectoryDeletion(item: item) else { return nil }
        guard let vfs = activeVFS as? any DirectorySnapshotVaultAccess, vfs.vaultId == intent.snapshot.vaultId,
              let storage = getStorageClient() else { throw SyncError.operationFailed("Accepted directory deletion awaits its original vault") }
        let owned = namespaceAdmission == nil ? try vfs.acquireQueuedNamespaceAdmission(operation: item.operation, sourceStableId: item.sourceStableId) : nil
        defer { owned?.release() }
        try vfs.validateHiddenDirectoryDeletion(snapshot: intent.snapshot, acceptanceToken: intent.acceptanceId)
        try validateDirectoryExcludedOwners(intent.snapshot,requireConfirmed:true)
        try verifyDirectoryMetadataSnapshot(intent.snapshot, allowMissing: false)
        if intent.singleWriterTraversal == true {
            guard let traversal = vfs as? any SingleWriterDirectoryTraversalVaultAccess else {
                throw SyncError.operationFailed("Single-writer directory traversal provider unavailable")
            }
            return try await executeSingleWriterDirectoryTraversal(intent, vfs: traversal, storage: storage)
        }
        guard let acceptedProofs = intent.physicalProofs else { throw StorageError.indeterminateMutation("Directory physical proof set missing from acceptance") }
        let deferred=Set((intent.deferredPredecessors ?? []).map(\.objectId))
        let initialDeferred=intent.deferAllPhysicalProof == true ? Set(intent.snapshot.entries.map(\.objectId)) : deferred
        try validateDirectoryPhysicalProofs(acceptedProofs,snapshot:intent.snapshot,deferredObjectIDs:initialDeferred)
        let (finalSnapshot,creationReceipts)=try resolveDirectoryFinalSnapshot(intent)
        let resolvedEntries=Dictionary(uniqueKeysWithValues:finalSnapshot.entries.map{($0.objectId,$0)})
        var saved=[AcceptedDirectoryPhysicalDeleteProof](),missing=[AcceptedDirectoryDeleteEntry]()
        for entry in intent.snapshot.entries {
            if let proof=try loadDirectoryEntryProof(intent,entry:entry) {
                guard initialDeferred.contains(entry.objectId) || acceptedProofs.contains(proof) else { throw StorageError.indeterminateMutation("Frozen directory member proof changed") }
                saved.append(proof)
            } else { guard initialDeferred.contains(entry.objectId) else { throw StorageError.indeterminateMutation("Frozen directory member proof missing") };missing.append(entry) }
        }
        let alreadyFinal = try isDirectoryFinalProofReady(intent)
        let needsFinalMoveProof = (!(intent.moveDeltas ?? []).isEmpty || !(intent.snapshot.excludedOwners ?? []).isEmpty) && !alreadyFinal
        if !missing.isEmpty || needsFinalMoveProof {
            guard let typed=vfs as? any DirectoryTimelineVaultAccess else { throw SyncError.operationFailed("Deferred directory proof provider unavailable") }
            // This phase runs before *any* physical delete. It adds only exact
            // predecessor revisions and rejects changes to all frozen proofs.
            for entry in intent.snapshot.entries where !missing.contains(entry) {
                guard let proof=saved.first(where:{$0.objectId==entry.objectId}) else { throw SyncError.operationFailed("Directory proof missing") }
                for (index,action) in proof.actions.enumerated() {
                    guard try directoryActionPhase(intent,entry:entry,index:index,action:action)=="planned" else {
                        throw StorageError.indeterminateMutation("Cannot capture deferred proof after physical deletion began")
                    }
                }
            }
            let fresh=try await typed.prepareDirectoryDeletePhysicalProofs(snapshot:finalSnapshot,operationId:intent.operationId,
                deferredObjectIDs:[],directoryCreationReceipts:creationReceipts,additionalKnownEntryPaths:[:])
            try validateDirectoryPhysicalProofs(fresh,snapshot:finalSnapshot)
            guard saved.allSatisfy({ fresh.contains($0) }) else { throw StorageError.indeterminateMutation("Frozen settled directory physical proof changed during pending child completion") }
            let missingIDs=Set(missing.map(\.objectId))
            try persistDeferredDirectoryProofs(intent,originalEntries:intent.snapshot.entries,proofs:fresh.filter{missingIDs.contains($0.objectId)})
            saved=fresh
        }
        if intent.deferAllPhysicalProof == true || !(intent.moveDeltas ?? []).isEmpty || !(intent.snapshot.excludedOwners ?? []).isEmpty {
            guard try isDirectoryFinalProofReady(intent) else {throw SyncError.operationFailed("Directory MOVE final physical proof not frozen")}
        }
        try validateDirectoryPhysicalProofs(saved,snapshot:finalSnapshot)
        for entry in intent.snapshot.entries {
            guard let proof=try loadDirectoryEntryProof(intent,entry:entry),saved.contains(proof) else {
                throw StorageError.indeterminateMutation("Directory physical proof mismatch before execution")
            }
            for (index,action) in proof.actions.enumerated() { _=try directoryActionPhase(intent,entry:entry,index:index,action:action) }
        }
        let entries = directoryEntryDepthOrder(intent.snapshot)
        var completed: [(AcceptedDirectoryDeleteEntry, AcceptedDirectoryPhysicalDeleteProof)] = []
        for entry in entries {
            // No later ancestor action may sweep a recreated child of the old tree.
            if entry.isDirectory {
                let parents = Dictionary(uniqueKeysWithValues: intent.snapshot.entries.map { ($0.objectId, $0.parentId) })
                for (child, previous) in completed {
                    var parent = child.parentId
                    while parent != entry.objectId && parent != intent.snapshot.root.objectId, let next = parents[parent] { parent = next }
                    guard parent == entry.objectId else { continue }
                    for action in previous.actions {
                        guard try await directoryActionAbsent(action, storage: storage) else { throw StorageError.indeterminateMutation("Accepted child path was recreated before ancestor cleanup") }
                    }
                }
            }
            guard let proof = try loadDirectoryEntryProof(intent, entry: entry),
                  saved.contains(proof),let resolved=resolvedEntries[entry.objectId] else {
                throw StorageError.indeterminateMutation("Directory physical proof was not captured at acceptance or exact predecessor receipt")
            }
            try validateDirectoryPhysicalProof(proof, entry: resolved)
            let existingStages = Set(completed.flatMap { $0.1.actions.compactMap(\.stagePath) })
            guard existingStages.isDisjoint(with: Set(proof.actions.compactMap(\.stagePath))) else { throw SyncError.operationFailed("Directory child external cleanup stage reused") }
            for (index, action) in proof.actions.enumerated() {
                for earlier in proof.actions.prefix(index) {
                    guard try await directoryActionAbsent(earlier, storage: storage) else { throw StorageError.indeterminateMutation("An earlier directory action target was recreated") }
                }
                // Preserve recovery pointer/backup/name if an unknown sibling
                // appeared inside the accepted private wrapper or content dir.
                // The final driver nonrecursive rmdir remains a second gate.
                if action.kind == .member {
                    let parent = (action.path as NSString).deletingLastPathComponent
                    if proof.actions.contains(where: { $0.kind == .emptyCollection && $0.path == parent }),
                       try await directoryActionResource(action.path, storage: storage) != nil {
                        let allowed = Set(proof.actions.dropFirst(index).filter {
                            $0.kind == .member && ($0.path as NSString).deletingLastPathComponent == parent
                        }.map(\.path))
                        let children = try await storage.listDirectoryPhysicalMetadata(path: parent)
                        guard children.allSatisfy({ !$0.isDirectory && allowed.contains($0.path) }),
                              Set(children.map(\.path)).count == children.count else {
                            throw StorageError.indeterminateMutation("Unknown directory member prevents removal of accepted recovery metadata")
                        }
                    }
                }
                try await executeDirectoryPhysicalAction(intent, entry: entry, index: index, action: action, storage: storage)
            }
            try confirmDirectoryEntryProgress(intent, entry: entry)
            completed.append((entry, proof))
        }
        try vfs.validateHiddenDirectoryDeletion(snapshot: intent.snapshot, acceptanceToken: intent.acceptanceId)
        try validateDirectoryExcludedOwners(intent.snapshot,requireConfirmed:true)
        try verifyDirectoryMetadataSnapshot(intent.snapshot, allowMissing: false)
        for (_, proof) in completed { for action in proof.actions { guard try await directoryActionAbsent(action, storage: storage) else { throw StorageError.indeterminateMutation("Accepted directory changed before final receipt") } } }
        var result = QueueResult(); result.deleted = true; result.remotePath = intent.snapshot.root.entryPath
        return result
    }

    func finalizeAcceptedDirectoryDeletion(_ intent: SyncDirectoryDeleteAcceptance) throws {
        guard let db = syncDatabase, let vfs = activeVFS as? any DirectorySnapshotVaultAccess,
              vfs.vaultId == intent.snapshot.vaultId else { throw SyncError.operationFailed("Directory completion awaits its original vault") }
        try validateDirectoryExcludedOwners(intent.snapshot,requireConfirmed:true)
        try verifyDirectoryMetadataSnapshot(intent.snapshot, allowMissing: true)
        // Durable remote proof already exists. Cleanup retires only the exact
        // captured IDs, never a mutable directory prefix or replacement owner.
        for entry in intent.snapshot.entries {
            let s = try SQLiteStatement(db: db.getHandle(), sql: "SELECT phase,entry_json FROM sync_directory_delete_entries WHERE operation_id=? AND object_id=? AND stable_id=?;")
            s.bindText(intent.operationId, at: 1); s.bindText(entry.objectId, at: 2); s.bindText(entry.stableId, at: 3)
            guard s.step() == SQLiteStatement.rowCode, s.columnText(at: 0) == "confirmed",
                  try JSONDecoder().decode(AcceptedDirectoryDeleteEntry.self, from: Data(s.columnText(at: 1).utf8)) == entry else { throw SyncError.operationFailed("Directory completion child proof unavailable") }
            if let m = try metadataStore.getMetadataPersistent(fileId: entry.objectId) {
                guard m.name == entry.name, m.parentId == entry.parentId, m.remotePath == entry.entryPath, m.isDirectory == entry.isDirectory else { throw SyncError.operationFailed("Directory completion child metadata was independently reused") }
            }
        }
        try vfs.retireAcceptedDirectoryDeletion(snapshot: intent.snapshot, acceptanceToken: intent.acceptanceId)
        for entry in directoryEntryDepthOrder(intent.snapshot) {
            try confirmExactRemoteDeletion(objectId: entry.objectId)
            try metadataStore.removeMetadataPersistent(fileId: entry.objectId)
        }
        if intent.singleWriterTraversal == true {
            // Durable completed receipt and local identity retirement are now
            // authoritative; do not retain a full history of traversal frames.
            let remove=try SQLiteStatement(db:db.getHandle(),sql:"DELETE FROM sync_single_writer_delete_nodes WHERE operation_id=?;")
            remove.bindText(intent.operationId,at:1)
            guard remove.step()==SQLiteStatement.doneCode else {throw SyncError.operationFailed("Cannot retire completed traversal progress")}
        }
    }
}
