//
//  BaiduPanStabilityRecorderRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  百度网盘 token 稳定性观测记录器回归（维护态解除的真实环境验证配套）。
//
//  背景：维护态标记的根因是 token 获取/轮换稳定性。解除维护态需要真实环境跑满一个
//  access_token 周期（30 天）并观测稳定性信号。本套件保障「随使用自然积累可观测数据」
//  的埋点 + 记录器 + 汇总链路不被回归破坏。
//
//  运行时断言（TokenStore/Recorder 层可达——AppState 在 app target，TestsRunner 不依赖
//  CloudDriveApp，故 AppState 埋点由静态源码锚断言，参照 OfflineDetection T-7/T-10 先例）：
//    T-1  记录器 record 落库：各事件类型可写入并在 summary 中正确计数
//    T-2  summary 派生指标：flipRatePerDay / rotationSuccessRate 计算正确
//    T-3  summary 时间窗口：since 之前的事件不计入
//    T-4  markNeedsReauth → needs_reauth_set 事件落库（TokenStore 埋点，运行时可达）
//    T-5  commitRefresh（经 validAccessToken 刷新）→ generation_bump 事件落库（运行时可达）
//    T-6  fail-safe：db 不可写时 record 不抛错、不影响主流程（不崩溃即通过）
//    T-7  静态源码锚：AppState+TokenRotation 埋点存在（NSLog 已清除 + Logger 轮换事件 +
//         掉线翻转事件 + 每轮汇总输出 + shortErrorName）
//    T-8  静态源码锚：BaiduPanTokenStore 埋点存在（recorder 属性 + markNeedsReauth/commitRefresh 记录）
//    T-9  oneLineReport 含全部关键指标字段（grep 可回溯）
//    T-10 main.swift 双注册存在（合流门，本函数被调用即证明注册存在）
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveStorage
import CloudDriveSync
import CloudDrivePersistence

func runBaiduPanStabilityRecorderRegression() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📊 Running BaiduPan Stability Recorder Regressions")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件测试隔离（OfflineDetection L45 先例）。
    BaiduPanTokenStore.clearInMemoryTokens()

    var failCount = 0
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [BaiduPan-Stability] PASSED: \(name)")
        } else {
            print("  ❌ [FAIL] [BaiduPan-Stability] FAILED: \(name)")
            failCount += 1
        }
    }

    // 夹具小工具
    func newTempDB(prefix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString).db")
    }
    func cleanupDB(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: url.appendingPathExtension("shm"))
    }

    // 源码路径解析（静态锚用，参照 SyntheticETag L128-129 / BaiduPanRegression L1294 先例）
    let suiteFile = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let repoRoot = suiteFile.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func readSource(_ relativePath: String) -> String {
        (try? String(contentsOf: repoRoot.appendingPathComponent(relativePath), encoding: .utf8)) ?? ""
    }

    // ════════════════════════════════════════════════════════════════
    // T-1：记录器 record 落库 + summary 正确计数
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-1: recorder record + summary counts...")
        let dbURL = newTempDB(prefix: "bp_stability_t1")
        defer { cleanupDB(dbURL) }
        let recorder = BaiduPanStabilityRecorder(dbURL: dbURL)

        recorder.record(.rotationSuccess, vaultID: "vault_a")
        recorder.record(.rotationSuccess, vaultID: "vault_b")
        recorder.record(.rotationFailureAuth, vaultID: "vault_a")
        recorder.record(.rotationFailureTransient, vaultID: "vault_a", detail: "URLError")
        recorder.record(.offlineFlipOn, vaultID: "aggregate")
        recorder.record(.offlineFlipOff, vaultID: "aggregate")
        recorder.record(.needsReauthSet, vaultID: "vault_a")
        recorder.record(.generationBump, vaultID: "vault_a", detail: "gen 0->1")

        let summary = recorder.summary(since: Date().addingTimeInterval(-3600))
        assert(summary.rotationSuccess == 2, "T-1a: rotationSuccess=2")
        assert(summary.rotationFailureAuth == 1, "T-1b: rotationFailureAuth=1")
        assert(summary.rotationFailureTransient == 1, "T-1c: rotationFailureTransient=1")
        assert(summary.offlineFlipOn == 1, "T-1d: offlineFlipOn=1")
        assert(summary.offlineFlipOff == 1, "T-1e: offlineFlipOff=1")
        assert(summary.needsReauthSet == 1, "T-1f: needsReauthSet=1")
        assert(summary.generationBump == 1, "T-1g: generationBump=1")
        assert(summary.totalCount == 8, "T-1h: totalCount=8")
    }

    // ════════════════════════════════════════════════════════════════
    // T-2：summary 派生指标（flipRatePerDay / rotationSuccessRate）
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-2: summary derived metrics...")
        let dbURL = newTempDB(prefix: "bp_stability_t2")
        defer { cleanupDB(dbURL) }
        let recorder = BaiduPanStabilityRecorder(dbURL: dbURL)

        // 2 成功 + 1 失败 → 成功率 2/3
        recorder.record(.rotationSuccess, vaultID: "v")
        recorder.record(.rotationSuccess, vaultID: "v")
        recorder.record(.rotationFailureAuth, vaultID: "v")

        // since = 10 天前 → observedDays = 10；1 次 offlineFlipOn → flipRate = 1/10 = 0.1
        recorder.record(.offlineFlipOn, vaultID: "aggregate")
        let summary = recorder.summary(since: Date().addingTimeInterval(-10 * 86400))

        assert(summary.observedDays == 10, "T-2a: observedDays=10（10 天窗口）")
        assert(abs(summary.rotationSuccessRate - 2.0 / 3.0) < 0.001, "T-2b: rotationSuccessRate≈0.667（2/3）")
        assert(abs(summary.flipRatePerDay - 0.1) < 0.001, "T-2c: flipRatePerDay≈0.1（1 次/10 天）")
    }

    // ════════════════════════════════════════════════════════════════
    // T-3：summary 时间窗口（since 之前的事件不计入）
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-3: summary time window filtering...")
        let dbURL = newTempDB(prefix: "bp_stability_t3")
        defer { cleanupDB(dbURL) }
        let recorder = BaiduPanStabilityRecorder(dbURL: dbURL)

        recorder.record(.rotationSuccess, vaultID: "v")  // 刚写入 → 在窗口内

        // since = 1 小时后（未来）→ 窗口不含刚写入的事件
        let futureSummary = recorder.summary(since: Date().addingTimeInterval(3600))
        assert(futureSummary.rotationSuccess == 0, "T-3a: since=未来 → rotationSuccess=0（窗口外）")

        // since = 1 小时前 → 窗口含刚写入的事件
        let pastSummary = recorder.summary(since: Date().addingTimeInterval(-3600))
        assert(pastSummary.rotationSuccess == 1, "T-3b: since=过去 → rotationSuccess=1（窗口内）")
    }

    // ════════════════════════════════════════════════════════════════
    // T-4：markNeedsReauth → needs_reauth_set 事件落库（TokenStore 埋点）
    // 用唯一命名的记录器 + 专属 vaultID，避免与共享默认 db 的其他套件事件串扰。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-4: markNeedsReauth → needs_reauth_set recorded...")
        let tokenDB = newTempDB(prefix: "bp_stability_t4_token")
        let stabilityDB = newTempDB(prefix: "bp_stability_t4_stability")
        defer { cleanupDB(tokenDB); cleanupDB(stabilityDB) }

        // TokenStore 写 tokenDB；记录器写独立 stabilityDB。TokenStore 内部 stabilityRecorder
        // 用默认 sharedDirectory 路径（无法注入），故这里直接验证「共享默认 db」链路的端到端：
        // 用默认 BaiduPanTokenStore + 默认记录器，专属 vaultID 隔离，测后清理。
        let store = BaiduPanTokenStore(dbURL: tokenDB)
        let vid = "stability_vault_t4_\(UUID().uuidString)"
        store.markNeedsReauth(vid)

        let defaultRecorder = BaiduPanStabilityRecorder()
        let summary = defaultRecorder.summary(since: Date().addingTimeInterval(-60))
        assert(summary.needsReauthSet >= 1, "T-4a: markNeedsReauth → needs_reauth_set 落库（summary.needsReauthSet≥1）")

        // 清理测试 vault（TokenStore 行 + 默认稳定性 db 中该 vault 的事件）
        store.delete(vaultID: vid)
        if let handle = try? SQLiteConnection(dbPath: CloudDrivePaths.sharedDirectory.appendingPathComponent("baidupan_stability.db")).getHandle(),
           let stmt = try? SQLiteStatement(db: handle, sql: "DELETE FROM stability_events WHERE vault_id = ?;") {
            stmt.bindText(vid, at: 1)
            _ = stmt.step()
        }
    }

    // ════════════════════════════════════════════════════════════════
    // T-5：commitRefresh（经 validAccessToken 刷新）→ generation_bump 事件落库
    // 过期 token（expiresIn=-1）+ 清内存迫使走 db → validAccessToken 触发刷新 → commitRefresh。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-5: commitRefresh → generation_bump recorded...")
        let tokenDB = newTempDB(prefix: "bp_stability_t5_token")
        defer { cleanupDB(tokenDB) }
        let store = BaiduPanTokenStore(dbURL: tokenDB)
        let vid = "stability_vault_t5_\(UUID().uuidString)"

        // 过期 token 落库（expiresIn=-1 → db expiresAt 在过去）
        try store.saveAuthorized(vaultID: vid, appID: "app", clientID: "cli",
            accessToken: "old_access", refreshToken: "old_refresh", expiresIn: -1)
        // 清空内存：setInMemoryToken 会把 expiresAt 兜底至 now+25d，内存快路径会绕过刷新；
        // 清内存迫使 readRecord 走 db（真过期）→ 进入租约抢占 + 网络刷新路径。
        BaiduPanTokenStore.clearInMemoryTokens()

        _ = try await store.validAccessToken(vaultID: vid) { _ in
            return ("new_access", "new_refresh", 2592000)
        }

        let defaultRecorder = BaiduPanStabilityRecorder()
        let summary = defaultRecorder.summary(since: Date().addingTimeInterval(-60))
        // commitRefresh CAS 命中 → generation_bump 应 ≥1（主动轮换 + API 刷新两条路径共同终点）。
        assert(summary.generationBump >= 1, "T-5a: commitRefresh → generation_bump 落库（summary.generationBump≥1）")

        // 清理测试 vault 事件，避免污染后续套件
        if let handle = try? SQLiteConnection(dbPath: CloudDrivePaths.sharedDirectory.appendingPathComponent("baidupan_stability.db")).getHandle(),
           let stmt = try? SQLiteStatement(db: handle, sql: "DELETE FROM stability_events WHERE vault_id = ?;") {
            stmt.bindText(vid, at: 1)
            _ = stmt.step()
        }
        BaiduPanTokenStore.clearInMemoryTokens()
    }

    // ════════════════════════════════════════════════════════════════
    // T-6：fail-safe——db 不可写时 record 不抛错、不影响主流程
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-6: fail-safe on unwritable db...")
        // 指向一个无法创建 db 的路径（只读目录下）。record 应吞错不抛。
        let readOnlyDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("bp_stability_t6_readonly_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: readOnlyDir, withIntermediateDirectories: true)
        try? FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: readOnlyDir.path) // r-x，禁写
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: readOnlyDir.path); try? FileManager.default.removeItem(at: readOnlyDir) }

        let badURL = readOnlyDir.appendingPathComponent("sub/baidupan_stability.db") // sub 不存在且父只读 → 创建失败
        let recorder = BaiduPanStabilityRecorder(dbURL: badURL)
        // record 必须不抛错（fail-safe）。能执行到下一行即通过。
        recorder.record(.rotationSuccess, vaultID: "v")
        let summary = recorder.summary(since: Date())
        assert(summary.totalCount == 0, "T-6: db 不可写 → record 吞错不抛、summary 返回零值（fail-safe）")
    }

    // ════════════════════════════════════════════════════════════════
    // T-7：静态源码锚——AppState+TokenRotation 埋点存在
    // （AppState 在 app target，TestsRunner 不依赖 CloudDriveApp，故静态断言）
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-7: static anchor — AppState+TokenRotation instrumentation...")
        let src = readSource("Sources/CloudDrive/Application/AppState+TokenRotation.swift")
        assert(!src.isEmpty, "T-7a: AppState+TokenRotation.swift 可读")

        // NSLog 已清除（轮换日志改走 Logger，进文件可回溯）
        assert(!src.contains("NSLog(\"✅ TokenRotation"), "T-7b: NSLog 轮换成功日志已清除")
        assert(!src.contains("NSLog(\"⚠️ TokenRotation"), "T-7c: NSLog 轮换失败日志已清除")

        // Logger 轮换事件
        assert(src.contains("Logger.shared.info(.system, \"✅ [TokenRotation] rotated token"), "T-7d: 轮换成功走 Logger")
        assert(src.contains("stability.record(.rotationSuccess"), "T-7e: rotationSuccess 事件埋点")
        assert(src.contains("stability.record(.rotationFailureAuth"), "T-7f: rotationFailureAuth 事件埋点")
        assert(src.contains("stability.record(.rotationFailureTransient"), "T-7g: rotationFailureTransient 事件埋点")

        // 掉线翻转事件
        assert(src.contains("stability.record(.offlineFlipOn"), "T-7h: offlineFlipOn 事件埋点")
        assert(src.contains("stability.record(.offlineFlipOff"), "T-7i: offlineFlipOff 事件埋点")

        // 每轮汇总输出 + shortErrorName 辅助
        assert(src.contains("stability.logSummary(since:"), "T-7j: 每轮结束输出稳定性汇总")
        assert(src.contains("static func shortErrorName(_ error: Error) -> String"), "T-7k: shortErrorName 辅助存在")
    }

    // ════════════════════════════════════════════════════════════════
    // T-8：静态源码锚——BaiduPanTokenStore 埋点存在
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-8: static anchor — BaiduPanTokenStore instrumentation...")
        let src = readSource("Sources/CloudDriveStorage/BaiduPan/BaiduPanTokenStore.swift")
        assert(!src.isEmpty, "T-8a: BaiduPanTokenStore.swift 可读")

        assert(src.contains("private let stabilityRecorder = BaiduPanStabilityRecorder()"), "T-8b: recorder 属性存在")
        assert(src.contains("stabilityRecorder.record(.needsReauthSet"), "T-8c: markNeedsReauth 埋点")
        assert(src.contains("stabilityRecorder.record(.generationBump"), "T-8d: commitRefresh generation_bump 埋点")

        // 记录器文件本身存在且事件枚举完整
        let recorderSrc = readSource("Sources/CloudDriveStorage/BaiduPan/BaiduPanStabilityRecorder.swift")
        assert(!recorderSrc.isEmpty, "T-8e: BaiduPanStabilityRecorder.swift 存在")
        for ev in ["rotationSuccess", "rotationFailureAuth", "rotationFailureTransient",
                   "offlineFlipOn", "offlineFlipOff", "needsReauthSet", "generationBump"] {
            assert(recorderSrc.contains("case \(ev)"), "T-8f: 事件枚举含 \(ev)")
        }
    }

    // ════════════════════════════════════════════════════════════════
    // T-9：oneLineReport 含全部关键指标字段（grep 可回溯）
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-9: oneLineReport contains all key metric fields...")
        let dbURL = newTempDB(prefix: "bp_stability_t9")
        defer { cleanupDB(dbURL) }
        let recorder = BaiduPanStabilityRecorder(dbURL: dbURL)
        recorder.record(.rotationSuccess, vaultID: "v")
        recorder.record(.offlineFlipOn, vaultID: "aggregate")
        let report = recorder.summary(since: Date().addingTimeInterval(-86400)).oneLineReport
        assert(report.contains("[BaiduPanStability]"), "T-9a: 含 grep 锚 [BaiduPanStability]")
        assert(report.contains("rotation="), "T-9b: 含 rotation= 成功率字段")
        assert(report.contains("offline_flips="), "T-9c: 含 offline_flips= 翻转字段")
        assert(report.contains("needs_reauth="), "T-9d: 含 needs_reauth= 字段")
        assert(report.contains("gen_bump="), "T-9e: 含 gen_bump= 字段")
        assert(report.contains("flip_rate="), "T-9f: 含 flip_rate= 翻转频率")
        assert(report.contains("success_rate="), "T-9g: 含 success_rate= 成功率")
    }

    // ════════════════════════════════════════════════════════════════
    // T-10：合流门——本函数被调用即证明 main.swift 注册存在
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-10: main.swift registration (合流门)...")
        let mainSrc = readSource("Tests/CloudDriveCoreTests/Runner/RegressionCatalog.swift")
        assert(mainSrc.contains("runBaiduPanStabilityRecorderRegression"), "T-10: main.swift 已注册本回归套件")
    }

    if failCount > 0 {
        throw StabilityRecorderTestFailure(description: "\(failCount) 项断言失败")
    }
    print("✅ BaiduPan Stability Recorder regressions passed (10 checks)")
}

struct StabilityRecorderTestFailure: Error, CustomStringConvertible {
    let description: String
    init(description: String) { self.description = description }
}
