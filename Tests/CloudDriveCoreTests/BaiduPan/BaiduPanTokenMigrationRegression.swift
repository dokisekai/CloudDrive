import Foundation
import SQLite3
import CloudDriveCore

// REQ001-A.1.2 回归：token 持久化迁移到统一加密 db（D-06 凭据收口 / DEF-001⑤）
//
// 覆盖断言（对应分析 §7 T-4~T-11）：
//   T-5/T-7  明文残留迁移入加密 db（generation=0、needs_reauth=0）+ sharedDefaults 键清理
//   T-6      db 已有权威行时明文不覆盖（generation/expiresAt 保留）
//   T-4      migrateLegacyDefaultsOnce 幂等（二次调用 db 无变化、键无残留）
//   T-8      崩溃安全：db 写失败时 sharedDefaults 明文键保留（先写后删顺序）
//   T-9/T-10 needsReauth 救援读成功回写 db（needs_reauth=0、generation 保留不递增）
//   T-11     副本过期 → 不救援，抛 StorageError.authenticationFailed
//
// 注：validAccessToken 为 async，故入口为 async throws（工单原文作 throws；偏离原因见 impl-notes）。

private enum MigrationTestFailure: Error { case assertion(String) }

func runBaiduPanTokenMigrationRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🧹 Running BaiduPan Token Migration Regressions (REQ001-A.1.2)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨用例共享；先清空保证隔离（沿用 BaiduPanRegression 既有约定）
    BaiduPanTokenStore.clearInMemoryTokens()

    func require(_ value: Bool, _ message: String) throws {
        if value {
            print("  ✅ [TokenMigration] PASSED: \(message)")
        } else {
            print("  ❌ [TokenMigration] FAILED: \(message)")
            throw MigrationTestFailure.assertion(message)
        }
    }

    let suiteName = "5M96Q46T25.group.net.aabg.CloudDrive"
    let prefix = "baidupan_token_"

    // 测试前后清扫历史 baidupan_token_* 残留键，保证隔离（migrate 本身也会清，此为双保险）
    func sweepLegacyKeys() {
        guard let defaults = UserDefaults(suiteName: suiteName) else { return }
        for key in defaults.dictionaryRepresentation().keys where key.hasPrefix(prefix) {
            defaults.removeObject(forKey: key)
        }
    }
    sweepLegacyKeys()
    defer { sweepLegacyKeys() }

    // 构造历史 plist 明文 TokenPayload Data（模拟 A.1.1 之前写入的残留）
    func makeLegacyPayload(vaultID: String, access: String, refresh: String, expiresAt: Date, generation: Int = 0) -> Data {
        let payload = BaiduPanTokenStore.TokenPayload(
            vaultID: vaultID, appID: "legacy_app", clientID: "legacy_client",
            accessToken: access, refreshToken: refresh, expiresAt: expiresAt,
            generation: generation, needsReauth: false
        )
        return (try? JSONEncoder().encode(payload)) ?? Data()
    }

    func tempDBURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bp_migrate_\(UUID().uuidString).db")
    }
    func cleanupDB(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: url.appendingPathExtension("shm"))
    }

    // ─────────────────────────────────────────────────────────────────
    // T-5 / T-7：db 无行 → migrate 写入（generation=0、needs_reauth=0）+ 明文键清理
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-5/T-7: legacy plaintext migrated into encrypted db and cleaned")
        let vault = "migrate_vault_\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let expiresAt = Date().addingTimeInterval(25 * 86400)
        defaults.set(makeLegacyPayload(vaultID: vault, access: "legacy_access_7", refresh: "legacy_refresh_7", expiresAt: expiresAt),
                     forKey: prefix + vault)

        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL); CredentialStore.shared.deleteBaiduPanToken(for: vault) }
        let store = BaiduPanTokenStore(dbURL: dbURL)  // init → migrateLegacyDefaultsOnce

        try require(defaults.data(forKey: prefix + vault) == nil, "T-5: legacy baidupan_token_* key removed after migrate")
        let record = try store.readRecordPublic(vault)
        try require(record != nil, "T-7: db has row after migrate (no prior row)")
        try require(record?.accessToken == "legacy_access_7", "T-7: migrated access token matches plaintext")
        try require(record?.needsReauth == false, "T-7: migrated row needs_reauth=0")
        try require(record?.generation == 0, "T-7: migrated row generation=0")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-6：db 已有权威行 → 明文不覆盖（generation/expiresAt 保留）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-6: db authority preserved, stale plaintext does not overwrite")
        let vault = "auth_vault_\(UUID().uuidString)"
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL); CredentialStore.shared.deleteBaiduPanToken(for: vault) }

        // 预置 db 权威行：generation=5、expiresAt=far-future、access=authority_access（加密）
        let seedConn = SQLiteConnection(dbPath: dbURL)
        try seedConn.execute(sql: """
        CREATE TABLE IF NOT EXISTS baidupan_tokens (
            vault_id TEXT PRIMARY KEY, app_id TEXT NOT NULL, client_id TEXT NOT NULL,
            access_token TEXT NOT NULL, refresh_token TEXT NOT NULL, expires_at REAL NOT NULL,
            generation INTEGER NOT NULL DEFAULT 0, refreshing_by TEXT, refreshing_since REAL,
            needs_reauth INTEGER NOT NULL DEFAULT 0, updated_at REAL NOT NULL
        );
        """)
        let authorityExp = Date().addingTimeInterval(20 * 86400).timeIntervalSince1970
        let seedStmt = try SQLiteStatement(db: seedConn.getHandle(), sql: """
        INSERT INTO baidupan_tokens (vault_id, app_id, client_id, access_token, refresh_token, expires_at, generation, refreshing_by, refreshing_since, needs_reauth, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, 5, NULL, NULL, 0, ?);
        """)
        seedStmt.bindText(vault, at: 1)
        seedStmt.bindText("auth_app", at: 2)
        seedStmt.bindText("auth_client", at: 3)
        seedStmt.bindText(SecureEnvelope.encrypt("authority_access") ?? "", at: 4)
        seedStmt.bindText(SecureEnvelope.encrypt("authority_refresh") ?? "", at: 5)
        seedStmt.bindDouble(authorityExp, at: 6)
        seedStmt.bindDouble(Date().timeIntervalSince1970, at: 7)
        _ = seedStmt.step()
        seedConn.close()

        // 预置 sharedDefaults 明文（generation=3、expiresAt 更早、access=stale_access，应被忽略不覆盖）
        let defaults = UserDefaults(suiteName: suiteName)!
        let staleExp = Date().addingTimeInterval(5 * 86400)
        defaults.set(makeLegacyPayload(vaultID: vault, access: "stale_access", refresh: "stale_refresh", expiresAt: staleExp, generation: 3),
                     forKey: prefix + vault)

        let store = BaiduPanTokenStore(dbURL: dbURL)  // init → migrate（db 有行 → 跳过写入，仅清理明文键）

        try require(defaults.data(forKey: prefix + vault) == nil, "T-6: legacy key cleaned even when db has authoritative row")
        let record = try store.readRecordPublic(vault)
        try require(record?.accessToken == "authority_access", "T-6: db access NOT overwritten by stale plaintext")
        try require(record?.generation == 5, "T-6: db generation preserved (5, not overwritten by plaintext generation=3)")
        try require(abs(record!.expiresAt.timeIntervalSince1970 - authorityExp) < 1, "T-6: db expiresAt preserved (not overwritten by stale)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-4：migrateLegacyDefaultsOnce 幂等（二次调用 db 无变化、sharedDefaults 无键）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-4: migrate idempotent on second run")
        let vault = "idem_vault_\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let expiresAt = Date().addingTimeInterval(25 * 86400)
        defaults.set(makeLegacyPayload(vaultID: vault, access: "idem_access", refresh: "idem_refresh", expiresAt: expiresAt),
                     forKey: prefix + vault)

        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL); CredentialStore.shared.deleteBaiduPanToken(for: vault) }
        let store1 = BaiduPanTokenStore(dbURL: dbURL)
        let snapshot = try store1.readRecordPublic(vault)

        // 第二次：新建 TokenStore 指向同一 db（init 再跑 migrate，无键可清 → 空操作）
        BaiduPanTokenStore.clearInMemoryTokens()
        let store2 = BaiduPanTokenStore(dbURL: dbURL)
        let after = try store2.readRecordPublic(vault)

        try require(defaults.data(forKey: prefix + vault) == nil, "T-4: key remains absent after second run")
        try require(after?.accessToken == snapshot?.accessToken, "T-4: db row unchanged on second migrate")
        try require(after?.generation == snapshot?.generation, "T-4: generation unchanged on second migrate")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-8：崩溃安全——db 写失败时 sharedDefaults 明文键保留（先写后删顺序保证）
    // 用「目录阻塞 db 路径」使 SQLite 无法打开 → migrate 写失败 → 明文键保留
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-8: crash safety — keep legacy key when db write fails")
        let vault = "crash_vault_\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        let expiresAt = Date().addingTimeInterval(25 * 86400)
        defaults.set(makeLegacyPayload(vaultID: vault, access: "crash_access", refresh: "crash_refresh", expiresAt: expiresAt),
                     forKey: prefix + vault)

        // 以目录路径作为 dbURL → sqlite3_open_v2 返回 SQLITE_CANTOPEN → ensureSchema/migrate 写均失败
        let obstructedDir = FileManager.default.temporaryDirectory.appendingPathComponent("crash_obstruct_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: obstructedDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: obstructedDir) }

        // TokenStore 指向目录路径：ensureSchema(try?) 失败、migrate 写失败 → 明文键保留
        _ = BaiduPanTokenStore(dbURL: obstructedDir)

        try require(defaults.data(forKey: prefix + vault) != nil,
                    "T-8: legacy key retained when db write failed (crash-safe ordering: write-before-remove)")
        // migrate 未清理，手动清理避免污染
        defaults.removeObject(forKey: prefix + vault)
    }

    // ─────────────────────────────────────────────────────────────────
    // T-9 / T-10：needsReauth 救援读成功 → 回写 db（needs_reauth=0、generation 保留不递增）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-9/T-10: needsReauth rescue writes back db (needs_reauth=0, generation preserved)")
        let vault = "rescue_vault_\(UUID().uuidString)"
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL); CredentialStore.shared.deleteBaiduPanToken(for: vault) }
        let store = BaiduPanTokenStore(dbURL: dbURL)

        // 建行后用 raw UPDATE 设 generation=5、needs_reauth=1、expiresAt 即将过期（落入 refreshMargin）
        try store.saveAuthorized(vaultID: vault, appID: "r", clientID: "c",
                                 accessToken: "db_access", refreshToken: "db_refresh", expiresIn: 60)
        let raw = SQLiteConnection(dbPath: dbURL)
        let upd = try SQLiteStatement(db: raw.getHandle(),
            sql: "UPDATE baidupan_tokens SET generation=5, needs_reauth=1, expires_at=? WHERE vault_id=?;")
        upd.bindDouble(Date().addingTimeInterval(60).timeIntervalSince1970, at: 1)
        upd.bindText(vault, at: 2)
        _ = upd.step()
        raw.close()

        // 预置 Keychain 救生圈副本（有效、未过期、generation=3，应被回写但 db generation 保留=5）
        let rescuePayload = BaiduPanTokenStore.TokenPayload(
            vaultID: vault, appID: "r", clientID: "c",
            accessToken: "rescue_access", refreshToken: "rescue_refresh",
            expiresAt: Date().addingTimeInterval(25 * 86400), generation: 3, needsReauth: false
        )
        _ = CredentialStore.shared.saveBaiduPanToken(data: try JSONEncoder().encode(rescuePayload), for: vault)

        BaiduPanTokenStore.clearInMemoryTokens()

        let token = try await store.validAccessToken(vaultID: vault) { _ in
            fatalError("Rescue path must not invoke OAuth refresh")
        }
        try require(token == "rescue_access", "T-9: rescue returned Keychain副本 access token")

        // 校验 db 回写：needs_reauth=0、generation 保留=5（不递增）、access 已更新为副本值
        let verify = SQLiteConnection(dbPath: dbURL)
        let stmt = try SQLiteStatement(db: verify.getHandle(),
            sql: "SELECT needs_reauth, generation FROM baidupan_tokens WHERE vault_id=?;")
        stmt.bindText(vault, at: 1)
        _ = stmt.step()
        let dbNeedsReauth = stmt.columnDouble(at: 0) != 0
        let dbGeneration = Int(stmt.columnDouble(at: 1))
        verify.close()
        try require(!dbNeedsReauth, "T-9: db needs_reauth=0 after rescue writeback")
        try require(dbGeneration == 5, "T-10: db generation preserved (5, NOT incremented by rescue)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-11：副本过期 → 不救援、不刷新，抛 StorageError.authenticationFailed
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-11: expired Keychain副本 → no rescue, throw authenticationFailed")
        let vault = "expired_vault_\(UUID().uuidString)"
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL); CredentialStore.shared.deleteBaiduPanToken(for: vault) }
        let store = BaiduPanTokenStore(dbURL: dbURL)

        try store.saveAuthorized(vaultID: vault, appID: "r", clientID: "c",
                                 accessToken: "db_access", refreshToken: "db_refresh", expiresIn: 60)
        let raw = SQLiteConnection(dbPath: dbURL)
        let upd = try SQLiteStatement(db: raw.getHandle(),
            sql: "UPDATE baidupan_tokens SET needs_reauth=1, expires_at=? WHERE vault_id=?;")
        upd.bindDouble(Date().addingTimeInterval(60).timeIntervalSince1970, at: 1)
        upd.bindText(vault, at: 2)
        _ = upd.step()
        raw.close()

        // 副本已过期（expiresAt < now）→ 救援校验 Date() < expiresAt 失败 → 不回写、不救援
        let expiredPayload = BaiduPanTokenStore.TokenPayload(
            vaultID: vault, appID: "r", clientID: "c",
            accessToken: "expired_rescue", refreshToken: "expired_refresh",
            expiresAt: Date().addingTimeInterval(-3600), generation: 0, needsReauth: false
        )
        _ = CredentialStore.shared.saveBaiduPanToken(data: try JSONEncoder().encode(expiredPayload), for: vault)

        BaiduPanTokenStore.clearInMemoryTokens()

        var threwAuthFailed = false
        do {
            _ = try await store.validAccessToken(vaultID: vault) { _ in
                fatalError("Expired rescue must not trigger OAuth refresh")
            }
        } catch StorageError.authenticationFailed {
            threwAuthFailed = true
        } catch {
            threwAuthFailed = false
        }
        try require(threwAuthFailed, "T-11: expired副本 → throw authenticationFailed (no rescue, no refresh)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-新①：非 Data 键清理——前缀键存在但读不出 Data（String 型/类型异常/竞态消失）
    // 旧实现 `guard let data = defaults.data(forKey: key) else { continue }` 仅跳过不清除，
    // 致每次启动重复扫描，与 AC-3「前缀键全消灭」自相矛盾（review 🟢1）。修复后 else 分支一并清除。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-新①: non-Data legacy key (String type) cleaned by migrate")
        let garbageKey = prefix + "garbage_" + UUID().uuidString
        let defaults = UserDefaults(suiteName: suiteName)!
        // String 型非 Data：defaults.data(forKey:) 返回 nil → 旧实现仅 continue 不清除
        defaults.set("garbage-string", forKey: garbageKey)

        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        _ = BaiduPanTokenStore(dbURL: dbURL)  // init → migrateLegacyDefaultsOnce（else 分支应清除该键）

        // 断言该键已从 dictionaryRepresentation 中消失（data(forKey:) 为 nil 且键不存在）
        let stillInDict = defaults.dictionaryRepresentation().keys.contains(garbageKey)
        try require(!stillInDict, "T-新①: non-Data legacy key (String) removed from dictionaryRepresentation after migrate")
        try require(defaults.data(forKey: garbageKey) == nil, "T-新①: non-Data legacy key data(forKey:) is nil after migrate")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-新②：baidupan_token_default 键迁移——明文 Data（有效 TokenPayload，access 非空）+ db 无 default 行
    // → init migrate 写入加密 db（vault_id="default"、generation=0、needs_reauth=0）+ 清理明文键。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-新②: baidupan_token_default key migrated into encrypted db (vault_id='default')")
        let defaults = UserDefaults(suiteName: suiteName)!
        let expiresAt = Date().addingTimeInterval(25 * 86400)
        let defaultPayload = makeLegacyPayload(vaultID: "default", access: "default_access_2",
                                               refresh: "default_refresh_2", expiresAt: expiresAt)
        defaults.set(defaultPayload, forKey: prefix + "default")

        let dbURL = tempDBURL()
        defer {
            cleanupDB(dbURL)
            CredentialStore.shared.deleteBaiduPanToken(for: "default")
        }
        let store = BaiduPanTokenStore(dbURL: dbURL)  // init → migrate（db 无 default 行 → 写入 + 清明文）

        try require(defaults.data(forKey: prefix + "default") == nil, "T-新②: baidupan_token_default key removed after migrate")
        let record = try store.readRecordPublic("default")
        try require(record != nil, "T-新②: db has row for vault_id='default' after migrate")
        try require(record?.accessToken == "default_access_2", "T-新②: migrated default access token matches plaintext")
        try require(record?.generation == 0, "T-新②: migrated default row generation=0")
        try require(record?.needsReauth == false, "T-新②: migrated default row needs_reauth=0")

        // 清理：raw DELETE db 中 default 行防污染后续测试段（readRecordPublic 可能已写入 in-memory default，一并清空）
        let raw = SQLiteConnection(dbPath: dbURL)
        let del = try SQLiteStatement(db: raw.getHandle(),
            sql: "DELETE FROM baidupan_tokens WHERE vault_id='default';")
        _ = del.step()
        raw.close()
        BaiduPanTokenStore.clearInMemoryTokens()
    }

    print("✅ All BaiduPan token migration regressions passed")
}
