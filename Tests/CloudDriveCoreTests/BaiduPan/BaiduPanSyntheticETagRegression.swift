//
//  BaiduPanSyntheticETagRegression.swift
//  CloudDriveTestsRunner
//
//  REQ001-A.2.10（锚点 G-C.1）：BaiduPanSyntheticETag struct 落地 + 三写入点格式统一 + 测试锁定。
//
//  覆盖（AD-109 全采纳推荐 / analysis §7 T-1~T-12）：
//  - T-1~T-4：struct 解析器 init?(string:)（三段全齐否则 nil；目录 bp-dir- 不入 struct R-7A）
//  - T-5~T-6：stringValue 产出（QUOTED dash 三段）+ 经 mutationETag 强 ETag 校验通过
//  - T-7~T-8：createFile 返回 QUOTED + == struct.stringValue（走真实 uploadFile→createFile L377 路径）
//  - T-9：三写入点全等（枚举落库==上传回写==meta 探测，同 mock fs_id/size/mtime）
//  - T-10：GAP-1 核心——连续两次 modify 同一文件无假性 412（.replace expectedETag==currentETag 均 QUOTED）
//  - T-11~T-12：md5 不参与 ETag 防回退（AD-92 G-4 复用：静态 readSource + 动态 mock create 含 md5 字段）
//
//  夹具三铁律（learnings #60/#62/#86）：
//  ① MockBaiduPanURLProtocol（internal 同 target，BaiduPanRegression L24）+ 本文件 private makeMockSession 副本（#86）
//  ② vault 键空间隔离前缀 a210_
//  ③ per-test tempDB + defer 清理 db/wal/shm 三件套 + 临时文件 defer
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
@testable import CloudDriveStorage
import CloudDrivePersistence

private struct SyntheticETagTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：makeMockSession 为 BaiduPanRegression.swift 同名助手 private 文件私有、跨文件不可见
//（教训 #86：存在≠可见，套件内补本地副本，同 Integrity/CreateConfirm 先例）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - 请求解析小工具（同 Integrity L54-64 / CreateConfirm L46-62 先例，文件私有）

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

private func ok200(_ request: URLRequest) -> HTTPURLResponse {
    HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
}

// MARK: - REQ001-A.2.10 SyntheticETag Regression Suite

public func runBaiduPanSyntheticETagRegression() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running BaiduPan SyntheticETag Regressions (REQ001-A.2.10, 12 checks)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件测试隔离（Integrity L101 先例）
    BaiduPanTokenStore.clearInMemoryTokens()

    var failCount = 0
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [BaiduPan-SyntheticETag] PASSED: \(name)")
        } else {
            print("  ❌ [FAIL] [BaiduPan-SyntheticETag] FAILED: \(name)")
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

    /// 构造全端点 mock handler（秒传路径 + 文件始终存在）。
    /// 处理 precreate（秒传 block_list=[]）、create（返回 fs_id/size/mtime/path [+可选 md5]）、
    /// search/list/meta（返回文件元数据，供 currentETag / remoteFileProbe / listDirectory 查询）。
    func makeHandler(
        fileName: String, fsID: UInt64, size: UInt64, mtime: UInt64, md5InResponse: String? = nil
    ) -> ((URLRequest) throws -> (HTTPURLResponse, Data)) {
        let fileRemotePath = "/apps/CloudDrive/\(fileName)"
        return { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                return (ok200(request), "{\"errno\":0,\"uploadid\":\"mock_up\",\"return_type\":1,\"block_list\":[]}".data(using: .utf8)!)
            }
            if url.contains("method=create") {
                let p = bodyParams(of: request)
                let reqPath = p["path"] ?? fileRemotePath
                var json = "{\"errno\":0,\"fs_id\":\(fsID),\"path\":\"\(reqPath)\",\"size\":\(size),\"mtime\":\(mtime),\"isdir\":0"
                if let md5 = md5InResponse { json += ",\"md5\":\"\(md5)\"" }
                json += "}"
                return (ok200(request), json.data(using: .utf8)!)
            }
            if url.contains("method=search") || url.contains("method=list") || url.contains("method=meta") {
                let json = "{\"errno\":0,\"list\":[{\"fs_id\":\(fsID),\"path\":\"\(fileRemotePath)\",\"server_filename\":\"\(fileName)\",\"size\":\(size),\"isdir\":0,\"server_mtime\":\(mtime)}],\"has_more\":0}"
                return (ok200(request), json.data(using: .utf8)!)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
    }

    // 源码路径解析（T-11 readSource 用，同 Integrity L182-184 先例）
    let testsDir = "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanSyntheticETagRegression.swift"
    let uploadPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient+Upload.swift")

    // ════════ T-1~T-4：struct 解析器 init?(string:) ════════

    // ── T-1：解析成功三段精确（R-6A dash+引号格式）──
    do {
        print("  ▶ T-1: parser success — three segments exact (R-6A dash+quoted)")
        let e = BaiduPanSyntheticETag(string: "\"bp-693789892866840-1024-1700000000\"")
        assert(e != nil && e!.fsID == 693789892866840 && e!.size == 1024 && e!.serverMtime == 1700000000,
               "T-1: 解析 \"bp-693789892866840-1024-1700000000\" 成功，fsID/size/serverMtime 三段精确")
    }

    // ── T-2：无引号→nil（防格式漂移）──
    do {
        print("  ▶ T-2: parser reject — unquoted returns nil")
        assert(BaiduPanSyntheticETag(string: "bp-693789892866840-1024-1700000000") == nil,
               "T-2: 无引号 bp-693789892866840-1024-1700000000 → nil（强 ETag 必须首尾引号）")
    }

    // ── T-3：仅两段→nil（三段全齐否则 nil）──
    do {
        print("  ▶ T-3: parser reject — two segments returns nil")
        assert(BaiduPanSyntheticETag(string: "\"bp-693789892866840-1024\"") == nil,
               "T-3: 仅两段 \"bp-693789892866840-1024\" → nil（三段全齐否则 nil）")
    }

    // ── T-4：目录格式 bp-dir→nil（R-7A 目录不入 struct）──
    do {
        print("  ▶ T-4: parser reject — directory format bp-dir returns nil (R-7A)")
        assert(BaiduPanSyntheticETag(string: "\"bp-dir-20002\"") == nil,
               "T-4: 目录格式 \"bp-dir-20002\" → nil（R-7A 目录 ETag 不入 struct）")
    }

    // ════════ T-5~T-6：stringValue 产出 + 强 ETag 校验 ════════

    // ── T-5：stringValue == QUOTED dash 三段精确 ──
    do {
        print("  ▶ T-5: stringValue exact — QUOTED dash three segments")
        assert(BaiduPanSyntheticETag(fsID: 693789892866840, size: 1024, serverMtime: 1700000000).stringValue
               == "\"bp-693789892866840-1024-1700000000\"",
               "T-5: stringValue == \"bp-693789892866840-1024-1700000000\"（QUOTED + dash + 三段精确）")
    }

    // ── T-6：stringValue 经 mutationETag(required:true) 校验通过不抛 412 ──
    do {
        print("  ▶ T-6: stringValue passes mutationETag strong ETag format check")
        let sv = BaiduPanSyntheticETag(fsID: 693789892866840, size: 1024, serverMtime: 1700000000).stringValue
        var mutationOk = false
        do { _ = try StorageContentVerification.mutationETag(sv, required: true); mutationOk = true } catch {}
        assert(mutationOk,
               "T-6: stringValue 经 mutationETag(required:true) 校验通过（首尾引号+内部无引号+无控制字符，不抛 412）")
    }

    // ════════ T-7~T-8：createFile 返回 QUOTED + == struct.stringValue（GAP-1 修正验证）════════

    // ── T-7：createFile 返回 hasPrefix("\"bp-") + hasSuffix("\"")（QUOTED，GAP-1 修正核心）──
    do {
        print("  ▶ T-7: createFile returns QUOTED ETag (hasPrefix \\\"bp- + hasSuffix \\\")")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "a210_t7")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        try store.saveAuthorized(vaultID: "a210_t7", appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        MockBaiduPanURLProtocol.requestHandler = makeHandler(fileName: "etag_quoted.txt", fsID: 693789892866840, size: 1024, mtime: 1700000000)

        let tempFile = makeSmallFile(prefix: "a210_t7")
        defer { try? FileManager.default.removeItem(at: tempFile) }
        let client = makeClient(vaultID: "a210_t7", session: mockSession, store: store)
        var threw = false
        var etag: String?
        do { etag = try await client.uploadFile(localURL: tempFile, to: "/etag_quoted.txt", mode: .forceOverwrite, progress: { _ in }) } catch { threw = true }
        assert(!threw && etag?.hasPrefix("\"bp-") == true && etag?.hasSuffix("\"") == true,
               "T-7: createFile 返回 hasPrefix(\\\"bp-) + hasSuffix(\\\")（QUOTED，GAP-1 修正核心，实际 \(etag ?? "nil")）")
    }

    // ── T-8：createFile 返回值 == struct.stringValue 全等（三写入点统一经 struct，R-1B/R-2A）──
    do {
        print("  ▶ T-8: createFile return == struct.stringValue exact equality")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "a210_t8")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        try store.saveAuthorized(vaultID: "a210_t8", appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        MockBaiduPanURLProtocol.requestHandler = makeHandler(fileName: "struct_eq.txt", fsID: 693789892866840, size: 1024, mtime: 1700000000)

        let tempFile = makeSmallFile(prefix: "a210_t8")
        defer { try? FileManager.default.removeItem(at: tempFile) }
        let client = makeClient(vaultID: "a210_t8", session: mockSession, store: store)
        var threw = false
        var etag: String?
        do { etag = try await client.uploadFile(localURL: tempFile, to: "/struct_eq.txt", mode: .forceOverwrite, progress: { _ in }) } catch { threw = true }
        let expected = BaiduPanSyntheticETag(fsID: 693789892866840, size: 1024, serverMtime: 1700000000).stringValue
        assert(!threw && etag == expected,
               "T-8: createFile 返回值 == struct.stringValue 全等（三写入点统一经 struct，R-1B/R-2A，实际 \(etag ?? "nil")）")
    }

    // ════════ T-9：三写入点格式一致（枚举落库==上传回写==meta 探测，GAP-1 闭合）════════

    // ── T-9：listDirectory etag + uploadFile etag + remoteFileProbe etag 三值全等 ──
    do {
        print("  ▶ T-9: three write-point equality (list == upload == probe, same mock fs_id/size/mtime)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "a210_t9")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        try store.saveAuthorized(vaultID: "a210_t9", appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        MockBaiduPanURLProtocol.requestHandler = makeHandler(fileName: "three_way.txt", fsID: 693789892866840, size: 1024, mtime: 1700000000)

        let tempFile = makeSmallFile(prefix: "a210_t9")
        defer { try? FileManager.default.removeItem(at: tempFile) }
        let client = makeClient(vaultID: "a210_t9", session: mockSession, store: store)

        // 写入点 2：上传回写（createFile L377 → struct.stringValue QUOTED）
        var uploadThrew = false
        var uploadEtag: String?
        do { uploadEtag = try await client.uploadFile(localURL: tempFile, to: "/three_way.txt", mode: .forceOverwrite, progress: { _ in }) } catch { uploadThrew = true }

        // 写入点 1：枚举落库（listDirectory → synthesizedETag → struct QUOTED）
        var listThrew = false
        var listEtag: String?
        do {
            let items = try await client.listDirectory(path: "/")
            listEtag = items.first(where: { $0.path == "/three_way.txt" })?.etag
        } catch { listThrew = true }

        // 写入点 3：meta 预探测（remoteFileProbe → synthesizedETag → struct QUOTED）
        var probeThrew = false
        var probeEtag: String?
        do {
            if let probe = try await client.remoteFileProbe(path: "/three_way.txt") { probeEtag = probe.etag }
        } catch { probeThrew = true }

        assert(!uploadThrew && !listThrew && !probeThrew
               && uploadEtag != nil && listEtag != nil && probeEtag != nil
               && uploadEtag == listEtag && listEtag == probeEtag,
               "T-9: 枚举落库 etag==上传回写 etag==探测 etag 三值全等（GAP-1 闭合，upload=\(uploadEtag ?? "nil") list=\(listEtag ?? "nil") probe=\(probeEtag ?? "nil")）")
    }

    // ════════ T-10：GAP-1 核心——连续两次 modify 无假性 412 ════════

    // ── T-10：modify1(.replace expectedETag=QUOTED)→不抛412→etag1(QUOTED)→modify2(.replace expectedETag=etag1)→不抛412 ──
    do {
        print("  ▶ T-10: two consecutive modifies no false 412 (GAP-1 core)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "a210_t10")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        try store.saveAuthorized(vaultID: "a210_t10", appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        MockBaiduPanURLProtocol.requestHandler = makeHandler(fileName: "gap1.txt", fsID: 693789892866840, size: 1024, mtime: 1700000000)

        let tempFile = makeSmallFile(prefix: "a210_t10")
        defer { try? FileManager.default.removeItem(at: tempFile) }
        let client = makeClient(vaultID: "a210_t10", session: mockSession, store: store)

        // 步骤 1：枚举落库获取 baseline QUOTED etag（模拟 Sync 枚举写入 sync_items.etag）
        let items = try await client.listDirectory(path: "/")
        guard let listedQUOTED = items.first(where: { $0.path == "/gap1.txt" })?.etag else {
            assert(false, "T-10: 枚举未返回 gap1.txt（夹具异常）")
            return
        }

        // 步骤 2：modify1 — .replace(expectedETag: listedQUOTED)
        // currentETag(path:) → api.meta → synthesizedETag (QUOTED) → guard QUOTED==listedQUOTED → 不抛 412 → createFile → etag1
        var modify1Threw = false
        var etag1: String?
        do { etag1 = try await client.uploadFile(localURL: tempFile, to: "/gap1.txt", mode: .replace(expectedETag: listedQUOTED), progress: { _ in }) } catch { modify1Threw = true }

        // 步骤 3：modify2 — .replace(expectedETag: etag1)
        // GAP-1 缺陷：若 createFile 返回 UNQUOTED → etag1=UNQUOTED → currentETag(QUOTED)!=etag1(UNQUOTED) → 假性 412
        // 修正后：createFile 返回 QUOTED → etag1=QUOTED → currentETag(QUOTED)==etag1(QUOTED) → 不抛 412
        var modify2Threw = false
        var is412 = false
        if let e1 = etag1 {
            do { _ = try await client.uploadFile(localURL: tempFile, to: "/gap1.txt", mode: .replace(expectedETag: e1), progress: { _ in }) } catch {
                modify2Threw = true
                if let se = error as? StorageError, case .serverError(let code, _) = se, code == 412 { is412 = true }
            }
        }
        assert(!modify1Threw && !modify2Threw && !is412,
               "T-10: 连续两次 modify 无假性 412（modify1 threw=\(modify1Threw) modify2 threw=\(modify2Threw) is412=\(is412)，GAP-1 修正验证核心，etag1=\(etag1 ?? "nil")）")
    }

    // ════════ T-11~T-12：md5 不参与 ETag 防回退（AD-92 G-4 复用）════════

    // ── T-11：静态负向——createFile 函数体不含 resp.md5（readSource 范式）──
    do {
        print("  ▶ T-11: static negative — createFile body has no resp.md5 (AD-92 T-2 reuse)")
        guard let src = try? String(contentsOfFile: uploadPath, encoding: .utf8) else { throw SyntheticETagTestFailure(description: "DEF-154: 源码不可读 \(uploadPath)") }  // DEF-154
        var createBodyNoMd5 = false
        if let createStart = src.range(of: "private func createFile("),
           let markRange = src.range(of: "// MARK: - 摘要工具", range: createStart.upperBound..<src.endIndex) {
            let createBody = String(src[createStart.lowerBound..<markRange.lowerBound])
            createBodyNoMd5 = !createBody.contains("resp.md5")
        }
        assert(createBodyNoMd5,
               "T-11: createFile 函数体不含 'resp.md5'（md5 绝不进 createFile，AD-92 T-2 复用）")
    }

    // ── T-12：动态负向——mock create 响应含 md5 字段→返回 etag 不含 md5 段/值子串 ──
    do {
        print("  ▶ T-12: dynamic negative — create response has md5 field but ETag excludes it (AD-92 T-7 reuse)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "a210_t12")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        try store.saveAuthorized(vaultID: "a210_t12", appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        let md5Value = "7d57c40c8d2a3e49ab9b6e4f9b3a5c7d"
        MockBaiduPanURLProtocol.requestHandler = makeHandler(fileName: "md5_test.txt", fsID: 70007, size: 1024, mtime: 1700000000, md5InResponse: md5Value)

        let tempFile = makeSmallFile(prefix: "a210_t12")
        defer { try? FileManager.default.removeItem(at: tempFile) }
        let client = makeClient(vaultID: "a210_t12", session: mockSession, store: store)
        var threw = false
        var etag: String?
        do { etag = try await client.uploadFile(localURL: tempFile, to: "/md5_test.txt", mode: .forceOverwrite, progress: { _ in }) } catch { threw = true }
        assert(!threw && etag != nil && !(etag!.contains("md5")) && !(etag!.contains(md5Value)),
               "T-12: create 响应含 md5 字段→ETag 不含 'md5' 段且不含 md5 值子串（AD-92 T-7 复用，实际 \(etag ?? "nil")）")
    }

    // ════════ T-13~T-15：DEF-187 存量 UNQUOTED etag 归一化比对 ════════

    // ── T-13：normalizedForComparison 剥引号归一化（QUOTED/UNQUOTED 对齐）──
    do {
        print("  ▶ T-13: normalizedForComparison strips quotes (DEF-187)")
        let quoted = BaiduPanSyntheticETag.normalizedForComparison("\"bp-693789892866840-1024-1700000000\"")
        let unquoted = BaiduPanSyntheticETag.normalizedForComparison("bp-693789892866840-1024-1700000000")
        assert(quoted == "bp-693789892866840-1024-1700000000" && unquoted == "bp-693789892866840-1024-1700000000",
               "T-13: QUOTED 与 UNQUOTED 归一化后 inner 全等（DEF-187 引号剥离，quoted=\(quoted ?? "nil") unquoted=\(unquoted ?? "nil")）")
        // 目录 ETag 同口径
        let dirQuoted = BaiduPanSyntheticETag.normalizedForComparison("\"bp-dir-20002\"")
        let dirUnquoted = BaiduPanSyntheticETag.normalizedForComparison("bp-dir-20002")
        assert(dirQuoted == "bp-dir-20002" && dirUnquoted == "bp-dir-20002",
               "T-13b: 目录 ETag bp-dir 同口径归一化（dirQuoted=\(dirQuoted ?? "nil") dirUnquoted=\(dirUnquoted ?? "nil")）")
        // nil 安全
        assert(BaiduPanSyntheticETag.normalizedForComparison(nil) == nil,
               "T-13c: nil 输入归一化返回 nil（nil 安全）")
    }

    // ── T-14：revisionMatches 语义相等判定（DEF-187 核心）──
    do {
        print("  ▶ T-14: revisionMatches semantic equality (DEF-187 core)")
        let q = "\"bp-693789892866840-1024-1700000000\""
        let u = "bp-693789892866840-1024-1700000000"
        let other = "\"bp-999-2048-1800000000\""
        // QUOTED vs UNQUOTED 同一版本 → 相等（DEF-187 修复目标：存量 UNQUOTED 不误分叉）
        assert(BaiduPanSyntheticETag.revisionMatches(q, u),
               "T-14: QUOTED vs UNQUOTED 同一版本 → revisionMatches=true（存量 UNQUOTED 不再误触发 412）")
        assert(BaiduPanSyntheticETag.revisionMatches(u, q),
               "T-14b: UNQUOTED vs QUOTED 同一版本 → revisionMatches=true（对称）")
        // QUOTED vs QUOTED 同版本 → 相等
        assert(BaiduPanSyntheticETag.revisionMatches(q, q),
               "T-14c: QUOTED vs QUOTED 同版本 → revisionMatches=true")
        // 不同版本 → 不等（真冲突仍须检出）
        assert(!BaiduPanSyntheticETag.revisionMatches(q, other),
               "T-14d: 不同版本 → revisionMatches=false（真冲突仍检出，不误放行）")
        // nil 语义：双 nil 相等；单 nil 不等
        assert(BaiduPanSyntheticETag.revisionMatches(nil, nil),
               "T-14e: 双 nil → revisionMatches=true（都未知版本）")
        assert(!BaiduPanSyntheticETag.revisionMatches(nil, q) && !BaiduPanSyntheticETag.revisionMatches(q, nil),
               "T-14f: 单 nil → revisionMatches=false（未知 vs 已知不等）")
    }

    // ── T-15：集成——存量 UNQUOTED etag 走 .replace 不触发假性 412（DEF-187 端到端）──
    do {
        print("  ▶ T-15: integration — legacy UNQUOTED etag .replace no false 412 (DEF-187 e2e)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "a210_t15")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        try store.saveAuthorized(vaultID: "a210_t15", appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        // mock：meta/search 返回 fs_id=693789892866840 size=1024 mtime=1700000000 → currentETag=QUOTED
        MockBaiduPanURLProtocol.requestHandler = makeHandler(fileName: "def187.txt", fsID: 693789892866840, size: 1024, mtime: 1700000000)

        let tempFile = makeSmallFile(prefix: "a210_t15")
        defer { try? FileManager.default.removeItem(at: tempFile) }
        let client = makeClient(vaultID: "a210_t15", session: mockSession, store: store)

        // 模拟存量行：sync_items.etag 为 UNQUOTED（AD-109 统一 QUOTED 之前的历史遗留）
        let legacyUNQUOTED = "bp-693789892866840-1024-1700000000"
        // .replace(expectedETag: UNQUOTED) → currentETag(QUOTED) 经 revisionMatches 归一化 → 相等 → 不抛 412
        var threw = false
        var is412 = false
        do {
            _ = try await client.uploadFile(localURL: tempFile, to: "/def187.txt", mode: .replace(expectedETag: legacyUNQUOTED), progress: { _ in })
        } catch {
            threw = true
            if let se = error as? StorageError, case .serverError(let code, _) = se, code == 412 { is412 = true }
        }
        assert(!threw && !is412,
               "T-15: 存量 UNQUOTED etag 走 .replace 不触发假性 412（DEF-187 端到端，threw=\(threw) is412=\(is412)）")

        // 对照组：真冲突（UNQUOTED 但版本不同）仍须 412
        let legacyDifferent = "bp-999-2048-1800000000"
        var realConflict412 = false
        do {
            _ = try await client.uploadFile(localURL: tempFile, to: "/def187.txt", mode: .replace(expectedETag: legacyDifferent), progress: { _ in })
        } catch let error as StorageError {
            if case .serverError(let code, _) = error, code == 412 { realConflict412 = true }
        } catch {}
        assert(realConflict412,
               "T-15b: 真冲突（UNQUOTED 不同版本）仍触发 412（归一化不误放行真冲突，realConflict412=\(realConflict412)）")
    }

    // ── 出口汇总 ──
    if failCount > 0 {
        print("❌ [BaiduPan-SyntheticETag] FAILED: \(failCount) check(s) failed")
        fatalError("BaiduPan SyntheticETag regression failed: \(failCount) check(s)")
    } else {
        print("✅ [BaiduPan-SyntheticETag] All T-1~T-15 checks passed (18 assertions)")
    }
}
