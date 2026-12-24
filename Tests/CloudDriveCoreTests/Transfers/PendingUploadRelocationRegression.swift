//
//  PendingUploadRelocationRegression.swift
//  CloudDriveCoreTests
//
//  Focused regressions for accepting a rename/move of an UNSTARTED pending upload:
//    R1  WAL-first and legacy-first both PUT M exactly once, never S, never MOVE,
//        and a second drain mutates nothing (encrypted + Direct).
//    R2  cross-parent relocation uses the real accepted parent; accepted snapshot
//        (size/hash/mtime) is unchanged while presentation/encrypted name is M.
//    R3  S→M then cold reopen then M→N keeps one identity family and PUTs N once.
//    R4  a crash after the intent / legacy / VFS / sync_v2 write replays offline
//        with identical IDs and no network, then performs exactly one PUT.
//    R5  a busy consumer lease fails the rename before any VFS/track change.
//    R6  production legacy-claimed/WAL-committed stays in-flight; only incoherent
//        WAL-sending/unstarted-legacy fails closed with both tracks intact.
//    R7  coherent in-flight control keeps S + move successor; M stays pending.
//    R8  a stale S receipt against an M object stops before success/complete.
//

import Foundation
import SQLite3
import CryptoKit
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport
@testable import CloudDriveSync

private enum RelocFailure: Error, CustomStringConvertible {
    case injected
    case assertion(String)
    var description: String {
        switch self {
        case .injected: return "injected relocation interruption"
        case .assertion(let message): return message
        }
    }
}

private func relocRequire(_ condition: Bool, _ message: String) throws {
    guard condition else { throw RelocFailure.assertion(message) }
}

private final class RelocNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

/// Storage backend that records every network mutation. No MOVE is expected for an
/// unstarted relocation; exactly one conditional PUT of the current destination is.
private final class RelocStorage: StorageClient, @unchecked Sendable {
    var writes: [String] = []
    var moves: [(String, String)] = []
    var existing: Set<String> = []
    private(set) var putCount = 0

    var capabilities: StorageCapabilities { StorageCapabilities() }
    var requiresETagForUpdate: Bool { false }

    func listDirectory(path: String) async throws -> [StorageResource] { [] }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        throw StorageError.notFound
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        _ = try await uploadFile(localURL: localURL, to: remotePath, mode: .createIfAbsent, progress: progress)
    }
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode,
                    progress: @escaping (Double) -> Void) async throws -> String? {
        putCount += 1
        writes.append(remotePath)
        return "\"reloc-etag-\(putCount)\""
    }
    func uploadFile(localURL: URL, to remotePath: String, expectedETag: String?,
                    progress: @escaping (Double) -> Void) async throws -> String? {
        putCount += 1
        writes.append(remotePath)
        return "\"reloc-etag-\(putCount)\""
    }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {}
    func delete(path: String, expectedETag: String?) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {
        moves.append((sourcePath, destinationPath))
    }
    func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {
        moves.append((sourcePath, destinationPath))
    }
    func moveWithRevision(from sourcePath: String, to destinationPath: String,
                          expectedETag: String?) async throws -> String? {
        moves.append((sourcePath, destinationPath))
        return "\"reloc-move\""
    }
    func exists(path: String) async throws -> Bool { existing.contains(path) }
}

/// Vault stub backed by the real VFS identity database. Upload execution is
/// recorded instead of performed; the confirmed key is always resolved from the
/// acceptance-time stable identity, exactly like the production provider.
private final class RelocVault: SyncVaultAccess, @unchecked Sendable {
    let vaultId: String?
    let isEncrypted: Bool
    let database: VFSDatabase
    private(set) var uploads: [(name: String, parentId: String)] = []
    var acceptedStableId: String = ""
    var acceptedSize: Int64 = 0
    var acceptedModifiedAt = Date()
    var failReconcile = false

    init(vaultId: String, database: VFSDatabase, isEncrypted: Bool) {
        self.vaultId = vaultId
        self.database = database
        self.isEncrypted = isEncrypted
    }

    func hasIndependentItemKey(_ id: String) throws -> Bool {
        try database.hasItemOrIdentity(id: id)
    }

    func uploadSourceStableIdentifier(for id: String) throws -> String? {
        try database.stableItemIdentifier(for: id)
    }
    func resolveItemIdentifier(_ id: String) throws -> String { try database.resolveItemIdentifier(id) }
    func resolveLegacyItemIdentifier(_ id: String) throws -> String { try database.resolveLegacyItemIdentifier(id) }

    @discardableResult
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem,
                              expectedSourceStableId: String?) throws -> UploadReconciliationResult {
        if failReconcile { throw RelocFailure.injected }
        return try database.reconcileUploadedItem(oldId: oldId, item: item,
                                                  expectedSourceStableId: expectedSourceStableId)
    }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws {
        try database.reconcileUploadedItem(oldId: oldId, item: item)
    }

    func uploadFileForSync(localURL: URL, name: String, parentId: String, expectedETag: String?,
                           progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        uploads.append((name, parentId))
        let currentKey = try database.resolveItemIdentifier(acceptedStableId)
        let remotePath = (try? database.getFile(id: currentKey))?.remotePath
        return VirtualFileItem(
            id: currentKey, name: name, isDirectory: false, size: acceptedSize,
            modifiedAt: acceptedModifiedAt, parentId: parentId, syncStatus: .pendingUpload,
            localPath: localURL.path, remotePath: remotePath,
            etag: "\"reloc-etag-\(uploads.count)\"")
    }

    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws {}
    func deleteRemoteItem(remotePath: String, directoryId: String?, expectedETag: String?) async throws {}
    func encryptedDirectoryContentPath(directoryId: String) throws -> String? { nil }
    func deleteFromLocalDatabaseOnly(itemId: String) {}
    func downloadFile(fileId: String, to destinationURL: URL,
                      progress: ((Double) -> Void)?) async throws { throw StorageError.notFound }
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem {
        throw RelocFailure.assertion("relocation must not create directories")
    }
    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?,
                    progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        try await uploadFileForSync(localURL: localURL, name: name, parentId: parentId,
                                    expectedETag: expectedETag, progress: progress)
    }
    func resolveRelativePath(name: String, parentId: String) -> String? { nil }
}

private struct RelocFixture {
    let root: URL
    let vaultId: String
    let database: VFSDatabase
    let vault: RelocVault
    let storage: RelocStorage
    let service: SyncService
}

private func relocMakeFixture(isEncrypted: Bool, directory: URL? = nil,
                              vaultId explicitVaultId: String? = nil) throws -> RelocFixture {
    let root = directory ?? FileManager.default.temporaryDirectory
        .appendingPathComponent("pending-relocation-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let vaultId = explicitVaultId ?? "reloc-\(UUID().uuidString)"
    let database = VFSDatabase(vaultId: vaultId, directory: root)
    try database.initialize(vaultId: vaultId, basePath: "/")
    let vault = RelocVault(vaultId: vaultId, database: database, isEncrypted: isEncrypted)
    let storage = RelocStorage()
    let service = SyncService(
        vaultId: vaultId,
        metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("metadata.db"), vaultId: vaultId),
        queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.db")),
        networkMonitor: RelocNetwork(),
        automaticallyProcessesQueue: false,
        notifiesFileProvider: false)
    service.activeVFS = vault
    service.configure(storageClient: storage, vfs: vault)
    return RelocFixture(root: root, vaultId: vaultId, database: database,
                        vault: vault, storage: storage, service: service)
}

private struct RelocPair {
    let stableId: String
    let operationId: String
    let generationId: String
    let legacyId: String
    let payloadPath: String
    let acceptedModifiedAt: Date
    let size: Int64
    let bytes: Data
}

@discardableResult
private func relocSeedUnstartedPair(
    _ fixture: RelocFixture,
    sourceId: String, sourceName: String, sourceRemotePath: String,
    parentId: String = "ROOT", bytes: Data
) throws -> RelocPair {
    let acceptedAt = Date(timeIntervalSince1970: 1_700_000_111)
    try fixture.database.insertFile(
        id: sourceId, name: sourceName, parentId: parentId,
        size: Int64(bytes.count), encryptedName: sourceName,
        remotePath: sourceRemotePath, modifiedAt: acceptedAt)
    let stableId = try fixture.database.stableItemIdentifier(for: sourceId)
    let payload = fixture.root.appendingPathComponent("payload-\(UUID().uuidString).bin")
    try bytes.write(to: payload)
    try fixture.service.metadataStore.updateMetadataPersistent(FileMetadata(
        fileId: sourceId, name: sourceName, parentId: parentId, isDirectory: false,
        syncStatus: .pendingUpload, localPath: payload.path, remotePath: sourceRemotePath,
        size: Int64(bytes.count), localModifiedAt: acceptedAt))
    let pair = try fixture.service.withJournalCommit { () throws -> (CommitReceipt, SyncQueueItem) in
        let wal = try relocRequireUnwrap(try fixture.service.commitGeneration(
            payloadURL: payload, objectId: sourceId, parentId: parentId,
            name: sourceName, isDirectory: false, remotePath: sourceRemotePath,
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil,
            size: Int64(bytes.count), sourceStableId: stableId,
            localModifiedAt: acceptedAt), "Missing WAL receipt")
        let operation: SyncOperation
        if fixture.vault.isEncrypted {
            operation = .encryptedUpload(fileId: sourceId, fileName: sourceName,
                                         parentId: parentId, localPath: payload.path,
                                         vaultId: fixture.vaultId)
        } else {
            operation = .upload(fileId: sourceId, localPath: payload.path,
                                remotePath: sourceRemotePath)
        }
        let legacy = try fixture.service.queue.enqueuePersistent(
            operation, vaultId: fixture.vaultId, sourceStableId: stableId)
        return (wal, legacy)
    }
    try relocRequire(try fixture.service.queue.legacyItemId(forWALOperation: pair.0.operationId) == pair.1.id,
                     "Seeded acceptance must be exactly linked")
    fixture.vault.acceptedStableId = stableId
    fixture.vault.acceptedSize = Int64(bytes.count)
    fixture.vault.acceptedModifiedAt = acceptedAt
    return RelocPair(stableId: stableId, operationId: pair.0.operationId,
                     generationId: pair.0.generationId, legacyId: pair.1.id,
                     payloadPath: payload.path, acceptedModifiedAt: acceptedAt,
                     size: Int64(bytes.count), bytes: bytes)
}

private func relocRequireUnwrap<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw RelocFailure.assertion(message) }
    return value
}

private func relocScalar(_ db: SQLiteConnection, _ sql: String, _ binds: [String]) throws -> String? {
    let statement = try SQLiteStatement(db: try db.getHandle(), sql: sql)
    for (index, value) in binds.enumerated() { statement.bindText(value, at: Int32(index + 1)) }
    switch statement.step() {
    case SQLITE_ROW: return statement.columnOptionalText(at: 0)
    case SQLITE_DONE: return nil
    default: throw RelocFailure.assertion("scalar query failed: \(sql)")
    }
}

private func relocCount(_ db: SQLiteConnection, _ sql: String, _ binds: [String]) throws -> Int64 {
    let statement = try SQLiteStatement(db: try db.getHandle(), sql: sql)
    for (index, value) in binds.enumerated() { statement.bindText(value, at: Int32(index + 1)) }
    guard statement.step() == SQLITE_ROW else { throw RelocFailure.assertion("count query failed: \(sql)") }
    return statement.columnInt64(at: 0)
}

private func relocAssertTracksAt(_ fixture: RelocFixture, pair: RelocPair,
                                 objectId: String, name: String, parentId: String,
                                 remotePath: String) throws {
    let db = try relocRequireUnwrap(fixture.service.syncDatabase, "Missing sync_v2")
    try relocRequire(try relocScalar(db, """
        SELECT object_id FROM sync_operations_wal WHERE operation_id = ? AND vault_id = ?;
        """, [pair.operationId, fixture.vaultId]) == objectId,
        "WAL operation must sit at \(objectId)")
    try relocRequire(try relocScalar(db, """
        SELECT object_id FROM item_generations WHERE generation_id = ? AND vault_id = ?;
        """, [pair.generationId, fixture.vaultId]) == objectId,
        "Generation must sit at \(objectId)")
    let itemRow = try relocScalar(db, """
        SELECT name || '|' || COALESCE(parent_id, 'ROOT') || '|' || remote_path || '|' || sync_status
        FROM sync_items WHERE vault_id = ? AND object_id = ?;
        """, [fixture.vaultId, objectId])
    try relocRequire(itemRow == "\(name)|\(parentId)|\(remotePath)|localCommitted",
                     "sync_items presentation must be exact (got \(itemRow ?? "nil"))")
    let legacyRow = try fixture.service.queue.itemsForFilePersistent(fileId: objectId)
    try relocRequire(legacyRow.count == 1 && legacyRow[0].id == pair.legacyId,
                     "The exact legacy upload row must be retained at \(objectId)")
    switch legacyRow[0].operation {
    case .encryptedUpload(_, let fileName, let parent, _, _):
        try relocRequire(fileName == name && parent == parentId,
                         "Legacy encrypted operation must carry M name/parent")
    case .upload(_, _, let path):
        try relocRequire(path == remotePath, "Legacy direct operation must carry M path")
    default:
        throw RelocFailure.assertion("Legacy row is not an upload")
    }
    try relocRequire(try fixture.vault.database.resolveItemIdentifier(pair.stableId) == objectId,
                     "VFS must keep one stable identity at \(objectId)")
    let generationSnapshot = try relocScalar(db, """
        SELECT accepted_name || '|' || accepted_modified_at || '|' || size || '|' || sha256
        FROM item_generations WHERE generation_id = ? AND vault_id = ?;
        """, [pair.generationId, fixture.vaultId])
    try relocRequire(generationSnapshot == "\(name)|\(pair.acceptedModifiedAt.timeIntervalSince1970)|\(pair.size)|\(relocSha(pair.bytes))",
                     "Accepted generation snapshot must remain the immutable bytes/mtime (got \(generationSnapshot ?? "nil"))")
}

private func relocSha(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

// MARK: - R1

func runPendingUploadRelocationRegressionTests() async throws {
    print("▶ relocation R1 encrypted wal-first")
    try await relocR1(encrypted: true, walFirst: true)
    print("▶ relocation R1 encrypted legacy-first")
    try await relocR1(encrypted: true, walFirst: false)
    print("▶ relocation R1 Direct wal-first")
    try await relocR1(encrypted: false, walFirst: true)
    print("▶ relocation R1 Direct legacy-first")
    try await relocR1(encrypted: false, walFirst: false)
    print("▶ relocation R2")
    try await relocR2()
    print("▶ relocation R3")
    try await relocR3()
    print("▶ relocation R4")
    try await relocR4(eachStage: true)
    print("▶ relocation R5")
    try await relocR5()
    print("▶ relocation R6")
    try await relocR6()
    print("▶ relocation R7")
    try await relocR7()
    print("▶ relocation R8")
    try await relocR8()
    print("▶ relocation R9")
    try await relocR9()
    print("▶ relocation R10")
    try await relocR10()
    print("▶ relocation R11")
    try await relocR11()
    print("▶ relocation R12")
    try await relocR12()
    print("✅ relocation regressions complete")
}

private func relocR1(encrypted: Bool, walFirst: Bool) async throws {
    let fixture = try relocMakeFixture(isEncrypted: encrypted)
    let bytes = Data("relocation R1 bytes \(encrypted) \(walFirst)".utf8)
    let sourceId = "file_R1_source.c9r"
    let targetId = "file_R1_moved.c9r"
    let sourcePath = encrypted ? "/remote/R1-before.c9r" : "/R1-before.txt"
    let targetPath = encrypted ? "/remote/R1-after.c9r" : "/R1-after.txt"
    let pair = try relocSeedUnstartedPair(fixture, sourceId: sourceId, sourceName: "before.txt",
                                          sourceRemotePath: sourcePath, bytes: bytes)

    let outcome = try fixture.service.relocatePendingUploadForRename(
        oldObjectId: sourceId, newObjectId: targetId, oldRemotePath: sourcePath,
        newParentId: "ROOT", newName: "after.txt", newRemotePath: targetPath,
        isEncrypted: encrypted)
    guard case .relocated = outcome else {
        throw RelocFailure.assertion("Unstarted pair must relocate")
    }
    try relocAssertTracksAt(fixture, pair: pair, objectId: targetId,
                            name: "after.txt", parentId: "ROOT", remotePath: targetPath)
    try relocRequire(try relocCount(fixture.service.queue.conn,
        "SELECT COUNT(*) FROM sync_queue_move_sources;", []) == 0,
        "Unstarted relocation must not create a move successor")
    try relocRequire(try relocCount(fixture.service.syncDatabase!,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id = ? AND operation_type = 'move';",
        [fixture.vaultId]) == 0, "No move WAL row may be created")

    if walFirst {
        await fixture.service.processWALQueueAsync()
    } else {
        await fixture.service.processQueueAsync()
    }
    if encrypted {
        try relocRequire(fixture.vault.uploads.count == 1 && fixture.vault.uploads[0].name == "after.txt"
                         && fixture.vault.uploads[0].parentId == "ROOT",
                         "Encrypted upload must PUT M exactly once (got \(fixture.vault.uploads))")
        try relocRequire(fixture.storage.putCount == 0, "Encrypted track must not use the direct PUT")
    } else {
        try relocRequire(fixture.storage.writes == [targetPath],
                         "Direct upload must PUT M exactly once (got \(fixture.storage.writes))")
        try relocRequire(!fixture.storage.writes.contains(sourcePath), "Must never PUT S")
    }
    try relocRequire(fixture.storage.moves.isEmpty, "Relocation must never MOVE the source key")

    // Both schedulers drained: the second one must not mutate anything.
    let putsBefore = encrypted ? fixture.vault.uploads.count : fixture.storage.putCount
    let writesBefore = fixture.storage.writes
    let movesBefore = fixture.storage.moves.count
    if walFirst { await fixture.service.processQueueAsync() } else { await fixture.service.processWALQueueAsync() }
    if encrypted { await fixture.service.processWALQueueAsync() } else { await fixture.service.processQueueAsync() }
    try relocRequire((encrypted ? fixture.vault.uploads.count : fixture.storage.putCount) == putsBefore,
                     "Second drain must not PUT again")
    try relocRequire(fixture.storage.writes == writesBefore && fixture.storage.moves.count == movesBefore,
                     "Second drain must not mutate the backend")
    try relocRequire(fixture.service.queue.getCount() == 0, "Legacy queue must be fully drained")
    let db = fixture.service.syncDatabase!
    try relocRequire(try relocCount(db,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id = ? AND phase != 'succeeded';",
        [fixture.vaultId]) == 0, "No WAL row may remain pending after either drain order")
    try relocRequire(try relocCount(db,
        "SELECT COUNT(*) FROM item_generations WHERE vault_id = ? AND is_dirty = 1;",
        [fixture.vaultId]) == 0, "The single generation must be confirmed clean")
    try relocRequire(try relocCount(fixture.service.queue.conn,
        "SELECT COUNT(*) FROM sync_commit_journal;", []) == 0,
        "No completion/relocation receipt may remain")
    try relocRequire(try relocScalar(db,
        "SELECT sync_status FROM sync_items WHERE vault_id = ? AND object_id = ?;",
        [fixture.vaultId, targetId]) == "synced",
        "M must end synced")
    fixture.database.close()
}

// MARK: - R2

private func relocR2() async throws {
    let fixture = try relocMakeFixture(isEncrypted: true)
    let parentId = "dir_R2_parent"
    try fixture.database.insertDirectory(id: parentId, name: "Destination",
                                         parentId: "ROOT", encryptedId: parentId,
                                         remotePath: "/remote/d-destination")
    try fixture.service.recordEnumeratedItems([VirtualFileItem(
        id: parentId, name: "Destination", isDirectory: true, size: 0,
        modifiedAt: Date(), parentId: "ROOT", syncStatus: .synced,
        remotePath: "/remote/d-destination")])

    let bytes = Data("relocation R2 cross-parent bytes".utf8)
    let sourceId = "file_R2_source.c9r"
    let targetId = "file_R2_target.c9r"
    let sourcePath = "/remote/R2-before.c9r"
    let targetPath = "/remote/d-destination/R2-after.c9r"
    let pair = try relocSeedUnstartedPair(fixture, sourceId: sourceId, sourceName: "before.txt",
                                          sourceRemotePath: sourcePath, bytes: bytes)
    let outcome = try fixture.service.relocatePendingUploadForRename(
        oldObjectId: sourceId, newObjectId: targetId, oldRemotePath: sourcePath,
        newParentId: parentId, newName: "after.txt", newRemotePath: targetPath,
        isEncrypted: true)
    guard case .relocated = outcome else { throw RelocFailure.assertion("R2 must relocate") }
    try relocAssertTracksAt(fixture, pair: pair, objectId: targetId,
                            name: "after.txt", parentId: parentId, remotePath: targetPath)
    let db = fixture.service.syncDatabase!
    // Cross-parent must use the real accepted parent, never ROOT.
    try relocRequire(try relocScalar(db, """
        SELECT COALESCE(parent_id, 'ROOT') FROM sync_operations_wal WHERE operation_id = ?;
        """, [pair.operationId]) == parentId, "WAL parent must be the accepted destination")
    // A cross-parent presentation event must project the move-out of the old parent.
    try relocRequire(try relocCount(db, """
        SELECT COUNT(*) FROM sync_change_log
        WHERE vault_id = ? AND object_id = ? AND event_id = ? AND old_parent_id = 'ROOT';
        """, [fixture.vaultId, targetId, "relocation:"]) == 0,
        "The relocation event id must not be a prefix match")
    try relocRequire(try relocCount(db, """
        SELECT COUNT(*) FROM sync_change_log
        WHERE vault_id = ? AND object_id = ? AND old_parent_id = 'ROOT' AND event_id LIKE 'relocation:%';
        """, [fixture.vaultId, targetId]) == 1,
        "Cross-parent relocation must emit one deterministic move-out presentation")

    // Accepted snapshot unchanged: size / SHA-256 / mtime stay those of the payload.
    let snapshot = try relocScalar(db, """
        SELECT size || '|' || sha256 || '|' || accepted_modified_at
        FROM item_generations WHERE generation_id = ?;
        """, [pair.generationId])
    try relocRequire(snapshot == "\(pair.size)|\(relocSha(pair.bytes))|\(pair.acceptedModifiedAt.timeIntervalSince1970)",
                     "Accepted snapshot must be unchanged")
    await fixture.service.processWALQueueAsync()
    try relocRequire(fixture.vault.uploads.count == 1 && fixture.vault.uploads[0].parentId == parentId,
                     "Cross-parent upload must use the accepted destination parent")
    fixture.database.close()
}

// MARK: - R3

private func relocR3() async throws {
    let fixture = try relocMakeFixture(isEncrypted: true)
    let bytes = Data("relocation R3 reopen bytes".utf8)
    let s = "file_R3_s.c9r"
    let m = "file_R3_m.c9r"
    let sPath = "/remote/R3-s.c9r"
    let mPath = "/remote/R3-m.c9r"
    let pair = try relocSeedUnstartedPair(fixture, sourceId: s, sourceName: "s.txt",
                                          sourceRemotePath: sPath, bytes: bytes)
    let first = try fixture.service.relocatePendingUploadForRename(
        oldObjectId: s, newObjectId: m, oldRemotePath: sPath, newParentId: "ROOT",
        newName: "m.txt", newRemotePath: mPath, isEncrypted: true)
    guard case .relocated = first else { throw RelocFailure.assertion("R3 first rename must relocate") }
    fixture.database.close()

    // Cold reopen: replay the journal (should be empty) and accept M→N.
    let reopened = try relocMakeFixture(isEncrypted: true, directory: fixture.root, vaultId: fixture.vaultId)
    reopened.vault.acceptedStableId = pair.stableId
    reopened.vault.acceptedSize = pair.size
    reopened.vault.acceptedModifiedAt = pair.acceptedModifiedAt
    try reopened.service.withJournalCommit {}
    try relocRequire(try reopened.database.resolveItemIdentifier(pair.stableId) == m,
                     "Cold reopen must preserve the stable identity at M")
    let n = "file_R3_n.c9r"
    let nPath = "/remote/R3-n.c9r"
    let second = try reopened.service.relocatePendingUploadForRename(
        oldObjectId: m, newObjectId: n, oldRemotePath: mPath, newParentId: "ROOT",
        newName: "n.txt", newRemotePath: nPath, isEncrypted: true)
    guard case .relocated = second else { throw RelocFailure.assertion("R3 M→N must relocate") }
    try relocAssertTracksAt(reopened, pair: pair, objectId: n,
                            name: "n.txt", parentId: "ROOT", remotePath: nPath)
    await reopened.service.processWALQueueAsync()
    try relocRequire(reopened.vault.uploads.count == 1 && reopened.vault.uploads[0].name == "n.txt",
                     "M→N must PUT N exactly once")
    try relocRequire(try relocScalar(reopened.service.syncDatabase!, """
        SELECT object_id FROM sync_operations_wal WHERE operation_id = ?;
        """, [pair.operationId]) == n, "The original operation identity must reach N")
    let relocationEvents = try relocCount(reopened.service.syncDatabase!, """
        SELECT COUNT(*) FROM sync_change_log
        WHERE vault_id = ? AND event_id LIKE 'relocation:%';
        """, [reopened.vaultId])
    try relocRequire(relocationEvents == 2,
                     "Exactly one deterministic event per relocation (got \(relocationEvents))")
    reopened.database.close()
}

// MARK: - R4

private func relocR4(eachStage: Bool) async throws {
    let stages: [SyncService.JournalFaultPoint] = [
        .relocationJournaled, .relocationMetadataWritten, .relocationVFSRekeyed,
        .relocationSyncWritten, .relocationLegacyWritten
    ]
    for stage in stages {
        let fixture = try relocMakeFixture(isEncrypted: true)
        let bytes = Data("relocation R4 \(stage)".utf8)
        let s = "file_R4_s_\(UUID().uuidString).c9r"
        let m = "file_R4_m_\(UUID().uuidString).c9r"
        let sPath = "/remote/R4-s.c9r"
        let mPath = "/remote/R4-m.c9r"
        let pair = try relocSeedUnstartedPair(fixture, sourceId: s, sourceName: "s.txt",
                                              sourceRemotePath: sPath, bytes: bytes)
        fixture.service.journalFaultInjector = { point in
            if point == stage { throw RelocFailure.injected }
        }
        var failed = false
        do {
            _ = try fixture.service.relocatePendingUploadForRename(
                oldObjectId: s, newObjectId: m, oldRemotePath: sPath, newParentId: "ROOT",
                newName: "m.txt", newRemotePath: mPath, isEncrypted: true)
        } catch { failed = true }
        try relocRequire(failed, "R4 \(stage) must interrupt")
        fixture.service.journalFaultInjector = nil
        let putsBeforeReplay = fixture.storage.putCount + fixture.vault.uploads.count
        fixture.database.close()

        let reopened = try relocMakeFixture(isEncrypted: true, directory: fixture.root, vaultId: fixture.vaultId)
        reopened.vault.acceptedStableId = pair.stableId
        reopened.vault.acceptedSize = pair.size
        reopened.vault.acceptedModifiedAt = pair.acceptedModifiedAt
        try reopened.service.withJournalCommit {}
        try relocRequire(reopened.storage.putCount + reopened.vault.uploads.count == putsBeforeReplay,
                         "Cold replay must not touch the network")
        let journalRows = try SQLiteStatement(db: try reopened.service.queue.conn.getHandle(), sql: """
            SELECT COUNT(*) FROM sync_commit_journal WHERE id LIKE 'relocation:%';
            """)
        try relocRequire(journalRows.step() == SQLITE_ROW && journalRows.columnInt64(at: 0) == 0,
                         "Replay must retire the relocation intent")
        try relocAssertTracksAt(reopened, pair: pair, objectId: m,
                                name: "m.txt", parentId: "ROOT", remotePath: mPath)
        await reopened.service.processWALQueueAsync()
        try relocRequire(reopened.vault.uploads.count == 1 && reopened.vault.uploads[0].name == "m.txt",
                         "Exactly one PUT of M follows the offline convergence")
        reopened.database.close()
    }
    _ = eachStage
}

// MARK: - R5

private func relocR5() async throws {
    let fixture = try relocMakeFixture(isEncrypted: true)
    let bytes = Data("relocation R5 bytes".utf8)
    let s = "file_R5_s.c9r"
    let m = "file_R5_m.c9r"
    let sPath = "/remote/R5-s.c9r"
    let mPath = "/remote/R5-m.c9r"
    let pair = try relocSeedUnstartedPair(fixture, sourceId: s, sourceName: "s.txt",
                                          sourceRemotePath: sPath, bytes: bytes)
    let lockURL = fixture.service.queue.persistenceURL.appendingPathExtension("consumer.lock")
    let held = try relocRequireUnwrap(try SyncFileLease(url: lockURL, nonBlocking: true),
                                      "Cannot hold the consumer lease")
    defer { held.release() }
    var retryable = false
    do {
        _ = try fixture.service.relocatePendingUploadForRename(
            oldObjectId: s, newObjectId: m, oldRemotePath: sPath, newParentId: "ROOT",
            newName: "m.txt", newRemotePath: mPath, isEncrypted: true)
    } catch is PendingRelocationRetryableError { retryable = true }
    try relocRequire(retryable, "A busy consumer must return a retryable rename error")
    try relocRequire(try fixture.database.getFile(id: s) != nil && fixture.database.getFile(id: m) == nil,
                     "VFS must be untouched when the rename loses the claim race")
    let db = fixture.service.syncDatabase!
    try relocRequire(try relocScalar(db,
        "SELECT object_id FROM sync_operations_wal WHERE operation_id = ?;",
        [pair.operationId]) == s, "WAL must stay at S")
    try relocRequire(try fixture.service.queue.itemsForFilePersistent(fileId: s).count == 1
                     && fixture.service.queue.itemsForFilePersistent(fileId: m).isEmpty,
                     "Legacy track must stay at S")
    try relocRequire(fixture.service.queue.pendingCommitEntries().isEmpty,
                     "No relocation intent may be persisted when the lease is busy")
    fixture.database.close()
}

// MARK: - R6

private func relocR6() async throws {
    // L claimed / O committed.
    do {
        let fixture = try relocMakeFixture(isEncrypted: true)
        let bytes = Data("relocation R6 legacy-claimed".utf8)
        let s = "file_R6a_s.c9r"
        let m = "file_R6a_m.c9r"
        let pair = try relocSeedUnstartedPair(fixture, sourceId: s, sourceName: "s.txt",
                                              sourceRemotePath: "/remote/R6a-s.c9r", bytes: bytes)
        guard let ready = try fixture.service.queue.nextReadyItem(),
              try fixture.service.queue.claimItem(id: ready.id) != nil else {
            throw RelocFailure.assertion("Cannot claim the legacy upload")
        }
        let outcome = try fixture.service.relocatePendingUploadForRename(
            oldObjectId: s, newObjectId: m, oldRemotePath: "/remote/R6a-s.c9r",
            newParentId: "ROOT", newName: "m.txt", newRemotePath: "/remote/R6a-m.c9r",
            isEncrypted: true)
        guard case .claimedInFlight = outcome else {
            throw RelocFailure.assertion(
                "Legacy-claimed/WAL-committed is the production in-flight state and must keep the claimed-path flow")
        }
        let db = fixture.service.syncDatabase!
        try relocRequire(try relocScalar(db, "SELECT object_id FROM sync_operations_wal WHERE operation_id = ?;",
                                        [pair.operationId]) == s, "WAL must stay unchanged")
        let legacyAtM = try fixture.service.queue.itemsForFilePersistent(fileId: m)
        let legacyAtS = try fixture.service.queue.itemsForFilePersistent(fileId: s)
        try relocRequire(legacyAtM.isEmpty && legacyAtS.count == 1,
                         "Legacy row must stay at S with no partial rewrite")
        try relocRequire(try fixture.database.getFile(id: s) != nil, "VFS must stay at S")
        fixture.database.close()
    }
    // O sending / L unstarted.
    do {
        let fixture = try relocMakeFixture(isEncrypted: true)
        let bytes = Data("relocation R6 wal-claimed".utf8)
        let s = "file_R6b_s.c9r"
        let m = "file_R6b_m.c9r"
        let pair = try relocSeedUnstartedPair(fixture, sourceId: s, sourceName: "s.txt",
                                              sourceRemotePath: "/remote/R6b-s.c9r", bytes: bytes)
        let walQueue = SyncOperationsWALQueue(syncDatabase: fixture.service.syncDatabase!,
                                              vaultId: fixture.vaultId, legacyQueue: fixture.service.queue)
        try relocRequire(try walQueue.claimWAL(operationId: pair.operationId) != nil,
                         "Cannot claim the WAL upload")
        var retryable = false
        do {
            _ = try fixture.service.relocatePendingUploadForRename(
                oldObjectId: s, newObjectId: m, oldRemotePath: "/remote/R6b-s.c9r",
                newParentId: "ROOT", newName: "m.txt", newRemotePath: "/remote/R6b-m.c9r",
                isEncrypted: true)
        } catch is PendingRelocationRetryableError { retryable = true }
        try relocRequire(retryable, "WAL-sending/unstarted-legacy must fail closed")
        let legacyAtS = try fixture.service.queue.itemsForFilePersistent(fileId: s)
        try relocRequire(legacyAtS.count == 1 && legacyAtS[0].startedAt == nil,
                         "Unstarted legacy row must remain untouched")
        try relocRequire(try fixture.database.getFile(id: m) == nil, "VFS must not partially rewrite")
        fixture.database.close()
    }
}

// MARK: - R7

private func relocR7() async throws {
    let fixture = try relocMakeFixture(isEncrypted: true)
    let bytes = Data("relocation R7 bytes".utf8)
    let s = "file_R7_s.c9r"
    let m = "file_R7_m.c9r"
    let sPath = "/remote/R7-s.c9r"
    let mPath = "/remote/R7-m.c9r"
    let pair = try relocSeedUnstartedPair(fixture, sourceId: s, sourceName: "s.txt",
                                          sourceRemotePath: sPath, bytes: bytes)
    guard let ready = try fixture.service.queue.nextReadyItem(),
          let claimedLegacy = try fixture.service.queue.claimItem(id: ready.id) else {
        throw RelocFailure.assertion("Cannot claim the legacy upload")
    }
    let walQueue = SyncOperationsWALQueue(syncDatabase: fixture.service.syncDatabase!,
                                          vaultId: fixture.vaultId, legacyQueue: fixture.service.queue)
    try relocRequire(try walQueue.claimWAL(operationId: pair.operationId) != nil,
                     "Cannot claim the WAL upload")
    let outcome = try fixture.service.relocatePendingUploadForRename(
        oldObjectId: s, newObjectId: m, oldRemotePath: sPath, newParentId: "ROOT",
        newName: "m.txt", newRemotePath: mPath, isEncrypted: true)
    guard case .claimedInFlight = outcome else {
        throw RelocFailure.assertion("Coherent in-flight must keep the claimed-path flow")
    }
    // The provider's claimed-path flow: rewrite the legacy row to M and add the
    // dependent move successor (no sync_v2 rekey yet).
    try relocRequire(fixture.service.queue.updatePendingOperation(
        oldFileId: s, newFileId: m, newRemotePath: mPath, newName: "m.txt",
        newParentId: "ROOT", sourceRemotePath: sPath),
        "Claimed rename must add its move successor")
    try relocRequire(fixture.service.queue.itemsForFilePersistent(fileId: s).count == 1,
                     "The upload itself must remain at S")
    // The provider then rekeys VFS/metadata S→M while the upload keeps running at S.
    try fixture.database.connection.withTransaction {
        try fixture.database.deleteFile(id: s, preservingIdentityForRekey: true)
        try fixture.database.insertFile(id: m, name: "m.txt", parentId: "ROOT",
                                        size: pair.size, encryptedName: "m.txt",
                                        remotePath: mPath)
        try fixture.database.recordItemAlias(from: s, to: m, discardTargetIdentity: true)
    }
    fixture.service.metadataStore.moveMetadata(
        from: s, to: m, newParentId: "ROOT", newName: "m.txt",
        newRemotePath: mPath, fallbackStatus: .pendingMove)
    let moves = try fixture.service.queue.itemsForFilePersistent(fileId: m)
    try relocRequire(moves.count == 1 && moves[0].operation.isMove,
                     "A dependent move successor must exist at M")
    // Simulate the old upload confirming at S; M must stay pending, not synced.
    let confirmed = VirtualFileItem(
        id: s, name: "s.txt", isDirectory: false, size: pair.size,
        modifiedAt: pair.acceptedModifiedAt, parentId: "ROOT",
        syncStatus: .pendingUpload, remotePath: sPath, etag: "\"R7-etag\"")
    try fixture.service.withJournalCommit {
        _ = try fixture.service.commitCompletedOperation(
            claimedLegacy,
            result: SyncService.QueueResult(etag: "\"R7-etag\"", remotePath: sPath,
                                            replacement: confirmed),
            metadataFallback: nil,
            wal: SyncWALCompletion(operationId: pair.operationId, objectId: s,
                                   generationId: pair.generationId, operationType: "createFile"),
            legacyItemId: claimedLegacy.id, sourceStableId: pair.stableId)
    }
    let metadata = try fixture.service.metadataStore.getMetadataPersistent(fileId: m)
    try relocRequire(metadata?.syncStatus == .pendingMove,
                     "M must remain pending until its MOVE completes (got \(String(describing: metadata?.syncStatus)))")
    try relocRequire(try fixture.service.queue.itemsForFilePersistent(fileId: m).first?.expectedETag == "\"R7-etag\"",
                     "The confirmed revision must be handed to the waiting MOVE")
    try relocRequire(fixture.storage.moves.isEmpty, "No MOVE may run before the upload completes")
    fixture.database.close()
}

// MARK: - R8

private func relocR8() async throws {
    let fixture = try relocMakeFixture(isEncrypted: true)
    let bytes = Data("relocation R8 bytes".utf8)
    let s = "file_R8_s.c9r"
    let m = "file_R8_m.c9r"
    let sPath = "/remote/R8-s.c9r"
    let mPath = "/remote/R8-m.c9r"
    let pair = try relocSeedUnstartedPair(fixture, sourceId: s, sourceName: "s.txt",
                                          sourceRemotePath: sPath, bytes: bytes)
    _ = try fixture.service.relocatePendingUploadForRename(
        oldObjectId: s, newObjectId: m, oldRemotePath: sPath, newParentId: "ROOT",
        newName: "m.txt", newRemotePath: mPath, isEncrypted: true)
    try relocAssertTracksAt(fixture, pair: pair, objectId: m,
                            name: "m.txt", parentId: "ROOT", remotePath: mPath)

    // Seed the bad state: a durable receipt whose confirmed path is S while the
    // only upload/object now lives at M. It must stop before marking anything synced.
    let stale = SyncQueueItem(
        id: pair.legacyId,
        operation: .encryptedUpload(fileId: s, fileName: "s.txt", parentId: "ROOT",
                                    localPath: pair.payloadPath, vaultId: fixture.vaultId),
        vaultId: fixture.vaultId, sourceStableId: pair.stableId)
    var stopped = false
    do {
        _ = try fixture.service.withJournalCommit {
            try fixture.service.commitCompletedOperation(
                stale,
                result: SyncService.QueueResult(etag: "\"R8-stale\"", remotePath: sPath,
                                                replacement: VirtualFileItem(
                                                    id: s, name: "s.txt", isDirectory: false,
                                                    size: pair.size, modifiedAt: pair.acceptedModifiedAt,
                                                    parentId: "ROOT", remotePath: sPath,
                                                    etag: "\"R8-stale\"")),
                metadataFallback: nil, sourceStableId: pair.stableId)
        }
    } catch { stopped = true }
    try relocRequire(stopped, "A stale S receipt must stop before success")
    let db = fixture.service.syncDatabase!
    try relocRequire(try fixture.service.queue.hasCommitEntry(id: "completion:" + pair.legacyId),
                     "The durable receipt must be retained")
    try relocRequire(try fixture.service.queue.itemsForFilePersistent(fileId: m).count == 1,
                     "The only M upload operation must not be deleted")
    try relocRequire(try relocScalar(db, "SELECT phase FROM sync_operations_wal WHERE operation_id = ?;",
                                    [pair.operationId]) == "committed",
                     "The WAL operation must not be marked succeeded")
    let metadata = try fixture.service.metadataStore.getMetadataPersistent(fileId: m)
    try relocRequire(metadata?.syncStatus == .pendingUpload && metadata?.name == "m.txt",
                     "M metadata must remain pending and untouched")
    // A second scheduler pass must not blind-retry the PUT.
    let putCount = fixture.vault.uploads.count
    await fixture.service.processWALQueueAsync()
    try relocRequire(fixture.vault.uploads.count == putCount,
                     "A retained stale receipt must not authorize another PUT")
    fixture.database.close()
}

// MARK: - R9

private func relocR9() async throws {
    // Offline-created destination directories may have no sync_v2 parent mirror.
    // Relocation must still bind the real VFS/legacy parent without substituting ROOT.
    let fixture = try relocMakeFixture(isEncrypted: true)
    let bytes = Data("relocation R9 missing parent mirror".utf8)
    let s = "file_R9_s.c9r"
    let m = "file_R9_m.c9r"
    let sPath = "/remote/R9-s.c9r"
    let mPath = "/remote/R9-m.c9r"
    let pair = try relocSeedUnstartedPair(
        fixture, sourceId: s, sourceName: "s.txt", sourceRemotePath: sPath,
        parentId: "OFFLINE-DIR", bytes: bytes)
    let outcome = try fixture.service.relocatePendingUploadForRename(
        oldObjectId: s, newObjectId: m, oldRemotePath: sPath,
        newParentId: "OFFLINE-DIR", newName: "m.txt", newRemotePath: mPath,
        isEncrypted: true)
    guard case .relocated = outcome else {
        throw RelocFailure.assertion("A missing destination sync_items mirror must not poison relocation")
    }
    let db = fixture.service.syncDatabase!
    try relocRequire(try relocScalar(db, """
        SELECT object_id || '|' || COALESCE(parent_id, '<nil>') || '|' || target_path
        FROM sync_operations_wal WHERE operation_id = ?;
        """, [pair.operationId]) == "\(m)|OFFLINE-DIR|\(mPath)",
        "WAL execution keeps the real accepted parent even without a sync_items parent mirror")
    try relocRequire(try relocScalar(db, """
        SELECT COALESCE(parent_id, '<nil>') FROM sync_items
        WHERE vault_id = ? AND object_id = ?;
        """, [fixture.vaultId, m]) == "<nil>",
        "sync_items binds NULL for the missing presentation parent, never the ROOT sentinel")
    let legacy = try fixture.service.queue.itemsForFilePersistent(fileId: m)
    guard legacy.count == 1, case .encryptedUpload(_, let name, let parent, _, _) = legacy[0].operation else {
        throw RelocFailure.assertion("Relocation lost the exact encrypted legacy upload")
    }
    try relocRequire(name == "m.txt" && parent == "OFFLINE-DIR",
                     "Legacy/VFS keep the real accepted parent")
    try relocRequire(try fixture.vault.database.resolveItemIdentifier(pair.stableId) == m,
                     "The stable identity must resolve to M")
    try relocRequire(try fixture.service.queue.pendingCommitEntries().isEmpty,
                     "A successful relocation retires its intent")
    await fixture.service.processWALQueueAsync()
    try relocRequire(fixture.vault.uploads.count == 1
                     && fixture.vault.uploads[0].name == "m.txt"
                     && fixture.vault.uploads[0].parentId == "OFFLINE-DIR",
                     "Exactly one PUT of M uses the real parent")
    fixture.database.close()
}

// MARK: - R10

private func relocR10() async throws {
    // A pending directory/non-upload row is not an upload relocation. It must fall
    // through to the established provider path instead of throwing and blocking rename.
    let fixture = try relocMakeFixture(isEncrypted: false)
    let oldId = "dir_R10_source"
    let newId = "dir_R10_destination"
    try fixture.database.insertDirectory(
        id: oldId, name: "folder", parentId: "ROOT", encryptedId: "folder",
        remotePath: "/folder", modifiedAt: Date(timeIntervalSince1970: 1_700_000_222))
    try fixture.service.metadataStore.updateMetadataPersistent(FileMetadata(
        fileId: oldId, name: "folder", parentId: "ROOT", isDirectory: true,
        syncStatus: .pendingUpload, remotePath: "/folder"))
    _ = try fixture.service.queue.enqueuePersistent(
        .createDirectory(directoryId: oldId, name: "folder", parentId: "ROOT",
                         remotePath: "/folder"))
    let outcome = try fixture.service.relocatePendingUploadForRename(
        oldObjectId: oldId, newObjectId: newId, oldRemotePath: "/folder",
        newParentId: "ROOT", newName: "renamed", newRemotePath: "/renamed",
        isEncrypted: false)
    guard case .notApplicable = outcome else {
        throw RelocFailure.assertion("A pending directory must use the non-upload rename path")
    }
    try relocRequire(try fixture.service.queue.itemsForFilePersistent(fileId: oldId).count == 1,
                     "The directory's createDirectory row must remain for the provider path")
    try relocRequire(try fixture.service.queue.pendingCommitEntries().isEmpty,
                     "No relocation intent may be created for a non-upload row")
    fixture.database.close()
}

// MARK: - R11

private func relocR11() async throws {
    // A relocation whose exact legacy row is superseded after the intent must not
    // wedge every commit. Its journal+gate remain, but no scheduler may PUT S.
    let fixture = try relocMakeFixture(isEncrypted: true)
    let bytes = Data("relocation R11 poisoned legacy loss".utf8)
    let s = "file_R11_s.c9r"
    let m = "file_R11_m.c9r"
    let sPath = "/remote/R11-s.c9r"
    let mPath = "/remote/R11-m.c9r"
    let pair = try relocSeedUnstartedPair(fixture, sourceId: s, sourceName: "s.txt",
                                          sourceRemotePath: sPath, bytes: bytes)
    fixture.service.journalFaultInjector = { point in
        if point == .relocationSyncWritten { throw RelocFailure.injected }
    }
    var interrupted = false
    do {
        _ = try fixture.service.relocatePendingUploadForRename(
            oldObjectId: s, newObjectId: m, oldRemotePath: sPath, newParentId: "ROOT",
            newName: "m.txt", newRemotePath: mPath, isEncrypted: true)
    } catch { interrupted = true }
    try relocRequire(interrupted, "R11 must retain its intent before the legacy rewrite")
    fixture.service.journalFaultInjector = nil
    try fixture.service.queue.removeUnstartedItemsPersistent(ids: [pair.legacyId])
    fixture.database.close()

    let reopened = try relocMakeFixture(isEncrypted: true, directory: fixture.root,
                                        vaultId: fixture.vaultId)
    reopened.vault.acceptedStableId = pair.stableId
    reopened.vault.acceptedSize = pair.size
    reopened.vault.acceptedModifiedAt = pair.acceptedModifiedAt
    // Recovery must contain the failure instead of throwing into every commit.
    try reopened.service.withJournalCommit {}
    let qh = try reopened.service.queue.conn.getHandle()
    let journal = try SQLiteStatement(db: qh, sql: """
        SELECT COUNT(*) FROM sync_commit_journal WHERE id LIKE 'relocation:%';
        """)
    let gate = try SQLiteStatement(db: qh, sql: """
        SELECT COUNT(*) FROM sync_relocation_gates WHERE wal_operation_id = ?;
        """)
    gate.bindText(pair.operationId, at: 1)
    try relocRequire(journal.step() == SQLITE_ROW && journal.columnInt64(at: 0) == 1,
                     "The unsatisfiable relocation intent stays durable")
    try relocRequire(gate.step() == SQLITE_ROW && gate.columnInt64(at: 0) == 1,
                     "The exact WAL participant remains gated")
    let walQueue = SyncOperationsWALQueue(syncDatabase: reopened.service.syncDatabase!,
                                          vaultId: fixture.vaultId, legacyQueue: reopened.service.queue)
    try relocRequire(try walQueue.nextReadyWAL() == nil
                     && (try walQueue.claimWAL(operationId: pair.operationId) == nil),
                     "Neither ready nor claim may authorize the old S upload")
    await reopened.service.processWALQueueAsync()
    try relocRequire(reopened.vault.uploads.isEmpty,
                     "A quarantined relocation never uploads S")
    reopened.database.close()
}

// MARK: - R12

private func relocR12() async throws {
    // A retry to a different destination must not allocate a second intent/gate
    // while the first intent exists. Recovery completes the first, then the retry
    // can relocate M→N without an orphaned gate.
    let fixture = try relocMakeFixture(isEncrypted: true)
    let bytes = Data("relocation R12 duplicate intent".utf8)
    let s = "file_R12_s.c9r"
    let m = "file_R12_m.c9r"
    let n = "file_R12_n.c9r"
    let sPath = "/remote/R12-s.c9r"
    let mPath = "/remote/R12-m.c9r"
    let nPath = "/remote/R12-n.c9r"
    let pair = try relocSeedUnstartedPair(fixture, sourceId: s, sourceName: "s.txt",
                                          sourceRemotePath: sPath, bytes: bytes)
    fixture.service.journalFaultInjector = { point in
        if point == .relocationMetadataWritten { throw RelocFailure.injected }
    }
    var interrupted = false
    do {
        _ = try fixture.service.relocatePendingUploadForRename(
            oldObjectId: s, newObjectId: m, oldRemotePath: sPath, newParentId: "ROOT",
            newName: "m.txt", newRemotePath: mPath, isEncrypted: true)
    } catch { interrupted = true }
    try relocRequire(interrupted, "R12 must retain the first intent")
    let qh = try fixture.service.queue.conn.getHandle()
    fixture.service.journalFaultInjector = nil

    // Recovery fails again at the VFS step, so the new destination must be
    // rejected by the exact participant gate before allocating a second intent.
    fixture.vault.failReconcile = true
    var retryable = false
    do {
        _ = try fixture.service.relocatePendingUploadForRename(
            oldObjectId: s, newObjectId: n, oldRemotePath: sPath, newParentId: "ROOT",
            newName: "n.txt", newRemotePath: nPath, isEncrypted: true)
    } catch is PendingRelocationRetryableError { retryable = true }
    try relocRequire(retryable,
                     "A retry to a different destination must wait for the earlier intent")
    try relocRequire(try fixture.vault.database.resolveItemIdentifier(pair.stableId) == s,
                     "The failed earlier intent still owns S")
    let activeGates = try SQLiteStatement(db: qh, sql: "SELECT COUNT(*) FROM sync_relocation_gates;")
    try relocRequire(activeGates.step() == SQLITE_ROW && activeGates.columnInt64(at: 0) == 1,
                     "A rejected retry must leave exactly one participant gate")

    fixture.vault.failReconcile = false
    try fixture.service.withJournalCommit {}
    try relocRequire(try fixture.vault.database.resolveItemIdentifier(pair.stableId) == m,
                     "Recovery later converges the earlier relocation to M")
    let gates = try SQLiteStatement(db: qh, sql: "SELECT COUNT(*) FROM sync_relocation_gates;")
    try relocRequire(gates.step() == SQLITE_ROW && gates.columnInt64(at: 0) == 0,
                     "The completed first intent leaves no orphan gate")

    let outcome = try fixture.service.relocatePendingUploadForRename(
        oldObjectId: m, newObjectId: n, oldRemotePath: mPath, newParentId: "ROOT",
        newName: "n.txt", newRemotePath: nPath, isEncrypted: true)
    guard case .relocated = outcome else {
        throw RelocFailure.assertion("The subsequent M→N relocation must proceed")
    }
    await fixture.service.processWALQueueAsync()
    try relocRequire(fixture.vault.uploads.count == 1
                     && fixture.vault.uploads[0].name == "n.txt",
                     "Exactly one PUT follows at N after the retry")
    let finalGates = try SQLiteStatement(db: qh, sql: "SELECT COUNT(*) FROM sync_relocation_gates;")
    try relocRequire(finalGates.step() == SQLITE_ROW && finalGates.columnInt64(at: 0) == 0,
                     "The final relocation retires its gate")
    fixture.database.close()
}

private extension SyncOperation {
    var isMove: Bool {
        if case .move = self { return true }
        return false
    }
}
