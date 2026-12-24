import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

struct CreateAcceptanceRetryContext {
    let objectId: String
    let payloadHash: String
    let size: Int64
}

enum CreateAcceptanceRetryScope {
    private static let key = "CloudDrive.sync.create-acceptance-retry"

    static func current() -> CreateAcceptanceRetryContext? {
        Thread.current.threadDictionary[key] as? CreateAcceptanceRetryContext
    }

    static func withContext<Result>(_ context: CreateAcceptanceRetryContext,
                                    _ action: () throws -> Result) rethrows -> Result {
        let values = Thread.current.threadDictionary
        let previous = values[key]
        values[key] = context
        defer {
            if let previous { values[key] = previous }
            else { values.removeObject(forKey: key) }
        }
        return try action()
    }
}

public enum CreateKeyConflict: Equatable, Sendable {
    case liveLegacyMetadata
    case livePendingOperation
    case liveSyncV2Item(status: String)
    case orphanedVFSIdentity(stableId: String)
}

public struct CreatedFileAcceptance {
    public let metadata: FileMetadata
    public let generationId: String
    public let operationId: String
    public let legacyItemId: String
    public let sourceStableId: String

    public init(metadata: FileMetadata, generationId: String, operationId: String,
                legacyItemId: String, sourceStableId: String) {
        self.metadata = metadata
        self.generationId = generationId
        self.operationId = operationId
        self.legacyItemId = legacyItemId
        self.sourceStableId = sourceStableId
    }
}

extension SyncService {
    /// Accept a normal newly created file through one durable, replayable plan.
    /// The acceptance is committed under the cross-process journal lease; the
    /// caller's cache presentation happens afterwards and the scheduler is woken
    /// once this method returns (never while the caller still holds the lease).
    public func acceptCreatedFile(
        payloadURL: URL,
        objectId: String,
        parentId: String,
        name: String,
        remotePath: String,
        size: Int64,
        acceptedModifiedAt: Date,
        isExcluded: Bool
    ) throws -> CreatedFileAcceptance {
        // Cancellation before admission must not create a new visible owner.
        // Do not sample cancellation after a journal accepts ownership.
        try Task.checkCancellation()
        guard let vaultId, syncDatabase != nil else {
            throw SyncError.operationFailed("Create acceptance requires a vault-scoped sync service")
        }
        guard let vfs = activeVFS else {
            throw SyncError.operationFailed("Create acceptance is waiting for its vault")
        }
        // Recovery runs before the retry can select its pending plan. Publish the
        // verified replacement context so an unavailable original source is not
        // mistaken for a dead acceptance and retired before this exact retry.
        let payloadHash = try CreateAcceptanceCoordinator.sha256Hex(of: payloadURL)
        let accepted = try CreateAcceptanceRetryScope.withContext(
            CreateAcceptanceRetryContext(objectId: objectId, payloadHash: payloadHash, size: size)
        ) {
            try withJournalCommit {
            // A retried save must reuse its own immutable plan instead of allocating
            // a second generation/operation/legacy identity for the same object.
            // Anything short of a byte-exact match fails closed.
            let pending = try queue.pendingCreateAcceptance(forObjectId: objectId)
            if pending == nil {
                if isExcluded,
                   let localOnly = try queue.localOnlyCreateAcceptance(forObjectId: objectId) {
                    try validateRetriedCreate(
                        localOnly, objectId: objectId, parentId: parentId, name: name,
                        remotePath: remotePath, payloadHash: payloadHash, size: size,
                        isEncrypted: vfs.isEncrypted, isExcluded: true)
                    guard let metadata = try metadataStore.getMetadataPersistent(fileId: objectId) else {
                        throw SyncError.operationFailed("Accepted local-only create is missing its metadata")
                    }
                    return CreatedFileAcceptance(
                        metadata: metadata, generationId: localOnly.generationId,
                        operationId: localOnly.operationId,
                        legacyItemId: localOnly.legacyItemId,
                        sourceStableId: localOnly.stableId)
                }
                if let completed = try completedCreateAcceptance(
                    objectId: objectId, parentId: parentId, name: name,
                    remotePath: remotePath, payloadHash: payloadHash, size: size) {
                    return completed
                }
            }
            var reusable = pending
            if let pending {
                do {
                    try validateRetriedCreate(
                        pending, objectId: objectId, parentId: parentId, name: name,
                        remotePath: remotePath, payloadHash: payloadHash, size: size,
                        isEncrypted: vfs.isEncrypted, isExcluded: isExcluded)
                } catch {
                    // Recovery may already have quarantined a journal that never
                    // published any owner. A same-key save with different bytes is
                    // allowed to retire that dead claim lazily, regardless of which
                    // outer FileProvider commit scope ran recovery first.
                    guard try canRetireUnanchoredCreateAcceptance(pending) else { throw error }
                    try queue.removeCommitEntry(id: pending.journalId)
                    try? queue.removeQuarantinedJournal(entryId: pending.journalId)
                    _ = createAcceptanceQuarantineLock.withLock {
                        quarantinedCreateAcceptances.remove(pending.acceptanceId)
                    }
                    reusable = nil
                }
            }
            let acceptance = try reusable ?? CreateAcceptanceCoordinator.makeAcceptance(
                vaultId: vaultId, objectId: objectId, parentId: parentId,
                name: name, size: size, acceptedModifiedAt: acceptedModifiedAt,
                sourceURL: payloadURL, targetPath: remotePath,
                vfsRemotePath: remotePath, metadataRemotePath: remotePath,
                isEncrypted: vfs.isEncrypted, isExcluded: isExcluded,
                knownPayloadHash: payloadHash)
            if reusable == nil {
                try Task.checkCancellation()
                try journalFaultInjector?(.createAcceptanceBeforeJournal)
            }
            let coordinator = try createAcceptanceCoordinator(vfs: vfs)
            let metadata = try coordinator.execute(
                acceptance, persistIfMissing: reusable == nil,
                replacementSourceURL: reusable == nil ? nil : payloadURL,
                retireSystemManagedStage: vfs.systemManagedLocalStorage) { stage in
                guard let injector = self.journalFaultInjector else { return }
                switch stage {
                case .journaled: try injector(.createAcceptanceJournaled)
                case .payloadPublished: try injector(.createAcceptancePayloadPublished)
                case .vfsRegistered: try injector(.createAcceptanceVFSRegistered)
                case .walPrepared: try injector(.createAcceptanceWALPrepared)
                case .legacyPrepared: try injector(.createAcceptanceLegacyPrepared)
                case .walActivated: try injector(.createAcceptanceWALActivated)
                }
            }
            return CreatedFileAcceptance(
                metadata: metadata, generationId: acceptance.generationId,
                operationId: acceptance.operationId,
                legacyItemId: acceptance.legacyItemId,
                sourceStableId: acceptance.stableId)
            }
        }
        scheduleDrainAfterCreateAcceptance()
        return accepted
    }

    /// Resolve the precise local version after system-managed storage drops
    /// its staging path. A clean remote item alone is insufficient: prove the
    /// current confirmed WAL generation belongs to this exact stable owner,
    /// and replay the original token from its immutable accepted metadata.
    public func matchesConfirmedLocalGeneration(_ token: String, metadata: FileMetadata,
                                                stableID: String) throws -> Bool {
        guard token.hasPrefix("local:"), !stableID.isEmpty, !metadata.isDirectory,
              metadata.syncStatus == .cloudOnly || metadata.syncStatus == .synced,
              let vaultId, let db = syncDatabase,
              let acceptedAt = metadata.localModifiedAt,
              ContentRevision.sameStrongETag(metadata.etag, metadata.remoteETag),
              !hasUnresolvedWALOperation(objectIds: [metadata.fileId]) else { return false }
        let q = try SQLiteStatement(db: db.getHandle(), sql: """
            SELECT g.payload_path,g.size,g.accepted_modified_at,g.etag_received,s.name,s.parent_id,s.remote_path,s.etag
            FROM sync_items s
            JOIN item_generations g ON g.generation_id=s.current_generation AND g.vault_id=s.vault_id AND g.object_id=s.object_id
            JOIN sync_operations_wal w ON w.vault_id=s.vault_id AND w.object_id=s.object_id AND w.generation=g.generation_id
            WHERE s.vault_id=? AND s.object_id=? AND s.sync_status='synced' AND s.is_directory=0
              AND g.is_dirty=0 AND g.confirmed_at IS NOT NULL
              AND w.phase='succeeded' AND w.operation_type IN ('createFile','modifyContent') AND w.source_stable_id=?
            LIMIT 2
            """)
        q.bindText(vaultId, at: 1)
        q.bindText(metadata.fileId, at: 2)
        q.bindText(stableID, at: 3)
        guard q.step() == SQLiteStatement.rowCode,
              let timestamp = q.columnOptionalDouble(at: 2), timestamp == acceptedAt.timeIntervalSince1970,
              q.columnInt64(at: 1) == metadata.size,
              ContentRevision.sameStrongETag(q.columnOptionalText(at: 3), metadata.etag),
              q.columnText(at: 4) == metadata.name,
              ((q.columnOptionalText(at: 5) ?? "ROOT") == metadata.parentId
                || (["ROOT", "/"].contains(metadata.parentId) && ["ROOT", "/"].contains(q.columnOptionalText(at: 5) ?? "ROOT"))),
              q.columnOptionalText(at: 6) == metadata.remotePath,
              ContentRevision.sameStrongETag(q.columnOptionalText(at: 7), metadata.etag) else { return false }
        var replay = metadata
        replay.localPath = q.columnText(at: 0)
        guard q.step() == SQLiteStatement.doneCode else { return false }
        return ContentRevision.localGenerationToken(metadata: replay, fallbackModifiedAt: nil) == token
    }

    /// A committed create must become uploadable promptly, but never while the
    /// caller still holds the cross-process commit lease (nested FileProvider
    /// saves); that outer caller schedules after its own lease closes.
    func scheduleDrainAfterCreateAcceptance() {
        let url = queue.persistenceURL.appendingPathExtension("commit.lock")
            .standardizedFileURL.resolvingSymlinksInPath()
        if Thread.current.threadDictionary["CloudDrive.sync.commit." + url.path] != nil { return }
        processSyncQueue()
    }

    /// O-07 delete semantics for excluded/local-only files: remove the durable owner
    /// and reclaim its content-addressed bytes once no other journal/local-only
    /// owner references them. Cache/VFS deletion stays in the FileProvider path.
    public func releaseLocalOnlyCreatePayload(objectId: String) throws {
        guard let db = syncDatabase, let vaultId else { return }
        let metadata = try metadataStore.getMetadataPersistent(fileId: objectId)
        try withJournalCommit {
            let shas = try queue.removeLocalOnlyCreatePayloadRows(objectId: objectId)
            // The local-only create path rejects a reused key on any metadata row.
            // Delete semantics must remove this mirror too, including a directory
            // prefix. Both FP delete/trash entry points call this method.
            if metadata?.isDirectory == true {
                try metadataStore.removeDirectoryMetadataPersistent(forDirectoryPrefix: objectId)
            } else {
                try metadataStore.removeMetadataPersistent(fileId: objectId)
            }
            guard !shas.isEmpty else { return }
            let protected: Set<String>
            do { protected = try queue.createAcceptancePayloadBasenames() }
            catch {
                Logger.shared.error(.sync, "Local-only payload cleanup skipped: ownership is unreadable: \(error.localizedDescription)")
                return
            }
            let committer = SyncGenerationCommitter(syncDatabase: db, vaultId: vaultId)
            for sha in Set(shas) {
                do {
                    try committer.deletePayloadIfUnreferenced(
                        sha: sha, vaultId: vaultId, protecting: protected)
                } catch {
                    Logger.shared.warning(.sync, "Local-only payload cleanup failed (sha=\(sha.prefix(12))…): \(error.localizedDescription)")
                }
            }
        }
    }

    /// Keep local-only ownership aligned with a successful local rename.
    public func relocateLocalOnlyCreatePayload(oldObjectId: String, newObjectId: String,
                                               newName: String, newParentId: String,
                                               newTargetPath: String) throws {
        try queue.relocateLocalOnlyCreatePayload(
            oldObjectId: oldObjectId, newObjectId: newObjectId, newName: newName,
            newParentId: newParentId, newTargetPath: newTargetPath)
    }

    /// True while this object still owns a pending (non-fork) create acceptance.
    /// The FileProvider uses it to distinguish a retried save from a real filename
    /// collision; identity matching itself stays inside `acceptCreatedFile`.
    public func hasPendingCreateAcceptance(objectId: String) throws -> Bool {
        try queue.pendingCreateAcceptance(forObjectId: objectId) != nil
    }

    /// Cross-store preflight before allocating a new acceptance journal.
    /// `deleted` sync_v2 rows are intentionally allowed so same-key recreate can proceed.
    public func inspectCreateKeyConflict(objectId: String) throws -> CreateKeyConflict? {
        if try metadataStore.getMetadataPersistent(fileId: objectId) != nil {
            return .liveLegacyMetadata
        }
        if hasPendingOperation(fileId: objectId) {
            return .livePendingOperation
        }
        if let db = syncDatabase, let vaultId {
            let stmt = try SQLiteStatement(db: try db.getHandle(), sql: """
                SELECT sync_status FROM sync_items
                WHERE vault_id = ? AND object_id = ? AND sync_status <> 'deleted'
                LIMIT 1;
                """)
            stmt.bindText(vaultId, at: 1)
            stmt.bindText(objectId, at: 2)
            let code = stmt.step()
            if code == SQLiteStatement.rowCode {
                return .liveSyncV2Item(status: stmt.columnText(at: 0))
            }
            guard code == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot inspect sync_v2 create key state (SQLite \(code))")
            }
        }
        if let vfs = activeVFS, let stableId = try vfs.orphanedItemIdentity(for: objectId) {
            return .orphanedVFSIdentity(stableId: stableId)
        }
        return nil
    }

    /// Safely auto-heal provably orphaned cross-store state for `objectId` when the
    /// caller holds `withJournalCommit` and has confirmed no live VFS row exists.
    /// Never touches live metadata, pending queue rows, active WAL rows, or dirty
    /// `localCommitted`/`sending`/`conflict` rows.
    @discardableResult
    public func healSafeCreateKeyDrift(objectId: String) throws -> Bool {
        let cleanStatuses: Set<String> = ["synced", "cloudOnly", "pendingDelete", "downloading"]
        guard try metadataStore.getMetadataPersistent(fileId: objectId) == nil,
              !hasPendingOperation(fileId: objectId) else {
            return false
        }
        var healed = false
        if let db = syncDatabase, let vaultId {
            let walStmt = try SQLiteStatement(db: try db.getHandle(), sql: """
                SELECT 1 FROM sync_operations_wal
                WHERE vault_id = ? AND object_id = ?
                  AND phase NOT IN ('succeeded', 'cancelled')
                LIMIT 1;
                """)
            walStmt.bindText(vaultId, at: 1)
            walStmt.bindText(objectId, at: 2)
            let walCode = walStmt.step()
            if walCode == SQLiteStatement.rowCode { return false }
            guard walCode == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot inspect active WAL operations for auto-heal (SQLite \(walCode))")
            }

            let stmt = try SQLiteStatement(db: try db.getHandle(), sql: """
                SELECT sync_status FROM sync_items
                WHERE vault_id = ? AND object_id = ? AND sync_status <> 'deleted'
                LIMIT 1;
                """)
            stmt.bindText(vaultId, at: 1)
            stmt.bindText(objectId, at: 2)
            let code = stmt.step()
            if code == SQLiteStatement.rowCode {
                let status = stmt.columnText(at: 0)
                guard cleanStatuses.contains(status) else { return false }
                try confirmExactRemoteDeletion(objectId: objectId)
                healed = true
                Logger.shared.info(.sync, "🧹 Reclaimed clean orphan sync_v2 row before create: vaultId=\(vaultId) objectId=\(objectId) prevStatus=\(status)")
            } else if code != SQLiteStatement.doneCode {
                throw SyncError.operationFailed("Cannot inspect sync_v2 state for auto-heal (SQLite \(code))")
            }
        }
        if let vfs = activeVFS, let stableId = try vfs.orphanedItemIdentity(for: objectId) {
            if try vfs.retireOrphanedItemIdentity(stableId: stableId, currentId: objectId) {
                healed = true
                Logger.shared.info(.sync, "🧹 Retired orphan VFS identity before create: objectId=\(objectId) stableId=\(stableId)")
            }
        }
        return healed
    }

    /// Every accepted identity that defines "the same create" must match exactly.
    private func validateRetriedCreate(
        _ acceptance: SyncCreateAcceptance, objectId: String, parentId: String,
        name: String, remotePath: String, payloadHash: String, size: Int64,
        isEncrypted: Bool, isExcluded: Bool
    ) throws {
        guard let vaultId,
              acceptance.vaultId == vaultId,
              acceptance.metadata.fileId == objectId,
              acceptance.metadata.parentId == parentId,
              acceptance.metadata.name == name,
              acceptance.targetPath == remotePath,
              acceptance.metadata.size == size,
              acceptance.payloadSHA256 == payloadHash,
              acceptance.isEncrypted == isEncrypted,
              acceptance.isExcluded == isExcluded else {
            throw SyncError.operationFailed("Pending create acceptance belongs to a different create")
        }
    }

    /// A save retried after its acceptance already completed (for example because
    /// journal recovery finished it) must return the same identities instead of
    /// allocating a second object for the same key. A live item with an exact
    /// accepted name/path/hash/size/parent match is reused; any other live item at
    /// that key is a real conflict and fails closed (a deleted/pendingDelete item
    /// returns nil so a genuine re-create can proceed).
    func completedCreateAcceptance(
        objectId: String, parentId: String, name: String, remotePath: String,
        payloadHash: String, size: Int64
    ) throws -> CreatedFileAcceptance? {
        guard let db = syncDatabase, let vaultId else { return nil }
        let statement = try SQLiteStatement(db: try db.getHandle(), sql: """
            SELECT w.operation_id, w.generation, w.source_stable_id, w.target_path,
                   w.payload_hash, w.payload_size, s.name, s.parent_id, s.sync_status
            FROM sync_operations_wal w
            JOIN sync_items s ON s.vault_id = w.vault_id AND s.object_id = w.object_id
            WHERE w.vault_id = ? AND w.object_id = ? AND w.operation_type = 'createFile'
              AND w.create_acceptance_id IS NOT NULL
              AND w.generation = s.current_generation
              AND s.sync_status NOT IN ('deleted', 'pendingDelete')
              AND w.phase NOT IN ('failed', 'cancelled')
            ORDER BY w.created_at DESC, w.rowid DESC LIMIT 2;
            """)
        statement.bindText(vaultId, at: 1)
        statement.bindText(objectId, at: 2)
        var rows: [(operationId: String, generation: String, stableId: String?,
                    targetPath: String, hash: String?, size: Int64,
                    name: String, parentId: String?, status: String)] = []
        while true {
            let code = statement.step()
            if code == SQLiteStatement.doneCode { break }
            guard code == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Cannot read completed create acceptance (SQLite \(code))")
            }
            rows.append((statement.columnText(at: 0), statement.columnText(at: 1),
                         statement.columnOptionalText(at: 2), statement.columnText(at: 3),
                         statement.columnOptionalText(at: 4), statement.columnInt64(at: 5),
                         statement.columnText(at: 6), statement.columnOptionalText(at: 7),
                         statement.columnText(at: 8)))
        }
        guard rows.count <= 1 else {
            throw SyncError.operationFailed("Multiple accepted creates own one object key")
        }
        guard let row = rows.first else { return nil }
        guard row.status != "deleted", row.status != "pendingDelete" else { return nil }
        let normalizedParent = ["ROOT", "/", ""].contains(parentId) ? nil : parentId
        guard row.name == name, row.targetPath == remotePath,
              row.hash == payloadHash, row.size == size,
              row.parentId == normalizedParent else {
            throw SyncError.operationFailed("Accepted create for this object does not match this save")
        }
        guard let metadata = try metadataStore.getMetadataPersistent(fileId: objectId) else {
            throw SyncError.operationFailed("Accepted create is missing its live metadata")
        }
        return CreatedFileAcceptance(
            metadata: metadata, generationId: row.generation,
            operationId: row.operationId,
            legacyItemId: try queue.legacyItemId(forWALOperation: row.operationId) ?? "",
            sourceStableId: row.stableId ?? "")
    }

    /// A journal that failed before publishing any VFS/track owner can be retired
    /// instead of wedging one object key forever. Once any owner exists, recovery
    /// must remain fail-closed and quarantine rather than discard accepted work.
    func canRetireUnanchoredCreateAcceptance(_ acceptance: SyncCreateAcceptance,
                                           vfsDatabase: VFSDatabase? = nil) throws -> Bool {
        if let vfsDatabase {
            if try vfsDatabase.hasCreateAcceptanceAnchor(
                token: acceptance.acceptanceId,
                objectId: acceptance.metadata.fileId,
                stableId: acceptance.stableId) {
                return false
            }
        } else if let vfs = activeVFS,
           try vfs.hasCreateAcceptanceAnchor(
            acceptanceId: acceptance.acceptanceId,
            objectId: acceptance.metadata.fileId,
            stableId: acceptance.stableId) {
            return false
        }
        if let db = syncDatabase {
            let statement = try SQLiteStatement(db: try db.getHandle(), sql: """
                SELECT 1 FROM sync_operations_wal
                WHERE operation_id = ? OR create_acceptance_id = ? LIMIT 1;
                """)
            statement.bindText(acceptance.operationId, at: 1)
            statement.bindText(acceptance.acceptanceId, at: 2)
            let code = statement.step()
            if code == SQLiteStatement.rowCode { return false }
            guard code == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot inspect create acceptance WAL ownership")
            }
        }
        let handle = try queue.conn.getHandle()
        let queueStatement = try SQLiteStatement(db: handle, sql: """
            SELECT 1 FROM sync_queue
            WHERE id = ? OR create_acceptance_id = ? LIMIT 1;
            """)
        queueStatement.bindText(acceptance.legacyItemId, at: 1)
        queueStatement.bindText(acceptance.acceptanceId, at: 2)
        let queueCode = queueStatement.step()
        if queueCode == SQLiteStatement.rowCode { return false }
        guard queueCode == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Cannot inspect create acceptance legacy ownership")
        }
        let localOnly = try SQLiteStatement(db: handle, sql: """
            SELECT 1 FROM sync_local_only_payloads
            WHERE object_id = ? OR operation_id = ? LIMIT 1;
            """)
        localOnly.bindText(acceptance.metadata.fileId, at: 1)
        localOnly.bindText(acceptance.operationId, at: 2)
        let localCode = localOnly.step()
        if localCode == SQLiteStatement.rowCode { return false }
        guard localCode == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Cannot inspect local-only create ownership")
        }
        return true
    }

    func replayCreateAcceptance(_ acceptance: SyncCreateAcceptance) throws -> FileMetadata {
        guard let vfs = activeVFS else {
            throw SyncError.operationFailed("Create acceptance is waiting for its vault")
        }
        guard vfs.isEncrypted == acceptance.isEncrypted else {
            throw SyncError.operationFailed("Create acceptance is waiting for its original vault mode")
        }
        return try createAcceptanceCoordinator(vfs: vfs).execute(
            acceptance, persistIfMissing: false)
    }

    func createAcceptanceCoordinator(
        vfs: any SyncVaultAccess
    ) throws -> CreateAcceptanceCoordinator {
        guard let vaultId, let syncDatabase,
              vfs.vaultId == nil || vfs.vaultId == vaultId else {
            throw SyncError.operationFailed("Create acceptance vault identity mismatch")
        }
        return CreateAcceptanceCoordinator(
            syncDatabase: syncDatabase, vaultId: vaultId,
            metadataStore: metadataStore, queue: queue,
            registerVFS: { metadata, stableId, token in
                try vfs.registerCreateAcceptanceForSync(
                    metadata, expectedStableId: stableId,
                    acceptanceToken: token)
            })
    }
}
