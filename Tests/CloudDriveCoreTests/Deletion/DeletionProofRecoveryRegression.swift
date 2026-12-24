import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport
@testable import CloudDriveSync

private struct DeletionProofFailure: Error { let message: String }
private final class DeletionProofStorage: StorageClient, @unchecked Sendable {
    let retryIdentity: String? = "deletion-proof-fixture-" + UUID().uuidString
    var present = true
    var failProof = false
    var deletes = 0
    var reads = 0
    func listDirectory(path: String) async throws -> [StorageResource] { [] }
    func currentResource(path: String) async throws -> StorageResource? {
        reads += 1
        if failProof { throw StorageError.serverError(statusCode: 503, message: "Proof unavailable") }
        return present ? StorageResource(path: path, displayName: "folder", isDirectory: true, contentLength: 0, etag: "\"remote-changed\"") : nil
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws { throw StorageError.invalidOperation }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws { throw StorageError.invalidOperation }
    func createDirectory(path: String) async throws { throw StorageError.invalidOperation }
    func delete(path: String) async throws {
        deletes += 1
        throw StorageError.indeterminateMutation("Directory DELETE must be checked before retrying")
    }
    func delete(path: String, expectedETag: String?) async throws { try await delete(path: path) }
    func move(from sourcePath: String, to destinationPath: String) async throws { throw StorageError.invalidOperation }
    func exists(path: String) async throws -> Bool { present }
}

func runDeletionProofRecoveryRegressionTests() async throws {
    func require(_ value: Bool, _ message: String) throws {
        if !value { throw DeletionProofFailure(message: message) }
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("delete-proof-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let folder = "/folder"
    func seedMetadata(_ service: SyncService) throws {
        try service.metadataStore.updateMetadataPersistent(FileMetadata(fileId: folder, name: "folder", parentId: "ROOT",
             isDirectory: true, syncStatus: .pendingDelete, remotePath: folder, etag: "\"old\""))
    }

    // Legacy: first uncertain DELETE is the sole mutation; scheduling and
    // restart do not turn the retained claim into another DELETE.
    do {
        let directory = root.appendingPathComponent("legacy")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let queue = OfflineSyncQueue(queueURL: directory.appendingPathComponent("queue.db"))
        let service = SyncService(metadataStore: SyncMetadataStore(metadataURL: directory.appendingPathComponent("metadata.db")),
                                  queue: queue, automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let storage = DeletionProofStorage()
        service.configure(storageClient: storage)
        try seedMetadata(service)
        try service.enqueuePersistent(.delete(fileId: folder, remotePath: folder), startProcessing: false)
        _ = await service.processQueueAsync()
        let held = try queue.allItemsPersistent().first
        try require(storage.deletes == 1 && held?.startedAt != nil && held?.lastError?.contains("delete-proof-required") == true,
                    "Legacy uncertain delete stays claimed for absence proof")
        try require((held?.nextAttemptAt?.timeIntervalSinceNow ?? 0) > 280, "Legacy proof is throttled")
        try queue.resetAbandonedItems(olderThan: 0)
        try require(try queue.nextReadyItem() == nil, "Legacy restart does not make delete runnable")
        _ = await service.processQueueAsync()
        try require(storage.deletes == 1 && storage.reads == 0, "Not-yet-due proof does not poll")
        let db = SQLiteConnection(dbPath: queue.persistenceURL)
        try db.execute(sql: "UPDATE sync_queue SET next_attempt_at=0;")
        _ = await service.processQueueAsync()
        try require(storage.deletes == 1 && storage.reads == 1 && queue.getCount() == 1, "Present/replaced object causes read-only hold")
        try db.execute(sql: "UPDATE sync_queue SET next_attempt_at=0;")
        storage.failProof = true
        _ = await service.processQueueAsync()
        try require(storage.deletes == 1 && queue.getCount() == 1, "Proof error retains deletion intent")
        try db.execute(sql: "UPDATE sync_queue SET next_attempt_at=0;")
        storage.failProof = false; storage.present = false
        _ = await service.processQueueAsync()
        try require(storage.deletes == 1 && queue.getCount() == 0, "Exact absence retires legacy intent without repeating DELETE")
    }

    // Historical directory retry: old builds had already cleared started_at.
    do {
        let directory = root.appendingPathComponent("history")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let queue = OfflineSyncQueue(queueURL: directory.appendingPathComponent("queue.db"))
        let service = SyncService(metadataStore: SyncMetadataStore(metadataURL: directory.appendingPathComponent("metadata.db")),
                                  queue: queue, automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let storage = DeletionProofStorage()
        service.configure(storageClient: storage)
        try seedMetadata(service)
        try service.enqueuePersistent(.delete(fileId: folder, remotePath: folder), startProcessing: false)
        guard let item = try queue.nextReadyItem() else { throw DeletionProofFailure(message: "missing historical fixture") }
        try queue.recordFailure(id: item.id, message: "Directory DELETE must be checked before retrying", conflict: false,
                                nextAttemptAt: nil, isAuthFailure: false, isPermanentFailure: false)
        _ = await service.processQueueAsync()
        try require(storage.deletes == 0 && storage.reads == 1 && queue.getCount() == 1,
                    "Historical uncertain directory intent must never be blindly replayed")
    }

    // WAL: separate phase/state persistence, metadata mirror stays pendingDelete.
    do {
        let directory = root.appendingPathComponent("wal")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vault = "delete-proof-wal-" + UUID().uuidString
        let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vault)
        defer { try? FileManager.default.removeItem(at: vaultDirectory) }
        let queue = OfflineSyncQueue(queueURL: directory.appendingPathComponent("queue.db"))
        let service = SyncService(vaultId: vault, metadataStore: SyncMetadataStore(metadataURL: directory.appendingPathComponent("metadata.db"), vaultId: vault),
                                  queue: queue, automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let storage = DeletionProofStorage()
        service.configure(storageClient: storage)
        try seedMetadata(service)
        guard let db = service.syncDatabase else { throw DeletionProofFailure(message: "missing WAL fixture DB") }
        _ = try service.commitDelete(objectId: folder, parentId: "ROOT", name: "folder", isDirectory: true, remotePath: folder, expectedBaseETag: nil)
        let walQueue = SyncOperationsWALQueue(syncDatabase: db, vaultId: vault, legacyQueue: queue)
        _ = await service.processWALQueueAsync()
        let held = try walQueue.abandonedSendingWAL().first
        try require(storage.deletes == 1 && held?.lastErrorCode == "delete-proof-required", "WAL uncertain DELETE retains sending proof state")
        try require(try service.metadataStore.getMetadataPersistent(fileId: folder)?.syncStatus == .pendingDelete,
                    "WAL deletion failure is presented as pendingDelete")
        try walQueue.resetAbandonedWAL()
        try require(try walQueue.nextReadyWAL() == nil, "WAL restart does not reset a proof-held delete")
        try db.execute(sql: "UPDATE sync_operations_wal SET next_retry_at=0 WHERE operation_type='delete';")
        _ = await service.processWALQueueAsync()
        try require(storage.deletes == 1 && !(try walQueue.abandonedSendingWAL()).isEmpty, "WAL proof with present object stays held")
        try db.execute(sql: "UPDATE sync_operations_wal SET next_retry_at=0 WHERE operation_type='delete';")
        storage.present = false
        _ = await service.processWALQueueAsync()
        try require(storage.deletes == 1 && (try walQueue.abandonedSendingWAL()).isEmpty, "WAL exact absence finishes without another DELETE")
    }
    // An explicitly accepted WAL receipt survives a crash between the
    // prepared enqueue journal and the atomically linked legacy row.
    do {
        let directory = root.appendingPathComponent("receipt-journal")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vault = "delete-proof-receipt-" + UUID().uuidString
        let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vault)
        defer { try? FileManager.default.removeItem(at: vaultDirectory) }
        let queue = OfflineSyncQueue(queueURL: directory.appendingPathComponent("queue.db"))
        let service = SyncService(vaultId: vault, metadataStore: SyncMetadataStore(metadataURL: directory.appendingPathComponent("metadata.db"), vaultId: vault),
                                  queue: queue, automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let storage = DeletionProofStorage()
        service.configure(storageClient: storage)
        guard let receipt = try service.commitDelete(objectId: folder, parentId: "ROOT", name: "folder",
                        isDirectory: true, remotePath: folder, expectedBaseETag: nil) else {
            throw DeletionProofFailure(message: "missing accepted WAL receipt")
        }
        let metadata = FileMetadata(fileId: folder, name: "folder", parentId: "ROOT", isDirectory: true,
                                    syncStatus: .pendingDelete, remotePath: folder)
        service.journalFaultInjector = { point in
            if point == .enqueuePrepared { throw DeletionProofFailure(message: "injected acceptance interruption") }
        }
        do {
            try service.enqueuePersistent(.deleteItem(fileId: folder, remotePath: folder, isDirectory: true,
                    directoryId: nil, vaultId: vault), startProcessing: false,
                    deletionReceipt: receipt, deletionMetadata: metadata)
            throw DeletionProofFailure(message: "fault did not interrupt prepared delete")
        } catch let error as DeletionProofFailure {
            try require(error.message == "injected acceptance interruption", "prepared delete was durably interrupted")
        }
        try require(queue.getCount() == 0, "Interrupted acceptance has no pretend legacy row")
        service.journalFaultInjector = nil
        try service.withJournalCommit {}
        let legacy = try queue.allItemsPersistent()
        try require(legacy.count == 1 && (try queue.legacyItemId(forWALOperation: receipt.operationId)) == legacy.first?.id,
                    "Receipt recovery restores the exact durable reverse link")
        try require(try service.metadataStore.getMetadataPersistent(fileId: folder)?.syncStatus == .pendingDelete,
                    "Receipt recovery restores pendingDelete presentation")
        _ = await service.processQueueAsync()
        try require(storage.deletes == 1, "Recovered receipt sends at most one DELETE via legacy")
        _ = await service.processWALQueueAsync()
        try require(storage.deletes == 1, "Linked WAL observes uncertain legacy deletion without another DELETE")
    }

    print("DeletionProofRecoveryRegression: passed")
}
