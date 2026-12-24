import Foundation
import CryptoKit
import Darwin
@testable import CloudDriveCore
@testable import CloudDriveSync
@testable import CloudDriveFileProvider
import CloudDriveStorage
@testable import CloudDriveVFS
import CloudDriveCache
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

private enum VFSMutationFailure: Error { case assertion(String) }
private final class MutationRevisionNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}
private final class MutationRevisionStorage: StorageClient {
    let requiresETagForUpdate = true
    var deleteTags: [String?] = []
    var moveTags: [String?] = []
    var listing: [StorageResource] = []
    var listFails = false
    var onList: (() throws -> Void)?
    func listDirectory(path: String) async throws -> [StorageResource] {
        if listFails { throw StorageError.networkError("Fixture offline") }
        let snapshot = listing
        let callback = onList; onList = nil
        try callback?()
        return snapshot
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {}
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws { throw VFSMutationFailure.assertion("Blind PUT") }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws { throw VFSMutationFailure.assertion("Blind DELETE") }
    func delete(path: String, expectedETag: String?) async throws {
        deleteTags.append(expectedETag)
        throw StorageError.serverError(statusCode: 412, message: "Newer revision")
    }
    func move(from sourcePath: String, to destinationPath: String) async throws { throw VFSMutationFailure.assertion("Blind MOVE") }
    func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {
        moveTags.append(expectedETag)
        throw StorageError.serverError(statusCode: 412, message: "Newer revision")
    }
    func exists(path: String) async throws -> Bool { true }
}
/// Local-only fault server: a selected conditional PUT really writes the
/// encrypted bytes, then drops the response. Probe is withheld until reopen.
private final class LostUploadResponseStorage: StorageClient {
    let backend = LocalStorageClient()
    let requiresETagForUpdate = true
    var capabilities: StorageCapabilities { backend.capabilities }
    var faultPath: String?
    var faultDeletePath: String?
    var dispatchHookPath: String?
    var withheldPath: String?
    var notFoundLookupPath: String?
    var omitDeliveredRevisionForPath: String?
    var omitMoveRevisionForSource: String?
    var mismatchedDeliveredRevisionForPath: String?
    var omitUploadVerificationForPath: String?
    var atDispatchedUpload: (() async throws -> Void)?
    var afterCommittedUpload: ((String) async throws -> Void)?
    var uploadReceipts: [String] = []
    func listDirectory(path: String) async throws -> [StorageResource] { try await backend.listDirectory(path: path) }
    func currentResource(path: String) async throws -> StorageResource? {
        if path == withheldPath { throw StorageError.networkError("Fixture verification temporarily unavailable") }
        if path == notFoundLookupPath { throw StorageError.notFound }
        return try await backend.currentResource(path: path)
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        try await backend.downloadFile(path: path, to: destinationURL, progress: progress)
    }
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        guard let before = try await currentResource(path: path) else { throw StorageError.notFound }
        guard expectedETag == nil || before.etag == expectedETag
                || ContentRevision.sameStrongETag(before.etag, expectedETag) else {
            throw StorageError.serverError(statusCode: 412, message: "Fixture read revision changed")
        }
        try await backend.downloadFile(path: path, to: destinationURL, progress: progress)
        let after = try await currentResource(path: path)
        guard before.etag == after?.etag else {
            throw StorageError.serverError(statusCode: 412, message: "Fixture read revision changed during delivery")
        }
        if path == omitDeliveredRevisionForPath { return nil }
        if path == mismatchedDeliveredRevisionForPath { return "\"fixture-mismatched-revision\"" }
        return before.etag
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        _ = try await uploadFile(localURL: localURL, to: remotePath, mode: .forceOverwrite, progress: progress)
    }
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        let dropsResponse = remotePath == faultPath
        if dropsResponse || remotePath == dispatchHookPath {
            if dropsResponse { faultPath = nil }
            dispatchHookPath = nil
            let hook = atDispatchedUpload
            atDispatchedUpload = nil
            try await hook?()
        }
        let tag = try await backend.uploadFile(localURL: localURL, to: remotePath, mode: mode, progress: progress)
        uploadReceipts.append(remotePath)
        try await afterCommittedUpload?(remotePath)
        if dropsResponse {
            withheldPath = remotePath
            throw StorageError.indeterminateMutation("Fixture PUT committed, response lost")
        }
        return tag
    }
    func remoteFileProbe(path: String) async throws -> (size: Int64, etag: String?)? {
        if path == withheldPath { throw StorageError.networkError("Fixture verification temporarily unavailable") }
        return try await backend.remoteFileProbe(path: path)
    }
    // The fault fixture advertises phased MOVE. Its write witness must be an
    // actual conditional full read, not a fabricated tag or size-only stat.
    // Existing omitted/mismatched delivery and response loss switches apply.
    func verifyUploadedContent(localURL:URL,remotePath:String) async throws -> String? {
        // Explicitly emulate the default unsupported verification path.
        if remotePath==omitUploadVerificationForPath {return nil}
        let expected=try Data(contentsOf:localURL)
        guard let before=try await currentResource(path:remotePath),!before.isDirectory,
              before.contentLength==Int64(expected.count),let tag=ContentRevision.canonicalStrongETag(before.etag) else{return nil}
        let tmp=FileManager.default.temporaryDirectory.appendingPathComponent("fixture-upload-proof-"+UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:tmp)}
        let received=try await downloadFile(path:remotePath,to:tmp,expectedETag:tag,maximumBytes:Int64(expected.count)){_ in}
        let actual=try Data(contentsOf:tmp)
        guard ContentRevision.sameStrongETag(received,tag),actual==expected,
              SHA256.hash(data:actual)==SHA256.hash(data:expected),
              let after=try await currentResource(path:remotePath),!after.isDirectory,
              after.contentLength==before.contentLength,ContentRevision.sameStrongETag(after.etag,tag) else{return nil}
        return tag
    }
    func createDirectory(path: String) async throws { try await backend.createDirectory(path: path) }
    private func injectCommittedDeleteFault(_ path:String) throws {
        if path==faultDeletePath {
            faultDeletePath=nil;withheldPath=path
            throw StorageError.indeterminateMutation("Fixture DELETE committed but reply lost; exact absence temporarily withheld")
        }
    }
    func delete(path:String) async throws {
        try await backend.delete(path:path)
        // The current single-writer contract checks the exact revision before
        // using basic DELETE; fault injection must cover this transport too.
        try injectCommittedDeleteFault(path)
    }
    func delete(path:String,expectedETag:String?) async throws {
        try await backend.delete(path:path,expectedETag:expectedETag)
        try injectCommittedDeleteFault(path)
    }
    func move(from sourcePath: String, to destinationPath: String) async throws { try await backend.move(from: sourcePath, to: destinationPath) }
    func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {
        try await backend.move(from: sourcePath, to: destinationPath, expectedETag: expectedETag)
    }
    func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        try await backend.move(from: sourcePath, to: destinationPath, expectedETag: expectedETag)
        if sourcePath==omitMoveRevisionForSource {omitMoveRevisionForSource=nil;return nil}
        return try await currentResource(path: destinationPath)?.etag
    }
    var supportsManagedFileMovePhases: Bool { true }
    func createManagedMoveWrapperIfAbsent(path: String) async throws {
        let parent = (path as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath:parent,withIntermediateDirectories:true)
        if mkdir(path,0o700) == 0 { return }
        let failure = errno
        if failure == EEXIST { throw StorageError.serverError(statusCode:412,message:"Fixture collection already exists") }
        throw POSIXError(POSIXErrorCode(rawValue:failure) ?? .EIO)
    }

    // The local fixture has a real nonrecursive unlink primitive: never
    // fake safe collection cleanup with recursive FileManager.removeItem.
    var externalCleanupStageUnused: Bool { true }
    func removeEmptyDirectory(path: String, stagingPath: String) async throws {
        guard !FileManager.default.fileExists(atPath: stagingPath) else {
            throw StorageError.serverError(statusCode: 423, message: "Fixture cleanup stage occupied")
        }
        guard rmdir(path) == 0 || errno == ENOENT else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
    func exists(path: String) async throws -> Bool { try await backend.exists(path: path) }
}
private func fixturePOSIXCanonicalURL(_ url: URL) throws -> URL {
    guard let physical = realpath(url.path, nil) else {
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }
    defer { free(physical) }
    return URL(fileURLWithPath: String(cString: physical), isDirectory: true)
}

func runVFSMutationRevisionRegressionTests() async throws {
    func require(_ value: Bool, _ message: String) throws { if !value { throw VFSMutationFailure.assertion(message) } }
    // Pure local lock regression: an exclusive subtree conflicts with a
    // descendant's shared ancestor and opposing move, but sibling name slots
    // and independent branches remain admissible. Locks never wait.
    let lockRoot = FileManager.default.temporaryDirectory.appendingPathComponent("namespace-leases-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: lockRoot) }
    func rejectBusy(_ operation: () throws -> DirectoryNamespaceMutationLease) throws {
        var busy = false
        do { let unexpected = try operation(); unexpected.release() }
        catch let error as StorageError { busy = error.statusCode == 423 }
        try require(busy, "Intersecting namespace mutation must return 423 without waiting")
    }
    let moving = try DirectoryNamespaceMutationLease.acquire(directory: lockRoot, sharedDirectories: ["ROOT", "B"], exclusiveDirectories: ["A"], slots: [.init(parentId: "B", name: "moved")])
    defer { moving.release() }
    try rejectBusy { try DirectoryNamespaceMutationLease.acquire(directory: lockRoot, sharedDirectories: ["ROOT", "A", "child"], slots: [.init(parentId: "child", name: "new")]) }
    try rejectBusy { try DirectoryNamespaceMutationLease.acquire(directory: lockRoot, sharedDirectories: ["ROOT", "A"], exclusiveDirectories: ["B"]) }
    try rejectBusy { try DirectoryNamespaceMutationLease.acquire(directory: lockRoot, sharedDirectories: ["ROOT", "B"], slots: [.init(parentId: "B", name: "MOVED")]) }
    let sibling = try DirectoryNamespaceMutationLease.acquire(directory: lockRoot, sharedDirectories: ["ROOT", "B"], slots: [.init(parentId: "B", name: "different")]); sibling.release()
    let independent = try DirectoryNamespaceMutationLease.acquire(directory: lockRoot, sharedDirectories: ["ROOT", "C"], exclusiveDirectories: ["D"]); independent.release()
    // A failed attempt acquired C before the occupied B slot; it may not leak C.
    try rejectBusy { try DirectoryNamespaceMutationLease.acquire(directory: lockRoot, sharedDirectories: ["ROOT", "C"], slots: [.init(parentId: "B", name: "moved")]) }
    let afterPartial = try DirectoryNamespaceMutationLease.acquire(directory: lockRoot, sharedDirectories: ["ROOT"], exclusiveDirectories: ["C"]); afterPartial.release()
    moving.release()
    let recovered = try DirectoryNamespaceMutationLease.acquire(directory: lockRoot, sharedDirectories: ["ROOT", "A"], exclusiveDirectories: ["B"]); recovered.release()
    print("NAMESPACE PASS overlapping subtree, opposing move and same slot reject; sibling/independent progress and partial release")
    // FileManager enumeration resolves macOS /var to /private/var.
    // Start the synthetic backend at its canonical path so an exact address
    // proof compares identical identities without weakening production checks.
    let root = try fixturePOSIXCanonicalURL(FileManager.default.temporaryDirectory)
        .appendingPathComponent("vfs-mutation-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let database = VFSDatabase(vaultId: "fixture", directory: root.appendingPathComponent("vfs"))
    try database.initialize(vaultId: "fixture", basePath: "/dav")
    let sync = SyncManager(service: SyncService(vaultId: "fixture", metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("sync.json"), vaultId: "fixture"), queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.json")), networkMonitor: MutationRevisionNetwork(), automaticallyProcessesQueue: false, notifiesFileProvider: false))
    let cache = CacheManager(service: CacheService(storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("files")), metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("cache.json")), notifier: CacheNotificationService(vaultId: "fixture"), syncManager: sync, maximumCacheSize: 1024 * 1024))
    let storage = MutationRevisionStorage()
    let direct = DirectMappingVFSProvider(vaultId: "fixture", storagePath: "/dav", storageClient: storage, database: database, syncManager: sync, cacheManager: cache, operationManager: FileOperationTracker())
    let path = "/dav/preview"
    try sync.updateMetadataPersistent(FileMetadata(fileId: path, name: "preview", parentId: "ROOT", isDirectory: false,
        syncStatus: .downloading, remotePath: path, size: 4, remoteETag: "v1", downloadProgress: 0.5))
    for tag in ["v1", "v1", "v2"] {
        storage.listing = [StorageResource(path: path, displayName: "preview", isDirectory: false, contentLength: 4, etag: tag)]
        _ = try await direct.listDirectory(directoryId: "ROOT", forceRefresh: true)
        let current = try sync.getMetadataPersistent(fileId: path)
        try require(current?.remoteETag == tag && current?.syncStatus == (tag == "v1" ? .downloading : .cloudOnly)
                    && current?.downloadProgress == (tag == "v1" ? 0.5 : 0),
                    "Listing must preserve active hydration unless the remote revision changes")
    }
    // The online browser never substitutes a cached or pending local item for
    // a remote observation, while the normal Finder view preserves pending edits.
    let pending = "/dav/local-pending"
    try database.insertFile(id: pending, name: "local-pending", parentId: "ROOT", size: 7, encryptedName: "local-pending", remotePath: pending)
    try sync.updateMetadataPersistent(FileMetadata(fileId: pending, name: "local-pending", parentId: "ROOT", isDirectory: false, syncStatus: .pendingUpload, remotePath: pending, size: 7))
    let online = try await direct.listOnlineDirectory(directoryId: "ROOT")
    try require(online.map(\.id) == [path] && online.first?.etag == "v2", "Online list must show only current server entries")
    let merged = try await direct.listDirectory(directoryId: "ROOT", forceRefresh: true)
    try require(merged.contains(where: { $0.id == pending }) && (try sync.getMetadataPersistent(fileId: pending))?.syncStatus == .pendingUpload, "Finder must keep pending edits")
    storage.listFails = true
    var offlineRejected = false
    do { _ = try await direct.listOnlineDirectory(directoryId: "ROOT") } catch StorageError.networkError { offlineRejected = true }
    try require(offlineRejected, "Remote failure must never be presented as a cached success")
    storage.listFails = false
    print("ONLINE PASS current remote only, pending Finder data preserved, offline fails closed")
    storage.listing = []
    try database.insertFile(id: "/dav/a", name: "a", parentId: "ROOT", size: 1, encryptedName: "a", remotePath: "/dav/a")
    try sync.updateMetadataPersistent(FileMetadata(fileId: "/dav/a", name: "a", parentId: "ROOT", isDirectory: false, syncStatus: .synced, remotePath: "/dav/a", etag: "\"baseline\""))
    var rejected = false
    do { try await direct.delete(itemId: "/dav/a") } catch let error as StorageError { rejected = error.isPreconditionFailure }
    try require(rejected && storage.deleteTags == ["\"baseline\""] && (try database.getFile(id: "/dav/a")) != nil, "Direct deletion must preserve a newer revision and local metadata")
    rejected = false
    do { _ = try await direct.moveItem(itemId: "/dav/a", newParentId: "ROOT", newName: "b") } catch let error as StorageError { rejected = error.isPreconditionFailure }
    try require(rejected && storage.moveTags == ["\"baseline\""] && (try database.getFile(id: "/dav/a")) != nil, "Direct move must send the saved revision and retain the source on conflict")
    try sync.updateMetadataPersistent(FileMetadata(fileId: "/dav/a", name: "a", parentId: "ROOT", isDirectory: false, syncStatus: .synced, remotePath: "/dav/a"))
    rejected = false
    do { try await direct.delete(itemId: "/dav/a") } catch let error as StorageError { rejected = error.isPreconditionFailure }
    try require(rejected && storage.deleteTags.count == 1, "Missing revision must reject before DELETE")
    // Historical fixture used /a outside its /dav mount. Maintain that case
    // as an explicit negative, while the conditional-write assertions above
    // only exercise a legitimate in-scope object.
    var outsideRejected = false
    do { try await direct.delete(itemId: "/a") } catch StorageError.invalidOperation { outsideRejected = true }
    try require(outsideRejected && storage.deleteTags.count == 1, "Out-of-scope deletion must not reach the driver")
    let key = try VFSEncryption().generateMasterKey().0
    let format = CryptomatorFormat(masterkey: key, storageClient: storage, basePath: "/dav")
    let encrypted = EncryptedVFSProvider(vaultId: "fixture", cryptomatorFormat: format, storageClient: storage, database: database, syncManager: sync, cacheManager: cache, operationManager: FileOperationTracker())
    // Real VFS entry points use the same cross-process admission. No remote
    // mock mutation is allowed while an ancestor is held exclusively.
    let namespaceVault = "namespace-regression-" + UUID().uuidString
    let namespaceRoot = CloudDrivePaths.vaultDirectory(for: namespaceVault)
    defer { try? FileManager.default.removeItem(at: namespaceRoot) }
    let guarded = EncryptedVFSProvider(vaultId: namespaceVault, cryptomatorFormat: format, storageClient: storage, database: database, syncManager: sync, cacheManager: cache, operationManager: FileOperationTracker())
    let a = UUID().uuidString, b = UUID().uuidString, child = UUID().uuidString
    try database.insertDirectory(id: a, name: "namespace-a", parentId: "ROOT", encryptedId: a, remotePath: "/dav/namespace-a")
    try database.insertDirectory(id: b, name: "namespace-b", parentId: "ROOT", encryptedId: b, remotePath: "/dav/namespace-b")
    try database.insertDirectory(id: child, name: "namespace-child", parentId: a, encryptedId: child, remotePath: "/dav/namespace-child")
    let namespaceDirectory = namespaceRoot.appendingPathComponent("NamespaceMutationLeases", isDirectory: true)
    let blocker = try DirectoryNamespaceMutationLease.acquire(directory: namespaceDirectory, sharedDirectories: ["ROOT"], exclusiveDirectories: [a],
        localSharedDirectories:["ROOT"],localExclusiveDirectories:[a])
    defer { blocker.release() }
    var createBlocked = false, deleteBlocked = false, moveBlocked = false
    do { _ = try await guarded.createDirectory(name: "new", parentId: child) }
    catch let e as StorageError { createBlocked = e.statusCode == 423 }
    do { try await guarded.delete(itemId: child) }
    catch let e as StorageError { deleteBlocked = e.statusCode == 423 }
    do { _ = try await guarded.moveItem(itemId: b, newParentId: child) }
    catch let e as StorageError { moveBlocked = e.statusCode == 423 }
    try require(createBlocked && deleteBlocked && moveBlocked && (try database.getDirectory(id: child)) != nil && (try database.getDirectory(id: b))?.parentId == "ROOT", "VFS create/delete/move must reject while ancestor mutation is active, preserving rows")
    blocker.release()
    var cyclicRejected = false
    do { _ = try await guarded.moveItem(itemId: a, newParentId: child) }
    catch StorageError.invalidOperation { cyclicRejected = true }
    try require(cyclicRejected && (try database.getDirectory(id: a))?.parentId == "ROOT", "VFS rejects a cycle after acquiring and revalidating the parent chain")
    try database.deleteDirectory(id: a); try database.deleteDirectory(id: b)
    print("NAMESPACE PASS VFS create/delete/move entry points reject overlap and cyclic move without altering identities")
    // Exercise the actual app-facing facade and durable worker with encrypted
    // bytes in a disposable local fixture, not a default-nil lease mock.
    try await runNamespaceAcceptanceWorkerFixture(root: root.appendingPathComponent("namespace-worker"))
    try await runVFSFileMoveProofRegression()
    try runVFSFileSlotOverlayRegression()
    try await runVFSFileSlotListingRegression(root: root.appendingPathComponent("slot-listing"))
    try database.insertFile(id: "file_long", name: "long", parentId: "ROOT", size: 1, encryptedName: "long", remotePath: "/old.c9s/contents.c9r")
    try sync.updateMetadataPersistent(FileMetadata(fileId: "file_long", name: "long", parentId: "ROOT", isDirectory: false, syncStatus: .synced, remotePath: "/old.c9s/contents.c9r", etag: "\"baseline\""))
    rejected = false
    do { _ = try await encrypted.moveItem(itemId: "file_long", newParentId: "ROOT", newName: "short") } catch let error as StorageError { rejected = error.isPreconditionFailure }
    try require(rejected && storage.moveTags.last! == "\"baseline\"" && storage.deleteTags.count == 1, "Encrypted move must condition the content object and never blindly clean its wrapper")
    // A listing started before a create/receipt may be missing the file even
    // after sync marks it clean. Both providers must preserve its stable ID.
    for (provider, prefix) in [(direct as any VFSProvider, "/dav/late-direct"), (encrypted as any VFSProvider, "file_late-encrypted")] {
        storage.listing = []
        var acceptedIdentity: String?
        storage.onList = {
            try database.insertFile(id: prefix, name: "late", parentId: "ROOT", size: 7,
                                    encryptedName: "late", remotePath: prefix)
            acceptedIdentity = try database.stableItemIdentifier(for: prefix)
            try sync.updateMetadataPersistent(FileMetadata(fileId: prefix, name: "late",
                parentId: "ROOT", isDirectory: false, syncStatus: .synced,
                remotePath: prefix, size: 7, etag: "confirmed", lastSyncTime: Date()))
        }
        let presented = try await provider.listDirectory(directoryId: "ROOT", forceRefresh: true)
        try require(presented.contains(where: { $0.id == prefix }) && acceptedIdentity != nil && (try database.getFile(id: prefix)) != nil
                    && (try database.stableItemIdentifier(for: prefix)) == acceptedIdentity,
                    "A pre-upload listing must not retire the newly accepted identity")
        // A truly fresh absence still reconciles an unchanged clean item.
        _ = try await provider.listDirectory(directoryId: "ROOT", forceRefresh: true)
        try require((try database.getFile(id: prefix)) == nil,
                    "A fresh authoritative absence must still remove an unchanged clean item")
    }
    print("LISTING PASS direct/encrypted stale absence preserves concurrent confirmed create")
    // A positive row captured before an online rename must not create a
    // second identity at the old path when listing returns after commit.
    let encOld = try format.getFileRemotePath(name: "stale-positive", parentDirId: format.dirIdData(from: "ROOT"))
    let encNew = try format.getFileRemotePath(name: "fresh-positive", parentDirId: format.dirIdData(from: "ROOT"))
    for (provider, oldId, newId, oldPath, newPath, display) in [
        (direct as any VFSProvider, "/dav/stale-positive", "/dav/fresh-positive", "/dav/stale-positive", "/dav/fresh-positive", "stale-positive"),
        (encrypted as any VFSProvider, "file_\(encOld.encName)", "file_\(encNew.encName)", encOld.remotePath, encNew.remotePath, encOld.encName)
    ] {
        try database.insertFile(id: oldId, name: "stale-positive", parentId: "ROOT", size: 7, encryptedName: display, remotePath: oldPath)
        try sync.updateMetadataPersistent(FileMetadata(fileId: oldId, name: "stale-positive", parentId: "ROOT", isDirectory: false, syncStatus: .synced, remotePath: oldPath, size: 7, etag: "confirmed"))
        let stable = try database.stableItemIdentifier(for: oldId)
        storage.listing = [StorageResource(path: oldPath, displayName: display, isDirectory: false, contentLength: 7, etag: "confirmed")]
        storage.onList = {
            try sync.withJournalCommit {
                try database.deleteFile(id: oldId, preservingIdentityForRekey: true)
                try database.insertFile(id: newId, name: "fresh-positive", parentId: "ROOT", size: 7, encryptedName: "fresh-positive", remotePath: newPath)
                try database.recordItemAlias(from: oldId, to: newId, discardTargetIdentity: true)
                sync.removeMetadata(fileId: oldId)
                try sync.updateMetadataPersistent(FileMetadata(fileId: newId, name: "fresh-positive", parentId: "ROOT", isDirectory: false, syncStatus: .synced, remotePath: newPath, size: 7, etag: "confirmed", lastSyncTime: Date()))
            }
        }
        let result = try await provider.listDirectory(directoryId:"ROOT", forceRefresh:true)
        try require((try database.getFile(id: oldId)) == nil && (try database.stableItemIdentifier(for: newId)) == stable
            && !result.contains(where:{$0.id == oldId}) && result.contains(where:{$0.id == newId}),
            "Stale positive listing must not resurrect a moved source or lose its stable target")
    }
    print("LISTING PASS stale positive snapshot does not resurrect moved source")

    // A legacy stale enumeration may already have retired the durable upload
    // identity. Same-key confirmation must surface the precise identity error,
    // not the legacy missing-row check that would block every new acceptance.
    let lostID = "file_confirmed-retired"
    let lostPath = "/encrypted/confirmed-retired.c9r"
    try database.insertFile(id: lostID, name: "retired", parentId: "ROOT", size: 0,
                            encryptedName: "retired", remotePath: lostPath)
    let lostStableID = try database.stableItemIdentifier(for: lostID)
    try database.deleteFile(id: lostID)
    let lostItem = VirtualFileItem(id: lostID, name: "retired", isDirectory: false,
        size: 0, modifiedAt: Date(), parentId: "ROOT", remotePath: lostPath, etag: "confirmed")
    var preciseError = false
    do { _ = try database.reconcileUploadedItem(oldId: lostID, item: lostItem, expectedSourceStableId: lostStableID) }
    catch ItemIdentityError.retired { preciseError = true }
    try require(preciseError && (try database.getFile(id: lostID)) == nil,
                "A same-key retired source must emit the precise error without resurrecting it")
    print("RECEIPT PASS same-key retired source emits recoverable identity diagnostic")
    // Directory warning negative/positive regressions (fail-closed):
    // 1. Parent listing must NEVER clear directory `.error` (cannot prove permission/auth/I/O/permanent recovery).
    // 2. Directory `.conflict` must stay intact when a descendant has `.error` or when `sync_operations_wal`
    //    has an unresolved (`committed`/`sending`/`blocked`/`failed`) row — even if legacy `sync_queue` is empty.
    // 3. Only stale directory `.conflict` with clean `sync_queue`, clean `sync_operations_wal`, and clean subtree clears to `.synced`.
    // 4. `hasUnresolvedWALOperation` fails closed (`true`) if `sync_operations_wal` cannot be read.
    let warnVault = "vfs-warn-\(UUID().uuidString.prefix(8))"
    let warnRoot = root.appendingPathComponent("warn-\(warnVault)")
    try FileManager.default.createDirectory(at: warnRoot, withIntermediateDirectories: true)
    let warnDB = VFSDatabase(vaultId: warnVault, directory: warnRoot)
    try warnDB.initialize(vaultId: warnVault, basePath: "/dav")
    let warnService = SyncService(
        vaultId: warnVault,
        metadataStore: SyncMetadataStore(metadataURL: warnRoot.appendingPathComponent("sync.json"), vaultId: warnVault),
        queue: OfflineSyncQueue(queueURL: warnRoot.appendingPathComponent("queue.json")),
        networkMonitor: MutationRevisionNetwork(),
        automaticallyProcessesQueue: false,
        notifiesFileProvider: false
    )
    defer {
        warnService.syncDatabase?.close()
        warnDB.close()
        try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: warnVault))
    }
    let warnSync = SyncManager(service: warnService)
    let warnCache = CacheManager(service: CacheService(
        storage: CacheDiskStorage(cacheDirectory: warnRoot.appendingPathComponent("files")),
        metadataStore: CacheMetadataStore(metadataURL: warnRoot.appendingPathComponent("cache.json")),
        notifier: CacheNotificationService(vaultId: warnVault),
        syncManager: warnSync,
        maximumCacheSize: 1024 * 1024
    ))
    let warnDirect = DirectMappingVFSProvider(
        vaultId: warnVault, storagePath: "/dav", storageClient: storage,
        database: warnDB, syncManager: warnSync, cacheManager: warnCache, operationManager: FileOperationTracker()
    )
    try warnDB.insertDirectory(id: "/dav/dir-error", name: "dir-error", parentId: "ROOT", encryptedId: "dir-error", remotePath: "/dav/dir-error")
    try warnDB.insertDirectory(id: "/dav/dir-conflict-clean", name: "dir-conflict-clean", parentId: "ROOT", encryptedId: "dir-conflict-clean", remotePath: "/dav/dir-conflict-clean")
    try warnDB.insertDirectory(id: "/dav/dir-conflict-child-err", name: "dir-conflict-child-err", parentId: "ROOT", encryptedId: "dir-conflict-child-err", remotePath: "/dav/dir-conflict-child-err")
    try warnDB.insertFile(id: "/dav/dir-conflict-child-err/child.txt", name: "child.txt", parentId: "/dav/dir-conflict-child-err", size: 4, encryptedName: "child.txt", remotePath: "/dav/dir-conflict-child-err/child.txt")
    try warnDB.insertDirectory(id: "/dav/dir-conflict-wal-blocked", name: "dir-conflict-wal-blocked", parentId: "ROOT", encryptedId: "dir-conflict-wal-blocked", remotePath: "/dav/dir-conflict-wal-blocked")
    try warnDB.insertFile(id: "/dav/dir-conflict-wal-blocked/child.txt", name: "child.txt", parentId: "/dav/dir-conflict-wal-blocked", size: 4, encryptedName: "child.txt", remotePath: "/dav/dir-conflict-wal-blocked/child.txt")
    try warnSync.updateMetadataPersistent(FileMetadata(fileId: "/dav/dir-error", name: "dir-error", parentId: "ROOT", isDirectory: true, syncStatus: .error, remotePath: "/dav/dir-error"))
    try warnSync.updateMetadataPersistent(FileMetadata(fileId: "/dav/dir-conflict-clean", name: "dir-conflict-clean", parentId: "ROOT", isDirectory: true, syncStatus: .conflict, remotePath: "/dav/dir-conflict-clean"))
    try warnSync.updateMetadataPersistent(FileMetadata(fileId: "/dav/dir-conflict-child-err", name: "dir-conflict-child-err", parentId: "ROOT", isDirectory: true, syncStatus: .conflict, remotePath: "/dav/dir-conflict-child-err"))
    try warnSync.updateMetadataPersistent(FileMetadata(fileId: "/dav/dir-conflict-child-err/child.txt", name: "child.txt", parentId: "/dav/dir-conflict-child-err", isDirectory: false, syncStatus: .error, remotePath: "/dav/dir-conflict-child-err/child.txt"))
    try warnSync.updateMetadataPersistent(FileMetadata(fileId: "/dav/dir-conflict-wal-blocked", name: "dir-conflict-wal-blocked", parentId: "ROOT", isDirectory: true, syncStatus: .conflict, remotePath: "/dav/dir-conflict-wal-blocked"))
    try warnService.syncDatabase!.execute(sql: """
        INSERT INTO sync_items(vault_id, object_id, parent_id, name, is_directory, size, remote_path, local_modified_at, sync_status, pin_policy, created_at, updated_at)
        VALUES ('\(warnVault)', '/dav/dir-conflict-wal-blocked', NULL, 'dir-conflict-wal-blocked', 1, 0, '/dav/dir-conflict-wal-blocked', 1.0, 'synced', 'automatic', 1.0, 1.0);
        INSERT INTO sync_items(vault_id, object_id, parent_id, name, is_directory, size, remote_path, local_modified_at, sync_status, pin_policy, created_at, updated_at)
        VALUES ('\(warnVault)', '/dav/dir-conflict-wal-blocked/child.txt', '/dav/dir-conflict-wal-blocked', 'child.txt', 0, 4, '/dav/dir-conflict-wal-blocked/child.txt', 1.0, 'synced', 'automatic', 1.0, 1.0);
        INSERT INTO sync_operations_wal(
            operation_id, vault_id, object_id, generation, operation_type, phase, target_path, retry_count, created_at, updated_at
        ) VALUES (
            'wal-blocked-child', '\(warnVault)', '/dav/dir-conflict-wal-blocked/child.txt', 'g_wal_blocked', 'modifyContent', 'blocked', '/dav/dir-conflict-wal-blocked/child.txt', 1, 1.0, 1.0
        );
        """)
    storage.listing = [
        StorageResource(path: "/dav/dir-error", displayName: "dir-error", isDirectory: true, contentLength: 0, etag: "e1"),
        StorageResource(path: "/dav/dir-conflict-clean", displayName: "dir-conflict-clean", isDirectory: true, contentLength: 0, etag: "e2"),
        StorageResource(path: "/dav/dir-conflict-child-err", displayName: "dir-conflict-child-err", isDirectory: true, contentLength: 0, etag: "e3"),
        StorageResource(path: "/dav/dir-conflict-wal-blocked", displayName: "dir-conflict-wal-blocked", isDirectory: true, contentLength: 0, etag: "e4"),
    ]
    _ = try await warnDirect.listDirectory(directoryId: "ROOT", forceRefresh: true)
    try require((try warnSync.getMetadataPersistent(fileId: "/dav/dir-error"))?.syncStatus == .error,
                "Parent listing must NEVER auto-clear directory .error without proof of recovery")
    try require((try warnSync.getMetadataPersistent(fileId: "/dav/dir-conflict-child-err"))?.syncStatus == .conflict,
                "Directory .conflict must remain intact while a descendant has .error")
    try require((try warnSync.getMetadataPersistent(fileId: "/dav/dir-conflict-wal-blocked"))?.syncStatus == .conflict,
                "Directory .conflict must remain intact while sync_operations_wal has a blocked/failed descendant")
    try require((try warnSync.getMetadataPersistent(fileId: "/dav/dir-conflict-clean"))?.syncStatus == .synced,
                "Stale directory .conflict with clean queue, clean WAL, and clean subtree must clear to .synced")
    // Indexed single-object lookup must preserve exact matching, slash alias,
    // and the large-subtree single-snapshot fallback.
    try require(warnSync.hasUnresolvedWALOperation(objectIds: ["dav/dir-conflict-wal-blocked/child.txt"]),
                "Exact indexed WAL lookup must recognize slash aliases")
    try require(!warnSync.hasUnresolvedWALOperation(objectIds: ["/dav/dir-conflict-wal-blocked/child.txt.other"]),
                "Exact indexed WAL lookup must not match another object by prefix")
    var largeQuery = Set((0..<300).map { "/dav/unrelated-\($0)" })
    try require(!warnSync.hasUnresolvedWALOperation(objectIds: largeQuery),
                "Large WAL snapshot must not match unrelated rows")
    largeQuery.insert("dav/dir-conflict-wal-blocked/child.txt")
    try require(warnSync.hasUnresolvedWALOperation(objectIds: largeQuery),
                "Large WAL snapshot must preserve exact matching")
    try warnService.syncDatabase!.execute(sql: "DROP TABLE sync_operations_wal;")
    try require(warnSync.hasUnresolvedWALOperation(objectIds: ["/dav/dir-conflict-clean"]),
                "hasUnresolvedWALOperation must fail closed (return true) when sync_operations_wal cannot be read")
    print("✅ Direct/encrypted VFS mutation revision protection passed")
}


private func stageFixtureReplacement(_ owner: (String, String), name: String, parent: String, with cleartext: String,
    app: VirtualFileSystem, db: VFSDatabase, sync: SyncManager, vaultRoot: URL, physicalRoot: String) throws {
    let path = try app.resolveFileDestination(name: name, parentId: parent, rootStoragePath: physicalRoot).remotePath
    guard let id = app.vaultId else { throw VFSMutationFailure.assertion("Replacement fixture vault unavailable") }
    let stageRoot = vaultRoot.appendingPathComponent("pending_uploads", isDirectory: true)
    try FileManager.default.createDirectory(at: stageRoot, withIntermediateDirectories: true)
    let stage = stageRoot.appendingPathComponent(UUID().uuidString)
    let bytes = Data(cleartext.utf8)
    try bytes.write(to: stage)
    try app.withNamespaceCreateAcceptance(parentId: parent, name: name, isDirectory: false) {
        try sync.withJournalCommit {
            guard try db.stableItemIdentifier(for: owner.0) == owner.1,
                  let original = try sync.getMetadataPersistent(fileId: owner.0) else {
                throw VFSMutationFailure.assertion("Replacement must resolve the exact visible queued owner")
            }
            let date = Date()
            let expectedETag = original.etag
            let size = Int64(bytes.count)
            var replacement = original
            replacement.localPath = stage.path
            replacement.localModifiedAt = date
            replacement.size = size
            replacement.syncStatus = .pendingUpload
            _ = try sync.commitGeneration(payloadURL: stage, objectId: owner.0, parentId: parent, name: name,
                isDirectory: false, remotePath: path, operationType: "modifyContent", expectedBaseETag: expectedETag,
                currentETag: expectedETag, size: size, sourceStableId: owner.1, localModifiedAt: date)
            try sync.acceptSavePersistent(metadata: replacement,
                operation: .encryptedUpload(fileId: owner.0, fileName: name, parentId: parent, localPath: stage.path, vaultId: id),
                expectedETag: expectedETag, sourceStableId: owner.1) {}
        }
    }
}

/// Separate entry point: keep the full namespace regression intact, while
/// allowing the exact directory-MOVE fixture to be run independently of
/// ordinary file lifecycle cases.
func runDirectoryRelocationAdmissionRegressionTests() async throws {
    guard FileSlotTimelineFeature.isEnabled, DirectoryMoveFeature.isEnabled else {
        throw VFSMutationFailure.assertion("Directory relocation requires both test-runner preview switches")
    }
    let root = try fixturePOSIXCanonicalURL(FileManager.default.temporaryDirectory)
        .appendingPathComponent("directory-relocation-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    try await runNamespaceAcceptanceWorkerFixture(root: root, directoryRelocationOnly: true)
}

private func runNamespaceAcceptanceWorkerFixture(root: URL, directoryRelocationOnly: Bool = false) async throws {
    func require(_ value: Bool, _ message: String) throws { if !value { throw VFSMutationFailure.assertion(message) } }
    let id = "namespace-worker-" + UUID().uuidString
    let vaultRoot = CloudDrivePaths.vaultDirectory(for: id)
    defer { try? FileManager.default.removeItem(at: vaultRoot) }
    let physical = root.appendingPathComponent("remote-fixture")
    try FileManager.default.createDirectory(at: physical, withIntermediateDirectories: true)
    let db = VFSDatabase(vaultId: id, directory: root.appendingPathComponent("vfs"))
    try db.initialize(vaultId: id, basePath: physical.path)
    let queue = OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.db"))
    let service = SyncService(vaultId: id, metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("metadata.db"), vaultId: id),
        queue: queue, networkMonitor: MutationRevisionNetwork(), automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let sync = SyncManager(service: service)
    let cache = CacheManager(service: CacheService(storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("files")),
        metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("cache.db")), notifier: CacheNotificationService(vaultId: id), syncManager: sync, maximumCacheSize: 1024 * 1024))
    let storage = LostUploadResponseStorage()
    let generatedKey = try VFSEncryption().generateMasterKey()
    let key = generatedKey.key
    let format = CryptomatorFormat(masterkey: key, storageClient: storage, basePath: physical.path)
    let provider = EncryptedVFSProvider(vaultId: id, cryptomatorFormat: format, storageClient: storage,
        database: db, syncManager: sync, cacheManager: cache, operationManager: FileOperationTracker())
    let app = VirtualFileSystem(vaultId: id)
    app.database = db; app.cryptomatorFormat = format; app.storageClient = storage; app.activeProvider = provider; app.isEncryptedVault = true
    service.configure(storageClient: storage, vfs: app)
    let a = try await provider.createDirectory(name: "left", parentId: "ROOT")
    let b = try await provider.createDirectory(name: "right", parentId: "ROOT")
    for item in [a,b] { try sync.updateMetadataPersistent(FileMetadata(fileId: item.id, name: item.name,
        parentId: "ROOT", isDirectory: true, syncStatus: .synced, remotePath: item.remotePath)) }
    if directoryRelocationOnly {
        try await runActualDirectoryMoveRegression(app:app,provider:provider,database:db,sync:sync,service:service,
            storage:storage,format:format,physicalRoot:physical.path,fixtureRoot:root,origin:a.id,destination:b.id,
            observeDispatchedPut:{ path,hook in storage.dispatchHookPath=path;storage.atDispatchedUpload=hook },
            omitMoveReceiptForPath:{path in storage.omitMoveRevisionForSource=path}) { item, _, bytes in
            let owner=try db.stableItemIdentifier(for:item.id)
            try stageFixtureReplacement((item.id,owner),name:item.name,parent:item.parentId,with:bytes,app:app,db:db,
                sync:sync,vaultRoot:vaultRoot,physicalRoot:physical.path)
        }
        return
    }
    let payload = root.appendingPathComponent("payload")
    let acceptedData = Data("immutable accepted payload".utf8)
    try acceptedData.write(to: payload)
    func accept(_ name: String, under parent: String, source: URL? = nil, excluded: Bool = false) throws -> String {
        let incoming = source ?? payload
        let dest = try app.resolveFileDestination(name: name, parentId: parent, rootStoragePath: physical.path)
        let accepted = try app.withNamespaceCreateAcceptance(parentId: parent, name: name, isDirectory: false) {
            try sync.withJournalCommit {
                let owner = try db.selectFileCreateKey(canonicalId: dest.fileId, parentId: parent, name: name, remotePath: dest.remotePath)
                let count = (try FileManager.default.attributesOfItem(atPath: incoming.path)[.size] as? NSNumber)?.int64Value ?? 0
                return try sync.acceptCreatedFile(payloadURL: incoming, objectId: owner, parentId: parent,
                    name: name, remotePath: dest.remotePath, size: count, acceptedModifiedAt: Date(), isExcluded: excluded)
            }
        }
        return accepted.metadata.fileId
    }
    let left = try accept("held.bin", under: a.id)
    let right = try accept("independent.bin", under: b.id)
    let leftStable = try db.stableItemIdentifier(for: left)
    let snapshot = try queue.itemsForFilePersistent(fileId: left).first
    guard let snapshot, case .encryptedUpload(_,_,_,let staged,_) = snapshot.operation else {
        throw VFSMutationFailure.assertion("Missing durable accepted upload")
    }
    let lockDir = vaultRoot.appendingPathComponent("NamespaceMutationLeases", isDirectory: true)
    let blocker = try DirectoryNamespaceMutationLease.acquire(directory: lockDir, sharedDirectories: ["ROOT"], exclusiveDirectories: [a.id],
        localSharedDirectories:["ROOT"],localExclusiveDirectories:[a.id])
    defer { blocker.release() }
    var acceptanceRefused = false
    do { _ = try accept("not-accepted.bin", under: a.id) }
    catch let e as StorageError { acceptanceRefused = e.statusCode == 423 }
    try require(acceptanceRefused, "App-facing durable create must defer under an active ancestor mutation")
    _ = await service.processQueueAsync()
    let leftAfter = try queue.itemsForFilePersistent(fileId: left).first
    let rightAfter = try queue.itemsForFilePersistent(fileId: right)
    try require(leftAfter?.id == snapshot.id && leftAfter?.retryCount == snapshot.retryCount && leftAfter?.startedAt == nil
                && rightAfter.isEmpty && (try Data(contentsOf: URL(fileURLWithPath: staged))) == acceptedData,
                "Worker must skip unclaimed blocked row without spending retry or losing payload; independent branch must confirm")
    blocker.release()
    // A worker-owned shared ancestor protects against conflicting namespace
    // delete/move while that exact accepted create remains pending.
    let admission = try app.acquireQueuedNamespaceAdmission(operation: snapshot.operation, sourceStableId: snapshot.sourceStableId)
    guard let admission else { throw VFSMutationFailure.assertion("Production app facade returned nil namespace admission") }
    defer { admission.release() }
    let shortAdmission = try app.withNamespaceCreateAcceptance(parentId: a.id, name: "held.bin", isDirectory: false) { true }
    try require(shortAdmission, "A file's network worker slot must not block its separate short local acceptance lane")
    var deleteBlocked = false
    do { try await provider.delete(itemId: a.id) } catch let e as StorageError { deleteBlocked = e.statusCode == 423 }
    // The legacy directory path must refuse a network-locked subtree. The
    // typed path intentionally uses a separate local lane and is verified
    // in the actual journal/worker fixture rather than forced to refuse here.
    if !DirectoryMoveFeature.isEnabled {
        var moveBlocked=false
        do { _ = try await provider.moveItem(itemId:a.id,newParentId:b.id) }
        catch let e as StorageError {moveBlocked=e.statusCode==423}
        try require(moveBlocked,"Legacy directory MOVE must preserve a network-locked subtree")
    }
    try require(deleteBlocked && (try db.stableItemIdentifier(for:left))==leftStable
                && (try Data(contentsOf:URL(fileURLWithPath:staged)))==acceptedData,
                "In-flight namespace protection must preserve accepted child identity and bytes")
    admission.release()
    _ = await service.processQueueAsync()
    try require((try queue.itemsForFilePersistent(fileId: left)).isEmpty && (try db.stableItemIdentifier(for: left)) == leftStable,
                "Released operation must converge with the original stable identity")
    let verified = root.appendingPathComponent("roundtrip")
    let remotePath = try app.resolveFileDestination(name: "held.bin", parentId: a.id, rootStoragePath: physical.path).remotePath
    _ = try await format.downloadFile(remotePath: remotePath, to: verified, expectedETag: nil)
    try require((try Data(contentsOf: verified)) == acceptedData, "Recovered worker content must decrypt to the accepted bytes")
    // Fixed mkdir ID already owns the namespace admission before worker claim;
    // its queue entry must use the held lease rather than deadlock on itself.
    let target = try app.resolveOfflineDirectoryDestination(name: "mkdir-replay", parentId: a.id)
    let metadata = FileMetadata(fileId: target.directoryId, name: "mkdir-replay", parentId: a.id,
        isDirectory: true, syncStatus: .pendingUpload, remotePath: target.remotePath, localModifiedAt: Date())
    try app.withNamespaceCreateAcceptance(parentId: a.id, name: metadata.name, isDirectory: true) {
        try sync.withJournalCommit {
            try sync.acceptSavePersistent(metadata: metadata, operation: .encryptedCreateDirectory(directoryId: target.directoryId,
                name: metadata.name, parentId: a.id, remotePath: target.remotePath, vaultId: id), validation: {})
            try db.insertDirectory(id: target.directoryId, name: metadata.name, parentId: a.id, encryptedId: metadata.name, remotePath: target.remotePath)
        }
    }
    _ = await service.processQueueAsync()
    try require((try queue.itemsForFilePersistent(fileId: target.directoryId)).isEmpty &&
        (try Data(contentsOf: URL(fileURLWithPath: target.remotePath + "/dir.c9r"))) == Data(target.directoryId.utf8),
        "Queued mkdir must not double-acquire or allocate a new directory identity")
    // Directory delete acceptance retires VFS rows; worker admission has to
    // use the retained exact tombstone rather than demanding a live source row.
    try await provider.delete(itemId: target.directoryId)
    let queuedDelete = try queue.itemsForFilePersistent(fileId: target.directoryId).first
    guard let queuedDelete else { throw VFSMutationFailure.assertion("Missing durable directory delete") }
    try require((try db.getDirectory(id: target.directoryId)) == nil, "VFS deletion acceptance must retire the directory before worker")
    let deleteAdmission = try app.acquireQueuedNamespaceAdmission(operation: queuedDelete.operation, sourceStableId: queuedDelete.sourceStableId)
    guard let deleteAdmission else { throw VFSMutationFailure.assertion("Accepted metadata-only delete did not obtain production admission") }
    deleteAdmission.release()
    _ = await service.processQueueAsync()
    try require((try queue.itemsForFilePersistent(fileId: target.directoryId)).isEmpty &&
        !FileManager.default.fileExists(atPath: target.remotePath + "/dir.c9r"),
        "Retained tombstone must permit valid directory delete execution after VFS identity retirement")
    print("NAMESPACE PASS metadata-only durable directory delete admission and confirmed remote removal")
    print("NAMESPACE PASS real app acceptance, durable independent worker progress, no retry budget burn, pending payload retained and fixed mkdir replay")
    // Ordinary paths stay independent of the experimental timeline feature.
    func remote(_ name: String, _ parent: String) throws -> String {
        try app.resolveFileDestination(name: name, parentId: parent, rootStoragePath: physical.path).remotePath
    }
    func assertCleartext(at remotePath: String, _ expected: Data, _ label: String) async throws {
        let out = root.appendingPathComponent("verify-" + UUID().uuidString)
        _ = try await format.downloadFile(remotePath: remotePath, to: out, expectedETag: nil)
        try require(try Data(contentsOf: out) == expected, label)
    }
    // Exercise the default production directory-pointer path, not the
    // fixture-only queued directory MOVE feature. Descendants are addressed
    // by their unchanged parent UUID, even when their transfer states differ.
    if !DirectoryMoveFeature.isEnabled(forVaultId: id) {
        let mixed = try await provider.createDirectory(name: "production-mixed-move", parentId: a.id)
        let nested = try await provider.createDirectory(name: "nested", parentId: mixed.id)
        let deep = try await provider.createDirectory(name: "deep", parentId: nested.id)
        for directory in [mixed, nested, deep] {
            try sync.updateMetadataPersistent(FileMetadata(fileId: directory.id, name: directory.name,
                parentId: directory.parentId, isDirectory: true, syncStatus: .synced, remotePath: directory.remotePath))
        }
        let clean = try accept("read-in-progress.bin", under: deep.id)
        _ = await service.processQueueAsync()
        let queued = try accept("waiting.bin", under: deep.id)
        let excluded = try accept("excluded.bin", under: deep.id, excluded: true)
        guard let oldPath = mixed.remotePath,
              let cleanBefore = try sync.getMetadataPersistent(fileId: clean),
              let cleanPath = cleanBefore.remotePath,
              let queuedBefore = try sync.getMetadataPersistent(fileId: queued),
              let queuedPath = queuedBefore.remotePath,
              let localBefore = try sync.getMetadataPersistent(fileId: excluded),
              let localPath = localBefore.localPath, let excludedRemote = localBefore.remotePath,
              let queuedRow = try queue.itemsForFilePersistent(fileId: queued).first,
              case .encryptedUpload(_, _, _, let queuedPayload, _) = queuedRow.operation else {
            throw VFSMutationFailure.assertion("Missing exact mixed MOVE fixture ownership")
        }
        let ids = [mixed.id, nested.id, deep.id, clean, queued, excluded]
        let identities = try ids.map { try db.stableItemIdentifier(for: $0) }
        let contentDirectory = try format.getDirPath(dirId: format.dirIdData(from: mixed.id))
        let cleanCiphertext = try Data(contentsOf: URL(fileURLWithPath: cleanPath))
        let localBytes = try Data(contentsOf: URL(fileURLWithPath: localPath))
        let pendingBytes = try Data(contentsOf: URL(fileURLWithPath: queuedPayload))
        try require(localBefore.syncStatus == .localOnly && queuedRow.startedAt == nil,
                    "Mixed fixture must contain a true local-only and unsent object")
        var downloading = cleanBefore
        downloading.syncStatus = .downloading
        downloading.downloadProgress = 0.25
        try sync.updateMetadataPersistent(downloading)
        // A notFound returned while the wrapper actually exists may be an
        // unreadable/indeterminate child query. It must not authorize MOVE.
        let expectedTarget = try format.getDirectoryRemotePath(name: mixed.name, parentDirId: format.dirIdData(from: b.id)).remotePath
        let sourcePointer = oldPath + "/dir.c9r"
        let originalPointer = try Data(contentsOf: URL(fileURLWithPath: sourcePointer))
        storage.notFoundLookupPath = sourcePointer
        var refusedUnknown = false
        do {
            _ = try await format.moveDirectoryEntry(directoryId: mixed.id, oldName: mixed.name, oldParentId: a.id,
                oldRemotePath: oldPath, newName: mixed.name, newParentId: b.id)
        } catch StorageError.notFound { refusedUnknown = true }
        storage.notFoundLookupPath = nil
        let destinationAbsent = !(try await storage.exists(path: expectedTarget))
        try require(refusedUnknown && destinationAbsent
                    && (try Data(contentsOf: URL(fileURLWithPath: sourcePointer))) == originalPointer,
                    "A missing child lookup with an existing wrapper must not authorize mutation")
        let target = try await app.moveItemValidatingDirectory(itemId: mixed.id, newParentId: b.id, newName: nil) { _ in }
        guard let destination = target.remotePath else { throw VFSMutationFailure.assertion("Missing default MOVE destination") }
        let oldExists = try await storage.exists(path: oldPath)
        let contentExists = try await storage.exists(path: contentDirectory)
        let excludedExists = try await storage.exists(path: excludedRemote)
        try require(target.id == mixed.id && target.parentId == b.id && !oldExists && contentExists
                    && (try Data(contentsOf: URL(fileURLWithPath: destination + "/dir.c9r"))) == format.dirIdData(from: mixed.id),
                    "Default MOVE must migrate only the root pointer and preserve its content address")
        try require(try ids.map { try db.stableItemIdentifier(for: $0) } == identities,
                    "Default mixed-state directory MOVE must retain all stable identities")
        try require(FinderReadGeneration.ownsDownloading(try sync.getMetadataPersistent(fileId: clean), started: downloading)
                    && (try Data(contentsOf: URL(fileURLWithPath: cleanPath))) == cleanCiphertext,
                    "Unchanged descendant path and version must preserve the admitted download generation")
        let pendingAfter = try queue.itemsForFilePersistent(fileId: queued)
        let newLocal = try sync.getMetadataPersistent(fileId: excluded)
        try require(pendingAfter.count == 1 && pendingAfter.first?.id == queuedRow.id
                    && (try sync.getMetadataPersistent(fileId: queued))?.remotePath == queuedPath
                    && (try Data(contentsOf: URL(fileURLWithPath: queuedPayload))) == pendingBytes,
                    "Unsent child upload must retain its exact task and payload across parent MOVE")
        try require(newLocal?.syncStatus == .localOnly && newLocal?.localPath == localPath && !excludedExists
                    && (try Data(contentsOf: URL(fileURLWithPath: localPath))) == localBytes
                    && (try queue.itemsForFilePersistent(fileId: excluded)).isEmpty,
                    "Local-only child must not be uploaded, erased or rebound to another owner by its parent MOVE")
        try sync.updateMetadataPersistent(cleanBefore)
        _ = await service.processQueueAsync()
        try await assertCleartext(at: queuedPath, pendingBytes, "Accepted upload must settle inside the moved UUID")
        try require((try queue.itemsForFilePersistent(fileId: queued)).isEmpty,
                    "Moved subtree upload must converge")
        print("DEFAULT MIXED DIRECTORY MOVE PASS stable UUID, local-only bytes, pending payload and download generation")
    }
    let stagingRoot = vaultRoot.appendingPathComponent("pending_uploads")
    let uploadedStager = PendingContentStager(vaultId: id)
    func stageNames() -> Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: stagingRoot.path)) ?? [])
    }
    let preStageNames = stageNames()
    var rejectedMissingInput = false
    do { _ = try uploadedStager.stage(root.appendingPathComponent("purposely-missing-input"), filename: "missing.bin") }
    catch { rejectedMissingInput = true }
    let cancelledStage = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try uploadedStager.stage(payload, filename: "cancelled-stage.bin")
    }
    var stagingCancelled = false
    do { _ = try await cancelledStage.value }
    catch is CancellationError { stagingCancelled = true }
    try require(rejectedMissingInput && stagingCancelled && stageNames() == preStageNames
                && (try Data(contentsOf: payload)) == acceptedData,
                "Real Finder staging failure/cancellation may only remove its own unpublished output")
    let preCancelledName = "cancel-before-acceptance.bin"
    let preCancelledPath = try remote(preCancelledName, a.id)
    let preCancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        return try accept(preCancelledName, under: a.id)
    }
    var cancelledBeforeJournal = false
    do { _ = try await preCancelled.value }
    catch is CancellationError { cancelledBeforeJournal = true }
    let preCancelledDest = try app.resolveFileDestination(name: preCancelledName, parentId: a.id, rootStoragePath: physical.path)
    try require(cancelledBeforeJournal && (try queue.itemsForFilePersistent(fileId: preCancelledDest.fileId)).isEmpty
                && (try queue.pendingCreateAcceptance(forObjectId: preCancelledDest.fileId)) == nil
                && (try db.getFile(id: preCancelledDest.fileId)) == nil
                && (try Data(contentsOf: payload)) == acceptedData,
                "Cancellation before journal may not publish the file or remove caller payload")
    let afterCancel = Task {
        service.journalFaultInjector = { point in
            if point == .createAcceptanceJournaled { withUnsafeCurrentTask { $0?.cancel() } }
        }
        defer { service.journalFaultInjector = nil }
        return try accept("cancel-after-journal.bin", under: a.id)
    }
    let acceptedCancelled = try await afterCancel.value
    let acceptedCancelledPath = try remote("cancel-after-journal.bin", a.id)
    try require((try queue.itemsForFilePersistent(fileId: acceptedCancelled)).count == 1,
                "Cancellation after the journal must preserve accepted ownership")
    _ = await service.processQueueAsync()
    try await assertCleartext(at: acceptedCancelledPath, acceptedData, "Cancellation after admission keeps accepted bytes")
    let preCancelledExists = try await storage.exists(path: preCancelledPath)
    try require(!preCancelledExists, "Cancelled pre-journal file must remain absent after worker execution")
    for (label, code) in [("space", POSIXErrorCode.ENOSPC), ("permissions", POSIXErrorCode.EACCES)] {
        let name = "before-journal-" + label + ".bin"
        let destination = try app.resolveFileDestination(name: name, parentId: a.id, rootStoragePath: physical.path)
        service.journalFaultInjector = { point in if point == .createAcceptanceBeforeJournal { throw POSIXError(code) } }
        var failedPrecisely = false
        do { _ = try accept(name, under: a.id) }
        catch let fault as POSIXError { failedPrecisely = fault.code == code }
        service.journalFaultInjector = nil
        try require(failedPrecisely && (try db.getFile(id: destination.fileId)) == nil
                    && (try queue.pendingCreateAcceptance(forObjectId: destination.fileId)) == nil
                    && (try queue.itemsForFilePersistent(fileId: destination.fileId)).isEmpty
                    && (try Data(contentsOf: payload)) == acceptedData && !storage.uploadReceipts.contains(destination.remotePath),
                    "Typed failure before first journal write must not invent acceptance or lose caller bytes")
    }
    let localFailures: [(String, POSIXErrorCode, SyncService.JournalFaultPoint)] = [
        ("disk-full", .ENOSPC, .createAcceptanceJournaled),
        ("permission-denied", .EACCES, .createAcceptancePayloadPublished),
    ]
    for (label, code, barrier) in localFailures {
        let name = "fixture-" + label + ".bin"
        let destination = try app.resolveFileDestination(name: name, parentId: a.id, rootStoragePath: physical.path)
        service.journalFaultInjector = { point in if point == barrier { throw POSIXError(code) } }
        var typedFailure = false
        do { _ = try accept(name, under: a.id) }
        catch let fault as POSIXError { typedFailure = fault.code == code }
        service.journalFaultInjector = nil
        let pending = try queue.pendingCreateAcceptance(forObjectId: destination.fileId)
        try require(typedFailure && pending != nil && (try Data(contentsOf: payload)) == acceptedData
                    && !storage.uploadReceipts.contains(destination.remotePath),
                    "Typed local fault must neither report completed acceptance nor discard accepted source bytes")
        if barrier == .createAcceptancePayloadPublished, let pending {
            try require(try Data(contentsOf: URL(fileURLWithPath: pending.payloadPath)) == acceptedData,
                        "Permission failure after staging preserves the exact published payload")
        }
        _ = await service.processQueueAsync()
        try await assertCleartext(at: destination.remotePath, acceptedData, "Typed local fault recovery must deliver exact bytes")
        try require(storage.uploadReceipts.filter { $0 == destination.remotePath }.count == 1
                    && (try queue.itemsForFilePersistent(fileId: destination.fileId)).isEmpty,
                    "Typed local fault recovers to one successful remote PUT and no duplicate legacy row")
    }
    print("LEGACY LOCAL FAULT PASS cancellation before/after admission, injected ENOSPC/EACCES, original and accepted bytes preserved")
    let collisionName = "Café.txt"
    let collisionOriginal = try accept(collisionName, under: a.id)
    let collisionStable = try db.stableItemIdentifier(for: collisionOriginal)
    let collisionPath = try remote(collisionName, a.id)
    for equivalent in ["CAFÉ.TXT", "Cafe\u{0301}.txt"] {
        var rejected = false
        do { _ = try accept(equivalent, under: a.id) }
        catch let error as StorageError { rejected = error.statusCode == 409 }
        try require(rejected, "Case or canonical Unicode-equivalent sibling must be rejected before acceptance")
    }
    _ = await service.processQueueAsync()
    try require((try db.stableItemIdentifier(for: collisionOriginal)) == collisionStable
                && storage.uploadReceipts.filter { $0 == collisionPath }.count == 1,
                "Equivalent names must not replace or upload over the original")
    try await assertCleartext(at: collisionPath, acceptedData, "Equivalent names retain original content")
    // A second client that does not honor local admission wins the
    // conditional create race. Verify actual backend bytes, not a fake 412.
    let remoteWinnerName = "external-create-conflict.bin"
    let localLoser = try accept(remoteWinnerName, under: a.id)
    let loserQueue = try queue.itemsForFilePersistent(fileId: localLoser)
    guard let stagedLoser = loserQueue.first,
          case .encryptedUpload(_,_,_,let loserPayload,_) = stagedLoser.operation else {
        throw VFSMutationFailure.assertion("Missing immutable payload for local conflict candidate")
    }
    let externalInput = root.appendingPathComponent("external-winner-plaintext")
    let externalBytes = Data("other client already owns this name".utf8)
    try externalBytes.write(to: externalInput)
    let independentFormat = CryptomatorFormat(masterkey: key, storageClient: storage.backend, basePath: physical.path)
    let firstWriter = try await independentFormat.uploadFile(localURL: externalInput, name: remoteWinnerName,
        parentDirId: independentFormat.dirIdData(from: a.id), mode: .createIfAbsent)
    let externalPath = try remote(remoteWinnerName, a.id)
    let externalCiphertext = try Data(contentsOf: URL(fileURLWithPath: externalPath))
    _ = await service.processQueueAsync()
    try await assertCleartext(at: externalPath, externalBytes, "Original remote winner survives actual conditional create conflict")
    let actualETag = try await storage.currentResource(path: externalPath)?.etag
    try require(firstWriter.etag == actualETag
                && (try Data(contentsOf: URL(fileURLWithPath: externalPath))) == externalCiphertext
                && !storage.uploadReceipts.contains(externalPath),
                "The legacy worker must never overwrite the concurrent backend winner")
    if FileManager.default.fileExists(atPath: loserPayload) {
        try require((try Data(contentsOf: URL(fileURLWithPath: loserPayload))) == acceptedData,
                    "If conflict remains pending, preserve exact original local payload")
    } else {
        let alternatives = try db.listChildren(parentId: a.id).filter {
            $0.name != remoteWinnerName && $0.name.hasPrefix("external-create-conflict")
        }
        var recoveredBytes = false
        for fork in alternatives {
            if let remote = fork.remotePath, try await storage.exists(path: remote) {
                let file = root.appendingPathComponent("verified-conflict-fork-" + UUID().uuidString)
                _ = try await format.downloadFile(remotePath: remote, to: file, expectedETag: nil)
                if try Data(contentsOf: file) == acceptedData { recoveredBytes = true }
            }
        }
        try require(recoveredBytes, "A reaped losing upload must have a separately confirmed conflict copy")
    }
    print("LEGACY COLLISION PASS case and Unicode canonical equivalents rejected; original stable owner and decrypted bytes retained; actual competing conditional write cannot overwrite")
    let neverAccepted = try remote("never-accepted.bin", a.id)
    let neverWritten = try await storage.exists(path: neverAccepted)
    try require(!neverWritten, "A local source not admitted into CloudDrive must not appear remotely")
    let cancelled = try accept("cancel-unclaimed.bin", under: a.id)
    let cancelledPath = try remote("cancel-unclaimed.bin", a.id)
    let cancelledBefore = try queue.itemsForFilePersistent(fileId: cancelled)
    try require(cancelledBefore.count == 1 && cancelledBefore.first?.startedAt == nil,
                "Create→delete control starts at accepted but unclaimed")
    try await app.delete(itemId: cancelled)
    _ = await service.processQueueAsync()
    let cancelledExists = try await storage.exists(path: cancelledPath)
    try require(!cancelledExists && !storage.uploadReceipts.contains(cancelledPath),
                "Unclaimed create→delete must not upload deleted content")
    let renameSource = try accept("rename-unclaimed.bin", under: a.id)
    let renameStable = try db.stableItemIdentifier(for: renameSource)
    let renameOld = try remote("rename-unclaimed.bin", a.id)
    let rename = try await app.moveItem(itemId: renameSource, newParentId: b.id, newName: "renamed-before-upload.bin")
    let renamedPath = try remote("renamed-before-upload.bin", b.id)
    _ = await service.processQueueAsync()
    let oldExists = try await storage.exists(path: renameOld)
    try require(!oldExists && (try db.stableItemIdentifier(for: rename.id)) == renameStable,
                "Unclaimed rename/move must preserve stable identity and keep old path absent")
    try await assertCleartext(at: renamedPath, acceptedData, "Relocated unclaimed upload must deliver its original payload")
    let excluded = try accept("local-only.nosync", under: a.id, excluded: true)
    let excludedPath = try remote("local-only.nosync", a.id)
    _ = await service.processQueueAsync()
    let excludedExists = try await storage.exists(path: excludedPath)
    try require(!excludedExists && (try sync.getMetadataPersistent(fileId: excluded))?.syncStatus == .localOnly
                && (try queue.itemsForFilePersistent(fileId: excluded)).isEmpty,
                "Excluded durable file must stay local, with zero pending remote work")
    let clean = try accept("clean-replace.bin", under: a.id)
    let cleanStable = try db.stableItemIdentifier(for: clean)
    let cleanPath = try remote("clean-replace.bin", a.id)
    _ = await service.processQueueAsync()
    try await assertCleartext(at: cleanPath, acceptedData, "Confirmed clean original")
    guard let cleanOriginal = try sync.getMetadataPersistent(fileId: clean), let cleanTag = cleanOriginal.etag else {
        throw VFSMutationFailure.assertion("Clean replacement fixture must have a confirmed revision")
    }
    try require((try queue.itemsForFilePersistent(fileId: clean)).isEmpty, "Clean remote item must not be queued")
    var cloudOnly = cleanOriginal
    cloudOnly.syncStatus = .cloudOnly
    cloudOnly.localPath = nil
    try sync.updateMetadataPersistent(cloudOnly)
    let downloaded = root.appendingPathComponent("cloud-only-hydrated")
    try await app.downloadFile(fileId: clean, to: downloaded, expectedETag: cleanTag)
    try require(try Data(contentsOf: downloaded) == acceptedData, "Hydration must deliver remote bytes")
    try cache.cacheFile(fileId: clean, from: downloaded, confirmedETag: cleanTag)
    var hydrated = cleanOriginal
    hydrated.localPath = cache.localPath(for: clean).path
    hydrated.syncStatus = .synced
    try sync.updateMetadataPersistent(hydrated)
    try stageFixtureReplacement((clean,cleanStable), name: "clean-replace.bin", parent: a.id, with: "clean replacement",
        app: app, db: db, sync: sync, vaultRoot: vaultRoot, physicalRoot: physical.path)
    _ = await service.processQueueAsync()
    try await assertCleartext(at: cleanPath, Data("clean replacement".utf8), "Clean replace at confirmed revision")
    let moved = try await app.moveItem(itemId: clean, newParentId: b.id, newName: "clean-moved.bin")
    let movedPath = try remote("clean-moved.bin", b.id)
    let oldCleanExists = try await storage.exists(path: cleanPath)
    try require(!oldCleanExists && (try db.stableItemIdentifier(for: moved.id)) == cleanStable,
                "Confirmed clean MOVE must retain its stable ID and remove the old path")
    try await assertCleartext(at: movedPath, Data("clean replacement".utf8), "Confirmed clean move preserves edited bytes")
    if FileSlotTimelineFeature.isEnabled {
        try require(try service.fileOwnerPredecessor(objectId: moved.id, stableId: cleanStable, canonicalPath: movedPath) != nil,
                    "Confirmed ordinary MOVE must record the original stable identity for the following timeline delete")
    }
    try await app.delete(itemId: moved.id)
    _ = await service.processQueueAsync()
    let movedExists = try await storage.exists(path: movedPath)
    try require(!movedExists && (try queue.itemsForFilePersistent(fileId: moved.id)).isEmpty,
                "Confirmed clean delete must converge to exact remote absence")
    // Cross-vault Finder-style ordinary transfer: the source presents
    // plaintext; the independently mounted target accepts only those bytes.
    // No server-side cross-vault COPY, move, or source delete is involved.
    let crossing = try accept("shared-name.bin", under: a.id)
    _ = await service.processQueueAsync()
    let crossSourcePath = try remote("shared-name.bin", a.id)
    let crossSourceStable = try db.stableItemIdentifier(for: crossing)
    let handoff = root.appendingPathComponent("isolated-cross-vault-plaintext")
    guard let crossSourceTag = try sync.getMetadataPersistent(fileId: crossing)?.etag else {
        throw VFSMutationFailure.assertion("Cross-vault fixture source requires a confirmed revision")
    }
    try await app.downloadFile(fileId: crossing, to: handoff, expectedETag: crossSourceTag)
    let destinationVault = "cross-vault-target-" + UUID().uuidString
    let destinationVaultRoot = CloudDrivePaths.vaultDirectory(for: destinationVault)
    defer { try? FileManager.default.removeItem(at: destinationVaultRoot) }
    let targetRoot = root.appendingPathComponent("isolated-vault-target")
    let targetPhysical = targetRoot.appendingPathComponent("remote")
    try FileManager.default.createDirectory(at: targetPhysical, withIntermediateDirectories: true)
    let targetDB = VFSDatabase(vaultId: destinationVault, directory: targetRoot.appendingPathComponent("vfs"))
    try targetDB.initialize(vaultId: destinationVault, basePath: targetPhysical.path)
    let targetQueue = OfflineSyncQueue(queueURL: targetRoot.appendingPathComponent("queue.db"))
    let targetService = SyncService(vaultId: destinationVault,
        metadataStore: SyncMetadataStore(metadataURL: targetRoot.appendingPathComponent("metadata.db"), vaultId: destinationVault),
        queue: targetQueue, networkMonitor: MutationRevisionNetwork(), automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let targetSync = SyncManager(service: targetService)
    let targetCache = CacheManager(service: CacheService(storage: CacheDiskStorage(cacheDirectory: targetRoot.appendingPathComponent("files")),
        metadataStore: CacheMetadataStore(metadataURL: targetRoot.appendingPathComponent("cache.db")), notifier: CacheNotificationService(vaultId: destinationVault),
        syncManager: targetSync, maximumCacheSize: 1024 * 1024))
    let targetStorage = LostUploadResponseStorage()
    let targetKey = try VFSEncryption().generateMasterKey().key
    let targetFormat = CryptomatorFormat(masterkey: targetKey, storageClient: targetStorage, basePath: targetPhysical.path)
    let targetProvider = EncryptedVFSProvider(vaultId: destinationVault, cryptomatorFormat: targetFormat, storageClient: targetStorage,
        database: targetDB, syncManager: targetSync, cacheManager: targetCache, operationManager: FileOperationTracker())
    let targetApp = VirtualFileSystem(vaultId: destinationVault)
    targetApp.database = targetDB; targetApp.cryptomatorFormat = targetFormat
    targetApp.storageClient = targetStorage; targetApp.activeProvider = targetProvider; targetApp.isEncryptedVault = true
    targetService.configure(storageClient: targetStorage, vfs: targetApp)
    // Binding an App VFS to a provider from a different vault must reject
    // destructive admission before invoking the caller's validation or
    // consulting a global manager. Both synthetic vaults keep their state.
    guard let crossItem = try provider.getItem(id:crossing) else {
        throw VFSMutationFailure.assertion("Missing exact source for cross-vault delete rejection")
    }
    let mismatchedApp = VirtualFileSystem(vaultId:id)
    mismatchedApp.database=db
    mismatchedApp.cryptomatorFormat=format
    mismatchedApp.storageClient=storage
    mismatchedApp.activeProvider=targetProvider
    mismatchedApp.isEncryptedVault=true
    let sourceQueueBefore = try sync.queue.itemsForFilePersistent(fileId:crossing).map(\.id)
    let wrongQueueBefore = try targetSync.queue.itemsForFilePersistent(fileId:crossing).map(\.id)
    var mismatchedValidated=false
    do {
        _=try mismatchedApp.tryAcceptOverlappingFileDelete(crossItem) { _ in mismatchedValidated=true }
        throw VFSMutationFailure.assertion("Different active provider did not refuse file delete admission")
    } catch VFSError.vaultLocked {}
    try require(!mismatchedValidated && (try !db.isHiddenFileOwner(crossing))
                && (try sync.queue.itemsForFilePersistent(fileId:crossing).map(\.id))==sourceQueueBefore
                && (try targetSync.queue.itemsForFilePersistent(fileId:crossing).map(\.id))==wrongQueueBefore,
                "Wrong vault admission touched a queue, visible owner, or validation callback")
    print("LEGACY FILE DELETE AUTHORITY PASS mismatched active provider refused before any vault mutation")
    let visibleTarget = try await targetProvider.createDirectory(name: "public", parentId: "ROOT")
    let ignoredTarget = try await targetProvider.createDirectory(name: "private", parentId: "ROOT")
    for directory in [visibleTarget, ignoredTarget] {
        try targetSync.updateMetadataPersistent(FileMetadata(fileId: directory.id, name: directory.name, parentId: "ROOT",
            isDirectory: true, syncStatus: .synced, remotePath: directory.remotePath))
    }
    IgnoreRuleEngine.shared.setUserExcluded(vaultId: destinationVault, path: "private", isExcluded: true)
    defer { IgnoreRuleEngine.shared.setUserExcluded(vaultId: destinationVault, path: "private", isExcluded: false) }
    func importSelectedFile(into targetParent: VirtualFileItem) throws -> CreatedFileAcceptance {
        let name = "shared-name.bin"
        let destination = try targetApp.resolveFileDestination(name: name, parentId: targetParent.id, rootStoragePath: targetPhysical.path)
        let clearPath = targetParent.name + "/" + name
        let excluded = IgnoreRuleEngine.shared.isUserExcluded(vaultId: destinationVault, path: clearPath)
        return try targetApp.withNamespaceCreateAcceptance(parentId: targetParent.id, name: name, isDirectory: false) {
            try targetSync.withJournalCommit {
                let targetID = try targetDB.selectFileCreateKey(canonicalId: destination.fileId, parentId: targetParent.id,
                    name: name, remotePath: destination.remotePath)
                return try targetSync.acceptCreatedFile(payloadURL: handoff, objectId: targetID, parentId: targetParent.id,
                    name: name, remotePath: destination.remotePath, size: Int64(acceptedData.count), acceptedModifiedAt: Date(), isExcluded: excluded)
            }
        }
    }
    let targetCopy = try importSelectedFile(into: visibleTarget)
    let localCopy = try importSelectedFile(into: ignoredTarget)
    guard let newRemotePath = targetCopy.metadata.remotePath, let excludedRemotePath = localCopy.metadata.remotePath else {
        throw VFSMutationFailure.assertion("Cross-vault fixture target path absent")
    }
    _ = await targetService.processQueueAsync()
    let targetOutput = targetRoot.appendingPathComponent("decrypted-target")
    _ = try await targetFormat.downloadFile(remotePath: newRemotePath, to: targetOutput, expectedETag: nil)
    let wrongKeyOutput = targetRoot.appendingPathComponent("must-not-decrypt-under-source-key")
    let wrongKeyReader = CryptomatorFormat(masterkey: key, storageClient: targetStorage, basePath: targetPhysical.path)
    var wrongKeyRejected = false
    do { _ = try await wrongKeyReader.downloadFile(remotePath: newRemotePath, to: wrongKeyOutput, expectedETag: nil) }
    catch { wrongKeyRejected = true }
    let targetExcludedExists = try await targetStorage.exists(path: excludedRemotePath)
    try require((try Data(contentsOf: targetOutput)) == acceptedData && wrongKeyRejected
                && !FileManager.default.fileExists(atPath: wrongKeyOutput.path)
                && (try Data(contentsOf: URL(fileURLWithPath: newRemotePath))) != (try Data(contentsOf: URL(fileURLWithPath: crossSourcePath)))
                && targetCopy.sourceStableId != crossSourceStable,
                "Cross-vault copy must re-encrypt under destination key with independent identity and exact plaintext")
    try require(!targetExcludedExists && localCopy.metadata.syncStatus == .localOnly
                && (try targetQueue.itemsForFilePersistent(fileId: localCopy.metadata.fileId)).isEmpty,
                "An ignored destination must not inherit the source's synchronization policy")
    try await assertCleartext(at: crossSourcePath, acceptedData, "Cross-vault transfer must not remove or change source")
    print("LEGACY CROSS-VAULT PASS same-name hydrated transfer, target re-encryption/key isolation, destination ignore, source intact")
    print("LEGACY ORDINARY PASS not admitted, unclaimed create→delete, unclaimed rename/move, excluded local-only, cloud-only hydration + clean replace/move/delete")
    if FileSlotTimelineFeature.isEnabled {
        try await runActualDirectoryAcceptanceRegression(app: app, provider: provider, database: db, sync: sync, service: service,
            storage: storage, format: format, physicalRoot: physical.path, fixtureRoot: root, preserveParent: a.id) { item, validate in
            try await app.tryAcceptSettledDirectoryDeletion(item, recursive: true, validate: validate)
        }
        try await runActualPendingDirectoryAcceptanceRegression(app:app,provider:provider,database:db,sync:sync,
            service:service,storage:storage,format:format,physicalRoot:physical.path,fixtureRoot:root,preserveParent:a.id) { path, hook in
            storage.dispatchHookPath=path
            storage.atDispatchedUpload=hook
        }
        if ProcessInfo.processInfo.environment["CLOUDDRIVE_TEST_DIRECTORY_EXCLUDED_OWNER"] == "1" {
            try await runActualDirectoryExcludedOwnerRegression(app:app,provider:provider,database:db,sync:sync,service:service,
                storage:storage,format:format,physicalRoot:physical.path,fixtureRoot:root,origin:a.id,destination:b.id,
                observeDispatchedPut:{ path,hook in storage.dispatchHookPath=path;storage.atDispatchedUpload=hook }) { item,bytes in
                let owner=try db.stableItemIdentifier(for:item.id)
                try stageFixtureReplacement((item.id,owner),name:item.name,parent:item.parentId,with:String(decoding:bytes,as:UTF8.self),app:app,db:db,
                    sync:sync,vaultRoot:vaultRoot,physicalRoot:physical.path)
            }
        }
        if DirectoryMoveFeature.isEnabled {
            try await runActualDirectoryMoveRegression(app:app,provider:provider,database:db,sync:sync,service:service,
                storage:storage,format:format,physicalRoot:physical.path,fixtureRoot:root,origin:a.id,destination:b.id,
                observeDispatchedPut:{ path,hook in storage.dispatchHookPath=path;storage.atDispatchedUpload=hook },
                omitMoveReceiptForPath:{path in storage.omitMoveRevisionForSource=path}) { item, _, bytes in
                let owner=try db.stableItemIdentifier(for:item.id)
                try stageFixtureReplacement((item.id,owner),name:item.name,parent:item.parentId,with:bytes,app:app,db:db,
                    sync:sync,vaultRoot:vaultRoot,physicalRoot:physical.path)
            }
            if ProcessInfo.processInfo.environment["CLOUDDRIVE_TEST_DIRECTORY_MOVE_DELTA"] == "1" {
                try await runActualDirectoryMoveDeltaRegression(app:app,provider:provider,database:db,sync:sync,service:service,
                    storage:storage,format:format,physicalRoot:physical.path,fixtureRoot:root,origin:a.id,destination:b.id)
            }
        }
    }
    if FileSlotTimelineFeature.isEnabled {
        let name = "slot-repeated.bin"
        let path = try app.resolveFileDestination(name: name, parentId: a.id, rootStoragePath: physical.path).remotePath
        func acceptNamed(_ bytes: String) throws -> (String, String) {
            let incoming = root.appendingPathComponent(UUID().uuidString)
            try Data(bytes.utf8).write(to: incoming)
            let owner = try accept(name, under: a.id, source: incoming)
            return (owner, try db.stableItemIdentifier(for: owner))
        }
        func removeOwner(_ owner: (String, String)) throws {
            _ = try app.withNamespaceCreateAcceptance(parentId: a.id, name: name, isDirectory: false) {
                try sync.acceptQueuedFileDeletion(objectId: owner.0, stableId: owner.1, parentId: a.id,
                    name: name, canonicalRemotePath: path, baseETag: nil)
            }
            try require(try db.isHiddenFileDeletion(objectId: owner.0, stableId: owner.1),
                        "Local delete hides only the exact accepted owner")
        }
        var slotRemotePlaintexts: [Data] = []
        let verifier = CryptomatorFormat(masterkey: key, storageClient: storage.backend, basePath: physical.path)
        storage.afterCommittedUpload = { remote in
            guard remote == path else { return }
            let snapshot = root.appendingPathComponent("committed-slot-" + UUID().uuidString)
            _ = try await verifier.downloadFile(remotePath: remote, to: snapshot, expectedETag: nil)
            slotRemotePlaintexts.append(try Data(contentsOf: snapshot))
        }
        defer { storage.afterCommittedUpload = nil }
        let first = try acceptNamed("first A")
        var second: (String, String)?
        var third: (String, String)?
        let independent = try accept("separate-D.bin", under: b.id)
        try require((try queue.itemsForFilePersistent(fileId: first.0)).first?.startedAt == nil,
                    "A begins queued and unclaimed")
        storage.faultPath = path
        storage.atDispatchedUpload = {
            guard let claimed = try queue.itemsForFilePersistent(fileId: first.0).first, claimed.startedAt != nil else {
                throw VFSMutationFailure.assertion("A must already be claimed before user mutations")
            }
            try stageFixtureReplacement(first, name: name, parent: a.id, with: "A edited while PUT was claimed",
                app: app, db: db, sync: sync, vaultRoot: vaultRoot, physicalRoot: physical.path)
            try removeOwner(first)
            let acceptedSecond = try acceptNamed("second B")
            second = acceptedSecond
            try stageFixtureReplacement(acceptedSecond, name: name, parent: a.id, with: "B replaced immutable content",
                app: app, db: db, sync: sync, vaultRoot: vaultRoot, physicalRoot: physical.path)
            try removeOwner(acceptedSecond)
            let acceptedThird = try acceptNamed("last C")
            third = acceptedThird
            try require(Set([first.0, acceptedSecond.0, acceptedThird.0]).count == 3
                        && Set([first.1, acceptedSecond.1, acceptedThird.1]).count == 3,
                        "A/B/C require distinct local and stable identities at one remote slot")
            try require((try db.listChildren(parentId: a.id)).filter { $0.name == name }.map(\.id) == [acceptedThird.0],
                        "Only C may be visible while A is dispatched")
        }
        _ = await service.processQueueAsync()
        guard let second, let third else { throw VFSMutationFailure.assertion("Did not execute the dispatched PUT hook") }
        try require(storage.uploadReceipts.filter { $0 == path }.count == 1,
                    "A actually committed once; no successor may dispatch without proof")
        try require((try queue.itemsForFilePersistent(fileId: independent)).isEmpty
                    && !(try queue.itemsForFilePersistent(fileId: third.0)).isEmpty,
                    "Unknown A must not block independent D nor promote C")
        let independentPath = try remote("separate-D.bin", b.id)
        try await assertCleartext(at: independentPath, acceptedData, "D must be usable remotely before A outcome is known")
        let committedA = root.appendingPathComponent("committed-but-no-reply-A")
        let backendFormat = CryptomatorFormat(masterkey: key, storageClient: storage.backend, basePath: physical.path)
        _ = try await backendFormat.downloadFile(remotePath: path, to: committedA, expectedETag: nil)
        try require((try Data(contentsOf: committedA)) == Data("first A".utf8),
                    "Remote inspection before reopen must decrypt A even though worker never got the receipt")

        try require(slotRemotePlaintexts == [Data("first A".utf8)], "First process only committed A at this slot")
        let manifestURL = root.appendingPathComponent("cold-resume-fixture.json")
        let resume = LegacySlotColdResume(id: id, path: path, owners: [first.0, second.0, third.0],
                                          finalStable: third.1, sourceParent: a.id, destinationParent: b.id, fixtureKey: generatedKey.raw)
        let encoded = try JSONEncoder().encode(resume)
        try require(FileManager.default.createFile(atPath: manifestURL.path, contents: encoded,
                                                  attributes: [.posixPermissions: 0o600]), "Could not write cold restart fixture")
        defer { try? FileManager.default.removeItem(at: manifestURL) }
        let child = Process()
        child.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        child.arguments = ["--legacy-slot-cold-resume", manifestURL.path]
        child.standardOutput = FileHandle.standardOutput
        child.standardError = FileHandle.standardError
        try child.run()
        child.waitUntilExit()
        try require(child.terminationStatus == 0, "Independent cold-restart runner must verify and drain the persisted timeline")
        print("LEGACY SLOT PASS separate process, claimed PUT response lost, pinned proof recovery, independent D, ordered immutable A/B replacements, decrypted final C")
    }
}

private struct LegacySlotColdResume: Codable {
    var id: String
    var path: String
    var owners: [String]
    var finalStable: String
    var sourceParent: String
    var destinationParent: String
    var fixtureKey: Data
}

/// Runs in a different process, not a second service sharing process caches.
func runLegacySlotColdResumeFixture(manifestURL: URL) async throws {
    func require(_ value: Bool, _ message: String) throws {
        if !value { throw VFSMutationFailure.assertion(message) }
    }
    let root = manifestURL.deletingLastPathComponent()
    let canonicalRoot = try fixturePOSIXCanonicalURL(root)
    let temporaryRoot = try fixturePOSIXCanonicalURL(FileManager.default.temporaryDirectory).path
    try require(FileSlotTimelineFeature.isEnabled && ProcessInfo.processInfo.environment["CLOUDDRIVE_TEST_SHARED_DIRECTORY"] != nil
                && canonicalRoot.path.hasPrefix(temporaryRoot + "/vfs-mutation-")
                && manifestURL.lastPathComponent == "cold-resume-fixture.json", "Only isolated fixture restart is permitted")
    let manifest = try JSONDecoder().decode(LegacySlotColdResume.self, from: Data(contentsOf: manifestURL))
    try require(manifest.id.hasPrefix("namespace-worker-") && manifest.owners.count == 3
                && manifest.path.hasPrefix(root.path + "/remote-fixture/"), "Invalid synthetic fixture manifest")
    let id = manifest.id, path = manifest.path
    let physical = root.appendingPathComponent("remote-fixture")
    let key = try VFSEncryption().recoverMasterKey(rawKey: manifest.fixtureKey)
    let storage = LostUploadResponseStorage()
    var slotRemotePlaintexts = [Data]()
    let verifier = CryptomatorFormat(masterkey: key, storageClient: storage.backend, basePath: physical.path)
    storage.afterCommittedUpload = { remote in
        guard remote == path else { return }
        let snapshot = root.appendingPathComponent("replayed-slot-" + UUID().uuidString)
        _ = try await verifier.downloadFile(remotePath: remote, to: snapshot, expectedETag: nil)
        slotRemotePlaintexts.append(try Data(contentsOf: snapshot))
    }
    let reopenedDB = VFSDatabase(vaultId: id, directory: root.appendingPathComponent("vfs"))
    try reopenedDB.initialize(vaultId: id, basePath: physical.path)
    let reopenedQueue = OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.db"))
    let reopenedService = SyncService(vaultId: id, metadataStore: SyncMetadataStore(
        metadataURL: root.appendingPathComponent("metadata.db"), vaultId: id),
        queue: reopenedQueue, networkMonitor: MutationRevisionNetwork(),
        automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let reopenedSync = SyncManager(service: reopenedService)
    let reopenedCache = CacheManager(service: CacheService(storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("files")),
        metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("cache.db")), notifier: CacheNotificationService(vaultId: id),
        syncManager: reopenedSync, maximumCacheSize: 1024 * 1024))
    let reopenedFormat = CryptomatorFormat(masterkey: key, storageClient: storage, basePath: physical.path)
    let reopenedProvider = EncryptedVFSProvider(vaultId: id, cryptomatorFormat: reopenedFormat, storageClient: storage,
        database: reopenedDB, syncManager: reopenedSync, cacheManager: reopenedCache, operationManager: FileOperationTracker())
    let reopenedApp = VirtualFileSystem(vaultId: id)
    reopenedApp.database = reopenedDB; reopenedApp.cryptomatorFormat = reopenedFormat
    reopenedApp.storageClient = storage; reopenedApp.activeProvider = reopenedProvider; reopenedApp.isEncryptedVault = true
    reopenedService.configure(storageClient: storage, vfs: reopenedApp)
    guard let reopenedClaim = try reopenedQueue.itemsForFilePersistent(fileId: manifest.owners[0]).first(where: { $0.startedAt != nil }) else {
        throw VFSMutationFailure.assertion("Reopen must retain exact claimed A")
    }
    let acceptedSnapshot = try reopenedService.acceptedUploadSnapshot(for: reopenedClaim)
    storage.omitDeliveredRevisionForPath = path
    _ = await reopenedService.processQueueAsync()
    let stillClaimed = try reopenedQueue.itemsForFilePersistent(fileId: manifest.owners[0]).first(where: { $0.id == reopenedClaim.id })
    try require(stillClaimed?.startedAt == reopenedClaim.startedAt
                && stillClaimed?.sourceStableId == reopenedClaim.sourceStableId
                && storage.uploadReceipts.filter { $0 == path }.isEmpty,
                "Unversioned delivery must not confirm A, dispatch a successor, or send a second PUT")
    storage.omitDeliveredRevisionForPath = nil
    storage.mismatchedDeliveredRevisionForPath = path
    _ = await reopenedService.processQueueAsync()
    let mismatchClaim = try reopenedQueue.itemsForFilePersistent(fileId: manifest.owners[0]).first(where: { $0.id == reopenedClaim.id })
    try require(mismatchClaim?.startedAt == reopenedClaim.startedAt
                && mismatchClaim?.sourceStableId == reopenedClaim.sourceStableId
                && storage.uploadReceipts.filter { $0 == path }.isEmpty,
                "Mismatched delivery revision must not accept even identical bytes or replay PUT")
    storage.mismatchedDeliveredRevisionForPath = nil
    let localProof = try await reopenedService.proveAcceptedUpload(operation: reopenedClaim.operation, snapshot: acceptedSnapshot,
        payloadHash: nil, hashRequired: false)
    try require(localProof?.etag != nil, "Fixture must deliver a revision-pinned full-byte proof of committed A")
    _ = await reopenedService.processQueueAsync()
    for owner in manifest.owners {
        let remaining = try reopenedQueue.itemsForFilePersistent(fileId: owner)
        try require(remaining.isEmpty,
                    "Reopened legacy consumer must durably converge each slot owner; pending=\(remaining.map { "\($0.operation):\($0.lastError ?? "none")" })")
    }
    let final = root.appendingPathComponent("slot-final")
    _ = try await reopenedFormat.downloadFile(remotePath: path, to: final, expectedETag: nil)
    try require((try Data(contentsOf: final)) == Data("last C".utf8)
                && (try reopenedDB.stableItemIdentifier(for: manifest.owners[2])) == manifest.finalStable,
                "Final remote bytes and visible stable owner must be C, not an earlier reply")
    try require(storage.uploadReceipts.filter { $0 == path }.count == 4
                && slotRemotePlaintexts == ["A edited while PUT was claimed", "second B", "B replaced immutable content", "last C"].map { Data($0.utf8) },
                "Accepted payload generations must be uploaded exactly once in order; A must not be replayed")
    print("LEGACY SLOT CHILD PASS missing delivery revision retains A, then strong proof admits successor payloads without replay A")

    // Move and modify the current managed owner before the MOVE worker can
    // claim it. The remote source must remain committed until replay.
    let idC = manifest.owners[2]
    let movedName = "managed-move-and-modify.bin"
    let moved = try await reopenedApp.moveItem(itemId: idC, newParentId: manifest.destinationParent, newName: movedName)
    let movedPath = try reopenedApp.resolveFileDestination(name: movedName, parentId: manifest.destinationParent,
                                                          rootStoragePath: physical.path).remotePath
    let originalStillExists = try await storage.exists(path: path)
    let targetPremature = try await storage.exists(path: movedPath)
    try require(moved.id == idC && moved.syncStatus == .pendingMove && originalStillExists && !targetPremature,
                "Accepted managed MOVE must preserve identity without claiming remote completion")
    try stageFixtureReplacement((idC,manifest.finalStable), name: movedName, parent: manifest.destinationParent,
        with: "C changed after pending move", app: reopenedApp, db: reopenedDB, sync: reopenedSync,
        vaultRoot: CloudDrivePaths.vaultDirectory(for: id), physicalRoot: physical.path)
    _ = await reopenedService.processQueueAsync()
    let originalAfterMove = try await storage.exists(path: path)
    let afterMoved = root.appendingPathComponent("verified-after-managed-move")
    _ = try await reopenedFormat.downloadFile(remotePath: movedPath, to: afterMoved, expectedETag: nil)
    try require(!originalAfterMove && (try Data(contentsOf: afterMoved)) == Data("C changed after pending move".utf8)
                && (try reopenedDB.stableItemIdentifier(for: idC)) == manifest.finalStable
                && (try reopenedQueue.itemsForFilePersistent(fileId: idC)).isEmpty,
                "Managed MOVE→modify must publish exact destination bytes/stable identity and remove source")
    let nextName = "managed-move-and-delete.bin"
    let next = try await reopenedApp.moveItem(itemId: idC, newParentId: manifest.sourceParent, newName: nextName)
    let nextPath = try reopenedApp.resolveFileDestination(name: nextName, parentId: manifest.sourceParent,
                                                         rootStoragePath: physical.path).remotePath
    try reopenedApp.withNamespaceCreateAcceptance(parentId: manifest.sourceParent, name: nextName, isDirectory: false) {
        _ = try reopenedSync.acceptQueuedFileDeletion(objectId: next.id, stableId: manifest.finalStable,
            parentId: manifest.sourceParent, name: nextName, canonicalRemotePath: nextPath, baseETag: next.etag)
    }
    try require(try reopenedDB.isHiddenFileDeletion(objectId: next.id, stableId: manifest.finalStable),
                "Delete following a queued managed MOVE must be durably accepted before dispatch")
    _ = await reopenedService.processQueueAsync()
    let oldGone = try await storage.exists(path: movedPath) == false
    let newGone = try await storage.exists(path: nextPath) == false
    try require(oldGone && newGone && (try reopenedQueue.itemsForFilePersistent(fileId: idC)).isEmpty,
                "Managed MOVE→delete must confirm exact source and destination absence")
    print("LEGACY SLOT CHILD PASS managed MOVE→modify (stable ID + decrypted bytes) then MOVE→delete (both paths absent)")

    // Long-name admission through the same app entry point Finder uses, with
    // an actual legacy worker and on-disk encrypted fixture. New ordinary
    // canonical IDs are enrolled only after the MOVE journal has accepted.
    let vaultRoot=CloudDrivePaths.vaultDirectory(for:id)
    func createLongCase(_ name:String,_ parent:String,_ contents:String)throws->(String,String,ManagedFileMoveLayout) {
        let layout=try reopenedFormat.managedFileMoveLayout(name:name,parentId:parent)
        let input=root.appendingPathComponent("long-case-"+UUID().uuidString)
        let bytes=Data(contents.utf8);try bytes.write(to:input)
        let accepted=try reopenedApp.withNamespaceCreateAcceptance(parentId:parent,name:name,isDirectory:false) {
            try reopenedSync.withJournalCommit {
                let owner=try reopenedDB.selectFileCreateKey(canonicalId:layout.canonicalId,parentId:parent,name:name,remotePath:layout.contentPath)
                return try reopenedSync.acceptCreatedFile(payloadURL:input,objectId:owner,parentId:parent,name:name,remotePath:layout.contentPath,size:Int64(bytes.count),acceptedModifiedAt:Date(),isExcluded:false)
            }
        }
        let owner=accepted.metadata.fileId
        try require(owner==layout.canonicalId && (try !reopenedDB.isManagedFileOwner(owner)), "Initial long MOVE test must start from classic canonical owner")
        return(owner,try reopenedDB.stableItemIdentifier(for:owner),layout)
    }
    func assertGone(_ layout:ManagedFileMoveLayout)async throws {
        try require(try await !storage.exists(path:layout.contentPath), "Old long MOVE contents still exist")
        if let wrapper=layout.wrapperPath { try require(try await !storage.exists(path:wrapper), "Old shortened wrapper/name not cleaned") }
    }
    func assertLongBytes(_ owner:(String,String,ManagedFileMoveLayout),_ layout:ManagedFileMoveLayout,_ cleartext:String)async throws {
        guard let tag=try await storage.currentResource(path:layout.contentPath)?.etag,
              let snapshot=try reopenedApp.getItem(id:owner.0) else {throw VFSMutationFailure.assertion("Long MOVE target receipt missing")}
        let out=root.appendingPathComponent("long-confirmed-"+UUID().uuidString)
        _ = try await verifier.downloadFile(remotePath:layout.contentPath,to:out,expectedETag:tag)
        try require(try Data(contentsOf:out)==Data(cleartext.utf8) && snapshot.remotePath==layout.contentPath &&
                    snapshot.name==layout.name && snapshot.parentId==layout.parentId &&
                    (try reopenedDB.stableItemIdentifier(for:owner.0))==owner.1 &&
                    (try reopenedQueue.itemsForFilePersistent(fileId:owner.0)).isEmpty,
                    "Legacy long MOVE did not converge to exact stable owner/item/data")
        if let namePath=layout.namePath, let expected=layout.expectedNameBytes {
            try require(try Data(contentsOf:URL(fileURLWithPath:namePath))==expected, "Shortened target sidecar differs")
        }
        let listed=try reopenedDB.listChildren(parentId:layout.parentId)
        try require(listed.filter{$0.name==layout.name}.count==1 && listed.contains{$0.id==owner.0 && $0.remotePath==layout.contentPath}, "Long MOVE duplicate or missing visible owner")
    }
    let firstLong=String(repeating:"甲",count:80)+".bin"
    let secondLong=String(repeating:"乙",count:80)+".bin"
    let thirdLong=String(repeating:"丙",count:80)+".bin"
    let fourthLong=String(repeating:"丁",count:80)+".bin"
    let initial=try createLongCase("admitted-before-long-move.bin",manifest.sourceParent,"first queued content")
    let longDestination=try reopenedFormat.managedFileMoveLayout(name:firstLong,parentId:manifest.destinationParent)
    try require(longDestination.wrapperPath != nil,"Fixture target must be shortened")
    let movedLong=try await reopenedApp.moveItem(itemId:initial.0,newParentId:manifest.destinationParent,newName:firstLong)
    let initialAbsent=try await !storage.exists(path:initial.2.contentPath)
    let firstTargetAbsent=try await !storage.exists(path:longDestination.contentPath)
    try require(movedLong.id==initial.0 && movedLong.syncStatus == .pendingMove && initialAbsent && firstTargetAbsent,
                "Short→long unclaimed upload must accept same identity, no premature remote mutation")
    try stageFixtureReplacement((initial.0,initial.1),name:firstLong,parent:manifest.destinationParent,with:"after pending long MOVE",
        app:reopenedApp,db:reopenedDB,sync:reopenedSync,vaultRoot:vaultRoot,physicalRoot:physical.path)
    _ = await reopenedService.processQueueAsync()
    try await assertGone(initial.2)
    try await assertLongBytes(initial,longDestination,"after pending long MOVE")
    print("LEGACY LONG MOVE PASS classic pending short→long→modify (exact predecessor content and stable owner)")

    let longToLong=try reopenedFormat.managedFileMoveLayout(name:secondLong,parentId:manifest.sourceParent)
    let shortAfter=try reopenedFormat.managedFileMoveLayout(name:"long-chain-final-short.bin",parentId:manifest.destinationParent)
    _ = try await reopenedApp.moveItem(itemId:initial.0,newParentId:manifest.sourceParent,newName:secondLong)
    let chained=try await reopenedApp.moveItem(itemId:initial.0,newParentId:manifest.destinationParent,newName:shortAfter.name)
    let longSourceExists=try await storage.exists(path:longDestination.contentPath)
    let intermediateAbsent=try await !storage.exists(path:longToLong.contentPath)
    let shortTargetAbsent=try await !storage.exists(path:shortAfter.contentPath)
    try require(chained.id==initial.0 && chained.syncStatus == .pendingMove && longSourceExists && intermediateAbsent && shortTargetAbsent,
                "Chained pending long→long→short must not claim remote completion")
    _ = await reopenedService.processQueueAsync()
    try await assertGone(longDestination);try await assertGone(longToLong)
    try await assertLongBytes(initial,shortAfter,"after pending long MOVE")
    print("LEGACY LONG MOVE PASS settled long→long followed by pending long→short renames, original stable ID")

    let settled=try createLongCase(thirdLong,manifest.sourceParent,"confirmed original long")
    _ = await reopenedService.processQueueAsync()
    try await assertLongBytes(settled,settled.2,"confirmed original long")
    let movedAgain=try reopenedFormat.managedFileMoveLayout(name:fourthLong,parentId:manifest.destinationParent)
    let queuedDelete=try await reopenedApp.moveItem(itemId:settled.0,newParentId:manifest.destinationParent,newName:fourthLong)
    try reopenedApp.withNamespaceCreateAcceptance(parentId:manifest.destinationParent,name:fourthLong,isDirectory:false) {
        _ = try reopenedSync.acceptQueuedFileDeletion(objectId:queuedDelete.id,stableId:settled.1,
             parentId:manifest.destinationParent,name:fourthLong,canonicalRemotePath:movedAgain.contentPath,baseETag:queuedDelete.etag)
    }
    try require(try reopenedDB.isHiddenFileDeletion(objectId:settled.0,stableId:settled.1),"Pending long MOVE→delete must hide exact owner")
    _ = await reopenedService.processQueueAsync()
    try await assertGone(settled.2);try await assertGone(movedAgain)
    try require(try reopenedQueue.itemsForFilePersistent(fileId:settled.0).isEmpty,"Long MOVE→delete legacy queue did not converge")
    print("LEGACY LONG MOVE PASS classic settled long→long followed by accepted delete, both wrappers absent")

    // Exact target-slot old-owner release, then same owner MOVE→modify and
    // delete. These use the actual legacy consumer and separate disk-backed
    // ciphertext, not a simulated success at the authority table.
    func acceptDelete(_ owner:(String,String,ManagedFileMoveLayout),_ layout:ManagedFileMoveLayout)throws {
        let tag=try reopenedSync.getMetadataPersistent(fileId:owner.0)?.etag
        try reopenedApp.withNamespaceCreateAcceptance(parentId:layout.parentId,name:layout.name,isDirectory:false) {
            _ = try reopenedSync.acceptQueuedFileDeletion(objectId:owner.0,stableId:owner.1,parentId:layout.parentId,name:layout.name,
                canonicalRemotePath:layout.contentPath,baseETag:tag)
        }
    }
    func queuedTargetMove(_ owner:String)throws->SyncQueueItem {
        guard let move=try reopenedQueue.itemsForFilePersistent(fileId:owner).first(where:{if case .move = $0.operation {return true};return false}) else{
            throw VFSMutationFailure.assertion("Missing accepted target-slot MOVE")
        }
        return move
    }
    let oldB=try createLongCase("release-target-B.bin",manifest.destinationParent,"old independently owned B")
    let movingA=try createLongCase("release-source-A.bin",manifest.sourceParent,"original A")
    _ = await reopenedService.processQueueAsync()
    try acceptDelete(oldB,oldB.2)
    let localA=try await reopenedApp.moveItem(itemId:movingA.0,newParentId:oldB.2.parentId,newName:oldB.2.name)
    let targetRow=try queuedTargetMove(movingA.0)
    guard let targetIntent=try reopenedService.acceptedFileMove(item:targetRow),
          let release=targetIntent.targetReleases?.first else{throw VFSMutationFailure.assertion("Hidden target exact release intent not persisted")}
    try require(localA.id==movingA.0 && release.kind=="delete" && release.hiddenOwner?.objectId==oldB.0 &&
                release.stableId==oldB.1 && (try !reopenedService.legacyTimelineCanClaim(targetRow)),
                "A is accepted locally but cannot be claimed before exact B delete")
    try stageFixtureReplacement((movingA.0,movingA.1),name:oldB.2.name,parent:oldB.2.parentId,with:"A changed while B release pending",
        app:reopenedApp,db:reopenedDB,sync:reopenedSync,vaultRoot:vaultRoot,physicalRoot:physical.path)
    let separateD=try createLongCase("release-independent-D.bin",manifest.sourceParent,"independent D")
    _ = await reopenedService.processQueueAsync()
    try await assertGone(movingA.2)
    try await assertLongBytes(movingA,oldB.2,"A changed while B release pending")
    try await assertLongBytes(separateD,separateD.2,"independent D")
    try require((try reopenedDB.getFile(id:oldB.0))==nil,"Retired B must not remove visible A")
    print("LEGACY TARGET MOVE PASS exact B deletion predecessor, applied A MOVE→modify, independent D, stable owner")

    // Move back into a path just vacated by the same local owner, before the
    // first MOVE dispatch. The target slot is empty locally but still occupied
    // remotely, so we require the prior exact MOVE-out graph.
    _ = try await reopenedApp.moveItem(itemId:movingA.0,newParentId:movingA.2.parentId,newName:movingA.2.name)
    _ = try await reopenedApp.moveItem(itemId:movingA.0,newParentId:oldB.2.parentId,newName:oldB.2.name)
    let outgoing=try reopenedQueue.itemsForFilePersistent(fileId:movingA.0).compactMap{try reopenedService.acceptedFileMove(item:$0)}
    try require(outgoing.contains(where:{$0.targetReleases?.contains(where:{$0.kind=="moveOut" && $0.objectId==movingA.0})==true}),
                "Same owner pending MOVE back must persist exact move-out target predecessor")
    _ = await reopenedService.processQueueAsync()
    try await assertGone(movingA.2)
    try await assertLongBytes(movingA,oldB.2,"A changed while B release pending")
    try acceptDelete(movingA,oldB.2)
    _ = await reopenedService.processQueueAsync()
    try await assertGone(oldB.2)
    try require(try reopenedQueue.itemsForFilePersistent(fileId:movingA.0).isEmpty,"MOVE back then DELETE must converge")
    print("LEGACY TARGET MOVE PASS same-owner move-out/move-back chain and final delete")

    // A direct external writer races after B has genuinely released the old
    // target but before A's worker can claim. Hold only A's network source
    // lease; B and independent work are not blocked.
    let outsideB=try createLongCase("external-race-B.bin",manifest.destinationParent,"B before external replacement")
    let outsideA=try createLongCase("external-race-A.bin",manifest.sourceParent,"A preserved on external conflict")
    _ = await reopenedService.processQueueAsync()
    try acceptDelete(outsideB,outsideB.2)
    _ = try await reopenedApp.moveItem(itemId:outsideA.0,newParentId:outsideB.2.parentId,newName:outsideB.2.name)
    let pause=try DirectoryNamespaceMutationLease.acquire(directory:vaultRoot.appendingPathComponent("NamespaceMutationLeases"),sharedDirectories:[],remotePaths:[outsideA.2.contentPath])
    _ = await reopenedService.processQueueAsync()
    pause.release()
    try require((try reopenedQueue.itemsForFilePersistent(fileId:outsideB.0)).isEmpty,"B release must confirm independently of blocked A")
    let externalPlain=root.appendingPathComponent("external-winner-"+UUID().uuidString)
    try Data("outside winner".utf8).write(to:externalPlain)
    _ = try await verifier.uploadFile(localURL:externalPlain,name:outsideB.2.name,parentDirId:verifier.dirIdData(from:outsideB.2.parentId),mode:.createIfAbsent)
    let externalCipher=try Data(contentsOf:URL(fileURLWithPath:outsideB.2.contentPath))
    let sourceCipher=try Data(contentsOf:URL(fileURLWithPath:outsideA.2.contentPath))
    _ = await reopenedService.processQueueAsync()
    try require(try Data(contentsOf:URL(fileURLWithPath:outsideB.2.contentPath))==externalCipher &&
                (try Data(contentsOf:URL(fileURLWithPath:outsideA.2.contentPath)))==sourceCipher &&
                !(try reopenedQueue.itemsForFilePersistent(fileId:outsideA.0)).isEmpty,
                "External winner after exact predecessor release may never be overwritten and source must remain")
    print("LEGACY TARGET MOVE PASS foreign replacement after B confirmed release, A and external bytes preserved")

    // A backend without independent upload proof may have delivered bytes,
    // but must not authorize source deletion. The exact local retained
    // ciphertext remains available for verification/recovery.
    let unverified=try createLongCase("unverified-long-move-source.bin",manifest.sourceParent,"retain original on unproven delivery")
    _ = await reopenedService.processQueueAsync()
    let unverifiedTarget=try reopenedFormat.managedFileMoveLayout(name:String(repeating:"戊",count:80)+".bin",parentId:manifest.destinationParent)
    let originalCipher=try Data(contentsOf:URL(fileURLWithPath:unverified.2.contentPath))
    storage.omitUploadVerificationForPath=unverifiedTarget.contentPath
    _ = try await reopenedApp.moveItem(itemId:unverified.0,newParentId:manifest.destinationParent,newName:unverifiedTarget.name)
    _ = await reopenedService.processQueueAsync()
    let stillPending=try reopenedQueue.itemsForFilePersistent(fileId:unverified.0)
    guard let pending=stillPending.first(where:{if case .move = $0.operation {return true};return false}),
          let operationId=try reopenedQueue.walOperationId(forLegacyItem:pending.id) else {
        throw VFSMutationFailure.assertion("Unverified long MOVE unexpectedly confirmed")
    }
    let retainedURL=try reopenedApp.managedMoveCiphertextURL(operationId:operationId)
    try require(try SHA256.hash(data:Data(contentsOf:URL(fileURLWithPath:unverified.2.contentPath)))==SHA256.hash(data:originalCipher)
                && SHA256.hash(data:Data(contentsOf:retainedURL))==SHA256.hash(data:originalCipher)
                && SHA256.hash(data:Data(contentsOf:URL(fileURLWithPath:unverifiedTarget.contentPath)))==SHA256.hash(data:originalCipher),
                "No receipt must preserve original source and exact retained ciphertext even if target bytes appeared")
    storage.omitUploadVerificationForPath=nil
    print("LEGACY LONG MOVE PASS missing upload proof preserves source, target and retained ciphertext without confirming")

    // Old B DELETE genuinely executes but loses its reply. An unverified
    // release cannot wake A's target MOVE. Unrelated D still converges.
    let unknownB=try createLongCase("unknown-release-B.bin",manifest.destinationParent,"unknown predecessor B")
    let unknownA=try createLongCase("unknown-release-A.bin",manifest.sourceParent,"A waiting on unknown release")
    _ = await reopenedService.processQueueAsync()
    try acceptDelete(unknownB,unknownB.2)
    _ = try await reopenedApp.moveItem(itemId:unknownA.0,newParentId:unknownB.2.parentId,newName:unknownB.2.name)
    let unknownD=try createLongCase("unknown-release-D.bin",manifest.sourceParent,"unrelated D continues")
    let waitingCipher=try Data(contentsOf:URL(fileURLWithPath:unknownA.2.contentPath))
    storage.faultDeletePath=unknownB.2.contentPath
    _ = await reopenedService.processQueueAsync()
    let waiting=try queuedTargetMove(unknownA.0)
    let absentAfterDroppedReply=try await !storage.backend.exists(path:unknownB.2.contentPath)
    try require(waiting.startedAt==nil && absentAfterDroppedReply &&
                (try Data(contentsOf:URL(fileURLWithPath:unknownA.2.contentPath)))==waitingCipher,
                "A must remain unclaimed when old B delete outcome is withheld")
    try await assertLongBytes(unknownD,unknownD.2,"unrelated D continues")

    // Reopen actual persisted queue/VFS/service stores. Retain the local
    // fixture fault across reopening: no new A claim may be issued.
    let againDB=VFSDatabase(vaultId:id,directory:root.appendingPathComponent("vfs"))
    try againDB.initialize(vaultId:id,basePath:physical.path)
    let againQueue=OfflineSyncQueue(queueURL:root.appendingPathComponent("queue.db"))
    let againService=SyncService(vaultId:id,metadataStore:SyncMetadataStore(metadataURL:root.appendingPathComponent("metadata.db"),vaultId:id),
        queue:againQueue,networkMonitor:MutationRevisionNetwork(),automaticallyProcessesQueue:false,notifiesFileProvider:false)
    let againSync=SyncManager(service:againService)
    let againCache=CacheManager(service:CacheService(storage:CacheDiskStorage(cacheDirectory:root.appendingPathComponent("files")),
        metadataStore:CacheMetadataStore(metadataURL:root.appendingPathComponent("cache.db")),notifier:CacheNotificationService(vaultId:id),
        syncManager:againSync,maximumCacheSize:1024*1024))
    let againProvider=EncryptedVFSProvider(vaultId:id,cryptomatorFormat:reopenedFormat,storageClient:storage,database:againDB,
        syncManager:againSync,cacheManager:againCache,operationManager:FileOperationTracker())
    let againApp=VirtualFileSystem(vaultId:id)
    againApp.database=againDB;againApp.cryptomatorFormat=reopenedFormat;againApp.storageClient=storage;againApp.activeProvider=againProvider;againApp.isEncryptedVault=true
    againService.configure(storageClient:storage,vfs:againApp)
    _ = await againService.processQueueAsync()
    let afterReopen=try againQueue.itemsForFilePersistent(fileId:unknownA.0).first(where:{$0.id==waiting.id})
    try require(afterReopen?.id==waiting.id && afterReopen?.startedAt==nil &&
                (try againDB.stableItemIdentifier(for:unknownA.0))==unknownA.1 &&
                (try Data(contentsOf:URL(fileURLWithPath:unknownA.2.contentPath)))==waitingCipher,
                "Cold store reopen may not claim waiting target while exact predecessor remains unknown")
    print("LEGACY TARGET MOVE PASS lost old DELETE receipt, persisted waiting A remains unclaimed after store reopen; independent D confirmed")
}

private func runVFSFileSlotListingRegression(root: URL) async throws {
    func require(_ value: Bool, _ message: String) throws { if !value { throw VFSMutationFailure.assertion(message) } }
    let id = "slot-listing-"+UUID().uuidString
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: id)) }
    let db = VFSDatabase(vaultId: id, directory: root.appendingPathComponent("vfs")); try db.initialize(vaultId: id, basePath: "/dav")
    let sync = SyncManager(service: SyncService(vaultId: id, metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("meta.db"), vaultId: id), queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.db")), networkMonitor: MutationRevisionNetwork(), automaticallyProcessesQueue: false, notifiesFileProvider: false))
    let cache = CacheManager(service: CacheService(storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("files")), metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("cache.db")), notifier: CacheNotificationService(vaultId: id), syncManager: sync, maximumCacheSize: 1024 * 1024))
    let storage = MutationRevisionStorage(), format = CryptomatorFormat(masterkey: try VFSEncryption().generateMasterKey().0, storageClient: storage, basePath: "/dav")
    let provider = EncryptedVFSProvider(vaultId: id, cryptomatorFormat: format, storageClient: storage, database: db, syncManager: sync, cacheManager: cache, operationManager: FileOperationTracker())
    let name = "slot-listing-live", paths = try format.getFileRemotePath(name: name, parentDirId: format.dirIdData(from: "ROOT"))
    let a = "file_" + paths.encName, accepted = Date(timeIntervalSince1970: 101010)
    try db.insertFile(id: a, name: name, parentId: "ROOT", size: 11, encryptedName: paths.encName, remotePath: paths.remotePath, modifiedAt: accepted)
    let aStable = try db.stableItemIdentifier(for: a)
    try sync.updateMetadataPersistent(FileMetadata(fileId: a, name: name, parentId: "ROOT", isDirectory: false, syncStatus: .synced, remotePath: paths.remotePath, size: 11, etag: "\"A\""))
    storage.listing = [StorageResource(path: paths.remotePath, displayName: (paths.remotePath as NSString).lastPathComponent,
        isDirectory: false, contentLength: 107, etag: "\"A\"")]
    var b: String?
    let bStable = "fp_"+UUID().uuidString
    // Raw remote listing was captured before A's deletion and B's acceptance.
    storage.onList = {
        try db.hideAcceptedFileDeletion(objectId: a, stableId: aStable, acceptanceToken: "A-delete", canonicalRemotePath: paths.remotePath)
        try sync.updateMetadataPersistent(FileMetadata(fileId: a, name: name, parentId: "ROOT", isDirectory: false, syncStatus: .pendingDelete, remotePath: paths.remotePath, size: 11, etag: "\"A\""))
        let owner = try db.selectFileCreateKey(canonicalId: a, parentId: "ROOT", name: name, remotePath: paths.remotePath)
        _ = try db.insertCreateAcceptance(id: owner, name: name, parentId: "ROOT", size: 22, remotePath: paths.remotePath, modifiedAt: accepted, expectedStableId: bStable, token: "B-create")
        try sync.updateMetadataPersistent(FileMetadata(fileId: owner, name: name, parentId: "ROOT", isDirectory: false, syncStatus: .pendingUpload, remotePath: paths.remotePath, size: 22))
        b = owner
    }
    let presented = try await provider.listDirectory(directoryId: "ROOT", forceRefresh: true)
    guard let b else { throw VFSMutationFailure.assertion("Listing hook did not run") }
    try require(presented.map(\.id) == [b] && presented.first?.size == 22 && (try provider.getItem(id: a)) == nil && (try sync.getMetadataPersistent(fileId: b))?.remoteETag == nil,
        "Stale positive A listing must retain B without assigning A's revision or size")
    let actual = try await provider.listOnlineDirectory(directoryId: "ROOT")
    try require(actual.map(\.id) == [a] && (try sync.getMetadataPersistent(fileId: b))?.remoteETag == nil,
        "Online-only view must report observed A remote, not locally accepted B")
    try db.deleteFile(id: a)
    try sync.updateMetadataPersistent(FileMetadata(fileId: b, name: name, parentId: "ROOT", isDirectory: false, syncStatus: .synced, remotePath: paths.remotePath, size: 22,
        etag: "\"B\"", remoteETag: "\"B\""))
    storage.listing = [StorageResource(path: paths.remotePath, displayName: (paths.remotePath as NSString).lastPathComponent,
        isDirectory: false, contentLength: 118, etag: "\"B\"")]
    let settled = try await provider.listDirectory(directoryId: "ROOT", forceRefresh: true)
    try require(settled.map(\.id) == [b] && (try db.getFile(id: a)) == nil && (try db.stableItemIdentifier(for: b)) == bStable,
        "Settled slot maps current remote observation to B local identity, never canonical A")
    print("SLOT LISTING PASS stale positive during A→B; remote-only observation separate; settled B projects to stable local owner")

    // DB-level prerequisite for the future target predecessor graph. Never
    // interpret a count of hidden owners as authority. Verify all captured
    // tokens and rollback initial enrollment when proof does not match.
    try db.hideAcceptedFileDeletion(objectId:b,stableId:bStable,acceptanceToken:"B-delete",canonicalRemotePath:paths.remotePath)
    let beforeC=try db.hiddenFileSlotOwners(remotePath:paths.remotePath)
    try require(beforeC.count==1 && beforeC.first?.objectId==b,"Exact target hidden owner B snapshot")
    let c=try db.selectFileCreateKey(canonicalId:a,parentId:"ROOT",name:name,remotePath:paths.remotePath)
    let cStable="fp_"+UUID().uuidString
    _ = try db.insertCreateAcceptance(id:c,name:name,parentId:"ROOT",size:23,remotePath:paths.remotePath,modifiedAt:accepted,expectedStableId:cStable,token:"C-create")
    try db.hideAcceptedFileDeletion(objectId:c,stableId:cStable,acceptanceToken:"C-delete",canonicalRemotePath:paths.remotePath)
    let exact=try db.hiddenFileSlotOwners(remotePath:paths.remotePath)
    try require(exact.count==2 && exact.contains(where:{$0.objectId==c && $0.acceptedDeleteToken=="C-delete"}),"All hidden owners must be captured")
    let sourceName="slot-move-new-source"
    let sourceLayout=try format.managedFileMoveLayout(name:sourceName,parentId:"ROOT")
    let source=sourceLayout.canonicalId
    try db.insertFile(id:source,name:sourceName,parentId:"ROOT",size:17,encryptedName:String(source.dropFirst("file_".count)),remotePath:sourceLayout.contentPath,modifiedAt:accepted)
    let sourceStable=try db.stableItemIdentifier(for:source)
    func project(_ proof:[ManagedFileSlotHiddenOwnerProof])throws {
        try db.moveManagedFileOwner(id:source,expectedStableId:sourceStable,oldRemotePath:sourceLayout.contentPath,
            newCanonicalId:a,newParentId:"ROOT",newName:name,newRemotePath:paths.remotePath,initialCanonicalSourceId:source,targetHiddenOwners:proof)
    }
    func expectReject(_ proof:[ManagedFileSlotHiddenOwnerProof])throws {
        var rejected=false
        do{try project(proof)}catch{rejected=true}
        try require(rejected && (try !db.isManagedFileOwner(source)) && (try db.getFile(id:source))?.remotePath==sourceLayout.contentPath,
            "Incorrect target proof must rollback source enrollment and preserve source")
    }
    try expectReject([])
    try expectReject(beforeC)
    let wrong=exact.map{ ManagedFileSlotHiddenOwnerProof(objectId:$0.objectId,stableId:$0.stableId,acceptedDeleteToken:"wrong-"+$0.acceptedDeleteToken,canonicalRemotePath:$0.canonicalRemotePath) }
    try expectReject(wrong)
    // Exact B was retired by its worker between target capture and journal
    // replay. C remains active but authorized as a precise future dependency.
    try db.deleteFile(id:b)
    try project(exact)
    try require((try db.fileSlotSnapshot(remotePath:paths.remotePath))?.visibleOwner==source &&
                (try db.getFile(id:source))?.remotePath==paths.remotePath &&
                (try db.stableItemIdentifier(for:source))==sourceStable,
                "Exact target proof must project same owner with retained retired B and active C")
    try db.deleteFile(id:c)
    try project(exact)
    try require((try db.fileSlotSnapshot(remotePath:paths.remotePath))?.visibleOwner==source &&
                (try db.stableItemIdentifier(for:source))==sourceStable,
                "Exact projection replay after C retirement may not remove replacement owner")
    print("SLOT TARGET PROOF PASS unknown omitted/forged tokens rejected; retired proof replay and current stable owner preserved")
}
