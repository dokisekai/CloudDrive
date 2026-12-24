//
//  BaiduPanCreateConfirmRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-A.2.3.3「合并确认接口」回归测试套件
//
//  锁定 BaiduPan create 合并确认（createFile，Upload.swift L293-330 区）的响应确认语义（分析 §7 T-1~T-10）：
//  - AC-③ D-03a：resp.path==请求路径校验——不等→serverError(412) 等同冲突走分叉，绝不静默覆盖；
//    双出口覆盖（秒传 L99-113 / 多片合并 L151-161）rename→412 动态锁（T-3/T-4）；
//    resp.path==nil→skip 维持 AD-30 R-1 裁决（T-5 动态行为锁）。
//  - AC-② G-1：resp.size 错位（截断/错位合并）→serverError(500) 永久失败保留 payload；nil→skip（T-6，AD-88 R-c）。
//  - AC-①c G-2：resp.fs_id nil/0→throw serverError(500)，防 bp-0 垃圾 ETag 入库（T-7，AD-88 R-c）。
//  - AC-④b：create errno=-8（幂等判重）→412「文件或目录已存在」崩溃重试安全通道（T-8）。
//  - AC-①/②/③ 正常路径防误伤：三字段全齐→ETag 三段精确（T-9）。
//  - AC-④a：Storage 出口 412 形态=Sync 层 isConflict 输入（T-10，R-b 零改动复用论证）。
//
//  夹具（AD-88 R-f）：MockBaiduPanURLProtocol（internal 同 target，BaiduPanRegression L24）
//  + 本文件 private makeMockSession 副本（教训 #86）+ 捕获箱（final class @unchecked Sendable + NSLock）
//  + bodyParams/queryParam 小工具（MoveRename L50-66 先例）+ makeClient（CreatePipeline L75-83 先例）。
//  键空间隔离（教训 #60）：每用例唯一 vaultID + 临时 db + defer 清理 db/wal/shm 三件套 + 临时文件 defer。
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
import CloudDriveStorage
import CloudDrivePersistence

private struct CreateConfirmTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：makeMockSession 为 BaiduPanRegression.swift 同名助手 private 文件私有、跨文件不可见
//（教训 #86：存在≠可见，套件内补本地副本）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - 请求解析小工具（MoveRename L50-66 先例，文件私有）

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

// MARK: - REQ001-A.2.3.3 Create Confirm Regression Suite

public func runBaiduPanCreateConfirmRegression() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running BaiduPan Create Confirm Regressions (REQ001-A.2.3.3)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件测试隔离（CreatePipeline L48 先例）
    BaiduPanTokenStore.clearInMemoryTokens()

    var failCount = 0
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [BaiduPan-CreateConfirm] PASSED: \(name)")
        } else {
            print("  ❌ [FAIL] [BaiduPan-CreateConfirm] FAILED: \(name)")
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

    /// 构造 standard 档 3 片临时文件（=3*4MB+1=12582913B，产生真 3 片循环，教训 #62：禁单片绕路；
    /// SliceLoop L132-141 先例——APFS 稀疏 truncate，mock 不校验内容）。
    func makeThreeSliceFile(prefix: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString).bin")
        FileManager.default.createFile(atPath: url.path, contents: Data())
        if let handle = try? FileHandle(forWritingTo: url) {
            try? handle.truncate(atOffset: UInt64(3 * 4 * 1024 * 1024 + 1))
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

    /// createIfAbsent exists 预探测未命中注入（meta→-9 / list→-9，CreatePipeline T-7 L252-261 先例）。
    /// 装在 handler 头部；命中后返回 false 让调用方继续编排后续端点。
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

    /// 捕获箱（AD-88 R-f：final class @unchecked Sendable + NSLock）。
    final class CaptureBox: @unchecked Sendable {
        var superfileHits = 0
        var locateuploadHits = 0
        var createHits = 0
        let lock = NSLock()
    }

    // 源码路径解析（CreatePipeline L86-89 / SliceLoop L174-178 先例）
    let testsDir = "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanCreateConfirmRegression.swift"
    let uploadPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient+Upload.swift")

    // ════════ 静态组 T-1 / T-2 / T-3s ════════

    // ── T-1（静态 grep）：C.4.1 resp.path 校验防回退（AC-③a，独立持有防单套件失效）──
    do {
        print("  ▶ T-1: static grep — post-create resp.path validation anchors (C.4.1 anti-regression)")
        guard let src = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw CreateConfirmTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        assert(src.contains("resp.path"),
               "T-1a: 含 'resp.path'（post-create 校验锚点一，AC-③a）")
        assert(src.contains("Server renamed to"),
               "T-1b: 含 'Server renamed to'（服务端改名检出文案，AC-③b）")
        assert(src.contains("statusCode: 412"),
               "T-1c: 含 'statusCode: 412'（不等→serverError(412) 等同冲突，D-03a）")
    }

    // ── T-2（静态 grep）：rtype=2/3 映射 + create body 六键锚定（AC-④/边界）──
    do {
        print("  ▶ T-2: static grep — rtype mapping + create body six keys anchored")
        guard let src = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw CreateConfirmTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        assert(src.contains("(mode == .createIfAbsent) ? 2 : 3"),
               "T-2a: rtype 映射保持 (createIfAbsent)?2:3（DEF-070/A.2.3.1 已验收，静态锚定防回退）")
        let sixKeys = ["\"path\": remotePath", "\"size\": String(size)", "\"isdir\": \"0\"",
                       "\"rtype\": String(rtype)", "\"uploadid\": uploadID", "\"block_list\": Self.jsonStringArray(blockList)"]
        let allKeys = sixKeys.allSatisfy { src.contains($0) }
        assert(allKeys,
               "T-2b: createFile body 六键 path/size/isdir/rtype/uploadid/block_list 全在场（与 precreate 逐字一致前提）")
    }

    // ── T-3s（静态 grep）：G-1/G-2 双守卫存在性（AC-②/AC-①c，AD-88 R-c 裁 A 生效）──
    do {
        print("  ▶ T-3s: static grep — G-1 size guard + G-2 fs_id guard anchors (AD-88 R-c)")
        guard let src = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw CreateConfirmTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        assert(src.contains("Server size mismatch"),
               "T-3s-a: 含 'Server size mismatch'（G-1 size 守卫锚串，AC-② 大小正确显式校验点）")
        assert(src.contains("Server returned no fs_id"),
               "T-3s-b: 含 'Server returned no fs_id'（G-2 fs_id 守卫锚串，AC-①c 防 bp-0 垃圾 ETag）")
    }

    // ════════ 动态组 ════════

    // T-3 捕获的 error 共享给 T-10 做 isConflict 形态判定
    var t3Caught: Error?

    // ── T-3（动态）：多片合并出口 rename→412（AC-③e 补覆盖，L151-161 出口）──
    do {
        print("  ▶ T-3: multi-slice merge exit rename — errno=0 + path≠request → 412")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_cc_t3")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "cc_vault_t3"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        let box = CaptureBox()
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let pf = notFoundPreflight(url)
            if pf.matched { return (ok200(request), pf.json) }
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_cc_t3\",\"return_type\":1,\"block_list\":[0,1,2]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                box.lock.lock(); box.locateuploadHits += 1; box.lock.unlock()
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                box.lock.lock(); box.superfileHits += 1; box.lock.unlock()
                let seq = queryParam(of: url, name: "partseq")
                let json = "{\"errno\":0,\"md5\":\"md5_cc_t3_s\(seq)\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createHits += 1; box.lock.unlock()
                // errno=0 但 resp.path≠请求路径（服务端擅自重命名，中文文件名一例，AC-③b）；
                // fs_id 非 0 保证 G-2 守卫放行、size==请求 size 保证 G-1 不误伤——path≠ 先行触发 412。
                let json = "{\"errno\":0,\"fs_id\":70003,\"path\":\"/apps/CloudDrive/merge3 (冲突副本).txt\",\"size\":12582913,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeThreeSliceFile(prefix: "test_cc_t3")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/merge3.txt", mode: .createIfAbsent, progress: { _ in })
        } catch {
            t3Caught = error
        }
        box.lock.lock(); let sf = box.superfileHits; box.lock.unlock()
        assert(sf == 3, "T-3a: superfile2 计数==3（全片上传完成才合并，12582913B 真 3 片循环，教训 #62）")
        assert(t3Caught != nil, "T-3b: 多片出口 rename 场景 → uploadFile 抛出（D-03a post-create 校验）")
    }

    // ── T-4（动态）：秒传出口 rename→412（AC-③e 补覆盖，L99-113 出口）──
    do {
        print("  ▶ T-4: instant-upload exit rename — errno=0 + path≠request → 412")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_cc_t4")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "cc_vault_t4"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        let box = CaptureBox()
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let pf = notFoundPreflight(url)
            if pf.matched { return (ok200(request), pf.json) }
            if url.contains("method=precreate") {
                // block_list=[] → 秒传命中（L99 guard !missingSlices.isEmpty else 直通 createFile）
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_cc_t4\",\"return_type\":1,\"block_list\":[]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                box.lock.lock(); box.locateuploadHits += 1; box.lock.unlock()
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                box.lock.lock(); box.superfileHits += 1; box.lock.unlock()
                let json = "{\"errno\":0,\"md5\":\"md5_cc_t4\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createHits += 1; box.lock.unlock()
                let json = "{\"errno\":0,\"fs_id\":70004,\"path\":\"/apps/CloudDrive/instant_renamed.txt\",\"size\":1024,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeSmallFile(prefix: "test_cc_t4")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var caught: Error?
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/instant.txt", mode: .createIfAbsent, progress: { _ in })
        } catch {
            caught = error
        }
        box.lock.lock()
        let sf = box.superfileHits, lu = box.locateuploadHits, cr = box.createHits
        box.lock.unlock()
        assert(sf == 0, "T-4a: superfile2 计数==0（秒传短路，跳过分片上传）")
        assert(lu == 0, "T-4b: locateupload 计数==0（秒传短路不取上传域名）")
        assert(cr == 1, "T-4c: create 计数==1（秒传后直接进入合并确认）")
        var is412 = false
        if let se = caught as? StorageError, case .serverError(let code, _) = se, code == 412 {
            is412 = true
        }
        assert(is412, "T-4d: 秒传出口 rename → serverError(412)（D-03a，AC-③e 双出口覆盖）")
    }

    // ── T-5（动态）：resp.path==nil→skip 不误伤（AC-③d，AD-30 R-1/AD-88 R-a 行为锁）──
    do {
        print("  ▶ T-5: resp.path==nil → skip validation, no throw (AD-30 R-1 behavior lock)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_cc_t5")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "cc_vault_t5"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let pf = notFoundPreflight(url)
            if pf.matched { return (ok200(request), pf.json) }
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_cc_t5\",\"return_type\":1,\"block_list\":[]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                // path 字段缺席（畸形响应，AD-30 R-1：nil→skip 信任 errno==0）；
                // fs_id/size/mtime 在场（size==请求 1024 保证 G-1 nil-skip 侧不误伤）
                let json = "{\"errno\":0,\"fs_id\":33445566,\"size\":1024,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeSmallFile(prefix: "test_cc_t5")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        var etag: String?
        do {
            etag = try await client.uploadFile(localURL: tempUploadFile, to: "/nilpath.txt", mode: .createIfAbsent, progress: { _ in })
        } catch {
            threw = true
        }
        assert(!threw, "T-5a: resp.path==nil → skip 不 throw（AD-30 R-1 裁决行为锁，信任 errno==0）")
        assert(etag?.hasPrefix("\"bp-") == true, "T-5b: 返回 QUOTED bp- 前缀合成 ETag（上传成功确认，A.2.10 同步）")
        let fsidSeg = etag?.components(separatedBy: "-").dropFirst().first
        assert(fsidSeg != nil && fsidSeg != "0", "T-5c: ETag fs_id 段非 '0'（G-2 守卫后 bp-0 垃圾 ETag 永不产出，实际 \(fsidSeg ?? "nil")）")
    }

    // ── T-6（动态）：resp.size≠请求 size→throw serverError(500)（AC-②，G-1 守卫验证，AD-88 R-c）──
    do {
        print("  ▶ T-6: resp.size mismatch → serverError(500); size==nil → skip (AD-88 R-c)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_cc_t6")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "cc_vault_t6"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let pf = notFoundPreflight(url)
            if pf.matched { return (ok200(request), pf.json) }
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_cc_t6\",\"return_type\":1,\"block_list\":[]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/unknown.txt"
                if reqPath.hasSuffix("mismatch.txt") {
                    // errno=0 + path==请求 + fs_id 在场 + size=512≠请求 1024（截断/错位合并，G-1 捕获场景）
                    let json = "{\"errno\":0,\"fs_id\":66666,\"path\":\"\(reqPath)\",\"size\":512,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                    return (ok200(request), json)
                }
                // nil-skip 侧：size 字段缺席（继承 AD-30 R-1 口径：校验类字段 nil→skip）
                let json = "{\"errno\":0,\"fs_id\":66667,\"path\":\"\(reqPath)\",\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeSmallFile(prefix: "test_cc_t6")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)

        // T-6a/b：size 错位 → throw serverError(500)
        var caught: Error?
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/mismatch.txt", mode: .createIfAbsent, progress: { _ in })
        } catch {
            caught = error
        }
        assert(caught != nil, "T-6a: resp.size=512≠请求 1024 → uploadFile 抛出（G-1「大小正确」显式校验）")
        var is500 = false
        var not412 = true
        if let se = caught as? StorageError, case .serverError(let code, _) = se {
            is500 = (code == 500)
            not412 = (code != 412)
        }
        assert(is500 && not412,
               "T-6b: 为 serverError(500) 且 !=412（协议违反非冲突语义：永久失败保留 payload，绝不走分叉保留垃圾副本，AD-88 R-c）")

        // T-6c：size 字段缺席（nil）→ skip 不误伤
        var threwNil = false
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/nilskip.txt", mode: .createIfAbsent, progress: { _ in })
        } catch {
            threwNil = true
        }
        assert(!threwNil, "T-6c: resp.size==nil → skip 不 throw（nil-skip 继承 AD-30 R-1 口径，校验类字段缺席不误伤）")
    }

    // ── T-7（动态）：resp.fs_id nil→throw serverError(500)（AC-①c，G-2 守卫验证，AD-88 R-c）──
    do {
        print("  ▶ T-7: resp.fs_id absent → serverError(500), no bp-0 garbage ETag (AD-88 R-c)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_cc_t7")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "cc_vault_t7"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let pf = notFoundPreflight(url)
            if pf.matched { return (ok200(request), pf.json) }
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_cc_t7\",\"return_type\":1,\"block_list\":[]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                // errno=0 + path==请求 + size==1024 在场，fs_id 字段缺席（数据类必需字段缺失，G-2 捕获场景）
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/nofsid.txt"
                let json = "{\"errno\":0,\"path\":\"\(reqPath)\",\"size\":1024,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeSmallFile(prefix: "test_cc_t7")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var caught: Error?
        var etag: String?
        do {
            etag = try await client.uploadFile(localURL: tempUploadFile, to: "/nofsid.txt", mode: .createIfAbsent, progress: { _ in })
        } catch {
            caught = error
        }
        assert(caught != nil, "T-7a: resp.fs_id 缺席 → uploadFile 抛出（G-2 数据类必需字段 nil→throw，防 bp-0 静默吞）")
        var is500 = false
        if let se = caught as? StorageError, case .serverError(let code, _) = se, code == 500 {
            is500 = true
        }
        assert(is500, "T-7b: 为 serverError(500)（永久失败 fail-closed，非 ?? 0 垃圾兜底）")
        assert(etag == nil, "T-7c: 无 bp- ETag 返回（bp-0 垃圾 ETag 不入库，合成 ETag 消费链零污染）")
    }

    // ── T-8（动态）：create errno=-8→412 幂等通道（AC-④b 崩溃重试安全）──
    do {
        print("  ▶ T-8: create errno=-8 → 412 idempotent channel (crash-retry safe)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_cc_t8")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "cc_vault_t8"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let pf = notFoundPreflight(url)
            if pf.matched { return (ok200(request), pf.json) }
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_cc_t8\",\"return_type\":1,\"block_list\":[]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                // errno=-8「文件或目录已存在」：预探测未命中（崩溃重试竞态）+服务端幂等判重；
                // formPOST L206 throwIfFailed 先验 errno→Support L213→L297 map→412（block_list 相同幂等成功语义）
                let json = "{\"errno\":-8,\"errmsg\":\"文件或目录已存在\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeSmallFile(prefix: "test_cc_t8")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var caught: Error?
        do {
            _ = try await client.uploadFile(localURL: tempUploadFile, to: "/idempotent.txt", mode: .createIfAbsent, progress: { _ in })
        } catch {
            caught = error
        }
        assert(caught != nil, "T-8a: create errno=-8（预探测未命中+服务端幂等判重）→ uploadFile 抛出（崩溃重试安全：不产重复文件）")
        var is412 = false
        var msgPrefix = false
        if let se = caught as? StorageError, case .serverError(let code, let msg) = se {
            is412 = (code == 412)
            msgPrefix = msg.hasPrefix("文件或目录已存在")
        }
        assert(is412, "T-8b: 为 serverError(412)（formPOST throwIfFailed→Support errno 驱动通道，isConflict==true 对接分叉链）")
        assert(msgPrefix, "T-8c: message 含「文件或目录已存在」前缀（AD-30 R-2 前缀限定判定，禁宽泛匹配）")
    }

    // ── T-9（动态）：正常路径防误伤（AC-①/②/③ 全绿路径，ETag 三段精确）──
    do {
        print("  ▶ T-9: normal path — all fields present → no throw, ETag exact")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_cc_t9")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "cc_vault_t9"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        let box = CaptureBox()
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let pf = notFoundPreflight(url)
            if pf.matched { return (ok200(request), pf.json) }
            if url.contains("method=precreate") {
                let json = "{\"errno\":0,\"uploadid\":\"mock_up_cc_t9\",\"return_type\":1,\"block_list\":[0,1,2]}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=locateupload") {
                box.lock.lock(); box.locateuploadHits += 1; box.lock.unlock()
                let json = "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("superfile2") {
                box.lock.lock(); box.superfileHits += 1; box.lock.unlock()
                let seq = queryParam(of: url, name: "partseq")
                let json = "{\"errno\":0,\"md5\":\"md5_cc_t9_s\(seq)\"}".data(using: .utf8)!
                return (ok200(request), json)
            }
            if url.contains("method=create") {
                box.lock.lock(); box.createHits += 1; box.lock.unlock()
                // 全绿：errno=0 + path==请求路径（原样回传）+ size==12582913 + fs_id=693789892866840 + mtime 在场
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? "/apps/CloudDrive/normal3.txt"
                let json = "{\"errno\":0,\"fs_id\":693789892866840,\"path\":\"\(reqPath)\",\"size\":12582913,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                return (ok200(request), json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = makeThreeSliceFile(prefix: "test_cc_t9")
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var threw = false
        var etag: String?
        do {
            etag = try await client.uploadFile(localURL: tempUploadFile, to: "/normal3.txt", mode: .createIfAbsent, progress: { _ in })
        } catch {
            threw = true
        }
        box.lock.lock(); let sf = box.superfileHits, cr = box.createHits; box.lock.unlock()
        assert(!threw, "T-9a: 全绿路径（path==+size==+fs_id 在场）→ 不 throw（防误伤：G-1/G-2/D-03a 三校验全放行）")
        assert(etag == "\"bp-693789892866840-12582913-1700000000\"",
               "T-9b: ETag==\"bp-693789892866840-12582913-1700000000\" 三段精确（QUOTED A.2.10 同步，实际 \(etag ?? "nil")）")
        assert(sf == 3, "T-9c: superfile2 计数==3（3 片循环完整执行）")
        assert(cr == 1, "T-9d: create 计数==1（合并确认单次调用）")
    }

    // ── T-10（动态）：T-3 捕获 error 的 isConflict 形态判定（AC-④a 通道实证，C.4.1 T-7 尾段同型）──
    do {
        print("  ▶ T-10: T-3 error isConflict form — StorageError.serverError(412) == Sync isConflict input")
        var isConflictForm = false
        if let se = t3Caught as? StorageError, case .serverError(let code, _) = se, code == 412 {
            isConflictForm = true
        }
        assert(isConflictForm,
               "T-10: 多片 rename error 为 StorageError.serverError(412)（Storage 出口 412 形态即 Sync 层 isConflict 输入，Execution L24-26 链语义闭环，R-b 零改动复用）")
    }

    // ── 出口汇总 ──
    if failCount > 0 {
        print("❌ [BaiduPan-CreateConfirm] FAILED: \(failCount) check(s) failed")
        fatalError("BaiduPan CreateConfirm regression failed: \(failCount) check(s)")
    } else {
        print("✅ [BaiduPan-CreateConfirm] All T-1~T-10 checks passed (30 assertions)")
    }
}
