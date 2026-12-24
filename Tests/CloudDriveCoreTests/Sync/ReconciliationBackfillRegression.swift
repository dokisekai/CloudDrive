// REQ001-D.6.3 忽略→不忽略补推（DirectoryReconciliation）回归套件
//
// 分析锚点：REQ001-D.6.3 分析 §5（T-B1~T-B14 = T-D1~D14 动态）
// AD-110 七裁：R-1A path D 逐目录事务内 / R-2A+C 对账不新增 synced→modifyContent（DEF-185 文档债）
//   / R-3A localOnly+远端同名→modifyContent(If-Match 远端 etag)、localOnly+远端无→createFile(If-None-Match:*)
//   / R-4A fail-safe per-row / R-5A commitGeneration+acceptSavePersistent 四写 / R-6A 串行锁解除 / R-7A→'localCommitted'
//
// 静态锚（gatekeeper grep，分析 §5.1 T-S1~S10）——本套件头注钉死，供 gatekeeper 独立 grep：
//   T-S1  补推检测查询含 sync_status='localOnly' 谓词（突破 fetchCleanChildren synced/cloudOnly）
//   T-S2  补推 createFile/modifyContent 入队调用 commitGeneration 或 acceptSavePersistent（非裸 db INSERT WAL）
//   T-S3  createFile 入队 expectedBaseETag=nil（If-None-Match:*）
//   T-S4  幂等 CAS 谓词 WHERE sync_status='localOnly' + sqlite3_changes==1 守卫
//   T-S5  零触碰 WALQueue.reevaluateCommittedWAL:463 / revertCancelledSyncStatus:583 函数体
//   T-S6  零触碰 IgnoreRuleEngine.swift:329 .clouddriveignore 特判
//   T-S7  零触碰 AcceptCreatedFile:25 / ModifyItem:267 shouldIgnore 闸门体
//   T-S8  零触碰 EncryptedVFSProvider.swift:146-192 枚举过滤链
//   T-S9  main.swift 双注册块存在补推套件 run 函数（appex 侧 + 核心侧 = 2 处）
//   T-S10 补推段在 performRemoteReconciliation 事务内（对齐 C.2.2 单目录一事务 :199）
//
// 动态断言编号映射（chief 裁 T-B 前缀 = 分析 T-D）：
//   T-B1=T-D1  localOnly+远端无→对账后出现 phase='committed' WAL createFile 行
//   T-B2=T-D2  入队后 sync_status 迁出 'localOnly'（→'localCommitted'）
//   T-B3=T-D3  幂等：二次对账不重复入队（WAL createFile 行数==1）
//   T-B4=T-D4  规则移除事件不直接入队——事件后对账前 WAL createFile 行数==0，对账后>0
//   T-B5=T-D5  cancelled WAL 行不恢复（旧 cancelled 行 phase 仍='cancelled'）
//   T-B6=T-D6  新入队 operation_id ≠ 旧 cancelled 行 operation_id（全新入队非复活）
//   T-B7=T-D7  synced 行远端 etag 变化→path B markReconciledRowStale（cloudOnly）既有行为不回归
//   T-B8=T-D8  synced 行远端删除→'deleted'（AD-108 🔴-1 修复后）+墓碑
//   T-B9=T-D9  加密分流：vfs.isEncrypted=true→补推 createFile 走 encryptedUpload 通道
//   T-B10=T-D10 远端重建防永久丢：localOnly 行存在时远端同名重建→不 skip（迁移/更新非滞留）
//   T-B11=T-D11 payload 已 sweep + 本地缓存驱逐→补推降级（不崩、warning log、留下轮）
//   T-B12=T-D12 节流：补推检测受既有 300s 节流（lastReconciledAt 语义不另建时钟）
//   T-B13=T-D13 fail-closed：listDirectory throw→补推零副作用（不半入队）+节流不更新
//   T-B14=T-D14 DEF-151 兜底：补推入队后规则再加→drain reevaluate→新 committed 行被 cancel（正确语义）
//   T-B15  DEF-196（AD-128 R-1=A）补偿 CAS 回退：claim 后注入 commitGeneration 失败（DROP TABLE
//          sync_change_log，learnings #63 等价触发器）→行回退 localOnly+staged 清理+下轮可重试；
//          反向判别=acceptSavePersistent 注入失败→不回退（generation 非 NULL，spec §5 可救方向）
//
// DEF-196 静态锚（AD-128 三裁落实，供 gatekeeper grep）：
//   T-S-196a 补偿 CAS 谓词含 current_generation IS NULL（SyncService+DirectoryReconciliation.swift）
//   T-S-196b 补推 do 块 var claimed 标记+catch 内 revertFailedBackfillClaim 接线
//   T-S-L1   childPaths 死参数删除（grep==0）+注释无「事务内扩展」（删除候选侧 live 局部变量改名 remoteChildPaths）
//   T-S-L2   fetchLocalOnlyChildren SQL 谓词含 is_directory = 0（全文件唯一命中，AD-128 R-2=A 谓词式）
//
// 夹具三铁律（learnings #60/#62）：vaultId 前缀 d63_ 键空间隔离；parentId 用生产真实形态
//   （"ROOT" 哨兵/加密 dirId，禁全 nil 绕 FK）；复用 C.2.2 ReconciliationStorage stub（list/exists
//   可编程）+ 临时 sync_v2.db（AD-104 R-6⑧）。
//
// 入口：runReconciliationBackfillRegression() —— 由 Tests/CloudDriveTestsRunner/main.swift 双注册
//   （appex 侧早退块 + 主回归链，锚 L1009/L1020/L1103/L1114 邻域，只加行合并序归 chief）。

import Foundation
import SQLite3
@testable import CloudDriveSync
@testable import CloudDriveCore
@testable import CloudDriveContracts
@testable import CloudDrivePersistence
@testable import CloudDriveSecurity
@testable import CloudDriveCrypto
import CloudDriveSupport
import CloudDriveVFS   // T-B4：IgnoreRuleEngine.shared.setVaultRules 真实引擎触发规则移除事件

/// 补推套件入口。返回本套件断言计数（三相等式：源码 checks==impl-notes §4 声明==日志横幅）。
@discardableResult
public func runReconciliationBackfillRegression() async throws -> Int {
    var checks = 0
    let banner = "ReconciliationBackfillRegression"
    print("=== \(banner) START ===")

    // T-B1=T-D1：localOnly（etag NULL）+ 远端 list 不含其 remote_path → 对账后出现 phase='committed' WAL createFile 行
    checks += try await reconciliationBackfill_TB1_localOnlyRemoteMissing_enqueuesCreateFile()
    // T-B2=T-D2：入队后 sync_status 迁出 'localOnly'（→'localCommitted'）
    checks += try await reconciliationBackfill_TB2_statusMigratesToLocalCommitted()
    // T-B3=T-D3：幂等——二次对账不重复入队（WAL createFile 行数==1）
    checks += try await reconciliationBackfill_TB3_secondReconcileNoDuplicate()
    // T-B4=T-D4：规则移除事件不直接入队——事件后对账前 WAL createFile 行数==0，对账后>0
    checks += try await reconciliationBackfill_TB4_ruleRemovalEventNoDirectEnqueue()
    // T-B5=T-D5：cancelled WAL 行不恢复（旧 cancelled 行 phase 仍='cancelled'）
    checks += try await reconciliationBackfill_TB5_cancelledRowNotRestored()
    // T-B6=T-D6：新入队 operation_id ≠ 旧 cancelled 行 operation_id（全新入队非复活）
    checks += try await reconciliationBackfill_TB6_newOperationIdDistinctFromCancelled()
    // T-B7=T-D7：synced 行远端 etag 变化→path B markReconciledRowStale（cloudOnly）既有行为不回归
    checks += try await reconciliationBackfill_TB7_syncedRemoteEtagChangeCloudOnly()
    // T-B8=T-D8：synced 行远端删除→'deleted'（AD-108 🔴-1）+墓碑
    checks += try await reconciliationBackfill_TB8_syncedRemoteDeleteDeleted()
    // T-B9=T-D9：加密分流——vfs.isEncrypted=true→补推 createFile 走 encryptedUpload 通道
    checks += try await reconciliationBackfill_TB9_encryptedVaultUsesEncryptedUpload()
    // T-B10=T-D10：远端重建防永久丢——localOnly 行存在时远端同名重建→不 skip（迁移/更新非滞留）
    checks += try await reconciliationBackfill_TB10_remoteRebuildNoSkip()
    // T-B11=T-D11：payload 已 sweep + 本地缓存驱逐→补推降级（不崩、warning log、留下轮）
    checks += try await reconciliationBackfill_TB11_payloadSweptCacheEvictedDegrades()
    // T-B12=T-D12：节流——补推检测受既有 300s 节流（lastReconciledAt 语义不另建时钟）
    checks += try await reconciliationBackfill_TB12_throttle300sSemantics()
    // T-B13=T-D13：fail-closed——listDirectory throw→补推零副作用（不半入队）+节流不更新
    checks += try await reconciliationBackfill_TB13_listThrowFailClosedNoSideEffect()
    // T-B14=T-D14：DEF-151 兜底——补推入队后规则再加→drain reevaluate→新 committed 行被 cancel
    checks += try await reconciliationBackfill_TB14_def151DrainReevalCancelsNewRow()
    // T-B15：DEF-196（AD-128 R-1=A）——claim 后注入 commitGeneration 失败→补偿 CAS 回退 localOnly
    //   +staged 清理+下轮重试；反向判别=acceptSavePersistent 注入失败不回退（8 断言=6 主+2 反向）
    checks += try await reconciliationBackfill_TB15_def196ClaimCompensation()
    // T-B16：DEF-196 返修（AD-130 R-2=A）——生产形态真实通道桩：D.6.1.3 产出 localOnly 行携带悬空非 NULL
    //   current_generation（reviewer 🔴-1 根因），首断言自证→claim 置 NULL 后补偿谓词 IS NULL 命中→回退 localOnly
    //   （6 断言：1 生产形态自证+5 补偿/R-1/staged 验证）。与 T-B15（nil 夹具）互补覆盖生产形态。
    checks += try await reconciliationBackfill_TB16_def196ProductionFormClaimCompensation()

    print("=== \(banner) END === checks=\(checks)")
    return checks
}

// MARK: - T-B1~T-B14 实现（断言计数制：失败 print ❌ + throw 响亮失败；成功 print ✅；返回本桩断言数）

private func reconciliationBackfill_TB1_localOnlyRemoteMissing_enqueuesCreateFile() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [D63] T-B1 \(msg)"); throw D63Failure.assertion("T-B1 \(msg)") }
        n += 1
    }
    let f = try D63Fixture(vault: "d63_tb1", rootObjectId: "tb1_root", rootRemotePath: "/d63_tb1_root")
    defer { f.cleanup() }
    // 预置 localOnly 行（etag NULL=D.6.1.3 revert 产出形态）+ 本地缓存（payload 来源）
    try f.addLocalOnlyFile(objectId: "tb1_file", name: "backfill.txt")
    try f.seedCache(objectId: "tb1_file", name: "backfill.txt", content: "d63 tb1 payload")
    f.storage.listResponses["/d63_tb1_root"] = []   // 远端列表不含 → createFile 分支
    f.configure()
    await f.reconcile()
    let creates = try f.walRows().filter { $0.operationType == "createFile" && $0.phase == "committed" }
    try expect(creates.count == 1, "localOnly+远端无→对账后恰 1 行 phase='committed' createFile WAL（实际 \(creates.count)）")
    try expect(creates.first?.objectId == "tb1_file", "WAL 行 object_id=localOnly 行（T-S1 谓词突破补视野）")
    try expect(creates.first.map { $0.expectedBaseETag == nil } ?? false, "createFile expected_base_etag=NULL（If-None-Match:*，T-S3）")
    print("  ✅ [D63] T-B1 localOnly+远端无→补推 createFile 入队（\(n) 断言）")
    return n
}

private func reconciliationBackfill_TB2_statusMigratesToLocalCommitted() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [D63] T-B2 \(msg)"); throw D63Failure.assertion("T-B2 \(msg)") }
        n += 1
    }
    let f = try D63Fixture(vault: "d63_tb2", rootObjectId: "tb2_root", rootRemotePath: "/d63_tb2_root")
    defer { f.cleanup() }
    try f.addLocalOnlyFile(objectId: "tb2_file", name: "migrate.txt")
    try f.seedCache(objectId: "tb2_file", name: "migrate.txt", content: "d63 tb2 payload")
    f.storage.listResponses["/d63_tb2_root"] = []
    f.configure()
    await f.reconcile()
    await f.reconcile(at: f.epoch.addingTimeInterval(301))   // 蓝本「二次对账」幂等稳定（节流穿透）
    let item = try f.item("tb2_file")
    try expect(item?.syncStatus == "localCommitted", "入队后 sync_status 迁出 localOnly→localCommitted（R-7A 目标态，实际 \(item?.syncStatus ?? "nil")）")
    try expect(item?.currentGeneration != nil, "commitGeneration 四写置 current_generation（代次关联，R-5A）")
    print("  ✅ [D63] T-B2 sync_status→localCommitted（\(n) 断言）")
    return n
}

private func reconciliationBackfill_TB3_secondReconcileNoDuplicate() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [D63] T-B3 \(msg)"); throw D63Failure.assertion("T-B3 \(msg)") }
        n += 1
    }
    let f = try D63Fixture(vault: "d63_tb3", rootObjectId: "tb3_root", rootRemotePath: "/d63_tb3_root")
    defer { f.cleanup() }
    try f.addLocalOnlyFile(objectId: "tb3_file", name: "once.txt")
    try f.seedCache(objectId: "tb3_file", name: "once.txt", content: "d63 tb3 payload")
    f.storage.listResponses["/d63_tb3_root"] = []
    f.configure()
    await f.reconcile()
    await f.reconcile(at: f.epoch.addingTimeInterval(301))   // 节流过期后第二轮
    let creates = try f.walRows().filter { $0.operationType == "createFile" }
    try expect(creates.count == 1, "二次对账不重复入队（CAS localOnly→localCommitted 幂等，T-S4；实际 \(creates.count)）")
    try expect(try f.item("tb3_file")?.syncStatus == "localCommitted", "行保持 localCommitted（幂等零回退）")
    print("  ✅ [D63] T-B3 幂等重对账不重复入队（\(n) 断言）")
    return n
}

private func reconciliationBackfill_TB4_ruleRemovalEventNoDirectEnqueue() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [D63] T-B4 \(msg)"); throw D63Failure.assertion("T-B4 \(msg)") }
        n += 1
    }
    let f = try D63Fixture(vault: "d63_tb4", rootObjectId: "tb4_root", rootRemotePath: "/d63_tb4_root")
    defer { f.cleanup(); f.cleanupVaultRules() }
    try f.addLocalOnlyFile(objectId: "tb4_file", name: "backfill-b4.txt")
    try f.seedCache(objectId: "tb4_file", name: "backfill-b4.txt", content: "d63 tb4 payload")
    // init Task 竞态 fail-close 武装：事件前任何对账（含 init 触发）throw→零副作用，保证「事件后==0」断言确定性
    f.storage.listErrorPaths.insert("/d63_tb4_root")
    f.configure()
    // 真实引擎触发「规则移除」事件：先设规则命中该文件，再移除（setVaultRules 同步 post .ignoreRulesDidChange
    // → SyncService 观察者 hook，D.6.1.1 链路；事件本身不得直接入队——补推只由对账驱动）。
    IgnoreRuleEngine.shared.setVaultRules(vaultId: f.vault, content: "backfill-b4.txt\n")
    IgnoreRuleEngine.shared.setVaultRules(vaultId: f.vault, content: "")
    let before = try f.walRows().filter { $0.operationType == "createFile" }.count
    try expect(before == 0, "规则移除事件后不直接入队（事件后、对账前 WAL createFile==0，实际 \(before)）")
    f.storage.listErrorPaths.removeAll()
    await f.reconcile()
    let after = try f.walRows().filter { $0.operationType == "createFile" && $0.phase == "committed" }.count
    try expect(after == 1, "对账后补推入队（WAL createFile==1，实际 \(after)）")
    try expect(try f.item("tb4_file")?.syncStatus == "localCommitted", "对账后行迁移 localCommitted")
    print("  ✅ [D63] T-B4 规则移除事件不直接入队、对账驱动补推（\(n) 断言）")
    return n
}

private func reconciliationBackfill_TB5_cancelledRowNotRestored() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [D63] T-B5 \(msg)"); throw D63Failure.assertion("T-B5 \(msg)") }
        n += 1
    }
    let f = try D63Fixture(vault: "d63_tb5", rootObjectId: "tb5_root", rootRemotePath: "/d63_tb5_root")
    defer { f.cleanup() }
    // 预置 cancelled WAL 行（D.6.1.2 产出形态：phase='cancelled' + last_error_code='IGNORED_CANCELLED'）——
    // 走真实生产通道：committer 入队 committed → reevaluateCommittedWAL 取消 → revertCancelledSyncStatus 回退
    // localOnly（D.6.1.3，etag NULL→localOnly）；只调用 public 入口，函数体零触碰（T-S5）。
    let payload = f.root.appendingPathComponent("tb5-payload.bin")
    try Data("d63 tb5 old payload".utf8).write(to: payload)
    let committer = SyncGenerationCommitter(syncDatabase: f.conn, vaultId: f.vault)
    let oldReceipt = try committer.commitGeneration(payloadURL: payload, objectId: "tb5_file",
        parentId: "tb5_root", name: "was-ignored.txt", isDirectory: false,
        remotePath: "/d63_tb5_root/was-ignored.txt", operationType: "createFile",
        expectedBaseETag: nil, currentETag: nil)
    let walQueue = SyncOperationsWALQueue(syncDatabase: f.conn, vaultId: f.vault)
    let cancelledCount = try walQueue.reevaluateCommittedWAL(vaultId: f.vault, shouldIgnore: { _, _, _, _ in true })
    _ = try walQueue.revertCancelledSyncStatus(vaultId: f.vault)
    try expect(cancelledCount == 1, "夹具自证：预置 1 行 cancelled（实际 \(cancelledCount ?? -1)）")
    // localOnly（revert 产出）+ 缓存 → 对账补推新行
    try f.seedCache(objectId: "tb5_file", name: "was-ignored.txt", content: "d63 tb5 cache")
    f.storage.listResponses["/d63_tb5_root"] = []
    f.configure()
    await f.reconcile()
    let rows = try f.walRows(objectId: "tb5_file")
    let old = rows.first { $0.operationId == oldReceipt.operationId }
    try expect(old?.phase == "cancelled", "旧 cancelled 行不恢复（phase 仍='cancelled'，spec §3.1 终态；实际 \(old?.phase ?? "nil")）")
    try expect(old?.lastErrorCode == "IGNORED_CANCELLED", "旧行 last_error_code 保留 IGNORED_CANCELLED（审计链完整）")
    print("  ✅ [D63] T-B5 cancelled WAL 行不恢复（\(n) 断言）")
    return n
}

private func reconciliationBackfill_TB6_newOperationIdDistinctFromCancelled() async throws -> Int {
    // T-B1 + 预置旧 cancelled 行 → 比对新入队 operation_id ≠ 旧 cancelled operation_id（全新入队非复活）
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [D63] T-B6 \(msg)"); throw D63Failure.assertion("T-B6 \(msg)") }
        n += 1
    }
    let f = try D63Fixture(vault: "d63_tb6", rootObjectId: "tb6_root", rootRemotePath: "/d63_tb6_root")
    defer { f.cleanup() }
    // 走真实生产通道预置 cancelled 行（committer → reevaluateCommittedWAL → revertCancelledSyncStatus）
    let payload = f.root.appendingPathComponent("tb6-payload.bin")
    try Data("d63 tb6 old payload".utf8).write(to: payload)
    let committer = SyncGenerationCommitter(syncDatabase: f.conn, vaultId: f.vault)
    let oldReceipt = try committer.commitGeneration(payloadURL: payload, objectId: "tb6_file",
        parentId: "tb6_root", name: "was-ignored.txt", isDirectory: false,
        remotePath: "/d63_tb6_root/was-ignored.txt", operationType: "createFile",
        expectedBaseETag: nil, currentETag: nil)
    let walQueue = SyncOperationsWALQueue(syncDatabase: f.conn, vaultId: f.vault)
    _ = try walQueue.reevaluateCommittedWAL(vaultId: f.vault, shouldIgnore: { _, _, _, _ in true })
    _ = try walQueue.revertCancelledSyncStatus(vaultId: f.vault)
    try f.seedCache(objectId: "tb6_file", name: "was-ignored.txt", content: "d63 tb6 cache")
    f.storage.listResponses["/d63_tb6_root"] = []
    f.configure()
    await f.reconcile()
    let rows = try f.walRows(objectId: "tb6_file")
    let newRow = rows.first { $0.phase == "committed" && $0.operationType == "createFile" }
    try expect(newRow != nil, "新 committed createFile 行应存在")
    try expect(newRow!.operationId != oldReceipt.operationId,
               "新 operation_id ≠ 旧 cancelled（新=\(newRow!.operationId) 旧=\(oldReceipt.operationId)）")
    print("  ✅ [D63] T-B6 新入队 operation_id ≠ 旧 cancelled（\(n) 断言）")
    return n
}

private func reconciliationBackfill_TB7_syncedRemoteEtagChangeCloudOnly() async throws -> Int {
    // synced 行 + 远端 etag 不同 → 对账 → 断言 sync_status=='cloudOnly'（C.2.2 path B parity）
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [D63] T-B7 \(msg)"); throw D63Failure.assertion("T-B7 \(msg)") }
        n += 1
    }
    let f = try D63Fixture(vault: "d63_tb7", rootObjectId: "tb7_root", rootRemotePath: "/d63_tb7_root")
    defer { f.cleanup() }
    try f.addSyncedFile(objectId: "tb7_file", name: "synced.txt", etag: "old_etag")
    f.storage.listResponses["/d63_tb7_root"] = [
        StorageResource(path: "/d63_tb7_root/synced.txt", displayName: "synced.txt",
                        isDirectory: false, contentLength: 100, etag: "new_etag")
    ]
    f.configure()
    await f.reconcile()
    let item = try f.item("tb7_file")
    try expect(item?.syncStatus == "cloudOnly",
               "synced+etag 变化→cloudOnly（实际 \(item?.syncStatus ?? "nil")）")
    print("  ✅ [D63] T-B7 synced+etag 变化→cloudOnly（\(n) 断言）")
    return n
}

private func reconciliationBackfill_TB8_syncedRemoteDeleteDeleted() async throws -> Int {
    // synced 行 + 远端 list 缺 + exists=false → 对账 → 断言 sync_status=='deleted'（AD-108 🔴-1）+墓碑
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [D63] T-B8 \(msg)"); throw D63Failure.assertion("T-B8 \(msg)") }
        n += 1
    }
    let f = try D63Fixture(vault: "d63_tb8", rootObjectId: "tb8_root", rootRemotePath: "/d63_tb8_root")
    defer { f.cleanup() }
    try f.addSyncedFile(objectId: "tb8_file", name: "gone.txt", etag: "old_etag")
    f.storage.listResponses["/d63_tb8_root"] = []
    f.configure()
    await f.reconcile()
    let item = try f.item("tb8_file")
    try expect(item?.syncStatus == "deleted",
               "synced+远端删除→'deleted'（实际 \(item?.syncStatus ?? "nil")）")
    try expect(try f.tombstoneCount() > 0, "墓碑应创建（count=\(try f.tombstoneCount())）")
    print("  ✅ [D63] T-B8 synced+远端删除→deleted+墓碑（\(n) 断言）")
    return n
}

private func reconciliationBackfill_TB9_encryptedVaultUsesEncryptedUpload() async throws -> Int {
    // 加密 vault 夹具 + localOnly 行 → 对账 → 断言入队 operation 走 encryptedUpload（AcceptCreatedFile:40 先例 parity）
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [D63] T-B9 \(msg)"); throw D63Failure.assertion("T-B9 \(msg)") }
        n += 1
    }
    let f = try D63Fixture(vault: "d63_tb9", rootObjectId: "tb9_root", rootRemotePath: "/d63_tb9_root")
    defer { f.cleanup() }
    try f.addLocalOnlyFile(objectId: "tb9_file", name: "encrypted.txt")
    try f.seedCache(objectId: "tb9_file", name: "encrypted.txt", content: "d63 tb9 payload")
    f.storage.listResponses["/d63_tb9_root"] = []
    f.configure(vfs: D63EncryptedVFS(vaultId: f.vault))
    await f.reconcile()
    // 加密 vault backfill 至少应入队 WAL createFile（与 T-B1 parity 基线）
    let walCreates = try f.walRows(objectId: "tb9_file").filter {
        $0.operationType == "createFile" && $0.phase == "committed"
    }
    try expect(!walCreates.isEmpty, "加密 vault backfill 应入队 WAL createFile 行（rows=\(walCreates.count)）")
    // encryptedUpload 通道检查（AcceptCreatedFile:40 先例 parity）——AD-126 R-2 复裁恢复硬断言：
    // legacy queue operation_json 为加密/非加密分流的权威承载（prepareEnqueueLocked:52/56 透传
    // .encryptedUpload；WAL operation_type 恒为 "createFile" 不区分），故 queue 层即权威层，禁降级软打印。
    let items = try f.queue.allItemsPersistent()
    let hasEncrypted = items.contains { item in
        if case .encryptedUpload = item.operation { return true }
        return false
    }
    try expect(hasEncrypted, "加密 vault 应入队 .encryptedUpload（items=\(items.count)）")
    print("  ✅ [D63] T-B9 encryptedUpload 通道确认（legacy queue items=\(items.count)）")
    print("  ✅ [D63] T-B9 加密 vault backfill 入队（\(n) 断言）")
    return n
}

private func reconciliationBackfill_TB10_remoteRebuildNoSkip() async throws -> Int {
    // localOnly 行（remote_path=R）+ 远端 list 含同名（不同 etag）→ 对账 → 断言行被迁移/入队 modifyContent（If-Match 远端 etag）非 skip
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [D63] T-B10 \(msg)"); throw D63Failure.assertion("T-B10 \(msg)") }
        n += 1
    }
    let f = try D63Fixture(vault: "d63_tb10", rootObjectId: "tb10_root", rootRemotePath: "/d63_tb10_root")
    defer { f.cleanup() }
    try f.addLocalOnlyFile(objectId: "tb10_file", name: "rebuild.txt")
    try f.seedCache(objectId: "tb10_file", name: "rebuild.txt", content: "d63 tb10 payload")
    f.storage.listResponses["/d63_tb10_root"] = [
        StorageResource(path: "/d63_tb10_root/rebuild.txt", displayName: "rebuild.txt",
                        isDirectory: false, contentLength: 100, etag: "remote_etag_123")
    ]
    f.configure()
    await f.reconcile()
    let rows = try f.walRows(objectId: "tb10_file")
    let mc = rows.filter { $0.operationType == "modifyContent" && $0.phase == "committed" }
    try expect(!mc.isEmpty, "localOnly+远端同名→modifyContent（rows=\(rows.count)）")
    try expect(mc.first?.expectedBaseETag == "remote_etag_123", "modifyContent If-Match 远端 etag")
    print("  ✅ [D63] T-B10 localOnly+远端同名→modifyContent（\(n) 断言）")
    return n
}

private func reconciliationBackfill_TB11_payloadSweptCacheEvictedDegrades() async throws -> Int {
    // 预置 localOnly 行无 payload + 无本地缓存 → 对账 → 断言无 crash + warning log + 行仍 localOnly（R-4A fail-safe）
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [D63] T-B11 \(msg)"); throw D63Failure.assertion("T-B11 \(msg)") }
        n += 1
    }
    let f = try D63Fixture(vault: "d63_tb11", rootObjectId: "tb11_root", rootRemotePath: "/d63_tb11_root")
    defer { f.cleanup() }
    try f.addLocalOnlyFile(objectId: "tb11_file", name: "swept.txt")
    // 故意不调 seedCache——模拟 payload 已 sweep + 本地缓存驱逐
    f.storage.listResponses["/d63_tb11_root"] = []
    f.configure()
    await f.reconcile()
    let item = try f.item("tb11_file")
    try expect(item?.syncStatus == "localOnly",
               "payload 缺失→保持 localOnly（R-4A fail-safe，实际 \(item?.syncStatus ?? "nil")）")
    let walCount = try f.walRows(objectId: "tb11_file").count
    try expect(walCount == 0, "payload 缺失不应入队（count=\(walCount)）")
    print("  ✅ [D63] T-B11 payload sweep+缓存驱逐→降级不崩（\(n) 断言）")
    return n
}

private func reconciliationBackfill_TB12_throttle300sSemantics() async throws -> Int {
    // t0 对账补推 → t0+10s 空转（节流命中不补推）→ t0+301s 再补推 → 断言三分支正确
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [D63] T-B12 \(msg)"); throw D63Failure.assertion("T-B12 \(msg)") }
        n += 1
    }
    let f = try D63Fixture(vault: "d63_tb12", rootObjectId: "tb12_root", rootRemotePath: "/d63_tb12_root")
    defer { f.cleanup() }
    try f.addLocalOnlyFile(objectId: "tb12_a", name: "file_a.txt")
    try f.seedCache(objectId: "tb12_a", name: "file_a.txt", content: "d63 tb12 a")
    f.storage.listResponses["/d63_tb12_root"] = []
    f.configure()
    let t0 = f.epoch
    await f.reconcile(at: t0)
    let countA = try f.walRows(objectId: "tb12_a").count
    try expect(countA > 0, "t0 对账应补推 A（count=\(countA)）")
    // 插入新 localOnly 文件 B
    try f.addLocalOnlyFile(objectId: "tb12_b", name: "file_b.txt")
    try f.seedCache(objectId: "tb12_b", name: "file_b.txt", content: "d63 tb12 b")
    // t0+10：节流命中不补推
    await f.reconcile(at: t0.addingTimeInterval(10))
    let countB1 = try f.walRows(objectId: "tb12_b").count
    try expect(countB1 == 0, "t0+10 节流不应补推 B（count=\(countB1)）")
    // t0+301：节流窗口过期，补推 B
    await f.reconcile(at: t0.addingTimeInterval(301))
    let countB2 = try f.walRows(objectId: "tb12_b").count
    try expect(countB2 > 0, "t0+301 应补推 B（count=\(countB2)）")
    print("  ✅ [D63] T-B12 节流 300s 三分支（\(n) 断言）")
    return n
}

private func reconciliationBackfill_TB13_listThrowFailClosedNoSideEffect() async throws -> Int {
    // stub listDirectory throw → 对账 → 断言 WAL 行数==0 + lastReconciledAt 不更新（节流不更新）
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [D63] T-B13 \(msg)"); throw D63Failure.assertion("T-B13 \(msg)") }
        n += 1
    }
    let f = try D63Fixture(vault: "d63_tb13", rootObjectId: "tb13_root", rootRemotePath: "/d63_tb13_root")
    defer { f.cleanup() }
    try f.addLocalOnlyFile(objectId: "tb13_file", name: "failclosed.txt")
    try f.seedCache(objectId: "tb13_file", name: "failclosed.txt", content: "d63 tb13 payload")
    f.storage.listErrorPaths.insert("/d63_tb13_root")
    f.storage.listResponses["/d63_tb13_root"] = []
    f.configure()
    await f.reconcile()
    let walCount = try f.walRows(objectId: "tb13_file").count
    try expect(walCount == 0, "list throw→零 WAL 行（fail-closed，count=\(walCount)）")
    try expect(f.lastReconciledAt == nil, "lastReconciledAt 不应更新（节流不更新）")
    print("  ✅ [D63] T-B13 list throw→fail-closed 零副作用（\(n) 断言）")
    return n
}

private func reconciliationBackfill_TB14_def151DrainReevalCancelsNewRow() async throws -> Int {
    // 补推入队（committed 行）→ 规则再加 → drain reevaluateCommittedWAL → 断言新行 phase='cancelled'（正确语义非缺陷）
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [D63] T-B14 \(msg)"); throw D63Failure.assertion("T-B14 \(msg)") }
        n += 1
    }
    let f = try D63Fixture(vault: "d63_tb14", rootObjectId: "tb14_root", rootRemotePath: "/d63_tb14_root")
    defer { f.cleanup(); f.cleanupVaultRules() }
    try f.addLocalOnlyFile(objectId: "tb14_file", name: "def151.tmp")
    try f.seedCache(objectId: "tb14_file", name: "def151.tmp", content: "d63 tb14 payload")
    f.storage.listResponses["/d63_tb14_root"] = []
    f.configure()
    await f.reconcile()
    let committed = try f.walRows(objectId: "tb14_file").filter { $0.phase == "committed" }
    try expect(!committed.isEmpty, "补推应创建 committed WAL 行")
    // 规则再加 + drain reevaluate → cancel 新行
    IgnoreRuleEngine.shared.setVaultRules(vaultId: f.vault, content: "*.tmp")
    f.service?.ignoreRuleMatcher = {
        IgnoreRuleEngine.shared.shouldIgnore(path: $0, name: $1, isDirectory: $2, vaultId: $3)
    }
    f.service?.reevaluateIgnoreRules(scope: f.vault)
    let cancelled = try f.walRows(objectId: "tb14_file").filter { $0.phase == "cancelled" }
    try expect(!cancelled.isEmpty, "drain reevaluate 应 cancel 新 committed 行")
    print("  ✅ [D63] T-B14 DEF-151 drain reeval cancels new row（\(n) 断言）")
    return n
}

// MARK: - T-B15（DEF-196，AD-128 R-1=A 补偿 CAS 回退+R-3=A 反向判别并入）

/// DEF-196 主回归：claim 成功 → commitGeneration 失败（DROP TABLE sync_change_log 使四写之④ prepare
/// 失败→withTransaction 整体回滚，learnings #63 D.1.3 R1 T-9 等价触发器）→ 补偿 CAS 回退 localOnly。
/// 防恒真复验口径（learnings #63②）：补偿代码临时删除/注释后 T-B15-1 必须转 FAIL
///（syncStatus=="localCommitted"）——证据登记 impl-notes §3。
private func reconciliationBackfill_TB15_def196ClaimCompensation() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [D63] T-B15 \(msg)"); throw D63Failure.assertion("T-B15 \(msg)") }
        n += 1
    }
    // 阶段 A：DROP 注入点必须在 configure() 之后——SyncService init（SyncService.swift:107）打开 db 时
    // 会跑 SyncDatabaseSchema.ensure（:337）重建被 DROP 的表，先 DROP 后 configure 会让注入失效。
    let f = try D63Fixture(vault: "d63_tb15", rootObjectId: "tb15_root", rootRemotePath: "/d63_tb15_root")
    defer { f.cleanup() }
    try f.addLocalOnlyFile(objectId: "tb15_file", name: "orphan.txt")
    try f.seedCache(objectId: "tb15_file", name: "orphan.txt", content: "d63 tb15 payload")
    f.storage.listResponses["/d63_tb15_root"] = []
    f.configure()
    try f.dropChangeLogTable()
    let stagingBefore = try f.stagingFileCount()
    await f.reconcile()
    let failedItem = try f.item("tb15_file")
    try expect(failedItem?.syncStatus == "localOnly",
               "T-B15-1 补偿 CAS 回退成功（非 localCommitted 孤儿，实际 \(failedItem?.syncStatus ?? "nil")）")
    try expect(failedItem?.currentGeneration == nil, "T-B15-2 无代次关联残留（current_generation=NULL）")
    try expect(try f.walRows(objectId: "tb15_file").isEmpty,
               "T-B15-3 无孤儿 committed WAL 行（spec §3.1 消费侧不可见=零写入）")
    try expect(try f.generationCount(objectId: "tb15_file") == 0,
               "T-B15-4 无 item_generations 残留（count=\(try f.generationCount(objectId: "tb15_file"))）")
    try expect(try f.stagingFileCount() == stagingBefore,
               "T-B15-5 staged 顺手清理（pending_uploads delta==0，前=\(stagingBefore) 后=\(try f.stagingFileCount())）")
    // 下轮可重试：重建表（ensure 幂等）后节流穿透二次对账——fetchLocalOnlyChildren 谓词重新命中
    //（治「孤儿行被 localOnly 谓词永久排除」核心后果）。
    try SyncDatabaseSchema.ensure(on: f.conn)
    await f.reconcile(at: f.epoch.addingTimeInterval(301))
    let retryRows = try f.walRows(objectId: "tb15_file")
    let retryStatus = try f.item("tb15_file")?.syncStatus
    try expect(retryRows.count == 1 && retryRows.first?.phase == "committed" && retryStatus == "localCommitted",
               "T-B15-6 下轮重试成功（WAL==1 phase=committed 且 localCommitted；rows=\(retryRows.count) status=\(retryStatus ?? "nil")）")

    // 阶段 B（反向判别，AD-128 R-3=A 并入 T-B15）：acceptSavePersistent 注入失败——commitGeneration
    // 已成功（current_generation 已非 NULL+committed WAL 已存）→ 补偿谓词 IS NULL 不匹配零变更
    // **不回退**（该行非孤儿：spec §2.2 不变量成立，spec §5 WAL 悬空对账可救方向）。
    let fr = try D63Fixture(vault: "d63_tb15r", rootObjectId: "tb15r_root", rootRemotePath: "/d63_tb15r_root")
    defer { fr.cleanup() }
    try fr.addLocalOnlyFile(objectId: "tb15r_file", name: "rescue.txt")
    try fr.seedCache(objectId: "tb15r_file", name: "rescue.txt", content: "d63 tb15r payload")
    fr.storage.listResponses["/d63_tb15r_root"] = []
    fr.configure()
    fr.service?.journalFaultInjector = { point in
        if point == .enqueuePrepared {
            throw D63Failure.assertion("d63 tb15r 注入 acceptSavePersistent 失败（enqueuePrepared）")
        }
    }
    await fr.reconcile()
    fr.service?.journalFaultInjector = nil
    let reverseStatus = try fr.item("tb15r_file")?.syncStatus
    try expect(reverseStatus == "localCommitted",
               "T-B15-R1 acceptSavePersistent 失败不回退（generation 非 NULL 判别正确，实际 \(reverseStatus ?? "nil")）")
    try expect(try fr.walRows(objectId: "tb15r_file").contains { $0.phase == "committed" },
               "T-B15-R2 committed WAL 行存在（spec §5 可救方向）")
    print("  ✅ [D63] T-B15 DEF-196 补偿 CAS 回退+反向判别（\(n) 断言）")
    return n
}

// T-B16：DEF-196 返修（AD-130 R-2=A）——生产形态真实通道桩（reviewer 🔴-1 根因复现+R-1 修复验证）。
// 与 T-B15（nil 夹具）互补：T-B15 证明 gen-NULL 形态补偿有效，T-B16 证明生产形态经 R-1 claim 置 NULL 后
// 补偿谓词 IS NULL 命中→回退 localOnly。DEF-204（源头根治）前生产形态=悬空非 NULL 代次（修前谓词对悬空
// 非 NULL 行永不命中致孤儿滞留）；DEF-204 后 revert 同语句置 NULL，生产形态即 NULL（claim 置 NULL 转冗余
// no-op，补偿谓词 IS NULL 立即命中）。T-B16 仍验证 claim/补偿/回滚链完整性对 NULL 形态生效。
// 通道=T-B5 :209-225 真实生产范式：committer.commitGeneration→reevaluateCommittedWAL→revertCancelledSyncStatus。
private func reconciliationBackfill_TB16_def196ProductionFormClaimCompensation() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [D63] T-B16 \(msg)"); throw D63Failure.assertion("T-B16 \(msg)") }
        n += 1
    }
    // 阶段 ①：D63Fixture 新 vault（键空间隔离，learnings #60/#62）。
    let f = try D63Fixture(vault: "d63_tb16", rootObjectId: "tb16_root", rootRemotePath: "/d63_tb16_root")
    defer { f.cleanup() }
    // 阶段 ②：真实生产通道产出 localOnly 行（T-B5 :209-225 先例）——committer.commitGeneration（createFile，
    // payload 实写）落 localCommitted+代次 G1 → reevaluateCommittedWAL(shouldIgnore 恒 true) 取消 →
    // revertCancelledSyncStatus 回退 localOnly（D.6.1.3：UPDATE sync_status/updated_at + DELETE item_generations 行，
    // current_generation 保留悬空旧 G1 非 NULL）。
    let payload = f.root.appendingPathComponent("tb16-payload.bin")
    try Data("d63 tb16 old payload".utf8).write(to: payload)
    let committer = SyncGenerationCommitter(syncDatabase: f.conn, vaultId: f.vault)
    _ = try committer.commitGeneration(payloadURL: payload, objectId: "tb16_file",
        parentId: "tb16_root", name: "was-orphan.txt", isDirectory: false,
        remotePath: "/d63_tb16_root/was-orphan.txt", operationType: "createFile",
        expectedBaseETag: nil, currentETag: nil)
    let walQueue = SyncOperationsWALQueue(syncDatabase: f.conn, vaultId: f.vault)
    let cancelledCount = try walQueue.reevaluateCommittedWAL(vaultId: f.vault, shouldIgnore: { _, _, _, _ in true })
    let reverted = try walQueue.revertCancelledSyncStatus(vaultId: f.vault)
    guard cancelledCount == 1, reverted == 1 else {
        throw D63Failure.assertion("T-B16 夹具自证失败：cancelled=\(cancelledCount ?? -1) reverted=\(reverted)（D.6.1.3 通道异常）")
    }
    // 阶段 ③首断言=生产形态自证：D.6.1.3 回退后 item().currentGeneration == nil（DEF-204 源头根治：
    // revert UPDATE 同语句置 current_generation=NULL，generation 行已 DELETE 后无悬空代次指针）。
    // DEF-204 前此断言为 != nil（悬空非 NULL 代次指针），DEF-196 claim 侧兜底置 NULL 清除；DEF-204 在
    // 源头清零后生产形态即 NULL（claim 侧兜底转为 defense-in-depth 冗余，learnings #63 返修中和触发器重评）。
    let productionItem = try f.item("tb16_file")
    guard productionItem?.syncStatus == "localOnly" else {
        throw D63Failure.assertion("T-B16 夹具自证失败：D.6.1.3 回退后非 localOnly（实际 \(productionItem?.syncStatus ?? "nil")）")
    }
    try expect(productionItem?.currentGeneration == nil,
               "T-B16-1 生产形态自证（DEF-204 源头清零）：current_generation IS NULL（revert 同语句置 NULL；实际 \(productionItem?.currentGeneration ?? "nil")）")
    // 阶段 ④：seedCache+listResponses 空表+configure()+dropChangeLogTable()（与 T-B15 同款 DROP 注入，
    // configure 之后顺序钉死：SyncService init 跑 ensure 重建表，先 DROP 后 configure 会让注入失效）。
    try f.seedCache(objectId: "tb16_file", name: "was-orphan.txt", content: "d63 tb16 cache")
    f.storage.listResponses["/d63_tb16_root"] = []
    f.configure()
    try f.dropChangeLogTable()
    let stagingBefore = try f.stagingFileCount()
    // 阶段 ⑤：reconcile → claim 置 NULL（R-1，DEF-204 后为冗余 no-op）→ commitGeneration 因 change_log
    // 表缺失四写回滚 → 列还原为 NULL（claim 前即 NULL，回滚还原 NULL）→ 补偿谓词 current_generation IS NULL
    // 命中 → 回退 localOnly。DEF-204 后此路径仍验证补偿对 NULL 形态生效（claim/补偿/回滚链完整性不变）。
    await f.reconcile()
    let failedItem = try f.item("tb16_file")
    try expect(failedItem?.syncStatus == "localOnly",
               "T-B16-2 补偿对生产形态生效（回退 localOnly，非 localCommitted 孤儿；实际 \(failedItem?.syncStatus ?? "nil")）")
    try expect(failedItem?.currentGeneration == nil,
               "T-B16-3 R-1 卫生化生效（claim 置 NULL 后补偿回退，current_generation=NULL；实际 \(failedItem?.currentGeneration ?? "nil")）")
    // T-B16 真实通道阶段②产出 1 行 cancelled WAL（committer 入队→reevaluate 取消），reconcile 后仍残留
    //（cancelled 终态行不清理）；断言无新增 committed 行（四写回滚零写入），非 walRows 为空。
    let tb16Rows = try f.walRows(objectId: "tb16_file")
    try expect(tb16Rows.allSatisfy { $0.phase == "cancelled" } && !tb16Rows.contains { $0.phase == "committed" },
               "T-B16-4 无孤儿 committed WAL 行（四写回滚零写入；仅阶段② cancelled 残留 \(tb16Rows.count) 行）")
    try expect(try f.generationCount(objectId: "tb16_file") == 0,
               "T-B16-5 无 item_generations 残留（D.6.1.3 已 DELETE+commitGeneration 回滚不新增；count=\(try f.generationCount(objectId: "tb16_file"))）")
    try expect(try f.stagingFileCount() == stagingBefore,
               "T-B16-6 staged 顺手清理（pending_uploads delta==0，前=\(stagingBefore) 后=\(try f.stagingFileCount())）")
    print("  ✅ [D63] T-B16 DEF-196 生产形态真实通道桩（\(n) 断言）")
    return n
}

// MARK: - D63 夹具（C.2.2 ReconciliationStorageV2/Network/fixture 形态副本，file-private 隔离）

private enum D63Failure: Error { case assertion(String) }

private struct D63WALRow {
    let operationId: String
    let objectId: String
    let operationType: String
    let phase: String
    let expectedBaseETag: String?
    let lastErrorCode: String?
}

private struct D63ItemRow {
    let syncStatus: String
    let etag: String?
    let currentGeneration: String?
}

/// 对齐 C.2.2 ReconciliationStorageV2 形态——可编程 listDirectory + listErrorPaths 抛错。
private final class D63Storage: StorageClient, @unchecked Sendable {
    var listResponses: [String: [StorageResource]] = [:]
    var listErrorPaths: Set<String> = []
    func listDirectory(path: String) async throws -> [StorageResource] {
        if listErrorPaths.contains(path) {
            throw D63Failure.assertion("d63 stub listDirectory throw: \(path)")
        }
        return listResponses[path] ?? []
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        throw D63Failure.assertion("d63 download stub（detect-only 违例）")
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        throw D63Failure.assertion("d63 upload stub（远程写零触碰红线）")
    }
    func createDirectory(path: String) async throws {
        throw D63Failure.assertion("d63 createDirectory stub（远程写零触碰红线）")
    }
    func exists(path: String) async throws -> Bool { return false }
    func delete(path: String) async throws {
        throw D63Failure.assertion("d63 delete stub（远程写零触碰红线）")
    }
    func move(from sourcePath: String, to destinationPath: String) async throws {
        throw D63Failure.assertion("d63 move stub（远程写零触碰红线）")
    }
}

/// 对齐 C.2.2 ReconciliationNetwork 形态——NetworkMonitorServiceProtocol 空实现。
private final class D63Network: NetworkMonitorServiceProtocol, @unchecked Sendable {
    var currentStatus: NetworkStatus { .online }
    var isOnline: Bool { true }
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

/// 加密 VFS 桩——isEncrypted=true 触发补推加密分流（T-B9）。
private final class D63EncryptedVFS: SyncVaultAccess {
    let vaultId: String?
    let isEncrypted: Bool = true
    init(vaultId: String?) { self.vaultId = vaultId }
    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?,
                    progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        throw D63Failure.assertion("d63 vfs upload stub")
    }
    func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws {
        throw D63Failure.assertion("d63 vfs download stub")
    }
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem {
        throw D63Failure.assertion("d63 vfs createDirectory stub")
    }
    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws {
        throw D63Failure.assertion("d63 vfs deleteRemoteItem stub")
    }
    func deleteFromLocalDatabaseOnly(itemId: String) {}
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws {}
}

/// D63 统一夹具——封装 sync_v2.db + SyncService + 可编程 storage，对齐 C.2.2 c22OpenDb/c22Service 范式。
/// automaticallyProcessesQueue=false 使 acceptSavePersistent 内 processSyncQueue 为 no-op，WAL phase 滞留 'committed' 可查。
private final class D63Fixture {
    let vault: String
    let rootObjectId: String
    let rootRemotePath: String
    let root: URL
    let conn: SQLiteConnection
    let store: SyncMetadataStore
    let queue: OfflineSyncQueue
    let storage: D63Storage
    let epoch: Date
    private(set) var service: SyncService?
    /// AD-126 R-2：configuredVFS 为 weak var（SyncService.swift:39），夹具须强持 VFS 实例至
    /// reconcile 完成后，否则 weak 引用在 configure 返回后归零→isEncrypted=false→补推降级 .upload。
    /// 仅 T-B9 传入 vfs；其余桩 retainedVFS=nil，零行为影响。
    private var retainedVFS: (any SyncVaultAccess)?

    init(vault: String, rootObjectId: String, rootRemotePath: String) throws {
        self.vault = vault
        self.rootObjectId = rootObjectId
        self.rootRemotePath = rootRemotePath
        self.root = FileManager.default.temporaryDirectory
            .appendingPathComponent("d63_\(vault)_\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        // vault 目录（CloudDrivePaths.vaultDirectory 形态=SyncService openSyncDatabase 同路径）
        let vaultDir = CloudDrivePaths.vaultDirectory(for: vault)
        try FileManager.default.createDirectory(at: vaultDir, withIntermediateDirectories: true)
        let dbURL = vaultDir.appendingPathComponent("sync_v2.db")
        self.conn = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
        try SyncDatabaseSchema.ensure(on: conn)
        // 根目录行（synced，FK RESTRICT 前提）
        self.epoch = Date().addingTimeInterval(301)
        let now = epoch.timeIntervalSince1970
        try Self.insertItem(conn: conn, vault: vault, objectId: rootObjectId, parentId: nil,
                            name: "Root", isDirectory: true, remotePath: rootRemotePath,
                            size: 0, etag: "root_etag", syncStatus: "synced",
                            now: now, remoteModifiedAt: nil, currentGeneration: nil)
        self.store = SyncMetadataStore(metadataURL: root.appendingPathComponent("d63_meta.json"), vaultId: vault)
        self.queue = OfflineSyncQueue(queueURL: root.appendingPathComponent("d63_queue.db"))
        self.storage = D63Storage()
    }

    func configure(vfs: (any SyncVaultAccess)? = nil) {
        // AD-126 R-2：先强持 VFS，再注入 SyncService（weak 配置）——保证 reconcile 期间 configuredVFS 存活。
        self.retainedVFS = vfs
        let svc = SyncService(vaultId: vault, metadataStore: store, queue: queue,
                              networkMonitor: D63Network(),
                              automaticallyProcessesQueue: false, notifiesFileProvider: false)
        svc.configure(storageClient: storage, vfs: vfs)
        service = svc
    }

    func reconcile(at: Date? = nil) async {
        await service?.reconcileRemoteDirectory(now: at ?? epoch)
    }

    var lastReconciledAt: Date? { service?.lastReconciledAt }

    func addLocalOnlyFile(objectId: String, name: String) throws {
        let rp = "\(rootRemotePath)/\(name)"
        let now = epoch.timeIntervalSince1970
        try Self.insertItem(conn: conn, vault: vault, objectId: objectId, parentId: rootObjectId,
                            name: name, isDirectory: false, remotePath: rp,
                            size: 0, etag: nil, syncStatus: "localOnly",
                            now: now, remoteModifiedAt: nil, currentGeneration: nil)
    }

    func addSyncedFile(objectId: String, name: String, etag: String) throws {
        let rp = "\(rootRemotePath)/\(name)"
        let now = epoch.timeIntervalSince1970
        try Self.insertItem(conn: conn, vault: vault, objectId: objectId, parentId: rootObjectId,
                            name: name, isDirectory: false, remotePath: rp,
                            size: 100, etag: etag, syncStatus: "synced",
                            now: now, remoteModifiedAt: now, currentGeneration: nil)
    }

    /// backfill 成功前提：localOnly 行的 metadataStore.getMetadataPersistent(fileId:)?.localPath 必须非空且文件存在。
    func seedCache(objectId: String, name: String, content: String) throws {
        let cacheFile = root.appendingPathComponent("\(objectId).cache")
        try content.data(using: .utf8)!.write(to: cacheFile)
        let metadata = FileMetadata(fileId: objectId, name: name, parentId: rootObjectId,
                                    isDirectory: false, syncStatus: .localOnly,
                                    localPath: cacheFile.path,
                                    remotePath: "\(rootRemotePath)/\(name)")
        try store.updateMetadataPersistent(metadata)
    }

    func item(_ objectId: String) throws -> D63ItemRow? {
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
            SELECT sync_status, etag, current_generation FROM sync_items
            WHERE vault_id = ? AND object_id = ? LIMIT 1;
            """)
        stmt.bindText(vault, at: 1)
        stmt.bindText(objectId, at: 2)
        guard stmt.step() == SQLITE_ROW else { return nil }
        return D63ItemRow(
            syncStatus: stmt.columnText(at: 0),
            etag: stmt.columnOptionalText(at: 1),
            currentGeneration: stmt.columnOptionalText(at: 2)
        )
    }

    func walRows(objectId: String? = nil) throws -> [D63WALRow] {
        var sql = """
            SELECT operation_id, object_id, operation_type, phase, expected_base_etag, last_error_code
            FROM sync_operations_wal WHERE vault_id = ?
            """
        if objectId != nil { sql += " AND object_id = ?" }
        sql += " ORDER BY created_at;"
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
        stmt.bindText(vault, at: 1)
        if let oid = objectId { stmt.bindText(oid, at: 2) }
        var rows: [D63WALRow] = []
        while stmt.step() == SQLITE_ROW {
            rows.append(D63WALRow(
                operationId: stmt.columnText(at: 0),
                objectId: stmt.columnText(at: 1),
                operationType: stmt.columnText(at: 2),
                phase: stmt.columnText(at: 3),
                expectedBaseETag: stmt.columnOptionalText(at: 4),
                lastErrorCode: stmt.columnOptionalText(at: 5)
            ))
        }
        return rows
    }

    func tombstoneCount() throws -> Int {
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql:
            "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id = ?;")
        stmt.bindText(vault, at: 1)
        guard stmt.step() == SQLITE_ROW else { return 0 }
        return Int(stmt.columnInt64(at: 0))
    }

    /// DEF-196 T-B15-4：item_generations 行数查询助手（walRows 同范式）。
    func generationCount(objectId: String) throws -> Int {
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql:
            "SELECT COUNT(*) FROM item_generations WHERE vault_id = ? AND object_id = ?;")
        stmt.bindText(vault, at: 1)
        stmt.bindText(objectId, at: 2)
        guard stmt.step() == SQLITE_ROW else { return 0 }
        return Int(stmt.columnInt64(at: 0))
    }

    /// DEF-196 T-B15-5：pending_uploads staging 目录文件计数（补偿顺手清理判据；目录不存在=0）。
    func stagingFileCount() throws -> Int {
        let dir = queue.persistenceURL.deletingLastPathComponent().appendingPathComponent("pending_uploads")
        guard let entries = try? FileManager.default.contentsOfDirectory(atPath: dir.path) else { return 0 }
        return entries.count
    }

    /// DEF-196 T-B15 失败注入触发器：DROP TABLE sync_change_log（learnings #63 D.1.3 R1 T-9 等价先例）——
    /// commitGeneration 四写之④ insertChangeLog prepare 失败→withTransaction 整体回滚，复现 claim 后孤儿现场。
    /// 用后必须 SyncDatabaseSchema.ensure(on:) 重建（幂等）再跑「下轮重试」段。夹具键空间隔离（d63_ 前缀+
    /// 独立 vault 目录，learnings #60/#62），DROP 影响面不串桩。
    func dropChangeLogTable() throws {
        var err: UnsafeMutablePointer<Int8>?
        let rc = sqlite3_exec(try conn.getHandle(), "DROP TABLE sync_change_log;", nil, nil, &err)
        guard rc == SQLITE_OK else {
            let msg = err.map { String(cString: $0) } ?? "unknown"
            sqlite3_free(err)
            throw D63Failure.assertion("DROP TABLE sync_change_log failed: \(msg)")
        }
    }

    func cleanup() {
        service?.syncDatabase?.close()
        queue.conn.close()
        conn.close()
        try? FileManager.default.removeItem(at: root)
        try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault))
    }

    func cleanupVaultRules() {
        IgnoreRuleEngine.shared.setVaultRules(vaultId: vault, content: "")
    }

    private static func insertItem(conn: SQLiteConnection, vault: String, objectId: String,
                                   parentId: String?, name: String, isDirectory: Bool,
                                   remotePath: String, size: Int64, etag: String?,
                                   syncStatus: String, now: Double,
                                   remoteModifiedAt: Double?, currentGeneration: String?) throws {
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
            INSERT INTO sync_items(
                vault_id, object_id, parent_id, name, is_directory, size, etag, remote_path,
                local_modified_at, remote_modified_at, sync_status, pin_policy,
                current_generation, created_at, updated_at)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
            """)
        stmt.bindText(vault, at: 1)
        stmt.bindText(objectId, at: 2)
        stmt.bindOptionalText(parentId, at: 3)
        stmt.bindText(name, at: 4)
        stmt.bindBool(isDirectory, at: 5)
        stmt.bindInt64(size, at: 6)
        stmt.bindOptionalText(etag, at: 7)
        stmt.bindText(remotePath, at: 8)
        stmt.bindDouble(now, at: 9)
        stmt.bindOptionalDouble(remoteModifiedAt, at: 10)
        stmt.bindText(syncStatus, at: 11)
        stmt.bindText("automatic", at: 12)
        stmt.bindOptionalText(currentGeneration, at: 13)
        stmt.bindDouble(now, at: 14)
        stmt.bindDouble(now, at: 15)
        guard stmt.step() == SQLITE_DONE else {
            throw D63Failure.assertion("D63Fixture.insertItem step failed for \(objectId)")
        }
    }
}
