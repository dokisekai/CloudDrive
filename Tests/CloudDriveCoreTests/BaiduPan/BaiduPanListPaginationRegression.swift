//
//  BaiduPanListPaginationRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-A.2.1「文件列表分页拉全」回归测试套件
//
//  锁定 BaiduPanAPIClient.listDirectory(_:) 的分页拉全契约（蓝本 §8 T-1~T-8）：
//  - 千级文件目录分页无遗漏/无重复/顺序保持（method=list，count<limit 判终）
//  - 中途失败（非刷新型 errno）整体 throw，绝不返回部分结果（防同步引擎误判远端已删）
//  - 方案 A 加固：errno==0 但 list 字段缺失 → 显式 fail-closed（.serverError(500)）
//  - errno=-6 掉线经 forceRefresh（oauth/2.0/token）刷新后单页重试，分页继续至完整返回
//  - 静态 grep：list 请求构造点无 listall（safeMethods 日志标签除外）、L409 防死循环 throw 存在
//
//  夹具复用（AD-29 R-2，同 target internal 直接引用，零新增基建）：
//  - MockBaiduPanURLProtocol / makeMockSession()（见 BaiduPanRegression.swift）
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
import CloudDriveStorage
// DEF-127 G-1：CloudDriveCore/Exports.swift 已 @_exported import CloudDrivePersistence，此处显式 import 冗余，去除。

private struct ListPaginationTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：BaiduPanRegression.swift L78 同名助手为 private 文件私有、跨文件不可见
//（AD-29 R-2「internal 直接引用」假设经编译证伪；chief 合并调和就地补齐，不动既有套件）
// DEF-127 G-4（留档·受阻）：「合并 internal shared」经 swiftc 实证不可单文件达成——同 target 内
// private func makeMockSession()（20 个兄弟套件文件持有）与任一 internal 同名同签共存即 invalid
// redeclaration（非文件级 shadow）；真正收敛须翻转一处为 internal + 移除其余 ~19 处 private 副本 +
// 修订 BaiduPanResumeRetryRegression T-22a/T-22c 静态断言，超本任务「ListPaginationRegression.swift 三项」
// 范围，留待独立多文件收敛任务处置（G-2 已闭环 / G-5 by-design 留档不修）。
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - REQ001-A.2.1 List Pagination Regression Suite

public func runBaiduPanListPaginationRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running BaiduPan List Pagination Regressions (REQ001-A.2.1)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件测试隔离（对齐 BaiduPanRegression 既有惯例）
    BaiduPanTokenStore.clearInMemoryTokens()

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [BaiduPan-ListPagination] PASSED: \(name)")
        } else {
            print("  ❌ [BaiduPan-ListPagination] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    // ── 夹具小工具 ──────────────────────────────────────────────────────

    func newTempDB(prefix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString).db")
    }
    func cleanupDB(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        // DEF-127 G-3：SQLite WAL 模式实际生成 <dbname>-wal / <dbname>-shm（连字符后缀，非点扩展名）；
        // appendingPathExtension("wal") 产出 foo.db.wal 与实际 foo.db-wal 不符，旧实现遗留 sidecar 清理缺口。
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + "-wal"))
        try? FileManager.default.removeItem(at: URL(fileURLWithPath: url.path + "-shm"))
    }

    /// 生成一页 method=list 响应：fs_id 取自 range，名称 f_NNNN（零填充），全部文件条目。
    func makeListPageJSON(fsIDRange: ClosedRange<Int>) -> Data {
        let items = fsIDRange.map { i -> String in
            let name = String(format: "f_%04d", i)
            return "{\"fs_id\":\(i),\"path\":\"/apps/CloudDrive/\(name)\",\"server_filename\":\"\(name)\",\"size\":\(i),\"isdir\":0,\"server_mtime\":1700000000}"
        }.joined(separator: ",")
        return "{\"errno\":0,\"list\":[\(items)]}".data(using: .utf8)!
    }

    func ok200(_ request: URLRequest) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    }
    func startParam(of url: String) -> Int {
        guard let comp = URLComponents(string: url),
              let v = comp.queryItems?.first(where: { $0.name == "start" })?.value else { return 0 }
        return Int(v) ?? 0
    }
    func tokenParam(of url: String) -> String {
        guard let comp = URLComponents(string: url),
              let v = comp.queryItems?.first(where: { $0.name == "access_token" })?.value else { return "" }
        return v
    }

    /// 构造注入 mock session / tokenStore 的 BaiduPanStorageClient（内部委托 BaiduPanAPIClient.listDirectory 分页循环）。
    func makePaginationClient(vaultID: String, session: URLSession, store: BaiduPanTokenStore) -> BaiduPanStorageClient {
        let config = BaiduPanStorageConfig(
            appID: "app_1",
            appKey: "key_1",
            clientSecret: "secret_1",
            appFolderName: "CloudDrive"
        )
        return BaiduPanStorageClient(config: config, vaultID: vaultID, session: session, tokenStore: store)
    }

    // ── T-1：三页 1000+1000+300 → 恰 2300 条、无遗漏无重复、顺序保持 ──
    do {
        print("  ▶ T-1: three pages 1000+1000+300 → exactly 2300, no gap/no dup/in order")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pag_t1")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pag_vault_t1"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            guard url.contains("method=list") else {
                throw ListPaginationTestFailure(description: "T-1 unexpected url: \(url)")
            }
            let start = startParam(of: url)
            if start == 0 { return (ok200(request), makeListPageJSON(fsIDRange: 1...1000)) }
            if start == 1000 { return (ok200(request), makeListPageJSON(fsIDRange: 1001...2000)) }
            if start == 2000 { return (ok200(request), makeListPageJSON(fsIDRange: 2001...2300)) }
            return (ok200(request), "{\"errno\":0,\"list\":[]}".data(using: .utf8)!)
        }

        let client = makePaginationClient(vaultID: vaultID, session: mockSession, store: store)
        let items = try await client.listDirectory(path: "/")
        assert(items.count == 2300, "T-1: 三页 1000+1000+300 恰返回 2300 条")

        let expected = (1...2300).map { i -> String in String(format: "/f_%04d", i) }
        let paths = items.map { $0.path }
        assert(paths == expected, "T-1b: 顺序保持 /f_0001→/f_2300，无遗漏无重复")
    }

    // ── T-2：第 2 页返回 errno=-9（非刷新型，shouldRefreshToken(-9)=false）→ 整体 throw、不返回部分结果 ──
    do {
        print("  ▶ T-2: page 2 errno=-9 (non-refreshable) → whole throw, no partial result")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pag_t2")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pag_vault_t2"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            guard url.contains("method=list") else {
                throw ListPaginationTestFailure(description: "T-2 unexpected url: \(url)")
            }
            let start = startParam(of: url)
            if start == 0 { return (ok200(request), makeListPageJSON(fsIDRange: 1...1000)) }
            if start == 1000 {
                // errno=-9：shouldRefreshToken(-9)=false（BaiduPanRegression L168 先例已证），非刷新型 → throwIfFailed 直接抛
                let json = "{\"errno\":-9,\"errmsg\":\"file not found\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (ok200(request), "{\"errno\":0,\"list\":[]}".data(using: .utf8)!)
        }

        let client = makePaginationClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        do { _ = try await client.listDirectory(path: "/") } catch { threw = true }
        assert(threw, "T-2: 第 2 页 errno=-9 整体 throw，绝不返回部分结果")
    }

    // ── T-3：errno=0 + list=[]（空目录）→ 返回 [] 不 throw ──
    do {
        print("  ▶ T-3: errno=0 + list=[] (empty dir) → returns [] without throw")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pag_t3")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pag_vault_t3"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            guard url.contains("method=list") else {
                throw ListPaginationTestFailure(description: "T-3 unexpected url: \(url)")
            }
            // 空目录：errno=0 + list=[]，count(0)<pageSize → 判终 break
            return (ok200(request), "{\"errno\":0,\"list\":[]}".data(using: .utf8)!)
        }

        let client = makePaginationClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        var count = -1
        do { let items = try await client.listDirectory(path: "/"); count = items.count } catch { threw = true }
        assert(!threw && count == 0, "T-3: 空目录 errno=0/list=[] 返回 [] 不 throw")
    }

    // ── T-4：恰 1000 条单页 + 次页 errno=0/list=[] → 正常判终返回 1000 条（且不多发第三请求）──
    do {
        print("  ▶ T-4: exactly 1000 single page + next empty → terminates at 1000")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pag_t4")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pag_vault_t4"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class ReqBox: @unchecked Sendable {
            var listHits = 0
            let lock = NSLock()
        }
        let box = ReqBox()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            guard url.contains("method=list") else {
                throw ListPaginationTestFailure(description: "T-4 unexpected url: \(url)")
            }
            box.lock.lock(); box.listHits += 1; box.lock.unlock()
            let start = startParam(of: url)
            if start == 0 { return (ok200(request), makeListPageJSON(fsIDRange: 1...1000)) }
            // 次页空：count(0)<pageSize → 判终 break，不应再请求第三页
            return (ok200(request), "{\"errno\":0,\"list\":[]}".data(using: .utf8)!)
        }

        let client = makePaginationClient(vaultID: vaultID, session: mockSession, store: store)
        let items = try await client.listDirectory(path: "/")
        assert(items.count == 1000, "T-4: 恰 1000 条单页+次页空 → 正常判终返回 1000 条")
        box.lock.lock(); let hits = box.listHits; box.lock.unlock()
        assert(hits == 2, "T-4b: 判终后不多发第三请求（list 命中 \(hits) 次，期望 2）")
    }

    // ── T-5：errno=0 + list 字段缺失（JSON 不含 list）→ 断言 throw（方案 A 加固生效，fail-closed）──
    do {
        print("  ▶ T-5: errno=0 + list field missing → throws .serverError(500) (Plan A guard)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pag_t5")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pag_vault_t5"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            guard url.contains("method=list") else {
                throw ListPaginationTestFailure(description: "T-5 unexpected url: \(url)")
            }
            // errno=0 但 JSON 不含 list 字段 → BaiduPanListResponse.list 解码为 nil
            return (ok200(request), "{\"errno\":0}".data(using: .utf8)!)
        }

        let client = makePaginationClient(vaultID: vaultID, session: mockSession, store: store)
        var caught: Error?
        do { _ = try await client.listDirectory(path: "/") } catch { caught = error }
        assert(caught != nil, "T-5: errno=0+list 缺失 → throw（方案 A guard 加固生效，堵死静默部分返回）")

        // 方向校验：map(errno:-1) 落 BaiduPanErrorMapping.map default 分支 → .serverError(500)
        var serverError500 = false
        if let se = caught as? StorageError, case .serverError(let code, _) = se, code == 500 {
            serverError500 = true
        }
        assert(serverError500, "T-5b: throw 为 StorageError.serverError(500)（map(errno:-1)→default→fail-closed）")
    }

    // ── T-6（静态 grep）：BaiduPanAPIClient.swift 实际请求路径不发 listall ──
    // 锚点收窄（对齐 9ba6cf8）：performGET 的 safeMethods 白名单现含 "listall" 字面量，
    // 但它只是**日志 operation 标签**分类（命中→operation="listall"，未命中→"query"），
    // 不构造任何请求。全文件 grep 会把该标签误判为「调用了 listall」。
    // 故改为断言**真实请求构造点**：`value: "listall"` 查询参数零出现（D-10 ① 原意=禁 listall 接口）。
    do {
        print("  ▶ T-6: static grep — listDirectory issues no listall request")
        let apiPath = #file.replacingOccurrences(
            of: "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanListPaginationRegression.swift",
            with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient.swift")
        guard let src = try? String(contentsOfFile: apiPath, encoding: .utf8) else { throw ListPaginationTestFailure(description: "DEF-154: 源码不可读 \(apiPath)") }  // DEF-154
        assert(!src.contains(#"value: "listall""#),
               "T-6: 无 listall 请求构造点（`value: \"listall\"` 零出现，禁 listall 接口，D-10 ①）")
        assert(src.contains("method=list") && src.contains("xpan/file"),
               "T-6b: list 走 method=list / xpan/file（非 listall/search）")
    }

    // ── T-7：第 2 页 errno=-6 → forceRefresh 经 oauth/2.0/token 刷新 → 重试成功 → 分页继续至完整返回 ──
    do {
        print("  ▶ T-7: page 2 errno=-6 → forceRefresh via oauth/2.0/token → retry → pagination completes")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pag_t7")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pag_vault_t7"
        // 种子凭据：initial_tok 用于第 1 页；clientSecret 非空（forceRefresh 前置条件）
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "key_1", accessToken: "initial_tok", refreshToken: "ref_tok", expiresIn: 3600)

        final class T7Box: @unchecked Sendable {
            var tokenRefreshHits = 0
            let lock = NSLock()
        }
        let box = T7Box()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""

            // oauth/2.0/token 端点：forceRefresh 经注入的 self.session.data(for:) 命中（MockBaiduPanURLProtocol 拦截）
            if url.contains("/oauth/2.0/token") {
                box.lock.lock(); box.tokenRefreshHits += 1; box.lock.unlock()
                let json = "{\"access_token\":\"fresh_tok\",\"refresh_token\":\"fresh_ref\",\"expires_in\":3600}".data(using: .utf8)!
                return (ok200(request), json)
            }

            guard url.contains("method=list") else {
                throw ListPaginationTestFailure(description: "T-7 unexpected url: \(url)")
            }
            let start = startParam(of: url)
            let token = tokenParam(of: url)
            if start == 0 { return (ok200(request), makeListPageJSON(fsIDRange: 1...1000)) }
            if start == 1000 {
                // 首次（initial_tok）返回 errno=-6 触发 forceRefresh；刷新后重试（fresh_tok）返回第二页数据
                if token == "fresh_tok" {
                    return (ok200(request), makeListPageJSON(fsIDRange: 1001...2000))
                }
                let json = "{\"errno\":-6,\"errmsg\":\"token expired\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if start == 2000 { return (ok200(request), makeListPageJSON(fsIDRange: 2001...2300)) }
            return (ok200(request), "{\"errno\":0,\"list\":[]}".data(using: .utf8)!)
        }

        let client = makePaginationClient(vaultID: vaultID, session: mockSession, store: store)
        let items = try await client.listDirectory(path: "/")
        assert(items.count == 2300, "T-7: errno=-6 触发 forceRefresh 后重试成功，分页继续至完整返回 2300 条")

        box.lock.lock(); let hits = box.tokenRefreshHits; box.lock.unlock()
        assert(hits >= 1, "T-7b: forceRefresh 经 oauth/2.0/token 端点刷新（命中 \(hits) 次）")

        // 顺序保持（刷新重试不破坏分页顺序）
        let expected = (1...2300).map { i -> String in String(format: "/f_%04d", i) }
        let paths = items.map { $0.path }
        assert(paths == expected, "T-7c: 刷新重试后顺序保持 /f_0001→/f_2300，无遗漏无重复")
    }

    // ── T-8（静态 grep）：L409 防死循环 throw 存在（代码锚点断言）──
    do {
        print("  ▶ T-8: static grep — anti-infinite-loop guard throw exists (L409)")
        let apiPath = #file.replacingOccurrences(
            of: "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanListPaginationRegression.swift",
            with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient.swift")
        guard let src = try? String(contentsOfFile: apiPath, encoding: .utf8) else { throw ListPaginationTestFailure(description: "DEF-154: 源码不可读 \(apiPath)") }  // DEF-154
        assert(src.contains("BaiduPan listing did not terminate"),
               "T-8: L409 防死循环 throw 存在（\"BaiduPan listing did not terminate\"）")
        assert(src.contains("start > 1_000_000"),
               "T-8b: 防死循环阈值 start > 1_000_000 存在")
    }

    print("✅ [BaiduPan-ListPagination] All T-1~T-8 checks passed")
}
