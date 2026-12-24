//
//  SyncDatabaseSchemaRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.1.2「sync_v2.db DDL 迁移确认」回归（schema v4）。
//  覆盖：六表存在 / 列数 15-22-12-10-7-7 / 六表列名序列逐序比对（防列互换漂移）/
//  十索引 / foreign_keys==1 / user_version==5 / 二次 ensure 幂等 / CASCADE 级联 /
//  RESTRICT 约束（断言 SQLITE_CONSTRAINT 而非 catch-all）/ sync_change_log AUTOINCREMENT 自动赋值冒烟；
//  v1/v2 历史库迁移到 v4 终态，以及真实 v3→v4 accepted_* 加法迁移、不回填与幂等。
//

import Foundation
import SQLite3
import CloudDrivePersistence

private struct RegressionFailure: Error, CustomStringConvertible {
    let description: String
}

/// sync_v2.db 六表 schema 回归入口（由 main.swift 两处注册块调用）。
public func runSyncDatabaseSchemaRegressionTests() throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw RegressionFailure(description: description) }
        checks += 1
    }

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-sync-schema-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let dbURL = root.appendingPathComponent("sync_v2.db")
    let connection = SQLiteConnection(dbPath: dbURL)
    defer { connection.close() }

    // 全新库上 ensure：建六表 + 十索引 + 设 user_version=5 + foreign_keys=ON
    try SyncDatabaseSchema.ensure(on: connection)
    let handle = try connection.getHandle()

    // ── T1：六表均存在（sqlite_master 查 6 个表名）──
    let expectedTables = ["sync_items", "sync_operations_wal", "item_generations",
                          "sync_tombstones", "cache_leases", "sync_change_log"]
    for table in expectedTables {
        try expect(try tableExists(handle, table), "六表应存在：\(table)")
    }

    // ── T2：六表列数与 spec 一致（15/26/12/10/7/7，v6 新增 4 列）──
    let expectedColumns: [(String, Int)] = [
        ("sync_items", 15), ("sync_operations_wal", 26), ("item_generations", 12),
        ("sync_tombstones", 10), ("cache_leases", 7), ("sync_change_log", 7),
    ]
    for (table, count) in expectedColumns {
        let actual = try columnCount(handle, table)
        try expect(actual == count, "\(table) 列数应为 \(count)，实得 \(actual)")
    }

    // ── T2b：六表列名序列与 spec §3 逐序一致（防列互换型漂移：仅数列数无法发现列名顺序错位）──
    let expectedColumnNames: [(table: String, names: [String])] = [
        ("sync_items",
         ["vault_id", "object_id", "parent_id", "name", "is_directory",
          "size", "etag", "remote_path", "local_modified_at", "remote_modified_at",
          "sync_status", "pin_policy", "current_generation", "created_at", "updated_at"]),
        ("sync_operations_wal",
         ["operation_id", "vault_id", "object_id", "parent_id", "operation_type",
          "generation", "payload_id", "payload_size", "payload_hash", "source_path",
          "target_path", "expected_base_etag", "dependency_ids", "phase", "retry_count",
          "next_retry_at", "last_error_code", "last_error_message", "created_at", "updated_at",
          "source_stable_id", "create_acceptance_id",
          "trace_id", "idempotency_key", "dead_letter_reason", "duration_ms"]),
        ("item_generations",
         ["generation_id", "vault_id", "object_id", "payload_path", "size",
          "sha256", "is_dirty", "committed_at", "confirmed_at", "etag_received",
          "accepted_name", "accepted_modified_at"]),
        ("sync_tombstones",
         ["tombstone_id", "vault_id", "object_id", "last_known_name", "remote_path",
          "base_etag", "deleted_at", "remote_confirmed", "recovery_payload_id", "retention_until"]),
        ("cache_leases",
         ["lease_id", "vault_id", "object_id", "holder_component", "lease_type",
          "acquired_at", "expires_at"]),
        ("sync_change_log",
         ["revision", "vault_id", "object_id", "change_type", "changed_at", "old_parent_id", "event_id"]),
    ]
    for (table, expected) in expectedColumnNames {
        let actual = try columnNames(handle, table)
        try expect(actual == expected, "\(table) 列名序列应为 \(expected)，实得 \(actual)")
    }

    // ── T3：索引均存在（含 v6 新增的两个部分/普通索引）──
    let expectedIndexes = [
        "idx_sync_items_parent", "idx_sync_items_status", "idx_sync_items_remotepath",
        "idx_wal_queue", "idx_wal_object", "idx_generations_object",
        "idx_tombstones_vault", "idx_cache_leases_lookup", "idx_change_log_rev", "idx_change_log_event_id",
        "idx_wal_idempotency_key", "idx_wal_trace_id", "idx_wal_stable_owner",
    ]
    for index in expectedIndexes {
        try expect(try indexExists(handle, index), "十索引应存在：\(index)")
    }

    // ── T4：PRAGMA foreign_keys == 1（ON 生效）──
    try expect(try pragmaInt(handle, "foreign_keys") == 1, "PRAGMA foreign_keys 应为 1（ON）")

    // ── T5：PRAGMA user_version == 6 ──
    try expect(try pragmaInt(handle, "user_version") == SyncDatabaseSchema.schemaVersion, "PRAGMA user_version 应为当前 schema")

    // ── T6：连续两次 ensure 幂等（第二次不抛错 + user_version 不降级）──
    try SyncDatabaseSchema.ensure(on: connection)
    try expect(try tableExists(handle, "sync_items"), "二次 ensure 后 sync_items 仍在")
    try expect(try pragmaInt(handle, "user_version") == SyncDatabaseSchema.schemaVersion, "二次 ensure 后 user_version 仍为当前 schema")

    // ── T7：外键 CASCADE 生效：删 sync_items 行 → item_generations 关联行级联消失 ──
    try connection.execute(sql: """
        INSERT INTO sync_items(vault_id, object_id, parent_id, name, is_directory, size,
                               remote_path, local_modified_at, sync_status, created_at, updated_at)
        VALUES ('v1', 'obj-cascade', NULL, 'cascade-file', 0, 0, '/c', 1000.0, 'synced', 1000.0, 1000.0);
        """)
    try connection.execute(sql: """
        INSERT INTO item_generations(generation_id, vault_id, object_id, payload_path, size,
                                     sha256, is_dirty, committed_at)
        VALUES ('gen-1', 'v1', 'obj-cascade', '/payloads/gen-1', 0, 'abc', 1, 1000.0);
        """)
    try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM item_generations WHERE object_id='obj-cascade';") == 1,
               "CASCADE 前 item_generations 应有 1 行")
    try connection.execute(sql: "DELETE FROM sync_items WHERE object_id='obj-cascade';")
    try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM item_generations WHERE object_id='obj-cascade';") == 0,
               "删 sync_items 行后 item_generations 关联行应级联消失（CASCADE）")

    // ── T8：外键 RESTRICT 生效：删有子的 sync_items 父行应抛约束错误 ──
    try connection.execute(sql: """
        INSERT INTO sync_items(vault_id, object_id, parent_id, name, is_directory, size,
                               remote_path, local_modified_at, sync_status, created_at, updated_at)
        VALUES ('v2', 'obj-parent', NULL, 'parent-dir', 1, 0, '/p', 1000.0, 'synced', 1000.0, 1000.0);
        """)
    try connection.execute(sql: """
        INSERT INTO sync_items(vault_id, object_id, parent_id, name, is_directory, size,
                               remote_path, local_modified_at, sync_status, created_at, updated_at)
        VALUES ('v2', 'obj-child', 'obj-parent', 'child', 0, 0, '/p/c', 1000.0, 'synced', 1000.0, 1000.0);
        """)
    var restrictThrew = false
    do {
        try connection.execute(sql: "DELETE FROM sync_items WHERE object_id='obj-parent';")
    } catch let DatabaseError.stepFailed(_, code, message) {
        // 评审 🟢1：catch-all 假阳性风险——旧实现捕住任何错误即判 RESTRICT 生效。
        // DatabaseError.stepFailed 暴露 code（Int32）与 message，SQLiteConnection.execute
        // 经 sqlite3_exec 抛出。外键 RESTRICT 违反返回 SQLITE_CONSTRAINT(19)；若未来开启
        // sqlite3_extended_result_codes 则为扩展码 SQLITE_CONSTRAINT_FOREIGNKEY = 19|(3<<8) = 787。
        // 该扩展码宏在 Swift SQLite3 interop 中因 #define 结构不支持不可直接引用，故按 C 原定义展开。
        // 类型已暴露 code，主路径按 code 断言；message 含 "constraint" 大小写不敏感匹配作防御兜底。
        let lower = message.lowercased()
        let constraintFkExtended = SQLITE_CONSTRAINT | (3 << 8)
        restrictThrew = code == SQLITE_CONSTRAINT
            || code == constraintFkExtended
            || lower.contains("constraint")
    }
    try expect(restrictThrew, "删有子的 sync_items 父行应抛 SQLITE_CONSTRAINT 约束错误（RESTRICT）")
    // 清理：先删子（无引用）再删父（RESTRICT 已阻止父删除）
    try connection.execute(sql: "DELETE FROM sync_items WHERE object_id='obj-child';")
    try connection.execute(sql: "DELETE FROM sync_items WHERE object_id='obj-parent';")

    // ── T9：sync_change_log revision AUTOINCREMENT 自动赋值冒烟 ──
    // 不指定 revision 插入一行，查 revision 应被 SQLite AUTOINCREMENT 自动赋值且 > 0。
    // 防御「revision 列定义被误改为 INTEGER PRIMARY KEY（无 AUTOINCREMENT）」型漂移。
    try connection.execute(sql: """
        INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at)
        VALUES ('v3', 'obj-changelog', 'added', 1234.0);
        """)
    let autoRev = try scalarInt64(handle,
        "SELECT revision FROM sync_change_log WHERE object_id='obj-changelog';")
    try expect(autoRev > 0, "sync_change_log revision 应被 AUTOINCREMENT 自动赋值且 > 0，实得 \(autoRev)")

    // ── T9b：event_id 复合部分唯一索引；历史/普通事件的多个 NULL 合法 ──
    try connection.execute(sql: """
        INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at, event_id)
        VALUES ('event-v1', 'obj-event', 'updated', 1235.0, 'completion:event');
        """)
    var duplicateEventThrew = false
    do {
        try connection.execute(sql: """
            INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at, event_id)
            VALUES ('event-v1', 'obj-other', 'updated', 1236.0, 'completion:event');
            """)
    } catch { duplicateEventThrew = true }
    try expect(duplicateEventThrew, "同 vault 重复 event_id 必须被唯一索引拒绝")
    try connection.execute(sql: """
        INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at, event_id)
        VALUES ('event-v2', 'obj-event', 'updated', 1237.0, 'completion:event');
        """)
    try connection.execute(sql: """
        INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at, event_id)
        VALUES ('event-v1', 'obj-null-a', 'updated', 1238.0, NULL),
               ('event-v1', 'obj-null-b', 'updated', 1239.0, NULL);
        """)
    try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_change_log WHERE vault_id='event-v1' AND event_id IS NULL;") == 2,
               "部分唯一索引必须允许普通/历史事件的多个 NULL event_id")

    // ── T9c：真实 v2→v4 连续加法迁移保留 revision，v3 新列不回填历史 ──
    let v2URL = root.appendingPathComponent("sync_v2_v2.db")
    let v2 = SQLiteConnection(dbPath: v2URL)
    defer { v2.close() }
    try SyncDatabaseSchema.ensure(on: v2)
    let v2Handle = try v2.getHandle()
    try v2.execute(sql: "DROP INDEX idx_change_log_event_id;")
    try v2.execute(sql: "ALTER TABLE sync_change_log DROP COLUMN event_id;")
    try v2.execute(sql: "ALTER TABLE sync_change_log DROP COLUMN old_parent_id;")
    try v2.execute(sql: "ALTER TABLE sync_operations_wal DROP COLUMN create_acceptance_id;")
    try v2.execute(sql: "PRAGMA user_version = 2;")
    try v2.execute(sql: """
        INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at)
        VALUES ('legacy-v2', 'legacy-object', 'updated', 1234.0);
        """)
    let v2Revision = try scalarInt64(v2Handle,
        "SELECT revision FROM sync_change_log WHERE vault_id='legacy-v2' AND object_id='legacy-object';")
    try SyncDatabaseSchema.ensure(on: v2)
    let migratedEvent = try SQLiteStatement(db: v2Handle, sql: """
        SELECT revision, old_parent_id, event_id FROM sync_change_log
        WHERE vault_id='legacy-v2' AND object_id='legacy-object';
        """)
    try expect(migratedEvent.step() == SQLITE_ROW
               && migratedEvent.columnInt64(at: 0) == v2Revision
               && migratedEvent.columnOptionalText(at: 1) == nil
               && migratedEvent.columnOptionalText(at: 2) == nil
               && columnCount(v2Handle, "sync_change_log") == 7
               && columnCount(v2Handle, "item_generations") == 12
               && columnCount(v2Handle, "sync_operations_wal") == 26
               && pragmaInt(v2Handle, "user_version") == SyncDatabaseSchema.schemaVersion,
               "v2→v5 必须保留 revision，追加 v3/v4/v5 nullable 列且不回填历史，并到达 v5 终态")

    // ── T9d：真实 v3→v4 加法迁移；旧 generation 全字段保留，accepted_* 不回填且迁移幂等 ──
    let v3URL = root.appendingPathComponent("sync_v2_v3.db")
    let v3 = SQLiteConnection(dbPath: v3URL)
    defer { v3.close() }
    try SyncDatabaseSchema.ensure(on: v3)
    let v3Handle = try v3.getHandle()
    try v3.execute(sql: "ALTER TABLE item_generations DROP COLUMN accepted_modified_at;")
    try v3.execute(sql: "ALTER TABLE item_generations DROP COLUMN accepted_name;")
    try v3.execute(sql: "ALTER TABLE sync_operations_wal DROP COLUMN create_acceptance_id;")
    try v3.execute(sql: "PRAGMA user_version = 3;")
    try v3.execute(sql: """
        INSERT INTO sync_items(vault_id, object_id, parent_id, name, is_directory, size,
                               remote_path, local_modified_at, sync_status, created_at, updated_at)
        VALUES ('legacy-v3', 'legacy-generation-object', NULL, 'must-not-backfill.txt', 0, 3,
                '/legacy.txt', 1111.0, 'localCommitted', 1000.0, 1000.0);
        """)
    try v3.execute(sql: """
        INSERT INTO item_generations(generation_id, vault_id, object_id, payload_path, size,
                                     sha256, is_dirty, committed_at, confirmed_at, etag_received)
        VALUES ('legacy-v3-gen', 'legacy-v3', 'legacy-generation-object', '/payloads/legacy-v3-gen',
                3, 'legacy-sha', 1, 1000.0, 2000.0, 'legacy-etag');
        """)
    try expect(try columnCount(v3Handle, "item_generations") == 10
               && pragmaInt(v3Handle, "user_version") == 3
               && scalarInt64(v3Handle, "SELECT COUNT(*) FROM item_generations WHERE generation_id='legacy-v3-gen';") == 1,
               "迁移夹具必须为真实 10 列 / user_version=3，且含旧 generation 行")
    try SyncDatabaseSchema.ensure(on: v3)
    let migratedGeneration = try SQLiteStatement(db: v3Handle, sql: """
        SELECT payload_path, size, sha256, is_dirty, committed_at, confirmed_at, etag_received,
               accepted_name, accepted_modified_at
        FROM item_generations WHERE generation_id='legacy-v3-gen';
        """)
    try expect(migratedGeneration.step() == SQLITE_ROW
               && migratedGeneration.columnText(at: 0) == "/payloads/legacy-v3-gen"
               && migratedGeneration.columnInt64(at: 1) == 3
               && migratedGeneration.columnText(at: 2) == "legacy-sha"
               && migratedGeneration.columnInt64(at: 3) == 1
               && migratedGeneration.columnDouble(at: 4) == 1000.0
               && migratedGeneration.columnOptionalDouble(at: 5) == 2000.0
               && migratedGeneration.columnText(at: 6) == "legacy-etag",
               "v3→v4 必须完整保留旧 generation 行及既有字段")
    try expect(migratedGeneration.columnOptionalText(at: 7) == nil
               && migratedGeneration.columnOptionalDouble(at: 8) == nil
               && columnCount(v3Handle, "item_generations") == 12
               && Array(columnNames(v3Handle, "item_generations").suffix(2)) == ["accepted_name", "accepted_modified_at"]
               && columnCount(v3Handle, "sync_operations_wal") == 26
               && pragmaInt(v3Handle, "user_version") == SyncDatabaseSchema.schemaVersion,
               "v3→v5 仅追加 accepted_*/create_acceptance_id，旧行保持 NULL 且不从 sync_items 回填")
    try SyncDatabaseSchema.ensure(on: v3)
    let idempotentGeneration = try SQLiteStatement(db: v3Handle,
        sql: "SELECT accepted_name, accepted_modified_at FROM item_generations WHERE generation_id='legacy-v3-gen';")
    try expect(idempotentGeneration.step() == SQLITE_ROW
               && idempotentGeneration.columnOptionalText(at: 0) == nil
               && idempotentGeneration.columnOptionalDouble(at: 1) == nil
               && columnCount(v3Handle, "item_generations") == 12
               && scalarInt64(v3Handle, "SELECT COUNT(*) FROM item_generations WHERE generation_id='legacy-v3-gen';") == 1
               && pragmaInt(v3Handle, "user_version") == SyncDatabaseSchema.schemaVersion,
               "v3→v6 后重复 ensure 不得重复加列、丢行或回填 accepted_*/create_acceptance_id")

    // ── T10：真实 v1→v4 连续列迁移；v2 身份列保持 NULL，绝不按当前 object_id 回填 ──
    let legacyURL = root.appendingPathComponent("sync_v2_v1.db")
    let legacy = SQLiteConnection(dbPath: legacyURL)
    defer { legacy.close() }
    try SyncDatabaseSchema.ensure(on: legacy)
    let legacyHandle = try legacy.getHandle()
    try legacy.execute(sql: "DROP INDEX IF EXISTS idx_wal_idempotency_key;")
    try legacy.execute(sql: "DROP INDEX IF EXISTS idx_wal_trace_id;")
    try legacy.execute(sql: "ALTER TABLE sync_operations_wal DROP COLUMN duration_ms;")
    try legacy.execute(sql: "ALTER TABLE sync_operations_wal DROP COLUMN dead_letter_reason;")
    try legacy.execute(sql: "ALTER TABLE sync_operations_wal DROP COLUMN idempotency_key;")
    try legacy.execute(sql: "ALTER TABLE sync_operations_wal DROP COLUMN trace_id;")
    try legacy.execute(sql: "ALTER TABLE sync_operations_wal DROP COLUMN create_acceptance_id;")
    // This fixture explicitly reconstructs an on-disk v1 schema, including
    // absence of later v7 triggers that reference the nullable v2 identity.
    try legacy.execute(sql: "DROP TRIGGER IF EXISTS sync_namespace_acceptance_insert_v7;")
    try legacy.execute(sql: "DROP TRIGGER IF EXISTS sync_namespace_acceptance_phase_v7;")
    try legacy.execute(sql: "DROP TABLE IF EXISTS sync_namespace_acceptance_dependencies;")
    try legacy.execute(sql: "DROP TABLE IF EXISTS sync_namespace_acceptances;")
    try legacy.execute(sql: "DROP INDEX IF EXISTS idx_wal_stable_owner;")
    try legacy.execute(sql: "ALTER TABLE sync_operations_wal DROP COLUMN source_stable_id;")
    try legacy.execute(sql: "PRAGMA user_version = 1;")
    try legacy.execute(sql: """
        INSERT INTO sync_items(vault_id, object_id, parent_id, name, is_directory, size,
                               remote_path, local_modified_at, sync_status, created_at, updated_at)
        VALUES ('legacy-v1', 'reused-key', NULL, 'old.txt', 0, 3, '/old.txt', 1000.0,
                'localCommitted', 1000.0, 1000.0);
        """)
    try legacy.execute(sql: """
        INSERT INTO sync_operations_wal(operation_id, vault_id, object_id, parent_id, operation_type,
                                        generation, payload_id, payload_size, payload_hash, source_path,
                                        target_path, expected_base_etag, dependency_ids, phase, retry_count,
                                        next_retry_at, last_error_code, last_error_message, created_at, updated_at)
        VALUES ('legacy-op', 'legacy-v1', 'reused-key', NULL, 'createFile', 'legacy-gen',
                NULL, 3, NULL, NULL, '/old.txt', NULL, NULL, 'committed', 0,
                NULL, NULL, NULL, 1000.0, 1000.0);
        """)
    try expect(try columnCount(legacyHandle, "sync_operations_wal") == 20
               && pragmaInt(legacyHandle, "user_version") == 1,
               "迁移夹具必须为真实 20 列 / user_version=1 的 v1 数据库")
    try SyncDatabaseSchema.ensure(on: legacy)
    try expect(try columnNames(legacyHandle, "sync_operations_wal").contains("create_acceptance_id")
               && columnNames(legacyHandle, "sync_operations_wal").contains("trace_id")
               && columnNames(legacyHandle, "sync_operations_wal").contains("idempotency_key")
               && columnCount(legacyHandle, "item_generations") == 12
               && pragmaInt(legacyHandle, "user_version") == SyncDatabaseSchema.schemaVersion,
               "v1→v6 必须追加 nullable source_stable_id/accepted_*/create_acceptance_id/v6 并升级到 v6 终态")
    try expect(try indexExists(legacyHandle, "idx_wal_stable_owner"), "Migrated v1 must restore indexed stable ownership without backfilling it")
    let oldIdentity = try SQLiteStatement(db: legacyHandle,
        sql: "SELECT source_stable_id FROM sync_operations_wal WHERE operation_id='legacy-op';")
    try expect(oldIdentity.step() == SQLITE_ROW && oldIdentity.columnOptionalText(at: 0) == nil,
               "v1 既有 WAL 行的 source_stable_id 必须保持 NULL（不按来源键猜测回填）")
    try SyncDatabaseSchema.ensure(on: legacy)
    try expect(try columnCount(legacyHandle, "sync_operations_wal") == 26
               && scalarInt64(legacyHandle, "SELECT COUNT(*) FROM sync_operations_wal WHERE operation_id='legacy-op';") == 1,
               "迁移后重复 ensure 不得重复加列或丢失旧操作")

    // ── T11：真实 v4→v5 加法迁移；旧行 create_acceptance_id 保持 NULL，二次 ensure 幂等 ──
    let v4URL = root.appendingPathComponent("sync_v2_v4.db")
    let v4 = SQLiteConnection(dbPath: v4URL)
    defer { v4.close() }
    try SyncDatabaseSchema.ensure(on: v4)
    let v4Handle = try v4.getHandle()
    try v4.execute(sql: "DROP INDEX IF EXISTS idx_wal_idempotency_key;")
    try v4.execute(sql: "DROP INDEX IF EXISTS idx_wal_trace_id;")
    try v4.execute(sql: "ALTER TABLE sync_operations_wal DROP COLUMN duration_ms;")
    try v4.execute(sql: "ALTER TABLE sync_operations_wal DROP COLUMN dead_letter_reason;")
    try v4.execute(sql: "ALTER TABLE sync_operations_wal DROP COLUMN idempotency_key;")
    try v4.execute(sql: "ALTER TABLE sync_operations_wal DROP COLUMN trace_id;")
    try v4.execute(sql: "ALTER TABLE sync_operations_wal DROP COLUMN create_acceptance_id;")
    try v4.execute(sql: "PRAGMA user_version = 4;")
    try v4.execute(sql: """
        INSERT INTO sync_items(vault_id, object_id, parent_id, name, is_directory, size,
                               remote_path, local_modified_at, sync_status, created_at, updated_at)
        VALUES ('legacy-v4', 'legacy-v4-object', NULL, 'v4.txt', 0, 1, '/v4.txt', 1000.0,
                'localCommitted', 1000.0, 1000.0);
        """)
    try v4.execute(sql: """
        INSERT INTO sync_operations_wal(operation_id, vault_id, object_id, parent_id, operation_type,
                                        generation, payload_id, payload_size, payload_hash, source_path,
                                        target_path, expected_base_etag, dependency_ids, phase, retry_count,
                                        next_retry_at, last_error_code, last_error_message, created_at, updated_at,
                                        source_stable_id)
        VALUES ('legacy-v4-op', 'legacy-v4', 'legacy-v4-object', NULL, 'createFile', 'legacy-v4-gen',
                NULL, 1, NULL, NULL, '/v4.txt', NULL, NULL, 'committed', 0,
                NULL, NULL, NULL, 1000.0, 1000.0, 'legacy-v4-stable');
        """)
    try expect(try columnCount(v4Handle, "sync_operations_wal") == 21
               && pragmaInt(v4Handle, "user_version") == 4,
               "迁移夹具必须为真实 21 列 / user_version=4 的 v4 数据库")
    try SyncDatabaseSchema.ensure(on: v4)
    try expect(try columnCount(v4Handle, "sync_operations_wal") == 26
               && pragmaInt(v4Handle, "user_version") == SyncDatabaseSchema.schemaVersion,
               "v4→v6 仅追加 create_acceptance_id 与 v6 列并升级到 v6 终态")
    let v4Gate = try SQLiteStatement(db: v4Handle,
        sql: "SELECT create_acceptance_id, source_stable_id FROM sync_operations_wal WHERE operation_id='legacy-v4-op';")
    try expect(v4Gate.step() == SQLITE_ROW
               && v4Gate.columnOptionalText(at: 0) == nil
               && v4Gate.columnOptionalText(at: 1) == "legacy-v4-stable",
               "v4 既有 WAL 行的 create_acceptance_id 必须保持 NULL，其他列不变")
    try SyncDatabaseSchema.ensure(on: v4)
    try expect(try columnCount(v4Handle, "sync_operations_wal") == 26
               && pragmaInt(v4Handle, "user_version") == SyncDatabaseSchema.schemaVersion
               && scalarInt64(v4Handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE operation_id='legacy-v4-op';") == 1,
               "v4→v6 后重复 ensure 不得重复加列或丢行")

    print("✅ Sync database schema v6 regressions: \(checks) checks passed")
}

// MARK: - SQLite 查询辅助

private func tableExists(_ handle: OpaquePointer, _ name: String) throws -> Bool {
    let stmt = try SQLiteStatement(db: handle,
                sql: "SELECT name FROM sqlite_master WHERE type='table' AND name=?;")
    stmt.bindText(name, at: 1)
    return stmt.step() == SQLITE_ROW
}

private func indexExists(_ handle: OpaquePointer, _ name: String) throws -> Bool {
    let stmt = try SQLiteStatement(db: handle,
                sql: "SELECT name FROM sqlite_master WHERE type='index' AND name=?;")
    stmt.bindText(name, at: 1)
    return stmt.step() == SQLITE_ROW
}

private func columnCount(_ handle: OpaquePointer, _ table: String) throws -> Int {
    // PRAGMA table_info 不支持参数绑定，表名为受控常量，安全插值。
    let stmt = try SQLiteStatement(db: handle, sql: "PRAGMA table_info(\(table));")
    var count = 0
    while stmt.step() == SQLITE_ROW { count += 1 }
    return count
}

private func columnNames(_ handle: OpaquePointer, _ table: String) throws -> [String] {
    // PRAGMA table_info 返回列：cid|name|type|notnull|dflt_value|pk。
    // 取第 2 列(name, 0-based index 1) 按行序收集，用于逐序比对 spec §3 列名序列。
    // 表名为受控常量，安全插值。
    let stmt = try SQLiteStatement(db: handle, sql: "PRAGMA table_info(\(table));")
    var names: [String] = []
    while stmt.step() == SQLITE_ROW {
        names.append(stmt.columnText(at: 1))
    }
    return names
}

private func pragmaInt(_ handle: OpaquePointer, _ name: String) throws -> Int {
    // name 为受控常量（foreign_keys / user_version），安全插值。
    let stmt = try SQLiteStatement(db: handle, sql: "PRAGMA \(name);")
    guard stmt.step() == SQLITE_ROW else { return 0 }
    return Int(stmt.columnInt64(at: 0))
}

private func scalarInt64(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return 0 }
    return stmt.columnInt64(at: 0)
}
