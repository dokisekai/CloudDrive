import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveVaultFormat
import CloudDriveCore
import CloudDriveSupport
@testable import CloudDriveSync

private struct LongMoveFixtureFailure: Error, CustomStringConvertible {
    let description: String
}

/// Deterministic conditional transport. Actual CryptomatorFormat phases,
/// ciphertext retention and SyncService SQLite phase machine are under test.
private final class LongMoveJournalBackend: StorageClient {
    struct Node {
        let data: Data?
        let tag: String?
    }
    var nodes: [String: Node] = [:]
    var requests: [String] = []
    var exactReads: [(path: String, revision: String?)] = []
    var basicDeletes: [(path: String, revision: String)] = []
    var failBefore: String?
    var failAfter: String?
    var onCommit: ((String) -> Void)?
    /// Paths behaving like Apache mod_dav: PUT returns no ETag and the first
    /// reads report a weak one. Value is the number of weak reads left.
    var weakReadsAfterPut: [String: Int] = [:]
    private func observedTag(_ path: String) -> String? {
        guard let tag = nodes[path]?.tag else { return nil }
        guard let remaining = weakReadsAfterPut[path], remaining > 0 else { return tag }
        weakReadsAfterPut[path] = remaining - 1
        return "W/" + tag
    }
    var supportsManagedFileMovePhases: Bool { true }
    var externalCleanupStageUnused: Bool { true }
    var requiresETagForUpdate: Bool { true }
    func directory(_ path: String) { nodes[path] = Node(data: nil, tag: nil) }
    func file(_ path: String, data: Data, tag: String? = nil) {
        let value = tag ?? "\"sha256-" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + "\""
        nodes[path] = Node(data: data, tag: value)
    }
    func attempt(_ key: String, commit: () throws -> Void) throws {
        requests.append(key)
        if failBefore == key { failBefore = nil; throw URLError(.networkConnectionLost) }
        try commit()
        onCommit?(key)
        if failAfter == key { failAfter = nil; throw URLError(.networkConnectionLost) }
    }
    func currentResource(path: String) async throws -> StorageResource? {
        exactReads.append((path, nodes[path]?.tag))
        guard let node = nodes[path] else { return nil }
        return StorageResource(path: path, displayName: (path as NSString).lastPathComponent,
            isDirectory: node.data == nil, contentLength: Int64(node.data?.count ?? 0), etag: observedTag(path))
    }
    func listDirectory(path: String) async throws -> [StorageResource] {
        guard let node = nodes[path], node.data == nil else { throw StorageError.notFound }
        return nodes.filter { ($0.key as NSString).deletingLastPathComponent == path }.map { path, n in
            StorageResource(path: path, displayName: (path as NSString).lastPathComponent,
                isDirectory: n.data == nil, contentLength: Int64(n.data?.count ?? 0), etag: n.tag)
        }
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        throw LongMoveFixtureFailure(description: "Unconditional download")
    }
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64,
                      progress: @escaping (Double) -> Void) async throws -> String? {
        guard let node = nodes[path], let bytes = node.data, Int64(bytes.count) <= maximumBytes,
              ContentRevision.sameStrongETag(observedTag(path), expectedETag) else {
            throw StorageError.serverError(statusCode: 412, message: "Pinned read changed")
        }
        try bytes.write(to: destinationURL, options: .withoutOverwriting)
        progress(1); return node.tag
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        throw LongMoveFixtureFailure(description: "Unconditional upload")
    }
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        guard case .createIfAbsent = mode else { throw LongMoveFixtureFailure(description: "Overwrite attempted") }
        try attempt("PUT " + remotePath) {
            guard nodes[remotePath] == nil else { throw StorageError.serverError(statusCode: 412, message: "Occupied fixture path") }
            file(remotePath, data: try Data(contentsOf: localURL))
        }
        progress(1); return weakReadsAfterPut[remotePath] == nil ? nodes[remotePath]?.tag : nil
    }
    func verifyUploadedContent(localURL: URL, remotePath: String) async throws -> String? {
        guard let node = nodes[remotePath], let bytes = node.data, try Data(contentsOf: localURL) == bytes else { return nil }
        return ContentRevision.canonicalStrongETag(observedTag(remotePath))
    }
    func createDirectory(path: String) async throws {
        if nodes[path] == nil { directory(path) }
    }
    func createManagedMoveWrapperIfAbsent(path: String) async throws {
        try attempt("WRAPPER " + path) {
            guard nodes[path] == nil else { throw StorageError.serverError(statusCode: 412, message: "Existing wrapper") }
            directory(path)
        }
    }
    func delete(path: String) async throws {
        // Only the shorter-name sidecar cleanup now uses the single-writer
        // basic DELETE contract. Enforce the fresh exact revision preflight
        // while retaining conditional source-content and plan-marker deletes.
        try attempt("DELETE " + path) {
            guard path.hasSuffix("/name.c9s"), let node = nodes[path],
                  node.data != nil, let tag = node.tag,
                  exactReads.last?.path == path,
                  ContentRevision.sameStrongETag(exactReads.last?.revision, tag) else {
                throw LongMoveFixtureFailure(description: "Unproven basic delete")
            }
            basicDeletes.append((path, tag))
            nodes.removeValue(forKey: path)
        }
    }
    func delete(path: String, expectedETag: String?) async throws {
        try attempt("DELETE " + path) {
            guard let node = nodes[path], node.data != nil, ContentRevision.sameStrongETag(node.tag, expectedETag) else {
                throw StorageError.serverError(statusCode: 412, message: "Conditional delete refused")
            }
            nodes.removeValue(forKey: path)
        }
    }
    func removeEmptyDirectory(path: String, stagingPath: String) async throws {
        try attempt("RMDIR " + path) {
            guard let node = nodes[path], node.data == nil,
                  !nodes.keys.contains(where: { $0.hasPrefix(path + "/") }) else {
                throw StorageError.indeterminateMutation("Nonempty wrapper preserved")
            }
            nodes.removeValue(forKey: path)
        }
    }
    func move(from sourcePath: String, to destinationPath: String) async throws {
        throw LongMoveFixtureFailure(description: "Raw MOVE attempted")
    }
    func exists(path: String) async throws -> Bool { nodes[path] != nil }
}

/// Thin adapter for the worker's vault contract. All remote proof/transfer
/// phases call the actual VaultFormat implementation, not simulated receipts.
private final class LongMoveJournalVault: SyncVaultAccess {
    let vaultId: String?
    let isEncrypted = true
    let format: CryptomatorFormat
    let localRoot: URL
    let stableId: String
    let objectId: String
    init(vaultId: String, format: CryptomatorFormat, localRoot: URL, stableId: String, objectId: String) {
        self.vaultId = vaultId; self.format = format; self.localRoot = localRoot
        self.stableId = stableId; self.objectId = objectId
    }
    func resolveItemIdentifier(_ id: String) throws -> String {
        guard id == stableId else { throw LongMoveFixtureFailure(description: "Unknown owner") }
        return objectId
    }
    func uploadSourceStableIdentifier(for id: String) throws -> String? { id == objectId ? stableId : nil }
    func managedMoveCiphertextURL(operationId: String) throws -> URL {
        guard UUID(uuidString: operationId) != nil else { throw StorageError.invalidOperation }
        return localRoot.appendingPathComponent(operationId, isDirectory: true).appendingPathComponent("ciphertext")
    }
    func prepareManagedFileMovePlan(operationId: String, oldName: String, oldParentId: String, expectedSourcePath: String,
        expectedSourceETag: String, newName: String, newParentId: String, retainedCiphertextURL: URL?) async throws -> ManagedFileMovePlan {
        let prepared = try CryptomatorFormat.prepareManagedMoveCiphertextDirectory(root: localRoot, operationId: operationId)
        guard prepared == retainedCiphertextURL else { throw StorageError.invalidOperation }
        let proof = try await format.captureManagedFileMoveProof(oldName: oldName, oldParentId: oldParentId,
            expectedSourcePath: expectedSourcePath, expectedSourceETag: expectedSourceETag,
            newName: newName, newParentId: newParentId, retainedCiphertextURL: prepared)
        return try format.makeManagedFileMovePlan(operationId: operationId, proof: proof)
    }
    func reserveManagedFileMovePlan(_ plan: ManagedFileMovePlan) async throws -> ManagedMovePlanReceipt {
        try await format.reserveManagedFileMovePlan(plan)
    }
    func reserveManagedMoveTargetWrapper(_ receipt: ManagedMovePlanReceipt) async throws {
        try await format.reserveManagedMoveTargetWrapper(receipt)
    }
    func publishManagedMoveTargetName(_ receipt: ManagedMovePlanReceipt) async throws -> String? {
        try await format.publishManagedMoveTargetName(receipt)
    }
    func publishManagedMoveTargetContent(_ receipt: ManagedMovePlanReceipt, targetNameETag: String?) async throws -> String {
        try await format.publishManagedMoveTargetContent(receipt, targetNameETag: targetNameETag)
    }
    func verifyManagedMoveTarget(_ receipt: ManagedMovePlanReceipt, targetNameETag: String?, targetContentETag: String) async throws -> Bool {
        try await format.verifyManagedMoveTarget(receipt, targetNameETag: targetNameETag, targetContentETag: targetContentETag)
    }
    func deleteManagedMoveSourceContents(_ receipt: ManagedMovePlanReceipt, targetNameETag: String?, targetContentETag: String) async throws {
        try await format.deleteManagedMoveSourceContents(receipt, targetNameETag: targetNameETag, targetContentETag: targetContentETag)
    }
    func cleanupManagedMoveSource(_ receipt: ManagedMovePlanReceipt, allowSidecarDelete: Bool) async throws {
        try await format.cleanupManagedMoveSource(receipt, allowSidecarDelete: allowSidecarDelete)
    }
    func finishManagedMovePlan(_ receipt: ManagedMovePlanReceipt, targetNameETag: String?, targetContentETag: String) async throws {
        try await format.finishManagedMovePlan(receipt, targetNameETag: targetNameETag, targetContentETag: targetContentETag)
    }
    func verifyManagedMoveCiphertextSnapshot(operationId: String, snapshot: ManagedMoveCiphertextSnapshot) throws -> Bool {
        guard try managedMoveCiphertextURL(operationId: operationId).path == snapshot.path else { return false }
        return try format.verifyManagedMoveCiphertextSnapshot(snapshot)
    }
    func releaseManagedMoveCiphertextSnapshot(operationId: String, snapshot: ManagedMoveCiphertextSnapshot) throws {
        guard try managedMoveCiphertextURL(operationId: operationId).path == snapshot.path else { throw StorageError.invalidOperation }
        try format.releaseManagedMoveCiphertextSnapshot(snapshot)
    }
    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem { throw StorageError.invalidOperation }
    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws { throw StorageError.invalidOperation }
    func deleteFromLocalDatabaseOnly(itemId: String) {}
    func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws { throw StorageError.invalidOperation }
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem { throw StorageError.invalidOperation }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws { throw StorageError.invalidOperation }
}

func runManagedLongMoveJournalRegression() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("managed-long-move-journal-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let scenarios = ["healthy", "delayed-revision", "wrapper-lost", "name-lost", "target-absent", "target-lost",
                     "source-present", "source-lost", "source-sidecar-lost", "marker-finish-lost", "target-changed", "retained-changed"]
    for scenario in scenarios {
        let vaultId = "long-move-" + UUID().uuidString
        let stableId = UUID().uuidString, objectId = "owner-" + UUID().uuidString
        let folder = root.appendingPathComponent(scenario)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let backend = LongMoveJournalBackend()
        let format = CryptomatorFormat(masterkey: try VFSEncryption().generateMasterKey().0, storageClient: backend, basePath: "/fixture")
        let source = try format.managedFileMoveLayout(name: String(repeating: "甲", count: 80), parentId: "ROOT")
        let target = try format.managedFileMoveLayout(name: String(repeating: "乙", count: 80), parentId: "ROOT")
        guard let sourceWrapper = source.wrapperPath, let sourceName = source.namePath, let sourceNameBytes = source.expectedNameBytes,
              let targetWrapper = target.wrapperPath, let targetName = target.namePath, let targetNameBytes = target.expectedNameBytes else { throw StorageError.invalidOperation }
        let bytes = Data((0..<4096).map { UInt8($0 % 251) }), sourceTag = "\"source-revision\""
        backend.directory(source.parentPath); backend.directory(sourceWrapper)
        backend.file(sourceName, data: sourceNameBytes)
        backend.file(source.contentPath, data: bytes, tag: sourceTag)
        let independent = source.parentPath + "/unrelated.c9r"
        backend.file(independent, data: Data("untouched".utf8), tag: "\"independent\"")
        let owner = LongMoveJournalVault(vaultId: vaultId, format: format, localRoot: folder.appendingPathComponent("retained"), stableId: stableId, objectId: objectId)
        let m = SyncFileMoveAcceptance(acceptanceId: UUID().uuidString, vaultId: vaultId, objectId: objectId, stableId: stableId,
            oldParentId: "ROOT", oldName: source.name, sourcePath: source.contentPath, newCanonicalId: target.canonicalId,
            newParentId: "ROOT", newName: target.name, targetPath: target.contentPath, baseETag: sourceTag, predecessorOperationId: nil,
            operationId: UUID().uuidString, generationId: UUID().uuidString, legacyItemId: UUID().uuidString, createdAt: Date())
        func service() -> SyncService {
            let svc = SyncService(vaultId: vaultId, metadataStore: SyncMetadataStore(metadataURL: folder.appendingPathComponent("metadata.db"), vaultId: vaultId),
                queue: OfflineSyncQueue(queueURL: folder.appendingPathComponent("queue.db")), automaticallyProcessesQueue: false, notifiesFileProvider: false)
            svc.configure(storageClient: backend, vfs: owner); return svc
        }
        func check(_ value: Bool, _ reason: String) throws {
            guard value else { throw LongMoveFixtureFailure(description: "LONG MOVE \(scenario): \(reason) requests=\(backend.requests)") }
        }
        func phase(_ svc: SyncService) throws -> String {
            guard let db = svc.syncDatabase else { throw StorageError.invalidOperation }
            let stmt = try SQLiteStatement(db: db.getHandle(), sql: "SELECT phase FROM sync_managed_long_moves WHERE operation_id=? AND vault_id=? AND stable_id=?;")
            stmt.bindText(m.operationId, at: 1); stmt.bindText(vaultId, at: 2); stmt.bindText(stableId, at: 3)
            guard stmt.step() == SQLiteStatement.rowCode else { throw LongMoveFixtureFailure(description: "No persisted phase \(scenario)") }
            return stmt.columnText(at: 0)
        }
        func count(_ key: String) -> Int { backend.requests.filter { $0 == key }.count }
        let s = service()
        guard let db = s.syncDatabase else { throw StorageError.invalidOperation }
        let committer = SyncGenerationCommitter(syncDatabase: db, vaultId: vaultId)
        try committer.prepareFileMoveAcceptance(m)
        try committer.activateFileMoveAcceptance(m)
        try s.metadataStore.updateMetadataPersistent(FileMetadata(fileId: objectId, name: target.name, parentId: "ROOT", isDirectory: false,
            syncStatus: .pendingMove, remotePath: target.contentPath, size: Int64(bytes.count), etag: sourceTag))
        switch scenario {
        case "delayed-revision": backend.weakReadsAfterPut = [targetName: 2, target.contentPath: 2]
        case "wrapper-lost": backend.failAfter = "WRAPPER " + targetWrapper
        case "name-lost": backend.failAfter = "PUT " + targetName
        case "target-absent": backend.failBefore = "PUT " + target.contentPath
        case "target-lost": backend.failAfter = "PUT " + target.contentPath
        case "source-present": backend.failBefore = "DELETE " + source.contentPath
        case "source-lost", "target-changed", "retained-changed": backend.failAfter = "DELETE " + source.contentPath
        case "source-sidecar-lost": backend.failAfter = "DELETE " + sourceName
        case "marker-finish-lost":
            backend.onCommit = { key in
                if key.hasPrefix("DELETE ") && key.contains("/managed-file-move-") {
                    backend.failAfter = key
                }
            }
        default: break
        }
        var result: String?
        do { result = try await s.executeManagedLongMove(m, sourceTag: sourceTag, vfs: owner, storage: backend) }
        catch is FileMoveRevisionPendingError {}
        let local = try owner.managedMoveCiphertextURL(operationId: m.operationId)
        try check(try Data(contentsOf: local) == bytes, "immutable ciphertext must remain until durable completion")
        let expectedPhase: [String: String] = ["wrapper-lost": "wrapperAttempted", "name-lost": "nameAttempted",
            "target-absent": "contentAttempted", "target-lost": "contentAttempted", "source-present": "sourceDeleteAttempted",
            "source-lost": "sourceDeleteAttempted", "source-sidecar-lost": "cleanupAttempted", "marker-finish-lost": "finishAttempted",
            "target-changed": "sourceDeleteAttempted", "retained-changed": "sourceDeleteAttempted"]
        if scenario == "healthy" || scenario == "delayed-revision" {
            try check(result != nil && phase(s) == "finished", "healthy transport completes")
        } else {
            try check(result == nil && phase(s) == expectedPhase[scenario], "failure must persist attempted boundary")
            // Model a new transport process with the same persisted SQLite and
            // external nodes; inject independently changed target or local file.
            if scenario == "target-changed" { backend.file(target.contentPath, data: Data("foreign".utf8), tag: "\"new-foreign\"") }
            if scenario == "retained-changed" { try Data("tampered".utf8).write(to: local) }
            backend.onCommit = nil
            let reopened = service()
            do { result = try await reopened.executeManagedLongMove(m, sourceTag: sourceTag, vfs: owner, storage: backend) }
            catch is FileMoveRevisionPendingError {}
            let canFinish = ["target-absent", "source-lost", "source-sidecar-lost", "marker-finish-lost"].contains(scenario)
            try check((result != nil) == canFinish, "cold restart must complete only exact permitted proof")
            try check(try phase(reopened) == (canFinish ? "finished" : expectedPhase[scenario]), "cold phase persisted")
        }
        try check(count("WRAPPER " + targetWrapper) == 1, "never repeat unknown occupied wrapper")
        try check(count("PUT " + targetName) <= 1, "never repeat unknown name publication")
        try check(count("PUT " + target.contentPath) <= (scenario == "target-absent" ? 2 : 1), "only absent target may be retried")
        try check(count("DELETE " + source.contentPath) <= 1 && count("DELETE " + sourceName) <= 1, "no repeated uncertain source DELETE")
        try check(backend.basicDeletes.allSatisfy { $0.path == sourceName && !$0.revision.isEmpty },
                  "only an independently version-observed source name sidecar uses basic DELETE")
        try check(backend.nodes[independent]?.data == Data("untouched".utf8), "unrelated owner unchanged")
        if let tag = result {
            try check(backend.nodes[sourceWrapper] == nil && backend.nodes[source.contentPath] == nil &&
                      backend.nodes[target.contentPath]?.data == bytes && backend.nodes[targetName]?.data == targetNameBytes,
                      "confirmed target independent wrapper and exact ciphertext; source absent")
            // Worker finish alone is not durable namespace completion. Exact
            // WAL success makes actual product release eligible.
            let reopened = service()
            try reopened.releaseCompletedLongMovePayload(m, etag: tag, vfs: owner)
            try check(FileManager.default.fileExists(atPath: local.path), "release blocked before authoritative completion")
            guard let finalDB = reopened.syncDatabase else { throw StorageError.invalidOperation }
            let wal = SyncOperationsWALQueue(syncDatabase: finalDB, vaultId: vaultId)
            try wal.recordWALSuccess(operationId: m.operationId, objectId: objectId, generationId: m.generationId,
                etag: tag, operationType: "move", cleanupLegacyCounterpart: false)
            try reopened.releaseCompletedLongMovePayload(m, etag: tag, vfs: owner)
            try check(!FileManager.default.fileExists(atPath: local.path), "release only after matching authoritative receipt")
            let before = backend.requests
            let again = try await reopened.executeManagedLongMove(m, sourceTag: sourceTag, vfs: owner, storage: backend)
            try check(again == tag && backend.requests == before, "finished durable receipt replay makes zero remote writes")
        } else {
            try check(FileManager.default.fileExists(atPath: local.path), "uncertain case keeps local witness")
            if ["wrapper-lost", "name-lost", "target-lost", "source-present"].contains(scenario) {
                try check(backend.nodes[source.contentPath]?.data == bytes && backend.nodes[sourceName]?.data == sourceNameBytes,
                    "unknown target or source delete preserves original data and sidecar")
            }
            if scenario == "target-changed" {
                try check(backend.nodes[target.contentPath]?.data == Data("foreign".utf8) && backend.nodes[sourceName]?.data == sourceNameBytes,
                    "changed target must not be overwritten or permit source sidecar cleanup")
            }
        }
        print("MANAGED LONG MOVE JOURNAL PASS \(scenario)")
    }
}
