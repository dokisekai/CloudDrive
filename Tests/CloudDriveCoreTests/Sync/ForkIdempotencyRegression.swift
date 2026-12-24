//
//  ForkIdempotencyRegression.swift
//  CloudDriveCoreTests
//
//  DEF-116 — Fork Idempotency Regression
//
//  验证 autoForkOnPreconditionFailure 在中途崩溃重试场景下的幂等性：
//  DEF-116 在 performForkBoth 中引入 conflictForkPrefix 稳定前缀去重——
//  二次调用 autoFork 时 syncManager.getAllMetadata() 扫描同 parentId +
//  .pendingUpload + 前缀命中 → forkAlreadyExists=true → 跳过 fork 创建直接
//  persistRestored，消除 DEF-032 残余的双分叉副本窗口。
//
//  关键前提（前棒已实证）：processSyncQueue() 在 automaticallyProcessesQueue=false
//  时空操作（SyncService+Scheduling.swift:19 guard），fork 副本保持 .pendingUpload，
//  dedup 检查正确命中。
//
//  T1+T2 加密路径二次 autoFork → fork 副本计数==1
//  T3+T4 非加密路径同型
//  T5 静态锚（DEF-116 注释+conflictForkPrefix 在位+dedup 谓词逐字锁定）
//
//  断言强形态：禁 if-let-try? 软失败；幂等前缀 [ForkIdempotency]；禁 emoji。
//  不注册 main.swift（编排者统一接线）。
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
@testable import CloudDriveSync

// MARK: - Failure

private struct ForkIdempotencyFailure: Error, CustomStringConvertible {
    let description: String
}

// MARK: - 夹具

/// ConflictContentAccess 隔离夹具（复制自 BaiduPanConflictSafetyRegression.swift T-4 夹具模式，
/// 避免污染 CacheManager.shared）
private final class MockConflictCache: ConflictContentAccess {
    let basePath: URL
    init(basePath: URL) { self.basePath = basePath }
    func localPath(for fileId: String) -> URL { basePath.appendingPathComponent(fileId) }
}

/// ForkIdempotencyStorageStub：downloadFile 写远端版本到 destination（非加密路径用）。
/// 加密路径走 downloadConflict 闭包不经 storageClient；processSyncQueue no-op 不触网。
/// 方法集镜像 BaiduConflictStorage（BaiduPanConflictSafetyRegression.swift:46-62），
/// 其余 StorageClient 协议方法走 StorageClient+Defaults.swift 默认实现。
private final class ForkIdempotencyStorageStub: StorageClient {
    func listDirectory(path: String) async throws -> [StorageResource] { [] }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("remote version — DEF-116 idempotency".utf8).write(to: destinationURL)
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {}
    @discardableResult
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? { nil }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func exists(path: String) async throws -> Bool { false }
}

/// 计算同 parentId + .pendingUpload + 稳定前缀命中的 fork 副本数（镜像 DEF-116 dedup 谓词，
/// SyncConflictResolver.swift:346-352）。用于断言二次调用后 fork 副本不增殖。
private func forkCopyCount(syncManager: SyncManager, originalFileId: String, parentId: String, forkPrefix: String) -> Int {
    syncManager.getAllMetadata().filter { existing in
        existing.fileId != originalFileId
            && existing.parentId == parentId
            && existing.syncStatus == .pendingUpload
            && existing.name.hasPrefix(forkPrefix)
    }.count
}

// MARK: - T1+T2 加密路径二次 autoFork 幂等（DEF-116 conflictForkPrefix 去重）
//
// 场景：首次 autoFork 创建 fork 副本（.pendingUpload）+ 原 object 转 .synced。
//       二次 autoFork（模拟崩溃重试）→ getAllMetadata dedup 命中 → 跳过 fork 创建。
// 关键前提：automaticallyProcessesQueue=false → processSyncQueue() no-op
//           （Scheduling:19 guard）→ fork 副本保持 .pendingUpload → dedup 正确命中。
// 生产参数对称（learnings #62）：fileId=file_<encName> 生产拼法、parentId="ROOT" 哨兵、
//   remotePath=/vault/d/AA/*.c9r 密文形态，禁 nil/空串绕约束。
// 夹具三铁律：def116_enc_ 键空间 / 独立 tmp root def116-enc-<UUID> / defer 清理 root+vault 目录。

private func forkIdempotency_TestGroup1_EncryptedPath() async throws {
    print("[ForkIdempotency] T-1+T-2 加密路径二次 autoFork 幂等（DEF-116 conflictForkPrefix 去重）")

    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw ForkIdempotencyFailure(description: description) }
        checks += 1
    }

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("def116-enc-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let vaultId = "def116_enc_\(UUID().uuidString.prefix(8))"
    let vaultDir = CloudDrivePaths.vaultDirectory(for: vaultId)
    defer { try? FileManager.default.removeItem(at: vaultDir) }
    let service = SyncService(vaultId: vaultId,
                              automaticallyProcessesQueue: false,
                              notifiesFileProvider: false)
    let syncManager = SyncManager(service: service)

    let cacheBase = root.appendingPathComponent("enc-cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBase, withIntermediateDirectories: true)
    let mockCache = MockConflictCache(basePath: cacheBase)
    let stub = ForkIdempotencyStorageStub()

    // 生产参数对称：fileId=file_<encName>、parentId="ROOT"、remotePath 密文形态
    let originalName = "加密文档.txt"
    let baseName = (originalName as NSString).deletingPathExtension
    let forkPrefix = "\(baseName) (与远端冲突的副本 "

    let encName = "def116cipher\(UUID().uuidString.prefix(8))"
    let originalFileId = "file_\(encName)"
    let originalLocalPath = cacheBase.appendingPathComponent("enc-original.txt").path
    let localBytes = "本地修改内容 — DEF-116 加密幂等"
    try Data(localBytes.utf8).write(to: URL(fileURLWithPath: originalLocalPath))
    try syncManager.updateMetadataPersistent(FileMetadata(
        fileId: originalFileId, name: originalName, parentId: "ROOT",
        isDirectory: false, syncStatus: .conflict, localPath: originalLocalPath,
        remotePath: "/vault/d/AA/\(encName).c9r", size: Int64(localBytes.utf8.count),
        localModifiedAt: Date()))

    // downloadConflict 闭包（加密分支）：模拟下载+解密远端新版本，写入 dest 并返回新 ETag
    let downloadConflict: (String, String, URL) async throws -> String? = { _, _, dest in
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("远端新版本 — DEF-116 加密".utf8).write(to: dest)
        return "\"def116-enc-etag-1700000001\""
    }
    let resolver = SyncConflictResolver()

    // ── T-1：首次 autoFork → fork 副本计数==1 ──
    let etag1 = try await resolver.autoForkOnPreconditionFailure(
        fileId: originalFileId, storageClient: stub, isEncrypted: true,
        vaultId: vaultId, downloadConflict: downloadConflict,
        syncManager: syncManager, cacheManager: mockCache)
    try expect(etag1 == "\"def116-enc-etag-1700000001\"",
               "T-1a 首次 autoFork 应返回远端 ETag（download-first 透传，Resolver:259-264）")

    let count1 = forkCopyCount(syncManager: syncManager, originalFileId: originalFileId,
                               parentId: "ROOT", forkPrefix: forkPrefix)
    try expect(count1 == 1,
               "T-1b 首次 autoFork 后 fork 副本计数==1（DEF-116 conflictForkPrefix 命名前缀+parentId+.pendingUpload 谓词，Resolver:346-352）")

    // 原 object 接受远端版本转 .synced（spec §4.2 步骤 3 后半，Resolver:407-413）
    let originalAfter1 = syncManager.getMetadata(fileId: originalFileId)
    try expect(originalAfter1?.syncStatus == .synced,
               "T-1c 首次 autoFork 后原 object syncStatus==.synced（接受远端版本，spec §4.2 步骤 3 后半）")

    // ── T-2：二次 autoFork（模拟崩溃重试）→ dedup 命中跳过 fork 创建，计数仍==1 ──
    // 关键前提：automaticallyProcessesQueue=false → processSyncQueue() no-op（Scheduling:19）
    //   → 首次 fork 副本保持 .pendingUpload → getAllMetadata dedup 谓词正确命中 forkAlreadyExists=true
    let etag2 = try await resolver.autoForkOnPreconditionFailure(
        fileId: originalFileId, storageClient: stub, isEncrypted: true,
        vaultId: vaultId, downloadConflict: downloadConflict,
        syncManager: syncManager, cacheManager: mockCache)
    try expect(etag2 == "\"def116-enc-etag-1700000001\"",
               "T-2a 二次 autoFork 仍返回远端 ETag（download-first 不受 dedup 影响，persistRestored 幂等）")

    let count2 = forkCopyCount(syncManager: syncManager, originalFileId: originalFileId,
                               parentId: "ROOT", forkPrefix: forkPrefix)
    try expect(count2 == 1,
               "T-2b 二次 autoFork 后 fork 副本计数仍==1（DEF-116 dedup 命中 forkAlreadyExists=true → 跳过 fork 创建直接 persistRestored，消除双分叉副本窗口）")

    let originalAfter2 = syncManager.getMetadata(fileId: originalFileId)
    try expect(originalAfter2?.syncStatus == .synced,
               "T-2c 二次 autoFork 后原 object 仍 .synced（persistRestored 幂等覆写，未被回退）")

    print("[ForkIdempotency] T-1+T-2 passed (\(checks) checks)")
}

// MARK: - T3+T4 非加密路径同型（DEF-116 else 分支验证）
//
// 非加密路径 fork 走 performForkBoth else 分支（Resolver:383-404）：
//   conflictFileId=conflictRemotePath（路径形态，非 pending_<UUID>）、
//   conflictMeta.remotePath=conflictRemotePath（非 nil）。
// dedup 谓词同构（parentId==+ .pendingUpload + hasPrefix(forkPrefix)），二次调用同型命中。
// 生产参数对称：fileId=remotePath 路径形态（learnings #62，Group⑥ T-1 先例 fileId="/d313/..."）。

private func forkIdempotency_TestGroup2_PlainPath() async throws {
    print("[ForkIdempotency] T-3+T-4 非加密路径二次 autoFork 幂等（DEF-116 else 分支同型验证）")

    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw ForkIdempotencyFailure(description: description) }
        checks += 1
    }

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("def116-plain-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let vaultId = "def116_plain_\(UUID().uuidString.prefix(8))"
    let vaultDir = CloudDrivePaths.vaultDirectory(for: vaultId)
    defer { try? FileManager.default.removeItem(at: vaultDir) }
    let service = SyncService(vaultId: vaultId,
                              automaticallyProcessesQueue: false,
                              notifiesFileProvider: false)
    let syncManager = SyncManager(service: service)

    let cacheBase = root.appendingPathComponent("plain-cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBase, withIntermediateDirectories: true)
    let mockCache = MockConflictCache(basePath: cacheBase)
    let stub = ForkIdempotencyStorageStub()

    let originalName = "明文文档.txt"
    let baseName = (originalName as NSString).deletingPathExtension
    let forkPrefix = "\(baseName) (与远端冲突的副本 "

    // 生产参数对称：fileId=remotePath 路径形态（Group⑥ T-1 先例）
    let originalFileId = "/docs/def116-plain-\(UUID().uuidString.prefix(8)).txt"
    let originalLocalPath = cacheBase.appendingPathComponent("plain-original.txt").path
    let localBytes = "本地修改内容 — DEF-116 明文幂等"
    try Data(localBytes.utf8).write(to: URL(fileURLWithPath: originalLocalPath))
    try syncManager.updateMetadataPersistent(FileMetadata(
        fileId: originalFileId, name: originalName, parentId: "ROOT",
        isDirectory: false, syncStatus: .conflict, localPath: originalLocalPath,
        remotePath: originalFileId, size: Int64(localBytes.utf8.count),
        localModifiedAt: Date()))

    // 非加密路径：downloadConflict 闭包不被调用（走 storageClient.downloadFile，Resolver:335-336）
    let unusedDownload: (String, String, URL) async throws -> String? = { _, _, _ in
        throw SyncError.operationFailed("非加密路径不应调用 downloadConflict 闭包")
    }
    let resolver = SyncConflictResolver()

    // ── T-3：首次 autoFork → fork 副本计数==1 ──
    _ = try await resolver.autoForkOnPreconditionFailure(
        fileId: originalFileId, storageClient: stub, isEncrypted: false,
        vaultId: nil, downloadConflict: unusedDownload,
        syncManager: syncManager, cacheManager: mockCache)

    let count3 = forkCopyCount(syncManager: syncManager, originalFileId: originalFileId,
                               parentId: "ROOT", forkPrefix: forkPrefix)
    try expect(count3 == 1,
               "T-3a 首次 autoFork 后 fork 副本计数==1（非加密路径 else 分支，conflictFileId=conflictRemotePath 路径形态，Resolver:383-404）")

    let originalAfter3 = syncManager.getMetadata(fileId: originalFileId)
    try expect(originalAfter3?.syncStatus == .synced,
               "T-3b 首次 autoFork 后原 object syncStatus==.synced（接受远端版本，spec §4.2 步骤 3 后半）")

    // ── T-4：二次 autoFork → dedup 命中跳过 fork 创建，计数仍==1 ──
    _ = try await resolver.autoForkOnPreconditionFailure(
        fileId: originalFileId, storageClient: stub, isEncrypted: false,
        vaultId: nil, downloadConflict: unusedDownload,
        syncManager: syncManager, cacheManager: mockCache)

    let count4 = forkCopyCount(syncManager: syncManager, originalFileId: originalFileId,
                               parentId: "ROOT", forkPrefix: forkPrefix)
    try expect(count4 == 1,
               "T-4a 二次 autoFork 后 fork 副本计数仍==1（非加密路径 DEF-116 dedup 同型命中，forkAlreadyExists=true → 跳过 fork 创建）")

    let originalAfter4 = syncManager.getMetadata(fileId: originalFileId)
    try expect(originalAfter4?.syncStatus == .synced,
               "T-4b 二次 autoFork 后原 object 仍 .synced（persistRestored 幂等覆写）")

    print("[ForkIdempotency] T-3+T-4 passed (\(checks) checks)")
}

// MARK: - T5 静态锚（DEF-116 注释+conflictForkPrefix 方法+dedup 谓词逐字锁定）
//
// 防恒真 tamper 演练首选点：若 conflictForkPrefix 方法被整体删除/改名、或 dedup 谓词条件
// 被移除/弱化（如去掉 .pendingUpload 条件），T1/T2 的 count==1 断言将 FAIL（fork 副本增殖到 2）。
// 本组静态锚证明 DEF-116 生产改动逐字在位（T-1~T-2 断言命中的必要条件）。

private func forkIdempotency_TestGroup3_StaticAnchor() async throws {
    print("[ForkIdempotency] T-5 静态锚（DEF-116 注释+conflictForkPrefix 方法+dedup 谓词逐字锁定）")

    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw ForkIdempotencyFailure(description: description) }
        checks += 1
    }

    let repoRoot = URL(fileURLWithPath: #file).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let resolverSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveSync/Conflict/SyncConflictResolver.swift"), encoding: .utf8)

    // T-5a：DEF-116 注释标记在位（幂等去重设计锚点）
    try expect(resolverSrc.contains("DEF-116"),
               "T-5a SyncConflictResolver.swift 含 DEF-116 注释标记（幂等去重设计锚点，防整体删除失守）")

    // T-5b：conflictForkPrefix 静态方法声明在位（DEF-116 稳定前缀提取源）
    try expect(resolverSrc.contains("static func conflictForkPrefix(forOriginalName"),
               "T-5b conflictForkPrefix(forOriginalName:) 静态方法声明在位（DEF-116 稳定前缀提取源，Resolver:66）")

    // T-5c：稳定前缀字面量在位（去重谓词 hasPrefix 匹配源）
    // 假阳性修正（编排者 2026-12-10）：原断言带引号「" (与远端冲突的副本 "」——:62 字面量尾部
    // 是 \(dateStr) 插值（非引号），:72 前缀字面量头部是 \(baseName) 插值（非引号），精确串不存在。
    // 放宽为不带引号的核心稳定前缀（两处实现行均命中）。
    try expect(resolverSrc.contains(" (与远端冲突的副本 "),
               "T-5c conflictForkPrefix 返回值含稳定前缀字面量「 (与远端冲突的副本 」（去重谓词 hasPrefix 匹配源，Resolver:68）")

    // T-5d：forkAlreadyExists 变量在位（DEF-116 dedup 查询结果）
    try expect(resolverSrc.contains("forkAlreadyExists"),
               "T-5d forkAlreadyExists 变量在位（DEF-116 dedup 查询结果，Resolver:347）")

    // T-5e：if !forkAlreadyExists 守卫在位（fork 创建块被幂等去重包裹）
    try expect(resolverSrc.contains("if !forkAlreadyExists"),
               "T-5e `if !forkAlreadyExists` 守卫在位（fork 创建块被幂等去重包裹，命中时跳过 fork 创建直接 persistRestored，Resolver:356）")

    // T-5f：getAllMetadata() dedup 查询源在位（扫描全表 .pendingUpload 元数据）
    try expect(resolverSrc.contains("syncManager.getAllMetadata()"),
               "T-5f syncManager.getAllMetadata() 调用在位（DEF-116 dedup 查询数据源，扫描全表 .pendingUpload 元数据，Resolver:347）")

    // T-5g：dedup 谓词四条件全在位（fileId!=原 / parentId== / .pendingUpload / hasPrefix(forkPrefix)）
    try expect(resolverSrc.contains("existing.fileId != fileId")
               && resolverSrc.contains("existing.parentId == metadata.parentId")
               && resolverSrc.contains("existing.syncStatus == .pendingUpload")
               && resolverSrc.contains("existing.name.hasPrefix(forkPrefix)"),
               "T-5g dedup 谓词四条件全在位（fileId!=原 / parentId== / .pendingUpload / hasPrefix(forkPrefix)，DEF-116 幂等去重核心谓词逐字锁定，Resolver:348-351）")

    print("[ForkIdempotency] T-5 passed (\(checks) checks)")
}

// MARK: - Entry point

func runForkIdempotencyRegressionTests() async throws {
    try await forkIdempotency_TestGroup1_EncryptedPath()
    try await forkIdempotency_TestGroup2_PlainPath()
    try await forkIdempotency_TestGroup3_StaticAnchor()
    print("[ForkIdempotency] All fork idempotency regression groups passed")
}
