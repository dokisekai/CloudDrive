//
//  MarkEvictedDualWriteRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-134「驱逐回写双写 sync_v2.db sync_items.sync_status=.cloudOnly」回归。
//    T-1   双写命中：vault-scoped service，预置 'synced' 行 → markEvictedInSyncV2 → sync_status='cloudOnly'
//    T-2   WHERE 守卫：dirty 态（'localCommitted'）行不被覆盖（防丢失未上传脏信号）
//    T-3   fail-open（sync_v2 不可用）：shared singleton（vaultId==nil/syncDatabase==nil）不抛错空转
//    T-4   门面 fail-open：SyncManager(service:.shared).markEvictedInSyncV2 非 throws + 空转不抛错
//    T-5   行缺失空转：vault-scoped service，无对应 object_id 行 → UPDATE 零变更不抛错
//
//  ⚠️ 本套件不注册进 main.swift（DEF-134 工单要求：仅落盘套件，不进 runner 闭包）。
//  人工/质量门可经 `--MarkEvicted-only` 旗标或直接调用 runMarkEvictedDualWriteRegressionTests() 验证。
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
@testable import CloudDriveSync

private struct MarkEvictedFailure: Error, CustomStringConvertible {
    let description: String
}

// MARK: - scalar 助手（与 DeleteTombstoneWALRegression 同范式，fileprivate 供本套件复用）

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
private func scalarDouble(_ handle: OpaquePointer, _ sql: String) throws -> Double {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return 0 }
    return stmt.columnDouble(at: 0)
}

// MARK: - sync_items 行插入助手（镜像 SyncService+DirectoryReconciliation.insertReconciledRow 15 列）

private func insertSyncItem(handle: OpaquePointer, vaultId: String, objectId: String,
                            status: String, updatedAt: Double) throws {
    let stmt = try SQLiteStatement(db: handle, sql: """
        INSERT INTO sync_items(
            vault_id, object_id, parent_id, name, is_directory, size, etag, remote_path,
            local_modified_at, remote_modified_at, sync_status, pin_policy,
            current_generation, created_at, updated_at)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
        """)
    stmt.bindText(vaultId, at: 1)
    stmt.bindText(objectId, at: 2)
    stmt.bindNull(at: 3)                       // parent_id
    stmt.bindText("f.txt", at: 4)
    stmt.bindBool(false, at: 5)                // is_directory
    stmt.bindInt64(0, at: 6)                   // size
    stmt.bindNull(at: 7)                       // etag
    stmt.bindText("/a/f.txt", at: 8)           // remote_path
    stmt.bindDouble(updatedAt, at: 9)          // local_modified_at
    stmt.bindNull(at: 10)                      // remote_modified_at
    stmt.bindText(status, at: 11)
    stmt.bindText("automatic", at: 12)         // pin_policy
    stmt.bindNull(at: 13)                      // current_generation
    stmt.bindDouble(updatedAt, at: 14)
    stmt.bindDouble(updatedAt, at: 15)
    guard stmt.step() == SQLITE_DONE else {
        throw MarkEvictedFailure(description: "INSERT sync_items (status=\(status)) step 未返回 DONE")
    }
}

// MARK: - DEF-134 回归入口（未注册 main.swift，按需直接调用）

public func runMarkEvictedDualWriteRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw MarkEvictedFailure(description: description) }
        checks += 1
        print("  [MarkEvicted] PASSED: \(description)")
    }

    print("\n[MarkEvicted] Running Mark Evicted Dual-Write Regressions (DEF-134)")

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-def134-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // ── T-1：双写命中——'synced' → 'cloudOnly'（spec §2.2 Evicted→CloudOnly 权威态落库）──
    do {
        let vault = "t1-\(UUID().uuidString)"
        let service = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("t1-meta.db"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("t1-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let svcDb = service.syncDatabase else { throw MarkEvictedFailure(description: "T-1: service.syncDatabase==nil") }
        let svcHandle = try svcDb.getHandle()
        let baseUpdated = Date().timeIntervalSince1970 - 60
        try insertSyncItem(handle: svcHandle, vaultId: vault, objectId: "/a/f.txt", status: "synced", updatedAt: baseUpdated)
        try expect(try scalarText(svcHandle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='/a/f.txt';") == "synced",
                   "T-1 预置: sync_items.sync_status=='synced'")
        service.markEvictedInSyncV2(objectId: "/a/f.txt")
        try expect(try scalarText(svcHandle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='/a/f.txt';") == "cloudOnly",
                   "T-1: markEvictedInSyncV2 双写 sync_status=='cloudOnly'（spec §2.2 Evicted→CloudOnly 落权威 db）")
        let newUpdated = try scalarDouble(svcHandle, "SELECT updated_at FROM sync_items WHERE vault_id='\(vault)' AND object_id='/a/f.txt';")
        try expect(newUpdated > baseUpdated,
                   "T-1: updated_at 前移（双写带 updated_at 刷新）")
    }

    // ── T-2：WHERE 守卫——dirty 态（'localCommitted'）行不被覆盖（防丢失未上传脏信号）──
    do {
        let vault = "t2-\(UUID().uuidString)"
        let service = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("t2-meta.db"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("t2-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let svcDb = service.syncDatabase else { throw MarkEvictedFailure(description: "T-2: service.syncDatabase==nil") }
        let svcHandle = try svcDb.getHandle()
        let baseUpdated = Date().timeIntervalSince1970 - 60
        try insertSyncItem(handle: svcHandle, vaultId: vault, objectId: "/a/g.txt", status: "localCommitted", updatedAt: baseUpdated)
        service.markEvictedInSyncV2(objectId: "/a/g.txt")
        try expect(try scalarText(svcHandle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='/a/g.txt';") == "localCommitted",
                   "T-2: WHERE sync_status='synced' 守卫——dirty 态 'localCommitted' 不被覆盖（防丢失脏信号）")
        let keptUpdated = try scalarDouble(svcHandle, "SELECT updated_at FROM sync_items WHERE vault_id='\(vault)' AND object_id='/a/g.txt';")
        try expect(keptUpdated == baseUpdated,
                   "T-2: dirty 行 updated_at 未被改动（UPDATE 零变更）")
    }

    // ── T-3：fail-open（sync_v2 不可用）——shared singleton 不抛错空转 ──
    do {
        let shared = SyncService.shared
        try expect(shared.vaultId == nil, "T-3 预置: SyncService.shared.vaultId==nil（sync_v2 不可用）")
        try expect(shared.syncDatabase == nil, "T-3 预置: SyncService.shared.syncDatabase==nil")
        // 非 throws 签名 + guard 空转——调用即不抛错（fail-open：缓存驱逐不被同步库故障连坐）
        shared.markEvictedInSyncV2(objectId: "/a/any.txt")
        try expect(true, "T-3: shared singleton markEvictedInSyncV2 fail-open 空转不抛错（sync_v2 不可用）")
    }

    // ── T-4：门面 fail-open——SyncManager.markEvictedInSyncV2 非 throws + 空转不抛错 ──
    do {
        let manager = SyncManager(service: SyncService.shared)
        try expect(manager.vaultId == nil, "T-4 预置: SyncManager(service:.shared).vaultId==nil")
        // 非 throws 门面——经 service fail-open guard 空转，调用即不抛错
        manager.markEvictedInSyncV2(fileId: "/a/any.txt")
        try expect(true, "T-4: SyncManager 门面 markEvictedInSyncV2(fileId:) 非 throws + fail-open 空转不抛错")
    }

    // ── T-5：行缺失空转——vault-scoped service，无对应 object_id 行 → UPDATE 零变更不抛错 ──
    do {
        let vault = "t5-\(UUID().uuidString)"
        let service = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("t5-meta.db"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("t5-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let svcDb = service.syncDatabase else { throw MarkEvictedFailure(description: "T-5: service.syncDatabase==nil") }
        let svcHandle = try svcDb.getHandle()
        service.markEvictedInSyncV2(objectId: "/a/ghost.txt")
        try expect(try scalarInt64(svcHandle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)';") == 0,
                   "T-5: 行缺失时 markEvictedInSyncV2 空转零写入不抛错（UPDATE 零变更）")
    }

    print("\n[MarkEvicted] DEF-134 dual-write regressions complete: \(checks) checks passed")
}
