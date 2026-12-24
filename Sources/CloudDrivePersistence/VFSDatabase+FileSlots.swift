import Foundation
import SQLite3
import CloudDriveContracts

/// A managed slot keeps the canonical ciphertext destination separate from
/// the local logical owner. It is created only by a durable deletion acceptance.
public struct VFSFileSlotSnapshot: Equatable, Sendable {
    public let remotePath: String
    public let canonicalId: String
    public let parentId: String
    public let name: String
    public let visibleOwner: String?
    public let reservation: String?
    public let revision: Int64
    public let activeHiddenOwners: Int
}

extension VFSDatabase {
    func ensureFileSlotTables() throws {
        if fileSlotSchemaLock.withLock({ fileSlotSchemaReady }) { return }
        try connection.execute(sql: """
            CREATE TABLE IF NOT EXISTS vfs_file_slots (
                remote_path TEXT PRIMARY KEY, canonical_id TEXT NOT NULL,
                parent_id TEXT NOT NULL, name TEXT NOT NULL,
                visible_owner TEXT, reserved_owner TEXT, revision INTEGER NOT NULL DEFAULT 1
            );
            """)
        try connection.execute(sql: """
            CREATE TABLE IF NOT EXISTS vfs_file_slot_owners (
                object_id TEXT PRIMARY KEY, stable_id TEXT NOT NULL UNIQUE,
                remote_path TEXT NOT NULL, hidden_token TEXT UNIQUE,
                retired INTEGER NOT NULL DEFAULT 0
            );
            """)
        try connection.execute(sql: """
            CREATE TABLE IF NOT EXISTS vfs_file_slot_prior_paths (
                object_id TEXT NOT NULL, stable_id TEXT NOT NULL, remote_path TEXT NOT NULL,
                PRIMARY KEY(object_id, stable_id, remote_path)
            );
            """)
        try connection.execute(sql: "CREATE INDEX IF NOT EXISTS idx_vfs_file_slot_owners_path ON vfs_file_slot_owners(remote_path, retired);")
        try connection.execute(sql: "CREATE INDEX IF NOT EXISTS idx_vfs_file_slots_parent ON vfs_file_slots(parent_id);")
        try connection.execute(sql: """
            CREATE TABLE IF NOT EXISTS vfs_hidden_directory_delete_entries(
                object_id TEXT PRIMARY KEY, stable_id TEXT NOT NULL UNIQUE,
                root_id TEXT NOT NULL, token TEXT NOT NULL, parent_id TEXT NOT NULL,
                name_key TEXT NOT NULL DEFAULT '', entry_path TEXT NOT NULL, retired INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS idx_vfs_hidden_dir_delete_parent ON vfs_hidden_directory_delete_entries(parent_id,retired);
            CREATE INDEX IF NOT EXISTS idx_vfs_hidden_dir_delete_path ON vfs_hidden_directory_delete_entries(entry_path,retired);
            """)
        let columns = try SQLiteStatement(db: connection.getHandle(), sql: "PRAGMA table_info(vfs_hidden_directory_delete_entries);")
        var hasNameKey = false
        while true {
            let rc = columns.step()
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw VFSError.databaseError("Cannot inspect directory deletion overlay schema") }
            if columns.columnText(at: 1) == "name_key" { hasNameKey = true }
        }
        if !hasNameKey {
            try connection.execute(sql: "ALTER TABLE vfs_hidden_directory_delete_entries ADD COLUMN name_key TEXT NOT NULL DEFAULT '';")
        }
        try connection.execute(sql: "CREATE INDEX IF NOT EXISTS idx_vfs_hidden_dir_delete_slot ON vfs_hidden_directory_delete_entries(parent_id,name_key,retired);")
        try connection.execute(sql: """
            CREATE TABLE IF NOT EXISTS vfs_directory_move_projections(
                token TEXT PRIMARY KEY, object_id TEXT NOT NULL, stable_id TEXT NOT NULL,
                old_parent TEXT NOT NULL, old_name TEXT NOT NULL, old_slot_key TEXT NOT NULL, source_path TEXT NOT NULL,
                new_parent TEXT NOT NULL, new_name TEXT NOT NULL, new_slot_key TEXT NOT NULL, target_path TEXT NOT NULL,
                prior_delete_token TEXT, prior_move_token TEXT, released INTEGER NOT NULL DEFAULT 0
            );
            CREATE INDEX IF NOT EXISTS idx_dir_move_projection_source ON vfs_directory_move_projections(old_parent,old_slot_key,released);
            CREATE INDEX IF NOT EXISTS idx_dir_move_projection_target ON vfs_directory_move_projections(new_parent,new_slot_key,released);
            """)
        fileSlotSchemaLock.withLock { fileSlotSchemaReady = true }
    }

    public func fileSlotSnapshot(remotePath: String) throws -> VFSFileSlotSnapshot? {
        try ensureFileSlotTables()
        let stmt = try SQLiteStatement(db: connection.getHandle(), sql: """
            SELECT s.remote_path,s.canonical_id,s.parent_id,s.name,s.visible_owner,s.reserved_owner,s.revision,
                (SELECT COUNT(*) FROM vfs_file_slot_owners o WHERE o.remote_path=s.remote_path AND o.hidden_token IS NOT NULL AND o.retired=0)
            FROM vfs_file_slots s WHERE s.remote_path=?;
            """)
        stmt.bindText(remotePath, at: 1)
        let rc = stmt.step()
        guard rc != SQLITE_DONE else { return nil }
        guard rc == SQLITE_ROW else { throw VFSError.databaseError("Cannot read managed file slot") }
        return VFSFileSlotSnapshot(remotePath: stmt.columnText(at: 0), canonicalId: stmt.columnText(at: 1),
            parentId: stmt.columnText(at: 2), name: stmt.columnText(at: 3), visibleOwner: stmt.columnOptionalText(at: 4),
            reservation: stmt.columnOptionalText(at: 5), revision: stmt.columnInt64(at: 6), activeHiddenOwners: Int(stmt.columnInt64(at: 7)))
    }

    public func fileSlotSnapshots(parentId: String) throws -> [String: VFSFileSlotSnapshot] {
        try ensureFileSlotTables()
        let stmt = try SQLiteStatement(db: connection.getHandle(), sql: "SELECT remote_path FROM vfs_file_slots WHERE parent_id=?;")
        stmt.bindText(parentId, at: 1)
        var paths: [String] = []
        while true {
            let rc = stmt.step(); if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else { throw VFSError.databaseError("Cannot enumerate managed file slots") }
            paths.append(stmt.columnText(at: 0))
        }
        var result: [String: VFSFileSlotSnapshot] = [:]
        for path in paths { if let slot = try fileSlotSnapshot(remotePath: path) { result[path] = slot } }
        return result
    }

    public func isManagedFileSlot(remotePath: String) throws -> Bool { try fileSlotSnapshot(remotePath: remotePath) != nil }

    private func owner(_ id: String) throws -> (stableId: String, path: String, hiddenToken: String?, retired: Bool)? {
        try ensureFileSlotTables()
        let stmt = try SQLiteStatement(db: connection.getHandle(), sql: "SELECT stable_id,remote_path,hidden_token,retired FROM vfs_file_slot_owners WHERE object_id=?;")
        stmt.bindText(id, at: 1)
        let rc = stmt.step(); if rc == SQLITE_DONE { return nil }
        guard rc == SQLITE_ROW else { throw VFSError.databaseError("Cannot read managed file owner") }
        return (stmt.columnText(at: 0),stmt.columnText(at: 1),stmt.columnOptionalText(at: 2),stmt.columnInt64(at: 3) != 0)
    }

    public func hasManagedFilePriorPath(objectId:String,stableId:String,path:String) throws -> Bool {
        try ensureFileSlotTables()
        let q=try SQLiteStatement(db:connection.getHandle(),sql:"SELECT 1 FROM vfs_file_slot_prior_paths WHERE object_id=? AND stable_id=? AND remote_path=?;")
        q.bindText(objectId,at:1);q.bindText(stableId,at:2);q.bindText(path,at:3)
        let rc=q.step()
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else {throw VFSError.databaseError("Cannot inspect exact prior file MOVE path")}
        return rc==SQLITE_ROW
    }

    public func isManagedFileOwner(_ id: String) throws -> Bool { try owner(id) != nil }
    public func isHiddenFileOwner(_ id: String) throws -> Bool {
        if try isHiddenDirectoryDeleteEntry(id) { return true }
        guard let row = try owner(id) else { return false }
        return row.hiddenToken != nil || row.retired
    }
    public func isHiddenFileDeletion(objectId: String, stableId: String) throws -> Bool {
        guard let row = try owner(objectId) else { return false }
        return row.stableId == stableId && row.hiddenToken != nil
    }

    func hiddenFileOwnerIDs(parentId: String) throws -> Set<String> {
        try ensureFileSlotTables()
        let stmt = try SQLiteStatement(db: connection.getHandle(), sql: """
            SELECT o.object_id FROM vfs_file_slot_owners o JOIN vfs_file_slots s ON s.remote_path=o.remote_path
            WHERE s.parent_id=? AND (o.hidden_token IS NOT NULL OR o.retired=1)
            UNION SELECT object_id FROM vfs_hidden_directory_delete_entries WHERE parent_id=?;
            """)
        stmt.bindText(parentId, at: 1); stmt.bindText(parentId, at: 2)
        var ids = Set<String>()
        while true { let rc = stmt.step(); if rc == SQLITE_DONE { return ids }
            guard rc == SQLITE_ROW else { throw VFSError.databaseError("Cannot enumerate hidden owners") }
            ids.insert(stmt.columnText(at: 0))
        }
    }

    /// Caller holds the short local namespace slot and journal lease. The
    /// reservation is not visible, allocates no Finder identity/payload, and is
    /// reused after a crash before journal acceptance, so it cannot strand an
    /// unpublished key. The create acceptance's immutable token still decides
    /// whether a subsequent attempt may use the reserved owner.
    public func selectFileCreateKey(canonicalId: String, parentId: String, name: String, remotePath: String,
                                    requestedStableId: String? = nil) throws -> String {
        try connection.withTransaction {
            let normalized = name.precomposedStringWithCanonicalMapping.lowercased()
            let slot = try fileSlotSnapshot(remotePath: remotePath)
            let exactOwner = slot?.visibleOwner ?? canonicalId
            // Finder treats canonically equivalent and case-folded siblings as
            // one name. Recheck under the same local name lease as acceptance;
            // the earlier Finder snapshot is only advisory and can be stale.
            for sibling in try listChildren(parentId: parentId)
                where sibling.name.precomposedStringWithCanonicalMapping.lowercased() == normalized {
                guard !sibling.isDirectory, sibling.id == exactOwner,
                      sibling.remotePath == remotePath, sibling.name.utf8.elementsEqual(name.utf8) else {
                    throw StorageError.serverError(statusCode: 409, message: "An equivalent filename already exists")
                }
            }
            guard let slot else { return canonicalId }
            guard slot.canonicalId == canonicalId, slot.parentId == parentId, slot.name == name else {
                throw VFSError.databaseError("Managed slot canonical identity mismatch")
            }
            if let visible = slot.visibleOwner {
                guard let requestedStableId, let value = try owner(visible), value.stableId == requestedStableId,
                      value.hiddenToken == nil, !value.retired else {
                    throw StorageError.serverError(statusCode: 409, message: "Managed file slot already has a visible owner")
                }
                return visible
            }
            if let reservation = slot.reservation {
                guard try fileItemRepo.getFile(id: reservation) == nil, try owner(reservation) == nil else {
                    throw VFSError.databaseError("Managed slot reservation already owns a row")
                }
                return reservation
            }
            let fresh = "file_pending_" + UUID().uuidString
            let stmt = try SQLiteStatement(db: connection.getHandle(), sql: "UPDATE vfs_file_slots SET reserved_owner=?,revision=revision+1 WHERE remote_path=? AND visible_owner IS NULL AND reserved_owner IS NULL AND revision=?;")
            stmt.bindText(fresh, at: 1); stmt.bindText(remotePath, at: 2); stmt.bindInt64(slot.revision, at: 3)
            guard stmt.step() == SQLITE_DONE, SQLiteConnection.changesCount(on: try connection.getHandle()) == 1 else {
                throw VFSError.databaseError("Managed slot reservation changed")
            }
            return fresh
        }
    }

    /// Read-only remote admission into a previously managed vacant slot. The
    /// calling reconciler owns the journal lease and has proved current remote
    /// presence and all older path-scoped operations settled; recheck the exact
    /// slot revision, canonical owner, and normalized sibling names atomically.
    /// No create acceptance, upload, delete, or previous owner reuse occurs.
    public func admitVerifiedExternalFileInVacantSlot(item: VirtualFileItem, expectedSlot: VFSFileSlotSnapshot) throws -> VirtualFileItem {
        try connection.withTransaction {
            guard !item.isDirectory, let path = item.remotePath, path == expectedSlot.remotePath,
                  item.id == expectedSlot.canonicalId, item.parentId == expectedSlot.parentId, item.name == expectedSlot.name,
                  expectedSlot.visibleOwner == nil, expectedSlot.reservation == nil, expectedSlot.activeHiddenOwners == 0,
                  try fileSlotSnapshot(remotePath: path) == expectedSlot else {
                throw VFSError.databaseError("External file slot no longer vacant or proven")
            }
            let newId = try selectFileCreateKey(canonicalId: item.id, parentId: item.parentId, name: item.name, remotePath: path)
            guard newId.hasPrefix("file_pending_"), try fileItemRepo.getFile(id: newId) == nil else {
                throw VFSError.databaseError("External file admission did not allocate a new owner")
            }
            let stableId = "fp_" + UUID().uuidString
            _ = try itemAliasRepo.registerItemIdentity(for: newId, forceNew: true, expectedStableId: stableId)
            try fileItemRepo.insertFile(id: newId, name: item.name, parentId: item.parentId, size: item.size,
                encryptedName: item.name, remotePath: path, modifiedAt: item.modifiedAt)
            try registerFileSlotCreateOwner(id: newId, stableId: stableId, parentId: item.parentId, name: item.name, remotePath: path)
            return VirtualFileItem(id: newId, name: item.name, isDirectory: false, size: item.size,
                modifiedAt: item.modifiedAt, parentId: item.parentId, syncStatus: .cloudOnly, remotePath: path, etag: item.etag)
        }
    }

    /// Called only inside the create-acceptance VFS transaction, after the
    /// exact token and stable owner have been validated. This is the visible
    /// owner publication, not a remote receipt or a new ciphertext address.
    func registerFileSlotCreateOwner(id: String, stableId: String, parentId: String, name: String, remotePath: String) throws {
        guard let slot = try fileSlotSnapshot(remotePath: remotePath) else {
            guard !id.hasPrefix("file_pending_") else { throw VFSError.databaseError("Pending local key has no managed slot") }
            return
        }
        guard slot.parentId == parentId, slot.name == name else { throw VFSError.databaseError("Managed slot target mismatch") }
        if let existing = try owner(id) {
            guard existing.stableId == stableId, existing.path == remotePath, existing.hiddenToken == nil,
                  !existing.retired, slot.visibleOwner == id else { throw VFSError.databaseError("Managed slot owner is not visible") }
            return
        }
        guard slot.visibleOwner == nil, slot.reservation == id, id.hasPrefix("file_pending_") else {
            throw VFSError.databaseError("Managed slot publication lacks exact reservation")
        }
        let handle = try connection.getHandle()
        let insert = try SQLiteStatement(db: handle, sql: "INSERT INTO vfs_file_slot_owners(object_id,stable_id,remote_path) VALUES(?,?,?);")
        insert.bindText(id, at: 1); insert.bindText(stableId, at: 2); insert.bindText(remotePath, at: 3)
        guard insert.step() == SQLITE_DONE else { throw VFSError.databaseError("Cannot register managed slot owner") }
        let publish = try SQLiteStatement(db: handle, sql: "UPDATE vfs_file_slots SET visible_owner=?,reserved_owner=NULL,revision=revision+1 WHERE remote_path=? AND visible_owner IS NULL AND reserved_owner=? AND revision=?;")
        publish.bindText(id, at: 1); publish.bindText(remotePath, at: 2); publish.bindText(id, at: 3); publish.bindInt64(slot.revision, at: 4)
        guard publish.step() == SQLITE_DONE, SQLiteConnection.changesCount(on: handle) == 1 else { throw VFSError.databaseError("Managed slot changed during publication") }
    }

    /// The durable delete-acceptance journal calls this with its exact token.
    /// Hide the logical owner from Finder, preserving row, stable identity, WAL
    /// receipt owner and bytes until final conditional remote deletion confirms.
    public func hideAcceptedFileDeletion(objectId: String, stableId: String, acceptanceToken: String,
                                          canonicalRemotePath: String) throws {
        guard !acceptanceToken.isEmpty, !stableId.isEmpty else { throw VFSError.databaseError("Missing deletion acceptance evidence") }
        try connection.withTransaction {
            try ensureFileSlotTables()
            if let prior = try owner(objectId), prior.hiddenToken != nil {
                guard prior.stableId == stableId, prior.path == canonicalRemotePath, prior.hiddenToken == acceptanceToken else {
                    throw VFSError.databaseError("Deletion acceptance owner/token mismatch")
                }
                return  // Includes replay after the exact owner was retired.
            }
            guard let file = try fileItemRepo.getFile(id: objectId), file.remotePath == canonicalRemotePath,
                  try itemAliasRepo.stableIdentifier(for: objectId) == stableId else {
                throw VFSError.databaseError("Deletion acceptance lacks exact live VFS owner")
            }
            let handle = try connection.getHandle()
            if let slot = try fileSlotSnapshot(remotePath: canonicalRemotePath) {
                guard slot.visibleOwner == objectId, slot.reservation == nil, let row = try owner(objectId),
                      row.stableId == stableId, !row.retired, row.hiddenToken == nil else {
                    throw VFSError.databaseError("Managed slot owner changed before deletion acceptance")
                }
            } else {
                guard objectId.hasPrefix("file_"), !objectId.hasPrefix("file_pending_") else { throw VFSError.databaseError("Invalid initial managed owner key") }
                let slot = try SQLiteStatement(db: handle, sql: "INSERT INTO vfs_file_slots(remote_path,canonical_id,parent_id,name,visible_owner) VALUES(?,?,?,?,?);")
                slot.bindText(canonicalRemotePath, at: 1); slot.bindText(objectId, at: 2); slot.bindText(file.parentId, at: 3); slot.bindText(file.name, at: 4); slot.bindText(objectId, at: 5)
                guard slot.step() == SQLITE_DONE else { throw VFSError.databaseError("Cannot register canonical managed slot") }
                let register = try SQLiteStatement(db: handle, sql: "INSERT INTO vfs_file_slot_owners(object_id,stable_id,remote_path) VALUES(?,?,?);")
                register.bindText(objectId, at: 1); register.bindText(stableId, at: 2); register.bindText(canonicalRemotePath, at: 3)
                guard register.step() == SQLITE_DONE else { throw VFSError.databaseError("Cannot register prior slot owner") }
            }
            let hide = try SQLiteStatement(db: handle, sql: "UPDATE vfs_file_slot_owners SET hidden_token=? WHERE object_id=? AND stable_id=? AND hidden_token IS NULL AND retired=0;")
            hide.bindText(acceptanceToken, at: 1); hide.bindText(objectId, at: 2); hide.bindText(stableId, at: 3)
            guard hide.step() == SQLITE_DONE, SQLiteConnection.changesCount(on: handle) == 1 else { throw VFSError.databaseError("Cannot hide accepted file owner") }
            let clear = try SQLiteStatement(db: handle, sql: "UPDATE vfs_file_slots SET visible_owner=NULL,revision=revision+1 WHERE remote_path=? AND visible_owner=? AND reserved_owner IS NULL;")
            clear.bindText(canonicalRemotePath, at: 1); clear.bindText(objectId, at: 2)
            guard clear.step() == SQLITE_DONE, SQLiteConnection.changesCount(on: handle) == 1 else { throw VFSError.databaseError("Cannot clear accepted file slot") }
        }
    }

    /// Projection of a journaled, verified pre-dispatch revision conflict. The
    /// original Finder identity already received a deletion acknowledgement;
    /// publish the observed cloud version under a new stable identity. Never
    /// displace a same-name local successor or revive the old cache key.
    public func restoreFileDeletionConflict(objectId: String, stableId: String, acceptanceToken: String,
                                            replacement: FileMetadata, replacementStableId: String) throws {
        guard !replacement.isDirectory, replacement.syncStatus == .cloudOnly,
              let path = replacement.remotePath, replacement.fileId != objectId,
              replacement.fileId.hasPrefix("file_pending_"), replacementStableId != stableId,
              replacement.localPath == nil else { throw VFSError.databaseError("Invalid delete conflict projection") }
        try connection.withTransaction {
            guard let slot = try fileSlotSnapshot(remotePath: path), slot.parentId == replacement.parentId,
                  slot.name == replacement.name,
                  let previous = try owner(objectId), previous.stableId == stableId,
                  previous.path == path, previous.hiddenToken == acceptanceToken else {
                throw VFSError.databaseError("Delete conflict lost accepted owner")
            }
            // Idempotent replay of the exact new owner, never a name-based upsert.
            if slot.visibleOwner == replacement.fileId, previous.retired {
                guard let existing = try owner(replacement.fileId), existing.stableId == replacementStableId,
                      !existing.retired, existing.hiddenToken == nil, existing.path == path,
                      try fileItemRepo.getFile(id: replacement.fileId)?.remotePath == path else {
                    throw VFSError.databaseError("Delete conflict replacement changed")
                }
                return
            }
            guard !previous.retired, slot.visibleOwner == nil, slot.reservation == nil,
                  slot.activeHiddenOwners == 1,
                  try fileItemRepo.getFile(id: objectId)?.remotePath == path,
                  try fileItemRepo.getFile(id: replacement.fileId) == nil,
                  try owner(replacement.fileId) == nil,
                  try itemAliasRepo.stableIdentifier(for: objectId) == stableId else {
                throw VFSError.databaseError("Delete conflict has a local successor or changed owner")
            }
            let handle = try connection.getHandle()
            // Remove only the superseded local row and identity; no remote calls.
            try deleteFile(id: objectId)
            try itemAliasRepo.registerItemIdentity(for: replacement.fileId, forceNew: true, expectedStableId: replacementStableId)
            try fileItemRepo.insertFile(id: replacement.fileId, name: replacement.name,
                parentId: replacement.parentId, size: replacement.size, encryptedName: replacement.name,
                remotePath: path, modifiedAt: replacement.remoteModifiedAt)
            let newOwner = try SQLiteStatement(db: handle, sql: "INSERT INTO vfs_file_slot_owners(object_id,stable_id,remote_path) VALUES(?,?,?);")
            newOwner.bindText(replacement.fileId, at: 1); newOwner.bindText(replacementStableId, at: 2); newOwner.bindText(path, at: 3)
            guard newOwner.step() == SQLITE_DONE else { throw VFSError.databaseError("Cannot register delete conflict replacement") }
            let publish = try SQLiteStatement(db: handle, sql: "UPDATE vfs_file_slots SET visible_owner=?,revision=revision+1 WHERE remote_path=? AND visible_owner IS NULL AND reserved_owner IS NULL;")
            publish.bindText(replacement.fileId, at: 1); publish.bindText(path, at: 2)
            guard publish.step() == SQLITE_DONE, SQLiteConnection.changesCount(on: handle) == 1 else {
                throw VFSError.databaseError("Cannot publish delete conflict replacement")
            }
        }
    }

    /// Exact receipt: all local generations of an overlay remain distinct from
    /// the deterministic remote key, even when an old hidden owner is confirmed.
    func managedFileReceiptOwner(oldId: String, stableId: String?, remotePath: String) throws -> String? {
        guard let slot = try fileSlotSnapshot(remotePath: remotePath) else { return nil }
        guard let stableId, let row = try owner(oldId), row.stableId == stableId,
              !row.retired, try itemAliasRepo.stableIdentifier(for: oldId) == stableId,
              let live = try fileItemRepo.getFile(id: oldId), live.remotePath == row.path else {
            throw VFSError.databaseError("Managed upload receipt lacks exact local owner")
        }
        if row.path != slot.remotePath {
            // A durable same-owner MOVE may be accepted while a prior PUT is
            // still in flight. Preserve the current VFS presentation; this
            // historic path proof permits only that owner's receipt (operation
            // identity and generation are checked in the exact sync journal).
            let prior = try SQLiteStatement(db: connection.getHandle(), sql: "SELECT 1 FROM vfs_file_slot_prior_paths WHERE object_id=? AND stable_id=? AND remote_path=?;")
            prior.bindText(oldId, at: 1); prior.bindText(stableId, at: 2); prior.bindText(remotePath, at: 3)
            guard prior.step() == SQLITE_ROW else { throw VFSError.databaseError("Managed upload receipt has no accepted relocation path proof") }
        }
        return oldId
    }

    func retireFileSlotOwner(id: String, preservingIdentityForRekey: Bool) throws {
        guard let row = try owner(id), !row.retired else { return }
        guard !preservingIdentityForRekey else { throw StorageError.notSupported("Managed file owner cannot be rekeyed before overlay relocation is implemented") }
        let handle = try connection.getHandle()
        let mark = try SQLiteStatement(db: handle, sql: "UPDATE vfs_file_slot_owners SET retired=1 WHERE object_id=? AND stable_id=?;")
        mark.bindText(id, at: 1); mark.bindText(row.stableId, at: 2)
        guard mark.step() == SQLITE_DONE else { throw VFSError.databaseError("Cannot retire managed file owner") }
        let update = try SQLiteStatement(db: handle, sql: "UPDATE vfs_file_slots SET visible_owner=CASE WHEN visible_owner=? THEN NULL ELSE visible_owner END,revision=revision+1 WHERE remote_path=?;")
        update.bindText(id, at: 1); update.bindText(row.path, at: 2)
        guard update.step() == SQLITE_DONE else { throw VFSError.databaseError("Cannot retire managed file slot") }
    }

    private func activeHiddenFileSlotOwners(remotePath:String) throws -> [ManagedFileSlotHiddenOwnerProof] {
        try ensureFileSlotTables()
        let q=try SQLiteStatement(db:connection.getHandle(),sql:"SELECT object_id,stable_id,hidden_token FROM vfs_file_slot_owners WHERE remote_path=? AND hidden_token IS NOT NULL AND retired=0 ORDER BY object_id;")
        q.bindText(remotePath,at:1)
        var result=[ManagedFileSlotHiddenOwnerProof]()
        while true {
            let rc=q.step();if rc==SQLITE_DONE {return result}
            guard rc==SQLITE_ROW else{throw VFSError.databaseError("Cannot inspect target hidden owners")}
            result.append(.init(objectId:q.columnText(at:0),stableId:q.columnText(at:1),acceptedDeleteToken:q.columnText(at:2),canonicalRemotePath:remotePath))
        }
    }

    /// Read-only exact target snapshot. A visible owner or unpublished
    /// reservation must never be reinterpreted as a deletion predecessor.
    public func hiddenFileSlotOwners(remotePath:String) throws -> [ManagedFileSlotHiddenOwnerProof] {
        return try connection.withTransaction {
            guard let slot=try fileSlotSnapshot(remotePath:remotePath) else{return []}
            guard slot.visibleOwner==nil,slot.reservation==nil else{
                throw StorageError.serverError(statusCode:423,message:"Managed move target has a visible or reserved owner")
            }
            let active=try activeHiddenFileSlotOwners(remotePath:remotePath)
            guard active.count==slot.activeHiddenOwners else{throw VFSError.databaseError("Target hidden owner snapshot changed")}
            return active
        }
    }

    private func validateTargetHiddenOwners(remotePath:String,captured:[ManagedFileSlotHiddenOwnerProof]) throws {
        // Allow an exactly captured old token to have retired before replay,
        // but no new or changed owner and no lost original token evidence.
        var seen=Set<String>()
        for proof in captured {
            guard proof.canonicalRemotePath==remotePath,seen.insert(proof.objectId).inserted,
                  !proof.acceptedDeleteToken.isEmpty,
                  let prior=try owner(proof.objectId),prior.stableId==proof.stableId,
                  prior.path==remotePath,prior.hiddenToken==proof.acceptedDeleteToken else {
                throw VFSError.databaseError("Managed move hidden target proof changed")
            }
        }
        let active=try activeHiddenFileSlotOwners(remotePath:remotePath)
        guard active.allSatisfy({captured.contains($0)}) else{
            throw StorageError.serverError(statusCode:423,message:"Managed move target has a new unproven hidden owner")
        }
    }

    /// Atomically project a durable, versioned same-key relocation. Keep the
    /// local owner/stable identity; the new ciphertext path is not an object ID.
    /// Unstarted-upload relocation can explicitly retain old hidden predecessors
    /// only when the caller's durable journal proves they cannot target the new
    /// path. In-flight moves need separate exact preceding-receipt handling.
    public func moveManagedFileOwner(id: String, expectedStableId: String, oldRemotePath: String,
                                     newCanonicalId: String, newParentId: String, newName: String,
                                     newRemotePath: String, allowPendingPredecessors: Bool = false,
                                     initialCanonicalSourceId: String? = nil,
                                     targetHiddenOwners: [ManagedFileSlotHiddenOwnerProof] = []) throws {
        try connection.withTransaction {
            guard let file = try fileItemRepo.getFile(id: id),
                  try itemAliasRepo.stableIdentifier(for: id) == expectedStableId else {
                throw VFSError.databaseError("Managed relocation lacks exact live owner evidence")
            }
            if try owner(id) == nil {
                // Called by durable journal replay only, with a source key
                // cryptographically derived by the VFS bridge. Register and
                // relocate in one transaction; failure rolls back enrollment.
                guard initialCanonicalSourceId == id, id.hasPrefix("file_"), !id.hasPrefix("file_pending_"),
                      file.remotePath == oldRemotePath, try fileSlotSnapshot(remotePath: oldRemotePath) == nil else {
                    throw VFSError.databaseError("Managed relocation cannot adopt an unproven source")
                }
                let h = try connection.getHandle()
                let slot = try SQLiteStatement(db: h, sql: "INSERT INTO vfs_file_slots(remote_path,canonical_id,parent_id,name,visible_owner) VALUES(?,?,?,?,?);")
                slot.bindText(oldRemotePath, at:1); slot.bindText(id, at:2); slot.bindText(file.parentId, at:3); slot.bindText(file.name, at:4); slot.bindText(id, at:5)
                guard slot.step() == SQLITE_DONE else { throw VFSError.databaseError("Cannot enroll initial relocation source slot") }
                let reg = try SQLiteStatement(db: h, sql: "INSERT INTO vfs_file_slot_owners(object_id,stable_id,remote_path) VALUES(?,?,?);")
                reg.bindText(id, at:1); reg.bindText(expectedStableId, at:2); reg.bindText(oldRemotePath, at:3)
                guard reg.step() == SQLITE_DONE else { throw VFSError.databaseError("Cannot enroll initial relocation owner") }
            }
            guard let row = try owner(id), row.stableId == expectedStableId, row.hiddenToken == nil, !row.retired else {
                throw VFSError.databaseError("Managed relocation lacks visible owner evidence")
            }
            // Exact replay after an earlier successfully projected transition.
            if row.path == newRemotePath, file.remotePath == newRemotePath, file.parentId == newParentId, file.name == newName {
                guard let target = try fileSlotSnapshot(remotePath: newRemotePath), target.visibleOwner == id,
                      target.canonicalId == newCanonicalId, target.parentId == newParentId, target.name == newName else {
                    throw VFSError.databaseError("Managed relocation replay target mismatch")
                }
                try validateTargetHiddenOwners(remotePath:newRemotePath,captured:targetHiddenOwners)
                return
            }
            guard oldRemotePath != newRemotePath, row.path == oldRemotePath, file.remotePath == oldRemotePath,
                  let source = try fileSlotSnapshot(remotePath: oldRemotePath), source.visibleOwner == id,
                  source.reservation == nil, allowPendingPredecessors || source.activeHiddenOwners == 0 else {
                throw StorageError.serverError(statusCode: 423, message: "Managed relocation source has unresolved owner state")
            }
            guard try !listChildren(parentId: newParentId).contains(where: { $0.id != id && $0.name.localizedCaseInsensitiveCompare(newName) == .orderedSame }) else {
                throw StorageError.serverError(statusCode: 409, message: "Managed relocation destination has an independent item")
            }
            let handle = try connection.getHandle()
            if let target = try fileSlotSnapshot(remotePath: newRemotePath) {
                guard target.canonicalId == newCanonicalId, target.parentId == newParentId, target.name == newName,
                      target.visibleOwner == nil, target.reservation == nil else {
                    throw StorageError.serverError(statusCode: 423, message: "Managed relocation destination has unresolved ownership")
                }
                try validateTargetHiddenOwners(remotePath:newRemotePath,captured:targetHiddenOwners)
                let attach = try SQLiteStatement(db: handle, sql: "UPDATE vfs_file_slots SET visible_owner=?,revision=revision+1 WHERE remote_path=? AND visible_owner IS NULL AND reserved_owner IS NULL AND revision=?;")
                attach.bindText(id, at: 1); attach.bindText(newRemotePath, at: 2); attach.bindInt64(target.revision, at: 3)
                guard attach.step() == SQLITE_DONE, SQLiteConnection.changesCount(on: handle) == 1 else { throw VFSError.databaseError("Managed relocation destination changed") }
            } else {
                guard targetHiddenOwners.isEmpty else {throw VFSError.databaseError("Managed relocation hidden target slot missing")}
                let insert = try SQLiteStatement(db: handle, sql: "INSERT INTO vfs_file_slots(remote_path,canonical_id,parent_id,name,visible_owner) VALUES(?,?,?,?,?);")
                insert.bindText(newRemotePath, at: 1); insert.bindText(newCanonicalId, at: 2); insert.bindText(newParentId, at: 3); insert.bindText(newName, at: 4); insert.bindText(id, at: 5)
                guard insert.step() == SQLITE_DONE else { throw VFSError.databaseError("Cannot create relocation target slot") }
            }
            let clear = try SQLiteStatement(db: handle, sql: "UPDATE vfs_file_slots SET visible_owner=NULL,revision=revision+1 WHERE remote_path=? AND visible_owner=? AND revision=?;")
            clear.bindText(oldRemotePath, at: 1); clear.bindText(id, at: 2); clear.bindInt64(source.revision, at: 3)
            guard clear.step() == SQLITE_DONE, SQLiteConnection.changesCount(on: handle) == 1 else { throw VFSError.databaseError("Managed relocation source changed") }
            let prior = try SQLiteStatement(db: handle, sql: "INSERT OR IGNORE INTO vfs_file_slot_prior_paths(object_id,stable_id,remote_path) VALUES(?,?,?);")
            prior.bindText(id, at: 1); prior.bindText(expectedStableId, at: 2); prior.bindText(oldRemotePath, at: 3)
            guard prior.step() == SQLITE_DONE else { throw VFSError.databaseError("Cannot preserve prior owner receipt path") }
            let relocate = try SQLiteStatement(db: handle, sql: "UPDATE vfs_file_slot_owners SET remote_path=? WHERE object_id=? AND stable_id=? AND remote_path=? AND hidden_token IS NULL AND retired=0;")
            relocate.bindText(newRemotePath, at: 1); relocate.bindText(id, at: 2); relocate.bindText(expectedStableId, at: 3); relocate.bindText(oldRemotePath, at: 4)
            guard relocate.step() == SQLITE_DONE, SQLiteConnection.changesCount(on: handle) == 1 else { throw VFSError.databaseError("Managed relocation owner changed") }
            try fileItemRepo.insertFile(id: id, name: newName, parentId: newParentId, size: file.size,
                encryptedName: String(newCanonicalId.dropFirst("file_".count)), remotePath: newRemotePath, modifiedAt: file.modifiedAt)
        }
    }

    func verifyExistingManagedFileWrite(id: String, parentId: String, name: String, remotePath: String) throws {
        guard let slot = try fileSlotSnapshot(remotePath: remotePath) else { return }
        guard let row = try owner(id), slot.visibleOwner == id, row.hiddenToken == nil, !row.retired,
              row.path == remotePath, slot.parentId == parentId, slot.name == name else {
            throw VFSError.databaseError("Managed slot write would overwrite a different logical owner")
        }
    }
}

extension VFSDatabase {
    public func isHiddenDirectoryDeleteEntry(_ id: String) throws -> Bool {
        try ensureFileSlotTables()
        let q = try SQLiteStatement(db: connection.getHandle(), sql: "SELECT 1 FROM vfs_hidden_directory_delete_entries WHERE object_id=?;")
        q.bindText(id, at: 1)
        let rc=q.step()
        guard rc == SQLITE_ROW || rc == SQLITE_DONE else { throw VFSError.databaseError("Cannot read hidden directory entry") }
        return rc == SQLITE_ROW
    }
    /// Match the retained local owner of an independent earlier deletion.
    /// The numeric retirement marker is checked against current membership
    /// by the enclosing tree; a missing row is not itself proof of retirement.
    public func excludedDirectoryDeleteOwnerRetired(
        objectId: String, stableId: String, parentId: String, name: String,
        entryPath: String, token: String, priorRootId: String
    ) throws -> Bool {
        try ensureFileSlotTables()
        let q = try SQLiteStatement(db: connection.getHandle(), sql: """
            SELECT retired FROM vfs_hidden_directory_delete_entries
            WHERE object_id=? AND stable_id=? AND root_id=? AND token=?
              AND parent_id=? AND name_key=? AND entry_path=?;
            """)
        q.bindText(objectId, at: 1); q.bindText(stableId, at: 2)
        q.bindText(priorRootId, at: 3); q.bindText(token, at: 4)
        q.bindText(parentId, at: 5); q.bindText(name.precomposedStringWithCanonicalMapping.lowercased(), at: 6)
        q.bindText(entryPath, at: 7)
        let rc = q.step()
        if rc == SQLITE_ROW { return q.columnInt64(at: 0) != 0 }
        guard rc == SQLITE_DONE else { throw VFSError.databaseError("Cannot inspect excluded directory owner") }

        // Ordinary file deletion owns a single file root. Do not accept a
        // file slot token as evidence for an unrelated hidden directory member.
        guard objectId == priorRootId, let row = try owner(objectId),
              row.stableId == stableId, row.path == entryPath, row.hiddenToken == token,
              let slot = try fileSlotSnapshot(remotePath: entryPath),
              slot.parentId == parentId, slot.name == name else {
            throw StorageError.indeterminateMutation("Directory snapshot excluded owner token changed")
        }
        return row.retired
    }

    public func hasPendingDirectoryDeleteAtPath(_ path: String) throws -> Bool {
        try ensureFileSlotTables()
        let q = try SQLiteStatement(db: connection.getHandle(), sql: "SELECT 1 FROM vfs_hidden_directory_delete_entries WHERE entry_path=? AND retired=0 LIMIT 1;")
        q.bindText(path, at: 1)
        let rc=q.step()
        guard rc == SQLITE_ROW || rc == SQLITE_DONE else { throw VFSError.databaseError("Cannot inspect directory deletion path ownership") }
        return rc == SQLITE_ROW
    }

    public func hasPendingDirectoryDeleteAtSlot(parentId: String, name: String, path: String) throws -> Bool {
        try ensureFileSlotTables()
        let q=try SQLiteStatement(db:connection.getHandle(),sql:"SELECT 1 FROM vfs_hidden_directory_delete_entries WHERE parent_id=? AND (name_key=? OR entry_path=?) AND retired=0 LIMIT 1;")
        q.bindText(parentId,at:1);q.bindText(name.precomposedStringWithCanonicalMapping.lowercased(),at:2);q.bindText(path,at:3)
        let rc=q.step()
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else {throw VFSError.databaseError("Cannot inspect directory deletion namespace slot")}
        return rc==SQLITE_ROW
    }

    private func exactHiddenTreeRecords(_ snapshot: AcceptedDirectoryDeleteSnapshot, token: String) throws -> Int {
        let q = try SQLiteStatement(db: connection.getHandle(), sql: "SELECT object_id,stable_id,parent_id,entry_path,retired FROM vfs_hidden_directory_delete_entries WHERE root_id=? AND token=?;")
        q.bindText(snapshot.root.objectId, at: 1); q.bindText(token, at: 2)
        var byID = Dictionary(uniqueKeysWithValues: snapshot.entries.map { ($0.objectId,$0) })
        var retired = 0
        while true {
            let rc=q.step()
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW, let entry=byID.removeValue(forKey:q.columnText(at:0)),
                  entry.stableId == q.columnText(at:1), entry.parentId == q.columnText(at:2), entry.entryPath == q.columnText(at:3) else {
                throw VFSError.databaseError("Hidden directory ownership changed")
            }
            retired += q.columnInt64(at:4) != 0 ? 1 : 0
        }
        guard byID.isEmpty else { throw VFSError.databaseError("Hidden directory token is incomplete") }
        return retired
    }
    @discardableResult
    public func validateHiddenDirectoryDeleteTree(_ snapshot: AcceptedDirectoryDeleteSnapshot, token: String) throws -> Bool {
        try ensureFileSlotTables()
        let retired = try exactHiddenTreeRecords(snapshot, token: token)
        guard retired == 0 || retired == snapshot.entries.count else { throw VFSError.databaseError("Partial local directory retirement") }
        return retired != 0
    }
    public func hideDirectoryDeleteTree(_ snapshot: AcceptedDirectoryDeleteSnapshot, token: String) throws {
        try ensureFileSlotTables()
        try connection.withTransaction {
            if try isHiddenDirectoryDeleteEntry(snapshot.root.objectId) {
                try validateHiddenDirectoryDeleteTree(snapshot, token: token); return
            }
            for e in snapshot.entries {
                guard try !isHiddenFileOwner(e.objectId) else { throw VFSError.databaseError("Directory child already owns another deletion") }
                let q = try SQLiteStatement(db: connection.getHandle(), sql: "INSERT INTO vfs_hidden_directory_delete_entries(object_id,stable_id,root_id,token,parent_id,name_key,entry_path) VALUES(?,?,?,?,?,?,?);")
                q.bindText(e.objectId, at: 1); q.bindText(e.stableId, at: 2); q.bindText(snapshot.root.objectId, at: 3)
                q.bindText(token, at: 4); q.bindText(e.parentId, at: 5)
                q.bindText(e.name.precomposedStringWithCanonicalMapping.lowercased(), at: 6); q.bindText(e.entryPath, at: 7)
                guard q.step() == SQLITE_DONE else { throw VFSError.databaseError("Cannot hide exact directory owner") }
            }
        }
    }
    /// Local-only final step of a cancelled directory-delete journal. The
    /// retired Finder IDs stay retired, but the same cloud UUIDs can be newly
    /// enumerated after the old exact overlay no longer owns their paths.
    public func releaseRestoredDirectoryDeleteTree(_ snapshot: AcceptedDirectoryDeleteSnapshot, token: String) throws {
        try ensureFileSlotTables()
        try connection.withTransaction {
            let q = try SQLiteStatement(db: connection.getHandle(), sql: "SELECT COUNT(*) FROM vfs_hidden_directory_delete_entries WHERE root_id=? AND token=?;")
            q.bindText(snapshot.root.objectId, at: 1); q.bindText(token, at: 2)
            guard q.step() == SQLITE_ROW else { throw VFSError.databaseError("Cannot inspect cancelled directory overlay") }
            let count = Int(q.columnInt64(at: 0)); _ = q.step()
            guard try snapshot.entries.allSatisfy({ entry in
                guard entry.stableId.hasPrefix("fp_") else { return false }
                return try itemAliasRepo.isRetired(entry.stableId)
            }) else {
                throw VFSError.databaseError("Cancelled directory identities were not retired")
            }
            if count == 0 { return } // already released; never touch newly enumerated rows
            guard count == snapshot.entries.count, try exactHiddenTreeRecords(snapshot, token: token) == count,
                  try getDirectory(id: snapshot.root.objectId) == nil else {
                throw VFSError.databaseError("Cancelled directory overlay is not fully retired")
            }
            let remove = try SQLiteStatement(db: connection.getHandle(), sql: "DELETE FROM vfs_hidden_directory_delete_entries WHERE root_id=? AND token=? AND retired=1;")
            remove.bindText(snapshot.root.objectId, at: 1); remove.bindText(token, at: 2)
            guard remove.step() == SQLITE_DONE, SQLiteConnection.changesCount(on: try connection.getHandle()) == count else {
                throw VFSError.databaseError("Cannot release exact cancelled directory overlay")
            }
        }
    }

    public func retireHiddenDirectoryDeleteTree(_ snapshot: AcceptedDirectoryDeleteSnapshot, token: String) throws {
        try ensureFileSlotTables()
        try connection.withTransaction {
            let retired = try exactHiddenTreeRecords(snapshot, token: token)
            if retired == snapshot.entries.count { return }
            guard retired == 0, try Set(subtreeItemIds(directoryId: snapshot.root.objectId)) == Set(snapshot.entries.map(\.objectId)) else {
                throw VFSError.databaseError("Directory changed before final local retirement")
            }
            // Cascade is safe only after proving the complete exact local set.
            try deleteDirectory(id: snapshot.root.objectId)
            let q = try SQLiteStatement(db: connection.getHandle(), sql: "UPDATE vfs_hidden_directory_delete_entries SET retired=1 WHERE root_id=? AND token=? AND retired=0;")
            q.bindText(snapshot.root.objectId, at: 1); q.bindText(token, at: 2)
            guard q.step() == SQLITE_DONE, SQLiteConnection.changesCount(on: try connection.getHandle()) == snapshot.entries.count else {
                throw VFSError.databaseError("Cannot retire exact directory snapshot")
            }
        }
    }
}

extension VFSDatabase {
    /// A pending directory can coexist with an older hidden owner only when
    /// the authoritative queue supplies that exact root-delete token.
    func validateDirectoryCreateSlot(id: String, stableId: String, parentId: String, name: String, remotePath: String,
                                     priorDeleteToken: String?, permittedVisibleId: String? = nil) throws {
        try ensureFileSlotTables()
        let normalized = name.precomposedStringWithCanonicalMapping.lowercased()
        guard try !listChildren(parentId: parentId).contains(where:{
            $0.id != permittedVisibleId && $0.name.precomposedStringWithCanonicalMapping.lowercased() == normalized
        }) else { throw StorageError.serverError(statusCode: 409, message: "Directory destination is already visible") }
        let q = try SQLiteStatement(db: connection.getHandle(), sql: """
            SELECT object_id,stable_id,root_id,token,entry_path FROM vfs_hidden_directory_delete_entries
            WHERE parent_id=? AND (name_key=? OR entry_path=?) AND retired=0;
            """)
        q.bindText(parentId, at: 1); q.bindText(normalized, at: 2); q.bindText(remotePath, at: 3)
        var active = false, exact = false
        while true {
            let rc=q.step(); if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW, q.columnText(at:0) != id, q.columnText(at:1) != stableId,
                  q.columnText(at:4) == remotePath else {
                throw StorageError.serverError(statusCode: 423, message: "Directory name retained by an unrelated deletion")
            }
            active = true
            if let priorDeleteToken, q.columnText(at:0)==q.columnText(at:2), q.columnText(at:3)==priorDeleteToken { exact = true }
        }
        if let priorDeleteToken, !exact {
            // Replay may reach insertion after the exact old root has retired.
            let retired = try SQLiteStatement(db: connection.getHandle(), sql: """
                SELECT 1 FROM vfs_hidden_directory_delete_entries WHERE object_id=root_id AND token=? AND entry_path=?
                AND parent_id=? AND object_id<>? AND stable_id<>? AND retired=1;
                """)
            retired.bindText(priorDeleteToken, at: 1); retired.bindText(remotePath, at: 2); retired.bindText(parentId, at: 3)
            retired.bindText(id, at: 4); retired.bindText(stableId, at: 5)
            guard !active, retired.step()==SQLITE_ROW else {
                throw StorageError.serverError(statusCode: 423, message: "Exact prior directory deletion token is unavailable")
            }
        } else if priorDeleteToken == nil, active {
            throw StorageError.serverError(statusCode: 423, message: "Directory destination waits for exact predecessor")
        }
    }
}

extension VFSDatabase {
    /// Locally blocked until the worker confirms the exact immutable move.
    public func hasPendingDirectoryMoveAtSlot(parentId: String, name: String, path: String) throws -> Bool {
        try ensureFileSlotTables()
        let key=name.precomposedStringWithCanonicalMapping.lowercased()
        let q=try SQLiteStatement(db:connection.getHandle(),sql:"""
            SELECT 1 FROM vfs_directory_move_projections WHERE released=0 AND
            ((old_parent=? AND (old_slot_key=? OR source_path=?)) OR (new_parent=? AND (new_slot_key=? OR target_path=?))) LIMIT 1;
            """)
        q.bindText(parentId,at:1);q.bindText(key,at:2);q.bindText(path,at:3)
        q.bindText(parentId,at:4);q.bindText(key,at:5);q.bindText(path,at:6)
        let rc=q.step()
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else {throw VFSError.databaseError("Cannot inspect retained directory MOVE slot")}
        return rc==SQLITE_ROW
    }

    func validateDirectoryMoveSlotPredecessor(id:String,stableId:String,parentId:String,name:String,path:String,
        priorMoveToken:String?,currentMoveSource:String?=nil,earlierSlotMoveTokens:[String]=[],sourceMoveToken:String?=nil) throws {
        try ensureFileSlotTables()
        let key=name.precomposedStringWithCanonicalMapping.lowercased()
        var exactSourceProjection=false
        if let sourceMoveToken,let currentMoveSource,let priorMoveToken,sourceMoveToken != priorMoveToken {
            let proof=try SQLiteStatement(db:connection.getHandle(),sql:"""
                SELECT 1 FROM vfs_directory_move_projections
                WHERE token=? AND object_id=? AND stable_id=? AND target_path=?;
                """)
            for (index,value) in [sourceMoveToken,id,stableId,currentMoveSource].enumerated() {proof.bindText(value,at:Int32(index+1))}
            guard proof.step()==SQLITE_ROW else {throw StorageError.indeterminateMutation("Exact source directory MOVE projection unavailable")}
            exactSourceProjection=true
        } else if sourceMoveToken != nil {
            throw StorageError.indeterminateMutation("Invalid source directory MOVE projection")
        }
        func exactPriorOwner(_ oldObject:String,_ oldStable:String,_ priorDestination:String) -> Bool {
            if oldObject==id || oldStable==stableId {
                return oldObject==id && oldStable==stableId && (currentMoveSource==priorDestination || exactSourceProjection)
            }
            return true
        }
        let q=try SQLiteStatement(db:connection.getHandle(),sql:"""
            SELECT token,object_id,stable_id,old_parent,old_slot_key,source_path,new_parent,new_slot_key,target_path
            FROM vfs_directory_move_projections WHERE released=0 AND
            ((old_parent=? AND (old_slot_key=? OR source_path=?)) OR (new_parent=? AND (new_slot_key=? OR target_path=?)));
            """)
        for (index,value) in [parentId,key,path,parentId,key,path].enumerated() {q.bindText(value,at:Int32(index+1))}
        let earlier=Set(earlierSlotMoveTokens)
        guard earlier.count==earlierSlotMoveTokens.count,
              earlier.isEmpty || (currentMoveSource != nil && priorMoveToken != nil && !earlier.contains(priorMoveToken!)) else {
            throw StorageError.indeterminateMutation("Invalid repeated directory MOVE slot proof")
        }
        var exact=false
        while true {
            let rc=q.step();if rc==SQLITE_DONE {break}
            guard rc==SQLITE_ROW,let priorMoveToken else {
                throw StorageError.serverError(statusCode:423,message:"Directory slot waits for an exact earlier MOVE-out")
            }
            let token=q.columnText(at:0)
            let fromSlot=q.columnText(at:3)==parentId && q.columnText(at:4)==key && q.columnText(at:5)==path
            let toSlot=q.columnText(at:6)==parentId && q.columnText(at:7)==key && q.columnText(at:8)==path
            if token==priorMoveToken,fromSlot,q.columnText(at:8) != path,
               exactPriorOwner(q.columnText(at:1),q.columnText(at:2),q.columnText(at:8)) {
                exact=true
            } else if earlier.contains(token),q.columnText(at:1)==id,q.columnText(at:2)==stableId,
                      fromSlot || toSlot {
                // The authoritative Sync graph supplied this immutable older
                // same-owner projection. Do not release or overwrite its token.
                continue
            } else {
                throw StorageError.serverError(statusCode:423,message:"Directory slot waits for an exact earlier MOVE-out")
            }
        }
        if let priorMoveToken,!exact {
            let released=try SQLiteStatement(db:connection.getHandle(),sql:"""
                SELECT object_id,stable_id,target_path FROM vfs_directory_move_projections
                WHERE token=? AND released=1 AND old_parent=? AND old_slot_key=? AND source_path=? AND target_path<>?;
                """)
            for (index,value) in [priorMoveToken,parentId,key,path,path].enumerated() {released.bindText(value,at:Int32(index+1))}
            guard released.step()==SQLITE_ROW,
                  exactPriorOwner(released.columnText(at:0),released.columnText(at:1),released.columnText(at:2)) else {
                throw StorageError.indeterminateMutation("Exact directory MOVE-out reservation unavailable")
            }
        }
    }

    public func hasExactDirectoryMoveProjection(objectId:String,stableId:String,parentId:String,name:String,path:String) throws -> Bool {
        try ensureFileSlotTables()
        let q=try SQLiteStatement(db:connection.getHandle(),sql:"""
            SELECT 1 FROM vfs_directory_move_projections WHERE object_id=? AND stable_id=? AND new_parent=?
                AND new_name=? AND target_path=? AND released=0 LIMIT 1;
            """)
        for (index,value) in [objectId,stableId,parentId,name,path].enumerated() {q.bindText(value,at:Int32(index+1))}
        let rc=q.step()
        guard rc==SQLITE_ROW || rc==SQLITE_DONE else {throw VFSError.databaseError("Cannot inspect exact directory MOVE projection")}
        return rc==SQLITE_ROW
    }

    public func hasExactDirectoryMoveToken(token:String,objectId:String,stableId:String,oldParent:String,oldName:String,
        sourcePath:String,newParent:String,newName:String,targetPath:String,priorDeleteToken:String?,priorMoveToken:String?=nil) throws -> Bool {
        try ensureFileSlotTables()
        let q=try SQLiteStatement(db:connection.getHandle(),sql:"""
            SELECT object_id,stable_id,old_parent,old_name,source_path,new_parent,new_name,target_path,prior_delete_token,prior_move_token
            FROM vfs_directory_move_projections WHERE token=?;
            """)
        q.bindText(token,at:1)
        let rc=q.step()
        if rc==SQLITE_DONE {return false}
        let values=[objectId,stableId,oldParent,oldName,sourcePath,newParent,newName,targetPath]
        guard rc==SQLITE_ROW,values.enumerated().allSatisfy({q.columnText(at:Int32($0.offset)).utf8.elementsEqual($0.element.utf8)}),
              q.columnOptionalText(at:8)==priorDeleteToken,q.columnOptionalText(at:9)==priorMoveToken else {throw VFSError.databaseError("Directory MOVE projection token was reused")}
        return true
    }

    /// Project only the root's presentation. Neither the directory UUID nor
    /// hashed descendants are rewritten; the old and new slots stay bound to
    /// the immutable accepted token until remote proof retires the reservation.
    public func projectAcceptedDirectoryMove(token:String,objectId:String,stableId:String,
        oldParent:String,oldName:String,sourcePath:String,newParent:String,newName:String,targetPath:String,
        priorDeleteToken:String?,priorMoveToken:String?=nil,earlierSlotMoveTokens:[String]=[],sourceMoveToken:String?=nil) throws {
        guard UUID(uuidString:token) != nil,UUID(uuidString:objectId) != nil,!stableId.isEmpty,sourcePath != targetPath else {
            throw VFSError.databaseError("Invalid directory MOVE projection")
        }
        try ensureFileSlotTables()
        try connection.withTransaction {
            let h=try connection.getHandle()
            if try hasExactDirectoryMoveToken(token:token,objectId:objectId,stableId:stableId,oldParent:oldParent,oldName:oldName,
                sourcePath:sourcePath,newParent:newParent,newName:newName,targetPath:targetPath,priorDeleteToken:priorDeleteToken,priorMoveToken:priorMoveToken) {return}
            guard let row=try getDirectory(id:objectId),
                  row.parentId==oldParent,row.name.utf8.elementsEqual(oldName.utf8),row.remotePath==sourcePath,
                  try itemAliasRepo.stableIdentifier(for:objectId)==stableId,try !isHiddenDirectoryDeleteEntry(objectId),
                  try !subtreeItemIds(directoryId:objectId).contains(newParent) else {
                throw StorageError.indeterminateMutation("Directory MOVE source or destination changed before projection")
            }
            try validateDirectoryCreateSlot(id:objectId,stableId:stableId,parentId:newParent,name:newName,remotePath:targetPath,
                                            priorDeleteToken:priorDeleteToken,permittedVisibleId:objectId)
            try validateDirectoryMoveSlotPredecessor(id:objectId,stableId:stableId,parentId:newParent,name:newName,path:targetPath,priorMoveToken:priorMoveToken,currentMoveSource:sourcePath,earlierSlotMoveTokens:earlierSlotMoveTokens,sourceMoveToken:sourceMoveToken)
            let key=newName.precomposedStringWithCanonicalMapping.lowercased()
            let i=try SQLiteStatement(db:h,sql:"""
                INSERT INTO vfs_directory_move_projections(token,object_id,stable_id,old_parent,old_name,old_slot_key,source_path,
                new_parent,new_name,new_slot_key,target_path,prior_delete_token,prior_move_token) VALUES(?,?,?,?,?,?,?,?,?,?,?,?,?);
                """)
            let binds=[token,objectId,stableId,oldParent,oldName,oldName.precomposedStringWithCanonicalMapping.lowercased(),sourcePath,
                      newParent,newName,key,targetPath]
            for (index,value) in binds.enumerated() {i.bindText(value,at:Int32(index+1))}
            i.bindOptionalText(priorDeleteToken,at:12);i.bindOptionalText(priorMoveToken,at:13)
            guard i.step()==SQLITE_DONE else {throw VFSError.databaseError("Cannot own exact directory MOVE slots")}
            // The same-ID branch changes the root row only; DirectoryRepository
            // only rewrites descendant identities/paths for a different ID.
            try moveDirectory(oldId:objectId,newId:objectId,newName:newName,newParentId:newParent,newRemotePath:targetPath)
        }
    }

    public func releaseAcceptedDirectoryMoveSlots(token:String,objectId:String,stableId:String,sourcePath:String,targetPath:String) throws {
        try ensureFileSlotTables()
        try connection.withTransaction {
            let h=try connection.getHandle()
            let q=try SQLiteStatement(db:h,sql:"""
                UPDATE vfs_directory_move_projections SET released=1 WHERE token=? AND object_id=? AND stable_id=? AND source_path=? AND target_path=?;
                """)
            for (index,value) in [token,objectId,stableId,sourcePath,targetPath].enumerated() {q.bindText(value,at:Int32(index+1))}
            guard q.step()==SQLITE_DONE,SQLiteConnection.changesCount(on:h)==1 else {
                throw VFSError.databaseError("Cannot release unrelated directory MOVE slots")
            }
        }
    }
}
