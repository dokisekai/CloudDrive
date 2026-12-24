//
//  LeaseFailSemanticsRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-121 回归：acquireLease stmt-nil 失败语义（吞错族·fail-loud vs fail-open）
//
//  背景：acquireLease（BaiduPanTokenStore）原在 stmt-nil（db 坏：无法获取句柄/编译语句）时
//  `return false`，与「被抢」（CAS 不匹配 sqlite3_changes()==0）混为一谈——调用方 validAccessToken
//  误判为被抢 → sleep+continue 空转 maxWaitIterations 后冒泡误导性 networkError("lease wait timed out")。
//  DEF-121 将 stmt-nil 改为直接 throw（fail-loud），与「db 坏单独发信号」哲学对齐：
//    - acquireLease ：无内存等价态可乐观授权（未持久化租约无 single-flight 意义），故 fail-loud(throw)。
//    - commitRefresh：原 AD-22 R-1 fail-open（内存已更新、db 坏乐观 return true）已演进为 fail-loud——
//      refresh_token 一次性消耗，「内存先更新、db 后写」会留下跨进程不一致窗口（他进程读 db 得旧
//      refresh_token → 误判掉线）。现改为 db 接受该对之后才更新内存与 Keychain，写通道失败即 throw。
//
//  可达性说明（重要）：acquireLease 为 private，且其 stmt-nil 守卫在 validAccessToken 正常流中
//  **防御性不可达**——readLeaseOwner(L1170, try 非 try?) 先于 acquireLease 触碰同一 conn.getHandle()，
//  db 坏时 readLeaseOwner 先 throw。故本套件在「SQL CAS 层」(T-1/T-2) 守护被抢=false 的区分语义，
//  在「源码层」(T-3/T-4) 直接守护 DEF-121 的 throw 落码与 commitRefresh fail-loud 演进
//  （参照 T-CR-10 / BaiduPanResumeRetryRegression #file 源码静态锚范式）。
//
//  断言：
//    T-1  被抢（活跃竞争租约）→ acquireLease UPDATE CAS 不匹配 → sqlite3_changes()==0 → 映射 return false
//         （被抢 = 合法轮询，NOT throw；与 db 坏区分）
//    T-2  空闲（refreshing_by NULL）→ acquireLease UPDATE CAS 命中 → sqlite3_changes()==1 → 映射 return true
//         （acquired 基线，与 T-1 对比）
//    T-3  acquireLease stmt-nil 守卫 → throw StorageError.fileSystemError（DEF-121 落码，非 return false）
//         （直接守护 DEF-121 回退：else { return false } 不得重现）
//    T-4  commitRefresh 持久化失败 → fail-loud throw（try getHandle/prepare/step）+
//         「db 先行、内存后随」（setInMemoryToken 位于 CAS 判定之后）
//         （守护演进后语义：不得回退成 AD-22 R-1 fail-open 乐观 return true）
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveStorage
import CloudDrivePersistence
import CloudDriveSecurity

func runLeaseFailSemanticsRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔐 Running Lease Fail-Semantics Regressions (DEF-121)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨用例共享；先清空保证隔离（教训 #33）
    BaiduPanTokenStore.clearInMemoryTokens()

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [LeaseFailSemantics] PASSED: \(name)")
        } else {
            print("  ❌ [LeaseFailSemantics] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    func tempDBURL() -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("bp_lfs_\(UUID().uuidString).db")
    }
    func cleanupDB(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: url.appendingPathExtension("shm"))
    }

    /// 手动写入活跃竞争租约（模拟「被抢」场景：owner + since 偏移）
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

    /// 执行 acquireLease 的等价 UPDATE SQL（与生产 BaiduPanTokenStore.acquireLease L554-558 逐字一致），
    /// 返回 sqlite3_changes()（==1 → 抢到/return true；==0 → 被抢/return false）。
    func execAcquireLeaseSQL(_ dbURL: URL, vaultID: String, owner: String, leaseDuration: TimeInterval) throws -> Int32 {
        let raw = SQLiteConnection(dbPath: dbURL)
        defer { raw.close() }
        let handle = try raw.getHandle()
        let sql = """
        UPDATE baidupan_tokens
           SET refreshing_by = ?, refreshing_since = ?
         WHERE vault_id = ?
           AND (refreshing_by IS NULL OR refreshing_since IS NULL OR ? - refreshing_since >= ?);
        """
        let stmt = try SQLiteStatement(db: handle, sql: sql)
        let now = Date().timeIntervalSince1970
        stmt.bindText(owner, at: 1)
        stmt.bindDouble(now, at: 2)
        stmt.bindText(vaultID, at: 3)
        stmt.bindDouble(now, at: 4)
        stmt.bindDouble(leaseDuration, at: 5)
        _ = stmt.step()
        return sqlite3_changes(handle)
    }

    // ════════════════════════════════════════════════════════════════
    // T-1：被抢（活跃竞争租约）→ CAS 不匹配 → changes==0 → 映射 return false（NOT throw）
    // 生产 leaseDuration=30s；竞争租约 sinceAgo=0（now-since=0 < 30 → WHERE 不命中）
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-1: 被抢（活跃竞争租约）→ acquireLease CAS 不匹配 changes==0（映射 return false）...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "lfs_t1_\(UUID().uuidString)"
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "access_t1", refreshToken: "refresh_t1", expiresIn: 3600)
        // 模拟竞争：另一 owner 持有活跃租约（sinceAgo=0 → 未过 stale 窗口）
        try seedLease(dbURL, vaultID, owner: "rivalOwner_t1", sinceAgo: 0)

        let changes = try execAcquireLeaseSQL(dbURL, vaultID: vaultID, owner: "myOwner_t1", leaseDuration: 30)
        print("  🔍 [LeaseFailSemantics] T-1 诊断：sqlite3_changes=\(changes)（期望 0=被抢）")
        assert(changes == 0, "T-1: 被抢时 CAS 不匹配 changes==0 → 映射 return false（合法轮询，NOT throw；db 坏才 throw）")
    }

    // ════════════════════════════════════════════════════════════════
    // T-2：空闲（refreshing_by NULL）→ CAS 命中 → changes==1 → 映射 return true
    // saveAuthorized 写入的行 refreshing_by=NULL（L625），空闲可抢
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-2: 空闲（refreshing_by NULL）→ acquireLease CAS 命中 changes==1（映射 return true）...")
        let dbURL = tempDBURL()
        defer { cleanupDB(dbURL) }
        let store = BaiduPanTokenStore(dbURL: dbURL)
        let vaultID = "lfs_t2_\(UUID().uuidString)"
        try store.saveAuthorized(vaultID: vaultID, appID: "app", clientID: "cli",
            accessToken: "access_t2", refreshToken: "refresh_t2", expiresIn: 3600)
        // 不 seedLease → 行保持 saveAuthorized 写入的空闲态（refreshing_by=NULL）

        let changes = try execAcquireLeaseSQL(dbURL, vaultID: vaultID, owner: "myOwner_t2", leaseDuration: 30)
        print("  🔍 [LeaseFailSemantics] T-2 诊断：sqlite3_changes=\(changes)（期望 1=抢到）")
        assert(changes == 1, "T-2: 空闲时 CAS 命中 changes==1 → 映射 return true（acquired 基线，与 T-1 被抢对比）")
    }

    // ════════════════════════════════════════════════════════════════
    // T-3：acquireLease stmt-nil 守卫 → throw（DEF-121 落码，非 return false）
    // 源码静态锚：经 #file 回溯仓库根，读 BaiduPanTokenStore.swift，提取 acquireLease 函数体，
    // 断言含 `throw StorageError.fileSystemError`（DEF-121 fail-loud）且不含 `else { return false }`（旧吞错守卫）。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-3: acquireLease stmt-nil → throw StorageError.fileSystemError（DEF-121 源码守卫）...")
        let tokenStorePath = #file.replacingOccurrences(
            of: "Tests/CloudDriveCoreTests/Queue/LeaseFailSemanticsRegression.swift",
            with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanTokenStore.swift")
        let src = (try? String(contentsOfFile: tokenStorePath, encoding: .utf8)) ?? ""
        assert(!src.isEmpty, "T-3a: BaiduPanTokenStore.swift 源码可读（路径=\(tokenStorePath)）")

        // 提取 acquireLease 函数体：从函数签名到紧随其后的 releaseLease 签名（ exclusive ）
        let acquireSig = "private func acquireLease(vaultID: String, owner: String) throws -> Bool {"
        let releaseSig = "private func releaseLease(vaultID: String, owner: String)"
        let acquireBody: String
        if let a = src.range(of: acquireSig),
           let r = src.range(of: releaseSig),
           a.lowerBound <= r.lowerBound {
            acquireBody = String(src[a.lowerBound..<r.lowerBound])
        } else {
            acquireBody = ""
        }
        assert(!acquireBody.isEmpty, "T-3b: acquireLease 函数体定位成功（签名→releaseLease 边界）")
        // DEF-121 标记注释存在
        assert(acquireBody.contains("// DEF-121"), "T-3c: acquireLease 含 // DEF-121 标记注释")
        // fail-loud：stmt-nil 守卫 throw StorageError.fileSystemError（区分 db 坏 vs 被抢）
        assert(acquireBody.contains("throw StorageError.fileSystemError"),
            "T-3d: acquireLease stmt-nil 守卫 throw StorageError.fileSystemError（DEF-121 fail-loud 落码）")
        // 回退守卫：旧 `else { return false }` 吞错守卫不得重现（注释文本不含该串，故断言安全）
        assert(!acquireBody.contains("else { return false }"),
            "T-3e: acquireLease 不含旧 stmt-nil 吞错守卫 `else { return false }`（DEF-121 未被回退）")
    }

    // ════════════════════════════════════════════════════════════════
    // T-4：commitRefresh 持久化失败语义（演进：AD-22 R-1 fail-open → fail-loud）
    // 历史：原 stmt-nil 时「内存已更新（setInMemoryToken），db 坏乐观 return true」（AD-22 R-1 fail-open）。
    // 现：refresh_token 一次性消耗——「内存先更新、db 后写」会在 db 写失败时留下
    //     「内存有新 token 但 db 仍旧值」的跨进程不一致窗口（他进程读 db 得旧 refresh_token → 误判掉线）。
    //     故改为 fail-loud：getHandle/prepare/step 失败即 throw，且内存与 Keychain 仅在 db 接受该对之后
    //     才更新（setInMemoryToken 后移到 CAS 成功之后），两侧永不分裂。
    // 断言：守护 fail-loud 落码 + 「db 先行、内存后随」的顺序，不得回退成 fail-open 乐观 return true。
    // ════════════════════════════════════════════════════════════════
    do {
        print("  ▶ T-4: commitRefresh 持久化失败 → fail-loud throw + db 先行内存后随（防 fail-open 回退）...")
        let tokenStorePath = #file.replacingOccurrences(
            of: "Tests/CloudDriveCoreTests/Queue/LeaseFailSemanticsRegression.swift",
            with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanTokenStore.swift")
        let src = (try? String(contentsOfFile: tokenStorePath, encoding: .utf8)) ?? ""
        assert(!src.isEmpty, "T-4a: BaiduPanTokenStore.swift 源码可读")

        // 提取 commitRefresh 函数体：从签名到紧随其后的 delete 签名（ exclusive ）
        let commitSig = "private func commitRefresh("
        let deleteSig = "public func delete(vaultID: String) {"
        let commitBody: String
        if let a = src.range(of: commitSig),
           let r = src.range(of: deleteSig),
           a.lowerBound <= r.lowerBound {
            commitBody = String(src[a.lowerBound..<r.lowerBound])
        } else {
            commitBody = ""
        }
        assert(!commitBody.isEmpty, "T-4b: commitRefresh 函数体定位成功（签名→delete 边界）")
        // fail-loud：db 写通道失败即 throw（不得回退成 `else { return true }` 乐观 fail-open）
        assert(commitBody.contains("let handle = try conn.getHandle()"),
            "T-4c: commitRefresh getHandle 用 try（fail-loud，非 try? 吞错）")
        assert(commitBody.contains("let stmt = try SQLiteStatement(db: handle, sql: sql)"),
            "T-4d: commitRefresh prepare 用 try（fail-loud，非 try? 吞错）")
        assert(!commitBody.contains("let stmt = try? SQLiteStatement"),
            "T-4e: commitRefresh 不含旧 stmt-nil 吞错守卫 `try? SQLiteStatement`（fail-open 未回退）")
        // 「db 先行、内存后随」：CAS 命中后才 setInMemoryToken（内存不得先于 db 接受而更新）
        let changesIdx = commitBody.range(of: "SQLiteConnection.changesCount(on: handle) > 0")
        let memIdx = commitBody.range(of: "Self.setInMemoryToken(")
        assert(changesIdx != nil && memIdx != nil && changesIdx!.lowerBound < memIdx!.lowerBound,
            "T-4f: setInMemoryToken 位于 CAS changesCount 判定之后（db 先行、内存后随，无跨进程不一致窗口）")
        // 返回值语义保留：CAS 未命中（他进程已刷新）→ false；命中并提交 → true
        assert(commitBody.contains("return true"),
            "T-4g: commitRefresh 提交成功返回 true（winner 读新 token 语义保留）")
    }

    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔐 Lease Fail-Semantics Regressions (DEF-121) — 全部通过")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
}
