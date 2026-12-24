//
//  TokenReauthSemanticsRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-126 回归：TokenStore needs_reauth 语义过宽修复（validAccessToken catch 分型）
//
//  修复前（BaiduPanTokenStore.swift validAccessToken catch 块）：
//    任意错误（含 URLError/超时/5xx 瞬态网络错误）均 markNeedsReauth → 用户被迫重新扫码授权。
//  修复后（DEF-126）：
//    catch 块按错误类型区分——仅 authenticationFailed / serverError(401) 置 needs_reauth；
//    URLError / networkError / 超时 / 5xx / DecodingError 仅 rethrow，不置位，让上层重试。
//
//  运行时断言：
//    T-1  URLError（网络瞬断）刷新失败 → needs_reauth=false（不置位）+ 凭据保留 + generation 未变
//    T-2  StorageError.authenticationFailed（refresh_token 真失效）→ needs_reauth=true（置位）+ 凭据保留
//    T-3  StorageError.serverError(503)（5xx 瞬态）→ needs_reauth=false（不置位）
//
//  注：本套件不注册进 main.swift（DEF-126 要求）；编译验证走 swift build --target CloudDriveTestsRunner。
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveStorage
import CloudDrivePersistence
import CloudDriveSecurity

func runTokenReauthSemanticsRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔑 Running DEF-126 Token Reauth Semantics Regressions")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨用例共享；先清空保证隔离（教训 #33 / B-12）
    BaiduPanTokenStore.clearInMemoryTokens()

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [DEF-126] PASSED: \(name)")
        } else {
            print("  ❌ [DEF-126] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    func tempDBURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bp_def126_\(UUID().uuidString).db")
    }
    func cleanupDB(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: url.appendingPathExtension("shm"))
    }

    // raw SQL 辅助：经独立 SQLiteConnection 直读 needs_reauth / generation（绕过 TokenStore 缓存层）
    func dbNeedsReauth(_ dbURL: URL, _ vaultID: String) throws -> Bool {
        let raw = SQLiteConnection(dbPath: dbURL)
        defer { raw.close() }
        let stmt = try SQLiteStatement(db: raw.getHandle(),
            sql: "SELECT needs_reauth FROM baidupan_tokens WHERE vault_id = ?;")
        stmt.bindText(vaultID, at: 1)
        if stmt.step() == SQLITE_ROW { return stmt.columnDouble(at: 0) > 0 }
        return true // 记录不存在视为需重授权（保守默认）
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

    // ════════════════════════════════════════════════════════════════
    // T-1：URLError（网络瞬断）刷新失败 → needs_reauth=false（DEF-126 核心修复）
    // 注入 refresh throw URLError(.notConnectedToInternet) → validAccessToken
    // catch 块经 isRefreshAuthFailure 判定为非认证失效 → 不调 markNeedsReauth。
    // 断言：needs_reauth=false + 凭据保留 + generation 未变。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-1: URLError 网络瞬断 → needs_reauth=false（不置位）...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "def126_t1_\(UUID().uuidString)"
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "access_t1", refreshToken: "refresh_t1", expiresIn: -1)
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
            threwNetwork = false
        }
        assert(threwNetwork, "T-1a: URLError 正确 rethrow（未被吞/未被包装）")

        // DEF-126 核心断言：网络瞬断不置 needs_reauth
        let nrDB = try dbNeedsReauth(dbURL, vaultID)
        let nrAPI = store.needsReauth(vaultID: vaultID)
        assert(!nrDB, "T-1b: db needs_reauth=false（网络瞬断不置位，DEF-126 修复前=true）")
        assert(!nrAPI, "T-1c: needsReauth(vaultID:) API 返回 false（db+内存一致）")

        // 凭据保留（不丢 token）
        let record = try store.readRecordPublic(vaultID)
        assert(record != nil, "T-1d: 失败后 record 仍存在（未清空）")
        assert(!(record?.accessToken.isEmpty ?? true), "T-1e: accessToken 保留（不丢凭据）")
        assert(!(record?.refreshToken.isEmpty ?? true), "T-1f: refreshToken 保留（不丢凭据）")
        let genAfter = try dbGeneration(dbURL, vaultID)
        assert(genAfter == genBefore, "T-1g: generation 未变（\(genBefore)→\(genAfter)）")
    }

    // ════════════════════════════════════════════════════════════════
    // T-2：StorageError.authenticationFailed（refresh_token 真失效）→ needs_reauth=true
    // 注入 refresh throw StorageError.authenticationFailed → catch 块经
    // isRefreshAuthFailure 判定为认证失效 → 调 markNeedsReauth。
    // 断言：needs_reauth=true + 凭据保留。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-2: authenticationFailed refresh_token 真失效 → needs_reauth=true（置位）...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "def126_t2_\(UUID().uuidString)"
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "access_t2", refreshToken: "refresh_t2", expiresIn: -1)
        BaiduPanTokenStore.clearInMemoryTokens()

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
        assert(threwAuth, "T-2a: authenticationFailed 正确 rethrow")

        // DEF-126 核心断言：真认证失效置 needs_reauth
        let nrDB = try dbNeedsReauth(dbURL, vaultID)
        let nrAPI = store.needsReauth(vaultID: vaultID)
        assert(nrDB, "T-2b: db needs_reauth=true（refresh_token 真失效置位）")
        assert(nrAPI, "T-2c: needsReauth(vaultID:) API 返回 true（db+内存一致）")

        // 凭据保留（不丢 token）
        let record = try store.readRecordPublic(vaultID)
        assert(record != nil, "T-2d: 失败后 record 仍存在")
        assert(!(record?.accessToken.isEmpty ?? true), "T-2e: accessToken 保留")
        assert(!(record?.refreshToken.isEmpty ?? true), "T-2f: refreshToken 保留")
    }

    // ════════════════════════════════════════════════════════════════
    // T-3：StorageError.serverError(503)（5xx 瞬态）→ needs_reauth=false
    // 注入 refresh throw serverError(503) → isRefreshAuthFailure 判定非认证失效
    // → 不调 markNeedsReauth（5xx 属瞬态，让上层 Sync RetryWait 接手）。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-3: serverError(503) 5xx 瞬态 → needs_reauth=false（不置位）...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "def126_t3_\(UUID().uuidString)"
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "access_t3", refreshToken: "refresh_t3", expiresIn: -1)
        BaiduPanTokenStore.clearInMemoryTokens()

        var threw5xx = false
        do {
            _ = try await store.validAccessToken(vaultID: vaultID) { _ in
                throw StorageError.serverError(statusCode: 503, message: "server busy")
            }
        } catch let StorageError.serverError(statusCode: code, _) where code == 503 {
            threw5xx = true
        } catch {
            threw5xx = false
        }
        assert(threw5xx, "T-3a: serverError(503) 正确 rethrow")

        // DEF-126 核心断言：5xx 瞬态不置 needs_reauth
        let nrDB = try dbNeedsReauth(dbURL, vaultID)
        let nrAPI = store.needsReauth(vaultID: vaultID)
        assert(!nrDB, "T-3b: db needs_reauth=false（5xx 瞬态不置位）")
        assert(!nrAPI, "T-3c: needsReauth(vaultID:) API 返回 false")
    }

    print("  ────────────────────────────────────")
    print("  ✅ [DEF-126] Token Reauth Semantics 回归全部通过")
}
