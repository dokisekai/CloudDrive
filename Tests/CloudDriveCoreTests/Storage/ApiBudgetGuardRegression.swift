//
//  ApiBudgetGuardRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-128 + DEF-182 合并棒回归套件（API 预算闸门守卫）
//
//  DEF-128（BaiduPan fileManager 尾递归无闸门）：
//  - 行为断言：连续 errno=-6（shouldRefreshToken=true）时 forceRefresh 恰 1 次后 throw
//    （fileManager 恰调用 2 次：首请求 + 刷新后递归一次），无无限循环。
//  - 静态断言：retryOnTokenExpiry 闸门参数 + guard + 递归传 false 锚点存在。
//
//  DEF-182（对账 API 预算无界）：
//  - 行为断言：LIMIT 批量分页 + 游标续拉在 SQL 层界预算（≤200/pass）且跨 pass 全量覆盖；
//    R-8A 父先子后（ORDER BY length ASC）保持。
//  - 静态断言：LIMIT + ReconciliationCursor + remoteReconciliationBatchLimit +
//    ORDER BY length(remote_path) ASC（未回归）+ remote_path != ''（未回归）锚点存在。
//
//  按 DEF-128+182 工单要求：不注册 main.swift（套件函数可独立调用，不进 runTests() 链）。
//
//  夹具复用（AD-29 R-2，同 target internal 直接引用，零新增基建）：
//  - MockBaiduPanURLProtocol（BaiduPanRegression.swift L24，final class 同 target 可见）
//  - makeMockSession() 本地 private 副本（BaiduPanRegression.swift L78 同名助手跨文件不可见）
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveStorage
import CloudDrivePersistence

private struct ApiBudgetTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：BaiduPanRegression.swift L78 同名助手为 private 文件私有、跨文件不可见
//（AD-29 R-2「internal 直接引用」假设经 ListPagination/MoveRename 套件证伪；chief 合并调和就地补齐）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - DEF-128 + DEF-182 API Budget Guard Regression Suite

public func runApiBudgetGuardRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🛡️ Running API Budget Guard Regressions (DEF-128 + DEF-182)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件测试隔离（对齐 BaiduPanRegression 既有惯例）
    BaiduPanTokenStore.clearInMemoryTokens()

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [ApiBudgetGuard] PASSED: \(name)")
        } else {
            print("  ❌ [ApiBudgetGuard] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    func newTempDB(prefix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString).db")
    }
    func cleanupDB(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: url.appendingPathExtension("shm"))
    }
    func ok200(_ request: URLRequest) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    }

    // ── DEF-128-B：连续 errno=-6 → forceRefresh 恰 1 次后 throw（无无限循环）──
    do {
        print("  ▶ DEF-128-B: continuous errno=-6 → forceRefresh exactly once then throw (no infinite recursion)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "def128")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "def128_vault"
        // 种子凭据：initial_tok 有效（不触发 accessToken 自动刷新）；clientSecret 非空（forceRefresh 前置条件）
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "key_1",
                                 accessToken: "initial_tok", refreshToken: "ref_tok", expiresIn: 3600)

        final class Def128Box: @unchecked Sendable {
            var fmHits = 0
            var oauthHits = 0
            let lock = NSLock()
        }
        let box = Def128Box()

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""

            // oauth/2.0/token：forceRefresh 经注入的 self.session.data(for:) 命中
            if url.contains("/oauth/2.0/token") {
                box.lock.lock(); box.oauthHits += 1; box.lock.unlock()
                let json = "{\"access_token\":\"fresh_tok\",\"refresh_token\":\"fresh_ref\",\"expires_in\":3600}".data(using: .utf8)!
                return (ok200(request), json)
            }

            // filemanager：持续返回 token 失效 errno=-6（shouldRefreshToken(-6)=true）
            if url.contains("method=filemanager") {
                box.lock.lock(); box.fmHits += 1; let n = box.fmHits; box.lock.unlock()
                // 无闸门回归保险：本应在 2 次内 throw，超 20 次=无限循环信号 → 抛错止损（防测试挂死）
                if n > 20 {
                    throw ApiBudgetTestFailure(description: "DEF-128 regression: fileManager looped \(n) times (gate missing)")
                }
                let json = "{\"errno\":-6,\"errmsg\":\"access token invalid\"}".data(using: .utf8)!
                return (ok200(request), json)
            }

            throw ApiBudgetTestFailure(description: "DEF-128-B unexpected url: \(url)")
        }

        let config = BaiduPanStorageConfig(appID: "app_1", appKey: "key_1",
                                           clientSecret: "secret_1", appFolderName: "CloudDrive")
        // BaiduPanAPIClient 直接构造（config tokens 空 → init 不覆盖种子 store；rate limit 默认 600/min 够用）
        let client = BaiduPanAPIClient(config: config, vaultID: vaultID, session: mockSession, tokenStore: store)

        var threw = false
        var caughtAuth = false
        do {
            try await client.rename(path: "/apps/CloudDrive/f.txt", newname: "g.txt")
        } catch {
            threw = true
            if let se = error as? StorageError, case .authenticationFailed = se { caughtAuth = true }
        }

        box.lock.lock(); let fm = box.fmHits; let oauth = box.oauthHits; box.lock.unlock()

        assert(threw, "DEF-128-B1: 连续 errno=-6 时 rename 必须 throw（闸门生效，非静默成功）")
        assert(caughtAuth, "DEF-128-B2: throw 为 StorageError.authenticationFailed（闸门语义对齐 GET/POST token 失效）")
        assert(fm == 2, "DEF-128-B3: fileManager 恰调用 2 次（首请求 + 刷新后递归一次），实际 \(fm)——无无限循环打满 API")
        assert(oauth == 1, "DEF-128-B4: forceRefresh（oauth/2.0/token）恰 1 次后闸门 throw，实际 \(oauth)——与 GET/POST retryOnTokenExpiry:false 对称")
    }

    // ── DEF-128-A（静态 grep）：retryOnTokenExpiry 闸门代码锚点 ──
    do {
        print("  ▶ DEF-128-A: static grep — retryOnTokenExpiry gate anchors in fileManager")
        let apiPath = #file.replacingOccurrences(
            of: "Tests/CloudDriveCoreTests/Storage/ApiBudgetGuardRegression.swift",
            with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient.swift")
        guard let src = try? String(contentsOfFile: apiPath, encoding: .utf8) else { throw ApiBudgetTestFailure(description: "DEF-154: 源码不可读 \(apiPath)") }  // DEF-154
        assert(src.contains("// DEF-128"), "DEF-128-A1: 源码含 // DEF-128 注释")
        assert(src.contains("func fileManager(opera: String, entries: [FileManagerEntry], ondup: String?, retryOnTokenExpiry: Bool = true)"),
               "DEF-128-A2: fileManager 签名含 retryOnTokenExpiry 闸门参数（默认 true）")
        assert(src.contains("guard retryOnTokenExpiry else"),
               "DEF-128-A3: 闸门 guard retryOnTokenExpiry else 存在（已刷新过一次则直接抛不递归）")
        assert(src.contains("retryOnTokenExpiry: false"),
               "DEF-128-A4: 递归调用传 retryOnTokenExpiry: false（对称 performGET/performFormPOST 范式）")
    }

    // ── DEF-182-A（静态 grep）：LIMIT + 游标 + R-8A 守卫锚点 ──
    do {
        print("  ▶ DEF-182-A: static grep — LIMIT+cursor+R-8A anchors in fetchCleanDirectories")
        let reconPath = #file.replacingOccurrences(
            of: "Tests/CloudDriveCoreTests/Storage/ApiBudgetGuardRegression.swift",
            with: "Sources/CloudDriveSync/SyncService+DirectoryReconciliation.swift")
        guard let src = try? String(contentsOfFile: reconPath, encoding: .utf8) else { throw ApiBudgetTestFailure(description: "DEF-154: 源码不可读 \(reconPath)") }  // DEF-154
        assert(src.contains("// DEF-182"), "DEF-182-A1: 源码含 // DEF-182 注释")
        assert(src.contains("remoteReconciliationBatchLimit"),
               "DEF-182-A2: 批量上限常量 remoteReconciliationBatchLimit 存在（预算有界）")
        assert(src.contains("LIMIT"),
               "DEF-182-A3: fetchCleanDirectories SQL 含 LIMIT（对账目录集每 pass 有界）")
        assert(src.contains("ReconciliationCursor"),
               "DEF-182-A4: 游标类型 ReconciliationCursor 存在（跨 pass 续拉机制）")
        // R-8A 不回归：父先子后主序保持 + 空路径守卫保持
        assert(src.contains("ORDER BY length(remote_path) ASC"),
               "DEF-182-A5: R-8A ORDER BY length(remote_path) ASC 父先子后保持（未回归）")
        assert(src.contains("remote_path != ''"),
               "DEF-182-A6: 空路径守卫 remote_path != '' 保持（未回归）")
    }

    // ── DEF-182-B（行为）：LIMIT 批量分页 + 游标续拉 在 SQL 层界预算且保覆盖 + R-8A 父先子后 ──
    do {
        print("  ▶ DEF-182-B: LIMIT+cursor bounds budget (200/pass) + full coverage across passes + R-8A parent-first")
        var rawDB: OpaquePointer?
        let dbPath = FileManager.default.temporaryDirectory
            .appendingPathComponent("def182_\(UUID().uuidString).db").path
        defer {
            sqlite3_close(rawDB)
            try? FileManager.default.removeItem(atPath: dbPath)
        }
        guard sqlite3_open(dbPath, &rawDB) == SQLITE_OK, let db = rawDB else {
            assert(false, "DEF-182-B: sqlite3_open 失败")
            return
        }
        // schema（镜像 sync_items 对账查询涉及的列；非密文态 fixture，无明文机密红线）
        let create = try SQLiteStatement(db: db, sql: """
            CREATE TABLE sync_items (
                vault_id TEXT, object_id TEXT, parent_id TEXT, name TEXT,
                is_directory INTEGER, size INTEGER, etag TEXT, remote_path TEXT,
                local_modified_at REAL, remote_modified_at REAL, sync_status TEXT,
                pin_policy TEXT, current_generation TEXT, created_at REAL, updated_at REAL,
                PRIMARY KEY (vault_id, object_id));
            """)
        _ = create.step()

        let vault = "def182_vault"
        // 复刻生产 fetchCleanDirectories 的 LIMIT+游标 SQL（DEF-182 triage ②）
        let batchLimit: Int64 = 200

        func insertDir(_ oid: String, _ remotePath: String) throws {
            let ins = try SQLiteStatement(db: db, sql: """
                INSERT INTO sync_items(vault_id,object_id,name,is_directory,remote_path,sync_status,local_modified_at,created_at,updated_at)
                VALUES (?,?,?,1,?,?,0,0,0);
                """)
            ins.bindText(vault, at: 1)
            ins.bindText(oid, at: 2)
            ins.bindText(remotePath, at: 3)
            ins.bindText(remotePath, at: 4)
            ins.bindText("synced", at: 5)
            _ = ins.step()
        }

        // 2 条浅层父目录（length 2）+ 250 条 /d/NNNN（length 8）= 252 清洁目录行
        try insertDir("d_a", "/a")
        try insertDir("d_b", "/b")
        for i in 1...250 { try insertDir("d_\(i)", String(format: "/d/%04d", i)) }

        func fetchBatch(cursor: (Int, String)?) throws -> [(String, String)] {
            var sql = """
                SELECT object_id, remote_path FROM sync_items
                WHERE vault_id = ? AND is_directory = 1 AND sync_status IN ('synced','cloudOnly') AND remote_path != ''
                """
            if cursor != nil {
                sql += " AND (length(remote_path) > ? OR (length(remote_path) = ? AND remote_path > ?))"
            }
            sql += " ORDER BY length(remote_path) ASC, remote_path ASC LIMIT ?;"
            let stmt = try SQLiteStatement(db: db, sql: sql)
            var idx: Int32 = 1
            stmt.bindText(vault, at: idx); idx += 1
            if let c = cursor {
                stmt.bindInt64(Int64(c.0), at: idx); idx += 1
                stmt.bindInt64(Int64(c.0), at: idx); idx += 1
                stmt.bindText(c.1, at: idx); idx += 1
            }
            stmt.bindInt64(batchLimit, at: idx)
            var rows: [(String, String)] = []
            while stmt.step() == SQLITE_ROW {
                rows.append((stmt.columnText(at: 0), stmt.columnText(at: 1)))
            }
            return rows
        }

        let batch1 = try fetchBatch(cursor: nil)
        assert(batch1.count == 200,
               "DEF-182-B1: 首批 LIMIT=200 界预算（实际 \(batch1.count)，总清洁目录 252，原无界 SELECT 会一次拉 252）")
        // R-8A 父先子后：length ASC → /a、/b（length 2）必先于 /d/NNNN（length 8）
        assert(batch1.first?.1 == "/a" && batch1.dropFirst().first?.1 == "/b",
               "DEF-182-B2: ORDER BY length ASC 父先子后保持（/a、/b 先于 /d/NNNN，R-8A 未回归）")

        // 游标续拉：从 batch1 末行继续
        let last1 = batch1.last!.1
        let batch2 = try fetchBatch(cursor: (last1.count, last1))
        assert(batch2.count == 52,
               "DEF-182-B3: 游标续拉第二批 = 余量 52（实际 \(batch2.count)，252-200=52，跨 pass 全量覆盖）")
        assert(batch1.count + batch2.count == 252,
               "DEF-182-B4: 两批合计 252 = 全量覆盖（无遗漏无重复，游标推进有效）")

        // 第三批（游标已到末尾）：应返回 0（覆盖完结，下 pass 从头）
        let last2 = batch2.last!.1
        let batch3 = try fetchBatch(cursor: (last2.count, last2))
        assert(batch3.isEmpty,
               "DEF-182-B5: 游标耗尽后第三批为空（全覆盖完结，下 pass 从头覆盖新增浅层目录）")
    }

    print("✅ [ApiBudgetGuard] All DEF-128 + DEF-182 checks passed")
}
