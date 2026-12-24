import Foundation
import CloudDriveContracts
import CloudDrivePersistence

extension SyncService {
    /// The older direct provider path cancels only an exact never-dispatched
    /// predecessor. A queued retry is not proof of a harmless local-only task.
    /// After WAL acceptance, linked rows must actually have transitioned to
    /// the verified cancellation authority before their local owners are retired.
    func verifyLegacyDeleteCancellation(items:[SyncQueueItem],afterCommit:Bool) throws -> Bool {
        var hasLinked=false
        let encoder=JSONEncoder();encoder.outputFormatting=[.sortedKeys]
        for accepted in items {
            switch accepted.operation {
            case .upload,.encryptedUpload,.createDirectory,.encryptedCreateDirectory:break
            default:throw SyncError.operationFailed("Independent mutation is not a cancellable delete predecessor")
            }
            guard let item=try queue.itemsForFilesPersistent(fileIds:[accepted.operation.fileId],excludeId:"").first(where:{$0.id==accepted.id}),
                  item.sourceStableId==accepted.sourceStableId,item.vaultId==accepted.vaultId,
                  try encoder.encode(item.operation)==encoder.encode(accepted.operation),
                  item.startedAt==nil,item.retryCount==0,item.lastError==nil,item.blockedByConflict != true,
                  item.isAuthFailure != true,item.isPermanentFailure != true,
                  try !queue.hasProtectedCompletion(operationId:item.id) else {
                throw SyncError.operationFailed("Delete predecessor is attempted, unknown, or no longer exact")
            }
            guard let linked=try queue.walOperationId(forLegacyItem:item.id) else {
                // A legacy-only pristine row can be cancelled. An independent
                // unresolved WAL owner of the same object cannot be guessed
                // to be its counterpart or silently deleted alongside it.
                if let db=syncDatabase,let vid=vaultId {
                    let s=try SQLiteStatement(db:db.getHandle(),sql:"""
                        SELECT 1 FROM sync_operations_wal w WHERE w.vault_id=? AND
                          (w.object_id=? OR (? IS NOT NULL AND w.source_stable_id=?))
                          AND w.phase<>'succeeded'
                          AND (w.phase<>'cancelled' OR EXISTS(SELECT 1 FROM sync_namespace_acceptances a WHERE a.operation_id=w.operation_id AND a.vault_id=w.vault_id AND a.state NOT IN ('confirmed','cancelled')))
                          AND NOT (w.phase='failed' AND w.last_error_code='superseded-by-delete' AND w.retry_count=0
                            AND EXISTS(SELECT 1 FROM sync_namespace_acceptances a WHERE a.operation_id=w.operation_id AND a.vault_id=w.vault_id
                              AND a.object_id=w.object_id AND a.source_stable_id IS w.source_stable_id AND a.current_target_path=w.target_path
                              AND a.state='cancelled' AND a.attempted=0))
                          AND w.operation_type<>'delete' LIMIT 1;
                        """)
                    s.bindText(vid,at:1);s.bindText(item.operation.fileId,at:2)
                    s.bindOptionalText(item.sourceStableId,at:3);s.bindOptionalText(item.sourceStableId,at:4)
                    guard s.step()==SQLiteStatement.doneCode else {throw SyncError.operationFailed("Unlinked WAL predecessor awaits exact receipt")}
                }
                continue
            }
            hasLinked=true
            guard let db=syncDatabase,let vid=vaultId,try !queue.hasProtectedCompletion(operationId:linked) else {
                throw SyncError.operationFailed("Linked delete predecessor authority or completion unavailable")
            }
            let target:String
            if case .encryptedUpload(_,let name,let parent,_,_)=item.operation {
                guard let vfs=activeVFS, let path=try vfs.recoveryUploadTarget(name:name,parentId:parent) else {
                    throw SyncError.operationFailed("Cannot prove encrypted predecessor target before cancellation")
                }
                target=path
            } else {
                guard let path=item.operation.remotePath else{throw SyncError.operationFailed("Missing delete predecessor target")}
                target=path
            }
            let condition:String
            if afterCommit {
                condition="""
                w.phase='failed' AND w.last_error_code='superseded-by-delete' AND a.state='cancelled'
                AND EXISTS (SELECT 1 FROM sync_tombstones t JOIN sync_items i ON i.vault_id=t.vault_id AND i.object_id=t.object_id AND i.remote_path=t.remote_path
                    WHERE t.vault_id=w.vault_id AND t.object_id=w.object_id AND t.remote_path=w.target_path AND i.sync_status IN ('pendingDelete','deleted'))
                """
            } else {
                condition="w.phase IN ('prepared','committed') AND a.state IN ('prepared','committed')"
            }
            let s=try SQLiteStatement(db:db.getHandle(),sql:"""
                SELECT 1 FROM sync_operations_wal w JOIN sync_namespace_acceptances a ON a.operation_id=w.operation_id AND a.vault_id=w.vault_id
                WHERE w.operation_id=? AND w.vault_id=? AND w.object_id=? AND w.source_stable_id IS ? AND w.target_path=?
                  AND a.object_id=w.object_id AND a.source_stable_id IS w.source_stable_id AND a.current_target_path=w.target_path
                  AND a.attempted=0 AND w.retry_count=0 AND w.operation_type IN ('createFile','modifyContent','createDir')
                  AND (\(condition));
                """)
            s.bindText(linked,at:1);s.bindText(vid,at:2);s.bindText(item.operation.fileId,at:3)
            s.bindOptionalText(item.sourceStableId,at:4);s.bindText(target,at:5)
            guard s.step()==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Linked delete predecessor has no exact never-dispatched cancellation proof")}
        }
        return hasLinked
    }
}
