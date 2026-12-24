//
//  EnumerationSyncItemsRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-C.2.1.3「本地缓存索引与元数据落库」回归。
//  覆盖分析报告 §7 T-1~T-10（可二元判定；runner=CloudDriveTestsRunner）：
//    T-1   字段完整性正向（生产真实参数形态，教训 #62）：15 字段逐列断言
//    T-2   目录行形态（is_directory=1 → sync_status='synced'、size=0，AD-69③）
//    T-3   幂等重枚举（同键不重复行 count=1；etag 变化 UPDATE 生效；sync_status 不回退）
//    T-4   dirty 保护（预置 localCommitted 行 → 枚举同键不覆盖 sync_status/current_generation/etag）
//    T-5   父行缺失（orphan→NULL + warning；ROOT/"/"/"" 哨兵归一 NULL）
//    T-6   shared singleton（syncDatabase=nil）调用不抛错（偏差②口径=「调用不抛错」，AD-34 降级先例）
//    T-7   同列双语义正向（WebDAV 真 ETag 原样透传，后端无关）
//    T-8   change_log（added/updated/no-change + revision 单调）
//    T-9   既有 4 套 bp- 锁定套件文件存在（零删除回归标记；运行时零漂移由 test.sh §3 证）
//    T-10  注释文档化静态断言（SyncDatabaseSchema.swift 含 storageType+合成 关键词，AD-69②）
//  夹具纪律（教训 #60/#62）：独立临时 sync_v2.db + 用例专属 vaultId/objectId 键空间隔离 + VirtualFileItem 真实字段集。
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSync

private struct EnumerationSyncItemsFailure: Error, CustomStringConvertible {
    let description: String
}

/// REQ001-C.2.1.3 枚举落库回归入口（由 main.swift 两处注册块调用）。
public func runEnumerationSyncItemsRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw EnumerationSyncItemsFailure(description: description) }
        checks += 1
    }

    // ═══════════════════════════════════════════════════════════════════
    // 夹具：独立临时 sync_v2.db（教训 #60/#62 键空间隔离，零串扰既有套件）
    // ═══════════════════════════════════════════════════════════════════
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-c213-enum-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let dbURL = root.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    // 用例专属 vaultId（隔离 sync_items PK(vault_id,object_id) 键空间）
    let vaultId = "c213-vault-\(UUID().uuidString.prefix(8))"
    let writer = SyncEnumerationWriter(syncDatabase: connection, vaultId: vaultId)

    // ── 行查询助手：读回 sync_items 全 15 列（逐列断言基准，零转换）──────────
    struct EnumeratedRow {
        let vaultId: String; let objectId: String; let parentId: String?
        let name: String; let isDirectory: Bool; let size: Int64
        let etag: String?; let remotePath: String; let localModifiedAt: Double
        let remoteModifiedAt: Double?; let syncStatus: String; let pinPolicy: String
        let currentGeneration: String?; let createdAt: Double; let updatedAt: Double
    }
    func fetchRow(objectId: String) throws -> EnumeratedRow? {
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT vault_id, object_id, parent_id, name, is_directory, size, etag, remote_path,
                   local_modified_at, remote_modified_at, sync_status, pin_policy,
                   current_generation, created_at, updated_at
            FROM sync_items WHERE vault_id=? AND object_id=? LIMIT 1;
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        guard stmt.step() == SQLITE_ROW else { return nil }
        return EnumeratedRow(
            vaultId: stmt.columnText(at: 0), objectId: stmt.columnText(at: 1),
            parentId: stmt.columnOptionalText(at: 2), name: stmt.columnText(at: 3),
            isDirectory: stmt.columnBool(at: 4), size: stmt.columnInt64(at: 5),
            etag: stmt.columnOptionalText(at: 6), remotePath: stmt.columnText(at: 7),
            localModifiedAt: stmt.columnDouble(at: 8), remoteModifiedAt: stmt.columnOptionalDouble(at: 9),
            syncStatus: stmt.columnText(at: 10), pinPolicy: stmt.columnText(at: 11),
            currentGeneration: stmt.columnOptionalText(at: 12),
            createdAt: stmt.columnDouble(at: 13), updatedAt: stmt.columnDouble(at: 14))
    }
    func rowCount(objectId: String) throws -> Int {
        let stmt = try SQLiteStatement(db: handle,
            sql: "SELECT COUNT(*) FROM sync_items WHERE vault_id=? AND object_id=?;")
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        guard stmt.step() == SQLITE_ROW else { return 0 }
        return Int(stmt.columnInt64(at: 0))
    }
    func changeLogEntries(objectId: String) throws -> [(type: String, revision: Int64)] {
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT change_type, revision FROM sync_change_log
            WHERE vault_id=? AND object_id=? ORDER BY revision ASC;
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        var out: [(String, Int64)] = []
        while stmt.step() == SQLITE_ROW {
            out.append((stmt.columnText(at: 0), stmt.columnInt64(at: 1)))
        }
        return out.map { (type: $0.0, revision: $0.1) }
    }
    // 原始行预置助手（T-4 dirty 行种子，绕过 writer 直接 INSERT 指定 sync_status）
    func seedRawRow(objectId: String, parentId: String?, name: String, isDirectory: Bool,
                    size: Int64, etag: String?, remotePath: String, syncStatus: String,
                    currentGeneration: String?, remoteModifiedAt: Double, now: Double) throws {
        let stmt = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_items(
                vault_id, object_id, parent_id, name, is_directory, size, etag, remote_path,
                local_modified_at, remote_modified_at, sync_status, pin_policy,
                current_generation, created_at, updated_at)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        stmt.bindOptionalText(parentId, at: 3)
        stmt.bindText(name, at: 4)
        stmt.bindBool(isDirectory, at: 5)
        stmt.bindInt64(size, at: 6)
        stmt.bindOptionalText(etag, at: 7)
        stmt.bindText(remotePath, at: 8)
        stmt.bindDouble(now, at: 9)
        stmt.bindDouble(remoteModifiedAt, at: 10)
        stmt.bindText(syncStatus, at: 11)
        stmt.bindText("automatic", at: 12)
        if let cg = currentGeneration { stmt.bindText(cg, at: 13) } else { stmt.bindNull(at: 13) }
        stmt.bindDouble(now, at: 14)
        stmt.bindDouble(now, at: 15)
        guard stmt.step() == SQLITE_DONE else {
            throw EnumerationSyncItemsFailure(description: "seedRawRow step 未返回 DONE（objectId=\(objectId)）")
        }
    }

    // ═══════════════════════════════════════════════════════════════════
    // T-1：字段完整性正向（生产真实参数形态）—— Baidu 加密 vault 枚举 1 文件
    //   etag=合成串 "bp-10001-128-1700000000"（带引号，密文 size 分量=128，AD-69①②）
    //   sync_items.size=明文尺寸 256（与 etag 内密文分量语义不同，AD-69② 双语义示范）
    // ═══════════════════════════════════════════════════════════════════
    let t1Id = "file_c213ct1_cipherABC"
    let t1Item = VirtualFileItem(
        id: t1Id, name: "季度报告.txt", isDirectory: false, size: 256,
        modifiedAt: Date(timeIntervalSince1970: 1700000000), parentId: "ROOT",
        syncStatus: .synced, localPath: nil,
        remotePath: "/d/AA/BB/file_c213ct1_cipherABC",
        etag: "\"bp-10001-128-1700000000\"")
    try writer.upsertEnumeratedItems([t1Item])

    let t1 = try fetchRow(objectId: t1Id)
    try expect(t1 != nil, "T-1a upsert 后行应存在（objectId=\(t1Id)）")
    try expect(t1?.vaultId == vaultId, "T-1b vault_id 应为用例专属值")
    try expect(t1?.objectId == t1Id, "T-1c object_id 原样落库")
    try expect(t1?.parentId == nil, "T-1d parent_id：ROOT 哨兵归一 NULL")
    try expect(t1?.name == "季度报告.txt", "T-1e name 明文落库")
    try expect(t1?.isDirectory == false, "T-1f is_directory=false")
    try expect(t1?.size == 256, "T-1g size=明文尺寸 256（≠ etag 内密文 128，AD-69② 双语义）")
    try expect(t1?.etag == "\"bp-10001-128-1700000000\"", "T-1h etag 合成串原样透传（带引号，AD-69①）")
    try expect(t1?.remotePath == "/d/AA/BB/file_c213ct1_cipherABC", "T-1i remote_path 密文路径原样")
    try expect(t1?.syncStatus == "cloudOnly", "T-1j 文件 sync_status='cloudOnly'（AD-69③）")
    try expect(t1?.pinPolicy == "automatic", "T-1k pin_policy='automatic'")
    try expect(t1?.currentGeneration == nil, "T-1l current_generation IS NULL（枚举无代次）")
    try expect(t1?.remoteModifiedAt == 1700000000, "T-1m remote_modified_at=server_mtime")
    try expect((t1?.localModifiedAt ?? 0) > 0 && (t1?.createdAt ?? 0) > 0 && (t1?.updatedAt ?? 0) > 0,
               "T-1n local_modified_at/created_at/updated_at 均 > 0")

    // ═══════════════════════════════════════════════════════════════════
    // T-2：目录行形态 —— is_directory=1 → sync_status='synced'、size=0（AD-69③ / §8 R-3）
    // ═══════════════════════════════════════════════════════════════════
    let t2Id = "dir_c213ct2_cipherDEF"
    let t2Item = VirtualFileItem(
        id: t2Id, name: "子目录", isDirectory: true, size: 0,
        modifiedAt: Date(timeIntervalSince1970: 1700000001), parentId: "ROOT",
        syncStatus: .synced, remotePath: "/d/AA/dir_c213ct2_cipherDEF",
        etag: nil)
    try writer.upsertEnumeratedItems([t2Item])
    let t2 = try fetchRow(objectId: t2Id)
    try expect(t2?.isDirectory == true, "T-2a is_directory=1")
    try expect(t2?.syncStatus == "synced", "T-2b 目录 sync_status='synced'（AD-69③，无 payload 可下载）")
    try expect(t2?.size == 0, "T-2c 目录 size=0（§8 R-3 锁定）")
    try expect(t2?.currentGeneration == nil, "T-2d 目录 current_generation IS NULL")

    // ═══════════════════════════════════════════════════════════════════
    // T-3：幂等重枚举 —— 同键不重复行；etag 变化 UPDATE 生效；sync_status 不回退
    // ═══════════════════════════════════════════════════════════════════
    let t3Id = "file_c213ct3_cipherGHI"
    let t3v1 = VirtualFileItem(
        id: t3Id, name: "幂等.txt", isDirectory: false, size: 100,
        modifiedAt: Date(timeIntervalSince1970: 1700000002), parentId: "ROOT",
        syncStatus: .synced, remotePath: "/d/AA/file_c213ct3_cipherGHI",
        etag: "\"bp-30001-100-1700000002\"")
    try writer.upsertEnumeratedItems([t3v1])
    // 二次同键同 etag → 幂等无写入（count 不增）
    try writer.upsertEnumeratedItems([t3v1])
    try expect(try rowCount(objectId: t3Id) == 1, "T-3a 二次同 etag upsert 后行数仍=1（幂等）")
    // etag 变化 → UPDATE 生效，sync_status 不回退（仍 cloudOnly）
    let t3v2 = VirtualFileItem(
        id: t3Id, name: "幂等.txt", isDirectory: false, size: 100,
        modifiedAt: Date(timeIntervalSince1970: 1700000003), parentId: "ROOT",
        syncStatus: .synced, remotePath: "/d/AA/file_c213ct3_cipherGHI",
        etag: "\"bp-30001-100-1700000003\"")
    try writer.upsertEnumeratedItems([t3v2])
    let t3 = try fetchRow(objectId: t3Id)
    try expect(try rowCount(objectId: t3Id) == 1, "T-3b etag 变化后行数仍=1（UPDATE 非新增）")
    try expect(t3?.etag == "\"bp-30001-100-1700000003\"", "T-3c etag 已 UPDATE 为新值")
    try expect(t3?.syncStatus == "cloudOnly", "T-3d sync_status 未被回退（仍 cloudOnly）")

    // ═══════════════════════════════════════════════════════════════════
    // T-4：dirty 保护 —— 预置 localCommitted 行（含 current_generation）→ 枚举同键不覆盖
    // ═══════════════════════════════════════════════════════════════════
    let t4Id = "file_c213ct4_dirtyJKL"
    let seedNow = Date().timeIntervalSince1970
    try seedRawRow(objectId: t4Id, parentId: nil, name: "未同步文档.txt", isDirectory: false,
                   size: 512, etag: "\"local-old-etag\"", remotePath: "/d/AA/file_c213ct4_dirtyJKL",
                   syncStatus: "localCommitted", currentGeneration: "gen-c213-4", remoteModifiedAt: 1700000004, now: seedNow)
    let t4Enum = VirtualFileItem(
        id: t4Id, name: "未同步文档.txt", isDirectory: false, size: 999,
        modifiedAt: Date(timeIntervalSince1970: 1700000005), parentId: "ROOT",
        syncStatus: .synced, remotePath: "/d/AA/file_c213ct4_dirtyJKL",
        etag: "\"bp-40001-999-1700000005\"")
    try writer.upsertEnumeratedItems([t4Enum])
    let t4 = try fetchRow(objectId: t4Id)
    try expect(t4?.syncStatus == "localCommitted", "T-4a dirty 行 sync_status 保持 localCommitted（不回退）")
    try expect(t4?.currentGeneration == "gen-c213-4", "T-4b current_generation 保持原值（不被枚举清空）")
    try expect(t4?.etag == "\"local-old-etag\"", "T-4c etag 保持原值（不被枚举覆盖）")
    try expect(t4?.size == 512, "T-4d size 保持原值（dirty 行整体跳过）")

    // ═══════════════════════════════════════════════════════════════════
    // T-5：父行缺失 —— orphan parentId → NULL（父行不存在）；ROOT/"/"/"" 哨兵归一 NULL
    // ═══════════════════════════════════════════════════════════════════
    let t5OrphanId = "file_c213ct5_orphanMNO"
    let t5Orphan = VirtualFileItem(
        id: t5OrphanId, name: "孤儿.txt", isDirectory: false, size: 10,
        modifiedAt: Date(timeIntervalSince1970: 1700000006), parentId: "dir_orphan_c213",
        syncStatus: .synced, remotePath: "/d/AA/file_c213ct5_orphanMNO", etag: "\"bp-50001-10-1700000006\"")
    try writer.upsertEnumeratedItems([t5Orphan])
    try expect(try fetchRow(objectId: t5OrphanId)?.parentId == nil,
               "T-5a orphan parentId（父行不存在）→ parent_id 绑 NULL（resolveParentId 语义）")
    // 哨兵归一：ROOT / "/" / "" 三态均绑 NULL
    let now5 = Date().timeIntervalSince1970
    // ROOT 哨兵
    try writer.upsertEnumeratedItems([VirtualFileItem(
        id: "file_c213ct5_root", name: "哨兵_file_c213ct5_root", isDirectory: false, size: 1,
        modifiedAt: Date(timeIntervalSince1970: now5), parentId: "ROOT",
        syncStatus: .synced, remotePath: "/d/AA/file_c213ct5_root", etag: "\"bp-file_c213ct5_root-1-\(Int(now5))\"")])
    try expect(try fetchRow(objectId: "file_c213ct5_root")?.parentId == nil,
               "T-5b 哨兵归一：parentId='ROOT' → parent_id IS NULL")
    // "/" 哨兵
    try writer.upsertEnumeratedItems([VirtualFileItem(
        id: "file_c213ct5_slash", name: "哨兵_file_c213ct5_slash", isDirectory: false, size: 1,
        modifiedAt: Date(timeIntervalSince1970: now5), parentId: "/",
        syncStatus: .synced, remotePath: "/d/AA/file_c213ct5_slash", etag: "\"bp-file_c213ct5_slash-1-\(Int(now5))\"")])
    try expect(try fetchRow(objectId: "file_c213ct5_slash")?.parentId == nil,
               "T-5b 哨兵归一：parentId='/' → parent_id IS NULL")
    // "" 哨兵
    try writer.upsertEnumeratedItems([VirtualFileItem(
        id: "file_c213ct5_empty", name: "哨兵_file_c213ct5_empty", isDirectory: false, size: 1,
        modifiedAt: Date(timeIntervalSince1970: now5), parentId: "",
        syncStatus: .synced, remotePath: "/d/AA/file_c213ct5_empty", etag: "\"bp-file_c213ct5_empty-1-\(Int(now5))\"")])
    try expect(try fetchRow(objectId: "file_c213ct5_empty")?.parentId == nil,
               "T-5b 哨兵归一：parentId='' → parent_id IS NULL")

    // ═══════════════════════════════════════════════════════════════════
    // T-6：shared singleton（syncDatabase=nil）调用不抛错
    //   偏差②口径=「shared singleton 调用不抛错」（spec 原文「返回 nil」按 Void 门面调整为「不抛错」）
    //   先例：SyncCommitPipelineRegression.swift:197-289（SyncService.shared.syncDatabase==nil + commitGeneration 不抛错）
    // ═══════════════════════════════════════════════════════════════════
    try expect(SyncService.shared.syncDatabase == nil,
               "T-6a SyncService.shared.syncDatabase==nil（未配置 vault，guard 早返前置条件）")
    // 调用不抛错即通过（guard let db/vaultId else { return }，AD-34 降级先例）
    try SyncService.shared.recordEnumeratedItems([t1Item])
    try expect(true, "T-6b SyncService.shared.recordEnumeratedItems 调用未抛错（guard 早返，不写库）")
    // SyncManager.shared 委托链同口径
    try SyncManager.shared.recordEnumeratedItems([t1Item])
    try expect(true, "T-6c SyncManager.shared.recordEnumeratedItems 委托链未抛错")

    // ═══════════════════════════════════════════════════════════════════
    // T-7：同列双语义正向 —— WebDAV 真 ETag 原样透传（透传逻辑后端无关）
    // ═══════════════════════════════════════════════════════════════════
    let t7Id = "file_c213ct7_webdavPQR"
    let t7Item = VirtualFileItem(
        id: t7Id, name: "webdav文档.txt", isDirectory: false, size: 2048,
        modifiedAt: Date(timeIntervalSince1970: 1700000007), parentId: "ROOT",
        syncStatus: .synced, remotePath: "/webdav/file_c213ct7_webdavPQR",
        etag: "\"webdav-real-etag\"")
    try writer.upsertEnumeratedItems([t7Item])
    try expect(try fetchRow(objectId: t7Id)?.etag == "\"webdav-real-etag\"",
               "T-7 WebDAV 真 ETag 原样透传（带引号，后端无关，AD-69①）")

    // ═══════════════════════════════════════════════════════════════════
    // T-8：change_log —— added/updated/no-change + revision 单调
    // ═══════════════════════════════════════════════════════════════════
    let t8Id = "file_c213ct8_logSTU"
    let t8v1 = VirtualFileItem(
        id: t8Id, name: "日志.txt", isDirectory: false, size: 50,
        modifiedAt: Date(timeIntervalSince1970: 1700000008), parentId: "ROOT",
        syncStatus: .synced, remotePath: "/d/AA/file_c213ct8_logSTU",
        etag: "\"bp-80001-50-1700000008\"")
    try writer.upsertEnumeratedItems([t8v1])
    let log1 = try changeLogEntries(objectId: t8Id)
    try expect(log1.count == 1 && log1.first?.type == "added",
               "T-8a 新增行 → change_log 'added' 恰 1 条")
    // etag 变化 → 'updated'
    let t8v2 = VirtualFileItem(
        id: t8Id, name: "日志.txt", isDirectory: false, size: 50,
        modifiedAt: Date(timeIntervalSince1970: 1700000009), parentId: "ROOT",
        syncStatus: .synced, remotePath: "/d/AA/file_c213ct8_logSTU",
        etag: "\"bp-80001-50-1700000009\"")
    try writer.upsertEnumeratedItems([t8v2])
    let log2 = try changeLogEntries(objectId: t8Id)
    try expect(log2.count == 2 && log2.last?.type == "updated",
               "T-8b etag 变化 → change_log 追加 'updated'（共 2 条）")
    try expect(log2[0].revision < log2[1].revision,
               "T-8c revision 单调递增（added < updated）")
    // 无变化 → 零新增行
    try writer.upsertEnumeratedItems([t8v2])
    let log3 = try changeLogEntries(objectId: t8Id)
    try expect(log3.count == 2,
               "T-8d 无变化重枚举 → change_log 零新增（幂等，仍 2 条）")

    // ═══════════════════════════════════════════════════════════════════
    // T-9：既有 4 套 bp- 锁定套件文件存在（零删除回归标记）
    //   运行时零漂移由 test.sh 三相等式 + 逐套件列数证（impl-notes §3）；此处静态守门=文件存在。
    // ═══════════════════════════════════════════════════════════════════
    let repoRoot = URL(fileURLWithPath: #file).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let suiteDir = repoRoot.appendingPathComponent("Tests/CloudDriveCoreTests")
    let lockedSuites = ["BaiduPan/BaiduPanRegression.swift", "VFS/ModifyPipelineRegression.swift",
                        "BaiduPan/BaiduPanMoveRenameRegression.swift", "BaiduPan/BaiduPanCopyRegression.swift"]
    var allPresent = true
    for name in lockedSuites {
        if !FileManager.default.fileExists(atPath: suiteDir.appendingPathComponent(name).path) {
            allPresent = false
        }
    }
    try expect(allPresent,
               "T-9 4 套 bp- 锁定套件文件均存在（BaiduPanRegression/ModifyPipeline/MoveRename/Copy，零删除回归）")

    // ═══════════════════════════════════════════════════════════════════
    // T-10：注释文档化静态断言 —— SyncDatabaseSchema.swift 含 storageType+合成 关键词（AD-69②）
    //   先例：ModifyPipelineRegression.swift:292-295（源码 contains 断言）
    // ═══════════════════════════════════════════════════════════════════
    let schemaSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDrivePersistence/Database/Sync/SyncDatabaseSchema.swift"), encoding: .utf8)
    try expect(schemaSrc.contains("storageType") && schemaSrc.contains("合成"),
               "T-10a SyncDatabaseSchema.swift 含 'storageType'+'合成' 注释关键词（同列双语义文档化，AD-69②）")
    try expect(schemaSrc.contains("密文 blob 尺寸") && schemaSrc.contains("AD-69"),
               "T-10b SyncDatabaseSchema.swift 含密文尺寸声明+AD-69 锚（etag 透传禁重建声明）")

    print("✅ C.2.1.3 EnumerationSyncItems regression: \(checks) checks")
}
