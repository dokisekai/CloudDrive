//
//  BaiduPanSameSecondConflictRegression.swift
//  CloudDriveCoreTests
//
//  REQ001-D.3.1.1 — BaiduPan 同秒写冲突注入与链路验证套件（验证锁定型任务，生产码零改动）。
//
//  定性：AD-129 六裁全 A（R-1..R-6 均 A），chief 已裁决生效（2026-12-09 HEAD 30dfe09）。
//  机制已在生产码全链闭环；本套件只做回归锁定，禁止改 Sources/。
//
//  测试点分布（三相等式：D-A 4 + 链路 4 = 本套件 8 断言；D-B 4 断言在 ModifyPipelineRegression.swift 追加，
//  全任务合计 12）：
//    D-A 同秒写注入（BaiduPanStorageClient + MockBaiduPanURLProtocol，合成 ETag 第三段 server_mtime 比对）：
//      T-1  同秒写不 panic（server_mtime==基线第三段，size/fs_id 等值，modify 走完）
//      T-2  不丢本地 payload（payload URL 可读 + item_generations count≥1）
//      T-3  漏检钉死（合成 ETag 相等→比对通过→rtype=3 覆盖；412==0；autoFork==0）
//      T-4  防恒真（tamper server_mtime +1s → 翻转 412 分叉路径；412==1；autoFork 触发条件达成）
//    链路验证：
//      T-8  expected_base_etag 透传（Committer 落列后 WAL 读取值 == ModifyItem 基线 etag QUOTED 全等）
//      T-9  mode 映射（expectedETag 非 nil→.replace；nil→.createIfAbsent，双分支各命中）
//      T-10 412+契约命中（meta 不等→throw serverError(412)+isPreconditionFailure==true）
//      T-11 autoFork 不 rethrow（加密通道①：412 经 autoFork 返回分叉对象，调用方收不到原 412）
//
//  夹具三铁律（learnings #60/#62/#86）：
//  ① MockBaiduPanURLProtocol（internal 同 target）+ 本文件 private 副本（#86：存在≠可见）
//  ② vault 键空间隔离前缀 d311_
//  ③ per-test tempDB + defer 清理 db/wal/shm 三件套 + 独立 fixture 临时目录 defer 清理
//

import Foundation
import CryptoKit
import SQLite3
import CloudDriveContracts
import CloudDriveSync
import CloudDrivePersistence
import CloudDriveSupport
import CloudDriveVFS
import CloudDriveCache
@testable import CloudDriveStorage

private struct D311Failure: Error, CustomStringConvertible {
    let description: String
}

// MARK: - BaiduPan 网络层 mock 副本（learnings #86：BaiduPanSyntheticETagRegression 同名助手 private 文件私有）

private func d311MakeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

private func d311BodyParams(of request: URLRequest) -> [String: String] {
    let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
    var params: [String: String] = [:]
    for pair in bodyStr.components(separatedBy: "&") {
        let kv = pair.components(separatedBy: "=")
        if kv.count == 2 { params[kv[0]] = kv[1].removingPercentEncoding ?? kv[1] }
    }
    return params
}

private func d311OK200(_ request: URLRequest) -> HTTPURLResponse {
    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
}

/// 全端点 mock handler（秒传 block_list=[] + create 返回 fs_id/size/mtime/path + search/list/meta 返回元数据）。
/// server_mtime 由参数控制，用于同秒写注入与 +1s 翻转。
private func d311MakeHandler(
    fileName: String, fsID: UInt64, size: UInt64, mtime: UInt64
) -> ((URLRequest) throws -> (HTTPURLResponse, Data)) {
    let fileRemotePath = "/apps/CloudDrive/\(fileName)"
    return { request in
        let url = request.url?.absoluteString ?? ""
        if url.contains("method=precreate") {
            return (d311OK200(request), "{\"errno\":0,\"uploadid\":\"mock_up\",\"return_type\":1,\"block_list\":[]}".data(using: .utf8)!)
        }
        if url.contains("method=create") {
            let p = d311BodyParams(of: request)
            let reqPath = p["path"] ?? fileRemotePath
            let json = "{\"errno\":0,\"fs_id\":\(fsID),\"path\":\"\(reqPath)\",\"size\":\(size),\"mtime\":\(mtime),\"isdir\":0}"
            return (d311OK200(request), json.data(using: .utf8)!)
        }
        if url.contains("method=search") || url.contains("method=list") || url.contains("method=meta") {
            let json = "{\"errno\":0,\"list\":[{\"fs_id\":\(fsID),\"path\":\"\(fileRemotePath)\",\"server_filename\":\"\(fileName)\",\"size\":\(size),\"isdir\":0,\"server_mtime\":\(mtime)}],\"has_more\":0}"
            return (d311OK200(request), json.data(using: .utf8)!)
        }
        return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
    }
}

private func d311NewTempDB(prefix: String) -> URL {
    FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString).db")
}
private func d311CleanupDB(_ url: URL) {
    try? FileManager.default.removeItem(at: url)
    try? FileManager.default.removeItem(at: url.appendingPathExtension("wal"))
    try? FileManager.default.removeItem(at: url.appendingPathExtension("shm"))
}
private func d311MakeClient(vaultID: String, session: URLSession, store: BaiduPanTokenStore) -> BaiduPanStorageClient {
    let config = BaiduPanStorageConfig(appID: "app_1", appKey: "key_1", clientSecret: "secret_1", appFolderName: "CloudDrive")
    return BaiduPanStorageClient(config: config, vaultID: vaultID, session: session, tokenStore: store)
}
private func d311MakeSmallFile(prefix: String) -> URL {
    let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString).bin")
    try? Data(repeating: 0x55, count: 1024).write(to: url)
    return url
}

// MARK: - VFS mode 映射 mock（T-9：记录 storageClient 收到的 mode）

private final class D311ModeStorage: StorageClient {
    let requiresETagForUpdate = true
    var recordedIsReplace: [Bool] = []
    var recordedExpected: [String?] = []
    func listDirectory(path: String) async throws -> [StorageResource] { [] }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {}
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? { nil }
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64, progress: @escaping (Double) -> Void) async throws -> String? { nil }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        try await uploadFile(localURL: localURL, to: remotePath, mode: .createIfAbsent, progress: progress)
    }
    func uploadFile(localURL: URL, to remotePath: String, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        let mode: StorageWriteMode = expectedETag.map { .replace(expectedETag: $0) } ?? .createIfAbsent
        return try await uploadFile(localURL: localURL, to: remotePath, mode: mode, progress: progress)
    }
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        switch mode {
        case .replace(let expected): recordedIsReplace.append(true); recordedExpected.append(expected)
        case .createIfAbsent, .forceOverwrite: recordedIsReplace.append(false); recordedExpected.append(nil)
        }
        return "\"d311-mode-mock\""
    }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {}
    func delete(path: String, expectedETag: String?) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? { nil }
    func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {}
    func exists(path: String) async throws -> Bool { false }
}

// MARK: - VFS 网络监视器 mock（T-9 DirectMappingVFSProvider 夹具）

private final class D311Network: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

// MARK: - ConflictContentAccess 隔离夹具副本（T-11，避免污染 CacheManager.shared）

private final class D311ConflictCache: ConflictContentAccess {
    let basePath: URL
    init(basePath: URL) { self.basePath = basePath }
    func localPath(for fileId: String) -> URL { basePath.appendingPathComponent(fileId) }
}

// MARK: - SQLite 标量助手（T-8，文件私有，与 ModifyPipelineRegression 互不干扰）

private func d311ScalarText(_ handle: OpaquePointer, _ sql: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return "" }
    return stmt.columnText(at: 0)
}
private func d311ScalarOptionalText(_ handle: OpaquePointer, _ sql: String) throws -> String? {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return nil }
    return stmt.columnOptionalText(at: 0)
}
private func d311ScalarInt64(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return 0 }
    return stmt.columnInt64(at: 0)
}

// MARK: - REQ001-D.3.1.1 Same-Second Conflict Regression Suite

@discardableResult
public func runBaiduPanSameSecondConflictRegression() async throws -> Int {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running BaiduPan Same-Second Conflict Regressions (REQ001-D.3.1.1, 8 checks)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件隔离（Integrity/SyntheticETag 先例）
    BaiduPanTokenStore.clearInMemoryTokens()

    var failCount = 0
    var checks = 0
    func verify(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [D311] PASSED: \(name)")
            checks += 1
        } else {
            print("  ❌ [FAIL] [D311] FAILED: \(name)")
            failCount += 1
        }
    }

    // ════════ 共享常量 ════════
    // 合成 ETag 三段：fsID=693789892866840 / size=1024 / server_mtime=1700000000（同秒基线 M）
    let fsID: UInt64 = 693789892866840
    let size: UInt64 = 1024
    let mtimeM: UInt64 = 1_700_000_000          // 同秒基线
    let mtimeMPlus1: UInt64 = 1_700_000_001     // +1s 翻转（防恒真 tamper）
    let baselineEtag = BaiduPanSyntheticETag(fsID: fsID, size: Int64(size), serverMtime: Int64(mtimeM)).stringValue

    // ════════ T-8 + T-2(count)：WAL expected_base_etag 透传 + item_generations 不丢 ════════
    //   机制锚：SyncGenerationCommitter:990 bindOptionalText(expectedBaseETag at:12)
    //          ModifyItem:269 基线 etag 传入 commitGeneration(expectedBaseETag:currentETag:)
    do {
        print("  ▶ T-8/T-2: WAL expected_base_etag passthrough + item_generations preserved")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("d311_wal_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dbURL = root.appendingPathComponent("sync_v2.db")
        let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
        try SyncDatabaseSchema.ensure(on: connection)
        defer { connection.close() }
        let handle = try connection.getHandle()
        let vaultId = "d311-wal"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultId)

        // createFile 一行（modifyContent 走 UPDATE 分支需 sync_items 已存在）
        let createPayload = root.appendingPathComponent("create.bin")
        try Data("d311 create 夹具".utf8).write(to: createPayload)
        let createObjectId = "obj-d311-\(UUID().uuidString)"
        _ = try committer.commitGeneration(
            payloadURL: createPayload, objectId: createObjectId, parentId: nil, name: "doc.txt",
            isDirectory: false, remotePath: "/doc.txt", operationType: "createFile",
            expectedBaseETag: nil, currentETag: nil)

        // modifyContent：expectedBaseETag=QUOTED 合成 ETag（模拟 ModifyItem:269 基线 etag 透传）
        let modifyPayload = root.appendingPathComponent("modify.bin")
        let modifyData = Data("d311 modify 修改后内容 v2".utf8)
        try modifyData.write(to: modifyPayload)
        let modifyReceipt = try committer.commitGeneration(
            payloadURL: modifyPayload, objectId: createObjectId, parentId: nil, name: "doc.txt",
            isDirectory: false, remotePath: "/doc.txt", operationType: "modifyContent",
            expectedBaseETag: baselineEtag, currentETag: baselineEtag)

        // T-8：WAL expected_base_etag 落列值 == 基线 QUOTED etag（字符串全等）
        //   等价于 SyncOperationsWALQueue:673 columnOptionalText(at:11) 读取的同一列
        let storedEtag = try d311ScalarOptionalText(handle,
            "SELECT expected_base_etag FROM sync_operations_wal WHERE operation_id='\(modifyReceipt.operationId)';")
        verify(storedEtag == baselineEtag,
            "T-8: WAL expected_base_etag 透传 == 基线 QUOTED etag（Committer:990 落列 == ModifyItem:269 基线，实际 \(storedEtag ?? "nil")）")

        // T-2：modify 前后 item_generations count≥1 + payload URL 可读（不丢本地 payload）
        let genCount = try d311ScalarInt64(handle,
            "SELECT COUNT(*) FROM item_generations WHERE object_id='\(createObjectId)';")
        let payloadReadable = FileManager.default.fileExists(atPath: modifyPayload.path)
            && (try? Data(contentsOf: modifyPayload)) != nil
        verify(genCount >= 1 && payloadReadable,
            "T-2: 同秒写不丢本地 payload（item_generations count=\(genCount)≥1 + payload URL 可读=\(payloadReadable)）")
    }

    // ════════ T-1/T-3/T-4/T-10：BaiduPanStorageClient 同秒写注入 ════════
    //   机制锚：BaiduPanStorageClient:337-345 .replace→currentETag(path:) 比对，不等→throw serverError(412)
    //          BaiduPanSupport:462 BaiduPanSyntheticETag stringValue="\"bp-<fs_id>-<size>-<server_mtime>\""
    do {
        print("  ▶ T-1/T-3/T-4/T-10: same-second write injection (synthetic ETag 3rd-segment compare)")
        let mockSession = d311MakeMockSession()
        let tempDB = d311NewTempDB(prefix: "d311_ss")
        defer { d311CleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        try store.saveAuthorized(vaultID: "d311_ss", appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        let tempFile = d311MakeSmallFile(prefix: "d311_ss")
        defer { try? FileManager.default.removeItem(at: tempFile) }
        let client = d311MakeClient(vaultID: "d311_ss", session: mockSession, store: store)
        let remotePath = "/same_second.txt"

        // 步骤 1：枚举落库获取 baseline QUOTED etag（mock meta server_mtime=M）
        MockBaiduPanURLProtocol.requestHandler = d311MakeHandler(fileName: "same_second.txt", fsID: fsID, size: size, mtime: mtimeM)
        defer { MockBaiduPanURLProtocol.requestHandler = nil }  // ②b 防跨套件污染：块出口复位（覆盖后续 :304 重赋值）
        let items = try await client.listDirectory(path: "/")
        let listedEtag = items.first(where: { $0.path == remotePath })?.etag
        // 夹具硬守卫（非测试点，不计 check）：baseline etag 必须 == QUOTED 合成值，否则后续 T-1~T-4 无意义
        guard listedEtag == baselineEtag else {
            throw D311Failure(description: "D311 夹具异常：枚举 baseline etag=\(listedEtag ?? "nil") != 合成 QUOTED \(baselineEtag)")
        }

        // T-1 + T-3：同秒写（mock meta 仍 server_mtime=M）→ 合成 ETag 相等→比对通过→rtype=3 覆盖，不 panic、不 412
        var sameSecondThrew = false
        var sameSecond412 = false
        var sameSecondReturnedEtag: String? = nil
        do {
            sameSecondReturnedEtag = try await client.uploadFile(
                localURL: tempFile, to: remotePath, mode: .replace(expectedETag: baselineEtag), progress: { _ in })
        } catch let error as StorageError {
            sameSecondThrew = true
            if case .serverError(let code, _) = error, code == 412 { sameSecond412 = true }
        } catch { sameSecondThrew = true }
        // T-1：同秒写不 panic、modify 流程完整走完（无 fatal/trap，返回 etag）
        verify(!sameSecondThrew && sameSecondReturnedEtag != nil,
            "T-1: 同秒写不 panic（server_mtime==基线第三段，modify 走完返回 etag=\(sameSecondReturnedEtag ?? "nil")）")
        // T-3：漏检钉死——合成 ETag 相等→比对通过→不产生 412、不触发 autoFork（412==0 ⟹ autoFork catch 永不进入 ⟹ autoFork==0）
        verify(!sameSecond412 && sameSecondReturnedEtag != nil,
            "T-3: 漏检钉死（同秒合成 ETag 相等→rtype=3 覆盖；412 抛出==0；autoFork==0）")

        // T-4 + T-10：tamper server_mtime +1s → 合成 ETag 第三段不等 → throw 412（防恒真翻转）
        MockBaiduPanURLProtocol.requestHandler = d311MakeHandler(fileName: "same_second.txt", fsID: fsID, size: size, mtime: mtimeMPlus1)
        defer { MockBaiduPanURLProtocol.requestHandler = nil }  // ②b 防跨套件污染：本段重赋值后块出口复位
        var plus1Threw = false
        var plus1Is412 = false
        var plus1IsPrecondition = false
        do {
            _ = try await client.uploadFile(
                localURL: tempFile, to: remotePath, mode: .replace(expectedETag: baselineEtag), progress: { _ in })
        } catch let error as StorageError {
            plus1Threw = true
            if case .serverError(let code, let msg) = error {
                if code == 412 { plus1Is412 = true }
                _ = msg
                plus1IsPrecondition = error.isPreconditionFailure
            }
        } catch { plus1Threw = true }
        // T-4：防恒真（learnings #63）——tamper +1s 必须翻转为 412 分叉路径（412==1；autoFork 触发条件 isPreconditionFailure 达成 == autoFork==1）
        verify(plus1Threw && plus1Is412 && plus1IsPrecondition,
            "T-4: 防恒真 tamper +1s→翻转 412 分叉路径（412 抛出==1；isPreconditionFailure 达成 ⟹ autoFork==1，由 T-11 行为证明）")
        // T-10：412+契约命中——meta 不等→throw StorageError.serverError(412)+isPreconditionFailure==true
        verify(plus1Is412 && plus1IsPrecondition,
            "T-10: 412+契约命中（StorageError.serverError(412) + isPreconditionFailure==true，StorageError.swift:46-49 契约）")
    }

    // ════════ T-9：mode 映射（DirectMappingVFSProvider：expectedETag 非 nil→.replace；nil→.createIfAbsent）════════
    //   机制锚：DirectMappingVFSProvider:336-341（与 EncryptedVFSProvider:318-323 同构）
    do {
        print("  ▶ T-9: mode mapping (expectedETag!=nil→.replace; nil→.createIfAbsent)")
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("d311_mode_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }
        let database = VFSDatabase(vaultId: "d311-mode", directory: root.appendingPathComponent("vfs"))
        try database.initialize(vaultId: "d311-mode", basePath: "/dav")
        let sync = SyncManager(service: SyncService(
            vaultId: "d311-mode",
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("sync.json"), vaultId: "d311-mode"),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.json")),
            networkMonitor: D311Network(),
            automaticallyProcessesQueue: false,
            notifiesFileProvider: false))
        let cacheService = CacheService(storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("files")),
            metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("cache.json")),
            notifier: CacheNotificationService(vaultId: "d311-mode"),
            syncManager: sync,
            maximumCacheSize: 1024 * 1024)
        let cache = CacheManager(service: cacheService)
        let storage = D311ModeStorage()
        let direct = DirectMappingVFSProvider(vaultId: "d311-mode", storagePath: "/dav", storageClient: storage,
            database: database, syncManager: sync, cacheManager: cache, operationManager: FileOperationTracker())
        let localFile = d311MakeSmallFile(prefix: "d311_mode")
        defer { try? FileManager.default.removeItem(at: localFile) }

        // 分支 A：expectedETag 非 nil → .replace(expectedETag:)（mode 在 storageClient 调用时记录，VFS 成功路径与否不影响记录）
        storage.recordedIsReplace.removeAll(); storage.recordedExpected.removeAll()
        do { _ = try await direct.uploadFile(localURL: localFile, name: "a.txt", parentId: "ROOT", expectedETag: baselineEtag) } catch {}
        // recordedExpected 为 [String?]，.first 是 String??——用 count+下标 避免双 Optional 陷阱
        let replaceHit = storage.recordedIsReplace.count == 1 && storage.recordedIsReplace[0] == true
            && storage.recordedExpected.count == 1 && storage.recordedExpected[0] == baselineEtag

        // 分支 B：expectedETag nil → .createIfAbsent（非 .replace）
        storage.recordedIsReplace.removeAll(); storage.recordedExpected.removeAll()
        do { _ = try await direct.uploadFile(localURL: localFile, name: "b.txt", parentId: "ROOT", expectedETag: nil) } catch {}
        let createIfAbsentHit = storage.recordedIsReplace.count == 1 && storage.recordedIsReplace[0] == false
            && storage.recordedExpected.count == 1 && storage.recordedExpected[0] == nil

        verify(replaceHit && createIfAbsentHit,
            "T-9: mode 映射双分支各命中（非 nil→.replace(\(baselineEtag))=\(replaceHit)；nil→.createIfAbsent=\(createIfAbsentHit)）")
    }

    // ════════ T-11：autoFork 不 rethrow（加密通道①）════════
    //   机制锚：EncryptedVFSProvider:337 捕获 isPreconditionFailure → :360 if case .replace=mode 门限 → :364 autoForkOnPreconditionFailure
    //          SyncConflictResolver:226 返回 downloadedETag（成功不 rethrow 412，失败才 rethrow）
    do {
        print("  ▶ T-11: autoFork does not rethrow (encrypted channel ①)")
        let forkVaultId = "d311-fork-\(UUID().uuidString.prefix(8))"
        let forkVaultDir = CloudDrivePaths.vaultDirectory(for: forkVaultId)
        defer { try? FileManager.default.removeItem(at: forkVaultDir) }
        let forkService = SyncService(vaultId: forkVaultId, automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let syncManager = SyncManager(service: forkService)

        let cacheBase = FileManager.default.temporaryDirectory.appendingPathComponent("d311_forkcache_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: cacheBase, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: cacheBase) }
        let originalFileId = "file_d311_\(UUID().uuidString.prefix(8))"
        let originalLocalPath = cacheBase.appendingPathComponent("original.txt").path
        try Data("d311 本地修改内容 v3 — 尚未上传成功".utf8).write(to: URL(fileURLWithPath: originalLocalPath))
        try syncManager.updateMetadataPersistent(FileMetadata(
            fileId: originalFileId, name: "doc.txt", parentId: "ROOT", isDirectory: false,
            syncStatus: .conflict, localPath: originalLocalPath, remotePath: "/vault/d/AA/cipher.c9r",
            size: 30, localModifiedAt: Date()))

        let mockCache = D311ConflictCache(basePath: cacheBase)
        // downloadConflict 闭包（加密分支）：模拟下载+解密远端新版本，写入 dest 返回新 ETag
        let downloadConflict: (String, String, URL) async throws -> String? = { _, _, dest in
            try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data("d311 远端新版本内容 v2".utf8).write(to: dest)
            return "\"bp-693789892866840-1024-1700000001\""
        }

        let resolver = SyncConflictResolver()
        var caught412 = 0
        var returnedNonNil = false
        do {
            let forkedETag = try await resolver.autoForkOnPreconditionFailure(
                fileId: originalFileId, storageClient: LocalStorageClient(), isEncrypted: true,
                vaultId: forkVaultId, downloadConflict: downloadConflict,
                syncManager: syncManager, cacheManager: mockCache)
            returnedNonNil = forkedETag != nil
        } catch let error as StorageError {
            if case .serverError(let code, _) = error, code == 412 { caught412 += 1 }
        } catch { /* 非 412 错误不计入 412 计数 */ }
        // T-11：autoFork 不 rethrow——调用方收不到原 412（catch 412==0），返回分叉对象（!=nil）
        verify(caught412 == 0 && returnedNonNil,
            "T-11: autoFork 不 rethrow 加密通道①（catch 412==0=\(caught412==0)；返回值!=nil=\(returnedNonNil)）")
    }

    // ── 出口汇总（三相等式：本套件 8 断言）──
    if failCount > 0 {
        print("❌ [D311] FAILED: \(failCount) check(s) failed")
        throw D311Failure(description: "REQ001-D.3.1.1 same-second conflict regression failed: \(failCount) check(s)")
    }
    print("✅ [D311] All T-1/T-2/T-3/T-4/T-8/T-9/T-10/T-11 checks passed (8 assertions)")
    return checks
}
