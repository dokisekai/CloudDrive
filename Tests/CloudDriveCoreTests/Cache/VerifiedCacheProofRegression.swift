import Foundation
import CloudDriveCache
import CloudDriveContracts
import CloudDriveSync
import CloudDriveSupport
import CloudDrivePersistence

private struct VerifiedCacheProofFailure: Error { let message: String }
private final class VerifiedCacheProofNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .offline
    let isOnline = false
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

/// Exercise the same facade used by Finder/VFS against only disposable storage.
func runVerifiedCacheProofRegressionTests() throws {
    func require(_ value: Bool, _ message: String) throws {
        if !value { throw VerifiedCacheProofFailure(message: message) }
    }
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("verified-cache-proof-" + UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let sync = SyncManager(service: SyncService(
        metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("sync.json")),
        queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.json")),
        networkMonitor: VerifiedCacheProofNetwork(), automaticallyProcessesQueue: false, notifiesFileProvider: false))
    let cache = CacheManager(service: CacheService(
        storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("files")),
        metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("cache.json")),
        notifier: CacheNotificationService(vaultId: "verified-cache-proof-fixture"),
        syncManager: sync, maximumCacheSize: 1024 * 1024,
        diskSpaceProvider: { _ in DiskSpaceInfo(totalBytes: 1_000_000_000, availableBytes: 900_000_000) }))
    let source = root.appendingPathComponent("source")
    let payload = Data("proof-bytes".utf8)
    let size = Int64(payload.count)
    try payload.write(to: source)
    let verifiedId = "/verified"
    try cache.cacheFile(fileId: verifiedId, from: source, confirmedETag: "revision")
    try require(cache.hasVerifiedLocalCache(fileId: verifiedId, confirmedETag: "\"revision\"", expectedSize: size),
                "Bare/quoted strong validators must match")
    let result = try cache.withVerifiedLocalCache(fileId: verifiedId, confirmedETag: "\"revision\"", expectedSize: size) {
        try Data(contentsOf: $0)
    }
    try require(result == payload, "Verified cache delivers exact bytes")
    try require(!cache.hasVerifiedLocalCache(fileId: verifiedId, confirmedETag: "W/\"revision\"", expectedSize: size), "Weak validator is never proof")
    try require(!cache.hasVerifiedLocalCache(fileId: verifiedId, confirmedETag: "revision", expectedSize: size + 1), "Length mismatch is never proof")
    try require(!cache.hasVerifiedLocalCache(fileId: verifiedId, confirmedETag: "other", expectedSize: size), "Different tag is never proof")

    let path = cache.localPath(for: verifiedId)
    guard let previous = try fm.attributesOfItem(atPath: path.path)[.modificationDate] as? Date else {
        throw VerifiedCacheProofFailure(message: "Fixture missing modification date")
    }
    // Tamper in place while restoring the old mtime; ctime must still invalidate.
    Thread.sleep(forTimeInterval: 0.02)
    let handle = try FileHandle(forWritingTo: path)
    try handle.write(contentsOf: Data(repeating: 90, count: Int(size)))
    try handle.close()
    try fm.setAttributes([.modificationDate: previous], ofItemAtPath: path.path)
    let changed = try cache.withVerifiedLocalCache(fileId: verifiedId, confirmedETag: "revision", expectedSize: size) { try Data(contentsOf: $0) }
    try require(changed == nil && fm.fileExists(atPath: path.path), "Same-inode same-size edit invalidates proof without deleting bytes")

    let oldId = "/old"
    try cache.cacheFile(fileId: oldId, data: payload)
    try require(!cache.hasVerifiedLocalCache(fileId: oldId, confirmedETag: "revision", expectedSize: size), "Legacy/no-proof bytes must not become clean")
    try require(cache.isCached(fileId: oldId), "No-proof bytes are retained")

    let pendingId = "/pending"
    try cache.cacheFile(fileId: pendingId, from: source)
    let generation = Date()
    cache.bindAcceptedGeneration(fileId: pendingId, modifiedAt: generation)
    try sync.updateMetadataPersistent(FileMetadata(fileId: pendingId, name: "pending", parentId: "ROOT",
        isDirectory: false, syncStatus: .pendingUpload, localPath: cache.localPath(for: pendingId).path,
        remotePath: pendingId, size: size, localModifiedAt: generation))
    let pending = try cache.withVerifiedLocalGeneration(fileId: pendingId, expectedModifiedAt: generation, expectedSize: size) {
        try Data(contentsOf: $0)
    }
    try require(pending == payload, "Accepted dirty generation yields exact cache bytes")
    let wrongGeneration = try cache.withVerifiedLocalGeneration(fileId: pendingId, expectedModifiedAt: generation.addingTimeInterval(1), expectedSize: size) { try Data(contentsOf: $0) }
    try require(wrongGeneration == nil && cache.isCached(fileId: pendingId), "Stale local generation must be denied without deletion")
    try require(!cache.promoteVerifiedCache(fileId: pendingId, confirmedETag: "uploaded", uploadedSHA256: String(repeating: "0", count: 64), expectedSize: size), "Wrong upload hash cannot grant remote proof")
    try require(cache.promoteVerifiedCache(fileId: pendingId, confirmedETag: "uploaded", uploadedSHA256: CacheDiskStorage.computeSHA256(of: payload), expectedSize: size), "Exact immutable upload hash can grant proof")
    let stillDirty = try cache.withVerifiedLocalCache(fileId: pendingId, confirmedETag: "uploaded", expectedSize: size) { try Data(contentsOf: $0) }
    try require(stillDirty == nil && cache.isCached(fileId: pendingId), "Remote proof does not override a pending local write")
    // Model real pre-v2 cache rows directly in the isolated original database.
    let index = SQLiteConnection(dbPath: root.appendingPathComponent("content-index.db"))
    try index.execute(sql: "CREATE TABLE IF NOT EXISTS content_index(file_id TEXT PRIMARY KEY, hash TEXT NOT NULL, etag TEXT, generation REAL, inode INTEGER NOT NULL, modified REAL NOT NULL, size INTEGER NOT NULL);")
    func seedLegacy(_ id: String, hash: String, tag: String?, generation: Date? = nil) throws {
        let attrs = try fm.attributesOfItem(atPath: cache.localPath(for: id).path)
        guard let inode = (attrs[.systemFileNumber] as? NSNumber)?.int64Value,
              let modified = attrs[.modificationDate] as? Date,
              let length = (attrs[.size] as? NSNumber)?.int64Value else {
            throw VerifiedCacheProofFailure(message: "Legacy fixture attributes missing")
        }
        let row = try SQLiteStatement(db: index.getHandle(), sql: "INSERT INTO content_index VALUES(?, ?, ?, ?, ?, ?, ?);")
        row.bindText(String(id.dropFirst()), at: 1)
        row.bindText(hash, at: 2)
        row.bindOptionalText(tag, at: 3)
        if let generation { row.bindDouble(generation.timeIntervalSince1970, at: 4) } else { row.bindNull(at: 4) }
        row.bindInt64(inode, at: 5)
        row.bindDouble(modified.timeIntervalSince1970, at: 6)
        row.bindInt64(length, at: 7)
        try require(row.stepResult() == .done, "Legacy fixture row could not be written")
    }
    let sha = CacheDiskStorage.computeSHA256(of: payload)
    let legacyId = "/legacy-verified"
    try cache.cacheFile(fileId: legacyId, data: payload)
    try seedLegacy(legacyId, hash: sha, tag: "\"legacy-revision\"")
    try require(!cache.hasVerifiedLocalCache(fileId: legacyId, confirmedETag: "legacy-revision", expectedSize: size),
                "UI hint must not hash or upgrade legacy proof")
    let legacyVerified = try cache.withVerifiedLocalCache(fileId: legacyId, confirmedETag: "legacy-revision", expectedSize: size) { try Data(contentsOf: $0) }
    try require(legacyVerified == payload, "Trusted legacy proof upgrades after byte verification")
    try require(cache.hasVerifiedLocalCache(fileId: legacyId, confirmedETag: "legacy-revision", expectedSize: size),
                "Successful upgrade stores reusable v2 proof")

    let badId = "/legacy-bad-hash"
    try cache.cacheFile(fileId: badId, data: payload)
    try seedLegacy(badId, hash: String(repeating: "0", count: 64), tag: "legacy-revision")
    let bad = try cache.withVerifiedLocalCache(fileId: badId, confirmedETag: "legacy-revision", expectedSize: size) { try Data(contentsOf: $0) }
    try require(bad == nil && cache.isCached(fileId: badId), "Invalid legacy hash remains an untouched cache miss")
    let weakId = "/legacy-weak"
    try cache.cacheFile(fileId: weakId, data: payload)
    try seedLegacy(weakId, hash: sha, tag: "W/\"legacy-revision\"")
    let weak = try cache.withVerifiedLocalCache(fileId: weakId, confirmedETag: "legacy-revision", expectedSize: size) { try Data(contentsOf: $0) }
    try require(weak == nil && cache.isCached(fileId: weakId), "Weak legacy ETag never upgrades")

    let dirtyLegacyId = "/legacy-dirty"
    let dirtyGeneration = Date()
    try cache.cacheFile(fileId: dirtyLegacyId, data: payload)
    try seedLegacy(dirtyLegacyId, hash: sha, tag: nil, generation: dirtyGeneration)
    try sync.updateMetadataPersistent(FileMetadata(fileId: dirtyLegacyId, name: "legacy-dirty", parentId: "ROOT",
        isDirectory: false, syncStatus: .pendingUpload, localPath: cache.localPath(for: dirtyLegacyId).path,
        remotePath: dirtyLegacyId, size: size, localModifiedAt: dirtyGeneration))
    try require(!cache.hasVerifiedLocalGeneration(fileId: dirtyLegacyId, expectedModifiedAt: dirtyGeneration, expectedSize: size),
                "Generation UI hint cannot upgrade legacy proof")
    let dirtyLegacy = try cache.withVerifiedLocalGeneration(fileId: dirtyLegacyId, expectedModifiedAt: dirtyGeneration, expectedSize: size) { try Data(contentsOf: $0) }
    try require(dirtyLegacy == payload, "Trusted legacy local generation upgrades without blessing a remote revision")

    let bigId = "/legacy-large"
    let bigPath = cache.localPath(for: bigId)
    try fm.createDirectory(at: bigPath.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data().write(to: bigPath)
    let large = try FileHandle(forWritingTo: bigPath)
    let oversized = Int64(128 * 1024 * 1024 + 1)
    try large.truncate(atOffset: UInt64(oversized)); try large.close()
    try seedLegacy(bigId, hash: String(repeating: "0", count: 64), tag: "large")
    let tooBig = try cache.withVerifiedLocalCache(fileId: bigId, confirmedETag: "large", expectedSize: oversized) { try Data(contentsOf: $0) }
    try require(tooBig == nil && cache.isCached(fileId: bigId), "Oversized legacy cache is preserved without initial full hashing")
    // System-first migration must not drive native eviction or lose pending bytes.
    let replicaId = "/confirmed-replica"
    try cache.cacheFile(fileId: replicaId, from: source, confirmedETag: "\"confirmed\"")
    try sync.updateMetadataPersistent(FileMetadata(fileId: replicaId, name: "replica", parentId: "ROOT", isDirectory: false,
        syncStatus: .synced, localPath: cache.localPath(for: replicaId).path, remotePath: replicaId,
        size: size, etag: "\"confirmed\"", remoteETag: "\"confirmed\""))
    let eligible = try cache.releaseVerifiedCleanReplica(fileId: replicaId, currentRemoteETag: "confirmed", expectedSize: size)
    try require(eligible && cache.isCached(fileId: replicaId), "Dry run must preserve exact bytes")
    let different = try cache.releaseVerifiedCleanReplica(fileId: replicaId, currentRemoteETag: "different", expectedSize: size, dryRun: false)
    try require(!different && cache.isCached(fileId: replicaId), "Different remote revision must preserve private copy")
    let pendingRelease = try cache.releaseVerifiedCleanReplica(fileId: pendingId, currentRemoteETag: "uploaded", expectedSize: size, dryRun: false)
    try require(!pendingRelease && cache.isCached(fileId: pendingId), "Uncommitted local edit must never be reclaimed")
    cache.beginAccess(fileId: replicaId)
    let active = try cache.releaseVerifiedCleanReplica(fileId: replicaId, currentRemoteETag: "confirmed", expectedSize: size, dryRun: false)
    cache.endAccess(fileId: replicaId)
    try require(!active && cache.isCached(fileId: replicaId), "Active content lease blocks cleanup")
    let released = try cache.releaseVerifiedCleanReplica(fileId: replicaId, currentRemoteETag: "confirmed", expectedSize: size, dryRun: false)
    let afterRelease = try sync.getMetadataPersistent(fileId: replicaId)
    try require(released && !cache.isCached(fileId: replicaId) && afterRelease?.syncStatus == .synced && afterRelease?.localPath == nil,
                "Cleanup removes only replica, preserves remote confirmation and does not mark system file evicted")
    print("VerifiedCacheProofRegression: passed")
}
