//
//  SyntheticETagGuardRegression.swift
//  CloudDriveTestsRunner
//
//  DEF-202（AD-129 R-3=A 终裁随池→本任务落地）：createFile mtime==0 守卫回归测试。
//
//  锁定 BaiduPanAPIClient+Upload.swift createFile 内 DEF-202 守卫（guard mtime != 0）：
//  - T-1：mock create 响应 mtime=0 → uploadFile 抛错（守卫触发，不放行垃圾 ETag）
//  - T-2：mock create 响应 mtime=0 → 抛 serverError(500) 且无垃圾合成 ETag 返回（不落库）
//  - T-3：mock create 响应 mtime 正常 → uploadFile 成功返回合法 QUOTED 合成 ETag
//  - T-4：静态负向——createFile 函数体含 DEF-202 守卫（readSource 范式，防回退）
//
//  夹具三铁律（learnings #60/#62/#86）：
//  ① MockBaiduPanURLProtocol（internal 同 target，BaiduPanRegression L24）+ 本文件 private makeMockSession 副本（#86）
//  ② vault 键空间隔离前缀 d202_
//  ③ per-test tempDB + defer 清理 db/wal/shm 三件套 + 临时文件 defer
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
import CloudDriveStorage
import CloudDrivePersistence

private struct SyntheticETagGuardTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：makeMockSession 为 BaiduPanRegression.swift L78 同名助手为 private 文件私有、跨文件不可见
//（教训 #86：存在≠可见，套件内补本地副本，同 SyntheticETag/CreatePipeline 先例）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - 请求解析小工具（同 SyntheticETag L41-51 / CreateConfirm L46-62 先例，文件私有）

private func bodyParams(of request: URLRequest) -> [String: String] {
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

private func ok200(_ request: URLRequest) -> HTTPURLResponse {
    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
}

// MARK: - DEF-202 SyntheticETag Guard Regression Suite

public func runSyntheticETagGuardRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running SyntheticETag Guard Regressions (DEF-202, 4 checks)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件测试隔离（SyntheticETag L101 先例）
    BaiduPanTokenStore.clearInMemoryTokens()

    var failCount = 0
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [DEF-202-Guard] PASSED: \(name)")
        } else {
            print("  ❌ [FAIL] [DEF-202-Guard] FAILED: \(name)")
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
    func makeClient(vaultID: String, session: URLSession, store: BaiduPanTokenStore) -> BaiduPanStorageClient {
        let config = BaiduPanStorageConfig(
            appID: "app_1", appKey: "key_1", clientSecret: "secret_1", appFolderName: "CloudDrive"
        )
        return BaiduPanStorageClient(config: config, vaultID: vaultID, session: session, tokenStore: store)
    }
    func makeSmallFile(prefix: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString).bin")
        try? Data(repeating: 0x55, count: 1024).write(to: url)
        return url
    }

    /// 构造全端点 mock handler。mtime 参数允许传 0 以触发 DEF-202 守卫（precreate 秒传路径→create）。
    func makeHandler(
        fileName: String, fsID: UInt64, size: UInt64, mtime: UInt64
    ) -> ((URLRequest) throws -> (HTTPURLResponse, Data)) {
        let fileRemotePath = "/apps/CloudDrive/\(fileName)"
        return { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                return (ok200(request), "{\"errno\":0,\"uploadid\":\"mock_up\",\"return_type\":1,\"block_list\":[]}".data(using: .utf8)!)
            }
            if url.contains("method=create") {
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? fileRemotePath
                // create 响应按入参 mtime 原样回传；mtime=0 即 DEF-202 触发场景
                let json = "{\"errno\":0,\"fs_id\":\(fsID),\"path\":\"\(reqPath)\",\"size\":\(size),\"mtime\":\(mtime),\"isdir\":0}"
                return (ok200(request), json.data(using: .utf8)!)
            }
            if url.contains("method=search") || url.contains("method=list") || url.contains("method=meta") {
                let json = "{\"errno\":0,\"list\":[{\"fs_id\":\(fsID),\"path\":\"\(fileRemotePath)\",\"server_filename\":\"\(fileName)\",\"size\":\(size),\"isdir\":0,\"server_mtime\":\(mtime)}],\"has_more\":0}"
                return (ok200(request), json.data(using: .utf8)!)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
    }

    // 源码路径解析（T-4 readSource 用，同 SyntheticETag L128-129 先例）
    let testsDir = "Tests/CloudDriveCoreTests/Storage/SyntheticETagGuardRegression.swift"
    let uploadPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient+Upload.swift")

    // ════════ T-1~T-2：mock mtime=0 → 守卫触发抛错且不落库 ════════

    // ── T-1：mock create 响应 mtime=0 → uploadFile 抛错（DEF-202 守卫触发，不放行垃圾 ETag）──
    do {
        print("  ▶ T-1: mock mtime=0 → uploadFile throws (DEF-202 guard fires)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "d202_t1")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        try store.saveAuthorized(vaultID: "d202_t1", appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        // mtime=0 触发 DEF-202 守卫（fs_id/size 正常，仅 mtime 缺失）
        MockBaiduPanURLProtocol.requestHandler = makeHandler(fileName: "no_mtime.txt", fsID: 693789892866840, size: 1024, mtime: 0)
        defer { MockBaiduPanURLProtocol.requestHandler = nil } // 防跨套件污染

        let tempFile = makeSmallFile(prefix: "d202_t1")
        defer { try? FileManager.default.removeItem(at: tempFile) }
        let client = makeClient(vaultID: "d202_t1", session: mockSession, store: store)
        var threw = false
        do { _ = try await client.uploadFile(localURL: tempFile, to: "/no_mtime.txt", mode: .forceOverwrite, progress: { _ in }) } catch { threw = true }
        assert(threw,
               "T-1: mock create 响应 mtime=0 → uploadFile 抛错（DEF-202 守卫触发，垃圾 ETag `bp-693789892866840-1024-0` 不放行）")
    }

    // ── T-2：mock mtime=0 → 抛 serverError(500) 且无垃圾合成 ETag 返回（不落库）──
    do {
        print("  ▶ T-2: mock mtime=0 → serverError(500) thrown, no garbage ETag returned (不落库)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "d202_t2")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        try store.saveAuthorized(vaultID: "d202_t2", appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        MockBaiduPanURLProtocol.requestHandler = makeHandler(fileName: "no_mtime2.txt", fsID: 70007, size: 2048, mtime: 0)
        defer { MockBaiduPanURLProtocol.requestHandler = nil }

        let tempFile = makeSmallFile(prefix: "d202_t2")
        defer { try? FileManager.default.removeItem(at: tempFile) }
        let client = makeClient(vaultID: "d202_t2", session: mockSession, store: store)
        var threw = false
        var is500 = false
        var etag: String?
        do { etag = try await client.uploadFile(localURL: tempFile, to: "/no_mtime2.txt", mode: .forceOverwrite, progress: { _ in }) } catch {
            threw = true
            if let se = error as? StorageError, case .serverError(let code, _) = se, code == 500 { is500 = true }
        }
        // 不落库判定：etag==nil（createFile 抛错→无合成 ETag 返回→上游无 ETag 可入库）
        // 且绝不出现垃圾 ETag 子串 `bp-70007-2048-0`
        let noGarbageETag = etag == nil && !(etag?.contains("bp-70007-2048-0") ?? false)
        assert(threw && is500 && noGarbageETag,
               "T-2: mtime=0 → serverError(500) 抛出（is500=\(is500)）且无垃圾合成 ETag 返回（etag=\(etag ?? "nil")，不落库）")
    }

    // ════════ T-3：mock mtime 正常 → 合成 ETag 正常 ════════

    // ── T-3：mock create 响应 mtime 正常 → uploadFile 成功返回合法 QUOTED 合成 ETag ──
    do {
        print("  ▶ T-3: mock mtime normal → uploadFile succeeds with valid QUOTED synthetic ETag")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "d202_t3")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        try store.saveAuthorized(vaultID: "d202_t3", appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        let mtime: UInt64 = 1700000000
        MockBaiduPanURLProtocol.requestHandler = makeHandler(fileName: "ok_mtime.txt", fsID: 693789892866840, size: 1024, mtime: mtime)
        defer { MockBaiduPanURLProtocol.requestHandler = nil }

        let tempFile = makeSmallFile(prefix: "d202_t3")
        defer { try? FileManager.default.removeItem(at: tempFile) }
        let client = makeClient(vaultID: "d202_t3", session: mockSession, store: store)
        var threw = false
        var etag: String?
        do { etag = try await client.uploadFile(localURL: tempFile, to: "/ok_mtime.txt", mode: .forceOverwrite, progress: { _ in }) } catch { threw = true }
        let expected = BaiduPanSyntheticETag(fsID: 693789892866840, size: 1024, serverMtime: Int64(mtime)).stringValue
        assert(!threw && etag == expected && etag?.hasPrefix("\"bp-") == true && etag?.hasSuffix("\"") == true,
               "T-3: mtime 正常 → 合成 ETag 正常（== struct.stringValue QUOTED，实际 \(etag ?? "nil")）")
    }

    // ════════ T-4：静态负向——createFile 函数体含 DEF-202 守卫（防回退） ════════

    // ── T-4：静态——createFile 函数体含 `guard mtime != 0` 守卫（readSource 范式，AD-92 T-2 复用）──
    do {
        print("  ▶ T-4: static — createFile body contains DEF-202 guard (guard mtime != 0)")
        if let src = try? String(contentsOfFile: uploadPath, encoding: .utf8) {
            var guardPresent = false
            if let createStart = src.range(of: "private func createFile("),
               let markRange = src.range(of: "// MARK: - 摘要工具", range: createStart.upperBound..<src.endIndex) {
                let createBody = String(src[createStart.lowerBound..<markRange.lowerBound])
                // DEF-202 守卫：guard mtime != 0 else { throw ... "Server returned no mtime" ... }
                guardPresent = createBody.contains("guard mtime != 0")
                    && createBody.contains("Server returned no mtime")
                    && createBody.contains("// DEF-202")
            }
            assert(guardPresent,
                   "T-4: createFile 函数体含 DEF-202 守卫（guard mtime != 0 + Server returned no mtime + // DEF-202 注释，防回退）")
        } else {
            assert(false, "T-4: 无法读取 BaiduPanAPIClient+Upload.swift 源码")
        }
    }

    // ── 出口汇总 ──
    if failCount > 0 {
        print("❌ [DEF-202-Guard] FAILED: \(failCount) check(s) failed")
        fatalError("SyntheticETag Guard regression failed: \(failCount) check(s)")
    } else {
        print("✅ [DEF-202-Guard] All T-1~T-4 checks passed (4 assertions)")
    }
}
