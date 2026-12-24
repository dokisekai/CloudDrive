import Foundation
import CloudDriveContracts
import CloudDrivePersistence

/// Exact predecessor permit for a locally vacant managed slot. A locally
/// hidden name is not proof of a remotely absent object. Durable edges and
/// confirmed release receipts are required before any remote MOVE.
struct FileMoveTargetAuthority {
    let db: SQLiteConnection
    let vaultId: String

    private func authority(_ operationId:String, kind:String, hidden:ManagedFileSlotHiddenOwnerProof? = nil) throws -> (SyncFileMoveTargetRelease,String) {
        let h=try db.getHandle()
        let a=try SQLiteStatement(db:h,sql:"SELECT sequence,state,object_id,source_stable_id,operation_type,accepted_target_path,accepted_source_path,current_target_path,legacy_item_id FROM sync_namespace_acceptances WHERE vault_id=? AND operation_id=?;")
        a.bindText(vaultId,at:1);a.bindText(operationId,at:2)
        guard a.step()==SQLiteStatement.rowCode else{throw SyncError.operationFailed("Missing exact MOVE target release authority")}
        let sequence=a.columnInt64(at:0), state=a.columnText(at:1), object=a.columnText(at:2), stable=a.columnText(at:3)
        let acceptedTarget=a.columnText(at:5), acceptedSource=a.columnOptionalText(at:6), currentTarget=a.columnText(at:7)
        guard !stable.isEmpty,state != "cancelled" else{throw SyncError.operationFailed("MOVE target predecessor was cancelled or lacks identity")}
        let release:SyncFileMoveTargetRelease
        let intentTarget:String
        let intentSource:String?
        switch kind {
        case "delete":
            guard a.columnText(at:4)=="delete",acceptedTarget==currentTarget,let hidden,
                  hidden.objectId==object,hidden.stableId==stable,hidden.canonicalRemotePath==acceptedTarget else {
                throw SyncError.operationFailed("Hidden MOVE target deletion owner differs")
            }
            let q=try SQLiteStatement(db:h,sql:"SELECT intent_json FROM sync_namespace_file_deletions WHERE vault_id=? AND operation_id=? AND acceptance_id=? AND object_id=? AND stable_id=? AND target_path=?;")
            q.bindText(vaultId,at:1);q.bindText(operationId,at:2);q.bindText(hidden.acceptedDeleteToken,at:3);q.bindText(object,at:4);q.bindText(stable,at:5);q.bindText(acceptedTarget,at:6)
            guard q.step()==SQLiteStatement.rowCode else{throw SyncError.operationFailed("Hidden MOVE target deletion token not accepted")}
            let intent=try JSONDecoder().decode(SyncFileDeleteAcceptance.self,from:Data(q.columnText(at:0).utf8))
            guard intent.vaultId==vaultId,intent.operationId==operationId,intent.acceptanceId==hidden.acceptedDeleteToken,
                  intent.objectId==object,intent.stableId==stable,intent.targetPath==acceptedTarget else{throw SyncError.operationFailed("MOVE target deletion intent identity differs")}
            release = .init(kind:kind,operationId:operationId,generationId:intent.generationId,sequence:sequence,legacyItemId:intent.legacyItemId,
                objectId:object,stableId:stable,acceptanceId:intent.acceptanceId,releasedPath:acceptedTarget,hiddenOwner:hidden)
            intentTarget=intent.targetPath;intentSource=nil
        case "moveOut":
            guard hidden==nil,a.columnText(at:4)=="move",let acceptedSource,
                  acceptedSource != currentTarget,acceptedTarget==currentTarget else{throw SyncError.operationFailed("MOVE target release is not an exact move-out")}
            let q=try SQLiteStatement(db:h,sql:"SELECT intent_json FROM sync_namespace_file_moves WHERE vault_id=? AND operation_id=? AND object_id=? AND stable_id=? AND source_path=? AND target_path=?;")
            q.bindText(vaultId,at:1);q.bindText(operationId,at:2);q.bindText(object,at:3);q.bindText(stable,at:4);q.bindText(acceptedSource,at:5);q.bindText(currentTarget,at:6)
            guard q.step()==SQLiteStatement.rowCode else{throw SyncError.operationFailed("MOVE target release lacks exact file move-out intent")}
            let intent=try JSONDecoder().decode(SyncFileMoveAcceptance.self,from:Data(q.columnText(at:0).utf8))
            guard intent.vaultId==vaultId,intent.operationId==operationId,intent.objectId==object,intent.stableId==stable,
                  intent.sourcePath==acceptedSource,intent.targetPath==currentTarget else{throw SyncError.operationFailed("MOVE target move-out intent identity differs")}
            release = .init(kind:kind,operationId:operationId,generationId:intent.generationId,sequence:sequence,legacyItemId:intent.legacyItemId,
                objectId:object,stableId:stable,acceptanceId:intent.acceptanceId,releasedPath:acceptedSource,hiddenOwner:nil)
            intentTarget=intent.targetPath;intentSource=intent.sourcePath
        default: throw SyncError.operationFailed("Unsupported MOVE target predecessor kind")
        }
        if let mirror=a.columnOptionalText(at:8),mirror != release.legacyItemId {throw SyncError.operationFailed("MOVE target predecessor legacy link changed")}
        if state != "confirmed" {
            // An active authority row must still own its exact accepted WAL
            // generation. Never use a historical path-only match.
            let q=try SQLiteStatement(db:h,sql:"SELECT 1 FROM sync_operations_wal WHERE vault_id=? AND operation_id=? AND generation=? AND object_id=? AND source_stable_id=? AND operation_type=? AND target_path=? AND source_path IS ?;")
            q.bindText(vaultId,at:1);q.bindText(operationId,at:2);q.bindText(release.generationId,at:3);q.bindText(object,at:4)
            q.bindText(stable,at:5);q.bindText(kind=="delete" ? "delete":"move",at:6);q.bindText(intentTarget,at:7);q.bindOptionalText(intentSource,at:8)
            guard q.step()==SQLiteStatement.rowCode else{throw SyncError.operationFailed("MOVE target predecessor generation unavailable")}
        }
        return (release,state)
    }

    private func covers(_ predecessor:Int64, conflict:Int64)throws->Bool {
        let q=try SQLiteStatement(db:db.getHandle(),sql:"""
            WITH RECURSIVE ancestors(sequence) AS (
                SELECT ? UNION SELECT d.predecessor_sequence FROM sync_namespace_acceptance_dependencies d JOIN ancestors a ON d.sequence=a.sequence
            ) SELECT 1 FROM ancestors JOIN sync_namespace_acceptances a USING(sequence) WHERE a.vault_id=? AND a.sequence=? LIMIT 1;
            """)
        q.bindInt64(predecessor,at:1);q.bindText(vaultId,at:2);q.bindInt64(conflict,at:3)
        let rc=q.step();guard rc==SQLiteStatement.rowCode || rc==SQLiteStatement.doneCode else{throw SyncError.operationFailed("Cannot verify target predecessor graph")}
        return rc==SQLiteStatement.rowCode
    }

    func capture(targetPath:String,sourceOwner:String,sourceStable:String,managedTarget:Bool,hidden:[ManagedFileSlotHiddenOwnerProof])throws->[SyncFileMoveTargetRelease] {
        let h=try db.getHandle()
        guard managedTarget || hidden.isEmpty else{throw SyncError.operationFailed("Hidden target proof has no managed slot")}
        var releases=[SyncFileMoveTargetRelease](),seen=Set<String>()
        for owner in hidden {
            guard owner.canonicalRemotePath==targetPath,owner.objectId != sourceOwner,owner.stableId != sourceStable,seen.insert(owner.acceptedDeleteToken).inserted else{
                throw SyncError.operationFailed("MOVE target hidden token overlaps source or is duplicated")
            }
            let q=try SQLiteStatement(db:h,sql:"SELECT operation_id FROM sync_namespace_file_deletions WHERE vault_id=? AND acceptance_id=? AND object_id=? AND stable_id=? AND target_path=?;")
            q.bindText(vaultId,at:1);q.bindText(owner.acceptedDeleteToken,at:2);q.bindText(owner.objectId,at:3);q.bindText(owner.stableId,at:4);q.bindText(targetPath,at:5)
            guard q.step()==SQLiteStatement.rowCode else{throw SyncError.operationFailed("Hidden MOVE target lacks exact accepted deletion")}
            releases.append(try authority(q.columnText(at:0),kind:"delete",hidden:owner).0)
        }
        // An empty managed target may have been locally projected out by a
        // pending MOVE, including a same-owner move-back. Require that exact
        // prior move-out; do not infer release from path or slot vacancy alone.
        if managedTarget {
            let q=try SQLiteStatement(db:h,sql:"""
                SELECT a.operation_id FROM sync_namespace_acceptances a JOIN sync_namespace_file_moves m ON m.operation_id=a.operation_id AND m.vault_id=a.vault_id
                WHERE a.vault_id=? AND a.accepted_source_path=? AND a.current_target_path<>? AND a.state NOT IN ('confirmed','cancelled')
                ORDER BY a.sequence DESC LIMIT 1;
                """)
            q.bindText(vaultId,at:1);q.bindText(targetPath,at:2);q.bindText(targetPath,at:3)
            let rc=q.step()
            if rc==SQLiteStatement.rowCode {releases.append(try authority(q.columnText(at:0),kind:"moveOut").0)}
            else if rc != SQLiteStatement.doneCode {throw SyncError.operationFailed("Cannot inspect MOVE-out predecessor")}
        }
        let conflicts=try SQLiteStatement(db:h,sql:"SELECT sequence FROM sync_namespace_acceptances WHERE vault_id=? AND (current_target_path=? OR accepted_source_path=?) AND state NOT IN ('confirmed','cancelled');")
        conflicts.bindText(vaultId,at:1);conflicts.bindText(targetPath,at:2);conflicts.bindText(targetPath,at:3)
        while true {
            let rc=conflicts.step();if rc==SQLiteStatement.doneCode{break}
            guard rc==SQLiteStatement.rowCode else{throw SyncError.operationFailed("Cannot inspect MOVE target conflicts")}
            let sequence=conflicts.columnInt64(at:0)
            var authorized=false
            for release in releases where !authorized {authorized=try covers(release.sequence,conflict:sequence)}
            guard authorized else{throw SyncError.operationFailed("MOVE target has an unrelated unresolved namespace predecessor")}
        }
        return releases.sorted{$0.sequence<$1.sequence}
    }

    /// Validate immutable predecessor evidence and explicit graph edges even
    /// after the original owner retires. Only a confirmed release authorizes
    /// remote execution; cancelled/unknown/foreign authority does not.
    func validate(_ movement:SyncFileMoveAcceptance,insertEdges:Bool,requireConfirmed:Bool)throws {
        let h=try db.getHandle()
        var seen=Set<String>()
        for release in movement.targetReleases ?? [] {
            guard movement.vaultId==vaultId,release.releasedPath==movement.targetPath,seen.insert(release.operationId).inserted,
                  release.kind != "delete" || (release.objectId != movement.objectId && release.stableId != movement.stableId) else{
                throw SyncError.operationFailed("Invalid immutable MOVE target predecessor")
            }
            let (current,state)=try authority(release.operationId,kind:release.kind,hidden:release.hiddenOwner)
            guard current==release, !requireConfirmed || state=="confirmed" else{throw SyncError.operationFailed("MOVE target predecessor not exactly confirmed")}
            if insertEdges {
                let insert=try SQLiteStatement(db:h,sql:"""
                    INSERT OR IGNORE INTO sync_namespace_acceptance_dependencies(sequence,predecessor_sequence)
                    SELECT a.sequence,p.sequence FROM sync_namespace_acceptances a, sync_namespace_acceptances p
                    WHERE a.vault_id=? AND a.operation_id=? AND a.object_id=? AND a.source_stable_id=? AND a.accepted_target_path=?
                      AND p.vault_id=a.vault_id AND p.operation_id=? AND p.sequence=? AND p.sequence<a.sequence;
                    """)
                insert.bindText(vaultId,at:1);insert.bindText(movement.operationId,at:2);insert.bindText(movement.objectId,at:3);insert.bindText(movement.stableId,at:4);insert.bindText(movement.targetPath,at:5)
                insert.bindText(release.operationId,at:6);insert.bindInt64(release.sequence,at:7)
                guard insert.step()==SQLiteStatement.doneCode else{throw SyncError.operationFailed("Cannot install exact MOVE target dependency")}
            }
            let edge=try SQLiteStatement(db:h,sql:"SELECT 1 FROM sync_namespace_acceptance_dependencies d JOIN sync_namespace_acceptances a ON a.sequence=d.sequence WHERE a.vault_id=? AND a.operation_id=? AND a.object_id=? AND a.source_stable_id=? AND a.accepted_target_path=? AND d.predecessor_sequence=?;")
            edge.bindText(vaultId,at:1);edge.bindText(movement.operationId,at:2);edge.bindText(movement.objectId,at:3);edge.bindText(movement.stableId,at:4);edge.bindText(movement.targetPath,at:5);edge.bindInt64(release.sequence,at:6)
            guard edge.step()==SQLiteStatement.rowCode else{throw SyncError.operationFailed("Exact MOVE target predecessor edge absent")}
        }
    }
}
