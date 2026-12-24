import CloudDriveContracts
import CloudDriveSupport
//
//  SyncDatabaseSchema.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.1.2「sync_v2.db DDL 迁移确认」——sync_v2.db 权威六表 schema 落地。
//  严格对齐 docs/sync-specification.md §3 六表 DDL + 十索引；连接级补齐 foreign_keys PRAGMA；
//  user_version 演进通道预留。方案 B：独立 schema 文件，不改 SyncDatabaseOpener（D.4.3 资产）。
//

import Foundation
import SQLite3

/// sync_v2.db 权威 schema 工具（纯静态，无实例）。
///
/// 职责：在 `SyncDatabaseOpener` 打开的 connection 上幂等建立 sync-spec §3 六表 + 十索引，
/// 并补齐 `PRAGMA foreign_keys = ON`（连接级；SQLiteConnection 未设此 PRAGMA，见分析 §3）。
///
/// 衔接契约（方案 B，不改 D.4.3 opener）：
/// `SyncDatabaseOpener.openSyncDatabase(at:)` → 拿到 connection → `SyncDatabaseSchema.ensure(on:)`。
public enum SyncDatabaseSchema {
    /// v2 adds nullable sync_operations_wal.source_stable_id. v3 adds nullable
    /// sync_change_log.old_parent_id/event_id. v4 pins upload presentation metadata
    /// to item_generations so an older in-flight generation never reads a newer edit.
    /// v5 adds nullable sync_operations_wal.create_acceptance_id so the scheduler can
    /// hold a journal-first create until *both* sync tracks (legacy mirror + WAL) are
    /// activated; NULL rows keep the pre-v5 scheduler behaviour exactly.
    /// v6 adds nullable trace_id, idempotency_key, dead_letter_reason, and duration_ms
    /// on sync_operations_wal for end-to-end tracing, idempotent replay, DLQ diagnosis, and latency tracking.
    public static let schemaVersion: Int = 23

    /// 在给定连接上幂等确保 sync_v2.db 六表 schema 就绪。
    ///
    /// 步骤：
    /// ① 事务外 `PRAGMA foreign_keys = ON`（SQLite 限制：foreign_keys 不得在事务中切换）。
    /// ② 读 `PRAGMA user_version`：低于当前版执行幂等建表/列迁移；高于当前版保持未来库不触碰。
    /// ③ 按依赖序建六表（sync_items 先建，被 3 表外键引用）+ 九索引，全部 IF NOT EXISTS 幂等。
    /// ④ v1→v2 追加 nullable `source_stable_id`；v2→v3 追加 nullable
    ///    `old_parent_id/event_id` 与 event 部分唯一索引；v3→v4 给 generation
    ///    追加 nullable `accepted_name/accepted_modified_at`，旧行均保持 NULL。
    public static func ensure(on connection: SQLiteConnection) throws {
        // ① foreign_keys 必须在事务外设置（SQLite 限制：不能在事务中切换）。
        try connection.execute(sql: "PRAGMA foreign_keys = ON;")

        // ② 读 user_version 决定迁移策略。
        let version = try readUserVersion(on: connection)
        if version > schemaVersion {
            // 未来更高版 schema：留给后续迁移函数处理，首版不触碰。
            return
        }

        // ③ 按依赖序建六表 + 十索引（IF NOT EXISTS 幂等），随后执行真实列迁移。
        try connection.withTransaction {
            for ddl in syncSchemaStatements {
                try connection.execute(sql: ddl)
            }
            if try !hasColumn("source_stable_id", table: "sync_operations_wal", on: connection) {
                try connection.execute(sql: "ALTER TABLE sync_operations_wal ADD COLUMN source_stable_id TEXT;")
            }
            // Keep the stable-owner branch of exact membership checks indexed.
            // Create only after the v1→v2 column migration has converged.
            try connection.execute(sql:"CREATE INDEX IF NOT EXISTS idx_wal_stable_owner ON sync_operations_wal(vault_id, source_stable_id, phase);")
            if try !hasColumn("old_parent_id", table: "sync_change_log", on: connection) {
                try connection.execute(sql: "ALTER TABLE sync_change_log ADD COLUMN old_parent_id TEXT;")
            }
            if try !hasColumn("event_id", table: "sync_change_log", on: connection) {
                try connection.execute(sql: "ALTER TABLE sync_change_log ADD COLUMN event_id TEXT;")
            }
            if try !hasColumn("accepted_name", table: "item_generations", on: connection) {
                try connection.execute(sql: "ALTER TABLE item_generations ADD COLUMN accepted_name TEXT;")
            }
            if try !hasColumn("accepted_modified_at", table: "item_generations", on: connection) {
                try connection.execute(sql: "ALTER TABLE item_generations ADD COLUMN accepted_modified_at REAL;")
            }
            if try !hasColumn("create_acceptance_id", table: "sync_operations_wal", on: connection) {
                try connection.execute(sql: "ALTER TABLE sync_operations_wal ADD COLUMN create_acceptance_id TEXT;")
            }
            if try !hasColumn("trace_id", table: "sync_operations_wal", on: connection) {
                try connection.execute(sql: "ALTER TABLE sync_operations_wal ADD COLUMN trace_id TEXT;")
            }
            if try !hasColumn("idempotency_key", table: "sync_operations_wal", on: connection) {
                try connection.execute(sql: "ALTER TABLE sync_operations_wal ADD COLUMN idempotency_key TEXT;")
            }
            if try !hasColumn("dead_letter_reason", table: "sync_operations_wal", on: connection) {
                try connection.execute(sql: "ALTER TABLE sync_operations_wal ADD COLUMN dead_letter_reason TEXT;")
            }
            if try !hasColumn("duration_ms", table: "sync_operations_wal", on: connection) {
                try connection.execute(sql: "ALTER TABLE sync_operations_wal ADD COLUMN duration_ms INTEGER;")
            }
            try connection.execute(sql: """
                CREATE UNIQUE INDEX IF NOT EXISTS idx_wal_idempotency_key
                ON sync_operations_wal(vault_id, idempotency_key) WHERE idempotency_key IS NOT NULL;
                """)
            try connection.execute(sql: """
                CREATE INDEX IF NOT EXISTS idx_wal_trace_id
                ON sync_operations_wal(trace_id) WHERE trace_id IS NOT NULL;
                """)
            try connection.execute(sql: """
                CREATE UNIQUE INDEX IF NOT EXISTS idx_change_log_event_id
                ON sync_change_log(vault_id, event_id) WHERE event_id IS NOT NULL;
                """)
            // v7 additive durable acceptance order. No historical WAL row is
            // backfilled from its wall clock or mutable object/path key.
            try connection.execute(sql: """
                CREATE TABLE IF NOT EXISTS sync_namespace_acceptances (
                    sequence INTEGER PRIMARY KEY AUTOINCREMENT,
                    vault_id TEXT NOT NULL, operation_id TEXT NOT NULL UNIQUE,
                    object_id TEXT NOT NULL, source_stable_id TEXT,
                    accepted_parent_id TEXT, operation_type TEXT NOT NULL,
                    accepted_target_path TEXT NOT NULL, accepted_source_path TEXT,
                    current_target_path TEXT NOT NULL,
                    slot_generation INTEGER NOT NULL DEFAULT 0,
                    state TEXT NOT NULL, attempted INTEGER NOT NULL DEFAULT 0,
                    legacy_item_id TEXT UNIQUE
                );
                """)
            if try !hasColumn("confirmed_etag", table: "sync_namespace_acceptances", on: connection) {
                try connection.execute(sql: "ALTER TABLE sync_namespace_acceptances ADD COLUMN confirmed_etag TEXT;")
            }
            try connection.execute(sql: """
                CREATE TABLE IF NOT EXISTS sync_namespace_file_deletions (
                    operation_id TEXT PRIMARY KEY, legacy_item_id TEXT NOT NULL UNIQUE,
                    acceptance_id TEXT NOT NULL UNIQUE, vault_id TEXT NOT NULL,
                    object_id TEXT NOT NULL, stable_id TEXT NOT NULL,
                    target_path TEXT NOT NULL, predecessor_operation_id TEXT,
                    intent_json TEXT NOT NULL
                );
                """)
            try connection.execute(sql: """
                CREATE TABLE IF NOT EXISTS sync_namespace_file_moves (
                    operation_id TEXT PRIMARY KEY, legacy_item_id TEXT NOT NULL UNIQUE,
                    acceptance_id TEXT NOT NULL UNIQUE, vault_id TEXT NOT NULL,
                    object_id TEXT NOT NULL, stable_id TEXT NOT NULL,
                    source_path TEXT NOT NULL, target_path TEXT NOT NULL,
                    predecessor_operation_id TEXT, intent_json TEXT NOT NULL
                );
                """)
            // v11: backend reported successful MOVE without a destination
            // revision. Retain exact source validator; never send MOVE again.
            if try !hasColumn("committed_source_etag", table: "sync_namespace_file_moves", on: connection) {
                try connection.execute(sql: "ALTER TABLE sync_namespace_file_moves ADD COLUMN committed_source_etag TEXT;")
            }
            // v12: immutable shortened-file content/sidecar/stage proof and
            // one-way network phases. No historical proof is manufactured.
            try connection.execute(sql: """
                CREATE TABLE IF NOT EXISTS sync_shortened_delete_proofs(
                    operation_id TEXT NOT NULL PRIMARY KEY, legacy_item_id TEXT UNIQUE,
                    vault_id TEXT NOT NULL, object_id TEXT NOT NULL, source_stable_id TEXT,
                    contents_path TEXT NOT NULL, intent_json TEXT NOT NULL,
                    phase TEXT NOT NULL CHECK(phase IN ('prepared','contentAttempted','contentConfirmed','cleanupAttempted','finished'))
                );
                """)
            // v13: immutable directory deletion snapshot and per-entry phases.
            // Old root intents do not gain fabricated children or versions.
            try connection.execute(sql: """
                CREATE TABLE IF NOT EXISTS sync_directory_delete_plans(
                    operation_id TEXT PRIMARY KEY, legacy_item_id TEXT NOT NULL UNIQUE,
                    acceptance_id TEXT NOT NULL UNIQUE, generation_id TEXT NOT NULL,
                    vault_id TEXT NOT NULL, root_object_id TEXT NOT NULL, root_stable_id TEXT NOT NULL,
                    intent_json TEXT NOT NULL
                );
                """)
            try connection.execute(sql: """
                CREATE TABLE IF NOT EXISTS sync_directory_delete_entries(
                    operation_id TEXT NOT NULL, object_id TEXT NOT NULL, stable_id TEXT NOT NULL,
                    entry_json TEXT NOT NULL, phase TEXT NOT NULL DEFAULT 'planned',
                    proof_json TEXT, PRIMARY KEY(operation_id,object_id)
                );
                """)
            try connection.execute(sql: """
                CREATE TABLE IF NOT EXISTS sync_directory_delete_actions(
                    operation_id TEXT NOT NULL, object_id TEXT NOT NULL, action_index INTEGER NOT NULL,
                    action_json TEXT NOT NULL, phase TEXT NOT NULL CHECK(phase IN ('planned','attempted','confirmed')),
                    PRIMARY KEY(operation_id,object_id,action_index)
                );
                """)
            // v22: an attempted first CREATE superseded by its exact accepted
            // directory DELETE. Distinct from never-dispatched cancellation;
            // preserve the exact observed partial revision (or absence).
            try connection.execute(sql: """
                CREATE TABLE IF NOT EXISTS sync_interrupted_upload_deletions(
                    operation_id TEXT PRIMARY KEY, legacy_item_id TEXT NOT NULL UNIQUE,
                    deletion_operation_id TEXT NOT NULL, vault_id TEXT NOT NULL,
                    object_id TEXT NOT NULL, stable_id TEXT NOT NULL, generation_id TEXT NOT NULL,
                    target_path TEXT NOT NULL, acceptance_token TEXT NOT NULL, proof_json TEXT NOT NULL,
                    deletion_kind TEXT NOT NULL DEFAULT 'directory' CHECK(deletion_kind IN ('directory','file'))
                );
                """)
            // Preserve evidence from the earlier directory-only v22 candidate.
            if try hasColumn("directory_operation_id",table:"sync_directory_aborted_uploads",on:connection) {
                try connection.execute(sql:"""
                    INSERT OR IGNORE INTO sync_interrupted_upload_deletions(operation_id,legacy_item_id,deletion_operation_id,vault_id,object_id,stable_id,generation_id,target_path,acceptance_token,proof_json,deletion_kind)
                    SELECT operation_id,legacy_item_id,directory_operation_id,vault_id,object_id,stable_id,generation_id,target_path,acceptance_token,proof_json,'directory' FROM sync_directory_aborted_uploads;
                    """)
            }
            // v21: durable notification outbox for an actual reported Finder
            // deletion error. Mutation authority remains the retained WAL receipt.
            try connection.execute(sql: """
                CREATE TABLE IF NOT EXISTS sync_provider_delete_errors(
                    vault_id TEXT NOT NULL, operation_id TEXT NOT NULL, stable_id TEXT NOT NULL,
                    error_code TEXT NOT NULL CHECK(error_code IN ('serverUnreachable','notAuthenticated','cannotSynchronize')),
                    token TEXT NOT NULL, not_before REAL NOT NULL,
                    PRIMARY KEY(vault_id,operation_id,error_code)
                );
                """)
            // v20: incremental single-writer directory traversal. Only one
            // directory frame is discovered before its child work is registered.
            try connection.execute(sql: """
                CREATE TABLE IF NOT EXISTS sync_single_writer_delete_nodes(
                    operation_id TEXT NOT NULL, entry_path TEXT NOT NULL,
                    directory_id TEXT, parent_path TEXT, depth INTEGER NOT NULL,
                    node_json TEXT NOT NULL, frame_json TEXT,
                    next_action INTEGER NOT NULL DEFAULT 0,
                    action_attempted INTEGER NOT NULL DEFAULT 0,
                    done INTEGER NOT NULL DEFAULT 0,
                    PRIMARY KEY(operation_id,entry_path),
                    UNIQUE(operation_id,directory_id)
                );
                CREATE INDEX IF NOT EXISTS idx_single_writer_delete_next
                    ON sync_single_writer_delete_nodes(operation_id,done,depth DESC);
                """)
            // v14: operation-owned shortened-name MOVE phase journal.
            // A retained ciphertext witness is bound to the original accepted
            // operation; no historical/missing receipt is manufactured.
            try connection.execute(sql: """
                CREATE TABLE IF NOT EXISTS sync_managed_long_moves(
                    operation_id TEXT PRIMARY KEY, vault_id TEXT NOT NULL,
                    acceptance_id TEXT NOT NULL, generation_id TEXT NOT NULL,
                    stable_id TEXT NOT NULL, intent_json TEXT NOT NULL,
                    phase TEXT NOT NULL, state_json TEXT NOT NULL,
                    payload_released INTEGER NOT NULL DEFAULT 0
                );
                """)
            // v15: independent accepted directory UUID, exact root-delete
            // predecessor token and typed immutable physical mkdir receipt.
            try connection.execute(sql: """
                CREATE TABLE IF NOT EXISTS sync_namespace_directory_creates(
                    operation_id TEXT PRIMARY KEY, legacy_item_id TEXT NOT NULL UNIQUE,
                    vault_id TEXT NOT NULL, object_id TEXT NOT NULL, stable_id TEXT NOT NULL,
                    acceptance_id TEXT NOT NULL UNIQUE, generation_id TEXT NOT NULL,
                    target_path TEXT NOT NULL, predecessor_operation_id TEXT,
                    intent_json TEXT NOT NULL, receipt_json TEXT,
                    UNIQUE(vault_id,object_id)
                );
                """)
            // v16: typed exclusive mkdir phases. Unknown historical partial
            // wrappers cannot be retroactively assigned to this intent.
            if try !hasColumn("creation_state_json",table:"sync_namespace_directory_creates",on:connection) {
                try connection.execute(sql:"ALTER TABLE sync_namespace_directory_creates ADD COLUMN creation_state_json TEXT;")
            }
            // v18: stable directory UUID pointer migration, independent from
            // ordinary file payload MOVE and all descendant content addresses.
            try connection.execute(sql:"""
                CREATE TABLE IF NOT EXISTS sync_namespace_directory_moves(
                    operation_id TEXT PRIMARY KEY, legacy_item_id TEXT NOT NULL UNIQUE,
                    vault_id TEXT NOT NULL, object_id TEXT NOT NULL, stable_id TEXT NOT NULL,
                    acceptance_id TEXT NOT NULL UNIQUE, generation_id TEXT NOT NULL,
                    source_path TEXT NOT NULL, target_path TEXT NOT NULL,
                    source_predecessor_operation_id TEXT, target_predecessor_operation_id TEXT,
                    intent_json TEXT NOT NULL, state_json TEXT, receipt_json TEXT
                );
                """)
            // v19: final complete proof must be frozen after all MOVE-in/out
            // dependencies confirm, even for a tree with no pending member.
            if try !hasColumn("final_proof_ready",table:"sync_directory_delete_plans",on:connection) {
                try connection.execute(sql:"ALTER TABLE sync_directory_delete_plans ADD COLUMN final_proof_ready INTEGER NOT NULL DEFAULT 0;")
            }
            try connection.execute(sql: "CREATE INDEX IF NOT EXISTS idx_namespace_acceptance_slot ON sync_namespace_acceptances(vault_id,accepted_target_path,sequence);")
            try connection.execute(sql: "CREATE INDEX IF NOT EXISTS idx_namespace_acceptance_stable ON sync_namespace_acceptances(vault_id,source_stable_id,sequence);")
            try connection.execute(sql: """
                CREATE TABLE IF NOT EXISTS sync_namespace_acceptance_dependencies (
                    sequence INTEGER NOT NULL, predecessor_sequence INTEGER NOT NULL,
                    PRIMARY KEY(sequence,predecessor_sequence), CHECK(predecessor_sequence<sequence)
                );
                """)
            // v10: a move-out is also a predecessor of the old source slot.
            // Recreate the insert trigger on upgrade; do not backfill historical
            // missing ordering from stale paths or wall-clock timestamps.
            if version < 10 { try connection.execute(sql: "DROP TRIGGER IF EXISTS sync_namespace_acceptance_insert_v7;") }
            try connection.execute(sql: """
                CREATE TRIGGER IF NOT EXISTS sync_namespace_acceptance_insert_v7 AFTER INSERT ON sync_operations_wal BEGIN
                    INSERT INTO sync_namespace_acceptances(vault_id,operation_id,object_id,source_stable_id,accepted_parent_id,operation_type,accepted_target_path,accepted_source_path,current_target_path,state,attempted)
                    VALUES(NEW.vault_id,NEW.operation_id,NEW.object_id,NEW.source_stable_id,NEW.parent_id,NEW.operation_type,NEW.target_path,NEW.source_path,NEW.target_path,
                        CASE NEW.phase WHEN 'succeeded' THEN 'confirmed' WHEN 'cancelled' THEN 'cancelled' WHEN 'sending' THEN 'sending' ELSE NEW.phase END,
                        CASE WHEN NEW.phase IN ('sending','succeeded') THEN 1 ELSE 0 END);
                    UPDATE sync_namespace_acceptances SET slot_generation=COALESCE((SELECT previous.slot_generation FROM sync_namespace_acceptances previous WHERE previous.vault_id=NEW.vault_id AND previous.accepted_target_path=NEW.target_path AND previous.sequence<sync_namespace_acceptances.sequence AND previous.source_stable_id=NEW.source_stable_id AND NEW.source_stable_id IS NOT NULL AND NEW.source_stable_id<>'' AND previous.sequence=(SELECT MAX(p.sequence) FROM sync_namespace_acceptances p WHERE p.vault_id=NEW.vault_id AND p.accepted_target_path=NEW.target_path AND p.operation_id<>NEW.operation_id)),sequence) WHERE operation_id=NEW.operation_id;
                    INSERT OR IGNORE INTO sync_namespace_acceptance_dependencies(sequence,predecessor_sequence)
                    SELECT current.sequence, MAX(previous.sequence) FROM sync_namespace_acceptances current JOIN sync_namespace_acceptances previous ON previous.vault_id=current.vault_id AND previous.sequence<current.sequence AND (previous.accepted_target_path=current.accepted_target_path OR previous.current_target_path=current.accepted_target_path OR previous.accepted_source_path=current.accepted_target_path) WHERE current.operation_id=NEW.operation_id GROUP BY current.sequence;
                    INSERT OR IGNORE INTO sync_namespace_acceptance_dependencies(sequence,predecessor_sequence)
                    SELECT current.sequence, MAX(previous.sequence) FROM sync_namespace_acceptances current JOIN sync_namespace_acceptances previous ON previous.vault_id=current.vault_id AND previous.sequence<current.sequence AND previous.source_stable_id=current.source_stable_id WHERE current.operation_id=NEW.operation_id AND current.source_stable_id IS NOT NULL AND current.source_stable_id<>'' GROUP BY current.sequence;
                    INSERT OR IGNORE INTO sync_namespace_acceptance_dependencies(sequence,predecessor_sequence)
                    SELECT current.sequence, MAX(previous.sequence) FROM sync_namespace_acceptances current JOIN sync_namespace_acceptances previous ON previous.vault_id=current.vault_id AND previous.sequence<current.sequence AND previous.object_id=current.accepted_parent_id WHERE current.operation_id=NEW.operation_id AND previous.operation_type IN ('createDir','delete','move') GROUP BY current.sequence;
                    INSERT OR IGNORE INTO sync_namespace_acceptance_dependencies(sequence,predecessor_sequence)
                    SELECT current.sequence, MAX(previous.sequence) FROM sync_namespace_acceptances current JOIN sync_namespace_acceptances previous ON previous.vault_id=current.vault_id AND previous.sequence<current.sequence AND previous.current_target_path=current.accepted_source_path WHERE current.operation_id=NEW.operation_id AND current.accepted_source_path IS NOT NULL GROUP BY current.sequence;
                END;
                """)
            // v17: cancellation of a provably never-dispatched superseded
            // predecessor is terminal; a retried/unknown predecessor is not.
            if version < 17 { try connection.execute(sql: "DROP TRIGGER IF EXISTS sync_namespace_acceptance_phase_v7;") }
            try connection.execute(sql: """
                CREATE TRIGGER IF NOT EXISTS sync_namespace_acceptance_phase_v7 AFTER UPDATE OF phase,last_error_code,target_path ON sync_operations_wal BEGIN
                    UPDATE sync_namespace_acceptances SET current_target_path=NEW.target_path,
                        state=CASE WHEN NEW.phase='succeeded' THEN 'confirmed'
                                   WHEN NEW.phase='cancelled' THEN CASE WHEN attempted=0 AND NEW.retry_count=0
                                         AND ((OLD.phase IN ('prepared','committed') AND OLD.retry_count=0)
                                              OR (OLD.phase='cancelled' AND state='cancelled'))
                                         THEN 'cancelled' ELSE 'unknown' END
                                   WHEN NEW.phase='failed' AND NEW.last_error_code='superseded-by-delete'
                                        AND attempted=0 AND OLD.phase IN ('prepared','committed')
                                        AND OLD.retry_count=0 AND NEW.retry_count=0
                                        AND EXISTS (SELECT 1 FROM sync_tombstones t JOIN sync_items i
                                              ON i.vault_id=t.vault_id AND i.object_id=t.object_id AND i.remote_path=t.remote_path
                                            WHERE t.vault_id=NEW.vault_id AND t.object_id=NEW.object_id
                                              AND t.remote_path=NEW.target_path AND i.sync_status IN ('pendingDelete','deleted'))
                                        THEN 'cancelled'
                                   WHEN NEW.phase='failed' AND NEW.last_error_code='superseded-by-delete'
                                        AND state='cancelled' AND attempted=0 AND NEW.retry_count=0 THEN 'cancelled'
                                   WHEN NEW.phase='sending' AND NEW.last_error_code IN ('upload-proof-required','delete-proof-required') THEN 'unknown'
                                   WHEN NEW.phase='sending' THEN 'sending' ELSE NEW.phase END,
                        attempted=CASE WHEN attempted=1 OR NEW.phase IN ('sending','succeeded') THEN 1 ELSE 0 END
                    WHERE operation_id=NEW.operation_id;
                END;
                """)
            if version < 17 {
                // Repair only a retained v7+ authority that actually records
                // zero attempts and the exact old superseded generation.
                // Untracked historical rows and any attempted row stay held.
                try connection.execute(sql: """
                    UPDATE sync_namespace_acceptances AS a SET state='cancelled'
                    WHERE a.state='failed' AND a.attempted=0
                      AND EXISTS (SELECT 1 FROM sync_operations_wal w
                        WHERE w.operation_id=a.operation_id AND w.vault_id=a.vault_id
                          AND w.object_id=a.object_id AND w.source_stable_id IS a.source_stable_id
                          AND w.target_path=a.current_target_path AND w.phase='failed'
                          AND w.last_error_code='superseded-by-delete' AND w.retry_count=0
                          AND EXISTS (SELECT 1 FROM sync_tombstones t JOIN sync_items i
                                ON i.vault_id=t.vault_id AND i.object_id=t.object_id AND i.remote_path=t.remote_path
                              WHERE t.vault_id=w.vault_id AND t.object_id=w.object_id AND t.remote_path=w.target_path
                                AND i.sync_status IN ('pendingDelete','deleted')));
                    """)
            }
        }

        // DDL 已提交后单独设置版本；中途崩溃可由 IF NOT EXISTS + 列检查幂等恢复。
        if version < schemaVersion {
            try connection.execute(sql: "PRAGMA user_version = \(schemaVersion);")
        }
    }

    private static func hasColumn(_ column: String, table: String, on connection: SQLiteConnection) throws -> Bool {
        // table/column are internal constants, never user input.
        let statement = try SQLiteStatement(db: connection.getHandle(), sql: "PRAGMA table_info(\(table));")
        while statement.step() == SQLITE_ROW {
            if statement.columnText(at: 1) == column { return true }
        }
        return false
    }

    /// 读取 `PRAGMA user_version`（事务外执行）。
    private static func readUserVersion(on connection: SQLiteConnection) throws -> Int {
        let statement = try SQLiteStatement(db: connection.getHandle(), sql: "PRAGMA user_version;")
        guard statement.step() == SQLITE_ROW else { return 0 }
        return Int(statement.columnInt64(at: 0))
    }
}

// MARK: - Schema DDL（对齐 docs/sync-specification.md §3）

private extension SyncDatabaseSchema {
    /// 六表 + 十索引 DDL，按依赖序排列：
    /// sync_items（被 3 表外键引用，须先建）→ sync_operations_wal → item_generations
    /// → sync_tombstones → cache_leases → sync_change_log → 九索引。
    /// 全部 `IF NOT EXISTS` 幂等；列名/类型/约束逐字对齐 sync-spec §3。
    static let syncSchemaStatements: [String] = [
        // 表 1: sync_items —— 15 列, PK(vault_id, object_id), 自引用 FK ON DELETE RESTRICT
        //   etag 列同列双语义（按 vault storageType 解释，DDL 不加 storage_type 列——解释上下文来自 vault 配置）：
        //     - webdav：服务端真 ETag（原样透传）
        //     - baidupan：D-01 合成 ETag "bp-<fs_id>-<size>-<server_mtime>"（带引号，Storage 边界合成，禁在 Sync 层重建/转冒号）
        //   ⚠ etag 内的 size 分量=密文 blob 尺寸，与 sync_items.size 列（明文尺寸）语义不同；
        //   落库时 etag 原样透传，禁止从 sync_items.size 重建 etag（AD-69①②，REQ001-C.2.1.3）。
        """
        CREATE TABLE IF NOT EXISTS sync_items (
            vault_id            TEXT NOT NULL,
            object_id           TEXT NOT NULL,
            parent_id           TEXT,
            name                TEXT NOT NULL,
            is_directory        INTEGER NOT NULL DEFAULT 0,
            size                INTEGER NOT NULL DEFAULT 0,
            etag                TEXT,
            remote_path         TEXT NOT NULL,
            local_modified_at   REAL NOT NULL,
            remote_modified_at  REAL,
            sync_status         TEXT NOT NULL,
            pin_policy          TEXT NOT NULL DEFAULT 'automatic',
            current_generation  TEXT,
            created_at          REAL NOT NULL,
            updated_at          REAL NOT NULL,
            PRIMARY KEY (vault_id, object_id),
            FOREIGN KEY (vault_id, parent_id) REFERENCES sync_items(vault_id, object_id) ON DELETE RESTRICT
        );
        """,
        // 表 2: sync_operations_wal —— 22 列, PK(operation_id), FK ON DELETE CASCADE → sync_items
        // v5 create_acceptance_id 仅在 journal-first create 上非 NULL；调度器据此把该行
        // 钉在「create 接受日志尚未退役」的闸门后（双轨激活完成前不得 ready/claim）。
        """
        CREATE TABLE IF NOT EXISTS sync_operations_wal (
            operation_id        TEXT PRIMARY KEY,
            vault_id            TEXT NOT NULL,
            object_id           TEXT NOT NULL,
            parent_id           TEXT,
            operation_type      TEXT NOT NULL,
            generation          TEXT NOT NULL,
            payload_id          TEXT,
            payload_size        INTEGER DEFAULT 0,
            payload_hash        TEXT,
            source_path         TEXT,
            target_path         TEXT NOT NULL,
            expected_base_etag  TEXT,
            dependency_ids      TEXT,
            phase               TEXT NOT NULL DEFAULT 'prepared',
            retry_count         INTEGER NOT NULL DEFAULT 0,
            next_retry_at       REAL,
            last_error_code     TEXT,
            last_error_message  TEXT,
            created_at          REAL NOT NULL,
            updated_at          REAL NOT NULL,
            source_stable_id    TEXT,
            create_acceptance_id TEXT,
            trace_id            TEXT,
            idempotency_key     TEXT,
            dead_letter_reason  TEXT,
            duration_ms         INTEGER,
            FOREIGN KEY (vault_id, object_id) REFERENCES sync_items(vault_id, object_id) ON DELETE CASCADE
        );
        """,
        // 表 3: item_generations —— 12 列, PK(generation_id), FK ON DELETE CASCADE → sync_items
        // v4 accepted_* 固定该代次上传时的显示名与明文 mtime；旧行保持 NULL。
        """
        CREATE TABLE IF NOT EXISTS item_generations (
            generation_id       TEXT PRIMARY KEY,
            vault_id            TEXT NOT NULL,
            object_id           TEXT NOT NULL,
            payload_path        TEXT NOT NULL,
            size                INTEGER NOT NULL,
            sha256              TEXT NOT NULL,
            is_dirty            INTEGER NOT NULL DEFAULT 1,
            committed_at        REAL NOT NULL,
            confirmed_at        REAL,
            etag_received       TEXT,
            accepted_name       TEXT,
            accepted_modified_at REAL,
            FOREIGN KEY (vault_id, object_id) REFERENCES sync_items(vault_id, object_id) ON DELETE CASCADE
        );
        """,
        // 表 4: sync_tombstones —— 10 列, PK(tombstone_id), 无 FK
        """
        CREATE TABLE IF NOT EXISTS sync_tombstones (
            tombstone_id        TEXT PRIMARY KEY,
            vault_id            TEXT NOT NULL,
            object_id           TEXT NOT NULL,
            last_known_name     TEXT NOT NULL,
            remote_path         TEXT NOT NULL,
            base_etag           TEXT,
            deleted_at          REAL NOT NULL,
            remote_confirmed    INTEGER NOT NULL DEFAULT 0,
            recovery_payload_id TEXT,
            retention_until     REAL NOT NULL
        );
        """,
        // 表 5: cache_leases —— 7 列, PK(lease_id), FK ON DELETE CASCADE → sync_items
        """
        CREATE TABLE IF NOT EXISTS cache_leases (
            lease_id            TEXT PRIMARY KEY,
            vault_id            TEXT NOT NULL,
            object_id           TEXT NOT NULL,
            holder_component    TEXT NOT NULL,
            lease_type          TEXT NOT NULL,
            acquired_at         REAL NOT NULL,
            expires_at          REAL NOT NULL,
            FOREIGN KEY (vault_id, object_id) REFERENCES sync_items(vault_id, object_id) ON DELETE CASCADE
        );
        """,
        // 表 6: sync_change_log —— 7 列, PK(revision AUTOINCREMENT), 无 FK。
        // old_parent_id='ROOT' 显式表示根容器；NULL 表示没有搬出投影。
        """
        CREATE TABLE IF NOT EXISTS sync_change_log (
            revision            INTEGER PRIMARY KEY AUTOINCREMENT,
            vault_id            TEXT NOT NULL,
            object_id           TEXT NOT NULL,
            change_type         TEXT NOT NULL,
            changed_at          REAL NOT NULL,
            old_parent_id       TEXT,
            event_id            TEXT
        );
        """,
        // 十索引（对齐 sync-spec §3，全部 IF NOT EXISTS 幂等）
        "CREATE INDEX IF NOT EXISTS idx_sync_items_parent ON sync_items(vault_id, parent_id);",
        "CREATE INDEX IF NOT EXISTS idx_sync_items_status ON sync_items(vault_id, sync_status);",
        "CREATE INDEX IF NOT EXISTS idx_sync_items_remotepath ON sync_items(vault_id, remote_path);",
        "CREATE INDEX IF NOT EXISTS idx_wal_queue ON sync_operations_wal(vault_id, phase, next_retry_at);",
        "CREATE INDEX IF NOT EXISTS idx_wal_object ON sync_operations_wal(vault_id, object_id);",
        "CREATE INDEX IF NOT EXISTS idx_generations_object ON item_generations(vault_id, object_id, is_dirty);",
        "CREATE INDEX IF NOT EXISTS idx_tombstones_vault ON sync_tombstones(vault_id, remote_confirmed, retention_until);",
        "CREATE INDEX IF NOT EXISTS idx_cache_leases_lookup ON cache_leases(vault_id, object_id, expires_at);",
        "CREATE INDEX IF NOT EXISTS idx_change_log_rev ON sync_change_log(vault_id, revision);",
    ]
}
