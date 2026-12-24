//
//  BaiduPanSliceLoopRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-A.2.3.2「分片上传循环 + 进度上报」回归测试套件
//
//  锁定分片循环（for-in enumerated L129）+ 串行 await（L130）+ partseq 序列（L258）+ 单片失败中断（L278/L282）+
//  进度连续性（每片后 progress L144 / cap 0.95 / final 1.0 L159 / 秒传路径补 progress(1.0) G-1 L111）+
//  4GB=1024 片边界公式（AC-⑤ pass 侧）+ vip_type 三触发链锚定（D-08，只读）+ DEF-123 在池项静态锚定（只读不修）：
//  - T-1 静态 grep：循环+进度源码六锚串（L129/L144/L159/L258/L282/L278）
//  - T-2 静态 grep：DEF-123 在池项四锚串（D3 host 单次取用 / D4 md5 替换 / ④ 进度基线 / D4 空串兜底）
//  - T-3 动态：sliceSize 三档精确值 + vip_type 映射（AC-④ 交叉引用 BaiduPanRegression）
//  - T-4 动态：3 片顺序上传 + partseq 序列 [0,1,2] + superfile2 计数==3（AC-①）
//  - T-5 动态：单片 errno!=0 中断循环，后续片不传（AC-②c/②d）
//  - T-6 动态：单片 HTTP 500 中断循环，后续片不传（AC-②b/②d）
//  - T-7 动态：进度单调非递减 + cap 0.95 + final 1.0（AC-③）
//  - T-8 动态：progress 调用次数==片数+1（AC-③a）
//  - T-9 动态：resultMD5s 回写 create body block_list（DEF-123 D4 边界只读）
//  - T-10 动态：checkpoint 行为推断（state==.merging + clearCheckpoint==1，R-4A 不 mock TokenStore）
//  - T-11 动态：4GB=1024 片边界公式（AC-⑤ pass 侧，零 I/O）
//  - T-12 动态：4GB+1 拒止路径归属 maxFileSize 守卫（AC-⑤ S-1，零 I/O）
//  - T-13 动态：空文件全链不崩 + 进度路径（fileSize==0 ? 0.9 特判）
//  - T-14 动态：秒传路径 progress 序列含修复后 1.0（G-1 验证）
//  - T-15 静态 grep：vip_type 三触发刷新链锚定（D-08，AC-④ 来源链）
//  - T-16 动态：partseq query 参数逐字正确（AC-①b）
//
//  夹具复用（AD-76 R-2A，同 A.2.3.1 先例，零新增基建）：
//  - MockBaiduPanURLProtocol（BaiduPanRegression.swift L24，internal 跨文件可见）
//  - makeMockSession() 本地 private 副本（教训 #86：原 BaiduPanRegression L78 private 文件私有不可跨文件）
//  - ProgressBox：本任务唯一新增捕获类型（约 5 行 struct，final class @unchecked Sendable + NSLock）
//  - 文件夹具：3 片文件=12582913B（=3*4MB+1，standard 档产生真 3 片循环，教训 #62：禁单片绕路）
//               空文件=Data() 0 字节；4GB 边界=公式断言零 I/O（R-3A）
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
@testable import CloudDriveStorage
import CloudDrivePersistence

private struct SliceLoopTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：BaiduPanRegression.swift L78 同名助手为 private 文件私有、跨文件不可见
//（教训 #86：「存在≠可见」，AD-76 R-2A 复用型夹具，同 A.2.3.1/A.2.4/A.2.7 先例）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - 请求解析小工具（同 Precreate/MoveRename 先例，文件私有）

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

// MARK: - 进度捕获箱（本任务唯一新增捕获类型，AD-76 R-2A）

final class ProgressBox: @unchecked Sendable {
    var values: [Double] = []
    let lock = NSLock()
    func append(_ v: Double) { lock.lock(); values.append(v); lock.unlock() }
    func snapshot() -> [Double] { lock.lock(); let v = values; lock.unlock(); return v }
}

// MARK: - REQ001-A.2.3.2 Slice Loop Regression Suite

public func runBaiduPanSliceLoopRegression() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running BaiduPan Slice-Loop Regressions (REQ001-A.2.3.2)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件测试隔离（对齐 Precreate L70 先例）
    BaiduPanTokenStore.clearInMemoryTokens()

    var failCount = 0
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [BaiduPan-SliceLoop] PASSED: \(name)")
        } else {
            print("  ❌ [FAIL] [BaiduPan-SliceLoop] FAILED: \(name)")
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

    /// 构造 standard 档 3 片临时文件（=3*4MB+1=12582913B，产生真 3 片循环，教训 #62：禁单片绕路）。
    /// 使用 APFS 稀疏文件（truncate only，零内容写入）——mock 不校验内容，sliceMD5s/fileMD5 读零字节即可。
    func makeThreeSliceFile(prefix: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString).bin")
        FileManager.default.createFile(atPath: url.path, contents: Data())
        if let handle = try? FileHandle(forWritingTo: url) {
            // truncate 至逻辑大小 12582913B，APFS 稀疏不实际占盘
            try? handle.truncate(atOffset: UInt64(3 * 4 * 1024 * 1024 + 1))
            try? handle.close()
        }
        return url
    }

    /// 构造 mock precreate → block_list=[0,1,2] / locateupload / superfile2 / create 的全链路成功响应。
    /// superfile2 各片返回不同 md5（md5_s0/s1/s2），便于 T-9 create block_list 回写断言。
    func installFullSuccessMock(box: Box3Slice) {
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_sl\",\"return_type\":1,\"block_list\":[0,1,2]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                let seq = Int(queryParam(of: url, name: "partseq")) ?? -1
                box.lock.lock(); box.superfileSeqs.append(seq); box.lock.unlock()
                let md5 = "md5_s\(seq)"
                let json = "{\"errno\":0,\"md5\":\"\(md5)\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createBody = bodyParams(of: request); box.lock.unlock()
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/slice3.txt"
                let json = "{\"errno\":0,\"fs_id\":70001,\"path\":\"\(reqPath)\",\"size\":12582913,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
    }

    // 源码路径解析（参照 Precreate L108-109 的 #file 替换惯例）
    let testsDir = "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanSliceLoopRegression.swift"
    let uploadPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient+Upload.swift")
    let apiClientPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient.swift")
    let storageClientPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanStorageClient.swift")

    // ════════ 静态组 T-1 / T-2 ════════

    // ── T-1（静态 grep）：循环+进度源码六锚串（防回退）──
    do {
        print("  ▶ T-1: static grep — slice loop + progress six anchors")
        var aLoop = false, bPartseq = false, cProgressCap = false, dProgressFinal = false, eErrno = false, fHTTP = false
        guard let src = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw SliceLoopTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        aLoop = src.contains("for (index, seq) in missingSlices.enumerated()")
        bPartseq = src.contains("\"partseq\", value: String(seq)")
        cProgressCap = src.contains("min(0.95, Double(done) / Double(fileSize))")
        dProgressFinal = src.contains("progress(1.0)")
        eErrno = src.contains("if let errno = resp.errno, errno != 0")
        fHTTP = src.contains("(200...299).contains(http.statusCode)")
        assert(aLoop, "T-1a: 含 'for (index, seq) in missingSlices.enumerated()'（L129 分片循环核心）")
        assert(bPartseq, "T-1b: 含 '\"partseq\", value: String(seq)'（L258 partseq query）")
        assert(cProgressCap, "T-1c: 含 'min(0.95, Double(done) / Double(fileSize))'（L144 进度 cap 0.95）")
        assert(dProgressFinal, "T-1d: 含 'progress(1.0)'（L159 完成回调 + G-1 秒传路径补）")
        assert(eErrno, "T-1e: 含 'if let errno = resp.errno, errno != 0'（L282 errno 确认）")
        assert(fHTTP, "T-1f: 含 '(200...299).contains(http.statusCode)'（L278 HTTP 确认）")
    }

    // ── T-2（静态 grep）：DEF-123 源码锚定（T-2b 翻转为修复后语义，DEF-123-flip）──
    do {
        print("  ▶ T-2: static grep — DEF-123 source anchors (T-2b flipped to post-fix, DEF-123-flip)")
        var aHost = false, bMD5NoReplace = false, cProgressBase = false, dMD5Fallback = false
        guard let src = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw SliceLoopTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        // D3：host 单次取用，循环复用（locateUpload L116）
        aHost = src.contains("locateUpload(path: remotePath, uploadID: uploadid)")
        // DEF-123-flip：resultMD5s 回写已移除（源码不含 resultMD5s[seq] = remoteMD5）
        bMD5NoReplace = !src.contains("resultMD5s[seq] = remoteMD5")
        // ④：进度基线 uploadedBytes = (sliceCount - missingSlices.count) * Int(sliceSize)（L132）
        cProgressBase = src.contains("uploadedBytes = (sliceCount - missingSlices.count) * Int(sliceSize)")
        // D4 副带：md5 缺失兜底空串（resp.md5 ?? ""，L289）
        dMD5Fallback = src.contains("resp.md5 ?? \"\"")
        assert(aHost, "T-2a: 含 'locateUpload(path: remotePath, uploadID: uploadid)'（D3 host 单次取用，L116，在池不修）")
        // DEF-123-flip
        assert(bMD5NoReplace, "T-2b: 源码不含 'resultMD5s[seq] = remoteMD5'（DEF-123-flip：D4 服务端 md5 回写已移除，create 用本地 digests）")
        assert(cProgressBase, "T-2c: 含 'uploadedBytes = (sliceCount - missingSlices.count) * Int(sliceSize)'（④ 进度基线，L132，在池不修）")
        assert(dMD5Fallback, "T-2d: 含 'resp.md5 ?? \"\"'（D4 空串兜底，L289，在池不修）")
    }

    // ════════ tier 组 T-3 ════════

    // ── T-3（动态）：sliceSize 三档精确值 + vip_type 映射（AC-④ 交叉引用 BaiduPanRegression L110-122）──
    do {
        print("  ▶ T-3: tier sliceSize + vip_type mapping (AC-④ cross-ref)")
        let mb4 = 4 * 1024 * 1024
        let mb16 = 16 * 1024 * 1024
        let mb32 = 32 * 1024 * 1024
        assert(BaiduPanTier.standard.sliceSize == Int64(mb4), "T-3a: standard.sliceSize==4MB（AC-④a）")
        assert(BaiduPanTier.vip.sliceSize == Int64(mb16), "T-3b: vip.sliceSize==16MB（AC-④a）")
        assert(BaiduPanTier.svip.sliceSize == Int64(mb32), "T-3c: svip.sliceSize==32MB（AC-④a）")
        assert(BaiduPanTier(vipType: 0) == .standard, "T-3d: BaiduPanTier(vipType:0)==.standard（AC-④b）")
        assert(BaiduPanTier(vipType: 1) == .vip, "T-3e: BaiduPanTier(vipType:1)==.vip（AC-④b）")
        assert(BaiduPanTier(vipType: 2) == .svip, "T-3f: BaiduPanTier(vipType:2)==.svip（AC-④b）")
        assert(BaiduPanTier(vipType: 99) == .standard, "T-3g: BaiduPanTier(vipType:99)==.standard（AC-④c 未知兜底）")
    }

    // ════════ boundary 组 T-11 / T-12（公式断言零 I/O，R-3A）════════

    // ── T-11（动态）：4GB=1024 片边界公式（AC-⑤ pass 侧，零 I/O）──
    do {
        print("  ▶ T-11: 4GB==1024 slices boundary formula (AC-⑤ pass side, zero I/O)")
        let fourGB = Int64(4) * 1024 * 1024 * 1024
        let s4MB = BaiduPanTier.standard.sliceSize
        // ceil(fourGB / s4MB) = (fourGB + s4MB - 1) / s4MB
        let sc = Int((fourGB + s4MB - 1) / s4MB)
        assert(sc == 1024, "T-11a: ceil(4GB/4MB)==1024（恰等放行，AC-⑤）")
        assert(sc <= 1024, "T-11b: sliceCount<=1024 守卫放行（L52）")
        assert(fourGB <= BaiduPanTier.standard.maxFileSize, "T-11c: 4GB<=maxFileSize 守卫放行（L43）")
    }

    // ── T-12（动态）：4GB+1 拒止路径归属 maxFileSize 守卫（AC-⑤ S-1，零 I/O）──
    do {
        print("  ▶ T-12: 4GB+1 rejected by maxFileSize guard (AC-⑤ S-1, zero I/O)")
        let fourGB = Int64(4) * 1024 * 1024 * 1024
        let fourGBp1 = fourGB + 1
        let s4MB = BaiduPanTier.standard.sliceSize
        assert(fourGBp1 > BaiduPanTier.standard.maxFileSize, "T-12a: 4GB+1>maxFileSize（L43 maxFileSize 先拦）")
        let sc2 = Int((fourGBp1 + s4MB - 1) / s4MB)
        assert(sc2 == 1025, "T-12b: ceil(4GB+1/4MB)==1025（若到 L52 会拒，但 L43 先拦=结构性不可达，S-1 归属）")
    }

    // ════════ loop 动态组 T-4 / T-5 / T-6 ════════

    // T-4/T-5/T-6/T-7/T-8/T-9/T-10/T-16 共享夹具：3 片文件（12582913B=3*4MB+1）+ standard 档 forceOverwrite。
    // T-4（动态）：3 片顺序上传 + partseq 序列 [0,1,2]（AC-①）
    do {
        print("  ▶ T-4: 3-slice sequential upload, partseq sequence [0,1,2] (AC-①)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_sl_t4")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "sl_vault_t4"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        let box = Box3Slice()
        installFullSuccessMock(box: box)

        let tempUploadFile = makeThreeSliceFile(prefix: "test_sl_t4")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/slice3.txt", mode: .forceOverwrite, progress: { _ in })
        } catch {
            threw = true
        }

        box.lock.lock(); let seqs = box.superfileSeqs; let createHits = box.createBody.isEmpty ? 0 : 1; box.lock.unlock()
        assert(!threw, "T-4a: 3 片全成功不 throw（前置条件）")
        assert(seqs.count == 3, "T-4b: superfile2 调用计数==3（AC-①c，missingSlices.count）")
        assert(seqs == [0, 1, 2], "T-4c: partseq 序列==[0,1,2]（有序非集合，AC-①a/①d）")
        assert(createHits == 1, "T-4d: create 调用计数==1（合并确认一次）")
    }

    // ── T-5（动态）：单片 errno!=0 中断循环，后续片不传（AC-②c/②d）──
    // superfile2 第 1 片（seq=0）成功，第 2 片（seq=1）返回 errno=2 → throw .invalidOperation（Support L334-336 映射）
    do {
        print("  ▶ T-5: slice errno!=0 breaks loop, subsequent slice not uploaded (AC-②c/②d)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_sl_t5")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "sl_vault_t5"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class T5Box: @unchecked Sendable {
            var superfileSeqs: [Int] = []
            var createHits = 0
            let lock = NSLock()
        }
        let box = T5Box()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t5\",\"return_type\":1,\"block_list\":[0,1,2]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                let seq = Int(queryParam(of: url, name: "partseq")) ?? -1
                box.lock.lock(); box.superfileSeqs.append(seq); box.lock.unlock()
                if seq == 1 {
                    // 第 2 片返回 errno=2（参数错误族→.invalidOperation，Support L334-336）
                    let json = "{\"errno\":2,\"errmsg\":\"参数错误\"}".data(using: .utf8)!
                    return (ok200(request), json)
                }
                let json = "{\"errno\":0,\"md5\":\"md5_t5_\(seq)\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createHits += 1; box.lock.unlock()
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/t5.txt"
                let json = "{\"errno\":0,\"fs_id\":70005,\"path\":\"\(reqPath)\",\"size\":12582913,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeThreeSliceFile(prefix: "test_sl_t5")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var caught: Error?
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/t5.txt", mode: .forceOverwrite, progress: { _ in })
        } catch {
            caught = error
        }

        box.lock.lock(); let sfSeqs = box.superfileSeqs; let cr = box.createHits; box.lock.unlock()
        // errno=2 经 classify=.unknown→case 2:→.invalidOperation（Support L334-336）
        var isInvalidOp = false
        if let se = caught as? StorageError, case .invalidOperation = se { isInvalidOp = true }
        assert(sfSeqs.count == 2, "T-5a: superfile2 调用计数==2（第 2 片 errno!=0 后第 3 片不传，AC-②d）")
        assert(sfSeqs == [0, 1], "T-5b: partseq 序列==[0,1]（失败片为 seq=1，中断）")
        assert(isInvalidOp, "T-5c: catch .invalidOperation（errno=2→map L334-336，AC-②c）")
        assert(cr == 0, "T-5d: create 调用计数==0（未到合并，循环已中断）")
    }

    // ── T-6（动态）：单片 HTTP 500 中断循环，后续片不传（AC-②b/②d）──
    // superfile2 第 1 片（seq=0）成功，第 2 片（seq=1）返回 HTTP 500 → throw .serverError(500)
    do {
        print("  ▶ T-6: slice HTTP 500 breaks loop, subsequent slice not uploaded (AC-②b/②d)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_sl_t6")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "sl_vault_t6"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class T6Box: @unchecked Sendable {
            var superfileSeqs: [Int] = []
            var createHits = 0
            let lock = NSLock()
        }
        let box = T6Box()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t6\",\"return_type\":1,\"block_list\":[0,1,2]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                let seq = Int(queryParam(of: url, name: "partseq")) ?? -1
                box.lock.lock(); box.superfileSeqs.append(seq); box.lock.unlock()
                if seq == 1 {
                    // 第 2 片返回 HTTP 500（L278-280 throw .serverError(statusCode:500)）
                    return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
                }
                let json = "{\"errno\":0,\"md5\":\"md5_t6_\(seq)\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createHits += 1; box.lock.unlock()
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/t6.txt"
                let json = "{\"errno\":0,\"fs_id\":70006,\"path\":\"\(reqPath)\",\"size\":12582913,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeThreeSliceFile(prefix: "test_sl_t6")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var caught: Error?
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/t6.txt", mode: .forceOverwrite, progress: { _ in })
        } catch {
            caught = error
        }

        box.lock.lock(); let sfSeqs = box.superfileSeqs; let cr = box.createHits; box.lock.unlock()
        var isServerError500 = false
        if let se = caught as? StorageError, case .serverError(let code, _) = se, code == 500 {
            isServerError500 = true
        }
        assert(sfSeqs.count == 2, "T-6a: superfile2 调用计数==2（第 2 片 HTTP 500 后第 3 片不传，AC-②d）")
        assert(sfSeqs == [0, 1], "T-6b: partseq 序列==[0,1]（失败片为 seq=1，中断）")
        assert(isServerError500, "T-6c: catch .serverError(statusCode:500)（L278-280，AC-②b）")
        assert(cr == 0, "T-6d: create 调用计数==0（未到合并，循环已中断）")
    }

    // ════════ progress 组 T-7 / T-8 ════════

    // ── T-7（动态）：进度单调非递减 + cap 0.95 + final 1.0（AC-③）──
    do {
        print("  ▶ T-7: progress monotonic non-decreasing, cap 0.95, final 1.0 (AC-③)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_sl_t7")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "sl_vault_t7"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        let box = Box3Slice()
        installFullSuccessMock(box: box)
        let pbox = ProgressBox()

        let tempUploadFile = makeThreeSliceFile(prefix: "test_sl_t7")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/t7.txt", mode: .forceOverwrite, progress: { v in pbox.append(v) })
        } catch {
            threw = true
        }

        let values = pbox.snapshot()
        // 单调非递减断言（values[i] <= values[i+1]）
        var monotonic = true
        for i in 1..<values.count {
            if values[i] < values[i - 1] { monotonic = false; break }
        }
        // 循环内值全部 <= 0.95（最后一个==1.0 是 final，前 N-1 个为循环内）
        let loopValues = values.dropLast()
        let loopAllLE95 = loopValues.allSatisfy { $0 <= 0.95 + 1e-9 }
        assert(!threw, "T-7a: 3 片全成功不 throw（前置条件）")
        assert(values.count >= 4, "T-7b: progress 序列长度>=4（3 片各 1 次 + final 1.0，AC-③a）")
        assert(monotonic, "T-7c: progress 序列单调非递减（values[i]<=values[i+1]，AC-③b）")
        assert(loopAllLE95, "T-7d: 循环内 progress 值全部<=0.95（L144 cap，AC-③c）")
        assert(values.last == 1.0, "T-7e: 最后一个 progress 值==1.0（L159 final，AC-③d）")
    }

    // ── T-8（动态）：progress 调用次数==片数+1（AC-③a）──
    do {
        print("  ▶ T-8: progress call count == sliceCount + 1 (AC-③a)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_sl_t8")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "sl_vault_t8"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        let box = Box3Slice()
        installFullSuccessMock(box: box)
        let pbox = ProgressBox()

        let tempUploadFile = makeThreeSliceFile(prefix: "test_sl_t8")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/t8.txt", mode: .forceOverwrite, progress: { v in pbox.append(v) })
        } catch {}

        let values = pbox.snapshot()
        let loopValues = values.dropLast()
        assert(values.count == 4, "T-8a: progress 调用次数==4（3 片 + 1 final，AC-③a）")
        assert(loopValues.allSatisfy { $0 <= 0.95 + 1e-9 }, "T-8b: 前 3 次值<=0.95（循环内 cap）")
        assert(values.last == 1.0, "T-8c: 第 4 次值==1.0（final）")
    }

    // ════════ 回写组 T-9 ════════

    // ── T-9（动态）：create body block_list 用本地 digests（DEF-123-flip 修复后语义）──
    do {
        print("  ▶ T-9: create body block_list uses local digests, not server md5 (DEF-123-flip post-fix)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_sl_t9")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "sl_vault_t9"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        // T-9 用自定义捕获箱（直接捕获 create 原始 body 字符串，绕过 bodyParams 解析鲁棒性）
        final class T9Box: @unchecked Sendable {
            var superfileSeqs: [Int] = []
            var createRawBody: String = ""
            let lock = NSLock()
        }
        let box = T9Box()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t9\",\"return_type\":1,\"block_list\":[0,1,2]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                let seq = Int(queryParam(of: url, name: "partseq")) ?? -1
                box.lock.lock(); box.superfileSeqs.append(seq); box.lock.unlock()
                let md5 = "md5_s\(seq)"
                let json = "{\"errno\":0,\"md5\":\"\(md5)\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                let raw = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                box.lock.lock(); box.createRawBody = raw; box.lock.unlock()
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/t9.txt"
                let json = "{\"errno\":0,\"fs_id\":70009,\"path\":\"\(reqPath)\",\"size\":12582913,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeThreeSliceFile(prefix: "test_sl_t9")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/t9.txt", mode: .forceOverwrite, progress: { _ in })
        } catch {}

        box.lock.lock(); let rawBody = box.createRawBody; box.lock.unlock()
        // 从原始 body 字符串直接提取 block_list 值（percent-encoded），解码后验证 3 个服务端 md5 回写
        let decoded = rawBody.removingPercentEncoding ?? rawBody
        // 提取 block_list= 后面的值（到下一个 & 或行尾）
        var blockListRaw = ""
        if let range = decoded.range(of: "block_list=") {
            let after = decoded[range.upperBound...]
            let endIdx = after.firstIndex(of: "&") ?? after.endIndex
            blockListRaw = String(after[..<endIdx])
        }
        // DEF-123-flip：create block_list 用本地 digests，不含服务端 md5_s 序列（回写已移除）
        let hasMd5s0 = blockListRaw.contains("md5_s0")
        let hasMd5s1 = blockListRaw.contains("md5_s1")
        let hasMd5s2 = blockListRaw.contains("md5_s2")
        // 计数 block_list 中 md5_s 出现次数（应==0，证无服务端 md5 回写）
        let md5Count = blockListRaw.components(separatedBy: "md5_s").count - 1
        // DEF-123-flip: T-9a
        assert(!blockListRaw.isEmpty && blockListRaw.contains("["), "T-9a: create body block_list 为 JSON 数组格式（DEF-123-flip：本地 digests 非服务端 md5 回写，raw=\(blockListRaw.prefix(30))）")
        // DEF-123-flip: T-9b
        assert(md5Count == 0, "T-9b: block_list 不含 md5_s 元素（DEF-123-flip：create 用本地 digests，无服务端 md5 回写）")
        // DEF-123-flip: T-9c
        assert(!hasMd5s0, "T-9c: block_list 不含 md5_s0（DEF-123-flip：本地 digests 非服务端 md5 回写）")
        // DEF-123-flip: T-9d
        assert(!hasMd5s1, "T-9d: block_list 不含 md5_s1（DEF-123-flip：本地 digests 非服务端 md5 回写）")
        // DEF-123-flip: T-9e
        assert(!hasMd5s2, "T-9e: block_list 不含 md5_s2（DEF-123-flip：本地 digests 非服务端 md5 回写）")
    }

    // ════════ checkpoint 行为推断组 T-10（R-4A：不 mock TokenStore）════════

    // ── T-10（动态）：checkpoint 行为推断（state==.merging + completedSlices + clearCheckpoint==1）──
    // R-4A：create handler 内同步 loadCheckpoint 读 state==.merging/completedSlices；上传后 loadCheckpoint==nil 证 clearCheckpoint。
    do {
        print("  ▶ T-10: checkpoint behavior inference — state==.merging, clearCheckpoint after create (R-4A)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_sl_t10")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "sl_vault_t10"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class T10Box: @unchecked Sendable {
            var mergingStateSeen = false
            var completedSlicesAtCreate: [Int] = []
            var createHits = 0
            let lock = NSLock()
        }
        let box = T10Box()
        // 围栏解析后路径：/t10.txt → /apps/CloudDrive/t10.txt（appFolderName="CloudDrive"）
        let fencedPath = "/apps/CloudDrive/t10.txt"

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t10\",\"return_type\":1,\"block_list\":[0,1,2]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                let json = "{\"errno\":0,\"md5\":\"md5_t10\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                // create 发生在所有分片上传完成 + checkpoint.state=.merging 之后（L147-148）
                // 同步读 checkpoint 证 state==.merging + completedSlices==[0,1,2]
                if let cp = store.loadCheckpoint(path: BaiduPanAPIClient.scopedVaultPathKey(vaultID: vaultID, path: fencedPath)) {
                    box.lock.lock()
                    if cp.state == .merging { box.mergingStateSeen = true }
                    box.completedSlicesAtCreate = cp.completedSlices
                    box.lock.unlock()
                }
                box.lock.lock(); box.createHits += 1; box.lock.unlock()
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? fencedPath
                let json = "{\"errno\":0,\"fs_id\":70010,\"path\":\"\(reqPath)\",\"size\":12582913,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeThreeSliceFile(prefix: "test_sl_t10")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/t10.txt", mode: .forceOverwrite, progress: { _ in })
        } catch {
            threw = true
        }

        box.lock.lock(); let mergingSeen = box.mergingStateSeen; let completedAtCreate = box.completedSlicesAtCreate; box.lock.unlock()
        // 上传完成后 checkpoint 应被 clearCheckpoint 清理（L158）→ loadCheckpoint==nil
        let cpAfterCreate = store.loadCheckpoint(path: BaiduPanAPIClient.scopedVaultPathKey(vaultID: vaultID, path: fencedPath))
        assert(!threw, "T-10a: 3 片全成功不 throw（前置条件）")
        assert(mergingSeen, "T-10b: create 时 checkpoint.state==.merging（L147-148 合并态持久化）")
        assert(completedAtCreate == [0, 1, 2], "T-10c: create 时 completedSlices==[0,1,2]（每片 L140 append）")
        assert(cpAfterCreate == nil, "T-10d: 上传后 loadCheckpoint==nil（L158 clearCheckpoint 合并成功后清理）")
    }

    // ════════ 空文件组 T-13 ════════

    // ── T-13（动态）：空文件全链不崩 + 进度路径（fileSize==0 ? 0.9 特判）──
    do {
        print("  ▶ T-13: empty file full chain no crash + progress path (fileSize==0 ? 0.9)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_sl_t13")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "sl_vault_t13"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        let pbox = ProgressBox()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                // 空文件 sliceCount=1（L51 fileSize==0 ? 1），block_list=[0] 单片
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t13\",\"return_type\":1,\"block_list\":[0]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                let json = "{\"errno\":0,\"md5\":\"md5_t13\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/empty.txt"
                let json = "{\"errno\":0,\"fs_id\":70013,\"path\":\"\(reqPath)\",\"size\":0,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        // 空文件 0 字节
        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_sl_t13_\(UUID().uuidString).bin")
        try Data().write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        var etag: String?
        do {
            etag = try await client.uploadFile(localURL: tempUploadFile, to: "/empty.txt", mode: .forceOverwrite, progress: { v in pbox.append(v) })
        } catch {
            threw = true
        }

        let values = pbox.snapshot()
        assert(!threw, "T-13a: 空文件全链不 throw（fileSize==0 特判路径不崩）")
        assert(etag?.hasPrefix("\"bp-") == true, "T-13b: 返回 QUOTED bp- 前缀合成 ETag（上传成功，A.2.10 同步）")
        assert(!values.isEmpty, "T-13c: progress 序列含值（L144 fileSize==0 ? 0.9 特判生效）")
        assert(values.last == 1.0, "T-13d: 最后值==1.0（L159 final，空文件也归 1.0）")
    }

    // ════════ 秒传组 T-14（G-1 验证）════════

    // ── T-14（动态）：秒传路径 progress 序列含修复后 1.0（G-1 验证，AC-③e/③d）──
    do {
        print("  ▶ T-14: instant-pass progress sequence contains 0.95 + 1.0 (G-1 verification)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_sl_t14")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "sl_vault_t14"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class T14Box: @unchecked Sendable {
            var superfileHits = 0
            var createHits = 0
            let lock = NSLock()
        }
        let box = T14Box()
        let pbox = ProgressBox()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                // block_list=[] → 秒传命中（L99 guard !missingSlices.isEmpty else）
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t14\",\"return_type\":1,\"block_list\":[]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                box.lock.lock(); box.superfileHits += 1; box.lock.unlock()
                let json = "{\"errno\":0,\"md5\":\"mock_t14\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createHits += 1; box.lock.unlock()
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/instant.txt"
                let json = "{\"errno\":0,\"fs_id\":70014,\"path\":\"\(reqPath)\",\"size\":4194305,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        // 两片文件 4194305B（=4MB+1）——秒传路径不实际读片，仅作 fileSize 上下文
        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_sl_t14_\(UUID().uuidString).bin")
        FileManager.default.createFile(atPath: tempUploadFile.path, contents: Data())
        if let handle = try? FileHandle(forWritingTo: tempUploadFile) {
            try? handle.truncate(atOffset: UInt64(4 * 1024 * 1024 + 1))
            try? handle.close()
        }
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/instant.txt", mode: .forceOverwrite, progress: { v in pbox.append(v) })
        } catch {
            threw = true
        }

        box.lock.lock(); let sf = box.superfileHits; let cr = box.createHits; box.lock.unlock()
        let values = pbox.snapshot()
        assert(!threw, "T-14a: 秒传路径不 throw（前置条件）")
        assert(sf == 0, "T-14b: superfile2 调用计数==0（秒传短路，跳过分片上传）")
        assert(cr == 1, "T-14c: create 调用计数==1（秒传后直接进入合并确认）")
        assert(values.contains(0.95), "T-14d: progress 序列含 0.95（L101 秒传 progress(0.95)）")
        assert(values.contains(1.0), "T-14e: progress 序列含 1.0（G-1 修复后 L111 progress(1.0)，AC-③d 闭合）")
        assert(values.last == 1.0, "T-14f: 最后值==1.0（G-1 修复验证）")
    }

    // ════════ 静态锚定组 T-15（vip_type 三触发刷新链，D-08）════════

    // ── T-15（静态 grep）：vip_type 三触发刷新链锚定（D-08，AC-④ 来源链，只读）──
    do {
        print("  ▶ T-15: static grep — vip_type three-trigger refresh chain anchored (D-08, AC-④)")
        var apiHasUinfo = false, apiHasVipType = false, storageHasCachedTier = false
        guard let apiSrc = try? String(contentsOfFile: apiClientPath, encoding: .utf8) else { throw SliceLoopTestFailure(description: "DEF-154: 源码不可读 \(apiClientPath)") }  // DEF-154
        // D-08 三触发之一：userInfo() 拉 vip_type（method=uinfo，L730）
        apiHasUinfo = apiSrc.contains("\"uinfo\"") || apiSrc.contains("value: \"uinfo\"")
        // vip_type → BaiduPanTier 映射入口（L734）
        apiHasVipType = apiSrc.contains("BaiduPanTier(vipType:")
        guard let storageSrc = try? String(contentsOfFile: storageClientPath, encoding: .utf8) else { throw SliceLoopTestFailure(description: "DEF-154: 源码不可读 \(storageClientPath)") }  // DEF-154
        // D-08 上传前升级：standard 档上传前尝试 cachedTier（L326-327）
        storageHasCachedTier = storageSrc.contains("api.cachedTier()")
        assert(apiHasUinfo, "T-15a: APIClient 含 'uinfo'（D-08 三触发之一：userInfo 拉 vip_type，L730）")
        assert(apiHasVipType, "T-15b: APIClient 含 'BaiduPanTier(vipType:'（vip_type→tier 映射入口，L734，AC-④ 来源链）")
        assert(storageHasCachedTier, "T-15c: StorageClient 含 'api.cachedTier()'（D-08 上传前升级触发点，L326-327）")
    }

    // ════════ partseq 参数组 T-16 ════════

    // ── T-16（动态）：partseq query 参数逐字正确（AC-①b）──
    do {
        print("  ▶ T-16: partseq query parameter verbatim correct (AC-①b)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_sl_t16")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "sl_vault_t16"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        final class T16Box: @unchecked Sendable {
            var superfileURLs: [String] = []
            let lock = NSLock()
        }
        let box = T16Box()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_t16\",\"return_type\":1,\"block_list\":[0,1,2]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                box.lock.lock(); box.superfileURLs.append(url); box.lock.unlock()
                let seq = Int(queryParam(of: url, name: "partseq")) ?? -1
                let json = "{\"errno\":0,\"md5\":\"md5_t16_\(seq)\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/t16.txt"
                let json = "{\"errno\":0,\"fs_id\":70016,\"path\":\"\(reqPath)\",\"size\":12582913,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeThreeSliceFile(prefix: "test_sl_t16")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/t16.txt", mode: .forceOverwrite, progress: { _ in })
        } catch {}

        box.lock.lock(); let urls = box.superfileURLs; box.lock.unlock()
        // 每个 superfile2 URL 含 partseq query 且值==当前片 seq（0/1/2 逐次匹配）
        let partseqs = urls.map { Int(queryParam(of: $0, name: "partseq")) ?? -1 }
        let allHavePartseq = urls.allSatisfy { queryParam(of: $0, name: "partseq") != "" }
        let allHaveMethodUpload = urls.allSatisfy { $0.contains("method=upload") }
        let allHaveTypeTmpfile = urls.allSatisfy { $0.contains("type=tmpfile") }
        let allHaveUploadid = urls.allSatisfy { queryParam(of: $0, name: "uploadid") != "" }
        assert(allHavePartseq, "T-16a: 每次 superfile2 请求 URL 含 partseq query 参数（AC-①b）")
        assert(partseqs == [0, 1, 2], "T-16b: partseq 值==当前片 seq（0/1/2 逐次匹配，AC-①b）")
        assert(allHaveMethodUpload && allHaveTypeTmpfile && allHaveUploadid, "T-16c: URL 含 method=upload + type=tmpfile + uploadid（superfile2 三固定参数）")
    }

    // ── 出口汇总 ──
    if failCount > 0 {
        print("❌ [BaiduPan-SliceLoop] FAILED: \(failCount) check(s) failed")
        fatalError("BaiduPan Slice-Loop regression failed: \(failCount) check(s)")
    } else {
        print("✅ [BaiduPan-SliceLoop] All T-1~T-16 checks passed")
    }
}

// MARK: - 共享捕获箱（3 片场景，superfile2 计数/partseq 序列/create body）

/// 3 片场景共享捕获箱：superfile2 partseq 序列 + create body 参数。
/// final class @unchecked Sendable + NSLock（同 Precreate CaptureBox 先例）。
final class Box3Slice: @unchecked Sendable {
    var superfileSeqs: [Int] = []
    var createBody: [String: String] = [:]
    let lock = NSLock()
}
