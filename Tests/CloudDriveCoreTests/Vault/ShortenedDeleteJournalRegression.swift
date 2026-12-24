// Isolated phase-machine test; VaultFormat tests independently verify actual
// per-member protocol conditions. No production data or storage is used here.
import Foundation
import CloudDriveContracts
import CloudDrivePersistence
@testable import CloudDriveSync

private final class ShortenedJournalStorage: StorageClient {
    var present: Set<String> = []
    func listDirectory(path: String) async throws -> [StorageResource] { [] }
    func currentResource(path: String) async throws -> StorageResource? {
        present.contains(path) ? StorageResource(path: path, displayName: (path as NSString).lastPathComponent,
            isDirectory: path.hasSuffix(".c9s"), contentLength: 4, etag: "\"exact\"") : nil
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws { throw StorageError.invalidOperation }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws { throw StorageError.invalidOperation }
    func createDirectory(path: String) async throws { throw StorageError.invalidOperation }
    func delete(path: String) async throws { present.remove(path) }
    func move(from sourcePath: String, to destinationPath: String) async throws { throw StorageError.invalidOperation }
    func exists(path: String) async throws -> Bool { present.contains(path) }
}

private final class ShortenedJournalVault: SyncVaultAccess {
    let vaultId: String?
    let isEncrypted = true
    let storage: ShortenedJournalStorage
    let proof: ShortenedDeletionProof
    var contentAttempts = 0
    var sidecarAttempts = 0
    var cleanupCalls = 0
    var failBeforeContent = false
    var failAfterContent = false
    var failBeforeSidecar = false
    var failAfterSidecar = false
    init(vaultId: String, backend: ShortenedJournalStorage) {
        self.vaultId = vaultId; storage = backend
        proof = ShortenedDeletionProof(contentsPath: "/fixture/name.c9s/contents.c9r", contentETag: "\"exact\"", contentSize: 4,
            wrapperPath: "/fixture/name.c9s", namePath: "/fixture/name.c9s/name.c9s", nameETag: "\"exact\"", nameBytes: Data("name".utf8), stagePath: "/fixture-stage/exact")
        backend.present = [proof.wrapperPath, proof.contentsPath, proof.namePath]
    }
    func prepareShortenedDeletionProof(contentsPath: String, expectedETag: String) async throws -> ShortenedDeletionProof {
        guard contentsPath == proof.contentsPath, expectedETag == proof.contentETag else { throw StorageError.invalidOperation }
        return proof
    }
    func shortenedDeletionStagePath(contentsPath: String, expectedETag: String?) throws -> String? {
        guard contentsPath == proof.contentsPath, expectedETag == proof.contentETag else { throw StorageError.invalidOperation }
        return proof.stagePath
    }
    func deleteShortenedContents(proof accepted: ShortenedDeletionProof) async throws {
        guard accepted == proof else { throw StorageError.invalidOperation }
        contentAttempts += 1
        if failBeforeContent { failBeforeContent = false; throw URLError(.networkConnectionLost) }
        storage.present.remove(proof.contentsPath)
        if failAfterContent { failAfterContent = false; throw URLError(.networkConnectionLost) }
    }
    func cleanupShortenedDeletion(proof accepted: ShortenedDeletionProof, allowSidecarDelete: Bool) async throws {
        guard accepted == proof, !storage.present.contains(proof.contentsPath) else { throw StorageError.invalidOperation }
        cleanupCalls += 1
        if storage.present.contains(proof.namePath) {
            guard allowSidecarDelete else { throw StorageError.indeterminateMutation("Persisted sidecar still present") }
            sidecarAttempts += 1
            if failBeforeSidecar { failBeforeSidecar = false; throw URLError(.networkConnectionLost) }
            storage.present.remove(proof.namePath)
            if failAfterSidecar { failAfterSidecar = false; throw URLError(.networkConnectionLost) }
        }
        storage.present.remove(proof.wrapperPath); storage.present.remove(proof.stagePath)
    }
    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem { throw StorageError.invalidOperation }
    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws { throw StorageError.invalidOperation }
    func deleteFromLocalDatabaseOnly(itemId: String) {}
    func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws { throw StorageError.invalidOperation }
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem { throw StorageError.invalidOperation }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws {}
}

func runShortenedDeleteJournalRegression() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("shortened-proof-journal-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    for scenario in ["content-lost", "content-still-present", "sidecar-lost", "sidecar-still-present"] {
        let vaultId = "shortened-proof-" + UUID().uuidString
        let folder = root.appendingPathComponent(scenario)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let backend = ShortenedJournalStorage()
        let owner = ShortenedJournalVault(vaultId: vaultId, backend: backend)
        owner.failAfterContent = scenario == "content-lost"
        owner.failBeforeContent = scenario == "content-still-present"
        owner.failAfterSidecar = scenario == "sidecar-lost"
        owner.failBeforeSidecar = scenario == "sidecar-still-present"
        func service() -> SyncService {
            let s = SyncService(vaultId: vaultId, metadataStore: SyncMetadataStore(metadataURL: folder.appendingPathComponent("metadata.db"), vaultId: vaultId),
                queue: OfflineSyncQueue(queueURL: folder.appendingPathComponent("queue.db")), automaticallyProcessesQueue: false, notifiesFileProvider: false)
            s.configure(storageClient: backend, vfs: owner); return s
        }
        let s = service()
        let objectId = "file-short-fixture"
        let metadata = FileMetadata(fileId: objectId, name: "long", parentId: "ROOT", isDirectory: false, syncStatus: .pendingDelete,
            remotePath: owner.proof.contentsPath, size: 4, etag: owner.proof.contentETag)
        try s.metadataStore.updateMetadataPersistent(metadata)
        try s.enqueuePersistent(.deleteItem(fileId: objectId, remotePath: owner.proof.contentsPath, isDirectory: false, directoryId: nil, vaultId: vaultId),
            startProcessing: false, expectedETag: owner.proof.contentETag)
        _ = await s.processQueueAsync()
        guard owner.contentAttempts == 1, s.queue.getCount() == 1 else { throw StorageError.invalidOperation }
        let reopened = service()
        let reset = try SQLiteStatement(db: reopened.queue.conn.getHandle(), sql: "UPDATE sync_queue SET next_attempt_at=NULL WHERE file_id=?;")
        reset.bindText(objectId, at: 1); guard reset.step() == SQLiteStatement.doneCode else { throw StorageError.invalidOperation }
        _ = await reopened.processQueueAsync()
        let succeeds = scenario == "content-lost" || scenario == "sidecar-lost"
        guard owner.contentAttempts == 1, owner.sidecarAttempts <= 1,
              (succeeds ? reopened.queue.getCount() == 0 && backend.present.isEmpty : reopened.queue.getCount() == 1) else {
            print("SHORTENED JOURNAL FAIL \(scenario) content=\(owner.contentAttempts) sidecar=\(owner.sidecarAttempts) remaining=\(reopened.queue.getCount())")
            throw StorageError.invalidOperation
        }
        if scenario == "content-still-present" { guard backend.present.contains(owner.proof.contentsPath), owner.sidecarAttempts == 0 else { throw StorageError.invalidOperation } }
        if scenario == "sidecar-still-present" { guard backend.present.contains(owner.proof.namePath) else { throw StorageError.invalidOperation } }
        print("SHORTENED JOURNAL PASS \(scenario)")
    }
}
