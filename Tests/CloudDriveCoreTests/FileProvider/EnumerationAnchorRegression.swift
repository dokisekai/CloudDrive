//
//  EnumerationAnchorRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-C.2.1.4「枚举 anchor 生成与变更对齐」回归。
//  覆盖分析报告 §7 T-1~T-13（全二元判定；runner=CloudDriveTestsRunner）：
//    T-1   anchor 往返（feed.currentRevision→makeAnchorData→parseAnchor 还原相等；v2:<MAX> 格式）
//    T-2   谓词空洞免疫（revision 空洞 {r1,r2,r5}：from r2→仅交付 r5 对象，newAnchor=r5）
//    T-3   单读事务一致性（newAnchor==vaultMax≥全部交付行 revision；无行命中保持 r 不倒退）
//    T-4   多行折叠（同 object_id added a<updated b→交付恰一次取 rev b 语义）
//    T-5   删除身份不可消歧（任意原始 deleted→deletionIdentityUnavailable；旧 anchor 重试持续失效，MAX 恢复）
//    T-6   容器归属与整批原子性（普通 updated 保持 parent 过滤；任意 deleted 在过滤/部分交付前失效）
//    T-7   v1 失效（v1:7/垃圾字节/畸形/负数→parseAnchor nil；SyncService 抛 invalidAnchor）
//    T-8   空表起源（空表 anchor=v2:0；写入 1 行后 from v2:0→交付）
//    T-9   重启连续性（db 关闭重开后 currentRevision 值不变，不依赖 state.json）
//    T-10  词表 fail-closed（未知 change_type 跳过，其他行正常交付；日志仅 object_id/type 零机密）
//    T-11  unconfigured vault（db 不可达→currentChangeLogRevision=nil 禁伪造；changeLogChanges 抛 vaultUnconfigured）
//    T-12  静态 grep 锚（Enumerator 行段含 changeLogChanges+syncAnchorExpired、不含 state.changes(container:；
//          StateStore 含 anchorV2+makeAnchorData、不含 currentAnchor 死代码）
//    T-13  三相等式守门（main.swift 双注册恰 2 处；邻套件文件零删除回归标记）
//    T-14  added/updated 缺失 sync_items 行→syncItemMissing，不得跳过并推进 anchor
//    T-15  SQLite step 非 ROW/DONE→错误；currentRevision/批次 MAX 非 ROW 不得伪造 0
//  夹具纪律（教训 #60/#62）：tmpRoot UUID 独立临时 sync_v2.db + defer 清理 + 每 T 组用例专属
//  vaultId（c214_t<n>_ 前缀键空间隔离）+ parentId "ROOT" 哨兵与加密 dirId 各至少一例禁全 nil。
//  FK 注记：ensure() 事务外 PRAGMA foreign_keys=ON——sync_items 子行预置前须先插父行。
//  revision 注记：sync_change_log PK AUTOINCREMENT 为表全局单调（非 per-vault）——断言以捕获值为准。
//

import Foundation
import SQLite3
import CloudDrivePersistence
import CloudDriveSync

private struct EnumerationAnchorFailure: Error, CustomStringConvertible {
    let description: String
}

/// REQ001-C.2.1.4 枚举 anchor feed 回归入口（由 main.swift 两处注册块调用）。
public func runEnumerationAnchorRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw EnumerationAnchorFailure(description: description) }
        checks += 1
    }

    // ═══════════════════════════════════════════════════════════════════
    // 夹具：独立临时 sync_v2.db（教训 #60/#62 键空间隔离，零串扰既有套件）
    // ═══════════════════════════════════════════════════════════════════
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-c214-anchor-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let dbURL = root.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    // ── 夹具助手：sync_items 15 列直接 INSERT（FK ON→父行须先插；parentId=nil 绑 NULL）──
    func seedSyncItem(vaultId: String, objectId: String, parentId: String?, name: String,
                      isDirectory: Bool, syncStatus: String, etag: String? = nil) throws {
        let now = Date().timeIntervalSince1970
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
        stmt.bindInt64(0, at: 6)
        stmt.bindOptionalText(etag, at: 7)
        stmt.bindText("/d/c214/\(objectId)", at: 8)
        stmt.bindDouble(now, at: 9)
        stmt.bindDouble(now, at: 10)
        stmt.bindText(syncStatus, at: 11)
        stmt.bindText("automatic", at: 12)
        stmt.bindNull(at: 13)
        stmt.bindDouble(now, at: 14)
        stmt.bindDouble(now, at: 15)
        guard stmt.step() == SQLITE_DONE else {
            throw EnumerationAnchorFailure(description: "seedSyncItem step 未返回 DONE（objectId=\(objectId)）")
        }
    }

    // ── 夹具助手：change_log 直接 INSERT 返回捕获 revision（表全局 AUTOINCREMENT）──
    func seedChangeLog(vaultId: String, objectId: String, changeType: String,
                       oldParentId: String? = nil, eventId: String? = nil) throws -> Int64 {
        let stmt = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at, old_parent_id, event_id)
            VALUES (?,?,?,?,?,?);
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        stmt.bindText(changeType, at: 3)
        stmt.bindDouble(Date().timeIntervalSince1970, at: 4)
        stmt.bindOptionalText(oldParentId, at: 5)
        stmt.bindOptionalText(eventId, at: 6)
        guard stmt.step() == SQLITE_DONE else {
            throw EnumerationAnchorFailure(description: "seedChangeLog step 未返回 DONE（objectId=\(objectId)）")
        }
        return sqlite3_last_insert_rowid(handle)
    }

    func deleteChangeLogRow(vaultId: String, revision: Int64) throws {
        let stmt = try SQLiteStatement(db: handle, sql: """
            DELETE FROM sync_change_log WHERE vault_id=? AND revision=?;
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindInt64(revision, at: 2)
        guard stmt.step() == SQLITE_DONE else {
            throw EnumerationAnchorFailure(description: "deleteChangeLogRow step 未返回 DONE（revision=\(revision)）")
        }
    }

    func changeLogRevision(vaultId: String, objectId: String, changeType: String) throws -> Int64? {
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT revision FROM sync_change_log
            WHERE vault_id=? AND object_id=? AND change_type=? ORDER BY revision DESC LIMIT 1;
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        stmt.bindText(changeType, at: 3)
        guard stmt.step() == SQLITE_ROW else { return nil }
        return stmt.columnInt64(at: 0)
    }

    let repoRoot = URL(fileURLWithPath: #file).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()

    // ═══════════════════════════════════════════════════════════════════
    // T-1：anchor 往返 —— currentRevision==MAX(revision)；makeAnchorData→v2:<MAX> 字面；
    //      parseAnchor 同 token 还原 revision 值相等（格式/解析二元）
    // ═══════════════════════════════════════════════════════════════════
    let t1Vault = "c214_t1_\(UUID().uuidString.prefix(6))"
    let t1Feed = SyncChangeLogFeed(syncDatabase: connection, vaultId: t1Vault)
    try seedSyncItem(vaultId: t1Vault, objectId: "file_c214t1_cipherA1", parentId: nil,
                     name: "往返.txt", isDirectory: false, syncStatus: "synced", etag: "\"bp-t1-1\"")
    var t1Revisions: [Int64] = []
    t1Revisions.append(try seedChangeLog(vaultId: t1Vault, objectId: "file_c214t1_cipherA1", changeType: "added"))
    t1Revisions.append(try seedChangeLog(vaultId: t1Vault, objectId: "file_c214t1_cipherA1", changeType: "updated"))
    t1Revisions.append(try seedChangeLog(vaultId: t1Vault, objectId: "file_c214t1_cipherA1", changeType: "updated"))
    let t1Max = try XCTUnwrap(t1Revisions.max(), description: "T-1 前置：3 行已插")
    let t1Current = try t1Feed.currentRevision()
    try expect(t1Current == t1Max, "T-1a currentRevision==MAX(revision)（vault 作用域）")
    let t1AnchorData = SyncChangeLogFeed.makeAnchorData(t1Current)
    try expect(String(data: t1AnchorData, encoding: .utf8) == "v2:\(t1Max)",
               "T-1b makeAnchorData 字面=v2:<MAX(revision)>（AD-106 R-1）")
    try expect(SyncChangeLogFeed.parseAnchor(t1AnchorData) == t1Current,
               "T-1c parseAnchor 同 token 还原 revision 值相等（往返）")
    try expect(SyncChangeLogFeed.parseAnchor(SyncChangeLogFeed.makeAnchorData(0)) == 0,
               "T-1d v2:0 往返还原=0（空表起源语义前置）")

    // ═══════════════════════════════════════════════════════════════════
    // T-2：谓词空洞免疫 —— 插 5 行（捕获 r1..r5 连续）删 r3/r4 造空洞 {r1,r2,r5}；
    //      from v2:r2 → 仅交付 r5 对象，newAnchor=r5（AUTOINCREMENT 单调不复用）
    // ═══════════════════════════════════════════════════════════════════
    let t2Vault = "c214_t2_\(UUID().uuidString.prefix(6))"
    let t2Feed = SyncChangeLogFeed(syncDatabase: connection, vaultId: t2Vault)
    var t2Revisions: [Int64] = []
    for idx in 1...5 {
        try seedSyncItem(vaultId: t2Vault, objectId: "file_c214t2_obj\(idx)", parentId: nil,
                         name: "空洞\(idx).txt", isDirectory: false, syncStatus: "synced")
        t2Revisions.append(try seedChangeLog(vaultId: t2Vault, objectId: "file_c214t2_obj\(idx)", changeType: "updated"))
    }
    try expect(t2Revisions.count == 5 && t2Revisions[4] == t2Revisions[0] + 4,
               "T-2a 夹具前置：5 行 revision 连续递增（空洞基座）")
    try deleteChangeLogRow(vaultId: t2Vault, revision: t2Revisions[2])
    try deleteChangeLogRow(vaultId: t2Vault, revision: t2Revisions[3])
    // 空洞 {r1,r2,r5} 成型；from r2 消费
    let t2Batch = try t2Feed.changes(container: SyncChangeLogFeed.rootContainerSentinel, after: t2Revisions[1])
    try expect(t2Batch.updated == ["file_c214t2_obj5"],
               "T-2b 空洞免疫：from r2 → 仅交付 r5 对象（空洞行不复活不阻断）")
    try expect(t2Batch.newAnchor == t2Revisions[4],
               "T-2c 新 anchor=v2:r5（MAX 轴前进越空洞）")

    // ═══════════════════════════════════════════════════════════════════
    // T-3：单读事务一致性 —— newAnchor==vaultMax≥全部交付行 revision（不变量）；
    //      无行命中时 anchor 保持 r 不倒退（禁倒退不变量）
    // ═══════════════════════════════════════════════════════════════════
    let t2DeliveredRevision = try XCTUnwrap(
        try changeLogRevision(vaultId: t2Vault, objectId: "file_c214t2_obj5", changeType: "updated"),
        description: "T-3 前置：交付行 revision 可查")
    let t3VaultMax = try SyncChangeLogFeed(syncDatabase: connection, vaultId: t2Vault).currentRevision()
    try expect(t2Batch.newAnchor >= t2DeliveredRevision && t2Batch.newAnchor == t3VaultMax,
               "T-3a 不变量：newAnchor==vault MAX(revision)≥全部交付行 revision")
    let t3Empty = try t2Feed.changes(container: SyncChangeLogFeed.rootContainerSentinel, after: t2Revisions[4])
    try expect(t3Empty.updated.isEmpty && t3Empty.deleted.isEmpty,
               "T-3b 无行命中：updated/deleted 双空（r==vaultMax 后无新增）")
    try expect(t3Empty.newAnchor == t2Revisions[4],
               "T-3c 禁倒退不变量：无行命中 anchor 保持 r 不倒退")

    // ═══════════════════════════════════════════════════════════════════
    // T-4：多行折叠 —— 同 object_id 两行（added rev a<updated rev b）→ 交付恰一次取 rev b 语义
    // ═══════════════════════════════════════════════════════════════════
    let t4Vault = "c214_t4_\(UUID().uuidString.prefix(6))"
    let t4Feed = SyncChangeLogFeed(syncDatabase: connection, vaultId: t4Vault)
    try seedSyncItem(vaultId: t4Vault, objectId: "file_c214t4_foldB2", parentId: nil,
                     name: "折叠.txt", isDirectory: false, syncStatus: "cloudOnly")
    let t4RevA = try seedChangeLog(vaultId: t4Vault, objectId: "file_c214t4_foldB2", changeType: "added")
    let t4RevB = try seedChangeLog(vaultId: t4Vault, objectId: "file_c214t4_foldB2", changeType: "updated")
    let t4Batch = try t4Feed.changes(container: SyncChangeLogFeed.rootContainerSentinel, after: 0)
    try expect(t4Batch.updated.filter { $0 == "file_c214t4_foldB2" }.count == 1,
               "T-4a 折叠：同 object_id 两行交付恰一次（added a<updated b，字典后写覆盖）")
    try expect(t4Batch.newAnchor == max(t4RevA, t4RevB) && t4RevA < t4RevB,
               "T-4b 折叠取 rev b 语义：newAnchor==max(a,b)（最新 revision 为准）")

    // ═══════════════════════════════════════════════════════════════════
    // T-5：删除身份不可消歧 —— 任意原始 deleted 都使本批 anchor 失效；
    //      不交付部分更新、不按当前同键身份误删，全量恢复后的 MAX anchor 可正常续作。
    // ═══════════════════════════════════════════════════════════════════
    func expectDeletionFailure(_ feed: SyncChangeLogFeed, container: String, after: Int64, _ label: String) throws {
        var matched = false
        do { _ = try feed.changes(container: container, after: after) }
        catch SyncChangeLogFeedError.deletionIdentityUnavailable { matched = true }
        catch {}
        try expect(matched, label)
    }
    let t5Vault = "c214_t5_\(UUID().uuidString.prefix(6))"
    let t5Feed = SyncChangeLogFeed(syncDatabase: connection, vaultId: t5Vault)
    try seedSyncItem(vaultId: t5Vault, objectId: "file_c214t5_pendC3", parentId: nil,
                     name: "待删.txt", isDirectory: false, syncStatus: "pendingDelete")
    _ = try seedChangeLog(vaultId: t5Vault, objectId: "file_c214t5_pendC3", changeType: "deleted")
    _ = try seedChangeLog(vaultId: t5Vault, objectId: "file_c214t5_goneD4", changeType: "deleted")
    try expectDeletionFailure(t5Feed, container: SyncChangeLogFeed.rootContainerSentinel, after: 0,
                              "T-5a 单独/物理清理 deleted 均触发 deletionIdentityUnavailable")
    try expectDeletionFailure(t5Feed, container: "dir_c214t5_otherE5", after: 0,
                              "T-5b 容器过滤前失效，归属他容器也不能吞掉歧义删除")
    try expectDeletionFailure(t5Feed, container: SyncChangeLogFeed.rootContainerSentinel, after: 0,
                              "T-5c 相同旧 anchor 重试持续失效，不伪造已消费")
    let t5Recovered = try t5Feed.changes(container: SyncChangeLogFeed.rootContainerSentinel,
                                         after: t5Feed.currentRevision())
    try expect(t5Recovered.updated.isEmpty && t5Recovered.deleted.isEmpty,
               "T-5d 全量恢复后从当前 MAX 消费为空，不循环失效")

    let t5SequenceVault = "c214_t5_seq_\(UUID().uuidString.prefix(6))"
    let t5SequenceFeed = SyncChangeLogFeed(syncDatabase: connection, vaultId: t5SequenceVault)
    try seedSyncItem(vaultId: t5SequenceVault, objectId: "same-key", parentId: nil,
                     name: "重建.txt", isDirectory: false, syncStatus: "synced")
    _ = try seedChangeLog(vaultId: t5SequenceVault, objectId: "same-key", changeType: "deleted")
    _ = try seedChangeLog(vaultId: t5SequenceVault, objectId: "same-key", changeType: "added")
    _ = try seedChangeLog(vaultId: t5SequenceVault, objectId: "same-key", changeType: "updated")
    _ = try seedChangeLog(vaultId: t5SequenceVault, objectId: "same-key", changeType: "deleted")
    try expectDeletionFailure(t5SequenceFeed, container: SyncChangeLogFeed.rootContainerSentinel, after: 0,
                              "T-5e deleted→added/updated→deleted 多代序列不被字典折叠")

    // ═══════════════════════════════════════════════════════════════════
    // T-6：容器归属 —— 普通 updated 保持 parent 过滤；同批一旦出现 deleted，
    //      ROOT/嵌套/WORKING_SET 都整批失效，不能先交付无关更新再推进 anchor。
    // ═══════════════════════════════════════════════════════════════════
    let t6Vault = "c214_t6_\(UUID().uuidString.prefix(6))"
    let t6Feed = SyncChangeLogFeed(syncDatabase: connection, vaultId: t6Vault)
    try seedSyncItem(vaultId: t6Vault, objectId: "dir_c214t6_parentX", parentId: nil,
                     name: "父目录", isDirectory: true, syncStatus: "synced")
    try seedSyncItem(vaultId: t6Vault, objectId: "file_c214t6_childF6", parentId: "dir_c214t6_parentX",
                     name: "子文件.txt", isDirectory: false, syncStatus: "synced")
    _ = try seedChangeLog(vaultId: t6Vault, objectId: "file_c214t6_childF6", changeType: "updated")
    let t6Wrong = try t6Feed.changes(container: "dir_c214t6_otherY", after: 0)
    try expect(!t6Wrong.updated.contains("file_c214t6_childF6"),
               "T-6a 跨容器污染零：updated 行 parent_id≠container→不交付")
    let t6Right = try t6Feed.changes(container: "dir_c214t6_parentX", after: 0)
    try expect(t6Right.updated == ["file_c214t6_childF6"],
               "T-6b 归属命中：container==parent_id→updated 交付")
    let t6WSBeforeDelete = try t6Feed.changes(container: SyncChangeLogFeed.workingSetContainerSentinel, after: 0)
    try expect(t6WSBeforeDelete.updated.contains("file_c214t6_childF6"),
               "T-6c WORKING_SET 普通更新保持全 vault 视图")
    try seedSyncItem(vaultId: t6Vault, objectId: "file_c214t6_pendG7", parentId: "dir_c214t6_parentX",
                     name: "子待删.txt", isDirectory: false, syncStatus: "pendingDelete")
    _ = try seedChangeLog(vaultId: t6Vault, objectId: "file_c214t6_pendG7", changeType: "deleted")
    try expectDeletionFailure(t6Feed, container: "dir_c214t6_otherY", after: 0,
                              "T-6d 无关更新与删除同批不返回部分结果（他容器）")
    try expectDeletionFailure(t6Feed, container: "dir_c214t6_parentX", after: 0,
                              "T-6e 删除所属 container 同样整批失效")
    try expectDeletionFailure(t6Feed, container: SyncChangeLogFeed.workingSetContainerSentinel, after: 0,
                              "T-6f WORKING_SET 不过滤也不能绕过删除身份失效")

    // ═══════════════════════════════════════════════════════════════════
    // T-7：v1 失效 —— v1:7 anchor→parseAnchor nil（调用方抛 syncAnchorExpired，R-2 A）；
    //      垃圾字节（非 UTF8）/畸形/负数→同 nil；SyncService.shared 抛 invalidAnchor
    // ═══════════════════════════════════════════════════════════════════
    try expect(SyncChangeLogFeed.parseAnchor(Data("v1:7".utf8)) == nil,
               "T-7a v1 旧 anchor→parseAnchor nil（Enumerator 映射 syncAnchorExpired 兜底）")
    try expect(SyncChangeLogFeed.parseAnchor(Data([0xFF, 0xFE, 0x00])) == nil,
               "T-7b 垃圾字节（非 UTF8）→同 nil（fail-closed）")
    try expect(SyncChangeLogFeed.parseAnchor(Data("v2:abc".utf8)) == nil,
               "T-7c 畸形 v2: 非数字→nil")
    try expect(SyncChangeLogFeed.parseAnchor(Data("v2:-5".utf8)) == nil,
               "T-7d 负数 revision→nil（AUTOINCREMENT 值域≥0）")
    var t7Threw = false
    do { _ = try SyncService.shared.changeLogChanges(container: "ROOT", from: Data("v1:7".utf8)) }
    catch SyncChangeLogFeedError.invalidAnchor { t7Threw = true }
    catch {}
    try expect(t7Threw, "T-7e SyncService changeLogChanges v1 anchor→抛 invalidAnchor（guard 顺序=先 anchor 后 db）")

    // ═══════════════════════════════════════════════════════════════════
    // T-8：空表起源 —— change_log 空→anchor=v2:0；写入 1 行后 from v2:0→该行交付
    // ═══════════════════════════════════════════════════════════════════
    let t8Vault = "c214_t8_\(UUID().uuidString.prefix(6))"
    let t8Feed = SyncChangeLogFeed(syncDatabase: connection, vaultId: t8Vault)
    try expect(try t8Feed.currentRevision() == 0,
               "T-8a 空表起源：currentRevision==0（MAX 空集→0）")
    try expect(String(data: SyncChangeLogFeed.makeAnchorData(0), encoding: .utf8) == "v2:0",
               "T-8b 空表 anchor 字面=v2:0")
    try seedSyncItem(vaultId: t8Vault, objectId: "file_c214t8_firstH8", parentId: nil,
                     name: "首行.txt", isDirectory: false, syncStatus: "cloudOnly")
    let t8Rev = try seedChangeLog(vaultId: t8Vault, objectId: "file_c214t8_firstH8", changeType: "added")
    let t8Batch = try t8Feed.changes(container: SyncChangeLogFeed.rootContainerSentinel, after: 0)
    try expect(t8Batch.updated == ["file_c214t8_firstH8"] && t8Batch.newAnchor == t8Rev,
               "T-8c 写入 1 行后 from v2:0→该行交付且 newAnchor==捕获 revision")

    // ═══════════════════════════════════════════════════════════════════
    // T-9：重启连续性 —— db 关闭重开后 currentRevision 值不变（SQLite 持久化天然保证，
    //      不依赖 state.json；对齐「先落盘」原则 2）
    // ═══════════════════════════════════════════════════════════════════
    let t9DbURL = root.appendingPathComponent("sync_v2_t9.db")
    let t9Conn = try SyncDatabaseOpener.openSyncDatabase(at: t9DbURL)
    try SyncDatabaseSchema.ensure(on: t9Conn)
    let t9Vault = "c214_t9_\(UUID().uuidString.prefix(6))"
    do {
        let t9Handle = try t9Conn.getHandle()
        let stmt = try SQLiteStatement(db: t9Handle, sql: """
            INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at)
            VALUES (?,?,?,?);
            """)
        stmt.bindText(t9Vault, at: 1)
        stmt.bindText("file_c214t9_restartI9", at: 2)
        stmt.bindText("added", at: 3)
        stmt.bindDouble(Date().timeIntervalSince1970, at: 4)
        guard stmt.step() == SQLITE_DONE else {
            throw EnumerationAnchorFailure(description: "T-9 夹具 INSERT 未返回 DONE")
        }
    }
    let t9Before = try SyncChangeLogFeed(syncDatabase: t9Conn, vaultId: t9Vault).currentRevision()
    t9Conn.close()
    let t9Reopened = try SyncDatabaseOpener.openSyncDatabase(at: t9DbURL)
    defer { t9Reopened.close() }
    let t9After = try SyncChangeLogFeed(syncDatabase: t9Reopened, vaultId: t9Vault).currentRevision()
    try expect(t9After == t9Before && t9After > 0,
               "T-9a 重启连续性：db 关闭重开后 currentRevision 值不变（不依赖 state.json）")
    try expect(SyncChangeLogFeed.parseAnchor(SyncChangeLogFeed.makeAnchorData(t9After)) == t9After,
               "T-9b 重开后 anchor 往返值不变（进程重启连续性=SQLite 持久化天然保证）")

    // ═══════════════════════════════════════════════════════════════════
    // T-10：词表 fail-closed —— 插入未知 change_type 行→跳过且其他行正常交付；
    //       日志仅 object_id/change_type 无机密（零明文路径/文件名）
    // ═══════════════════════════════════════════════════════════════════
    let t10Vault = "c214_t10_\(UUID().uuidString.prefix(6))"
    let t10Feed = SyncChangeLogFeed(syncDatabase: connection, vaultId: t10Vault)
    try seedSyncItem(vaultId: t10Vault, objectId: "file_c214t10_badJ1", parentId: nil,
                     name: "未知词.txt", isDirectory: false, syncStatus: "synced")
    _ = try seedChangeLog(vaultId: t10Vault, objectId: "file_c214t10_badJ1", changeType: "renamed")
    try seedSyncItem(vaultId: t10Vault, objectId: "file_c214t10_okJ2", parentId: nil,
                     name: "正常词.txt", isDirectory: false, syncStatus: "synced")
    _ = try seedChangeLog(vaultId: t10Vault, objectId: "file_c214t10_okJ2", changeType: "updated")
    let t10Batch = try t10Feed.changes(container: SyncChangeLogFeed.rootContainerSentinel, after: 0)
    try expect(!t10Batch.updated.contains("file_c214t10_badJ1"),
               "T-10a 未知 change_type='renamed' 行跳过（词表 fail-closed，spec §3 表 6 三值闭合）")
    try expect(t10Batch.updated == ["file_c214t10_okJ2"],
               "T-10b 其他行正常交付不受污染")
    try expect(t10Batch.deleted.isEmpty,
               "T-10c 未知词表行不误归入 deleted 集")

    // ═══════════════════════════════════════════════════════════════════
    // T-11：unconfigured vault —— db 不可达→currentChangeLogRevision=nil、不伪造 revision；
    //       changeLogChanges 合法 v2 anchor→抛 vaultUnconfigured（边界禁伪造断言）
    // ═══════════════════════════════════════════════════════════════════
    try expect(SyncService.shared.syncDatabase == nil,
               "T-11a SyncService.shared.syncDatabase==nil（未配置 vault 前置）")
    try expect(SyncService.shared.currentChangeLogRevision() == nil,
               "T-11b db 不可达→currentChangeLogRevision=nil（禁静默伪造 revision）")
    try expect(SyncManager.shared.currentChangeLogRevision() == nil,
               "T-11c SyncManager.shared 委托链同口径 nil")
    var t11Threw = false
    do { _ = try SyncService.shared.changeLogChanges(container: "ROOT", from: SyncChangeLogFeed.makeAnchorData(0)) }
    catch SyncChangeLogFeedError.vaultUnconfigured { t11Threw = true }
    catch {}
    try expect(t11Threw, "T-11d db 不可达→changeLogChanges 抛 vaultUnconfigured（禁伪造兜底）")

    // ═══════════════════════════════════════════════════════════════════
    // T-12：静态 grep 锚 —— Enumerator enumerateChanges 行段含 feed 调用+syncAnchorExpired、
    //       不含 state.changes(container:；StateStore 含 anchorV2+makeAnchorData 发射点、
    //       不含 currentAnchor 死代码（AD-45 先例）
    // ═══════════════════════════════════════════════════════════════════
    let enumeratorSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveFileProvider/Enumeration/FileProviderEnumerator.swift"), encoding: .utf8)
    let changesRange = try XCTUnwrap(enumeratorSrc.range(of: "func enumerateChanges"),
                                     description: "T-12 前置：enumerateChanges 存在")
    let anchorRange = try XCTUnwrap(enumeratorSrc.range(of: "func currentSyncAnchor"),
                                    description: "T-12 前置：currentSyncAnchor 存在")
    let enumerateChangesSegment = String(enumeratorSrc[changesRange.lowerBound..<anchorRange.lowerBound])
    try expect(enumerateChangesSegment.contains("changeLogChanges(container:"),
               "T-12a Enumerator enumerateChanges 行段含 feed 调用 changeLogChanges")
    try expect(!enumerateChangesSegment.contains("state.changes(container:"),
               "T-12b enumerateChanges 行段不含旧数据源 state.changes(container:（AD-106 R-2 切换）")
    try expect(enumerateChangesSegment.contains("syncAnchorExpired"),
               "T-12c enumerateChanges 行段含 syncAnchorExpired 兜底（v1 失效路径）")
    try expect(enumerateChangesSegment.contains("catch SyncChangeLogFeedError.deletionIdentityUnavailable"),
               "T-12f 删除身份不可消歧必须显式映射 syncAnchorExpired，不得落通用错误出口")
    let stateStoreSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveFileProvider/Enumeration/FileProviderStateStore.swift"), encoding: .utf8)
    try expect(stateStoreSrc.contains("anchorV2") && stateStoreSrc.contains("makeAnchorData"),
               "T-12d StateStore 含 anchorV2+makeAnchorData 发射点（v2 格式单一源）")
    try expect(!stateStoreSrc.contains("func currentAnchor(container:"),
               "T-12e StateStore 不含 currentAnchor 死代码（切换后零调用，AD-45 先例移除）")

    // ═══════════════════════════════════════════════════════════════════
    try expect(RegressionCatalog.registeredOnce("EnumerationAnchor"), "T-13a: EnumerationAnchor 注册一次")
    let suiteDir = repoRoot.appendingPathComponent("Tests/CloudDriveCoreTests")
    try expect(FileManager.default.fileExists(atPath: suiteDir.appendingPathComponent("FileProvider/EnumerationSyncItemsRegression.swift").path)
               && FileManager.default.fileExists(atPath: suiteDir.appendingPathComponent("Sync/DirectoryReconciliationRegression.swift").path),
               "T-13b 邻套件 EnumerationSyncItems/DirectoryReconciliation 文件零删除（C.2.1.3 已销号/C.2.2 占用面回归标记）")

    // ═══════════════════════════════════════════════════════════════════
    // T-14：added/updated 缺失 sync_items 行时整批失效，不能与正常更新拼成成功批次。
    // ═══════════════════════════════════════════════════════════════════
    let t14Vault = "c214_t14_\(UUID().uuidString.prefix(6))"
    let t14Feed = SyncChangeLogFeed(syncDatabase: connection, vaultId: t14Vault)
    try seedSyncItem(vaultId: t14Vault, objectId: "file_c214t14_valid", parentId: nil,
                     name: "正常.txt", isDirectory: false, syncStatus: "synced")
    _ = try seedChangeLog(vaultId: t14Vault, objectId: "file_c214t14_valid", changeType: "updated")
    _ = try seedChangeLog(vaultId: t14Vault, objectId: "file_c214t14_missing", changeType: "added")
    var t14Threw = false
    do { _ = try t14Feed.changes(container: SyncChangeLogFeed.rootContainerSentinel, after: 0) }
    catch SyncChangeLogFeedError.syncItemMissing { t14Threw = true }
    catch {}
    try expect(t14Threw, "T-14a added/updated 缺 sync_items 行→syncItemMissing（禁止跳过缺行交付正常更新）")
    var t14OtherContainerThrew = false
    do { _ = try t14Feed.changes(container: "dir_c214t14_other", after: 0) }
    catch SyncChangeLogFeedError.syncItemMissing { t14OtherContainerThrew = true }
    catch {}
    try expect(t14OtherContainerThrew, "T-14b 缺行无法证明容器归属，他容器也不得成功推进 anchor")

    // ═══════════════════════════════════════════════════════════════════
    // T-15：progress handler 令 sqlite3_step 返回 SQLITE_INTERRUPT；读取不得把错误当 DONE/0。
    // ═══════════════════════════════════════════════════════════════════
    func expectSQLiteStepFailure(_ label: String, _ body: () throws -> Void) throws {
        sqlite3_progress_handler(handle, 1, { _ in 1 }, nil)
        defer { sqlite3_progress_handler(handle, 0, nil, nil) }
        var threw = false
        do { try body() } catch { threw = true }
        try expect(threw, label)
    }
    try expectSQLiteStepFailure("T-15a currentRevision 非 ROW→抛错，不伪造 revision 0") {
        _ = try t8Feed.currentRevision()
    }
    try expectSQLiteStepFailure("T-15b change_log 扫描非 ROW/DONE→抛错，不当空批次") {
        _ = try t2Feed.changes(container: SyncChangeLogFeed.rootContainerSentinel, after: 0)
    }
    let feedSource = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveSync/Queue/SyncChangeLogFeed.swift"), encoding: .utf8)
    try expect(feedSource.contains("let vaultMax = try readCurrentRevision(handle: handle)"),
               "T-15c 批次 MAX 与 currentRevision 共用非 ROW 抛错读取路径")

    // ── T-16：schema v3 move-out 投影。累计窗口内全部旧父，最终父只更新；
    //      workingSet 不合成删除；ROOT 与同父 rename 均有显式覆盖。 ──
    let t16Vault = "c214_t16_\(UUID().uuidString.prefix(6))"
    let t16Feed = SyncChangeLogFeed(syncDatabase: connection, vaultId: t16Vault)
    for parent in ["parent-a", "parent-b", "parent-c"] {
        try seedSyncItem(vaultId: t16Vault, objectId: parent, parentId: nil,
                         name: parent, isDirectory: true, syncStatus: "synced")
    }
    try seedSyncItem(vaultId: t16Vault, objectId: "chain", parentId: "parent-c",
                     name: "chain", isDirectory: false, syncStatus: "localCommitted")
    _ = try seedChangeLog(vaultId: t16Vault, objectId: "chain", changeType: "updated", oldParentId: "parent-a")
    _ = try seedChangeLog(vaultId: t16Vault, objectId: "chain", changeType: "updated", oldParentId: "parent-b")
    for oldParent in ["parent-a", "parent-b"] {
        let batch = try t16Feed.changes(container: oldParent, after: 0)
        try expect(batch.updated.isEmpty && batch.deleted == ["chain"],
                   "T-16a A→B→C：旧父 \(oldParent) 收到且仅收到 move-out 删除")
    }
    let t16New = try t16Feed.changes(container: "parent-c", after: 0)
    try expect(t16New.updated == ["chain"] && t16New.deleted.isEmpty,
               "T-16b A→B→C：最终父 C 只收到一次更新")
    let t16Working = try t16Feed.changes(container: SyncChangeLogFeed.workingSetContainerSentinel, after: 0)
    try expect(t16Working.updated.contains("chain") && t16Working.deleted.isEmpty,
               "T-16c workingSet 只更新，不投影容器搬出删除")
    var t16Cursor = try t16Feed.currentRevision()

    try seedSyncItem(vaultId: t16Vault, objectId: "roundtrip", parentId: "parent-a",
                     name: "roundtrip", isDirectory: false, syncStatus: "localCommitted")
    _ = try seedChangeLog(vaultId: t16Vault, objectId: "roundtrip", changeType: "updated", oldParentId: "parent-a")
    _ = try seedChangeLog(vaultId: t16Vault, objectId: "roundtrip", changeType: "updated", oldParentId: "parent-b")
    let t16RoundA = try t16Feed.changes(container: "parent-a", after: t16Cursor)
    let t16RoundB = try t16Feed.changes(container: "parent-b", after: t16Cursor)
    try expect(t16RoundA.updated == ["roundtrip"] && t16RoundA.deleted.isEmpty
               && t16RoundB.updated.isEmpty && t16RoundB.deleted == ["roundtrip"],
               "T-16d A→B→A：A 只更新，B 搬出，不错误删除最终父 A")
    t16Cursor = try t16Feed.currentRevision()

    try seedSyncItem(vaultId: t16Vault, objectId: "from-root", parentId: "parent-b",
                     name: "from-root", isDirectory: false, syncStatus: "localCommitted")
    _ = try seedChangeLog(vaultId: t16Vault, objectId: "from-root", changeType: "updated",
                          oldParentId: SyncChangeLogFeed.rootContainerSentinel)
    let t16Root = try t16Feed.changes(container: SyncChangeLogFeed.rootContainerSentinel, after: t16Cursor)
    try expect(t16Root.deleted.contains("from-root") && !t16Root.updated.contains("from-root"),
               "T-16e old_parent_id=ROOT 显式交付根容器搬出")
    t16Cursor = try t16Feed.currentRevision()

    try seedSyncItem(vaultId: t16Vault, objectId: "same-parent", parentId: "parent-a",
                     name: "same-parent", isDirectory: false, syncStatus: "localCommitted")
    _ = try seedChangeLog(vaultId: t16Vault, objectId: "same-parent", changeType: "updated", oldParentId: "parent-a")
    let t16Same = try t16Feed.changes(container: "parent-a", after: t16Cursor)
    try expect(t16Same.updated == ["same-parent"] && t16Same.deleted.isEmpty,
               "T-16f 同父 rename 仅更新，不产生自删")

    print("✅ C.2.1.4 EnumerationAnchor regression: \(checks) checks")
}

// ── 轻量 unwrap 助手（runner 非 XCTest，避免引入 XCTest 依赖）──────────────────
private func XCTUnwrap<T>(_ optional: T?, description: String) throws -> T {
    guard let value = optional else { throw EnumerationAnchorFailure(description: description) }
    return value
}
