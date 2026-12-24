//
//  WalLegacyDeduplicationRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-144（R-7 收口·崩溃恢复族 D.2.1 双轨窗口）回归：SyncService.reconcileLegacyCounterpartResiduals
//  幂等清理 WAL phase='succeeded' 行对应的 legacy sync_queue 残留行（启动对账补扫）。
//
//  缺陷现场（triage 表方案 ①）：recordWALSuccess（WALQueue.swift:187）在 sync_v2.db 事务内提交
//  phase='succeeded' 后，事务之外调用 deleteLegacyCounterpart（WALQueue.swift:263/706）跨 db 文件
//  删 legacy sync_queue 对应项——两步非原子。崩溃恰落两步之间时：WAL 行已 succeeded（权威），
//  legacy sync_queue 行残留。flag 回切 false 后 legacy processQueueAsync 拾起残留行重复上传 →
//  远端已有（WAL 已成功）→ 412 Precondition Failed → 误 fork 冲突噪音。reconcile 为崩溃缝隙兜底。
//
//    T-1  种子=WAL phase='succeeded' + legacy sync_queue 同名残留（file_id==object_id 匹配键同源）
//         → reconcile 后残留被清；WAL succeeded 行零触碰；非 succeeded 行对应 legacy 行零误清（谓词隔离）
//    T-2  幂等：二次运行 no-op 不抛（SELECT 仍命中 WAL succeeded 但 legacy DELETE 0 命中空转；WAL 零写）
//    T-3  shared 单例空（syncDatabase/vaultId 任一 nil）→ guard 早返空转不崩
//
//  夹具参考：TombstoneCleanupRegression（makeService 范式+defer 清理三件套）+
//  NetworkRecoveryWALRegression（NetworkRecoveryStubNetwork 复用+scalar 助手+wld 前缀键空间隔离）。
//  SyncGenerationCommitter.commitGeneration 种 WAL 行后 raw UPDATE phase='succeeded'（绕开
//  recordWALSuccess 全路径以避开 deleteLegacyCounterpart 即时清理，精确复现崩溃缝隙残留态），
//  手工 INSERT legacy sync_queue 残留行（enqueuePersistent .upload fileId==objectId 匹配键同源）。
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
@testable import CloudDriveSync

private struct WalLegacyDeduplicationFailure: Error, CustomStringConvertible {
    let description: String
}

// Fixture for an already-accepted move while the upload confirmation is in
// flight. It proves only the captured stable owner and its current location;
// any unexpected identity or network operation is a test failure.
private final class WalLegacyReceiptVault: SyncVaultAccess {
    let vaultId: String?
    let isEncrypted = false
    let stableId: String
    let originalId: String
    let current: VirtualFileItem
    let acceptedSourcePath: String
    private(set) var reconciliations = 0

    init(vaultId: String, stableId: String, originalId: String, current: VirtualFileItem,
         acceptedSourcePath: String = "/before12.txt") {
        self.vaultId = vaultId
        self.stableId = stableId
        self.originalId = originalId
        self.current = current
        self.acceptedSourcePath = acceptedSourcePath
    }
    func uploadSourceStableIdentifier(for id: String) throws -> String? {
        id == current.id ? stableId : nil
    }
    func resolveItemIdentifier(_ id: String) throws -> String {
        guard id == stableId else { throw WalLegacyDeduplicationFailure(description: "T-12 unknown stable owner") }
        return current.id
    }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws {
        throw WalLegacyDeduplicationFailure(description: "T-12 receipt must supply the captured stable owner")
    }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem,
                              expectedSourceStableId: String?) throws -> UploadReconciliationResult {
        guard oldId == originalId, expectedSourceStableId == stableId,
              item.remotePath == acceptedSourcePath else {
            throw WalLegacyDeduplicationFailure(description: "T-12 receipt identity or accepted source path mismatch")
        }
        reconciliations += 1
        return UploadReconciliationResult(currentItem: current, didReconcile: true, sourceKeyReused: false)
    }
    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        throw WalLegacyDeduplicationFailure(description: "T-12 recovery must not resend upload")
    }
    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws {
        throw WalLegacyDeduplicationFailure(description: "T-12 unexpected network DELETE")
    }
    func deleteFromLocalDatabaseOnly(itemId: String) {}
    func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws {
        throw WalLegacyDeduplicationFailure(description: "T-12 unexpected network download")
    }
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem {
        throw WalLegacyDeduplicationFailure(description: "T-12 unexpected directory creation")
    }
}

// MARK: - scalar 助手（对齐 NetworkRecoveryWALRegression 范式，wld 前缀键空间隔离）

private func wldScalarInt64(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return 0 }
    return stmt.columnInt64(at: 0)
}

private func wldScalarText(_ handle: OpaquePointer, _ sql: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return "" }
    return stmt.columnText(at: 0)
}

private func wldScalarOptionalDouble(_ handle: OpaquePointer, _ sql: String) throws -> Double? {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return nil }
    return stmt.columnOptionalDouble(at: 0)
}

/// DEF-144 WAL↔legacy 残留幂等清理回归入口（由 main.swift 两处注册块调用）。
public func runWalLegacyDeduplicationRegressionTests() throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw WalLegacyDeduplicationFailure(description: description) }
        checks += 1
        print("  ✅ [WalLegacyDedup] PASSED: \(description)")
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🧹  Running WAL↔Legacy Deduplication Regressions (DEF-144)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // ── 夹具：临时根目录 + 每用例独立 vaultId 键空间隔离（#60）+ defer 清理三件套 ──
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-d144-wallegacy-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let payloadURL = root.appendingPathComponent("d144-payload.bin")
    try Data("DEF-144 wal legacy dedup payload".utf8).write(to: payloadURL)

    // makeService 对齐 TombstoneCleanupRegression：vault-scoped SyncService（init 打开 sync_v2.db+ensure 六表），
    // 独立 legacy OfflineSyncQueue（root 下每 vault 独立 db 文件），自动处理关闭+FP 通知关闭（纯 DB 测试）。
    func makeService(vault: String) throws -> SyncService {
        let queue = OfflineSyncQueue(queueURL: root.appendingPathComponent("legacy-\(vault).db"))
        let stub = NetworkRecoveryStubNetwork()
        return SyncService(vaultId: vault, queue: queue, networkMonitor: stub,
                           automaticallyProcessesQueue: false, notifiesFileProvider: false)
    }

    // ─────────────────────────────────────────────────────────────
    // T-1：种子=WAL phase='succeeded' + legacy sync_queue 同名残留 → reconcile 后残留被清
    //     缺陷现场精确复现：recordWALSuccess 事务提交 phase='succeeded' 后崩溃→deleteLegacyCounterpart
    //     未执行→legacy 残留。用 raw UPDATE 翻 phase 绕过 deleteLegacyCounterpart 即时清理。
    // ─────────────────────────────────────────────────────────────
    let vault1 = "vault-d144-t1-\(UUID().uuidString)"
    let dir1 = CloudDrivePaths.vaultDirectory(for: vault1)
    defer { try? FileManager.default.removeItem(at: dir1) }
    let obj1 = "obj-d144-t1-\(UUID().uuidString)"
    let svc1 = try makeService(vault: vault1)
    let committer1 = SyncGenerationCommitter(syncDatabase: svc1.syncDatabase!, vaultId: vault1)
    // ① commitGeneration 种 WAL 行（phase='committed'）+ sync_items + item_generations
    let r1 = try committer1.commitGeneration(
        payloadURL: payloadURL, objectId: obj1, parentId: nil,
        name: "t1.txt", isDirectory: false, remotePath: "/t1.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    // ② 手工 INSERT legacy sync_queue 残留行（file_id==object_id 匹配键同源，FP 调用方双写产物）
    let legacy1 = try svc1.queue.enqueuePersistent(
        .upload(fileId: obj1, localPath: payloadURL.path, remotePath: "/t1.txt"))
    try svc1.queue.linkLegacyItem(id: legacy1.id, toWALOperation: r1.operationId)
    // ③ raw UPDATE WAL phase='succeeded'（模拟 recordWALSuccess 事务提交后崩溃缝隙——
    //    不走 recordWALSuccess 全路径以避开 deleteLegacyCounterpart 即时清理，精确复现残留态）
    let walHandle1 = try svc1.syncDatabase!.getHandle()
    let succeedStmt = try SQLiteStatement(db: walHandle1, sql: """
        UPDATE sync_operations_wal
        SET phase = 'succeeded', retry_count = 0, next_retry_at = NULL,
            last_error_code = NULL, last_error_message = NULL, updated_at = ?
        WHERE operation_id = ? AND vault_id = ?;
        """)
    succeedStmt.bindDouble(Date().timeIntervalSince1970, at: 1)
    succeedStmt.bindText(r1.operationId, at: 2)
    succeedStmt.bindText(vault1, at: 3)
    try expect(succeedStmt.step() == SQLITE_DONE, "T-1 setup-a: WAL phase 翻 'succeeded'（崩溃缝隙态复现）")
    // legacy 探针：独立连接只读核验（匹配键 file_id==object_id）
    let legacyProbe1 = SQLiteConnection(dbPath: svc1.queue.persistenceURL)
    defer { legacyProbe1.close() }
    let legacyHandle1 = try legacyProbe1.getHandle()
    try expect(try wldScalarText(walHandle1,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(r1.operationId)';") == "succeeded",
        "T-1 pre-a: WAL 行 phase='succeeded'（远端已确认权威态）")
    try expect(try wldScalarInt64(legacyHandle1,
        "SELECT COUNT(*) FROM sync_queue WHERE file_id='\(obj1)';") == 1,
        "T-1 pre-b: legacy sync_queue 残留行存在（file_id==object_id 匹配键同源，崩溃缝隙未清理）")
    // 执行对账
    svc1.reconcileLegacyCounterpartResiduals()
    try expect(try wldScalarInt64(legacyHandle1,
        "SELECT COUNT(*) FROM sync_queue WHERE file_id='\(obj1)';") == 0,
        "T-1a: reconcile 后 legacy sync_queue 残留行被清（幂等 DELETE file_id=object_id）")
    try expect(try wldScalarText(walHandle1,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(r1.operationId)';") == "succeeded",
        "T-1b: WAL succeeded 行零触碰（reconcile 只清 legacy 不动权威 WAL）")
    // 对照组：非 succeeded 的 WAL 行对应的 legacy 行不被误清（WHERE phase='succeeded' 谓词隔离）
    let obj1Ctrl = "obj-d144-t1-ctrl-\(UUID().uuidString)"
    let r1Ctrl = try committer1.commitGeneration(
        payloadURL: payloadURL, objectId: obj1Ctrl, parentId: nil,
        name: "t1-ctrl.txt", isDirectory: false, remotePath: "/t1-ctrl.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let legacy1Ctrl = try svc1.queue.enqueuePersistent(
        .upload(fileId: obj1Ctrl, localPath: payloadURL.path, remotePath: "/t1-ctrl.txt"))
    try svc1.queue.linkLegacyItem(id: legacy1Ctrl.id, toWALOperation: r1Ctrl.operationId)
    // r1Ctrl 保持 phase='committed'（非 succeeded，reconcile 谓词不命中）
    try expect(try wldScalarText(walHandle1,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(r1Ctrl.operationId)';") == "committed",
        "T-1c pre: 对照组 WAL 行 phase='committed'（非 succeeded，谓词隔离验证锚）")
    svc1.reconcileLegacyCounterpartResiduals()
    try expect(try wldScalarInt64(legacyHandle1,
        "SELECT COUNT(*) FROM sync_queue WHERE file_id='\(obj1Ctrl)';") == 1,
        "T-1c: 非 succeeded WAL 行对应的 legacy 行零误清（WHERE phase='succeeded' 谓词隔离）")

    // ─────────────────────────────────────────────────────────────
    // T-2：幂等二次运行 no-op 不抛
    //     已清理行二次执行：SELECT 仍命中 WAL succeeded 但 legacy DELETE 0 命中→空转不报错；
    //     WAL 零写（reconcile 只读 SELECT WAL 不写）→ phase/updated_at 不变。
    // ─────────────────────────────────────────────────────────────
    let phaseBeforeT2 = try wldScalarText(walHandle1,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(r1.operationId)';")
    let updatedBeforeT2 = try wldScalarOptionalDouble(walHandle1,
        "SELECT updated_at FROM sync_operations_wal WHERE operation_id='\(r1.operationId)';")
    // 连跑两次（T-1 已清 obj1 残留，此处验证幂等空转不抛）
    svc1.reconcileLegacyCounterpartResiduals()
    svc1.reconcileLegacyCounterpartResiduals()
    try expect(try wldScalarInt64(legacyHandle1,
        "SELECT COUNT(*) FROM sync_queue WHERE file_id='\(obj1)';") == 0,
        "T-2a: 幂等二次运行 legacy 残留仍 0（DELETE 0 命中空转无副作用）")
    try expect(try wldScalarText(walHandle1,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(r1.operationId)';") == phaseBeforeT2,
        "T-2b: 幂等运行 WAL phase 不变（只读 SELECT 不写 WAL）")
    try expect(try wldScalarOptionalDouble(walHandle1,
        "SELECT updated_at FROM sync_operations_wal WHERE operation_id='\(r1.operationId)';") == updatedBeforeT2,
        "T-2c: 幂等运行 WAL updated_at 不变（reconcile 零写 WAL=无行更新）")

    // T-2d：旧镜像清完后，同对象/同路径的 legacy-only 后续上传没有 WAL 链接。
    // 旧实现 nextCreatedAt=nil 会无上界扫到并删除它；精确关联下必须保留。
    let legacyOnlyAfter1 = try svc1.queue.enqueuePersistent(
        .upload(fileId: obj1, localPath: payloadURL.path, remotePath: "/t1.txt"), expectedETag: "etag-local-only")
    svc1.reconcileLegacyCounterpartResiduals()
    try expect(try wldScalarInt64(legacyHandle1,
        "SELECT COUNT(*) FROM sync_queue WHERE id='\(legacyOnlyAfter1.id)';") == 1,
        "T-2d: nextCreatedAt=nil 的旧 succeeded WAL 不得删除 legacy-only 后续上传")

    // ─────────────────────────────────────────────────────────────
    // T-4：旧 createFile succeeded 与更新的同路径 modifyContent/legacy 共存。
    //     即时 recordWALSuccess 只能删除旧 operationId 的镜像；后续 reconcile 也不能补删新修改。
    //     新旧 upload 的 fileId/remotePath 完全相同，专门验证代次窗口而非仅靠类型/路径隔离。
    // ─────────────────────────────────────────────────────────────
    let obj4 = "obj-d144-t4-\(UUID().uuidString)"
    let old4 = try committer1.commitGeneration(
        payloadURL: payloadURL, objectId: obj4, parentId: nil,
        name: "t4.txt", isDirectory: false, remotePath: "/t4.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let oldLegacy4 = try svc1.queue.enqueuePersistent(
        .upload(fileId: obj4, localPath: payloadURL.path, remotePath: "/t4.txt"))
    try svc1.queue.linkLegacyItem(id: oldLegacy4.id, toWALOperation: old4.operationId)
    Thread.sleep(forTimeInterval: 0.01)
    let new4 = try committer1.commitGeneration(
        payloadURL: payloadURL, objectId: obj4, parentId: nil,
        name: "t4.txt", isDirectory: false, remotePath: "/t4.txt",
        operationType: "modifyContent", expectedBaseETag: "etag-v1", currentETag: "etag-v1")
    let newLegacy4 = try svc1.queue.enqueuePersistent(
        .upload(fileId: obj4, localPath: payloadURL.path, remotePath: "/t4.txt"), expectedETag: "etag-v1")
    try svc1.queue.linkLegacyItem(id: newLegacy4.id, toWALOperation: new4.operationId)
    let walQueue4 = SyncOperationsWALQueue(syncDatabase: svc1.syncDatabase!, vaultId: vault1, legacyQueue: svc1.queue)
    try walQueue4.recordWALSuccess(operationId: old4.operationId, objectId: obj4,
                                   generationId: old4.generationId, etag: "etag-v1")
    try expect(try wldScalarInt64(legacyHandle1,
        "SELECT COUNT(*) FROM sync_queue WHERE id='\(oldLegacy4.id)';") == 0,
        "T-4a: 即时清理仅删除旧 createFile operationId 的 legacy 对应项")
    try expect(try wldScalarInt64(legacyHandle1,
        "SELECT COUNT(*) FROM sync_queue WHERE id='\(newLegacy4.id)';") == 1,
        "T-4b: 同对象同路径的新 modifyContent legacy 不被旧成功回执误删")
    svc1.reconcileLegacyCounterpartResiduals()
    try expect(try wldScalarInt64(legacyHandle1,
        "SELECT COUNT(*) FROM sync_queue WHERE id='\(newLegacy4.id)';") == 1,
        "T-4c: 启动对账同样保留新 modifyContent legacy（两路径共用关联器）")
    try expect(try wldScalarText(walHandle1,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(new4.operationId)';") == "committed",
        "T-4d: 新 modifyContent WAL 仍为 committed，未被旧 succeeded 行消费")

    // ─────────────────────────────────────────────────────────────
    // T-5：真机现场形态——在线 move 直接写 succeeded 审计行（无 legacy move），
    //     随后新 modifyContent + download 入 legacy；对账不得凭 move.object_id 清空二者。
    // ─────────────────────────────────────────────────────────────
    let obj5 = "obj-d144-t5-\(UUID().uuidString)"
    _ = try committer1.commitGeneration(
        payloadURL: payloadURL, objectId: obj5, parentId: nil,
        name: "t5-before.txt", isDirectory: false, remotePath: "/t5-before.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    Thread.sleep(forTimeInterval: 0.01)
    _ = try committer1.commitMove(
        oldObjectId: obj5, newObjectId: obj5, parentId: nil,
        name: "t5-after.txt", isDirectory: false,
        sourcePath: "/t5-before.txt", targetPath: "/t5-after.txt",
        expectedBaseETag: nil, confirmed: true)
    Thread.sleep(forTimeInterval: 0.01)
    _ = try committer1.commitGeneration(
        payloadURL: payloadURL, objectId: obj5, parentId: nil,
        name: "t5-after.txt", isDirectory: false, remotePath: "/t5-after.txt",
        operationType: "modifyContent", expectedBaseETag: "etag-v1", currentETag: "etag-v1")
    let upload5 = try svc1.queue.enqueuePersistent(
        .upload(fileId: obj5, localPath: payloadURL.path, remotePath: "/t5-after.txt"), expectedETag: "etag-v1")
    let download5 = try svc1.queue.enqueuePersistent(
        .download(fileId: obj5, remotePath: "/t5-after.txt", localPath: payloadURL.path))
    svc1.reconcileLegacyCounterpartResiduals()
    try expect(try wldScalarInt64(legacyHandle1,
        "SELECT COUNT(*) FROM sync_queue WHERE id IN ('\(upload5.id)','\(download5.id)');") == 2,
        "T-5: 无 legacy 对应项的在线 move succeeded 不误删后续 upload/download")

    // ─────────────────────────────────────────────────────────────
    // T-6：离线上传返回新对象键时，sync_items/WAL/generation 同事务换键且回执可重放。
    //     预先建立目标镜像，覆盖“提供方/对账已 upsert 目标”而非仅空目标路径。
    // ─────────────────────────────────────────────────────────────
    let obj6 = "obj-d144-t6-old-\(UUID().uuidString)"
    let replacement6 = "obj-d144-t6-new-\(UUID().uuidString)"
    let old6 = try committer1.commitGeneration(
        payloadURL: payloadURL, objectId: obj6, parentId: nil,
        name: "before.txt", isDirectory: false, remotePath: "/before.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let successor6 = try committer1.commitGeneration(
        payloadURL: payloadURL, objectId: obj6, parentId: nil,
        name: "before.txt", isDirectory: false, remotePath: "/before.txt",
        operationType: "modifyContent", expectedBaseETag: "etag-old", currentETag: "etag-old")
    _ = try committer1.commitGeneration(
        payloadURL: payloadURL, objectId: replacement6, parentId: nil,
        name: "stale-target.txt", isDirectory: false, remotePath: "/stale-target.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let uploaded6 = VirtualFileItem(id: replacement6, name: "after.txt", isDirectory: false,
                                    size: 99, modifiedAt: Date(), parentId: "ROOT",
                                    remotePath: "/after.txt", etag: "etag-new")
    let walQueue6 = SyncOperationsWALQueue(syncDatabase: svc1.syncDatabase!, vaultId: vault1, legacyQueue: svc1.queue)
    try walQueue6.recordWALSuccess(operationId: old6.operationId, objectId: obj6,
                                   generationId: old6.generationId, etag: "etag-new",
                                   operationType: "createFile", replacement: uploaded6)
    try expect(try wldScalarInt64(walHandle1,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault1)' AND object_id IN ('\(obj6)','\(replacement6)');") == 1,
        "T-6a: 上传换键归并旧/目标 sync_items，最终仅保留新对象行")
    try expect(try wldScalarText(walHandle1,
        "SELECT name || '|' || remote_path || '|' || sync_status FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(replacement6)';") == "before.txt|/before.txt|localCommitted",
        "T-6b: 更新 dirty generation 存在时旧 replacement 不覆盖 name/path，sync_items 保持 localCommitted")
    try expect(try wldScalarInt64(walHandle1,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault1)' AND object_id='\(obj6)';") == 0
        && wldScalarInt64(walHandle1, "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vault1)' AND object_id='\(obj6)';") == 0,
        "T-6c: 后续 WAL 与全部 generation 不再引用旧对象键")
    try expect(try wldScalarText(walHandle1,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(old6.operationId)';") == "succeeded"
        && wldScalarText(walHandle1, "SELECT phase FROM sync_operations_wal WHERE operation_id='\(successor6.operationId)';") == "committed",
        "T-6d: 仅当前远端操作成功，后续修改保持 committed")
    try expect(try wldScalarInt64(walHandle1,
        "SELECT is_dirty FROM item_generations WHERE generation_id='\(old6.generationId)';") == 0
        && wldScalarInt64(walHandle1, "SELECT is_dirty FROM item_generations WHERE generation_id='\(successor6.generationId)';") == 1,
        "T-6d2: 仅本次 generation 确认清洁，更新 successor generation 仍 dirty")
    try walQueue6.recordWALSuccess(operationId: old6.operationId, objectId: obj6,
                                   generationId: old6.generationId, etag: "etag-new",
                                   operationType: "createFile", replacement: uploaded6)
    try expect(try wldScalarInt64(walHandle1,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(replacement6)';") == 1,
        "T-6e: completion receipt 重放换键幂等，无 PK/FK 冲突或重复行")

    // ─────────────────────────────────────────────────────────────
    // T-7：upload→move。旧上传只确认自己的 generation；活动 move 保留
    //     name/path/localCommitted，旧 replacement 不得回写。move 自己完成后才 synced。
    // ─────────────────────────────────────────────────────────────
    let obj7 = "obj-d144-t7-\(UUID().uuidString)"
    let old7 = try committer1.commitGeneration(
        payloadURL: payloadURL, objectId: obj7, parentId: nil,
        name: "before7.txt", isDirectory: false, remotePath: "/before7.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let move7 = try committer1.commitMove(
        oldObjectId: obj7, newObjectId: obj7, parentId: nil,
        name: "moved7.txt", isDirectory: false,
        sourcePath: "/before7.txt", targetPath: "/moved7.txt",
        expectedBaseETag: "etag-old-7", confirmed: false)
    let staleUpload7 = VirtualFileItem(
        id: obj7, name: "stale-upload7.txt", isDirectory: false,
        size: 1, modifiedAt: Date(timeIntervalSince1970: 1), parentId: "ROOT",
        remotePath: "/before7.txt", etag: "etag-old-7")
    try walQueue6.recordWALSuccess(
        operationId: old7.operationId, objectId: obj7,
        generationId: old7.generationId, etag: "etag-old-7",
        operationType: "createFile", replacement: staleUpload7)
    try expect(try wldScalarText(walHandle1,
        "SELECT name || '|' || remote_path || '|' || sync_status FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(obj7)';") == "moved7.txt|/moved7.txt|localCommitted",
        "T-7a: upload→move 时旧 replacement 不覆盖更新 name/path，活动 move 保持 localCommitted")
    try expect(try wldScalarText(walHandle1,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(move7.operationId)';") == "committed",
        "T-7b: 旧上传成功不消费后续 move WAL")
    let moved7 = VirtualFileItem(
        id: obj7, name: "moved7.txt", isDirectory: false,
        size: 99, modifiedAt: Date(), parentId: "ROOT",
        remotePath: "/moved7.txt", etag: "etag-moved-7")
    try walQueue6.recordWALSuccess(
        operationId: move7.operationId, objectId: obj7,
        generationId: move7.generationId, etag: "etag-moved-7",
        operationType: "move", replacement: moved7)
    try expect(try wldScalarText(walHandle1,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(obj7)';") == "synced",
        "T-7c: 后继 move 自己成功且无更新操作后才进入 synced")

    // ─────────────────────────────────────────────────────────────
    // T-8：真实双写在 commit lease 内持久化 WAL operationId→legacy UUID 链接。
    //     receipt 故障重放沿用该真实 ID；当前 mirror 不再被当作 successor，
    //     无后继时 metadata/WAL 均进入 terminal，重放不重复网络操作。
    // ─────────────────────────────────────────────────────────────
    let obj8 = "obj-d144-t8-\(UUID().uuidString)"
    let pair8 = try svc1.withJournalCommit { () throws -> (CommitReceipt, SyncQueueItem) in
        let wal = try committer1.commitGeneration(
            payloadURL: payloadURL, objectId: obj8, parentId: nil,
            name: "t8.txt", isDirectory: false, remotePath: "/t8.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        let mirror = try svc1.queue.enqueuePersistent(
            .upload(fileId: obj8, localPath: payloadURL.path, remotePath: "/t8.txt"), vaultId: vault1)
        return (wal, mirror)
    }
    let wal8 = pair8.0
    let mirror8 = pair8.1
    let metadata8 = FileMetadata(
        fileId: obj8, name: "t8.txt", parentId: "ROOT", isDirectory: false,
        syncStatus: .pendingUpload, localPath: payloadURL.path,
        remotePath: "/t8.txt", localModifiedAt: Date())
    try svc1.metadataStore.updateMetadataPersistent(metadata8)
    let linkedLegacy8 = try svc1.queue.legacyItemId(forWALOperation: wal8.operationId)
    try expect(linkedLegacy8 == mirror8.id && mirror8.id != wal8.operationId,
        "T-8a: 双写持久关联返回真实 legacy mirror UUID，而非 WAL operationId")
    let synthetic8 = SyncQueueItem(
        id: wal8.operationId,
        operation: .upload(fileId: obj8, localPath: payloadURL.path, remotePath: "/t8.txt"),
        vaultId: vault1)
    let completion8 = SyncWALCompletion(
        operationId: wal8.operationId, objectId: obj8,
        generationId: wal8.generationId, operationType: "createFile")
    svc1.journalFaultInjector = {
        if $0 == .completionMetadataWritten {
            throw WalLegacyDeduplicationFailure(description: "T-8 injected completion interruption")
        }
    }
    var interrupted8 = false
    do {
        _ = try svc1.commitCompletedOperation(
            synthetic8,
            result: SyncService.QueueResult(etag: "etag-t8", remotePath: "/t8.txt"),
            metadataFallback: metadata8, wal: completion8, legacyItemId: linkedLegacy8)
    } catch { interrupted8 = true }
    try expect(interrupted8, "T-8b: 注入 completion 故障以验证持久 receipt 重放")
    let persistedLegacy8 = try svc1.queue.pendingCommitEntries().compactMap { $0.receipt?.legacyItemId }.first
    try expect(persistedLegacy8 == mirror8.id && (try svc1.queue.hasCommitEntry(id: "completion:" + wal8.operationId)),
        "T-8c: 失败保留 receipt，且 receipt 内持久化真实 legacyItemId")
    try expect(try svc1.metadataStore.getMetadataPersistent(fileId: obj8)?.syncStatus == .synced,
        "T-8d: successorStatus 排除真实当前 mirror，无后继 metadata 为 synced 而非 pendingUpload")
    svc1.journalFaultInjector = nil
    try svc1.withJournalCommit {}
    try expect(try wldScalarInt64(legacyHandle1,
        "SELECT COUNT(*) FROM sync_queue WHERE id='\(mirror8.id)';") == 0
        && svc1.queue.legacyItemId(forWALOperation: wal8.operationId) == nil
        && !svc1.queue.pendingCommitEntries().contains { $0.id == "completion:\(wal8.operationId)" },
        "T-8e: 重放按真实 legacy ID 幂等完成 mirror/link/receipt，不残留重复上传")
    try expect(try wldScalarText(walHandle1,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(obj8)';") == "synced"
        && wldScalarText(walHandle1, "SELECT phase FROM sync_operations_wal WHERE operation_id='\(wal8.operationId)';") == "succeeded",
        "T-8f: 无后继完成后 WAL 与 sync_items 均进入正确 terminal 状态")

    // ─────────────────────────────────────────────────────────────
    // T-9：真实 legacy-only 在途 move（oldObjectId != newObjectId，sync_v2 未 commitMove）。
    //     原上传整对象 S→M，但外部 move 仍拥有 pending 状态，旧上传只合入位置与基线 ETag。
    // ─────────────────────────────────────────────────────────────
    let obj9 = "obj-d144-t9-source-\(UUID().uuidString)"
    let moved9 = "obj-d144-t9-moved-\(UUID().uuidString)"
    let upload9 = try committer1.commitGeneration(
        payloadURL: payloadURL, objectId: obj9, parentId: nil,
        name: "before9.txt", isDirectory: false, remotePath: "/before9.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let replacement9 = VirtualFileItem(
        id: moved9, name: "after9.txt", isDirectory: false,
        size: 109, modifiedAt: Date(), parentId: "ROOT",
        syncStatus: .pendingMove, remotePath: "/after9.txt", etag: "etag-upload-9")
    for attempt in 0..<2 {
        try walQueue6.recordWALSuccess(
            operationId: upload9.operationId, objectId: obj9,
            generationId: upload9.generationId, etag: "etag-upload-9",
            operationType: "createFile", replacement: replacement9,
            cleanupLegacyCounterpart: false, hasExternalSuccessor: true)
        try expect(try wldScalarText(walHandle1,
            "SELECT name || '|' || remote_path || '|' || sync_status || '|' || etag FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(moved9)';") == "after9.txt|/after9.txt|localCommitted|etag-upload-9"
            && wldScalarInt64(walHandle1, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(obj9)';") == 0,
            "T-9a.\(attempt): legacy-only S→M 保留 M 的位置与 localCommitted，仅合入上传 ETag")
        try expect(try wldScalarText(walHandle1,
            "SELECT object_id || '|' || phase FROM sync_operations_wal WHERE vault_id='\(vault1)' AND operation_id='\(upload9.operationId)';") == "\(moved9)|succeeded"
            && wldScalarText(walHandle1, "SELECT object_id || '|' || is_dirty FROM item_generations WHERE vault_id='\(vault1)' AND generation_id='\(upload9.generationId)';") == "\(moved9)|0",
            "T-9b.\(attempt): 普通换键完成原 O_U/G_U，crash replay 幂等")
    }

    // ─────────────────────────────────────────────────────────────
    // T-10：receipt 重放时 S 已复用。只允许 O_U/G_U 精确迁到 T；
    //     新 S 的 sync_items/O_N/G_N/lease 必须在首次完成与第二次重放后逐字段不变。
    // ─────────────────────────────────────────────────────────────
    let obj10 = "obj-d144-t10-source-\(UUID().uuidString)"
    let target10 = "obj-d144-t10-target-\(UUID().uuidString)"
    let old10 = try committer1.commitGeneration(
        payloadURL: payloadURL, objectId: obj10, parentId: nil,
        name: "old10.txt", isDirectory: false, remotePath: "/old10.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    Thread.sleep(forTimeInterval: 0.01)
    let new10 = try committer1.commitGeneration(
        payloadURL: payloadURL, objectId: obj10, parentId: nil,
        name: "new10.txt", isDirectory: false, remotePath: "/new10.txt",
        operationType: "modifyContent", expectedBaseETag: "new-base-10", currentETag: "new-base-10")
    let lease10 = "lease-d144-t10-\(UUID().uuidString)"
    let leaseStmt10 = try SQLiteStatement(db: walHandle1, sql: """
        INSERT INTO cache_leases(lease_id, vault_id, object_id, holder_component,
                                 lease_type, acquired_at, expires_at)
        VALUES (?, ?, ?, 'NewSourceWriter', 'write', 1, 9999999999);
        """)
    leaseStmt10.bindText(lease10, at: 1)
    leaseStmt10.bindText(vault1, at: 2)
    leaseStmt10.bindText(obj10, at: 3)
    try expect(leaseStmt10.step() == SQLITE_DONE, "T-10 setup: 新 S 持有独立 cache lease")
    let sourceState10 = try wldScalarText(walHandle1,
        "SELECT name || '|' || remote_path || '|' || sync_status || '|' || etag || '|' || current_generation || '|' || updated_at FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(obj10)';")
    let replacement10 = VirtualFileItem(
        id: target10, name: "confirmed10.txt", isDirectory: false,
        size: 110, modifiedAt: Date(), parentId: "ROOT",
        remotePath: "/confirmed10.txt", etag: "etag-old-10")
    for attempt in 0..<2 {
        try walQueue6.recordWALSuccess(
            operationId: old10.operationId, objectId: obj10,
            generationId: old10.generationId, etag: "etag-old-10",
            operationType: "createFile", replacement: replacement10,
            cleanupLegacyCounterpart: false, sourceKeyReused: true)
        try expect(try wldScalarText(walHandle1,
            "SELECT object_id || '|' || phase FROM sync_operations_wal WHERE vault_id='\(vault1)' AND operation_id='\(old10.operationId)';") == "\(target10)|succeeded"
            && wldScalarText(walHandle1, "SELECT object_id || '|' || is_dirty FROM item_generations WHERE vault_id='\(vault1)' AND generation_id='\(old10.generationId)';") == "\(target10)|0",
            "T-10a.\(attempt): 来源复用时仅 O_U/G_U 精确重关联并完成")
        try expect(try wldScalarText(walHandle1,
            "SELECT object_id || '|' || phase FROM sync_operations_wal WHERE vault_id='\(vault1)' AND operation_id='\(new10.operationId)';") == "\(obj10)|committed"
            && wldScalarText(walHandle1, "SELECT object_id || '|' || is_dirty || '|' || COALESCE(confirmed_at, -1) FROM item_generations WHERE vault_id='\(vault1)' AND generation_id='\(new10.generationId)';") == "\(obj10)|1|-1",
            "T-10b.\(attempt): 新 S 的 O_N/G_N 不被旧上传完成或清洁")
        try expect(try wldScalarText(walHandle1,
            "SELECT name || '|' || remote_path || '|' || sync_status || '|' || etag || '|' || current_generation || '|' || updated_at FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(obj10)';") == sourceState10
            && wldScalarText(walHandle1, "SELECT lease_id || '|' || object_id || '|' || holder_component FROM cache_leases WHERE vault_id='\(vault1)' AND lease_id='\(lease10)';") == "\(lease10)|\(obj10)|NewSourceWriter",
            "T-10c.\(attempt): 新 S 镜像与 lease 在首次完成及 replay 后完全不变")
        try expect(try wldScalarText(walHandle1,
            "SELECT name || '|' || remote_path || '|' || sync_status || '|' || etag FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(target10)';") == "confirmed10.txt|/confirmed10.txt|synced|etag-old-10",
            "T-10d.\(attempt): 原对象当前 T 独立恢复并进入 synced")
    }

    // ─────────────────────────────────────────────────────────────
    // T-11：legacy-only M 与更新的 O_2/G_2 并存。旧上传仍须合入 M 的
    //     name/parent/path，但新代次继续拥有 size/mtime/current_generation。
    // ─────────────────────────────────────────────────────────────
    let obj11 = "obj-d144-t11-source-\(UUID().uuidString)"
    let moved11 = "obj-d144-t11-moved-\(UUID().uuidString)"
    let upload11 = try committer1.commitGeneration(
        payloadURL: payloadURL, objectId: obj11, parentId: nil,
        name: "before11.txt", isDirectory: false, remotePath: "/before11.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    Thread.sleep(forTimeInterval: 0.01)
    let newer11 = try committer1.commitGeneration(
        payloadURL: payloadURL, objectId: obj11, parentId: nil,
        name: "before11.txt", isDirectory: false, remotePath: "/before11.txt",
        operationType: "modifyContent", expectedBaseETag: "base-11", currentETag: "base-11")
    let contentState11 = try wldScalarText(walHandle1,
        "SELECT size || '|' || local_modified_at || '|' || current_generation FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(obj11)';")
    let replacement11 = VirtualFileItem(
        id: moved11, name: "after11.txt", isDirectory: false,
        size: 11111, modifiedAt: Date(timeIntervalSince1970: 1234), parentId: "ROOT",
        syncStatus: .pendingMove, remotePath: "/after11.txt", etag: "etag-upload-11")
    for attempt in 0..<2 {
        try walQueue6.recordWALSuccess(
            operationId: upload11.operationId, objectId: obj11,
            generationId: upload11.generationId, etag: "etag-upload-11",
            operationType: "createFile", replacement: replacement11,
            cleanupLegacyCounterpart: false, hasExternalSuccessor: true)
        try expect(try wldScalarText(walHandle1,
            "SELECT name || '|' || remote_path || '|' || sync_status || '|' || etag FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(moved11)';") == "after11.txt|/after11.txt|localCommitted|etag-upload-11",
            "T-11a.\(attempt): 新代次存在时仍合入 legacy-only M 的位置并保留 pending 状态")
        try expect(try wldScalarText(walHandle1,
            "SELECT size || '|' || local_modified_at || '|' || current_generation FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(moved11)';") == contentState11
            && wldScalarText(walHandle1, "SELECT object_id || '|' || phase FROM sync_operations_wal WHERE vault_id='\(vault1)' AND operation_id='\(newer11.operationId)';") == "\(moved11)|committed"
            && wldScalarText(walHandle1, "SELECT object_id || '|' || is_dirty FROM item_generations WHERE vault_id='\(vault1)' AND generation_id='\(newer11.generationId)';") == "\(moved11)|1",
            "T-11b.\(attempt): O_2/G_2 内容所有权与 current_generation 不被旧上传覆盖")
    }

    // ─────────────────────────────────────────────────────────────
    // T-13：legacy-only S→M 后，用户在 M 上提交更新的 O_2/G_2。
    //     sync_v2 同时存在 S/M 双镜像；旧上传首次完成及 replay 都必须保留
    //     M 的 size/mtime/current_generation，同时合入位置与已确认基线 ETag。
    // ─────────────────────────────────────────────────────────────
    let obj13 = "obj-d144-t13-source-\(UUID().uuidString)"
    let moved13 = "obj-d144-t13-moved-\(UUID().uuidString)"
    let upload13 = try committer1.commitGeneration(
        payloadURL: payloadURL, objectId: obj13, parentId: nil,
        name: "before13.txt", isDirectory: false, remotePath: "/before13.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    Thread.sleep(forTimeInterval: 0.01)
    let newerPayload13 = root.appendingPathComponent("d144-t13-newer-payload.bin")
    try Data("T-13 newer content owned by M after the legacy-only move".utf8).write(to: newerPayload13)
    let newer13 = try committer1.commitGeneration(
        payloadURL: newerPayload13, objectId: moved13, parentId: nil,
        name: "after13.txt", isDirectory: false, remotePath: "/after13.txt",
        operationType: "modifyContent", expectedBaseETag: "base-13", currentETag: "base-13")
    let targetContentState13 = try wldScalarText(walHandle1,
        "SELECT size || '|' || local_modified_at || '|' || current_generation FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(moved13)';")
    try expect(targetContentState13.hasSuffix("|\(newer13.generationId)"),
        "T-13 setup: M 双镜像持有更新 O_2/G_2 的 current_generation")
    let replacement13 = VirtualFileItem(
        id: moved13, name: "after13.txt", isDirectory: false,
        size: 13, modifiedAt: Date(timeIntervalSince1970: 13), parentId: "ROOT",
        syncStatus: .pendingMove, remotePath: "/after13.txt", etag: "etag-upload-13")
    for attempt in 0..<2 {
        try walQueue6.recordWALSuccess(
            operationId: upload13.operationId, objectId: obj13,
            generationId: upload13.generationId, etag: "etag-upload-13",
            operationType: "createFile", replacement: replacement13,
            cleanupLegacyCounterpart: false, hasExternalSuccessor: true)
        try expect(try wldScalarText(walHandle1,
            "SELECT size || '|' || local_modified_at || '|' || current_generation FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(moved13)';") == targetContentState13
            && wldScalarInt64(walHandle1, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(obj13)';") == 0,
            "T-13a.\(attempt): S/M 双镜像合并且 M 的新代次内容所有权不丢失")
        try expect(try wldScalarText(walHandle1,
            "SELECT name || '|' || remote_path || '|' || sync_status || '|' || etag FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(moved13)';") == "after13.txt|/after13.txt|localCommitted|etag-upload-13",
            "T-13b.\(attempt): M 的位置、pending 状态和上传基线 ETag 正确合入")
        try expect(try wldScalarText(walHandle1,
            "SELECT object_id || '|' || phase FROM sync_operations_wal WHERE vault_id='\(vault1)' AND operation_id='\(newer13.operationId)';") == "\(moved13)|committed"
            && wldScalarText(walHandle1, "SELECT object_id || '|' || is_dirty FROM item_generations WHERE vault_id='\(vault1)' AND generation_id='\(newer13.generationId)';") == "\(moved13)|1"
            && wldScalarText(walHandle1, "SELECT object_id || '|' || phase FROM sync_operations_wal WHERE vault_id='\(vault1)' AND operation_id='\(upload13.operationId)';") == "\(moved13)|succeeded"
            && wldScalarText(walHandle1, "SELECT object_id || '|' || is_dirty FROM item_generations WHERE vault_id='\(vault1)' AND generation_id='\(upload13.generationId)';") == "\(moved13)|0",
            "T-13c.\(attempt): O_2/G_2 保持待上传，只有旧 O_U/G_U 被确认")
    }

    // ─────────────────────────────────────────────────────────────
    // T-12：WAL succeeded 已提交、legacy queue 尚未提交时崩溃。启动残留清理
    //     看见 completion receipt 必须保留 L_U；重放后 V_M 获得精确 ETag handoff。
    // ─────────────────────────────────────────────────────────────
    for verifiedOwner in [true, false] {
        // The nil-identity historical fixture is intentionally retained as a
        // negative case. Only the positive, exact stable-owner case may pass a
        // confirmed revision to its successor.
        let owner12: String? = verifiedOwner ? UUID().uuidString : nil
        let before12 = verifiedOwner ? "/before12.txt" : "/before12-unknown.txt"
        let after12 = verifiedOwner ? "/after12.txt" : "/after12-unknown.txt"
        let beforeName12 = String(before12.dropFirst())
        let afterName12 = String(after12.dropFirst())
        let obj12 = "obj-d144-t12-source-\(UUID().uuidString)"
        let moved12 = "obj-d144-t12-moved-\(UUID().uuidString)"
        let temporary12 = "obj-d144-t12-temporary-\(UUID().uuidString)"
        let pair12 = try svc1.withJournalCommit { () throws -> (CommitReceipt, SyncQueueItem) in
            let wal = try committer1.commitGeneration(
                payloadURL: payloadURL, objectId: obj12, parentId: nil,
                name: beforeName12, isDirectory: false, remotePath: before12,
                operationType: "createFile", expectedBaseETag: nil, currentETag: nil, sourceStableId: owner12)
            let mirror = try svc1.queue.enqueuePersistent(
                .upload(fileId: obj12, localPath: payloadURL.path, remotePath: before12), vaultId: vault1, sourceStableId: owner12)
            return (wal, mirror)
        }
        let wal12 = pair12.0
        let mirror12 = pair12.1
        let metadata12 = FileMetadata(
            fileId: obj12, name: beforeName12, parentId: "ROOT", isDirectory: false,
            syncStatus: .pendingUpload, localPath: payloadURL.path,
            remotePath: before12, size: 12, localModifiedAt: Date())
        try svc1.metadataStore.updateMetadataPersistent(metadata12)
        guard let claimed12 = try svc1.queue.claimItem(id: mirror12.id) else {
            throw WalLegacyDeduplicationFailure(description: "T-12 setup: cannot claim original upload")
        }
        svc1.metadataStore.moveMetadata(
            from: obj12, to: moved12, newParentId: "ROOT", newName: afterName12,
            newRemotePath: after12, fallbackStatus: .pendingMove)
        try expect(svc1.queue.updatePendingOperation(
            oldFileId: obj12, newFileId: moved12, newRemotePath: after12,
            newName: afterName12, newParentId: "ROOT", sourceRemotePath: before12),
            "T-12 setup: 在途上传保留 L_U 并创建 V_M")
        let move12 = try svc1.queue.itemsForFilePersistent(fileId: moved12)
        try expect(move12.count == 1 && move12[0].expectedETag == nil && move12[0].sourceStableId == owner12,
            "T-12 setup: V_M 初始没有已验证远端 revision，并保留接受身份")
        let beforeMoveMetadata12 = try svc1.metadataStore.getMetadataPersistent(fileId: moved12)
        let beforeMoveMirror12 = try wldScalarText(walHandle1, "SELECT name || '|' || remote_path || '|' || sync_status FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(moved12)';")
        let access12 = owner12.map { stable in
            WalLegacyReceiptVault(vaultId: vault1, stableId: stable, originalId: obj12,
                current: VirtualFileItem(id: moved12, name: afterName12, isDirectory: false,
                    size: 12, modifiedAt: Date(), parentId: "ROOT", syncStatus: .pendingMove,
                    localPath: payloadURL.path, remotePath: after12, etag: nil))
        }
        svc1.activeVFS = access12
        defer { svc1.activeVFS = nil }

        let confirmed12 = VirtualFileItem(
            id: temporary12, name: beforeName12, isDirectory: false,
            size: 12, modifiedAt: Date(), parentId: "ROOT",
            remotePath: before12, etag: "\"etag-t12\"")
        let synthetic12 = SyncQueueItem(id: wal12.operationId, operation: claimed12.operation, vaultId: vault1, sourceStableId: owner12)
        let completion12 = SyncWALCompletion(
            operationId: wal12.operationId, objectId: obj12,
            generationId: wal12.generationId, operationType: "createFile")
        svc1.journalFaultInjector = {
            if $0 == .completionWALWritten {
                throw WalLegacyDeduplicationFailure(description: "T-12 injected post-WAL/pre-queue interruption")
            }
        }
        var interrupted12 = false
        do {
            _ = try svc1.commitCompletedOperation(
                synthetic12,
                result: SyncService.QueueResult(etag: "\"etag-t12\"", remotePath: before12, replacement: confirmed12),
                metadataFallback: metadata12, wal: completion12, legacyItemId: mirror12.id, sourceStableId: owner12)
        } catch { interrupted12 = true }
        try expect(interrupted12
            && wldScalarText(walHandle1, "SELECT phase FROM sync_operations_wal WHERE operation_id='\(wal12.operationId)';") == "succeeded"
            && wldScalarInt64(legacyHandle1, "SELECT COUNT(*) FROM sync_queue WHERE id='\(mirror12.id)';") == 1
            && svc1.queue.hasCommitEntry(id: "completion:\(wal12.operationId)"),
            "T-12a: 故障缝隙保留 succeeded WAL、L_U 与 completion receipt")
        svc1.reconcileLegacyCounterpartResiduals()
        svc1.reconcileLegacyCounterpartResiduals()
        try expect(try wldScalarInt64(legacyHandle1, "SELECT COUNT(*) FROM sync_queue WHERE id='\(mirror12.id)';") == 1
            && svc1.queue.legacyItemId(forWALOperation: wal12.operationId) == mirror12.id,
            "T-12b: 启动残留清理不得先于 receipt 重放删除 L_U/link")
        svc1.journalFaultInjector = nil
        try svc1.withJournalCommit {}
        let recoveredMove12 = try svc1.queue.itemsForFilePersistent(fileId: moved12)
        try expect(recoveredMove12.count == 1 && recoveredMove12[0].sourceStableId == owner12
            && recoveredMove12[0].expectedETag == (verifiedOwner ? "\"etag-t12\"" : nil)
            && wldScalarInt64(legacyHandle1, "SELECT COUNT(*) FROM sync_queue WHERE id='\(mirror12.id)';") == 0
            && svc1.queue.legacyItemId(forWALOperation: wal12.operationId) == nil
            && !svc1.queue.pendingCommitEntries().contains { $0.id == "completion:\(wal12.operationId)" },
            verifiedOwner
                ? "T-12c: exact stable owner receives confirmed ETag; replay retires only L_U/link/receipt"
                : "T-12c-negative: legacy unknown identity never inherits revision; move intent remains durable")
        if let access12 {
            try expect(access12.reconciliations >= 2, "T-12c: original and replay both verify captured owner against moved identity")
        }
        let forensicMove12 = try svc1.metadataStore.getMetadataPersistent(fileId: moved12)
        let moveState12 = forensicMove12?.syncStatus
        let mirroredState12 = try wldScalarText(walHandle1, "SELECT name || '|' || remote_path || '|' || sync_status FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(moved12)';")
        if verifiedOwner {
            try expect(moveState12 == .pendingMove && mirroredState12 == "\(afterName12)|\(after12)|localCommitted",
                       "T-12d: exact owner move location/status retained (status=\(String(describing: moveState12)), mirror=\(mirroredState12))")
        } else {
            // Legacy moveMetadata deliberately retained the existing pending
            // metadata; it never generated a verified v2 owner for moved12.
            // A receipt without stable identity must not create or alter it.
            try expect(beforeMoveMetadata12 != nil && forensicMove12 == beforeMoveMetadata12 &&
                beforeMoveMirror12.isEmpty && mirroredState12 == beforeMoveMirror12,
                "T-12d-negative: unknown move owner metadata/mirror remain exactly as before receipt")
            try expect(try wldScalarText(walHandle1, "SELECT s.remote_path FROM sync_operations_wal w JOIN sync_items s ON s.object_id=w.object_id AND s.vault_id=w.vault_id WHERE w.operation_id='\(wal12.operationId)';") == before12,
                "T-12d-negative: confirmed upload stays at its own accepted source, not unknown move target")
        }
    }

    // ── T-12e: same path, distinct known owner, explicit dependency edge ──
    // The foreign MOVE must not be adopted by an upload receipt from another
    // stable identity even though the physical source matches and ordering
    // requires the later MOVE to wait for that upload.
    do {
        let sharedPath = "/t12-distinct-" + UUID().uuidString
        let foreignTarget = "/t12-foreign-" + UUID().uuidString
        let sourceOwner = UUID().uuidString, foreignOwner = UUID().uuidString
        let originalMetadata = FileMetadata(fileId: sharedPath, name: "accepted-source", parentId: "ROOT",
            isDirectory: false, syncStatus: .pendingUpload, localPath: payloadURL.path,
            remotePath: sharedPath, size: 12, localModifiedAt: Date())
        let foreignMetadata = FileMetadata(fileId: foreignTarget, name: "foreign-target", parentId: "ROOT",
            isDirectory: false, syncStatus: .pendingMove, remotePath: foreignTarget,
            size: 99, etag: "\"foreign-revision\"")
        try svc1.metadataStore.updateMetadataPersistent(originalMetadata)
        try svc1.metadataStore.updateMetadataPersistent(foreignMetadata)
        let upload = try svc1.queue.enqueuePersistent(.upload(fileId: sharedPath, localPath: payloadURL.path, remotePath: sharedPath),
            vaultId: vault1, sourceStableId: sourceOwner)
        let move = try svc1.queue.enqueuePersistent(.move(itemId: foreignTarget, sourceRemotePath: sharedPath, targetRemotePath: foreignTarget),
            expectedETag: "\"foreign-revision\"", vaultId: vault1, sourceStableId: foreignOwner)
        // The foreign move has independent accepted ownership but an overlapping
        // physical path; it must remain unclaimed until its predecessor retires.
        guard let claimed = try svc1.queue.claimItem(id: upload.id) else {
            throw WalLegacyDeduplicationFailure(description: "T-12e: original upload not ready")
        }
        try expect(try svc1.queue.claimItem(id: move.id) == nil, "T-12e: overlapping later MOVE waits for earlier upload")
        let confirmed = VirtualFileItem(id: sharedPath, name: originalMetadata.name, isDirectory: false,
            size: 12, modifiedAt: Date(), parentId: "ROOT", syncStatus: .pendingUpload,
            localPath: payloadURL.path, remotePath: sharedPath, etag: "\"source-confirmed\"")
        let access = WalLegacyReceiptVault(vaultId: vault1, stableId: sourceOwner, originalId: sharedPath,
            current: confirmed, acceptedSourcePath: sharedPath)
        svc1.activeVFS = access
        defer { svc1.activeVFS = nil }
        _ = try svc1.withJournalCommit {
            try svc1.commitCompletedOperation(claimed, result: SyncService.QueueResult(etag: "\"source-confirmed\"",
                remotePath: sharedPath, replacement: confirmed), metadataFallback: originalMetadata, sourceStableId: sourceOwner)
        }
        let foreignRows = try svc1.queue.itemsForFilePersistent(fileId: foreignTarget)
        try expect(foreignRows.count == 1 && foreignRows[0].id == move.id &&
            foreignRows[0].sourceStableId == foreignOwner && foreignRows[0].expectedETag == "\"foreign-revision\"" &&
            foreignRows[0].operation.remotePath == foreignTarget &&
            (try svc1.metadataStore.getMetadataPersistent(fileId: foreignTarget)) == foreignMetadata,
            "T-12e: same-path foreign owner MOVE and metadata remain byte-for-byte unchanged")
        let completed = try svc1.metadataStore.getMetadataPersistent(fileId: sharedPath)
        try expect(completed?.etag == "\"source-confirmed\"" && completed?.remotePath == sharedPath &&
            access.reconciliations == 1, "T-12e: receipt applies only to its own stable identity")
    }

    // ─────────────────────────────────────────────────────────────
    // T-14/T-15：S/M 双镜像合并时，M 的 conflict/pendingDelete 是后继
    //     所有权状态。旧上传只能确认自己的 O_U/G_U，不得提升 S 的旧镜像
    //     覆盖 M，也不得把冲突或删除意图翻回 synced/localCommitted。
    // ─────────────────────────────────────────────────────────────
    for protectedStatus in ["conflict", "pendingDelete"] {
        let caseId = protectedStatus == "conflict" ? "t14" : "t15"
        let source = "obj-d144-\(caseId)-source-\(UUID().uuidString)"
        let target = "obj-d144-\(caseId)-target-\(UUID().uuidString)"
        let oldUpload = try committer1.commitGeneration(
            payloadURL: payloadURL, objectId: source, parentId: nil,
            name: "before-\(caseId).txt", isDirectory: false,
            remotePath: "/before-\(caseId).txt", operationType: "createFile",
            expectedBaseETag: nil, currentETag: nil)
        Thread.sleep(forTimeInterval: 0.01)
        let targetPayload = root.appendingPathComponent("d144-\(caseId)-target-payload.bin")
        try Data("protected target content \(protectedStatus)".utf8).write(to: targetPayload)
        let targetGeneration = try committer1.commitGeneration(
            payloadURL: targetPayload, objectId: target, parentId: nil,
            name: "after-\(caseId).txt", isDirectory: false,
            remotePath: "/after-\(caseId).txt", operationType: "modifyContent",
            expectedBaseETag: "base-\(caseId)", currentETag: "base-\(caseId)")
        var successorOperationId = targetGeneration.operationId
        if protectedStatus == "conflict" {
            _ = try walQueue6.recordWALFailure(
                operationId: targetGeneration.operationId, errorMessage: "injected target conflict",
                conflict: true, isAuth: false, isPermanent: false, retryCount: 0)
        } else {
            successorOperationId = try committer1.commitDelete(
                objectId: target, parentId: nil, name: "after-\(caseId).txt",
                isDirectory: false, remotePath: "/after-\(caseId).txt",
                expectedBaseETag: "base-\(caseId)").operationId
        }
        let targetState = try wldScalarText(walHandle1, """
            SELECT name || '|' || COALESCE(parent_id, 'ROOT') || '|' || remote_path || '|' ||
                   size || '|' || local_modified_at || '|' || COALESCE(etag, '') || '|' ||
                   sync_status || '|' || COALESCE(current_generation, '')
            FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(target)';
            """)
        try expect(targetState.contains("|\(protectedStatus)|"),
            "\(caseId.uppercased()) setup: 目标镜像持有 \(protectedStatus) 后继状态")
        let replacement = VirtualFileItem(
            id: target, name: "after-\(caseId).txt", isDirectory: false,
            size: 1, modifiedAt: Date(timeIntervalSince1970: 1), parentId: "ROOT",
            syncStatus: .pendingMove, remotePath: "/after-\(caseId).txt",
            etag: "old-upload-must-not-own-target")
        for attempt in 0..<2 {
            try walQueue6.recordWALSuccess(
                operationId: oldUpload.operationId, objectId: source,
                generationId: oldUpload.generationId, etag: "old-upload-etag",
                operationType: "createFile", replacement: replacement,
                cleanupLegacyCounterpart: false)
            try expect(try wldScalarText(walHandle1, """
                SELECT name || '|' || COALESCE(parent_id, 'ROOT') || '|' || remote_path || '|' ||
                       size || '|' || local_modified_at || '|' || COALESCE(etag, '') || '|' ||
                       sync_status || '|' || COALESCE(current_generation, '')
                FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(target)';
                """) == targetState
                && wldScalarInt64(walHandle1, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(source)';") == 0,
                "\(caseId.uppercased())a.\(attempt): 合并保留 M 的完整 \(protectedStatus) 镜像且移除旧 S 镜像")
            try expect(try wldScalarText(walHandle1,
                "SELECT object_id || '|' || phase FROM sync_operations_wal WHERE vault_id='\(vault1)' AND operation_id='\(oldUpload.operationId)';") == "\(target)|succeeded"
                && wldScalarText(walHandle1, "SELECT object_id || '|' || is_dirty FROM item_generations WHERE vault_id='\(vault1)' AND generation_id='\(oldUpload.generationId)';") == "\(target)|0",
                "\(caseId.uppercased())b.\(attempt): 旧上传仅确认自己的 operation/generation")
            let expectedSuccessorPhase = protectedStatus == "conflict" ? "blocked" : "committed"
            try expect(try wldScalarText(walHandle1,
                "SELECT object_id || '|' || phase FROM sync_operations_wal WHERE vault_id='\(vault1)' AND operation_id='\(successorOperationId)';") == "\(target)|\(expectedSuccessorPhase)"
                && wldScalarText(walHandle1, "SELECT object_id FROM item_generations WHERE vault_id='\(vault1)' AND generation_id='\(targetGeneration.generationId)';") == target,
                "\(caseId.uppercased())c.\(attempt): M 的后继操作与内容代次保持原所有权")
            if protectedStatus == "pendingDelete" {
                try expect(try wldScalarInt64(walHandle1,
                    "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault1)' AND object_id='\(target)' AND remote_confirmed=0;") == 1,
                    "T-15d.\(attempt): 删除墓碑不被旧上传完成确认或移除")
            }
        }
    }

    // ─────────────────────────────────────────────────────────────
    // T-3：shared 单例空（syncDatabase/vaultId nil）→ 空转不崩
    //     shared singleton vaultId==nil + syncDatabase==nil → guard let db/vid 早返，无副作用无抛错。
    // ─────────────────────────────────────────────────────────────
    let shared = SyncService.shared
    try expect(shared.vaultId == nil, "T-3 pre-a: shared singleton vaultId==nil（未挂载态）")
    try expect(shared.syncDatabase == nil, "T-3 pre-b: shared singleton syncDatabase==nil（未打开 sync_v2.db）")
    // 空转调用：guard let db = syncDatabase, let vid = vaultId else { return } 早返（不抛不崩）
    shared.reconcileLegacyCounterpartResiduals()
    shared.reconcileLegacyCounterpartResiduals()  // 连跑二次确认稳定空转
    try expect(shared.vaultId == nil && shared.syncDatabase == nil,
        "T-3: shared 单例空转不崩（guard 早返，syncDatabase/vaultId 仍 nil 无副作用）")

    print("✅ WAL↔Legacy deduplication regressions: \(checks) checks passed")
}
