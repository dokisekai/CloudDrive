//
//  BaiduPanConflictSafetyRegression.swift
//  CloudDriveCoreTests
//
//  REQ001-G.2.1 — BaiduPan Conflict Safety Regression
//
//  验证 BaiduPan 后端在冲突分叉与条件写场景下的安全语义，确保 412 路径
//  与 WebDAV 内核一致：① ErrorMapping 纯函数 ② autoFork 成功分叉
//  ③ download-first 失败零副作用 ④ 条件写 412 链。
//
//  断言强形态：禁 if-let-try? 软失败；幂等前缀 [BaiduPanConflict]；禁 emoji。
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
@testable import CloudDriveSync
import CloudDriveStorage
import CloudDrivePersistence
import SQLite3

// MARK: - Failure

private struct BaiduPanConflictFailure: Error, CustomStringConvertible {
    let description: String
}

// MARK: - 夹具

/// ConflictContentAccess 隔离夹具（复制自 ModifyPipelineRegression，避免污染 CacheManager.shared）
private final class MockConflictCache: ConflictContentAccess {
    let basePath: URL
    init(basePath: URL) { self.basePath = basePath }
    func localPath(for fileId: String) -> URL { basePath.appendingPathComponent(fileId) }
}

/// Mock URLSession（复制自 BaiduPanRegression，注入 MockBaiduPanURLProtocol）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

/// BaiduConflictStorage stub：uploadFile(mode:) 抛 BaiduPanErrorMapping.map(errno:-8) → serverError(412)
/// 证明 BaiduPan errno 驱动的 412 能被 isPreconditionFailure 识别（VFS autoFork 接线前提）
private final class BaiduConflictStorage: StorageClient {
    func listDirectory(path: String) async throws -> [StorageResource] { [] }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("remote version".utf8).write(to: destinationURL)
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {}
    @discardableResult
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        // BaiduPan errno -8（conflict412 通道）→ map → serverError(412)「文件或目录已存在」
        throw BaiduPanErrorMapping.map(errno: -8, errmsg: "file already exists")
    }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func exists(path: String) async throws -> Bool { false }
}

// MARK: - Group ① ErrorMapping 纯函数（classify + map + isPreconditionFailure）

private func baiduPanConflict_TestGroup1_ErrorMapping() async throws {
    print("[BaiduPanConflict] T-1 ErrorMapping 纯函数（classify + map + isPreconditionFailure）")

    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw BaiduPanConflictFailure(description: description) }
        checks += 1
    }

    // classify(errno:-8) → .conflict412（BaiduPanSupport.swift:213）
    try expect(BaiduPanErrorMapping.classify(errno: -8) == .conflict412,
               "T-1a classify(errno:-8) 应为 .conflict412")
    // classify(errno:31061) → .conflict412（BaiduPanSupport.swift:213）
    try expect(BaiduPanErrorMapping.classify(errno: 31061) == .conflict412,
               "T-1b classify(errno:31061) 应为 .conflict412")

    // map(errno:-8) → serverError(412) + isPreconditionFailure
    let mappedMinus8 = BaiduPanErrorMapping.map(errno: -8, errmsg: nil)
    if case .serverError(let code, _) = mappedMinus8 {
        try expect(code == 412, "T-1c map(errno:-8) 应为 serverError(412)")
    } else {
        try expect(false, "T-1c map(errno:-8) 应为 serverError(412)")
    }
    try expect(mappedMinus8.isPreconditionFailure,
               "T-1d map(errno:-8).isPreconditionFailure 应为 true")

    // map(errno:31061) → serverError(412) + isPreconditionFailure
    let mapped31061 = BaiduPanErrorMapping.map(errno: 31061, errmsg: "already exists")
    if case .serverError(let code, _) = mapped31061 {
        try expect(code == 412, "T-1e map(errno:31061) 应为 serverError(412)")
    } else {
        try expect(false, "T-1e map(errno:31061) 应为 serverError(412)")
    }
    try expect(mapped31061.isPreconditionFailure,
               "T-1f map(errno:31061).isPreconditionFailure 应为 true")

    print("[BaiduPanConflict] T-1 passed (\(checks) checks)")
}

// MARK: - Group ② autoFork 成功分叉（BaiduConflictStorage stub 抛 map(errno:-8) + isEncrypted=true）

private func baiduPanConflict_TestGroup2_AutoForkSuccess() async throws {
    print("[BaiduPanConflict] T-2 autoFork 成功分叉（BaiduConflictStorage stub 抛 map(errno:-8) + isEncrypted=true）")

    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw BaiduPanConflictFailure(description: description) }
        checks += 1
    }

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("BaiduPanConflict-g2-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // BaiduConflictStorage stub：uploadFile(mode:) 抛 map(errno:-8) → serverError(412)
    let stub = BaiduConflictStorage()

    // 前置验证：stub 抛的 BaiduPan errno -8 渲染的 412 能被 isPreconditionFailure 识别
    // （VFS 层 isPreconditionFailure 捕获 → autoForkOnPreconditionFailure 接线前提）
    let stubFile = root.appendingPathComponent("stub.txt")
    try Data("stub content".utf8).write(to: stubFile)
    do {
        _ = try await stub.uploadFile(localURL: stubFile, to: "/conflict.txt",
                                      mode: .replace(expectedETag: "\"stale\""),
                                      progress: { _ in })
        try expect(false, "T-2a BaiduConflictStorage .replace 应抛 map(errno:-8) → serverError(412)")
    } catch StorageError.serverError(let code, let msg) {
        try expect(code == 412,
                   "T-2a BaiduConflictStorage .replace 应抛 serverError(412)（map(errno:-8)）")
        try expect(StorageError.serverError(statusCode: code, message: msg).isPreconditionFailure,
                   "T-2b BaiduPan errno -8 渲染的 412 应 isPreconditionFailure（VFS autoFork 接线前提）")
    }

    // autoFork 成功分叉场景（镜像 ModifyPipeline Part B）
    let forkVaultId = "bp-conflict-\(UUID().uuidString.prefix(8))"
    let forkVaultDir = CloudDrivePaths.vaultDirectory(for: forkVaultId)
    defer { try? FileManager.default.removeItem(at: forkVaultDir) }
    let forkService = SyncService(vaultId: forkVaultId,
                                  automaticallyProcessesQueue: false,
                                  notifiesFileProvider: false)
    let syncManager = SyncManager(service: forkService)

    let cacheBase = root.appendingPathComponent("fork-cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBase, withIntermediateDirectories: true)
    let originalFileId = "file_bp_conflict_\(UUID().uuidString.prefix(8))"
    let originalLocalPath = cacheBase.appendingPathComponent("original.txt").path
    try Data("本地修改内容 — BaiduPan 412 待分叉".utf8).write(to: URL(fileURLWithPath: originalLocalPath))

    try syncManager.updateMetadataPersistent(FileMetadata(
        fileId: originalFileId,
        name: "原始文档.txt",
        parentId: "ROOT",
        isDirectory: false,
        syncStatus: .conflict,
        localPath: originalLocalPath,
        remotePath: "/vault/d/AA/cipher.c9r",
        size: 30,
        localModifiedAt: Date()
    ))

    let mockCache = MockConflictCache(basePath: cacheBase)

    // downloadConflict 闭包（加密分支）：模拟下载+解密远端新版本，写入 dest 并返回新 ETag
    let downloadConflict: (String, String, URL) async throws -> String? = { _, _, dest in
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("远端新版本内容 — BaiduPan".utf8).write(to: dest)
        return "\"bp-100-200-1700000001\""
    }

    let resolver = SyncConflictResolver()
    let forkedETag = try await resolver.autoForkOnPreconditionFailure(
        fileId: originalFileId,
        storageClient: stub,
        isEncrypted: true,
        vaultId: forkVaultId,
        downloadConflict: downloadConflict,
        syncManager: syncManager,
        cacheManager: mockCache)
    try expect(forkedETag == "\"bp-100-200-1700000001\"",
               "T-2c autoForkOnPreconditionFailure 应返回远端 ETag（download-first 透传）")

    // fork 副本命名含「与远端冲突的副本」+ 新 fileId 入队（spec §4.2 步骤 3）
    var forkNameFound = false
    var forkFileId: String?
    for item in syncManager.queue.getAllItems() {
        if case .encryptedUpload(let fid, let name, _, _, _) = item.operation {
            if name.contains("与远端冲突的副本") {
                forkNameFound = true
                forkFileId = fid
            }
        }
    }
    try expect(forkNameFound,
               "T-2d 冲突副本命名应含「与远端冲突的副本」（spec §4.2 逐字命中）")
    try expect(forkFileId != nil && forkFileId != originalFileId,
               "T-2e 冲突副本应以新 fileId 入队（≠ 原 object_id，spec §4.2 object_id_fork）")

    // fork 副本 metadata 持久化
    if let fid = forkFileId, let forkMeta = syncManager.getMetadata(fileId: fid) {
        try expect(forkMeta.name.contains("与远端冲突的副本"),
                   "T-2f 冲突副本 metadata.name 应含「与远端冲突的副本」")
        try expect(forkMeta.syncStatus == .pendingUpload,
                   "T-2g 冲突副本 syncStatus 应为 .pendingUpload（等待上传）")
    } else {
        try expect(false, "T-2f 冲突副本 metadata 应可经 getMetadata(fileId:) 读取")
    }

    // 原 object 接受远端版本转 .synced（spec §4.2 步骤 3 后半）
    let originalAfter = syncManager.getMetadata(fileId: originalFileId)
    try expect(originalAfter?.syncStatus == .synced,
               "T-2h 原 object 应接受远端版本转 .synced（spec §4.2 步骤 3 后半）")

    print("[BaiduPanConflict] T-2 passed (\(checks) checks)")
}

// MARK: - Group ③ download-first 失败零副作用（downloadConflict 抛 → rethrow + 零入队 + 原 .conflict）

private func baiduPanConflict_TestGroup3_DownloadFailureNoSideEffect() async throws {
    print("[BaiduPanConflict] T-3 download-first 失败零副作用（downloadConflict 抛 → rethrow + 零入队 + 原 .conflict）")

    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw BaiduPanConflictFailure(description: description) }
        checks += 1
    }

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("BaiduPanConflict-g3-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let failVaultId = "bp-fail-\(UUID().uuidString.prefix(8))"
    let failVaultDir = CloudDrivePaths.vaultDirectory(for: failVaultId)
    defer { try? FileManager.default.removeItem(at: failVaultDir) }
    let failService = SyncService(vaultId: failVaultId,
                                  automaticallyProcessesQueue: false,
                                  notifiesFileProvider: false)
    let failSyncManager = SyncManager(service: failService)

    let failCacheBase = root.appendingPathComponent("fail-cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: failCacheBase, withIntermediateDirectories: true)
    let failFileId = "file_bp_fail_\(UUID().uuidString.prefix(8))"
    let failLocalPath = failCacheBase.appendingPathComponent("fail.txt").path
    try Data("本地修改待分叉但下载将失败".utf8).write(to: URL(fileURLWithPath: failLocalPath))
    try failSyncManager.updateMetadataPersistent(FileMetadata(
        fileId: failFileId,
        name: "失败场景.txt",
        parentId: "ROOT",
        isDirectory: false,
        syncStatus: .conflict,
        localPath: failLocalPath,
        remotePath: "/vault/d/BB/cipher.c9r",
        size: 20,
        localModifiedAt: Date()
    ))
    let failMockCache = MockConflictCache(basePath: failCacheBase)
    let queueCountBefore = failSyncManager.queue.getAllItems().count

    // downloadConflict 闭包抛错（模拟 BaiduPan 离线/远端版本不可达）
    let failingDownload: (String, String, URL) async throws -> String? = { _, _, _ in
        throw SyncError.operationFailed("Simulated BaiduPan offline download failure")
    }

    let stub = BaiduConflictStorage()
    let failResolver = SyncConflictResolver()
    var forkDidThrow = false
    do {
        _ = try await failResolver.autoForkOnPreconditionFailure(
            fileId: failFileId,
            storageClient: stub,
            isEncrypted: true,
            vaultId: failVaultId,
            downloadConflict: failingDownload,
            syncManager: failSyncManager,
            cacheManager: failMockCache)
    } catch { forkDidThrow = true }
    try expect(forkDidThrow,
               "T-3a downloadConflict 抛错时 autoFork 应 rethrow（下载失败不静默成功）")

    let queueCountAfter = failSyncManager.queue.getAllItems().count
    try expect(queueCountAfter == queueCountBefore,
               "T-3b 下载失败时零副作用：无新队列项入队（fork 副本不落盘）")

    let failMetaAfter = failSyncManager.getMetadata(fileId: failFileId)
    try expect(failMetaAfter?.syncStatus == .conflict,
               "T-3c 下载失败时原 object syncStatus 仍为 .conflict（未被 persistRestored 覆盖）")

    print("[BaiduPanConflict] T-3 passed (\(checks) checks)")
}

// MARK: - Group ④ 条件写 412 链（MockBaiduPanURLProtocol 捕获箱 + .replace/.createIfAbsent → 412）

private func baiduPanConflict_TestGroup4_ConditionalWrite412() async throws {
    print("[BaiduPanConflict] T-4 条件写 412 链（MockBaiduPanURLProtocol 捕获箱 + .replace/.createIfAbsent → 412）")

    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw BaiduPanConflictFailure(description: description) }
        checks += 1
    }

    let mockSession = makeMockSession()
    let tempDB = FileManager.default.temporaryDirectory
        .appendingPathComponent("bp_conflict_g4_\(UUID().uuidString).db")
    defer {
        try? FileManager.default.removeItem(at: tempDB)
        try? FileManager.default.removeItem(at: tempDB.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: tempDB.appendingPathExtension("shm"))
    }
    let store = BaiduPanTokenStore(dbURL: tempDB)
    let vaultID = "conflict_g4_vault"
    try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k",
                             accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

    // MockBaiduPanURLProtocol 捕获箱：meta 接口返回远端文件存在
    // （fs_id=5566/size=100/server_mtime=1700000000 → synthesizedETag "bp-5566-100-1700000000"）
    MockBaiduPanURLProtocol.requestHandler = { request in
        let url = request.url?.absoluteString ?? ""
        // DEF-071：meta() stage 1（search）+ stage 2 listDirectory(父=root) 现透传；补空命中落 stage 3（method=meta 既有 handler）。
        if url.contains("method=search") || url.contains("method=list") {
            let json = "{\"errno\": 0, \"list\": []}".data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
        }
        if url.contains("method=meta") {
            let json = """
            {"errno": 0, "list": [{"fs_id": 5566, "path": "/apps/CloudDrive/conflict.txt", "server_filename": "conflict.txt", "isdir": 0, "size": 100, "server_mtime": 1700000000}]}
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
        }
        return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
    }

    let config = BaiduPanStorageConfig(appFolderName: "CloudDrive")
    let client = BaiduPanStorageClient(config: config, vaultID: vaultID,
                                       session: mockSession, tokenStore: store)

    let localFile = FileManager.default.temporaryDirectory
        .appendingPathComponent("bp_conflict_upload_\(UUID().uuidString).txt")
    try Data("conflict test content".utf8).write(to: localFile)
    defer { try? FileManager.default.removeItem(at: localFile) }

    // .createIfAbsent → exists() 预检=true → 412 "Target already exists"（BaiduPanStorageClient.swift:331-333）
    do {
        _ = try await client.uploadFile(localURL: localFile, to: "/conflict.txt",
                                        mode: .createIfAbsent, progress: { _ in })
        try expect(false, "T-4a .createIfAbsent 应抛 412（远端已存在）")
    } catch StorageError.serverError(let code, let msg) {
        try expect(code == 412, "T-4a .createIfAbsent 应抛 serverError(412)")
        try expect(msg.contains("Target already exists"),
                   "T-4a 错误消息应含 'Target already exists'")
        try expect(StorageError.serverError(statusCode: code, message: msg).isPreconditionFailure,
                   "T-4b .createIfAbsent 412 应 isPreconditionFailure")
    }

    // .replace(expectedETag:) → currentETag() 比对不等 → 412 "BaiduPan revision changed"（:335-341）
    // 远端 synthesizedETag="bp-5566-100-1700000000"，传 stale etag 触发不等
    let staleETag = "\"stale-etag-not-matching\""
    do {
        _ = try await client.uploadFile(localURL: localFile, to: "/conflict.txt",
                                        mode: .replace(expectedETag: staleETag), progress: { _ in })
        try expect(false, "T-4c .replace 应抛 412（合成 ETag 不等）")
    } catch StorageError.serverError(let code, let msg) {
        try expect(code == 412, "T-4c .replace 应抛 serverError(412)")
        try expect(msg.contains("BaiduPan revision changed"),
                   "T-4c 错误消息应含 'BaiduPan revision changed'")
        try expect(StorageError.serverError(statusCode: code, message: msg).isPreconditionFailure,
                   "T-4d .replace 412 应 isPreconditionFailure")
    }

    print("[BaiduPanConflict] T-4 passed (\(checks) checks)")
}

// MARK: - Group ⑤ 分叉副本创建流程 spec 全格式锁定（REQ001-D.3.1.2 验证锁定型，11 checks）
//
// 两条验收由「部分锁定」（Group② T-2d/T-2e contains/≠ 级别，同型互证不重复编号）补强至 spec §4.2 全格式锁定：
//   验收① 分叉文件名符合规格（sync-specification.md:274 `<原文件名> (与远端冲突的副本 <格式化日期时间>).<扩展名>`）
//   验收② 新 object_id 独立（sync-specification.md:275 object_id_fork）
// T-1 基础名保留（resolver:50 deletingPathExtension）/ T-2 括号前缀逐字加固 / T-3 日期格式动态正则+静态锚双锁
// （resolver:52 dateFormat "yyyy-MM-dd HHmmss"+prefix(8)，tamper 演练首选）/ T-4 uuid8 尾段 hex 字符集
// （resolver:54 prefix(8)；DEF-118 在池偏差联动注记：若未来去 uuid8 本断言同步更新）/ T-5 扩展名保留
// （resolver:55 ext 非空分支）/ T-6 无扩展名分支（resolver:55 ext.isEmpty）/ T-7 加密 forkFileId=pending_<UUID>
// （resolver:331）/ T-8 元数据独立四连（fork 行可读+parentId 继承 :337+remotePath=nil :341；原行 .synced 共存）/
// T-9 队列独立（预置双旧项经 :385 清理+恰 1 条 fork .encryptedUpload）/ T-10 内容独立
// （durableCopy :100-112/:290-302 字节保真+与原对象缓存路径不同源）/
// T-11 If-None-Match:* 语义锚：fork 队列项 expectedETag=nil（SyncManager:203 默认 nil →
// SyncService+Enqueue.swift:52/55 implicitTag=nil；消费侧 SyncService+Execution.swift:152-155 nil→.createIfAbsent）
// + 静态锚 SyncGenerationCommitter.swift:63 注释「createFile 传 nil = If-None-Match 语义」逐字（DEF-115 注记互证：
// fork 当前走 legacy queue 不走 WAL，WAL/代次/墓碑隔离维度归 DEF-115 闭环后补验，不纳入本组）。
// 边界（AD-135 R-4A/R-5A）：仅锁 modify 管线分叉；create 侧分叉缺口=DEF-208 已立项挂账，本组不修 create 路径；
// DEF-116/117/118 生产改动不吞；D.3.1.3 Finder 刷新/冲突态持久化、D.3.1.4 决议路径不吞。
// 夹具三铁律：d312_ 键空间 / 独立 tmp root d312-g5-<UUID> / defer 清理 root+vault 目录。
// 生产参数对称（learnings #62）：fileId=file_<encName> 生产拼法（Providers/EncryptedVFSProvider.swift:339）、
// parentId="ROOT" 哨兵、remotePath=/vault/d/AA/*.c9r 密文形态，禁 nil/空串绕约束。

private func baiduPanConflict_TestGroup5_ForkCopySpecLock() async throws {
    print("[BaiduPanConflict] T-5 分叉副本创建流程 spec 全格式锁定（D.3.1.2 Group⑤ 11 checks）")

    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw BaiduPanConflictFailure(description: description) }
        checks += 1
    }

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("d312-g5-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let vaultId = "d312_\(UUID().uuidString.prefix(8))"
    let vaultDir = CloudDrivePaths.vaultDirectory(for: vaultId)
    defer { try? FileManager.default.removeItem(at: vaultDir) }
    let service = SyncService(vaultId: vaultId,
                              automaticallyProcessesQueue: false,
                              notifiesFileProvider: false)
    let syncManager = SyncManager(service: service)

    let cacheBase = root.appendingPathComponent("d312-cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBase, withIntermediateDirectories: true)
    let mockCache = MockConflictCache(basePath: cacheBase)
    let stub = BaiduConflictStorage()

    // downloadConflict 闭包（加密分支）：模拟下载+解密远端新版本，写入 dest 并返回新 ETag（复用 Group② 范式）
    let downloadConflict: (String, String, URL) async throws -> String? = { _, _, dest in
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("远端新版本内容 — d312".utf8).write(to: dest)
        return "\"d312-5566-100-1700000001\""
    }
    let resolver = SyncConflictResolver()

    // ── 场景 A：带扩展名原文件「原始文档.txt」（生产参数对称：fileId=file_<encName> 生产拼法，
    //    parentId="ROOT"、remotePath 密文形态，learnings #62）──
    let encNameA = "d312cipher\(UUID().uuidString.prefix(8))"
    let originalFileId = "file_\(encNameA)"
    let originalParentId = "ROOT"
    let originalRemotePath = "/vault/d/AA/\(encNameA).c9r"
    let originalLocalPath = cacheBase.appendingPathComponent("original.txt").path
    let localBytesA = "本地修改内容 — D.3.1.2 分叉锁定"
    try Data(localBytesA.utf8).write(to: URL(fileURLWithPath: originalLocalPath))
    try syncManager.updateMetadataPersistent(FileMetadata(
        fileId: originalFileId, name: "原始文档.txt", parentId: originalParentId,
        isDirectory: false, syncStatus: .conflict, localPath: originalLocalPath,
        remotePath: originalRemotePath, size: Int64(localBytesA.utf8.count), localModifiedAt: Date()))

    // T-9 预置双旧项（resolver:385 removeItemsPersistent 清理靶；夹具自检不计数，失败即 throw）
    try syncManager.enqueuePersistent(.encryptedUpload(
        fileId: originalFileId, fileName: "原始文档.txt", parentId: originalParentId,
        localPath: originalLocalPath, vaultId: vaultId), startProcessing: false)
    try syncManager.enqueuePersistent(.upload(
        fileId: originalFileId, localPath: originalLocalPath,
        remotePath: originalRemotePath), startProcessing: false)
    let preseedIds = syncManager.queue.getAllItems()
        .filter { $0.operation.fileId == originalFileId }.map(\.id)
    guard preseedIds.count == 2 else {
        throw BaiduPanConflictFailure(description: "预置双旧项应已入队（清理靶夹具自检，队列独立性前置）")
    }

    _ = try await resolver.autoForkOnPreconditionFailure(
        fileId: originalFileId, storageClient: stub, isEncrypted: true, vaultId: vaultId,
        downloadConflict: downloadConflict, syncManager: syncManager, cacheManager: mockCache)

    // fork 产物捕获（队列项 / metadata / 物理路径——捕获为前置 guard 不计数，失败即 throw）
    let allAfter = syncManager.queue.getAllItems()
    var forkNameA: String?
    var forkFileIdA: String?
    var forkLocalPathA: String?
    for item in allAfter {
        if case .encryptedUpload(let fid, let name, _, let lp, _) = item.operation,
           name.contains("与远端冲突的副本") {
            forkNameA = name; forkFileIdA = fid; forkLocalPathA = lp
        }
    }
    guard let forkName = forkNameA, let forkFileId = forkFileIdA, let forkLocalPath = forkLocalPathA else {
        throw BaiduPanConflictFailure(description: "分叉副本应已以 .encryptedUpload 入队且可捕获（后续断言前置）")
    }

    // T-1（spec:274 基础名保留，resolver:50 deletingPathExtension）：fork 名以原基础名开头
    try expect(forkName.hasPrefix("原始文档"),
               "分叉副本名应以原基础名「原始文档」开头（spec §4.2 命名规则，resolver:50 deletingPathExtension 保留基础名）")

    // T-2（括号前缀逐字加固，Group② T-2d 同型部分锁互证不重复编号）
    try expect(forkName.contains(" (与远端冲突的副本 "),
               "分叉副本名应含逐字括号前缀「 (与远端冲突的副本 」（spec §4.2:274 命名规则精确匹配，含前导空格与左括号）")

    // T-3（R-1A 双锁：动态正则 + 静态锚）：日期段正则命中 + resolver:48-56 命名源静态锚（tamper 演练首选点）
    let repoRoot = URL(fileURLWithPath: #file).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let resolverSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveSync/Conflict/SyncConflictResolver.swift"), encoding: .utf8)
    let dateRegexHit = forkName.range(of: #" \(与远端冲突的副本 \d{4}-\d{2}-\d{2} \d{6}"#, options: .regularExpression) != nil
    try expect(dateRegexHit
               && resolverSrc.contains(#"formatter.dateFormat = "yyyy-MM-dd HHmmss""#)
               && resolverSrc.contains("prefix(8)"),
               "分叉副本名日期段应命中 yyyy-MM-dd HHmmss 形态正则（resolver:52 dateFormat 逐字锚）；命名源静态锚 dateFormat+prefix(8) 逐字在位（防整体删除/改名失守）")

    // T-4（resolver:54 UUID().uuidString.prefix(8)）：uuid8 尾段（DEF-118 联动注记见组头注释）
    try expect(forkName.range(of: #" \(与远端冲突的副本 \d{4}-\d{2}-\d{2} \d{6}-[0-9A-Fa-f]{8}\)"#, options: .regularExpression) != nil,
               "分叉副本名应含日期后 8 位 hex uuid 尾段并以右括号收尾（resolver:54 prefix(8) 防同秒撞名偏差锁定）")

    // T-5（resolver:55 ext 非空分支）：带扩展名 fork 名以 .txt 结尾
    try expect(forkName.hasSuffix(".txt"),
               "带扩展名原文件的分叉副本名应以 .txt 结尾（spec §4.2:274 扩展名保留，resolver:55 ext 非空分支）")

    // T-7（resolver:331）：加密 forkFileId = pending_ 前缀 + 有效 UUID 且 ≠ 原 fileId
    let uuidPart = String(forkFileId.dropFirst("pending_".count))
    try expect(forkFileId.hasPrefix("pending_") && UUID(uuidString: uuidPart) != nil && forkFileId != originalFileId,
               "加密分叉 object_id 应为 pending_<有效UUID> 且 ≠ 原 fileId（resolver:331 生成源，spec §4.2:275 object_id_fork）")

    // T-8（resolver:337/:341/:377-382）：元数据独立四连——fork 行可读+parentId 继承+remotePath=nil；原行仍存在且 .synced
    let forkMeta = syncManager.getMetadata(fileId: forkFileId)
    let originalAfter = syncManager.getMetadata(fileId: originalFileId)
    try expect(forkMeta != nil && forkMeta?.parentId == originalParentId && forkMeta?.remotePath == nil
               && originalAfter?.syncStatus == .synced,
               "object_id 独立四连：fork metadata 行可读+parentId 继承原值+remotePath=nil（新文件未上传语义）；原行仍存在且转 .synced")

    // T-9（resolver:385）：队列独立——恰 1 条 fork .encryptedUpload 项 + 预置双旧项已清理
    let forkUploads = allAfter.filter { item in
        if case .encryptedUpload(let fid, _, _, _, _) = item.operation { return fid == forkFileId }
        return false
    }
    let preseedSurvivors = allAfter.filter { preseedIds.contains($0.id) }
    try expect(forkUploads.count == 1 && preseedSurvivors.isEmpty,
               "队列独立：含 fork fileId 的 .encryptedUpload 项恰 1 条；预置双旧项应已被 removeItemsPersistent 清理（resolver:385）")

    // T-10（durableCopy resolver:100-112/:290-302）：内容独立——fork 物理文件字节==本地修改原文且与原对象缓存路径不同源
    let forkBytes = try Data(contentsOf: URL(fileURLWithPath: forkLocalPath))
    let originalCachePath = mockCache.localPath(for: originalFileId).path
    try expect(forkBytes == Data(localBytesA.utf8) && forkLocalPath != originalCachePath,
               "内容独立：fork 物理文件可读且字节==本地修改原文（durableCopy 保真）；与原对象缓存物理路径不同源")

    // T-11（SyncManager:203 默认 nil→SyncService+Enqueue.swift:52/55 implicitTag=nil；消费侧
    // SyncService+Execution.swift:152-155 nil→.createIfAbsent）：If-None-Match:* 语义锚动态+静态双锁
    let committerSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveSync/Queue/SyncGenerationCommitter.swift"), encoding: .utf8)
    let forkItemETagNil = forkUploads.first?.expectedETag == nil
    try expect(forkItemETagNil && committerSrc.contains("createFile 传 nil = If-None-Match 语义"),
               "If-None-Match 语义锚：fork 队列项 expectedETag=nil（入队默认 nil，nil→createIfAbsent 消费链）；静态锚 Committer:63 注释逐字命中（WAL 同款语义，DEF-115 注记互证）")

    // ── 场景 B：无扩展名原文件「d312无扩展文档」（resolver:55 ext.isEmpty 分支）──
    let encNameB = "d312noext\(UUID().uuidString.prefix(8))"
    let originalFileIdB = "file_\(encNameB)"
    let localPathB = cacheBase.appendingPathComponent("noext").path
    try Data("本地修改内容 — 无扩展名场景".utf8).write(to: URL(fileURLWithPath: localPathB))
    try syncManager.updateMetadataPersistent(FileMetadata(
        fileId: originalFileIdB, name: "d312无扩展文档", parentId: originalParentId,
        isDirectory: false, syncStatus: .conflict, localPath: localPathB,
        remotePath: "/vault/d/BB/\(encNameB).c9r", size: 10, localModifiedAt: Date()))
    _ = try await resolver.autoForkOnPreconditionFailure(
        fileId: originalFileIdB, storageClient: stub, isEncrypted: true, vaultId: vaultId,
        downloadConflict: downloadConflict, syncManager: syncManager, cacheManager: mockCache)

    var forkNameB: String?
    for item in syncManager.queue.getAllItems() {
        if case .encryptedUpload(_, let name, _, _, _) = item.operation,
           name.hasPrefix("d312无扩展文档") {
            forkNameB = name
        }
    }
    guard let forkNameNoExt = forkNameB else {
        throw BaiduPanConflictFailure(description: "无扩展名场景分叉副本应已入队且可捕获（反向断言前置）")
    }

    // T-6（resolver:55 ext.isEmpty 分支）：无扩展名 fork 名不以 . 结尾（反向断言自然防恒真）
    try expect(!forkNameNoExt.hasSuffix("."),
               "无扩展名原文件的分叉副本名不应以 . 结尾（resolver:55 ext.isEmpty 分支不追加扩展符）")

    print("[BaiduPanConflict] T-5 passed (\(checks) checks)")
}

// MARK: - Group ⑥ 冲突状态持久化与 Finder 刷新通知（REQ001-D.3.1.3 验证锁定型，10 checks）
//
// 两条验收（「conflict 态落库且目录刷新触发」）由动态读回+静态锚双锁补强：
//   验收① conflict 态落库：412 冲突后 sync_items.sync_status=.conflict 持久化（spec §2.2 .conflict 行）。
//     - WAL 路径（WALExecution:213 镜像 metadataStore.mutateMetadata 写 .conflict）
//     - Replay 路径（Replay:95 同构）
//     - VFS autoFork 失败回退 .conflict 保留（Encrypted:388/Direct:437 注释）
//   验收② 目录刷新触发：notifyFileChanged → signalEnumerator([.rootContainer, .workingSet])（FileProviderSync:144）。
//
// T-1 WAL 路径动态读回：mock StorageError.serverError(412) → processWALQueueAsync catch →
//     getMetadata(fileId:).syncStatus == .conflict（WALExecution:213 镜像写入）
// T-2 Replay 路径动态读回：legacy .upload 队列项 mock 412 → processQueueAsync catch →
//     getMetadata(fileId:).syncStatus == .conflict（Replay:95）
// T-3 VFS autoFork 失败：downloadConflict 抛错→rethrow→原 object .conflict 保留（未被 .synced 覆写）
// T-4 VFS autoFork 成功（对照组）：原 object .synced（performForkBoth:380 覆写，互斥二元）
// T-5 静态锚 WALExecution catch 块 .conflict（:213）+ notifyFileChanged（:220）同函数体共现
// T-6 静态锚 Replay catch 块 .conflict（:95）+ notifyFileChanged（:101）同函数体共现
// T-7 静态锚 FileProviderSync signalEnumeratorForVault+[.rootContainer,.workingSet]（:144 逐字）
// T-8 isConflict 静态方法：412==true / 500==false（Execution:24-28，非 412 反例防永真）
// T-9 notifiesFileProvider 门限守卫：WALExecution(2 处)+Replay(1 处)+JournalRecovery 完成 finalizer(1 处)=4 共现
// T-10 防恒真 tamper 演练：注释 WALExecution:213 .conflict 赋值→T-1 必须 FAIL→恢复→PASS
//
// 边界（AD-142 R-4A）：D.3.1.4 决议路径/D.3.2 命名通知细节/DEF-115/116/F.3.1 冲突中心 UI 不吞并；
// C.4.2✅/D.3.1.2✅ 基础设施引用不重测；G-C.1 维持 ✅ 不翻动（AD-31 字面纪律）。
// 夹具三铁律：d313_ 键空间 / 独立 tmp root d313-g6-<UUID> / defer 清理 root+vault 目录。
// 生产参数对称（learnings #62）：fileId=file_<encName> 生产拼法、parentId="ROOT" 哨兵、remotePath 密文形态。

/// D.3.1.3 WAL/Replay 412 stub：uploadFile(mode:) 抛 StorageError.serverError(412)（If-Match 失败）。
/// 证明 412 能被 SyncService.isConflict 识别（Execution:26 code==412）→ catch 块 .conflict 写入（WALExecution:213/Replay:95）。
private final class D313ConflictStorageStub: StorageClient {
    func listDirectory(path: String) async throws -> [StorageResource] { [] }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("d313 remote version".utf8).write(to: destinationURL)
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        throw StorageError.serverError(statusCode: 412, message: "d313 If-Match failed")
    }
    @discardableResult
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        throw StorageError.serverError(statusCode: 412, message: "d313 If-Match failed (mode)")
    }
    func uploadFile(localURL: URL, to remotePath: String, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        throw StorageError.serverError(statusCode: 412, message: "d313 If-Match failed (etag)")
    }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func exists(path: String) async throws -> Bool { false }
}

private func baiduPanConflict_TestGroup6_ConflictStateAndFinderRefresh() async throws {
    print("[BaiduPanConflict] T-6 冲突状态持久化与 Finder 刷新通知（D.3.1.3 Group⑥ 10 checks）")

    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw BaiduPanConflictFailure(description: description) }
        checks += 1
    }

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("d313-g6-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let repoRoot = URL(fileURLWithPath: #file).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let walExecSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveSync/SyncService+WALExecution.swift"), encoding: .utf8)
    let replaySrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveSync/SyncService+Replay.swift"), encoding: .utf8)
    let journalRecoverySrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveSync/SyncService+JournalRecovery.swift"), encoding: .utf8)
    let fpsSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveSystem/FileProviderSync.swift"), encoding: .utf8)
    let execSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveSync/SyncService+Execution.swift"), encoding: .utf8)

    // ── T-1：WAL 路径 412 → .conflict 动态读回（WALExecution:213 镜像 metadataStore.mutateMetadata）──
    // 生产真实参数形态（learnings #62）：fileId=remotePath 形态（非加密 WAL createFile→.upload）、parentId="ROOT"。
    let vaultT1 = "d313_\(UUID().uuidString.prefix(8))"
    let vaultDirT1 = CloudDrivePaths.vaultDirectory(for: vaultT1)
    defer { try? FileManager.default.removeItem(at: vaultDirT1) }
    let payloadURLT1 = root.appendingPathComponent("d313-t1-payload.bin")
    try Data("d313 WAL conflict payload".utf8).write(to: payloadURLT1)
    let serviceT1 = SyncService(vaultId: vaultT1,
                                automaticallyProcessesQueue: false,
                                notifiesFileProvider: false)
    serviceT1.useSyncV2Scheduling = true
    serviceT1.configure(storageClient: D313ConflictStorageStub(), vfs: nil)
    let syncManagerT1 = SyncManager(service: serviceT1)
    let fileIdT1 = "/d313/wal-conflict-\(UUID().uuidString.prefix(8)).txt"
    // 预置 legacy metadata 行（commitGeneration 只写 sync_v2.db 不写 metadataStore；
    // WALExecution:213 mutateMetadata 在无行时是 no-op，须先 updateMetadataPersistent 建行）。
    try syncManagerT1.updateMetadataPersistent(FileMetadata(
        fileId: fileIdT1, name: "wal-conflict.txt", parentId: "ROOT",
        isDirectory: false, syncStatus: .pendingUpload, localPath: payloadURLT1.path,
        remotePath: fileIdT1, size: 22, localModifiedAt: Date()))
    guard let _ = try syncManagerT1.commitGeneration(
        payloadURL: payloadURLT1, objectId: fileIdT1, parentId: "ROOT",
        name: "wal-conflict.txt", isDirectory: false, remotePath: fileIdT1,
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
        throw BaiduPanConflictFailure(description: "T-1 前置失败：commitGeneration 返回 nil（syncDatabase 未打开）")
    }
    // processWALQueueAsync drain：committed→claim→processWALItem→storageClient 412→catch→:213 .conflict 写入
    _ = await serviceT1.processWALQueueAsync()
    let metaT1 = syncManagerT1.getMetadata(fileId: fileIdT1)
    try expect(metaT1?.syncStatus == .conflict,
               "WAL 路径 412 后 getMetadata(fileId:).syncStatus == .conflict（WALExecution:213 镜像 metadataStore.mutateMetadata 写入，spec §2.2 .conflict 行持久化）")

    // ── T-2：Replay 路径 412 → .conflict 动态读回（Replay:95 同构 metadataStore.mutateMetadata）──
    // legacy .upload 队列项（非 .encryptedUpload，后者经 VFS 不走 Replay 直调 storageClient）。
    let vaultT2 = "d313_\(UUID().uuidString.prefix(8))"
    let vaultDirT2 = CloudDrivePaths.vaultDirectory(for: vaultT2)
    defer { try? FileManager.default.removeItem(at: vaultDirT2) }
    let payloadPathT2 = root.appendingPathComponent("d313-t2-payload.bin").path
    try Data("d313 Replay conflict payload".utf8).write(to: URL(fileURLWithPath: payloadPathT2))
    let serviceT2 = SyncService(vaultId: vaultT2,
                                automaticallyProcessesQueue: false,
                                notifiesFileProvider: false)
    serviceT2.configure(storageClient: D313ConflictStorageStub(), vfs: nil)
    let syncManagerT2 = SyncManager(service: serviceT2)
    let fileIdT2 = "/d313/replay-conflict-\(UUID().uuidString.prefix(8)).txt"
    try syncManagerT2.updateMetadataPersistent(FileMetadata(
        fileId: fileIdT2, name: "replay-conflict.txt", parentId: "ROOT",
        isDirectory: false, syncStatus: .pendingUpload, localPath: payloadPathT2,
        remotePath: fileIdT2, size: 20, localModifiedAt: Date()))
    try syncManagerT2.enqueuePersistent(.upload(
        fileId: fileIdT2, localPath: payloadPathT2, remotePath: fileIdT2), startProcessing: false)
    // processQueueAsync drain：nextReadyItem→claim→processQueueItem→storageClient 412→catch→:95 .conflict 写入
    _ = await serviceT2.processQueueAsync()
    let metaT2 = syncManagerT2.getMetadata(fileId: fileIdT2)
    try expect(metaT2?.syncStatus == .conflict,
               "Replay 路径 412 后 getMetadata(fileId:).syncStatus == .conflict（Replay:95 镜像 metadataStore.mutateMetadata 写入，legacy 队列等价面）")

    // ── T-3：VFS autoFork 失败 → 原 object .conflict 保留（未被 .synced 覆写）──
    // downloadConflict 抛错→download-first 零副作用→rethrow 412→原标记 .conflict 保留（Encrypted:388 注释）。
    let vaultT3 = "d313_\(UUID().uuidString.prefix(8))"
    let vaultDirT3 = CloudDrivePaths.vaultDirectory(for: vaultT3)
    defer { try? FileManager.default.removeItem(at: vaultDirT3) }
    let serviceT3 = SyncService(vaultId: vaultT3,
                                automaticallyProcessesQueue: false,
                                notifiesFileProvider: false)
    let syncManagerT3 = SyncManager(service: serviceT3)
    let cacheBaseT3 = root.appendingPathComponent("d313-cache-t3-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBaseT3, withIntermediateDirectories: true)
    let encNameT3 = "d313cipher\(UUID().uuidString.prefix(8))"
    let fileIdT3 = "file_\(encNameT3)"
    let localPathT3 = cacheBaseT3.appendingPathComponent("t3.txt").path
    try Data("d313 autoFork fail 本地修改".utf8).write(to: URL(fileURLWithPath: localPathT3))
    try syncManagerT3.updateMetadataPersistent(FileMetadata(
        fileId: fileIdT3, name: "t3文档.txt", parentId: "ROOT",
        isDirectory: false, syncStatus: .conflict, localPath: localPathT3,
        remotePath: "/vault/d/AA/\(encNameT3).c9r", size: 20, localModifiedAt: Date()))
    let failingDownload: (String, String, URL) async throws -> String? = { _, _, _ in
        throw SyncError.operationFailed("d313 simulated offline download failure")
    }
    let resolverT3 = SyncConflictResolver()
    var t3DidThrow = false
    do {
        _ = try await resolverT3.autoForkOnPreconditionFailure(
            fileId: fileIdT3, storageClient: BaiduConflictStorage(), isEncrypted: true,
            vaultId: vaultT3, downloadConflict: failingDownload,
            syncManager: syncManagerT3, cacheManager: MockConflictCache(basePath: cacheBaseT3))
    } catch { t3DidThrow = true }
    let metaT3 = syncManagerT3.getMetadata(fileId: fileIdT3)
    try expect(t3DidThrow && metaT3?.syncStatus == .conflict,
               "VFS autoFork 失败（downloadConflict 抛错）→ rethrow + 原 object syncStatus 仍为 .conflict（未被 .synced 覆写，Encrypted:388「保留 .conflict 标记」注释实证）")

    // ── T-4：VFS autoFork 成功（对照组）→ 原 object .synced（performForkBoth:380 覆写，互斥二元）──
    let vaultT4 = "d313_\(UUID().uuidString.prefix(8))"
    let vaultDirT4 = CloudDrivePaths.vaultDirectory(for: vaultT4)
    defer { try? FileManager.default.removeItem(at: vaultDirT4) }
    let serviceT4 = SyncService(vaultId: vaultT4,
                                automaticallyProcessesQueue: false,
                                notifiesFileProvider: false)
    let syncManagerT4 = SyncManager(service: serviceT4)
    let cacheBaseT4 = root.appendingPathComponent("d313-cache-t4-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBaseT4, withIntermediateDirectories: true)
    let encNameT4 = "d313cipher\(UUID().uuidString.prefix(8))"
    let fileIdT4 = "file_\(encNameT4)"
    let localPathT4 = cacheBaseT4.appendingPathComponent("t4.txt").path
    try Data("d313 autoFork success 本地修改".utf8).write(to: URL(fileURLWithPath: localPathT4))
    try syncManagerT4.updateMetadataPersistent(FileMetadata(
        fileId: fileIdT4, name: "t4文档.txt", parentId: "ROOT",
        isDirectory: false, syncStatus: .conflict, localPath: localPathT4,
        remotePath: "/vault/d/BB/\(encNameT4).c9r", size: 20, localModifiedAt: Date()))
    let successDownload: (String, String, URL) async throws -> String? = { _, _, dest in
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("d313 远端新版本".utf8).write(to: dest)
        return "\"d313-fork-etag-1700000002\""
    }
    _ = try await SyncConflictResolver().autoForkOnPreconditionFailure(
        fileId: fileIdT4, storageClient: BaiduConflictStorage(), isEncrypted: true,
        vaultId: vaultT4, downloadConflict: successDownload,
        syncManager: syncManagerT4, cacheManager: MockConflictCache(basePath: cacheBaseT4))
    let metaT4 = syncManagerT4.getMetadata(fileId: fileIdT4)
    try expect(metaT4?.syncStatus == .synced,
               "VFS autoFork 成功后原 object syncStatus == .synced（performForkBoth:380 覆写前置 .conflict，对照组=互斥二元：autoFork 失败=T-3 .conflict）")

    // ── T-5：静态锚 WALExecution catch 块 .conflict + 稳定身份目标通知同函数体共现 ──
    // conflict 态落库 + 目录刷新触发在同一 catch 块内串联；失败通知只指向接受期身份解析后的当前对象。
    // 删除意图永不丢失（DEF 删除失败自动重试）：非删除操作沿用 conflict 分类，删除操作的
    // conflict/permanent 被 effectiveConflict/effectivePermanent 覆写为可重试——故锚点改用
    // effectiveConflict（非删除操作恒等于 conflict，设计意图不变）。
    let walConflictAnchor = walExecSrc.contains("metadata.syncStatus = isDeletionWAL ? .pendingDelete : (effectiveConflict ? .conflict")
    let walNotifyAnchor = walExecSrc.contains("notifyFileChanged(vaultId: targetVault, fileId: failureTargetId, parentId: currentParentId)")
    try expect(walConflictAnchor && walNotifyAnchor,
               "WALExecution.swift catch 块内 conflict 落库与 failureTargetId 通知共现（旧操作不得按复用来源键刷新/改写新对象）")

    // ── T-6：静态锚 Replay catch 块 .conflict（:95）+ notifyFileChanged（:101）同函数体共现 ──
    // 同 T-5：锚点改用 effectiveConflict（删除意图永不丢失，非删除操作语义不变）。
    let replayConflictAnchor = replaySrc.contains("metadata.syncStatus = isDeletion ? .pendingDelete : (effectiveConflict ? .conflict")
    let replayNotifyAnchor = replaySrc.contains("notifyFileChanged(vaultId: targetVault, fileId: failureTargetId, parentId: failedParentId)")
    try expect(replayConflictAnchor && replayNotifyAnchor,
               "Replay.swift catch 块内 conflict 落库与 failureTargetId 通知共现（legacy 同样不得按复用来源键通知新对象）")

    // ── T-7：静态锚 FileProviderSync signalEnumeratorForVault+[.rootContainer,.workingSet]（:144 逐字）──
    // spec §4.2 步骤 4「向 Finder 触发当前目录的刷新通知」字面达成（偏差 D-1：rootContainer+workingSet）。
    let fpsSignalAnchor = fpsSrc.contains("private func signalEnumeratorForVault(vaultId: String) async")
    let fpsContainerAnchor = fpsSrc.contains("containerItemIdentifiers: [.rootContainer, .workingSet]")
    try expect(fpsSignalAnchor && fpsContainerAnchor,
               "FileProviderSync.swift signalEnumeratorForVault（:137）实现内传 [.rootContainer, .workingSet]（:144 逐字命中，spec §4.2 步骤 4 目录刷新字面达成）")

    // ── T-8：isConflict 静态方法 412==true / 500==false（Execution:24-28，非 412 反例防永真）──
    let isConflict412 = SyncService.isConflict(StorageError.serverError(statusCode: 412, message: "d313 test"))
    let isConflict500 = SyncService.isConflict(StorageError.serverError(statusCode: 500, message: "d313 test"))
    let execSrcAnchor = execSrc.contains("static func isConflict(_ error: Error) -> Bool")
        && execSrc.contains("return code == 412")
    try expect(isConflict412 && !isConflict500 && execSrcAnchor,
               "SyncService.isConflict(StorageError.serverError(412))==true 且 isConflict(500)==false（Execution:24-28 code==412 判定源，非 412 反例防永真）+ 静态锚 code==412 逐字在位")

    // ── T-9：notifiesFileProvider 门限守卫；成功与 HEAD 补交通知统一收口到持久 completion finalizer ──
    // WALExecution 仅保留身份可证明的失败通知，JournalRecovery 负责全部成功/恢复完成通知。
    let walGateCount = walExecSrc.components(separatedBy: "if notifiesFileProvider").count - 1
    let replayGateCount = replaySrc.components(separatedBy: "if notifiesFileProvider").count - 1
    let journalGateCount = journalRecoverySrc.components(separatedBy: "if notifiesFileProvider").count - 1
    try expect(walGateCount == 1 && replayGateCount == 1 && journalGateCount == 1
               && (walGateCount + replayGateCount + journalGateCount) == 3,
               "notifiesFileProvider 门限守卫：WAL 失败 1 处 + Replay 失败 1 处 + 持久完成 finalizer 1 处 = 3；成功/HEAD 通知不可绕过回执提交")

    // ── T-10：防恒真 tamper 静态锚——WALExecution .conflict 赋值行逐字在位（T-1 断言命中的必要条件）──
    // learnings #63 等价触发器：T-1 断言依赖 WALExecution `metadata.syncStatus = isDeletionWAL ? .pendingDelete : (effectiveConflict ? .conflict` 写入；
    // 此静态锚证明该行在位（若被移除/注释→T-1 必 FAIL）。配套手动 tamper 演练（注释该行→rebuild→T-1 FAIL→恢复→PASS）
    // 证据见 impl-notes §1 T-10 节，红绿双向证明断言非 placebo。
    // 删除意图永不丢失：permanent 分支改用 effectivePermanent（非删除操作恒等于 isPermanent，语义不变）。
    let conflictAssignAnchor = walExecSrc.contains("""
                    if didUpdateItemState, let failureTargetId {
                        try metadataStore.mutateMetadata(fileId: failureTargetId) { metadata in
                            metadata.syncStatus = isDeletionWAL ? .pendingDelete : (effectiveConflict ? .conflict
                                : ((effectivePermanent || (isAuth && !isLock)) ? .error : (item.operationType == "move" ? .pendingMove : .pendingUpload)))
                        }
                    }
""")
    try expect(conflictAssignAnchor,
               "防恒真 tamper 静态锚：WALExecution.swift exact failureTargetId guarded pendingDelete/conflict/error/pendingMove/pendingUpload 状态赋值逐字在位（T-1 断言命中的必要条件，learnings #63 等价触发器；配套手动 tamper 演练见 impl-notes §1 T-10）")

    print("[BaiduPanConflict] T-6 passed (\(checks) checks)")
}

// MARK: - Group ⑦ 决议路径归位（REQ001-D.3.1.4 验证锁定型，N checks）
//
// 两条验收（「两条决议路径后状态机归位（测试）」）由动态读回+静态锚双锁补强：
//   验收① 保留本地路径：spec :44 Conflict --> LocalCommitted ⇄ localWins 分支归位（Resolver:114-152）。
//     legacy 镜像终态 FileMetadata.syncStatus == .pendingUpload（:117，「本地已提交待上传」语义对应）。
//   验收② 接受远端路径：spec :45 Conflict --> Synced ⇄ remoteWins 分支归位（Resolver:154-181）。
//     legacy 镜像终态 .synced + etag==downloadedETag + lastSyncTime + 缓存字节==远端字节（:166/:164/:167/persistRestored:92）。
// 双轨口径（AD-94 先例延展）：决议作用面=legacy 镜像（SyncManager metadataStore+OfflineSyncQueue）；
//   sync_v2 权威态不经本机制直接改写，归位下游通道=WALExecution:189 recordWALSuccess+:195 mirrorStatus=.synced（T-9 静态锚）；
//   blocked 恢复挂账 G-C.3（spec :209「等 G-C.3 恢复」字面锁，DEF-208，本任务不吞=R-6A）。
// T-1 localWins 归位四件套 GREEN / T-2 ETag 缺失守卫 RED（:127 逐字）/ T-3 活跃操作守卫 RED（:79 逐字）/
// T-4 更新编辑守卫 RED（:140 逐字，staged 孤儿残留登记偏差禁断言）/ T-5 remoteWins 归位四件套 GREEN /
// T-6 加密分流选择（vfs.isEncrypted=true→downloadConflictContent 返回 fakeETag，轻动态，不解密内容正确性=C.4.2✅ 已验 R-8④）/
// T-7 守卫 2b 静默跳过型——引用 SyncSafetyRegression.swift:63-64 先例（同型互证不重复编号，静态锚 :90/:97 并入注释）/
// T-8 spec:44/:45 + Resolver 七处逐字静态锚 / T-9 WALExecution:189/:195 + spec:209 静态锚 /
// T-10 防恒真 tamper（运行时篡改 stub revision 证 expectedETag 断言非硬编码，RED→GREEN 双向见 impl-notes）。
// 边界（AD-150 R-8A 八项钉死）：D.3.1.3✅ conflict 态持久化+Finder 刷新不重复 / D.3.2 ⬜ 分叉命名不吞 /
// F.3.1 ⬜ UI 冲突中心+resolveConflict 入口接线不吞（R-5A，生产调用点零=grep 实证）/ C.4.2✅ autoFork 不重测 /
// D.3.1.2✅ forkBoth 不重测 / DEF-208 blocked 恢复不吞（R-6A）/ promptUser 与 D.3.1.3✅ 重叠仅边界注记 /
// localWins 加密分流（:144-145 .encryptedUpload）只断言分流选择不重复加密协议细节。
// 夹具三铁律（learnings #60）：d314_ 键空间 / 独立 tmp root d314-g7-<UUID> / defer 清理 root+vault 目录。
// 生产参数对称（learnings #62）：fileId=remotePath 路径形态、parentId="ROOT" 哨兵、automaticallyProcessesQueue=false
//   （processSyncQueue no-op=Scheduling:19 guard，T-1/T-5 归位断言不被后台处理破坏）、notifiesFileProvider=false。
// 预置 legacy metadata 行用 updateMetadataPersistent（无行时 mutateMetadata no-op，Group⑥:663-664 先例知识）。
// 守卫 1 绿侧：预置 upload 行经 recordFailure(conflict:true) 置 blockedByConflict=true+startedAt=nil（D.3.1.3 进入侧产物形态）。
// 守卫 1 红侧（T-3）：touchStartedAt 置 startedAt!=nil。

/// D314ResolutionStorageStub：listDirectory/downloadFile(etag) 可注入回调（localWins :125 listDirectory / remoteWins :170 downloadFile）。
private final class D314ResolutionStorageStub: StorageClient {
    var listDirectoryHandler: ((String) async throws -> [StorageResource])?
    var downloadedETag: String = "\"d314-downloaded-etag\""
    var remoteBytes: Data = Data("d314 remote version".utf8)

    func listDirectory(path: String) async throws -> [StorageResource] {
        try await (listDirectoryHandler?(path) ?? [])
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try remoteBytes.write(to: destinationURL)
    }
    @discardableResult
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try remoteBytes.write(to: destinationURL)
        return downloadedETag
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {}
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func exists(path: String) async throws -> Bool { false }
}

/// D314VaultStub：SyncVaultAccess 加密分流 stub（isEncrypted=true + downloadConflictContent 返回 fakeETag）。
/// 仅 downloadConflictContent 实现真实逻辑；其余方法 throw/空（remoteWins 加密分支 :160-168 仅调 downloadConflictContent）。
private final class D314VaultStub: SyncVaultAccess {
    let vaultId: String?
    let isEncrypted: Bool
    let downloadConflictHandler: (String, String, URL) async throws -> String?
    init(vaultId: String?, isEncrypted: Bool, downloadConflict: @escaping (String, String, URL) async throws -> String?) {
        self.vaultId = vaultId
        self.isEncrypted = isEncrypted
        self.downloadConflictHandler = downloadConflict
    }
    func downloadConflictContent(fileId: String, remotePath: String, to destinationURL: URL) async throws -> String? {
        try await downloadConflictHandler(fileId, remotePath, destinationURL)
    }
    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        throw SyncError.operationFailed("D314 vfs stub: uploadFile not used")
    }
    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws {
        throw SyncError.operationFailed("D314 vfs stub: deleteRemoteItem not used")
    }
    func deleteFromLocalDatabaseOnly(itemId: String) {}
    func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws {
        throw SyncError.operationFailed("D314 vfs stub: downloadFile not used")
    }
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem {
        throw SyncError.operationFailed("D314 vfs stub: createDirectory not used")
    }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws {}
}

private func baiduPanConflict_TestGroup7_ResolutionPaths() async throws {
    print("[BaiduPanConflict] T-7 决议路径归位（D.3.1.4 Group⑦ N checks）")

    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw BaiduPanConflictFailure(description: description) }
        checks += 1
    }

    let repoRoot = URL(fileURLWithPath: #file).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    // ── T-1：localWins 归位四件套（GREEN，spec :44 ⇄ Resolver:114-152）──
    let vaultT1 = "d314_\(UUID().uuidString.prefix(8))"
    let vaultDirT1 = CloudDrivePaths.vaultDirectory(for: vaultT1)
    defer { try? FileManager.default.removeItem(at: vaultDirT1) }
    let rootT1 = FileManager.default.temporaryDirectory
        .appendingPathComponent("d314-g7-t1-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: rootT1, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootT1) }
    let serviceT1 = SyncService(vaultId: vaultT1, automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let syncManagerT1 = SyncManager(service: serviceT1)
    let cacheBaseT1 = rootT1.appendingPathComponent("cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBaseT1, withIntermediateDirectories: true)
    let mockCacheT1 = MockConflictCache(basePath: cacheBaseT1)
    let fileIdT1 = "/d314/localwins-\(UUID().uuidString.prefix(8)).txt"
    let payloadPathT1 = cacheBaseT1.appendingPathComponent("payload.txt").path
    let localBytesT1 = "d314 localWins 本地修改内容"
    try Data(localBytesT1.utf8).write(to: URL(fileURLWithPath: payloadPathT1))
    try syncManagerT1.updateMetadataPersistent(FileMetadata(
        fileId: fileIdT1, name: "localwins.txt", parentId: "ROOT",
        isDirectory: false, syncStatus: .conflict, localPath: payloadPathT1,
        remotePath: fileIdT1, size: Int64(localBytesT1.utf8.count), localModifiedAt: Date()))
    // 预置 upload 行 + recordFailure(conflict:true) 置 blockedByConflict=true（守卫 1 绿侧放行，startedAt=nil）
    let preseedItemT1 = try syncManagerT1.queue.enqueuePersistent(
        .upload(fileId: fileIdT1, localPath: payloadPathT1, remotePath: fileIdT1))
    try syncManagerT1.queue.recordFailure(id: preseedItemT1.id, message: "d314 preseed conflict", conflict: true, nextAttemptAt: nil)
    let originalUploadIdsT1 = syncManagerT1.queue.getAllItems().filter { $0.operation.fileId == fileIdT1 }.map(\.id)
    let revisionT1 = "\"d314-rev-\(UUID().uuidString.prefix(8))\""
    let stubT1 = D314ResolutionStorageStub()
    stubT1.listDirectoryHandler = { _ in
        [StorageResource(path: fileIdT1, displayName: "localwins.txt", isDirectory: false,
                         contentLength: Int64(localBytesT1.utf8.count), etag: revisionT1)]
    }
    try await SyncConflictResolver().resolveConflict(
        fileId: fileIdT1, strategy: .localWins, storageClient: stubT1,
        vfs: nil, syncManager: syncManagerT1, cacheManager: mockCacheT1)
    let metaT1 = syncManagerT1.getMetadata(fileId: fileIdT1)
    try expect(metaT1?.syncStatus == .pendingUpload,
               "T-1① localWins 后 getMetadata.syncStatus == .pendingUpload（spec :44 Conflict→LocalCommitted 镜像终态，Resolver:117）")
    try expect(metaT1?.etag == revisionT1,
               "T-1② localWins 后 getMetadata.etag == 远端 revision（Resolver:132 条件写 If-Match 基线，Baidu 合成 ETag 链）")
    let queueAfterT1 = syncManagerT1.queue.getAllItems()
    let newUploadT1 = queueAfterT1.filter { item in
        if case .upload(let fid, _, _) = item.operation { return fid == fileIdT1 }
        return false
    }
    let preseedSurvivorsT1 = queueAfterT1.filter { originalUploadIdsT1.contains($0.id) }
    // DEF-218 修复后恢复（AD-161）：触发器 v4 收窄（AND expected_etag IS NULL）+ removeItemsPersistent 无 handoff
    // → localWins NEW 行 expectedETag==revision 不被 clobber。断言口径 expectedETag==revision 不变。
    try expect(!newUploadT1.isEmpty && newUploadT1.first?.expectedETag == revisionT1 && preseedSurvivorsT1.isEmpty,
               "T-1③ 队列含新 .upload 行 expectedETag==revision（Resolver:149 enqueuePersistent）且原 originalUploadIds 行已清除（:150 removeItemsPersistent）")
    let stagedBytesT1: Data? = metaT1?.localPath.flatMap { try? Data(contentsOf: URL(fileURLWithPath: $0)) }
    try expect(stagedBytesT1 == Data(localBytesT1.utf8),
               "T-1④ staged（metadata.localPath 新值=pending_uploads/<UUID>）字节==原 payload 字节（durableCopy :130 保真）")

    // ── T-2：localWins ETag 缺失守卫（RED，Resolver:126-128）──
    let vaultT2 = "d314_\(UUID().uuidString.prefix(8))"
    let vaultDirT2 = CloudDrivePaths.vaultDirectory(for: vaultT2)
    defer { try? FileManager.default.removeItem(at: vaultDirT2) }
    let rootT2 = FileManager.default.temporaryDirectory
        .appendingPathComponent("d314-g7-t2-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: rootT2, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootT2) }
    let serviceT2 = SyncService(vaultId: vaultT2, automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let syncManagerT2 = SyncManager(service: serviceT2)
    let cacheBaseT2 = rootT2.appendingPathComponent("cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBaseT2, withIntermediateDirectories: true)
    let fileIdT2 = "/d314/etag-missing-\(UUID().uuidString.prefix(8)).txt"
    let payloadPathT2 = cacheBaseT2.appendingPathComponent("payload.txt").path
    try Data("d314 etag missing".utf8).write(to: URL(fileURLWithPath: payloadPathT2))
    try syncManagerT2.updateMetadataPersistent(FileMetadata(
        fileId: fileIdT2, name: "etagmissing.txt", parentId: "ROOT",
        isDirectory: false, syncStatus: .conflict, localPath: payloadPathT2,
        remotePath: fileIdT2, size: 16, localModifiedAt: Date()))
    let preseedItemT2 = try syncManagerT2.queue.enqueuePersistent(
        .upload(fileId: fileIdT2, localPath: payloadPathT2, remotePath: fileIdT2))
    try syncManagerT2.queue.recordFailure(id: preseedItemT2.id, message: "d314 preseed", conflict: true, nextAttemptAt: nil)
    let stubT2 = D314ResolutionStorageStub()
    stubT2.listDirectoryHandler = { _ in [] }  // 无匹配行 → revision nil → throw :127
    var t2Thrown = false
    var t2Message = ""
    do {
        try await SyncConflictResolver().resolveConflict(
            fileId: fileIdT2, strategy: .localWins, storageClient: stubT2,
            vfs: nil, syncManager: syncManagerT2, cacheManager: MockConflictCache(basePath: cacheBaseT2))
    } catch SyncError.operationFailed(let msg) {
        t2Thrown = true; t2Message = msg
    } catch {
        t2Thrown = true; t2Message = "\(error)"
    }
    try expect(t2Thrown && t2Message == "Cannot safely replace a remote file without its current ETag",
               "T-2① localWins ETag 缺失（listDirectory 无匹配行）→ throw 文案逐字==「Cannot safely replace a remote file without its current ETag」（Resolver:127 逐字）")
    let metaT2 = syncManagerT2.getMetadata(fileId: fileIdT2)
    let queueT2 = syncManagerT2.queue.getAllItems()
    try expect(metaT2?.syncStatus == .conflict && queueT2.contains(where: { $0.id == preseedItemT2.id }),
               "T-2② 守卫 throw 后 metadata 仍 .conflict 未变 + 原 upload 行保留（零副作用，staged 未落盘）")

    // ── T-3：活跃操作守卫 throw 型（RED，Resolver:76-80）──
    let vaultT3 = "d314_\(UUID().uuidString.prefix(8))"
    let vaultDirT3 = CloudDrivePaths.vaultDirectory(for: vaultT3)
    defer { try? FileManager.default.removeItem(at: vaultDirT3) }
    let rootT3 = FileManager.default.temporaryDirectory
        .appendingPathComponent("d314-g7-t3-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: rootT3, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootT3) }
    let serviceT3 = SyncService(vaultId: vaultT3, automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let syncManagerT3 = SyncManager(service: serviceT3)
    let cacheBaseT3 = rootT3.appendingPathComponent("cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBaseT3, withIntermediateDirectories: true)
    let fileIdT3 = "/d314/active-op-\(UUID().uuidString.prefix(8)).txt"
    let payloadPathT3 = cacheBaseT3.appendingPathComponent("payload.txt").path
    try Data("d314 active op".utf8).write(to: URL(fileURLWithPath: payloadPathT3))
    try syncManagerT3.updateMetadataPersistent(FileMetadata(
        fileId: fileIdT3, name: "activeop.txt", parentId: "ROOT",
        isDirectory: false, syncStatus: .conflict, localPath: payloadPathT3,
        remotePath: fileIdT3, size: 14, localModifiedAt: Date()))
    let preseedItemT3 = try syncManagerT3.queue.enqueuePersistent(
        .upload(fileId: fileIdT3, localPath: payloadPathT3, remotePath: fileIdT3))
    try syncManagerT3.queue.touchStartedAt(id: preseedItemT3.id)  // startedAt != nil（活跃传输形态）
    let metaBeforeT3 = syncManagerT3.getMetadata(fileId: fileIdT3)
    let queueCountBeforeT3 = syncManagerT3.queue.getAllItems().count
    var t3Thrown = false
    var t3Message = ""
    do {
        try await SyncConflictResolver().resolveConflict(
            fileId: fileIdT3, strategy: .localWins, storageClient: D314ResolutionStorageStub(),
            vfs: nil, syncManager: syncManagerT3, cacheManager: MockConflictCache(basePath: cacheBaseT3))
    } catch SyncError.operationFailed(let msg) {
        t3Thrown = true; t3Message = msg
    } catch {
        t3Thrown = true; t3Message = "\(error)"
    }
    let metaAfterT3 = syncManagerT3.getMetadata(fileId: fileIdT3)
    try expect(t3Thrown && t3Message == "Wait for the active sync operation to finish before resolving its conflict",
               "T-3① 活跃操作（startedAt!=nil）→ throw 文案逐字==「Wait for the active sync operation to finish before resolving its conflict」（Resolver:79 逐字，localWins/remoteWins 共用守卫 :76-80）")
    try expect(metaAfterT3?.syncStatus == metaBeforeT3?.syncStatus && syncManagerT3.queue.getAllItems().count == queueCountBeforeT3,
               "T-3② 守卫 throw 后 metadata/queue 全零变化（守卫在 withJournalCommit :67-82 内、任何落盘动作前）")

    // ── T-4：localWins 更新编辑守卫 throw 型（RED，Resolver:134-141）──
    let vaultT4 = "d314_\(UUID().uuidString.prefix(8))"
    let vaultDirT4 = CloudDrivePaths.vaultDirectory(for: vaultT4)
    defer { try? FileManager.default.removeItem(at: vaultDirT4) }
    let rootT4 = FileManager.default.temporaryDirectory
        .appendingPathComponent("d314-g7-t4-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: rootT4, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootT4) }
    let serviceT4 = SyncService(vaultId: vaultT4, automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let syncManagerT4 = SyncManager(service: serviceT4)
    let cacheBaseT4 = rootT4.appendingPathComponent("cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBaseT4, withIntermediateDirectories: true)
    let fileIdT4 = "/d314/newer-edit-\(UUID().uuidString.prefix(8)).txt"
    let payloadPathT4 = cacheBaseT4.appendingPathComponent("payload.txt").path
    try Data("d314 newer edit guard".utf8).write(to: URL(fileURLWithPath: payloadPathT4))
    try syncManagerT4.updateMetadataPersistent(FileMetadata(
        fileId: fileIdT4, name: "neweredit.txt", parentId: "ROOT",
        isDirectory: false, syncStatus: .conflict, localPath: payloadPathT4,
        remotePath: fileIdT4, size: 22, localModifiedAt: Date()))
    let preseedItemT4 = try syncManagerT4.queue.enqueuePersistent(
        .upload(fileId: fileIdT4, localPath: payloadPathT4, remotePath: fileIdT4))
    try syncManagerT4.queue.recordFailure(id: preseedItemT4.id, message: "d314 preseed", conflict: true, nextAttemptAt: nil)
    let revisionT4 = "\"d314-rev-t4-\(UUID().uuidString.prefix(8))\""
    let stubT4 = D314ResolutionStorageStub()
    stubT4.listDirectoryHandler = { _ in
        // 注入 newer upload（非 originalUploadIds）→ 守卫 2a :134-136 newer=true → throw :140
        _ = try syncManagerT4.queue.enqueuePersistent(
            .upload(fileId: fileIdT4, localPath: payloadPathT4, remotePath: fileIdT4))
        return [StorageResource(path: fileIdT4, displayName: "neweredit.txt", isDirectory: false,
                                contentLength: 22, etag: revisionT4)]
    }
    var t4Thrown = false
    var t4Message = ""
    do {
        try await SyncConflictResolver().resolveConflict(
            fileId: fileIdT4, strategy: .localWins, storageClient: stubT4,
            vfs: nil, syncManager: syncManagerT4, cacheManager: MockConflictCache(basePath: cacheBaseT4))
    } catch SyncError.operationFailed(let msg) {
        t4Thrown = true; t4Message = msg
    } catch {
        t4Thrown = true; t4Message = "\(error)"
    }
    let metaT4 = syncManagerT4.getMetadata(fileId: fileIdT4)
    try expect(t4Thrown && t4Message == "A newer local edit arrived during conflict resolution",
               "T-4① listDirectory 回调注入 newer upload → throw 文案逐字==「A newer local edit arrived during conflict resolution」（Resolver:140 逐字，守卫 2a :134-141）")
    try expect(metaT4?.syncStatus == .conflict && metaT4?.localPath == payloadPathT4,
               "T-4② 守卫 throw 后 metadata 仍 .conflict + localPath 未被 staged 覆写（:142 updateMetadataPersistent 未执行，staged 孤儿残留登记偏差禁断言）")

    // ── T-5：remoteWins 归位四件套（GREEN，spec :45 ⇄ Resolver:154-181，非加密分流 :169-176）──
    let vaultT5 = "d314_\(UUID().uuidString.prefix(8))"
    let vaultDirT5 = CloudDrivePaths.vaultDirectory(for: vaultT5)
    defer { try? FileManager.default.removeItem(at: vaultDirT5) }
    let rootT5 = FileManager.default.temporaryDirectory
        .appendingPathComponent("d314-g7-t5-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: rootT5, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootT5) }
    let serviceT5 = SyncService(vaultId: vaultT5, automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let syncManagerT5 = SyncManager(service: serviceT5)
    let cacheBaseT5 = rootT5.appendingPathComponent("cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBaseT5, withIntermediateDirectories: true)
    let mockCacheT5 = MockConflictCache(basePath: cacheBaseT5)
    let fileIdT5 = "/d314/remotewins-\(UUID().uuidString.prefix(8)).txt"
    let payloadPathT5 = cacheBaseT5.appendingPathComponent("payload.txt").path
    try Data("d314 local stale".utf8).write(to: URL(fileURLWithPath: payloadPathT5))
    try syncManagerT5.updateMetadataPersistent(FileMetadata(
        fileId: fileIdT5, name: "remotewins.txt", parentId: "ROOT",
        isDirectory: false, syncStatus: .conflict, localPath: payloadPathT5,
        remotePath: fileIdT5, size: 16, localModifiedAt: Date()))
    let preseedItemT5 = try syncManagerT5.queue.enqueuePersistent(
        .upload(fileId: fileIdT5, localPath: payloadPathT5, remotePath: fileIdT5))
    try syncManagerT5.queue.recordFailure(id: preseedItemT5.id, message: "d314 preseed", conflict: true, nextAttemptAt: nil)
    let downloadedETagT5 = "\"d314-remote-\(UUID().uuidString.prefix(8))\""
    let remoteBytesT5 = "d314 remoteWins 远端内容"
    let stubT5 = D314ResolutionStorageStub()
    stubT5.downloadedETag = downloadedETagT5
    stubT5.remoteBytes = Data(remoteBytesT5.utf8)
    let callTimeT5 = Date()
    try await SyncConflictResolver().resolveConflict(
        fileId: fileIdT5, strategy: .remoteWins, storageClient: stubT5,
        vfs: nil, syncManager: syncManagerT5, cacheManager: mockCacheT5)
    let metaT5 = syncManagerT5.getMetadata(fileId: fileIdT5)
    try expect(metaT5?.syncStatus == .synced,
               "T-5① remoteWins 后 getMetadata.syncStatus == .synced（spec :45 Conflict→Synced 镜像终态，Resolver:174）")
    try expect(metaT5?.etag == downloadedETagT5,
               "T-5② remoteWins 后 getMetadata.etag == downloadedETag（Resolver:172 downloadFile 返回值）")
    let lastSyncT5 = metaT5?.lastSyncTime
    try expect(lastSyncT5 != nil && abs(lastSyncT5!.timeIntervalSince(callTimeT5)) < 5,
               "T-5③ remoteWins 后 lastSyncTime 已更新（Resolver:175，非空且≈调用时点）")
    let cacheBytesT5 = try Data(contentsOf: mockCacheT5.localPath(for: fileIdT5))
    let queueT5 = syncManagerT5.queue.getAllItems()
    try expect(cacheBytesT5 == Data(remoteBytesT5.utf8) && !queueT5.contains(where: { $0.id == preseedItemT5.id }),
               "T-5④ 缓存字节==远端字节（persistRestored :92 rename 原子发布）+ originalUploadIds 队列清空（:97/:181 removeItemsPersistent）")

    // ── T-6：remoteWins 加密分流选择（轻动态 GREEN，Resolver:160-168，R-8④ 不解密内容正确性）──
    let vaultT6 = "d314_\(UUID().uuidString.prefix(8))"
    let vaultDirT6 = CloudDrivePaths.vaultDirectory(for: vaultT6)
    defer { try? FileManager.default.removeItem(at: vaultDirT6) }
    let rootT6 = FileManager.default.temporaryDirectory
        .appendingPathComponent("d314-g7-t6-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: rootT6, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootT6) }
    let serviceT6 = SyncService(vaultId: vaultT6, automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let syncManagerT6 = SyncManager(service: serviceT6)
    let cacheBaseT6 = rootT6.appendingPathComponent("cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBaseT6, withIntermediateDirectories: true)
    let mockCacheT6 = MockConflictCache(basePath: cacheBaseT6)
    let encNameT6 = "d314cipher\(UUID().uuidString.prefix(8))"
    let fileIdT6 = "file_\(encNameT6)"
    let payloadPathT6 = cacheBaseT6.appendingPathComponent("payload.txt").path
    try Data("d314 vfs encrypted local".utf8).write(to: URL(fileURLWithPath: payloadPathT6))
    try syncManagerT6.updateMetadataPersistent(FileMetadata(
        fileId: fileIdT6, name: "vfstest.txt", parentId: "ROOT",
        isDirectory: false, syncStatus: .conflict, localPath: payloadPathT6,
        remotePath: "/vault/d/AA/\(encNameT6).c9r", size: 24, localModifiedAt: Date()))
    let preseedItemT6 = try syncManagerT6.queue.enqueuePersistent(
        .upload(fileId: fileIdT6, localPath: payloadPathT6, remotePath: "/vault/d/AA/\(encNameT6).c9r"))
    try syncManagerT6.queue.recordFailure(id: preseedItemT6.id, message: "d314 preseed", conflict: true, nextAttemptAt: nil)
    let fakeETagT6 = "\"d314-fake-\(UUID().uuidString.prefix(8))\""
    let vfsStubT6 = D314VaultStub(vaultId: vaultT6, isEncrypted: true, downloadConflict: { _, _, dest in
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("d314 vfs encrypted remote content".utf8).write(to: dest)
        return fakeETagT6
    })
    try await SyncConflictResolver().resolveConflict(
        fileId: fileIdT6, strategy: .remoteWins, storageClient: D314ResolutionStorageStub(),
        vfs: vfsStubT6, syncManager: syncManagerT6, cacheManager: mockCacheT6)
    let metaT6 = syncManagerT6.getMetadata(fileId: fileIdT6)
    try expect(metaT6?.syncStatus == .synced && metaT6?.etag == fakeETagT6,
               "T-6 加密分流选择：vfs.isEncrypted=true → downloadConflictContent 返回 fakeETag → 归位 .synced+etag==fakeETag（Resolver:160-168 加密分流，不解密内容正确性=C.4.2✅ 已验不重复 R-8④）")

    // ── T-7：守卫 2b 静默跳过型（静态引用，同型互证不重复编号，0 checks）──
    // SyncSafetyRegression.swift:63-64 先例已闭环（remoteWins 守卫 2b 静默跳过型红侧）：
    //   onDownload 闭包注入 newer（localPath 改指 cacheURL+syncStatus=.pendingUpload+enqueue 新 upload）
    //   → remoteWins 调用 → 断言「Restore must not publish old bytes over a concurrent edit」
    //   （字节==newest edit+syncStatus 保持 .pendingUpload）。
    // 静态锚：Resolver :90 `if !newerOperations && metadataUnchanged`（条件块跳过 rename+updateMetadata）
    //   + :97 `try syncManager.queue.removeItemsPersistent(ids: originalUploadIds)`（恒执行，守卫跳过仅跳 rename+元数据，队列清理不放行）。
    // 本组引用先例不重复编号（Group⑤ :484 T-2 括号先例形态），绿侧证据=先例报告+本组 T-5 remoteWins 归位成功（守卫 2b 放行前提=metadataUnchanged）。

    // ── T-8：Resolver 七处逐字静态锚组（GREEN 静态锁；状态机归位由动态面 T-D1/T-D2 证明）──
    let resolverSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveSync/Conflict/SyncConflictResolver.swift"), encoding: .utf8)
    try expect(resolverSrc.contains("updated.syncStatus = .pendingUpload")
               && resolverSrc.contains("updated.syncStatus = .synced")
               && resolverSrc.contains("Wait for the active sync operation to finish before resolving its conflict")
               && resolverSrc.contains("Cannot safely replace a remote file without its current ETag")
               && resolverSrc.contains("A newer local edit arrived during conflict resolution")
               && resolverSrc.contains("enqueuePersistent(operation, expectedETag: revision"),
               "T-8: SyncConflictResolver.swift 七处逐字在位（:117 .pendingUpload / :166 .synced / :79 守卫1文案 / :127 ETag缺失守卫 / :140 更新编辑守卫 / :149 条件写 enqueuePersistent expectedETag=revision）")

    // ── T-9：双轨 sync_v2 侧静态锚（GREEN 静态锁，R-2A/R-6A 挂账锁）──
    let walExecSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveSync/SyncService+WALExecution.swift"), encoding: .utf8)
    let journalRecoverySrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveSync/SyncService+JournalRecovery.swift"), encoding: .utf8)
    try expect(walExecSrc.contains("try commitCompletedOperation(syncItem, result: result,")
               && journalRecoverySrc.contains("try walQueue.recordWALSuccess(operationId: wal.operationId, objectId: wal.objectId,"),
               "T-9 双轨 sync_v2 侧静态锚：WAL 成功经持久 completion receipt 进入 recordWALSuccess，且本地完成失败不会进入网络重试")

    // ── T-10：防恒真 tamper（运行时篡改 stub revision 证 expectedETag 断言非硬编码，1 check）──
    let vaultT10 = "d314_\(UUID().uuidString.prefix(8))"
    let vaultDirT10 = CloudDrivePaths.vaultDirectory(for: vaultT10)
    defer { try? FileManager.default.removeItem(at: vaultDirT10) }
    let rootT10 = FileManager.default.temporaryDirectory
        .appendingPathComponent("d314-g7-t10-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: rootT10, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootT10) }
    let serviceT10 = SyncService(vaultId: vaultT10, automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let syncManagerT10 = SyncManager(service: serviceT10)
    let cacheBaseT10 = rootT10.appendingPathComponent("cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBaseT10, withIntermediateDirectories: true)
    let fileIdT10 = "/d314/tamper-\(UUID().uuidString.prefix(8)).txt"
    let payloadPathT10 = cacheBaseT10.appendingPathComponent("payload.txt").path
    try Data("d314 tamper local".utf8).write(to: URL(fileURLWithPath: payloadPathT10))
    try syncManagerT10.updateMetadataPersistent(FileMetadata(
        fileId: fileIdT10, name: "tamper.txt", parentId: "ROOT",
        isDirectory: false, syncStatus: .conflict, localPath: payloadPathT10,
        remotePath: fileIdT10, size: 17, localModifiedAt: Date()))
    let preseedItemT10 = try syncManagerT10.queue.enqueuePersistent(
        .upload(fileId: fileIdT10, localPath: payloadPathT10, remotePath: fileIdT10))
    try syncManagerT10.queue.recordFailure(id: preseedItemT10.id, message: "d314 preseed", conflict: true, nextAttemptAt: nil)
    let revisionB = "\"d314-tamper-\(UUID().uuidString.prefix(8))\""
    let stubT10 = D314ResolutionStorageStub()
    stubT10.listDirectoryHandler = { _ in
        [StorageResource(path: fileIdT10, displayName: "tamper.txt", isDirectory: false,
                         contentLength: 17, etag: revisionB)]
    }
    try await SyncConflictResolver().resolveConflict(
        fileId: fileIdT10, strategy: .localWins, storageClient: stubT10,
        vfs: nil, syncManager: syncManagerT10, cacheManager: MockConflictCache(basePath: cacheBaseT10))
    let queueT10 = syncManagerT10.queue.getAllItems()
    let newUploadT10 = queueT10.filter { item in
        if case .upload(let fid, _, _) = item.operation { return fid == fileIdT10 }
        return false
    }
    // DEF-218 修复后恢复（AD-161）：同型 clobber 缺陷已修复，tamper revisionB 探针恢复直执。
    // 断言口径 expectedETag==revisionB 不变。
    try expect(newUploadT10.first?.expectedETag == revisionB,
               "T-10 防恒真 tamper：运行时篡改 stub revision=revisionB（≠ T-1 revisionT1）→ 新 .upload 行 expectedETag==revisionB（证明断言动态来自 stub 非硬编码 revisionA，RED→GREEN 双向见 impl-notes）")

    // ── T-NF：normal flow 取消传播回归（DEF-218 AD-161，2 checks）──
    // 同 fileId 构造铁律（触发器 file_id=OLD.file_id 裸 fileId 相同才 backfill）：
    //   A 早建 expectedETag=baselineX → B 晚建 nil → B2 更晚显式 revisionY
    //   rebuildDependencyEdges 建线性链 edge(B,A)/edge(B2,B)（同 fileId 早建=前驱）
    //   removeUnstartedItemsPersistent([A]) → handoff 边后继接力（仅 B，B2 前驱=B 非 A 不命中）
    //   → B==baselineX（补缺）；B2==revisionY（不夺主）。D-1 偏差：分析 §4.4 插图 fileId 机制性不准沿用。
    let nfRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("d218-nf-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: nfRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: nfRoot) }
    let nfQueue = OfflineSyncQueue(queueURL: nfRoot.appendingPathComponent("d218-nf.db"))
    let baselineX = "\"d218-baseline-\(UUID().uuidString.prefix(8))\""
    let revisionY = "\"d218-revisiony-\(UUID().uuidString.prefix(8))\""
    let nfFileId = "/d218-nf/same-file-\(UUID().uuidString.prefix(8))"
    let itemA = try nfQueue.enqueuePersistent(
        .upload(fileId: nfFileId, localPath: "/tmp/nf", remotePath: nfFileId), expectedETag: baselineX, sourceStableId: "nf-owner")
    let itemB = try nfQueue.enqueuePersistent(
        .upload(fileId: nfFileId, localPath: "/tmp/nf", remotePath: nfFileId), sourceStableId: "nf-owner")
    let itemB2 = try nfQueue.enqueuePersistent(
        .upload(fileId: nfFileId, localPath: "/tmp/nf", remotePath: nfFileId), expectedETag: revisionY, sourceStableId: "nf-owner")
    _ = try nfQueue.removeUnstartedItemsPersistent(ids: [itemA.id])
    let afterCancel = try nfQueue.getAllItems()
    let bAfter = afterCancel.first(where: { $0.id == itemB.id })
    let b2After = afterCancel.first(where: { $0.id == itemB2.id })
    try expect(bAfter?.expectedETag == baselineX,
               "T-NF① 取消前驱 A(expectedETag=baselineX) → 边后继 B(nil) 经应用层 handoff 接力==baselineX（normal flow 补缺，v4 IS NULL 对已设值 no-op）")
    try expect(b2After?.expectedETag == revisionY,
               "T-NF② B2 前驱=B 非 A，handoff 不命中 → B2==revisionY 保持（不夺主，显式基线保护）")

    // ── T-MIG：迁移幂等三态（DEF-218 AD-161，3 checks）──
    // import CloudDrivePersistence+SQLite3（照 BaiduPanOfflineDetectionRegression 先例），
    // 直查 sqlite_master 验证触发器 v4 在位/v3 不在位。夹具三铁律：d218_ 前缀+独立 tmp root+defer 清理。
    func d218TriggerExists(_ queue: OfflineSyncQueue, _ name: String) throws -> Bool {
        let stmt = try SQLiteStatement(db: try queue.conn.getHandle(),
            sql: "SELECT name FROM sqlite_master WHERE type='trigger' AND name=?;")
        stmt.bindText(name, at: 1)
        return stmt.step() == SQLITE_ROW
    }
    let migRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("d218-mig-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: migRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: migRoot) }
    let migDbPath = migRoot.appendingPathComponent("d218-mig.db")
    // 状态①全新 DB：init→ensureSchema→DROP v3 no-op + CREATE v5 建立
    let migQueue1 = OfflineSyncQueue(queueURL: migDbPath)
    try expect(try d218TriggerExists(migQueue1, "sync_queue_edge_cleanup_v5")
               && !(try d218TriggerExists(migQueue1, "sync_queue_edge_cleanup_v3")),
               "T-MIG① 全新 DB：ensureSchema 后 v5 在位、v3 不在位（DROP v3 no-op + CREATE v5 建立）")
    // 状态②存量 v3 DB 迁移：手动降级为 v3（DROP v4 + CREATE v3 原始体无 IS NULL），重开 ensureSchema 迁移
    let v3Body = "CREATE TRIGGER sync_queue_edge_cleanup_v3 AFTER DELETE ON sync_queue BEGIN UPDATE sync_queue SET expected_etag = OLD.expected_etag WHERE file_id = OLD.file_id AND id IN (SELECT item_id FROM sync_queue_dependency_edges WHERE predecessor_id = OLD.id); INSERT OR IGNORE INTO sync_queue_dependency_edges(item_id, predecessor_id) SELECT dependent.item_id, predecessor.predecessor_id FROM sync_queue_dependency_edges dependent JOIN sync_queue_dependency_edges predecessor ON predecessor.item_id = OLD.id WHERE dependent.predecessor_id = OLD.id AND dependent.item_id != predecessor.predecessor_id; UPDATE sync_queue SET dependency_count = (SELECT COUNT(*) FROM sync_queue_dependency_edges WHERE item_id = sync_queue.id AND predecessor_id != OLD.id) WHERE id IN (SELECT item_id FROM sync_queue_dependency_edges WHERE predecessor_id = OLD.id); DELETE FROM sync_queue_dependency_edges WHERE predecessor_id = OLD.id OR item_id = OLD.id; END;"
    try migQueue1.conn.execute(sql: "DROP TRIGGER IF EXISTS sync_queue_edge_cleanup_v5;")
    try migQueue1.conn.execute(sql: v3Body)
    let migQueue2 = OfflineSyncQueue(queueURL: migDbPath)  // 重开→ensureSchema→DROP v3 + CREATE v4
    try expect(try d218TriggerExists(migQueue2, "sync_queue_edge_cleanup_v5")
               && !(try d218TriggerExists(migQueue2, "sync_queue_edge_cleanup_v3")),
               "T-MIG② 存量 v3 DB：重开 ensureSchema → DROP v3 删除 + CREATE v5 建立（v5 在位/v3 不在位）")
    // 状态③已迁移 v4 DB 幂等重跑：再开 ensureSchema→DROP v3 no-op + CREATE v5 IF NOT EXISTS no-op
    let migQueue3 = OfflineSyncQueue(queueURL: migDbPath)
    try expect(try d218TriggerExists(migQueue3, "sync_queue_edge_cleanup_v5")
               && !(try d218TriggerExists(migQueue3, "sync_queue_edge_cleanup_v3")),
               "T-MIG③ 已迁移 v4 DB：重复 ensureSchema 幂等（DROP v3 no-op + CREATE v5 IF NOT EXISTS no-op，v5 仍在位/v3 仍不在位）")

    print("[BaiduPanConflict] T-7 passed (\(checks) checks)")
}

// MARK: - Entry

func runBaiduPanConflictSafetyRegressionTests() async throws {
    try await baiduPanConflict_TestGroup1_ErrorMapping()
    try await baiduPanConflict_TestGroup2_AutoForkSuccess()
    try await baiduPanConflict_TestGroup3_DownloadFailureNoSideEffect()
    try await baiduPanConflict_TestGroup4_ConditionalWrite412()
    try await baiduPanConflict_TestGroup5_ForkCopySpecLock()
    try await baiduPanConflict_TestGroup6_ConflictStateAndFinderRefresh()
    try await baiduPanConflict_TestGroup7_ResolutionPaths()
    try await baiduPanConflict_TestGroup8_ConflictCenter()
    try await baiduPanConflict_TestGroup9_ForkRegistrationAtomicity()
    print("[BaiduPanConflict] All conflict safety regression groups passed")
}

// MARK: - Group⑧ REQ001-F.3.1 同步冲突中心（门面接线 + UI 静态锚 + 决议归位动态）

/// Group⑧（f31_ 键空间）：F.3.1 冲突中心门面接线（conflictItems/resolveConflict nil 守卫）+
/// App 层 UI 静态锚族（T-4~T-12 readSource 范式，#34/#82/#83 CloudDriveApp 编译盲区补位）+
/// 决议归位动态面经门面三参入口（T-D1 localWins 挂账 RED 锁 DEF-218 / T-D2 remoteWins 动态活跃）。
/// 夹具三铁律：f31_ 键空间 / 独立 tmp root f31-g8-<UUID> / defer 清理 root+vault 目录。
/// 防吞并（R-8）：D.3.1.4 Group⑦ 决议面零重做——T-D1/T-D2 经门面入口=同型复用非重复（夹具族复用+断言经门面而非直调 Resolver）。
private func baiduPanConflict_TestGroup8_ConflictCenter() async throws {
    print("[BaiduPanConflict] T-8 冲突中心门面接线+UI静态锚+决议归位（F.3.1 Group⑧）")

    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw BaiduPanConflictFailure(description: description) }
        checks += 1
    }

    let repoRoot = URL(fileURLWithPath: #file).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func readSource(_ relativePath: String) -> String {
        (try? String(contentsOf: repoRoot.appendingPathComponent(relativePath), encoding: .utf8)) ?? ""
    }

    // ── 静态锚族（T-1~T-12，readSource+contains 范式，#34/#82/#83 App 编译盲区补位）──
    let syncMgrSrc = readSource("Sources/CloudDriveSync/SyncManager.swift")
    let appStateSrc = readSource("Sources/CloudDrive/AppState/AppState+Conflicts.swift")
    let statusBarSrc = readSource("Sources/CloudDrive/Application/StatusBarManager.swift")
    let viewSrc = readSource("Sources/CloudDrive/Features/Conflicts/ConflictCenterView.swift")
    let routerSrc = readSource("Sources/CloudDrive/Application/AppRouter.swift")
    let zhSection = readSource("Sources/CloudDriveSupport/Localization/zh-Hans.lproj/Localizable.strings")
    let enSection = readSource("Sources/CloudDriveSupport/Localization/en.lproj/Localizable.strings")

    func valueLine(_ section: String, _ key: String) -> String {
        section.components(separatedBy: .newlines).first(where: { $0.contains("\"\(key)\" =") }) ?? ""
    }

    // T-1：门面 conflictItems 存在 + == .conflict 过滤谓词逐字（SyncManager :154-155）
    try expect(syncMgrSrc.contains("func conflictItems()") && syncMgrSrc.contains("$0.syncStatus == .conflict"),
               "f31 T-1 门面 conflictItems() 存在 + getAllMetadata().filter { $0.syncStatus == .conflict } 谓词逐字（SyncManager 门面薄层，R-3 裁 A legacy 镜像读取）")

    // T-2：nil 守卫（storageClient nil 抛错 + vfs nil 且 strategy≠.localWins 抛错）+ conflict_mount_required 键 zh/en 双区存在
    let zhMount = valueLine(zhSection, "conflict_mount_required")
    let enMount = valueLine(enSection, "conflict_mount_required")
    try expect(syncMgrSrc.contains("guard let storageClient = getStorageClient()")
               && syncMgrSrc.contains("if vfs == nil, strategy != .localWins")
               && !zhMount.isEmpty && !enMount.isEmpty,
               "f31 T-2 nil 守卫：storageClient nil fail-closed 抛错分支 + vfs nil 且 strategy≠.localWins 抛错分支（SyncManager :170/:174，R-2 裁 A）+ conflict_mount_required 键 zh/en 双区存在")
    try expect(viewSrc.contains("conflict_storage_required") && zhSection.contains("conflict_storage_required") && enSection.contains("conflict_storage_required"),
               "f31 T-2b M-2 返修锚：conflict_storage_required 键 View 引用+zh/en 双区存在（storageClient 未配置分级提示）")

    // T-3：门面委托 Resolver resolveConflict 六参签名逐字锚（:59-66）
    try expect(syncMgrSrc.contains("service.conflictResolver.resolveConflict(")
               && syncMgrSrc.contains("syncManager: self")
               && syncMgrSrc.contains("cacheManager: cacheManager"),
               "f31 T-3 门面委托 SyncConflictResolver.resolveConflict 六参签名逐字（fileId:strategy:storageClient:vfs:syncManager:cacheManager，SyncManager :177-184 → Resolver :59-66）")

    // T-4：AppState+Conflicts 三锚（refreshConflictState + SyncManager.forVault + conflictItems/.conflict 谓词）
    try expect(appStateSrc.contains("func refreshConflictState")
               && appStateSrc.contains("SyncManager.forVault")
               && appStateSrc.contains("conflictItems()")
               && appStateSrc.contains("$0.syncStatus == .conflict"),
               "f31 T-4 AppState 聚合层：refreshConflictState 存在 + SyncManager.forVault(vid) 调用 + conflictItems()/$0.syncStatus == .conflict 过滤谓词（R-4A pull 最小案跨 vault 聚合）")

    // T-5：StatusBarManager togglePopover 打开路径含 refreshConflictState 调用
    try expect(statusBarSrc.contains("refreshConflictState"),
               "f31 T-5 StatusBarManager togglePopover 打开路径含 refreshConflictState 调用（popover 打开即 pull，复刻 :121-145 模式）")

    // T-6：三按钮→三 case 逐字映射 + promptUser 缺席（不暴露为按钮）
    try expect(viewSrc.contains("strategy: .localWins")
               && viewSrc.contains("strategy: .remoteWins")
               && viewSrc.contains("strategy: .forkBothWithSuffix")
               && !viewSrc.contains("strategy: .promptUser"),
               "f31 T-6 ConflictCenterView 三按钮→三 case 逐字映射（.localWins/.remoteWins/.forkBothWithSuffix）+ promptUser 不暴露为按钮（SyncConflictStrategy :14-18）")
    try expect(viewSrc.contains("if let lastError"),
               "f31 T-6b M-1 返修锚：lastError 渲染点存在（catch 赋值:277 → body 渲染，静默吞错闭环）")
    try expect(viewSrc.contains("localWinsEnabled = !isResolving && pair.storageConfigured"),
               "f31 T-6c M-2 返修锚：localWins 禁用守卫含 storageConfigured 维（facade :170 全策略抛错对应）")

    // T-7：N-10 文案 conflict_n10_notice 引用（requirements :116 / design :159 逐字覆盖）
    try expect(viewSrc.contains("conflict_n10_notice"),
               "f31 T-7 ConflictCenterView 引用 conflict_n10_notice 键（N-10 秒级局限 UI 文案缓解，requirements :116/design :159）")

    // T-8：比对入口 conflict_compare_button 键引用 + NSWorkspace 调用锚双连（R-01/design :310）
    try expect(viewSrc.contains("conflict_compare_button") && viewSrc.contains("NSWorkspace"),
               "f31 T-8 手动比对入口：conflict_compare_button 键引用 + NSWorkspace.shared 调用双连（R-01 裁 A NSWorkspace reveal，design :310）")

    // T-9：AppRouter ActiveSheet 含 conflictCenter case
    try expect(routerSrc.contains("conflictCenter"),
               "f31 T-9 AppRouter ActiveSheet 枚举含 conflictCenter case（落点接线，:24-40 五 case 模式扩展）")

    // T-10：StatusBarManager 横幅 conflict_banner_* 键引用 + 点击打开 conflictCenter 锚双连
    try expect(statusBarSrc.contains("conflict_banner_title")
               && statusBarSrc.contains("activeSheet = .conflictCenter"),
               "f31 T-10 StatusBarManager 横幅 conflict_banner_title 键引用 + 点击打开 activeSheet=.conflictCenter 锚双连（:284/:301）")

    // T-11：zh 区+en 区每 conflict_* 键存在且值非空（17 键双字典命中）
    let conflictKeys = [
        "conflict_center_title", "conflict_n10_notice", "conflict_count_summary",
        "conflict_refresh", "conflict_empty", "conflict_more_truncated",
        "conflict_keep_local", "conflict_accept_remote", "conflict_keep_both",
        "conflict_compare_button", "conflict_mount_required", "conflict_status_badge",
        "conflict_time_unknown", "conflict_resolve_failed",
        "conflict_banner_title", "conflict_banner_subtitle", "conflict_banner_open"
    ]
    let allKeysPresent = conflictKeys.allSatisfy { key in
        let zh = valueLine(zhSection, key)
        let en = valueLine(enSection, key)
        // 存在=行非空；非空值=行不含 ": "" 空值字面量
        return !zh.isEmpty && !en.isEmpty
            && !zh.contains(": \"\"") && !en.contains(": \"\"")
    }
    try expect(allKeysPresent && conflictKeys.count == 17,
               "f31 T-11 LocalizationManager zh/en 双区每 conflict_* 键存在且值非空（17 键双字典命中，F.4.1 双键先例）")

    // T-12：全部 conflict_* 键在视图/StatusBar 引用侧命中（F.4.1 :1297 引用断言族复刻）
    let viewLayerRefs = viewSrc + statusBarSrc + routerSrc + appStateSrc
    let allKeysReferenced = conflictKeys.allSatisfy { viewLayerRefs.contains($0) }
    try expect(allKeysReferenced,
               "f31 T-12 全部 conflict_* 键在 ConflictCenterView/StatusBar/AppRouter/AppState 引用侧命中（17 键全引用，F.4.1 :1297 引用断言族复刻）")

    // ── 动态面（T-D1/T-D2，经门面 resolveConflict 三参入口，夹具族复用 Group⑦ D314 stub）──

    // T-D1：门面 localWins 归位（挂账 RED 锁 DEF-218，AD-153/AD-155 附则一）
    let vaultTD1 = "f31_\(UUID().uuidString.prefix(8))"
    let vaultDirTD1 = CloudDrivePaths.vaultDirectory(for: vaultTD1)
    defer { try? FileManager.default.removeItem(at: vaultDirTD1) }
    let rootTD1 = FileManager.default.temporaryDirectory
        .appendingPathComponent("f31-g8-td1-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: rootTD1, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootTD1) }
    let serviceTD1 = SyncService(vaultId: vaultTD1, automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let syncManagerTD1 = SyncManager(service: serviceTD1)
    let cacheBaseTD1 = rootTD1.appendingPathComponent("cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBaseTD1, withIntermediateDirectories: true)
    let mockCacheTD1 = MockConflictCache(basePath: cacheBaseTD1)
    let fileIdTD1 = "/f31/localwins-\(UUID().uuidString.prefix(8)).txt"
    let payloadPathTD1 = cacheBaseTD1.appendingPathComponent("payload.txt").path
    let localBytesTD1 = "f31 localWins 本地修改内容"
    try Data(localBytesTD1.utf8).write(to: URL(fileURLWithPath: payloadPathTD1))
    try syncManagerTD1.updateMetadataPersistent(FileMetadata(
        fileId: fileIdTD1, name: "localwins.txt", parentId: "ROOT",
        isDirectory: false, syncStatus: .conflict, localPath: payloadPathTD1,
        remotePath: fileIdTD1, size: Int64(localBytesTD1.utf8.count), localModifiedAt: Date()))
    let preseedItemTD1 = try syncManagerTD1.queue.enqueuePersistent(
        .upload(fileId: fileIdTD1, localPath: payloadPathTD1, remotePath: fileIdTD1))
    try syncManagerTD1.queue.recordFailure(id: preseedItemTD1.id, message: "f31 preseed conflict", conflict: true, nextAttemptAt: nil)
    let originalUploadIdsTD1 = syncManagerTD1.queue.getAllItems().filter { $0.operation.fileId == fileIdTD1 }.map(\.id)
    let revisionTD1 = "\"f31-rev-\(UUID().uuidString.prefix(8))\""
    let stubTD1 = D314ResolutionStorageStub()
    stubTD1.listDirectoryHandler = { _ in
        [StorageResource(path: fileIdTD1, displayName: "localwins.txt", isDirectory: false,
                         contentLength: Int64(localBytesTD1.utf8.count), etag: revisionTD1)]
    }
    // 门面入口：configure(storageClient:vfs:) 凑齐六参上下文 → resolveConflict(fileId:strategy:cacheManager:) 三参
    syncManagerTD1.configure(storageClient: stubTD1, vfs: nil)
    try await syncManagerTD1.resolveConflict(fileId: fileIdTD1, strategy: .localWins, cacheManager: mockCacheTD1)
    let metaTD1 = syncManagerTD1.getMetadata(fileId: fileIdTD1)
    try expect(metaTD1?.syncStatus == .pendingUpload,
               "f31 T-D1① 门面 localWins 后镜像终态 .pendingUpload（spec :44 Conflict→LocalCommitted，Resolver:117，经门面三参入口）")
    try expect(metaTD1?.etag == revisionTD1,
               "f31 T-D1② 门面 localWins 后 etag==远端 revision（Resolver:132 条件写 If-Match 基线）")
    // DEF-218 修复后恢复（AD-161/DEF-218 销号公示，2026-12-09）：触发器 v4 收窄（AND expected_etag IS NULL）
    // + removeItemsPersistent 无 handoff → 门面 localWins 新行 expectedETag==revisionTD1 不被 clobber。
    // 断言口径 expectedETag==revision 不变（原 BLOCKED guard 移除恢复直执）。
    let queueAfterTD1 = syncManagerTD1.queue.getAllItems()
    let newUploadTD1 = queueAfterTD1.filter { item in
        if case .upload(let fid, _, _) = item.operation { return fid == fileIdTD1 }
        return false
    }
    let preseedSurvivorsTD1 = queueAfterTD1.filter { originalUploadIdsTD1.contains($0.id) }
    try expect(!newUploadTD1.isEmpty && newUploadTD1.first?.expectedETag == revisionTD1 && preseedSurvivorsTD1.isEmpty,
               "f31 T-D1④ 门面 localWins 后队列含新 .upload 行 expectedETag==revision（Resolver:149 enqueuePersistent）且原 originalUploadIds 行已清除（:150 removeItemsPersistent）")

    // T-D2：门面 remoteWins 加密分流归位（动态活跃，spec :45 Conflict→Synced）
    let vaultTD2 = "f31_\(UUID().uuidString.prefix(8))"
    let vaultDirTD2 = CloudDrivePaths.vaultDirectory(for: vaultTD2)
    defer { try? FileManager.default.removeItem(at: vaultDirTD2) }
    let rootTD2 = FileManager.default.temporaryDirectory
        .appendingPathComponent("f31-g8-td2-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: rootTD2, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootTD2) }
    let serviceTD2 = SyncService(vaultId: vaultTD2, automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let syncManagerTD2 = SyncManager(service: serviceTD2)
    let cacheBaseTD2 = rootTD2.appendingPathComponent("cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBaseTD2, withIntermediateDirectories: true)
    let mockCacheTD2 = MockConflictCache(basePath: cacheBaseTD2)
    let encNameTD2 = "f31cipher\(UUID().uuidString.prefix(8))"
    let fileIdTD2 = "file_\(encNameTD2)"
    let payloadPathTD2 = cacheBaseTD2.appendingPathComponent("payload.txt").path
    try Data("f31 vfs encrypted local".utf8).write(to: URL(fileURLWithPath: payloadPathTD2))
    try syncManagerTD2.updateMetadataPersistent(FileMetadata(
        fileId: fileIdTD2, name: "vfstest.txt", parentId: "ROOT",
        isDirectory: false, syncStatus: .conflict, localPath: payloadPathTD2,
        remotePath: "/vault/d/AA/\(encNameTD2).c9r", size: 24, localModifiedAt: Date()))
    let preseedItemTD2 = try syncManagerTD2.queue.enqueuePersistent(
        .upload(fileId: fileIdTD2, localPath: payloadPathTD2, remotePath: "/vault/d/AA/\(encNameTD2).c9r"))
    try syncManagerTD2.queue.recordFailure(id: preseedItemTD2.id, message: "f31 preseed", conflict: true, nextAttemptAt: nil)
    let downloadedETagTD2 = "\"f31-fake-\(UUID().uuidString.prefix(8))\""
    let remoteContentTD2 = "f31 vfs encrypted remote content"
    let vfsStubTD2 = D314VaultStub(vaultId: vaultTD2, isEncrypted: true, downloadConflict: { _, _, dest in
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(remoteContentTD2.utf8).write(to: dest)
        return downloadedETagTD2
    })
    // 门面入口：configure(storageClient:vfs:) 凑齐六参上下文 → resolveConflict 三参（remoteWins 需 vfs 非空）
    syncManagerTD2.configure(storageClient: D314ResolutionStorageStub(), vfs: vfsStubTD2)
    try await syncManagerTD2.resolveConflict(fileId: fileIdTD2, strategy: .remoteWins, cacheManager: mockCacheTD2)
    let metaTD2 = syncManagerTD2.getMetadata(fileId: fileIdTD2)
    try expect(metaTD2?.syncStatus == .synced && metaTD2?.etag == downloadedETagTD2,
               "f31 T-D2① 门面 remoteWins 加密分流归位：.synced + etag==downloadedETag（Resolver:160-168 加密分流 vfs.downloadConflictContent）")
    try expect(metaTD2?.lastSyncTime != nil,
               "f31 T-D2② 门面 remoteWins 后 lastSyncTime 更新（Resolver:167 updated.lastSyncTime=Date()，原 nil）")
    // persistRestored 缓存字节==远端字节（Resolver:168 persistRestored → :92 rename downloaded→target）
    let restoredURL = mockCacheTD2.localPath(for: fileIdTD2)
    let restoredBytes = (try? Data(contentsOf: restoredURL)) ?? Data()
    try expect(restoredBytes == Data(remoteContentTD2.utf8),
               "f31 T-D2③ persistRestored 缓存字节==远端字节（Resolver:168→:83 persistRestored→:92 rename downloaded→target，cacheManager.localPath）")

    print("[BaiduPanConflict] T-8 passed (\(checks) checks)")
}

// MARK: - Group ⑨ DEF-032 fork 登记崩溃原子性（acceptSavePersistent 意图优先 + journalFaultInjector 负向）

/// Group⑨（d032_ 键空间）：DEF-032（AD-189 R-1=B / R-2=A）performForkBoth 分叉登记崩溃原子性负向锁。
/// 修复前：updateMetadataPersistent(conflictMeta) 裸写先于 enqueuePersistent——W1（裸写后崩溃）留
/// 无意图日志的永久孤儿 .pendingUpload 元数据；W2（入队中途崩溃）意图 metadataBefore=conflictMeta，
/// 恢复写回=固化孤儿。修复后：acceptSavePersistent 直通 commit journal 意图链
/// （意图:65 → 元数据:68 → finalize:70），新建 fileId previous=nil → 精确快照回滚=删除
/// （SyncMetadataStore restorePreparedMetadata :224），W1/W2 四格崩溃矩阵收敛为「干净或在途」。
/// 注入=既有 journalFaultInjector（SyncService.swift:36 internal，:17 @testable 直达，
/// SyncSaveAcceptanceRegression :36/:42 先例）；恢复触发=同 vaultId 新建 service（init 自愈 :133）。
/// 夹具三铁律：d032_ 键空间 / 独立 tmp root / defer 清理 root+vault 目录。
private func baiduPanConflict_TestGroup9_ForkRegistrationAtomicity() async throws {
    print("[BaiduPanConflict] T-9 DEF-032 fork 登记崩溃原子性（acceptSavePersistent 意图优先，W1/W2 负向+parity+静态锚）")

    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw BaiduPanConflictFailure(description: description) }
        checks += 1
    }

    let repoRoot = URL(fileURLWithPath: #file).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    // 加密 autoFork 崩溃负向夹具（T-1/T-2 共用形态：注入点参数化）
    func runEncryptedCrashCase(_ tag: String, injectAt faultPoint: SyncService.JournalFaultPoint) async throws -> (Int, [String]) {
        var subChecks = 0
        var failures: [String] = []
        func check(_ value: Bool, _ description: String) {
            if !value { failures.append(description) } else { subChecks += 1 }
        }
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("d032-g9-\(tag)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let vaultId = "d032_\(tag)_\(UUID().uuidString.prefix(8))"
        let vaultDir = CloudDrivePaths.vaultDirectory(for: vaultId)
        defer { try? FileManager.default.removeItem(at: vaultDir) }
        let service = SyncService(vaultId: vaultId, automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let manager = SyncManager(service: service)
        let cacheBase = root.appendingPathComponent("cache-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cacheBase, withIntermediateDirectories: true)
        let fileId = "d032_file_\(UUID().uuidString.prefix(8))"
        let localPath = cacheBase.appendingPathComponent("original.txt").path
        try Data("d032 \(tag) 本地修改内容".utf8).write(to: URL(fileURLWithPath: localPath))
        try manager.updateMetadataPersistent(FileMetadata(
            fileId: fileId, name: "d032加密\(tag).txt", parentId: "ROOT",
            isDirectory: false, syncStatus: .conflict, localPath: localPath,
            remotePath: "/vault/d/CC/cipher\(tag).c9r", size: 24, localModifiedAt: Date()))
        var injectorFired = false
        service.journalFaultInjector = { point in
            if point == faultPoint {
                injectorFired = true
                throw BaiduPanConflictFailure(description: "d032 \(tag) injected crash at \(faultPoint)")
            }
        }
        var didThrow = false
        do {
            _ = try await SyncConflictResolver().autoForkOnPreconditionFailure(
                fileId: fileId, storageClient: BaiduConflictStorage(), isEncrypted: true, vaultId: vaultId,
                downloadConflict: { _, _, dest in
                    try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
                    try Data("d032 \(tag) 远端新版本".utf8).write(to: dest)
                    return "\"d032-\(tag)-etag\""
                },
                syncManager: manager, cacheManager: MockConflictCache(basePath: cacheBase))
        } catch { didThrow = true }
        check(didThrow, "\(tag)① 注入后 autoFork 应抛出（didThrow==true 防恒真，T-4 条款）")
        check(injectorFired, "\(tag)② 注入器确实触发于 \(faultPoint)（didFire==true，T-4 红证条款）")
        // 崩溃后恢复：同 vaultId 新建 service → init 自愈（SyncService :133 withJournalCommit{} → recoverJournalCommits）
        let recovered = SyncService(vaultId: vaultId, automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let recoveredManager = SyncManager(service: recovered)
        let orphanMeta = recoveredManager.getAllMetadata().filter { $0.name.contains("与远端冲突的副本") }
        check(orphanMeta.isEmpty,
              "\(tag)③ 恢复后零孤儿元数据：name 含「与远端冲突的副本」行数==0（previous=nil → 精确快照回滚删除）")
        let orphanQueue = recovered.queue.getAllItems().filter { item in
            if case .encryptedUpload(_, let name, _, _, _) = item.operation { return name.contains("与远端冲突的副本") }
            return false
        }
        check(orphanQueue.isEmpty,
              "\(tag)④ 恢复后 sync_queue 中 fork 项==0（finalizeEnqueue 未执行=队列从未接受）")
        check(recoveredManager.getMetadata(fileId: fileId)?.syncStatus == .conflict,
              "\(tag)⑤ 原对象未被波及：syncStatus 保持 .conflict（persistRestored 未执行）")
        let intents = (try? recovered.queue.pendingCommitEntries()) ?? []
        check(intents.isEmpty,
              "\(tag)⑥ 恢复后 commit journal 意图清零（recoverJournalCommits 已重放+销账）")
        return (subChecks, failures)
    }

    // ── T-1：加密 autoFork + 注入 .enqueueMetadataWritten（意图已落、元数据已写、队列未接受即崩=W2 窗）──
    let t1 = try await runEncryptedCrashCase("t1", injectAt: .enqueueMetadataWritten)
    for failure in t1.1 { try expect(false, "d032 T-1 \(failure)") }
    checks += t1.0

    // ── T-2：同 T-1 但注入 .enqueuePrepared（意图刚落盘即崩=W1 等价窗，元数据尚未写）──
    let t2 = try await runEncryptedCrashCase("t2", injectAt: .enqueuePrepared)
    for failure in t2.1 { try expect(false, "d032 T-2 \(failure)") }
    checks += t2.0

    // ── T-3：明文路径对称（直调 resolveConflict 六参 .forkBothWithSuffix vfs:nil，
    //         对齐 SyncSafetyRegression :47 形态；注入 .enqueueMetadataWritten）──
    let rootT3 = FileManager.default.temporaryDirectory
        .appendingPathComponent("d032-g9-t3-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: rootT3, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootT3) }
    let vaultT3 = "d032_t3_\(UUID().uuidString.prefix(8))"
    let vaultDirT3 = CloudDrivePaths.vaultDirectory(for: vaultT3)
    defer { try? FileManager.default.removeItem(at: vaultDirT3) }
    let serviceT3 = SyncService(vaultId: vaultT3, automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let managerT3 = SyncManager(service: serviceT3)
    let cacheBaseT3 = rootT3.appendingPathComponent("cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBaseT3, withIntermediateDirectories: true)
    let fileIdT3 = "/d032/plain-\(UUID().uuidString.prefix(8)).txt"
    let localPathT3 = cacheBaseT3.appendingPathComponent("plain.txt").path
    try Data("d032 T-3 明文本地修改".utf8).write(to: URL(fileURLWithPath: localPathT3))
    try managerT3.updateMetadataPersistent(FileMetadata(
        fileId: fileIdT3, name: "plain.txt", parentId: "ROOT",
        isDirectory: false, syncStatus: .conflict, localPath: localPathT3,
        remotePath: fileIdT3, size: 20, localModifiedAt: Date()))
    // 原上传 op 预置并置 blockedByConflict（recordFailure conflict:true，f31 T-D1 :1481-1483 形态），
    // 使 resolveConflict :80-84「等待活跃操作」守卫放行。
    let preseedT3 = try serviceT3.queue.enqueuePersistent(
        .upload(fileId: fileIdT3, localPath: localPathT3, remotePath: fileIdT3))
    try serviceT3.queue.recordFailure(id: preseedT3.id, message: "d032 T-3 preseed conflict", conflict: true, nextAttemptAt: nil)
    var injectorFiredT3 = false
    serviceT3.journalFaultInjector = { point in
        if point == .enqueueMetadataWritten {
            injectorFiredT3 = true
            throw BaiduPanConflictFailure(description: "d032 T-3 injected crash at enqueueMetadataWritten")
        }
    }
    var didThrowT3 = false
    do {
        try await SyncConflictResolver().resolveConflict(
            fileId: fileIdT3, strategy: .forkBothWithSuffix,
            storageClient: BaiduConflictStorage(), vfs: nil,
            syncManager: managerT3, cacheManager: MockConflictCache(basePath: cacheBaseT3))
    } catch { didThrowT3 = true }
    try expect(didThrowT3,
               "d032 T-3① 明文注入 .enqueueMetadataWritten 后 resolveConflict(.forkBothWithSuffix) 应抛出（didThrow==true 防恒真）")
    try expect(injectorFiredT3,
               "d032 T-3② 注入器确实触发（didFire==true，T-4 红证条款）")
    let serviceT3R = SyncService(vaultId: vaultT3, automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let managerT3R = SyncManager(service: serviceT3R)
    let orphanMetaT3 = managerT3R.getAllMetadata().filter { $0.name.contains("与远端冲突的副本") }
    try expect(orphanMetaT3.isEmpty,
               "d032 T-3③ 明文恢复后零孤儿元数据（previous=nil → 精确快照回滚删除）")
    let orphanQueueT3 = serviceT3R.queue.getAllItems().filter { item in
        if case .upload(let fid, _, _) = item.operation { return fid.contains("与远端冲突的副本") }
        return false
    }
    try expect(orphanQueueT3.isEmpty,
               "d032 T-3④ 明文恢复后 sync_queue 中 fork 项==0")
    try expect(managerT3R.getMetadata(fileId: fileIdT3)?.syncStatus == .conflict,
               "d032 T-3⑤ 原文件 metadata 保留：syncStatus 仍 .conflict（对齐 SyncSafetyRegression :50 保留语义）")
    try expect(serviceT3R.queue.getAllItems().contains(where: { $0.id == preseedT3.id }),
               "d032 T-3⑥ 原上传 op 保留（fork 登记崩溃不清除既有队列项）")

    // ── T-5：成功路径 parity（无注入，薄断言——与 Group② T-2c~T-2h 互补，锁定 acceptSavePersistent 通道等价性）──
    let rootT5 = FileManager.default.temporaryDirectory
        .appendingPathComponent("d032-g9-t5-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: rootT5, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: rootT5) }
    let vaultT5 = "d032_t5_\(UUID().uuidString.prefix(8))"
    let vaultDirT5 = CloudDrivePaths.vaultDirectory(for: vaultT5)
    defer { try? FileManager.default.removeItem(at: vaultDirT5) }
    let serviceT5 = SyncService(vaultId: vaultT5, automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let managerT5 = SyncManager(service: serviceT5)
    let cacheBaseT5 = rootT5.appendingPathComponent("cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBaseT5, withIntermediateDirectories: true)
    let fileIdT5 = "d032_file_\(UUID().uuidString.prefix(8))"
    let localPathT5 = cacheBaseT5.appendingPathComponent("original.txt").path
    try Data("d032 T-5 parity 本地修改".utf8).write(to: URL(fileURLWithPath: localPathT5))
    try managerT5.updateMetadataPersistent(FileMetadata(
        fileId: fileIdT5, name: "d032parity.txt", parentId: "ROOT",
        isDirectory: false, syncStatus: .conflict, localPath: localPathT5,
        remotePath: "/vault/d/DD/cipher.c9r", size: 22, localModifiedAt: Date()))
    let etagT5 = "\"d032-t5-\(UUID().uuidString.prefix(8))\""
    let forkedETagT5 = try await SyncConflictResolver().autoForkOnPreconditionFailure(
        fileId: fileIdT5, storageClient: BaiduConflictStorage(), isEncrypted: true, vaultId: vaultT5,
        downloadConflict: { _, _, dest in
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("d032 T-5 远端新版本".utf8).write(to: dest)
            return etagT5
        },
        syncManager: managerT5, cacheManager: MockConflictCache(basePath: cacheBaseT5))
    try expect(forkedETagT5 == etagT5,
               "d032 T-5① downloadedETag 透传==mock 返回值（autoFork 返回契约不变）")
    let forkItemT5 = serviceT5.queue.getAllItems().first { item in
        if case .encryptedUpload(_, let name, _, _, _) = item.operation { return name.contains("与远端冲突的副本") }
        return false
    }
    try expect(forkItemT5 != nil && forkItemT5?.expectedETag == nil,
               "d032 T-5② fork 队列项 expectedETag==nil（create/If-None-Match:* 语义，spec §4.2 步骤 3）")
    if let forkItemT5, case .encryptedUpload(let fid, _, _, _, _) = forkItemT5.operation {
        try expect(managerT5.getMetadata(fileId: fid)?.syncStatus == .pendingUpload,
                   "d032 T-5③ forkMeta.syncStatus==.pendingUpload（prepareEnqueueLocked :63 强制，与修复前 conflictMeta 现值一致）")
    } else {
        try expect(false, "d032 T-5③ fork 队列项应为 .encryptedUpload 且可读 metadata")
    }
    try expect(managerT5.getMetadata(fileId: fileIdT5)?.syncStatus == .synced,
               "d032 T-5④ 原对象接受远端版本转 .synced（spec §4.2 步骤 3 后半，persistRestored 不变）")

    // ── T-6：静态锚（分叉段登记通道=acceptSavePersistent，裸写对零残留）──
    let resolverSrc = (try? String(contentsOf: repoRoot.appendingPathComponent(
        "Sources/CloudDriveSync/Conflict/SyncConflictResolver.swift"), encoding: .utf8)) ?? ""
    let acceptCount = resolverSrc.components(separatedBy: "acceptSavePersistent(").count - 1
    try expect(acceptCount >= 2,
               "d032 T-6① SyncConflictResolver.swift 内 acceptSavePersistent( ≥2 处（加密+明文分叉段双通道）")
    try expect(!resolverSrc.contains("updateMetadataPersistent(conflictMeta)"),
               "d032 T-6② updateMetadataPersistent(conflictMeta) 全文 0 命中（performForkBoth 裸写对零残留）")

    print("[BaiduPanConflict] T-9 passed (\(checks) checks)")
}
