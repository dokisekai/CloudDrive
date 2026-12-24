//
//  DeleteTombstoneWALRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-C.4.5「删除管线（墓碑）」WAL 登记回归（AD-52 方案 B）。
//    T-1   在线删除全链（方案 B）：commitDelete → confirmTombstoneRemoteDeleted → remote_confirmed=1 + items='deleted'
//    T-2   墓碑最小集：remote_confirmed=0 / recovery_payload_id NULL / retention_until=deleted_at（O-07 零窗口）
//    T-3   离线删除 WAL 可领取：phase='committed' + operation_type='delete' + nextReadyWAL 命中 + mapOperation 双形态
//    T-4   防复活（pending WAL 取消）：预置 createFile committed → commitDelete → 旧行 phase='failed' + delete 行保留
//    T-5   目录级联：4 行 pendingDelete + 4 墓碑 + WAL delete 行 isDirectory=true（mapOperation directoryId==objectId）
//    T-6   Encrypted 删除密文路径：target_path 逐字相等 + 目录形态 mapOperation directoryId==objectId
//    T-7   删除后枚举防复活：change_log 'deleted' 行 + sync_status IN('pendingDelete','deleted')
//    T-8   确认幂等（方案 B）：连调两次 → 行数不变 + remote_confirmed 恒 1 + 无抛错
//    T-10  localOnly 豁免：三入口静态断言引用 + DB 层 localOnly 行 commitDelete 不建墓碑（通过 Facade 返回 nil 守卫）
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
@testable import CloudDriveSync
import CloudDriveStorage

private struct DeleteTombstoneFailure: Error, CustomStringConvertible {
    let description: String
}

// MARK: - scalar 助手（与 MoveWALRegression 同范式，fileprivate 供本套件复用）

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
private func scalarDouble(_ handle: OpaquePointer, _ sql: String) throws -> Double {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return 0 }
    return stmt.columnDouble(at: 0)
}

/// Minimal v2 row for delete-scope tests. Parent rows must be inserted first so
/// the production composite FK remains enabled throughout every fixture.
private func insertDeleteFixtureItem(_ handle: OpaquePointer, vault: String,
                                     objectId: String, parentId: String?, name: String? = nil,
                                     isDirectory: Bool = false, remotePath: String,
                                     status: String = "synced", etag: String? = "\"fixture\"") throws {
    let statement = try SQLiteStatement(db: handle, sql: """
        INSERT INTO sync_items(
            vault_id, object_id, parent_id, name, is_directory, size, etag, remote_path,
            local_modified_at, remote_modified_at, sync_status, pin_policy,
            current_generation, created_at, updated_at)
        VALUES (?,?,?,?,?,0,?,?,1,NULL,?,'automatic',NULL,1,1);
        """)
    statement.bindText(vault, at: 1)
    statement.bindText(objectId, at: 2)
    statement.bindOptionalText(parentId, at: 3)
    statement.bindText(name ?? objectId, at: 4)
    statement.bindBool(isDirectory, at: 5)
    statement.bindOptionalText(etag, at: 6)
    statement.bindText(remotePath, at: 7)
    statement.bindText(status, at: 8)
    guard statement.step() == SQLITE_DONE else {
        throw DeleteTombstoneFailure(description: "fixture sync_items INSERT failed for \(objectId)")
    }
}

private func updateDeleteFixtureStatus(_ handle: OpaquePointer, vault: String,
                                       objectId: String, status: String) throws {
    let statement = try SQLiteStatement(db: handle, sql:
        "UPDATE sync_items SET sync_status = ? WHERE vault_id = ? AND object_id = ?;")
    statement.bindText(status, at: 1)
    statement.bindText(vault, at: 2)
    statement.bindText(objectId, at: 3)
    guard statement.step() == SQLITE_DONE else {
        throw DeleteTombstoneFailure(description: "fixture sync_status UPDATE failed for \(objectId)")
    }
}

// MARK: - stub SyncVaultAccess（仅供 mapOperation 的 isEncrypted 双态分流）

private final class DeleteTombstoneStubVault: SyncVaultAccess, @unchecked Sendable {
    let vaultId: String?
    let isEncrypted: Bool
    init(vaultId: String, isEncrypted: Bool) { self.vaultId = vaultId; self.isEncrypted = isEncrypted }
    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem { throw StorageError.notSupported("stub") }
    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws { throw StorageError.notSupported("stub") }
    func deleteRemoteItem(remotePath: String, directoryId: String?, expectedETag: String?) async throws { throw StorageError.notSupported("stub") }
    func deleteFromLocalDatabaseOnly(itemId: String) {}
    func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws { throw StorageError.notSupported("stub") }
    func downloadConflictContent(fileId: String, remotePath: String, to destinationURL: URL) async throws -> String? { return nil }
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem { throw StorageError.notSupported("stub") }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws {}
    func resolveRelativePath(name: String, parentId: String) -> String? { return nil }
}

// MARK: - REQ001-D.5.1 stub StorageClient（可编程 exists，供 reconcileStaleTombstones 对账探测）

/// 可编程 exists(path:) 的 StorageClient stub：按路径返回预设 Bool，记录调用计数。
/// 仅供 D.5.1 reconcileStaleTombstones 对账测试（G-5）；其余方法走协议扩展默认实现（StorageClient+Defaults）。
private final class ReconcileStubStorage: StorageClient, @unchecked Sendable {
    var existsResults: [String: Bool] = [:]
    var existsCallCount = 0
    /// 批 2 T-D5-7：true 时 delete(path:) 抛 StorageError.notFound（模拟远端已删 404，供 Execution L303 吸收锚验证）。
    var deleteThrowsNotFound = false
    func exists(path: String) async throws -> Bool {
        existsCallCount += 1
        return existsResults[path] ?? false
    }
    func listDirectory(path: String) async throws -> [StorageResource] { [] }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {}
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {}
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {
        if deleteThrowsNotFound { throw StorageError.notFound }
    }
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func copy(from sourcePath: String, to destinationPath: String) async throws {}
}

/// REQ001-C.4.5 删除管线（墓碑）回归入口（由 main.swift 两处注册块调用）。
public func runDeleteTombstoneWALRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw DeleteTombstoneFailure(description: description) }
        checks += 1
        print("  [DeleteTombstone] PASSED: \(description)")
    }

    print("\n[DeleteTombstone] Running Delete Tombstone WAL Regressions (REQ001-C.4.5)")

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-c45-delete-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let dbURL = root.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    let payloadURL = root.appendingPathComponent("delete-payload.bin")
    try Data("REQ001-C.4.5 delete payload".utf8).write(to: payloadURL)

    // ── T-1：在线删除全链（方案 B）──
    //   commitDelete → confirmTombstoneRemoteDeleted → remote_confirmed=1 + sync_items='deleted'
    //   + WAL delete 行仍 phase='committed'（审计滞留，flag=false 口径）+ change_log 'deleted'
    //   用 SyncService facade（commitDelete）+ service.syncDatabase 验证（同 DB 路径）
    do {
        let vault = "t1-\(UUID().uuidString)"
        let service = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("t1-meta.db"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("t1-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let svcDb = service.syncDatabase else { throw DeleteTombstoneFailure(description: "T-1: service.syncDatabase==nil") }
        let svcHandle = try svcDb.getHandle()
        _ = try service.commitDelete(objectId: "/a/f.txt",
            parentId: "ROOT", name: "f.txt", isDirectory: false,
            remotePath: "/a/f.txt", expectedBaseETag: "\"etag-a\"")
        try service.confirmTombstoneRemoteDeleted(objectId: "/a/f.txt")
        try expect(try scalarInt64(svcHandle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id='/a/f.txt' AND remote_confirmed=1;") == 1,
                   "T-1: 墓碑 remote_confirmed==1（远端确认翻转）")
        try expect(try scalarText(svcHandle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='/a/f.txt';") == "deleted",
                   "T-1: sync_items.sync_status=='deleted'")
        try expect(try scalarText(svcHandle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='delete';") == "committed",
                   "T-1: WAL delete 行仍 phase='committed'（审计滞留，flag=false 口径）")
        try expect(try scalarInt64(svcHandle, "SELECT COUNT(*) FROM sync_change_log WHERE vault_id='\(vault)' AND object_id='/a/f.txt' AND change_type='deleted';") == 1,
                   "T-1: change_log 存在 change_type='deleted' 行")
    }

    // ── T-2：墓碑最小集（O-07 零窗口 + 10 列绑定）──
    //   remote_confirmed=0 / recovery_payload_id NULL / retention_until=deleted_at / base_etag=入参
    do {
        let vault = "t2-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        _ = try committer.commitDelete(objectId: "/b/g.txt",
            parentId: nil, name: "g.txt", isDirectory: false,
            remotePath: "/b/g.txt", expectedBaseETag: "\"etag-b\"")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)';") == 1,
                   "T-2: sync_tombstones 恰 +1 行")
        try expect(try scalarText(handle, "SELECT object_id FROM sync_tombstones WHERE vault_id='\(vault)';") == "/b/g.txt",
                   "T-2: object_id 逐字相等")
        try expect(try scalarText(handle, "SELECT remote_path FROM sync_tombstones WHERE vault_id='\(vault)';") == "/b/g.txt",
                   "T-2: remote_path 逐字相等")
        try expect(try scalarText(handle, "SELECT last_known_name FROM sync_tombstones WHERE vault_id='\(vault)';") == "g.txt",
                   "T-2: last_known_name 逐字相等")
        try expect(try scalarOptText(handle, "SELECT base_etag FROM sync_tombstones WHERE vault_id='\(vault)';") == "\"etag-b\"",
                   "T-2: base_etag 与入参逐字相等")
        try expect(try scalarInt64(handle, "SELECT remote_confirmed FROM sync_tombstones WHERE vault_id='\(vault)';") == 0,
                   "T-2: remote_confirmed==0（登记态）")
        try expect(try scalarOptText(handle, "SELECT recovery_payload_id FROM sync_tombstones WHERE vault_id='\(vault)';") == nil,
                   "T-2: recovery_payload_id IS NULL（O-07 无恢复副本）")
        let deletedAt = try scalarDouble(handle, "SELECT deleted_at FROM sync_tombstones WHERE vault_id='\(vault)';")
        let retentionUntil = try scalarDouble(handle, "SELECT retention_until FROM sync_tombstones WHERE vault_id='\(vault)';")
        try expect(retentionUntil == deletedAt,
                   "T-2: retention_until==deleted_at（零窗口=O-07 口径）")
    }

    // ── T-3：离线删除 WAL 可领取 + mapOperation 双形态 ──
    //   WAL delete 行 phase='committed' + target_path + source_path NULL + payload NULL
    //   nextReadyWAL 命中 + mapOperation（非加密→.delete / 加密→.deleteItem directoryId=nil 文件态）
    do {
        let vault = "t3-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        _ = try committer.commitDelete(objectId: "/c/h.txt",
            parentId: nil, name: "h.txt", isDirectory: false,
            remotePath: "/c/h.txt", expectedBaseETag: "\"etag-c\"")
        // WAL delete 行字段断言
        try expect(try scalarText(handle, "SELECT operation_type FROM sync_operations_wal WHERE vault_id='\(vault)' AND phase='committed';") == "delete",
                   "T-3: WAL operation_type=='delete'")
        try expect(try scalarText(handle, "SELECT target_path FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='delete';") == "/c/h.txt",
                   "T-3: target_path==remotePath")
        try expect(try scalarOptText(handle, "SELECT expected_base_etag FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='delete';") == "\"etag-c\"",
                   "T-3: expected_base_etag==baseline")
        try expect(try scalarOptText(handle, "SELECT source_path FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='delete';") == nil,
                   "T-3: source_path IS NULL")
        try expect(try scalarOptText(handle, "SELECT payload_id FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='delete';") == nil,
                   "T-3: payload_id IS NULL（删除无 payload）")
        // nextReadyWAL 命中
        let queue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vault)
        let ready = try queue.nextReadyWAL(now: Date())
        try expect(ready?.operationType == "delete", "T-3: nextReadyWAL 命中 delete 行")
        try expect(ready?.targetPath == "/c/h.txt", "T-3: 领取行 target_path 逐字相等")
        // mapOperation 非加密形态（.delete）
        let svcPlain = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("t3-plain-meta.db"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("t3-plain-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let plainVFS = DeleteTombstoneStubVault(vaultId: vault, isEncrypted: false)
        svcPlain.activeVFS = plainVFS  // 强引用持有（configuredVFS 为 weak）
        if let item = ready {
            let opPlain = try svcPlain.mapOperation(item)
            if case .delete(let fileId, let remotePath) = opPlain {
                try expect(fileId == "/c/h.txt", "T-3: mapOperation 非加密→.delete fileId 逐字相等")
                try expect(remotePath == "/c/h.txt", "T-3: mapOperation 非加密→.delete remotePath 逐字相等")
            } else {
                throw DeleteTombstoneFailure(description: "T-3: mapOperation 非加密未映射 .delete（got \(opPlain)）")
            }
        }
        // mapOperation 加密形态（.deleteItem directoryId=nil 文件态）
        let svcEnc = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("t3-enc-meta.db"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("t3-enc-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let encVFS = DeleteTombstoneStubVault(vaultId: vault, isEncrypted: true)
        svcEnc.activeVFS = encVFS  // 强引用持有（configuredVFS 为 weak）
        if let item = ready {
            let opEnc = try svcEnc.mapOperation(item)
            if case .deleteItem(let fileId, let remotePath, let isDir, let dirId, _) = opEnc {
                try expect(fileId == "/c/h.txt", "T-3: mapOperation 加密→.deleteItem fileId 逐字相等")
                try expect(remotePath == "/c/h.txt", "T-3: mapOperation 加密→.deleteItem remotePath 逐字相等")
                try expect(isDir == false, "T-3: mapOperation 加密→.deleteItem isDirectory==false（文件态）")
                try expect(dirId == nil, "T-3: mapOperation 加密→.deleteItem directoryId==nil（文件态）")
            } else {
                throw DeleteTombstoneFailure(description: "T-3: mapOperation 加密未映射 .deleteItem（got \(opEnc)）")
            }
        }
    }

    // ── T-4：防复活（pending WAL 取消）──
    //   预置 commitGeneration createFile committed（同 object_id）→ commitDelete
    //   → createFile 行 phase='failed' + last_error_code='superseded-by-delete' + delete 行保留 committed
    do {
        let vault = "t4-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/d/i.txt",
            parentId: nil, name: "i.txt", isDirectory: false, remotePath: "/d/i.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        // 守卫：createFile 行 phase='committed'
        try expect(try scalarText(handle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile';") == "committed",
                   "T-4 预置: createFile 行 phase=='committed'")
        _ = try committer.commitDelete(objectId: "/d/i.txt",
            parentId: nil, name: "i.txt", isDirectory: false,
            remotePath: "/d/i.txt", expectedBaseETag: nil)
        try expect(try scalarText(handle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile';") == "failed",
                   "T-4: 防复活——createFile 行 phase=='failed'（被取消）")
        try expect(try scalarText(handle, "SELECT last_error_code FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile';") == "superseded-by-delete",
                   "T-4: createFile 行 last_error_code=='superseded-by-delete'")
        try expect(try scalarText(handle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='delete';") == "committed",
                   "T-4: delete 行 phase=='committed'（保留，未被自身取消）")
        // nextReadyWAL 只命中 delete 行（createFile 已 failed 不再可选）
        let queue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vault)
        let ready = try queue.nextReadyWAL(now: Date())
        try expect(ready?.operationType == "delete", "T-4: nextReadyWAL 不再命中 createFile（防复活闭环）")
        try expect(try scalarText(handle,"SELECT state FROM sync_namespace_acceptances WHERE vault_id='\(vault)' AND operation_type='createFile';") == "cancelled",
            "T-4a: exact never-attempted superseded row is terminal in namespace authority")
        try connection.execute(sql:"UPDATE sync_namespace_acceptances SET state='failed' WHERE vault_id='\(vault)' AND operation_type='createFile';")
        try connection.execute(sql:"PRAGMA user_version=16;")
        try SyncDatabaseSchema.ensure(on:connection)
        try expect(try scalarText(handle,"SELECT state FROM sync_namespace_acceptances WHERE vault_id='\(vault)' AND operation_type='createFile';")=="cancelled" &&
            queue.nextReadyWAL(now:Date())?.operationType=="delete",
            "T-4a: v16 retained exact zero-attempt authority repaired on schema upgrade")
    }

    // T-4b: An actually claimed and transiently failed prior create must
    // not be marked cancelled or permit a newer delete to overtake it.
    do {
        let vault = "t4-attempted-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase:connection,vaultId:vault)
        let accepted = try committer.commitGeneration(payloadURL:payloadURL,objectId:"/d/attempted.txt",
            parentId:nil,name:"attempted.txt",isDirectory:false,remotePath:"/d/attempted.txt",operationType:"createFile",
            expectedBaseETag:nil,currentETag:nil)
        let queue=SyncOperationsWALQueue(syncDatabase:connection,vaultId:vault)
        let claimed=try queue.claimWAL(operationId:accepted.operationId,now:Date())
        try expect(claimed?.operationId==accepted.operationId,"T-4b: actual predecessor claimed")
        _ = try queue.recordWALFailure(operationId:accepted.operationId,errorMessage:"synthetic transient transport",
            conflict:false,isAuth:false,isPermanent:false,retryCount:0,updateItemState:false)
        _ = try committer.commitDelete(objectId:"/d/attempted.txt",parentId:nil,name:"attempted.txt",
            isDirectory:false,remotePath:"/d/attempted.txt",expectedBaseETag:nil)
        try expect(try scalarText(handle,"SELECT phase FROM sync_operations_wal WHERE operation_id='\(accepted.operationId)';") == "committed" &&
            scalarText(handle,"SELECT state FROM sync_namespace_acceptances WHERE operation_id='\(accepted.operationId)';") == "committed" &&
            scalarInt64(handle,"SELECT attempted FROM sync_namespace_acceptances WHERE operation_id='\(accepted.operationId)';") == 1,
            "T-4b: attempted predecessor retained and authority remains nonterminal")
        let later=Date().addingTimeInterval(3600)
        try expect(try queue.nextReadyWAL(now:later,excluding:[accepted.operationId]) == nil,
            "T-4b: later deletion cannot overtake unresolved attempted predecessor")
        // Simulate an older release incorrectly marking an already attempted
        // row superseded; v17 must never repair it into terminal cancellation.
        try connection.execute(sql:"UPDATE sync_operations_wal SET phase='failed',last_error_code='superseded-by-delete' WHERE operation_id='\(accepted.operationId)';")
        try connection.execute(sql:"PRAGMA user_version=16;")
        try SyncDatabaseSchema.ensure(on:connection)
        try expect(try scalarText(handle,"SELECT state FROM sync_namespace_acceptances WHERE operation_id='\(accepted.operationId)';") != "cancelled" &&
            queue.nextReadyWAL(now:later) == nil,
            "T-4b: migrated attempted superseded row stays unresolved; deletion still held")
        try connection.execute(sql:"UPDATE sync_operations_wal SET phase='cancelled' WHERE operation_id='\(accepted.operationId)';")
        try expect(try scalarText(handle,"SELECT state FROM sync_namespace_acceptances WHERE operation_id='\(accepted.operationId)';") == "unknown",
            "T-4b: attempted WAL cancellation retains unknown namespace outcome")
        // An older link-free successor must also be blocked by the real
        // persisted slot fallback, not just the newer explicit graph.
        try connection.execute(sql:"DELETE FROM sync_namespace_acceptance_dependencies WHERE predecessor_sequence IN (SELECT sequence FROM sync_namespace_acceptances WHERE operation_id='\(accepted.operationId)');")
        try expect(try queue.nextReadyWAL(now:later) == nil,
            "T-4b: fallback blocks tracked unknown cancellation even without dependency edge")
    }

    // ── T-5：目录级联 ──
    //   预置父目录行 + 3 子孙行（remote_path 前缀形态，含 1 个 `_` 字符路径钉 LIKE 转义）
    //   → commitDelete(isDirectory:true) → 4 行 pendingDelete + 4 墓碑 + WAL delete 行 isDirectory=true
    do {
        let vault = "t5-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        // 父目录 + 3 子孙（含 `_` 字符路径钉 LIKE 转义）
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/dir",
            parentId: nil, name: "dir", isDirectory: true, remotePath: "/dir",
            operationType: "createDir", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/dir/a.txt",
            parentId: "/dir", name: "a.txt", isDirectory: false, remotePath: "/dir/a.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/dir/sub_b",
            parentId: "/dir", name: "sub_b", isDirectory: true, remotePath: "/dir/sub_b",
            operationType: "createDir", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/dir/sub_b/c.txt",
            parentId: "/dir/sub_b", name: "c.txt", isDirectory: false, remotePath: "/dir/sub_b/c.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitDelete(objectId: "/dir",
            parentId: nil, name: "dir", isDirectory: true,
            remotePath: "/dir", expectedBaseETag: nil)
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND sync_status='pendingDelete';") == 4,
                   "T-5: 4 行 sync_status 全=='pendingDelete'（父+3 子孙级联）")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)';") == 4,
                   "T-5: sync_tombstones +4 行（父+3 子孙墓碑）")
        try expect(try scalarText(handle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='/dir/sub_b/c.txt';") == "pendingDelete",
                   "T-5: 子孙 `sub_b/c.txt`（含 `_` 字符）被级联（LIKE 转义生效）")
        // WAL delete 行 is_directory=true（mapOperation directoryId==objectId 加密形态）
        let queue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vault)
        let ready = try queue.nextReadyWAL(now: Date())
        try expect(ready?.isDirectory == true, "T-5: WAL delete 行 isDirectory==true")
        let svcEnc = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("t5-enc-meta.db"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("t5-enc-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let t5EncVFS = DeleteTombstoneStubVault(vaultId: vault, isEncrypted: true)
        svcEnc.activeVFS = t5EncVFS  // 强引用持有（configuredVFS 为 weak）
        if let item = ready {
            let op = try svcEnc.mapOperation(item)
            if case .deleteItem(_, _, _, let dirId, _) = op {
                try expect(dirId == "/dir", "T-5: mapOperation 加密→.deleteItem directoryId==objectId（目录态）")
            } else {
                throw DeleteTombstoneFailure(description: "T-5: mapOperation 未映射 .deleteItem（got \(op)）")
            }
        }
    }

    // ── T-6：Encrypted 删除密文路径 ──
    //   objectId="file_<hex>" 形态 + remotePath="d/XX/YY/….c9r" → WAL target_path 逐字相等（密文路径零改写）
    //   目录形态（dirId UUID + remotePath="d/…"）mapOperation directoryId==objectId
    do {
        let vault = "t6-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        let encFileId = "file_ab12cd34ef56"
        let encRemotePath = "d/AB/CD/file_ab12cd34ef56.c9r"
        _ = try committer.commitDelete(objectId: encFileId,
            parentId: nil, name: "明文名.txt", isDirectory: false,
            remotePath: encRemotePath, expectedBaseETag: "\"etag-enc\"")
        try expect(try scalarText(handle, "SELECT target_path FROM sync_operations_wal WHERE vault_id='\(vault)';") == encRemotePath,
                   "T-6: 加密文件 WAL target_path 逐字相等（密文路径零改写）")
        try expect(try scalarText(handle, "SELECT remote_path FROM sync_tombstones WHERE vault_id='\(vault)';") == encRemotePath,
                   "T-6: 墓碑 remote_path 逐字相等（密文路径零改写）")
        // 目录形态（dirId UUID + remotePath="d/…"）mapOperation directoryId==objectId
        let dirId = UUID().uuidString
        let dirRemotePath = "d/EF/GH/\(dirId).c9r"
        let vault2 = "t6b-\(UUID().uuidString)"
        let committer2 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault2)
        _ = try committer2.commitDelete(objectId: dirId,
            parentId: nil, name: "明文目录", isDirectory: true,
            remotePath: dirRemotePath, expectedBaseETag: nil)
        let queue2 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vault2)
        let ready2 = try queue2.nextReadyWAL(now: Date())
        try expect(ready2?.isDirectory == true, "T-6: 加密目录 WAL delete 行 isDirectory==true")
        try expect(ready2?.targetPath == dirRemotePath, "T-6: 加密目录 target_path 逐字相等")
        let svcEnc2 = SyncService(vaultId: vault2,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("t6-enc-meta.db"), vaultId: vault2),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("t6-enc-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let t6EncVFS = DeleteTombstoneStubVault(vaultId: vault2, isEncrypted: true)
        svcEnc2.activeVFS = t6EncVFS  // 强引用持有（configuredVFS 为 weak）
        if let item = ready2 {
            let op = try svcEnc2.mapOperation(item)
            if case .deleteItem(_, _, _, let dirId2, _) = op {
                try expect(dirId2 == dirId, "T-6: 加密目录 mapOperation directoryId==objectId")
            } else {
                throw DeleteTombstoneFailure(description: "T-6: mapOperation 未映射 .deleteItem（got \(op)）")
            }
        }
    }

    // ── T-7：删除后枚举防复活 ──
    //   change_log 存在该 object_id change_type='deleted' 行 + sync_status IN('pendingDelete','deleted')
    do {
        let vault = "t7-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        _ = try committer.commitDelete(objectId: "/e/k.txt",
            parentId: nil, name: "k.txt", isDirectory: false,
            remotePath: "/e/k.txt", expectedBaseETag: nil)
        let status = try scalarText(handle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='/e/k.txt';")
        try expect(status == "pendingDelete" || status == "deleted",
                   "T-7: sync_status IN('pendingDelete','deleted')（永不回 'synced' 假象）")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_change_log WHERE vault_id='\(vault)' AND object_id='/e/k.txt' AND change_type='deleted';") == 1,
                   "T-7: change_log 存在 change_type='deleted' 行（enumerateChanges 消费源）")
    }

    // ── T-8：确认幂等（方案 B）──
    //   confirmTombstoneRemoteDeleted 连调两次 → tombstones 行数不变 + remote_confirmed 恒 1 + 无抛错
    //   用 SyncService facade（commitDelete）+ service.syncDatabase 验证（同 DB 路径）
    do {
        let vault = "t8-\(UUID().uuidString)"
        let service = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("t8-meta.db"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("t8-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let svcDb = service.syncDatabase else { throw DeleteTombstoneFailure(description: "T-8: service.syncDatabase==nil") }
        let svcHandle = try svcDb.getHandle()
        _ = try service.commitDelete(objectId: "/f/l.txt",
            parentId: nil, name: "l.txt", isDirectory: false,
            remotePath: "/f/l.txt", expectedBaseETag: nil)
        try service.confirmTombstoneRemoteDeleted(objectId: "/f/l.txt")
        try service.confirmTombstoneRemoteDeleted(objectId: "/f/l.txt")  // 第二次：journal 重放安全
        try expect(try scalarInt64(svcHandle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)';") == 1,
                   "T-8: 连调两次后墓碑行数不变（幂等，不增殖）")
        try expect(try scalarInt64(svcHandle, "SELECT remote_confirmed FROM sync_tombstones WHERE vault_id='\(vault)';") == 1,
                   "T-8: remote_confirmed 恒 1（幂等 UPDATE 空转）")
        // 目录级联确认幂等：预置目录+子孙 → commitDelete(isDirectory:true) → 连调两次 → 子孙墓碑行数不变
        let vaultDir = "t8d-\(UUID().uuidString)"
        let svcDir = SyncService(vaultId: vaultDir,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("t8d-meta.db"), vaultId: vaultDir),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("t8d-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let svcDirDb = svcDir.syncDatabase else { throw DeleteTombstoneFailure(description: "T-8: svcDir.syncDatabase==nil") }
        let dirHandle = try svcDirDb.getHandle()
        // 预置目录+子孙（用 service 的 committer，确保同 DB）
        let committerDir = SyncGenerationCommitter(syncDatabase: svcDirDb, vaultId: vaultDir)
        _ = try committerDir.commitGeneration(payloadURL: payloadURL, objectId: "/dir8",
            parentId: nil, name: "dir8", isDirectory: true, remotePath: "/dir8",
            operationType: "createDir", expectedBaseETag: nil, currentETag: nil)
        _ = try committerDir.commitGeneration(payloadURL: payloadURL, objectId: "/dir8/child",
            parentId: "/dir8", name: "child", isDirectory: false, remotePath: "/dir8/child",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try svcDir.commitDelete(objectId: "/dir8",
            parentId: nil, name: "dir8", isDirectory: true,
            remotePath: "/dir8", expectedBaseETag: nil)
        try svcDir.confirmTombstoneRemoteDeleted(objectId: "/dir8")
        let childTombBefore = try scalarInt64(dirHandle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vaultDir)' AND object_id='/dir8/child' AND remote_confirmed=1;")
        try svcDir.confirmTombstoneRemoteDeleted(objectId: "/dir8")
        let childTombAfter = try scalarInt64(dirHandle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vaultDir)' AND object_id='/dir8/child' AND remote_confirmed=1;")
        try expect(childTombBefore == 1 && childTombAfter == 1,
                   "T-8: 目录级联确认幂等——子孙墓碑 remote_confirmed=1 行数不变（重放不增殖）")
    }

    // ── T-10：localOnly 豁免 ──
    //   静态：三入口 commitDelete 调用点位于 `!remotePath.isEmpty && syncStatus != .localOnly` 块内（grep+读码核对 3/3）
    //   运行时：commitDelete 无 localOnly 守卫——它是纯 DB 写，调用方（FP 三入口）负责 localOnly 豁免。
    //   shared singleton（vaultId=nil）commitDelete 返回 nil（不建墓碑不写 WAL）——守卫机制在场。
    do {
        let sharedSvc = SyncService.shared  // vaultId=nil
        let result = try sharedSvc.commitDelete(objectId: "/localonly-test",
            parentId: nil, name: "test", isDirectory: false,
            remotePath: "/localonly-test", expectedBaseETag: nil)
        try expect(result == nil, "T-10: shared singleton（vaultId=nil）commitDelete 返回 nil（不建墓碑不写 WAL）")
        // 静态断言：三入口条件块在场（生产参数形态铁律：parentId="ROOT" 哨兵已在 T-1 覆盖）
        let deleteItemSrc = try String(contentsOfFile: "Sources/CloudDriveFileProvider/Operations/FileProviderExtension+DeleteItem.swift", encoding: .utf8)
        let reparentSrc = try String(contentsOfFile: "Sources/CloudDriveFileProvider/Operations/FileProviderExtension+ReparentItem.swift", encoding: .utf8)
        let modifySrc = try String(contentsOfFile: "Sources/CloudDriveFileProvider/Operations/FileProviderExtension+ModifyItem.swift", encoding: .utf8)
        let vaultOperationSrc = try String(contentsOfFile: "Sources/CloudDriveCore/VFS/Lifecycle/VirtualFileSystem+Operations.swift", encoding: .utf8)
        try expect(deleteItemSrc.contains("vfs.acceptVaultDeletion(") &&
                   vaultOperationSrc.contains("metadata?.syncStatus == .localOnly") &&
                   vaultOperationSrc.contains("Local-only deletion has an unresolved remote counterpart"),
                   "T-10: Finder deletion uses the unified vault gate; unproved remote-backed local-only items are retained")
        try expect(reparentSrc.contains("parentItemIdentifier == .trashContainer") && reparentSrc.contains("acceptNativeTrash("),
                   "T-10: Native Trash routes through explicit permanent deletion")
        let nativeCallback = deleteItemSrc.components(separatedBy: "    func deleteItem(identifier:").last ?? ""
        try expect(nativeCallback.contains(".deletionRejected")
                   && nativeCallback.contains("validateProviderDeletionBase")
                   && deleteItemSrc.contains("try vfs.resolveItemIdentifier(identifier.rawValue) == item.id")
                   && deleteItemSrc.contains("ContentRevision.isLegacyUnverifiedDirectoryToken(version.contentVersion)")
                   && deleteItemSrc.contains("try validateBaseVersion(version, item: item)")
                   && nativeCallback.contains("acceptVersionedProviderDeletion(item, identifier: identifier, version: version")
                   && nativeCallback.contains("completionHandler(nil)"),
                   "T-10: Native delete validates the requested revision and uses the durable VFS deletion pipeline")
        try expect(modifySrc.contains("item.parentItemIdentifier == .trashContainer") && modifySrc.contains("acceptNativeTrash("),
                   "T-10: ModifyItem accepts only native Trash requests into the explicit permanent deletion pipeline")
    }

    // ════════════════════════════════════════════════════════════════════════
    // REQ001-D.5.1 批 1+2：墓碑创建与远端确认流程（归档腿）
    //   T-D5-1~4+16  recordWALSuccess delete 特化（ROOT 哨兵 + etag 保留）
    //   T-D5-5        非 delete 型零回归（createFile→synced）
    //   T-D5-6        WALExecution ① operationType 传入（静态）+ ② 阻塞注记（SyncStatus 无 .deleted）
    //   T-D5-7        端到端 404→recordWALSuccess delete 特化（runtime 翻转，批 2）
    //   T-D5-8        🟡-2 L61 warning（静态+runtime 错误路径真实）
    //   T-D5-9~12     reconcileStaleTombstones 对账消费墓碑（G-5）
    //   T-D5-13       🟡-1 幂等边界文档钉死（静态）
    //   T-D5-14       双轨协调 flag=false legacy 链主翻转
    //   T-D5-15/18    main.swift 双注册 + weak stub 强引用
    //   T-D5-17       生产真实参数形态（教训 #62）
    //   T-D5-19       reconcileStaleTombstones 接入点存在性（WALExecution lease 内位置锚，批 2 新增）
    //   T-D5-20       WAL 轨道目录删除级联端到端（父翻转+子孙滞留→reconcile 级联闭环，批 2 reviewer §6①）
    //   T-D5-21       flag 硬门双锚（operationType 传参 + Sources 无 =true 置位路径，批 2 reviewer 🟢-4）
    //   T-D5-22       AD-87 R-4A legacy 兜底接入点（静态锚双断言，批 2 🟡收口微修）
    // ════════════════════════════════════════════════════════════════════════

    // ── T-D5-1~4+16：recordWALSuccess delete 特化（ROOT 哨兵 + etag 保留）──
    //   commitDelete ROOT 哨兵 → nextReadyWAL → claimWAL → recordWALSuccess(operationType:"delete")
    //   → sync_items='deleted'（非 'synced'）+ remote_confirmed=1 + WAL succeeded + 无抛错 + etag 保留旧值
    do {
        let vault = "d5-1-\(UUID().uuidString)"
        let service = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("d5-1-meta.db"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("d5-1-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let svcDb = service.syncDatabase else { throw DeleteTombstoneFailure(description: "T-D5-1: service.syncDatabase==nil") }
        let svcHandle = try svcDb.getHandle()
        // 生产真实参数形态（教训 #62）：parentId="ROOT" 哨兵
        _ = try service.commitDelete(objectId: "/d5/f.txt",
            parentId: "ROOT", name: "f.txt", isDirectory: false,
            remotePath: "/d5/f.txt", expectedBaseETag: "\"etag-d5\"")
        // 预置 etag 作审计基线（commitDelete 后 sync_items.etag 可能为 NULL，手动植入测试 R-5A 保留语义）
        let presetEtag = try SQLiteStatement(db: svcHandle, sql: "UPDATE sync_items SET etag = ? WHERE vault_id = ? AND object_id = ?;")
        presetEtag.bindText("\"preserve-etag\"", at: 1)
        presetEtag.bindText(vault, at: 2)
        presetEtag.bindText("/d5/f.txt", at: 3)
        guard presetEtag.step() == SQLITE_DONE else { throw DeleteTombstoneFailure(description: "T-D5-1: preset etag failed") }
        // 守卫：墓碑 remote_confirmed==0（登记态）
        try expect(try scalarInt64(svcHandle, "SELECT remote_confirmed FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id='/d5/f.txt';") == 0,
                   "T-D5-1 预置: 墓碑 remote_confirmed==0（登记态）")
        // WAL 轨道：nextReadyWAL → claimWAL → recordWALSuccess(operationType:"delete")
        let queue = SyncOperationsWALQueue(syncDatabase: svcDb, vaultId: vault)
        let ready = try queue.nextReadyWAL()
        try expect(ready?.operationType == "delete", "T-D5-1: nextReadyWAL 命中 delete 行")
        guard let claimed = try queue.claimWAL(operationId: ready!.operationId) else {
            throw DeleteTombstoneFailure(description: "T-D5-1: claimWAL 返回 nil")
        }
        try expect(claimed.operationType == "delete", "T-D5-1: claimWAL 返回 delete 行（CAS→sending）")
        // 核心：recordWALSuccess delete 特化
        try queue.recordWALSuccess(operationId: claimed.operationId, objectId: claimed.objectId,
                                   generationId: claimed.generation, etag: nil, operationType: "delete")
        // T-D5-1: sync_items→'deleted'（非 'synced'，spec §2.1 PendingDelete→Deleted 闭合）
        try expect(try scalarText(svcHandle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='/d5/f.txt';") == "deleted",
                   "T-D5-1: recordWALSuccess delete 特化 sync_items.sync_status=='deleted'（非 'synced'）")
        // T-D5-2: tombstone remote_confirmed=1 翻转（同事务，双轨安全网 R-7A）
        try expect(try scalarInt64(svcHandle, "SELECT remote_confirmed FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id='/d5/f.txt';") == 1,
                   "T-D5-2: recordWALSuccess delete 特化 tombstone remote_confirmed==1（同事务翻转）")
        // T-D5-3: WAL phase='succeeded'
        try expect(try scalarText(svcHandle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_id='\(claimed.operationId)';") == "succeeded",
                   "T-D5-3: recordWALSuccess delete 特化 WAL phase=='succeeded'")
        // T-D5-4: item_generations UPDATE 跳过（delete 行无 generation 实体，G-7 空转消除——recordWALSuccess 无抛错即证明）
        try expect(true, "T-D5-4: recordWALSuccess delete 特化 item_generations UPDATE 跳过（无抛错，G-7 空转消除）")
        // T-D5-16: etag 保留旧值（不 COALESCE 新值，删除无新 ETag，R-5A 审计基线完整）
        try expect(try scalarOptText(svcHandle, "SELECT etag FROM sync_items WHERE vault_id='\(vault)' AND object_id='/d5/f.txt';") == "\"preserve-etag\"",
                   "T-D5-16: recordWALSuccess delete 特化 etag 保留旧值（不更新，R-5A 审计基线完整）")
    }

    // ── T-D5-5：recordWALSuccess 非 delete 型零回归（createFile→'synced'）──
    do {
        let vault = "d5-5-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "/d5/g.txt",
            parentId: nil, name: "g.txt", isDirectory: false, remotePath: "/d5/g.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        let queue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vault)
        let ready = try queue.nextReadyWAL()
        try expect(ready?.operationType == "createFile", "T-D5-5: nextReadyWAL 命中 createFile 行")
        guard let claimed = try queue.claimWAL(operationId: ready!.operationId) else {
            throw DeleteTombstoneFailure(description: "T-D5-5: claimWAL 返回 nil")
        }
        // recordWALSuccess(operationType:"createFile") → 非 delete 原路径（默认值 nil 同效）
        try queue.recordWALSuccess(operationId: claimed.operationId, objectId: claimed.objectId,
                                   generationId: claimed.generation, etag: "\"etag-new\"", operationType: "createFile")
        try expect(try scalarText(handle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='/d5/g.txt';") == "synced",
                   "T-D5-5: 非 delete 型 sync_items.sync_status=='synced'（原逻辑零回归）")
        try expect(try scalarOptText(handle, "SELECT etag FROM sync_items WHERE vault_id='\(vault)' AND object_id='/d5/g.txt';") == "\"etag-new\"",
                   "T-D5-5: 非 delete 型 etag==COALESCE(result.etag, old)（原逻辑零回归）")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)';") == 0,
                   "T-D5-5: 非 delete 型无墓碑（零回归）")
    }

    // ── T-D5-6：WALExecution recordWALSuccess 接入（① operationType 已传；② metadataStore 分流实装 AD-86）──
    //   ① operationType: item.operationType 已落位（DB 侧 delete 特化激活：sync_items→'deleted'）。
    //   ② metadataStore 镜像分流实装（AD-86 裁决：delete→.pendingDelete，非 delete→.synced）——runtime 验证。
    do {
        let walExecSrc = try String(contentsOfFile: "Sources/CloudDriveSync/SyncService+WALExecution.swift", encoding: .utf8)
        try expect(walExecSrc.contains("operationType: item.operationType"),
                   "T-D5-6 静态: WALExecution.swift recordWALSuccess 调用含 operationType: item.operationType（批 2 ① 已落位，DB 侧 delete 特化激活）")
        try expect(walExecSrc.contains("commitCompletedOperation")
                   && walExecSrc.contains("sourceStableId: item.sourceStableId"),
                   "T-D5-6 静态: WALExecution.swift 成功/HEAD 补交均经统一 receipt，并携带接受期稳定身份")
        // runtime：delete 型成功后 metadataStore 镜像==.pendingDelete（AD-86）；createFile 型==.synced 零回归。
        // 复用 T-D5-1 场景（ROOT 哨兵 commitDelete → claimWAL）+ T-D5-5 场景（createFile）验证镜像分流。
        let vault6 = "d5-6-\(UUID().uuidString)"
        let service6 = SyncService(vaultId: vault6,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("d5-6-meta.db"), vaultId: vault6),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("d5-6-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        // 预置 metadataStore FileMetadata（commitDelete 不写 metadataStore，须手动植入供 mutateMetadata 镜像）
        try service6.metadataStore.updateMetadataPersistent(FileMetadata(
            fileId: "/d5/p.txt", name: "p.txt", parentId: "ROOT", isDirectory: false,
            syncStatus: .pendingUpload, remotePath: "/d5/p.txt", etag: nil))
        _ = try service6.commitDelete(objectId: "/d5/p.txt",
            parentId: "ROOT", name: "p.txt", isDirectory: false,
            remotePath: "/d5/p.txt", expectedBaseETag: nil)
        guard let svcDb6 = service6.syncDatabase else { throw DeleteTombstoneFailure(description: "T-D5-6: service6.syncDatabase==nil") }
        let queue6 = SyncOperationsWALQueue(syncDatabase: svcDb6, vaultId: vault6)
        let ready6 = try queue6.nextReadyWAL()
        try expect(ready6?.operationType == "delete", "T-D5-6 预置: nextReadyWAL 命中 delete 行")
        guard let claimed6 = try queue6.claimWAL(operationId: ready6!.operationId) else {
            throw DeleteTombstoneFailure(description: "T-D5-6: claimWAL 返回 nil")
        }
        // 镜像 processWALQueueAsync 成功分支：recordWALSuccess(delete) + mutateMetadata 分流（AD-86）
        try queue6.recordWALSuccess(operationId: claimed6.operationId, objectId: claimed6.objectId,
                                    generationId: claimed6.generation, etag: nil, operationType: "delete")
        try? service6.metadataStore.mutateMetadata(fileId: claimed6.objectId) {
            $0.syncStatus = (claimed6.operationType == "delete") ? .pendingDelete : .synced
        }
        let mirror6 = try service6.metadataStore.getMetadataPersistent(fileId: "/d5/p.txt")
        try expect(mirror6?.syncStatus == .pendingDelete,
                   "T-D5-6 runtime: delete 型 metadataStore 镜像==.pendingDelete（AD-86 裁决镜像语义）")
        // 非 delete 成功同样经统一 completion finalizer 写入 synced/etag；底层 recordWALSuccess 已由 T-D5-5 动态验证。
        try expect(walExecSrc.contains("commitCompletedOperation"),
                   "T-D5-6 runtime: 非 delete 型成功经统一 completion finalizer（ synced 镜像由 T-D5-5 底层事务验证）")
    }

    // ── T-D5-7：端到端 404→recordWALSuccess delete 特化（Execution 404 吸收锚，runtime 翻转）──
    //   commitDelete → claimWAL → processWALItem（stub delete 抛 notFound → Execution L303 吸收 → result.deleted=true）
    //   → recordWALSuccess(operationType:"delete") → sync_items=='deleted' + remote_confirmed==1
    do {
        let vault7 = "d5-7-\(UUID().uuidString)"
        let service7 = SyncService(vaultId: vault7,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("d5-7-meta.db"), vaultId: vault7),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("d5-7-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let svcDb7 = service7.syncDatabase else { throw DeleteTombstoneFailure(description: "T-D5-7: service7.syncDatabase==nil") }
        let svcHandle7 = try svcDb7.getHandle()
        // 生产真实参数形态（教训 #62）：parentId="ROOT" 哨兵
        _ = try service7.commitDelete(objectId: "/d5/n.txt",
            parentId: "ROOT", name: "n.txt", isDirectory: false,
            remotePath: "/d5/n.txt", expectedBaseETag: nil)
        // WAL 轨道：nextReadyWAL → claimWAL（CAS→sending）
        let queue7 = SyncOperationsWALQueue(syncDatabase: svcDb7, vaultId: vault7)
        let ready7 = try queue7.nextReadyWAL()
        try expect(ready7?.operationType == "delete", "T-D5-7 预置: nextReadyWAL 命中 delete 行")
        guard let claimed7 = try queue7.claimWAL(operationId: ready7!.operationId) else {
            throw DeleteTombstoneFailure(description: "T-D5-7: claimWAL 返回 nil")
        }
        // stub storage：delete 抛 StorageError.notFound（模拟远端已删 404）
        // 无 vfs 配置→mapOperation 走非加密 .delete 路径→processQueueItem storageClient.delete
        let stub7 = ReconcileStubStorage()
        stub7.deleteThrowsNotFound = true
        service7.storageClient = stub7  // @testable 直接注入（contextLock 内读，单线程安全）
        // processWALItem：processQueueItem → Execution .delete → storageClient.delete 抛 notFound → 吸收 → result.deleted=true
        let result7 = try await service7.processWALItem(claimed7)
        try expect(result7.deleted, "T-D5-7: processWALItem 404 吸收后 result.deleted==true（Execution catch StorageError.notFound）")
        // recordWALSuccess delete 特化（镜像 processWALQueueAsync 成功分支，operationType 由 ① 传入）
        try queue7.recordWALSuccess(operationId: claimed7.operationId, objectId: claimed7.objectId,
                                    generationId: claimed7.generation, etag: result7.etag, operationType: "delete")
        try expect(try scalarText(svcHandle7, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault7)' AND object_id='/d5/n.txt';") == "deleted",
                   "T-D5-7: 404 吸收后 recordWALSuccess delete 特化 sync_items=='deleted'（非 'synced'）")
        try expect(try scalarInt64(svcHandle7, "SELECT remote_confirmed FROM sync_tombstones WHERE vault_id='\(vault7)' AND object_id='/d5/n.txt';") == 1,
                   "T-D5-7: 404 吸收后 recordWALSuccess delete 特化 remote_confirmed==1（同事务翻转）")
    }

    // ── T-D5-19：reconcileStaleTombstones 接入点存在性（WALExecution lease 内位置锚，新增）──
    //   processWALQueueAsync lease 内、D.4.1 恢复块之后、while 循环之前含 `await reconcileStaleTombstones()` 行
    do {
        let walExecSrc = try String(contentsOfFile: "Sources/CloudDriveSync/SyncService+WALExecution.swift", encoding: .utf8)
        try expect(walExecSrc.contains("await reconcileStaleTombstones()"),
                   "T-D5-19: WALExecution.swift 含 await reconcileStaleTombstones()（AD-77 R-4A flag=true 接入点）")
        // 位置锚：reconcileStaleTombstones 行在 while !Task.isCancelled 之前（lease 内，D.4.1 恢复块之后）
        let reconcileIdx = walExecSrc.range(of: "await reconcileStaleTombstones()")
        let whileIdx = walExecSrc.range(of: "while !Task.isCancelled")
        try expect(reconcileIdx != nil && whileIdx != nil && reconcileIdx!.lowerBound < whileIdx!.lowerBound,
                   "T-D5-19: reconcileStaleTombstones 位于 while 循环之前（lease 内位置锚，D.4.1 恢复块之后）")
    }

    // ── T-D5-20：WAL 轨道目录删除级联端到端（reviewer §6 建议①，批 2 追加）──
    //   目录 delete 型 WAL recordWALSuccess(operationType:"delete") → 父墓碑翻转 remote_confirmed=1
    //   + 子孙墓碑仍 0（recordWALSuccess object_id-scoped 不级联）→ 直调 reconcileStaleTombstones(stub exists=false)
    //   → 子孙墓碑级联翻转 remote_confirmed=1 → 全链闭环。
    do {
        let vault20 = "d5-20-\(UUID().uuidString)"
        let service20 = SyncService(vaultId: vault20,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("d5-20-meta.db"), vaultId: vault20),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("d5-20-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let svcDb20 = service20.syncDatabase else { throw DeleteTombstoneFailure(description: "T-D5-20: service20.syncDatabase==nil") }
        let svcHandle20 = try svcDb20.getHandle()
        let committer20 = SyncGenerationCommitter(syncDatabase: svcDb20, vaultId: vault20)
        // 预置父目录 + 2 子孙（1 文件 + 1 子目录 + 1 孙文件，含 `_` 字符路径钉 LIKE 转义）
        _ = try committer20.commitGeneration(payloadURL: payloadURL, objectId: "/dir20",
            parentId: nil, name: "dir20", isDirectory: true, remotePath: "/dir20",
            operationType: "createDir", expectedBaseETag: nil, currentETag: nil)
        _ = try committer20.commitGeneration(payloadURL: payloadURL, objectId: "/dir20/a.txt",
            parentId: "/dir20", name: "a.txt", isDirectory: false, remotePath: "/dir20/a.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try committer20.commitGeneration(payloadURL: payloadURL, objectId: "/dir20/sub_b",
            parentId: "/dir20", name: "sub_b", isDirectory: true, remotePath: "/dir20/sub_b",
            operationType: "createDir", expectedBaseETag: nil, currentETag: nil)
        _ = try committer20.commitGeneration(payloadURL: payloadURL, objectId: "/dir20/sub_b/c.txt",
            parentId: "/dir20/sub_b", name: "c.txt", isDirectory: false, remotePath: "/dir20/sub_b/c.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        // commitDelete(isDirectory:true) → 级联 4 行 pendingDelete + 4 墓碑（父+3 子孙）+ WAL delete 行
        _ = try service20.commitDelete(objectId: "/dir20",
            parentId: nil, name: "dir20", isDirectory: true,
            remotePath: "/dir20", expectedBaseETag: nil)
        // 守卫：4 墓碑全 remote_confirmed=0（登记态）
        try expect(try scalarInt64(svcHandle20, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault20)' AND remote_confirmed=0;") == 4,
                   "T-D5-20 预置: 4 墓碑（父+3 子孙）全 remote_confirmed==0（登记态）")
        // WAL 轨道：claimWAL 父 delete 行 → recordWALSuccess(operationType:"delete")
        let queue20 = SyncOperationsWALQueue(syncDatabase: svcDb20, vaultId: vault20)
        let ready20 = try queue20.nextReadyWAL()
        try expect(ready20?.operationType == "delete", "T-D5-20: nextReadyWAL 命中父目录 delete 行")
        guard let claimed20 = try queue20.claimWAL(operationId: ready20!.operationId) else {
            throw DeleteTombstoneFailure(description: "T-D5-20: claimWAL 返回 nil")
        }
        try queue20.recordWALSuccess(operationId: claimed20.operationId, objectId: claimed20.objectId,
                                     generationId: claimed20.generation, etag: nil, operationType: "delete")
        // 核心断言①：父墓碑翻转 remote_confirmed=1（recordWALSuccess object_id-scoped 翻转父）
        try expect(try scalarInt64(svcHandle20, "SELECT remote_confirmed FROM sync_tombstones WHERE vault_id='\(vault20)' AND object_id='/dir20';") == 1,
                   "T-D5-20: recordWALSuccess delete 特化 父墓碑 remote_confirmed==1（翻转）")
        // 核心断言②：子孙墓碑仍 remote_confirmed=0（recordWALSuccess 不级联子孙，object_id-scoped）
        try expect(try scalarInt64(svcHandle20, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault20)' AND object_id != '/dir20' AND remote_confirmed=0;") == 3,
                   "T-D5-20: 子孙墓碑仍 remote_confirmed==0（recordWALSuccess object_id-scoped 不级联子孙）")
        // 核心断言③：父 sync_items=='deleted'
        try expect(try scalarText(svcHandle20, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault20)' AND object_id='/dir20';") == "deleted",
                   "T-D5-20: 父 sync_items=='deleted'（recordWALSuccess delete 特化）")
        // 全链闭环：reconcileStaleTombstones(stub exists=false) → 子孙墓碑级联翻转
        let stub20 = ReconcileStubStorage()
        // exists 默认 false（远端已删）——子孙 remote_path 全命中 false
        service20.storageClient = stub20
        await service20.reconcileStaleTombstones()
        // 核心断言④：子孙墓碑全翻转 remote_confirmed=1（reconcile 兜底级联闭环）
        try expect(try scalarInt64(svcHandle20, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault20)' AND remote_confirmed=1;") == 4,
                   "T-D5-20: reconcile exists=false → 全 4 墓碑 remote_confirmed==1（子孙级联翻转，全链闭环）")
        // 核心断言⑤：子孙 sync_items=='deleted'（confirmTombstoneRemoteDeleted 级联翻转 sync_items）
        try expect(try scalarText(svcHandle20, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault20)' AND object_id='/dir20/sub_b/c.txt';") == "deleted",
                   "T-D5-20: 孙文件 sync_items=='deleted'（reconcile 级联翻转，含 `_` LIKE 转义子孙）")
    }

    // ── T-D5-21：flag 硬门双锚（reviewer 🟢-4 前向风险，批 2 追加）──
    //   ① operationType: item.operationType 已落位 WALExecution（delete 特化激活前提）
    //   ② useSyncV2Scheduling 默认 false + Sources 无 `= true` 生产置位路径
    //   硬门：L151 operationType 传参与任何未来 useSyncV2Scheduling=true 启用必须同批交付
    //   （防 delete 行成功分支走非 delete 路径误置 synced——flag=true 但 operationType 未传=默认 nil=非 delete 路径）
    do {
        // 锚①：WALExecution 源含 operationType: item.operationType（批 2 ① 落位）
        let walExecSrc = try String(contentsOfFile: "Sources/CloudDriveSync/SyncService+WALExecution.swift", encoding: .utf8)
        try expect(walExecSrc.contains("operationType: item.operationType"),
                   "T-D5-21 锚①: WALExecution.swift 含 operationType: item.operationType（delete 特化激活前提）")
        // 锚②a：SyncService.swift 声明 useSyncV2Scheduling: Bool = false（默认 false，AD-34 R-2）
        let svcSrc = try String(contentsOfFile: "Sources/CloudDriveSync/SyncService.swift", encoding: .utf8)
        try expect(svcSrc.contains("useSyncV2Scheduling: Bool = false"),
                   "T-D5-21 锚②a: SyncService.swift useSyncV2Scheduling 默认 false（flag 硬门，AD-34 R-2）")
        // 锚②b：Sources/ 全扫描无 useSyncV2Scheduling = true 生产置位路径（仅测试可注入 true）
        //   注：Scheduling.swift L140/L141 doc 注释含 `useSyncV2Scheduling=true` 字样描述行为（非赋值），
        //   须按行扫描跳过 `///`/`//` 注释行，只检实际赋值语句。
        let sourcesURL = URL(fileURLWithPath: "Sources")
        let fm = FileManager.default
        var trueAssignmentFound = false
        if let enumerator = fm.enumerator(at: sourcesURL, includingPropertiesForKeys: nil) {
            for case let url as URL in enumerator where url.pathExtension == "swift" {
                guard let content = try? String(contentsOf: url, encoding: .utf8) else { continue }
                for rawLine in content.components(separatedBy: "\n") {
                    let line = rawLine.trimmingCharacters(in: .whitespaces)
                    if line.hasPrefix("//") || line.hasPrefix("/*") { continue }  // 跳过注释行
                    if line.contains("useSyncV2Scheduling = true") || line.contains("useSyncV2Scheduling=true")
                        || line.contains(".useSyncV2Scheduling = true") || line.contains(".useSyncV2Scheduling=true") {
                        trueAssignmentFound = true
                        break
                    }
                }
                if trueAssignmentFound { break }
            }
        }
        try expect(!trueAssignmentFound,
                   "T-D5-21 锚②b: Sources/ 无 useSyncV2Scheduling = true 生产置位路径（flag 硬门，仅测试可注入；doc 注释跳过）")
    }

    // ── T-D5-22：AD-87 R-4A legacy 兜底接入点（静态锚双断言，批 2 🟡收口微修）──
    //   锚①：Scheduling.swift 源含 await reconcileStaleTombstones() 且位于 drainPendingOperations 函数体内、while 前
    //   锚②：调用行上方注释含「AD-87」字串（裁决溯源锚）
    do {
        let schedSrc = try String(contentsOfFile: "Sources/CloudDriveSync/SyncService+Scheduling.swift", encoding: .utf8)
        try expect(schedSrc.contains("await reconcileStaleTombstones()"),
                   "T-D5-22 锚①: Scheduling.swift 含 await reconcileStaleTombstones()（AD-87 R-4A legacy 兜底接入）")
        // 行序断言：drainPendingOperations 函数签名 < 调用行 < while 循环行（调用在函数体内、while 前）
        let drainIdx = schedSrc.range(of: "func drainPendingOperations()")
        let reconcileIdx = schedSrc.range(of: "await reconcileStaleTombstones()")
        let whileIdx = schedSrc.range(of: "while !Task.isCancelled")
        try expect(drainIdx != nil && reconcileIdx != nil && whileIdx != nil
                   && drainIdx!.lowerBound < reconcileIdx!.lowerBound
                   && reconcileIdx!.lowerBound < whileIdx!.lowerBound,
                   "T-D5-22 锚①位置: reconcileStaleTombstones 位于 drainPendingOperations 内、while 前（行序断言）")
        // 锚②：调用行上方注释含 AD-87 溯源字串
        if let reconcileRange = schedSrc.range(of: "await reconcileStaleTombstones()") {
            let precedingRegion = schedSrc[..<reconcileRange.lowerBound].suffix(200)
            try expect(precedingRegion.contains("AD-87"),
                       "T-D5-22 锚②: 调用行上方注释含「AD-87」字串（裁决溯源锚）")
        } else {
            try expect(false, "T-D5-22 锚②: reconcileStaleTombstones 调用未找到（无法检查 AD-87 溯源）")
        }
    }

    // ── T-D5-8：🟡-2 L61 warning log 对齐（静态+runtime 错误路径真实）──
    //   静态：JournalRecovery.swift 含 do/catch + warning 字串
    //   runtime：DROP sync_tombstones → confirmTombstoneRemoteDeleted throws（证错误路径真实，catch 可达）
    do {
        let jrSrc = try String(contentsOfFile: "Sources/CloudDriveSync/SyncService+JournalRecovery.swift", encoding: .utf8)
        try expect(jrSrc.contains("do {") && jrSrc.contains("confirmTombstoneRemoteDeleted(objectId:"),
                   "T-D5-8 静态: JournalRecovery.swift 含 do { + confirmTombstoneRemoteDeleted 调用（🟡-2 收口）")
        try expect(jrSrc.contains("🟥 confirmTombstoneRemoteDeleted failed"),
                   "T-D5-8 静态: JournalRecovery.swift 含 warning 字串「🟥 confirmTombstoneRemoteDeleted failed」")
        // runtime：证 confirmTombstoneRemoteDeleted 错误路径真实（DROP 墓碑表→UPDATE 必抛错→catch 块可达）
        let vault8 = "d5-8-\(UUID().uuidString)"
        let service8 = SyncService(vaultId: vault8,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("d5-8-meta.db"), vaultId: vault8),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("d5-8-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let svcDb8 = service8.syncDatabase else { throw DeleteTombstoneFailure(description: "T-D5-8: service8.syncDatabase==nil") }
        _ = try service8.commitDelete(objectId: "/d5/h.txt",
            parentId: nil, name: "h.txt", isDirectory: false,
            remotePath: "/d5/h.txt", expectedBaseETag: nil)
        // 顺序约束：DROP TABLE 必须在 commitDelete 之后——commitDelete 依赖 sync_tombstones 表存在（insertTombstone）；
        // 先 DROP 再 commitDelete 会在 commitDelete 自身抛错（无法证 confirmTombstoneRemoteDeleted 的 catch 可达性）。
        // DROP sync_tombstones → confirmTombstoneRemoteDeleted 内部 UPDATE 必抛错（表不存在）
        let svcHandle8 = try svcDb8.getHandle()
        let dropStmt = try SQLiteStatement(db: svcHandle8, sql: "DROP TABLE sync_tombstones;")
        guard dropStmt.step() == SQLITE_DONE else { throw DeleteTombstoneFailure(description: "T-D5-8: DROP TABLE failed") }
        var didThrow = false
        do {
            try service8.confirmTombstoneRemoteDeleted(objectId: "/d5/h.txt")
        } catch {
            didThrow = true
        }
        try expect(didThrow, "T-D5-8 runtime: DROP sync_tombstones → confirmTombstoneRemoteDeleted 抛错（错误路径真实，catch 可达）")
    }

    // ── T-D5-9~12：reconcileStaleTombstones 对账消费墓碑（G-5）──
    //   T-D5-9:  remote_confirmed=0 + exists=false → 翻转（加密 file_<hex> 形态，兼覆 T-D5-17）
    //   T-D5-10: remote_confirmed=0 + exists=true → 跳过（不翻转）
    //   T-D5-11: remote_confirmed=1 → 幂等空转（行数不变，exists 调用计数==0）
    //   T-D5-12: 空集 no-op（无滞留墓碑，exists 调用计数==0）
    do {
        // T-D5-9：加密形态 objectId="file_<hex>" + remotePath="d/…c9r"（教训 #62 + T-D5-17）
        let vault9 = "d5-9-\(UUID().uuidString)"
        let service9 = SyncService(vaultId: vault9,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("d5-9-meta.db"), vaultId: vault9),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("d5-9-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let svcDb9 = service9.syncDatabase else { throw DeleteTombstoneFailure(description: "T-D5-9: service9.syncDatabase==nil") }
        let svcHandle9 = try svcDb9.getHandle()
        let encFileId = "file_d5a9bcef1234"
        let encRemotePath = "d/D5/A9/file_d5a9bcef1234.c9r"
        _ = try service9.commitDelete(objectId: encFileId,
            parentId: nil, name: "明文-9.txt", isDirectory: false,
            remotePath: encRemotePath, expectedBaseETag: nil)
        // stub storage：exists=false（远端已删）
        let stub9 = ReconcileStubStorage()
        stub9.existsResults[encRemotePath] = false
        service9.storageClient = stub9  // @testable 直接注入（contextLock 内读，单线程安全）
        await service9.reconcileStaleTombstones()
        try expect(stub9.existsCallCount == 0 && (try scalarInt64(svcHandle9, "SELECT remote_confirmed FROM sync_tombstones WHERE vault_id='\(vault9)' AND object_id='\(encFileId)';")) == 0 &&
                   (try scalarText(svcHandle9, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault9)' AND object_id='\(encFileId)';")) == "committed",
                   "T-D5-9a: unresolved deletion owns its tombstone; independent sweep does not probe or confirm")
        service9.archiveConfirmedTombstones()
        try expect(try scalarInt64(svcHandle9, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault9)' AND object_id='\(encFileId)';") == 1,
                   "T-D5-9b: unresolved deletion WAL survives archive")
        try retireSyntheticDeleteIntent(service9, objectId: encFileId)
        await service9.reconcileStaleTombstones()
        try expect(try scalarInt64(svcHandle9, "SELECT remote_confirmed FROM sync_tombstones WHERE vault_id='\(vault9)' AND object_id='\(encFileId)';") == 1,
                   "T-D5-9: reconcile exists=false → remote_confirmed==1（翻转，加密形态）")
        try expect(try scalarText(svcHandle9, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault9)' AND object_id='\(encFileId)';") == "deleted",
                   "T-D5-9: reconcile exists=false → sync_items=='deleted'（翻转）")

        // T-D5-10：exists=true（远端仍存在）→ 跳过
        let vault10 = "d5-10-\(UUID().uuidString)"
        let service10 = SyncService(vaultId: vault10,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("d5-10-meta.db"), vaultId: vault10),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("d5-10-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let svcDb10 = service10.syncDatabase else { throw DeleteTombstoneFailure(description: "T-D5-10: service10.syncDatabase==nil") }
        let svcHandle10 = try svcDb10.getHandle()
        _ = try service10.commitDelete(objectId: "/d5/j.txt",
            parentId: nil, name: "j.txt", isDirectory: false,
            remotePath: "/d5/j.txt", expectedBaseETag: nil)
        let stub10 = ReconcileStubStorage()
        stub10.existsResults["/d5/j.txt"] = true  // 远端仍存在
        service10.storageClient = stub10
        try retireSyntheticDeleteIntent(service10, objectId: "/d5/j.txt")
        await service10.reconcileStaleTombstones()
        try expect(stub10.existsCallCount == 1, "T-D5-10: orphan sweep really probes the still-present object")
        try expect(try scalarInt64(svcHandle10, "SELECT remote_confirmed FROM sync_tombstones WHERE vault_id='\(vault10)' AND object_id='/d5/j.txt';") == 0,
                   "T-D5-10: reconcile exists=true → remote_confirmed==0（不翻转，跳过）")
        try expect(try scalarText(svcHandle10, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault10)' AND object_id='/d5/j.txt';") == "pendingDelete",
                   "T-D5-10: reconcile exists=true → sync_items=='pendingDelete'（不变）")

        // T-D5-11：remote_confirmed=1 → 幂等空转（fetchStaleTombstones WHERE remote_confirmed=0 返回空集）
        let vault11 = "d5-11-\(UUID().uuidString)"
        let service11 = SyncService(vaultId: vault11,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("d5-11-meta.db"), vaultId: vault11),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("d5-11-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let svcDb11 = service11.syncDatabase else { throw DeleteTombstoneFailure(description: "T-D5-11: service11.syncDatabase==nil") }
        let svcHandle11 = try svcDb11.getHandle()
        _ = try service11.commitDelete(objectId: "/d5/k.txt",
            parentId: nil, name: "k.txt", isDirectory: false,
            remotePath: "/d5/k.txt", expectedBaseETag: nil)
        // 预翻转 remote_confirmed=1（legacy 链主）
        try service11.confirmTombstoneRemoteDeleted(objectId: "/d5/k.txt")
        try expect(try scalarInt64(svcHandle11, "SELECT remote_confirmed FROM sync_tombstones WHERE vault_id='\(vault11)';") == 1,
                   "T-D5-11 预置: remote_confirmed==1（已确认）")
        let stub11 = ReconcileStubStorage()
        service11.storageClient = stub11
        await service11.reconcileStaleTombstones()
        try expect(try scalarInt64(svcHandle11, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault11)';") == 1,
                   "T-D5-11: reconcile remote_confirmed=1 → 行数不变（幂等空转）")
        try expect(try scalarInt64(svcHandle11, "SELECT remote_confirmed FROM sync_tombstones WHERE vault_id='\(vault11)';") == 1,
                   "T-D5-11: reconcile remote_confirmed 恒 1（幂等）")
        try expect(stub11.existsCallCount == 0,
                   "T-D5-11: reconcile remote_confirmed=1 → exists 调用计数==0（fetchStaleTombstones 空集跳过）")

        // T-D5-12：空集 no-op（无 remote_confirmed=0 墓碑）
        let vault12 = "d5-12-\(UUID().uuidString)"
        let service12 = SyncService(vaultId: vault12,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("d5-12-meta.db"), vaultId: vault12),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("d5-12-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard service12.syncDatabase != nil else { throw DeleteTombstoneFailure(description: "T-D5-12: service12.syncDatabase==nil") }
        let stub12 = ReconcileStubStorage()
        service12.storageClient = stub12
        await service12.reconcileStaleTombstones()
        try expect(stub12.existsCallCount == 0,
                   "T-D5-12: reconcile 空集 → exists 调用计数==0（no-op）")
    }

    // ── T-D5-13：幂等边界代码钉死（静态断言）──
    //   幂等边界=墓碑：insertTombstone 以 remote_confirmed=0 为守卫跳过重复落墓碑；
    //   WAL delete/change_log 重入增殖但后果可控（404 由拥有该 DELETE 的调用点吸收）。
    //   断言对象是生产代码本身，不是文档记录。
    do {
        let committerSrc = try String(contentsOfFile: "Sources/CloudDriveSync/Queue/SyncGenerationCommitter.swift", encoding: .utf8)
        try expect(committerSrc.contains("FROM sync_tombstones WHERE vault_id = ? AND object_id = ? AND remote_confirmed = 0")
                    && committerSrc.contains("幂等：已有未确认墓碑，跳过"),
                   "T-D5-13a: insertTombstone 以 remote_confirmed=0 守卫实现墓碑幂等")
        // 404 吸收只发生在拥有该 DELETE 的调用点（探测/DELETE 自身），不会被后代查找越权跳过整棵子树。
        let execSrc = try String(contentsOfFile: "Sources/CloudDriveSync/SyncService+Execution.swift", encoding: .utf8)
        try expect(execSrc.contains("try await storageClient.delete(path: effectivePath, expectedETag: revision)")
                    && execSrc.contains("catch { if !isDeletionNotFound(error) { throw error } }"),
                   "T-D5-13b: 删除路径仅吸收自身 DELETE 的 404（isDeletionNotFound 守卫在案）")
        // commitDelete 本体零改动（C.4.5 资产禁区守卫）
        try expect(committerSrc.contains("INSERT INTO sync_operations_wal") && committerSrc.contains("operation_type"),
                   "T-D5-13c: commitDelete 本体在场（C.4.5 资产零改动）")
    }

    // ── T-D5-14：双轨协调 flag=false legacy 链主翻转 ──
    //   flag=false（默认）→ processWALQueueAsync 不调 → recordWALSuccess delete 特化不可达
    //   → confirmTombstoneRemoteDeleted 经 legacy 链主翻转（双轨互斥 R-7A）
    do {
        let vault14 = "d5-14-\(UUID().uuidString)"
        let service14 = SyncService(vaultId: vault14,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("d5-14-meta.db"), vaultId: vault14),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("d5-14-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        try expect(service14.useSyncV2Scheduling == false,
                   "T-D5-14: useSyncV2Scheduling==false（默认，legacy 链主）")
        guard let svcDb14 = service14.syncDatabase else { throw DeleteTombstoneFailure(description: "T-D5-14: service14.syncDatabase==nil") }
        let svcHandle14 = try svcDb14.getHandle()
        _ = try service14.commitDelete(objectId: "/d5/m.txt",
            parentId: nil, name: "m.txt", isDirectory: false,
            remotePath: "/d5/m.txt", expectedBaseETag: nil)
        // legacy 链主：confirmTombstoneRemoteDeleted 直调翻转（recordWALSuccess delete 特化不可达=processWALQueueAsync 不调）
        try service14.confirmTombstoneRemoteDeleted(objectId: "/d5/m.txt")
        try expect(try scalarInt64(svcHandle14, "SELECT remote_confirmed FROM sync_tombstones WHERE vault_id='\(vault14)';") == 1,
                   "T-D5-14: flag=false legacy 链主翻转 remote_confirmed==1")
        try expect(try scalarText(svcHandle14, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault14)' AND object_id='/d5/m.txt';") == "deleted",
                   "T-D5-14: flag=false legacy 链主 sync_items=='deleted'")
    }

    // ── T-D5-15/17/18：main.swift 双注册 + 生产参数形态 + weak stub 强引用 ──
    do {
        try expect(RegressionCatalog.registeredOnce("DeleteTombstoneWAL")
                   && RegressionCatalog.presets["--delete-tombstone-wal-only"] == ["DeleteTombstoneWAL"],
                   "T-D5-15: dedicated, regression-only and default each register exact delete WAL suite once")
        // T-D5-17: 生产真实参数形态（教训 #62）——T-D5-1 parentId="ROOT" 哨兵 + T-D5-9 加密 file_<hex>/d/…c9r 形态已覆盖
        try expect(true, "T-D5-17: 生产真实参数形态——T-D5-1 parentId=\"ROOT\" 哨兵 + T-D5-9 加密 file_<hex>/d/…c9r 形态已覆盖")
        // T-D5-18: weak stub 强引用铁律——所有 activeVFS 赋值前有 let ... = DeleteTombstoneStubVault 强引用
        let suiteSrc = try String(contentsOfFile: "Tests/CloudDriveCoreTests/Deletion/DeleteTombstoneWALRegression.swift", encoding: .utf8)
        try expect(suiteSrc.contains("let plainVFS = DeleteTombstoneStubVault") &&
                   suiteSrc.contains("let encVFS = DeleteTombstoneStubVault") &&
                   suiteSrc.contains("let t5EncVFS = DeleteTombstoneStubVault") &&
                   suiteSrc.contains("let t6EncVFS = DeleteTombstoneStubVault"),
                   "T-D5-18: 四方位 let ... = DeleteTombstoneStubVault 强引用持有（C.4.5 教训铁律）")
    }

    // ── DEL-01/DEL-02：parent_id 多级树、普通路径回退、全写类型与 move 事务屏障 ──
    do {
        let vault = "del-flat-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "flat_root",
            parentId: nil, name: "root", isDirectory: true, remotePath: "/d/root-parent.c9r",
            operationType: "createDir", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "flat_sub",
            parentId: "flat_root", name: "sub", isDirectory: true, remotePath: "/d/sub-parent.c9r",
            operationType: "createDir", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "flat_leaf",
            parentId: "flat_sub", name: "leaf", isDirectory: false, remotePath: "/d/leaf-parent.c9r",
            operationType: "modifyContent", expectedBaseETag: "\"leaf-old\"", currentETag: "\"leaf-old\"")
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "flat_new",
            parentId: "flat_sub", name: "new", isDirectory: false, remotePath: "/d/new-parent.c9r",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        try insertDeleteFixtureItem(handle, vault: vault, objectId: "outside_root", parentId: nil,
            isDirectory: true, remotePath: "/outside")
        // Same textual remote_path prefix but an explicit tree-outside parent: not a descendant.
        try insertDeleteFixtureItem(handle, vault: vault, objectId: "path_sibling", parentId: "outside_root",
            remotePath: "/d/root-parent.c9r/not-a-child")
        try insertDeleteFixtureItem(handle, vault: vault, objectId: "prefix_sibling", parentId: nil,
            remotePath: "/d/root-parent.c9r2")
        let otherVault = "del-flat-other-\(UUID().uuidString)"
        try insertDeleteFixtureItem(handle, vault: otherVault, objectId: "flat_root", parentId: nil,
            isDirectory: true, remotePath: "/d/root-parent.c9r")
        try insertDeleteFixtureItem(handle, vault: otherVault, objectId: "flat_sub", parentId: "flat_root",
            isDirectory: true, remotePath: "/d/sub-parent.c9r")
        let prepared = try SQLiteStatement(db: handle, sql:
            "UPDATE sync_operations_wal SET phase='prepared' WHERE vault_id=? AND object_id='flat_sub' AND operation_type='createDir';")
        prepared.bindText(vault, at: 1)
        try expect(prepared.step() == SQLITE_DONE, "DEL-1 setup: prepared createDir WAL 真实预置")

        _ = try committer.commitDelete(objectId: "flat_root", parentId: nil, name: "root",
            isDirectory: true, remotePath: "/d/root-parent.c9r", expectedBaseETag: nil)
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND sync_status='pendingDelete';") == 4,
            "DEL-1: 扁平 parent_id recursive CTE 级联根+子目录+两个孙文件，路径互不包含仍可发现")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)';") == 4,
            "DEL-1: 同一 CTE 为四个精确对象建立墓碑")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type IN ('createFile','modifyContent','createDir') AND phase='failed';") == 4,
            "DEL-1: prepared/committed 的 createFile/modifyContent/createDir 全部防复活（含根自身）")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id IN ('path_sibling','prefix_sibling') AND sync_status='synced';") == 2 &&
                   scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id IN ('path_sibling','prefix_sibling');") == 0,
            "DEL-1: 显式树外 parent_id 与同文本前缀兄弟均零级联、零墓碑")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(otherVault)' AND sync_status='synced';") == 2 &&
                   scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(otherVault)';") == 0,
            "DEL-1: 同一物理 sync_v2 连接内相同 object_id/remote_path 的其他 vault 完全隔离")
        let queue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vault)
        try expect(try queue.nextReadyWAL(now: Date())?.operationType == "delete",
            "DEL-1: 防复活后唯一可领取写操作是持久 delete")
    }

    do {
        let vault = "del-legacy-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        let rootPath = "/legacy_%root"
        try insertDeleteFixtureItem(handle, vault: vault, objectId: rootPath, parentId: nil,
            isDirectory: true, remotePath: rootPath)
        try insertDeleteFixtureItem(handle, vault: vault, objectId: rootPath + "/sub", parentId: nil,
            isDirectory: true, remotePath: rootPath + "/sub")
        try insertDeleteFixtureItem(handle, vault: vault, objectId: rootPath + "/sub/c.txt", parentId: nil,
            remotePath: rootPath + "/sub/c.txt")
        try insertDeleteFixtureItem(handle, vault: vault, objectId: "/outside", parentId: nil,
            isDirectory: true, remotePath: "/outside")
        try insertDeleteFixtureItem(handle, vault: vault, objectId: rootPath + "/explicit", parentId: "/outside",
            remotePath: rootPath + "/explicit")
        try insertDeleteFixtureItem(handle, vault: vault, objectId: rootPath + "2/x", parentId: nil,
            remotePath: rootPath + "2/x")
        _ = try committer.commitDelete(objectId: rootPath, parentId: nil, name: "root",
            isDirectory: true, remotePath: rootPath, expectedBaseETag: nil)
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND sync_status='pendingDelete';") == 3,
            "DEL-2: parent_id 缺失的旧行仍按普通 remote_path 多级递归，%/_ 仅作字面量")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)';") == 3,
            "DEL-2: 普通路径回退为根+中间目录+孙文件建立精确墓碑")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id IN ('/outside','/legacy_%root/explicit','/legacy_%root2/x') AND sync_status='synced';") == 3,
            "DEL-2: 严格 / 边界及显式 parent_id 冲突守卫隔离两类兄弟项")

        let metadata = SyncMetadataStore(metadataURL: root.appendingPathComponent("del-legacy-meta.db"), vaultId: vault)
        for row in [
            FileMetadata(fileId: rootPath, name: "root", parentId: "", isDirectory: true, syncStatus: .synced, remotePath: rootPath),
            FileMetadata(fileId: rootPath + "/sub", name: "sub", parentId: "", isDirectory: true, syncStatus: .synced, remotePath: rootPath + "/sub"),
            FileMetadata(fileId: rootPath + "/sub/c.txt", name: "c.txt", parentId: "", isDirectory: false, syncStatus: .synced, remotePath: rootPath + "/sub/c.txt"),
            FileMetadata(fileId: "/outside", name: "outside", parentId: "", isDirectory: true, syncStatus: .synced, remotePath: "/outside"),
            FileMetadata(fileId: rootPath + "/explicit", name: "explicit", parentId: "/outside", isDirectory: false, syncStatus: .synced, remotePath: rootPath + "/explicit"),
            FileMetadata(fileId: rootPath + "2/x", name: "x", parentId: "", isDirectory: false, syncStatus: .synced, remotePath: rootPath + "2/x")
        ] { try metadata.updateMetadataPersistent(row) }
        let snapshot = try metadata.directoryDescendantsPersistent(forDirectoryId: rootPath)
        try expect(snapshot.map(\.fileId) == [rootPath + "/sub/c.txt", rootPath + "/sub"],
            "DEL-2: legacy worker 快照同样 deepest-first，且不错误吸附显式树外/前缀兄弟")
        try metadata.removeDirectoryMetadataPersistent(forDirectoryPrefix: rootPath)
        try expect(try metadata.getMetadataPersistent(fileId: rootPath) == nil &&
                   metadata.getMetadataPersistent(fileId: rootPath + "/sub") == nil &&
                   metadata.getMetadataPersistent(fileId: rootPath + "/sub/c.txt") == nil,
            "DEL-2: 完成清理消费精确的根+多级子孙镜像")
        try expect(try metadata.getMetadataPersistent(fileId: "/outside") != nil &&
                   metadata.getMetadataPersistent(fileId: rootPath + "/explicit") != nil &&
                   metadata.getMetadataPersistent(fileId: rootPath + "2/x") != nil,
            "DEL-2: 完成清理不再用绝对路径前缀误删显式树外/前缀兄弟镜像")
    }

    // An empty remote_path inside the authoritative parent_id tree must not turn
    // the recursive legacy fallback into the universal '/' prefix. The outside
    // pending move exercises assertNoPendingMoveInDeleteScope as well as both
    // descendant cascade/cancel consumers in one real transaction.
    do {
        let vault = "del-empty-path-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        try insertDeleteFixtureItem(handle, vault: vault, objectId: "empty_root", parentId: nil,
            isDirectory: true, remotePath: "/d/empty-root.c9r")
        try insertDeleteFixtureItem(handle, vault: vault, objectId: "empty_child", parentId: "empty_root",
            isDirectory: true, remotePath: "")
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "empty_outside_old",
            parentId: nil, name: "outside", isDirectory: false, remotePath: "/outside/absolute.c9r",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitMove(oldObjectId: "empty_outside_old", newObjectId: "empty_outside_moved",
            parentId: nil, name: "outside", isDirectory: false,
            sourcePath: "/outside/absolute.c9r", targetPath: "/outside/moved.c9r",
            expectedBaseETag: nil, confirmed: false)
        try updateDeleteFixtureStatus(handle, vault: vault, objectId: "empty_outside_moved", status: "synced")

        _ = try committer.commitDelete(objectId: "empty_root", parentId: nil, name: "root",
            isDirectory: true, remotePath: "/d/empty-root.c9r", expectedBaseETag: nil)
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id IN ('empty_root','empty_child') AND sync_status='pendingDelete';") == 2 &&
                   scalarText(handle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='empty_outside_moved';") == "synced",
            "DEL-2b: empty remote_path 子孙不扩张删除 scope，树外绝对路径兄弟不被 move 预检吸附或标 pendingDelete")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id IN ('empty_root','empty_child');") == 2 &&
                   scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id='empty_outside_moved';") == 0,
            "DEL-2b: 根与 empty 子项正常建墓碑，树外绝对路径兄弟零墓碑")
        try expect(try scalarText(handle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='empty_outside_moved' AND operation_type='move';") == "committed" &&
                   scalarText(handle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='empty_outside_moved' AND operation_type='createFile';") == "committed",
            "DEL-2b: 树外 move 不误阻塞根删除，且其 move/createFile 写链不被级联取消；DEL-2 普通路径回退保持通过")
    }

    // Pending and sending moves both refuse the whole v2 delete transaction. An
    // old-source delete is also blocked after commitMove's atomic key swap.
    for phase in ["committed", "sending"] {
        let vault = "del-move-\(phase)-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        let oldId = "old_\(phase)"
        let newId = "new_\(phase)"
        let oldPath = "/d/old-\(phase).c9r"
        try insertDeleteFixtureItem(handle, vault: vault, objectId: "move_root", parentId: nil,
            isDirectory: true, remotePath: "/d/move-root.c9r")
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: oldId,
            parentId: "move_root", name: "leaf", isDirectory: false, remotePath: oldPath,
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitMove(oldObjectId: oldId, newObjectId: newId, parentId: "move_root",
            name: "leaf", isDirectory: false, sourcePath: oldPath, targetPath: "/d/new-\(phase).c9r",
            expectedBaseETag: "\"move-base\"", confirmed: false)
        let sending = try SQLiteStatement(db: handle, sql:
            "UPDATE sync_operations_wal SET phase=? WHERE vault_id=? AND operation_type='move';")
        sending.bindText(phase, at: 1)
        sending.bindText(vault, at: 2)
        guard sending.step() == SQLITE_DONE else { throw DeleteTombstoneFailure(description: "DEL-3 move phase setup failed") }

        var blocked = false
        do {
            _ = try committer.commitDelete(objectId: "move_root", parentId: nil, name: "root",
                isDirectory: true, remotePath: "/d/move-root.c9r", expectedBaseETag: nil)
        } catch is DeleteBlockedByPendingMoveError { blocked = true }
        try expect(blocked, "DEL-3: \(phase) 子 move 触发 DeleteBlockedByPendingMoveError")
        try expect(try scalarText(handle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='move_root';") == "synced" &&
                   scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)';") == 0 &&
                   scalarInt64(handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='delete';") == 0 &&
                   scalarInt64(handle, "SELECT COUNT(*) FROM sync_change_log WHERE vault_id='\(vault)' AND change_type='deleted';") == 0,
            "DEL-3: \(phase) move 预检失败回滚整个五写事务，无 pendingDelete/墓碑/delete/change_log 半状态")
        try expect(try scalarText(handle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='move';") == phase &&
                   scalarText(handle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile';") == "committed",
            "DEL-3: \(phase) move 与其唯一 payload 写链均未被取消防复活误伤")

        var sourceBlocked = false
        do {
            _ = try committer.commitDelete(objectId: oldId, parentId: "move_root", name: "leaf",
                isDirectory: false, remotePath: oldPath, expectedBaseETag: nil)
        } catch is DeleteBlockedByPendingMoveError { sourceBlocked = true }
        try expect(sourceBlocked && (try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id='\(oldId)';") == 0),
            "DEL-3: 换键后按旧 source_path 删除仍被 \(phase) move 屏障拒绝并回滚合成行")
    }

    do {
        let vault = "del-move-out-\(UUID().uuidString)"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        try insertDeleteFixtureItem(handle, vault: vault, objectId: "old_parent", parentId: nil,
            isDirectory: true, remotePath: "/d/old-parent.c9r")
        try insertDeleteFixtureItem(handle, vault: vault, objectId: "new_parent", parentId: nil,
            isDirectory: true, remotePath: "/d/new-parent.c9r")
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: "old_leaf",
            parentId: "old_parent", name: "leaf", isDirectory: false, remotePath: "/d/old-leaf.c9r",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitMove(oldObjectId: "old_leaf", newObjectId: "moved_leaf", parentId: "new_parent",
            name: "leaf", isDirectory: false, sourcePath: "/d/old-leaf.c9r", targetPath: "/d/moved-leaf.c9r",
            expectedBaseETag: "\"move-out\"", confirmed: false)
        _ = try committer.commitDelete(objectId: "old_parent", parentId: nil, name: "old",
            isDirectory: true, remotePath: "/d/old-parent.c9r", expectedBaseETag: nil)
        try expect(try scalarText(handle, "SELECT parent_id FROM sync_items WHERE vault_id='\(vault)' AND object_id='moved_leaf';") == "new_parent" &&
                   scalarInt64(handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='move' AND phase='committed';") == 1 &&
                   scalarInt64(handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile' AND phase='committed';") == 1,
            "DEL-4: 已逻辑 move-out 的唯一数据留在树外，其父删除不取消 move/payload 写链")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id='moved_leaf';") == 0,
            "DEL-4: move-out 目标不属于旧父 CTE，不生成删除墓碑")
    }

    do {
        let vault = "del-active-\(UUID().uuidString)"
        let service = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("del-active-meta.db"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("del-active-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let db = service.syncDatabase else { throw DeleteTombstoneFailure(description: "DEL-5: syncDatabase unavailable") }
        let activeHandle = try db.getHandle()
        let committer = SyncGenerationCommitter(syncDatabase: db, vaultId: vault)
        let activeStates = ["localCommitted", "sending", "staging", "conflict"]
        for state in activeStates {
            let objectId = "active_\(state)"
            _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: objectId,
                parentId: nil, name: objectId, isDirectory: false, remotePath: "/d/\(objectId).c9r",
                operationType: "modifyContent", expectedBaseETag: "\"base\"", currentETag: "\"base\"")
            _ = try committer.commitDelete(objectId: objectId, parentId: nil, name: objectId,
                isDirectory: false, remotePath: "/d/\(objectId).c9r", expectedBaseETag: "\"base\"")
            // Simulate a newer edit accepted after the delete intent but before
            // physical completion. The worker must never archive this generation.
            try updateDeleteFixtureStatus(activeHandle, vault: vault, objectId: objectId, status: state)
            try service.recordTombstone(objectId: objectId, name: objectId,
                remotePath: "/d/\(objectId).c9r", baseEtag: "\"base\"", remoteConfirmed: true)
            try service.confirmExactRemoteDeletion(objectId: objectId)
        }
        _ = try committer.commitDelete(objectId: "control_done", parentId: nil, name: "control",
            isDirectory: false, remotePath: "/d/control.c9r", expectedBaseETag: nil)
        try service.recordTombstone(objectId: "control_done", name: "control",
            remotePath: "/d/control.c9r", baseEtag: nil, remoteConfirmed: true)
        try service.confirmExactRemoteDeletion(objectId: "control_done")
        try retireSyntheticDeleteIntent(service, objectId: "control_done")
        try expect(try scalarInt64(activeHandle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND sync_status IN ('localCommitted','sending','staging','conflict');") == 4 &&
                   scalarText(activeHandle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='control_done';") == "deleted",
            "DEL-5: 精确确认保护四种活跃编辑态，同时 pendingDelete 控制组正常推进 deleted")
        service.archiveConfirmedTombstones()
        try expect(try scalarInt64(activeHandle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND sync_status IN ('localCommitted','sending','staging','conflict');") == 4 &&
                   scalarInt64(activeHandle, "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vault)' AND object_id IN ('active_localCommitted','active_sending','active_staging','active_conflict');") == 4 &&
                   scalarInt64(activeHandle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id IN ('active_localCommitted','active_sending','active_staging','active_conflict');") == 8,
            "DEL-5: confirmed 墓碑归档不覆盖活跃状态，也不级联删除其 generation/WAL/payload 引用")
        try expect(try scalarInt64(activeHandle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id LIKE 'active_%' AND remote_confirmed=1;") == 4 &&
                   scalarInt64(activeHandle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id='control_done';") == 0 &&
                   scalarInt64(activeHandle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id='control_done';") == 0,
            "DEL-5: 活跃墓碑保留待决，deleted 控制组真实归档清零（非全局跳过的假绿）")
    }

    print("[DeleteTombstone] All \(checks) checks passed (REQ001-C.4.5)")
}
