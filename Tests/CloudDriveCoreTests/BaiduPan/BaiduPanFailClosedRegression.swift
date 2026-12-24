import Foundation
@testable import CloudDriveStorage

// DEF-071 回归：BaiduPan fail-closed 家族 + decode 日志脱敏残余（红线 B0-F17 残余通道）
//
// 覆盖 analysis §7 验收断言中「修复前必失败、修复后才通过」的可失败动态断言（防恒真）：
//   T-6  mock 返 500（服务端/网络故障）→ meta() 上抛（非返 nil）。
//        修复前 meta 内 5 处 try? 把 500 降级为 nil → return nil → 断言失败（红）。
//        修复后 try await 透传 → throw → 断言通过（绿）。
//   T-7  mock 返 500 → checkDirectoryExists() 上抛（非返 false）。
//        修复前 catch-all `return false` → 断言失败（红）。
//        修复后 `catch { throw error }` → 断言通过（绿）。
//   T-8  decode 畸形 JSON（含 dlink 明文）→ Logger.error 走 bodyPreviewForLog 掩码（"dlink":"***"），
//        stdout 捕获实证：含 *** 且不含 dlink 原文。
//        修复前 decode `print(body)` 打完整响应体 → 含 dlink 原文 → 断言失败（红）。
//   T-9  decode BaiduPanTokenResponse 失败 → 只打 accessLen/refreshLen 长度摘要，不打 body。
//        stdout 捕获实证：含 accessLen=/refreshLen= 且不含 token 明文。
//        修复前 `print(body)` 打完整 OAuth 响应体（含 refresh_token 明文）→ 断言失败（红）。
//
// 静态源码守卫（防回归，analysis T-2/T-5/T-10）：
//   T-2  BaiduPanAPIClient.swift 无 `print(` 残留。
//   T-5  BaiduPanAPIClient.swift 无 `)!` / `.url!` 强解残留（B0-F22 guard-let 化）。
//   T-10 BaiduPanStorageClient.swift exists() 内「meta 现已 throw...DEF-085」注释 ≥4。
//
// T-1/T-3/T-4/T-11/T-12 由 impl-notes §5 grep 实证 + test.sh EXIT 收录。
//
// 夹具：MockBaiduPanURLProtocol（BaiduPanRegression.swift L24，internal 同 target 可见）+
//      makeMockSession 本地 private 副本（教训 #86：原 BaiduPanRegression L78 private 文件私有不可跨文件）。

private enum FailClosedTestFailure: Error { case assertion(String) }

// 本文件 private 副本：BaiduPanRegression.swift 同名助手为 private 文件私有、跨文件不可见（教训 #86）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

/// 捕获 stdout（Logger.swift L98 print 通道）运行期实证掩码形态。
/// Logger.shared.error → Logger.log → print(...)（L98）写 fd 1；dup2 重定向 fd 1 到管道，
/// setvbuf(_IONBF) 关 C stdio 缓冲。DEF-234/DEF-209：dup2 前 fflush(stdout) 清空 C stdio 残留
/// （pipe 全缓冲下前驱套件 ~30 print 累积致 setvbuf-after-I/O POSIX UB），顺序 fflush→dup2→setvbuf；
/// dup2 后 setvbuf 前再 fflush 双保险。os_log（L101）与异步文件写（L106）不经 stdout，不污染。
private func captureStdout(_ body: () -> Void) -> String {
    let origFd = dup(fileno(stdout))
    var pipeFds: [Int32] = [0, 0]
    pipe(&pipeFds)
    // DEF-234/DEF-209：dup2 前清空 C stdio 缓冲残留（pipe 全缓冲下前驱套件 print 累积），
    // 消除 setvbuf-after-I/O POSIX UB——此时 setvbuf 作用于空流，缓冲不泄漏/不撕裂。
    fflush(stdout)
    dup2(pipeFds[1], fileno(stdout))
    // DEF-234 双保险：dup2 后 setvbuf 前再 flush，确保缓冲空后再切 _IONBF。
    fflush(stdout)
    setvbuf(stdout, nil, _IONBF, 0)
    body()
    fflush(stdout)
    dup2(origFd, fileno(stdout))
    setvbuf(stdout, nil, _IOLBF, 0)
    close(pipeFds[1])
    var output = Data()
    var buf = [UInt8](repeating: 0, count: 4096)
    while true {
        let n = read(pipeFds[0], &buf, buf.count)
        if n <= 0 { break }
        output.append(buf, count: n)
    }
    close(pipeFds[0])
    close(origFd)
    return String(data: output, encoding: .utf8) ?? ""
}

@inline(__always) private func resp200(_ url: URL?, _ body: Data) -> (HTTPURLResponse, Data) {
    (HTTPURLResponse(url: url ?? URL(string: "https://openapi.baidu.com/")!, statusCode: 200, httpVersion: nil, headerFields: nil)!, body)
}
@inline(__always) private func resp500(_ url: URL?) -> (HTTPURLResponse, Data) {
    (HTTPURLResponse(url: url ?? URL(string: "https://openapi.baidu.com/")!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
}

/// 读取同 target 源码文件全文（防回归静态守卫用）。
private func sourceOf(_ relativePath: String) throws -> String {
    let path = #file.replacingOccurrences(of: "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanFailClosedRegression.swift", with: relativePath)
    guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { throw FailClosedTestFailure.assertion("DEF-154: 源码不可读 \(path)") }  // DEF-154
    return content
}

public func runBaiduPanFailClosedRegression() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🛡️ Running BaiduPan Fail-Closed Regressions (DEF-071)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func require(_ value: Bool, _ message: String) throws {
        if value {
            print("  ✅ [FailClosed] PASSED: \(message)")
        } else {
            print("  ❌ [FailClosed] FAILED: \(message)")
            throw FailClosedTestFailure.assertion(message)
        }
    }

    BaiduPanTokenStore.clearInMemoryTokens()

    // ─────────────────────────────────────────────────────────────────
    // T-6：mock 返 500 → meta() 上抛（非返 nil）。R-2A fail-closed 透传实证。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-6: meta() throws on server failure (HTTP 500), does not return nil")
        let mockSession = makeMockSession()
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("bp_fc_meta_\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "fc_meta_\(UUID().uuidString)"

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // 播种路径：completeAuthorization → userInfo(uinfo)+quota 必须成功
            if url.contains("uinfo") {
                return resp200(request.url, "{\"errno\":0,\"baidu_name\":\"u\",\"netdisk_name\":\"n\",\"vip_type\":0,\"uk\":1}".data(using: .utf8)!)
            }
            if url.contains("quota") {
                return resp200(request.url, "{\"errno\":0,\"total\":1000000,\"used\":1000}".data(using: .utf8)!)
            }
            // meta() stage 1 search（以及任何探测请求）：模拟服务端 500 故障
            return resp500(request.url)
        }

        let config = BaiduPanStorageConfig(appID: "fc_app", appKey: "fc_key", clientSecret: "fc_secret", appFolderName: "CloudDrive")
        let client = BaiduPanAPIClient(config: config, vaultID: vaultID, session: mockSession, tokenStore: store)
        // 播种有效 token，使 accessToken() 不走 OAuth 刷新、直达 performGET 的 session.data
        try await client.completeAuthorization(BaiduPanTokenResponse(access_token: "acc_fc", refresh_token: "ref_fc", expires_in: 3600))

        var metaThrew = false
        var returnedNil = false
        do {
            let item = try await client.meta(remotePath: "/apps/CloudDrive/file.txt", withDlink: false)
            if item == nil { returnedNil = true }
        } catch {
            metaThrew = true
        }
        try require(metaThrew, "T-6 meta() threw on HTTP 500 (fail-closed)")
        try require(!returnedNil, "T-6 meta() did NOT silently return nil")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-7：mock 返 500 → checkDirectoryExists() 上抛（非返 false）。B0-F20 catch-all 收窄实证。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-7: checkDirectoryExists() throws on server failure (HTTP 500), does not return false")
        let mockSession = makeMockSession()
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("bp_fc_chk_\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "fc_chk_\(UUID().uuidString)"

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("uinfo") {
                return resp200(request.url, "{\"errno\":0,\"baidu_name\":\"u\",\"netdisk_name\":\"n\",\"vip_type\":0,\"uk\":1}".data(using: .utf8)!)
            }
            if url.contains("quota") {
                return resp200(request.url, "{\"errno\":0,\"total\":1000000,\"used\":1000}".data(using: .utf8)!)
            }
            // checkDirectoryExists → method=list 探测：模拟服务端 500 故障（非 notFound）
            return resp500(request.url)
        }

        let config = BaiduPanStorageConfig(appID: "fc_app", appKey: "fc_key", clientSecret: "fc_secret", appFolderName: "CloudDrive")
        let client = BaiduPanAPIClient(config: config, vaultID: vaultID, session: mockSession, tokenStore: store)
        try await client.completeAuthorization(BaiduPanTokenResponse(access_token: "acc_fc", refresh_token: "ref_fc", expires_in: 3600))

        var chkThrew = false
        var returnedFalse = false
        do {
            let exists = try await client.checkDirectoryExists(remotePath: "/apps/CloudDrive/subdir")
            if !exists { returnedFalse = true }
        } catch {
            chkThrew = true
        }
        try require(chkThrew, "T-7 checkDirectoryExists() threw on HTTP 500 (fail-closed)")
        try require(!returnedFalse, "T-7 checkDirectoryExists() did NOT silently return false")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-8：decode 畸形 JSON（含 dlink 明文）→ Logger.error 走 bodyPreviewForLog 掩码。
    // stdout 捕获实证：含 "dlink":"***" 且不含 dlink 原文 SECRETDUMMY123。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-8: decode malformed JSON → dlink masked (***), no plaintext in stdout")
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("bp_fc_dec_\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let config = BaiduPanStorageConfig(appID: "fc_app", appKey: "fc_key", clientSecret: "fc_secret", appFolderName: "CloudDrive")
        let client = BaiduPanAPIClient(config: config, vaultID: "fc_dec_\(UUID().uuidString)", session: makeMockSession(), tokenStore: store)

        // 畸形 JSON（截断，缺闭合括号）→ JSONDecoder 抛 DecodingError；含 dlink 明文待掩码
        let malformed = "{\"errno\":0,\"list\":[{\"dlink\":\"https://d.pcs.baidu.com/file/SECRETDUMMY123\",\"path\":\"/a\""
        let data = Data(malformed.utf8)

        var decodeThrew = false
        let out = captureStdout {
            do {
                _ = try client.decode(BaiduPanListResponse.self, from: data)
            } catch {
                decodeThrew = true
            }
        }
        try require(decodeThrew, "T-8 decode threw DecodingError on malformed JSON")
        try require(out.contains("\"dlink\":\"***\""), "T-8 stdout contains masked dlink (\"dlink\":\"***\")")
        try require(!out.contains("SECRETDUMMY123"), "T-8 stdout does NOT contain dlink plaintext (SECRETDUMMY123)")
        try require(out.contains("Response body:"), "T-8 stdout routed via bodyPreviewForLog (Response body: marker)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-9：decode BaiduPanTokenResponse 失败 → 只打 accessLen/refreshLen 长度摘要，不打 body。
    // stdout 捕获实证：含 accessLen=/refreshLen= 且不含 token 明文 SECRETREFRESHPLAINTEXT。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-9: decode TokenResponse failure → accessLen/refreshLen summary, no token plaintext")
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("bp_fc_tok_\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let config = BaiduPanStorageConfig(appID: "fc_app", appKey: "fc_key", clientSecret: "fc_secret", appFolderName: "CloudDrive")
        let client = BaiduPanAPIClient(config: config, vaultID: "fc_tok_\(UUID().uuidString)", session: makeMockSession(), tokenStore: store)

        // access_token 为数字（typeMismatch → DecodingError），refresh_token 为明文字符串；
        // JSONSerialization 可解析 → accessLen=0（非 String）/ refreshLen=24，body 不打印。
        let tokenJSON = "{\"access_token\":12345,\"refresh_token\":\"SECRETREFRESHPLAINTEXT\",\"expires_in\":3600}"
        let data = Data(tokenJSON.utf8)

        var decodeThrew = false
        let out = captureStdout {
            do {
                _ = try client.decode(BaiduPanTokenResponse.self, from: data)
            } catch {
                decodeThrew = true
            }
        }
        try require(decodeThrew, "T-9 decode threw DecodingError on type-mismatched TokenResponse")
        try require(out.contains("accessLen="), "T-9 stdout contains accessLen= summary")
        try require(out.contains("refreshLen="), "T-9 stdout contains refreshLen= summary")
        try require(!out.contains("SECRETREFRESHPLAINTEXT"), "T-9 stdout does NOT contain refresh_token plaintext")
    }

    // ─────────────────────────────────────────────────────────────────
    // 静态源码守卫（防回归）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-2/T-5/T-10: static source guards (no print / no force-unwrap / DEF-085 comments)")
        let apiSrc = try sourceOf("Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient.swift")
        let storageSrc = try sourceOf("Sources/CloudDriveStorage/BaiduPan/BaiduPanStorageClient.swift")

        // T-2：BaiduPanAPIClient.swift 无 `print(` 残留（decode 旧 print(body) 已消除）
        try require(!apiSrc.contains("print("), "T-2 BaiduPanAPIClient.swift has no print( residue")

        // T-5：BaiduPanAPIClient.swift 无 `)!` / `.url!` 强解残留（B0-F22 guard-let 化）
        try require(!apiSrc.contains(")!") && !apiSrc.contains(".url!"), "T-5 BaiduPanAPIClient.swift has no URL force-unwrap residue (!) / .url!)")

        // T-10：BaiduPanStorageClient.swift exists() 内「meta 现已 throw...DEF-085」注释 ≥4
        let commentCount = storageSrc.components(separatedBy: "meta 现已 throw；此处 try? 故意 fail-open（exists 契约），待 DEF-085 族治理").count - 1
        try require(commentCount >= 4, "T-10 BaiduPanStorageClient.swift has ≥4 DEF-085 fail-open comments (found \(commentCount))")
    }

    print("  🎉 BaiduPan Fail-Closed Regressions: all checks passed")
}
