//
//  SyncGenerationCommitter.swift
//  CloudDriveSync
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.1.3「提交流水线」——sync_v2.db spec §4.1 四写事务前门。
//  在单个 BEGIN IMMEDIATE 事务内原子写入四表：
//    ① sync_items（新建 INSERT 15 列 / 修改 UPDATE → sync_status='localCommitted' + current_generation）
//    ② item_generations（is_dirty=1，待远端确认）
//    ③ sync_operations_wal（phase 显式 'committed'，非 DEFAULT 'prepared'，供 D.2.1 条件领取调度与 G-C.3 崩溃恢复对账）
//    ④ sync_change_log（revision AUTOINCREMENT，取 sqlite3_last_insert_rowid）
//  FK 序：新建路径先 INSERT sync_items 再 INSERT WAL/generations（满足 FK→sync_items）。
//  与 legacy withJournalCommit 三表并存（D.2.1 切换后读 sync_operations_wal）。
//  范围锁：不做 C.4.2 特化（meta 合成 ETag 预检 / 冲突分叉 / 物理落盘特化）；不做 D.2.1 条件领取调度；
//  不自实现加密原语（sha256 用 CryptoKit 哈希，哈希非加密，AGENTS.md 红线允许）。
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import CryptoKit
import SQLite3

/// A pending/sending move may own the only copy of user data. Unlike an
/// unavailable optional v2 mirror, this is a deliberate deletion refusal: the
/// caller must not fall back to a legacy unlink that would let the move revive it.
public struct DeleteBlockedByPendingMoveError: Error, LocalizedError {
    public init() {}
    public var errorDescription: String? {
        "Delete is waiting for a pending move in its exact subtree"
    }
}

/// spec §4.1 四写事务提交回执（供调用方与测试断言）。
public struct CommitReceipt: Equatable {
    public let generationId: String
    public let operationId: String
    public let revision: Int64
    public init(generationId: String, operationId: String, revision: Int64) {
        self.generationId = generationId
        self.operationId = operationId
        self.revision = revision
    }
}

/// sync_v2.db 四写事务前门（纯值类型工具，持连接与 vaultId）。
public struct SyncGenerationCommitter {
    public let syncDatabase: SQLiteConnection
    public let vaultId: String

    public init(syncDatabase: SQLiteConnection, vaultId: String) {
        self.syncDatabase = syncDatabase
        self.vaultId = vaultId
    }

    /// 提交一个不可变本地代次并登记 spec §4.1 四表。
    ///
    /// 调用前必须保证 `payloadURL` 已 fsync 落盘（PendingContentStager.stage 产物）。
    /// 本函数在其后执行 BEGIN IMMEDIATE 单事务四写，COMMIT 后返回回执；
    /// 任一写失败则整事务 ROLLBACK，四表无半状态。
    ///
    /// - Parameters:
    ///   - payloadURL: 已 fsync 落盘的 Payload 文件 URL。
    ///   - objectId: 稳定逻辑 ID（UUIDv4 或 fileId）。
    ///   - parentId: 父目录 object_id（根目录为 nil）。
    ///   - name: 显示名称。
    ///   - isDirectory: 是否目录。
    ///   - remotePath: 远端物理路径/密文路径（D.1.3 透传，不合成加密路径——C.4.2/VFS 负责）。
    ///   - operationType: 'createFile' / 'modifyContent' / 'createDir' / 'delete'（'delete' 由 commitDelete 落库，见 REQ001-C.4.5）/ 'move'（由 commitMove 落库，见 C.4.3）。
    ///   - expectedBaseETag: 期待的基线 ETag（modifyContent 传 baseline；createFile 传 nil = If-None-Match 语义）。
    ///   - currentETag: 当前已确认的远端 ETag（新建为 nil；修改为 baseline，写入 sync_items.etag）。
    ///   - size: Payload 字节数（nil 时从 payloadURL 读取）。
    ///   - sha256: Payload SHA-256（nil 时用 CryptoKit 流式计算）。
    /// - Returns: 提交回执（generationId / operationId / revision）。
    public func commitGeneration(
        payloadURL: URL,
        objectId: String,
        parentId: String?,
        name: String,
        isDirectory: Bool,
        remotePath: String,
        operationType: String,
        expectedBaseETag: String?,
        currentETag: String?,
        size: Int64? = nil,
        sha256: String? = nil,
        sourceStableId: String? = nil,
        localModifiedAt: Date? = nil,
        traceId: String? = nil
    ) throws -> CommitReceipt {
        let generationId = UUID().uuidString
        let operationId = UUID().uuidString
        let acceptedAt = localModifiedAt ?? Date()
        let now = Date().timeIntervalSince1970
        let resolvedSize = try Self.resolveSize(payloadURL: payloadURL, fallback: size)
        let resolvedSha = try Self.resolveSha256(payloadURL: payloadURL, fallback: sha256)
        // REQ001-E.3.1（AD-83 R-1）：复用 resolvedSha 驱动 content-addressed payload 寻址（同 sha256 共享物理文件）。
        let shaPayloadPath = Self.payloadPath(forSha: resolvedSha, vaultId: vaultId)

        let receipt = try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()

            // 🔴-1 评审返修（2026-12-08）：父行防御解析（withTransaction 块内、四写之前，避免 TOCTOU）。
            // D.1.3 范围锁下接线点只写文件行从不写目录行（CreateDirectory 未接线），
            // 复合 FK (vault_id,parent_id)→sync_items(object_id) 在非 nil parentId 下必失败 → 真实保存 100% 抛 SQLITE_CONSTRAINT。
            // 归一：{nil,"ROOT","/",""} → NULL（根哨兵）；非 nil 但 sync_items 无父行 → NULL + warning
            //  (tree linkage awaits createDir/D.2.x registration; no synthetic parent row)；父行存在 → 原值。
            // INSERT/UPDATE 两分支 + WAL.parent_id 三处统一用 resolvedParentId，保持 sync_items 与 WAL 一致供 D.2.1 消费。
            let resolvedParentId = try resolveParentId(handle: handle, objectId: objectId, parentId: parentId)

            // ① sync_items：新建 INSERT 15 列 / 修改 UPDATE → localCommitted + current_generation
            //    FK 序：新建路径先建 sync_items 行，后续 WAL/generations 的 FK→sync_items 才满足。
            let existed = try itemExists(handle: handle, objectId: objectId)
            if existed {
                try updateItemRow(handle: handle,
                                  objectId: objectId, parentId: resolvedParentId, name: name,
                                  isDirectory: isDirectory, remotePath: remotePath,
                                  size: resolvedSize, currentETag: currentETag,
                                  generationId: generationId, localModifiedAt: acceptedAt.timeIntervalSince1970, now: now)
            } else {
                try insertItemRow(handle: handle,
                                  objectId: objectId, parentId: resolvedParentId, name: name,
                                  isDirectory: isDirectory, remotePath: remotePath,
                                  size: resolvedSize, currentETag: currentETag,
                                  generationId: generationId, localModifiedAt: acceptedAt.timeIntervalSince1970, now: now)
            }

            // ② item_generations（is_dirty=1，待远端确认）。
            // REQ001-E.3.1（AD-83）：payload_path 写 content-addressed sha256 路径（非 UUID 全路径），同 sha256 多 generation 共享。
            try insertGeneration(handle: handle,
                                 generationId: generationId, objectId: objectId,
                                 payloadPath: shaPayloadPath, size: resolvedSize,
                                 sha256: resolvedSha, acceptedName: name,
                                 acceptedModifiedAt: acceptedAt, now: now)

            // ③ sync_operations_wal（phase 显式 'committed'，非 DEFAULT 'prepared'）。parent_id 用 resolvedParentId 保持与 sync_items 一致。
            try insertOperation(handle: handle,
                                operationId: operationId, objectId: objectId, parentId: acceptedWALParent(parentId),
                                operationType: operationType, generationId: generationId,
                                payloadId: payloadURL.lastPathComponent, payloadSize: resolvedSize,
                                payloadHash: resolvedSha, sourcePath: nil, targetPath: remotePath,
                                expectedBaseETag: expectedBaseETag, sourceStableId: sourceStableId,
                                phase: "committed", traceId: traceId, now: now)

            // ④ sync_change_log（revision AUTOINCREMENT，取 sqlite3_last_insert_rowid）
            let changeType = (operationType == "createFile" || operationType == "createDir") ? "added" : "updated"
            let revision = try insertChangeLog(handle: handle,
                                               objectId: objectId, changeType: changeType, now: now)

            return CommitReceipt(generationId: generationId, operationId: operationId, revision: revision)
        }
        // REQ001-E.3.1（AD-83 R-5）：事务后 best-effort 搬移 pending_uploads/<UUID> → Payloads/<vaultId>/<sha256>。
        // 失败不阻塞提交（payload_path 已指向 sha256 路径）：孤儿清理兜底（spec §5）+ WAL R-9 守卫捕获。
        try? Self.relocatePayloadToContentAddressed(from: payloadURL, sha: resolvedSha, vaultId: vaultId)
        SyncWALLegacyLinkHandoff.register(
            operationId: receipt.operationId, vaultId: vaultId, objectId: objectId,
            operationType: operationType, payloadPath: payloadURL.path, name: name,
            parentId: parentId, sourcePath: nil, targetPath: remotePath,
            isDirectory: isDirectory)
        return receipt
    }

    /// Journal-first create injection: all identities, the payload location and
    /// acceptance snapshots come from the durable plan. The row remains
    /// `prepared` until metadata + the gated legacy mirror/link/lineage exist.
    /// Replay validates an existing operation and never rewrites its phase.
    func prepareCreate(_ acceptance: SyncCreateAcceptance) throws -> CommitReceipt {
        guard !acceptance.isExcluded else {
            throw SyncError.operationFailed("Excluded creates do not have a WAL operation")
        }
        let payloadURL = URL(fileURLWithPath: acceptance.payloadPath)
        let attributes = try FileManager.default.attributesOfItem(atPath: payloadURL.path)
        guard (attributes[.size] as? NSNumber)?.int64Value == acceptance.metadata.size else {
            throw SyncError.operationFailed("Create acceptance payload size does not match its journal")
        }
        let actualHash = try Self.resolveSha256(payloadURL: payloadURL, fallback: nil)
        guard actualHash == acceptance.payloadSHA256 else {
            throw SyncError.operationFailed("Create acceptance payload hash does not match its journal")
        }
        return try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            let existing = try SQLiteStatement(db: handle, sql: """
                SELECT vault_id, object_id, operation_type, generation, payload_id,
                       payload_size, payload_hash, target_path, expected_base_etag,
                       source_stable_id, create_acceptance_id
                FROM sync_operations_wal WHERE operation_id = ? LIMIT 1;
                """)
            existing.bindText(acceptance.operationId, at: 1)
            let code = existing.step()
            if code == SQLiteStatement.rowCode {
                guard existing.columnText(at: 0) == vaultId,
                      existing.columnText(at: 1) == acceptance.metadata.fileId,
                      existing.columnText(at: 2) == "createFile",
                      existing.columnText(at: 3) == acceptance.generationId,
                      existing.columnOptionalText(at: 4) == payloadURL.lastPathComponent,
                      existing.columnInt64(at: 5) == acceptance.metadata.size,
                      existing.columnOptionalText(at: 6) == acceptance.payloadSHA256,
                      existing.columnText(at: 7) == acceptance.targetPath,
                      existing.columnOptionalText(at: 8) == nil,
                      existing.columnOptionalText(at: 9) == acceptance.stableId,
                      existing.columnOptionalText(at: 10) == acceptance.acceptanceId else {
                    throw SyncError.operationFailed("Prepared create WAL identity is independently owned")
                }
                return CommitReceipt(generationId: acceptance.generationId,
                                     operationId: acceptance.operationId, revision: 0)
            }
            guard code == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot inspect prepared create WAL (SQLite \(code))")
            }
            let existingStatus = try itemStatus(handle: handle, objectId: acceptance.metadata.fileId)
            let acceptedAt = acceptance.metadata.localModifiedAt ?? acceptance.createdAt
            let now = acceptance.createdAt.timeIntervalSince1970
            let resolvedParentId = try resolveParentId(
                handle: handle, objectId: acceptance.metadata.fileId,
                parentId: acceptance.metadata.parentId)
            guard try !hasActiveWALOperation(handle: handle, objectId: acceptance.metadata.fileId) else {
                throw SyncError.operationFailed("Create object has independent WAL ownership")
            }
            if let existingStatus {
                guard existingStatus == "deleted" else {
                    throw SyncError.operationFailed("Create object already has independent sync_v2 ownership")
                }
                try reviveDeletedItemRow(
                    handle: handle, objectId: acceptance.metadata.fileId,
                    parentId: resolvedParentId, name: acceptance.metadata.name,
                    remotePath: acceptance.targetPath, size: acceptance.metadata.size,
                    generationId: acceptance.generationId,
                    localModifiedAt: acceptedAt.timeIntervalSince1970, now: now)
            } else {
                try insertItemRow(
                    handle: handle, objectId: acceptance.metadata.fileId,
                    parentId: resolvedParentId, name: acceptance.metadata.name,
                    isDirectory: false, remotePath: acceptance.targetPath,
                    size: acceptance.metadata.size, currentETag: nil,
                    generationId: acceptance.generationId,
                    localModifiedAt: acceptedAt.timeIntervalSince1970, now: now)
            }
            try insertGeneration(
                handle: handle, generationId: acceptance.generationId,
                objectId: acceptance.metadata.fileId, payloadPath: acceptance.payloadPath,
                size: acceptance.metadata.size, sha256: acceptance.payloadSHA256,
                acceptedName: acceptance.metadata.name, acceptedModifiedAt: acceptedAt,
                now: now)
            try insertOperation(
                handle: handle, operationId: acceptance.operationId,
                objectId: acceptance.metadata.fileId, parentId: acceptedWALParent(acceptance.metadata.parentId),
                operationType: "createFile", generationId: acceptance.generationId,
                payloadId: payloadURL.lastPathComponent,
                payloadSize: acceptance.metadata.size,
                payloadHash: acceptance.payloadSHA256, sourcePath: nil,
                targetPath: acceptance.targetPath, expectedBaseETag: nil,
                sourceStableId: acceptance.stableId,
                createAcceptanceId: acceptance.acceptanceId,
                phase: "prepared", now: now)
            let revision = try insertChangeLog(
                handle: handle, objectId: acceptance.metadata.fileId,
                changeType: "added", now: now)
            return CommitReceipt(generationId: acceptance.generationId,
                                 operationId: acceptance.operationId, revision: revision)
        }
    }

    /// Activate only this exact prepared create. Committed/sending/succeeded are
    /// already beyond this local stage and must never be reset into another PUT.
    func activatePreparedCreate(_ acceptance: SyncCreateAcceptance) throws {
        try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            let query = try SQLiteStatement(db: handle, sql: """
                SELECT phase FROM sync_operations_wal
                WHERE operation_id = ? AND vault_id = ? AND object_id = ?
                  AND generation = ? AND operation_type = 'createFile' LIMIT 1;
                """)
            query.bindText(acceptance.operationId, at: 1)
            query.bindText(vaultId, at: 2)
            query.bindText(acceptance.metadata.fileId, at: 3)
            query.bindText(acceptance.generationId, at: 4)
            guard query.step() == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Prepared create WAL is missing")
            }
            switch query.columnText(at: 0) {
            case "prepared":
                let update = try SQLiteStatement(db: handle, sql: """
                    UPDATE sync_operations_wal SET phase = 'committed', updated_at = ?
                    WHERE operation_id = ? AND vault_id = ? AND phase = 'prepared';
                    """)
                update.bindDouble(Date().timeIntervalSince1970, at: 1)
                update.bindText(acceptance.operationId, at: 2)
                update.bindText(vaultId, at: 3)
                guard update.step() == SQLiteStatement.doneCode else {
                    throw SyncError.operationFailed("Cannot activate prepared create WAL")
                }
            case "committed", "sending", "succeeded":
                return
            default:
                throw SyncError.operationFailed("Terminal or unknown create WAL phase cannot be activated")
            }
        }
    }

    func createPhase(_ acceptance: SyncCreateAcceptance) throws -> String? {
        guard !acceptance.isExcluded else { return nil }
        let statement = try SQLiteStatement(db: try syncDatabase.getHandle(), sql: """
            SELECT phase FROM sync_operations_wal
            WHERE operation_id = ? AND vault_id = ? AND object_id = ?
              AND generation = ? LIMIT 1;
            """)
        statement.bindText(acceptance.operationId, at: 1)
        statement.bindText(vaultId, at: 2)
        statement.bindText(acceptance.metadata.fileId, at: 3)
        statement.bindText(acceptance.generationId, at: 4)
        let code = statement.step()
        if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else {
            throw SyncError.operationFailed("Cannot read exact create WAL phase")
        }
        return statement.columnOptionalText(at: 0)
    }

    enum CreateAcceptanceOutcome { case pending, succeeded, superseded }

    /// Decide replay behaviour from the exact WAL row before touching the VFS,
    /// metadata or payload. `superseded` is only returned for a terminal row whose
    /// producer proves no upload may remain (delete/ignore supersession); any other
    /// terminal state stays `pending` so activation fails visibly (quarantined).
    func createOutcome(_ acceptance: SyncCreateAcceptance) throws -> CreateAcceptanceOutcome {
        guard !acceptance.isExcluded else { return .pending }
        let statement = try SQLiteStatement(db: try syncDatabase.getHandle(), sql: """
            SELECT phase, last_error_code FROM sync_operations_wal
            WHERE operation_id = ? AND vault_id = ? AND object_id = ?
              AND generation = ? LIMIT 1;
            """)
        statement.bindText(acceptance.operationId, at: 1)
        statement.bindText(vaultId, at: 2)
        statement.bindText(acceptance.metadata.fileId, at: 3)
        statement.bindText(acceptance.generationId, at: 4)
        let code = statement.step()
        if code == SQLiteStatement.doneCode { return .pending }
        guard code == SQLiteStatement.rowCode else {
            throw SyncError.operationFailed("Cannot read exact create WAL outcome")
        }
        switch statement.columnText(at: 0) {
        case "succeeded":
            return .succeeded
        case "failed" where statement.columnOptionalText(at: 1) == "superseded-by-delete":
            return .superseded
        case "cancelled" where statement.columnOptionalText(at: 1) == "IGNORED_CANCELLED":
            return .superseded
        default:
            return .pending
        }
    }

    // MARK: - REQ001-C.4.3 移动/重命名管线（AD-50 同事务安全换键）

    /// 提交一个移动/重命名操作并登记 sync_v2.db（spec §4.1 三写事务：sync_items + WAL + change_log）。
    ///
    /// AD-50 裁决：同事务安全换键（A2 显式双 id 签名）。object_id 在 move 后变更（路径/加密名派生），
    /// 故采用 INSERT 新行 + 三子表 re-point + DELETE 旧行的原子五步序（禁 DELETE+INSERT 裸操作，FK CASCADE 风险）。
    ///
    /// 四场景分级：
    /// - oldObjectId == newObjectId（Encrypted 目录 dir.id 稳定）：UPDATE in place + WAL + change_log
    /// - oldObjectId != newObjectId 且行存在（文件 move）：单行换键五步
    /// - oldObjectId != newObjectId 且 isDirectory（Direct 目录 move）：递归换键级联（子孙前缀替换）
    /// - 行不存在：用参数合成 INSERT（object_id=newId），再走 WAL + change_log（禁止跳过，防 WAL FK 失败）
    ///
    /// - Parameters:
    ///   - oldObjectId: 移动前的 object_id（旧路径/旧加密名）。
    ///   - newObjectId: 移动后的 object_id（新路径/新加密名；Encrypted 目录时 == oldObjectId）。
    ///   - parentId: 新父目录 object_id（根目录为 nil/"ROOT"/"/"）。
    ///   - name: 新显示名称。
    ///   - isDirectory: 是否目录（目录 move 且 oldId!=newId 触发子孙级联）。
    ///   - sourcePath: 旧远端路径（WAL source_path）。
    ///   - targetPath: 新远端路径（WAL target_path / sync_items.remote_path）。
    ///   - expectedBaseETag: 条件写基线 ETag（If-Match；新建/无条件写为 nil）。
    ///   - confirmed: true=远端已成功（phase='succeeded' 审计行+sync_status='synced'）；false=离线待执行（phase='committed'+sync_status='localCommitted'）。
    ///   - resultETag: AD-67 R-2——在线 move 成功后服务端返回的新 ETag（moveWithRevision 返回值清洗后透传）；
    ///     非 nil 时顶层行 etag 用之（否则保留旧行 etag），防 G-C.3 对账/后续条件写拿陈旧基线假性 412。
    ///   - suppressMoveOperation: AD-67 R-3——isLocalOnly/.nosync 纯本地改名时置 true：
    ///     换键+pending target_path 重写+change_log 照做，但**不写 WAL move 行**
    ///     （远端无此物，move 行进 WAL=D.2.1 开闸后 404/412 毒行→假 conflict）。
    /// - Returns: 提交回执（generationId=新 UUID 满足 NOT NULL，operationId，revision）。
    public func commitMove(
        oldObjectId: String,
        newObjectId: String,
        parentId: String?,
        name: String,
        isDirectory: Bool,
        sourcePath: String,
        targetPath: String,
        expectedBaseETag: String?,
        confirmed: Bool,
        resultETag: String? = nil,
        suppressMoveOperation: Bool = false,
        previousParentId: String? = nil,
        traceId: String? = nil,
        confirmedSourceStableId: String? = nil
    ) throws -> CommitReceipt {
        let generationId = UUID().uuidString
        let operationId = UUID().uuidString
        let now = Date().timeIntervalSince1970
        let syncStatus = confirmed ? "synced" : "localCommitted"
        let walPhase = confirmed ? "succeeded" : "committed"

        let receipt = try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()

            // Capture the accepted old container before rekeying. A SQL NULL old
            // parent is a real ROOT move-out, encoded separately from "no move".
            let persistedOldParent = try readItemParent(handle: handle, objectId: oldObjectId)
            let oldParentEventId: String?
            if persistedOldParent.exists {
                oldParentEventId = persistedOldParent.parentId ?? SyncChangeLogFeed.rootContainerSentinel
            } else if let previousParentId {
                oldParentEventId = ["ROOT", "/", ""].contains(previousParentId)
                    ? SyncChangeLogFeed.rootContainerSentinel : previousParentId
            } else {
                oldParentEventId = nil
            }

            // 父行防御解析（🔴-1 同型：withTransaction 内、三写之前）。
            let resolvedParentId = try resolveParentId(handle: handle, objectId: newObjectId, parentId: parentId)

            if oldObjectId == newObjectId {
                // Encrypted 目录（dir.id 稳定）：UPDATE in place，不换键
                try moveInPlace(handle: handle, objectId: newObjectId, parentId: resolvedParentId,
                               name: name, targetPath: targetPath, syncStatus: syncStatus,
                               resultETag: resultETag, now: now)
            } else {
                let oldExists = try itemExists(handle: handle, objectId: oldObjectId)
                // Direct directories are path keyed. A legacy MKCOL may not
                // have populated sync_v2's parent row, but its descendants can
                // already own durable generations. Cascade those rows even
                // if the root mirror is absent, only for a proven direct MOVE.
                let verifiedDirectDirectory = isDirectory && confirmed
                    && confirmedSourceStableId?.isEmpty == false
                    && oldObjectId == sourcePath && newObjectId == targetPath
                    && sourcePath.hasPrefix("/") && targetPath.hasPrefix("/")
                if oldExists || verifiedDirectDirectory {
                    if isDirectory {
                        // Direct 目录 move：递归换键级联（子孙前缀替换）
                        try cascadeKeySwap(handle: handle, oldObjectId: oldObjectId, newObjectId: newObjectId,
                                           oldPrefix: sourcePath, newPrefix: targetPath,
                                           parentId: resolvedParentId, name: name, targetPath: targetPath,
                                           syncStatus: syncStatus, resultETag: resultETag,
                                           verifiedDirectDirectory: verifiedDirectDirectory, now: now)
                    } else {
                        // 文件 move：单行换键五步
                        try singleRowKeySwap(handle: handle, oldObjectId: oldObjectId, newObjectId: newObjectId,
                                             parentId: resolvedParentId, name: name, isDirectory: isDirectory,
                                             targetPath: targetPath, syncStatus: syncStatus,
                                             resultETag: resultETag, now: now)
                    }
                } else {
                    // 行不存在：合成 INSERT（object_id=newId），禁止跳过（防 WAL FK 失败）
                    Logger.shared.warning(.sync,
                        "sync_v2.db MOVE row missing; synthesizing INSERT: vaultId=\(vaultId) oldObjectId=\(oldObjectId) newObjectId=\(newObjectId)")
                    try synthesizeMoveItem(handle: handle, objectId: newObjectId, parentId: resolvedParentId,
                                           name: name, isDirectory: isDirectory, targetPath: targetPath,
                                           etag: resultETag ?? expectedBaseETag, syncStatus: syncStatus, now: now)
                }
            }

            // 步4：INSERT WAL move 行（object_id=newId，operation_type='move'，payload 全 NULL，generation=新 UUID，
            //   phase=confirmed?'succeeded':'committed'，source_path/target_path/expected_base_etag 透传）
            // AD-67 R-3：isLocalOnly 纯本地改名 suppressMoveOperation=true 时跳过——远端无此物，move 行进 WAL=毒行
            if !suppressMoveOperation {
                try insertOperation(handle: handle,
                                    operationId: operationId, objectId: newObjectId, parentId: acceptedWALParent(parentId),
                                    operationType: "move", generationId: generationId,
                                    payloadId: nil, payloadSize: 0, payloadHash: nil,
                                    sourcePath: sourcePath, targetPath: targetPath,
                                    expectedBaseETag: expectedBaseETag,
                                    sourceStableId: confirmed ? confirmedSourceStableId : nil,
                                    phase: walPhase, traceId: traceId, now: now)
                // A synchronous, confirmed legacy MOVE has no later worker
                // completion callback. Record only its own returned strong revision
                // in the exact acceptance row, atomically with the WAL receipt.
                // Unknown revisions and historical rows remain unverified.
                if confirmed, let owner = confirmedSourceStableId, !owner.isEmpty,
                   let tag = try? StorageContentVerification.mutationETag(resultETag, required: true) {
                    let proof = try SQLiteStatement(db: handle, sql: """
                        UPDATE sync_namespace_acceptances SET confirmed_etag=?
                        WHERE operation_id=? AND vault_id=? AND object_id=? AND source_stable_id=?
                          AND current_target_path=? AND operation_type='move' AND state='confirmed' AND confirmed_etag IS NULL;
                        """)
                    proof.bindText(tag, at: 1); proof.bindText(operationId, at: 2); proof.bindText(vaultId, at: 3)
                    proof.bindText(newObjectId, at: 4); proof.bindText(owner, at: 5); proof.bindText(targetPath, at: 6)
                    guard proof.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: handle) == 1 else {
                        throw SyncError.operationFailed("Cannot persist exact confirmed legacy MOVE revision")
                    }
                }
            }

            // 步4.5（AD-50 step 5）：幂等 UPDATE pending createFile/createDir WAL 的 target_path
            //   （本地未上传文件改名后，防执行器上传旧路径；正常 move 时影响 0 行）
            try updatePendingUploadTargetPath(handle: handle, objectId: newObjectId, targetPath: targetPath, now: now)

            // 步5：INSERT change_log（object_id=newId，change_type='updated'）
            let revision = try insertChangeLog(handle: handle,
                                               objectId: newObjectId, changeType: "updated", now: now,
                                               oldParentId: oldParentEventId)

            return CommitReceipt(generationId: generationId, operationId: operationId, revision: revision)
        }
        if !confirmed && !suppressMoveOperation {
            SyncWALLegacyLinkHandoff.register(
                operationId: receipt.operationId, vaultId: vaultId, objectId: newObjectId,
                operationType: "move", payloadPath: nil, name: name,
                parentId: parentId, sourcePath: sourcePath, targetPath: targetPath,
                isDirectory: isDirectory)
        }
        return receipt
    }

    // MARK: - REQ001-C.4.5 删除管线（墓碑，AD-52 方案 B）

    /// spec §2.1 PendingDelete 前门：同事务五写（spec §4.1 四写变体 + 防复活取消）。
    ///
    /// AD-52 八裁决全 A：R-1A 同事务五写含墓碑（幂等守卫 SELECT 防增殖）；R-3A 目录子孙同事务级联
    /// pendingDelete+子孙墓碑；R-4A 适配现 10 列 DDL（recovery_payload_id=NULL+retention_until=deleted_at
    /// 零窗口=O-07 语义，INSERT 显式绑 10 列不依赖 DEFAULT）；R-6A 零 BackupStore 引用。
    ///
    /// 单事务五写（BEGIN IMMEDIATE，任一失败整体 ROLLBACK）：
    ///   ① sync_items upsert → sync_status='pendingDelete'（存在则仅改状态+updated_at，§2.2 父子映射完整保留；
    ///      不存在则 INSERT 最小行）。
    ///   ② sync_tombstones INSERT 最小集（幂等守卫 SELECT remote_confirmed=0；10 列显式绑定：
    ///      recovery_payload_id=NULL、retention_until=deleted_at=零窗口=O-07 口径）。
    ///   ③ 目录级联（isDirectory=true）：vault 内 parent_id recursive CTE 为权威树关系；
    ///      仅无冲突显式父关系的旧行使用 instr 严格 `/` 边界路径回退，子孙墓碑同事务写入。
    ///   ④ cancelPendingWAL 防复活：UPDATE phase='failed' WHERE phase IN('prepared','committed')
    ///      AND operation_type!='delete'（排除自身 delete 行；pending/sending move 先整事务拒绝，
    ///      其他 sending 在途不动=执行器语境，留 G-C.3 对账）。
    ///   ⑤ sync_operations_wal INSERT delete（phase='committed'，source_path/payload 全 NULL，generation=新 UUID 满足 NOT NULL）。
    ///   ⑥ sync_change_log INSERT 'deleted'（enumerateChanges 消费源，spec §3 表 6）。
    ///
    /// item_generations 不写行（无 payload，同 C.4.3 commitMove R-3 口径）。
    /// 远端确认翻转（remote_confirmed=1/sync_status='deleted'）由方案 B JournalRecovery.confirmTombstoneRemoteDeleted 承担。
    ///
    /// - Parameters:
    ///   - objectId: 稳定逻辑 ID（UUIDv4 或 fileId/dirId）。
    ///   - parentId: 父目录 object_id（根目录为 nil/"ROOT"/"/"）。
    ///   - name: 显示名称（墓碑 last_known_name）。
    ///   - isDirectory: 是否目录（true 触发子孙级联）。
    ///   - remotePath: 远端物理路径/密文路径（D.1.3 透传，不合成加密路径——C.4.5 不自合成）。
    ///   - expectedBaseETag: 条件写基线 ETag（If-Match；墓碑 base_etag；无条件写为 nil）。
    /// - Returns: 提交回执（generationId=新 UUID 满足 NOT NULL，operationId，revision）。
    public func commitDelete(
        objectId: String,
        parentId: String?,
        name: String,
        isDirectory: Bool,
        remotePath: String,
        expectedBaseETag: String?,
        sourceStableId: String? = nil,
        traceId: String? = nil
    ) throws -> CommitReceipt {
        let generationId = UUID().uuidString
        let operationId = UUID().uuidString
        let now = Date().timeIntervalSince1970

        let receipt = try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()

            // 父行防御解析（🔴-1 同型：withTransaction 内、五写之前）。
            let resolvedParentId = try resolveParentId(handle: handle, objectId: objectId, parentId: parentId)

            // ① sync_items upsert → pendingDelete
            let existed = try itemExists(handle: handle, objectId: objectId)
            if existed {
                try markItemPendingDelete(handle: handle, objectId: objectId, now: now)
            } else {
                try insertItemRowForDelete(handle: handle, objectId: objectId, parentId: resolvedParentId,
                                           name: name, isDirectory: isDirectory, remotePath: remotePath,
                                           etag: expectedBaseETag, generationId: generationId, now: now)
            }

            // A move can be carrying the only copy out of this subtree. Do not
            // cancel it as an ordinary pending writer: roll back this whole v2
            // delete intent and let the durable legacy deletion wait/retry.
            try assertNoPendingMoveInDeleteScope(handle: handle, objectId: objectId,
                                                 isDirectory: isDirectory)

            // ② sync_tombstones INSERT 最小集（幂等守卫 SELECT remote_confirmed=0）
            try insertTombstone(handle: handle, objectId: objectId, name: name,
                                remotePath: remotePath, baseEtag: expectedBaseETag, now: now)

            // ③ 目录级联（isDirectory=true）：子孙 pendingDelete + 子孙墓碑
            if isDirectory {
                try cascadeDescendantsPendingDelete(handle: handle, parentRemotePath: remotePath,
                                                     parentObjectId: objectId, now: now)
            }

            // ④ cancelPendingWAL 防复活（排除 delete 操作类型，'sending' 在途不动）
            try cancelPendingWAL(handle: handle, objectId: objectId, now: now)
            if isDirectory {
                try cancelPendingWALDescendants(handle: handle, parentRemotePath: remotePath,
                                                 parentObjectId: objectId, now: now)
            }

            // ⑤ sync_operations_wal INSERT delete（phase='committed'，payload/source 全 NULL）
            try insertOperation(handle: handle,
                                operationId: operationId, objectId: objectId, parentId: acceptedWALParent(parentId),
                                operationType: "delete", generationId: generationId,
                                payloadId: nil, payloadSize: 0, payloadHash: nil,
                                sourcePath: nil, targetPath: remotePath,
                                expectedBaseETag: expectedBaseETag, sourceStableId: sourceStableId, phase: "committed", traceId: traceId, now: now)

            // ⑥ sync_change_log INSERT 'deleted'
            let revision = try insertChangeLog(handle: handle,
                                               objectId: objectId, changeType: "deleted", now: now)

            return CommitReceipt(generationId: generationId, operationId: operationId, revision: revision)
        }
        SyncWALLegacyLinkHandoff.register(
            operationId: receipt.operationId, vaultId: vaultId, objectId: objectId,
            operationType: "delete", payloadPath: nil, name: name,
            parentId: parentId, sourcePath: nil, targetPath: remotePath,
            isDirectory: isDirectory)
        return receipt
    }

    /// Journal-first ordinary-file deletion preserves pending upload predecessors.
    func prepareFileDeleteAcceptance(_ intent: SyncFileDeleteAcceptance) throws {
        guard intent.vaultId == vaultId else { throw SyncError.operationFailed("Delete acceptance vault mismatch") }
        try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            let json = try JSONEncoder().encode(intent)
            let existing = try SQLiteStatement(db: handle, sql: "SELECT intent_json FROM sync_namespace_file_deletions WHERE operation_id=?;")
            existing.bindText(intent.operationId, at: 1)
            let code = existing.step()
            if code == SQLiteStatement.rowCode {
                guard try JSONDecoder().decode(SyncFileDeleteAcceptance.self, from: Data(existing.columnText(at: 0).utf8)) == intent else { throw SyncError.operationFailed("Deletion acceptance identity changed") }
                return
            }
            guard code == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot inspect file delete acceptance") }
            let now = intent.createdAt.timeIntervalSince1970
            let parent = try resolveParentId(handle: handle, objectId: intent.objectId, parentId: intent.parentId)
            if try itemExists(handle: handle, objectId: intent.objectId) {
                let owner = try SQLiteStatement(db: handle, sql: "SELECT name,remote_path,is_directory FROM sync_items WHERE vault_id=? AND object_id=?;")
                owner.bindText(vaultId, at: 1); owner.bindText(intent.objectId, at: 2)
                guard owner.step() == SQLiteStatement.rowCode, owner.columnText(at: 0) == intent.name,
                      owner.columnText(at: 1) == intent.targetPath, !owner.columnBool(at: 2) else { throw SyncError.operationFailed("Delete acceptance mirror mismatch") }
                try markItemPendingDelete(handle: handle, objectId: intent.objectId, now: now)
            } else {
                try insertItemRowForDelete(handle: handle, objectId: intent.objectId, parentId: parent, name: intent.name,
                    isDirectory: false, remotePath: intent.targetPath, etag: intent.baseETag, generationId: intent.generationId, now: now)
            }
            try assertNoUnverifiedManagedMoveInFileDelete(handle: handle, intent: intent)
            try insertTombstone(handle: handle, objectId: intent.objectId, name: intent.name, remotePath: intent.targetPath, baseEtag: intent.baseETag, now: now)
            if let c = intent.cancelledUnsentCreate ?? intent.cancelledUnsentEdit {
                guard intent.cancelledUnsentCreate == nil || intent.cancelledUnsentEdit == nil else { throw SyncError.operationFailed("Ambiguous upload cancellation") }
                try cancelExactUnsentUpload(handle: handle, owner: intent.cancellationOwner, upload: c,
                    kind: intent.cancelledUnsentCreate != nil ? "createFile" : "modifyContent", now: now)
            }
            try insertOperation(handle: handle, operationId: intent.operationId, objectId: intent.objectId,
                parentId: acceptedWALParent(intent.parentId), operationType: "delete", generationId: intent.generationId,
                payloadId: nil, payloadSize: 0, payloadHash: nil, sourcePath: nil, targetPath: intent.targetPath,
                expectedBaseETag: intent.baseETag, sourceStableId: intent.stableId, phase: "prepared", now: now)
            _ = try insertChangeLog(handle: handle, objectId: intent.objectId, changeType: "deleted", now: now)
            let record = try SQLiteStatement(db: handle, sql: "INSERT INTO sync_namespace_file_deletions(operation_id,legacy_item_id,acceptance_id,vault_id,object_id,stable_id,target_path,predecessor_operation_id,intent_json) VALUES (?,?,?,?,?,?,?,?,?);")
            record.bindText(intent.operationId, at: 1); record.bindText(intent.legacyItemId, at: 2); record.bindText(intent.acceptanceId, at: 3)
            record.bindText(vaultId, at: 4); record.bindText(intent.objectId, at: 5); record.bindText(intent.stableId, at: 6)
            record.bindText(intent.targetPath, at: 7); record.bindOptionalText(intent.predecessorOperationId, at: 8)
            record.bindText(String(decoding: json, as: UTF8.self), at: 9)
            guard record.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist file delete evidence") }
        }
    }

    private func cancelExactUnsentUpload(handle: OpaquePointer, owner: UnsentUploadOwnerContext,
                                         upload c: UnsentMutationCancellation, kind: String, now: Double) throws {
        guard owner.vaultId == vaultId, ["createFile", "modifyContent", "createDir"].contains(kind),
              owner.predecessorOperationId == c.operationId,
              (kind != "modifyContent" ? owner.baseETag == nil : ContentRevision.canonicalStrongETag(owner.baseETag) != nil) else {
            throw SyncError.operationFailed("Unsent upload cancellation baseline differs")
        }
        let q = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_operations_wal SET phase='failed',last_error_code='superseded-by-delete',
                last_error_message='Exact never-dispatched upload cancelled by deletion',updated_at=?
            WHERE operation_id=? AND vault_id=? AND object_id=? AND source_stable_id=? AND target_path=?
              AND generation=? AND operation_type=? AND phase IN ('prepared','committed') AND retry_count=0 AND expected_base_etag IS ?
              AND EXISTS (SELECT 1 FROM sync_namespace_acceptances a WHERE a.operation_id=sync_operations_wal.operation_id
                AND a.vault_id=sync_operations_wal.vault_id AND a.object_id=sync_operations_wal.object_id
                AND a.source_stable_id=sync_operations_wal.source_stable_id AND a.current_target_path=sync_operations_wal.target_path
                AND a.attempted=0 AND a.state IN ('prepared','committed'));
            """)
        q.bindDouble(now, at: 1); q.bindText(c.operationId, at: 2); q.bindText(vaultId, at: 3)
        q.bindText(owner.objectId, at: 4); q.bindText(owner.stableId, at: 5); q.bindText(owner.targetPath, at: 6); q.bindText(c.generationId, at: 7)
        q.bindText(kind, at: 8); q.bindOptionalText(owner.baseETag, at: 9)
        guard q.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: handle) == 1 else {
            throw SyncError.operationFailed("Exact unsent upload changed before cancellation")
        }
    }

    /// Strict exception to the original pending-move refusal: an ordinary
    /// file's persisted ordered MOVE predecessor owns this exact stable key.
    /// It must be in the explicit ancestor chain of the current projected
    /// destination; unrelated/missing/ordinary move rows still block deletion.
    private func assertNoUnverifiedManagedMoveInFileDelete(handle: OpaquePointer, intent: SyncFileDeleteAcceptance) throws {
        let moves = try SQLiteStatement(db: handle, sql: """
            SELECT w.operation_id,w.object_id,w.source_stable_id,w.generation,w.source_path,w.target_path,m.intent_json,a.sequence
            FROM sync_operations_wal w LEFT JOIN sync_namespace_file_moves m ON m.operation_id=w.operation_id
            LEFT JOIN sync_namespace_acceptances a ON a.operation_id=w.operation_id
            WHERE w.vault_id=? AND w.operation_type='move' AND w.phase IN ('prepared','committed','sending')
              AND (w.object_id=? OR w.source_path=?);
            """)
        moves.bindText(vaultId, at: 1); moves.bindText(intent.objectId, at: 2); moves.bindText(intent.targetPath, at: 3)
        while true {
            let code = moves.step(); if code == SQLiteStatement.doneCode { return }
            guard code == SQLiteStatement.rowCode, let predecessor = intent.predecessorOperationId,
                  moves.columnText(at: 1) == intent.objectId, moves.columnOptionalText(at: 2) == intent.stableId,
                  let json = moves.columnOptionalText(at: 6), moves.columnInt64(at: 7) > 0 else { throw DeleteBlockedByPendingMoveError() }
            let sequence = moves.columnInt64(at: 7)
            let m = try JSONDecoder().decode(SyncFileMoveAcceptance.self, from: Data(json.utf8))
            guard m.operationId == moves.columnText(at: 0), m.objectId == intent.objectId, m.stableId == intent.stableId,
                  m.vaultId == vaultId, m.generationId == moves.columnText(at: 3), m.sourcePath == moves.columnOptionalText(at: 4),
                  m.targetPath == moves.columnText(at: 5) else { throw DeleteBlockedByPendingMoveError() }
            let dependency = try SQLiteStatement(db: handle, sql: """
                WITH RECURSIVE ancestors(sequence) AS (
                    SELECT sequence FROM sync_namespace_acceptances WHERE operation_id=? AND vault_id=? AND source_stable_id=? AND object_id=? AND current_target_path=?
                    UNION SELECT d.predecessor_sequence FROM sync_namespace_acceptance_dependencies d JOIN ancestors p ON p.sequence=d.sequence
                ) SELECT 1 FROM ancestors WHERE sequence=? LIMIT 1;
                """)
            dependency.bindText(predecessor, at: 1); dependency.bindText(vaultId, at: 2); dependency.bindText(intent.stableId, at: 3)
            dependency.bindText(intent.objectId, at: 4); dependency.bindText(intent.targetPath, at: 5); dependency.bindInt64(sequence, at: 6)
            guard dependency.step() == SQLiteStatement.rowCode else { throw DeleteBlockedByPendingMoveError() }
        }
    }

    func activateFileDeleteAcceptance(_ intent: SyncFileDeleteAcceptance) throws {
        try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            let s = try SQLiteStatement(db: handle, sql: "UPDATE sync_operations_wal SET phase='committed' WHERE vault_id=? AND operation_id=? AND object_id=? AND source_stable_id=? AND generation=? AND phase IN ('prepared','committed');")
            s.bindText(vaultId, at: 1); s.bindText(intent.operationId, at: 2); s.bindText(intent.objectId, at: 3)
            s.bindText(intent.stableId, at: 4); s.bindText(intent.generationId, at: 5)
            guard s.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: handle) == 1 else { throw SyncError.operationFailed("Cannot activate exact deletion") }
        }
    }

    /// Keep all earlier immutable upload targets unchanged; MOVE is its own
    /// accepted operation on the same stable local owner.
    func prepareFileMoveAcceptance(_ m: SyncFileMoveAcceptance) throws {
        guard m.vaultId == vaultId else { throw SyncError.operationFailed("Move acceptance vault mismatch") }
        try syncDatabase.withTransaction {
            let h = try syncDatabase.getHandle()
            let existing = try SQLiteStatement(db: h, sql: "SELECT intent_json FROM sync_namespace_file_moves WHERE operation_id=?;")
            existing.bindText(m.operationId, at: 1)
            let code = existing.step()
            if code == SQLiteStatement.rowCode {
                guard try JSONDecoder().decode(SyncFileMoveAcceptance.self, from: Data(existing.columnText(at: 0).utf8)) == m else { throw SyncError.operationFailed("Move acceptance identity changed") }
                try FileMoveTargetAuthority(db:syncDatabase,vaultId:vaultId).validate(m,insertEdges:false,requireConfirmed:false)
                return
            }
            guard code == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot inspect move acceptance") }
            let now = m.createdAt.timeIntervalSince1970
            let parent = try resolveParentId(handle: h, objectId: m.objectId, parentId: m.newParentId)
            if try itemExists(handle: h, objectId: m.objectId) {
                let owner = try SQLiteStatement(db: h, sql: "SELECT name,remote_path,is_directory FROM sync_items WHERE vault_id=? AND object_id=?;")
                owner.bindText(vaultId, at: 1); owner.bindText(m.objectId, at: 2)
                guard owner.step() == SQLiteStatement.rowCode, owner.columnText(at: 0) == m.oldName,
                      owner.columnText(at: 1) == m.sourcePath, !owner.columnBool(at: 2) else { throw SyncError.operationFailed("Move acceptance mirror mismatch") }
                try moveInPlace(handle: h, objectId: m.objectId, parentId: parent, name: m.newName,
                    targetPath: m.targetPath, syncStatus: "localCommitted", now: now)
            } else { try synthesizeMoveItem(handle: h, objectId: m.objectId, parentId: parent, name: m.newName,
                isDirectory: false, targetPath: m.targetPath, etag: m.baseETag, syncStatus: "localCommitted", now: now) }
            try insertOperation(handle: h, operationId: m.operationId, objectId: m.objectId, parentId: acceptedWALParent(m.newParentId),
                operationType: "move", generationId: m.generationId, payloadId: nil, payloadSize: 0, payloadHash: nil,
                sourcePath: m.sourcePath, targetPath: m.targetPath, expectedBaseETag: m.baseETag, sourceStableId: m.stableId, phase: "prepared", now: now)
            try FileMoveTargetAuthority(db:syncDatabase,vaultId:vaultId).validate(m,insertEdges:true,requireConfirmed:false)
            _ = try insertChangeLog(handle: h, objectId: m.objectId, changeType: "updated", now: now, oldParentId: acceptedWALParent(m.oldParentId))
            let s = try SQLiteStatement(db: h, sql: "INSERT INTO sync_namespace_file_moves(operation_id,legacy_item_id,acceptance_id,vault_id,object_id,stable_id,source_path,target_path,predecessor_operation_id,intent_json) VALUES (?,?,?,?,?,?,?,?,?,?);")
            s.bindText(m.operationId, at: 1); s.bindText(m.legacyItemId, at: 2); s.bindText(m.acceptanceId, at: 3)
            s.bindText(vaultId, at: 4); s.bindText(m.objectId, at: 5); s.bindText(m.stableId, at: 6)
            s.bindText(m.sourcePath, at: 7); s.bindText(m.targetPath, at: 8); s.bindOptionalText(m.predecessorOperationId, at: 9)
            s.bindText(String(decoding: try JSONEncoder().encode(m), as: UTF8.self), at: 10)
            guard s.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist move evidence") }
        }
    }

    func activateFileMoveAcceptance(_ m: SyncFileMoveAcceptance) throws {
        try syncDatabase.withTransaction {
            let h = try syncDatabase.getHandle()
            let s = try SQLiteStatement(db: h, sql: "UPDATE sync_operations_wal SET phase='committed' WHERE vault_id=? AND operation_id=? AND object_id=? AND source_stable_id=? AND generation=? AND phase IN ('prepared','committed');")
            s.bindText(vaultId, at: 1); s.bindText(m.operationId, at: 2); s.bindText(m.objectId, at: 3)
            s.bindText(m.stableId, at: 4); s.bindText(m.generationId, at: 5)
            guard s.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: h) == 1 else { throw SyncError.operationFailed("Cannot activate exact move") }
        }
    }

    func prepareDirectoryMoveAcceptance(_ m:SyncDirectoryMoveAcceptance) throws {
        let p=m.projection
        guard p.vaultId==vaultId else {throw SyncError.operationFailed("Directory MOVE vault changed")}
        try syncDatabase.withTransaction {
            let h=try syncDatabase.getHandle()
            let existing=try SQLiteStatement(db:h,sql:"SELECT intent_json FROM sync_namespace_directory_moves WHERE operation_id=?;")
            existing.bindText(m.operationId,at:1)
            let code=existing.step()
            if code==SQLiteStatement.rowCode {
                guard try JSONDecoder().decode(SyncDirectoryMoveAcceptance.self,from:Data(existing.columnText(at:0).utf8))==m else {throw SyncError.operationFailed("Directory MOVE journal intent changed")}
                return
            }
            guard code==SQLiteStatement.doneCode else {throw SyncError.operationFailed("Cannot inspect directory MOVE journal")}
            let now=m.createdAt.timeIntervalSince1970
            let parent=try resolveParentId(handle:h,objectId:p.objectId,parentId:p.newParentId)
            if try itemExists(handle:h,objectId:p.objectId) {
                let row=try SQLiteStatement(db:h,sql:"SELECT name,remote_path,is_directory,sync_status FROM sync_items WHERE vault_id=? AND object_id=?;")
                row.bindText(vaultId,at:1);row.bindText(p.objectId,at:2)
                guard row.step()==SQLiteStatement.rowCode,row.columnText(at:0)==p.oldName,row.columnText(at:1)==p.sourcePath,row.columnBool(at:2),
                      !["pendingDelete","deleted"].contains(row.columnText(at:3)) else {throw SyncError.operationFailed("Directory MOVE mirror owner changed")}
                try moveInPlace(handle:h,objectId:p.objectId,parentId:parent,name:p.newName,targetPath:p.targetPath,syncStatus:"localCommitted",now:now)
            } else {
                try synthesizeMoveItem(handle:h,objectId:p.objectId,parentId:parent,name:p.newName,isDirectory:true,targetPath:p.targetPath,etag:nil,syncStatus:"localCommitted",now:now)
            }
            try insertOperation(handle:h,operationId:m.operationId,objectId:p.objectId,parentId:acceptedWALParent(p.newParentId),
                operationType:"move",generationId:m.generationId,payloadId:nil,payloadSize:0,payloadHash:nil,sourcePath:p.sourcePath,
                targetPath:p.targetPath,expectedBaseETag:m.sourceBaseline?.pointerETag,sourceStableId:p.stableId,phase:"prepared",now:now)
            for proof in m.childPredecessors + (m.sourcePredecessor.map{[$0]} ?? []) {
                let edge=try SQLiteStatement(db:h,sql:"""
                    INSERT OR IGNORE INTO sync_namespace_acceptance_dependencies(sequence,predecessor_sequence)
                    SELECT current.sequence,prior.sequence FROM sync_namespace_acceptances current, sync_namespace_acceptances prior
                    WHERE current.operation_id=? AND prior.operation_id=? AND prior.vault_id=current.vault_id
                      AND prior.sequence=? AND prior.object_id=? AND prior.source_stable_id=? AND prior.current_target_path=?
                      AND prior.operation_type=? AND prior.state IN ('committed','sending','confirmed');
                    """)
                edge.bindText(m.operationId,at:1);edge.bindText(proof.operationId,at:2);edge.bindInt64(proof.sequence,at:3)
                edge.bindText(proof.objectId,at:4);edge.bindText(proof.stableId,at:5);edge.bindText(proof.targetPath,at:6);edge.bindText(proof.kind,at:7)
                guard edge.step()==SQLiteStatement.doneCode else {throw SyncError.operationFailed("Cannot record directory MOVE exact predecessor")}
                let verify=try SQLiteStatement(db:h,sql:"SELECT 1 FROM sync_namespace_acceptance_dependencies d JOIN sync_namespace_acceptances a ON a.sequence=d.sequence WHERE a.operation_id=? AND d.predecessor_sequence=?;")
                verify.bindText(m.operationId,at:1);verify.bindInt64(proof.sequence,at:2)
                guard verify.step()==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Directory MOVE explicit predecessor edge missing")}
            }
            if let predecessor=m.targetPredecessorOperationId {
                let edge=try SQLiteStatement(db:h,sql:"""
                    INSERT OR IGNORE INTO sync_namespace_acceptance_dependencies(sequence,predecessor_sequence)
                    SELECT a.sequence,prior.sequence FROM sync_namespace_acceptances a, sync_namespace_acceptances prior
                    WHERE a.operation_id=? AND prior.operation_id=? AND a.vault_id=prior.vault_id
                      AND ((prior.operation_type='delete' AND prior.current_target_path=a.accepted_target_path AND EXISTS (
                          SELECT 1 FROM sync_directory_delete_plans d WHERE d.operation_id=prior.operation_id AND d.acceptance_id=? AND d.root_object_id<>a.object_id))
                        OR (prior.operation_type='move' AND prior.accepted_source_path=a.accepted_target_path AND prior.current_target_path<>a.accepted_target_path AND EXISTS (
                          SELECT 1 FROM sync_namespace_directory_moves m WHERE m.operation_id=prior.operation_id AND m.acceptance_id=?)));
                    """)
                edge.bindText(m.operationId,at:1);edge.bindText(predecessor,at:2)
                edge.bindOptionalText(p.priorDeleteToken,at:3);edge.bindOptionalText(p.priorMoveToken,at:4)
                guard edge.step()==SQLiteStatement.doneCode else {throw SyncError.operationFailed("Cannot persist prior directory target slot edge")}
                let verify=try SQLiteStatement(db:h,sql:"SELECT 1 FROM sync_namespace_acceptance_dependencies d JOIN sync_namespace_acceptances a ON a.sequence=d.sequence JOIN sync_namespace_acceptances prior ON prior.sequence=d.predecessor_sequence WHERE a.operation_id=? AND prior.operation_id=?;")
                verify.bindText(m.operationId,at:1);verify.bindText(predecessor,at:2)
                guard verify.step()==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Directory MOVE prior target edge missing")}
            }
            let s=try SQLiteStatement(db:h,sql:"INSERT INTO sync_namespace_directory_moves(operation_id,legacy_item_id,vault_id,object_id,stable_id,acceptance_id,generation_id,source_path,target_path,source_predecessor_operation_id,target_predecessor_operation_id,intent_json) VALUES (?,?,?,?,?,?,?,?,?,?,?,?);")
            s.bindText(m.operationId,at:1);s.bindText(m.legacyItemId,at:2);s.bindText(p.vaultId,at:3);s.bindText(p.objectId,at:4);s.bindText(p.stableId,at:5)
            s.bindText(p.acceptanceToken,at:6);s.bindText(m.generationId,at:7);s.bindText(p.sourcePath,at:8);s.bindText(p.targetPath,at:9)
            s.bindOptionalText(m.sourcePredecessor?.operationId,at:10);s.bindOptionalText(m.targetPredecessorOperationId,at:11)
            s.bindText(String(decoding:try JSONEncoder().encode(m),as:UTF8.self),at:12)
            guard s.step()==SQLiteStatement.doneCode else {throw SyncError.operationFailed("Cannot persist directory MOVE exact intent")}
            _=try insertChangeLog(handle:h,objectId:p.objectId,changeType:"updated",now:now,oldParentId:acceptedWALParent(p.oldParentId))
        }
    }

    // Finder caches capabilities per item. Reuse the bounded, verified move
    // manifest and one prepared statement. Do not walk the vault or hydrate files.
    static func refreshMoveDescendants(_ projection: AcceptedDirectoryMoveProjection,
                                       handle: OpaquePointer, phase: String) throws {
        guard !projection.descendants.isEmpty else { return }
        let statement = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at, event_id)
            SELECT vault_id, object_id, 'updated', ?, ? FROM sync_items
            WHERE vault_id=? AND object_id=? AND remote_path=? AND sync_status NOT IN ('pendingDelete','deleted')
            ON CONFLICT(vault_id,event_id) WHERE event_id IS NOT NULL DO NOTHING;
            """)
        let now = Date().timeIntervalSince1970
        for child in projection.descendants {
            statement.reset()
            statement.bindDouble(now, at: 1)
            statement.bindText("move-permissions:\(projection.acceptanceToken):\(phase):\(child.stableId)", at: 2)
            statement.bindText(projection.vaultId, at: 3)
            statement.bindText(child.objectId, at: 4)
            statement.bindText(child.entryPath, at: 5)
            guard statement.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot publish directory move permissions")
            }
        }
    }

    func activateDirectoryMoveAcceptance(_ m:SyncDirectoryMoveAcceptance) throws {
        try syncDatabase.withTransaction {
            let h=try syncDatabase.getHandle()
            let s=try SQLiteStatement(db:h,sql:"UPDATE sync_operations_wal SET phase='committed' WHERE operation_id=? AND vault_id=? AND generation=? AND object_id=? AND source_stable_id=? AND phase IN ('prepared','committed');")
            s.bindText(m.operationId,at:1);s.bindText(m.projection.vaultId,at:2);s.bindText(m.generationId,at:3)
            s.bindText(m.projection.objectId,at:4);s.bindText(m.projection.stableId,at:5)
            guard s.step()==SQLiteStatement.doneCode,SQLiteConnection.changesCount(on:h)==1 else {throw SyncError.operationFailed("Cannot activate exact directory MOVE")}
            try Self.refreshMoveDescendants(m.projection, handle: h, phase: "accepted")
        }
    }

    func prepareDirectoryCreateAcceptance(_ m: SyncDirectoryCreateAcceptance) throws {
        guard m.vaultId == vaultId else { throw SyncError.operationFailed("Directory create vault mismatch") }
        try syncDatabase.withTransaction {
            let h=try syncDatabase.getHandle()
            let existing=try SQLiteStatement(db:h,sql:"SELECT intent_json FROM sync_namespace_directory_creates WHERE operation_id=?;")
            existing.bindText(m.operationId,at:1)
            let code=existing.step()
            if code==SQLiteStatement.rowCode {
                guard try JSONDecoder().decode(SyncDirectoryCreateAcceptance.self,from:Data(existing.columnText(at:0).utf8))==m else { throw SyncError.operationFailed("Directory creation acceptance identity changed") }
                return
            }
            guard code==SQLiteStatement.doneCode,try !itemExists(handle:h,objectId:m.objectId) else { throw SyncError.operationFailed("Directory create object already owned") }
            let now=m.createdAt.timeIntervalSince1970
            let parent=try resolveParentId(handle:h,objectId:m.objectId,parentId:m.parentId)
            try synthesizeMoveItem(handle:h,objectId:m.objectId,parentId:parent,name:m.name,isDirectory:true,targetPath:m.targetPath,
                etag:nil,syncStatus:"localCommitted",now:now)
            try insertOperation(handle:h,operationId:m.operationId,objectId:m.objectId,parentId:acceptedWALParent(m.parentId),
                operationType:"createDir",generationId:m.generationId,payloadId:nil,payloadSize:0,payloadHash:nil,
                sourcePath:nil,targetPath:m.targetPath,expectedBaseETag:nil,sourceStableId:m.stableId,phase:"prepared",now:now)
            if let predecessor=m.priorDeleteOperationId {
                guard (m.priorDeleteToken != nil) != (m.priorMoveToken != nil) else {throw SyncError.operationFailed("Directory create prior-slot token missing or ambiguous")}
                let d=try SQLiteStatement(db:h,sql:"""
                    INSERT OR IGNORE INTO sync_namespace_acceptance_dependencies(sequence,predecessor_sequence)
                    SELECT a.sequence,p.sequence FROM sync_namespace_acceptances a JOIN sync_namespace_acceptances p ON p.operation_id=?
                    WHERE a.operation_id=? AND a.vault_id=p.vault_id AND a.source_stable_id<>p.source_stable_id
                      AND ((p.operation_type='delete' AND a.accepted_target_path=p.current_target_path AND EXISTS (
                        SELECT 1 FROM sync_directory_delete_plans old WHERE old.operation_id=p.operation_id AND old.acceptance_id=? AND old.root_object_id<>a.object_id))
                       OR (p.operation_type='move' AND a.accepted_target_path=p.accepted_source_path AND p.current_target_path<>a.accepted_target_path AND EXISTS (
                        SELECT 1 FROM sync_namespace_directory_moves old WHERE old.operation_id=p.operation_id AND old.acceptance_id=? AND old.object_id<>a.object_id)));
                    """)
                d.bindText(predecessor,at:1);d.bindText(m.operationId,at:2);d.bindOptionalText(m.priorDeleteToken,at:3);d.bindOptionalText(m.priorMoveToken,at:4)
                guard d.step()==SQLiteStatement.doneCode else {throw SyncError.operationFailed("Cannot bind exact prior directory slot")}
                let edge=try SQLiteStatement(db:h,sql:"SELECT 1 FROM sync_namespace_acceptance_dependencies d JOIN sync_namespace_acceptances a ON a.sequence=d.sequence JOIN sync_namespace_acceptances p ON p.sequence=d.predecessor_sequence WHERE a.operation_id=? AND p.operation_id=?;")
                edge.bindText(m.operationId,at:1);edge.bindText(predecessor,at:2)
                guard edge.step()==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Directory create prior-slot edge absent")}
            } else if m.priorDeleteToken != nil || m.priorMoveToken != nil {throw SyncError.operationFailed("Unexpected directory create prior slot token")}
            let s=try SQLiteStatement(db:h,sql:"INSERT INTO sync_namespace_directory_creates(operation_id,legacy_item_id,vault_id,object_id,stable_id,acceptance_id,generation_id,target_path,predecessor_operation_id,intent_json) VALUES (?,?,?,?,?,?,?,?,?,?);")
            s.bindText(m.operationId,at:1);s.bindText(m.legacyItemId,at:2);s.bindText(m.vaultId,at:3);s.bindText(m.objectId,at:4)
            s.bindText(m.stableId,at:5);s.bindText(m.acceptanceId,at:6);s.bindText(m.generationId,at:7);s.bindText(m.targetPath,at:8)
            s.bindOptionalText(m.priorDeleteOperationId,at:9);s.bindText(String(decoding:try JSONEncoder().encode(m),as:UTF8.self),at:10)
            guard s.step()==SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist directory create identity") }
            _=try insertChangeLog(handle:h,objectId:m.objectId,changeType:"added",now:now)
        }
    }

    func activateDirectoryCreateAcceptance(_ m: SyncDirectoryCreateAcceptance) throws {
        try syncDatabase.withTransaction {
            let h=try syncDatabase.getHandle()
            let s=try SQLiteStatement(db:h,sql:"UPDATE sync_operations_wal SET phase='committed' WHERE operation_id=? AND vault_id=? AND generation=? AND object_id=? AND source_stable_id=? AND phase IN ('prepared','committed');")
            s.bindText(m.operationId,at:1);s.bindText(m.vaultId,at:2);s.bindText(m.generationId,at:3)
            s.bindText(m.objectId,at:4);s.bindText(m.stableId,at:5)
            guard s.step()==SQLiteStatement.doneCode,SQLiteConnection.changesCount(on:h)==1 else { throw SyncError.operationFailed("Cannot activate exact directory create") }
        }
    }

    /// Fixed journal-first root operation. This settled snapshot does not
    /// supersede or cancel any accepted child generation.
    func prepareDirectoryDeleteAcceptance(_ m: SyncDirectoryDeleteAcceptance) throws {
        let snapshot = m.snapshot; let root = snapshot.root
        guard snapshot.vaultId == vaultId else { throw SyncError.operationFailed("Directory delete vault mismatch") }
        try syncDatabase.withTransaction {
            let h = try syncDatabase.getHandle()
            let existing = try SQLiteStatement(db: h, sql: "SELECT intent_json FROM sync_directory_delete_plans WHERE operation_id=?;")
            existing.bindText(m.operationId, at: 1)
            let code = existing.step()
            if code == SQLiteStatement.rowCode {
                guard try JSONDecoder().decode(SyncDirectoryDeleteAcceptance.self, from: Data(existing.columnText(at: 0).utf8)) == m else { throw SyncError.operationFailed("Directory snapshot identity changed") }
                return
            }
            guard code == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot inspect directory snapshot acceptance") }
            let deferred=m.deferredPredecessors ?? []
            let deferredIDs=Set(deferred.map(\.objectId))
            let fullDeferred = m.deferAllPhysicalProof == true
            let cancelled = m.cancelledChildUploads ?? []
            let cancelledIDs = Set(cancelled.map { $0.owner.objectId })
            guard deferredIDs.count==deferred.count, cancelledIDs.count == cancelled.count,
                  cancelledIDs.isSubset(of: deferredIDs), cancelled.isEmpty || fullDeferred,
                  let physicalProofs=m.physicalProofs,
                  (fullDeferred ? physicalProofs.isEmpty : physicalProofs.count+deferred.count==snapshot.entries.count),
                  Set(physicalProofs.map(\.objectId)).count==physicalProofs.count,
                  deferredIDs.isDisjoint(with:Set(physicalProofs.map(\.objectId))) else { throw SyncError.operationFailed("Directory physical proof/receipt set is missing or ambiguous") }
            let cancellations = Dictionary(uniqueKeysWithValues: cancelled.map { ($0.owner.objectId, $0) })
            let proofByID = Dictionary(uniqueKeysWithValues: physicalProofs.map { ($0.objectId, $0) })
            let now = m.createdAt.timeIntervalSince1970
            for entry in snapshot.entries {
                let physicalProof=proofByID[entry.objectId]
                guard physicalProof?.stableId==entry.stableId || (physicalProof==nil && (fullDeferred || deferredIDs.contains(entry.objectId))) else {
                    throw SyncError.operationFailed("Directory physical proof identity changed")
                }
                let old = try SQLiteStatement(db: h, sql: "SELECT name,remote_path,is_directory FROM sync_items WHERE vault_id=? AND object_id=?;")
                old.bindText(vaultId, at: 1); old.bindText(entry.objectId, at: 2)
                let itemCode = old.step()
                if itemCode == SQLiteStatement.rowCode {
                    guard old.columnText(at: 0) == entry.name, old.columnText(at: 1) == entry.entryPath,
                          old.columnBool(at: 2) == entry.isDirectory else { throw SyncError.operationFailed("Directory accepted child mirror mismatch") }
                    try markItemPendingDelete(handle: h, objectId: entry.objectId, now: now)
                } else if itemCode == SQLiteStatement.doneCode {
                    let parent = try resolveParentId(handle: h, objectId: entry.objectId, parentId: entry.parentId)
                    try insertItemRowForDelete(handle: h, objectId: entry.objectId, parentId: parent, name: entry.name,
                        isDirectory: entry.isDirectory, remotePath: entry.entryPath, etag: entry.acceptedETag, generationId: m.generationId, now: now)
                } else { throw SyncError.operationFailed("Cannot inspect directory accepted child") }
                try insertTombstone(handle: h, objectId: entry.objectId, name: entry.name, remotePath: entry.entryPath,
                    baseEtag: entry.acceptedETag, now: now)
                if let cancellation = cancellations[entry.objectId] {
                    guard (entry.isDirectory == (cancellation.kind == "createDir")), !entry.localOnly, cancellation.owner.vaultId == snapshot.vaultId,
                          cancellation.owner.stableId == entry.stableId, cancellation.owner.targetPath == entry.entryPath,
                          cancellation.owner.baseETag == entry.acceptedETag, cancellation.owner.predecessorOperationId == entry.predecessorOperationId,
                          deferred.contains(where: { $0.objectId == entry.objectId && $0.operationId == cancellation.upload.operationId && $0.generationId == cancellation.upload.generationId && $0.kind == cancellation.kind }) else {
                        throw SyncError.operationFailed("Directory child cancellation identity changed")
                    }
                    try cancelExactUnsentUpload(handle: h, owner: cancellation.owner, upload: cancellation.upload, kind: cancellation.kind, now: now)
                }
                let progress = try SQLiteStatement(db: h, sql: "INSERT INTO sync_directory_delete_entries(operation_id,object_id,stable_id,entry_json,proof_json,phase) VALUES (?,?,?,?,?,?);")
                progress.bindText(m.operationId, at: 1); progress.bindText(entry.objectId, at: 2); progress.bindText(entry.stableId, at: 3)
                progress.bindText(String(decoding: try JSONEncoder().encode(entry), as: UTF8.self), at: 4)
                progress.bindOptionalText(try physicalProof.map { String(decoding: try JSONEncoder().encode($0), as:UTF8.self) },at:5)
                progress.bindText(physicalProof==nil ? "planned" : "executing",at:6)
                guard progress.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist accepted directory entry") }
                for (index, action) in (physicalProof?.actions ?? []).enumerated() {
                    let a = try SQLiteStatement(db: h, sql: "INSERT INTO sync_directory_delete_actions(operation_id,object_id,action_index,action_json,phase) VALUES (?,?,?,?,'planned');")
                    a.bindText(m.operationId, at: 1); a.bindText(entry.objectId, at: 2); a.bindInt64(Int64(index), at: 3)
                    a.bindText(String(decoding: try JSONEncoder().encode(action), as: UTF8.self), at: 4)
                    guard a.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist accepted directory physical action") }
                }
                _ = try insertChangeLog(handle: h, objectId: entry.objectId, changeType: "deleted", now: now)
            }
            try insertOperation(handle: h, operationId: m.operationId, objectId: root.objectId, parentId: acceptedWALParent(root.parentId),
                operationType: "delete", generationId: m.generationId, payloadId: nil, payloadSize: 0, payloadHash: nil,
                sourcePath: nil, targetPath: root.entryPath, expectedBaseETag: root.acceptedETag,
                sourceStableId: root.stableId, phase: "prepared", now: now)
            // Every deferred child has a frozen exact predecessor generation.
            // Explicit edges gate both workers even though hashed directory
            // content paths do not share a textual prefix with their pointer.
            for entry in snapshot.entries {
                if let predecessor = entry.predecessorOperationId {
                    guard let accepted=deferred.first(where:{$0.objectId==entry.objectId && $0.stableId==entry.stableId}),
                          accepted.operationId==predecessor,accepted.targetPath==entry.entryPath else { throw SyncError.operationFailed("Directory predecessor intent changed") }
                    let d = try SQLiteStatement(db: h, sql: """
                        INSERT OR IGNORE INTO sync_namespace_acceptance_dependencies(sequence,predecessor_sequence)
                        SELECT current.sequence,previous.sequence FROM sync_namespace_acceptances current, sync_namespace_acceptances previous
                        WHERE current.operation_id=? AND previous.operation_id=? AND previous.vault_id=current.vault_id
                          AND previous.source_stable_id=? AND previous.current_target_path=? AND previous.sequence=?
                          AND (previous.state IN ('committed','sending','confirmed') OR (?=1 AND previous.state='cancelled' AND previous.attempted=0));
                        """)
                    d.bindText(m.operationId, at: 1); d.bindText(predecessor, at: 2); d.bindText(entry.stableId, at: 3); d.bindText(entry.entryPath, at: 4); d.bindInt64(accepted.sequence,at:5); d.bindInt64(cancelledIDs.contains(entry.objectId) ? 1 : 0, at: 6)
                    guard d.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist directory child predecessor") }
                    let edge=try SQLiteStatement(db:h,sql:"SELECT 1 FROM sync_namespace_acceptance_dependencies d JOIN sync_namespace_acceptances a ON a.sequence=d.sequence WHERE a.operation_id=? AND d.predecessor_sequence=?;")
                    edge.bindText(m.operationId,at:1);edge.bindInt64(accepted.sequence,at:2)
                    guard edge.step()==SQLiteStatement.rowCode else { throw SyncError.operationFailed("Directory child predecessor edge missing") }
                }
            }
            for delta in m.moveDeltas ?? [] {
                let edge=try SQLiteStatement(db:h,sql:"""
                    INSERT OR IGNORE INTO sync_namespace_acceptance_dependencies(sequence,predecessor_sequence)
                    SELECT root.sequence,mover.sequence FROM sync_namespace_acceptances root,sync_namespace_acceptances mover
                    WHERE root.operation_id=? AND mover.operation_id=? AND root.vault_id=mover.vault_id
                      AND mover.sequence=? AND mover.object_id=? AND mover.source_stable_id=?
                      AND mover.accepted_source_path=? AND mover.current_target_path=? AND mover.operation_type='move'
                      AND mover.state<>'cancelled';
                    """)
                edge.bindText(m.operationId,at:1);edge.bindText(delta.operationId,at:2);edge.bindInt64(delta.sequence,at:3)
                edge.bindText(delta.objectId,at:4);edge.bindText(delta.stableId,at:5);edge.bindText(delta.sourcePath,at:6);edge.bindText(delta.targetPath,at:7)
                guard edge.step()==SQLiteStatement.doneCode else {throw SyncError.operationFailed("Cannot bind directory MOVE delta predecessor")}
                let verify=try SQLiteStatement(db:h,sql:"SELECT 1 FROM sync_namespace_acceptance_dependencies d JOIN sync_namespace_acceptances a ON a.sequence=d.sequence WHERE a.operation_id=? AND d.predecessor_sequence=?;")
                verify.bindText(m.operationId,at:1);verify.bindInt64(delta.sequence,at:2)
                guard verify.step()==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Directory root MOVE delta edge missing")}
            }
            for old in snapshot.excludedOwners ?? [] {
                // Only the earlier independently accepted delete has authority
                // over a retired owner. This root has a dependency, not an action.
                let edge=try SQLiteStatement(db:h,sql:"""
                    INSERT OR IGNORE INTO sync_namespace_acceptance_dependencies(sequence,predecessor_sequence)
                    SELECT root.sequence,prior.sequence FROM sync_namespace_acceptances root,sync_namespace_acceptances prior
                    WHERE root.operation_id=? AND prior.operation_id=? AND root.vault_id=prior.vault_id
                      AND prior.sequence=? AND prior.object_id=? AND prior.source_stable_id=?
                      AND prior.current_target_path=? AND prior.operation_type='delete'
                      AND prior.sequence<root.sequence AND prior.state IN ('committed','sending','confirmed');
                    """)
                edge.bindText(m.operationId,at:1);edge.bindText(old.priorDeleteOperationId,at:2);edge.bindInt64(old.priorDeleteSequence,at:3)
                edge.bindText(old.priorDeleteRootId,at:4);edge.bindText(old.priorDeleteRootStableId,at:5);edge.bindText(old.priorDeleteRootPath,at:6)
                guard edge.step()==SQLiteStatement.doneCode else {throw SyncError.operationFailed("Cannot bind prior deletion owner")}
                let verify=try SQLiteStatement(db:h,sql:"SELECT 1 FROM sync_namespace_acceptance_dependencies d JOIN sync_namespace_acceptances a ON a.sequence=d.sequence WHERE a.operation_id=? AND d.predecessor_sequence=?;")
                verify.bindText(m.operationId,at:1);verify.bindInt64(old.priorDeleteSequence,at:2)
                guard verify.step()==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Prior deletion owner edge missing")}
            }
            let plan = try SQLiteStatement(db: h, sql: "INSERT INTO sync_directory_delete_plans(operation_id,legacy_item_id,acceptance_id,generation_id,vault_id,root_object_id,root_stable_id,intent_json) VALUES (?,?,?,?,?,?,?,?);")
            plan.bindText(m.operationId, at: 1); plan.bindText(m.legacyItemId, at: 2); plan.bindText(m.acceptanceId, at: 3); plan.bindText(m.generationId, at: 4)
            plan.bindText(vaultId, at: 5); plan.bindText(root.objectId, at: 6); plan.bindText(root.stableId, at: 7)
            plan.bindText(String(decoding: try JSONEncoder().encode(m), as: UTF8.self), at: 8)
            guard plan.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist directory deletion snapshot") }
        }
    }

    func activateDirectoryDeleteAcceptance(_ m: SyncDirectoryDeleteAcceptance) throws {
        try syncDatabase.withTransaction {
            let h = try syncDatabase.getHandle()
            let s = try SQLiteStatement(db: h, sql: "UPDATE sync_operations_wal SET phase='committed' WHERE vault_id=? AND operation_id=? AND generation=? AND object_id=? AND source_stable_id=? AND phase IN ('prepared','committed');")
            s.bindText(vaultId, at: 1); s.bindText(m.operationId, at: 2); s.bindText(m.generationId, at: 3)
            s.bindText(m.snapshot.root.objectId, at: 4); s.bindText(m.snapshot.root.stableId, at: 5)
            guard s.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: h) == 1 else { throw SyncError.operationFailed("Cannot activate exact directory deletion snapshot") }
        }
    }

    // MARK: - commitDelete 辅助方法（均在 withTransaction 事务内执行）

    /// Pending/sending moves are not superseded by deletion. In particular a
    /// move-out may own the sole remaining user payload, so accepting the delete
    /// must wait for that move instead of converting its WAL row to `failed`.
    /// The path fallback has a strict slash boundary and yields to an explicit,
    /// conflicting parent_id, exactly like the descendant cascade below. The
    /// source_path predicate also catches deletion by an old ID after key swap;
    /// a completed logical move-out is otherwise outside the parent's scope.
    private func assertNoPendingMoveInDeleteScope(handle: OpaquePointer, objectId: String,
                                                   isDirectory: Bool) throws {
        let statement = try SQLiteStatement(db: handle, sql: """
            WITH RECURSIVE deletion_scope(object_id, remote_path) AS (
                SELECT s.object_id, s.remote_path FROM sync_items s
                WHERE s.vault_id = ? AND s.object_id = ?
                UNION
                SELECT s.object_id, s.remote_path FROM sync_items s
                JOIN deletion_scope d ON (
                    ? AND (
                        s.parent_id = d.object_id OR (
                            d.remote_path != '' AND instr(s.remote_path, rtrim(d.remote_path, '/') || '/') = 1
                            AND (s.parent_id IS NULL OR s.parent_id = '' OR s.parent_id = 'ROOT' OR s.parent_id = '/' OR s.parent_id = d.object_id)
                        )
                    )
                )
                WHERE s.vault_id = ?
            )
            SELECT 1 FROM sync_operations_wal w
            WHERE w.vault_id = ? AND (
                    w.object_id IN (SELECT object_id FROM deletion_scope)
                    OR w.source_path IN (SELECT remote_path FROM deletion_scope)
                )
              AND w.operation_type = 'move' AND w.phase IN ('prepared','committed','sending')
            LIMIT 1;
            """)
        statement.bindText(vaultId, at: 1)
        statement.bindText(objectId, at: 2)
        statement.bindBool(isDirectory, at: 3)
        statement.bindText(vaultId, at: 4)
        statement.bindText(vaultId, at: 5)
        if statement.step() == SQLiteStatement.rowCode {
            throw DeleteBlockedByPendingMoveError()
        }
    }

    /// 存在行仅改状态（§2.2 父子映射完整保留：不动 parent_id/remote_path/name/etag/is_directory）。
    private func markItemPendingDelete(handle: OpaquePointer, objectId: String, now: Double) throws {
        let stmt = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_items SET sync_status = 'pendingDelete', updated_at = ?
            WHERE vault_id = ? AND object_id = ?;
            """)
        stmt.bindDouble(now, at: 1)
        stmt.bindText(vaultId, at: 2)
        stmt.bindText(objectId, at: 3)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "UPDATE sync_items pendingDelete", code: 0, message: "step did not return DONE")
        }
    }

    /// 不存在则 INSERT 最小行（sync_status='pendingDelete'，15 列全写）。
    private func insertItemRowForDelete(handle: OpaquePointer, objectId: String, parentId: String?,
                                        name: String, isDirectory: Bool, remotePath: String,
                                        etag: String?, generationId: String, now: Double) throws {
        let stmt = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_items(
                vault_id, object_id, parent_id, name, is_directory, size, etag, remote_path,
                local_modified_at, remote_modified_at, sync_status, pin_policy,
                current_generation, created_at, updated_at)
            VALUES (?,?,?,?,?,0,?,?,?,?,?,?,NULL,?,?);
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        stmt.bindOptionalText(parentId, at: 3)
        stmt.bindText(name, at: 4)
        stmt.bindBool(isDirectory, at: 5)
        // size=0（字面量）；etag=base_etag（删除基线）
        stmt.bindOptionalText(etag, at: 6)
        stmt.bindText(remotePath, at: 7)
        stmt.bindDouble(now, at: 8)   // local_modified_at
        stmt.bindNull(at: 9)          // remote_modified_at
        stmt.bindText("pendingDelete", at: 10)
        stmt.bindText("automatic", at: 11)
        // current_generation=NULL（字面量，位 13；删除无 generation 实体；operation WAL 自带新 generation 满足 NOT NULL）
        stmt.bindDouble(now, at: 12)  // created_at
        stmt.bindDouble(now, at: 13)  // updated_at
        let stepCode = stmt.step()
        guard stepCode == SQLiteStatement.doneCode else {
            let errmsg = SQLiteConnection.lastErrorMessage(on: handle)
            throw DatabaseError.stepFailed(sql: "INSERT sync_items pendingDelete", code: stepCode, message: "step did not return DONE (code=\(stepCode)): \(errmsg)")
        }
    }

    /// 墓碑最小集 INSERT（R-4A：适配现 10 列 DDL，recovery_payload_id=NULL、retention_until=deleted_at=零窗口=O-07）。
    /// 幂等守卫：先 SELECT remote_confirmed=0，已存在则跳过（并发重复删除不增殖）。
    private func insertTombstone(handle: OpaquePointer, objectId: String, name: String,
                                 remotePath: String, baseEtag: String?, now: Double) throws {
        let guardStmt = try SQLiteStatement(db: handle, sql: """
            SELECT 1 FROM sync_tombstones WHERE vault_id = ? AND object_id = ? AND remote_confirmed = 0 LIMIT 1;
            """)
        guardStmt.bindText(vaultId, at: 1)
        guardStmt.bindText(objectId, at: 2)
        if guardStmt.step() == SQLiteStatement.rowCode { return }  // 幂等：已有未确认墓碑，跳过

        let tombstoneId = UUID().uuidString
        let stmt = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_tombstones(
                tombstone_id, vault_id, object_id, last_known_name, remote_path,
                base_etag, deleted_at, remote_confirmed, recovery_payload_id, retention_until)
            VALUES (?,?,?,?,?,?,?,0,NULL,?);
            """)
        stmt.bindText(tombstoneId, at: 1)
        stmt.bindText(vaultId, at: 2)
        stmt.bindText(objectId, at: 3)
        stmt.bindText(name, at: 4)
        stmt.bindText(remotePath, at: 5)
        stmt.bindOptionalText(baseEtag, at: 6)
        stmt.bindDouble(now, at: 7)   // deleted_at
        // remote_confirmed=0（字面量）；recovery_payload_id=NULL（字面量，O-07 无恢复副本）
        stmt.bindDouble(now, at: 8)   // retention_until=deleted_at（零窗口=O-07）
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "INSERT sync_tombstones", code: 0, message: "step did not return DONE")
        }
    }

    /// 目录级联（R-3A）：以 vault 内 parent_id recursive CTE 为权威树关系。
    /// Cryptomator 子孙分布在互不包含的 d/<hash>/ 路径，remote_path 前缀既不完整，
    /// 也可能误伤同路径前缀但 parent_id 在树外的兄弟项；UNION 去重同时防御坏数据环。
    private func cascadeDescendantsPendingDelete(handle: OpaquePointer, parentRemotePath: String,
                                                  parentObjectId: String, now: Double) throws {
        // Strict slash boundary prevents `/dir` from matching `/dir2`. The path
        // fallback is for legacy rows without a conflicting explicit parent;
        // normal parent_id links remain authoritative for flat encrypted IDs.
        let legacyPrefix = parentRemotePath.isEmpty ? "" : (parentRemotePath.hasSuffix("/") ? parentRemotePath : parentRemotePath + "/")
        let descendantCTE = """
            WITH RECURSIVE descendants(object_id, remote_path) AS (
                SELECT s.object_id, s.remote_path FROM sync_items s
                WHERE s.vault_id = ? AND (
                    s.parent_id = ? OR (
                        ? != '' AND instr(s.remote_path, ?) = 1
                        AND (s.parent_id IS NULL OR s.parent_id = '' OR s.parent_id = 'ROOT' OR s.parent_id = '/' OR s.parent_id = ?)
                    )
                )
                UNION
                SELECT s.object_id, s.remote_path FROM sync_items s
                JOIN descendants d ON (
                    s.parent_id = d.object_id OR (
                        ? != '' AND d.remote_path != '' AND instr(s.remote_path, rtrim(d.remote_path, '/') || '/') = 1
                        AND (s.parent_id IS NULL OR s.parent_id = '' OR s.parent_id = 'ROOT' OR s.parent_id = '/' OR s.parent_id = d.object_id)
                    )
                )
                WHERE s.vault_id = ?
            )
            """
        let upd = try SQLiteStatement(db: handle, sql: descendantCTE + """
            UPDATE sync_items SET sync_status = 'pendingDelete', updated_at = ?
            WHERE vault_id = ? AND object_id IN (SELECT object_id FROM descendants);
            """)
        upd.bindText(vaultId, at: 1)
        upd.bindText(parentObjectId, at: 2)
        upd.bindText(legacyPrefix, at: 3)
        upd.bindText(legacyPrefix, at: 4)
        upd.bindText(parentObjectId, at: 5)
        upd.bindText(legacyPrefix, at: 6)
        upd.bindText(vaultId, at: 7)
        upd.bindDouble(now, at: 8)
        upd.bindText(vaultId, at: 9)
        guard upd.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "UPDATE sync_items recursive cascade pendingDelete", code: 0, message: "step did not return DONE")
        }
        let ins = try SQLiteStatement(db: handle, sql: descendantCTE + """
            INSERT INTO sync_tombstones(
                tombstone_id, vault_id, object_id, last_known_name, remote_path,
                base_etag, deleted_at, remote_confirmed, recovery_payload_id, retention_until)
            SELECT lower(hex(randomblob(16))), s.vault_id, s.object_id, s.name, s.remote_path,
                   s.etag, ?, 0, NULL, ?
            FROM sync_items s
            WHERE s.vault_id = ? AND s.object_id IN (SELECT object_id FROM descendants)
              AND NOT EXISTS (SELECT 1 FROM sync_tombstones t
                              WHERE t.vault_id = s.vault_id AND t.object_id = s.object_id AND t.remote_confirmed = 0);
            """)
        ins.bindText(vaultId, at: 1)
        ins.bindText(parentObjectId, at: 2)
        ins.bindText(legacyPrefix, at: 3)
        ins.bindText(legacyPrefix, at: 4)
        ins.bindText(parentObjectId, at: 5)
        ins.bindText(legacyPrefix, at: 6)
        ins.bindText(vaultId, at: 7)
        ins.bindDouble(now, at: 8)
        ins.bindDouble(now, at: 9)
        ins.bindText(vaultId, at: 10)
        guard ins.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "INSERT sync_tombstones recursive cascade", code: 0, message: "step did not return DONE")
        }
    }

    /// 防复活：取消 object_id 的 pending WAL 行（phase IN('prepared','committed')→'failed'）。
    /// 排除 operation_type='delete'（避免取消本事务刚登记的 delete 行；'sending' 在途不动=执行器语境，留 G-C.3 对账）。
    private func cancelPendingWAL(handle: OpaquePointer, objectId: String, now: Double) throws {
        let stmt = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_operations_wal
            SET phase = 'failed', last_error_code = 'superseded-by-delete',
                last_error_message = 'Superseded by delete intent', updated_at = ?
            WHERE vault_id = ? AND object_id = ?
              AND phase IN ('prepared', 'committed') AND operation_type != 'delete'
              AND retry_count=0
              AND EXISTS (SELECT 1 FROM sync_tombstones t JOIN sync_items i
                    ON i.vault_id=t.vault_id AND i.object_id=t.object_id AND i.remote_path=t.remote_path
                  WHERE t.vault_id=sync_operations_wal.vault_id AND t.object_id=sync_operations_wal.object_id
                    AND t.remote_path=sync_operations_wal.target_path AND i.sync_status IN ('pendingDelete','deleted'))
              AND EXISTS (SELECT 1 FROM sync_namespace_acceptances a
                  WHERE a.operation_id=sync_operations_wal.operation_id AND a.vault_id=sync_operations_wal.vault_id
                    AND a.object_id=sync_operations_wal.object_id AND a.source_stable_id IS sync_operations_wal.source_stable_id
                    AND a.current_target_path=sync_operations_wal.target_path
                    AND a.attempted=0 AND a.state IN ('prepared','committed'));
            """)
        stmt.bindDouble(now, at: 1)
        stmt.bindText(vaultId, at: 2)
        stmt.bindText(objectId, at: 3)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "UPDATE sync_operations_wal cancel pending", code: 0, message: "step did not return DONE")
        }
    }

    /// 目录级联防复活：按 parent_id CTE 取消子孙全部非 delete pending WAL。
    /// 覆盖 createFile/modifyContent/createDir 等扁平路径写操作；move 由前置屏障保留。
    private func cancelPendingWALDescendants(handle: OpaquePointer, parentRemotePath: String,
                                              parentObjectId: String, now: Double) throws {
        let legacyPrefix = parentRemotePath.isEmpty ? "" : (parentRemotePath.hasSuffix("/") ? parentRemotePath : parentRemotePath + "/")
        let stmt = try SQLiteStatement(db: handle, sql: """
            WITH RECURSIVE descendants(object_id, remote_path) AS (
                SELECT s.object_id, s.remote_path FROM sync_items s
                WHERE s.vault_id = ? AND (
                    s.parent_id = ? OR (
                        ? != '' AND instr(s.remote_path, ?) = 1
                        AND (s.parent_id IS NULL OR s.parent_id = '' OR s.parent_id = 'ROOT' OR s.parent_id = '/' OR s.parent_id = ?)
                    )
                )
                UNION
                SELECT s.object_id, s.remote_path FROM sync_items s
                JOIN descendants d ON (
                    s.parent_id = d.object_id OR (
                        ? != '' AND d.remote_path != '' AND instr(s.remote_path, rtrim(d.remote_path, '/') || '/') = 1
                        AND (s.parent_id IS NULL OR s.parent_id = '' OR s.parent_id = 'ROOT' OR s.parent_id = '/' OR s.parent_id = d.object_id)
                    )
                )
                WHERE s.vault_id = ?
            )
            UPDATE sync_operations_wal
            SET phase = 'failed', last_error_code = 'superseded-by-delete',
                last_error_message = 'Superseded by delete intent', updated_at = ?
            WHERE vault_id = ? AND object_id IN (SELECT object_id FROM descendants)
              AND phase IN ('prepared', 'committed') AND operation_type != 'delete'
              AND retry_count=0
              AND EXISTS (SELECT 1 FROM sync_tombstones t JOIN sync_items i
                    ON i.vault_id=t.vault_id AND i.object_id=t.object_id AND i.remote_path=t.remote_path
                  WHERE t.vault_id=sync_operations_wal.vault_id AND t.object_id=sync_operations_wal.object_id
                    AND t.remote_path=sync_operations_wal.target_path AND i.sync_status IN ('pendingDelete','deleted'))
              AND EXISTS (SELECT 1 FROM sync_namespace_acceptances a
                  WHERE a.operation_id=sync_operations_wal.operation_id AND a.vault_id=sync_operations_wal.vault_id
                    AND a.object_id=sync_operations_wal.object_id AND a.source_stable_id IS sync_operations_wal.source_stable_id
                    AND a.current_target_path=sync_operations_wal.target_path
                    AND a.attempted=0 AND a.state IN ('prepared','committed'));
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(parentObjectId, at: 2)
        stmt.bindText(legacyPrefix, at: 3)
        stmt.bindText(legacyPrefix, at: 4)
        stmt.bindText(parentObjectId, at: 5)
        stmt.bindText(legacyPrefix, at: 6)
        stmt.bindText(vaultId, at: 7)
        stmt.bindDouble(now, at: 8)
        stmt.bindText(vaultId, at: 9)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "UPDATE sync_operations_wal cancel recursive descendants", code: 0, message: "step did not return DONE")
        }
    }

    // MARK: - commitMove 辅助方法（均在 withTransaction 事务内执行）

    /// Encrypted 目录 in-place 更新（dir.id 稳定，oldObjectId==newObjectId）。
    /// AD-67 R-2：etag 列 COALESCE(resultETag, etag)——非 nil 时刷新为远端新 ETag，nil 时保留旧值。
    private func moveInPlace(handle: OpaquePointer, objectId: String, parentId: String?,
                             name: String, targetPath: String, syncStatus: String,
                             resultETag: String? = nil, now: Double) throws {
        let exists = try itemExists(handle: handle, objectId: objectId)
        if exists {
            let stmt = try SQLiteStatement(db: handle, sql: """
                UPDATE sync_items SET
                    parent_id = ?, name = ?, remote_path = ?,
                    sync_status = ?, etag = COALESCE(?, etag), updated_at = ?
                WHERE vault_id = ? AND object_id = ?;
                """)
            stmt.bindOptionalText(parentId, at: 1)
            stmt.bindText(name, at: 2)
            stmt.bindText(targetPath, at: 3)
            stmt.bindText(syncStatus, at: 4)
            stmt.bindOptionalText(resultETag, at: 5)
            stmt.bindDouble(now, at: 6)
            stmt.bindText(vaultId, at: 7)
            stmt.bindText(objectId, at: 8)
            guard stmt.step() == SQLiteStatement.doneCode else {
                throw DatabaseError.stepFailed(sql: "UPDATE sync_items moveInPlace", code: 0, message: "step did not return DONE")
            }
        } else {
            try synthesizeMoveItem(handle: handle, objectId: objectId, parentId: parentId,
                                   name: name, isDirectory: true, targetPath: targetPath,
                                   etag: resultETag, syncStatus: syncStatus, now: now)
        }
    }

    /// 单行换键五步（文件 move，oldObjectId != newObjectId）：
    /// 步1 INSERT 新行（字段从旧行复制，override object_id/parent_id/name/remote_path/sync_status/updated_at）
    /// 步2 三子表 re-point（sync_operations_wal / item_generations / cache_leases）
    /// 步3 DELETE 旧行（子行已 re-point，ON DELETE CASCADE 空转，RESTRICT 满足）
    private func singleRowKeySwap(handle: OpaquePointer, oldObjectId: String, newObjectId: String,
                                  parentId: String?, name: String, isDirectory: Bool,
                                  targetPath: String, syncStatus: String,
                                  resultETag: String? = nil, now: Double) throws {
        guard let oldRow = try readItemRow(handle: handle, objectId: oldObjectId) else {
            Logger.shared.warning(.sync,
                "commitMove singleRowKeySwap: old row missing; synthesizing: vaultId=\(vaultId) oldObjectId=\(oldObjectId)")
            try synthesizeMoveItem(handle: handle, objectId: newObjectId, parentId: parentId,
                                   name: name, isDirectory: isDirectory, targetPath: targetPath,
                                   etag: resultETag, syncStatus: syncStatus, now: now)
            return
        }
        // 步1：INSERT 新行（AD-67 R-2：etag=resultETag ?? oldRow.etag——在线 move 后刷新为远端新 ETag，防陈旧基线假性 412）
        try insertItemRowCopy(handle: handle, objectId: newObjectId, parentId: parentId,
                              name: name, isDirectory: isDirectory, remotePath: targetPath,
                              size: oldRow.size, etag: resultETag ?? oldRow.etag, syncStatus: syncStatus,
                              pinPolicy: oldRow.pinPolicy, currentGeneration: oldRow.currentGeneration,
                              localModifiedAt: oldRow.localModifiedAt, remoteModifiedAt: oldRow.remoteModifiedAt,
                              createdAt: oldRow.createdAt, now: now)
        // 步2：三子表 re-point
        try repointChildTables(handle: handle, oldObjectId: oldObjectId, newObjectId: newObjectId, now: now)
        // 步3：DELETE 旧行
        try deleteItemRow(handle: handle, objectId: oldObjectId)
    }

    /// Direct 目录递归换键级联（oldObjectId != newObjectId，isDirectory=true）：
    /// 查询目录自身+全部子孙 → top-down INSERT 全部新行（前缀替换 oldPrefix→newPrefix，父先于子）
    /// → 三子表对全部换键 id re-point → bottom-up DELETE 全部旧行 → 同一事务。
    private func cascadeKeySwap(handle: OpaquePointer, oldObjectId: String, newObjectId: String,
                                oldPrefix: String, newPrefix: String,
                                parentId: String?, name: String, targetPath: String,
                                syncStatus: String, resultETag: String? = nil,
                                verifiedDirectDirectory: Bool = false, now: Double) throws {
        let rows = try readDescendantRows(handle: handle, oldObjectId: oldObjectId, oldPrefix: oldPrefix)
        if verifiedDirectDirectory {
            // Never manufacture a destination ID by chopping an arbitrary
            // pending/foreign identity selected only by a physical path prefix.
            guard rows.allSatisfy({ $0.objectId == $0.remotePath }) else {
                throw SyncError.operationFailed("Direct MOVE contains noncanonical historical mirror identity")
            }
            if !rows.contains(where: { $0.objectId == oldObjectId }) {
                try insertItemRowCopy(handle:handle, objectId:newObjectId, parentId:parentId, name:name,
                    isDirectory:true, remotePath:targetPath, size:0, etag:resultETag,
                    syncStatus:syncStatus, pinPolicy:"automatic", currentGeneration:nil,
                    localModifiedAt:now, remoteModifiedAt:nil, createdAt:now, now:now,
                    allowVerifiedEnumerationTarget:true)
            }
        }

        if rows.isEmpty {
            if verifiedDirectDirectory { return }
            // sync_items 无该目录行（从未走 commit 管线）：合成 INSERT
            Logger.shared.warning(.sync,
                "commitMove cascadeKeySwap: directory row missing; synthesizing: vaultId=\(vaultId) oldObjectId=\(oldObjectId)")
            try synthesizeMoveItem(handle: handle, objectId: newObjectId, parentId: parentId,
                                   name: name, isDirectory: true, targetPath: targetPath,
                                   etag: resultETag, syncStatus: syncStatus, now: now)
            return
        }

        // top-down 排序（remote_path 长度升序，父先于子）
        let sorted = rows.sorted { $0.remotePath.count < $1.remotePath.count }

        // 步1：INSERT 全部新行（top-down，父先于子，满足 FK→sync_items）
        for row in sorted {
            let newId: String, newRemotePath: String, rowName: String
            var newParentId: String?
            if row.objectId == oldObjectId {
                // 被移动的目录本身
                newId = newObjectId
                newRemotePath = targetPath
                newParentId = parentId
                rowName = name
            } else {
                // 子孙：前缀替换（hasPrefix 保证：readDescendantRows 已 Swift 侧过滤，仅 oldPrefix+"/" 前缀行到达此处）
                let suffix = String(row.objectId.dropFirst(oldPrefix.count))
                newId = newPrefix + suffix
                newRemotePath = newPrefix + String(row.remotePath.dropFirst(oldPrefix.count))
                if let rowParent = row.parentId {
                    if rowParent == oldObjectId {
                        newParentId = newObjectId
                    } else if rowParent.hasPrefix(oldPrefix) {
                        newParentId = newPrefix + String(rowParent.dropFirst(oldPrefix.count))
                    } else {
                        newParentId = rowParent
                    }
                } else {
                    newParentId = nil
                }
                rowName = row.name
            }
            if verifiedDirectDirectory, row.objectId != oldObjectId, newParentId == nil {
                let candidate = (newId as NSString).deletingLastPathComponent
                if try itemExists(handle: handle, objectId: candidate) { newParentId = candidate }
            }
            // AD-67 R-2：仅被移动目录本身刷新 etag=resultETag ?? row.etag；子孙 etag 保留（WebDAV move 子孙 ETag 不变）
            try insertItemRowCopy(handle: handle, objectId: newId, parentId: newParentId,
                                  name: rowName, isDirectory: row.isDirectory, remotePath: newRemotePath,
                                  size: row.size,
                                  etag: row.objectId == oldObjectId ? (resultETag ?? row.etag) : row.etag,
                                  syncStatus: syncStatus,
                                  pinPolicy: row.pinPolicy, currentGeneration: row.currentGeneration,
                                  localModifiedAt: row.localModifiedAt, remoteModifiedAt: row.remoteModifiedAt,
                                  createdAt: row.createdAt, now: now,
                                  allowVerifiedEnumerationTarget: verifiedDirectDirectory)
        }

        // 步2：三子表对全部换键 id re-point
        for row in sorted {
            let oldId = row.objectId
            let newId: String
            if oldId == oldObjectId {
                newId = newObjectId
            } else {
                newId = newPrefix + String(oldId.dropFirst(oldPrefix.count))
            }
            try repointChildTables(handle: handle, oldObjectId: oldId, newObjectId: newId, now: now)
        }

        // 步2.5（AD-67 R-4）：子孙 pending createFile/createDir WAL 的 target_path 前缀重写
        //   （目录级联后子孙未上传文件仍指旧路径→D.2.1 执行器 PUT 旧路径 409 假冲突；
        //     re-point 后 WAL object_id 已是 newId，逐个幂等 UPDATE）
        for row in sorted where row.objectId != oldObjectId {
            let childNewId = newPrefix + String(row.objectId.dropFirst(oldPrefix.count))
            let childNewPath = newPrefix + String(row.remotePath.dropFirst(oldPrefix.count))
            try updatePendingUploadTargetPath(handle: handle, objectId: childNewId, targetPath: childNewPath, now: now)
        }

        // 步3：DELETE 全部旧行（bottom-up，子先于父，满足 FK RESTRICT）
        for row in sorted.reversed() {
            try deleteItemRow(handle: handle, objectId: row.objectId)
        }
    }

    /// 行不存在时合成 INSERT（object_id=newId，字段从参数推导）。
    private func synthesizeMoveItem(handle: OpaquePointer, objectId: String, parentId: String?,
                                    name: String, isDirectory: Bool, targetPath: String,
                                    etag: String?, syncStatus: String, now: Double) throws {
        let stmt = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_items(
                vault_id, object_id, parent_id, name, is_directory, size, etag, remote_path,
                local_modified_at, remote_modified_at, sync_status, pin_policy,
                current_generation, created_at, updated_at)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,NULL,?,?);
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        stmt.bindOptionalText(parentId, at: 3)
        stmt.bindText(name, at: 4)
        stmt.bindBool(isDirectory, at: 5)
        stmt.bindInt64(0, at: 6)  // size=0（未知，move 不改变大小）
        stmt.bindOptionalText(etag, at: 7)
        stmt.bindText(targetPath, at: 8)
        stmt.bindDouble(now, at: 9)  // local_modified_at
        stmt.bindNull(at: 10)  // remote_modified_at: nil
        stmt.bindText(syncStatus, at: 11)
        stmt.bindText("automatic", at: 12)
        // current_generation = NULL（move 无 generation 实体）
        stmt.bindDouble(now, at: 13)  // created_at
        stmt.bindDouble(now, at: 14)  // updated_at
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "INSERT sync_items synthesizeMoveItem", code: 0, message: "step did not return DONE")
        }
    }

    /// 复制旧行字段 INSERT 新行（override object_id/parent_id/name/remote_path/sync_status/updated_at）。
    private func insertItemRowCopy(handle: OpaquePointer, objectId: String, parentId: String?,
                                   name: String, isDirectory: Bool, remotePath: String,
                                   size: Int64, etag: String?, syncStatus: String,
                                   pinPolicy: String, currentGeneration: String?,
                                   localModifiedAt: Double, remoteModifiedAt: Double?,
                                   createdAt: Double, now: Double,
                                   allowVerifiedEnumerationTarget: Bool = false) throws {
        var reuse = false
        if allowVerifiedEnumerationTarget, try itemExists(handle: handle, objectId: objectId) {
            // A server-confirmed direct MOVE may be observed by enumeration
            // before its local WAL bookkeeping. Reuse only a clean observation
            // with identical physical name/type/path and no history/ownership.
            let existing = try SQLiteStatement(db: handle, sql: """
                SELECT is_directory,size,etag,remote_path,name,parent_id FROM sync_items s
                WHERE s.vault_id=?1 AND s.object_id=?2 AND s.sync_status IN ('synced','cloudOnly')
                  AND s.current_generation IS NULL
                  AND NOT EXISTS (SELECT 1 FROM sync_operations_wal w WHERE w.vault_id=?1 AND w.object_id=?2)
                  AND NOT EXISTS (SELECT 1 FROM item_generations g WHERE g.vault_id=?1 AND g.object_id=?2)
                  AND NOT EXISTS (SELECT 1 FROM cache_leases l WHERE l.vault_id=?1 AND l.object_id=?2)
                  AND NOT EXISTS (SELECT 1 FROM sync_tombstones t WHERE t.vault_id=?1 AND (t.object_id=?2 OR t.remote_path=s.remote_path))
                  AND NOT EXISTS (SELECT 1 FROM sync_namespace_acceptances a WHERE a.vault_id=?1 AND (a.object_id=?2 OR a.current_target_path=s.remote_path))
                """)
            existing.bindText(vaultId, at: 1); existing.bindText(objectId, at: 2)
            guard existing.step() == SQLiteStatement.rowCode,
                  existing.columnBool(at: 0) == isDirectory,
                  existing.columnText(at: 3) == remotePath,
                  existing.columnText(at: 4) == name,
                  existing.columnOptionalText(at: 5) == nil || existing.columnOptionalText(at: 5) == parentId,
                  isDirectory || (existing.columnInt64(at: 1) == size &&
                    ContentRevision.sameStrongETag(existing.columnOptionalText(at: 2), etag)) else {
                throw SyncError.operationFailed("Direct MOVE target mirror has independent history or different revision")
            }
            reuse = true
        }
        let upsert = reuse ? """
            ON CONFLICT(vault_id,object_id) DO UPDATE SET parent_id=excluded.parent_id,name=excluded.name,
                is_directory=excluded.is_directory,size=excluded.size,etag=excluded.etag,remote_path=excluded.remote_path,
                local_modified_at=excluded.local_modified_at,remote_modified_at=excluded.remote_modified_at,
                sync_status=excluded.sync_status,pin_policy=excluded.pin_policy,current_generation=excluded.current_generation,
                created_at=excluded.created_at,updated_at=excluded.updated_at
            """ : ""
        let stmt = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_items(
                vault_id, object_id, parent_id, name, is_directory, size, etag, remote_path,
                local_modified_at, remote_modified_at, sync_status, pin_policy,
                current_generation, created_at, updated_at)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?) \(upsert);
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        stmt.bindOptionalText(parentId, at: 3)
        stmt.bindText(name, at: 4)
        stmt.bindBool(isDirectory, at: 5)
        stmt.bindInt64(size, at: 6)
        stmt.bindOptionalText(etag, at: 7)
        stmt.bindText(remotePath, at: 8)
        stmt.bindDouble(localModifiedAt, at: 9)
        stmt.bindOptionalDouble(remoteModifiedAt, at: 10)
        stmt.bindText(syncStatus, at: 11)
        stmt.bindText(pinPolicy, at: 12)
        stmt.bindOptionalText(currentGeneration, at: 13)
        stmt.bindDouble(createdAt, at: 14)
        stmt.bindDouble(now, at: 15)  // updated_at = now
        let rc = stmt.step()
        guard rc == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "INSERT sync_items keySwap", code: rc, message: String(cString: sqlite3_errmsg(handle)))
        }
    }

    /// 三子表 re-point（sync_operations_wal / item_generations / cache_leases）：UPDATE object_id=oldId→newId。
    private func repointChildTables(handle: OpaquePointer, oldObjectId: String, newObjectId: String, now: Double) throws {
        let tables: [(table: String, hasUpdatedAt: Bool)] = [
            ("sync_operations_wal", true), ("item_generations", false), ("cache_leases", false)
        ]
        for (table, hasUpdatedAt) in tables {
            let sql = hasUpdatedAt
                ? "UPDATE \(table) SET object_id = ?, updated_at = ? WHERE vault_id = ? AND object_id = ?;"
                : "UPDATE \(table) SET object_id = ? WHERE vault_id = ? AND object_id = ?;"
            let stmt = try SQLiteStatement(db: handle, sql: sql)
            stmt.bindText(newObjectId, at: 1)
            if hasUpdatedAt {
                stmt.bindDouble(now, at: 2)
                stmt.bindText(vaultId, at: 3)
                stmt.bindText(oldObjectId, at: 4)
            } else {
                stmt.bindText(vaultId, at: 2)
                stmt.bindText(oldObjectId, at: 3)
            }
            let rc = stmt.step()
            guard rc == SQLiteStatement.doneCode else {
                throw DatabaseError.stepFailed(sql: sql, code: rc, message: String(cString: sqlite3_errmsg(handle)))
            }
        }
    }

    /// DELETE sync_items 行（WHERE vault_id=? AND object_id=?）。
    private func deleteItemRow(handle: OpaquePointer, objectId: String) throws {
        let stmt = try SQLiteStatement(db: handle, sql: "DELETE FROM sync_items WHERE vault_id = ? AND object_id = ?;")
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "DELETE sync_items", code: 0, message: "step did not return DONE")
        }
    }

    /// AD-50 step 5：幂等 UPDATE pending createFile/createDir WAL 的 target_path（防执行器上传旧路径）。
    private func updatePendingUploadTargetPath(handle: OpaquePointer, objectId: String, targetPath: String, now: Double) throws {
        let stmt = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_operations_wal SET target_path = ?, updated_at = ?
            WHERE vault_id = ? AND object_id = ? AND phase = 'committed'
              AND operation_type IN ('createFile', 'createDir')
              AND create_acceptance_id IS NULL;
            """)
        stmt.bindText(targetPath, at: 1)
        stmt.bindDouble(now, at: 2)
        stmt.bindText(vaultId, at: 3)
        stmt.bindText(objectId, at: 4)
        _ = stmt.step()
    }

    // MARK: - sync_items 行读取辅助

    /// sync_items 完整行快照（供换键复制）。
    private struct SyncItemRecord {
        let objectId: String; let parentId: String?; let name: String; let isDirectory: Bool
        let size: Int64; let etag: String?; let remotePath: String
        let localModifiedAt: Double; let remoteModifiedAt: Double?
        let syncStatus: String; let pinPolicy: String; let currentGeneration: String?
        let createdAt: Double; let updatedAt: Double
    }

    private func readItemRow(handle: OpaquePointer, objectId: String) throws -> SyncItemRecord? {
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT object_id, parent_id, name, is_directory, size, etag, remote_path,
                   local_modified_at, remote_modified_at, sync_status, pin_policy,
                   current_generation, created_at, updated_at
            FROM sync_items WHERE vault_id=? AND object_id=? LIMIT 1;
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        guard stmt.step() == SQLiteStatement.rowCode else { return nil }
        return SyncItemRecord(
            objectId: stmt.columnText(at: 0), parentId: stmt.columnOptionalText(at: 1),
            name: stmt.columnText(at: 2), isDirectory: stmt.columnBool(at: 3),
            size: stmt.columnInt64(at: 4), etag: stmt.columnOptionalText(at: 5),
            remotePath: stmt.columnText(at: 6), localModifiedAt: stmt.columnDouble(at: 7),
            remoteModifiedAt: stmt.columnOptionalDouble(at: 8), syncStatus: stmt.columnText(at: 9),
            pinPolicy: stmt.columnText(at: 10), currentGeneration: stmt.columnOptionalText(at: 11),
            createdAt: stmt.columnDouble(at: 12), updatedAt: stmt.columnDouble(at: 13)
        )
    }

    /// LIKE 通配符转义（AD-67 R-1 🔴-1：目录名含 `%`/`_`/`\` 时未转义的 LIKE 模式会横扫无关兄弟行
    /// 进入级联换键+DELETE=用户可触发的静默数据损坏；`_` 在真实文件名中极常见）。
    private static func escapeLikePattern(_ pattern: String) -> String {
        pattern
            .replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "%", with: "\\%")
            .replacingOccurrences(of: "_", with: "\\_")
    }

    /// 读取目录自身+全部子孙行（object_id=oldId OR remote_path 以 oldPrefix+"/" 为前缀）。
    /// AD-67 R-1 双层防御：① SQL LIKE 转义+`ESCAPE '\'`（通配符失效）；② Swift 侧 hasPrefix 精确过滤
    /// （即使 LIKE 层异常放行，乱码换键/DELETE 也绝不会落到非前缀行）。
    private func readDescendantRows(handle: OpaquePointer, oldObjectId: String, oldPrefix: String) throws -> [SyncItemRecord] {
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT object_id, parent_id, name, is_directory, size, etag, remote_path,
                   local_modified_at, remote_modified_at, sync_status, pin_policy,
                   current_generation, created_at, updated_at
            FROM sync_items
            WHERE vault_id=? AND (object_id=? OR remote_path LIKE ? || '/%' ESCAPE '\\')
            ORDER BY length(remote_path) ASC;
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(oldObjectId, at: 2)
        stmt.bindText(Self.escapeLikePattern(oldPrefix), at: 3)
        var results: [SyncItemRecord] = []
        while stmt.step() == SQLiteStatement.rowCode {
            let row = SyncItemRecord(
                objectId: stmt.columnText(at: 0), parentId: stmt.columnOptionalText(at: 1),
                name: stmt.columnText(at: 2), isDirectory: stmt.columnBool(at: 3),
                size: stmt.columnInt64(at: 4), etag: stmt.columnOptionalText(at: 5),
                remotePath: stmt.columnText(at: 6), localModifiedAt: stmt.columnDouble(at: 7),
                remoteModifiedAt: stmt.columnOptionalDouble(at: 8), syncStatus: stmt.columnText(at: 9),
                pinPolicy: stmt.columnText(at: 10), currentGeneration: stmt.columnOptionalText(at: 11),
                createdAt: stmt.columnDouble(at: 12), updatedAt: stmt.columnDouble(at: 13)
            )
            // Swift 侧精确前缀过滤（AD-67 R-1 防御层②）：仅目录自身或 oldPrefix+"/" 前缀行放行
            guard row.objectId == oldObjectId || row.remotePath.hasPrefix(oldPrefix + "/") else {
                Logger.shared.warning(.sync,
                    "commitMove readDescendantRows: filtering non-prefix row that passed LIKE: vaultId=\(vaultId) objectId=\(row.objectId) remotePath=\(row.remotePath) oldPrefix=\(oldPrefix)")
                continue
            }
            results.append(row)
        }
        return results
    }

    private func itemExists(handle: OpaquePointer, objectId: String) throws -> Bool {
        try itemStatus(handle: handle, objectId: objectId) != nil
    }

    private func itemStatus(handle: OpaquePointer, objectId: String) throws -> String? {
        let stmt = try SQLiteStatement(db: handle,
            sql: "SELECT sync_status FROM sync_items WHERE vault_id=? AND object_id=? LIMIT 1;")
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        let code = stmt.step()
        if code == SQLiteStatement.rowCode { return stmt.columnText(at: 0) }
        guard code == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Cannot inspect sync_items status (SQLite \(code))")
        }
        return nil
    }

    // Unknown phases remain protected. A superseded operation is terminal for
    // same-key recreation and must never be offered for manual retry.
    static let unresolvedWALPredicate = """
        phase<>'succeeded'
        AND (phase<>'cancelled' OR EXISTS (SELECT 1 FROM sync_namespace_acceptances a
            WHERE a.operation_id=sync_operations_wal.operation_id AND a.vault_id=sync_operations_wal.vault_id
              AND a.state NOT IN ('confirmed','cancelled')))
        AND NOT (phase='failed' AND COALESCE(last_error_code,'')='superseded-by-delete' AND retry_count=0
            AND EXISTS (SELECT 1 FROM sync_namespace_acceptances a
                WHERE a.operation_id=sync_operations_wal.operation_id AND a.vault_id=sync_operations_wal.vault_id
                  AND a.object_id=sync_operations_wal.object_id AND a.source_stable_id IS sync_operations_wal.source_stable_id
                  AND a.current_target_path=sync_operations_wal.target_path AND a.state='cancelled' AND a.attempted=0))
        """

    private func hasActiveWALOperation(handle: OpaquePointer, objectId: String) throws -> Bool {
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT 1 FROM sync_operations_wal
            WHERE vault_id=? AND object_id IN (?, ?) AND \(Self.unresolvedWALPredicate)
            LIMIT 1;
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        stmt.bindText(objectId.hasPrefix("/") ? String(objectId.dropFirst()) : "/" + objectId, at: 3)
        let code = stmt.step()
        if code == SQLiteStatement.rowCode { return true }
        guard code == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Cannot inspect active WAL operations (SQLite \(code))")
        }
        return false
    }

    private func reviveDeletedItemRow(handle: OpaquePointer, objectId: String, parentId: String?,
                                      name: String, remotePath: String, size: Int64,
                                      generationId: String, localModifiedAt: Double, now: Double) throws {
        let stmt = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_items
            SET parent_id=?, name=?, is_directory=0, size=?, etag=NULL, remote_path=?,
                local_modified_at=?, remote_modified_at=NULL, sync_status='localCommitted',
                pin_policy='automatic', current_generation=?, updated_at=?
            WHERE vault_id=? AND object_id=? AND sync_status='deleted';
            """)
        stmt.bindOptionalText(parentId, at: 1)
        stmt.bindText(name, at: 2)
        stmt.bindInt64(size, at: 3)
        stmt.bindText(remotePath, at: 4)
        stmt.bindDouble(localModifiedAt, at: 5)
        stmt.bindText(generationId, at: 6)
        stmt.bindDouble(now, at: 7)
        stmt.bindText(vaultId, at: 8)
        stmt.bindText(objectId, at: 9)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Cannot reuse deleted sync_items row for recreate")
        }
        let changes = try SQLiteStatement(db: handle, sql: "SELECT changes();")
        guard changes.step() == SQLiteStatement.rowCode, changes.columnInt64(at: 0) == 1 else {
            throw SyncError.operationFailed("Cannot confirm deleted sync_items row reuse")
        }
    }

    /// 🔴-1 评审返修（2026-12-08）：父行绑定值解析。必须在 withTransaction 内调用（持写锁，避免 TOCTOU）。
    /// - parentId ∈ {nil,"ROOT","/",""} → nil（根哨兵归一）
    /// - 非 nil 但 sync_items 无该 object_id 父行 → nil + warning（树链接待 createDir 接线/D.2.x 补登记；不新建合成父行）
    /// - 父行存在 → 原值
    /// 日志仅含 vaultId/objectId/parentId（非机密标识符），不触 AGENTS.md 明文机密红线。
    /// WAL parent_id is an immutable acceptance field, not a foreign key.
    /// A missing sync_items parent mirror may remain NULL in that mirror, but
    /// must never erase the actual parent ID used to derive an encrypted target.
    private func acceptedWALParent(_ parentId: String?) -> String? {
        // Explicit ROOT is distinguishable from pre-upgrade rows that lost
        // the accepted parent. The WAL column has no parent foreign key.
        guard let parentId, !["", "ROOT", "/"].contains(parentId) else { return "ROOT" }
        return parentId
    }

    private func resolveParentId(handle: OpaquePointer, objectId: String, parentId: String?) throws -> String? {
        guard let parentId, !parentId.isEmpty, parentId != "ROOT", parentId != "/" else {
            return nil  // 根哨兵归一（nil/"ROOT"/"/"/"" 统一绑 NULL）
        }
        let parentRowExists = try itemExists(handle: handle, objectId: parentId)
        if !parentRowExists {
            Logger.shared.warning(.sync,
                "sync_v2.db parent row missing; binding parent_id NULL: vaultId=\(vaultId) objectId=\(objectId) parentId=\(parentId) (tree linkage awaits createDir/D.2.x registration; no synthetic parent row)")
            return nil
        }
        return parentId
    }

    private func insertItemRow(handle: OpaquePointer, objectId: String, parentId: String?,
                               name: String, isDirectory: Bool, remotePath: String,
                               size: Int64, currentETag: String?, generationId: String,
                               localModifiedAt: Double, now: Double) throws {
        // 新建：15 列全写；sync_status='localCommitted'；pin_policy='automatic'。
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
        stmt.bindOptionalText(currentETag, at: 7)
        stmt.bindText(remotePath, at: 8)
        stmt.bindDouble(localModifiedAt, at: 9)
        stmt.bindNull(at: 10)  // remote_modified_at：本地提交时无远端时间
        stmt.bindText("localCommitted", at: 11)
        stmt.bindText("automatic", at: 12)
        stmt.bindText(generationId, at: 13)
        stmt.bindDouble(now, at: 14)
        stmt.bindDouble(now, at: 15)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "INSERT sync_items", code: 0, message: "step did not return DONE")
        }
    }

    private func updateItemRow(handle: OpaquePointer, objectId: String, parentId: String?,
                               name: String, isDirectory: Bool, remotePath: String,
                               size: Int64, currentETag: String?, generationId: String,
                               localModifiedAt: Double, now: Double) throws {
        // 修改：UPDATE sync_status + current_generation + 可变字段；etag 用 COALESCE(?, etag) 保留已确认值。
        let stmt = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_items SET
                parent_id = ?, name = ?, is_directory = ?, size = ?, remote_path = ?,
                etag = COALESCE(?, etag), local_modified_at = ?,
                sync_status = 'localCommitted', current_generation = ?, updated_at = ?
            WHERE vault_id = ? AND object_id = ?;
            """)
        stmt.bindOptionalText(parentId, at: 1)
        stmt.bindText(name, at: 2)
        stmt.bindBool(isDirectory, at: 3)
        stmt.bindInt64(size, at: 4)
        stmt.bindText(remotePath, at: 5)
        stmt.bindOptionalText(currentETag, at: 6)
        stmt.bindDouble(localModifiedAt, at: 7)
        stmt.bindText(generationId, at: 8)
        stmt.bindDouble(now, at: 9)
        stmt.bindText(vaultId, at: 10)
        stmt.bindText(objectId, at: 11)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "UPDATE sync_items", code: 0, message: "step did not return DONE")
        }
    }

    private func insertGeneration(handle: OpaquePointer, generationId: String, objectId: String,
                                  payloadPath: String, size: Int64, sha256: String,
                                  acceptedName: String, acceptedModifiedAt: Date,
                                  now: Double) throws {
        let stmt = try SQLiteStatement(db: handle, sql: """
            INSERT INTO item_generations(
                generation_id, vault_id, object_id, payload_path, size, sha256,
                is_dirty, committed_at, confirmed_at, etag_received,
                accepted_name, accepted_modified_at)
            VALUES (?,?,?,?,?,?,1,?,NULL,NULL,?,?);
            """)
        stmt.bindText(generationId, at: 1)
        stmt.bindText(vaultId, at: 2)
        stmt.bindText(objectId, at: 3)
        stmt.bindText(payloadPath, at: 4)
        stmt.bindInt64(size, at: 5)
        stmt.bindText(sha256, at: 6)
        // is_dirty = 1 已内嵌字面量；confirmed_at / etag_received 显式 NULL（待远端确认）
        stmt.bindDouble(now, at: 7)  // committed_at
        stmt.bindText(acceptedName, at: 8)
        stmt.bindDouble(acceptedModifiedAt.timeIntervalSince1970, at: 9)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "INSERT item_generations", code: 0, message: "step did not return DONE")
        }
    }

    /// REQ001-C.4.3（AD-50）：source_path/phase 参数化（move 操作传 source 实参+phase='succeeded'/'committed'；
    /// createFile/modifyContent/createDir 传 sourcePath=nil+phase='committed'，保持旧行为）。
    /// payloadId/payloadHash 改为可选（move 无 payload → NULL）。
    private func insertOperation(handle: OpaquePointer, operationId: String, objectId: String,
                                 parentId: String?, operationType: String, generationId: String,
                                 payloadId: String?, payloadSize: Int64, payloadHash: String?,
                                 sourcePath: String?, targetPath: String, expectedBaseETag: String?,
                                 sourceStableId: String? = nil, createAcceptanceId: String? = nil,
                                 phase: String = "committed", traceId: String? = nil, now: Double) throws {
        // phase 参数化（默认 'committed' 供 createFile/modifyContent/createDir；move 传 'succeeded'/'committed'）。
        let effectiveTraceId = (traceId?.isEmpty == false) ? traceId! : OperationAuditLog.newTraceId()
        let idempotencyKey = "\(objectId)|\(generationId)|\(operationType)"
        let stmt = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_operations_wal(
                operation_id, vault_id, object_id, parent_id, operation_type, generation,
                payload_id, payload_size, payload_hash, source_path, target_path,
                expected_base_etag, dependency_ids, phase, retry_count, next_retry_at,
                last_error_code, last_error_message, created_at, updated_at, source_stable_id,
                create_acceptance_id, trace_id, idempotency_key)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,NULL,?,0,NULL,NULL,NULL,?,?,?,?,?,?);
            """)
        stmt.bindText(operationId, at: 1)
        stmt.bindText(vaultId, at: 2)
        stmt.bindText(objectId, at: 3)
        stmt.bindOptionalText(parentId, at: 4)
        stmt.bindText(operationType, at: 5)
        stmt.bindText(generationId, at: 6)
        // 🟢-2 评审返修（2026-12-08）：payload_id 绑定文件名（spec §3 物理 Payload 文件名）；
        // 全路径 = Payloads/<vaultId>/<filename>，可由 vaultId + filename 重组（item_generations.payload_path 仍存全路径）。
        // C.4.3：move 操作 payload_id=nil → bindOptionalText 绑 NULL。
        stmt.bindOptionalText(payloadId, at: 7)
        stmt.bindInt64(payloadSize, at: 8)
        stmt.bindOptionalText(payloadHash, at: 9)
        stmt.bindOptionalText(sourcePath, at: 10)
        stmt.bindText(targetPath, at: 11)
        stmt.bindOptionalText(expectedBaseETag, at: 12)
        // dependency_ids NULL（字面量）；phase 参数化；retry_count=0（字面量）；next_retry_at NULL；
        // last_error_code/message NULL；created_at/updated_at = now
        stmt.bindText(phase, at: 13)
        stmt.bindDouble(now, at: 14)
        stmt.bindDouble(now, at: 15)
        stmt.bindOptionalText(sourceStableId, at: 16)
        // v5：journal-first create 把接受日志 ID 一并持久化，调度器在日志退役前
        // 永不 ready/claim 该行；其他操作/历史行为保持 NULL。
        stmt.bindOptionalText(createAcceptanceId, at: 17)
        // v6：写入全链路 trace_id 与幂等键，支撑端到端追踪与防重放。
        stmt.bindText(effectiveTraceId, at: 18)
        stmt.bindText(idempotencyKey, at: 19)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "INSERT sync_operations_wal", code: 0, message: "step did not return DONE")
        }
    }

    private func readItemParent(handle: OpaquePointer, objectId: String) throws -> (exists: Bool, parentId: String?) {
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT parent_id FROM sync_items WHERE vault_id = ? AND object_id = ? LIMIT 1;
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        let code = stmt.step()
        if code == SQLiteStatement.doneCode { return (false, nil) }
        guard code == SQLiteStatement.rowCode else {
            throw SyncError.operationFailed("Cannot read accepted move parent (SQLite \(code))")
        }
        return (true, stmt.columnOptionalText(at: 0))
    }

    private func insertChangeLog(handle: OpaquePointer, objectId: String, changeType: String,
                                 now: Double, oldParentId: String? = nil) throws -> Int64 {
        let stmt = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at, old_parent_id)
            VALUES (?,?,?,?,?);
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        stmt.bindText(changeType, at: 3)
        stmt.bindDouble(now, at: 4)
        stmt.bindOptionalText(oldParentId, at: 5)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "INSERT sync_change_log", code: 0, message: "step did not return DONE")
        }
        return SQLiteConnection.lastInsertRowId(on: handle)
    }

    // MARK: - Payload 派生字段

    private static func resolveSize(payloadURL: URL, fallback: Int64?) throws -> Int64 {
        if let fallback { return fallback }
        let values = try FileManager.default.attributesOfItem(atPath: payloadURL.path)
        return (values[.size] as? NSNumber)?.int64Value ?? 0
    }

    /// 流式计算 SHA-256（CryptoKit 哈希，非加密原语——AGENTS.md 红线允许）。
    private static func resolveSha256(payloadURL: URL, fallback: String?) throws -> String {
        if let fallback { return fallback }
        let handle = try FileHandle(forReadingFrom: payloadURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let chunk = try handle.read(upToCount: 256 * 1024) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - REQ001-E.3.1 content-addressed payload 去重（AD-83 方案 A：零 DDL 迁移）

    /// content-addressed payload 物理全路径：`<vaultDir>/Payloads/<sha256>`（spec §1 对齐）。
    ///
    /// AD-83 R-1：复用 commitGeneration 已算的 resolvedSha 驱动物理路径（无额外计算开销）。
    /// AD-83 R-2：vault 维度隔离（Payloads/<vaultId>/ 分目录）；同 sha256 不同 generation 共享同一物理文件（去重）。
    /// 引用计数 = item_generations 同 vault 同 sha256 行数（隐式，无需额外表）。
    public static func payloadPath(forSha sha: String, vaultId: String) -> String {
        CloudDrivePaths.vaultDirectory(for: vaultId)
            .appendingPathComponent("Payloads", isDirectory: true)
            .appendingPathComponent(sha, isDirectory: false)
            .path
    }

    /// 确保 Payloads/<vaultId>/ 目录存在（幂等，0700 安全权限，与 CloudDrivePaths.secureDirectory 一致）。
    public static func ensurePayloadDir(vaultId: String) throws {
        let payloadsDir = CloudDrivePaths.vaultDirectory(for: vaultId)
            .appendingPathComponent("Payloads", isDirectory: true)
        if !FileManager.default.fileExists(atPath: payloadsDir.path) {
            try FileManager.default.createDirectory(at: payloadsDir, withIntermediateDirectories: true,
                                                     attributes: CloudDrivePaths.secureDirectoryAttributes)
        }
    }

    /// 事务后 best-effort 搬移（AD-83 R-5）：pending_uploads/<UUID> → Payloads/<vaultId>/<sha256>。
    ///
    /// - 目标已存在（同 sha256 前序 generation 已搬入 = 共享）→ 跳过 copy（零搬移共享）。
    /// - 目标不存在 → copy 到同目录 `sha+".tmp-<uuid>"` 再 moveItem rename 原子发布（DEF-168 原子化）。
    /// - 全程由调用方 `try?` 包裹：copyItem/moveItem 失败时 payloadURL 保留（孤儿清理兜底 spec §5 + WAL R-9 守卫捕获）。
    /// - sha256 碰撞不额外防御（AD-83 R-1：复用 resolvedSha，碰撞理论极低非本任务范围）。
    /// - D-1 偏差（2026-12-08）：不删源 payloadURL——既有测试（SyncCommitPipeline/NetworkRecovery/WALScheduling 等）
    ///   复用同一 payloadURL 跨多次 commitGeneration 调用，删源致后续调用 resolveSha256 抛 fileNotFound。
    ///   生产路径源文件（pending_uploads/<UUID>）留待 spec §5 孤儿清理（>2h 规则）回收，不影响 content-addressed 去重语义。
    /// - DEF-168（2026-12-08）：tmp+rename 原子化——copy 直写 shaPath 改为先落同目录 tmp 再 rename；
    ///   crash mid-copy 仅留 tmp 残留（janitor >2h 孤儿清扫兜底），不污染 sha 寻址路径（sha 名副其实）。
    ///   多线程语义：当前 commitGeneration 调用链串行，tmp+rename 为未来并行化防护栏 + crash 截断防主害。
    private static func relocatePayloadToContentAddressed(from payloadURL: URL, sha: String, vaultId: String) throws {
        try Self.ensurePayloadDir(vaultId: vaultId)
        let shaPath = Self.payloadPath(forSha: sha, vaultId: vaultId)
        let fm = FileManager.default
        if !fm.fileExists(atPath: shaPath) {
            // DEF-168：tmp+rename 原子化——copy 到同目录 sha+".tmp-<uuid>"，再 moveItem rename 原子发布。
            // 同目录同卷（Payloads/<vaultId>/）保证 moveItem→rename(2) 原子；APFS clone CoW 零拷贝特性保持（同目录）。
            let tmpPath = shaPath + ".tmp-" + UUID().uuidString
            try fm.copyItem(at: payloadURL, to: URL(fileURLWithPath: tmpPath))
            do {
                try fm.moveItem(at: URL(fileURLWithPath: tmpPath), to: URL(fileURLWithPath: shaPath))
            } catch {
                // 并发同 sha 抢先 rename（TOCTOU）或目标已存在：删 tmp 清理（best-effort 静默，DEF-167 不吞并登记）。
                try? fm.removeItem(atPath: tmpPath)
                // 复核目标存在性：存在=并发共享就位（幂等跳过）；不存在=真错误上抛。
                if !fm.fileExists(atPath: shaPath) { throw error }
            }
        }
        // D-1：不删源 payloadURL（既有测试复用；生产源文件留待孤儿清理）。
    }

    /// 引用计数查询（AD-83 R-2）：同 vault 同 sha256 的 item_generations 行数。
    ///
    /// 引用计数 = 共享该物理 payload 文件的 generation 数。count>0 时物理文件不得删除。
    public func payloadReferenceCount(sha: String, vaultId: String) throws -> Int {
        let handle = try syncDatabase.getHandle()
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT COUNT(*) FROM item_generations WHERE vault_id = ? AND sha256 = ?;
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(sha, at: 2)
        guard stmt.step() == SQLiteStatement.rowCode else {
            throw DatabaseError.stepFailed(sql: "COUNT item_generations ref", code: 0, message: "step did not return ROW")
        }
        return Int(stmt.columnInt64(at: 0))
    }

    /// 安全删除（AD-83 R-2 + AC-2）：引用计数=0 才物理删除 Payloads/<vaultId>/<sha256>。
    ///
    /// D.6.1.2 cancelled WAL 行清理的消费方前置 API（本任务交付 API + 测试，不接线删除点——D.6.1.2/D.6.1.3 领土）。
    /// 双轨兼容（AD-83 R-3）：本函数按 sha256 寻址删除；旧 UUID 路径数据不经此 API（旧行 payload_path 含 pending_uploads/，
    /// 由各自消费方直接删 UUID 文件，不共享无引用计数需求）。
    public func deletePayloadIfUnreferenced(sha: String, vaultId: String,
                                            protecting basenames: Set<String> = []) throws {
        let count = try payloadReferenceCount(sha: sha, vaultId: vaultId)
        guard count == 0 else { return }  // 共享中（引用计数>0），保留物理文件
        let path = Self.payloadPath(forSha: sha, vaultId: vaultId)
        // Journal-first create payloads can exist before their generation row, and
        // local-only creates intentionally never write one. Those owners live in the
        // legacy queue DB, so generation-only refcounting is not sufficient.
        guard !basenames.contains(URL(fileURLWithPath: path).lastPathComponent) else { return }
        let fm = FileManager.default
        if fm.fileExists(atPath: path) {
            try fm.removeItem(atPath: path)
        }
    }
}
