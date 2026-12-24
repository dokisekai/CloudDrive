//
//  SyncSaveAcceptanceWALRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-C.4.7「新建经 WAL 提交后远端可见」（G-B.10 端到端闭环腿）回归套件（AD-165 方案 B）。
//  验证锁定型：生产码机制全在链（Sources/ 零改动），本套件组合既有 WAL 基建 + Baidu mock 基建，
//  断言 createFile/createDir 经 WAL 登记 → processPendingOperations（flag 门控 processWALQueueAsync）
//  → storageClient 真实网络执行 → mock 远端可见 → recordWALSuccess 状态翻转 完整端到端。
//
//  蓝图 §7 T-1~T-16（全二元判定，三相等式口径：静态==运行==声明=19 checks）：
//  ── 静态锚（编译期 grep，防机制漂移）──
//    T-1   useSyncV2Scheduling flag 存在且默认 false（SyncService.swift:59）
//    T-2   Execution .upload expectedETag=nil 走 createIfAbsent（SyncService+Execution.swift:155）
//    T-3   Committer createFile expectedBaseETag=nil=If-None-Match 语义（SyncGenerationCommitter.swift:63）
//    T-4   mapOperation createFile→.upload 路由（SyncService+WALExecution.swift:38）
//    T-5   recordWALSuccess phase='succeeded'（SyncOperationsWALQueue.swift）
//    T-6   MockBaiduPanURLProtocol internal 跨文件可见（BaiduPanRegression.swift:24）
//  ── 动态断言（运行期，端到端可见性核心；子句①）──
//    T-7   createFile WAL 登记后 phase='committed'
//    T-7b  createFile WAL expected_base_etag IS NULL（S01 防重=If-None-Match:* 语义，子句②合并 R-4/R-5）
//    T-8   processPendingOperations 后 mock 捕获 method=create + isdir=0（远端可见，子句①）
//    T-8b  捕获请求 path==请求路径（远端可见=path 回写，R-1=A）
//    T-9   createFile WAL phase='succeeded'（消费成功）
//    T-10  sync_items.sync_status='synced'
//    T-10b sync_items.etag 非空（远端确认回写）
//    T-11  generation is_dirty=0（远端确认）
//    T-12  createDir mock 捕获 method=create + isdir=1（文件夹双形态，子句①）
//    T-13  createDir WAL phase='succeeded'
//    T-14  createDir sync_items.sync_status='synced'
//  ── 防恒真 tamper（教训 #219/#63，必红设计）──
//    T-15  mock create 响应 path≠请求路径 → 412 → phase='blocked'（非 'succeeded'）
//    T-16  不调 processPendingOperations（WAL 不消费）→ phase 保持 'committed'（非 'succeeded'）
//
//  夹具三铁律（§5.2，复用既有基建零新增）：
//  1. MockBaiduPanURLProtocol（BaiduPanRegression.swift:24，internal 同 target 跨文件可见）+ 本地 makeMockSession 副本
//  2. 临时 sync_v2.db（SyncDatabaseOpener + SyncDatabaseSchema，经 service.syncDatabase 共享）
//  3. vault UUID 键空间隔离（防多用例/多套件串库）
//
//  防吞并（R-8）：DEF-208/D.9.1/H.9.1/C.4.1✅/A.3.2✅/DEF-196 全禁吞并——只测正向 create 成功远端可见。
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
@testable import CloudDriveSync
import CloudDriveStorage

private struct SyncSaveAcceptanceWALFailure: Error, CustomStringConvertible {
    let description: String
}

// MARK: - scalar 助手（与 DeleteTombstoneWALRegression 同范式，fileprivate 供本套件复用）

private func scalarInt64(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return 0 }
    return stmt.columnInt64(at: 0)
}
private func scalarText(_ handle: OpaquePointer, _ sql: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return "" }
    return stmt.columnText(at: 0)
}
private func scalarOptText(_ handle: OpaquePointer, _ sql: String) throws -> String? {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return nil }
    return stmt.columnOptionalText(at: 0)
}

// MARK: - 本地 makeMockSession 副本（BaiduPanRegression.swift:78 同名助手为 private 文件私有，跨文件不可见）

private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - stub NetworkMonitor（与 MoveWALStubNetwork 同范式，避免 NetworkMonitorService.shared 副作用）

private final class SyncSaveAcceptanceStubNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

// MARK: - create 请求捕获盒（mock 远端可见性断言源，R-1=A：捕获真实 create 请求 path/fs_id 回写）

/// 线程安全捕获盒：MockBaiduPanURLProtocol requestHandler 闭包跨线程调用，记录 method=create 请求的
/// path 与 isdir 形态。断言「远端可见」=mock 真实收到 create 请求并返回（非 recordWALSuccess 模拟）。
private final class CreateCaptureBox: @unchecked Sendable {
    var fileCreatePath: String?
    var dirCreatePath: String?
    let lock = NSLock()
}

/// REQ001-C.4.7 新建经 WAL 提交后远端可见回归入口（由 main.swift 两处注册块调用）。
public func runSyncSaveAcceptanceWALRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw SyncSaveAcceptanceWALFailure(description: description) }
        checks += 1
        print("  [SyncSaveAcceptance-WAL] PASSED: \(description)")
    }

    print("\n[SyncSaveAcceptance-WAL] Running SyncSaveAcceptance WAL Regressions (REQ001-C.4.7, G-B.10)")

    // ════════════════════════════════════════════════════════════════════════
    // §7.1 静态锚（编译期 grep，防机制漂移）—— T-1 ~ T-6
    // ════════════════════════════════════════════════════════════════════════

    let syncServiceSrc = try String(contentsOfFile: "Sources/CloudDriveSync/SyncService.swift", encoding: .utf8)
    let executionSrc = try String(contentsOfFile: "Sources/CloudDriveSync/SyncService+Execution.swift", encoding: .utf8)
    let committerSrc = try String(contentsOfFile: "Sources/CloudDriveSync/Queue/SyncGenerationCommitter.swift", encoding: .utf8)
    let walExecSrc = try String(contentsOfFile: "Sources/CloudDriveSync/SyncService+WALExecution.swift", encoding: .utf8)
    let walQueueSrc = try String(contentsOfFile: "Sources/CloudDriveSync/Queue/SyncOperationsWALQueue.swift", encoding: .utf8)
    let baiduRegressionSrc = try String(contentsOfFile: "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanRegression.swift", encoding: .utf8)

    // ── T-1：useSyncV2Scheduling flag 存在且默认 false（SyncService.swift:59 A18）──
    try expect(syncServiceSrc.contains("public var useSyncV2Scheduling: Bool = false"),
               "T-1: useSyncV2Scheduling flag 存在且默认 false（SyncService.swift:59，WAL 门控入口段2）")

    // ── T-2：Execution .upload expectedETag=nil 走 createIfAbsent（SyncService+Execution.swift:155 A16）──
    try expect(executionSrc.contains("mode: .createIfAbsent"),
               "T-2: Execution .upload expectedETag=nil 走 createIfAbsent（If-None-Match:* 语义入口，段5）")

    // ── T-3：Committer createFile expectedBaseETag=nil=If-None-Match 语义（SyncGenerationCommitter.swift:63 A7）──
    try expect(committerSrc.contains("createFile 传 nil = If-None-Match 语义"),
               "T-3: Committer createFile expectedBaseETag=nil=If-None-Match 语义（SyncGenerationCommitter.swift:63，段1 S01 防重源）")

    // ── T-4：mapOperation createFile→.upload 路由（SyncService+WALExecution.swift:38 A12）──
    try expect(walExecSrc.contains("case \"createFile\", \"modifyContent\":"),
               "T-4: mapOperation createFile→.upload 路由（SyncService+WALExecution.swift:38，段4 非加密分流）")

    // ── T-5：recordWALSuccess phase='succeeded'（SyncOperationsWALQueue.swift A10）──
    try expect(walQueueSrc.contains("SET phase = 'succeeded'"),
               "T-5: recordWALSuccess phase='succeeded'（SyncOperationsWALQueue.swift，段7 状态翻转终态）")

    // ── T-6：MockBaiduPanURLProtocol internal 跨文件可见（BaiduPanRegression.swift:24 A24）──
    try expect(baiduRegressionSrc.contains("final class MockBaiduPanURLProtocol: URLProtocol"),
               "T-6: MockBaiduPanURLProtocol internal 跨文件可见（BaiduPanRegression.swift:24，夹具铁律1 基建）")

    // ════════════════════════════════════════════════════════════════════════
    // §7.2 动态断言（端到端可见性核心）—— T-7 ~ T-14
    // ════════════════════════════════════════════════════════════════════════

    // ── T-7~T-11：createFile 端到端（登记→flag 门控消费→mock 远端可见→状态翻转）──
    //   链路：Committer commitGeneration(createFile,nil) → service.useSyncV2Scheduling=true
    //   → processPendingOperations → drainPendingOperations → processWALQueueAsync
    //   → nextReadyWAL(committed) → claimWAL(sending) → processWALItem → mapOperation(.upload)
    //   → processQueueItem → storageClient.uploadFile(mode:.createIfAbsent) → mock 捕获 create
    //   → recordWALSuccess(succeeded + synced + etag + is_dirty=0)
    do {
        let vault = "c47-file-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }

        // 夹具：mock session + token store + BaiduPanStorageClient（direct 形态，R-6=A）
        let mockSession = makeMockSession()
        let tokenDB = FileManager.default.temporaryDirectory.appendingPathComponent("c47-file-tok-\(UUID().uuidString).db")
        defer {
            try? FileManager.default.removeItem(at: tokenDB)
            try? FileManager.default.removeItem(at: tokenDB.appendingPathExtension("wal"))
            try? FileManager.default.removeItem(at: tokenDB.appendingPathExtension("shm"))
        }
        let store = BaiduPanTokenStore(dbURL: tokenDB)
        try store.saveAuthorized(vaultID: vault, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        let baiduConfig = BaiduPanStorageConfig(appFolderName: "CloudDrive")
        let baiduClient = BaiduPanStorageClient(config: baiduConfig, vaultID: vault, session: mockSession, tokenStore: store)

        let capture = CreateCaptureBox()
        let logicalRemotePath = "/c47-wal-file.txt"
        let resolvedRemotePath = "/apps/CloudDrive/c47-wal-file.txt"

        // mock handler：createIfAbsent 文件创建全链（exists 探测 not-found + precreate/locateupload/superfile2/create）
        // 对齐 BaiduPanCreatePipeline T-8 既有证伪形态（meta/list=-9 → exists=false → createIfAbsent 放行）
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            // exists 预探测：method=meta/search/list → not-found（createIfAbsent 放行，A.3.1 requiresETagForUpdate=false A23）
            if url.contains("method=meta") || url.contains("method=search") {
                return (ok, "{\"errno\":-9,\"errmsg\":\"file not found\"}".data(using: .utf8)!)
            }
            if url.contains("method=list") {
                return (ok, "{\"errno\":-9,\"errmsg\":\"file not found\"}".data(using: .utf8)!)
            }
            // 分片上传链
            if url.contains("method=precreate") {
                return (ok, "{\"errno\":0,\"uploadid\":\"mock_up_c47f\",\"return_type\":1,\"block_list\":[0]}".data(using: .utf8)!)
            }
            if url.contains("method=locateupload") {
                return (ok, "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!)
            }
            if url.contains("superfile2") {
                return (ok, "{\"errno\":0,\"md5\":\"mock_slice_c47f\"}".data(using: .utf8)!)
            }
            // create（文件合并）→ errno=0 + path==请求路径（D-03a 校验通过）+ 捕获
            if url.contains("method=create") {
                let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                if bodyStr.contains("isdir=0") {
                    var reqPath = resolvedRemotePath
                    for p in bodyStr.components(separatedBy: "&") {
                        let kv = p.components(separatedBy: "=")
                        if kv.count == 2 && kv[0] == "path" {
                            reqPath = kv[1].removingPercentEncoding ?? kv[1]
                        }
                    }
                    capture.lock.lock(); capture.fileCreatePath = reqPath; capture.lock.unlock()
                    let json = "{\"errno\":0,\"fs_id\":77001,\"path\":\"\(reqPath)\",\"size\":1024,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                    return (ok, json)
                }
            }
            return (ok, "{\"errno\":0}".data(using: .utf8)!)
        }

        // SyncService 装配：vault-scoped（syncDatabase/vaultId 非 nil，R-3=A）+ flag 门控 + configure 注入
        let service = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: FileManager.default.temporaryDirectory.appendingPathComponent("c47-file-meta-\(UUID().uuidString).json"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: FileManager.default.temporaryDirectory.appendingPathComponent("c47-file-queue-\(UUID().uuidString).json")),
            networkMonitor: SyncSaveAcceptanceStubNetwork(),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        service.useSyncV2Scheduling = true   // 段2 flag 门控（A18，默认 false 必须显式置 true）
        service.configure(storageClient: baiduClient, vfs: nil)   // 段5 direct 形态 vfs:nil（A19）
        guard let svcDb = service.syncDatabase else { throw SyncSaveAcceptanceWALFailure(description: "T-7: service.syncDatabase==nil（vault-scoped 未打开）") }
        let svcHandle = try svcDb.getHandle()

        // Committer 登记 createFile WAL（段1 A6 四写事务，expectedBaseETag=nil=If-None-Match A7）
        let payloadURL = FileManager.default.temporaryDirectory.appendingPathComponent("c47-file-payload-\(UUID().uuidString).bin")
        try Data(repeating: 0x55, count: 1024).write(to: payloadURL)
        let committer = SyncGenerationCommitter(syncDatabase: svcDb, vaultId: vault)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/c47/file.txt",
            parentId: nil, name: "file.txt", isDirectory: false, remotePath: logicalRemotePath,
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)

        // T-7：createFile WAL 登记后 phase=='committed'（段1 Committer 显式 phase='committed' 非 DEFAULT 'prepared'）
        try expect(try scalarText(svcHandle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile';") == "committed",
                   "T-7: createFile WAL 登记后 phase=='committed'（段1 Committer 四写事务，phase 显式 'committed'）")
        // T-7b：expected_base_etag IS NULL（S01 防重=If-None-Match:* 语义，子句②合并 R-4/R-5）
        try expect(try scalarOptText(svcHandle, "SELECT expected_base_etag FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile';") == nil,
                   "T-7b: createFile WAL expected_base_etag IS NULL（S01 防重=If-None-Match:* 语义，子句②合并 R-4/R-5，A.3.2✅ 引用不重测）")

        // 触发消费：processPendingOperations → drainPendingOperations → processWALQueueAsync（段2-7 全链，R-3=A flag 门控）
        await service.processPendingOperations()

        // T-8：mock 捕获 method=create + isdir=0（远端可见，子句①核心——createFile 经 WAL 消费走 storageClient 真实网络执行非 recordWALSuccess 模拟）
        try expect(capture.fileCreatePath != nil,
                   "T-8: mock 捕获 method=create + isdir=0 请求（远端可见，子句①——经 WAL 消费→storageClient.uploadFile 真实网络执行）")
        // T-8b：捕获请求 path==请求路径（远端可见=path 回写二元判定，R-1=A）
        try expect(capture.fileCreatePath == resolvedRemotePath,
                   "T-8b: 捕获请求 path==请求路径（远端可见=path 回写二元判定，R-1=A，D-03a post-create 校验通过）")
        // T-9：createFile WAL phase=='succeeded'（消费成功，段7 recordWALSuccess）
        try expect(try scalarText(svcHandle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile';") == "succeeded",
                   "T-9: createFile WAL phase=='succeeded'（消费成功，段7 recordWALSuccess 状态翻转）")
        // T-10：sync_items.sync_status=='synced'（A10 状态翻转）
        try expect(try scalarText(svcHandle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='/c47/file.txt';") == "synced",
                   "T-10: sync_items.sync_status=='synced'（段7 recordWALSuccess 状态翻转）")
        // T-10b：sync_items.etag 非空（远端确认合成 ETag 回写，D-01 bp-<fs_id>-<size>-<mtime>）
        try expect(try scalarOptText(svcHandle, "SELECT etag FROM sync_items WHERE vault_id='\(vault)' AND object_id='/c47/file.txt';") != nil,
                   "T-10b: sync_items.etag 非空（远端确认合成 ETag 回写，D-01 bp-<fs_id>-<size>-<mtime>）")
        // T-11：generation is_dirty==0（远端确认，段7 generation 清洁翻转）
        try expect(try scalarInt64(svcHandle, "SELECT is_dirty FROM item_generations WHERE vault_id='\(vault)' AND object_id='/c47/file.txt';") == 0,
                   "T-11: generation is_dirty==0（远端确认，段7 generation 清洁翻转）")
    }

    // ── T-12~T-14：createDir 端到端（文件夹双形态，子句①）──
    //   链路：Committer commitGeneration(createDir,nil) → processWALQueueAsync
    //   → mapOperation(createDir→.createDirectory) → processQueueItem → storageClient.createDirectory
    //   → api.createFolder(method=create+isdir=1) → mock 捕获 → recordWALSuccess(succeeded+synced)
    do {
        let vault = "c47-dir-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }

        let mockSession = makeMockSession()
        let tokenDB = FileManager.default.temporaryDirectory.appendingPathComponent("c47-dir-tok-\(UUID().uuidString).db")
        defer {
            try? FileManager.default.removeItem(at: tokenDB)
            try? FileManager.default.removeItem(at: tokenDB.appendingPathExtension("wal"))
            try? FileManager.default.removeItem(at: tokenDB.appendingPathExtension("shm"))
        }
        let store = BaiduPanTokenStore(dbURL: tokenDB)
        try store.saveAuthorized(vaultID: vault, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        let baiduConfig = BaiduPanStorageConfig(appFolderName: "CloudDrive")
        let baiduClient = BaiduPanStorageClient(config: baiduConfig, vaultID: vault, session: mockSession, tokenStore: store)

        let capture = CreateCaptureBox()
        let logicalDirPath = "/c47-wal-dir"
        let resolvedDirPath = "/apps/CloudDrive/c47-wal-dir"

        // mock handler：createDirectory 直调 createFolder（method=create+isdir=1，无 exists 预探测）
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.contains("method=create") {
                let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                if bodyStr.contains("isdir=1") {
                    var reqPath = resolvedDirPath
                    for p in bodyStr.components(separatedBy: "&") {
                        let kv = p.components(separatedBy: "=")
                        if kv.count == 2 && kv[0] == "path" {
                            reqPath = kv[1].removingPercentEncoding ?? kv[1]
                        }
                    }
                    capture.lock.lock(); capture.dirCreatePath = reqPath; capture.lock.unlock()
                    let json = "{\"errno\":0,\"fs_id\":88001,\"path\":\"\(reqPath)\",\"isdir\":1,\"mtime\":1700000000}".data(using: .utf8)!
                    return (ok, json)
                }
            }
            return (ok, "{\"errno\":0}".data(using: .utf8)!)
        }

        let service = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: FileManager.default.temporaryDirectory.appendingPathComponent("c47-dir-meta-\(UUID().uuidString).json"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: FileManager.default.temporaryDirectory.appendingPathComponent("c47-dir-queue-\(UUID().uuidString).json")),
            networkMonitor: SyncSaveAcceptanceStubNetwork(),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        service.useSyncV2Scheduling = true
        service.configure(storageClient: baiduClient, vfs: nil)
        guard let svcDb = service.syncDatabase else { throw SyncSaveAcceptanceWALFailure(description: "T-12: service.syncDatabase==nil（vault-scoped 未打开）") }
        let svcHandle = try svcDb.getHandle()

        // Committer 登记 createDir WAL（段1，createDir 无 payload 语义但 commitGeneration 接受 payloadURL）
        let payloadURL = FileManager.default.temporaryDirectory.appendingPathComponent("c47-dir-payload-\(UUID().uuidString).bin")
        try Data("dir-placeholder".utf8).write(to: payloadURL)
        let committer = SyncGenerationCommitter(syncDatabase: svcDb, vaultId: vault)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/c47/dir",
            parentId: nil, name: "dir", isDirectory: true, remotePath: logicalDirPath,
            operationType: "createDir", expectedBaseETag: nil, currentETag: nil)

        await service.processPendingOperations()

        // T-12：mock 捕获 method=create + isdir=1（文件夹双形态，子句①）
        try expect(capture.dirCreatePath != nil,
                   "T-12: mock 捕获 method=create + isdir=1 请求（文件夹双形态远端可见，子句①——createDir 经 WAL 消费→storageClient.createDirectory 真实网络执行）")
        // T-13：createDir WAL phase=='succeeded'（消费成功）
        try expect(try scalarText(svcHandle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createDir';") == "succeeded",
                   "T-13: createDir WAL phase=='succeeded'（消费成功，段7 recordWALSuccess）")
        // T-14：createDir sync_items.sync_status=='synced'（A10 状态翻转）
        try expect(try scalarText(svcHandle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='/c47/dir';") == "synced",
                   "T-14: createDir sync_items.sync_status=='synced'（段7 recordWALSuccess 状态翻转）")
    }

    // ════════════════════════════════════════════════════════════════════════
    // §7.3 防恒真 tamper（必红设计，教训 #219/#63）—— T-15 ~ T-16
    // ════════════════════════════════════════════════════════════════════════

    // ── T-15：mock create 响应 path≠请求路径 → 412 → phase='blocked'（非 'succeeded'，防恒真必红）──
    //   证伪：若 create 不走 D-03a post-create path 校验（或 isConflict 断链），phase 会误翻 'succeeded'→本断言红。
    //   对齐 BaiduPanCreatePipeline T-7 既有证伪形态（path≠请求 → serverError(412) → isConflict → recordWALFailure blocked）。
    //   边界：DEF-208 create 侧 412 无分叉副本——本任务禁吞并（R-8），仅验 phase='blocked' 正向锁定。
    do {
        let vault = "c47-tamper15-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }

        let mockSession = makeMockSession()
        let tokenDB = FileManager.default.temporaryDirectory.appendingPathComponent("c47-t15-tok-\(UUID().uuidString).db")
        defer {
            try? FileManager.default.removeItem(at: tokenDB)
            try? FileManager.default.removeItem(at: tokenDB.appendingPathExtension("wal"))
            try? FileManager.default.removeItem(at: tokenDB.appendingPathExtension("shm"))
        }
        let store = BaiduPanTokenStore(dbURL: tokenDB)
        try store.saveAuthorized(vaultID: vault, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        let baiduConfig = BaiduPanStorageConfig(appFolderName: "CloudDrive")
        let baiduClient = BaiduPanStorageClient(config: baiduConfig, vaultID: vault, session: mockSession, tokenStore: store)

        // mock：create 返回 path≠请求路径（服务端擅自重命名）→ D-03a 校验触发 412
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.contains("method=meta") || url.contains("method=search") || url.contains("method=list") {
                return (ok, "{\"errno\":-9,\"errmsg\":\"file not found\"}".data(using: .utf8)!)
            }
            if url.contains("method=precreate") {
                return (ok, "{\"errno\":0,\"uploadid\":\"mock_up_t15\",\"return_type\":1,\"block_list\":[0]}".data(using: .utf8)!)
            }
            if url.contains("method=locateupload") {
                return (ok, "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!)
            }
            if url.contains("superfile2") {
                return (ok, "{\"errno\":0,\"md5\":\"mock_slice_t15\"}".data(using: .utf8)!)
            }
            if url.contains("method=create") {
                let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                if bodyStr.contains("isdir=0") {
                    // 响应 path≠请求路径（服务端重命名）→ D-03a → serverError(412)
                    let json = "{\"errno\":0,\"fs_id\":99001,\"path\":\"/apps/CloudDrive/c47-tamper (冲突副本).txt\",\"size\":1024,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                    return (ok, json)
                }
            }
            return (ok, "{\"errno\":0}".data(using: .utf8)!)
        }

        let service = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: FileManager.default.temporaryDirectory.appendingPathComponent("c47-t15-meta-\(UUID().uuidString).json"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: FileManager.default.temporaryDirectory.appendingPathComponent("c47-t15-queue-\(UUID().uuidString).json")),
            networkMonitor: SyncSaveAcceptanceStubNetwork(),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        service.useSyncV2Scheduling = true
        service.configure(storageClient: baiduClient, vfs: nil)
        guard let svcDb = service.syncDatabase else { throw SyncSaveAcceptanceWALFailure(description: "T-15: service.syncDatabase==nil") }
        let svcHandle = try svcDb.getHandle()

        let payloadURL = FileManager.default.temporaryDirectory.appendingPathComponent("c47-t15-payload-\(UUID().uuidString).bin")
        try Data(repeating: 0x55, count: 1024).write(to: payloadURL)
        let committer = SyncGenerationCommitter(syncDatabase: svcDb, vaultId: vault)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/c47/t15.txt",
            parentId: nil, name: "t15.txt", isDirectory: false, remotePath: "/c47-tamper.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)

        await service.processPendingOperations()

        // phase=='blocked'（412→isConflict→recordWALFailure(conflict:true)→phase='blocked'+errorCode='conflict'，DEF-208 边界：无分叉副本）
        let phase = try scalarText(svcHandle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile';")
        try expect(phase == "blocked",
                   "T-15: mock path≠请求 → 412 → phase=='blocked'（非 'succeeded'，防恒真必红——D-03a post-create 校验+isConflict 断链在场，DEF-208 边界禁吞并）")
    }

    // ── T-16：不调 processPendingOperations（WAL 不消费）→ phase 保持 'committed'（非 'succeeded'，防恒真必红）──
    //   证伪：若 processPendingOperations 未真实驱动 WAL 消费（或 flag 门控断链），phase 会误翻 'succeeded'→本断言红。
    do {
        let vault = "c47-tamper16-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }

        // 不配置 storageClient / 不调 processPendingOperations——WAL 行登记后滞留 committed
        let service = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: FileManager.default.temporaryDirectory.appendingPathComponent("c47-t16-meta-\(UUID().uuidString).json"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: FileManager.default.temporaryDirectory.appendingPathComponent("c47-t16-queue-\(UUID().uuidString).json")),
            networkMonitor: SyncSaveAcceptanceStubNetwork(),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        service.useSyncV2Scheduling = true   // flag=true 但不调 processPendingOperations → WAL 不消费
        guard let svcDb = service.syncDatabase else { throw SyncSaveAcceptanceWALFailure(description: "T-16: service.syncDatabase==nil") }
        let svcHandle = try svcDb.getHandle()

        let payloadURL = FileManager.default.temporaryDirectory.appendingPathComponent("c47-t16-payload-\(UUID().uuidString).bin")
        try Data(repeating: 0x55, count: 1024).write(to: payloadURL)
        let committer = SyncGenerationCommitter(syncDatabase: svcDb, vaultId: vault)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/c47/t16.txt",
            parentId: nil, name: "t16.txt", isDirectory: false, remotePath: "/c47-tamper16.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)

        // 不调 processPendingOperations——WAL 行应滞留 phase='committed'
        let phase = try scalarText(svcHandle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile';")
        try expect(phase == "committed",
                   "T-16: 不调 processPendingOperations → phase=='committed'（非 'succeeded'，防恒真必红——WAL 消费真实依赖 processPendingOperations 驱动）")
    }

    print("[SyncSaveAcceptance-WAL] All \(checks) checks passed (REQ001-C.4.7, G-B.10)")
}
