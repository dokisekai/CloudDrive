import Foundation
import CloudDriveContracts
import CloudDriveCore
import CloudDriveVaultFormat

private struct DirectoryMoveFormatRegressionFailure: Error, CustomStringConvertible {
    let description: String
}

/// Real Format 8 encryption and exact physical namespace, no actual vault/server.
func runManagedDirectoryPointerMoveFormatRegression() async throws {
    let backend = DirectoryCreationPhaseProofStorage()
    let format = CryptomatorFormat(masterkey: try VFSEncryption().generateMasterKey().0,
        storageClient: backend, basePath: "/fixture/vault")
    backend.setDirectoryTree(try format.getDirPath(dirId: Data()))
    let pristine = backend.nodes
    let longA = String(repeating: "屋", count: 80)
    let longB = String(repeating: "海", count: 80)
    var passed = 0
    func require(_ condition: Bool, _ label: String) throws {
        if !condition { throw DirectoryMoveFormatRegressionFailure(description: label) }
    }
    func reject(_ label: String, _ body: () async throws -> Void) async throws {
        var rejected = false
        do { try await body() } catch { rejected = true }
        try require(rejected, "Expected fail closed: " + label)
        passed += 1
        print("DIRECTORY MOVE FORMAT PASS rejected " + label)
    }
    func reset() {
        backend.nodes = pristine
        backend.faults.removeAll()
        backend.mutationAttempts.removeAll()
        backend.conditionalDeletes.removeAll()
        backend.conditionalPuts.removeAll()
        backend.exclusiveCreates.removeAll()
        backend.omittedReceiptPaths.removeAll()
        backend.onConditionalAttempt = nil
    }
    func create(_ name: String, parent: String = "ROOT") async throws -> DirectoryCreationPlan {
        let plan = try format.makeDirectoryCreationPlan(name: name, parentDirectoryId: parent, directoryId: UUID().uuidString)
        try await format.reserveDirectoryCreationContent(plan)
        let backup = try await format.publishDirectoryCreationBackup(plan)
        try await format.reserveDirectoryCreationWrapper(plan)
        let nameTag = try await format.publishDirectoryCreationName(plan)
        _ = try await format.publishDirectoryCreationPointer(plan, backupETag: backup, nameETag: nameTag)
        return plan
    }
    func plan(_ source: DirectoryCreationPlan, to name: String, parent: String) async throws -> DirectoryPointerMovePlan {
        let receipt = try await format.captureDirectoryCreationPhysicalReceipt(name: source.name,
            parentDirectoryId: source.parentId, directoryId: source.directoryId)
        backend.physicalListPaths.removeAll()
        backend.resourceReadPaths.removeAll()
        backend.pinnedReadPaths.removeAll()
        return try await format.prepareDirectoryPointerMovePlan(operationId: UUID().uuidString,
            oldName: source.name, oldParentId: source.parentId, directoryId: source.directoryId,
            sourcePointerETag: receipt.pointerETag, sourceBackupETag: receipt.backupETag,
            sourceNameETag: receipt.nameETag, newName: name, newParentId: parent)
    }
    func targetReady(_ plan: DirectoryPointerMovePlan) async throws -> (DirectoryPointerMoveMarkerReceipt, String?) {
        let marker = try await format.reserveDirectoryMoveMarker(plan)
        try await format.reserveDirectoryMoveWrapper(marker)
        let name = try await format.publishDirectoryMoveName(marker)
        return (marker, name)
    }
    func verify(_ marker: DirectoryPointerMoveMarkerReceipt, _ name: String?, _ tag: String) async throws {
        let receipt = try await format.verifyDirectoryMoveTarget(marker, targetNameETag: name, targetPointerETag: tag)
        try require(receipt.directoryId == marker.plan.source.directoryId &&
                    receipt.backupETag == marker.plan.sourceBackupETag, "Original directory stable identity")
    }
    func clean(_ marker: DirectoryPointerMoveMarkerReceipt, _ name: String?, _ tag: String) async throws {
        try await format.cleanupDirectoryMoveSourceName(marker, targetNameETag: name, targetPointerETag: tag, allowDelete: true)
        try await format.cleanupDirectoryMoveSourceWrapper(marker, targetNameETag: name, targetPointerETag: tag, allowDelete: true)
        try await format.finishDirectoryMoveMarker(marker, targetNameETag: name, targetPointerETag: tag)
    }
    for (old, new, cross) in [("old", "new", false), ("old", longA, true),
                             (longA, "new", true), (longA, longB, false)] {
        reset()
        let parent = try await create("parent")
        let source = try await create(old)
        let child = try await create("nested", parent: source.directoryId)
        let plaintext = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: plaintext) }
        try Data("Synthetic immutable nested payload".utf8).write(to: plaintext)
        _ = try await format.uploadFile(localURL: plaintext, name: "sample.txt", parentDirId: Data(child.directoryId.utf8), mode: .createIfAbsent)
        if cross {
            // Add 1000 opaque sibling ciphertext members; the MOVE proof only
            // needs the fixed backup object and source/target wrapper.
            for index in 0..<1_000 {
                backend.setFile(source.contentDirectoryPath + "/opaque-\(index).c9r",
                    Data("fixture-ciphertext-member".utf8))
            }
        }
        let before = backend.nodes.filter { $0.key == source.contentDirectoryPath || $0.key.hasPrefix(source.contentDirectoryPath + "/")
            || $0.key == child.contentDirectoryPath || $0.key.hasPrefix(child.contentDirectoryPath + "/") }
        let startedAt = ProcessInfo.processInfo.systemUptime
        let p = try await plan(source, to: new, parent: cross ? parent.directoryId : "ROOT")
        let encoded = try JSONEncoder().encode(p)
        try require(try JSONDecoder().decode(DirectoryPointerMovePlan.self, from: encoded) == p, "Plan round trip")
        let start = backend.mutationAttempts.count
        let (marker,name) = try await targetReady(p)
        let tag = try await format.publishDirectoryMoveTargetPointer(marker, targetNameETag: name)
        try await verify(marker, name, tag)
        try require(backend.nodes[source.pointerPath] != nil && backend.nodes[p.target.pointerPath]?.data == p.sourcePointerBytes,
                    "Original remains until acknowledged target")
        try await format.deleteDirectoryMoveSourcePointer(marker, targetNameETag: name, targetPointerETag: tag)
        try await clean(marker, name, tag)
        try await format.finishDirectoryMoveMarker(marker, targetNameETag: name, targetPointerETag: tag)
        try require(backend.nodes[source.entryPath] == nil && backend.nodes[p.markerPath] == nil &&
                    backend.nodes[p.target.pointerPath]?.data == Data(source.directoryId.utf8),
                    "Only entry pointer moved, marker retired")
        try require(before.allSatisfy { backend.nodes[$0.key] == $0.value }, "Encrypted descendants or backup changed")
        try require(backend.mutationAttempts.dropFirst(start).allSatisfy { path in !before.keys.contains(path) },
                    "Unexpected data subtree write")
        let hashLists = backend.physicalListPaths.filter { $0 == source.contentDirectoryPath }.count
        let elapsed = ProcessInfo.processInfo.systemUptime - startedAt
        print("DIRECTORY MOVE METRICS members=\(cross ? 1000 : 0) hashContentLists=\(hashLists) wrapperLists=\(backend.physicalListPaths.count - hashLists) exactLookups=\(backend.resourceReadPaths.count) pinnedGets=\(backend.pinnedReadPaths.count) ms=\(Int(elapsed * 1000))")
        try require(hashLists == 0, "MOVE enumerated content-directory children")
        let readPayloadPaths = backend.pinnedReadPaths.filter { $0.hasPrefix(source.contentDirectoryPath + "/") && $0 != source.backupPath }
        try require(readPayloadPaths.isEmpty, "MOVE read descendant payload")
        passed += 1
        print("DIRECTORY MOVE FORMAT PASS \(old == longA ? "long" : "short")->\(new == "new" ? "short" : "long") crossParent=\(cross)")
    }
    reset()
    let source = try await create(longA)
    let p = try await plan(source, to: longB, parent: "ROOT")
    let seeded = backend.nodes
    func rewind() {
        backend.nodes = seeded
        backend.faults.removeAll()
        backend.omittedReceiptPaths.removeAll()
        backend.onConditionalAttempt = nil
        backend.onExclusiveAttempt = nil
        backend.onPinnedRead = nil
        backend.mutationAttempts.removeAll()
        backend.conditionalDeletes.removeAll()
        backend.conditionalPuts.removeAll()
    }
    rewind()
    backend.setDirectory(p.target.entryPath)
    try await reject("foreign existing target wrapper") { _ = try await format.reserveDirectoryMoveMarker(p) }
    try require(backend.mutationAttempts.isEmpty, "Occupied target touched")
    rewind()
    let originalBackup = backend.nodes[source.backupPath]!
    backend.setFile(source.backupPath, originalBackup.data!, tag: "\"new-backup-revision\"")
    try await reject("backup same bytes but accepted version changed") { _ = try await format.reserveDirectoryMoveMarker(p) }
    try require(backend.mutationAttempts.isEmpty, "Changed backup touched")
    rewind()
    backend.setFile(source.backupPath, Data(repeating: 0, count: originalBackup.data!.count), tag: originalBackup.tag)
    try await reject("encrypted UUID backup corrupt despite claimed same version") { _ = try await format.reserveDirectoryMoveMarker(p) }
    try require(backend.mutationAttempts.isEmpty, "Corrupt backup touched")
    rewind()
    let competing = try await plan(source, to: "other-destination", parent: "ROOT")
    let firstOwner = try await format.reserveDirectoryMoveMarker(p)
    let firstMarker = backend.nodes[p.markerPath]
    try require(competing.markerPath == p.markerPath, "Marker not source scoped")
    try await reject("competing source-scoped marker") { _ = try await format.reserveDirectoryMoveMarker(competing) }
    let reopened = try await format.reserveDirectoryMoveMarker(p)
    try require(firstOwner == reopened && backend.nodes[p.markerPath] == firstMarker, "Original marker ownership changed")
    rewind()
    let raceOwner = try await format.reserveDirectoryMoveMarker(p)
    backend.onExclusiveAttempt = { path in
        if path == p.target.entryPath {
            backend.setDirectory(path)
            backend.setFile(path + "/foreign", Data("foreign-wrapper".utf8))
        }
    }
    try await reject("exclusive wrapper creation race") { try await format.reserveDirectoryMoveWrapper(raceOwner) }
    try require(backend.nodes[p.target.entryPath + "/foreign"]?.data == Data("foreign-wrapper".utf8), "Foreign wrapper race overwritten")
    rewind()
    let marker = try await format.reserveDirectoryMoveMarker(p)
    backend.faults[p.target.entryPath] = .afterCommit
    try await reject("lost exclusive wrapper reply") { try await format.reserveDirectoryMoveWrapper(marker) }
    let beforeRetry = backend.mutationAttempts.count
    try await reject("unknown existing wrapper not adopted") { try await format.reserveDirectoryMoveWrapper(marker) }
    try require(backend.mutationAttempts.count == beforeRetry, "Unknown wrapper retried")
    rewind()
    let (m,n) = try await targetReady(p)
    backend.faults[p.target.pointerPath] = .afterCommit
    try await reject("lost target PUT acknowledgement") { _ = try await format.publishDirectoryMoveTargetPointer(m, targetNameETag: n) }
    try require(backend.nodes[source.pointerPath] != nil && backend.nodes[p.target.pointerPath] != nil, "Lost target PUT removed source")
    try await reject("existing same UUID target not adopted") { _ = try await format.publishDirectoryMoveTargetPointer(m, targetNameETag: n) }
    rewind()
    let (m2,n2) = try await targetReady(p)
    let t2 = try await format.publishDirectoryMoveTargetPointer(m2, targetNameETag: n2)
    backend.setFile(p.target.pointerPath, p.sourcePointerBytes, tag: "\"foreign-revision\"")
    try await reject("destination version changed even with equal UUID") { try await format.deleteDirectoryMoveSourcePointer(m2, targetNameETag: n2, targetPointerETag: t2) }
    try require(backend.nodes[source.pointerPath] != nil, "Conflict destroyed original")
    rewind()
    let (m3,n3) = try await targetReady(p)
    let t3 = try await format.publishDirectoryMoveTargetPointer(m3, targetNameETag: n3)
    backend.faults[source.pointerPath] = .afterCommit
    try await reject("lost source DELETE acknowledgement") { try await format.deleteDirectoryMoveSourcePointer(m3, targetNameETag: n3, targetPointerETag: t3) }
    let abs = try await format.verifyDirectoryMoveSourcePointerAbsent(m3, targetNameETag: n3, targetPointerETag: t3)
    try require(abs, "Committed deletion not proven absent")
    try await clean(m3,n3,t3)
    try require(backend.conditionalDeletes.filter { $0 == source.pointerPath }.count == 1, "Source deletion sent twice")
    rewind()
    let (m4,n4) = try await targetReady(p)
    let t4 = try await format.publishDirectoryMoveTargetPointer(m4, targetNameETag: n4)
    try await format.deleteDirectoryMoveSourcePointer(m4, targetNameETag: n4, targetPointerETag: t4)
    backend.setFile(source.entryPath + "/foreign", Data("do not delete".utf8))
    try await reject("foreign source wrapper member") { try await format.cleanupDirectoryMoveSourceName(m4, targetNameETag: n4, targetPointerETag: t4, allowDelete: true) }
    try require(backend.nodes[source.entryPath + "/foreign"]?.data == Data("do not delete".utf8), "Foreign content removed")
    print("DIRECTORY MOVE FORMAT RESULT \(passed) checks passed")
}
