//
//  BaiduPanRateLimitRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-A.2.8 回归：限流退避策略 min(300,2^n)（AD-43 九裁决落地）
//
//  被测系统：
//    - BaiduPanErrorMapping.map/isTransient/retryAfter（CloudDriveStorage 映射层，case 6 新增）
//    - SyncService.computeRetryDelay（CloudDriveSync Replay 层纯函数，@testable 可达）
//    - SyncService.isPermanentError（既有分类函数，retryCount>=10 上限挂起兜底）
//    - OfflineSyncQueue（真实 SQLite 队列：recordFailure/nextAttemptAt/挂起不删除语义）
//
//  断言清单（分析 §6 逐条，AD-43 适配：retryAfter(error) 签名 / isTransient 不含 500 /
//  errno=6 令牌 [errno:6] / APIClient 层零退避 C-1 / T-25·26 skip-on-A.2.6-merge）：
//    T-1  map(31034,nil) → serverError 429 含「频控」（AC-3a）
//    T-2  map(20012,nil) → serverError 429（与 31034 同待遇，AC-3b）
//    T-3  map(6,nil) → serverError 503 + message 含硬令牌「[errno:6]」+ DRM 语义，
//         且不含 default 文案「百度网盘错误 [6]」（G-1 缺口闭合，DR1-02）
//    T-4  map(-6,nil) → authenticationFailed（负 6=认证失败，与正 6 DRM 防混淆）
//    T-5  isTransient(serverError 429) == true
//    T-6  isTransient(serverError 503) == true
//    T-7  isTransient(serverError 500) == false（AD-43 R-1：不含 500，500 走 retryCount>=10 兜底）
//    T-8  isTransient(serverError 400) == false
//    T-9  isTransient(.notFound) == false
//    T-10 isTransient(.authenticationFailed) == false（鉴权走 isAuthError 通道）
//    T-11 retryAfter(map(6,nil)) == 600（T-11a）；
//         retryAfter(map(6,errmsg:"xyz")) == 600（T-11b：errmsg 非空 round-trip，AD-43 R-2 硬约束）
//    T-12 retryAfter(map(31034,nil)) == nil（走默认 min(300,2^n)）
//    T-13 retryAfter(map(20012,nil)) == nil
//    T-14 retryAfter(map(111,nil)) == nil（111 退避归 A.2.6 APIClient 层）
//    T-15 computeRetryDelay(rc=0..9, 31034) 序列 == [2,4,8,16,32,64,128,256,256,256]
//         （既有公式指数 cap=8 → 平台 256s ≤ min(300,·) 名义上限；蓝本 […,300,300] 失真勘误=impl-notes D-7）
//    T-16 computeRetryDelay(rc=0..9, errno=6) 全程 == 600 ≥600（AC-4b 公式 max(600,min(300,2^n))）
//    T-17 errno=6 首次退避（rc=0）≥600s（AC-4a，DR1-02 断言）
//    T-18 31034 首次退避（rc=0）== 2s（非 600s，errno≠6 后向兼容逐字不变）
//    T-19 mock 序列 [31034,31034,31034,0] → 最终成功、请求次数==4、退避 [2,4,8]（AC-1c）
//    T-20 mock 序列 [20012,20012,20012,0] → 同 T-19（AC-1c 20012 同待遇）
//    T-21 31034 连续 11 次失败 → 11 次退避序列 [2,4,...,256×4]（cap=8 平台 256s）+
//         **行保留不删除**（AC-3 硬断言）；既有挂起语义实证：isPermanentError 对 .serverError 早退
//         （仅 400/405/413），retryCount>=10 不可达 → 429 永不标 permanent，挂起=行保留+持续调度
//         （蓝本「10 次后 is_permanent_failure=1」误读登记 impl-notes D-8）
//    T-22 20012 连续 11 次失败 → 同 T-21 挂起不删除（AC-3）
//    T-23 errno=6 连续 11 次失败 → 每次退避 ==600s（11 次全程 ≥600）+ 行保留不删除（AC-4+AC-3）
//    T-24 退避期间 Task 取消 → 立即抛 CancellationError，零失败记录、行原样保留（分析 T-24）
//    T-25 [skip-on-A.2.6-merge] errno=111 → retryAfter==nil 且 computeRetryDelay==2s（非 600s），
//         isTransient(111-503)==true（111 走 A.2.6 APIClient 层短退避，不踩本任务 ≥600s 特例）
//    T-26 [skip-on-A.2.6-merge] 混合序列 [111,111,111,31034,0] → 退避 [2,4,8,16] 各走各路径不互踩
//    T-27 混合序列 [6,31034,0] → 首次退避 ==600s（errno=6）、第二次 ==4s（31034），不混淆
//    T-28 既有映射抽查不破坏：map(-8)→412 / map(31360)→410 / map(0)→invalidOperation
//    T-29 BaiduPanOperationsLive skip-on-CI 注记（凭据后补，静态断言）
//    T-30 静态 grep：BaiduPanSupport.swift 含 case 6: / static func isTransient / static func retryAfter
//    T-31 静态 grep：SyncService+Replay.swift 含 computeRetryDelay + AD-43 对齐注记
//    T-32 回归清单注册 == 1 处 runBaiduPanRateLimitRegression（合流门，教训#66 既有行全保留）
//    T-33 AD-43 R-4 禁碰守护：SyncService+Scheduling.swift L123 `min(delay, 300)` 上限原样未改；
//         appex 影响声明（Storage 映射层+Sync 调度层，零 appex 主链阻塞）见 impl-notes §3
//

import Foundation
import CloudDriveContracts
@testable import CloudDriveStorage
@testable import CloudDriveSync

// DEF-141：T-24 取消握手门——替代 DispatchSemaphore 的 async-safe 信号传递。
// 任务侧 signalStart() resume 测试侧 awaitStart() 的 withCheckedContinuation；
// 双序兜底（didSignal）防「signal 先于 await」悬挂。仿 SyncRegression.SyncTestGate 口径。
private actor BaiduPanRateLimitStartGate {
    private var continuation: CheckedContinuation<Void, Never>?
    private var didSignal = false
    func awaitStart() async {
        if didSignal { return } // 信号已先行到达，直接放行（防悬挂）
        await withCheckedContinuation { continuation = $0 }
    }
    func signalStart() {
        didSignal = true
        continuation?.resume()
        continuation = nil
    }
}

func runBaiduPanRateLimitRegression() async throws {

    let numericTrace = Data(#"{"errno":-55,"request_id":18446744073709551615}"#.utf8)
    let quotedTrace = Data(#"{"errno":-55,"request_id":"9007199254740993"}"#.utf8)
    let rejectedTrace = Data(#"{"errno":-55,"request_id":"not-a-numeric-id"}"#.utf8)
    precondition(BaiduPanAPIClient.requestID(in: numericTrace) == UInt64.max)
    precondition(BaiduPanAPIClient.requestID(in: quotedTrace) == 9_007_199_254_740_993)
    precondition(BaiduPanAPIClient.requestID(in: rejectedTrace) == nil)
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🚦 Running BaiduPan RateLimit Backoff Regressions (REQ001-A.2.8)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [RateLimit] PASSED: \(name)")
        } else {
            print("  ❌ [RateLimit] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    // Isolated disk state: two instances exercise the same synchronization used
    // by the app and Finder extension without touching a real account or waiting.
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("baidu-cooldown-\(UUID())", isDirectory: true)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: directory) }
    let appLimiter = BaiduPanRateLimiter(stateDirectory: directory)
    let extensionLimiter = BaiduPanRateLimiter(stateDirectory: directory)
    let instant = Date(timeIntervalSince1970: 1_700_000_000)
    try appLimiter.consume(now: instant) // An already in-flight app request.
    extensionLimiter.recordServerRateLimit(errno: -55, message: nil, retryAfter: 180, now: instant)
    let observed = appLimiter.snapshot(now: instant.addingTimeInterval(1))
    assert(observed.retryAt == instant.addingTimeInterval(180) && observed.errorCode == "-55",
           "Both clients see the same server deadline and errno")
    appLimiter.recordServerRateLimit(errno: 429, message: nil, retryAfter: 1, now: instant.addingTimeInterval(1))
    assert(extensionLimiter.snapshot(now: instant.addingTimeInterval(2)).retryAt == observed.retryAt,
           "A later shorter backoff cannot cancel or shorten the shared deadline")
    do {
        try appLimiter.consume(now: instant.addingTimeInterval(179))
        assert(false, "Requests before Retry-After must not be sent")
    } catch let error as StorageError {
        assert(error.isRateLimited, "Blocked requests stay classified as rate-limited")
    }
    try extensionLimiter.consume(now: instant.addingTimeInterval(181))
    let freshLimiter = BaiduPanRateLimiter(stateDirectory: directory)
    assert(freshLimiter.snapshot(now: instant.addingTimeInterval(181)).retryAt == nil,
           "A restarted extension resumes once the cooldown actually expires")
    assert(BaiduPanErrorMapping.httpRetryAfter("120", now: instant) == 120 &&
           BaiduPanErrorMapping.httpRetryAfter("Tue, 14 Nov 2023 22:15:20 GMT", now: instant) == 120 &&
           BaiduPanErrorMapping.httpRetryAfter("invalid", now: instant) == nil,
           "HTTP Retry-After supports seconds and absolute HTTP dates")

    let paceClock = ContinuousClock()
    let pacer = BaiduPanGETPacer(interval: .milliseconds(55))
    let startPace = paceClock.now
    async let first: Void = pacer.waitForTurn()
    async let second: Void = pacer.waitForTurn()
    async let third: Void = pacer.waitForTurn()
    _ = try await (first, second, third)
    assert(startPace.duration(to: paceClock.now) >= .milliseconds(110),
           "Parallel metadata requests start at least one pacing interval apart")

    let controlGateA = BaiduPanSharedStartGate(directory: directory, fileName: "control-gate", interval: 500)
    let controlGateB = BaiduPanSharedStartGate(directory: directory, fileName: "control-gate", interval: 500)
    let transferGate = BaiduPanSharedStartGate(directory: directory, fileName: "transfer-gate", interval: 150)
    assert(controlGateA.reserveOrWait(at: 10_000) == 0 &&
           controlGateB.reserveOrWait(at: 10_125) == 375 &&
           controlGateB.reserveOrWait(at: 10_500) == 0 &&
           transferGate.reserveOrWait(at: 10_125) == 0,
           "Two independent clients share each start gate while control and transfer lanes stay independent")
    assert(controlGateB.reserveOrWait(at: 100) == 0, "A prior boot's stale monotonic timestamp does not cause an unbounded wait")

    for httpStatus in [200, 429] {
        let vaultID = "throttle-protocol-\(UUID())"
        let store = BaiduPanTokenStore(dbURL: directory.appendingPathComponent("\(vaultID).db"))
        try store.saveAuthorized(vaultID: vaultID, appID: "local-test", clientID: "fixture",
                                 accessToken: "fixture", refreshToken: "fixture", expiresIn: 3600)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockBaiduPanURLProtocol.self]
        let session = URLSession(configuration: config)
        let savedHandler = MockBaiduPanURLProtocol.requestHandler
        defer {
            session.invalidateAndCancel()
            MockBaiduPanURLProtocol.requestHandler = savedHandler
        }
        var requests = 0
        MockBaiduPanURLProtocol.requestHandler = { request in
            requests += 1
            let body = Data(#"{"errno":-55,"errmsg":"frequency limit"}"#.utf8)
            return (HTTPURLResponse(url: request.url!, statusCode: httpStatus, httpVersion: nil,
                                    headerFields: ["Retry-After": "180"])!, body)
        }
        let api = BaiduPanAPIClient(config: BaiduPanStorageConfig(appFolderName: "CloudDrive"),
                                   vaultID: vaultID, session: session, tokenStore: store)
        let url = URL(string: "https://pan.baidu.com/rest/2.0/xpan/file?method=list")!
        let before = Date()
        for _ in 1...2 {
            do {
                let _: BaiduPanResponse = try await api.authenticatedGET(url: url, as: BaiduPanResponse.self)
                assert(false, "Throttled list must not be reported as success")
            } catch let error as StorageError {
                assert(error.isRateLimited, "HTTP \(httpStatus) rate-limit stays distinct from authentication")
            }
        }
        let snapshot = api.limiter.snapshot(now: before)
        assert(requests == 1 && (snapshot.retryAt ?? .distantPast) >= before.addingTimeInterval(180),
               "HTTP \(httpStatus) honors Retry-After without a second request or token refresh")
    }

    // URLSession can report cancellation as URLError.cancelled rather than
    // CancellationError. Neither representation should invalidate a dlink or retry.
    do {
        let vaultID = "cancel-download-\(UUID())"
        let store = BaiduPanTokenStore(dbURL: directory.appendingPathComponent("cancel.db"))
        try store.saveAuthorized(vaultID: vaultID, appID: "local-test", clientID: "fixture",
                                 accessToken: "fixture", refreshToken: "fixture", expiresIn: 3600)
        let path = "/apps/CloudDrive/cancel.txt"
        let target = directory.appendingPathComponent("cancel.txt")
        store.storeDlink(path: BaiduPanAPIClient.scopedVaultPathKey(vaultID: vaultID, path: path), dlink: "https://d.pcs.baidu.com/fixture-cancel", fsID: 8)
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MockBaiduPanURLProtocol.self]
        let session = URLSession(configuration: config)
        let savedHandler = MockBaiduPanURLProtocol.requestHandler
        defer {
            session.invalidateAndCancel()
            MockBaiduPanURLProtocol.requestHandler = savedHandler
        }
        var cdnAttempts = 0
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url!
            if url.path == "/fixture-cancel" {
                cdnAttempts += 1
                throw URLError(.cancelled)
            }
            let body = Data(#"{"errno":0,"list":[{"fs_id":8,"path":"/apps/CloudDrive/cancel.txt","server_filename":"cancel.txt","size":4,"isdir":0}]}"#.utf8)
            return (HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
        }
        let client = BaiduPanStorageClient(config: BaiduPanStorageConfig(appFolderName: "CloudDrive"),
                                          vaultID: vaultID, session: session, tokenStore: store)
        do {
            try await client.downloadFile(path: "/cancel.txt", to: target) { _ in }
            assert(false, "Download cancellation must not be reported as success")
        } catch is CancellationError {
            assert(cdnAttempts == 1 && store.cachedDlink(path: BaiduPanAPIClient.scopedVaultPathKey(vaultID: vaultID, path: path)) != nil &&
                   !FileManager.default.fileExists(atPath: target.path),
                   "Cancelled download stops after one request and preserves its link and destination")
        }
    }

    let suiteFile = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let repoRoot = suiteFile.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func readSource(_ relativePath: String) -> String {
        (try? String(contentsOf: repoRoot.appendingPathComponent(relativePath), encoding: .utf8)) ?? ""
    }

    // MARK: - 仿真 Replay L67-85 失败处理语义
    // 被测系统=真实 computeRetryDelay/isPermanentError/OfflineSyncQueue；
    // 序列中每个 errno=一次 processQueueItem 失败，0=服务端恢复成功（completeItem 语义=移除队列行）。
    struct ReplaySimulation {
        var attempts = 0
        var delays: [TimeInterval] = []
        var retryCounts: [Int] = []
        var succeeded = false
    }
    func simulateReplayRetry(
        queue: OfflineSyncQueue,
        itemId: String,
        fileId: String,
        errnoSequence: [Int],
        checkCancellation: Bool = false
    ) throws -> ReplaySimulation {
        var sim = ReplaySimulation()
        for errno in errnoSequence {
            if checkCancellation { try Task.checkCancellation() }
            sim.attempts += 1
            if errno == 0 {
                sim.succeeded = true
                try queue.removeItemsPersistent(ids: [itemId])
                break
            }
            let error = BaiduPanErrorMapping.map(errno: errno, errmsg: nil)
            let retryCount = try queue.itemsForFilePersistent(fileId: fileId).first?.retryCount ?? 0
            sim.retryCounts.append(retryCount)
            // 对齐 Replay L67-76：conflict/isAuth 对本组 errno（429/503）恒 false，仅 isPermanent 判定相关
            let isPermanent = SyncService.isPermanentError(error, retryCount: retryCount)
            let delay = SyncService.computeRetryDelay(retryCount: retryCount, error: error)
            let retryAt: Date? = isPermanent ? nil : Date().addingTimeInterval(delay)
            if !isPermanent { sim.delays.append(delay) }
            try queue.recordFailure(id: itemId, message: "errno \(errno)", conflict: false, nextAttemptAt: retryAt, isPermanentFailure: isPermanent)
        }
        return sim
    }
    let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("bp-ratelimit-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: tempRoot) }
    func makeScenario(_ name: String) throws -> (queue: OfflineSyncQueue, itemId: String, fileId: String) {
        let fileId = "/ratelimit/\(name)"
        let queue = OfflineSyncQueue(queueURL: tempRoot.appendingPathComponent("\(name).db"))
        let item = try queue.enqueuePersistent(.upload(fileId: fileId, localPath: "/tmp/\(name)", remotePath: fileId))
        return (queue, item.id, fileId)
    }

    // MARK: - §6.1 映射层断言（T-1~T-4）

    if case .serverError(let code, let message) = BaiduPanErrorMapping.map(errno: 31034, errmsg: nil) {
        assert(code == 429 && message.contains("频控"), "T-1: map(31034) → 429 频控")
    } else { assert(false, "T-1: map(31034) → 429 频控") }

    if case .serverError(let code, _) = BaiduPanErrorMapping.map(errno: 20012, errmsg: nil) {
        assert(code == 429, "T-2: map(20012) → 429（31034 同待遇）")
    } else { assert(false, "T-2: map(20012) → 429（31034 同待遇）") }

    if case .serverError(let code, let message) = BaiduPanErrorMapping.map(errno: 6, errmsg: nil) {
        assert(code == 503
               && message.contains("[errno:6]")
               && message.contains("DRM")
               && !message.contains("百度网盘错误 [6]"),
               "T-3: map(6) → 503 + [errno:6] 硬令牌 + DRM 语义（非 default 500）")
    } else { assert(false, "T-3: map(6) → 503 + [errno:6] 硬令牌") }

    if case .authenticationFailed = BaiduPanErrorMapping.map(errno: -6, errmsg: nil) {
        assert(true, "T-4: map(-6) → authenticationFailed（与正 6 DRM 防混淆）")
    } else { assert(false, "T-4: map(-6) → authenticationFailed（与正 6 DRM 防混淆）") }

    // MARK: - §6.2 isTransient / retryAfter 断言（T-5~T-14）

    assert(BaiduPanErrorMapping.isTransient(.serverError(statusCode: 429, message: "")) == true,
           "T-5: isTransient(429) == true")
    assert(BaiduPanErrorMapping.isTransient(.serverError(statusCode: 503, message: "")) == true,
           "T-6: isTransient(503) == true")
    assert(BaiduPanErrorMapping.isTransient(.serverError(statusCode: 500, message: "")) == false,
           "T-7: isTransient(500) == false（AD-43 R-1：不含 500）")
    assert(BaiduPanErrorMapping.isTransient(.serverError(statusCode: 400, message: "")) == false,
           "T-8: isTransient(400) == false")
    assert(BaiduPanErrorMapping.isTransient(.notFound) == false,
           "T-9: isTransient(.notFound) == false")
    assert(BaiduPanErrorMapping.isTransient(.authenticationFailed) == false,
           "T-10: isTransient(.authenticationFailed) == false")

    assert(BaiduPanErrorMapping.retryAfter(BaiduPanErrorMapping.map(errno: 6, errmsg: nil)) == 600,
           "T-11a: retryAfter(map(6,nil)) == 600")
    assert(BaiduPanErrorMapping.retryAfter(BaiduPanErrorMapping.map(errno: 6, errmsg: "xyz")) == 600,
           "T-11b: retryAfter(map(6,errmsg:\"xyz\")) == 600（errmsg 非空 round-trip，AD-43 R-2 硬约束）")
    assert(BaiduPanErrorMapping.retryAfter(BaiduPanErrorMapping.map(errno: 31034, errmsg: nil)) == nil,
           "T-12: retryAfter(31034) == nil")
    assert(BaiduPanErrorMapping.retryAfter(BaiduPanErrorMapping.map(errno: 20012, errmsg: nil)) == nil,
           "T-13: retryAfter(20012) == nil")
    assert(BaiduPanErrorMapping.retryAfter(BaiduPanErrorMapping.map(errno: 111, errmsg: nil)) == nil,
           "T-14: retryAfter(111) == nil")

    // MARK: - §6.3 退避公式数学断言（T-15~T-18）

    let rateLimitedError = BaiduPanErrorMapping.map(errno: 31034, errmsg: nil)
    let drmError = BaiduPanErrorMapping.map(errno: 6, errmsg: nil)
    // 实证序列：既有公式指数项 min(retryCount+1, 8) 上限=8 → 平台=2^8=256s（≤ min(300,·) 名义上限，
    // 公式逐字不变=AD-43 R-9；分析 §6 T-15 预期 […,300,300] 系未计指数 cap 的蓝本失真，impl-notes D-7 登记）
    let expectedSequence: [TimeInterval] = [2, 4, 8, 16, 32, 64, 128, 256, 256, 256]
    let actualSequence = (0..<10).map { SyncService.computeRetryDelay(retryCount: $0, error: rateLimitedError) }
    assert(actualSequence == expectedSequence,
           "T-15: 31034 退避序列 == [2,4,8,16,32,64,128,256,256,256]（min(300,2^n) 指数 cap=8 平台 256，AC-2a）")

    let drmSequence = (0..<10).map { SyncService.computeRetryDelay(retryCount: $0, error: drmError) }
    assert(drmSequence.allSatisfy { $0 >= 600 } && drmSequence == Array(repeating: 600.0, count: 10),
           "T-16: errno=6 退避序列全程 == 600s（max(600,min(300,2^n))，AC-4b）")

    assert(SyncService.computeRetryDelay(retryCount: 0, error: drmError) >= 600,
           "T-17: errno=6 首次退避 ≥600s（AC-4a，DR1-02）")
    assert(abs(SyncService.computeRetryDelay(retryCount: 0, error: rateLimitedError) - 2) < 1,
           "T-18: 31034 首次退避 == 2s（errno≠6 后向兼容）")

    // MARK: - §6.4 退避序列与最终挂起（T-19~T-24）

    do { // T-19：31034 ×3 后恢复 → 最终成功
        let (queue, itemId, fileId) = try makeScenario("t19")
        let sim = try simulateReplayRetry(queue: queue, itemId: itemId, fileId: fileId, errnoSequence: [31034, 31034, 31034, 0])
        assert(sim.succeeded, "T-19a: 31034×3 后 errno=0 → 最终成功（无 throw）")
        assert(sim.attempts == 4, "T-19b: 请求次数 == 4（3 次失败+1 次成功）")
        assert(sim.delays == [2, 4, 8], "T-19c: 退避序列 == [2,4,8]（min(300,2^n)）")
    }
    do { // T-20：20012 ×3 后恢复 → 同 T-19
        let (queue, itemId, fileId) = try makeScenario("t20")
        let sim = try simulateReplayRetry(queue: queue, itemId: itemId, fileId: fileId, errnoSequence: [20012, 20012, 20012, 0])
        assert(sim.succeeded, "T-20a: 20012×3 后 errno=0 → 最终成功")
        assert(sim.attempts == 4, "T-20b: 请求次数 == 4")
        assert(sim.delays == [2, 4, 8], "T-20c: 退避序列 == [2,4,8]（20012 同待遇）")
    }
    do { // T-21：31034 连续 11 次失败 → 挂起不删除（既有语义=429 serverError 无次数上限，行保留+持续调度）
        let (queue, itemId, fileId) = try makeScenario("t21")
        let sim = try simulateReplayRetry(queue: queue, itemId: itemId, fileId: fileId, errnoSequence: Array(repeating: 31034, count: 11))
        let final = try queue.itemsForFilePersistent(fileId: fileId).first
        let expected11: [TimeInterval] = [2, 4, 8, 16, 32, 64, 128, 256, 256, 256, 256]
        assert(sim.delays == expected11 && sim.retryCounts == Array(0...10),
               "T-21a: 11 次退避序列 == [2,4,8,16,32,64,128,256,256,256,256]（min(300,2^n) cap=8 平台 256s，AC-2a）")
        assert(final?.retryCount == 11, "T-21b: 失败计数持续增长 rc==11（每次失败显式记录 last_error，非静默吞）")
        // 既有行为实证（impl-notes D-8）：isPermanentError 对 .serverError 早退（仅 400/405/413），
        // retryCount>=10 分支对 serverError 不可达 → 429 永不标 permanent——挂起=行保留+持续调度重试
        assert(final?.isPermanentFailure == false && final?.nextAttemptAt != nil,
               "T-21c: 429 第 11 次失败仍不标 permanent，nextAttemptAt 持续调度（RetryWait 永续=既有挂起语义）")
        assert(final != nil && queue.getCount() == 1, "T-21d: 上限挂起后 WAL 行保留不删除（AC-3 硬断言）")
    }
    do { // T-22：20012 连续 11 次失败 → 同 T-21 挂起不删除
        let (queue, itemId, fileId) = try makeScenario("t22")
        _ = try simulateReplayRetry(queue: queue, itemId: itemId, fileId: fileId, errnoSequence: Array(repeating: 20012, count: 11))
        let final = try queue.itemsForFilePersistent(fileId: fileId).first
        assert(final?.isPermanentFailure == false && final?.nextAttemptAt != nil && final?.retryCount == 11,
               "T-22a: 20012 第 11 次失败仍不标 permanent，持续调度（31034 同待遇）")
        assert(final != nil && queue.getCount() == 1, "T-22b: 20012 挂起后行保留不删除（AC-3）")
    }
    do { // T-23：errno=6 连续 11 次失败 → 每次退避 ≥600 + 挂起不删除
        let (queue, itemId, fileId) = try makeScenario("t23")
        let sim = try simulateReplayRetry(queue: queue, itemId: itemId, fileId: fileId, errnoSequence: Array(repeating: 6, count: 11))
        let final = try queue.itemsForFilePersistent(fileId: fileId).first
        assert(sim.delays.count == 11 && sim.delays.allSatisfy { $0 >= 600 },
               "T-23a: errno=6 每次退避 ≥600s 全程（防封号式重试，DR1-02，实测 \(sim.delays)）")
        assert(final?.isPermanentFailure == false && final?.nextAttemptAt != nil,
               "T-23b: errno=6(503) 第 11 次失败仍不标 permanent，持续调度")
        assert(final != nil && queue.getCount() == 1, "T-23c: errno=6 挂起后行保留不删除（AC-3）")
    }
    do { // T-24：退避期间 Task 取消 → 立即抛 CancellationError，零副作用
        let (queue, itemId, fileId) = try makeScenario("t24")
        // DEF-141：Swift 6 async 阻塞暴露修复——
        //   旧实现 `DispatchSemaphore` + L253 `Thread.sleep(forTimeInterval: 0.001)` while 取消置位 +
        //   `started.wait()` 于 async Task 内阻塞协作线程池；改 withCheckedContinuation 握手门（gate）+
        //   Task.yield() 协作让出，零 Thread.sleep / DispatchSemaphore.wait 阻塞原语。
        let gate = BaiduPanRateLimitStartGate()
        let task = Task { () -> Bool in
            await gate.signalStart() // 任务已开始执行，发握手信号（替代 started.signal()）
            while !Task.isCancelled { await Task.yield() } // DEF-141: Task.yield 协作让出替代 Thread.sleep 阻塞轮询
            do {
                _ = try simulateReplayRetry(queue: queue, itemId: itemId, fileId: fileId,
                                            errnoSequence: Array(repeating: 31034, count: 11),
                                            checkCancellation: true)
                return false // 未抛取消 = 语义破坏
            } catch is CancellationError {
                return true
            } catch {
                return false
            }
        }
        await gate.awaitStart() // 等任务已开始执行（替代 started.wait() 阻塞）
        task.cancel()
        let cancelledAsExpected = await task.value
        let final = try queue.itemsForFilePersistent(fileId: fileId).first
        assert(cancelledAsExpected, "T-24a: 退避期间 Task 取消 → 立即抛 CancellationError 中止")
        assert(final?.retryCount == 0 && final?.nextAttemptAt == nil,
               "T-24b: 取消后零失败记录（未发起下次请求/退避）")
        assert(final != nil && queue.getCount() == 1, "T-24c: 取消后行原样保留")
    }

    // MARK: - §6.5 与 111 退避共存（T-25~T-27）

    // AD-43 R-7：T-25/T-26 标 skip-on-A.2.6-merge——grep isTransient 命中 APIClient delete 区则跑，否则 skip
    let apiClientSource = readSource("Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient.swift")
    let deleteRegionStart = apiClientSource.range(of: "func delete")?.lowerBound
    let deleteRegion = deleteRegionStart.map { String(apiClientSource[$0...]) } ?? ""
    let a26Merged = deleteRegion.contains("isTransient")
    if a26Merged {
        let busyError = BaiduPanErrorMapping.map(errno: 111, errmsg: nil)
        assert(BaiduPanErrorMapping.retryAfter(busyError) == nil, "T-25a: retryAfter(111) == nil（不走 ≥600s 特例）")
        assert(abs(SyncService.computeRetryDelay(retryCount: 0, error: busyError) - 2) < 1,
               "T-25b: 111 的 Sync 层退避 == 2s（普通 min(300,2^n)，非 600s）")
        assert(BaiduPanErrorMapping.isTransient(busyError) == true, "T-25c: isTransient(111-503) == true")

        let (queue, itemId, fileId) = try makeScenario("t26")
        let sim = try simulateReplayRetry(queue: queue, itemId: itemId, fileId: fileId, errnoSequence: [111, 111, 111, 31034, 0])
        assert(sim.succeeded && sim.attempts == 5, "T-26a: 混合序列 [111,111,111,31034,0] → 最终成功")
        assert(sim.delays == [2, 4, 8, 16], "T-26b: 111 与 31034 各走 min(300,2^n) 不互踩")
    } else {
        print("  ⏭️ [RateLimit] SKIP: T-25/T-26 skip-on-A.2.6-merge（APIClient delete 区尚无 isTransient，A.2.6 合并后自动启用）")
    }

    do { // T-27：errno=6 与 31034 混合 → 不混淆
        let (queue, itemId, fileId) = try makeScenario("t27")
        let sim = try simulateReplayRetry(queue: queue, itemId: itemId, fileId: fileId, errnoSequence: [6, 31034, 0])
        assert(sim.delays.count == 2 && sim.delays[0] >= 600, "T-27a: 混合序列首次退避 ==600s（errno=6）")
        assert(sim.delays.count == 2 && abs(sim.delays[1] - 4) < 1, "T-27b: 混合序列第二次退避 ==4s（31034，rc=1）")
        assert(sim.succeeded && sim.attempts == 3, "T-27c: 混合序列最终成功，请求次数 == 3")
    }

    // MARK: - §6.6 既有回归不破坏（T-28~T-33）

    if case .serverError(let code, _) = BaiduPanErrorMapping.map(errno: -8, errmsg: nil) {
        assert(code == 412, "T-28a: 既有映射 map(-8) → 412 不破坏")
    } else { assert(false, "T-28a: 既有映射 map(-8) → 412 不破坏") }
    if case .serverError(let code, _) = BaiduPanErrorMapping.map(errno: 31360, errmsg: nil) {
        assert(code == 410, "T-28b: 既有映射 map(31360) → 410 不破坏")
    } else { assert(false, "T-28b: 既有映射 map(31360) → 410 不破坏") }
    if case .invalidOperation = BaiduPanErrorMapping.map(errno: 0, errmsg: nil) {
        assert(true, "T-28c: 既有映射 map(0) → invalidOperation 不破坏")
    } else { assert(false, "T-28c: 既有映射 map(0) → invalidOperation 不破坏") }

    // DEF-140：T-29 恒真断言改 print 口径（不计 PASSED 算术，语义证据承载于 impl-notes §3）
    print("  ℹ️ T-29: BaiduPanOperationsLive 为 Live 套件 skip-on-CI（凭据后补），由 test.sh 全量同跑核验")

    let supportSource = readSource("Sources/CloudDriveStorage/BaiduPan/BaiduPanSupport.swift")
    assert(supportSource.contains("case 6:"), "T-30a: 静态 grep BaiduPanSupport.swift 含 case 6:")
    assert(supportSource.contains("static func isTransient"), "T-30b: 静态 grep 含 static func isTransient")
    assert(supportSource.contains("static func retryAfter"), "T-30c: 静态 grep 含 static func retryAfter")

    let replaySource = readSource("Sources/CloudDriveSync/SyncService+Replay.swift")
    assert(replaySource.contains("computeRetryDelay"), "T-31a: 静态 grep Replay.swift 含 computeRetryDelay")
    assert(replaySource.contains("// A.2.8: retryAfter 感知（AD-43），D.2.1 对齐时保留此增强"),
           "T-31b: 静态 grep Replay.swift 含 AD-43 对齐注记")

    let mainSource = readSource("Tests/CloudDriveCoreTests/Runner/RegressionCatalog.swift")
    let registrationCount = mainSource.components(separatedBy: "try await runBaiduPanRateLimitRegression()").count - 1
    assert(registrationCount == 1, "T-32: 回归清单注册 == 1 处 runBaiduPanRateLimitRegression（实测 \(registrationCount)）")

    let schedulingSource = readSource("Sources/CloudDriveSync/SyncService+Scheduling.swift")
    assert(schedulingSource.contains("min(delay, 300)"),
           "T-33a: AD-43 R-4 禁碰守护——Scheduling L123 `min(delay, 300)` 上限原样未改（协调延至 D.2.1 合并后）")
    // DEF-140：T-33b 恒真断言改 print 口径（不计 PASSED 算术，语义证据承载于 impl-notes §3）
    print("  ℹ️ T-33b: appex 影响声明=Storage 映射层+Sync 调度层零 appex 主链阻塞（impl-notes §3）")

    print("  ℹ️ T-25/T-26 条件跳过口径：A.2.6 合并后自动启用（当前 \(a26Merged ? "已启用" : "SKIP")）")
}
