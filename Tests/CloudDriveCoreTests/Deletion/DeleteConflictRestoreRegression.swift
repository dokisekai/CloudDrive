import Foundation
import CloudDriveContracts
import CloudDrivePersistence

/// The replacement is a remote-only row, not a download, an upload, or
/// resurrection of the stable ID whose deletion Finder already acknowledged.
func runDeleteConflictRestoreProjectionRegression() throws {
    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw NSError(domain: "DeleteConflictRestoreRegression", code: 1,
                                     userInfo: [NSLocalizedDescriptionKey: message]) }
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("delete-conflict-restore-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = VFSDatabase(vaultId: "delete-conflict-restore", directory: root)
    try db.initialize(vaultId: "delete-conflict-restore", basePath: "/fixture")
    let old = "file_old.c9r", path = "/fixture/d/AA/old.c9r", name = "conflict.txt"
    try db.insertFile(id: old, name: name, parentId: "ROOT", size: 11, encryptedName: name, remotePath: path)
    let oldStable = try db.stableItemIdentifier(for: old)
    try db.hideAcceptedFileDeletion(objectId: old, stableId: oldStable, acceptanceToken: "old-delete", canonicalRemotePath: path)
    let new = FileMetadata(fileId: "file_pending_" + UUID().uuidString, name: name, parentId: "ROOT",
        isDirectory: false, syncStatus: .cloudOnly, remotePath: path, size: 123, etag: "\"v2\"", remoteETag: "\"v2\"")
    let newStable = "fp_" + UUID().uuidString
    // An accepted but occupied destination must never be republished.
    let reserved = try db.selectFileCreateKey(canonicalId: old, parentId: "ROOT", name: name, remotePath: path)
    var refused = false
    do {
        try db.restoreFileDeletionConflict(objectId: old, stableId: oldStable, acceptanceToken: "old-delete",
            replacement: new, replacementStableId: newStable)
    } catch { refused = true }
    try require(refused && (try db.fileSlotSnapshot(remotePath: path))?.reservation == reserved,
        "A pending independent local create must take priority over conflict restoration")

    // Independent second slot has no successor; publish the observed cloud version.
    let old2 = "file_second.c9r", path2 = "/fixture/d/AA/second.c9r"
    try db.insertFile(id: old2, name: "second.txt", parentId: "ROOT", size: 5, encryptedName: "second", remotePath: path2)
    let oldStable2 = try db.stableItemIdentifier(for: old2)
    try db.hideAcceptedFileDeletion(objectId: old2, stableId: oldStable2, acceptanceToken: "second-delete", canonicalRemotePath: path2)
    let replacement = FileMetadata(fileId: "file_pending_" + UUID().uuidString, name: "second.txt",
        parentId: "ROOT", isDirectory: false, syncStatus: .cloudOnly, remotePath: path2,
        size: 987, etag: "\"new\"", remoteETag: "\"new\"")
    try db.restoreFileDeletionConflict(objectId: old2, stableId: oldStable2, acceptanceToken: "second-delete",
        replacement: replacement, replacementStableId: newStable)
    db.close(); try db.open()
    try db.restoreFileDeletionConflict(objectId: old2, stableId: oldStable2, acceptanceToken: "second-delete",
        replacement: replacement, replacementStableId: newStable)
    try require(try db.isRetiredItemIdentifier(oldStable2), "Old Finder identity retired")
    try require((try db.listChildren(parentId: "ROOT")).map(\.id) == [replacement.fileId], "Only restored owner is visible")
    try require((try db.stableItemIdentifier(for: replacement.fileId)) == newStable, "Same durable new identity after reopening")
    try require((try db.getFile(id: replacement.fileId))?.size == replacement.size, "Fresh metadata")
    // A subsequent Finder delete can use the new owner's independent identity.
    try db.hideAcceptedFileDeletion(objectId: replacement.fileId, stableId: newStable,
        acceptanceToken: "new-delete", canonicalRemotePath: path2)
    try require(try db.isHiddenFileDeletion(objectId: replacement.fileId, stableId: newStable), "Explicit new deletion gets its own intent")
    print("DELETE CONFLICT RESTORE PROJECTION PASS: independent successor retained, fresh identity, reopen/replay, explicit new deletion")
}
