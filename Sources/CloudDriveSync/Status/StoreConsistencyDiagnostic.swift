import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

public enum StoreConsistencyIssueKind: String, Sendable, Equatable {
    case orphanedVFSIdentity
    case orphanedAcceptanceToken
    case syncItemMissingVFS
    case quarantinedJournal
    case orphanMetadataWithoutVFS

    public var displayTitle: String {
        switch self {
        case .orphanedVFSIdentity: return "孤立 VFS 身份映射"
        case .orphanedAcceptanceToken: return "残留创建受理占位"
        case .syncItemMissingVFS: return "sync_v2 行缺失 VFS 记录"
        case .quarantinedJournal: return "已隔离创建受理日志"
        case .orphanMetadataWithoutVFS: return "残留旧元数据镜像"
        }
    }
}

public struct StoreConsistencyIssue: Identifiable, Equatable, Sendable {
    public let id: String
    public let kind: StoreConsistencyIssueKind
    public let objectId: String
    public let name: String?
    public let entryId: String?
    public let detail: String
    public let safeToRepair: Bool

    public init(id: String, kind: StoreConsistencyIssueKind, objectId: String,
                name: String? = nil, entryId: String? = nil,
                detail: String, safeToRepair: Bool) {
        self.id = id
        self.kind = kind
        self.objectId = objectId
        self.name = name
        self.entryId = entryId
        self.detail = detail
        self.safeToRepair = safeToRepair
    }
}

public struct StoreConsistencyReport: Sendable {
    public let vaultId: String
    public let scannedAt: Date
    public let issues: [StoreConsistencyIssue]

    public var repairableCount: Int { issues.filter(\.safeToRepair).count }
    public var manualReviewCount: Int { issues.filter { !$0.safeToRepair }.count }
}

public struct StoreConsistencyRepairResult: Sendable {
    public let backupDirectory: URL
    public let repairedIdentities: Int
    public let repairedTokens: Int
    public let repairedSyncItems: Int
    public let repairedJournals: Int
    public let repairedMetadata: Int
    public let errors: [String]

    public var totalRepaired: Int {
        repairedIdentities + repairedTokens + repairedSyncItems + repairedJournals + repairedMetadata
    }
}

public enum StoreConsistencyDiagnosticError: LocalizedError, Equatable, Sendable {
    case vfsNotInitialized(vaultId: String)
    case vfsVaultMismatch(vaultId: String)
    case vfsAppearsEmptyOrRebuilt(vaultId: String, syncItemCount: Int, metadataCount: Int)

    public var errorDescription: String? {
        switch self {
        case .vfsNotInitialized:
            return "The VFS database has not been initialized (files/directories tables missing). Mount or unlock the vault before scanning or repairing it."
        case .vfsVaultMismatch:
            return "The VFS database belongs to a different vault. The scan or repair was stopped to protect data."
        case .vfsAppearsEmptyOrRebuilt(_, let syncItemCount, let metadataCount):
            return "The VFS database is empty, but sync records remain (sync_v2=\(syncItemCount), metadata=\(metadataCount)). The scan or repair was stopped to prevent incorrect deletion."
        }
    }
}

/// Read-only scanner and backup-first safe repair tool across `vfs.db`,
/// `sync_v2.db`, `sync_commit_journal`, and legacy metadata.
/// Runs inside CloudDrive (or tests) where App Group storage is accessible.
public enum StoreConsistencyDiagnostic {
    private static let cleanSyncStatuses: Set<String> = ["synced", "cloudOnly", "pendingDelete", "downloading"]

    private static func validateReadiness(
        vaultId: String,
        syncManager: SyncManager,
        vfsDatabase: VFSDatabase,
        allMeta: [FileMetadata]
    ) throws {
        guard try vfsDatabase.hasCoreTables() else {
            throw StoreConsistencyDiagnosticError.vfsNotInitialized(vaultId: vaultId)
        }
        guard let info = try vfsDatabase.getVaultInfo(), info.vaultId == vaultId else {
            throw StoreConsistencyDiagnosticError.vfsVaultMismatch(vaultId: vaultId)
        }
        let liveNonRoot = try vfsDatabase.liveNonRootItemCount()
        if liveNonRoot == 0 {
            var activeSyncItems = 0
            if let db = syncManager.service.syncDatabase {
                let stmt = try SQLiteStatement(db: try db.getHandle(), sql: """
                    SELECT COUNT(*) FROM sync_items
                    WHERE vault_id = ? AND sync_status <> 'deleted' AND object_id <> 'ROOT';
                    """)
                stmt.bindText(vaultId, at: 1)
                guard stmt.step() == SQLiteStatement.rowCode else {
                    throw SyncError.operationFailed("Cannot inspect sync_items count for VFS readiness")
                }
                activeSyncItems = Int(stmt.columnInt64(at: 0))
                // 仅「活跃 sync_v2 行 + 存在变更历史」才构成重建证据：刚初始化、
                // 尚未发生任何变更的 vfs.db 配合先行落库的 synced 行是正常挂载流程
                // （mount → 枚举落库 → 首次扫描），不得误判为重建而拒绝扫描。
                // 变更日志为空时 VFS 空 = 全新保险库，放行交由漂移检测分类。
                let changeLogStmt = try SQLiteStatement(db: try db.getHandle(), sql: """
                    SELECT COUNT(*) FROM sync_change_log
                    WHERE vault_id = ? AND object_id <> 'ROOT';
                    """)
                changeLogStmt.bindText(vaultId, at: 1)
                guard changeLogStmt.step() == SQLiteStatement.rowCode else {
                    throw SyncError.operationFailed("Cannot inspect sync_change_log count for VFS readiness")
                }
                let changeLogEntries = Int(changeLogStmt.columnInt64(at: 0))
                let activeMetadata = allMeta.filter { $0.fileId != "ROOT" }.count
                if (activeSyncItems > 0 || activeMetadata > 0) && changeLogEntries > 0 {
                    throw StoreConsistencyDiagnosticError.vfsAppearsEmptyOrRebuilt(
                        vaultId: vaultId, syncItemCount: activeSyncItems, metadataCount: activeMetadata)
                }
            }
        }
    }

    public static func scan(
        vaultId: String,
        syncManager: SyncManager,
        vfsDatabase: VFSDatabase
    ) throws -> StoreConsistencyReport {
        let queuedFileIds = Set((try syncManager.service.queue.allItemsPersistent()).map(\.operation.fileId))
        let allMeta = try syncManager.service.metadataStore.getAllMetadataPersistent()
        try validateReadiness(vaultId: vaultId, syncManager: syncManager, vfsDatabase: vfsDatabase, allMeta: allMeta)
        var issues: [StoreConsistencyIssue] = []
        let liveIDs=try vfsDatabase.liveItemIDs()

        // 1. Orphaned item_identities (current_id != NULL, absent from files & directories)
        for orphan in try vfsDatabase.orphanedItemIdentities() {
            issues.append(StoreConsistencyIssue(
                id: "identity:\(orphan.stableId):\(orphan.currentId)",
                kind: .orphanedVFSIdentity,
                objectId: orphan.currentId,
                detail: "stable_id=\(orphan.stableId) still references a missing file or folder",
                safeToRepair: true
            ))
        }

        // 2. Orphaned create_acceptance_tokens
        for token in try vfsDatabase.orphanedCreateAcceptanceTokens() {
            issues.append(StoreConsistencyIssue(
                id: "token:\(token.token)",
                kind: .orphanedAcceptanceToken,
                objectId: token.objectId,
                detail: "token=\(token.token) belongs to a missing object and can safely be reclaimed",
                safeToRepair: true
            ))
        }

        // 3. sync_v2.db non-deleted sync_items absent from vfs.db
        if let db = syncManager.service.syncDatabase {
            let stmt = try SQLiteStatement(db: try db.getHandle(), sql: """
                SELECT object_id, name, sync_status FROM sync_items
                WHERE vault_id = ? AND sync_status <> 'deleted';
                """)
            stmt.bindText(vaultId, at: 1)
            while true {
                let code = stmt.step()
                if code == SQLiteStatement.doneCode { break }
                guard code == SQLiteStatement.rowCode else {
                    throw SyncError.operationFailed("Cannot scan sync_items (SQLite \(code))")
                }
                let objectId = stmt.columnText(at: 0)
                let name = stmt.columnText(at: 1)
                let status = stmt.columnText(at: 2)
                if !liveIDs.contains(objectId), try !vfsDatabase.hasLiveItem(id: objectId) {
                    let hasPendingQueue = syncManager.hasPendingOperation(fileId: objectId)
                    let hasActiveWAL = syncManager.hasUnresolvedWALOperation(objectIds: [objectId])
                    let isClean = cleanSyncStatuses.contains(status) && !hasPendingQueue && !hasActiveWAL
                    let detail: String
                    if isClean {
                        detail = "sync_status=\(status); VFS record is missing and there is no active queue/WAL. Safe to mark deleted."
                    } else if hasPendingQueue || hasActiveWAL {
                        detail = "sync_status=\(status); pending queue or WAL work remains. Do not automatically mark deleted."
                    } else {
                        detail = "sync_status=\(status); may contain pending edits. Inspect the original file before proceeding."
                    }
                    issues.append(StoreConsistencyIssue(
                        id: "syncv2:\(objectId)",
                        kind: .syncItemMissingVFS,
                        objectId: objectId,
                        name: name,
                        detail: detail,
                        safeToRepair: isClean
                    ))
                }
            }
        }

        // 4. Persisted quarantined journals + live journal entries (fail closed on read error)
        let quarantinedRecords = try syncManager.service.queue.allQuarantinedJournals()
        let journalContents = try syncManager.service.queue.commitJournalContents()
        let journalById = Dictionary(journalContents.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        var seenEntries = Set<String>()
        for record in quarantinedRecords {
            seenEntries.insert(record.entryId)
            let safe: Bool
            if let entry = journalById[record.entryId], let acceptance = entry.createAcceptance {
                safe = try syncManager.service.canRetireUnanchoredCreateAcceptance(acceptance, vfsDatabase: vfsDatabase)
            } else if journalById[record.entryId] == nil && !journalContents.malformedEntryIDs.contains(record.entryId) {
                safe = true
            } else {
                safe = false
            }
            issues.append(StoreConsistencyIssue(
                id: "journal:\(record.entryId)",
                kind: .quarantinedJournal,
                objectId: record.objectId ?? record.acceptanceId,
                name: record.name,
                entryId: record.entryId,
                detail: record.reason,
                safeToRepair: safe
            ))
        }
        // Include malformed create journals not yet recorded in sync_quarantined_journals
        for malformed in journalContents.malformedEntryIDs where malformed.hasPrefix("createAcceptance:") && !seenEntries.contains(malformed) {
            issues.append(StoreConsistencyIssue(
                id: "journal:\(malformed)",
                kind: .quarantinedJournal,
                objectId: malformed,
                entryId: malformed,
                detail: "Corrupted creation journal (back up before manual removal)",
                safeToRepair: false
            ))
        }

        // 5. Clean legacy metadata rows absent from vfs.db, sync_queue, and active WAL
        for meta in allMeta where !queuedFileIds.contains(meta.fileId) && !liveIDs.contains(meta.fileId) {
            guard !meta.syncStatus.protectsLocalChanges, meta.syncStatus != .localOnly else { continue }
            guard try !vfsDatabase.hasLiveItem(id:meta.fileId),
                  !syncManager.hasUnresolvedWALOperation(objectIds: [meta.fileId]) else { continue }
            if try !vfsDatabase.hasLiveItem(id: meta.fileId) {
                issues.append(StoreConsistencyIssue(
                    id: "meta:\(meta.fileId)",
                    kind: .orphanMetadataWithoutVFS,
                    objectId: meta.fileId,
                    name: meta.name,
                    detail: "Legacy metadata status=\(meta.syncStatus.rawValue); no queue/WAL entry and the VFS record is missing",
                    safeToRepair: true
                ))
            }
        }

        return StoreConsistencyReport(vaultId: vaultId, scannedAt: Date(), issues: issues)
    }

    public static func repairSafeIssues(
        vaultId: String,
        syncManager: SyncManager,
        vfsDatabase: VFSDatabase,
        backupRoot: URL? = nil
    ) throws -> StoreConsistencyRepairResult {
        var repairedIdentities = 0
        var repairedTokens = 0
        var repairedSyncItems = 0
        var repairedJournals = 0
        var repairedMetadata = 0
        var errors: [String] = []
        var backupDir: URL!

        try syncManager.withJournalCommit {
            // Read and validate all authoritative stores BEFORE taking backup or mutating anything.
            let queuedFileIds = Set((try syncManager.service.queue.allItemsPersistent()).map(\.operation.fileId))
            let allMeta = try syncManager.service.metadataStore.getAllMetadataPersistent()
            try validateReadiness(vaultId: vaultId, syncManager: syncManager, vfsDatabase: vfsDatabase, allMeta: allMeta)
            let quarantinedRecords = try syncManager.service.queue.allQuarantinedJournals()
            let journalContents = try syncManager.service.queue.commitJournalContents()
            let journalById = Dictionary(journalContents.entries.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let orphanIdentities = try vfsDatabase.orphanedItemIdentities()
            let orphanTokens = try vfsDatabase.orphanedCreateAcceptanceTokens()
            let liveIDs=try vfsDatabase.liveItemIDs()
            var syncCandidates: [String] = []
            if let db = syncManager.service.syncDatabase {
                let stmt = try SQLiteStatement(db: try db.getHandle(), sql: """
                    SELECT object_id, sync_status FROM sync_items
                    WHERE vault_id = ? AND sync_status IN ('synced','cloudOnly','pendingDelete','downloading');
                    """)
                stmt.bindText(vaultId, at: 1)
                while true {
                    let code = stmt.step()
                    if code == SQLiteStatement.doneCode { break }
                    guard code == SQLiteStatement.rowCode else {
                        throw SyncError.operationFailed("Cannot scan sync_items for repair (SQLite \(code))")
                    }
                    syncCandidates.append(stmt.columnText(at: 0))
                }
            }

            backupDir = try backupDatabases(vaultId: vaultId, syncManager: syncManager, vfsDatabase: vfsDatabase, backupRoot: backupRoot)

            for orphan in orphanIdentities {
                do {
                    if try vfsDatabase.retireOrphanedItemIdentity(stableId: orphan.stableId, currentId: orphan.currentId) {
                        repairedIdentities += 1
                    }
                } catch {
                    errors.append("Failed to retire identity \(orphan.currentId): \(error.localizedDescription)")
                }
            }

            for token in orphanTokens {
                do {
                    if try vfsDatabase.retireOrphanedCreateAcceptanceToken(token: token.token, stableId: token.stableId, objectId: token.objectId) {
                        repairedTokens += 1
                    }
                } catch {
                    errors.append("Failed to reclaim token \(token.objectId): \(error.localizedDescription)")
                }
            }

            for objectId in syncCandidates where !liveIDs.contains(objectId) {
                do {
                    guard try !vfsDatabase.hasLiveItem(id: objectId),
                          !syncManager.hasPendingOperation(fileId: objectId),
                          !syncManager.hasUnresolvedWALOperation(objectIds: [objectId]) else { continue }
                    try syncManager.confirmExactRemoteDeletion(objectId: objectId)
                    repairedSyncItems += 1
                } catch {
                    errors.append("Failed to mark sync_v2 deleted \(objectId): \(error.localizedDescription)")
                }
            }

            for record in quarantinedRecords {
                do {
                    if let entry = journalById[record.entryId], let acceptance = entry.createAcceptance {
                        if try syncManager.service.canRetireUnanchoredCreateAcceptance(acceptance, vfsDatabase: vfsDatabase) {
                            try syncManager.service.queue.removeCommitEntry(id: record.entryId)
                            do {
                                try syncManager.service.queue.removeQuarantinedJournal(entryId: record.entryId)
                            } catch {
                                Logger.shared.warning(.sync, "Cannot clear quarantined journal record \(record.entryId): \(error.localizedDescription)")
                            }
                            syncManager.service.createAcceptanceQuarantineLock.withLock {
                                _ = syncManager.service.quarantinedCreateAcceptances.remove(record.acceptanceId)
                            }
                            repairedJournals += 1
                        }
                    } else if journalById[record.entryId] == nil && !journalContents.malformedEntryIDs.contains(record.entryId) {
                        try syncManager.service.queue.removeQuarantinedJournal(entryId: record.entryId)
                        syncManager.service.createAcceptanceQuarantineLock.withLock {
                            _ = syncManager.service.quarantinedCreateAcceptances.remove(record.acceptanceId)
                        }
                        repairedJournals += 1
                    }
                } catch {
                    errors.append("Failed to remove quarantined journal \(record.acceptanceId): \(error.localizedDescription)")
                }
            }

            for meta in allMeta where !queuedFileIds.contains(meta.fileId) && !liveIDs.contains(meta.fileId) {
                guard !meta.syncStatus.protectsLocalChanges, meta.syncStatus != .localOnly else { continue }
                do {
                    guard try !vfsDatabase.hasLiveItem(id: meta.fileId),
                          !syncManager.hasUnresolvedWALOperation(objectIds: [meta.fileId]) else { continue }
                    try syncManager.service.metadataStore.removeMetadataPersistent(fileId: meta.fileId)
                    repairedMetadata += 1
                } catch {
                    errors.append("Failed to clean legacy metadata \(meta.fileId): \(error.localizedDescription)")
                }
            }
        }

        return StoreConsistencyRepairResult(
            backupDirectory: backupDir,
            repairedIdentities: repairedIdentities,
            repairedTokens: repairedTokens,
            repairedSyncItems: repairedSyncItems,
            repairedJournals: repairedJournals,
            repairedMetadata: repairedMetadata,
            errors: errors
        )
    }

    /// Explicitly remove one quarantined journal entry after taking a full DB backup.
    /// Fails closed if any WAL or legacy queue row is still gated on this acceptance.
    @discardableResult
    public static func retireQuarantinedJournal(
        entryId: String,
        vaultId: String,
        syncManager: SyncManager,
        vfsDatabase: VFSDatabase,
        backupRoot: URL? = nil
    ) throws -> URL {
        let prefix = "createAcceptance:"
        // A completion receipt is the sole proof that an upload already
        // committed. Deleting it could re-enable a duplicate PUT or discard
        // the only durable result; only the verified recovery worker may
        // archive it.
        guard entryId.hasPrefix(prefix) else {
            throw SyncError.operationFailed("Completion receipts require verified recovery; manual removal is not permitted")
        }
        let acceptanceId = String(entryId.dropFirst(prefix.count))
        var backupDir: URL!
        try syncManager.withJournalCommit {
            try assertNoGatedRows(acceptanceId: acceptanceId, vaultId: vaultId, syncManager: syncManager)
            backupDir = try backupDatabases(vaultId: vaultId, syncManager: syncManager, vfsDatabase: vfsDatabase, backupRoot: backupRoot)
            try syncManager.service.queue.removeCommitEntry(id: entryId)
            try? syncManager.service.queue.removeQuarantinedJournal(entryId: entryId)
            syncManager.service.createAcceptanceQuarantineLock.withLock {
                _ = syncManager.service.quarantinedCreateAcceptances.remove(acceptanceId)
            }
        }
        return backupDir
    }

    private static func assertNoGatedRows(acceptanceId: String, vaultId: String, syncManager: SyncManager) throws {
        if let db = syncManager.service.syncDatabase {
            let stmt = try SQLiteStatement(db: try db.getHandle(), sql: """
                SELECT 1 FROM sync_operations_wal
                WHERE vault_id = ? AND create_acceptance_id = ?
                  AND phase NOT IN ('succeeded', 'cancelled')
                LIMIT 1;
                """)
            stmt.bindText(vaultId, at: 1)
            stmt.bindText(acceptanceId, at: 2)
            let code = stmt.step()
            if code == SQLiteStatement.rowCode {
                throw SyncError.operationFailed("Quarantined journal is still referenced by an active sync_v2 WAL (create_acceptance_id=\(acceptanceId)); refusing removal")
            }
            guard code == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot verify WAL references (SQLite \(code))")
            }
        }
        let qStmt = try SQLiteStatement(db: try syncManager.service.queue.conn.getHandle(), sql: """
            SELECT 1 FROM sync_queue
            WHERE create_acceptance_id = ? AND create_acceptance_ready = 0
            LIMIT 1;
            """)
        qStmt.bindText(acceptanceId, at: 1)
        let qCode = qStmt.step()
        if qCode == SQLiteStatement.rowCode {
            throw SyncError.operationFailed("Quarantined journal is still blocking a pending queue item (create_acceptance_id=\(acceptanceId)); refusing removal")
        }
        guard qCode == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Cannot verify queue references (SQLite \(qCode))")
        }
    }

    private static func backupDatabases(
        vaultId: String,
        syncManager: SyncManager,
        vfsDatabase: VFSDatabase,
        backupRoot: URL?
    ) throws -> URL {
        // Best-effort passive WAL checkpoint under the commit lease before copying.
        try? vfsDatabase.connection.execute(sql: "PRAGMA wal_checkpoint(PASSIVE);")
        try? syncManager.service.syncDatabase?.execute(sql: "PRAGMA wal_checkpoint(PASSIVE);")
        try? syncManager.service.queue.conn.execute(sql: "PRAGMA wal_checkpoint(PASSIVE);")

        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd-HHmmss"
        let root = backupRoot ?? CloudDrivePaths.vaultDirectory(for: vaultId).appendingPathComponent("DiagnosticBackups")
        let backupDir = root.appendingPathComponent("\(formatter.string(from: Date()))-\(UUID().uuidString.prefix(6))")
        let fm = FileManager.default
        try fm.createDirectory(at: backupDir, withIntermediateDirectories: true)

        var sources: [URL] = [vfsDatabase.dbPath, syncManager.service.queue.persistenceURL]
        if let syncDB = syncManager.service.syncDatabase {
            sources.append(syncDB.dbPath)
        }
        for source in sources {
            for suffix in ["", "-wal", "-shm"] {
                let candidate = URL(fileURLWithPath: source.path + suffix)
                guard fm.fileExists(atPath: candidate.path) else { continue }
                let dest = backupDir.appendingPathComponent(candidate.lastPathComponent)
                try fm.copyItem(at: candidate, to: dest)
            }
        }
        pruneOldBackups(in: root, keeping: 10)
        return backupDir
    }

    private static func pruneOldBackups(in root: URL, keeping limit: Int) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: root, includingPropertiesForKeys: [.creationDateKey],
            options: [.skipsHiddenFiles]
        ), entries.count > limit else { return }
        let sorted = entries.sorted { lhs, rhs in
            let lDate = (try? lhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            let rDate = (try? rhs.resourceValues(forKeys: [.creationDateKey]).creationDate) ?? .distantPast
            if lDate != rDate { return lDate > rDate }
            return lhs.lastPathComponent > rhs.lastPathComponent
        }
        for obsolete in sorted.dropFirst(limit) {
            try? fm.removeItem(at: obsolete)
        }
    }
}

public extension SyncManager {
    /// Inspect only existing persisted state; never instantiate or reconcile a vault.
    func diagnosticPendingObjects() throws -> Set<String> {
        guard let id = vaultId, let db = service.syncDatabase else { throw StorageError.notConfigured }
        var ids = Set(try service.queue.allItemsPersistent().map(\.operation.fileId))
        let stmt = try SQLiteStatement(db: try db.getHandle(), sql: "SELECT object_id FROM sync_operations_wal WHERE vault_id = ? AND phase NOT IN ('succeeded','cancelled');")
        stmt.bindText(id, at: 1)
        while true {
            let rc = stmt.step()
            if rc == SQLiteStatement.doneCode { return ids }
            guard rc == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect diagnostic pending operations") }
            ids.insert(stmt.columnText(at: 0))
        }
    }
}
