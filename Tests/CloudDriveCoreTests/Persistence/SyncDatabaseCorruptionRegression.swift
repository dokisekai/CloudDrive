//
//  SyncDatabaseCorruptionRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.4.3「DB 损坏归档（禁静默重建）」回归。
//  覆盖分析报告测试点断言 ①~⑨（⑩ 由 swift build / test.sh 兜底）。
//

import Foundation
import CloudDriveCore
import CloudDrivePersistence
import CloudDriveContracts
import CloudDriveSupport

private struct RegressionFailure: Error, CustomStringConvertible {
    let description: String
}

/// sync_v2.db 损坏归档机制回归入口（由 main.swift 注册调用）。
public func runSyncDatabaseCorruptionRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw RegressionFailure(description: description) }
        checks += 1
    }

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-sync-db-corruption-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let archiveRegex = try NSRegularExpression(pattern: "^sync_v2_corrupted_\\d{8}_\\d{6}\\.db$")
    func matchesArchive(_ name: String) -> Bool {
        archiveRegex.firstMatch(in: name, range: NSRange(location: 0, length: name.utf16.count)) != nil
    }

    // ────────────────────────────────────────────────────────────────
    // ⑥ 正常 db 打开后 integrity_check 首行 == "ok"
    // ────────────────────────────────────────────────────────────────
    let freshDir = root.appendingPathComponent("vault-fresh")
    try FileManager.default.createDirectory(at: freshDir, withIntermediateDirectories: true)
    let freshDBURL = freshDir.appendingPathComponent("sync_v2.db")
    let freshConn = try SyncDatabaseOpener.openSyncDatabase(at: freshDBURL)
    defer { freshConn.close() }
    try expect(freshConn.isOpen, "正常 db 打开后应 isOpen")
    try expect(SyncDatabaseOpener.integrityCheckFirstRow(freshConn) == "ok",
               "正常 db 的 integrity_check 首行应为 ok")

    // ────────────────────────────────────────────────────────────────
    // ①②③⑤⑨ 损坏 db 归档（含 Payloads 保留 / 全新 vault 无 Payloads 分支）
    // ────────────────────────────────────────────────────────────────
    let vault = root.appendingPathComponent("vault-corrupt")
    try FileManager.default.createDirectory(at: vault, withIntermediateDirectories: true)
    let dbURL = vault.appendingPathComponent("sync_v2.db")

    // 先建一个正常 sync_v2.db，再注入 header 损坏
    let setupConn = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    setupConn.close()
    try corruptSQLiteHeader(at: dbURL)

    // 准备 Payloads 目录 + 一个 dirty payload（断言 ③ 原样保留）
    let payloadsDir = vault.appendingPathComponent("Payloads")
    try FileManager.default.createDirectory(at: payloadsDir, withIntermediateDirectories: true)
    let payloadContent = Data("unsynced-local-edit-代次".utf8)
    let payloadFile = payloadsDir.appendingPathComponent("generation-abc")
    try payloadContent.write(to: payloadFile)
    let payloadsCountBefore = (try FileManager.default.contentsOfDirectory(atPath: payloadsDir.path)).count

    // ① opener 应抛 DatabaseError.corrupted，而非返回 isOpen 空库
    var threwCorrupted = false
    var caughtPath: String?
    var caughtBackup: String?
    do {
        _ = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    } catch DatabaseError.corrupted(let p, let b) {
        threwCorrupted = true
        caughtPath = p
        caughtBackup = b
    }
    try expect(threwCorrupted, "损坏 db 调 opener 必须抛 DatabaseError.corrupted，而非返回空库")
    try expect(caughtPath == dbURL.path, ".corrupted.path 应为损坏 db 路径")

    // ② 归档文件名严格匹配 ^sync_v2_corrupted_\d{8}_\d{6}\.db$
    let entries = try FileManager.default.contentsOfDirectory(atPath: vault.path)
    let archives = entries.filter(matchesArchive)
    try expect(archives.count == 1, "vault 目录应恰好一个匹配归档命名的文件，实得：\(archives)")
    if let firstArchive = archives.first {
        try expect(caughtBackup?.hasSuffix(firstArchive) == true,
                   ".corrupted.backupPath 应指向归档文件")
    }

    // ③ Payloads 目录原样保留（文件数与内容不变）
    try expect(FileManager.default.fileExists(atPath: payloadFile.path), "归档后 Payloads 内 payload 文件仍在")
    try expect(FileManager.default.contents(atPath: payloadFile.path) == payloadContent, "payload 内容未变")
    let payloadsCountAfter = (try FileManager.default.contentsOfDirectory(atPath: payloadsDir.path)).count
    try expect(payloadsCountBefore == payloadsCountAfter, "Payloads 目录文件数不变（原样保留）")

    // ⑤ 归档副本仍为真损坏 db（integrity_check 非 ok）→ 证明归档前句柄已 close、rename 的是真损坏 db
    if let archiveName = archives.first {
        let archiveURL = vault.appendingPathComponent(archiveName)
        let archiveConn = SQLiteConnection(dbPath: archiveURL)
        do { try archiveConn.open() } catch {}
        defer { archiveConn.close() }
        let archiveIntegrity = SyncDatabaseOpener.integrityCheckFirstRow(archiveConn)
        try expect(archiveIntegrity != "ok",
                   "归档副本应为损坏 db（integrity_check 非 ok），实得：\(archiveIntegrity ?? "nil")")
    }

    // ────────────────────────────────────────────────────────────────
    // ④ 提示文案含字面「导出未同步修改」（经 recovery-hint 入口抛 VFSError）
    // ────────────────────────────────────────────────────────────────
    let vault2 = root.appendingPathComponent("vault-corrupt-hint")
    try FileManager.default.createDirectory(at: vault2, withIntermediateDirectories: true)
    let dbURL2 = vault2.appendingPathComponent("sync_v2.db")
    let setup2 = try SyncDatabaseOpener.openSyncDatabase(at: dbURL2)
    setup2.close()
    try corruptSQLiteHeader(at: dbURL2)

    var hintError: Error?
    do {
        _ = try SyncDatabaseOpener.openSyncDatabaseWithRecoveryHint(at: dbURL2)
    } catch {
        hintError = error
    }
    try expect(hintError != nil, "recovery-hint 入口在损坏场景必须抛错")
    let canonicalHint = String(describing: hintError!)
    try expect(canonicalHint.contains("export unsynced changes"),
               "Canonical recovery diagnostic must explain exporting unsynced changes: \(canonicalHint)")
    if let vfsError = hintError as? VFSError, case .databaseError(let detail) = vfsError {
        let chineseHint = SyncDatabaseOpener.localizedRecoveryMessage(detail, language: .chinese)
        try expect(chineseHint.contains("导出未同步修改") && chineseHint.contains("Payloads"),
                   "Chinese recovery UI must preserve the instruction to export unsynced changes")
    } else {
        try expect(false, "Recovery hint must retain its typed VFSError")
    }

    // ────────────────────────────────────────────────────────────────
    // ⑦ 同 vault 连续两次损坏归档，文件名不碰撞
    // ────────────────────────────────────────────────────────────────
    let vault3 = root.appendingPathComponent("vault-multi")
    try FileManager.default.createDirectory(at: vault3, withIntermediateDirectories: true)
    let dbURL3 = vault3.appendingPathComponent("sync_v2.db")
    for round in 0..<2 {
        // 重建一个正常 sync_v2.db（上一轮已被归档移走）
        let s = try SyncDatabaseOpener.openSyncDatabase(at: dbURL3)
        s.close()
        try corruptSQLiteHeader(at: dbURL3)
        do {
            _ = try SyncDatabaseOpener.openSyncDatabase(at: dbURL3)
        } catch DatabaseError.corrupted {
            // 期望：归档并抛 .corrupted
        }
        _ = round
    }
    let multiEntries = try FileManager.default.contentsOfDirectory(atPath: vault3.path)
    let multiArchives = multiEntries.filter(matchesArchive)
    try expect(multiArchives.count == 2, "连续两次损坏归档应产生 2 个归档文件，实得：\(multiArchives)")
    try expect(Set(multiArchives).count == multiArchives.count, "归档文件名不得重复")

    // ────────────────────────────────────────────────────────────────
    // ⑨ Payloads 目录不存在时（全新 vault）归档正常完成、不创建空 Payloads
    // ────────────────────────────────────────────────────────────────
    let vault4 = root.appendingPathComponent("vault-no-payloads")
    try FileManager.default.createDirectory(at: vault4, withIntermediateDirectories: true)
    let dbURL4 = vault4.appendingPathComponent("sync_v2.db")
    let s4 = try SyncDatabaseOpener.openSyncDatabase(at: dbURL4)
    s4.close()
    try corruptSQLiteHeader(at: dbURL4)
    try expect(!FileManager.default.fileExists(atPath: vault4.appendingPathComponent("Payloads").path),
               "全新 vault 归档前无 Payloads 目录")
    var threwCorruptedNoPayload = false
    do {
        _ = try SyncDatabaseOpener.openSyncDatabase(at: dbURL4)
    } catch DatabaseError.corrupted {
        threwCorruptedNoPayload = true
    }
    try expect(threwCorruptedNoPayload, "Payloads 不存在时归档仍应正常完成并抛 .corrupted")
    try expect(!FileManager.default.fileExists(atPath: vault4.appendingPathComponent("Payloads").path),
               "归档不应创建空 Payloads 目录")

    // ────────────────────────────────────────────────────────────────
    // ⑧ legacy vfs.db 损坏归档行为（DEF-221：D.4.3 时代「本任务未触碰 VFSDatabase」口径已过时）
    //    DEF-016 已在 VFSDatabase.initialize catch 补 isCorruptionError 分类 + 归档 fail-closed：
    //    header 损坏→NOTADB(26) 判损坏→归档→重建成功→legacyError=nil→:188-197 断言平凡通过；
    //    归档失败走 VFSError.databaseError（非 .corrupted），断言同样成立。:188-197 断言仍有效保留。
    // ────────────────────────────────────────────────────────────────
    let legacyDir = root.appendingPathComponent("legacy-vfs")
    try FileManager.default.createDirectory(at: legacyDir, withIntermediateDirectories: true)
    let legacyDB = VFSDatabase(vaultId: "legacy", directory: legacyDir)
    defer { legacyDB.close() }
    try legacyDB.initialize(vaultId: "legacy", basePath: "/legacy")
    legacyDB.close()
    let vfsPath = legacyDir.appendingPathComponent("vfs.db")
    try expect(FileManager.default.fileExists(atPath: vfsPath.path), "legacy vfs.db 应已建立")
    try corruptSQLiteHeader(at: vfsPath)
    var legacyError: Error?
    do {
        try legacyDB.initialize(vaultId: "legacy", basePath: "/legacy")
    } catch {
        legacyError = error
    }
    // 不论 legacy 静默重建成功还是抛历史错误，都不应抛新的 DatabaseError.corrupted
    if let e = legacyError, case DatabaseError.corrupted = e {
        throw RegressionFailure(description: "legacy vfs.db 路径不应抛 DatabaseError.corrupted（DEF-221：DEF-016 后走 VFSError.databaseError，非 .corrupted）：\(e)")
    }

    // ────────────────────────────────────────────────────────────────
    // T-2（DEF-221）：瞬时/IO 错误不归档、不重建（DEF-016 isCorruptionError 分类负路径）
    //    夹具：只读目录（0500）→ SQLite 创建 -wal 失败 → CANTOPEN(14)（非损坏类）
    //    断言：原样上抛错误 + 无 vfs_corrupted_*.db 归档 + 原 db 文件仍在原路径
    // ────────────────────────────────────────────────────────────────
    let t2Dir = root.appendingPathComponent("vfs-transient-cantopen")
    try FileManager.default.createDirectory(at: t2Dir, withIntermediateDirectories: true)
    let t2DB = VFSDatabase(vaultId: "t2", directory: t2Dir)
    defer { t2DB.close() }
    try t2DB.initialize(vaultId: "t2", basePath: "/t2")
    t2DB.close()
    let t2Path = t2Dir.appendingPathComponent("vfs.db")
    try expect(FileManager.default.fileExists(atPath: t2Path.path), "T-2: db 应已建立")
    // 清理首次 initialize 残留的 -wal/-shm（防 SQLite 复用既有 -wal 绕过 CANTOPEN）
    for suffix in ["-wal", "-shm"] {
        let sidecar = t2Path.path + suffix
        if FileManager.default.fileExists(atPath: sidecar) {
            try FileManager.default.removeItem(atPath: sidecar)
        }
    }
    // 只读目录（0500 = r-x）：SQLite open 成功但创建 -wal 失败 → CANTOPEN(14)（非损坏类）
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: t2Dir.path)
    var t2Error: Error?
    do {
        try t2DB.initialize(vaultId: "t2", basePath: "/t2")
    } catch {
        t2Error = error
    }
    // 恢复目录权限以便后续清理
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: t2Dir.path)
    try expect(t2Error != nil, "T-2: CANTOPEN 瞬时错误应原样上抛，不应被吞")
    if let e = t2Error, case DatabaseError.corrupted = e {
        throw RegressionFailure(description: "T-2: 瞬时错误不应归档为 DatabaseError.corrupted：\(e)")
    }
    let t2Entries = (try? FileManager.default.contentsOfDirectory(atPath: t2Dir.path)) ?? []
    let t2Archives = t2Entries.filter { $0.hasPrefix("vfs_corrupted_") }
    try expect(t2Archives.isEmpty, "T-2: 瞬时错误不应产生归档文件，实得：\(t2Archives)")
    try expect(FileManager.default.fileExists(atPath: t2Path.path), "T-2: 原 db 文件应仍在原路径（未归档未重建）")

    // ────────────────────────────────────────────────────────────────
    // T-3（DEF-221）：归档失败保护（DEF-016 fail-closed 正路径）
    //    夹具：损坏 header + 只读目录 → NOTADB(26) 判损坏 → moveItem 失败 → throw VFSError
    //    断言：抛 VFSError.databaseError（非 DatabaseError.corrupted）+ 原 db 保留 + 无归档 + 无重建
    // ────────────────────────────────────────────────────────────────
    let t3Dir = root.appendingPathComponent("vfs-archive-fail")
    try FileManager.default.createDirectory(at: t3Dir, withIntermediateDirectories: true)
    let t3DB = VFSDatabase(vaultId: "t3", directory: t3Dir)
    defer { t3DB.close() }
    try t3DB.initialize(vaultId: "t3", basePath: "/t3")
    t3DB.close()
    let t3Path = t3Dir.appendingPathComponent("vfs.db")
    try expect(FileManager.default.fileExists(atPath: t3Path.path), "T-3: db 应已建立")
    // 注入 header 损坏（NOTADB → isCorruptionError 判损坏 → 进归档分支）
    try corruptSQLiteHeader(at: t3Path)
    // 清理 -wal/-shm（确保 header 损坏先于 -wal 创建被检出）
    for suffix in ["-wal", "-shm"] {
        let sidecar = t3Path.path + suffix
        if FileManager.default.fileExists(atPath: sidecar) {
            try FileManager.default.removeItem(atPath: sidecar)
        }
    }
    // 只读目录使 moveItem 归档失败 → fail-closed（throw VFSError，原 db 保留，禁静默重建）
    try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: t3Dir.path)
    var t3Error: Error?
    do {
        try t3DB.initialize(vaultId: "t3", basePath: "/t3")
    } catch {
        t3Error = error
    }
    // 恢复目录权限以便后续清理
    try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: t3Dir.path)
    try expect(t3Error != nil, "T-3: 归档失败应抛错（fail-closed），不应静默重建")
    if let e = t3Error, case DatabaseError.corrupted = e {
        throw RegressionFailure(description: "T-3: 归档失败不应抛 DatabaseError.corrupted（应走 VFSError.databaseError）：\(e)")
    }
    var t3IsVFSError = false
    if let e = t3Error, case VFSError.databaseError = e {
        t3IsVFSError = true
    }
    try expect(t3IsVFSError, "T-3: 归档失败应抛 VFSError.databaseError，实得：\(String(describing: t3Error))")
    try expect(String(describing: t3Error!).contains("Database archiving failed"),
               "T-3: English canonical diagnostic must explain the archive failure")
    if let vfsError = t3Error as? VFSError, case .databaseError(let detail) = vfsError {
        try expect(SyncDatabaseOpener.localizedRecoveryMessage(detail, language: .chinese).contains("归档失败"),
                   "T-3: Chinese UI must explain archive failure while original DB remains protected")
    } else {
        try expect(false, "T-3: Archive failure must retain its typed error")
    }
    let t3Entries = (try? FileManager.default.contentsOfDirectory(atPath: t3Dir.path)) ?? []
    let t3Archives = t3Entries.filter { $0.hasPrefix("vfs_corrupted_") }
    try expect(t3Archives.isEmpty, "T-3: 归档失败不应产生归档文件，实得：\(t3Archives)")
    try expect(FileManager.default.fileExists(atPath: t3Path.path), "T-3: 原损坏 db 应原样保留于原路径（归档失败 fail-closed）")

    // ────────────────────────────────────────────────────────────────
    // ⑪ 孤立 -wal 清理：主 db 不存在 + 残留 -wal → opener 应删除孤立 -wal 且新库 integrity ok
    //    防旧 WAL 被同名新建空库 recovery 重放造成孤儿事务污染（双入口防护之一：CREATE 前清理）
    // ────────────────────────────────────────────────────────────────
    let orphanDir = root.appendingPathComponent("vault-orphan-wal")
    try FileManager.default.createDirectory(at: orphanDir, withIntermediateDirectories: true)
    let orphanDBURL = orphanDir.appendingPathComponent("sync_v2.db")
    let orphanWal = orphanDBURL.path + "-wal"
    let orphanShm = orphanDBURL.path + "-shm"
    // 确定性构造「主 db 不存在 + 孤立 -wal 含真实事务」场景（与环境 checkpoint 行为解耦）：
    // ① 打开新库，建表 t 并写入数据；
    // ② 保持连接打开期间，把真实 -wal 文件 copyItem 备份到临时路径（连接存活时 -wal 必非空且未被 checkpoint 清空）；
    // ③ close（可能触发 checkpoint 删除原 -wal——这正是要解耦的环境行为）；
    // ④ 删除主 db；
    // ⑤ 把备份 -wal 拷回原 db 路径旁（<db>-wal），此时「孤儿 WAL 含真实事务」成为受控前提。
    let orphanSetup = try SyncDatabaseOpener.openSyncDatabase(at: orphanDBURL)
    // 写入足量数据确保 WAL 页面落盘（多行 + 大文本字段，逼 SQLite 把脏页刷进 -wal）
    try orphanSetup.execute(sql: "CREATE TABLE t(id INTEGER, payload TEXT);")
    let bulkPayload = String(repeating: "x", count: 4096)
    try orphanSetup.execute(sql: "INSERT INTO t VALUES(1, '\(bulkPayload)');")
    // 备份 -wal（连接仍打开，-wal 此时含未 checkpoint 的事务页）
    let walBackup = orphanDir.appendingPathComponent("orphan-wal-backup.bin")
    if FileManager.default.fileExists(atPath: orphanWal) {
        try FileManager.default.copyItem(atPath: orphanWal, toPath: walBackup.path)
    } else {
        // 极端：若 -wal 尚未生成，写入更多数据强制刷页
        for i in 2...50 {
            try orphanSetup.execute(sql: "INSERT INTO t VALUES(\(i), '\(bulkPayload)');")
        }
        try FileManager.default.copyItem(atPath: orphanWal, toPath: walBackup.path)
    }
    // 校验备份非空（确含真实事务页）
    let walBackupSize = (try FileManager.default.attributesOfItem(atPath: walBackup.path))[.size] as? Int64 ?? 0
    try expect(walBackupSize > 0, "备份的孤儿 -wal 应非空（含真实事务页），实得大小：\(walBackupSize)")
    // 关闭连接（可能触发 checkpoint 清空原 -wal —— 此环境行为被备份/还原绕过）
    orphanSetup.close()
    // 删除主 db，制造「主 db 不存在」前提
    try FileManager.default.removeItem(atPath: orphanDBURL.path)
    // 清理 close 后可能残留的原 -wal/-shm（避免与还原的备份冲突）
    if FileManager.default.fileExists(atPath: orphanWal) {
        try FileManager.default.removeItem(atPath: orphanWal)
    }
    if FileManager.default.fileExists(atPath: orphanShm) {
        try FileManager.default.removeItem(atPath: orphanShm)
    }
    // 还原备份的孤儿 -wal 到原路径旁（此时主 db 已不存在，-wal 是真正的孤儿含真实事务）
    try FileManager.default.copyItem(atPath: walBackup.path, toPath: orphanWal)
    try expect(FileManager.default.fileExists(atPath: orphanWal),
               "构造场景：主 db 已删 + 孤立 -wal 已还原（含真实事务）")
    // 调 opener：主 db 不存在 → CREATE 前应清理孤立 sidecar → 新库 integrity ok
    let orphanConn = try SyncDatabaseOpener.openSyncDatabase(at: orphanDBURL)
    defer { orphanConn.close() }
    try expect(orphanConn.isOpen, "孤立 -wal 场景下 opener 应成功创建新库")
    try expect(SyncDatabaseOpener.integrityCheckFirstRow(orphanConn) == "ok",
               "清理孤立 -wal 后新库 integrity_check 应为 ok")
    // 关键断言：孤立 WAL 未被重放进新库（表 t 不应存在——旧事务未复活）。
    // 注：WAL 模式下 open 会重新创建空的 -shm/-wal，故不能断言 sidecar 文件不存在；
    // 防护目标是「孤儿事务不复活」，用表 t 是否存在来验证。
    var hasOrphanTable = false
    do {
        try orphanConn.execute(sql: "SELECT count(*) FROM t;")
        hasOrphanTable = true
    } catch {}
    try expect(!hasOrphanTable, "孤立 WAL 未被重放进新库（表 t 不应存在）")

    // ────────────────────────────────────────────────────────────────
    // ⑫ 归档后 sidecar 不残留：归档损坏 db 时，原路径 -wal/-shm 随迁或删除二者之一
    //    （双入口防护之二：归档时随迁/删除，绝不残留污染后续新建空库）
    // ────────────────────────────────────────────────────────────────
    let sidecarDir = root.appendingPathComponent("vault-sidecar-archive")
    try FileManager.default.createDirectory(at: sidecarDir, withIntermediateDirectories: true)
    let sidecarDBURL = sidecarDir.appendingPathComponent("sync_v2.db")
    let sidecarWal = sidecarDBURL.path + "-wal"
    let sidecarShm = sidecarDBURL.path + "-shm"
    // 建正常 db + 写数据产生 -wal，再注入 header 损坏
    let sidecarSetup = try SyncDatabaseOpener.openSyncDatabase(at: sidecarDBURL)
    try sidecarSetup.execute(sql: "CREATE TABLE t(id INTEGER); INSERT INTO t VALUES(1);")
    // checkpoint 促使 -wal 落到磁盘（非空）
    try? sidecarSetup.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE);")
    sidecarSetup.close()
    try corruptSQLiteHeader(at: sidecarDBURL)
    // 确保归档时至少有一个 sidecar 存在（若无则手动造一个空 -wal 触发随迁路径）
    if !FileManager.default.fileExists(atPath: sidecarWal) && !FileManager.default.fileExists(atPath: sidecarShm) {
        try Data(repeating: 0, count: 32).write(to: URL(fileURLWithPath: sidecarWal))
    }
    // 调 opener → 应归档主 db 并处理 sidecar（随迁或删除）
    var sidecarThrew = false
    do {
        _ = try SyncDatabaseOpener.openSyncDatabase(at: sidecarDBURL)
    } catch DatabaseError.corrupted {
        sidecarThrew = true
    }
    try expect(sidecarThrew, "sidecar 场景归档应抛 .corrupted")
    // 关键断言：原路径 -wal/-shm 不残留（随迁到归档副本旁，或被删除）
    try expect(!FileManager.default.fileExists(atPath: sidecarWal),
               "归档后原路径 -wal 不应残留（随迁或删除）")
    try expect(!FileManager.default.fileExists(atPath: sidecarShm),
               "归档后原路径 -shm 不应残留（随迁或删除）")

    print("✅ Sync database corruption regressions: \(checks) checks passed")
}

// MARK: - Helpers

/// 覆写 SQLite 文件 header 前 16 字节（"SQLite format 3\0"）为全 0，模拟 db 损坏。
private func corruptSQLiteHeader(at url: URL) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    handle.write(Data(repeating: 0, count: 16))
    try? handle.synchronize()
    try? handle.close()
}
