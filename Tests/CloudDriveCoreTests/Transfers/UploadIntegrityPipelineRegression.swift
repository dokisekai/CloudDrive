//
//  UploadIntegrityPipelineRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-123「BaiduPan 上传完整性聚合」回归测试套件（**未注册**——runUploadIntegrityPipelineRegressionTests
//  不进 main.swift，待协调翻转既有 DEF-123 只读锚定后再注册）。
//
//  锁定 DEF-123 三项修复的修复后正确行为：
//  - ①D3：上传域名 60s 过期——分片遇 HTTP 4xx 重新 locateUpload 取新域名重试该片一次（T-2 动态）。
//  - ②D4：create block_list 用本地 digests（与 precreate 逐字一致），不再以 superfile2 返回 md5 替换（T-1 动态 + S 静态）。
//  - ③  ：进度按各分片实际长度（sliceLength）累计，单调非递减（T-3 动态）。
//
//  注：既有注册套件 BaiduPanPrecreateRegression T-11b / BaiduPanSliceLoopRegression T-2b·T-9 /
//  BaiduPanIntegrityRegression T-1b·T-1c·T-4a·T-4b 为 DEF-123 D4「只读锚定（在池不修）」——
//  断言的是修复前 resultMD5s 回写行为，D4 落地后需协调翻转（见 impl 汇报），本套件断言修复后正确态。
//
//  夹具复用（AD-76 R-2A / AD-92 R-f 先例，同 target internal 直接引用，零新增基建）：
//  - MockBaiduPanURLProtocol（BaiduPanRegression.swift L24，internal 跨文件可见）
//  - makeMockSession() 本地 private 副本（教训 #86：原同名助手 private 文件私有不可跨文件）
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
import CloudDriveStorage
import CloudDrivePersistence

private struct UploadIntegrityFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：makeMockSession 为 BaiduPanRegression.swift 同名助手 private 文件私有、跨文件不可见
//（教训 #86：存在≠可见，套件内补本地副本，同 Precreate/SliceLoop/Integrity 先例）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - 请求解析小工具（同 Precreate/SliceLoop/Integrity 先例，文件私有）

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

/// 解析 block_list JSON 数组字符串（form-urlencoded body 参数值解码后）为 [String]。
private func parseBlockListParam(_ raw: String) -> [String] {
    guard let data = raw.data(using: .utf8),
          let arr = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
    return arr
}

// MARK: - DEF-123 Upload Integrity Pipeline Regression Suite（未注册）

public func runUploadIntegrityPipelineRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running Upload Integrity Pipeline Regressions (DEF-123)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    BaiduPanTokenStore.clearInMemoryTokens()

    var failCount = 0
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [UploadIntegrity] PASSED: \(name)")
        } else {
            print("  ❌ [FAIL] [UploadIntegrity] FAILED: \(name)")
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

    /// 构造 standard 档 3 片临时文件（=3*4MB=12582912B，恰 3 片循环，sliceCount=3）。
    /// APFS 稀疏 truncate（零内容写入）——sliceMD5s 读零字节算 MD5，mock 同样收到零字节分片。
    func makeThreeSliceFile(prefix: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString).bin")
        FileManager.default.createFile(atPath: url.path, contents: Data())
        if let handle = try? FileHandle(forWritingTo: url) {
            try? handle.truncate(atOffset: UInt64(3 * 4 * 1024 * 1024))
            try? handle.close()
        }
        return url
    }

    // 源码路径解析（参照 Precreate L108-109 / SliceLoop L174-178 的 #file 替换惯例）
    let testsDir = "Tests/CloudDriveCoreTests/Transfers/UploadIntegrityPipelineRegression.swift"
    let uploadPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient+Upload.swift")

    // ════════ 静态组 S-1 ~ S-4（DEF-123 修复后源码锚定，防回退）════════

    do {
        print("  ▶ S: static grep — DEF-123 post-fix source anchors")
        var s1NoWriteback = false
        var s2CreateDigests = false
        var s3VarHost = false
        var s3Relocate = false
        var s4ProgressAccum = false
        if let src = try? String(contentsOfFile: uploadPath, encoding: .utf8) {
            // ②D4：resultMD5s 回写已移除（源码不再含赋值覆盖点）
            s1NoWriteback = !src.contains("resultMD5s[seq] = remoteMD5")
            // ②D4：create 用本地 digests（blockList: digests，非 resultMD5s）
            s2CreateDigests = src.contains("blockList: digests")
            // ①D3：host 改 var（支持循环内重 locate 后重试）
            s3VarHost = src.contains("var host = try await locateUpload(path: remotePath, uploadID: uploadid)")
            // ①D3：4xx 重 locate 守卫在场（hostStale 判定 + 重 locate）
            s3Relocate = src.contains("hostStale") && src.contains("guard hostStale else { throw sliceError }")
            // ③：进度按 sliceLength 累计（prefix reduce，非 (index+1)*sliceLength(seq)）
            s4ProgressAccum = src.contains("(0...index).reduce(0)")
        } else {
            assert(false, "S: 无法读取 BaiduPanAPIClient+Upload.swift 源码")
        }
        assert(s1NoWriteback, "S-1a: 源码不再含 'resultMD5s[seq] = remoteMD5'（②D4 回写已移除）")
        assert(s2CreateDigests, "S-1b: 源码含 'blockList: digests'（②D4 create 用本地 digests，逐字一致）")
        assert(s3VarHost, "S-2a: 源码含 'var host = try await locateUpload(...)'（①D3 host 可变支持重 locate）")
        assert(s3Relocate, "S-2b: 源码含 hostStale 守卫 + 'guard hostStale else { throw sliceError }'（①D3 4xx 重 locate）")
        assert(s4ProgressAccum, "S-3: 源码含 '(0...index).reduce(0)'（③ 进度按 sliceLength 累计）")
    }

    // ════════ 动态组 T-1（②D4：create block_list==precreate block_list 本地 digests）════════

    // T-1：3 片上传，superfile2 返回与本地 digests 不同的固定 md5（md5_s0/s1/s2），
    //      断言 create block_list==precreate block_list（本地 digests，逐字一致）且 != 服务端 md5 序列。
    do {
        print("  ▶ T-1: create block_list == precreate block_list (local digests, ②D4 byte-identity)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_ui_t1")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "ui_vault_t1"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class T1Box: @unchecked Sendable {
            var precreateBlockList: [String] = []
            var createBlockList: [String] = []
            var superfileSeqs: [Int] = []
            let lock = NSLock()
        }
        let box = T1Box()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                let p = bodyParams(of: request)
                box.lock.lock(); box.precreateBlockList = parseBlockListParam(p["block_list"] ?? "[]"); box.lock.unlock()
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_ui\",\"return_type\":1,\"block_list\":[0,1,2]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                let seq = Int(queryParam(of: url, name: "partseq")) ?? -1
                box.lock.lock(); box.superfileSeqs.append(seq); box.lock.unlock()
                // 返回固定 md5（≠本地真实 MD5，证 create block_list 用本地 digests 非服务端 md5）
                let json = "{\"errno\":0,\"md5\":\"md5_s\(seq)\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                let p = bodyParams(of: request)
                box.lock.lock(); box.createBlockList = parseBlockListParam(p["block_list"] ?? "[]"); box.lock.unlock()
                let reqPath = p["path"] ?? "/apps/CloudDrive/ui_t1.txt"
                let json = "{\"errno\":0,\"fs_id\":80001,\"path\":\"\(reqPath)\",\"size\":12582912,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeThreeSliceFile(prefix: "test_ui_t1")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/ui_t1.txt", mode: .forceOverwrite, progress: { _ in })
        } catch {
            threw = true
        }

        box.lock.lock()
        let preBL = box.precreateBlockList
        let creBL = box.createBlockList
        let sfSeqs = box.superfileSeqs
        box.lock.unlock()

        let serverMD5s = ["md5_s0", "md5_s1", "md5_s2"]
        assert(!threw, "T-1a: 3 片全成功不 throw（前置条件）")
        assert(sfSeqs == [0, 1, 2], "T-1b: superfile2 partseq 序列==[0,1,2]（3 片均上传）")
        assert(preBL.count == 3, "T-1c: precreate block_list 含 3 元素（本地 digests）")
        assert(creBL == preBL, "T-1d: create block_list==precreate block_list（②D4 本地 digests 逐字一致，实际 pre=\(preBL) cre=\(creBL)）")
        assert(creBL != serverMD5s, "T-1e: create block_list≠服务端 md5 序列（②D4 不再用 remoteMD5 替换）")
    }

    // ════════ 动态组 T-2（①D3：分片 4xx 重新 locateUpload 重试该片）════════

    // T-2：seq=1 首次返回 HTTP 404（域名失效）→ 重新 locateUpload（第 2 次）→ 重试 seq=1 返回 200 → 继续上传。
    //      断言 locateUpload 调用==2、seq=1 superfile2 出现两次（首失败+重试）、最终不 throw、create==1。
    do {
        print("  ▶ T-2: slice 4xx → re-locate host + retry slice (①D3)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_ui_t2")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "ui_vault_t2"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class T2Box: @unchecked Sendable {
            var locateHits = 0
            var superfileSeqs: [Int] = []
            var seq1Attempts = 0
            var createHits = 0
            let lock = NSLock()
        }
        let box = T2Box()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_ui_t2\",\"return_type\":1,\"block_list\":[0,1,2]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                box.lock.lock(); box.locateHits += 1; box.lock.unlock()
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                let seq = Int(queryParam(of: url, name: "partseq")) ?? -1
                box.lock.lock(); box.superfileSeqs.append(seq); box.lock.unlock()
                if seq == 1 {
                    box.lock.lock(); box.seq1Attempts += 1; let att = box.seq1Attempts; box.lock.unlock()
                    if att == 1 {
                        // 首次 seq=1 → HTTP 404（域名失效特征）→ 触发 D3 重 locate + 重试
                        return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
                    }
                }
                let json = "{\"errno\":0,\"md5\":\"md5_t2_s\(seq)\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createHits += 1; box.lock.unlock()
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/ui_t2.txt"
                let json = "{\"errno\":0,\"fs_id\":80002,\"path\":\"\(reqPath)\",\"size\":12582912,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeThreeSliceFile(prefix: "test_ui_t2")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/ui_t2.txt", mode: .forceOverwrite, progress: { _ in })
        } catch {
            threw = true
        }

        box.lock.lock()
        let loc = box.locateHits
        let sfSeqs = box.superfileSeqs
        let seq1Att = box.seq1Attempts
        let cr = box.createHits
        box.lock.unlock()

        let seq1Count = sfSeqs.filter { $0 == 1 }.count
        assert(!threw, "T-2a: seq=1 首次 404 后重 locate 重试成功，最终不 throw（①D3）")
        assert(loc == 2, "T-2b: locateUpload 调用==2（首取 + 4xx 重 locate，实际 \(loc)）")
        assert(seq1Att == 2, "T-2c: seq=1 superfile2 尝试==2（首次 404 + 重试 200）")
        assert(seq1Count == 2, "T-2d: superfile2 seq=1 出现两次（首失败+重试，序列=\(sfSeqs)）")
        assert(cr == 1, "T-2e: create 调用==1（重试后合并确认）")
    }

    // ════════ 动态组 T-3（③：进度单调非递减 + cap 0.95 + final 1.0）════════

    do {
        print("  ▶ T-3: progress monotonic non-decreasing, cap 0.95, final 1.0 (③ sliceLength accumulation)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_ui_t3")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "ui_vault_t3"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class ProgressBox: @unchecked Sendable {
            var values: [Double] = []
            let lock = NSLock()
            func append(_ v: Double) { lock.lock(); values.append(v); lock.unlock() }
            func snapshot() -> [Double] { lock.lock(); let v = values; lock.unlock(); return v }
        }
        let pbox = ProgressBox()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_ui_t3\",\"return_type\":1,\"block_list\":[0,1,2]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                let seq = Int(queryParam(of: url, name: "partseq")) ?? -1
                let json = "{\"errno\":0,\"md5\":\"md5_t3_s\(seq)\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/ui_t3.txt"
                let json = "{\"errno\":0,\"fs_id\":80003,\"path\":\"\(reqPath)\",\"size\":12582912,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeThreeSliceFile(prefix: "test_ui_t3")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/ui_t3.txt", mode: .forceOverwrite, progress: { v in pbox.append(v) })
        } catch {
            threw = true
        }

        let values = pbox.snapshot()
        var monotonic = true
        for i in 1..<values.count {
            if values[i] < values[i - 1] { monotonic = false; break }
        }
        let loopValues = values.dropLast()
        let loopAllLE95 = loopValues.allSatisfy { $0 <= 0.95 + 1e-9 }
        assert(!threw, "T-3a: 3 片全成功不 throw（前置条件）")
        assert(values.count >= 4, "T-3b: progress 序列长度>=4（3 片各 1 次 + final 1.0）")
        assert(monotonic, "T-3c: progress 序列单调非递减（③ sliceLength 累计不回退，values=\(values)）")
        assert(loopAllLE95, "T-3d: 循环内 progress 值全部<=0.95（cap 0.95）")
        assert(values.last == 1.0, "T-3e: 最后一个 progress 值==1.0（final）")
    }

    // ── 出口汇总 ──
    if failCount > 0 {
        print("❌ [UploadIntegrity] FAILED: \(failCount) check(s) failed")
        fatalError("Upload Integrity Pipeline regression failed: \(failCount) check(s)")
    } else {
        print("✅ [UploadIntegrity] All checks passed")
    }
}
