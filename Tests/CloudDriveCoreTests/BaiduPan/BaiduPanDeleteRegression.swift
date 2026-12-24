//
//  BaiduPanDeleteRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-A.2.6「删除」回归测试套件
//  覆盖：111 退避重查 / post-delete 确认探测 / 字符串数组形态 / 既有用例回归守卫
//  裁决依据：AD-38 R-1α~R-8α/O-07 不引入恢复副本
//

import Foundation
import CloudDriveCore
import CloudDriveContracts
import CloudDriveStorage
import CloudDrivePersistence

private struct DeleteTestFailure: Error, CustomStringConvertible {
    let description: String
}

// MARK: - Mock URL Protocol（本地副本，AD-29 R-2 先例）

final class MockBaiduPanDeleteURLProtocol: URLProtocol {
    static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { return true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { return request }

    override func startLoading() {
        guard let handler = MockBaiduPanDeleteURLProtocol.requestHandler else {
            client?.urlProtocol(self, didFailWithError: DeleteTestFailure(description: "No handler"))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

private func makeDeleteMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanDeleteURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - Mock VFS 状态

final class MockDeleteState: @unchecked Sendable {
    /// 已存在的远端路径集合（围栏内绝对路径，如 "/apps/CloudDrive/test.txt"）
    var existingFiles: Set<String> = []
    /// 删除请求的响应序列：(顶层 errno, info[].errno)；infoErrno=nil 表示仅顶层错误（无 info 字段）
    var deleteResponses: [(topErrno: Int, infoErrno: Int?)] = []
    /// filemanager delete 请求计数（不含 search/list/meta 探测请求）
    var deleteCallCount = 0
    /// 删除成功后是否从 vfs 移除（T-14=false 保留模拟服务端未真删）
    var removeOnDeleteSuccess = true
    /// 删除完成时间戳（用于一致性窗口探测）
    var deleteCompletedAt: Date? = nil
    /// 一致性窗口长度（秒）：删除后此窗口内 exists 仍返 true=陈旧缓存；0=立即一致
    var consistencyLag: TimeInterval = 0
    /// 捕获的请求体（T-1/T-2 验证字符串数组形态+async=0）
    var capturedBody: String = ""
    var capturedAsync: String = ""
    let lock = NSLock()
}

// MARK: - 测试套件入口

public func runBaiduPanDeleteRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🗑️ Running Baidu Pan Delete Regression")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    BaiduPanTokenStore.clearInMemoryTokens()

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [BaiduPanDelete] PASSED: \(name)")
        } else {
            print("  ❌ [BaiduPanDelete] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    let testRemote = "/apps/CloudDrive/test.txt"

    // 辅助：创建预授权 token store + config
    func makeAuthFixture(vaultID: String) -> (BaiduPanTokenStore, BaiduPanStorageConfig, URL) {
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("bp_delete_\(UUID().uuidString).db")
        let store = BaiduPanTokenStore(dbURL: tempDB)
        try! store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "key_1",
                                  accessToken: "test_token", refreshToken: "test_refresh", expiresIn: 3600)
        let config = BaiduPanStorageConfig(appID: "app_1", appKey: "key_1",
                                           clientSecret: "secret_1", appFolderName: "CloudDrive")
        return (store, config, tempDB)
    }

    // 辅助：构建 mock handler（统一处理 delete/search/list/meta/oauth 端点）
    func makeHandler(state: MockDeleteState, remote: String) -> ((URLRequest) throws -> (HTTPURLResponse, Data)) {
        return { request in
            guard let url = request.url?.absoluteString else {
                throw DeleteTestFailure(description: "No URL")
            }
            state.lock.lock()
            defer { state.lock.unlock() }

            let resp200 = { (data: Data) -> (HTTPURLResponse, Data) in
                (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, data)
            }

            // OAuth token 刷新端点（T-17）
            if url.contains("grant_type=refresh_token") {
                let json = "{\"access_token\":\"new_token_123\",\"refresh_token\":\"new_refresh_123\",\"expires_in\":3600}"
                return resp200(json.data(using: .utf8)!)
            }

            // filemanager delete
            if url.contains("method=filemanager") {
                let comps = URLComponents(string: url)!
                let opera = comps.queryItems?.first(where: { $0.name == "opera" })?.value ?? ""
                if opera == "delete" {
                    let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                    state.capturedBody = bodyStr
                    for pair in bodyStr.components(separatedBy: "&") {
                        let kv = pair.components(separatedBy: "=")
                        if kv.count == 2 && kv[0] == "async" { state.capturedAsync = kv[1] }
                    }

                    let idx = state.deleteCallCount
                    state.deleteCallCount += 1
                    let r = state.deleteResponses[min(idx, state.deleteResponses.count - 1)]

                    // 成功时从 vfs 移除（T-14 removeOnDeleteSuccess=false 保留）
                    let isSuccess = r.topErrno == 0
                        && (r.infoErrno == nil || r.infoErrno == 0 || r.infoErrno == -9 || r.infoErrno == 31066)
                    if isSuccess && state.removeOnDeleteSuccess {
                        state.existingFiles.remove(remote)
                        state.deleteCompletedAt = Date()
                    }

                    var json: String
                    if let ie = r.infoErrno {
                        json = "{\"errno\":\(r.topErrno),\"info\":[{\"errno\":\(ie),\"path\":\"\(remote)\"}]}"
                    } else {
                        json = "{\"errno\":\(r.topErrno),\"errmsg\":\"\(r.topErrno == 111 ? "有其他异步任务正在执行" : "error")\"}"
                    }
                    return resp200(json.data(using: .utf8)!)
                }
            }

            // search（exists 探测路径之一）
            if url.contains("method=search") {
                let comps = URLComponents(string: url)!
                let key = comps.queryItems?.first(where: { $0.name == "key" })?.value ?? ""
                let exists = state.existingFiles.contains(remote)
                let stale = state.deleteCompletedAt != nil && !exists
                    && Date().timeIntervalSince(state.deleteCompletedAt!) < state.consistencyLag
                if exists || stale {
                    let json = "{\"errno\":0,\"list\":[{\"fs_id\":123456,\"path\":\"\(remote)\",\"server_filename\":\"\(key)\",\"size\":100,\"isdir\":0,\"server_mtime\":1000}]}"
                    return resp200(json.data(using: .utf8)!)
                }
                return resp200("{\"errno\":0,\"list\":[]}".data(using: .utf8)!)
            }

            // list（exists 探测 + checkDirectoryExists + checkParentContains）
            if url.contains("method=list") {
                let comps = URLComponents(string: url)!
                let dir = comps.queryItems?.first(where: { $0.name == "dir" })?.value ?? ""
                if dir == "/apps/CloudDrive" {
                    let exists = state.existingFiles.contains(remote)
                    let stale = state.deleteCompletedAt != nil && !exists
                        && Date().timeIntervalSince(state.deleteCompletedAt!) < state.consistencyLag
                    if exists || stale {
                        let json = "{\"errno\":0,\"list\":[{\"fs_id\":123456,\"path\":\"\(remote)\",\"server_filename\":\"test.txt\",\"size\":100,\"isdir\":0,\"server_mtime\":1000}]}"
                        return resp200(json.data(using: .utf8)!)
                    }
                    return resp200("{\"errno\":0,\"list\":[]}".data(using: .utf8)!)
                } else {
                    // 对文件路径做 list → errno -9（非目录）
                    return resp200("{\"errno\":-9,\"errmsg\":\"not a directory\"}".data(using: .utf8)!)
                }
            }

            // meta / filemetas / multimedia → 空列表（未命中，让 search/list 兜底）
            if url.contains("method=meta") || url.contains("filemetas") || url.contains("multimedia") {
                return resp200("{\"errno\":0,\"list\":[]}".data(using: .utf8)!)
            }

            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
    }

    // ──────────────────────────────────────────────
    // T-1 + T-2：opera=delete 字符串数组形态 + async=0
    // ──────────────────────────────────────────────
    do {
        print("  ▶ T-1/T-2: Verifying opera=delete string array + async=0...")
        let (store, config, db) = makeAuthFixture(vaultID: "del_t1")
        defer { try? FileManager.default.removeItem(at: db) }
        let state = MockDeleteState()
        state.deleteResponses = [(0, 0)]
        state.removeOnDeleteSuccess = false // 不改 vfs，仅验证请求格式
        MockBaiduPanDeleteURLProtocol.requestHandler = makeHandler(state: state, remote: testRemote)
        let api = BaiduPanAPIClient(config: config, vaultID: "del_t1",
                                    session: makeDeleteMockSession(), tokenStore: store)
        try await api.delete(remotePath: testRemote)

        // T-1: filelist 为 JSON 字符串数组 ["/apps/CloudDrive/test.txt"]
        let bodyStr = state.capturedBody
        let hasFilelist = bodyStr.contains("filelist=")
        let filelistValue = bodyStr
            .components(separatedBy: "&")
            .first(where: { $0.hasPrefix("filelist=") })?
            .dropFirst("filelist=".count)
            .removingPercentEncoding
        let parsed = filelistValue.flatMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String] }
        assert(hasFilelist && parsed == [testRemote],
               "T-1: filelist is JSON string array [\"\(testRemote)\"] (not FileManagerEntry object array)")

        // T-2: async=0
        assert(state.capturedAsync == "0", "T-2: request body contains async=0 (force synchronous)")
    }

    // ──────────────────────────────────────────────
    // T-3 + T-5：顶层 errno=111 退避重查成功
    // ──────────────────────────────────────────────
    do {
        print("  ▶ T-3/T-5: Verifying top-level errno=111 retry succeeds...")
        let (store, config, db) = makeAuthFixture(vaultID: "del_t3")
        defer { try? FileManager.default.removeItem(at: db) }
        let state = MockDeleteState()
        state.deleteResponses = [(111, nil), (0, 0)]
        state.removeOnDeleteSuccess = false
        MockBaiduPanDeleteURLProtocol.requestHandler = makeHandler(state: state, remote: testRemote)
        let api = BaiduPanAPIClient(config: config, vaultID: "del_t3",
                                    session: makeDeleteMockSession(), tokenStore: store)
        var threw = false
        do { try await api.delete(remotePath: testRemote) } catch { threw = true }
        assert(!threw, "T-3/T-5: top errno=111 → retry → success (no throw)")
        assert(state.deleteCallCount == 2, "T-3: exactly 2 delete requests (1 initial + 1 retry)")
    }

    // ──────────────────────────────────────────────
    // T-4 + T-5：info[].errno=111 退避重查成功
    // ──────────────────────────────────────────────
    do {
        print("  ▶ T-4/T-5: Verifying info[].errno=111 retry succeeds...")
        let (store, config, db) = makeAuthFixture(vaultID: "del_t4")
        defer { try? FileManager.default.removeItem(at: db) }
        let state = MockDeleteState()
        state.deleteResponses = [(0, 111), (0, 0)]
        state.removeOnDeleteSuccess = false
        MockBaiduPanDeleteURLProtocol.requestHandler = makeHandler(state: state, remote: testRemote)
        let api = BaiduPanAPIClient(config: config, vaultID: "del_t4",
                                    session: makeDeleteMockSession(), tokenStore: store)
        var threw = false
        do { try await api.delete(remotePath: testRemote) } catch { threw = true }
        assert(!threw, "T-4/T-5: info[].errno=111 → retry → success (no throw)")
        assert(state.deleteCallCount == 2, "T-4: exactly 2 delete requests")
    }

    // ──────────────────────────────────────────────
    // T-6 + T-7：退避达 maxRetries(=3) 仍 111 → 抛 503 + 退避节奏断言
    // ──────────────────────────────────────────────
    do {
        print("  ▶ T-6/T-7: Verifying retry exhaustion throws 503 + backoff timing...")
        let (store, config, db) = makeAuthFixture(vaultID: "del_t6")
        defer { try? FileManager.default.removeItem(at: db) }
        let state = MockDeleteState()
        state.deleteResponses = [(111, nil)] // 连续 111
        state.removeOnDeleteSuccess = false
        MockBaiduPanDeleteURLProtocol.requestHandler = makeHandler(state: state, remote: testRemote)
        let api = BaiduPanAPIClient(config: config, vaultID: "del_t6",
                                    session: makeDeleteMockSession(), tokenStore: store)
        let start = Date()
        var caught503 = false
        do { try await api.delete(remotePath: testRemote) }
        catch let e as StorageError {
            if case .serverError(let code, _) = e, code == 503 { caught503 = true }
        } catch {}
        let elapsed = Date().timeIntervalSince(start)
        assert(caught503, "T-6: retry exhausted (3 retries) → throws .serverError(503)")
        // T-7: 退避节奏 1s→2s→4s，总等待 ≥6.5s（容差 -0.5s）
        assert(elapsed >= 6.5, "T-7: backoff timing 1s→2s→4s (elapsed \(elapsed)s ≥ 6.5s)")
        assert(state.deleteCallCount == 4, "T-6: exactly 4 delete requests (1 initial + 3 retries)")
    }

    // ──────────────────────────────────────────────
    // T-8：取消优先，立即中止不继续退避
    // ──────────────────────────────────────────────
    do {
        print("  ▶ T-8: Verifying cancellation aborts retry...")
        let (store, config, db) = makeAuthFixture(vaultID: "del_t8")
        defer { try? FileManager.default.removeItem(at: db) }
        let state = MockDeleteState()
        state.deleteResponses = [(111, nil)] // 持续 111 触发退避
        state.removeOnDeleteSuccess = false
        MockBaiduPanDeleteURLProtocol.requestHandler = makeHandler(state: state, remote: testRemote)
        let api = BaiduPanAPIClient(config: config, vaultID: "del_t8",
                                    session: makeDeleteMockSession(), tokenStore: store)

        let task = Task<Void, Error> { try await api.delete(remotePath: testRemote) }
        try await Task.sleep(nanoseconds: 100_000_000) // 0.1s 让首次请求完成进入退避 sleep
        task.cancel()
        var cancelled = false
        do { try await task.value } catch is CancellationError { cancelled = true } catch {}
        assert(cancelled, "T-8: cancellation during backoff → throws CancellationError")
        assert(state.deleteCallCount == 1, "T-8: only 1 delete request before cancellation (no retry)")
    }

    // ──────────────────────────────────────────────
    // T-9：info[].errno=0 → 成功
    // ──────────────────────────────────────────────
    do {
        print("  ▶ T-9: Verifying info[].errno=0 success...")
        let (store, config, db) = makeAuthFixture(vaultID: "del_t9")
        defer { try? FileManager.default.removeItem(at: db) }
        let state = MockDeleteState()
        state.deleteResponses = [(0, 0)]
        state.removeOnDeleteSuccess = false
        MockBaiduPanDeleteURLProtocol.requestHandler = makeHandler(state: state, remote: testRemote)
        let api = BaiduPanAPIClient(config: config, vaultID: "del_t9",
                                    session: makeDeleteMockSession(), tokenStore: store)
        var threw = false
        do { try await api.delete(remotePath: testRemote) } catch { threw = true }
        assert(!threw, "T-9: info[].errno=0 → success (no throw)")
    }

    // ──────────────────────────────────────────────
    // T-10：info[].errno=-9/31066 → 百度幂等删除成功
    // ──────────────────────────────────────────────
    do {
        print("  ▶ T-10: Verifying info[].errno=-9/31066 idempotent delete...")
        let (store, config, db) = makeAuthFixture(vaultID: "del_t10")
        defer { try? FileManager.default.removeItem(at: db) }
        let state = MockDeleteState()
        state.deleteResponses = [(0, -9)]
        state.removeOnDeleteSuccess = false
        MockBaiduPanDeleteURLProtocol.requestHandler = makeHandler(state: state, remote: testRemote)
        let api = BaiduPanAPIClient(config: config, vaultID: "del_t10",
                                    session: makeDeleteMockSession(), tokenStore: store)
        var threw = false
        do { try await api.delete(remotePath: testRemote) } catch { threw = true }
        assert(!threw, "T-10: info[].errno=-9 (notFound) → idempotent success (no throw, Baidu semantics)")
    }

    // ──────────────────────────────────────────────
    // T-11：info[].errno=-7 (permissionDenied) → 抛 permissionDenied，不退避
    // ──────────────────────────────────────────────
    do {
        print("  ▶ T-11: Verifying permission denied no retry...")
        let (store, config, db) = makeAuthFixture(vaultID: "del_t11")
        defer { try? FileManager.default.removeItem(at: db) }
        let state = MockDeleteState()
        state.deleteResponses = [(0, -7)]
        state.removeOnDeleteSuccess = false
        MockBaiduPanDeleteURLProtocol.requestHandler = makeHandler(state: state, remote: testRemote)
        let api = BaiduPanAPIClient(config: config, vaultID: "del_t11",
                                    session: makeDeleteMockSession(), tokenStore: store)
        var caughtPermission = false
        do { try await api.delete(remotePath: testRemote) }
        catch let e as StorageError { if case .permissionDenied = e { caughtPermission = true } }
        catch {}
        assert(caughtPermission, "T-11: info[].errno=-7 → throws .permissionDenied")
        assert(state.deleteCallCount == 1, "T-11: only 1 delete request (no retry for permission denied)")
    }

    // ──────────────────────────────────────────────
    // T-12：info[].errno=20012 (频控 429) → 抛 429，不退避
    // ──────────────────────────────────────────────
    do {
        print("  ▶ T-12: Verifying 429 frequency control no retry...")
        let (store, config, db) = makeAuthFixture(vaultID: "del_t12")
        defer { try? FileManager.default.removeItem(at: db) }
        let state = MockDeleteState()
        state.deleteResponses = [(0, 20012)]
        state.removeOnDeleteSuccess = false
        MockBaiduPanDeleteURLProtocol.requestHandler = makeHandler(state: state, remote: testRemote)
        let api = BaiduPanAPIClient(config: config, vaultID: "del_t12",
                                    session: makeDeleteMockSession(), tokenStore: store)
        var caught429 = false
        do { try await api.delete(remotePath: testRemote) }
        catch let e as StorageError { if case .serverError(let code, _) = e, code == 429 { caught429 = true } }
        catch {}
        assert(caught429, "T-12: info[].errno=20012 → throws .serverError(429)")
        assert(state.deleteCallCount == 1, "T-12: only 1 delete request (no retry for 429)")
    }

    // ──────────────────────────────────────────────
    // T-13：post-delete exists=false → 确认删除成功
    // ──────────────────────────────────────────────
    do {
        print("  ▶ T-13: Verifying post-delete exists=false → success...")
        let (store, config, db) = makeAuthFixture(vaultID: "del_t13")
        defer { try? FileManager.default.removeItem(at: db) }
        let state = MockDeleteState()
        state.existingFiles = [testRemote]
        state.deleteResponses = [(0, 0)]
        state.removeOnDeleteSuccess = true // 删除成功后移除
        state.consistencyLag = 0 // 立即一致
        MockBaiduPanDeleteURLProtocol.requestHandler = makeHandler(state: state, remote: testRemote)
        let client = BaiduPanStorageClient(config: config, vaultID: "del_t13",
                                           session: makeDeleteMockSession(), tokenStore: store)
        var threw = false
        do { try await client.delete(path: "/test.txt") } catch { threw = true }
        assert(!threw, "T-13: post-delete exists=false → delete(path:) returns successfully")
    }

    // ──────────────────────────────────────────────
    // T-14：post-delete exists=true → 抛 indeterminateMutation，不二次删除
    // ──────────────────────────────────────────────
    do {
        print("  ▶ T-14: Verifying post-delete exists=true → indeterminateMutation...")
        let (store, config, db) = makeAuthFixture(vaultID: "del_t14")
        defer { try? FileManager.default.removeItem(at: db) }
        let state = MockDeleteState()
        state.existingFiles = [testRemote]
        state.deleteResponses = [(0, 0)]
        state.removeOnDeleteSuccess = false // 删除"成功"但文件仍存在
        state.consistencyLag = 0
        MockBaiduPanDeleteURLProtocol.requestHandler = makeHandler(state: state, remote: testRemote)
        let client = BaiduPanStorageClient(config: config, vaultID: "del_t14",
                                           session: makeDeleteMockSession(), tokenStore: store)
        var caughtIndeterminate = false
        do { try await client.delete(path: "/test.txt") }
        catch let e as StorageError { if case .indeterminateMutation = e { caughtIndeterminate = true } }
        catch {}
        assert(caughtIndeterminate, "T-14: post-delete exists=true → throws .indeterminateMutation")
        assert(state.deleteCallCount == 1, "T-14: only 1 delete request (no auto second delete)")
    }

    // ──────────────────────────────────────────────
    // T-15：一致性窗口容忍（第一次 exists=true 陈旧，第二次 exists=false）
    // ──────────────────────────────────────────────
    do {
        print("  ▶ T-15: Verifying consistency window tolerance...")
        let (store, config, db) = makeAuthFixture(vaultID: "del_t15")
        defer { try? FileManager.default.removeItem(at: db) }
        let state = MockDeleteState()
        state.existingFiles = [testRemote]
        state.deleteResponses = [(0, 0)]
        state.removeOnDeleteSuccess = true
        state.consistencyLag = 0.5 // 删除后 0.5s 内 exists 返 true（陈旧缓存），之后 false
        MockBaiduPanDeleteURLProtocol.requestHandler = makeHandler(state: state, remote: testRemote)
        let client = BaiduPanStorageClient(config: config, vaultID: "del_t15",
                                           session: makeDeleteMockSession(), tokenStore: store)
        var threw = false
        do { try await client.delete(path: "/test.txt") } catch { threw = true }
        assert(!threw, "T-15: first exists=true (stale) → 1s retry → second exists=false → success")
    }

    // ──────────────────────────────────────────────
    // T-16：删除不存在路径（百度幂等）→ 探测通过
    // ──────────────────────────────────────────────
    do {
        print("  ▶ T-16: Verifying delete nonexistent idempotent...")
        let (store, config, db) = makeAuthFixture(vaultID: "del_t16")
        defer { try? FileManager.default.removeItem(at: db) }
        let state = MockDeleteState()
        state.existingFiles = [] // 文件不存在
        state.deleteResponses = [(0, 0)] // 百度幂等：删不存在不抛错
        state.removeOnDeleteSuccess = true
        state.consistencyLag = 0
        MockBaiduPanDeleteURLProtocol.requestHandler = makeHandler(state: state, remote: testRemote)
        let client = BaiduPanStorageClient(config: config, vaultID: "del_t16",
                                           session: makeDeleteMockSession(), tokenStore: store)
        var threw = false
        do { try await client.delete(path: "/test.txt") } catch { threw = true }
        assert(!threw, "T-16: delete nonexistent → idempotent success (Baidu semantics, not WebDAV 404)")
    }

    // ──────────────────────────────────────────────
    // T-17：Token 过期（errno=20016）→ 自动刷新后重试成功（退避计数不重置）
    // ──────────────────────────────────────────────
    do {
        print("  ▶ T-17: Verifying token refresh during delete...")
        let (store, config, db) = makeAuthFixture(vaultID: "del_t17")
        defer { try? FileManager.default.removeItem(at: db) }
        let state = MockDeleteState()
        // 第一次返 token 过期，第二次返成功
        state.deleteResponses = [(20016, nil), (0, 0)]
        state.removeOnDeleteSuccess = false
        MockBaiduPanDeleteURLProtocol.requestHandler = makeHandler(state: state, remote: testRemote)
        let api = BaiduPanAPIClient(config: config, vaultID: "del_t17",
                                    session: makeDeleteMockSession(), tokenStore: store)
        var threw = false
        do { try await api.delete(remotePath: testRemote) } catch { threw = true }
        assert(!threw, "T-17: errno=20016 → forceRefresh → retry → success (no throw)")
        assert(state.deleteCallCount == 2, "T-17: exactly 2 delete requests (1 expired + 1 after refresh)")
    }

    // ──────────────────────────────────────────────
    // T-18：ETag 预检不匹配 → 抛 412，不进入删除
    // ──────────────────────────────────────────────
    do {
        print("  ▶ T-18: Verifying ETag mismatch throws 412...")
        let (store, config, db) = makeAuthFixture(vaultID: "del_t18")
        defer { try? FileManager.default.removeItem(at: db) }
        let state = MockDeleteState()
        state.existingFiles = [testRemote] // 文件存在，currentETag 能取到 synthesized etag
        state.deleteResponses = [(0, 0)] // 不会被调用
        state.removeOnDeleteSuccess = false
        state.consistencyLag = 0
        MockBaiduPanDeleteURLProtocol.requestHandler = makeHandler(state: state, remote: testRemote)
        let client = BaiduPanStorageClient(config: config, vaultID: "del_t18",
                                           session: makeDeleteMockSession(), tokenStore: store)
        var caught412 = false
        do { try await client.delete(path: "/test.txt", expectedETag: "\"stale-etag\"") }
        catch let e as StorageError { if case .serverError(let code, _) = e, code == 412 { caught412 = true } }
        catch {}
        assert(caught412, "T-18: ETag mismatch → throws .serverError(412) before delete")
        assert(state.deleteCallCount == 0, "T-18: zero delete requests (ETag pre-check blocked)")
    }

    // ──────────────────────────────────────────────
    // T-18b：token 过期 → 刷新一次后仍过期 → 抛 authenticationFailed（DEF-128 同款单次闸门）
    // 场景：delete 两次都返 token 过期 errno=20016（模拟「过期 token + 无 refreshToken」或刷新无效），
    //   OAuth 刷新端点正常返回新 token，但新 token 仍被服务端判过期。
    // 期望：forceRefresh 仅触发一次（tokenRefreshed 闸门），第二次过期直接抛 authenticationFailed，
    //   不再递归刷新——消除「过期 token + 无 refreshToken」无限循环打满 API（缺陷 3 修复验证）。
    // 对照 T-17：T-17 是「刷新后成功」，本用例是「刷新后仍过期 → 闸门熔断」。
    // ──────────────────────────────────────────────
    do {
        print("  ▶ T-18b: Verifying token-refresh gate (refresh once then still expired → throw)...")
        let (store, config, db) = makeAuthFixture(vaultID: "del_t18b")
        defer { try? FileManager.default.removeItem(at: db) }
        let state = MockDeleteState()
        // 两次都返 token 过期（刷新端点仍正常返回新 token，但新 token 仍被服务端判过期）
        state.deleteResponses = [(20016, nil), (20016, nil)]
        state.removeOnDeleteSuccess = false
        MockBaiduPanDeleteURLProtocol.requestHandler = makeHandler(state: state, remote: testRemote)
        let api = BaiduPanAPIClient(config: config, vaultID: "del_t18b",
                                    session: makeDeleteMockSession(), tokenStore: store)
        var caughtAuth = false
        do { try await api.delete(remotePath: testRemote) }
        catch let e as StorageError { if case .authenticationFailed = e { caughtAuth = true } }
        catch {}
        assert(caughtAuth, "T-18b: refresh once then still expired → throws .authenticationFailed (gate tripped)")
        assert(state.deleteCallCount == 2, "T-18b: exactly 2 delete requests (1 expired + 1 after refresh; gate blocks 3rd, no infinite loop)")
    }

    // ──────────────────────────────────────────────
    // T-19 / T-20：既有用例回归守卫
    // 验证方式=全量 test.sh 跑 BaiduPanRegression / BaiduPanOperationsLive 套件不破坏
    // （本文件不单独断言，由 test.sh EXIT=0 + FAILED=0 合流门保证）
    // ──────────────────────────────────────────────
    print("  ▶ T-19/T-20: Existing suite regression guard — verified by test.sh full run (BaiduPanRegression + BaiduPanOperationsLive)")

    print("  ─────────────────────────────────────")
    print("  ✅ BaiduPanDeleteRegression: ALL PASS (T-1~T-20 + T-18b)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
}
