// Actual Cryptomator cryptor and canonical Format 8 paths. Only synthesized
// storage nodes are used, and all mutating adapter methods reject after setup.
import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDriveCore
import CloudDriveVaultFormat

private struct DirectoryFormatProofFailure: Error, CustomStringConvertible {
    let description: String
}

private final class DirectoryFormatProofStorage: StorageClient {
    struct Node: Equatable {
        let data: Data?
        let tag: String?
        var directory: Bool { data == nil }
    }
    var nodes = [String: Node]()
    var settingUp = true
    // Opt-in only for the separate CRUD selection test; proof-only cases remain read-only.
    var permitsSelectionDeletion = false
    var deletionPaths: [String] = []
    var mutationAttempts = 0
    var repairDestination: String?
    var onRepairAttempt: (() -> Void)?
    var dropRepairResponse = false
    var inaccessibleResource: String?
    var malformedDeliveryPath: String?
    var forcedPinnedReadPath: String?
    var duplicateListingPath: String?
    var onPinnedRead: ((String) -> Void)?
    var externalCleanupStageUnused = true
    var requiresETagForUpdate: Bool { true }
    var hasPathIndependentStrongContentRevision: Bool { true }

    func setDirectory(_ path: String) { nodes[path] = Node(data: nil, tag: nil) }
    func setFile(_ path: String, _ bytes: Data, tag: String? = nil) {
        nodes[path] = Node(data: bytes, tag: tag ?? "\"sha256-" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() + "\"")
    }
    func currentResource(path: String) async throws -> StorageResource? {
        if path == inaccessibleResource { throw StorageError.permissionDenied }
        guard let node = nodes[path] else { return nil }
        return StorageResource(path: path, displayName: (path as NSString).lastPathComponent,
            isDirectory: node.directory, contentLength: Int64(node.data?.count ?? 0), etag: node.tag)
    }
    func listDirectory(path: String) async throws -> [StorageResource] {
        try await listDirectoryPhysicalMetadata(path: path).filter { !$0.displayName.hasPrefix(".clouddrive-") }
    }
    func listDirectoryMetadata(path: String) async throws -> [StorageResource] { try await listDirectory(path: path) }
    func listDirectoryPhysicalMetadata(path: String) async throws -> [StorageResource] {
        guard nodes[path]?.directory == true else { throw StorageError.notFound }
        let entries = nodes.filter { ($0.key as NSString).deletingLastPathComponent == path }.sorted { $0.key < $1.key }
        var result = entries.map { path, node in
            StorageResource(path: path, displayName: (path as NSString).lastPathComponent,
                            isDirectory: node.directory, contentLength: Int64(node.data?.count ?? 0), etag: node.tag)
        }
        if duplicateListingPath == path, let first = result.first { result.append(first) }
        return result
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        throw DirectoryFormatProofFailure(description: "Unpinned download forbidden")
    }
    func downloadFile(path:String,to destinationURL:URL,expectedETag:String?,progress:@escaping(Double)->Void) async throws -> String? {
        try await downloadFile(path:path,to:destinationURL,expectedETag:expectedETag,maximumBytes:Int64.max,progress:progress)
    }
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64,
                      progress: @escaping (Double) -> Void) async throws -> String? {
        if path == forcedPinnedReadPath { throw StorageError.serverError(statusCode: 412, message: "Fixture structural revision changed") }
        guard let node = nodes[path], let data = node.data, Int64(data.count) <= maximumBytes,
              ContentRevision.sameStrongETag(node.tag, expectedETag) else {
            throw StorageError.serverError(statusCode: 412, message: "Fixture pinned read rejected")
        }
        try data.write(to: destinationURL)
        onPinnedRead?(path)
        progress(1)
        return path == malformedDeliveryPath ? "\"wrong-delivered-version\"" : node.tag
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        mutationAttempts += 1
        throw DirectoryFormatProofFailure(description: "Unconditioned upload forbidden")
    }
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode,
                    progress: @escaping (Double) -> Void) async throws -> String? {
        mutationAttempts += 1
        guard settingUp || remotePath == repairDestination, case .createIfAbsent = mode,
              nodes[(remotePath as NSString).deletingLastPathComponent]?.directory == true else {
            throw StorageError.serverError(statusCode: 412, message: "Fixture publication rejected")
        }
        if !settingUp { onRepairAttempt?() }
        guard nodes[remotePath] == nil else {
            throw StorageError.serverError(statusCode: 412, message: "Fixture publication target exists")
        }
        setFile(remotePath, try Data(contentsOf: localURL))
        progress(1)
        if !settingUp && dropRepairResponse { throw URLError(.networkConnectionLost) }
        return nodes[remotePath]?.tag
    }
    func createDirectory(path: String) async throws {
        mutationAttempts += 1
        guard settingUp else { throw DirectoryFormatProofFailure(description: "Proof attempted mkdir") }
        var prefix = ""
        for component in path.split(separator: "/") {
            prefix += "/" + component
            if let existing = nodes[prefix], !existing.directory { throw StorageError.invalidOperation }
            setDirectory(prefix)
        }
    }
    func exists(path: String) async throws -> Bool { nodes[path] != nil }
    func delete(path: String) async throws {
        mutationAttempts += 1
        guard permitsSelectionDeletion else { throw DirectoryFormatProofFailure(description: "Proof attempted DELETE") }
        guard let node = nodes[path] else { throw StorageError.notFound }
        if node.directory && nodes.keys.contains(where: { ($0 as NSString).deletingLastPathComponent == path }) {
            throw DirectoryFormatProofFailure(description: "Selection attempted recursive backend collection delete")
        }
        deletionPaths.append(path)
        nodes.removeValue(forKey: path)
    }
    func delete(path: String, expectedETag: String?) async throws {
        mutationAttempts += 1
        throw DirectoryFormatProofFailure(description: "Proof attempted conditional DELETE")
    }
    func move(from sourcePath: String, to destinationPath: String) async throws {
        mutationAttempts += 1
        throw DirectoryFormatProofFailure(description: "Proof attempted MOVE")
    }
    func removeEmptyDirectory(path: String, stagingPath: String) async throws {
        mutationAttempts += 1
        throw DirectoryFormatProofFailure(description: "Proof attempted collection cleanup")
    }
}

func runSettledDirectoryFormatProofRegression() async throws {
    func check(_ condition: Bool, _ label: String) throws {
        if !condition { throw DirectoryFormatProofFailure(description: label) }
    }
    let storage = DirectoryFormatProofStorage()
    let key = try VFSEncryption().generateMasterKey().0
    let format = CryptomatorFormat(masterkey: key, storageClient: storage, basePath: "/fixture/vault")
    let clearURL = FileManager.default.temporaryDirectory.appendingPathComponent("directory-format-fixture-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: clearURL) }
    try Data((0..<4096).map { UInt8($0 % 251) }).write(to: clearURL)
    let root = try await format.createDirectory(name: "root", parentDirId: Data())
    let longName = String(repeating: "树", count: 80)
    let child = try await format.createDirectory(name: longName, parentDirId: format.dirIdData(from: root.id))
    let file = try await format.uploadFile(localURL: clearURL, name: "file.txt",
        parentDirId: format.dirIdData(from: root.id), mode: .createIfAbsent)
    let nested = try await format.uploadFile(localURL: clearURL, name: longName + ".bin",
        parentDirId: format.dirIdData(from: child.id), mode: .createIfAbsent)
    let unrelated = try await format.createDirectory(name: "unrelated", parentDirId: Data())
    // A real encrypted first CREATE can leave a truncated ciphertext after the
    // PUT connection drops. Read and authenticate its complete chunks, but
    // never call the upload a success or mutate the backend during observation.
    let abortedURL=FileManager.default.temporaryDirectory.appendingPathComponent("aborted-create-proof-"+UUID().uuidString)
    defer {try? FileManager.default.removeItem(at:abortedURL)}
    let abortedBytes=Data((0..<100_000).map{UInt8($0%251)})
    try abortedBytes.write(to:abortedURL)
    let aborted=try await format.uploadFile(localURL:abortedURL,name:"aborted-proof.bin",parentDirId:format.dirIdData(from:root.id),mode:.createIfAbsent)
    let abortedPath=aborted.remotePath!,fullCipher=storage.nodes[abortedPath]!.data!
    let truncated=Data(fullCipher.prefix(68+2*32796+123))
    storage.setFile(abortedPath,truncated)
    let mutationsBeforeObservation=storage.mutationAttempts
    let observation=try await format.observeAbortedUploadForDeletion(localURL:abortedURL,name:"aborted-proof.bin",parentDirId:format.dirIdData(from:root.id),targetPath:abortedPath,acceptedSize:Int64(abortedBytes.count))
    try check(observation?.ciphertextSize==Int64(truncated.count) && observation?.etag==storage.nodes[abortedPath]?.tag,"Authenticated partial ciphertext must carry actual revision and size")
    var other=abortedBytes;other[0]^=0xff;try other.write(to:abortedURL)
    let wrong=try await format.observeAbortedUploadForDeletion(localURL:abortedURL,name:"aborted-proof.bin",parentDirId:format.dirIdData(from:root.id),targetPath:abortedPath,acceptedSize:Int64(abortedBytes.count))
    try check(wrong==nil,"Authenticated prefix from different plaintext cannot authorize interrupted create deletion")
    try abortedBytes.write(to:abortedURL);storage.setFile(abortedPath,fullCipher)
    let complete=try await format.observeAbortedUploadForDeletion(localURL:abortedURL,name:"aborted-proof.bin",parentDirId:format.dirIdData(from:root.id),targetPath:abortedPath,acceptedSize:Int64(abortedBytes.count))
    try check(complete==nil,"Complete ciphertext must use ordinary upload proof, never interrupted-create observation")
    let baseTag=storage.nodes[abortedPath]!.tag
    try other.write(to:abortedURL)
    let preserved=try await format.observeAbortedUploadForDeletion(localURL:abortedURL,name:"aborted-proof.bin",parentDirId:format.dirIdData(from:root.id),targetPath:abortedPath,acceptedSize:Int64(abortedBytes.count),expectedBaseETag:baseTag)
    try check(preserved?.retainedBaseRevision==true && preserved?.etag==baseTag,"Interrupted modification can retain the exact original confirmed revision")
    try abortedBytes.write(to:abortedURL)
    storage.nodes.removeValue(forKey:abortedPath)
    let absent=try await format.observeAbortedUploadForDeletion(localURL:abortedURL,name:"aborted-proof.bin",parentDirId:format.dirIdData(from:root.id),targetPath:abortedPath,acceptedSize:Int64(abortedBytes.count))
    try check(absent != nil && absent?.etag==nil && absent?.ciphertextSize==nil && storage.mutationAttempts==mutationsBeforeObservation,"Exact absence must not dispatch a new PUT or DELETE")
    print("ABORTED CREATE FORMAT PASS: partial authenticated, wrong plaintext rejected, complete never cancelled, missing observed without writes")

    let vaultId = "directory-format-" + UUID().uuidString
    func entry(_ item: VirtualFileItem) throws -> AcceptedDirectoryDeleteEntry {
        guard let path = item.remotePath else { throw StorageError.invalidOperation }
        return AcceptedDirectoryDeleteEntry(objectId: item.id, stableId: "stable-" + item.id, parentId: item.parentId, name: item.name,
            isDirectory: item.isDirectory, entryPath: path, contentDirectoryPath: item.isDirectory ? try format.getDirPath(dirId: format.dirIdData(from: item.id)) : nil,
            acceptedETag: item.etag)
    }
    let rootEntry = try entry(root), childEntry = try entry(child), fileEntry = try entry(file), nestedEntry = try entry(nested)
    let snapshot = AcceptedDirectoryDeleteSnapshot(vaultId: vaultId, root: rootEntry, children: [childEntry, fileEntry, nestedEntry], snapshotComplete: true)
    let operationId = UUID().uuidString
    let rootContent = rootEntry.contentDirectoryPath!
    let childContent = childEntry.contentDirectoryPath!
    let rootPointer = rootEntry.entryPath + "/dir.c9r"
    let rootBackup = rootContent + "/dirid.c9r"
    let childName = childEntry.entryPath + "/name.c9s"
    let nestedWrapper = (nestedEntry.entryPath as NSString).deletingLastPathComponent
    let nestedName = nestedWrapper + "/name.c9s"
    let unrelatedBackup = try format.getDirPath(dirId: format.dirIdData(from: unrelated.id)) + "/dirid.c9r"
    try check(childEntry.entryPath.hasSuffix(".c9s") && nestedEntry.entryPath.hasSuffix(".c9s/contents.c9r"), "Fixture must include actual shortened directory and file")
    // Reproduce the authentic header-only backup written by older vault builds.
    try Data().write(to: clearURL)
    let emptyFile = try await format.uploadFile(localURL: clearURL, name: "empty-proof-fixture", parentDirId: Data(), mode: .createIfAbsent)
    guard let emptyPath = emptyFile.remotePath, let emptyCiphertext = storage.nodes.removeValue(forKey: emptyPath)?.data else {
        throw DirectoryFormatProofFailure(description: "Cannot create authenticated empty backup fixture")
    }
    storage.settingUp = false
    storage.mutationAttempts = 0
    let pristine = storage.nodes
    // Normal single-writer deletion discovers the current physical members
    // at one directory level; an extra valid cloud-only child needs no old
    // local snapshot or version, and no ordinary payload is downloaded.
    do {
        let rootNode=SingleWriterDeleteNode(name:root.name,parentId:root.parentId,entryPath:rootEntry.entryPath,directoryId:root.id)
        let extra=try format.getFileRemotePath(name:"cloud-only.txt",parentDirId:format.dirIdData(from:root.id))
        storage.nodes[extra.remotePath] = .init(data:Data("opaque".utf8),tag:nil)
        var fetched=[String]()
        storage.onPinnedRead={ fetched.append($0) }
        let frame=try await format.prepareSingleWriterDeleteFrame(node:rootNode,requireBackup:true)
        try check(frame.children.contains(where:{$0.entryPath==extra.remotePath && $0.directoryId==nil})
            && frame.children.contains(where:{$0.directoryId==child.id})
            && !frame.children.contains(where:{$0.entryPath==nestedEntry.entryPath}),
            "Current traversal discovers cloud-only and direct child, not nested tree")
        let extraNode=frame.children.first(where:{$0.entryPath==extra.remotePath})!
        let leaf=try await format.prepareSingleWriterDeleteFrame(node:extraNode)
        try check(leaf.actions.count==1 && leaf.actions[0].observedRevision==nil && leaf.children.isEmpty,
                  "Current traversal basic file unlink does not require an ETag")
        let nestedFrame=try await format.prepareSingleWriterDeleteFrame(node:frame.children.first(where:{$0.directoryId==child.id})!,requireBackup:true)
        try check(nestedFrame.children.contains(where:{$0.entryPath==nestedEntry.entryPath}) &&
                  !fetched.contains(extra.remotePath) && !fetched.contains(fileEntry.entryPath) && !fetched.contains(nestedEntry.entryPath),
                  "Directory traversal reads only structural metadata, not ordinary or long file payload")
        let nestedLeaf=try await format.prepareSingleWriterDeleteFrame(node:nestedFrame.children.first(where:{$0.entryPath==nestedEntry.entryPath})!)
        try check(nestedLeaf.actions.count==3 && nestedLeaf.actions.first?.path==nestedEntry.entryPath && nestedLeaf.actions.last?.isDirectory==true,
                  "Long file cleanup retains ordered contents/name/wrapper structure")
        storage.setFile(rootBackup,Data("corrupt".utf8))
        var rejected=false
        do { _ = try await format.prepareSingleWriterDeleteFrame(node:rootNode,requireBackup:true) }
        catch { rejected = SingleWriterDeletionFailure.isStructureMessage(error.localizedDescription) }
        try check(rejected && storage.mutationAttempts==0,"Invalid directory backup produces explicit structure error before mutation")
        try check(!SingleWriterDeletionFailure.isTransientProofError(SingleWriterDeletionFailure.structureError)
            && SingleWriterDeletionFailure.isTransientProofError(StorageError.indeterminateMutation("Delete outcome unverified; absence proof required")),
            "Structural corruption must not be classified as transient network proof")
        storage.nodes=pristine; storage.forcedPinnedReadPath = rootBackup
        var rejectedRead = false
        do { _ = try await format.prepareSingleWriterDeleteFrame(node:rootNode,requireBackup:true) }
        catch { rejectedRead = SingleWriterDeletionFailure.isStructureMessage(error.localizedDescription) }
        try check(rejectedRead && storage.mutationAttempts == 0, "Structural 412 is represented as a safe proof hold, never a network failure")
        storage.forcedPinnedReadPath = nil; storage.onPinnedRead=nil
        print("SINGLE WRITER DIRECTORY FRAME PASS: direct discovery, cloud-only/no-ETag file, authenticated structure, no payload reads")
    }

    func capture(_ accepted: AcceptedDirectoryDeleteSnapshot = snapshot) async throws -> [AcceptedDirectoryPhysicalDeleteProof] {
        try await format.prepareSettledDirectoryDeletePhysicalProofs(snapshot: accepted, operationId: operationId)
    }
    let proofs = try await capture()
    let reloaded = try JSONDecoder().decode([AcceptedDirectoryPhysicalDeleteProof].self, from: JSONEncoder().encode(proofs))
    let replayed = try await capture()
    try check(proofs == reloaded && proofs == replayed && storage.nodes == pristine, "Captured proof deterministic, Codable, and read-only")
    let byID = Dictionary(uniqueKeysWithValues: proofs.map { ($0.objectId, $0) })
    try check(byID[rootEntry.objectId]?.actions.map(\.path) == [rootBackup, rootContent, rootPointer, rootEntry.entryPath], "Normal directory exact backup→content→pointer→wrapper order")
    try check(byID[childEntry.objectId]?.actions.map(\.path) == [childContent + "/dirid.c9r", childContent, childEntry.entryPath + "/dir.c9r", childName, childEntry.entryPath], "Shortened directory exact actions")
    try check(byID[fileEntry.objectId]?.actions.map(\.path) == [fileEntry.entryPath], "Ordinary file exact pinned action")
    try check(byID[nestedEntry.objectId]?.actions.map(\.path) == [nestedEntry.entryPath, nestedName, nestedWrapper], "Shortened file exact actions")
    let actions = proofs.flatMap(\.actions)
    try check(actions.count == 13 && Set(actions.map(\.path)).count == 13, "Every physical action belongs once to the accepted tree")
    for action in actions where action.kind == .member {
        try check(action.etag == pristine[action.path]?.tag && action.etag != nil,
                  "Action must keep exact read-only pinned revision: " + action.path)
    }
    let stages = actions.compactMap(\.stagePath)
    try check(stages.count == 5 && Set(stages).count == 5
              && stages.allSatisfy { $0.hasPrefix("/fixture/.clouddrive-transactions/") },
              "Distinct deterministic stage siblings outside vault")
    print("DIRECTORY FORMAT PROOF PASS authentic root/ordinary + shortened directory/file 13 exact immutable actions")

    func reject(_ reason: String, altered: AcceptedDirectoryDeleteSnapshot? = nil, mutate: () throws -> Void) async throws {
        storage.nodes = pristine
        storage.malformedDeliveryPath = nil
        storage.duplicateListingPath = nil
        storage.onPinnedRead = nil
        storage.externalCleanupStageUnused = true
        storage.mutationAttempts = 0
        try mutate()
        let before = storage.nodes
        var rejected = false
        do { _ = try await capture(altered ?? snapshot) } catch { rejected = true }
        try check(rejected && storage.mutationAttempts == 0, "Unproven capture accepted or modified storage: " + reason)
        if storage.onPinnedRead == nil { try check(storage.nodes == before, "Read-only rejection changed remote fixture") }
        print("DIRECTORY FORMAT PROOF PASS rejected " + reason)
    }
    try await reject("wrong dir.c9r identity") { storage.setFile(rootPointer, Data(unrelated.id.utf8)) }
    try await reject("leading newline identity (only trailing CR/LF permitted)") { storage.setFile(rootPointer, Data(("\n" + root.id).utf8)) }
    try await reject("authentic encrypted dirid.c9r backup of another directory") { storage.setFile(rootBackup, pristine[unrelatedBackup]!.data!) }
    try await reject("strict proof refuses authenticated empty legacy backup") { storage.setFile(rootBackup, emptyCiphertext) }
    storage.nodes = pristine
    storage.setFile(rootBackup, emptyCiphertext)
    let legacyBefore = storage.nodes
    let legacyProofs = try await format.prepareSettledDirectoryDeletePhysicalProofs(snapshot: snapshot,
        operationId: operationId, allowAuthenticatedLegacyParentBackup: true)
    try check(legacyProofs.first(where: { $0.objectId == rootEntry.objectId })?.actions.first?.etag == storage.nodes[rootBackup]?.tag &&
        storage.nodes == legacyBefore && storage.mutationAttempts == 0, "Legacy empty backup must remain revision-pinned and read-only")
    storage.nodes = pristine
    storage.setFile(rootBackup, pristine[unrelatedBackup]!.data!)
    var rejectedWrongLegacy = false
    do { _ = try await format.prepareSettledDirectoryDeletePhysicalProofs(snapshot: snapshot,
        operationId: operationId, allowAuthenticatedLegacyParentBackup: true) } catch { rejectedWrongLegacy = true }
    try check(rejectedWrongLegacy && storage.mutationAttempts == 0, "Legacy exception must never authorize a wrong nonempty identity")
    print("DIRECTORY FORMAT PROOF PASS explicit authentic header-only legacy backup; wrong identity refused")
    let childBackup = childContent + "/dirid.c9r"
    try await reject("strict proof refuses historical encrypted parent backup") { storage.setFile(childBackup, pristine[rootBackup]!.data!) }
    storage.nodes = pristine
    storage.setFile(childBackup, pristine[rootBackup]!.data!)
    let parentLegacyBefore = storage.nodes
    let parentLegacyProofs = try await format.prepareSettledDirectoryDeletePhysicalProofs(snapshot: snapshot,
        operationId: operationId, allowAuthenticatedLegacyParentBackup: true)
    try check(parentLegacyProofs.first(where: { $0.objectId == childEntry.objectId })?.actions.first?.etag == storage.nodes[childBackup]?.tag &&
        storage.nodes == parentLegacyBefore && storage.mutationAttempts == 0, "Only exact historical parent backup is accepted read-only")
    print("DIRECTORY FORMAT PROOF PASS authenticated exact legacy parent backup")
    storage.nodes = pristine
    storage.setFile(childBackup, emptyCiphertext)
    var rejectedUnprovenRootParent = false
    do { _ = try await format.prepareSettledDirectoryDeletePhysicalProofs(snapshot: snapshot, operationId: operationId,
        allowAuthenticatedLegacyParentBackup: true) } catch { rejectedUnprovenRootParent = true }
    try check(rejectedUnprovenRootParent, "Header-only backup for non-root child requires a historical root-parent receipt")
    let historicalBefore = storage.nodes
    let historicalProofs = try await format.prepareSettledDirectoryDeletePhysicalProofs(snapshot: snapshot, operationId: operationId,
        allowAuthenticatedLegacyParentBackup: true, confirmedHistoricalLegacyParents: [childEntry.objectId: ["ROOT"]])
    try check(historicalProofs.first(where: { $0.objectId == childEntry.objectId })?.actions.first?.etag == storage.nodes[childBackup]?.tag &&
        storage.nodes == historicalBefore && storage.mutationAttempts == 0, "Historical exact parent evidence pins original backup without mutating storage")
    print("DIRECTORY FORMAT PROOF PASS historical root parent after MOVE requires explicit evidence")
    var rejectedModernLegacy = false
    do { _ = try await format.prepareSettledDirectoryDeletePhysicalProofs(snapshot: snapshot, operationId: operationId,
        allowAuthenticatedLegacyParentBackup: true, confirmedHistoricalLegacyParents: [childEntry.objectId: ["ROOT"]],
        strictBackupOwners: [childEntry.objectId]) } catch { rejectedModernLegacy = true }
    try check(rejectedModernLegacy && storage.mutationAttempts == 0, "Modern receipt owner never accepts a legacy parent backup")
    storage.nodes = pristine
    let excludedID = UUID().uuidString
    let excludedContent = try format.getDirPath(dirId: format.dirIdData(from: excludedID))
    let excludedEntry = AcceptedDirectoryDeleteEntry(objectId: excludedID, stableId: "local-only-" + excludedID,
        parentId: rootEntry.objectId, name: "ignored-folder.nosync", isDirectory: true,
        entryPath: excludedID, contentDirectoryPath: excludedContent, acceptedETag: nil, localOnly: true)
    let excludedFilePath = try format.getFileRemotePath(name: "local.txt", parentDirId: format.dirIdData(from: excludedID)).remotePath
    let excludedFile = AcceptedDirectoryDeleteEntry(objectId: "local-file", stableId: "local-only-file",
        parentId: excludedID, name: "local.txt", isDirectory: false, entryPath: excludedFilePath,
        contentDirectoryPath: nil, acceptedETag: nil, localOnly: true)
    let localSnapshot = AcceptedDirectoryDeleteSnapshot(vaultId: vaultId, root: rootEntry,
        children: snapshot.children + [excludedEntry, excludedFile], snapshotComplete: true)
    let localProofs = try await format.prepareSettledDirectoryDeletePhysicalProofs(snapshot: localSnapshot,
        operationId: operationId, allowLocalOnlyAbsenceProof: true)
    try check(localProofs.count == proofs.count + 2 && localProofs.filter { $0.actions.isEmpty }.count == 2 &&
        storage.nodes == pristine && storage.mutationAttempts == 0, "Local-only subtree proof must authorize zero physical mutations")
    let excludedWrapper = try format.getDirectoryRemotePath(name: excludedEntry.name, parentDirId: format.dirIdData(from: root.id)).remotePath
    storage.setDirectory(excludedWrapper)
    var rejectedRemoteCounterpart = false
    do { _ = try await format.prepareSettledDirectoryDeletePhysicalProofs(snapshot: localSnapshot, operationId: operationId,
        allowLocalOnlyAbsenceProof: true) } catch { rejectedRemoteCounterpart = true }
    try check(rejectedRemoteCounterpart && storage.mutationAttempts == 0, "Do not delete a remote object occupying an excluded local slot")
    print("DIRECTORY FORMAT PROOF PASS excluded local-only tree zero actions; remote counterpart refused")
    try await reject("missing dirid.c9r backup") { storage.nodes.removeValue(forKey: rootBackup) }
    try await reject("corrupt encrypted dirid backup") {
        var bytes = pristine[rootBackup]!.data!
        bytes[bytes.count - 1] ^= 1
        storage.setFile(rootBackup, bytes)
    }
    try await reject("weak dirid backup revision") { storage.setFile(rootBackup, pristine[rootBackup]!.data!, tag: "W/\"weak\"") }
    try await reject("wrong shortened directory encrypted name sidecar") { storage.setFile(childName, Data("wrong.c9r".utf8)) }
    try await reject("wrong shortened file encrypted name sidecar") { storage.setFile(nestedName, Data("other.c9r".utf8)) }
    try await reject("directory gained hidden reserved physical member") { storage.setFile(rootContent + "/.clouddrive-nas-lock", Data("retained".utf8)) }
    try await reject("directory gained undeclared physical member") { storage.setFile(childContent + "/foreign.c9r", Data("retained".utf8)) }
    try await reject("shortened wrapper gained extra sidecar") { storage.setFile(nestedWrapper + "/unknown", Data("retained".utf8)) }
    try await reject("duplicate physical metadata") { storage.duplicateListingPath = rootContent }
    try await reject("changed accepted child revision") { storage.setFile(fileEntry.entryPath, Data("new child version".utf8)) }
    try await reject("incorrect delivered pinned ETag") { storage.malformedDeliveryPath = rootPointer }
    try await reject("during-read external member addition") {
        storage.onPinnedRead = { path in
            if path == rootPointer { storage.setFile(rootContent + "/concurrent.c9r", Data("retained".utf8)) }
        }
    }
    try await reject("occupied external stage") {
        storage.externalCleanupStageUnused = false
        storage.setFile(stages[0], Data("retained-stage".utf8))
    }
    let incomplete = AcceptedDirectoryDeleteSnapshot(vaultId: vaultId, root: rootEntry, children: [childEntry, fileEntry], snapshotComplete: true)
    try await reject("snapshot omitted physical nested child", altered: incomplete) {}
    let wrongPath = AcceptedDirectoryDeleteEntry(objectId: fileEntry.objectId, stableId: fileEntry.stableId,
        parentId: fileEntry.parentId, name: fileEntry.name, isDirectory: false,
        entryPath: rootContent + "/not-canonical.c9r", contentDirectoryPath: nil, acceptedETag: fileEntry.acceptedETag)
    let bad = AcceptedDirectoryDeleteSnapshot(vaultId: vaultId, root: rootEntry, children: [childEntry, wrongPath, nestedEntry], snapshotComplete: true)
    try await reject("noncanonical ciphertext path", altered: bad) {}
    let protectedRoot = AcceptedDirectoryDeleteEntry(objectId: "ROOT", stableId: "protected", parentId: "other", name: "root",
        isDirectory: true, entryPath: rootEntry.entryPath, contentDirectoryPath: rootContent, acceptedETag: nil)
    let rootDelete = AcceptedDirectoryDeleteSnapshot(vaultId: vaultId, root: protectedRoot, children: [], snapshotComplete: true)
    try await reject("protected ROOT", altered: rootDelete) {}
    storage.nodes = pristine
    storage.externalCleanupStageUnused = true
    storage.onPinnedRead = nil
    storage.setFile(rootPointer, Data((root.id + "\r\n").utf8))
    _ = try await capture()
    try check(storage.mutationAttempts == 0, "Legacy trailing newline proof must remain read-only")
    print("DIRECTORY FORMAT PROOF PASS exact legacy trailing CR/LF")

    // A post-create receipt is distinct from a deletion plan; it binds the
    // exact original UUID and physical member versions, not its children's
    // content or a wrapper's opaque directory ETag.
    storage.nodes = pristine
    let rootReceipt = try await format.captureDirectoryCreationPhysicalReceipt(name: root.name,
        parentDirectoryId: root.parentId, directoryId: root.id)
    let childReceipt = try await format.captureDirectoryCreationPhysicalReceipt(name: child.name,
        parentDirectoryId: child.parentId, directoryId: child.id)
    let decodedReceipt = try JSONDecoder().decode(DirectoryCreationPhysicalReceipt.self, from: JSONEncoder().encode(childReceipt))
    try check(childReceipt == decodedReceipt && rootReceipt.entryPath == rootEntry.entryPath
              && rootReceipt.contentDirectoryPath == rootContent && rootReceipt.pointerETag == pristine[rootPointer]?.tag
              && rootReceipt.backupETag == pristine[rootBackup]?.tag && rootReceipt.nameETag == nil
              && childReceipt.entryPath == childEntry.entryPath && childReceipt.contentDirectoryPath == childContent
              && childReceipt.nameETag == pristine[childName]?.tag && storage.nodes == pristine,
              "Post-create receipts keep authentic short/long directory sidecars and original identity")
    let receiptProofs = try await format.prepareSettledDirectoryDeletePhysicalProofs(snapshot: snapshot,
        operationId: operationId, directoryCreationReceipts: [root.id: rootReceipt, child.id: childReceipt])
    try check(receiptProofs == proofs, "Exact directory predecessor receipts reproduce original physical proof")
    print("DIRECTORY PENDING PROOF PASS exact authentic directory-creation receipts")

    func rejectCreation(_ label: String, directoryId: String? = nil, mutate: () -> Void) async throws {
        storage.nodes = pristine
        storage.mutationAttempts = 0
        mutate()
        let before = storage.nodes
        var refused = false
        do { _ = try await format.captureDirectoryCreationPhysicalReceipt(name: child.name,
            parentDirectoryId: child.parentId, directoryId: directoryId ?? child.id) } catch { refused = true }
        try check(refused && storage.nodes == before && storage.mutationAttempts == 0,
                  "Invalid directory creation acknowledged: " + label)
        print("DIRECTORY PENDING PROOF PASS rejected creation receipt " + label)
    }
    try await rejectCreation("wrong original UUID", directoryId: unrelated.id) {}
    try await rejectCreation("missing authenticated dirid backup") { storage.nodes.removeValue(forKey: childContent + "/dirid.c9r") }
    try await rejectCreation("other directory authenticated backup") {
        storage.setFile(childContent + "/dirid.c9r", pristine[rootBackup]!.data!)
    }
    try await rejectCreation("weak pointer ETag") {
        let pointer = childEntry.entryPath + "/dir.c9r"
        storage.setFile(pointer, pristine[pointer]!.data!, tag: "W/\"weak\"")
    }
    try await rejectCreation("wrong deterministic name sidecar") { storage.setFile(childName, Data("foreign.c9r".utf8)) }
    try await rejectCreation("unexpected physical wrapper child") {
        storage.setFile(childEntry.entryPath + "/foreign", Data("must remain".utf8))
    }

    func dropTree(_ path: String) {
        for key in storage.nodes.keys.filter({ $0 == path || $0.hasPrefix(path + "/") }) {
            storage.nodes.removeValue(forKey: key)
        }
    }
    // Projected deletion after an already accepted MOVE-out. The auxiliary
    // exact old path may physically exist until its separate MOVE receipt.
    // It is not part of the outgoing directory's deletion proof or actions.
    let onlyInRoot = AcceptedDirectoryDeleteSnapshot(vaultId: vaultId,
        root: rootEntry, children: [fileEntry], snapshotComplete: true)
    let oldDirectoryDelta: [String: Set<String>] = [root.id: [childEntry.entryPath]]
    func deltaCapture(_ known: [String: Set<String>], accepted: AcceptedDirectoryDeleteSnapshot = onlyInRoot) async throws -> [AcceptedDirectoryPhysicalDeleteProof] {
        try await format.prepareSettledDirectoryDeletePhysicalProofs(snapshot: accepted,
            operationId: operationId, additionalKnownEntryPaths: known)
    }
    func deltaReject(_ label: String, _ known: [String: Set<String>], accepted: AcceptedDirectoryDeleteSnapshot = onlyInRoot) async throws {
        var denied = false
        do { _ = try await deltaCapture(known, accepted: accepted) } catch { denied = true }
        try check(denied && storage.mutationAttempts == 0, "Unexpected MOVE delta acceptance: " + label)
        print("DIRECTORY MOVE DELTA PROOF PASS rejected " + label)
    }
    storage.nodes = pristine
    let outgoingProofs = try await deltaCapture(oldDirectoryDelta)
    let retained = proofs.filter { $0.objectId == root.id || $0.objectId == file.id }
    try check(outgoingProofs == retained && storage.nodes == pristine && storage.mutationAttempts == 0,
              "Old directory MOVE-out path granted an action or altered another proof")
    try await deltaReject("final capture with old wrapper still present", [:])
    dropTree(childEntry.entryPath)
    let afterMove = storage.nodes
    let settledAfterMove = try await deltaCapture([:])
    let stillKnown = try await deltaCapture(oldDirectoryDelta)
    try check(settledAfterMove == retained && stillKnown == retained && storage.nodes == afterMove &&
              storage.nodes[childContent + "/dirid.c9r"] == pristine[childContent + "/dirid.c9r"] &&
              storage.nodes[nestedEntry.entryPath] == pristine[nestedEntry.entryPath],
              "Exact final absence changed outgoing directory data")
    print("DIRECTORY MOVE DELTA PROOF PASS optional outgoing shortened directory; no physical actions; final exact absence")

    storage.nodes = pristine
    let noOrdinaryFile = AcceptedDirectoryDeleteSnapshot(vaultId: vaultId, root: rootEntry,
        children: [childEntry, nestedEntry], snapshotComplete: true)
    let fileDelta = try await deltaCapture([root.id: [fileEntry.entryPath]], accepted: noOrdinaryFile)
    try check(fileDelta == proofs.filter { $0.objectId != file.id } && storage.nodes == pristine,
              "Ordinary old MOVE-out path adopted a revision or deletion action")
    print("DIRECTORY MOVE DELTA PROOF PASS ordinary file outgoing path, no action")

    try await deltaReject("unknown parent ID", [unrelated.id: [childEntry.entryPath]])
    try await deltaReject("non-directory parent ID", [file.id: [childEntry.entryPath]])
    try await deltaReject("non-direct old entry path", [root.id: [childEntry.entryPath + "/dir.c9r"]])
    try await deltaReject("reserved backup path", [root.id: [rootBackup]])
    try await deltaReject("additional path overlaps accepted member", [root.id: [fileEntry.entryPath]])
    try await deltaReject("path outside expected parent", [root.id: [unrelatedBackup]])
    try await deltaReject("noncanonical c9s digest", [root.id: [rootContent + "/abcdefghijklmnopqrstuvwxy12.c9s"]])
    let nonURL = Data(repeating: 251, count: 20).base64EncodedString()
    try await deltaReject("non-URL-safe shortened digest", [root.id: [rootContent + "/" + nonURL + ".c9s"]])
    try await deltaReject("ordinary path not authentic to parent", [root.id: [rootContent + "/forged.c9r"]])
    storage.nodes = pristine
    storage.setFile(childEntry.entryPath, Data("foreign noncollection".utf8))
    try await deltaReject("known shortened path is not a collection", oldDirectoryDelta)
    storage.nodes = pristine
    let foreign = try format.getDirectoryRemotePath(name: "foreign sibling", parentDirId: format.dirIdData(from: root.id))
    storage.setDirectory(foreign.remotePath)
    try await deltaReject("unlisted foreign sibling in known-delta scope", oldDirectoryDelta)
    storage.nodes = pristine

    func pendingCapture(_ deferred: Set<String>, accepted: AcceptedDirectoryDeleteSnapshot = snapshot,
                        receipts: [String: DirectoryCreationPhysicalReceipt] = [:]) async throws -> [AcceptedDirectoryPhysicalDeleteProof] {
        try await format.prepareSettledDirectoryDeletePhysicalProofs(snapshot: accepted, operationId: operationId,
            deferredObjectIDs: deferred, directoryCreationReceipts: receipts)
    }
    func pendingReject(_ label: String, _ deferred: Set<String>,
                       receipts: [String: DirectoryCreationPhysicalReceipt] = [:]) async throws {
        var refused = false
        do { _ = try await pendingCapture(deferred, receipts: receipts) } catch { refused = true }
        try check(refused && storage.mutationAttempts == 0, "Unproven pending mutation accepted: " + label)
        print("DIRECTORY PENDING PROOF PASS rejected " + label)
    }

    // A future file may not exist yet and lacks an accepted remote tag. Only
    // the exact queued owner can be deferred, never another object's revision.
    storage.nodes = pristine
    dropTree(fileEntry.entryPath)
    let futureFile = AcceptedDirectoryDeleteEntry(objectId: fileEntry.objectId, stableId: fileEntry.stableId,
        parentId: fileEntry.parentId, name: fileEntry.name, isDirectory: false,
        entryPath: fileEntry.entryPath, contentDirectoryPath: nil, acceptedETag: nil, predecessorOperationId: "pending-file")
    let pendingFileSnapshot = AcceptedDirectoryDeleteSnapshot(vaultId: vaultId, root: rootEntry,
        children: [childEntry, futureFile, nestedEntry], snapshotComplete: true)
    let others = try await pendingCapture([file.id], accepted: pendingFileSnapshot)
    try check(others == proofs.filter { $0.objectId != file.id }, "Absent pending file grants no proof and freezes settled siblings")
    print("DIRECTORY PENDING PROOF PASS absent pending ordinary child does not invent revision")

    // Pending shortened directory and its pending nested file may have no
    // physical wrapper or content tree at all at acceptance.
    let deferredTree: Set<String> = [child.id, nested.id]
    storage.nodes = pristine
    dropTree(childEntry.entryPath)
    dropTree(childContent)
    let known = try await pendingCapture(deferredTree)
    try check(known == proofs.filter { !deferredTree.contains($0.objectId) }, "Absent pending nested tree grants no proof")
    storage.setDirectory(childEntry.entryPath)
    storage.setFile(childName, Data("unknown partial sidecar, NOT accepted".utf8))
    storage.setDirectory(childContent)
    // The partial create may publish only its canonical expected names. They
    // are not adopted as authoritative sidecar bytes or validators.
    let partial = try await pendingCapture(deferredTree)
    try check(partial == known, "Partial pending tree substituted unconfirmed name revision")
    print("DIRECTORY PENDING PROOF PASS absent/partial pending nested tree preserves settled proof")

    storage.setFile(childContent + "/foreign", Data("late external member".utf8))
    try await pendingReject("foreign member in pending physical content directory", deferredTree)
    storage.nodes = pristine
    dropTree(childContent)
    try await pendingReject("settled child missing beneath deferred parent", [child.id])
    storage.nodes = pristine
    let deferredDirectoryOnly = try await pendingCapture([child.id])
    try check(deferredDirectoryOnly == proofs.filter { $0.objectId != child.id },
              "Settled nested child keeps its own proof under a deferred directory receipt")
    print("DIRECTORY PENDING PROOF PASS mixed deferred directory and separately settled child")

    // Even a wholly absent tree is not a successful deletion; returning zero
    // actions communicates only that all accepted predecessors are unresolved.
    let everyOwner = Set(snapshot.entries.map(\.objectId))
    dropTree(rootEntry.entryPath)
    dropTree(rootContent)
    dropTree(childContent)
    let allDeferred = try await pendingCapture(everyOwner)
    try check(allDeferred.isEmpty, "Wholly pending tree fabricated remote proof")
    print("DIRECTORY PENDING PROOF PASS wholly pending tree grants zero physical actions")

    storage.nodes = pristine
    try await pendingReject("deferred owner not present in exact snapshot", ["foreign-owner"])
    try await pendingReject("creation receipt and pending identity overlap", [child.id], receipts: [child.id: childReceipt])
    // Once predecessor receipt exists, even equal cleartext identity with a
    // newer strong pointer or sidecar tag must not become the accepted version.
    storage.setFile(rootPointer, pristine[rootPointer]!.data!, tag: "\"pointer-new-revision\"")
    try await pendingReject("newer same-byte pointer revision after creation receipt", [], receipts: [root.id: rootReceipt])
    storage.nodes = pristine
    storage.setFile(childName, pristine[childName]!.data!, tag: "\"sidecar-new-revision\"")
    try await pendingReject("newer same-byte name revision after creation receipt", [], receipts: [child.id: childReceipt])
    storage.nodes = pristine
    let finalProof = try await pendingCapture([], receipts: [child.id: childReceipt])
    try check(finalProof.filter { !deferredTree.contains($0.objectId) } == known && finalProof == proofs,
              "Confirmed predecessor cannot alter already frozen proofs or stages")
    try check(storage.mutationAttempts == 0 && storage.nodes == pristine, "All pending proof/receipt operations must remain read-only")
    print("DIRECTORY PENDING PROOF PASS exact predecessor proof extends frozen settled actions")

    // Recovery is explicit, not part of the strictly read-only creation
    // receipt or deletion capture. Only the exact backup path may be written.
    let repairPath = childContent + "/dirid.c9r"
    let repairPointer = childEntry.entryPath + "/dir.c9r"
    func resetRepair() {
        storage.nodes = pristine
        storage.mutationAttempts = 0
        storage.repairDestination = repairPath
        storage.dropRepairResponse = false
        storage.onRepairAttempt = nil
        storage.onPinnedRead = nil
        storage.inaccessibleResource = nil
    }
    func completeRepair() async throws -> DirectoryCreationPhysicalReceipt {
        try await format.completeDirectoryCreationPhysicalReceipt(name: child.name,
            parentDirectoryId: child.parentId, directoryId: child.id)
    }
    func checkOwnedRepair(_ receipt: DirectoryCreationPhysicalReceipt) throws {
        try check(receipt.directoryId == child.id && receipt.entryPath == childEntry.entryPath
            && receipt.contentDirectoryPath == childContent && receipt.pointerETag == pristine[repairPointer]?.tag
            && receipt.nameETag == pristine[childName]?.tag && receipt.backupETag == storage.nodes[repairPath]?.tag,
            "Repaired receipt changed accepted original owner")
        let baseline = pristine.filter { $0.key != repairPath }
        try check(storage.nodes.filter { $0.key != repairPath } == baseline, "Repair modified another physical object")
    }
    resetRepair()
    storage.nodes.removeValue(forKey: repairPath)
    let repaired = try await completeRepair()
    try checkOwnedRepair(repaired)
    try check(storage.mutationAttempts == 1, "Missing backup must use exactly one conditional create")
    let same = try await completeRepair()
    try check(same == repaired && storage.mutationAttempts == 1, "Existing correct backup was overwritten on repeat")
    print("DIRECTORY BACKUP REPAIR PASS authentic missing backup repaired once, repeated receipt read-only")

    resetRepair()
    storage.nodes.removeValue(forKey: repairPath)
    storage.dropRepairResponse = true
    let recoveredLostResponse = try await completeRepair()
    try checkOwnedRepair(recoveredLostResponse)
    try check(storage.mutationAttempts == 1, "Lost response caused duplicate backup publication")
    print("DIRECTORY BACKUP REPAIR PASS committed response loss resolved by read-only proof")

    resetRepair()
    storage.nodes.removeValue(forKey: repairPath)
    storage.onRepairAttempt = { storage.nodes[repairPath] = pristine[repairPath] }
    let winner = try await completeRepair()
    try checkOwnedRepair(winner)
    try check(winner == childReceipt && storage.mutationAttempts == 1 && storage.nodes[repairPath] == pristine[repairPath],
              "Conditional create overwrote concurrent valid encrypted backup")
    print("DIRECTORY BACKUP REPAIR PASS concurrent valid publication preserved and proved")

    resetRepair()
    storage.nodes.removeValue(forKey: repairPath)
    let wrongWinner = pristine[rootBackup]!
    storage.onRepairAttempt = { storage.nodes[repairPath] = wrongWinner }
    var rejectedWrongWinner = false
    do { _ = try await completeRepair() } catch { rejectedWrongWinner = true }
    try check(rejectedWrongWinner && storage.mutationAttempts == 1 && storage.nodes[repairPath] == wrongWinner,
              "Concurrent unrelated backup was overwritten or incorrectly acknowledged")
    print("DIRECTORY BACKUP REPAIR PASS concurrent wrong backup preserved, acknowledgement rejected")

    func denyRepair(_ label: String, mutate: () -> Void) async throws {
        resetRepair()
        mutate()
        var refused = false
        do { _ = try await completeRepair() } catch { refused = true }
        try check(refused && storage.mutationAttempts == 0, "Unproven repair attempted a write: " + label)
        print("DIRECTORY BACKUP REPAIR PASS rejected " + label)
    }
    try await denyRepair("existing wrong authenticated backup") { storage.nodes[repairPath] = pristine[rootBackup] }
    try await denyRepair("existing corrupt backup") { storage.setFile(repairPath, Data("corrupt".utf8)) }
    try await denyRepair("missing backup but another directory UUID in pointer") {
        storage.nodes.removeValue(forKey: repairPath)
        storage.setFile(repairPointer, Data(unrelated.id.utf8))
    }
    try await denyRepair("missing backup with weak pointer revision") {
        storage.nodes.removeValue(forKey: repairPath)
        storage.setFile(repairPointer, pristine[repairPointer]!.data!, tag: "W/\"weak\"")
    }
    try await denyRepair("missing backup with unknown wrapper occupant") {
        storage.nodes.removeValue(forKey: repairPath)
        storage.setFile(childEntry.entryPath + "/foreign", Data("retained".utf8))
    }
    try await denyRepair("missing backup with unavailable exact resource") {
        storage.nodes.removeValue(forKey: repairPath)
        storage.inaccessibleResource = repairPath
    }
    try await denyRepair("missing content directory") { dropTree(childContent) }
    try await denyRepair("accepted pointer revision changes during repeated proof") {
        storage.nodes.removeValue(forKey: repairPath)
        var reads = 0
        storage.onPinnedRead = { path in
            if path == repairPointer {
                reads += 1
                if reads == 2 { storage.setFile(repairPointer, pristine[repairPointer]!.data!, tag: "\"new-pointer\"") }
            }
        }
    }
    resetRepair()
    storage.repairDestination = nil
}


/// Every native selection shape has a corresponding encrypted format/CRUD
/// regression. The queue and native Finder callbacks are covered independently
/// by the durable queue suites and test-finder-delete-matrix.py. This test uses
/// real Cryptomator encryption and no provider-specific collection deletion.
func runSingleWriterDeleteSelectionFormatRegression() async throws {
    func check(_ condition: Bool, _ message: String) throws {
        guard condition else { throw DirectoryFormatProofFailure(description: message) }
    }
    let longName = String(repeating: "树", count: 80)
    let cases: [(String, [String], [String], [String])] = [
        ("single-file", ["a.txt"], [], ["a.txt"]),
        ("single-folder", ["a/leaf.txt"], [], ["a"]),
        ("multiple-files", ["a.txt", longName+".txt"], [], ["a.txt",longName+".txt"]),
        ("multiple-folders", ["b/leaf.txt"], ["a"], ["a","b"]),
        ("mixed", ["a.txt"], ["b"], ["a.txt","b"]),
        ("mixed-deep", ["a.txt","b/leaf.txt","b/inner/leaf.txt","b/inner/deep/"+longName+".bin"], ["b/inner/empty"], ["a.txt","b"]),
    ]
    let payload = FileManager.default.temporaryDirectory.appendingPathComponent("delete-selection-"+UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: payload) }
    try Data("tiny independent selection payload".utf8).write(to: payload)
    for (label, files, empties, selectedRoots) in cases {
        let storage = DirectoryFormatProofStorage()
        let key = try VFSEncryption().generateMasterKey().0
        let format = CryptomatorFormat(masterkey: key, storageClient: storage, basePath: "/selection/vault")
        let group = try await format.createDirectory(name: label, parentDirId: Data())
        var directories: [String: VirtualFileItem] = ["":group]
        var entries: [String: VirtualFileItem] = [:]
        func directory(_ path: String) async throws -> VirtualFileItem {
            if let known = directories[path] { return known }
            let ns = path as NSString
            let parent = try await directory(ns.deletingLastPathComponent)
            let item = try await format.createDirectory(name: ns.lastPathComponent, parentDirId: format.dirIdData(from: parent.id))
            directories[path] = item; entries[path] = item
            return item
        }
        for path in empties { _ = try await directory(path) }
        for path in files + ["keep.txt"] {
            let ns = path as NSString
            let parent = try await directory(ns.deletingLastPathComponent)
            entries[path] = try await format.uploadFile(localURL: payload, name: ns.lastPathComponent,
                parentDirId: format.dirIdData(from: parent.id), mode: .createIfAbsent)
        }
        let baseline = storage.nodes
        var expectedPaths = Set<String>()
        func isSelected(_ path: String) -> Bool { selectedRoots.contains { path == $0 || path.hasPrefix($0+"/") } }
        for (path, item) in entries where isSelected(path) {
            guard let remote = item.remotePath else { throw DirectoryFormatProofFailure(description: "No selected physical address") }
            if item.isDirectory {
                let content = try format.getDirPath(dirId: format.dirIdData(from: item.id))
                expectedPaths.formUnion([remote, remote+"/dir.c9r", content, content+"/dirid.c9r"])
                if remote.hasSuffix(".c9s") { expectedPaths.insert(remote+"/name.c9s") }
            } else {
                expectedPaths.insert(remote)
                if remote.hasSuffix(".c9s/contents.c9r") {
                    let wrapper = (remote as NSString).deletingLastPathComponent
                    expectedPaths.formUnion([wrapper,wrapper+"/name.c9s"])
                }
            }
        }
        try check(expectedPaths.allSatisfy { baseline[$0] != nil }, "\(label): expected physical layout absent")
        let selectedFilePayloads = Set(entries.filter { isSelected($0.key) && !$0.value.isDirectory }.compactMap { $0.value.remotePath })
        var fetched: [String] = []
        storage.onPinnedRead = { fetched.append($0) }
        storage.settingUp = false; storage.permitsSelectionDeletion = true
        storage.mutationAttempts = 0
        func drain(_ node: SingleWriterDeleteNode) async throws {
            let frame = try await format.prepareSingleWriterDeleteFrame(node: node, requireBackup: node.directoryId != nil)
            for child in frame.children { try await drain(child) }
            for action in frame.actions {
                try await StorageContentVerification.deleteSingleWriterResource(storage: storage, path: action.path,
                    expectedETag: nil, isDirectory: action.isDirectory)
            }
        }
        for path in selectedRoots {
            guard let selected = entries[path], let remote = selected.remotePath else { throw DirectoryFormatProofFailure(description: "Missing selection \(path)") }
            try await drain(.init(name: selected.name, parentId: selected.parentId, entryPath: remote, directoryId: selected.isDirectory ? selected.id : nil))
        }
        try check(Set(storage.deletionPaths) == expectedPaths && storage.deletionPaths.count == expectedPaths.count,
                  "\(label): expected exactly one DELETE for each selected physical member")
        try check(storage.nodes == baseline.filter { !expectedPaths.contains($0.key) }, "\(label): selected objects remain or unselected bytes changed")
        try check(selectedFilePayloads.isDisjoint(with: fetched), "\(label): directory deletion downloaded ordinary content")
        print("DELETE SELECTION PASS \(label): \(expectedPaths.count) exact physical members; unselected state intact")
    }
}
