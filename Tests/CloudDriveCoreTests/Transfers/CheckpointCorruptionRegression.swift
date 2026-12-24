//
//  CheckpointCorruptionRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-125 回归测试：loadCheckpoint 四字段守卫（size/rtype/sliceSize/blockMD5）
//
//  被测守卫：Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient+Upload.swift:120-146
//  - loadCheckpoint 命中后逐字段比对 cp.size/cp.rtype/cp.sliceSize/cp.blockMD5 与当前 fileSize/rtype/sliceSize/digests
//  - 任一不一致 → Logger.warning + existing=nil → precreate 收 resumeUploadID=nil
//  - 可观测契约：precreate body 无 uploadid 字段（L240-242 `if let resumeUploadID, !resumeUploadID.isEmpty { body["uploadid"] = resumeUploadID }`）
//
//  测试矩阵：
//  - T-1（静态锚）：Upload.swift 源码含四字段守卫 + resumeUploadID 管道
//  - T-2~T-5：saveCheckpoint 注入仅单字段错（blockMD5/size/sliceSize/rtype 依序），其余三字段正确
//    → loadCheckpoint 命中非 nil → 守卫丢弃 → uploadFile → 断言 precreate body 无 uploadid
//  - T-6（阳性对照防恒真）：首次上传 superfile2 seq=1 返 500 中断留合法 checkpoint → 二次上传 precreate body 含 uploadid
//
//  夹具复用（同 BaiduPanResumeRetryRegression.swift 先例）：
//  - MockBaiduPanURLProtocol（BaiduPanRegression.swift L24，internal 跨文件可见）
//  - makeMockSession() 本地 private 副本（教训 #86）
//  - CheckpointCorruptionBox：捕获箱（precreate 计数/body、superfile2 seqs、create 计数）
//  - 稀疏文件：APFS truncate（零内容写入，mock 不校验内容）
//

import Foundation
import CloudDriveContracts
@testable import CloudDriveStorage

private struct CheckpointCorruptionTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本（教训 #86：BaiduPanRegression L78 private 文件私有不可跨文件）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - 请求解析小工具（同 ResumeRetry 先例，文件私有）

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

// MARK: - 捕获箱（final class @unchecked Sendable + NSLock）

final class CheckpointCorruptionBox: @unchecked Sendable {
    var precreateCount = 0
    var precreateRequestBodies: [[String: String]] = []   // 每次 precreate 请求 body 参数
    var superfileSeqs: [Int] = []
    var createCount = 0
    let lock = NSLock()
}

// MARK: - DEF-125 Checkpoint Corruption Regression Suite

public func runCheckpointCorruptionRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running Checkpoint Corruption Regressions (DEF-125)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    BaiduPanTokenStore.clearInMemoryTokens()

    var failCount = 0
    var checks = 0
    func assert(_ condition: Bool, _ name: String) {
        checks += 1
        if condition {
            print("  ✅ [CheckpointCorruption] PASSED: \(name)")
        } else {
            print("  ❌ [FAIL] [CheckpointCorruption] FAILED: \(name)")
            failCount += 1
        }
    }

    // ── 定稿常量 ──
    // .standard 档 sliceSize=4MB；fileSize=8388609 (2*4MB+1) → sliceCount=2
    // rtype=3（forceOverwrite）；blockMD5s 为 4MB 零片+末片实测值（mock 不校验内容，稀疏文件全零）
    let fileSize: Int64 = 8388609
    let sliceSize: Int64 = 4194304
    let rtype: Int = 3
    let correctBlockMD5s = ["b5cfa9d6c8febd618f91ac2843d50a1c", "93b885adfe0da089cdf634904fd59f71"]

    // ── 夹具小工具 ──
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
    /// APFS 稀疏文件（truncate 至逻辑大小，零内容写入——mock 不校验内容）。
    func makeSparseFile(prefix: String, size: Int64) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString).bin")
        FileManager.default.createFile(atPath: url.path, contents: Data())
        if let handle = try? FileHandle(forWritingTo: url) {
            try? handle.truncate(atOffset: UInt64(size))
            try? handle.close()
        }
        return url
    }

    /// 注入 checkpoint：默认四字段全正确，调用方可覆盖单个字段为错误值以触发守卫丢弃。
    func injectCheckpoint(
        vaultID: String,
        store: BaiduPanTokenStore,
        fencedPath: String,
        size: Int64 = fileSize,
        slice: Int64 = sliceSize,
        rt: Int = rtype,
        blockMD5: [String] = correctBlockMD5s
    ) {
        let cp = BaiduPanUploadCheckpoint(
            path: BaiduPanAPIClient.scopedVaultPathKey(vaultID: vaultID, path: fencedPath),
            uploadid: "up_CORRUPT",
            size: size,
            sliceSize: slice,
            rtype: rt,
            blockMD5: blockMD5,
            completedSlices: [0],
            sliceMD5s: correctBlockMD5s,
            state: .uploading
        )
        store.saveCheckpoint(cp)
    }

    /// 全成功 mock handler（precreate/locateupload/superfile2/create 均返 200），用于 T-2~T-5 丢弃后端到端完成。
    func makeSuccessHandler(box: CheckpointCorruptionBox, fencedPath: String) -> ((URLRequest) throws -> (HTTPURLResponse, Data)) {
        return { request in
            let url = request.url?.absoluteString ?? ""
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.contains("method=precreate") {
                box.lock.lock(); box.precreateCount += 1
                box.precreateRequestBodies.append(bodyParams(of: request)); box.lock.unlock()
                return (ok, "{\"errno\":0,\"uploadid\":\"up_FRESH\",\"return_type\":1,\"block_list\":[0,1]}".data(using: .utf8)!)
            }
            if url.contains("method=locateupload") {
                return (ok, "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!)
            }
            if url.contains("superfile2") {
                let seq = Int(queryParam(of: url, name: "partseq")) ?? -1
                box.lock.lock(); box.superfileSeqs.append(seq); box.lock.unlock()
                return (ok, "{\"errno\":0,\"md5\":\"md5_s\(seq)\"}".data(using: .utf8)!)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createCount += 1; box.lock.unlock()
                return (ok, "{\"errno\":0,\"fs_id\":99001,\"path\":\"\(fencedPath)\",\"size\":\(fileSize),\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
    }

    // 源码路径解析（参照 ResumeRetry #file 先例）
    let testsDir = "Tests/CloudDriveCoreTests/Transfers/CheckpointCorruptionRegression.swift"
    let uploadPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient+Upload.swift")

    // ════════ T-1（静态锚）：四字段守卫 + resumeUploadID 管道 ════════

    do {
        print("  ▶ T-1: static grep — four-field guard + resumeUploadID pipeline")
        let src = (try? String(contentsOfFile: uploadPath, encoding: .utf8)) ?? ""
        assert(src.contains("cp.size == fileSize"), "T-1a: 守卫含 cp.size == fileSize（size 校验）")
        assert(src.contains("cp.rtype == rtype"), "T-1b: 守卫含 cp.rtype == rtype（rtype 校验）")
        assert(src.contains("cp.sliceSize == sliceSize"), "T-1c: 守卫含 cp.sliceSize == sliceSize（sliceSize 校验）")
        assert(src.contains("cp.blockMD5 == digests"), "T-1d: 守卫含 cp.blockMD5 == digests（blockMD5 校验）")
        assert(src.contains("Logger.shared.warning"), "T-1e: 守卫含 Logger.warning（不一致时告警）")
        assert(src.contains("if let resumeUploadID, !resumeUploadID.isEmpty"), "T-1f: precreate 含 resumeUploadID 空值守卫（管道入口）")
        assert(src.contains("body[\"uploadid\"] = resumeUploadID"), "T-1g: precreate body 写入 uploadid 字段（管道出口）")
        assert(src.contains("resumeUploadID: existing?.uploadid"), "T-1h: uploadFileOnce 传递 existing?.uploadid 为 resumeUploadID")
    }

    // ════════ T-2：blockMD5 不一致 → 守卫丢弃 → precreate body 无 uploadid ════════

    do {
        print("  ▶ T-2: blockMD5 mismatch — checkpoint discarded, precreate body has no uploadid")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "cc_t2")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "cc_t2_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        let box = CheckpointCorruptionBox()
        let file = makeSparseFile(prefix: "t2", size: fileSize)
        defer { try? FileManager.default.removeItem(at: file) }

        let fencedPath = "/apps/CloudDrive/cc_t2.bin"
        // 注入 blockMD5 错误（其余 size/sliceSize/rtype 正确）
        injectCheckpoint(vaultID: vaultID, store: store, fencedPath: fencedPath,
                         blockMD5: ["deadbeefdeadbeefdeadbeefdeadbeef", "cafebabecafebabecafebabecafebabe"])
        MockBaiduPanURLProtocol.requestHandler = makeSuccessHandler(box: box, fencedPath: fencedPath)

        var etag: String? = nil
        do { etag = try await client.uploadFile(localURL: file, to: "/cc_t2.bin", mode: .forceOverwrite, progress: { _ in }) } catch {}

        box.lock.lock(); let precreateBody = box.precreateRequestBodies.first ?? [:]; box.lock.unlock()
        assert(precreateBody["uploadid"] == nil, "T-2a: precreate body 无 uploadid（blockMD5 不一致→守卫丢弃→resumeUploadID=nil）")
        assert(box.precreateCount == 1, "T-2b: precreate 调用==1（仅一次 precreate，无降档无重试）")
        assert(etag?.hasPrefix("\"bp-") == true, "T-2c: 丢弃后端到端完成返回 bp- ETag")
        assert(box.createCount == 1, "T-2d: create 调用==1（全量上传成功合并）")
    }

    // ════════ T-3：size 不一致 → 守卫丢弃 → precreate body 无 uploadid ════════

    do {
        print("  ▶ T-3: size mismatch — checkpoint discarded, precreate body has no uploadid")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "cc_t3")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "cc_t3_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        let box = CheckpointCorruptionBox()
        let file = makeSparseFile(prefix: "t3", size: fileSize)
        defer { try? FileManager.default.removeItem(at: file) }

        let fencedPath = "/apps/CloudDrive/cc_t3.bin"
        // 注入 size 错误（其余 rtype/sliceSize/blockMD5 正确）
        injectCheckpoint(vaultID: vaultID, store: store, fencedPath: fencedPath, size: 999999)
        MockBaiduPanURLProtocol.requestHandler = makeSuccessHandler(box: box, fencedPath: fencedPath)

        var etag: String? = nil
        do { etag = try await client.uploadFile(localURL: file, to: "/cc_t3.bin", mode: .forceOverwrite, progress: { _ in }) } catch {}

        box.lock.lock(); let precreateBody = box.precreateRequestBodies.first ?? [:]; box.lock.unlock()
        assert(precreateBody["uploadid"] == nil, "T-3a: precreate body 无 uploadid（size 不一致→守卫丢弃→resumeUploadID=nil）")
        assert(box.precreateCount == 1, "T-3b: precreate 调用==1")
        assert(etag?.hasPrefix("\"bp-") == true, "T-3c: 丢弃后端到端完成返回 bp- ETag")
        assert(box.createCount == 1, "T-3d: create 调用==1")
    }

    // ════════ T-4：sliceSize 不一致 → 守卫丢弃 → precreate body 无 uploadid ════════

    do {
        print("  ▶ T-4: sliceSize mismatch — checkpoint discarded, precreate body has no uploadid")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "cc_t4")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "cc_t4_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        let box = CheckpointCorruptionBox()
        let file = makeSparseFile(prefix: "t4", size: fileSize)
        defer { try? FileManager.default.removeItem(at: file) }

        let fencedPath = "/apps/CloudDrive/cc_t4.bin"
        // 注入 sliceSize 错误（其余 size/rtype/blockMD5 正确）
        injectCheckpoint(vaultID: vaultID, store: store, fencedPath: fencedPath, slice: 999999)
        MockBaiduPanURLProtocol.requestHandler = makeSuccessHandler(box: box, fencedPath: fencedPath)

        var etag: String? = nil
        do { etag = try await client.uploadFile(localURL: file, to: "/cc_t4.bin", mode: .forceOverwrite, progress: { _ in }) } catch {}

        box.lock.lock(); let precreateBody = box.precreateRequestBodies.first ?? [:]; box.lock.unlock()
        assert(precreateBody["uploadid"] == nil, "T-4a: precreate body 无 uploadid（sliceSize 不一致→守卫丢弃→resumeUploadID=nil）")
        assert(box.precreateCount == 1, "T-4b: precreate 调用==1")
        assert(etag?.hasPrefix("\"bp-") == true, "T-4c: 丢弃后端到端完成返回 bp- ETag")
        assert(box.createCount == 1, "T-4d: create 调用==1")
    }

    // ════════ T-5：rtype 不一致 → 守卫丢弃 → precreate body 无 uploadid ════════

    do {
        print("  ▶ T-5: rtype mismatch — checkpoint discarded, precreate body has no uploadid")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "cc_t5")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "cc_t5_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        let box = CheckpointCorruptionBox()
        let file = makeSparseFile(prefix: "t5", size: fileSize)
        defer { try? FileManager.default.removeItem(at: file) }

        let fencedPath = "/apps/CloudDrive/cc_t5.bin"
        // 注入 rtype 错误（其余 size/sliceSize/blockMD5 正确；forceOverwrite→rtype=3，注入 rtype=2）
        injectCheckpoint(vaultID: vaultID, store: store, fencedPath: fencedPath, rt: 2)
        MockBaiduPanURLProtocol.requestHandler = makeSuccessHandler(box: box, fencedPath: fencedPath)

        var etag: String? = nil
        do { etag = try await client.uploadFile(localURL: file, to: "/cc_t5.bin", mode: .forceOverwrite, progress: { _ in }) } catch {}

        box.lock.lock(); let precreateBody = box.precreateRequestBodies.first ?? [:]; box.lock.unlock()
        assert(precreateBody["uploadid"] == nil, "T-5a: precreate body 无 uploadid（rtype 不一致→守卫丢弃→resumeUploadID=nil）")
        assert(box.precreateCount == 1, "T-5b: precreate 调用==1")
        assert(etag?.hasPrefix("\"bp-") == true, "T-5c: 丢弃后端到端完成返回 bp- ETag")
        assert(box.createCount == 1, "T-5d: create 调用==1")
    }

    // ════════ T-6（阳性对照防恒真）：合法 checkpoint → precreate body 含 uploadid ════════

    do {
        print("  ▶ T-6: positive control — valid checkpoint reused, precreate body contains uploadid")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "cc_t6")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "cc_t6_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        let box = CheckpointCorruptionBox()
        let file = makeSparseFile(prefix: "t6", size: fileSize)
        defer { try? FileManager.default.removeItem(at: file) }

        let fencedPath = "/apps/CloudDrive/cc_t6.bin"
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.contains("method=precreate") {
                box.lock.lock(); box.precreateCount += 1; let n = box.precreateCount
                box.precreateRequestBodies.append(bodyParams(of: request)); box.lock.unlock()
                // 两次 precreate 均返 uploadid="up_T6"，block_list=[0,1]
                _ = n
                return (ok, "{\"errno\":0,\"uploadid\":\"up_T6\",\"return_type\":1,\"block_list\":[0,1]}".data(using: .utf8)!)
            }
            if url.contains("method=locateupload") {
                return (ok, "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!)
            }
            if url.contains("superfile2") {
                let seq = Int(queryParam(of: url, name: "partseq")) ?? -1
                box.lock.lock(); box.superfileSeqs.append(seq); let pc = box.precreateCount; box.lock.unlock()
                // 首次上传（pc==1）seq=1 返 500 中断 → 留合法 checkpoint
                if pc == 1 && seq == 1 {
                    return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
                }
                return (ok, "{\"errno\":0,\"md5\":\"md5_s\(seq)\"}".data(using: .utf8)!)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createCount += 1; box.lock.unlock()
                return (ok, "{\"errno\":0,\"fs_id\":99006,\"path\":\"\(fencedPath)\",\"size\":\(fileSize),\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        // 首次 uploadFile：seq=1 HTTP 500 → throw（留合法 checkpoint）
        do {
            _ = try await client.uploadFile(localURL: file, to: "/cc_t6.bin", mode: .forceOverwrite, progress: { _ in })
            print("  ⚠️ [CheckpointCorruption] T-6 WARNING: 首次 uploadFile 未按预期 throw")
        } catch {}

        // 二次 uploadFile：checkpoint 校验通过 → resumeUploadID="up_T6" → precreate body 含 uploadid
        var etag: String? = nil
        do { etag = try await client.uploadFile(localURL: file, to: "/cc_t6.bin", mode: .forceOverwrite, progress: { _ in }) } catch {}

        box.lock.lock()
        let secondBody = box.precreateRequestBodies.count >= 2 ? box.precreateRequestBodies[1] : [:]
        let secondSuperfileCount = box.superfileSeqs.count > 0 ? box.superfileSeqs.count : 0
        box.lock.unlock()

        assert(secondBody["uploadid"] != nil, "T-6a: 二次 precreate body 含 uploadid 字段（checkpoint 校验通过复用）")
        assert(secondBody["uploadid"] == "up_T6", "T-6b: uploadid 值==up_T6（首次 precreate 返回的 uploadid）")
        assert(etag?.hasPrefix("\"bp-") == true, "T-6c: 二次上传成功返回 bp- ETag")
        assert(box.createCount == 1, "T-6d: create 调用==1（仅二次成功合并）")
        assert(secondSuperfileCount >= 2, "T-6e: superfile2 调用数>=2（首次 seq=0+1，二次 seq=0+1 全量重传）")
    }

    // ════════ 收尾 ════════
    BaiduPanTokenStore.clearInMemoryTokens()
    print("  Checkpoint Corruption Regressions: \(checks) checks PASSED\(failCount == 0 ? "" : ", \(failCount) FAILED")")
    if failCount > 0 {
        fatalError("Checkpoint Corruption Regressions failed: \(failCount) assertion(s) failed")
    }
}
