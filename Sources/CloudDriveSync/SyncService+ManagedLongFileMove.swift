import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

private struct ManagedLongMoveState: Codable, Equatable {
    enum Phase: String, Codable {
        case prepared, reserved, wrapperAttempted, wrapperReady, nameAttempted, nameReady,
             contentAttempted, published, sourceDeleteAttempted, sourceDeleted,
             cleanupAttempted, sourceClean, finishAttempted, finished
    }
    let plan: ManagedFileMovePlan
    var phase: Phase = .prepared
    var marker: ManagedMovePlanReceipt?
    var targetNameETag: String?
    var targetContentETag: String?
}

extension SyncService {
    private func loadLongMove(_ m: SyncFileMoveAcceptance) throws -> ManagedLongMoveState? {
        guard let db = syncDatabase else { throw SyncError.operationFailed("Long MOVE journal unavailable") }
        let s = try SQLiteStatement(db: db.getHandle(), sql: "SELECT intent_json,phase,state_json FROM sync_managed_long_moves WHERE operation_id=? AND vault_id=? AND generation_id=? AND acceptance_id=? AND stable_id=?;")
        s.bindText(m.operationId, at: 1); s.bindText(m.vaultId, at: 2); s.bindText(m.generationId, at: 3)
        s.bindText(m.acceptanceId, at: 4); s.bindText(m.stableId, at: 5)
        let code=s.step(); if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode,
              try JSONDecoder().decode(SyncFileMoveAcceptance.self, from: Data(s.columnText(at: 0).utf8)) == m else {
            throw SyncError.operationFailed("Long MOVE durable identity changed")
        }
        let state = try JSONDecoder().decode(ManagedLongMoveState.self, from: Data(s.columnText(at: 2).utf8))
        guard state.phase.rawValue == s.columnText(at: 1), state.plan.operationId == m.operationId,
              state.plan.proof.source.contentPath == m.sourcePath, state.plan.proof.target.contentPath == m.targetPath,
              state.plan.proof.retainedCiphertextSnapshot != nil,
              state.marker == nil || state.marker?.plan == state.plan else {
            throw SyncError.operationFailed("Long MOVE proof no longer belongs to exact acceptance")
        }
        return state
    }

    private func persistLongMove(_ m: SyncFileMoveAcceptance, from old: ManagedLongMoveState?, to next: ManagedLongMoveState) throws {
        guard let db=syncDatabase else { throw SyncError.operationFailed("Long MOVE journal unavailable") }
        let encoded = String(decoding:try JSONEncoder().encode(next),as:UTF8.self)
        try withJournalCommit {
            try db.withTransaction {
                let h=try db.getHandle()
                if let old {
                    guard let current = try loadLongMove(m), current == old, current.plan == next.plan else {
                        throw SyncError.operationFailed("Concurrent long MOVE journal phase changed")
                    }
                    let s=try SQLiteStatement(db:h,sql:"UPDATE sync_managed_long_moves SET phase=?,state_json=? WHERE operation_id=? AND vault_id=? AND acceptance_id=? AND generation_id=? AND stable_id=? AND phase=?;")
                    s.bindText(next.phase.rawValue,at:1); s.bindText(encoded,at:2); s.bindText(m.operationId,at:3)
                    s.bindText(m.vaultId,at:4); s.bindText(m.acceptanceId,at:5); s.bindText(m.generationId,at:6)
                    s.bindText(m.stableId,at:7); s.bindText(old.phase.rawValue,at:8)
                    guard s.step()==SQLiteStatement.doneCode,SQLiteConnection.changesCount(on:h)==1 else { throw SyncError.operationFailed("Cannot advance long MOVE phase") }
                } else {
                    let s=try SQLiteStatement(db:h,sql:"INSERT INTO sync_managed_long_moves(operation_id,vault_id,acceptance_id,generation_id,stable_id,intent_json,phase,state_json) VALUES (?,?,?,?,?,?,?,?);")
                    s.bindText(m.operationId,at:1); s.bindText(m.vaultId,at:2); s.bindText(m.acceptanceId,at:3)
                    s.bindText(m.generationId,at:4); s.bindText(m.stableId,at:5)
                    s.bindText(String(decoding:try JSONEncoder().encode(m),as:UTF8.self),at:6)
                    s.bindText(next.phase.rawValue,at:7); s.bindText(encoded,at:8)
                    guard s.step()==SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist long MOVE proof before network write") }
                }
            }
        }
    }

    private func moveResourceExists(_ path: String, storage: StorageClient) async throws -> Bool {
        do { return try await storage.currentResource(path:path) != nil }
        catch StorageError.notFound { return false }
        catch StorageError.serverError(let code,_) where code==404 { return false }
    }

    /// Executes immutable accepted ciphertext phases. A lost response never
    /// adopts an external object simply because its bytes or ETag happen to match.
    func executeManagedLongMove(_ m: SyncFileMoveAcceptance, sourceTag: String,
                                vfs: any SyncVaultAccess, storage: StorageClient) async throws -> String {
        do {
            var state: ManagedLongMoveState
            if let saved=try loadLongMove(m) { state=saved }
            else {
                let url=try vfs.managedMoveCiphertextURL(operationId:m.operationId)
                let plan=try await vfs.prepareManagedFileMovePlan(operationId:m.operationId,oldName:m.oldName,
                    oldParentId:m.oldParentId,expectedSourcePath:m.sourcePath,expectedSourceETag:sourceTag,
                    newName:m.newName,newParentId:m.newParentId,retainedCiphertextURL:url)
                guard plan.operationId==m.operationId,plan.proof.source.contentPath==m.sourcePath,
                      plan.proof.target.contentPath==m.targetPath,ContentRevision.sameStrongETag(plan.proof.contentETag,sourceTag),
                      let witness=plan.proof.retainedCiphertextSnapshot,
                      try vfs.verifyManagedMoveCiphertextSnapshot(operationId:m.operationId,snapshot:witness) else {
                    throw SyncError.operationFailed("Long MOVE exact source/payload/target proof missing")
                }
                state=ManagedLongMoveState(plan:plan)
                try persistLongMove(m,from:nil,to:state)
            }
            guard ContentRevision.sameStrongETag(state.plan.proof.contentETag,sourceTag),
                  let witness=state.plan.proof.retainedCiphertextSnapshot else { throw SyncError.operationFailed("Long MOVE source lineage changed") }
            if state.phase == .finished {
                guard let tag=state.targetContentETag,ContentRevision.canonicalStrongETag(tag)==tag else {
                    throw SyncError.operationFailed("Completed long MOVE receipt missing")
                }
                return tag
            }
            guard try vfs.verifyManagedMoveCiphertextSnapshot(operationId:m.operationId,snapshot:witness) else {
                throw SyncError.operationFailed("Long MOVE retained ciphertext witness changed")
            }
            func advance(_ phase:ManagedLongMoveState.Phase, transform:(inout ManagedLongMoveState)->Void={_ in}) throws {
                var next=state; transform(&next); next.phase=phase
                try persistLongMove(m,from:state,to:next); state=next
            }
            if state.phase == .prepared {
                // The marker embeds the exact random operation ID and bytes;
                // the driver's reservation contract permits idempotent recovery.
                let marker=try await vfs.reserveManagedFileMovePlan(state.plan)
                guard marker.plan==state.plan,ContentRevision.canonicalStrongETag(marker.planETag)==marker.planETag else {
                    throw SyncError.operationFailed("Long MOVE marker receipt invalid")
                }
                try advance(.reserved) {$0.marker=marker}
            }
            guard let marker=state.marker else { throw SyncError.operationFailed("Long MOVE marker receipt missing") }
            if state.phase == .reserved || state.phase == .wrapperAttempted {
                if state.phase == .wrapperAttempted,let wrapper=state.plan.proof.target.wrapperPath,
                   try await moveResourceExists(wrapper,storage:storage) { throw StorageError.indeterminateMutation("Unknown wrapper creation; target is occupied") }
                if state.phase == .reserved { try advance(.wrapperAttempted) }
                try await vfs.reserveManagedMoveTargetWrapper(marker)
                try advance(.wrapperReady)
            }
            if state.phase == .wrapperReady || state.phase == .nameAttempted {
                if state.phase == .nameAttempted,let path=state.plan.proof.target.namePath,
                   try await moveResourceExists(path,storage:storage) { throw StorageError.indeterminateMutation("Unknown sidecar publication; target is occupied") }
                if state.phase == .wrapperReady { try advance(.nameAttempted) }
                let tag=try await vfs.publishManagedMoveTargetName(marker)
                if state.plan.proof.target.wrapperPath != nil {
                    guard let tag,ContentRevision.canonicalStrongETag(tag)==tag else { throw StorageError.indeterminateMutation("Target sidecar version missing") }
                } else { guard tag==nil else { throw SyncError.operationFailed("Unexpected target name receipt") } }
                try advance(.nameReady) {$0.targetNameETag=tag}
            }
            if state.phase == .nameReady || state.phase == .contentAttempted {
                if state.phase == .contentAttempted,try await moveResourceExists(state.plan.proof.target.contentPath,storage:storage) {
                    throw StorageError.indeterminateMutation("Unknown ciphertext publication; target is occupied")
                }
                if state.phase == .nameReady { try advance(.contentAttempted) }
                let tag=try await vfs.publishManagedMoveTargetContent(marker,targetNameETag:state.targetNameETag)
                guard ContentRevision.canonicalStrongETag(tag)==tag else { throw StorageError.indeterminateMutation("Target content receipt missing") }
                try advance(.published) {$0.targetContentETag=tag}
            }
            guard let tag=state.targetContentETag,ContentRevision.canonicalStrongETag(tag)==tag else {
                throw SyncError.operationFailed("Long MOVE recorded target revision missing")
            }
            if state.phase == .published {
                guard try await vfs.verifyManagedMoveTarget(marker,targetNameETag:state.targetNameETag,targetContentETag:tag) else {
                    throw StorageError.indeterminateMutation("Recorded MOVE target changed; source retained")
                }
                try advance(.sourceDeleteAttempted)
                try await vfs.deleteManagedMoveSourceContents(marker,targetNameETag:state.targetNameETag,targetContentETag:tag)
            }
            if state.phase == .sourceDeleteAttempted {
                guard try await vfs.verifyManagedMoveTarget(marker,targetNameETag:state.targetNameETag,targetContentETag:tag),
                      try await !moveResourceExists(state.plan.proof.source.contentPath,storage:storage) else {
                    throw StorageError.indeterminateMutation("Source delete remains unverified; no repeated delete")
                }
                try advance(.sourceDeleted)
            }
            if state.phase == .sourceDeleted || state.phase == .cleanupAttempted {
                let first=state.phase == .sourceDeleted
                guard try await vfs.verifyManagedMoveTarget(marker,targetNameETag:state.targetNameETag,targetContentETag:tag) else {
                    throw StorageError.indeterminateMutation("MOVE target changed before source wrapper cleanup")
                }
                if first { try advance(.cleanupAttempted) }
                try await vfs.cleanupManagedMoveSource(marker,allowSidecarDelete:first)
                try advance(.sourceClean)
            }
            if state.phase == .sourceClean || state.phase == .finishAttempted {
                if state.phase == .sourceClean { try advance(.finishAttempted) }
                try await vfs.finishManagedMovePlan(marker,targetNameETag:state.targetNameETag,targetContentETag:tag)
                try advance(.finished)
            }
            guard state.phase == .finished else { throw SyncError.operationFailed("Long MOVE journal not finished") }
            return tag
        } catch {
            Logger.shared.warning(.sync,"Managed MOVE awaits exact phase proof operation=\(m.operationId) reason=\(error.localizedDescription)")
            // Preserve accepted queue row and payload. No auto-conflict fork or
            // blind replay is appropriate for an uncertain namespace operation.
            throw FileMoveRevisionPendingError(detail: "Managed MOVE journal awaits verification")
        }
    }

    func releaseCompletedLongMovePayload(_ m: SyncFileMoveAcceptance, etag: String?, vfs: any SyncVaultAccess) throws {
        guard let state=try loadLongMove(m),state.phase == .finished,
              ContentRevision.sameStrongETag(state.targetContentETag,etag),let witness=state.plan.proof.retainedCiphertextSnapshot,
              let db=syncDatabase else { return }
        let s=try SQLiteStatement(db:db.getHandle(),sql:"SELECT state,confirmed_etag FROM sync_namespace_acceptances WHERE operation_id=? AND vault_id=? AND object_id=? AND source_stable_id=?;")
        s.bindText(m.operationId,at:1);s.bindText(m.vaultId,at:2);s.bindText(m.objectId,at:3);s.bindText(m.stableId,at:4)
        guard s.step()==SQLiteStatement.rowCode,s.columnText(at:0)=="confirmed",ContentRevision.sameStrongETag(s.columnOptionalText(at:1),etag) else { return }
        try vfs.releaseManagedMoveCiphertextSnapshot(operationId:m.operationId,snapshot:witness)
        let update=try SQLiteStatement(db:db.getHandle(),sql:"UPDATE sync_managed_long_moves SET payload_released=1 WHERE operation_id=? AND vault_id=? AND acceptance_id=? AND generation_id=? AND stable_id=? AND phase='finished';")
        update.bindText(m.operationId,at:1);update.bindText(m.vaultId,at:2);update.bindText(m.acceptanceId,at:3)
        update.bindText(m.generationId,at:4);update.bindText(m.stableId,at:5)
        guard update.step()==SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot record released MOVE payload") }
    }
}
