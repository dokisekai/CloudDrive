//
//  TombstoneMirrorSweepRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-171+176 合并棒回归（同窗 sweep 族）。
//    S-1   DEF-171 sweep 幂等①：空 DeletedPayloads/ 目录连跑两次无抛错（幂等空转穿透）
//    S-2   DEF-171 sweep 清理②：既有备份残留物理文件被清（payload+manifest+目录移除）+再跑幂等
//    S-3   DEF-171 dormant store 核验：DeletedPayloadBackupStore 零生产引用 grep 静态锚（Sources 除 dormant 模块外零命中）+store 文件保留
//    S-4   DEF-176 滞留镜像行对账：archive 镜像消费吞错后滞留 .pendingDelete 镜像行被 reconcile 移除（权威行已闭环）+保护对象（权威行仍存）不误删
//    S-5   DEF-176 新文案 grep 静态锚：archiveConfirmedTombstones 镜像消费 do/catch warning 含实义滞留文案（无误导性 "will retry next cycle"）
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
@testable import CloudDriveSync
import CloudDriveStorage

private struct TombstoneMirrorSweepFailure: Error, CustomStringConvertible {
    let description: String
}

// MARK: - scalar 助手（与 TombstoneCleanupRegression 同范式，fileprivate 供本套件复用）

private func tmsScalarInt64(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return 0 }
    return stmt.columnInt64(at: 0)
}

/// DEF-171+176 同窗 sweep 族回归入口（范式照抄 TombstoneCleanupRegression；不注册 main.swift）。
public func runTombstoneMirrorSweepRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw TombstoneMirrorSweepFailure(description: description) }
        checks += 1
        print("  [TombstoneMirrorSweep] PASSED: \(description)")
    }

    print("\n========================================")
    print("  Running Tombstone Mirror Sweep Regressions (DEF-171+176)")
    print("========================================")

    // ── 夹具：临时根目录 + 每用例独立 vaultId 键空间隔离 + defer 清理 ──
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-def171-176-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    func makeService(vault: String) throws -> SyncService {
        let queue = OfflineSyncQueue(queueURL: root.appendingPathComponent("legacy-\(vault).db"))
        let stub = NetworkRecoveryStubNetwork()
        return SyncService(vaultId: vault, queue: queue, networkMonitor: stub,
                           automaticallyProcessesQueue: false, notifiesFileProvider: false)
    }

    // ─────────────────────────────────────────────────────────────
    // S-1：DEF-171 sweep 幂等①——空 DeletedPayloads/ 目录连跑两次无抛错
    // ─────────────────────────────────────────────────────────────
    let vault1 = "vault-sweep-s1-\(UUID().uuidString)"
    let dir1 = CloudDrivePaths.vaultDirectory(for: vault1)
    defer { try? FileManager.default.removeItem(at: dir1) }
    let svc1 = try makeService(vault: vault1)
    let deletedPayloadsDir1 = dir1.appendingPathComponent("DeletedPayloads", isDirectory: true)
    try FileManager.default.createDirectory(at: deletedPayloadsDir1, withIntermediateDirectories: true)
    try expect(FileManager.default.fileExists(atPath: deletedPayloadsDir1.path),
        "S-1 pre: 空 DeletedPayloads/ 目录预置存在")
    // 连跑两次：第一次移除空目录，第二次目录不存在=幂等空转，均无抛错
    try svc1.sweepDormantDeletedPayloadBackups()
    try svc1.sweepDormantDeletedPayloadBackups()
    try expect(true, "S-1: 空 DeletedPayloads/ 目录连跑两次 sweep 无抛错（幂等空转穿透）")

    // ─────────────────────────────────────────────────────────────
    // S-2：DEF-171 sweep 清理②——既有备份残留物理文件被清 + 再跑幂等
    // ─────────────────────────────────────────────────────────────
    let vault2 = "vault-sweep-s2-\(UUID().uuidString)"
    let dir2 = CloudDrivePaths.vaultDirectory(for: vault2)
    defer { try? FileManager.default.removeItem(at: dir2) }
    let svc2 = try makeService(vault: vault2)
    let deletedPayloadsDir2 = dir2.appendingPathComponent("DeletedPayloads", isDirectory: true)
    try FileManager.default.createDirectory(at: deletedPayloadsDir2, withIntermediateDirectories: true)
    // 造 dormant 残留文件（payload + manifest，模拟 AD-89 R-b 撤销前的存量备份残留）
    let payload2 = deletedPayloadsDir2.appendingPathComponent("dormant-backup.payload")
    try Data("DEF-171 dormant residual payload".utf8).write(to: payload2)
    let manifest2 = deletedPayloadsDir2.appendingPathComponent("dormant-backup.json")
    try Data("{\"id\":\"dormant\"}".utf8).write(to: manifest2)
    try expect(FileManager.default.fileExists(atPath: payload2.path) && FileManager.default.fileExists(atPath: manifest2.path),
        "S-2 pre: 既有备份残留文件（payload+manifest）预置存在")
    try svc2.sweepDormantDeletedPayloadBackups()
    try expect(!FileManager.default.fileExists(atPath: payload2.path) && !FileManager.default.fileExists(atPath: manifest2.path),
        "S-2a: dormant 备份残留物理文件被清（payload+manifest）")
    try expect(!FileManager.default.fileExists(atPath: deletedPayloadsDir2.path),
        "S-2b: 清空后 DeletedPayloads/ 目录移除（下次 sweep 不命中=幂等）")
    // 清理后再跑一次验证幂等（目录已不存在=空转无抛错）
    try svc2.sweepDormantDeletedPayloadBackups()
    try expect(true, "S-2c: 清理后再跑 sweep 无抛错（目录已不存在=幂等空转）")

    // ─────────────────────────────────────────────────────────────
    // S-3：DEF-171 dormant store 核验——DeletedPayloadBackupStore 零生产引用 grep 静态锚
    // ─────────────────────────────────────────────────────────────
    var storeRefOffenders: [String] = []
    let storeEnumerator = FileManager.default.enumerator(atPath: "Sources")
    while let rel = storeEnumerator?.nextObject() as? String {
        guard rel.hasSuffix(".swift"), !rel.hasPrefix("CloudDriveRecovery/") else { continue }
        guard let content = try? String(contentsOfFile: "Sources/" + rel, encoding: .utf8) else { continue }
        if content.contains("DeletedPayloadBackupStore") { storeRefOffenders.append(rel) }
    }
    try expect(storeRefOffenders.isEmpty,
        "S-3: DeletedPayloadBackupStore 零生产引用（Sources 除 dormant CloudDriveRecovery 模块外零命中，AD-89 R-b 撤销实证）")
    try expect(FileManager.default.fileExists(atPath: "Sources/CloudDriveRecovery/DeletedPayloadBackupStore.swift"),
        "S-3b: CloudDriveRecovery store dormant 保留（不删文件，Package.swift 不动）")

    // ─────────────────────────────────────────────────────────────
    // S-4：DEF-176 滞留镜像行对账——archive 镜像消费吞错后滞留 .pendingDelete 镜像行被 reconcile 移除
    //     （权威行已闭环）+保护对象（权威行仍存）不误删
    // ─────────────────────────────────────────────────────────────
    let vault4 = "vault-sweep-s4-\(UUID().uuidString)"
    let dir4 = CloudDrivePaths.vaultDirectory(for: vault4)
    defer { try? FileManager.default.removeItem(at: dir4) }
    let obj4 = "obj-s4-\(UUID().uuidString)"
    let svc4 = try makeService(vault: vault4)
    let committer4 = SyncGenerationCommitter(syncDatabase: svc4.syncDatabase!, vaultId: vault4)
    // 权威态闭环：commitDelete + confirm（remote_confirmed=1 + sync_items 'deleted'）
    _ = try committer4.commitDelete(objectId: obj4, parentId: nil, name: "s4.txt",
                                    isDirectory: false, remotePath: "/s4.txt",
                                    expectedBaseETag: "\"e-s4\"")
    try svc4.confirmTombstoneRemoteDeleted(objectId: obj4)
    try retireSyntheticDeleteIntent(svc4, objectId: obj4)
    // 预置 legacy 镜像 .pendingDelete 行（键=object_id，与 WALExecution mutateMetadata(fileId: item.objectId) 置位同键）
    try svc4.metadataStore.updateMetadataPersistent(FileMetadata(fileId: obj4, name: "s4.txt", parentId: "", isDirectory: false, syncStatus: .pendingDelete))
    try expect(try svc4.metadataStore.getMetadataPersistent(fileId: obj4)?.syncStatus == .pendingDelete,
        "S-4 pre-a: 镜像 .pendingDelete 行预置命中（键=object_id 同置位键）")
    let handle4 = try svc4.syncDatabase!.getHandle()
    try expect(try tmsScalarInt64(handle4,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault4)' AND object_id='\(obj4)';") == 1,
        "S-4 pre-b: 权威 sync_items 'deleted' 行存在（archive 目标）")
    // archive 正常清理（镜像消费 happy path：removeMetadataPersistent 成功）
    svc4.archiveConfirmedTombstones()
    try expect(try svc4.metadataStore.getMetadataPersistent(fileId: obj4) == nil,
        "S-4a pre: archive 正常路径镜像消费成功（镜像行随权威行同步清除）")
    // 构造滞留场景：权威行已删但镜像行残留（模拟 archive 镜像消费 do/catch 吞错滞留）
    try svc4.metadataStore.updateMetadataPersistent(FileMetadata(fileId: obj4, name: "s4-stranded.txt", parentId: "", isDirectory: false, syncStatus: .pendingDelete))
    try expect(try svc4.metadataStore.getMetadataPersistent(fileId: obj4)?.syncStatus == .pendingDelete,
        "S-4b setup: 滞留镜像行预置（权威 sync_items 行已 archive 删除，镜像行残留=滞留形态）")
    try expect(try tmsScalarInt64(handle4,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault4)' AND object_id='\(obj4)';") == 0,
        "S-4c setup: 权威 sync_items 行已不存在（archive 已闭环，镜像行=orphan 滞留）")
    try expect(try tmsScalarInt64(handle4,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault4)' AND object_id='\(obj4)';") == 0,
        "S-4d setup: 权威墓碑已不存在（archive SELECT 谓词下轮不再命中=镜像永不重试）")
    // reconcile 滞留镜像行 sweep
    try svc4.reconcileStrandedMirrorRows()
    try expect(try svc4.metadataStore.getMetadataPersistent(fileId: obj4) == nil,
        "S-4e: DEF-176 reconcile 移除滞留镜像行（权威行已不存=orphan，fail-safe 滞留非丢失）")
    // 保护对象：权威行仍存的 pendingDelete 镜像行不被误删
    let obj4Keep = "obj-s4-keep-\(UUID().uuidString)"
    _ = try committer4.commitDelete(objectId: obj4Keep, parentId: nil, name: "s4-keep.txt",
                                    isDirectory: false, remotePath: "/s4-keep.txt",
                                    expectedBaseETag: "\"e-s4k\"")
    // obj4Keep 未 confirm（remote_confirmed=0）→ sync_items 'pendingDelete' 行存在
    try svc4.metadataStore.updateMetadataPersistent(FileMetadata(fileId: obj4Keep, name: "s4-keep.txt", parentId: "", isDirectory: false, syncStatus: .pendingDelete))
    try expect(try tmsScalarInt64(handle4,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault4)' AND object_id='\(obj4Keep)';") == 1,
        "S-4f pre: 保护对象权威 sync_items 行仍存（pendingDelete 未确认不清理）")
    try svc4.reconcileStrandedMirrorRows()
    try expect(try svc4.metadataStore.getMetadataPersistent(fileId: obj4Keep)?.syncStatus == .pendingDelete,
        "S-4f: 保护对象（权威 sync_items 行仍存）镜像行保留不误删（fail-safe：仅移除权威行已不存的 orphan）")

    // ─────────────────────────────────────────────────────────────
    // S-5：DEF-176 新文案 grep 静态锚——archiveConfirmedTombstones 镜像消费 do/catch warning 含实义滞留文案
    // ─────────────────────────────────────────────────────────────
    let jrSrc = try String(contentsOfFile: "Sources/CloudDriveSync/SyncService+JournalRecovery.swift", encoding: .utf8)
    try expect(jrSrc.contains("mirror stranded: authoritative rows already removed, no archive retry; legacy mirror orphaned"),
        "S-5a: archiveConfirmedTombstones 镜像消费 do/catch warning 含实义滞留文案（DEF-176 文案修正锚）")
    // 镜像消费块（mirror cleanup stranded → legacy mirror orphaned 同一 warning 字符串片段）不含误导性 "will retry next cycle"
    // （墓碑已 DELETE 成功→下轮 archive 谓词不再命中=镜像行永不重试，故文案修正为实义）
    if let strandedStart = jrSrc.range(of: "mirror cleanup stranded")?.lowerBound,
       let orphanEnd = jrSrc.range(of: "legacy mirror orphaned")?.upperBound,
       strandedStart <= orphanEnd {
        let mirrorBlock = String(jrSrc[strandedStart..<orphanEnd])
        try expect(!mirrorBlock.contains("will retry next cycle"),
            "S-5b: 镜像消费 do/catch warning 片段不含误导性 \"will retry next cycle\"（DEF-176 实义文案修正）")
    } else {
        try expect(false, "S-5b pre: mirror cleanup stranded / legacy mirror orphaned 文案定位失败")
    }
    // 接线锚：WALExecution 启动序列在 archiveConfirmedTombstones() 之后含两 sweep 调用
    let execSrc = try String(contentsOfFile: "Sources/CloudDriveSync/SyncService+WALExecution.swift", encoding: .utf8)
    try expect(execSrc.contains("try? reconcileStrandedMirrorRows()") && execSrc.contains("try? sweepDormantDeletedPayloadBackups()"),
        "S-5c: WALExecution 接线含 reconcileStrandedMirrorRows() + sweepDormantDeletedPayloadBackups() 两 sweep（fail-open try? 包裹）")
    let archiveCallRange = execSrc.range(of: "archiveConfirmedTombstones()")
    let reconcileCallRange = execSrc.range(of: "try? reconcileStrandedMirrorRows()")
    try expect(archiveCallRange != nil && reconcileCallRange != nil
        && execSrc.distance(from: execSrc.startIndex, to: archiveCallRange!.lowerBound)
            < execSrc.distance(from: execSrc.startIndex, to: reconcileCallRange!.lowerBound),
        "S-5d: 两 sweep 位于 archiveConfirmedTombstones() 调用之后（启动序列次序锚）")

    print("[TombstoneMirrorSweep] ✅ All \(checks) checks passed")
}
