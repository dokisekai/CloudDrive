import Foundation
import SQLite3
import CloudDriveCore
@testable import CloudDriveSupport

// DEF-096 回归：BaiduPanTokenStore bootstrap 缺陷分支（Refresh Token 形态 + 本 vault 已有活跃 access_token）
// 明文 bind → bind 前 encryptToken 加密 + 二级 fail-open 并入（AD-19 方案 A）。
//
// 覆盖断言（对应分析 §7 T-1a~T-8）：
//   T-1a~T-1d  缺陷分支落库后 db access/refresh 列非明文 + decrypt 往返一致（核心回归）
//   T-2        key 不可用时 try? bootstrap 吞 throws 为 nil（fail-closed，不写 db 保留旧凭据）
//   T-3        降级静态（AD-19 O-2：prepare/step 失败动态注入不稳定，合入 T-5 静态 grep）
//   T-4        静态：源码全文无明文 bindText(existing./bindText(clean,
//   T-5        静态：缺陷分支区间无 if let stmt = try? SQLiteStatement / _ = stmt.step()
//   T-6        test.sh 全绿（外部验证）
//   T-7        边界：第一分支（126.x）/第四分支（127.x 全新 vault）落库均密文（未破坏既有加密分支）
//   T-8        边界：缺陷分支 bootstrap 后 validAccessToken 返回保留 access（功能不丢）
//
// 注：validAccessToken 为 async，故入口为 async throws（参照 BaiduPanTokenMigrationRegression）。
// 夹具范式：tempDBURL/cleanupDB + BaiduPanTokenStore(dbURL:) + raw SQL 直读，参照
// BaiduPanTokenMigrationRegression.swift；_resetKeyForTesting 经 @testable import CloudDriveSupport
// 可达（参照 SecureEnvelopeRegression.swift，AD-19 O-3 实证）。

private enum BootstrapTestFailure: Error { case assertion(String) }

func runBaiduPanTokenBootstrapRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🛡️ Running BaiduPan Token Bootstrap Regressions (DEF-096)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨用例共享；先清空保证隔离（沿用 BaiduPanTokenMigrationRegression 既有约定）
    BaiduPanTokenStore.clearInMemoryTokens()

    func require(_ value: Bool, _ message: String) throws {
        if value {
            print("  ✅ [TokenBootstrap] PASSED: \(message)")
        } else {
            print("  ❌ [TokenBootstrap] FAILED: \(message)")
            throw BootstrapTestFailure.assertion(message)
        }
    }

    func tempDBURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bp_bootstrap_\(UUID().uuidString).db")
    }
    func cleanupDB(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: url.appendingPathExtension("shm"))
    }

    // ─────────────────────────────────────────────────────────────────
    // T-1a~T-1d + T-8：缺陷分支落库必为密文 + 功能不丢
    // 前置：saveAuthorized 建立活跃 access_token（access 加密落库 + 设内存）；
    // 触发：bootstrap(refreshToken="127.xxx") → isLikelyAccessToken=false → ownUsableRecord(vault) 命中 → 第三分支。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-1a~T-1d/T-8: preserve-access branch writes ciphertext + validAccessToken still works")
        let vault = "preserve_vault_\(UUID().uuidString)"
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL); CredentialStore.shared.deleteBaiduPanToken(for: vault) }
        let store = BaiduPanTokenStore(dbURL: dbURL)

        try store.saveAuthorized(vaultID: vault, appID: "r", clientID: "c",
                                 accessToken: "active_access_126", refreshToken: "initial_refresh",
                                 expiresIn: 25 * 86400)

        // 进入缺陷分支：clean="127.newRefreshToken" → isLikelyAccessToken=false → ownUsableRecord 命中活跃记录
        try store.bootstrap(vaultID: vault, appID: "r", clientID: "c", refreshToken: "127.newRefreshToken")

        // raw SQL 直读 db access/refresh 列（参照 BaiduPanTokenMigrationRegression L229-236）
        let raw = SQLiteConnection(dbPath: dbURL)
        let stmt = try SQLiteStatement(db: raw.getHandle(),
            sql: "SELECT access_token, refresh_token FROM baidupan_tokens WHERE vault_id=?;")
        stmt.bindText(vault, at: 1)
        _ = stmt.step()
        let dbAccess = stmt.columnText(at: 0)
        let dbRefresh = stmt.columnText(at: 1)
        raw.close()

        try require(dbAccess != "active_access_126",
                    "T-1a: db access_token 非明文（≠ 原始明文值）")
        try require(dbRefresh != "127.newRefreshToken",
                    "T-1b: db refresh_token 非明文（≠ 原始明文值）")
        try require(SecureEnvelope.decrypt(dbAccess) == "active_access_126",
                    "T-1c: db access_token 密文 decrypt 还原明文（加密往返一致）")
        try require(SecureEnvelope.decrypt(dbRefresh) == "127.newRefreshToken",
                    "T-1d: db refresh_token 密文 decrypt 还原明文（加密往返一致）")

        // T-8：bootstrap 后 validAccessToken 仍返回保留的 access token（功能不丢）
        let token = try await store.validAccessToken(vaultID: vault) { _ in
            fatalError("T-8: should not refresh, access still valid")
        }
        try require(token == "active_access_126",
                    "T-8: validAccessToken 返回保留的旧 access token（功能不丢）")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-2：key 不可用时 try? bootstrap fail-closed（吞 throws 为 nil，db 旧加密值保留）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-2: key unavailable → try? bootstrap swallowed throws, db preserved")
        let vault = "t2_vault_\(UUID().uuidString)"
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL); CredentialStore.shared.deleteBaiduPanToken(for: vault) }
        let store = BaiduPanTokenStore(dbURL: dbURL)

        try store.saveAuthorized(vaultID: vault, appID: "r", clientID: "c",
                                 accessToken: "t2_access", refreshToken: "t2_initial_refresh",
                                 expiresIn: 25 * 86400)

        // 读基线：db access_token 列（saveAuthorized 写入的密文）
        func readDbAccess(_ url: URL, _ v: String) throws -> String {
            let raw = SQLiteConnection(dbPath: url)
            let s = try SQLiteStatement(db: raw.getHandle(),
                sql: "SELECT access_token FROM baidupan_tokens WHERE vault_id=?;")
            s.bindText(v, at: 1)
            _ = s.step()
            let result = s.columnText(at: 0)
            raw.close()
            return result
        }
        let baseline = try readDbAccess(dbURL, vault)
        try require(baseline != "t2_access", "T-2-pre: baseline db access 非明文（saveAuthorized 已加密）")

        // 注入 key 不可用（参照 SecureEnvelopeRegression L54-55）
        let originalProvider = SecureEnvelope._platformUUIDProvider
        SecureEnvelope._platformUUIDProvider = { nil }
        SecureEnvelope._resetKeyForTesting()
        defer {
            SecureEnvelope._platformUUIDProvider = originalProvider
            SecureEnvelope._resetKeyForTesting()
        }
        try require(!SecureEnvelope.isKeyAvailable, "T-2-pre2: key 不可用时 isKeyAvailable == false")

        // try? bootstrap：encryptToken 抛 keyUnavailable → bootstrap throws → try? 吞为 nil（fail-closed，不写 db）
        let swallowed: Void? = try? store.bootstrap(vaultID: vault, appID: "r", clientID: "c",
                                                    refreshToken: "127.t2_new_refresh")
        try require(swallowed == nil,
                    "T-2a: key 不可用时 try? bootstrap 吞 throws 为 nil（fail-closed，不写 db）")

        // db access_token 列仍为基线加密值（未被覆盖为明文/新密文）
        let after = try readDbAccess(dbURL, vault)
        try require(after == baseline,
                    "T-2b: db access_token 列仍为基线加密值（未被覆盖）")
        try require(after != "127.t2_new_refresh" && after != "t2_access",
                    "T-2c: db access 未变为明文（新值/旧明文均未写入）")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-3 降级静态（AD-19 O-2）+ T-4/T-5 静态 grep：缺陷分支无明文 bind / 无 fail-open
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-3/T-4/T-5: static grep — no plaintext bind, no fail-open in defect branch")
        let sourceDir = #file
        let storePath = sourceDir.replacingOccurrences(
            of: "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanTokenBootstrapRegression.swift",
            with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanTokenStore.swift")
        guard let storeSource = try? String(contentsOfFile: storePath, encoding: .utf8) else {
            try require(false, "T-4/T-5: 无法读取 BaiduPanTokenStore.swift 源码")
            return
        }

        // T-4：全文无明文裸 bind（明文 bind 才命中 bindText(existing./bindText(clean, 子串；
        // 加密后中间隔 try encryptToken( 不命中）
        try require(!storeSource.contains("bindText(existing."),
                    "T-4a: 全文无明文 bindText(existing. ...)")
        try require(!storeSource.contains("bindText(clean,"),
                    "T-4b: 全文无明文 bindText(clean, ...)")

        // T-5：缺陷分支区间（以 "Preserving active accessToken during bootstrap" 锚点定位）无 fail-open
        let lines = storeSource.components(separatedBy: "\n")
        guard let anchorIdx = lines.firstIndex(
            where: { $0.contains("Preserving active accessToken during bootstrap") }) else {
            try require(false, "T-5: 无法定位缺陷分支锚点行（Preserving active accessToken）")
            return
        }
        let branchEnd = min(anchorIdx + 32, lines.count)
        let branch = lines[anchorIdx..<branchEnd].joined(separator: "\n")
        try require(!branch.contains("if let stmt = try? SQLiteStatement"),
                    "T-5a: 缺陷分支无 prepare fail-open（try? SQLiteStatement）")
        try require(!branch.contains("_ = stmt.step()"),
                    "T-5b: 缺陷分支无 step fail-open（_ = stmt.step()）")
        // T-3 降级静态（AD-19 O-2）：动态注入 prepare/step 失败不稳定，静态核验 guard throws + 双加密已覆盖
        // DEF-104 注：step guard 已升级 `let rc = stmt.step(); guard rc == SQLITE_DONE`（透传真实 rc），两形态均认
        try require(branch.contains("guard stmt.step() == SQLiteStatement.doneCode") || branch.contains("guard rc == SQLiteStatement.doneCode"),
                    "T-3a: 缺陷分支 step 已改 guard throws（静态核验，动态注入降级 AD-19 O-2；DEF-104 rc 形态兼容）")
        try require(branch.contains("try encryptToken(existing.accessToken)"),
                    "T-3b: 缺陷分支 access bind 已包裹 encryptToken")
        try require(branch.contains("try encryptToken(clean)"),
                    "T-3c: 缺陷分支 refresh bind 已包裹 encryptToken")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-7：边界——第一分支（126.x access）/第四分支（127.x 全新 vault）落库均密文
    // 回归未破坏既有加密分支（同函数 L744/L806）。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-7: branch-1 (126.x access) & branch-4 (127.x fresh vault) still encrypt")
        // 第一分支：126.x access token → isLikelyAccessToken=true → L744 try encryptToken(clean)
        let vault1 = "branch1_vault_\(UUID().uuidString)"
        let dbURL1 = tempDBURL()
        defer { cleanupDB(dbURL1); CredentialStore.shared.deleteBaiduPanToken(for: vault1) }
        let store1 = BaiduPanTokenStore(dbURL: dbURL1)
        try store1.bootstrap(vaultID: vault1, appID: "r", clientID: "c",
                             refreshToken: "126.access_branch1")

        let raw1 = SQLiteConnection(dbPath: dbURL1)
        let s1 = try SQLiteStatement(db: raw1.getHandle(),
            sql: "SELECT access_token FROM baidupan_tokens WHERE vault_id=?;")
        s1.bindText(vault1, at: 1)
        _ = s1.step()
        let dbAccess1 = s1.columnText(at: 0)
        raw1.close()
        try require(dbAccess1 != "126.access_branch1", "T-7a: branch-1 db access 非明文")
        try require(SecureEnvelope.decrypt(dbAccess1) == "126.access_branch1",
                    "T-7b: branch-1 db access 密文 decrypt 还原明文")

        // 第四分支：127.x refresh token，全新 vault（无 existing → ownUsableRecord nil → 兜底 L806 try encryptToken(clean)）
        BaiduPanTokenStore.clearInMemoryTokens()  // 确保 vault2 无内存记录 → 第四分支
        let vault2 = "branch4_vault_\(UUID().uuidString)"
        let dbURL2 = tempDBURL()
        defer { cleanupDB(dbURL2); CredentialStore.shared.deleteBaiduPanToken(for: vault2) }
        let store2 = BaiduPanTokenStore(dbURL: dbURL2)
        try store2.bootstrap(vaultID: vault2, appID: "r", clientID: "c",
                             refreshToken: "127.refresh_branch4")

        let raw2 = SQLiteConnection(dbPath: dbURL2)
        let s2 = try SQLiteStatement(db: raw2.getHandle(),
            sql: "SELECT refresh_token FROM baidupan_tokens WHERE vault_id=?;")
        s2.bindText(vault2, at: 1)
        _ = s2.step()
        let dbRefresh2 = s2.columnText(at: 0)
        raw2.close()
        try require(dbRefresh2 != "127.refresh_branch4", "T-7c: branch-4 db refresh 非明文")
        try require(SecureEnvelope.decrypt(dbRefresh2) == "127.refresh_branch4",
                    "T-7d: branch-4 db refresh 密文 decrypt 还原明文")
    }

    print("✅ All BaiduPan token bootstrap regressions passed")
}
