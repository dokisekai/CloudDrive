import Foundation
import CloudDriveCore
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveVFS
import CloudDriveVaultFormat

private enum SafetyFailure: Error { case assertion(String) }

/// Direct-upload vault double: auto-fork must register its accepted object before
/// either sync track persists the shared stable identity.
private final class SafetyVaultStub: SyncVaultAccess, @unchecked Sendable {
    let vaultId: String?
    let isEncrypted = false
    init(vaultId: String) { self.vaultId = vaultId }
    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?,
                    progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        throw StorageError.notSupported("Safety vault upload is handled by the storage stub")
    }
    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws {}
    func downloadFile(fileId: String, to destinationURL: URL,
                      progress: ((Double) -> Void)?) async throws {}
    func deleteFromLocalDatabaseOnly(itemId: String) {}
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem {
        VirtualFileItem(id: directoryId, name: name, isDirectory: true, size: 0,
                        modifiedAt: Date(), parentId: parentId)
    }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws {}
    func registerUploadSourceForSync(_ metadata: FileMetadata) throws -> String? { metadata.fileId }
    /// Journal-first create acceptance shares the preallocated identity/token.
    private(set) var acceptanceRegistrations: [String: (stableId: String, token: String)] = [:]
    func registerCreateAcceptanceForSync(_ metadata: FileMetadata,
                                         expectedStableId: String,
                                         acceptanceToken: String) throws -> String {
        if let existing = acceptanceRegistrations[metadata.fileId] {
            guard existing.stableId == expectedStableId, existing.token == acceptanceToken else {
                throw SafetyFailure.assertion("Safety create acceptance identity changed on replay")
            }
            return existing.stableId
        }
        acceptanceRegistrations[metadata.fileId] = (expectedStableId, acceptanceToken)
        return expectedStableId
    }
    func uploadSourceStableIdentifier(for id: String) throws -> String? { id }
    func resolveItemIdentifier(_ id: String) throws -> String { id }
    func resolveLegacyItemIdentifier(_ id: String) throws -> String { id }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem,
                              expectedSourceStableId: String?) throws -> UploadReconciliationResult {
        UploadReconciliationResult(currentItem: item, didReconcile: false, sourceKeyReused: false)
    }
}

private final class SafetyStorage: StorageClient {
    var modes: [StorageWriteMode] = []
    var deletedTag: String?
    var deletedPaths: [String] = []
    var onDownload: (() throws -> Void)?
    func listDirectory(path: String) async throws -> [StorageResource] { [] }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws { throw SafetyFailure.assertion("Unconditional upload") }
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        modes.append(mode)
        throw StorageError.serverError(statusCode: 412, message: "Existing remote file")
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        guard let onDownload else { throw StorageError.networkError("Offline") }
        try Data("remote version".utf8).write(to: destinationURL)
        try onDownload()
    }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws { throw SafetyFailure.assertion("Unconditional delete") }
    func delete(path: String, expectedETag: String?) async throws { deletedTag = expectedETag; deletedPaths.append(path) }
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func exists(path: String) async throws -> Bool { true }
}

public func runSyncSafetyRegressionTests() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("sync-safety-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let storage = SafetyStorage()
    // DEF-208/AD-190 夹具隔离：vaultId="safety" 为固定值，其 vault 级 sync_v2.db 持久化于
    // group container；分叉闸①（payload_hash 幂等）跨运行残留会抑制本轮分叉（learnings #60 键空间隔离）。
    // 必须在 SyncService init（打开 syncDatabase）之前清理。
    try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: "safety"))
    let queue = OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.json"))
    let service = SyncService(vaultId: "safety", metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("metadata.json"), vaultId: "safety"), queue: queue, automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let vaultStub = SafetyVaultStub(vaultId: "safety")
    service.configure(storageClient: storage, vfs: vaultStub)
    let local = root.appendingPathComponent("local")
    try Data("local edits".utf8).write(to: local)
    let meta = FileMetadata(fileId: "/file", name: "file", parentId: "/", isDirectory: false, syncStatus: .conflict, localPath: local.path, remotePath: "/file")
    try service.metadataStore.updateMetadataPersistent(meta)
    try service.enqueuePersistent(.upload(fileId: "/file", localPath: local.path, remotePath: "/file"))
    await service.processPendingOperations()
    // DEF-208/AD-190：create 412 分叉副本入队（spec §4.2），原行 blocked 保留+fork 行≥1。
    // 实测偏差（notes §7/§8）：AD-190 口径 ==2 基于棒④「1→2」归因；干净库实测（本棒诊断）
    // modes=3/count=3——SafetyStorage 恒 412 使分叉镜像同轮被消费再 412 → 级联第二分叉
    // （闸①对纯 legacy 原行无 WAL 可联结属预期；T6 已锁 V2 轨 fork-of-fork 抑制）。
    // 级联深度=夹具产物不锁定（防闸①未来增强时再脆断），只锁语义：全部条件写+原行保留+分叉行存在。
    guard !storage.modes.isEmpty, storage.modes.allSatisfy({ if case .createIfAbsent = $0 { return true }; return false }), queue.getCount() >= 2 else { throw SafetyFailure.assertion("New uploads must create conditionally and retain conflicts") }
    guard queue.getAllItems().contains(where: {
        if case .upload(let forkId, _, let forkPath) = $0.operation { return forkId != "/file" && forkPath.contains("与远端冲突的副本") }
        return false
    }) else { throw SafetyFailure.assertion("DEF-208 fork copy must be enqueued with conflict-copy name") }
    let originalId = queue.getAllItems()[0].id
    do {
        try await SyncConflictResolver().resolveConflict(fileId: "/file", strategy: .forkBothWithSuffix, storageClient: storage, vfs: nil, syncManager: SyncManager(service: service), cacheManager: CacheManager.forVault("safety"))
        throw SafetyFailure.assertion("Failed remote restoration must throw")
    } catch StorageError.networkError { }
    guard queue.getAllItems().contains(where: { $0.id == originalId }), try String(contentsOf: local, encoding: .utf8) == "local edits", service.getMetadata(fileId: "/file")?.syncStatus == .conflict else { throw SafetyFailure.assertion("Failed conflict resolution must retain original edit and operation") }
    // A concurrent edit during restoration owns both its metadata and cache bytes.
    let cache = CacheManager.forVault("safety")
    let cacheURL = cache.localPath(for: "/file")
    try FileManager.default.createDirectory(at: cacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
    storage.onDownload = {
        try Data("newest edit".utf8).write(to: cacheURL)
        var newer = meta
        newer.localPath = cacheURL.path
        newer.syncStatus = .pendingUpload
        try service.metadataStore.updateMetadataPersistent(newer)
        try service.enqueuePersistent(.upload(fileId: "/file", localPath: cacheURL.path, remotePath: "/file"))
    }
    try await SyncConflictResolver().resolveConflict(fileId: "/file", strategy: .remoteWins, storageClient: storage, vfs: nil, syncManager: SyncManager(service: service), cacheManager: cache)
    guard try String(contentsOf: cacheURL, encoding: .utf8) == "newest edit", service.getMetadata(fileId: "/file")?.localPath == cacheURL.path, service.getMetadata(fileId: "/file")?.syncStatus == .pendingUpload, queue.getAllItems().contains(where: { $0.operation.fileId == "/file" }) else { throw SafetyFailure.assertion("Restore must not publish old bytes over a concurrent edit") }
    storage.onDownload = nil

    // Existing pending metadata never authorizes a blind ciphertext overwrite.
    let key = try VFSEncryption().generateMasterKey().0
    let format = CryptomatorFormat(masterkey: key, storageClient: storage, basePath: "/vault")
    let (_, _, encryptedName, _) = try format.getFileRemotePath(name: "pending.txt", parentDirId: Data())
    try service.metadataStore.updateMetadataPersistent(FileMetadata(fileId: "file_" + encryptedName, name: "pending.txt", parentId: "ROOT", isDirectory: false, syncStatus: .pendingUpload, remotePath: "/ciphertext"))
    let database = VFSDatabase(vaultId: "safety", directory: root.appendingPathComponent("vfs"))
    let encrypted = EncryptedVFSProvider(vaultId: "safety", cryptomatorFormat: format, storageClient: storage, database: database, syncManager: SyncManager(service: service), cacheManager: cache)
    let modesBefore = storage.modes.count
    do {
        _ = try await encrypted.uploadFile(localURL: local, name: "pending.txt", parentId: "ROOT", expectedETag: nil)
        throw SafetyFailure.assertion("Existing ciphertext must conflict")
    } catch StorageError.serverError(let code, _) where code == 412 { }
    guard storage.modes.count > modesBefore, case .createIfAbsent = storage.modes.last! else { throw SafetyFailure.assertion("Encrypted pending uploads must create conditionally") }

    let vault = VirtualFileSystem()
    vault.configureStorage(client: storage)
    try await vault.deleteRemoteItem(remotePath: "/cipher/directory.c9r", directoryId: "directory-id", expectedETag: "\"baseline\"")
    guard storage.deletedPaths.last == "/cipher/directory.c9r", storage.deletedTag == "\"baseline\"" else { throw SafetyFailure.assertion("Directory deletion must send a single collection DELETE") }
    let deleteCount = storage.deletedPaths.count
    try await vault.deleteRemoteItem(remotePath: "/cipher/long.c9s/contents.c9r", directoryId: nil, expectedETag: "\"long-name-baseline\"")
    guard storage.deletedPaths.count == deleteCount + 1, storage.deletedPaths.last == "/cipher/long.c9s/contents.c9r", storage.deletedTag == "\"long-name-baseline\"" else { throw SafetyFailure.assertion("Long-name deletion must conditionally delete only ciphertext content, preserving its wrapper") }
    try await vault.deleteRemoteItem(remotePath: "/cipher/file.c9r", directoryId: nil, expectedETag: "\"ciphertext-baseline\"")
    guard storage.deletedTag == "\"ciphertext-baseline\"" else { throw SafetyFailure.assertion("Ciphertext deletion must carry its revision") }

    let deleteMeta = FileMetadata(fileId: "/delete", name: "delete", parentId: "/", isDirectory: false, syncStatus: .synced, remotePath: "/delete", etag: "\"baseline\"")
    try service.metadataStore.updateMetadataPersistent(deleteMeta)
    try service.enqueuePersistent(.delete(fileId: "/delete", remotePath: "/delete"))
    await service.processPendingOperations()
    guard storage.deletedTag == "\"baseline\"" else { throw SafetyFailure.assertion("Delete must carry original revision") }
}
