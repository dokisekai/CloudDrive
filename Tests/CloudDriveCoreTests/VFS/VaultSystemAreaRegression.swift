import Foundation
import CloudDriveCore

private enum SystemAreaTestError: Error { case injected, invariant(String) }

private final class SystemAreaMemoryBackend: VaultSystemAreaBackend {
    var plan: VaultSystemAreaPlan?
    var children: [String: [VirtualFileItem]] = ["ROOT": []]
    var markerBytes: [String: Data] = [:]
    var writes = 0
    var directoryCreateCount = 0
    var failAfterDirectoryCreation: Int?
    var failBeforeMarker = false
    var listingFails = false
    func loadPlan() throws -> VaultSystemAreaPlan? { plan }
    func savePlan(_ next: VaultSystemAreaPlan, replacing expected: VaultSystemAreaPlan?) throws {
        guard plan == expected || plan == next else { throw VaultSystemAreaError.planChanged }
        plan = next
    }
    func list(_ directoryID: String) async throws -> [VirtualFileItem] {
        if listingFails { throw VaultSystemAreaError.incompleteListing }
        return children[directoryID] ?? []
    }
    @discardableResult func addDirectory(_ name: String, parent: String, id: String = UUID().uuidString) -> VirtualFileItem {
        let item = VirtualFileItem(id: id, name: name, isDirectory: true, size: 0, modifiedAt: Date(), parentId: parent)
        children[parent, default: []].append(item); children[id, default: []] = []
        return item
    }
    func createDirectory(name: String, parentID: String, expectedID: String) async throws -> VirtualFileItem {
        if let existing = children[parentID]?.first(where: { $0.name == name }) {
            guard existing.id == expectedID else { throw VaultSystemAreaError.collision }
            return existing
        }
        let item = addDirectory(name, parent: parentID, id: expectedID)
        writes += 1; directoryCreateCount += 1
        if failAfterDirectoryCreation == directoryCreateCount { failAfterDirectoryCreation = nil; throw SystemAreaTestError.injected }
        return item
    }
    func readMarker(_ item: VirtualFileItem) async throws -> Data {
        guard let data = markerBytes[item.id] else { throw SystemAreaTestError.injected }
        return data
    }
    func writeMarker(_ data: Data, parentID: String) async throws {
        if failBeforeMarker { failBeforeMarker = false; throw SystemAreaTestError.injected }
        guard children[parentID]?.contains(where: { $0.name == VaultSystemAreaLayout.markerName }) != true else { throw VaultSystemAreaError.collision }
        let id = UUID().uuidString
        children[parentID, default: []].append(VirtualFileItem(id: id, name: VaultSystemAreaLayout.markerName, isDirectory: false, size: Int64(data.count), modifiedAt: Date(), parentId: parentID))
        markerBytes[id] = data; writes += 1
    }
}

func runVaultSystemAreaRegressionTests() async throws {
    func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw SystemAreaTestError.invariant(message) }
    }
    func mustReject(_ body: () async throws -> Void) async throws {
        do { try await body() }
        catch { return }
        throw SystemAreaTestError.invariant("Expected fail-closed rejection")
    }
    let fresh = SystemAreaMemoryBackend()
    let layout = try await VaultSystemAreaProvisioner.ensure(fresh)
    try layout.validate()
    try require(fresh.writes == 6 && fresh.plan == VaultSystemAreaPlan(layout: layout, committed: true), "Five directories and one marker, committed last")
    let reread = try await VaultSystemAreaProvisioner.ensure(fresh)
    try require(reread == layout && fresh.writes == 6, "Idempotent reopen never rewrites marker or directory")
    // A second device without local state adopts only a verified marker and all
    // exact directory IDs; no remote writes or creation by name.
    let second = SystemAreaMemoryBackend(); second.children = fresh.children; second.markerBytes = fresh.markerBytes
    let adopted = try await VaultSystemAreaProvisioner.discover(second)
    try require(adopted == layout && second.plan?.committed == true && second.writes == 0, "Validated cross-device adoption")
    let foreign = SystemAreaMemoryBackend(); _ = foreign.addDirectory(VaultSystemAreaLayout.rootName, parent: "ROOT")
    try await mustReject { _ = try await VaultSystemAreaProvisioner.ensure(foreign) }
    try require(foreign.writes == 0 && foreign.plan == nil, "Unmarked foreign root is untouched")
    let foreignDiscovered = try await VaultSystemAreaProvisioner.discover(foreign)
    try require(foreignDiscovered == nil && foreign.writes == 0 && foreign.plan == nil, "Read-only discovery leaves unmarked directory untouched")
    let partial = SystemAreaMemoryBackend(); partial.failAfterDirectoryCreation = 2
    try await mustReject { _ = try await VaultSystemAreaProvisioner.ensure(partial) }
    guard let prepared = partial.plan else { throw SystemAreaTestError.invariant("Missing creation intent") }
    try require(!prepared.committed && partial.writes == 2, "Prepared intent exists before partial remote creation")
    let resumed = try await VaultSystemAreaProvisioner.ensure(partial)
    try require(resumed == prepared.layout && partial.writes == 6 && partial.plan?.committed == true, "Partial init reuses original IDs")
    let markerFailure = SystemAreaMemoryBackend(); markerFailure.failBeforeMarker = true
    try await mustReject { _ = try await VaultSystemAreaProvisioner.ensure(markerFailure) }
    try require(markerFailure.writes == 5 && markerFailure.plan?.committed == false, "Marker failure leaves exact provisioned directories uncommitted")
    _ = try await VaultSystemAreaProvisioner.ensure(markerFailure)
    try require(markerFailure.writes == 6 && markerFailure.plan?.committed == true, "Marker retry writes only missing file")
    let lost = SystemAreaMemoryBackend(); lost.children = fresh.children; lost.markerBytes = fresh.markerBytes; lost.plan = fresh.plan
    lost.children[layout.trashID]?.removeAll(where: { $0.id == layout.objectsID })
    try await mustReject { _ = try await VaultSystemAreaProvisioner.ensure(lost) }
    try require(lost.writes == 0, "Established missing trash bucket never silently regenerated")
    let unverified = SystemAreaMemoryBackend(); unverified.children = lost.children; unverified.markerBytes = lost.markerBytes
    try await mustReject { _ = try await VaultSystemAreaProvisioner.ensure(unverified) }
    try require(unverified.plan == nil && unverified.writes == 0, "Invalid cross-device marker tree cannot be adopted")
    let incompatible = SystemAreaMemoryBackend(); incompatible.children = fresh.children; incompatible.markerBytes = fresh.markerBytes
    guard let markerID = incompatible.children[layout.rootID]?.first(where: { $0.name == VaultSystemAreaLayout.markerName })?.id,
          let validBytes = incompatible.markerBytes[markerID] else { throw SystemAreaTestError.invariant("Missing marker") }
    incompatible.markerBytes[markerID] = Data(repeating: 0x20, count: validBytes.count)
    try await mustReject { _ = try await VaultSystemAreaProvisioner.ensure(incompatible) }
    try require(incompatible.writes == 0 && incompatible.plan == nil, "Malformed marker is untouched")
    let unavailable = SystemAreaMemoryBackend(); unavailable.listingFails = true
    try await mustReject { _ = try await VaultSystemAreaProvisioner.ensure(unavailable) }
    try require(unavailable.writes == 0 && unavailable.plan == nil, "Incomplete listing is never absence proof")
    try require(VaultSystemAreaLayout.isReservedRootName(".CloudDrive-System", parentID: "ROOT") && !VaultSystemAreaLayout.isReservedRootName(".clouddrive-system", parentID: UUID().uuidString) && !VaultSystemAreaLayout.isReservedRootName(".git", parentID: "ROOT"), "Only reserved logical root, not arbitrary dot folders")
    // Exercise the real Cryptomator format and VFS adapter against a fresh disposable
    // filesystem-backed vault, independent from user production vaults.
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("cd-system-area-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let writer = VirtualFileSystem()
    let reader = VirtualFileSystem()
    defer { writer.lock(); reader.lock(); try? FileManager.default.removeItem(at: root) }
    let environment = ProcessInfo.processInfo.environment
    let fixturePort = environment["CD_SYSTEM_AREA_WEBDAV_PORT"].flatMap(Int.init)
    let path: String, physicalRoot: URL?
    if let fixturePort, let fixturePath = environment["CD_SYSTEM_AREA_WEBDAV_ROOT"],
       (1024...65535).contains(fixturePort), (fixturePath.hasPrefix("/private/tmp/cd-system-area-dav.") ||
        (fixturePath.hasPrefix("/private/tmp/clouddrive-concurrent-fault-") && fixturePath.hasSuffix("/vault-system-area"))) {
        let config = WebDAVStorageConfig(baseURL: "http://127.0.0.1:\(fixturePort)", username: "fixture", password: "fixturepass")
        writer.configureStorage(client: WebDAVStorageClient(config: config))
        reader.configureStorage(client: WebDAVStorageClient(config: config))
        path = "/system-area-fixture"
        physicalRoot = URL(fileURLWithPath: fixturePath)
    } else {
        writer.configureStorage(client: LocalStorageClient())
        reader.configureStorage(client: LocalStorageClient())
        path = root.appendingPathComponent("system-area-fixture").path
        physicalRoot = nil
    }
    // Only a freshly created, independently proven local fault proxy may be
    // controlled by this optional regression. No real WebDAV service is stopped.
    let faultRuleURL: URL? = {
        guard let physicalRoot, physicalRoot.path.hasPrefix("/private/tmp/clouddrive-concurrent-fault-"),
              physicalRoot.lastPathComponent == "vault-system-area",
              let rule = environment["CD_SYSTEM_AREA_FAULT_RULE"] else { return nil }
        let expected = physicalRoot.deletingLastPathComponent().appendingPathComponent("fault-control/rule.json")
        guard expected.path == rule else { return nil }
        return expected
    }()
    func setOffline(_ offline: Bool) throws {
        guard let faultRuleURL else { return }
        let rule: [String: Any] = ["mode": offline ? "reject-before" : "pass",
            "method": "*", "path_regex": ".*", "remaining": offline ? 100 : 0, "seconds": 1]
        try JSONSerialization.data(withJSONObject: rule).write(to: faultRuleURL, options: .atomic)
    }
    defer { try? setOffline(false) }
    let password = "CloudDrive-Synthetic-SystemArea-2026!"
    let writerVaultID = UUID().uuidString
    _ = try await writer.initializeVault(name: "system-area-fixture", password: password, storagePath: path, vaultId: writerVaultID)
    let ordinary = try await writer.createDirectory(name: "ordinary", parentId: "ROOT")
    let similarlyNamed = try await writer.createDirectory(name: VaultSystemAreaLayout.rootName, parentId: ordinary.id)
    let before = try await writer.listOnlineDirectory(directoryId: "ROOT")
    try require(!before.contains(where: { $0.name == VaultSystemAreaLayout.rootName }), "Opening and normal listing do not provision management area")
    // Native Finder can initiate several Trash moves simultaneously before
    // the management area exists. Both requests must settle against the
    // same durable intent; the previous CAS-only admission threw planChanged.
    async let firstArea = writer.ensureSystemArea()
    async let secondArea = writer.ensureSystemArea()
    async let thirdArea = writer.ensureSystemArea()
    let (actualLayout, secondLayout, thirdLayout) = try await (firstArea, secondArea, thirdArea)
    try require(actualLayout == secondLayout && actualLayout == thirdLayout,
                "Concurrent first-use provisioning converges to one layout")
    let actualRoots = try await writer.listOnlineDirectory(directoryId: "ROOT")
    try require(actualRoots.filter { $0.name == VaultSystemAreaLayout.rootName }.count == 1,
                "Concurrent first-use provisioning does not duplicate the management root")
    guard let actualRoot = actualRoots.first(where: { $0.id == actualLayout.rootID }) else { throw SystemAreaTestError.invariant("Missing real root") }
    let actualHidden = try writer.isManagedSystemItem(actualRoot)
    let unrelatedHidden = try writer.isManagedSystemItem(similarlyNamed)
    let objectsHidden = try writer.isManagedSystemDirectory(actualLayout.objectsID)
    try require(actualHidden && !unrelatedHidden && objectsHidden, "Protection follows exact root ancestry, not the names of user folders")
    try await mustReject { try writer.requireUserSystemAreaDestination(parentID: actualLayout.objectsID, name: "x") }
    try await mustReject { try writer.requireUserSystemAreaDestination(parentID: "ROOT", name: VaultSystemAreaLayout.rootName) }
    try writer.requireUserSystemAreaDestination(parentID: ordinary.id, name: VaultSystemAreaLayout.rootName)
    let marker = try await writer.listOnlineDirectory(directoryId: actualLayout.rootID).first(where: { $0.name == VaultSystemAreaLayout.markerName })
    guard let markerPath = marker?.remotePath else { throw SystemAreaTestError.invariant("Missing real marker ciphertext") }
    let markerFile = physicalRoot.map { $0.appendingPathComponent(String(markerPath.drop(while: { $0 == "/" }))) } ?? URL(fileURLWithPath: markerPath)
    let rawVault = physicalRoot.map { $0.appendingPathComponent(String(path.drop(while: { $0 == "/" }))) } ?? URL(fileURLWithPath: path)
    let ciphertext = try Data(contentsOf: markerFile)
    try require(!ciphertext.isEmpty && ciphertext.range(of: Data(VaultSystemAreaLayout.formatIdentifier.utf8)) == nil, "Marker is encrypted by ordinary Cryptomator format")
    try require(!FileManager.default.fileExists(atPath: rawVault.appendingPathComponent(VaultSystemAreaLayout.rootName).path), "No plaintext management folder at raw vault root")
    try await reader.unlockVault(password: password, storagePath: path, vaultId: UUID().uuidString)
    let actualAdopted = try await reader.discoverSystemArea()
    try require(actualAdopted == actualLayout, "Independent unlocked VFS adopts exactly the same encrypted management area")
    // Recovery record is an ordinary encrypted document, with immutable cloud
    // metadata and a separate local durable state. Repeated intent must not
    // produce duplicate entries or move any original bytes.
    let directoryStable = try writer.stableItemIdentifier(for: ordinary.id)
    guard let currentDirectory = try writer.getItem(id: ordinary.id) else { throw SystemAreaTestError.invariant("Missing user directory") }
    let directoryIntent = try await writer.prepareSystemTrash(currentDirectory, stableID: directoryStable)
    let replayedIntent = try await writer.prepareSystemTrash(currentDirectory, stableID: directoryStable)
    try require(directoryIntent == replayedIntent && directoryIntent.phase == .prepared, "One immutable recovery record per accepted object")
    let cloudRecords = try await writer.listOnlineDirectory(directoryId: actualLayout.recordsID)
    try require(cloudRecords.count == 1 && cloudRecords.first?.name == directoryIntent.record.recordName, "Recovery record exists within encrypted records folder only")
    let originalStillExists = try await writer.listOnlineDirectory(directoryId: "ROOT").contains(where: { $0.id == ordinary.id })
    try require(originalStillExists, "Preparing a recovery record does not detach the source")
    try await mustReject { _ = try directoryIntent.transitioning(to: .purged, in: actualLayout) }
    let moving = try directoryIntent.transitioning(to: .movingToTrash, in: actualLayout)
    let trashed = try moving.transitioning(to: .trashed, in: actualLayout)
    let restoring = try trashed.transitioning(to: .restoring, in: actualLayout)
    try await mustReject { _ = try restoring.transitioning(to: .purging, in: actualLayout) }
    try await mustReject { _ = try trashed.transitioning(to: .restoring, restoreParent: actualLayout.objectsID, in: actualLayout) }
    let restored = try restoring.transitioning(to: .restored, in: actualLayout)
    try require(restored.restoreName == ordinary.name && restored.restoreParentID == ordinary.parentId, "Restore default name and parent are from the immutable record")
    if fixturePort != nil {
        print("SYSTEM AREA CORE: moving directory")
        let movedDir = try await writer.movePreparedSystemTrash(stableID: directoryStable)
        try require(movedDir.phase == .trashed, "Actual WebDAV directory enters managed trash")
        let movedDirID = try writer.resolveItemIdentifier(directoryStable)
        try require(movedDirID == ordinary.id, "Directory ID and subtree are preserved")
        let nestedAfterMove = try await writer.listOnlineDirectory(directoryId: movedDirID)
        try require(nestedAfterMove.contains(where: { $0.id == similarlyNamed.id }), "Actual moved directory keeps nested identity")
        print("SYSTEM AREA CORE: restoring directory")
        let returnedDir = try await writer.restorePreparedSystemTrash(stableID: directoryStable)
        try require(returnedDir.phase == .restored, "Actual WebDAV directory returns to original parent")
        print("SYSTEM AREA CORE: directory restored, creating source file")
        let payload = root.appendingPathComponent("synthetic.txt"); let content = Data("unique retained ciphertext bytes\n".utf8); try content.write(to: payload)
        _ = try await writer.uploadFileForSync(localURL: payload, name: "restore.txt", parentId: "ROOT", expectedETag: nil, progress: nil)
        let listed = try await writer.listOnlineDirectory(directoryId: "ROOT")
        guard let original = listed.first(where: { $0.name == "restore.txt" }), let originalPath = original.remotePath,
              let physicalRoot else { throw SystemAreaTestError.invariant("Missing original test file") }
        let beforeCipher = try Data(contentsOf: physicalRoot.appendingPathComponent(String(originalPath.drop(while: { $0 == "/" }))))
        let stable = try writer.stableItemIdentifier(for: original.id)
        // Reproduce the actual legacy WebDAV metadata shape: a bare confirmed
        // revision and the same quoted remote validator. No version change.
        guard var legacyMetadata = try writer.syncManager.getMetadataPersistent(fileId: original.id),
              let strong = ContentRevision.canonicalStrongETag(legacyMetadata.remoteETag ?? legacyMetadata.etag) else {
            throw SystemAreaTestError.invariant("Missing verified source revision for legacy trash fixture")
        }
        legacyMetadata.etag = String(strong.dropFirst().dropLast())
        legacyMetadata.remoteETag = strong
        try writer.syncManager.updateMetadataPersistent(legacyMetadata)
        print("SYSTEM AREA CORE: preparing file with legacy ETag")
        guard let fileSnapshot = try writer.getItem(id: writer.resolveItemIdentifier(stable)) else { throw SystemAreaTestError.invariant("Missing current file snapshot") }
        let preparedFile = try await writer.prepareSystemTrash(fileSnapshot, stableID: stable)
        if faultRuleURL != nil {
            print("SYSTEM AREA CORE: offline before move")
            try setOffline(true)
            try await mustReject { _ = try await writer.movePreparedSystemTrash(stableID: stable) }
            try setOffline(false)
            let afterFault = try writer.trashIntent(stableID: stable)
            let retained = try writer.getItem(id: writer.resolveItemIdentifier(stable))
            try require(afterFault == preparedFile && retained?.parentId == original.parentId && retained?.name == original.name,
                        "Rejected offline move retains source and exact prepared recovery record")
        }
        print("SYSTEM AREA CORE: moving file")
        let movedFile = try await writer.movePreparedSystemTrash(stableID: stable)
        try require(movedFile.phase == .trashed && movedFile.record == preparedFile.record, "Actual WebDAV file enters trash after durable record")
        guard let object = try writer.getItem(id: writer.resolveItemIdentifier(stable)), let objectPath = object.remotePath else { throw SystemAreaTestError.invariant("Missing relocated file") }
        let afterCipher = try Data(contentsOf: physicalRoot.appendingPathComponent(String(objectPath.drop(while: { $0 == "/" }))))
        try require(beforeCipher == afterCipher, "Moving file to trash does not re-encrypt or upload different content")
        if faultRuleURL != nil {
            print("SYSTEM AREA CORE: offline before restore")
            try setOffline(true)
            try await mustReject { _ = try await writer.restorePreparedSystemTrash(stableID: stable) }
            try setOffline(false)
            let afterFault = try writer.trashIntent(stableID: stable)
            try require(afterFault == movedFile, "Offline restore retains the exact trashed intent")
            let stillTrashed = try await writer.systemTrashItems()
            try require(stillTrashed.count == 1 && stillTrashed.first?.id == object.id,
                        "Offline restore leaves the original payload recoverable")
        }
        print("SYSTEM AREA CORE: reopening writer with a live trash record")
        // A new unlock must rehydrate the same durable intent, never invent
        // a new stable identity or re-upload the payload.
        writer.lock()
        try await writer.unlockVault(password: password, storagePath: path, vaultId: writerVaultID)
        let reopenedIntent = try writer.trashIntent(stableID: stable)
        try require(reopenedIntent == movedFile, "Same-device reopen preserves exact phase, entry and stable identity")
        let reopenedItems = try await writer.systemTrashItems()
        let reopenedID = try writer.resolveItemIdentifier(stable)
        try require(reopenedItems.count == 1 && reopenedItems.first?.id == reopenedID, "Reopened writer enumerates the same Trash object")
        let repeatedMove = try await writer.movePreparedSystemTrash(stableID: stable)
        try require(repeatedMove == movedFile, "Duplicate accepted Trash callback after reopen is idempotent")
        // Force a collision without altering the original payload. Restoring
        // to this occupied name must not overwrite the unrelated new object.
        let collision = try await writer.createDirectory(name: "restore.txt", parentId: "ROOT")
        try await mustReject { _ = try await writer.restorePreparedSystemTrash(stableID: stable) }
        let remoteCollision = try await writer.listOnlineDirectory(directoryId: "ROOT")
        let collisionIntent = try writer.trashIntent(stableID: stable)
        try require(remoteCollision.contains(where: { $0.id == collision.id }) && collisionIntent?.phase == .trashed,
                    "Occupied original name preserves both restored candidate and cloud conflict")
        _ = try await writer.moveItemValidatingDirectory(itemId: collision.id, newParentId: "ROOT", newName: "collision-preserved") { _ in }
        // Directory move may be accepted before the physical pointer settles.
        // Poll only this synthetic conflict until the original slot is absent.
        let deadline = ContinuousClock.now.advanced(by: .seconds(25))
        guard let strictProvider = writer.activeProvider as? EncryptedVFSProvider else { throw SystemAreaTestError.invariant("Missing encrypted provider") }
        while true {
            if try !writer.syncManager.hasUnsettledMove(fileId: collision.id),
               let complete = try? await strictProvider.listVerifiedOnlineDirectory(directoryId: "ROOT"),
               !complete.contains(where: { $0.name == "restore.txt" }),
               complete.contains(where: { $0.id == collision.id && $0.name == "collision-preserved" }) { break }
            guard ContinuousClock.now < deadline else { throw SystemAreaTestError.invariant("Conflict relocation did not settle with a complete listing") }
            writer.processSyncQueue()
            try await Task.sleep(nanoseconds: 200_000_000)
        }
        print("SYSTEM AREA CORE: restoring file")
        let returnedFile = try await writer.restorePreparedSystemTrash(stableID: stable)
        try require(returnedFile.phase == .restored, "Actual WebDAV restore committed")
        guard let final = try writer.getItem(id: writer.resolveItemIdentifier(stable)), let finalPath = final.remotePath else { throw SystemAreaTestError.invariant("Missing restored file") }
        let finalCipher = try Data(contentsOf: physicalRoot.appendingPathComponent(String(finalPath.drop(while: { $0 == "/" }))))
        try require(final.name == original.name && final.parentId == original.parentId && beforeCipher == finalCipher, "Restore keeps same stable identity, original path and exact ciphertext")
        print("SYSTEM AREA CORE: retiring restored records")
        try await writer.retireSystemTrashRecord(stableID: stable, entryID: returnedFile.record.entryID)
        try await writer.retireSystemTrashRecord(stableID: directoryStable, entryID: returnedDir.record.entryID)
        let noRestoredRecords = try await writer.listOnlineDirectory(directoryId: actualLayout.recordsID).isEmpty
        try require(noRestoredRecords, "Restoration retires only the corresponding records after target proof")
        print("SYSTEM AREA CORE: repeat trash and permanent file purge")
        let secondFile = try await writer.prepareSystemTrash(final, stableID: stable)
        try require(secondFile.record.entryID != preparedFile.record.entryID, "Re-trashing the same stable identity uses an independent UUID")
        try await mustReject { try await writer.retireSystemTrashRecord(stableID: stable, entryID: preparedFile.record.entryID) }
        _ = try await writer.movePreparedSystemTrash(stableID: stable)
        let purgedFile = try await writer.purgePreparedSystemTrash(stableID: stable)
        try require(purgedFile.phase == .purged, "Native permanent purge authority deletes actual file payload")
        try await writer.retireSystemTrashRecord(stableID: stable, entryID: purgedFile.record.entryID)
        print("SYSTEM AREA CORE: repeat trash and recursive directory purge")
        guard let restoredDirectory = try writer.getItem(id: writer.resolveItemIdentifier(directoryStable)) else { throw SystemAreaTestError.invariant("Missing restored directory") }
        // Finder can walk a real folder before calling its recursive delete.
        // That walk must never grant authority outside the verified Trash tree.
        let child = try await writer.createDirectory(name: "finder-purge-child", parentId: restoredDirectory.id)
        let childStable = try writer.stableItemIdentifier(for: child.id)
        guard let activeChild = try writer.getItem(id: writer.resolveItemIdentifier(childStable)) else { throw SystemAreaTestError.invariant("Missing active child") }
        try await mustReject { try await writer.purgeSystemTrashDescendant(activeChild, stableID: childStable, recursive: true) { _ in } }
        guard let updatedDirectory = try writer.getItem(id: writer.resolveItemIdentifier(directoryStable)) else { throw SystemAreaTestError.invariant("Missing updated directory") }
        _ = try await writer.prepareSystemTrash(updatedDirectory, stableID: directoryStable)
        _ = try await writer.movePreparedSystemTrash(stableID: directoryStable)
        guard let trashChild = try writer.getItem(id: writer.resolveItemIdentifier(childStable)) else { throw SystemAreaTestError.invariant("Missing projected child") }
        try await writer.purgeSystemTrashDescendant(trashChild, stableID: childStable, recursive: true) { _ in }
        let remaining = try await writer.listOnlineDirectory(directoryId: restoredDirectory.id)
        try require(!remaining.contains(where: { $0.id == child.id }) && remaining.contains(where: { $0.id == similarlyNamed.id }), "Exact child purge preserves sibling and parent")
        try require(try writer.trashIntent(stableID: directoryStable)?.phase == .trashed, "Child purge keeps ancestor recovery record")
        let purgedDirectory = try await writer.purgePreparedSystemTrash(stableID: directoryStable)
        try require(purgedDirectory.phase == .purged, "Native permanent purge authority deletes nested directory")
        try await writer.retireSystemTrashRecord(stableID: directoryStable, entryID: purgedDirectory.record.entryID)
        print("SYSTEM AREA CORE: accepted pending upload followed by recoverable Trash")
        let pendingURL = root.appendingPathComponent("pending-trash-source.txt")
        let pendingData = Data("pending upload retained in recoverable trash".utf8)
        try pendingData.write(to: pendingURL)
        let pendingName = "pending-trash-source.txt"
        let pendingDestination = try writer.resolveFileDestination(name: pendingName, parentId: "ROOT", rootStoragePath: path)
        if faultRuleURL != nil { try setOffline(true) }
        let accepted = try writer.syncManager.acceptCreatedFile(payloadURL: pendingURL,
            objectId: pendingDestination.fileId, parentId: "ROOT", name: pendingName,
            remotePath: pendingDestination.remotePath, size: Int64(pendingData.count), acceptedModifiedAt: Date(),
            isExcluded: false)
        let pendingStable = accepted.sourceStableId
        guard let pending = try writer.getItem(id: writer.resolveItemIdentifier(pendingStable)) else { throw SystemAreaTestError.invariant("Accepted pending source missing") }
        if faultRuleURL != nil {
            try await mustReject { _ = try await writer.awaitSettledSystemTrashSource(pending, stableID: pendingStable, timeout: .milliseconds(300)) { _ in } }
            let retainedPending = try writer.getItem(id: writer.resolveItemIdentifier(pendingStable))
            let pendingIntent = try writer.trashIntent(stableID: pendingStable)
            try require(retainedPending?.name == pendingName && pendingIntent == nil,
                        "Unsettled timeout retains accepted source and never prepares a phantom Trash record")
            try setOffline(false)
            writer.syncManager.retryFailedOperations()
        }
        let settledPending = try await writer.awaitSettledSystemTrashSource(pending, stableID: pendingStable, timeout: .seconds(40)) { candidate in
            try require(candidate.name == pendingName && candidate.size == Int64(pendingData.count), "Exact accepted pending file settles")
        }
        try require(!settledPending.syncStatus.protectsLocalChanges, "Recoverable Trash waits for existing upload completion")
        guard var confirmedPending = try writer.syncManager.getMetadataPersistent(fileId: settledPending.id) else { throw SystemAreaTestError.invariant("Missing confirmed pending metadata") }
        // System-first fileproviderd no longer has a staging-path backed
        // local cache; the exact original accepted token is still provable.
        confirmedPending.syncStatus = .cloudOnly
        confirmedPending.localPath = nil
        let acceptedToken = ContentRevision.localGenerationToken(metadata: accepted.metadata, fallbackModifiedAt: nil)
        try require(try writer.syncManager.matchesConfirmedLocalGeneration(acceptedToken, metadata: confirmedPending, stableID: pendingStable),
                    "Confirmed WAL replays exact local token when system-managed staging is gone")
        try require(try !writer.syncManager.matchesConfirmedLocalGeneration("local:" + String(repeating: "0", count: 64), metadata: confirmedPending, stableID: pendingStable),
                    "Unrelated stale local token is still rejected")
        try require(try !writer.syncManager.matchesConfirmedLocalGeneration(acceptedToken, metadata: confirmedPending, stableID: "fp-unrelated"),
                    "Another owner's generation cannot authorize Trash")
        _ = try await writer.prepareSystemTrash(settledPending, stableID: pendingStable)
        _ = try await writer.movePreparedSystemTrash(stableID: pendingStable)
        let pendingReturned = try await writer.restorePreparedSystemTrash(stableID: pendingStable)
        try await writer.retireSystemTrashRecord(stableID: pendingStable, entryID: pendingReturned.record.entryID)
        guard let pendingRestored = try writer.getItem(id: writer.resolveItemIdentifier(pendingStable)) else { throw SystemAreaTestError.invariant("Pending source restore missing") }
        let verifyPending = root.appendingPathComponent("pending-restored-check.txt")
        try await writer.downloadFile(fileId: pendingRestored.id, to: verifyPending)
        try require(try Data(contentsOf: verifyPending) == pendingData, "Existing upload generation survives move and restore byte-for-byte")
        let noObjects = try await writer.listOnlineDirectory(directoryId: actualLayout.objectsID).isEmpty
        let noRecords = try await writer.listOnlineDirectory(directoryId: actualLayout.recordsID).isEmpty
        try require(noObjects && noRecords, "After permanent purge no orphan record or trash payload remains")
    }
    print("✅ Vault system-area initialization, collision, recovery, authenticated identity, real encrypted layout and adoption passed")
}
