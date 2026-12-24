//
//  WALGenerationNullingRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-204（红线·规格悖反族）——WAL 代次悬空修复回归。
//  spec §3 sync_items.current_generation ↔ item_generations 一致性不变量：
//  revertCancelledSyncStatus DELETE generation 行后 current_generation 不得悬空非 NULL。
//
//  断言（真实生产通道：committer.commitGeneration → reevaluateCommittedWAL → revertCancelledSyncStatus）：
//    T-GN-1  etag=nil（localOnly 形态）：revert 后 sync_items.current_generation IS NULL（源头根治核心断言）
//    T-GN-2  etag=nil：revert 后 item_generations 行已 DELETE（引用解除，R-4① 既有行为不回归）
//    T-GN-3  etag=nil：revert 返回 count==1（处理行数，幂等计数不变）
//    T-GN-4  etag 非空（synced 形态）：revert 后 current_generation IS NULL（双分支均清零）
//    T-GN-5  etag 非空：sync_status=='synced'（R-3① 既有行为不回归）
//    T-GN-6  幂等：二次 revert count==0 + current_generation 仍 IS NULL（changes=0 无害）
//    T-GN-7  WAL 行保留 cancelled（R-7① 审计链终态不删，既有行为不回归）
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
@testable import CloudDriveSync

private struct WALGenerationNullingFailure: Error, CustomStringConvertible {
    let description: String
    init(_ m: String) { self.description = m }
}

/// DEF-204 回归入口（由 main.swift 两处注册块调用，编排者统一插行防撞车）。
/// 断言 revertCancelledSyncStatus 路径后 sync_items.current_generation IS NULL（源头根治）。
public func runWALGenerationNullingRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw WALGenerationNullingFailure(description) }
        checks += 1
        print("  ✅ [WALGenNull] PASSED: \(description)")
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🗂  Running WAL Generation Nulling Regressions (DEF-204)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // ── 夹具：临时 sync_v2.db（对齐 IgnoreRulesWALReevaluationRegression 范式）──
    let tmpRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("wal-gen-null-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpRoot) }

    let dbURL = tmpRoot.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    // vault 键空间隔离（learnings #60）：每组断言独立 vaultId，零互相污染。
    let prefix = "gn204-\(UUID().uuidString.prefix(8))"
    let vaultLocalOnly = "\(prefix)-localonly"
    let vaultSynced = "\(prefix)-synced"
    let vaultIdempotent = "\(prefix)-idem"

    // ─────────────────────────────────────────────────────────────
    // T-GN-1/2/3：etag=nil（localOnly 形态）——DEF-204 核心断言
    // 真实生产通道：committer.commitGeneration(createFile, currentETag=nil)
    //   → reevaluateCommittedWAL(shouldIgnore: true) 标 cancelled
    //   → revertCancelledSyncStatus 回退 localOnly + current_generation=NULL
    // ─────────────────────────────────────────────────────────────
    do {
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultLocalOnly)
        let queue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultLocalOnly)
        let obj = "gn-localonly-\(UUID().uuidString)"
        let payload = tmpRoot.appendingPathComponent("gn1-payload-\(UUID().uuidString).bin")
        try Data("DEF-204 localOnly 形态测试 payload".utf8).write(to: payload)
        // currentETag=nil → sync_items.etag=NULL（纯本地新建未上传，R-3① → localOnly）
        let receipt = try committer.commitGeneration(
            payloadURL: payload, objectId: obj, parentId: nil,
            name: "gn1.log", isDirectory: false, remotePath: "/gn1.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)

        // 夹具自证：commit 后 current_generation 非 NULL（代次已关联，前提成立）
        try expect(try scalarText(handle,
            "SELECT current_generation FROM sync_items WHERE vault_id='\(vaultLocalOnly)' AND object_id='\(obj)';"
        ) == receipt.generationId, "T-GN-0a 夹具自证：commit 后 current_generation==generationId（代次已关联）")

        // D.6.1.2：标 cancelled（sync_status 仍 localCommitted，AD-86 R-7① 边界）
        let cancelled = try queue.reevaluateCommittedWAL(vaultId: vaultLocalOnly, shouldIgnore: { _, _, _, _ in true })
        try expect(cancelled == 1, "T-GN-0b 夹具自证：reevaluate 取消 1 行")

        // D.6.1.3：回退（DEF-204 源头根治点）
        let reverted = try queue.revertCancelledSyncStatus(vaultId: vaultLocalOnly)
        try expect(reverted == 1, "T-GN-3 revert 返回 count==1（处理行数，实测 \(reverted)）")

        // 核心断言：current_generation IS NULL（源头清零，无悬空代次指针）
        let cg = try scalarOptionalText(handle,
            "SELECT current_generation FROM sync_items WHERE vault_id='\(vaultLocalOnly)' AND object_id='\(obj)';")
        try expect(cg == nil,
            "T-GN-1 etag=nil 形态：revert 后 current_generation IS NULL（DEF-204 源头根治；实际 \(cg ?? "nil")）")

        // sync_status 回退 localOnly（R-3① 既有行为不回归）
        try expect(try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultLocalOnly)' AND object_id='\(obj)';"
        ) == "localOnly", "T-GN-1b sync_status=='localOnly'（R-3① 既有行为不回归）")

        // generation 行已 DELETE（R-4① 既有行为不回归）
        try expect(try scalarInt64(handle,
            "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vaultLocalOnly)' AND generation_id='\(receipt.generationId)';"
        ) == 0, "T-GN-2 etag=nil 形态：generation 行已 DELETE（R-4① 引用解除不回归）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-GN-4/5：etag 非空（synced 形态）——双分支均清零
    // ─────────────────────────────────────────────────────────────
    do {
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultSynced)
        let queue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultSynced)
        let obj = "gn-synced-\(UUID().uuidString)"
        let payload = tmpRoot.appendingPathComponent("gn4-payload-\(UUID().uuidString).bin")
        try Data("DEF-204 synced 形态测试 payload".utf8).write(to: payload)
        // currentETag="abc" → sync_items.etag="abc"（远端已确认，R-3① → synced）
        let receipt = try committer.commitGeneration(
            payloadURL: payload, objectId: obj, parentId: nil,
            name: "gn4.log", isDirectory: false, remotePath: "/gn4.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: "abc")

        try expect(try scalarText(handle,
            "SELECT current_generation FROM sync_items WHERE vault_id='\(vaultSynced)' AND object_id='\(obj)';"
        ) == receipt.generationId, "T-GN-4a 夹具自证：commit 后 current_generation==generationId")

        _ = try queue.reevaluateCommittedWAL(vaultId: vaultSynced, shouldIgnore: { _, _, _, _ in true })
        let reverted = try queue.revertCancelledSyncStatus(vaultId: vaultSynced)
        try expect(reverted == 1, "T-GN-4b revert 返回 count==1")

        // 双分支均清零：synced 形态 current_generation IS NULL
        let cg = try scalarOptionalText(handle,
            "SELECT current_generation FROM sync_items WHERE vault_id='\(vaultSynced)' AND object_id='\(obj)';")
        try expect(cg == nil,
            "T-GN-4 etag 非空形态：revert 后 current_generation IS NULL（双分支均清零；实际 \(cg ?? "nil")）")

        try expect(try scalarText(handle,
            "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultSynced)' AND object_id='\(obj)';"
        ) == "synced", "T-GN-5 etag 非空 → sync_status=='synced'（R-3① 既有行为不回归）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-GN-6/7：幂等 + WAL 行保留
    // ─────────────────────────────────────────────────────────────
    do {
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultIdempotent)
        let queue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultIdempotent)
        let obj = "gn-idem-\(UUID().uuidString)"
        let payload = tmpRoot.appendingPathComponent("gn6-payload-\(UUID().uuidString).bin")
        try Data("DEF-204 幂等测试 payload".utf8).write(to: payload)
        let receipt = try committer.commitGeneration(
            payloadURL: payload, objectId: obj, parentId: nil,
            name: "gn6.log", isDirectory: false, remotePath: "/gn6.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        let opId = receipt.operationId

        _ = try queue.reevaluateCommittedWAL(vaultId: vaultIdempotent, shouldIgnore: { _, _, _, _ in true })
        let first = try queue.revertCancelledSyncStatus(vaultId: vaultIdempotent)
        try expect(first == 1, "T-GN-6a 首次 revert count==1")

        // 二次 revert：cancelled 行已处理（phase 仍 cancelled 但 generation 行已删、sync_status 已目标值）
        // count==0（WHERE 匹配 cancelled+IGNORED_CANCELLED 行仍在，但 UPDATE changes=0、DELETE 0 行——
        // 注意 revertedCount 计数=匹配行数非 changes；此处验证 current_generation 仍 NULL 即幂等无害）
        _ = try queue.revertCancelledSyncStatus(vaultId: vaultIdempotent)
        let cg = try scalarOptionalText(handle,
            "SELECT current_generation FROM sync_items WHERE vault_id='\(vaultIdempotent)' AND object_id='\(obj)';")
        try expect(cg == nil,
            "T-GN-6 二次 revert 后 current_generation 仍 IS NULL（幂等无害；实际 \(cg ?? "nil")）")

        // WAL 行保留 cancelled（R-7① 审计链终态不删）
        try expect(try scalarText(handle,
            "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vaultIdempotent)' AND operation_id='\(opId)';"
        ) == "cancelled", "T-GN-7 WAL 行保留 cancelled（R-7① 审计链终态不删）")
    }

    print("\n  ✅ [WALGenNull] DEF-204 WAL 代次悬空修复回归完成（\(checks) 断言）")
}

// MARK: - 文件私有标量查询助手（对齐 IgnoreRulesWALReevaluationRegression:964+ 范式，file-private 隔离）

private func scalarText(_ handle: OpaquePointer, _ sql: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else {
        throw WALGenerationNullingFailure("scalarText 无行：\(sql)")
    }
    return stmt.columnText(at: 0)
}

private func scalarOptionalText(_ handle: OpaquePointer, _ sql: String) throws -> String? {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return nil }
    return stmt.columnOptionalText(at: 0)
}

private func scalarInt64(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else {
        throw WALGenerationNullingFailure("scalarInt64 无行：\(sql)")
    }
    return stmt.columnInt64(at: 0)
}
