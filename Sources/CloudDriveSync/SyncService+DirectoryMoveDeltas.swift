import Foundation
import CloudDriveContracts
import CloudDrivePersistence

extension SyncService {
    /// Identify already accepted unresolved MOVE paths by actual parent UUID
    /// membership, not encrypted-path prefixes or the currently visible name.
    /// Outgoing owners are never part of the deleting root's retained subtree.
    func captureDirectoryMoveDeltas(_ snapshot:AcceptedDirectoryDeleteSnapshot,vfs:any DirectorySnapshotVaultAccess) throws -> [DirectoryMovePathDelta] {
        guard let db=syncDatabase,let vid=vaultId else {throw SyncError.operationFailed("Directory MOVE delta store unavailable")}
        let dirs=Set(snapshot.entries.filter(\.isDirectory).map(\.objectId))
        let members=Set(snapshot.entries.map(\.objectId))
        var records:[DirectoryMovePathDelta]=[]
        let s=try SQLiteStatement(db:db.getHandle(),sql:"""
            SELECT a.operation_id,a.sequence,a.object_id,a.source_stable_id,a.accepted_source_path,a.current_target_path,w.generation,
                   f.intent_json,m.intent_json
            FROM sync_namespace_acceptances a JOIN sync_operations_wal w ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id
            LEFT JOIN sync_namespace_file_moves f ON f.operation_id=a.operation_id
            LEFT JOIN sync_namespace_directory_moves m ON m.operation_id=a.operation_id
            WHERE a.vault_id=? AND a.operation_type='move' AND a.state NOT IN ('confirmed','cancelled')
              AND w.object_id=a.object_id AND w.source_stable_id=a.source_stable_id AND w.target_path=a.current_target_path
              AND w.source_path=a.accepted_source_path AND (f.operation_id IS NOT NULL OR m.operation_id IS NOT NULL)
            ORDER BY a.sequence;
            """)
        s.bindText(vid,at:1)
        while true {
            let code=s.step();if code==SQLiteStatement.doneCode{break}
            guard code==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Cannot read directory pending MOVE graph")}
            let op=s.columnText(at:0),seq=s.columnInt64(at:1),object=s.columnText(at:2),stable=s.columnText(at:3),
                source=s.columnText(at:4),target=s.columnText(at:5),generation=s.columnText(at:6)
            let oldParent:String,newParent:String,oldName:String,newName:String,isDirectory:Bool,legacy:String
            if let json=s.columnOptionalText(at:7) {
                let m=try JSONDecoder().decode(SyncFileMoveAcceptance.self,from:Data(json.utf8))
                guard m.operationId==op,m.generationId==generation,m.objectId==object,m.stableId==stable,m.sourcePath==source,m.targetPath==target else {throw SyncError.operationFailed("File MOVE delta identity changed")}
                oldParent=m.oldParentId;newParent=m.newParentId;oldName=m.oldName;newName=m.newName;isDirectory=false;legacy=m.legacyItemId
            } else if let json=s.columnOptionalText(at:8) {
                let m=try JSONDecoder().decode(SyncDirectoryMoveAcceptance.self,from:Data(json.utf8)),p=m.projection
                guard m.operationId==op,m.generationId==generation,p.objectId==object,p.stableId==stable,p.sourcePath==source,p.targetPath==target else {throw SyncError.operationFailed("Directory MOVE delta identity changed")}
                oldParent=p.oldParentId;newParent=p.newParentId;oldName=p.oldName;newName=p.newName;isDirectory=true;legacy=m.legacyItemId
            } else {continue}
            guard dirs.contains(oldParent) || dirs.contains(newParent) || members.contains(object) else {continue}
            guard try queue.walOperationId(forLegacyItem:legacy)==op,
                  try vfs.resolveItemIdentifier(stable)==object else {throw SyncError.operationFailed("Directory MOVE delta lacks exact owner/link")}
            if isDirectory {
                guard let typed=vfs as? any DirectoryTimelineVaultAccess,
                      try typed.canonicalDirectoryEntryPath(name:oldName,parentId:oldParent)==source,
                      try typed.canonicalDirectoryEntryPath(name:newName,parentId:newParent)==target else {throw SyncError.operationFailed("Directory MOVE delta path changed")}
            } else {
                guard try vfs.recoveryUploadTarget(name:oldName,parentId:oldParent)==source,
                      try vfs.recoveryUploadTarget(name:newName,parentId:newParent)==target else {throw SyncError.operationFailed("File MOVE delta path changed")}
            }
            records.append(DirectoryMovePathDelta(operationId:op,generationId:generation,sequence:seq,objectId:object,stableId:stable,
                isDirectory:isDirectory,oldParentId:oldParent,newParentId:newParent,sourcePath:source,targetPath:target))
        }
        return records
    }

    func directoryMoveExtraPaths(snapshot:AcceptedDirectoryDeleteSnapshot,deltas:[DirectoryMovePathDelta]) -> [String:Set<String>] {
        let dirs=Set(snapshot.entries.filter(\.isDirectory).map(\.objectId))
        func physicalEntry(_ path:String,directory:Bool)->String { directory ? path : (Self.shortenedFileWrapper(path) ?? path) }
        var existing:[String:Set<String>]=[:],extra:[String:Set<String>]=[:]
        for e in snapshot.children {existing[e.parentId,default:[]].insert(physicalEntry(e.entryPath,directory:e.isDirectory))}
        for d in deltas {
            for (parent,path) in [(d.oldParentId,d.sourcePath),(d.newParentId,d.targetPath)] where dirs.contains(parent) {
                let physical=physicalEntry(path,directory:d.isDirectory)
                if existing[parent]?.contains(physical) != true {extra[parent,default:[]].insert(physical)}
            }
        }
        return extra
    }

    func confirmDirectoryMoveDeltas(_ m:SyncDirectoryDeleteAcceptance) throws {
        guard let db=syncDatabase else{throw SyncError.operationFailed("Directory MOVE delta proof store unavailable")}
        for d in m.moveDeltas ?? [] {
            let s=try SQLiteStatement(db:db.getHandle(),sql:"""
                SELECT state,confirmed_etag FROM sync_namespace_acceptances
                WHERE operation_id=? AND vault_id=? AND object_id=? AND source_stable_id=?
                  AND sequence=? AND accepted_source_path=? AND current_target_path=? AND operation_type='move';
                """)
            s.bindText(d.operationId,at:1);s.bindText(m.snapshot.vaultId,at:2);s.bindText(d.objectId,at:3);s.bindText(d.stableId,at:4)
            s.bindInt64(d.sequence,at:5);s.bindText(d.sourcePath,at:6);s.bindText(d.targetPath,at:7)
            guard s.step()==SQLiteStatement.rowCode,s.columnText(at:0)=="confirmed",ContentRevision.canonicalStrongETag(s.columnOptionalText(at:1)) != nil else {
                throw StorageError.indeterminateMutation("Directory root waits for exact MOVE-out/in receipt")
            }
            if d.isDirectory {
                let q=try SQLiteStatement(db:db.getHandle(),sql:"SELECT receipt_json FROM sync_namespace_directory_moves WHERE operation_id=? AND generation_id=? AND vault_id=? AND object_id=? AND stable_id=? AND source_path=? AND target_path=?;")
                q.bindText(d.operationId,at:1);q.bindText(d.generationId,at:2);q.bindText(m.snapshot.vaultId,at:3);q.bindText(d.objectId,at:4)
                q.bindText(d.stableId,at:5);q.bindText(d.sourcePath,at:6);q.bindText(d.targetPath,at:7)
                guard q.step()==SQLiteStatement.rowCode,let json=q.columnOptionalText(at:0) else {throw StorageError.indeterminateMutation("Directory MOVE delta lacks physical receipt")}
                let proof=try JSONDecoder().decode(DirectoryCreationPhysicalReceipt.self,from:Data(json.utf8))
                guard proof.directoryId==d.objectId,proof.entryPath==d.targetPath,proof.parentId==d.newParentId else {throw SyncError.operationFailed("Directory MOVE delta receipt identity changed")}
            }
        }
    }

    func directoryDeletionMovePermit(item:SyncQueueItem) throws -> DirectoryNamespaceMovePermit? {
        guard case .move(let object,let source,let target)=item.operation,let stable=item.sourceStableId,!stable.isEmpty,
              let db=syncDatabase,let vid=vaultId else{return nil}
        let operation=try queue.walOperationId(forLegacyItem:item.id) ?? item.id
        let s=try SQLiteStatement(db:db.getHandle(),sql:"SELECT p.intent_json FROM sync_directory_delete_plans p JOIN sync_namespace_acceptances a ON a.operation_id=p.operation_id WHERE p.vault_id=? AND a.state NOT IN ('confirmed','cancelled');")
        s.bindText(vid,at:1)
        var permit:DirectoryNamespaceMovePermit?
        while true {
            let code=s.step();if code==SQLiteStatement.doneCode{break}
            guard code==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Cannot inspect directory root MOVE permit")}
            let plan=try JSONDecoder().decode(SyncDirectoryDeleteAcceptance.self,from:Data(s.columnText(at:0).utf8))
            guard let d=plan.moveDeltas?.first(where:{$0.operationId==operation && $0.objectId==object && $0.stableId==stable && $0.sourcePath==source && $0.targetPath==target}) else {continue}
            let edge=try SQLiteStatement(db:db.getHandle(),sql:"SELECT 1 FROM sync_namespace_acceptance_dependencies d JOIN sync_namespace_acceptances a ON a.sequence=d.sequence WHERE a.operation_id=? AND d.predecessor_sequence=?;")
            edge.bindText(plan.operationId,at:1);edge.bindInt64(d.sequence,at:2)
            guard edge.step()==SQLiteStatement.rowCode,permit==nil else {throw SyncError.operationFailed("Directory root MOVE permission ambiguous")}
            let exact=try SQLiteStatement(db:db.getHandle(),sql:"SELECT 1 FROM sync_operations_wal WHERE operation_id=? AND vault_id=? AND generation=? AND object_id=? AND source_stable_id=? AND source_path=? AND target_path=? AND operation_type='move';")
            exact.bindText(d.operationId,at:1);exact.bindText(vid,at:2);exact.bindText(d.generationId,at:3)
            exact.bindText(d.objectId,at:4);exact.bindText(d.stableId,at:5);exact.bindText(d.sourcePath,at:6);exact.bindText(d.targetPath,at:7)
            guard exact.step()==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Directory root MOVE permit generation changed")}
            permit=DirectoryNamespaceMovePermit(snapshot:plan.snapshot,acceptanceToken:plan.acceptanceId,deleteOperationId:plan.operationId,
                moveOperationId:d.operationId,generationId:d.generationId,objectId:d.objectId,stableId:d.stableId,sourcePath:d.sourcePath,
                targetPath:d.targetPath,oldParentId:d.oldParentId,newParentId:d.newParentId)
        }
        return permit
    }
}
