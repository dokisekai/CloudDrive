import Foundation
import CryptoKit
import SQLite3
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
@testable import CloudDriveSync

private enum UploadRecoveryWorkerFailure: Error {
    case injected
    case assertion(String)
}

private final class UploadRecoveryWorkerStorage: StorageClient, @unchecked Sendable {
    private let lock = NSLock()
    private var files: [String: Data] = [:]
    private var revisions: [String: String] = [:]
    private var uploadCount = 0
    private var proofCount = 0
    private var moveCount = 0
    private var sequence = 0
    var beforeUpload: (() throws -> Void)?
    var errorAfterCommit: Error?
    var proofFailure: Error?
    var moveReturnNoTag = false
    var movePreservesSourceTag = false
    var moveLoseReply = false
    var hasPathIndependentStrongContentRevision = false

    var uploads: Int { lock.lock(); defer { lock.unlock() }; return uploadCount }
    var proofs: Int { lock.lock(); defer { lock.unlock() }; return proofCount }
    var moves: Int { lock.withLock { moveCount } }

    func seedRemote(path: String, bytes: Data, etag: String = "\"seeded\"") {
        lock.lock()
        files[path] = bytes
        revisions[path] = etag
        lock.unlock()
    }

    func removeRemote(path: String) {
        lock.lock()
        files.removeValue(forKey: path)
        revisions.removeValue(forKey: path)
        lock.unlock()
    }

    func listDirectory(path: String) async throws -> [StorageResource] { [] }
    func currentResource(path: String) async throws -> StorageResource? {
        lock.withLock {
            if path == "/proof-parent" {
                return StorageResource(path: path, displayName: "proof-parent", isDirectory: true, contentLength: 0)
            }
            guard let bytes = files[path] else { return nil }
            return StorageResource(path: path, displayName: (path as NSString).lastPathComponent,
                isDirectory: false, contentLength: Int64(bytes.count), etag: revisions[path])
        }
    }


    func downloadFile(path: String, to destinationURL: URL,
                      progress: @escaping (Double) -> Void) async throws {
        lock.lock()
        let bytes = files[path]
        lock.unlock()
        guard let bytes else { throw StorageError.notFound }
        try bytes.write(to: destinationURL)
        progress(1)
    }

    func uploadFile(localURL: URL, to remotePath: String,
                    progress: @escaping (Double) -> Void) async throws {
        _ = try await upload(localURL: localURL, remotePath: remotePath,
                             mode: .forceOverwrite, progress: progress)
    }

    @discardableResult
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode,
                    progress: @escaping (Double) -> Void) async throws -> String? {
        try await upload(localURL: localURL, remotePath: remotePath, mode: mode, progress: progress)
    }

    private func upload(localURL: URL, remotePath: String, mode: StorageWriteMode,
                        progress: @escaping (Double) -> Void) async throws -> String? {
        let bytes = try Data(contentsOf: localURL)
        try beforeUpload?()
        lock.lock()
        uploadCount += 1
        if case .createIfAbsent = mode, files[remotePath] != nil {
            lock.unlock()
            throw StorageError.serverError(statusCode: 412, message: "Remote already exists")
        }
        if case .replace(let expected) = mode, revisions[remotePath] != expected {
            lock.unlock()
            throw StorageError.serverError(statusCode: 412, message: "Revision changed")
        }
        sequence += 1
        let etag = "\"worker-v\(sequence)\""
        files[remotePath] = bytes
        revisions[remotePath] = etag
        lock.unlock()
        progress(1)
        if let errorAfterCommit {
            self.errorAfterCommit = nil
            throw errorAfterCommit
        }
        return etag
    }

    func verifyUploadedContent(localURL: URL, remotePath: String) async throws -> String? {
        let accepted = try Data(contentsOf: localURL)
        lock.lock()
        proofCount += 1
        let failure = proofFailure
        let remote = files[remotePath]
        let etag = revisions[remotePath]
        lock.unlock()
        if let failure { throw failure }
        guard remote == accepted, let etag,
              !etag.isEmpty, !etag.hasPrefix("W/"), etag != "*" else { return nil }
        return etag
    }

    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {
        lock.lock()
        files.removeValue(forKey: path)
        revisions.removeValue(forKey: path)
        lock.unlock()
    }
    func move(from sourcePath: String, to destinationPath: String) async throws {
        lock.lock()
        files[destinationPath] = files.removeValue(forKey: sourcePath)
        revisions[destinationPath] = revisions.removeValue(forKey: sourcePath)
        lock.unlock()
    }
    func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        try lock.withLock {
            guard let bytes = files[sourcePath], revisions[sourcePath] == expectedETag, files[destinationPath] == nil else {
                throw StorageError.serverError(statusCode: 412, message: "Fixture MOVE source/target condition")
            }
            moveCount += 1; sequence += 1
            let tag = movePreservesSourceTag ? expectedETag! : "\"moved-\(sequence)\""
            files.removeValue(forKey: sourcePath); revisions.removeValue(forKey: sourcePath)
            files[destinationPath] = bytes; revisions[destinationPath] = tag
            if moveLoseReply { throw URLError(.networkConnectionLost) }
            return moveReturnNoTag ? nil : tag
        }
    }
    func exists(path: String) async throws -> Bool {
        lock.lock(); defer { lock.unlock() }; return files[path] != nil
    }
}

private final class UploadRecoveryAttemptVFS: SyncVaultAccess, @unchecked Sendable {
    let vaultId: String?
    let isEncrypted = true
    let failure: Error
    private let lock = NSLock()
    private var proofCount = 0
    var proofs: Int { lock.withLock { proofCount } }

    init(vaultId: String, failure: Error) { self.vaultId = vaultId; self.failure = failure }

    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?,
                    progress: ((Double) -> Void)?) async throws -> VirtualFileItem { throw failure }
    func uploadFileForSync(localURL: URL, name: String, parentId: String, expectedETag: String?,
                           progress: ((Double) -> Void)?) async throws -> VirtualFileItem { throw failure }
    func verifyUploadForSync(localURL: URL, name: String, parentId: String,
                             acceptedSize: Int64, acceptedModifiedAt: Date) async throws -> VirtualFileItem? {
        lock.withLock { proofCount += 1 }
        return nil
    }
    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws {}
    func deleteFromLocalDatabaseOnly(itemId: String) {}
    func downloadFile(fileId: String, to destinationURL: URL,
                      progress: ((Double) -> Void)?) async throws {}
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem {
        throw StorageError.notSupported("Unused upload test stub")
    }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws {}
}

private final class HistoricalUploadProofVault: SyncVaultAccess {
    let vaultId: String?
    let isEncrypted = true
    let storage: UploadRecoveryWorkerStorage
    let object = "file-historical"
    let stable = "fp-original-identity"
    let target = "/proof-parent/file.c9r"
    var retired = false
    var moved = false
    let movedTarget = "/proof-parent/moved.c9r"
    init(_ vault: String, _ storage: UploadRecoveryWorkerStorage) { self.vaultId = vault; self.storage = storage }
    func resolveItemIdentifier(_ id: String) throws -> String {
        guard id == stable else { throw ItemIdentityError.unmapped }
        if retired { throw ItemIdentityError.retired }
        return object
    }
    func recoveryUploadTarget(name: String, parentId: String) throws -> String? {
        guard parentId == "ROOT" else { return nil }
        if name == "sample.bin" { return target }
        if name == "moved.bin" { return movedTarget }
        return nil
    }
    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        try await uploadFileForSync(localURL: localURL, name: name, parentId: parentId, expectedETag: expectedETag, progress: progress)
    }
    func uploadFileForSync(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        precondition(expectedETag == nil)
        let tag = try await storage.uploadFile(localURL: localURL, to: target, mode: .createIfAbsent, progress: { progress?($0) })
        return VirtualFileItem(id: object, name: name, isDirectory: false,
            size: Int64(try Data(contentsOf: localURL).count), modifiedAt: Date(), parentId: parentId, remotePath: target, etag: tag)
    }
    func verifyUploadForSync(localURL: URL, name: String, parentId: String, acceptedSize: Int64, acceptedModifiedAt: Date) async throws -> VirtualFileItem? {
        guard let tag = try await storage.verifyUploadedContent(localURL: localURL, remotePath: target) else { return nil }
        return VirtualFileItem(id: object, name: name, isDirectory: false, size: acceptedSize,
            modifiedAt: acceptedModifiedAt, parentId: parentId, remotePath: target, etag: tag)
    }
    func uploadSourceStableIdentifier(for id: String) throws -> String? { retired ? "fp-independently-created" : stable }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws {}
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem, expectedSourceStableId: String?) throws -> UploadReconciliationResult {
        guard expectedSourceStableId == stable else { throw ItemIdentityError.unmapped }
        if retired { throw ItemIdentityError.retired }
        if moved {
            let current = VirtualFileItem(id: object, name: "moved.bin", isDirectory: false, size: item.size,
                modifiedAt: item.modifiedAt, parentId: "ROOT", syncStatus: .pendingMove, remotePath: movedTarget, etag: item.etag)
            return UploadReconciliationResult(currentItem: current, didReconcile: true, sourceKeyReused: false)
        }
        return UploadReconciliationResult(currentItem: item, didReconcile: true, sourceKeyReused: false)
    }
    func isManagedFileSlot(remotePath: String) throws -> Bool { moved && [target, movedTarget].contains(remotePath) }
    func moveManagedFileOwner(id: String, expectedStableId: String, oldRemotePath: String, newCanonicalId: String,
                              newParentId: String, newName: String, newRemotePath: String) throws {
        guard id == object, expectedStableId == stable, oldRemotePath == target, newRemotePath == movedTarget,
              newParentId == "ROOT", newName == "moved.bin" else { throw ItemIdentityError.unmapped }
        moved = true
    }
    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws {}
    func deleteFromLocalDatabaseOnly(itemId: String) {}
    func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws {}
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem { throw StorageError.notSupported("fixture") }
}

func runUploadRecoveryWorkerRegressionTests() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("upload-recovery-worker-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
        if try !condition() { throw UploadRecoveryWorkerFailure.assertion(message) }
    }

    func makeService(vaultId: String, directory: URL,
                     storage: UploadRecoveryWorkerStorage) -> SyncService {
        let service = SyncService(
            vaultId: vaultId,
            metadataStore: SyncMetadataStore(
                metadataURL: directory.appendingPathComponent("metadata.db"), vaultId: vaultId),
            queue: OfflineSyncQueue(queueURL: directory.appendingPathComponent("queue.db")),
            networkMonitor: NetworkRecoveryStubNetwork(),
            automaticallyProcessesQueue: false,
            notifiesFileProvider: false)
        service.configure(storageClient: storage)
        return service
    }

    func clearAcceptedSnapshot(_ queue: OfflineSyncQueue, id: String) throws {
        let statement = try SQLiteStatement(db: try queue.conn.getHandle(), sql: """
            UPDATE sync_queue SET accepted_size = NULL, accepted_modified_at = NULL WHERE id = ?;
            """)
        statement.bindText(id, at: 1)
        try require(statement.step() == SQLITE_DONE, "Failed to construct a pre-upgrade queue row")
    }

    func corruptCompletionReceipt(_ queue: OfflineSyncQueue, operationId: String) throws {
        let statement = try SQLiteStatement(db: try queue.conn.getHandle(), sql: """
            INSERT INTO sync_commit_journal(id, entry_json) VALUES (?, ?)
            ON CONFLICT(id) DO UPDATE SET entry_json = excluded.entry_json;
            """)
        statement.bindText("completion:" + operationId, at: 1)
        statement.bindText("{not-json", at: 2)
        try require(statement.step() == SQLITE_DONE, "Failed to corrupt the durable completion fixture")
    }

    // Historical dual-track cases have exact stable identity and content
    // generation ownership; unrelated legacy-only operations remain fail-closed.
    for scenario in ["absent", "historical-null", "wrong-parent", "occupied", "retired-receipt", "retired-receipt-mismatch"] {
        let vid = "historical-upload-" + scenario + "-" + UUID().uuidString
        let directory = root.appendingPathComponent(scenario)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let storage = UploadRecoveryWorkerStorage()
        let service = makeService(vaultId: vid, directory: directory, storage: storage)
        let vfs = HistoricalUploadProofVault(vid, storage)
        service.configure(storageClient: storage, vfs: vfs)
        let db = service.syncDatabase!
        let accepted = Data("historical payload".utf8)
        let stage = directory.appendingPathComponent("stage")
        try accepted.write(to: stage)
        let mtime = Date(timeIntervalSince1970: 1_700_000_000)
        let rec = try SyncGenerationCommitter(syncDatabase: db, vaultId: vid).commitGeneration(
            payloadURL: stage, objectId: vfs.object, parentId: nil, name: "sample.bin", isDirectory: false,
            remotePath: vfs.target, operationType: "createFile", expectedBaseETag: nil, currentETag: nil,
            sourceStableId: vfs.stable, localModifiedAt: mtime)
        if scenario == "historical-null" || scenario == "wrong-parent" {
            let parent = try SQLiteStatement(db: db.getHandle(), sql: "UPDATE sync_operations_wal SET parent_id=? WHERE operation_id=?;")
            parent.bindOptionalText(scenario == "historical-null" ? nil : "independent-parent", at: 1)
            parent.bindText(rec.operationId, at: 2)
            try require(parent.step() == SQLITE_DONE, "Fixture parent revision")
        }
        let hash = try SQLiteStatement(db: db.getHandle(), sql: "SELECT payload_path FROM item_generations WHERE generation_id=?;")
        hash.bindText(rec.generationId, at: 1)
        try require(hash.step() == SQLITE_ROW, "Historical fixture generation missing")
        let path = hash.columnText(at: 0)
        let meta = FileMetadata(fileId: vfs.object, name: "sample.bin", parentId: "ROOT", isDirectory: false,
            syncStatus: .pendingUpload, localPath: path, remotePath: vfs.target,
            size: Int64(accepted.count), localModifiedAt: mtime)
        try service.metadataStore.updateMetadataPersistent(meta)
        try service.enqueuePersistent(.encryptedUpload(fileId: vfs.object, fileName: "sample.bin", parentId: "ROOT",
            localPath: path, vaultId: vid), startProcessing: false, sourceStableId: vfs.stable)
        guard let item = try service.queue.nextReadyItem(),
              let claimed = try service.queue.claimItem(id: item.id) else {
            throw UploadRecoveryWorkerFailure.assertion("Historical queue claim missing")
        }
        if try service.queue.walOperationId(forLegacyItem: item.id) == nil {
            try service.queue.linkLegacyItem(id: item.id, toWALOperation: rec.operationId)
        }
        if scenario.hasPrefix("retired-receipt") {
            let tag = "\"old-confirmed\""
            storage.seedRemote(path: vfs.target, bytes: accepted,
                               etag: scenario == "retired-receipt" ? tag : "\"new-revision\"")
            var newMeta = meta
            newMeta.syncStatus = .cloudOnly; newMeta.localPath = nil; newMeta.etag = "\"new-owner-tag\""
            try service.metadataStore.updateMetadataPersistent(newMeta)
            vfs.retired = true
            var confirmed = meta; confirmed.etag = tag; confirmed.syncStatus = .synced
            let receipt = SyncCompletionReceipt(item: claimed, etag: tag, remotePath: vfs.target,
                replacement: confirmed, stagedPath: nil, deleted: false, metadataFallback: meta,
                wal: SyncWALCompletion(operationId: rec.operationId, objectId: vfs.object, generationId: rec.generationId, operationType: "createFile"),
                legacyItemId: item.id, sourceStableId: vfs.stable)
            try service.queue.persistCommitEntry(SyncCommitEntry(id: "completion:" + item.id, kind: .completion, receipt: receipt))
            _ = await service.processQueueAsync()
            try require(storage.uploads == 0 && service.metadataStore.getMetadataPersistent(fileId: vfs.object) == newMeta,
                        "Retired receipt must never update same-key new owner")
            if scenario == "retired-receipt" {
                try require(service.queue.getCount() == 0 && service.queue.pendingCommitEntries().isEmpty, "Exact verified retired receipt should finish")
                let archive = try SQLiteStatement(db: service.queue.conn.getHandle(), sql: "SELECT count(*) FROM sync_retired_upload_receipts;")
                try require(archive.step() == SQLITE_ROW && archive.columnInt64(at: 0) == 1, "Archived receipt must be durable")
            } else {
                try require(service.queue.getCount() == 1 && service.queue.pendingCommitEntries().count == 1, "Different remote revision must preserve original receipt")
            }
        } else {
            if scenario == "occupied" { storage.seedRemote(path: vfs.target, bytes: Data("foreign".utf8)) }
            _ = await service.processQueueAsync()
            if scenario == "absent" || scenario == "historical-null" {
                try require(storage.uploads == 1 && service.queue.getCount() == 0, "Exact absent create must resume with one conditional create")
            } else {
                try require(storage.uploads == 0 && service.queue.getCount() == 1, "Occupied destination must remain claimed without a write")
            }
        }
        print("HISTORICAL UPLOAD PASS \(scenario)")
    }

    if FileSlotTimelineFeature.isEnabled {
        for scenario in ["pending", "inflight-committed", "inflight-absent", "settled", "no-tag-opaque", "no-tag-digest", "move-reply-lost"] {
            let vid = "managed-move-worker-" + UUID().uuidString
            let directory = root.appendingPathComponent("managed-move-" + scenario)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let backend = UploadRecoveryWorkerStorage()
            let service = makeService(vaultId: vid, directory: directory, storage: backend)
            let owner = HistoricalUploadProofVault(vid, backend)
            service.configure(storageClient: backend, vfs: owner)
            let payload = directory.appendingPathComponent("payload")
            let bytes = Data("managed-\(scenario)".utf8); try bytes.write(to: payload)
            let mtime = Date(timeIntervalSince1970: 1700000000)
            let db = service.syncDatabase!
            let specialMove = scenario.hasPrefix("no-tag") || scenario == "move-reply-lost"
            let settled = scenario == "settled" || specialMove
            let digest = "\"sha256-" + SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined() + "\""
            let base = scenario.hasPrefix("no-tag") ? digest : "\"seeded\""
            if scenario.hasPrefix("no-tag") { backend.moveReturnNoTag = true; backend.movePreservesSourceTag = true }
            if scenario == "no-tag-digest" { backend.hasPathIndependentStrongContentRevision = true }
            if scenario == "move-reply-lost" { backend.moveLoseReply = true }
            if settled {
                backend.seedRemote(path: owner.target, bytes: bytes, etag: base)
                try service.metadataStore.updateMetadataPersistent(FileMetadata(fileId: owner.object, name: "sample.bin", parentId: "ROOT", isDirectory: false,
                    syncStatus: .synced, remotePath: owner.target, size: Int64(bytes.count), localModifiedAt: mtime, etag: base))
            } else {
                let gen = try SyncGenerationCommitter(syncDatabase: db, vaultId: vid).commitGeneration(payloadURL: payload,
                    objectId: owner.object, parentId: "ROOT", name: "sample.bin", isDirectory: false, remotePath: owner.target,
                    operationType: "createFile", expectedBaseETag: nil, currentETag: nil, sourceStableId: owner.stable, localModifiedAt: mtime)
                let q = try SQLiteStatement(db: db.getHandle(), sql: "SELECT payload_path FROM item_generations WHERE generation_id=?;")
                q.bindText(gen.generationId, at: 1); try require(q.step() == SQLITE_ROW, "Managed move payload missing")
                let path = q.columnText(at: 0)
                try service.metadataStore.updateMetadataPersistent(FileMetadata(fileId: owner.object, name: "sample.bin", parentId: "ROOT", isDirectory: false,
                    syncStatus: .pendingUpload, localPath: path, remotePath: owner.target, size: Int64(bytes.count), localModifiedAt: mtime))
                try service.enqueuePersistent(.encryptedUpload(fileId: owner.object, fileName: "sample.bin", parentId: "ROOT", localPath: path, vaultId: vid),
                    startProcessing: false, sourceStableId: owner.stable)
                guard let legacy = try service.queue.nextReadyItem() else { throw UploadRecoveryWorkerFailure.assertion("Managed move pending upload missing") }
                if try service.queue.walOperationId(forLegacyItem: legacy.id) == nil { try service.queue.linkLegacyItem(id: legacy.id, toWALOperation: gen.operationId) }
                if scenario.hasPrefix("inflight") { _ = try service.queue.claimItem(id: legacy.id) }
                if scenario == "inflight-committed" { backend.seedRemote(path: owner.target, bytes: bytes) }
            }
            _ = try service.acceptQueuedFileMove(objectId: owner.object, stableId: owner.stable, oldParentId: "ROOT", oldName: "sample.bin", sourcePath: owner.target,
                newCanonicalId: "file_moved", newParentId: "ROOT", newName: "moved.bin", targetPath: owner.movedTarget,
                baseETag: settled ? base : nil)
            try require(owner.moved && backend.moves == 0, "Move accepted locally without network request")
            _ = await service.processQueueAsync()
            if scenario == "no-tag-opaque" || scenario == "move-reply-lost" {
                guard let pending = try service.queue.itemsForFilePersistent(fileId: owner.object).first,
                      let movement = try service.acceptedFileMove(item: pending) else { throw UploadRecoveryWorkerFailure.assertion("Unknown MOVE receipt not retained") }
                let committed = try service.committedMoveSourceRevision(movement)
                try require(backend.moves == 1 && (scenario == "no-tag-opaque" ? committed == base : committed == nil),
                            "Known successful no-tag MOVE and lost response require different durable evidence")
                // Restart with the same queue/sync_v2 stores. In the known 2xx
                // case even an external source recreation + missing destination
                // must never authorize reissuing this already confirmed MOVE.
                if scenario == "no-tag-opaque" { backend.removeRemote(path: owner.movedTarget); backend.seedRemote(path: owner.target, bytes: bytes, etag: base) }
                let reopened = makeService(vaultId: vid, directory: directory, storage: backend)
                reopened.configure(storageClient: backend, vfs: owner)
                let retry = try SQLiteStatement(db: reopened.queue.conn.getHandle(), sql: "UPDATE sync_queue SET next_attempt_at=NULL,is_permanent_failure=0,retry_count=0,is_auth_failure=0,blocked_by_conflict=0 WHERE id=?;")
                retry.bindText(pending.id, at: 1); try require(retry.step() == SQLITE_DONE, "Cannot make proof retry eligible")
                _ = await reopened.processQueueAsync()
                try require(backend.moves == 1 && reopened.queue.getCount() == 1, "Unverified MOVEs are read-only or exact-state refused on retry")
                try require(try reopened.committedMoveSourceRevision(movement) == committed, "Move confirmation evidence survives reopen")
                print("MANAGED MOVE PROOF PASS \(scenario)")
                continue
            }
            try require(backend.moves == 1 && service.queue.getCount() == 0, "Legacy-first move must complete in \(scenario)")
            let sourceExists = try await backend.exists(path: owner.target)
            let destination = try await backend.currentResource(path: owner.movedTarget)
            try require(!sourceExists && destination?.contentLength == Int64(bytes.count), "Only moved target remains")
            let metadata = try service.metadataStore.getMetadataPersistent(fileId: owner.object)
            try require(metadata?.name == "moved.bin" && metadata?.remotePath == owner.movedTarget && metadata?.etag == destination?.etag, "Same stable owner presents verified move target")
            print("MANAGED MOVE LEGACY PASS \(scenario)")
        }
    }

    // Verify the actual legacy consumer, not synthetic audit rows. A copied
    // file is a new accepted upload, and completion must record upload time.
    do {
        let directory = root.appendingPathComponent("legacy-audit-copy")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vid = "legacy-audit-copy-" + UUID().uuidString
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vid)) }
        let storage = UploadRecoveryWorkerStorage()
        let service = makeService(vaultId: vid, directory: directory, storage: storage)
        let payload = directory.appendingPathComponent("copy.bin")
        try Data("copied file bytes".utf8).write(to: payload)
        let oldSink = OperationAuditLog.eventSink
        var events: [OperationAuditEntry] = []
        let lock = NSLock()
        OperationAuditLog.eventSink = { entry in lock.withLock { events.append(entry) } }
        defer { OperationAuditLog.eventSink = oldSink }
        try service.enqueuePersistent(.upload(fileId: "/copy.bin", localPath: payload.path, remotePath: "/copy.bin"), startProcessing: false)
        _ = await service.processQueueAsync()
        let records = lock.withLock { events.filter { $0.vaultId == vid } }
        let matching = records.filter { $0.op == "UPLOAD" && $0.result == "OK" && $0.detailField("phase") == "confirmed" }
        try require(storage.uploads == 1 && service.queue.getCount() == 0 && matching.count == 1
                    && matching[0].durationMs != nil && matching[0].isCompletedNetworkTransfer
                    && !records.contains(where: { $0.op == "DOWNLOAD" }),
                    "Actual legacy copy records exactly one confirmed upload with elapsed time, no download")
        print("AUDIT PASS actual legacy worker confirmed upload with elapsed time")
    }

    // A real legacy worker performs exactly one PUT. The first receipt-write fault
    // retains the result; same-process recovery persists it before finalization.
    do {
        let name = "legacy-same-process"
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vaultId = "\(name)-\(UUID().uuidString)"
        let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vaultId)
        defer { try? FileManager.default.removeItem(at: vaultDirectory) }
        let storage = UploadRecoveryWorkerStorage()
        let service = makeService(vaultId: vaultId, directory: directory, storage: storage)
        let payload = directory.appendingPathComponent("payload.bin")
        let bytes = Data("legacy one-put receipt recovery".utf8)
        try bytes.write(to: payload)
        try service.enqueuePersistent(.upload(
            fileId: "/report.bin", localPath: payload.path, remotePath: "/report.bin"),
            startProcessing: false)
        service.journalFaultInjector = { point in
            if point == .completionReceiptPersisting { throw UploadRecoveryWorkerFailure.injected }
        }
        _ = await service.processQueueAsync()
        try require(storage.uploads == 1 && service.queue.getCount() == 1
            && service.hasVolatileCompletion(operationId: service.queue.getAllItems()[0].id),
            "Legacy worker must retain its volatile result after one PUT")
        service.journalFaultInjector = nil
        _ = await service.processQueueAsync()
        try require(storage.uploads == 1 && service.queue.getCount() == 0
            && service.queue.pendingCommitEntries().isEmpty,
            "Legacy same-process recovery must finish the receipt without a second PUT")
    }

    // Discarding the service models a cold restart after the PUT but before the
    // first receipt write. The new process can complete only through strict proof.
    do {
        let name = "legacy-cold-proof"
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vaultId = "\(name)-\(UUID().uuidString)"
        let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vaultId)
        defer { try? FileManager.default.removeItem(at: vaultDirectory) }
        let storage = UploadRecoveryWorkerStorage()
        let first = makeService(vaultId: vaultId, directory: directory, storage: storage)
        let payload = directory.appendingPathComponent("payload.bin")
        let bytes = Data("legacy cold content proof".utf8)
        try bytes.write(to: payload)
        try first.enqueuePersistent(.upload(
            fileId: "/cold.bin", localPath: payload.path, remotePath: "/cold.bin"),
            startProcessing: false)
        first.journalFaultInjector = { point in
            if point == .completionReceiptPersisting { throw UploadRecoveryWorkerFailure.injected }
        }
        _ = await first.processQueueAsync()
        try require(storage.uploads == 1, "Legacy cold fixture must perform its initial PUT")

        let reopened = makeService(vaultId: vaultId, directory: directory, storage: storage)
        _ = await reopened.processQueueAsync()
        try require(storage.uploads == 1 && storage.proofs == 1
            && reopened.queue.getCount() == 0,
            "Legacy cold proof must complete the existing remote bytes without another PUT")
    }

    // A missing or different remote revision is not permission to upload again.
    // Keep the legacy row claimed until a later proof pass can prove exact bytes.
    do {
        let name = "legacy-unproven"
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vaultId = "\(name)-\(UUID().uuidString)"
        let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vaultId)
        defer { try? FileManager.default.removeItem(at: vaultDirectory) }
        let storage = UploadRecoveryWorkerStorage()
        let service = makeService(vaultId: vaultId, directory: directory, storage: storage)
        let payload = directory.appendingPathComponent("payload.bin")
        let bytes = Data("legacy unproven remains claimed".utf8)
        try bytes.write(to: payload)
        try service.enqueuePersistent(.upload(
            fileId: "/pending.bin", localPath: payload.path, remotePath: "/pending.bin"),
            startProcessing: false)
        guard let ready = try service.queue.nextReadyItem(),
              let claimed = try service.queue.claimItem(id: ready.id) else {
            throw UploadRecoveryWorkerFailure.assertion("Missing claimed legacy recovery row")
        }
        storage.seedRemote(path: "/pending.bin", bytes: Data("different".utf8))
        let retry = await service.processQueueAsync()
        try require(storage.uploads == 0 && retry != nil
            && service.queue.allItemsPersistent().first(where: { $0.id == claimed.id })?.startedAt != nil
            && service.queue.nextReadyItem() == nil,
            "Unproven legacy upload must stay claimed and schedule proof recovery, never PUT")
        storage.seedRemote(path: "/pending.bin", bytes: bytes, etag: "\"proven-later\"")
        _ = await service.processQueueAsync()
        try require(storage.uploads == 0 && service.queue.getCount() == 0,
            "A later exact-byte proof must finish legacy recovery with zero PUTs")
    }

    // The PUT commits remotely but its response is lost. A transient proof outage
    // must not turn the original claim back into a runnable second PUT.
    do {
        let name = "legacy-ambiguous-response"
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vaultId = "\(name)-\(UUID().uuidString)"
        let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vaultId)
        defer { try? FileManager.default.removeItem(at: vaultDirectory) }
        let storage = UploadRecoveryWorkerStorage()
        let service = makeService(vaultId: vaultId, directory: directory, storage: storage)
        let payload = directory.appendingPathComponent("payload.bin")
        let bytes = Data("ambiguous legacy response requires proof".utf8)
        try bytes.write(to: payload)
        try service.enqueuePersistent(.upload(
            fileId: "/ambiguous.bin", localPath: payload.path, remotePath: "/ambiguous.bin"),
            startProcessing: false)
        guard let operationId = service.queue.getAllItems().first?.id else {
            throw UploadRecoveryWorkerFailure.assertion("Missing ambiguous legacy fixture")
        }
        storage.errorAfterCommit = URLError(.networkConnectionLost)
        storage.proofFailure = URLError(.networkConnectionLost)
        let firstRetry = await service.processQueueAsync()
        try require(storage.uploads == 1 && firstRetry != nil
            && service.queue.allItemsPersistent().first(where: { $0.id == operationId })?.startedAt != nil
            && service.queue.nextReadyItem() == nil,
            "A lost upload response must retain the legacy claim instead of scheduling another PUT")
        let secondRetry = await service.processQueueAsync()
        try require(storage.uploads == 1 && storage.proofs == 1 && secondRetry != nil
            && service.queue.getCount() == 1,
            "A failed proof pass must keep the ambiguous upload claimed and retry verification")
        storage.proofFailure = nil
        _ = await service.processQueueAsync()
        try require(storage.uploads == 1 && storage.proofs == 2
            && service.queue.getCount() == 0,
            "Strict proof must finish the ambiguous legacy upload with exactly one PUT")
    }

    // Local encrypted staging failures happen before the content request. They
    // use the normal retry path; only an explicit started-attempt marker retains
    // the claim for proof recovery.
    for startedAttempt in [false, true] {
        let name = startedAttempt ? "encrypted-started-507" : "encrypted-preflight-507"
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vaultId = "\(name)-\(UUID().uuidString)"
        let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vaultId)
        defer { try? FileManager.default.removeItem(at: vaultDirectory) }
        let storage = UploadRecoveryWorkerStorage()
        let service = makeService(vaultId: vaultId, directory: directory, storage: storage)
        let local507 = StorageError.serverError(statusCode: 507, message: "Encrypted staging capacity")
        let vfs = UploadRecoveryAttemptVFS(
            vaultId: vaultId,
            failure: startedAttempt ? StorageUploadAttemptError(underlying: local507) : local507)
        service.configure(storageClient: storage, vfs: vfs)
        let payload = directory.appendingPathComponent("payload.bin")
        try Data("encrypted attempt boundary".utf8).write(to: payload)
        try service.enqueuePersistent(.encryptedUpload(
            fileId: "file_attempt", fileName: "attempt.bin", parentId: "ROOT",
            localPath: payload.path, vaultId: vaultId), startProcessing: false)
        guard let operationId = service.queue.getAllItems().first?.id else {
            throw UploadRecoveryWorkerFailure.assertion("Missing encrypted attempt fixture")
        }
        _ = await service.processQueueAsync()
        let failed = try service.queue.allItemsPersistent().first(where: { $0.id == operationId })
        if startedAttempt {
            try require(failed?.startedAt != nil && (try service.queue.nextReadyItem()) == nil,
                "A started encrypted request must remain claimed after an ambiguous failure")
            _ = await service.processQueueAsync()
            try require(vfs.proofs == 1 && storage.uploads == 0,
                "The started encrypted request must enter proof recovery without another content PUT")
        } else {
            try require(failed?.startedAt == nil && vfs.proofs == 0 && storage.uploads == 0,
                "Pre-encryption disk failure must remain normally retryable, not proof-required")
        }
    }

    // Pre-upgrade, never-started rows may acquire their missing snapshot only in
    // the successful first-claim transaction. The observer runs before the PUT
    // and proves that both accepted fields are already durable at the network boundary.
    do {
        let name = "legacy-preupgrade-unstarted"
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vaultId = "\(name)-\(UUID().uuidString)"
        let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vaultId)
        defer { try? FileManager.default.removeItem(at: vaultDirectory) }
        let storage = UploadRecoveryWorkerStorage()
        let service = makeService(vaultId: vaultId, directory: directory, storage: storage)
        let payload = directory.appendingPathComponent("payload.bin")
        let bytes = Data("pre-upgrade first claim payload snapshot".utf8)
        try bytes.write(to: payload)
        try service.enqueuePersistent(.upload(
            fileId: "/upgrade.bin", localPath: payload.path, remotePath: "/upgrade.bin"),
            startProcessing: false)
        guard let queued = service.queue.getAllItems().first else {
            throw UploadRecoveryWorkerFailure.assertion("Missing pre-upgrade unstarted fixture")
        }
        try clearAcceptedSnapshot(service.queue, id: queued.id)
        var snapshotObserved = false
        storage.beforeUpload = {
            guard let claimed = try service.queue.allItemsPersistent().first(where: { $0.id == queued.id }) else {
                throw UploadRecoveryWorkerFailure.assertion("Claimed row missing before first PUT")
            }
            try require(claimed.startedAt != nil
                && claimed.acceptedSize == Int64(bytes.count)
                && claimed.acceptedModifiedAt != nil,
                "First-claim payload snapshot must be durable before the first PUT")
            snapshotObserved = true
        }
        _ = await service.processQueueAsync()
        try require(snapshotObserved && storage.uploads == 1 && storage.proofs == 0
            && service.queue.getCount() == 0,
            "Old unstarted upload must persist its payload snapshot, then perform exactly one PUT")
    }

    // A row already claimed by an older build has no transaction in which a new
    // snapshot could be authenticated. Even matching remote bytes cannot repair it.
    do {
        let name = "legacy-preupgrade-claimed"
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vaultId = "\(name)-\(UUID().uuidString)"
        let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vaultId)
        defer { try? FileManager.default.removeItem(at: vaultDirectory) }
        let storage = UploadRecoveryWorkerStorage()
        let service = makeService(vaultId: vaultId, directory: directory, storage: storage)
        let payload = directory.appendingPathComponent("payload.bin")
        let bytes = Data("claimed legacy row without accepted snapshot".utf8)
        try bytes.write(to: payload)
        try service.enqueuePersistent(.upload(
            fileId: "/claimed-upgrade.bin", localPath: payload.path, remotePath: "/claimed-upgrade.bin"),
            startProcessing: false)
        guard let ready = try service.queue.nextReadyItem(),
              let claimed = try service.queue.claimItem(id: ready.id) else {
            throw UploadRecoveryWorkerFailure.assertion("Missing pre-upgrade claimed fixture")
        }
        try clearAcceptedSnapshot(service.queue, id: claimed.id)
        storage.seedRemote(path: "/claimed-upgrade.bin", bytes: bytes, etag: "\"matching-but-unowned\"")
        let retry = await service.processQueueAsync()
        try require(storage.uploads == 0 && storage.proofs == 0 && retry != nil
            && service.queue.allItemsPersistent().first(where: { $0.id == claimed.id })?.startedAt != nil
            && service.queue.nextReadyItem() == nil,
            "Old claimed upload without snapshots must stay claimed, schedule proof recovery, and never PUT")
    }

    // A malformed durable receipt is not replayable, but its exact claimed upload
    // can rebuild the receipt after strong-ETag-pinned full-byte proof.
    do {
        let name = "legacy-malformed-receipt-proof"
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vaultId = "\(name)-\(UUID().uuidString)"
        let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vaultId)
        defer { try? FileManager.default.removeItem(at: vaultDirectory) }
        let storage = UploadRecoveryWorkerStorage()
        let service = makeService(vaultId: vaultId, directory: directory, storage: storage)
        let payload = directory.appendingPathComponent("payload.bin")
        let bytes = Data("malformed completion rebuilt by exact content proof".utf8)
        try bytes.write(to: payload)
        try service.enqueuePersistent(.upload(
            fileId: "/malformed.bin", localPath: payload.path, remotePath: "/malformed.bin"),
            startProcessing: false)
        guard let ready = try service.queue.nextReadyItem(),
              let claimed = try service.queue.claimItem(id: ready.id) else {
            throw UploadRecoveryWorkerFailure.assertion("Missing malformed-receipt recovery fixture")
        }
        storage.seedRemote(path: "/malformed.bin", bytes: bytes, etag: "\"proven-receipt\"")
        try corruptCompletionReceipt(service.queue, operationId: claimed.id)
        _ = await service.processQueueAsync()
        try require(storage.uploads == 0 && storage.proofs == 1
            && service.queue.getCount() == 0
            && service.queue.pendingCommitEntries().isEmpty,
            "Malformed receipt plus matching bytes must rebuild completion without another PUT")
    }

    // Without exact bytes the malformed receipt remains protected and claimed;
    // recovery must install a retry rather than repeatedly skipping all work.
    do {
        let name = "legacy-malformed-receipt-unproven"
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vaultId = "\(name)-\(UUID().uuidString)"
        let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vaultId)
        defer { try? FileManager.default.removeItem(at: vaultDirectory) }
        let storage = UploadRecoveryWorkerStorage()
        let service = makeService(vaultId: vaultId, directory: directory, storage: storage)
        let payload = directory.appendingPathComponent("payload.bin")
        let bytes = Data("malformed completion remains pending until proof".utf8)
        try bytes.write(to: payload)
        try service.enqueuePersistent(.upload(
            fileId: "/malformed-pending.bin", localPath: payload.path, remotePath: "/malformed-pending.bin"),
            startProcessing: false)
        guard let ready = try service.queue.nextReadyItem(),
              let claimed = try service.queue.claimItem(id: ready.id) else {
            throw UploadRecoveryWorkerFailure.assertion("Missing unproven malformed-receipt fixture")
        }
        storage.seedRemote(path: "/malformed-pending.bin", bytes: Data("different".utf8))
        try corruptCompletionReceipt(service.queue, operationId: claimed.id)
        let retry = await service.processQueueAsync()
        try require(storage.uploads == 0 && retry != nil
            && service.queue.allItemsPersistent().first(where: { $0.id == claimed.id })?.startedAt != nil
            && service.queue.hasCommitEntry(id: "completion:" + claimed.id)
            && service.queue.nextReadyItem() == nil,
            "Malformed receipt without proof must retain claimed state and schedule recovery")
        storage.seedRemote(path: "/malformed-pending.bin", bytes: bytes, etag: "\"proven-later\"")
        _ = await service.processQueueAsync()
        try require(storage.uploads == 0 && service.queue.getCount() == 0
            && service.queue.pendingCommitEntries().isEmpty,
            "A later exact-byte proof must replace the malformed receipt and finish recovery")
    }

    // WAL normal execution and same-process volatile replay.
    do {
        let name = "wal-same-process"
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vaultId = "\(name)-\(UUID().uuidString)"
        let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vaultId)
        defer { try? FileManager.default.removeItem(at: vaultDirectory) }
        let storage = UploadRecoveryWorkerStorage()
        let service = makeService(vaultId: vaultId, directory: directory, storage: storage)
        guard let database = service.syncDatabase else {
            throw UploadRecoveryWorkerFailure.assertion("WAL database unavailable")
        }
        let payload = directory.appendingPathComponent("payload.bin")
        try Data("wal one-put receipt recovery".utf8).write(to: payload)
        let acceptedAt = Date(timeIntervalSince1970: 1_700_000_100)
        let receipt = try SyncGenerationCommitter(syncDatabase: database, vaultId: vaultId)
            .commitGeneration(payloadURL: payload, objectId: "wal-object", parentId: nil,
                name: "wal.bin", isDirectory: false, remotePath: "/wal.bin",
                operationType: "createFile", expectedBaseETag: nil, currentETag: nil,
                localModifiedAt: acceptedAt)
        let walQueue = SyncOperationsWALQueue(
            syncDatabase: database, vaultId: vaultId, legacyQueue: service.queue)
        guard let claimed = try walQueue.claimWAL(operationId: receipt.operationId) else {
            throw UploadRecoveryWorkerFailure.assertion("Unable to seed WAL sending row")
        }
        try require(claimed.acceptedName == "wal.bin"
            && claimed.localModifiedAt == acceptedAt
            && claimed.contentSize == Int64(Data("wal one-put receipt recovery".utf8).count),
            "WAL claim must expose generation-pinned plaintext metadata")
        // Return the claimed row to committed only for this normal-worker fixture;
        // production crash recovery never performs this upload reset.
        try database.execute(sql: "UPDATE sync_operations_wal SET phase='committed' WHERE operation_id='\(receipt.operationId)';")
        service.journalFaultInjector = { point in
            if point == .completionReceiptPersisting { throw UploadRecoveryWorkerFailure.injected }
        }
        _ = await service.processWALQueueAsync()
        try require(storage.uploads == 1
            && service.hasVolatileCompletion(operationId: receipt.operationId),
            "WAL worker must preserve its result after exactly one PUT")
        service.journalFaultInjector = nil
        _ = await service.processWALQueueAsync()
        let phase = try SQLiteStatement(db: database.getHandle(),
            sql: "SELECT phase FROM sync_operations_wal WHERE operation_id='\(receipt.operationId)';")
        try require(phase.step() == SQLITE_ROW && phase.columnText(at: 0) == "succeeded"
            && storage.uploads == 1,
            "WAL volatile replay must complete exactly once without another PUT")
    }

    // WAL cold recovery with no matching remote content remains sending and does
    // not execute processWALItem. Exact content on a later pass completes it.
    do {
        let name = "wal-cold-unproven"
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vaultId = "\(name)-\(UUID().uuidString)"
        let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vaultId)
        defer { try? FileManager.default.removeItem(at: vaultDirectory) }
        let storage = UploadRecoveryWorkerStorage()
        let service = makeService(vaultId: vaultId, directory: directory, storage: storage)
        guard let database = service.syncDatabase else {
            throw UploadRecoveryWorkerFailure.assertion("WAL cold database unavailable")
        }
        let payload = directory.appendingPathComponent("payload.bin")
        let bytes = Data("wal cold strict proof".utf8)
        try bytes.write(to: payload)
        let receipt = try SyncGenerationCommitter(syncDatabase: database, vaultId: vaultId)
            .commitGeneration(payloadURL: payload, objectId: "wal-cold-object", parentId: nil,
                name: "cold.bin", isDirectory: false, remotePath: "/cold.bin",
                operationType: "createFile", expectedBaseETag: nil, currentETag: nil,
                localModifiedAt: Date(timeIntervalSince1970: 1_700_000_200))
        let walQueue = SyncOperationsWALQueue(
            syncDatabase: database, vaultId: vaultId, legacyQueue: service.queue)
        _ = try walQueue.claimWAL(operationId: receipt.operationId)
        storage.seedRemote(path: "/cold.bin", bytes: Data("not-the-accepted-bytes".utf8))
        let retry = await service.processWALQueueAsync()
        let sending = try SQLiteStatement(db: database.getHandle(),
            sql: "SELECT phase FROM sync_operations_wal WHERE operation_id='\(receipt.operationId)';")
        try require(sending.step() == SQLITE_ROW && sending.columnText(at: 0) == "sending"
            && retry != nil && storage.uploads == 0,
            "Unproven WAL upload must remain sending with zero PUTs")
        storage.seedRemote(path: "/cold.bin", bytes: bytes, etag: "\"wal-proven\"")
        _ = await service.processWALQueueAsync()
        let succeeded = try SQLiteStatement(db: database.getHandle(),
            sql: "SELECT phase FROM sync_operations_wal WHERE operation_id='\(receipt.operationId)';")
        try require(succeeded.step() == SQLITE_ROW && succeeded.columnText(at: 0) == "succeeded"
            && storage.uploads == 0,
            "WAL strict proof must finish cold recovery without any PUT")
    }

    // WAL uses the same proof-required boundary after its request begins. The
    // phase remains sending across a proof outage and no second PUT is authorized.
    do {
        let name = "wal-ambiguous-response"
        let directory = root.appendingPathComponent(name)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let vaultId = "\(name)-\(UUID().uuidString)"
        let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vaultId)
        defer { try? FileManager.default.removeItem(at: vaultDirectory) }
        let storage = UploadRecoveryWorkerStorage()
        let service = makeService(vaultId: vaultId, directory: directory, storage: storage)
        guard let database = service.syncDatabase else {
            throw UploadRecoveryWorkerFailure.assertion("WAL ambiguous database unavailable")
        }
        let payload = directory.appendingPathComponent("payload.bin")
        let bytes = Data("ambiguous WAL response requires proof".utf8)
        try bytes.write(to: payload)
        let receipt = try SyncGenerationCommitter(syncDatabase: database, vaultId: vaultId)
            .commitGeneration(payloadURL: payload, objectId: "wal-ambiguous-object", parentId: nil,
                name: "ambiguous.bin", isDirectory: false, remotePath: "/ambiguous.bin",
                operationType: "createFile", expectedBaseETag: nil, currentETag: nil,
                localModifiedAt: Date(timeIntervalSince1970: 1_700_000_300))
        storage.errorAfterCommit = URLError(.networkConnectionLost)
        storage.proofFailure = URLError(.networkConnectionLost)
        func phase() throws -> String? {
            let statement = try SQLiteStatement(db: database.getHandle(), sql: """
                SELECT phase FROM sync_operations_wal WHERE operation_id = ?;
                """)
            statement.bindText(receipt.operationId, at: 1)
            guard statement.step() == SQLITE_ROW else { return nil }
            return statement.columnText(at: 0)
        }
        let firstRetry = await service.processWALQueueAsync()
        let firstPhase = try phase()
        try require(storage.uploads == 1 && firstRetry != nil
            && firstPhase == "sending",
            "A lost WAL upload response must remain sending, never return to committed")
        let secondRetry = await service.processWALQueueAsync()
        let secondPhase = try phase()
        try require(storage.uploads == 1 && storage.proofs == 1 && secondRetry != nil
            && secondPhase == "sending",
            "WAL proof failure must retain sending and schedule another verification pass")
        storage.proofFailure = nil
        _ = await service.processWALQueueAsync()
        let finalPhase = try phase()
        try require(storage.uploads == 1 && storage.proofs == 2
            && finalPhase == "succeeded",
            "Strict proof must complete the ambiguous WAL upload with exactly one PUT")
    }

    print("✅ Upload recovery worker regressions: legacy/WAL one-PUT, cold proof and fail-closed retry passed")
}
