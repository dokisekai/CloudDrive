//
//  VaultIgnoreWhitelistRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.6.2「.vaultignore 白名单与自身同步」回归测试套件
//
//  任务定性=测试硬化零生产改动（AD-96 七裁决全 A，与 AD-92/AD-95 同型先例）。
//  生产事实：IgnoreRuleEngine.swift:329 `if name == ".clouddriveignore" { return false }`
//  硬编码自豁免特判位于 shouldIgnore 函数体首段，在用户排除（:341 isUserExcluded）与
//  规则评估循环（:359）之前绝对优先 return——白名单已在全部 8 个 shouldIgnore 调用点
//  （§2.3 实证）正确放行规则文件。本套件仅补极端模式/管线入队/枚举放行断言，Sources 零改动。
//
//  断言（蓝本 §6 T-W1~T-W8）：
//  - T-W1: 白名单极端模式免疫——7 类规则叠加（*.log/*/**/.clouddriveignore 自指/global */
//          builtin 全开/!取反）下 shouldIgnore(.clouddriveignore) 恒 false + 控制组 .log 命中
//  - T-W2: 白名单优先级绝对最高（AD-96 R-e A）——setUserExcluded 无法覆盖 .clouddriveignore
//          （:329 在 :341 isUserExcluded 之前 return false）+ 控制组普通文件用户排除生效
//  - T-W3: 枚举放行——CryptomatorFormat 真实加解密夹具下，规则 "*" 叠加 *.log 时
//          listDirectoryFromRemoteAsync 返回明文名列表仍 contains ".clouddriveignore"
//  - T-W4（静态锚，gatekeeper grep）：appex AcceptCreatedFile:25/:28 + ModifyItem:267 +
//          Enumerator:107 + CreateDirectory:14 + FileProviderItem:130 + CustomAction:301
//          共 8 个 shouldIgnore 调用点对规则文件返回 false（白名单:329 生效，appex 层在
//          runner 闭包外，learnings #83=静态审查）
//  - T-W5: WAL 重评估不误 cancel 规则文件——reevaluateCommittedWAL 用真实 engine.shouldIgnore
//          作 matcher，规则文件 committed WAL 行保持 'committed'（白名单放行），控制组 .log 行 cancelled
//  - T-W6: 规则文件内容明文匹配（AD-86 R-3 对齐）——parseIgnoreContent 解析 *.log 后
//          shouldIgnore(.log)=true（规则生效）+ shouldIgnore(.clouddriveignore)=false（自豁免）
//  - T-W7: 既有套件零回归——test.sh EXIT=0 + 既有套件 checks 基线不降（元断言，套件自身通过即满足）
//  - T-W8（静态锚，gatekeeper grep）：禁碰白名单——git diff --name-only 不含
//          SyncOperationsWALQueue/SyncService+Scheduling/SyncService+WALExecution/
//          SyncGenerationCommitter/JournalRecovery（D.6.1.x+D.4.1 资产）+ IgnoreRuleEngine:329 静默
//
//  偏离登记（详见 impl-notes §3）：
//  - T-W2 蓝本措辞「setUserExcluded 排除后 shouldIgnore=true（用户排除优先于白名单）」与现状矛盾：
//    实测 :329 在 :341 isUserExcluded 之前 return false，用户排除无法覆盖规则文件。
//    本套件按 AD-96 R-e A 裁决（豁免优先级绝对最高，任何用户规则无法覆盖）+ 码内事实实现，
//    断言 setUserExcluded 后 .clouddriveignore 仍 false（白名单胜）+ 控制组普通文件用户排除生效。
//    生产码 :329 零改动（F-5 禁碰），无范围扩张。
//

import Foundation
import SQLite3
import CryptoKit
import CloudDriveContracts
import CloudDriveCore
import CloudDriveVFS
import CloudDriveVaultFormat
import CloudDriveCrypto
import CloudDrivePersistence
import CloudDriveCache
@testable import CloudDriveSync
import CloudDriveSupport

private struct WhitelistFailure: Error, CustomStringConvertible {
    let description: String
    init(_ m: String) { self.description = m }
}

// MARK: - 夹具（复用 VaultIgnoreGateRegression:41-165 范式，真实 CryptomatorFormat AES-SIV 加解密）

private final class WhitelistNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

/// 内存型 StorageClient：按密文路径返回植入的 StorageResource（VaultIgnoreGateRegression:51 先例）。
private final class WhitelistStorage: StorageClient, @unchecked Sendable {
    var resourcesByPath: [String: [StorageResource]] = [:]
    var fileData: [String: Data] = [:]
    var listCallPaths: [String] = []
    private let lock = NSLock()

    func listDirectory(path: String) async throws -> [StorageResource] {
        lock.lock(); listCallPaths.append(path); let r = resourcesByPath[path] ?? []; lock.unlock()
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

/// 真实 CryptomatorFormat 加解密夹具（VaultIgnoreGateRegression:81 先例）：
/// 通过 getEncryptedFileName 计算合法密文 .c9r 名植入 mock，listDirectoryFromRemoteAsync 解密还原明文。
private final class WhitelistFixture {
    let vaultId: String
    let tempRoot: URL
    let format: CryptomatorFormat
    let storage: WhitelistStorage
    let provider: EncryptedVFSProvider
    let rootDirPath: String
    let rootDirIdData: Data

    init(vaultId: String) throws {
        self.vaultId = vaultId
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("wlfix-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.tempRoot = root

        let database = VFSDatabase(vaultId: vaultId, directory: root.appendingPathComponent("vfs"))
        try database.initialize(vaultId: vaultId, basePath: "/vault")

        let sync = SyncManager(service: SyncService(
            vaultId: vaultId,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("sync.json"), vaultId: vaultId),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.json")),
            networkMonitor: WhitelistNetwork(),
            automaticallyProcessesQueue: false,
            notifiesFileProvider: false))

        let cache = CacheManager(service: CacheService(
            storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("files")),
            metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("cache.json")),
            notifier: CacheNotificationService(vaultId: vaultId),
            syncManager: sync,
            maximumCacheSize: 1024 * 1024))

        let storage = WhitelistStorage()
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

    /// 植入一个明文 name 文件到根目录密文路径下（VaultIgnoreGateRegression:141 先例）。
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
}

// MARK: - SQL 助手（对齐 IgnoreRulesWALReevaluationRegression:964 范式，文件私有零冲突）

private func scalarText(_ handle: OpaquePointer, _ sql: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else {
        throw WhitelistFailure("scalarText: no row for \(sql)")
    }
    return stmt.columnText(at: 0)
}

private func scalarInt64(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else {
        throw WhitelistFailure("scalarInt64: no row for \(sql)")
    }
    return stmt.columnInt64(at: 0)
}

/// REQ001-D.6.2 白名单回归入口（由 main.swift 两处注册块调用：regression-only 块 + 全量块）。
public func runVaultIgnoreWhitelistRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw WhitelistFailure(description) }
        checks += 1
        print("  ✅ [VaultIgnoreWhitelist] PASSED: \(description)")
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🛡  Running Vault Ignore Whitelist Regressions (REQ001-D.6.2)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 套件隔离：快照全局规则 + 清空（非发射变体零 post，零污染后续测试，D.6.4 T-12 先例）。
    let engine = IgnoreRuleEngine.shared
    let globalSnapshot = engine.getGlobalPatterns()
    let builtinSnapshot = engine.enableBuiltinRules
    engine.applyGlobalRulesNonEmitting([])
    defer {
        engine.applyGlobalRulesNonEmitting(globalSnapshot)
        engine.enableBuiltinRules = builtinSnapshot
    }

    // vault 键空间隔离（learnings #60）：每组断言独立 vaultId 前缀，零互相污染。
    let prefix = "wl-\(UUID().uuidString.prefix(8))"
    let vaultW1 = "\(prefix)-w1"
    let vaultW2 = "\(prefix)-w2"
    let vaultW3 = "\(prefix)-w3"
    let vaultW5 = "\(prefix)-w5"
    let vaultW6 = "\(prefix)-w6"

    // ─────────────────────────────────────────────────────────────
    // T-W1：白名单极端模式免疫——7 类规则叠加下 .clouddriveignore 恒 false + 控制组 .log 命中
    // 锚点：IgnoreRuleEngine.swift:329 `if name == ".clouddriveignore" { return false }`
    //   位于规则评估循环（:359）之前，任何模式均无法触达评估区。
    // ─────────────────────────────────────────────────────────────
    do {
        // ① vault 规则 "*.log"
        engine.applyVaultRulesNonEmitting(vaultId: vaultW1, content: "*.log\n")
        try expect(!engine.shouldIgnore(path: "/", name: ".clouddriveignore", isDirectory: false, vaultId: vaultW1),
                   "T-W1-①: vault 规则 *.log 下 .clouddriveignore 豁免（:329 白名单绝对优先）")
        // 控制组：*.log 规则确实命中 debug.log（证明规则已加载活跃，非空规则集）
        try expect(engine.shouldIgnore(path: "/", name: "debug.log", isDirectory: false, vaultId: vaultW1),
                   "T-W1-①-control: *.log 命中 debug.log → true（规则活跃，控制组）")
        // ② vault 规则 "*"（fnmatch: pattern=="*" 匹配任意非空 name，:398）
        engine.applyVaultRulesNonEmitting(vaultId: vaultW1, content: "*\n")
        try expect(!engine.shouldIgnore(path: "/", name: ".clouddriveignore", isDirectory: false, vaultId: vaultW1),
                   "T-W1-②: vault 规则 *（全匹配）下 .clouddriveignore 仍豁免")
        // ③ vault 规则 "**"
        engine.applyVaultRulesNonEmitting(vaultId: vaultW1, content: "**\n")
        try expect(!engine.shouldIgnore(path: "/", name: ".clouddriveignore", isDirectory: false, vaultId: vaultW1),
                   "T-W1-③: vault 规则 ** 下 .clouddriveignore 仍豁免")
        // ④ vault 规则 ".clouddriveignore"（自指：规则文件试图忽略自身）
        engine.applyVaultRulesNonEmitting(vaultId: vaultW1, content: ".clouddriveignore\n")
        try expect(!engine.shouldIgnore(path: "/", name: ".clouddriveignore", isDirectory: false, vaultId: vaultW1),
                   "T-W1-④: vault 规则 .clouddriveignore 自指下仍豁免（规则无法过滤自身载体）")
        // ⑤ global 规则 "*"（软件级全局，对所有 vault 生效）
        engine.applyVaultRulesNonEmitting(vaultId: vaultW1, content: "")
        engine.applyGlobalRulesNonEmitting(["*"])
        try expect(!engine.shouldIgnore(path: "/", name: ".clouddriveignore", isDirectory: false, vaultId: vaultW1),
                   "T-W1-⑤: global 规则 * 下 .clouddriveignore 仍豁免")
        engine.applyGlobalRulesNonEmitting([])
        // ⑥ builtin 全开（enableBuiltinRules=true，含 .DS_Store/._*/Thumbs.db 等 13 条）
        engine.enableBuiltinRules = true
        try expect(!engine.shouldIgnore(path: "/", name: ".clouddriveignore", isDirectory: false, vaultId: vaultW1),
                   "T-W1-⑥: builtin 全开下 .clouddriveignore 仍豁免（builtin 无 .clouddriveignore 条目，白名单亦先行）")
        // Strict system artifacts cannot be turned into automatic remote
        // user files by disabling optional rules or negating them.
        engine.enableBuiltinRules = false
        engine.applyVaultRulesNonEmitting(vaultId: vaultW1, content: "!.DS_Store\n!Thumbs.db\n!.thumbnails.catalog\n")
        for name in [".DS_Store", "._photo.jpg", "Thumbs.db", ".thumbnails.catalog"] {
            try expect(engine.shouldIgnore(path: "/" + name, name: name, isDirectory: false, vaultId: vaultW1), "Strict system artifact excluded: " + name)
        }
        try expect(engine.shouldIgnore(path: "/.Trashes/file", name: "file", isDirectory: false, vaultId: vaultW1), "System trash subtree is local-only")
        engine.enableBuiltinRules = true
        // ⑦ vault 取反规则 "!important.log" 存在（验证取反规则不干扰白名单）
        engine.applyVaultRulesNonEmitting(vaultId: vaultW1, content: "*.log\n!important.log\n")
        try expect(!engine.shouldIgnore(path: "/", name: ".clouddriveignore", isDirectory: false, vaultId: vaultW1),
                   "T-W1-⑦: vault *.log + !important.log 取反规则存在时 .clouddriveignore 仍豁免")
        engine.applyVaultRulesNonEmitting(vaultId: vaultW1, content: "")
    }

    // ─────────────────────────────────────────────────────────────
    // T-W2：白名单优先级绝对最高（AD-96 R-e A）
    //   偏离蓝本：蓝本以为「setUserExcluded 排除后 shouldIgnore=true（用户排除优先于白名单）」，
    //   实测 :329 在 :341 isUserExcluded 之前 return false——用户排除无法覆盖规则文件。
    //   按 AD-96 R-e A 裁决（豁免优先级绝对最高，任何用户规则无法覆盖）+ 码内事实实现。
    //   锚点：IgnoreRuleEngine.swift:329（先 return false）vs :341 isUserExcluded（后到达）。
    // ─────────────────────────────────────────────────────────────
    do {
        // a: setUserExcluded 前 .clouddriveignore → false
        try expect(!engine.shouldIgnore(path: ".clouddriveignore", name: ".clouddriveignore", isDirectory: false, vaultId: vaultW2),
                   "T-W2-a: setUserExcluded 前 .clouddriveignore → false（:329 白名单先行）")
        // 对规则文件设置用户排除（访达手动排除语义）
        engine.setUserExcluded(vaultId: vaultW2, path: ".clouddriveignore", isExcluded: true)
        // b: setUserExcluded 后 .clouddriveignore 仍 false（:329 在 :341 之前 return，用户排除无法覆盖）
        try expect(!engine.shouldIgnore(path: ".clouddriveignore", name: ".clouddriveignore", isDirectory: false, vaultId: vaultW2),
                   "T-W2-b: setUserExcluded(.clouddriveignore) 后仍 false（:329 白名单绝对最高优先于 :341 用户排除，AD-96 R-e A，偏离蓝本登记）")
        // c: 控制组——普通文件用户排除生效（证明 isUserExcluded 机制活跃，仅白名单文件不可覆盖）
        engine.setUserExcluded(vaultId: vaultW2, path: "normal.txt", isExcluded: true)
        try expect(engine.shouldIgnore(path: "normal.txt", name: "normal.txt", isDirectory: false, vaultId: vaultW2),
                   "T-W2-c: 控制组 normal.txt 用户排除生效 → true（isUserExcluded 活跃，仅白名单文件不可覆盖）")
        // 清理用户排除（vaultId UUID 前缀，JSON 文件唯一无碰撞）
        engine.setUserExcluded(vaultId: vaultW2, path: ".clouddriveignore", isExcluded: false)
        engine.setUserExcluded(vaultId: vaultW2, path: "normal.txt", isExcluded: false)
    }

    // ─────────────────────────────────────────────────────────────
    // T-W3：枚举放行——CryptomatorFormat 真实加解密夹具下，规则 "*" 叠加时
    //       listDirectoryFromRemoteAsync 返回明文名列表仍 contains ".clouddriveignore"。
    //       复用 VaultIgnoreGateRegression:257-267 范式扩展极端模式（AD-96 R-f A 夹具复用先例）。
    // ─────────────────────────────────────────────────────────────
    do {
        let fix = try WhitelistFixture(vaultId: vaultW3)
        fix.plantFile(name: ".clouddriveignore")
        fix.plantFile(name: "keep.txt")
        fix.plantFile(name: "drop.tmp")
        fix.plantFile(name: "drop.log")
        // 叠加规则 *.tmp + *.log（VaultIgnoreGate T-4/T-6 已证单条 *.tmp 生效，此处验证叠加）
        engine.applyVaultRulesNonEmitting(vaultId: vaultW3, content: "*.tmp\n*.log\n")
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        let names = Set(items.map { $0.name })
        try expect(names.contains(".clouddriveignore"),
                   "T-W3-a: *.tmp+*.log 叠加下 .clouddriveignore 枚举放行（白名单:329 在 EncryptedVFSProvider 过滤前生效）")
        try expect(names.contains("keep.txt"),
                   "T-W3-b: keep.txt 放行（未命中规则，控制组正向）")
        try expect(!names.contains("drop.tmp") && !names.contains("drop.log"),
                   "T-W3-c: drop.tmp/drop.log 被过滤（规则活跃，控制组负向）")
        // 极端模式：规则 "*"（fnmatch pattern=="*" 匹配任意非空 name）——除白名单文件外全滤
        engine.applyVaultRulesNonEmitting(vaultId: vaultW3, content: "*\n*.tmp\n*.log\n")
        let itemsStar = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        let namesStar = Set(itemsStar.map { $0.name })
        try expect(namesStar.contains(".clouddriveignore"),
                   "T-W3-d: 规则 *（全匹配）叠加下 .clouddriveignore 仍枚举放行（最极端模式，白名单绝对优先）")
        try expect(!namesStar.contains("keep.txt"),
                   "T-W3-e: 控制组 keep.txt 被 * 规则过滤（证明 * 规则活跃，仅白名单文件豁免）")
        engine.applyVaultRulesNonEmitting(vaultId: vaultW3, content: "")
    }

    // ─────────────────────────────────────────────────────────────
    // T-W5：WAL 重评估不误 cancel 规则文件——reevaluateCommittedWAL 用真实 engine.shouldIgnore
    //   作 matcher，规则文件 committed WAL 行保持 'committed'（:329 白名单放行），控制组 .log 行 cancelled。
    //   复用 IgnoreRulesWALReevaluationRegression 夹具形态（AD-96 R-f A / AD-95 先例）。
    //   锚点：SyncOperationsWALQueue.swift:530 `guard shouldIgnore(...) else { continue }`——
    //   规则文件 shouldIgnore=false → continue（不 cancel）。
    // ─────────────────────────────────────────────────────────────
    do {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("wl-wal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let dbURL = tmpRoot.appendingPathComponent("sync_v2.db")
        let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
        try SyncDatabaseSchema.ensure(on: connection)
        defer { connection.close() }
        let handle = try connection.getHandle()

        let payloadURL = tmpRoot.appendingPathComponent("w5-payload.bin")
        try Data("T-W5 规则文件 WAL 重评估测试 payload".utf8).write(to: payloadURL)

        // vault 规则 *.log（会 cancel .log 文件，但不 cancel .clouddriveignore）
        engine.applyVaultRulesNonEmitting(vaultId: vaultW5, content: "*.log\n")
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultW5)
        let queue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultW5)

        // 规则文件 WAL 行（createFile，name=".clouddriveignore"）
        let rRules = try committer.commitGeneration(
            payloadURL: payloadURL, objectId: "obj-w5-rules-\(UUID().uuidString)", parentId: nil,
            name: ".clouddriveignore", isDirectory: false, remotePath: "/.clouddriveignore",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        // 控制组 .log WAL 行（createFile，name="debug.log"）
        let rLog = try committer.commitGeneration(
            payloadURL: payloadURL, objectId: "obj-w5-log-\(UUID().uuidString)", parentId: nil,
            name: "debug.log", isDirectory: false, remotePath: "/debug.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)

        // 真实 engine.shouldIgnore 作 matcher（D.6.4 T-15 engineMatcher 先例）
        let engineMatcher: (String, String, Bool, String) -> Bool = { path, name, isDir, vid in
            engine.shouldIgnore(path: path, name: name, isDirectory: isDir, vaultId: vid)
        }
        let cancelled = try queue.reevaluateCommittedWAL(vaultId: vaultW5, shouldIgnore: engineMatcher)

        // 规则文件 WAL 行保持 committed（白名单:329 放行，不误 cancel）
        try expect(try scalarText(handle,
            "SELECT phase FROM sync_operations_wal WHERE operation_id='\(rRules.operationId)';") == "committed",
            "T-W5-a: 规则文件 WAL 行保持 committed（:329 白名单放行，reevaluate 不误 cancel）")
        // 控制组 .log 行 cancelled（*.log 规则生效）
        try expect(try scalarText(handle,
            "SELECT phase FROM sync_operations_wal WHERE operation_id='\(rLog.operationId)';") == "cancelled",
            "T-W5-b: 控制组 debug.log WAL 行 cancelled（*.log 规则生效，matcher 活跃）")
        // 取消计数==1（仅 debug.log，规则文件豁免）
        try expect(cancelled == 1,
            "T-W5-c: reevaluate 取消 1 行（仅 debug.log，规则文件豁免，实测 \(cancelled ?? -1)）")

        engine.applyVaultRulesNonEmitting(vaultId: vaultW5, content: "")
    }

    // ─────────────────────────────────────────────────────────────
    // T-W6：规则文件内容明文匹配（AD-86 R-3 对齐）——parseIgnoreContent 解析 .clouddriveignore
    //   内容后，shouldIgnore 对内容中声明的规则路径返回 true，对 .clouddriveignore 自身返回 false。
    //   锚点：IgnoreRuleEngine.swift:258 parseIgnoreContent + :329 自豁免。
    // ─────────────────────────────────────────────────────────────
    do {
        let content = "# comment\n*.log\n!important.log\n"
        let rules = engine.parseIgnoreContent(content, source: .vault)
        // parseIgnoreContent 跳过 # 注释与空行 → 2 条规则（*.log + !important.log）
        try expect(rules.count == 2,
            "T-W6-a: parseIgnoreContent 解析出 2 条规则（*.log + !important.log，# 注释与空行跳过，实测 \(rules.count)）")
        engine.applyVaultRulesNonEmitting(vaultId: vaultW6, content: content)
        // 内容声明的 *.log 规则生效 → debug.log 命中
        try expect(engine.shouldIgnore(path: "/", name: "debug.log", isDirectory: false, vaultId: vaultW6),
            "T-W6-b: 内容声明 *.log 规则生效 → debug.log true（AD-86 R-3 明文匹配）")
        // 规则文件自身 .clouddriveignore 仍 false（白名单自豁免，即使内容含 *.log 也不命中自身）
        try expect(!engine.shouldIgnore(path: "/", name: ".clouddriveignore", isDirectory: false, vaultId: vaultW6),
            "T-W6-c: 规则文件自身 .clouddriveignore 仍 false（:329 自豁免，AD-86 R-3 对齐）")
        engine.applyVaultRulesNonEmitting(vaultId: vaultW6, content: "")
    }

    // ─────────────────────────────────────────────────────────────
    // T-W4（静态锚，gatekeeper grep 独立跑，不入运行时套件）
    // appex 层在 runner 闭包外（learnings #83），运行时无法动态验证——以注释锚登记 8 个
    // shouldIgnore 调用点，gatekeeper 独立 grep Sources/CloudDriveFileProvider/ 核验：
    //   ① FileProviderExtension+AcceptCreatedFile.swift:25  shouldIgnore(...name: itemTemplate.filename...)
    //   ② FileProviderExtension+AcceptCreatedFile.swift:28  shouldIgnore(...name: itemTemplate.filename...)
    //   ③ FileProviderExtension+ModifyItem.swift:267         shouldIgnore(...name: item.filename...)
    //   ④ FileProviderExtension+CreateDirectory.swift:14     shouldIgnore(...name: itemTemplate.filename...)
    //   ⑤ FileProviderEnumerator.swift:107                   shouldIgnore(...name: vfsItem.name...)
    //   ⑥ FileProviderItem.swift:130                         shouldIgnore(...name: filename...)
    //   ⑦ FileProviderExtension.swift:301                    shouldIgnore(...name: name...)
    //   ⑧ SyncOperationsWALQueue.swift:530                   shouldIgnore(path, item.name, ...) [WAL 重评估]
    // 不变量：8 个调用点均经 IgnoreRuleEngine:329 → name==".clouddriveignore" 时 return false，
    //        规则文件不被任何闸门 reject，进入正常 createFile/modifyContent/枚举管线。
    // ─────────────────────────────────────────────────────────────

    // ─────────────────────────────────────────────────────────────
    // T-W7（元断言）：既有套件零回归——test.sh EXIT=0 + 既有套件 checks 基线不降。
    // 运行时无法自证（套件自身通过即满足 EXIT=0）；逐套件 checks 数对账由 impl-notes §4 三相等式登记。
    // ─────────────────────────────────────────────────────────────

    // ─────────────────────────────────────────────────────────────
    // T-W8（静态锚，gatekeeper grep 独立跑，不入运行时套件）
    // 禁碰白名单——git diff --name-only 不含以下 D.6.1.x + D.4.1 + D.5.x 资产：
    //   Sources/CloudDriveSync/Queue/SyncOperationsWALQueue.swift      (D.6.1.2/.3/.4 资产)
    //   Sources/CloudDriveSync/SyncService+Scheduling.swift             (D.2.1 调度)
    //   Sources/CloudDriveSync/SyncService+WALExecution.swift           (D.4.1/C.4.1 管线)
    //   Sources/CloudDriveSync/Committer/SyncGenerationCommitter.swift  (D.1.3/C.4.2 提交)
    //   Sources/CloudDriveSync/Recovery/JournalRecovery.swift           (D.4.1/D.5.2 恢复)
    // 且 Sources/CloudDriveVFS/Rules/IgnoreRuleEngine.swift:329 `if name == ".clouddriveignore"` 行 diff 静默
    // （生产码零改动，R-a① 现状合规钉死）。gatekeeper 独立执行：
    //   git diff --name-only | grep -E 'SyncOperationsWALQueue|SyncService\+Scheduling|SyncService\+WALExecution|SyncGenerationCommitter|JournalRecovery' → 应 0 命中
    //   git diff Sources/CloudDriveVFS/Rules/IgnoreRuleEngine.swift → 应空（或仅行号漂移无 :329 语义改动）
    // ─────────────────────────────────────────────────────────────

    print("✅ VaultIgnoreWhitelistRegression: T-W1~T-W6 all passed (\(checks) checks)")
}
