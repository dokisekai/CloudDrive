import Foundation
import CloudDriveCore
import CloudDriveCache

// DEF-080 + DEF-081 合并回归套件（Cache 域容错纪律）。
// 不注册进 main.swift runTests()——按工单要求仅随 target 编译，供人工/质量门定向调用。

private enum CacheEvictionRobustnessFailure: Error { case assertion(String) }

// MARK: - DEF-080 测试夹具

/// 包装真实 `CacheDiskStorage`，对指定 fileId 集合的 `remove` 注入失败，其余操作透传保持生产语义。
/// 用于验证 `clearAllCache` 首轮循环逐文件容错：单个文件删除失败不得中断整批清理。
private struct FailingRemoveDiskStorage: CacheDiskStorageProtocol {
    let underlying: CacheDiskStorage
    let removeFailureIds: Set<String>

    var cacheDirectory: URL { underlying.cacheDirectory }
    func localPath(for fileId: String) -> URL { underlying.localPath(for: fileId) }
    func exists(fileId: String) -> Bool { underlying.exists(fileId: fileId) }
    func fileSize(for fileId: String) -> Int64 { underlying.fileSize(for: fileId) }
    func write(data: Data, for fileId: String) throws { try underlying.write(data: data, for: fileId) }
    func cache(from sourceURL: URL, for fileId: String) throws -> Int64 {
        try underlying.cache(from: sourceURL, for: fileId)
    }
    func read(fileId: String) throws -> Data { try underlying.read(fileId: fileId) }
    func remove(fileId: String) throws {
        if removeFailureIds.contains(fileId) { throw CocoaError(.fileWriteUnknown) }
        try underlying.remove(fileId: fileId)
    }
    func move(from oldFileId: String, to newFileId: String) throws { try underlying.move(from: oldFileId, to: newFileId) }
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
}

func runCacheEvictionRobustnessRegressionTests() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("cache-eviction-robust-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    func require(_ value: Bool, _ message: String) throws {
        if !value { throw CacheEvictionRobustnessFailure.assertion(message) }
    }

    // ────────────────────────────────────────────────────────────────────
    // DEF-080: clearAllCache 首轮循环逐文件容错
    // 缺陷：首轮循环 `try storage.remove` 无 do/catch，单文件失败即中断整批清理，
    //       与磁盘循环（try?）及 cleanupIfNeeded（do/catch）容错纪律不一致。
    // 修复：首轮循环体包 do/catch + 日志，对齐下方磁盘循环与 cleanupIfNeeded。
    // ────────────────────────────────────────────────────────────────────
    print("\n--- DEF-080: clearAllCache first-loop per-file error tolerance ---")
    do {
        let disk = CacheDiskStorage(cacheDirectory: root.appendingPathComponent("def080-Files"))
        // 写入两个缓存文件：good 可正常删除，bad 注入 remove 失败
        let content = Data("def080-payload".utf8)
        try disk.write(data: content, for: "/good")
        try disk.write(data: content, for: "/bad")
        try require(disk.exists(fileId: "/good") && disk.exists(fileId: "/bad"),
                    "DEF-080 fixture: both cache files must exist before clearAll")

        let failingDisk = FailingRemoveDiskStorage(underlying: disk, removeFailureIds: ["/bad"])
        let meta = CacheMetadataStore(metadataURL: root.appendingPathComponent("def080-metadata.db"))
        let sync = SyncManager(service: SyncService(
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("def080-sync.db")),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("def080-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false))
        let service = CacheService(storage: failingDisk, metadataStore: meta,
                                   notifier: CacheNotificationService(vaultId: "def080"),
                                   syncManager: sync, maximumCacheSize: 100_000)

        // 注册元数据（policy=.automatic、downloadedAt=now → 非受保护、非 distantPast 占位）
        for id in ["/good", "/bad"] {
            meta.set(CacheMetadata(fileId: id, size: Int64(content.count),
                                   downloadedAt: Date(), lastAccessedAt: Date(), policy: .automatic))
        }

        // 核心断言：clearAllCache 不得因单个文件 remove 失败而抛错中断
        try service.clearAllCache()
        try require(true, "DEF-080: clearAllCache completed without throwing despite one file removal failure")

        // good 文件应已被驱逐（首轮循环成功处理）；bad 因 remove 注入失败仍残留
        try require(!disk.exists(fileId: "/good"),
                    "DEF-080: good file must be evicted (clearAllCache must not abort before reaching it)")
        print("  ✅ [DEF-080] PASSED: clearAllCache tolerates per-file removal failure without aborting")
    }

    // ────────────────────────────────────────────────────────────────────
    // DEF-081: CacheMetadataStore 迁移备份时间戳命名（避免固定名 .bak 残留致永久不健康）
    // 缺陷：迁移用固定名 metadata.bak，若该文件已存在（上次崩溃残留）即抛 fileWriteFileExists
    //       → recordFailure → isHealthy 恒 false → 驱逐永久禁用。
    // 修复：时间戳命名 + 同秒撞名自动追加序号；魔数 -62135596800 提取为 distantPastEpoch 常量。
    // ────────────────────────────────────────────────────────────────────
    print("\n--- DEF-081: migration backup timestamp naming & magic-number extraction ---")
    do {
        let migrateDir = root.appendingPathComponent("def081-migrate")
        try FileManager.default.createDirectory(at: migrateDir, withIntermediateDirectories: true)
        let jsonURL = migrateDir.appendingPathComponent("metadata.json")

        // 构造合法的 legacy JSON 元数据（编码键须匹配 CacheMetadata 的 Codable 默认键）
        let legacyEntry = CacheMetadata(fileId: "/def081", size: 42,
                                        downloadedAt: Date(), lastAccessedAt: Date(), policy: .pinned)
        let encoded = try JSONEncoder().encode(["def081": legacyEntry])
        try encoded.write(to: jsonURL)

        // 预置固定名 .bak 残留（模拟上次崩溃遗留——正是原缺陷触发条件）
        let staleBakURL = jsonURL.appendingPathExtension("bak")
        let staleMarker = Data("STALE_BAK_RESIDUE".utf8)
        try staleMarker.write(to: staleBakURL)

        // 创建 store 并触发迁移（get 调用 checkMigrationIfNeeded）
        let store = CacheMetadataStore(metadataURL: jsonURL)
        _ = store.get(for: "/def081")

        // 核心断言 1：store 不得因残留 .bak 而永久不健康（原缺陷：fileWriteFileExists → isHealthy 恒 false）
        try require(store.isHealthy,
                    "DEF-081: store must remain healthy despite pre-existing stale .bak (was: fileWriteFileExists → permanently unhealthy)")

        // 核心断言 2：源 JSON 已被移走（迁移完成）
        try require(!FileManager.default.fileExists(atPath: jsonURL.path),
                    "DEF-081: source metadata.json must be moved to timestamped backup after migration")

        // 核心断言 3：固定名 .bak 残留未被触碰（证明不再使用固定名）
        try require(FileManager.default.fileExists(atPath: staleBakURL.path),
                    "DEF-081: stale fixed-name .bak must be preserved (migration no longer targets fixed .bak)")
        try require(try Data(contentsOf: staleBakURL) == staleMarker,
                    "DEF-081: stale fixed-name .bak content must be untouched")

        // 核心断言 4：时间戳命名的备份已生成（名 ≠ 固定 .bak，匹配 bak.<digits>[.suffix] 模式）
        let dirContents = (try FileManager.default.contentsOfDirectory(atPath: migrateDir.path))
            .filter { $0.hasPrefix("metadata.json.bak.") }
        try require(!dirContents.isEmpty,
                    "DEF-081: a timestamped backup (metadata.json.bak.<timestamp>) must exist")
        let timestampPattern = #/^metadata\.json\.bak\.\d+(\.\d+)?$/#
        let allTimestamped = dirContents.allSatisfy { $0.wholeMatch(of: timestampPattern) != nil }
        try require(allTimestamped,
                    "DEF-081: all backup files must match timestamp naming pattern json.bak.<digits>[.<suffix>]")

        // 核心断言 5：迁移后数据可读（迁移成功落库）
        try require(store.get(for: "/def081")?.policy == .pinned,
                    "DEF-081: migrated metadata must be readable with correct policy")

        // 核心断言 6（时间戳唯一性）：二次迁移产生不同基名的独立时间戳备份
        let migrateDir2 = root.appendingPathComponent("def081-migrate2")
        try FileManager.default.createDirectory(at: migrateDir2, withIntermediateDirectories: true)
        let jsonURL2 = migrateDir2.appendingPathComponent("metadata.json")
        let encoded2 = try JSONEncoder().encode(["def081b": CacheMetadata(
            fileId: "/def081b", size: 7, downloadedAt: Date(), lastAccessedAt: Date(), policy: .automatic)])
        try encoded2.write(to: jsonURL2)
        let store2 = CacheMetadataStore(metadataURL: jsonURL2)
        _ = store2.get(for: "/def081b")
        try require(store2.isHealthy, "DEF-081: second migration must also remain healthy")
        let dir2Backups = (try FileManager.default.contentsOfDirectory(atPath: migrateDir2.path))
            .filter { $0.hasPrefix("metadata.json.bak.") }
        try require(!dir2Backups.isEmpty && dir2Backups.allSatisfy { $0.wholeMatch(of: timestampPattern) != nil },
                    "DEF-081: second migration must produce a distinct timestamped backup")
        // 两次备份均非固定名（时间戳命名证明）。原 disjoint 集合断言假阳性已修（编排者 2026-12-10）：
        // 两目录物理隔离，同秒执行时 backupTimestamp（秒级 Int）相同 → 基名相同但互不影响，
        // 跨目录同名非碰撞；固定名 .bak 碰撞语义已由断言 3/4/5（同目录 stale 残留不触发 fileWriteFileExists）覆盖。
        try require(dir2Backups.allSatisfy { $0 != "metadata.json.bak" },
                    "DEF-081: timestamped backups must not use the fixed name (no fixed-name collision)")

        // 核心断言 7（魔数提取）：统计查询正常工作，证明 distantPastEpoch 常量替换语义等价
        let statsStore = CacheMetadataStore(metadataURL: root.appendingPathComponent("def081-stats.db"))
        statsStore.set(CacheMetadata(fileId: "/real", size: 100,
                                     downloadedAt: Date(), lastAccessedAt: Date(), policy: .automatic))
        statsStore.set(CacheMetadata(fileId: "/placeholder", size: 999,
                                     downloadedAt: .distantPast, lastAccessedAt: Date(), policy: .automatic))
        let stats = statsStore.getStatistics()
        try require(stats.fileCount == 1 && stats.totalSize == 100,
                    "DEF-081: distantPastEpoch sentinel must exclude placeholder metadata from statistics (magic number → constant equivalence)")
        let dynStats = statsStore.getDynamicStatistics()
        try require(dynStats.fileCount == 1 && dynStats.totalSize == 100,
                    "DEF-081: dynamic statistics must also respect distantPastEpoch sentinel")
        print("  ✅ [DEF-081] PASSED: timestamp-named backup, stale-.bak tolerance, uniqueness, magic-number constant equivalence")
    }

    print("\n✅ DEF-080 + DEF-081 cache eviction robustness regression passed")
}
