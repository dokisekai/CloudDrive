import Foundation
import CloudDriveContracts
import CloudDrivePersistence

/// WAL 远端成功后需要与同一 completion receipt 一起重放的本地提交信息。
/// 独立小结构避免把执行期 WALQueueItem 扩成 Codable，也保持旧 journal 解码兼容。
struct SyncWALCompletion: Codable {
    var operationId: String
    var objectId: String
    var generationId: String
    var operationType: String
}

/// Immutable local scope observed by read-only deletion verification.
struct DeletionProofSnapshot: Codable {
    let root: FileMetadata?
    let descendants: [FileMetadata]
    let isDirectory: Bool
}

struct SyncCompletionReceipt: Codable {
    var item: SyncQueueItem
    var etag: String?
    var remotePath: String?
    var replacement: FileMetadata?
    var stagedPath: String?
    var deleted: Bool
    var metadataFallback: FileMetadata?
    var wal: SyncWALCompletion? = nil
    /// The real sync_queue row is independently UUID-ed from the WAL operation.
    /// Persist the resolved identity so replay never has to infer it again.
    var legacyItemId: String? = nil
    /// Stable VFS identity captured before the first remote upload attempt. Optional
    /// decoding keeps pre-upgrade receipts readable; replay handles nil fail-closed.
    var sourceStableId: String? = nil
    var deletionProof: DeletionProofSnapshot? = nil
    var directoryCreationProof: DirectoryCreationPhysicalReceipt? = nil
    var directoryMoveProof: DirectoryCreationPhysicalReceipt? = nil
}

/// Durable relocation intent for an accepted-but-unstarted pending upload that
/// the user renamed/moved S→M. It records the exact identities and every field
/// needed to roll the VFS, legacy metadata, legacy queue and sync_v2 rows forward
/// idempotently after a crash, without inventing a second operation/generation.
struct SyncPendingRelocation: Codable, Equatable {
    var relocationId: String
    var vaultId: String
    var oldObjectId: String
    var newObjectId: String
    var oldParentId: String?
    var newParentId: String
    var newName: String
    var oldRemotePath: String?
    var newRemotePath: String
    var isEncrypted: Bool
    var sourceStableId: String
    var operationId: String?
    var generationId: String?
    var legacyItemId: String?
    var payloadPath: String
    var payloadSHA256: String?
    var acceptedSize: Int64
    var acceptedModifiedAt: Date?
    var expectedETag: String?
    var createdAt: Date

    var journalId: String { "relocation:\(relocationId)" }
}

struct SyncCreateForkOrigin: Codable, Equatable {
    var operationId: String
    var objectId: String
    var generationId: String?
    var sourceStableId: String?
}

/// Immutable, preallocated ownership record for one new-file acceptance.
/// The journal is written before payload publication, VFS registration or either
/// sync track. Every replay uses these exact identifiers; no path/hash pairing is
/// used to establish ownership.
struct SyncCreateAcceptance: Codable, Equatable {
    var acceptanceId: String
    var vaultId: String
    var generationId: String
    var operationId: String
    var legacyItemId: String
    var stableId: String
    var metadata: FileMetadata
    var targetPath: String
    var vfsRemotePath: String
    var payloadSourcePath: String
    var payloadTemporaryPath: String
    var payloadPath: String
    var payloadSHA256: String
    var isEncrypted: Bool
    var isExcluded: Bool
    var createdAt: Date
    var origin: SyncCreateForkOrigin?

    var journalId: String { "createAcceptance:\(acceptanceId)" }
}

/// Immutable identity of a single upload generation proven never dispatched.
struct UnsentMutationCancellation: Codable, Equatable {
    let operationId: String
    let generationId: String
    let legacyItemId: String
}

struct UnsentUploadOwnerContext: Codable, Equatable {
    let vaultId: String
    let objectId: String
    let stableId: String
    let targetPath: String
    let baseETag: String?
    let predecessorOperationId: String?
}

struct DirectoryUnsentMutationCancellation: Codable, Equatable {
    let owner: UnsentUploadOwnerContext
    let kind: String
    let upload: UnsentMutationCancellation
}

/// Exact ordinary-file delete acceptance. Never infer an old owner from its name.
struct SyncFileDeleteAcceptance: Codable, Equatable {
    let acceptanceId: String
    let vaultId: String
    let objectId: String
    let stableId: String
    let parentId: String
    let name: String
    let targetPath: String
    let baseETag: String?
    let predecessorOperationId: String?
    let operationId: String
    let generationId: String
    let legacyItemId: String
    let createdAt: Date
    var cancelledUnsentCreate: UnsentMutationCancellation? = nil
    var cancelledUnsentEdit: UnsentMutationCancellation? = nil
    var cancellationOwner: UnsentUploadOwnerContext {
        UnsentUploadOwnerContext(vaultId: vaultId, objectId: objectId, stableId: stableId, targetPath: targetPath,
            baseETag: baseETag, predecessorOperationId: predecessorOperationId)
    }
    var journalId: String { "fileDeleteAcceptance:" + acceptanceId }
}

/// Durable local restoration after a verified pre-dispatch version conflict.
struct SyncFileDeleteConflictRestore: Codable, Equatable {
    let deletion: SyncFileDeleteAcceptance
    let observed: FileMetadata
    let restoredStableId: String
    var journalId: String { "fileDeleteConflictRestore:" + deletion.acceptanceId }
    var gateId: String { "conflict-restore:" + deletion.acceptanceId }
}

/// Exact target release authority. A hidden owner is backed by its durable
/// delete token; an already-projected move-out has its own immutable intent.
struct SyncFileMoveTargetRelease: Codable, Equatable {
    let kind: String
    let operationId: String
    let generationId: String
    let sequence: Int64
    let legacyItemId: String
    let objectId: String
    let stableId: String
    let acceptanceId: String
    let releasedPath: String
    let hiddenOwner: ManagedFileSlotHiddenOwnerProof?
}

struct SyncFileMoveAcceptance: Codable, Equatable {
    let acceptanceId: String
    let vaultId: String
    let objectId: String
    let stableId: String
    let oldParentId: String
    let oldName: String
    let sourcePath: String
    let newCanonicalId: String
    let newParentId: String
    let newName: String
    let targetPath: String
    let baseETag: String?
    let predecessorOperationId: String?
    let operationId: String
    let generationId: String
    let legacyItemId: String
    let createdAt: Date
    // Optional for historical accepted ordinary MOVE journals.
    var targetReleases: [SyncFileMoveTargetRelease]? = nil
    var targetHiddenOwners: [ManagedFileSlotHiddenOwnerProof] {
        (targetReleases ?? []).compactMap(\.hiddenOwner)
    }
    var journalId: String { "fileMoveAcceptance:" + acceptanceId }
}

struct SyncDirectoryCreateAcceptance: Codable, Equatable {
    let acceptanceId: String
    let operationId: String
    let generationId: String
    let legacyItemId: String
    let vaultId: String
    let objectId: String
    let stableId: String
    let parentId: String
    let name: String
    let targetPath: String
    let priorDeleteOperationId: String?
    let priorDeleteToken: String?
    var priorMoveToken: String? = nil
    let createdAt: Date
    var journalId: String { "directoryCreateAcceptance:" + acceptanceId }
    var metadata: FileMetadata {
        FileMetadata(fileId: objectId, name: name, parentId: parentId, isDirectory: true,
                     syncStatus: .pendingUpload, remotePath: targetPath, localModifiedAt: createdAt)
    }
}

struct SyncDirectoryMoveAcceptance: Codable, Equatable {
    let operationId:String
    let generationId:String
    let legacyItemId:String
    let projection:AcceptedDirectoryMoveProjection
    let sourceBaseline:DirectoryCreationPhysicalReceipt?
    let sourcePredecessor:DirectoryDeletePredecessor?
    let childPredecessors:[DirectoryDeletePredecessor]
    let targetPredecessorOperationId:String?
    let createdAt:Date
    // Explicit opt-in only; older journal entries without a receipt and
    // predecessor must not be interpreted as deferred source proof.
    var deferredSourceProof:Bool? = nil
    var journalId:String {"directoryMoveAcceptance:"+projection.acceptanceToken}
}

struct DirectoryDeletePredecessor: Codable, Equatable {
    let operationId: String
    let generationId: String
    let sequence: Int64
    let objectId: String
    let stableId: String
    let targetPath: String
    let kind: String
}

struct DirectoryMovePathDelta:Codable,Equatable {
    let operationId:String
    let generationId:String
    let sequence:Int64
    let objectId:String
    let stableId:String
    let isDirectory:Bool
    let oldParentId:String
    let newParentId:String
    let sourcePath:String
    let targetPath:String
}

struct SyncDirectoryDeleteAcceptance: Codable, Equatable {
    let acceptanceId: String
    let operationId: String
    let generationId: String
    let legacyItemId: String
    let snapshot: AcceptedDirectoryDeleteSnapshot
    let physicalProofs: [AcceptedDirectoryPhysicalDeleteProof]?
    let deferredPredecessors: [DirectoryDeletePredecessor]?
    let moveDeltas: [DirectoryMovePathDelta]?
    let createdAt: Date
    // Explicit opt-in. Older missing physical proof journals remain invalid.
    var deferAllPhysicalProof: Bool? = nil
    // New normal single-writer directory intents use background per-directory traversal.
    var singleWriterTraversal: Bool? = nil
    var cancelledChildUploads: [DirectoryUnsentMutationCancellation]? = nil
    var journalId: String { "directoryDeleteAcceptance:" + acceptanceId }
}

struct SyncCommitEntry: Codable {
    enum Kind: String, Codable { case enqueue, completion, createAcceptance, relocation, fileDeleteAcceptance, fileMoveAcceptance, directoryDeleteAcceptance, directoryCreateAcceptance, directoryMoveAcceptance, fileDeleteConflictRestore, directoryDeleteConflictRestore }
    var id: String
    var kind: Kind
    var item: SyncQueueItem?
    var metadataBefore: FileMetadata?
    var metadataPrepared: FileMetadata?
    var receipt: SyncCompletionReceipt?
    var createAcceptance: SyncCreateAcceptance? = nil
    var relocation: SyncPendingRelocation? = nil
    var acceptedDeleteWAL: SyncWALCompletion? = nil
    var fileDeleteAcceptance: SyncFileDeleteAcceptance? = nil
    var fileDeleteConflictRestore: SyncFileDeleteConflictRestore? = nil
    var directoryDeleteConflictRestore: SyncDirectoryDeleteAcceptance? = nil
    var directoryDeleteConflictReadyToRelease: Bool? = nil
    var fileMoveAcceptance: SyncFileMoveAcceptance? = nil
    var directoryDeleteAcceptance: SyncDirectoryDeleteAcceptance? = nil
    var directoryCreateAcceptance: SyncDirectoryCreateAcceptance? = nil
    var directoryMoveAcceptance: SyncDirectoryMoveAcceptance? = nil
}

struct SyncCommitJournalContents {
    var entries: [SyncCommitEntry]
    var malformedEntryIDs: Set<String>
}

/// A commit lease contains one or more commitGeneration/commitMove → legacy-enqueue
/// pairs. The handoff lives only for that synchronous scope; an old WAL commit can
/// therefore never be consumed by a later legacy-only enqueue on the same thread.
private struct PendingWALLegacyLink {
    let operationId: String
    let vaultId: String
    let objectId: String
    let operationType: String
    let payloadPath: String?
    let name: String
    let parentId: String?
    let sourcePath: String?
    let targetPath: String
    let isDirectory: Bool

    func matches(_ item: SyncQueueItem) -> Bool {
        if let itemVault = item.vaultId, itemVault != vaultId { return false }
        switch (operationType, item.operation) {
        case ("createFile", .upload(let id, let localPath, let remotePath)),
             ("modifyContent", .upload(let id, let localPath, let remotePath)):
            return id == objectId && localPath == payloadPath && remotePath == targetPath
        case ("createFile", .encryptedUpload(let id, let fileName, let parent, let localPath, _)),
             ("modifyContent", .encryptedUpload(let id, let fileName, let parent, let localPath, _)):
            return id == objectId && fileName == name && parent == parentId && localPath == payloadPath
        case ("createDir", .createDirectory(let id, let directoryName, let parent, let remotePath)),
             ("createDir", .encryptedCreateDirectory(let id, let directoryName, let parent, let remotePath, _)):
            return id == objectId && directoryName == name && parent == parentId && remotePath == targetPath && isDirectory
        case ("move", .move(let id, let source, let target)):
            return id == objectId && source == sourcePath && target == targetPath
        case ("delete", .delete(let id, let remotePath)):
            return id == objectId && remotePath == targetPath
        case ("delete", .deleteItem(let id, let remotePath, let directory, _, _)):
            return id == objectId && remotePath == targetPath && directory == isDirectory
        default:
            return false
        }
    }
}

private final class WALLegacyLinkScope {
    var candidates: [PendingWALLegacyLink] = []
}

enum SyncWALLegacyLinkHandoff {
    private static let scopeKey = "CloudDrive.sync.wal-legacy-link-scope"

    static func withScope<Result>(_ action: () throws -> Result) rethrows -> Result {
        let values = Thread.current.threadDictionary
        let previous = values[scopeKey]
        values[scopeKey] = WALLegacyLinkScope()
        defer {
            if let previous { values[scopeKey] = previous }
            else { values.removeObject(forKey: scopeKey) }
        }
        return try action()
    }

    static func register(operationId: String, vaultId: String, objectId: String,
                         operationType: String, payloadPath: String?, name: String,
                         parentId: String?, sourcePath: String?, targetPath: String,
                         isDirectory: Bool) {
        guard let scope = Thread.current.threadDictionary[scopeKey] as? WALLegacyLinkScope else { return }
        scope.candidates.append(PendingWALLegacyLink(
            operationId: operationId, vaultId: vaultId, objectId: objectId,
            operationType: operationType, payloadPath: payloadPath, name: name,
            parentId: parentId, sourcePath: sourcePath, targetPath: targetPath,
            isDirectory: isDirectory))
    }

    static func consume(_ item: SyncQueueItem) -> String? {
        guard let scope = Thread.current.threadDictionary[scopeKey] as? WALLegacyLinkScope else { return nil }
        let matches = scope.candidates.enumerated().filter { $0.element.matches(item) }
        // Identical commits cannot be distinguished without an explicit handoff.
        // Refuse to guess; leaving the mirror unlinked is safe and blocks heuristic deletion.
        guard matches.count == 1, let match = matches.first else { return nil }
        scope.candidates.remove(at: match.offset)
        return match.element.operationId
    }
}

extension OfflineSyncQueue {
    func protectVolatileCompletion(operationId: String) {
        confirmedCompletionLock.withLock { volatileConfirmedCompletionIDs.insert(operationId) }
    }

    func unprotectVolatileCompletion(operationId: String) {
        confirmedCompletionLock.withLock { volatileConfirmedCompletionIDs.remove(operationId) }
    }

    func hasVolatileCompletion(operationId: String) -> Bool {
        confirmedCompletionLock.withLock { volatileConfirmedCompletionIDs.contains(operationId) }
    }

    func hasProtectedCompletion(operationId: String) throws -> Bool {
        if hasVolatileCompletion(operationId: operationId) { return true }
        return try hasCommitEntry(id: "completion:" + operationId)
    }

    /// Only a decodable receipt can be replayed directly. A malformed completion
    /// still protects against writes through hasProtectedCompletion, but claimed
    /// upload recovery must be allowed to rebuild it through strict content proof.
    func hasReplayableCompletion(operationId: String) throws -> Bool {
        if hasVolatileCompletion(operationId: operationId) { return true }
        guard let entry = try validCommitEntry(id: "completion:" + operationId) else { return false }
        return entry.kind == .completion && entry.receipt != nil
    }

    func hasValidCommitEntry(id: String) throws -> Bool {
        try validCommitEntry(id: id) != nil
    }

    /// Validate every identity before any completion side effect. In particular,
    /// completion:A may never finalize receipt.item.id=B. WAL receipts retain the
    /// current WAL-first ownership rules; an optional legacy mirror is accepted
    /// only through its exact durable forward link.
    func validateCompletionReceiptIdentity(_ receipt: SyncCompletionReceipt,
                                           entryId: String) throws {
        guard try isCompletionReceiptIdentityValid(receipt, entryId: entryId) else {
            throw SyncError.operationFailed(
                "Invalid completion receipt identity (entry=\(entryId), item=\(receipt.item.id), wal=\(receipt.wal?.operationId ?? "nil"))")
        }
    }

    private func isCompletionReceiptIdentityValid(_ receipt: SyncCompletionReceipt,
                                                  entryId: String) throws -> Bool {
        let item = receipt.item
        guard entryId == "completion:\(item.id)" else { return false }
        if let wal = receipt.wal {
            if wal.operationId == item.id {
                // WAL-first: the claimed WAL operation owns the receipt.
                guard wal.objectId == item.operation.fileId else { return false }
            } else {
                // Legacy-first: the only permitted mismatch is the exact durable
                // reverse link L→O. The upload row must be the one linked to this
                // WAL operation; no path/timestamp inference is accepted.
                guard try legacyItemId(forWALOperation: wal.operationId) == item.id,
                      wal.objectId == item.operation.fileId else { return false }
            }
            guard try legacyItemId(forWALOperation: wal.operationId) == receipt.legacyItemId else {
                return false
            }
        } else if let legacyItemId = receipt.legacyItemId, legacyItemId != item.id {
            return false
        }
        return true
    }

    private func decodedCommitEntry(id: String, json: String) throws -> SyncCommitEntry? {
        guard let entry = try? JSONDecoder().decode(
            SyncCommitEntry.self, from: Data(json.utf8)), entry.id == id else { return nil }
        if entry.kind == .completion {
            guard let receipt = entry.receipt,
                  try isCompletionReceiptIdentityValid(receipt, entryId: id) else { return nil }
        }
        return entry
    }

    private func validCommitEntry(id: String) throws -> SyncCommitEntry? {
        try checkMigrationIfNeeded()
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: "SELECT entry_json FROM sync_commit_journal WHERE id = ?;")
        statement.bindText(id, at: 1)
        let code = statement.step()
        if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else {
            throw SyncError.operationFailed("Cannot read sync commit journal (SQLite \(code))")
        }
        return try decodedCommitEntry(id: id, json: statement.columnText(at: 0))
    }

    /// Insert an accepted mirror and its exact WAL identity in the same legacy DB transaction.
    func insertAcceptedItem(_ item: SyncQueueItem, explicitWALOperationId: String? = nil) throws {
        let scoped = SyncWALLegacyLinkHandoff.consume(item)
        if let explicitWALOperationId, let scoped, scoped != explicitWALOperationId {
            throw SyncError.operationFailed("Explicit WAL deletion receipt disagrees with the scoped handoff")
        }
        let walOperationId = explicitWALOperationId ?? scoped
        try insertItemInternal(item)
        if let walOperationId {
            try linkLegacyItem(id: item.id, toWALOperation: walOperationId)
        }
    }

    /// Internal for recovery tests and for the atomic accepted-item insertion above.
    func linkLegacyItem(id: String, toWALOperation operationId: String) throws {
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: """
            INSERT INTO sync_wal_legacy_links(wal_operation_id, legacy_item_id) VALUES (?, ?);
            """)
        statement.bindText(operationId, at: 1)
        statement.bindText(id, at: 2)
        guard statement.step() == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Cannot persist WAL legacy identity link")
        }
    }

    /// Resolve only a durable, still-existing mirror. No path/timestamp heuristic is
    /// allowed to substitute a different operation for this identity.
    func legacyItemId(forWALOperation operationId: String) throws -> String? {
        try checkMigrationIfNeeded()
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: """
            SELECT link.legacy_item_id
            FROM sync_wal_legacy_links link
            JOIN sync_queue item ON item.id = link.legacy_item_id
            WHERE link.wal_operation_id = ? LIMIT 1;
            """)
        statement.bindText(operationId, at: 1)
        let code = statement.step()
        if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode else {
            throw SyncError.operationFailed("Cannot resolve WAL legacy identity link (SQLite \(code))")
        }
        return statement.columnOptionalText(at: 0)
    }

    func persistCommitEntry(_ entry: SyncCommitEntry) throws {
        if entry.kind == .completion {
            guard let receipt = entry.receipt else {
                throw SyncError.operationFailed("Invalid completion journal")
            }
            try validateCompletionReceiptIdentity(receipt, entryId: entry.id)
        }
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            let statement = try SQLiteStatement(db: try conn.getHandle(), sql: "INSERT INTO sync_commit_journal(id, entry_json) VALUES (?, ?) ON CONFLICT(id) DO UPDATE SET entry_json = excluded.entry_json;")
            statement.bindText(entry.id, at: 1)
            statement.bindText(String(decoding: try JSONEncoder().encode(entry), as: UTF8.self), at: 2)
            guard statement.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot persist sync commit intent") }
            if let movement=entry.directoryMoveAcceptance {
                guard entry.id==movement.journalId else {throw SyncError.operationFailed("Directory MOVE journal identity mismatch")}
                let gate=try SQLiteStatement(db:try conn.getHandle(),sql:"INSERT OR IGNORE INTO sync_relocation_gates(relocation_id,legacy_item_id,wal_operation_id) VALUES (?,?,?);")
                gate.bindText(movement.projection.acceptanceToken,at:1);gate.bindText(movement.legacyItemId,at:2);gate.bindText(movement.operationId,at:3)
                guard gate.step()==SQLiteStatement.doneCode else {throw SyncError.operationFailed("Cannot gate directory MOVE acceptance")}
            }
            if let creation = entry.directoryCreateAcceptance {
                guard entry.id == creation.journalId else { throw SyncError.operationFailed("Directory create intent identity mismatch") }
                let gate = try SQLiteStatement(db: try conn.getHandle(), sql: "INSERT OR IGNORE INTO sync_relocation_gates(relocation_id,legacy_item_id,wal_operation_id) VALUES (?,?,?);")
                gate.bindText(creation.acceptanceId, at: 1); gate.bindText(creation.legacyItemId, at: 2); gate.bindText(creation.operationId, at: 3)
                guard gate.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot gate directory create acceptance") }
            }
            if let deletion = entry.directoryDeleteAcceptance {
                guard entry.id == deletion.journalId else { throw SyncError.operationFailed("Directory delete intent identity mismatch") }
                let gate = try SQLiteStatement(db: try conn.getHandle(), sql: "INSERT OR IGNORE INTO sync_relocation_gates(relocation_id,legacy_item_id,wal_operation_id) VALUES (?,?,?);")
                gate.bindText(deletion.acceptanceId, at: 1); gate.bindText(deletion.legacyItemId, at: 2); gate.bindText(deletion.operationId, at: 3)
                guard gate.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot gate directory delete snapshot") }
            }
            if let movement = entry.fileMoveAcceptance {
                guard entry.id == movement.journalId else { throw SyncError.operationFailed("File move intent identity mismatch") }
                let gate = try SQLiteStatement(db: try conn.getHandle(), sql: "INSERT OR IGNORE INTO sync_relocation_gates(relocation_id,legacy_item_id,wal_operation_id) VALUES (?,?,?);")
                gate.bindText(movement.acceptanceId, at: 1); gate.bindText(movement.legacyItemId, at: 2); gate.bindText(movement.operationId, at: 3)
                guard gate.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot gate file move") }
            }
            if let restore = entry.directoryDeleteConflictRestore {
                guard entry.id == "directoryDeleteConflictRestore:" + restore.acceptanceId else { throw SyncError.operationFailed("Directory restore journal identity mismatch") }
                let gate = try SQLiteStatement(db: try conn.getHandle(), sql: "INSERT OR IGNORE INTO sync_relocation_gates(relocation_id,legacy_item_id,wal_operation_id) VALUES (?,?,?);")
                gate.bindText(entry.id, at: 1); gate.bindText(restore.legacyItemId, at: 2); gate.bindText(restore.operationId, at: 3)
                guard gate.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot gate directory conflict restoration") }
            }
            if let restore = entry.fileDeleteConflictRestore {
                guard entry.id == restore.journalId else { throw SyncError.operationFailed("Delete conflict journal identity mismatch") }
                let gate = try SQLiteStatement(db: try conn.getHandle(), sql: "INSERT OR IGNORE INTO sync_relocation_gates(relocation_id,legacy_item_id,wal_operation_id) VALUES (?,?,?);")
                gate.bindText(restore.gateId, at: 1); gate.bindText(restore.deletion.legacyItemId, at: 2); gate.bindText(restore.deletion.operationId, at: 3)
                guard gate.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot gate delete conflict restoration") }
            }
            if let deletion = entry.fileDeleteAcceptance {
                guard entry.id == deletion.journalId else { throw SyncError.operationFailed("File delete intent identity mismatch") }
                let gate = try SQLiteStatement(db: try conn.getHandle(), sql: "INSERT OR IGNORE INTO sync_relocation_gates(relocation_id,legacy_item_id,wal_operation_id) VALUES (?,?,?);")
                gate.bindText(deletion.acceptanceId, at: 1); gate.bindText(deletion.legacyItemId, at: 2); gate.bindText(deletion.operationId, at: 3)
                guard gate.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot gate file deletion") }
            }
            if let relocation = entry.relocation {
                guard entry.id == relocation.journalId else {
                    throw SyncError.operationFailed("Relocation journal identity mismatch")
                }
                let gate = try SQLiteStatement(db: try conn.getHandle(), sql: """
                    INSERT INTO sync_relocation_gates(relocation_id, legacy_item_id, wal_operation_id)
                    VALUES (?,?,?)
                    ON CONFLICT(relocation_id) DO UPDATE SET
                        legacy_item_id = excluded.legacy_item_id,
                        wal_operation_id = excluded.wal_operation_id;
                    """)
                gate.bindText(relocation.relocationId, at: 1)
                gate.bindOptionalText(relocation.legacyItemId, at: 2)
                gate.bindOptionalText(relocation.operationId, at: 3)
                guard gate.step() == SQLiteStatement.doneCode else {
                    throw SyncError.operationFailed("Cannot persist relocation scheduler gate")
                }
            }
        }
    }

    func ensureRelocationGate(_ relocation: SyncPendingRelocation) throws {
        try checkMigrationIfNeeded()
        let gate = try SQLiteStatement(db: try conn.getHandle(), sql: """
            INSERT INTO sync_relocation_gates(relocation_id, legacy_item_id, wal_operation_id)
            VALUES (?,?,?)
            ON CONFLICT(relocation_id) DO UPDATE SET
                legacy_item_id = excluded.legacy_item_id,
                wal_operation_id = excluded.wal_operation_id;
            """)
        gate.bindText(relocation.relocationId, at: 1)
        gate.bindOptionalText(relocation.legacyItemId, at: 2)
        gate.bindOptionalText(relocation.operationId, at: 3)
        guard gate.step() == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Cannot restore relocation scheduler gate")
        }
    }

    func hasRelocationGate(walOperationId: String) throws -> Bool {
        try checkMigrationIfNeeded()
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: """
            SELECT 1 FROM sync_relocation_gates WHERE wal_operation_id = ? LIMIT 1;
            """)
        statement.bindText(walOperationId, at: 1)
        switch statement.step() {
        case SQLiteStatement.rowCode: return true
        case SQLiteStatement.doneCode: return false
        default: throw SyncError.operationFailed("Cannot inspect relocation scheduler gate")
        }
    }

    /// Gate IDs for exactly these participants. Used before allocating a second
    /// intent so the first gate can never be orphaned by a later destination.
    func relocationGateIDs(legacyItemId: String?, walOperationId: String?) throws -> [String] {
        try checkMigrationIfNeeded()
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: """
            SELECT relocation_id FROM sync_relocation_gates
            WHERE (? IS NOT NULL AND legacy_item_id = ?)
               OR (? IS NOT NULL AND wal_operation_id = ?)
            ORDER BY rowid;
            """)
        statement.bindOptionalText(legacyItemId, at: 1)
        statement.bindOptionalText(legacyItemId, at: 2)
        statement.bindOptionalText(walOperationId, at: 3)
        statement.bindOptionalText(walOperationId, at: 4)
        var ids: [String] = []
        while true {
            let code = statement.step()
            if code == SQLiteStatement.doneCode { break }
            guard code == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Cannot inspect relocation scheduler gates")
            }
            ids.append(statement.columnText(at: 0))
        }
        return ids
    }

    func pendingRelocation(id: String) throws -> SyncPendingRelocation? {
        let journalId = id.hasPrefix("relocation:") ? id : "relocation:\(id)"
        let contents = try commitJournalContents()
        if contents.malformedEntryIDs.contains(journalId) {
            throw SyncError.operationFailed("Corrupted relocation journal")
        }
        return contents.entries.first {
            $0.id == journalId && $0.kind == .relocation
        }?.relocation
    }

    func removeRelocationGate(relocationId: String) throws {
        let gate = try SQLiteStatement(db: try conn.getHandle(), sql: """
            DELETE FROM sync_relocation_gates WHERE relocation_id = ?;
            """)
        gate.bindText(relocationId, at: 1)
        guard gate.step() == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Cannot remove orphan relocation gate")
        }
    }

    func finishRelocationIntent(_ relocation: SyncPendingRelocation) throws {
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            let journal = try SQLiteStatement(db: try conn.getHandle(), sql: """
                DELETE FROM sync_commit_journal WHERE id = ?;
                """)
            journal.bindText(relocation.journalId, at: 1)
            guard journal.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot retire relocation intent")
            }
            // Participant identity is the belt-and-braces cleanup: even a gate
            // orphaned by an older build cannot keep the row blocked forever.
            let gate = try SQLiteStatement(db: try conn.getHandle(), sql: """
                DELETE FROM sync_relocation_gates
                WHERE relocation_id = ?
                   OR (? IS NOT NULL AND legacy_item_id = ?)
                   OR (? IS NOT NULL AND wal_operation_id = ?);
                """)
            gate.bindText(relocation.relocationId, at: 1)
            gate.bindOptionalText(relocation.legacyItemId, at: 2)
            gate.bindOptionalText(relocation.legacyItemId, at: 3)
            gate.bindOptionalText(relocation.operationId, at: 4)
            gate.bindOptionalText(relocation.operationId, at: 5)
            guard gate.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot retire relocation scheduler gate")
            }
        }
    }

    func commitJournalContents() throws -> SyncCommitJournalContents {
        try checkMigrationIfNeeded()
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: "SELECT id, entry_json FROM sync_commit_journal ORDER BY rowid;")
        var contents = SyncCommitJournalContents(entries: [], malformedEntryIDs: [])
        while try hasRow(statement) {
            let id = statement.columnText(at: 0)
            if let entry = try decodedCommitEntry(
                id: id, json: statement.columnText(at: 1)) {
                contents.entries.append(entry)
            } else {
                // Preserve the durable identity. Recovery may rebuild a malformed
                // completion through strict proof; every other corruption must be
                // surfaced explicitly instead of disappearing from the journal.
                contents.malformedEntryIDs.insert(id)
            }
        }
        return contents
    }

    func pendingCommitEntries() throws -> [SyncCommitEntry] {
        try commitJournalContents().entries
    }

    func hasCommitEntry(id: String) throws -> Bool {
        try checkMigrationIfNeeded()
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: "SELECT 1 FROM sync_commit_journal WHERE id = ?;")
        statement.bindText(id, at: 1)
        return try hasRow(statement)
    }

    func removeCommitEntry(id: String) throws {
        let statement = try SQLiteStatement(db: try conn.getHandle(), sql: "DELETE FROM sync_commit_journal WHERE id = ?;")
        statement.bindText(id, at: 1)
        guard statement.step() == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot finish sync commit intent") }
    }

    func finalizeEnqueue(_ item: SyncQueueItem, entryId: String, explicitWALOperationId: String? = nil) throws {
        try checkMigrationIfNeeded()
        try conn.withTransaction {
            try insertAcceptedItem(item, explicitWALOperationId: explicitWALOperationId)
            try removeCommitEntry(id: entryId)
        }
    }
}
