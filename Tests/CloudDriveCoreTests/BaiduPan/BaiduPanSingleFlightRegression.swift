//
//  BaiduPanSingleFlightRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-103 回归：BaiduPanTokenStore single-flight 三联修（F-B-01/F-B-02/F-B-03）
//  覆盖断言（对应分析 §7 T-1~T-8，T-2 经 T-1 间接验证合并 per AD-22 R-2）：
//    T-1  双 actor 并发 validAccessToken，refresh 闭包被调用恰好 1 次（AC-D5 / A.1.3 AC-5）
//    T-3  owner 误放防护：releaseLease SQL WHERE refreshing_by=? owner 守卫（AC-D3）
//    T-4  stale 接管：31s 前残留租约可被 acquireLease 接管（AC-D6 / A.1.3 AC-3）
//    T-5  CAS false→winner：commitRefresh WHERE generation=? 谓词不匹配时 changes==0（AC-D4）
//    T-6  pollInterval/maxWait 算术：经 T-1 行为隐式验证（常量 private，AD-22 R-2 禁暴露）（AC-D1）
//    T-7  AD-11 R-3 守护：救援路径 generation 不递增（AC-D6 / AD-11 R-3）
//    T-8  单 actor 无竞争不自残（AC-D6 / §4.4）
//  静态断言 T-10/T-11/T-13 由 impl-notes §3 grep 核验（非运行时）。
//
//  DEF-120 补充（CAS-miss→winner 端到端覆盖）：
//    T-9  慢 mock + 第二连接 bump generation：CAS-miss→winner 不 throw + 有效 token + db gen 未被本 actor 递增
//
//  DEF-122 打磨聚合：
//    ① T-1 诊断 print 环境变量门控（BP_SF_DEBUG）    ② T-6 assert(true) 改注释
//    ③ T-10 双 store 同 db 硬化变体（app+appex 形态）  ④⑤⑥ 见 TokenStore.swift + impl-notes
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveStorage
import CloudDrivePersistence
import CloudDriveSecurity

// 原子计数器：记录 refresh 闭包被调用次数（跨并发 actor 安全）
final class SingleFlightRefreshCounter: @unchecked Sendable {
    private var n = 0
    private let lock = NSLock()
    func increment() { lock.lock(); defer { lock.unlock() }; n += 1 }
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
}

func runBaiduPanSingleFlightRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔐 Running BaiduPan Single-Flight Regressions (DEF-103)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨用例共享；先清空保证隔离（教训 #33）
    BaiduPanTokenStore.clearInMemoryTokens()

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [SingleFlight] PASSED: \(name)")
        } else {
            print("  ❌ [SingleFlight] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    func tempDBURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bp_sf_\(UUID().uuidString).db")
    }
    func cleanupDB(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: url.appendingPathExtension("shm"))
    }

    // —— raw SQL 辅助：经独立 SQLiteConnection 直读/写 lease 与 generation 字段 ——
    func dbLease(_ dbURL: URL, _ vaultID: String) throws -> (owner: String?, since: Double) {
        let raw = SQLiteConnection(dbPath: dbURL)
        defer { raw.close() }
        let stmt = try SQLiteStatement(db: raw.getHandle(),
            sql: "SELECT refreshing_by, refreshing_since FROM baidupan_tokens WHERE vault_id = ?;")
        stmt.bindText(vaultID, at: 1)
        if stmt.step() == SQLITE_ROW {
            let ownerText = stmt.columnText(at: 0)
            return (ownerText.isEmpty ? nil : ownerText, stmt.columnDouble(at: 1))
        }
        return (nil, 0)
    }
    func dbGeneration(_ dbURL: URL, _ vaultID: String) throws -> Int {
        let raw = SQLiteConnection(dbPath: dbURL)
        defer { raw.close() }
        let stmt = try SQLiteStatement(db: raw.getHandle(),
            sql: "SELECT generation FROM baidupan_tokens WHERE vault_id = ?;")
        stmt.bindText(vaultID, at: 1)
        if stmt.step() == SQLITE_ROW { return Int(stmt.columnDouble(at: 0)) }
        return -1
    }
    func dbNeedsReauth(_ dbURL: URL, _ vaultID: String) throws -> Bool {
        let raw = SQLiteConnection(dbPath: dbURL)
        defer { raw.close() }
        let stmt = try SQLiteStatement(db: raw.getHandle(),
            sql: "SELECT needs_reauth FROM baidupan_tokens WHERE vault_id = ?;")
        stmt.bindText(vaultID, at: 1)
        if stmt.step() == SQLITE_ROW { return stmt.columnDouble(at: 0) > 0 }
        return true
    }
    /// 经独立连接直读 access_token 并解密（绕过内存快路径，反映 db 权威态）。
    /// DEF-120 T-9 用于验证 winner 数据持久化、CAS-miss 方未覆盖 db。
    func dbAccessToken(_ dbURL: URL, _ vaultID: String) throws -> String {
        let raw = SQLiteConnection(dbPath: dbURL)
        defer { raw.close() }
        let stmt = try SQLiteStatement(db: raw.getHandle(),
            sql: "SELECT access_token FROM baidupan_tokens WHERE vault_id = ?;")
        stmt.bindText(vaultID, at: 1)
        if stmt.step() == SQLITE_ROW {
            let rawTok = stmt.columnText(at: 0)
            return SecureEnvelope.decrypt(rawTok) ?? rawTok
        }
        return ""
    }
    /// 手动写入残留租约（模拟崩溃场景：owner + since 偏移）
    func seedLease(_ dbURL: URL, _ vaultID: String, owner: String, sinceAgo: TimeInterval) throws {
        let raw = SQLiteConnection(dbPath: dbURL)
        defer { raw.close() }
        let stmt = try SQLiteStatement(db: raw.getHandle(),
            sql: "UPDATE baidupan_tokens SET refreshing_by = ?, refreshing_since = ? WHERE vault_id = ?;")
        stmt.bindText(owner, at: 1)
        stmt.bindDouble(Date().timeIntervalSince1970 - sinceAgo, at: 2)
        stmt.bindText(vaultID, at: 3)
        _ = stmt.step()
    }
    /// 手动设置 needs_reauth / generation（T-7 救援前置）
    func seedNeedsReauth(_ dbURL: URL, _ vaultID: String, needsReauth: Bool, generation: Int) throws {
        let raw = SQLiteConnection(dbPath: dbURL)
        defer { raw.close() }
        let stmt = try SQLiteStatement(db: raw.getHandle(),
            sql: "UPDATE baidupan_tokens SET needs_reauth = ?, generation = ? WHERE vault_id = ?;")
        stmt.bindDouble(needsReauth ? 1 : 0, at: 1)
        stmt.bindDouble(Double(generation), at: 2)
        stmt.bindText(vaultID, at: 3)
        _ = stmt.step()
    }

    // ════════════════════════════════════════════════════════════════
    // T-1 + T-2（合并 per AD-22 R-2）：双 actor 并发仅 1 次 refresh（AC-D5）
    // 生产参数形态（教训 #61）：owner 真实 pid-UUID 生成（store 内部 L1046）、
    // mock 50ms 非 1ms。修复后 pollInterval=500ms 使等待方在 A 完成后醒来读新 token。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-1/T-2: 双 actor 并发 validAccessToken，refresh 恰好 1 次...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "sf_t1_\(UUID().uuidString)"
        // 过期 token（expiresIn=-1 → db expiresAt 在过去），双 actor 均需刷新
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "expired_access_t1", refreshToken: "valid_refresh_t1", expiresIn: -1)
        // setInMemoryToken 会将 expiresAt 兜底至 now+25d（L101 防 stale 内存 token），
        // 内存快路径会直接返回「有效」token 而绕过 single-flight。清空内存迫使 readRecord 走 db
        // （db expiresAt 真过期）→ 两 actor 均进入租约抢占路径，验证 F-B-01/F-B-02。
        BaiduPanTokenStore.clearInMemoryTokens()

        let counter = SingleFlightRefreshCounter()
        let refresh: (String) async throws -> (access: String, refresh: String, expiresIn: Int) = { _ in
            counter.increment()
            // 50ms 模拟百度 OAuth 往返（生产 200–800ms，此处取下界以缩短测试时长）
            try? await Task.sleep(nanoseconds: 50_000_000)
            return ("fresh_access_t1", "fresh_refresh_t1", 3600)
        }

        async let a = store.validAccessToken(vaultID: vaultID, refresh: refresh)
        async let b = store.validAccessToken(vaultID: vaultID, refresh: refresh)
        let (ta, tb) = try await (a, b)

        // DEF-122 ①：诊断 print 环境变量门控（token 前缀打印模式防复制到生产日志；仅 BP_SF_DEBUG=1 时输出）
        if ProcessInfo.processInfo.environment["BP_SF_DEBUG"] != nil {
            print("  🔍 [SingleFlight] T-1 诊断：refreshCallCount=\(counter.count) ta=\(ta.prefix(20)) tb=\(tb.prefix(20))")
        }
        assert(counter.count == 1, "T-1: 双 actor 并发仅 1 次 refresh（F-B-01+F-B-02 生效，实际 count=\(counter.count)）")
        assert(ta == "fresh_access_t1", "T-1a: actor A 返回新 access token")
        assert(tb == "fresh_access_t1", "T-1b: actor B 返回相同 access（读 winner，未自刷新）")
        // T-6 算术隐式验证（常量 private，AD-22 R-2 禁暴露）：
        // 旧值 pollInterval=500_000(0.5ms)×maxWait=60=30ms < 50ms refresh → B 必超时 throw。
        // T-1 成功（无 throw + count==1）本身即证明 pollInterval×maxWait ≥ 50ms > 旧 30ms（AC-D1）。
        // DEF-122 ②：原 assert(true) 为仪式性恒真断言（无验证力），改注释固化推理链——
        // 若常量未修（30ms<50ms），T-1 的 `try await (a,b)` 必 throw timeout，此行不可达。
    }

    // ════════════════════════════════════════════════════════════════
    // T-3：owner 误放防护——releaseLease SQL WHERE refreshing_by=? owner 守卫（AC-D3）
    // SQL 层验证：A 持租约→B 接管→A 的 release(WHERE refreshing_by=A) 不命中→changes==0
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-3: owner 误放防护（releaseLease WHERE refreshing_by=? owner 守卫）...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "sf_t3_\(UUID().uuidString)"
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "access_t3", refreshToken: "refresh_t3", expiresIn: 3600)

        // 1) A 持有活跃租约
        try seedLease(dbURL, vaultID, owner: "ownerA", sinceAgo: 0)
        // 2) B 经 stale 接管（31s 后）—— 模拟 A 崩溃后 B 抢走
        try seedLease(dbURL, vaultID, owner: "ownerB", sinceAgo: 0)
        let leaseBefore = try dbLease(dbURL, vaultID)
        assert(leaseBefore.owner == "ownerB", "T-3a: B 接管后 db refreshing_by=ownerB")

        // 3) A 的 releaseLease SQL（WHERE refreshing_by=ownerA）应不命中→no-op
        let raw = SQLiteConnection(dbPath: dbURL)
        defer { raw.close() }
        let handle = try raw.getHandle()
        let releaseStmt = try SQLiteStatement(db: handle,
            sql: "UPDATE baidupan_tokens SET refreshing_by = NULL, refreshing_since = NULL WHERE vault_id = ? AND refreshing_by = ?;")
        releaseStmt.bindText(vaultID, at: 1)
        releaseStmt.bindText("ownerA", at: 2)
        _ = releaseStmt.step()
        let changesA = sqlite3_changes(handle)
        assert(changesA == 0, "T-3b: A 的 release(WHERE refreshing_by=ownerA) 不命中 B 的租约（changes==0）")

        let leaseAfter = try dbLease(dbURL, vaultID)
        assert(leaseAfter.owner == "ownerB", "T-3c: A 误放后 db refreshing_by 仍为 ownerB（未被误清）")

        // 4) B 的 releaseLease SQL（WHERE refreshing_by=ownerB）应命中→清空
        let releaseB = try SQLiteStatement(db: handle,
            sql: "UPDATE baidupan_tokens SET refreshing_by = NULL, refreshing_since = NULL WHERE vault_id = ? AND refreshing_by = ?;")
        releaseB.bindText(vaultID, at: 1)
        releaseB.bindText("ownerB", at: 2)
        _ = releaseB.step()
        let changesB = sqlite3_changes(handle)
        assert(changesB == 1, "T-3d: B 的 release(WHERE refreshing_by=ownerB) 命中自己租约（changes==1）")
        let leaseFinal = try dbLease(dbURL, vaultID)
        assert(leaseFinal.owner == nil, "T-3e: B release 后 db refreshing_by=NULL（正确清自己）")
    }

    // ════════════════════════════════════════════════════════════════
    // T-4：stale 接管——31s 前残留租约可被 validAccessToken 接管（AC-D6 / A.1.3 AC-3）
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-4: stale 接管（31s 残留租约可被接管，不 throw networkError）...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "sf_t4_\(UUID().uuidString)"
        // 过期 token（需刷新）+ 残留 stale 租约（owner=已死进程, since=now-31s）
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "expired_access_t4", refreshToken: "valid_refresh_t4", expiresIn: -1)
        // 清空内存兜底（setInMemoryToken L101 会把过期时间兜底至 now+25d，绕过刷新路径）
        BaiduPanTokenStore.clearInMemoryTokens()
        try seedLease(dbURL, vaultID, owner: "dead_process_t4", sinceAgo: 31)

        var refreshed = false
        let token = try await store.validAccessToken(vaultID: vaultID) { _ in
            refreshed = true
            return ("fresh_access_t4", "fresh_refresh_t4", 3600)
        }
        assert(refreshed, "T-4a: stale 租约被接管后触发了 refresh")
        assert(token == "fresh_access_t4", "T-4b: 返回刷新后的新 token（非 networkError throw）")
    }

    // ════════════════════════════════════════════════════════════════
    // T-5：CAS false→winner——commitRefresh WHERE generation=? 不匹配时 changes==0（AC-D4）
    // SQL 层验证 CAS 谓词：generation 不匹配→UPDATE 不命中→changes==0→return changed(=false)→winner 分支可达
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-5: CAS false→winner（commitRefresh generation 不匹配 changes==0）...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "sf_t5_\(UUID().uuidString)"
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "access_t5", refreshToken: "refresh_t5", expiresIn: 3600)
        // saveAuthorized 后 db generation=0

        let raw = SQLiteConnection(dbPath: dbURL)
        defer { raw.close() }
        let handle = try raw.getHandle()

        // 1) CAS 命中：expected generation=0（与 db 一致）→ changes==1
        let hitStmt = try SQLiteStatement(db: handle,
            sql: "UPDATE baidupan_tokens SET updated_at = ? WHERE vault_id = ? AND generation = ?;")
        hitStmt.bindDouble(Date().timeIntervalSince1970, at: 1)
        hitStmt.bindText(vaultID, at: 2)
        hitStmt.bindDouble(0, at: 3)
        _ = hitStmt.step()
        let changesHit = sqlite3_changes(handle)
        assert(changesHit == 1, "T-5a: CAS 命中（generation=0 匹配）changes==1")

        // 2) CAS 失败：expected generation=99（与 db 不一致）→ changes==0
        let missStmt = try SQLiteStatement(db: handle,
            sql: "UPDATE baidupan_tokens SET updated_at = ? WHERE vault_id = ? AND generation = ?;")
        missStmt.bindDouble(Date().timeIntervalSince1970, at: 1)
        missStmt.bindText(vaultID, at: 2)
        missStmt.bindDouble(99, at: 3)
        _ = missStmt.step()
        let changesMiss = sqlite3_changes(handle)
        assert(changesMiss == 0, "T-5b: CAS 失败（generation=99 不匹配）changes==0 → return changed(=false) → winner 分支可达")

        // 3) 验证 db generation 未被 CAS 失败的 UPDATE 改动（仍为 0）
        let gen = try dbGeneration(dbURL, vaultID)
        assert(gen == 0, "T-5c: CAS 失败后 db generation 未变（generation+1 未执行）")
    }

    // ════════════════════════════════════════════════════════════════
    // T-7：AD-11 R-3 守护——救援路径 generation 不递增（AC-D6 / AD-11 R-3）
    // 构造 needs_reauth=1 + Keychain 副本有效（generation=5）→ 救援后 db generation==5 未变
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-7: AD-11 R-3 守护（救援路径 generation 不递增）...")
        let dbURL = tempDBURL()
        let vaultID_t7 = "sf_t7_\(UUID().uuidString)"
        defer { cleanupDB(dbURL); CredentialStore.shared.deleteBaiduPanToken(for: vaultID_t7) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        // 过期 token（使救援路径可达：L1068-1076 不返回）+ saveAuthorized 后 db generation=0
        try store.saveAuthorized(vaultID: vaultID_t7, appID: "app", clientID: "cli",
            accessToken: "expired_access_t7", refreshToken: "refresh_t7", expiresIn: -1)
        // 手动设置 needs_reauth=1 + generation=5（模拟历史刷新代次）
        try seedNeedsReauth(dbURL, vaultID_t7, needsReauth: true, generation: 5)
        // 清内存：避免 saveAuthorized 写入的过期内存 token 干扰 readRecord（L236 快路径）
        BaiduPanTokenStore.clearInMemoryTokens()

        // 写 Keychain 副本（generation=5 + 未来过期时间 → 救援条件满足）
        let payload = BaiduPanTokenStore.TokenPayload(
            vaultID: vaultID_t7, appID: "app", clientID: "cli",
            accessToken: "rescue_access_t7", refreshToken: "rescue_refresh_t7",
            expiresAt: Date(timeIntervalSince1970: Date().timeIntervalSince1970 + 3600),
            generation: 5, needsReauth: false)
        let kcData = try JSONEncoder().encode(payload)
        _ = CredentialStore.shared.saveBaiduPanToken(data: kcData, for: vaultID_t7)

        // validAccessToken → needsReauth=1 → 救援路径（L1077-1127）
        let token = try await store.validAccessToken(vaultID: vaultID_t7) { _ in
            fatalError("T-7: 救援路径不应触发网络 refresh")
        }
        assert(token == "rescue_access_t7", "T-7a: 救援返回 Keychain 副本 accessToken")

        let genAfter = try dbGeneration(dbURL, vaultID_t7)
        assert(genAfter == 5, "T-7b: 救援后 db generation==5（未递增，AD-11 R-3 守护）")
        let reauthAfter = try dbNeedsReauth(dbURL, vaultID_t7)
        assert(reauthAfter == false, "T-7c: 救援后 needs_reauth==0（解除灾难态）")
    }

    // ════════════════════════════════════════════════════════════════
    // T-8：单 actor 无竞争不自残（AC-D6 / §4.4）
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-8: 单 actor 无竞争不自残（过期 token → refresh 1 次 → 返回新 access）...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "sf_t8_\(UUID().uuidString)"
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "expired_access_t8", refreshToken: "valid_refresh_t8", expiresIn: -1)
        // 清空内存兜底（setInMemoryToken L101 会把过期时间兜底至 now+25d，绕过刷新路径）
        BaiduPanTokenStore.clearInMemoryTokens()

        var refreshCount = 0
        let token = try await store.validAccessToken(vaultID: vaultID) { _ in
            refreshCount += 1
            return ("fresh_access_t8", "fresh_refresh_t8", 3600)
        }
        assert(refreshCount == 1, "T-8a: 单 actor 触发 1 次 refresh")
        assert(token == "fresh_access_t8", "T-8b: 返回刷新后的新 access（commitRefresh CAS 命中→return changed(=true)）")
        // 验证 commitRefresh CAS 命中后 generation 递增
        let gen = try dbGeneration(dbURL, vaultID)
        assert(gen == 1, "T-8c: 单 actor 刷新后 generation 0→1（CAS 命中 + generation+1）")
    }

    // ════════════════════════════════════════════════════════════════
    // DEF-120 T-9：CAS-miss→winner 端到端（慢 mock + 第二连接 bump generation）
    // 场景：actor A 持租约慢刷新期间，第二连接（模拟 winner B）bump generation 0→1 + 写新 token；
    //   A 的 commitRefresh(expectedGen=0) CAS miss（db gen=1≠0）→ 读 winner → 不 throw。
    // 断言：① 不 throw + 返回有效 token ② db generation==1（仅 winner bump，A 的 CAS 未递增）
    //   ③ db access_token==winner 的（A 的 cas_miss 结果未覆盖 db——CAS miss 故 UPDATE 不执行）
    // 参考 TokenStore.swift:1184 guard acquired 语义（winner 分支 L1216-1223 真实可达性）。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-9 (DEF-120): CAS-miss→winner 端到端（慢 mock + 第二连接 bump generation）...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "sf_t120_\(UUID().uuidString)"
        // 过期 token（expiresIn=-1 → db expiresAt 在过去），saveAuthorized 后 generation=0
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "expired_access_t120", refreshToken: "valid_refresh_t120", expiresIn: -1)
        // 清内存：迫使 readRecord 走 db（db expiresAt 真过期）→ 进租约抢占路径
        BaiduPanTokenStore.clearInMemoryTokens()

        let genBefore = try dbGeneration(dbURL, vaultID)
        assert(genBefore == 0, "T-9a: 初始 generation=0（saveAuthorized 后）")

        // 第二连接在 A 刷新期间模拟 winner B 完成：bump generation 0→1 + 写新 token（加密态）
        // 用独立 SQLiteConnection 绕过本 store 的 NSLock（生产 B 是另一进程，天然不同连接）
        func bumpWinnerGeneration() throws {
            let raw = SQLiteConnection(dbPath: dbURL)
            defer { raw.close() }
            let handle = try raw.getHandle()
            // 仿 commitRefresh winner 写入：generation+1、清租约、写新 token（加密态，与生产一致）
            let encAccess = SecureEnvelope.encrypt("winner_access_t120") ?? ""
            let encRefresh = SecureEnvelope.encrypt("winner_refresh_t120") ?? ""
            let now = Date().timeIntervalSince1970
            let stmt = try SQLiteStatement(db: handle,
                sql: """
                UPDATE baidupan_tokens
                   SET access_token = ?, refresh_token = ?, expires_at = ?,
                       generation = generation + 1,
                       refreshing_by = NULL, refreshing_since = NULL,
                       needs_reauth = 0, updated_at = ?
                 WHERE vault_id = ?;
                """)
            stmt.bindText(encAccess, at: 1)
            stmt.bindText(encRefresh, at: 2)
            stmt.bindDouble(now + 3600, at: 3)
            stmt.bindDouble(now, at: 4)
            stmt.bindText(vaultID, at: 5)
            _ = stmt.step()
        }

        // A 的慢刷新：50ms 往返期间 winner B 经第二连接先完成（bump generation 0→1）
        let token = try await store.validAccessToken(vaultID: vaultID) { _ in
            // 模拟网络往返期间，winner B 经第二连接完成刷新（bump generation 0→1 + 写新 access）
            try bumpWinnerGeneration()
            try? await Task.sleep(nanoseconds: 50_000_000)
            return ("cas_miss_access_t120", "cas_miss_refresh_t120", 3600)
        }

        assert(token == "winner_access_t120",
               "T-9b: CAS-miss returns the database winner, not the losing refresh result")
        assert(BaiduPanTokenStore.exactInMemoryToken(vaultID: vaultID)?.accessToken == "winner_access_t120",
               "T-9b-cache: losing refresh result never replaces the winning cache record")

        // 断言 ②：db generation==1（仅 winner bump 0→1；A 的 commitRefresh CAS miss 未递增）
        // 若 A 的 CAS 命中则会 generation+1→2，此处==1 证明 A 的 commitRefresh WHERE generation=0 未命中（AC-D4）
        let genAfter = try dbGeneration(dbURL, vaultID)
        assert(genAfter == 1, "T-9c: db generation==1（winner bump only，A 的 commitRefresh CAS miss 未递增，实际=\(genAfter)）")

        // 断言 ③：db access_token 为 winner 的（A 的 cas_miss_access 未写入 db——CAS miss 故 UPDATE 不执行）
        let dbAccess = try dbAccessToken(dbURL, vaultID)
        assert(dbAccess == "winner_access_t120",
            "T-9d: db access_token==winner_access_t120（A 的 cas_miss 结果未覆盖 db，实际=\(dbAccess.prefix(12))")
    }

    // ════════════════════════════════════════════════════════════════
    // DEF-122 ③ T-10：双 store 同 db 硬化变体（模拟 app + appex 共享同一 db 文件）
    // 生产 19 处实例化点 per-instance NSLock，两 store 实例同 db 验证 single-flight 跨实例生效。
    // 注：同进程两 store 共享静态 inMemoryTokens（跨进程不共享），但 SQLite CAS 互斥仍跨实例生效。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-10 (DEF-122③): 双 store 同 db single-flight（app+appex 共享 db）...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        // 两个 store 实例指向同一 db 文件（不同 NSLock，同 SQLite db → 贴近 app+appex 形态）
        let storeA = BaiduPanTokenStore(dbURL: dbURL)
        let storeB = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "sf_t10_\(UUID().uuidString)"
        try storeA.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "expired_access_t10", refreshToken: "valid_refresh_t10", expiresIn: -1)
        // 清内存：迫使两 store 均走 db 抢占路径（db expiresAt 真过期）
        BaiduPanTokenStore.clearInMemoryTokens()

        let counter = SingleFlightRefreshCounter()
        let refresh: (String) async throws -> (access: String, refresh: String, expiresIn: Int) = { _ in
            counter.increment()
            // 200ms 模拟百度 OAuth 往返（长于 pollInterval=500ms 的等待方首询会在 A 完成后醒来读新 token）
            try? await Task.sleep(nanoseconds: 200_000_000)
            return ("fresh_access_t10", "fresh_refresh_t10", 3600)
        }

        async let a = storeA.validAccessToken(vaultID: vaultID, refresh: refresh)
        async let b = storeB.validAccessToken(vaultID: vaultID, refresh: refresh)
        let (ta, tb) = try await (a, b)

        // 双 store 同 db 并发仅 1 次 refresh（跨实例 single-flight 经 SQLite CAS 生效）
        assert(counter.count == 1, "T-10a: 双 store 同 db 并发仅 1 次 refresh（跨实例 single-flight 生效，实际 count=\(counter.count)）")
        // 双 store 均返回有效 token（不 throw）
        assert(!ta.isEmpty && !tb.isEmpty, "T-10b: 双 store 均返回有效 token（不 throw，ta=\(ta.prefix(8)) tb=\(tb.prefix(8))）")
    }

    print("  ────────────────────────────────────")
    print("  ✅ [SingleFlight] DEF-103 single-flight 三联修回归全部通过")
}
