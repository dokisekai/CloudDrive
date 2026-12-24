//
//  SyncOperationsWALQueue.swift
//  CloudDriveSync
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.2.1「WAL 通道调度器」——sync_operations_wal CAS 领取 + 指数退避。
//  对称 legacy OfflineSyncQueue 四件套（claimItem/nextReadyItem/recordFailure/nextRetryDate），
//  消费 sync_operations_wal.phase='committed' 行（D.1.3 Committer 落库产物）。
//
//  裁决落点（AD-34）：
//    R-1 退避沿用 Replay L75 原值 min(300, pow(2, min(retryCount+1, 8)))（无 jitter）。
//    R-3 CAS 领取 = 单条 UPDATE + sqlite3_changes()==1（复用 legacy claimItem L18 范式）。
//    R-4 dependency_ids 全 NULL 跳过拓扑检查（Committer L276 永远写 NULL，无生产者）。
//    R-5 resetAbandonedWAL 只做 phase='sending'→'committed'（无 HEAD 核对，留 G-C.3）。
//    R-7 recordWALSuccess 同事务后 best-effort 删持久链接精确指向的 legacy 对应项。
//    R-8 acquireConsumerLease 用同一 consumer.lock（双轨互斥，legacyQueue.persistenceURL 派生）。
//
//  范围锁：不读写 cache_leases（R-9 留 D.3.x）；不碰 legacy Queue 三件套源码。
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence

/// sync_operations_wal 领取后的完整行（JOIN item_generations.payload_path + sync_items.name/is_directory）。
public struct WALQueueItem: Equatable {
    public let operationId: String
    public let vaultId: String
    public let objectId: String
    public let parentId: String?
    public let operationType: String
    public let generation: String
    public let payloadId: String?
    public let payloadSize: Int64
    public let payloadHash: String?
    public let sourcePath: String?
    public let targetPath: String
    public let expectedBaseETag: String?
    public let dependencyIds: String?
    public let retryCount: Int
    public let nextRetryAt: Date?
    public let lastErrorCode: String?
    public let lastErrorMessage: String?
    public let createdAt: Date
    /// item_generations.payload_path 全路径（spec §3，供 R-9 fileExists 守卫与上传 localPath）。
    public let payloadPath: String?
    /// sync_items.name 明文显示名（供 R-6 加密分流 encryptedUpload.fileName）。
    public let name: String
    /// sync_items.is_directory（供 R-6 delete 分流 directoryId 判定）。
    public let isDirectory: Bool
    /// Acceptance-time identity; NULL on pre-v2 rows is never backfilled from objectId.
    public let sourceStableId: String?
    /// Generation-stable plaintext bytes. Presentation fields are nullable on
    /// pre-v4 rows and may be used only while this generation still owns sync_items.
    public let contentSize: Int64
    public let localModifiedAt: Date?
    public let acceptedName: String?
    public let currentGeneration: String?
    /// v5: journal-first create acceptance that owns this row. While that exact
    /// acceptance journal is still pending, both tracks are not activated yet and
    /// the row must neither be selected nor claimed. NULL = pre-v5/ordinary row.
    public let createAcceptanceId: String?
    /// v6: end-to-end trace identifier correlating Finder acceptance, WAL replay, remote IO, and audit events.
    public let traceId: String?

    public init(operationId: String, vaultId: String, objectId: String, parentId: String?,
                operationType: String, generation: String, payloadId: String?, payloadSize: Int64,
                payloadHash: String?, sourcePath: String?, targetPath: String, expectedBaseETag: String?,
                dependencyIds: String?, retryCount: Int, nextRetryAt: Date?, lastErrorCode: String?,
                lastErrorMessage: String?, createdAt: Date, payloadPath: String?, name: String, isDirectory: Bool,
                sourceStableId: String? = nil, contentSize: Int64? = nil, localModifiedAt: Date? = nil,
                 acceptedName: String? = nil, currentGeneration: String? = nil,
                 createAcceptanceId: String? = nil, traceId: String? = nil) {
        self.operationId = operationId; self.vaultId = vaultId; self.objectId = objectId
        self.parentId = parentId; self.operationType = operationType; self.generation = generation
        self.payloadId = payloadId; self.payloadSize = payloadSize; self.payloadHash = payloadHash
        self.sourcePath = sourcePath; self.targetPath = targetPath; self.expectedBaseETag = expectedBaseETag
        self.dependencyIds = dependencyIds; self.retryCount = retryCount; self.nextRetryAt = nextRetryAt
        self.lastErrorCode = lastErrorCode; self.lastErrorMessage = lastErrorMessage; self.createdAt = createdAt
        self.payloadPath = payloadPath; self.name = name; self.isDirectory = isDirectory
        self.sourceStableId = sourceStableId
        self.contentSize = contentSize ?? payloadSize
        self.localModifiedAt = localModifiedAt
        self.acceptedName = acceptedName
        self.currentGeneration = currentGeneration
        self.createAcceptanceId = createAcceptanceId
        self.traceId = traceId
    }
}

/// sync_operations_wal 通道访问层（纯值类型工具，持 sync_v2.db 连接与 vaultId）。
/// 对称 legacy OfflineSyncQueue：claimWAL/nextReadyWAL/recordWALFailure/recordWALSuccess/nextRetryDateWAL/resetAbandonedWAL。
public struct SyncOperationsWALQueue {
    public let syncDatabase: SQLiteConnection
    public let vaultId: String
    /// legacy sync_queue 引用（R-7 成功后删 legacy 对应项 + R-8 同一 consumer.lock 派生）。
    /// 测试可传 nil（仅消费 WAL 表）；生产由 SyncService 传入 self.queue 保证双轨一致性。
    public let legacyQueue: OfflineSyncQueue?

    public init(syncDatabase: SQLiteConnection, vaultId: String, legacyQueue: OfflineSyncQueue? = nil) {
        self.syncDatabase = syncDatabase
        self.vaultId = vaultId
        self.legacyQueue = legacyQueue
    }

    // MARK: - consumer 选举锁（R-8 同一 consumer.lock）

    /// R-8：双轨互斥——同一 vault 同时只有一个消费者（legacy 或 WAL 二选一）。
    /// 用 legacyQueue.persistenceURL（sync_queue.db 路径）派生 consumer.lock，与 legacy acquireConsumerLease 同文件。
    /// legacyQueue 为 nil（纯 WAL 测试）时退回 syncDatabase.dbPath 派生，保证锁可用。
    func acquireConsumerLease() throws -> SyncFileLease? {
        let lockBase = legacyQueue?.persistenceURL ?? syncDatabase.dbPath
        return try SyncFileLease(url: lockBase.appendingPathExtension("consumer.lock"), nonBlocking: true)
    }

    // MARK: - 候选选择器（nextReadyWAL）

    /// R-3/R-4：SELECT 候选 WHERE phase='committed' AND (next_retry_at IS NULL OR <=now)，INDEXED BY idx_wal_queue。
    /// dependency_ids 全 NULL 阶段跳过拓扑检查（R-4，Committer L276 永远写 NULL）。
    ///
    /// v5 create 接受闸门：journal-first create 行携带 create_acceptance_id，其接受日志
    /// 仍在持久日志中即表示 legacy 门控镜像/WAL 双轨尚未全部激活。此类行不仅不得返回，
    /// 还必须继续向后扫描（gated 行不能阻塞队列后面的普通行）。
    public func nextReadyWAL(now: Date = Date(), excluding: Set<String> = []) throws -> WALQueueItem? {
        let handle = try syncDatabase.getHandle()
        let stmt = try SQLiteStatement(db: handle, sql: """
        SELECT w.operation_id, w.vault_id, w.object_id, w.parent_id, w.operation_type, w.generation,
               w.payload_id, w.payload_size, w.payload_hash, w.source_path, w.target_path,
               w.expected_base_etag, w.dependency_ids, w.retry_count, w.next_retry_at,
               w.last_error_code, w.last_error_message, w.created_at,
               g.payload_path, s.name, s.is_directory, w.source_stable_id, g.size,
               CASE WHEN s.current_generation = w.generation THEN s.local_modified_at ELSE NULL END,
               g.accepted_name, g.accepted_modified_at, s.current_generation,
               w.create_acceptance_id, w.trace_id
        FROM sync_operations_wal w INDEXED BY idx_wal_queue
        LEFT JOIN item_generations g ON g.generation_id = w.generation
        LEFT JOIN sync_items s ON s.vault_id = w.vault_id AND s.object_id = w.object_id
        WHERE w.vault_id = ? AND w.phase = 'committed'
          AND (w.next_retry_at IS NULL OR w.next_retry_at <= ?)
        ORDER BY w.rowid;
        """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindDouble(now.timeIntervalSince1970, at: 2)
        while true {
            let code = stmt.step()
            if code == SQLiteStatement.doneCode { return nil }
            guard code == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Cannot query WAL scheduler (SQLite \(code))")
            }
            let item = parseWALItem(stmt)
            if excluding.contains(item.operationId) { continue }
            if try hasBlockingNamespacePredecessor(item.operationId) { continue }
            // A gated create is a queue order hole, not the end of the queue.
            if try isHeldByActiveCreateAcceptance(item.createAcceptanceId) || isHeldByConfirmedCompletion(item.operationId) { continue }
            if let legacyQueue,
               try legacyQueue.hasRelocationGate(walOperationId: item.operationId) {
                continue
            }
            return item
        }
    }

    /// Existing WAL rows have durable insertion order. Do not let a newer
    /// runnable row overtake unresolved work on the same identity/name slot or
    /// an intersecting directory hierarchy. Unrelated siblings remain runnable.
    /// This is an ordering barrier, not remote permission or identity proof.
    private func hasBlockingNamespacePredecessor(_ operationId: String) throws -> Bool {
        let timeline = NamespaceAcceptanceTimeline(db: syncDatabase, vaultId: vaultId)
        if let entry = try timeline.entry(operationId: operationId) {
            if ["confirmed", "cancelled", "unknown"].contains(entry.state) { return true }
            if try timeline.hasUnresolvedDependency(operationId: operationId) { return true }
        }
        let stmt = try SQLiteStatement(db: try syncDatabase.getHandle(), sql: """
            WITH RECURSIVE
            candidate AS (SELECT rowid AS sequence, * FROM sync_operations_wal WHERE operation_id=? AND vault_id=?),
            ancestors(id) AS (SELECT parent_id FROM candidate WHERE parent_id IS NOT NULL
                UNION SELECT s.parent_id FROM sync_items s JOIN ancestors a ON s.object_id=a.id JOIN candidate c ON s.vault_id=c.vault_id WHERE s.parent_id IS NOT NULL),
            descendants(id) AS (SELECT object_id FROM candidate UNION SELECT s.object_id FROM sync_items s JOIN descendants d ON s.parent_id=d.id JOIN candidate c ON s.vault_id=c.vault_id)
            SELECT 1 FROM sync_operations_wal p JOIN candidate c ON p.vault_id=c.vault_id
            WHERE p.rowid<c.sequence AND p.phase<>'succeeded'
              AND (p.phase<>'cancelled' OR EXISTS (SELECT 1 FROM sync_namespace_acceptances a
                  WHERE a.operation_id=p.operation_id AND a.vault_id=p.vault_id
                    AND a.state NOT IN ('confirmed','cancelled')))
              AND NOT (p.phase='failed' AND COALESCE(p.last_error_code,'')='superseded-by-delete' AND p.retry_count=0
                  AND EXISTS (SELECT 1 FROM sync_namespace_acceptances a
                      WHERE a.operation_id=p.operation_id AND a.vault_id=p.vault_id AND a.object_id=p.object_id
                        AND a.source_stable_id IS p.source_stable_id AND a.current_target_path=p.target_path
                        AND a.state='cancelled' AND a.attempted=0))
              AND (p.object_id=c.object_id
                OR (c.source_stable_id IS NOT NULL AND c.source_stable_id<>'' AND p.source_stable_id=c.source_stable_id)
                OR (c.target_path<>'' AND (p.target_path=c.target_path OR p.source_path=c.target_path))
                OR (c.source_path IS NOT NULL AND c.source_path<>'' AND (p.target_path=c.source_path OR p.source_path=c.source_path))
                OR p.object_id IN (SELECT id FROM ancestors)
                OR (c.operation_type IN ('move','delete') AND (p.object_id IN (SELECT id FROM descendants) OR p.parent_id IN (SELECT id FROM descendants)))
                OR (p.operation_type IN ('createDir','move','delete') AND p.target_path<>'' AND substr(c.target_path,1,length(rtrim(p.target_path,'/'))+1)=rtrim(p.target_path,'/')||'/')
                OR (c.operation_type IN ('move','delete') AND c.target_path<>'' AND substr(p.target_path,1,length(rtrim(c.target_path,'/'))+1)=rtrim(c.target_path,'/')||'/'))
            LIMIT 1;
            """)
        stmt.bindText(operationId, at: 1); stmt.bindText(vaultId, at: 2)
        let rc = stmt.step()
        guard rc == SQLiteStatement.rowCode || rc == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot inspect WAL namespace dependencies") }
        if rc == SQLiteStatement.rowCode { return true }
        // Legacy mirror dependencies contain accepted move/source information
        // not necessarily present in old WAL rows. Never bypass those edges.
        if let legacyQueue, let legacyId = try legacyQueue.legacyItemId(forWALOperation: operationId) {
            let edge = try SQLiteStatement(db: try legacyQueue.conn.getHandle(), sql: "SELECT 1 FROM sync_queue_dependency_edges WHERE item_id=? LIMIT 1;")
            edge.bindText(legacyId, at: 1)
            let edgeCode = edge.step()
            guard edgeCode == SQLiteStatement.rowCode || edgeCode == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot verify legacy mirror dependency") }
            if edgeCode == SQLiteStatement.rowCode { return true }
        }
        return false
    }

    /// True only while the exact acceptance journal still exists. A row without an
    /// acceptance ID keeps the pre-v5 behaviour. With an acceptance ID but no legacy
    /// journal store available, activation cannot be proven and the row is held.
    private func isHeldByActiveCreateAcceptance(_ acceptanceId: String?) throws -> Bool {
        guard let acceptanceId else { return false }
        guard let legacyQueue else { return true }
        return try legacyQueue.hasCommitEntry(id: "createAcceptance:" + acceptanceId)
    }

    /// A remote-success receipt (including the exact legacy twin) is a local
    /// recovery operation, not permission to submit another network mutation.
    private func isHeldByConfirmedCompletion(_ operationId: String) throws -> Bool {
        guard let legacyQueue else { return false }
        if try legacyQueue.hasProtectedCompletion(operationId: operationId) { return true }
        if let legacyId = try legacyQueue.legacyItemId(forWALOperation: operationId) {
            return try legacyQueue.hasProtectedCompletion(operationId: legacyId)
        }
        return false
    }

    /// Resolve the generation captured by an exact WAL operation identity. A
    /// legacy mirror uses this only through its durable WAL↔legacy link.
    func generationId(forOperationId operationId: String) throws -> String? {
        let statement = try SQLiteStatement(db: try syncDatabase.getHandle(), sql: """
            SELECT generation FROM sync_operations_wal
            WHERE operation_id = ? AND vault_id = ? LIMIT 1;
            """)
        statement.bindText(operationId, at: 1)
        statement.bindText(vaultId, at: 2)
        let code = statement.step()
        if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else {
            throw SyncError.operationFailed("Cannot resolve exact WAL generation (SQLite \(code))")
        }
        return statement.columnOptionalText(at: 0)
    }

    // MARK: - CAS 领取（claimWAL，案 A：单条 UPDATE + changes==1）

    /// R-3：在 withTransaction 内单条 UPDATE phase='committed'→'sending'，sqlite3_changes()==1 校验。
    /// changes==0（被别进程抢走）返回 nil，调用方 continue 重选。CAS 由 SQLite 写锁串行保证。
    public func claimWAL(operationId: String, now: Date = Date(), expected: WALQueueItem? = nil) throws -> WALQueueItem? {
        try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            if let expected {
                guard expected.operationId == operationId, let actual = try selectWAL(operationId: operationId, handle: handle),
                      actual.vaultId == expected.vaultId, actual.objectId == expected.objectId, actual.parentId == expected.parentId,
                      actual.operationType == expected.operationType, actual.generation == expected.generation,
                      actual.sourceStableId == expected.sourceStableId, actual.sourcePath == expected.sourcePath,
                      actual.targetPath == expected.targetPath, actual.expectedBaseETag == expected.expectedBaseETag,
                      actual.payloadPath == expected.payloadPath, actual.payloadHash == expected.payloadHash,
                      actual.payloadSize == expected.payloadSize, actual.contentSize == expected.contentSize,
                      actual.acceptedName == expected.acceptedName, actual.name == expected.name,
                      actual.currentGeneration == expected.currentGeneration, actual.isDirectory == expected.isDirectory,
                      actual.localModifiedAt == expected.localModifiedAt else { return nil }
            }
            // v5 create 接受闸门（防御性双保险；nextReadyWAL 已跳过这些行）。
            // 日志一旦退役不会再重建，因此单次读取即足以证明双轨已激活。
            let gate = try SQLiteStatement(db: handle, sql: """
                SELECT create_acceptance_id FROM sync_operations_wal
                WHERE operation_id = ? AND vault_id = ? LIMIT 1;
                """)
            gate.bindText(operationId, at: 1)
            gate.bindText(vaultId, at: 2)
            let gateCode = gate.step()
            if gateCode == SQLiteStatement.rowCode,
               try isHeldByActiveCreateAcceptance(gate.columnOptionalText(at: 0)) {
                return nil
            }
            guard gateCode == SQLiteStatement.rowCode || gateCode == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot inspect WAL create acceptance gate (SQLite \(gateCode))")
            }
            if try isHeldByConfirmedCompletion(operationId) { return nil }
            if try hasBlockingNamespacePredecessor(operationId) { return nil }
            if let legacyQueue,
               try legacyQueue.hasRelocationGate(walOperationId: operationId) {
                return nil
            }
            let nowTs = now.timeIntervalSince1970
            let updateSQL = """
            UPDATE sync_operations_wal
            SET phase = 'sending', updated_at = ?
            WHERE operation_id = ? AND vault_id = ?
              AND phase = 'committed'
              AND (next_retry_at IS NULL OR next_retry_at <= ?);
            """
            let updateStmt = try SQLiteStatement(db: handle, sql: updateSQL)
            updateStmt.bindDouble(nowTs, at: 1)
            updateStmt.bindText(operationId, at: 2)
            updateStmt.bindText(vaultId, at: 3)
            updateStmt.bindDouble(nowTs, at: 4)
            let updateCode = updateStmt.step()
            guard updateCode == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot claim WAL operation (SQLite \(updateCode))")
            }
            // CAS 校验：多进程并发下只有一个 UPDATE 命中 1 行，其余返回 0 → return nil（调用方重选）。
            guard SQLiteConnection.changesCount(on: handle) == 1 else { return nil }

            return try selectWAL(operationId: operationId, handle: handle)
        }
    }

    private func selectWAL(operationId: String, handle: OpaquePointer) throws -> WALQueueItem? {
    let selectStmt = try SQLiteStatement(db: handle, sql: """
    SELECT w.operation_id, w.vault_id, w.object_id, w.parent_id, w.operation_type, w.generation,
           w.payload_id, w.payload_size, w.payload_hash, w.source_path, w.target_path,
           w.expected_base_etag, w.dependency_ids, w.retry_count, w.next_retry_at,
           w.last_error_code, w.last_error_message, w.created_at,
           g.payload_path, s.name, s.is_directory, w.source_stable_id, g.size,
       CASE WHEN s.current_generation = w.generation THEN s.local_modified_at ELSE NULL END,
       g.accepted_name, g.accepted_modified_at, s.current_generation,
       w.create_acceptance_id, w.trace_id
    FROM sync_operations_wal w
    LEFT JOIN item_generations g ON g.generation_id = w.generation
    LEFT JOIN sync_items s ON s.vault_id = w.vault_id AND s.object_id = w.object_id
    WHERE w.operation_id = ? AND w.vault_id = ? LIMIT 1;
    """)
    selectStmt.bindText(operationId, at: 1)
    selectStmt.bindText(vaultId, at: 2)
    let code = selectStmt.step()
    if code == SQLiteStatement.doneCode { return nil }
    guard code == SQLiteStatement.rowCode else {
        throw SyncError.operationFailed("Cannot read claimed WAL operation (SQLite \(code))")
    }
    return parseWALItem(selectStmt)
    }

    /// The authoritative VFS parent may not yet have a sync_items mirror
    /// (for example, a folder created directly through Finder). Apply the
    /// same foreign-key normalization as SyncGenerationCommitter acceptance.
    /// Never synthesize an unverified directory or discard a valid parent row.
    private func completionParentID(handle: OpaquePointer, parentId: String, objectId: String) throws -> String? {
        guard !parentId.isEmpty, parentId != "ROOT", parentId != "/", parentId != objectId else {
            return nil
        }
        let statement = try SQLiteStatement(db: handle, sql: """
            SELECT is_directory FROM sync_items WHERE vault_id = ? AND object_id = ? LIMIT 1;
            """)
        statement.bindText(vaultId, at: 1)
        statement.bindText(parentId, at: 2)
        switch statement.step() {
        case SQLiteStatement.rowCode:
            return statement.columnInt64(at: 0) == 1 ? parentId : nil
        case SQLiteStatement.doneCode:
            // The actual hierarchy stays in the VFS; reconciliation can
            // restore the mirror when it observes the parent.
            return nil
        default:
            throw SyncError.operationFailed("Cannot resolve parent mirror on WAL success")
        }
    }

    // MARK: - 成功落库（recordWALSuccess）

    /// spec §4.1 成功分支 + §3.1 Sending→Synced：phase→'succeeded'，sync_items.sync_status→'synced'，
    /// item_generations.is_dirty→0 + confirmed_at + etag_received。
    /// R-7：同事务后 best-effort 删本 operationId 的 legacy 对应项（不匹配不报错）。
    ///
    /// REQ001-D.5.1（AD-52 R-7A + AD-77 R-1 精化）：operationType 默认 nil=非 delete 原路径零改动；
    /// operationType=='delete' 时内部分流——sync_items→'deleted'（非 'synced'，spec §2.1 PendingDelete→Deleted
    /// 闭合）+ etag 保留旧值（不带 COALESCE，R-5A 审计基线完整）+ 同事务幂等翻转 tombstones.remote_confirmed=1
    /// （WHERE remote_confirmed=0 守卫，与 confirmTombstoneRemoteDeleted 双轨安全网 R-7A）+ item_generations
    /// UPDATE 跳过（delete 行无 generation 实体，G-7 空转消除）。
    /// 默认值设计=调用面 1 生产（WALExecution L151）+4 测试（WALSchedulingRegression）全免适配。
    public func recordWALSuccess(operationId: String, objectId: String, generationId: String, etag: String?, operationType: String? = nil, replacement: VirtualFileItem? = nil, cleanupLegacyCounterpart: Bool = true, sourceKeyReused: Bool = false, hasExternalSuccessor: Bool = false) throws {
        let now = Date().timeIntervalSince1970
        let isDelete = operationType == "delete"
        let effectiveObjectId = replacement?.id ?? objectId
        try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            // A legacy-only S→M can leave sync_v2 on S while a newer edit commits
            // O_2/G_2 on M. Capture M's content ownership before rekeyObject merges
            // the two mirrors; otherwise promoting S would restore G_U's stale fields.
            let preservedTargetContent: (size: Int64, modifiedAt: Double, generation: String?)?
            if !isDelete, replacement != nil, effectiveObjectId != objectId, !sourceKeyReused,
               try hasUnresolvedSuccessor(handle: handle, operationId: operationId,
                                          objectId: effectiveObjectId, generationId: generationId) {
                let statement = try SQLiteStatement(db: handle, sql: """
                    SELECT size, local_modified_at, current_generation
                    FROM sync_items WHERE vault_id = ? AND object_id = ? LIMIT 1;
                    """)
                statement.bindText(vaultId, at: 1)
                statement.bindText(effectiveObjectId, at: 2)
                let code = statement.step()
                if code == SQLiteStatement.rowCode {
                    preservedTargetContent = (statement.columnInt64(at: 0),
                                              statement.columnDouble(at: 1),
                                              statement.columnOptionalText(at: 2))
                } else if code == SQLiteStatement.doneCode {
                    preservedTargetContent = nil
                } else {
                    throw SyncError.operationFailed("Cannot capture successor content ownership")
                }
            } else {
                preservedTargetContent = nil
            }
            // A conflict/delete successor owns the whole target mirror, not just
            // its status. Promoting S first would erase that ownership before the
            // UPDATE guards below can observe pendingDelete/deleted.
            let preservesProtectedTargetItem: Bool
            if !isDelete, replacement != nil, effectiveObjectId != objectId {
                let statement = try SQLiteStatement(db: handle, sql: """
                    SELECT sync_status FROM sync_items
                    WHERE vault_id = ? AND object_id = ? LIMIT 1;
                    """)
                statement.bindText(vaultId, at: 1)
                statement.bindText(effectiveObjectId, at: 2)
                let code = statement.step()
                if code == SQLiteStatement.rowCode {
                    preservesProtectedTargetItem = ["conflict", "pendingDelete", "deleted"]
                        .contains(statement.columnText(at: 0))
                } else if code == SQLiteStatement.doneCode {
                    preservesProtectedTargetItem = false
                } else {
                    throw SyncError.operationFailed("Cannot inspect protected target ownership")
                }
            } else {
                preservesProtectedTargetItem = false
            }
            if !isDelete, let replacement, effectiveObjectId != objectId {
                if sourceKeyReused {
                    // S 已属于新对象：只能按本次 O_U/G_U 主键重关联到原对象的
                    // 当前键。禁止 rekeyObject 批量迁移新 S 的镜像、WAL、代次或租约。
                    try reassociateCompletedUpload(
                        handle: handle, operationId: operationId, generationId: generationId,
                        from: objectId, to: effectiveObjectId, replacement: replacement,
                        etag: etag, now: now)
                } else {
                    try rekeyObject(handle: handle, from: objectId, to: effectiveObjectId,
                                    preservingTargetItem: preservesProtectedTargetItem)
                }
            }
            // A late upload receipt confirms only its own generation. A newer dirty
            // generation or unresolved move/modify still owns the item's metadata
            // and pending state, so the old replacement must not overwrite it.
            let hasUnresolvedSuccessor = isDelete ? false : try self.hasUnresolvedSuccessor(
                handle: handle, operationId: operationId, objectId: effectiveObjectId,
                generationId: generationId)
            let preserveSuccessorState = hasUnresolvedSuccessor || hasExternalSuccessor

            // ① sync_operations_wal：phase='succeeded'，retry_count 清零，next_retry_at/last_error 清空（全型共用）。
            let walStmt = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_operations_wal
            SET phase = 'succeeded', retry_count = 0, next_retry_at = NULL,
                last_error_code = NULL, last_error_message = NULL, updated_at = ?
            WHERE operation_id = ? AND vault_id = ?;
            """)
            walStmt.bindDouble(now, at: 1)
            walStmt.bindText(operationId, at: 2)
            walStmt.bindText(vaultId, at: 3)
            guard walStmt.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot persist WAL success phase")
            }

            if !isDelete, let tag = try? StorageContentVerification.mutationETag(etag, required: true) {
                let currentProof = try SQLiteStatement(db: handle, sql: "SELECT confirmed_etag FROM sync_namespace_acceptances WHERE operation_id=? AND vault_id=? AND object_id=? AND operation_type IN ('createFile','modifyContent','move');")
                currentProof.bindText(operationId, at: 1); currentProof.bindText(vaultId, at: 2); currentProof.bindText(objectId, at: 3)
                let proofCode = currentProof.step()
                if proofCode == SQLiteStatement.rowCode {
                    if let existing = currentProof.columnOptionalText(at: 0), existing != tag { throw SyncError.operationFailed("Conflicting confirmed revision for one immutable operation") }
                    let exact = try SQLiteStatement(db: handle, sql: "SELECT 1 FROM sync_operations_wal WHERE operation_id=? AND vault_id=? AND generation=?;")
                    exact.bindText(operationId, at: 1); exact.bindText(vaultId, at: 2); exact.bindText(generationId, at: 3)
                    guard exact.step() == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Confirmed receipt generation mismatch") }
                } else if proofCode != SQLiteStatement.doneCode { throw SyncError.operationFailed("Cannot verify existing revision lineage") }
                let lineage = try SQLiteStatement(db: handle, sql: "UPDATE sync_namespace_acceptances SET confirmed_etag=? WHERE operation_id=? AND vault_id=? AND object_id=? AND operation_type IN ('createFile','modifyContent','move') AND (confirmed_etag IS NULL OR confirmed_etag=?);")
                lineage.bindText(tag, at: 1); lineage.bindText(operationId, at: 2); lineage.bindText(vaultId, at: 3); lineage.bindText(objectId, at: 4); lineage.bindText(tag, at: 5)
                guard lineage.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist exact upload receipt revision") }
                // For new timeline-linked rows, only an explicit immediate
                // dependency with the same stable owner and source slot can
                // inherit the confirmed revision. CREATE of a new owner never can.
                let handoff = try SQLiteStatement(db: handle, sql: """
                    UPDATE sync_operations_wal SET expected_base_etag=?
                    WHERE phase IN ('prepared','committed') AND operation_type IN ('modifyContent','move','delete')
                      AND operation_id IN (
                         SELECT successor.operation_id FROM sync_namespace_acceptances predecessor
                         JOIN sync_namespace_acceptance_dependencies edge ON edge.predecessor_sequence=predecessor.sequence
                         JOIN sync_namespace_acceptances successor ON successor.sequence=edge.sequence
                         WHERE predecessor.operation_id=? AND predecessor.vault_id=?
                           AND predecessor.source_stable_id IS NOT NULL AND predecessor.source_stable_id<>''
                           AND successor.source_stable_id=predecessor.source_stable_id AND successor.vault_id=predecessor.vault_id
                           AND COALESCE(successor.accepted_source_path,successor.current_target_path)=predecessor.current_target_path
                           AND NOT EXISTS(SELECT 1 FROM sync_namespace_acceptance_dependencies later
                               JOIN sync_namespace_acceptances p ON p.sequence=later.predecessor_sequence
                               WHERE later.sequence=successor.sequence AND p.sequence>predecessor.sequence
                               AND p.source_stable_id=predecessor.source_stable_id)
                      );
                    """)
                handoff.bindText(tag, at: 1); handoff.bindText(operationId, at: 2); handoff.bindText(vaultId, at: 3)
                guard handoff.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot transfer exact accepted revision") }
            }

            if isDelete {
                // ② delete 特化：sync_items→'deleted'（非 'synced'），etag 不更新（保留旧值作审计基线，R-5A）。
                let delItemStmt = try SQLiteStatement(db: handle, sql: """
                UPDATE sync_items
                SET sync_status = 'deleted', updated_at = ?
                WHERE vault_id = ? AND object_id = ?;
                """)
                delItemStmt.bindDouble(now, at: 1)
                delItemStmt.bindText(vaultId, at: 2)
                delItemStmt.bindText(objectId, at: 3)
                guard delItemStmt.step() == SQLiteStatement.doneCode else {
                    throw SyncError.operationFailed("Cannot update sync_items to deleted on WAL success")
                }
                // ③ delete 特化：同事务幂等翻转 tombstones.remote_confirmed=1（WHERE remote_confirmed=0 守卫，
                // 与 confirmTombstoneRemoteDeleted 双轨安全网 R-7A；已确认行空转不增殖）。
                let tombStmt = try SQLiteStatement(db: handle, sql: """
                UPDATE sync_tombstones SET remote_confirmed = 1
                WHERE vault_id = ? AND object_id = ? AND remote_confirmed = 0;
                """)
                tombStmt.bindText(vaultId, at: 1)
                tombStmt.bindText(objectId, at: 2)
                guard tombStmt.step() == SQLiteStatement.doneCode else {
                    throw SyncError.operationFailed("Cannot flip tombstone remote_confirmed on delete WAL success")
                }
                // ④ delete 行无 generation 实体（commitDelete 不写 item_generations）→跳过 item_generations UPDATE（G-7）。
            } else {
                // ② 非 delete 原路径：sync_status='synced'，etag=COALESCE(?,etag) 保留已确认值，updated_at。
                // 状态守卫：pendingDelete/deleted 行已由删除意图（commitDelete 级联/墓碑）接管——
                // 在途上传的迟到回执（claim 后删除才被接受，或崩溃恢复补交）不得把权威行翻回 'synced'
                // 复活已删除对象；删除 worker 会按快照重删远端并经 confirmExactRemoteDeletion 翻转终态。
                // 谓词不命中=UPDATE 零变更（幂等空转，WALQueue:150 CAS 范式），phase 仍正常 'succeeded'。
                if preservesProtectedTargetItem {
                    // rekeyObject retained M's complete row. The late upload may
                    // finish only O_U/G_U; conflict/delete resolution owns all
                    // presentation, content, location and ETag fields on M.
                } else if preserveSuccessorState {
                    if hasExternalSuccessor, let replacement {
                        // 生产 legacy 在途 move 可能不写 WAL successor，也不预先换 sync_v2 键。
                        // M 的位置字段始终来自已接受的用户后继；状态保持 localCommitted。
                        // 更新的 WAL/generation 只保留内容代次所有权，不能阻止位置合入。
                        let itemStmt = try SQLiteStatement(db: handle, sql: """
                        UPDATE sync_items
                        SET name = ?, parent_id = ?, remote_path = ?,
                            etag = COALESCE(?, etag), updated_at = ?
                        WHERE vault_id = ? AND object_id = ?
                          AND sync_status NOT IN ('pendingDelete', 'deleted');
                        """)
                        itemStmt.bindText(replacement.name, at: 1)
                        let parentId = replacement.parentId
                        itemStmt.bindOptionalText(try completionParentID(handle: handle, parentId: parentId, objectId: effectiveObjectId), at: 2)
                        itemStmt.bindText(replacement.remotePath ?? replacement.id, at: 3)
                        itemStmt.bindOptionalText(etag, at: 4)
                        itemStmt.bindDouble(now, at: 5)
                        itemStmt.bindText(vaultId, at: 6)
                        itemStmt.bindText(effectiveObjectId, at: 7)
                        guard itemStmt.step() == SQLiteStatement.doneCode else {
                            throw SyncError.operationFailed("Cannot merge external successor state on WAL success")
                        }
                        if !hasUnresolvedSuccessor {
                            let contentStmt = try SQLiteStatement(db: handle, sql: """
                            UPDATE sync_items SET size = ?, local_modified_at = ?
                            WHERE vault_id = ? AND object_id = ?
                              AND sync_status NOT IN ('pendingDelete', 'deleted');
                            """)
                            contentStmt.bindInt64(replacement.size, at: 1)
                            contentStmt.bindDouble(replacement.modifiedAt.timeIntervalSince1970, at: 2)
                            contentStmt.bindText(vaultId, at: 3)
                            contentStmt.bindText(effectiveObjectId, at: 4)
                            guard contentStmt.step() == SQLiteStatement.doneCode else {
                                throw SyncError.operationFailed("Cannot merge external successor content on WAL success")
                            }
                        }
                    } else {
                        // Confirm the remote base revision, but leave every field owned
                        // by the newer local generation/move untouched (including status).
                        let itemStmt = try SQLiteStatement(db: handle, sql: """
                        UPDATE sync_items
                        SET etag = COALESCE(?, etag), updated_at = ?
                        WHERE vault_id = ? AND object_id = ?
                          AND sync_status NOT IN ('pendingDelete', 'deleted');
                        """)
                        itemStmt.bindOptionalText(etag, at: 1)
                        itemStmt.bindDouble(now, at: 2)
                        itemStmt.bindText(vaultId, at: 3)
                        itemStmt.bindText(effectiveObjectId, at: 4)
                        guard itemStmt.step() == SQLiteStatement.doneCode else {
                            throw SyncError.operationFailed("Cannot preserve successor state on WAL success")
                        }
                    }
                } else if let replacement {
                    let itemStmt = try SQLiteStatement(db: handle, sql: """
                    UPDATE sync_items
                    SET sync_status = 'synced', name = ?, parent_id = ?, remote_path = ?,
                        size = ?, local_modified_at = ?, etag = COALESCE(?, etag), updated_at = ?
                    WHERE vault_id = ? AND object_id = ?
                      AND sync_status NOT IN ('pendingDelete', 'deleted');
                    """)
                    itemStmt.bindText(replacement.name, at: 1)
                    let parentId = replacement.parentId
                    itemStmt.bindOptionalText(try completionParentID(handle: handle, parentId: parentId, objectId: effectiveObjectId), at: 2)
                    itemStmt.bindText(replacement.remotePath ?? replacement.id, at: 3)
                    itemStmt.bindInt64(replacement.size, at: 4)
                    itemStmt.bindDouble(replacement.modifiedAt.timeIntervalSince1970, at: 5)
                    itemStmt.bindOptionalText(etag, at: 6)
                    itemStmt.bindDouble(now, at: 7)
                    itemStmt.bindText(vaultId, at: 8)
                    itemStmt.bindText(effectiveObjectId, at: 9)
                    guard itemStmt.step() == SQLiteStatement.doneCode else {
                        throw SyncError.operationFailed("Cannot update rekeyed sync_items on WAL success")
                    }
                } else {
                    let itemStmt = try SQLiteStatement(db: handle, sql: """
                    UPDATE sync_items
                    SET sync_status = 'synced', etag = COALESCE(?, etag), updated_at = ?
                    WHERE vault_id = ? AND object_id = ?
                      AND sync_status NOT IN ('pendingDelete', 'deleted');
                    """)
                    itemStmt.bindOptionalText(etag, at: 1)
                    itemStmt.bindDouble(now, at: 2)
                    itemStmt.bindText(vaultId, at: 3)
                    itemStmt.bindText(effectiveObjectId, at: 4)
                    guard itemStmt.step() == SQLiteStatement.doneCode else {
                        throw SyncError.operationFailed("Cannot update sync_items on WAL success")
                    }
                }

                if let preservedTargetContent, !preservesProtectedTargetItem {
                    // Location and the confirmed base ETag come from the upload/move
                    // completion, but M's newer generation keeps all content fields.
                    let contentStmt = try SQLiteStatement(db: handle, sql: """
                        UPDATE sync_items
                        SET size = ?, local_modified_at = ?, current_generation = ?
                        WHERE vault_id = ? AND object_id = ?
                          AND sync_status NOT IN ('pendingDelete', 'deleted');
                        """)
                    contentStmt.bindInt64(preservedTargetContent.size, at: 1)
                    contentStmt.bindDouble(preservedTargetContent.modifiedAt, at: 2)
                    contentStmt.bindOptionalText(preservedTargetContent.generation, at: 3)
                    contentStmt.bindText(vaultId, at: 4)
                    contentStmt.bindText(effectiveObjectId, at: 5)
                    guard contentStmt.step() == SQLiteStatement.doneCode else {
                        throw SyncError.operationFailed("Cannot preserve target generation content on WAL success")
                    }
                }

                // ③ 非 delete 原路径：item_generations is_dirty=0，confirmed_at=now，etag_received=etag。
                let genStmt = try SQLiteStatement(db: handle, sql: """
                UPDATE item_generations
                SET is_dirty = 0, confirmed_at = ?, etag_received = ?
                WHERE generation_id = ? AND vault_id = ?;
                """)
                genStmt.bindDouble(now, at: 1)
                genStmt.bindOptionalText(etag, at: 2)
                genStmt.bindText(generationId, at: 3)
                genStmt.bindText(vaultId, at: 4)
                guard genStmt.step() == SQLiteStatement.doneCode else {
                    throw SyncError.operationFailed("Cannot update item_generations on WAL success")
                }
            }
        }
        // Receipt finalization completes the real mirror itself so successor ETag
        // handoff and identity rewriting remain atomic with receipt retirement.
        if cleanupLegacyCounterpart {
            deleteLegacyCounterpart(operationId: operationId)
        }
    }

    /// 来源键复用时，仅将本次上传的 operation/generation 归到原对象当前键。
    /// 目标镜像在 VFS 已提交但 sync_v2 尚未换键的崩溃窗口中可能不存在，此时按持久
    /// receipt 合成；复用来源键上的 sync_items 与其他子行一律不读作迁移依据、不修改。
    private func reassociateCompletedUpload(handle: OpaquePointer, operationId: String,
                                            generationId: String, from sourceId: String,
                                            to targetId: String, replacement: VirtualFileItem,
                                            etag: String?, now: Double) throws {
        let operationState: (objectId: String, generationId: String)
        do {
            let statement = try SQLiteStatement(db: handle, sql: """
                SELECT object_id, generation, operation_type FROM sync_operations_wal
                WHERE operation_id = ? AND vault_id = ? LIMIT 1;
                """)
            statement.bindText(operationId, at: 1)
            statement.bindText(vaultId, at: 2)
            guard statement.step() == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Cannot locate the exact completed WAL operation")
            }
            operationState = (statement.columnText(at: 0), statement.columnText(at: 1))
        }
        guard operationState.generationId == generationId,
              operationState.objectId == sourceId || operationState.objectId == targetId else {
            throw SyncError.operationFailed("Completed WAL operation ownership does not match its receipt")
        }

        let generationObjectId: String
        do {
            let statement = try SQLiteStatement(db: handle, sql: """
                SELECT object_id FROM item_generations
                WHERE generation_id = ? AND vault_id = ? LIMIT 1;
                """)
            statement.bindText(generationId, at: 1)
            statement.bindText(vaultId, at: 2)
            guard statement.step() == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Cannot locate the exact completed upload generation")
            }
            generationObjectId = statement.columnText(at: 0)
        }
        guard generationObjectId == sourceId || generationObjectId == targetId else {
            throw SyncError.operationFailed("Completed generation ownership does not match its receipt")
        }

        if try !syncItemExists(handle: handle, objectId: targetId) {
            let parentId = replacement.parentId
            let normalizedParent: String?
            if parentId.isEmpty || parentId == "ROOT" || parentId == "/" {
                normalizedParent = nil
            } else {
                normalizedParent = try syncItemExists(handle: handle, objectId: parentId) ? parentId : nil
            }
            let statement = try SQLiteStatement(db: handle, sql: """
                INSERT INTO sync_items(
                    vault_id, object_id, parent_id, name, is_directory, size, etag,
                    remote_path, local_modified_at, remote_modified_at, sync_status,
                    pin_policy, current_generation, created_at, updated_at)
                VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, NULL, 'localCommitted',
                        'automatic', ?, ?, ?);
                """)
            statement.bindText(vaultId, at: 1)
            statement.bindText(targetId, at: 2)
            statement.bindOptionalText(normalizedParent, at: 3)
            statement.bindText(replacement.name, at: 4)
            statement.bindBool(replacement.isDirectory, at: 5)
            statement.bindInt64(replacement.size, at: 6)
            statement.bindOptionalText(etag ?? replacement.etag, at: 7)
            statement.bindText(replacement.remotePath ?? replacement.id, at: 8)
            statement.bindDouble(replacement.modifiedAt.timeIntervalSince1970, at: 9)
            statement.bindText(generationId, at: 10)
            statement.bindDouble(now, at: 11)
            statement.bindDouble(now, at: 12)
            guard statement.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot restore the confirmed upload target mirror")
            }
        }

        if operationState.objectId == sourceId {
            let statement = try SQLiteStatement(db: handle, sql: """
                UPDATE sync_operations_wal SET object_id = ?
                WHERE operation_id = ? AND vault_id = ? AND object_id = ? AND generation = ?;
                """)
            statement.bindText(targetId, at: 1)
            statement.bindText(operationId, at: 2)
            statement.bindText(vaultId, at: 3)
            statement.bindText(sourceId, at: 4)
            statement.bindText(generationId, at: 5)
            guard statement.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot reassociate the exact completed WAL operation")
            }
        }
        if generationObjectId == sourceId {
            let statement = try SQLiteStatement(db: handle, sql: """
                UPDATE item_generations SET object_id = ?
                WHERE generation_id = ? AND vault_id = ? AND object_id = ?;
                """)
            statement.bindText(targetId, at: 1)
            statement.bindText(generationId, at: 2)
            statement.bindText(vaultId, at: 3)
            statement.bindText(sourceId, at: 4)
            guard statement.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot reassociate the exact completed upload generation")
            }
        }
    }

    private func syncItemExists(handle: OpaquePointer, objectId: String) throws -> Bool {
        let statement = try SQLiteStatement(db: handle, sql: """
            SELECT 1 FROM sync_items WHERE vault_id = ? AND object_id = ? LIMIT 1;
            """)
        statement.bindText(vaultId, at: 1)
        statement.bindText(objectId, at: 2)
        let code = statement.step()
        if code == SQLiteStatement.rowCode { return true }
        if code == SQLiteStatement.doneCode { return false }
        throw SyncError.operationFailed("Cannot inspect sync item ownership")
    }

    /// True only for a strictly newer unresolved WAL operation or dirty generation.
    /// The comparison uses persistent row order, never wall-clock cleanup windows.
    private func hasUnresolvedSuccessor(handle: OpaquePointer, operationId: String,
                                        objectId: String, generationId: String) throws -> Bool {
        let statement = try SQLiteStatement(db: handle, sql: """
            SELECT
                EXISTS (
                    SELECT 1
                    FROM sync_operations_wal current
                    JOIN sync_operations_wal newer
                      ON newer.vault_id = current.vault_id
                    WHERE current.operation_id = ? AND current.vault_id = ?
                      AND newer.object_id = ? AND newer.operation_id != current.operation_id
                      AND newer.phase NOT IN ('succeeded', 'cancelled')
                      AND newer.rowid > current.rowid
                ) OR EXISTS (
                    SELECT 1
                    FROM item_generations current
                    JOIN item_generations newer
                      ON newer.vault_id = current.vault_id
                    WHERE current.generation_id = ? AND current.vault_id = ?
                      AND newer.object_id = ? AND newer.generation_id != current.generation_id
                      AND newer.is_dirty = 1
                      AND newer.rowid > current.rowid
                );
            """)
        statement.bindText(operationId, at: 1)
        statement.bindText(vaultId, at: 2)
        statement.bindText(objectId, at: 3)
        statement.bindText(generationId, at: 4)
        statement.bindText(vaultId, at: 5)
        statement.bindText(objectId, at: 6)
        guard statement.step() == SQLiteStatement.rowCode else {
            throw SyncError.operationFailed("Cannot inspect newer WAL generations on success")
        }
        return statement.columnBool(at: 0)
    }

    /// 将上传返回的当前对象键原子写入 sync_v2。目标镜像可能已由对账提前建立，
    /// 因此先归并目标引用再提升旧行；历史 change_log/tombstone 不属于当前对象归属，不改写。
    /// 外层事务内延迟 FK 检查，保证父键更新期间 WAL/generation/lease 引用始终可恢复。
    private func rekeyObject(handle: OpaquePointer, from oldId: String, to newId: String,
                             preservingTargetItem: Bool) throws {
        func execute(_ sql: String, _ first: String, _ second: String? = nil, _ third: String? = nil) throws {
            let statement = try SQLiteStatement(db: handle, sql: sql)
            statement.bindText(first, at: 1)
            if let second { statement.bindText(second, at: 2) }
            if let third { statement.bindText(third, at: 3) }
            guard statement.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot rekey WAL object state")
            }
        }
        func exists(_ id: String) throws -> Bool {
            let statement = try SQLiteStatement(db: handle, sql: "SELECT 1 FROM sync_items WHERE vault_id = ? AND object_id = ? LIMIT 1;")
            statement.bindText(vaultId, at: 1)
            statement.bindText(id, at: 2)
            let code = statement.step()
            if code == SQLiteStatement.rowCode { return true }
            if code == SQLiteStatement.doneCode { return false }
            throw SyncError.operationFailed("Cannot inspect WAL object state")
        }

        try execute("PRAGMA defer_foreign_keys = ON;", vaultId)
        let oldExists = try exists(oldId)
        let newExists = try exists(newId)
        let referencingTables = ["sync_operations_wal", "item_generations", "cache_leases"]

        if oldExists && newExists && preservingTargetItem {
            // Conflict/delete successors retain M itself. Move S's exact child
            // references before deleting S so FK cascades cannot remove either
            // side's pending work; tombstones/change_log stay historical.
            for table in referencingTables {
                try execute("UPDATE \(table) SET object_id = ? WHERE vault_id = ? AND object_id = ?;", newId, vaultId, oldId)
            }
            try execute("UPDATE sync_items SET parent_id = ? WHERE vault_id = ? AND parent_id = ?;", newId, vaultId, oldId)
            try execute("DELETE FROM sync_items WHERE vault_id = ? AND object_id = ?;", vaultId, oldId)
            return
        }
        if oldExists && newExists {
            // 先把目标镜像移到事务内临时键再删除。目标 WAL/generation/lease
            // 仍引用 newId；若直接 DELETE newId，ON DELETE CASCADE 会把这些
            // 未同步记录一并删掉。临时键没有任何引用，可安全删除，随后提升旧行
            // 到 newId 即同时接管旧、目标两侧引用。
            let placeholder = "__rekey__\(UUID().uuidString)"
            try execute("UPDATE sync_items SET object_id = ? WHERE vault_id = ? AND object_id = ?;", placeholder, vaultId, newId)
            try execute("DELETE FROM sync_items WHERE vault_id = ? AND object_id = ?;", vaultId, placeholder)
            try execute("UPDATE sync_items SET parent_id = ? WHERE vault_id = ? AND parent_id = ?;", newId, vaultId, oldId)
        }
        if oldExists {
            try execute("UPDATE sync_items SET object_id = ? WHERE vault_id = ? AND object_id = ?;", newId, vaultId, oldId)
        }
        for table in referencingTables {
            try execute("UPDATE \(table) SET object_id = ? WHERE vault_id = ? AND object_id = ?;", newId, vaultId, oldId)
        }
        try execute("UPDATE sync_items SET parent_id = ? WHERE vault_id = ? AND parent_id = ?;", newId, vaultId, oldId)
    }

    // MARK: - 失败落库（recordWALFailure，退避 + phase 分类）

    /// spec §4.1 步 5 失败分支 + §3.1 RetryWait/Conflict：
    ///   transient（5xx/超时）→ phase='committed'，next_retry_at=now+min(300,pow(2,min(rc+1,8)))（R-1 沿用 Replay L75）。
    ///   conflict（412）       → phase='blocked'，next_retry_at=NULL（spec §3.1；autoFork 留 C.4.2）。
    ///   permanent（400/405/413/rc>=10）→ phase='failed'，next_retry_at=NULL。
    ///   auth（401/403/lock）  → phase='blocked'，next_retry_at=NULL（恢复留 G-C.3/D.2.x）。
    /// 预分类参数由调用方（processWALQueueAsync）据 Execution 静态方法计算后传入，对称 legacy recordFailure。
    @discardableResult
    public func recordWALFailure(operationId: String, errorMessage: String, conflict: Bool,
                                 isAuth: Bool, isPermanent: Bool, retryCount: Int,
                                 targetObjectId: String? = nil, hasExternalSuccessor: Bool = false,
                                 updateItemState: Bool = true, proofRequired: Bool = false, deletionProofRequired: Bool = false,
                                 deadLetterReason: String? = nil, durationMs: Int? = nil, retryDelayOverride: TimeInterval? = nil) throws -> Bool {
        if let legacyQueue, try legacyQueue.hasProtectedCompletion(operationId: operationId) {
            return false
        }
        let now = Date().timeIntervalSince1970
        let retryAt: Double?
        let phase: String
        let errorCode: String
        if proofRequired || deletionProofRequired {
            retryAt = Date().addingTimeInterval(max(30,retryDelayOverride ?? 0)).timeIntervalSince1970
            phase = "sending"
            errorCode = deletionProofRequired ? "delete-proof-required" : "proof-required"
        } else if conflict {
            retryAt = nil; phase = "blocked"; errorCode = "conflict"
        } else if isPermanent {
            retryAt = nil; phase = "failed"; errorCode = "permanent"
        } else if isAuth {
            retryAt = nil; phase = "blocked"; errorCode = "auth"
        } else {
            // R-1：沿用 Replay L75 原值 min(300, pow(2, min(retryCount+1, 8)))（无 jitter）。
            let backoff = min(300.0, pow(2.0, Double(min(retryCount + 1, 8))))
            retryAt = Date().addingTimeInterval(max(backoff,retryDelayOverride ?? 0)).timeIntervalSince1970
            phase = "committed"
            errorCode = "transient"
        }
        return try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            if let legacyQueue, try legacyQueue.hasProtectedCompletion(operationId: operationId) {
                return false
            }
            var didUpdateItemState = false
            let effectiveDeadLetter: String?
            if let deadLetterReason, !deadLetterReason.isEmpty {
                effectiveDeadLetter = deadLetterReason
            } else if isPermanent {
                effectiveDeadLetter = "permanent-failure"
            } else if isAuth {
                effectiveDeadLetter = "auth-required"
            } else {
                effectiveDeadLetter = nil
            }
            let stmt = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_operations_wal
            SET retry_count = retry_count + 1,
                last_error_code = ?, last_error_message = ?,
                next_retry_at = ?, phase = ?, updated_at = ?,
                dead_letter_reason = COALESCE(?, dead_letter_reason),
                duration_ms = COALESCE(?, duration_ms)
            WHERE operation_id = ? AND vault_id = ?
              AND (? = 0 OR phase = 'sending');
            """)
            stmt.bindText(errorCode, at: 1)
            stmt.bindText(errorMessage, at: 2)
            stmt.bindOptionalDouble(retryAt, at: 3)
            stmt.bindText(phase, at: 4)
            stmt.bindDouble(now, at: 5)
            stmt.bindOptionalText(effectiveDeadLetter, at: 6)
            if let durationMs {
                stmt.bindInt64(Int64(durationMs), at: 7)
            } else {
                stmt.bindNull(at: 7)
            }
            stmt.bindText(operationId, at: 8)
            stmt.bindText(vaultId, at: 9)
            stmt.bindBool(proofRequired || deletionProofRequired, at: 10)
            guard stmt.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot persist WAL failure state")
            }
            if (proofRequired || deletionProofRequired) && SQLiteConnection.changesCount(on: handle) != 1 {
                throw SyncError.operationFailed("Cannot retain a non-sending WAL row for content proof")
            }
            // Object state is resolved by the worker from the acceptance-time
            // identity. Never fall back to a reused source key when that resolution
            // failed, and never let an old failure overwrite a newer generation.
            if updateItemState, let identity = try self.walOperationIdentity(handle: handle, operationId: operationId) {
                let objectId = targetObjectId ?? identity.objectId
                let hasNewerGeneration = try self.hasUnresolvedSuccessor(
                    handle: handle, operationId: operationId, objectId: objectId,
                    generationId: identity.generationId)
                if !hasNewerGeneration && !hasExternalSuccessor {
                    let deletion = identity.operationType == "delete" || identity.operationType == "deleteItem"
                    let statusStmt = try SQLiteStatement(db: handle, sql: "UPDATE sync_items SET sync_status = ?, updated_at = ? WHERE vault_id = ? AND object_id = ? AND sync_status != 'deleted' AND (? = 1 OR sync_status != 'pendingDelete');")
                    statusStmt.bindText(deletion ? "pendingDelete" : (conflict ? "conflict" : "localCommitted"), at: 1)
                    statusStmt.bindDouble(now, at: 2)
                    statusStmt.bindText(vaultId, at: 3)
                    statusStmt.bindText(objectId, at: 4)
                    statusStmt.bindBool(deletion, at: 5)
                    guard statusStmt.step() == SQLiteStatement.doneCode else {
                        throw SyncError.operationFailed("Cannot update sync_items on WAL failure")
                    }
                    didUpdateItemState = SQLiteConnection.changesCount(on: handle) == 1
                }
            }
            return didUpdateItemState
        }
    }

    // MARK: - 死信队列（Dead-Letter）查询与手动重投

    /// 查询当前保险库中进入终态失败/阻塞（需要人工关注）的 WAL 操作。
    public func fetchDeadLetterWAL(limit: Int = 100, offset: Int = 0) throws -> [(operationId: String, objectId: String, operationType: String, phase: String, reason: String?, errorMessage: String?, retryCount: Int)] {
        let handle = try syncDatabase.getHandle()
        let stmt = try SQLiteStatement(db: handle, sql: """
        SELECT operation_id, object_id, operation_type, phase, dead_letter_reason, last_error_message, retry_count
        FROM sync_operations_wal
        WHERE vault_id = ? AND phase IN ('failed', 'blocked')
          AND \(SyncGenerationCommitter.unresolvedWALPredicate)
        ORDER BY updated_at DESC, operation_id DESC
        LIMIT ? OFFSET ?;
        """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindInt64(Int64(max(1, min(limit, 500))), at: 2)
        stmt.bindInt64(Int64(max(0, offset)), at: 3)
        var results: [(String, String, String, String, String?, String?, Int)] = []
        while true {
            let code = stmt.step()
            if code == SQLiteStatement.doneCode { break }
            guard code == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Cannot read dead-letter WAL (SQLite \(code))")
            }
            results.append((
                stmt.columnText(at: 0),
                stmt.columnText(at: 1),
                stmt.columnText(at: 2),
                stmt.columnText(at: 3),
                stmt.columnText(at: 4),
                stmt.columnText(at: 5),
                Int(stmt.columnInt64(at: 6))
            ))
        }
        return results
    }

    /// 将指定死信/失败 WAL 行重新投入 `committed` 待调度状态并清除 `dead_letter_reason`。
    public func resetDeadLetterWAL(operationId: String) throws -> Bool {
        let now = Date().timeIntervalSince1970
        return try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            let stmt = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_operations_wal
            SET phase = 'committed', next_retry_at = ?, dead_letter_reason = NULL, updated_at = ?
            WHERE operation_id = ? AND vault_id = ? AND phase IN ('failed', 'blocked')
              AND \(SyncGenerationCommitter.unresolvedWALPredicate);
            """)
            stmt.bindDouble(now, at: 1)
            stmt.bindDouble(now, at: 2)
            stmt.bindText(operationId, at: 3)
            stmt.bindText(vaultId, at: 4)
            guard stmt.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot reset dead-letter WAL row")
            }
            return SQLiteConnection.changesCount(on: handle) == 1
        }
    }

    /// 忽略并移除死信/阻塞态 WAL 行（仅清理本地队列阻塞记录，绝不删除任何远端数据）。
    public func dismissDeadLetterWAL(operationId: String) throws -> Bool {
        return try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            let stmt = try SQLiteStatement(db: handle, sql: """
            DELETE FROM sync_operations_wal
            WHERE operation_id = ? AND vault_id = ? AND phase IN ('failed', 'blocked')
              AND \(SyncGenerationCommitter.unresolvedWALPredicate);
            """)
            stmt.bindText(operationId, at: 1)
            stmt.bindText(vaultId, at: 2)
            guard stmt.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot dismiss dead-letter WAL row")
            }
            return SQLiteConnection.changesCount(on: handle) == 1
        }
    }

    // MARK: - 退避定时器查询（nextRetryDateWAL）

    /// Keep deletion proof rows non-runnable and schedule only the next observation.
    func deferDeletionProof(operationId: String, message: String, nextAttemptAt: Date) throws {
        try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            let stmt = try SQLiteStatement(db: handle, sql: "UPDATE sync_operations_wal SET last_error_code = 'delete-proof-required', last_error_message = ?, next_retry_at = ?, updated_at = ? WHERE operation_id = ? AND vault_id = ? AND phase = 'sending' AND operation_type IN ('delete','deleteItem');")
            stmt.bindText(message, at: 1)
            stmt.bindDouble(nextAttemptAt.timeIntervalSince1970, at: 2)
            stmt.bindDouble(Date().timeIntervalSince1970, at: 3)
            stmt.bindText(operationId, at: 4)
            stmt.bindText(vaultId, at: 5)
            guard stmt.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: handle) == 1 else {
                throw SyncError.operationFailed("Cannot retain WAL deletion proof state")
            }
        }
    }

    /// Earliest ordinary retry or upload-proof recovery wakeup. Sending uploads
    /// remain non-claimable; their persisted retry date is used when present and
    /// cold/nil rows receive a 30-second fallback. An unrelated later committed
    /// retry therefore cannot suppress proof recovery.
    public func nextRetryDateWAL(now: Date = Date()) throws -> Date? {
        let handle = try syncDatabase.getHandle()
        let stmt = try SQLiteStatement(db: handle, sql: """
        SELECT MIN(candidate) FROM (
            SELECT next_retry_at AS candidate FROM sync_operations_wal
            WHERE vault_id = ? AND phase = 'committed' AND next_retry_at > ?
            UNION ALL
            SELECT COALESCE(next_retry_at, ?) AS candidate FROM sync_operations_wal
            WHERE vault_id = ? AND phase = 'sending'
              AND operation_type IN ('createFile', 'modifyContent', 'delete', 'deleteItem')
        );
        """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindDouble(now.timeIntervalSince1970, at: 2)
        stmt.bindDouble(now.addingTimeInterval(30).timeIntervalSince1970, at: 3)
        stmt.bindText(vaultId, at: 4)
        let code = stmt.step()
        if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else {
            throw SyncError.operationFailed("Cannot query WAL retry date (SQLite \(code))")
        }
        return stmt.columnOptionalDouble(at: 0).map { Date(timeIntervalSince1970: $0) }
    }

    // MARK: - 在途清理（resetAbandonedWAL，R-5）

    /// Reset only operations whose retry is idempotent. An interrupted upload can
    /// already be committed remotely and therefore requires a durable receipt or
    /// strict content proof; it must never enter this blind-reset path.
    public func resetAbandonedWAL() throws {
        try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            let now = Date().timeIntervalSince1970
            let stmt = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_operations_wal
            SET phase = 'committed', updated_at = ?
            WHERE vault_id = ? AND phase = 'sending'
              AND operation_type IN ('createDir', 'move');
            """)
            stmt.bindDouble(now, at: 1)
            stmt.bindText(vaultId, at: 2)
            let code = stmt.step()
            guard code == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot reset abandoned WAL operations (SQLite \(code))")
            }
        }
    }

    // MARK: - 崩溃恢复在途核对（REQ001-D.4.1 / G-C.3 第二环）

    /// REQ001-D.4.1：查询全部 phase='sending' 悬空行（供崩溃恢复逐行 HEAD/meta 核对）。
    /// 列序与 nextReadyWAL/claimWAL 完全一致（parseWALItem 0..20），复用 JOIN 形态。
    public func abandonedSendingWAL() throws -> [WALQueueItem] {
        let handle = try syncDatabase.getHandle()
        let stmt = try SQLiteStatement(db: handle, sql: """
        SELECT w.operation_id, w.vault_id, w.object_id, w.parent_id, w.operation_type, w.generation,
               w.payload_id, w.payload_size, w.payload_hash, w.source_path, w.target_path,
               w.expected_base_etag, w.dependency_ids, w.retry_count, w.next_retry_at,
               w.last_error_code, w.last_error_message, w.created_at,
               g.payload_path, s.name, s.is_directory, w.source_stable_id, g.size,
               CASE WHEN s.current_generation = w.generation THEN s.local_modified_at ELSE NULL END,
               g.accepted_name, g.accepted_modified_at, s.current_generation,
               w.create_acceptance_id, w.trace_id
        FROM sync_operations_wal w
        LEFT JOIN item_generations g ON g.generation_id = w.generation
        LEFT JOIN sync_items s ON s.vault_id = w.vault_id AND s.object_id = w.object_id
        WHERE w.vault_id = ? AND w.phase = 'sending'
        ORDER BY w.created_at;
        """)
        stmt.bindText(vaultId, at: 1)
        var items: [WALQueueItem] = []
        while stmt.step() == SQLiteStatement.rowCode {
            items.append(parseWALItem(stmt))
        }
        return items
    }

    /// Read-only exact deletion conflicts for the user-visible queue.
    public func blockedDeletionConflictWAL() throws -> [WALQueueItem] {
        let handle = try syncDatabase.getHandle()
        let stmt = try SQLiteStatement(db: handle, sql: """
        SELECT w.operation_id, w.vault_id, w.object_id, w.parent_id, w.operation_type, w.generation,
               w.payload_id, w.payload_size, w.payload_hash, w.source_path, w.target_path,
               w.expected_base_etag, w.dependency_ids, w.retry_count, w.next_retry_at,
               w.last_error_code, w.last_error_message, w.created_at,
               g.payload_path, s.name, s.is_directory, w.source_stable_id, g.size,
               CASE WHEN s.current_generation = w.generation THEN s.local_modified_at ELSE NULL END,
               g.accepted_name, g.accepted_modified_at, s.current_generation,
               w.create_acceptance_id, w.trace_id
        FROM sync_operations_wal w
        LEFT JOIN item_generations g ON g.generation_id = w.generation
        LEFT JOIN sync_items s ON s.vault_id = w.vault_id AND s.object_id = w.object_id
        WHERE w.vault_id = ? AND w.phase = 'blocked' AND w.last_error_code = 'conflict'
          AND w.operation_type IN ('delete','deleteItem')
        ORDER BY w.created_at;
        """)
        stmt.bindText(vaultId, at: 1)
        var items: [WALQueueItem] = []
        while stmt.step() == SQLiteStatement.rowCode {
            items.append(parseWALItem(stmt))
        }
        return items
    }

    /// Single-row reset for idempotent directory/delete/move recovery only.
    /// Upload and unknown operation types remain sending until positively proven.
    public func resetWALToCommitted(operationId: String) throws {
        try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            let now = Date().timeIntervalSince1970
            let stmt = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_operations_wal
            SET phase = 'committed', updated_at = ?
            WHERE operation_id = ? AND vault_id = ? AND phase = 'sending'
              AND operation_type IN ('createDir', 'move');
            """)
            stmt.bindDouble(now, at: 1)
            stmt.bindText(operationId, at: 2)
            stmt.bindText(vaultId, at: 3)
            guard stmt.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot reset WAL operation to committed (SQLite step not DONE)")
            }
        }
    }

    // MARK: - 网络恢复退避重置（REQ001-D.2.2，对称 legacy retryTransientOperations）

    /// 网络恢复时清零 committed 行的 next_retry_at（立即重选，不等退避到期）。
    /// 对称 legacy `retryTransientOperations`（Completion L194-205：UPDATE sync_queue SET next_attempt_at=NULL
    /// WHERE blocked_by_conflict=0 AND is_auth_failure=0 AND is_permanent_failure=0）。
    ///
    /// 相位语义等价：`phase='committed'` 天然排除
    ///   - blocked（conflict/auth，recordWALFailure L245-250 写 phase='blocked' + next_retry_at=NULL）
    ///   - failed（permanent，recordWALFailure L247-248 写 phase='failed' + next_retry_at=NULL）
    ///   - sending（在途，claimWAL L135 写 phase='sending'）
    /// 即与 legacy 三标志过滤（blocked_by_conflict / is_auth_failure / is_permanent_failure）语义等价。
    /// `next_retry_at IS NOT NULL` 进一步限定只重置真正在退避的行（已 NULL 的 committed 立即可选行不动）。
    /// updated_at bump 对齐表内惯例（claimWAL/recordWALFailure/recordWALSuccess 均写 updated_at）。
    public func retryTransientWAL(now: Date = Date()) throws {
        try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            let stmt = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_operations_wal
            SET next_retry_at = NULL, updated_at = ?
            WHERE vault_id = ? AND phase = 'committed' AND next_retry_at IS NOT NULL;
            """)
            stmt.bindDouble(now.timeIntervalSince1970, at: 1)
            stmt.bindText(vaultId, at: 2)
            guard stmt.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot reset WAL transient backoff (SQLite step not DONE)")
            }
        }
    }

    // MARK: - 忽略规则重评估（REQ001-D.6.1.2 / AD-86）

    /// REQ001-D.6.1.2：忽略规则重评估事务。扫描 phase='committed' WAL 行，逐条 shouldIgnore 判定，
    /// 命中→单事务 UPDATE phase='cancelled' + last_error_code='IGNORED_CANCELLED'
    /// + item_generations.is_dirty=1（R-3 方案③标记，不删 generation 行不删 payload 物理文件）。
    ///
    /// 裁决落点（AD-86）：
    ///   D-2 返回 Int?——nil=consumer lease busy deferred（调用方不得更新 lastReevaluatedAt，
    ///       DEF-151 兜底依赖时间戳比对下轮重试）。
    ///   R-1① shouldIgnore 闭包由调用方注入（Sync L2 不可 import VFS L3，层级硬约束）。
    ///   R-2① 全量加载 sync_items 进内存字典（生产规模安全；>50_000 行 warning 探针，惰性查留降级注记）。
    ///   R-3① 明文路径一律走 sync_items.name parent 链重构（不使用密文 target_path）。
    ///   D-09 决策②：sending 行不触碰（在途上传不中断）；决策④：cancelled 终态不恢复 committed。
    ///
    /// 幂等：UPDATE … WHERE phase='committed' 精确等值——cancelled 终态二次执行零匹配。
    /// 单事务原子性：任一 UPDATE 失败→withTransaction 整事务 ROLLBACK，无半取消态。
    /// - Returns: 取消的行数；nil=lease busy deferred。
    public func reevaluateCommittedWAL(
        vaultId: String,
        shouldIgnore: (String, String, Bool, String) -> Bool
    ) throws -> Int? {
        // 单消费者互斥（复用 acquireConsumerLease 同一 consumer.lock）——重评估扫描+UPDATE 与
        // drain claimWAL 串行。nonBlocking=true：另一消费者在跑时立即返回 nil defer（不阻塞调用方）。
        guard let lease = try acquireConsumerLease() else {
            Logger.shared.info(.sync, "📌 Ignore-rules WAL reevaluation deferred: consumer lease busy (vaultId=\(vaultId))")
            return nil
        }
        defer { lease.release() }

        return try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            let now = Date().timeIntervalSince1970

            // ① SELECT 全部 phase='committed' 候选行（INDEXED BY idx_wal_queue 复用 (vault_id,phase) 索引）。
            //    name/is_directory/parent 链不从 JOIN 取，统一自 itemMap 字典取（步②全量加载）。
            let candidateStmt = try SQLiteStatement(db: handle, sql: """
            SELECT w.operation_id, w.object_id, w.generation, w.create_acceptance_id
            FROM sync_operations_wal w INDEXED BY idx_wal_queue
            WHERE w.vault_id = ? AND w.phase = 'committed';
            """)
            candidateStmt.bindText(vaultId, at: 1)

            // ② 全量加载本 vault sync_items（object_id → (name,parent_id,is_directory)）进字典（AD-86 R-2①）。
            let itemsStmt = try SQLiteStatement(db: handle, sql: """
            SELECT object_id, name, parent_id, is_directory FROM sync_items WHERE vault_id = ?;
            """)
            itemsStmt.bindText(vaultId, at: 1)
            var itemMap: [String: (name: String, parentId: String?, isDirectory: Bool)] = [:]
            while itemsStmt.step() == SQLiteStatement.rowCode {
                itemMap[itemsStmt.columnText(at: 0)] = (
                    itemsStmt.columnText(at: 1),
                    itemsStmt.columnOptionalText(at: 2),
                    itemsStmt.columnBool(at: 3)
                )
            }
            if itemMap.count > 50_000 {
                Logger.shared.warning(.sync, "📌 Ignore-rules reevaluation loading large sync_items map (count=\(itemMap.count), vaultId=\(vaultId))")
            }

            // ③ 遍历候选行：重构明文相对路径（parent 链上溯），逐条 shouldIgnore。
            var cancelledCount = 0
            while candidateStmt.step() == SQLiteStatement.rowCode {
                let operationId = candidateStmt.columnText(at: 0)
                let objectId = candidateStmt.columnText(at: 1)
                let generation = candidateStmt.columnText(at: 2)
                // A journal-first create is still being activated. Ignore rules may
                // not cancel it until its immutable acceptance has retired; doing so
                // would delete the accepted payload while its gated mirror appears set.
                if try isHeldByActiveCreateAcceptance(candidateStmt.columnOptionalText(at: 3)) {
                    continue
                }
                if let legacyQueue,
                   try legacyQueue.hasRelocationGate(walOperationId: operationId) {
                    continue
                }
                // sync_items 行缺失（FK CASCADE 窗口期孤儿）：跳过不取消，保守留给 D.6.5 闸门/对账。
                guard let item = itemMap[objectId] else {
                    Logger.shared.warning(.sync, "📌 WAL row \(operationId) has no sync_items parent, skip reevaluation")
                    continue
                }

                // 明文相对路径重构：叶名上溯 parent 链拼接 "/"（visited Set 防异常数据环路死循环）；
                // 链断裂（parent 指向已删行）→截断为已知段保守判定（不匹配则不取消）。
                var path = item.name
                var visited: Set<String> = [objectId]
                var cursor = item.parentId
                while let parentId = cursor, !parentId.isEmpty, !visited.contains(parentId) {
                    guard let parent = itemMap[parentId] else { break }
                    path = parent.name + "/" + path
                    visited.insert(parentId)
                    cursor = parent.parentId
                }

                // 不命中→跳过（不取消）。命中规则才进入取消分支。
                guard shouldIgnore(path, item.name, item.isDirectory, vaultId) else { continue }

                // ④ 命中→UPDATE phase='cancelled'（WHERE 含 phase='committed' 精确等值，幂等安全）。
                let walStmt = try SQLiteStatement(db: handle, sql: """
                UPDATE sync_operations_wal
                SET phase = 'cancelled', last_error_code = 'IGNORED_CANCELLED',
                    last_error_message = ?, updated_at = ?
                WHERE operation_id = ? AND vault_id = ? AND phase = 'committed';
                """)
                walStmt.bindText("Cancelled by ignore-rule reevaluation (REQ001-D.6.1.2)", at: 1)
                walStmt.bindDouble(now, at: 2)
                walStmt.bindText(operationId, at: 3)
                walStmt.bindText(vaultId, at: 4)
                guard walStmt.step() == SQLiteStatement.doneCode else {
                    throw SyncError.operationFailed("Cannot cancel WAL operation on ignore-rule reevaluation")
                }
                // sqlite3_changes()==0：并发被领走改 sending 或已 cancelled——跳过不报错（幂等核心）。
                guard SQLiteConnection.changesCount(on: handle) == 1 else { continue }

                // ⑤ R-3 方案③：同事务 item_generations.is_dirty=1（幂等，committed 行已是 1，changes 0/1 均可）。
                // 不 DELETE item_generations 行、不删 Payloads 物理文件——物理清理归 D.6.1.3 回退后引用计数驱动。
                let genStmt = try SQLiteStatement(db: handle, sql: """
                UPDATE item_generations SET is_dirty = 1
                WHERE generation_id = ? AND vault_id = ?;
                """)
                genStmt.bindText(generation, at: 1)
                genStmt.bindText(vaultId, at: 2)
                guard genStmt.step() == SQLiteStatement.doneCode else {
                    throw SyncError.operationFailed("Cannot mark generation dirty on ignore-rule reevaluation")
                }
                cancelledCount += 1
            }
            return cancelledCount
        }
    }

    // MARK: - cancelled 回退（REQ001-D.6.1.3 / G-A.7 第三腿）

    /// REQ001-D.6.1.3：cancelled WAL 行 sync_status 回退 + item_generations 引用解除。
    ///
    /// D.6.1.2 `reevaluateCommittedWAL` 标 cancelled 后 sync_status 仍 'localCommitted'
    /// （AD-86 R-7① 边界纪律）。本方法补齐下半段：独立事务扫描
    /// `phase='cancelled' AND last_error_code='IGNORED_CANCELLED'` 行，LEFT JOIN sync_items
    /// 取 etag 判定回退目标态（R-3①，Committer:190 `confirmed ? "synced" : "localCommitted"` 先例）：
    ///   - etag IS NOT NULL → 'synced'（远端已有确认版本）
    ///   - etag IS NULL     → 'localOnly'（纯本地新建未上传，SyncStatus.swift:4 语义）
    /// 同事务 DELETE 关联 item_generations 行（R-4①：解除引用→payload_path 从 PayloadJanitor
    /// 保护集脱落→payload 脱落入孤儿集）。事务后逐 sha 调 `deletePayloadIfUnreferenced`
    /// （R-5①：JournalRecovery:331 先例，文件 IO 不入事务）。cancelled WAL 行保留（R-7①：审计链终态不删）。
    ///
    /// DEF-204（红线·规格悖反族）：② UPDATE 同语句置 `current_generation = NULL`（源头根治）。
    /// 依据 spec §3 sync_items.current_generation ↔ item_generations 一致性不变量：③ DELETE
    /// generation 行后若 current_generation 保留旧 UUID 非 NULL 即悬空指针（代次行已不存在）。
    /// 修前生产形态携带悬空非 NULL 代次指针，由 DEF-196 claim 侧 `claimLocalOnlyForBackfill`
    /// （DirectoryReconciliation:687）兜底置 NULL——本修在源头清零后该兜底转为 defense-in-depth
    /// 冗余（保留不动，无害幂等 no-op）。幂等性不变：UPDATE current_generation=NULL 已 NULL 时 changes=0。
    ///
    /// 幂等（§4.5）：UPDATE sync_status 已目标值 changes=0；DELETE generation 已删 0 行；
    /// 二次执行零副作用。DEF-151 兜底重入同路径（T-24 崩溃恢复补做）。
    /// - Returns: 被处理的 cancelled 行数（供测试断言 + 日志）。
    public func revertCancelledSyncStatus(vaultId: String) throws -> Int {
        var shasToCleanup: Set<String> = []
        var revertedCount = 0

        try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            let now = Date().timeIntervalSince1970

            // ① SELECT cancelled+IGNORED_CANCELLED 行，LEFT JOIN sync_items(etag) + item_generations(sha256)。
            //    WHERE 精确等值 phase='cancelled' AND last_error_code='IGNORED_CANCELLED'（D.6.1.2 产物标识）。
            let selectStmt = try SQLiteStatement(db: handle, sql: """
            SELECT w.object_id, w.generation, g.sha256, s.etag
            FROM sync_operations_wal w
            LEFT JOIN item_generations g ON g.generation_id = w.generation
            LEFT JOIN sync_items s ON s.vault_id = w.vault_id AND s.object_id = w.object_id
            WHERE w.vault_id = ? AND w.phase = 'cancelled' AND w.last_error_code = 'IGNORED_CANCELLED';
            """)
            selectStmt.bindText(vaultId, at: 1)

            while selectStmt.step() == SQLiteStatement.rowCode {
                let objectId = selectStmt.columnText(at: 0)
                let generation = selectStmt.columnText(at: 1)
                let sha = selectStmt.columnOptionalText(at: 2)
                let etag = selectStmt.columnOptionalText(at: 3)

                // R-3①：etag IS NOT NULL → 'synced'（远端已确认）；etag IS NULL → 'localOnly'（纯本地）。
                let targetStatus = (etag != nil) ? "synced" : "localOnly"

                // ② UPDATE sync_items.sync_status + current_generation=NULL（DEF-204 源头根治：DELETE generation
                //    行前置 NULL，清除悬空代次指针；幂等：已目标值/已 NULL changes=0 无害）。
                let updateStmt = try SQLiteStatement(db: handle, sql: """
                UPDATE sync_items SET sync_status = ?, current_generation = NULL, updated_at = ?
                WHERE vault_id = ? AND object_id = ?;
                """)
                updateStmt.bindText(targetStatus, at: 1)
                updateStmt.bindDouble(now, at: 2)
                updateStmt.bindText(vaultId, at: 3)
                updateStmt.bindText(objectId, at: 4)
                guard updateStmt.step() == SQLiteStatement.doneCode else {
                    throw SyncError.operationFailed("Cannot revert sync_status on cancelled WAL revert")
                }

                // ③ R-4①：DELETE item_generations 行（解除 payload 引用→PayloadJanitor 保护集脱落）。
                //    幂等：已删 0 行无害（sqlite3_changes==0 静默）。
                let deleteStmt = try SQLiteStatement(db: handle, sql: """
                DELETE FROM item_generations WHERE generation_id = ? AND vault_id = ?;
                """)
                deleteStmt.bindText(generation, at: 1)
                deleteStmt.bindText(vaultId, at: 2)
                guard deleteStmt.step() == SQLiteStatement.doneCode else {
                    throw SyncError.operationFailed("Cannot delete item_generations row on cancelled WAL revert")
                }

                // 收集 sha 供事务后清理（R-5①）。sha=nil（generation 行已不存在/旧 UUID 路径）跳过。
                if let sha = sha {
                    shasToCleanup.insert(sha)
                }
                revertedCount += 1
            }
        }

        // ④ R-5①：事务后逐 sha deletePayloadIfUnreferenced（JournalRecovery:331 先例）。
        //    count==0 才物理删除（共享 payload 多引用守卫，T-22）；文件 IO 不入事务。
        //    Pending/local-only create ownership is in the legacy DB, not generations.
        //    Unreadable ownership fails closed for this pass.
        let protectedBasenames: Set<String>?
        do {
            protectedBasenames = try legacyQueue?.createAcceptancePayloadBasenames() ?? []
        } catch {
            Logger.shared.error(.sync, "📌 Cancelled WAL revert skipped payload deletion: create payload ownership is unavailable: \(error.localizedDescription)")
            protectedBasenames = nil
        }
        if let protectedBasenames {
            let committer = SyncGenerationCommitter(syncDatabase: syncDatabase, vaultId: vaultId)
            for sha in shasToCleanup {
                do {
                    try committer.deletePayloadIfUnreferenced(
                        sha: sha, vaultId: vaultId, protecting: protectedBasenames)
                } catch {
                    Logger.shared.warning(.sync, "📌 Cancelled WAL revert payload cleanup failed (sha=\(sha.prefix(12))…, orphan payload fallback per spec §5): \(error.localizedDescription)")
                }
            }
        }

        return revertedCount
    }

    // MARK: - 内部辅助

    /// 解析 SELECT 行为 WALQueueItem（列序对齐四处固定 SELECT，0..23）。
    private func parseWALItem(_ stmt: SQLiteStatement) -> WALQueueItem {
        WALQueueItem(
            operationId: stmt.columnText(at: 0),
            vaultId: stmt.columnText(at: 1),
            objectId: stmt.columnText(at: 2),
            parentId: stmt.columnOptionalText(at: 3),
            operationType: stmt.columnText(at: 4),
            generation: stmt.columnText(at: 5),
            payloadId: stmt.columnOptionalText(at: 6),
            payloadSize: stmt.columnInt64(at: 7),
            payloadHash: stmt.columnOptionalText(at: 8),
            sourcePath: stmt.columnOptionalText(at: 9),
            targetPath: stmt.columnText(at: 10),
            expectedBaseETag: stmt.columnOptionalText(at: 11),
            dependencyIds: stmt.columnOptionalText(at: 12),
            retryCount: Int(stmt.columnInt64(at: 13)),
            nextRetryAt: stmt.columnOptionalDouble(at: 14).map { Date(timeIntervalSince1970: $0) },
            lastErrorCode: stmt.columnOptionalText(at: 15),
            lastErrorMessage: stmt.columnOptionalText(at: 16),
            createdAt: Date(timeIntervalSince1970: stmt.columnDouble(at: 17)),
            payloadPath: stmt.columnOptionalText(at: 18),
            name: stmt.columnText(at: 19),
            isDirectory: stmt.columnBool(at: 20),
            sourceStableId: stmt.columnOptionalText(at: 21),
            contentSize: stmt.columnOptionalInt64(at: 22),
            localModifiedAt: (stmt.columnOptionalDouble(at: 25) ?? stmt.columnOptionalDouble(at: 23)).map { Date(timeIntervalSince1970: $0) },
            acceptedName: stmt.columnOptionalText(at: 24),
            currentGeneration: stmt.columnOptionalText(at: 26),
            createAcceptanceId: stmt.columnOptionalText(at: 27),
            traceId: stmt.columnOptionalText(at: 28)
        )
    }

    /// The failed row's own generation is the only valid successor baseline.
    /// Object-level targeting may resolve to a newer key, but never to a newer generation.
    private func walOperationIdentity(handle: OpaquePointer, operationId: String) throws -> (objectId: String, generationId: String, operationType: String)? {
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT object_id, generation, operation_type FROM sync_operations_wal
            WHERE operation_id = ? AND vault_id = ? LIMIT 1;
            """)
        stmt.bindText(operationId, at: 1)
        stmt.bindText(vaultId, at: 2)
        let code = stmt.step()
        if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else {
            throw SyncError.operationFailed("Cannot read failed WAL operation identity")
        }
        return (stmt.columnText(at: 0), stmt.columnText(at: 1), stmt.columnText(at: 2))
    }

    // MARK: - WAL ↔ legacy 具体操作关联清理

    /// Delete only the mirror whose durable link names this exact WAL operationId.
    /// Unlinked rows (including legacy-only successors) are deliberately retained;
    /// no created_at window or same-path inference is a safe substitute for identity.
    /// operationId == nil is the startup residual sweep over all succeeded WAL rows.
    @discardableResult
    func deleteLegacyCounterparts(operationId: String? = nil) throws -> Int {
        guard let legacy = legacyQueue else { return 0 }
        return try withLegacyCommitLease(legacy) {
            try legacy.checkMigrationIfNeeded()
            let operationIds = try succeededOperationIds(operationId: operationId)
            guard !operationIds.isEmpty else { return 0 }

            return try legacy.conn.withTransaction {
                let handle = try legacy.conn.getHandle()
                var cleanedCount = 0
                for operationId in operationIds {
                    if legacy.hasVolatileCompletion(operationId: operationId) { continue }
                    let link = try SQLiteStatement(db: handle, sql: """
                        SELECT legacy_item_id FROM sync_wal_legacy_links
                        WHERE wal_operation_id = ? LIMIT 1;
                        """)
                    link.bindText(operationId, at: 1)
                    guard link.step() == SQLiteStatement.rowCode,
                          let legacyItemId = link.columnOptionalText(at: 0) else { continue }

                    // A durable completion receipt still needs its exact row for the
                    // atomic queue completion and successor ETag handoff. Legacy-first
                    // completions are keyed by completion:L, so both receipt identities
                    // must be protected. Startup residual cleanup must never consume
                    // that row before recoverJournalCommits replays the receipt.
                    if legacy.hasVolatileCompletion(operationId: legacyItemId) { continue }
                    let pendingReceipt = try SQLiteStatement(db: handle, sql: """
                        SELECT 1 FROM sync_commit_journal WHERE id IN (?, ?) LIMIT 1;
                        """)
                    pendingReceipt.bindText("completion:" + operationId, at: 1)
                    pendingReceipt.bindText("completion:" + legacyItemId, at: 2)
                    let receiptCode = pendingReceipt.step()
                    if receiptCode == SQLiteStatement.rowCode { continue }
                    guard receiptCode == SQLiteStatement.doneCode else {
                        throw SyncError.operationFailed("Cannot inspect pending completion receipt")
                    }

                    let delete = try SQLiteStatement(db: handle, sql: "DELETE FROM sync_queue WHERE id = ?;")
                    delete.bindText(legacyItemId, at: 1)
                    guard delete.step() == SQLiteStatement.doneCode else {
                        throw SyncError.operationFailed("Cannot delete exactly linked legacy counterpart")
                    }
                    cleanedCount += Int(SQLiteConnection.changesCount(on: handle))
                    // The queue delete trigger normally removes this link. Also clear
                    // a stale link left by an older schema so replay remains idempotent.
                    let unlink = try SQLiteStatement(db: handle, sql: """
                        DELETE FROM sync_wal_legacy_links WHERE wal_operation_id = ?;
                        """)
                    unlink.bindText(operationId, at: 1)
                    guard unlink.step() == SQLiteStatement.doneCode else {
                        throw SyncError.operationFailed("Cannot retire WAL legacy identity link")
                    }
                }
                return cleanedCount
            }
        }
    }

    private func deleteLegacyCounterpart(operationId: String) {
        do {
            _ = try deleteLegacyCounterparts(operationId: operationId)
        } catch {
            // 不报错：双写失败侧可能未写 legacy 行，或 legacy db 不可用（flag=true 纯 WAL 场景）。
            Logger.shared.error(.sync, "WAL legacy counterpart deletion skipped (best-effort): \(error.localizedDescription)")
        }
    }

    private func succeededOperationIds(operationId: String?) throws -> [String] {
        let filter = operationId == nil ? "" : " AND operation_id = ?"
        let statement = try SQLiteStatement(db: try syncDatabase.getHandle(), sql: """
            SELECT operation_id FROM sync_operations_wal
            WHERE vault_id = ? AND phase = 'succeeded'\(filter)
            ORDER BY created_at, rowid;
            """)
        statement.bindText(vaultId, at: 1)
        if let operationId { statement.bindText(operationId, at: 2) }
        var ids: [String] = []
        while statement.step() == SQLiteStatement.rowCode {
            if let id = statement.columnOptionalText(at: 0) { ids.append(id) }
        }
        return ids
    }

    /// 与 SyncService.withJournalCommit 使用同一把跨进程锁和线程内重入标记。
    /// succeeded WAL 扫描与精确链接删除位于同一租约内，避免双写在扫描/删除之间变化。
    private func withLegacyCommitLease<Result>(_ legacy: OfflineSyncQueue,
                                                action: () throws -> Result) throws -> Result {
        let url = legacy.persistenceURL.appendingPathExtension("commit.lock").standardizedFileURL.resolvingSymlinksInPath()
        let scopeKey = "CloudDrive.sync.commit." + url.path
        let scopes = Thread.current.threadDictionary
        if scopes[scopeKey] != nil { return try action() }
        guard let lease = try SyncFileLease(url: url, nonBlocking: false) else {
            throw SyncError.operationFailed("Cannot acquire sync commit lease")
        }
        scopes[scopeKey] = true
        defer {
            scopes.removeObject(forKey: scopeKey)
            lease.release()
        }
        return try action()
    }
}
