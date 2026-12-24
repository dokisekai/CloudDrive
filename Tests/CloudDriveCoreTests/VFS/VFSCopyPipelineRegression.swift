import Foundation
@testable import CloudDriveCore
import CloudDriveVFS
import CloudDriveCache
import CloudDriveContracts
import CloudDrivePersistence

// REQ001-C.4.4 / AD-45 R-4：复制管线验证硬化——锁活路径（DirectMapping:774 / Encrypted:702 copyItemInternal）
// 已闭环的三层条件写（FP expectedSourceETag → VFS 412 守卫 → Storage 预检 412）与 journal 落库基线。
private enum CopyPipelineFailure: Error { case assertion(String) }

private final class CopyPipelineNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

/// 内存字典 mock：文件 blob 携带独立 ETag，copy 强制执行条件写（expectedETag 与源当前 ETag 不符即抛 412）。
private final class CopyPipelineStorage: StorageClient {
    let requiresETagForUpdate = true
    let capabilities = StorageCapabilities(supportsServerSideCopy: true)
    private(set) var blobs: [String: (data: Data, etag: String)] = [:]
    private(set) var dirs: Set<String> = []
    /// 全部 COPY 调用记录（含被 412 拒绝的），用于区分 VFS 层守卫（零调用）与 Storage 层预检（有调用）。
    private(set) var copies: [(from: String, to: String, expected: String?)] = []

    func seed(_ path: String, data: Data, etag: String) { blobs[path] = (data, etag) }
    func seedDirectory(_ path: String) { dirs.insert(path) }
    /// 模拟远端被他方修改：漂移指定路径的服务端 ETag。
    func driftETag(_ path: String, to etag: String) { if let b = blobs[path] { blobs[path] = (b.data, etag) } }
    func data(at path: String) -> Data? { blobs[path]?.data }
    func hasPath(_ path: String) -> Bool { blobs[path] != nil || dirs.contains(path) }
    func blobPaths(matching predicate: (String) -> Bool) -> [String] { blobs.keys.filter(predicate) }

    func listDirectory(path: String) async throws -> [StorageResource] { [] }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        guard let blob = blobs[path] else { throw StorageError.notFound }
        try blob.data.write(to: destinationURL)
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        blobs[remotePath] = (try Data(contentsOf: localURL), "\"up-\(remotePath)\"")
    }
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        let data = try Data(contentsOf: localURL)
        blobs[remotePath] = (data, "\"up-\(remotePath)\"")
        return blobs[remotePath]?.etag
    }
    func createDirectory(path: String) async throws { dirs.insert(path) }
    func delete(path: String) async throws { blobs.removeValue(forKey: path) }
    func move(from sourcePath: String, to destinationPath: String) async throws {
        guard let b = blobs[sourcePath] else { throw StorageError.notFound }
        blobs[destinationPath] = b
        blobs.removeValue(forKey: sourcePath)
    }
    func copy(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        copies.append((sourcePath, destinationPath, expectedETag))
        let receipt = "\"copied-\(copies.count)\""
        if dirs.contains(sourcePath) {
            // 目录：单次服务端 COPY 递归生效于远端，客户端仅登记目录行（F16 惰性子孙）。
            dirs.insert(destinationPath)
            let prefix = sourcePath + "/"
            for (path, blob) in blobs where path.hasPrefix(prefix) {
                blobs[destinationPath + path.dropFirst(sourcePath.count)] = blob
            }
            return receipt
        }
        guard let src = blobs[sourcePath] else { throw StorageError.notFound }
        if let expectedETag, src.etag != expectedETag {
            throw StorageError.serverError(statusCode: 412, message: "Storage precondition failed")
        }
        blobs[destinationPath] = (src.data, receipt)
        return receipt
    }
    func exists(path: String) async throws -> Bool { hasPath(path) }
}

func runVFSCopyPipelineRegressionTests() async throws {
    func require(_ value: Bool, _ message: String) throws { if !value { throw CopyPipelineFailure.assertion(message) } }
    let finderCreate = try String(contentsOfFile: "Sources/CloudDriveFileProvider/Operations/FileProviderExtension+CreateContentFile.swift", encoding: .utf8)
    try require(finderCreate.contains("PendingContentStager(") && finderCreate.contains("try acceptCreatedFile(")
                && !finderCreate.contains("matchingConfirmedSource") && !finderCreate.contains("vfs.copyItem"),
                "Ordinary Finder copy accepts the supplied bytes into a new destination without issuing remote COPY")
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("vfs-copy-pipeline-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let fixtureVaultId = "copy-fixture-" + UUID().uuidString
    let database = VFSDatabase(vaultId: fixtureVaultId, directory: root.appendingPathComponent("vfs"))
    try database.initialize(vaultId: fixtureVaultId, basePath: "/dav")
    let sync = SyncManager(service: SyncService(vaultId: fixtureVaultId, metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("sync.json"), vaultId: fixtureVaultId), queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.json")), networkMonitor: CopyPipelineNetwork(), automaticallyProcessesQueue: false, notifiesFileProvider: false))
    let cache = CacheManager(service: CacheService(storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("files")), metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("cache.json")), notifier: CacheNotificationService(vaultId: fixtureVaultId), syncManager: sync, maximumCacheSize: 1024 * 1024))
    let storage = CopyPipelineStorage()
    let acceptanceVFS = VirtualFileSystem(vaultId: fixtureVaultId)
    acceptanceVFS.database = database
    sync.configure(storageClient: storage, vfs: acceptanceVFS)
    defer { withExtendedLifetime(acceptanceVFS) {} }
    let direct = DirectMappingVFSProvider(vaultId: fixtureVaultId, storagePath: "/dav", storageClient: storage, database: database, syncManager: sync, cacheManager: cache, operationManager: FileOperationTracker())

    // 种子三件套（与 VFSCopyMovePerformanceRegression 同款）：db 行 + 已确认缓存 + synced 元数据。
    let payload = root.appendingPathComponent("payload")
    try Data("original".utf8).write(to: payload)
    try database.insertFile(id: "/dav/source", name: "source", parentId: "ROOT", size: 8, encryptedName: "source", remotePath: "/dav/source")
    storage.seed("/dav/source", data: Data("original".utf8), etag: "\"source\"")
    try cache.cacheFile(fileId: "/dav/source", from: payload, confirmedETag: "\"source\"")
    try sync.updateMetadataPersistent(FileMetadata(fileId: "/dav/source", name: "source", parentId: "ROOT", isDirectory: false, syncStatus: .synced, localPath: cache.localPath(for: "/dav/source").path, remotePath: "/dav/source", size: 8, etag: "\"source\"", remoteETag: "\"source\"", lastSyncTime: Date()))

    // P0-1 AC-1：复制产生远端独立副本（路径独立、内容一致、服务端 ETag 独立）。
    let copy = try await direct.copyItem(itemId: "/dav/source", newParentId: "ROOT", newName: "copy")
    try require(storage.copies.count == 1, "Clean copy must issue exactly one remote COPY")
    try require(storage.copies[0].from == "/dav/source" && storage.copies[0].to == copy.id, "COPY must address the source and destination remote paths")
    try require(storage.copies[0].expected == "\"source\"", "COPY must carry the persisted source revision as its precondition")
    try require(copy.id != "/dav/source" && copy.id.hasSuffix("/copy"), "Copy must get an independent file id")
    try require(storage.data(at: copy.id) == Data("original".utf8), "Remote copy must hold the source bytes")
    let receipt = "\"copied-1\""
    try require(receipt != "\"source\"", "Destination revision must be independent of the source revision")

    // P0-1 F17 硬断言（DirectMappingVFSProvider L867-897 journal 落库基线：etag=committedETag、size=fileSize）。
    let copyMeta = try sync.getMetadataPersistent(fileId: copy.id)
    try require(copyMeta?.etag == receipt && copyMeta?.remoteETag == receipt, "Journal must persist the committed destination ETag (etag/remoteETag)")
    try require(copyMeta?.size == 8 && (try database.getFile(id: copy.id))?.size == 8, "Journal must persist the source file size on the copy")
    try require(copyMeta?.syncStatus == .synced && copyMeta?.lastSyncTime != nil && cache.isCached(fileId: copy.id), "Cloned copy must be marked synced with a local confirmed cache")
    let rootPrefix = String(copy.id.dropLast("copy".count))

    // P0-1 AC-2：复制后修改源，不影响副本快照。
    try Data("changed-source".utf8).write(to: cache.localPath(for: "/dav/source"))
    try require(try cache.readCachedFile(fileId: copy.id) == Data("original".utf8), "Editing the source must not change the copied snapshot")
    // P0-1 AC-3：修改副本，不影响源。
    try Data("changed-copy".utf8).write(to: cache.localPath(for: copy.id))
    try require(try cache.readCachedFile(fileId: "/dav/source") == Data("changed-source".utf8), "Editing the copy must not change the source")
    print("✅ P0-1 AC-1/AC-2/AC-3/F17: independent remote copy, bidirectional isolation, journal baseline")

    // P0-2 AC-3 负向：VFS 层 412 守卫——expectedSourceETag 与持久化基线不符时，在任何远端调用前拒绝。
    try cache.cacheFile(fileId: "guard-override", from: payload)
    var rejected = false
    do {
        _ = try await direct.copyItem(itemId: "/dav/source", newParentId: "ROOT", newName: "guard-copy", cachedContentOverride: "guard-override", expectedSourceETag: "\"stale\"")
    } catch let error as StorageError { rejected = error.isPreconditionFailure }
    try require(rejected, "A stale expectedSourceETag must fail with 412")
    try require(storage.copies.count == 1, "VFS source guard must reject before any remote COPY")
    try require(try sync.getMetadataPersistent(fileId: rootPrefix + "guard-copy") == nil, "A guard-rejected copy must leave no metadata")

    // P0-2 AC-3 负向：Storage 层预检 412——本地基线已落后于远端（etag 漂移）时服务端拒绝，本地零落库。
    storage.driftETag("/dav/source", to: "\"remote-v2\"")
    rejected = false
    do {
        _ = try await direct.copyItem(itemId: "/dav/source", newParentId: "ROOT", newName: "drift-copy")
    } catch let error as StorageError { rejected = error.isPreconditionFailure }
    try require(rejected, "A drifted remote source must fail the storage precondition with 412")
    try require(storage.copies.count == 2 && storage.copies[1].expected == "\"source\"", "Storage precondition must be enforced against the persisted baseline")
    try require(try database.getFile(id: rootPrefix + "drift-copy") == nil && sync.getMetadataPersistent(fileId: rootPrefix + "drift-copy") == nil, "A precondition-rejected copy must leave no local registration")
    try require(storage.data(at: rootPrefix + "drift-copy") == nil, "A precondition-rejected copy must not create a remote object")
    print("✅ P0-2 AC-3 negative: VFS guard 412 before remote, storage precondition 412 on drift, zero residue")

    // P1-1 F16：目录复制=单次服务端 COPY + 本地仅登记目录行（子孙惰性，不复制登记）。
    storage.seedDirectory("/dav/dir")
    storage.seed("/dav/dir/child", data: Data("child".utf8), etag: "\"child\"")
    try database.insertDirectory(id: "/dav/dir", name: "dir", parentId: "ROOT", encryptedId: "dir", remotePath: "/dav/dir")
    try database.insertFile(id: "/dav/dir/child", name: "child", parentId: "/dav/dir", size: 5, encryptedName: "child", remotePath: "/dav/dir/child")
    try sync.updateMetadataPersistent(FileMetadata(fileId: "/dav/dir", name: "dir", parentId: "ROOT", isDirectory: true, syncStatus: .synced, remotePath: "/dav/dir", etag: "\"dir\"", remoteETag: "\"dir\""))
    try sync.updateMetadataPersistent(FileMetadata(fileId: "/dav/dir/child", name: "child", parentId: "/dav/dir", isDirectory: false, syncStatus: .synced, remotePath: "/dav/dir/child", size: 5, etag: "\"child\"", remoteETag: "\"child\""))
    let dirCopy = try await direct.copyItem(itemId: "/dav/dir", newParentId: "ROOT", newName: "dir-copy")
    try require(storage.copies.count == 3 && storage.copies[2].from == "/dav/dir", "Directory copy must be a single server-side COPY")
    try require(dirCopy.isDirectory && dirCopy.syncStatus == .synced, "Copied directory must be registered as synced")
    try require(try database.getDirectory(id: dirCopy.id) != nil, "Copied directory row must be registered")
    try require(try database.getFile(id: dirCopy.id + "/child") == nil, "Lazy descendants must not be duplicated into the database")
    try require(try database.getFile(id: "/dav/dir/child") != nil, "Source descendants must survive the directory copy")
    let dirCopyMeta = try sync.getMetadataPersistent(fileId: dirCopy.id)
    try require(dirCopyMeta?.etag == "\"copied-3\"", "Directory journal must persist the committed ETag")
    print("✅ P1-1 F16: directory copy = one server COPY, directory-only registration, lazy descendants")

    // P1-2 FP 双路径（AD-45 R-6/R-7）：EncryptedVFSProvider.copyItemInternal L702 加密文件复制。
    let key = try VFSEncryption().generateMasterKey().0
    let format = CryptomatorFormat(masterkey: key, storageClient: storage, basePath: "/dav")
    let encrypted = EncryptedVFSProvider(vaultId: fixtureVaultId, cryptomatorFormat: format, storageClient: storage, database: database, syncManager: sync, cacheManager: cache, operationManager: FileOperationTracker())
    try database.insertFile(id: "file_plain", name: "plain.txt", parentId: "ROOT", size: 5, encryptedName: "plain.txt", remotePath: "/enc/aaaa/contents.c9r")
    storage.seed("/enc/aaaa/contents.c9r", data: Data("plain".utf8), etag: "\"enc-source\"")
    try sync.updateMetadataPersistent(FileMetadata(fileId: "file_plain", name: "plain.txt", parentId: "ROOT", isDirectory: false, syncStatus: .synced, remotePath: "/enc/aaaa/contents.c9r", size: 5, etag: "\"enc-source\"", remoteETag: "\"enc-source\""))
    let encCopy = try await encrypted.copyItem(itemId: "file_plain", newParentId: "ROOT", newName: "copy.txt")
    try require(encCopy.id.hasPrefix("file_") && encCopy.id != "file_plain", "Encrypted copy must get an independent ciphertext file id")
    try require(storage.copies.count == 4, "Encrypted file copy must issue exactly one remote COPY")
    try require(storage.copies[3].from == "/enc/aaaa/contents.c9r", "Encrypted copy must COPY the ciphertext content path")
    try require(storage.copies[3].to != storage.copies[3].from && storage.data(at: storage.copies[3].to) == Data("plain".utf8), "Encrypted copy must duplicate the ciphertext bytes at a new path")
    try require(storage.copies[3].expected == "\"enc-source\"", "Encrypted copy must carry the persisted source revision")
    let encMeta = try sync.getMetadataPersistent(fileId: encCopy.id)
    try require(encMeta?.etag == "\"copied-4\"" && encMeta?.etag != "\"enc-source\"", "Encrypted journal must persist the committed destination ETag")
    try require(encMeta?.size == 5 && (try database.getFile(id: encCopy.id))?.size == 5, "Encrypted journal must persist the source file size")
    print("✅ P1-2 FP dual-path: EncryptedVFSProvider copy over ciphertext paths with conditional write")

    // P2-1 name.c9s：明文名 254 字符使密文名超过 220 阈值，触发短名目录 + name.c9s 全名发布。
    let longName = String(repeating: "L", count: 250) + ".txt"
    let encLong = try await encrypted.copyItem(itemId: "file_plain", newParentId: "ROOT", newName: longName)
    try require(encCopy.id != encLong.id, "Each encrypted copy must get a fresh file id")
    try require(storage.copies.count == 5, "Shortened-name copy must still be a single remote COPY")
    try require(!storage.blobPaths(matching: { $0.hasSuffix("/name.c9s") }).isEmpty, "A shortened name must publish its full ciphertext name via name.c9s")
    print("✅ P2-1 name.c9s: >220-char ciphertext name shortened with full name published")

    // P0-3 dirty 源分支：未同步修改走 VFSLocalCopy——克隆本地已接受字节并排队上传，不发远端 COPY。
    var dirty = try sync.getMetadataPersistent(fileId: "/dav/source")!
    // P0-1 deliberately edited the source. The dirty acceptance must capture
    // the current edited generation, not the initial confirmed cloud bytes.
    let sourceLocal=cache.localPath(for:"/dav/source")
    let dirtyAccepted=try Data(contentsOf:sourceLocal)
    try require(dirtyAccepted==Data("changed-source".utf8) && storage.data(at:"/dav/source")==Data("original".utf8),
                "Dirty source fixture must distinguish local edited generation from old cloud revision")
    dirty.syncStatus = .pendingUpload
    dirty.localPath=sourceLocal.path
    dirty.size=Int64(dirtyAccepted.count)
    dirty.localModifiedAt=try sourceLocal.resourceValues(forKeys:[.contentModificationDateKey]).contentModificationDate
    try sync.updateMetadataPersistent(dirty)
    let dirtyCopy = try await direct.copyItem(itemId: "/dav/source", newParentId: "ROOT", newName: "dirty-copy")
    try require(dirtyCopy.syncStatus == .pendingUpload && sync.hasPendingUpload(fileId: dirtyCopy.id), "Dirty source copy must queue the accepted local bytes")
    try require(storage.copies.count == 5, "Dirty source copy must not issue a remote COPY")
    try require(try database.getFile(id: dirtyCopy.id) != nil &&
                database.stableItemIdentifier(for:dirtyCopy.id) != database.stableItemIdentifier(for:"/dav/source"),
                "Dirty copy must be registered locally with an independent stable owner")
    guard let copyStage = dirtyCopy.localPath else { throw CopyPipelineFailure.assertion("Missing accepted immutable path") }
    let acceptedURL=URL(fileURLWithPath:copyStage)
    try require(acceptedURL.standardizedFileURL != sourceLocal.standardizedFileURL &&
                dirtyCopy.size==Int64(dirtyAccepted.count) && Data(contentsOf:acceptedURL)==dirtyAccepted,
                "Acceptance must pin distinct immutable bytes of the current dirty generation")
    try Data("source-changed-after-copy".utf8).write(to: sourceLocal, options: .atomic)
    let acceptedBytes = try Data(contentsOf: acceptedURL)
    try require(acceptedBytes == dirtyAccepted && acceptedBytes != Data(contentsOf:sourceLocal),
                "Changing canonical source bytes cannot alter the accepted copy")
    let excluded = try await direct.copyItem(itemId: "/dav/source", newParentId: "ROOT", newName: "private-copy.nosync")
    try require(excluded.syncStatus == .localOnly && !sync.hasPendingUpload(fileId: excluded.id),
                "The target name, not the source's pending state, determines copy exclusion")
    print("✅ P0-3 dirty source: VFSLocalCopy preserves immutable bytes and destination exclusion")

    print("✅ VFSCopyPipelineRegression: all copy-pipeline assertions passed")
}
