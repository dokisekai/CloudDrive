import Foundation
import SQLite3
import CloudDriveSupport

private let SQLITE_TRANSIENT_AUDIT = unsafeBitCast(-1, to: sqlite3_destructor_type.self)

/// 跨进程共享的结构化审计事件表（`sync_audit_events`，位于 Group Container SQLite WAL 库）。
///
/// 职责：
/// - 统一记录访达扩展（`.appex`）与主应用的所有文件操作、云端拉取、缓存命中与错误详情；
/// - 支持按 `trace_id` 关联整条操作链路、按 `event_id` 游标无损清空/恢复界面视图；
/// - 自动裁剪保留最近 `maxRetainedRows` 条记录，避免数据库无限增长。
public final class AuditEventStore {
    public static let shared = AuditEventStore()
    private static let isoFormatter = ISO8601DateFormatter()

    private let maxRetainedRows: Int64 = 10_000
    private let lock = NSLock()
    private var db: OpaquePointer?
    private var nextOpenAttempt = Date.distantPast
    private let dbURL: URL
    private var writeCounter: Int = 0
    private let writeQueue = DispatchQueue(label: "net.aabg.CloudDrive.auditEventStore.write", qos: .utility)

    public init(databaseURL: URL? = nil) {
        self.dbURL = databaseURL ?? CloudDrivePaths.sharedDirectory.appendingPathComponent("audit_events.db")
        openAndMigrate()
    }

    deinit {
        lock.withLock {
            if let db {
                sqlite3_close(db)
            }
            self.db = nil
        }
    }

    /// 将当前存储安装为 `OperationAuditLog.eventSink`（幂等，可在主 App 与 `.appex` 启动时各调用一次）。
    public func installAsDefaultSink() {
        OperationAuditLog.eventSink = { [weak self] entry in
            self?.recordAsync(entry)
        }
    }

    private func openAndMigrate() {
        lock.withLock { _ = databaseLocked() }
    }

    /// A shared WAL database can be temporarily busy during app/extension startup.
    /// Never rename a database (or detach its WAL) while another process may have it open.
    /// Failed opens/migrations are retried in place; a genuinely damaged file is preserved
    /// for explicit offline recovery instead of silently erasing history.
    private func databaseLocked() -> OpaquePointer? {
        if let db { return db }
        guard Date() >= nextOpenAttempt else { return nil }
        let dir = dbURL.deletingLastPathComponent()
        CloudDrivePaths.secureDirectory(at: dir)
        var handle: OpaquePointer?
        let result = sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE | SQLITE_OPEN_FULLMUTEX, nil)
        guard result == SQLITE_OK, let opened = handle else {
            if let handle { sqlite3_close(handle) }
            nextOpenAttempt = Date().addingTimeInterval(2)
            NSLog("⚠️ [AuditEventStore] SQLite open unavailable (code %d); preserving history", result)
            return nil
        }
        // Short wait at startup, before any schema access. Subsequent queries use normal timeout.
        sqlite3_busy_timeout(opened, 500)
        guard configureAndCreateSchemaLocked(opened) else {
            let code = sqlite3_errcode(opened)
            sqlite3_close(opened)
            nextOpenAttempt = Date().addingTimeInterval(2)
            NSLog("⚠️ [AuditEventStore] SQLite migration unavailable (code %d); preserving history", code)
            return nil
        }
        sqlite3_busy_timeout(opened, 5_000)
        db = opened
        return opened
    }

    private func configureAndCreateSchemaLocked(_ handle: OpaquePointer) -> Bool {
            guard sqlite3_exec(handle, "PRAGMA journal_mode=WAL;", nil, nil, nil) == SQLITE_OK,
                  sqlite3_exec(handle, "PRAGMA synchronous=NORMAL;", nil, nil, nil) == SQLITE_OK,
                  sqlite3_exec(handle, "PRAGMA wal_autocheckpoint=500;", nil, nil, nil) == SQLITE_OK else { return false }

            let schema = """
            CREATE TABLE IF NOT EXISTS sync_audit_events (
                event_id       INTEGER PRIMARY KEY AUTOINCREMENT,
                trace_id       TEXT NOT NULL,
                vault_id       TEXT,
                level          TEXT NOT NULL,
                source         TEXT NOT NULL,
                op             TEXT NOT NULL,
                file_name      TEXT NOT NULL,
                local_path     TEXT NOT NULL,
                remote_path    TEXT NOT NULL,
                crypto_state   TEXT NOT NULL,
                cache_state    TEXT NOT NULL,
                result         TEXT NOT NULL,
                size_bytes     INTEGER,
                http_status    INTEGER,
                duration_ms    INTEGER,
                detail         TEXT NOT NULL,
                raw_line       TEXT NOT NULL,
                created_at     REAL NOT NULL
            );
            CREATE INDEX IF NOT EXISTS idx_audit_created ON sync_audit_events(created_at DESC);
            CREATE INDEX IF NOT EXISTS idx_audit_trace ON sync_audit_events(trace_id);
            CREATE INDEX IF NOT EXISTS idx_audit_op ON sync_audit_events(op);
            """
            guard sqlite3_exec(handle, schema, nil, nil, nil) == SQLITE_OK else { return false }
            // 向后兼容迁移：为既有 audit_events.db 幂等追加 vault_id 列与索引
            if !hasColumnLocked("vault_id", table: "sync_audit_events", on: handle) {
                let migration = sqlite3_exec(handle, "ALTER TABLE sync_audit_events ADD COLUMN vault_id TEXT;", nil, nil, nil)
                // Another process may have completed the same idempotent migration.
                guard migration == SQLITE_OK || hasColumnLocked("vault_id", table: "sync_audit_events", on: handle) else { return false }
            }
            return sqlite3_exec(handle, "CREATE INDEX IF NOT EXISTS idx_audit_vault ON sync_audit_events(vault_id, event_id DESC);", nil, nil, nil) == SQLITE_OK
    }

    private func hasColumnLocked(_ column: String, table: String, on handle: OpaquePointer) -> Bool {
        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "PRAGMA table_info(\(table));", -1, &stmt, nil) == SQLITE_OK,
              let stmt else { return false }
        defer { sqlite3_finalize(stmt) }
        while sqlite3_step(stmt) == SQLITE_ROW {
            if let cStr = sqlite3_column_text(stmt, 1), String(cString: cStr) == column {
                return true
            }
        }
        return false
    }

    public func recordAsync(_ entry: OperationAuditEntry) {
        writeQueue.async { [weak self] in
            self?.recordSync(entry)
        }
    }

    public func recordSync(_ entry: OperationAuditEntry) {
        lock.withLock {
            guard let db = databaseLocked() else { return }
            let sql = """
            INSERT INTO sync_audit_events (
                trace_id, vault_id, level, source, op, file_name, local_path, remote_path,
                crypto_state, cache_state, result, size_bytes, http_status, duration_ms,
                detail, raw_line, created_at
            ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
            """
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else { return }
            defer { sqlite3_finalize(stmt) }

            bindText(stmt, 1, entry.traceId)
            if let vid = entry.vaultId, !vid.isEmpty {
                bindText(stmt, 2, vid)
            } else {
                sqlite3_bind_null(stmt, 2)
            }
            bindText(stmt, 3, entry.level)
            bindText(stmt, 4, entry.source)
            bindText(stmt, 5, entry.op)
            bindText(stmt, 6, entry.file)
            bindText(stmt, 7, entry.path)
            bindText(stmt, 8, entry.remote)
            bindText(stmt, 9, entry.crypto)
            bindText(stmt, 10, entry.cache)
            bindText(stmt, 11, entry.result)
            if let size = entry.sizeBytes {
                sqlite3_bind_int64(stmt, 12, size)
            } else {
                sqlite3_bind_null(stmt, 12)
            }
            if let status = entry.httpStatus {
                sqlite3_bind_int64(stmt, 13, Int64(status))
            } else {
                sqlite3_bind_null(stmt, 13)
            }
            if let dur = entry.durationMs {
                sqlite3_bind_int64(stmt, 14, Int64(dur))
            } else {
                sqlite3_bind_null(stmt, 14)
            }
            bindText(stmt, 15, entry.detail)
            bindText(stmt, 16, entry.rawLine)
            sqlite3_bind_double(stmt, 17, Date().timeIntervalSince1970)

            sqlite3_step(stmt)

            writeCounter += 1
            if writeCounter >= 200 {
                writeCounter = 0
                pruneLocked(db)
                sqlite3_exec(db, "PRAGMA wal_checkpoint(PASSIVE);", nil, nil, nil)
            }
        }
        // 跨进程通知主 App 增量刷新（无 payload、沙盒安全）
        DarwinEventNotifier.post(DarwinEventNotifier.auditEventName)
    }

    public func latestEventId() -> Int64 {
        lock.withLock {
            guard let db = databaseLocked() else { return 0 }
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(event_id), 0) FROM sync_audit_events;", -1, &stmt, nil) == SQLITE_OK,
                  let stmt else { return 0 }
            defer { sqlite3_finalize(stmt) }
            return sqlite3_step(stmt) == SQLITE_ROW ? sqlite3_column_int64(stmt, 0) : 0
        }
    }

    public func fetchRecent(afterEventId: Int64 = 0, traceId: String? = nil, vaultId: String? = nil, query: String? = nil, limit: Int = 250, completedTransfersOnly: Bool = false, failedFinderReadsOnly: Bool = false, scope: AuditHistoryScope = .all) -> [OperationAuditEntry] {
        fetchPage(afterEventId: afterEventId, traceId: traceId, vaultId: vaultId, query: query, pageSize: limit, completedTransfersOnly: completedTransfersOnly, failedFinderReadsOnly: failedFinderReadsOnly, scope: scope).entries
    }

    /// Filter, count and fetch one bounded page from the same database snapshot.
    public struct Page: Sendable {
        public let entries: [OperationAuditEntry]
        public let total: Int
        public let index: Int
        public let anchor: Int64
        public let isAvailable: Bool
    }

    public enum SourceFilter: Sendable { case all, finder, app, remoteOrCache }

    public func fetchPage(afterEventId: Int64 = 0, traceId: String? = nil, vaultId: String? = nil,
                          query: String? = nil, page: Int = 0, pageSize: Int = 50, anchor: Int64? = nil,
                          completedTransfersOnly: Bool = false, failedFinderReadsOnly: Bool = false,
                          scope: AuditHistoryScope = .all, source: SourceFilter = .all, mutationsOnly: Bool = false) -> Page {
        lock.withLock {
            guard let db = databaseLocked(), sqlite3_exec(db, "BEGIN DEFERRED TRANSACTION;", nil, nil, nil) == SQLITE_OK else {
                return Page(entries: [], total: 0, index: 0, anchor: 0, isAvailable: false)
            }
            // The extension can write concurrently; SQLite's read transaction keeps count and rows consistent.
            defer { sqlite3_exec(db, "COMMIT;", nil, nil, nil) }
            let hasTrace = (traceId?.isEmpty == false && traceId != "-")
            let hasVault = (vaultId?.isEmpty == false)
            let trimmedQuery = query?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let hasQuery = !trimmedQuery.isEmpty

            var clauses: [String] = []
            if hasTrace {
                clauses.append("trace_id = ?")
            } else {
                clauses.append("event_id > ?")
            }
            if hasVault {
                clauses.append("vault_id = ?")
            }
            switch source {
            case .all: break
            case .finder: clauses.append("source = '访达'")
            case .app: clauses.append("source = '应用'")
            case .remoteOrCache: clauses.append("(source IN ('云端', '缓存') OR cache_state IN ('HIT', 'MISS', 'FALLBACK'))")
            }
            if mutationsOnly { clauses.append("op IN ('DELETE', 'MOVE', 'MKDIR')") }
            var maxStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COALESCE(MAX(event_id), 0) FROM sync_audit_events;", -1, &maxStmt, nil) == SQLITE_OK,
                  let maxStmt else { return Page(entries: [], total: 0, index: 0, anchor: 0, isAvailable: false) }
            guard sqlite3_step(maxStmt) == SQLITE_ROW else {
                sqlite3_finalize(maxStmt)
                return Page(entries: [], total: 0, index: 0, anchor: 0, isAvailable: false)
            }
            let currentAnchor = sqlite3_column_int64(maxStmt, 0)
            sqlite3_finalize(maxStmt)
            let ceiling = anchor ?? currentAnchor
            clauses.append("event_id <= ?")
            // Classify before LIMIT so routine cache reads cannot hide transfers.
            let detail = "(' ' || COALESCE(detail, '') || ' ')"
            let networkRead = "(op = 'DOWNLOAD' AND result = 'OK' AND \(detail) NOT LIKE '% mode=preview %' AND (COALESCE(cache_state, '') = 'MISS' OR \(detail) LIKE '% mode=export %'))"
            let attention = "(result LIKE 'FAIL%' OR result LIKE 'CONFLICT%')"
            let upload = "(op = 'UPLOAD' AND result IN ('OK', 'QUEUED'))"
            let important = "(\(attention) OR \(upload) OR \(networkRead))"
            if completedTransfersOnly {
                clauses.append("(result = 'OK' AND (op = 'UPLOAD' OR (\(networkRead) AND \(detail) NOT LIKE '% mode=partial %')))")
            }
            switch scope {
            case .all: break
            case .important: clauses.append(important)
            case .uploads: clauses.append("(op = 'UPLOAD' AND (\(attention) OR \(upload)))")
            case .downloads: clauses.append("(op = 'DOWNLOAD' AND (\(attention) OR \(networkRead)))")
            case .errors: clauses.append(attention)
            case .diagnostics: clauses.append("NOT \(important)")
            }
            if failedFinderReadsOnly {
                clauses.append("op = 'DOWNLOAD' AND result = 'FAIL' AND COALESCE(detail, '') LIKE 'source=appex mode=%'")
            }
            if hasQuery {
                clauses.append("(file_name LIKE ? ESCAPE '^' OR local_path LIKE ? ESCAPE '^' OR remote_path LIKE ? ESCAPE '^' OR detail LIKE ? ESCAPE '^' OR trace_id LIKE ? ESCAPE '^' OR op LIKE ? ESCAPE '^' OR crypto_state LIKE ? ESCAPE '^')")
            }

            let whereSQL = clauses.joined(separator: " AND ")
            let sql = """
            SELECT event_id, trace_id, vault_id, level, source, op, file_name, local_path, remote_path,
                   crypto_state, cache_state, result, size_bytes, http_status, duration_ms,
                   detail, raw_line, created_at
            FROM sync_audit_events
            WHERE \(whereSQL)
            ORDER BY event_id DESC
            LIMIT ? OFFSET ?;
            """

            func bindFilters(_ stmt: OpaquePointer) -> Int32 {
                var bindIdx: Int32 = 1
                if hasTrace, let traceId {
                    bindText(stmt, bindIdx, traceId)
                } else {
                    sqlite3_bind_int64(stmt, bindIdx, afterEventId)
                }
                bindIdx += 1
                if hasVault, let vaultId {
                    bindText(stmt, bindIdx, vaultId)
                    bindIdx += 1
                }
                sqlite3_bind_int64(stmt, bindIdx, ceiling)
                bindIdx += 1
                if hasQuery {
                    let escaped = trimmedQuery.replacingOccurrences(of: "^", with: "^^").replacingOccurrences(of: "%", with: "^%").replacingOccurrences(of: "_", with: "^_")
                    let pattern = "%\(escaped)%"
                    for _ in 0..<7 { bindText(stmt, bindIdx, pattern); bindIdx += 1 }
                }
                return bindIdx
            }
            var countStmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, "SELECT COUNT(*) FROM sync_audit_events WHERE \(whereSQL);", -1, &countStmt, nil) == SQLITE_OK,
                  let countStmt else { return Page(entries: [], total: 0, index: 0, anchor: ceiling, isAvailable: false) }
            _ = bindFilters(countStmt)
            guard sqlite3_step(countStmt) == SQLITE_ROW else {
                sqlite3_finalize(countStmt)
                return Page(entries: [], total: 0, index: 0, anchor: ceiling, isAvailable: false)
            }
            let total = Int(sqlite3_column_int64(countStmt, 0))
            sqlite3_finalize(countStmt)
            let size = max(1, min(pageSize, 1_000))
            let index = max(0, min(page, max(0, (total - 1) / size)))
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                return Page(entries: [], total: 0, index: 0, anchor: ceiling, isAvailable: false)
            }
            defer { sqlite3_finalize(stmt) }
            let bindIdx = bindFilters(stmt)
            sqlite3_bind_int64(stmt, bindIdx, Int64(size))
            sqlite3_bind_int64(stmt, bindIdx + 1, Int64(index * size))

            var entries: [OperationAuditEntry] = []
            while true {
                let step = sqlite3_step(stmt)
                if step == SQLITE_DONE { break }
                guard step == SQLITE_ROW else { return Page(entries: [], total: 0, index: 0, anchor: ceiling, isAvailable: false) }
                entries.append(readEntry(from: stmt))
            }
            return Page(entries: entries, total: total, index: index, anchor: ceiling, isAvailable: true)
        }
    }

    private func readEntry(from stmt: OpaquePointer) -> OperationAuditEntry {
        let eventId = sqlite3_column_int64(stmt, 0)
        let rowTrace = readText(stmt, 1)
        let vaultId: String? = sqlite3_column_type(stmt, 2) == SQLITE_NULL ? nil : readText(stmt, 2)
        let level = readText(stmt, 3)
        let source = readText(stmt, 4)
        let op = readText(stmt, 5)
        let fileName = readText(stmt, 6)
        let localPath = readText(stmt, 7)
        let remotePath = readText(stmt, 8)
        let crypto = readText(stmt, 9)
        let cache = readText(stmt, 10)
        let result = readText(stmt, 11)
        let sizeBytes: Int64? = sqlite3_column_type(stmt, 12) == SQLITE_NULL ? nil : sqlite3_column_int64(stmt, 12)
        let httpStatus: Int? = sqlite3_column_type(stmt, 13) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 13))
        let durationMs: Int? = sqlite3_column_type(stmt, 14) == SQLITE_NULL ? nil : Int(sqlite3_column_int64(stmt, 14))
        let detail = readText(stmt, 15)
        let rawLine = readText(stmt, 16)
        let createdAt = sqlite3_column_double(stmt, 17)
        let timestamp = Self.isoFormatter.string(from: Date(timeIntervalSince1970: createdAt))

        return OperationAuditEntry(
            id: "evt-\(eventId)",
            eventId: eventId,
            traceId: rowTrace,
            vaultId: vaultId,
            timestamp: timestamp,
            level: level,
            op: op,
            file: fileName,
            path: localPath,
            crypto: crypto,
            cache: cache,
            result: result,
            remote: remotePath,
            detail: detail,
            source: source,
            sizeBytes: sizeBytes,
            httpStatus: httpStatus,
            durationMs: durationMs,
            rawLine: rawLine
        )
    }

    private func pruneLocked(_ db: OpaquePointer) {
        let sql = """
        DELETE FROM sync_audit_events
        WHERE event_id <= (
            SELECT COALESCE(MAX(event_id), 0) - \(maxRetainedRows) FROM sync_audit_events
        );
        """
        sqlite3_exec(db, sql, nil, nil, nil)
    }

    private func bindText(_ stmt: OpaquePointer, _ index: Int32, _ value: String) {
        sqlite3_bind_text(stmt, index, value, -1, SQLITE_TRANSIENT_AUDIT)
    }

    private func readText(_ stmt: OpaquePointer, _ index: Int32) -> String {
        guard let cString = sqlite3_column_text(stmt, index) else { return "-" }
        return String(cString: cString)
    }
}
