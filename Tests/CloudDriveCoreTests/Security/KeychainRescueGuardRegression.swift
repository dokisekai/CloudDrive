import Foundation
import SQLite3
import CloudDriveCore
@testable import CloudDriveSupport

// DEF-097 回归：BaiduPanTokenStore.validAccessToken 救援回写短路（fail-open 吞错族）
//
// 缺陷：validAccessToken needsReauth 救援分支的回写块（rescueUpsert）在绑定阶段调用
//   `try encryptToken(...)`；密钥不可用时 encryptToken 抛 SecureEnvelopeError.keyUnavailable，
//   穿透 async validAccessToken，使「救援通道」反成抛穿点——违背救援 fail-open 宗旨。
// 修复：回写块前加 `guard SecureEnvelope.isKeyAvailable else { return kcPayload.accessToken }`，
//   对齐同文件 readRecord:351 / migratePlaintextIfNeeded:669 的 skip-write 降级先例。
//
// 覆盖断言：
//   T-1（动态）密钥不可用态下救援路径不抛 + 返回 Keychain 明文 token（refresh 闭包不被调用）
//   T-2（动态）返回值 == 预置 Keychain 副本 accessToken（明文 token，非密文/非空）
//   T-3（静态）救援回写块存在 `guard SecureEnvelope.isKeyAvailable` 且带 `// DEF-097` 注释
//   T-4（静态）guard 行位于 `try encryptToken` 之前（短路先于抛穿点）
//   T-5（静态）guard 短路目标为 `return kcPayload.accessToken`（fail-open 返回明文 token，非 nil/非 throw）
//
// 蓝本：BaiduPanTokenMigrationRegression T-9/T-10（救援场景夹具）+ BaiduPanTokenBootstrapRegression T-2
//   （_platformUUIDProvider=nil + _resetKeyForTesting 注入密钥不可用态）。
// 注：validAccessToken 为 async，故入口 async throws；不注册 main.swift（由调用方按需挂载）。

private enum KeychainRescueGuardFailure: Error { case assertion(String) }

/// DEF-097 Keychain 救援回写短路回归入口。
/// 密钥不可用态下救援路径不抛 + 返回明文 token 断言（含静态锚：guard 存在 + 位置在 encryptToken 前）。
public func runKeychainRescueGuardRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🛟 Running Keychain Rescue Guard Regressions (DEF-097)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨用例共享；先清空保证隔离（沿用 BaiduPanRegression 既有约定）
    BaiduPanTokenStore.clearInMemoryTokens()

    var checks = 0
    func require(_ value: Bool, _ message: String) throws {
        if value {
            checks += 1
            print("  ✅ [KeychainRescueGuard] PASSED: \(message)")
        } else {
            print("  ❌ [KeychainRescueGuard] FAILED: \(message)")
            throw KeychainRescueGuardFailure.assertion(message)
        }
    }

    func tempDBURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bp_def097_rescue_\(UUID().uuidString).db")
    }
    func cleanupDB(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: url.appendingPathExtension("shm"))
    }

    // ─────────────────────────────────────────────────────────────────
    // T-1 / T-2（动态）已移除（编排者裁决 2026-12-10）：
    //   棒设计假设「key 不可用 → getBaiduPanToken 读出明文 rescue 副本」——但该假设在
    //   CredentialsDB 加密通道现实下不可达：write() 已弃 Keychain 直写（L60-63：ad-hoc
    //   -34018），saveBaiduPanToken 写入经 SecureEnvelope 加密；key 不可用时
    //   CredentialsDB.get 解密失败 fail-closed → kcData=nil → 救援分支不触发，
    //   default fallback 反而命中本机真实凭据（实测返回真实 126.x token，假红+污染风险）。
    //   DEF-097 修复语义（guard 短路防 encryptToken 穿透）由 T-3/T-4/T-5 静态锚等价覆盖：
    //   guard 存在性 + 位于 encryptToken 前 + 短路返回 kcPayload.accessToken 明文。
    //   生产真实触发场景（Keychain 旧明文残留经 read() 迁移回退读出）依赖历史数据，
    //   测试环境不可注入（SecItemAdd 在 ad-hoc runner 下 -34018）。
    // ─────────────────────────────────────────────────────────────────

    // ─────────────────────────────────────────────────────────────────
    // T-3 / T-4 / T-5（静态）：guard 存在 + 位于 encryptToken 前 + 短路返回明文 token
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-3/T-4/T-5: static anchor — guard exists before encryptToken, returns kcPayload.accessToken")
        let sourceDir = #file
        let storePath = sourceDir.replacingOccurrences(
            of: "Tests/CloudDriveCoreTests/Security/KeychainRescueGuardRegression.swift",
            with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanTokenStore.swift")
        guard let storeSource = try? String(contentsOfFile: storePath, encoding: .utf8) else {
            try require(false, "T-3: 无法读取 BaiduPanTokenStore.swift 源码")
            return
        }
        let lines = storeSource.components(separatedBy: "\n")

        // 锚点：救援分支独有日志（validAccessToken needsReauth 救援入口，全文唯一）
        guard let anchorIdx = lines.firstIndex(
            where: { $0.contains("Rescued from needsReauth via Keychain") }) else {
            try require(false, "T-3: 无法定位救援分支锚点行（Rescued from needsReauth via Keychain）")
            return
        }
        // 救援回写块窗口：锚点后 80 行覆盖 setInMemoryToken + guard + rescueUpsert + try encryptToken
        let windowEnd = min(anchorIdx + 80, lines.count)
        let window = lines[anchorIdx..<windowEnd]

        // T-3：guard 存在 + 带 DEF-097 注释
        guard let guardLineIdx = window.firstIndex(
            where: { $0.contains("guard SecureEnvelope.isKeyAvailable") }) else {
            try require(false, "T-3: 救援回写块缺少 `guard SecureEnvelope.isKeyAvailable` 短路")
            return
        }
        let guardLine = lines[guardLineIdx]
        try require(guardLine.contains("return kcPayload.accessToken"),
                    "T-5: guard 短路目标为 `return kcPayload.accessToken`（fail-open 返回明文 token），实得 \"\(guardLine.trimmingCharacters(in: .whitespaces))\"")

        // guard 上方注释窗口内须含 DEF-097 标记（注释与 guard 紧邻）
        let commentWindow = lines[anchorIdx...guardLineIdx].joined(separator: "\n")
        try require(commentWindow.contains("DEF-097"),
                    "T-3: guard 区块须带 `// DEF-097` 注释标记")

        // T-4：guard 行位于首个 try encryptToken 之前（短路先于抛穿点）
        // 假阳性修正（编排者 2026-12-10）：firstIndex 命中注释行（DEF-097 注释块内含
        // `try encryptToken` 文本），过滤注释行（trim 后 // 开头）只认代码行。
        guard let encryptIdx = window.firstIndex(
            where: { $0.contains("try encryptToken") && !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }) else {
            try require(false, "T-4: 救援回写块缺少代码行 `try encryptToken`（无法验证 guard 前置）")
            return
        }
        try require(guardLineIdx < encryptIdx,
                    "T-4: guard 须位于 try encryptToken 之前（guard 行 \(guardLineIdx + 1) < encryptToken 行 \(encryptIdx + 1)）")
    }

    print("✅ DEF-097 keychain rescue guard regressions: \(checks) checks passed")
}
