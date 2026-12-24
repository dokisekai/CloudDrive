//
//  PlaintextParentPathNestingRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-129：EncryptedVFSProvider.plaintextParentPath while 循环体嵌套覆盖回归
//
//  缺口定性（标准·测试缺位，测试-only）：
//  EncryptedVFSProvider.swift:300-314 的 plaintextParentPath 函数中，while 上溯循环体
//  （L307-312）在既有套件中零覆盖——VaultIgnoreGateRegression / VaultIgnoreWhitelistRegression
//  全部以 directoryId="ROOT" 调用 listDirectoryFromRemoteAsync，ROOT 早返（L301 `if directoryId == "ROOT"`)
//  致循环体不执行。嵌套目录（非 ROOT）场景下若循环体静默失配（如 parentId 链断裂或循环条件错误），
//  含 "/" 的路径规则将因 parentPlaintextPath 为空而仅按 name 匹配=静默失配（路径规则无法命中）。
//
//  断言（蓝本 DEF-129 T-N1~T-N6）：
//  - T-N1: 单层嵌套——ROOT→"docs"→文件，规则 docs/*.tmp（含 "/"）过滤 drop.tmp（循环体 1 迭代）
//  - T-N2: 双层嵌套——ROOT→"projects"→"src"→文件，规则 projects/src/*.log 过滤 debug.log（循环体 2 迭代）
//  - T-N3: 精确路径规则 projects/src/debug.log 过滤 debug.log（明文路径精确构造）
//  - T-N4: 负对照——不匹配的 "/" 路径规则 other/path/*.log 不过滤（规则精确非宽泛）
//  - T-N5: 名称规则 *.log（不含 "/"）在嵌套上下文仍生效（控制组，name 匹配不依赖 parentPath）
//  - T-N6: 三层嵌套——ROOT→"a"→"b"→"c"→文件，规则 a/b/c/*.tmp 过滤 drop.tmp（循环体 3 迭代）
//
//  覆盖原理：含 "/" 的路径规则（如 docs/*.tmp）在 IgnoreRuleEngine.matches（:387-414）中仅对
//  完整 path 做 fnmatch/contains 匹配，不对 name 单独匹配。若 plaintextParentPath 循环体未执行
//  （返回 ""），checkPath 退化为 item.name（如 "drop.tmp"），fnmatch("docs/*.tmp","drop.tmp")=false
//  → 规则静默失配。本套件通过逐层枚举（ROOT→子目录→孙目录）驱动 VFS DB 插入 parentId 链，
//  使 plaintextParentPath 循环体在非 ROOT directoryId 下执行并返回正确明文路径。
//
//  夹具：真实 CryptomatorFormat（AES-SIV 加解密）+ NestingStorage 内存 mock（复用
//  VaultIgnoreWhitelistRegression:64-162 范式，扩展 plantDirectory/plantFile 支持任意层级嵌套）。
//  不注册到 main.swift（test-only 补缺，不扩 test.sh 调用链）。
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

private struct NestingFailure: Error, CustomStringConvertible {
    let description: String
    init(_ m: String) { self.description = m }
}

// MARK: - 夹具（复用 VaultIgnoreWhitelistRegression:64-162 范式，扩展嵌套目录植入）

private final class NestingNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

/// 内存型 StorageClient：按密文路径返回植入的 StorageResource（WhitelistStorage 范式）。
private final class NestingStorage: StorageClient, @unchecked Sendable {
    var resourcesByPath: [String: [StorageResource]] = [:]
    var fileData: [String: Data] = [:]
    private let lock = NSLock()

    func listDirectory(path: String) async throws -> [StorageResource] {
        lock.lock(); let r = resourcesByPath[path] ?? []; lock.unlock()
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
    func delete(path: String) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func exists(path: String) async throws -> Bool { fileData[path] != nil || resourcesByPath[path] != nil }
}

/// 真实 CryptomatorFormat 加解密夹具（WhitelistFixture 范式），扩展支持任意层级嵌套目录植入。
/// 通过 getEncryptedFileName 计算合法密文 .c9r 名植入 mock，listDirectoryFromRemoteAsync 解密还原明文。
private final class NestingFixture {
    let vaultId: String
    let tempRoot: URL
    let format: CryptomatorFormat
    let storage: NestingStorage
    let provider: EncryptedVFSProvider
    let database: VFSDatabase
    let rootDirIdData: Data
    let rootDirPath: String

    init(vaultId: String) throws {
        self.vaultId = vaultId
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nest-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.tempRoot = root

        let database = VFSDatabase(vaultId: vaultId, directory: root.appendingPathComponent("vfs"))
        try database.initialize(vaultId: vaultId, basePath: "/vault")
        self.database = database

        let sync = SyncManager(service: SyncService(
            vaultId: vaultId,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("sync.json"), vaultId: vaultId),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.json")),
            networkMonitor: NestingNetwork(),
            automaticallyProcessesQueue: false,
            notifiesFileProvider: false))

        let cache = CacheManager(service: CacheService(
            storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("files")),
            metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("cache.json")),
            notifier: CacheNotificationService(vaultId: vaultId),
            syncManager: sync,
            maximumCacheSize: 1024 * 1024))

        let storage = NestingStorage()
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

    /// 植入目录到指定父目录（parentDirIdStr="ROOT" 为根级），返回 dirId。
    /// 复用 WhitelistFixture.plantDirectory 范式，泛化为任意 parentDirIdStr。
    @discardableResult
    func plantDirectory(name: String, dirId: String, parentDirIdStr: String) throws -> String {
        let parentData = format.dirIdData(from: parentDirIdStr)
        let parentPath = try format.getDirPath(dirId: parentData)
        let encName = try format.getEncryptedFileName(name: name, parentDirId: parentData)
        let itemPath = "\(parentPath)/\(encName)"
        var res = storage.resourcesByPath[parentPath] ?? []
        res.append(StorageResource(
            path: itemPath, displayName: encName, isDirectory: true,
            contentLength: 0, lastModified: Date()))
        storage.resourcesByPath[parentPath] = res
        storage.fileData["\(itemPath)/dir.c9r"] = dirId.data(using: .utf8)!
        return dirId
    }

    /// 植入文件到指定父目录（parentDirIdStr="ROOT" 为根级），返回 fileId。
    /// 复用 WhitelistFixture.plantFile 范式，泛化为任意 parentDirIdStr。
    @discardableResult
    func plantFile(name: String, parentDirIdStr: String) throws -> String {
        let parentData = format.dirIdData(from: parentDirIdStr)
        let parentPath = try format.getDirPath(dirId: parentData)
        let encName = try format.getEncryptedFileName(name: name, parentDirId: parentData)
        let itemPath = "\(parentPath)/\(encName)"
        var res = storage.resourcesByPath[parentPath] ?? []
        res.append(StorageResource(
            path: itemPath, displayName: encName, isDirectory: false,
            contentLength: 0, lastModified: Date(), etag: "\"\(encName)\""))
        storage.resourcesByPath[parentPath] = res
        return "file_\(encName)"
    }
}

// MARK: - DEF-129 plaintextParentPath 嵌套覆盖回归入口（不注册到 main.swift）

public func runPlaintextParentPathNestingRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw NestingFailure(description) }
        checks += 1
        print("  ✅ [PlaintextParentPathNesting] PASSED: \(description)")
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔗 Running PlaintextParentPath Nesting Regressions (DEF-129)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 套件隔离：快照全局规则 + 清空（零污染后续测试，VaultIgnoreWhitelistRegression:196 先例）。
    let engine = IgnoreRuleEngine.shared
    let globalSnapshot = engine.getGlobalPatterns()
    let builtinSnapshot = engine.enableBuiltinRules
    engine.applyGlobalRulesNonEmitting([])
    defer {
        engine.applyGlobalRulesNonEmitting(globalSnapshot)
        engine.enableBuiltinRules = builtinSnapshot
    }

    // vault 键空间隔离（learnings #60）：每组断言独立 vaultId 前缀，零互相污染。
    let prefix = "nest-\(UUID().uuidString.prefix(8))"

    // ─────────────────────────────────────────────────────────────
    // T-N1：单层嵌套——循环体 1 次迭代
    // ROOT → "docs" (dirId=dirDocs) → {keep.txt, drop.tmp}
    // 规则 docs/*.tmp（含 "/"）仅当 plaintextParentPath 返回 "docs" 时匹配。
    // 锚点：EncryptedVFSProvider.swift:300-314 plaintextParentPath while 循环体
    //   （L307-312）。directoryId="dirDocs" ≠ ROOT → 进入循环 → 1 迭代收集 "docs"。
    // 失配场景：若循环体未执行（parentPlaintextPath=""），checkPath="drop.tmp"，
    //   fnmatch("docs/*.tmp","drop.tmp")=false → 规则静默失配。
    // ─────────────────────────────────────────────────────────────
    do {
        let vid = "\(prefix)-n1"
        let fix = try NestingFixture(vaultId: vid)
        _ = try fix.plantDirectory(name: "docs", dirId: "dirDocs", parentDirIdStr: "ROOT")
        _ = try fix.plantFile(name: "keep.txt", parentDirIdStr: "dirDocs")
        _ = try fix.plantFile(name: "drop.tmp", parentDirIdStr: "dirDocs")
        // 先枚举 ROOT（无规则）→ VFS DB 插入 "docs" 目录记录（parentId="ROOT"）
        _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        // 前提断言：docs 目录已落库且 parentId 链正确（plaintextParentPath 循环体依赖 database.getDirectory）
        let docsDir = try fix.database.getDirectory(id: "dirDocs")
        try expect(docsDir != nil, "T-N1-前提: 枚举 ROOT 后 docs 目录落库（parentId=ROOT）")
        try expect(docsDir?.parentId == "ROOT", "T-N1-前提: docs.parentId == ROOT（循环体上溯终止条件）")
        // 应用含 "/" 路径规则 → 枚举 dirDocs
        engine.applyVaultRulesNonEmitting(vaultId: vid, content: "docs/*.tmp\n")
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "dirDocs")
        let names = Set(items.map { $0.name })
        try expect(!names.contains("drop.tmp"),
            "T-N1-a: docs/*.tmp 规则过滤 drop.tmp（plaintextParentPath=\"docs\" 循环体 1 迭代执行）")
        try expect(names.contains("keep.txt"),
            "T-N1-b: keep.txt 放行（docs/*.tmp 不匹配 keep.txt）")
        engine.applyVaultRulesNonEmitting(vaultId: vid, content: "")
    }

    // ─────────────────────────────────────────────────────────────
    // T-N2：双层嵌套——循环体 2 次迭代
    // ROOT → "projects" (dirId=dirProj) → "src" (dirId=dirSrc) → {main.swift, debug.log}
    // 规则 projects/src/*.log（含 "/"）仅当 plaintextParentPath 返回 "projects/src" 时匹配。
    // 锚点：plaintextParentPath 循环体 2 迭代——dirSrc→src→dirProj→projects→ROOT 终止。
    // ─────────────────────────────────────────────────────────────
    do {
        let vid = "\(prefix)-n2"
        let fix = try NestingFixture(vaultId: vid)
        _ = try fix.plantDirectory(name: "projects", dirId: "dirProj", parentDirIdStr: "ROOT")
        _ = try fix.plantDirectory(name: "src", dirId: "dirSrc", parentDirIdStr: "dirProj")
        _ = try fix.plantFile(name: "main.swift", parentDirIdStr: "dirSrc")
        _ = try fix.plantFile(name: "debug.log", parentDirIdStr: "dirSrc")
        // 逐层枚举（无规则）→ VFS DB 插入目录链
        _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "dirProj")
        // 前提断言：src 目录已落库且 parentId 链完整
        let srcDir = try fix.database.getDirectory(id: "dirSrc")
        try expect(srcDir != nil, "T-N2-前提: 枚举 projects 后 src 目录落库")
        try expect(srcDir?.parentId == "dirProj", "T-N2-前提: src.parentId == dirProj（循环体第 1 迭代上溯目标）")
        let projDir = try fix.database.getDirectory(id: "dirProj")
        try expect(projDir?.parentId == "ROOT", "T-N2-前提: projects.parentId == ROOT（循环体第 2 迭代终止）")
        // 应用含 "/" 路径规则 → 枚举 dirSrc
        engine.applyVaultRulesNonEmitting(vaultId: vid, content: "projects/src/*.log\n")
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "dirSrc")
        let names = Set(items.map { $0.name })
        try expect(!names.contains("debug.log"),
            "T-N2-a: projects/src/*.log 规则过滤 debug.log（plaintextParentPath=\"projects/src\" 循环体 2 迭代执行）")
        try expect(names.contains("main.swift"),
            "T-N2-b: main.swift 放行（projects/src/*.log 不匹配 main.swift）")
        engine.applyVaultRulesNonEmitting(vaultId: vid, content: "")
    }

    // ─────────────────────────────────────────────────────────────
    // T-N3：精确路径规则（含 "/"）——验证完整明文路径精确构造
    // 同 T-N2 结构，规则 projects/src/debug.log（精确路径匹配，无通配符）。
    // 锚点：IgnoreRuleEngine.matches:409 `fnmatch(pattern, path)` 精确匹配。
    // ─────────────────────────────────────────────────────────────
    do {
        let vid = "\(prefix)-n3"
        let fix = try NestingFixture(vaultId: vid)
        _ = try fix.plantDirectory(name: "projects", dirId: "dirProj", parentDirIdStr: "ROOT")
        _ = try fix.plantDirectory(name: "src", dirId: "dirSrc", parentDirIdStr: "dirProj")
        _ = try fix.plantFile(name: "main.swift", parentDirIdStr: "dirSrc")
        _ = try fix.plantFile(name: "debug.log", parentDirIdStr: "dirSrc")
        _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "dirProj")
        engine.applyVaultRulesNonEmitting(vaultId: vid, content: "projects/src/debug.log\n")
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "dirSrc")
        let names = Set(items.map { $0.name })
        try expect(!names.contains("debug.log"),
            "T-N3-a: projects/src/debug.log 精确路径规则过滤 debug.log（明文路径精确匹配）")
        try expect(names.contains("main.swift"),
            "T-N3-b: main.swift 放行（精确路径不匹配 main.swift）")
        engine.applyVaultRulesNonEmitting(vaultId: vid, content: "")
    }

    // ─────────────────────────────────────────────────────────────
    // T-N4：负对照——不匹配的 "/" 路径规则不过滤（验证规则精确非宽泛）
    // 同 T-N2 结构，规则 other/path/*.log（路径不匹配）。
    // 锚点：IgnoreRuleEngine.matches:409 fnmatch=false + :414 contains=false → 不匹配。
    // 验证 plaintextParentPath 正确返回路径但规则因路径不同而不命中（非循环体失配）。
    // ─────────────────────────────────────────────────────────────
    do {
        let vid = "\(prefix)-n4"
        let fix = try NestingFixture(vaultId: vid)
        _ = try fix.plantDirectory(name: "projects", dirId: "dirProj", parentDirIdStr: "ROOT")
        _ = try fix.plantDirectory(name: "src", dirId: "dirSrc", parentDirIdStr: "dirProj")
        _ = try fix.plantFile(name: "main.swift", parentDirIdStr: "dirSrc")
        _ = try fix.plantFile(name: "debug.log", parentDirIdStr: "dirSrc")
        _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "dirProj")
        engine.applyVaultRulesNonEmitting(vaultId: vid, content: "other/path/*.log\n")
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "dirSrc")
        let names = Set(items.map { $0.name })
        try expect(names.contains("debug.log"),
            "T-N4-a: other/path/*.log 不匹配 → debug.log 放行（路径规则精确非宽泛）")
        try expect(names.contains("main.swift"),
            "T-N4-b: main.swift 放行")
        engine.applyVaultRulesNonEmitting(vaultId: vid, content: "")
    }

    // ─────────────────────────────────────────────────────────────
    // T-N5：名称规则（不含 "/"）在嵌套上下文仍生效（控制组）
    // 同 T-N2 结构，规则 *.log（无 "/"）。
    // 锚点：IgnoreRuleEngine.matches:387-399 pattern 不含 "/" → 对 name 做 fnmatch。
    // 验证 name 匹配不依赖 parentPath（控制组，与 T-N2 路径规则形成对照）。
    // ─────────────────────────────────────────────────────────────
    do {
        let vid = "\(prefix)-n5"
        let fix = try NestingFixture(vaultId: vid)
        _ = try fix.plantDirectory(name: "projects", dirId: "dirProj", parentDirIdStr: "ROOT")
        _ = try fix.plantDirectory(name: "src", dirId: "dirSrc", parentDirIdStr: "dirProj")
        _ = try fix.plantFile(name: "main.swift", parentDirIdStr: "dirSrc")
        _ = try fix.plantFile(name: "debug.log", parentDirIdStr: "dirSrc")
        _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "dirProj")
        engine.applyVaultRulesNonEmitting(vaultId: vid, content: "*.log\n")
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "dirSrc")
        let names = Set(items.map { $0.name })
        try expect(!names.contains("debug.log"),
            "T-N5-a: *.log 名称规则在嵌套上下文过滤 debug.log（name 匹配不依赖 parentPath）")
        try expect(names.contains("main.swift"),
            "T-N5-b: main.swift 放行（*.log 不匹配 main.swift）")
        engine.applyVaultRulesNonEmitting(vaultId: vid, content: "")
    }

    // ─────────────────────────────────────────────────────────────
    // T-N6：三层嵌套——循环体 3 次迭代
    // ROOT → "a" (dirId=dA) → "b" (dirId=dB) → "c" (dirId=dC) → {keep.txt, drop.tmp}
    // 规则 a/b/c/*.tmp（含 "/"）仅当 plaintextParentPath 返回 "a/b/c" 时匹配。
    // 锚点：plaintextParentPath 循环体 3 迭代——dC→c→dB→b→dA→a→ROOT 终止。
    // ─────────────────────────────────────────────────────────────
    do {
        let vid = "\(prefix)-n6"
        let fix = try NestingFixture(vaultId: vid)
        _ = try fix.plantDirectory(name: "a", dirId: "dA", parentDirIdStr: "ROOT")
        _ = try fix.plantDirectory(name: "b", dirId: "dB", parentDirIdStr: "dA")
        _ = try fix.plantDirectory(name: "c", dirId: "dC", parentDirIdStr: "dB")
        _ = try fix.plantFile(name: "keep.txt", parentDirIdStr: "dC")
        _ = try fix.plantFile(name: "drop.tmp", parentDirIdStr: "dC")
        // 逐层枚举（无规则）→ VFS DB 插入三层目录链
        _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "dA")
        _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "dB")
        // 前提断言：三层 parentId 链完整（循环体每次迭代的 database.getDirectory 依赖）
        let cDir = try fix.database.getDirectory(id: "dC")
        try expect(cDir?.parentId == "dB", "T-N6-前提: c.parentId == b（循环体第 1 迭代上溯目标）")
        let bDir = try fix.database.getDirectory(id: "dB")
        try expect(bDir?.parentId == "dA", "T-N6-前提: b.parentId == a（循环体第 2 迭代上溯目标）")
        let aDir = try fix.database.getDirectory(id: "dA")
        try expect(aDir?.parentId == "ROOT", "T-N6-前提: a.parentId == ROOT（循环体第 3 迭代终止）")
        // 应用含 "/" 路径规则 → 枚举 dC
        engine.applyVaultRulesNonEmitting(vaultId: vid, content: "a/b/c/*.tmp\n")
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "dC")
        let names = Set(items.map { $0.name })
        try expect(!names.contains("drop.tmp"),
            "T-N6-a: a/b/c/*.tmp 规则过滤 drop.tmp（plaintextParentPath=\"a/b/c\" 循环体 3 迭代执行）")
        try expect(names.contains("keep.txt"),
            "T-N6-b: keep.txt 放行（a/b/c/*.tmp 不匹配 keep.txt）")
        engine.applyVaultRulesNonEmitting(vaultId: vid, content: "")
    }

    print("✅ PlaintextParentPathNestingRegression: T-N1~T-N6 all passed (\(checks) checks)")
}
