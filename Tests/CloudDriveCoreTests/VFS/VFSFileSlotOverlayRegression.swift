import Foundation
import CloudDriveContracts
import CloudDrivePersistence

private struct OverlayFailure: Error { let message: String }
func runVFSFileSlotOverlayRegression() throws {
    func require(_ condition: Bool, _ why: String) throws { if !condition { throw OverlayFailure(message: why) } }
    func rejects(_ body: () throws -> Void, _ why: String) throws {
        var rejected = false
        do { try body() } catch { rejected = true }
        try require(rejected, why)
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("vfs-slot-"+UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let db = VFSDatabase(vaultId: "slot-fixture", directory: root)
    try db.initialize(vaultId: "slot-fixture", basePath: "/fixture")
    let canonical = "file_fixture-name.c9r", path = "/fixture/d/AA/fixture-name.c9r", name = "same.txt"
    let acceptedAt = Date(timeIntervalSince1970: 100000)
    try db.insertFile(id: canonical, name: name, parentId: "ROOT", size: 11, encryptedName: name, remotePath: path, modifiedAt: acceptedAt)
    let aStable = try db.stableItemIdentifier(for: canonical)
    // Simulate a pre-overlay schema. Reopening the real database creates only
    // additive empty tables and cannot change the legacy stable ID.
    try db.connection.execute(sql: "DROP TABLE vfs_file_slot_prior_paths;")
    try db.connection.execute(sql: "DROP TABLE vfs_file_slot_owners;")
    try db.connection.execute(sql: "DROP TABLE vfs_file_slots;")
    db.close(); try db.open()
    try require((try db.stableItemIdentifier(for: canonical)) == aStable && (try db.fileSlotSnapshot(remotePath: path)) == nil,
                "Additive migration must not rewrite old identity or infer a slot from a path")
    try rejects({ try db.hideAcceptedFileDeletion(objectId: canonical, stableId: "wrong", acceptanceToken: "A-delete", canonicalRemotePath: path) }, "Wrong stable identity must not hide owner")
    try require((try db.listChildren(parentId: "ROOT")).contains { $0.id == canonical }, "Rejected hide keeps A visible")
    // Inject outer transaction failure after local projection. Both visibility
    // and ownership tables return to the old state.
    try rejects({try db.connection.withTransaction {
        try db.hideAcceptedFileDeletion(objectId: canonical, stableId: aStable, acceptanceToken: "A-delete", canonicalRemotePath: path)
        throw OverlayFailure(message: "Injected journal failure")
    }}, "Injected rollback")
    try require((try db.fileSlotSnapshot(remotePath: path)) == nil && (try db.listChildren(parentId: "ROOT")).contains { $0.id == canonical }, "Hide projection must roll back atomically")
    try db.hideAcceptedFileDeletion(objectId: canonical, stableId: aStable, acceptanceToken: "A-delete", canonicalRemotePath: path)
    let hidden = try db.fileSlotSnapshot(remotePath: path)
    try db.hideAcceptedFileDeletion(objectId: canonical, stableId: aStable, acceptanceToken: "A-delete", canonicalRemotePath: path)
    try require(hidden == (try db.fileSlotSnapshot(remotePath: path)) && (try db.isHiddenFileDeletion(objectId: canonical, stableId: aStable)) && (try db.getFile(id: canonical)) != nil && (try db.listChildren(parentId: "ROOT")).isEmpty,
                "Exact-token replay idempotent, A hidden but stable row retained for receipt")
    try rejects({try db.hideAcceptedFileDeletion(objectId: canonical, stableId: aStable, acceptanceToken: "wrong-token", canonicalRemotePath: path)}, "Different hide token must fail")
    let b = try db.selectFileCreateKey(canonicalId: canonical, parentId: "ROOT", name: name, remotePath: path)
    try require(b.hasPrefix("file_pending_") && b != canonical && (try db.getFile(id: b)) == nil && (try db.listChildren(parentId: "ROOT")).isEmpty,
                "Reservation must be unpublished and independent of deterministic ciphertext key")
    db.close(); try db.open()
    try require((try db.selectFileCreateKey(canonicalId: canonical, parentId: "ROOT", name: name, remotePath: path)) == b,
                "Crash before acceptance reuses exact unpublished reservation")
    let bStable = "fp_" + UUID().uuidString
    try rejects({ _ = try db.insertCreateAcceptance(id: "file_pending_wrong", name: name, parentId: "ROOT", size: 22, remotePath: path,
                                    modifiedAt: acceptedAt, expectedStableId: "fp_wrong", token: "wrong-create") }, "Unreserved key must not publish")
    try require((try db.getFile(id: "file_pending_wrong")) == nil && (try db.fileSlotSnapshot(remotePath: path))?.reservation == b,
                "Wrong reservation transaction must roll back VFS row and preserve correct key")
    _ = try db.insertCreateAcceptance(id: b, name: name, parentId: "ROOT", size: 22, remotePath: path,
                                    modifiedAt: acceptedAt, expectedStableId: bStable, token: "B-create")
    _ = try db.insertCreateAcceptance(id: b, name: name, parentId: "ROOT", size: 22, remotePath: path,
                                    modifiedAt: acceptedAt, expectedStableId: bStable, token: "B-create")
    try require((try db.listChildren(parentId: "ROOT")).map(\.id) == [b] && (try db.fileSlotSnapshot(remotePath: path))?.visibleOwner == b && (try db.resolveItemIdentifier(aStable)) == canonical,
                "B visible; hidden A still resolves privately to receipt owner")
    try rejects({ _ = try db.selectFileCreateKey(canonicalId: canonical, parentId: "ROOT", name: name, remotePath: path) }, "Visible owner must not be reused by new create")
    try require((try db.selectFileCreateKey(canonicalId: canonical, parentId: "ROOT", name: name, remotePath: path, requestedStableId: bStable)) == b,
                "Exact stable ID may retry its own acceptance")
    try db.hideAcceptedFileDeletion(objectId: b, stableId: bStable, acceptanceToken: "B-delete", canonicalRemotePath: path)
    let c = try db.selectFileCreateKey(canonicalId: canonical, parentId: "ROOT", name: name, remotePath: path)
    let cStable = "fp_"+UUID().uuidString
    _ = try db.insertCreateAcceptance(id: c, name: name, parentId: "ROOT", size: 33, remotePath: path,
                                    modifiedAt: acceptedAt, expectedStableId: cStable, token: "C-create")
    try require(Set([canonical,b,c]).count == 3 && Set([aStable,bStable,cStable]).count == 3 && (try db.listChildren(parentId: "ROOT")).map(\.id) == [c],
                "A/B hidden and only C visible, identities isolated")
    let remote = VirtualFileItem(id: canonical, name: name, isDirectory: false, size: 11, modifiedAt: acceptedAt,
        parentId: "ROOT", syncStatus: .synced, remotePath: path, etag: "\"old-strong\"")
    let oldA = try db.reconcileUploadedItem(oldId: canonical, item: remote, expectedSourceStableId: aStable)
    let oldB = try db.reconcileUploadedItem(oldId: b, item: remote, expectedSourceStableId: bStable)
    try require(oldA.currentItem.id == canonical && oldB.currentItem.id == b && !oldA.didReconcile && !oldB.didReconcile && (try db.getFile(id: c))?.size == 33,
                "Late A/B receipts must retain original owner/local key, never rekey or alter C")
    try rejects({ _ = try db.reconcileUploadedItem(oldId: b, item: remote, expectedSourceStableId: cStable) }, "Foreign stable receipt must reject")
    try rejects({ try db.insertFile(id: canonical, name: name, parentId: "ROOT", size: 99, encryptedName: name, remotePath: path) }, "Ordinary positive listing must not revive A over C")
    try db.deleteFile(id: canonical); try db.deleteFile(id: b)
    try db.hideAcceptedFileDeletion(objectId: canonical, stableId: aStable, acceptanceToken: "A-delete", canonicalRemotePath: path)
    try require((try db.getFile(id: canonical)) == nil && (try db.getFile(id: b)) == nil && (try db.listChildren(parentId: "ROOT")).map(\.id) == [c] && (try db.isHiddenFileDeletion(objectId: canonical, stableId: aStable)),
                "Exact retirement must never change visible C, and the old accepted token remains idempotent")
    try rejects({ _ = try db.reconcileUploadedItem(oldId: canonical, item: remote, expectedSourceStableId: aStable) }, "Retired receipt cannot resurrect A")
    let latest = try db.reconcileUploadedItem(oldId: c, item: remote, expectedSourceStableId: cStable)
    try require(latest.currentItem.id == c && (try db.fileSlotSnapshot(remotePath: path))?.activeHiddenOwners == 0,
                "Latest confirmed owner stays local, canonical path remains only a remote address")
    let targetPath = "/fixture/d/AA/relocated.c9r", targetCanonical = "file_relocated.c9r"
    func relocate(_ destination: String = targetPath) throws {
        try db.moveManagedFileOwner(id: c, expectedStableId: cStable, oldRemotePath: path,
            newCanonicalId: targetCanonical, newParentId: "ROOT", newName: "moved.txt", newRemotePath: destination)
    }
    try db.insertFile(id: targetCanonical, name: "moved.txt", parentId: "ROOT", size: 77,
                      encryptedName: "moved.txt", remotePath: targetPath)
    try rejects({try relocate()}, "Destination collision must block managed relocation")
    try db.deleteFile(id: targetCanonical)
    try rejects({ try db.connection.withTransaction {
        try relocate(); throw OverlayFailure(message: "Injected relocation journal interruption")
    }}, "Managed relocation transaction must roll back")
    try require((try db.fileSlotSnapshot(remotePath: path))?.visibleOwner == c && (try db.fileSlotSnapshot(remotePath: targetPath)) == nil,
                "Rollback keeps previous current presentation")
    try relocate(); try relocate()
    try require((try db.getFile(id: c))?.remotePath == targetPath && (try db.fileSlotSnapshot(remotePath: path))?.visibleOwner == nil &&
                (try db.fileSlotSnapshot(remotePath: targetPath))?.visibleOwner == c && (try db.resolveItemIdentifier(cStable)) == c,
                "Managed relocation preserves owner ID, stable identity, and exact slot mapping")
    let priorReceipt = try db.reconcileUploadedItem(oldId: c, item: remote, expectedSourceStableId: cStable)
    try require(priorReceipt.currentItem.remotePath == targetPath && priorReceipt.currentItem.syncStatus == .pendingMove,
                "Late source PUT receipt must preserve accepted MOVE presentation")
    try db.moveManagedFileOwner(id:c, expectedStableId:cStable, oldRemotePath:targetPath,
        newCanonicalId:canonical,newParentId:"ROOT",newName:name,newRemotePath:path)
    try require((try db.getFile(id:c))?.remotePath == path && (try db.resolveItemIdentifier(cStable)) == c,
                "Return movement retains local identity, no canonical rekey")
    try db.hideAcceptedFileDeletion(objectId: c, stableId: cStable, acceptanceToken: "C-delete", canonicalRemotePath: path)
    let d = try db.selectFileCreateKey(canonicalId: canonical, parentId: "ROOT", name: name, remotePath: path)
    try require(Set([canonical,b,c,d]).count == 4, "Fourth generation must be independent")
    db.close(); try db.open()
    try require((try db.selectFileCreateKey(canonicalId: canonical, parentId: "ROOT", name: name, remotePath: path)) == d,
                "Reopen preserves D reservation and no stale visibility")
    let other = VFSDatabase(vaultId: "other", directory: root.appendingPathComponent("other"))
    try other.initialize(vaultId: "other", basePath: "/fixture")
    try require((try other.selectFileCreateKey(canonicalId: canonical, parentId: "ROOT", name: name, remotePath: path)) == canonical,
                "Other vault same ciphertext path has independent namespace")
    print("SLOT OVERLAY PASS additive migration, transactional hide rollback, exact token, crash reservation, A/B/C/D, late receipt, retirement, vault isolation")
}
