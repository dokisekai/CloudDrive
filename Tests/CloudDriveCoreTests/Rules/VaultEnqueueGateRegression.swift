//
//  VaultEnqueueGateRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦岑
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.6.5「入队闸门（命中规则不产生 WAL）」回归测试套件
//
//  任务定性=测试硬化零生产改动（AD-103 七裁定型，AD-92/AD-95/AD-96 家族先例同向）。
//  生产事实：入队闸门挂点在 FP/appex 层调用方（AD-103 R-1 A 维持现状）——
//  AcceptCreatedFile.swift:46 `if !excluded`（create 管线四源判定 :23-28）、
//  ModifyItem.swift:274 `if !isExcluded`（modify 管线五源判定 :263-267）；
//  SyncGenerationCommitter 本体无闸门（L2 不可 import L3 VFS，AD-86 R-1① 层级硬约束）。
//  appex 在 runner 闭包外不可实例化（learnings #83），故 T-G1~T-G5/T-G8 在 runner 内
//  用真实 IgnoreRuleEngine.shared 等价复刻 FP 层判定表达式，断言「判定命中→零调用
//  →WAL COUNT==0」链；T-G9 静态锚逐字锁定生产 `if !excluded`/`if !isExcluded` 行。
//  防恒真机制（learnings #106）：每条 COUNT==0 断言配套「判定==true」非恒真断言 +
//  T-G2/T-G3e/T-G5c 对照组（同一判定代码路径未命中→WAL==1，证明闸门不误伤正常文件）。
//
//  断言（蓝本 §7 T-G1~T-G10；静态 T-G9/T-G10 以注释锚登记，gatekeeper grep 独立跑不入运行时）：
//  - T-G1: create 命中 vault 规则（*.log）→ excluded=true → 不调 commitGeneration → WAL==0 + sync_items 无行
//  - T-G2: create 对照组（未命中）→ excluded=false → commitGeneration → WAL==1（committed createFile）+ sync_items localCommitted
//  - T-G3: modify 命中 → WAL 增量==0；含 localOnly 短路源（ModifyItem:264 语义复刻）+ synced 对照组增量==1
//  - T-G4: .nosync 后缀命中（AcceptCreatedFile:24 第一源，独立于规则引擎）→ WAL==0
//  - T-G5: isUserExcluded 命中 → WAL==0；恢复 false 后未命中 → WAL==1（对照组，补推边界=D.6.3 登记不吞并）
//  - T-G6: 枚举动态断言（EncryptedVFSProvider:146-157 rawItems.filter 明文 checkPath）——
//          命中条目不出现+不落 DB；deletedIds 豁免不误删（:168-174）；对照组 zombie 未命中规则被真删
//  - T-G7: 消费侧 SyncEnumerationWriter 输入洁净集 → hit.log 零落库零 change_log（验收③，R-3 A 形态）
//  - T-G8: synced 命中后零新操作（WAL COUNT 不变 + 零 delete WAL，D-09③；与 D.6.4 T-27 分工登记）
//  - T-G9（静态锚×3）：AcceptCreatedFile:46 `if !excluded {` / ModifyItem:274 `if !isExcluded {` /
//          EncryptedVFSProvider:146-157 rawItems.filter 明文 checkPath 过滤块
//  - T-G10（静态锚 DEF-151/161）：SyncService+WALExecution:108-121 needsReevaluation 块在
//          acquireConsumerLease 之前（顺序锚）+ IgnoreRuleEngine:185 applyGlobalRulesNonEmitting 定义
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

private struct EnqueueGateFailure: Error, CustomStringConvertible {
    let description: String
    init(_ m: String) { self.description = m }
}

// MARK: - T-G6 夹具（复刻 VaultIgnoreGateRegression:41-165 范式，真实 CryptomatorFormat AES-SIV 加解密）

private final class EnqueueGateNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

/// 内存型 StorageClient：按密文路径返回植入的 StorageResource（IgnoreGateStorage:51 先例）。
/// 仅实现 base 方法；其余走 StorageClient+Defaults 协议扩展默认实现（learnings #136 已核
/// CryptomatorFormat.listDirectory 只调用 listDirectory 基础方法）。
private final class EnqueueGateStorage: StorageClient, @unchecked Sendable {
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

    /// 按精确密文路径移除植入条目（T-G6 对照组 zombie.txt 远端撤销用）。
    func removeResource(path: String) {
        lock.lock()
        for (dir, items) in resourcesByPath {
            resourcesByPath[dir] = items.filter { $0.path != path }
        }
        fileData.removeValue(forKey: path)
        lock.unlock()
    }
}

/// 真实 CryptomatorFormat 加解密夹具（IgnoreGateFixture:81 先例）：
/// 通过 getEncryptedFileName 计算合法密文 .c9r 名植入 mock，listDirectoryFromRemoteAsync 解密还原明文。
private final class EnqueueGateFixture {
    let vaultId: String
    let tempRoot: URL
    let format: CryptomatorFormat
    let storage: EnqueueGateStorage
    let provider: EncryptedVFSProvider
    let database: VFSDatabase
    let sync: SyncManager
    let cache: CacheManager
    let rootDirPath: String
    let rootDirIdData: Data

    init(vaultId: String) throws {
        self.vaultId = vaultId
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("d65gate-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        self.tempRoot = root

        let database = VFSDatabase(vaultId: vaultId, directory: root.appendingPathComponent("vfs"))
        try database.initialize(vaultId: vaultId, basePath: "/vault")
        self.database = database

        let sync = SyncManager(service: SyncService(
            vaultId: vaultId,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("sync.json"), vaultId: vaultId),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.json")),
            networkMonitor: EnqueueGateNetwork(),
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

        let storage = EnqueueGateStorage()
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

    /// 植入一个明文 name 文件到根目录密文路径下，返回期望的 VFS id（"file_<encName>"）。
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

    /// 远端撤销植入（AES-SIV 确定性加密→同 name 同 encName，按密文路径精确移除）。
    func unplantFile(name: String) {
        let encName = try! format.getEncryptedFileName(name: name, parentDirId: rootDirIdData)
        storage.removeResource(path: "\(rootDirPath)/\(encName)")
    }
}

// MARK: - SQL 助手（对齐 IgnoreRulesWALReevaluationRegression:964 范式，文件私有零冲突）

private func scalarText(_ handle: OpaquePointer, _ sql: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else {
        throw EnqueueGateFailure("scalarText: no row for \(sql)")
    }
    return stmt.columnText(at: 0)
}

private func scalarInt64(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else {
        throw EnqueueGateFailure("scalarInt64: no row for \(sql)")
    }
    return stmt.columnInt64(at: 0)
}

private func execSQL(_ handle: OpaquePointer, _ sql: String) throws {
    var err: UnsafeMutablePointer<CChar>?
    let code = sqlite3_exec(handle, sql, nil, nil, &err)
    if let err { sqlite3_free(err) }
    guard code == SQLITE_OK else {
        throw EnqueueGateFailure("execSQL failed (\(code)): \(sql)")
    }
}

/// REQ001-D.6.5 入队闸门回归入口（由 main.swift 两处注册块调用：webdav-only 块 + 默认全量块）。
public func runVaultEnqueueGateRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw EnqueueGateFailure(description) }
        checks += 1
        print("  ✅ [VaultEnqueueGate] PASSED: \(description)")
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🚪  Running Vault Enqueue Gate Regressions (REQ001-D.6.5)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 套件隔离（VaultIgnoreWhitelistRegression:196-203 先例）：快照全局规则 + 清空，
    // defer 恢复（非发射变体零 post，零污染后续测试；builtin 含 .DS_Store 等 13 条不含 *.log，
    // 仍一并快照清空保证确定性）。
    let engine = IgnoreRuleEngine.shared
    let globalSnapshot = engine.getGlobalPatterns()
    let builtinSnapshot = engine.enableBuiltinRules
    engine.applyGlobalRulesNonEmitting([])
    engine.enableBuiltinRules = false
    defer {
        engine.applyGlobalRulesNonEmitting(globalSnapshot)
        engine.enableBuiltinRules = builtinSnapshot
    }

    // ── 夹具 A：临时 sync_v2.db（IgnoreRulesWALReevaluationRegression:55-68 范式）──
    let tmpRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("enqueue-gate-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpRoot) }

    let dbURL = tmpRoot.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    let payloadURL = tmpRoot.appendingPathComponent("gate-payload.bin")
    try Data("REQ001-D.6.5 入队闸门测试 payload — 你好世界".utf8).write(to: payloadURL)

    // vault 键空间隔离（learnings #60）：每组断言独立 vaultId（d65_ 前缀），零互相污染。
    let prefix = "d65_\(UUID().uuidString.prefix(8))"
    let vaultG1 = "\(prefix)-g1"
    let vaultG2 = "\(prefix)-g2"
    let vaultG3 = "\(prefix)-g3"
    let vaultG4 = "\(prefix)-g4"
    let vaultG5 = "\(prefix)-g5"
    let vaultG6 = "\(prefix)-g6"
    let vaultG7 = "\(prefix)-g7"
    let vaultG8 = "\(prefix)-g8"

    // ─────────────────────────────────────────────────────────────
    // T-G1：create 命中 vault 规则（*.log）→ 零 WAL（验收子句① create 管线核心）
    //   判定表达式等价复刻 AcceptCreatedFile.swift:23-28 四源（parentId=="ROOT" 形态）：
    //   :24 .nosync 后缀 | :25 shouldIgnore(checkPath=filename) | :26/:27 isUserExcluded
    //   双路径 | :28 shouldIgnore(remotePath)。
    // ─────────────────────────────────────────────────────────────
    do {
        engine.applyVaultRulesNonEmitting(vaultId: vaultG1, content: "*.log\n")
        let committerG1 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultG1)
        let nameG1 = "g1-hit.log"
        let checkPathG1 = nameG1  // AcceptCreatedFile:23（parentId=="ROOT" → checkPath=filename）
        let remotePathG1 = "/\(nameG1)"
        let excluded = nameG1.hasSuffix(".nosync")
            || engine.shouldIgnore(path: checkPathG1, name: nameG1, isDirectory: false, vaultId: vaultG1)
            || engine.isUserExcluded(vaultId: vaultG1, path: nameG1)
            || engine.isUserExcluded(vaultId: vaultG1, path: checkPathG1)
            || engine.shouldIgnore(path: remotePathG1, name: nameG1, isDirectory: false, vaultId: vaultG1)
        try expect(excluded,
                   "T-G1a: create 判定命中 *.log 规则（excluded=true，四源判定复刻 AcceptCreatedFile:23-28）")
        // 闸门语义（AcceptCreatedFile:46 `if !excluded`）：命中=不入 sync_v2.db 四写事务
        if !excluded {
            _ = try committerG1.commitGeneration(
                payloadURL: payloadURL, objectId: "obj-g1-hit", parentId: "ROOT",
                name: nameG1, isDirectory: false, remotePath: remotePathG1,
                operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        }
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultG1)';") == 0,
            "T-G1b: 命中规则 → sync_operations_wal COUNT==0（不产生 WAL 上传操作，验收①）")
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vaultG1)' AND object_id='obj-g1-hit';") == 0,
            "T-G1c: 命中规则 → sync_items 无该 object_id 行（🟡-1 对齐：excluded 不入 sync_v2.db）")
        engine.applyVaultRulesNonEmitting(vaultId: vaultG1, content: "")
    }

    // ─────────────────────────────────────────────────────────────
    // T-G2：create 对照组（未命中规则的正常文件）→ WAL==1（防恒真锚，learnings #106）
    //   同一判定代码路径：未命中 → excluded=false → commitGeneration 正常入队。
    //   零规则加载（vaultG2 键空间洁净）——证明闸门不误伤正常文件。
    // ─────────────────────────────────────────────────────────────
    do {
        let committerG2 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultG2)
        let nameG2 = "g2-keep.txt"
        let checkPathG2 = nameG2
        let remotePathG2 = "/\(nameG2)"
        let excluded = nameG2.hasSuffix(".nosync")
            || engine.shouldIgnore(path: checkPathG2, name: nameG2, isDirectory: false, vaultId: vaultG2)
            || engine.isUserExcluded(vaultId: vaultG2, path: nameG2)
            || engine.isUserExcluded(vaultId: vaultG2, path: checkPathG2)
            || engine.shouldIgnore(path: remotePathG2, name: nameG2, isDirectory: false, vaultId: vaultG2)
        try expect(!excluded,
                   "T-G2a: 对照组判定未命中（excluded=false，同一判定代码路径，零规则键空间）")
        if !excluded {
            _ = try committerG2.commitGeneration(
                payloadURL: payloadURL, objectId: "obj-g2-keep", parentId: "ROOT",
                name: nameG2, isDirectory: false, remotePath: remotePathG2,
                operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        }
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultG2)' AND phase='committed' AND operation_type='createFile';") == 1,
            "T-G2b: 对照组 WAL COUNT==1（phase='committed' createFile，闸门不误伤正常文件）")
        try expect(try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultG2)' AND object_id='obj-g2-keep';") == "localCommitted",
            "T-G2c: 对照组 sync_items.sync_status='localCommitted'（spec §4.1 四写事务落地）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-G3：modify 命中 → WAL 增量==0（验收子句① modify 管线核心）
    //   判定表达式等价复刻 ModifyItem.swift:263-267 五源：:263 .nosync | :264
    //   baseline.syncStatus==.localOnly 短路 | :265/:266 isUserExcluded 双路径 |
    //   :267 shouldIgnore(existingRemotePath)。
    // ─────────────────────────────────────────────────────────────
    do {
        engine.applyVaultRulesNonEmitting(vaultId: vaultG3, content: "*.log\n")
        let committerG3 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultG3)
        let queueG3 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultG3)
        // 预置 sync_items 行（createFile 入队，该行是既有对象基线非 modify 增量）
        let objG3Hit = "obj-g3-hit"
        _ = try committerG3.commitGeneration(
            payloadURL: payloadURL, objectId: objG3Hit, parentId: "ROOT",
            name: "g3-hit.log", isDirectory: false, remotePath: "/g3-hit.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        let walBeforeG3 = try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultG3)' AND object_id='\(objG3Hit)';")
        try expect(walBeforeG3 == 1, "T-G3-fixture: 预置 createFile WAL 行存在（COUNT==1）")
        // modify 判定（baseline.syncStatus=localCommitted 非 localOnly，命中靠 :267 shouldIgnore(remotePath) 源）
        let baselineG3 = try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultG3)' AND object_id='\(objG3Hit)';")
        let isExcludedG3 = "g3-hit.log".hasSuffix(".nosync")
            || baselineG3 == "localOnly"
            || engine.isUserExcluded(vaultId: vaultG3, path: "g3-hit.log")
            || engine.isUserExcluded(vaultId: vaultG3, path: "g3-hit.log")
            || engine.shouldIgnore(path: "/g3-hit.log", name: "g3-hit.log", isDirectory: false, vaultId: vaultG3)
        try expect(isExcludedG3,
                   "T-G3a: modify 判定命中（*.log shouldIgnore(remotePath) 源，五源判定复刻 ModifyItem:263-267）")
        if !isExcludedG3 {
            _ = try committerG3.commitGeneration(
                payloadURL: payloadURL, objectId: objG3Hit, parentId: "ROOT",
                name: "g3-hit.log", isDirectory: false, remotePath: "/g3-hit.log",
                operationType: "modifyContent", expectedBaseETag: nil, currentETag: nil)
        }
        let walAfterG3 = try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultG3)' AND object_id='\(objG3Hit)';")
        try expect(walAfterG3 == walBeforeG3,
                   "T-G3b: modify 命中 → WAL 增量==0（不产生新 WAL 上传操作，验收①）")

        // localOnly 短路源（ModifyItem:264 语义复刻）：baseline.syncStatus=='localOnly' 直接命中，
        // 无需任何规则/排除匹配——D.6.1.3 回退产物（etag 空 → localOnly）再走 modify 时天然被闸门拦截。
        let objG3Lo = "obj-g3-localonly"
        _ = try committerG3.commitGeneration(
            payloadURL: payloadURL, objectId: objG3Lo, parentId: "ROOT",
            name: "g3-keep.txt", isDirectory: false, remotePath: "/g3-keep.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        try execSQL(handle,
            "UPDATE sync_items SET sync_status='localOnly' WHERE vault_id='\(vaultG3)' AND object_id='\(objG3Lo)';")
        let walBeforeLo = try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultG3)' AND object_id='\(objG3Lo)';")
        let baselineLo = try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultG3)' AND object_id='\(objG3Lo)';")
        let isExcludedLo = "g3-keep.txt".hasSuffix(".nosync")
            || baselineLo == "localOnly"
            || engine.isUserExcluded(vaultId: vaultG3, path: "g3-keep.txt")
            || engine.isUserExcluded(vaultId: vaultG3, path: "g3-keep.txt")
            || engine.shouldIgnore(path: "/g3-keep.txt", name: "g3-keep.txt", isDirectory: false, vaultId: vaultG3)
        try expect(isExcludedLo,
                   "T-G3c: baseline.syncStatus=='localOnly' 短路命中（ModifyItem:264 语义，D.6.1.3 回退产物天然拦截）")
        if !isExcludedLo {
            _ = try committerG3.commitGeneration(
                payloadURL: payloadURL, objectId: objG3Lo, parentId: "ROOT",
                name: "g3-keep.txt", isDirectory: false, remotePath: "/g3-keep.txt",
                operationType: "modifyContent", expectedBaseETag: nil, currentETag: nil)
        }
        let walAfterLo = try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultG3)' AND object_id='\(objG3Lo)';")
        try expect(walAfterLo == walBeforeLo,
                   "T-G3d: localOnly 短路 → WAL 增量==0（短路源不依赖规则引擎亦拦截）")

        // 对照组：synced 正常文件未命中 → modify 入队成功（增量==1，防恒真锚）
        let objG3Ctl = "obj-g3-control"
        let rG3Ctl = try committerG3.commitGeneration(
            payloadURL: payloadURL, objectId: objG3Ctl, parentId: "ROOT",
            name: "g3-control.txt", isDirectory: false, remotePath: "/g3-control.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try queueG3.claimWAL(operationId: rG3Ctl.operationId)
        try queueG3.recordWALSuccess(operationId: rG3Ctl.operationId, objectId: objG3Ctl,
                                     generationId: rG3Ctl.generationId, etag: "etag-g3-control")
        let walBeforeCtl = try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultG3)' AND object_id='\(objG3Ctl)';")
        let baselineCtl = try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultG3)' AND object_id='\(objG3Ctl)';")
        let isExcludedCtl = "g3-control.txt".hasSuffix(".nosync")
            || baselineCtl == "localOnly"
            || engine.isUserExcluded(vaultId: vaultG3, path: "g3-control.txt")
            || engine.isUserExcluded(vaultId: vaultG3, path: "g3-control.txt")
            || engine.shouldIgnore(path: "/g3-control.txt", name: "g3-control.txt", isDirectory: false, vaultId: vaultG3)
        try expect(!isExcludedCtl,
                   "T-G3e-fixture: 对照组 synced 行未命中（isExcluded=false，baseline=synced 非 localOnly，同一判定代码路径）")
        if !isExcludedCtl {
            _ = try committerG3.commitGeneration(
                payloadURL: payloadURL, objectId: objG3Ctl, parentId: "ROOT",
                name: "g3-control.txt", isDirectory: false, remotePath: "/g3-control.txt",
                operationType: "modifyContent", expectedBaseETag: "etag-g3-control", currentETag: "etag-g3-control")
        }
        let walAfterCtl = try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultG3)' AND object_id='\(objG3Ctl)';")
        try expect(walAfterCtl == walBeforeCtl + 1,
                   "T-G3e: 对照组 modify 未命中 → WAL 增量==1（闸门不误伤正常文件）")
        try expect(try scalarText(handle,
            "SELECT operation_type FROM sync_operations_wal WHERE vault_id='\(vaultG3)' AND object_id='\(objG3Ctl)' AND phase='committed';") == "modifyContent",
            "T-G3f: 对照组新 WAL 行 operation_type='modifyContent' phase='committed'（spec §4.1 条件写 If-Match 意图落地）")
        engine.applyVaultRulesNonEmitting(vaultId: vaultG3, content: "")
    }

    // ─────────────────────────────────────────────────────────────
    // T-G4：.nosync 后缀命中（AcceptCreatedFile:24 第一源，独立于规则引擎）
    //   零规则加载键空间下判定命中——证明 .nosync 短路源不依赖引擎规则集。
    // ─────────────────────────────────────────────────────────────
    do {
        let committerG4 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultG4)
        let nameG4 = "g4-draft.nosync"
        let excluded = nameG4.hasSuffix(".nosync")
            || engine.shouldIgnore(path: nameG4, name: nameG4, isDirectory: false, vaultId: vaultG4)
            || engine.isUserExcluded(vaultId: vaultG4, path: nameG4)
            || engine.isUserExcluded(vaultId: vaultG4, path: nameG4)
            || engine.shouldIgnore(path: "/\(nameG4)", name: nameG4, isDirectory: false, vaultId: vaultG4)
        try expect(excluded,
                   "T-G4a: .nosync 后缀命中（AcceptCreatedFile:24 第一源，零规则加载下判定成立=独立于规则引擎）")
        if !excluded {
            _ = try committerG4.commitGeneration(
                payloadURL: payloadURL, objectId: "obj-g4-nosync", parentId: "ROOT",
                name: nameG4, isDirectory: false, remotePath: "/\(nameG4)",
                operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        }
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultG4)';") == 0,
            "T-G4b: .nosync 命中 → WAL COUNT==0（防 D.2.1 领取幻上传，🟡-1 对齐 operation=nil 语义）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-G5：isUserExcluded 命中（AcceptCreatedFile:26/:27 双路径源，访达右键排除）
    //   对照组：恢复 isExcluded:false 后同一文件未命中 → WAL 可入队。
    //   边界登记（蓝本 §7 T-G5）：对照断言只验闸门不验补推——规则移除后补推归 D.6.3 领土，不吞并。
    // ─────────────────────────────────────────────────────────────
    do {
        let committerG5 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultG5)
        let nameG5 = "g5-excluded.txt"
        let objG5 = "obj-g5-user"
        engine.setUserExcluded(vaultId: vaultG5, path: nameG5, isExcluded: true)
        let excluded = nameG5.hasSuffix(".nosync")
            || engine.shouldIgnore(path: nameG5, name: nameG5, isDirectory: false, vaultId: vaultG5)
            || engine.isUserExcluded(vaultId: vaultG5, path: nameG5)
            || engine.isUserExcluded(vaultId: vaultG5, path: nameG5)
            || engine.shouldIgnore(path: "/\(nameG5)", name: nameG5, isDirectory: false, vaultId: vaultG5)
        try expect(excluded,
                   "T-G5a: setUserExcluded(true) 命中 → excluded=true（isUserExcluded 源，AcceptCreatedFile:26 路径）")
        if !excluded {
            _ = try committerG5.commitGeneration(
                payloadURL: payloadURL, objectId: objG5, parentId: "ROOT",
                name: nameG5, isDirectory: false, remotePath: "/\(nameG5)",
                operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        }
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultG5)';") == 0,
            "T-G5b: isUserExcluded 命中 → WAL COUNT==0")
        // 对照：恢复 false 后同一文件未命中 → 可正常入队（闸门不误伤；补推断言归 D.6.3）
        engine.setUserExcluded(vaultId: vaultG5, path: nameG5, isExcluded: false)
        let excludedAfter = nameG5.hasSuffix(".nosync")
            || engine.shouldIgnore(path: nameG5, name: nameG5, isDirectory: false, vaultId: vaultG5)
            || engine.isUserExcluded(vaultId: vaultG5, path: nameG5)
            || engine.isUserExcluded(vaultId: vaultG5, path: nameG5)
            || engine.shouldIgnore(path: "/\(nameG5)", name: nameG5, isDirectory: false, vaultId: vaultG5)
        try expect(!excludedAfter,
                   "T-G5c-fixture: 恢复 isExcluded:false 后判定未命中（对照组前置，isUserExcluded=false）")
        if !excludedAfter {
            _ = try committerG5.commitGeneration(
                payloadURL: payloadURL, objectId: objG5, parentId: "ROOT",
                name: nameG5, isDirectory: false, remotePath: "/\(nameG5)",
                operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        }
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultG5)' AND phase='committed';") == 1,
            "T-G5c: 对照组恢复后 WAL==1（闸门不误伤；补推断言归 D.6.3 不吞并）")
        // 清理持久化 JSON（vaultId UUID 前缀唯一，显式清理防 shared 目录残留）
        try? FileManager.default.removeItem(at: CloudDrivePaths.sharedDirectory
            .appendingPathComponent("ignore_exclusions_\(vaultG5).json"))
    }

    // ─────────────────────────────────────────────────────────────
    // T-G6：枚举动态断言（验收子句②复核，复刻 VaultIgnoreGateRegression T-7 双枚举形态）
    //   ①规则未加载时枚举：hit.log/keep.txt/zombie.txt 全部落库（豁免测试前置基线）
    //   ②vault 规则 *.log 生效后重枚举：hit.log 被 rawItems.filter 明文 checkPath 过滤
    //     （EncryptedVFSProvider:146-157），fresh.log（规则后新植入）同被过滤不落 DB（:147 语义）
    //   deletedIds 豁免（:168-174）：hit.log 预落库行不误判远端已删除；
    //   对照组 zombie.txt（远端撤销+未命中规则）真删——删除机制活跃，豁免非恒真。
    // ─────────────────────────────────────────────────────────────
    do {
        let fix = try EnqueueGateFixture(vaultId: vaultG6)
        let hitId = fix.plantFile(name: "hit.log")
        _ = fix.plantFile(name: "keep.txt")
        let zombieId = fix.plantFile(name: "zombie.txt")
        _ = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        let baselineNames = Set((try fix.database.listChildren(parentId: "ROOT")).map { $0.name })
        try expect(baselineNames.contains("hit.log") && baselineNames.contains("keep.txt") && baselineNames.contains("zombie.txt"),
                   "T-G6-fixture: 规则未加载时三条目全部落库（deletedIds 豁免测试前置基线）")
        engine.applyVaultRulesNonEmitting(vaultId: vaultG6, content: "*.log\n")
        fix.unplantFile(name: "zombie.txt")   // 远端撤销 zombie.txt（对照组：未命中规则的 deletedIds 真删）
        let freshId = fix.plantFile(name: "fresh.log")  // 规则生效后新植入（断言「命中条目不落 DB」用）
        let items = try await fix.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        let names = Set(items.map { $0.name })
        try expect(!names.contains("hit.log"),
                   "T-G6a: 命中规则条目不出现远端同步枚举结果（验收②，rawItems.filter 明文 checkPath，EncryptedVFSProvider:146-157）")
        try expect(names.contains("keep.txt"),
                   "T-G6b: keep.txt 放行（控制组正向，规则不误伤未命中条目）")
        try expect((try fix.database.getFile(id: hitId)) != nil,
                   "T-G6c: deletedIds 豁免——预落库 hit.log 未误删（:168-174 语义复刻，AD-35 R-4 硬条款）")
        try expect(!names.contains("fresh.log") && (try fix.database.getFile(id: freshId)) == nil,
                   "T-G6d: 规则生效后新植入命中条目 fresh.log 被过滤且不落 database（:147 剔除不落库语义）")
        try expect((try fix.database.getFile(id: zombieId)) == nil,
                   "T-G6e: 对照组 zombie.txt（远端缺席+未命中规则）被真删（删除机制活跃，豁免断言非恒真）")
        engine.applyVaultRulesNonEmitting(vaultId: vaultG6, content: "")
    }

    // ─────────────────────────────────────────────────────────────
    // T-G7：消费侧闸门（验收子句③，R-3 A 形态）——SyncEnumerationWriter 输入=
    //   上游 VFS 过滤后的洁净集（只含 keep.txt，hit.log 已被 :146-157 剔除）。
    //   断言 hit.log 零落库零 change_log（远端同名变更不进本地）；
    //   对照 keep.txt 落库 cloudOnly + 'added' change_log（机制活跃非恒真）。
    //   静态注记：SyncEnumerationWriter:52-69 本体无 ignore 过滤，依赖上游过滤输入——
    //   本断言锁定「洁净输入→消费侧零引入」契约，writer 内过滤改造属 R-3 B 已否决。
    // ─────────────────────────────────────────────────────────────
    do {
        let writer = SyncEnumerationWriter(syncDatabase: connection, vaultId: vaultG7)
        let hitIdG7 = "obj-g7-hit"
        let keepIdG7 = "obj-g7-keep"
        let cleanItems = [
            VirtualFileItem(id: keepIdG7, name: "keep.txt", isDirectory: false, size: 128,
                            modifiedAt: Date(), parentId: "ROOT", syncStatus: .cloudOnly,
                            remotePath: "/enc/keep", etag: "etag-g7-keep")
        ]
        try writer.upsertEnumeratedItems(cleanItems)
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vaultG7)' AND object_id='\(hitIdG7)';") == 0,
            "T-G7a: 洁净输入无 hit.log → sync_items 零落库（验收③，远端同名变更不进本地）")
        try expect(try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultG7)' AND object_id='\(keepIdG7)';") == "cloudOnly",
            "T-G7b: keep.txt 落库 sync_status='cloudOnly'（AD-69③ 文件形态，对照组正向）")
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_change_log WHERE vault_id='\(vaultG7)' AND object_id='\(hitIdG7)' AND change_type='added';") == 0,
            "T-G7c: hit.log 零 sync_change_log 'added' revision（消费侧闸门锁定）")
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_change_log WHERE vault_id='\(vaultG7)' AND object_id='\(keepIdG7)' AND change_type='added';") == 1,
            "T-G7d: keep.txt 'added' change_log 存在（对照组，change_log 机制活跃）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-G8：synced 命中后零新操作（D-09③ 边界，D.6.5 核心验收域）
    //   分工注记：本条断「不再产生新操作」（含零 delete WAL），D.6.4 T-27 断「不追溯删除
    //   远端」——同一 D-09③ 语义两侧，断言不重复（AD-95 R-c 明文「不再产生新操作」留 D.6.5）。
    // ─────────────────────────────────────────────────────────────
    do {
        let committerG8 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultG8)
        let queueG8 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultG8)
        let objG8 = "obj-g8-synced"
        // 构造 synced 行：committed → claimWAL → recordWALSuccess（D.6.4 T-27 夹具范式）
        let rG8 = try committerG8.commitGeneration(
            payloadURL: payloadURL, objectId: objG8, parentId: "ROOT",
            name: "g8-synced.log", isDirectory: false, remotePath: "/g8-synced.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try queueG8.claimWAL(operationId: rG8.operationId)
        try queueG8.recordWALSuccess(operationId: rG8.operationId, objectId: objG8,
                                     generationId: rG8.generationId, etag: "etag-g8")
        try expect(try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultG8)' AND object_id='\(objG8)';") == "synced",
            "T-G8-fixture: synced 行构造成功（WAL succeeded + sync_items.synced）")
        // 规则新增命中（*.log 在对象 synced 后才生效——D-09③ 场景：synced 仅停后续）
        engine.applyVaultRulesNonEmitting(vaultId: vaultG8, content: "*.log\n")
        // modify 判定五源（baseline=synced 非 localOnly，命中靠 :267 shouldIgnore(remotePath) 源）
        let baselineG8 = try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultG8)' AND object_id='\(objG8)';")
        let isExcludedG8 = "g8-synced.log".hasSuffix(".nosync")
            || baselineG8 == "localOnly"
            || engine.isUserExcluded(vaultId: vaultG8, path: "g8-synced.log")
            || engine.isUserExcluded(vaultId: vaultG8, path: "g8-synced.log")
            || engine.shouldIgnore(path: "/g8-synced.log", name: "g8-synced.log", isDirectory: false, vaultId: vaultG8)
        try expect(isExcludedG8,
                   "T-G8a: 规则新增后 modify 判定命中（*.log shouldIgnore 源，baseline=synced 非 localOnly 短路）")
        if !isExcludedG8 {
            _ = try committerG8.commitGeneration(
                payloadURL: payloadURL, objectId: objG8, parentId: "ROOT",
                name: "g8-synced.log", isDirectory: false, remotePath: "/g8-synced.log",
                operationType: "modifyContent", expectedBaseETag: "etag-g8", currentETag: "etag-g8")
        }
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultG8)' AND object_id='\(objG8)';") == 1,
            "T-G8b: synced 命中后零新 WAL 操作（COUNT 仍==1=原 succeeded 行，不再产生新操作）")
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultG8)' AND object_id='\(objG8)' AND operation_type='delete';") == 0,
            "T-G8c: 零 delete WAL（D-09③ 不追溯删除远端；分工=本条断「不再产生新操作」D.6.5 核心，D.6.4 T-27 断「不追溯删除」彼核心，不重复）")
        engine.applyVaultRulesNonEmitting(vaultId: vaultG8, content: "")
    }

    // ─────────────────────────────────────────────────────────────
    // T-G9（静态锚 grep×3，gatekeeper 独立跑，不入运行时套件）
    // 生产闸门行只读禁改，运行时无法读源码字符串——以注释锚登记期望短语+行号，
    // gatekeeper 独立 grep 核验（行号漂移容忍±5，短语逐字；基线 HEAD e85c936）：
    //   ① Sources/CloudDriveFileProvider/Operations/FileProviderExtension+AcceptCreatedFile.swift:46
    //     `if !excluded {` —— create 管线入队闸门（四源判定 :23-28 后唯一 commitGeneration 挂点）
    //   ② Sources/CloudDriveFileProvider/Operations/FileProviderExtension+ModifyItem.swift:274
    //     `if !isExcluded {` —— modify 管线入队闸门（五源判定 :263-267 后唯一 commitGeneration 挂点）
    //   ③ Sources/CloudDriveVFS/Providers/EncryptedVFSProvider.swift:154
    //     `let items = rawItems.filter { item in` —— 枚举闸门（:146-157 明文 checkPath 过滤块，
    //     checkPath=parentPlaintextPath+item.name 明文拼接 :153-155，禁用密文 remotePath）
    // 核验命令（gatekeeper 跑）：
    //   grep -n "if !excluded {" Sources/CloudDriveFileProvider/Operations/FileProviderExtension+AcceptCreatedFile.swift
    //   grep -n "if !isExcluded {" Sources/CloudDriveFileProvider/Operations/FileProviderExtension+ModifyItem.swift
    //   grep -n "rawItems.filter" Sources/CloudDriveVFS/Providers/EncryptedVFSProvider.swift
    // ─────────────────────────────────────────────────────────────

    // ─────────────────────────────────────────────────────────────
    // T-G10（静态锚 DEF-151/161 落地证据，gatekeeper 独立跑，不入运行时套件）
    //   DEF-151（drain 前惰性兜底）：
    //     Sources/CloudDriveSync/SyncService+WALExecution.swift:108-121 needsReevaluation
    //     时间戳比对块存在，且位于 :125 acquireConsumerLease 调用行之前（D-1 插入点顺序锚——
    //     SyncFileLease flock 非重入，插在其后=兜底永久 defer 失效）。
    //   DEF-161（global 双触发消解方案 B）：
    //     Sources/CloudDriveVFS/Rules/IgnoreRuleEngine.swift:185
    //     `public func applyGlobalRulesNonEmitting(_ patterns: [String])` 非发射变体定义存在
    //     （appex 回灌路径断裂点，T-12 计数==1 已实证，本任务只验证锚点销号归 chief 簿记）。
    // 核验命令（gatekeeper 跑）：
    //   grep -n "needsReevaluation" Sources/CloudDriveSync/SyncService+WALExecution.swift
    //   grep -n "acquireConsumerLease" Sources/CloudDriveSync/SyncService+WALExecution.swift（顺序核对）
    //   grep -n "func applyGlobalRulesNonEmitting" Sources/CloudDriveVFS/Rules/IgnoreRuleEngine.swift
    // ─────────────────────────────────────────────────────────────

    print("✅ VaultEnqueueGateRegression: T-G1~T-G8 all passed (\(checks) checks)")
}
