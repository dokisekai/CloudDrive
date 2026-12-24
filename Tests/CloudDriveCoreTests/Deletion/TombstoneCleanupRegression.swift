//
//  TombstoneCleanupRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.5.2「墓碑最小集物理清理+远端回收站提示」回归（AD-89 六裁决 / O-07 删除语义简化令）。
//    T-1   过期判定①：confirmed+retention_until<=now（零窗口=确认即过期）→墓碑+sync_items 'deleted' 行物理清理
//    T-2   过期判定②：unconfirmed（remote_confirmed=0）墓碑保留+sync_items 行保留
//    T-3   过期判定③：零墓碑幂等空转（连跑两次无行变化无抛错）
//    T-4   级联删除：item_generations/sync_operations_wal/cache_leases FK 级联清空；sync_change_log 无 FK 保留
//    T-5   payload 归零：modify→delete 对象旧 generation sha 引用计数归零→物理 payload 删除
//    T-6   WHERE 互斥：cancelled WAL 行（非删除对象）零触碰（D.6.1.3 领土）；pendingDelete 未确认行零触碰
//    T-7   调用点清零：6 生产调用点+DeleteRecovery helper+3 VFS 方法静态零命中；CloudDriveRecovery store dormant 保留
//    T-8   套件置换：回归清单单次注册恰 1 处+旧套件注册/文件零命中（基线 Δ 三相等式由 impl-notes 簿记）
//    T-9   CustomAction 验证：零恢复动作 grep（AD-89 R-f 验证性验收）+8 动作清单固定
//    T-10  并发：并发 archive+confirm 翻转幂等无竞态终态一致
//    T-11  断网：storageClient=nil 时 archive 照常执行（无网络依赖，纯 DB+本地文件）
//    T-12  启动序列次序：WALExecution 接线=reconcile 对账先于 archive 清理（runtime 滞留保留+static 行序锚）
//    T-13  G-4 legacy 镜像消费：archive 清除 sync_metadata `.pendingDelete` 镜像行（文件 altId/目录前缀级联/双保护断言）
//

import Foundation
import SQLite3
import CryptoKit
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
@testable import CloudDriveSync
import CloudDriveStorage

private struct TombstoneCleanupFailure: Error, CustomStringConvertible {
    let description: String
}

// MARK: - scalar 助手（与 DeleteTombstoneWALRegression 同范式，fileprivate 供本套件复用）

private func tcScalarInt64(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return 0 }
    return stmt.columnInt64(at: 0)
}
private func tcScalarText(_ handle: OpaquePointer, _ sql: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return "" }
    return stmt.columnText(at: 0)
}

// MARK: - stub StorageClient（可编程 exists，仅供 T-12 reconcile 探测）

private final class TombstoneCleanupStubStorage: StorageClient, @unchecked Sendable {
    var existsResults: [String: Bool] = [:]
    func exists(path: String) async throws -> Bool { existsResults[path] ?? false }
    func listDirectory(path: String) async throws -> [StorageResource] { [] }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {}
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {}
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func copy(from sourcePath: String, to destinationPath: String) async throws {}
}

/// Fixture only: simulate a separate durable delete completion while leaving
/// tombstone confirmation/archiving as the independently tested action.
func retireSyntheticDeleteIntent(_ service: SyncService, objectId: String) throws {
    guard let database = service.syncDatabase, let vault = service.vaultId else {
        throw NSError(domain: "SyntheticDeleteFixture", code: 1)
    }
    let statement = try SQLiteStatement(db: database.getHandle(), sql: "UPDATE sync_operations_wal SET phase = 'succeeded' WHERE vault_id = ? AND object_id = ? AND operation_type = 'delete' AND phase = 'committed';")
    statement.bindText(vault, at: 1)
    statement.bindText(objectId, at: 2)
    guard statement.step() == SQLITE_DONE, SQLiteConnection.changesCount(on: try database.getHandle()) == 1 else {
        throw NSError(domain: "SyntheticDeleteFixture", code: 2)
    }
}

/// REQ001-D.5.2 墓碑最小集物理清理回归入口（由 main.swift 两处注册块调用）。
public func runTombstoneCleanupRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw TombstoneCleanupFailure(description: description) }
        checks += 1
        print("  [TombstoneCleanup] PASSED: \(description)")
    }

    print("\n========================================")
    print("  Running Tombstone Cleanup Regressions (REQ001-D.5.2)")
    print("========================================")

    // ── 夹具：临时根目录 + 每用例独立 vaultId 键空间隔离（#60）+defer 清理三件套 ──
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-d52-tombstone-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    func makeService(vault: String) throws -> SyncService {
        let queue = OfflineSyncQueue(queueURL: root.appendingPathComponent("legacy-\(vault).db"))
        let stub = NetworkRecoveryStubNetwork()
        return SyncService(vaultId: vault, queue: queue, networkMonitor: stub,
                           automaticallyProcessesQueue: false, notifiesFileProvider: false)
    }

    func seedDeletedConfirmed(vault: String, obj: String, name: String, remotePath: String) throws -> SyncService {
        let svc = try makeService(vault: vault)
        let committer = SyncGenerationCommitter(syncDatabase: svc.syncDatabase!, vaultId: vault)
        _ = try committer.commitDelete(objectId: obj, parentId: nil, name: name,
                                       isDirectory: false, remotePath: remotePath,
                                       expectedBaseETag: "\"e-\(name)\"")
        try svc.confirmTombstoneRemoteDeleted(objectId: obj)
        try retireSyntheticDeleteIntent(svc, objectId: obj)
        return svc
    }

    // ─────────────────────────────────────────────────────────────
    // T-1：过期判定①——confirmed+retention_until<=now（零窗口=确认即过期）物理清理
    // ─────────────────────────────────────────────────────────────
    let vault1 = "vault-d52-t1-\(UUID().uuidString)"
    let dir1 = CloudDrivePaths.vaultDirectory(for: vault1)
    defer { try? FileManager.default.removeItem(at: dir1) }
    let obj1 = "obj-t1-\(UUID().uuidString)"
    let svc1 = try seedDeletedConfirmed(vault: vault1, obj: obj1, name: "t1.txt", remotePath: "/t1.txt")
    let handle1 = try svc1.syncDatabase!.getHandle()
    try expect(try tcScalarInt64(handle1,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault1)' AND object_id='\(obj1)' AND remote_confirmed=1;") == 1,
        "T-1 pre-a: 墓碑已确认（remote_confirmed=1，retention_until=deleted_at 零窗口）")
    try expect(try tcScalarText(handle1,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(obj1)';") == "deleted",
        "T-1 pre-b: sync_items 已置 'deleted'（confirmTombstoneRemoteDeleted 翻转）")
    svc1.archiveConfirmedTombstones()
    try expect(try tcScalarInt64(handle1,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault1)';") == 0,
        "T-1: confirmed+零窗口过期墓碑物理清理（确认即过期，AD-89 R-a① 禁宽限期）")
    try expect(try tcScalarInt64(handle1,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(obj1)';") == 0,
        "T-1b: sync_items 'deleted' 行物理删除（墓碑最小集闭环）")

    // ─────────────────────────────────────────────────────────────
    // T-2：过期判定②——unconfirmed 墓碑保留
    // ─────────────────────────────────────────────────────────────
    let vault2 = "vault-d52-t2-\(UUID().uuidString)"
    let dir2 = CloudDrivePaths.vaultDirectory(for: vault2)
    defer { try? FileManager.default.removeItem(at: dir2) }
    let obj2 = "obj-t2-\(UUID().uuidString)"
    let svc2 = try makeService(vault: vault2)
    let committer2 = SyncGenerationCommitter(syncDatabase: svc2.syncDatabase!, vaultId: vault2)
    _ = try committer2.commitDelete(objectId: obj2, parentId: nil, name: "t2.txt",
                                    isDirectory: false, remotePath: "/t2.txt",
                                    expectedBaseETag: "\"e2\"")
    let handle2 = try svc2.syncDatabase!.getHandle()
    try expect(try tcScalarInt64(handle2,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault2)' AND object_id='\(obj2)' AND remote_confirmed=0;") == 1,
        "T-2 pre: 未确认墓碑存在（remote_confirmed=0，防复活最小集）")
    svc2.archiveConfirmedTombstones()
    try expect(try tcScalarInt64(handle2,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault2)' AND object_id='\(obj2)';") == 1,
        "T-2: unconfirmed 墓碑保留（远端未删=防复活源仍在，绝不清理）")
    try expect(try tcScalarText(handle2,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vault2)' AND object_id='\(obj2)';") == "pendingDelete",
        "T-2b: sync_items 'pendingDelete' 行保留（未确认不进入物理清理）")

    // ─────────────────────────────────────────────────────────────
    // T-3：过期判定③——零墓碑幂等空转
    // ─────────────────────────────────────────────────────────────
    let vault3 = "vault-d52-t3-\(UUID().uuidString)"
    let dir3 = CloudDrivePaths.vaultDirectory(for: vault3)
    defer { try? FileManager.default.removeItem(at: dir3) }
    let svc3 = try makeService(vault: vault3)
    let handle3 = try svc3.syncDatabase!.getHandle()
    svc3.archiveConfirmedTombstones()
    svc3.archiveConfirmedTombstones()
    try expect(try tcScalarInt64(handle3,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault3)';") == 0,
        "T-3: 零墓碑连跑两次 archive 幂等空转（无行变化无抛错穿透）")

    // ─────────────────────────────────────────────────────────────
    // T-4：级联删除——generations/WAL/leases FK 级联清空；change_log 无 FK 保留
    // ─────────────────────────────────────────────────────────────
    let vault4 = "vault-d52-t4-\(UUID().uuidString)"
    let dir4 = CloudDrivePaths.vaultDirectory(for: vault4)
    defer { try? FileManager.default.removeItem(at: dir4) }
    let obj4 = "obj-t4-\(UUID().uuidString)"
    let svc4 = try makeService(vault: vault4)
    let committer4 = SyncGenerationCommitter(syncDatabase: svc4.syncDatabase!, vaultId: vault4)
    let payload4 = root.appendingPathComponent("t4-payload.bin")
    try Data("REQ001-D.5.2 T-4 cascade payload".utf8).write(to: payload4)
    _ = try committer4.commitGeneration(payloadURL: payload4, objectId: obj4, parentId: nil,
                                        name: "t4.txt", isDirectory: false, remotePath: "/t4.txt",
                                        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let handle4 = try svc4.syncDatabase!.getHandle()
    // cache_leases 手工 INSERT 一行（FK ON DELETE CASCADE → sync_items 验证锚）
    let leaseStmt = try SQLiteStatement(db: handle4, sql: """
        INSERT INTO cache_leases(lease_id, vault_id, object_id, holder_component, lease_type, acquired_at, expires_at)
        VALUES (?,?,?,?,?,?,?);
        """)
    leaseStmt.bindText("lease-t4-\(UUID().uuidString)", at: 1)
    leaseStmt.bindText(vault4, at: 2)
    leaseStmt.bindText(obj4, at: 3)
    leaseStmt.bindText("FileProvider", at: 4)
    leaseStmt.bindText("read", at: 5)
    leaseStmt.bindDouble(Date().timeIntervalSince1970, at: 6)
    leaseStmt.bindDouble(Date().timeIntervalSince1970 + 3600, at: 7)
    try expect(leaseStmt.step() == SQLITE_DONE, "T-4 setup: cache_leases 行插入成功（FK 级联验证锚）")
    _ = try committer4.commitDelete(objectId: obj4, parentId: nil, name: "t4.txt",
                                    isDirectory: false, remotePath: "/t4.txt",
                                    expectedBaseETag: "\"e4\"")
    try svc4.confirmTombstoneRemoteDeleted(objectId: obj4)
    try retireSyntheticDeleteIntent(svc4, objectId: obj4)
    let changeLogPre = try tcScalarInt64(handle4,
        "SELECT COUNT(*) FROM sync_change_log WHERE vault_id='\(vault4)' AND object_id='\(obj4)';")
    try expect(changeLogPre >= 2,
        "T-4 pre: change_log 行 ≥2（added+deleted 已登记，无 FK 保留验证锚）")
    svc4.archiveConfirmedTombstones()
    try expect(try tcScalarInt64(handle4,
        "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vault4)' AND object_id='\(obj4)';") == 0,
        "T-4a: item_generations FK ON DELETE CASCADE 级联清空")
    try expect(try tcScalarInt64(handle4,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault4)' AND object_id='\(obj4)';") == 0,
        "T-4b: sync_operations_wal FK 级联清空（含 cancelled/failed/committed delete 行）")
    try expect(try tcScalarInt64(handle4,
        "SELECT COUNT(*) FROM cache_leases WHERE vault_id='\(vault4)' AND object_id='\(obj4)';") == 0,
        "T-4c: cache_leases FK 级联清空")
    try expect(try tcScalarInt64(handle4,
        "SELECT COUNT(*) FROM sync_change_log WHERE vault_id='\(vault4)' AND object_id='\(obj4)';") == changeLogPre,
        "T-4d: sync_change_log 无 FK 保留（枚举回放历史不归档删除）")

    // ─────────────────────────────────────────────────────────────
    // T-5：payload 归零——modify→delete 对象旧 generation sha 引用计数归零物理删除
    // ─────────────────────────────────────────────────────────────
    let vault5 = "vault-d52-t5-\(UUID().uuidString)"
    let dir5 = CloudDrivePaths.vaultDirectory(for: vault5)
    defer { try? FileManager.default.removeItem(at: dir5) }
    let obj5 = "obj-t5-\(UUID().uuidString)"
    let svc5 = try makeService(vault: vault5)
    let committer5 = SyncGenerationCommitter(syncDatabase: svc5.syncDatabase!, vaultId: vault5)
    let content5 = Data("REQ001-D.5.2 T-5 payload zero-ref content".utf8)
    let payload5 = root.appendingPathComponent("t5-payload.bin")
    try content5.write(to: payload5)
    _ = try committer5.commitGeneration(payloadURL: payload5, objectId: obj5, parentId: nil,
                                        name: "t5.txt", isDirectory: false, remotePath: "/t5.txt",
                                        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let sha5 = SHA256.hash(data: content5).map { String(format: "%02x", $0) }.joined()
    let shaPath5 = SyncGenerationCommitter.payloadPath(forSha: sha5, vaultId: vault5)
    try expect(FileManager.default.fileExists(atPath: shaPath5),
        "T-5 pre: content-addressed payload 物理存在（commitGeneration 搬移）")
    _ = try committer5.commitDelete(objectId: obj5, parentId: nil, name: "t5.txt",
                                    isDirectory: false, remotePath: "/t5.txt",
                                    expectedBaseETag: "\"e5\"")
    try svc5.confirmTombstoneRemoteDeleted(objectId: obj5)
    try retireSyntheticDeleteIntent(svc5, objectId: obj5)
    svc5.archiveConfirmedTombstones()
    try expect(try committer5.payloadReferenceCount(sha: sha5, vaultId: vault5) == 0,
        "T-5: generation 级联删除后 sha 引用计数归零（payloadReferenceCount==0）")
    try expect(!FileManager.default.fileExists(atPath: shaPath5),
        "T-5b: payload 引用计数归零→物理文件删除（deletePayloadIfUnreferenced AD-83 R-2 通道，AD-89 R-d）")

    // ─────────────────────────────────────────────────────────────
    // T-6：WHERE 互斥——cancelled WAL 行（非删除对象）零触碰；pendingDelete 未确认行零触碰
    // ─────────────────────────────────────────────────────────────
    let vault6 = "vault-d52-t6-\(UUID().uuidString)"
    let dir6 = CloudDrivePaths.vaultDirectory(for: vault6)
    defer { try? FileManager.default.removeItem(at: dir6) }
    let obj6A = "obj-t6a-\(UUID().uuidString)"   // cancelled WAL 对象（非删除）
    let obj6B = "obj-t6b-\(UUID().uuidString)"   // archive 目标（confirmed+deleted）
    let svc6 = try makeService(vault: vault6)
    let committer6 = SyncGenerationCommitter(syncDatabase: svc6.syncDatabase!, vaultId: vault6)
    let payload6 = root.appendingPathComponent("t6-payload.bin")
    try Data("REQ001-D.5.2 T-6 mutual exclusion".utf8).write(to: payload6)
    let r6A = try committer6.commitGeneration(payloadURL: payload6, objectId: obj6A, parentId: nil,
                                              name: "t6a.txt", isDirectory: false, remotePath: "/t6a.txt",
                                              operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let handle6 = try svc6.syncDatabase!.getHandle()
    // 模拟 D-09 cancelled 终态（D.6.1.2 领土形态，本套件只造行不实现语义）
    let cancelStmt = try SQLiteStatement(db: handle6, sql: """
        UPDATE sync_operations_wal SET phase = 'cancelled'
        WHERE operation_id = ? AND vault_id = ?;
        """)
    cancelStmt.bindText(r6A.operationId, at: 1)
    cancelStmt.bindText(vault6, at: 2)
    try expect(cancelStmt.step() == SQLITE_DONE, "T-6 setup: cancelled WAL 行造形成功")
    // obj6B：confirmed+deleted（archive 目标）
    _ = try committer6.commitDelete(objectId: obj6B, parentId: nil, name: "t6b.txt",
                                    isDirectory: false, remotePath: "/t6b.txt",
                                    expectedBaseETag: "\"e6b\"")
    try svc6.confirmTombstoneRemoteDeleted(objectId: obj6B)
    try retireSyntheticDeleteIntent(svc6, objectId: obj6B)
    svc6.archiveConfirmedTombstones()
    try expect(try tcScalarInt64(handle6,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault6)' AND object_id='\(obj6B)';") == 0,
        "T-6 pre: archive 目标 obj6B 已清理（对照组生效）")
    try expect(try tcScalarText(handle6,
        "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault6)' AND operation_id='\(r6A.operationId)';") == "cancelled",
        "T-6a: cancelled WAL 行零触碰（WHERE 互斥=D.6.1.3 领土，AD-89 R-e）")
    try expect(try tcScalarInt64(handle6,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault6)' AND object_id='\(obj6A)';") == 1,
        "T-6b: 非删除对象 sync_items 行零触碰（guard sync_status='deleted' 谓词生效）")
    try expect(try tcScalarInt64(handle6,
        "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vault6)' AND object_id='\(obj6A)';") == 1,
        "T-6c: 非删除对象 generation 行零触碰（sha 引用计数保护 content-addressed 共享）")

    // ─────────────────────────────────────────────────────────────
    // T-7：调用点清零——6 生产调用点+helper+3 VFS 方法静态零命中；store dormant 保留
    // ─────────────────────────────────────────────────────────────
    let fpFiles = [
        "Sources/CloudDriveFileProvider/Operations/FileProviderExtension+DeleteItem.swift",
        "Sources/CloudDriveFileProvider/Operations/FileProviderExtension+ReparentItem.swift",
        "Sources/CloudDriveFileProvider/Operations/FileProviderExtension+ModifyItem.swift",
        "Sources/CloudDriveFileProvider/Validation/FileProviderExtension+Validation.swift",
    ]
    for fpFile in fpFiles {
        let src = try String(contentsOfFile: fpFile, encoding: .utf8)
        try expect(!src.contains("DeletedPayloadBackupStore") && !src.contains("preserveLocalEditBeforeDeletion"),
            "T-7a: \(URL(fileURLWithPath: fpFile).lastPathComponent) 恢复通道零引用（AD-89 R-b① 调用点删除正确性）")
    }
    try expect(!FileManager.default.fileExists(atPath: "Sources/CloudDriveFileProvider/Operations/FileProviderExtension+DeleteRecovery.swift"),
        "T-7b: DeleteRecovery helper 文件已删除（preserveLocalEditBeforeDeletion 定义点移除）")
    try expect(!FileManager.default.fileExists(atPath: "Sources/CloudDriveCore/VFS/Lifecycle/VirtualFileSystem+DeletedPayloadRecovery.swift"),
        "T-7c: VFS 三死 API 方法文件已删除（list/export/cleanupExported）")
    var offenders: [String] = []
    let srcEnumerator = FileManager.default.enumerator(atPath: "Sources")
    while let rel = srcEnumerator?.nextObject() as? String {
        guard rel.hasSuffix(".swift"), !rel.hasPrefix("CloudDriveRecovery/") else { continue }
        guard let content = try? String(contentsOfFile: "Sources/" + rel, encoding: .utf8) else { throw TombstoneCleanupFailure(description: "DEF-154: 源码不可读 Sources/\(rel)") }  // DEF-154
        if content.contains("DeletedPayloadBackupStore") || content.contains("preserveLocalEditBeforeDeletion")
            || content.contains("listDeletedPayloadBackups") || content.contains("exportDeletedPayloadBackup")
            || content.contains("cleanupExportedDeletedPayloadBackups") { offenders.append(rel) }
    }
    try expect(offenders.isEmpty,
        "T-7d: Sources 全量（除 CloudDriveRecovery dormant 模块）恢复通道零命中 offenders=\(offenders)")
    try expect(FileManager.default.fileExists(atPath: "Sources/CloudDriveRecovery/DeletedPayloadBackupStore.swift"),
        "T-7e: CloudDriveRecovery store dormant 保留零改动（AD-89 R-b① store 去留裁决，Package.swift 不动）")

    // ─────────────────────────────────────────────────────────────
    // T-8：套件置换——回归清单单次注册恰 1 处+旧套件注册/文件零命中
    // ─────────────────────────────────────────────────────────────
    let mainSrc = try String(contentsOfFile: "Tests/CloudDriveCoreTests/Runner/RegressionCatalog.swift", encoding: .utf8)
    try expect(mainSrc.components(separatedBy: "try await runTombstoneCleanupRegressionTests()").count - 1 == 1,
        "T-8a: 回归清单单次注册恰 1 处（runTombstoneCleanupRegressionTests 置换旧注册位）")
    try expect(!mainSrc.contains("runDeletedPayloadRecoveryRegressionTests"),
        "T-8b: 旧套件注册零命中（DeletedPayloadRecovery 套件注册行已删除）")
    try expect(!FileManager.default.fileExists(atPath: "Tests/CloudDriveCoreTests/DeletedPayloadRecoveryRegression.swift"),
        "T-8c: 旧套件文件已删除（基线 Δ=−0 PASSED+N_new，三相等式 impl-notes 簿记）")

    // ─────────────────────────────────────────────────────────────
    // T-9：CustomAction 验证——零恢复动作+8 动作清单固定（AD-89 R-f 验证性验收）
    // ─────────────────────────────────────────────────────────────
    let caSrc = try String(contentsOfFile: "Sources/CloudDriveFileProvider/Operations/FileProviderExtension+CustomAction.swift", encoding: .utf8)
    // 精确谓词=DeletedPayload 域零命中（动作标识/API/store）；restoredItem 系 resumeSync（D.6.3）既有领土变量，不计恢复通道。
    try expect(!caSrc.contains("DeletedPayload") && !caSrc.contains("action.restore") && !caSrc.contains("action.recover")
        && !caSrc.contains("listDeletedPayloadBackups") && !caSrc.contains("exportDeletedPayloadBackup"),
        "T-9a: CustomAction 零 DeletedPayload 恢复动作（AD-89 R-f 验证性验收；restoredItem=resumeSync 既有领土不计）")
    let actionNames = caSrc.components(separatedBy: "NSFileProviderExtensionActionIdentifier(\"net.aabg.CloudDrive.action.").dropFirst().compactMap { $0.split(separator: "\"").first.map(String.init) }
    try expect(actionNames.count == 9 && Set(actionNames) == Set(["secureEvict", "sanitizeVault", "syncNow", "excludeFromSync", "resumeSync", "pin", "unpin", "openForDeletion", "permanentDelete"]),
        "T-9b: CustomAction 九个精确动作，包含显式确认删除，不恢复已删除 payload")

    // ─────────────────────────────────────────────────────────────
    // T-10：并发——并发 archive+confirm 翻转幂等无竞态终态一致
    // ─────────────────────────────────────────────────────────────
    let vault10 = "vault-d52-t10-\(UUID().uuidString)"
    let dir10 = CloudDrivePaths.vaultDirectory(for: vault10)
    defer { try? FileManager.default.removeItem(at: dir10) }
    let svc10 = try makeService(vault: vault10)
    let committer10 = SyncGenerationCommitter(syncDatabase: svc10.syncDatabase!, vaultId: vault10)
    var objs10: [String] = []
    for idx in 0..<4 {
        let obj = "obj-t10-\(idx)-\(UUID().uuidString)"
        objs10.append(obj)
        _ = try committer10.commitDelete(objectId: obj, parentId: nil, name: "t10-\(idx).txt",
                                         isDirectory: false, remotePath: "/t10-\(idx).txt",
                                         expectedBaseETag: "\"e10-\(idx)\"")
        try svc10.confirmTombstoneRemoteDeleted(objectId: obj)
        try retireSyntheticDeleteIntent(svc10, objectId: obj)
    }
    await withTaskGroup(of: Void.self) { group in
        for _ in 0..<3 {
            group.addTask { svc10.archiveConfirmedTombstones() }
        }
        for obj in objs10 {
            group.addTask { try? svc10.confirmTombstoneRemoteDeleted(objectId: obj) }
        }
    }
    // 并发后顺序兜底一次（并发 BUSY 吸收后终态收敛确定性）
    svc10.archiveConfirmedTombstones()
    let handle10 = try svc10.syncDatabase!.getHandle()
    try expect(try tcScalarInt64(handle10,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault10)';") == 0,
        "T-10a: 并发 archive+confirm 翻转后墓碑全清理（幂等无重复删除无竞态）")
    try expect(try tcScalarInt64(handle10,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault10)';") == 0,
        "T-10b: 并发终态一致（sync_items 全物理清理）")

    // ─────────────────────────────────────────────────────────────
    // T-11：断网——storageClient=nil 时 archive 照常执行（无网络依赖）
    // ─────────────────────────────────────────────────────────────
    let vault11 = "vault-d52-t11-\(UUID().uuidString)"
    let dir11 = CloudDrivePaths.vaultDirectory(for: vault11)
    defer { try? FileManager.default.removeItem(at: dir11) }
    let obj11 = "obj-t11-\(UUID().uuidString)"
    let svc11 = try seedDeletedConfirmed(vault: vault11, obj: obj11, name: "t11.txt", remotePath: "/t11.txt")
    // storageClient=nil（断网/无探测能力）：archive 纯 DB+本地文件，无网络依赖
    try expect(svc11.getStorageClient() == nil, "T-11 pre: storageClient=nil（断网形态）")
    svc11.archiveConfirmedTombstones()
    let handle11 = try svc11.syncDatabase!.getHandle()
    try expect(try tcScalarInt64(handle11,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault11)';") == 0,
        "T-11: 断网（storageClient=nil）archive 照常清理（无网络依赖，纯 DB+本地文件）")
    try expect(try tcScalarInt64(handle11,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault11)';") == 0,
        "T-11b: 断网 archive 后 sync_items 'deleted' 行同步物理清理")

    // ─────────────────────────────────────────────────────────────
    // T-12：启动序列次序——WALExecution 接线=reconcile 对账先于 archive 清理
    //     （runtime：滞留行保守保留+过期行清理；static：WALExecution 行序锚）
    // ─────────────────────────────────────────────────────────────
    let vault12 = "vault-d52-t12-\(UUID().uuidString)"
    let dir12 = CloudDrivePaths.vaultDirectory(for: vault12)
    defer { try? FileManager.default.removeItem(at: dir12) }
    let obj12A = "obj-t12a-\(UUID().uuidString)"  // 滞留墓碑（remote_confirmed=0，远端仍存在→保守保留）
    let obj12B = "obj-t12b-\(UUID().uuidString)"  // 过期 confirmed（archive 目标）
    let svc12 = try makeService(vault: vault12)
    let committer12 = SyncGenerationCommitter(syncDatabase: svc12.syncDatabase!, vaultId: vault12)
    _ = try committer12.commitDelete(objectId: obj12A, parentId: nil, name: "t12a.txt",
                                     isDirectory: false, remotePath: "/t12a.txt",
                                     expectedBaseETag: "\"e12a\"")
    _ = try committer12.commitDelete(objectId: obj12B, parentId: nil, name: "t12b.txt",
                                     isDirectory: false, remotePath: "/t12b.txt",
                                     expectedBaseETag: "\"e12b\"")
    try svc12.confirmTombstoneRemoteDeleted(objectId: obj12B)
    try retireSyntheticDeleteIntent(svc12, objectId: obj12B)
    try retireSyntheticDeleteIntent(svc12, objectId: obj12A) // independent orphan-tombstone probe
    let stub12 = TombstoneCleanupStubStorage()
    stub12.existsResults["/t12a.txt"] = true   // 远端仍存在→探测保守跳过不翻转
    svc12.configure(storageClient: stub12)
    await svc12.reconcileStaleTombstones()
    let handle12 = try svc12.syncDatabase!.getHandle()
    try expect(try tcScalarInt64(handle12,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault12)' AND object_id='\(obj12A)' AND remote_confirmed=0;") == 1,
        "T-12a: 启动序列次序——探测循环先行：远端仍存在的滞留墓碑保守保留（不翻转不误清）")
    try expect(try tcScalarInt64(handle12,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault12)' AND object_id='\(obj12B)';") == 1,
        "T-12b pre: reconcile 不消费过期 confirmed 墓碑（WHERE remote_confirmed=0 谓词隔离，互不干扰）")
    svc12.archiveConfirmedTombstones()
    try expect(try tcScalarInt64(handle12,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault12)' AND object_id='\(obj12B)';") == 0,
        "T-12c: archive 清理过期 confirmed 墓碑（对账→清理次序保持，滞留行不受影响）")
    try expect(try tcScalarText(handle12,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vault12)' AND object_id='\(obj12A)';") == "pendingDelete",
        "T-12d: 滞留对象 sync_items 'pendingDelete' 不动（未确认不清理，序列安全）")
    let execSrc12 = try String(contentsOfFile: "Sources/CloudDriveSync/SyncService+WALExecution.swift", encoding: .utf8)
    let reconcileRange = execSrc12.range(of: "await reconcileStaleTombstones()")
    let archiveRange = execSrc12.range(of: "archiveConfirmedTombstones()")
    try expect(reconcileRange != nil && archiveRange != nil
        && execSrc12.distance(from: execSrc12.startIndex, to: reconcileRange!.lowerBound)
            < execSrc12.distance(from: execSrc12.startIndex, to: archiveRange!.lowerBound),
        "T-12e static: WALExecution 含 archiveConfirmedTombstones() 单行接线且位于 reconcileStaleTombstones 之后（启动序列次序锚）")

    // ─────────────────────────────────────────────────────────────
    // T-13：G-4 legacy 镜像消费——archive 物理清理同步清除 sync_metadata `.pendingDelete` 镜像行
    //     （返工闭环：分析 §2.6 / D.5.1-batch2-review L23 钉死消费点；gate.md G-4 一票否决项）
    // ─────────────────────────────────────────────────────────────
    let vault13 = "vault-d52-t13-\(UUID().uuidString)"
    let dir13 = CloudDrivePaths.vaultDirectory(for: vault13)
    defer { try? FileManager.default.removeItem(at: dir13) }
    let obj13F = "obj-t13f-\(UUID().uuidString)"   // 文件对象（archive 目标，confirmed+deleted）
    let obj13D = "obj-t13d-\(UUID().uuidString)"   // 目录对象（archive 目标，is_directory=true，parent_id 递归级联）
    let obj13P = "obj-t13p-\(UUID().uuidString)"   // 保护对象①（remote_confirmed=0 未确认滞留）
    let obj13R = "obj-t13r-\(UUID().uuidString)"   // 保护对象②（confirmed 但 retention_until>now 未来窗口）
    let svc13 = try makeService(vault: vault13)
    let committer13 = SyncGenerationCommitter(syncDatabase: svc13.syncDatabase!, vaultId: vault13)
    // 文件对象：confirmed+deleted
    _ = try committer13.commitDelete(objectId: obj13F, parentId: nil, name: "t13f.txt",
                                     isDirectory: false, remotePath: "/t13f.txt",
                                     expectedBaseETag: "\"e13f\"")
    try svc13.confirmTombstoneRemoteDeleted(objectId: obj13F)
    try retireSyntheticDeleteIntent(svc13, objectId: obj13F)
    // 目录对象：confirmed+deleted（is_directory=1 落 sync_items 行）
    _ = try committer13.commitDelete(objectId: obj13D, parentId: nil, name: "t13dir",
                                     isDirectory: true, remotePath: "/t13dir",
                                     expectedBaseETag: "\"e13d\"")
    try svc13.confirmTombstoneRemoteDeleted(objectId: obj13D)
    try retireSyntheticDeleteIntent(svc13, objectId: obj13D)
    // 保护对象①：commitDelete 不 confirm（remote_confirmed=0 滞留墓碑）
    _ = try committer13.commitDelete(objectId: obj13P, parentId: nil, name: "t13p.txt",
                                     isDirectory: false, remotePath: "/t13p.txt",
                                     expectedBaseETag: "\"e13p\"")
    // 保护对象②：confirmed 但 retention_until 未来窗口（archive 谓词 retention_until<=now 不命中）
    _ = try committer13.commitDelete(objectId: obj13R, parentId: nil, name: "t13r.txt",
                                     isDirectory: false, remotePath: "/t13r.txt",
                                     expectedBaseETag: "\"e13r\"")
    try svc13.confirmTombstoneRemoteDeleted(objectId: obj13R)
    try retireSyntheticDeleteIntent(svc13, objectId: obj13R)
    let handle13 = try svc13.syncDatabase!.getHandle()
    let retentionStmt13 = try SQLiteStatement(db: handle13, sql: """
        UPDATE sync_tombstones SET retention_until = ?
        WHERE vault_id = ? AND object_id = ? AND remote_confirmed = 1;
        """)
    retentionStmt13.bindDouble(Date().timeIntervalSince1970 + 3600, at: 1)
    retentionStmt13.bindText(vault13, at: 2)
    retentionStmt13.bindText(obj13R, at: 3)
    try expect(retentionStmt13.step() == SQLITE_DONE,
        "T-13 setup: obj13R retention_until 未来窗口造形成功（零窗口谓词保护分支验证锚）")
    // 预置 legacy 镜像 `.pendingDelete` 行（键=object_id，与 WALExecution L193 `mutateMetadata(fileId: item.objectId)` 置位同键）
    try svc13.metadataStore.updateMetadataPersistent(FileMetadata(fileId: obj13F, name: "t13f.txt", parentId: "", isDirectory: false, syncStatus: .pendingDelete))
    try svc13.metadataStore.updateMetadataPersistent(FileMetadata(fileId: obj13D, name: "t13dir", parentId: "", isDirectory: true, syncStatus: .pendingDelete))
    try svc13.metadataStore.updateMetadataPersistent(FileMetadata(fileId: "\(obj13D)/c1.txt", name: "c1.txt", parentId: obj13D, isDirectory: false, syncStatus: .pendingDelete))
    try svc13.metadataStore.updateMetadataPersistent(FileMetadata(fileId: "\(obj13D)/sub", name: "sub", parentId: obj13D, isDirectory: true, syncStatus: .pendingDelete))
    try svc13.metadataStore.updateMetadataPersistent(FileMetadata(fileId: "\(obj13D)/sub/c2.txt", name: "c2.txt", parentId: "\(obj13D)/sub", isDirectory: false, syncStatus: .pendingDelete))
    try svc13.metadataStore.updateMetadataPersistent(FileMetadata(fileId: obj13P, name: "t13p.txt", parentId: "", isDirectory: false, syncStatus: .pendingDelete))
    try svc13.metadataStore.updateMetadataPersistent(FileMetadata(fileId: obj13R, name: "t13r.txt", parentId: "", isDirectory: false, syncStatus: .pendingDelete))
    try expect(try svc13.metadataStore.getMetadataPersistent(fileId: obj13F)?.syncStatus == .pendingDelete,
        "T-13 pre-a: 文件对象镜像 `.pendingDelete` 行预置命中（键=object_id 同置位键）")
    try expect(try svc13.metadataStore.getMetadataPersistent(fileId: obj13D)?.syncStatus == .pendingDelete,
        "T-13 pre-b: 目录对象镜像行预置命中（is_directory=1 目录形态）")
    try expect(try svc13.metadataStore.getMetadataPersistent(fileId: "\(obj13D)/c1.txt") != nil
            && svc13.metadataStore.getMetadataPersistent(fileId: "\(obj13D)/sub/c2.txt") != nil,
        "T-13 pre-c: 目录子孙镜像行预置命中（精确 parent_id 多层递归验证锚）")
    try expect(try tcScalarInt64(handle13,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault13)' AND object_id='\(obj13P)' AND remote_confirmed=0;") == 1,
        "T-13 pre-d: 保护对象①未确认墓碑存在（remote_confirmed=0，archive 谓词不命中）")
    svc13.archiveConfirmedTombstones()
    try expect(try svc13.metadataStore.getMetadataPersistent(fileId: obj13F) == nil,
        "T-13a: 文件对象 archive 后 legacy 镜像行物理清除（removeMetadataPersistent altId 双形态消费，G-4 闭环）")
    try expect(try tcScalarInt64(handle13,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault13)' AND object_id='\(obj13F)';") == 0,
        "T-13b: 同对象墓碑行物理清理（镜像消费与权威清理同步）")
    try expect(try tcScalarInt64(handle13,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault13)' AND object_id='\(obj13F)';") == 0,
        "T-13c: 同对象 sync_items 'deleted' 行物理清理（既有断言链路同步闭合）")
    try expect(try svc13.metadataStore.getMetadataPersistent(fileId: obj13D) == nil,
        "T-13d: 目录对象镜像行清除（removeDirectoryMetadataPersistent 目录形态消费）")
    try expect(try svc13.metadataStore.getMetadataPersistent(fileId: "\(obj13D)/c1.txt") == nil
            && svc13.metadataStore.getMetadataPersistent(fileId: "\(obj13D)/sub/c2.txt") == nil,
        "T-13e: 目录子孙镜像行级联清除（精确 file_id/parent_id recursive CTE，含已登记中间目录）")
    try expect(try svc13.metadataStore.getMetadataPersistent(fileId: obj13P)?.syncStatus == .pendingDelete,
        "T-13f: 保护对象①（remote_confirmed=0 未确认）镜像行保留不误删（谓词互斥保护）")
    try expect(try svc13.metadataStore.getMetadataPersistent(fileId: obj13R)?.syncStatus == .pendingDelete
            && tcScalarInt64(handle13,
                "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault13)' AND object_id='\(obj13R)';") == 1
            && tcScalarInt64(handle13,
                "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault13)' AND object_id='\(obj13R)';") == 1,
        "T-13g: 保护对象②（retention_until>now 未来窗口）镜像行+墓碑+sync_items 'deleted' 行全保留（零窗口谓词保护分支）")

    print("[TombstoneCleanup] ✅ All \(checks) checks passed")
}
