import Foundation
import CloudDriveContracts
import CloudDrivePersistence

struct SyncCreateLineageRecord {
    let originOperationId: String
    let originObjectId: String
    let originGenerationId: String?
    let originSourceStableId: String?
    let forkAcceptanceId: String
    let forkOperationId: String
    let forkObjectId: String
}

extension OfflineSyncQueue {
    func createAcceptanceEntry(id: String) throws -> SyncCommitEntry? {
        let contents = try commitJournalContents()
        let journalId = id.hasPrefix("createAcceptance:") ? id : "createAcceptance:\(id)"
        if contents.malformedEntryIDs.contains(journalId) {
            throw SyncError.operationFailed("Corrupted create acceptance journal")
        }
        guard let entry = contents.entries.first(where: { $0.id == journalId }) else { return nil }
        guard entry.kind == .createAcceptance, entry.createAcceptance != nil else {
            throw SyncError.operationFailed("Invalid create acceptance journal")
        }
        return entry
    }

    func createAcceptanceEntry(forOriginOperationId originOperationId: String) throws -> SyncCommitEntry? {
        let contents = try commitJournalContents()
        for malformed in contents.malformedEntryIDs where malformed.hasPrefix("createAcceptance:") {
            throw SyncError.operationFailed("Corrupted create acceptance journal: \(malformed)")
        }
        let matches = contents.entries.filter {
            $0.kind == .createAcceptance && $0.createAcceptance?.origin?.operationId == originOperationId
        }
        guard matches.count <= 1 else {
            throw SyncError.operationFailed("Multiple create acceptances claim one origin operation")
        }
        return matches.first
    }

    /// Exactly one still-pending *normal* (non-fork) create acceptance for an
    /// object key, or nil. More than one is ambiguous and fails closed: a second
    /// acceptance for the same object must never be allocated on a guess.
    func pendingCreateAcceptance(forObjectId objectId: String) throws -> SyncCreateAcceptance? {
        try createAcceptancePayloadBasenames() // malformed create journals fail closed first
        let contents = try commitJournalContents()
        var match: SyncCreateAcceptance?
        for entry in contents.entries where entry.kind == .createAcceptance {
            guard let acceptance = entry.createAcceptance else {
                throw SyncError.operationFailed("Invalid create acceptance journal")
            }
            guard acceptance.origin == nil, acceptance.metadata.fileId == objectId else { continue }
            guard match == nil else {
                throw SyncError.operationFailed("Multiple pending create acceptances own one object")
            }
            match = acceptance
        }
        return match
    }

    /// Basenames referenced by journal-first creates are protected before their
    /// generation/legacy metadata rows exist. Malformed create journals fail the
    /// complete janitor pass closed instead of exposing bytes to orphan cleanup.
    /// Local-only (excluded) creates have no generation/WAL row, so their durable
    /// owner is `sync_local_only_payloads` (written before journal retirement).
    func createAcceptancePayloadBasenames() throws -> Set<String> {
        let contents = try commitJournalContents()
        for malformed in contents.malformedEntryIDs where malformed.hasPrefix("createAcceptance:") {
            throw SyncError.operationFailed("Cannot prove payload ownership for malformed create journal: \(malformed)")
        }
        var result = Set<String>()
        for entry in contents.entries where entry.kind == .createAcceptance {
            guard let acceptance = entry.createAcceptance else {
                throw SyncError.operationFailed("Invalid create acceptance payload journal")
            }
            for path in [acceptance.payloadSourcePath, acceptance.payloadTemporaryPath, acceptance.payloadPath] where !path.isEmpty {
                result.insert(URL(fileURLWithPath: path).lastPathComponent)
            }
        }
        result.formUnion(try localOnlyPayloadBasenames())
        return result
    }

    /// Durable payload owner for local-only (excluded) creates: they intentionally
    /// write no generation/WAL row, so without this table a cache-publication
    /// failure could let the janitor delete the only accepted copy. The accepted
    /// identities are also stored so a retried save can reuse them.
    func registerLocalOnlyCreatePayload(_ acceptance: SyncCreateAcceptance) throws {
        guard acceptance.isExcluded else { return }
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            let handle = try conn.getHandle()
            let id = "localOnly:\(acceptance.acceptanceId)"
            let existing = try SQLiteStatement(db: handle, sql: """
                SELECT object_id, payload_path, sha256, accepted_size
                FROM sync_local_only_payloads WHERE id = ? LIMIT 1;
                """)
            existing.bindText(id, at: 1)
            let code = existing.step()
            if code == SQLiteStatement.rowCode {
                guard existing.columnText(at: 0) == acceptance.metadata.fileId,
                      existing.columnText(at: 1) == acceptance.payloadPath,
                      existing.columnText(at: 2) == acceptance.payloadSHA256,
                      existing.columnInt64(at: 3) == acceptance.metadata.size else {
                    throw SyncError.operationFailed("Local-only create payload is independently owned")
                }
                return
            }
            guard code == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot inspect local-only create payload (SQLite \(code))")
            }
            let insert = try SQLiteStatement(db: handle, sql: """
                INSERT INTO sync_local_only_payloads(
                    id, vault_id, object_id, payload_path, sha256, accepted_size, created_at,
                    generation_id, operation_id, stable_id, name, parent_id, target_path)
                VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?);
                """)
            insert.bindText(id, at: 1)
            insert.bindText(acceptance.vaultId, at: 2)
            insert.bindText(acceptance.metadata.fileId, at: 3)
            insert.bindText(acceptance.payloadPath, at: 4)
            insert.bindText(acceptance.payloadSHA256, at: 5)
            insert.bindInt64(acceptance.metadata.size, at: 6)
            insert.bindDouble(acceptance.createdAt.timeIntervalSince1970, at: 7)
            insert.bindText(acceptance.generationId, at: 8)
            insert.bindText(acceptance.operationId, at: 9)
            insert.bindText(acceptance.stableId, at: 10)
            insert.bindText(acceptance.metadata.name, at: 11)
            insert.bindText(acceptance.metadata.parentId, at: 12)
            insert.bindText(acceptance.targetPath, at: 13)
            guard insert.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot persist local-only create payload ownership")
            }
        }
    }

    /// Exact local-only acceptance for a retried save, or nil. More than one row
    /// for the same object is ambiguous and fails closed.
    func localOnlyCreateAcceptance(forObjectId objectId: String) throws -> SyncCreateAcceptance? {
        try checkMigrationIfNeeded()
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: """
            SELECT id, vault_id, generation_id, operation_id, stable_id, name, parent_id,
                   payload_path, sha256, accepted_size, target_path
            FROM sync_local_only_payloads WHERE object_id = ? LIMIT 2;
            """)
        statement.bindText(objectId, at: 1)
        var matches: [SyncCreateAcceptance] = []
        while true {
            let code = statement.step()
            if code == SQLiteStatement.doneCode { break }
            guard code == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Cannot read local-only create acceptance (SQLite \(code))")
            }
            let size = statement.columnInt64(at: 9)
            let acceptanceId = String(statement.columnText(at: 0).dropFirst("localOnly:".count))
            matches.append(SyncCreateAcceptance(
                acceptanceId: acceptanceId,
                vaultId: statement.columnText(at: 1),
                generationId: statement.columnText(at: 2),
                operationId: statement.columnText(at: 3),
                legacyItemId: "",
                stableId: statement.columnText(at: 4),
                metadata: FileMetadata(
                    fileId: objectId, name: statement.columnText(at: 5),
                    parentId: statement.columnText(at: 6), isDirectory: false,
                    syncStatus: .localOnly, localPath: statement.columnText(at: 7),
                    remotePath: statement.columnText(at: 10), size: size),
                targetPath: statement.columnText(at: 10),
                vfsRemotePath: statement.columnText(at: 10),
                payloadSourcePath: statement.columnText(at: 7),
                payloadTemporaryPath: statement.columnText(at: 7) + ".local-only",
                payloadPath: statement.columnText(at: 7),
                payloadSHA256: statement.columnText(at: 8),
                isEncrypted: false, isExcluded: true,
                createdAt: Date(timeIntervalSince1970: 0), origin: nil))
        }
        guard matches.count <= 1 else {
            throw SyncError.operationFailed("Multiple local-only acceptances own one object")
        }
        return matches.first
    }

    /// Remove the durable owners for a deleted local-only object and return the
    /// content hashes whose physical bytes may now be eligible for cleanup.
    func removeLocalOnlyCreatePayloadRows(objectId: String) throws -> [String] {
        try checkMigrationIfNeeded()
        return try conn.withTransaction {
            let handle = try conn.getHandle()
            let select = try SQLiteStatement(db: handle, sql: """
                SELECT sha256 FROM sync_local_only_payloads WHERE object_id = ?;
                """)
            select.bindText(objectId, at: 1)
            var shas: [String] = []
            while true {
                let code = select.step()
                if code == SQLiteStatement.doneCode { break }
                guard code == SQLiteStatement.rowCode else {
                    throw SyncError.operationFailed("Cannot inspect local-only payload owners")
                }
                shas.append(select.columnText(at: 0))
            }
            let delete = try SQLiteStatement(db: handle, sql: """
                DELETE FROM sync_local_only_payloads WHERE object_id = ?;
                """)
            delete.bindText(objectId, at: 1)
            guard delete.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot release local-only payload ownership")
            }
            return shas
        }
    }

    /// Keep the durable local-only owner aligned with an accepted rename. Content
    /// identity, payload, hash and accepted size/timestamp remain unchanged.
    func relocateLocalOnlyCreatePayload(oldObjectId: String, newObjectId: String,
                                        newName: String, newParentId: String,
                                        newTargetPath: String) throws {
        try checkMigrationIfNeeded()
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: """
            UPDATE sync_local_only_payloads
            SET object_id = ?, name = ?, parent_id = ?, target_path = ?
            WHERE object_id = ?;
            """)
        statement.bindText(newObjectId, at: 1)
        statement.bindText(newName, at: 2)
        statement.bindText(newParentId, at: 3)
        statement.bindText(newTargetPath, at: 4)
        statement.bindText(oldObjectId, at: 5)
        guard statement.step() == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Cannot relocate local-only payload ownership")
        }
    }

    func localOnlyPayloadBasenames() throws -> Set<String> {
        try checkMigrationIfNeeded()
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: """
            SELECT payload_path FROM sync_local_only_payloads;
            """)
        var result = Set<String>()
        while true {
            let code = statement.step()
            if code == SQLiteStatement.doneCode { break }
            guard code == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Cannot load local-only payload ownership (SQLite \(code))")
            }
            result.insert(URL(fileURLWithPath: statement.columnText(at: 0)).lastPathComponent)
        }
        return result
    }

    func walOperationId(forLegacyItem id: String) throws -> String? {        try checkMigrationIfNeeded()
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: """
            SELECT wal_operation_id FROM sync_wal_legacy_links WHERE legacy_item_id = ? LIMIT 1;
            """)
        statement.bindText(id, at: 1)
        let code = statement.step()
        if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else {
            throw SyncError.operationFailed("Cannot resolve exact legacy WAL identity (SQLite \(code))")
        }
        return statement.columnOptionalText(at: 0)
    }

    func createLineage(forOriginOperationId id: String) throws -> SyncCreateLineageRecord? {
        try checkMigrationIfNeeded()
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: """
            SELECT origin_operation_id, origin_object_id, origin_generation_id,
                   fork_acceptance_id, fork_operation_id, fork_object_id,
                   origin_source_stable_id
            FROM sync_create_lineage WHERE origin_operation_id = ? LIMIT 1;
            """)
        statement.bindText(id, at: 1)
        return try Self.parseLineage(statement, doneValue: nil)
    }

    func createLineage(forForkOperationId id: String) throws -> SyncCreateLineageRecord? {
        try checkMigrationIfNeeded()
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: """
            SELECT origin_operation_id, origin_object_id, origin_generation_id,
                   fork_acceptance_id, fork_operation_id, fork_object_id,
                   origin_source_stable_id
            FROM sync_create_lineage WHERE fork_operation_id = ? LIMIT 1;
            """)
        statement.bindText(id, at: 1)
        return try Self.parseLineage(statement, doneValue: nil)
    }

    /// A fork object may itself be the origin of a later 412. Identify it without
    /// relying on the transient WAL↔legacy link having survived.
    func createLineage(forForkObjectId id: String) throws -> SyncCreateLineageRecord? {
        try checkMigrationIfNeeded()
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: """
            SELECT origin_operation_id, origin_object_id, origin_generation_id,
                   fork_acceptance_id, fork_operation_id, fork_object_id,
                   origin_source_stable_id
            FROM sync_create_lineage WHERE fork_object_id = ? LIMIT 1;
            """)
        statement.bindText(id, at: 1)
        return try Self.parseLineage(statement, doneValue: nil)
    }

    /// Recovery fallback for a lost WAL↔legacy link: the accepted source identity
    /// is immutable, so the exact lineage can still be resolved without guessing
    /// from the current path key. More than one match is ambiguous and fails closed.
    func createLineage(forOriginObjectId objectId: String,
                       sourceStableId: String) throws -> SyncCreateLineageRecord? {
        try checkMigrationIfNeeded()
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: """
            SELECT origin_operation_id, origin_object_id, origin_generation_id,
                   fork_acceptance_id, fork_operation_id, fork_object_id,
                   origin_source_stable_id
            FROM sync_create_lineage
            WHERE origin_object_id = ? AND origin_source_stable_id = ?
            ORDER BY created_at, rowid LIMIT 2;
            """)
        statement.bindText(objectId, at: 1)
        statement.bindText(sourceStableId, at: 2)
        var matches: [SyncCreateLineageRecord] = []
        while true {
            let code = statement.step()
            if code == SQLiteStatement.doneCode { break }
            guard code == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Cannot read create lineage by stable identity (SQLite \(code))")
            }
            if let record = try Self.lineage(from: statement) { matches.append(record) }
        }
        guard matches.count <= 1 else {
            throw SyncError.operationFailed("Multiple create forks claim one immutable source identity")
        }
        return matches.first
    }

    private static func parseLineage(_ statement: SQLiteStatement, doneValue: SyncCreateLineageRecord?) throws -> SyncCreateLineageRecord? {
        let code = statement.step()
        if code == SQLiteStatement.doneCode { return doneValue }
        guard code == SQLiteStatement.rowCode else {
            throw SyncError.operationFailed("Cannot read exact create lineage (SQLite \(code))")
        }
        return try lineage(from: statement)
    }

    /// Column order 0..6 is shared by every lineage SELECT above.
    private static func lineage(from statement: SQLiteStatement) throws -> SyncCreateLineageRecord? {
        SyncCreateLineageRecord(
            originOperationId: statement.columnText(at: 0),
            originObjectId: statement.columnText(at: 1),
            originGenerationId: statement.columnOptionalText(at: 2),
            originSourceStableId: statement.columnOptionalText(at: 6),
            forkAcceptanceId: statement.columnText(at: 3),
            forkOperationId: statement.columnText(at: 4),
            forkObjectId: statement.columnText(at: 5))
    }

    private func queueItem(for acceptance: SyncCreateAcceptance) -> SyncQueueItem {
        let operation: SyncOperation
        if acceptance.isEncrypted {
            operation = .encryptedUpload(
                fileId: acceptance.metadata.fileId, fileName: acceptance.metadata.name,
                parentId: acceptance.metadata.parentId, localPath: acceptance.payloadPath,
                vaultId: acceptance.vaultId)
        } else {
            operation = .upload(fileId: acceptance.metadata.fileId,
                                localPath: acceptance.payloadPath,
                                remotePath: acceptance.targetPath)
        }
        return SyncQueueItem(
            id: acceptance.legacyItemId, operation: operation,
            createdAt: acceptance.createdAt, expectedETag: nil,
            vaultId: acceptance.vaultId, sourceStableId: acceptance.stableId,
            acceptedSize: acceptance.metadata.size,
            acceptedModifiedAt: acceptance.metadata.localModifiedAt)
    }

    /// Insert the fixed legacy identity, exact WAL link and optional fork lineage
    /// in one queue transaction. Replay validates rows and never upserts over a
    /// claimed, terminal or independently owned successor.
    func persistGatedCreateAcceptance(_ acceptance: SyncCreateAcceptance) throws {
        guard !acceptance.isExcluded else { return }
        let expected = queueItem(for: acceptance)
        let expectedJSON = try JSONEncoder().encode(expected.operation)
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            let handle = try conn.getHandle()
            let existing = try SQLiteStatement(db: handle, sql: """
                SELECT file_id, operation_json, source_stable_id, accepted_size,
                       accepted_modified_at, create_acceptance_id
                FROM sync_queue WHERE id = ? LIMIT 1;
                """)
            existing.bindText(acceptance.legacyItemId, at: 1)
            let code = existing.step()
            if code == SQLiteStatement.doneCode {
                let insert = try SQLiteStatement(db: handle, sql: """
                    INSERT INTO sync_queue(
                        id, vault_id, file_id, operation_json, retry_count, last_error,
                        created_at, started_at, next_attempt_at, blocked_by_conflict,
                        is_auth_failure, is_permanent_failure, expected_etag,
                        dependency_count, source_stable_id, accepted_size,
                        accepted_modified_at, create_acceptance_id, create_acceptance_ready)
                    VALUES (?,?,?,?,0,NULL,?,NULL,NULL,0,0,0,NULL,0,?,?,?,?,0);
                    """)
                insert.bindText(expected.id, at: 1)
                insert.bindOptionalText(expected.vaultId, at: 2)
                insert.bindText(expected.operation.fileId, at: 3)
                insert.bindText(String(decoding: expectedJSON, as: UTF8.self), at: 4)
                insert.bindDouble(expected.createdAt.timeIntervalSince1970, at: 5)
                insert.bindOptionalText(expected.sourceStableId, at: 6)
                if let size = expected.acceptedSize { insert.bindInt64(size, at: 7) }
                insert.bindOptionalDouble(expected.acceptedModifiedAt?.timeIntervalSince1970, at: 8)
                insert.bindText(acceptance.acceptanceId, at: 9)
                guard insert.step() == SQLiteStatement.doneCode else {
                    throw SyncError.operationFailed("Cannot persist gated create acceptance")
                }
            } else if code == SQLiteStatement.rowCode {
                // The UUID + acceptance id + accepted snapshots prove ownership of
                // this exact row. The operation JSON may legitimately differ when a
                // successor relocation already rewrote its presentation (rename) or
                // when a later edit superseded it; leave that successor state alone.
                guard existing.columnText(at: 0) == expected.operation.fileId,
                      existing.columnOptionalText(at: 2) == expected.sourceStableId,
                      existing.columnOptionalInt64(at: 3) == expected.acceptedSize,
                      existing.columnOptionalDouble(at: 4) == expected.acceptedModifiedAt?.timeIntervalSince1970,
                      existing.columnOptionalText(at: 5) == acceptance.acceptanceId else {
                    throw SyncError.operationFailed("Fixed legacy create identity is independently owned")
                }
            } else {
                throw SyncError.operationFailed("Cannot inspect gated create identity (SQLite \(code))")
            }

            let link = try SQLiteStatement(db: handle, sql: """
                SELECT legacy_item_id FROM sync_wal_legacy_links WHERE wal_operation_id = ? LIMIT 1;
                """)
            link.bindText(acceptance.operationId, at: 1)
            let linkCode = link.step()
            if linkCode == SQLiteStatement.doneCode {
                let insertLink = try SQLiteStatement(db: handle, sql: """
                    INSERT INTO sync_wal_legacy_links(wal_operation_id, legacy_item_id) VALUES (?, ?);
                    """)
                insertLink.bindText(acceptance.operationId, at: 1)
                insertLink.bindText(acceptance.legacyItemId, at: 2)
                guard insertLink.step() == SQLiteStatement.doneCode else {
                    throw SyncError.operationFailed("Cannot persist exact create WAL legacy link")
                }
            } else if linkCode != SQLiteStatement.rowCode || link.columnText(at: 0) != acceptance.legacyItemId {
                throw SyncError.operationFailed("Create WAL identity is linked to another legacy operation")
            }

            if let origin = acceptance.origin {
                let insertLineage = try SQLiteStatement(db: handle, sql: """
                    INSERT INTO sync_create_lineage(
                        origin_operation_id, origin_object_id, origin_generation_id,
                        fork_acceptance_id, fork_operation_id, fork_object_id, created_at,
                        origin_source_stable_id)
                    VALUES (?,?,?,?,?,?,?,?) ON CONFLICT DO NOTHING;
                    """)
                insertLineage.bindText(origin.operationId, at: 1)
                insertLineage.bindText(origin.objectId, at: 2)
                insertLineage.bindOptionalText(origin.generationId, at: 3)
                insertLineage.bindText(acceptance.acceptanceId, at: 4)
                insertLineage.bindText(acceptance.operationId, at: 5)
                insertLineage.bindText(acceptance.metadata.fileId, at: 6)
                insertLineage.bindDouble(acceptance.createdAt.timeIntervalSince1970, at: 7)
                insertLineage.bindOptionalText(origin.sourceStableId, at: 8)
                guard insertLineage.step() == SQLiteStatement.doneCode else {
                    throw SyncError.operationFailed("Cannot persist exact create fork lineage")
                }
                let verify = try SQLiteStatement(db: handle, sql: """
                    SELECT fork_operation_id, fork_object_id, origin_source_stable_id
                    FROM sync_create_lineage
                    WHERE origin_operation_id = ? AND fork_acceptance_id = ? LIMIT 1;
                    """)
                verify.bindText(origin.operationId, at: 1)
                verify.bindText(acceptance.acceptanceId, at: 2)
                guard verify.step() == SQLiteStatement.rowCode,
                      verify.columnText(at: 0) == acceptance.operationId,
                      verify.columnText(at: 1) == acceptance.metadata.fileId,
                      verify.columnOptionalText(at: 2) == origin.sourceStableId else {
                    throw SyncError.operationFailed("Create fork lineage ownership mismatch")
                }
            }
        }
    }

    /// Ungating and journal retirement are atomic on the legacy track. A missing
    /// mirror is allowed only after the exact WAL operation has already succeeded.
    func activateCreateAcceptance(_ acceptance: SyncCreateAcceptance,
                                  allowMissingMirror: Bool) throws {
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            let handle = try conn.getHandle()
            if !acceptance.isExcluded {
                let select = try SQLiteStatement(db: handle, sql: """
                    SELECT create_acceptance_id FROM sync_queue WHERE id = ? LIMIT 1;
                    """)
                select.bindText(acceptance.legacyItemId, at: 1)
                let code = select.step()
                if code == SQLiteStatement.rowCode {
                    guard select.columnOptionalText(at: 0) == acceptance.acceptanceId else {
                        throw SyncError.operationFailed("Cannot activate an independently owned legacy create")
                    }
                    let update = try SQLiteStatement(db: handle, sql: """
                        UPDATE sync_queue SET create_acceptance_ready = 1
                        WHERE id = ? AND create_acceptance_id = ?;
                        """)
                    update.bindText(acceptance.legacyItemId, at: 1)
                    update.bindText(acceptance.acceptanceId, at: 2)
                    guard update.step() == SQLiteStatement.doneCode else {
                        throw SyncError.operationFailed("Cannot ungate legacy create acceptance")
                    }
                } else if code == SQLiteStatement.doneCode {
                    guard allowMissingMirror else {
                        throw SyncError.operationFailed("Gated legacy create mirror is missing before WAL success")
                    }
                } else {
                    throw SyncError.operationFailed("Cannot inspect legacy create activation (SQLite \(code))")
                }
            }
            try removeCommitEntry(id: acceptance.journalId)
        }
    }

    /// A delete/ignore supersede flipped the exact WAL create row to a terminal
    /// non-success phase before both tracks were activated, so there is nothing to
    /// upload. Retiring the journal is safe only when the exact WAL row proves the
    /// supersession; the gated mirror (still unstarted) is removed with it. A row
    /// that another operation owns, or one that already started, fails closed.
    func retireSupersededCreateAcceptance(_ acceptance: SyncCreateAcceptance) throws {
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            let handle = try conn.getHandle()
            let select = try SQLiteStatement(db: handle, sql: """
                SELECT create_acceptance_id, create_acceptance_ready, started_at
                FROM sync_queue WHERE id = ? LIMIT 1;
                """)
            select.bindText(acceptance.legacyItemId, at: 1)
            let code = select.step()
            if code == SQLiteStatement.rowCode {
                guard select.columnOptionalText(at: 0) == acceptance.acceptanceId,
                      !select.columnBool(at: 1),
                      select.columnOptionalDouble(at: 2) == nil else {
                    throw SyncError.operationFailed("Superseded create mirror is not an unstarted gated acceptance")
                }
                let delete = try SQLiteStatement(db: handle, sql: "DELETE FROM sync_queue WHERE id = ?;")
                delete.bindText(acceptance.legacyItemId, at: 1)
                guard delete.step() == SQLiteStatement.doneCode else {
                    throw SyncError.operationFailed("Cannot retire superseded create mirror")
                }
            } else if code != SQLiteStatement.doneCode {
                throw SyncError.operationFailed("Cannot inspect superseded create mirror (SQLite \(code))")
            }
            try removeCommitEntry(id: acceptance.journalId)
        }
    }

    // MARK: - Persisted quarantined journal diagnostics

    public struct QuarantinedJournalRecord: Identifiable, Equatable, Sendable {
        public let entryId: String
        public let acceptanceId: String
        public let objectId: String?
        public let name: String?
        public let reason: String
        public let quarantinedAt: Date
        public let updatedAt: Date
        public var id: String { entryId }
    }

    func recordQuarantinedJournal(entryId: String, acceptanceId: String,
                                  objectId: String?, name: String?, reason: String) throws {
        try checkMigrationIfNeeded()
        let now = Date().timeIntervalSince1970
        let handle = try conn.getHandle()
        let stmt = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_quarantined_journals(entry_id, acceptance_id, object_id, name, reason, quarantined_at, updated_at)
            VALUES (?,?,?,?,?,?,?)
            ON CONFLICT(entry_id) DO UPDATE SET
                acceptance_id = excluded.acceptance_id,
                object_id = COALESCE(excluded.object_id, sync_quarantined_journals.object_id),
                name = COALESCE(excluded.name, sync_quarantined_journals.name),
                reason = excluded.reason,
                updated_at = excluded.updated_at;
            """)
        stmt.bindText(entryId, at: 1)
        stmt.bindText(acceptanceId, at: 2)
        stmt.bindOptionalText(objectId, at: 3)
        stmt.bindOptionalText(name, at: 4)
        stmt.bindText(reason, at: 5)
        stmt.bindDouble(now, at: 6)
        stmt.bindDouble(now, at: 7)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Cannot persist quarantined journal diagnostic")
        }
    }

    func removeQuarantinedJournal(entryId: String) throws {
        try checkMigrationIfNeeded()
        let stmt = try SQLiteStatement(db: try conn.getHandle(),
                                       sql: "DELETE FROM sync_quarantined_journals WHERE entry_id = ?;")
        stmt.bindText(entryId, at: 1)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Cannot remove quarantined journal diagnostic")
        }
    }

    func allQuarantinedJournals() throws -> [QuarantinedJournalRecord] {
        try checkMigrationIfNeeded()
        let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
            SELECT entry_id, acceptance_id, object_id, name, reason, quarantined_at, updated_at
            FROM sync_quarantined_journals ORDER BY updated_at DESC;
            """)
        var results: [QuarantinedJournalRecord] = []
        while true {
            let code = stmt.step()
            if code == SQLiteStatement.doneCode { break }
            guard code == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Cannot read quarantined journal diagnostics (SQLite \(code))")
            }
            results.append(QuarantinedJournalRecord(
                entryId: stmt.columnText(at: 0),
                acceptanceId: stmt.columnText(at: 1),
                objectId: stmt.columnOptionalText(at: 2),
                name: stmt.columnOptionalText(at: 3),
                reason: stmt.columnText(at: 4),
                quarantinedAt: Date(timeIntervalSince1970: stmt.columnDouble(at: 5)),
                updatedAt: Date(timeIntervalSince1970: stmt.columnDouble(at: 6))
            ))
        }
        return results
    }

    func pruneQuarantinedJournals(keepingLiveEntryIds liveEntryIds: Set<String>) throws {
        let existing = try allQuarantinedJournals()
        for record in existing where !liveEntryIds.contains(record.entryId) {
            try removeQuarantinedJournal(entryId: record.entryId)
        }
    }
}
