import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDriveCore

/// Isolated, actual server test. This never consumes a registered user vault.
/// Invoked only by the existing synthetic protocol harness, not by the app.
func runStandardProtocolTrashProbe(name: String, writerClient: any StorageClient,
                                   readerClient: any StorageClient, localRoot: URL,
                                   remoteRoot: String) async -> Int {
    enum ProbeError: Error { case invariant(String) }
    func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw ProbeError.invariant(message) }
    }
    let vaultID = UUID().uuidString
    let vaultName = "trash-qualification-" + UUID().uuidString
    let path = remoteRoot + "/" + vaultName
    let password = "Synthetic-Trash-Qualification-Only-2026!"
    let writer = VirtualFileSystem()
    let reader = VirtualFileSystem()
    writer.configureStorage(client: writerClient)
    reader.configureStorage(client: readerClient)
    let scratch = localRoot.appendingPathComponent(vaultName, isDirectory: true)
    defer { writer.lock(); reader.lock(); try? FileManager.default.removeItem(at: scratch) }
    var stage = "initialize"
    do {
        try require(writerClient.supportsManagedFileMovePhases, "Driver does not qualify phased file move")
        if ProcessInfo.processInfo.environment["CD_REQUIRE_PRODUCTION_ADMISSION"] == "1" {
            try require(VaultTrashFeature.isProductionReleaseCompiled, "Production gate absent from binary")
            try require(!FileSlotTimelineFeature.isEnabled && !DirectoryMoveFeature.isEnabled, "Debug gates must remain disabled")
            try require(!FileSlotTimelineFeature.isLiveFixtureVault(vaultID), "Generated vault cannot be fixture allowlisted")
            try require(writerClient.supportsProductionVaultTrash, "Actual driver not qualified for production")
            try require(VaultTrashFeature.isProductionEnabled(forVaultId: vaultID, qualifiedEncryptedStorage: writerClient.supportsProductionVaultTrash), "Random qualified production vault was not admitted")
            try require(FileSlotTimelineFeature.isEnabled(forVaultId: vaultID, qualifiedEncryptedStorage: writerClient.supportsProductionVaultTrash)
                && DirectoryMoveFeature.isEnabled(forVaultId: vaultID, qualifiedEncryptedStorage: writerClient.supportsProductionVaultTrash), "Production queue features are not admitted")
            try require(!VaultTrashFeature.isProductionEnabled(forVaultId: vaultID, qualifiedEncryptedStorage: false), "Unqualified vault admitted")
            print("PRODUCTION ADMISSION PASS \(name) non-fixture ID, driver qualified and DEBUG flags disabled")
        }
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        _ = try await writer.initializeVault(name: vaultName, password: password, storagePath: path, vaultId: vaultID)
        let layout = try await writer.ensureSystemArea()
        // All enumerations and downloads are bounded to this fresh synthetic
        // vault's physical d tree, including marker/record sidecars.
        func inventory() async throws -> [String: String] {
            let root = path + "/d"
            var pending = [root], seen = Set<String>()
            var result: [String: String] = [:]
            while let directory = pending.popLast() {
                try require(seen.insert(directory).inserted && seen.count < 500, "Unbounded or duplicate physical tree")
                for item in try await readerClient.listDirectoryPhysicalMetadata(path: directory) {
                    try require(item.path.hasPrefix(root + "/") && item.path != directory, "Listing escaped isolated fixture: " + item.path)
                    if item.isDirectory { pending.append(item.path); continue }
                    try require(item.contentLength <= 1024 * 1024, "Only small synthetic data allowed")
                    let target = scratch.appendingPathComponent(UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: target) }
                    try await readerClient.downloadFile(path: item.path, to: target, progress: { _ in })
                    let bytes = try Data(contentsOf: target)
                    try require(result[item.path] == nil && Int64(bytes.count) == item.contentLength, "Duplicate/incomplete ciphertext inventory")
                    result[item.path] = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
                }
            }
            return result
        }
        let baseline = try await inventory()
        let content = Data("isolated \(name) recoverable trash payload".utf8)
        let source = scratch.appendingPathComponent("content.txt")
        try content.write(to: source, options: .atomic)
        // Same-slot acceptance must not confuse two generations of the same
        // name, even if an old PUT or DELETE is still awaiting completion.
        stage = "same-slot ordered replacement"
        func acceptFile(_ filename: String, payload: Data) throws -> (FileMetadata, String) {
            let input = scratch.appendingPathComponent(UUID().uuidString)
            try payload.write(to: input, options: .atomic)
            let target = try writer.resolveFileDestination(name: filename, parentId: "ROOT", rootStoragePath: path)
            let accepted = try writer.withNamespaceCreateAcceptance(parentId: "ROOT", name: filename, isDirectory: false) {
                try writer.syncManager.withJournalCommit {
                    let owner = try writer.database.selectFileCreateKey(canonicalId: target.fileId, parentId: "ROOT", name: filename, remotePath: target.remotePath)
                    return try writer.syncManager.acceptCreatedFile(payloadURL: input, objectId: owner, parentId: "ROOT", name: filename,
                        remotePath: target.remotePath, size: Int64(payload.count), acceptedModifiedAt: Date(), isExcluded: false)
                }
            }
            return (accepted.metadata, try writer.stableItemIdentifier(for: accepted.metadata.fileId))
        }
        let slotName = "same-slot.txt"
        let (generationA, stableA) = try acceptFile(slotName, payload: Data("first generation only".utf8))
        guard let snapshotA = try writer.getItem(id: generationA.fileId) else { throw ProbeError.invariant("missing generation A") }
        _ = try await writer.acceptVaultDeletion(snapshotA, recursive: false) { current in
            try require(current.id == generationA.fileId, "delete source generation changed")
        }
        let replacementBytes = Data("replacement generation must survive".utf8)
        let (generationB, stableB) = try acceptFile(slotName, payload: replacementBytes)
        try require(stableA != stableB, "same name reused an old stable ID")
        guard let snapshotB = try writer.getItem(id: generationB.fileId) else { throw ProbeError.invariant("missing generation B") }
        let settledB = try await writer.awaitSettledSystemTrashSource(snapshotB, stableID: stableB, timeout: .seconds(65)) { candidate in
            try require(candidate.id == generationB.fileId && candidate.size == Int64(replacementBytes.count), "new generation changed during queue settlement")
        }
        let exportedB = scratch.appendingPathComponent("same-slot-result")
        try await writer.downloadFile(fileId: settledB.id, to: exportedB)
        try require(try Data(contentsOf: exportedB) == replacementBytes, "late old operation overwrote replacement")
        let slotTrash = try await writer.prepareSystemTrash(settledB, stableID: stableB)
        _ = try await writer.movePreparedSystemTrash(stableID: stableB)
        let slotDone = try await writer.purgePreparedSystemTrash(stableID: stableB)
        try require(slotDone.record == slotTrash.record, "purge changed current slot owner")
        try await writer.retireSystemTrashRecord(stableID: stableB, entryID: slotDone.record.entryID)
        try require(try await inventory() == baseline, "same-slot replacement/purge changed baseline")
        print("PROTOCOL SLOT PASS \(name) same-name accepted A/delete/B, distinct stable IDs, final B bytes and exact cleanup")
        stage = "create files and nested directory"
        let single = try await writer.uploadFile(localURL: source, name: "ordinary.txt", parentId: "ROOT")
        let longName = String(repeating: "长", count: 80) + ".txt"
        let long = try await writer.uploadFile(localURL: source, name: longName, parentId: "ROOT")
        let outer = try await writer.createDirectory(name: "nested", parentId: "ROOT")
        let inner = try await writer.createDirectory(name: "inner", parentId: outer.id)
        let deep = try await writer.createDirectory(name: "deep", parentId: inner.id)
        let leaf = try await writer.uploadFile(localURL: source, name: "leaf.txt", parentId: deep.id)
        let outerFile = try await writer.uploadFile(localURL: source, name: "outer.txt", parentId: outer.id)
        let samples = [single, long, outer]
        var stableIDs: [String] = []
        for sample in samples {
            let stable = try writer.stableItemIdentifier(for: sample.id)
            stableIDs.append(stable)
            _ = try await writer.awaitSettledSystemTrashSource(sample, stableID: stable, timeout: .seconds(60)) { latest in
                try require(latest.name == sample.name && latest.isDirectory == sample.isDirectory, "Settling changed source identity")
            }
        }
        let leafStable = try writer.stableItemIdentifier(for: leaf.id)
        let outerFileStable = try writer.stableItemIdentifier(for: outerFile.id)
        let uploaded = try await inventory()
        try require(baseline.allSatisfy { uploaded[$0.key] == $0.value }, "Upload altered management baseline")
        stage = "independent read-only management adoption"
        try await reader.unlockVault(password: password, storagePath: path, vaultId: UUID().uuidString)
        let adopted = try await reader.discoverSystemArea()
        try require(adopted == layout, "Independent reader could not authenticate management area")
        try require(try await inventory() == uploaded, "Read-only adoption changed ciphertext")
        for (index, stable) in stableIDs.enumerated() {
            let sample = samples[index]
            stage = "move and restore \(sample.name)"
            guard let current = try writer.getItem(id: writer.resolveItemIdentifier(stable)) else { throw ProbeError.invariant("Missing source") }
            let accepted = try await writer.prepareSystemTrash(current, stableID: stable)
            let moved = try await writer.movePreparedSystemTrash(stableID: stable)
            try require(moved.phase == .trashed && moved.record == accepted.record, "Move not committed")
            let trashItems = try await writer.systemTrashItems()
            try require(trashItems.count == 1 && trashItems.first?.id == writer.resolveItemIdentifier(stable), "Stable item missing in Trash")
            let repeatMove = try await writer.movePreparedSystemTrash(stableID: stable)
            try require(repeatMove == moved, "Repeated move not idempotent")
            if sample.isDirectory {
                try require(try writer.resolveItemIdentifier(leafStable) == leaf.id && writer.resolveItemIdentifier(outerFileStable) == outerFile.id, "Directory move changed descendant identity")
            }
            writer.lock()
            try await writer.unlockVault(password: password, storagePath: path, vaultId: vaultID)
            try require(try writer.trashIntent(stableID: stable) == moved, "Reopen lost durable Trash intent")
            let restored = try await writer.restorePreparedSystemTrash(stableID: stable)
            try await writer.retireSystemTrashRecord(stableID: stable, entryID: restored.record.entryID)
            guard let returned = try writer.getItem(id: writer.resolveItemIdentifier(stable)) else { throw ProbeError.invariant("Restore missing source") }
            try require(returned.name == sample.name && returned.parentId == sample.parentId, "Restore changed source")
            let actual = try await inventory()
            try require(actual == uploaded, "Restore changed physical ciphertext inventory")
            print("PROTOCOL TRASH PASS \(name) \(sample.isDirectory ? "nested directory" : (index == 1 ? "long-name file" : "file")): move, retry, reopen, restore, exact ciphertext")
        }
        stage = "repeat move and permanent purge"
        for stable in stableIDs {
            guard let current = try writer.getItem(id: writer.resolveItemIdentifier(stable)) else { throw ProbeError.invariant("Missing restored source") }
            _ = try await writer.prepareSystemTrash(current, stableID: stable)
            _ = try await writer.movePreparedSystemTrash(stableID: stable)
            let purged = try await writer.purgePreparedSystemTrash(stableID: stable)
            try await writer.retireSystemTrashRecord(stableID: stable, entryID: purged.record.entryID)
        }
        let final = try await inventory()
        try require(final == baseline, "Recursive purge left orphan or changed baseline")
        print("PROTOCOL TRASH PASS \(name) repeated move, permanent cleanup: exact \(baseline.count)-object baseline")
        return 0
    } catch {
        print("PROTOCOL TRASH FAIL \(name) \(stage): \(error)")
        return 1
    }
}
