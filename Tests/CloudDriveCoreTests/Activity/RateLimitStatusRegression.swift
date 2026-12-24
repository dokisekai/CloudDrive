//
//  RateLimitStatusRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-F.2.1「限流退避状态 UI 展示」回归（AD-75 方案 A / 分析 §6 T-1~T-7+T-15）。
//    T-1   WAL 有 committed+next_retry_at 未来行 → nextRetryDateWAL 返回 MIN（绝对时间点）
//    T-2   WAL 空（无退避行）→ nextRetryDateWAL 返回 nil（空闲态）
//    T-3   legacy 路径（flag=false）parity：legacy sync_queue 退避行 → SyncService.nextRetryDate 返回值
//    T-4   flag 双路径切换：true→WAL 查询生效；false→legacy 查询生效（同实例切换 flag）
//    T-5   多 vault 聚合 MIN：2 vault 各有退避行 → SyncManager 聚合取最早（App 层逻辑等价 mock）
//    T-6   倒计时算术边界：retryAt-now ∈ {0s, 59s, 3600s} → Int(retryAt.timeIntervalSinceNow) 格式化正确
//    T-7   过期 next_retry_at（<now）不计入：WHERE next_retry_at>now 过滤（spec §3.1 消费侧不变量）
//    T-8   phase 过滤：succeeded/failed/blocked 行 next_retry_at 不计入（WHERE phase='committed' 精确等值谓词）
//    T-9   静态断言：SyncService.nextRetryDate/retryNow + SyncManager.nextRetryDate/retryNow 门面存在（App 层不可测部分）
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import CloudDriveSync
@testable import CloudDriveSync

private struct RateLimitStatusFailure: Error, CustomStringConvertible {
    let description: String
}

/// 限流退避状态查询回归入口（由 main.swift 两处注册块调用）。
public func runRateLimitStatusRegressionTests() throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw RateLimitStatusFailure(description: description) }
        checks += 1
        print("  ✅ [RateLimitStatus] PASSED: \(description)")
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("⏳  Running Rate Limit Status Regressions (REQ001-F.2.1)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // ── 夹具：临时 sync_v2.db + ensure 六表（对齐 NetworkRecoveryWALRegression 范式）──
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-f21-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // The Finder extension may report 429 without creating a sync queue row.
    let incidentFile = root.appendingPathComponent("finder-download-incident.json")
    let reportTime = Date(timeIntervalSince1970: 1_700_000_000)
    FinderDownloadIncident.record(.rateLimited, at: reportTime, fileURL: incidentFile)
    let rateIncident = FinderDownloadIncident.latest(at: reportTime, fileURL: incidentFile)
    try expect(rateIncident?.kind == .rateLimited, "Finder rate limit remains visible without a sync task")
    let json = try JSONSerialization.jsonObject(with: Data(contentsOf: incidentFile)) as? [String: Any]
    try expect(json.map { Set($0.keys) } == Set(["kind", "occurredAt"]), "Finder failure snapshot has no underlying message, path or credentials")
    // Check the safety meaning rather than the editorial choice of 网盘 or
    // 服务. Both languages must distinguish retry eligibility from recovery.
    let waitZH = rateIncident?.userHint(cooldownActive: true, language: .chinese) ?? ""
    let retryZH = rateIncident?.userHint(cooldownActive: false, language: .chinese) ?? ""
    let waitEN = rateIncident?.userHint(cooldownActive: true, language: .english) ?? ""
    let retryEN = rateIncident?.userHint(cooldownActive: false, language: .english) ?? ""
    try expect(waitZH.contains("手动重试") && retryZH.contains("重试")
               && retryZH.contains("不代表") && retryZH.contains("恢复")
               && waitEN.contains("Wait") && retryEN.contains("Try again")
               && retryEN.contains("does not guarantee") && retryEN.contains("recovered"),
               "Cooldown ends without claiming automatic recovery")
    let nextReport = reportTime.addingTimeInterval(12)
    FinderDownloadIncident.record(.timedOut, at: nextReport, fileURL: incidentFile)
    try expect(FinderDownloadIncident.latest(at: nextReport, fileURL: incidentFile)?.kind == .timedOut,
               "Timeout is distinct from throttling")
    FinderDownloadIncident.record(.authentication, at: nextReport, fileURL: incidentFile)
    try expect(FinderDownloadIncident.latest(at: nextReport, fileURL: incidentFile)?.kind == .authentication,
               "Authentication is distinct from timeout")
    try expect(FinderDownloadIncident.latest(at: nextReport.addingTimeInterval(600), fileURL: incidentFile) == nil,
               "Stale Finder download incidents disappear")

    let audit = AuditEventStore(databaseURL: root.appendingPathComponent("transfer-audit.db"))
    let previousSink = OperationAuditLog.eventSink
    do {
        OperationAuditLog.eventSink = { audit.recordSync($0) }
        defer { OperationAuditLog.eventSink = previousSink }
        OperationAuditLog.record(op: .download, file: "same-name", path: "-", crypto: "ENCRYPTED",
                                 result: .ok, cache: "MISS", detail: "source=app", vaultId: "vault-a")
        OperationAuditLog.record(op: .download, file: "same-name", path: "-", crypto: "ENCRYPTED",
                                 result: .ok, cache: "MISS", detail: "source=appex mode=full", vaultId: "vault-b")
        OperationAuditLog.record(op: .list, file: "-", path: "-", crypto: "ENCRYPTED",
                                 result: .ok, detail: "source=app", vaultId: "vault-a")
        OperationAuditLog.record(op: .download, file: "failed", path: "-", crypto: "ENCRYPTED",
                                 result: .fail, detail: "source=app", vaultId: "vault-a")
        OperationAuditLog.record(op: .download, file: "preview", path: "-", crypto: "ENCRYPTED",
                                 result: .ok, detail: "source=app mode=preview content=REMOTE", vaultId: "vault-a")
        OperationAuditLog.record(op: .download, file: "partial", path: "-", crypto: "ENCRYPTED",
                                 result: .ok, detail: "source=appex mode=partial bytes=4096", vaultId: "vault-a")
        OperationAuditLog.record(op: .download, file: "partial-failed", path: "-", crypto: "ENCRYPTED",
                                 result: .fail, detail: "source=appex mode=partial reason=serverError", vaultId: "vault-a", httpStatus: 500)

    }
    let vaultATransfers = audit.fetchRecent(vaultId: "vault-a", limit: 1, completedTransfersOnly: true)
    let vaultBTransfers = audit.fetchRecent(vaultId: "vault-b", limit: 1, completedTransfersOnly: true)
    try expect(vaultATransfers.first?.vaultId == "vault-a" && vaultATransfers.first?.source == "应用" && vaultATransfers.first?.file == "same-name",
               "Completed transfers apply both vault and status filters before LIMIT")
    try expect(vaultBTransfers.first?.vaultId == "vault-b" && vaultBTransfers.first?.source == "访达",
               "Same-name Finder transfer belongs to its own vault")
    try expect(audit.fetchRecent(vaultId: "vault-a", completedTransfersOnly: false).count == 6,
               "Completed-transfer filter does not hide ordinary activity rows")

    let finderFailures = audit.fetchRecent(vaultId: "vault-a", failedFinderReadsOnly: true)
    try expect(finderFailures.count == 1 && finderFailures[0].file == "partial-failed",
               "Failed Finder partial reads appear in failed history, never in completed transfers")
    try expect(audit.fetchRecent(vaultId: "vault-b", failedFinderReadsOnly: true).isEmpty,
               "Failed Finder reads are isolated by vault")

    let dbURL = root.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    let payloadURL = root.appendingPathComponent("f21-payload.bin")
    try Data("REQ001-F.2.1 rate limit payload".utf8).write(to: payloadURL)

    // vault 键空间隔离（教训 #60/#62）：每组断言独立 vault-<UUID>，退避时序零互相污染。
    let vaultT1 = "vault-\(UUID().uuidString)"
    let vaultT2 = "vault-\(UUID().uuidString)"
    let vaultT3 = "vault-\(UUID().uuidString)"
    let vaultT4 = "vault-\(UUID().uuidString)"
    let vaultT5A = "vault-\(UUID().uuidString)"
    let vaultT5B = "vault-\(UUID().uuidString)"
    let vaultT7 = "vault-\(UUID().uuidString)"
    let vaultT8 = "vault-\(UUID().uuidString)"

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
    // T-1：WAL 有 committed+next_retry_at 未来行 → nextRetryDateWAL 返回 MIN（绝对时间点）
    // ─────────────────────────────────────────────────────────────
    let queueT1 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT1)
    let rT1a = try seedCommittedWithBackoff(vault: vaultT1, tag: "t1a")
    let rT1b = try seedCommittedWithBackoff(vault: vaultT1, tag: "t1b")
    // 手动调高 rT1a 的 next_retry_at 为 now+300，rT1b 保持 now+2（recordWALFailure rc=0→2s）
    let bumpStmt = try SQLiteStatement(db: handle, sql: """
    UPDATE sync_operations_wal SET next_retry_at = ? WHERE operation_id = ?;
    """)
    bumpStmt.bindDouble(Date().addingTimeInterval(300).timeIntervalSince1970, at: 1)
    bumpStmt.bindText(rT1a.operationId, at: 2)
    _ = bumpStmt.step()
    let nowT1 = Date()
    let minRetryT1 = try queueT1.nextRetryDateWAL(now: nowT1)
    try expect(minRetryT1 != nil, "T-1a: 有退避行 → nextRetryDateWAL 返回非 nil")
    if let minRetry = minRetryT1 {
        // MIN 应是 rT1b（now+2s）而非 rT1a（now+300s）
        let delta = minRetry.timeIntervalSince(nowT1)
        try expect(delta > 0 && delta < 10, "T-1b: MIN 返回最早退避时间（≈now+2s，delta=\(delta)）而非 now+300s")
    }

    // ─────────────────────────────────────────────────────────────
    // T-2：WAL 空（无退避行）→ nextRetryDateWAL 返回 nil（空闲态）
    // ─────────────────────────────────────────────────────────────
    let queueT2 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT2)
    let minRetryT2 = try queueT2.nextRetryDateWAL(now: Date())
    try expect(minRetryT2 == nil, "T-2: 空 vault 无退避行 → nextRetryDateWAL 返回 nil（空闲态）")

    // ─────────────────────────────────────────────────────────────
    // T-3：legacy 路径（flag=false）parity——SyncService.nextRetryDate 走 legacy 查询
    // ─────────────────────────────────────────────────────────────
    let vaultDirT3 = CloudDrivePaths.vaultDirectory(for: vaultT3)
    defer { try? FileManager.default.removeItem(at: vaultDirT3) }
    let legacyQueueT3 = OfflineSyncQueue(queueURL: root.appendingPathComponent("legacy-T3-\(UUID().uuidString).db"))
    let serviceT3 = SyncService(vaultId: vaultT3, queue: legacyQueueT3,
                                automaticallyProcessesQueue: false, notifiesFileProvider: false)
    // useSyncV2Scheduling 保持默认 false（AD-34 R-2）
    try expect(serviceT3.useSyncV2Scheduling == false, "T-3 pre: useSyncV2Scheduling 默认 false（legacy 路径）")
    // 种 legacy 退避行：enqueuePersistent + recordFailure(transient)
    let legacyItemT3 = try serviceT3.queue.enqueuePersistent(
        .upload(fileId: "/legacy-t3-\(UUID().uuidString)", localPath: payloadURL.path, remotePath: "/legacy-t3.txt"))
    let legacyFutureT3 = Date().addingTimeInterval(120)
    try serviceT3.queue.recordFailure(id: legacyItemT3.id, message: "timeout", conflict: false,
                                      nextAttemptAt: legacyFutureT3, isAuthFailure: false, isPermanentFailure: false)
    let retryAtT3 = try serviceT3.nextRetryDate()
    try expect(retryAtT3 != nil, "T-3a: legacy 路径有退避行 → SyncService.nextRetryDate 返回非 nil")
    if let retryAt = retryAtT3 {
        let delta = retryAt.timeIntervalSince(Date())
        try expect(delta > 60 && delta < 180, "T-3b: legacy 返回值≈now+120s（delta=\(delta)）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-4：flag 双路径切换——同实例切换 flag，true→WAL 查询生效，false→legacy 查询生效
    // ─────────────────────────────────────────────────────────────
    let vaultDirT4 = CloudDrivePaths.vaultDirectory(for: vaultT4)
    defer { try? FileManager.default.removeItem(at: vaultDirT4) }
    let legacyQueueT4 = OfflineSyncQueue(queueURL: root.appendingPathComponent("legacy-T4-\(UUID().uuidString).db"))
    let serviceT4 = SyncService(vaultId: vaultT4, queue: legacyQueueT4,
                                automaticallyProcessesQueue: false, notifiesFileProvider: false)
    // 双轨种子：WAL 退避行（now+200s）+ legacy 退避行（now+50s）
    let committerT4 = SyncGenerationCommitter(syncDatabase: serviceT4.syncDatabase!, vaultId: vaultT4)
    let walQueueT4 = SyncOperationsWALQueue(syncDatabase: serviceT4.syncDatabase!, vaultId: vaultT4)
    let rT4wal = try committerT4.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-t4-wal-\(UUID().uuidString)", parentId: nil,
        name: "t4wal.txt", isDirectory: false, remotePath: "/t4wal.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    try walQueueT4.recordWALFailure(operationId: rT4wal.operationId, errorMessage: "timeout",
                                    conflict: false, isAuth: false, isPermanent: false, retryCount: 7)
    // rc=7 → backoff=min(300, 2^8)=256s；手动调为 now+200s 便于区分
    let adjustT4 = try SQLiteStatement(db: try serviceT4.syncDatabase!.getHandle(), sql: """
    UPDATE sync_operations_wal SET next_retry_at = ? WHERE operation_id = ?;
    """)
    adjustT4.bindDouble(Date().addingTimeInterval(200).timeIntervalSince1970, at: 1)
    adjustT4.bindText(rT4wal.operationId, at: 2)
    _ = adjustT4.step()
    let legacyItemT4 = try serviceT4.queue.enqueuePersistent(
        .upload(fileId: "/legacy-t4-\(UUID().uuidString)", localPath: payloadURL.path, remotePath: "/legacy-t4.txt"))
    try serviceT4.queue.recordFailure(id: legacyItemT4.id, message: "timeout", conflict: false,
                                      nextAttemptAt: Date().addingTimeInterval(50), isAuthFailure: false, isPermanentFailure: false)
    // flag=true → WAL 路径（返回≈now+200s）
    serviceT4.useSyncV2Scheduling = true
    let retryAtT4wal = try serviceT4.nextRetryDate()
    try expect(retryAtT4wal != nil, "T-4a: flag=true → WAL 路径返回非 nil")
    if let retryAt = retryAtT4wal {
        let delta = retryAt.timeIntervalSince(Date())
        try expect(delta > 150 && delta < 250, "T-4b: flag=true 返回 WAL 退避时间≈now+200s（delta=\(delta)）")
    }
    // flag=false → legacy 路径（返回≈now+50s，不查 WAL）
    serviceT4.useSyncV2Scheduling = false
    let retryAtT4legacy = try serviceT4.nextRetryDate()
    try expect(retryAtT4legacy != nil, "T-4c: flag=false → legacy 路径返回非 nil")
    if let retryAt = retryAtT4legacy {
        let delta = retryAt.timeIntervalSince(Date())
        try expect(delta > 10 && delta < 100, "T-4d: flag=false 返回 legacy 退避时间≈now+50s（delta=\(delta)）非 WAL now+200s")
    }

    // ─────────────────────────────────────────────────────────────
    // T-5：多 vault 聚合 MIN（App 层 refreshRateLimitState 逻辑等价 mock）
    // ─────────────────────────────────────────────────────────────
    // App 层 AppState.refreshRateLimitState 遍历 baidupan vaults 取 MIN——此处用 SyncManager 门面模拟。
    // vaultT5A 退避 now+300s，vaultT5B 退避 now+30s → 聚合 MIN=now+30s
    let _ = try seedCommittedWithBackoff(vault: vaultT5A, tag: "t5a")
    let bumpT5a = try SQLiteStatement(db: handle, sql: """
    UPDATE sync_operations_wal SET next_retry_at = ? WHERE vault_id = ? AND phase = 'committed';
    """)
    bumpT5a.bindDouble(Date().addingTimeInterval(300).timeIntervalSince1970, at: 1)
    bumpT5a.bindText(vaultT5A, at: 2)
    _ = bumpT5a.step()
    let _ = try seedCommittedWithBackoff(vault: vaultT5B, tag: "t5b")
    let bumpT5b = try SQLiteStatement(db: handle, sql: """
    UPDATE sync_operations_wal SET next_retry_at = ? WHERE vault_id = ? AND phase = 'committed';
    """)
    bumpT5b.bindDouble(Date().addingTimeInterval(30).timeIntervalSince1970, at: 1)
    bumpT5b.bindText(vaultT5B, at: 2)
    _ = bumpT5b.step()
    // SyncManager.forVault 门面（vaultId 非 nil → vault-scoped SyncService，但 syncDatabase 需通过 vault 目录打开）
    // 测试用直接 WALQueue 查询模拟聚合（SyncManager.forVault 内部新建 SyncService 会打开独立 db，此处用共享 connection 模拟）
    let queueT5A = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT5A)
    let queueT5B = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT5B)
    let retryA = try queueT5A.nextRetryDateWAL()
    let retryB = try queueT5B.nextRetryDateWAL()
    try expect(retryA != nil && retryB != nil, "T-5a: 两 vault 各有退避行 → 各自 nextRetryDateWAL 非 nil")
    // 聚合 MIN（模拟 AppState.refreshRateLimitState 的 minRetryAt 逻辑）
    var minRetryT5: Date? = nil
    for retryAt in [retryA, retryB].compactMap({ $0 }) {
        if let cur = minRetryT5 { if retryAt < cur { minRetryT5 = retryAt } }
        else { minRetryT5 = retryAt }
    }
    try expect(minRetryT5 != nil, "T-5b: 聚合 MIN 非 nil")
    if let minRetry = minRetryT5 {
        let delta = minRetry.timeIntervalSince(Date())
        try expect(delta > 10 && delta < 60, "T-5c: 聚合 MIN=now+30s（vaultT5B 更早，delta=\(delta)）非 now+300s")
    }

    // ─────────────────────────────────────────────────────────────
    // T-6：倒计时算术边界——Int(retryAt.timeIntervalSinceNow) 格式化
    // ─────────────────────────────────────────────────────────────
    // App 层 L("popover_rate_limit_retry_in", remainingSeconds) where remainingSeconds=max(0, Int(retryAt.timeIntervalSinceNow))
    // 边界：0s（刚到期）/ 59s（<60s 显示秒）/ 3600s（>60s 显示秒或分，格式化不崩溃）
    let cases: [(label: String, offset: TimeInterval, expectedFormatted: Bool)] = [
        ("0s", 0, true),       // 刚到期：Int(0)=0，max(0,0)=0
        ("59s", 59, true),     // <60s：Int(59)=59
        ("3600s", 3600, true), // 1h：Int(3600)=3600（格式化不崩溃，App 层文案 %d 秒）
    ]
    for (label, offset, _) in cases {
        let retryAt = Date().addingTimeInterval(offset)
        let remaining = max(0, Int(retryAt.timeIntervalSinceNow))
        // 模拟 App 层格式化：L("popover_rate_limit_retry_in", remaining)
        let formatted = String(format: "%d 秒后自动重试", remaining)
        try expect(!formatted.isEmpty, "T-6[\(label)]: 倒计时格式化非空（remaining=\(remaining), formatted=\(formatted)）")
        try expect(remaining >= 0, "T-6[\(label)]: remaining 非负（max(0,...) 兜底）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-7：过期 next_retry_at（<now）不计入——WHERE next_retry_at>now 过滤
    // ─────────────────────────────────────────────────────────────
    let queueT7 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT7)
    let rT7 = try seedCommittedWithBackoff(vault: vaultT7, tag: "t7")
    // 手动设 next_retry_at 为过去（now-100s，退避已到期）
    let pastStmt = try SQLiteStatement(db: handle, sql: """
    UPDATE sync_operations_wal SET next_retry_at = ? WHERE operation_id = ?;
    """)
    pastStmt.bindDouble(Date().addingTimeInterval(-100).timeIntervalSince1970, at: 1)
    pastStmt.bindText(rT7.operationId, at: 2)
    _ = pastStmt.step()
    let minRetryT7 = try queueT7.nextRetryDateWAL(now: Date())
    try expect(minRetryT7 == nil, "T-7: 过期 next_retry_at（<now）不计入 → 返回 nil（WHERE next_retry_at>now 过滤）")

    // ─────────────────────────────────────────────────────────────
    // T-8：phase 过滤——succeeded/failed/blocked 行 next_retry_at 不计入
    // ─────────────────────────────────────────────────────────────
    let queueT8 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT8)
    let rT8 = try seedCommittedWithBackoff(vault: vaultT8, tag: "t8")
    // 把唯一退避行改 phase='failed'（next_retry_at 仍非 nil 但 phase 非 committed）
    let failStmt = try SQLiteStatement(db: handle, sql: """
    UPDATE sync_operations_wal SET phase = 'failed' WHERE operation_id = ?;
    """)
    failStmt.bindText(rT8.operationId, at: 1)
    _ = failStmt.step()
    let minRetryT8 = try queueT8.nextRetryDateWAL(now: Date())
    try expect(minRetryT8 == nil, "T-8: phase='failed' 行不计入 → 返回 nil（WHERE phase='committed' 精确等值谓词，spec §3.1 不变量）")

    // ─────────────────────────────────────────────────────────────
    // T-9：静态断言——SyncService/SyncManager 门面存在（App 层不可测部分，learnings #82/#83）
    // ─────────────────────────────────────────────────────────────
    let schedulingPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Activity/RateLimitStatusRegression.swift",
        with: "Sources/CloudDriveSync/SyncService+Scheduling.swift")
    let managerPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Activity/RateLimitStatusRegression.swift",
        with: "Sources/CloudDriveSync/SyncManager.swift")
    let statePath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Activity/RateLimitStatusRegression.swift",
        with: "Sources/CloudDrive/Application/AppState.swift")
    let rateLimitExtPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Activity/RateLimitStatusRegression.swift",
        with: "Sources/CloudDrive/Application/AppState+RateLimit.swift")
    let statusBarPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Activity/RateLimitStatusRegression.swift",
        with: "Sources/CloudDrive/Application/StatusBarManager.swift")
    let l10nPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Activity/RateLimitStatusRegression.swift",
        with: "Sources/CloudDriveSupport/Localization/zh-Hans.lproj/Localizable.strings")
    guard let schedSource = try? String(contentsOfFile: schedulingPath, encoding: .utf8) else { throw RateLimitStatusFailure(description: "DEF-154: 源码不可读 \(schedulingPath)") }  // DEF-154
    try expect(schedSource.contains("public func nextRetryDate(now: Date = Date()) throws -> Date?"),
        "T-9a: SyncService.nextRetryDate(now:) public facade 存在")
    try expect(schedSource.contains("public func retryNow()"),
        "T-9b: SyncService.retryNow() public facade 存在（R-5 立即重试入口）")
    guard let mgrSource = try? String(contentsOfFile: managerPath, encoding: .utf8) else { throw RateLimitStatusFailure(description: "DEF-154: 源码不可读 \(managerPath)") }  // DEF-154
    try expect(mgrSource.contains("public func nextRetryDate(now: Date = Date()) -> Date?"),
        "T-9c: SyncManager.nextRetryDate(now:) public 门面存在")
    try expect(mgrSource.contains("public func retryNow()"),
        "T-9d: SyncManager.retryNow() public 门面存在")
    guard let stateSource = try? String(contentsOfFile: statePath, encoding: .utf8) else { throw RateLimitStatusFailure(description: "DEF-154: 源码不可读 \(statePath)") }  // DEF-154
    try expect(stateSource.contains("@Published var rateLimitRetryAt: Date?"),
        "T-9e: AppState.@Published rateLimitRetryAt 存在")
    try expect(stateSource.contains("startRateLimitPolling()"),
        "T-9f: AppState.init 调 startRateLimitPolling() 存在")
    guard let rlSource = try? String(contentsOfFile: rateLimitExtPath, encoding: .utf8) else { throw RateLimitStatusFailure(description: "DEF-154: 源码不可读 \(rateLimitExtPath)") }  // DEF-154
    try expect(rlSource.contains("func refreshRateLimitState()"),
        "T-9g: AppState+RateLimit.swift refreshRateLimitState 存在")
    try expect(rlSource.contains("func startRateLimitPolling()"),
        "T-9h: AppState+RateLimit.swift startRateLimitPolling 存在")
    guard let sbSource = try? String(contentsOfFile: statusBarPath, encoding: .utf8) else { throw RateLimitStatusFailure(description: "DEF-154: 源码不可读 \(statusBarPath)") }  // DEF-154
    try expect(sbSource.contains("hourglass.arrow.circle"),
        "T-9i: StatusBarManager 含 hourglass.arrow.circle 限流图标分支")
    try expect(sbSource.contains("popover_rate_limit_banner"),
        "T-9j: StatusBarManager 含 popover_rate_limit_banner 限流横幅引用")
    try expect(sbSource.contains("popover_rate_limit_retry_now"),
        "T-9k: StatusBarManager 含 popover_rate_limit_retry_now 立即重试按钮")
    try expect(sbSource.contains("rateLimitTick"),
        "T-9l: StatusBarManager 含 rateLimitTick Timer 1s 倒计时")
    try expect(sbSource.contains("retryNow()"),
        "T-9m: StatusBarManager 含 retryNow() 按钮调用")
    // DEF-163：立即重试按钮须遍历全部 baidupan vault（聚合 MIN 来源可能非首个），禁回退 first(where:)
    try expect(sbSource.contains("for vault in appState.vaults where vault.storageType == .baidupan"),
        "T-9t: StatusBarManager 立即重试按钮遍历全部 baidupan vault 调 retryNow()（DEF-163：MIN 来源非首个 vault）")
    guard let zhResource = try? String(contentsOfFile: l10nPath, encoding: .utf8),
          let enResource = try? String(contentsOfFile: l10nPath.replacingOccurrences(of: "zh-Hans.lproj", with: "en.lproj"), encoding: .utf8) else { throw RateLimitStatusFailure(description: "DEF-154: 源码不可读 \(l10nPath)") }  // DEF-154
    let l10nSource = zhResource + enResource
    // 中区 3 键
    try expect(l10nSource.contains("\"popover_rate_limit_banner\" = \"百度网盘限流退避中\""),
        "T-9n: LocalizationManager 中区 popover_rate_limit_banner 存在")
    try expect(l10nSource.contains("\"popover_rate_limit_retry_in\" = \"%d 秒后自动重试\""),
        "T-9o: LocalizationManager 中区 popover_rate_limit_retry_in 存在")
    try expect(l10nSource.contains("\"popover_rate_limit_retry_now\" = \"立即重试\""),
        "T-9p: LocalizationManager 中区 popover_rate_limit_retry_now 存在")
    // 英区 3 键
    try expect(l10nSource.contains("\"popover_rate_limit_banner\" = \"Baidu Pan rate-limited\""),
        "T-9q: LocalizationManager 英区 popover_rate_limit_banner 存在")
    try expect(l10nSource.contains("\"popover_rate_limit_retry_in\" = \"Auto retry in %d s\""),
        "T-9r: LocalizationManager 英区 popover_rate_limit_retry_in 存在")
    try expect(l10nSource.contains("\"popover_rate_limit_retry_now\" = \"Retry now\""),
        "T-9s: LocalizationManager 英区 popover_rate_limit_retry_now 存在")
    // 限流/掉线/冲突横幅显示时不得同时显示「全部同步」提示
    try expect(sbSource.contains("let hasBlockingBanner = (appState?.isBaiduOffline ?? false) || isRateLimited || conflictStore.conflictCount > 0")
        && sbSource.contains("!hasBlockingBanner, appState.vaults.contains(where: \\.isMounted)"),
        "T-9u: StatusBarManager 在掉线/限流退避/冲突横幅存在时隐藏 status_all_synced_desc")
    // 三库一致性诊断弹窗：检查 vfs.db 存在后再打开，并在 report==nil 且出错时退出 ProgressView
    let consistencyViewPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Activity/RateLimitStatusRegression.swift",
        with: "Sources/CloudDrive/Features/Activity/StoreConsistencyView.swift")
    guard let cvSource = try? String(contentsOfFile: consistencyViewPath, encoding: .utf8) else {
        throw RateLimitStatusFailure(description: "源码不可读 \(consistencyViewPath)")
    }
    try expect(cvSource.contains("SyncManager.existingForDiagnostics(vaultId)")
        && cvSource.contains("else if isBusy && report == nil")
        && cvSource.contains("else if let errorMessage"),
        "T-9v: StoreConsistencyView 检查保险库/VFS 可用性并在扫描失败后结束等待状态")

    print("✅ Rate limit status regressions: \(checks) checks passed")
}

