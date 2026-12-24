//
//  WALSchedulingRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.2.1「WAL 通道调度器」回归（分析 §6 断言全清单）。
//    T-CONC-1..3  并发领取无重复执行（同进程多 SQLiteConnection deterministic 模拟，§6.1）
//    T-BK-1..9    退避递增 2s→256s / 300s 封顶 / permanent NULL / phase 回 committed / retry_count 递增 / nextRetryDateWAL
//    T-DEP-0      dependency_ids 全 NULL 跳过拓扑检查（AD-34 R-4，拓扑留 D.2.x）
//    T-PERM-1..5  conflict→blocked / permanent→failed / auth→blocked / transient 退避 / rc>=10 永久（静态）
//    T-OK-1..3    成功路径四表落库 + payloadPath 可读 + succeeded/failed/sending/blocked 不可领取
//    T-EDGE-1..5  NULL 立即领取 / 未来 retry 不领取 / 空表双 nil / flag=false 零行为变更 / shared 无 db
//    补充：T-RESET-1（R-5 resetAbandonedWAL）/ T-OK-4（R-7 legacy 对应项删除实测）/ T-LOCK-1（R-8 consumer.lock 静态）
//
//  实现语义与 §6 措辞偏离登记（见 impl-notes §3）：permanent→'failed'、auth→'blocked'（spec DDL phase 集合；
//  §6 T-BK-6/T-PERM-2/T-PERM-3 的「phase 回 committed」措辞按最终实现断言）。
//

import Foundation
import SQLite3
import CryptoKit
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import CloudDriveSync

private struct WALSchedulingFailure: Error, CustomStringConvertible {
    let description: String
}

/// sync_operations_wal CAS 领取 + 指数退避调度回归入口（由 main.swift 两处注册块调用，L945/L997）。
public func runWALSchedulingRegressionTests() throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw WALSchedulingFailure(description: description) }
        checks += 1
        print("  ✅ [WALScheduling] PASSED: \(description)")
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🗂  Running WAL Scheduling Regressions (REQ001-D.2.1)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // ── 夹具：临时 sync_v2.db + ensure 六表（对齐 SyncCommitPipelineRegression 范式）──
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-d21-wal-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let dbURL = root.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    let payloadURL = root.appendingPathComponent("wal-payload.bin")
    try Data("REQ001-D.2.1 WAL 调度测试 payload — 你好世界".utf8).write(to: payloadURL)

    // vault 键空间隔离（教训 #60）：每组断言独立 vaultId，退避时序零互相污染。
    let vaultEmpty = "d21-empty"
    let vaultConc = "d21-conc"
    let vaultConcN = "d21-conc-n"
    let vaultOk = "d21-ok"
    let vaultOk3 = "d21-ok3"
    let vaultDep = "d21-dep"
    let vaultPerm = "d21-perm"
    let vaultBk = "d21-bk"
    let vaultBk9 = "d21-bk9"
    let vaultEdge = "d21-edge"
    let vaultEdge2 = "d21-edge2"
    let vaultReset = "d21-reset"
    let vaultR7 = "d21-r7"

    // 退避窗口断言助手：next_retry_at 与预期 back-off 的 Δ 校验（t0=调用前时刻，内部 Date() 在其后毫秒级）。
    func expectBackoffDelta(vault: String, operationId: String, expectedBackoff: Double, t0: Date, _ label: String) throws {
        let retryAt = try scalarOptionalDouble(handle,
            "SELECT next_retry_at FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_id='\(operationId)';")
        guard let retryAt else {
            throw WALSchedulingFailure(description: "\(label): next_retry_at 不应为 NULL（transient 退避必须写回）")
        }
        let delta = retryAt - t0.timeIntervalSince1970
        try expect(delta >= expectedBackoff * 0.9 && delta <= expectedBackoff + 5,
                   "\(label): next_retry_at ≈ now+\(Int(expectedBackoff))s（实测 Δ=\(String(format: "%.2f", delta))s）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-EDGE-3：空 WAL 表 → nextReadyWAL / nextRetryDateWAL 双 nil
    // ─────────────────────────────────────────────────────────────
    let emptyQueue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultEmpty)
    try expect(try emptyQueue.nextReadyWAL() == nil,
               "T-EDGE-3a: 空 WAL 表 nextReadyWAL 返回 nil（调度器装长定时器或退出）")
    try expect(try emptyQueue.nextRetryDateWAL() == nil,
               "T-EDGE-3b: 空 WAL 表 nextRetryDateWAL 返回 nil")

    // ─────────────────────────────────────────────────────────────
    // T-CONC-1：单行双消费者 CAS——A changes==1 领取成功 / B changes==0 返回 nil（§6.1 deterministic）
    // ─────────────────────────────────────────────────────────────
    let committerConc = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultConc)
    // 消费者 B/C 用独立 SQLiteConnection 指向同一 db 文件（模拟多消费者，WAL 模式并发安全）
    let connB = SQLiteConnection(dbPath: dbURL)
    let connC = SQLiteConnection(dbPath: dbURL)
    defer { connB.close(); connC.close() }
    let queueA = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultConc)
    let queueB = SyncOperationsWALQueue(syncDatabase: connB, vaultId: vaultConc)
    let queueC = SyncOperationsWALQueue(syncDatabase: connC, vaultId: vaultConc)

    let r1 = try committerConc.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-conc1-\(UUID().uuidString)", parentId: nil,
        name: "并发1.txt", isDirectory: false, remotePath: "/并发1.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let claimedA = try queueA.claimWAL(operationId: r1.operationId)
    try expect(claimedA != nil, "T-CONC-1a: 消费者 A 首次 CAS 领取成功（sqlite3_changes==1）")
    let claimedB = try queueB.claimWAL(operationId: r1.operationId)
    try expect(claimedB == nil,
               "T-CONC-1b: 消费者 B 重复 CAS 领取返回 nil（changes==0，WHERE phase='committed' 不命中）")
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(r1.operationId)';") == "sending",
               "T-CONC-1c: 单行最终 phase='sending'")
    try expect(try scalarInt64(handle,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultConc)' AND operation_id='\(r1.operationId)';") == 1,
               "T-CONC-1d: sync_operations_wal 仅 1 行（无重复领取产物）")

    // ─────────────────────────────────────────────────────────────
    // T-CONC-3：领取后另一消费者 nextReadyWAL 不返回已领取行；新 committed 行可被选中并领取
    // ─────────────────────────────────────────────────────────────
    try expect(try queueC.nextReadyWAL() == nil,
               "T-CONC-3a: 行被领取（sending）后另一消费者 nextReadyWAL 不返回（本 vault 无其他 committed 行）")
    let r2 = try committerConc.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-conc3-\(UUID().uuidString)", parentId: nil,
        name: "并发3.txt", isDirectory: false, remotePath: "/并发3.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    try expect(try queueC.nextReadyWAL()?.operationId == r2.operationId,
               "T-CONC-3b: 新 committed 行可被另一消费者 nextReadyWAL 选中")
    try expect(try queueC.claimWAL(operationId: r2.operationId) != nil,
               "T-CONC-3c: 另一消费者 CAS 领取新行成功")

    // ─────────────────────────────────────────────────────────────
    // T-CONC-2：N=10 行 M=3 消费者轮换顺序领取——每行恰好 1 次成功
    // ─────────────────────────────────────────────────────────────
    let committerConcN = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultConcN)
    let qA2 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultConcN)
    let qB2 = SyncOperationsWALQueue(syncDatabase: connB, vaultId: vaultConcN)
    let qC2 = SyncOperationsWALQueue(syncDatabase: connC, vaultId: vaultConcN)
    let consumers = [qA2, qB2, qC2]
    var opIds: [String] = []
    for i in 0..<10 {
        let r = try committerConcN.commitGeneration(
            payloadURL: payloadURL, objectId: "obj-concN-\(i)-\(UUID().uuidString)", parentId: nil,
            name: "并发N\(i).txt", isDirectory: false, remotePath: "/并发N\(i).txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        opIds.append(r.operationId)
    }
    var successTotal = 0
    for (i, opId) in opIds.enumerated() {
        let start = i % 3
        var successes = 0
        for k in 0..<3 {
            if try consumers[(start + k) % 3].claimWAL(operationId: opId) != nil { successes += 1 }
        }
        successTotal += successes
        try expect(successes == 1, "T-CONC-2: 第 \(i + 1)/10 行恰好被领取 1 次（三消费者轮换起始顺序）")
    }
    try expect(successTotal == 10, "T-CONC-2a: 10 行共恰好 10 次成功领取（无重复执行）")
    try expect(try scalarInt64(handle,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultConcN)' AND phase='sending';") == 10,
               "T-CONC-2b: COUNT(phase='sending')==10")
    try expect(try scalarInt64(handle,
        "SELECT COUNT(DISTINCT operation_id) FROM sync_operations_wal WHERE vault_id='\(vaultConcN)' AND phase='sending';") == 10,
               "T-CONC-2c: COUNT(DISTINCT operation_id WHERE phase='sending')==10（每行恰好 1 次）")

    // ─────────────────────────────────────────────────────────────
    // T-OK-1/T-OK-2：成功路径——CAS 领取 → recordWALSuccess 四表落库；payloadPath 可读
    // ─────────────────────────────────────────────────────────────
    let okObjectId = "obj-ok1-\(UUID().uuidString)"
    let committerOk = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultOk)
    let queueOk = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultOk)
    let rok = try committerOk.commitGeneration(
        payloadURL: payloadURL, objectId: okObjectId, parentId: nil,
        name: "成功.txt", isDirectory: false, remotePath: "/成功.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    guard let claimedOk = try queueOk.claimWAL(operationId: rok.operationId) else {
        throw WALSchedulingFailure(description: "T-OK 前置失败：claimWAL 未领到 fresh committed 行")
    }
    // REQ001-E.3.1 D-2 适配（2026-12-08）：payload_path 改为 content-addressed sha256 寻址路径
    // （Payloads/<vaultId>/<sha256>，AD-83 R-1/R-2）。T-OK-2a 验证 JOIN 透传——比较 sha256 寻址路径（非 UUID 全路径）。
    // 分析 §6 T-14 预期「既有测试套件适配」；payloadPath 不再等于 payloadURL.path（UUID 临时路径）。
    let okSha = SHA256.hash(data: try Data(contentsOf: payloadURL))
        .map { String(format: "%02x", $0) }.joined()
    let okExpectedPath = SyncGenerationCommitter.payloadPath(forSha: okSha, vaultId: vaultOk)
    try expect(claimedOk.payloadPath == okExpectedPath,
               "T-OK-2a: 领取行 payloadPath == sha256 寻址路径（E.3.1 content-addressed，item_generations.payload_path JOIN 透传）")
    try expect(FileManager.default.fileExists(atPath: claimedOk.payloadPath ?? ""),
               "T-OK-2b: Payload 路径在领取后可读（R-9 fileExists 守卫通过）")
    let tOk = Date()
    try queueOk.recordWALSuccess(operationId: rok.operationId, objectId: okObjectId,
                                 generationId: rok.generationId, etag: "etag-wal-ok-1")
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(rok.operationId)';") == "succeeded",
               "T-OK-1a: 成功后 sync_operations_wal.phase='succeeded'")
    try expect(try scalarInt64(handle,
        "SELECT retry_count FROM sync_operations_wal WHERE operation_id='\(rok.operationId)';") == 0,
               "T-OK-1b: 成功后 retry_count 清零")
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(rok.operationId)';") == nil,
               "T-OK-1c: 成功后 next_retry_at 清空（NULL）")
    try expect(try scalarOptionalText(handle,
        "SELECT last_error_code FROM sync_operations_wal WHERE operation_id='\(rok.operationId)';") == nil,
               "T-OK-1d: 成功后 last_error_code 清空")
    try expect(try scalarText(handle,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultOk)' AND object_id='\(okObjectId)';") == "synced",
               "T-OK-1e: sync_items.sync_status='synced'（Sending→Synced）")
    try expect(try scalarOptionalText(handle,
        "SELECT etag FROM sync_items WHERE vault_id='\(vaultOk)' AND object_id='\(okObjectId)';") == "etag-wal-ok-1",
               "T-OK-1f: sync_items.etag 写入服务端返回 ETag（COALESCE）")
    try expect(try scalarInt64(handle,
        "SELECT is_dirty FROM item_generations WHERE generation_id='\(rok.generationId)';") == 0,
               "T-OK-1g: item_generations.is_dirty=0（远端确认清洁）")
    let confirmedAt = try scalarOptionalDouble(handle,
        "SELECT confirmed_at FROM item_generations WHERE generation_id='\(rok.generationId)';")
    try expect(confirmedAt != nil && confirmedAt! >= tOk.timeIntervalSince1970 - 1,
               "T-OK-1h: item_generations.confirmed_at 写入（远端确认时间）")
    try expect(try scalarOptionalText(handle,
        "SELECT etag_received FROM item_generations WHERE generation_id='\(rok.generationId)';") == "etag-wal-ok-1",
               "T-OK-1i: item_generations.etag_received 写入返回 ETag")

    // ─────────────────────────────────────────────────────────────
    // T-OK-3：nextReadyWAL 不返回 succeeded / failed / sending / blocked 行
    // ─────────────────────────────────────────────────────────────
    let committerOk3 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultOk3)
    let queueOk3 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultOk3)
    func freshRow(_ committer: SyncGenerationCommitter, tag: String) throws -> CommitReceipt {
        try committer.commitGeneration(
            payloadURL: payloadURL, objectId: "obj-\(tag)-\(UUID().uuidString)", parentId: nil,
            name: "\(tag).txt", isDirectory: false, remotePath: "/\(tag).txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    }
    // succeeded 行
    let rowSucc = try freshRow(committerOk3, tag: "ok3-succ")
    _ = try queueOk3.claimWAL(operationId: rowSucc.operationId)
    try queueOk3.recordWALSuccess(operationId: rowSucc.operationId, objectId: "unused",
                                  generationId: rowSucc.generationId, etag: nil)
    // failed 行（permanent）
    let rowFail = try freshRow(committerOk3, tag: "ok3-fail")
    try queueOk3.recordWALFailure(operationId: rowFail.operationId, errorMessage: "HTTP 400",
                                  conflict: false, isAuth: false, isPermanent: true, retryCount: 0)
    // sending 行
    let rowSend = try freshRow(committerOk3, tag: "ok3-send")
    _ = try queueOk3.claimWAL(operationId: rowSend.operationId)
    // blocked 行（conflict）
    let rowBlock = try freshRow(committerOk3, tag: "ok3-block")
    try queueOk3.recordWALFailure(operationId: rowBlock.operationId, errorMessage: "HTTP 412",
                                  conflict: true, isAuth: false, isPermanent: false, retryCount: 0)
    try expect(try queueOk3.nextReadyWAL() == nil,
               "T-OK-3: nextReadyWAL 不返回 phase='succeeded'/'failed'/'sending'/'blocked' 行")
    try expect(try queueOk3.claimWAL(operationId: rowBlock.operationId) == nil,
               "T-PERM-1d: blocked 行不可被 CAS 领取（WHERE phase='committed' 不命中）")

    // ─────────────────────────────────────────────────────────────
    // T-DEP-0：dependency_ids 全 NULL → 不做拓扑检查可直接领取（AD-34 R-4）
    // ─────────────────────────────────────────────────────────────
    let committerDep = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultDep)
    let queueDep = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultDep)
    let rdep = try freshRow(committerDep, tag: "dep")
    try expect(try scalarOptionalText(handle,
        "SELECT dependency_ids FROM sync_operations_wal WHERE operation_id='\(rdep.operationId)';") == nil,
               "T-DEP-0a: Committer 产物 dependency_ids IS NULL（R-4：无生产者，拓扑留 D.2.x）")
    try expect(try queueDep.nextReadyWAL()?.operationId == rdep.operationId,
               "T-DEP-0b: dependency_ids IS NULL 行不做拓扑检查，nextReadyWAL 直接选中")
    try expect(try queueDep.claimWAL(operationId: rdep.operationId) != nil,
               "T-DEP-0c: dependency_ids IS NULL 行可 CAS 领取")

    // ─────────────────────────────────────────────────────────────
    // T-PERM-1..4：conflict/permanent/auth/transient 分类落库（recordWALFailure 预分类参数）
    // ─────────────────────────────────────────────────────────────
    let committerPerm = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultPerm)
    let queuePerm = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultPerm)

    // T-PERM-1：412 conflict → blocked / NULL / 'conflict' / sync_status='conflict'
    let row412 = try freshRow(committerPerm, tag: "perm412")
    try queuePerm.recordWALFailure(operationId: row412.operationId, errorMessage: "HTTP 412 Precondition Failed",
                                   conflict: true, isAuth: false, isPermanent: false, retryCount: 0)
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(row412.operationId)';") == "blocked",
               "T-PERM-1a: 412 conflict → phase='blocked'（autoFork 留 C.4.2/DEF-115，不在本任务范围）")
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(row412.operationId)';") == nil,
               "T-PERM-1b: 412 conflict → next_retry_at=NULL（不重试）")
    try expect(try scalarOptionalText(handle,
        "SELECT last_error_code FROM sync_operations_wal WHERE operation_id='\(row412.operationId)';") == "conflict",
               "T-PERM-1c: 412 conflict → last_error_code='conflict'")
    let obj412 = try scalarText(handle,
        "SELECT object_id FROM sync_operations_wal WHERE operation_id='\(row412.operationId)';")
    try expect(try scalarText(handle,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultPerm)' AND object_id='\(obj412)';") == "conflict",
               "T-PERM-1e: 412 conflict → sync_items.sync_status='conflict'（spec §3.1 Conflict 态）")

    // T-PERM-2：400/405/413 permanent → failed / NULL / 'permanent'
    let row400 = try freshRow(committerPerm, tag: "perm400")
    try queuePerm.recordWALFailure(operationId: row400.operationId, errorMessage: "HTTP 400 Bad Request",
                                   conflict: false, isAuth: false, isPermanent: true, retryCount: 0)
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(row400.operationId)';") == "failed",
               "T-PERM-2a: permanent（400/405/413）→ phase='failed'（实现语义；§6「回 committed」措辞偏离登记）")
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(row400.operationId)';") == nil,
               "T-PERM-2b: permanent → next_retry_at=NULL（停止重试）")
    try expect(try scalarOptionalText(handle,
        "SELECT last_error_code FROM sync_operations_wal WHERE operation_id='\(row400.operationId)';") == "permanent",
               "T-PERM-2c: permanent → last_error_code='permanent'")

    // T-PERM-3：401/403 auth → blocked / NULL / 'auth'
    let row401 = try freshRow(committerPerm, tag: "perm401")
    try queuePerm.recordWALFailure(operationId: row401.operationId, errorMessage: "HTTP 401 Unauthorized",
                                   conflict: false, isAuth: true, isPermanent: false, retryCount: 0)
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(row401.operationId)';") == "blocked",
               "T-PERM-3a: auth（401/403）→ phase='blocked'（实现语义；恢复留 G-C.3/D.2.x）")
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(row401.operationId)';") == nil,
               "T-PERM-3b: auth → next_retry_at=NULL（等重新认证，不归 permanent）")
    try expect(try scalarOptionalText(handle,
        "SELECT last_error_code FROM sync_operations_wal WHERE operation_id='\(row401.operationId)';") == "auth",
               "T-PERM-3c: auth → last_error_code='auth'")

    // T-PERM-4：5xx/超时 transient → 退避 + phase='committed'（与 T-BK 同族，此处验证分类码）
    let row500 = try freshRow(committerPerm, tag: "perm500")
    let t500 = Date()
    try queuePerm.recordWALFailure(operationId: row500.operationId, errorMessage: "HTTP 500 Internal Server Error",
                                   conflict: false, isAuth: false, isPermanent: false, retryCount: 2)
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(row500.operationId)';") == "committed",
               "T-PERM-4a: 5xx transient → phase 回 'committed'（spec §4.1 步 5 RetryWait）")
    try expect(try scalarOptionalText(handle,
        "SELECT last_error_code FROM sync_operations_wal WHERE operation_id='\(row500.operationId)';") == "transient",
               "T-PERM-4b: 5xx transient → last_error_code='transient'")
    try expectBackoffDelta(vault: vaultPerm, operationId: row500.operationId,
                           expectedBackoff: 8, t0: t500, "T-PERM-4c: 5xx rc=2 → 退避 2^3=8s")

    // ─────────────────────────────────────────────────────────────
    // T-BK-1..8：退避递增 / 封顶 / permanent NULL / phase 回 committed / retry_count 递增
    // ─────────────────────────────────────────────────────────────
    let committerBk = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultBk)
    let queueBk = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultBk)

    // T-BK-1：retryCount=0 → 2^1=2s
    let rowBk1 = try freshRow(committerBk, tag: "bk1")
    let tBk1 = Date()
    try queueBk.recordWALFailure(operationId: rowBk1.operationId, errorMessage: "timeout",
                                 conflict: false, isAuth: false, isPermanent: false, retryCount: 0)
    try expectBackoffDelta(vault: vaultBk, operationId: rowBk1.operationId,
                           expectedBackoff: 2, t0: tBk1, "T-BK-1: retryCount=0 失败 → next_retry_at ≈ now+2s（pow(2,min(0+1,8))）")

    // T-BK-7：退避后 phase 回 'committed' + sync_status 回 'localCommitted'（非 sending）
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(rowBk1.operationId)';") == "committed",
               "T-BK-7a: 退避后 phase 回 'committed'（可被 nextReadyWAL 到期重选）")
    let objBk1 = try scalarText(handle,
        "SELECT object_id FROM sync_operations_wal WHERE operation_id='\(rowBk1.operationId)';")
    try expect(try scalarText(handle,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultBk)' AND object_id='\(objBk1)';") == "localCommitted",
               "T-BK-7b: 退避后 sync_items.sync_status 回 'localCommitted'（非 'sending'）")

    // T-BK-8：retry_count 递增（旧值 0 → 新值 1）
    try expect(try scalarInt64(handle,
        "SELECT retry_count FROM sync_operations_wal WHERE operation_id='\(rowBk1.operationId)';") == 1,
               "T-BK-8: recordWALFailure 后 retry_count 递增（0→1）")

    // 递增补充：rc=1 → 4s / rc=2 → 8s（几何递增实证）
    let rowBk1b = try freshRow(committerBk, tag: "bk1b")
    let tBk1b = Date()
    try queueBk.recordWALFailure(operationId: rowBk1b.operationId, errorMessage: "timeout",
                                 conflict: false, isAuth: false, isPermanent: false, retryCount: 1)
    try expectBackoffDelta(vault: vaultBk, operationId: rowBk1b.operationId,
                           expectedBackoff: 4, t0: tBk1b, "T-BK-1b: retryCount=1 失败 → next_retry_at ≈ now+4s（递增）")
    let rowBk1c = try freshRow(committerBk, tag: "bk1c")
    let tBk1c = Date()
    try queueBk.recordWALFailure(operationId: rowBk1c.operationId, errorMessage: "timeout",
                                 conflict: false, isAuth: false, isPermanent: false, retryCount: 2)
    try expectBackoffDelta(vault: vaultBk, operationId: rowBk1c.operationId,
                           expectedBackoff: 8, t0: tBk1c, "T-BK-1c: retryCount=2 失败 → next_retry_at ≈ now+8s（递增）")

    // T-BK-2：retryCount=7 → 2^8=256s
    let rowBk2 = try freshRow(committerBk, tag: "bk2")
    let tBk2 = Date()
    try queueBk.recordWALFailure(operationId: rowBk2.operationId, errorMessage: "HTTP 503",
                                 conflict: false, isAuth: false, isPermanent: false, retryCount: 7)
    try expectBackoffDelta(vault: vaultBk, operationId: rowBk2.operationId,
                           expectedBackoff: 256, t0: tBk2, "T-BK-2: retryCount=7 失败 → next_retry_at ≈ now+256s（2^8）")

    // T-BK-3：retryCount=8 → min(8,8)=8 → 256s
    let rowBk3 = try freshRow(committerBk, tag: "bk3")
    let tBk3 = Date()
    try queueBk.recordWALFailure(operationId: rowBk3.operationId, errorMessage: "HTTP 503",
                                 conflict: false, isAuth: false, isPermanent: false, retryCount: 8)
    try expectBackoffDelta(vault: vaultBk, operationId: rowBk3.operationId,
                           expectedBackoff: 256, t0: tBk3, "T-BK-3: retryCount=8 失败 → next_retry_at ≈ now+256s（min(8,8)=8）")

    // T-BK-4/T-BK-5：retryCount=9 → min(9,8)=8 → 256s（封顶），且整体 ≤300s
    let rowBk4 = try freshRow(committerBk, tag: "bk4")
    let tBk4 = Date()
    try queueBk.recordWALFailure(operationId: rowBk4.operationId, errorMessage: "HTTP 503",
                                 conflict: false, isAuth: false, isPermanent: false, retryCount: 9)
    try expectBackoffDelta(vault: vaultBk, operationId: rowBk4.operationId,
                           expectedBackoff: 256, t0: tBk4, "T-BK-4: retryCount=9 失败 → next_retry_at ≈ now+256s（min(9,8)=8 封顶）")
    let retryAtBk4 = try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(rowBk4.operationId)';")
    try expect(retryAtBk4 != nil && retryAtBk4! <= Date().timeIntervalSince1970 + 300,
               "T-BK-5: next_retry_at ≤ now+300s（整体封顶，AD-34 R-1 沿用 Replay L75 原值）")

    // T-BK-6：retryCount=10 → 调用方判 permanent → next_retry_at=NULL + phase='failed' + last_error_code 标记
    let rowBk6 = try freshRow(committerBk, tag: "bk6")
    try queueBk.recordWALFailure(operationId: rowBk6.operationId, errorMessage: "retryCount>=10 exhausted",
                                 conflict: false, isAuth: false, isPermanent: true, retryCount: 10)
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(rowBk6.operationId)';") == nil,
               "T-BK-6a: retryCount=10 permanent → next_retry_at=NULL（不重试）")
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(rowBk6.operationId)';") == "failed",
               "T-BK-6b: retryCount=10 permanent → phase='failed'（实现语义；§6「回 committed」措辞偏离登记）")
    try expect(try scalarOptionalText(handle,
        "SELECT last_error_code FROM sync_operations_wal WHERE operation_id='\(rowBk6.operationId)';") == "permanent",
               "T-BK-6c: retryCount=10 permanent → last_error_code='permanent'（永久标记）")

    // T-BK-9：nextRetryDateWAL 返回 MIN(next_retry_at)（独立 vaultBk9 隔离：rc=5→64s / rc=7→256s，MIN=64s）
    let committerBk9 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultBk9)
    let queueBk9 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultBk9)
    let rowBk9a = try freshRow(committerBk9, tag: "bk9a")
    let rowBk9b = try freshRow(committerBk9, tag: "bk9b")
    let tBk9 = Date()
    try queueBk9.recordWALFailure(operationId: rowBk9a.operationId, errorMessage: "timeout",
                                  conflict: false, isAuth: false, isPermanent: false, retryCount: 5)
    try queueBk9.recordWALFailure(operationId: rowBk9b.operationId, errorMessage: "timeout",
                                  conflict: false, isAuth: false, isPermanent: false, retryCount: 7)
    let retryDate = try queueBk9.nextRetryDateWAL()
    guard let retryDate else {
        throw WALSchedulingFailure(description: "T-BK-9: nextRetryDateWAL 不应为 nil（存在未来退避行）")
    }
    let deltaBk9 = retryDate.timeIntervalSince1970 - tBk9.timeIntervalSince1970
    try expect(deltaBk9 >= 64 * 0.9 && deltaBk9 <= 69,
               "T-BK-9: nextRetryDateWAL == MIN(next_retry_at)（rc=5 的 64s 早于 rc=7 的 256s，实测 Δ=\(String(format: "%.2f", deltaBk9))s）")

    // ─────────────────────────────────────────────────────────────
    // T-PERM-5：retryCount>=10 → permanent（Execution L63 静态断言；internal 方法不可直接调用）
    // ─────────────────────────────────────────────────────────────
    let executionPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/WALSchedulingRegression.swift",
        with: "Sources/CloudDriveSync/SyncService+Execution.swift")
    guard let execSource = try? String(contentsOfFile: executionPath, encoding: .utf8) else { throw WALSchedulingFailure(description: "DEF-154: 源码不可读 \(executionPath)") }  // DEF-154
    try expect(execSource.contains("retryCount >= 10"),
               "T-PERM-5: Execution.isPermanentError 含 retryCount>=10 判永久（静态断言，processWALQueueAsync 复用）")

    // ─────────────────────────────────────────────────────────────
    // T-EDGE-1：next_retry_at IS NULL 行可立即领取（WHERE 短路）
    // ─────────────────────────────────────────────────────────────
    let committerEdge = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultEdge)
    let queueEdge = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultEdge)
    let redge1 = try freshRow(committerEdge, tag: "edge1")
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(redge1.operationId)';") == nil,
               "T-EDGE-1a: Committer 产物 next_retry_at IS NULL")
    try expect(try queueEdge.nextReadyWAL()?.operationId == redge1.operationId,
               "T-EDGE-1b: next_retry_at IS NULL 行可立即被选中（NULL OR <=now 短路）")

    // ─────────────────────────────────────────────────────────────
    // T-EDGE-2：next_retry_at 在未来 → 不领取（nextReadyWAL/claimWAL 双双不命中）
    // ─────────────────────────────────────────────────────────────
    let committerEdge2 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultEdge2)
    let queueEdge2 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultEdge2)
    let redge2 = try freshRow(committerEdge2, tag: "edge2")
    let tE2 = Date()
    try queueEdge2.recordWALFailure(operationId: redge2.operationId, errorMessage: "timeout",
                                    conflict: false, isAuth: false, isPermanent: false, retryCount: 0)
    try expect(try queueEdge2.nextReadyWAL() == nil,
               "T-EDGE-2a: next_retry_at 在未来（+2s）→ nextReadyWAL 不返回该行")
    try expect(try queueEdge2.claimWAL(operationId: redge2.operationId) == nil,
               "T-EDGE-2b: next_retry_at 在未来 → claimWAL CAS WHERE 不命中返回 nil")
    let retryDateE2 = try queueEdge2.nextRetryDateWAL()
    try expect(retryDateE2 != nil && retryDateE2!.timeIntervalSince1970 >= tE2.timeIntervalSince1970 + 1.5,
               "T-EDGE-2c: 未来退避行仍由 nextRetryDateWAL 装定时器唤醒（≈+2s）")

    // ─────────────────────────────────────────────────────────────
    // T-RESET-1：只有幂等非 upload 操作可 blind reset；上传保持 sending 等严格证明。
    // ─────────────────────────────────────────────────────────────
    let committerReset = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultReset)
    let queueReset = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultReset)
    let rreset = try freshRow(committerReset, tag: "reset")
    let uploadReset = try freshRow(committerReset, tag: "reset-upload")
    let makeDirectory = try SQLiteStatement(db: handle, sql:
        "UPDATE sync_operations_wal SET operation_type='createDir' WHERE operation_id=?;")
    makeDirectory.bindText(rreset.operationId, at: 1)
    try expect(makeDirectory.step() == SQLITE_DONE, "T-RESET-1 setup: 构造幂等 createDir sending 行")
    _ = try queueReset.claimWAL(operationId: rreset.operationId)
    _ = try queueReset.claimWAL(operationId: uploadReset.operationId)
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(rreset.operationId)';") == "sending",
               "T-RESET-1a: 前置——领取后 phase='sending'（模拟崩溃悬空）")
    try queueReset.resetAbandonedWAL()
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(rreset.operationId)';") == "committed",
               "T-RESET-1b: createDir 可由 resetAbandonedWAL 从 sending 恢复为 committed")
    try expect(try queueReset.claimWAL(operationId: rreset.operationId) != nil,
               "T-RESET-1c: 重置后幂等行可再次 CAS 领取（恢复语义闭合）")
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(uploadReset.operationId)';") == "sending"
        && queueReset.claimWAL(operationId: uploadReset.operationId) == nil,
               "T-RESET-1d: upload 无 receipt/严格证明时保持 sending，绝不盲重置重 PUT")

    // ─────────────────────────────────────────────────────────────
    // T-OK-4（R-7 补充实测）：recordWALSuccess best-effort 删 legacy sync_queue 对应项（object_id==file_id）
    // ─────────────────────────────────────────────────────────────
    let legacyDBURL = root.appendingPathComponent("legacy_sync_queue.db")
    let legacyQueue = OfflineSyncQueue(queueURL: legacyDBURL)
    let r7ObjectId = "obj-r7-\(UUID().uuidString)"
    let committerR7 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultR7)
    let queueR7 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultR7, legacyQueue: legacyQueue)
    let rr7 = try committerR7.commitGeneration(
        payloadURL: payloadURL, objectId: r7ObjectId, parentId: nil,
        name: "r7.txt", isDirectory: false, remotePath: "/r7.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    // 生产双写顺序：先 commitGeneration，再登记同代次的 legacy 镜像。
    let legacyR7 = try legacyQueue.enqueuePersistent(
        .upload(fileId: r7ObjectId, localPath: payloadURL.path, remotePath: "/r7.txt"), vaultId: vaultR7)
    let legacyLinkConnection = SQLiteConnection(dbPath: legacyDBURL)
    defer { legacyLinkConnection.close() }
    let legacyLink = try SQLiteStatement(db: try legacyLinkConnection.getHandle(), sql: """
        INSERT INTO sync_wal_legacy_links(wal_operation_id, legacy_item_id) VALUES (?, ?);
        """)
    legacyLink.bindText(rr7.operationId, at: 1)
    legacyLink.bindText(legacyR7.id, at: 2)
    try expect(legacyLink.step() == SQLITE_DONE,
               "T-OK-4 setup: 持久化 WAL operationId→真实 legacy UUID 精确链接")
    try expect(legacyQueue.hasPendingUpload(fileId: r7ObjectId),
               "T-OK-4a: 前置——legacy sync_queue 含 file_id==objectId 行（匹配键同源透传实证）")
    _ = try queueR7.claimWAL(operationId: rr7.operationId)
    try queueR7.recordWALSuccess(operationId: rr7.operationId, objectId: r7ObjectId,
                                 generationId: rr7.generationId, etag: "etag-r7")
    try expect(!legacyQueue.hasPendingUpload(fileId: r7ObjectId),
               "T-OK-4b: R-7——WAL 成功后 legacy sync_queue 对应项已删除（object_id==file_id 匹配命中，flag 回切 false 防重复执行）")
    // 匹配失败静默（best-effort 宽容语义：双写失败侧可能未写 legacy 行）
    let r7Orphan = "obj-r7-orphan-\(UUID().uuidString)"
    let rr7b = try committerR7.commitGeneration(
        payloadURL: payloadURL, objectId: r7Orphan, parentId: nil,
        name: "r7-orphan.txt", isDirectory: false, remotePath: "/r7-orphan.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    _ = try queueR7.claimWAL(operationId: rr7b.operationId)
    try queueR7.recordWALSuccess(operationId: rr7b.operationId, objectId: r7Orphan,
                                 generationId: rr7b.generationId, etag: nil)
    try expect(true, "T-OK-4c: R-7——legacy 无对应项时 recordWALSuccess 不报错（best-effort 宽容语义）")

    // ─────────────────────────────────────────────────────────────
    // T-EDGE-4：双轨门控 flag=false → legacy（运行期默认值 + 静态分流断言）
    // ─────────────────────────────────────────────────────────────
    let flagVaultId = "d21-flag-\(UUID().uuidString)"
    let flagVaultDir = CloudDrivePaths.vaultDirectory(for: flagVaultId)
    defer { try? FileManager.default.removeItem(at: flagVaultDir) }
    let scopedService = SyncService(vaultId: flagVaultId,
                                    automaticallyProcessesQueue: false,
                                    notifiesFileProvider: false)
    try expect(scopedService.useSyncV2Scheduling == false,
               "T-EDGE-4a: useSyncV2Scheduling 默认 false（零行为变更，AD-34 R-2；测试可注入 true）")
    let schedulingPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/WALSchedulingRegression.swift",
        with: "Sources/CloudDriveSync/SyncService+Scheduling.swift")
    guard let schedSource = try? String(contentsOfFile: schedulingPath, encoding: .utf8) else { throw WALSchedulingFailure(description: "DEF-154: 源码不可读 \(schedulingPath)") }  // DEF-154
    try expect(schedSource.contains("useSyncV2Scheduling ? processWALQueueAsync() : processQueueAsync()"),
               "T-EDGE-4b: drainPendingOperations 按 flag 分流——false 走 legacy processQueueAsync（不读 WAL，WAL 行堆积不触发）")
    let servicePath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/WALSchedulingRegression.swift",
        with: "Sources/CloudDriveSync/SyncService.swift")
    guard let svcSource = try? String(contentsOfFile: servicePath, encoding: .utf8) else { throw WALSchedulingFailure(description: "DEF-154: 源码不可读 \(servicePath)") }  // DEF-154
    try expect(svcSource.contains("useSyncV2Scheduling: Bool = false"),
               "T-EDGE-4c: SyncService.useSyncV2Scheduling 声明默认 false（运行期属性，无需 schema/配置迁移）")

    // ─────────────────────────────────────────────────────────────
    // T-EDGE-5：shared singleton（vaultId=nil）无 syncDatabase → commitGeneration nil，调度器不可启动
    // ─────────────────────────────────────────────────────────────
    try expect(SyncService.shared.syncDatabase == nil,
               "T-EDGE-5a: SyncService.shared（vaultId=nil）.syncDatabase==nil（无 db 可读，WAL 调度器不启动）")
    let sharedReceipt = try SyncService.shared.commitGeneration(
        payloadURL: payloadURL, objectId: "d21-shared-probe-\(UUID().uuidString)", parentId: nil,
        name: "探测.txt", isDirectory: false, remotePath: "/探测.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    try expect(sharedReceipt == nil,
               "T-EDGE-5b: shared commitGeneration 返回 nil（nil 防护不写库，WAL 无生产源）")

    // ─────────────────────────────────────────────────────────────
    // T-LOCK-1（R-8 补充静态）：acquireConsumerLease 复用同一 consumer.lock（双轨互斥）
    // ─────────────────────────────────────────────────────────────
    let walQueuePath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/WALSchedulingRegression.swift",
        with: "Sources/CloudDriveSync/Queue/SyncOperationsWALQueue.swift")
    guard let walSource = try? String(contentsOfFile: walQueuePath, encoding: .utf8) else { throw WALSchedulingFailure(description: "DEF-154: 源码不可读 \(walQueuePath)") }  // DEF-154
    try expect(walSource.contains("consumer.lock"),
               "T-LOCK-1: R-8——acquireConsumerLease 复用同一 consumer.lock（同 vault 同时只有一个消费者，静态断言）")

    // Real Finder nested create: online directory has a VFS identity but no
    // sync_items mirror row yet. Acceptance deliberately binds NULL; the
    // confirmed receipt must not reintroduce an absent FK and block its queue.
    let nestedVault = "d21-nested-parent-mirror"
    let nestedCommitter = SyncGenerationCommitter(syncDatabase: connection, vaultId: nestedVault)
    let nestedQueue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: nestedVault)
    let zeroURL = root.appendingPathComponent("empty-nested")
    try Data().write(to: zeroURL)
    let nested = try nestedCommitter.commitGeneration(payloadURL: zeroURL,
        objectId: "nested-original", parentId: "unmirrored-directory", name: "empty.txt",
        isDirectory: false, remotePath: "/nested/empty.txt", operationType: "createFile",
        expectedBaseETag: nil, currentETag: nil)
    let replacement = VirtualFileItem(id: "nested-confirmed", name: "empty.txt", isDirectory: false,
        size: 0, modifiedAt: Date(), parentId: "unmirrored-directory", syncStatus: .synced,
        localPath: nil, remotePath: "/nested/empty.txt", etag: "\"nested-tag\"")
    // Legacy-first completion can be committed without a WAL claim. This is
    // the actual Finder receipt path exercised by the installed app.
    try nestedQueue.recordWALSuccess(operationId: nested.operationId, objectId: "nested-original",
        generationId: nested.generationId, etag: "\"nested-tag\"", operationType: "createFile", replacement: replacement)
    try expect(try scalarText(handle,"SELECT phase FROM sync_operations_wal WHERE operation_id='\(nested.operationId)'") == "succeeded",
               "Nested upload receipt closes WAL when parent mirror is not present")
    try expect(try scalarOptionalText(handle,"SELECT parent_id FROM sync_items WHERE vault_id='\(nestedVault)' AND object_id='nested-confirmed'") == nil,
               "Missing parent remains unresolved in mirror; no synthetic foreign key")
    try nestedQueue.recordWALSuccess(operationId: nested.operationId, objectId: "nested-original",
        generationId: nested.generationId, etag: "\"nested-tag\"", operationType: "createFile", replacement: replacement)
    try expect(try scalarText(handle,"SELECT phase FROM sync_operations_wal WHERE operation_id='\(nested.operationId)'") == "succeeded",
               "Nested receipt replay remains idempotent")

    print("✅ WAL scheduling regressions: \(checks) checks passed")
}

// MARK: - SQLite 查询辅助（文件级 private，对齐 SyncCommitPipelineRegression 范式）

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
