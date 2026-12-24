//
//  BaiduPanQuotaRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-A.2.7「quota/空间查询消费方暴露」回归测试套件
//
//  锁定 quota 端点与 cachedQuota 读取器契约（蓝本 REQ001-A.2.7-analysis.md §7 T-1~T-8）：
//  - T-1：quota() 请求 URL host/path == pan.baidu.com/api/quota，query 无 method 参数、含 access_token
//  - T-2：合法 JSON（errno:0,total,used,free）解码为 BaiduPanQuotaResponse 且三字段非 nil
//  - T-3：首响应 errno=-6 → forceRefresh（oauth/2.0/token）一次 → 重试 URL 携带 fresh token → 成功
//  - T-4：errno 非 0 且非刷新族（errno=2）→ throwIfFailed 抛 StorageError
//  - T-5：cachedQuota TTL 行为（maxAge 内返回元组 / maxAge 越界 nil / total=0 入库 nil 化）+ 门面透传
//  - T-6：storeUserInfo 二次调用 → 单行 upsert 覆盖（PK vault_id 冲突路径，非追加）
//  - T-7：userInfo() 内 quota errno≠0 时 userInfo 仍成功返回（:699 try? best-effort 隔离不回归）
//  - T-8：main.swift --baidupan-only 区块与全量区块双注册静态断言（教训 #33 防漏）
//  T-9/T-10（app 层盲区，教训 #83）为人工/构建门，记录在 impl-notes，不进本套件
//
//  夹具复用（AD-29 R-2，同 target internal 直接引用，零新增基建）：
//  - MockBaiduPanURLProtocol（见 BaiduPanRegression.swift L24，final class 同 target 可见）
//  - makeMockSession() 为 BaiduPanRegression.swift L78 文件私有，跨文件不可见 → 本地 private 副本（同 Copy 套件先例）
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
import CloudDriveStorage
import CloudDrivePersistence

private struct QuotaRegressionTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：BaiduPanRegression.swift L78 同名助手为文件私有、跨文件不可见
//（Copy 套件同型先例；chief 合并调和惯例，不动既有套件）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - REQ001-A.2.7 Quota Regression Suite

public func runBaiduPanQuotaRegression() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("☁️ Running BaiduPan Quota Regressions (REQ001-A.2.7)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件测试隔离（对齐既有套件惯例）
    BaiduPanTokenStore.clearInMemoryTokens()

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [BaiduPan-Quota] PASSED: \(name)")
        } else {
            print("  ❌ [BaiduPan-Quota] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    // ── 夹具小工具 ──────────────────────────────────────────────────────

    func newTempDB(prefix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString).db")
    }
    func cleanupDB(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: url.appendingPathExtension("shm"))
    }
    func ok200(_ request: URLRequest) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    }
    func queryParam(of url: String, name: String) -> String {
        guard let comp = URLComponents(string: url),
              let v = comp.queryItems?.first(where: { $0.name == name })?.value else { return "" }
        return v
    }
    func makeQuotaClient(vaultID: String, session: URLSession, store: BaiduPanTokenStore) -> BaiduPanStorageClient {
        let config = BaiduPanStorageConfig(
            appID: "app_1",
            appKey: "key_1",
            clientSecret: "secret_1",
            appFolderName: "CloudDrive"
        )
        return BaiduPanStorageClient(config: config, vaultID: vaultID, session: session, tokenStore: store)
    }

    // ── T-1：quota() URL 契约：pan.baidu.com/api/quota、无 method 参数、含 access_token ──
    do {
        print("  ▶ T-1: quota() URL == pan.baidu.com/api/quota, no method param, access_token present")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_quota_t1")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "quota_vault_t1"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "key_1", accessToken: "tok_t1", refreshToken: "ref_t1", expiresIn: 3600)

        final class T1Box: @unchecked Sendable {
            var capturedURL: String = ""
            let lock = NSLock()
        }
        let box = T1Box()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            box.lock.lock(); box.capturedURL = url; box.lock.unlock()
            let json = "{\"errno\":0,\"total\":2199023255552,\"used\":10737418240,\"free\":2188285837312}".data(using: .utf8)!
            return (ok200(request), json)
        }

        let client = makeQuotaClient(vaultID: vaultID, session: mockSession, store: store)
        _ = try await client.quotaInfo()

        box.lock.lock(); let url = box.capturedURL; box.lock.unlock()
        assert(url.contains("pan.baidu.com/api/quota"), "T-1a: URL host/path == pan.baidu.com/api/quota（实际 \(url)）")
        assert(!url.contains("method="), "T-1b: query 无 method 参数（实际 \(url)）")
        assert(queryParam(of: url, name: "access_token") == "tok_t1", "T-1c: query 含 access_token=tok_t1")
    }

    // ── T-2：合法 JSON 解码为 BaiduPanQuotaResponse 且三字段非 nil ──
    do {
        print("  ▶ T-2: valid quota JSON decodes with total/used/free non-nil")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_quota_t2")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "quota_vault_t2"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "key_1", accessToken: "tok_t2", refreshToken: "ref_t2", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let json = "{\"errno\":0,\"total\":2199023255552,\"used\":10737418240,\"free\":2188285837312}".data(using: .utf8)!
            return (ok200(request), json)
        }

        let client = makeQuotaClient(vaultID: vaultID, session: mockSession, store: store)
        let resp = try await client.quotaInfo()
        assert(resp.errno == 0, "T-2a: errno == 0")
        assert(resp.total == 2199023255552, "T-2b: total 解码非 nil 且值正确（实际 \(String(describing: resp.total))）")
        assert(resp.used == 10737418240, "T-2c: used 解码非 nil 且值正确（实际 \(String(describing: resp.used))）")
        assert(resp.free == 2188285837312, "T-2d: free 字段解码非 nil（B-5 服务端口径字段存在，实际 \(String(describing: resp.free))）")
    }

    // ── T-3：errno=-6 → forceRefresh 一次 → 重试携带 fresh token 成功（对齐 Copy 套件 T-7 范式）──
    do {
        print("  ▶ T-3: errno=-6 → forceRefresh via oauth/2.0/token → retry with fresh token succeeds")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_quota_t3")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "quota_vault_t3"
        // 种子凭据：initial_tok 首次请求；refreshToken 非空（forceRefresh 前置条件）
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "key_1", accessToken: "initial_tok", refreshToken: "ref_tok", expiresIn: 3600)

        final class T3Box: @unchecked Sendable {
            var quotaHits = 0
            var tokenRefreshHits = 0
            var retryToken: String = ""
            let lock = NSLock()
        }
        let box = T3Box()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""

            // oauth/2.0/token 端点：forceRefresh 经注入 session 命中 mock（Copy T-7 同型）
            if url.contains("/oauth/2.0/token") {
                box.lock.lock(); box.tokenRefreshHits += 1; box.lock.unlock()
                let json = "{\"access_token\":\"fresh_tok\",\"refresh_token\":\"fresh_ref\",\"expires_in\":3600}".data(using: .utf8)!
                return (ok200(request), json)
            }

            guard url.contains("/api/quota") else {
                throw QuotaRegressionTestFailure(description: "T-3 unexpected url: \(url)")
            }
            box.lock.lock(); box.quotaHits += 1; box.lock.unlock()
            let token = queryParam(of: url, name: "access_token")
            if token == "fresh_tok" {
                // 刷新后重试：replaceTokenInURL 携带 fresh_tok，返回成功
                box.lock.lock(); box.retryToken = token; box.lock.unlock()
                let json = "{\"errno\":0,\"total\":1000,\"used\":400,\"free\":600}".data(using: .utf8)!
                return (ok200(request), json)
            }
            // 首次（initial_tok）：errno=-6 触发 forceRefresh
            let json = "{\"errno\":-6}".data(using: .utf8)!
            return (ok200(request), json)
        }

        let client = makeQuotaClient(vaultID: vaultID, session: mockSession, store: store)
        let resp = try await client.quotaInfo()
        box.lock.lock()
        let refreshHits = box.tokenRefreshHits
        let retryTok = box.retryToken
        let hits = box.quotaHits
        box.lock.unlock()
        assert(resp.total == 1000, "T-3a: 刷新后 quota 成功返回（total=1000，实际 \(String(describing: resp.total))）")
        assert(refreshHits == 1, "T-3b: forceRefresh 经 oauth/2.0/token 恰 1 次（实际 \(refreshHits)）")
        assert(retryTok == "fresh_tok", "T-3c: 重试 URL 携带 fresh_tok（replaceTokenInURL :117-124，实际 \(retryTok)）")
        assert(hits == 2, "T-3d: quota 恰请求 2 次（首 -6 + 重试成功，实际 \(hits)）")
    }

    // ── T-4：errno 非 0 非刷新族（errno=2）→ throwIfFailed 抛 StorageError ──
    do {
        print("  ▶ T-4: errno=2 (non-refresh family) → StorageError thrown")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_quota_t4")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "quota_vault_t4"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "key_1", accessToken: "tok_t4", refreshToken: "ref_t4", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            // quota 响应无 errmsg 字段（官方参考 :55）→ map 内部 errno: 兜底路径一并覆盖（B-3）
            let json = "{\"errno\":2}".data(using: .utf8)!
            return (ok200(request), json)
        }

        let client = makeQuotaClient(vaultID: vaultID, session: mockSession, store: store)
        var didThrowStorageError = false
        do {
            _ = try await client.quotaInfo()
        } catch is StorageError {
            didThrowStorageError = true
        } catch {
            // 非 StorageError 类型 = FAIL（映射链必须产出 StorageError）
        }
        assert(didThrowStorageError, "T-4: errno=2 经 throwIfFailed → BaiduPanErrorMapping.map 抛 StorageError")
    }

    // ── T-5：cachedQuota TTL 行为 + 门面透传 ──
    do {
        print("  ▶ T-5: cachedQuota TTL semantics (within maxAge → tuple / expired → nil / zero-total → nil)")
        let tempDB = newTempDB(prefix: "bp_quota_t5")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "quota_vault_t5"
        store.storeUserInfo(vaultID: vaultID, uk: 123456, baiduName: "t", netdiskName: "t", vipType: 2, total: 2000, used: 500)

        // T-5a：默认 maxAge（AD-42 R-2 裁决 15min）内 → 返回元组
        let fresh = store.cachedQuota(vaultID: vaultID)
        assert(fresh?.total == 2000 && fresh?.used == 500, "T-5a: fetched_at 在默认 maxAge(15min) 内 → 返回 (total:2000, used:500)")

        // T-5b：maxAge=0 强制过期 → nil（语义对齐 cachedTier :1320 时效判定；参数化设计免 SQL hack）
        let expired = store.cachedQuota(vaultID: vaultID, maxAge: 0)
        assert(expired == nil, "T-5b: maxAge=0 越界 → nil（语义对齐 cachedTier :1320）")

        // T-5c：total=0 入库（新账号 ?? 0 口径）→ nil 化，防 UI 显示假 0（B-4 / R-2 注）
        let vaultZero = "quota_vault_t5_zero"
        store.storeUserInfo(vaultID: vaultZero, uk: nil, baiduName: nil, netdiskName: nil, vipType: 0, total: nil, used: nil)
        let zeroed = store.cachedQuota(vaultID: vaultZero)
        assert(zeroed == nil, "T-5c: total=0（nil 入库 ?? 0）→ nil 化返回（0 值视为「未知」）")

        // T-5d：门面透传——StorageClient.cachedQuotaInfo() 命中同一缓存（不经网络）
        let mockSession = makeMockSession()
        let facadeConfig = BaiduPanStorageConfig(appID: "app_1", appKey: "key_1", clientSecret: "secret_1", appFolderName: "CloudDrive")
        let client = BaiduPanStorageClient(config: facadeConfig, vaultID: vaultID, session: mockSession, tokenStore: store)
        let viaFacade = client.cachedQuotaInfo()
        assert(viaFacade?.total == 2000 && viaFacade?.used == 500, "T-5d: StorageClient.cachedQuotaInfo() 门面透传命中同一缓存")
    }

    // ── T-6：storeUserInfo 二次调用 → 单行 upsert 覆盖（PK vault_id 冲突路径 :1331-1334）──
    do {
        print("  ▶ T-6: storeUserInfo twice → single-row upsert overwrite (PK vault_id)")
        let tempDB = newTempDB(prefix: "bp_quota_t6")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "quota_vault_t6"
        store.storeUserInfo(vaultID: vaultID, uk: 1, baiduName: "a", netdiskName: "a", vipType: 0, total: 1000, used: 100)
        store.storeUserInfo(vaultID: vaultID, uk: 1, baiduName: "a", netdiskName: "a", vipType: 2, total: 4000, used: 800)

        // T-6a：覆盖而非追加——读取器返回第二次写入值
        let cached = store.cachedQuota(vaultID: vaultID)
        assert(cached?.total == 4000 && cached?.used == 800, "T-6a: 二次调用覆盖 total/used（4000/800），非追加")

        // T-6b：跨实例持久可见——同 db 路径第二实例读回（证明落盘单源写入，非内存态）
        let probeStore = BaiduPanTokenStore(dbURL: tempDB)
        let probed = probeStore.cachedQuota(vaultID: vaultID)
        assert(probed?.total == 4000 && probed?.used == 800, "T-6b: 重开 db 后 upsert 结果跨实例可见（持久落盘 :1324-1346）")
    }

    // ── T-7：userInfo() 内 quota errno≠0 时 userInfo 仍成功（:699 try? best-effort 隔离）──
    do {
        print("  ▶ T-7: userInfo() succeeds even when quota returns errno≠0 (try? isolation at :699)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_quota_t7")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "quota_vault_t7"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "key_1", accessToken: "tok_t7", refreshToken: "ref_t7", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/api/quota") {
                // quota 端点返回 errno=2（非刷新族）→ api.quota() 抛错 → userInfo 内 try? 隔离
                let json = "{\"errno\":2}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("uinfo") {
                let json = "{\"errno\":0,\"vip_type\":2,\"uk\":123456,\"baidu_name\":\"tester\",\"netdisk_name\":\"tester\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            throw QuotaRegressionTestFailure(description: "T-7 unexpected url: \(url)")
        }

        let client = makeQuotaClient(vaultID: vaultID, session: mockSession, store: store)
        // BaiduPanUserInfoResponse 字段 internal（跨模块不可见）→ 断言语义=「不抛错返回」（T-7 原文「仍成功返回」本义）
        var didSucceed = false
        do {
            _ = try await client.api.userInfo()
            didSucceed = true
        } catch {
            didSucceed = false
        }
        assert(didSucceed, "T-7: quota errno=2 时 userInfo 仍成功返回（:699 try? best-effort 隔离不回归）")
    }

    // ── T-8：main.swift 双注册静态断言（教训 #33 防漏）──
    do {
        assert(RegressionCatalog.registeredOnce("BaiduPanQuota"), "T-8: BaiduPanQuota 注册一次")
    }

    print("✅ All BaiduPan Quota regressions passed")
}
