import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

public struct CreatedDirectoryAcceptance {
    public let metadata: FileMetadata
    public let generationId: String
    public let operationId: String
    public let legacyItemId: String
    public let sourceStableId: String
}

extension SyncService {
    private func directoryCreateResult(_ m: SyncDirectoryCreateAcceptance) -> CreatedDirectoryAcceptance {
        CreatedDirectoryAcceptance(metadata: m.metadata,generationId:m.generationId,operationId:m.operationId,
                                   legacyItemId:m.legacyItemId,sourceStableId:m.stableId)
    }

    func directoryCreateIntent(objectId:String) throws -> SyncDirectoryCreateAcceptance? {
        guard let db=syncDatabase,let vaultId else { return nil }
        let s=try SQLiteStatement(db:db.getHandle(),sql:"SELECT intent_json FROM sync_namespace_directory_creates WHERE vault_id=? AND object_id=?;")
        s.bindText(vaultId,at:1);s.bindText(objectId,at:2)
        let code=s.step();if code==SQLiteStatement.doneCode{return nil}
        guard code==SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect directory create intent") }
        return try JSONDecoder().decode(SyncDirectoryCreateAcceptance.self,from:Data(s.columnText(at:0).utf8))
    }

    /// The last unresolved same-slot operation must be an exact accepted old
    /// root delete. Every older unresolved slot operation must belong to its
    /// explicit dependency ancestry; no wall-time/path-only ownership inference.
    private func priorDirectoryDelete(target:String,newID:String) throws -> SyncDirectoryDeleteAcceptance? {
        guard let db=syncDatabase,let vaultId else { throw SyncError.operationFailed("Directory namespace authority unavailable") }
        let h=try db.getHandle()
        let s=try SQLiteStatement(db:h,sql:"""
            SELECT operation_id,sequence FROM sync_namespace_acceptances
            WHERE vault_id=? AND (current_target_path=? OR accepted_source_path=?)
              AND state NOT IN ('confirmed','cancelled') ORDER BY sequence DESC;
            """)
        s.bindText(vaultId,at:1);s.bindText(target,at:2);s.bindText(target,at:3)
        let code=s.step();if code==SQLiteStatement.doneCode{return nil}
        guard code==SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect directory slot predecessors") }
        let operation=s.columnText(at:0),sequence=s.columnInt64(at:1)
        let p=try SQLiteStatement(db:h,sql:"SELECT intent_json FROM sync_directory_delete_plans WHERE operation_id=? AND vault_id=?;")
        p.bindText(operation,at:1);p.bindText(vaultId,at:2)
        guard p.step()==SQLiteStatement.rowCode else { throw SyncError.operationFailed("Directory slot owned by non-delete mutation") }
        let old=try JSONDecoder().decode(SyncDirectoryDeleteAcceptance.self,from:Data(p.columnText(at:0).utf8))
        guard old.snapshot.root.objectId != newID,old.snapshot.root.entryPath==target else { throw SyncError.operationFailed("Directory create must not reuse old root UUID") }
        while true {
            let next=s.step();if next==SQLiteStatement.doneCode{break}
            guard next==SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect prior directory slot operation") }
            let lineage=try SQLiteStatement(db:h,sql:"""
                WITH RECURSIVE ancestors(sequence) AS (
                    SELECT predecessor_sequence FROM sync_namespace_acceptance_dependencies WHERE sequence=?
                    UNION SELECT d.predecessor_sequence FROM sync_namespace_acceptance_dependencies d JOIN ancestors a ON d.sequence=a.sequence
                ) SELECT 1 FROM ancestors WHERE sequence=? LIMIT 1;
                """)
            lineage.bindInt64(sequence,at:1);lineage.bindInt64(s.columnInt64(at:1),at:2)
            guard lineage.step()==SQLiteStatement.rowCode else { throw SyncError.operationFailed("Unrelated unresolved operation owns directory slot") }
        }
        return old
    }

    func acceptCreatedDirectory(directoryId:String,parentId:String,name:String,remotePath:String) throws -> CreatedDirectoryAcceptance {
        try Task.checkCancellation()
        guard FileSlotTimelineFeature.isEnabled(forVaultId: vaultId, qualifiedEncryptedStorage: productionQualifiedEncryptedAdmission),UUID(uuidString:directoryId) != nil,!name.isEmpty,
              let vaultId,let vfs=activeVFS as? any DirectoryTimelineVaultAccess,vfs.vaultId==vaultId,vfs.isEncrypted,
              try vfs.canonicalDirectoryEntryPath(name:name,parentId:parentId)==remotePath else {
            throw SyncError.operationFailed("Directory create requires exact encrypted namespace")
        }
        return try withJournalCommit {
            if let existing=try directoryCreateIntent(objectId:directoryId) {
                guard existing.name==name,existing.parentId==parentId,existing.targetPath==remotePath,
                      try vfs.resolveItemIdentifier(existing.stableId)==directoryId else { throw SyncError.operationFailed("Directory create retry identity changed") }
                return directoryCreateResult(existing)
            }
            guard try metadataStore.getMetadataPersistent(fileId:directoryId)==nil,
                  try queue.itemsForFilesPersistent(fileIds:[directoryId],excludeId:"").isEmpty,
                  try !vfs.hasIndependentItemKey(directoryId) else { throw SyncError.operationFailed("Directory UUID already belongs to another owner") }
            let previous=try directorySlotPredecessor(target:remotePath,newID:directoryId,creating:true)
            let m=SyncDirectoryCreateAcceptance(acceptanceId:UUID().uuidString,operationId:UUID().uuidString,
                generationId:UUID().uuidString,legacyItemId:UUID().uuidString,vaultId:vaultId,objectId:directoryId,
                stableId:"fp_\(UUID().uuidString)",parentId:parentId,name:name,targetPath:remotePath,
                priorDeleteOperationId:previous?.operationId,priorDeleteToken:previous?.deleteToken,priorMoveToken:previous?.moveToken,createdAt:Date())
            try queue.persistCommitEntry(SyncCommitEntry(id:m.journalId,kind:.directoryCreateAcceptance,directoryCreateAcceptance:m))
            try replayDirectoryCreateAcceptance(m,vfs:vfs)
            return directoryCreateResult(m)
        }
    }

    func replayDirectoryCreateAcceptance(_ m:SyncDirectoryCreateAcceptance,vfs:any SyncVaultAccess) throws {
        guard let typed=vfs as? any DirectoryTimelineVaultAccess,let db=syncDatabase,vaultId==m.vaultId,
              typed.vaultId==m.vaultId,typed.isEncrypted,UUID(uuidString:m.objectId) != nil,
              try typed.canonicalDirectoryEntryPath(name:m.name,parentId:m.parentId)==m.targetPath else {
            throw SyncError.operationFailed("Directory create awaits original identity provider")
        }
        guard try typed.registerDirectoryCreateAcceptance(metadata:m.metadata,expectedStableId:m.stableId,
            acceptanceToken:m.acceptanceId,priorDeleteToken:m.priorDeleteToken,priorMoveToken:m.priorMoveToken)==m.stableId else {
            throw SyncError.operationFailed("Directory create stable identity changed")
        }
        try SyncGenerationCommitter(syncDatabase:db,vaultId:m.vaultId).prepareDirectoryCreateAcceptance(m)
        if let metadata=try metadataStore.getMetadataPersistent(fileId:m.objectId) {
            guard metadata.isDirectory,metadata.name==m.name,metadata.parentId==m.parentId,
                  metadata.remotePath==m.targetPath,metadata.syncStatus == .pendingUpload else { throw SyncError.operationFailed("Directory create metadata belongs to another owner") }
        } else { try metadataStore.updateMetadataPersistent(m.metadata) }
        let operation=SyncOperation.encryptedCreateDirectory(directoryId:m.objectId,name:m.name,parentId:m.parentId,remotePath:m.targetPath,vaultId:m.vaultId)
        let item=SyncQueueItem(id:m.legacyItemId,operation:operation,createdAt:m.createdAt,vaultId:m.vaultId,sourceStableId:m.stableId)
        try queue.conn.withTransaction {
            if let row=try queue.itemsForFilesPersistent(fileIds:[m.objectId],excludeId:"").first(where:{$0.id==m.legacyItemId}) {
                guard row.sourceStableId==m.stableId,row.startedAt==nil,row.operation.remotePath==m.targetPath,
                      try queue.walOperationId(forLegacyItem:row.id)==m.operationId else { throw SyncError.operationFailed("Directory create mirror identity changed") }
            } else { try queue.insertAcceptedItem(item,explicitWALOperationId:m.operationId) }
        }
        try SyncGenerationCommitter(syncDatabase:db,vaultId:m.vaultId).activateDirectoryCreateAcceptance(m)
        try queue.conn.withTransaction {
            try queue.removeCommitEntry(id:m.journalId);try queue.removeRelocationGate(relocationId:m.acceptanceId)
        }
    }

    func acceptedDirectoryCreate(item:SyncQueueItem) throws -> SyncDirectoryCreateAcceptance? {
        guard let db=syncDatabase,let vaultId else { return nil }
        let s=try SQLiteStatement(db:db.getHandle(),sql:"SELECT intent_json FROM sync_namespace_directory_creates WHERE vault_id=? AND (operation_id=? OR legacy_item_id=?);")
        s.bindText(vaultId,at:1);s.bindText(item.id,at:2);s.bindText(item.id,at:3)
        let code=s.step();if code==SQLiteStatement.doneCode{return nil}
        guard code==SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect directory create authority") }
        let m=try JSONDecoder().decode(SyncDirectoryCreateAcceptance.self,from:Data(s.columnText(at:0).utf8))
        guard case .encryptedCreateDirectory(let id,let name,let parent,let path,let vid)=item.operation,
              id==m.objectId,name==m.name,parent==m.parentId,path==m.targetPath,vid==m.vaultId,item.sourceStableId==m.stableId else {
            throw SyncError.operationFailed("Directory create authority identity mismatch")
        }
        return m
    }

    func legacyDirectoryCreateWALTwin(for item:SyncQueueItem) throws -> SyncWALCompletion? {
        guard let m=try acceptedDirectoryCreate(item:item),let db=syncDatabase else { return nil }
        guard try queue.walOperationId(forLegacyItem:item.id)==m.operationId else { throw SyncError.operationFailed("Directory create WAL link changed") }
        let s=try SQLiteStatement(db:db.getHandle(),sql:"SELECT 1 FROM sync_operations_wal WHERE operation_id=? AND vault_id=? AND generation=? AND object_id=? AND source_stable_id=? AND target_path=? AND operation_type='createDir' AND phase IN ('committed','sending');")
        s.bindText(m.operationId,at:1);s.bindText(m.vaultId,at:2);s.bindText(m.generationId,at:3);s.bindText(m.objectId,at:4);s.bindText(m.stableId,at:5);s.bindText(m.targetPath,at:6)
        guard s.step()==SQLiteStatement.rowCode else { throw SyncError.operationFailed("Directory create WAL twin changed") }
        return SyncWALCompletion(operationId:m.operationId,objectId:m.objectId,generationId:m.generationId,operationType:"createDir")
    }

    func persistDirectoryCreationReceipt(_ m:SyncDirectoryCreateAcceptance,proof:DirectoryCreationPhysicalReceipt,wal:SyncWALCompletion?) throws {
        guard let db=syncDatabase,let vfs=activeVFS, vfs.vaultId==m.vaultId,
              wal?.operationId==m.operationId,wal?.generationId==m.generationId,wal?.objectId==m.objectId,
              try hasExactFinishedDirectoryCreation(m,receipt:proof),
              proof.directoryId==m.objectId,proof.name==m.name,proof.parentId==m.parentId,proof.entryPath==m.targetPath,
              try vfs.encryptedDirectoryContentPath(directoryId:m.objectId)==proof.contentDirectoryPath,
              ContentRevision.canonicalStrongETag(proof.pointerETag)==proof.pointerETag,
              ContentRevision.canonicalStrongETag(proof.backupETag)==proof.backupETag,
              (m.targetPath.hasSuffix(".c9s") ? proof.nameETag != nil && ContentRevision.canonicalStrongETag(proof.nameETag)==proof.nameETag : proof.nameETag==nil) else {
            throw SyncError.operationFailed("Directory creation receipt lacks exact physical identity")
        }
        try db.withTransaction {
            let h=try db.getHandle()
            let s=try SQLiteStatement(db:h,sql:"SELECT receipt_json FROM sync_namespace_directory_creates WHERE operation_id=? AND generation_id=? AND object_id=? AND stable_id=? AND vault_id=?;")
            s.bindText(m.operationId,at:1);s.bindText(m.generationId,at:2);s.bindText(m.objectId,at:3);s.bindText(m.stableId,at:4);s.bindText(m.vaultId,at:5)
            guard s.step()==SQLiteStatement.rowCode else { throw SyncError.operationFailed("Directory create receipt owner missing") }
            if let existing=s.columnOptionalText(at:0) {
                guard try JSONDecoder().decode(DirectoryCreationPhysicalReceipt.self,from:Data(existing.utf8))==proof else {
                    throw SyncError.operationFailed("Conflicting physical mkdir receipt")
                }
                return
            }
            let u=try SQLiteStatement(db:h,sql:"UPDATE sync_namespace_directory_creates SET receipt_json=? WHERE operation_id=? AND generation_id=? AND stable_id=? AND receipt_json IS NULL;")
            u.bindText(String(decoding:try JSONEncoder().encode(proof),as:UTF8.self),at:1);u.bindText(m.operationId,at:2);u.bindText(m.generationId,at:3);u.bindText(m.stableId,at:4)
            guard u.step()==SQLiteStatement.doneCode,SQLiteConnection.changesCount(on:h)==1 else { throw SyncError.operationFailed("Cannot persist exact mkdir receipt") }
        }
    }
}
