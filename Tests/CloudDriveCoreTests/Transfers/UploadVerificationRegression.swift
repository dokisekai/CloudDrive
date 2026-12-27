import Foundation
import CloudDriveContracts
import CloudDriveStorage
@testable import CloudDriveCore

private enum UploadVerificationFailure: Error { case assertion(String) }
private final class UploadVerificationStorage: StorageClient {
    var requiresETagForUpdate: Bool { true }
    var files: [String: Data] = [:]
    var tags: [String: String] = [:]
    var loseNextReply = false
    var replaceBeforeVerification = false
    var verificationDownloads = 0
    var downloadedPaths: [String] = []
    var rejectedUploads: [Data] = []
    /// Behaves like Apache mod_dav while set: PUT omits its ETag and this many
    /// following reads report a weak one.
    var weakReadsAfterPut: Int?
    var weakReadsLeft = 0
    var onPut: ((String) -> Void)?
    var rangeReads: [ClosedRange<Int64>] = []
    let capabilities = StorageCapabilities(supportsResumableDownload: true)
    private func observedTag(_ path: String) -> String? {
        guard weakReadsLeft > 0, let tag = tags[path] else { return tags[path] }
        weakReadsLeft -= 1
        return "W/" + tag
    }
    func downloadRange(path: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        guard let bytes = files[path] else { throw StorageError.notFound }
        guard expectedETag != nil, tags[path] == expectedETag else { throw StorageError.serverError(statusCode: 412, message: "Revision changed") }
        rangeReads.append(range)
        return bytes.subdata(in: Int(range.lowerBound)..<min(bytes.count, Int(range.upperBound) + 1))
    }
    func listDirectory(path: String) async throws -> [StorageResource] {
        let prefix = path.hasSuffix("/") ? path : path + "/"
        return files.compactMap { key, bytes in
            guard key.hasPrefix(prefix), !key.dropFirst(prefix.count).contains("/") else { return nil }
            return StorageResource(path: key, displayName: (key as NSString).lastPathComponent, isDirectory: false, contentLength: Int64(bytes.count), etag: observedTag(key))
        }
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        _ = try await downloadFile(path: path, to: destinationURL, expectedETag: nil, progress: progress)
    }
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        verificationDownloads += 1
        downloadedPaths.append(path)
        if replaceBeforeVerification {
            replaceBeforeVerification = false
            tags[path] = "\"other-device\""
        }
        if let expectedETag, tags[path] != expectedETag { throw StorageError.serverError(statusCode: 412, message: "Revision changed") }
        guard let bytes = files[path] else { throw StorageError.notFound }
        try bytes.write(to: destinationURL)
        return tags[path]
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        _ = try await uploadFile(localURL: localURL, to: remotePath, mode: .createIfAbsent, progress: progress)
    }
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        switch mode {
        case .createIfAbsent:
            if files[remotePath] != nil {
                rejectedUploads.append(try Data(contentsOf: localURL))
                throw StorageError.serverError(statusCode: 412, message: "Exists")
            }
        case .replace(let expected): if tags[remotePath] != expected { throw StorageError.serverError(statusCode: 412, message: "Changed") }
        case .forceOverwrite: throw UploadVerificationFailure.assertion("Unexpected unconditional overwrite")
        }
        files[remotePath] = try Data(contentsOf: localURL)
        tags[remotePath] = "\"committed\""
        if loseNextReply { loseNextReply = false; throw URLError(.networkConnectionLost) }
        onPut?(remotePath)
        if let weakReadsAfterPut { weakReadsLeft = weakReadsAfterPut; return nil }
        return tags[remotePath]
    }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func exists(path: String) async throws -> Bool { files[path] != nil }
}

func runUploadVerificationRegressionTests() async throws {
    func require(_ value: Bool, _ message: String) throws { if !value { throw UploadVerificationFailure.assertion(message) } }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("upload-proof-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let local = root.appendingPathComponent("source")
    try Data(repeating: 42, count: 100000).write(to: local)
    let storage = UploadVerificationStorage()
    let unsupportedProof = try await storage.verifyUploadedContent(localURL: local, remotePath: "/unsupported")
    try require(unsupportedProof == nil, "StorageClient's no-capability default must return nil, never synthesized proof")
    let key = try VFSEncryption().generateMasterKey().0
    let format = CryptomatorFormat(masterkey: key, storageClient: storage, basePath: "/vault")
    let database = VFSDatabase(vaultId: "upload-proof", directory: root.appendingPathComponent("vfs"))
    let provider = EncryptedVFSProvider(vaultId: "upload-proof", cryptomatorFormat: format, storageClient: storage, database: database)
    let vfs = VirtualFileSystem(vaultId: "upload-proof")
    vfs.activeProvider = provider
    let acceptedModifiedAt = Date(timeIntervalSince1970: 1_700_000_000)
    storage.loseNextReply = true
    let committed = try await format.uploadFile(localURL: local, name: "a.txt", parentDirId: Data(), mode: .createIfAbsent)
    try require(committed.etag == "\"committed\"" && storage.verificationDownloads == 1, "Lost encrypted PUT reply must recover only through decrypted content proof")
    let remotePath = committed.remotePath!
    let initialCiphertext = storage.files[remotePath]!
    // A definitive 412 is a precondition failure and is never re-proved into
    // success, even when another writer stored identical plaintext (spec §4.1).
    // Crash recovery happens above this layer through an exact receipt or strict
    // content proof, not by another conditional create.
    var replayConflict = false
    do { _ = try await format.uploadFile(localURL: local, name: "a.txt", parentDirId: Data(), mode: .createIfAbsent) }
    catch let error as StorageError { replayConflict = error.isPreconditionFailure }
    catch let attempt as StorageUploadAttemptError {
        replayConflict = (attempt.underlying as? StorageError)?.isPreconditionFailure == true
    }
    try require(replayConflict && storage.files[remotePath] == initialCiphertext,
                "A replayed create must retain the definitive 412 and never overwrite the confirmed ciphertext")
    try require(storage.rejectedUploads.last != initialCiphertext, "Replay fixture must generate different ciphertext for the same plaintext")
    let replacement = try await vfs.verifyUploadForSync(localURL: local, name: "a.txt", parentId: "ROOT", acceptedSize: 100000, acceptedModifiedAt: acceptedModifiedAt)
    let expectedLayout = try format.getFileRemotePath(name: "a.txt", parentDirId: Data())
    try require(replacement?.id == "file_\(expectedLayout.encName)"
                && replacement?.name == "a.txt"
                && replacement?.isDirectory == false
                && replacement?.size == 100000
                && replacement?.modifiedAt == acceptedModifiedAt
                && replacement?.parentId == "ROOT"
                && replacement?.syncStatus == .synced
                && replacement?.localPath == nil
                && replacement?.remotePath == expectedLayout.remotePath
                && replacement?.etag == committed.etag,
                "Encrypted proof must return the complete accepted-time replacement only after decrypted byte equality")
    storage.tags[remotePath] = "W/\"committed\""
    let weakReplacement = try await vfs.verifyUploadForSync(localURL: local, name: "a.txt", parentId: "ROOT", acceptedSize: 100000, acceptedModifiedAt: acceptedModifiedAt)
    try require(weakReplacement == nil, "Encrypted proof must reject weak ETags")
    storage.tags[remotePath] = nil
    let untaggedReplacement = try await vfs.verifyUploadForSync(localURL: local, name: "a.txt", parentId: "ROOT", acceptedSize: 100000, acceptedModifiedAt: acceptedModifiedAt)
    try require(untaggedReplacement == nil, "Encrypted proof must reject missing ETags")
    storage.tags[remotePath] = committed.etag
    let wrongAcceptedSize = try await vfs.verifyUploadForSync(localURL: local, name: "a.txt", parentId: "ROOT", acceptedSize: 99999, acceptedModifiedAt: acceptedModifiedAt)
    try require(wrongAcceptedSize == nil, "Accepted-size drift must not create a replacement")
    try Data(repeating: 43, count: 100000).write(to: local)
    let differentReplacement = try await vfs.verifyUploadForSync(localURL: local, name: "a.txt", parentId: "ROOT", acceptedSize: 100000, acceptedModifiedAt: acceptedModifiedAt)
    try require(differentReplacement == nil, "Equal-size different plaintext must not produce an encrypted replacement")
    var conflict = false
    do { _ = try await format.uploadFile(localURL: local, name: "a.txt", parentDirId: Data(), mode: .createIfAbsent) }
    catch let error as StorageError { conflict = error.isPreconditionFailure }
    catch let attempt as StorageUploadAttemptError {
        conflict = (attempt.underlying as? StorageError)?.isPreconditionFailure == true
    }
    try require(conflict && storage.files[remotePath] == initialCiphertext, "Equal-size different bytes must remain a conflict")
    try Data(repeating: 42, count: 100000).write(to: local)
    storage.replaceBeforeVerification = true
    conflict = false
    do { _ = try await format.uploadFile(localURL: local, name: "a.txt", parentDirId: Data(), mode: .createIfAbsent) }
    catch let error as StorageError { conflict = error.isPreconditionFailure }
    catch let attempt as StorageUploadAttemptError {
        conflict = (attempt.underlying as? StorageError)?.isPreconditionFailure == true
    }
    try require(conflict, "A verification GET must reject an intervening remote revision")
    // The definitive 412 path performs no verification GET, so the one-shot race
    // flag must be cleared explicitly before the next fixture.
    storage.replaceBeforeVerification = false
    let longName = String(repeating: "long-name-", count: 30)
    let longCommitted = try await format.uploadFile(localURL: local, name: longName, parentDirId: Data(), mode: .createIfAbsent)
    let longLayout = try format.getFileRemotePath(name: longName, parentDirId: Data())
    let longReplacement = try await vfs.verifyUploadForSync(localURL: local, name: longName, parentId: "ROOT", acceptedSize: 100000, acceptedModifiedAt: acceptedModifiedAt)
    try require(longLayout.isShortened
                && longCommitted.remotePath == longLayout.remotePath
                && longReplacement?.id == "file_\(longLayout.encName)"
                && longReplacement?.name == longName
                && longReplacement?.remotePath == longLayout.remotePath
                && longReplacement?.remotePath?.hasSuffix("/contents.c9r") == true
                && longReplacement?.etag == longCommitted.etag
                && longReplacement?.size == 100000
                && longReplacement?.modifiedAt == acceptedModifiedAt
                && longReplacement?.parentId == "ROOT"
                && longReplacement?.localPath == nil
                && longReplacement?.syncStatus == .synced,
                "Long-name proof must resolve the real .c9s contents.c9r path and original encrypted identity")

    // A server that omits the PUT revision: settle the strong one, prove it by the
    // unique ciphertext header, and never download the whole object again.
    storage.downloadedPaths = []
    storage.rangeReads = []
    storage.weakReadsAfterPut = 2
    for name in ["delayed.txt", longName + "delayed"] {
        let delayed = try await format.uploadFile(localURL: local, name: name, parentDirId: Data(), mode: .createIfAbsent)
        try require(delayed.etag == "\"committed\"", "A delayed strong revision must be recorded for the exact upload")
        storage.tags[delayed.remotePath!] = "\"baseline\""
        storage.weakReadsLeft = 0
        let edited = try await format.uploadFile(localURL: local, name: name, parentDirId: Data(), mode: .replace(expectedETag: "\"baseline\""))
        try require(edited.etag == "\"committed\"", "A replaced file must record its own new revision")
    }
    // Re-uploading a long name compares its small name.c9s sidecar, never the content.
    try require(storage.downloadedPaths.allSatisfy { $0.hasSuffix("/name.c9s") } && storage.rangeReads.count == 4
                && storage.rangeReads.allSatisfy { $0.lowerBound == 0 && $0.count < 128 },
                "Settling a revision must read only the ciphertext header; downloads=\(storage.downloadedPaths)")
    // Another writer with identical plaintext and size owns different ciphertext.
    storage.onPut = { path in
        guard var bytes = storage.files[path] else { return }
        bytes[0] ^= 0xff
        storage.files[path] = bytes
        storage.tags[path] = "\"other-writer\""
    }
    let overtaken = try await format.uploadFile(localURL: local, name: "overtaken.txt", parentDirId: Data(), mode: .createIfAbsent)
    try require(overtaken.etag == nil, "Another writer's revision must never be adopted")
    storage.onPut = nil
    storage.weakReadsAfterPut = .max
    let started = ContinuousClock.now
    let alwaysWeak = try await format.uploadFile(localURL: local, name: "weak.txt", parentDirId: Data(), mode: .createIfAbsent)
    try require(alwaysWeak.etag == nil && ContinuousClock.now - started < .seconds(15),
                "A permanently weak server keeps the unversioned receipt after a bounded wait")
    storage.weakReadsAfterPut = nil
    storage.weakReadsLeft = 0
    print("✅ Encrypted upload proof: direct API, randomized replay, all replacement fields, long names and fail-closed races passed")
}
