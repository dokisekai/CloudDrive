//
//  CurrentETagAuthPropagationRegression.swift
//  CloudDriveTestsRunner
//
//  DEF-203（fail-open 吞错族·条件写误分叉后果）：
//  BaiduPanStorageClient.currentETag(path:) 原 `guard let item = try? await api.meta(...)
//  else { return nil }` 无差别吞错——鉴权失败（token 过期 errno=-6 等 auth 子集）被吞为 nil，
//  调用方（.replace/delete/move/copy expectedETag 分支）走 412 上传预检路径
//  `guard current == expectedETag else { throw .serverError(412, ...) }`，
//  authenticationFailed 被误串味成冲突分叉（auth 应走 isAuthError 而非 conflict→autoFork）。
//
//  修复：currentETag catch 块细分——BaiduPan errno 的 auth 子集（token 四码
//  -6/20016/20017/31045 经 BaiduPanSupport.map 渲染为 .authenticationFailed；OAuth refresh
//  失败同；含 .serverError(401)，对齐 DEF-126 isRefreshAuthFailure 分型先例）→ throw 透传不吞 nil；
//  非 auth 错误（notFound/transient/permissionDenied/412/network/DecodingError 等）保留 nil 降级。
//
//  本套件【不注册】main.swift（DEF-203 随池补落地，tester 角色按需挂载验证）。
//  入口：runCurrentETagAuthPropagationRegressionTests()
//
//  覆盖：
//  - T-1：uploadFile(.replace) + errno=-6（auth 子集）→ throw .authenticationFailed（非 412，不触发 autoFork）
//  - T-2：delete(path:expectedETag:) + errno=-6 → throw .authenticationFailed（非 412）
//  - T-3：move(from:to:expectedETag:) + errno=-6 → throw .authenticationFailed（非 412）
//  - T-4：copy(from:to:expectedETag:) + errno=-6 → throw .authenticationFailed（非 412）
//  - T-5：非 auth 错误（errno=-9 .notFound）保留 nil 降级→.replace 走原 412 路径（证明非 auth 路径未被新逻辑改变）
//  - T-6：静态 grep——currentETag 含 // DEF-203 注释 + 无残留 `try? await api.meta` 吞错形态
//
//  夹具三铁律（learnings #60/#62/#86）：
//  ① MockBaiduPanURLProtocol（internal 同 target，BaiduPanRegression L24）+ 本文件 private makeMockSession 副本（#86）
//  ② vault 键空间隔离前缀 d203_
//  ③ per-test tempDB + defer 清理 db/wal/shm 三件套 + 临时文件 defer
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
@testable import CloudDriveStorage
import CloudDrivePersistence

private struct CurrentETagAuthTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：makeMockSession 为 BaiduPanRegression.swift 同名助手 private 文件私有、跨文件不可见
//（教训 #86：存在≠可见，套件内补本地副本，同 Integrity/CreateConfirm/SyntheticETag 先例）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

private func ok200(_ request: URLRequest) -> HTTPURLResponse {
    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
}

// MARK: - DEF-203 currentETag auth propagation Regression Suite

public func runCurrentETagAuthPropagationRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running currentETag Auth-Propagation Regressions (DEF-203, 6 checks)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件测试隔离（Integrity L101 / SyntheticETag L65 先例）
    BaiduPanTokenStore.clearInMemoryTokens()

    var failCount = 0
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [DEF-203] PASSED: \(name)")
        } else {
            print("  ❌ [FAIL] [DEF-203] FAILED: \(name)")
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

    /// 构造「持续 errno=-6」mock handler：所有 file/search/list/meta 端点返回 token 失效 errno=-6，
    /// oauth/2.0/token forceRefresh 返回 fresh token（刷新「成功」），重试仍 -6→authenticatedGET
    /// 抛 .authenticationFailed（对齐 ApiBudgetGuardRegression DEF-128-B 范式）。
    func makeAuthErrnoHandler() -> ((URLRequest) throws -> (HTTPURLResponse, Data)) {
        return { request in
            let url = request.url?.absoluteString ?? ""
            // oauth/2.0/token：forceRefresh 经注入的 self.session.data(for:) 命中，返回 fresh token
            if url.contains("/oauth/2.0/token") {
                let json = "{\"access_token\":\"fresh_tok\",\"refresh_token\":\"fresh_ref\",\"expires_in\":3600}".data(using: .utf8)!
                return (ok200(request), json)
            }
            // 所有 file 端点（search/list/meta/filemanager）：持续返回 errno=-6（auth 子集）
            if url.contains("method=search") || url.contains("method=list") || url.contains("method=meta")
                || url.contains("method=filemanager") || url.contains("/xpan/file") || url.contains("/xpan/multimedia") {
                let json = "{\"errno\":-6,\"errmsg\":\"access token invalid\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            throw CurrentETagAuthTestFailure(description: "DEF-203 unexpected url: \(url)")
        }
    }

    /// 构造「errno=-9 notFound」mock handler：file 端点返回 notFound（非 auth），oauth 不触发
    /// （shouldRefreshToken(-9)=false）。用于 T-5 非 auth 错误 nil 降级路径验证。
    func makeNotFoundErrnoHandler() -> ((URLRequest) throws -> (HTTPURLResponse, Data)) {
        return { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("/oauth/2.0/token") {
                let json = "{\"access_token\":\"fresh_tok\",\"refresh_token\":\"fresh_ref\",\"expires_in\":3600}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=search") || url.contains("method=list") || url.contains("method=meta")
                || url.contains("/xpan/file") || url.contains("/xpan/multimedia") {
                // errno=-9 → BaiduPanErrorMapping.map → .notFound（shouldRefreshToken=false，不刷新）
                let json = "{\"errno\":-9,\"errmsg\":\"文件或目录不存在\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            throw CurrentETagAuthTestFailure(description: "DEF-203 notFound handler unexpected url: \(url)")
        }
    }

    // ── T-1：uploadFile(.replace) + errno=-6 → throw .authenticationFailed（非 412，不触发 autoFork）──
    do {
        print("  ▶ T-1: uploadFile(.replace) + auth errno=-6 → throws .authenticationFailed (not 412, no autoFork)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "d203_t1")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "d203_t1_vault"
        // 种子凭据：initial_tok 有效（不触发 accessToken 自动刷新）；clientSecret 非空（forceRefresh 前置条件）
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "key_1",
                                 accessToken: "initial_tok", refreshToken: "ref_tok", expiresIn: 3600)
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        let localFile = makeSmallFile(prefix: "d203_t1")
        defer { try? FileManager.default.removeItem(at: localFile) }

        MockBaiduPanURLProtocol.requestHandler = makeAuthErrnoHandler()
        defer { MockBaiduPanURLProtocol.requestHandler = nil }

        var threw = false
        var caughtAuth = false
        var caught412 = false
        do {
            _ = try await client.uploadFile(localURL: localFile, to: "/apps/CloudDrive/auth_t1.txt",
                                            mode: .replace(expectedETag: "\"bp-1-1024-1700000000\""),
                                            progress: { _ in })
        } catch StorageError.authenticationFailed {
            threw = true; caughtAuth = true
        } catch let StorageError.serverError(statusCode: code, _) where code == 412 {
            threw = true; caught412 = true
        } catch {
            threw = true
        }

        assert(threw, "T-1a: uploadFile(.replace) + errno=-6 必须 throw（auth 透传，非静默成功）")
        assert(caughtAuth, "T-1b: throw 为 .authenticationFailed（auth 透传，未被吞 nil 走 412 误分叉）")
        assert(!caught412, "T-1c: 不产 .serverError(412)（auth 不应串味成 conflict→autoFork）")
    }

    // ── T-2：delete(path:expectedETag:) + errno=-6 → throw .authenticationFailed（非 412）──
    do {
        print("  ▶ T-2: delete(path:expectedETag:) + auth errno=-6 → throws .authenticationFailed (not 412)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "d203_t2")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "d203_t2_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "key_1",
                                 accessToken: "initial_tok", refreshToken: "ref_tok", expiresIn: 3600)
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)

        MockBaiduPanURLProtocol.requestHandler = makeAuthErrnoHandler()
        defer { MockBaiduPanURLProtocol.requestHandler = nil }

        var threw = false
        var caughtAuth = false
        var caught412 = false
        do {
            try await client.delete(path: "/apps/CloudDrive/auth_t2.txt",
                                    expectedETag: "\"bp-2-1024-1700000000\"")
        } catch StorageError.authenticationFailed {
            threw = true; caughtAuth = true
        } catch let StorageError.serverError(statusCode: code, _) where code == 412 {
            threw = true; caught412 = true
        } catch {
            threw = true
        }

        assert(threw, "T-2a: delete(expectedETag:) + errno=-6 必须 throw")
        assert(caughtAuth, "T-2b: throw 为 .authenticationFailed（auth 透传）")
        assert(!caught412, "T-2c: 不产 .serverError(412)（delete 路径 auth 不串味成 conflict）")
    }

    // ── T-3：move(from:to:expectedETag:) + errno=-6 → throw .authenticationFailed（非 412）──
    do {
        print("  ▶ T-3: move(from:to:expectedETag:) + auth errno=-6 → throws .authenticationFailed (not 412)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "d203_t3")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "d203_t3_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "key_1",
                                 accessToken: "initial_tok", refreshToken: "ref_tok", expiresIn: 3600)
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)

        MockBaiduPanURLProtocol.requestHandler = makeAuthErrnoHandler()
        defer { MockBaiduPanURLProtocol.requestHandler = nil }

        var threw = false
        var caughtAuth = false
        var caught412 = false
        do {
            try await client.move(from: "/apps/CloudDrive/auth_t3.txt",
                                  to: "/apps/CloudDrive/auth_t3_renamed.txt",
                                  expectedETag: "\"bp-3-1024-1700000000\"")
        } catch StorageError.authenticationFailed {
            threw = true; caughtAuth = true
        } catch let StorageError.serverError(statusCode: code, _) where code == 412 {
            threw = true; caught412 = true
        } catch {
            threw = true
        }

        assert(threw, "T-3a: move(expectedETag:) + errno=-6 必须 throw")
        assert(caughtAuth, "T-3b: throw 为 .authenticationFailed（auth 透传）")
        assert(!caught412, "T-3c: 不产 .serverError(412)（move 路径 auth 不串味成 conflict）")
    }

    // ── T-4：copy(from:to:expectedETag:) + errno=-6 → throw .authenticationFailed（非 412）──
    do {
        print("  ▶ T-4: copy(from:to:expectedETag:) + auth errno=-6 → throws .authenticationFailed (not 412)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "d203_t4")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "d203_t4_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "key_1",
                                 accessToken: "initial_tok", refreshToken: "ref_tok", expiresIn: 3600)
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)

        MockBaiduPanURLProtocol.requestHandler = makeAuthErrnoHandler()
        defer { MockBaiduPanURLProtocol.requestHandler = nil }

        var threw = false
        var caughtAuth = false
        var caught412 = false
        do {
            _ = try await client.copy(from: "/apps/CloudDrive/auth_t4.txt",
                                      to: "/apps/CloudDrive/auth_t4_copy.txt",
                                      expectedETag: "\"bp-4-1024-1700000000\"")
        } catch StorageError.authenticationFailed {
            threw = true; caughtAuth = true
        } catch let StorageError.serverError(statusCode: code, _) where code == 412 {
            threw = true; caught412 = true
        } catch {
            threw = true
        }

        assert(threw, "T-4a: copy(expectedETag:) + errno=-6 必须 throw")
        assert(caughtAuth, "T-4b: throw 为 .authenticationFailed（auth 透传）")
        assert(!caught412, "T-4c: 不产 .serverError(412)（copy 路径 auth 不串味成 conflict）")
    }

    // ── T-5：非 auth 错误（errno=-9 .notFound）保留 nil 降级→.replace 走原 412 路径（负向对照）──
    // 证明新逻辑只对 auth 子集透传，非 auth 错误（notFound/transient/...）仍保留原 nil 降级语义，
    // .replace 分支 current==nil != expectedETag → throw .serverError(412)（原行为不变）。
    do {
        print("  ▶ T-5: uploadFile(.replace) + non-auth errno=-9 (.notFound) → nil 降级保留→原 412 路径不变")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "d203_t5")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "d203_t5_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "key_1",
                                 accessToken: "initial_tok", refreshToken: "ref_tok", expiresIn: 3600)
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        let localFile = makeSmallFile(prefix: "d203_t5")
        defer { try? FileManager.default.removeItem(at: localFile) }

        MockBaiduPanURLProtocol.requestHandler = makeNotFoundErrnoHandler()
        defer { MockBaiduPanURLProtocol.requestHandler = nil }

        var threw = false
        var caughtAuth = false
        var caught412 = false
        do {
            _ = try await client.uploadFile(localURL: localFile, to: "/apps/CloudDrive/notfound_t5.txt",
                                            mode: .replace(expectedETag: "\"bp-5-1024-1700000000\""),
                                            progress: { _ in })
        } catch StorageError.authenticationFailed {
            threw = true; caughtAuth = true
        } catch let StorageError.serverError(statusCode: code, _) where code == 412 {
            threw = true; caught412 = true
        } catch {
            threw = true
        }

        assert(threw, "T-5a: uploadFile(.replace) + errno=-9 必须 throw（currentETag 降级 nil→412 守卫）")
        assert(caught412, "T-5b: throw 为 .serverError(412)（非 auth 错误保留 nil 降级，原 412 路径不变）")
        assert(!caughtAuth, "T-5c: 非 auth 错误（.notFound）不串味成 .authenticationFailed（降级路径未被新逻辑误伤）")
    }

    // ── T-6：静态 grep——currentETag 含 // DEF-203 注释 + auth 透传 catch + 无残留 fail-open guard ──
    do {
        print("  ▶ T-6: static grep — currentETag has // DEF-203 comment + auth rethrow + no residual fail-open guard")
        let storageClientPath = #file.replacingOccurrences(
            of: "Tests/CloudDriveCoreTests/Storage/CurrentETagAuthPropagationRegression.swift",
            with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanStorageClient.swift")
        let src = (try? String(contentsOfFile: storageClientPath, encoding: .utf8)) ?? ""

        // T-6a：源码含 // DEF-203 注释（修复标记存在）
        let hasDef203Comment = src.contains("// DEF-203")
        assert(hasDef203Comment, "T-6a: BaiduPanStorageClient.swift 含 // DEF-203 注释（修复标记）")

        // 抽取 currentETag 函数体区间（private func currentETag ... 至下一个 } 同级闭合）。
        // 注：remoteFileProbe / exists 等兄弟函数仍合法使用 try? await api.meta（非本任务范围，
        // DEF-203 仅修 currentETag 单点），故 T-6b/T-6c 须限定在 currentETag 函数体内判定。
        func currentETagBody(of source: String) -> String {
            guard let funcRange = source.range(of: "private func currentETag(path: String)") else { return "" }
            let tail = source[funcRange.lowerBound...]
            // 截取至该函数闭合：以换行 + 4 空格缩进的下一个顶级成员声明为界（remoteFileProbe 注释行）
            if let endRange = tail.range(of: "\n    /// REQ001-D.4.1") {
                return String(tail[..<endRange.lowerBound])
            }
            return String(tail)
        }
        let body = currentETagBody(of: src)

        // T-6b：currentETag 函数体内无残留 fail-open guard（`guard let item = try? await api.meta`）。
        // 修复后为 `try await api.meta`（无 ?）+ do/catch 细分；旧 `guard ... try? ... else { return nil }` 已消除。
        let hasResidualFailOpenGuard = body.contains("guard let item = try? await api.meta(remotePath:")
        assert(!hasResidualFailOpenGuard, "T-6b: currentETag 函数体内无残留 `guard let item = try? await api.meta` fail-open（DEF-203 已消除）")

        // T-6c：currentETag 含 auth 子集透传 catch（.authenticationFailed rethrow）
        let hasAuthRethrow = body.contains("catch StorageError.authenticationFailed")
        assert(hasAuthRethrow, "T-6c: currentETag 含 `catch StorageError.authenticationFailed` 透传（auth 子集不吞）")
    }

    // ── 汇总 ──────────────────────────────────────────────────────────────
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    if failCount == 0 {
        print("📊 [DEF-203] ALL PASSED (currentETag auth propagation regression)")
    } else {
        print("📊 [DEF-203] \(failCount) FAILED")
        throw CurrentETagAuthTestFailure(description: "DEF-203 currentETag auth propagation regression: \(failCount) checks failed")
    }
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
}
