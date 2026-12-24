//
//  BaiduPanIntegrityRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-A.2.3.4「完整性校验（MD5/fsid）」回归测试套件（AD-92：测试硬化，生产代码零改动 R-c）
//
//  锁定 BaiduPan 上传四段式 precreate→superfile2→create 全链的协议层 MD5/fsid 完整性语义（分析 §7 T-1~T-7）：
//  - AC-① 分片 MD5 一致：①a precreate block_list=本地 sliceMD5s（T-1 静态锚 + T-3 实体断言——mock 端动态
//    计算收到的分片二进制 MD5==precreate block_list 对应序位，G-3 核心缺口闭合）；①b create block_list=
//    superfile2 返回 md5 按 partseq 顺序回填（T-1 静态锚 + T-4 协议层回填链断言，负向对照≠本地 digests）。
//  - AC-② superfile2 返回 md5 校验（非内容 md5）：②a 已消费回填 resultMD5s（T-1 锚 resultMD5s[seq]=
//    remoteMD5）；②b create 返回 md5 不消费（T-2 静态负向 createFile 函数体不含 resp.md5 + T-7 动态负向
//    mock create 含 md5 字段→ETag 不含 md5 段/不含 md5 值子串，G-4 双重锁定）；②c MD5 语义分层钉死。
//  - AC-③ fsid→D-01 合成 ETag：③a fs_id 进 bp- ETag 三段精确（T-5）；③b fs_id nil→throw（T-6 静态+动态）。
//  - AC-④ 锚点 G-E.2：维持 ⬜（AD-31 字面口径，翻转需 A.2.3.5 全✅，本任务=第四叶）。
//
//  ★ MD5 语义分层钉死声明（核心交付物，防未来误用）：
//    协议层 MD5（本任务校验）：precreate block_list=本地 sliceMD5s（真实分片 MD5）；superfile2 返回 md5=
//    服务端云端哈希（回填 resultMD5s→create block_list）；create 返回 md5=服务端云端哈希（不消费，
//    §9 矛盾1 裁决：云端哈希不可信，绝不参与 ETag）。
//    内容层 MD5（明确排除）：本地 fileMD5/headMD5=秒传辅助参数，非内容校验依据。
//    合成 ETag（D-01）：bp-<fs_id>-<size>-<mtime>，乐观并发检测非内容校验，md5 绝不参与。
//
//  夹具（AD-92 R-f）：MockBaiduPanURLProtocol（internal 同 target，BaiduPanRegression L24）
//  + 本文件 private makeMockSession 副本（教训 #86）+ IntegrityCaptureBox（uploadedSliceMD5s 按序位
//  记录 superfile2 收到的分片二进制 MD5）+ extractMultipartChunk 辅助（≤15 行解析 multipart/form-data
//  file 字段二进制）+ md5Hex 复用 Upload.swift L373-376 static（@testable import CloudDriveStorage）。
//  键空间隔离（教训 #60）：每用例唯一 vaultID + 临时 db + defer 清理 db/wal/shm 三件套 + 临时文件 defer。
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
@testable import CloudDriveStorage
import CloudDrivePersistence

private struct IntegrityTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：makeMockSession 为 BaiduPanRegression.swift 同名助手 private 文件私有、跨文件不可见
//（教训 #86：存在≠可见，套件内补本地副本，同 CreateConfirm/MoveRename/SliceLoop 先例）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - 请求解析小工具（同 MoveRename L50-66 / CreateConfirm L46-62 先例，文件私有）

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

/// 解析 multipart/form-data body 提取 `file` 字段二进制（uploadSlice L264-274 构造格式）。
/// 格式：--<boundary>\r\nContent-Disposition: form-data; name="file"; ...\r\nContent-Type: ...\r\n\r\n<chunk>\r\n--<boundary>--\r\n
/// 用 Content-Type 头中的 boundary 精确定位闭合标记，避免分片二进制内巧合命中。
private func extractMultipartChunk(_ body: Data, contentType: String) -> Data {
    let boundary = contentType.components(separatedBy: "boundary=").last ?? ""
    guard !boundary.isEmpty else { return Data() }
    let closeMarker = Data("\r\n--\(boundary)--\r\n".utf8)
    guard let headerEnd = body.range(of: Data("\r\n\r\n".utf8)) else { return Data() }
    let chunkStart = headerEnd.upperBound
    guard let closeRange = body.range(of: closeMarker, in: chunkStart..<body.endIndex) else { return Data() }
    return body.subdata(in: chunkStart..<closeRange.lowerBound)
}

/// 解析 block_list JSON 数组字符串（form-urlencoded body 参数值解码后）为 [String]。
/// precreate/create body 的 block_list 值经 jsonStringArray 构造为 `["md5_0","md5_1",...]`。
private func parseBlockListParam(_ raw: String) -> [String] {
    guard let data = raw.data(using: .utf8),
          let arr = try? JSONSerialization.jsonObject(with: data) as? [String] else { return [] }
    return arr
}

// MARK: - REQ001-A.2.3.4 Integrity Regression Suite

public func runBaiduPanIntegrityRegression() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running BaiduPan Integrity Regressions (REQ001-A.2.3.4)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件测试隔离（CreatePipeline L48 先例）
    BaiduPanTokenStore.clearInMemoryTokens()

    var failCount = 0
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [BaiduPan-Integrity] PASSED: \(name)")
        } else {
            print("  ❌ [FAIL] [BaiduPan-Integrity] FAILED: \(name)")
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

    /// 构造注入 mock session / tokenStore 的 BaiduPanStorageClient（CreatePipeline L75-83 先例）。
    func makeClient(vaultID: String, session: URLSession, store: BaiduPanTokenStore) -> BaiduPanStorageClient {
        let config = BaiduPanStorageConfig(
            appID: "app_1",
            appKey: "key_1",
            clientSecret: "secret_1",
            appFolderName: "CloudDrive"
        )
        return BaiduPanStorageClient(config: config, vaultID: vaultID, session: session, tokenStore: store)
    }

    /// 构造 standard 档 3 片临时文件（=3*4MB=12582912B，恰 3 片循环，sliceCount=ceil(12582912/4194304)=3）。
    /// 注：CreateConfirm/SliceLoop 用 12582913B（3*4MB+1）→实际 4 片（precreate 返回 [0,1,2] 只传 3 片，
    /// 第 4 片本地 digest 留在 resultMD5s 尾）；本套件 T-4 做精确数组比对，须用恰 3 片文件避免第 4 元素。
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

    /// 单片 1024B 临时文件。
    func makeSmallFile(prefix: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString).bin")
        try? Data(repeating: 0x55, count: 1024).write(to: url)
        return url
    }

    /// createIfAbsent exists 预探测未命中注入（meta→-9 / list→-9，CreatePipeline T-7 先例）。
    func notFoundPreflight(_ url: String) -> (matched: Bool, json: Data) {
        // DEF-071：meta() stage 1（search）现透传；补空命中（errno=0 空 list）使 stage 1 成功-but-empty 落 stage 2/3。
        if url.contains("method=search") {
            return (true, "{\"errno\":0,\"list\":[]}".data(using: .utf8)!)
        }
        if url.contains("method=meta") {
            return (true, "{\"errno\":-9,\"errmsg\":\"file not found\"}".data(using: .utf8)!)
        }
        if url.contains("method=list") {
            return (true, "{\"errno\":-9,\"errmsg\":\"file not found\"}".data(using: .utf8)!)
        }
        return (false, Data())
    }

    /// 捕获箱（AD-92 R-f：final class @unchecked Sendable + NSLock）。
    /// uploadedSliceMD5s 按 seq 记录 superfile2 收到的分片二进制 MD5（G-3 实体断言核心）。
    final class IntegrityCaptureBox: @unchecked Sendable {
        var superfileHits = 0
        var createHits = 0
        var uploadedSliceMD5s: [Int: String] = [:]
        var precreateBlockList: [String] = []
        var createBlockList: [String] = []
        let lock = NSLock()
    }

    // 源码路径解析（CreateConfirm L149-150 / SliceLoop L174-178 先例）
    let testsDir = "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanIntegrityRegression.swift"
    let uploadPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient+Upload.swift")
    let modelsPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanModels.swift")

    // ════════ 静态组 T-1 / T-2 ════════

    // ── T-1（静态 grep）：分片 MD5 计算链路锚（AC-①a/①b，独立持有防单套件失效）──
    do {
        print("  ▶ T-1: static grep — slice MD5 computation chain anchors (AC-①a/①b)")
        guard let src = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw IntegrityTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        assert(src.contains("sliceMD5s(of:"),
               "T-1a: 含 'sliceMD5s(of:'（本地真实分片 MD5 计算调用+定义，L67/L338，AC-①a）")
        // DEF-123-flip
        assert(!src.contains("resultMD5s[seq] = remoteMD5"),
               "T-1b: 源码不含 'resultMD5s[seq] = remoteMD5'（DEF-123-flip：服务端 md5 回填覆盖已移除，create 用本地 digests）")
        // DEF-123-flip
        assert(src.contains("blockList: digests"),
               "T-1c: 源码含 'blockList: digests'（DEF-123-flip：create 用本地 digests 非回填 resultMD5s）")
    }

    // ── T-2（静态 grep）：MD5 语义分层决策锚（AC-②b/②c，G-4 决策锁静态侧）──
    do {
        print("  ▶ T-2: static grep — MD5 semantic layering decision anchors (AC-②b/②c, G-4 lock)")
        guard let src = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw IntegrityTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        // T-2a：createFile 函数体（L293-329 区间）不含 resp.md5（create 返回 md5 不消费，负向断言限定函数体范围）
        var createBodyNoMd5 = false
        if let createStart = src.range(of: "private func createFile("),
           let markRange = src.range(of: "// MARK: - 摘要工具", range: createStart.upperBound..<src.endIndex) {
            let createBody = String(src[createStart.lowerBound..<markRange.lowerBound])
            createBodyNoMd5 = !createBody.contains("resp.md5")
        }
        assert(createBodyNoMd5,
               "T-2a: createFile 函数体不含 'resp.md5'（create 返回 md5 不消费=§9 矛盾1 决策，负向断言限定函数体范围）")
        assert(src.contains("BaiduPanSyntheticETag(fsID: fsID, size: size, serverMtime: Int64(mtime)).stringValue"),
               "T-2b: 含 'BaiduPanSyntheticETag(...).stringValue'（ETag 经 struct 产出无 md5 段，A.2.10 R-1B 同步，AC-②c）")
        // T-2c：Models synthesizedETag 注释含「不可用于内容校验」（L108，设计层钉死）
        guard let models = try? String(contentsOfFile: modelsPath, encoding: .utf8) else { throw IntegrityTestFailure(description: "DEF-154: 源码不可读 \(modelsPath)") }  // DEF-154
        assert(models.contains("不可用于内容校验"),
               "T-2c: Models synthesizedETag 注释含「不可用于内容校验」（L108，md5 绝不参与 ETag 设计层钉死）")
    }

    // ════════ 动态实体一致性组 T-3 / T-4（G-3 核心缺口闭合）════════

    // ── T-3 / T-4（动态）：precreate block_list ↔ superfile2 分片实体 MD5 一致 + create 回填链 ──
    // T-3：mock superfile2 handler 内 extractMultipartChunk(body)→md5Hex 计算→存 capturedBox.uploadedSliceMD5s[seq]
    //      →断言==precreate 请求 block_list 参数对应序位（实体断言非形式断言，AC-①c G-3 核心）。
    // T-4：capture create 请求 block_list 参数→断言==superfile2 返回 md5 序列（≠本地 digests 负向对照，AC-①b）。
    do {
        print("  ▶ T-3/T-4: entity consistency — precreate block_list ↔ superfile2 chunk MD5 + create backfill")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_int_t3t4")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "int_vault_t3t4"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        let box = IntegrityCaptureBox()
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let pf = notFoundPreflight(url)
            if pf.matched { return (ok200(request), pf.json) }
            if url.contains("method=precreate") {
                // 捕获 precreate 请求 block_list 参数（=本地 sliceMD5s 计算结果，AC-①a）
                let p = bodyParams(of: request)
                let raw = p["block_list"] ?? "[]"
                box.lock.lock(); box.precreateBlockList = parseBlockListParam(raw); box.lock.unlock()
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_int\",\"return_type\":1,\"block_list\":[0,1,2]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                box.lock.lock(); box.superfileHits += 1; box.lock.unlock()
                let seq = Int(queryParam(of: url, name: "partseq")) ?? 0
                // ★ G-3 核心创新：mock 端动态计算收到的分片二进制 MD5（非固定字符串）
                let body = request.fullBodyData ?? Data()
                let ct = request.value(forHTTPHeaderField: "Content-Type") ?? ""
                let chunk = extractMultipartChunk(body, contentType: ct)
                let chunkMD5 = BaiduPanAPIClient.md5Hex(chunk)
                box.lock.lock(); box.uploadedSliceMD5s[seq] = chunkMD5; box.lock.unlock()
                // 返回固定 md5（≠本地真实 MD5，证明 create block_list 用服务端 md5 非本地，§9 矛盾1 语义）
                let json = "{\"errno\":0,\"md5\":\"md5_int_t3_s\(seq)\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createHits += 1; box.lock.unlock()
                // 捕获 create 请求 block_list 参数（=superfile2 返回 md5 按 partseq 回填，AC-①b）
                let p = bodyParams(of: request)
                let raw = p["block_list"] ?? "[]"
                box.lock.lock(); box.createBlockList = parseBlockListParam(raw); box.lock.unlock()
                // 全绿：errno=0 + path==请求 + size==12582912 + fs_id 在场（G-1/G-2/D-03a 三守卫全放行）
                let reqPath = p["path"] ?? "/apps/CloudDrive/integrity3.txt"
                let json = "{\"errno\":0,\"fs_id\":70003,\"path\":\"\(reqPath)\",\"size\":12582912,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeThreeSliceFile(prefix: "test_int_t3t4")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/integrity3.txt", mode: .createIfAbsent, progress: { _ in })
        } catch {
            threw = true
        }
        assert(!threw, "T-3-setup: 全绿路径不 throw（G-1/G-2/D-03a 三守卫放行，T-3/T-4 前置条件）")

        box.lock.lock()
        let sfHits = box.superfileHits
        let uploadedMD5s = box.uploadedSliceMD5s
        let precreateBL = box.precreateBlockList
        let createBL = box.createBlockList
        box.lock.unlock()

        // T-3：precreate block_list ↔ superfile2 实际上传分片 MD5 实体一致性（AC-①c，G-3 核心）
        // 实体断言（非形式断言）：mock 端动态计算收到分片二进制 MD5 == precreate 传的 block_list 值
        // → 证明本地 sliceMD5s 计算确实是对应字节范围的真实 MD5（非伪造/非错位）。
        assert(precreateBL.count >= 3 && uploadedMD5s[0] == precreateBL[0],
               "T-3a: superfile2 收到分片 0 二进制 MD5==precreate block_list[0]（实体一致性：本地 sliceMD5s==实际上传分片 MD5，实际 \(uploadedMD5s[0] ?? "nil") vs \(precreateBL.indices.contains(0) ? precreateBL[0] : "OOB"))")
        assert(precreateBL.count >= 3 && uploadedMD5s[1] == precreateBL[1],
               "T-3b: superfile2 收到分片 1 二进制 MD5==precreate block_list[1]（实体一致性，实际 \(uploadedMD5s[1] ?? "nil") vs \(precreateBL.indices.contains(1) ? precreateBL[1] : "OOB"))")
        assert(precreateBL.count >= 3 && uploadedMD5s[2] == precreateBL[2],
               "T-3c: superfile2 收到分片 2 二进制 MD5==precreate block_list[2]（实体一致性，实际 \(uploadedMD5s[2] ?? "nil") vs \(precreateBL.indices.contains(2) ? precreateBL[2] : "OOB"))")
        assert(sfHits == 3,
               "T-3d: superfile2 计数==3（全片上传完成才合并，12582912B 恰 3 片循环，教训 #62）")

        // DEF-123-flip：create block_list==本地 digests（precreate block_list），≠服务端 md5 序列
        let serverMD5s = ["md5_int_t3_s0", "md5_int_t3_s1", "md5_int_t3_s2"]
        // DEF-123-flip
        assert(createBL == precreateBL,
               "T-4a: create block_list==precreate block_list（本地 digests，DEF-123-flip 逐字一致，实际 \(createBL)）")
        // DEF-123-flip
        assert(createBL != serverMD5s,
               "T-4b: create block_list≠服务端 md5 序列（DEF-123-flip：create 用本地 digests 非服务端 md5 回写）")
    }

    // ════════ fsid/ETag 链路组 T-5 / T-6（AC-③ 现状锁）════════

    // ── T-5（动态）：fs_id 进入 bp- ETag 三段精确（AC-③a，链路完整性锁）──
    // 单片退化场景（≤4MB block_list 含整体 MD5，API ref L901）；与 CreateConfirm T-9 互证不重复
    //（T-9 锁守卫防误伤，T-5 锁 fsid→ETag 链路完整性 + ETag 不含 md5 段）。
    do {
        print("  ▶ T-5: fs_id → bp- ETag three-segment exact (AC-③a, single-slice degradation)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_int_t5")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "int_vault_t5"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let pf = notFoundPreflight(url)
            if pf.matched { return (ok200(request), pf.json) }
            if url.contains("method=precreate") {
                // block_list=[] → 秒传命中（单片退化走秒传短路，直接进入 create）
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t5\",\"return_type\":1,\"block_list\":[]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                // 全绿：errno=0 + path==请求 + size==1024 + fs_id=693789892866840 + mtime=1700000000
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/fsid_etag.txt"
                let json = "{\"errno\":0,\"fs_id\":693789892866840,\"path\":\"\(reqPath)\",\"size\":1024,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeSmallFile(prefix: "test_int_t5")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        var etag: String?
        do {
            etag = try await client.uploadFile(localURL: tempUploadFile, to: "/fsid_etag.txt", mode: .createIfAbsent, progress: { _ in })
        } catch {
            threw = true
        }
        assert(!threw, "T-5a: 全绿路径（path==+size==+fs_id 在场）→ 不 throw（fsid→ETag 链路放行）")
        assert(etag == "\"bp-693789892866840-1024-1700000000\"",
               "T-5b: ETag==\"bp-693789892866840-1024-1700000000\" 三段精确（QUOTED A.2.10 同步，实际 \(etag ?? "nil")）")
        assert(etag?.contains("md5") == false,
               "T-5c: ETag 不含 md5 字段（md5 绝不参与 ETag=§9 矛盾1 决策，与 T-7 互证）")
    }

    // ── T-6（静态+动态）：fs_id nil→throw serverError(500) 决策锁（AC-③b，A.2.3.3 G-2 守卫行为锁）──
    // 静态锚为主防单套件失效；动态轻量复验与 CreateConfirm T-7 互证。
    do {
        print("  ▶ T-6: fs_id nil → throw serverError(500) decision lock (AC-③b, G-2 guard)")
        // 静态：grep Upload.swift 含 G-2 守卫锚串
        var staticAnchor = false
        guard let src = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw IntegrityTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        staticAnchor = src.contains("Server returned no fs_id")
        assert(staticAnchor,
               "T-6a: 静态锚——Upload.swift 含 'Server returned no fs_id'（G-2 守卫锚串，L314，A.2.3.3 AD-88 R-c）")

        // 动态：mock create 返回 fs_id 缺席 → throw serverError(500)
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_int_t6")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "int_vault_t6"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let pf = notFoundPreflight(url)
            if pf.matched { return (ok200(request), pf.json) }
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t6\",\"return_type\":1,\"block_list\":[]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                // errno=0 + path==请求 + size==1024 在场，fs_id 字段缺席（G-2 捕获场景）
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/nofsid_int.txt"
                let json = "{\"errno\":0,\"path\":\"\(reqPath)\",\"size\":1024,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeSmallFile(prefix: "test_int_t6")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var caught: Error?
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/nofsid_int.txt", mode: .createIfAbsent, progress: { _ in })
        } catch {
            caught = error
        }
        assert(caught != nil, "T-6b: resp.fs_id 缺席 → uploadFile 抛出（G-2 数据类必需字段 nil→throw，fail-closed）")
        var is500 = false
        if let se = caught as? StorageError, case .serverError(let code, _) = se, code == 500 {
            is500 = true
        }
        assert(is500, "T-6c: 为 serverError(500)（永久失败保留 payload，非 ?? 0 垃圾兜底，AD-88 R-c）")
    }

    // ════════ create 返回 md5 不消费决策锁 T-7（G-4 核心，动态侧）════════

    // ── T-7（动态）：create 响应含 md5 字段时不被消费进 ETag（AC-②b/②c，G-4 决策锁动态侧）──
    // 双重锁定：T-2 静态负向（防代码层回退）+ T-7 动态负向（防间接消费，未来误把 resp.md5 拼进 ETag 字符串模板）。
    do {
        print("  ▶ T-7: create resp.md5 field present but not consumed into ETag (AC-②b/②c, G-4 dynamic lock)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_int_t7")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "int_vault_t7"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let pf = notFoundPreflight(url)
            if pf.matched { return (ok200(request), pf.json) }
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t7\",\"return_type\":1,\"block_list\":[]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                // 故意在 create 响应里加 md5 字段（API ref L988 示例值），全绿其他字段
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/md5_not_consumed.txt"
                let json = "{\"errno\":0,\"fs_id\":70007,\"md5\":\"7d57c40c9fdb4e4a32d533bee1a4e409\",\"path\":\"\(reqPath)\",\"size\":1024,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeSmallFile(prefix: "test_int_t7")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        var etag: String?
        do {
            etag = try await client.uploadFile(localURL: tempUploadFile, to: "/md5_not_consumed.txt", mode: .createIfAbsent, progress: { _ in })
        } catch {
            threw = true
        }
        assert(!threw, "T-7a: create 响应含 md5 字段 → 不 throw（md5 字段存在不触发任何守卫，被忽略）")
        assert(etag == "\"bp-70007-1024-1700000000\"",
               "T-7b: ETag==\"bp-70007-1024-1700000000\"（不含 md5 段，QUOTED A.2.10 同步，实际 \(etag ?? "nil")）")
        assert(etag?.contains("7d57c40c") == false,
               "T-7c: ETag 不含 '7d57c40c'（md5 值未泄漏进 ETag，负向防御防未来误把 resp.md5 拼进 ETag 字符串模板）")
    }

    // ── 出口汇总 ──
    if failCount > 0 {
        print("❌ [BaiduPan-Integrity] FAILED: \(failCount) check(s) failed")
        fatalError("BaiduPan Integrity regression failed: \(failCount) check(s)")
    } else {
        print("✅ [BaiduPan-Integrity] All T-1~T-7 checks passed (22 assertions)")
    }
}
