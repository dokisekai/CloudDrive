//
//  BaiduPanTokenRotationRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-A.1.3 回归：token 轮换定时器增强（AppState+TokenRotation / BaiduPan）
//
//  运行时断言（本文件，TokenStore 层可达——AppState 在 app target，CloudDriveTestsRunner
//  不依赖 CloudDriveApp，故 AppState 方法无法在测试中直接调用；AppState 层逻辑由 impl-notes
//  §4 静态 grep 核验）：
//    T-1  双 actor 并发 validAccessToken，refresh 闭包被调用恰好 1 次（AC-5 / R-04）
//         DEF-103 已修 pollInterval=500ms / maxWaitIterations=62（31s 窗口），50ms mock 在窗口内。
//    T-3  网络瞬断失败后凭据不丢：refresh throw URLError → record accessToken/refreshToken
//         非空 + generation 未变（AC-2 ①②③「不丢凭据」）。
//         ⚠️ needs_reauth 经 validAccessToken L1188-1192 在任意刷新错误下被置 true（含网络错误），
//            与 AC-2 ④「needs_reauth 仅在 refresh_token 真失效时置位」冲突——该属 TokenStore 行为
//            （禁碰区，见 impl-notes §3 偏离 D-3）；本用例断言凭据保留（可测部分），needs_reauth
//            状态在 T-4 侧覆盖。
//    T-4  refresh_token 真失效：refresh throw StorageError.authenticationFailed → record
//         accessToken/refreshToken 非空 + generation 未变 + needs_reauth=true（AC-2 ④ 真失效态）。
//    T-9  broadcastExistingTokens 幂等：连续两次调用不抛错、db 记录不变（B-9）。
//
//  既有覆盖（DEF-103 BaiduPanSingleFlightRegression，同测试链注册运行）：
//    T-5  30s stale 租约接管（AC-3）—— singleflight T-4
//    T-6  AD-11 R-3 救援路径 generation 不递增（AC-4）—— singleflight T-7
//    T-7  commitRefresh CAS 谓词 grep（AC-4）—— impl-notes §4 静态 grep
//
//  静态 grep 断言（AppState 层，impl-notes §4 核验）：
//    T-2/T-8/T-10/T-11/T-12/T-14/T-15
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveStorage
import CloudDrivePersistence
import CloudDriveSecurity
@testable import CloudDriveSupport

// 原子计数器：记录 refresh 闭包被调用次数（跨并发 actor 安全）
final class TokenRotationRefreshCounter: @unchecked Sendable {
    private var n = 0
    private let lock = NSLock()
    func increment() { lock.lock(); defer { lock.unlock() }; n += 1 }
    var count: Int { lock.lock(); defer { lock.unlock() }; return n }
}

func runBaiduPanTokenRotationRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔄 Running BaiduPan Token Rotation Regressions (REQ001-A.1.3)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨用例共享；先清空保证隔离（教训 #33 / B-12）
    BaiduPanTokenStore.clearInMemoryTokens()

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [TokenRotation] PASSED: \(name)")
        } else {
            print("  ❌ [TokenRotation] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    func tempDBURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bp_rot_\(UUID().uuidString).db")
    }
    func cleanupDB(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: url.appendingPathExtension("shm"))
    }

    // raw SQL 辅助：经独立 SQLiteConnection 直读 generation / needs_reauth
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

    // ════════════════════════════════════════════════════════════════
    // T-1：双 actor 并发 validAccessToken，refresh 恰好 1 次（AC-5 / R-04）
    // 真实 50ms mock（AD-17 R-1：DEF-103 已修窗口，50ms 在 31s 窗口内）。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-1: 双 actor 并发 validAccessToken，refresh 恰好 1 次...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "rot_t1_\(UUID().uuidString)"
        // 过期 token（expiresIn=-1 → db expiresAt 在过去），双 actor 均需刷新
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "expired_access_t1", refreshToken: "valid_refresh_t1", expiresIn: -1)
        // setInMemoryToken 会将 expiresAt 兜底至 now+25d（L101），内存快路径会直接返回绕过 single-flight；
        // 清空内存迫使 readRecord 走 db（db expiresAt 真过期）→ 两 actor 均进入租约抢占路径。
        BaiduPanTokenStore.clearInMemoryTokens()

        let counter = TokenRotationRefreshCounter()
        let refresh: (String) async throws -> (access: String, refresh: String, expiresIn: Int) = { _ in
            counter.increment()
            // 50ms 模拟百度 OAuth 往返（生产 200–800ms，取下界缩短测试时长）
            try? await Task.sleep(nanoseconds: 50_000_000)
            return ("fresh_access_t1", "fresh_refresh_t1", 3600)
        }

        async let a = store.validAccessToken(vaultID: vaultID, refresh: refresh)
        async let b = store.validAccessToken(vaultID: vaultID, refresh: refresh)
        let (ta, tb) = try await (a, b)

        print("  🔍 [TokenRotation] T-1 诊断：refreshCallCount=\(counter.count) ta=\(ta.prefix(20)) tb=\(tb.prefix(20))")
        assert(counter.count == 1, "T-1: 双 actor 并发仅 1 次 refresh（AC-5，实际 count=\(counter.count)）")
        assert(ta == "fresh_access_t1", "T-1a: actor A 返回新 access token")
        assert(tb == "fresh_access_t1", "T-1b: actor B 返回相同 access（读 winner，未自刷新）")
    }

    // ════════════════════════════════════════════════════════════════
    // T-3：网络瞬断失败后凭据不丢（AC-2 ①②③「不丢凭据」）
    // 注入 refresh throw URLError（非 authenticationFailed）→ validAccessToken catch
    // (L1188-1192) markNeedsReauth + rethrow → 读 record 断言 token 非空 + generation 未变。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-3: 网络瞬断失败后凭据不丢（accessToken/refreshToken 非空 + generation 未变）...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "rot_t3_\(UUID().uuidString)"
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "db_access_t3", refreshToken: "db_refresh_t3", expiresIn: -1)
        BaiduPanTokenStore.clearInMemoryTokens()
        let genBefore = try dbGeneration(dbURL, vaultID)

        var threwNetwork = false
        do {
            _ = try await store.validAccessToken(vaultID: vaultID) { _ in
                throw URLError(.notConnectedToInternet)
            }
        } catch URLError.notConnectedToInternet {
            threwNetwork = true
        } catch {
            // validAccessToken rethrows 原始 URLError；若被包装为其他类型视为失败
            threwNetwork = false
        }
        assert(threwNetwork, "T-3a: 网络失败正确 rethrow URLError")

        let record = try store.readRecordPublic(vaultID)
        assert(record != nil, "T-3b: 失败后 record 仍存在（未清空）")
        assert(!(record?.accessToken.isEmpty ?? true), "T-3c: accessToken 保留（不丢凭据）")
        assert(!(record?.refreshToken.isEmpty ?? true), "T-3d: refreshToken 保留（不丢凭据）")
        let genAfter = try dbGeneration(dbURL, vaultID)
        assert(genAfter == genBefore, "T-3e: generation 未变（\(genBefore)→\(genAfter)，未被错误递增）")
        // needs_reauth：validAccessToken L1188-1192 在任意刷新错误下 markNeedsReauth（含网络错误）。
        // 与 AC-2 ④「needs_reauth 仅在 refresh_token 真失效时置位」冲突——属 TokenStore 行为（禁碰区），
        // 见 impl-notes §3 偏离 D-3。此处仅记录现状，不在本用例断言 needs_reauth=false（避免假绿）。
        let nr = try dbNeedsReauth(dbURL, vaultID)
        print("  ℹ️ [TokenRotation] T-3 注：网络失败后 needs_reauth=\(nr)（TokenStore L1188-1192 行为，见 impl-notes §3 D-3）")
    }

    // ════════════════════════════════════════════════════════════════
    // T-4：refresh_token 真失效 → needs_reauth=true + 凭据保留（AC-2 ④ 真失效态）
    // 注入 refresh throw StorageError.authenticationFailed → markNeedsReauth + rethrow。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-4: refresh_token 真失效 → needs_reauth=true + 凭据保留...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "rot_t4_\(UUID().uuidString)"
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "db_access_t4", refreshToken: "db_refresh_t4", expiresIn: -1)
        BaiduPanTokenStore.clearInMemoryTokens()
        let genBefore = try dbGeneration(dbURL, vaultID)

        var threwAuth = false
        do {
            _ = try await store.validAccessToken(vaultID: vaultID) { _ in
                throw StorageError.authenticationFailed
            }
        } catch StorageError.authenticationFailed {
            threwAuth = true
        } catch {
            threwAuth = false
        }
        assert(threwAuth, "T-4a: refresh_token 失效正确 rethrow authenticationFailed")

        let record = try store.readRecordPublic(vaultID)
        assert(record != nil, "T-4b: 失败后 record 仍存在")
        assert(!(record?.accessToken.isEmpty ?? true), "T-4c: accessToken 保留（不丢凭据）")
        assert(!(record?.refreshToken.isEmpty ?? true), "T-4d: refreshToken 保留（不丢凭据）")
        let genAfter = try dbGeneration(dbURL, vaultID)
        assert(genAfter == genBefore, "T-4e: generation 未变（\(genBefore)→\(genAfter)）")
        let nr = try dbNeedsReauth(dbURL, vaultID)
        assert(nr, "T-4f: needs_reauth=true（refresh_token 真失效置位，AC-2 ④）")
    }

    // ════════════════════════════════════════════════════════════════
    // T-9：broadcastExistingTokens 幂等（B-9）
    // 连续两次调用不抛错、db 记录不变（broadcast 是 SELECT → saveToDefaults，不写 db）。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-9: broadcastExistingTokens 幂等（两次调用不抛错 + db 记录不变）...")
        let dbURL = tempDBURL()
        let vaultID = "rot_t9_\(UUID().uuidString)"
        defer {
            cleanupDB(dbURL)
            // 清理 broadcast 可能写入 sharedDefaults / Keychain 的测试副本
            if let defaults = UserDefaults(suiteName: "5M96Q46T25.group.net.aabg.CloudDrive") {
                defaults.removeObject(forKey: "baidupan_token_\(vaultID)")
            }
            CredentialStore.shared.deleteBaiduPanToken(for: vaultID)
        }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        // 写入未过期 token（broadcast 仅广播 Date() < exp 的记录）
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "live_access_t9", refreshToken: "live_refresh_t9", expiresIn: 3600)
        let genBefore = try dbGeneration(dbURL, vaultID)
        let accBefore = try store.readRecordPublic(vaultID)?.accessToken

        // 连续两次 broadcast（didRotate 时 rotateBaiduTokens 会调一次；此处验证幂等）
        store.broadcastExistingTokens()
        store.broadcastExistingTokens()

        let genAfter = try dbGeneration(dbURL, vaultID)
        let accAfter = try store.readRecordPublic(vaultID)?.accessToken
        assert(genAfter == genBefore, "T-9a: broadcast 后 db generation 未变（\(genBefore)→\(genAfter)）")
        assert(accAfter == accBefore, "T-9b: broadcast 后 db accessToken 未变（幂等，不回写 db）")
        assert(accAfter == "live_access_t9", "T-9c: db accessToken 仍为原值")
    }

    // ════════════════════════════════════════════════════════════════
    // T-11（防 needs_reauth 震荡）：peer 已刷成功 → auth 失败不置 needs_reauth，复用 peer token
    // 场景：进程 A 持租约刷新（用旧 refresh_token），刷新期间 peer B 经第二连接刷成功
    //   （bump generation 0→1 + 写有效新 token），A 的 refresh 随后抛 authenticationFailed
    //   （A 用的是已被 B 换发的旧 refresh_token → 服务端判失效）。
    // 期望：validAccessToken 的 catch 防震荡检查发现 db generation 已递增 + peer token 有效
    //   → 不置 needs_reauth，返回 peer 的有效 access_token（消除掉线/恢复震荡）。
    // 对照 T-4：T-4 是单进程真失效（generation 不变）→ 仍置 needs_reauth。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-11: 防震荡——peer 已刷成功，auth 失败不置 needs_reauth 并复用 peer token...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "rot_t11_\(UUID().uuidString)"
        // 过期 token（expiresIn=-1），saveAuthorized 后 generation=0
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "expired_access_t11", refreshToken: "stale_refresh_t11", expiresIn: -1)
        BaiduPanTokenStore.clearInMemoryTokens()
        let genBefore = try dbGeneration(dbURL, vaultID)
        assert(genBefore == 0, "T-11a: 初始 generation=0")

        // A 的刷新闭包内：第二连接模拟 peer B 刷成功（bump generation 0→1 + 写有效新 token），
        // 随后 A 的 refresh 抛 authenticationFailed（A 用旧 refresh_token 被服务端判失效）。
        func peerRefreshWins() throws {
            let raw = SQLiteConnection(dbPath: dbURL)
            defer { raw.close() }
            let handle = try raw.getHandle()
            let encAccess = SecureEnvelope.encrypt("peer_access_t11") ?? ""
            let encRefresh = SecureEnvelope.encrypt("peer_refresh_t11") ?? ""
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

        var threwAuth = false
        var returnedToken = ""
        do {
            returnedToken = try await store.validAccessToken(vaultID: vaultID) { _ in
                // peer B 先刷成功（generation 0→1）
                try peerRefreshWins()
                // A 随后用旧 refresh_token 刷新 → 服务端判失效
                throw StorageError.authenticationFailed
            }
        } catch StorageError.authenticationFailed {
            threwAuth = true
        } catch {
            threwAuth = false
        }

        assert(!threwAuth, "T-11b: 防震荡生效——不 throw authenticationFailed，复用 peer token")
        assert(returnedToken == "peer_access_t11",
            "T-11c: 返回 peer 刷出的有效 access_token（实际=\(returnedToken.prefix(16))）")
        let nr = try dbNeedsReauth(dbURL, vaultID)
        assert(!nr, "T-11d: needs_reauth 未置位（peer 已刷成功，假失效不判死，消除震荡）")
        let genAfter = try dbGeneration(dbURL, vaultID)
        assert(genAfter == 1, "T-11e: generation=1（peer bump，A 未再递增）")
    }

    // ════════════════════════════════════════════════════════════════
    // T-12（防震荡不误伤真失效）：单进程真失效（generation 不变）→ 仍置 needs_reauth
    // 与 T-4 同语义，作为 T-11 的对照组——证明防震荡检查只在「peer 已刷成功」时豁免，
    // 真正的 refresh_token 失效（generation 未变）仍正确置位，迫使用户重新授权。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-12: 对照组——单进程真失效（generation 不变）仍置 needs_reauth...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "rot_t12_\(UUID().uuidString)"
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "expired_access_t12", refreshToken: "dead_refresh_t12", expiresIn: -1)
        BaiduPanTokenStore.clearInMemoryTokens()

        var threwAuth = false
        do {
            _ = try await store.validAccessToken(vaultID: vaultID) { _ in
                // 单进程真失效：无 peer 刷新，generation 保持不变
                throw StorageError.authenticationFailed
            }
        } catch StorageError.authenticationFailed {
            threwAuth = true
        } catch {
            threwAuth = false
        }
        assert(threwAuth, "T-12a: 真失效正确 rethrow authenticationFailed")
        let nr = try dbNeedsReauth(dbURL, vaultID)
        assert(nr, "T-12b: needs_reauth=true（真失效仍置位，防震荡未误伤，AC-2 ④）")
        let record = try store.readRecordPublic(vaultID)
        assert(record != nil, "T-12c: 凭据保留（不丢凭据，AC-2）")
    }

    // ════════════════════════════════════════════════════════════════
    // T-13（持久化一致性）：commitRefresh 加密失败 → 抛错且 db generation 不变（内存/ db 一致保持旧值）
    // 场景：密钥可用态写入过期 token（db 加密态，generation=0）→ 注入密钥不可用 → validAccessToken
    //   触发刷新，refresh 闭包返回新 token，但 commitRefresh 的 encryptToken 抛 keyUnavailable。
    // 期望（DEF-126 后续修复）：加密先行拦截——commitRefresh 在更新内存【之前】加密，失败即抛错，
    //   内存与 db 都保持旧值，避免「内存有新 token 但 db 没写」的跨进程不一致。
    // 断言：① 抛 keyUnavailable（不静默成功）② db generation 不变（commitRefresh 未写 db）。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-13: 持久化一致性——commitRefresh 加密失败抛错且 db generation 不变...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "rot_t13_\(UUID().uuidString)"
        // 密钥可用态：写入过期 token（expiresIn=-1 → db expiresAt 在过去），generation=0
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "old_access_t13", refreshToken: "old_refresh_t13", expiresIn: -1)
        BaiduPanTokenStore.clearInMemoryTokens()
        let genBefore = try dbGeneration(dbURL, vaultID)
        assert(genBefore == 0, "T-13a: 初始 generation=0")

        // 注入密钥不可用（IOPlatformUUID 不可读模拟）：commitRefresh 的 encryptToken 将抛 keyUnavailable
        let savedProvider = SecureEnvelope._platformUUIDProvider
        SecureEnvelope._platformUUIDProvider = { nil }
        SecureEnvelope._resetKeyForTesting()
        defer {
            SecureEnvelope._platformUUIDProvider = savedProvider
            SecureEnvelope._resetKeyForTesting()
            BaiduPanTokenStore.clearInMemoryTokens()
        }
        assert(!SecureEnvelope.isKeyAvailable, "T-13b: 密钥不可用态注入成功")

        var threwKeyUnavailable = false
        var threwOther = false
        do {
            _ = try await store.validAccessToken(vaultID: vaultID) { _ in
                // refresh 成功返回新 token，但 commitRefresh 加密时抛 keyUnavailable
                return ("new_access_t13", "new_refresh_t13", 3600)
            }
        } catch SecureEnvelopeError.keyUnavailable {
            threwKeyUnavailable = true
        } catch {
            threwOther = true
        }
        assert(threwKeyUnavailable, "T-13c: commitRefresh 加密失败抛 keyUnavailable（加密先行拦截，不静默成功；threwOther=\(threwOther)）")
        let genAfter = try dbGeneration(dbURL, vaultID)
        assert(genAfter == genBefore, "T-13d: db generation 不变（\(genBefore)→\(genAfter)，加密失败未写 db，内存/db 一致保持旧值）")
    }

    print("  ────────────────────────────────────")
    print("  ✅ [TokenRotation] REQ001-A.1.3 运行时回归全部通过")
    print("  ℹ️ T-5(stale)/T-6(AD-11 R-3 rescue) 由 DEF-103 BaiduPanSingleFlightRegression 覆盖")
    print("  ℹ️ T-2/T-7/T-8/T-10/T-14/T-15 为 AppState 层静态 grep（见 impl-notes §4）")
}
