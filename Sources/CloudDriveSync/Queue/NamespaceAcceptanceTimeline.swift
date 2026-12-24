import Foundation
import CloudDriveContracts
import CloudDrivePersistence

/// Authoritative, append-only admission order for new WAL-linked operations.
/// Historical rows intentionally have no entry. The exact mirror link is the
/// only permitted bridge between SQLite stores; timestamps do not prove it.
struct NamespaceAcceptanceTimeline {
    let db: SQLiteConnection
    let vaultId: String

    struct Entry {
        let sequence: Int64
        let slotGeneration: Int64
        let state: String
        let objectId: String
        let stableId: String?
        let legacyItemId: String?
    }

    func entry(operationId: String) throws -> Entry? {
        let q = try SQLiteStatement(db: try db.getHandle(), sql: "SELECT sequence,slot_generation,state,object_id,source_stable_id,legacy_item_id FROM sync_namespace_acceptances WHERE vault_id=? AND operation_id=?;")
        q.bindText(vaultId, at: 1); q.bindText(operationId, at: 2)
        let rc = q.step()
        if rc == SQLiteStatement.doneCode { return nil }
        guard rc == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect durable namespace admission") }
        return .init(sequence: q.columnInt64(at: 0), slotGeneration: q.columnInt64(at: 1), state: q.columnText(at: 2), objectId: q.columnText(at: 3), stableId: q.columnOptionalText(at: 4), legacyItemId: q.columnOptionalText(at: 5))
    }

    /// Bind only an exact durable WAL mirror. Nil means a historical operation
    /// with no timeline record; preserve its old recovery path, never invent order.
    func bindMirror(operationId: String, item: SyncQueueItem) throws -> Entry? {
        try db.withTransaction {
            guard let existing = try entry(operationId: operationId) else { return nil }
            guard existing.stableId == item.sourceStableId,
                  existing.legacyItemId == nil || existing.legacyItemId == item.id,
                  item.vaultId == vaultId else { throw SyncError.operationFailed("Namespace acceptance mirror identity does not match") }
            let q = try SQLiteStatement(db: try db.getHandle(), sql: "UPDATE sync_namespace_acceptances SET legacy_item_id=? WHERE vault_id=? AND operation_id=? AND (legacy_item_id IS NULL OR legacy_item_id=?);")
            q.bindText(item.id, at: 1); q.bindText(vaultId, at: 2); q.bindText(operationId, at: 3); q.bindText(item.id, at: 4)
            guard q.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: try db.getHandle()) == 1 else { throw SyncError.operationFailed("Cannot bind exact namespace acceptance mirror") }
            return try entry(operationId: operationId)
        }
    }

    func hasUnresolvedDependency(operationId: String) throws -> Bool {
        let q = try SQLiteStatement(db: try db.getHandle(), sql: """
            SELECT 1 FROM sync_namespace_acceptance_dependencies d
            JOIN sync_namespace_acceptances current ON current.sequence=d.sequence
            LEFT JOIN sync_namespace_acceptances p ON p.sequence=d.predecessor_sequence
            WHERE current.vault_id=? AND current.operation_id=?
              AND (p.sequence IS NULL OR p.state NOT IN ('confirmed','cancelled')) LIMIT 1;
            """)
        q.bindText(vaultId, at: 1); q.bindText(operationId, at: 2)
        let rc = q.step()
        guard rc == SQLiteStatement.rowCode || rc == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot read namespace acceptance dependencies") }
        return rc == SQLiteStatement.rowCode
    }

    func markLegacyAttempted(operationId: String, legacyId: String) throws {
        let q = try SQLiteStatement(db: try db.getHandle(), sql: "UPDATE sync_namespace_acceptances SET attempted=1,state='sending' WHERE vault_id=? AND operation_id=? AND legacy_item_id=? AND state NOT IN ('confirmed','cancelled','unknown');")
        q.bindText(vaultId, at: 1); q.bindText(operationId, at: 2); q.bindText(legacyId, at: 3)
        guard q.step() == SQLiteStatement.doneCode, SQLiteConnection.changesCount(on: try db.getHandle()) == 1 else { throw SyncError.operationFailed("Cannot record accepted legacy namespace claim") }
    }
}

extension SyncService {
    /// The queue link is already durable by the time a legacy row is selected.
    /// If the process crashed before the authority mirror was bound, this exact
    /// link reconstructs the same sequence without allocation or guessing.
    func legacyTimelineCanClaim(_ item: SyncQueueItem) throws -> Bool {
        guard let db = syncDatabase, let vaultId, let op = try queue.walOperationId(forLegacyItem: item.id) else { return true }
        let timeline = NamespaceAcceptanceTimeline(db: db, vaultId: vaultId)
        guard let bound = try timeline.bindMirror(operationId: op, item: item) else { return true }
        guard !["confirmed", "cancelled", "unknown", "failed", "blocked", "prepared"].contains(bound.state) else { return false }
        // An archived/corrupt active authority record is not permission to
        // execute a legacy mirror without its exact WAL generation.
        let retained = try SQLiteStatement(db: db.getHandle(), sql: "SELECT 1 FROM sync_operations_wal WHERE operation_id=? AND vault_id=? AND object_id=? AND source_stable_id IS ? LIMIT 1;")
        retained.bindText(op, at: 1); retained.bindText(vaultId, at: 2); retained.bindText(item.operation.fileId, at: 3); retained.bindOptionalText(item.sourceStableId, at: 4)
        guard retained.step() == SQLiteStatement.rowCode else { return false }
        return try !timeline.hasUnresolvedDependency(operationId: op)
    }

    func markLegacyTimelineAttempted(_ item: SyncQueueItem) throws {
        guard let db = syncDatabase, let vaultId, let op = try queue.walOperationId(forLegacyItem: item.id) else { return }
        let timeline = NamespaceAcceptanceTimeline(db: db, vaultId: vaultId)
        guard try timeline.entry(operationId: op) != nil else { return }
        try timeline.markLegacyAttempted(operationId: op, legacyId: item.id)
    }
}
