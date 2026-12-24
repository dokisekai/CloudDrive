//
//  BaiduPanDownloadRangeRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-A.2.2「下载 + Range 读取」回归测试套件
//
//  锁定 BaiduPan downloadRange / downloadRemote 的 Range 头逐字传递、dlink 302 重定向
//  UA+Range 头保留（BaiduPanDownloadDelegate）、31360「仅一次」防死循环 flag、31326/31362
//  诊断日志与 throw 类型（蓝本 §7 T-1~T-18）。
//
//  夹具复用（AD-29 R-2，同 target internal 直接引用，零新增基建）：
//  - MockBaiduPanURLProtocol（见 BaiduPanRegression.swift L24，internal 跨文件可见）
//  - makeMockSession 为 BaiduPanRegression.swift 文件私有，本套件补本地副本（A.2.1/A.2.5 先例）
//
//  偏离自报（D-1~D-5）见本套件源码内 DEF 编号注记。
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
@testable import CloudDriveStorage
import CloudDrivePersistence

private struct DownloadRangeTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：makeMockSession 为 BaiduPanRegression.swift L78 同名助手为 private 文件私有、跨文件不可见
//（AD-29 R-2「internal 直接引用」假设经编译证伪；chief 合并调和就地补齐，不动既有套件）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - REQ001-A.2.2 Download Range Regression Suite

public func runBaiduPanDownloadRangeRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("⬇️ Running BaiduPan Download Range Regressions (REQ001-A.2.2)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件测试隔离（对齐 BaiduPanRegression 既有惯例）
    BaiduPanTokenStore.clearInMemoryTokens()

    var failCount = 0
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [BaiduPan-DownloadRange] PASSED: \(name)")
        } else {
            print("  ❌ [FAIL] [BaiduPan-DownloadRange] FAILED: \(name)")
            failCount += 1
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
    func makeClient(vaultID: String, session: URLSession, store: BaiduPanTokenStore) -> BaiduPanStorageClient {
        let config = BaiduPanStorageConfig(
            appID: "app_1",
            appKey: "key_1",
            clientSecret: "secret_1",
            appFolderName: "CloudDrive"
        )
        return BaiduPanStorageClient(config: config, vaultID: vaultID, session: session, tokenStore: store)
    }

    // 源码路径解析（参照 CreatePipeline T-1 的 #file 替换惯例）
    let testsDir = "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanDownloadRangeRegression.swift"
    let storageClientPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanStorageClient.swift")
    let delegatePath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanDownloadDelegate.swift")
    let supportPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanSupport.swift")
    let regressionSuitePath = #file.replacingOccurrences(of: testsDir, with: "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanRegression.swift")

    // 100 字节 mock 文件：bytes 0x00..0x63
    let mockFileBytes = Data((0..<100).map { UInt8($0) })

    // ── T-1~T-5 / T-9：downloadRange 基础契约 + 31360 首次刷新后成功 ──
    // 用 downloadRange（非 downloadFile）避免 L135 currentETag 噪音（D-4：DEF-072 交叉注记 AD-36 R-6α 不吸收）
    do {
        print("  ▶ T-1~T-5/T-9: downloadRange Range header exact + slice content + dlink transmission + 31360 first refresh")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_dl_t1")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "dl_vault_t1"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        var metaDlink1Count = 0
        var v1HitCount = 0
        var v2HitCount = 0
        var capturedRangeHeader: String?

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""

            // DEF-071：meta() stage 1（search）+ stage 2 listDirectory(父=root) 现透传；补空命中落 stage 3。
            if url.contains("method=search") || url.contains("method=list") {
                return (ok200(request), "{\"errno\": 0, \"list\": []}".data(using: .utf8)!)
            }
            if url.contains("method=meta") && url.contains("dlink=1") {
                metaDlink1Count += 1
                // 首次返回 v1（将触发 31360），第二次返回 v2（成功）
                let dlink = metaDlink1Count == 1
                    ? "https://d.pcs.baidu.com/file/v1_marker"
                    : "https://d.pcs.baidu.com/file/v2_marker"
                let json = """
                {"errno": 0, "list": [{"fs_id": 7788, "path": "/apps/CloudDrive/test.bin", "server_filename": "test.bin", "size": 100, "isdir": 0, "dlink": "\(dlink)"}]}
                """.data(using: .utf8)!
                return (ok200(request), json)
            }

            if url.contains("v1_marker") {
                v1HitCount += 1
                // errno 31360 = dlink expired（HTTP 200 + JSON body，模拟百度 CDN 业务错误）
                let json = "{\"errno\": 31360, \"errmsg\": \"dlink expired\"}".data(using: .utf8)!
                return (ok200(request), json)
            }

            if url.contains("v2_marker") {
                v2HitCount += 1
                capturedRangeHeader = request.value(forHTTPHeaderField: "Range")
                // 返回 bytes=0-49 分片（206 Partial Content）
                let slice = mockFileBytes.subdata(in: 0..<50)
                return (HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil, headerFields: ["Content-Range": "bytes 0-49/100"])!, slice)
            }

            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        let data = try await client.downloadRange(path: "/test.bin", range: 0...49)

        // T-1: Range 头逐字 bytes=0-49（无 off-by-one）
        assert(capturedRangeHeader == "bytes=0-49",
               "T-1: Range header formatted exactly as bytes=0-49 (captured: \(capturedRangeHeader ?? "nil"))")
        // T-2: 分片内容断言（50 字节，逐字节匹配 mockFileBytes[0...49]）
        assert(data.count == 50, "T-2: downloaded 50 bytes via range read")
        assert(data == mockFileBytes.subdata(in: 0..<50), "T-2: slice content matches mockFileBytes[0...49] byte-for-byte")
        // T-3: dlink 传递（v1 + v2 均被下载请求命中）
        assert(v1HitCount == 1, "T-3: dlink v1 transmitted (download hit v1_marker once)")
        assert(v2HitCount == 1, "T-3: dlink v2 transmitted (download hit v2_marker once)")
        // T-4: errno 31360 首次触发 invalidate+flag+continue（v1 命中一次后刷新到 v2）
        assert(v1HitCount == 1 && v2HitCount == 1,
               "T-4: first 31360 triggered invalidate+flag+continue (refreshed v1→v2, no throw)")
        // T-5: 刷新后 v2 下载成功（data 非空 + 50 字节）
        assert(v2HitCount == 1 && data.count == 50,
               "T-5: after refresh, fresh dlink v2 downloaded successfully")
        // T-9: meta dlink=1 调用计数 == 2（一次刷新后成功）
        assert(metaDlink1Count == 2,
               "T-9: meta dlink=1 call count == 2 (one refresh then success, got \(metaDlink1Count))")
    }

    // ── T-6 / T-10：第二次 31360 → throw（不再重取，防死循环）──
    do {
        print("  ▶ T-6/T-10: second consecutive 31360 → throw (no second refresh, anti-infinite-loop)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_dl_t6")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "dl_vault_t6"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        var metaDlink1Count = 0
        var downloadHitCount = 0

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // DEF-071：meta() stage 1（search）+ stage 2 listDirectory(父=root) 现透传；补空命中落 stage 3。
            if url.contains("method=search") || url.contains("method=list") {
                return (ok200(request), "{\"errno\": 0, \"list\": []}".data(using: .utf8)!)
            }
            if url.contains("method=meta") && url.contains("dlink=1") {
                metaDlink1Count += 1
                let json = """
                {"errno": 0, "list": [{"fs_id": 9900, "path": "/apps/CloudDrive/test.bin", "server_filename": "test.bin", "size": 100, "isdir": 0, "dlink": "https://d.pcs.baidu.com/file/always31360"}]}
                """.data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("always31360") {
                downloadHitCount += 1
                let json = "{\"errno\": 31360, \"errmsg\": \"dlink expired\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        var thrownError: Error?
        do {
            _ = try await client.downloadRange(path: "/test.bin", range: 0...49)
        } catch {
            threw = true
            thrownError = error
        }
        // T-6: 第二次 31360 → throw（不再二次重取）
        assert(threw, "T-6: second consecutive 31360 throws (no infinite refresh loop)")
        assert(downloadHitCount == 2, "T-6: download hit twice (two 31360 responses) then threw (got \(downloadHitCount))")
        // T-10: meta dlink=1 调用计数 == 2（两次 31360 后 throw，无第三次重取）
        assert(metaDlink1Count == 2,
               "T-10: meta dlink=1 call count == 2 (two 31360s then throw, got \(metaDlink1Count))")
        // throw 类型应为 serverError(410)（31360 → map → serverError 410）
        if let storageErr = thrownError as? StorageError {
            if case .serverError(let code, _) = storageErr {
                assert(code == 410, "T-6: 31360 maps to serverError(410) (got \(code))")
            } else {
                assert(false, "T-6: 31360 should map to .serverError (got \(storageErr))")
            }
        } else {
            assert(false, "T-6: thrown error should be StorageError (got \(String(describing: thrownError)))")
        }
    }

    // ── T-7 / T-8：delegate 直测为主选（AD-36 R-3α）+ 302 两跳次级非致命检查 ──
    do {
        print("  ▶ T-7/T-8: BaiduPanDownloadDelegate direct test (UA + Range preserved on redirect)")
        let delegate = BaiduPanDownloadDelegate(
            onProgress: { _ in },
            userAgent: BaiduPanAPIClient.userAgent,
            rangeHeader: "bytes=0-49"
        )

        // 构造 redirect 场景：originalReq → 302 → newReq（URLSession 默认 newReq 不带原始自定义头）
        let redirectResponse = HTTPURLResponse(
            url: URL(string: "https://d.pcs.baidu.com/file/source")!,
            statusCode: 302,
            httpVersion: nil,
            headerFields: ["Location": "https://cdn.example.com/target"]
        )!
        let newRequest = URLRequest(url: URL(string: "https://cdn.example.com/target")!)
        // newRequest 默认不携带 UA/Range（模拟 URLSession 默认 redirect 行为）
        let dummyTask = URLSession.shared.downloadTask(with: URL(string: "https://d.pcs.baidu.com/file/source")!)

        var capturedRequest: URLRequest?
        delegate.urlSession(
            URLSession.shared,
            task: dummyTask,
            willPerformHTTPRedirection: redirectResponse,
            newRequest: newRequest,
            completionHandler: { result in capturedRequest = result }
        )

        // T-7: UA 保留（minimal header set=R-2β）
        assert(capturedRequest != nil, "T-7: delegate returned non-nil redirected request")
        assert(capturedRequest?.value(forHTTPHeaderField: "User-Agent") == BaiduPanAPIClient.userAgent,
               "T-7: redirected request preserves User-Agent=pan.baidu.com (minimal header set R-2β)")
        // T-8: Range 保留
        assert(capturedRequest?.value(forHTTPHeaderField: "Range") == "bytes=0-49",
               "T-8: redirected request preserves Range=bytes=0-49 (minimal header set R-2β)")
        assert(capturedRequest?.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
               "Redirect keeps identity encoding for an exact byte range")

        // ── 次级非致命检查：URLProtocol 302 两跳端到端 ──
        // 失败仅 print 警告，不计入 failCount（delegate 直测 T-7/T-8 为权威主选，AD-36 R-3α）
        do {
            let redirSession = makeMockSession()
            let tempDB2 = newTempDB(prefix: "bp_dl_t7redir")
            defer { cleanupDB(tempDB2) }
            let store2 = BaiduPanTokenStore(dbURL: tempDB2)
            let vaultID2 = "dl_vault_t7r"
            try store2.saveAuthorized(vaultID: vaultID2, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

            var redirTargetUA: String?
            var redirTargetRange: String?

            MockBaiduPanURLProtocol.requestHandler = { request in
                let url = request.url?.absoluteString ?? ""
                // DEF-071：meta() stage 1（search）+ stage 2 listDirectory(父=root) 现透传；补空命中落 stage 3。
                if url.contains("method=search") || url.contains("method=list") {
                    return (ok200(request), "{\"errno\": 0, \"list\": []}".data(using: .utf8)!)
                }
                if url.contains("method=meta") && url.contains("dlink=1") {
                    let json = """
                    {"errno": 0, "list": [{"fs_id": 5599, "path": "/apps/CloudDrive/redir.bin", "server_filename": "redir.bin", "size": 100, "isdir": 0, "dlink": "https://d.pcs.baidu.com/file/redirect_source"}]}
                    """.data(using: .utf8)!
                    return (ok200(request), json)
                }
                if url.contains("redirect_source") {
                    // 302 重定向到 redirect_target（Location 头）
                    return (HTTPURLResponse(url: request.url!, statusCode: 302, httpVersion: nil, headerFields: ["Location": "https://cdn.example.com/redirect_target"])!, Data())
                }
                if url.contains("redirect_target") {
                    redirTargetUA = request.value(forHTTPHeaderField: "User-Agent")
                    redirTargetRange = request.value(forHTTPHeaderField: "Range")
                    let slice = mockFileBytes.subdata(in: 0..<10)
                    return (HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil, headerFields: ["Content-Range": "bytes 0-9/100"])!, slice)
                }
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }

            let client2 = makeClient(vaultID: vaultID2, session: redirSession, store: store2)
            _ = try await client2.downloadRange(path: "/redir.bin", range: 0...9)

            if redirTargetUA == BaiduPanAPIClient.userAgent && redirTargetRange == "bytes=0-9" {
                print("  ✅ [BaiduPan-DownloadRange] SECONDARY: 302 two-hop redirect preserved UA+Range (URLProtocol end-to-end)")
            } else {
                print("  ⚠️ [BaiduPan-DownloadRange] SECONDARY WARNING: 302 two-hop redirect header capture incomplete (UA=\(redirTargetUA ?? "nil"), Range=\(redirTargetRange ?? "nil")) — delegate direct test (T-7/T-8) is authoritative")
            }
        } catch {
            print("  ⚠️ [BaiduPan-DownloadRange] SECONDARY WARNING: 302 two-hop redirect flow threw \(error) — delegate direct test (T-7/T-8) is authoritative")
        }
    }

    // ── T-11：31326 动态 throw 类型断言（permissionDenied）──
    do {
        print("  ▶ T-11: errno 31326 dynamic throw → permissionDenied (anti-leech)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_dl_t11")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "dl_vault_t11"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // DEF-071：meta() stage 1（search）+ stage 2 listDirectory(父=root) 现透传；补空命中落 stage 3。
            if url.contains("method=search") || url.contains("method=list") {
                return (ok200(request), "{\"errno\": 0, \"list\": []}".data(using: .utf8)!)
            }
            if url.contains("method=meta") && url.contains("dlink=1") {
                let json = """
                {"errno": 0, "list": [{"fs_id": 3311, "path": "/apps/CloudDrive/ua.bin", "server_filename": "ua.bin", "size": 100, "isdir": 0, "dlink": "https://d.pcs.baidu.com/file/ua_check"}]}
                """.data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("ua_check") {
                // errno 31326 = 防盗链命中（HTTP 200 + JSON body）
                let json = "{\"errno\": 31326, \"errmsg\": \"anti-leech\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        var thrownError: Error?
        do {
            _ = try await client.downloadRange(path: "/ua.bin", range: 0...9)
        } catch {
            threw = true
            thrownError = error
        }
        // T-11: errno 31326 → throw（非 dlinkExpiredCode/31066/-9，不重试）
        assert(threw, "T-11: errno 31326 throws (no retry — not dlinkExpiredCode/31066/-9)")
        if let storageErr = thrownError as? StorageError {
            if case .permissionDenied = storageErr {
                assert(true, "T-11: 31326 maps to .permissionDenied (taxonomy unchanged)")
            } else {
                assert(false, "T-11: 31326 should map to .permissionDenied (got \(storageErr))")
            }
        } else {
            assert(false, "T-11: thrown error should be StorageError (got \(String(describing: thrownError)))")
        }
    }

    // ── T-12：31362 动态 throw 类型断言 + Logger 静态 grep（AD-36 R-4β）──
    do {
        print("  ▶ T-12: errno 31362 dynamic throw → serverError(400) + Logger.shared.error static grep")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_dl_t12")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "dl_vault_t12"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // DEF-071：meta() stage 1（search）+ stage 2 listDirectory(父=root) 现透传；补空命中落 stage 3。
            if url.contains("method=search") || url.contains("method=list") {
                return (ok200(request), "{\"errno\": 0, \"list\": []}".data(using: .utf8)!)
            }
            if url.contains("method=meta") && url.contains("dlink=1") {
                let json = """
                {"errno": 0, "list": [{"fs_id": 3312, "path": "/apps/CloudDrive/sig.bin", "server_filename": "sig.bin", "size": 100, "isdir": 0, "dlink": "https://d.pcs.baidu.com/file/sig_check"}]}
                """.data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("sig_check") {
                // errno 31362 = 下载签名错误（HTTP 200 + JSON body）
                let json = "{\"errno\": 31362, \"errmsg\": \"signature error\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        var thrownError: Error?
        do {
            _ = try await client.downloadRange(path: "/sig.bin", range: 0...9)
        } catch {
            threw = true
            thrownError = error
        }
        // T-12 动态：31362 → throw（非 dlinkExpiredCode/31066/-9，不重试）
        assert(threw, "T-12: errno 31362 throws (no retry — not dlinkExpiredCode/31066/-9)")
        if let storageErr = thrownError as? StorageError {
            if case .serverError(let code, _) = storageErr {
                assert(code == 400, "T-12: 31362 maps to serverError(400) (got \(code))")
            } else {
                assert(false, "T-12: 31362 should map to .serverError (got \(storageErr))")
            }
        } else {
            assert(false, "T-12: thrown error should be StorageError (got \(String(describing: thrownError)))")
        }

        // T-12 静态 grep：Logger.shared.error 含 errno 31326/31362 字样（AD-36 R-4β Logger 静态 grep 方案）
        guard let src = try? String(contentsOfFile: storageClientPath, encoding: .utf8) else { throw DownloadRangeTestFailure(description: "DEF-154: 源码不可读 \(storageClientPath)") }  // DEF-154
        assert(src.contains("Logger.shared.error") && src.contains("errno 31326") && src.contains("errno 31362"),
               "T-12: Logger.shared.error lines contain errno 31326 + 31362 diagnostics (AD-36 R-4β)")
    }

    // ── T-13：静态 grep — download 区无 URLComponents( 函数调用形态 ──
    // D-3 口径调整：函数调用形态 "URLComponents(" 才算违规；注释/日志字面量 "URLComponents" 无括号不算
    do {
        print("  ▶ T-13: static grep — no URLComponents( call form in BaiduPanStorageClient")
        guard let src = try? String(contentsOfFile: storageClientPath, encoding: .utf8) else { throw DownloadRangeTestFailure(description: "DEF-154: 源码不可读 \(storageClientPath)") }  // DEF-154
        assert(!src.contains("URLComponents("),
               "T-13: no URLComponents( call form in BaiduPanStorageClient (dlink 签名不被重编码，防 errno 31362)")
    }

    // ── T-14：UA 字面量静态存在 ──
    do {
        print("  ▶ T-14: static — User-Agent literal pan.baidu.com present")
        guard let src = try? String(contentsOfFile: storageClientPath, encoding: .utf8) else { throw DownloadRangeTestFailure(description: "DEF-154: 源码不可读 \(storageClientPath)") }  // DEF-154
        assert(src.contains("pan.baidu.com"),
               "T-14: User-Agent literal pan.baidu.com present in BaiduPanStorageClient")
    }

    // ── T-15：willPerformHTTPRedirection 存在 ──
    do {
        print("  ▶ T-15: static — willPerformHTTPRedirection exists in delegate")
        guard let src = try? String(contentsOfFile: delegatePath, encoding: .utf8) else { throw DownloadRangeTestFailure(description: "DEF-154: 源码不可读 \(delegatePath)") }  // DEF-154
        assert(src.contains("willPerformHTTPRedirection"),
               "T-15: BaiduPanDownloadDelegate implements willPerformHTTPRedirection (302 redirect header preservation)")
    }

    // ── T-16：errno taxonomy 不变（31360/31066/-9/31326/31362 各分支映射未改）──
    // 注：A.2.9 classify 委托重构后，map() 内部由 switch(errno) 改为 switch(classify(errno))，
    //     旧源码结构 grep（"case -9, 31066:"/"case 31326:"）不再适用；改为运行时行为断言保语义不变。
    do {
        print("  ▶ T-16: errno taxonomy unchanged (31360/31066/-9/31326/31362 mappings)")
        guard let src = try? String(contentsOfFile: supportPath, encoding: .utf8) else { throw DownloadRangeTestFailure(description: "DEF-154: 源码不可读 \(supportPath)") }  // DEF-154
        assert(src.contains("dlinkExpiredCode = 31360"), "T-16: dlinkExpiredCode = 31360 unchanged")
        assert(src.contains("case 31360:") && src.contains("statusCode: 410"), "T-16: 31360 → serverError(410) unchanged")
        assert(src.contains("case 31362:") && src.contains("statusCode: 400"), "T-16: 31362 → serverError(400) unchanged")
        // 运行时行为断言（classify 委托重构后替代源码结构 grep）：
        if case .notFound = BaiduPanErrorMapping.map(errno: -9, errmsg: nil) {
            assert(true, "T-16: -9 → notFound unchanged")
        } else { assert(false, "T-16: -9 → notFound unchanged") }
        if case .notFound = BaiduPanErrorMapping.map(errno: 31066, errmsg: nil) {
            assert(true, "T-16: 31066 → notFound unchanged")
        } else { assert(false, "T-16: 31066 → notFound unchanged") }
        if case .permissionDenied = BaiduPanErrorMapping.map(errno: 31326, errmsg: nil) {
            assert(true, "T-16: 31326 → permissionDenied unchanged")
        } else { assert(false, "T-16: 31326 → permissionDenied unchanged") }
    }

    // ── T-17：既有 BaiduPanRegression 下载相关用例不回归守卫（静态存在性）──
    do {
        print("  ▶ T-17: existing BaiduPanRegression download cases present (regression guard)")
        guard let src = try? String(contentsOfFile: regressionSuitePath, encoding: .utf8) else { throw DownloadRangeTestFailure(description: "DEF-154: 源码不可读 \(regressionSuitePath)") }  // DEF-154
        assert(src.contains("Verifying Range download"), "T-17: BaiduPanRegression test #7 (Range download) present")
        assert(src.contains("dlink renewal on expiration"), "T-17: BaiduPanRegression test #11 (dlink renewal) present")
        assert(src.contains("downloadRange"), "T-17: BaiduPanRegression downloadRange usage present")
    }

    // Validate bytes and revision through the same public storage entry point used by Finder.
    do {
        let session = makeMockSession()
        let db = newTempDB(prefix: "bp_dl_validate")
        defer { cleanupDB(db) }
        let store = BaiduPanTokenStore(dbURL: db)
        let vaultID = "dl_validate_revision"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k",
                                 accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        store.storeDlink(path: BaiduPanAPIClient.scopedVaultPathKey(vaultID: vaultID, path: "/apps/CloudDrive/strict.bin"),
                         dlink: "https://d.pcs.baidu.com/file/stale_cache", fsID: 8899)
        let client = makeClient(vaultID: vaultID, session: session, store: store)
        let bytes = mockFileBytes.subdata(in: 10..<20)
        var status = 206
        var headers = ["Content-Range": "bytes 10-19/100"]
        var payload = bytes
        var cdnHits = 0
        var hitStaleLink = false
        var lastRequest: URLRequest?
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=search") || url.contains("method=list") {
                return (ok200(request), Data(#"{"errno":0,"list":[]}"#.utf8))
            }
            if url.contains("method=meta") && url.contains("dlink=1") {
                return (ok200(request), Data(#"{"errno":0,"list":[{"fs_id":8899,"path":"/apps/CloudDrive/strict.bin","server_filename":"strict.bin","size":100,"server_mtime":1234,"isdir":0,"dlink":"https://d.pcs.baidu.com/file/fresh_strict"}]}"#.utf8))
            }
            if url.contains("stale_cache") { hitStaleLink = true }
            if url.contains("fresh_strict") || url.contains("stale_cache") {
                cdnHits += 1
                lastRequest = request
                return (HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: headers)!, payload)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { MockBaiduPanURLProtocol.requestHandler = nil }
        let tag = BaiduPanSyntheticETag(fsID: 8899, size: 100, serverMtime: 1234).stringValue
        let result = try await client.downloadRange(path: "/strict.bin", range: 10...19, expectedETag: tag)
        assert(result == bytes && cdnHits == 1 && !hitStaleLink, "Verified partial read bypasses stale unversioned dlink")
        assert(lastRequest?.value(forHTTPHeaderField: "If-Match") == nil
               && lastRequest?.value(forHTTPHeaderField: "Accept-Encoding") == "identity",
               "Use identity encoding, never send the synthetic tag as an HTTP If-Match")

        func expectRejected(tag: String, code: Int, label: String) async {
            do {
                _ = try await client.downloadRange(path: "/strict.bin", range: 10...19, expectedETag: tag)
                assert(false, label)
            } catch let error as StorageError {
                assert(error.statusCode == code, label)
            } catch {
                assert(false, label)
            }
        }
        let beforeMismatch = cdnHits
        let staleTag = BaiduPanSyntheticETag(fsID: 8899, size: 100, serverMtime: 1233).stringValue
        await expectRejected(tag: staleTag, code: 412, label: "Changed revision is rejected as 412")
        assert(cdnHits == beforeMismatch, "Changed revision makes no CDN request")
        headers = ["Content-Range": "bytes 0-9/100"]
        await expectRejected(tag: tag, code: 502, label: "Same-length wrong byte offsets are rejected")
        headers = [:]
        await expectRejected(tag: tag, code: 502, label: "Partial response missing Content-Range is rejected")
        headers = ["Content-Range": "bytes 10-19/101"]
        await expectRejected(tag: tag, code: 412, label: "CDN total must agree with metadata revision size")
        headers = ["Content-Range": "bytes 10-19/100"]
        payload = Data(bytes.dropLast())
        await expectRejected(tag: tag, code: 502, label: "Short partial body is rejected")
        payload = bytes
        status = 200
        await expectRejected(tag: tag, code: 502, label: "200 response is rejected even if body length matches")

        let target = FileManager.default.temporaryDirectory.appendingPathComponent("bp_full_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: target) }
        let original = Data("preserve local file".utf8)
        try original.write(to: target)
        let beforeFullMismatch = cdnHits
        do {
            _ = try await client.downloadFile(path: "/strict.bin", to: target, expectedETag: staleTag) { _ in }
            assert(false, "Versioned full read rejects stale metadata")
        } catch let error as StorageError {
            assert(error.statusCode == 412 && cdnHits == beforeFullMismatch,
                   "Versioned full read rejects stale metadata before requesting CDN")
        }
        assert((try? Data(contentsOf: target)) == original, "Stale full read leaves original destination unchanged")
        do {
            _ = try await client.downloadFile(path: "/strict.bin", to: target, expectedETag: tag) { _ in }
            assert(false, "Versioned full read rejects truncated 200 payload")
        } catch let error as StorageError {
            assert(error.statusCode == 412 && (try? Data(contentsOf: target)) == original,
                   "Versioned full read rejects truncated bytes without replacing destination")
        }
        payload = mockFileBytes
        let deliveredTag = try await client.downloadFile(path: "/strict.bin", to: target, expectedETag: tag) { _ in }
        assert(deliveredTag == tag && (try? Data(contentsOf: target)) == mockFileBytes,
               "Versioned full read commits only matching bytes and returns the linked revision")

        let initialCDNHits = cdnHits
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=search") || url.contains("method=list") {
                return (ok200(request), Data(#"{"errno":0,"list":[]}"#.utf8))
            }
            if url.contains("method=meta") && url.contains("dlink=1") {
                return (ok200(request), Data(#"{"errno":0,"list":[{"fs_id":8899,"size":100,"server_mtime":1234,"isdir":0,"dlink":"https://d.pcs.baidu.com/file/fresh_strict"}]}"#.utf8))
            }
            cdnHits += 1
            if cdnHits == initialCDNHits + 1 {
                return (HTTPURLResponse(url: request.url!, statusCode: 403, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (ok200(request), Data(#"{"errno":31360,"errmsg":"expired"}"#.utf8))
        }
        await expectRejected(tag: tag, code: 410, label: "A second stale-link signal fails without a second renewal")
        assert(cdnHits == initialCDNHits + 2, "HTTP and JSON stale-link errors share one retry budget")
    }

    // ── T-18：test.sh exit==0（隐式，由 test.sh 运行至本套件出口不 fatalError 体现）──
    print("  ▶ T-18: test.sh exit==0 (implicit — suite reaches completion without fatalError)")

    // ── 出口汇总 ──
    if failCount > 0 {
        print("❌ [BaiduPan-DownloadRange] FAILED: \(failCount) check(s) failed")
        fatalError("BaiduPan DownloadRange regression failed: \(failCount) check(s)")
    } else {
        print("✅ [BaiduPan-DownloadRange] All T-1~T-18 checks passed")
    }
}
