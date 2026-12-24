import Foundation
import CloudDriveCore
import CloudDriveStorage
import CloudDriveSupport
import CloudDriveCache
import CloudDriveSync
import CloudDriveContracts

private final class CacheRegressionNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    var currentStatus: NetworkStatus { .offline }
    var isOnline: Bool { false }
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}
private struct CacheRegressionFailure: Error { let message: String }

/// REQ001-E.2.1: mutable injected disk-space snapshot for the diskSpaceProvider seam (flip healthy → low between steps).
private final class CacheRegressionDiskSpaceBox: @unchecked Sendable {
    var value: DiskSpaceInfo
    init(_ value: DiskSpaceInfo) { self.value = value }
}

/// EVICT-01: records the physical deletion boundary and injects both a thrown
/// unlink failure and a broken storage success-without-unlink result.
private final class CacheRegressionEvictionStorage: CacheDiskStorageProtocol, @unchecked Sendable {
    let underlying: CacheDiskStorage
    var failingRemoveIds = Set<String>()
    var ignoredRemoveIds = Set<String>()
    private(set) var removeAttempts: [String] = []
    private(set) var physicalRemovals: [String] = []

    init(underlying: CacheDiskStorage) { self.underlying = underlying }

    var cacheDirectory: URL { underlying.cacheDirectory }
    func localPath(for fileId: String) -> URL { underlying.localPath(for: fileId) }
    func exists(fileId: String) -> Bool { underlying.exists(fileId: fileId) }
    func fileSize(for fileId: String) -> Int64 { underlying.fileSize(for: fileId) }
    func write(data: Data, for fileId: String) throws { try underlying.write(data: data, for: fileId) }
    func cache(from sourceURL: URL, for fileId: String) throws -> Int64 {
        try underlying.cache(from: sourceURL, for: fileId)
    }
    func cache(from sourceURL: URL, for fileId: String, onHashedContent: ((String) -> Void)?) throws -> Int64 {
        try underlying.cache(from: sourceURL, for: fileId, onHashedContent: onHashedContent)
    }
    func read(fileId: String) throws -> Data { try underlying.read(fileId: fileId) }
    func remove(fileId: String) throws {
        let existed = underlying.exists(fileId: fileId)
        removeAttempts.append(fileId)
        if failingRemoveIds.contains(fileId) { throw CocoaError(.fileWriteUnknown) }
        if ignoredRemoveIds.contains(fileId) { return }
        // Match production: removing an already absent path is a no-op. Count
        // only an actual present-to-absent unlink, not a repeated request.
        try underlying.remove(fileId: fileId)
        if existed && !underlying.exists(fileId: fileId) {
            physicalRemovals.append(fileId)
        }
    }
    func move(from oldFileId: String, to newFileId: String) throws {
        try underlying.move(from: oldFileId, to: newFileId)
    }
    func moveDirectory(from oldDirId: String, to newDirId: String) throws {
        try underlying.moveDirectory(from: oldDirId, to: newDirId)
    }
    func removeDirectory(forDirectoryPrefix dirPrefix: String) throws {
        try underlying.removeDirectory(forDirectoryPrefix: dirPrefix)
    }
    func clone(from sourceFileId: String, to destinationFileId: String) throws {
        try underlying.clone(from: sourceFileId, to: destinationFileId)
    }
    func clearAll() throws { try underlying.clearAll() }
    func listAllDiskFiles() -> Set<String> { underlying.listAllDiskFiles() }
    func totalDiskSize() -> Int64 { underlying.totalDiskSize() }
    func pruneBlobs() { underlying.pruneBlobs() }
}

/// REQ001-E.2.1: selector target for DistributedNotificationCenter (block-based addObserver is unavailable on DNC).
private final class CacheRegressionDistributedObserver: NSObject {
    let handler: (Notification) -> Void
    init(handler: @escaping (Notification) -> Void) { self.handler = handler }
    @objc func handle(_ note: Notification) { handler(note) }
}

/// All stores and payloads live in a fresh temporary directory; no shared cache or quota is modified.
public func runCacheRegressionTests() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudDrive-cache-regression-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    var checks = 0
    func check(_ condition: Bool, _ message: String) throws {
        guard condition else { throw CacheRegressionFailure(message: message) }
        checks += 1
    }
    // REQ001-E.1.1: new assertions additionally print one PASSED line each so the
    // suite-level `grep -c " PASSED"` arithmetic stays auditable (A.2.7 convention).
    func checkT(_ condition: Bool, _ testId: String, _ message: String) throws {
        try check(condition, "\(testId): \(message)")
        print("  ✅ [Cache-Lease] PASSED: \(testId) \(message)")
    }
    func makeService(_ folder: String, maximum: Int64 = 8) -> (CacheService, SyncManager) {
        let directory = root.appendingPathComponent(folder)
        let sync = SyncManager(service: SyncService(
            metadataStore: SyncMetadataStore(metadataURL: directory.appendingPathComponent("sync.json")),
            queue: OfflineSyncQueue(queueURL: directory.appendingPathComponent("queue.json")),
            networkMonitor: CacheRegressionNetwork(),
            automaticallyProcessesQueue: false, notifiesFileProvider: false
        ))
        return (CacheService(storage: CacheDiskStorage(cacheDirectory: directory.appendingPathComponent("Files")), metadataStore: CacheMetadataStore(metadataURL: directory.appendingPathComponent("cache.json")), notifier: CacheNotificationService(vaultId: "regression"), syncManager: sync, maximumCacheSize: maximum), sync)
    }
    let (first, sync) = makeService("first")
    let (second, _) = makeService("second")
    try first.cacheFile(fileId: "/same.txt", data: Data("first vault".utf8))
    try second.cacheFile(fileId: "/same.txt", data: Data("second vault".utf8))
    try check(try first.readCachedFile(fileId: "/same.txt") == Data("first vault".utf8), "Different vault caches must not overwrite the same item path")
    try check(first.localPath(for: "/same.txt") != second.localPath(for: "/same.txt"), "Cache paths are isolated")
    try check(first.isCached(fileId: "/same.txt"), "A newly downloaded file larger than the budget remains deliverable")

    first.pinFile(fileId: "/offline.txt")
    let reopened = CacheMetadataStore(metadataURL: root.appendingPathComponent("first/cache.json"))
    try check(reopened.get(for: "/offline.txt")?.policy == .pinned, "Pinning an undownloaded file persists intent")
    first.reconciler.reconcile()
    try check(first.getCacheMetadata(fileId: "/offline.txt")?.policy == .pinned, "Reconciliation does not discard undownloaded pin intent")
    first.pinFile(fileId: "/folder")
    try first.cacheFile(fileId: "/folder/child.txt", data: Data("child".utf8))
    try check(first.effectivePolicy(fileId: "/folder/child.txt") == .pinned, "Folder pin is inherited by newly downloaded children")
    first.unpinFile(fileId: "/folder")
    try check(first.effectivePolicy(fileId: "/folder/child.txt") == .automatic, "Unpinning a folder releases inherited child policies")

    // Cryptomator object IDs are opaque: pin inheritance follows persisted
    // ancestry, not path strings or the display name, and creates no data writes.
    do {
        let vault = "cache-pin-presentation-" + UUID().uuidString
        let folder = root.appendingPathComponent("flat-policy")
        let scoped = SyncManager(service: SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: folder.appendingPathComponent("sync.db")),
            queue: OfflineSyncQueue(queueURL: folder.appendingPathComponent("queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false))
        let flat = CacheService(storage: CacheDiskStorage(cacheDirectory: folder.appendingPathComponent("Files")),
            metadataStore: CacheMetadataStore(metadataURL: folder.appendingPathComponent("cache.db")),
            notifier: CacheNotificationService(vaultId: vault), vaultId: vault, syncManager: scoped, maximumCacheSize: 1024)
        let objects: [(String, String, Bool)] = [
            ("directory-a", "ROOT", true), ("directory-b", "directory-a", true),
            ("file_child", "directory-b", false), ("file_new", "directory-a", false),
            ("directory-other", "ROOT", true), ("file_sibling", "directory-other", false)
        ]
        for (id, parent, isDirectory) in objects {
            try scoped.updateMetadataPersistent(FileMetadata(fileId: id, name: "same-name-" + id, parentId: parent,
                isDirectory: isDirectory, syncStatus: .synced, size: isDirectory ? 0 : 4, etag: "\"confirmed\""))
        }
        try scoped.recordEnumeratedItems(objects.map { id, parent, directory in
            VirtualFileItem(id: id, name: "same-name-" + id, isDirectory: directory, size: directory ? 0 : 4,
                modifiedAt: Date(), parentId: parent, syncStatus: .synced)
        })
        guard let before = scoped.currentChangeLogRevision() else { throw CacheRegressionFailure(message: "pin revision unavailable") }
        try check(flat.pinFile(fileId: "directory-a"), "Folder fixed policy acknowledges persistent success")
        let afterPin = scoped.currentChangeLogRevision()
        try check(flat.pinFile(fileId: "directory-a") && scoped.currentChangeLogRevision() == afterPin,
            "Repeated pin is idempotent and emits no extra presentation revision")
        try check(flat.effectivePolicy(fileId: "directory-b") == .pinned && flat.effectivePolicy(fileId: "file_child") == .pinned
            && flat.effectivePolicy(fileId: "file_new") == .pinned, "Opaque parent and grandparent IDs propagate pin, including cloud-only files")
        try check(flat.effectivePolicy(fileId: "file_sibling") == .automatic, "Pin must not propagate to another directory")
        let change = try scoped.changeLogChanges(container: SyncChangeLogFeed.workingSetContainerSentinel,
            from: SyncChangeLogFeed.makeAnchorData(before))
        try check(Set(change.updated) == ["directory-a", "directory-b", "file_child", "file_new"] && change.deleted.isEmpty,
            "Pin emits presentation-only events for the exact opaque subtree")
        try check(try scoped.getMetadataPersistent(fileId: "file_child")?.syncStatus == .synced,
            "Pin does not mutate remote sync metadata")
        try flat.cacheFile(fileId: "file_child", data: Data("same".utf8))
        do { try flat.evictFile(fileId: "file_child"); throw CacheRegressionFailure(message: "Inherited pin must prevent eviction") }
        catch let error as CocoaError where error.code == .fileWriteNoPermission { checks += 1 }
        flat.pinFile(fileId: "file_new")
        guard let unpinBefore = scoped.currentChangeLogRevision() else { throw CacheRegressionFailure(message: "unpin revision unavailable") }
        try check(flat.unpinFile(fileId: "directory-a"), "Folder unpin acknowledges persistent success")
        let afterUnpin = scoped.currentChangeLogRevision()
        try check(flat.unpinFile(fileId: "directory-a") && scoped.currentChangeLogRevision() == afterUnpin,
            "Repeated unpin does not republish the same tree")
        try check(flat.effectivePolicy(fileId: "file_child") == .automatic && flat.effectivePolicy(fileId: "file_new") == .pinned,
            "Folder unpin removes inherited pin but preserves independent child pin")
        let unpinChange = try scoped.changeLogChanges(container: SyncChangeLogFeed.workingSetContainerSentinel,
            from: SyncChangeLogFeed.makeAnchorData(unpinBefore))
        try check(Set(unpinChange.updated) == ["directory-a", "directory-b", "file_child", "file_new"] && unpinChange.deleted.isEmpty,
            "Unpin refreshes the exact subtree rather than sibling or remote content")
        // Fast Finder admission changes durable policy without enumerating
        // descendants or emitting change-log revisions on the callback path.
        let fastBefore = scoped.currentChangeLogRevision()
        try check(flat.pinFile(fileId: "directory-other", publishPresentation: false)
            && flat.isDirectlyPinnedPersistent(fileId: "directory-other"),
            "Fast policy admission commits before background presentation")
        try check(scoped.currentChangeLogRevision() == fastBefore
            && flat.effectivePolicy(fileId: "file_sibling") == .pinned,
            "Fast admission does not synchronously enumerate/publish subtree")
        flat.refreshRetentionPresentation(fileId: "directory-other")
        try check(scoped.currentChangeLogRevision() != fastBefore,
            "Background delivery publishes presentation after admission")
        guard let prior = try scoped.getMetadataPersistent(fileId: "file_child") else { throw CacheRegressionFailure(message: "missing move fixture") }
        try scoped.updateMetadataPersistent(FileMetadata(fileId: prior.fileId, name: prior.name, parentId: "directory-other",
            isDirectory: prior.isDirectory, syncStatus: prior.syncStatus, localPath: prior.localPath, remotePath: prior.remotePath,
            size: prior.size, etag: prior.etag, remoteETag: prior.remoteETag))
        try check(flat.effectivePolicy(fileId: "file_child") == .pinned, "A relocated opaque item inherits the current parent policy")
        flat.unpinFile(fileId: "directory-other")
        try check(flat.effectivePolicy(fileId: "file_child") == .automatic, "Unpin follows current parent after relocation")
        try flat.evictFile(fileId: "file_child")
        try check(!flat.isCached(fileId: "file_child"), "Unpin allows clean descendant eviction")
    }

    sync.updateMetadata(FileMetadata(fileId: "/dirty.txt", name: "dirty.txt", parentId: "ROOT", isDirectory: false, syncStatus: .pendingUpload))
    try first.cacheFile(fileId: "/dirty.txt", data: Data("unuploaded edit".utf8))
    try first.cleanupIfNeeded()
    try check(first.isCached(fileId: "/dirty.txt"), "Quota cleanup protects pending uploads")
    try first.clearAllCache()
    try check(first.isCached(fileId: "/dirty.txt") && sync.getMetadata(fileId: "/dirty.txt")?.syncStatus == .pendingUpload, "Clearing cache preserves unsynced bytes and status")
    do { try first.evictFile(fileId: "/dirty.txt"); throw CacheRegressionFailure(message: "Dirty eviction must fail") }
    catch is CocoaError { checks += 1 }

    let (leases, _) = makeService("lease")
    try leases.cacheFile(fileId: "/in-use.txt", data: Data("active handoff".utf8))
    leases.beginAccess(fileId: "/in-use.txt")
    let anotherProcess = CacheService(storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("lease/Files")), metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("lease/cache.json")), notifier: CacheNotificationService(vaultId: "regression"), syncManager: SyncManager(service: SyncService(metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("lease/sync.json")), queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("lease/queue.json")), networkMonitor: CacheRegressionNetwork(), automaticallyProcessesQueue: false, notifiesFileProvider: false)), maximumCacheSize: 8)
    try anotherProcess.cleanupIfNeeded()
    try check(leases.isCached(fileId: "/in-use.txt"), "A lease in another cache instance prevents eviction")
    leases.endAccess(fileId: "/in-use.txt")
    try anotherProcess.cleanupIfNeeded()
    try check(!leases.isCached(fileId: "/in-use.txt"), "Clean files can be evicted after their lease ends")

    let metadataURL = root.appendingPathComponent("transaction/cache.json")
    let writer = CacheMetadataStore(metadataURL: metadataURL)
    let staleReader = CacheMetadataStore(metadataURL: metadataURL)
    writer.setPolicy(for: "/keep.txt", policy: .pinned)
    _ = staleReader.getAllMetadata()
    _ = writer.remove(for: "/keep.txt")
    staleReader.setPolicy(for: "/other.txt", policy: .pinned)
    try check(writer.get(for: "/keep.txt") == nil, "A later write cannot resurrect a deleted metadata entry")
    try check(writer.get(for: "/other.txt")?.policy == .pinned, "Independent metadata stores observe the latest policy")

    let storage = CacheDiskStorage(cacheDirectory: root.appendingPathComponent("atomic/Files"))
    try storage.write(data: Data("original".utf8), for: "/file.txt")
    _ = try storage.cache(from: storage.localPath(for: "/file.txt"), for: "/file.txt")
    try check(try storage.read(fileId: "/file.txt") == Data("original".utf8), "Caching an already-cached URL does not delete its own source")
    do { _ = try storage.cache(from: root.appendingPathComponent("missing"), for: "/file.txt"); throw CacheRegressionFailure(message: "Missing source must fail") }
    catch is CocoaError { checks += 1 }
    try check(try storage.read(fileId: "/file.txt") == Data("original".utf8), "A failed replacement retains the previous cache bytes")

    // CAS Content-Addressable Storage & APFS CoW Deduplication test
    let casStorage = CacheDiskStorage(cacheDirectory: root.appendingPathComponent("cas/Files"))
    let testData = Data("identical content for deduplication test 2026".utf8)
    try casStorage.write(data: testData, for: "/fileA.txt")
    try casStorage.write(data: testData, for: "/fileB.txt")
    try casStorage.write(data: testData, for: "/fileC.txt")

    try check(try casStorage.read(fileId: "/fileA.txt") == testData, "CAS fileA reads back correct data")
    try check(try casStorage.read(fileId: "/fileB.txt") == testData, "CAS fileB reads back correct data")
    try check(try casStorage.read(fileId: "/fileC.txt") == testData, "CAS fileC reads back correct data")

    let blobsDir = casStorage.blobsDirectory
    let enumerator = FileManager.default.enumerator(at: blobsDir, includingPropertiesForKeys: [.isRegularFileKey])
    var blobCount = 0
    while let fileURL = enumerator?.nextObject() as? URL {
        let isFile = (try? fileURL.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile) ?? false
        if isFile { blobCount += 1 }
    }
    try check(blobCount == 1, "3 identical files must share exactly 1 physical CAS blob on disk (got \(blobCount))")

    // Verify totalDiskSize and currentCacheSize
    let measuredDiskSize = casStorage.totalDiskSize()
    try check(measuredDiskSize >= Int64(testData.count), "totalDiskSize must accurately report disk cache size (got \(measuredDiskSize))")
    
    // Reconciliation and cache size accuracy test
    let (reconService, _) = makeService("reconcile_test", maximum: 1024 * 1024)
    try reconService.cacheFile(fileId: "unprefixed_id.txt", data: Data("1234567890".utf8))
    try reconService.cacheFile(fileId: "/prefixed_id.txt", data: Data("abcdefghij".utf8))
    try check(reconService.currentCacheSize() >= 20, "currentCacheSize must reflect cached files (got \(reconService.currentCacheSize()))")
    
    // Run reconciliation and verify non-prefixed file wasn't purged
    reconService.reconciler.reconcile()
    try check(reconService.isCached(fileId: "unprefixed_id.txt"), "Reconciler must preserve non-prefixed cached files")
    try check(reconService.isCached(fileId: "/prefixed_id.txt"), "Reconciler must preserve prefixed cached files")
    try check(reconService.currentCacheSize() >= 20, "currentCacheSize remains accurate after reconcile (got \(reconService.currentCacheSize()))")

    // Smart Cache & Pinned File Independence Regressions
    let disk = DiskSpaceHelper.currentDiskSpace()
    try check(disk.totalBytes > 0 && disk.availableBytes > 0, "DiskSpaceHelper detects non-zero Mac disk capacity")
    try check(!disk.summary.isEmpty, "DiskSpaceHelper produces human-readable summary")

    let (smartService, _) = makeService("smart_isolation", maximum: 50)
    let pinnedData = Data("pinned-essential-data-that-must-never-be-evicted".utf8) // 48 bytes
    let dynamicData = Data("dynamic-temporary-data-for-online-stream-read".utf8) // 45 bytes
    
    try smartService.cacheFile(fileId: "/keep-pinned.pdf", data: pinnedData)
    smartService.pinFile(fileId: "/keep-pinned.pdf")
    try smartService.cacheFile(fileId: "/temp-read.mp4", data: dynamicData)
    
    let dynamicStats = smartService.getDynamicCacheStatistics()
    let pinnedStats = smartService.getPinnedCacheStatistics()
    try check(pinnedStats.fileCount == 1 && pinnedStats.totalSize == Int64(pinnedData.count), "Pinned cache stats strictly isolate pinned files")
    try check(dynamicStats.fileCount == 1 && dynamicStats.totalSize == Int64(dynamicData.count), "Dynamic cache stats strictly isolate temporary files")

    // Verify eviction under pressure:
    // Dynamic file exceeds limit (50), so dynamic file is evicted, but pinned file is 100% immune!
    try smartService.cleanupIfNeeded()
    try check(smartService.isCached(fileId: "/keep-pinned.pdf"), "Pinned file is immune to quota eviction")
    
    // clearAllCache() also preserves pinned files
    try smartService.clearAllCache()
    try check(smartService.isCached(fileId: "/keep-pinned.pdf"), "clearAllCache preserves pinned downloads")

    // MARK: - REQ001-E.1.1 lease-aware eviction verification (AD-46: test hardening only, zero production changes)

    // T-02/T-03/T-04 + T-15: every dirty state is eviction-protected and its status is never rewritten to cloudOnly.
    let (dirtyMulti, dirtySync) = makeService("dirty_multi", maximum: 8)
    let dirtyStates: [(testId: String, fileId: String, status: SyncStatus)] = [
        ("T-02", "/conflict.txt", .conflict),
        ("T-03", "/uploading.txt", .uploading),
        ("T-04", "/pending-delete.txt", .pendingDelete),
    ]
    for (_, fileId, status) in dirtyStates {  // DEF-142: 首循环 testId 解构未用，改 _ 消编译警告（第二循环 L190 仍用 testId 传 checkT，勿动）
        dirtySync.updateMetadata(FileMetadata(fileId: fileId, name: String(fileId.dropFirst()), parentId: "ROOT", isDirectory: false, syncStatus: status))
        try dirtyMulti.cacheFile(fileId: fileId, data: Data("\(status.rawValue) payload bytes!".utf8))
    }
    try dirtyMulti.cleanupIfNeeded()
    for (testId, fileId, status) in dirtyStates {
        try checkT(dirtyMulti.isCached(fileId: fileId), testId, "\(status.rawValue) file survives quota cleanup")
        try checkT(dirtySync.getMetadata(fileId: fileId)?.syncStatus == status, "T-15", "\(status.rawValue) status not rewritten to cloudOnly by cleanup")
    }

    // T-05: evictFile rejects a conflict-dirty file with CocoaError.fileWriteNoPermission.
    do {
        try dirtyMulti.evictFile(fileId: "/conflict.txt")
        throw CacheRegressionFailure(message: "T-05: evictFile must reject a conflict-dirty file")
    } catch let error as CocoaError {
        try checkT(error.code == .fileWriteNoPermission, "T-05", "evictFile throws fileWriteNoPermission for conflict state")
    }

    // T-06: a pending sync_queue row alone protects the file even when sync_metadata says synced
    // (acceptSavePersistent marks the row .pendingUpload, so reset to .synced afterwards to isolate the queue channel).
    let (queueGuard, queueSync) = makeService("queue_guard", maximum: 8)
    try queueSync.acceptSavePersistent(
        metadata: FileMetadata(fileId: "/queued.txt", name: "queued.txt", parentId: "ROOT", isDirectory: false, syncStatus: .pendingUpload),
        operation: .upload(fileId: "/queued.txt", localPath: "/tmp/queued-payload", remotePath: "/queued.txt"),
        validation: {}
    )
    try queueSync.updateMetadataPersistent(FileMetadata(fileId: "/queued.txt", name: "queued.txt", parentId: "ROOT", isDirectory: false, syncStatus: .synced, etag: "etag-queued-1"))
    try queueGuard.cacheFile(fileId: "/queued.txt", data: Data("queued payload bytes!".utf8))
    try queueGuard.cleanupIfNeeded()
    try checkT(queueGuard.isCached(fileId: "/queued.txt"), "T-06", "pending sync_queue row alone protects file even when status is synced")
    try checkT(queueSync.hasPendingUpload(fileId: "/queued.txt"), "T-06", "sync_queue row persists after cleanup attempt")

    // T-09 (reinforced): pinned file immune while a same-batch dynamic file is actually evicted under quota pressure.
    let (pinGuard, _) = makeService("pin_immunity", maximum: 8)
    try pinGuard.cacheFile(fileId: "/pinned.bin", data: Data("pinned-essential!!".utf8))
    pinGuard.pinFile(fileId: "/pinned.bin")
    try pinGuard.cacheFile(fileId: "/dynamic.bin", data: Data("dynamic-temp!!!!!".utf8))
    try pinGuard.cleanupIfNeeded()
    try checkT(pinGuard.isCached(fileId: "/pinned.bin"), "T-09", "pinned file is immune to quota eviction")
    try checkT(!pinGuard.isCached(fileId: "/dynamic.bin"), "T-09", "non-pinned dynamic file is evicted under quota pressure")

    // T-10 (reinforced): directory pin inheritance keeps child bytes alive under quota pressure.
    let (dirPin, _) = makeService("dir_pin", maximum: 8)
    dirPin.pinFile(fileId: "/vault-dir")
    try dirPin.cacheFile(fileId: "/vault-dir/child.bin", data: Data("child-payload!!!!".utf8))
    try dirPin.cacheFile(fileId: "/loose.bin", data: Data("loose-payload!!!!".utf8))
    try dirPin.cleanupIfNeeded()
    try checkT(dirPin.isCached(fileId: "/vault-dir/child.bin"), "T-10", "child of pinned directory survives quota cleanup")
    try checkT(!dirPin.isCached(fileId: "/loose.bin"), "T-10", "unrelated dynamic file is evicted under the same pressure")

    // T-12: unpin restores eviction candidacy — the file re-enters candidates and is actually evicted.
    let (unpinSvc, _) = makeService("unpin_evict", maximum: 8)
    try unpinSvc.cacheFile(fileId: "/unpinned.txt", data: Data("unpinned-payload!".utf8))
    unpinSvc.pinFile(fileId: "/unpinned.txt")
    unpinSvc.unpinFile(fileId: "/unpinned.txt")
    try checkT(unpinSvc.metadataStore.getEvictionCandidates(limit: 100).contains { $0.fileId == "/unpinned.txt" }, "T-12", "unpinned file re-enters eviction candidates")
    try unpinSvc.cleanupIfNeeded()
    try checkT(!unpinSvc.isCached(fileId: "/unpinned.txt"), "T-12", "unpinned file is actually evicted under quota pressure")

    // T-16/T-13/T-14: a clean synced file is evicted, legacy sync_metadata flips synced→cloudOnly (downloadProgress=0), re-download works.
    let (writeback, writebackSync) = makeService("writeback", maximum: 8)
    writebackSync.updateMetadata(FileMetadata(fileId: "/clean.txt", name: "clean.txt", parentId: "ROOT", isDirectory: false, syncStatus: .synced, etag: "etag-clean-1", downloadProgress: 1.0))
    try writeback.cacheFile(fileId: "/clean.txt", data: Data("clean-synced-data!".utf8))
    try writeback.cleanupIfNeeded()
    try checkT(!writeback.isCached(fileId: "/clean.txt"), "T-16", "synced clean file with no pending ops is evicted under quota pressure")
    let writtenBack = writebackSync.getMetadata(fileId: "/clean.txt")
    try checkT(writtenBack?.syncStatus == .cloudOnly && writtenBack?.downloadProgress == 0, "T-13", "eviction writes back sync_metadata synced→cloudOnly with downloadProgress=0")
    let freshBytes = Data("fresh-re-download!".utf8)
    try writeback.cacheFile(fileId: "/clean.txt", data: freshBytes)
    try checkT(try writeback.readCachedFile(fileId: "/clean.txt") == freshBytes, "T-14", "re-download after eviction returns fresh bytes")

    // T-17 (AD-46 R-5 tier 1 — directory-path corruption): a broken sync_metadata store fails closed; cleanup evicts nothing.
    let brokenDir = root.appendingPathComponent("broken_sync")
    try FileManager.default.createDirectory(at: brokenDir.appendingPathComponent("sync.db"), withIntermediateDirectories: true)
    let brokenSyncStore = SyncMetadataStore(metadataURL: brokenDir.appendingPathComponent("sync.db"))
    let brokenSync = SyncManager(service: SyncService(
        metadataStore: brokenSyncStore,
        queue: OfflineSyncQueue(queueURL: brokenDir.appendingPathComponent("queue.json")),
        networkMonitor: CacheRegressionNetwork(),
        automaticallyProcessesQueue: false, notifiesFileProvider: false
    ))
    let brokenSvc = CacheService(
        storage: CacheDiskStorage(cacheDirectory: brokenDir.appendingPathComponent("Files")),
        metadataStore: CacheMetadataStore(metadataURL: brokenDir.appendingPathComponent("cache.json")),
        notifier: CacheNotificationService(vaultId: "regression"),
        syncManager: brokenSync,
        maximumCacheSize: 8
    )
    let preciousBytes = Data("precious-failclosed!".utf8)
    try brokenSvc.cacheFile(fileId: "/precious.txt", data: preciousBytes)
    try brokenSvc.cleanupIfNeeded()
    try checkT(brokenSvc.isCached(fileId: "/precious.txt"), "T-17", "unhealthy sync metadata store fails closed: cleanup evicts nothing")
    try checkT(try brokenSvc.readCachedFile(fileId: "/precious.txt") == preciousBytes, "T-17", "bytes intact after fail-closed cleanup")

    // T-18: static spec anchors — eviction SQL excludes pinned; isProtected evicts only synced/cloudOnly (grep-level, #filePath located).
    let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let candidateSource = try String(contentsOf: repoRoot.appendingPathComponent("Sources/CloudDriveCache/Metadata/CacheMetadataStore.swift"), encoding: .utf8)
    try checkT(candidateSource.contains("WHERE policy != 'pinned'"), "T-18", "eviction candidate SQL excludes pinned policy")
    let accessSource = try String(contentsOf: repoRoot.appendingPathComponent("Sources/CloudDriveCache/CacheService+Access.swift"), encoding: .utf8)
    try checkT(accessSource.contains("status != .synced && status != .cloudOnly"), "T-18", "isProtected allows eviction only for synced/cloudOnly")

    // MARK: - REQ001-E.2.1 smart disk-pressure eviction (AD-72 scheme A: injected diskSpaceProvider seam)

    // Manual assembly like the brokenSvc precedent: maximumCacheSize omitted (nil → smart mode reachable),
    // diskSpaceProvider injected, notifier vaultId "regression", isolated temp-dir key space (#60).
    func makeSmartService(_ folder: String, provider: (@Sendable (URL) -> DiskSpaceInfo)? = nil) -> (CacheService, SyncManager) {
        let directory = root.appendingPathComponent(folder)
        let sync = SyncManager(service: SyncService(
            metadataStore: SyncMetadataStore(metadataURL: directory.appendingPathComponent("sync.json")),
            queue: OfflineSyncQueue(queueURL: directory.appendingPathComponent("queue.json")),
            networkMonitor: CacheRegressionNetwork(),
            automaticallyProcessesQueue: false, notifiesFileProvider: false
        ))
        let storage = CacheDiskStorage(cacheDirectory: directory.appendingPathComponent("Files"))
        let metadataStore = CacheMetadataStore(metadataURL: directory.appendingPathComponent("cache.json"))
        let notifier = CacheNotificationService(vaultId: "regression")
        let service: CacheService
        if let provider {
            service = CacheService(storage: storage, metadataStore: metadataStore, notifier: notifier, syncManager: sync, diskSpaceProvider: provider)
        } else {
            service = CacheService(storage: storage, metadataStore: metadataStore, notifier: notifier, syncManager: sync)
        }
        return (service, sync)
    }

    // Prologue: pin smart mode + threshold to defaults so the block is independent of host UserDefaults (restored at scope exit).
    let oldSmartThreshold = AppSettings.shared.smartFreeSpacePercentage
    let oldSmartMode = AppSettings.shared.cacheManagementMode
    AppSettings.shared.smartFreeSpacePercentage = 15
    AppSettings.shared.cacheManagementMode = .smart
    defer {
        AppSettings.shared.smartFreeSpacePercentage = oldSmartThreshold
        AppSettings.shared.cacheManagementMode = oldSmartMode
    }

    // T-01 (+T-07/T-08/T-09): injected 10% < 15% triggers eviction of a clean synced file; notifications + sync_metadata writeback.
    let t01Box = CacheRegressionDiskSpaceBox(DiskSpaceInfo(totalBytes: 1000, availableBytes: 900))
    let (smartSvc, smartSync) = makeSmartService("smart_t01", provider: { _ in t01Box.value })
    smartSync.updateMetadata(FileMetadata(fileId: "/smart-clean.txt", name: "smart-clean.txt", parentId: "ROOT", isDirectory: false, syncStatus: .synced, etag: "etag-smart-1", downloadProgress: 1.0))
    try smartSvc.cacheFile(fileId: "/smart-clean.txt", data: Data("smart-clean-payload!".utf8))

    var ncNotes: [(kind: String?, fileId: String?)] = []
    let ncObserver = NotificationCenter.default.addObserver(forName: NSNotification.Name("CloudDriveCacheDidEvictItem"), object: nil, queue: nil) { note in
        ncNotes.append((note.userInfo?["kind"] as? String, note.userInfo?["fileId"] as? String))
    }
    var dncNotes: [(object: String?, kind: String?, fileId: String?)] = []
    let dncObserver = CacheRegressionDistributedObserver { note in
        dncNotes.append((note.object as? String, note.userInfo?["kind"] as? String, note.userInfo?["fileId"] as? String))
    }
    DistributedNotificationCenter.default().addObserver(dncObserver, selector: #selector(CacheRegressionDistributedObserver.handle(_:)), name: NSNotification.Name("net.aabg.CloudDrive.cacheChanged"), object: "regression")

    t01Box.value = DiskSpaceInfo(totalBytes: 1000, availableBytes: 100) // 10% free < 15% threshold
    try smartSvc.cleanupIfNeeded()

    // T-08 前置等待（DEF-014 连带修复 2026-12-09，AD-177）：DNC observer 回调经系统 distnoted
    // 异步派发，同步检查存在竞态——原日志路径 per-call DateFormatter 构造的隐式时延掩盖该窗口，
    // P4 B9-F06 formatter 共享静态化加速后暴露（确定性 FAIL）。RunLoop pump 轮询至回调到达或 2s 超时。
    let t08Deadline = Date().addingTimeInterval(2.0)
    while !dncNotes.contains(where: { $0.object == "regression" && $0.kind == "eviction" && $0.fileId == "/smart-clean.txt" }), Date() < t08Deadline {
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
    }

    NotificationCenter.default.removeObserver(ncObserver)
    DistributedNotificationCenter.default().removeObserver(dncObserver)

    try checkT(!smartSvc.isCached(fileId: "/smart-clean.txt"), "T-01", "smart low-disk trigger (10% < 15%) evicts clean synced file")
    try checkT(ncNotes.contains { $0.kind == "eviction" && $0.fileId == "/smart-clean.txt" }, "T-07", "process-local NotificationCenter carries eviction kind + fileId")
    try checkT(dncNotes.contains { $0.object == "regression" && $0.kind == "eviction" && $0.fileId == "/smart-clean.txt" }, "T-08", "DistributedNotificationCenter carries cacheChanged object=vaultId + eviction kind")
    let smartWrittenBack = smartSync.getMetadata(fileId: "/smart-clean.txt")
    try checkT(smartWrittenBack?.syncStatus == .cloudOnly && smartWrittenBack?.downloadProgress == 0, "T-09", "smart eviction writes back sync_metadata synced→cloudOnly with downloadProgress=0")

    // T-02: same trigger keeps a pendingUpload (dirty) file.
    let (smartDirtySvc, smartDirtySync) = makeSmartService("smart_t02", provider: { _ in DiskSpaceInfo(totalBytes: 1000, availableBytes: 100) })
    smartDirtySync.updateMetadata(FileMetadata(fileId: "/smart-dirty.txt", name: "smart-dirty.txt", parentId: "ROOT", isDirectory: false, syncStatus: .pendingUpload))
    try smartDirtySvc.cacheFile(fileId: "/smart-dirty.txt", data: Data("smart-dirty-payload!".utf8))
    try smartDirtySvc.cleanupIfNeeded()
    try checkT(smartDirtySvc.isCached(fileId: "/smart-dirty.txt"), "T-02", "pendingUpload file survives smart low-disk cleanup")

    // T-03: same trigger keeps a pinned file and the child of a pinned directory.
    let (smartPinSvc, _) = makeSmartService("smart_t03", provider: { _ in DiskSpaceInfo(totalBytes: 1000, availableBytes: 100) })
    smartPinSvc.pinFile(fileId: "/smart-pinned.bin")
    try smartPinSvc.cacheFile(fileId: "/smart-pinned.bin", data: Data("smart-pinned-payload!".utf8))
    smartPinSvc.pinFile(fileId: "/smart-vault-dir")
    try smartPinSvc.cacheFile(fileId: "/smart-vault-dir/child.bin", data: Data("smart-child-payload!".utf8))
    try smartPinSvc.cleanupIfNeeded()
    try checkT(smartPinSvc.isCached(fileId: "/smart-pinned.bin"), "T-03", "pinned file survives smart low-disk cleanup")
    try checkT(smartPinSvc.isCached(fileId: "/smart-vault-dir/child.bin"), "T-03", "child of pinned directory survives smart low-disk cleanup")

    // T-04: negative — healthy 90% free never triggers; clean file kept.
    let (healthySvc, healthySync) = makeSmartService("smart_t04", provider: { _ in DiskSpaceInfo(totalBytes: 1000, availableBytes: 900) })
    healthySync.updateMetadata(FileMetadata(fileId: "/healthy.txt", name: "healthy.txt", parentId: "ROOT", isDirectory: false, syncStatus: .synced, etag: "etag-healthy-1", downloadProgress: 1.0))
    try healthySvc.cacheFile(fileId: "/healthy.txt", data: Data("healthy-payload!".utf8))
    try healthySvc.cleanupIfNeeded()
    try checkT(healthySvc.isCached(fileId: "/healthy.txt"), "T-04", "clean file kept when free space healthy (90% >= 15%)")

    // T-05: boundary — exactly 15.0% free does not trigger (strict < comparison).
    let (boundarySvc, boundarySync) = makeSmartService("smart_t05", provider: { _ in DiskSpaceInfo(totalBytes: 1000, availableBytes: 150) })
    boundarySync.updateMetadata(FileMetadata(fileId: "/boundary.txt", name: "boundary.txt", parentId: "ROOT", isDirectory: false, syncStatus: .synced, etag: "etag-boundary-1", downloadProgress: 1.0))
    try boundarySvc.cacheFile(fileId: "/boundary.txt", data: Data("boundary-payload!".utf8))
    try boundarySvc.cleanupIfNeeded()
    try checkT(boundarySvc.isCached(fileId: "/boundary.txt"), "T-05", "exactly at threshold (15.0%) does not trigger smart cleanup (strict <)")

    // T-06: fail-safe — zero reported total space never triggers; unprotected zero-byte file kept.
    let (failSafeSvc, _) = makeSmartService("smart_t06", provider: { _ in DiskSpaceInfo(totalBytes: 0, availableBytes: 0) })
    try failSafeSvc.cacheFile(fileId: "/zero.txt", data: Data())
    try failSafeSvc.cleanupIfNeeded()
    try checkT(failSafeSvc.isCached(fileId: "/zero.txt"), "T-06", "fail-safe: zero reported disk space never triggers smart cleanup")

    // T-10: 100MB floor — tiny deficit still frees up to max(deficit, 100MB) target, so both clean files are evicted.
    let t10Box = CacheRegressionDiskSpaceBox(DiskSpaceInfo(totalBytes: 1000, availableBytes: 900))
    let (floorSvc, floorSync) = makeSmartService("smart_t10", provider: { _ in t10Box.value })
    floorSync.updateMetadata(FileMetadata(fileId: "/floor-a.txt", name: "floor-a.txt", parentId: "ROOT", isDirectory: false, syncStatus: .synced, etag: "etag-floor-a", downloadProgress: 1.0))
    floorSync.updateMetadata(FileMetadata(fileId: "/floor-b.txt", name: "floor-b.txt", parentId: "ROOT", isDirectory: false, syncStatus: .synced, etag: "etag-floor-b", downloadProgress: 1.0))
    try floorSvc.cacheFile(fileId: "/floor-a.txt", data: Data("floor-a-payload!".utf8))
    try floorSvc.cacheFile(fileId: "/floor-b.txt", data: Data("floor-b-payload!".utf8))
    t10Box.value = DiskSpaceInfo(totalBytes: 1000, availableBytes: 10) // 1% free: deficit = 140 bytes, target raised to 100MB
    try floorSvc.cleanupIfNeeded()
    try checkT(!floorSvc.isCached(fileId: "/floor-a.txt") && !floorSvc.isCached(fileId: "/floor-b.txt"), "T-10", "100MB floor: tiny deficit evicts both clean files (target max(deficit, 100MB))")

    // T-11: static anchors — smart branch consumes injected seam; appex observes cacheChanged → evictItem + signalEnumeratorDebounced.
    let evictionSource = try String(contentsOf: repoRoot.appendingPathComponent("Sources/CloudDriveCache/CacheService+Eviction.swift"), encoding: .utf8)
    try checkT(evictionSource.contains("diskSpaceProvider("), "T-11", "smart branch consumes injected diskSpaceProvider seam")
    let fpSource = try String(contentsOf: repoRoot.appendingPathComponent("Sources/CloudDriveFileProvider/FileProviderExtension.swift"), encoding: .utf8)
    try checkT(fpSource.contains("net.aabg.CloudDrive.cacheChanged") && fpSource.contains("evictItem") && fpSource.contains("signalEnumeratorDebounced"), "T-11", "appex observes cacheChanged and evicts via evictItem + signalEnumeratorDebounced")

    // T-12: exercise the real default disk provider on either side of the configured threshold.
    let (defaultSvc, defaultSync) = makeSmartService("smart_t12")
    let measuredSpace = DiskSpaceHelper.currentDiskSpace(at: root)
    let expectsEviction = measuredSpace.totalBytes > 0 && measuredSpace.freePercentage < 15
    defaultSync.updateMetadata(FileMetadata(fileId: "/default-clean.txt", name: "default-clean.txt", parentId: "ROOT", isDirectory: false, syncStatus: .synced, etag: "etag-default-1", downloadProgress: 1.0))
    try defaultSvc.cacheFile(fileId: "/default-clean.txt", data: Data("default-clean-payload!".utf8))
    try defaultSvc.cleanupIfNeeded()
    try checkT(defaultSvc.isCached(fileId: "/default-clean.txt") == !expectsEviction,
               "T-12", "default construction follows real disk capacity (\(measuredSpace.freePercentage)% free)")

    // MARK: - REQ001-C.3.4 驱逐路径验证（c34_ 键空间）
    // 验证硬化型：Cache 层 E.1.1 已闭（d64ab78 gate 4/4），本 section 补强 FP 层端对端证据。
    // 断言清单（分析 §7）：T-1~T-4 静态接线锚 / T-5 通知契约动态 / T-6 交叉引用 E.1.1 / T-7 静态-缺陷登记 / T-8 contentPolicy 静态锚 / T-9 注释锚
    // T-10 手动挂 H-03（真机驱逐→访达云朵+再下载），非自动判定。
    func checkC34(_ condition: Bool, _ testId: String, _ message: String) throws {
        try check(condition, "\(testId): \(message)")
        print("  ✅ [C34-Evict] PASSED: \(testId) \(message)")
    }

    // T-1：handleCacheChange 接线 "eviction"→manager.evictItem；换键文件必须解析当前内容、沿用稳定 FP 标识，禁止 raw ID 兜底。
    let fpExtSource = try String(contentsOf: repoRoot.appendingPathComponent("Sources/CloudDriveFileProvider/FileProviderExtension.swift"), encoding: .utf8)
    try checkC34(fpExtSource.contains("let resolvedId = try vfs.resolveCurrentItemIdentifier(fileId)")
                 && fpExtSource.contains("let identifier = try fileProviderIdentifier(for: resolvedId)")
                 && fpExtSource.contains("manager?.evictItem(identifier: identifier)")
                 && !fpExtSource.contains("resolveCurrentItemIdentifier(fileId)) ?? fileId"),
                 "T-1", "handleCacheChange wires eviction kind to manager.evictItem with a throwing stable-identifier mapping and no raw-ID fallback")

    // T-2：观察者注册 "net.aabg.CloudDrive.cacheChanged"→handleCacheChange（FP:155-156 跨进程接收点）
    try checkC34(fpExtSource.contains(#"addObserver(forName: NSNotification.Name("net.aabg.CloudDrive.cacheChanged")"#) && fpExtSource.contains("handleCacheChange(note)"), "T-2", "appex observes distributed cacheChanged and dispatches to handleCacheChange")

    // T-3：performSecureEvict 接线 actionSecureEvict + CacheService 安全入口 + manager.evictItem。
    let customActionSource = try String(contentsOf: repoRoot.appendingPathComponent("Sources/CloudDriveFileProvider/Operations/FileProviderExtension+CustomAction.swift"), encoding: .utf8)
    let secureEvictSections = customActionSource.components(separatedBy: "private func performSecureEvict")
    let secureEvictSource = secureEvictSections.count > 1
        ? secureEvictSections[1].components(separatedBy: "// MARK: - 3.")[0]
        : ""
    try checkC34(customActionSource.contains("actionSecureEvict") && secureEvictSource.contains("try self.cacheManager.secureEvictFile") && secureEvictSource.contains("manager.evictItem(identifier: itemIdentifier)"), "T-3", "performSecureEvict wires actionSecureEvict -> leased CacheService eviction + manager.evictItem")

    // T-3A: Finder only publishes actions declared with the documented keys and
    // an activation predicate; the old Identifier/Title dictionaries are ignored.
    let infoPlistURL = repoRoot.appendingPathComponent("Sources/CloudDriveFileProvider/Info.plist")
    let infoPlist = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoPlistURL), format: nil) as? [String: Any]
    let providerExtension = infoPlist?["NSExtension"] as? [String: Any]
    let providerActions = providerExtension?["NSExtensionFileProviderActions"] as? [[String: Any]]
    let visibleActionIds = Set((providerActions ?? []).compactMap { $0["NSExtensionFileProviderActionIdentifier"] as? String })
    try checkC34(visibleActionIds == ["net.aabg.CloudDrive.action.pin", "net.aabg.CloudDrive.action.unpin",
        "net.aabg.CloudDrive.action.excludeFromSync", "net.aabg.CloudDrive.action.resumeSync"], "T-3M", "Only retention and explicit versioned ignore actions are declared; destructive and duplicate actions remain absent")

    // T-4：通知发布 kind="eviction" + 分布式名匹配观察侧（NotifSvc:9/19 == FP:155 跨进程契约）
    let notifSource = try String(contentsOf: repoRoot.appendingPathComponent("Sources/CloudDriveCache/Notification/CacheNotificationService.swift"), encoding: .utf8)
    try checkC34(notifSource.contains(#"kind: "eviction""#) && notifSource.contains("net.aabg.CloudDrive.cacheChanged"), "T-4", "CacheNotificationService posts eviction kind + distributed name matches appex observer")

    // T-5：通知契约动态——evictFile on synced 清洁文件 → NotificationCenter "CloudDriveCacheDidEvictItem" kind=="eviction" && fileId 非 nil
    // 负路径响亮失败：若通知未发布（evictFile 抛错或未 post），c34Notes 为空 → checkC34 抛错。
    let (c34Notify, c34NotifySync) = makeService("c34_notify", maximum: 8)
    c34NotifySync.updateMetadata(FileMetadata(fileId: "/c34_notify.txt", name: "c34_notify.txt", parentId: "ROOT", isDirectory: false, syncStatus: .synced, etag: "etag-c34-1", downloadProgress: 1.0))
    try c34Notify.cacheFile(fileId: "/c34_notify.txt", data: Data("c34_notify_payload!".utf8))
    var c34Notes: [(kind: String?, fileId: String?)] = []
    let c34Observer = NotificationCenter.default.addObserver(forName: NSNotification.Name("CloudDriveCacheDidEvictItem"), object: nil, queue: nil) { note in
        c34Notes.append((note.userInfo?["kind"] as? String, note.userInfo?["fileId"] as? String))
    }
    defer { NotificationCenter.default.removeObserver(c34Observer) }
    try c34Notify.evictFile(fileId: "/c34_notify.txt")
    try checkC34(c34Notes.contains { $0.kind == "eviction" && $0.fileId == "/c34_notify.txt" }, "T-5", "evictFile posts eviction notification with kind + fileId (Cache->FP contract)")

    // T-6：交叉引用 E.1.1 T-13/T-14/T-16 锚仍在（不重测，只锁引用存在）。
    // 锚=E.1.1 三条 checkT 调用的 (ID+message) 对（L249 T-16 / L251 T-13 / L254 T-14）。
    // 防恒真设计（reviewer 🟡-1 返修）：anchor 用拼接构造，T-6 本行只含两半字面量，
    // 连续 anchor 串仅出现于 E.1.1 真实锚行。T-13 须带 ID 前缀：L346(T-09) message
    // 为 smart eviction... 前缀同文，纯 message 串非 E.1.1 独有，靠 ID 区分。
    let cacheRegressionSource = try String(contentsOf: repoRoot.appendingPathComponent("Tests/CloudDriveCoreTests/Cache/CacheRegression.swift"), encoding: .utf8)
    let c34T16Anchor = "\"T-16\", \"synced clean file with no pending ops" + " is evicted under quota pressure"
    let c34T13Anchor = "\"T-13\", \"eviction writes back sync_metadata" + " synced→cloudOnly with downloadProgress=0"
    let c34T14Anchor = "\"T-14\", \"re-download after eviction" + " returns fresh bytes"
    try checkC34(cacheRegressionSource.contains(c34T16Anchor) && cacheRegressionSource.contains(c34T13Anchor) && cacheRegressionSource.contains(c34T14Anchor), "T-6", "E.1.1 cross-ref (ID+message) anchors present (T-13/T-14/T-16 not re-tested)")

    // T-7：EVICT-01/DEF-188 修复锚——FP 不得 unpin、写零、吞错或自行翻转状态；
    // 子项与 NSFileProviderManager 的错误必须经 async throws 向上传播。
    try checkC34(!secureEvictSource.contains("unpinFile") && !secureEvictSource.contains("FileHandle") && !secureEvictSource.contains("try?") && !secureEvictSource.contains("metadata.syncStatus = .cloudOnly") && secureEvictSource.contains("try await evictSingleFile") && secureEvictSource.contains("continuation.resume(throwing: error)"), "T-7", "secure eviction has no pre-lease byte damage, swallowed errors or unconditional metadata flip")

    // T-8：contentPolicy .downloadLazily 静态锚——声明 lazy hydration，授权系统 LRU 驱逐（FileProviderItem:206）
    let fpItemSource = try String(contentsOf: repoRoot.appendingPathComponent("Sources/CloudDriveFileProvider/Items/FileProviderItem.swift"), encoding: .utf8)
    try checkC34(fpItemSource.contains(".downloadLazily"), "T-8", "contentPolicy declares lazy hydration permitting system LRU eviction")

    // T-9：注释锚——isProtected 脏态保护（E.1.1 T-18 已 require status != .synced && != .cloudOnly，本任务仅注释锚不重复 require）
    // C.3.4 cross-ref: E.1.1 T-18 (isProtected status != .synced && status != .cloudOnly)
    // T-10 manual: real-device evict -> Finder cloud icon + re-download (system API manager.evictItem + Finder 渲染不可单测，挂 H-03)

    // MARK: - EVICT-01 / DEF-188 fail-closed Secure Evict

    func checkEVICT(_ condition: Bool, _ testId: String, _ message: String) throws {
        try check(condition, "\(testId): \(message)")
        print("  ✅ [EVICT-01] PASSED: \(testId) \(message)")
    }
    func makeSecureService(_ folder: String) -> (CacheService, SyncManager, CacheRegressionEvictionStorage) {
        let directory = root.appendingPathComponent(folder)
        let sync = SyncManager(service: SyncService(
            metadataStore: SyncMetadataStore(metadataURL: directory.appendingPathComponent("sync.json")),
            queue: OfflineSyncQueue(queueURL: directory.appendingPathComponent("queue.json")),
            networkMonitor: CacheRegressionNetwork(),
            automaticallyProcessesQueue: false, notifiesFileProvider: false
        ))
        let storage = CacheRegressionEvictionStorage(
            underlying: CacheDiskStorage(cacheDirectory: directory.appendingPathComponent("Files"))
        )
        let service = CacheService(
            storage: storage,
            metadataStore: CacheMetadataStore(metadataURL: directory.appendingPathComponent("cache.json")),
            notifier: CacheNotificationService(vaultId: "evict-regression"),
            syncManager: sync,
            maximumCacheSize: 1024 * 1024
        )
        return (service, sync, storage)
    }
    func captureEvictionError(_ body: () throws -> Void) -> Error? {
        do { try body(); return nil } catch { return error }
    }

    var evictNotes: [String] = []
    let evictObserver = NotificationCenter.default.addObserver(
        forName: NSNotification.Name("CloudDriveCacheDidEvictItem"), object: nil, queue: nil
    ) { note in
        if note.userInfo?["kind"] as? String == "eviction", let fileId = note.userInfo?["fileId"] as? String {
            evictNotes.append(fileId)
        }
    }
    defer { NotificationCenter.default.removeObserver(evictObserver) }

    // E-01: every protected class is rejected before storage.remove, with exact
    // bytes and all eviction-controlled metadata fields preserved.
    let (protectedSvc, protectedSync, protectedStorage) = makeSecureService("evict_protected")
    let protectedStates: [(String, SyncStatus)] = [
        ("/evict_dirty", .pendingUpload),
        ("/evict_conflict", .conflict),
        ("/evict_uploading", .uploading),
        ("/evict_pending_delete", .pendingDelete),
    ]
    var protectedIds: [String] = []
    for (fileId, status) in protectedStates {
        protectedIds.append(fileId)
        let bytes = Data("protected \(status.rawValue) bytes".utf8)
        let path = protectedSvc.localPath(for: fileId)
        let original = FileMetadata(
            fileId: fileId, name: String(fileId.dropFirst()), parentId: "ROOT", isDirectory: false,
            syncStatus: status, localPath: path.path, remotePath: fileId,
            size: Int64(bytes.count), etag: "protected-etag", downloadProgress: 0.625
        )
        try protectedSync.updateMetadataPersistent(original)
        try protectedSvc.cacheFile(fileId: fileId, data: bytes)
        let error = captureEvictionError { try protectedSvc.secureEvictFile(fileId: fileId) }
        let after = try protectedSync.getMetadataPersistent(fileId: fileId)
        try checkEVICT((error as? CocoaError)?.code == .fileWriteNoPermission, "E-01", "\(status.rawValue) secure eviction is rejected")
        try checkEVICT(try protectedSvc.readCachedFile(fileId: fileId) == bytes, "E-01", "\(status.rawValue) bytes remain byte-for-byte intact")
        try checkEVICT(after?.syncStatus == status && after?.localPath == path.path && after?.downloadProgress == 0.625, "E-01", "\(status.rawValue) status/localPath/progress remain unchanged")
    }

    let pinnedId = "/evict_pinned"
    protectedIds.append(pinnedId)
    let pinnedBytes = Data("pinned clean bytes".utf8)
    let pinnedPath = protectedSvc.localPath(for: pinnedId)
    try protectedSync.updateMetadataPersistent(FileMetadata(
        fileId: pinnedId, name: "evict_pinned", parentId: "ROOT", isDirectory: false,
        syncStatus: .synced, localPath: pinnedPath.path, remotePath: pinnedId,
        size: Int64(pinnedBytes.count), etag: "pinned-etag", downloadProgress: 1
    ))
    try protectedSvc.cacheFile(fileId: pinnedId, data: pinnedBytes)
    protectedSvc.pinFile(fileId: pinnedId)
    let pinnedError = captureEvictionError { try protectedSvc.secureEvictFile(fileId: pinnedId) }
    let pinnedAfter = try protectedSync.getMetadataPersistent(fileId: pinnedId)
    try checkEVICT((pinnedError as? CocoaError)?.code == .fileWriteNoPermission, "E-02", "pinned clean file cannot be unpinned and evicted by the secure action")
    try checkEVICT(protectedSvc.effectivePolicy(fileId: pinnedId) == .pinned && (try protectedSvc.readCachedFile(fileId: pinnedId)) == pinnedBytes, "E-02", "pin policy and bytes survive rejected eviction")
    try checkEVICT(pinnedAfter?.syncStatus == .synced && pinnedAfter?.localPath == pinnedPath.path && pinnedAfter?.downloadProgress == 1, "E-02", "pinned metadata is not flipped")

    let leasedId = "/evict_leased"
    protectedIds.append(leasedId)
    let leasedBytes = Data("active lease clean bytes".utf8)
    let leasedPath = protectedSvc.localPath(for: leasedId)
    try protectedSync.updateMetadataPersistent(FileMetadata(
        fileId: leasedId, name: "evict_leased", parentId: "ROOT", isDirectory: false,
        syncStatus: .synced, localPath: leasedPath.path, remotePath: leasedId,
        size: Int64(leasedBytes.count), etag: "leased-etag", downloadProgress: 1
    ))
    try protectedSvc.cacheFile(fileId: leasedId, data: leasedBytes)
    protectedSvc.beginAccess(fileId: leasedId)
    let leasedError = captureEvictionError { try protectedSvc.secureEvictFile(fileId: leasedId) }
    protectedSvc.endAccess(fileId: leasedId)
    let leasedAfter = try protectedSync.getMetadataPersistent(fileId: leasedId)
    try checkEVICT((leasedError as? CocoaError)?.code == .fileWriteNoPermission, "E-03", "active content lease rejects secure eviction")
    try checkEVICT(try protectedSvc.readCachedFile(fileId: leasedId) == leasedBytes, "E-03", "active lease bytes remain intact")
    try checkEVICT(leasedAfter?.syncStatus == .synced && leasedAfter?.localPath == leasedPath.path, "E-03", "active lease metadata remains synced and locally addressable")
    try checkEVICT(protectedStorage.removeAttempts.isEmpty, "E-04", "no protected request reaches physical deletion")
    try checkEVICT(evictNotes.contains { protectedIds.contains($0) } == false, "E-05", "rejected protected requests emit no success eviction notification")

    // E-06: a clean synced file is physically removed before the durable
    // cloudOnly/localPath=nil/downloadProgress=0 transition; a later download
    // can publish and read fresh content at the same logical path.
    let (cleanSvc, cleanSync, cleanStorage) = makeSecureService("evict_clean")
    let cleanId = "/evict_clean.txt"
    let cleanBytes = Data("confirmed clean remote replica".utf8)
    let cleanPath = cleanSvc.localPath(for: cleanId)
    let cleanOriginal = FileMetadata(
        fileId: cleanId, name: "evict_clean.txt", parentId: "ROOT", isDirectory: false,
        syncStatus: .synced, localPath: cleanPath.path, remotePath: cleanId,
        size: Int64(cleanBytes.count), etag: "clean-etag", downloadProgress: 1
    )
    try cleanSync.updateMetadataPersistent(cleanOriginal)
    try cleanSvc.cacheFile(fileId: cleanId, data: cleanBytes)
    try cleanSvc.secureEvictFile(fileId: cleanId)
    let cleanAfter = try cleanSync.getMetadataPersistent(fileId: cleanId)
    try checkEVICT(!cleanSvc.isCached(fileId: cleanId) && cleanStorage.removeAttempts == [cleanId] && cleanStorage.physicalRemovals == [cleanId], "E-06", "clean secure eviction confirms exactly one physical cache removal")
    try checkEVICT(cleanAfter?.syncStatus == .cloudOnly && cleanAfter?.localPath == nil && cleanAfter?.downloadProgress == 0, "E-07", "successful eviction persists cloudOnly, clears localPath and resets progress")
    try checkEVICT(evictNotes.filter { $0 == cleanId }.count == 1, "E-08", "successful clean eviction emits exactly one success notification")

    // Repeating the public action reaches storage again, but production's
    // missing-path remove is a no-op rather than a second physical unlink.
    try cleanSvc.secureEvictFile(fileId: cleanId)
    let repeatedCleanAfter = try cleanSync.getMetadataPersistent(fileId: cleanId)
    try checkEVICT(!cleanSvc.isCached(fileId: cleanId) && cleanStorage.removeAttempts == [cleanId, cleanId] && cleanStorage.physicalRemovals == [cleanId], "E-06R", "cloudOnly repeat succeeds without an additional physical deletion")
    try checkEVICT(repeatedCleanAfter?.syncStatus == .cloudOnly && repeatedCleanAfter?.localPath == nil && repeatedCleanAfter?.downloadProgress == 0, "E-07R", "cloudOnly repeat preserves cloudOnly/localPath=nil/downloadProgress=0")
    try checkEVICT(evictNotes.filter { $0 == cleanId }.count == 2, "E-08R", "two successful calls emit one notification each, never a duplicate within one call")

    let evictFreshBytes = Data("fresh rehydrated content".utf8)
    var rehydrated = cleanOriginal
    rehydrated.size = Int64(evictFreshBytes.count)
    try cleanSync.updateMetadataPersistent(rehydrated)
    try cleanSvc.cacheFile(fileId: cleanId, data: evictFreshBytes)
    try checkEVICT(cleanSvc.isCached(fileId: cleanId) && cleanSvc.localPath(for: cleanId) == cleanPath, "E-09", "rehydration recreates the same logical content path")
    try checkEVICT(try cleanSvc.readCachedFile(fileId: cleanId) == evictFreshBytes, "E-10", "rehydrated bytes are readable and were not damaged by prior eviction")

    // E-11/E-12: neither a thrown unlink nor a false successful unlink may flip
    // metadata or publish a success signal. Both preserve recoverable bytes.
    let (failureSvc, failureSync, failureStorage) = makeSecureService("evict_delete_failure")
    let failureId = "/evict_delete_failure.txt"
    let failureBytes = Data("recoverable bytes after failed eviction".utf8)
    let failurePath = failureSvc.localPath(for: failureId)
    let failureOriginal = FileMetadata(
        fileId: failureId, name: "evict_delete_failure.txt", parentId: "ROOT", isDirectory: false,
        syncStatus: .synced, localPath: failurePath.path, remotePath: failureId,
        size: Int64(failureBytes.count), etag: "failure-etag", downloadProgress: 1
    )
    try failureSync.updateMetadataPersistent(failureOriginal)
    try failureSvc.cacheFile(fileId: failureId, data: failureBytes)

    failureStorage.failingRemoveIds.insert(failureId)
    let removeError = captureEvictionError { try failureSvc.secureEvictFile(fileId: failureId) }
    let removeFailureAfter = try failureSync.getMetadataPersistent(fileId: failureId)
    try checkEVICT((removeError as? CocoaError)?.code == .fileWriteUnknown && failureStorage.removeAttempts == [failureId], "E-11", "physical deletion failure propagates to the caller")
    try checkEVICT(try failureSvc.readCachedFile(fileId: failureId) == failureBytes, "E-11", "thrown deletion failure retains original bytes")
    try checkEVICT(removeFailureAfter?.syncStatus == .synced && removeFailureAfter?.localPath == failurePath.path && removeFailureAfter?.downloadProgress == 1, "E-11", "thrown deletion failure retains original metadata")

    failureStorage.failingRemoveIds.remove(failureId)
    failureStorage.ignoredRemoveIds.insert(failureId)
    let noOpError = captureEvictionError { try failureSvc.secureEvictFile(fileId: failureId) }
    let noOpAfter = try failureSync.getMetadataPersistent(fileId: failureId)
    try checkEVICT((noOpError as? CocoaError)?.code == .fileWriteUnknown && failureStorage.removeAttempts == [failureId, failureId], "E-12", "success-without-unlink is detected and returned as failure")
    try checkEVICT(try failureSvc.readCachedFile(fileId: failureId) == failureBytes, "E-12", "false deletion success retains original bytes")
    try checkEVICT(noOpAfter?.syncStatus == .synced && noOpAfter?.localPath == failurePath.path && noOpAfter?.downloadProgress == 1, "E-12", "false deletion success cannot forge cloudOnly state")
    try checkEVICT(!evictNotes.contains(failureId), "E-13", "failed deletion paths emit no success eviction notification")

    print("  ✅ Cache regression: \(checks) checks passed")
}
