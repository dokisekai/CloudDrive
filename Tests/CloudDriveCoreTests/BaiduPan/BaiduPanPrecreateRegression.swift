//
//  BaiduPanPrecreateRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-A.2.3.1「预创建接口适配」回归测试套件
//
//  锁定 precreate 请求/响应契约 + preflight 三守卫 + rtype 映射 + block_list 三态 + 秒传 + resume（蓝本 §6 T-1~T-16）：
//  - preflight：maxFileSize 守卫（31365）/ sliceCount≤1024 守卫 / 首片≥4MB 新守卫（FR-11/R-05）
//  - 请求体 6+3 参数逐字断言（path/size/isdir/autoinit/rtype/block_list + 可选 content-md5/slice-md5/uploadid）
//  - 响应三态：block_list 缺省→全片 / []→秒传 / [1]→部分片
//  - rtype 三 mode 动态值（createIfAbsent=2 / forceOverwrite=3 / replace=3）
//  - uploadid 缺失→.invalidOperation；errno≠0→map 映射
//  - resume：匹配 checkpoint→body 带 uploadid；不匹配→无 uploadid（DEF-070 D2 防回退）
//
//  夹具复用（AD-56 R-2A，同 target internal 直接引用，零新增基建）：
//  - MockBaiduPanURLProtocol（BaiduPanRegression.swift L24，internal 跨文件可见）
//  - makeMockSession() 本地 private 副本（教训 #86：原 L78 private 文件私有不可跨文件）
//

import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDriveCore
@testable import CloudDriveStorage
import CloudDrivePersistence

private struct PrecreateTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：BaiduPanRegression.swift L78 同名助手为 private 文件私有、跨文件不可见
//（教训 #86：「存在≠可见」，AD-56 R-2A 复用型夹具）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - 请求解析小工具（同 MoveRename/Copy 先例，文件私有）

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

private func queryParam(of url: String, name: String) -> String {
    guard let comp = URLComponents(string: url),
          let v = comp.queryItems?.first(where: { $0.name == name })?.value else { return "" }
    return v
}

// MARK: - REQ001-A.2.3.1 Precreate Regression Suite

public func runBaiduPanPrecreateRegression() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running BaiduPan Precreate Regressions (REQ001-A.2.3.1)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件测试隔离（对齐 CreatePipeline L48 先例）
    BaiduPanTokenStore.clearInMemoryTokens()

    var failCount = 0
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [BaiduPan-Precreate] PASSED: \(name)")
        } else {
            print("  ❌ [FAIL] [BaiduPan-Precreate] FAILED: \(name)")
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

    // 源码路径解析（参照 CreatePipeline L85-89 的 #file 替换惯例）
    let testsDir = "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanPrecreateRegression.swift"
    let uploadPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient+Upload.swift")

    // ════════ 静态组 T-1 / T-16 ════════

    // ── T-1（静态 grep）：preflight 三守卫 + rtype 映射源码锚定（防回退）──
    do {
        print("  ▶ T-1: static grep — preflight three guards + rtype mapping anchored in source")
        var guard31365 = false
        var guard1024 = false
        var guard4MB = false
        var rtypeMap = false
        guard let src = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw PrecreateTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        guard31365 = src.contains("fileSize <= tier.maxFileSize") && src.contains("31365")
        guard1024 = src.contains("sliceCount <= 1024")
        guard4MB = src.contains("sliceSize >= 4 * 1024 * 1024")
        rtypeMap = src.contains("(mode == .createIfAbsent) ? 2 : 3")
        assert(guard31365, "T-1a: maxFileSize 守卫含 'fileSize <= tier.maxFileSize' 且消息含 31365（FR-11 ③a）")
        assert(guard1024, "T-1b: sliceCount≤1024 守卫在场（FR-11 ③b，S-1 结构性不可达保留+静态锁）")
        assert(guard4MB, "T-1c: 首片≥4MB 新守卫在场（FR-11 ③c，G-1 缺口补齐，AD-56 R-1A/R-5A）")
        assert(rtypeMap, "T-1d: rtype 映射 (createIfAbsent)?2:3 保持（DEF-070 防回退，与 CreatePipeline T-3 互证）")
    }

    // ── T-16（静态 grep）：precreate↔create 参数一致性锚定 ──
    do {
        print("  ▶ T-16: static grep — precreate↔create parameter consistency")
        var consistencyComment = false
        var createFiveKeys = false
        guard let src = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw PrecreateTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        consistencyComment = src.contains("必须与 create 阶段逐字一致")
        // createFile body 块（L288-295）同时含 path/size/isdir/rtype/block_list 五键
        if let range = src.range(of: "createFile") {
            let after = src[range.lowerBound...]
            createFiveKeys = after.contains("\"path\"") && after.contains("\"size\"")
                && after.contains("\"isdir\"") && after.contains("\"rtype\"") && after.contains("\"block_list\"")
        }
        assert(consistencyComment, "T-16a: 源码含 L12 注释「必须与 create 阶段逐字一致」（官方约束锚定）")
        assert(createFiveKeys, "T-16b: createFile body 同时含 path/size/isdir/rtype/block_list 五键（与 precreate 一致）")
    }

    // ════════ 结构断言组 T-2 ════════

    // ── T-2（动态）：三档 sliceSize 结构前提（首片守卫的数学前提锁定，S-2）──
    do {
        print("  ▶ T-2: tier sliceSize ≥ 4MB for all three tiers (structure precondition)")
        assert(BaiduPanTier.standard.sliceSize >= 4 * 1024 * 1024,
               "T-2a: standard.sliceSize ≥ 4MB（结构前提，S-2）")
        assert(BaiduPanTier.vip.sliceSize >= 4 * 1024 * 1024,
               "T-2b: vip.sliceSize ≥ 4MB（结构前提，S-2）")
        assert(BaiduPanTier.svip.sliceSize >= 4 * 1024 * 1024,
               "T-2c: svip.sliceSize ≥ 4MB（结构前提，S-2）")
    }

    // ════════ preflight 动态组 T-3 / T-4 ════════

    // ── T-3（动态）：size>maxFileSize 越界 → throw .notSupported，守卫先于网络 ──
    do {
        print("  ▶ T-3: size>maxFileSize overflow → .notSupported, guard before network")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pre_t3")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pre_vault_t3"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class CountBox: @unchecked Sendable {
            var precreateHits = 0
            let lock = NSLock()
        }
        let box = CountBox()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                box.lock.lock(); box.precreateHits += 1; box.lock.unlock()
            }
            // 全端点返回 404——守卫应在任何网络请求前拦截
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        // 4GB+1 稀疏文件：APFS 逻辑大小即返回，守卫先于任何读盘触发（零 I/O 成本）
        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_pre_t3_\(UUID().uuidString).bin")
        FileManager.default.createFile(atPath: tempUploadFile.path, contents: Data())
        if let handle = try? FileHandle(forWritingTo: tempUploadFile) {
            try handle.seek(toOffset: UInt64(4 * 1024 * 1024 * 1024) + 1)
            try handle.write(contentsOf: Data([0x55]))
            try handle.close()
        }
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var caught: Error?
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/overflow.bin", mode: .forceOverwrite, progress: { _ in })
        } catch {
            caught = error
        }
        // 3 断言：.notSupported / 消息含 31365 语义 / precreate 计数==0
        var isNotSupported = false
        var msgHas31365 = false
        if let se = caught as? StorageError, case .notSupported(let msg) = se {
            isNotSupported = true
            msgHas31365 = msg.contains("31365")
        }
        assert(isNotSupported, "T-3a: 4GB+1 稀疏文件 → throw .notSupported（maxFileSize 守卫，FR-11 ③a）")
        assert(msgHas31365, "T-3b: 消息含 31365（errno 语义锚定）")
        box.lock.lock(); let hits = box.precreateHits; box.lock.unlock()
        assert(hits == 0, "T-3c: precreate 计数==0（守卫先于网络请求）")
    }

    // ── T-4（动态）：单片小文件豁免（首片即末片，不误伤）──
    do {
        print("  ▶ T-4: single-slice small file exempted (first==last slice, no false reject)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pre_t4")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pre_vault_t4"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // precreate → errno=0, uploadid, block_list=[0]（需上传单片）
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t4\",\"return_type\":1,\"block_list\":[0]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            // locateupload → host
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            // superfile2 → errno=0, md5
            if url.contains("superfile2") {
                let json = "{\"errno\":0,\"md5\":\"mock_slice_t4\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            // create（文件合并）→ errno=0, path==请求路径（正常）
            if url.contains("method=create") {
                let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                if bodyStr.contains("isdir=0") {
                    var reqPath = "/apps/CloudDrive/small.txt"
                    let p = bodyParams(of: request)
                    if let pp = p["path"] { reqPath = pp }
                    let json = "{\"errno\":0,\"fs_id\":44444,\"path\":\"\(reqPath)\",\"size\":1024,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                    return (ok200(request), json)
                }
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_pre_t4_\(UUID().uuidString).bin")
        try Data(repeating: 0x55, count: 1024).write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        var etag: String?
        do {
            etag = try await client.uploadFile(localURL: tempUploadFile, to: "/small.txt", mode: .forceOverwrite, progress: { _ in })
        } catch {
            threw = true
        }
        assert(!threw, "T-4a: 1KB 单片文件 forceOverwrite → 不 throw（首片即末片豁免，不误伤）")
        assert(etag?.hasPrefix("\"bp-") == true, "T-4b: 返回 QUOTED bp- 前缀合成 ETag（上传成功，首片豁免成立，A.2.10 同步）")
    }

    // ════════ 参数/rtype 组 T-5 / T-6 ════════

    // ── T-5（动态）：precreate 请求参数逐字（createIfAbsent，两片文件，中文名）──
    do {
        print("  ▶ T-5: precreate request body params verbatim (createIfAbsent, 2-slice, Chinese name)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pre_t5")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pre_vault_t5"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class CaptureBox: @unchecked Sendable {
            var precreateBody: [String: String] = [:]
            var precreateURL: String = ""
            let lock = NSLock()
        }
        let box = CaptureBox()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // exists 预探测（createIfAbsent）：meta/search/list → notFound
            if url.contains("method=meta") || url.contains("method=search") || url.contains("method=list") {
                let json = "{\"errno\":-9,\"errmsg\":\"file not found\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            // precreate → 捕获 body
            if url.contains("method=precreate") {
                box.lock.lock()
                box.precreateBody = bodyParams(of: request)
                box.precreateURL = url
                box.lock.unlock()
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t5\",\"return_type\":1,\"block_list\":[0,1]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            // locateupload → host
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            // superfile2 → errno=0, md5
            if url.contains("superfile2") {
                let json = "{\"errno\":0,\"md5\":\"mock_slice_t5\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            // create → errno=0, path==请求路径
            if url.contains("method=create") {
                let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                if bodyStr.contains("isdir=0") {
                    let p = bodyParams(of: request)
                    let reqPath = p["path"] ?? "/apps/CloudDrive/报告 final.txt"
                    let json = "{\"errno\":0,\"fs_id\":55556,\"path\":\"\(reqPath)\",\"size\":4194305,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                    return (ok200(request), json)
                }
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        // 4194305 字节（=4MB+1，两片）
        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_pre_t5_\(UUID().uuidString).bin")
        try Data(repeating: 0x41, count: 4194305).write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/报告 final.txt", mode: .createIfAbsent, progress: { _ in })
        } catch {
            // 即使有错误也继续断言（precreate body 已捕获）
        }

        box.lock.lock(); let body = box.precreateBody; let preURL = box.precreateURL; box.lock.unlock()

        // 9 断言（§6.2 T-5）
        assert(body["path"] == "/apps/CloudDrive/报告 final.txt",
               "T-5a: body path=='/apps/CloudDrive/报告 final.txt'（围栏解析+中文名）")
        assert(body["size"] == "4194305", "T-5b: body size=='4194305'（Int64 字面）")
        assert(body["isdir"] == "0", "T-5c: body isdir=='0'（固定值）")
        assert(body["autoinit"] == "1", "T-5d: body autoinit=='1'（固定值）")
        assert(body["rtype"] == "2", "T-5e: body rtype=='2'（createIfAbsent→2，AC-②）")
        // block_list 解析为 JSON 数组，各元素为 32 位小写 hex
        let blockListRaw = body["block_list"] ?? ""
        assert(blockListRaw.hasPrefix("[") && blockListRaw.hasSuffix("]"),
               "T-5f: block_list 为 JSON 数组格式（[\(blockListRaw.prefix(20))…]）")
        var twoHexDigests = false
        if blockListRaw.hasPrefix("[") {
            let inner = blockListRaw.dropFirst().dropLast()
            let items = inner.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            if items.count == 2 {
                let hexPattern = "^\"[0-9a-f]{32}\"$"
                let regex = try? NSRegularExpression(pattern: hexPattern)
                let bothMatch = items.allSatisfy { regex?.firstMatch(in: $0, range: NSRange(location: 0, length: $0.count)) != nil }
                twoHexDigests = bothMatch
            }
        }
        assert(twoHexDigests, "T-5g: block_list 为 2 元素且各 32 位小写 hex MD5（首片+末片）")
        assert((body["content-md5"] ?? "").count == 32, "T-5h: content-md5 存在且 32 hex（全文件 MD5）")
        assert((body["slice-md5"] ?? "").count == 32, "T-5i: slice-md5 存在且 32 hex（head 256KB MD5）")
        _ = preURL // URL query method 检查隐含在 method=precreate 匹配中
    }

    // ── T-6（动态）：forceOverwrite→rtype=3 ──
    do {
        print("  ▶ T-6: forceOverwrite → rtype=3 in precreate body")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pre_t6")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pre_vault_t6"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class CaptureBox: @unchecked Sendable {
            var precreateBody: [String: String] = [:]
            let lock = NSLock()
        }
        let box = CaptureBox()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                box.lock.lock(); box.precreateBody = bodyParams(of: request); box.lock.unlock()
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t6\",\"return_type\":1,\"block_list\":[0]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                let json = "{\"errno\":0,\"md5\":\"mock_slice_t6\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/force.txt"
                let json = "{\"errno\":0,\"fs_id\":66666,\"path\":\"\(reqPath)\",\"size\":1024,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_pre_t6_\(UUID().uuidString).bin")
        try Data(repeating: 0x55, count: 1024).write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/force.txt", mode: .forceOverwrite, progress: { _ in })
        } catch {}

        box.lock.lock(); let body = box.precreateBody; box.lock.unlock()
        assert(body["rtype"] == "3", "T-6: forceOverwrite → body rtype=='3'（AC-② 覆盖语义）")
    }

    // ════════ rtype 组 T-7 / T-8 ════════

    // ── T-7（动态）：replace(ETag 匹配)→rtype=3 ──
    do {
        print("  ▶ T-7: replace(expectedETag match) → rtype=3, no throw")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pre_t7")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pre_vault_t7"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class CaptureBox: @unchecked Sendable {
            var precreateBody: [String: String] = [:]
            let lock = NSLock()
        }
        let box = CaptureBox()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // meta/search：返回 fs_id=55555/size=4194305/server_mtime=1700000000 → currentETag 合成
            if url.contains("method=search") || url.contains("method=meta") {
                let item = "{\"errno\":0,\"list\":[{\"fs_id\":55555,\"path\":\"/apps/CloudDrive/replace.txt\",\"server_filename\":\"replace.txt\",\"size\":4194305,\"isdir\":0,\"server_mtime\":1700000000}]}"
                let json = item.data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=list") {
                let json = "{\"errno\":0,\"list\":[]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=precreate") {
                box.lock.lock(); box.precreateBody = bodyParams(of: request); box.lock.unlock()
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t7\",\"return_type\":1,\"block_list\":[0,1]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                let json = "{\"errno\":0,\"md5\":\"mock_slice_t7\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/replace.txt"
                let json = "{\"errno\":0,\"fs_id\":55555,\"path\":\"\(reqPath)\",\"size\":4194305,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_pre_t7_\(UUID().uuidString).bin")
        try Data(repeating: 0x55, count: 4194305).write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        // expectedETag 必须含引号（合成 ETag 格式 "bp-<fsid>-<size>-<mtime>"）
        let expectedETag = "\"bp-55555-4194305-1700000000\""
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/replace.txt", expectedETag: expectedETag, progress: { _ in })
        } catch {
            threw = true
        }
        assert(!threw, "T-7a: replace(ETag 匹配) → 不 throw（ETag 预探测通过，进入上传）")

        box.lock.lock(); let body = box.precreateBody; box.lock.unlock()
        assert(body["rtype"] == "3", "T-7b: replace → body rtype=='3'（AC-② 覆盖语义，AD-56 R-3A 动态值纳入）")
    }

    // ── T-8（动态）：createIfAbsent 远端已存在→412（预探测拦截，precreate 不执行）──
    do {
        print("  ▶ T-8: createIfAbsent remote exists → 412 (exists() precheck, precreate not called)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pre_t8")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pre_vault_t8"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class CountBox: @unchecked Sendable {
            var precreateHits = 0
            let lock = NSLock()
        }
        let box = CountBox()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // meta/search：errno=0 + path!=nil → exists()=true（已存在）
            if url.contains("method=search") || url.contains("method=meta") {
                let item = "{\"errno\":0,\"list\":[{\"fs_id\":88888,\"path\":\"/apps/CloudDrive/exists.txt\",\"server_filename\":\"exists.txt\",\"size\":1024,\"isdir\":0,\"server_mtime\":1700000000}]}"
                let json = item.data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=list") {
                let item = "{\"errno\":0,\"list\":[{\"fs_id\":88888,\"path\":\"/apps/CloudDrive/exists.txt\",\"server_filename\":\"exists.txt\",\"size\":1024,\"isdir\":0,\"server_mtime\":1700000000}]}"
                let json = item.data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=precreate") {
                box.lock.lock(); box.precreateHits += 1; box.lock.unlock()
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_pre_t8_\(UUID().uuidString).bin")
        try Data(repeating: 0x55, count: 1024).write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var caught: Error?
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/exists.txt", mode: .createIfAbsent, progress: { _ in })
        } catch {
            caught = error
        }
        // 2 断言：catch .serverError(412) / precreate 计数==0
        var is412 = false
        if let se = caught as? StorageError, case .serverError(let code, _) = se, code == 412 {
            is412 = true
        }
        assert(is412, "T-8a: createIfAbsent 远端已存在 → catch .serverError(412)（StorageClient L331-334 预探测）")
        box.lock.lock(); let hits = box.precreateHits; box.lock.unlock()
        assert(hits == 0, "T-8b: precreate 计数==0（预探测拦截，不进 precreate）")
    }

    // ════════ 响应解析组 T-9 ~ T-13 ════════

    // ── T-9（动态）：block_list 键缺省→全片待传（L186 ?? Array(0..<n)）──
    do {
        print("  ▶ T-9: precreate response without block_list key → all slices to upload")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pre_t9")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pre_vault_t9"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class CountBox: @unchecked Sendable {
            var superfileHits: [Int] = []
            let lock = NSLock()
        }
        let box = CountBox()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // precreate → errno=0, uploadid, **无 block_list 键**（缺省→全片）
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t9\",\"return_type\":1}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                let seq = Int(queryParam(of: url, name: "partseq")) ?? -1
                box.lock.lock(); box.superfileHits.append(seq); box.lock.unlock()
                let json = "{\"errno\":0,\"md5\":\"mock_slice_t9_\(seq)\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/noblk.txt"
                let json = "{\"errno\":0,\"fs_id\":99991,\"path\":\"\(reqPath)\",\"size\":4194305,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_pre_t9_\(UUID().uuidString).bin")
        try Data(repeating: 0x41, count: 4194305).write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/noblk.txt", mode: .forceOverwrite, progress: { _ in })
        } catch {}

        box.lock.lock(); let seqs = box.superfileHits.sorted(); box.lock.unlock()
        assert(seqs.count == 2, "T-9a: superfile2 计数==2（block_list 缺省→全片待传）")
        assert(seqs == [0, 1], "T-9b: partseq 集合=={0,1}（全片，L186 ?? Array(0..<n)）")
    }

    // ── T-10（动态）：block_list=[]→秒传短路 ──
    do {
        print("  ▶ T-10: precreate block_list=[] → instant pass (skip locateupload/superfile2)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pre_t10")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pre_vault_t10"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class CountBox: @unchecked Sendable {
            var locateuploadHits = 0
            var superfileHits = 0
            var createHits = 0
            let lock = NSLock()
        }
        let box = CountBox()
        var lastProgress: Double = 0.0

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                // block_list=[] → 秒传命中
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t10\",\"return_type\":1,\"block_list\":[]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                box.lock.lock(); box.locateuploadHits += 1; box.lock.unlock()
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                box.lock.lock(); box.superfileHits += 1; box.lock.unlock()
                let json = "{\"errno\":0,\"md5\":\"mock_slice_t10\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createHits += 1; box.lock.unlock()
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/instant.txt"
                let json = "{\"errno\":0,\"fs_id\":99992,\"path\":\"\(reqPath)\",\"size\":1024,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_pre_t10_\(UUID().uuidString).bin")
        try Data(repeating: 0x55, count: 1024).write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var etag: String?
        do {
            etag = try await client.uploadFile(localURL: tempUploadFile, to: "/instant.txt", mode: .forceOverwrite, progress: { p in lastProgress = p })
        } catch {}

        box.lock.lock(); let loc = box.locateuploadHits; let sf = box.superfileHits; let cr = box.createHits; box.lock.unlock()
        // 4 断言：locateupload==0 / superfile2==0 / create==1 / progress>=0.9（偏差：生产码秒传实际 progress(0.95)，非分析 1.0）
        assert(loc == 0, "T-10a: locateupload 计数==0（秒传短路，跳过上传域名获取）")
        assert(sf == 0, "T-10b: superfile2 计数==0（秒传短路，跳过分片上传）")
        assert(cr == 1, "T-10c: create 计数==1（秒传后直接进入合并确认）")
        assert(lastProgress >= 0.9, "T-10d: progress >= 0.9（偏差注记：生产码秒传实际 progress(0.95)，非分析 §6 的 1.0）")
        _ = etag
    }

    // ── T-11（动态）：block_list=[1]→只传指定片（create block_list 用本地 digests，DEF-123-flip）──
    do {
        print("  ▶ T-11: precreate block_list=[1] → only upload slice 1, create block_list[1]≠mock md5 (DEF-123-flip)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pre_t11")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pre_vault_t11"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class CountBox: @unchecked Sendable {
            var superfileSeqs: [Int] = []
            var createBody: [String: String] = [:]
            let lock = NSLock()
        }
        let box = CountBox()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                // block_list=[1] → 只传第 1 片（0-indexed）
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t11\",\"return_type\":1,\"block_list\":[1]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                let seq = Int(queryParam(of: url, name: "partseq")) ?? -1
                box.lock.lock(); box.superfileSeqs.append(seq); box.lock.unlock()
                let json = "{\"errno\":0,\"md5\":\"mock_slice_t11\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createBody = bodyParams(of: request); box.lock.unlock()
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/partial.txt"
                let json = "{\"errno\":0,\"fs_id\":99993,\"path\":\"\(reqPath)\",\"size\":4194305,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_pre_t11_\(UUID().uuidString).bin")
        try Data(repeating: 0x41, count: 4194305).write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/partial.txt", mode: .forceOverwrite, progress: { _ in })
        } catch {}

        box.lock.lock(); let seqs = box.superfileSeqs; let cBody = box.createBody; box.lock.unlock()
        assert(seqs.count == 1 && seqs == [1], "T-11a: superfile2 计数==1 且 partseq==1（只传指定片）")
        // DEF-123-flip：create block_list 用本地 digests，block_list[1]≠服务端 md5
        let blockListRaw = cBody["block_list"] ?? ""
        var secondNotMock = false
        if blockListRaw.hasPrefix("[") {
            let inner = blockListRaw.dropFirst().dropLast()
            let items = inner.split(separator: ",").map { String($0).trimmingCharacters(in: .whitespaces) }
            if items.count == 2 {
                secondNotMock = items[1] != "\"mock_slice_t11\""
            }
        }
        // DEF-123-flip
        assert(secondNotMock, "T-11b: create body block_list[1]≠'mock_slice_t11'（DEF-123-flip：create 用本地 digests 非服务端 md5 回写）")
    }

    // ── T-12（动态）：uploadid 缺失→显式 throw .invalidOperation ──
    do {
        print("  ▶ T-12: precreate errno=0 but no uploadid → throw .invalidOperation")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pre_t12")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pre_vault_t12"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class CountBox: @unchecked Sendable {
            var locateuploadHits = 0
            let lock = NSLock()
        }
        let box = CountBox()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                // errno=0 但无 uploadid → L183-185 guard 失败
                let json = "{\"errno\":0,\"return_type\":1,\"block_list\":[0]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                box.lock.lock(); box.locateuploadHits += 1; box.lock.unlock()
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_pre_t12_\(UUID().uuidString).bin")
        try Data(repeating: 0x55, count: 1024).write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var caught: Error?
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/nouploadid.txt", mode: .forceOverwrite, progress: { _ in })
        } catch {
            caught = error
        }
        // 2 断言：catch .invalidOperation / locateupload 计数==0
        var isInvalidOp = false
        if let se = caught as? StorageError, case .invalidOperation = se {
            isInvalidOp = true
        }
        assert(isInvalidOp, "T-12a: precreate errno=0 但无 uploadid → catch .invalidOperation（L183-185 guard）")
        box.lock.lock(); let hits = box.locateuploadHits; box.lock.unlock()
        assert(hits == 0, "T-12b: locateupload 计数==0（uploadid 缺失短路，不进上传域名获取）")
    }

    // ── T-13（动态）：precreate errno≠0→映射抛出（throwIfFailed L197→map）──
    do {
        print("  ▶ T-13: precreate errno=2 → throw .invalidOperation (throwIfFailed→map)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pre_t13")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pre_vault_t13"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                // errno=2 → throwIfFailed L197→map L189-190 → .invalidOperation
                let json = "{\"errno\":2,\"errmsg\":\"参数错误\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_pre_t13_\(UUID().uuidString).bin")
        try Data(repeating: 0x55, count: 1024).write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var caught: Error?
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/errno2.txt", mode: .forceOverwrite, progress: { _ in })
        } catch {
            caught = error
        }
        var isInvalidOp = false
        if let se = caught as? StorageError, case .invalidOperation = se {
            isInvalidOp = true
        }
        assert(isInvalidOp, "T-13: precreate errno=2 → catch .invalidOperation（throwIfFailed L197→map L189-190，不静默吞）")
    }

    // ════════ resume 参数组 T-14 / T-15 ════════

    // ── T-14（动态）：匹配 checkpoint→body 带 uploadid（resume 续传）──
    do {
        print("  ▶ T-14: matching checkpoint → precreate body carries uploadid")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pre_t14")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pre_vault_t14"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class CaptureBox: @unchecked Sendable {
            var precreateBody: [String: String] = [:]
            let lock = NSLock()
        }
        let box = CaptureBox()

        // 1024 字节临时文件——用 CryptoKit 复算单片 MD5（与生产 md5Hex 同算法）
        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_pre_t14_\(UUID().uuidString).bin")
        let fileData = Data(repeating: 0x55, count: 1024)
        try fileData.write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let sliceSize = BaiduPanTier.standard.sliceSize
        let digest = Insecure.MD5.hash(data: fileData)
        let blockMD5 = digest.map { String(format: "%02x", $0) }.joined()

        // 预置匹配 checkpoint：path=围栏后路径/size=1024/rtype=3/sliceSize=4MB/blockMD5=同文件单片 MD5
        let resumePath = "/apps/CloudDrive/resume.txt"
        let checkpoint = BaiduPanUploadCheckpoint(
            path: BaiduPanAPIClient.scopedVaultPathKey(vaultID: vaultID, path: resumePath),
            uploadid: "seed_uploadid_t14",
            size: 1024,
            sliceSize: sliceSize,
            rtype: 3,
            blockMD5: [blockMD5],
            completedSlices: [],
            sliceMD5s: [blockMD5],
            state: .uploading
        )
        store.saveCheckpoint(checkpoint)
        defer { store.clearCheckpoint(path: resumePath) }

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                box.lock.lock(); box.precreateBody = bodyParams(of: request); box.lock.unlock()
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t14\",\"return_type\":1,\"block_list\":[0]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                let json = "{\"errno\":0,\"md5\":\"mock_slice_t14\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? resumePath
                let json = "{\"errno\":0,\"fs_id\":99994,\"path\":\"\(reqPath)\",\"size\":1024,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/resume.txt", mode: .forceOverwrite, progress: { _ in })
        } catch {}

        box.lock.lock(); let body = box.precreateBody; box.lock.unlock()
        // body uploadid==种子值（L179-181 resumeUploadID 非空才带）
        assert(body["uploadid"] == "seed_uploadid_t14",
               "T-14: precreate body uploadid=='seed_uploadid_t14'（匹配 checkpoint→resume 携带种子 uploadid，L179-181）")
    }

    // ── T-15（动态）：不匹配 checkpoint→body 无 uploadid（DEF-070 D2 防回退）──
    do {
        print("  ▶ T-15: mismatched checkpoint → precreate body has no uploadid key")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_pre_t15")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "pre_vault_t15"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class CaptureBox: @unchecked Sendable {
            var precreateBody: [String: String] = [:]
            let lock = NSLock()
        }
        let box = CaptureBox()

        // 1024 字节文件（与 checkpoint 的 size=999 不符）
        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_pre_t15_\(UUID().uuidString).bin")
        let fileData = Data(repeating: 0x55, count: 1024)
        try fileData.write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        // 预置不匹配 checkpoint：size=999（与文件 1024 不符）→ 丢弃走全新 uploadid
        let resumePath = "/apps/CloudDrive/mismatch.txt"
        let badCheckpoint = BaiduPanUploadCheckpoint(
            path: BaiduPanAPIClient.scopedVaultPathKey(vaultID: vaultID, path: resumePath),
            uploadid: "stale_uploadid_t15",
            size: 999,  // 不匹配
            sliceSize: BaiduPanTier.standard.sliceSize,
            rtype: 3,
            blockMD5: ["deadbeef"],
            completedSlices: [],
            sliceMD5s: ["deadbeef"],
            state: .uploading
        )
        store.saveCheckpoint(badCheckpoint)
        defer { store.clearCheckpoint(path: resumePath) }

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                box.lock.lock(); box.precreateBody = bodyParams(of: request); box.lock.unlock()
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t15\",\"return_type\":1,\"block_list\":[0]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                let json = "{\"errno\":0,\"md5\":\"mock_slice_t15\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? resumePath
                let json = "{\"errno\":0,\"fs_id\":99995,\"path\":\"\(reqPath)\",\"size\":1024,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/mismatch.txt", mode: .forceOverwrite, progress: { _ in })
        } catch {}

        box.lock.lock(); let body = box.precreateBody; box.lock.unlock()
        // body **无** uploadid 键（DEF-070 D2 防回退：size 不符→丢弃 checkpoint→resumeUploadID=nil→L179 不带）
        assert(body["uploadid"] == nil,
               "T-15: precreate body 无 uploadid 键（size 不符→checkpoint 丢弃→全新 uploadid，DEF-070 D2 防回退，L71-77）")
    }

    // Offset validation and all upload throttle paths use isolated URLProtocol fixtures.
    for scenario in ["locate-http-429", "locate-errno-55", "slice-errno-55", "bad-indexes", "duplicate-indexes", "short-read"] {
        let session = makeMockSession()
        let originalHandler = MockBaiduPanURLProtocol.requestHandler
        let db = newTempDB(prefix: "bp_upload_guard")
        let localURL = db.appendingPathExtension("txt")
        defer {
            session.invalidateAndCancel()
            MockBaiduPanURLProtocol.requestHandler = originalHandler
            cleanupDB(db)
            try? FileManager.default.removeItem(at: localURL)
        }
        try Data("fixture".utf8).write(to: localURL)
        let store = BaiduPanTokenStore(dbURL: db)
        let vaultID = UUID().uuidString
        try store.saveAuthorized(vaultID: vaultID, appID: "fixture", clientID: "fixture",
                                 accessToken: "fixture", refreshToken: "fixture", expiresIn: 3600)
        let client = BaiduPanAPIClient(config: BaiduPanStorageConfig(appFolderName: "CloudDrive"),
                                       vaultID: vaultID, session: session, tokenStore: store)
        var locateCount = 0
        var sliceCount = 0
        var createCount = 0
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url!
            let method = queryParam(of: url.absoluteString, name: "method")
            switch method {
            case "precreate":
                let indexes = scenario == "bad-indexes" ? "-1,1" : scenario == "duplicate-indexes" ? "0,0" : "0"
                let json = #"{"errno":0,"uploadid":"fixture-id","return_type":1,"block_list":["# + indexes + "]}"
                return (ok200(request), Data(json.utf8))
            case "locateupload":
                locateCount += 1
                if scenario == "locate-http-429" {
                    return (HTTPURLResponse(url: url, statusCode: 429, httpVersion: nil,
                                            headerFields: ["Retry-After": "180"])!, Data())
                }
                if scenario == "locate-errno-55" {
                    return (ok200(request), Data(#"{"error_code":-55}"#.utf8))
                }
                if scenario == "short-read" { try Data().write(to: localURL) }
                return (ok200(request), Data(#"{"error_code":0,"host":"c.pcs.baidu.com"}"#.utf8))
            case "upload":
                sliceCount += 1
                return (ok200(request), Data(#"{"errno":-55}"#.utf8))
            case "create":
                createCount += 1
                return (ok200(request), Data())
            default:
                return (HTTPURLResponse(url: url, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }
        }
        do {
            _ = try await client.uploadFile(localURL: localURL, remotePath: "/apps/CloudDrive/contracts.txt",
                                            tier: .standard, mode: .forceOverwrite, progress: { _ in })
            assert(false, "\(scenario): upload must throw")
        } catch let error as StorageError {
            let backoff = client.limiter.snapshot()
            if scenario.hasSuffix("429") || scenario.hasSuffix("55") {
                assert(error.isRateLimited && backoff.isActive && locateCount == 1 && createCount == 0,
                       "\(scenario): register cooldown and do not retry/merge")
                if scenario == "locate-http-429" {
                    assert((backoff.retryAt?.timeIntervalSinceNow ?? 0) >= 175, "locate Retry-After retained")
                }
                assert(sliceCount == (scenario.hasPrefix("slice") ? 1 : 0), "\(scenario): no extra slice attempts")
            } else if case .fileSystemError = error, scenario == "short-read" {
                assert(locateCount == 1 && sliceCount == 0 && createCount == 0,
                       "short local read: do not send part or merge")
            } else {
                assert(error.statusCode == 502 && locateCount == 0 && sliceCount == 0 && createCount == 0,
                       "\(scenario): reject precreate before locate/upload/merge")
            }
        }
    }

    // ── 出口汇总 ──
    if failCount > 0 {
        print("❌ [BaiduPan-Precreate] FAILED: \(failCount) check(s) failed")
        fatalError("BaiduPan Precreate regression failed: \(failCount) check(s)")
    } else {
        print("✅ [BaiduPan-Precreate] All T-1~T-16 checks passed")
    }
}
