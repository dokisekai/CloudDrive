import Foundation
import CloudDriveContracts
import CloudDrivePersistence

extension SyncService {
    /// The local acceptance ledger protects Finder identities and queued writes.
    /// The remote work ledger discovers only one directory level at a time,
    /// independent of the historical list/version of local files.
    func executeSingleWriterDirectoryTraversal(_ intent: SyncDirectoryDeleteAcceptance,
        vfs: any SingleWriterDirectoryTraversalVaultAccess, storage: StorageClient) async throws -> QueueResult {
        guard intent.singleWriterTraversal == true, intent.snapshot.vaultId == vfs.vaultId,
              (intent.deferredPredecessors ?? []).isEmpty, (intent.moveDeltas ?? []).isEmpty,
              (intent.snapshot.excludedOwners ?? []).isEmpty, let db = syncDatabase else {
            throw SyncError.operationFailed("Single-writer directory traversal lacks exact root authority")
        }
        let root = intent.snapshot.root
        let node = SingleWriterDeleteNode(name: root.name,parentId:root.parentId,entryPath:root.entryPath,directoryId:root.objectId)
        let compatibility = try confirmedLegacyDirectoryBackupEvidence(snapshot:intent.snapshot)
        let localDirs = Dictionary(uniqueKeysWithValues:intent.snapshot.entries.filter(\.isDirectory).map{($0.objectId,$0)})
        let encoder=JSONEncoder(), decoder=JSONDecoder()
        func serialize<T:Encodable>(_ value:T)throws->String { String(decoding:try encoder.encode(value),as:UTF8.self) }
        func insert(_ node:SingleWriterDeleteNode,parent:String?,depth:Int,ignoreExisting:Bool=false)throws {
            let prefix=ignoreExisting ? "INSERT OR IGNORE" : "INSERT"
            let s=try SQLiteStatement(db:db.getHandle(),sql:"\(prefix) INTO sync_single_writer_delete_nodes(operation_id,entry_path,directory_id,parent_path,depth,node_json) VALUES (?,?,?,?,?,?);")
            s.bindText(intent.operationId,at:1);s.bindText(node.entryPath,at:2);s.bindOptionalText(node.directoryId,at:3)
            s.bindOptionalText(parent,at:4);s.bindInt64(Int64(depth),at:5);s.bindText(try serialize(node),at:6)
            guard s.step()==SQLiteStatement.doneCode else{throw SyncError.operationFailed("Reused directory UUID or path in traversal")}
        }
        try withJournalCommit {
            try insert(node,parent:nil,depth:0,ignoreExisting:true)
            let check=try SQLiteStatement(db:db.getHandle(),sql:"SELECT node_json,parent_path,depth FROM sync_single_writer_delete_nodes WHERE operation_id=? AND entry_path=?;")
            check.bindText(intent.operationId,at:1);check.bindText(node.entryPath,at:2)
            guard check.step()==SQLiteStatement.rowCode,check.columnOptionalText(at:1)==nil,check.columnInt64(at:2)==0,
                  try decoder.decode(SingleWriterDeleteNode.self,from:Data(check.columnText(at:0).utf8))==node else {
                throw SyncError.operationFailed("Traversal root progress differs")
            }
        }
        while true {
            try Task.checkCancellation()
            let s=try SQLiteStatement(db:db.getHandle(),sql:"SELECT node_json,frame_json,next_action,action_attempted,depth FROM sync_single_writer_delete_nodes WHERE operation_id=? AND done=0 ORDER BY depth DESC,entry_path LIMIT 1;")
            s.bindText(intent.operationId,at:1)
            let code=s.step()
            if code==SQLiteStatement.doneCode {break}
            guard code==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Cannot read traversal progress")}
            let work=try decoder.decode(SingleWriterDeleteNode.self,from:Data(s.columnText(at:0).utf8))
            let frameJSON=s.columnOptionalText(at:1),index=Int(s.columnInt64(at:2)),attempted=s.columnBool(at:3),depth=Int(s.columnInt64(at:4))
            // Release the read statement before awaiting or mutating the journal.
            _ = s.step()
            if frameJSON==nil {
                var parents=Set<String>(), requireBackup=false
                if let dir=work.directoryId,let local=localDirs[dir] {
                    requireBackup=compatibility.strictOwners.contains(dir)
                    if !requireBackup {parents=compatibility.parents[dir] ?? [];parents.insert(local.parentId)}
                }
                let frame=try await vfs.prepareSingleWriterDeleteFrame(node:work,allowedLegacyParents:parents,requireBackup:requireBackup)
                guard frame.node==work,Set(frame.children.map(\.entryPath)).count==frame.children.count,
                      frame.children.allSatisfy({ $0.parentId==work.directoryId && $0.entryPath != work.entryPath }),
                      Set(frame.actions.map(\.path)).count==frame.actions.count else {
                    throw SyncError.operationFailed("Current traversal frame identity invalid")
                }
                try withJournalCommit {
                    try db.withTransaction {
                        // The entire direct-child list and this frame's own
                        // cleanup are journaled BEFORE any child can delete.
                        for child in frame.children {try insert(child,parent:work.entryPath,depth:depth+1)}
                        let u=try SQLiteStatement(db:db.getHandle(),sql:"UPDATE sync_single_writer_delete_nodes SET frame_json=? WHERE operation_id=? AND entry_path=? AND frame_json IS NULL AND done=0;")
                        u.bindText(try serialize(frame),at:1);u.bindText(intent.operationId,at:2);u.bindText(work.entryPath,at:3)
                        guard u.step()==SQLiteStatement.doneCode,SQLiteConnection.changesCount(on:try db.getHandle())==1 else {throw SyncError.operationFailed("Traversal frame journal changed")}
                    }
                }
                continue
            }
            guard let frameJSON, let frame=try? decoder.decode(SingleWriterDeleteFrame.self,from:Data(frameJSON.utf8)),
                  frame.node==work,index>=0,index<=frame.actions.count else {throw SyncError.operationFailed("Traversal frame corrupt")}
            let remaining=try SQLiteStatement(db:db.getHandle(),sql:"SELECT 1 FROM sync_single_writer_delete_nodes WHERE operation_id=? AND parent_path=? AND done=0 LIMIT 1;")
            remaining.bindText(intent.operationId,at:1);remaining.bindText(work.entryPath,at:2)
            guard remaining.step()==SQLiteStatement.doneCode else {throw SyncError.operationFailed("Traversal parent reached before child completion")}
            if index==frame.actions.count {
                try withJournalCommit {
                    let u=try SQLiteStatement(db:db.getHandle(),sql:"UPDATE sync_single_writer_delete_nodes SET done=1 WHERE operation_id=? AND entry_path=? AND next_action=? AND action_attempted=0 AND done=0;")
                    u.bindText(intent.operationId,at:1);u.bindText(work.entryPath,at:2);u.bindInt64(Int64(index),at:3)
                    guard u.step()==SQLiteStatement.doneCode,SQLiteConnection.changesCount(on:try db.getHandle())==1 else {throw SyncError.operationFailed("Cannot complete traversal node")}
                }
                continue
            }
            let action=frame.actions[index]
            // Recovery metadata must remain if unexpected children exist. A
            // non-recursive empty collection delete is the final safety gate.
            if !action.isDirectory {
                let parent=(action.path as NSString).deletingLastPathComponent
                if frame.actions.contains(where:{$0.isDirectory && $0.path==parent}) {
                    let owned=Set(frame.actions.dropFirst(index).filter{!$0.isDirectory && ($0.path as NSString).deletingLastPathComponent==parent}.map(\.path))
                    do {
                        let listed=try await storage.listDirectoryPhysicalMetadata(path:parent)
                        guard listed.allSatisfy({!$0.isDirectory && owned.contains($0.path)}),
                              Set(listed.map(\.path)).count==listed.count else {
                            throw StorageError.indeterminateMutation("Unexpected current child prevents removal of recovery metadata")
                        }
                    } catch StorageError.notFound { }
                    catch StorageError.serverError(let code,_) where code==404 { }
                }
            }
            if !attempted {
                try withJournalCommit {
                    let u=try SQLiteStatement(db:db.getHandle(),sql:"UPDATE sync_single_writer_delete_nodes SET action_attempted=1 WHERE operation_id=? AND entry_path=? AND next_action=? AND action_attempted=0 AND done=0;")
                    u.bindText(intent.operationId,at:1);u.bindText(work.entryPath,at:2);u.bindInt64(Int64(index),at:3)
                    guard u.step()==SQLiteStatement.doneCode,SQLiteConnection.changesCount(on:try db.getHandle())==1 else {throw SyncError.operationFailed("Cannot journal traversal action")}
                }
            }
            // Fresh deletion uses only identity/type. An interrupted action may
            // use the freshly observed tag if present; no backend conditions
            // or historical per-file version requirement.
            try await StorageContentVerification.deleteSingleWriterResource(storage:storage,
                path:action.path,expectedETag:attempted ? action.observedRevision : nil,isDirectory:action.isDirectory)
            try withJournalCommit {
                let u=try SQLiteStatement(db:db.getHandle(),sql:"UPDATE sync_single_writer_delete_nodes SET next_action=next_action+1,action_attempted=0 WHERE operation_id=? AND entry_path=? AND next_action=? AND action_attempted=1 AND done=0;")
                u.bindText(intent.operationId,at:1);u.bindText(work.entryPath,at:2);u.bindInt64(Int64(index),at:3)
                guard u.step()==SQLiteStatement.doneCode,SQLiteConnection.changesCount(on:try db.getHandle())==1 else {throw SyncError.operationFailed("Cannot confirm traversal action")}
            }
        }
        try vfs.validateHiddenDirectoryDeletion(snapshot:intent.snapshot,acceptanceToken:intent.acceptanceId)
        try verifyDirectoryMetadataSnapshot(intent.snapshot,allowMissing:false)
        try withJournalCommit {
            let check=try SQLiteStatement(db:db.getHandle(),sql:"SELECT 1 FROM sync_single_writer_delete_nodes WHERE operation_id=? AND entry_path=? AND done=1;")
            check.bindText(intent.operationId,at:1);check.bindText(root.entryPath,at:2)
            guard check.step()==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Traversal root did not complete")}
            // All actual cloud members have been drained; only locally known
            // identities need retirement. Uncached cloud-only members had no
            // local stable identity to write into the metadata store.
            let confirm=try SQLiteStatement(db:db.getHandle(),sql:"UPDATE sync_directory_delete_entries SET phase='confirmed' WHERE operation_id=?;")
            confirm.bindText(intent.operationId,at:1)
            guard confirm.step()==SQLiteStatement.doneCode,
                  SQLiteConnection.changesCount(on:try db.getHandle())==intent.snapshot.entries.count else {
                throw SyncError.operationFailed("Cannot finalize exact local directory identities")
            }
        }
        var result=QueueResult(); result.deleted=true; result.remotePath=root.entryPath
        return result
    }
}
