//
//  SyncCommitPipelineRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.1.3「提交流水线」回归。
//  覆盖分析报告 §7 T-1~T-23 运行时可验部分：
//    T-2  CommitReceipt 三字段（generationId/operationId/revision）
//    T-4  SyncService.syncDatabase 连接供给（vault-scoped 非 nil / shared 为 nil）
//    T-5  item_generations.is_dirty == 1
//    T-6  sync_operations_wal.phase == 'committed'（非 DEFAULT 'prepared'）
//    T-7  sync_items.sync_status == 'localCommitted' + current_generation == generationId
//    T-8  sync_change_log.revision 自增且 == receipt.revision（sqlite3_last_insert_rowid）
//    T-9  四写原子性：注入 FK 违反失败 → 四表无半状态（整事务 ROLLBACK）
//    T-10 foreign_keys=ON 下 createFile 新建路径不报 FK 违反（sync_items 先 INSERT）
//    T-11 直接验证：stage→commitGeneration→(callback) 后四表行已存在（事务 COMMIT 先于 callback）
//    T-12 acceptCreatedFile 路径模拟（createFile commitGeneration）→ 四表有行
//    T-13 modifyContent 路径 → sync_operations_wal 有 operation_type='modifyContent' 行
//    sha256 校验：item_generations.sha256 == CryptoKit 流式哈希
//  T-1/T-3/T-14~T-23 为静态/结构断言，由 grep + 静态走查 + git diff 覆盖（见 impl-notes §8）。
//

import Foundation
import CryptoKit
import SQLite3
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import CloudDriveSync

private struct PipelineFailure: Error, CustomStringConvertible {
    let description: String
}

/// sync_v2.db spec §4.1 四写事务管线回归入口（由 main.swift 两处注册块调用）。
public func runSyncCommitPipelineRegressionTests() throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw PipelineFailure(description: description) }
        checks += 1
    }

    // ── 夹具：临时 sync_v2.db + ensure 六表 ──
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-d13-pipeline-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let dbURL = root.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    let vaultId = "d13-vault"
    let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultId)

    // Payload 夹具（真实流程中 PendingContentStager.makeDurable 已 fsync；测试直写后调 commitGeneration 验证事务层）
    let payloadURL = root.appendingPathComponent("payload.bin")
    let payloadData = Data("REQ001-D.1.3 提交流水线测试 payload — 你好世界".utf8)
    try payloadData.write(to: payloadURL)

    // ─────────────────────────────────────────────────────────────
    // T-11 / T-12：createFile 路径（模拟 acceptCreatedFile 的 commitGeneration 调用）
    //   时序：stage(payloadURL) → commitGeneration(四写 COMMIT) → [真实流程此处才调 completionHandler]
    //   断言：commitGeneration 返回后（即 callback 前）四表行已存在。
    // ─────────────────────────────────────────────────────────────
    let createObjectId = "obj-create-\(UUID().uuidString)"
    let receipt = try committer.commitGeneration(
        payloadURL: payloadURL, objectId: createObjectId, parentId: nil, name: "新建文件.txt",
        isDirectory: false, remotePath: "/新建文件.txt", operationType: "createFile",
        expectedBaseETag: nil, currentETag: nil)

    // T-2：CommitReceipt 三字段
    try expect(!receipt.generationId.isEmpty && !receipt.operationId.isEmpty && receipt.revision > 0,
               "T-2 CommitReceipt 应含非空 generationId/operationId 与 revision>0")

    // T-5：item_generations.is_dirty == 1
    let dirty = try scalarInt64(handle,
        "SELECT is_dirty FROM item_generations WHERE generation_id='\(receipt.generationId)';")
    try expect(dirty == 1, "T-5 item_generations.is_dirty 应为 1（dirty，待远端确认）")

    // T-6：sync_operations_wal.phase == 'committed'（非 DEFAULT 'prepared'）
    let phase = try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(receipt.operationId)';")
    try expect(phase == "committed", "T-6 sync_operations_wal.phase 应为 'committed'（非 DEFAULT 'prepared'）")

    // T-7：sync_items.sync_status + current_generation
    let itemRow = try queryItemRow(handle, objectId: createObjectId, vaultId: vaultId)
    try expect(itemRow.syncStatus == "localCommitted",
               "T-7a sync_items.sync_status 应为 'localCommitted'")
    try expect(itemRow.currentGeneration == receipt.generationId,
               "T-7b sync_items.current_generation 应 == receipt.generationId")

    // T-8：sync_change_log.revision == receipt.revision（sqlite3_last_insert_rowid 一致性）
    let rev = try scalarInt64(handle,
        "SELECT revision FROM sync_change_log WHERE object_id='\(createObjectId)' ORDER BY revision DESC LIMIT 1;")
    try expect(rev == receipt.revision,
               "T-8 sync_change_log.revision 应 == receipt.revision（sqlite3_last_insert_rowid）")

    // T-10：foreign_keys=ON 下 createFile 新建路径不报 FK 违反（到达此处即成功）
    let fk = try scalarInt64(handle, "PRAGMA foreign_keys;")
    try expect(fk == 1, "T-10a PRAGMA foreign_keys==1（FK 强制开启）")
    try expect(itemRow.exists, "T-10b createFile 新建路径在 FK=ON 下成功 INSERT sync_items（无 SQLITE_CONSTRAINT）")

    // sha256 校验：item_generations.sha256 == CryptoKit 流式哈希
    let expectedSha = SHA256.hash(data: payloadData).map { String(format: "%02x", $0) }.joined()
    let storedSha = try scalarText(handle,
        "SELECT sha256 FROM item_generations WHERE generation_id='\(receipt.generationId)';")
    try expect(storedSha == expectedSha, "sha256：item_generations.sha256 应 == CryptoKit SHA256(payload)")

    // payload_size 校验
    let storedSize = try scalarInt64(handle,
        "SELECT payload_size FROM sync_operations_wal WHERE operation_id='\(receipt.operationId)';")
    try expect(storedSize == Int64(payloadData.count),
               "payload_size 应 == payload 字节数（\(payloadData.count)）")

    // ─────────────────────────────────────────────────────────────
    // T-13：modifyContent 路径（UPDATE；object 已存在）
    //   复用 createObjectId（其 sync_items 行已存在）→ commitGeneration 走 UPDATE 分支。
    // ─────────────────────────────────────────────────────────────
    let modifyPayload = root.appendingPathComponent("payload-modified.bin")
    let modifyData = Data("修改后的内容 v2".utf8)
    try modifyData.write(to: modifyPayload)
    let modifyReceipt = try committer.commitGeneration(
        payloadURL: modifyPayload, objectId: createObjectId, parentId: nil, name: "新建文件.txt",
        isDirectory: false, remotePath: "/新建文件.txt", operationType: "modifyContent",
        expectedBaseETag: "etag-baseline-abc", currentETag: "etag-baseline-abc")

    let modifyOpType = try scalarText(handle,
        "SELECT operation_type FROM sync_operations_wal WHERE operation_id='\(modifyReceipt.operationId)';")
    try expect(modifyOpType == "modifyContent",
               "T-13a sync_operations_wal.operation_type 应为 'modifyContent'")

    let modifyExpectedEtag = try scalarOptionalText(handle,
        "SELECT expected_base_etag FROM sync_operations_wal WHERE operation_id='\(modifyReceipt.operationId)';")
    try expect(modifyExpectedEtag == "etag-baseline-abc",
               "T-13b expected_base_etag 应透传 baseline etag（D.1.3 不合成，C.4.2 特化）")

    // modifyContent 后 sync_items.current_generation 应更新为 modifyReceipt.generationId
    let modifiedRow = try queryItemRow(handle, objectId: createObjectId, vaultId: vaultId)
    try expect(modifiedRow.currentGeneration == modifyReceipt.generationId,
               "T-13c modifyContent 后 sync_items.current_generation 应更新为新 generationId")

    // modifyContent 后应有 2 行 item_generations（create + modify），均 dirty=1
    let genCount = try scalarInt64(handle,
        "SELECT COUNT(*) FROM item_generations WHERE object_id='\(createObjectId)';")
    try expect(genCount == 2, "modifyContent 后 item_generations 应有 2 行（create + modify 代次）")

    // modifyContent 后 change_log 应有 2 条 revision（added + updated）
    let logCount = try scalarInt64(handle,
        "SELECT COUNT(*) FROM sync_change_log WHERE object_id='\(createObjectId)';")
    try expect(logCount == 2, "modifyContent 后 sync_change_log 应有 2 条（added + updated）")

    // ─────────────────────────────────────────────────────────────
    // T-9：四写原子性——注入中途失败 → 四表无半状态（整事务 ROLLBACK）
    //   手法演进（R1 评审返修 2026-12-08）：原用 parent_id 指向不存在的 object_id 触发 FK 违反，
    //   但 🔴-1 父行防御解析已将「非 nil 父但 sync_items 无父行」归一为 NULL+warning（commit 不再抛错）。
    //   改用「DROP TABLE sync_change_log」使四写之④ INSERT 失败（表缺失）→ withTransaction ROLLBACK。
    //   断言：该 objectId 在四表中均无行（sync_items/generations/wal 经 ROLLBACK 撤销；change_log 表已由 ensure 恢复为空）。
    // ─────────────────────────────────────────────────────────────
    let dropStmt = try SQLiteStatement(db: handle, sql: "DROP TABLE sync_change_log;")
    _ = dropStmt.step()
    let atomicObjectId = "obj-atomic-\(UUID().uuidString)"
    let atomicDidThrow: Bool
    do {
        _ = try committer.commitGeneration(
            payloadURL: payloadURL, objectId: atomicObjectId, parentId: nil,
            name: "原子性测试.txt", isDirectory: false, remotePath: "/atomic.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        atomicDidThrow = false
    } catch { atomicDidThrow = true }
    try expect(atomicDidThrow, "T-9a 四写之④失败（sync_change_log 表缺失）应使 commitGeneration 抛错（整事务 ROLLBACK）")

    // 恢复 sync_change_log 表供后续测试（ensure 幂等：IF NOT EXISTS 只重建缺失表，其余 5 表不动）
    try SyncDatabaseSchema.ensure(on: connection)

    // 四表无该 objectId 行（整事务 ROLLBACK，无半状态）
    let atomicItems = try scalarInt64(handle,
        "SELECT COUNT(*) FROM sync_items WHERE object_id='\(atomicObjectId)';")
    let atomicGens = try scalarInt64(handle,
        "SELECT COUNT(*) FROM item_generations WHERE object_id='\(atomicObjectId)';")
    let atomicWal = try scalarInt64(handle,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE object_id='\(atomicObjectId)';")
    let atomicLog = try scalarInt64(handle,
        "SELECT COUNT(*) FROM sync_change_log WHERE object_id='\(atomicObjectId)';")
    try expect(atomicItems == 0 && atomicGens == 0 && atomicWal == 0 && atomicLog == 0,
               "T-9b 事务失败后四表均无该 objectId 行（原子 ROLLBACK，无半状态）")

    // ─────────────────────────────────────────────────────────────
    // T-4：SyncService.syncDatabase 连接供给
    //   vault-scoped 实例（vaultId != nil）→ syncDatabase 非 nil（open + ensure 成功）
    //   shared singleton（vaultId == nil）→ syncDatabase == nil（不打开）
    // ─────────────────────────────────────────────────────────────
    try expect(SyncService.shared.syncDatabase == nil,
               "T-4a SyncService.shared（vaultId=nil）.syncDatabase 应为 nil（不打开 sync_v2.db）")

    let testVaultId = "d13-test-\(UUID().uuidString)"
    let testVaultDir = CloudDrivePaths.vaultDirectory(for: testVaultId)
    defer { try? FileManager.default.removeItem(at: testVaultDir) }
    let scopedService = SyncService(vaultId: testVaultId,
                                    automaticallyProcessesQueue: false,
                                    notifiesFileProvider: false)
    try expect(scopedService.syncDatabase != nil,
               "T-4b vault-scoped SyncService.syncDatabase 应非 nil（open + ensure 成功）")
    // 验证 ensure 已建六表（sync_items 存在）
    let scopedHandle = try scopedService.syncDatabase!.getHandle()
    let scopedItemsTable = try tableExists(scopedHandle, "sync_items")
    try expect(scopedItemsTable, "T-4c vault-scoped sync_v2.db 应已 ensure 六表（sync_items 存在）")

    // ─────────────────────────────────────────────────────────────
    // R1 评审返修测试补强（2026-12-08）：🔴-1 正向 / I-2 change_type / 门面 nil / COALESCE / 🟢-2 payload_id
    // ─────────────────────────────────────────────────────────────

    // ① 🔴-1 正向：parentId="ROOT"（根哨兵）→ 成功 + sync_items.parent_id IS NULL
    let rootParentObjectId = "obj-root-parent-\(UUID().uuidString)"
    let rootReceipt = try committer.commitGeneration(
        payloadURL: payloadURL, objectId: rootParentObjectId, parentId: "ROOT",
        name: "根目录文件.txt", isDirectory: false, remotePath: "/根目录文件.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let rootParentId = try scalarOptionalText(handle,
        "SELECT parent_id FROM sync_items WHERE vault_id='\(vaultId)' AND object_id='\(rootParentObjectId)';")
    try expect(rootParentId == nil,
               "R1-1a parentId='ROOT'（根哨兵）应归一为 NULL（sync_items.parent_id IS NULL）")
    let rootItems = try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE object_id='\(rootParentObjectId)';")
    let rootGens = try scalarInt64(handle, "SELECT COUNT(*) FROM item_generations WHERE object_id='\(rootParentObjectId)';")
    let rootWal = try scalarInt64(handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE object_id='\(rootParentObjectId)';")
    let rootLog = try scalarInt64(handle, "SELECT COUNT(*) FROM sync_change_log WHERE object_id='\(rootParentObjectId)';")
    try expect(rootItems == 1 && rootGens == 1 && rootWal == 1 && rootLog == 1,
               "R1-1b parentId='ROOT' 路径四表各 1 行齐全")

    // ① 续：嵌套缺失父（parentId="dir-ghost-<uuid>"，非哨兵但 sync_items 无父行）→ 同样成功 + parent_id IS NULL
    let ghostParentObjectId = "obj-ghost-parent-\(UUID().uuidString)"
    _ = try committer.commitGeneration(
        payloadURL: payloadURL, objectId: ghostParentObjectId, parentId: "dir-ghost-\(UUID().uuidString)",
        name: "嵌套缺失父文件.txt", isDirectory: false, remotePath: "/嵌套缺失父文件.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let ghostParentId = try scalarOptionalText(handle,
        "SELECT parent_id FROM sync_items WHERE vault_id='\(vaultId)' AND object_id='\(ghostParentObjectId)';")
    try expect(ghostParentId == nil,
               "R1-1c 嵌套缺失父（非哨兵但 sync_items 无父行）应归一为 NULL + warning（不抛错）")
    let ghostItems = try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE object_id='\(ghostParentObjectId)';")
    let ghostGens = try scalarInt64(handle, "SELECT COUNT(*) FROM item_generations WHERE object_id='\(ghostParentObjectId)';")
    let ghostWal = try scalarInt64(handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE object_id='\(ghostParentObjectId)';")
    let ghostLog = try scalarInt64(handle, "SELECT COUNT(*) FROM sync_change_log WHERE object_id='\(ghostParentObjectId)';")
    try expect(ghostItems == 1 && ghostGens == 1 && ghostWal == 1 && ghostLog == 1,
               "R1-1d 嵌套缺失父路径四表各 1 行齐全")

    // ② change_type 值断言（I-2）：createFile→'added'
    let rootChangeType = try scalarText(handle,
        "SELECT change_type FROM sync_change_log WHERE object_id='\(rootParentObjectId)' ORDER BY revision DESC LIMIT 1;")
    try expect(rootChangeType == "added",
               "R1-2a createFile 的 sync_change_log.change_type 应为 'added'")

    // ⑤ payload_id 断言（🟢-2）：R1-1 段新建行 payload_id == payloadURL.lastPathComponent（== "payload.bin"）
    let rootPayloadId = try scalarText(handle,
        "SELECT payload_id FROM sync_operations_wal WHERE operation_id='\(rootReceipt.operationId)';")
    try expect(rootPayloadId == payloadURL.lastPathComponent,
               "R1-3a sync_operations_wal.payload_id 应 == payloadURL.lastPathComponent（文件名，spec §3）")
    try expect(rootPayloadId == "payload.bin",
               "R1-3b payload_id 应为 'payload.bin'（夹具 payload 文件名）")

    // ④ COALESCE 保留（I-2）：对 T-13 同款 object（createObjectId）再发 modifyContent，currentETag=nil
    //   T-13 已将 sync_items.etag 设为 'etag-baseline-abc'；此处 currentETag=nil 验证 UPDATE COALESCE(?, etag) 不覆盖。
    _ = try committer.commitGeneration(
        payloadURL: payloadURL, objectId: createObjectId, parentId: nil, name: "新建文件.txt",
        isDirectory: false, remotePath: "/新建文件.txt", operationType: "modifyContent",
        expectedBaseETag: nil, currentETag: nil)
    let preservedEtag = try scalarOptionalText(handle,
        "SELECT etag FROM sync_items WHERE vault_id='\(vaultId)' AND object_id='\(createObjectId)';")
    try expect(preservedEtag == "etag-baseline-abc",
               "R1-4 modifyContent(currentETag=nil) 后 sync_items.etag 应经 COALESCE 保留为 'etag-baseline-abc'")

    // ② 续：modifyContent→'updated'（对 createObjectId 最新 change_log）
    let modifyChangeType = try scalarText(handle,
        "SELECT change_type FROM sync_change_log WHERE object_id='\(createObjectId)' ORDER BY revision DESC LIMIT 1;")
    try expect(modifyChangeType == "updated",
               "R1-2b modifyContent 的 sync_change_log.change_type 应为 'updated'")

    // ③ 门面 nil 防护（I-2）：SyncService.shared（vaultId=nil）commitGeneration 返回 nil 且不抛错
    //   nil 防护不写库（guard 返回 nil 在 committer 调用之前），无需清理。
    let sharedReceipt = try SyncService.shared.commitGeneration(
        payloadURL: payloadURL, objectId: "shared-probe-\(UUID().uuidString)", parentId: nil,
        name: "门面探测.txt", isDirectory: false, remotePath: "/门面探测.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    try expect(sharedReceipt == nil,
               "R1-5 SyncService.shared（vaultId=nil）commitGeneration 应返回 nil 且不抛错（nil 防护，不写库）")

    // ─────────────────────────────────────────────────────────────
    // DEF-102：resolveParentId 第三分支（父行存在 → 原值保留）
    //   覆盖 SyncGenerationCommitter.swift:874（现测试仅覆盖 :866 根哨兵 + :872 幽灵父）。
    //   手法：直 SQL INSERT 一行目录 sync_items（is_directory=1，已存在态）→
    //         commitGeneration(child, parentId=dirId) → 断言 child.parent_id 保留 dirId 原值（非 NULL）。
    //   这是 🔴-1 父行绑定值解析的三分支中唯一正向保留路径：父行命中 itemExists → 直接 return parentId。
    // ─────────────────────────────────────────────────────────────
    // DEF-102: 直 SQL INSERT 目录 sync_items 行（父行预先存在，模拟已同步目录）
    let dirObjectId = "obj-dir-\(UUID().uuidString)"
    let dirNow = Date().timeIntervalSince1970
    let dirStmt = try SQLiteStatement(db: handle, sql: """
        INSERT INTO sync_items(
            vault_id, object_id, parent_id, name, is_directory, size, etag, remote_path,
            local_modified_at, remote_modified_at, sync_status, pin_policy,
            current_generation, created_at, updated_at)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
        """)
    dirStmt.bindText(vaultId, at: 1)
    dirStmt.bindText(dirObjectId, at: 2)
    dirStmt.bindNull(at: 3)              // parent_id：根级目录
    dirStmt.bindText("DEF102测试目录", at: 4)
    dirStmt.bindBool(true, at: 5)        // is_directory=1
    dirStmt.bindInt64(0, at: 6)
    dirStmt.bindNull(at: 7)              // etag
    dirStmt.bindText("/DEF102测试目录", at: 8)
    dirStmt.bindDouble(dirNow, at: 9)
    dirStmt.bindNull(at: 10)             // remote_modified_at
    dirStmt.bindText("synced", at: 11)   // 已同步态目录
    dirStmt.bindText("automatic", at: 12)
    dirStmt.bindNull(at: 13)             // current_generation
    dirStmt.bindDouble(dirNow, at: 14)
    dirStmt.bindDouble(dirNow, at: 15)
    guard dirStmt.step() == SQLITE_DONE else {
        throw PipelineFailure(description: "DEF-102: 直 SQL INSERT 目录 sync_items 行失败（step 未返回 DONE）")
    }

    // DEF-102: 预检——目录父行确已落库（itemExists 将命中，走 resolveParentId 第三分支）
    let dirPreExists = try scalarInt64(handle,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vaultId)' AND object_id='\(dirObjectId)' AND is_directory=1;")
    try expect(dirPreExists == 1,
               "DEF-102a 直 SQL INSERT 后目录 sync_items 行应存在（is_directory=1）")

    // DEF-102: commitGeneration(child, parentId=dirId)——父行存在 → resolveParentId 返回原值（:874 第三分支）
    let childObjectId = "obj-child-\(UUID().uuidString)"
    let childReceipt = try committer.commitGeneration(
        payloadURL: payloadURL, objectId: childObjectId, parentId: dirObjectId,
        name: "子文件.txt", isDirectory: false, remotePath: "/DEF102测试目录/子文件.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    try expect(!childReceipt.generationId.isEmpty,
               "DEF-102b commitGeneration(parentId=已存在目录) 应成功返回非空 generationId（父行存在不抛错）")

    // DEF-102: 核心断言——child.parent_id 保留 dirId 原值（resolveParentId 第三分支 :874 return parentId）
    let childParentId = try scalarOptionalText(handle,
        "SELECT parent_id FROM sync_items WHERE vault_id='\(vaultId)' AND object_id='\(childObjectId)';")
    try expect(childParentId == dirObjectId,
               "DEF-102c child.parent_id 应保留 dirId 原值（resolveParentId 第三分支：父行存在→原值，非 NULL）")

    // DEF-102: 四表行齐全（与 R1-1b/R1-1d 同款正向断言，确认第三分支完整提交）
    let childItems = try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE object_id='\(childObjectId)';")
    let childGens = try scalarInt64(handle, "SELECT COUNT(*) FROM item_generations WHERE object_id='\(childObjectId)';")
    let childWal = try scalarInt64(handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE object_id='\(childObjectId)';")
    let childLog = try scalarInt64(handle, "SELECT COUNT(*) FROM sync_change_log WHERE object_id='\(childObjectId)';")
    try expect(childItems == 1 && childGens == 1 && childWal == 1 && childLog == 1,
               "DEF-102d 第三分支路径四表各 1 行齐全（commitGeneration 完整提交）")

    print("✅ Sync commit pipeline regressions: \(checks) checks passed")
}

// MARK: - SQLite 查询辅助

private func tableExists(_ handle: OpaquePointer, _ name: String) throws -> Bool {
    let stmt = try SQLiteStatement(db: handle,
        sql: "SELECT name FROM sqlite_master WHERE type='table' AND name=?;")
    stmt.bindText(name, at: 1)
    return stmt.step() == SQLITE_ROW
}

private func scalarInt64(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return 0 }
    return stmt.columnInt64(at: 0)
}

private func scalarText(_ handle: OpaquePointer, _ sql: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return "" }
    return stmt.columnText(at: 0)
}

private func scalarOptionalText(_ handle: OpaquePointer, _ sql: String) throws -> String? {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return nil }
    return stmt.columnOptionalText(at: 0)
}

private struct ItemRow {
    let exists: Bool
    let syncStatus: String
    let currentGeneration: String
}

private func queryItemRow(_ handle: OpaquePointer, objectId: String, vaultId: String) throws -> ItemRow {
    let stmt = try SQLiteStatement(db: handle,
        sql: "SELECT sync_status, current_generation FROM sync_items WHERE vault_id=? AND object_id=?;")
    stmt.bindText(vaultId, at: 1)
    stmt.bindText(objectId, at: 2)
    if stmt.step() == SQLITE_ROW {
        return ItemRow(exists: true,
                       syncStatus: stmt.columnText(at: 0),
                       currentGeneration: stmt.columnOptionalText(at: 1) ?? "")
    }
    return ItemRow(exists: false, syncStatus: "", currentGeneration: "")
}
