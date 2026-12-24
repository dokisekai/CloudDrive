import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

extension SyncService {
    /// Return a latest accepted exact pending generation (not just an operation
    /// matching the path). Initial pending mode supports file create/modify and
    /// typed directory creates; pending moves need separate physical path deltas.
    func directoryDeletionPredecessor(objectId:String,stableId:String,entryPath:String,isDirectory:Bool) throws -> String? {
        guard let db=syncDatabase,let vid=vaultId else { throw SyncError.operationFailed("Directory predecessor authority unavailable") }
        let pending=try queue.itemsForFilesPersistent(fileIds:[objectId],excludeId:"")
        if pending.isEmpty { return nil }
        if isDirectory {
            return try directoryMoveSourcePredecessor(objectId:objectId,stableId:stableId,path:entryPath)?.operationId
        }
        let bad=try SQLiteStatement(db:db.getHandle(),sql:"SELECT 1 FROM sync_operations_wal WHERE vault_id=? AND object_id=? AND source_stable_id=? AND phase NOT IN ('succeeded','cancelled') AND operation_type NOT IN ('createFile','modifyContent','move') LIMIT 1;")
        bad.bindText(vid,at:1);bad.bindText(objectId,at:2);bad.bindText(stableId,at:3)
        guard bad.step()==SQLiteStatement.doneCode else { throw SyncError.operationFailed("Pending directory child move/delete requires an explicit path-delta plan") }
        return try fileOwnerPredecessor(objectId:objectId,stableId:stableId,canonicalPath:entryPath)
    }

    func captureDirectoryPredecessors(_ snapshot:AcceptedDirectoryDeleteSnapshot) throws -> [DirectoryDeletePredecessor] {
        guard let db=syncDatabase,let vid=vaultId else { throw SyncError.operationFailed("Directory predecessor store unavailable") }
        var records:[DirectoryDeletePredecessor]=[]
        for e in snapshot.entries {
            guard let operation=e.predecessorOperationId else { continue }
            guard !e.localOnly else { throw SyncError.operationFailed("Local-only child cannot have a pending remote predecessor") }
            let s=try SQLiteStatement(db:db.getHandle(),sql:"""
                SELECT a.sequence,a.operation_type,a.state,w.generation FROM sync_namespace_acceptances a
                JOIN sync_operations_wal w ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id
                WHERE a.operation_id=? AND a.vault_id=? AND a.object_id=? AND a.source_stable_id=?
                  AND a.current_target_path=? AND a.state IN ('committed','sending','confirmed')
                  AND w.object_id=a.object_id AND w.source_stable_id=a.source_stable_id AND w.target_path=a.current_target_path;
                """)
            s.bindText(operation,at:1);s.bindText(vid,at:2);s.bindText(e.objectId,at:3);s.bindText(e.stableId,at:4);s.bindText(e.entryPath,at:5)
            guard s.step()==SQLiteStatement.rowCode else { throw SyncError.operationFailed("Directory child predecessor lacks exact accepted generation") }
            let kind=s.columnText(at:1),state=s.columnText(at:2)
            guard e.isDirectory ? ["createDir","move"].contains(kind) : ["createFile","modifyContent","move"].contains(kind) else {
                throw SyncError.operationFailed("Directory child predecessor kind unsupported")
            }
            let outstanding = try queue.itemsForFilesPersistent(fileIds:[e.objectId],excludeId:"")
            if state != "confirmed" || !outstanding.isEmpty {
                guard try directoryDeletionPredecessor(objectId:e.objectId,stableId:e.stableId,entryPath:e.entryPath,isDirectory:e.isDirectory)==operation else {
                    throw SyncError.operationFailed("Directory child predecessor changed during admission")
                }
            }
            records.append(DirectoryDeletePredecessor(operationId:operation,generationId:s.columnText(at:3),sequence:s.columnInt64(at:0),objectId:e.objectId,stableId:e.stableId,targetPath:e.entryPath,kind:kind))
        }
        guard Set(records.map(\.operationId)).count==records.count else { throw SyncError.operationFailed("Directory predecessor ownership ambiguous") }
        return records
    }

    /// An exact retained root plan can authorize only its earlier member
    /// predecessor, never a later same-name child, other ancestor, or move-out.
    func directoryPredecessorPermit(item:SyncQueueItem) throws -> DirectoryDeletionPredecessorPermit? {
        guard let db=syncDatabase,let vid=vaultId,let stable=item.sourceStableId,!stable.isEmpty else { return nil }
        switch item.operation { case .encryptedUpload,.encryptedCreateDirectory:break;default:return nil }
        let op=try queue.walOperationId(forLegacyItem:item.id) ?? item.id
        let s=try SQLiteStatement(db:db.getHandle(),sql:"""
            SELECT p.intent_json,a.sequence,a.operation_type,a.current_target_path,w.generation
            FROM sync_directory_delete_plans p JOIN sync_directory_delete_entries e ON e.operation_id=p.operation_id
            JOIN sync_namespace_acceptances root ON root.operation_id=p.operation_id
            JOIN sync_namespace_acceptances a ON a.operation_id=? AND a.vault_id=p.vault_id
            JOIN sync_operations_wal w ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id AND w.source_stable_id=a.source_stable_id
            WHERE p.vault_id=? AND e.object_id=? AND e.stable_id=? AND a.object_id=e.object_id AND a.source_stable_id=e.stable_id
              AND root.state NOT IN ('confirmed','cancelled') AND a.operation_type IN ('createFile','modifyContent','createDir')
              AND a.sequence<root.sequence AND w.object_id=a.object_id AND w.target_path=a.current_target_path;
            """)
        s.bindText(op,at:1);s.bindText(vid,at:2);s.bindText(item.operation.fileId,at:3);s.bindText(stable,at:4)
        let code=s.step();if code==SQLiteStatement.doneCode{return try excludedFilePredecessorPermit(item:item,operationId:op,stable:stable)}
        guard code==SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect directory predecessor permit") }
        let plan=try JSONDecoder().decode(SyncDirectoryDeleteAcceptance.self,from:Data(s.columnText(at:0).utf8)),
            sequence=s.columnInt64(at:1),target=s.columnText(at:3),generation=s.columnText(at:4)
        guard let deferred=plan.deferredPredecessors?.first(where:{$0.objectId==item.operation.fileId && $0.stableId==stable}),
              sequence<=deferred.sequence,
              let member=plan.snapshot.entries.first(where:{$0.objectId==deferred.objectId && $0.stableId==stable}),
              member.entryPath==deferred.targetPath else {return nil}
        let priorMove:DirectoryMovePathDelta?
        if target==deferred.targetPath {priorMove=nil}
        else {
            guard let delta=plan.moveDeltas?.first(where:{$0.objectId==deferred.objectId && $0.stableId==stable && $0.sourcePath==target && $0.sequence>sequence}) else {return nil}
            priorMove=delta
        }
        let edge=try SQLiteStatement(db:db.getHandle(),sql:"""
            WITH RECURSIVE ancestors(sequence) AS (
                SELECT predecessor_sequence FROM sync_namespace_acceptance_dependencies d JOIN sync_namespace_acceptances a ON a.sequence=d.sequence WHERE a.operation_id=?
                UNION SELECT d.predecessor_sequence FROM sync_namespace_acceptance_dependencies d JOIN ancestors x ON x.sequence=d.sequence
            ) SELECT 1 FROM ancestors WHERE sequence=? LIMIT 1;
            """)
        edge.bindText(plan.operationId,at:1);edge.bindInt64(sequence,at:2)
        guard edge.step()==SQLiteStatement.rowCode,
              s.step()==SQLiteStatement.doneCode else { throw SyncError.operationFailed("Directory predecessor graph not exact") }
        return DirectoryDeletionPredecessorPermit(snapshot:plan.snapshot,acceptanceToken:plan.acceptanceId,
            directoryDeleteOperationId:plan.operationId,operationId:op,generationId:generation,objectId:deferred.objectId,
            stableId:stable,targetPath:target,priorMoveOperationId:priorMove?.operationId,acceptedMemberPath:member.entryPath,enclosingDeletes:try enclosingDirectoryDeletePermits(plan))
    }

    /// A separately hidden file is not a member of the later directory DELETE.
    /// Its earlier upload may finish only through the exact earlier file DELETE
    /// and then the enclosing directory's persisted dependency on that DELETE.
    private func excludedFilePredecessorPermit(item:SyncQueueItem,operationId:String,stable:String) throws -> DirectoryDeletionPredecessorPermit? {
        guard let db=syncDatabase,let vid=vaultId,
              case .encryptedUpload(let id,let name,let parent,_,let vault)=item.operation, vault==vid else {return nil}
        let s=try SQLiteStatement(db:db.getHandle(),sql:"""
            SELECT p.intent_json,a.sequence,a.current_target_path,w.generation
            FROM sync_directory_delete_plans p JOIN sync_directory_delete_entries e ON e.operation_id=p.operation_id
            JOIN sync_namespace_acceptances root ON root.operation_id=p.operation_id
            JOIN sync_namespace_acceptances a ON a.operation_id=? AND a.vault_id=p.vault_id
            JOIN sync_operations_wal w ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id
            WHERE p.vault_id=? AND e.object_id=? AND a.object_id=? AND a.source_stable_id=?
              AND root.state NOT IN ('confirmed','cancelled') AND a.operation_type IN ('createFile','modifyContent')
              AND a.state IN ('committed','sending') AND a.sequence<root.sequence
              AND w.object_id=a.object_id AND w.source_stable_id=a.source_stable_id AND w.target_path=a.current_target_path;
            """)
        s.bindText(operationId,at:1);s.bindText(vid,at:2);s.bindText(parent,at:3);s.bindText(id,at:4);s.bindText(stable,at:5)
        var result:DirectoryDeletionPredecessorPermit?
        while true {
            let code=s.step();if code==SQLiteStatement.doneCode{break}
            guard code==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Cannot inspect excluded file predecessor")}
            let plan=try JSONDecoder().decode(SyncDirectoryDeleteAcceptance.self,from:Data(s.columnText(at:0).utf8))
            let sequence=s.columnInt64(at:1),target=s.columnText(at:2),generation=s.columnText(at:3)
            guard let old=plan.snapshot.excludedOwners?.first(where:{$0.objectId==id && $0.stableId==stable}),
                  !old.isDirectory,old.parentId==parent,old.name==name,old.entryPath==target,
                  old.priorDeleteRootId==id,old.priorDeleteRootStableId==stable,old.priorDeleteRootPath==target,
                  sequence<old.priorDeleteSequence,
                  try directoryExcludedPriorDelete(objectId:id,stableId:stable,parentId:parent,name:name,remotePath:target,isDirectory:false)==old else {continue}
            let edge=try SQLiteStatement(db:db.getHandle(),sql:"""
                WITH RECURSIVE ancestors(sequence) AS (
                    SELECT predecessor_sequence FROM sync_namespace_acceptance_dependencies WHERE sequence=?
                    UNION SELECT d.predecessor_sequence FROM sync_namespace_acceptance_dependencies d JOIN ancestors x ON x.sequence=d.sequence
                ) SELECT 1 FROM ancestors WHERE sequence=? LIMIT 1;
                """)
            edge.bindInt64(old.priorDeleteSequence,at:1);edge.bindInt64(sequence,at:2)
            let outer=try SQLiteStatement(db:db.getHandle(),sql:"""
                SELECT 1 FROM sync_namespace_acceptance_dependencies d
                JOIN sync_namespace_acceptances a ON a.sequence=d.sequence
                WHERE a.operation_id=? AND d.predecessor_sequence=? AND a.vault_id=?;
                """)
            outer.bindText(plan.operationId,at:1);outer.bindInt64(old.priorDeleteSequence,at:2);outer.bindText(vid,at:3)
            guard edge.step()==SQLiteStatement.rowCode,outer.step()==SQLiteStatement.rowCode,result==nil else {
                throw SyncError.operationFailed("Excluded file predecessor graph is not exact")
            }
            result=DirectoryDeletionPredecessorPermit(snapshot:plan.snapshot,acceptanceToken:plan.acceptanceId,
                directoryDeleteOperationId:plan.operationId,operationId:operationId,generationId:generation,
                objectId:id,stableId:stable,targetPath:target,acceptedMemberPath:target,excludedOwner:old,enclosingDeletes:try enclosingDirectoryDeletePermits(plan))
        }
        return result
    }

    /// Bottom-up rmdir can independently hide each successive parent before
    /// its child mkdir/upload or prior DELETE is dispatched. Follow only the
    /// exact earlier root token frozen in the next accepted enclosing plan.
    private func enclosingDirectoryDeletePermits(_ initial:SyncDirectoryDeleteAcceptance) throws -> [DirectoryDeletionAncestorPermit] {
        guard let db=syncDatabase,let vid=vaultId else {throw SyncError.operationFailed("Enclosing delete authority unavailable")}
        var current=initial,seen=Set([initial.operationId]),result:[DirectoryDeletionAncestorPermit]=[]
        while true {
            let child=current.snapshot.root
            let s=try SQLiteStatement(db:db.getHandle(),sql:"""
                SELECT p.intent_json,prior.sequence
                FROM sync_directory_delete_plans p JOIN sync_directory_delete_entries e ON e.operation_id=p.operation_id
                JOIN sync_namespace_acceptances outerRoot ON outerRoot.operation_id=p.operation_id
                JOIN sync_namespace_acceptances prior ON prior.operation_id=? AND prior.vault_id=p.vault_id
                JOIN sync_namespace_acceptance_dependencies d ON d.sequence=outerRoot.sequence AND d.predecessor_sequence=prior.sequence
                WHERE p.vault_id=? AND e.object_id=? AND prior.sequence<outerRoot.sequence
                  AND outerRoot.state NOT IN ('confirmed','cancelled') AND prior.state NOT IN ('confirmed','cancelled')
                  AND prior.object_id=? AND prior.source_stable_id=? AND prior.current_target_path=? AND prior.operation_type='delete';
                """)
            s.bindText(current.operationId,at:1);s.bindText(vid,at:2);s.bindText(child.parentId,at:3)
            s.bindText(child.objectId,at:4);s.bindText(child.stableId,at:5);s.bindText(child.entryPath,at:6)
            let code=s.step();if code==SQLiteStatement.doneCode{return result}
            guard code==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Cannot inspect enclosing delete authority")}
            let outer=try JSONDecoder().decode(SyncDirectoryDeleteAcceptance.self,from:Data(s.columnText(at:0).utf8))
            let sequence=s.columnInt64(at:1)
            guard let old=outer.snapshot.excludedOwners?.first(where:{$0.objectId==child.objectId && $0.stableId==child.stableId}),
                  old.isDirectory,old.parentId==child.parentId,old.name==child.name,old.entryPath==child.entryPath,
                  old.priorDeleteOperationId==current.operationId,old.priorDeleteGenerationId==current.generationId,
                  old.priorDeleteToken==current.acceptanceId,old.priorDeleteSequence==sequence,
                  old.priorDeleteRootId==child.objectId,old.priorDeleteRootStableId==child.stableId,old.priorDeleteRootPath==child.entryPath,
                  try directoryExcludedPriorDelete(objectId:child.objectId,stableId:child.stableId,parentId:child.parentId,name:child.name,remotePath:child.entryPath,isDirectory:true)==old,
                  s.step()==SQLiteStatement.doneCode,seen.insert(outer.operationId).inserted else {
                throw SyncError.operationFailed("Enclosing directory delete graph is not exact")
            }
            result.append(.init(snapshot:outer.snapshot,acceptanceToken:outer.acceptanceId,operationId:outer.operationId,excludedRoot:old))
            current=outer
        }
    }

    func directoryDeletionOwnsCurrentSuccessor(item:SyncQueueItem) throws -> Bool {
        guard let vfs=activeVFS as? any DirectoryTimelineVaultAccess else {return false}
        if let permit=try directoryDeletionMovePermit(item:item) {
            // A move-out is not a child of the accepted final tree; its
            // destination must remain synced and must never be retired by root.
            guard permit.snapshot.entries.contains(where:{$0.objectId==permit.objectId && $0.stableId==permit.stableId && $0.entryPath==permit.targetPath}) else {return false}
            try vfs.validateHiddenDirectoryDeletion(snapshot:permit.snapshot,acceptanceToken:permit.acceptanceToken)
            return true
        }
        guard let permit=try directoryPredecessorPermit(item:item) else{return false}
        try vfs.validateHiddenDirectoryDeletion(snapshot:permit.snapshot,acceptanceToken:permit.acceptanceToken)
        return true
    }

    /// Resolve only the exact predecessor receipt. Current HEAD cannot replace
    /// the accepted generation. Confirmed archived authority retains its tag.
    func resolveDirectoryFinalSnapshot(_ m:SyncDirectoryDeleteAcceptance) throws -> (AcceptedDirectoryDeleteSnapshot,[String:DirectoryCreationPhysicalReceipt]) {
        guard let db=syncDatabase else { throw SyncError.operationFailed("Directory predecessor receipt store unavailable") }
        try confirmDirectoryMoveDeltas(m)
        let records=m.deferredPredecessors ?? []
        guard Set(records.map(\.objectId)).count==records.count else { throw SyncError.operationFailed("Ambiguous directory predecessor entry") }
        let byID=Dictionary(uniqueKeysWithValues:records.map{($0.objectId,$0)})
        let cancellations=m.cancelledChildUploads ?? []
        guard Set(cancellations.map { $0.owner.objectId }).count == cancellations.count,
              cancellations.isEmpty || m.deferAllPhysicalProof == true else { throw SyncError.operationFailed("Ambiguous cancelled directory child") }
        let cancelledByID=Dictionary(uniqueKeysWithValues:cancellations.map { ($0.owner.objectId,$0) })
        var captures:[String:DirectoryCreationPhysicalReceipt]=[:]
        let entries=try m.snapshot.entries.map { entry -> AcceptedDirectoryDeleteEntry in
            if let cancellation=cancelledByID[entry.objectId] {
                guard let predecessor=byID[entry.objectId], entry.isDirectory == (cancellation.kind == "createDir"), !entry.localOnly,
                      cancellation.owner.vaultId==m.snapshot.vaultId, cancellation.owner.stableId==entry.stableId,
                      cancellation.owner.targetPath==entry.entryPath, cancellation.owner.baseETag==entry.acceptedETag,
                      entry.predecessorOperationId==cancellation.upload.operationId, predecessor.operationId==cancellation.upload.operationId,
                      predecessor.generationId==cancellation.upload.generationId, predecessor.kind==cancellation.kind else {
                    throw SyncError.operationFailed("Directory cancelled upload owner differs")
                }
                try verifyDurableUnsentUploadCancellation(cancellation.owner, upload: cancellation.upload, kind: cancellation.kind)
                guard try queue.legacyItemId(forWALOperation: cancellation.upload.operationId)==nil,
                      try !queue.itemsForFilePersistent(fileId: entry.objectId).contains(where: { $0.id==cancellation.upload.legacyItemId }) else {
                    throw SyncError.operationFailed("Cancelled directory upload legacy mirror retained")
                }
                // A pristine create has no owned remote object. The format must
                // prove the canonical slot absent and issue zero physical actions.
                // A pristine edit retains only its exact already-confirmed base.
                return AcceptedDirectoryDeleteEntry(objectId: entry.objectId, stableId: entry.stableId, parentId: entry.parentId,
                    name: entry.name, isDirectory: entry.isDirectory, entryPath: entry.entryPath, contentDirectoryPath: entry.contentDirectoryPath,
                    acceptedETag: cancellation.owner.baseETag, localOnly: cancellation.kind != "modifyContent", predecessorOperationId: nil)
            }
            guard let p=byID[entry.objectId] else {
                guard entry.predecessorOperationId==nil else { throw SyncError.operationFailed("Directory predecessor proof missing") }
                return entry
            }
            guard p.operationId==entry.predecessorOperationId,p.objectId==entry.objectId,p.stableId==entry.stableId,p.targetPath==entry.entryPath else {
                throw SyncError.operationFailed("Directory predecessor receipt no longer belongs to accepted entry")
            }
            let s=try SQLiteStatement(db:db.getHandle(),sql:"SELECT state,confirmed_etag,sequence FROM sync_namespace_acceptances WHERE operation_id=? AND vault_id=? AND object_id=? AND source_stable_id=? AND current_target_path=? AND operation_type=?;")
            s.bindText(p.operationId,at:1);s.bindText(m.snapshot.vaultId,at:2);s.bindText(p.objectId,at:3);s.bindText(p.stableId,at:4);s.bindText(p.targetPath,at:5);s.bindText(p.kind,at:6)
            guard s.step()==SQLiteStatement.rowCode,s.columnInt64(at:2)==p.sequence else {
                throw StorageError.indeterminateMutation("Directory deletion awaits exact predecessor receipt")
            }
            if s.columnText(at:0)=="cancelled",["createFile","modifyContent"].contains(p.kind),!entry.isDirectory,!entry.localOnly,
               p.kind != "createFile" || entry.acceptedETag==nil {
                let proof=try SQLiteStatement(db:db.getHandle(),sql:"""
                    SELECT p.proof_json,p.legacy_item_id FROM sync_interrupted_upload_deletions p
                    JOIN sync_namespace_acceptances a ON a.operation_id=p.operation_id AND a.vault_id=p.vault_id
                    WHERE p.operation_id=? AND p.deletion_operation_id=? AND p.vault_id=? AND p.object_id=? AND p.stable_id=?
                      AND p.generation_id=? AND p.target_path=? AND p.acceptance_token=? AND p.deletion_kind='directory'
                      AND a.object_id=p.object_id AND a.source_stable_id=p.stable_id AND a.current_target_path=p.target_path
                      AND a.legacy_item_id=p.legacy_item_id AND a.operation_type=? AND a.attempted=1 AND a.state='cancelled';
                    """)
                for (idx,value) in [p.operationId,m.operationId,m.snapshot.vaultId,p.objectId,p.stableId,p.generationId,p.targetPath,m.acceptanceId,p.kind].enumerated(){proof.bindText(value,at:Int32(idx+1))}
                guard proof.step()==SQLiteStatement.rowCode,
                      try !queue.itemsForFilePersistent(fileId:entry.objectId).contains(where:{$0.id==proof.columnText(at:1)}) else {
                    throw StorageError.indeterminateMutation("Interrupted create deletion evidence or mirror cleanup unavailable")
                }
                let observation=try JSONDecoder().decode(AbortedUploadObservation.self,from:Data(proof.columnText(at:0).utf8))
                let tag=ContentRevision.canonicalStrongETag(observation.etag)
                guard (observation.etag==nil && observation.ciphertextSize==nil && observation.retainedBaseRevision != true) ||
                      (tag != nil && (observation.ciphertextSize ?? -1)>=0 &&
                        (observation.retainedBaseRevision != true || (p.kind=="modifyContent" && ContentRevision.sameStrongETag(tag,entry.acceptedETag)))) else {throw SyncError.operationFailed("Malformed interrupted create observation")}
                // Absent is zero physical work after canonical absence proof;
                // a partial object is removed by the normal revision-checked
                // recursive deletion journal, including long-name sidecars.
                return AcceptedDirectoryDeleteEntry(objectId:entry.objectId,stableId:entry.stableId,parentId:entry.parentId,name:entry.name,
                    isDirectory:false,entryPath:entry.entryPath,contentDirectoryPath:entry.contentDirectoryPath,
                    acceptedETag:tag,localOnly:tag==nil,predecessorOperationId:nil)
            }
            guard s.columnText(at:0)=="confirmed" else {
                throw StorageError.indeterminateMutation("Directory deletion awaits exact predecessor receipt")
            }
            let tag:String?
            if entry.isDirectory {
                let table=p.kind=="move" ? "sync_namespace_directory_moves" : "sync_namespace_directory_creates"
                let r=try SQLiteStatement(db:db.getHandle(),sql:"SELECT receipt_json FROM \(table) WHERE operation_id=? AND generation_id=? AND vault_id=? AND object_id=? AND stable_id=? AND target_path=?;")
                r.bindText(p.operationId,at:1);r.bindText(p.generationId,at:2);r.bindText(m.snapshot.vaultId,at:3);r.bindText(p.objectId,at:4);r.bindText(p.stableId,at:5);r.bindText(p.targetPath,at:6)
                guard r.step()==SQLiteStatement.rowCode,let json=r.columnOptionalText(at:0) else {
                    throw StorageError.indeterminateMutation("Directory predecessor has no exact physical creation receipt")
                }
                let receipt=try JSONDecoder().decode(DirectoryCreationPhysicalReceipt.self,from:Data(json.utf8))
                guard receipt.directoryId==entry.objectId,receipt.parentId==entry.parentId,receipt.name==entry.name,
                      receipt.entryPath==entry.entryPath,receipt.contentDirectoryPath==entry.contentDirectoryPath else {
                    throw SyncError.operationFailed("Directory creation receipt does not match accepted child")
                }
                captures[entry.objectId]=receipt;tag=nil
            } else {
                guard let value=ContentRevision.canonicalStrongETag(s.columnOptionalText(at:1)) else {
                    throw StorageError.indeterminateMutation("Pending child upload has no strong confirmed revision")
                }
                tag=value
            }
            return AcceptedDirectoryDeleteEntry(objectId:entry.objectId,stableId:entry.stableId,parentId:entry.parentId,name:entry.name,
                isDirectory:entry.isDirectory,entryPath:entry.entryPath,contentDirectoryPath:entry.contentDirectoryPath,
                acceptedETag:tag,localOnly:entry.localOnly,predecessorOperationId:entry.predecessorOperationId)
        }
        guard let root=entries.first else { throw SyncError.operationFailed("Accepted directory has no root") }
        return (AcceptedDirectoryDeleteSnapshot(vaultId:m.snapshot.vaultId,root:root,children:Array(entries.dropFirst()),snapshotComplete:true),captures)
    }
}
