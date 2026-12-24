import Foundation
import CloudDriveContracts
import CloudDrivePersistence

/// Presentation only. A member with no legacy/active row has no retry or dismissal
/// authority; confirmed WAL members are useful for an honest aggregate after restart.
public struct SyncTransferRootMember: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let kind: SyncActivityKind
    public let phase: SyncActivityPhase
    public let acceptedBytes: Int64?
    public let depth: Int
    public let activity: SyncActivityItem?

    public var completedBytes: Int64 {
        guard kind == .upload, let size = acceptedBytes, size >= 0 else { return 0 }
        if phase == .completed { return size }
        guard phase == .running, let activity else { return 0 }
        if let bytes = activity.completedBytes { return min(size, max(0, bytes)) }
        guard let fraction = activity.progress, fraction.isFinite else { return 0 }
        return Int64(Double(size) * min(0.99, max(0, fraction)))
    }
}

public struct SyncTransferRootGroup: Identifiable, Equatable, Sendable {
    public let id: String
    public let vaultId: String
    public let vaultName: String
    public let name: String
    public let members: [SyncTransferRootMember]

    public var completedCount: Int { members.filter { $0.phase == .completed }.count }
    public var failedCount: Int { members.filter { $0.phase == .failed || $0.phase == .conflict }.count }
    public var activeCount: Int { members.filter { [.running, .queued, .retryWait].contains($0.phase) }.count }
    public var runningCount: Int { members.filter { $0.phase == .running }.count }
    public var queuedCount: Int { members.filter { $0.phase == .queued || $0.phase == .retryWait }.count }

    public var totalBytes: Int64? {
        var total: Int64 = 0
        for member in members where member.kind == .upload {
            guard let bytes = member.acceptedBytes, bytes >= 0 else { return nil }
            let (sum, overflow) = total.addingReportingOverflow(bytes)
            guard !overflow else { return nil }
            total = sum
        }
        return total
    }

    public var completedBytes: Int64? {
        guard let total = totalBytes else { return nil }
        var bytes: Int64 = 0
        for member in members {
            let (sum, overflow) = bytes.addingReportingOverflow(member.completedBytes)
            guard !overflow else { return nil }
            bytes = sum
        }
        return min(total, bytes)
    }

    /// A directory may continue receiving independent Finder create callbacks.
    /// The denominator describes only accepted members, never a guessed total tree size.
    public var progress: Double? {
        guard let total = totalBytes, total > 0, let done = completedBytes else { return nil }
        let fraction = Double(done) / Double(total)
        return completedCount == members.count ? 1 : min(0.99, fraction)
    }
}

/// A conservative causal grouping from the durable parent-create edges. Finder's
/// separate createItem callbacks have no public batch ID. Do not group arbitrary
/// files by a plaintext/ciphertext path or historical parent folder. A confirmed
/// parent is eligible only if the child was accepted before that create finished.
/// Missing/ambiguous evidence is explicitly left as individual operations.
public enum SyncTransferRootPresentation {
    public static func read(database: SQLiteConnection, vaultId: String, vaultName: String,
                            activityItems: [SyncActivityItem]) throws -> [SyncTransferRootGroup] {
        let active = activityItems.filter {
            $0.vaultId == vaultId && ($0.kind == .upload || $0.kind == .createDirectory) && $0.phase != .completed
        }
        guard !active.isEmpty else { return [] }
        let byId = Dictionary(active.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        // One statement gives one consistent SQLite snapshot including completed
        // siblings. Indexable identities stay scoped to this vault; no path-prefix guess.
        let sql = """
        WITH RECURSIVE
        eligible AS MATERIALIZED (
            SELECT a.sequence AS seq, a.operation_id AS op, COALESCE(a.legacy_item_id,d.legacy_item_id) AS legacy,
                   a.object_id AS object, a.accepted_parent_id AS parent, a.operation_type AS kind,
                   a.state AS state, w.phase AS phase, w.created_at AS created, w.updated_at AS updated,
                   CASE WHEN a.operation_type='createDir' AND json_valid(d.intent_json)
                        THEN json_extract(d.intent_json, '$.name') ELSE g.accepted_name END AS name,
                   CASE WHEN a.operation_type='createDir' THEN 0 ELSE COALESCE(g.size,w.payload_size) END AS bytes
            FROM sync_namespace_acceptances a
            JOIN sync_operations_wal w ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id
                AND w.object_id=a.object_id AND w.source_stable_id=a.source_stable_id AND w.operation_type=a.operation_type
            LEFT JOIN sync_namespace_directory_creates d ON d.operation_id=a.operation_id AND d.vault_id=a.vault_id
                AND d.object_id=a.object_id AND d.stable_id=a.source_stable_id AND d.generation_id=w.generation
                AND (a.legacy_item_id IS NULL OR a.legacy_item_id=d.legacy_item_id)
            LEFT JOIN item_generations g ON g.generation_id=w.generation AND g.vault_id=w.vault_id AND g.object_id=w.object_id
            WHERE a.vault_id=? AND a.operation_type IN ('createFile','createDir')
                AND a.source_stable_id IS NOT NULL AND a.source_stable_id<>''
                AND a.state<>'cancelled' AND w.phase<>'cancelled'
        ),
        possible_edges AS (
            SELECT c.seq AS child, p.seq AS parent
            FROM sync_namespace_acceptance_dependencies dep
            JOIN eligible c ON c.seq=dep.sequence JOIN eligible p ON p.seq=dep.predecessor_sequence
            WHERE p.kind='createDir' AND p.object=c.parent AND p.seq<c.seq
              AND p.name IS NOT NULL AND p.name<>''
              AND c.created>=p.created
              AND ((p.phase IN ('prepared','committed','sending','failed','blocked') AND p.state<>'cancelled')
                   OR (p.phase='succeeded' AND p.state='confirmed' AND c.created<=p.updated))
        ),
        edges AS MATERIALIZED (
            SELECT child, MIN(parent) AS parent FROM possible_edges GROUP BY child HAVING COUNT(*)=1
        ),
        seeds(seq) AS (
            SELECT seq FROM eligible WHERE legacy IN (SELECT value FROM json_each(?))
        ),
        ancestors(seq) AS (
            SELECT seq FROM seeds
            UNION SELECT e.parent FROM ancestors a JOIN edges e ON e.child=a.seq
        ),
        roots(seq) AS (
            SELECT a.seq FROM ancestors a JOIN eligible r ON r.seq=a.seq
            WHERE r.kind='createDir' AND r.name IS NOT NULL AND r.name<>''
              AND NOT EXISTS (SELECT 1 FROM edges e WHERE e.child=a.seq)
        ),
        family(root, seq, depth) AS (
            SELECT seq,seq,0 FROM roots
            UNION ALL SELECT f.root,e.child,f.depth+1 FROM family f JOIN edges e ON e.parent=f.seq
        )
        SELECT f.root,f.depth,e.op,e.legacy,e.object,e.kind,e.state,e.phase,e.name,e.bytes
        FROM family f JOIN eligible e ON e.seq=f.seq ORDER BY f.root,e.seq;
        """
        let stmt = try SQLiteStatement(db: database.getHandle(), sql: sql)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(String(decoding: try JSONEncoder().encode(Array(byId.keys)), as: UTF8.self), at: 2)
        var families: [Int64: [SyncTransferRootMember]] = [:]
        while true {
            let step = stmt.step()
            if step == SQLiteStatement.doneCode { break }
            guard step == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Could not read durable transfer root projection")
            }
            let root = stmt.columnInt64(at: 0)
            let depth = Int(stmt.columnInt64(at: 1))
            let operationId = stmt.columnText(at: 2)
            let linked = stmt.columnOptionalText(at: 3).flatMap { byId[$0] }
            let object = stmt.columnText(at: 4)
            let kind: SyncActivityKind = stmt.columnText(at: 5) == "createDir" ? .createDirectory : .upload
            let activity = linked.flatMap { $0.fileId == object && $0.kind == kind ? $0 : nil }
            let phase: SyncActivityPhase
            if let activity { phase = activity.phase }
            else if stmt.columnText(at: 6) == "confirmed" && stmt.columnText(at: 7) == "succeeded" { phase = .completed }
            else {
                switch stmt.columnText(at: 7) {
                case "sending": phase = .running
                case "blocked", "failed": phase = .failed
                default: phase = .queued
                }
            }
            let name = stmt.columnOptionalText(at: 8) ?? activity?.displayName ?? ""
            families[root, default: []].append(SyncTransferRootMember(
                id: operationId, name: name, kind: kind, phase: phase,
                acceptedBytes: stmt.columnOptionalInt64(at: 9), depth: depth, activity: activity))
        }
        return families.keys.sorted().compactMap { key in
            guard let members = families[key], members.count > 1,
                  let root = members.first(where: { $0.depth == 0 }), !root.name.isEmpty,
                  members.contains(where: { $0.activity != nil }) else { return nil }
            return SyncTransferRootGroup(id: "\(vaultId.count):\(vaultId):\(root.id)", vaultId: vaultId,
                                         vaultName: vaultName, name: root.name, members: members)
        }
    }
}

extension SyncManager {
    public func transferRootGroups(vaultName: String, activityItems: [SyncActivityItem]) throws -> [SyncTransferRootGroup] {
        guard let db = service.syncDatabase, let vaultId = service.vaultId else { return [] }
        return try SyncTransferRootPresentation.read(database: db, vaultId: vaultId, vaultName: vaultName, activityItems: activityItems)
    }
}
