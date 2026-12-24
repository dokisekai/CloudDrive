// Real Cryptomator Format 8 encryption, deterministic read/write fixture with
// explicit exclusive collections and create-only, strong-versioned members.
import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDriveCore
import CloudDriveVaultFormat

private struct ManagedDirectoryCreationFormatFailure: Error, CustomStringConvertible {
    let description: String
}

/// Shared synthetic storage for the independent durable phase-machine tests.
/// It never accesses a network or a real vault.
final class DirectoryCreationPhaseProofStorage: StorageClient {
    struct Node: Equatable {
        let data: Data?
        let tag: String?
        var directory: Bool { data == nil }
    }
    enum Fault: Equatable { case beforeCommit, afterCommit }
    var nodes = [String: Node]()
    var faults = [String: Fault]()
    var mutationAttempts = [String]()
    var genericMkdirs = [String]()
    var exclusiveCreates = [String]()
    var conditionalPuts = [String]()
    var conditionalDeletes = [String]()
    var physicalListPaths = [String]()
    var resourceReadPaths = [String]()
    var pinnedReadPaths = [String]()
    var omittedReceiptPaths = Set<String>()
    var onExclusiveAttempt: ((String) -> Void)?
    var onConditionalAttempt: ((String) -> Void)?
    var onPinnedRead: ((String) -> Void)?
    var inaccessiblePath: String?
    var requiresETagForUpdate: Bool { true }
    var supportsManagedFileMovePhases: Bool { true }
    var externalCleanupStageUnused: Bool { true }
    var hasPathIndependentStrongContentRevision: Bool { true }

    func setDirectory(_ path: String) { nodes[path] = Node(data: nil, tag: nil) }
    func setDirectoryTree(_ path: String) {
        var prefix = ""
        for part in path.split(separator: "/") {
            prefix += "/" + part
            setDirectory(prefix)
        }
    }
    func setFile(_ path: String, _ data: Data, tag: String? = nil) {
        nodes[path] = Node(data: data, tag: tag ?? "\"sha256-" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + "\"")
    }
    private func fault(_ path: String) throws -> Fault? {
        let value = faults.removeValue(forKey: path)
        if value == .beforeCommit { throw URLError(.networkConnectionLost) }
        return value
    }
    func currentResource(path: String) async throws -> StorageResource? {
        resourceReadPaths.append(path)
        if path == inaccessiblePath { throw StorageError.permissionDenied }
        guard let node = nodes[path] else { return nil }
        return StorageResource(path: path, displayName: (path as NSString).lastPathComponent,
            isDirectory: node.directory, contentLength: Int64(node.data?.count ?? 0), etag: node.tag)
    }
    func exists(path: String) async throws -> Bool { try await currentResource(path: path) != nil }
    func listDirectory(path: String) async throws -> [StorageResource] {
        try await listDirectoryPhysicalMetadata(path: path).filter { !$0.displayName.hasPrefix(".clouddrive-") }
    }
    func listDirectoryMetadata(path: String) async throws -> [StorageResource] { try await listDirectory(path: path) }
    func listDirectoryPhysicalMetadata(path: String) async throws -> [StorageResource] {
        physicalListPaths.append(path)
        guard nodes[path]?.directory == true else { throw StorageError.notFound }
        return nodes.filter { ($0.key as NSString).deletingLastPathComponent == path }.sorted { $0.key < $1.key }.map { path, node in
            StorageResource(path: path, displayName: (path as NSString).lastPathComponent,
                isDirectory: node.directory, contentLength: Int64(node.data?.count ?? 0), etag: node.tag)
        }
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        throw StorageError.notSupported("Fixture forbids unpinned reads")
    }
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64,
                      progress: @escaping (Double) -> Void) async throws -> String? {
        pinnedReadPaths.append(path)
        guard let node = nodes[path], let bytes = node.data, Int64(bytes.count) <= maximumBytes,
              ContentRevision.sameStrongETag(node.tag, expectedETag) else { throw StorageError.serverError(statusCode: 412, message: "Fixture pinned read rejected") }
        try bytes.write(to: destinationURL)
        onPinnedRead?(path)
        progress(1)
        return node.tag
    }
    func createDirectory(path: String) async throws {
        mutationAttempts.append(path)
        genericMkdirs.append(path)
        let lose = try fault(path)
        var prefix = ""
        for part in path.split(separator: "/") {
            prefix += "/" + part
            if let node = nodes[prefix], !node.directory { throw StorageError.invalidOperation }
            if nodes[prefix] == nil { setDirectory(prefix) }
        }
        if lose == .afterCommit { throw URLError(.networkConnectionLost) }
    }
    func createManagedMoveWrapperIfAbsent(path: String) async throws {
        mutationAttempts.append(path); exclusiveCreates.append(path)
        let lose = try fault(path)
        onExclusiveAttempt?(path)
        guard nodes[(path as NSString).deletingLastPathComponent]?.directory == true, nodes[path] == nil else {
            throw StorageError.serverError(statusCode: 412, message: "Fixture exclusive directory target already owned")
        }
        setDirectory(path)
        if lose == .afterCommit { throw URLError(.networkConnectionLost) }
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        mutationAttempts.append(remotePath)
        throw StorageError.notSupported("Fixture forbids blind PUT")
    }
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        mutationAttempts.append(remotePath); conditionalPuts.append(remotePath)
        let lose = try fault(remotePath)
        onConditionalAttempt?(remotePath)
        guard nodes[(remotePath as NSString).deletingLastPathComponent]?.directory == true else { throw StorageError.invalidOperation }
        switch mode {
        case .createIfAbsent:
            guard nodes[remotePath] == nil else { throw StorageError.serverError(statusCode: 412, message: "Fixture target already exists") }
        case .replace(let expected):
            guard ContentRevision.sameStrongETag(nodes[remotePath]?.tag, expected) else { throw StorageError.serverError(statusCode: 412, message: "Fixture revision changed") }
        case .forceOverwrite:
            throw StorageError.notSupported("Fixture forbids overwrites")
        }
        setFile(remotePath, try Data(contentsOf: localURL))
        progress(1)
        if lose == .afterCommit { throw URLError(.networkConnectionLost) }
        return omittedReceiptPaths.contains(remotePath) ? nil : nodes[remotePath]?.tag
    }
    func delete(path: String) async throws { throw StorageError.notSupported("Fixture forbids blind recursive delete") }
    func delete(path: String, expectedETag: String?) async throws {
        mutationAttempts.append(path); conditionalDeletes.append(path)
        let lose = try fault(path)
        guard let found = nodes[path], !found.directory,
              ContentRevision.sameStrongETag(found.tag, expectedETag) else { throw StorageError.serverError(statusCode: 412, message: "Fixture delete revision changed") }
        nodes.removeValue(forKey: path)
        if lose == .afterCommit { throw URLError(.networkConnectionLost) }
    }
    func removeEmptyDirectory(path: String, stagingPath: String) async throws {
        mutationAttempts.append(path)
        let lose = try fault(path)
        guard nodes[path]?.directory == true,
              nodes.keys.allSatisfy({ !$0.hasPrefix(path + "/") }) else {
            throw StorageError.indeterminateMutation("Fixture collection not empty")
        }
        nodes.removeValue(forKey: path)
        if lose == .afterCommit { throw URLError(.networkConnectionLost) }
    }
    func move(from sourcePath: String, to destinationPath: String) async throws { throw StorageError.notSupported("Fixture forbids blind MOVE") }
}

func runManagedDirectoryCreationFormatRegression() async throws {
    let backend = DirectoryCreationPhaseProofStorage()
    let format = CryptomatorFormat(masterkey: try VFSEncryption().generateMasterKey().0,
        storageClient: backend, basePath: "/fixture/vault")
    let rootPath = try format.getDirPath(dirId: Data())
    backend.setDirectoryTree(rootPath)
    let pristine = backend.nodes
    let short = "new-directory"
    let long = String(repeating: "屋", count: 80)
    func newPlan(_ name: String) throws -> DirectoryCreationPlan {
        // Keep a separate absent hash shard so the primitive has to qualify
        // that one shared system directory as well as both exclusive leaves.
        for _ in 0..<100 {
            let candidate = try format.makeDirectoryCreationPlan(name: name, parentDirectoryId: "ROOT", directoryId: UUID().uuidString)
            if pristine[(candidate.contentDirectoryPath as NSString).deletingLastPathComponent] == nil { return candidate }
        }
        throw StorageError.invalidOperation
    }
    let shortPlan = try newPlan(short), longPlan = try newPlan(long)
    func require(_ value: Bool, _ label: String) throws {
        if !value { throw ManagedDirectoryCreationFormatFailure(description: label) }
    }
    func reset() {
        backend.nodes = pristine
        backend.faults.removeAll()
        backend.mutationAttempts.removeAll()
        backend.genericMkdirs.removeAll()
        backend.exclusiveCreates.removeAll()
        backend.conditionalPuts.removeAll()
        backend.conditionalDeletes.removeAll()
        backend.omittedReceiptPaths.removeAll()
        backend.onExclusiveAttempt = nil
        backend.onConditionalAttempt = nil
        backend.onPinnedRead = nil
        backend.inaccessiblePath = nil
    }
    func reject(_ label: String, _ action: () async throws -> Void) async throws {
        var failed = false
        do { try await action() } catch { failed = true }
        try require(failed, "Expected fail-closed: " + label)
        print("MANAGED MKDIR FORMAT PASS rejected " + label)
    }
    func reserveAndBackup(_ plan: DirectoryCreationPlan) async throws -> String {
        try await format.reserveDirectoryCreationContent(plan)
        return try await format.publishDirectoryCreationBackup(plan)
    }
    func preparePointer(_ plan: DirectoryCreationPlan) async throws -> (String, String?) {
        let backup = try await reserveAndBackup(plan)
        try await format.reserveDirectoryCreationWrapper(plan)
        let name = try await format.publishDirectoryCreationName(plan)
        return (backup, name)
    }
    func capture(_ plan: DirectoryCreationPlan) async throws -> DirectoryCreationPhysicalReceipt {
        try await format.captureDirectoryCreationPhysicalReceipt(name: plan.name, parentDirectoryId: plan.parentId, directoryId: plan.directoryId)
    }

    for plan in [shortPlan, longPlan] {
        reset()
        let roundtrip = try JSONDecoder().decode(DirectoryCreationPlan.self, from: JSONEncoder().encode(plan))
        try require(roundtrip == plan && (plan.namePath != nil) == (plan.name == long), "Immutable canonical plan")
        let (backup, name) = try await preparePointer(plan)
        let tag = try await format.publishDirectoryCreationPointer(plan, backupETag: backup, nameETag: name)
        let receipt = try await capture(plan)
        let bytes = backend.nodes[plan.pointerPath]?.data
        try require(receipt.directoryId == plan.directoryId && receipt.pointerETag == tag
                    && receipt.backupETag == backup && receipt.nameETag == name && bytes == Data(plan.directoryId.utf8),
                    "Actual encrypted backup + original UUID receipt")
        let expectedPuts = [plan.backupPath] + (plan.namePath.map { [$0] } ?? []) + [plan.pointerPath]
        let shard = (plan.contentDirectoryPath as NSString).deletingLastPathComponent
        try require(backend.genericMkdirs == [shard] && backend.exclusiveCreates == [plan.contentDirectoryPath, plan.entryPath]
                    && backend.conditionalPuts == expectedPuts && backend.conditionalDeletes.isEmpty,
                    "Only hash shard generic mkdir; exact leaves exclusively reserved; one create-only PUT per member")
        let count = backend.mutationAttempts.count
        let repeated = try await capture(plan)
        try require(repeated == receipt && backend.mutationAttempts.count == count, "Repeated receipt is read-only")
        print("MANAGED MKDIR FORMAT PASS \(plan.namePath == nil ? "ordinary" : "shortened") directory, exact phase order and UUID")
    }

    reset()
    backend.setDirectory(shortPlan.entryPath)
    try await reject("preexisting foreign empty wrapper before reservation") { try await format.reserveDirectoryCreationContent(shortPlan) }
    try require(backend.mutationAttempts.isEmpty, "Unknown wrapper was touched")

    reset()
    backend.setDirectory(longPlan.entryPath)
    backend.setFile(longPlan.namePath!, longPlan.nameBytes!)
    try await reject("preexisting foreign partial shortened wrapper even with matching deterministic name") {
        try await format.reserveDirectoryCreationContent(longPlan)
    }
    try require(backend.mutationAttempts.isEmpty && backend.nodes[longPlan.namePath!]?.data == longPlan.nameBytes,
                "Foreign matching sidecar cannot be adopted")

    reset()
    backend.setDirectoryTree(shortPlan.contentDirectoryPath)
    try await reject("preexisting foreign UUID content directory") { try await format.reserveDirectoryCreationContent(shortPlan) }
    try require(backend.mutationAttempts.isEmpty, "Unknown hashed collection cannot be adopted")

    reset()
    try await format.reserveDirectoryCreationContent(shortPlan)
    backend.setFile(shortPlan.contentDirectoryPath + "/.clouddrive-nas-lock", Data("foreign".utf8))
    let beforeForeign = backend.mutationAttempts.count
    try await reject("unknown physical member after content reservation") { _ = try await format.publishDirectoryCreationBackup(shortPlan) }
    try require(backend.mutationAttempts.count == beforeForeign && backend.nodes[shortPlan.backupPath] == nil, "Unexpected child blocked before PUT")

    // Exclusive collection response loss: after commit the leaf now exists
    // but Format refuses to adopt it on a repeated reserve; only authoritative
    // absence permits the worker to dispatch again.
    for mode in [DirectoryCreationPhaseProofStorage.Fault.beforeCommit, .afterCommit] {
        reset()
        backend.faults[shortPlan.contentDirectoryPath] = mode
        try await reject("content exclusive response loss \(mode)") { try await format.reserveDirectoryCreationContent(shortPlan) }
        if mode == .afterCommit {
            let count = backend.exclusiveCreates.count
            try await reject("already present unknown content collection") { try await format.reserveDirectoryCreationContent(shortPlan) }
            try require(backend.exclusiveCreates.count == count && backend.nodes[shortPlan.backupPath] == nil,
                        "Unknown committed reserve did not re-dispatch/adopt")
        } else {
            try await format.reserveDirectoryCreationContent(shortPlan)
            try require(backend.exclusiveCreates.count == 2 && backend.nodes[shortPlan.contentDirectoryPath]?.directory == true,
                        "Confirmed absence permits another exclusive attempt")
        }
    }

    reset()
    _ = try await reserveAndBackup(shortPlan)
    backend.faults[shortPlan.entryPath] = .afterCommit
    try await reject("wrapper exclusive response loss after commit") { try await format.reserveDirectoryCreationWrapper(shortPlan) }
    let wrapperDispatches = backend.exclusiveCreates.count
    try await reject("unknown existing empty wrapper must not be adopted") { try await format.reserveDirectoryCreationWrapper(shortPlan) }
    try require(wrapperDispatches == backend.exclusiveCreates.count && backend.nodes[shortPlan.pointerPath] == nil,
                "No repeat exclusive wrapper or blind pointer publication")

    reset()
    _ = try await reserveAndBackup(shortPlan)
    backend.onExclusiveAttempt = { path in if path == shortPlan.entryPath { backend.setDirectory(path) } }
    try await reject("foreign wrapper wins exclusive creation race") { try await format.reserveDirectoryCreationWrapper(shortPlan) }
    try require(backend.nodes[shortPlan.entryPath]?.directory == true && backend.nodes[shortPlan.pointerPath] == nil,
                "Concurrent owner preserved")

    // Uncertain backup/name publication cannot reuse an existing member as
    // acknowledged new PUT. The worker records the attempted phase and holds.
    reset()
    try await format.reserveDirectoryCreationContent(shortPlan)
    backend.faults[shortPlan.backupPath] = .afterCommit
    try await reject("backup response loss after commit") { _ = try await format.publishDirectoryCreationBackup(shortPlan) }
    let backupCount = backend.conditionalPuts.count
    try await reject("already present unknown backup") { _ = try await format.publishDirectoryCreationBackup(shortPlan) }
    try require(backend.conditionalPuts.count == backupCount && backend.nodes[shortPlan.backupPath] != nil,
                "No repeated or adopted uncertain backup")

    reset()
    _ = try await reserveAndBackup(longPlan)
    try await format.reserveDirectoryCreationWrapper(longPlan)
    backend.faults[longPlan.namePath!] = .afterCommit
    try await reject("name sidecar response loss after commit") { _ = try await format.publishDirectoryCreationName(longPlan) }
    let nameCount = backend.conditionalPuts.count
    try await reject("already present unknown identical name") { _ = try await format.publishDirectoryCreationName(longPlan) }
    try require(backend.conditionalPuts.count == nameCount && backend.nodes[longPlan.pointerPath] == nil,
                "No repeated or adopted uncertain name")

    reset()
    let staleBackup = try await preparePointer(longPlan)
    let encryptedBackup = backend.nodes[longPlan.backupPath]!.data!
    backend.setFile(longPlan.backupPath, encryptedBackup, tag: "\"new-backup-version\"")
    let beforeStaleBackup = backend.conditionalPuts.count
    try await reject("same bytes but newer accepted backup revision") {
        _ = try await format.publishDirectoryCreationPointer(longPlan, backupETag: staleBackup.0, nameETag: staleBackup.1)
    }
    try require(backend.conditionalPuts.count == beforeStaleBackup && backend.nodes[longPlan.pointerPath] == nil,
                "Pointer did not adopt freshly observed backup tag")

    reset()
    let staleName = try await preparePointer(longPlan)
    backend.setFile(longPlan.namePath!, longPlan.nameBytes!, tag: "\"new-name-version\"")
    let beforeStaleName = backend.conditionalPuts.count
    try await reject("same bytes but newer accepted shortened name revision") {
        _ = try await format.publishDirectoryCreationPointer(longPlan, backupETag: staleName.0, nameETag: staleName.1)
    }
    try require(backend.conditionalPuts.count == beforeStaleName && backend.nodes[longPlan.pointerPath] == nil,
                "Pointer did not adopt freshly observed name tag")

    reset()
    let beforeForeignPointer = try await preparePointer(longPlan)
    backend.setFile(longPlan.entryPath + "/foreign", Data("winner".utf8))
    try await reject("unknown wrapper member after name confirmation") {
        _ = try await format.publishDirectoryCreationPointer(longPlan, backupETag: beforeForeignPointer.0, nameETag: beforeForeignPointer.1)
    }
    try require(backend.nodes[longPlan.pointerPath] == nil && backend.nodes[longPlan.entryPath + "/foreign"] != nil,
                "Foreign wrapper bytes remain intact")

    reset()
    let race = try await preparePointer(shortPlan)
    let other = Data(UUID().uuidString.utf8)
    backend.onConditionalAttempt = { path in if path == shortPlan.pointerPath { backend.setFile(path, other) } }
    try await reject("foreign pointer wins conditional publication") {
        _ = try await format.publishDirectoryCreationPointer(shortPlan, backupETag: race.0, nameETag: race.1)
    }
    try require(backend.nodes[shortPlan.pointerPath]?.data == other, "Conditional publication overwrote foreign pointer")

    // The pointer is different from backup/name because its original UUID and
    // the previous strong versions are durable independent evidence. Surface
    // loss; only the caller may reconcile with a strict read-only receipt.
    for omit in [false, true] {
        reset()
        let prior = try await preparePointer(longPlan)
        if omit { backend.omittedReceiptPaths.insert(longPlan.pointerPath) }
        else { backend.faults[longPlan.pointerPath] = .afterCommit }
        try await reject(omit ? "pointer acknowledged without strong tag" : "pointer committed response lost") {
            _ = try await format.publishDirectoryCreationPointer(longPlan, backupETag: prior.0, nameETag: prior.1)
        }
        let dispatches = backend.conditionalPuts.count
        let proof = try await capture(longPlan)
        try require(proof.directoryId == longPlan.directoryId && proof.backupETag == prior.0 && proof.nameETag == prior.1
                    && backend.conditionalPuts.count == dispatches, "Original UUID and accepted prior versions recover read-only")
        try await reject("existing pointer must not be reissued") {
            _ = try await format.publishDirectoryCreationPointer(longPlan, backupETag: prior.0, nameETag: prior.1)
        }
        try require(backend.conditionalPuts.count == dispatches, "No duplicate pointer PUT")
        print("MANAGED MKDIR FORMAT PASS original pointer strict read-only reconciliation")
    }

    reset()
    let tampered = DirectoryCreationPlan(directoryId: shortPlan.directoryId, name: shortPlan.name, parentId: shortPlan.parentId,
        entryPath: shortPlan.entryPath + "-other", contentDirectoryPath: shortPlan.contentDirectoryPath, namePath: nil, nameBytes: nil)
    try await reject("tampered accepted plan") { try await format.reserveDirectoryCreationContent(tampered) }
    try require(backend.mutationAttempts.isEmpty, "Tampered layout reached storage")
    try await reject("protected ROOT directory identity") {
        _ = try format.makeDirectoryCreationPlan(name: "root", parentDirectoryId: "ROOT", directoryId: "ROOT")
    }
    try require(backend.mutationAttempts.isEmpty, "Protected ROOT reached storage")
}
