import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

extension SyncService {
    func directoryExcludedPriorDelete(objectId:String,stableId:String,parentId:String,name:String,remotePath:String,isDirectory:Bool) throws -> AcceptedDirectoryExcludedOwner? {
        guard let db=syncDatabase,let vid=vaultId else {throw SyncError.operationFailed("Prior delete authority unavailable")}
        var result:[AcceptedDirectoryExcludedOwner]=[]
        func append(op:String,generation:String,token:String,rootId:String,rootStable:String,rootPath:String) throws {
            let a=try SQLiteStatement(db:db.getHandle(),sql:"SELECT a.sequence,a.state,w.generation,w.operation_id FROM sync_namespace_acceptances a LEFT JOIN sync_operations_wal w ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id WHERE a.operation_id=? AND a.vault_id=? AND a.object_id=? AND a.source_stable_id=? AND a.current_target_path=? AND a.operation_type='delete' AND a.state IN ('committed','sending','confirmed') AND (w.operation_id IS NULL OR (w.object_id=a.object_id AND w.source_stable_id=a.source_stable_id AND w.target_path=a.current_target_path AND w.operation_type='delete'));")
            a.bindText(op,at:1);a.bindText(vid,at:2);a.bindText(rootId,at:3);a.bindText(rootStable,at:4);a.bindText(rootPath,at:5)
            guard a.step()==SQLiteStatement.rowCode,
                  (a.columnOptionalText(at:3)==nil ? a.columnText(at:1)=="confirmed" : a.columnOptionalText(at:2)==generation) else {
                throw SyncError.operationFailed("Prior delete exact authority unavailable")
            }
            result.append(.init(objectId:objectId,stableId:stableId,parentId:parentId,name:name,entryPath:remotePath,isDirectory:isDirectory,
                priorDeleteOperationId:op,priorDeleteGenerationId:generation,priorDeleteSequence:a.columnInt64(at:0),
                priorDeleteToken:token,priorDeleteRootId:rootId,priorDeleteRootStableId:rootStable,priorDeleteRootPath:rootPath))
        }
        if !isDirectory {
            let q=try SQLiteStatement(db:db.getHandle(),sql:"SELECT intent_json FROM sync_namespace_file_deletions WHERE vault_id=? AND object_id=? AND stable_id=? AND target_path=?;")
            q.bindText(vid,at:1);q.bindText(objectId,at:2);q.bindText(stableId,at:3);q.bindText(remotePath,at:4)
            let c=q.step()
            if c==SQLiteStatement.rowCode {
                let m=try JSONDecoder().decode(SyncFileDeleteAcceptance.self,from:Data(q.columnText(at:0).utf8))
                guard m.vaultId==vid,m.objectId==objectId,m.stableId==stableId,m.parentId==parentId,m.name==name,m.targetPath==remotePath else {throw SyncError.operationFailed("Prior file delete identity mismatch")}
                try append(op:m.operationId,generation:m.generationId,token:m.acceptanceId,rootId:objectId,rootStable:stableId,rootPath:remotePath)
            } else if c != SQLiteStatement.doneCode {throw SyncError.operationFailed("Cannot read prior file delete")}
        }
        let q=try SQLiteStatement(db:db.getHandle(),sql:"SELECT p.intent_json FROM sync_directory_delete_plans p JOIN sync_directory_delete_entries e ON e.operation_id=p.operation_id WHERE p.vault_id=? AND e.object_id=? AND e.stable_id=?;")
        q.bindText(vid,at:1);q.bindText(objectId,at:2);q.bindText(stableId,at:3)
        while true {
            let c=q.step();if c==SQLiteStatement.doneCode{break}
            guard c==SQLiteStatement.rowCode else{throw SyncError.operationFailed("Cannot read prior directory delete")}
            let m=try JSONDecoder().decode(SyncDirectoryDeleteAcceptance.self,from:Data(q.columnText(at:0).utf8))
            guard let e=m.snapshot.entries.first(where:{$0.objectId==objectId && $0.stableId==stableId}),
                e.parentId==parentId,e.name==name,e.entryPath==remotePath,e.isDirectory==isDirectory else {throw SyncError.operationFailed("Prior directory member identity mismatch")}
            try append(op:m.operationId,generation:m.generationId,token:m.acceptanceId,rootId:m.snapshot.root.objectId,rootStable:m.snapshot.root.stableId,rootPath:m.snapshot.root.entryPath)
        }
        guard result.count<=1 else {throw SyncError.operationFailed("Ambiguous prior deletion owner")}
        return result.first
    }

    func validateDirectoryExcludedOwners(_ snapshot:AcceptedDirectoryDeleteSnapshot, requireConfirmed:Bool) throws {
        guard let db=syncDatabase else {throw SyncError.operationFailed("Prior delete authority unavailable")}
        for e in snapshot.excludedOwners ?? [] {
            guard try directoryExcludedPriorDelete(objectId:e.objectId,stableId:e.stableId,parentId:e.parentId,name:e.name,remotePath:e.entryPath,isDirectory:e.isDirectory)==e else {
                throw SyncError.operationFailed("Excluded owner lacks exact prior delete proof")
            }
            if requireConfirmed {
                let s=try SQLiteStatement(db:db.getHandle(),sql:"SELECT state FROM sync_namespace_acceptances WHERE operation_id=? AND vault_id=? AND sequence=?;")
                s.bindText(e.priorDeleteOperationId,at:1);s.bindText(snapshot.vaultId,at:2);s.bindInt64(e.priorDeleteSequence,at:3)
                guard s.step()==SQLiteStatement.rowCode,s.columnText(at:0)=="confirmed",
                      try metadataStore.getMetadataPersistent(fileId:e.objectId)==nil else {
                    throw StorageError.indeterminateMutation("Excluded owner awaits exact prior delete retirement")
                }
            }
        }
    }

    func directoryExcludedExtraPaths(snapshot:AcceptedDirectoryDeleteSnapshot)->[String:Set<String>] {
        let dirs=Set(snapshot.entries.filter(\.isDirectory).map(\.objectId))
        func physical(_ path:String,_ directory:Bool)->String {directory ? path : (Self.shortenedFileWrapper(path) ?? path)}
        var existing:[String:Set<String>]=[:],extra:[String:Set<String>]=[:]
        for e in snapshot.children {existing[e.parentId,default:[]].insert(physical(e.entryPath,e.isDirectory))}
        for e in snapshot.excludedOwners ?? [] where dirs.contains(e.parentId) {
            let path=physical(e.entryPath,e.isDirectory)
            if existing[e.parentId]?.contains(path) != true {extra[e.parentId,default:[]].insert(path)}
        }
        return extra
    }
}
