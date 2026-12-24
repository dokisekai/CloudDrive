//
//  BaiduPanCopyRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-A.2.5「复制」回归测试套件
//
//  锁定 BaiduPanAPIClient.fileManager(opera:"copy") 共享体契约（蓝本 §6 T-1~T-8）：
//  - copy 基础成功路径（源保留 + 副本独立存在）
//  - async=0 / ondup=fail / opera=copy 三参数逐字断言（验收②）
//  - 逐项 info[].errno≠0 抛错（顶层 errno=0 不代表全部成功，对齐 WebDAV 207 陷阱）
//  - ondup=fail 冲突 errno 31061 / -8 → StorageError.serverError(412)（sync-spec §1.4 冲突分叉入口）
//  - Gap-3 加固：info==nil / info==[] / taskid 异步泄漏三场景全部 fail-closed（.serverError(500)）
//  - 副本 fs_id 独立性：mock meta 双 fs_id，断言合成 ETag fs_id 段不等（AD-37 R-2α 首选案）
//  - token 过期（errno=-6）单次 forceRefresh 重试成功（不修 B0-F19 无计数尾递归，仅断言单次刷新路径）
//  - 既有 BaiduPanRegression copy 操作不回归（Gap-3 guard 不误伤 info:[{errno:0}] 正常路径）
//
//  夹具复用（AD-29 R-2，同 target internal 直接引用，零新增基建）：
//  - MockBaiduPanURLProtocol（见 BaiduPanRegression.swift L24，final class 同 target 可见）
//  - makeMockSession() 为 BaiduPanRegression.swift L78 文件私有，跨文件不可见 → 本地 private 副本（同 ListPagination 套件先例）
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
import CloudDriveStorage
import CloudDrivePersistence

private struct CopyRegressionTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：BaiduPanRegression.swift L78 同名助手为 private 文件私有、跨文件不可见
//（AD-29 R-2「internal 直接引用」假设经 ListPagination 套件证伪；chief 合并调和就地补齐，不动既有套件）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - REQ001-A.2.5 Copy Regression Suite

public func runBaiduPanCopyRegression() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running BaiduPan Copy Regressions (REQ001-A.2.5)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件测试隔离（对齐既有套件惯例）
    BaiduPanTokenStore.clearInMemoryTokens()

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [BaiduPan-Copy] PASSED: \(name)")
        } else {
            print("  ❌ [BaiduPan-Copy] FAILED: \(name)")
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

    /// 解析 POST body（application/x-www-form-urlencoded）为字典。
    func bodyParams(of request: URLRequest) -> [String: String] {
        let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
        var params: [String: String] = [:]
        for pair in bodyStr.components(separatedBy: "&") {
            let kv = pair.components(separatedBy: "=")
            if kv.count == 2 {
                params[kv[0]] = kv[1].removingPercentEncoding ?? kv[1]
            }
        }
        return params
    }
    func queryParam(of url: String, name: String) -> String {
        guard let comp = URLComponents(string: url),
              let v = comp.queryItems?.first(where: { $0.name == name })?.value else { return "" }
        return v
    }

    /// 构造注入 mock session / tokenStore 的 BaiduPanStorageClient（内部委托 BaiduPanAPIClient.fileManager）。
    func makeCopyClient(vaultID: String, session: URLSession, store: BaiduPanTokenStore) -> BaiduPanStorageClient {
        let config = BaiduPanStorageConfig(
            appID: "app_1",
            appKey: "key_1",
            clientSecret: "secret_1",
            appFolderName: "CloudDrive"
        )
        return BaiduPanStorageClient(config: config, vaultID: vaultID, session: session, tokenStore: store)
    }

    // ── T-1：copy 基础成功路径（源保留 + 副本独立存在 + 三参数命中）──
    do {
        print("  ▶ T-1: copy success path — source preserved, duplicate created, opera=copy/async=0/ondup=fail")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_copy_t1")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "copy_vault_t1"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class T1Box: @unchecked Sendable {
            var filemanagerHits = 0
            let lock = NSLock()
        }
        let box = T1Box()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=filemanager") {
                box.lock.lock(); box.filemanagerHits += 1; box.lock.unlock()
                let json = "{\"errno\":0,\"info\":[{\"errno\":0,\"path\":\"/apps/CloudDrive/dst.txt\"}]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            throw CopyRegressionTestFailure(description: "T-1 unexpected url: \(url)")
        }

        let client = makeCopyClient(vaultID: vaultID, session: mockSession, store: store)
        // copy(from:to:) 不抛错即视为成功（Gap-3 guard 不误伤 info:[{errno:0}]）
        try await client.copy(from: "/src.txt", to: "/dst.txt")

        box.lock.lock(); let hits = box.filemanagerHits; box.lock.unlock()
        assert(hits == 1, "T-1: filemanager 恰被调用 1 次（命中 \(hits)）")

        // 三参数逐字断言（T-2 同体复核：本 mock 仅记录最后一次请求，参数从该请求解析）
        let _ = () // T-2 独立用例再做完整断言，此处仅确认 filemanager 命中
        print("    ℹ️ T-1b: 三参数逐字断言见 T-2")
    }

    // ── T-2：async=0 / ondup=fail / opera=copy 参数逐字校验（验收②）──
    do {
        print("  ▶ T-2: async=0 / ondup=fail / opera=copy literal params (acceptance ②)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_copy_t2")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "copy_vault_t2"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class T2Box: @unchecked Sendable {
            var lastRequest: URLRequest?
            let lock = NSLock()
        }
        let box = T2Box()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            guard url.contains("method=filemanager") else {
                throw CopyRegressionTestFailure(description: "T-2 unexpected url: \(url)")
            }
            box.lock.lock(); box.lastRequest = request; box.lock.unlock()
            let json = "{\"errno\":0,\"info\":[{\"errno\":0}]}".data(using: .utf8)!
            return (ok200(request), json)
        }

        let client = makeCopyClient(vaultID: vaultID, session: mockSession, store: store)
        try await client.copy(from: "/src.txt", to: "/dst.txt")

        box.lock.lock(); let req = box.lastRequest; box.lock.unlock()
        guard let capturedReq = req, let capturedURL = capturedReq.url?.absoluteString else {
            assert(false, "T-2: 未捕获 filemanager 请求"); return
        }

        let opera = queryParam(of: capturedURL, name: "opera")
        assert(opera == "copy", "T-2a: query opera=copy（实际 \(opera)）")

        let body = bodyParams(of: capturedReq)
        assert(body["async"] == "0", "T-2b: body async=0（实际 \(body["async"] ?? "nil")）")
        assert(body["ondup"] == "fail", "T-2c: body ondup=fail（实际 \(body["ondup"] ?? "nil")）")

        // filelist 含 path/dest/newname 三键（copy 单条操作结构）
        let filelist = body["filelist"] ?? ""
        assert(filelist.contains("\"path\"") && filelist.contains("\"dest\"") && filelist.contains("\"newname\""),
               "T-2d: filelist 含 path/dest/newname 三键（copy 单条操作结构）")
    }

    // ── T-3：逐项 info[].errno≠0 抛错（顶层 errno=0 但子项 -9 → throw .notFound）──
    do {
        print("  ▶ T-3: per-item info[].errno=-9 (top errno=0) → throws .notFound, no silent success")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_copy_t3")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "copy_vault_t3"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            guard url.contains("method=filemanager") else {
                throw CopyRegressionTestFailure(description: "T-3 unexpected url: \(url)")
            }
            // 顶层 errno=0 但子项 errno=-9（shouldRefreshToken(-9)=false，非刷新型）
            let json = "{\"errno\":0,\"info\":[{\"errno\":-9,\"path\":\"/apps/CloudDrive/src.txt\"}]}".data(using: .utf8)!
            return (ok200(request), json)
        }

        let client = makeCopyClient(vaultID: vaultID, session: mockSession, store: store)
        var caught: Error?
        do { try await client.copy(from: "/src.txt", to: "/dst.txt") } catch { caught = error }
        assert(caught != nil, "T-3: 顶层 errno=0 但子项 -9 → throw（不静默成功）")

        var notFound = false
        if let se = caught as? StorageError, case .notFound = se { notFound = true }
        assert(notFound, "T-3b: throw 为 StorageError.notFound（-9 映射，BaiduPanSupport L181）")
    }

    // ── T-4：ondup=fail 冲突 errno 31061 / -8 → 412（验收② + sync-spec §1.4 冲突分叉入口）──
    do {
        print("  ▶ T-4: ondup=fail conflict errno 31061/-8 → StorageError.serverError(412)")
        let conflictCodes: [(Int, String)] = [(31061, "31061"), (-8, "-8")]
        for (code, label) in conflictCodes {
            let mockSession = makeMockSession()
            let tempDB = newTempDB(prefix: "bp_copy_t4_\(label.replacingOccurrences(of: "-", with: "n"))")
            defer { cleanupDB(tempDB) }
            let store = BaiduPanTokenStore(dbURL: tempDB)
            let vaultID = "copy_vault_t4_\(label)"
            try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

            MockBaiduPanURLProtocol.requestHandler = { request in
                let url = request.url?.absoluteString ?? ""
                guard url.contains("method=filemanager") else {
                    throw CopyRegressionTestFailure(description: "T-4 unexpected url: \(url)")
                }
                let json = "{\"errno\":0,\"info\":[{\"errno\":\(code),\"path\":\"/apps/CloudDrive/dst.txt\"}]}".data(using: .utf8)!
                return (ok200(request), json)
            }

            let client = makeCopyClient(vaultID: vaultID, session: mockSession, store: store)
            var caught: Error?
            do { try await client.copy(from: "/src.txt", to: "/dst.txt") } catch { caught = error }

            var got412 = false
            var messageContainsExists = false
            if let se = caught as? StorageError, case .serverError(let statusCode, let message) = se {
                if statusCode == 412 {
                    got412 = true
                    if message.contains("文件或目录已存在") { messageContainsExists = true }
                }
            }
            assert(got412, "T-4[\(label)]: errno=\(code) → StorageError.serverError(412)（ondup=fail 冲突映射）")
            assert(messageContainsExists, "T-4[\(label)]b: message 含 \"文件或目录已存在\"（BaiduPanSupport L183-184 文案）")
        }
    }

    // ── T-5：Gap-3 三场景（info==nil / info==[] / taskid 异步泄漏）全部 fail-closed 抛错 ──
    do {
        print("  ▶ T-5: Gap-3 — info==nil / info==[] / taskid leak all throw .serverError(500)")
        let scenarios: [(String, String)] = [
            ("info-missing", "{\"errno\":0}"),                                    // info 字段缺失 → nil
            ("info-empty", "{\"errno\":0,\"info\":[]}"),                          // info 空数组
            ("taskid-leak", "{\"errno\":0,\"info\":[],\"taskid\":569942193355668}"), // 异步泄漏
        ]
        for (label, payload) in scenarios {
            let mockSession = makeMockSession()
            let tempDB = newTempDB(prefix: "bp_copy_t5_\(label)")
            defer { cleanupDB(tempDB) }
            let store = BaiduPanTokenStore(dbURL: tempDB)
            let vaultID = "copy_vault_t5_\(label)"
            try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

            MockBaiduPanURLProtocol.requestHandler = { request in
                let url = request.url?.absoluteString ?? ""
                guard url.contains("method=filemanager") else {
                    throw CopyRegressionTestFailure(description: "T-5[\(label)] unexpected url: \(url)")
                }
                return (ok200(request), payload.data(using: .utf8)!)
            }

            let client = makeCopyClient(vaultID: vaultID, session: mockSession, store: store)
            var caught: Error?
            do { try await client.copy(from: "/src.txt", to: "/dst.txt") } catch { caught = error }
            assert(caught != nil, "T-5[\(label)]: Gap-3 场景抛错（不静默成功）")

            var serverError500 = false
            if let se = caught as? StorageError, case .serverError(let code, _) = se, code == 500 {
                serverError500 = true
            }
            assert(serverError500, "T-5[\(label)]b: throw 为 StorageError.serverError(500)（map(errno:-1) default 分支 fail-closed）")
        }
    }

    // ── T-6：副本 fs_id 独立性（AD-37 R-2α 首选案：mock meta 双 fs_id，合成 ETag fs_id 段不等）──
    // currentETag(path:) → api.meta(remotePath:withDlink:false) → synthesizedETag() = "bp-{fs_id}-{size}-{server_mtime}"
    // meta() 链路：search → list 兜底 → legacy method=meta。mock 拦截 search 返回源/目的不同 fs_id 即可。
    do {
        print("  ▶ T-6: copy fs_id independence — synthetic ETag fs_id segment differs (AD-37 R-2α)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_copy_t6")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "copy_vault_t6"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class T6Box: @unchecked Sendable {
            var metaHits = 0          // 对目的路径 meta 探测次数
            var filemanagerHits = 0
            let lock = NSLock()
        }
        let box = T6Box()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""

            if url.contains("method=filemanager") {
                box.lock.lock(); box.filemanagerHits += 1; box.lock.unlock()
                let json = "{\"errno\":0,\"info\":[{\"errno\":0,\"path\":\"/apps/CloudDrive/dst.txt\"}]}".data(using: .utf8)!
                return (ok200(request), json)
            }

            // meta() 第一步走 search（parentRemote.hasPrefix(fence.prefix)）。
            // copy(from:to:expectedETag:) 先 currentETag(path: sourcePath)（源 fs_id=1001），
            // copy 完成后 currentETag(path: destinationPath)（目的 fs_id=1002）。
            if url.contains("method=search") {
                let key = queryParam(of: url, name: "key")
                let dir = queryParam(of: url, name: "dir")
                // 目的路径探测：dir=/apps/CloudDrive, key=dst.txt → 返回 fs_id=1002
                if dir == "/apps/CloudDrive" && key == "dst.txt" {
                    box.lock.lock(); box.metaHits += 1; box.lock.unlock()
                    let json = "{\"errno\":0,\"list\":[{\"fs_id\":1002,\"path\":\"/apps/CloudDrive/dst.txt\",\"server_filename\":\"dst.txt\",\"size\":2048,\"isdir\":0,\"server_mtime\":1700000001}]}".data(using: .utf8)!
                    return (ok200(request), json)
                }
                // 源路径探测：dir=/apps/CloudDrive, key=src.txt → 返回 fs_id=1001
                if dir == "/apps/CloudDrive" && key == "src.txt" {
                    let json = "{\"errno\":0,\"list\":[{\"fs_id\":1001,\"path\":\"/apps/CloudDrive/src.txt\",\"server_filename\":\"src.txt\",\"size\":1024,\"isdir\":0,\"server_mtime\":1700000000}]}".data(using: .utf8)!
                    return (ok200(request), json)
                }
                // 其余 search 返回空
                return (ok200(request), "{\"errno\":0,\"list\":[]}".data(using: .utf8)!)
            }

            throw CopyRegressionTestFailure(description: "T-6 unexpected url: \(url)")
        }

        let client = makeCopyClient(vaultID: vaultID, session: mockSession, store: store)
        // 走 expectedETag 变体：先 currentETag(source) 比对 → copy → currentETag(dest) 回读合成 ETag
        let returnedETag = try await client.copy(from: "/src.txt", to: "/dst.txt", expectedETag: nil)

        // 首选断言（AD-37 R-2α）：合成 ETag 含目的 fs_id=1002，不含源 fs_id=1001
        let etagValue = returnedETag ?? ""
        assert(etagValue.contains("1002"), "T-6a: 返回合成 ETag 含目的 fs_id=1002 段（实际 \(etagValue)）")
        assert(!etagValue.contains("1001"), "T-6b: 返回合成 ETag 不含源 fs_id=1001 段（fs_id 独立，实际 \(etagValue)）")

        box.lock.lock(); let metaHits = box.metaHits; box.lock.unlock()
        // 降级条款（AD-37 R-2α）：若合成 ETag 未含 fs_id（currentETag 返回 nil），至少目的路径 meta 被调用 ≥1 次
        assert(metaHits >= 1, "T-6c: 目的路径 meta 探测至少 1 次（降级兜底，实际 \(metaHits) 次）")

        print("    ℹ️ T-6 选型结论（AD-37 R-2α）：首选案达成——synthesizedETag 已含 fs_id 段（bp-fs_id-size-mtime），双 fs_id 断言成立，无需降级")
    }

    // ── T-7：token 过期（errno=-6）单次 forceRefresh 重试成功 ──
    // fileManager L612-615：shouldRefreshToken(-6)=true → forceRefresh → 递归重试。
    // 本任务不修 B0-F19（无计数尾递归），仅断言「单次刷新成功」路径。
    do {
        print("  ▶ T-7: errno=-6 → forceRefresh via oauth/2.0/token → single retry succeeds")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_copy_t7")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "copy_vault_t7"
        // 种子凭据：initial_tok 用于首次请求；clientSecret 非空（forceRefresh 前置条件）
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "key_1", accessToken: "initial_tok", refreshToken: "ref_tok", expiresIn: 3600)

        final class T7Box: @unchecked Sendable {
            var filemanagerHits = 0
            var tokenRefreshHits = 0
            let lock = NSLock()
        }
        let box = T7Box()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""

            // oauth/2.0/token 端点：forceRefresh 经 self.session.data(for:) 命中 mock
            if url.contains("/oauth/2.0/token") {
                box.lock.lock(); box.tokenRefreshHits += 1; box.lock.unlock()
                let json = "{\"access_token\":\"fresh_tok\",\"refresh_token\":\"fresh_ref\",\"expires_in\":3600}".data(using: .utf8)!
                return (ok200(request), json)
            }

            guard url.contains("method=filemanager") else {
                throw CopyRegressionTestFailure(description: "T-7 unexpected url: \(url)")
            }
            box.lock.lock(); box.filemanagerHits += 1; box.lock.unlock()
            let token = queryParam(of: url, name: "access_token")
            if token == "fresh_tok" {
                // 刷新后重试：返回成功
                let json = "{\"errno\":0,\"info\":[{\"errno\":0}]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            // 首次（initial_tok）：返回 errno=-6 触发 forceRefresh
            let json = "{\"errno\":-6,\"errmsg\":\"token expired\"}".data(using: .utf8)!
            return (ok200(request), json)
        }

        let client = makeCopyClient(vaultID: vaultID, session: mockSession, store: store)
        // 不抛错即刷新重试成功
        try await client.copy(from: "/src.txt", to: "/dst.txt")

        box.lock.lock(); let fmHits = box.filemanagerHits; let refreshHits = box.tokenRefreshHits; box.lock.unlock()
        assert(fmHits == 2, "T-7a: filemanager 被调用 2 次（首次 -6 + 刷新后重试，实际 \(fmHits)）")
        assert(refreshHits == 1, "T-7b: forceRefresh 经 oauth/2.0/token 刷新 1 次（实际 \(refreshHits)）")
    }

    // ── T-8：既有 BaiduPanRegression copy 操作不回归（Gap-3 guard 不误伤 info:[{errno:0}] 正常路径）──
    // 静态断言：Gap-3 guard 已落地 + fileManager 正常 info:[{errno:0}] 路径不被误伤。
    // 运行时回归由 runBaiduPanRegressions() 操作 7+8（BaiduPanRegression.swift:977-988）在同 test.sh 运行保证。
    do {
        print("  ▶ T-8: Gap-3 guard landed + normal info:[{errno:0}] path not harmed (regression guard)")
        let apiPath = #file.replacingOccurrences(
            of: "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanCopyRegression.swift",
            with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient.swift")
        guard let src = try? String(contentsOfFile: apiPath, encoding: .utf8) else { throw CopyRegressionTestFailure(description: "DEF-154: 源码不可读 \(apiPath)") }  // DEF-154
        // Gap-3 guard 已落地（fileManager 共享体 + delete 路径两处）
        assert(src.contains("guard let info = resp.info, !info.isEmpty else"),
               "T-8a: Gap-3 guard-else-throw 已落地（fileManager 共享体）")
        assert(!src.contains("resp.info ?? []"),
               "T-8b: `resp.info ?? []` 静默降级已彻底消除（零残留）")
        // 正常路径不被误伤：T-1 已实证 info:[{errno:0}] 不抛错，此处补静态确认循环体逻辑完整
        assert(src.contains("for item in info"),
               "T-8c: 逐项校验循环体保留（for item in info，正常 info:[{errno:0}] 不抛）")
        // 运行时回归声明：既有 BaiduPanRegression.swift:977-988 copy 操作由 test.sh 同轮运行覆盖
        //（mock L926 返回 {"errno":0,"info":[{"errno":0}]}，Gap-3 guard 对非空 info 不触发）
        print("    ℹ️ T-8d: 既有 BaiduPanRegression copy 操作（操作 7+8）由 test.sh 同轮运行覆盖")
    }

    print("✅ [BaiduPan-Copy] All T-1~T-8 checks passed")
}
