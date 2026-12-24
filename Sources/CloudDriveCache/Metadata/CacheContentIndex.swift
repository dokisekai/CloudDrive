import Foundation
import Darwin
import CryptoKit
import CloudDriveContracts
import CloudDrivePersistence

/// Optional acceleration only. An unreadable index never authorizes a copy.
final class CacheContentIndex {
    struct Entry {
        let fileId: String
        let hash: String
        let etag: String?
        let generation: Double?
        let device: Int64
        let inode: Int64
        let mtimeSeconds: Int64
        let mtimeNanoseconds: Int64
        let ctimeSeconds: Int64
        let ctimeNanoseconds: Int64
        let size: Int64
    }
    private let connection: SQLiteConnection
    private var schemaError: Error?
    init(url: URL) {
        connection = SQLiteConnection(dbPath: url)
        do {
            try connection.execute(sql: """
            -- Leave legacy rows intact; only bounded full-byte revalidation can upgrade them.
            CREATE TABLE IF NOT EXISTS content_index_v2(file_id TEXT PRIMARY KEY, hash TEXT NOT NULL, etag TEXT, generation REAL, device INTEGER NOT NULL, inode INTEGER NOT NULL, mtime_sec INTEGER NOT NULL, mtime_nsec INTEGER NOT NULL, ctime_sec INTEGER NOT NULL, ctime_nsec INTEGER NOT NULL, size INTEGER NOT NULL);
            CREATE INDEX IF NOT EXISTS idx_content_index_v2_hash ON content_index_v2(hash, size);
            """)
        } catch { schemaError = error }
    }
    private func key(_ id: String) -> String { id.hasPrefix("/") ? String(id.dropFirst()) : id }
    private func check() throws { if let schemaError { throw schemaError } }
    func record(fileId: String, hash: String, etag: String?, generation: Double?, url: URL) throws {
        try check()
        let fingerprint = try Self.fingerprint(url)
        try insert(fileId: fileId, hash: hash, etag: etag, generation: generation, fingerprint: fingerprint, replacing: true)
    }

    private func insert(fileId: String, hash: String, etag: String?, generation: Double?,
                        fingerprint: Fingerprint, replacing: Bool) throws {
        let tag = ContentRevision.canonicalStrongETag(etag)
        let verb = replacing ? "REPLACE" : "IGNORE"
        try connection.withTransaction {
            let statement = try SQLiteStatement(db: connection.getHandle(), sql: "INSERT OR \(verb) INTO content_index_v2 VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);")
            statement.bindText(key(fileId), at: 1)
            statement.bindText(hash, at: 2)
            statement.bindOptionalText(tag, at: 3)
            if let generation { statement.bindDouble(generation, at: 4) } else { statement.bindNull(at: 4) }
            statement.bindInt64(fingerprint.device, at: 5)
            statement.bindInt64(fingerprint.inode, at: 6)
            statement.bindInt64(fingerprint.mtimeSeconds, at: 7)
            statement.bindInt64(fingerprint.mtimeNanoseconds, at: 8)
            statement.bindInt64(fingerprint.ctimeSeconds, at: 9)
            statement.bindInt64(fingerprint.ctimeNanoseconds, at: 10)
            statement.bindInt64(fingerprint.size, at: 11)
            guard statement.stepResult() == .done else { throw CocoaError(.fileWriteUnknown) }
        }
    }
    func get(_ fileId: String) throws -> Entry? {
        try check()
        let statement = try SQLiteStatement(db: connection.getHandle(), sql: "SELECT file_id, hash, etag, generation, device, inode, mtime_sec, mtime_nsec, ctime_sec, ctime_nsec, size FROM content_index_v2 WHERE file_id = ?;")
        statement.bindText(key(fileId), at: 1)
        switch statement.stepResult() {
        case .done: return nil
        case .row: return parse(statement)
        case .error: throw CocoaError(.fileReadUnknown)
        }
    }
    func candidates(hash: String, size: Int64) throws -> [Entry] {
        try check()
        let statement = try SQLiteStatement(db: connection.getHandle(), sql: "SELECT file_id, hash, etag, generation, device, inode, mtime_sec, mtime_nsec, ctime_sec, ctime_nsec, size FROM content_index_v2 WHERE hash = ? AND size = ? LIMIT 32;")
        statement.bindText(hash, at: 1)
        statement.bindInt64(size, at: 2)
        var entries: [Entry] = []
        while true {
            switch statement.stepResult() {
            case .done: return entries
            case .row: entries.append(parse(statement))
            case .error: throw CocoaError(.fileReadUnknown)
            }
        }
    }
    private func parse(_ statement: SQLiteStatement) -> Entry {
        Entry(fileId: statement.columnText(at: 0), hash: statement.columnText(at: 1),
              etag: statement.columnOptionalText(at: 2), generation: statement.columnOptionalDouble(at: 3),
              device: statement.columnInt64(at: 4), inode: statement.columnInt64(at: 5),
              mtimeSeconds: statement.columnInt64(at: 6), mtimeNanoseconds: statement.columnInt64(at: 7),
              ctimeSeconds: statement.columnInt64(at: 8), ctimeNanoseconds: statement.columnInt64(at: 9),
              size: statement.columnInt64(at: 10))
    }
    private struct Fingerprint: Equatable {
        let device, inode, mtimeSeconds, mtimeNanoseconds, ctimeSeconds, ctimeNanoseconds, size: Int64
    }
    private static func fingerprint(_ url: URL) throws -> Fingerprint {
        var value = stat()
        guard lstat(url.path, &value) == 0 else { throw CocoaError(.fileReadUnknown) }
        return try fingerprint(value)
    }
    private static func fingerprint(_ value: stat) throws -> Fingerprint {
        guard (value.st_mode & mode_t(S_IFMT)) == mode_t(S_IFREG) else { throw CocoaError(.fileReadUnknown) }
        return Fingerprint(device: Int64(value.st_dev), inode: Int64(bitPattern: UInt64(value.st_ino)),
                           mtimeSeconds: Int64(value.st_mtimespec.tv_sec), mtimeNanoseconds: Int64(value.st_mtimespec.tv_nsec),
                           ctimeSeconds: Int64(value.st_ctimespec.tv_sec), ctimeNanoseconds: Int64(value.st_ctimespec.tv_nsec),
                           size: Int64(value.st_size))
    }
    private static func fingerprint(_ descriptor: Int32) throws -> Fingerprint {
        var value = stat()
        guard fstat(descriptor, &value) == 0 else { throw CocoaError(.fileReadUnknown) }
        return try fingerprint(value)
    }

    private struct LegacyEntry {
        let hash: String
        let etag: String?
        let generation: Double?
        let inode: Int64
        let modified: Double
        let size: Int64
    }
    private func legacyEntry(_ id: String) throws -> LegacyEntry? {
        // Finalize this read statement before attempting the v2 write.
        guard let statement = try? SQLiteStatement(db: connection.getHandle(),
            sql: "SELECT hash, etag, generation, inode, modified, size FROM content_index WHERE file_id = ?;") else { return nil }
        statement.bindText(key(id), at: 1)
        guard statement.stepResult() == .row else { return nil }
        return LegacyEntry(hash: statement.columnText(at: 0), etag: statement.columnOptionalText(at: 1),
                           generation: statement.columnOptionalDouble(at: 2), inode: statement.columnInt64(at: 3),
                           modified: statement.columnDouble(at: 4), size: statement.columnInt64(at: 5))
    }

    /// Called only while both the journal and publication leases are held.
    /// The old index never authorizes bytes by itself. Migrate only a bounded,
    /// exactly identified snapshot for which the old authority still applies.
    func upgradeLegacy(fileId: String, url: URL, expectedSize: Int64,
                       confirmedETag: String? = nil, generation: Double? = nil) throws -> Entry? {
        guard expectedSize >= 0, expectedSize <= 128 * 1024 * 1024,
              try get(fileId) == nil else { return nil }
        // The legacy table does not exist on a new installation.
        guard let old = try legacyEntry(fileId), old.size == expectedSize, old.hash.count == 64,
              old.hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return nil }
        let hash = old.hash
        let tag: String?
        if let generation {
            guard generation.isFinite, old.generation == generation else { return nil }
            // A local generation must not infer a remote ETag from old metadata.
            tag = nil
        } else {
            guard let confirmed = ContentRevision.canonicalStrongETag(confirmedETag),
                  ContentRevision.sameStrongETag(old.etag, confirmed) else { return nil }
            tag = confirmed
        }
        guard let before = try? Self.fingerprint(url), before.size == expectedSize,
              before.inode == old.inode,
              let modified = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date,
              modified.timeIntervalSince1970 == old.modified else { return nil }

        let descriptor = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return nil }
        let input = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        defer { try? input.close() }
        guard try Self.fingerprint(descriptor) == before else { return nil }
        var digest = SHA256(), count: Int64 = 0
        while true {
            try Task.checkCancellation()
            let chunk = try input.read(upToCount: 1024 * 1024) ?? Data()
            if chunk.isEmpty { break }
            count += Int64(chunk.count)
            guard count <= expectedSize else { return nil }
            digest.update(data: chunk)
        }
        guard count == expectedSize,
              digest.finalize().map({ String(format: "%02x", $0) }).joined() == hash,
              try Self.fingerprint(descriptor) == before,
              try Self.fingerprint(url) == before else { return nil }

        // Bind the original, hash-verified fingerprint. Never sample a new
        // fingerprint after verification, which could bless replacement bytes.
        // INSERT OR IGNORE preserves any concurrent v2 publication.
        try insert(fileId: fileId, hash: hash, etag: tag, generation: generation,
                   fingerprint: before, replacing: false)
        guard let entry = try get(fileId), entry.hash == hash, entry.size == expectedSize,
              matches(entry, url: url) else { return nil }
        if let generation {
            guard entry.generation == generation else { return nil }
        } else {
            guard ContentRevision.sameStrongETag(entry.etag, tag) else { return nil }
        }
        return entry
    }

    func matches(_ entry: Entry, url: URL) -> Bool {
        guard entry.hash.count == 64,
              entry.hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let current = try? Self.fingerprint(url) else { return false }
        return current.device == entry.device && current.inode == entry.inode &&
            current.mtimeSeconds == entry.mtimeSeconds && current.mtimeNanoseconds == entry.mtimeNanoseconds &&
            current.ctimeSeconds == entry.ctimeSeconds && current.ctimeNanoseconds == entry.ctimeNanoseconds &&
            current.size == entry.size
    }
    /// Rebind authority without resampling file identity.
    func rebind(_ entry: Entry, etag: String?, generation: Double?) throws {
        try check()
        let tag = ContentRevision.canonicalStrongETag(etag)
        let statement = try SQLiteStatement(db: connection.getHandle(), sql: "UPDATE content_index_v2 SET etag = ?, generation = ? WHERE file_id = ? AND hash = ? AND device = ? AND inode = ? AND mtime_sec = ? AND mtime_nsec = ? AND ctime_sec = ? AND ctime_nsec = ? AND size = ?;")
        statement.bindOptionalText(tag, at: 1)
        if let generation { statement.bindDouble(generation, at: 2) } else { statement.bindNull(at: 2) }
        statement.bindText(entry.fileId, at: 3)
        statement.bindText(entry.hash, at: 4)
        statement.bindInt64(entry.device, at: 5)
        statement.bindInt64(entry.inode, at: 6)
        statement.bindInt64(entry.mtimeSeconds, at: 7)
        statement.bindInt64(entry.mtimeNanoseconds, at: 8)
        statement.bindInt64(entry.ctimeSeconds, at: 9)
        statement.bindInt64(entry.ctimeNanoseconds, at: 10)
        statement.bindInt64(entry.size, at: 11)
        guard statement.stepResult() == .done else { throw CocoaError(.fileWriteUnknown) }
    }
    func remove(_ fileId: String) throws {
        try check()
        let statement = try SQLiteStatement(db: connection.getHandle(), sql: "DELETE FROM content_index_v2 WHERE file_id = ?;")
        statement.bindText(key(fileId), at: 1)
        guard statement.stepResult() == .done else { throw CocoaError(.fileWriteUnknown) }
    }
}
