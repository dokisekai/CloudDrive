import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CryptoKit

public struct VaultDiagnosticChange: Sendable {
    public let revision: Int64
    public let objectId: String
    public let kind: String
    public let oldParentId: String?
    public let currentParentId: String?
}
public struct VaultDiagnosticChangeWindow: Sendable {
    public let upperRevision: Int64
    public let prefixDigest: String
    public let priorPrefixDigest: String?
    public let databaseIdentity: String
    public let intervalContinuous: Bool
    public let changes: [VaultDiagnosticChange]
}
public extension SyncManager {
    /// One SELECT snapshot supplies both the high water mark and change rows.
    /// The digest authenticates the exact historical prefix; a rewritten or
    /// compacted log cannot silently be mistaken for the previous checkpoint.
    func diagnosticChangeWindow(after: Int64?) throws -> VaultDiagnosticChangeWindow {
        guard let id = vaultId, let db = service.syncDatabase else { throw StorageError.notConfigured }
        let attrs = try FileManager.default.attributesOfItem(atPath: db.dbPath.path)
        guard let inode = attrs[.systemFileNumber] as? NSNumber, let device = attrs[.systemNumber] as? NSNumber else { throw StorageError.invalidOperation }
        let dbIdentity = ContentRevision.digest("\(device):\(inode):\((attrs[.creationDate] as? Date)?.timeIntervalSince1970 ?? 0)")
        // The SQLite allocator boundary exposes even a tail row that was removed.
        // Other-vault rows supply only their revision, never their names/metadata.
        let stmt = try SQLiteStatement(db: try db.getHandle(), sql: """
            WITH boundary AS (SELECT COALESCE((SELECT seq FROM sqlite_sequence WHERE name='sync_change_log'),0) AS upper)
            SELECT c.revision, CASE WHEN c.vault_id=?1 THEN c.object_id END,
                   CASE WHEN c.vault_id=?1 THEN c.change_type END, CASE WHEN c.vault_id=?1 THEN c.changed_at END,
                   CASE WHEN c.vault_id=?1 THEN c.old_parent_id END, CASE WHEN c.vault_id=?1 THEN c.event_id END,
                   CASE WHEN c.vault_id=?1 THEN s.parent_id END, boundary.upper
            FROM boundary LEFT JOIN sync_change_log c ON 1=1
            LEFT JOIN sync_items s ON c.vault_id=?1 AND s.vault_id=c.vault_id AND s.object_id=c.object_id
            ORDER BY c.revision;
            """)
        stmt.bindText(id, at: 1)
        var hash = SHA256(), prior: String?, upper: Int64 = 0, previous: Int64 = 0, changes: [VaultDiagnosticChange] = []
        var continuous = true
        func hex(_ hash: SHA256) -> String { hash.finalize().map { String(format: "%02x", $0) }.joined() }
        if after == 0 { prior = hex(hash) }
        func feed(_ fields: [String]) {
            for field in fields { hash.update(data: Data("\(field.utf8.count):\(field)".utf8)) }
        }
        while true {
            try Task.checkCancellation()
            let rc = stmt.step()
            if rc == SQLiteStatement.doneCode { break }
            guard rc == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot read diagnostic change history") }
            upper = stmt.columnInt64(at: 7)
            guard let revision = stmt.columnOptionalInt64(at: 0) else { continue }
            guard revision > previous && revision <= upper else { throw StorageError.invalidOperation }
            if let after, revision > after {
                if prior == nil { prior = hex(hash) }
                if revision != max(previous, after) + 1 { continuous = false }
            }
            previous = revision
            if let object = stmt.columnOptionalText(at: 1), let kind = stmt.columnOptionalText(at: 2) {
                let old = stmt.columnOptionalText(at: 4)
                feed([String(revision), object, kind, String(stmt.columnDouble(at: 3).bitPattern), old.map { "1" + $0 } ?? "0", stmt.columnOptionalText(at: 5).map { "1" + $0 } ?? "0"])
                if let after, revision > after { changes.append(.init(revision: revision, objectId: object, kind: kind, oldParentId: old, currentParentId: stmt.columnOptionalText(at: 6))) }
            }
            if revision == after { prior = hex(hash) }
        }
        if let after {
            if prior == nil && after <= upper { prior = hex(hash) }
            if upper < after || upper > max(previous, after) { continuous = false }
        }
        return .init(upperRevision: upper, prefixDigest: hex(hash), priorPrefixDigest: prior, databaseIdentity: dbIdentity, intervalContinuous: continuous, changes: changes)
    }
}
