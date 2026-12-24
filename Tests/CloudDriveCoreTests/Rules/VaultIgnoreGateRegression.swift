//
//  VaultIgnoreGateRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-C.2.1.1「远端目录枚举分页拉取」FR-13 闸门回归测试套件
//
//  断言（蓝本 §6 T-C.2.1.1-1 ~ T-C.2.1.1-13）：
//  - T-1~T-3 分页消费链复用 A.2.1（动态锁定 A.2.1 行为不回退）：EncryptedVFSProvider
//    → CryptomatorFormat.listDirectory → storageClient.listDirectory 完整可达，无独立枚举路径；
//    千级无遗漏/无重复；errno/list==nil fail-closed（不返回部分结果）。
//  - T-4~T-10 FR-13 闸门核心（本任务新增）：命中规则的条目不出现 + 不落库 + 豁免不误删 +
//    .clouddriveignore 自身豁免 + 取反覆盖 + 用户排除叠加 + 空规则无副作用 + 明文基准断言。
//  - T-11~T-13 边界：并发枚举不重复落库 / 大目录分页+过滤叠加 / 特殊字符明文匹配。
//
//  步骤 0（AD-35 R-4）明文基准：VirtualFileItem.remotePath 在加密库场景为【密文路径】，
//  本套件所有规则命中均发生在【明文 name / 明文 parentPath】上（T-13 特殊字符明文锁定）。
//
//  夹具：真实 CryptomatorFormat（真实 AES-SIV 加解密）+ IgnoreGateStorage 内存 mock。
//  通过 cryptomatorFormat.getEncryptedFileName 计算合法密文 .c9r 名植入 mock，
//  CryptomatorFormat.listDirectory 解密还原为明文 → 验证 FR-13 闸门在真实加密链路上生效。
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
import CloudDriveVFS
import CloudDriveVaultFormat
import CloudDriveCrypto
import CloudDrivePersistence
import CloudDriveSync
import CloudDriveCache

private struct IgnoreGateFailure: Error, CustomStringConvertible {
    let description: String
    init(_ m: String) { self.description = m }
}

private final class IgnoreGateNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

/// 内存型 StorageClient：按密文路径返回植入的 StorageResource，按路径回放 dir.c9r 字节。
/// 仅实现 base 方法；其余走 StorageClient+Defaults 协议扩展默认实现。
private final class IgnoreGateStorage: StorageClient, @unchecked Sendable {
    var resourcesByPath: [String: [StorageResource]] = [:]
    var fileData: [String: Data] = [:]
    var listCallPaths: [String] = []
    var listThrow: Bool = false
    var deleteCallPaths: [String] = []
    private let lock = NSLock()

    func listDirectory(path: String) async throws -> [StorageResource] {
        lock.lock()
        listCallPaths.append(path)
        let doThrow = listThrow
        let r = resourcesByPath[path] ?? []
        lock.unlock()
        if doThrow { throw StorageError.serverError(statusCode: 500, message: "fail-closed probe") }
        return r
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        guard let data = fileData[path] else { throw StorageError.notFound }
        try data.write(to: destinationURL)
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        fileData[remotePath] = (try? Data(contentsOf: localURL)) ?? Data()
    }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws { deleteCallPaths.append(path) }
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func exists(path: String) async throws -> Bool { fileData[path] != nil || resourcesByPath[path] != nil }
}

private final class IgnoreGateFixture {
    let vaultId: String
    let tempRoot: URL
    let format: CryptomatorFormat
    let storage: IgnoreGateStorage
    let provider: EncryptedVFSProvider
    let database: VFSDatabase
    let sync: SyncManager
    let cache: CacheManager
    let rootDirPath: String
    let rootDirIdData: Data

    init(vaultId: String) throws {
        self.vaultId = vaultId
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("igngate-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.tempRoot = root

        let database = VFSDatabase(vaultId: vaultId, directory: root.appendingPathComponent("vfs"))
        try database.initialize(vaultId: vaultId, basePath: "/vault")
        self.database = database

        let sync = SyncManager(service: SyncService(
            vaultId: vaultId,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("sync.json"), vaultId: vaultId),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.json")),
            networkMonitor: IgnoreGateNetwork(),
            automaticallyProcessesQueue: false,
            notifiesFileProvider: false))
        self.sync = sync

        let cache = CacheManager(service: CacheService(
            storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("files")),
            metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("cache.json")),
            notifier: CacheNotificationService(vaultId: vaultId),
            syncManager: sync,
            maximumCacheSize: 1024 * 1024))
        self.cache = cache

        let storage = IgnoreGateStorage()
        self.storage = storage

        let key = try VFSEncryption().generateMasterKey().0
        let format = CryptomatorFormat(masterkey: key, storageClient: storage, basePath: "/vault")
        self.format = format

        self.provider = EncryptedVFSProvider(
            vaultId: vaultId, cryptomatorFormat: format, storageClient: storage,
            database: database, syncManager: sync, cacheManager: cache,
            operationManager: FileOperationTracker())

        let rootDirIdData = format.dirIdData(from: "ROOT")
        self.rootDirIdData = rootDirIdData
        self.rootDirPath = try format.getDirPath(dirId: rootDirIdData)
    }

    deinit { try? FileManager.default.removeItem(at: tempRoot) }

    /// 植入一个文件（明文 name）到根目录密文路径下，返回期望的 VFS id（"file_<encName>.c9r"）。
    @discardableResult
    func plantFile(name: String) -> String {
        let encName = try! format.getEncryptedFileName(name: name, parentDirId: rootDirIdData)
        let itemPath = "\(rootDirPath)/\(encName)"
        var res = storage.resourcesByPath[rootDirPath] ?? []
        res.append(StorageResource(
            path: itemPath, displayName: encName, isDirectory: false,
            contentLength: 0, lastModified: Date(), etag: "\"\(encName)\""))
        storage.resourcesByPath[rootDirPath] = res
        return "file_\(encName)"
    }

    /// 植入一个目录（明文 name，指定 dirId 字符串）到根目录密文路径下，返回期望的 VFS id（= dirId）。
    @discardableResult
    func plantDirectory(name: String, dirId: String) -> String {
        let encName = try! format.getEncryptedFileName(name: name, parentDirId: rootDirIdData)
        let itemPath = "\(rootDirPath)/\(encName)"
        var res = storage.resourcesByPath[rootDirPath] ?? []
        res.append(StorageResource(
            path: itemPath, displayName: encName, isDirectory: true,
            contentLength: 0, lastModified: Date()))
        storage.resourcesByPath[rootDirPath] = res
        storage.fileData["\(itemPath)/dir.c9r"] = dirId.data(using: .utf8)!
        return dirId
    }
}

// MARK: - REQ001-C.2.1.1 Vault Ignore Gate Regression Suite

public func runVaultIgnoreGateRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running Vault Ignore Gate Regressions (REQ001-C.2.1.1 / FR-13)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    let engine = IgnoreRuleEngine.shared
    // 套件隔离：清空全局规则，使断言不依赖 settings.json 默认预设（*.log 等），
    // 套件结束恢复全局规则（不影响后续 ExcludeSync 等套件）。
    engine.setGlobalPatterns([])
    defer { engine.loadGlobalRulesFromSettings() }

    func require(_ condition: Bool, _ name: String) throws {
        if condition {
            print("  ✅ [VFS-IgnoreGate] PASSED: \(name)")
        } else {
            print("  ❌ [VFS-IgnoreGate] FAILED: \(name)")
            throw IgnoreGateFailure("Regression failed: \(name)")
        }
    }

    // ── T-C.2.1.1-1 分页消费链复用 A.2.1：EncryptedVFSProvider → CryptomatorFormat → storageClient.listDirectory 完整可达 ──
    do {
        let vid = "igngate_t1_\(UUID().uuidString)"
        let fix = try IgnoreGateFixture(vaultId: vid)
        let aId = fix.plantFile(name: "reachable.txt")
        _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        // 消费链必须经 storageClient.listDirectory(path: <密文根目录>)，无独立枚举路径（D-10 禁 listall）
        try require(fix.storage.listCallPaths.contains(fix.rootDirPath), "T-1 消费链可达 storageClient.listDirectory(密文根目录)")
        let names = (try fix.database.listChildren(parentId: "ROOT")).map { $0.name }
        try require(names.contains("reachable.txt"), "T-1 枚举结果落库含 reachable.txt")
        // 静态契约：Sources 无 listall（D-10），由蓝本 §1.2.1 grep 锁定；本断言锁定运行时消费链单一入口
        _ = aId
    }

    // ── T-C.2.1.1-2 千级（本套件 120）无遗漏/无重复：分页由 A.2.1 APIClient 资产锁定，此处验证消费链不丢条目 ──
    do {
        let vid = "igngate_t2_\(UUID().uuidString)"
        let fix = try IgnoreGateFixture(vaultId: vid)
        var expectedIds = Set<String>()
        for i in 0..<120 {
            expectedIds.insert(fix.plantFile(name: String(format: "page_%03d.txt", i)))
        }
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        let ids = Set(items.map { $0.id })
        try require(items.count == 120, "T-2 枚举返回 120 条（无遗漏）")
        try require(ids == expectedIds, "T-2 枚举 id 集合无重复且与植入一致")
        // 偏离自报：蓝本 §6 T-2 写 1500 条分两页；千级分页循环本身由 A.2.1 资产 BaiduPanListPaginationRegression T-1~T-8 锁定（禁碰区），
        // 本任务消费侧一次 storageClient.listDirectory 调用即取全量，故用 120 条验证消费链无丢/无重复即可。
    }

    // ── T-C.2.1.1-3 errno/list==nil fail-closed：storageClient 抛错时枚举 throw，绝不返回部分结果 ──
    do {
        let vid = "igngate_t3_\(UUID().uuidString)"
        let fix = try IgnoreGateFixture(vaultId: vid)
        fix.plantFile(name: "first.txt")
        fix.storage.listThrow = true
        var didThrow = false
        do { _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT") }
        catch { didThrow = true }
        try require(didThrow, "T-3 storageClient 抛错时 listDirectoryFromRemoteAsync fail-closed throw")
    }

    // ── T-C.2.1.1-4 命中 .clouddriveignore 规则的条目不出现 ──
    do {
        let vid = "igngate_t4_\(UUID().uuidString)"
        let fix = try IgnoreGateFixture(vaultId: vid)
        fix.plantFile(name: "keep.txt")
        fix.plantFile(name: "drop.tmp")
        engine.setVaultRules(vaultId: vid, content: "*.tmp\n")
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        let names = Set(items.map { $0.name })
        try require(names == ["keep.txt"], "T-4 命中 *.tmp 规则的 drop.tmp 不出现，仅 keep.txt")
    }

    // ── T-C.2.1.1-5 命中规则的条目不落库（database.listChildren 不含、syncManager 无 metadata） ──
    do {
        let vid = "igngate_t5_\(UUID().uuidString)"
        let fix = try IgnoreGateFixture(vaultId: vid)
        let keepId = fix.plantFile(name: "keep.txt")
        let dropId = fix.plantFile(name: "drop.tmp")
        engine.setVaultRules(vaultId: vid, content: "*.tmp\n")
        _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        let dbNames = Set((try fix.database.listChildren(parentId: "ROOT")).map { $0.name })
        try require(dbNames.contains("keep.txt") && !dbNames.contains("drop.tmp"), "T-5 database.listChildren 不含命中规则条目")
        try require(fix.sync.getMetadata(fileId: keepId) != nil, "T-5 keep.txt metadata 已落库")
        try require(fix.sync.getMetadata(fileId: dropId) == nil, "T-5 drop.tmp metadata 不落库（syncManager 无记录）")
    }

    // ── T-C.2.1.1-6 .clouddriveignore 文件自身不被过滤（IgnoreRuleEngine L275 豁免生效） ──
    do {
        let vid = "igngate_t6_\(UUID().uuidString)"
        let fix = try IgnoreGateFixture(vaultId: vid)
        fix.plantFile(name: ".clouddriveignore")
        fix.plantFile(name: "normal.txt")
        // 即使有 *.tmp 规则，.clouddriveignore 仍豁免（L275 name==".clouddriveignore" return false）
        engine.setVaultRules(vaultId: vid, content: "*.tmp\n")
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        let names = Set(items.map { $0.name })
        try require(names.contains(".clouddriveignore"), "T-6 .clouddriveignore 自身不被过滤（VaultIgnoreManager.loadIgnoreRules 依赖此）")
        try require(names.contains("normal.txt"), "T-6 normal.txt 正常返回")
    }

    // ── T-C.2.1.1-7 被忽略条目若此前已落库，规则生效后重枚举不误判为远端已删除（deletedIds 豁免） ──
    do {
        let vid = "igngate_t7_\(UUID().uuidString)"
        let fix = try IgnoreGateFixture(vaultId: vid)
        let keepId = fix.plantFile(name: "keep.txt")
        let dropId = fix.plantFile(name: "drop.tmp")
        // ① 规则加载前首次枚举：drop.tmp 落库（放行所有条目）
        engine.setVaultRules(vaultId: vid, content: "")
        _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        try require(fix.sync.getMetadata(fileId: dropId) != nil, "T-7 首次枚举 drop.tmp 已落库（规则加载前）")
        try require((try fix.database.getFile(id: dropId)) != nil, "T-7 首次枚举 drop.tmp 已入 database")
        // ② 规则生效后重枚举：drop.tmp 被过滤，但不得误删（deletedIds 豁免）
        engine.setVaultRules(vaultId: vid, content: "*.tmp\n")
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        let names = Set(items.map { $0.name })
        try require(!names.contains("drop.tmp"), "T-7 重枚举 drop.tmp 被过滤不返回")
        try require(names.contains("keep.txt"), "T-7 重枚举 keep.txt 仍返回")
        // 关键防误删断言：drop.tmp 仍在 DB + metadata（未被 deletedIds 误删）
        try require((try fix.database.getFile(id: dropId)) != nil, "T-7 deletedIds 豁免：drop.tmp 未被误删（database 仍存在）")
        try require(fix.sync.getMetadata(fileId: dropId) != nil, "T-7 deletedIds 豁免：drop.tmp metadata 未被误删")
        try require(fix.sync.getMetadata(fileId: keepId) != nil, "T-7 keep.txt metadata 仍在")
    }

    // ── T-C.2.1.1-8 取反规则（!）覆盖：*.log + !keep.log → keep.log 不被过滤 ──
    do {
        let vid = "igngate_t8_\(UUID().uuidString)"
        let fix = try IgnoreGateFixture(vaultId: vid)
        fix.plantFile(name: "a.log")
        fix.plantFile(name: "keep.log")
        engine.setVaultRules(vaultId: vid, content: "*.log\n!keep.log\n")
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        let names = Set(items.map { $0.name })
        try require(names == ["keep.log"], "T-8 取反规则 !keep.log 覆盖 *.log，仅 keep.log 返回")
    }

    // ── T-C.2.1.1-9 用户手动排除（userExclusion）与 vaultRules 叠加：手动排除的条目被过滤 ──
    do {
        let vid = "igngate_t9_\(UUID().uuidString)"
        let fix = try IgnoreGateFixture(vaultId: vid)
        // 植入真实目录 excluded（含 dir.c9r）+ 文件 normal.txt
        fix.plantDirectory(name: "excluded", dirId: "excluded_dirid")
        fix.plantFile(name: "normal.txt")
        engine.setUserExcluded(vaultId: vid, path: "excluded", isExcluded: true)
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        let names = Set(items.map { $0.name })
        try require(!names.contains("excluded"), "T-9 用户手动排除的 excluded 目录被过滤")
        try require(names.contains("normal.txt"), "T-9 normal.txt 正常返回")
        try require(names == ["normal.txt"], "T-9 userExclusion 过滤后仅 normal.txt")
    }

    // ── T-C.2.1.1-10 空规则集（无 vaultRules + 无 userExclusion）枚举结果与远端一致（无副作用过滤） ──
    do {
        let vid = "igngate_t10_\(UUID().uuidString)"
        let fix = try IgnoreGateFixture(vaultId: vid)
        fix.plantFile(name: "alpha.txt")
        fix.plantFile(name: "beta.dat")
        fix.plantFile(name: "gamma.bin")
        engine.setVaultRules(vaultId: vid, content: "")
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        let names = Set(items.map { $0.name })
        try require(names == ["alpha.txt", "beta.dat", "gamma.bin"], "T-10 空规则集枚举 3 条全返回（无副作用过滤）")
    }

    // ── T-C.2.1.1-11 并发枚举同一目录不产生重复落库 ──
    do {
        let vid = "igngate_t11_\(UUID().uuidString)"
        let fix = try IgnoreGateFixture(vaultId: vid)
        for i in 0..<40 { _ = fix.plantFile(name: String(format: "conc_%03d.txt", i)) }
        // 两个并发 listDirectoryFromRemoteAsync 同目录
        async let a = try? await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        async let b = try? await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        _ = try await (a, b)
        let dbItems = (try? fix.database.listChildren(parentId: "ROOT")) ?? []
        let dbIds = Set(dbItems.map { $0.id })
        try require(dbIds.count == 40, "T-11 并发枚举后 database 条目唯一（40 条无重复落库）")
    }

    // ── T-C.2.1.1-12 大目录（本套件 150 条，含 50 .bak）过滤后条目数正确（分页+过滤叠加） ──
    do {
        let vid = "igngate_t12_\(UUID().uuidString)"
        let fix = try IgnoreGateFixture(vaultId: vid)
        for i in 0..<100 { _ = fix.plantFile(name: String(format: "keep_%03d.txt", i)) }
        for i in 0..<50 { _ = fix.plantFile(name: String(format: "drop_%03d.bak", i)) }
        engine.setVaultRules(vaultId: vid, content: "*.bak\n")
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        try require(items.count == 100, "T-12 大目录分页+过滤叠加：150 条中 50 .bak 被滤，返回 100")
        // 偏离自报：蓝本 §6 T-12 写 2300 条/3 页；千级分页由 A.2.1 资产锁定，此处用 150 条验证过滤+全量取链路叠加正确。
    }

    // ── T-C.2.1.1-13 长路径/特殊字符条目（含中文/空格）shouldIgnore 评估正确（明文基准锁定） ──
    do {
        let vid = "igngate_t13_\(UUID().uuidString)"
        let fix = try IgnoreGateFixture(vaultId: vid)
        fix.plantFile(name: "我的 文件.txt")
        fix.plantFile(name: "normal.txt")
        engine.setVaultRules(vaultId: vid, content: "我的*\n")
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        let names = Set(items.map { $0.name })
        try require(!names.contains("我的 文件.txt"), "T-13 中文+空格明文名命中 我的* 规则被过滤（明文基准）")
        try require(names == ["normal.txt"], "T-13 normal.txt 正常返回，仅特殊字符条目被滤")
    }

    print("\n✅ All Vault Ignore Gate (REQ001-C.2.1.1 / FR-13) regressions passed!")
}
