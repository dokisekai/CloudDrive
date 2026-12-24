//
//  IgnoreRulesWALReevaluationRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦岑
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.6.1.2「WAL 忽略规则重评估」回归测试套件
//
//  断言（蓝本 §6 T-1~T-17，静态 T-13/T-14 由 gatekeeper grep/diff 独立跑不入套件）：
//  - T-1: 6 行各 phase 夹具 + matcher 恒 true → 仅 committed→cancelled（D-09② sending 不触碰）
//  - T-2: name="debug.log" + matcher *.log → phase='cancelled' AND last_error_code='IGNORED_CANCELLED'
//  - T-3: DROP TABLE item_generations 破坏后续写步骤 → throw + 全部行保持 committed（learnings #60 原子性夹具）
//  - T-4: claimed sending 行 → 不变（D-09②）
//  - T-5/T-16: payload 文件存在 + sync_status='localCommitted' 未变 + generation 行 count 不变 + is_dirty=1（R-3 方案③）
//  - T-6: 连跑两次第二次返回 0 且状态不变（幂等）
//  - T-7: cancelled 行 + matcher 改 false → 仍 'cancelled'（D-09④ 不恢复）
//  - T-8: 双 SyncService（A/B）真实 NotificationCenter vault 事件 → A 取消 B 不动（顺带实证 🟢-1 过滤式）
//  - T-9: global 事件（vaultId=nil）→ A+B 各自取消
//  - T-10: DEF-151 冷启动兜底——lastReevaluatedAt==nil + matcher + committed 行 → processWALQueueAsync 入口取消
//  - T-11: DEF-151 漏事件兜底——lastIgnoreRulesChangedAt>lastReevaluatedAt → drain 兜底重跑 → 行 cancelled
//  - T-12: DEF-161 方案 B——loadGlobalRulesFromSettings(emitting: false)+显式 notify(nil)→计数==1
//          （对照 emitting=true 计数==2 实证双触发已消解）
//  - T-15: 真实 engine "logs/" 规则 + 密文 remotePath → file 行 cancelled ⟺ 明文 parent 链生效（learnings #62 生产参数形态）
//  - T-17: shared SyncService（vaultId:nil）→ vault-scoped 事件不收 + global 计数==1
//

import Foundation
import SQLite3
import CryptoKit
@testable import CloudDriveSync
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport
import CloudDriveVFS

private struct IgnoreRulesWALReevaluationFailure: Error, CustomStringConvertible {
    let description: String
    init(_ m: String) { self.description = m }
}

/// REQ001-D.6.1.2 WAL 重评估回归入口（由 main.swift 两处注册块调用，webdav-only 块 + 默认全量块）。
public func runIgnoreRulesWALReevaluationRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw IgnoreRulesWALReevaluationFailure(description) }
        checks += 1
        print("  ✅ [WALReevaluation] PASSED: \(description)")
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🗂  Running Ignore-Rules WAL Reevaluation Regressions (REQ001-D.6.1.2)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // ── 夹具 A：临时 sync_v2.db（对齐 WALSchedulingRegression 范式，T-1~T-7/T-15 直连接入）──
    let tmpRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("ignore-wal-reev-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpRoot) }

    let dbURL = tmpRoot.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    let payloadURL = tmpRoot.appendingPathComponent("reev-payload.bin")
    try Data("REQ001-D.6.1.2 WAL 重评估测试 payload — 你好世界".utf8).write(to: payloadURL)

    // vault 键空间隔离（learnings #60）：每组断言独立 vaultId，零互相污染。
    let prefix = "reev-\(UUID().uuidString.prefix(8))"
    let vaultT1 = "\(prefix)-t1"
    let vaultT2 = "\(prefix)-t2"
    let vaultT3 = "\(prefix)-t3"
    let vaultT4 = "\(prefix)-t4"
    let vaultT5 = "\(prefix)-t5"
    let vaultT6 = "\(prefix)-t6"
    let vaultT7 = "\(prefix)-t7"
    let vaultA = "\(prefix)-A"
    let vaultB = "\(prefix)-B"
    let vaultT10 = "\(prefix)-t10"
    let vaultT11 = "\(prefix)-t11"
    let vaultT12 = "\(prefix)-t12"
    let vaultT15 = "\(prefix)-t15"

    // SyncService 夹具先例=IgnoreRuleChangeEventRegression.swift:50（tmpRoot 内 metadata/queue 隔离真实 shared 目录）
    func makeSyncService(vaultId: String?, root: URL) -> SyncService {
        let dir = root.appendingPathComponent(vaultId ?? "shared-singleton")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return SyncService(
            vaultId: vaultId,
            metadataStore: SyncMetadataStore(metadataURL: dir.appendingPathComponent("metadata.json"), vaultId: vaultId),
            queue: OfflineSyncQueue(queueURL: dir.appendingPathComponent("queue.json")),
            automaticallyProcessesQueue: false,
            notifiesFileProvider: false
        )
    }

    // SyncService 实例 sync_v2.db 目录清理（UUID 前缀=唯一，不与他测试冲突）
    let serviceVaults = [vaultA, vaultB, vaultT10, vaultT11, vaultT12]
    defer {
        for vid in serviceVaults {
            try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vid))
        }
    }

    // 事件投递助手（真实 NotificationCenter 同步投递确定性；global=vaultIdKey 缺省）
    func postIgnoreRulesEvent(vaultId: String?) {
        var userInfo: [String: Any] = [
            IgnoreRuleEvent.scopeKey: vaultId == nil ? IgnoreRuleEvent.scopeGlobal : IgnoreRuleEvent.scopeVault,
            IgnoreRuleEvent.revisionKey: Date().timeIntervalSince1970
        ]
        if let vaultId { userInfo[IgnoreRuleEvent.vaultIdKey] = vaultId }
        NotificationCenter.default.post(name: .ignoreRulesDidChange, object: nil, userInfo: userInfo)
    }

    // 行相位读取助手（同一 connection 可见最新 WAL 写入）
    func phaseOf(_ operationId: String) throws -> String {
        try scalarText(handle,
            "SELECT phase FROM sync_operations_wal WHERE operation_id='\(operationId)';")
    }

    // ─────────────────────────────────────────────────────────────
    // T-1：6 行各 phase 夹具 + matcher 恒 true → 仅 committed→cancelled
    // ─────────────────────────────────────────────────────────────
    let committerT1 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT1)
    let queueT1 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT1)

    // committed（committer 直接产出）
    let rCommitted = try committerT1.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t1-committed-\(UUID().uuidString)", parentId: nil,
        name: "t1-committed.txt", isDirectory: false, remotePath: "/t1-committed.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    // sending（claimWAL CAS 领取）
    let rSending = try committerT1.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t1-sending-\(UUID().uuidString)", parentId: nil,
        name: "t1-sending.txt", isDirectory: false, remotePath: "/t1-sending.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    _ = try queueT1.claimWAL(operationId: rSending.operationId)
    // succeeded（claim + recordWALSuccess）
    let rSucceeded = try committerT1.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t1-succeeded-\(UUID().uuidString)", parentId: nil,
        name: "t1-succeeded.txt", isDirectory: false, remotePath: "/t1-succeeded.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    _ = try queueT1.claimWAL(operationId: rSucceeded.operationId)
    try queueT1.recordWALSuccess(operationId: rSucceeded.operationId, objectId: "obj-t1-succeeded",
                                 generationId: rSucceeded.generationId, etag: "etag-t1-succeeded")
    // failed（recordWALFailure permanent）
    let rFailed = try committerT1.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t1-failed-\(UUID().uuidString)", parentId: nil,
        name: "t1-failed.txt", isDirectory: false, remotePath: "/t1-failed.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    try queueT1.recordWALFailure(operationId: rFailed.operationId, errorMessage: "fixture permanent",
                                 conflict: false, isAuth: false, isPermanent: true, retryCount: 0)
    // blocked（recordWALFailure conflict）
    let rBlocked = try committerT1.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t1-blocked-\(UUID().uuidString)", parentId: nil,
        name: "t1-blocked.txt", isDirectory: false, remotePath: "/t1-blocked.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    try queueT1.recordWALFailure(operationId: rBlocked.operationId, errorMessage: "fixture conflict",
                                 conflict: true, isAuth: false, isPermanent: false, retryCount: 0)
    // cancelled（直接 SQL UPDATE 终态夹具）
    let rCancelled = try committerT1.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t1-cancelled-\(UUID().uuidString)", parentId: nil,
        name: "t1-cancelled.txt", isDirectory: false, remotePath: "/t1-cancelled.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    try execSQL(handle, "UPDATE sync_operations_wal SET phase='cancelled' WHERE operation_id='\(rCancelled.operationId)';")

    // 夹具相位自检（T-1 前置正确性）
    try expect(try phaseOf(rCommitted.operationId) == "committed", "T-1-fixture: committed 行相位正确")
    try expect(try phaseOf(rSending.operationId) == "sending", "T-1-fixture: sending 行相位正确")
    try expect(try phaseOf(rSucceeded.operationId) == "succeeded", "T-1-fixture: succeeded 行相位正确")
    try expect(try phaseOf(rFailed.operationId) == "failed", "T-1-fixture: failed 行相位正确")
    try expect(try phaseOf(rBlocked.operationId) == "blocked", "T-1-fixture: blocked 行相位正确")
    try expect(try phaseOf(rCancelled.operationId) == "cancelled", "T-1-fixture: cancelled 行相位正确")

    let cancelledT1 = try queueT1.reevaluateCommittedWAL(vaultId: vaultT1, shouldIgnore: { _, _, _, _ in true })
    try expect(cancelledT1 == 1, "T-1a: matcher 恒 true 时仅 committed 行被取消（count==1，实测 \(cancelledT1 ?? -1)）")
    try expect(try phaseOf(rCommitted.operationId) == "cancelled", "T-1b: committed → cancelled")
    try expect(try phaseOf(rSending.operationId) == "sending", "T-1c: sending 不触碰（D-09② 在途上传不中断）")
    try expect(try phaseOf(rSucceeded.operationId) == "succeeded", "T-1d: succeeded 终态不触碰")
    try expect(try phaseOf(rFailed.operationId) == "failed", "T-1e: failed 终态不触碰")
    try expect(try phaseOf(rBlocked.operationId) == "blocked", "T-1f: blocked 终态不触碰")
    try expect(try phaseOf(rCancelled.operationId) == "cancelled", "T-1g: cancelled 终态保持")

    // ─────────────────────────────────────────────────────────────
    // T-2：name="debug.log" + matcher *.log → cancelled + last_error_code='IGNORED_CANCELLED'
    // ─────────────────────────────────────────────────────────────
    let committerT2 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT2)
    let queueT2 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT2)
    let objT2 = "obj-t2-\(UUID().uuidString)"
    let rT2 = try committerT2.commitGeneration(
        payloadURL: payloadURL, objectId: objT2, parentId: nil,
        name: "debug.log", isDirectory: false, remotePath: "/debug.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let cancelledT2 = try queueT2.reevaluateCommittedWAL(vaultId: vaultT2,
        shouldIgnore: { _, name, _, _ in name.hasSuffix(".log") })
    try expect(cancelledT2 == 1, "T-2a: *.log matcher 命中 1 行")
    try expect(try phaseOf(rT2.operationId) == "cancelled", "T-2b: phase='cancelled'")
    try expect(try scalarText(handle,
        "SELECT last_error_code FROM sync_operations_wal WHERE operation_id='\(rT2.operationId)';"
    ) == "IGNORED_CANCELLED", "T-2c: last_error_code='IGNORED_CANCELLED'")

    // ─────────────────────────────────────────────────────────────
    // T-3（learnings #60 破坏后续写步骤型）：DROP TABLE item_generations → throw + 全部行保持 committed
    // ─────────────────────────────────────────────────────────────
    let committerT3 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT3)
    let queueT3 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT3)
    let rT3a = try committerT3.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t3-a-\(UUID().uuidString)", parentId: nil,
        name: "t3-a.log", isDirectory: false, remotePath: "/t3-a.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let rT3b = try committerT3.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t3-b-\(UUID().uuidString)", parentId: nil,
        name: "t3-b.log", isDirectory: false, remotePath: "/t3-b.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    // 破坏后续写步骤：命中行的 genStmt（UPDATE item_generations）prepare 必 throw
    try execSQL(handle, "DROP TABLE item_generations;")
    var t3Threw = false
    do {
        _ = try queueT3.reevaluateCommittedWAL(vaultId: vaultT3, shouldIgnore: { _, _, _, _ in true })
    } catch {
        t3Threw = true
    }
    try expect(t3Threw, "T-3a: item_generations 缺失 → reevaluate throw（prepareFailed 已亲验）")
    try expect(try phaseOf(rT3a.operationId) == "committed", "T-3b: 行 A 保持 committed（ROLLBACK 无半取消态）")
    try expect(try phaseOf(rT3b.operationId) == "committed", "T-3c: 行 B 保持 committed（withTransaction 整事务回滚）")
    // 恢复 schema 供后续测试（ensure IF NOT EXISTS 幂等重建缺失表）
    try SyncDatabaseSchema.ensure(on: connection)

    // ─────────────────────────────────────────────────────────────
    // T-4：claimed sending 行 → 不变（D-09②）
    // ─────────────────────────────────────────────────────────────
    let committerT4 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT4)
    let queueT4 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT4)
    let rT4 = try committerT4.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t4-\(UUID().uuidString)", parentId: nil,
        name: "t4.log", isDirectory: false, remotePath: "/t4.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    _ = try queueT4.claimWAL(operationId: rT4.operationId)
    let cancelledT4 = try queueT4.reevaluateCommittedWAL(vaultId: vaultT4, shouldIgnore: { _, _, _, _ in true })
    try expect(cancelledT4 == 0, "T-4a: sending 行非候选（count==0）")
    try expect(try phaseOf(rT4.operationId) == "sending", "T-4b: claimed sending 行保持不变（D-09②）")

    // ─────────────────────────────────────────────────────────────
    // T-5/T-16：R-3 方案③不删行不删文件不碰 sync_status——payload 存在 + 状态未变 + generation count/is_dirty
    // ─────────────────────────────────────────────────────────────
    let committerT5 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT5)
    let queueT5 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT5)
    let objT5 = "obj-t5-\(UUID().uuidString)"
    let rT5 = try committerT5.commitGeneration(
        payloadURL: payloadURL, objectId: objT5, parentId: nil,
        name: "t5.log", isDirectory: false, remotePath: "/t5.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let cancelledT5 = try queueT5.reevaluateCommittedWAL(vaultId: vaultT5, shouldIgnore: { _, _, _, _ in true })
    try expect(cancelledT5 == 1, "T-5a: 命中 1 行")
    try expect(FileManager.default.fileExists(atPath: payloadURL.path),
               "T-5b/T-16a: Payload 物理文件保留（R-3 方案③不删文件，清理由 D.6.1.3 引用计数驱动）")
    try expect(try scalarText(handle,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultT5)' AND object_id='\(objT5)';"
    ) == "localCommitted", "T-5c/T-16b: sync_status='localCommitted' 未变（方案③不碰 sync_status）")
    try expect(try scalarInt64(handle,
        "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vaultT5)' AND generation_id='\(rT5.generationId)';"
    ) == 1, "T-5d/T-16c: item_generations 行保留（count==1，不 DELETE）")
    try expect(try scalarInt64(handle,
        "SELECT is_dirty FROM item_generations WHERE vault_id='\(vaultT5)' AND generation_id='\(rT5.generationId)';"
    ) == 1, "T-5e/T-16d: generation is_dirty=1 标记（R-3 方案③）")

    // ─────────────────────────────────────────────────────────────
    // T-6：连跑两次——第二次返回 0 且状态不变（幂等，WHERE phase='committed' 精确等值二次零匹配）
    // ─────────────────────────────────────────────────────────────
    let committerT6 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT6)
    let queueT6 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT6)
    let rT6 = try committerT6.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t6-\(UUID().uuidString)", parentId: nil,
        name: "t6.log", isDirectory: false, remotePath: "/t6.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let firstT6 = try queueT6.reevaluateCommittedWAL(vaultId: vaultT6, shouldIgnore: { _, _, _, _ in true })
    try expect(firstT6 == 1, "T-6a: 第一次重评估取消 1 行")
    let secondT6 = try queueT6.reevaluateCommittedWAL(vaultId: vaultT6, shouldIgnore: { _, _, _, _ in true })
    try expect(secondT6 == 0, "T-6b: 第二次重评估返回 0（cancelled 终态零匹配，幂等）")
    try expect(try phaseOf(rT6.operationId) == "cancelled", "T-6c: 二次执行后相位不变")
    try expect(try scalarText(handle,
        "SELECT last_error_code FROM sync_operations_wal WHERE operation_id='\(rT6.operationId)';"
    ) == "IGNORED_CANCELLED", "T-6d: 二次执行后 last_error_code 不变")

    // ─────────────────────────────────────────────────────────────
    // T-7：cancelled 行 + matcher 改 false → 仍 'cancelled'（D-09④ 终态不恢复）
    // ─────────────────────────────────────────────────────────────
    let committerT7 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT7)
    let queueT7 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT7)
    let rT7 = try committerT7.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t7-\(UUID().uuidString)", parentId: nil,
        name: "t7.log", isDirectory: false, remotePath: "/t7.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    _ = try queueT7.reevaluateCommittedWAL(vaultId: vaultT7, shouldIgnore: { _, _, _, _ in true })
    try expect(try phaseOf(rT7.operationId) == "cancelled", "T-7a: 前置取消成功")
    let cancelledT7 = try queueT7.reevaluateCommittedWAL(vaultId: vaultT7, shouldIgnore: { _, _, _, _ in false })
    try expect(cancelledT7 == 0, "T-7b: matcher 改 false 后 count==0（无 committed 候选）")
    try expect(try phaseOf(rT7.operationId) == "cancelled",
               "T-7c: cancelled 终态不恢复 committed（D-09④，规则移除走 reconciliation 重新入队非复活）")

    // ─────────────────────────────────────────────────────────────
    // T-8：双 SyncService 真实 NotificationCenter vault 事件 → A 取消 B 不动（顺带实证 🟢-1 过滤式修复）
    // ─────────────────────────────────────────────────────────────
    let svcA = makeSyncService(vaultId: vaultA, root: tmpRoot)
    let svcB = makeSyncService(vaultId: vaultB, root: tmpRoot)
    svcA.ignoreRuleMatcher = { _, _, _, _ in true }
    svcB.ignoreRuleMatcher = { _, _, _, _ in true }
    svcA.ignoreRulesChangedHandler = { _ in svcA.reevaluateIgnoreRules(scope: vaultA) }
    svcB.ignoreRulesChangedHandler = { _ in svcB.reevaluateIgnoreRules(scope: vaultB) }

    guard let receiptA1 = try svcA.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-A1-\(UUID().uuidString)", parentId: nil,
        name: "A1.log", isDirectory: false, remotePath: "/A1.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
        throw IgnoreRulesWALReevaluationFailure("T-8 前置失败：svcA.commitGeneration 返回 nil（syncDatabase 未打开）")
    }
    guard let receiptB1 = try svcB.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-B1-\(UUID().uuidString)", parentId: nil,
        name: "B1.log", isDirectory: false, remotePath: "/B1.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
        throw IgnoreRulesWALReevaluationFailure("T-8 前置失败：svcB.commitGeneration 返回 nil")
    }
    let handleA = try svcA.syncDatabase!.getHandle()
    let handleB = try svcB.syncDatabase!.getHandle()

    postIgnoreRulesEvent(vaultId: vaultA)
    try expect(try scalarText(handleA,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(receiptA1.operationId)';"
    ) == "cancelled", "T-8a: vault 事件 vaultId=A → A 的 committed 行被取消")
    try expect(try scalarText(handleB,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(receiptB1.operationId)';"
    ) == "committed", "T-8b: B 不动（🟢-1 过滤式修复实证：他库 vault-scoped 事件被滤除）")

    // ─────────────────────────────────────────────────────────────
    // T-9：post global 事件（vaultId=nil）→ A+B 各自取消
    // ─────────────────────────────────────────────────────────────
    guard let receiptA2 = try svcA.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-A2-\(UUID().uuidString)", parentId: nil,
        name: "A2.log", isDirectory: false, remotePath: "/A2.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
        throw IgnoreRulesWALReevaluationFailure("T-9 前置失败：svcA.commitGeneration 返回 nil")
    }
    postIgnoreRulesEvent(vaultId: nil)
    try expect(try scalarText(handleA,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(receiptA2.operationId)';"
    ) == "cancelled", "T-9a: global 事件（vaultId=nil）→ A 的新行取消")
    try expect(try scalarText(handleB,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(receiptB1.operationId)';"
    ) == "cancelled", "T-9b: global 事件（vaultId=nil）→ B 的滞留行取消（global fan-out）")

    // ─────────────────────────────────────────────────────────────
    // T-10：DEF-151 冷启动兜底——lastReevaluatedAt==nil + matcher + committed 行 → drain 入口取消
    //       （全部取消后 nextReadyWAL=nil→无网络；recoverAbandoned 空 sending 早退、
    //         reconcileStaleTombstones 空墓碑早退已亲验无害）
    // ─────────────────────────────────────────────────────────────
    let svcT10 = makeSyncService(vaultId: vaultT10, root: tmpRoot)
    svcT10.ignoreRuleMatcher = { _, _, _, _ in true }
    guard let receiptT10 = try svcT10.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t10-\(UUID().uuidString)", parentId: nil,
        name: "t10.log", isDirectory: false, remotePath: "/t10.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
        throw IgnoreRulesWALReevaluationFailure("T-10 前置失败：svcT10.commitGeneration 返回 nil")
    }
    try expect(svcT10.lastReevaluatedAt == nil, "T-10-fixture: 冷启动 lastReevaluatedAt==nil（事件先于实例到达场景）")
    _ = await svcT10.processWALQueueAsync()
    let handleT10 = try svcT10.syncDatabase!.getHandle()
    try expect(try scalarText(handleT10,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(receiptT10.operationId)';"
    ) == "cancelled", "T-10a: drain 入口兜底重评估取消 committed 行（catch-up 语义）")
    try expect(svcT10.lastReevaluatedAt != nil, "T-10b: 成功重评估后 lastReevaluatedAt 已设（D-2 defer-retry 语义核心）")

    // ─────────────────────────────────────────────────────────────
    // T-11：DEF-151 漏事件兜底——lastIgnoreRulesChangedAt>lastReevaluatedAt → drain 兜底重跑 → cancelled
    // ─────────────────────────────────────────────────────────────
    let svcT11 = makeSyncService(vaultId: vaultT11, root: tmpRoot)
    var matcherT11Hits = false
    svcT11.ignoreRuleMatcher = { _, _, _, _ in matcherT11Hits }
    guard let receiptT11 = try svcT11.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t11-\(UUID().uuidString)", parentId: nil,
        name: "t11.log", isDirectory: false, remotePath: "/t11.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
        throw IgnoreRulesWALReevaluationFailure("T-11 前置失败：svcT11.commitGeneration 返回 nil")
    }
    // 先 matcher=false 跑一遍（设 lastReevaluatedAt=T0，零取消）
    svcT11.reevaluateIgnoreRules(scope: vaultT11)
    try expect(svcT11.lastReevaluatedAt != nil, "T-11-fixture-a: matcher=false 首跑成功设 T0")
    let handleT11 = try svcT11.syncDatabase!.getHandle()
    try expect(try scalarText(handleT11,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(receiptT11.operationId)';"
    ) == "committed", "T-11-fixture-b: matcher=false 首跑零取消，行保持 committed")
    // 严格时序隔离（Date 精度内 T1>T0）
    Thread.sleep(forTimeInterval: 0.05)
    svcT11.notifyIgnoreRulesChanged(vaultId: vaultT11)
    try expect(svcT11.lastIgnoreRulesChangedAt != nil, "T-11-fixture-c: notify 设 lastIgnoreRulesChangedAt=T1（T1>T0）")
    // matcher 改 true → drain 兜底比对 T1>T0 → 重跑取消
    matcherT11Hits = true
    _ = await svcT11.processWALQueueAsync()
    try expect(try scalarText(handleT11,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(receiptT11.operationId)';"
    ) == "cancelled", "T-11a: 漏事件兜底重跑取消 committed 行（lastIgnoreRulesChangedAt>lastReevaluatedAt 驱动）")

    // ─────────────────────────────────────────────────────────────
    // T-12：DEF-161 方案 B——emitting=false + 显式 notify(nil) → 计数==1；
    //       对照 emitting=true → 计数==2（实证双触发已消解）。
    //       defer 用 getGlobalPatterns() 快照 + applyGlobalRulesNonEmitting 恢复引擎零污染。
    // ─────────────────────────────────────────────────────────────
    let engine = IgnoreRuleEngine.shared
    let globalSnapshot = engine.getGlobalPatterns()
    var t12Count = 0
    let svcT12 = makeSyncService(vaultId: vaultT12, root: tmpRoot)
    svcT12.ignoreRulesChangedHandler = { _ in t12Count += 1 }
    // emitting=false：load 不发事件，显式 notify(nil)=唯一触发（FPExt L286 语义）
    engine.loadGlobalRulesFromSettings(emitting: false)
    svcT12.notifyIgnoreRulesChanged(vaultId: nil)
    try expect(t12Count == 1,
               "T-12a: emitting=false + 显式 notify(nil) → 计数==1（唯一触发点，双触发已消解，实测 \(t12Count)）")
    // emitting=true 对照：load 自身 post（计数+1）+ 显式 notify（计数+1）= 双触发实证
    t12Count = 0
    engine.loadGlobalRulesFromSettings(emitting: true)
    svcT12.notifyIgnoreRulesChanged(vaultId: nil)
    try expect(t12Count == 2,
               "T-12b: emitting=true 对照 → 计数==2（load 自 post + 显式 notify，实证 emitting=false 断裂必要性）")
    // 引擎恢复（非发射变体零 post，零污染后续测试）
    engine.applyGlobalRulesNonEmitting(globalSnapshot)

    // ─────────────────────────────────────────────────────────────
    // T-15（learnings #62 生产参数形态）：dir name="logs"（isDirectory=true）+ file name="secret.bin"
    //       parentId=dir、remotePath="/d/ABC/DEF"（密文形态），真实 engine vault 规则 "logs/"
    //       → file 行 cancelled ⟺ 明文 parent 链生效（密文 components 无 "logs" 不匹配；
    //         name="secret.bin" 不命中规则——纯路径判别，反证用 target_path 必 FAIL）
    // ─────────────────────────────────────────────────────────────
    engine.applyVaultRulesNonEmitting(vaultId: vaultT15, content: "logs/")
    let committerT15 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT15)
    let queueT15 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT15)
    let dirObjT15 = "obj-t15-dir-\(UUID().uuidString)"
    _ = try committerT15.commitGeneration(
        payloadURL: payloadURL, objectId: dirObjT15, parentId: nil,
        name: "logs", isDirectory: true, remotePath: "/d/ABC",
        operationType: "createDir", expectedBaseETag: nil, currentETag: nil)
    let fileObjT15 = "obj-t15-file-\(UUID().uuidString)"
    let rFileT15 = try committerT15.commitGeneration(
        payloadURL: payloadURL, objectId: fileObjT15, parentId: dirObjT15,
        name: "secret.bin", isDirectory: false, remotePath: "/d/ABC/DEF",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let engineMatcher: (String, String, Bool, String) -> Bool = { path, name, isDir, vid in
        engine.shouldIgnore(path: path, name: name, isDirectory: isDir, vaultId: vid)
    }
    let cancelledT15 = try queueT15.reevaluateCommittedWAL(vaultId: vaultT15, shouldIgnore: engineMatcher)
    try expect(cancelledT15 == 2,
               "T-15a: dir(logs 命中目录规则)+file 双行取消（count==2，实测 \(cancelledT15 ?? -1)）")
    try expect(try phaseOf(rFileT15.operationId) == "cancelled",
               "T-15b: file 行 cancelled ⟺ 明文 parent 链重构 path=\"logs/secret.bin\" 命中 " +
               "（密文 remotePath=/d/ABC/DEF components 无 \"logs\"、name=secret.bin 不命中——纯路径判别生效）")
    engine.applyVaultRulesNonEmitting(vaultId: vaultT15, content: "")

    // ─────────────────────────────────────────────────────────────
    // T-17：shared SyncService（vaultId:nil，自定义 metadata/queue URL 防真实 shared 目录写入）
    //       → 他库 vault-scoped 事件不收 + post global → 计数==1（🟢-1 过滤式 shared 仅收 global）
    // ─────────────────────────────────────────────────────────────
    var t17Count = 0
    let svcShared = makeSyncService(vaultId: nil, root: tmpRoot)
    svcShared.ignoreRulesChangedHandler = { _ in t17Count += 1 }
    postIgnoreRulesEvent(vaultId: "\(prefix)-other-vault")
    try expect(t17Count == 0, "T-17a: shared 实例不收他库 vault-scoped 事件（🟢-1 过滤式实测 \(t17Count)）")
    postIgnoreRulesEvent(vaultId: nil)
    try expect(t17Count == 1, "T-17b: shared 实例收 global 事件计数==1（实测 \(t17Count)）")

    // ─────────────────────────────────────────────────────────────
    // REQ001-D.6.1.3 回退测试（T-19~T-24）+ D.6.1.2 移交 2 缺口
    // 复用夹具 A（临时 sync_v2.db + payloadURL）；sha256Hex 计算 payload 寻址路径。
    // ─────────────────────────────────────────────────────────────

    let vaultT19 = "\(prefix)-t19"
    let vaultDirT19 = CloudDrivePaths.vaultDirectory(for: vaultT19)
    defer { try? FileManager.default.removeItem(at: vaultDirT19) }
    let vaultT20 = "\(prefix)-t20"
    let vaultDirT20 = CloudDrivePaths.vaultDirectory(for: vaultT20)
    defer { try? FileManager.default.removeItem(at: vaultDirT20) }
    let vaultT21 = "\(prefix)-t21"
    let vaultDirT21 = CloudDrivePaths.vaultDirectory(for: vaultT21)
    defer { try? FileManager.default.removeItem(at: vaultDirT21) }
    let vaultT22 = "\(prefix)-t22"
    let vaultDirT22 = CloudDrivePaths.vaultDirectory(for: vaultT22)
    defer { try? FileManager.default.removeItem(at: vaultDirT22) }
    let vaultT23 = "\(prefix)-t23"
    let vaultDirT23 = CloudDrivePaths.vaultDirectory(for: vaultT23)
    defer { try? FileManager.default.removeItem(at: vaultDirT23) }
    let vaultD2 = "\(prefix)-d2"
    let vaultDirD2 = CloudDrivePaths.vaultDirectory(for: vaultD2)
    defer { try? FileManager.default.removeItem(at: vaultDirD2) }

    // ─────────────────────────────────────────────────────────────
    // T-19：cancelled 行 + sync_items.etag 非空 → 回退 'synced' + generation DELETE
    // ─────────────────────────────────────────────────────────────
    do {
        let committerT19 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT19)
        let queueT19 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT19)
        let objT19 = "obj-t19-\(UUID().uuidString)"
        let payloadT19 = tmpRoot.appendingPathComponent("t19-payload-\(UUID().uuidString).bin")
        try Data("T-19 etag 非空回退 synced 测试".utf8).write(to: payloadT19)
        // currentETag="abc" → sync_items.etag="abc"（Committer insertItemRow L895 bindOptionalText）
        let rT19 = try committerT19.commitGeneration(
            payloadURL: payloadT19, objectId: objT19, parentId: nil,
            name: "t19.log", isDirectory: false, remotePath: "/t19.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: "abc")
        // D.6.1.2：标 cancelled（sync_status 仍 localCommitted，AD-86 R-7① 边界）
        _ = try queueT19.reevaluateCommittedWAL(vaultId: vaultT19, shouldIgnore: { _, _, _, _ in true })
        try expect(try phaseOf(rT19.operationId) == "cancelled", "T-19-fixture-a: WAL 已标 cancelled")
        try expect(try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultT19)' AND object_id='\(objT19)';"
        ) == "localCommitted", "T-19-fixture-b: sync_status 仍 localCommitted（D.6.1.2 不碰 sync_status）")
        // D.6.1.3：回退
        let revertedT19 = try queueT19.revertCancelledSyncStatus(vaultId: vaultT19)
        try expect(revertedT19 == 1, "T-19a: 回退处理 1 行（count==1，实测 \(revertedT19)）")
        try expect(try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultT19)' AND object_id='\(objT19)';"
        ) == "synced", "T-19b: etag 非空 → sync_status='synced'（R-3①，Committer:190 confirmed 先例）")
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vaultT19)' AND generation_id='\(rT19.generationId)';"
        ) == 0, "T-19c: generation 行已 DELETE（R-4① 解除引用）")
        try expect(try phaseOf(rT19.operationId) == "cancelled", "T-19d: WAL 行保留 cancelled（R-7① 审计链终态不删）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-20：cancelled 行 + sync_items.etag 空 → 回退 'localOnly' + generation DELETE
    // ─────────────────────────────────────────────────────────────
    do {
        let committerT20 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT20)
        let queueT20 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT20)
        let objT20 = "obj-t20-\(UUID().uuidString)"
        let payloadT20 = tmpRoot.appendingPathComponent("t20-payload-\(UUID().uuidString).bin")
        try Data("T-20 etag 空回退 localOnly 测试".utf8).write(to: payloadT20)
        // currentETag=nil → sync_items.etag=NULL（纯本地新建未上传）
        let rT20 = try committerT20.commitGeneration(
            payloadURL: payloadT20, objectId: objT20, parentId: nil,
            name: "t20.log", isDirectory: false, remotePath: "/t20.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vaultT20)' AND object_id='\(objT20)' AND etag IS NULL;"
        ) == 1, "T-20-fixture: sync_items.etag IS NULL（纯本地新建未上传）")
        _ = try queueT20.reevaluateCommittedWAL(vaultId: vaultT20, shouldIgnore: { _, _, _, _ in true })
        let revertedT20 = try queueT20.revertCancelledSyncStatus(vaultId: vaultT20)
        try expect(revertedT20 == 1, "T-20a: 回退处理 1 行")
        try expect(try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultT20)' AND object_id='\(objT20)';"
        ) == "localOnly", "T-20b: etag 空 → sync_status='localOnly'（R-3①，SyncStatus.swift:4 语义）")
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vaultT20)' AND generation_id='\(rT20.generationId)';"
        ) == 0, "T-20c: generation 行已 DELETE（R-4①）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-21：单引用 payload → 回退 DELETE generation 后引用计数==0 + 物理文件删除
    // ─────────────────────────────────────────────────────────────
    do {
        let contentT21 = Data("T-21 单引用 payload 回退后物理删除".utf8)
        let shaT21 = sha256Hex(contentT21)
        let shaPathT21 = SyncGenerationCommitter.payloadPath(forSha: shaT21, vaultId: vaultT21)
        let payloadT21 = tmpRoot.appendingPathComponent("t21-payload-\(UUID().uuidString).bin")
        try contentT21.write(to: payloadT21)
        let committerT21 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT21)
        let queueT21 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT21)
        let objT21 = "obj-t21-\(UUID().uuidString)"
        let rT21 = try committerT21.commitGeneration(
            payloadURL: payloadT21, objectId: objT21, parentId: nil,
            name: "t21.log", isDirectory: false, remotePath: "/t21.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        try expect(FileManager.default.fileExists(atPath: shaPathT21),
                   "T-21-fixture-a: sha256 payload 物理文件已创建（commitGeneration 复制）")
        _ = try queueT21.reevaluateCommittedWAL(vaultId: vaultT21, shouldIgnore: { _, _, _, _ in true })
        try expect(try committerT21.payloadReferenceCount(sha: shaT21, vaultId: vaultT21) == 1,
                   "T-21-fixture-b: 回退前引用计数==1（generation 行存在）")
        _ = try queueT21.revertCancelledSyncStatus(vaultId: vaultT21)
        try expect(try committerT21.payloadReferenceCount(sha: shaT21, vaultId: vaultT21) == 0,
                   "T-21a: 回退 DELETE generation 后引用计数==0（R-4① 解除引用）")
        try expect(!FileManager.default.fileExists(atPath: shaPathT21),
                   "T-21b: deletePayloadIfUnreferenced 物理删除 payload（count==0，R-5①）")
        // generation 行已删（T-19c 同型断言）
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vaultT21)' AND generation_id='\(rT21.generationId)';"
        ) == 0, "T-21c: generation 行已 DELETE")
    }

    // ─────────────────────────────────────────────────────────────
    // T-22：共享 payload 多行引用 → 回退 DELETE 其中一行 → 引用计数==1 + 物理文件保留
    // ─────────────────────────────────────────────────────────────
    do {
        let contentT22 = Data("T-22 共享 payload 不误删测试内容".utf8)
        let shaT22 = sha256Hex(contentT22)
        let shaPathT22 = SyncGenerationCommitter.payloadPath(forSha: shaT22, vaultId: vaultT22)
        let payloadT22 = tmpRoot.appendingPathComponent("t22-payload-\(UUID().uuidString).bin")
        try contentT22.write(to: payloadT22)
        let committerT22 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT22)
        let queueT22 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT22)
        // 两文件同内容（同 sha256）→ 共享 payload 物理文件
        let objT22a = "obj-t22-a-\(UUID().uuidString)"
        let rT22a = try committerT22.commitGeneration(
            payloadURL: payloadT22, objectId: objT22a, parentId: nil,
            name: "t22-a.log", isDirectory: false, remotePath: "/t22-a.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        let objT22b = "obj-t22-b-\(UUID().uuidString)"
        let rT22b = try committerT22.commitGeneration(
            payloadURL: payloadT22, objectId: objT22b, parentId: nil,
            name: "t22-b.log", isDirectory: false, remotePath: "/t22-b.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        try expect(try committerT22.payloadReferenceCount(sha: shaT22, vaultId: vaultT22) == 2,
                   "T-22-fixture-a: 两 generation 行引用同一 sha → count==2")
        // 只取消 a 行（matcher 只匹配 "t22-a.log"），b 行保持 committed
        _ = try queueT22.reevaluateCommittedWAL(vaultId: vaultT22,
            shouldIgnore: { _, name, _, _ in name == "t22-a.log" })
        try expect(try phaseOf(rT22a.operationId) == "cancelled", "T-22-fixture-b: a 行已 cancelled")
        try expect(try phaseOf(rT22b.operationId) == "committed", "T-22-fixture-c: b 行保持 committed（未匹配规则）")
        // 回退——仅处理 cancelled 行（a），DELETE a 的 generation，b 的 generation 保留
        let revertedT22 = try queueT22.revertCancelledSyncStatus(vaultId: vaultT22)
        try expect(revertedT22 == 1, "T-22a: 回退仅处理 1 行 cancelled（a 行，实测 \(revertedT22)）")
        try expect(try committerT22.payloadReferenceCount(sha: shaT22, vaultId: vaultT22) == 1,
                   "T-22b: 回退后引用计数==1（b 行 generation 仍引用，共享 payload 不误删）")
        try expect(FileManager.default.fileExists(atPath: shaPathT22),
                   "T-22c: 物理文件仍存在（deletePayloadIfUnreferenced count>0 守卫生效，R-5①）")
        // a 的 generation 已删，b 的 generation 保留
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vaultT22)' AND generation_id='\(rT22a.generationId)';"
        ) == 0, "T-22d: a 行 generation 已 DELETE")
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vaultT22)' AND generation_id='\(rT22b.generationId)';"
        ) == 1, "T-22e: b 行 generation 保留（未 cancelled，回退不触碰）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-23：幂等二次执行零副作用（§4.5）
    // ─────────────────────────────────────────────────────────────
    do {
        let committerT23 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT23)
        let queueT23 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT23)
        let objT23 = "obj-t23-\(UUID().uuidString)"
        let payloadT23 = tmpRoot.appendingPathComponent("t23-payload-\(UUID().uuidString).bin")
        try Data("T-23 幂等二次执行零副作用".utf8).write(to: payloadT23)
        let rT23 = try committerT23.commitGeneration(
            payloadURL: payloadT23, objectId: objT23, parentId: nil,
            name: "t23.log", isDirectory: false, remotePath: "/t23.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: "etag-t23")
        _ = try queueT23.reevaluateCommittedWAL(vaultId: vaultT23, shouldIgnore: { _, _, _, _ in true })
        let firstT23 = try queueT23.revertCancelledSyncStatus(vaultId: vaultT23)
        try expect(firstT23 == 1, "T-23a: 第一次回退处理 1 行")
        let statusAfterFirst = try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultT23)' AND object_id='\(objT23)';")
        let genCountAfterFirst = try scalarInt64(handle,
            "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vaultT23)' AND generation_id='\(rT23.generationId)';")
        // 第二次回退——cancelled WAL 行保留（R-7①）→ SELECT 仍命中，但 UPDATE/DELETE 幂等无副作用
        let secondT23 = try queueT23.revertCancelledSyncStatus(vaultId: vaultT23)
        let statusAfterSecond = try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultT23)' AND object_id='\(objT23)';")
        let genCountAfterSecond = try scalarInt64(handle,
            "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vaultT23)' AND generation_id='\(rT23.generationId)';")
        try expect(statusAfterFirst == statusAfterSecond,
                   "T-23b: 二次执行 sync_status 不变（幂等，\(statusAfterFirst)→\(statusAfterSecond)）")
        try expect(genCountAfterFirst == genCountAfterSecond,
                   "T-23c: 二次执行 generation count 不变（无多余 DELETE，\(genCountAfterFirst)→\(genCountAfterSecond)）")
        try expect(genCountAfterSecond == 0, "T-23d: generation 行仍为 0（首次已删，二次不重建）")
        try expect(try phaseOf(rT23.operationId) == "cancelled", "T-23e: WAL 行保留 cancelled（R-7①）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-24：崩溃恢复补做（DEF-151 兜底）——cancelled 行 + sync_status 仍 localCommitted
    //       （模拟 D.6.1.2 已跑但 D.6.1.3 回退前崩溃）→ processWALQueueAsync 兜底补做回退
    // ─────────────────────────────────────────────────────────────
    do {
        let vaultT24 = "\(prefix)-t24"
        let svcT24 = makeSyncService(vaultId: vaultT24, root: tmpRoot)
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vaultT24)) }
        svcT24.ignoreRuleMatcher = { _, _, _, _ in true }
        let objT24 = "obj-t24-\(UUID().uuidString)"
        guard let receiptT24 = try svcT24.commitGeneration(
            payloadURL: payloadURL, objectId: objT24, parentId: nil,
            name: "t24.log", isDirectory: false, remotePath: "/t24.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
            throw IgnoreRulesWALReevaluationFailure("T-24 前置失败：svcT24.commitGeneration 返回 nil")
        }
        let handleT24 = try svcT24.syncDatabase!.getHandle()
        // 模拟 D.6.1.2 标 cancelled（直接 SQL，模拟崩溃前 D.6.1.2 已跑但 D.6.1.3 回退未跑）
        try execSQL(handleT24,
            "UPDATE sync_operations_wal SET phase='cancelled', last_error_code='IGNORED_CANCELLED' WHERE operation_id='\(receiptT24.operationId)';")
        try expect(try scalarText(handleT24,
            "SELECT phase FROM sync_operations_wal WHERE operation_id='\(receiptT24.operationId)';") == "cancelled",
            "T-24-fixture-a: WAL 行已 cancelled（模拟 D.6.1.2 已跑）")
        try expect(try scalarText(handleT24,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultT24)' AND object_id='\(objT24)';"
        ) == "localCommitted", "T-24-fixture-b: sync_status 仍 localCommitted（模拟崩溃前回退未跑）")
        try expect(try scalarInt64(handleT24,
            "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vaultT24)' AND generation_id='\(receiptT24.generationId)';"
        ) == 1, "T-24-fixture-c: generation 行仍存在（模拟崩溃前回退未跑）")
        // 冷启动 lastReevaluatedAt==nil → DEF-151 兜底触发 reevaluateIgnoreRules
        try expect(svcT24.lastReevaluatedAt == nil, "T-24-fixture-d: 冷启动 lastReevaluatedAt==nil")
        _ = await svcT24.processWALQueueAsync()
        // DEF-151 路径：reevaluateIgnoreRules → reevaluateCommittedWAL（返回 0，无 committed 行）
        //   → revert（补做处理滞留 cancelled 行）
        try expect(try scalarText(handleT24,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultT24)' AND object_id='\(objT24)';"
        ) == "localOnly", "T-24a: 崩溃恢复补做→sync_status 回退 'localOnly'（etag 空，R-3①）")
        try expect(try scalarInt64(handleT24,
            "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vaultT24)' AND generation_id='\(receiptT24.generationId)';"
        ) == 0, "T-24b: 崩溃恢复补做→generation 行 DELETE（R-4①）")
        try expect(try scalarText(handleT24,
            "SELECT phase FROM sync_operations_wal WHERE operation_id='\(receiptT24.operationId)';") == "cancelled",
            "T-24c: WAL 行保留 cancelled（R-7①，崩溃恢复不改终态）")
    }

    // ─────────────────────────────────────────────────────────────
    // D-6.1.2 移交缺口 D-2：lease-busy defer——reevaluateCommittedWAL 返回 nil 时回退不执行
    // ─────────────────────────────────────────────────────────────
    do {
        let committerD2 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultD2)
        let queueD2 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultD2)
        let objD2 = "obj-d2-\(UUID().uuidString)"
        let payloadD2 = tmpRoot.appendingPathComponent("d2-payload-\(UUID().uuidString).bin")
        try Data("D-2 lease-busy defer 测试".utf8).write(to: payloadD2)
        let rD2 = try committerD2.commitGeneration(
            payloadURL: payloadD2, objectId: objD2, parentId: nil,
            name: "d2.log", isDirectory: false, remotePath: "/d2.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: "etag-d2")
        // D.6.1.2：标 cancelled
        _ = try queueD2.reevaluateCommittedWAL(vaultId: vaultD2, shouldIgnore: { _, _, _, _ in true })
        try expect(try phaseOf(rD2.operationId) == "cancelled", "D-2-fixture: WAL 已 cancelled")
        // 获取 blocking lease（复用 acquireConsumerLease 同一 consumer.lock，legacyQueue=nil → dbPath 派生）
        let lockURL = connection.dbPath.appendingPathExtension("consumer.lock")
        guard let blockingLease = try SyncFileLease(url: lockURL, nonBlocking: true) else {
            throw IgnoreRulesWALReevaluationFailure("D-2 fixture: 无法获取 blocking lease")
        }
        // lease busy → reevaluateCommittedWAL 返回 nil（deferred）→ 模拟 reevaluateIgnoreRules 的 guard return
        let cancelledD2 = try queueD2.reevaluateCommittedWAL(vaultId: vaultD2, shouldIgnore: { _, _, _, _ in true })
        try expect(cancelledD2 == nil, "D-2a: lease busy → reevaluateCommittedWAL 返回 nil（deferred）")
        // nil 返回路径下回退不执行——sync_status 仍 localCommitted，generation 行不变
        try expect(try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultD2)' AND object_id='\(objD2)';"
        ) == "localCommitted", "D-2b: lease busy 时回退不执行→sync_status 仍 localCommitted")
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vaultD2)' AND generation_id='\(rD2.generationId)';"
        ) == 1, "D-2c: lease busy 时回退不执行→generation 行仍存在（无 DELETE）")
        // 释放 lease 后重入→reevaluateCommittedWAL 返回 0（无 committed）→ 非nil→调用回退
        blockingLease.release()
        let cancelledD2b = try queueD2.reevaluateCommittedWAL(vaultId: vaultD2, shouldIgnore: { _, _, _, _ in true })
        try expect(cancelledD2b == 0, "D-2d: lease 释放后重入→reevaluateCommittedWAL 返回 0（无 committed 行）")
        let revertedD2 = try queueD2.revertCancelledSyncStatus(vaultId: vaultD2)
        try expect(revertedD2 == 1, "D-2e: lease 释放后重入→回退执行（处理 1 行 cancelled）")
        try expect(try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultD2)' AND object_id='\(objD2)';"
        ) == "synced", "D-2f: 回退后 sync_status='synced'（etag='etag-d2' 非空，R-3①）")
    }

    // ─────────────────────────────────────────────────────────────
    // D-6.1.2 移交缺口：scheduleIgnoreRuleReevaluation 异步断言
    // 断言 ignoreRuleRevalQueue.async 串行队列异步派发→reevaluateIgnoreRules→
    //   reevaluateCommittedWAL（返回非 nil）+ revert 接线点（D.6.1.3）
    // ─────────────────────────────────────────────────────────────
    do {
        let vaultAsync = "\(prefix)-async"
        let svcAsync = makeSyncService(vaultId: vaultAsync, root: tmpRoot)
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vaultAsync)) }
        svcAsync.ignoreRuleMatcher = { _, _, _, _ in true }
        // handler 经 scheduleIgnoreRuleReevaluation 异步派发（非直调 reevaluateIgnoreRules）
        svcAsync.ignoreRulesChangedHandler = { _ in svcAsync.scheduleIgnoreRuleReevaluation(scope: vaultAsync) }
        let objAsync = "obj-async-\(UUID().uuidString)"
        guard let receiptAsync = try svcAsync.commitGeneration(
            payloadURL: payloadURL, objectId: objAsync, parentId: nil,
            name: "async.log", isDirectory: false, remotePath: "/async.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
            throw IgnoreRulesWALReevaluationFailure("async fixture: commitGeneration 返回 nil")
        }
        let handleAsync = try svcAsync.syncDatabase!.getHandle()
        try expect(try scalarText(handleAsync,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultAsync)' AND object_id='\(objAsync)';"
        ) == "localCommitted", "async-fixture: 提交后 sync_status='localCommitted'")
        // 触发异步派发（scheduleIgnoreRuleReevaluation → ignoreRuleRevalQueue.async → reevaluateIgnoreRules）
        postIgnoreRulesEvent(vaultId: vaultAsync)
        // 等待串行队列异步派发完成（轮询验证最终态，防 flaky）
        var asyncSettled = false
        for _ in 0..<20 {
            Thread.sleep(forTimeInterval: 0.05)
            if try scalarText(handleAsync,
                "SELECT phase FROM sync_operations_wal WHERE operation_id='\(receiptAsync.operationId)';") == "cancelled" {
                asyncSettled = true
                break
            }
        }
        try expect(asyncSettled,
                   "async-a: scheduleIgnoreRuleReevaluation 异步派发→committed 行 cancelled")
        // 额外等待回退完成（reevaluateCommittedWAL 返回后→revert 接线点）
        Thread.sleep(forTimeInterval: 0.1)
        try expect(try scalarText(handleAsync,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultAsync)' AND object_id='\(objAsync)';"
        ) == "localOnly", "async-b: 异步派发→回退执行→sync_status='localOnly'（etag 空，D.6.1.3 接线点实证）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-25（REQ001-D.6.4，AD-95 R-a/R-d）：sending 态免疫——reevaluate 后 phase='sending'
    //   不变 + 全字段快照对比（payload_id/size/hash/expected_base_etag/last_error_code/
    //   message/retry_count/next_retry_at）+ sending 完成链不被打断（recordWALSuccess→succeeded）。
    //   边界（R-d 防吞并）：「完成后该对象不再产生新操作」依赖 D.6.5 入队闸门（未实现）领土，
    //   本任务只验证完成链本身不被取消打断，留 D.6.5/D.6.6 验证。
    // ─────────────────────────────────────────────────────────────
    do {
        let vaultT25 = "\(prefix)-t25"
        let committerT25 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT25)
        let queueT25 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT25)
        let objT25 = "obj-t25-\(UUID().uuidString)"
        // committed → claimWAL → sending（范式 T-1 L135-139）
        let rT25 = try committerT25.commitGeneration(
            payloadURL: payloadURL, objectId: objT25, parentId: nil,
            name: "t25.log", isDirectory: false, remotePath: "/t25.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try queueT25.claimWAL(operationId: rT25.operationId)

        // 全字段快照（reevaluate 前）——COALESCE 把 NULL 转哨兵串便于对比（D.6.4 补强：T-1c 只断言相位）
        func fieldSnapshot(_ opId: String) throws -> String {
            let cols = ["payload_id", "payload_size", "payload_hash", "expected_base_etag",
                        "last_error_code", "last_error_message", "retry_count", "next_retry_at"]
            var parts: [String] = []
            for col in cols {
                // 字符串拼接（非嵌套插值）避免 Swift parser 对多层引号配对歧义
                let sql = "SELECT COALESCE(CAST(" + col + " AS TEXT), '<NULL>') FROM sync_operations_wal WHERE operation_id='" + opId + "';"
                parts.append(col + "=" + (try scalarText(handle, sql)))
            }
            return parts.joined(separator: "|")
        }
        let snapBeforeT25 = try fieldSnapshot(rT25.operationId)

        // reevaluate（matcher 恒 true）——sending 行非候选（WHERE phase='committed' 精确等值排除）
        let cancelledT25 = try queueT25.reevaluateCommittedWAL(vaultId: vaultT25, shouldIgnore: { _, _, _, _ in true })
        try expect(cancelledT25 == 0, "T-25c: sending 行非候选（reevaluate 返回 0，实测 \(cancelledT25 ?? -1)）")
        try expect(try phaseOf(rT25.operationId) == "sending",
                   "T-25a: sending 行 phase='sending' 不变（D-09② 在途上传不中断）")
        // 全字段快照对比（reevaluate 后 vs 前）
        let snapAfterT25 = try fieldSnapshot(rT25.operationId)
        try expect(snapAfterT25 == snapBeforeT25,
                   "T-25b: sending 行全字段不变（payload_id/size/hash/expected_base_etag/last_error_code/message/retry_count/next_retry_at，D.6.4 补强）")
        // sending 完成链不被打断（R-d）：reevaluate 后 recordWALSuccess 仍可完成→succeeded
        try queueT25.recordWALSuccess(operationId: rT25.operationId, objectId: objT25,
                                      generationId: rT25.generationId, etag: "etag-t25")
        try expect(try phaseOf(rT25.operationId) == "succeeded",
                   "T-25d: reevaluate 不阻断 sending 完成链→succeeded（R-d 允许完成）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-26（REQ001-D.6.4，AD-95 R-b）：succeeded 终态不回滚——三表联合断言
    //   phase=='succeeded'（WAL）+ sync_items.sync_status=='synced' + item_generations.is_dirty==0。
    //   reevaluate 不回滚（精确等值排除 succeeded）+ revert 不动（L598 只处理 cancelled）。
    // ─────────────────────────────────────────────────────────────
    do {
        let vaultT26 = "\(prefix)-t26"
        let committerT26 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT26)
        let queueT26 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT26)
        let objT26 = "obj-t26-\(UUID().uuidString)"
        // committed → claim → recordWALSuccess → succeeded（范式 T-1 L141-147）
        let rT26 = try committerT26.commitGeneration(
            payloadURL: payloadURL, objectId: objT26, parentId: nil,
            name: "t26.log", isDirectory: false, remotePath: "/t26.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try queueT26.claimWAL(operationId: rT26.operationId)
        try queueT26.recordWALSuccess(operationId: rT26.operationId, objectId: objT26,
                                      generationId: rT26.generationId, etag: "etag-t26")

        // reevaluate（恒 true）——succeeded 行非候选
        let cancelledT26 = try queueT26.reevaluateCommittedWAL(vaultId: vaultT26, shouldIgnore: { _, _, _, _ in true })
        try expect(cancelledT26 == 0, "T-26d: succeeded 行非候选（reevaluate 返回 0，实测 \(cancelledT26 ?? -1)）")
        // 三表联合断言——终态不回滚
        try expect(try phaseOf(rT26.operationId) == "succeeded",
                   "T-26a: WAL phase='succeeded' 不变（终态不回滚，D-09②）")
        try expect(try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultT26)' AND object_id='\(objT26)';") == "synced",
            "T-26b: sync_items.sync_status='synced' 不变（reevaluate 不误改 sync_items）")
        try expect(try scalarInt64(handle,
            "SELECT is_dirty FROM item_generations WHERE vault_id='\(vaultT26)' AND generation_id='\(rT26.generationId)';") == 0,
            "T-26c: item_generations.is_dirty=0 不变（远端确认链不回滚）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-27（REQ001-D.6.4，AD-95 R-c）：synced 命中仅停后续——不追溯删除远端（D-09③ 安全默认）。
    //   验证 ②sync_status='synced' 不变 + ③零 delete WAL 生成。
    //   边界（R-c 防吞并）：①「命中规则不产生新 WAL」入队闸门属 D.6.5（未实现）领土，本任务不验证。
    // ─────────────────────────────────────────────────────────────
    do {
        let vaultT27 = "\(prefix)-t27"
        let committerT27 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT27)
        let queueT27 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT27)
        let objT27 = "obj-t27-\(UUID().uuidString)"
        // 构造 synced 文件：committed → claim → recordWALSuccess（WAL 终态 succeeded + sync_items.synced）
        let rT27 = try committerT27.commitGeneration(
            payloadURL: payloadURL, objectId: objT27, parentId: nil,
            name: "t27.log", isDirectory: false, remotePath: "/t27.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try queueT27.claimWAL(operationId: rT27.operationId)
        try queueT27.recordWALSuccess(operationId: rT27.operationId, objectId: objT27,
                                      generationId: rT27.generationId, etag: "etag-t27")

        // reevaluate（恒 true）——synced 文件的 WAL 行是 succeeded 非 committed，非候选
        let cancelledT27 = try queueT27.reevaluateCommittedWAL(vaultId: vaultT27, shouldIgnore: { _, _, _, _ in true })
        try expect(cancelledT27 == 0, "T-27d: synced 文件 WAL 行 succeeded 非候选（reevaluate 返回 0，实测 \(cancelledT27 ?? -1)）")
        // revert（D.6.1.3）——synced 文件无 cancelled WAL 行，天然排除
        let revertedT27 = try queueT27.revertCancelledSyncStatus(vaultId: vaultT27)
        try expect(revertedT27 == 0, "T-27b: revert 返回 0（synced 文件无 cancelled WAL 行，天然排除，实测 \(revertedT27)）")
        // ②sync_status 不变（reevaluate + revert 后仍 synced）
        try expect(try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultT27)' AND object_id='\(objT27)';") == "synced",
            "T-27a: reevaluate + revert 后 sync_status='synced' 不变（D.6.1.3 revert 不动 synced）")
        // ③零 delete WAL 生成（不追溯删除远端，D-09③ 安全默认）
        let deleteCountT27 = try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultT27)' AND object_id='\(objT27)' AND operation_type='delete';")
        try expect(deleteCountT27 == 0,
                   "T-27c: 零 delete WAL 生成（不追溯删除远端，D-09③ 安全默认，实测 \(deleteCountT27)）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-28：upload 的 sending 状态不得被 blind reset；只有 committed 才参与规则取消。
    // 幂等 createDir 仍走 reset→committed→reevaluate→cancelled。
    // ─────────────────────────────────────────────────────────────
    do {
        let vaultT28 = "\(prefix)-t28"
        let committerT28 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT28)
        let queueT28 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT28)
        let objT28 = "obj-t28-\(UUID().uuidString)"
        let rT28 = try committerT28.commitGeneration(
            payloadURL: payloadURL, objectId: objT28, parentId: nil,
            name: "t28.log", isDirectory: false, remotePath: "/t28.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        let rT28Dir = try committerT28.commitGeneration(
            payloadURL: payloadURL, objectId: "obj-t28-dir-\(UUID().uuidString)", parentId: nil,
            name: "t28-dir.log", isDirectory: true, remotePath: "/t28-dir.log",
            operationType: "createDir", expectedBaseETag: nil, currentETag: nil)
        _ = try queueT28.claimWAL(operationId: rT28.operationId)
        _ = try queueT28.claimWAL(operationId: rT28Dir.operationId)
        try expect(try phaseOf(rT28.operationId) == "sending", "T-28-fixture: claimWAL → sending")
        try queueT28.resetAbandonedWAL()
        try expect(try phaseOf(rT28.operationId) == "sending"
            && queueT28.claimWAL(operationId: rT28.operationId) == nil,
                   "T-28a: upload 无严格证明时保持 sending，不得经 reset 重 PUT")
        try expect(try phaseOf(rT28Dir.operationId) == "committed",
                   "T-28b: 幂等 createDir 仍由 resetAbandonedWAL 恢复为 committed")
        _ = try queueT28.reevaluateCommittedWAL(vaultId: vaultT28, shouldIgnore: { _, _, _, _ in true })
        try expect(try phaseOf(rT28.operationId) == "sending"
            && phaseOf(rT28Dir.operationId) == "cancelled",
                   "T-28c: reevaluate 只取消 committed createDir，不触碰未证明 upload")
    }

    // ─────────────────────────────────────────────────────────────
    // REQ001-D.6.4 静态断言锚（T-S1~S4，gatekeeper grep 独立跑，不入运行时套件）
    // 生产代码只读禁改，运行时无法读源码字符串验证——以注释锚登记期望锚点行号 + 语义，
    // 供 gatekeeper 独立执行 grep Sources/CloudDriveSync/Queue/SyncOperationsWALQueue.swift 核验。
    // 锚点行号基于基线 HEAD 2d26492（Sources 只读，行号稳定）。
    // ─────────────────────────────────────────────────────────────
    // T-S1: 消费侧四函数 + reevaluate 候选 SELECT + 取消 UPDATE 全用 phase='committed' 精确等值谓词
    //   锚点：WALQueue:111(nextReadyWAL WHERE) / 137(claimWAL AND) / 335(nextRetryDateWAL WHERE)
    //         / 436(retryTransientWAL WHERE) / 484(reevaluate 候选 SELECT WHERE) / 537(reevaluate 取消 UPDATE WHERE)
    //   不变量：cancelled/succeeded/failed/blocked 行天然被隐式排除（非 committed）。
    // T-S2: phase='sending' 仅由 claimWAL SET 写入 + resetAbandonedWAL WHERE 回退
    //   锚点：WALQueue:135(claimWAL SET phase='sending') / 359(resetAbandonedWAL WHERE phase='sending')
    //   注记：D.4.1 resetWALPhaseToCommitted L406 同族单行回退（WHERE phase='sending'），同语义。
    // T-S3: phase='succeeded' 终态仅由 recordWALSuccess SET 写入（唯一终态写入点）
    //   锚点：WALQueue:196(recordWALSuccess SET phase='succeeded')
    // T-S4: revertCancelledSyncStatus WHERE 精确等值 phase='cancelled' AND last_error_code='IGNORED_CANCELLED'
    //   锚点：WALQueue:598(revert WHERE)——revert 只处理 cancelled 行，synced/succeeded 天然排除。

    print("✅ IgnoreRulesWALReevaluationRegression: T-1~T-17 + D.6.1.3 T-19~T-24 + D.6.4 T-25~T-28 + D-2/async gaps all passed (\(checks) checks)")
}

// MARK: - 文件私有 SQL 助手（对齐 WALSchedulingRegression 范式）

private func scalarInt64(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else {
        throw IgnoreRulesWALReevaluationFailure("scalarInt64: no row for \(sql)")
    }
    return stmt.columnInt64(at: 0)
}

private func scalarText(_ handle: OpaquePointer, _ sql: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else {
        throw IgnoreRulesWALReevaluationFailure("scalarText: no row for \(sql)")
    }
    return stmt.columnText(at: 0)
}

private func execSQL(_ handle: OpaquePointer, _ sql: String) throws {
    var err: UnsafeMutablePointer<CChar>?
    let code = sqlite3_exec(handle, sql, nil, nil, &err)
    if let err { sqlite3_free(err) }
    guard code == SQLITE_OK else {
        throw IgnoreRulesWALReevaluationFailure("execSQL failed (\(code)): \(sql)")
    }
}

/// SHA-256 十六进制（与生产 resolveSha256 同算法 CryptoKit SHA256，PayloadDedupRegression 先例）。
private func sha256Hex(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}
