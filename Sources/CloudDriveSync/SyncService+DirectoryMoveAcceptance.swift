import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

struct DirectorySlotPredecessor: Equatable {
    let operationId:String
    let deleteToken:String?
    let moveToken:String?
    var earlierSameOwnerTokens:[String]=[]
}

extension SyncService {
    func directoryMoveIntent(operationId:String) throws -> SyncDirectoryMoveAcceptance? {
        guard let db=syncDatabase,let vid=vaultId else{return nil}
        let s=try SQLiteStatement(db:db.getHandle(),sql:"SELECT intent_json FROM sync_namespace_directory_moves WHERE operation_id=? AND vault_id=?;")
        s.bindText(operationId,at:1);s.bindText(vid,at:2)
        let code=s.step();if code==SQLiteStatement.doneCode{return nil}
        guard code==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Cannot inspect exact directory MOVE intent")}
        return try JSONDecoder().decode(SyncDirectoryMoveAcceptance.self,from:Data(s.columnText(at:0).utf8))
    }

    func directorySlotPredecessor(target:String,newID:String,creating:Bool,newStableId:String?=nil) throws -> DirectorySlotPredecessor? {
        guard let db=syncDatabase,let vid=vaultId else {throw SyncError.operationFailed("Directory slot authority unavailable")}
        let h=try db.getHandle()
        let historic=try SQLiteStatement(db:h,sql:"""
            SELECT 1 FROM sync_operations_wal w WHERE w.vault_id=? AND (w.target_path=? OR w.source_path=?)
              AND w.phase NOT IN ('succeeded','cancelled')
              AND NOT EXISTS(SELECT 1 FROM sync_namespace_acceptances a WHERE a.operation_id=w.operation_id
                AND a.vault_id=w.vault_id AND a.object_id=w.object_id AND a.source_stable_id IS w.source_stable_id AND a.current_target_path=w.target_path)
            LIMIT 1;
            """)
        historic.bindText(vid,at:1);historic.bindText(target,at:2);historic.bindText(target,at:3)
        guard historic.step()==SQLiteStatement.doneCode else{throw SyncError.operationFailed("Historical untracked mutation owns directory target slot")}
        let s=try SQLiteStatement(db:h,sql:"SELECT operation_id,sequence FROM sync_namespace_acceptances WHERE vault_id=? AND (current_target_path=? OR accepted_source_path=?) AND state NOT IN ('confirmed','cancelled') ORDER BY sequence DESC;")
        s.bindText(vid,at:1);s.bindText(target,at:2);s.bindText(target,at:3)
        let code=s.step();if code==SQLiteStatement.doneCode{return nil}
        guard code==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Cannot inspect prior directory slot")}
        let operation=s.columnText(at:0),sequence=s.columnInt64(at:1)
        let d=try SQLiteStatement(db:h,sql:"SELECT intent_json FROM sync_directory_delete_plans WHERE operation_id=? AND vault_id=?;")
        d.bindText(operation,at:1);d.bindText(vid,at:2)
        var result:DirectorySlotPredecessor
        var reusableOwner:Bool=false
        if d.step()==SQLiteStatement.rowCode {
            let plan=try JSONDecoder().decode(SyncDirectoryDeleteAcceptance.self,from:Data(d.columnText(at:0).utf8))
            guard plan.snapshot.root.entryPath==target,plan.snapshot.root.objectId != newID else {throw SyncError.operationFailed("Directory slot prior deletion owner changed")}
            result=DirectorySlotPredecessor(operationId:operation,deleteToken:plan.acceptanceId,moveToken:nil)
        } else if let move=try directoryMoveIntent(operationId:operation) {
            let p=move.projection
            guard p.sourcePath==target,p.targetPath != target,(!creating || p.objectId != newID) else {throw SyncError.operationFailed("Directory slot is not an exact move-out")}
            result=DirectorySlotPredecessor(operationId:operation,deleteToken:nil,moveToken:p.acceptanceToken)
            reusableOwner = !creating && p.objectId==newID && p.stableId==newStableId && p.vaultId==vid
        } else {throw SyncError.operationFailed("Unresolved mutation owns directory target slot")}
        while true {
            let next=s.step();if next==SQLiteStatement.doneCode{break}
            guard next==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Cannot inspect prior slot graph")}
            let graph=try SQLiteStatement(db:h,sql:"""
                WITH RECURSIVE ancestors(sequence) AS (
                    SELECT predecessor_sequence FROM sync_namespace_acceptance_dependencies WHERE sequence=?
                    UNION SELECT d.predecessor_sequence FROM sync_namespace_acceptance_dependencies d JOIN ancestors a ON d.sequence=a.sequence
                ) SELECT 1 FROM ancestors WHERE sequence=? LIMIT 1;
                """)
            graph.bindInt64(sequence,at:1);graph.bindInt64(s.columnInt64(at:1),at:2)
            guard graph.step()==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Unrelated unresolved owner occupies directory target")}
            // A repeated A→B→A→B needs the earlier MOVE-in to B as well as
            // the newest MOVE-out. Only exact typed projections of this same
            // stable directory and the proved transitive graph may coexist.
            if reusableOwner, let previous=try directoryMoveIntent(operationId:s.columnText(at:0)) {
                let p=previous.projection
                guard p.vaultId==vid,p.objectId==newID,p.stableId==newStableId,
                      p.sourcePath==target || p.targetPath==target,
                      !result.earlierSameOwnerTokens.contains(p.acceptanceToken) else {
                    throw SyncError.operationFailed("Earlier directory MOVE slot owner differs")
                }
                result.earlierSameOwnerTokens.append(p.acceptanceToken)
            }
        }
        return result
    }

    /// Capture a typed root create/MOVE predecessor. Unlike physical path
    /// enumeration, this is a monotonic immutable authority record.
    func directoryMoveSourcePredecessor(objectId:String,stableId:String,path:String) throws -> DirectoryDeletePredecessor? {
        guard let db=syncDatabase,let vid=vaultId else{throw SyncError.operationFailed("Directory MOVE authority unavailable")}
        let s=try SQLiteStatement(db:db.getHandle(),sql:"""
            SELECT a.operation_id,a.sequence,a.operation_type,a.state,a.current_target_path,w.generation
            FROM sync_namespace_acceptances a LEFT JOIN sync_operations_wal w ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id
            WHERE a.vault_id=? AND a.object_id=? AND a.source_stable_id=?
              AND a.state NOT IN ('confirmed','cancelled') ORDER BY a.sequence DESC;
            """)
        s.bindText(vid,at:1);s.bindText(objectId,at:2);s.bindText(stableId,at:3)
        var latest:DirectoryDeletePredecessor?
        var seen=Set<String>()
        while true {
            let code=s.step();if code==SQLiteStatement.doneCode{break}
            guard code==SQLiteStatement.rowCode,
                  ["createDir","move"].contains(s.columnText(at:2)),
                  ["committed","sending"].contains(s.columnText(at:3)),
                  let generation=s.columnOptionalText(at:5) else {
                throw SyncError.operationFailed("Directory MOVE predecessor is uncertain or lacks exact generation")
            }
            let operation=s.columnText(at:0),target=s.columnText(at:4),kind=s.columnText(at:2)
            if kind=="createDir" {
                guard let create=try directoryCreateIntent(objectId:objectId),create.operationId==operation,
                      create.generationId==generation,create.stableId==stableId,create.targetPath==target,
                      try queue.walOperationId(forLegacyItem:create.legacyItemId)==operation else {throw SyncError.operationFailed("Directory MOVE predecessor mkdir is unlinked")}
            } else {
                guard let move=try directoryMoveIntent(operationId:operation),move.generationId==generation,
                      move.projection.objectId==objectId,move.projection.stableId==stableId,move.projection.targetPath==target,
                      try queue.walOperationId(forLegacyItem:move.legacyItemId)==operation else {throw SyncError.operationFailed("Directory MOVE predecessor is unlinked")}
            }
            seen.insert(operation)
            if latest==nil {
                guard target==path else {throw SyncError.operationFailed("Latest directory MOVE destination differs")}
                latest=DirectoryDeletePredecessor(operationId:operation,generationId:generation,sequence:s.columnInt64(at:1),
                    objectId:objectId,stableId:stableId,targetPath:target,kind:kind)
            }
        }
        for row in try queue.itemsForFilesPersistent(fileIds:[objectId],excludeId:"") {
            guard row.sourceStableId==stableId,let operation=try queue.walOperationId(forLegacyItem:row.id),seen.contains(operation) else {
                throw SyncError.operationFailed("Directory MOVE has untracked predecessor")
            }
        }
        return latest
    }

    private func verifyDirectoryMoveMembers(_ p:AcceptedDirectoryMoveProjection,vfs:any DirectoryMoveVaultAccess) throws -> [String:FileMetadata] {
        let descendants=try metadataStore.directoryDescendantsPersistent(forDirectoryId:p.objectId,includeLegacyPathFallback:false)
        guard Set(descendants.map(\.fileId))==Set(p.descendants.map(\.objectId)),descendants.count==p.descendants.count,
              !p.descendants.contains(where:{$0.objectId==p.newParentId || $0.objectId==p.objectId}),
              Set(p.descendants.map(\.stableId)).count==p.descendants.count else {throw SyncError.operationFailed("Directory MOVE membership or cycle changed")}
        let byID=Dictionary(uniqueKeysWithValues:descendants.map{($0.fileId,$0)})
        for entry in p.descendants {
            guard let meta=byID[entry.objectId],meta.name==entry.name,meta.parentId==entry.parentId,meta.isDirectory==entry.isDirectory,
                  meta.remotePath==entry.entryPath else {
                throw SyncError.operationFailed("Directory MOVE child ownership changed")
            }
        }
        try vfs.validateDirectoryMoveMembers(p)
        return byID
    }

    private func moveChildPredecessors(_ p:AcceptedDirectoryMoveProjection,vfs:any DirectoryMoveVaultAccess,metadata:[String:FileMetadata]) throws -> [DirectoryDeletePredecessor] {
        // Check clean members in bounded indexed batches. An active WAL owner
        // can be keyed by either canonical object or stable identity: test both
        // independently, including historical canonical-key changes.
        guard let db=syncDatabase else{throw SyncError.operationFailed("Directory MOVE predecessor store unavailable")}
        let clean=p.descendants.filter{child in
            metadata[child.objectId].map{[SyncStatus.synced,.cloudOnly,.localOnly].contains($0.syncStatus)} ?? false
        }
        for start in stride(from:0,to:clean.count,by:400) {
            let group=Array(clean[start..<min(start+400,clean.count)])
            let ids=Set(group.map(\.objectId)),stable=Set(group.map(\.stableId))
            guard try queue.itemsForFilesPersistent(fileIds:ids,excludeId:"").isEmpty else {
                throw SyncError.operationFailed("Directory MOVE child has hidden pending mutation")
            }
            func hasUnresolved(_ column:String,_ keys:Set<String>) throws -> Bool {
                // Column identifiers below are private fixed literals, not data.
                let placeholders=keys.map{_ in "?"}.joined(separator:",")
                let q=try SQLiteStatement(db:db.getHandle(),sql:"SELECT 1 FROM sync_operations_wal WHERE vault_id=? AND \(column) IN (\(placeholders)) AND phase NOT IN ('succeeded','cancelled') LIMIT 1;")
                q.bindText(p.vaultId,at:1)
                for (index,key) in keys.enumerated(){q.bindText(key,at:Int32(index+2))}
                let code=q.step()
                guard code==SQLiteStatement.rowCode || code==SQLiteStatement.doneCode else{throw SyncError.operationFailed("Directory MOVE cannot inspect child WAL")}
                return code==SQLiteStatement.rowCode
            }
            guard try !hasUnresolved("object_id",ids),try !hasUnresolved("source_stable_id",stable) else {
                throw SyncError.operationFailed("Directory MOVE child has untracked pending WAL mutation")
            }
        }
        let root=AcceptedDirectoryDeleteEntry(objectId:p.objectId,stableId:p.stableId,parentId:p.oldParentId,name:p.oldName,isDirectory:true,entryPath:p.sourcePath,contentDirectoryPath:p.contentDirectoryPath,acceptedETag:nil)
        let children=try p.descendants.map { child -> AcceptedDirectoryDeleteEntry in
            guard let meta=metadata[child.objectId] else {throw SyncError.operationFailed("Directory MOVE child metadata missing")}
            let predecessor:String?
            if [.synced,.cloudOnly,.localOnly].contains(meta.syncStatus) {
                // Exact clean-owner queue/WAL checks were completed above.
                predecessor=nil
            } else {
                guard [.pendingUpload,.uploading,.partialUpload].contains(meta.syncStatus),
                      let op=try directoryDeletionPredecessor(objectId:child.objectId,stableId:child.stableId,entryPath:child.entryPath,isDirectory:child.isDirectory) else {
                    throw SyncError.operationFailed("Directory MOVE descendant requires exact accepted upload/mkdir predecessor")
                }
                predecessor=op
            }
            return AcceptedDirectoryDeleteEntry(objectId:child.objectId,stableId:child.stableId,parentId:child.parentId,name:child.name,
                isDirectory:child.isDirectory,entryPath:child.entryPath,contentDirectoryPath:child.isDirectory ? try vfs.encryptedDirectoryContentPath(directoryId:child.objectId) : nil,
                acceptedETag:child.isDirectory ? nil : (meta.etag ?? meta.remoteETag),localOnly:meta.syncStatus == .localOnly,predecessorOperationId:predecessor)
        }
        return try captureDirectoryPredecessors(AcceptedDirectoryDeleteSnapshot(vaultId:p.vaultId,root:root,children:children,snapshotComplete:true))
    }

    func acceptQueuedDirectoryMove(objectId:String,stableId:String,oldParentId:String,oldName:String,sourcePath:String,
        newParentId:String,newName:String,targetPath:String,contentDirectoryPath:String,descendants:[AcceptedDirectoryMoveMember]) async throws -> String {
        let acceptanceStarted=Date()
        try Task.checkCancellation()
        guard DirectoryMoveFeature.isEnabled(forVaultId: vaultId, qualifiedEncryptedStorage: productionQualifiedEncryptedAdmission),let vid=vaultId,let vfs=activeVFS as? any DirectoryMoveVaultAccess,vfs.vaultId==vid,
              vfs.isEncrypted,UUID(uuidString:objectId) != nil,!stableId.isEmpty,sourcePath != targetPath,
              try vfs.resolveItemIdentifier(stableId)==objectId,try vfs.canonicalDirectoryEntryPath(name:oldName,parentId:oldParentId)==sourcePath,
              try vfs.canonicalDirectoryEntryPath(name:newName,parentId:newParentId)==targetPath,
              try vfs.encryptedDirectoryContentPath(directoryId:objectId)==contentDirectoryPath else {throw SyncError.operationFailed("Directory MOVE exact identity unavailable")}
        // Finder must get a durable local projection without waiting on any
        // network request. Remote proof remains mandatory in the worker, before
        // it publishes a marker or mutates a pointer. The verified local source
        // UUID, stable identity, exact paths and predecessor graph are frozen.
        let validatedRootAt=Date()
        Logger.shared.info(.sync,"Directory MOVE root proof seconds=\(validatedRootAt.timeIntervalSince(acceptanceStarted))")
        return try withJournalCommit {
            let opened=Date()
            Logger.shared.info(.sync,"Directory MOVE acceptance journal ready seconds=\(opened.timeIntervalSince(validatedRootAt))")
            guard let meta=try metadataStore.getMetadataPersistent(fileId:objectId),meta.isDirectory,meta.name==oldName,meta.parentId==oldParentId,meta.remotePath==sourcePath,
                  [.synced,.cloudOnly,.pendingUpload,.pendingMove].contains(meta.syncStatus) else {throw SyncError.operationFailed("Directory MOVE source presentation changed")}
            let source=try directoryMoveSourcePredecessor(objectId:objectId,stableId:stableId,path:sourcePath)
            guard source != nil || [.synced,.cloudOnly].contains(meta.syncStatus) else {throw SyncError.operationFailed("Directory MOVE pending source lacks typed predecessor")}
            let prior=try directorySlotPredecessor(target:targetPath,newID:objectId,creating:false,newStableId:stableId)
            var sourceMoveToken:String?
            if let source, source.kind=="move", let prior, let priorToken=prior.moveToken,
               let sourceIntent=try directoryMoveIntent(operationId:source.operationId),
               let priorIntent=try directoryMoveIntent(operationId:prior.operationId),
               priorIntent.projection.objectId==objectId,priorIntent.projection.stableId==stableId,
               priorIntent.projection.acceptanceToken==priorToken,
               priorIntent.projection.targetPath != sourcePath,
               sourceIntent.projection.objectId==objectId,sourceIntent.projection.stableId==stableId,
               sourceIntent.projection.targetPath==sourcePath,
               let db=syncDatabase {
                // The current source MOVE must transitively depend on this
                // exact earlier MOVE-out; same owner/path alone is insufficient.
                let graph=try SQLiteStatement(db:db.getHandle(),sql:"""
                    WITH RECURSIVE ancestors(sequence) AS (
                        SELECT predecessor_sequence FROM sync_namespace_acceptance_dependencies WHERE sequence=?
                        UNION SELECT d.predecessor_sequence FROM sync_namespace_acceptance_dependencies d JOIN ancestors a ON d.sequence=a.sequence
                    ) SELECT 1 FROM ancestors a JOIN sync_namespace_acceptances n ON n.sequence=a.sequence
                    WHERE n.operation_id=? AND n.vault_id=? AND n.object_id=? AND n.source_stable_id=? LIMIT 1;
                    """)
                graph.bindInt64(source.sequence,at:1);graph.bindText(prior.operationId,at:2)
                graph.bindText(vid,at:3);graph.bindText(objectId,at:4);graph.bindText(stableId,at:5)
                guard graph.step()==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Return directory MOVE lacks exact source dependency")}
                sourceMoveToken=sourceIntent.projection.acceptanceToken
            }
            let p=AcceptedDirectoryMoveProjection(vaultId:vid,objectId:objectId,stableId:stableId,oldParentId:oldParentId,oldName:oldName,sourcePath:sourcePath,
                newParentId:newParentId,newName:newName,targetPath:targetPath,contentDirectoryPath:contentDirectoryPath,
                acceptanceToken:UUID().uuidString,priorDeleteToken:prior?.deleteToken,priorMoveToken:prior?.moveToken,
                earlierSlotMoveTokens:prior?.earlierSameOwnerTokens.isEmpty==false ? prior?.earlierSameOwnerTokens : nil,sourceMoveToken:sourceMoveToken,descendants:descendants)
            let validateStarted=Date()
            Logger.shared.info(.sync,"Directory MOVE predecessor slots resolved seconds=\(validateStarted.timeIntervalSince(opened))")
            let metadata=try verifyDirectoryMoveMembers(p,vfs:vfs)
            let children=try moveChildPredecessors(p,vfs:vfs,metadata:metadata)
            Logger.shared.info(.sync,"Directory MOVE exact membership validated: count=\(descendants.count) seconds=\(Date().timeIntervalSince(validateStarted))")
            try Task.checkCancellation()
            let m=SyncDirectoryMoveAcceptance(operationId:UUID().uuidString,generationId:UUID().uuidString,legacyItemId:UUID().uuidString,
                projection:p,sourceBaseline:nil,sourcePredecessor:source,childPredecessors:children,targetPredecessorOperationId:prior?.operationId,createdAt:Date(),deferredSourceProof:source==nil ? true:nil)
            try queue.persistCommitEntry(SyncCommitEntry(id:m.journalId,kind:.directoryMoveAcceptance,directoryMoveAcceptance:m))
            try replayDirectoryMoveAcceptance(m,vfs:vfs)
            return p.acceptanceToken
        }
    }

    func replayDirectoryMoveAcceptance(_ m:SyncDirectoryMoveAcceptance,vfs:any SyncVaultAccess) throws {
        let p=m.projection
        guard let typed=vfs as? any DirectoryMoveVaultAccess,let db=syncDatabase,vaultId==p.vaultId,typed.vaultId==p.vaultId,
              try typed.resolveItemIdentifier(p.stableId)==p.objectId else {throw SyncError.operationFailed("Directory MOVE awaits original owner")}
        try SyncGenerationCommitter(syncDatabase:db,vaultId:p.vaultId).prepareDirectoryMoveAcceptance(m)
        guard let old=try metadataStore.getMetadataPersistent(fileId:p.objectId),old.isDirectory else {throw SyncError.operationFailed("Directory MOVE metadata unavailable")}
        if old.remotePath==p.sourcePath,old.name==p.oldName,old.parentId==p.oldParentId {
            let updated=FileMetadata(fileId:p.objectId,name:p.newName,parentId:p.newParentId,isDirectory:true,syncStatus:.pendingMove,
                localPath:old.localPath,remotePath:p.targetPath,size:old.size,localModifiedAt:old.localModifiedAt,
                remoteModifiedAt:old.remoteModifiedAt,etag:old.etag,remoteETag:old.remoteETag,downloadProgress:old.downloadProgress,
                uploadProgress:old.uploadProgress,transferSpeed:old.transferSpeed,lastSyncTime:old.lastSyncTime)
            try metadataStore.updateMetadataPersistent(updated)
        } else if old.remotePath != p.targetPath || old.name != p.newName || old.parentId != p.newParentId {
            throw SyncError.operationFailed("Directory MOVE metadata does not match immutable projection")
        }
        let item=SyncQueueItem(id:m.legacyItemId,operation:.move(itemId:p.objectId,sourceRemotePath:p.sourcePath,targetRemotePath:p.targetPath),
            createdAt:m.createdAt,expectedETag:m.sourceBaseline?.pointerETag,vaultId:p.vaultId,sourceStableId:p.stableId)
        try queue.conn.withTransaction {
            if let row=try queue.itemsForFilesPersistent(fileIds:[p.objectId],excludeId:"").first(where:{$0.id==m.legacyItemId}) {
                guard row.startedAt==nil,try acceptedDirectoryMove(item:row)==m,try queue.walOperationId(forLegacyItem:row.id)==m.operationId else {
                    throw SyncError.operationFailed("Directory MOVE legacy mirror identity changed")
                }
            } else {try queue.insertAcceptedItem(item,explicitWALOperationId:m.operationId)}
        }
        try typed.projectDirectoryMove(p)
        try SyncGenerationCommitter(syncDatabase:db,vaultId:p.vaultId).activateDirectoryMoveAcceptance(m)
        try queue.conn.withTransaction {try queue.removeCommitEntry(id:m.journalId);try queue.removeRelocationGate(relocationId:p.acceptanceToken)}
    }

    func acceptedDirectoryMove(item:SyncQueueItem) throws -> SyncDirectoryMoveAcceptance? {
        guard let db=syncDatabase,let vid=vaultId else{return nil}
        let s=try SQLiteStatement(db:db.getHandle(),sql:"SELECT intent_json FROM sync_namespace_directory_moves WHERE vault_id=? AND (operation_id=? OR legacy_item_id=?);")
        s.bindText(vid,at:1);s.bindText(item.id,at:2);s.bindText(item.id,at:3)
        let code=s.step();if code==SQLiteStatement.doneCode{return nil}
        guard code==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Cannot inspect directory MOVE exact link")}
        let m=try JSONDecoder().decode(SyncDirectoryMoveAcceptance.self,from:Data(s.columnText(at:0).utf8)),p=m.projection
        guard case .move(let id,let source,let target)=item.operation,id==p.objectId,source==p.sourcePath,target==p.targetPath,
              p.stableId==item.sourceStableId else {throw SyncError.operationFailed("Directory MOVE item identity changed")}
        return m
    }

    func legacyDirectoryMoveWALTwin(for item:SyncQueueItem) throws -> SyncWALCompletion? {
        guard let m=try acceptedDirectoryMove(item:item),let db=syncDatabase else{return nil}
        let p=m.projection
        guard try queue.walOperationId(forLegacyItem:item.id)==m.operationId else {throw SyncError.operationFailed("Directory MOVE legacy WAL link changed")}
        let s=try SQLiteStatement(db:db.getHandle(),sql:"SELECT 1 FROM sync_operations_wal WHERE operation_id=? AND vault_id=? AND generation=? AND object_id=? AND source_stable_id=? AND source_path=? AND target_path=? AND operation_type='move' AND phase IN ('committed','sending');")
        s.bindText(m.operationId,at:1);s.bindText(p.vaultId,at:2);s.bindText(m.generationId,at:3);s.bindText(p.objectId,at:4);s.bindText(p.stableId,at:5);s.bindText(p.sourcePath,at:6);s.bindText(p.targetPath,at:7)
        guard s.step()==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Directory MOVE WAL generation changed")}
        return SyncWALCompletion(operationId:m.operationId,objectId:p.objectId,generationId:m.generationId,operationType:"move")
    }

    func directoryMovePredecessorPermit(item:SyncQueueItem) throws -> DirectoryMovePredecessorPermit? {
        guard let db=syncDatabase,let vid=vaultId,let stable=item.sourceStableId,!stable.isEmpty else{return nil}
        switch item.operation {case .encryptedUpload,.encryptedCreateDirectory:break;default:return nil}
        let operation=try queue.walOperationId(forLegacyItem:item.id) ?? item.id
        let current=try SQLiteStatement(db:db.getHandle(),sql:"""
            SELECT a.sequence,a.current_target_path,w.generation FROM sync_namespace_acceptances a
            JOIN sync_operations_wal w ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id
            WHERE a.operation_id=? AND a.vault_id=? AND a.object_id=? AND a.source_stable_id=?
              AND w.object_id=a.object_id AND w.source_stable_id=a.source_stable_id AND w.target_path=a.current_target_path;
            """)
        current.bindText(operation,at:1);current.bindText(vid,at:2);current.bindText(item.operation.fileId,at:3);current.bindText(stable,at:4)
        guard current.step()==SQLiteStatement.rowCode else{return nil}
        let sequence=current.columnInt64(at:0),target=current.columnText(at:1),generation=current.columnText(at:2)
        let s=try SQLiteStatement(db:db.getHandle(),sql:"SELECT m.intent_json FROM sync_namespace_directory_moves m JOIN sync_namespace_acceptances a ON a.operation_id=m.operation_id WHERE m.vault_id=? AND a.state NOT IN ('confirmed','cancelled') ORDER BY a.sequence;")
        s.bindText(vid,at:1)
        var permit:DirectoryMovePredecessorPermit?
        while true {
            let code=s.step();if code==SQLiteStatement.doneCode{break}
            guard code==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Cannot inspect pending directory MOVE ancestry")}
            let m=try JSONDecoder().decode(SyncDirectoryMoveAcceptance.self,from:Data(s.columnText(at:0).utf8))
            guard let child=m.childPredecessors.first(where:{$0.objectId==item.operation.fileId && $0.stableId==stable && $0.targetPath==target}),sequence<=child.sequence else {continue}
            let edge=try SQLiteStatement(db:db.getHandle(),sql:"""
                WITH RECURSIVE ancestors(sequence) AS (
                    SELECT predecessor_sequence FROM sync_namespace_acceptance_dependencies d JOIN sync_namespace_acceptances a ON a.sequence=d.sequence WHERE a.operation_id=?
                    UNION SELECT d.predecessor_sequence FROM sync_namespace_acceptance_dependencies d JOIN ancestors x ON x.sequence=d.sequence
                ) SELECT 1 FROM ancestors WHERE sequence=? LIMIT 1;
                """)
            edge.bindText(m.operationId,at:1);edge.bindInt64(sequence,at:2)
            guard edge.step()==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Directory MOVE predecessor has no exact graph edge")}
            if let old=permit {
                guard old.projection.objectId==m.projection.objectId,old.projection.stableId==m.projection.stableId else {
                    throw SyncError.operationFailed("Ambiguous ancestor MOVE permit")
                }
            } else {
                permit=DirectoryMovePredecessorPermit(projection:m.projection,operationId:operation,generationId:generation,
                    objectId:item.operation.fileId,stableId:stable,targetPath:target)
            }
        }
        return permit
    }

    func resolveDirectoryMoveSourceReceipt(_ m:SyncDirectoryMoveAcceptance) throws -> DirectoryCreationPhysicalReceipt {
        if let proof=m.sourceBaseline{return proof}
        guard let predecessor=m.sourcePredecessor,let db=syncDatabase else {throw SyncError.operationFailed("Directory MOVE source receipt missing")}
        let p=m.projection
        let a=try SQLiteStatement(db:db.getHandle(),sql:"SELECT 1 FROM sync_namespace_acceptances WHERE operation_id=? AND vault_id=? AND object_id=? AND source_stable_id=? AND current_target_path=? AND sequence=? AND state='confirmed';")
        a.bindText(predecessor.operationId,at:1);a.bindText(p.vaultId,at:2);a.bindText(p.objectId,at:3);a.bindText(p.stableId,at:4);a.bindText(p.sourcePath,at:5);a.bindInt64(predecessor.sequence,at:6)
        guard a.step()==SQLiteStatement.rowCode else {throw StorageError.indeterminateMutation("Directory MOVE awaits exact source predecessor receipt")}
        let table=predecessor.kind=="createDir" ? "sync_namespace_directory_creates" : "sync_namespace_directory_moves"
        let r=try SQLiteStatement(db:db.getHandle(),sql:"SELECT receipt_json FROM \(table) WHERE operation_id=? AND vault_id=? AND object_id=? AND stable_id=? AND generation_id=? AND target_path=?;")
        r.bindText(predecessor.operationId,at:1);r.bindText(p.vaultId,at:2);r.bindText(p.objectId,at:3);r.bindText(p.stableId,at:4)
        r.bindText(predecessor.generationId,at:5);r.bindText(p.sourcePath,at:6)
        guard r.step()==SQLiteStatement.rowCode,let json=r.columnOptionalText(at:0) else {throw StorageError.indeterminateMutation("Directory MOVE source predecessor lacks physical receipt")}
        let proof=try JSONDecoder().decode(DirectoryCreationPhysicalReceipt.self,from:Data(json.utf8))
        guard proof.directoryId==p.objectId,proof.name==p.oldName,proof.parentId==p.oldParentId,proof.entryPath==p.sourcePath,
              proof.contentDirectoryPath==p.contentDirectoryPath else {throw SyncError.operationFailed("Directory MOVE source receipt changed identity")}
        return proof
    }
}
