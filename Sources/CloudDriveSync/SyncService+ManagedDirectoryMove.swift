import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

private struct DirectoryMoveState:Codable,Equatable {
    enum Phase:String,Codable {
        case prepared,markerReady,wrapperAttempted,wrapperReady,nameAttempted,nameReady,pointerAttempted,published,
             sourceDeleteAttempted,sourceDeleted,nameCleanupAttempted,nameClean,wrapperCleanupAttempted,wrapperClean,
             finishAttempted,finished
    }
    let plan:DirectoryPointerMovePlan
    var phase:Phase = .prepared
    var marker:DirectoryPointerMoveMarkerReceipt?
    var targetNameETag:String?
    var targetPointerETag:String?
    var receipt:DirectoryCreationPhysicalReceipt?
}

extension SyncService {
    private func loadDirectoryMoveState(_ m:SyncDirectoryMoveAcceptance) throws -> DirectoryMoveState? {
        guard let db=syncDatabase else{throw SyncError.operationFailed("Directory MOVE state unavailable")}
        let p=m.projection
        let s=try SQLiteStatement(db:db.getHandle(),sql:"SELECT intent_json,state_json FROM sync_namespace_directory_moves WHERE operation_id=? AND generation_id=? AND vault_id=? AND object_id=? AND stable_id=? AND acceptance_id=?;")
        s.bindText(m.operationId,at:1);s.bindText(m.generationId,at:2);s.bindText(p.vaultId,at:3);s.bindText(p.objectId,at:4);s.bindText(p.stableId,at:5);s.bindText(p.acceptanceToken,at:6)
        guard s.step()==SQLiteStatement.rowCode,try JSONDecoder().decode(SyncDirectoryMoveAcceptance.self,from:Data(s.columnText(at:0).utf8))==m else {
            throw SyncError.operationFailed("Directory MOVE phase owner changed")
        }
        guard let json=s.columnOptionalText(at:1) else{return nil}
        let state=try JSONDecoder().decode(DirectoryMoveState.self,from:Data(json.utf8))
        guard state.plan.operationId==m.operationId,state.plan.source.directoryId==p.objectId,state.plan.target.directoryId==p.objectId,
              state.plan.source.entryPath==p.sourcePath,state.plan.target.entryPath==p.targetPath,
              state.plan.source.contentDirectoryPath==p.contentDirectoryPath,state.plan.target.contentDirectoryPath==p.contentDirectoryPath,
              state.marker==nil || state.marker?.plan==state.plan else {throw SyncError.operationFailed("Directory MOVE immutable plan no longer matches accepted identity")}
        return state
    }

    private func persistDirectoryMoveState(_ m:SyncDirectoryMoveAcceptance,from old:DirectoryMoveState?,to next:DirectoryMoveState) throws {
        guard let db=syncDatabase else{throw SyncError.operationFailed("Directory MOVE state unavailable")}
        let p=m.projection
        try withJournalCommit {
            try db.withTransaction {
                guard try loadDirectoryMoveState(m)==old,old==nil || old?.plan==next.plan else {throw SyncError.operationFailed("Directory MOVE state CAS changed")}
                let h=try db.getHandle()
                let s=try SQLiteStatement(db:h,sql:"UPDATE sync_namespace_directory_moves SET state_json=? WHERE operation_id=? AND generation_id=? AND vault_id=? AND object_id=? AND stable_id=? AND acceptance_id=? AND receipt_json IS NULL;")
                s.bindText(String(decoding:try JSONEncoder().encode(next),as:UTF8.self),at:1)
                s.bindText(m.operationId,at:2);s.bindText(m.generationId,at:3);s.bindText(p.vaultId,at:4);s.bindText(p.objectId,at:5);s.bindText(p.stableId,at:6);s.bindText(p.acceptanceToken,at:7)
                guard s.step()==SQLiteStatement.doneCode,SQLiteConnection.changesCount(on:h)==1 else {throw SyncError.operationFailed("Cannot advance directory MOVE phase")}
            }
        }
    }

    private func directoryMoveResourceExists(_ path:String,storage:StorageClient) async throws -> Bool {
        do{return try await storage.currentResource(path:path) != nil}
        catch StorageError.notFound{return false}
        catch StorageError.serverError(let code,_) where code==404{return false}
    }

    /// Move only the authenticated directory pointer/name; the hashed
    /// content directory and every descendant remain untouched. An unknown
    /// target PUT does not authorize source deletion, even with the same UUID.
    func executeManagedDirectoryMove(_ m:SyncDirectoryMoveAcceptance,vfs:any DirectoryMoveVaultAccess,
                                     storage:StorageClient) async throws -> DirectoryCreationPhysicalReceipt {
        do {
            let p=m.projection
            guard vfs.vaultId==p.vaultId,vfs.isEncrypted,try vfs.resolveItemIdentifier(p.stableId)==p.objectId else {
                throw SyncError.operationFailed("Directory MOVE owner unavailable")
            }
            try vfs.validateDirectoryMoveProjection(p)
            var state:DirectoryMoveState
            if let saved=try loadDirectoryMoveState(m){state=saved}
            else {
                let source:DirectoryCreationPhysicalReceipt
                if m.deferredSourceProof == true {
                    guard m.sourceBaseline==nil,m.sourcePredecessor==nil else {throw SyncError.operationFailed("Deferred directory MOVE source receipt is ambiguous")}
                    // Read the originally accepted path, validate the exact UUID
                    // and authenticated backup before any marker or write. A
                    // new owner at the old path cannot satisfy this proof.
                    source=try await vfs.captureDirectoryCreationPhysicalReceipt(name:p.oldName,parentId:p.oldParentId,directoryId:p.objectId)
                } else {source=try resolveDirectoryMoveSourceReceipt(m)}
                guard source.directoryId==p.objectId,source.name==p.oldName,source.parentId==p.oldParentId,
                      source.entryPath==p.sourcePath,source.contentDirectoryPath==p.contentDirectoryPath else {throw SyncError.operationFailed("Directory MOVE physical source identity changed")}
                let plan=try await vfs.prepareDirectoryPointerMovePlan(operationId:m.operationId,oldName:p.oldName,
                    oldParentId:p.oldParentId,directoryId:p.objectId,sourcePointerETag:source.pointerETag,
                    sourceBackupETag:source.backupETag,sourceNameETag:source.nameETag,newName:p.newName,newParentId:p.newParentId)
                guard plan.operationId==m.operationId,plan.source.directoryId==p.objectId,plan.target.directoryId==p.objectId,
                      plan.source.entryPath==p.sourcePath,plan.target.entryPath==p.targetPath,
                      plan.source.contentDirectoryPath==p.contentDirectoryPath,plan.target.contentDirectoryPath==p.contentDirectoryPath,
                      plan.sourcePointerETag==source.pointerETag,plan.sourceBackupETag==source.backupETag,plan.sourceNameETag==source.nameETag else {
                    throw SyncError.operationFailed("Directory MOVE plan source/target proof changed")
                }
                state=DirectoryMoveState(plan:plan);try persistDirectoryMoveState(m,from:nil,to:state)
            }
            if state.phase == .finished {
                guard let proof=state.receipt else{throw SyncError.operationFailed("Completed directory MOVE receipt missing")}
                return proof
            }
            func advance(_ phase:DirectoryMoveState.Phase,transform:(inout DirectoryMoveState)->Void={_ in}) throws {
                var next=state;next.phase=phase;transform(&next)
                try persistDirectoryMoveState(m,from:state,to:next);state=next
            }
            if state.phase == .prepared {
                let marker=try await vfs.reserveDirectoryMoveMarker(state.plan)
                guard marker.plan==state.plan,ContentRevision.canonicalStrongETag(marker.markerETag)==marker.markerETag else {throw SyncError.operationFailed("Directory MOVE marker invalid")}
                try advance(.markerReady){$0.marker=marker}
            }
            guard let marker=state.marker else {throw SyncError.operationFailed("Directory MOVE marker missing")}
            if state.phase == .markerReady || state.phase == .wrapperAttempted {
                guard try await !directoryMoveResourceExists(state.plan.target.entryPath,storage:storage) else {
                    throw StorageError.indeterminateMutation("Directory MOVE target wrapper occupied or creation receipt unknown")
                }
                if state.phase == .markerReady {try advance(.wrapperAttempted)}
                try await vfs.reserveDirectoryMoveWrapper(marker)
                try advance(.wrapperReady)
            }
            if state.phase == .wrapperReady || state.phase == .nameAttempted {
                if let path=state.plan.target.namePath,try await directoryMoveResourceExists(path,storage:storage) {
                    throw StorageError.indeterminateMutation("Directory MOVE target sidecar occupied or receipt unknown")
                }
                if state.phase == .wrapperReady {try advance(.nameAttempted)}
                let tag=try await vfs.publishDirectoryMoveName(marker)
                if state.plan.target.namePath != nil {
                    guard let tag,ContentRevision.canonicalStrongETag(tag)==tag else {throw StorageError.indeterminateMutation("Directory MOVE target name revision missing")}
                } else {guard tag==nil else {throw SyncError.operationFailed("Unexpected directory MOVE name receipt")}}
                try advance(.nameReady){$0.targetNameETag=tag}
            }
            if state.phase == .nameReady || state.phase == .pointerAttempted {
                guard try await !directoryMoveResourceExists(state.plan.target.pointerPath,storage:storage) else {
                    throw StorageError.indeterminateMutation("Directory MOVE target unknown; source retained")
                }
                if state.phase == .nameReady {try advance(.pointerAttempted)}
                let tag=try await vfs.publishDirectoryMoveTargetPointer(marker,targetNameETag:state.targetNameETag)
                guard ContentRevision.canonicalStrongETag(tag)==tag else {throw StorageError.indeterminateMutation("Directory MOVE target pointer revision missing")}
                // Record returned strong target revision before source mutation.
                try advance(.published){$0.targetPointerETag=tag}
            }
            guard let targetTag=state.targetPointerETag,ContentRevision.canonicalStrongETag(targetTag)==targetTag else {throw SyncError.operationFailed("Directory MOVE target pointer proof missing")}
            if state.phase == .published {
                let proof=try await vfs.verifyDirectoryMoveTarget(marker,targetNameETag:state.targetNameETag,targetPointerETag:targetTag)
                guard proof.directoryId==p.objectId,proof.entryPath==p.targetPath,proof.parentId==p.newParentId,proof.name==p.newName,
                      proof.contentDirectoryPath==p.contentDirectoryPath,proof.pointerETag==targetTag,
                      proof.backupETag==state.plan.sourceBackupETag,proof.nameETag==state.targetNameETag else {
                    throw StorageError.indeterminateMutation("Directory MOVE target receipt differs")
                }
                try advance(.sourceDeleteAttempted){$0.receipt=proof}
                try await vfs.deleteDirectoryMoveSourcePointer(marker,targetNameETag:state.targetNameETag,targetPointerETag:targetTag)
            }
            if state.phase == .sourceDeleteAttempted {
                guard try await vfs.verifyDirectoryMoveSourcePointerAbsent(marker,targetNameETag:state.targetNameETag,targetPointerETag:targetTag) else {
                    throw StorageError.indeterminateMutation("Directory MOVE original pointer remains; no repeated DELETE")
                }
                try advance(.sourceDeleted)
            }
            if state.phase == .sourceDeleted || state.phase == .nameCleanupAttempted {
                let first=state.phase == .sourceDeleted
                if first{try advance(.nameCleanupAttempted)}
                try await vfs.cleanupDirectoryMoveSourceName(marker,targetNameETag:state.targetNameETag,targetPointerETag:targetTag,allowDelete:first)
                try advance(.nameClean)
            }
            if state.phase == .nameClean || state.phase == .wrapperCleanupAttempted {
                let first=state.phase == .nameClean
                if first{try advance(.wrapperCleanupAttempted)}
                try await vfs.cleanupDirectoryMoveSourceWrapper(marker,targetNameETag:state.targetNameETag,targetPointerETag:targetTag,allowDelete:first)
                try advance(.wrapperClean)
            }
            if state.phase == .wrapperClean || state.phase == .finishAttempted {
                if state.phase == .wrapperClean {try advance(.finishAttempted)}
                try await vfs.finishDirectoryMoveMarker(marker,targetNameETag:state.targetNameETag,targetPointerETag:targetTag)
                try advance(.finished)
            }
            guard state.phase == .finished,let proof=state.receipt else{throw SyncError.operationFailed("Directory MOVE durable proof not finished")}
            return proof
        } catch {
            Logger.shared.warning(.sync,"Directory MOVE awaits exact phase proof operation=\(m.operationId): \(error.localizedDescription)")
            throw FileMoveRevisionPendingError(detail:"Directory MOVE journal awaits exact pointer verification")
        }
    }

    func persistDirectoryMoveReceipt(_ m:SyncDirectoryMoveAcceptance,proof:DirectoryCreationPhysicalReceipt,wal:SyncWALCompletion?) throws {
        guard let db=syncDatabase,let state=try loadDirectoryMoveState(m),state.phase == .finished,state.receipt==proof,
              wal?.operationId==m.operationId,wal?.generationId==m.generationId,wal?.objectId==m.projection.objectId else {
            throw SyncError.operationFailed("Directory MOVE completion lacks exact durable receipt")
        }
        let p=m.projection
        try db.withTransaction {
            let h=try db.getHandle()
            let s=try SQLiteStatement(db:h,sql:"SELECT receipt_json FROM sync_namespace_directory_moves WHERE operation_id=? AND generation_id=? AND vault_id=? AND object_id=? AND stable_id=?;")
            s.bindText(m.operationId,at:1);s.bindText(m.generationId,at:2);s.bindText(p.vaultId,at:3);s.bindText(p.objectId,at:4);s.bindText(p.stableId,at:5)
            guard s.step()==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Directory MOVE receipt owner missing")}
            if let existing=s.columnOptionalText(at:0) {
                guard try JSONDecoder().decode(DirectoryCreationPhysicalReceipt.self,from:Data(existing.utf8))==proof else {throw SyncError.operationFailed("Conflicting folder MOVE receipt")}
                return
            }
            let u=try SQLiteStatement(db:h,sql:"UPDATE sync_namespace_directory_moves SET receipt_json=? WHERE operation_id=? AND generation_id=? AND stable_id=? AND receipt_json IS NULL;")
            u.bindText(String(decoding:try JSONEncoder().encode(proof),as:UTF8.self),at:1);u.bindText(m.operationId,at:2);u.bindText(m.generationId,at:3);u.bindText(p.stableId,at:4)
            guard u.step()==SQLiteStatement.doneCode,SQLiteConnection.changesCount(on:h)==1 else {throw SyncError.operationFailed("Cannot persist directory MOVE completion proof")}
        }
    }
}
