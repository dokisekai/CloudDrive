import Foundation
@testable import CloudDriveSync
import CloudDriveContracts
import CloudDrivePersistence

func runWALNamespaceDependencyRegression() throws {
    let vid = "wal-namespace-" + UUID().uuidString
    let service = SyncService(vaultId: vid, automaticallyProcessesQueue: false, notifiesFileProvider: false)
    guard let db = service.syncDatabase else { throw StorageError.notConfigured }
    let queue = SyncOperationsWALQueue(syncDatabase: db, vaultId: vid)
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("wal-namespace-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let payload = root.appendingPathComponent("payload")
    try Data("fixture".utf8).write(to: payload)
    let committer = SyncGenerationCommitter(syncDatabase: db, vaultId: vid)
    func require(_ b: Bool, _ message: String) throws { if !b { print("FAIL: " + message); throw StorageError.invalidOperation } }
    func upload(_ id: String, parent: String?, owner: String, path: String) throws -> CommitReceipt {
        try committer.commitGeneration(payloadURL: payload, objectId: id, parentId: parent, name: id, isDirectory: false, remotePath: path, operationType: "createFile", expectedBaseETag: nil, currentETag: nil, sourceStableId: owner)
    }
    let a = try upload("A", parent: "not-yet-mirrored", owner: "old", path: "/same")
    let a2 = try upload("A", parent: "not-yet-mirrored", owner: "old", path: "/same")
    let b = try upload("B", parent: "not-yet-mirrored", owner: "new", path: "/same")
    let d = try upload("D", parent: nil, owner: "other", path: "/independent")
    guard let claimed = try queue.claimWAL(operationId: a.operationId) else { throw StorageError.invalidOperation }
    try require(claimed.parentId == "not-yet-mirrored", "WAL preserves actual missing-mirror parent, never ROOT")
    try require(try queue.claimWAL(operationId: a2.operationId) == nil, "same-owner successor cannot overtake sending predecessor")
    try require(try queue.claimWAL(operationId: b.operationId) == nil, "different owner same-slot cannot overtake sending predecessor")
    try require(try queue.nextReadyWAL()?.operationId == d.operationId, "independent D not blocked by A")
    try require(try queue.nextReadyWAL(excluding: [d.operationId]) == nil, "exact exclusion does not consume D")
    try db.execute(sql: "UPDATE sync_operations_wal SET phase='succeeded' WHERE operation_id='\(a.operationId)';")
    try require(try queue.nextReadyWAL()?.operationId == a2.operationId, "successful predecessor releases next version first")
    try db.execute(sql: "UPDATE sync_operations_wal SET phase='blocked', created_at=999999999999 WHERE operation_id='\(a2.operationId)';")
    try require(try queue.nextReadyWAL()?.operationId == d.operationId, "unresolved predecessor ordering does not rely on wall clock")
    let parent = try upload("parent-dir", parent: nil, owner: "p", path: "/parent")
    // Mark a directory-create predecessor to exercise accepted parent dependency.
    try db.execute(sql: "UPDATE sync_operations_wal SET operation_type='createDir', phase='blocked' WHERE operation_id='\(parent.operationId)';")
    let nested = try upload("child", parent: "parent-dir", owner: "child-owner", path: "/hashed/child")
    try require(try queue.claimWAL(operationId: nested.operationId) == nil, "encrypted opaque parent ID dependency enforced")
    try db.execute(sql: "UPDATE sync_operations_wal SET phase='succeeded' WHERE operation_id='\(parent.operationId)';")
    try require(try queue.claimWAL(operationId: nested.operationId) != nil, "confirmed parent releases child")
    // Durable order is not the WAL rowid. It remains after old rows retire;
    // an attempted cancellation is unknown, not permission for a new owner.
    let timeline = NamespaceAcceptanceTimeline(db: db, vaultId: vid)
    let old = try upload("old-slot", parent: nil, owner: "A-slot", path: "/timeline-slot")
    let ownerOrder = try timeline.entry(operationId: old.operationId)
    guard let ownerOrder else { throw StorageError.invalidOperation }
    let legacy = try service.queue.enqueuePersistent(.upload(fileId: "old-slot", localPath: payload.path, remotePath: "/timeline-slot"), vaultId: vid, sourceStableId: "A-slot")
    try service.queue.linkLegacyItem(id: legacy.id, toWALOperation: old.operationId)
    let bound = try timeline.bindMirror(operationId: old.operationId, item: legacy)
    try require(bound?.sequence == ownerOrder.sequence && bound?.legacyItemId == legacy.id, "exact legacy mirror same authority order")
    try timeline.markLegacyAttempted(operationId: old.operationId, legacyId: legacy.id)
    try db.execute(sql: "UPDATE sync_operations_wal SET phase='cancelled' WHERE operation_id='\(old.operationId)';")
    let unknown = try timeline.entry(operationId: old.operationId)
    try require(unknown?.state == "unknown", "attempted cancellation stays unknown")
    try db.execute(sql: "DELETE FROM sync_operations_wal WHERE operation_id='\(old.operationId)';")
    let newer = try upload("new-slot", parent: nil, owner: "B-slot", path: "/timeline-slot")
    let newerOrder = try timeline.entry(operationId: newer.operationId)
    try require((newerOrder?.sequence ?? 0) > ownerOrder.sequence && newerOrder?.slotGeneration != ownerOrder.slotGeneration, "new owner has a distinct monotonic slot generation")
    try require(try timeline.hasUnresolvedDependency(operationId: newer.operationId) && queue.claimWAL(operationId: newer.operationId) == nil, "archived unknown predecessor still blocks exact slot")
    let reopened = SQLiteConnection(dbPath: db.dbPath)
    defer { reopened.close() }
    try SyncDatabaseSchema.ensure(on: reopened)
    let recoveredTimeline = NamespaceAcceptanceTimeline(db: reopened, vaultId: vid)
    try require(try recoveredTimeline.entry(operationId: old.operationId)?.sequence == ownerOrder.sequence && recoveredTimeline.hasUnresolvedDependency(operationId: newer.operationId), "restart preserves unresolved predecessor and sequence")
    let clean = try upload("clean-slot", parent: nil, owner: "C-slot", path: "/never-attempted")
    try db.execute(sql: "UPDATE sync_operations_wal SET phase='cancelled' WHERE operation_id='\(clean.operationId)';")
    try require(try timeline.entry(operationId: clean.operationId)?.state == "cancelled", "untouched acceptance may safely cancel")
    let afterClean = try upload("after-clean", parent: nil, owner: "D-slot", path: "/never-attempted")
    try require(try queue.claimWAL(operationId: afterClean.operationId) != nil, "proven unattempted cancellation releases slot")
    // A journaled, never-dispatched single create can be superseded without
    // sending the upload or inventing a remote revision.
    let unsent = try upload("delete-unsent", parent: nil, owner: "never-sent-owner", path: "/delete-unsent")
    var localDelete = SyncFileDeleteAcceptance(acceptanceId: UUID().uuidString, vaultId: vid,
        objectId: "delete-unsent", stableId: "never-sent-owner", parentId: "ROOT", name: "delete-unsent", targetPath: "/delete-unsent",
        baseETag: nil, predecessorOperationId: unsent.operationId, operationId: UUID().uuidString,
        generationId: UUID().uuidString, legacyItemId: UUID().uuidString, createdAt: Date())
    localDelete.cancelledUnsentCreate = UnsentMutationCancellation(operationId: unsent.operationId,
        generationId: unsent.generationId, legacyItemId: UUID().uuidString)
    try committer.prepareFileDeleteAcceptance(localDelete)
    try committer.prepareFileDeleteAcceptance(localDelete)
    try require(try timeline.entry(operationId: unsent.operationId)?.state == "cancelled" &&
        queue.claimWAL(operationId: unsent.operationId) == nil, "Never-sent create retired exactly before dispatch")
    try committer.activateFileDeleteAcceptance(localDelete)
    try require(try queue.claimWAL(operationId: localDelete.operationId) != nil, "Local-only delete not blocked by cancelled predecessor")
    let attempted = try upload("delete-attempted", parent: nil, owner: "attempted-owner", path: "/delete-attempted")
    try require(try queue.claimWAL(operationId: attempted.operationId) != nil, "Create becomes attempted")
    var refused = SyncFileDeleteAcceptance(acceptanceId: UUID().uuidString, vaultId: vid,
        objectId: "delete-attempted", stableId: "attempted-owner", parentId: "ROOT", name: "delete-attempted", targetPath: "/delete-attempted",
        baseETag: nil, predecessorOperationId: attempted.operationId, operationId: UUID().uuidString,
        generationId: UUID().uuidString, legacyItemId: UUID().uuidString, createdAt: Date())
    refused.cancelledUnsentCreate = UnsentMutationCancellation(operationId: attempted.operationId,
        generationId: attempted.generationId, legacyItemId: UUID().uuidString)
    var attemptRejected = false
    do { try committer.prepareFileDeleteAcceptance(refused) } catch { attemptRejected = true }
    try require(attemptRejected && (try timeline.entry(operationId: attempted.operationId)?.state) == "sending", "Attempted create cannot be cancelled as unsent")
    let editBase = try upload("delete-unsent-edit", parent: nil, owner: "edit-owner", path: "/delete-unsent-edit")
    try require(try queue.claimWAL(operationId: editBase.operationId) != nil, "Claim confirmed base create")
    try queue.recordWALSuccess(operationId: editBase.operationId, objectId: "delete-unsent-edit", generationId: editBase.generationId,
        etag: "\"base-only\"", operationType: "createFile", cleanupLegacyCounterpart: false)
    let edit = try committer.commitGeneration(payloadURL: payload, objectId: "delete-unsent-edit", parentId: nil,
        name: "delete-unsent-edit", isDirectory: false, remotePath: "/delete-unsent-edit", operationType: "modifyContent",
        expectedBaseETag: "\"base-only\"", currentETag: "\"base-only\"", sourceStableId: "edit-owner")
    var editDelete = SyncFileDeleteAcceptance(acceptanceId: UUID().uuidString, vaultId: vid,
        objectId: "delete-unsent-edit", stableId: "edit-owner", parentId: "ROOT", name: "delete-unsent-edit", targetPath: "/delete-unsent-edit",
        baseETag: "\"base-only\"", predecessorOperationId: edit.operationId, operationId: UUID().uuidString,
        generationId: UUID().uuidString, legacyItemId: UUID().uuidString, createdAt: Date())
    editDelete.cancelledUnsentEdit = UnsentMutationCancellation(operationId: edit.operationId,
        generationId: edit.generationId, legacyItemId: UUID().uuidString)
    try committer.prepareFileDeleteAcceptance(editDelete)
    try require(try timeline.entry(operationId: edit.operationId)?.state == "cancelled" &&
        service.exactAcceptedDeletionRevision(editDelete) == "\"base-only\"", "Cancelled edit retains exact old remote version, never adopts a newer one")
    // Ordinary-file delete A must never use a fresh revision from B/C. The
    // immutable intent retains the exact predecessor even after WAL retirement.
    let fa = try upload("file_pending_A", parent: nil, owner: "owner-A", path: "/ordered-file")
    let intent = SyncFileDeleteAcceptance(acceptanceId: UUID().uuidString, vaultId: vid,
        objectId: "file_pending_A", stableId: "owner-A", parentId: "ROOT", name: "file_pending_A", targetPath: "/ordered-file",
        baseETag: nil, predecessorOperationId: fa.operationId, operationId: UUID().uuidString,
        generationId: UUID().uuidString, legacyItemId: UUID().uuidString, createdAt: Date())
    try committer.prepareFileDeleteAcceptance(intent)
    try committer.prepareFileDeleteAcceptance(intent)
    try committer.activateFileDeleteAcceptance(intent)
    let fb = try upload("file_pending_B", parent: nil, owner: "owner-B", path: "/ordered-file")
    try require(try queue.claimWAL(operationId: intent.operationId) == nil && queue.claimWAL(operationId: fb.operationId) == nil, "A delete and B create wait for A upload")
    do { _ = try service.exactAcceptedDeletionRevision(intent); throw StorageError.invalidOperation }
    catch StorageError.indeterminateMutation { }
    try queue.recordWALSuccess(operationId: fa.operationId, objectId: "file_pending_A", generationId: fa.generationId, etag: "\"A-only\"", operationType: "createFile", cleanupLegacyCounterpart: false)
    try require(try service.exactAcceptedDeletionRevision(intent) == "\"A-only\"", "Exact A strong revision retained")
    try require(try queue.claimWAL(operationId: intent.operationId) != nil && queue.claimWAL(operationId: fb.operationId) == nil, "A delete alone may proceed after A receipt")
    let reopened2 = SQLiteConnection(dbPath: db.dbPath)
    defer { reopened2.close() }
    try SyncDatabaseSchema.ensure(on: reopened2)
    let store = try SQLiteStatement(db: reopened2.getHandle(), sql: "SELECT intent_json FROM sync_namespace_file_deletions WHERE operation_id=?;")
    store.bindText(intent.operationId, at: 1)
    try require(store.step() == SQLiteStatement.rowCode, "Deletion proof survives reopen")
    try require(try JSONDecoder().decode(SyncFileDeleteAcceptance.self, from: Data(store.columnText(at: 0).utf8)) == intent, "Reopened intent exact immutable identity")
    try queue.recordWALSuccess(operationId: intent.operationId, objectId: intent.objectId, generationId: intent.generationId, etag: nil, operationType: "delete", cleanupLegacyCounterpart: false)
    try require(try queue.claimWAL(operationId: fb.operationId) != nil, "Only exact confirmed A deletion releases B")
    let dbIntent = SyncFileDeleteAcceptance(acceptanceId: UUID().uuidString, vaultId: vid,
        objectId: "file_pending_B", stableId: "owner-B", parentId: "ROOT", name: "file_pending_B", targetPath: "/ordered-file",
        baseETag: nil, predecessorOperationId: fb.operationId, operationId: UUID().uuidString,
        generationId: UUID().uuidString, legacyItemId: UUID().uuidString, createdAt: Date())
    try committer.prepareFileDeleteAcceptance(dbIntent)
    try committer.activateFileDeleteAcceptance(dbIntent)
    let fc = try upload("file_pending_C", parent: nil, owner: "owner-C", path: "/ordered-file")
    try require(try queue.claimWAL(operationId: fc.operationId) == nil && queue.claimWAL(operationId: dbIntent.operationId) == nil, "C and B deletion cannot overtake pending B")
    try queue.recordWALSuccess(operationId: fb.operationId, objectId: "file_pending_B", generationId: fb.generationId, etag: "\"B-only\"", operationType: "createFile", cleanupLegacyCounterpart: false)
    try require(try service.exactAcceptedDeletionRevision(dbIntent) == "\"B-only\"" && service.exactAcceptedDeletionRevision(intent) == "\"A-only\"", "Old A and B keep distinct exact versions")
    try require(try queue.claimWAL(operationId: dbIntent.operationId) != nil && queue.claimWAL(operationId: fc.operationId) == nil, "B deletion only follows B receipt")
    try queue.recordWALSuccess(operationId: dbIntent.operationId, objectId: dbIntent.objectId, generationId: dbIntent.generationId, etag: nil, operationType: "delete", cleanupLegacyCounterpart: false)
    try require(try queue.claimWAL(operationId: fc.operationId) != nil, "C remains distinct and eligible after B deletion")
    let moving = try upload("file_pending_move", parent: nil, owner: "owner-move", path: "/origin.c9r")
    let m = SyncFileMoveAcceptance(acceptanceId: UUID().uuidString, vaultId: vid, objectId: "file_pending_move", stableId: "owner-move",
        oldParentId: "ROOT", oldName: "file_pending_move", sourcePath: "/origin.c9r", newCanonicalId: "file_destination",
        newParentId: "ROOT", newName: "destination", targetPath: "/destination.c9r", baseETag: nil,
        predecessorOperationId: moving.operationId, operationId: UUID().uuidString, generationId: UUID().uuidString,
        legacyItemId: UUID().uuidString, createdAt: Date())
    try committer.prepareFileMoveAcceptance(m)
    try committer.prepareFileMoveAcceptance(m)
    try committer.activateFileMoveAcceptance(m)
    let oldSlotReuse = try upload("file_pending_original_reuse", parent: nil, owner: "owner-old-slot-reuse", path: m.sourcePath)
    try require(try queue.claimWAL(operationId: oldSlotReuse.operationId) == nil, "Original slot reuse must wait for MOVE-out")
    let original = try queue.claimWAL(operationId: moving.operationId)
    try require(original?.targetPath == "/origin.c9r" && original?.objectId == m.objectId, "MOVE never rewrites accepted upload path/key")
    try require(try queue.claimWAL(operationId: m.operationId) == nil, "MOVE waits for original upload")
    try queue.recordWALSuccess(operationId: moving.operationId, objectId: m.objectId, generationId: moving.generationId, etag: "\"original-revision\"", operationType: "createFile", cleanupLegacyCounterpart: false)
    let claimedMove = try queue.claimWAL(operationId: m.operationId)
    try require(claimedMove?.sourcePath == m.sourcePath && claimedMove?.targetPath == m.targetPath && claimedMove?.objectId == m.objectId,
                "Exact MOVE source, target, stable local owner retained")
    try require(try service.exactOwnerRevision(predecessor: m.predecessorOperationId, vaultId: vid, objectId: m.objectId, stableId: m.stableId, canonicalPath: m.sourcePath, baseETag: nil) == "\"original-revision\"", "MOVE receives only original source receipt")
    try queue.recordWALSuccess(operationId: m.operationId, objectId: m.objectId, generationId: m.generationId, etag: "\"moved-revision\"", operationType: "move", cleanupLegacyCounterpart: false)
    let afterMove = try service.exactOwnerRevision(predecessor: m.operationId, vaultId: vid, objectId: m.objectId, stableId: m.stableId, canonicalPath: m.targetPath, baseETag: nil)
    try require(afterMove == "\"moved-revision\"", "Only confirmed destination tag usable by next modification/deletion")
    try require(try queue.claimWAL(operationId: oldSlotReuse.operationId) != nil, "Exact MOVE-out confirmation releases previous slot")
    let m2 = SyncFileMoveAcceptance(acceptanceId: UUID().uuidString, vaultId: vid, objectId: m.objectId, stableId: m.stableId,
        oldParentId: "ROOT", oldName: m.newName, sourcePath: m.targetPath, newCanonicalId: "file_second_destination",
        newParentId: "ROOT", newName: "second", targetPath: "/second.c9r", baseETag: nil,
        predecessorOperationId: m.operationId, operationId: UUID().uuidString, generationId: UUID().uuidString,
        legacyItemId: UUID().uuidString, createdAt: Date())
    try committer.prepareFileMoveAcceptance(m2); try committer.activateFileMoveAcceptance(m2)
    let secondOldSlotReuse = try upload("file_pending_second_reuse", parent: nil, owner: "owner-second-reuse", path: m2.sourcePath)
    let independentMoveSlot = try upload("file_pending_independent_move", parent: nil, owner: "owner-independent-move", path: "/move-independent.c9r")
    try require(try queue.claimWAL(operationId: m2.operationId) != nil && queue.claimWAL(operationId: secondOldSlotReuse.operationId) == nil,
        "Second move-out blocks its old slot")
    try require(try queue.claimWAL(operationId: independentMoveSlot.operationId) != nil, "Independent file remains eligible")
    try db.execute(sql: "UPDATE sync_operations_wal SET phase='cancelled' WHERE operation_id='\(m2.operationId)';")
    try db.execute(sql: "DELETE FROM sync_operations_wal WHERE operation_id='\(m2.operationId)';")
    let afterArchive = SQLiteConnection(dbPath: db.dbPath)
    defer { afterArchive.close() }
    try SyncDatabaseSchema.ensure(on: afterArchive)
    let moveTimeline = NamespaceAcceptanceTimeline(db: afterArchive, vaultId: vid)
    try require(try moveTimeline.hasUnresolvedDependency(operationId: secondOldSlotReuse.operationId),
        "Unknown archived MOVE-out dependency survives reopen")
    try require(try queue.claimWAL(operationId: secondOldSlotReuse.operationId) == nil, "Archived unknown move-out still blocks old destination reuse")

    do {
        _ = try service.exactOwnerRevision(predecessor: m.operationId, vaultId: vid, objectId: m.objectId, stableId: m.stableId, canonicalPath: m.sourcePath, baseETag: nil)
        throw StorageError.invalidOperation
    } catch StorageError.indeterminateMutation { }
    print("WAL namespace predecessor: stable identity, reused slot, durable order, parent ID, independent D passed")
}
