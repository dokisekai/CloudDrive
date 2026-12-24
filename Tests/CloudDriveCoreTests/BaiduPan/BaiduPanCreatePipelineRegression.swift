//
//  BaiduPanCreatePipelineRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-C.4.1「新建管线」回归测试套件
//
//  锁定 BaiduPan createDirectory / root ensure / createFile 的 createIfAbsent 契约（蓝本 §7 T-1~T-8）：
//  - D-04a/b/c：createFolder rtype 默认 0，双调用点删显式 rtype:1 实参（静态 grep）
//  - D-04d：errno=-8 已存在 → 412「文件或目录已存在」→ createDirectory/root ensure 幂等成功（动态）
//  - D-04e：createFolder 请求体含 mode=1（静态 grep）
//  - D-03a：createFile 返回前校验 resp.path==请求路径，≠→serverError(412)（动态+静态）
//  - DEF-070 防回退：+Upload.swift L56 rtype 映射保持 (createIfAbsent)?2:3（静态）
//
//  夹具复用（AD-29 R-2，同 target internal 直接引用，零新增基建）：
//  - MockBaiduPanURLProtocol（见 BaiduPanRegression.swift L24，internal 跨文件可见）
//  - makeMockSession 为 BaiduPanRegression.swift 文件私有，本套件补本地副本（A.2.1 先例，chief 合并调和）
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
import CloudDriveStorage
import CloudDrivePersistence

private struct CreatePipelineTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：makeMockSession 为 BaiduPanRegression.swift L78 同名助手为 private 文件私有、跨文件不可见
//（AD-29 R-2「internal 直接引用」假设经编译证伪；chief 合并调和就地补齐，不动既有套件）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - REQ001-C.4.1 Create Pipeline Regression Suite

public func runBaiduPanCreatePipelineRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running BaiduPan Create Pipeline Regressions (REQ001-C.4.1)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件测试隔离（对齐 BaiduPanRegression 既有惯例）
    BaiduPanTokenStore.clearInMemoryTokens()

    var failCount = 0
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [BaiduPan-CreatePipeline] PASSED: \(name)")
        } else {
            print("  ❌ [FAIL] [BaiduPan-CreatePipeline] FAILED: \(name)")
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

    /// 构造注入 mock session / tokenStore 的 BaiduPanStorageClient。
    func makeClient(vaultID: String, session: URLSession, store: BaiduPanTokenStore) -> BaiduPanStorageClient {
        let config = BaiduPanStorageConfig(
            appID: "app_1",
            appKey: "key_1",
            clientSecret: "secret_1",
            appFolderName: "CloudDrive"
        )
        return BaiduPanStorageClient(config: config, vaultID: vaultID, session: session, tokenStore: store)
    }

    // 源码路径解析（参照 BaiduPanListPaginationRegression T-6/T-8 的 #file 替换惯例）
    let testsDir = "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanCreatePipelineRegression.swift"
    let apiClientPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient.swift")
    let storageClientPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanStorageClient.swift")
    let uploadPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient+Upload.swift")

    // ── T-1（静态 grep）：createFolder 调用面无显式 rtype:1 实参 ──
    do {
        print("  ▶ T-1: static grep — no createFolder call with explicit rtype:1")
        var hits = 0
        for srcPath in [apiClientPath, storageClientPath] {
            guard let src = try? String(contentsOfFile: srcPath, encoding: .utf8) else { throw CreatePipelineTestFailure(description: "DEF-154: 源码不可读 \(srcPath)") }  // DEF-154
            for line in src.components(separatedBy: "\n") {
                if line.contains("createFolder") && line.contains("rtype: 1") {
                    hits += 1
                }
            }
        }
        assert(hits == 0, "T-1: createFolder 调用面无显式 rtype:1（命中 \(hits) 处，期望 0）")
    }

    // ── T-2（静态 grep）：createFolder 定义含 rtype: Int = 0 + mode=1 ──
    do {
        print("  ▶ T-2: static grep — createFolder definition has rtype: Int = 0 and mode=1")
        guard let src = try? String(contentsOfFile: apiClientPath, encoding: .utf8) else { throw CreatePipelineTestFailure(description: "DEF-154: 源码不可读 \(apiClientPath)") }  // DEF-154
        assert(src.contains("func createFolder") && src.contains("rtype: Int = 0"),
               "T-2a: createFolder 定义含 rtype: Int = 0（D-04a）")
        assert(src.contains("\"mode\": \"1\""),
               "T-2b: createFolder 请求体含 mode=1（D-04e，AD-30 R-3）")
    }

    // ── T-3（静态 grep）：+Upload.swift rtype 映射保持 (createIfAbsent)?2:3（DEF-070 防回退）──
    do {
        print("  ▶ T-3: static grep — +Upload.swift rtype mapping stays (createIfAbsent)?2:3 (DEF-070)")
        guard let src = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw CreatePipelineTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        assert(src.contains("(mode == .createIfAbsent) ? 2 : 3"),
               "T-3: +Upload.swift L56 rtype 映射保持 (createIfAbsent)?2:3（DEF-070 防回退）")
    }

    // ── T-4（静态 grep）：post-create 校验存在（resp.path 校验 + 412 抛出）──
    do {
        print("  ▶ T-4: static grep — post-create resp.path validation + 412 throw exists")
        guard let src = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw CreatePipelineTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        assert(src.contains("resp.path") && src.contains("Server renamed to") && src.contains("412"),
               "T-4: post-create 校验存在（resp.path != remotePath → serverError(412, \"Server renamed\")，D-03a）")
    }

    // ── T-5（动态）：createDirectory 幂等——createFolder 抛 serverError(412, 已存在) → 不抛出 ──
    do {
        print("  ▶ T-5: createDirectory idempotent — errno=-8 (412 已存在) → no throw")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_cre_t5")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "cre_vault_t5"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // method=create + isdir=1 = createFolder；返回 errno=-8（已存在）
            if url.contains("method=create") {
                let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                if bodyStr.contains("isdir=1") {
                    // errno=-8 → throwIfFailed → BaiduPanSupport L183-184 → serverError(412, "文件或目录已存在 (...)")
                    let json = "{\"errno\":-8,\"errmsg\":\"文件或目录已存在\"}".data(using: .utf8)!
                    return (ok200(request), json)
                }
            }
            return (ok200(request), "{\"errno\":0}".data(using: .utf8)!)
        }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        do {
            try await client.createDirectory(path: "/testdir")
        } catch {
            threw = true
        }
        assert(!threw, "T-5: createDirectory 遇 errno=-8 已存在→幂等成功不抛出（D-04d）")
    }

    // ── T-6（动态）：root ensure 幂等——listDirectory notFound → createFolder 已存在 → listDirectory 成功 ──
    do {
        print("  ▶ T-6: root ensure idempotent — list notFound → createFolder 已存在 → list succeeds")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_cre_t6")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "cre_vault_t6"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        // list 调用计数器：第一次（root ensure 的 listDirectory("/")）→ errno=-9；第二次（复验）→ errno=0/list=[]
        final class ListBox: @unchecked Sendable {
            var listHits = 0
            let lock = NSLock()
        }
        let box = ListBox()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""

            // method=list（listDirectory / checkDirectoryExists 共用）：按调用序区分
            if url.contains("method=list") {
                box.lock.lock(); box.listHits += 1; let n = box.listHits; box.lock.unlock()
                if n == 1 {
                    // 第一次 listDirectory("/") → errno=-9 notFound → 进入 catch StorageError.notFound
                    let json = "{\"errno\":-9,\"errmsg\":\"file not found\"}".data(using: .utf8)!
                    return (ok200(request), json)
                }
                // 第二次 listDirectory("/")（复验）→ errno=0/list=[] → 成功
                return (ok200(request), "{\"errno\":0,\"list\":[]}".data(using: .utf8)!)
            }

            // method=create + isdir=1 = createFolder(root) → errno=-8 已存在 → 412 幂等成功
            if url.contains("method=create") {
                let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                if bodyStr.contains("isdir=1") {
                    let json = "{\"errno\":-8,\"errmsg\":\"文件或目录已存在\"}".data(using: .utf8)!
                    return (ok200(request), json)
                }
            }

            // userInfo/quota 等其他端点 → 404（testConnection 中 try? 吞错，不影响流程）
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        var connected = false
        do {
            connected = try await client.testConnection()
        } catch {
            threw = true
        }
        assert(!threw, "T-6: root ensure 流程不抛出（list notFound → createFolder 已存在 → list 复验成功）")
        assert(connected, "T-6: testConnection 返回 true（连通性验证通过）")

        box.lock.lock(); let hits = box.listHits; box.lock.unlock()
        assert(hits >= 2, "T-6b: list 至少调用 2 次（初次 notFound + 复验成功，实际 \(hits) 次）")
    }

    // ── T-7（动态）：createIfAbsent 重命名场景——create 响应 errno=0 且 path≠请求路径 → 412 ──
    do {
        print("  ▶ T-7: createIfAbsent rename — errno=0 + path≠request → serverError(412), isConflict==true")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_cre_t7")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "cre_vault_t7"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""

            // exists 预探测：method=meta → errno=-9（notFound → exists=false）
            if url.contains("method=meta") {
                let json = "{\"errno\":-9,\"errmsg\":\"file not found\"}".data(using: .utf8)!
                return (ok200(request), json)
            }

            // exists 预探测：method=list（checkDirectoryExists / checkParentContains）→ errno=-9（notFound）
            if url.contains("method=list") {
                let json = "{\"errno\":-9,\"errmsg\":\"file not found\"}".data(using: .utf8)!
                return (ok200(request), json)
            }

            // precreate → errno=0, uploadid, block_list=[0]（需上传分片）
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t7\",\"return_type\":1,\"block_list\":[0]}".data(using: .utf8)!
                return (ok200(request), json)
            }

            // locateupload → host
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }

            // superfile2（分片上传）→ errno=0, md5
            if url.contains("superfile2") {
                let json = "{\"errno\":0,\"md5\":\"mock_slice_t7\"}".data(using: .utf8)!
                return (ok200(request), json)
            }

            // create（文件合并）→ errno=0 但 path≠请求路径（服务端擅自重命名）
            if url.contains("method=create") {
                let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                if bodyStr.contains("isdir=0") {
                    // 请求 path=/apps/CloudDrive/renamed.txt；响应 path 不同 → D-03a 校验触发 412
                    let json = """
                    {"errno":0,"fs_id":77777,"path":"/apps/CloudDrive/renamed (冲突副本).txt","size":1024,"mtime":1700000000,"isdir":0}
                    """.data(using: .utf8)!
                    return (ok200(request), json)
                }
            }

            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_cre_t7_\(UUID().uuidString).bin")
        try Data(repeating: 0x55, count: 1024).write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var caught: Error?
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/renamed.txt", mode: .createIfAbsent, progress: { _ in })
        } catch {
            caught = error
        }
        assert(caught != nil, "T-7: createIfAbsent 重命名场景 → uploadFile 抛出（D-03a post-create 校验）")

        // isConflict 语义：statusCode==412（对接 SyncService+Execution L24-28）
        var is412 = false
        if let se = caught as? StorageError, case .serverError(let code, _) = se, code == 412 {
            is412 = true
        }
        assert(is412, "T-7: 抛出为 StorageError.serverError(412)（isConflict==true，对接 Execution 冲突分叉链）")
    }

    // ── T-8（动态）：createIfAbsent 正常场景——errno=0 且 path==请求路径 → 返回 etag 不抛错 ──
    do {
        print("  ▶ T-8: createIfAbsent normal — errno=0 + path==request → returns etag, no throw")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_cre_t8")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "cre_vault_t8"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""

            // exists 预探测：method=meta → errno=-9（notFound → exists=false）
            if url.contains("method=meta") {
                let json = "{\"errno\":-9,\"errmsg\":\"file not found\"}".data(using: .utf8)!
                return (ok200(request), json)
            }

            // exists 预探测：method=list → errno=-9
            if url.contains("method=list") {
                let json = "{\"errno\":-9,\"errmsg\":\"file not found\"}".data(using: .utf8)!
                return (ok200(request), json)
            }

            // precreate
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t8\",\"return_type\":1,\"block_list\":[0]}".data(using: .utf8)!
                return (ok200(request), json)
            }

            // locateupload
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }

            // superfile2
            if url.contains("superfile2") {
                let json = "{\"errno\":0,\"md5\":\"mock_slice_t8\"}".data(using: .utf8)!
                return (ok200(request), json)
            }

            // create（文件合并）→ errno=0 且 path==请求路径（正常，D-03a 校验通过）
            if url.contains("method=create") {
                let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                if bodyStr.contains("isdir=0") {
                    // 从 body 提取请求 path，原样回传（确保 path==请求路径）
                    var reqPath = "/apps/CloudDrive/normal.txt"
                    for p in bodyStr.components(separatedBy: "&") {
                        let kv = p.components(separatedBy: "=")
                        if kv.count == 2 && kv[0] == "path" {
                            reqPath = kv[1].removingPercentEncoding ?? kv[1]
                        }
                    }
                    let json = "{\"errno\":0,\"fs_id\":88888,\"path\":\"\(reqPath)\",\"size\":1024,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                    return (ok200(request), json)
                }
            }

            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_cre_t8_\(UUID().uuidString).bin")
        try Data(repeating: 0x55, count: 1024).write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        var etag: String?
        do {
            etag = try await client.uploadFile(localURL: tempUploadFile, to: "/normal.txt", mode: .createIfAbsent, progress: { _ in })
        } catch {
            threw = true
        }
        assert(!threw, "T-8: createIfAbsent 正常场景（path==请求路径）→ 不抛错（D-03a 校验通过，防误伤）")
        assert(etag != nil, "T-8: 返回合成 ETag（上传成功）")
    }

    // ── 出口汇总 ──
    if failCount > 0 {
        print("❌ [BaiduPan-CreatePipeline] FAILED: \(failCount) check(s) failed")
        fatalError("BaiduPan CreatePipeline regression failed: \(failCount) check(s)")
    } else {
        print("✅ [BaiduPan-CreatePipeline] All T-1~T-8 checks passed")
    }
}
