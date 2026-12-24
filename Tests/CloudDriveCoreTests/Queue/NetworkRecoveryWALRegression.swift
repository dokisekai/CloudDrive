//
//  NetworkRecoveryWALRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.2.2「网络恢复重试」回归（分析 §7 二元断言全清单）。
//    T-1   committed+next_retry_at 未来 → retryTransientWAL → next_retry_at IS NULL
//    T-2   相位过滤：sending/blocked/failed 行 next_retry_at 不被重置（phase='committed' 排除）
//    T-3   幂等：二次调用行数/字段零变化（WHERE next_retry_at IS NOT NULL 不再命中）
//    T-4   vault 隔离：vaultA 重置不影响 vaultB（WHERE vault_id=? 限定）
//    T-5   next_retry_at 已 NULL 的 committed 行不受影响
//    T-6   updated_at bump：调用后 updated_at ≥ 调用前（now 参数绑定）
//    T-7   接线 stub：flag=true fire online → WAL committed 行 next_retry_at 清零
//    T-8   flag=false 零行为变更：fire online → WAL 行不变（+ legacy 仍清=parity）
//    T-9   静态断言：claimWAL CAS/退避数学/Scheduling min(delay,300)/legacy 调用零改动
//    T-10  legacy parity：flag=true fire online 后 legacy retryTransientOperations 仍被无条件调用
//    T-11  flag=true 时 WAL 重置与 legacy 调用独立不互相干扰（双断言）
//    T-12  既有套件零回归：由 test.sh 总跑验证（WALScheduling/RecordWAL/Delete 双轨全绿）
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import CloudDriveSync

private struct NetworkRecoveryFailure: Error, CustomStringConvertible {
    let description: String
}

/// 网络恢复 stub：实现 NetworkMonitorServiceProtocol，存储 onStatusChanged 回调供测试 fire(.online)。
/// 单线程测试用——SyncService.init 注册回调后，fire 触发网络恢复闭包（同步执行 DB 写）。
final class NetworkRecoveryStubNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    var currentStatus: NetworkStatus = .offline
    var isOnline: Bool { currentStatus == .online }
    private var handler: (@Sendable (NetworkStatus) -> Void)?
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {
        self.handler = handler
    }
    /// 模拟网络恢复事件：更新 currentStatus 并触发已注册回调（SyncService.init 注册的网络恢复闭包）。
    func fire(_ status: NetworkStatus) {
        currentStatus = status
        handler?(status)
    }
}

/// 网络恢复退避重置回归入口（由 main.swift 两处注册块调用）。
public func runNetworkRecoveryWALRegressionTests() throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw NetworkRecoveryFailure(description: description) }
        checks += 1
        print("  ✅ [NetworkRecovery] PASSED: \(description)")
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📶  Running Network Recovery WAL Regressions (REQ001-D.2.2)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // ── 夹具：临时 sync_v2.db + ensure 六表（对齐 WALSchedulingRegression 范式）──
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-d22-wal-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let dbURL = root.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    let payloadURL = root.appendingPathComponent("d22-payload.bin")
    try Data("REQ001-D.2.2 network recovery payload".utf8).write(to: payloadURL)

    // vault 键空间隔离（教训 #60/#62）：每组断言独立 vault-<UUID>，退避时序零互相污染。
    let vaultT1 = "vault-\(UUID().uuidString)"
    let vaultT2 = "vault-\(UUID().uuidString)"
    let vaultT3 = "vault-\(UUID().uuidString)"
    let vaultT4A = "vault-\(UUID().uuidString)"
    let vaultT4B = "vault-\(UUID().uuidString)"
    let vaultT5 = "vault-\(UUID().uuidString)"
    let vaultT6 = "vault-\(UUID().uuidString)"

    // 种子助手：commit + recordWALFailure(transient, rc=0) → phase='committed' + next_retry_at≈now+2s。
    func seedCommittedWithBackoff(vault: String, tag: String) throws -> CommitReceipt {
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        let queue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vault)
        let r = try committer.commitGeneration(
            payloadURL: payloadURL, objectId: "obj-\(tag)-\(UUID().uuidString)", parentId: nil,
            name: "\(tag).txt", isDirectory: false, remotePath: "/\(tag).txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        try queue.recordWALFailure(operationId: r.operationId, errorMessage: "timeout",
                                   conflict: false, isAuth: false, isPermanent: false, retryCount: 0)
        return r
    }

    // ─────────────────────────────────────────────────────────────
    // T-1：committed+next_retry_at 未来 → retryTransientWAL → next_retry_at IS NULL
    // ─────────────────────────────────────────────────────────────
    let r1 = try seedCommittedWithBackoff(vault: vaultT1, tag: "t1")
    let queueT1 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT1)
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(r1.operationId)';") != nil,
        "T-1 pre: committed 行 next_retry_at 非 NULL（transient 退避已写回）")
    try queueT1.retryTransientWAL()
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(r1.operationId)';") == nil,
        "T-1: retryTransientWAL 清零 committed 行 next_retry_at（→ NULL，立即重选）")

    // ─────────────────────────────────────────────────────────────
    // T-2：相位过滤——sending/blocked/failed 行 next_retry_at 不被重置
    // ─────────────────────────────────────────────────────────────
    let committerT2 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT2)
    let queueT2 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT2)
    // sending 行（claimWAL 后 phase='sending'）
    let rSend = try committerT2.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t2-send-\(UUID().uuidString)", parentId: nil,
        name: "t2-send.txt", isDirectory: false, remotePath: "/t2-send.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    _ = try queueT2.claimWAL(operationId: rSend.operationId)
    // blocked 行（conflict → phase='blocked', next_retry_at=NULL）
    let rBlock = try committerT2.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t2-block-\(UUID().uuidString)", parentId: nil,
        name: "t2-block.txt", isDirectory: false, remotePath: "/t2-block.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    try queueT2.recordWALFailure(operationId: rBlock.operationId, errorMessage: "HTTP 412",
                                 conflict: true, isAuth: false, isPermanent: false, retryCount: 0)
    // failed 行（permanent → phase='failed', next_retry_at=NULL）
    let rFail = try committerT2.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t2-fail-\(UUID().uuidString)", parentId: nil,
        name: "t2-fail.txt", isDirectory: false, remotePath: "/t2-fail.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    try queueT2.recordWALFailure(operationId: rFail.operationId, errorMessage: "HTTP 400",
                                 conflict: false, isAuth: false, isPermanent: true, retryCount: 0)
    // 验证三行相位
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(rSend.operationId)';") == "sending",
        "T-2 pre-a: 行 1 phase='sending'")
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(rBlock.operationId)';") == "blocked",
        "T-2 pre-b: 行 2 phase='blocked'")
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(rFail.operationId)';") == "failed",
        "T-2 pre-c: 行 3 phase='failed'")
    // 用 raw SQL 给三行写入 future next_retry_at（覆盖各自 NULL），精确测试 phase='committed' 过滤
    let futureT2 = Date().addingTimeInterval(3600).timeIntervalSince1970
    try setNextRetryAt(handle, operationId: rSend.operationId, value: futureT2)
    try setNextRetryAt(handle, operationId: rBlock.operationId, value: futureT2)
    try setNextRetryAt(handle, operationId: rFail.operationId, value: futureT2)
    try queueT2.retryTransientWAL()
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(rSend.operationId)';") == futureT2,
        "T-2a: sending 行 next_retry_at 不被重置（phase='committed' 过滤排除在途）")
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(rBlock.operationId)';") == futureT2,
        "T-2b: blocked 行 next_retry_at 不被重置（phase='committed' 过滤排除 conflict/auth）")
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(rFail.operationId)';") == futureT2,
        "T-2c: failed 行 next_retry_at 不被重置（phase='committed' 过滤排除 permanent）")

    // ─────────────────────────────────────────────────────────────
    // T-3：幂等——二次调用行数/字段零变化
    // ─────────────────────────────────────────────────────────────
    let r3 = try seedCommittedWithBackoff(vault: vaultT3, tag: "t3")
    let queueT3 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT3)
    try queueT3.retryTransientWAL()  // 首次 → NULL
    let countAfterFirst = try scalarInt64(handle,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultT3)';")
    let updatedAfterFirst = try scalarOptionalDouble(handle,
        "SELECT updated_at FROM sync_operations_wal WHERE operation_id='\(r3.operationId)';")
    try queueT3.retryTransientWAL()  // 二次（幂等）
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(r3.operationId)';") == nil,
        "T-3a: 二次调用 next_retry_at 仍 NULL")
    try expect(try scalarInt64(handle,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultT3)';") == countAfterFirst,
        "T-3b: 二次调用行数不变（幂等，无副作用）")
    try expect(try scalarOptionalDouble(handle,
        "SELECT updated_at FROM sync_operations_wal WHERE operation_id='\(r3.operationId)';") == updatedAfterFirst,
        "T-3c: 二次调用 updated_at 不变（WHERE next_retry_at IS NOT NULL 不再命中=无行更新）")

    // ─────────────────────────────────────────────────────────────
    // T-4：vault 隔离——vaultA 重置不影响 vaultB
    // ─────────────────────────────────────────────────────────────
    let rA = try seedCommittedWithBackoff(vault: vaultT4A, tag: "t4-a")
    let rB = try seedCommittedWithBackoff(vault: vaultT4B, tag: "t4-b")
    let queueA = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT4A)
    try queueA.retryTransientWAL()  // 仅 vaultA
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(rA.operationId)';") == nil,
        "T-4a: vaultA committed 行 next_retry_at 清零（WHERE vault_id=? 限定）")
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(rB.operationId)';") != nil,
        "T-4b: vaultB committed 行 next_retry_at 不受影响（vault 隔离，仍非 NULL）")

    // ─────────────────────────────────────────────────────────────
    // T-5：next_retry_at 已 NULL 的 committed 行不受影响
    // ─────────────────────────────────────────────────────────────
    let committerT5 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT5)
    let r5 = try committerT5.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t5-\(UUID().uuidString)", parentId: nil,
        name: "t5.txt", isDirectory: false, remotePath: "/t5.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)  // phase='committed', next_retry_at=NULL
    let queueT5 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT5)
    let updatedBeforeT5 = try scalarOptionalDouble(handle,
        "SELECT updated_at FROM sync_operations_wal WHERE operation_id='\(r5.operationId)';")
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(r5.operationId)';") == nil,
        "T-5 pre: committed 行 next_retry_at 已 NULL（fresh commitGeneration 产物）")
    try queueT5.retryTransientWAL()
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(r5.operationId)';") == nil,
        "T-5a: 已 NULL 的 committed 行 next_retry_at 仍 NULL")
    try expect(try scalarOptionalDouble(handle,
        "SELECT updated_at FROM sync_operations_wal WHERE operation_id='\(r5.operationId)';") == updatedBeforeT5,
        "T-5b: 已 NULL 行 updated_at 不变（WHERE next_retry_at IS NOT NULL 不命中=无行更新）")

    // ─────────────────────────────────────────────────────────────
    // T-6：updated_at bump——调用后 updated_at ≥ 调用前（now 参数绑定）
    // ─────────────────────────────────────────────────────────────
    let r6 = try seedCommittedWithBackoff(vault: vaultT6, tag: "t6")
    let queueT6 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT6)
    let updatedBeforeT6 = try scalarOptionalDouble(handle,
        "SELECT updated_at FROM sync_operations_wal WHERE operation_id='\(r6.operationId)';")
    let t6Call = Date()
    try queueT6.retryTransientWAL(now: t6Call)
    let updatedAfterT6 = try scalarOptionalDouble(handle,
        "SELECT updated_at FROM sync_operations_wal WHERE operation_id='\(r6.operationId)';")
    try expect(updatedAfterT6 != nil && updatedBeforeT6 != nil && updatedAfterT6! >= updatedBeforeT6!,
        "T-6a: 调用后 updated_at ≥ 调用前（bump 对齐表内惯例）")
    try expect(updatedAfterT6 != nil && updatedAfterT6! >= t6Call.timeIntervalSince1970 - 1,
        "T-6b: updated_at 写入调用时刻（now 参数绑定）")
    try expect(try scalarOptionalDouble(handle,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(r6.operationId)';") == nil,
        "T-6c: 同时 next_retry_at 清零（副作用一致）")

    // ─────────────────────────────────────────────────────────────
    // T-7：接线 stub——flag=true fire online → WAL committed 行 next_retry_at 清零
    // ─────────────────────────────────────────────────────────────
    let vaultT7 = "vault-\(UUID().uuidString)"
    let vaultDirT7 = CloudDrivePaths.vaultDirectory(for: vaultT7)
    defer { try? FileManager.default.removeItem(at: vaultDirT7) }
    let stubT7 = NetworkRecoveryStubNetwork()
    let legacyQueueT7 = OfflineSyncQueue(queueURL: root.appendingPathComponent("legacy-T7-\(UUID().uuidString).db"))
    let serviceT7 = SyncService(vaultId: vaultT7, queue: legacyQueueT7, networkMonitor: stubT7,
                                automaticallyProcessesQueue: false, notifiesFileProvider: false)
    serviceT7.useSyncV2Scheduling = true
    try expect(serviceT7.syncDatabase != nil, "T-7 setup: vault-scoped syncDatabase 非 nil（open+ensure 成功）")
    let committerT7 = SyncGenerationCommitter(syncDatabase: serviceT7.syncDatabase!, vaultId: vaultT7)
    let walQueueT7 = SyncOperationsWALQueue(syncDatabase: serviceT7.syncDatabase!, vaultId: vaultT7)
    let rT7 = try committerT7.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t7-\(UUID().uuidString)", parentId: nil,
        name: "t7.txt", isDirectory: false, remotePath: "/t7.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    try walQueueT7.recordWALFailure(operationId: rT7.operationId, errorMessage: "timeout",
                                    conflict: false, isAuth: false, isPermanent: false, retryCount: 0)
    let svcHandleT7 = try serviceT7.syncDatabase!.getHandle()
    try expect(try scalarOptionalDouble(svcHandleT7,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(rT7.operationId)';") != nil,
        "T-7 pre: WAL committed 行退避已写（next_retry_at 非 NULL）")
    stubT7.fire(.online)
    try expect(try scalarOptionalDouble(svcHandleT7,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(rT7.operationId)';") == nil,
        "T-7: flag=true fire online → WAL committed 行 next_retry_at 清零（SyncService handler 接线生效）")

    // ─────────────────────────────────────────────────────────────
    // T-8：flag=false 零行为变更——fire online → WAL 行 next_retry_at 不变
    //     （+ legacy 仍清=parity，证明 flag=false 时 legacy 通道不受 flag 门控影响）
    // ─────────────────────────────────────────────────────────────
    let vaultT8 = "vault-\(UUID().uuidString)"
    let vaultDirT8 = CloudDrivePaths.vaultDirectory(for: vaultT8)
    defer { try? FileManager.default.removeItem(at: vaultDirT8) }
    let stubT8 = NetworkRecoveryStubNetwork()
    let legacyQueueT8 = OfflineSyncQueue(queueURL: root.appendingPathComponent("legacy-T8-\(UUID().uuidString).db"))
    let serviceT8 = SyncService(vaultId: vaultT8, queue: legacyQueueT8, networkMonitor: stubT8,
                                automaticallyProcessesQueue: false, notifiesFileProvider: false)
    // useSyncV2Scheduling 保持默认 false（AD-34 R-2 零行为变更）
    try expect(serviceT8.useSyncV2Scheduling == false, "T-8 pre: useSyncV2Scheduling 默认 false（flag 门控不激活）")
    try expect(serviceT8.syncDatabase != nil, "T-8 setup: vault-scoped syncDatabase 非 nil")
    let committerT8 = SyncGenerationCommitter(syncDatabase: serviceT8.syncDatabase!, vaultId: vaultT8)
    let walQueueT8 = SyncOperationsWALQueue(syncDatabase: serviceT8.syncDatabase!, vaultId: vaultT8)
    let rT8 = try committerT8.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t8-\(UUID().uuidString)", parentId: nil,
        name: "t8.txt", isDirectory: false, remotePath: "/t8.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    try walQueueT8.recordWALFailure(operationId: rT8.operationId, errorMessage: "timeout",
                                    conflict: false, isAuth: false, isPermanent: false, retryCount: 0)
    // legacy 行：transient retry（next_attempt_at=future）
    let legacyItemT8 = try serviceT8.queue.enqueuePersistent(
        .upload(fileId: "/legacy-t8-\(UUID().uuidString)", localPath: payloadURL.path, remotePath: "/legacy-t8.txt"))
    let legacyFutureT8 = Date().addingTimeInterval(3600)
    try serviceT8.queue.recordFailure(id: legacyItemT8.id, message: "timeout", conflict: false,
                                      nextAttemptAt: legacyFutureT8, isAuthFailure: false, isPermanentFailure: false)
    let svcHandleT8 = try serviceT8.syncDatabase!.getHandle()
    let legacyProbeT8 = SQLiteConnection(dbPath: serviceT8.queue.persistenceURL)
    defer { legacyProbeT8.close() }
    let legacyHandleT8 = try legacyProbeT8.getHandle()
    try expect(try scalarOptionalDouble(svcHandleT8,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(rT8.operationId)';") != nil,
        "T-8 pre-a: WAL committed 行退避已写")
    try expect(try scalarOptionalDouble(legacyHandleT8,
        "SELECT next_attempt_at FROM sync_queue WHERE id='\(legacyItemT8.id)';") != nil,
        "T-8 pre-b: legacy sync_queue 行 next_attempt_at 非 NULL（transient 退避）")
    stubT8.fire(.online)
    try expect(try scalarOptionalDouble(svcHandleT8,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(rT8.operationId)';") != nil,
        "T-8a: flag=false fire online → WAL 行 next_retry_at 不变（flag 门控未激活=零行为变更）")
    try expect(try scalarOptionalDouble(legacyHandleT8,
        "SELECT next_attempt_at FROM sync_queue WHERE id='\(legacyItemT8.id)';") == nil,
        "T-8b: flag=false fire online → legacy next_attempt_at 清零（legacy L92 无条件调用=parity）")

    // ─────────────────────────────────────────────────────────────
    // T-9：静态断言——claimWAL CAS/退避数学/Scheduling min(delay,300)/legacy 调用零改动
    // ─────────────────────────────────────────────────────────────
    let walQueuePath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/NetworkRecoveryWALRegression.swift",
        with: "Sources/CloudDriveSync/Queue/SyncOperationsWALQueue.swift")
    let schedulingPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/NetworkRecoveryWALRegression.swift",
        with: "Sources/CloudDriveSync/SyncService+Scheduling.swift")
    let servicePath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/NetworkRecoveryWALRegression.swift",
        with: "Sources/CloudDriveSync/SyncService.swift")
    guard let walSource = try? String(contentsOfFile: walQueuePath, encoding: .utf8) else { throw NetworkRecoveryFailure(description: "DEF-154: 源码不可读 \(walQueuePath)") }  // DEF-154
    try expect(walSource.contains("SQLiteConnection.changesCount(on: handle) == 1"),
        "T-9a: claimWAL CAS 守卫零改动（SQLiteConnection.changesCount==1）")
    try expect(walSource.contains("min(300.0, pow(2.0, Double(min(retryCount + 1, 8))))"),
        "T-9b: recordWALFailure 退避数学零改动（R-1 沿用 Replay L75 原值）")
    try expect(walSource.contains("retryTransientWAL"),
        "T-9c: retryTransientWAL 方法已落位（D.2.2 新增）")
    guard let schedSource = try? String(contentsOfFile: schedulingPath, encoding: .utf8) else { throw NetworkRecoveryFailure(description: "DEF-154: 源码不可读 \(schedulingPath)") }  // DEF-154
    try expect(schedSource.contains("min(delay, 300)"),
        "T-9d: Scheduling 退避封顶 min(delay, 300) 零改动（DEF-149 池禁碰）")
    guard let svcSource = try? String(contentsOfFile: servicePath, encoding: .utf8) else { throw NetworkRecoveryFailure(description: "DEF-154: 源码不可读 \(servicePath)") }  // DEF-154
    try expect(svcSource.contains("self?.queue.retryTransientOperations()"),
        "T-9e: legacy retryTransientOperations 无条件调用零改动（AD-51 R-2A）")
    try expect(svcSource.contains("retryTransientWAL"),
        "T-9f: SyncService handler 接线已落位（flag 门控块）")

    // ─────────────────────────────────────────────────────────────
    // T-10 + T-11：flag=true 时 legacy 仍无条件调用（parity）+ WAL/legacy 双通道独立不互相干扰
    // ─────────────────────────────────────────────────────────────
    let vaultT10 = "vault-\(UUID().uuidString)"
    let vaultDirT10 = CloudDrivePaths.vaultDirectory(for: vaultT10)
    defer { try? FileManager.default.removeItem(at: vaultDirT10) }
    let stubT10 = NetworkRecoveryStubNetwork()
    let legacyQueueT10 = OfflineSyncQueue(queueURL: root.appendingPathComponent("legacy-T10-\(UUID().uuidString).db"))
    let serviceT10 = SyncService(vaultId: vaultT10, queue: legacyQueueT10, networkMonitor: stubT10,
                                 automaticallyProcessesQueue: false, notifiesFileProvider: false)
    serviceT10.useSyncV2Scheduling = true
    try expect(serviceT10.syncDatabase != nil, "T-10 setup: vault-scoped syncDatabase 非 nil")
    // WAL committed+backoff
    let committerT10 = SyncGenerationCommitter(syncDatabase: serviceT10.syncDatabase!, vaultId: vaultT10)
    let walQueueT10 = SyncOperationsWALQueue(syncDatabase: serviceT10.syncDatabase!, vaultId: vaultT10)
    let rT10 = try committerT10.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t10-\(UUID().uuidString)", parentId: nil,
        name: "t10.txt", isDirectory: false, remotePath: "/t10.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    try walQueueT10.recordWALFailure(operationId: rT10.operationId, errorMessage: "timeout",
                                     conflict: false, isAuth: false, isPermanent: false, retryCount: 0)
    // legacy transient retry
    let legacyItemT10 = try serviceT10.queue.enqueuePersistent(
        .upload(fileId: "/legacy-t10-\(UUID().uuidString)", localPath: payloadURL.path, remotePath: "/legacy-t10.txt"))
    let legacyFutureT10 = Date().addingTimeInterval(3600)
    try serviceT10.queue.recordFailure(id: legacyItemT10.id, message: "timeout", conflict: false,
                                       nextAttemptAt: legacyFutureT10, isAuthFailure: false, isPermanentFailure: false)
    let svcHandleT10 = try serviceT10.syncDatabase!.getHandle()
    let legacyProbeT10 = SQLiteConnection(dbPath: serviceT10.queue.persistenceURL)
    defer { legacyProbeT10.close() }
    let legacyHandleT10 = try legacyProbeT10.getHandle()
    stubT10.fire(.online)
    // T-10：legacy parity——flag=true 时 legacy retryTransientOperations 仍被无条件调用
    try expect(try scalarOptionalDouble(legacyHandleT10,
        "SELECT next_attempt_at FROM sync_queue WHERE id='\(legacyItemT10.id)';") == nil,
        "T-10: flag=true fire online → legacy next_attempt_at 清零（legacy 无条件调用，不受 flag 门控）")
    // T-11：WAL 重置与 legacy 调用独立不互相干扰（双断言：双通道同一次 fire 均清零）
    try expect(try scalarOptionalDouble(svcHandleT10,
        "SELECT next_retry_at FROM sync_operations_wal WHERE operation_id='\(rT10.operationId)';") == nil,
        "T-11a: flag=true fire online → WAL committed 行 next_retry_at 清零（与 legacy 独立并行）")
    try expect(try scalarOptionalDouble(legacyHandleT10,
        "SELECT next_attempt_at FROM sync_queue WHERE id='\(legacyItemT10.id)';") == nil,
        "T-11b: flag=true fire online → legacy next_attempt_at 同时清零（双通道独立不互相干扰）")

    // ─────────────────────────────────────────────────────────────
    // T-12：既有套件零回归——由 test.sh 总跑验证（WALScheduling/RecordWAL/Delete 双轨全绿）
    //     静态守卫：D.2.1 WALScheduling 套件入口仍在（零回归前提）
    // ─────────────────────────────────────────────────────────────
    let walSchedulingPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/NetworkRecoveryWALRegression.swift",
        with: "Tests/CloudDriveCoreTests/Queue/WALSchedulingRegression.swift")
    guard let walSchedSource = try? String(contentsOfFile: walSchedulingPath, encoding: .utf8) else { throw NetworkRecoveryFailure(description: "DEF-154: 源码不可读 \(walSchedulingPath)") }  // DEF-154
    try expect(walSchedSource.contains("func runWALSchedulingRegressionTests"),
        "T-12: D.2.1 WALScheduling 套件入口仍在（零回归前提；全量绿由 test.sh 验证）")

    print("✅ Network recovery WAL regressions: \(checks) checks passed")
}

// MARK: - SQLite 查询辅助（文件级 private，对齐 WALSchedulingRegression 范式）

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

private func scalarOptionalDouble(_ handle: OpaquePointer, _ sql: String) throws -> Double? {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return nil }
    return stmt.columnOptionalDouble(at: 0)
}

/// 测试专用：直接覆盖某行的 next_retry_at（T-2 相位过滤——给非 committed 行写入 future 值以精确测试 phase 过滤）。
private func setNextRetryAt(_ handle: OpaquePointer, operationId: String, value: Double?) throws {
    let stmt = try SQLiteStatement(db: handle,
        sql: "UPDATE sync_operations_wal SET next_retry_at = ? WHERE operation_id = ?;")
    stmt.bindOptionalDouble(value, at: 1)
    stmt.bindText(operationId, at: 2)
    guard stmt.step() == SQLITE_DONE else {
        throw NetworkRecoveryFailure(description: "setNextRetryAt: SQLite step not DONE for \(operationId)")
    }
}
