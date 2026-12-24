//
//  WALCrashRecoveryRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.4.1 / G-C.3 崩溃恢复「严格全字节内容证明 + completion receipt」回归。
//  upload 只有 verifyUploadedContent 返回强 ETag 才补交成功；其余结果保持 sending，禁止重领/重 PUT。
//    T-CR-1  补交成功（createFile，commitGeneration+claimWAL→sending；全字节一致
//            → succeeded+is_dirty=0+etag_received+sync_status=synced+etag）
//    T-CR-2  proof nil → sending + claimWAL 不可再领取 + 零 PUT
//    T-CR-3  同尺寸异字节 → sending（尺寸相同不构成内容证明）
//    T-CR-4  createDir/move 恢复 committed；delete 只读核验并保持 sending
//    T-CR-5  proof throw → sending（fail-closed，不重领、不重 PUT）
//    T-CR-6  无重复上传：补交后 nextReadyWAL==nil + claimWAL==nil + uploadFile 计数==0（AC-1）
//    T-CR-7  隔离数据库中的空 sending 集 no-op（避免前述未决 upload 干扰）
//    T-CR-8  多行混合分类（createFile 全字节一致 / modifyContent 尺寸不符 / createDir
//            → succeeded/sending/committed）
//    T-CR-9  兼容回归：WALSchedulingRegression T-RESET-1a~c 入口存在（全量绿由 test.sh 验证）
//    T-CR-10 静态锚：recoverAbandonedWALWithRemoteVerification + abandonedSendingWAL 源码存在
//    T-CR-11 stale 租约（AC-3 引用既有覆盖）：TokenStore leaseDuration=30 静态锚 + SingleFlight T-4 先例
//    T-CR-12 双轨门控静态：Scheduling useSyncV2Scheduling 分流行存在（flag=false 默认=恢复不可达）
//    T-CR-13 内容证明后的本地提交异常：sending+receipt 保留，重放成功且全程零 PUT
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
@testable import CloudDriveSync

private struct WALCrashRecoveryFailure: Error, CustomStringConvertible {
    let description: String
}

/// 崩溃恢复全字节证明 stub：按路径保存远端字节/ETag，并记录 proof/upload 调用。
/// 只有本地全部字节与远端一致时才返回 ETag；尺寸或路径相同本身绝不构成证明。
/// NSLock 保护计数（单线程测试下非必需，形态对齐生产 contextLock.withLock 范式）。
final class CrashRecoveryProofStorage: StorageClient, @unchecked Sendable {
    var proofResults: [String: (bytes: Data, etag: String?)] = [:]
    var proofThrowPaths: Set<String> = []
    var remoteResources: [StorageResource] = []
    var deletionAttempts = 0
    private let lock = NSLock()
    private var _proofCount = 0
    private var _proofCountByPath: [String: Int] = [:]
    private var _uploadCount = 0
    var proofCallCount: Int { lock.lock(); defer { lock.unlock() }; return _proofCount }
    var uploadCallCount: Int { lock.lock(); defer { lock.unlock() }; return _uploadCount }
    func proofCallCount(for path: String) -> Int {
        lock.lock(); defer { lock.unlock() }
        return _proofCountByPath[path] ?? 0
    }

    func listDirectory(path: String) async throws -> [StorageResource] {
        remoteResources.filter { ($0.path as NSString).deletingLastPathComponent == path }
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        throw StorageError.notFound
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        lock.lock(); _uploadCount += 1; lock.unlock()
    }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws { deletionAttempts += 1 }
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func exists(path: String) async throws -> Bool { false }

    /// 严格证明夹具：模拟钉住同一远端 revision 后下载并逐字节比较。
    func verifyUploadedContent(localURL: URL, remotePath: String) async throws -> String? {
        lock.lock()
        _proofCount += 1
        _proofCountByPath[remotePath, default: 0] += 1
        lock.unlock()
        if proofThrowPaths.contains(remotePath) {
            throw StorageError.networkError("content proof simulated failure")
        }
        guard let remote = proofResults[remotePath] else { return nil }
        let localBytes = try Data(contentsOf: localURL, options: .mappedIfSafe)
        guard localBytes == remote.bytes else { return nil }
        return remote.etag
    }
}

/// 崩溃恢复回归入口（由 main.swift 两处注册块调用）。
public func runWALCrashRecoveryRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw WALCrashRecoveryFailure(description: description) }
        checks += 1
        print("  ✅ [WALCrashRecovery] PASSED: \(description)")
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔄  Running WAL Crash Recovery Regressions (REQ001-D.4.1 / G-C.3)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // ── 夹具：共享 sync_v2.db（对齐 NetworkRecoveryWALRegression 范式）──
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-d41-crash-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // Service + stub（复用 NetworkRecoveryStubNetwork，同 module internal）。
    // Recovery now commits through the service's own receipt pipeline, so the
    // fixture must use the same vault and sync_v2.db as that pipeline.
    let vaultMain = "vault-crash-\(UUID().uuidString)"
    let vaultDir = CloudDrivePaths.vaultDirectory(for: vaultMain)
    defer { try? FileManager.default.removeItem(at: vaultDir) }
    let stub = CrashRecoveryProofStorage()
    let legacyQueue = OfflineSyncQueue(queueURL: root.appendingPathComponent("legacy-\(UUID().uuidString).db"))
    let service = SyncService(vaultId: vaultMain, queue: legacyQueue,
                              networkMonitor: NetworkRecoveryStubNetwork(),
                              automaticallyProcessesQueue: false, notifiesFileProvider: false)
    service.configure(storageClient: stub)
    guard let connection = service.syncDatabase else {
        throw WALCrashRecoveryFailure(description: "service sync_v2.db unavailable")
    }
    let handle = try connection.getHandle()

    let payloadURL = root.appendingPathComponent("d41-payload.bin")
    let payloadBytes = Data("REQ001-D.4.1 crash recovery payload".utf8)
    try payloadBytes.write(to: payloadURL)

    // 种子助手：commitGeneration(createFile) → claimWAL → phase='sending'（模拟崩溃残留）
    // 生产真实参数形态（教训 #62）：禁止手工 SQL INSERT 绕开 Committer 四写。
    func seedSendingRow(vault: String, tag: String) throws -> WALQueueItem {
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        let r = try committer.commitGeneration(
            payloadURL: payloadURL, objectId: "obj-\(tag)-\(UUID().uuidString)", parentId: nil,
            name: "\(tag).txt", isDirectory: false, remotePath: "/\(tag).txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        let queue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vault, legacyQueue: service.queue)
        guard let claimed = try queue.claimWAL(operationId: r.operationId) else {
            throw WALCrashRecoveryFailure(description: "seedSendingRow: claimWAL returned nil for \(tag)")
        }
        return claimed
    }

    // ─────────────────────────────────────────────────────────────
    // T-CR-1：补交成功（createFile，生产真实形态）
    //     commitGeneration+claimWAL→sending；全字节证明返回强 ETag
    //     → succeeded+is_dirty=0+etag_received+synced
    //     AC-1 无重复 / AC-2 命中分支
    // ─────────────────────────────────────────────────────────────
    let vaultT1 = vaultMain
    let item1 = try seedSendingRow(vault: vaultT1, tag: "t1")
    let queueT1 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT1, legacyQueue: service.queue)
    let etagT1 = "\"proof-crash-t1\""
    stub.proofResults["/t1.txt"] = (bytes: payloadBytes, etag: etagT1)
    try await service.recoverAbandonedWALWithRemoteVerification(walQueue: queueT1)
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(item1.operationId)';") == "succeeded",
        "T-CR-1a: phase=='succeeded'（补交成功事务）")
    try expect(try scalarInt64(handle,
        "SELECT is_dirty FROM item_generations WHERE generation_id='\(item1.generation)';") == 0,
        "T-CR-1b: item_generations.is_dirty==0（远端确认清洁）")
    try expect(try scalarText(handle,
        "SELECT etag_received FROM item_generations WHERE generation_id='\(item1.generation)';") == etagT1,
        "T-CR-1c: etag_received==proof.etag（远端强 ETag 落盘）")
    try expect(try scalarText(handle,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultT1)' AND object_id='\(item1.objectId)';") == "synced",
        "T-CR-1d: sync_items.sync_status=='synced'")
    try expect(try scalarText(handle,
        "SELECT etag FROM sync_items WHERE vault_id='\(vaultT1)' AND object_id='\(item1.objectId)';") == etagT1,
        "T-CR-1e: sync_items.etag==proof.etag（COALESCE 写入）")

    // ─────────────────────────────────────────────────────────────
    // T-CR-6：无重复上传语义（与 T-CR-1 同行：补交后 nextReadyWAL==nil+claimWAL==nil+uploadFile==0）
    //     AC-1 无重复上传
    // ─────────────────────────────────────────────────────────────
    try expect(try queueT1.nextReadyWAL() == nil,
        "T-CR-6a: nextReadyWAL()==nil（无 committed 行可领取）")
    try expect(try queueT1.claimWAL(operationId: item1.operationId) == nil,
        "T-CR-6b: claimWAL()==nil（已 succeeded，CAS 不命中 phase='committed'）")
    try expect(stub.uploadCallCount == 0,
        "T-CR-6c: uploadFile 调用计数==0（补交=纯事务，零网络重发）")

    // ─────────────────────────────────────────────────────────────
    // T-CR-2：proof nil → sending + 不可重领 + 零 PUT（未证明不是重发许可）
    // ─────────────────────────────────────────────────────────────
    let vaultT2 = vaultMain
    let item2 = try seedSendingRow(vault: vaultT2, tag: "t2")
    let queueT2 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT2)
    // stub.proofResults 无 "/t2.txt" → proof 返回 nil。
    let uploadsBeforeT2 = stub.uploadCallCount
    try await service.recoverAbandonedWALWithRemoteVerification(walQueue: queueT2)
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(item2.operationId)';") == "sending",
        "T-CR-2a: proof nil → phase 保持 'sending'（绝不 blind reset committed）")
    try expect(try queueT2.claimWAL(operationId: item2.operationId) == nil
        && stub.uploadCallCount == uploadsBeforeT2,
        "T-CR-2b: 未证明 upload 不得重领或重 PUT")

    // ─────────────────────────────────────────────────────────────
    // T-CR-3：同尺寸异字节 → sending（推翻旧 size-only 误判）
    // ─────────────────────────────────────────────────────────────
    let vaultT3 = vaultMain
    let item3 = try seedSendingRow(vault: vaultT3, tag: "t3")
    let queueT3 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT3)
    var differentBytesT3 = payloadBytes
    let firstByteIndexT3 = differentBytesT3.startIndex
    let firstByteT3 = differentBytesT3[firstByteIndexT3]
    differentBytesT3[firstByteIndexT3] = firstByteT3 ^ 0xFF
    try expect(differentBytesT3.count == payloadBytes.count && differentBytesT3 != payloadBytes,
        "T-CR-3a: 夹具必须为同尺寸异字节")
    stub.proofResults["/t3.txt"] = (bytes: differentBytesT3, etag: "\"proof-size-only-must-fail\"")
    let uploadsBeforeT3 = stub.uploadCallCount
    try await service.recoverAbandonedWALWithRemoteVerification(walQueue: queueT3)
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(item3.operationId)';") == "sending"
        && queueT3.claimWAL(operationId: item3.operationId) == nil
        && stub.uploadCallCount == uploadsBeforeT3,
        "T-CR-3b: 同尺寸异字节保持 sending，不得重领或重 PUT")
    try expect(try scalarInt64(handle,
        "SELECT is_dirty FROM item_generations WHERE generation_id='\(item3.generation)';") == 1
        && scalarText(handle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultT3)' AND object_id='\(item3.objectId)';") == "localCommitted",
        "T-CR-3c: 内容不符不得清洁 generation 或将 sync_items 标为 synced")

    // ─────────────────────────────────────────────────────────────
    // T-CR-4：createDir/move 恢复 committed；delete 只读核验并保持 sending
    //     commitGeneration 造 createFile 行后 UPDATE operation_type（仅调 type 字段）
    //     AC-2 范围限定
    // ─────────────────────────────────────────────────────────────
    let vaultT4 = vaultMain
    let item4a = try seedSendingRow(vault: vaultT4, tag: "t4-dir")
    let deleteReceipt = try SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT4)
        .commitDelete(objectId: "obj-t4-del-\(UUID().uuidString)", parentId: nil, name: "t4-del.txt",
                      isDirectory: false, remotePath: "/t4-del.txt", expectedBaseETag: "\"t4-del\"")
    let item4c = try seedSendingRow(vault: vaultT4, tag: "t4-mov")
    let queueT4 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT4)
    guard let item4b = try queueT4.claimWAL(operationId: deleteReceipt.operationId) else {
        throw WALCrashRecoveryFailure(description: "T-CR-4: Missing accepted deletion claim")
    }
    stub.remoteResources = [StorageResource(path: "/t4-del.txt", displayName: "t4-del.txt",
                                              isDirectory: false, contentLength: 1, etag: "\"t4-del\"")]
    // Other operation classification remains unchanged.
    try setOperationType(handle, operationId: item4a.operationId, type: "createDir")
    try setOperationType(handle, operationId: item4c.operationId, type: "move")
    try await service.recoverAbandonedWALWithRemoteVerification(walQueue: queueT4)
    try expect(stub.proofCallCount(for: item4a.targetPath) == 0
        && stub.proofCallCount(for: item4b.targetPath) == 0
        && stub.proofCallCount(for: item4c.targetPath) == 0,
        "T-CR-4a: non-upload operations avoid byte-comparison upload proof")
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(item4a.operationId)';") == "committed",
        "T-CR-4b: createDir → committed")
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(item4b.operationId)';") == "sending"
        && scalarText(handle, "SELECT last_error_code FROM sync_operations_wal WHERE operation_id='\(item4b.operationId)';") == "delete-proof-required"
        && queueT4.claimWAL(operationId: item4b.operationId) == nil && stub.deletionAttempts == 0,
        "T-CR-4c: existing remote delete target retains sending proof and cannot be reclaimed")
    try expect(try scalarText(handle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultT4)' AND object_id='\(item4b.objectId)';") == "pendingDelete",
        "T-CR-4e: unverified deletion retains pendingDelete")
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(item4c.operationId)';") == "committed",
        "T-CR-4d: move → committed")

    // ─────────────────────────────────────────────────────────────
    // T-CR-5：proof throw → sending（证明异常同样 fail-closed）
    // ─────────────────────────────────────────────────────────────
    let vaultT5 = vaultMain
    let item5 = try seedSendingRow(vault: vaultT5, tag: "t5")
    let queueT5 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT5)
    stub.proofThrowPaths.insert("/t5.txt")
    let uploadsBeforeT5 = stub.uploadCallCount
    try await service.recoverAbandonedWALWithRemoteVerification(walQueue: queueT5)
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(item5.operationId)';") == "sending"
        && queueT5.claimWAL(operationId: item5.operationId) == nil
        && stub.uploadCallCount == uploadsBeforeT5,
        "T-CR-5: proof throw 保持 sending，不得重领或重 PUT")
    stub.proofThrowPaths.remove("/t5.txt")

    // ─────────────────────────────────────────────────────────────
    // T-CR-7：隔离数据库中的空 sending 集 no-op。
    // 主库仍保留 T2/T3/T5 的未决 sending upload，不能拿来断言全库为空。
    // ─────────────────────────────────────────────────────────────
    let vaultT7 = "vault-crash-empty-\(UUID().uuidString)"
    let vaultDirT7 = CloudDrivePaths.vaultDirectory(for: vaultT7)
    defer { try? FileManager.default.removeItem(at: vaultDirT7) }
    let stubT7 = CrashRecoveryProofStorage()
    let legacyQueueT7 = OfflineSyncQueue(queueURL: root.appendingPathComponent("legacy-empty-\(UUID().uuidString).db"))
    let serviceT7 = SyncService(vaultId: vaultT7, queue: legacyQueueT7,
                                networkMonitor: NetworkRecoveryStubNetwork(),
                                automaticallyProcessesQueue: false, notifiesFileProvider: false)
    serviceT7.configure(storageClient: stubT7)
    guard let connectionT7 = serviceT7.syncDatabase else {
        throw WALCrashRecoveryFailure(description: "T-CR-7 isolated sync_v2.db unavailable")
    }
    let queueT7 = SyncOperationsWALQueue(syncDatabase: connectionT7, vaultId: vaultT7, legacyQueue: legacyQueueT7)
    let awaitingT7 = try await serviceT7.recoverAbandonedWALWithRemoteVerification(walQueue: queueT7)
    try expect(!awaitingT7 && stubT7.proofCallCount == 0 && stubT7.uploadCallCount == 0,
        "T-CR-7: 真正空 sending 集 → no-op（proof/upload 均为零）")

    // ─────────────────────────────────────────────────────────────
    // T-CR-8：多行混合分类（createFile 全字节一致 / modifyContent 尺寸不符 / createDir）
    //     → succeeded / sending / committed 各归其位
    // ─────────────────────────────────────────────────────────────
    let vaultT8 = vaultMain
    let item8a = try seedSendingRow(vault: vaultT8, tag: "t8-hit")
    let item8b = try seedSendingRow(vault: vaultT8, tag: "t8-miss")
    try setOperationType(handle, operationId: item8b.operationId, type: "modifyContent")
    let item8c = try seedSendingRow(vault: vaultT8, tag: "t8-dir")
    try setOperationType(handle, operationId: item8c.operationId, type: "createDir")
    let queueT8 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT8)
    var sizeMismatchT8 = payloadBytes
    sizeMismatchT8.append(0xFF)
    stub.proofResults["/t8-hit.txt"] = (bytes: payloadBytes, etag: "\"proof-t8-hit\"")
    stub.proofResults["/t8-miss.txt"] = (bytes: sizeMismatchT8, etag: "\"proof-t8-size-mismatch\"")
    let uploadsBeforeT8 = stub.uploadCallCount
    try await service.recoverAbandonedWALWithRemoteVerification(walQueue: queueT8)
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(item8a.operationId)';") == "succeeded",
        "T-CR-8a: createFile 全字节证明一致 → succeeded")
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(item8b.operationId)';") == "sending",
        "T-CR-8b: modifyContent 尺寸/内容不符 → sending")
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(item8c.operationId)';") == "committed",
        "T-CR-8c: createDir 直通 → committed")
    try expect(try queueT8.claimWAL(operationId: item8b.operationId) == nil
        && stub.uploadCallCount == uploadsBeforeT8,
        "T-CR-8d: 混合恢复中的未证明 upload 不得重领或重 PUT")

    // ─────────────────────────────────────────────────────────────
    // T-CR-9：兼容回归——WALSchedulingRegression T-RESET-1a~c 入口存在（全量绿由 test.sh 验证）
    //     向后兼容
    // ─────────────────────────────────────────────────────────────
    let walSchedulingPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/WALCrashRecoveryRegression.swift",
        with: "Tests/CloudDriveCoreTests/Queue/WALSchedulingRegression.swift")
    guard let walSchedSource = try? String(contentsOfFile: walSchedulingPath, encoding: .utf8) else { throw WALCrashRecoveryFailure(description: "DEF-154: 源码不可读 \(walSchedulingPath)") }  // DEF-154
    try expect(walSchedSource.contains("func runWALSchedulingRegressionTests"),
        "T-CR-9a: WALSchedulingRegression 入口仍在（T-RESET-1a~c 兼容前提；全量绿由 test.sh 验证）")
    try expect(walSchedSource.contains("resetAbandonedWAL"),
        "T-CR-9b: WALSchedulingRegression 仍引用 resetAbandonedWAL（原函数保留=兼容）")

    // ─────────────────────────────────────────────────────────────
    // T-CR-10：静态锚——recoverAbandonedWALWithRemoteVerification + abandonedSendingWAL 源码存在
    //     防回归漂移（#file 静态断言范式，对齐 NetworkRecovery T-9）
    // ─────────────────────────────────────────────────────────────
    let walExecutionPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/WALCrashRecoveryRegression.swift",
        with: "Sources/CloudDriveSync/SyncService+WALExecution.swift")
    let walQueuePath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/WALCrashRecoveryRegression.swift",
        with: "Sources/CloudDriveSync/Queue/SyncOperationsWALQueue.swift")
    guard let execSource = try? String(contentsOfFile: walExecutionPath, encoding: .utf8) else { throw WALCrashRecoveryFailure(description: "DEF-154: 源码不可读 \(walExecutionPath)") }  // DEF-154
    try expect(execSource.contains("func recoverAbandonedWALWithRemoteVerification"),
        "T-CR-10a: WALExecution 源含 recoverAbandonedWALWithRemoteVerification（防回归漂移）")
    try expect(execSource.contains("recoverSingleAbandonedWAL"),
        "T-CR-10b: WALExecution 源含 recoverSingleAbandonedWAL（私有辅助）")
    guard let queueSource = try? String(contentsOfFile: walQueuePath, encoding: .utf8) else { throw WALCrashRecoveryFailure(description: "DEF-154: 源码不可读 \(walQueuePath)") }  // DEF-154
    try expect(queueSource.contains("func abandonedSendingWAL"),
        "T-CR-10c: WALQueue 源含 abandonedSendingWAL（只读 SELECT sending 行）")
    try expect(queueSource.contains("func resetWALToCommitted"),
        "T-CR-10d: WALQueue 源含 resetWALToCommitted（单行精准回退）")

    // ─────────────────────────────────────────────────────────────
    // T-CR-11：stale 刷新租约（AC-3 引用既有覆盖）——TokenStore leaseDuration=30 静态锚
    //     + BaiduPanSingleFlightRegression T-4 引用先例（31s 残留租约接管）
    //     AC-3（机制已在库，本任务零改动）
    // ─────────────────────────────────────────────────────────────
    let tokenStorePath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/WALCrashRecoveryRegression.swift",
        with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanTokenStore.swift")
    let singleFlightPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/WALCrashRecoveryRegression.swift",
        with: "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanSingleFlightRegression.swift")
    guard let tokenSource = try? String(contentsOfFile: tokenStorePath, encoding: .utf8) else { throw WALCrashRecoveryFailure(description: "DEF-154: 源码不可读 \(tokenStorePath)") }  // DEF-154
    try expect(tokenSource.contains("leaseDuration: TimeInterval = 30"),
        "T-CR-11a: TokenStore leaseDuration=30 静态锚（AC-3 机制已在库，本任务零改动）")
    guard let sfSource = try? String(contentsOfFile: singleFlightPath, encoding: .utf8) else { throw WALCrashRecoveryFailure(description: "DEF-154: 源码不可读 \(singleFlightPath)") }  // DEF-154
    try expect(sfSource.contains("31") || sfSource.contains("T-4"),
        "T-CR-11b: BaiduPanSingleFlightRegression 引用 31s/T-4 先例（stale 租约接管已覆盖）")

    // ─────────────────────────────────────────────────────────────
    // T-CR-12：双轨门控静态——Scheduling useSyncV2Scheduling 分流行存在（flag=false 默认=恢复不可达）
    //     AD-34 R-2 兼容
    // ─────────────────────────────────────────────────────────────
    let schedulingPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/WALCrashRecoveryRegression.swift",
        with: "Sources/CloudDriveSync/SyncService+Scheduling.swift")
    guard let schedSource = try? String(contentsOfFile: schedulingPath, encoding: .utf8) else { throw WALCrashRecoveryFailure(description: "DEF-154: 源码不可读 \(schedulingPath)") }  // DEF-154
    try expect(schedSource.contains("useSyncV2Scheduling"),
        "T-CR-12: Scheduling 双轨门控分流行存在（flag=false 默认→恢复不可达=现网零变更）")

    // ─────────────────────────────────────────────────────────────
    // T-CR-13：全字节内容证明成功后，本地 metadata 提交点异常不得 blind reset 重发。
    // receipt 持久保留，后续恢复仍零 PUT；故障清除后由同一 receipt 原子补交。
    // ─────────────────────────────────────────────────────────────
    let item13 = try seedSendingRow(vault: vaultMain, tag: "t13-local-fault")
    let queueT13 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultMain, legacyQueue: service.queue)
    stub.proofResults["/t13-local-fault.txt"] = (bytes: payloadBytes, etag: "\"proof-t13-confirmed\"")
    let uploadsBeforeT13 = stub.uploadCallCount
    service.journalFaultInjector = { point in
        if point == .completionMetadataWritten {
            throw WALCrashRecoveryFailure(description: "T-CR-13 injected local metadata commit fault")
        }
    }
    try await service.recoverAbandonedWALWithRemoteVerification(walQueue: queueT13)
    let receiptId13 = "completion:\(item13.operationId)"
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(item13.operationId)';") == "sending"
        && service.queue.hasCommitEntry(id: receiptId13),
        "T-CR-13a: 内容证明后的本地异常保留 sending 与持久 completion receipt")
    try expect(try scalarInt64(handle,
        "SELECT is_dirty FROM item_generations WHERE generation_id='\(item13.generation)';") == 1
        && scalarText(handle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultMain)' AND object_id='\(item13.objectId)';") == "localCommitted",
        "T-CR-13b: 本地异常不得提前确认 WAL/generation/sync_items 远端成功")
    try expect(stub.uploadCallCount == uploadsBeforeT13
        && queueT13.claimWAL(operationId: item13.operationId) == nil
        && service.queue.hasCommitEntry(id: receiptId13),
        "T-CR-13c: 内容证明后的异常现场不能重新领取或发起 PUT，receipt 持续可查")
    service.journalFaultInjector = nil
    try service.withJournalCommit {}
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(item13.operationId)';") == "succeeded"
        && !service.queue.hasCommitEntry(id: receiptId13)
        && stub.uploadCallCount == uploadsBeforeT13,
        "T-CR-13d: 故障清除后 receipt 重放精确补交成功并退役，全程零重复 PUT")

    print("✅ WAL crash recovery regressions: \(checks) checks passed")
}

// MARK: - SQLite 查询辅助（文件级 private，对齐 NetworkRecoveryWALRegression 范式）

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

/// 测试专用：直接覆盖某行的 operation_type（T-CR-4/T-CR-8 模拟非 upload 类悬空行）。
private func setOperationType(_ handle: OpaquePointer, operationId: String, type: String) throws {
    let stmt = try SQLiteStatement(db: handle,
        sql: "UPDATE sync_operations_wal SET operation_type = ? WHERE operation_id = ?;")
    stmt.bindText(type, at: 1)
    stmt.bindText(operationId, at: 2)
    guard stmt.step() == SQLITE_DONE else {
        throw WALCrashRecoveryFailure(description: "setOperationType: SQLite step not DONE for \(operationId)")
    }
}
