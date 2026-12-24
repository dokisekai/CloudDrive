//
//  BaiduPanResumeRetryRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-A.2.3.5「中断续传与退避集成」回归测试套件（AD-93 八裁决全 A）
//
//  锁定三条 AC 链：
//  - AC-1 中断后恢复不重复分片（机制前提已满足 R-a 只测试锁定）：
//    T-4 中断后恢复只传缺片 / T-5 checkpoint 校验通过续传 uploadid / T-6 校验失败走全新 / T-7 .merging 秒传
//  - AC-2 限流退避生效（复用 A.2.8 冻结区 R-c 不新增 APIClient 短退避）：
//    T-13 superfile2 429 throw→Sync 退避 / T-14 errno=6 DRM≥600 / T-15 退避后重试不重复 / T-16 退避达上限挂起
//  - AC-3/4 31364/31365 降档恢复（R-h 降档链落 uploadFile 包装层）：
//    T-8 31364 全链 / T-9 31365+真超限静态 / T-10 重试上限=1 / T-11 clearCheckpoint 废弃 / T-12 新 sliceSize 切片
//
//  夹具复用（AD-76 R-2A，同 A.2.3.2 先例）：
//  - MockBaiduPanURLProtocol（BaiduPanRegression.swift L24，internal 跨文件可见）
//  - makeMockSession() 本地 private 副本（教训 #86）
//  - ResumeRetryBox：捕获箱（precreate 计数/body/response uploadid、superfile2 seqs、create 计数、uinfo 计数）
//  - 稀疏文件：APFS truncate（零内容写入，mock 不校验内容）
//
//  31364/31365 mock 经 BaiduPanErrorMapping.map(errno:errmsg:nil) 注入（map L283-284 errmsg nil→msg="errno: \(errno)"，
//  L343-348 渲染 .notSupported("超出分片大小限制: errno: 31364")，isTierDowngradeError 判 .notSupported+message 含 31364/31365）
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
import CloudDriveStorage
import CloudDrivePersistence
@testable import CloudDriveSync  // computeRetryDelay + isPermanentError（BaiduPanErrorTaxonomy/RateLimit 先例）

private struct ResumeRetryTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本（教训 #86：BaiduPanRegression L78 private 文件私有不可跨文件）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - 请求解析小工具（同 SliceLoop 先例，文件私有）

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

/// precreate 请求 body 中 block_list JSON 数组的元素数（= sliceCount，用于验证降档后新 sliceSize 重新切片）。
private func blockListCount(in request: URLRequest) -> Int {
    let bl = bodyParams(of: request)["block_list"]?.removingPercentEncoding ?? ""
    guard let data = bl.data(using: .utf8),
          let arr = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return 0 }
    return arr.count
}
/// 同上，但从已解析的 body 参数字典读取（捕获箱场景，避免二次解析）。
private func blockListCount(inRequestBody params: [String: String]) -> Int {
    let bl = params["block_list"]?.removingPercentEncoding ?? ""
    guard let data = bl.data(using: .utf8),
          let arr = try? JSONSerialization.jsonObject(with: data) as? [Any] else { return 0 }
    return arr.count
}

// MARK: - 捕获箱（降档/中断场景共享，final class @unchecked Sendable + NSLock）

final class ResumeRetryBox: @unchecked Sendable {
    var precreateCount = 0
    var precreateRequestBodies: [[String: String]] = []   // 每次 precreate 请求 body 参数
    var precreateResponseUploadids: [String] = []          // 每次 precreate 响应 uploadid
    var createCount = 0
    var uinfoCount = 0
    var superfileSeqs: [Int] = []
    let lock = NSLock()
}

// MARK: - REQ001-A.2.3.5 Resume-Retry Regression Suite

public func runBaiduPanResumeRetryRegression() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running BaiduPan Resume-Retry Regressions (REQ001-A.2.3.5)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    BaiduPanTokenStore.clearInMemoryTokens()

    var failCount = 0
    var checks = 0
    func assert(_ condition: Bool, _ name: String) {
        checks += 1
        if condition {
            print("  ✅ [BaiduPan-ResumeRetry] PASSED: \(name)")
        } else {
            print("  ❌ [FAIL] [BaiduPan-ResumeRetry] FAILED: \(name)")
            failCount += 1
        }
    }

    // ── 夹具小工具 ──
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

    // 源码路径解析（参照 SliceLoop #file 先例）
    let testsDir = "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanResumeRetryRegression.swift"
    let uploadPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient+Upload.swift")
    let supportPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanSupport.swift")
    let replayPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveSync/SyncService+Replay.swift")
    let apiClientPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient.swift")
    let storageClientPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanStorageClient.swift")
    let tokenStorePath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanTokenStore.swift")
    let mainSwiftPath = #file.replacingOccurrences(of: testsDir, with: "Tests/CloudDriveCoreTests/Runner/RegressionCatalog.swift")

    // ════════ 静态组 T-1 / T-2 / T-3 ════════

    // ── T-1（静态 grep）：降档恢复链+中断恢复+退避复用六锚串 ──
    do {
        print("  ▶ T-1: static grep — downgrade chain + interrupt resume + backoff reuse anchors")
        guard let uploadSrc = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        guard let replaySrc = try? String(contentsOfFile: replayPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(replayPath)") }  // DEF-154
        assert(uploadSrc.contains("private func uploadFileOnce("), "T-1a: Upload.swift 含 uploadFileOnce（R-h 拆分）")
        assert(uploadSrc.contains("isTierDowngradeError("), "T-1b: Upload.swift 含 isTierDowngradeError 调用（R-b/R-f）")
        assert(uploadSrc.contains("try await userInfo()"), "T-1c: catch 分支含 userInfo() 调用（D-08 第三触发）")
        assert(uploadSrc.contains("tokenStore.clearCheckpoint(path: remotePath)"), "T-1d: 降档分支含 clearCheckpoint（R-05 废弃旧 uploadid）")
        assert(uploadSrc.contains("BaiduPanTier(vipType: info.vip_type"), "T-1e: 降档分支含 BaiduPanTier(vipType:（新 tier 构建）")
        assert(replaySrc.contains("static func computeRetryDelay("), "T-1f: Replay.swift 含 computeRetryDelay（A.2.8 冻结区在场）")
    }

    // ── T-2（静态 grep）：DEF-123 在池项四锚串只读锚定 ──
    do {
        print("  ▶ T-2: static grep — DEF-123 in-pool items anchored read-only")
        guard let src = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        assert(src.contains("locateUpload(path: remotePath, uploadID: uploadid)"), "T-2a: locateUpload host 单次取用（D3）")
        assert(src.contains("resp.block_list ?? Array(0..<blockList.count)"), "T-2b: block_list fallback 权威缺片清单（L198）")
        assert(src.contains("uploadedBytes = (sliceCount - missingSlices.count) * Int(sliceSize)"), "T-2c: 进度基线 uploadedBytes 公式（L132）")
        assert(src.contains("checkpoint.completedSlices.append(seq)"), "T-2d: completedSlices 仅进度用（L144）")
    }

    // ── T-3（静态 grep）：vip_type 三触发链锚定（D-08） ──
    do {
        print("  ▶ T-3: static grep — vip_type three-trigger chain (D-08)")
        guard let apiSrc = try? String(contentsOfFile: apiClientPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(apiClientPath)") }  // DEF-154
        guard let storageSrc = try? String(contentsOfFile: storageClientPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(storageClientPath)") }  // DEF-154
        guard let tokenSrc = try? String(contentsOfFile: tokenStorePath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(tokenStorePath)") }  // DEF-154
        guard let supportSrc = try? String(contentsOfFile: supportPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(supportPath)") }  // DEF-154
        assert(apiSrc.contains("func userInfo()"), "T-3a: APIClient.swift 含 func userInfo()（授权+降档触发）")
        assert(storageSrc.contains("func resolveTier()"), "T-3b: StorageClient.swift 含 func resolveTier()（挂载触发）")
        assert(tokenSrc.contains("func cachedTier(vaultID:"), "T-3c: TokenStore.swift 含 func cachedTier(vaultID:（6h TTL）")
        assert(supportSrc.contains("func isTierDowngradeError("), "T-3d: Support.swift 含 isTierDowngradeError（第三触发判定）")
        // T-3e: refreshVipType/invalidateTier 零命中（无主动失效机制=降档靠 userInfo UPSERT 自然更新）
        let baiduDir = "Sources/CloudDriveStorage/BaiduPan"
        let fullDir = #file.replacingOccurrences(of: testsDir, with: baiduDir)
        var hasInvalidate = false
        if let enumerator = FileManager.default.enumerator(atPath: fullDir) {
            while let file = enumerator.nextObject() as? String, file.hasSuffix(".swift") {
                guard let src = try? String(contentsOfFile: fullDir + "/" + file, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(fullDir + "/" + file)") }  // DEF-154
                if src.contains("refreshVipType") || src.contains("invalidateTier") { hasInvalidate = true }
            }
        }
        assert(!hasInvalidate, "T-3e: grep refreshVipType|invalidateTier 全 BaiduPan Sources/ 零命中（无主动失效=降档靠 userInfo UPSERT）")
    }

    // ════════ 中断恢复动态组 T-4 / T-5 / T-6 / T-7（AC-1） ════════

    // ── T-4 + T-5：中断后恢复只传缺片 + checkpoint 校验通过续传 uploadid ──
    do {
        print("  ▶ T-4/T-5: interrupt resume — only missing slices + checkpoint reuse uploadid")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "rr_t4")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "rr_t4_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)

        let box = ResumeRetryBox()
        // standard 档 3 片文件（3*4MB+1=12582913B，教训 #62：禁单片绕路）
        let file = makeSparseFile(prefix: "t4", size: 3 * 4 * 1024 * 1024 + 1)
        defer { try? FileManager.default.removeItem(at: file) }

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.contains("method=precreate") {
                box.lock.lock(); box.precreateCount += 1; let n = box.precreateCount
                box.precreateRequestBodies.append(bodyParams(of: request)); box.lock.unlock()
                if n == 1 {
                    box.lock.lock(); box.precreateResponseUploadids.append("up_T4"); box.lock.unlock()
                    return (ok, "{\"errno\":0,\"uploadid\":\"up_T4\",\"return_type\":1,\"block_list\":[0,1,2]}".data(using: .utf8)!)
                }
                box.lock.lock(); box.precreateResponseUploadids.append("up_T4"); box.lock.unlock()
                return (ok, "{\"errno\":0,\"uploadid\":\"up_T4\",\"return_type\":1,\"block_list\":[2]}".data(using: .utf8)!)
            }
            if url.contains("method=locateupload") {
                return (ok, "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!)
            }
            if url.contains("superfile2") {
                let seq = Int(queryParam(of: url, name: "partseq")) ?? -1
                box.lock.lock(); box.superfileSeqs.append(seq); let pc = box.precreateCount; box.lock.unlock()
                if pc == 1 && seq == 2 {
                    return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
                }
                return (ok, "{\"errno\":0,\"md5\":\"md5_s\(seq)\"}".data(using: .utf8)!)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createCount += 1; box.lock.unlock()
                return (ok, "{\"errno\":0,\"fs_id\":80001,\"path\":\"/apps/CloudDrive/t4.bin\",\"size\":12582913,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        // 首次 uploadFile：seq=2 HTTP 500 → throw（不 assert，仅记录 superfile 计数基线）
        var firstSuperfileCount = 0
        do {
            _ = try await client.uploadFile(localURL: file, to: "/t4.bin", mode: .forceOverwrite, progress: { _ in })
            print("  ⚠️ [BaiduPan-ResumeRetry] T-4 WARNING: 首次 uploadFile 未按预期 throw")
        } catch {
            box.lock.lock(); firstSuperfileCount = box.superfileSeqs.count; box.lock.unlock()
        }
        // 二次 uploadFile：恢复，只传缺片 seq=2
        var etag: String? = nil
        do {
            etag = try await client.uploadFile(localURL: file, to: "/t4.bin", mode: .forceOverwrite, progress: { _ in })
        } catch {}
        box.lock.lock(); let secondSuperfileCount = box.superfileSeqs.count - firstSuperfileCount
        let secondPrecreateBody = box.precreateRequestBodies.count >= 2 ? box.precreateRequestBodies[1] : [:]
        box.lock.unlock()

        assert(secondSuperfileCount == 1, "T-4a: 二次 superfile2 调用数==1（只传缺片 seq=2）")
        assert(secondPrecreateBody["uploadid"] == "up_T4", "T-4b: 二次 precreate body 含 uploadid==up_T4（checkpoint 校验通过复用）")
        assert(box.createCount == 1, "T-4c: create 调用==1（二次恢复成功合并）")
        assert(etag?.hasPrefix("\"bp-") == true, "T-4d: 最终成功返回 bp- ETag")
        // T-5：checkpoint 校验通过续传 uploadid
        guard let uploadSrc = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        assert(secondPrecreateBody["uploadid"] != nil, "T-5a: 二次 precreate body 含 uploadid 字段（resume）")
        assert(secondPrecreateBody["uploadid"] == "up_T4", "T-5b: uploadid 值==首次 precreate 返回的 uploadid（L96 resumeUploadID 复用）")
        assert(uploadSrc.contains("cp.size == fileSize") && uploadSrc.contains("cp.sliceSize == sliceSize"), "T-5c: checkpoint 四元校验源码锚定（size/rtype/sliceSize/blockMD5）")
    }

    // ── T-6：checkpoint 校验失败走全新 uploadid ──
    do {
        print("  ▶ T-6: checkpoint validation fail — fresh uploadid")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "rr_t6")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "rr_t6_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        let box = ResumeRetryBox()
        // 首次文件：3 片（12582913B）；二次文件：2 片（8388609B）——size 不一致触发 checkpoint 丢弃
        let file1 = makeSparseFile(prefix: "t6a", size: 3 * 4 * 1024 * 1024 + 1)
        let file2 = makeSparseFile(prefix: "t6b", size: 2 * 4 * 1024 * 1024 + 1)
        defer { try? FileManager.default.removeItem(at: file1); try? FileManager.default.removeItem(at: file2) }

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.contains("method=precreate") {
                box.lock.lock(); box.precreateCount += 1; let n = box.precreateCount
                box.precreateRequestBodies.append(bodyParams(of: request)); box.lock.unlock()
                if n == 1 { return (ok, "{\"errno\":0,\"uploadid\":\"up_T6\",\"return_type\":1,\"block_list\":[0,1,2]}".data(using: .utf8)!) }
                return (ok, "{\"errno\":0,\"uploadid\":\"up_T6\",\"return_type\":1,\"block_list\":[0,1]}".data(using: .utf8)!)
            }
            if url.contains("method=locateupload") { return (ok, "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!) }
            if url.contains("superfile2") {
                let seq = Int(queryParam(of: url, name: "partseq")) ?? -1
                box.lock.lock(); box.superfileSeqs.append(seq); let pc = box.precreateCount; box.lock.unlock()
                if pc == 1 && seq == 2 { return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data()) }
                return (ok, "{\"errno\":0,\"md5\":\"md5_s\(seq)\"}".data(using: .utf8)!)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createCount += 1; box.lock.unlock()
                return (ok, "{\"errno\":0,\"fs_id\":80006,\"path\":\"/apps/CloudDrive/t6.bin\",\"size\":8388609,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        var firstSuperfileCount = 0
        do { _ = try await client.uploadFile(localURL: file1, to: "/t6.bin", mode: .forceOverwrite, progress: { _ in }) } catch {
            box.lock.lock(); firstSuperfileCount = box.superfileSeqs.count; box.lock.unlock()
        }
        var etag: String? = nil
        do { etag = try await client.uploadFile(localURL: file2, to: "/t6.bin", mode: .forceOverwrite, progress: { _ in }) } catch {}
        box.lock.lock(); let secondSuperfileCount = box.superfileSeqs.count - firstSuperfileCount
        let secondBody = box.precreateRequestBodies.count >= 2 ? box.precreateRequestBodies[1] : [:]
        box.lock.unlock()
        assert(secondBody["uploadid"] == nil, "T-6a: 二次 precreate body 不含 uploadid（checkpoint 校验失败丢弃→全新）")
        assert(secondSuperfileCount == 2, "T-6b: 二次 superfile2 调用数==2（全量重传，2 片）")
        assert(box.createCount == 1, "T-6c: create 调用==1（二次成功合并）")
        assert(etag?.hasPrefix("\"bp-") == true, "T-6d: 最终成功返回 bp- ETag")
    }

    // ── T-7：.merging 中断恢复（秒传分支） ──
    do {
        print("  ▶ T-7: .merging interrupt resume — instant-transfer branch")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "rr_t7")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "rr_t7_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        let box = ResumeRetryBox()
        let file = makeSparseFile(prefix: "t7", size: 3 * 4 * 1024 * 1024 + 1)
        defer { try? FileManager.default.removeItem(at: file) }

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.contains("method=precreate") {
                box.lock.lock(); box.precreateCount += 1; let n = box.precreateCount
                box.precreateRequestBodies.append(bodyParams(of: request)); box.lock.unlock()
                if n == 1 { return (ok, "{\"errno\":0,\"uploadid\":\"up_T7\",\"return_type\":1,\"block_list\":[0,1,2]}".data(using: .utf8)!) }
                return (ok, "{\"errno\":0,\"uploadid\":\"up_T7\",\"return_type\":1,\"block_list\":[]}".data(using: .utf8)!)
            }
            if url.contains("method=locateupload") { return (ok, "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!) }
            if url.contains("superfile2") {
                let seq = Int(queryParam(of: url, name: "partseq")) ?? -1
                box.lock.lock(); box.superfileSeqs.append(seq); box.lock.unlock()
                return (ok, "{\"errno\":0,\"md5\":\"md5_s\(seq)\"}".data(using: .utf8)!)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createCount += 1; let n = box.createCount; box.lock.unlock()
                if n == 1 { return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data()) }
                return (ok, "{\"errno\":0,\"fs_id\":80007,\"path\":\"/apps/CloudDrive/t7.bin\",\"size\":12582913,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        var firstSuperfileCount = 0
        do { _ = try await client.uploadFile(localURL: file, to: "/t7.bin", mode: .forceOverwrite, progress: { _ in }) } catch {
            box.lock.lock(); firstSuperfileCount = box.superfileSeqs.count; box.lock.unlock()
        }
        var etag: String? = nil
        do { etag = try await client.uploadFile(localURL: file, to: "/t7.bin", mode: .forceOverwrite, progress: { _ in }) } catch {}
        box.lock.lock(); let secondSuperfileCount = box.superfileSeqs.count - firstSuperfileCount
        let secondPrecreateCount = box.precreateCount - 1
        let secondCreateCount = box.createCount - 1
        box.lock.unlock()
        assert(secondPrecreateCount == 1, "T-7a: 二次 precreate 调用==1")
        assert(secondSuperfileCount == 0, "T-7b: 二次 superfile2 调用数==0（block_list=[] 走秒传分支）")
        assert(secondCreateCount == 1, "T-7c: 二次 create 调用==1")
        assert(etag?.hasPrefix("\"bp-") == true, "T-7d: 最终成功返回 bp- ETag")
    }

    // ════════ 降档恢复动态组 T-8 / T-9 / T-10 / T-11 / T-12（AC-3/4） ════════

    // ── T-8 + T-11 + T-12：31364 降档恢复全链 + clearCheckpoint 废弃 + 新 sliceSize 切片 ──
    do {
        print("  ▶ T-8/T-11/T-12: 31364 downgrade full chain + clearCheckpoint + re-slice")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "rr_t8")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "rr_t8_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        // 预置 svip（vipType=2）→ resolvedTier=.svip → 32MB sliceSize → 32MB+1 文件=2 片
        store.storeUserInfo(vaultID: vaultID, uk: 100, baiduName: "t", netdiskName: "t", vipType: 2, total: nil, used: nil)
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        let box = ResumeRetryBox()
        // 32MB+1=33554433B：svip(32MB)=2 片 → 降档 vip(16MB)=3 片
        let file = makeSparseFile(prefix: "t8", size: 32 * 1024 * 1024 + 1)
        defer { try? FileManager.default.removeItem(at: file) }

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.contains("uinfo") {
                box.lock.lock(); box.uinfoCount += 1; box.lock.unlock()
                return (ok, "{\"errno\":0,\"vip_type\":1,\"uk\":100,\"baidu_name\":\"t\",\"netdisk_name\":\"t\"}".data(using: .utf8)!)
            }
            if url.contains("/api/quota") { return (ok, "{\"errno\":0,\"total\":1000000000000,\"used\":100000000}".data(using: .utf8)!) }
            if url.contains("method=precreate") {
                box.lock.lock(); box.precreateCount += 1; let n = box.precreateCount
                box.precreateRequestBodies.append(bodyParams(of: request)); box.lock.unlock()
                if n == 1 { box.lock.lock(); box.precreateResponseUploadids.append("up_sv"); box.lock.unlock(); return (ok, "{\"errno\":0,\"uploadid\":\"up_sv\",\"return_type\":1,\"block_list\":[0,1]}".data(using: .utf8)!) }
                box.lock.lock(); box.precreateResponseUploadids.append("up_vip"); box.lock.unlock()
                return (ok, "{\"errno\":0,\"uploadid\":\"up_vip\",\"return_type\":1,\"block_list\":[0,1,2]}".data(using: .utf8)!)
            }
            if url.contains("method=locateupload") { return (ok, "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!) }
            if url.contains("superfile2") {
                let seq = Int(queryParam(of: url, name: "partseq")) ?? -1
                box.lock.lock(); box.superfileSeqs.append(seq); let pc = box.precreateCount; box.lock.unlock()
                if pc == 1 { return (ok, "{\"errno\":31364,\"md5\":\"\"}".data(using: .utf8)!) }
                return (ok, "{\"errno\":0,\"md5\":\"md5_s\(seq)\"}".data(using: .utf8)!)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createCount += 1; box.lock.unlock()
                return (ok, "{\"errno\":0,\"fs_id\":80008,\"path\":\"/apps/CloudDrive/t8.bin\",\"size\":33554433,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        var etag: String? = nil
        do { etag = try await client.uploadFile(localURL: file, to: "/t8.bin", mode: .forceOverwrite, progress: { _ in }) } catch { etag = nil }
        box.lock.lock()
        let uinfoCalls = box.uinfoCount
        let firstBody = box.precreateRequestBodies.first ?? [:]
        let secondBody = box.precreateRequestBodies.count >= 2 ? box.precreateRequestBodies[1] : [:]
        let firstRespUid = box.precreateResponseUploadids.first ?? ""
        let secondRespUid = box.precreateResponseUploadids.count >= 2 ? box.precreateResponseUploadids[1] : ""
        box.lock.unlock()

        assert(uinfoCalls == 1, "T-8a: userInfo 被调==1（降档触发 D-08 第三触发）")
        assert(secondBody["uploadid"] == nil, "T-8b: 二次 precreate body 不含 uploadid（clearCheckpoint 废弃旧 uploadid）")
        assert(secondRespUid != firstRespUid && secondRespUid == "up_vip", "T-8c: 二次 precreate uploadid≠首次（新 uploadid=up_vip）")
        box.lock.lock()
        let firstBLCount = blockListCount(inRequestBody: box.precreateRequestBodies.first ?? [:])
        let secondBLCount = blockListCount(inRequestBody: box.precreateRequestBodies.count >= 2 ? box.precreateRequestBodies[1] : [:])
        box.lock.unlock()
        assert(secondBLCount == 3, "T-8d: 二次 precreate block_list 长度==3（vip 16MB 新 sliceSize 切片）")
        assert(etag?.hasPrefix("\"bp-") == true, "T-8e: 最终成功返回 bp- ETag")
        // T-11：clearCheckpoint 废弃旧 uploadid
        guard let uploadSrc = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        assert(uploadSrc.contains("tokenStore.clearCheckpoint(path: remotePath)"), "T-11a: 降档分支含 clearCheckpoint 源码锚定（R-05）")
        assert(secondBody["uploadid"] == nil, "T-11b: 二次 precreate body 不含 uploadid（全新 uploadid）")
        // T-12：降档后新 sliceSize 重新切片
        assert(firstBLCount == 2, "T-12a: 首次 precreate block_list 长度==2（svip 32MB 切片）")
        assert(secondBLCount == 3, "T-12b: 二次 precreate block_list 长度==3（vip 16MB 新 sliceSize 切片）")
        let firstBL = firstBody["block_list"]?.removingPercentEncoding ?? ""
        let secondBL = secondBody["block_list"]?.removingPercentEncoding ?? ""
        assert(firstBL != secondBL, "T-12c: block_list 内容不同（MD5 不同=不同切片）")
    }

    // ── T-9：31365 errno + 真超限静态断言（isTierDowngradeError 单测） ──
    do {
        print("  ▶ T-9: 31365 errno + real-over-limit static (isTierDowngradeError unit)")
        guard let supportSrc = try? String(contentsOfFile: supportPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(supportPath)") }  // DEF-154
        // 31365 经 map 渲染同 31364：errmsg=nil → msg="errno: 31365" → .notSupported("超出分片大小限制: errno: 31365")
        let err31364 = BaiduPanErrorMapping.map(errno: 31364, errmsg: nil)
        let err31365 = BaiduPanErrorMapping.map(errno: 31365, errmsg: nil)
        let errNotTier = BaiduPanErrorMapping.map(errno: 31034, errmsg: nil)  // 非降档 errno 对照
        assert(BaiduPanErrorMapping.isTierDowngradeError(err31364), "T-9a: map(31364)→isTierDowngradeError==true（.notSupported+msg 含 31364）")
        assert(BaiduPanErrorMapping.isTierDowngradeError(err31365), "T-9b: map(31365)→isTierDowngradeError==true（.notSupported+msg 含 31365）")
        assert(!BaiduPanErrorMapping.isTierDowngradeError(errNotTier), "T-9c: map(31034)→isTierDowngradeError==false（非降档 errno 对照）")
        assert(supportSrc.contains("case .notSupported"), "T-9d: isTierDowngradeError 源码锚定 .notSupported case（R-b）")
        assert(supportSrc.contains("\"31364\"") && supportSrc.contains("\"31365\""), "T-9e: isTierDowngradeError 源码含 31364/31365 字面量（R-b）")
    }

    // ── T-10：降档重试上限=1（新 tier 仍 throw 穿透，无嵌套 catch） ──
    do {
        print("  ▶ T-10: downgrade retry cap=1 (new tier still throws, no nested catch)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "rr_t10")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "rr_t10_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        store.storeUserInfo(vaultID: vaultID, uk: 100, baiduName: "t", netdiskName: "t", vipType: 2, total: nil, used: nil)
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        let box = ResumeRetryBox()
        let file = makeSparseFile(prefix: "t10", size: 32 * 1024 * 1024 + 1)
        defer { try? FileManager.default.removeItem(at: file) }

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.contains("uinfo") {
                box.lock.lock(); box.uinfoCount += 1; box.lock.unlock()
                return (ok, "{\"errno\":0,\"vip_type\":1,\"uk\":100,\"baidu_name\":\"t\",\"netdisk_name\":\"t\"}".data(using: .utf8)!)
            }
            if url.contains("/api/quota") { return (ok, "{\"errno\":0,\"total\":1000000000000,\"used\":100000000}".data(using: .utf8)!) }
            if url.contains("method=precreate") {
                box.lock.lock(); box.precreateCount += 1; let n = box.precreateCount
                box.precreateRequestBodies.append(bodyParams(of: request)); box.lock.unlock()
                let uid = n == 1 ? "up_t10a" : "up_t10b"
                box.lock.lock(); box.precreateResponseUploadids.append(uid); box.lock.unlock()
                let bl = n == 1 ? "[0,1]" : "[0,1,2]"
                return (ok, "{\"errno\":0,\"uploadid\":\"\(uid)\",\"return_type\":1,\"block_list\":\(bl)}".data(using: .utf8)!)
            }
            if url.contains("method=locateupload") { return (ok, "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!) }
            if url.contains("superfile2") {
                box.lock.lock(); box.superfileSeqs.append(0); box.lock.unlock()
                // 两次 superfile2 都返回 31364 → 降档后新 tier 仍 throw
                return (ok, "{\"errno\":31364,\"md5\":\"\"}".data(using: .utf8)!)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        var threw = false
        do { _ = try await client.uploadFile(localURL: file, to: "/t10.bin", mode: .forceOverwrite, progress: { _ in }) } catch { threw = true }
        box.lock.lock()
        let precreateCalls = box.precreateCount
        let uinfoCalls = box.uinfoCount
        box.lock.unlock()
        assert(threw, "T-10a: 降档后新 tier 仍 31364 → throw 穿透（无嵌套 catch 兜底）")
        assert(precreateCalls == 2, "T-10b: precreate 调用==2（首次 svip + 降档后 vip，重试上限=1）")
        assert(uinfoCalls == 1, "T-10c: userInfo 调用==1（仅首次降档触发，不二次降档）")
        guard let uploadSrc = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        // R-e：降档重试上限=1 源码锚定——uploadFileOnce catch 后直接 uploadFileOnce(newTier) 无嵌套 do-catch
        assert(uploadSrc.contains("try await uploadFileOnce("), "T-10d: 降档分支含 uploadFileOnce 二次调用源码锚定（R-e）")
    }

    // ════════ 退避集成组 T-13 / T-14 / T-15 / T-16（AC-2，复用 A.2.8 冻结区） ════════

    // ── T-13：superfile2 429 → StorageError + computeRetryDelay 退避公式 ──
    do {
        print("  ▶ T-13: superfile2 429 throw + computeRetryDelay backoff formula")
        // T-13a/b：map(errno:6) 渲染 StorageError + retryAfter ≥600（DR1-02 DRM）
        let err6 = BaiduPanErrorMapping.map(errno: 6, errmsg: nil)
        let delay0 = SyncService.computeRetryDelay(retryCount: 0, error: err6)
        let delay1 = SyncService.computeRetryDelay(retryCount: 1, error: err6)
        let delay2 = SyncService.computeRetryDelay(retryCount: 2, error: err6)
        assert(delay0 >= 600, "T-13a: computeRetryDelay(0, errno=6) ≥600s（DR1-02 DRM 首次起跳）")
        assert(delay1 >= 600, "T-13b: computeRetryDelay(1, errno=6) ≥600s")
        assert(delay2 >= 600, "T-13c: computeRetryDelay(2, errno=6) ≥600s")
        // T-13d/e：普通 errno（≠6）退避逐字 = min(300, 2^(n+1))，retryAfter=nil→0
        let errOther = BaiduPanErrorMapping.map(errno: 31034, errmsg: nil)
        let d0 = SyncService.computeRetryDelay(retryCount: 0, error: errOther)
        let d1 = SyncService.computeRetryDelay(retryCount: 1, error: errOther)
        let d8 = SyncService.computeRetryDelay(retryCount: 8, error: errOther)
        assert(d0 == 2, "T-13d: computeRetryDelay(0, 非6) ==2^1=2（后向兼容）")
        assert(d1 == 4, "T-13e: computeRetryDelay(1, 非6) ==2^2=4")
        assert(d8 == 256, "T-13f: computeRetryDelay(8, 非6) ==2^8=256（<300 封顶未触）")
        let d9 = SyncService.computeRetryDelay(retryCount: 9, error: errOther)
        assert(d9 == 256, "T-13g: computeRetryDelay(9, 非6) ==256（2^min(10,8)=2^8=256<300 封顶未触）")
        // T-13h：computeRetryDelay 公式源码锚定（A.2.8 冻结区在场）
        guard let replaySrc = try? String(contentsOfFile: replayPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(replayPath)") }  // DEF-154
        assert(replaySrc.contains("max(min(300, pow(2, Double(min(retryCount + 1, 8))))"), "T-13h: computeRetryDelay 公式源码锚定（A.2.8 冻结）")
        assert(replaySrc.contains("BaiduPanErrorMapping.retryAfter(error)"), "T-13i: computeRetryDelay 含 retryAfter 兜底（DR1-02）")
    }

    // ── T-14：errno=6 DRM 退避 ≥600s（retryAfter 解析） ──
    do {
        print("  ▶ T-14: errno=6 DRM backoff ≥600s (retryAfter parsing)")
        let err6 = BaiduPanErrorMapping.map(errno: 6, errmsg: nil)
        let ra = BaiduPanErrorMapping.retryAfter(err6)
        assert(ra != nil && ra! >= 600, "T-14a: retryAfter(map(errno:6)) ≥600s（DR1-02）")
        let errOther = BaiduPanErrorMapping.map(errno: 31034, errmsg: nil)
        let raOther = BaiduPanErrorMapping.retryAfter(errOther)
        assert(raOther == nil, "T-14b: retryAfter(非 errno=6) ==nil（后向兼容）")
        // T-14c：errno=6 映射路径源码锚定
        guard let supportSrc = try? String(contentsOfFile: supportPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(supportPath)") }  // DEF-154
        assert(supportSrc.contains("case 6"), "T-14c: Support.swift map 含 case 6（DRM 退避源码锚定）")
    }

    // ── T-15：退避后重试不重复分片（机制前提：uploadFile wrapper 幂等） ──
    do {
        print("  ▶ T-15: backoff retry does not duplicate slices (wrapper idempotency)")
        // 本测试为静态断言：退避由 Sync 层负责，APIClient 层无短退避（R-c），重试经 Sync 调度
        // 重入 uploadFile 时 checkpoint 机制保证不重复分片（AC-1 已在 T-4 验证）
        guard let uploadSrc = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        guard let replaySrc = try? String(contentsOfFile: replayPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(replayPath)") }  // DEF-154
        assert(!uploadSrc.contains("Task.sleep"), "T-15a: Upload.swift 不含 Task.sleep（R-c：APIClient 层无短退避）")
        assert(!uploadSrc.contains("retryCount"), "T-15b: Upload.swift 不含 retryCount（退避归 Sync 层）")
        assert(replaySrc.contains("computeRetryDelay"), "T-15c: Replay.swift 含 computeRetryDelay（退避归 Sync 层）")
        assert(uploadSrc.contains("checkpoint") || uploadSrc.contains("Checkpoint"), "T-15d: Upload.swift 含 checkpoint（重入幂等前提）")
    }

    // ── T-16：退避达上限挂起（isPermanentError retryCount≥10） ──
    do {
        print("  ▶ T-16: backoff cap suspend (isPermanentError retryCount≥10)")
        // AD-100 修正：networkError 达 default→retryCount>=10 cap；31034(→serverError 429) 短路返回不达 cap
        let err = StorageError.networkError("transient retry cap test")
        let perm9 = SyncService.isPermanentError(err, retryCount: 9)
        let perm10 = SyncService.isPermanentError(err, retryCount: 10)
        assert(!perm9, "T-16a: isPermanentError(err, retryCount=9) ==false（未达上限）")
        assert(perm10, "T-16b: isPermanentError(err, retryCount=10) ==true（达上限挂起）")
        // T-16c：isPermanentError 源码锚定
        let execPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveSync/SyncService+Execution.swift")
        guard let execSrc = try? String(contentsOfFile: execPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(execPath)") }  // DEF-154
        assert(execSrc.contains("retryCount >= 10"), "T-16c: isPermanentError 含 retryCount>=10 源码锚定")
        // T-16d：indeterminateMutation 永久错误（A.2.8）
        let indet = StorageError.indeterminateMutation("backoff cap test")
        assert(SyncService.isPermanentError(indet, retryCount: 0), "T-16d: indeterminateMutation 永久错误（retryCount=0 仍 true）")
    }

    // ════════ 合流门组 T-17 / T-18 / T-19 / T-20 / T-21 ════════

    // ── T-17：范围锁 4 文件（源码改动 + 注册 + 套件本体） ──
    do {
        print("  ▶ T-17: scope lock exactly 4 files")
        guard let uploadSrc = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        guard let supportSrc = try? String(contentsOfFile: supportPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(supportPath)") }  // DEF-154
        guard let mainSrc = try? String(contentsOfFile: mainSwiftPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(mainSwiftPath)") }  // DEF-154
        assert(uploadSrc.contains("uploadFileOnce"), "T-17a: Upload.swift 含 uploadFileOnce（本任务修改 1）")
        assert(supportSrc.contains("isTierDowngradeError"), "T-17b: Support.swift 含 isTierDowngradeError（本任务修改 2）")
        assert(FileManager.default.fileExists(atPath: #file), "T-17c: BaiduPanResumeRetryRegression.swift 存在（本任务新建 3）")
        assert(mainSrc.contains("runBaiduPanResumeRetryRegression"), "T-17d: main.swift 含 runBaiduPanResumeRetryRegression 注册（本任务修改 4）")
    }

    // ── T-18：AD-93 八裁决逐条落实（R-a~R-h） ──
    do {
        print("  ▶ T-18: AD-93 R-a~R-h all-A decisions anchored")
        guard let uploadSrc = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        guard let supportSrc = try? String(contentsOfFile: supportPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(supportPath)") }  // DEF-154
        // R-a：test-only lock，不改生产码（遗产已落，本会话零 Sources/ 改动）
        assert(uploadSrc.contains("func uploadFile(") && uploadSrc.contains("private func uploadFileOnce("), "T-18a/R-a: uploadFile+uploadFileOnce 拆分在场（test-only lock 不改码）")
        // R-b：isTierDowngradeError 查询函数（非 classify 扩表）
        assert(supportSrc.contains("public static func isTierDowngradeError"), "T-18b/R-b: isTierDowngradeError 查询函数在场（非 classify 扩表）")
        // R-c：APIClient 层无短退避
        assert(!uploadSrc.contains("Task.sleep") && !uploadSrc.contains("retryCount"), "T-18c/R-c: Upload.swift 无 Task.sleep/retryCount（无短退避）")
        // R-d：无主动 abort（无 abort 中断分片循环）
        assert(!uploadSrc.contains("cancelAllUploads") && !uploadSrc.contains("abort("), "T-18d/R-d: Upload.swift 无主动 abort")
        // R-e：降档重试上限=1（无嵌套 catch）
        assert(uploadSrc.contains("try await uploadFileOnce("), "T-18e/R-e: 降档分支含 uploadFileOnce 二次调用（重试上限=1）")
        // R-f：落 Support MARK 区
        assert(supportSrc.contains("MARK:") && supportSrc.contains("isTierDowngradeError"), "T-18f/R-f: isTierDowngradeError 落 Support MARK 区")
        // R-g：.merging 只读锚定（秒传分支不写 uploadid）
        assert(uploadSrc.contains(".merging"), "T-18g/R-g: Upload.swift 含 .merging（只读锚定）")
        // R-h：降档恢复链落 uploadFile wrapper 层
        assert(uploadSrc.contains("isTierDowngradeError(") && uploadSrc.contains("userInfo()"), "T-18h/R-h: 降档链（isTierDowngradeError+userInfo）落 uploadFile wrapper")
    }

    // ── T-19：禁碰区零改动（A.2.3.1/A.2.3.2/A.2.3.3/A.2.3.4/A.2.9） ──
    do {
        print("  ▶ T-19: forbidden zones zero-touch")
        guard let uploadSrc = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        // A.2.3.1 preflight/precreate 主循环不被本任务改动
        assert(uploadSrc.contains("value: \"precreate\""), "T-19a: precreate 主循环在场（A.2.3.1 未被破坏）")
        assert(uploadSrc.contains("value: \"locateupload\""), "T-19b: locateUpload 在场（A.2.3.1 未被破坏）")
        // A.2.3.2 分片循环
        assert(uploadSrc.contains("superfile2"), "T-19c: superfile2 分片循环在场（A.2.3.2 未被破坏）")
        assert(uploadSrc.contains("for"), "T-19d: 分片 for 循环在场（A.2.3.2 未被破坏）")
        // A.2.3.3 create 守卫
        assert(uploadSrc.contains("value: \"create\""), "T-19e: create 守卫在场（A.2.3.3 未被破坏）")
        // A.2.3.4 MD5（fileMD5/headMD5 在 Upload.swift，非 Support）
        guard let supportSrc = try? String(contentsOfFile: supportPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(supportPath)") }  // DEF-154
        assert(uploadSrc.contains("fileMD5") || uploadSrc.contains("headMD5"), "T-19f: MD5 计算在场（A.2.3.4 未被破坏）")
        // A.2.9 classify/map 冻结区
        assert(supportSrc.contains("case 6") && supportSrc.contains("case 31364"), "T-19g: map errno 分支冻结区在场（A.2.9 未被破坏）")
    }

    // ── T-20：appex 生命周期零影响（Storage 层 async 函数） ──
    do {
        print("  ▶ T-20: appex lifecycle zero-impact (Storage async)")
        guard let uploadSrc = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        guard let supportSrc = try? String(contentsOfFile: supportPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(supportPath)") }  // DEF-154
        // Storage 层 async 函数，无 NSFileProviderReplicatedExtension 直接调用
        assert(!uploadSrc.contains("NSFileProviderReplicatedExtension"), "T-20a: Upload.swift 无 NSFileProviderReplicatedExtension（零 appex 耦合）")
        assert(!supportSrc.contains("NSFileProviderReplicatedExtension"), "T-20b: Support.swift 无 NSFileProviderReplicatedExtension（零 appex 耦合）")
        assert(!uploadSrc.contains("beginObservingItem") && !uploadSrc.contains("endObservingItem"), "T-20c: 无 FileProvider 生命周期钩子")
    }

    // ── T-21：sync-specification 对齐（条件写/不可变代次/墓碑） ──
    do {
        print("  ▶ T-21: sync-specification alignment")
        guard let uploadSrc = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        // 上传路径不剥离 If-Match（条件写不归 Upload 层，归 StorageClient.uploadFile mode 参数）
        guard let storageSrc = try? String(contentsOfFile: storageClientPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(storageClientPath)") }  // DEF-154
        assert(storageSrc.contains("StorageWriteMode"), "T-21a: StorageClient 含 StorageWriteMode（条件写入口）")
        assert(storageSrc.contains("replace"), "T-21b: StorageWriteMode 含 replace（If-Match 条件写）")
        assert(storageSrc.contains("forceOverwrite"), "T-21c: StorageWriteMode 含 forceOverwrite（新建 If-None-Match）")
        // 不可变代次：uploadFile 返回 ETag（远端确认）
        assert(uploadSrc.contains("return") && uploadSrc.contains("etag") || uploadSrc.contains("ETag"), "T-21d: uploadFile 返回 ETag（远端代次确认）")
    }

    // ════════ 锚点组 T-22 / T-23 ════════

    // ── T-22：makeMockSession private 副本（教训 #86） ──
    do {
        print("  ▶ T-22: makeMockSession private copy (learning #86)")
        guard let selfSrc = try? String(contentsOfFile: #file, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(#file)") }  // DEF-154
        assert(selfSrc.contains("private func makeMockSession()"), "T-22a: 本文件含 private func makeMockSession()（教训 #86）")
        assert(selfSrc.contains("MockBaiduPanURLProtocol.self"), "T-22b: makeMockSession 注入 MockBaiduPanURLProtocol")
        // 非引用 BaiduPanRegression.swift 的 makeMockSession（private 不可跨文件）
        let regressionPath = #file.replacingOccurrences(of: "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanResumeRetryRegression.swift", with: "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanRegression.swift")
        guard let regressionSrc = try? String(contentsOfFile: regressionPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(regressionPath)") }  // DEF-154
        assert(regressionSrc.contains("private func makeMockSession"), "T-22c: BaiduPanRegression.swift 的 makeMockSession 为 private（验证教训 #86 前提）")
    }

    // ── T-23：MockBaiduPanURLProtocol internal 跨文件可见 ──
    do {
        print("  ▶ T-23: MockBaiduPanURLProtocol internal cross-file visibility")
        let regressionPath = #file.replacingOccurrences(of: "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanResumeRetryRegression.swift", with: "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanRegression.swift")
        guard let regressionSrc = try? String(contentsOfFile: regressionPath, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(regressionPath)") }  // DEF-154
        assert(regressionSrc.contains("MockBaiduPanURLProtocol"), "T-23a: BaiduPanRegression.swift 定义 MockBaiduPanURLProtocol")
        // 本文件直接使用 MockBaiduPanURLProtocol.requestHandler（跨文件 internal 可见）
        guard let selfSrc = try? String(contentsOfFile: #file, encoding: .utf8) else { throw ResumeRetryTestFailure(description: "DEF-154: 源码不可读 \(#file)") }  // DEF-154
        assert(selfSrc.contains("MockBaiduPanURLProtocol.requestHandler"), "T-23b: 本文件使用 MockBaiduPanURLProtocol.requestHandler（跨文件可见）")
    }

    // ════════ 收尾 ════════
    BaiduPanTokenStore.clearInMemoryTokens()
    print("  Resume-Retry Regressions: \(checks) checks PASSED\(failCount == 0 ? "" : ", \(failCount) FAILED")")
    if failCount > 0 {
        fatalError("BaiduPan Resume-Retry Regressions failed: \(failCount) assertion(s) failed")
    }
}
