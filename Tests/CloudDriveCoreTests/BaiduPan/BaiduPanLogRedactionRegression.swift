import Foundation
@testable import CloudDriveStorage

// DEF-153 回归：BaiduPan 请求日志脱敏（access_token / dlink 明文落日志红线违反）
//
// 缺陷：BaiduPanAPIClient performGET（原 L154）/ performFormPOST（原 L199）两处 .info 日志
//   输出完整 URL（url.absoluteString，含 access_token query 明文）+ 全量 Body（含 dlink
//   带签名下载 URL），经 system-*.log 落盘 / stdout print / os_log %{public}@ 三通道泄露，
//   违反 AGENTS.md「日志不得输出明文机密」红线。
//
// 修复（分析 §6 / AD-63 裁决）：两个 internal 纯函数 helper（BaiduPanAPIClient.swift 尾部 MARK 区）——
//   redactedURLForLog：query 敏感参数 {access_token, refresh_token, client_secret, code}
//     值替换为 ***len<N> 掩码（R-1=B 案，留参名+长度调试信号）；fail-closed 解析失败只出 url.path。
//   bodyPreviewForLog：UTF-8 前缀截断 512 字符（R-2）+ "dlink" 值掩码 + (total N bytes) 总长标注；
//     非 UTF-8 保留 <non-utf8 N bytes> 兜底。
//   两处日志行改调 helper，respStr 死变量删除。
//
// 覆盖断言（对应分析 §5 T-4~T-8）：
//   T-4  带 token URL → 输出不含 token 原文、含 method=list 调试上下文、含 access_token=***len<N> 掩码
//   T-5  空 token URL（access_token=）→ 不崩溃，输出 access_token=***len0
//   T-6  含 dlink JSON Body → 输出不含 SECRETDUMMY、errno 区可见、dlink 值掩码形态
//   T-7  2000 字符 Body → 输出长度封顶（≤limit+标注开销）且含总长标注（total）
//   T-8  非 UTF-8 Data → 兜底 <non-utf8 N bytes> 语义保留
//   T-4b code 参数同属敏感集掩码（device-code 流）；无 query URL 原样输出不崩溃
//
// 静态断言（T-1/T-2/T-3/T-11/T-12）由 impl-notes §3 收录 grep 实证；test.sh 全量=T-10。

private enum LogRedactionTestFailure: Error { case assertion(String) }

/// 读取同 target 源码文件全文（②-c 静态源码守卫用，同 FailClosed sourceOf 模式）。
private func logRedactionSourceOf(_ relativePath: String) throws -> String {
    let path = #file.replacingOccurrences(of: "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanLogRedactionRegression.swift", with: relativePath)
    guard let content = try? String(contentsOfFile: path, encoding: .utf8) else { throw LogRedactionTestFailure.assertion("DEF-154: 源码不可读 \(path)") }  // DEF-154
    return content
}

public func runBaiduPanLogRedactionRegression() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔒 Running BaiduPan Log Redaction Regressions (DEF-153)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func require(_ value: Bool, _ message: String) throws {
        if value {
            print("  ✅ [LogRedaction] PASSED: \(message)")
        } else {
            print("  ❌ [LogRedaction] FAILED: \(message)")
            throw LogRedactionTestFailure.assertion(message)
        }
    }

    // ─────────────────────────────────────────────────────────────────
    // T-4：带 token URL → 掩码值留参名（B 案），保留非敏感 query 调试上下文
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-4: redactedURLForLog masks access_token, keeps method=list")
        let token = "MOCKTOKEN32AAAAAAAAAAAAAAAAAAAAAA"
        let url = URL(string: "https://openapi.baidu.com/xpan/file?method=list&dir=/x&access_token=\(token)")!
        let out = redactedURLForLog(url)
        try require(!out.contains(token), "T-4 输出不含 token 原文")
        try require(out.contains("method=list"), "T-4 保留 method=list 调试上下文")
        try require(out.contains("access_token=***len\(token.count)"), "T-4 B 案掩码形态 access_token=***len\(token.count)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-5：空 token URL（access_token=）→ 不崩溃，输出 ***len0
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-5: empty token value → access_token=***len0, no crash")
        let url = URL(string: "https://openapi.baidu.com/xpan/file?access_token=")!
        let out = redactedURLForLog(url)
        try require(out.contains("access_token=***len0"), "T-5 空 token 输出 access_token=***len0")
        try require(!out.contains("***len0=***"), "T-5 无二次掩码错位")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-6：含 dlink 的 JSON Body → dlink 值掩码、errno 区可见
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-6: bodyPreviewForLog masks dlink value, keeps errno visible")
        let json = "{\"errno\":0,\"list\":[{\"dlink\":\"https://d.pcs.baidu.com/file/SECRETDUMMY\",\"path\":\"/a\"}]}"
        let out = bodyPreviewForLog(Data(json.utf8))
        try require(!out.contains("SECRETDUMMY"), "T-6 输出不含 SECRETDUMMY（dlink 明文）")
        try require(out.contains("\"errno\":0"), "T-6 errno 区可见")
        try require(out.contains("\"dlink\":\"***\""), "T-6 dlink 掩码形态 \"dlink\":\"***\"")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-6b：pretty-printed JSON（冒号后单空格）→ dlink 值仍掩码（DEF-213）
    // DEF-153 闭环只实现 compact 形态（L856 key 无空格），pretty 响应
    //   "dlink": "..."（冒号后有空格）不匹配 → dlink 完整落日志风险。
    // learnings #148 规则③"红线类测试夹具至少 2 种格式变体"对齐。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-6b: bodyPreviewForLog masks dlink in pretty JSON (space after colon)")
        let json = "{\"errno\":0,\"list\":[{\"dlink\": \"https://d.pcs.baidu.com/file/SECRETDUMMY_PP\",\"path\":\"/a\"}]}"
        let out = bodyPreviewForLog(Data(json.utf8))
        try require(!out.contains("SECRETDUMMY_PP"), "T-6b 输出不含 SECRETDUMMY_PP（pretty dlink 明文）")
        try require(out.contains("***"), "T-6b dlink 值掩码形态含 ***")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-6c：多空白变体（冒号后三空格）→ dlink 值仍掩码（DEF-213 纵深）
    // 正则 \s* 须覆盖零/单/多空白全族，防补丁式只修单空格。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-6c: bodyPreviewForLog masks dlink with multi-space variant (three spaces)")
        let json = "{\"errno\":0,\"list\":[{\"dlink\":   \"https://d.pcs.baidu.com/file/SECRETDUMMY_SP\",\"path\":\"/a\"}]}"
        let out = bodyPreviewForLog(Data(json.utf8))
        try require(!out.contains("SECRETDUMMY_SP"), "T-6c 输出不含 SECRETDUMMY_SP（多空白 dlink 明文）")
        try require(out.contains("***"), "T-6c dlink 值掩码形态含 ***")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-7：2000 字符 Body → 前缀截断 512 + 总长标注
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-7: 2000-char body → prefix(512) + total annotation")
        let big = Data(String(repeating: "a", count: 2000).utf8)
        let out = bodyPreviewForLog(big)
        try require(out.contains("total"), "T-7 含总长标注 total 字样")
        try require(out.contains("(total 2000 bytes)"), "T-7 总长数值正确 (total 2000 bytes)")
        try require(out.count <= 512 + 32, "T-7 输出长度封顶（512 前缀+标注开销），实测 \(out.count)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-8：非 UTF-8 Data → <non-utf8 N bytes> 兜底语义保留
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-8: non-UTF8 data → <non-utf8 N bytes> fallback")
        let nonUTF8 = Data([0xFF, 0xFF, 0xFF, 0xFF])
        let out = bodyPreviewForLog(nonUTF8)
        try require(out == "<non-utf8 4 bytes>", "T-8 非 UTF-8 兜底语义保留")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-4b：code 参数同属敏感集（device-code 流）；无 query URL 原样输出不崩溃
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-4b: code param masked; no-query URL passthrough")
        let codeURL = URL(string: "https://openapi.baidu.com/oauth/2.0/token?grant_type=authorization_code&code=AUTHCODE123")!
        let codeOut = redactedURLForLog(codeURL)
        try require(!codeOut.contains("AUTHCODE123"), "T-4b code 参数值掩码")
        try require(codeOut.contains("code=***len11"), "T-4b code 掩码形态 code=***len11")
        let noQuery = URL(string: "https://openapi.baidu.com/xpan/file")!
        try require(redactedURLForLog(noQuery) == "https://openapi.baidu.com/xpan/file", "T-4b 无 query URL 原样输出不崩溃")
    }

    // ─────────────────────────────────────────────────────────────────
    // P-1~P-5：②-c 静态源码守卫（REQ001-A.9.1 加固）
    // 验证 BaiduPanAPIClient.swift 日志脱敏覆盖完整性——无明文 URL/dlink 落源码，
    // DEF-153 helper 在位且被调用。对应分析 §7 阶段3「②-c 加固缺口」闭合。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ P-1~P-5: ②-c static source guards (no absoluteString / no dlink URL / helpers present & called)")
        let apiSrc = try logRedactionSourceOf("Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient.swift")

        // P-1（负向）：absoluteString 零残留——URL 不得以原始 absoluteString 落日志（B0-F17 / 分析 T-4）
        try require(!apiSrc.contains("absoluteString"), "P-1 BaiduPanAPIClient.swift has no absoluteString residue")

        // P-2（负向）：dlink 完整 URL 前缀零残留——不得硬编码 https://d.pcs.baidu.com/file/（分析 T-15 / 设计 §5.3 L294）
        try require(!apiSrc.contains("https://d.pcs.baidu.com/file/"), "P-2 BaiduPanAPIClient.swift has no dlink complete URL prefix")

        // P-3（正向）：DEF-153 URL 脱敏 helper 在位——func redactedURLForLog 定义存在（防删除回归）
        try require(apiSrc.contains("func redactedURLForLog"), "P-3 redactedURLForLog helper defined")

        // P-4（正向）：DEF-153 Body 脱敏 helper 在位——func bodyPreviewForLog 定义存在（防删除回归）
        try require(apiSrc.contains("func bodyPreviewForLog"), "P-4 bodyPreviewForLog helper defined")

        // P-5（正向）：helper 实际被调用——redactedURLForLog(url) 出现于 Logger 行（防死代码移除致明文 URL 回归）
        try require(apiSrc.contains("redactedURLForLog(url)"), "P-5 redactedURLForLog(url) called in Logger lines")
    }

    print("  🎉 BaiduPan Log Redaction Regressions: all checks passed")

    // DEF-071 fail-closed 家族回归（redaction 残余 + meta/checkDir throw + decode 掩码实证）。
    // 挂载于 LogRedaction 套件尾部，避免改 main.swift（ExcludeSync T-S2d 零 diff 守卫）。
    try await runBaiduPanFailClosedRegression()
}
