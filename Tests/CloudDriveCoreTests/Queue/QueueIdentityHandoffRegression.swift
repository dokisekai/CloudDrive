import Foundation
@testable import CloudDriveSync
import CloudDriveContracts

func runQueueIdentityHandoffRegression() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("queue-identity-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let queue = OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.db"))
    func require(_ result: Bool, _ label: String) throws {
        guard result else { print("FAIL: " + label); throw StorageError.invalidOperation }
    }
    func upload(_ path: String, owner: String?, etag: String? = nil) throws -> SyncQueueItem {
        try queue.enqueuePersistent(.upload(fileId: path, localPath: "/fixture/source", remotePath: path), expectedETag: etag, vaultId: "fixture", sourceStableId: owner)
    }
    func row(_ id: String) -> SyncQueueItem? { queue.getAllItems().first { $0.id == id } }
    let first = try upload("/same", owner: "A", etag: "\"base\"")
    let second = try upload("/same", owner: "A", etag: "\"base\"")
    let recreated = try upload("/same", owner: "B")
    let independent = try upload("/other", owner: "D")
    _ = try queue.completeItem(id: first.id, fileId: "/same", etag: "\"a1\"")
    try require(row(second.id)?.expectedETag == "\"a1\"" && row(recreated.id)?.expectedETag == nil && row(independent.id)?.expectedETag == nil, "A completion hands off only A generation")
    _ = try queue.completeItem(id: second.id, fileId: "/same", etag: "\"a2\"")
    try require(row(recreated.id)?.expectedETag == nil && row(recreated.id)?.isPermanentFailure != true, "same-name B create does not inherit A revision")
    _ = try queue.completeItem(id: first.id, fileId: "/same", etag: "\"late-a\"")
    try require(row(recreated.id)?.expectedETag == nil, "missing predecessor replay cannot rewrite B")
    let deletion = try queue.enqueuePersistent(.delete(fileId: "/same", remotePath: "/same"), expectedETag: "\"b\"", vaultId: "fixture", sourceStableId: "B")
    let final = try upload("/same", owner: "C")
    _ = try queue.completeItem(id: recreated.id, fileId: "/same", etag: "\"b1\"")
    try require(row(deletion.id)?.expectedETag == "\"b1\"" && row(final.id)?.expectedETag == nil, "B delete uses B only; C remains create-if-absent")
    _ = try queue.completeItem(id: deletion.id, fileId: "/same", etag: nil)
    try require(row(final.id)?.expectedETag == nil, "delete never supplies revision to new C")
    let canceled = try upload("/cancel", owner: "old", etag: "\"baseline\"")
    let afterCancel = try upload("/cancel", owner: "new")
    _ = try queue.removeUnstartedItemsPersistent(ids: [canceled.id])
    try require(row(afterCancel.id)?.expectedETag == nil, "cancelled identity cannot hand off to replacement")
    let unknown = try upload("/ambiguous", owner: "A", etag: "\"base\"")
    let unbound = try upload("/ambiguous", owner: nil, etag: "\"old\"")
    _ = try queue.completeItem(id: unknown.id, fileId: "/ambiguous", etag: "\"verified\"")
    try require(row(unbound.id)?.expectedETag == "\"old\"" && row(unbound.id)?.isPermanentFailure == true, "unknown identity retained for review")
    let rename = try upload("/source", owner: "M", etag: "\"base\"")
    let target = try queue.enqueuePersistent(.move(itemId: "/moved", sourceRemotePath: "/source", targetRemotePath: "/moved"), expectedETag: "\"base\"", vaultId: "fixture", sourceStableId: "M")
    let reused = try upload("/source", owner: "N")
    let replacement = VirtualFileItem(id: "/moved", name: "moved", isDirectory: false, size: 0, modifiedAt: Date(), parentId: "ROOT", remotePath: "/moved")
    _ = try queue.completeItem(id: rename.id, fileId: "/source", etag: "\"m\"", replacement: replacement)
    try require(row(target.id)?.expectedETag == "\"m\"" && row(reused.id)?.operation.fileId == "/source" && row(reused.id)?.expectedETag == nil, "rename does not rewrite new owner")
    // Legacy reset/cleanup only releases ordering; trigger does not propagate old tags.
    let obsolete = try upload("/cleanup", owner: "old", etag: "\"obsolete\"")
    let next = try upload("/cleanup", owner: "new")
    try queue.removeItemsPersistent(ids: [obsolete.id])
    try require(row(next.id)?.expectedETag == nil, "cleanup trigger does not carry revision")
    print("Queue identity handoff: same owner, A/B/C reuse, late/missing receipt, cancellation, unknown, rename, cleanup passed")
}
