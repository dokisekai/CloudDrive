//
//  SyncEnumerationWriter.swift
//  CloudDriveSync
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-C.2.1.3「本地缓存索引与元数据落库」——sync_v2.db 枚举 upsert 写入器。
//  将枚举链路产出的远端条目（VirtualFileItem）落库到 sync_items 表，建立 G-B.3 对账可读基线。
//  spec §2.2 枚举流：→ sync_items 落库（cloudOnly，etag=合成 ETag D-01）→ sync_change_log revision。
//
//  AD-69 六裁决：
//  ① etag 原样透传（bp-<fs_id>-<size>-<server_mtime> 带引号方言，禁重建/转冒号；design D-01 冒号文本分歧以实现为准）
//  ② etag 内 size=密文尺寸，落库透传，禁用 sync_items.size（明文）重建；二者语义不同（见 SyncDatabaseSchema 注释）
//  ③ 目录行 sync_status='synced'，文件→'cloudOnly'（legacy EncryptedVFSProvider:213 先例；目录无 payload 可下载）
//  ④ sync_v2 写失败不阻断枚举（由调用方 do/catch + Logger error，AD-34 R-2 精神）
//  ⑤ DirectMappingVFSProvider 不接线（本任务零触碰，登记后续）
//  ⑥ 删除检测（枚举缺席→墓碑）出界，归 G-B.3/D 子系统后续，本任务零 tombstone 写入
//
//  dirty 保护：sync_status NOT IN ('synced','cloudOnly') 的行（localCommitted/sending/conflict/pendingDelete）
//  保持不变（不回退、不改 etag/current_generation），对齐 legacy EncryptedVFSProvider:200 protectsLocalChanges
//  与 DirectoryReconciliation:86-91 先例。
//

import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

/// 枚举条目落库写入器（sync_v2.db sync_items + sync_change_log）。
/// 与 SyncGenerationCommitter 同模式（构造器接 syncDatabase/vaultId，单事务写入），但专司枚举 upsert。
public struct SyncEnumerationWriter {
    public let syncDatabase: SQLiteConnection
    public let vaultId: String

    public init(syncDatabase: SQLiteConnection, vaultId: String) {
        self.syncDatabase = syncDatabase
        self.vaultId = vaultId
    }

    /// 将枚举产出的远端条目 upsert 到 sync_items + sync_change_log（单事务）。
    ///
    /// 语义：
    /// - 新行：INSERT 15 列（目录→'synced'，文件→'cloudOnly'，current_generation=NULL）+ change_log 'added'
    /// - 已存在 synced/cloudOnly 行：判断 etag/size/remote_modified_at/name/remote_path/parent_id 变化
    ///   → 有变化：UPDATE（保持 sync_status/current_generation 不回退）+ change_log 'updated'
    ///   → 无变化：零写入（幂等，T-3/T-8）
    /// - 已存在 dirty 行（localCommitted/sending/conflict/pendingDelete）：跳过（dirty 保护，T-4）
    ///
    /// etag 原样透传（AD-69①），禁在 Sync 层重序列化。current_generation 枚举无代次，INSERT 时 NULL、UPDATE 时保留。
    /// Snapshot only retired keys in this directory before remote I/O.
    public func retiredKeys(parentId: String) throws -> [String: String] {
        let handle = try syncDatabase.getHandle()
        let stmt = try SQLiteStatement(db: handle, sql: "SELECT object_id,remote_path FROM sync_items WHERE vault_id=? AND sync_status='deleted' AND (parent_id=? OR parent_id IS NULL);")
        stmt.bindText(vaultId, at: 1); stmt.bindText(parentId, at: 2)
        var result: [String: String] = [:]
        while true {
            let code = stmt.step()
            if code == SQLiteStatement.doneCode { return result }
            guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot read retired enumeration keys") }
            result[stmt.columnText(at: 0)] = stmt.columnText(at: 1)
        }
    }

    /// A new complete, exact positive observation may reopen the canonical
    /// index key, but never an unresolved delete/move/create or a wrong path.
    /// The caller owns the journal lease and has separately validated the VFS
    /// stable identity and legacy queue. Keep historical retirement evidence.
    public func canReadmitConfirmedRetirement(objectId: String, path: String) throws -> Bool {
        try canReadmitConfirmedRetirement(handle: syncDatabase.getHandle(), objectId: objectId, path: path)
    }
    /// An already managed but now vacant path can acquire a new owner only
    /// when no active prior operation can still write or remove that path.
    public func isSettledEnumerationPath(objectId: String, path: String) throws -> Bool {
        let handle = try syncDatabase.getHandle()
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT 1 WHERE
              NOT EXISTS (SELECT 1 FROM sync_tombstones WHERE vault_id=?1 AND (object_id=?2 OR remote_path=?3) AND remote_confirmed=0)
              AND NOT EXISTS (SELECT 1 FROM sync_operations_wal WHERE vault_id=?1 AND (object_id=?2 OR source_path=?3 OR target_path=?3) AND phase NOT IN ('succeeded','cancelled'))
              AND NOT EXISTS (SELECT 1 FROM sync_namespace_acceptances WHERE vault_id=?1 AND (object_id=?2 OR accepted_source_path=?3 OR accepted_target_path=?3 OR current_target_path=?3) AND state NOT IN ('confirmed','cancelled'));
            """)
        stmt.bindText(vaultId, at: 1); stmt.bindText(objectId, at: 2); stmt.bindText(path, at: 3)
        let code = stmt.step()
        guard code == SQLiteStatement.rowCode || code == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot verify settled external enumeration path") }
        return code == SQLiteStatement.rowCode
    }

    private func canReadmitConfirmedRetirement(handle: OpaquePointer, objectId: String, path: String) throws -> Bool {
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT 1 FROM sync_items i
            WHERE i.vault_id=? AND i.object_id=? AND i.remote_path=? AND i.sync_status='deleted'
              AND EXISTS (SELECT 1 FROM sync_tombstones t WHERE t.vault_id=i.vault_id AND t.object_id=i.object_id AND t.remote_path=i.remote_path AND t.remote_confirmed=1)
              AND NOT EXISTS (SELECT 1 FROM sync_tombstones t WHERE t.vault_id=i.vault_id AND (t.object_id=i.object_id OR t.remote_path=i.remote_path) AND t.remote_confirmed=0)
              AND NOT EXISTS (SELECT 1 FROM sync_operations_wal w WHERE w.vault_id=i.vault_id AND (w.object_id=i.object_id OR w.source_path=i.remote_path OR w.target_path=i.remote_path) AND w.phase NOT IN ('succeeded','cancelled'))
              AND NOT EXISTS (SELECT 1 FROM sync_namespace_acceptances a WHERE a.vault_id=i.vault_id AND (a.object_id=i.object_id OR a.accepted_source_path=i.remote_path OR a.current_target_path=i.remote_path OR a.accepted_target_path=i.remote_path) AND a.state NOT IN ('confirmed','cancelled'));
            """)
        stmt.bindText(vaultId, at: 1); stmt.bindText(objectId, at: 2); stmt.bindText(path, at: 3)
        let code = stmt.step()
        guard code == SQLiteStatement.rowCode || code == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot verify confirmed retirement for enumeration") }
        return code == SQLiteStatement.rowCode
    }

    public func upsertEnumeratedItems(_ items: [VirtualFileItem], now: Double = Date().timeIntervalSince1970,
                                      verifiedReappearances: Set<String> = []) throws {
        guard !items.isEmpty else { return }
        try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            for item in items {
                let resolvedParentId = try resolveParentId(handle: handle, objectId: item.id, parentId: item.parentId)
                let existing = try fetchExistingRow(handle: handle, objectId: item.id)
                if let existing = existing {
                    if existing.syncStatus == "deleted", verifiedReappearances.contains(item.id) {
                        let path = item.remotePath ?? ""
                        guard try canReadmitConfirmedRetirement(handle: handle, objectId: item.id, path: path) else {
                            throw SyncError.operationFailed("Verified external reappearance no longer has a settled prior retirement")
                        }
                        let update = try SQLiteStatement(db: handle, sql: """
                            UPDATE sync_items SET parent_id=?, name=?, is_directory=?, size=?, etag=?, remote_modified_at=?,
                                sync_status=?, current_generation=NULL, pin_policy='automatic', local_modified_at=?, updated_at=?
                            WHERE vault_id=? AND object_id=? AND remote_path=? AND sync_status='deleted';
                            """)
                        update.bindOptionalText(resolvedParentId, at: 1); update.bindText(item.name, at: 2)
                        update.bindInt64(item.isDirectory ? 1 : 0, at: 3); update.bindInt64(item.size, at: 4)
                        update.bindOptionalText(item.etag, at: 5); update.bindDouble(item.modifiedAt.timeIntervalSince1970, at: 6)
                        update.bindText(item.isDirectory ? "synced" : "cloudOnly", at: 7)
                        update.bindDouble(now, at: 8); update.bindDouble(now, at: 9)
                        update.bindText(vaultId, at: 10); update.bindText(item.id, at: 11); update.bindText(path, at: 12)
                        guard update.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: handle) == 1 else {
                            throw SyncError.operationFailed("Cannot publish verified external reappearance")
                        }
                        _ = try insertChangeLog(handle: handle, objectId: item.id, changeType: "added", now: now)
                        continue
                    }
                    // dirty 保护：sync_status NOT IN ('synced','cloudOnly') → 跳过（保持 localCommitted/sending/conflict/pendingDelete 不变）
                    guard existing.syncStatus == "synced" || existing.syncStatus == "cloudOnly" else { continue }
                    let remotePath = item.remotePath ?? ""
                    let remoteModifiedAt = item.modifiedAt.timeIntervalSince1970
                    // 判断变化（etag/size/remote_modified_at/name/remote_path/parent_id 任一不同 → 'updated'）
                    // DEF-177：parent_id 纳入变化检测集——orphan 行（父行缺失绑 NULL）在父行到达后
                    // 再枚举时 existing.parentId(nil) != resolvedParentId(真实值) → 触发 UPDATE 回填，
                    // 修复「无变化零写入致 orphan parent_id 永不回填」缺口。FK 约束（ON DELETE RESTRICT
                    // + PRAGMA foreign_keys=ON）致 orphan 必须绑 NULL，故回填发生在子行再枚举时（父行已
                    // 存在 → resolveParentId 返回真实值），非父行入库时。
                    let changed = existing.etag != item.etag
                        || existing.size != item.size
                        || existing.remoteModifiedAt != remoteModifiedAt
                        || existing.name != item.name
                        || existing.remotePath != remotePath
                        || existing.parentId != resolvedParentId  // DEF-177
                    if changed {
                        try updateEnumeratedRow(handle: handle, objectId: item.id, parentId: resolvedParentId,
                                                name: item.name, remotePath: remotePath, size: item.size,
                                                etag: item.etag, remoteModifiedAt: remoteModifiedAt, now: now)
                        _ = try insertChangeLog(handle: handle, objectId: item.id, changeType: "updated", now: now)
                    }
                    // 无变化 → 零写入（幂等）
                } else {
                    // AD-69③：目录→'synced'（无 payload 可下载），文件→'cloudOnly'
                    let syncStatus = item.isDirectory ? "synced" : "cloudOnly"
                    try insertEnumeratedRow(handle: handle, objectId: item.id, parentId: resolvedParentId,
                                           name: item.name, isDirectory: item.isDirectory, remotePath: item.remotePath ?? "",
                                           size: item.size, etag: item.etag,
                                           remoteModifiedAt: item.modifiedAt.timeIntervalSince1970,
                                           syncStatus: syncStatus, now: now)
                    _ = try insertChangeLog(handle: handle, objectId: item.id, changeType: "added", now: now)
                }
            }
        }
    }

    // MARK: - 父行解析（语义复用 SyncGenerationCommitter.resolveParentId，独立实现零触碰既有 private 函数）

    /// 父行绑定值解析（必须在 withTransaction 内调用，持写锁避免 TOCTOU）。
    /// - parentId ∈ {"ROOT","/",""} → nil（根哨兵归一）
    /// - 非 nil 但 sync_items 无该 object_id 父行 → nil + warning (tree linkage awaits createDir/D.2.x registration)
    /// - 父行存在 → 原值
    /// 日志仅含 vaultId/objectId/parentId（非机密标识符），不触 AGENTS.md 明文机密红线。
    private func resolveParentId(handle: OpaquePointer, objectId: String, parentId: String) throws -> String? {
        guard !parentId.isEmpty, parentId != "ROOT", parentId != "/" else {
            return nil  // 根哨兵归一（"ROOT"/"/"/"" 统一绑 NULL）
        }
        let parentRowExists = try itemExists(handle: handle, objectId: parentId)
        if !parentRowExists {
            Logger.shared.warning(.sync,
                "sync_v2.db enumeration parent row missing; binding parent_id NULL: vaultId=\(vaultId) objectId=\(objectId) parentId=\(parentId) (tree linkage awaits createDir/D.2.x registration)")
            return nil
        }
        return parentId
    }

    private func itemExists(handle: OpaquePointer, objectId: String) throws -> Bool {
        let stmt = try SQLiteStatement(db: handle,
            sql: "SELECT 1 FROM sync_items WHERE vault_id=? AND object_id=? LIMIT 1;")
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        return stmt.step() == SQLiteStatement.rowCode
    }

    // MARK: - 现有行查询（判断 added/updated/no-change）

    private struct ExistingRow {
        let etag: String?
        let size: Int64
        let remoteModifiedAt: Double?
        let syncStatus: String
        let name: String
        let remotePath: String
        let parentId: String?  // DEF-177：纳入变化检测集，orphan parent_id 回填判定基准
    }

    private func fetchExistingRow(handle: OpaquePointer, objectId: String) throws -> ExistingRow? {
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT etag, size, remote_modified_at, sync_status, name, remote_path, parent_id
            FROM sync_items WHERE vault_id=? AND object_id=? LIMIT 1;
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        guard stmt.step() == SQLiteStatement.rowCode else { return nil }
        return ExistingRow(
            etag: stmt.columnOptionalText(at: 0),
            size: stmt.columnInt64(at: 1),
            remoteModifiedAt: stmt.columnOptionalDouble(at: 2),
            syncStatus: stmt.columnText(at: 3),
            name: stmt.columnText(at: 4),
            remotePath: stmt.columnText(at: 5),
            parentId: stmt.columnOptionalText(at: 6)  // DEF-177
        )
    }

    // MARK: - INSERT / UPDATE / change_log

    /// INSERT 新行（15 列全写）：sync_status=cloudOnly/synced，current_generation=NULL，pin_policy='automatic'。
    private func insertEnumeratedRow(handle: OpaquePointer, objectId: String, parentId: String?,
                                     name: String, isDirectory: Bool, remotePath: String,
                                     size: Int64, etag: String?, remoteModifiedAt: Double,
                                     syncStatus: String, now: Double) throws {
        let stmt = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_items(
                vault_id, object_id, parent_id, name, is_directory, size, etag, remote_path,
                local_modified_at, remote_modified_at, sync_status, pin_policy,
                current_generation, created_at, updated_at)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        stmt.bindOptionalText(parentId, at: 3)
        stmt.bindText(name, at: 4)
        stmt.bindBool(isDirectory, at: 5)
        stmt.bindInt64(size, at: 6)
        stmt.bindOptionalText(etag, at: 7)
        stmt.bindText(remotePath, at: 8)
        stmt.bindDouble(now, at: 9)                // local_modified_at：枚举无本地修改，记 now
        stmt.bindDouble(remoteModifiedAt, at: 10)   // remote_modified_at：server_mtime
        stmt.bindText(syncStatus, at: 11)
        stmt.bindText("automatic", at: 12)
        stmt.bindNull(at: 13)                       // current_generation：枚举无代次
        stmt.bindDouble(now, at: 14)                // created_at
        stmt.bindDouble(now, at: 15)                // updated_at
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "INSERT sync_items (enumeration)", code: 0, message: "step did not return DONE")
        }
    }

    /// UPDATE 已存在 synced/cloudOnly 行：保持 sync_status/current_generation（不回退），更新元数据字段。
    private func updateEnumeratedRow(handle: OpaquePointer, objectId: String, parentId: String?,
                                     name: String, remotePath: String, size: Int64,
                                     etag: String?, remoteModifiedAt: Double, now: Double) throws {
        let stmt = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_items SET
                parent_id = ?, name = ?, size = ?, etag = ?, remote_path = ?,
                remote_modified_at = ?, updated_at = ?
            WHERE vault_id = ? AND object_id = ?;
            """)
        stmt.bindOptionalText(parentId, at: 1)
        stmt.bindText(name, at: 2)
        stmt.bindInt64(size, at: 3)
        stmt.bindOptionalText(etag, at: 4)
        stmt.bindText(remotePath, at: 5)
        stmt.bindDouble(remoteModifiedAt, at: 6)
        stmt.bindDouble(now, at: 7)
        stmt.bindText(vaultId, at: 8)
        stmt.bindText(objectId, at: 9)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "UPDATE sync_items (enumeration)", code: 0, message: "step did not return DONE")
        }
    }

    /// INSERT sync_change_log（revision AUTOINCREMENT，返回 revision）。
    /// 与 SyncGenerationCommitter.insertChangeLog 同模式（独立实现零触碰既有 private 函数）。
    private func insertChangeLog(handle: OpaquePointer, objectId: String, changeType: String,
                                 now: Double) throws -> Int64 {
        let stmt = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at)
            VALUES (?,?,?,?);
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        stmt.bindText(changeType, at: 3)
        stmt.bindDouble(now, at: 4)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "INSERT sync_change_log (enumeration)", code: 0, message: "step did not return DONE")
        }
        return SQLiteConnection.lastInsertRowId(on: handle)
    }
}
