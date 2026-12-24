//
//  SyncDatabaseOpener.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  sync_v2.db 打开器：打开后立即执行 PRAGMA integrity_check(100)，
//  非 ok 即判定损坏 → 归档（sync_v2_corrupted_<yyyyMMdd_HHmmss>.db，
//  一并迁移 -wal/-shm，显式保留 Payloads/）→ 抛 DatabaseError.corrupted。
//  绝不静默重建（sync-specification.md §5.3 / G-C.5）。
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveSupport

/// sync_v2.db 打开与损坏归档门面。
///
/// 设计要点（对照 sync-specification.md §5.3）：
/// 1. 打开后同步执行 `PRAGMA integrity_check(100)`，首行非 `"ok"` 即损坏。
/// 2. 损坏时：先 close 释放句柄 → 同卷原子 move 主 db 与 -wal/-shm →
///    命名 `sync_v2_corrupted_<yyyyMMdd_HHmmss>.db` → 显式保留 `Payloads/`。
/// 3. 绝不调用 createTables 重建空库；统一抛 `DatabaseError.corrupted(path:backupPath:)`。
/// 4. `openSyncDatabaseWithRecoveryHint(at:)` 在损坏时包装为 `VFSError.databaseError`，
///    文案含字面「导出未同步修改」，供 appex / SyncService 直接展示。
public enum SyncDatabaseOpener {

    // MARK: - Public API

    /// 打开 sync_v2.db；若已存在则做 integrity_check，损坏时归档并抛 `.corrupted`。
    ///
    /// - 不存在（全新 vault）：首次创建并打开，不做 integrity_check（空库必然 ok）。
    /// - 存在：打开后执行 `PRAGMA integrity_check(100)`；首行 == `"ok"` 返回可用连接；
    ///   否则进入归档流程并抛 `DatabaseError.corrupted(path: dbURL, backupPath: archive)`。
    /// - 归档失败（磁盘满 / 只读）：抛 `DatabaseError.corrupted(path:, backupPath: nil)`，
    ///   原始损坏 db 原样保留，**绝不退化为静默重建**。
    public static func openSyncDatabase(at url: URL) throws -> SQLiteConnection {
        let existedBefore = FileManager.default.fileExists(atPath: url.path)
        // 全新 db（主文件不存在）：CREATE 前清理孤立 -wal/-shm。
        // 旧 WAL 若残留会被同名新建空库在 open 时 recovery 重放，造成孤儿事务污染空库。
        if !existedBefore {
            removeOrphanedSidecars(at: url.path)
        }
        let connection = SQLiteConnection(dbPath: url)
        do {
            try connection.open()
        } catch {
            // 已存在的 db 打不开（header 损坏致 WAL PRAGMA 失败等）→ 按损坏归档
            if existedBefore {
                throw performArchive(connection: connection, dbURL: url, triggerError: error)
            }
            // 全新 db 打不开 = 真实 IO 错误，原样向上抛（不归档、不重建）
            throw error
        }

        if existedBefore {
            let healthy = verifyIntegrity(connection)
            if !healthy {
                // 构造一个描述性触发错误（integrity_check 非 ok），供 performArchive 日志记录
                let firstRow = integrityCheckFirstRow(connection) ?? "nil"
                let trigger = DatabaseError.stepFailed(
                    sql: "PRAGMA integrity_check(100);",
                    code: 0,
                    message: "integrity_check first row: \(firstRow)"
                )
                throw performArchive(connection: connection, dbURL: url, triggerError: trigger)
            }
        }
        return connection
    }

    /// 打开 sync_v2.db，损坏时包装为带「导出未同步修改」提示的 `VFSError.databaseError`。
    ///
    /// 与 `openSyncDatabase(at:)` 的区别仅在错误形态：底层归档行为一致。
    /// 供 appex / SyncService 等需要直接展示用户提示的入口调用。
    public static func openSyncDatabaseWithRecoveryHint(at url: URL) throws -> SQLiteConnection {
        do {
            return try openSyncDatabase(at: url)
        } catch DatabaseError.corrupted(let path, let backup) {
            throw VFSError.databaseError(userRecoveryMessage(forCorruptedPath: path, backupPath: backup))
        }
    }

    /// 返回 `PRAGMA integrity_check(100)` 的首行结果（`"ok"` 表示健康）。
    /// 任何异常（prepare 失败 / step 无行）返回 nil。
    ///
    /// - Important: `connection.rawHandle` 会**惰性自动重开**连接（见 SQLiteConnection.rawHandle）：
    ///   对未显式 `open()` 的句柄调用本方法有隐式打开副作用，会触发 sqlite3_open_v2 + WAL/NORMAL PRAGMA。
    ///   归档流程必须在调用本方法**之前**完成 close，否则 rawHandle 会重新打开已被判定损坏的 db。
    public static func integrityCheckFirstRow(_ connection: SQLiteConnection) -> String? {
        guard let handle = connection.rawHandle else { return nil }
        guard let stmt = try? SQLiteStatement(db: handle, sql: "PRAGMA integrity_check(100);") else {
            return nil
        }
        if stmt.step() == SQLITE_ROW {
            return stmt.columnText(at: 0)
        }
        return nil
    }

    /// 构造面向用户的损坏恢复提示文案（含字面「导出未同步修改」）。
    public static func userRecoveryMessage(forCorruptedPath path: String, backupPath: String?, language: AppLanguage = .english) -> String {
        let catalog = LocalizationCatalog.shared
        let archiveName = backupPath.map { URL(fileURLWithPath: $0).lastPathComponent }
            ?? catalog.text("database_recovery_archive_failed", language: language)
        return catalog.text("database_recovery_prefix", language: language) + archiveName
            + catalog.text("database_recovery_export", language: language) + path + ")"
    }

    /// Render a known recovery diagnostic in the selected language without translating paths.
    public static func localizedRecoveryMessage(_ diagnostic: String, language: AppLanguage) -> String {
        let catalog = LocalizationCatalog.shared
        let prefix = catalog.text("database_recovery_prefix", language: .english)
        let archiveFailure = catalog.text("database_archiving_failed_prefix", language: .english)
        guard diagnostic.hasPrefix(prefix) || diagnostic.hasPrefix(archiveFailure) else { return diagnostic }
        return ["database_recovery_prefix", "database_recovery_archive_failed", "database_recovery_export", "database_archiving_failed_prefix"].reduce(diagnostic) { value, key in
            value.replacingOccurrences(of: catalog.text(key, language: .english), with: catalog.text(key, language: language))
        }
    }

    // MARK: - Internal Helpers

    /// 对已打开的连接做 integrity_check，返回是否健康。
    private static func verifyIntegrity(_ connection: SQLiteConnection) -> Bool {
        integrityCheckFirstRow(connection) == "ok"
    }

    /// 清理指定 db 路径下的孤立 -wal/-shm 辅助文件（主 db 不存在时调用）。
    /// 防止旧 WAL 被同名新建空库在 open 阶段 recovery 重放造成孤儿事务污染。
    /// 删除失败仅记录日志不抛错：最坏情况是新库 open 时 SQLite 会 recovery 重放残留 WAL
    /// （即本机制要防的污染）——此分支仅在连删除权限都没有的极端场景到达，风险以 ⚠️ 日志显式暴露。
    private static func removeOrphanedSidecars(at dbPath: String) {
        for suffix in ["-wal", "-shm"] {
            let sidecar = dbPath + suffix
            guard FileManager.default.fileExists(atPath: sidecar) else { continue }
            do {
                try FileManager.default.removeItem(atPath: sidecar)
                print("🧹 Removed orphaned sidecar: \(sidecar) (main database absent; prevents stale WAL replay)")
            } catch {
                print("⚠️ Orphaned sidecar cleanup failed (ignored): \(sidecar) -> \(error.localizedDescription)")
            }
        }
    }

    /// 损坏归档：close 句柄 → move 主 db + -wal/-shm → 保留 Payloads → 返回 `.corrupted`。
    /// 归档失败（磁盘满 / 只读）返回 `.corrupted(path:, backupPath: nil)`，不重建。
    private static func performArchive(connection: SQLiteConnection, dbURL: URL, triggerError: Error) -> DatabaseError {
        // 入口日志：记录触发归档的原始错误与归档目标，便于运维定位（不含机密）。
        // 先打印 archiveURL 需要先生成，故提前计算。
        let dir = dbURL.deletingLastPathComponent()
        let archiveURL = makeUniqueArchiveURL(in: dir)
        print("🧨 Archive triggered: \(dbURL.lastPathComponent) -> \(archiveURL.lastPathComponent); original error: \(triggerError.localizedDescription)")

        // 先释放 SQLite 句柄，确保 moveItem 同卷原子 rename 不被占用。
        // transactionDepth 此时必为 0（打开后仅跑过读 PRAGMA，未进事务）。
        connection.close()

        // 主 db 归档（同卷原子 rename）
        do {
            try FileManager.default.moveItem(atPath: dbURL.path, toPath: archiveURL.path)
        } catch {
            // 归档失败：原始损坏 db 原样保留，绝不退化为静默重建（sync-spec §5.3 / G-C.5）
            print("⚠️ Archive failed (disk full or read-only); original corrupt database preserved: \(dbURL.lastPathComponent) -> \(error.localizedDescription)")
            return DatabaseError.corrupted(path: dbURL.path, backupPath: nil)
        }

        // WAL 模式辅助文件随主库归档。旧 -wal/-shm 若残留：
        //   - 当本目录后续新建同名空库时，SQLite 会在 open 阶段 recovery 重放同名 -wal，
        //     把孤儿事务写进新库 → 污染空库。故 sidecar 必须随迁；迁不动则删除，绝不残留。
        //   （sidecar 非权威数据，删除安全；主 db 已移走即权威已归档。）
        for suffix in ["-wal", "-shm"] {
            let sidecar = dbURL.path + suffix
            guard FileManager.default.fileExists(atPath: sidecar) else { continue }
            do {
                try FileManager.default.moveItem(atPath: sidecar, toPath: archiveURL.path + suffix)
            } catch {
                // 随迁失败：改为删除（sidecar 非权威，删除安全；必须保证原路径不残留）
                do {
                    try FileManager.default.removeItem(atPath: sidecar)
                } catch {
                    // 删除也失败（极端：文件系统只读）——此时主归档已完成，但 sidecar 残留
                    // 是潜在污染源，必须在日志中显式暴露供运维介入；不阻塞归档返回。
                    print("⚠️ Sidecar move and removal both failed (read-only filesystem?); stale sidecar may contaminate database: \(sidecar) -> \(error.localizedDescription)")
                }
            }
        }

        // 显式不变量：Payloads/ 目录原样保留（不创建、不删除、不移动）。
        // item_generations.is_dirty=1 的未上传内容在 db 归档后只能靠用户从此目录手工导出。
        let payloadsDir = dir.appendingPathComponent("Payloads")
        if FileManager.default.fileExists(atPath: payloadsDir.path) {
            print("📦 Payloads preserved at \(payloadsDir.path) (unsynced changes preserved for export)")
        }
        // 全新 vault 无 Payloads 目录时归档正常完成，不创建空 Payloads（断言 ⑨）

        return DatabaseError.corrupted(path: dbURL.path, backupPath: archiveURL.path)
    }

    /// 生成归档路径：`<dir>/sync_v2_corrupted_<yyyyMMdd_HHmmss>.db`。
    /// 同秒碰撞时按 +1s 递增避开（仍保持 yyyyMMdd_HHmmss 正则形态）。
    private static func makeUniqueArchiveURL(in dir: URL) -> URL {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current

        let now = Date()
        var candidate = dir.appendingPathComponent("sync_v2_corrupted_\(formatter.string(from: now)).db")
        var bump = 0
        while FileManager.default.fileExists(atPath: candidate.path) {
            bump += 1
            if bump > 10 { break }  // 极端连续 10 次同秒碰撞：放弃避让，交由 moveItem 报错走归档失败分支
            let bumped = Date(timeIntervalSince1970: now.timeIntervalSince1970 + Double(bump))
            candidate = dir.appendingPathComponent("sync_v2_corrupted_\(formatter.string(from: bumped)).db")
        }
        return candidate
    }
}
