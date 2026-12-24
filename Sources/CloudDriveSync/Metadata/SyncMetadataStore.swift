import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence

/// High-performance SQLite-backed metadata store.
/// Row-level transactions eliminate full-file JSON serialization overhead,
/// allowing instant point queries and atomic status mutations.
public final class SyncMetadataStore: @unchecked Sendable {
    let conn: SQLiteConnection
    private let metadataURL: URL
    private let dbURL: URL
    private let vaultId: String?
    private let migrationLock = NSLock()
    private var hasCheckedMigration = false
    private var schemaError: Error?

    init(diagnosticCopy: URL, vaultId: String) throws {
        metadataURL = diagnosticCopy
        dbURL = diagnosticCopy
        self.vaultId = vaultId
        conn = SQLiteConnection(dbPath: diagnosticCopy)
        try conn.openExisting(readOnly: true)
        hasCheckedMigration = true
    }

    func validateDiagnosticSource(vaultId: String) throws {
        try migrationLock.withLock {
            if let schemaError { throw schemaError }
            guard self.vaultId == vaultId,
                  hasCheckedMigration || metadataURL == dbURL || !FileManager.default.fileExists(atPath: metadataURL.path) else {
                throw SyncError.operationFailed("Metadata belongs to a different vault or needs migration")
            }
        }
    }

    public init(metadataURL: URL = CloudDrivePaths.sharedDirectory.appendingPathComponent("sync_metadata.json"), vaultId: String? = nil) {
        self.metadataURL = metadataURL
        self.vaultId = vaultId
        if metadataURL.pathExtension == "db" {
            self.dbURL = metadataURL
        } else {
            self.dbURL = metadataURL.deletingPathExtension().appendingPathExtension("db")
        }
        self.conn = SQLiteConnection(dbPath: dbURL)
        ensureSchema()
    }

    private func ensureSchema() {
        let schema = """
        CREATE TABLE IF NOT EXISTS sync_metadata (
            file_id TEXT PRIMARY KEY,
            vault_id TEXT,
            name TEXT NOT NULL,
            parent_id TEXT NOT NULL,
            is_directory INTEGER NOT NULL DEFAULT 0,
            sync_status TEXT NOT NULL,
            local_path TEXT,
            remote_path TEXT,
            size INTEGER NOT NULL DEFAULT 0,
            local_modified_at REAL,
            remote_modified_at REAL,
            etag TEXT,
            download_progress REAL NOT NULL DEFAULT 0.0,
            upload_progress REAL NOT NULL DEFAULT 0.0,
            last_sync_time REAL,
            remote_etag TEXT
        );
        """
        do {
            try conn.execute(sql: schema)
            try conn.execute(sql: "PRAGMA synchronous = FULL;")
            try conn.execute(sql: "CREATE INDEX IF NOT EXISTS idx_sync_metadata_parent ON sync_metadata(parent_id);")
            try conn.execute(sql: "CREATE INDEX IF NOT EXISTS idx_sync_metadata_status ON sync_metadata(sync_status);")
            try conn.execute(sql: "CREATE INDEX IF NOT EXISTS idx_sync_metadata_local_path ON sync_metadata(local_path);")
        } catch { schemaError = error }
        do {
            let columns = try SQLiteStatement(db: try conn.getHandle(), sql: "PRAGMA table_info(sync_metadata);")
            var names = Set<String>()
            while try hasRow(columns) { names.insert(columns.columnText(at: 1)) }
            if !names.contains("upload_progress") { try conn.execute(sql: "ALTER TABLE sync_metadata ADD COLUMN upload_progress REAL NOT NULL DEFAULT 0.0;") }
            if !names.contains("remote_etag") { try conn.execute(sql: "ALTER TABLE sync_metadata ADD COLUMN remote_etag TEXT;") }
        } catch { schemaError = error }
    }

    private func checkMigrationIfNeeded() throws {
        migrationLock.lock()
        defer { migrationLock.unlock() }
        if let schemaError { throw schemaError }
        guard !hasCheckedMigration else { return }

        if metadataURL.pathExtension == "json" && FileManager.default.fileExists(atPath: metadataURL.path) {
            let data = try Data(contentsOf: metadataURL)
            if !data.isEmpty {
                let dict = try JSONDecoder().decode([String: FileMetadata].self, from: data)
                try conn.withTransaction {
                    for metadata in dict.values {
                        try insertMetadataInternal(metadata)
                    }
                }
                let bakURL = metadataURL.appendingPathExtension("bak")
                try? FileManager.default.removeItem(at: bakURL)
                try? FileManager.default.moveItem(at: metadataURL, to: bakURL)
            } else {
                try? FileManager.default.removeItem(at: metadataURL)
            }
        }
        hasCheckedMigration = true
    }

    private func insertMetadataInternal(_ metadata: FileMetadata, replacingExisting: Bool = true) throws {
        let sql = """
        \(replacingExisting ? "INSERT OR REPLACE" : "INSERT") INTO sync_metadata (
            file_id, vault_id, name, parent_id, is_directory, sync_status,
            local_path, remote_path, size, local_modified_at, remote_modified_at,
            etag, download_progress, upload_progress, last_sync_time, remote_etag
        ) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
        """
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
        stmt.bindText(metadata.fileId, at: 1)
        stmt.bindOptionalText(vaultId, at: 2)
        stmt.bindText(metadata.name, at: 3)
        stmt.bindText(metadata.parentId, at: 4)
        stmt.bindBool(metadata.isDirectory, at: 5)
        stmt.bindText(metadata.syncStatus.rawValue, at: 6)
        stmt.bindOptionalText(metadata.localPath, at: 7)
        stmt.bindOptionalText(metadata.remotePath, at: 8)
        stmt.bindInt64(metadata.size, at: 9)
        stmt.bindOptionalDouble(metadata.localModifiedAt?.timeIntervalSince1970, at: 10)
        stmt.bindOptionalDouble(metadata.remoteModifiedAt?.timeIntervalSince1970, at: 11)
        stmt.bindOptionalText(metadata.etag, at: 12)
        stmt.bindDouble(metadata.downloadProgress, at: 13)
        stmt.bindDouble(metadata.uploadProgress, at: 14)
        stmt.bindOptionalDouble(metadata.lastSyncTime?.timeIntervalSince1970, at: 15)
        stmt.bindOptionalText(metadata.remoteETag, at: 16)
        if stmt.step() != SQLiteStatement.doneCode {
            throw DatabaseError.stepFailed(sql: sql, code: 1, message: "Failed to persist file metadata")
        }
    }

    public func saveMetadata() {
        // SQLite writes commit synchronously with WAL; no whole-file rewrite needed.
    }

    public func updateMetadataPersistent(_ metadata: FileMetadata) throws {
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            try insertMetadataInternal(metadata)
        }
    }

    /// Journal-first create replay may insert only its exact accepted snapshot.
    /// An existing row is left untouched (including conflict/delete/successor
    /// state); different content or location under the same key fails closed.
    func persistCreateAcceptanceMetadata(_ metadata: FileMetadata) throws {
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            if let current = try getMetadataPersistent(fileId: metadata.fileId) {
                guard current.fileId == metadata.fileId,
                      current.name == metadata.name,
                      current.parentId == metadata.parentId,
                      current.isDirectory == metadata.isDirectory,
                      current.localPath == metadata.localPath,
                      current.remotePath == metadata.remotePath,
                      current.size == metadata.size,
                      current.localModifiedAt == metadata.localModifiedAt else {
                    throw SyncError.operationFailed("Create acceptance metadata is independently owned")
                }
                return
            }
            try insertMetadataInternal(metadata, replacingExisting: false)
        }
    }

    public func updateMetadataBatch(_ items: [FileMetadata]) throws {
        guard !items.isEmpty else { return }
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            for item in items {
                try insertMetadataInternal(item)
            }
        }
    }

    public func updateMetadata(_ metadata: FileMetadata) {
        do { try updateMetadataPersistent(metadata) }
        catch { log(error) }
    }

    public func getMetadata(fileId: String) -> FileMetadata? {
        do { return try getMetadataPersistent(fileId: fileId) }
        catch { log(error); return nil }
    }

    public func getMetadataPersistent(fileId: String) throws -> FileMetadata? {
            try checkMigrationIfNeeded()
            let altId = fileId.hasPrefix("/") ? String(fileId.dropFirst()) : "/\(fileId)"
            let sql = """
            SELECT file_id, vault_id, name, parent_id, is_directory, sync_status,
                   local_path, remote_path, size, local_modified_at, remote_modified_at,
                   etag, download_progress, upload_progress, last_sync_time, remote_etag
            FROM sync_metadata WHERE file_id = ? OR file_id = ? LIMIT 1;
            """
            let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
            stmt.bindText(fileId, at: 1)
            stmt.bindText(altId, at: 2)
            guard try hasRow(stmt) else { return nil }
            guard let metadata = parseMetadata(stmt: stmt) else {
                throw SyncError.operationFailed("Corrupted sync metadata")
            }
            return metadata
    }

    public func getAllMetadata() -> [FileMetadata] {
        do { return try getAllMetadataPersistent() }
        catch { log(error); return [] }
    }

    public func getAllMetadataPersistent() throws -> [FileMetadata] {
        try getMetadataRows()
    }

    /// Only locally significant rows can supplement a directory presentation.
    /// Use the existing status index rather than materializing the whole vault.
    /// Cross-parent aliases still need the pending rows from other parents.
    public func getPresentationOverlayMetadataPersistent() throws -> [FileMetadata] {
        try getMetadataRows(statuses: [.localOnly, .pendingUpload, .uploading, .conflict, .error,
                                      .pendingMove, .partialUpload, .partialDownload])
    }

    private func getMetadataRows(statuses: [SyncStatus]? = nil) throws -> [FileMetadata] {
            try checkMigrationIfNeeded()
            let filter = statuses.map { " WHERE sync_status IN (" + $0.map { _ in "?" }.joined(separator: ",") + ")" } ?? ""
            let sql = """
            SELECT file_id, vault_id, name, parent_id, is_directory, sync_status,
                   local_path, remote_path, size, local_modified_at, remote_modified_at,
                   etag, download_progress, upload_progress, last_sync_time, remote_etag
            FROM sync_metadata
            """ + filter + ";"
            let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
            for (index, status) in (statuses ?? []).enumerated() {
                stmt.bindText(status.rawValue, at: Int32(index + 1))
            }
            var list: [FileMetadata] = []
            while try hasRow(stmt) {
                guard let meta = parseMetadata(stmt: stmt) else { throw SyncError.operationFailed("Corrupted sync metadata row") }
                list.append(meta)
            }
            return list
    }

    public func mutateMetadata(fileId: String, _ action: (inout FileMetadata) -> Void) throws {
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            guard var metadata = try getMetadataPersistent(fileId: fileId) else { return }
            action(&metadata)
            try insertMetadataInternal(metadata)
        }
    }

    func referencesLocalPathsPersistent(_ paths: Set<String>) throws -> Bool {
        try checkMigrationIfNeeded()
        guard !paths.isEmpty else { return false }
        let placeholders = paths.map { _ in "?" }.joined(separator: ",")
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: "SELECT 1 FROM sync_metadata WHERE local_path IN (\(placeholders)) LIMIT 1;")
        for (index, path) in paths.enumerated() { statement.bindText(path, at: Int32(index + 1)) }
        if try hasRow(statement) { return true }

        // FileManager directory enumeration may resolve /var to /private/var while
        // acceptance persisted the original spelling. Exact IN lookup alone could
        // therefore authorize deletion of a still-referenced payload. Keep the fast
        // indexed lookup, then compare canonical file URLs before reporting no owner.
        let canonicalPaths = Set(paths.map(Self.canonicalLocalPath))
        let candidates = try SQLiteStatement(db: try conn.getHandle(), sql: """
            SELECT local_path FROM sync_metadata WHERE local_path IS NOT NULL;
            """)
        while try hasRow(candidates) {
            guard let candidate = candidates.columnOptionalText(at: 0), !candidate.isEmpty else { continue }
            if canonicalPaths.contains(Self.canonicalLocalPath(candidate)) { return true }
        }
        return false
    }

    private static func canonicalLocalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL.path
    }

    /// Roll back only the exact pending snapshot written by a prepared enqueue.
    /// FileProvider may already have accepted a newer edit in another process.
    /// 比较在存储可表示域内进行：两侧三个 Date 字段先经 SQLite REAL 往返归一
    ///（DEF-233：norm 是存储往返的精确不动点，见 DEF-233-analysis §2.3），
    /// 逐字节精确比较与并发检测语义保持不变。
    func restorePreparedMetadata(fileId: String, previous: FileMetadata?, prepared: FileMetadata?) throws {
        guard let prepared else { return }
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            guard let current = try getMetadataPersistent(fileId: fileId) else { return }
            var currentSnapshot = current
            var preparedSnapshot = prepared
            currentSnapshot.localModifiedAt = Self.storageRoundTrip(currentSnapshot.localModifiedAt)
            currentSnapshot.remoteModifiedAt = Self.storageRoundTrip(currentSnapshot.remoteModifiedAt)
            currentSnapshot.lastSyncTime = Self.storageRoundTrip(currentSnapshot.lastSyncTime)
            preparedSnapshot.localModifiedAt = Self.storageRoundTrip(preparedSnapshot.localModifiedAt)
            preparedSnapshot.remoteModifiedAt = Self.storageRoundTrip(preparedSnapshot.remoteModifiedAt)
            preparedSnapshot.lastSyncTime = Self.storageRoundTrip(preparedSnapshot.lastSyncTime)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            guard try encoder.encode(currentSnapshot) == encoder.encode(preparedSnapshot) else { return }
            if let previous { try insertMetadataInternal(previous) }
            else { try removeMetadataPersistent(fileId: fileId) }
        }
    }

    /// DEF-233（AD-194 方案 b2）：Date 的 SQLite REAL 存储往返归一。norm(d) 是
    /// 存储往返的精确不动点（减法侧恒精确、唯一舍入在 +978307200 加法，归一一次
    /// 性吸收 ⇒ roundTrip(norm(d)) == norm(d) 位级成立，证明见 DEF-233-analysis §2.3），
    /// 归一化精度 = SQLite 表达力上限，守卫防崩坏语义零弱化（无 epsilon）。
    private static func storageRoundTrip(_ date: Date?) -> Date? {
        date.map { Date(timeIntervalSince1970: $0.timeIntervalSince1970) }
    }

    public func removeMetadata(fileId: String) {
        do { try removeMetadataPersistent(fileId: fileId) }
        catch { log(error) }
    }

    func removeMetadataPersistent(fileId: String) throws {
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            let altId = fileId.hasPrefix("/") ? String(fileId.dropFirst()) : "/\(fileId)"
            let sql = "DELETE FROM sync_metadata WHERE file_id = ? OR file_id = ?;"
            let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
            stmt.bindText(fileId, at: 1)
            stmt.bindText(altId, at: 2)
            guard stmt.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist sync metadata deletion") }
        }
    }

    public func moveMetadata(from oldFileId: String, to newFileId: String, newParentId: String, newName: String, newRemotePath: String, fallbackStatus: SyncStatus) {
        do {
            try checkMigrationIfNeeded()
            try conn.withTransaction {
                let old = try getMetadataPersistent(fileId: oldFileId)
                try removeMetadataPersistent(fileId: oldFileId)
                let updated = FileMetadata(
                    fileId: newFileId, name: newName, parentId: newParentId,
                    isDirectory: old?.isDirectory ?? false,
                    syncStatus: old?.syncStatus ?? fallbackStatus,
                    localPath: relocatedLocalPath(old?.localPath, oldId: oldFileId, newId: newFileId),
                    remotePath: newRemotePath, size: old?.size ?? 0,
                    localModifiedAt: old?.localModifiedAt,
                    remoteModifiedAt: old?.remoteModifiedAt,
                    etag: old?.etag, remoteETag: old?.remoteETag, downloadProgress: old?.downloadProgress ?? 0,
                    lastSyncTime: old?.lastSyncTime
                )
                try insertMetadataInternal(updated)
            }
        } catch { log(error) }
    }

    /// Idempotently present one accepted-but-unstarted upload relocation S→M on the
    /// legacy metadata row. Content fields (size, mtime, local payload, ETag base)
    /// belong to the immutable accepted snapshot and are never recomputed. Replay
    /// accepts an already-moved target only when its presentation matches.
    func presentPendingRelocation(_ relocation: SyncPendingRelocation) throws {
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            let oldMetadata = try getMetadataPersistent(fileId: relocation.oldObjectId)
            let target = try getMetadataPersistent(fileId: relocation.newObjectId)
            guard let old = oldMetadata else {
                if let target {
                    guard target.name == relocation.newName,
                          target.parentId == relocation.newParentId,
                          target.remotePath == relocation.newRemotePath,
                          target.isDirectory == false else {
                        throw SyncError.operationFailed("Pending relocation target metadata is independently owned")
                    }
                }
                return
            }
            if let target, target.fileId != old.fileId,
               target.name == relocation.newName,
               target.parentId == relocation.newParentId,
               target.remotePath == relocation.newRemotePath {
                // A partially applied relocation already presented M; drop the
                // stale S mirror without rewriting accepted content.
                try removeMetadataPersistent(fileId: relocation.oldObjectId)
                return
            }
            let updated = FileMetadata(
                fileId: relocation.newObjectId, name: relocation.newName,
                parentId: relocation.newParentId, isDirectory: old.isDirectory,
                syncStatus: old.syncStatus, localPath: old.localPath,
                remotePath: relocation.newRemotePath, size: old.size,
                localModifiedAt: old.localModifiedAt, remoteModifiedAt: old.remoteModifiedAt,
                etag: old.etag, remoteETag: old.remoteETag,
                downloadProgress: old.downloadProgress, uploadProgress: old.uploadProgress,
                transferSpeed: old.transferSpeed, lastSyncTime: old.lastSyncTime)
            try removeMetadataPersistent(fileId: relocation.oldObjectId)
            try insertMetadataInternal(updated)
        }
    }

    public func moveDirectoryMetadata(from oldDirId: String, to newDirId: String, newParentId: String, newName: String, newRemotePath: String) {        do {
            try checkMigrationIfNeeded()
            try conn.withTransaction {
                let old = try getMetadataPersistent(fileId: oldDirId)
                try removeMetadataPersistent(fileId: oldDirId)
                let updated = FileMetadata(
                    fileId: newDirId, name: newName, parentId: newParentId, isDirectory: true,
                    syncStatus: old?.syncStatus ?? .pendingMove, remotePath: newRemotePath,
                    localModifiedAt: old?.localModifiedAt,
                    remoteModifiedAt: old?.remoteModifiedAt,
                    etag: old?.etag, remoteETag: old?.remoteETag, lastSyncTime: old?.lastSyncTime
                )
                try insertMetadataInternal(updated)

                let oldPrefix = oldDirId.hasSuffix("/") ? oldDirId : oldDirId + "/"
                let newPrefix = newDirId.hasSuffix("/") ? newDirId : newDirId + "/"
                // B1-F03 (DEF-037): 原实现调用 getAllMetadataPersistent 全量加载后在内存里
                // 过滤前缀，万级文件库下内存爆炸。改为 SQL 前缀查询，仅载入本目录后代
                // (file_id LIKE oldPrefix%) 与直系子项 (parent_id = oldDirId)，谓词语义
                // 与原 hasPrefix(oldPrefix) || parentId == oldDirId 完全等价（instr(...)=1
                // 即首字节匹配 == hasPrefix，沿用 removeDirectoryMetadataPersistent 同款写法）。
                // 仍先把命中的后代物化成小数组再进入删除/插入循环，避免游标与写操作同连接并发。
                let descendantsSql = """
                SELECT file_id, vault_id, name, parent_id, is_directory, sync_status,
                       local_path, remote_path, size, local_modified_at, remote_modified_at,
                       etag, download_progress, upload_progress, last_sync_time, remote_etag
                FROM sync_metadata
                WHERE instr(file_id, ?) = 1 OR parent_id = ?;
                """
                let descendantsStmt = try SQLiteStatement(db: try conn.getHandle(), sql: descendantsSql)
                descendantsStmt.bindText(oldPrefix, at: 1)
                descendantsStmt.bindText(oldDirId, at: 2)
                var descendants: [FileMetadata] = []
                while try hasRow(descendantsStmt) {
                    guard let child = parseMetadata(stmt: descendantsStmt) else {
                        throw SyncError.operationFailed("Corrupted sync metadata row")
                    }
                    descendants.append(child)
                }
                for child in descendants {
                    try removeMetadataPersistent(fileId: child.fileId)
                    let newKey = child.fileId.hasPrefix(oldPrefix) ? newPrefix + child.fileId.dropFirst(oldPrefix.count) : child.fileId
                    let parent = child.parentId == oldDirId ? newDirId : Self.replacePrefix(child.parentId, oldPrefix, newPrefix)
                    let path = child.remotePath.map { Self.replacePrefix($0, oldPrefix, newPrefix) }
                    let movedChild = FileMetadata(
                        fileId: newKey, name: child.name, parentId: parent, isDirectory: child.isDirectory,
                        syncStatus: child.syncStatus,
                        localPath: relocatedLocalPath(child.localPath, oldId: child.fileId, newId: newKey),
                        remotePath: path, size: child.size,
                        localModifiedAt: child.localModifiedAt, remoteModifiedAt: child.remoteModifiedAt,
                        etag: child.etag, remoteETag: child.remoteETag, downloadProgress: child.downloadProgress, lastSyncTime: child.lastSyncTime
                    )
                    try insertMetadataInternal(movedChild)
                }
            }
        } catch { log(error) }
    }

    /// Presentation-only transfer snapshot. Walk directories by indexed parent_id,
    /// then summarize only their actual children. Do not infer membership by path
    /// prefix or scan whole vault metadata, and do not treat a remote download as an upload.
    public func descendantUploadStatePersistent(forDirectoryId directoryId: String) throws -> (pending: Bool, uploading: Bool, failed: Bool) {
        guard !directoryId.isEmpty, directoryId != "ROOT", directoryId != "/" else { return (false, false, false) }
        try checkMigrationIfNeeded()
        let sql = """
        WITH RECURSIVE directories(file_id) AS (
            SELECT ?
            UNION
            SELECT child.file_id
            FROM directories parent JOIN sync_metadata child ON child.parent_id = parent.file_id
            WHERE child.is_directory = 1 AND child.sync_status NOT IN ('pendingDelete', 'localOnly')
              AND substr(child.name, -7) != '.nosync'
        )
        SELECT COALESCE(MAX(child.sync_status IN ('pendingUpload', 'partialUpload', 'temporary')), 0),
               COALESCE(MAX(child.sync_status = 'uploading'), 0),
               COALESCE(MAX(child.sync_status = 'conflict' OR (
                   child.sync_status = 'error' AND (
                       (child.local_modified_at IS NOT NULL AND (child.last_sync_time IS NULL OR child.local_modified_at > child.last_sync_time))
                       OR (child.local_path IS NOT NULL AND child.etag IS NULL AND child.remote_etag IS NULL)
                   )
               )), 0)
        FROM directories parent CROSS JOIN sync_metadata child ON child.parent_id = parent.file_id
        WHERE child.file_id != ? AND substr(child.name, -7) != '.nosync'
        """
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
        stmt.bindText(directoryId, at: 1)
        stmt.bindText(directoryId, at: 2)
        guard try hasRow(stmt) else { throw SyncError.operationFailed("Missing descendant transfer summary") }
        return (stmt.columnBool(at: 0), stmt.columnBool(at: 1), stmt.columnBool(at: 2))
    }

    /// Persistent, exact subtree snapshot for encrypted directory deletion.
    /// Cryptomator file IDs are flat (`file_...`), so parent_id is authoritative.
    /// Absolute legacy IDs without an explicit parent retain an immediate-child
    /// path fallback with a strict slash boundary. Results are deepest-first.
    public func directoryDescendantsPersistent(forDirectoryId directoryId: String, includeLegacyPathFallback: Bool = true) throws -> [FileMetadata] {
        try checkMigrationIfNeeded()
        let legacyBranch = includeLegacyPathFallback ? """
            UNION
            SELECT child.file_id
            FROM subtree parent JOIN sync_metadata child ON (
                instr(parent.file_id, '/') = 1
                AND instr(child.file_id, rtrim(parent.file_id, '/') || '/') = 1
                AND instr(substr(child.file_id, length(rtrim(parent.file_id, '/') || '/') + 1), '/') = 0
                AND (child.parent_id IS NULL OR child.parent_id = '' OR child.parent_id = 'ROOT'
                     OR child.parent_id = '/' OR child.parent_id = parent.file_id)
            )
        """ : ""
        let sql = """
        WITH RECURSIVE subtree(file_id) AS (
            SELECT ?
            UNION
            SELECT child.file_id
            FROM subtree parent JOIN sync_metadata child ON child.parent_id = parent.file_id
            \(legacyBranch)
        )
        SELECT file_id, vault_id, name, parent_id, is_directory, sync_status,
               local_path, remote_path, size, local_modified_at, remote_modified_at,
               etag, download_progress, upload_progress, last_sync_time, remote_etag
        FROM sync_metadata
        WHERE file_id IN (SELECT file_id FROM subtree) AND file_id != ?;
        """
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
        stmt.bindText(directoryId, at: 1)
        stmt.bindText(directoryId, at: 2)
        var descendants: [FileMetadata] = []
        while try hasRow(stmt) {
            guard let metadata = parseMetadata(stmt: stmt) else {
                throw SyncError.operationFailed("Corrupted sync metadata row in directory deletion snapshot")
            }
            descendants.append(metadata)
        }

        // Compute depth from the same parent_id-first relationship as the CTE.
        // Absolute legacy IDs without an explicit parent use only their immediate
        // path parent, never a whole-prefix depth collapse. UNION keeps cycles finite.
        let childrenByParent = Dictionary(grouping: descendants, by: { $0.parentId })
        var legacyChildrenByParent: [String: [FileMetadata]] = [:]
        for child in descendants where child.parentId.isEmpty || child.parentId == "ROOT" || child.parentId == "/" {
            guard child.fileId.hasPrefix("/"), let separator = child.fileId.lastIndex(of: "/") else { continue }
            let parent = separator == child.fileId.startIndex ? "/" : String(child.fileId[..<separator])
            legacyChildrenByParent[parent, default: []].append(child)
        }
        var depths = [directoryId: 0]
        var frontier = [directoryId]
        var index = 0
        while index < frontier.count {
            let parent = frontier[index]
            index += 1
            let nextDepth = (depths[parent] ?? 0) + 1
            let children = (childrenByParent[parent] ?? []) + (legacyChildrenByParent[parent] ?? [])
            for child in children where depths[child.fileId] == nil {
                depths[child.fileId] = nextDepth
                frontier.append(child.fileId)
            }
        }
        return descendants.sorted { lhs, rhs in
            let leftDepth = depths[lhs.fileId] ?? Int.max
            let rightDepth = depths[rhs.fileId] ?? Int.max
            if leftDepth != rightDepth { return leftDepth > rightDepth }
            // Files precede a directory at the same corrupted/cyclic depth; IDs
            // provide deterministic retry order without encoding hierarchy.
            if lhs.isDirectory != rhs.isDirectory { return !lhs.isDirectory }
            return lhs.fileId < rhs.fileId
        }
    }

    public func removeDirectoryMetadata(forDirectoryPrefix dirPrefix: String) {
        do { try removeDirectoryMetadataPersistent(forDirectoryPrefix: dirPrefix) }
        catch { log(error) }
    }

    func removeDirectoryMetadataPersistent(forDirectoryPrefix dirPrefix: String) throws {
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            // Consume exactly the same tree as the worker snapshot. In particular,
            // an absolute path below dirPrefix with an explicit outside parent_id
            // is not a descendant and must survive completion/archive cleanup.
            let sql = """
            WITH RECURSIVE subtree(file_id) AS (
                SELECT ?
                UNION
                SELECT child.file_id
                FROM sync_metadata child
                JOIN subtree parent ON (
                    child.parent_id = parent.file_id OR (
                        instr(parent.file_id, '/') = 1
                        AND instr(child.file_id, rtrim(parent.file_id, '/') || '/') = 1
                        AND instr(substr(child.file_id, length(rtrim(parent.file_id, '/') || '/') + 1), '/') = 0
                        AND (child.parent_id IS NULL OR child.parent_id = '' OR child.parent_id = 'ROOT'
                             OR child.parent_id = '/' OR child.parent_id = parent.file_id)
                    )
                )
            )
            DELETE FROM sync_metadata WHERE file_id IN (SELECT file_id FROM subtree);
            """
            let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
            stmt.bindText(dirPrefix, at: 1)
            guard stmt.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist sync directory metadata deletion") }
        }
    }

    /// DEF-176（滞留镜像行对账 sweep 消费）：枚举 legacy sync_metadata 表 `.pendingDelete` 镜像行 file_id。
    /// 返回所有 sync_status='pendingDelete' 行的 file_id（原值透传，removeMetadataPersistent 消费侧
    /// 处理 altId 双形态）。供 SyncService.reconcileStrandedMirrorRows 对账权威 sync_items 存在性。
    // DEF-176（internal for reconcile sweep）
    func pendingDeleteMirrorFileIds() throws -> [String] {
        try checkMigrationIfNeeded()
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: "SELECT file_id FROM sync_metadata WHERE sync_status = 'pendingDelete';")
        var ids: [String] = []
        while try hasRow(stmt) {
            ids.append(stmt.columnText(at: 0))
        }
        return ids
    }

    public func getPendingSyncFiles() -> [FileMetadata] {
        do {
            try checkMigrationIfNeeded()
            let sql = """
            SELECT file_id, vault_id, name, parent_id, is_directory, sync_status,
                   local_path, remote_path, size, local_modified_at, remote_modified_at,
                   etag, download_progress, upload_progress, last_sync_time, remote_etag
            FROM sync_metadata
            WHERE sync_status != 'synced' AND sync_status != 'cloudOnly';
            """
            let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
            var list: [FileMetadata] = []
            while try hasRow(stmt) {
                if let meta = parseMetadata(stmt: stmt) {
                    list.append(meta)
                }
            }
            return list
        } catch {
            return []
        }
    }

    private func parseMetadata(stmt: SQLiteStatement) -> FileMetadata? {
        guard let status = SyncStatus(rawValue: stmt.columnText(at: 5)) else { return nil }
        return FileMetadata(
            fileId: stmt.columnText(at: 0),
            name: stmt.columnText(at: 2),
            parentId: stmt.columnText(at: 3),
            isDirectory: stmt.columnBool(at: 4),
            syncStatus: status,
            localPath: stmt.columnOptionalText(at: 6),
            remotePath: stmt.columnOptionalText(at: 7),
            size: stmt.columnInt64(at: 8),
            localModifiedAt: stmt.columnOptionalDouble(at: 9).map { Date(timeIntervalSince1970: $0) },
            remoteModifiedAt: stmt.columnOptionalDouble(at: 10).map { Date(timeIntervalSince1970: $0) },
            etag: stmt.columnOptionalText(at: 11),
            remoteETag: stmt.columnOptionalText(at: 15),
            downloadProgress: stmt.columnDouble(at: 12),
            uploadProgress: stmt.columnDouble(at: 13),
            lastSyncTime: stmt.columnOptionalDouble(at: 14).map { Date(timeIntervalSince1970: $0) }
        )
    }

    private func relocatedLocalPath(_ original: String?, oldId: String, newId: String) -> String? {
        guard let original else { return nil }
        let oldCache = URL(fileURLWithPath: cachePath(for: oldId)).standardizedFileURL.path
        if URL(fileURLWithPath: original).standardizedFileURL.path == oldCache { return cachePath(for: newId) }
        // Immutable accepted payloads and custom cache paths retain their actual
        // location. A provider can explicitly rebind a moved custom cache later.
        return original
    }

    private func cachePath(for fileId: String) -> String {
        let directory = CachePathLayout.directory(vaultId: vaultId).resolvingSymlinksInPath().standardized
        return CachePathLayout.localPath(fileId: fileId, cacheDirectory: directory).path
    }

    private static func replacePrefix(_ path: String, _ oldPrefix: String, _ newPrefix: String) -> String {
        guard path.hasPrefix(oldPrefix) else { return path }
        return newPrefix + path.dropFirst(oldPrefix.count)
    }

    private func hasRow(_ statement: SQLiteStatement) throws -> Bool {
        let code = statement.step()
        if code == SQLiteStatement.rowCode { return true }
        if code == SQLiteStatement.doneCode { return false }
        throw SyncError.operationFailed("Sync metadata query failed (SQLite \(code))")
    }

    private func log(_ error: Error) {
        Logger.shared.error(.sync, "Sync metadata database access failed: \(error.localizedDescription)")
    }
}
