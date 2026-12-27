import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

struct DirectoryCreateRevisionPendingError: Error, LocalizedError {
    var errorDescription: String? { "Directory creation awaits exact namespace proof; accepted intent retained" }
}

private struct DirectoryCreationState: Codable, Equatable {
    enum Phase:String,Codable {
        case prepared,contentAttempted,contentReady,backupAttempted,backupReady,
             wrapperAttempted,wrapperReady,nameAttempted,nameReady,pointerAttempted,pointerReady,finished
    }
    let plan:DirectoryCreationPlan
    var phase:Phase = .prepared
    var backupETag:String?
    var nameETag:String?
    var pointerETag:String?
    var receipt:DirectoryCreationPhysicalReceipt?
}

extension SyncService {
    private func loadDirectoryCreationState(_ m:SyncDirectoryCreateAcceptance) throws -> DirectoryCreationState? {
        guard let db=syncDatabase else { throw SyncError.operationFailed("Directory create state unavailable") }
        let s=try SQLiteStatement(db:db.getHandle(),sql:"SELECT intent_json,creation_state_json FROM sync_namespace_directory_creates WHERE operation_id=? AND vault_id=? AND generation_id=? AND object_id=? AND stable_id=? AND acceptance_id=?;")
        s.bindText(m.operationId,at:1);s.bindText(m.vaultId,at:2);s.bindText(m.generationId,at:3)
        s.bindText(m.objectId,at:4);s.bindText(m.stableId,at:5);s.bindText(m.acceptanceId,at:6)
        guard s.step()==SQLiteStatement.rowCode,try JSONDecoder().decode(SyncDirectoryCreateAcceptance.self,from:Data(s.columnText(at:0).utf8))==m else {
            throw SyncError.operationFailed("Directory creation state owner changed")
        }
        guard let json=s.columnOptionalText(at:1) else { return nil }
        let state=try JSONDecoder().decode(DirectoryCreationState.self,from:Data(json.utf8))
        guard state.plan.directoryId==m.objectId,state.plan.name==m.name,state.plan.parentId==m.parentId,state.plan.entryPath==m.targetPath else {
            throw SyncError.operationFailed("Directory creation phase identity mismatch")
        }
        return state
    }

    private func persistDirectoryCreationState(_ m:SyncDirectoryCreateAcceptance,from old:DirectoryCreationState?,to next:DirectoryCreationState) throws {
        guard let db=syncDatabase else { throw SyncError.operationFailed("Directory create state unavailable") }
        try withJournalCommit {
            try db.withTransaction {
                guard try loadDirectoryCreationState(m)==old,old==nil || old?.plan==next.plan else {
                    throw SyncError.operationFailed("Directory create state no longer matches expected phase")
                }
                let h=try db.getHandle()
                let update=try SQLiteStatement(db:h,sql:"UPDATE sync_namespace_directory_creates SET creation_state_json=? WHERE operation_id=? AND vault_id=? AND generation_id=? AND object_id=? AND stable_id=? AND acceptance_id=? AND receipt_json IS NULL;")
                update.bindText(String(decoding:try JSONEncoder().encode(next),as:UTF8.self),at:1)
                update.bindText(m.operationId,at:2);update.bindText(m.vaultId,at:3);update.bindText(m.generationId,at:4)
                update.bindText(m.objectId,at:5);update.bindText(m.stableId,at:6);update.bindText(m.acceptanceId,at:7)
                guard update.step()==SQLiteStatement.doneCode,SQLiteConnection.changesCount(on:h)==1 else { throw SyncError.operationFailed("Cannot advance durable mkdir phase") }
            }
        }
    }

    private func mkdirResource(_ path:String,storage:StorageClient) async throws -> StorageResource? {
        do {return try await storage.currentResource(path:path)}
        catch StorageError.notFound {return nil}
        catch StorageError.serverError(let code,_) where code==404 {return nil}
    }

    /// Conditional exclusive directory creation. No generic mkdir/PROPFIND
    /// fallback can attach a new pointer to a previously existing wrapper.
    /// The accepted UUID is represented locally before any remote side effect.
    func executeManagedDirectoryCreate(_ m:SyncDirectoryCreateAcceptance,vfs:any DirectoryTimelineVaultAccess,
                                       storage:StorageClient) async throws -> DirectoryCreationPhysicalReceipt {
        do {
            guard vfs.vaultId==m.vaultId,vfs.isEncrypted,try vfs.resolveItemIdentifier(m.stableId)==m.objectId,
                  try vfs.canonicalDirectoryEntryPath(name:m.name,parentId:m.parentId)==m.targetPath else {
                throw SyncError.operationFailed("Directory create stable owner or canonical target changed")
            }
            var state:DirectoryCreationState
            if let prior=try loadDirectoryCreationState(m){state=prior}
            else {
                let plan=try vfs.makeDirectoryCreationPlan(name:m.name,parentId:m.parentId,directoryId:m.objectId)
                guard plan.directoryId==m.objectId,plan.parentId==m.parentId,plan.name==m.name,plan.entryPath==m.targetPath,
                      try vfs.encryptedDirectoryContentPath(directoryId:m.objectId)==plan.contentDirectoryPath else {
                    throw SyncError.operationFailed("Directory creation plan identity unavailable")
                }
                state=DirectoryCreationState(plan:plan)
                try persistDirectoryCreationState(m,from:nil,to:state)
            }
            if state.phase == .finished {
                guard let receipt=state.receipt else { throw SyncError.operationFailed("Completed mkdir physical receipt missing") }
                return receipt
            }
            let plan=state.plan,backup=plan.contentDirectoryPath+"/dirid.c9r",pointer=plan.entryPath+"/dir.c9r"
            func advance(_ phase:DirectoryCreationState.Phase, transform:(inout DirectoryCreationState)->Void={_ in}) throws {
                var next=state;transform(&next);next.phase=phase
                try persistDirectoryCreationState(m,from:state,to:next);state=next
            }
            if state.phase == .prepared || state.phase == .contentAttempted {
                // Check the user's target first: even our independent hashed
                // content directory must not be created for an occupied slot.
                guard try await mkdirResource(plan.entryPath,storage:storage)==nil,
                      try await mkdirResource(plan.contentDirectoryPath,storage:storage)==nil else {
                    throw StorageError.indeterminateMutation("Directory target or unknown content collection already exists")
                }
                if state.phase == .prepared {try advance(.contentAttempted)}
                try await vfs.reserveDirectoryCreationContent(plan)
                try advance(.contentReady)
            }
            if state.phase == .contentReady || state.phase == .backupAttempted {
                let tag:String
                if try await mkdirResource(backup,storage:storage) != nil {
                    // Only a previously dispatched backup may be recovered, by
                    // decrypting it to the accepted UUID. It is never rewritten.
                    guard state.phase == .backupAttempted else {
                        throw StorageError.indeterminateMutation("Unknown directory ID backup publication; existing member retained")
                    }
                    tag=try await vfs.recoverDirectoryCreationBackup(plan)
                } else {
                    if state.phase == .contentReady {try advance(.backupAttempted)}
                    tag=try await vfs.publishDirectoryCreationBackup(plan)
                }
                guard ContentRevision.canonicalStrongETag(tag)==tag else {throw StorageError.indeterminateMutation("Directory backup strong receipt missing")}
                try advance(.backupReady){$0.backupETag=tag}
            }
            guard let backupTag=state.backupETag,ContentRevision.canonicalStrongETag(backupTag)==backupTag else {
                throw SyncError.operationFailed("Directory creation backup lineage missing")
            }
            if state.phase == .backupReady || state.phase == .wrapperAttempted {
                guard let current=try await mkdirResource(backup,storage:storage),!current.isDirectory,
                      ContentRevision.sameStrongETag(current.etag,backupTag),
                      try await mkdirResource(plan.entryPath,storage:storage)==nil else {
                    throw StorageError.indeterminateMutation("Directory wrapper occupied or accepted backup changed")
                }
                if state.phase == .backupReady {try advance(.wrapperAttempted)}
                try await vfs.reserveDirectoryCreationWrapper(plan)
                try advance(.wrapperReady)
            }
            if state.phase == .wrapperReady || state.phase == .nameAttempted {
                if let namePath=plan.namePath,try await mkdirResource(namePath,storage:storage) != nil {
                    throw StorageError.indeterminateMutation("Unknown directory name publication; existing member retained")
                }
                if state.phase == .wrapperReady {try advance(.nameAttempted)}
                let tag=try await vfs.publishDirectoryCreationName(plan)
                if plan.namePath != nil {
                    guard let tag,ContentRevision.canonicalStrongETag(tag)==tag else { throw StorageError.indeterminateMutation("Directory name strong receipt missing") }
                } else { guard tag==nil else {throw SyncError.operationFailed("Unexpected directory name receipt")} }
                try advance(.nameReady){$0.nameETag=tag}
            }
            func matches(_ receipt:DirectoryCreationPhysicalReceipt)->Bool {
                receipt.directoryId==m.objectId && receipt.name==m.name && receipt.parentId==m.parentId
                    && receipt.entryPath==plan.entryPath && receipt.contentDirectoryPath==plan.contentDirectoryPath
                    && receipt.backupETag==backupTag && receipt.nameETag==state.nameETag
                    && ContentRevision.canonicalStrongETag(receipt.pointerETag)==receipt.pointerETag
            }
            if state.phase == .nameReady || state.phase == .pointerAttempted {
                if state.phase == .nameReady {
                    guard try await mkdirResource(pointer,storage:storage)==nil else { throw StorageError.indeterminateMutation("Foreign pointer appeared before accepted creation") }
                    try advance(.pointerAttempted)
                }
                if try await mkdirResource(pointer,storage:storage) != nil {
                    // Only a previously dispatched exact pointer operation may
                    // be recovered by authenticated original UUID + prior tags.
                    let recovered=try await vfs.captureDirectoryCreationPhysicalReceipt(name:m.name,parentId:m.parentId,directoryId:m.objectId)
                    guard matches(recovered) else {throw StorageError.indeterminateMutation("Existing directory pointer is not the accepted UUID and prior members")}
                    try advance(.pointerReady){$0.pointerETag=recovered.pointerETag}
                } else {
                    let tag=try await vfs.publishDirectoryCreationPointer(plan,backupETag:backupTag,nameETag:state.nameETag)
                    guard ContentRevision.canonicalStrongETag(tag)==tag else {throw StorageError.indeterminateMutation("Directory pointer strong receipt missing")}
                    try advance(.pointerReady){$0.pointerETag=tag}
                }
            }
            if state.phase == .pointerReady {
                let receipt=try await vfs.captureDirectoryCreationPhysicalReceipt(name:m.name,parentId:m.parentId,directoryId:m.objectId)
                guard matches(receipt),receipt.pointerETag==state.pointerETag else {
                    throw StorageError.indeterminateMutation("Directory create physical receipt changed")
                }
                try advance(.finished){$0.receipt=receipt}
            }
            guard state.phase == .finished,let receipt=state.receipt else {throw SyncError.operationFailed("Incomplete directory creation phase")}
            return receipt
        } catch {
            Logger.shared.warning(.sync,"Directory create awaits exact phase proof operation=\(m.operationId): \(error.localizedDescription)")
            throw DirectoryCreateRevisionPendingError()
        }
    }

    func hasExactFinishedDirectoryCreation(_ m:SyncDirectoryCreateAcceptance,receipt:DirectoryCreationPhysicalReceipt) throws -> Bool {
        guard let state=try loadDirectoryCreationState(m),state.phase == .finished,state.receipt==receipt else {return false}
        return true
    }
}
