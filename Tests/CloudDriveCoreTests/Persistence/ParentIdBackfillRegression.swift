//
//  ParentIdBackfillRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-177「独立·parent_id 自愈缺口」回归。
//  缺陷：SyncEnumerationWriter 变化检测集（etag/size/remote_modified_at/name/remote_path）不含 parent_id →
//        orphan 行（父行缺失绑 NULL）在父行到达后再枚举，因「无变化零写入」永不回填 parent_id。
//  修法：变化检测集加入 parent_id（existing.parentId != resolvedParentId → 'updated' UPDATE 回填）。
//        FK 约束（ON DELETE RESTRICT + PRAGMA foreign_keys=ON）致 orphan 必须绑 NULL（不可存预期父 id），
//        故回填发生在子行再枚举时（父行已存在 → resolveParentId 返回真实值），非父行入库时。
//  套件不注册（DEF-177 独立交付；如需接入回归由 chief 在 main.swift 两处注册块补 runParentIdBackfillRegressionTests()）。
//  夹具纪律（教训 #60/#62）：独立临时 sync_v2.db + 用例专属 vaultId/objectId 键空间隔离。
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSync

private struct ParentIdBackfillFailure: Error, CustomStringConvertible {
    let description: String
}

/// DEF-177 parent_id 自愈缺口回归入口（不注册，独立运行）。
public func runParentIdBackfillRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw ParentIdBackfillFailure(description: description) }
        checks += 1
    }

    // ═══════════════════════════════════════════════════════════════════
    // 夹具：独立临时 sync_v2.db（教训 #60/#62 键空间隔离，零串扰既有套件）
    // ═══════════════════════════════════════════════════════════════════
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-d177-backfill-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let dbURL = root.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    // 用例专属 vaultId（隔离 sync_items PK(vault_id,object_id) 键空间）
    let vaultId = "d177-vault-\(UUID().uuidString.prefix(8))"
    let writer = SyncEnumerationWriter(syncDatabase: connection, vaultId: vaultId)

    // ── 行查询助手 ──────────────────────────────────────────────────────
    func fetchParentId(objectId: String) throws -> String? {
        let stmt = try SQLiteStatement(db: handle,
            sql: "SELECT parent_id FROM sync_items WHERE vault_id=? AND object_id=? LIMIT 1;")
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        guard stmt.step() == SQLITE_ROW else { return nil }  // 行不存在亦返 nil（存在性另由 rowExists 判定）
        return stmt.columnOptionalText(at: 0)
    }
    func rowExists(objectId: String) throws -> Bool {
        let stmt = try SQLiteStatement(db: handle,
            sql: "SELECT 1 FROM sync_items WHERE vault_id=? AND object_id=? LIMIT 1;")
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        return stmt.step() == SQLITE_ROW
    }
    func changeLogCount(objectId: String) throws -> Int {
        let stmt = try SQLiteStatement(db: handle,
            sql: "SELECT COUNT(*) FROM sync_change_log WHERE vault_id=? AND object_id=?;")
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        guard stmt.step() == SQLITE_ROW else { return 0 }
        return Int(stmt.columnInt64(at: 0))
    }

    // ═══════════════════════════════════════════════════════════════════
    // DEF-177 主场景：orphan parent_id 自愈
    //   步骤 1：子行先于父行枚举（out-of-order）→ 父行不存在 → parent_id 绑 NULL（orphan）
    //   步骤 2：父行枚举到达并入库
    //   步骤 2.5：父行到达但子行未再枚举 → parent_id 仍 NULL（回填时机=子行再枚举，非父行入库）
    //   步骤 3：子行再次枚举（父行已存在）→ 变化检测集含 parent_id → UPDATE 回填
    // ═══════════════════════════════════════════════════════════════════
    let parentId = "dir_d177_parent_cipher"
    let orphanId = "file_d177_orphan_cipher"
    let orphanEtag = "\"bp-d177-64-1700000010\""
    let orphanItem = VirtualFileItem(
        id: orphanId, name: "孤儿文件.txt", isDirectory: false, size: 64,
        modifiedAt: Date(timeIntervalSince1970: 1700000010), parentId: parentId,
        syncStatus: .synced, remotePath: "/d/AA/file_d177_orphan_cipher",
        etag: orphanEtag)

    // 步骤 1：先插 orphan（parent NULL）——父行缺失 → resolveParentId 绑 NULL + warning
    try writer.upsertEnumeratedItems([orphanItem])
    try expect(try rowExists(objectId: orphanId), "DEF-177-S1a orphan 行已落库")
    try expect(try fetchParentId(objectId: orphanId) == nil,
        "DEF-177-S1b orphan parent_id 绑 NULL（父行未到，FK 安全归一）")
    try expect(try changeLogCount(objectId: orphanId) == 1,
        "DEF-177-S1c orphan 首次落库 → change_log 'added' 恰 1 条")

    // 步骤 2：父行枚举到达——插入父目录行（parentId=ROOT 哨兵 → NULL）
    let parentItem = VirtualFileItem(
        id: parentId, name: "父目录", isDirectory: true, size: 0,
        modifiedAt: Date(timeIntervalSince1970: 1700000011), parentId: "ROOT",
        syncStatus: .synced, remotePath: "/d/AA/dir_d177_parent_cipher",
        etag: nil)
    try writer.upsertEnumeratedItems([parentItem])
    try expect(try rowExists(objectId: parentId), "DEF-177-S2a 父行已入库")
    try expect(try fetchParentId(objectId: parentId) == nil,
        "DEF-177-S2b 父行 parent_id=NULL（ROOT 哨兵归一）")

    // 步骤 2.5：父行到达后、子行未再枚举——orphan 仍 NULL（回填发生在子行再枚举时）
    try expect(try fetchParentId(objectId: orphanId) == nil,
        "DEF-177-S2.5 父行到达但子行未再枚举 → orphan parent_id 仍 NULL（回填时机=子行再枚举，非父行入库）")

    // 步骤 3：子行再次枚举（同 etag/size/name/path，仅 parent_id NULL→真实值）
    //   修法前：变化检测集不含 parent_id + 其余字段无变化 → changed=false → 零写入 → 永不回填（缺陷）
    //   修法后：existing.parentId(nil) != resolvedParentId(parentId) → changed=true → UPDATE 回填
    try writer.upsertEnumeratedItems([orphanItem])
    try expect(try fetchParentId(objectId: orphanId) == parentId,
        "DEF-177-S3a orphan parent_id 已回填为真实父 id（变化检测集含 parent_id）")
    try expect(try changeLogCount(objectId: orphanId) == 2,
        "DEF-177-S3b parent_id 回填 → change_log 追加 'updated'（共 2 条：added + updated）")

    // ═══════════════════════════════════════════════════════════════════
    // DEF-177 反向锚 1：父行仍缺失时再枚举 orphan → 不回填（仍 NULL，无虚假 UPDATE）
    //   证明 parent_id 进入变化检测集不会对「父行真正缺失」场景产生误回填
    // ═══════════════════════════════════════════════════════════════════
    let missingParentId = "dir_d177_missing_never_arrives"
    let orphan2Id = "file_d177_orphan2_cipher"
    let orphan2Item = VirtualFileItem(
        id: orphan2Id, name: "永孤儿.txt", isDirectory: false, size: 32,
        modifiedAt: Date(timeIntervalSince1970: 1700000020), parentId: missingParentId,
        syncStatus: .synced, remotePath: "/d/AA/file_d177_orphan2_cipher",
        etag: "\"bp-d177-32-1700000020\"")
    try writer.upsertEnumeratedItems([orphan2Item])  // 首次：父缺失 → NULL
    try expect(try fetchParentId(objectId: orphan2Id) == nil, "DEF-177-R1a 永孤儿首次 parent_id=NULL")
    try writer.upsertEnumeratedItems([orphan2Item])  // 再枚举：父仍缺失 → resolveParentId 仍 nil → 不回填
    try expect(try fetchParentId(objectId: orphan2Id) == nil,
        "DEF-177-R1b 父行仍缺失时再枚举 → parent_id 仍 NULL（无虚假回填）")

    // ═══════════════════════════════════════════════════════════════════
    // DEF-177 反向锚 2：已回填的行再枚举（父行稳定存在）→ 幂等零写入（parent_id 不再变化）
    //   证明 parent_id 进入变化检测集不破坏既有幂等语义（T-3/T-8 同型）
    // ═══════════════════════════════════════════════════════════════════
    let logBeforeReenum = try changeLogCount(objectId: orphanId)  // == 2
    try writer.upsertEnumeratedItems([orphanItem])  // 三次枚举：父稳定存在，全字段无变化
    try expect(try fetchParentId(objectId: orphanId) == parentId,
        "DEF-177-R2a 已回填行再枚举 → parent_id 保持真实父 id（不回退）")
    try expect(try changeLogCount(objectId: orphanId) == logBeforeReenum,
        "DEF-177-R2b 已回填行无变化再枚举 → change_log 零新增（幂等，仍 \(logBeforeReenum) 条）")

    print("✅ DEF-177 ParentIdBackfill regression: \(checks) checks")
}
