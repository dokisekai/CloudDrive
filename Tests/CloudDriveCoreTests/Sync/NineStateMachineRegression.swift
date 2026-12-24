//
//  NineStateMachineRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.1.1「9 态状态机迁移在 Baidu vault 的落地验证」（分析 §5 实施步骤 + §7 T-1~T-18 断言清单）。
//    T-1~T-9   九态触达（cloudOnly/localCommitted/sending/synced/conflict/pendingDelete/deleted/retryWait/staging 瞬态）
//    T-10~T-12  D-12 localOnly 锚点（needsSync/syncPriority + v2 revert + 入队闸门静态锚）
//    T-13~T-16  UI/日志可见性静态锚（FileProviderItem/FileProgressPublisher/退避数学/legacy 镜像桥）
//    T-17~T-18  退避数学（序列 [2,4,8,16,32,64,128,256] + ceiling 300）
//
//  DEF-174 注记（AD-113 R-2A，AD-94 随池不修）：
//    localCommitted / deleted 为 sync_v2.sync_items.sync_status 裸字符串值，非 SyncStatus 枚举 case。
//    本套件 T-2/T-7/T-8/T-9/T-11 断言用裸字符串等值（与生产 v2 轨道消费方一致：DirectoryReconciliation/
//    SyncEnumerationWriter/PayloadJanitor/JournalRecovery 全部用裸字符串 SQL 谓词，不经 SyncStatus(rawValue:)）。
//    DEF-174 无功能断链（双轨制：legacy sync_metadata 表永不含这两个裸字符串，SyncStatus(rawValue:) 返 nil
//    路径在生产中不可达）。本任务不修 DEF-174（AD-94 裁决随池），仅如实登记。
//
//  spec 引用：sync-specification.md §2.2 九态语义约束表 + §3.1 phase 枚举值语义表。
//  防吞并：不重做 D.1.2（DDL）/D.1.3（提交）/D.2.1（CAS）/D.2.2（网络恢复）/D.6.1.x（忽略规则）/
//         D.6.4（sending 免疫 T-25~T-28）/D.6.5（入队闸门 T-G1~T-G7）已验收领土，仅引用闭环结论。
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import CloudDriveSync

private struct NineStateMachineFailure: Error, CustomStringConvertible {
    let description: String
}

/// 9 态状态机全景验证入口（由 main.swift 两处注册块调用）。
public func runNineStateMachineRegressionTests() throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw NineStateMachineFailure(description: description) }
        checks += 1
        print("  ✅ [NineStateMachine] PASSED: \(description)")
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🌀  Running Nine-State Machine Regressions (REQ001-D.1.1)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // ── 夹具：临时 sync_v2.db + ensure 六表（对齐 IgnoreRulesWALReevaluationRegression:56 范式）──
    let tmpRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("d11-nine-state-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpRoot) }

    let dbURL = tmpRoot.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    let payloadURL = tmpRoot.appendingPathComponent("d11-payload.bin")
    try Data("REQ001-D.1.1 九态状态机验证 payload — 你好世界".utf8).write(to: payloadURL)

    // vault 键空间隔离（learnings #60）：d11_ 前缀 + 每组断言独立 vaultId，零互相污染。
    let prefix = "d11_\(String(UUID().uuidString.prefix(8)))"
    let vaultT1  = "\(prefix)_t1"
    let vaultT2  = "\(prefix)_t2"
    let vaultT3  = "\(prefix)_t3"
    let vaultT4  = "\(prefix)_t4"
    let vaultT5  = "\(prefix)_t5"
    let vaultT6  = "\(prefix)_t6"
    let vaultT7  = "\(prefix)_t7"
    let vaultT8  = "\(prefix)_t8"
    let vaultT9  = "\(prefix)_t9"
    let vaultT11 = "\(prefix)_t11"
    let vaultT17 = "\(prefix)_t17"
    let vaultT18 = "\(prefix)_t18"

    // 辅助：committer/queue 工厂（同 connection，vaultId 隔离行空间）
    func makeCommitter(_ vid: String) -> SyncGenerationCommitter {
        SyncGenerationCommitter(syncDatabase: connection, vaultId: vid)
    }
    func makeQueue(_ vid: String) -> SyncOperationsWALQueue {
        SyncOperationsWALQueue(syncDatabase: connection, vaultId: vid)
    }

    // 辅助：sync_items.sync_status 读取
    func syncStatusOf(_ vid: String, _ oid: String) throws -> String {
        try scalarText(handle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vid)' AND object_id='\(oid)';")
    }

    // 辅助：sync_operations_wal.phase 读取
    func phaseOf(_ opId: String) throws -> String {
        try scalarText(handle, "SELECT phase FROM sync_operations_wal WHERE operation_id='\(opId)';")
    }

    // 辅助：fixture INSERT sync_items（模拟 SyncEnumerationWriter 枚举落库 cloudOnly 路径）
    func insertFixtureItem(_ vid: String, _ oid: String, _ name: String, _ remotePath: String,
                           _ status: String, etag: String? = nil) throws {
        let now = Date().timeIntervalSince1970
        let etagSql = etag ?? "NULL"
        try execSQL(handle, "INSERT INTO sync_items (vault_id, object_id, parent_id, name, is_directory, size, etag, remote_path, local_modified_at, remote_modified_at, sync_status, pin_policy, current_generation, created_at, updated_at) VALUES ('\(vid)', '\(oid)', NULL, '\(name)', 0, 0, \(etagSql), '\(remotePath)', \(now), NULL, '\(status)', 'automatic', NULL, \(now), \(now));")
    }

    // 辅助：源码静态锚读取（对齐 DirectoryReconciliationRegression:469 sourceText 范式）
    let cwd = FileManager.default.currentDirectoryPath
    func sourceText(_ rel: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: cwd).appendingPathComponent(rel), encoding: .utf8)
    }

    // ═══════════════════════════════════════════════════════════════
    // T-1~T-9：九态触达性断言（R-a）
    // ═══════════════════════════════════════════════════════════════

    // ─────────── T-1：cloudOnly（枚举落库路径）───────────
    do {
        let oid = "obj-t1-\(UUID().uuidString)"
        try insertFixtureItem(vaultT1, oid, "t1.txt", "/t1.txt", "cloudOnly")
        let status = try syncStatusOf(vaultT1, oid)
        try expect(status == "cloudOnly",
            "T-1 cloudOnly：sync_items.sync_status=='cloudOnly'（枚举落库路径），实测='\(status)'")
    }

    // ─────────── T-2：localCommitted（裸字符串，DEF-174）───────────
    do {
        let oid = "obj-t2-\(UUID().uuidString)"
        let c = makeCommitter(vaultT2)
        _ = try c.commitGeneration(payloadURL: payloadURL, objectId: oid, parentId: nil,
                                   name: "t2.txt", isDirectory: false, remotePath: "/t2.txt",
                                   operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        let status = try syncStatusOf(vaultT2, oid)
        try expect(status == "localCommitted",
            "T-2 localCommitted：sync_items.sync_status=='localCommitted'（裸字符串 DEF-174），实测='\(status)'")
    }

    // ─────────── T-3：sending（WAL 相位，sync_status 仍 localCommitted）───────────
    do {
        let oid = "obj-t3-\(UUID().uuidString)"
        let c = makeCommitter(vaultT3)
        let q = makeQueue(vaultT3)
        let r = try c.commitGeneration(payloadURL: payloadURL, objectId: oid, parentId: nil,
                                       name: "t3.txt", isDirectory: false, remotePath: "/t3.txt",
                                       operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try q.claimWAL(operationId: r.operationId)
        let walPhase = try phaseOf(r.operationId)
        let itemStatus = try syncStatusOf(vaultT3, oid)
        try expect(walPhase == "sending" && itemStatus == "localCommitted",
            "T-3 sending：WAL phase=='sending' AND sync_status 仍=='localCommitted'（sending=WAL 相位非 sync_status），实测 phase='\(walPhase)' status='\(itemStatus)'")
    }

    // ─────────── T-4：synced（recordWALSuccess 非 delete）───────────
    do {
        let oid = "obj-t4-\(UUID().uuidString)"
        let c = makeCommitter(vaultT4)
        let q = makeQueue(vaultT4)
        let r = try c.commitGeneration(payloadURL: payloadURL, objectId: oid, parentId: nil,
                                       name: "t4.txt", isDirectory: false, remotePath: "/t4.txt",
                                       operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try q.claimWAL(operationId: r.operationId)
        try q.recordWALSuccess(operationId: r.operationId, objectId: oid,
                               generationId: r.generationId, etag: "etag-t4", operationType: nil)
        let itemStatus = try syncStatusOf(vaultT4, oid)
        let walPhase = try phaseOf(r.operationId)
        try expect(itemStatus == "synced" && walPhase == "succeeded",
            "T-4 synced：sync_status=='synced' AND WAL phase=='succeeded'（recordWALSuccess 非 delete），实测 status='\(itemStatus)' phase='\(walPhase)'")
    }

    // ─────────── T-5：conflict（recordWALFailure conflict=true）───────────
    do {
        let oid = "obj-t5-\(UUID().uuidString)"
        let c = makeCommitter(vaultT5)
        let q = makeQueue(vaultT5)
        let r = try c.commitGeneration(payloadURL: payloadURL, objectId: oid, parentId: nil,
                                       name: "t5.txt", isDirectory: false, remotePath: "/t5.txt",
                                       operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        try q.recordWALFailure(operationId: r.operationId, errorMessage: "fixture conflict",
                               conflict: true, isAuth: false, isPermanent: false, retryCount: 0)
        let status = try syncStatusOf(vaultT5, oid)
        try expect(status == "conflict",
            "T-5 conflict：sync_status=='conflict'（recordWALFailure conflict=true），实测='\(status)'")
    }

    // ─────────── T-6：pendingDelete（commitDelete 两步夹具）───────────
    // 先 commitGeneration 建行，再 commitDelete 标记 pendingDelete（Committer:304 existed→:350 markItemPendingDelete）。
    do {
        let oid = "obj-t6-\(UUID().uuidString)"
        let c = makeCommitter(vaultT6)
        _ = try c.commitGeneration(payloadURL: payloadURL, objectId: oid, parentId: nil,
                                   name: "t6.txt", isDirectory: false, remotePath: "/t6.txt",
                                   operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try c.commitDelete(objectId: oid, parentId: nil, name: "t6.txt",
                               isDirectory: false, remotePath: "/t6.txt", expectedBaseETag: nil)
        let status = try syncStatusOf(vaultT6, oid)
        try expect(status == "pendingDelete",
            "T-6 pendingDelete：sync_status=='pendingDelete'（commitDelete），实测='\(status)'")
    }

    // ─────────── T-7：deleted（recordWALSuccess operationType="delete"，DEF-174）───────────
    // commitDelete 建行+WAL delete 操作 → claimWAL → recordWALSuccess(operationType:"delete")
    // → WALQueue:207-211 sync_status='deleted' 分支。
    do {
        let oid = "obj-t7-\(UUID().uuidString)"
        let c = makeCommitter(vaultT7)
        let q = makeQueue(vaultT7)
        let r = try c.commitDelete(objectId: oid, parentId: nil, name: "t7.txt",
                                   isDirectory: false, remotePath: "/t7.txt", expectedBaseETag: nil)
        _ = try q.claimWAL(operationId: r.operationId)
        try q.recordWALSuccess(operationId: r.operationId, objectId: oid,
                               generationId: r.generationId, etag: nil, operationType: "delete")
        let status = try syncStatusOf(vaultT7, oid)
        try expect(status == "deleted",
            "T-7 deleted：sync_status=='deleted'（recordWALSuccess operationType=\"delete\"，裸字符串 DEF-174），实测='\(status)'")
    }

    // ─────────── T-8：retryWait（退避条件态）───────────
    // recordWALFailure(transient) → phase='committed' + next_retry_at IS NOT NULL + sync_status='localCommitted'。
    do {
        let oid = "obj-t8-\(UUID().uuidString)"
        let c = makeCommitter(vaultT8)
        let q = makeQueue(vaultT8)
        let r = try c.commitGeneration(payloadURL: payloadURL, objectId: oid, parentId: nil,
                                       name: "t8.txt", isDirectory: false, remotePath: "/t8.txt",
                                       operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        try q.recordWALFailure(operationId: r.operationId, errorMessage: "fixture transient",
                               conflict: false, isAuth: false, isPermanent: false, retryCount: 0)
        let walPhase = try phaseOf(r.operationId)
        let nextRetry = try scalarOptionalDouble(handle,
            "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(r.operationId)';")
        let itemStatus = try syncStatusOf(vaultT8, oid)
        let nextRetryStr = nextRetry.map { String($0) } ?? "nil"
        try expect(walPhase == "committed" && nextRetry != nil && itemStatus == "localCommitted",
            "T-8 retryWait：phase=='committed' AND next_retry_at IS NOT NULL AND sync_status=='localCommitted'（退避条件态），实测 phase='\(walPhase)' nextRetry=\(nextRetryStr) status='\(itemStatus)'")
    }

    // ─────────── T-9：staging 瞬态（原子跃迁不持久化 staging）───────────
    // commitGeneration 前无 sync_items 行 → 后直接 'localCommitted'（spec §4.1 流水线 staging→localCommitted 原子）。
    do {
        let oid = "obj-t9-\(UUID().uuidString)"
        let c = makeCommitter(vaultT9)
        let beforeCount = try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vaultT9)';")
        _ = try c.commitGeneration(payloadURL: payloadURL, objectId: oid, parentId: nil,
                                   name: "t9.txt", isDirectory: false, remotePath: "/t9.txt",
                                   operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        let afterStatus = try syncStatusOf(vaultT9, oid)
        try expect(beforeCount == 0 && afterStatus == "localCommitted",
            "T-9 staging 瞬态：commitGeneration 前无行(\(beforeCount)==0) AND 后直接 'localCommitted'（原子跃迁不持久化 staging），实测 status='\(afterStatus)'")
    }

    // ═══════════════════════════════════════════════════════════════
    // T-10~T-12：D-12 localOnly 锚点断言（R-e）
    // ═══════════════════════════════════════════════════════════════

    // ─────────── T-10：localOnly 枚举属性（不进 WAL、不视为 dirty）───────────
    // SyncStatus.localOnly.needsSync==false（:35 default）+ syncPriority==0（:51 default）= D-12 归宿态。
    do {
        try expect(SyncStatus.localOnly.needsSync == false && SyncStatus.localOnly.syncPriority == 0,
            "T-10 localOnly.needsSync==false AND syncPriority==0（不进 WAL、不视为 dirty，D-12）")
    }

    // ─────────── T-11：localOnly v2 写入（revertCancelledSyncStatus etag=nil）───────────
    // 先 commitGeneration 建行（etag=NULL）→ 造 phase='cancelled'+IGNORED_CANCELLED 行
    // → revertCancelledSyncStatus（WALQueue:609 etag IS NULL→localOnly）。
    do {
        let oid = "obj-t11-\(UUID().uuidString)"
        let c = makeCommitter(vaultT11)
        let q = makeQueue(vaultT11)
        let r = try c.commitGeneration(payloadURL: payloadURL, objectId: oid, parentId: nil,
                                       name: "t11.txt", isDirectory: false, remotePath: "/t11.txt",
                                       operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        // 造 cancelled+IGNORED_CANCELLED 行（D.6.1.2 产物标识），etag 保持 NULL（currentETag=nil→sync_items.etag=NULL）
        try execSQL(handle,
            "UPDATE sync_operations_wal SET phase='cancelled', last_error_code='IGNORED_CANCELLED' WHERE operation_id='\(r.operationId)';")
        _ = try q.revertCancelledSyncStatus(vaultId: vaultT11)
        let status = try syncStatusOf(vaultT11, oid)
        try expect(status == "localOnly",
            "T-11 localOnly v2 写入：revertCancelledSyncStatus(etag=nil)→sync_status=='localOnly'（WALQueue:609），实测='\(status)'")
    }

    // ─────────── T-12：localOnly 不进 WAL（D.6.5✅ 入队闸门静态锚）───────────
    // 静态锚：VaultEnqueueGateRegression 入口存在（D.6.5✅ T-G1~T-G7 34 checks 已验收，不重做）。
    do {
        let gateSrc = try sourceText("Tests/CloudDriveCoreTests/Rules/VaultEnqueueGateRegression.swift")
        try expect(gateSrc.contains("func runVaultEnqueueGateRegressionTests"),
            "T-12 localOnly 不进 WAL：VaultEnqueueGateRegression 入口存在（D.6.5✅ 静态锚，不重做 T-G1~T-G7）")
    }

    // ═══════════════════════════════════════════════════════════════
    // T-13~T-16：UI/日志可见性静态锚（R-c）
    // ═══════════════════════════════════════════════════════════════

    // ─────────── T-13：FileProviderItem 可见性（error/conflict 徽章）───────────
    do {
        let src = try sourceText("Sources/CloudDriveFileProvider/Items/FileProviderItem.swift")
        let condition = "if syncMetadata?.syncStatus == .error || syncMetadata?.syncStatus == .conflict"
        let warningBranch = src.range(of: condition).map { src[$0.upperBound...].prefix { $0 != "}" } }
        try expect(warningBranch?.contains("com.clouddrive.decoration.warning") == true,
            "T-13 FileProviderItem 在同步错误或冲突时添加警告角标")
    }

    // ─────────── T-14：FileProgressPublisher 上传可见（kind: .uploading）───────────
    do {
        let src = try sourceText("Sources/CloudDriveSync/SyncService+Execution.swift")
        try expect(src.contains("kind: .uploading"),
            "T-14 FileProgressPublisher 上传可见：源码含 'kind: .uploading'（Execution:130）")
    }

    // ─────────── T-15：退避数学落地（min(300, pow(2, ...))，AD-34 R-1）───────────
    do {
        let src = try sourceText("Sources/CloudDriveSync/SyncService+Replay.swift")
        try expect(src.contains("min(300, pow(2"),
            "T-15 退避数学落地：源码含 'min(300, pow(2'（AD-34 R-1，Replay:81/:120）")
    }

    // ─────────── T-16：legacy 镜像桥（共享 completion receipt + WAL 提交）───────────
    do {
        let src = try sourceText("Sources/CloudDriveSync/SyncService+WALExecution.swift")
        try expect(src.contains("commitCompletedOperation(syncItem")
            && src.contains("metadataFallback: metadataBeforeExecution, wal: completion"),
            "T-16 legacy 镜像桥：WAL 成功经 commitCompletedOperation 同事务提交 legacy 镜像与 sync_v2")
    }

    // ═══════════════════════════════════════════════════════════════
    // T-17~T-18：退避数学断言（R-d）
    // ═══════════════════════════════════════════════════════════════

    // ─────────── T-17：退避序列 retryCount=0→7 == [2,4,8,16,32,64,128,256] ───────────
    // 公式 min(300, pow(2, min(rc+1, 8)))（AD-34 R-1）：cap=8→2^8=256<300，序列严格 2^n。
    do {
        let c17 = makeCommitter(vaultT17)
        let q17 = makeQueue(vaultT17)
        var sequence: [Int] = []
        for rc in 0...7 {
            let oid = "obj-t17-\(rc)-\(UUID().uuidString)"
            let r = try c17.commitGeneration(payloadURL: payloadURL, objectId: oid, parentId: nil,
                                             name: "t17-\(rc).txt", isDirectory: false,
                                             remotePath: "/t17-\(rc).txt", operationType: "createFile",
                                             expectedBaseETag: nil, currentETag: nil)
            let tBefore = Date().timeIntervalSince1970
            try q17.recordWALFailure(operationId: r.operationId, errorMessage: "transient-fixture",
                                     conflict: false, isAuth: false, isPermanent: false, retryCount: rc)
            let nextRetry = try scalarOptionalDouble(handle,
                "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(r.operationId)';")
            let measured = (nextRetry ?? 0) - tBefore
            sequence.append(Int(measured.rounded()))
        }
        try expect(sequence == [2, 4, 8, 16, 32, 64, 128, 256],
            "T-17 退避序列 retryCount=0→7 == [2,4,8,16,32,64,128,256]（cap=8→256<300），实测 \(sequence)")
    }

    // ─────────── T-18：退避 ceiling retryCount=100（cap 触顶）───────────
    // 公式 min(300, pow(2, min(rc+1, 8)))：rc=100 → min(101,8)=8 → pow(2,8)=256 → min(300,256)=256。
    // 内层 cap（指数≤8）限制最大 256，外层 min(300,...) 在当前 cap=8 下不触顶（256<300）。
    // 偏差登记（impl-notes §4）：分析 §7 T-18 原文「delta==300」按实际公式修正为 256。
    do {
        let c18 = makeCommitter(vaultT18)
        let q18 = makeQueue(vaultT18)
        let oid = "obj-t18-\(UUID().uuidString)"
        let r = try c18.commitGeneration(payloadURL: payloadURL, objectId: oid, parentId: nil,
                                         name: "t18.txt", isDirectory: false, remotePath: "/t18.txt",
                                         operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        let tBefore = Date().timeIntervalSince1970
        try q18.recordWALFailure(operationId: r.operationId, errorMessage: "transient-fixture-ceiling",
                                 conflict: false, isAuth: false, isPermanent: false, retryCount: 100)
        let nextRetry = try scalarOptionalDouble(handle,
            "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(r.operationId)';")
        let measured = Int(((nextRetry ?? 0) - tBefore).rounded())
        try expect(measured == 256,
            "T-18 退避 ceiling retryCount=100 → delta==256（cap=8 触顶：min(300,pow(2,min(101,8)))=min(300,256)=256），实测 \(measured)")
    }

    print("📊 [NineStateMachine] \(checks)/18 checks passed")
}

// MARK: - SQLite 查询辅助（文件级 private，对齐 WALSchedulingRegression:587 范式）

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

private func scalarOptionalDouble(_ handle: OpaquePointer, _ sql: String) throws -> Double? {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return nil }
    return stmt.columnOptionalDouble(at: 0)
}

private func execSQL(_ handle: OpaquePointer, _ sql: String) throws {
    var err: UnsafeMutablePointer<CChar>?
    let code = sqlite3_exec(handle, sql, nil, nil, &err)
    if let err { sqlite3_free(err) }
    guard code == SQLITE_OK else {
        throw NineStateMachineFailure(description: "execSQL failed (\(code)): \(sql)")
    }
}
