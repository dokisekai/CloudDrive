//
//  MoveWALRegression.swift
//  CloudDriveCoreTests
//
//  REQ001-C.4.3「移动/重命名管线」WAL 登记回归（AD-49/AD-50）。
//    T-1   在线文件 move：换键+WAL succeeded+source/target+change_log
//    T-2   离线文件 move：WAL committed 可领取
//    T-3   既有 commitGeneration 回归：createFile source_path IS NULL
//    T-11  行不存在合成（synthesizeMoveItem）
//    T-12  Direct 目录子孙递归换键（cascadeKeySwap 三行+子表 re-point）
//    T-13  PRAGMA foreign_keys=ON 下换键零 FK 违规
//    T-14  AD-67 R-1 🔴-1 复现：目录名含 `_` 级联 LIKE 不横扫无关兄弟行（ESCAPE+hasPrefix 双层防御）
//    T-15  AD-67 R-2：在线 move resultETag 透传刷新 etag；nil 保留旧值
//    T-16  AD-67 R-4：目录级联子孙 pending createFile WAL target_path 前缀重写
//    T-17  AD-67 R-3：isLocalOnly suppressMoveOperation——换键+重写照旧，WAL move 行零写入
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import CloudDriveSync
import CloudDriveCore
import CloudDriveVFS
import CloudDriveCache

private struct MoveWALFailure: Error, CustomStringConvertible {
    let description: String
}

// REQ001-C.4.3 T-7~T-9：scalar 助手提升为 fileprivate，供 runMoveWALRegressionTests 与 runMoveWALVFSIntegrationTests 复用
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
private func scalarOptText(_ handle: OpaquePointer, _ sql: String) throws -> String? {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return nil }
    return stmt.columnOptionalText(at: 0)
}

public func runMoveWALRegressionTests() throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw MoveWALFailure(description: description) }
        checks += 1
        print("  [MoveWAL] PASSED: \(description)")
    }

    print("\n[MoveWAL] Running Move WAL Regressions (REQ001-C.4.3)")

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-c43-move-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let dbURL = root.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)   // T-13: L38 PRAGMA foreign_keys=ON
    defer { connection.close() }
    let handle = try connection.getHandle()

    let payloadURL = root.appendingPathComponent("move-payload.bin")
    try Data("REQ001-C.4.3 move payload".utf8).write(to: payloadURL)

    // ── T-1：在线文件 move（confirmed:true → 换键+succeeded 审计行）──
    do {
        let vault = "c43-t1-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/a/f.txt",
            parentId: nil, name: "f.txt", isDirectory: false, remotePath: "/a/f.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: "etag-a")
        _ = try committer.commitMove(oldObjectId: "/a/f.txt", newObjectId: "/b/f.txt",
            parentId: nil, name: "f.txt", isDirectory: false,
            sourcePath: "/a/f.txt", targetPath: "/b/f.txt",
            expectedBaseETag: "etag-a", confirmed: true)
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id='/a/f.txt';") == 0,
                   "T-1: 旧 object_id 行已换键删除")
        try expect(try scalarText(handle, "SELECT remote_path FROM sync_items WHERE vault_id='\(vault)' AND object_id='/b/f.txt';") == "/b/f.txt",
                   "T-1: 新 object_id 行 remote_path=targetPath")
        try expect(try scalarText(handle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='move';") == "succeeded",
                   "T-1: 在线 move WAL phase='succeeded'（审计行）")
        try expect(try scalarText(handle, "SELECT source_path FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='move';") == "/a/f.txt",
                   "T-1: WAL source_path 透传")
        try expect(try scalarText(handle, "SELECT target_path FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='move';") == "/b/f.txt",
                   "T-1: WAL target_path 透传")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_change_log WHERE vault_id='\(vault)' AND object_id='/b/f.txt' AND change_type='updated';") == 1,
                   "T-1: change_log 'updated' 行存在")
        try expect(try scalarText(handle, "SELECT old_parent_id FROM sync_change_log WHERE vault_id='\(vault)' AND object_id='/b/f.txt' AND change_type='updated';") == "ROOT",
                   "T-1: 根容器 move 显式持久化 old_parent_id=ROOT")
    }

    // ── T-2：离线文件 move（confirmed:false → committed 可领取）──
    do {
        let vault = "c43-t2-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/a/g.txt",
            parentId: nil, name: "g.txt", isDirectory: false, remotePath: "/a/g.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: "etag-g")
        _ = try committer.commitMove(oldObjectId: "/a/g.txt", newObjectId: "/b/g.txt",
            parentId: nil, name: "g.txt", isDirectory: false,
            sourcePath: "/a/g.txt", targetPath: "/b/g.txt",
            expectedBaseETag: "etag-g", confirmed: false)
        try expect(try scalarText(handle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='move';") == "committed",
                   "T-2: 离线 move WAL phase='committed'")
        let queue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vault)
        // A claim is not remote completion. The following MOVE must wait for
        // the exact earlier operation's confirmed receipt, not merely sending.
        guard let first = try queue.nextReadyWAL(now: Date()), first.operationType == "createFile",
              let claimed = try queue.claimWAL(operationId: first.operationId) else { throw StorageError.invalidOperation }
        try expect(try queue.nextReadyWAL(now: Date()) == nil, "T-2: MOVE must not overtake unresolved sending upload")
        try queue.recordWALSuccess(operationId: claimed.operationId, objectId: claimed.objectId,
            generationId: claimed.generation, etag: "\"confirmed-g\"", operationType: "createFile", cleanupLegacyCounterpart: false)
        let ready = try queue.nextReadyWAL(now: Date())
        try expect(ready?.operationType == "move", "T-2: exact confirmed predecessor releases committed MOVE")
    }

    // ── T-3：既有 commitGeneration 回归（createFile source_path IS NULL）──
    do {
        let vault = "c43-t3-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/a/h.txt",
            parentId: nil, name: "h.txt", isDirectory: false, remotePath: "/a/h.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        try expect(try scalarOptText(handle, "SELECT source_path FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile';") == nil,
                   "T-3: 既有 createFile 行 source_path 仍 NULL（回归防破坏）")
    }

    // ── T-11：行不存在合成（synthesizeMoveItem）──
    do {
        let vault = "c43-t11-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        _ = try committer.commitMove(oldObjectId: "/c/old.txt", newObjectId: "/d/new.txt",
            parentId: nil, name: "new.txt", isDirectory: false,
            sourcePath: "/c/old.txt", targetPath: "/d/new.txt",
            expectedBaseETag: "etag-cloud", confirmed: true)
        try expect(try scalarText(handle, "SELECT remote_path FROM sync_items WHERE vault_id='\(vault)' AND object_id='/d/new.txt';") == "/d/new.txt",
                   "T-11: 行不存在时合成 INSERT（remote_path=target）")
        try expect(try scalarText(handle, "SELECT etag FROM sync_items WHERE vault_id='\(vault)' AND object_id='/d/new.txt';") == "etag-cloud",
                   "T-11: 合成行 etag=expectedBaseETag")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='move';") == 1,
                   "T-11: 合成后 WAL move 行存在（FK 满足）")
    }

    // ── T-12：Direct 目录子孙递归换键（cascadeKeySwap）──
    do {
        let vault = "c43-t12-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/a",
            parentId: nil, name: "a", isDirectory: true, remotePath: "/a",
            operationType: "createDir", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/a/f1",
            parentId: "/a", name: "f1", isDirectory: false, remotePath: "/a/f1",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/a/f2",
            parentId: "/a", name: "f2", isDirectory: false, remotePath: "/a/f2",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitMove(oldObjectId: "/a", newObjectId: "/b",
            parentId: nil, name: "b", isDirectory: true,
            sourcePath: "/a", targetPath: "/b",
            expectedBaseETag: nil, confirmed: true)
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND (object_id='/a' OR object_id LIKE '/a/%');") == 0,
                   "T-12: 目录三旧行全换键清零")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND (object_id='/b' OR object_id LIKE '/b/%');") == 3,
                   "T-12: 目录三新行全在")
        try expect(try scalarText(handle, "SELECT remote_path FROM sync_items WHERE vault_id='\(vault)' AND object_id='/b/f1';") == "/b/f1",
                   "T-12: 子孙 remote_path 新前缀")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id LIKE '/b/%';") >= 2,
                   "T-12: 子表 WAL re-point 到新 id 前缀")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vault)' AND object_id LIKE '/b/%';") >= 2,
                   "T-12: 子表 generations re-point 到新 id 前缀")
    }

    // Real direct-provider enumeration can observe the successful target
    // before WAL mirror completion. Old createDir may not have a v2 root row.
    for variant in ["clean", "different", "owned"] {
        let vault = "direct-mirror-\(variant)-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        let enumeration = SyncEnumerationWriter(syncDatabase: connection, vaultId: vault)
        let size = Int64(try Data(contentsOf: payloadURL).count)
        let etag = "\"move-mirror-version\""
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/old/file.bin", parentId: "/old",
            name: "file.bin", isDirectory: false, remotePath: "/old/file.bin", operationType: "createFile",
            expectedBaseETag: nil, currentETag: etag)
        try connection.execute(sql: "UPDATE sync_items SET sync_status='synced',etag='\(etag)' WHERE vault_id='\(vault)';")
        try connection.execute(sql: "UPDATE sync_operations_wal SET phase='succeeded' WHERE vault_id='\(vault)';")
        try connection.execute(sql: "UPDATE item_generations SET is_dirty=0 WHERE vault_id='\(vault)';")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id='/old';") == 0,
            "Direct mirror regression starts with absent parent row")
        try enumeration.upsertEnumeratedItems([
            VirtualFileItem(id: "/new", name: "new", isDirectory: true, size: 0, modifiedAt: Date(), parentId: "ROOT", remotePath: "/new"),
            VirtualFileItem(id: "/new/file.bin", name: "file.bin", isDirectory: false, size: size, modifiedAt: Date(), parentId: "/new", remotePath: "/new/file.bin", etag: variant == "different" ? "\"different\"" : etag)
        ])
        if variant == "owned" {
            _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/new/file.bin", parentId: "/new", name: "file.bin", isDirectory: false,
                remotePath: "/new/file.bin", operationType: "modifyContent", expectedBaseETag: etag, currentETag: etag)
        }
        var committed=true
        do {
            _ = try committer.commitMove(oldObjectId: "/old", newObjectId: "/new", parentId: nil, name: "new", isDirectory: true,
                sourcePath: "/old", targetPath: "/new", expectedBaseETag: nil, confirmed: true, confirmedSourceStableId: "stable-direct-source")
        } catch { committed=false }
        try expect(committed == (variant == "clean"), "Direct mirror only reuses the matching clean observation (\(variant))")
        if variant == "clean" {
            try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id LIKE '/old/%';") == 0,
                "Missing-root cascade retires only the moved source mirrors")
            try expect(try scalarText(handle, "SELECT parent_id FROM sync_items WHERE vault_id='\(vault)' AND object_id='/new/file.bin';") == "/new",
                "Direct mirror reattaches child to confirmed parent")
            try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vault)' AND object_id='/new/file.bin';") == 1,
                "Confirmed direct mirror retains historical generation")
            try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='/new/file.bin' AND phase='succeeded';") == 1,
                "Confirmed direct mirror preserves historical receipt")
        } else {
            try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id='/old/file.bin';") == 1,
                "Ambiguous target does not retire source mirror")
            try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vault)' AND object_id='/old/file.bin';") == 1,
                "Ambiguous target retains independently accepted generation")
        }
    }

    // ── T-14（AD-67 R-1 🔴-1 复现）：目录名含 `_` 时级联 LIKE 不横扫无关兄弟行 ──
    //   未转义 LIKE '/dir_a/%' 中 `_` 通配会匹配 '/dirXa/g1'（m-y-任意-d-i-r 模式对齐 dirXa）——
    //   修复=ESCAPE '\'+Swift hasPrefix 双层防御；本测试在修复前必然失败（兄弟行被换键/DELETE）。
    do {
        let vault = "c43-t14-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/dir_a",
            parentId: nil, name: "dir_a", isDirectory: true, remotePath: "/dir_a",
            operationType: "createDir", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/dir_a/f1",
            parentId: "/dir_a", name: "f1", isDirectory: false, remotePath: "/dir_a/f1",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        // 兄弟目录：'/dir_a' 的 LIKE 模式（`_` 通配）会误命中 '/dirXa' 前缀
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/dirXa",
            parentId: nil, name: "dirXa", isDirectory: true, remotePath: "/dirXa",
            operationType: "createDir", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/dirXa/g1",
            parentId: "/dirXa", name: "g1", isDirectory: false, remotePath: "/dirXa/g1",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitMove(oldObjectId: "/dir_a", newObjectId: "/dir_b",
            parentId: nil, name: "dir_b", isDirectory: true,
            sourcePath: "/dir_a", targetPath: "/dir_b",
            expectedBaseETag: nil, confirmed: true)
        try expect(try scalarText(handle, "SELECT remote_path FROM sync_items WHERE vault_id='\(vault)' AND object_id='/dirXa';") == "/dirXa",
                   "T-14: 兄弟目录行未被 DELETE/换键（remote_path 原值保留）")
        try expect(try scalarText(handle, "SELECT remote_path FROM sync_items WHERE vault_id='\(vault)' AND object_id='/dirXa/g1';") == "/dirXa/g1",
                   "T-14: 兄弟目录子孙行未被波及")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND (object_id='/dir_bXa' OR object_id LIKE '/dir_bXa/%');") == 0,
                   "T-14: 零乱码换键行（无 /dir_bXa 污染）")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND (object_id='/dir_b' OR object_id LIKE '/dir_b/%');") == 2,
                   "T-14: 目标目录级联正常（/dir_b + /dir_b/f1 恰 2 行）")
    }

    // ── T-15（AD-67 R-2）：在线 move resultETag 透传刷新 sync_items.etag；nil 时保留旧值 ──
    do {
        let vault = "c43-t15-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/e/f.txt",
            parentId: nil, name: "f.txt", isDirectory: false, remotePath: "/e/f.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: "etag-old")
        _ = try committer.commitMove(oldObjectId: "/e/f.txt", newObjectId: "/f/f.txt",
            parentId: nil, name: "f.txt", isDirectory: false,
            sourcePath: "/e/f.txt", targetPath: "/f/f.txt",
            expectedBaseETag: "etag-old", confirmed: true, resultETag: "etag-new")
        try expect(try scalarText(handle, "SELECT etag FROM sync_items WHERE vault_id='\(vault)' AND object_id='/f/f.txt';") == "etag-new",
                   "T-15: 在线 move resultETag 刷新 sync_items.etag（防陈旧基线假性 412）")
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/e/g.txt",
            parentId: nil, name: "g.txt", isDirectory: false, remotePath: "/e/g.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: "etag-g-old")
        _ = try committer.commitMove(oldObjectId: "/e/g.txt", newObjectId: "/f/g.txt",
            parentId: nil, name: "g.txt", isDirectory: false,
            sourcePath: "/e/g.txt", targetPath: "/f/g.txt",
            expectedBaseETag: "etag-g-old", confirmed: true)
        try expect(try scalarText(handle, "SELECT etag FROM sync_items WHERE vault_id='\(vault)' AND object_id='/f/g.txt';") == "etag-g-old",
                   "T-15: resultETag=nil 时 etag 保留旧值（兼容既有调用）")
    }

    // ── T-16（AD-67 R-4）：目录级联后子孙 pending createFile WAL target_path 前缀重写 ──
    do {
        let vault = "c43-t16-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/pd",
            parentId: nil, name: "pd", isDirectory: true, remotePath: "/pd",
            operationType: "createDir", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/pd/up.txt",
            parentId: "/pd", name: "up.txt", isDirectory: false, remotePath: "/pd/up.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitMove(oldObjectId: "/pd", newObjectId: "/qd",
            parentId: nil, name: "qd", isDirectory: true,
            sourcePath: "/pd", targetPath: "/qd",
            expectedBaseETag: nil, confirmed: true)
        try expect(try scalarText(handle, "SELECT target_path FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='/qd/up.txt' AND operation_type='createFile';") == "/qd/up.txt",
                   "T-16: 子孙 pending createFile target_path 重写新前缀（防执行器 PUT 旧路径 409 假冲突）")
    }

    // ── T-17（AD-67 R-3）：isLocalOnly suppressMoveOperation——换键+pending 重写照做，WAL move 行零写入 ──
    do {
        let vault = "c43-t17-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/lo/f.txt",
            parentId: nil, name: "f.txt", isDirectory: false, remotePath: "/lo/f.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitMove(oldObjectId: "/lo/f.txt", newObjectId: "/lo/g.txt",
            parentId: nil, name: "g.txt", isDirectory: false,
            sourcePath: "/lo/f.txt", targetPath: "/lo/g.txt",
            expectedBaseETag: nil, confirmed: false, suppressMoveOperation: true)
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id='/lo/g.txt';") == 1,
                   "T-17: suppress 时换键照常（新行存在）")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='move';") == 0,
                   "T-17: WAL move 行零写入（远端无此物=毒行防入队）")
        try expect(try scalarText(handle, "SELECT target_path FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='/lo/g.txt' AND operation_type='createFile';") == "/lo/g.txt",
                   "T-17: pending createFile target_path 重写照旧（防上传旧路径）")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_change_log WHERE vault_id='\(vault)' AND object_id='/lo/g.txt' AND change_type='updated';") == 1,
                   "T-17: change_log 照常登记（本地变更语义保留）")
    }

    // ── T-18：真实 commitMove 在换键前捕获旧父；feed 向旧父投搬出、向新父投更新 ──
    do {
        let vault = "c43-t18-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        for parent in ["old-parent", "new-parent"] {
            _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: parent,
                parentId: nil, name: parent, isDirectory: true, remotePath: "/\(parent)",
                operationType: "createDir", expectedBaseETag: nil, currentETag: nil)
        }
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "move-file",
            parentId: "old-parent", name: "before", isDirectory: false, remotePath: "/old-parent/before",
            operationType: "modifyContent", expectedBaseETag: "base", currentETag: "base")
        _ = try committer.commitMove(oldObjectId: "move-file", newObjectId: "moved-file",
            parentId: "new-parent", name: "after", isDirectory: false,
            sourcePath: "/old-parent/before", targetPath: "/new-parent/after",
            expectedBaseETag: "base", confirmed: false)
        try expect(try scalarText(handle, "SELECT old_parent_id FROM sync_change_log WHERE vault_id='\(vault)' AND object_id='moved-file';") == "old-parent",
                   "T-18a: commitMove 同事务捕获旧父，不从移动后的状态反猜")
        let feed = SyncChangeLogFeed(syncDatabase: connection, vaultId: vault)
        let anchor = try feed.currentRevision()
        // 只消费 move 的最后一个 revision，避免把父目录/文件接受事件混入断言。
        let oldBatch = try feed.changes(container: "old-parent", after: anchor - 1)
        let newBatch = try feed.changes(container: "new-parent", after: anchor - 1)
        try expect(oldBatch.updated.isEmpty && oldBatch.deleted == ["moved-file"]
                   && newBatch.updated == ["moved-file"] && newBatch.deleted.isEmpty,
                   "T-18b: 旧父收到 move-out，新父收到 updated")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_change_log WHERE vault_id='\(vault)' AND change_type='deleted';") == 0,
                   "T-18c: 容器搬出不写真实 deleted 事件")
    }

    // ── T-19：连续 pending S→M→N 由接受期稳定身份定位唯一旧展示镜像 ──
    do {
        let vault = "c43-t19-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let service = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("t19-metadata.json"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("t19-queue.json")),
            networkMonitor: MoveWALStubNetwork(), automaticallyProcessesQueue: false,
            notifiesFileProvider: false)
        guard let pendingDB = service.syncDatabase else {
            throw MoveWALFailure(description: "T-19: vault-scoped service 缺少 sync_v2")
        }
        defer { pendingDB.close() }
        for parent in ["parent-a", "parent-b", "parent-c"] {
            _ = try service.commitGeneration(payloadURL: payloadURL, objectId: parent,
                parentId: nil, name: parent, isDirectory: true, remotePath: "/\(parent)",
                operationType: "createDir", expectedBaseETag: nil, currentETag: nil)
        }
        _ = try service.commitGeneration(payloadURL: payloadURL, objectId: "pending-file",
            parentId: "parent-a", name: "before", isDirectory: false, remotePath: "/before",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil,
            sourceStableId: "stable-pending")
        let pendingHandle = try pendingDB.getHandle()
        let originalGeneration = try scalarOptText(pendingHandle,
            "SELECT current_generation FROM sync_items WHERE vault_id='\(vault)' AND object_id='pending-file';")
        let feed = SyncChangeLogFeed(syncDatabase: pendingDB, vaultId: vault)
        let acceptedAnchor = try feed.currentRevision()
        try service.recordPendingMovePresentation(oldObjectId: "pending-file",
            oldParentId: "parent-a", newParentId: "parent-b", sourceStableId: "stable-pending")
        let firstMoveAnchor = try feed.currentRevision()
        let firstOld = try feed.changes(container: "parent-a", after: acceptedAnchor)
        let firstNew = try feed.changes(container: "parent-b", after: acceptedAnchor)
        try expect(firstOld.deleted == ["pending-file"] && firstNew.updated == ["pending-file"],
            "T-19a: 第一次 pending A→B 正常投影旧父搬出与新父更新")

        // VFS/legacy 当前键已是 M，但 sync_v2 展示镜像仍是最初 S。
        try service.recordPendingMovePresentation(oldObjectId: "current-m",
            oldParentId: "parent-b", newParentId: "parent-c", sourceStableId: "stable-pending")
        let secondOld = try feed.changes(container: "parent-b", after: firstMoveAnchor)
        let secondNew = try feed.changes(container: "parent-c", after: firstMoveAnchor)
        try expect(secondOld.deleted == ["pending-file"] && secondNew.updated == ["pending-file"],
            "T-19b: 第二次 M→N 不丢失事件，不错把 B 当作最终父")
        try expect(try scalarText(pendingHandle,
            "SELECT parent_id FROM sync_items WHERE vault_id='\(vault)' AND object_id='pending-file';") == "parent-c"
            && scalarText(pendingHandle,
            "SELECT name FROM sync_items WHERE vault_id='\(vault)' AND object_id='pending-file';") == "before"
            && scalarText(pendingHandle,
            "SELECT remote_path FROM sync_items WHERE vault_id='\(vault)' AND object_id='pending-file';") == "/before"
            && scalarOptText(pendingHandle,
            "SELECT current_generation FROM sync_items WHERE vault_id='\(vault)' AND object_id='pending-file';") == originalGeneration,
            "T-19c: 连续 pending 只改唯一 S 镜像父归属，不改名称、路径或 generation")
        try expect(try scalarInt64(pendingHandle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='move';") == 0,
            "T-19d: legacy-only 连续 pending move 不制造 WAL move successor")

        let roundTripAnchor = try feed.currentRevision()
        try service.recordPendingMovePresentation(oldObjectId: "current-n",
            oldParentId: "parent-c", newParentId: "parent-a", sourceStableId: "stable-pending")
        let roundTripNew = try feed.changes(container: "parent-a", after: roundTripAnchor)
        let roundTripOld = try feed.changes(container: "parent-c", after: roundTripAnchor)
        try expect(roundTripNew.updated == ["pending-file"] && roundTripNew.deleted.isEmpty
            && roundTripOld.deleted == ["pending-file"],
            "T-19e: 连续 C→A 后最终父 A 只更新，不自删")

        _ = try service.commitGeneration(payloadURL: payloadURL, objectId: "root-pending",
            parentId: nil, name: "root", isDirectory: false, remotePath: "/root",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil,
            sourceStableId: "stable-root")
        try service.recordPendingMovePresentation(oldObjectId: "root-current-key",
            oldParentId: "stale-caller-parent", newParentId: "ROOT", sourceStableId: "stable-root")
        try expect(try scalarText(pendingHandle,
            "SELECT old_parent_id FROM sync_change_log WHERE vault_id='\(vault)' AND object_id='root-pending' ORDER BY revision DESC LIMIT 1;") == "ROOT",
            "T-19f: 持久 parent_id=NULL 是 ROOT，不被调用方陈旧旧父覆盖")
        var missingThrew = false
        do {
            try service.recordPendingMovePresentation(oldObjectId: "missing-pending",
                oldParentId: "ROOT", newParentId: "ROOT", sourceStableId: "unknown-stable")
        } catch { missingThrew = true }
        try expect(missingThrew && scalarInt64(pendingHandle,
            "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id='missing-pending';") == 0,
            "T-19g: 身份无唯一旧镜像必须 fail-closed，禁止合成新对象")
    }

    // ── T-13：PRAGMA foreign_keys=ON 下换键零 FK 违规（T-1/T-12/T-14~T-17 全程无异常即证）──
    let fkOn = try scalarInt64(handle, "PRAGMA foreign_keys;")
    try expect(fkOn == 1, "T-13: 夹具连接 foreign_keys=ON（SyncDatabaseSchema L32/L38 路径）且上述换键全程零 FK 异常")

    print("[MoveWAL] All \(checks) checks passed (REQ001-C.4.3)")
}

// MARK: - VFS 集成级（REQ001-C.4.3 T-7/T-8/T-9）

private enum MoveWALVFSFailure: Error { case assertion(String) }

private final class MoveWALStubNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

private final class MoveWALStubStorage: StorageClient {
    let requiresETagForUpdate = true
    var moveSucceeds = true
    var moveTags: [(String, String)] = []
    func listDirectory(path: String) async throws -> [StorageResource] { [] }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {}
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {}
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {}
    func delete(path: String, expectedETag: String?) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {
        moveTags.append((sourcePath, destinationPath))
        if !moveSucceeds { throw StorageError.networkError("离线模拟") }
    }
    // D-3：补 moveWithRevision override——生产 DirectMappingVFSProvider.moveItem L705 实际调用路径是
    // moveWithRevision（条件写），非 move(from:to:)。mock 缺 override 时落协议 extension 默认链
    // （StorageClient+Defaults L30 → move(from:to:expectedETag:) L73 → expectedETag!=nil 抛 notSupported）。
    // 此 override 钉住生产真实调用路径，并按行为开关返回合成 ETag / 抛 networkError 触发离线分支。
    func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        moveTags.append((sourcePath, destinationPath))
        if !moveSucceeds { throw StorageError.networkError("离线模拟") }
        return "\"moved-\(UUID().uuidString)\""
    }
    func exists(path: String) async throws -> Bool { true }
}

public func runMoveWALVFSIntegrationTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw MoveWALVFSFailure.assertion(description) }
        checks += 1
        print("  [MoveWAL-VFS] PASSED: \(description)")
    }
    print("\n[MoveWAL-VFS] Running Move WAL VFS Integration (REQ001-C.4.3)")

    // ── T-7：Direct 文件在线 move（mock 成功 → commitMove confirmed:true → WAL succeeded）──
    do {
        let vault = "c43vfs-t7-\(UUID().uuidString)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudDrive-c43vfs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let database = VFSDatabase(vaultId: vault, directory: root.appendingPathComponent("vfs"))
        try database.initialize(vaultId: vault, basePath: "/dav")
        let legacyQueue = OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.json"))
        let service = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("sync.json"), vaultId: vault),
            queue: legacyQueue, networkMonitor: MoveWALStubNetwork(),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let sync = SyncManager(service: service)
        let cache = CacheManager(service: CacheService(storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("files")), metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("cache.json")), notifier: CacheNotificationService(vaultId: vault), syncManager: sync, maximumCacheSize: 1024 * 1024))
        let storage = MoveWALStubStorage()
        let direct = DirectMappingVFSProvider(vaultId: vault, storagePath: "/dav", storageClient: storage, database: database, syncManager: sync, cacheManager: cache, operationManager: FileOperationTracker())
        try database.insertFile(id: "/dav/a", name: "a", parentId: "ROOT", size: 1, encryptedName: "a", remotePath: "/dav/a")
        try sync.updateMetadataPersistent(FileMetadata(fileId: "/dav/a", name: "a", parentId: "ROOT", isDirectory: false, syncStatus: .synced, remotePath: "/dav/a", etag: "\"etag-a\""))
        let dbURL = CloudDrivePaths.vaultDirectory(for: vault).appendingPathComponent("sync_v2.db")
        let conn = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
        defer { conn.close() }
        let payloadURL = root.appendingPathComponent("seed.bin")
        try Data("seed".utf8).write(to: payloadURL)
        _ = try SyncGenerationCommitter(syncDatabase: conn, vaultId: vault).commitGeneration(payloadURL: payloadURL, objectId: "/dav/a", parentId: nil, name: "a", isDirectory: false, remotePath: "/dav/a", operationType: "createFile", expectedBaseETag: nil, currentETag: "\"etag-a\"")

        // D-5：newFileId = destinationPath = rootChildPath("b") = storagePath+"/b"（DirectMapping L664/L1007-1009）。
        // storagePath="/dav" → 新 object_id="/dav/b"（非骨架假设的 "/b"）。捕获 moved.id 对齐生产真实换键目标，勿改生产码。
        do {
            _ = try await direct.moveItem(itemId: "/outside/a", newParentId: "ROOT", newName: "b")
            throw MoveWALVFSFailure.assertion("Outside-mount move accepted")
        } catch StorageError.invalidOperation {}
        try expect(storage.moveTags.isEmpty, "T-7: outside-mount source never reaches remote driver")
        let moved = try await direct.moveItem(itemId: "/dav/a", newParentId: "ROOT", newName: "b")

        try expect(storage.moveTags.count == 1, "T-7: mock move 被调一次（在线直移，D-4：生产仅调 moveWithRevision 单计数）")
        let handle = try conn.getHandle()
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id='/dav/a';") == 0,
                   "T-7: sync_items 旧 object_id 换键清零")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id='\(moved.id)';") == 1,
                   "T-7: sync_items 新 object_id 行存在（newFileId=destinationPath=\(moved.id)）")
        try expect(try scalarText(handle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='move';") == "succeeded",
                   "T-7: 在线 move WAL phase='succeeded'（confirmed:true）")
        try expect(try database.resolveItemIdentifier("/dav/a") == moved.id,
                   "T-7: 生产文件换键持久记录旧 ID → 新 ID")
        try expect(try database.stableItemIdentifier(for: moved.id) == "/dav/a",
                   "T-7: 生产文件换键保留最初 FP 稳定 ID")
        database.close()
        let reopened = VFSDatabase(vaultId: vault, directory: root.appendingPathComponent("vfs"))
        try expect(try reopened.resolveItemIdentifier("/dav/a") == moved.id,
                   "T-7: 文件稳定 ID 映射跨数据库重开可用")
        try expect(try reopened.stableItemIdentifier(for: moved.id) == "/dav/a",
                   "T-7: 重开后对外标识不漂移")
    }

    // ── T-8：Direct 文件离线 move（mock networkError → queuedMove → confirmed:false + legacy 零 .move=R-2A）──
    do {
        let vault = "c43vfs-t8-\(UUID().uuidString)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudDrive-c43vfs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let database = VFSDatabase(vaultId: vault, directory: root.appendingPathComponent("vfs"))
        try database.initialize(vaultId: vault, basePath: "/dav")
        let legacyQueue = OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.json"))
        let service = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("sync.json"), vaultId: vault),
            queue: legacyQueue, networkMonitor: MoveWALStubNetwork(),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let sync = SyncManager(service: service)
        let cache = CacheManager(service: CacheService(storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("files")), metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("cache.json")), notifier: CacheNotificationService(vaultId: vault), syncManager: sync, maximumCacheSize: 1024 * 1024))
        let storage = MoveWALStubStorage()
        storage.moveSucceeds = false
        let direct = DirectMappingVFSProvider(vaultId: vault, storagePath: "/dav", storageClient: storage, database: database, syncManager: sync, cacheManager: cache, operationManager: FileOperationTracker())
        try database.insertFile(id: "/dav/a", name: "a", parentId: "ROOT", size: 1, encryptedName: "a", remotePath: "/dav/a")
        try sync.updateMetadataPersistent(FileMetadata(fileId: "/dav/a", name: "a", parentId: "ROOT", isDirectory: false, syncStatus: .synced, remotePath: "/dav/a", etag: "\"etag-a\""))
        let dbURL = CloudDrivePaths.vaultDirectory(for: vault).appendingPathComponent("sync_v2.db")
        let conn = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
        defer { conn.close() }
        let payloadURL = root.appendingPathComponent("seed.bin")
        try Data("seed".utf8).write(to: payloadURL)
        _ = try SyncGenerationCommitter(syncDatabase: conn, vaultId: vault).commitGeneration(payloadURL: payloadURL, objectId: "/dav/a", parentId: nil, name: "a", isDirectory: false, remotePath: "/dav/a", operationType: "createFile", expectedBaseETag: nil, currentETag: "\"etag-a\"")

        _ = try await direct.moveItem(itemId: "/dav/a", newParentId: "ROOT", newName: "b")

        try expect(storage.moveTags.count == 1, "T-8: mock move 尝试一次（networkError 触发离线分支）")
        let handle = try conn.getHandle()
        try expect(try scalarText(handle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='move';") == "committed",
                   "T-8: 离线 move WAL phase='committed'（confirmed:false 落账）")
        let legacyMoves = try legacyQueue.allItemsPersistent().filter { if case .move = $0.operation { return true }; return false }
        try expect(legacyMoves.isEmpty, "T-8: legacy 队列零 .move（AD-49 R-2A 抑制生效）")
    }

    // ── T-9：Encrypted 文件 move（真实 Masterkey+format，newFileId="file_<新 encName>" 换键）──
    do {
        let vault = "c43vfs-t9-\(UUID().uuidString)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudDrive-c43vfs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let database = VFSDatabase(vaultId: vault, directory: root.appendingPathComponent("vfs"))
        try database.initialize(vaultId: vault, basePath: "/dav")
        let legacyQueue = OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.json"))
        let service = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("sync.json"), vaultId: vault),
            queue: legacyQueue, networkMonitor: MoveWALStubNetwork(),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let sync = SyncManager(service: service)
        let cache = CacheManager(service: CacheService(storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("files")), metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("cache.json")), notifier: CacheNotificationService(vaultId: vault), syncManager: sync, maximumCacheSize: 1024 * 1024))
        let storage = MoveWALStubStorage()
        let key = try VFSEncryption().generateMasterKey().0
        let format = CryptomatorFormat(masterkey: key, storageClient: storage, basePath: "/dav")
        let encrypted = EncryptedVFSProvider(vaultId: vault, cryptomatorFormat: format, storageClient: storage, database: database, syncManager: sync, cacheManager: cache, operationManager: FileOperationTracker())
        let rootDirId = Data()
        let encOld = try format.getEncryptedFileName(name: "old.txt", parentDirId: rootDirId)
        let remoteOld = try format.getFileRemotePath(name: "old.txt", parentDirId: rootDirId).remotePath
        let encNew = try format.getEncryptedFileName(name: "new.txt", parentDirId: rootDirId)
        try database.insertFile(id: "file_\(encOld)", name: "old.txt", parentId: "ROOT", size: 1, encryptedName: encOld, remotePath: remoteOld)
        try sync.updateMetadataPersistent(FileMetadata(fileId: "file_\(encOld)", name: "old.txt", parentId: "ROOT", isDirectory: false, syncStatus: .synced, remotePath: remoteOld, etag: "\"etag-old\""))
        let dbURL = CloudDrivePaths.vaultDirectory(for: vault).appendingPathComponent("sync_v2.db")
        let conn = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
        defer { conn.close() }
        let payloadURL = root.appendingPathComponent("seed.bin")
        try Data("seed".utf8).write(to: payloadURL)
        _ = try SyncGenerationCommitter(syncDatabase: conn, vaultId: vault).commitGeneration(payloadURL: payloadURL, objectId: "file_\(encOld)", parentId: nil, name: "old.txt", isDirectory: false, remotePath: remoteOld, operationType: "createFile", expectedBaseETag: nil, currentETag: "\"etag-old\"")

        _ = try await encrypted.moveItem(itemId: "file_\(encOld)", newParentId: "ROOT", newName: "new.txt")

        let handle = try conn.getHandle()
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id='file_\(encOld)';") == 0,
                   "T-9: Encrypted 旧 object_id 换键清零")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id='file_\(encNew)';") == 1,
                   "T-9: 新 object_id=\"file_<新 encName>\" 行存在（换键语义）")
        try expect(try database.resolveItemIdentifier("file_\(encOld)") == "file_\(encNew)",
                   "T-9: Encrypted 生产换键持久记录旧 ID → 新 ID")
        try expect(try database.stableItemIdentifier(for: "file_\(encNew)") == "file_\(encOld)",
                   "T-9: Encrypted 对外标识保持最初密文键")
        database.close()
        let reopened = VFSDatabase(vaultId: vault, directory: root.appendingPathComponent("vfs"))
        try expect(try reopened.resolveItemIdentifier("file_\(encOld)") == "file_\(encNew)",
                   "T-9: Encrypted 稳定 ID 映射跨数据库重开可用")
    }

    // ── T-10：Direct 目录移动必须持久化根目录及全部子孙的稳定身份 ──
    do {
        let vault = "c43vfs-t10-\(UUID().uuidString)"
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("CloudDrive-c43vfs-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let database = VFSDatabase(vaultId: vault, directory: root.appendingPathComponent("vfs"))
        try database.initialize(vaultId: vault, basePath: "/dav")
        let legacyQueue = OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.json"))
        let service = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("sync.json"), vaultId: vault),
            queue: legacyQueue, networkMonitor: MoveWALStubNetwork(),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let sync = SyncManager(service: service)
        let cache = CacheManager(service: CacheService(storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("files")), metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("cache.json")), notifier: CacheNotificationService(vaultId: vault), syncManager: sync, maximumCacheSize: 1024 * 1024))
        let storage = MoveWALStubStorage()
        let direct = DirectMappingVFSProvider(vaultId: vault, storagePath: "/dav", storageClient: storage, database: database, syncManager: sync, cacheManager: cache, operationManager: FileOperationTracker())
        try database.insertDirectory(id: "/dav/a", name: "a", parentId: "ROOT", encryptedId: "a", remotePath: "/dav/a")
        try database.insertDirectory(id: "/dav/a/sub", name: "sub", parentId: "/dav/a", encryptedId: "sub", remotePath: "/dav/a/sub")
        try database.insertFile(id: "/dav/a/sub/f.txt", name: "f.txt", parentId: "/dav/a/sub", size: 4, encryptedName: "f.txt", remotePath: "/dav/a/sub/f.txt")
        for (id, parent, name, isDirectory) in [("/dav/a", "ROOT", "a", true), ("/dav/a/sub", "/dav/a", "sub", true), ("/dav/a/sub/f.txt", "/dav/a/sub", "f.txt", false)] {
            try sync.updateMetadataPersistent(FileMetadata(fileId: id, name: name, parentId: parent, isDirectory: isDirectory, syncStatus: .synced, remotePath: id))
        }
        let dbURL = CloudDrivePaths.vaultDirectory(for: vault).appendingPathComponent("sync_v2.db")
        let conn = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
        defer { conn.close() }
        let payloadURL = root.appendingPathComponent("seed.bin")
        try Data("seed".utf8).write(to: payloadURL)
        let committer = SyncGenerationCommitter(syncDatabase: conn, vaultId: vault)
        for (id, parent, name, isDirectory) in [("/dav/a", "ROOT", "a", true), ("/dav/a/sub", "/dav/a", "sub", true), ("/dav/a/sub/f.txt", "/dav/a/sub", "f.txt", false)] {
            _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: id, parentId: parent == "ROOT" ? nil : parent,
                name: name, isDirectory: isDirectory, remotePath: id, operationType: isDirectory ? "createDir" : "createFile",
                expectedBaseETag: nil, currentETag: nil)
        }

        do {
            _ = try await direct.moveItem(itemId: "/dav/a", newParentId: "ROOT", newName: "b")
            throw MoveWALVFSFailure.assertion("Unsettled subtree WAL moved")
        } catch StorageError.notSupported(_) {}
        try expect(storage.moveTags.isEmpty, "T-10: pending subtree WAL blocks direct move without remote mutation")
        let seedHandle = try conn.getHandle()
        // Fixture-only acknowledgement: no production data or authority is modified.
        try expect(sqlite3_exec(seedHandle, "UPDATE sync_operations_wal SET phase='succeeded' WHERE vault_id='\(vault)';", nil, nil, nil) == SQLITE_OK,
                   "T-10: test seed commits settled before normal move")
        let moved = try await direct.moveItem(itemId: "/dav/a", newParentId: "ROOT", newName: "b")
        for oldId in ["/dav/a", "/dav/a/sub", "/dav/a/sub/f.txt"] {
            let suffix = String(oldId.dropFirst("/dav/a".count))
            try expect(try database.resolveItemIdentifier(oldId) == moved.id + suffix,
                       "T-10: 目录子树旧 ID 持久解析：\(oldId)")
            try expect(try database.stableItemIdentifier(for: moved.id + suffix) == oldId,
                       "T-10: 目录子树稳定 FP ID 不漂移：\(oldId)")
        }
        database.close()
        let reopened = VFSDatabase(vaultId: vault, directory: root.appendingPathComponent("vfs"))
        try expect(try reopened.resolveItemIdentifier("/dav/a/sub/f.txt") == moved.id + "/sub/f.txt",
                   "T-10: 子孙映射跨数据库重开可用")
        try expect(try reopened.stableItemIdentifier(for: moved.id + "/sub/f.txt") == "/dav/a/sub/f.txt",
                   "T-10: 重开后子孙仍使用最初 FP ID")
    }

    print("[MoveWAL-VFS] All \(checks) checks passed (REQ001-C.4.3)")
}
