//
//  EncryptedVFSDeleteTombstoneRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-043「删除路径墓碑桥」回归（B0-F05/B0-F06）。
//    T-D1  对账删除（listDirectoryFromRemoteAsync deletedIds）→ sync_tombstones (object_id, remote_confirmed=1)
//    T-D2  delete(itemId) 目录仅入队且墓碑未确认；worker 逐项 DELETE 后父入口最后并清快照
//    T-D3  delete localOnly 文件 → 远端未调 deleteItem，墓碑 remote_confirmed=0（防本地复活标记）
//    T-D4  桥幂等：直调 recordTombstone 两次 → 1 行（SELECT 1 ... LIMIT 1 守卫，不增殖）
//    T-D5  protectsLocalChanges 保护的目录（子孙 pendingUpload）→ 不删不建墓碑，syncStatus 置 conflict
//    T-D6  legacy worker 按 parent_id 快照 deepest-first 清理，失败重试/404/取消上传/兄弟项/最终清库
//    T-D7  子孙 412 保留队列与快照，父入口不发 DELETE（不得覆盖其他客户端新版本）
//
//  范式照 VFSMutationRevisionRegression（vault-scoped SyncService + mock StorageClient + 真 CryptomatorFormat）；
//  sync_v2.db 落盘 CloudDrivePaths.vaultDirectory(for:)→UUID vaultId 隔离+defer 清理（learnings #60）；
//  断言=持 SyncService 引用→service.syncDatabase（public）→SQLiteStatement 直查 sync_tombstones
// （照 DeleteTombstoneWALRegression scalarText/scalarInt64 助手）。
//

import Foundation
import SQLite3
@testable import CloudDriveCore
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
@testable import CloudDriveSync
import CloudDriveVFS
import CloudDriveCache

private struct EncryptedVFSDeleteTombstoneFailure: Error, CustomStringConvertible {
    let description: String
}

// MARK: - scalar 助手（与 DeleteTombstoneWALRegression 同范式，fileprivate 供本套件复用）

private func scalarInt64(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return 0 }
    return stmt.columnInt64(at: 0)
}
private func scalarText(_ handle: OpaquePointer, _ sql: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return "" }
    return stmt.columnText(at: 0)
}

// MARK: - mock StorageClient + NetworkMonitor

private final class DeleteTombstoneNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

/// mock StorageClient：listDirectory 返 []（对账删除触发 deletedIds=previousItems）；
/// delete 双重载均 success（no-op）供 delete() 远端删成功路径；requiresETagForUpdate=true（WebDAV 生产形态）。
/// DEF-066 接力②增配记录面（deletedPaths/deletedTags），两 delete 重载同步 append——additive，不改既有 no-op 成功语义。
private final class DeleteTombstoneStorage: StorageClient, @unchecked Sendable {
    let requiresETagForUpdate = true
    // Emulate the upstream single-writer contract without granting a mock
    // blanket permission: basic DELETE of an existing versioned object must
    // follow an exact observation of that same current strong revision.
    var permitsBasicVersionedDelete = true
    var resourceReads: [(path: String, revision: String?, exists: Bool)] = []
    var basicDeleteRevisions: [String: String] = [:]
    var basicDeleteAbsentProofs: Set<String> = []
    var listedResources: [StorageResource] = []
    var listingsByPath: [String: [StorageResource]] = [:]
    var deletedPaths: [String] = []
    var deletedTags: [String?] = []
    var attemptedPaths: [String] = []
    var attemptedTags: [String?] = []
    var listRequestPaths: [String] = []
    var transientFailurePaths: Set<String> = []
    var lostDeleteResponsePaths: Set<String> = []
    var notFoundPaths: Set<String> = []
    var currentETags: [String: String] = [:]
    var exactReadAbsentPaths: Set<String> = []
    var fileBytes:[String:Data] = [:]
    var directoryPaths: Set<String> = []
    var createdPaths: [String] = []
    var movedSources: [String] = []
    var movedTargets: [String] = []
    var movedTags: [String?] = []

    func listDirectory(path: String) async throws -> [StorageResource] {
        listRequestPaths.append(path)
        if notFoundPaths.contains(path) { throw StorageError.notFound }
        if let explicit = listingsByPath[path] { return explicit }
        if !listedResources.isEmpty { return listedResources }
        return currentETags.compactMap { resourcePath, etag in
            guard !notFoundPaths.contains(resourcePath),
                  (resourcePath as NSString).deletingLastPathComponent == path else { return nil }
            return StorageResource(path: resourcePath,
                                   displayName: (resourcePath as NSString).lastPathComponent,
                                   isDirectory: directoryPaths.contains(resourcePath), contentLength: Int64(fileBytes[resourcePath]?.count ?? 1), etag: etag)
        }.sorted { $0.path < $1.path }
    }
    func currentResource(path: String) async throws -> StorageResource? {
        if exactReadAbsentPaths.contains(path) { return nil }
        // Keep the contract's parent-listing fallback, including errors,
        // ambiguous results and caller-provided synthetic directory listings.
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let matches = try await listDirectory(path: parent.isEmpty ? "/" : parent).filter { $0.displayName == name }
        guard matches.count <= 1 else { throw StorageError.serverError(statusCode: 502, message: "Ambiguous revision snapshot") }
        let row = matches.first
        resourceReads.append((path, row?.etag, row != nil))
        if row == nil, basicDeleteRevisions[path] != nil { basicDeleteAbsentProofs.insert(path) }
        return row
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        // Only explicitly seeded structural name metadata is readable; ordinary
        // file payloads must never be downloaded during conflict recovery.
        if path.hasSuffix("/name.c9s"), let data = fileBytes[path], !notFoundPaths.contains(path) {
            try data.write(to: destinationURL); progress(1); return
        }
        throw EncryptedVFSDeleteTombstoneFailure(description: "Unexpected download in delete/tombstone test")
    }
    func downloadFile(path:String,to destinationURL:URL,expectedETag:String?,maximumBytes:Int64,
        progress:@escaping(Double)->Void) async throws -> String? {
        guard let bytes=fileBytes[path],Int64(bytes.count)<=maximumBytes,
              let tag=currentETags[path],ContentRevision.sameStrongETag(tag,expectedETag),!notFoundPaths.contains(path) else {
            throw StorageError.serverError(statusCode:412,message:"Fixture pinned read unavailable")
        }
        try bytes.write(to:destinationURL,options:.withoutOverwriting);progress(1);return tag
    }
    func removeEmptyDirectory(path:String,stagingPath:String) async throws {
        guard directoryPaths.contains(path),!notFoundPaths.contains(path),
              !currentETags.keys.contains(where:{$0.hasPrefix(path+"/") && !notFoundPaths.contains($0)}),
              currentETags[stagingPath]==nil else {throw StorageError.indeterminateMutation("Fixture empty directory proof failed")}
        attemptedPaths.append(path);attemptedTags.append(nil)
        directoryPaths.remove(path);currentETags.removeValue(forKey:path);notFoundPaths.insert(path)
        deletedPaths.append(path);deletedTags.append(nil)
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        throw EncryptedVFSDeleteTombstoneFailure(description: "Unexpected upload in delete/tombstone test")
    }
    func createDirectory(path: String) async throws { createdPaths.append(path) }
    private func performDelete(path: String, expectedETag: String?) throws {
        attemptedPaths.append(path)
        attemptedTags.append(expectedETag)
        if transientFailurePaths.remove(path) != nil {
            throw StorageError.networkError("Injected directory descendant failure")
        }
        if let current = currentETags[path] {
            if expectedETag == nil {
                guard permitsBasicVersionedDelete, let observed = resourceReads.last(where: { $0.path == path }),
                      observed.exists, ContentRevision.sameStrongETag(observed.revision, current) else {
                    throw StorageError.serverError(statusCode: 412, message: "Basic DELETE lacks exact current version proof")
                }
                basicDeleteRevisions[path] = current
            } else {
                guard current == expectedETag else {
                    throw StorageError.serverError(statusCode: 412, message: "Injected newer remote revision")
                }
            }
        } else if notFoundPaths.contains(path) {
            throw StorageError.notFound
        }
        if directoryPaths.contains(path) {
            let hasChildren = currentETags.keys.contains { candidate in
                candidate != path && !notFoundPaths.contains(candidate) &&
                    (candidate as NSString).deletingLastPathComponent == path
            }
            guard !hasChildren else {
                throw StorageError.serverError(statusCode: 409, message: "Recursive collection DELETE is forbidden in this fixture")
            }
            directoryPaths.remove(path)
        }
        currentETags.removeValue(forKey: path)
        notFoundPaths.insert(path)
        deletedPaths.append(path)
        deletedTags.append(expectedETag)
        if lostDeleteResponsePaths.remove(path) != nil {throw StorageError.indeterminateMutation("Injected lost DELETE response after commit")}
    }
    func delete(path: String) async throws { try performDelete(path: path, expectedETag: nil) }
    func delete(path: String, expectedETag: String?) async throws { try performDelete(path: path, expectedETag: expectedETag) }
    private func performMove(from sourcePath: String, to destinationPath: String, expectedETag: String?) throws {
        movedSources.append(sourcePath)
        movedTargets.append(destinationPath)
        movedTags.append(expectedETag)
        if let current = currentETags[sourcePath] {
            guard current == expectedETag else {
                throw StorageError.serverError(statusCode: 412, message: "Injected move revision conflict")
            }
            currentETags.removeValue(forKey: sourcePath)
            notFoundPaths.insert(sourcePath)
            currentETags[destinationPath] = current
            notFoundPaths.remove(destinationPath)
        } else if notFoundPaths.contains(sourcePath) {
            throw StorageError.notFound
        }
    }
    func move(from sourcePath: String, to destinationPath: String) async throws {
        try performMove(from: sourcePath, to: destinationPath, expectedETag: nil)
    }
    func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {
        try performMove(from: sourcePath, to: destinationPath, expectedETag: expectedETag)
    }
    func copy(from sourcePath: String, to destinationPath: String) async throws {}
    func exists(path: String) async throws -> Bool {
        currentETags[path] != nil && !notFoundPaths.contains(path)
    }
}

// MARK: - 夹具搭建助手（vault-scoped SyncService + EncryptedVFSProvider 真 CryptomatorFormat）

/// 构造 vault-scoped SyncService + SyncManager + VFSDatabase + CacheManager + EncryptedVFSProvider 全套夹具。
/// sync_v2.db 落盘 CloudDrivePaths.vaultDirectory(for: vaultId)（SyncService init 自动开库+ensure schema）。
private struct EncryptedVFSDeleteFixture {
    let vault: String
    let service: SyncService
    let sync: SyncManager
    let database: VFSDatabase
    let cache: CacheManager
    let storage: DeleteTombstoneStorage
    let provider: EncryptedVFSProvider
}

/// The production VFS mount automatically configures its scoped manager. A
/// fixture already owns an isolated non-auto worker; looking it up through
/// the global registry would create a second, autonomous service over the
/// same synthetic vault DB. Keep the real VFS/provider admission but inject
/// the exact fixture manager and cache, with no duplicate background worker.
private final class DeleteTombstoneFixtureVFS:VirtualFileSystem {
    private let fixtureSync:SyncManager
    private let fixtureCache:CacheManager
    override var syncManager:SyncManager {fixtureSync}
    override var cacheManager:CacheManager {fixtureCache}
    init(fixture:EncryptedVFSDeleteFixture) {
        fixtureSync=fixture.sync
        fixtureCache=fixture.cache
        super.init(vaultId:fixture.vault)
    }
}

private func makeFixture(vault: String, tmpRoot: URL) throws -> EncryptedVFSDeleteFixture {
    let database = VFSDatabase(vaultId: vault, directory: tmpRoot.appendingPathComponent("vfs"))
    try database.initialize(vaultId: vault, basePath: "/dav")
    let service = SyncService(vaultId: vault,
        metadataStore: SyncMetadataStore(metadataURL: tmpRoot.appendingPathComponent("sync.json"), vaultId: vault),
        queue: OfflineSyncQueue(queueURL: tmpRoot.appendingPathComponent("queue.json")),
        networkMonitor: DeleteTombstoneNetwork(), automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let sync = SyncManager(service: service)
    let cache = CacheManager(service: CacheService(storage: CacheDiskStorage(cacheDirectory: tmpRoot.appendingPathComponent("files")),
        metadataStore: CacheMetadataStore(metadataURL: tmpRoot.appendingPathComponent("cache.json")),
        notifier: CacheNotificationService(vaultId: vault), syncManager: sync, maximumCacheSize: 1024 * 1024))
    let storage = DeleteTombstoneStorage()
    let key = try VFSEncryption().generateMasterKey().0
    let format = CryptomatorFormat(masterkey: key, storageClient: storage, basePath: "/dav")
    let provider = EncryptedVFSProvider(vaultId: vault, cryptomatorFormat: format, storageClient: storage,
                                        database: database, syncManager: sync, cacheManager: cache,
                                        operationManager: FileOperationTracker())
    return EncryptedVFSDeleteFixture(vault: vault, service: service, sync: sync, database: database,
                                     cache: cache, storage: storage, provider: provider)
}

@discardableResult
private func seedContentDirectory(_ fx: EncryptedVFSDeleteFixture, directoryId: String,
                                  tag: String) throws -> String {
    let format = fx.provider.cryptomatorFormat
    let path = try format.getDirPath(dirId: format.dirIdData(from: directoryId))
    fx.storage.directoryPaths.insert(path)
    fx.storage.currentETags[path] = "\"\(tag)-collection\""
    fx.storage.currentETags[path + "/dirid.c9r"] = "\"\(tag)-dirid\""
    fx.storage.notFoundPaths.remove(path)
    fx.storage.notFoundPaths.remove(path + "/dirid.c9r")
    return path
}

/// Register the parent entry collection itself (`<enc>.c9r/`) as an existing
/// remote collection with a strong revision.
///
/// A real entry also holds a `dir.c9r` sidecar; that member-level two-phase
/// unlink is pinned end-to-end by `DirectoryDeleteRegression` and by
/// `VaultDirectoryStructureRegression` T-5 against a real filesystem. These
/// mock cases pin sync-layer ordering (descendants → content directory → entry)
/// and only require the entry collection to exist remotely.
private func seedEntryCollectionShell(_ fx: EncryptedVFSDeleteFixture, path: String, tag: String) {
    fx.storage.directoryPaths.insert(path)
    fx.storage.currentETags[path] = "\"\(tag)\""
    fx.storage.notFoundPaths.remove(path)
}

/// DEF-043 删除路径墓碑桥回归入口（由 main.swift 两处注册块调用）。
/// A settled ordinary file follows the compatibility Provider path (no
/// managed slot, no pending upload). Its actual verified stable owner must be
/// captured in both queue tracks and the append-only authority.
public func runSettledDeleteOwnerRegression() async throws {
    for mode in ["normal","lost-response","reused-key","wal-failure"] {
    let vault="settled-delete-owner-\(UUID().uuidString)"
    let root=FileManager.default.temporaryDirectory.appendingPathComponent(vault)
    defer {try? FileManager.default.removeItem(at:root);try? FileManager.default.removeItem(at:CloudDrivePaths.vaultDirectory(for:vault))}
    let fx=try makeFixture(vault:vault,tmpRoot:root)
    let object="file_settled",name="settled.bin"
    let format=fx.provider.cryptomatorFormat
    let path=try format.getFileRemotePath(name:name,parentDirId:format.dirIdData(from:"ROOT")).remotePath
    let tag="\"settled-revision\""
    try fx.database.insertFile(id:object,name:name,parentId:"ROOT",size:1,encryptedName:"settled",remotePath:path)
    let previous=try fx.database.stableItemIdentifier(for:object)
    try fx.database.deleteFile(id:object)
    try fx.database.insertFile(id:object,name:name,parentId:"ROOT",size:1,encryptedName:"settled",remotePath:path)
    let stable=try fx.database.stableItemIdentifier(for:object)
    guard stable != previous, stable != object else {throw EncryptedVFSDeleteTombstoneFailure(description:"Fixture must have distinct stable owner and path key")}
    try fx.sync.updateMetadataPersistent(FileMetadata(fileId:object,name:name,parentId:"ROOT",isDirectory:false,syncStatus:.synced,remotePath:path,etag:tag))
    try fx.service.recordEnumeratedItems([VirtualFileItem(id:object,name:name,isDirectory:false,size:1,modifiedAt:Date(),parentId:"ROOT",remotePath:path,etag:tag)])
    fx.storage.currentETags[path]=tag;fx.storage.fileBytes[path]=Data([1])
    let access=DeleteTombstoneFixtureVFS(fixture:fx);access.database=fx.database;access.cryptomatorFormat=format;access.isEncryptedVault=true
    access.configureStorage(client:fx.storage);access.activeProvider=fx.provider;fx.service.configure(storageClient:fx.storage,vfs:access)
    if mode=="wal-failure" {
        guard let db=fx.service.syncDatabase else {throw EncryptedVFSDeleteTombstoneFailure(description:"Fixture WAL unavailable")}
        try db.execute(sql:"CREATE TRIGGER test_reject_delete BEFORE INSERT ON sync_operations_wal WHEN NEW.operation_type='delete' BEGIN SELECT RAISE(ABORT,'Injected WAL write failure'); END;")
        var refused=false
        do {try await fx.provider.delete(itemId:object)} catch {refused=true}
        guard refused,try fx.database.getFile(id:object) != nil,
              try fx.database.stableItemIdentifier(for:object)==stable,try !fx.database.isRetiredItemIdentifier(stable),
              try fx.sync.getMetadataPersistent(fileId:object)?.syncStatus == .synced,
              try fx.service.queue.allItemsPersistent().isEmpty,fx.storage.attemptedPaths.isEmpty,
              try scalarInt64(db.getHandle(),"SELECT COUNT(*) FROM sync_namespace_acceptances WHERE operation_type='delete';")==0,
              try scalarInt64(db.getHandle(),"SELECT COUNT(*) FROM sync_tombstones;")==0 else {
            throw EncryptedVFSDeleteTombstoneFailure(description:"WAL failure must roll back acceptance without retiring file or writing remotely")
        }
        print("SETTLED DELETE OWNER PASS injected WAL failure rolled back, local owner and remote bytes retained")
        continue
    }
    try await fx.provider.delete(itemId:object)
    guard let item=try fx.service.queue.allItemsPersistent().first,let twin=try fx.service.legacyDeleteWALTwin(for:item),let db=fx.service.syncDatabase else {throw EncryptedVFSDeleteTombstoneFailure(description:"Settled delete missing exact linked WAL")}
    let h=try db.getHandle()
    guard item.sourceStableId==stable,try scalarText(h,"SELECT source_stable_id FROM sync_operations_wal WHERE operation_id='\(twin.operationId)';")==stable,
        try scalarText(h,"SELECT source_stable_id FROM sync_namespace_acceptances WHERE operation_id='\(twin.operationId)';")==stable else {
        throw EncryptedVFSDeleteTombstoneFailure(description:"Settled delete lost verified source identity: legacy=\(String(describing:item.sourceStableId)), expected=\(stable)")
    }
    guard try fx.database.isRetiredItemIdentifier(stable),fx.storage.attemptedPaths.isEmpty else {throw EncryptedVFSDeleteTombstoneFailure(description:"Settled delete admission not local-only")}
    for wrong in [Optional(previous),nil] {
        let mismatched=SyncQueueItem(id:item.id,operation:item.operation,expectedETag:tag,vaultId:vault,sourceStableId:wrong)
        var refused=false
        do {_=try await fx.service.processQueueItem(mismatched)} catch {refused=true}
        guard refused,fx.storage.attemptedPaths.isEmpty else {throw EncryptedVFSDeleteTombstoneFailure(description:"Mismatched or nil historical receipt must not dispatch linked known owner")}
    }
    if mode=="reused-key" {
        try fx.database.insertFile(id:object,name:name,parentId:"ROOT",size:1,encryptedName:"settled",remotePath:path)
        let winner=try fx.database.stableItemIdentifier(for:object)
        guard winner != stable else {throw EncryptedVFSDeleteTombstoneFailure(description:"Reused key has wrong identity")}
        var refused=false
        do {_=try await fx.service.processQueueItem(item)} catch {refused=true}
        guard refused,fx.storage.attemptedPaths.isEmpty,try fx.database.stableItemIdentifier(for:object)==winner,
              try fx.service.queue.allItemsPersistent().first?.id==item.id else {throw EncryptedVFSDeleteTombstoneFailure(description:"Old delete damaged independently reused key")}
        print("SETTLED DELETE OWNER PASS reused key retained, no transport")
        continue
    }
    let result:SyncService.QueueResult
    var completionItem=item
    if mode=="lost-response" {
        guard try fx.service.legacyTimelineCanClaim(item),let claimed=try fx.service.queue.claimItem(id:item.id,expected:item),claimed.startedAt != nil else {throw EncryptedVFSDeleteTombstoneFailure(description:"Expected real claimed legacy delete")}
        try fx.service.markLegacyTimelineAttempted(claimed)
        fx.storage.lostDeleteResponsePaths.insert(path)
        var lost=false
        do {_=try await fx.service.processQueueItem(claimed)} catch StorageError.indeterminateMutation {lost=true}
        guard lost,fx.storage.deletedPaths==[path] else {throw EncryptedVFSDeleteTombstoneFailure(description:"Expected real physical commit and lost reply")}
        try fx.service.queue.recordFailure(id:item.id,message:"delete-proof-required indeterminate",conflict:false,nextAttemptAt:nil)
        guard let retry=try fx.service.queue.allItemsPersistent().first else {throw EncryptedVFSDeleteTombstoneFailure(description:"Lost receipt not retained")}
        completionItem=retry;result=try await fx.service.processQueueItem(retry)
        guard result.deletionProof != nil else {throw EncryptedVFSDeleteTombstoneFailure(description:"Retired owner lost reply requires exact read-only proof")}
    } else {result=try await fx.service.processQueueItem(item)}
    guard result.deleted,fx.storage.deletedPaths==[path],fx.storage.deletedTags==[nil],
          fx.storage.attemptedPaths==[path],fx.storage.basicDeleteRevisions[path]==tag,
          fx.storage.basicDeleteAbsentProofs.contains(path) else {throw EncryptedVFSDeleteTombstoneFailure(description:"Settled basic DELETE requires exact revision preflight, one physical write and subsequent absence")}
    _=try fx.service.withJournalCommit {try fx.service.commitCompletedOperation(completionItem,result:result,wal:twin,legacyItemId:item.id,sourceStableId:stable)}
    guard try scalarText(h,"SELECT state FROM sync_namespace_acceptances WHERE operation_id='\(twin.operationId)';")=="confirmed",try fx.service.queue.allItemsPersistent().isEmpty else {throw EncryptedVFSDeleteTombstoneFailure(description:"Settled delete authority did not confirm")}
    print("SETTLED DELETE OWNER PASS \(mode) exact stable legacy/WAL/authority, one version-verified basic delete, retired and confirmed")
    }
}

/// Test the real cross-store journal and old attempted-cancellation trigger;
/// the replacement is only local metadata, never a remote operation.
func runDeleteConflictRestoreJournalRegression() throws {
    let vault = "delete-conflict-journal-" + UUID().uuidString
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(vault)
    defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
    let fx = try makeFixture(vault: vault, tmpRoot: root)
    let format = fx.provider.cryptomatorFormat
    let name = "conflicted.txt"
    let destination = try format.getFileRemotePath(name: name, parentDirId: format.dirIdData(from: "ROOT"))
    let old = "file_" + destination.encName, path = destination.remotePath
    let tag = "\"old\""
    try fx.database.insertFile(id: old, name: name, parentId: "ROOT", size: 1, encryptedName: name, remotePath: path)
    let stable = try fx.database.stableItemIdentifier(for: old)
    try fx.sync.updateMetadataPersistent(FileMetadata(fileId: old, name: name, parentId: "ROOT",
        isDirectory: false, syncStatus: .synced, remotePath: path, etag: tag))
    try fx.service.recordEnumeratedItems([VirtualFileItem(id: old, name: name, isDirectory: false,
        size: 1, modifiedAt: Date(), parentId: "ROOT", remotePath: path, etag: tag)])
    let access = DeleteTombstoneFixtureVFS(fixture: fx)
    access.database = fx.database; access.cryptomatorFormat = format; access.isEncryptedVault = true
    access.configureStorage(client: fx.storage); access.activeProvider = fx.provider
    fx.service.configure(storageClient: fx.storage, vfs: access)
    _ = try fx.service.acceptQueuedFileDeletion(objectId: old, stableId: stable, parentId: "ROOT",
        name: name, canonicalRemotePath: path, baseETag: tag)
    guard let item = try fx.service.queue.allItemsPersistent().first,
          let deletion = try fx.service.acceptedFileDeletion(item: item),
          let db = fx.service.syncDatabase,
          try fx.service.legacyTimelineCanClaim(item),
          let claimed = try fx.service.queue.claimItem(id: item.id, expected: item) else {
        throw EncryptedVFSDeleteTombstoneFailure(description: "Missing exact conflict deletion fixture")
    }
    try fx.service.markLegacyTimelineAttempted(claimed)
    let error = "Accepted deletion revision changed"
    try fx.service.queue.recordFailure(id: item.id, message: error, conflict: true, nextAttemptAt: nil)
    _ = try SyncOperationsWALQueue(syncDatabase: db, vaultId: vault, legacyQueue: fx.service.queue).recordWALFailure(
        operationId: deletion.operationId, errorMessage: error, conflict: true, isAuth: false,
        isPermanent: false, retryCount: 0, updateItemState: false)
    let replacement = FileMetadata(fileId: "file_pending_" + UUID().uuidString, name: name, parentId: "ROOT",
        isDirectory: false, syncStatus: .cloudOnly, remotePath: path, size: 3, etag: "\"new\"", remoteETag: "\"new\"")
    let restore = SyncFileDeleteConflictRestore(deletion: deletion, observed: replacement, restoredStableId: "fp_" + UUID().uuidString)
    // Simulate interruption after local projection but before old WAL cancellation.
    try fx.service.queue.persistCommitEntry(SyncCommitEntry(id: restore.journalId, kind: .fileDeleteConflictRestore, fileDeleteConflictRestore: restore))
    try access.restoreFileDeletionConflict(objectId: old, stableId: stable, acceptanceToken: deletion.acceptanceId,
        replacement: replacement, replacementStableId: restore.restoredStableId)
    try fx.service.withJournalCommit {}
    let h = try db.getHandle()
    guard try scalarText(h, "SELECT state FROM sync_namespace_acceptances WHERE operation_id='\(deletion.operationId)';") == "cancelled",
          try scalarText(h, "SELECT phase FROM sync_operations_wal WHERE operation_id='\(deletion.operationId)';") == "cancelled",
          try fx.service.queue.allItemsPersistent().isEmpty,
          try fx.database.isRetiredItemIdentifier(stable),
          try fx.database.stableItemIdentifier(for: replacement.fileId) == restore.restoredStableId,
          try fx.sync.getMetadataPersistent(fileId: replacement.fileId) == replacement,
          fx.storage.attemptedPaths.isEmpty else {
        throw EncryptedVFSDeleteTombstoneFailure(description: "Conflict recovery must finish the exact old cancellation with zero remote mutations")
    }
    print("DELETE CONFLICT RESTORE JOURNAL PASS: interrupted projection replay, attempted WAL cancellation, new cloud-only identity")
}

func runInterruptedAcceptedOrdinaryDeleteRegression() async throws {
    for remote in ["same", "changed", "absent"] {
        let vault = "interrupted-delete-" + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(vault)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fx = try makeFixture(vault: vault, tmpRoot: root)
        let format = fx.provider.cryptomatorFormat, name = "restart.txt"
        let destination = try format.getFileRemotePath(name: name, parentDirId: format.dirIdData(from: "ROOT"))
        let object = "file_" + destination.encName, path = destination.remotePath, tag = "\"same\""
        try fx.database.insertFile(id: object, name: name, parentId: "ROOT", size: 1, encryptedName: name, remotePath: path)
        let stable = try fx.database.stableItemIdentifier(for: object)
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: object, name: name, parentId: "ROOT",
            isDirectory: false, syncStatus: .synced, remotePath: path, etag: tag))
        try fx.service.recordEnumeratedItems([VirtualFileItem(id: object, name: name, isDirectory: false,
            size: 1, modifiedAt: Date(), parentId: "ROOT", remotePath: path, etag: tag)])
        let access = DeleteTombstoneFixtureVFS(fixture: fx)
        access.database = fx.database; access.cryptomatorFormat = format; access.isEncryptedVault = true
        access.configureStorage(client: fx.storage); access.activeProvider = fx.provider
        fx.service.configure(storageClient: fx.storage, vfs: access)
        fx.storage.permitsBasicVersionedDelete = true
        if remote == "absent" { fx.storage.notFoundPaths.insert(path) }
        else { fx.storage.currentETags[path] = remote == "same" ? tag : "\"new\"" }
        _ = try fx.service.acceptQueuedFileDeletion(objectId: object, stableId: stable, parentId: "ROOT",
            name: name, canonicalRemotePath: path, baseETag: tag)
        guard let item = try fx.service.queue.allItemsPersistent().first,
              let intent = try fx.service.acceptedFileDeletion(item: item),
              let db = fx.service.syncDatabase,
              try fx.service.legacyTimelineCanClaim(item),
              let claimed = try fx.service.queue.claimItem(id: item.id, expected: item) else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "No exact interrupted deletion")
        }
        try fx.service.markLegacyTimelineAttempted(claimed)
        guard let pendingReceipt = try fx.sync.providerDeletionReceipt(stableId: stable),
              pendingReceipt.operationId == intent.operationId, !pendingReceipt.confirmed,
              try fx.sync.providerDeletionReceipt(stableId: "unrelated-" + stable) == nil else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "Accepted delete is not a successful Finder receipt yet")
        }
        try fx.sync.recordProviderDeletionError(stableId: stable, operationId: intent.operationId, code: "serverUnreachable")
        var signals: [String] = []
        let signal: (String, String) async -> Bool = { vid, code in
            signals.append("\(vid):\(code)"); return true
        }
        let due = Date().addingTimeInterval(5)
        _ = await fx.service.flushProviderDeletionErrorResolutions(now: due, notify: signal)
        guard signals.isEmpty else { throw EncryptedVFSDeleteTombstoneFailure(description: "Pending deletion prematurely resolved a Finder error") }
        let h = try db.getHandle()
        if remote == "same" {
            let host = SyncService(vaultId: vault, metadataStore: fx.service.metadataStore, queue: fx.service.queue,
                automaticallyProcessesQueue: false, notifiesFileProvider: false)
            host.configure(storageClient: fx.storage)
            _ = await host.processQueueAsync()
            guard let held = try fx.service.queue.allItemsPersistent().first,
                  held.startedAt != nil, held.nextAttemptAt == nil,
                  fx.storage.attemptedPaths.isEmpty else {
                throw EncryptedVFSDeleteTombstoneFailure(description: "Host without vault must not delay or dispatch exact recovery")
            }
            try fx.service.queue.deferDeletionProof(id: held.id,
                message: "Operation failed: Cannot resolve a confirmed item identity without its vault",
                nextAttemptAt: Date().addingTimeInterval(300))
        }
        if remote == "changed" {
            do {
                _ = try await fx.service.resumeInterruptedAcceptedOrdinaryDeletion(claimed)
                throw EncryptedVFSDeleteTombstoneFailure(description: "Changed version was not blocked")
            } catch is InterruptedOrdinaryDeleteBlocked {}
            guard fx.storage.attemptedPaths.isEmpty, fx.storage.currentETags[path] == "\"new\"",
                  try scalarText(h, "SELECT state FROM sync_namespace_acceptances WHERE operation_id='\(intent.operationId)';") == "blocked",
                  try fx.sync.providerDeletionReceipt(stableId: stable, operationId: intent.operationId)?.state == "blocked" else {
                throw EncryptedVFSDeleteTombstoneFailure(description: "Changed version must be retained by interrupted recovery")
            }
            _ = await fx.service.flushProviderDeletionErrorResolutions(now: due, notify: signal)
            guard signals.isEmpty else { throw EncryptedVFSDeleteTombstoneFailure(description: "Blocked delete incorrectly cleared the system error") }
        } else {
            _ = await fx.service.processQueueAsync()
            guard fx.storage.attemptedPaths == (remote == "same" ? [path] : []),
                  try scalarText(h, "SELECT state FROM sync_namespace_acceptances WHERE operation_id='\(intent.operationId)';") == "confirmed",
                  try fx.service.queue.allItemsPersistent().isEmpty,
                  try fx.sync.providerDeletionReceipt(stableId: stable, operationId: intent.operationId)?.confirmed == true else {
                throw EncryptedVFSDeleteTombstoneFailure(description: "Interrupted exact deletion did not converge for \(remote)")
            }
            let recovered = SyncService(vaultId: vault, metadataStore: fx.service.metadataStore, queue: fx.service.queue,
                automaticallyProcessesQueue: false, notifiesFileProvider: false)
            let retry = await recovered.flushProviderDeletionErrorResolutions(now: due, notify: { _, _ in false })
            guard retry != nil else { throw EncryptedVFSDeleteTombstoneFailure(description: "Failed system notification was not retained") }
            _ = await recovered.flushProviderDeletionErrorResolutions(now: due, notify: signal)
            _ = await recovered.flushProviderDeletionErrorResolutions(now: due, notify: signal)
            guard signals == ["\(vault):serverUnreachable"] else {
                throw EncryptedVFSDeleteTombstoneFailure(description: "Recovered deletion must deliver its persisted error resolution once")
            }
        }
    }
    print("FINDER DELETE ERROR OUTBOX PASS: pending and blocked retained; terminal restart delivery once, failed signal retries")
    print("INTERRUPTED ACCEPTED ORDINARY DELETE PASS: same revision resumes, changed revision held, absent completes without DELETE")
}

public func runEncryptedVFSDeleteTombstoneRegressionTests() async throws {
    try await runSettledDeleteOwnerRegression()
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw EncryptedVFSDeleteTombstoneFailure(description: description) }
        checks += 1
        print("  [EncryptedVFSDeleteTombstone] PASSED: \(description)")
    }

    print("\n[EncryptedVFSDeleteTombstone] Running Encrypted VFS Delete Tombstone Regressions (DEF-043 B0-F05/B0-F06)")

    let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("d43-delete-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpRoot) }

    // ── T-D1：对账删除（listDirectoryFromRemoteAsync deletedIds）→ 墓碑 remote_confirmed=1 ──
    //   夹具：ROOT 下预置 1 文件（previousItems）；mock listDirectory 返 []→deletedIds=该文件。
    //   dirIdData(from:"ROOT")=Data([]) 可达（CryptomatorFormat:57）。
    //   独立 fixture 键空间（learnings #60）：UUID vaultId 隔离，禁复用 "ROOT" 通用 parentId 计数污染。
    do {
        let vault = "d43-d1-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fx = try makeFixture(vault: vault, tmpRoot: tmpRoot.appendingPathComponent("d1"))
        // 预置 VFS database 文件（previousItems 源）
        try fx.database.insertFile(id: "file_gone", name: "gone", parentId: "ROOT",
                                   size: 1, encryptedName: "gone", remotePath: "/d/gone.c9r")
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "file_gone", name: "gone", parentId: "ROOT",
            isDirectory: false, syncStatus: .synced, remotePath: "/d/gone.c9r", etag: "\"e1\""))
        // mock listDirectory 返 []→deletedIds=[file_gone]
        _ = try await fx.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        guard let svcDb = fx.service.syncDatabase else { throw EncryptedVFSDeleteTombstoneFailure(description: "T-D1: service.syncDatabase==nil") }
        let handle = try svcDb.getHandle()
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id='file_gone';") == 1,
                   "T-D1: 对账删除后 sync_tombstones 存在 file_gone 行")
        try expect(try scalarInt64(handle, "SELECT remote_confirmed FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id='file_gone';") == 1,
                   "T-D1: 墓碑 remote_confirmed==1（远端已删确认）")
        try expect(try scalarText(handle, "SELECT remote_path FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id='file_gone';") == "/d/gone.c9r",
                   "T-D1: 墓碑 remote_path 逐字相等")
        try expect(try scalarText(handle, "SELECT last_known_name FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id='file_gone';") == "gone",
                   "T-D1: 墓碑 last_known_name 逐字相等")
    }

    // Reproduce a real external remove/restore on a previously confirmed
    // encrypted file: old identity must retire, and fresh positive evidence
    // must publish an added event for the new current identity.
    do {
        let vault = "d43-remote-reappearance-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fx = try makeFixture(vault: vault, tmpRoot: tmpRoot.appendingPathComponent("remote-reappearance"))
        let format = fx.provider.cryptomatorFormat, name = "external-reappearance.txt"
        let path = try format.getFileRemotePath(name: name, parentDirId: format.dirIdData(from: "ROOT")).remotePath
        fx.storage.currentETags[path] = "\"original-revision\""
        fx.storage.fileBytes[path] = Data(repeating: 0, count: 134)
        let original = try await fx.provider.listDirectoryPresentation(directoryId: "ROOT")
        guard let old = original.items.first(where: { $0.name == name }), let db = fx.service.syncDatabase else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "Initial external fixture not listed")
        }
        let oldStable = try fx.database.stableItemIdentifier(for: old.id)
        fx.storage.notFoundPaths.insert(path)
        let gone = try await fx.provider.listDirectoryPresentation(directoryId: "ROOT")
        try expect(gone.items.allSatisfy { $0.name != name } && fx.database.isRetiredItemIdentifier(oldStable),
                   "REMOTE-1: complete absence retires original stable identity")
        let handle = try db.getHandle()
        // A generic stale enumeration must not reset a tombstone.
        try fx.service.recordEnumeratedItems([old])
        try expect(try scalarText(handle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='\(old.id)';") == "deleted",
                   "REMOTE-NEG1: generic enumeration cannot resurrect a confirmed deleted key")
        fx.storage.notFoundPaths.remove(path)
        // A complete but stale listing is insufficient unless the exact
        // current remote object exists at the recorded ciphertext path.
        fx.storage.exactReadAbsentPaths.insert(path)
        let stale = try await fx.provider.listDirectoryPresentation(directoryId: "ROOT")
        try expect(!stale.isComplete && stale.items.allSatisfy { $0.name != name },
                   "REMOTE-NEG2: stale positive listing without exact current presence is not admitted")
        fx.storage.exactReadAbsentPaths.remove(path)
        try db.execute(sql: "UPDATE sync_tombstones SET remote_confirmed=0 WHERE vault_id='\(vault)' AND object_id='\(old.id)';")
        let unresolved = try await fx.provider.listDirectoryPresentation(directoryId: "ROOT")
        try expect(!unresolved.isComplete && unresolved.items.allSatisfy { $0.name != name },
                   "REMOTE-NEG3: unresolved old tombstone blocks even a physically present object")
        try db.execute(sql: "UPDATE sync_tombstones SET remote_confirmed=1 WHERE vault_id='\(vault)' AND object_id='\(old.id)';")
        let restored = try await fx.provider.listDirectoryPresentation(directoryId: "ROOT")
        guard let new = restored.items.first(where: { $0.name == name }) else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "REMOTE-2: fresh exact positive listing did not admit restored object")
        }
        let newStable = try fx.database.stableItemIdentifier(for: new.id)
        let state = try scalarText(handle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='\(new.id)';")
        print("REMOTE-2 diagnostic: sameInternalID=\(old.id == new.id), newStable=\(oldStable != newStable), syncStatus=\(state)")
        var retiredFinderIdRejected = false
        do { _ = try fx.database.resolveItemIdentifier(oldStable) }
        catch ItemIdentityError.retired { retiredFinderIdRejected = true }
        // isRetiredItemIdentifier intentionally treats an internal current key
        // as live even when it overlaps a retired external ID. The strict
        // Finder resolver and durable retirement outbox are the real proof.
        let oldRetirementPersisted = try fx.database.finderRetirements(after: 0).ids.contains(oldStable)
        let changeType = try scalarText(handle, "SELECT change_type FROM sync_change_log WHERE vault_id='\(vault)' AND object_id='\(new.id)' ORDER BY revision DESC LIMIT 1;")
        try expect(oldStable != newStable && state == "cloudOnly" && retiredFinderIdRejected && oldRetirementPersisted && changeType == "added",
                   "REMOTE-2: restored content publishes a new live cloud-only identity and added event; old exact Finder ID is rejected")
        try expect(fx.storage.attemptedPaths.isEmpty,
                   "REMOTE-3: reappearance is a read-only admission, no remote DELETE")
        // A managed slot may be vacant after a historical accepted deletion.
        // An active hidden predecessor is never a safe new external owner.
        try fx.database.hideAcceptedFileDeletion(objectId: new.id, stableId: newStable,
            acceptanceToken: "fixture-accepted-delete", canonicalRemotePath: path)
        let duringDelete = try await fx.provider.listDirectoryPresentation(directoryId: "ROOT")
        try expect(duringDelete.items.allSatisfy { $0.name != name } && fx.database.fileSlotSnapshot(remotePath: path)?.activeHiddenOwners == 1,
                   "REMOTE-SLOT-NEG: active hidden owner blocks remote reappearance")
        try fx.database.deleteFile(id: new.id)
        try fx.service.confirmExactRemoteDeletion(objectId: new.id)
        fx.sync.removeMetadata(fileId: new.id)
        guard let vacant = try fx.database.fileSlotSnapshot(remotePath: path) else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "Missing managed vacancy fixture")
        }
        try expect(vacant.visibleOwner == nil && vacant.activeHiddenOwners == 0 && vacant.reservation == nil,
                   "REMOTE-SLOT-1: old managed slot is settled and vacant")
        let managedPresent = try await fx.provider.listDirectoryPresentation(directoryId: "ROOT")
        guard let managed = managedPresent.items.first(where: { $0.name == name }) else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "Settled managed slot did not admit external file")
        }
        let managedStable = try fx.database.stableItemIdentifier(for: managed.id)
        try expect(managedPresent.items.filter { $0.name == name }.count == 1 && managed.id != new.id && managedStable != newStable
                   && fx.database.fileSlotSnapshot(remotePath: path)?.visibleOwner == managed.id
                   && fx.database.isRetiredItemIdentifier(newStable)
                   && scalarText(handle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='\(managed.id)';") == "cloudOnly"
                   && fx.storage.attemptedPaths.isEmpty,
                   "REMOTE-SLOT-2: verified vacant slot admits exactly one fresh cloud-only owner, old stable identity retained, zero remote mutations")
        let repeated = try await fx.provider.listDirectoryPresentation(directoryId: "ROOT")
        try expect(repeated.items.filter { $0.name == name }.map(\.id) == [managed.id] && fx.database.stableItemIdentifier(for: managed.id) == managedStable,
                   "REMOTE-SLOT-3: repeated refresh does not allocate another owner")
    }

    // ── T-D2：直接 Provider 目录删除也只接受持久意图，worker 逐项确认后再清快照 ──
    do {
        let vault = "d43-d2-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fx = try makeFixture(vault: vault, tmpRoot: tmpRoot.appendingPathComponent("d2"))
        try fx.database.insertDirectory(id: "dir_del", name: "dirdel", parentId: "ROOT",
                                        encryptedId: "dir_del", remotePath: "/d/dirdel.c9r")
        try fx.database.insertFile(id: "file_c1", name: "c1", parentId: "dir_del",
                                   size: 1, encryptedName: "c1", remotePath: "/d/dirdel.c9r/c1.c9r")
        try fx.database.insertFile(id: "file_c2", name: "c2", parentId: "dir_del",
                                   size: 1, encryptedName: "c2", remotePath: "/d/dirdel.c9r/c2.c9r")
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "dir_del", name: "dirdel", parentId: "ROOT",
            isDirectory: true, syncStatus: .synced, remotePath: "/d/dirdel.c9r", etag: "\"dir-del\""))
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "file_c1", name: "c1", parentId: "dir_del",
            isDirectory: false, syncStatus: .synced, remotePath: "/d/dirdel.c9r/c1.c9r", etag: "\"c1\""))
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "file_c2", name: "c2", parentId: "dir_del",
            isDirectory: false, syncStatus: .synced, remotePath: "/d/dirdel.c9r/c2.c9r", etag: "\"c2\""))
        // Seed the independent v2 tree through its real enumeration writer. The
        // legacy rows above alone cannot prove recursive sync_items completion.
        try fx.service.recordEnumeratedItems([VirtualFileItem(id: "dir_del", name: "dirdel", isDirectory: true,
            size: 0, modifiedAt: Date(), parentId: "ROOT", remotePath: "/d/dirdel.c9r", etag: "\"dir-del\"")])
        try fx.service.recordEnumeratedItems([
            VirtualFileItem(id: "file_c1", name: "c1", isDirectory: false, size: 1, modifiedAt: Date(),
                            parentId: "dir_del", remotePath: "/d/dirdel.c9r/c1.c9r", etag: "\"c1\""),
            VirtualFileItem(id: "file_c2", name: "c2", isDirectory: false, size: 1, modifiedAt: Date(),
                            parentId: "dir_del", remotePath: "/d/dirdel.c9r/c2.c9r", etag: "\"c2\"")
        ])
        let rootContent = try seedContentDirectory(fx, directoryId: "dir_del", tag: "d2-root")
        seedEntryCollectionShell(fx, path: "/d/dirdel.c9r", tag: "dir-del")
        // The two children must physically exist. With exact absence
        // preflight a metadata-only fake correctly produces no DELETE.
        for child in ["c1","c2"] {
            let path="/d/dirdel.c9r/"+child+".c9r"
            fx.storage.currentETags[path]="\""+child+"\""
            fx.storage.fileBytes[path]=Data([1])
        }
        try await fx.provider.delete(itemId: "dir_del")
        guard let svcDb = fx.service.syncDatabase else { throw EncryptedVFSDeleteTombstoneFailure(description: "T-D2: service.syncDatabase==nil") }
        let handle = try svcDb.getHandle()
        try expect(fx.storage.deletedPaths.isEmpty,
                   "T-D2: Provider 接受目录意图时不抢先 unlink 父入口或伪删子孙")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND remote_confirmed=0;") == 3,
                   "T-D2: 父入口与两个子孙初始墓碑均 remote_confirmed==0")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND sync_status='pendingDelete';") == 3,
                   "T-D2: commitDelete 以 parent_id recursive CTE 将独立 v2 树的根与两个子孙级联为 pendingDelete")
        try expect(try fx.sync.directoryDescendantsPersistent(forDirectoryId: "dir_del").map(\.fileId).sorted() == ["file_c1", "file_c2"],
                   "T-D2: Provider 清 VFS 索引后仍保留完整 legacy 子孙快照")
        try expect(fx.sync.getMetadata(fileId: "dir_del")?.syncStatus == .pendingDelete,
                   "T-D2: 目录 legacy 行以 pendingDelete 持久保留")
        try expect((try? fx.database.getDirectory(id: "dir_del")) == nil,
                   "T-D2: Finder 所用 VFS 目录索引可立即移除")
        let queued = try fx.service.queue.allItemsPersistent()
        try expect(queued.count == 1 && queued[0].expectedETag == "\"dir-del\"",
                   "T-D2: 目录删除队列持久保存父入口条件版本")

        let access = DeleteTombstoneFixtureVFS(fixture:fx)
        access.database = fx.database
        access.cryptomatorFormat = fx.provider.cryptomatorFormat
        access.isEncryptedVault = true
        access.configureStorage(client: fx.storage)
        fx.service.configure(storageClient: fx.storage, vfs: access)
        // The production legacy worker resolves the exact reverse WAL link
        // before sending any delete. This is a genuine Provider acceptance:
        // require its durable link and exercise the same dual-mode completion.
        guard let twin = try fx.service.legacyDeleteWALTwin(for: queued[0]) else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D2: Provider deletion missing exact WAL receipt link")
        }
        try expect(twin.objectId == "dir_del" && twin.operationType == "delete" &&
                   scalarText(handle, "SELECT phase FROM sync_operations_wal WHERE operation_id='\(twin.operationId)';") == "committed",
                   "T-D2: Provider acceptance links the exact committed deletion WAL before execution")
        // An unmounted/locked identity provider must not dispatch a physical
        // delete. The positive path then mounts the actual provider and
        // exercises the real namespace admission and retained root metadata.
        let beforeLocked = fx.storage.attemptedPaths
        var lockedRejected = false
        do { _ = try await fx.service.processQueueItem(queued[0]) }
        catch VFSError.vaultLocked { lockedRejected = true }
        try expect(lockedRejected && fx.storage.attemptedPaths == beforeLocked &&
                   fx.service.queue.itemsForFilePersistent(fileId:"dir_del").first?.id==queued[0].id,
                   "T-D2: locked VFS refuses mutation and retains the exact queue intent")
        access.activeProvider = fx.provider
        fx.service.configure(storageClient: fx.storage, vfs: access)
        let result = try await fx.service.processQueueItem(queued[0])
        try expect(result.deleted && fx.storage.deletedPaths == [
            "/d/dirdel.c9r/c1.c9r", "/d/dirdel.c9r/c2.c9r",
            rootContent + "/dirid.c9r", rootContent, "/d/dirdel.c9r"
        ], "T-D2: worker 先删子孙，再回收根 actualDirPath，最后才删父入口 actual=\(fx.storage.deletedPaths)")
        let verifiedBasicD2 = ["/d/dirdel.c9r/c1.c9r":"\"c1\"", "/d/dirdel.c9r/c2.c9r":"\"c2\"", rootContent+"/dirid.c9r":"\"d2-root-dirid\""]
        try expect(fx.storage.deletedTags == [nil, nil, nil, "\"d2-root-collection\"", "\"dir-del\""] &&
                   fx.storage.basicDeleteRevisions == verifiedBasicD2 &&
                   fx.storage.basicDeleteAbsentProofs == Set(verifiedBasicD2.keys),
                   "T-D2: 三份成员各自强版本预检、单次 basic DELETE、精确缺失；空集合与父入口使用各自强标签")
        try expect(fx.storage.listRequestPaths.filter { $0 == rootContent }.count >= 2 &&
                   fx.storage.resourceReads.contains(where: { $0.path == rootContent+"/dirid.c9r" && !$0.exists }) &&
                   !fx.storage.currentETags.keys.contains(where: { $0.hasPrefix(rootContent+"/") }),
                   "T-D2: 内容目录删 dirid 前后精确枚举，版本查证及缺失后才可卸载空集合")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id IN ('file_c1','file_c2') AND remote_confirmed=1;") == 2,
                   "T-D2: 子孙仅在各自 DELETE 成功后升级为 remote_confirmed==1")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id IN ('file_c1','file_c2') AND sync_status='deleted';") == 2 &&
                   scalarText(handle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='dir_del';") == "pendingDelete",
                   "T-D2: 每项物理完成后精确推进 v2 子孙为 deleted，父行仍待父入口完成提交")
        _ = try fx.service.withJournalCommit {
            try fx.service.commitCompletedOperation(queued[0], result: result, wal: twin,
                                                     legacyItemId: queued[0].id, sourceStableId: queued[0].sourceStableId)
        }
        try expect(try scalarText(handle, "SELECT phase FROM sync_operations_wal WHERE operation_id='\(twin.operationId)';") == "succeeded",
                   "T-D2: Completion retires the exact linked WAL before archive")
        try expect(try fx.sync.directoryDescendantsPersistent(forDirectoryId: "dir_del").isEmpty && fx.sync.getMetadata(fileId: "dir_del") == nil,
                   "T-D2: 整棵树完成后才消费 legacy 目录与子孙快照")
        try expect(fx.service.queue.getCount() == 0,
                   "T-D2: 完成提交移除持久目录队列项")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND sync_status='deleted';") == 3,
                   "T-D2: 父入口与内容目录均完成后根 v2 行才进入 deleted，三项完成态闭合")
        fx.service.archiveConfirmedTombstones()
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)';") == 0 &&
                   scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)';") == 0,
                   "T-D2: archiveConfirmedTombstones 可归档整棵树，无 sync_items/confirmed 墓碑残留")
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND sync_status='pendingDelete';") == 0,
                   "T-D2: 最终无 pendingDelete 残留")
    }

    // ── T-D3：delete localOnly 文件 → 墓碑 remote_confirmed=0（防本地复活标记）──
    //   夹具：文件 syncStatus=.localOnly→isLocalOnly=true→跳过远端 deleteItem→recordTombstone(remoteConfirmed:false)。
    do {
        let vault = "d43-d3-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fx = try makeFixture(vault: vault, tmpRoot: tmpRoot.appendingPathComponent("d3"))
        try fx.database.insertFile(id: "file_lo", name: "lo", parentId: "ROOT",
                                   size: 1, encryptedName: "lo", remotePath: "/d/lo.c9r")
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "file_lo", name: "lo", parentId: "ROOT",
            isDirectory: false, syncStatus: .localOnly, remotePath: "/d/lo.c9r"))
        try await fx.provider.delete(itemId: "file_lo")
        guard let svcDb = fx.service.syncDatabase else { throw EncryptedVFSDeleteTombstoneFailure(description: "T-D3: service.syncDatabase==nil") }
        let handle = try svcDb.getHandle()
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id='file_lo';") == 1,
                   "T-D3: localOnly 删除后 sync_tombstones 存在 file_lo 行")
        try expect(try scalarInt64(handle, "SELECT remote_confirmed FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id='file_lo';") == 0,
                   "T-D3: 墓碑 remote_confirmed==0（localOnly 远端无物，防本地复活标记）")
    }

    // ── T-D4：桥幂等——直调 recordTombstone 两次 → 1 行（SELECT 1 ... LIMIT 1 守卫）──
    //   适配：provider.delete 二次会 fileNotFound（VFS database 已删），改桥直调两次断言 1 行。
    do {
        let vault = "d43-d4-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fx = try makeFixture(vault: vault, tmpRoot: tmpRoot.appendingPathComponent("d4"))
        try fx.sync.recordTombstone(objectId: "file_idem", name: "idem", remotePath: "/d/idem.c9r",
                                    baseEtag: "\"e4\"", remoteConfirmed: true)
        try fx.sync.recordTombstone(objectId: "file_idem", name: "idem", remotePath: "/d/idem.c9r",
                                    baseEtag: "\"e4\"", remoteConfirmed: true)
        guard let svcDb = fx.service.syncDatabase else { throw EncryptedVFSDeleteTombstoneFailure(description: "T-D4: service.syncDatabase==nil") }
        let handle = try svcDb.getHandle()
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id='file_idem';") == 1,
                   "T-D4: 直调两次后 sync_tombstones 恰 1 行（幂等 SELECT 1 守卫，不增殖）")
    }

    // ── T-D5：protectsLocalChanges 保护的目录（子孙 pendingUpload）→ 不删不建墓碑，syncStatus 置 conflict ──
    //   夹具：目录 dir_protected syncStatus=.synced（自身不保护）+ 子文件 file_protected syncStatus=.pendingUpload（protectsLocalChanges）。
    //   listDirectoryFromRemoteAsync：deletedIds=[dir_protected]→L164 不跳过（dir 自身 synced）→
    //   L178 getAllDescendantFileIds 含 file_protected（protectsLocalChanges==true）→置 conflict+continue（L182）。
    //   不进物理清理段（L184+）→不调 recordTombstone→墓碑零行。
    do {
        let vault = "d43-d5-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fx = try makeFixture(vault: vault, tmpRoot: tmpRoot.appendingPathComponent("d5"))
        try fx.database.insertDirectory(id: "dir_protected", name: "dirp", parentId: "ROOT",
                                        encryptedId: "dir_protected", remotePath: "/d/dirp.c9r")
        try fx.database.insertFile(id: "file_protected", name: "filep", parentId: "dir_protected",
                                   size: 1, encryptedName: "filep", remotePath: "/d/dirp.c9r/filep.c9r")
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "dir_protected", name: "dirp", parentId: "ROOT",
            isDirectory: true, syncStatus: .synced, remotePath: "/d/dirp.c9r"))
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "file_protected", name: "filep", parentId: "dir_protected",
            isDirectory: false, syncStatus: .pendingUpload, remotePath: "/d/dirp.c9r/filep.c9r"))
        // mock listDirectory 返 []→deletedIds=[dir_protected]（ROOT 仅此一个子项）
        _ = try await fx.provider.listDirectoryFromRemoteAsync(directoryId: "ROOT")
        guard let svcDb = fx.service.syncDatabase else { throw EncryptedVFSDeleteTombstoneFailure(description: "T-D5: service.syncDatabase==nil") }
        let handle = try svcDb.getHandle()
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)';") == 0,
                   "T-D5: protectsLocalChanges 保护的目录不建墓碑（sync_tombstones 零行）")
        // 目录仍在 VFS database（未物理删）
        try expect((try? fx.database.getDirectory(id: "dir_protected")) != nil,
                   "T-D5: dir_protected 仍在 VFS database（未物理删）")
        // syncStatus 置 conflict
        try expect(fx.sync.getMetadata(fileId: "dir_protected")?.syncStatus == .conflict,
                   "T-D5: dir_protected syncStatus==.conflict（受保护子孙→置 conflict 保留）")
    }

    // ── T-D6：多层扁平 ID + 取消上传 + 部分失败 + 重启/404 + 父入口已删仍清子孙 ──
    do {
        let vault = "d43-d6-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fixtureRoot = tmpRoot.appendingPathComponent("d6")
        let fx = try makeFixture(vault: vault, tmpRoot: fixtureRoot)
        let rows = [
            FileMetadata(fileId: "dir_root", name: "root", parentId: "ROOT", isDirectory: true,
                         syncStatus: .synced, remotePath: "/d/parent.c9r"),
            FileMetadata(fileId: "flat_container", name: "container", parentId: "dir_root", isDirectory: true,
                         syncStatus: .synced, remotePath: "/d/container.c9r", etag: "\"container-v1\""),
            FileMetadata(fileId: "flat_leaf", name: "leaf", parentId: "flat_container", isDirectory: false,
                         syncStatus: .synced, remotePath: "/d/leaf.c9r", etag: "\"leaf-v1\""),
            FileMetadata(fileId: "pending_payload", name: "pending", parentId: "dir_root", isDirectory: false,
                         syncStatus: .pendingUpload, remotePath: "/d/pending.c9r", etag: "W/\"pending-local\""),
            // This ID deliberately shares the old textual prefix but is outside parent_id's subtree.
            FileMetadata(fileId: "dir_root/not-a-child", name: "sibling", parentId: "ROOT", isDirectory: false,
                         syncStatus: .synced, remotePath: "/d/sibling.c9r", etag: "\"sibling-v1\"")
        ]
        for row in rows {
            try fx.sync.updateMetadataPersistent(row)
            if row.parentId != "ROOT" || row.fileId == "dir_root" {
                try fx.sync.recordTombstone(objectId: row.fileId, name: row.name, remotePath: row.remotePath ?? "",
                                            baseEtag: row.etag, remoteConfirmed: false)
            }
        }
        fx.storage.currentETags = [
            "/d/leaf.c9r": "\"leaf-v1\"",
            "/d/pending.c9r": "\"pending-v1\"",
            "/d/sibling.c9r": "\"sibling-v1\""
        ]
        seedEntryCollectionShell(fx, path: "/d/parent.c9r", tag: "parent-v1")
        seedEntryCollectionShell(fx, path: "/d/container.c9r", tag: "container-v1")
        let containerContent = try seedContentDirectory(fx, directoryId: "flat_container", tag: "d6-container")
        let rootContent = try seedContentDirectory(fx, directoryId: "dir_root", tag: "d6-root")
        _ = try fx.service.queue.enqueuePersistent(.encryptedUpload(fileId: "pending_payload", fileName: "pending",
            parentId: "dir_root", localPath: fixtureRoot.appendingPathComponent("not-yet-staged").path, vaultId: vault), vaultId: vault)
        try fx.service.enqueuePersistent(.deleteItem(fileId: "dir_root", remotePath: "/d/parent.c9r",
            isDirectory: true, directoryId: "dir_root", vaultId: vault), startProcessing: false)
        guard let deletion = try fx.service.queue.allItemsPersistent().first(where: {
            if case .deleteItem = $0.operation { return true }
            return false
        }) else { throw EncryptedVFSDeleteTombstoneFailure(description: "T-D6: persisted directory delete missing") }
        try expect(deletion.expectedETag == nil,
                   "T-D6: 无父 ETag 的删除意图保持 nil，worker 必须先 currentResource 核对")

        let access = DeleteTombstoneFixtureVFS(fixture:fx)
        access.database = fx.database
        access.cryptomatorFormat = fx.provider.cryptomatorFormat
        access.isEncryptedVault = true
        access.configureStorage(client: fx.storage)
        access.activeProvider = fx.provider
        fx.service.configure(storageClient: fx.storage, vfs: access)
        fx.storage.transientFailurePaths.insert("/d/container.c9r")
        guard let claimedDeletion = try fx.service.queue.claimItem(id: deletion.id) else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D6: claim missing")
        }
        do {
            _ = try await fx.service.processQueueItem(claimedDeletion)
            try expect(false, "T-D6: 注入的子孙网络失败必须进入删除核验")
        } catch StorageError.indeterminateMutation {
            try fx.service.queue.deferDeletionProof(id: deletion.id, message: "Directory DELETE must be checked before retrying",
                                                    nextAttemptAt: Date.distantPast)
        }
        try expect(fx.storage.deletedPaths == [
            "/d/leaf.c9r", "/d/pending.c9r", containerContent + "/dirid.c9r", containerContent
        ], "T-D6: deepest-first 首轮 leaf/pending 成功，container 内容目录已回收但其父入口网络失败")
        try expect(fx.storage.attemptedPaths == [
            "/d/leaf.c9r", "/d/pending.c9r", containerContent + "/dirid.c9r", containerContent, "/d/container.c9r"
        ], "T-D6: container 的 dirid→空集合→父入口严格有序，失败发生在最后的父入口")
        let verifiedBasicD6 = ["/d/leaf.c9r":"\"leaf-v1\"", "/d/pending.c9r":"\"pending-v1\"", containerContent+"/dirid.c9r":"\"d6-container-dirid\""]
        try expect(fx.storage.attemptedTags == [nil, nil, nil, "\"d6-container-collection\"", "\"container-v1\""] &&
                   fx.storage.basicDeleteRevisions == verifiedBasicD6 &&
                   fx.storage.basicDeleteAbsentProofs == Set(verifiedBasicD6.keys),
                   "T-D6: 三个成员强版本预检并验证缺失；容器空集合与父入口通过各自条件 DELETE")
        try expect(fx.storage.listRequestPaths.prefix(2).map({ $0 }) == ["/d", "/d"] &&
                   fx.storage.listRequestPaths.filter { $0 == containerContent }.count >= 2 &&
                   fx.storage.resourceReads.contains(where: { $0.path == containerContent+"/dirid.c9r" && !$0.exists }) &&
                   !fx.storage.listRequestPaths.contains(rootContent),
                   "T-D6: 父/pending 经 currentResource 核对，container 集合复核为空，根内容目录尚未触碰")
        try expect(!fx.storage.attemptedPaths.contains("/d/parent.c9r"),
                   "T-D6: 任一子孙失败时父入口尚未收到 DELETE")
        try expect(try fx.service.queue.allItemsPersistent().count == 1,
                   "T-D6: 未开始子孙上传已取消，失败目录删除仍持久保留")
        try expect(try fx.sync.directoryDescendantsPersistent(forDirectoryId: "dir_root").count == 3,
                   "T-D6: 部分失败绝不清除多层 legacy 快照")
        guard let firstHandle = try fx.service.syncDatabase?.getHandle() else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D6: syncDatabase unavailable")
        }
        try expect(try scalarInt64(firstHandle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id IN ('flat_leaf','pending_payload') AND remote_confirmed=1;") == 2,
                   "T-D6: 已 DELETE 的 leaf 与 pending 墓碑分别确认")
        try expect(try scalarInt64(firstHandle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id IN ('flat_container','dir_root') AND remote_confirmed=1;") == 0,
                   "T-D6: 失败子孙与父入口不得借其他项成功提前确认")

        // Reopen the exact same metadata/queue files. The parent disappeared after
        // the partial attempt (for example a retry whose response was lost). Its
        // absence must not skip the still-persisted descendants.
        fx.storage.currentETags.removeValue(forKey: "/d/parent.c9r")
        fx.storage.notFoundPaths.insert("/d/parent.c9r")
        let restarted = SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: fixtureRoot.appendingPathComponent("sync.json"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: fixtureRoot.appendingPathComponent("queue.json")),
            networkMonitor: DeleteTombstoneNetwork(), automaticallyProcessesQueue: false, notifiesFileProvider: false)
        restarted.configure(storageClient: fx.storage, vfs: access)
        guard let persistedRetry = try restarted.queue.allItemsPersistent().first else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D6: restart lost persisted directory delete")
        }
        try expect(persistedRetry.startedAt != nil && persistedRetry.lastError?.contains("delete-proof-required") == true,
                   "T-D6: 重启仍保留待核验删除，不再盲目重放")
        let beforeProof = fx.storage.attemptedPaths
        try expect(try await restarted.proveDeletionAbsent(persistedRetry) == nil &&
                   fx.storage.attemptedPaths == beforeProof && restarted.queue.getCount() == 1,
                   "T-D6: 父入口缺失但子孙仍在，只读核验失败且保留删除意图")
        // Model independent remote cleanup (not the queue issuing more DELETEs).
        for path in ["/d/container.c9r", rootContent + "/dirid.c9r", rootContent] {
            fx.storage.currentETags.removeValue(forKey: path)
            fx.storage.notFoundPaths.insert(path)
        }
        let retryResult = try await restarted.processQueueItem(persistedRetry)
        try expect(retryResult.deleted && retryResult.deletionProof != nil &&
                   fx.storage.attemptedPaths == beforeProof,
                   "T-D6: 所有精确物理位置只读证实缺失后完成，零重复 DELETE")
        _ = try restarted.commitCompletedOperation(persistedRetry, result: retryResult)
        try expect(try restarted.metadataStore.directoryDescendantsPersistent(forDirectoryId: "dir_root").isEmpty &&
                   restarted.metadataStore.getMetadata(fileId: "dir_root") == nil,
                   "T-D6: 重启后的完成提交精确清理整棵 parent_id 子树")
        try expect(restarted.metadataStore.getMetadata(fileId: "dir_root/not-a-child")?.remotePath == "/d/sibling.c9r" &&
                   !fx.storage.attemptedPaths.contains("/d/sibling.c9r"),
                   "T-D6: 同文本前缀兄弟项的元数据与远端对象均不受影响")
        try expect(restarted.queue.getCount() == 0,
                   "T-D6: 成功后上传取消项与目录删除项均无队列残留")
    }

    // ── T-D7：子孙 412 必须停住整棵树，不得删父或覆盖其他客户端新版本 ──
    do {
        let vault = "d43-d7-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fx = try makeFixture(vault: vault, tmpRoot: tmpRoot.appendingPathComponent("d7"))
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "dir_conflict", name: "conflict", parentId: "ROOT",
            isDirectory: true, syncStatus: .synced, remotePath: "/d/conflict-parent.c9r", etag: "\"parent-v1\""))
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "flat_conflict_leaf", name: "leaf", parentId: "dir_conflict",
            isDirectory: false, syncStatus: .synced, remotePath: "/d/conflict-leaf.c9r", etag: "\"leaf-old\""))
        try fx.sync.recordTombstone(objectId: "dir_conflict", name: "conflict", remotePath: "/d/conflict-parent.c9r",
                                    baseEtag: "\"parent-v1\"", remoteConfirmed: false)
        try fx.sync.recordTombstone(objectId: "flat_conflict_leaf", name: "leaf", remotePath: "/d/conflict-leaf.c9r",
                                    baseEtag: "\"leaf-old\"", remoteConfirmed: false)
        try fx.service.enqueuePersistent(.deleteItem(fileId: "dir_conflict", remotePath: "/d/conflict-parent.c9r",
            isDirectory: true, directoryId: "dir_conflict", vaultId: vault), startProcessing: false)
        guard let deletion = try fx.service.queue.allItemsPersistent().first else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D7: missing delete")
        }
        let access = DeleteTombstoneFixtureVFS(fixture:fx)
        access.database = fx.database
        access.cryptomatorFormat = fx.provider.cryptomatorFormat
        access.isEncryptedVault = true
        access.configureStorage(client: fx.storage)
        access.activeProvider = fx.provider
        fx.service.configure(storageClient: fx.storage, vfs: access)
        fx.storage.currentETags["/d/conflict-parent.c9r"] = "\"parent-v1\""
        fx.storage.currentETags["/d/conflict-leaf.c9r"] = "\"leaf-new\""
        do {
            _ = try await fx.service.processQueueItem(deletion)
            try expect(false, "T-D7: 子孙 412 必须失败而不是无条件重试")
        } catch let error as StorageError {
            guard case .serverError(let code, _) = error, code == 412 else { throw error }
            try expect(SyncService.isConflict(error), "T-D7: 真实远端 412 保持冲突分类")
        }
        try expect(fx.storage.attemptedPaths.isEmpty && fx.storage.attemptedTags.isEmpty &&
                   fx.storage.resourceReads.contains(where: { $0.path == "/d/conflict-leaf.c9r" && $0.revision == "\"leaf-new\"" }),
                   "T-D7: 精确预检发现远端新版本，子孙与父入口均零 DELETE")
        try expect(fx.storage.deletedPaths.isEmpty && fx.storage.currentETags["/d/conflict-leaf.c9r"] == "\"leaf-new\"",
                   "T-D7: 其他客户端新版本未被删除或覆盖")
        try expect(fx.service.queue.getCount() == 1 && fx.sync.getMetadata(fileId: "dir_conflict") != nil &&
                   fx.sync.getMetadata(fileId: "flat_conflict_leaf") != nil,
                   "T-D7: 412 后持久队列与完整重试快照均保留")
        guard let handle = try fx.service.syncDatabase?.getHandle() else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D7: syncDatabase unavailable")
        }
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND remote_confirmed=1;") == 0,
                   "T-D7: 412 不把任何墓碑伪标为远端已确认")
    }

    // ── T-D8：actualDirPath 出现未知/并发对象，禁止盲递归删除并保留父入口 ──
    do {
        let vault = "d43-d8-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fx = try makeFixture(vault: vault, tmpRoot: tmpRoot.appendingPathComponent("d8"))
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "dir_unknown", name: "unknown", parentId: "ROOT",
            isDirectory: true, syncStatus: .synced, remotePath: "/d/unknown-parent.c9r", etag: "\"unknown-parent\""))
        try fx.sync.recordTombstone(objectId: "dir_unknown", name: "unknown", remotePath: "/d/unknown-parent.c9r",
                                    baseEtag: "\"unknown-parent\"", remoteConfirmed: false)
        try fx.service.enqueuePersistent(.deleteItem(fileId: "dir_unknown", remotePath: "/d/unknown-parent.c9r",
            isDirectory: true, directoryId: "dir_unknown", vaultId: vault), startProcessing: false)
        guard let deletion = try fx.service.queue.allItemsPersistent().first else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D8: missing deletion")
        }
        let access = DeleteTombstoneFixtureVFS(fixture:fx)
        access.database = fx.database
        access.cryptomatorFormat = fx.provider.cryptomatorFormat
        access.isEncryptedVault = true
        access.configureStorage(client: fx.storage)
        access.activeProvider = fx.provider
        fx.service.configure(storageClient: fx.storage, vfs: access)
        let content = try seedContentDirectory(fx, directoryId: "dir_unknown", tag: "d8")
        let concurrent = content + "/concurrent.c9r"
        fx.storage.currentETags[concurrent] = "\"concurrent\""
        fx.storage.currentETags["/d/unknown-parent.c9r"] = "\"unknown-parent\""
        guard let claimedDeletion = try fx.service.queue.claimItem(id: deletion.id) else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D8: claim missing")
        }
        do {
            _ = try await fx.service.processQueueItem(claimedDeletion)
            try expect(false, "T-D8: 未知并发对象必须阻止目录回收")
        } catch StorageError.indeterminateMutation {
            try fx.service.queue.deferDeletionProof(id: deletion.id, message: "Unknown directory member",
                                                    nextAttemptAt: Date.distantPast)
        }
        try expect(fx.storage.attemptedPaths.isEmpty && fx.storage.currentETags[concurrent] == "\"concurrent\"",
                   "T-D8: 初始枚举发现未知对象时零 DELETE，绝不盲发递归 collection DELETE")
        try expect(fx.service.queue.getCount() == 1 && fx.sync.getMetadata(fileId: "dir_unknown") != nil,
                   "T-D8: 未知对象保留持久删除队列与重试快照")
        guard let handle = try fx.service.syncDatabase?.getHandle() else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D8: syncDatabase unavailable")
        }
        try expect(try scalarInt64(handle, "SELECT remote_confirmed FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id='dir_unknown';") == 0,
                   "T-D8: 父入口与内容目录均未删，墓碑不得提前确认")
        fx.storage.currentETags.removeValue(forKey: concurrent)
        fx.storage.notFoundPaths.insert(concurrent)
        guard let awaiting = try fx.service.queue.allItemsPersistent().first else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D8: pending proof missing")
        }
        try expect(try await fx.service.proveDeletionAbsent(awaiting) == nil &&
                   fx.storage.attemptedPaths.isEmpty && fx.service.queue.getCount() == 1,
                   "T-D8: 未知对象消失仍不能重发历史 DELETE，原目录存在故继续待核验")
        for path in [content + "/dirid.c9r", content, "/d/unknown-parent.c9r"] {
            fx.storage.currentETags.removeValue(forKey: path)
            fx.storage.notFoundPaths.insert(path)
        }
        let result = try await fx.service.processQueueItem(awaiting)
        try expect(result.deleted && result.deletionProof != nil && fx.storage.attemptedPaths.isEmpty,
                   "T-D8: 所有物理位置确认缺失后只读完成，无重复 DELETE")
        _ = try fx.service.commitCompletedOperation(awaiting, result: result)
    }

    // ── T-D8b：localOnly/部分创建目录只回收自己的内容集合，不碰未确认父入口 ──
    do {
        let vault = "d43-d8b-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fx = try makeFixture(vault: vault, tmpRoot: tmpRoot.appendingPathComponent("d8b"))
        let rows = [
            FileMetadata(fileId: "dir_partial_root", name: "root", parentId: "ROOT", isDirectory: true,
                         syncStatus: .synced, remotePath: "/d/partial-root.c9r", etag: "\"partial-root\""),
            FileMetadata(fileId: "dir_local_only", name: "local", parentId: "dir_partial_root", isDirectory: true,
                         syncStatus: .localOnly, remotePath: "/d/local-only-entry.c9r")
        ]
        for row in rows {
            try fx.sync.updateMetadataPersistent(row)
            try fx.sync.recordTombstone(objectId: row.fileId, name: row.name, remotePath: row.remotePath ?? "",
                                        baseEtag: row.etag, remoteConfirmed: false)
        }
        let localContent = try seedContentDirectory(fx, directoryId: "dir_local_only", tag: "d8b-local")
        let rootContent = try seedContentDirectory(fx, directoryId: "dir_partial_root", tag: "d8b-root")
        // Even an inconsistent remote parent-looking object must not authorize a
        // localOnly unlink; only the exact partial content collection is reclaimed.
        fx.storage.currentETags["/d/local-only-entry.c9r"] = "\"must-not-delete\""
        seedEntryCollectionShell(fx, path: "/d/partial-root.c9r", tag: "partial-root")
        try fx.service.enqueuePersistent(.deleteItem(fileId: "dir_partial_root", remotePath: "/d/partial-root.c9r",
            isDirectory: true, directoryId: "dir_partial_root", vaultId: vault), startProcessing: false)
        guard let deletion = try fx.service.queue.allItemsPersistent().first else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D8b: missing deletion")
        }
        let access = DeleteTombstoneFixtureVFS(fixture:fx)
        access.database = fx.database
        access.cryptomatorFormat = fx.provider.cryptomatorFormat
        access.isEncryptedVault = true
        access.configureStorage(client: fx.storage)
        access.activeProvider = fx.provider
        fx.service.configure(storageClient: fx.storage, vfs: access)
        let result = try await fx.service.processQueueItem(deletion)
        try expect(result.deleted && fx.storage.deletedPaths == [
            localContent + "/dirid.c9r", localContent, rootContent + "/dirid.c9r", rootContent, "/d/partial-root.c9r"
        ], "T-D8b: localOnly 子目录的部分创建内容目录被回收，根目录随后完成")
        try expect(!fx.storage.attemptedPaths.contains("/d/local-only-entry.c9r") &&
                   fx.storage.currentETags["/d/local-only-entry.c9r"] == "\"must-not-delete\"",
                   "T-D8b: localOnly 父入口零 DELETE，不把部分创建误当已确认远端项")
        guard let handle = try fx.service.syncDatabase?.getHandle() else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D8b: syncDatabase unavailable")
        }
        try expect(try scalarInt64(handle, "SELECT remote_confirmed FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id='dir_local_only';") == 0,
                   "T-D8b: localOnly 墓碑保持未确认，不伪造父入口远端删除回执")
        _ = try fx.service.commitCompletedOperation(deletion, result: result)
    }

    // ── T-D8c：精确内容集合探测 404 只表示该集合缺席，不得跳过根父入口 ──
    do {
        let vault = "d43-d8c-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fx = try makeFixture(vault: vault, tmpRoot: tmpRoot.appendingPathComponent("d8c"))
        let rootPath = "/d/exact-lookup-root.c9r"
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "dir_exact_lookup", name: "root", parentId: "ROOT",
            isDirectory: true, syncStatus: .pendingDelete, remotePath: rootPath, etag: "\"exact-lookup-root\""))
        // The textual remote_path is below rootPath, but the authoritative
        // parent_id tree places this item outside the deleted directory.
        try fx.service.recordEnumeratedItems([VirtualFileItem(id: "outside_exact_lookup", name: "outside",
            isDirectory: true, size: 0, modifiedAt: Date(), parentId: "ROOT",
            remotePath: "/d/outside-exact-lookup.c9r", etag: "\"outside-exact-lookup\"")])
        try fx.service.recordEnumeratedItems([VirtualFileItem(id: "exact_lookup_path_sibling", name: "sibling",
            isDirectory: false, size: 1, modifiedAt: Date(), parentId: "outside_exact_lookup",
            remotePath: rootPath + "/outside-by-parent.c9r", etag: "\"outside-by-parent\"")])
        guard let acceptedDelete = try fx.service.commitDelete(objectId: "dir_exact_lookup", parentId: nil, name: "root",
            isDirectory: true, remotePath: rootPath, expectedBaseETag: "\"exact-lookup-root\"") else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D8c: missing accepted deletion receipt")
        }
        try fx.service.enqueuePersistent(.deleteItem(fileId: "dir_exact_lookup", remotePath: rootPath,
            isDirectory: true, directoryId: "dir_exact_lookup", vaultId: vault), startProcessing: false,
            deletionReceipt: acceptedDelete)
        guard let deletion = try fx.service.queue.allItemsPersistent().first else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D8c: missing deletion")
        }
        let access = DeleteTombstoneFixtureVFS(fixture:fx)
        access.database = fx.database
        access.cryptomatorFormat = fx.provider.cryptomatorFormat
        access.isEncryptedVault = true
        access.configureStorage(client: fx.storage)
        access.activeProvider = fx.provider
        fx.service.configure(storageClient: fx.storage, vfs: access)
        let content = try seedContentDirectory(fx, directoryId: "dir_exact_lookup", tag: "d8c")
        seedEntryCollectionShell(fx, path: rootPath, tag: "exact-lookup-root")
        // currentResource(content) enumerates this parent. Its 404 proves the
        // exact content collection is gone; it is not a receipt for rootPath.
        fx.storage.notFoundPaths.insert((content as NSString).deletingLastPathComponent)
        guard let twin = try fx.service.legacyDeleteWALTwin(for: deletion),
              twin.operationId == acceptedDelete.operationId else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D8c: exact accepted WAL missing")
        }
        let result = try await fx.service.processQueueItem(deletion)
        try expect(result.deleted && fx.storage.deletedPaths == [content + "/dirid.c9r", rootPath],
                   "T-D8c: 内容集合父级 404 后仍继续根父入口 DELETE，不由深层 404 伪完成整项")
        try expect(fx.storage.deletedTags == [nil, "\"exact-lookup-root\""] &&
                   fx.storage.basicDeleteRevisions[content+"/dirid.c9r"] == "\"d8c-dirid\"" &&
                   fx.storage.basicDeleteAbsentProofs.contains(content+"/dirid.c9r") &&
                   fx.storage.currentETags[rootPath] == nil,
                   "T-D8c: 深层 404 不跳过根条件写，dirid 强版本预检后基本删除且确认缺失")
        _ = try fx.service.withJournalCommit {
            try fx.service.commitCompletedOperation(deletion, result: result, wal: twin,
                                                     legacyItemId: deletion.id, sourceStableId: deletion.sourceStableId)
        }
        guard let handle = try fx.service.syncDatabase?.getHandle() else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D8c: syncDatabase unavailable")
        }
        try expect(try scalarText(handle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='dir_exact_lookup';") == "deleted",
                   "T-D8c: 仅在内容集合与根父入口均 DELETE/404 后推进根 v2 完成态")
        try expect(try scalarText(handle, "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='exact_lookup_path_sibling';") == "cloudOnly" &&
                   scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND object_id='exact_lookup_path_sibling';") == 0,
                   "T-D8c: 根完成提交不再以 remote_path 级联误删显式树外的同前缀兄弟")
    }

    // T-D9: delayed but NEVER sent create may be cancelled; a genuinely
    // claimed + retried create and child payload must survive refusal.
    for attempted in [false,true] {
        let vault = "d43-d9-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fx = try makeFixture(vault: vault, tmpRoot: tmpRoot.appendingPathComponent("d9-\(attempted)"))
        try fx.database.insertDirectory(id: "dir_create_root", name: "root", parentId: "ROOT",
                                        encryptedId: "dir_create_root", remotePath: "/d/create-root.c9r")
        try fx.database.insertDirectory(id: "dir_create_child", name: "child", parentId: "dir_create_root",
                                        encryptedId: "dir_create_child", remotePath: "/d/create-child.c9r")
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "dir_create_root", name: "root", parentId: "ROOT",
            isDirectory: true, syncStatus: .synced, remotePath: "/d/create-root.c9r", etag: "\"create-root\""))
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "dir_create_child", name: "child", parentId: "dir_create_root",
            isDirectory: true, syncStatus: .pendingUpload, remotePath: "/d/create-child.c9r"))
        try fx.service.recordEnumeratedItems([VirtualFileItem(id: "dir_create_root", name: "root", isDirectory: true,
            size: 0, modifiedAt: Date(), parentId: "ROOT", remotePath: "/d/create-root.c9r", etag: "\"create-root\"")])
        try fx.service.recordEnumeratedItems([VirtualFileItem(id: "dir_create_child", name: "child", isDirectory: true,
            size: 0, modifiedAt: Date(), parentId: "dir_create_root", remotePath: "/d/create-child.c9r")])
        let created = try fx.service.queue.enqueuePersistent(.encryptedCreateDirectory(directoryId: "dir_create_child",
            name: "child", parentId: "dir_create_root", remotePath: "/d/create-child.c9r", vaultId: vault), vaultId: vault)
        if attempted {
            guard try fx.service.queue.claimItem(id:created.id) != nil else {
                throw EncryptedVFSDeleteTombstoneFailure(description:"T-D9: actual create claim missing")
            }
            try fx.service.queue.recordFailure(id:created.id,message:"uncertain create response",conflict:false,
                nextAttemptAt:Date().addingTimeInterval(3600))
            let payload=tmpRoot.appendingPathComponent("d9-protected-payload")
            let bytes=Data("only accepted local child payload".utf8)
            try bytes.write(to:payload)
            let childFile="d9_pending_file"
            try fx.database.insertFile(id:childFile,name:"protected.bin",parentId:"dir_create_child",
                size:Int64(bytes.count),encryptedName:"protected",remotePath:"/d/protected.c9r")
            let stable=try fx.database.stableItemIdentifier(for:childFile)
            try fx.sync.updateMetadataPersistent(FileMetadata(fileId:childFile,name:"protected.bin",parentId:"dir_create_child",
                isDirectory:false,syncStatus:.pendingUpload,localPath:payload.path,remotePath:"/d/protected.c9r",size:Int64(bytes.count)))
            let upload=try fx.service.queue.enqueuePersistent(.encryptedUpload(fileId:childFile,fileName:"protected.bin",
                parentId:"dir_create_child",localPath:payload.path,vaultId:vault),vaultId:vault,sourceStableId:stable)
            var refused=false
            do {try await fx.provider.delete(itemId:"dir_create_root")}
            catch let error as StorageError where error.statusCode==423 {refused=true}
            catch SyncError.operationFailed {refused=true}
            let rows=try fx.service.queue.allItemsPersistent()
            try expect(refused && rows.count==2 && rows.contains(where:{$0.id==created.id && $0.retryCount>0 && $0.lastError != nil}) &&
                rows.contains(where:{$0.id==upload.id && $0.sourceStableId==stable}) &&
                fx.database.getDirectory(id:"dir_create_root") != nil && fx.database.getDirectory(id:"dir_create_child") != nil &&
                fx.database.stableItemIdentifier(for:childFile)==stable && Data(contentsOf:payload)==bytes &&
                fx.storage.attemptedPaths.isEmpty && fx.storage.createdPaths.isEmpty,
                "T-D9 attempted: uncertain create and independent accepted child payload retained, no parent deletion or network mutation")
            continue
        }
        // Force a future scheduling date without manufacturing any prior
        // dispatch, failure, retry or request evidence.
        let delay=try SQLiteStatement(db:fx.service.queue.conn.getHandle(),sql:"UPDATE sync_queue SET next_attempt_at=? WHERE id=? AND retry_count=0 AND started_at IS NULL AND last_error IS NULL;")
        delay.bindDouble(Date().addingTimeInterval(3600).timeIntervalSince1970,at:1)
        delay.bindText(created.id,at:2)
        try expect(delay.step()==SQLiteStatement.doneCode && SQLiteConnection.changesCount(on:fx.service.queue.conn.getHandle())==1 &&
            fx.service.queue.nextReadyItem()==nil,"T-D9 pristine delayed create has no dispatch/failure evidence")
        let rootContent = try seedContentDirectory(fx, directoryId: "dir_create_root", tag: "d9-root")
        seedEntryCollectionShell(fx, path: "/d/create-root.c9r", tag: "create-root")
        try await fx.provider.delete(itemId: "dir_create_root")
        let accepted = try fx.service.queue.allItemsPersistent()
        try expect(accepted.count == 1 && accepted[0].operation.fileId == "dir_create_root" && fx.storage.createdPaths.isEmpty,
                   "T-D9: only never-dispatched delayed create is cancelled; exact parent delete retained")
        let access = DeleteTombstoneFixtureVFS(fixture:fx)
        access.database = fx.database
        access.cryptomatorFormat = fx.provider.cryptomatorFormat
        access.isEncryptedVault = true
        access.configureStorage(client: fx.storage)
        access.activeProvider = fx.provider
        fx.service.configure(storageClient: fx.storage, vfs: access)
        await fx.service.processPendingOperations()
        await fx.service.processPendingOperations()
        try expect(fx.service.queue.getCount() == 0 && fx.storage.createdPaths.isEmpty,
                   "T-D9: 连续两次真实 drain 后子目录创建不复活，队列无残留")
        try expect(!fx.storage.deletedPaths.contains("/d/create-child.c9r") && fx.storage.deletedPaths.suffix(3).map({ $0 }) == [
            rootContent + "/dirid.c9r", rootContent, "/d/create-root.c9r"
        ], "T-D9: 未创建子父入口不发 DELETE，根 actualDirPath 与父入口仍精确回收")
        fx.service.archiveConfirmedTombstones()
        guard let handle = try fx.service.syncDatabase?.getHandle() else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D9: syncDatabase unavailable")
        }
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND sync_status='pendingDelete';") == 0 &&
                   scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)' AND remote_confirmed=1;") == 0,
                   "T-D9: create 防复活后的 v2 删除完成态可归档，无 pendingDelete/confirmed 墓碑残留")
    }

    // T-D10: actual OFF provider rejects a parent deletion over an accepted
    // pending MOVE; after move settles, parent deletion may proceed. A forced
    // historical queue overlap remains a separate fail-closed negative case.
    for (inFlight,forcedHistorical) in [(false,false),(true,false),(true,true)] {
        let label = forcedHistorical ? "historical overlap" : (inFlight ? "in flight":"backoff")
        let vault = "d43-d10-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at:CloudDrivePaths.vaultDirectory(for:vault)) }
        let fx=try makeFixture(vault:vault,tmpRoot:tmpRoot.appendingPathComponent(vault))
        let format=fx.provider.cryptomatorFormat
        let rootID="dir_move_root",leafID="flat_move_leaf"
        let rootEntry=try format.getDirectoryRemotePath(name:"root",parentDirId:format.dirIdData(from:"ROOT")).remotePath
        let source=try format.getFileRemotePath(name:"leaf",parentDirId:format.dirIdData(from:rootID)).remotePath
        let target=try format.getFileRemotePath(name:"moved-outside",parentDirId:format.dirIdData(from:"ROOT")).remotePath
        try fx.database.insertDirectory(id:rootID,name:"root",parentId:"ROOT",encryptedId:rootID,remotePath:rootEntry)
        try fx.database.insertFile(id:leafID,name:"leaf",parentId:rootID,size:1,encryptedName:"leaf",remotePath:source)
        let stable=try fx.database.stableItemIdentifier(for:leafID)
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId:rootID,name:"root",parentId:"ROOT",isDirectory:true,
            syncStatus:.synced,remotePath:rootEntry,etag:"\"move-root\""))
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId:leafID,name:"leaf",parentId:rootID,isDirectory:false,
            syncStatus:.synced,remotePath:source,etag:"\"move-leaf\""))
        let rootContent=try seedContentDirectory(fx,directoryId:rootID,tag:"d10")
        seedEntryCollectionShell(fx,path:rootEntry,tag:"move-root")
        fx.storage.currentETags[source]="\"move-leaf\""
        let move=try fx.service.queue.enqueuePersistent(.move(itemId:leafID,sourceRemotePath:source,targetRemotePath:target),
            expectedETag:"\"move-leaf\"",vaultId:vault,sourceStableId:stable)
        if inFlight {try fx.service.queue.touchStartedAt(id:move.id)}
        else {try fx.service.queue.recordFailure(id:move.id,message:"injected move backoff",conflict:false,nextAttemptAt:Date().addingTimeInterval(3600))}
        let access=DeleteTombstoneFixtureVFS(fixture:fx)
        access.database=fx.database
        access.cryptomatorFormat=format
        access.isEncryptedVault=true
        access.configureStorage(client:fx.storage)
        access.activeProvider=fx.provider
        fx.service.configure(storageClient:fx.storage,vfs:access)
        if forcedHistorical {
            // Old externally restored queue state was never a safe admission.
            try fx.service.recordTombstone(objectId:rootID,name:"root",remotePath:rootEntry,baseEtag:"\"move-root\"",remoteConfirmed:false)
            try fx.service.enqueuePersistent(.deleteItem(fileId:rootID,remotePath:rootEntry,isDirectory:true,directoryId:rootID,vaultId:vault),startProcessing:false)
            guard let deletion=try fx.service.queue.itemsForFilePersistent(fileId:rootID).first else {
                throw EncryptedVFSDeleteTombstoneFailure(description:"T-D10 historical missing delete")
            }
            var deletionHeld=false,moveHeld=false
            do {_=try await fx.service.processQueueItem(deletion)}
            catch SyncError.operationFailed {deletionHeld=true}
            do {_=try await fx.service.processQueueItem(move)}
            catch let error as StorageError where error.statusCode==423 {moveHeld=true}
            try expect(deletionHeld && moveHeld && fx.storage.attemptedPaths.isEmpty && fx.storage.movedSources.isEmpty &&
                fx.service.queue.getCount()==2 && fx.storage.currentETags[source]=="\"move-leaf\"",
                "T-D10 historical overlap: both unknown intents retained, no mutation through blocked ancestor")
            continue
        }
        var refused=false
        do {try await fx.provider.delete(itemId:rootID)}
        catch SyncError.operationFailed {refused=true}
        catch let error as StorageError where error.statusCode==423 {refused=true}
        try expect(refused && fx.service.queue.getCount()==1 && fx.storage.attemptedPaths.isEmpty &&
            fx.storage.movedSources.isEmpty && fx.database.getDirectory(id:rootID) != nil &&
            fx.sync.getMetadata(fileId:rootID)?.syncStatus == .synced &&
            fx.storage.currentETags[source]=="\"move-leaf\"",
            "T-D10 \(label): actual provider blocks parent delete while child MOVE is unresolved")
        // Old accepted MOVE now settles under its still-live canonical parent.
        let moveResult=try await fx.service.processQueueItem(move)
        try expect(fx.storage.movedSources==[source] && fx.storage.movedTargets==[target] &&
            fx.storage.movedTags==["\"move-leaf\""] && fx.storage.currentETags[source]==nil &&
            fx.storage.currentETags[target]=="\"move-leaf\"",
            "T-D10 \(label): exact conditional MOVE transfers source to canonical target")
        try fx.database.insertFile(id:leafID,name:"moved-outside",parentId:"ROOT",size:1,encryptedName:"moved-outside",remotePath:target)
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId:leafID,name:"moved-outside",parentId:"ROOT",isDirectory:false,
            syncStatus:.synced,remotePath:target,etag:"\"move-leaf\"",remoteETag:"\"move-leaf\""))
        _=try fx.service.commitCompletedOperation(move,result:moveResult,sourceStableId:stable)
        try expect(try fx.database.stableItemIdentifier(for:leafID)==stable && fx.service.queue.getCount()==0,
            "T-D10: moved child retains isolated stable identity after exact receipt")
        try await fx.provider.delete(itemId:rootID)
        guard let deletion=try fx.service.queue.itemsForFilePersistent(fileId:rootID).first,
              let twin=try fx.service.legacyDeleteWALTwin(for:deletion) else {
            throw EncryptedVFSDeleteTombstoneFailure(description:"T-D10: real provider deletion missing exact receipt")
        }
        let result=try await fx.service.processQueueItem(deletion)
        _=try fx.service.withJournalCommit {
            try fx.service.commitCompletedOperation(deletion,result:result,wal:twin,legacyItemId:deletion.id,sourceStableId:deletion.sourceStableId)
        }
        try expect(result.deleted && fx.storage.deletedPaths==[rootContent+"/dirid.c9r",rootContent,rootEntry],
            "T-D10: move-out completed before real parent acceptance; former tree alone removed")
        try expect(!fx.storage.attemptedPaths.contains(target) && fx.storage.currentETags[target]=="\"move-leaf\"" &&
            fx.sync.getMetadata(fileId:leafID)?.parentId=="ROOT" && fx.database.stableItemIdentifier(for:leafID)==stable &&
            fx.service.queue.getCount()==0,"T-D10: moved-out data, owner and metadata preserved")
    }

    // ── T-D11a：缓存按持久 parent_id 的精确文件 ID 清理，扁平和前缀兄弟不混淆 ──
    do {
        let vault = "d43-d11a-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fx = try makeFixture(vault: vault, tmpRoot: tmpRoot.appendingPathComponent("d11a"))
        try fx.database.insertDirectory(id: "cache_root", name: "root", parentId: "ROOT",
                                        encryptedId: "cache_root", remotePath: "/d/cache-root.c9r")
        try fx.database.insertFile(id: "flat_cache_leaf", name: "leaf", parentId: "cache_root",
                                   size: 4, encryptedName: "leaf", remotePath: "/d/cache-leaf.c9r")
        for row in [
            FileMetadata(fileId: "cache_root", name: "root", parentId: "ROOT", isDirectory: true,
                         syncStatus: .synced, remotePath: "/d/cache-root.c9r", etag: "\"cache-root\""),
            FileMetadata(fileId: "flat_cache_leaf", name: "leaf", parentId: "cache_root", isDirectory: false,
                         syncStatus: .synced, remotePath: "/d/cache-leaf.c9r", etag: "\"cache-leaf\""),
            FileMetadata(fileId: "cache_root/not-a-child", name: "sibling", parentId: "ROOT", isDirectory: false,
                         syncStatus: .synced, remotePath: "/d/cache-sibling.c9r", etag: "\"cache-sibling\"")
        ] { try fx.sync.updateMetadataPersistent(row) }
        try fx.cache.cacheFile(fileId: "flat_cache_leaf", data: Data("leaf".utf8))
        try fx.cache.cacheFile(fileId: "cache_root/not-a-child", data: Data("sibling".utf8))
        try await fx.provider.delete(itemId: "cache_root")
        try expect(!fx.cache.isCached(fileId: "flat_cache_leaf") && fx.cache.isCached(fileId: "cache_root/not-a-child"),
                   "T-D11a: 精确清除扁平子孙缓存，同文本前缀兄弟缓存不受影响")
        try expect(fx.storage.deletedPaths.isEmpty && fx.service.queue.getCount() == 1,
                   "T-D11a: 持久删除接受后精确缓存已清理，远端仍只由持久 worker 修改")
    }

    // ── T-D11b：活跃缓存租约拒绝必须在删除接受前上抛，不得吞错伪成功 ──
    do {
        let vault = "d43-d11b-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fx = try makeFixture(vault: vault, tmpRoot: tmpRoot.appendingPathComponent("d11b"))
        try fx.database.insertDirectory(id: "lease_root", name: "root", parentId: "ROOT",
                                        encryptedId: "lease_root", remotePath: "/d/lease-root.c9r")
        try fx.database.insertFile(id: "flat_lease_leaf", name: "leaf", parentId: "lease_root",
                                   size: 4, encryptedName: "leaf", remotePath: "/d/lease-leaf.c9r")
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "lease_root", name: "root", parentId: "ROOT",
            isDirectory: true, syncStatus: .synced, remotePath: "/d/lease-root.c9r", etag: "\"lease-root\""))
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "flat_lease_leaf", name: "leaf", parentId: "lease_root",
            isDirectory: false, syncStatus: .synced, remotePath: "/d/lease-leaf.c9r", etag: "\"lease-leaf\""))
        try fx.cache.cacheFile(fileId: "flat_lease_leaf", data: Data("leaf".utf8))
        fx.cache.beginAccess(fileId: "flat_lease_leaf")
        defer { fx.cache.endAccess(fileId: "flat_lease_leaf") }
        do {
            try await fx.provider.delete(itemId: "lease_root")
            try expect(false, "T-D11b: 活跃租约下删除必须失败而不是吞掉缓存错误")
        } catch {
            // The explicit-delete lease surfaces fileWriteNoPermission unchanged.
        }
        try expect(fx.cache.isCached(fileId: "flat_lease_leaf") && (try? fx.database.getDirectory(id: "lease_root")) != nil,
                   "T-D11b: 租约拒绝后活跃字节与 VFS 目录索引均原样保留")
        try expect(fx.service.queue.getCount() == 0 && fx.storage.deletedPaths.isEmpty,
                   "T-D11b: 失败发生在持久删除意图和远端写之前，无队列/远端假象")
        guard let handle = try fx.service.syncDatabase?.getHandle() else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D11b: syncDatabase unavailable")
        }
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)';") == 0 &&
                   scalarInt64(handle, "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)';") == 0,
                   "T-D11b: 租约失败不提前写墓碑或 pendingDelete 元数据")
    }

    // ── T-D11c：cached pendingUpload 可显式删除，普通驱逐仍拒绝 dirty ──
    do {
        let vault = "d43-d11c-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fixtureRoot = tmpRoot.appendingPathComponent("d11c")
        let fx = try makeFixture(vault: vault, tmpRoot: fixtureRoot)
        let source = fixtureRoot.appendingPathComponent("pending-source.bin")
        try FileManager.default.createDirectory(at: fixtureRoot, withIntermediateDirectories: true)
        try Data("pending-unique-bytes".utf8).write(to: source)
        try fx.database.insertFile(id: "pending_cached", name: "pending", parentId: "ROOT",
                                   size: 20, encryptedName: "pending", remotePath: "/d/pending-cached.c9r")
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "pending_cached", name: "pending", parentId: "ROOT",
            isDirectory: false, syncStatus: .pendingUpload, localPath: source.path,
            remotePath: "/d/pending-cached.c9r", etag: "\"pending-cached\""))
        try fx.cache.cacheFile(fileId: "pending_cached", from: source)
        _ = try fx.service.queue.enqueuePersistent(.encryptedUpload(fileId: "pending_cached", fileName: "pending",
            parentId: "ROOT", localPath: source.path, vaultId: vault), vaultId: vault)

        var evictionRefused = false
        do { try fx.cache.evictFile(fileId: "pending_cached") }
        catch { evictionRefused = true }
        try expect(evictionRefused && fx.cache.isCached(fileId: "pending_cached") &&
                   fx.sync.getMetadata(fileId: "pending_cached")?.syncStatus == .pendingUpload,
                   "T-D11c: 普通 secure eviction 仍拒绝 pending/dirty，显式删除通道未削弱 EVICT-01")

        try await fx.provider.delete(itemId: "pending_cached")
        let queued = try fx.service.queue.allItemsPersistent()
        try expect(queued.count == 1 && queued.allSatisfy({
            if case .deleteItem = $0.operation { return true }
            return false
        }), "T-D11c: cached pendingUpload 显式删除被接受，未开始上传取消后仅余持久 delete")
        let metadata = fx.sync.getMetadata(fileId: "pending_cached")
        try expect(metadata?.syncStatus == .pendingDelete && metadata?.localPath == source.path,
                   "T-D11c: 删除 metadata 直接为 pendingDelete，未先伪写 cloudOnly，localPath 未被驱逐回写清空")
        try expect(!fx.cache.isCached(fileId: "pending_cached") &&
                   !FileManager.default.fileExists(atPath: fx.cache.localPath(for: "pending_cached").path) &&
                   FileManager.default.fileExists(atPath: source.path) && (try? fx.database.getFile(id: "pending_cached")) == nil,
                   "T-D11c: 精确缓存字节物理删除且 VFS 已接受删除，独立源 payload 不被缓存 API 误删")
    }

    // ── T-D11d：conflict/dirty 子孙不因驱逐保护而误拒目录显式删除 ──
    do {
        let vault = "d43-d11d-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fx = try makeFixture(vault: vault, tmpRoot: tmpRoot.appendingPathComponent("d11d"))
        try fx.database.insertDirectory(id: "conflict_cache_root", name: "root", parentId: "ROOT",
                                        encryptedId: "conflict_cache_root", remotePath: "/d/conflict-cache-root.c9r")
        try fx.database.insertFile(id: "conflict_cache_leaf", name: "leaf", parentId: "conflict_cache_root",
                                   size: 8, encryptedName: "leaf", remotePath: "/d/conflict-cache-leaf.c9r")
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "conflict_cache_root", name: "root", parentId: "ROOT",
            isDirectory: true, syncStatus: .synced, remotePath: "/d/conflict-cache-root.c9r", etag: "\"conflict-cache-root\""))
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "conflict_cache_leaf", name: "leaf", parentId: "conflict_cache_root",
            isDirectory: false, syncStatus: .conflict, remotePath: "/d/conflict-cache-leaf.c9r", etag: "\"conflict-cache-leaf\""))
        try fx.cache.cacheFile(fileId: "conflict_cache_leaf", data: Data("conflict".utf8))

        try await fx.provider.delete(itemId: "conflict_cache_root")
        try expect(!fx.cache.isCached(fileId: "conflict_cache_leaf") && fx.service.queue.getCount() == 1 &&
                   (try? fx.database.getDirectory(id: "conflict_cache_root")) == nil,
                   "T-D11d: cached conflict 子孙不再触发挥驱逐保护，目录删除接受且缓存物理清理")
        try expect(fx.sync.getMetadata(fileId: "conflict_cache_root")?.syncStatus == .pendingDelete &&
                   fx.sync.getMetadata(fileId: "conflict_cache_leaf")?.syncStatus == .conflict,
                   "T-D11d: 根进入 pendingDelete，子孙 conflict 未被缓存通道伪改写为 cloudOnly")
    }

    // ── T-D11e：clean cached 显式删除专用入口不经过 cloudOnly / localPath=nil ──
    do {
        let vault = "d43-d11e-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fixtureRoot = tmpRoot.appendingPathComponent("d11e")
        let fx = try makeFixture(vault: vault, tmpRoot: fixtureRoot)
        let source = fixtureRoot.appendingPathComponent("clean-source.bin")
        try FileManager.default.createDirectory(at: fixtureRoot, withIntermediateDirectories: true)
        try Data("clean".utf8).write(to: source)
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "clean_cached", name: "clean", parentId: "ROOT",
            isDirectory: false, syncStatus: .synced, localPath: source.path,
            remotePath: "/d/clean-cached.c9r", etag: "\"clean-cached\""))
        try fx.cache.cacheFile(fileId: "clean_cached", from: source)
        try fx.cache.removeCachedFilesForExplicitDelete(fileIds: ["clean_cached"]) {}
        let metadata = try fx.sync.getMetadataPersistent(fileId: "clean_cached")
        try expect(!fx.cache.isCached(fileId: "clean_cached") && metadata?.syncStatus == .synced &&
                   metadata?.localPath == source.path,
                   "T-D11e: clean cached 显式删除跳过 markEvictedIfClean，synced/localPath 完全不经过 cloudOnly/nil")
    }

    // ── T-D11f：clean cache + v2 pending move 拒绝时所有用户状态零副作用 ──
    do {
        let vault = "d43-d11f-\(UUID().uuidString)"
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fixtureRoot = tmpRoot.appendingPathComponent("d11f")
        let fx = try makeFixture(vault: vault, tmpRoot: fixtureRoot)
        let source = fixtureRoot.appendingPathComponent("move-source.bin")
        try FileManager.default.createDirectory(at: fixtureRoot, withIntermediateDirectories: true)
        try Data("move-clean".utf8).write(to: source)
        try fx.database.insertFile(id: "move_cached", name: "move", parentId: "ROOT",
                                   size: 10, encryptedName: "move", remotePath: "/d/move-cached.c9r")
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: "move_cached", name: "move", parentId: "ROOT",
            isDirectory: false, syncStatus: .synced, localPath: source.path,
            remotePath: "/d/move-cached.c9r", etag: "\"move-cached\""))
        try fx.service.recordEnumeratedItems([VirtualFileItem(id: "move_cached", name: "move", isDirectory: false,
            size: 10, modifiedAt: Date(), parentId: "ROOT", remotePath: "/d/move-cached.c9r", etag: "\"move-cached\"")])
        _ = try fx.service.commitMove(oldObjectId: "move_cached", newObjectId: "move_cached_new", parentId: nil,
            name: "move", isDirectory: false, sourcePath: "/d/move-cached.c9r", targetPath: "/d/move-cached-new.c9r",
            expectedBaseETag: "\"move-cached\"", confirmed: false)
        try fx.cache.cacheFile(fileId: "move_cached", from: source)

        var blocked = false
        do { try await fx.provider.delete(itemId: "move_cached") }
        catch is DeleteBlockedByPendingMoveError { blocked = true }
        try expect(blocked, "T-D11f: v2 pending move 在持久接受与缓存删除前明确拒绝")
        let metadata = try fx.sync.getMetadataPersistent(fileId: "move_cached")
        try expect(fx.cache.isCached(fileId: "move_cached") && metadata?.syncStatus == .synced &&
                   metadata?.localPath == source.path && FileManager.default.fileExists(atPath: source.path),
                   "T-D11f: move 拒绝后缓存字节、synced 与 localPath 完全不变，无 cloudOnly 中间态")
        try expect(fx.service.queue.getCount() == 0 && (try? fx.database.getFile(id: "move_cached")) != nil,
                   "T-D11f: move 拒绝后 legacy 写队列与 VFS 文件完全不变")
        guard let handle = try fx.service.syncDatabase?.getHandle() else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "T-D11f: syncDatabase unavailable")
        }
        try expect(try scalarInt64(handle, "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault)';") == 0 &&
                   scalarInt64(handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='delete';") == 0 &&
                   scalarText(handle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='move';") == "committed",
                   "T-D11f: v2 move 屏障事务完整回滚，无墓碑/delete，原 move 仍 committed")
    }

    // ── DEF-066 检测器：加密 vault 删文件 directoryId=nil 必须走 format.deleteItem ──
    //   接线：@testable import 直设 VirtualFileSystem 内部成员 cryptomatorFormat+isEncryptedVault
    //   （镜像 EncryptedCreation:129/159 生产装配），免 unlockVault DB/keychain/masterkey 文件重副作用
    //   （CryptomatorInteropRegression:22 先例证 unlockVault 不适合离线测试）。d66 键空间隔离（learnings #60）。
    //   T-C1 长名（>220）→ .c9s/contents.c9r 形态 → 整删 .c9s wrapper（非 contents.c9r 单文件）
    //   T-C2 长名条目的 contents.c9r 版本只用于它自己，绝不当集合 If-Match（RFC 4918 §9.6.1）
    //   T-C3 短名（≤220）→ .c9r 形态 → targetPath 不变 + 裸 expectedETag（控制组）
    do {
        let d66Storage = DeleteTombstoneStorage()
        let d66Key = try VFSEncryption().generateMasterKey().0
        let d66Format = CryptomatorFormat(masterkey: d66Key, storageClient: d66Storage, basePath: "/dav")
        let d66vfs = VirtualFileSystem()
        d66vfs.configureStorage(client: d66Storage)
        d66vfs.cryptomatorFormat = d66Format
        d66vfs.isEncryptedVault = true
        // 长名文件（超 shorteningThreshold=220）→ .c9s/contents.c9r 形态（CryptomatorFormat:119-122）
        let longName = String(repeating: "x", count: 240)
        let (longRemotePath, isLong, longEncryptedName, longWrapper) = try d66Format.getFileRemotePath(name:longName,parentDirId:Data())
        try expect(isLong,"DEF-066 T-C0: long name uses shortened wrapper")
        guard let wrapper=longWrapper else {
            throw EncryptedVFSDeleteTombstoneFailure(description:"T-C1: missing .c9s wrapper")
        }
        func seedWrapper(_ wrapper:String,_ encryptedName:String) {
            d66Storage.directoryPaths.insert(wrapper)
            d66Storage.currentETags[wrapper]="\"wrapper-not-a-content-tag\""
            d66Storage.currentETags[wrapper+"/name.c9s"]="\"d66-long-name\""
            d66Storage.currentETags[wrapper+"/contents.c9r"]="\"d66-long-content\""
            d66Storage.fileBytes[wrapper+"/name.c9s"]=Data(encryptedName.utf8)
        }
        seedWrapper(wrapper,longEncryptedName)
        // The accepted baseline refers to the exact content, not the wrapper.
        var staleRejected=false
        do {try await d66vfs.deleteRemoteItem(remotePath:longRemotePath,directoryId:nil,expectedETag:"\"stale-content\"")}
        catch let error as StorageError where error.statusCode==412 {staleRejected=true}
        try expect(staleRejected && d66Storage.attemptedPaths.isEmpty &&
            d66Storage.currentETags[wrapper+"/name.c9s"] != nil && d66Storage.currentETags[longRemotePath] != nil,
            "T-C1 stale revision: zero writes; content and sidecar preserved")
        try await d66vfs.deleteRemoteItem(remotePath:longRemotePath,directoryId:nil,expectedETag:"\"d66-long-content\"")
        try expect(d66Storage.deletedPaths==[wrapper+"/contents.c9r",wrapper+"/name.c9s",wrapper],
            "T-C1: exact contents DELETE first, then sidecar and proven-empty wrapper")
        try expect(d66Storage.deletedTags==[nil,nil,nil] &&
            d66Storage.basicDeleteRevisions==[wrapper+"/contents.c9r":"\"d66-long-content\"",wrapper+"/name.c9s":"\"d66-long-name\""] &&
            d66Storage.basicDeleteAbsentProofs==Set([wrapper+"/contents.c9r",wrapper+"/name.c9s"]),
            "T-C2: both members require own exact version and verified absence, rmdir not recursive DELETE")
        // Separate uncertain contents fixture: never reissue a failed content
        // deletion merely because a newer read sees the same name.
        let (uncertainPath,uncertainLong,uncertainEncrypted,uncertainWrapper)=try d66Format.getFileRemotePath(
            name:String(repeating:"y",count:240),parentDirId:Data())
        guard uncertainLong,let uncertainWrapper else {throw EncryptedVFSDeleteTombstoneFailure(description:"uncertain fixture layout")}
        seedWrapper(uncertainWrapper,uncertainEncrypted)
        d66Storage.transientFailurePaths.insert(uncertainPath)
        let beforeFailure=d66Storage.attemptedPaths,deletedBefore=d66Storage.deletedPaths
        var held=false
        do {try await d66vfs.deleteRemoteItem(remotePath:uncertainPath,directoryId:nil,expectedETag:"\"d66-long-content\"")}
        catch StorageError.indeterminateMutation {held=true}
        try expect(held && d66Storage.attemptedPaths==beforeFailure+[uncertainPath] &&
            d66Storage.deletedPaths==deletedBefore && d66Storage.currentETags[uncertainPath] != nil &&
            d66Storage.currentETags[uncertainWrapper+"/name.c9s"] != nil && d66Storage.directoryPaths.contains(uncertainWrapper),
            "T-C2 uncertainty: only original version-preflight contents request; sidecar/collection preserved")
        // 短名控制（≤220）→ .c9r 形态，targetPath 不变
        let (shortRemotePath, isShort, _, _) = try d66Format.getFileRemotePath(name: "short.txt", parentDirId: Data())
        try expect(!isShort, "DEF-066 T-C0s: 短名（≤220）不触发 shortening（.c9r 形态）")
        d66Storage.currentETags[shortRemotePath]="\"d66-short-baseline\""
        d66Storage.fileBytes[shortRemotePath]=Data([1])
        let shortTagBefore = d66Storage.deletedTags.count
        try await d66vfs.deleteRemoteItem(remotePath: shortRemotePath, directoryId: nil, expectedETag: "\"d66-short-baseline\"")
        try expect(d66Storage.deletedPaths.last == shortRemotePath,
                   "T-C3: 加密短名文件删除 deletedPaths.last==remotePath（targetPath 不变，非 shortenedParent）")
        try expect(d66Storage.deletedTags.count == shortTagBefore + 1 && d66Storage.deletedTags.last == .some(nil) &&
                   d66Storage.basicDeleteRevisions[shortRemotePath]=="\"d66-short-baseline\"" &&
                   d66Storage.basicDeleteAbsentProofs.contains(shortRemotePath),
                   "T-C3-tag: 加密短名文件基本删除必须独立比对强版本且确认不存在")
    }

    print("✅ Encrypted VFS Delete Tombstone regressions passed (\(checks) checks)")
}


func runInterruptedAcceptedShortenedDeleteConflictRegression() async throws {
    for valid in [true, false] {
        let vault = "shortened-conflict-" + UUID().uuidString
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(vault)
        defer { try? FileManager.default.removeItem(at: root); try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        let fx = try makeFixture(vault: vault, tmpRoot: root)
        let format = fx.provider.cryptomatorFormat, name = String(repeating: "a", count: 180)+".txt"
        let destination = try format.getFileRemotePath(name: name, parentDirId: Data())
        guard let wrapper = destination.shortenedDirPath else { throw EncryptedVFSDeleteTombstoneFailure(description: "Long fixture not shortened") }
        let path = destination.remotePath, object = "file_"+destination.encName, old = "\"old\"", new = "\"new\""
        _ = try seedContentDirectory(fx, directoryId: "ROOT", tag: "root")
        seedEntryCollectionShell(fx, path: wrapper, tag: "wrapper")
        fx.storage.currentETags[path] = new; fx.storage.fileBytes[path] = Data(repeating: 7, count: 129)
        fx.storage.currentETags[wrapper+"/name.c9s"] = "\"name\""
        fx.storage.fileBytes[wrapper+"/name.c9s"] = Data((valid ? destination.encName : "invalid-name").utf8)
        try fx.database.insertFile(id: object, name: name, parentId: "ROOT", size: 33, encryptedName: name, remotePath: path)
        let stable = try fx.database.stableItemIdentifier(for: object)
        try fx.sync.updateMetadataPersistent(FileMetadata(fileId: object, name: name, parentId: "ROOT", isDirectory: false,
            syncStatus: .synced, remotePath: path, etag: old))
        try fx.service.recordEnumeratedItems([VirtualFileItem(id: object, name: name, isDirectory: false, size: 33,
            modifiedAt: Date(), parentId: "ROOT", remotePath: path, etag: old)])
        let access = DeleteTombstoneFixtureVFS(fixture: fx)
        access.database = fx.database; access.cryptomatorFormat = format; access.isEncryptedVault = true
        access.configureStorage(client: fx.storage); access.activeProvider = fx.provider
        fx.service.configure(storageClient: fx.storage, vfs: access)
        _ = try fx.service.acceptQueuedFileDeletion(objectId: object, stableId: stable, parentId: "ROOT", name: name,
            canonicalRemotePath: path, baseETag: old)
        guard let item = try fx.service.queue.allItemsPersistent().first,
              let intent = try fx.service.acceptedFileDeletion(item: item),
              try fx.service.legacyTimelineCanClaim(item), let claimed = try fx.service.queue.claimItem(id: item.id, expected: item) else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "No exact shortened deletion intent")
        }
        try fx.service.markLegacyTimelineAttempted(claimed)
        let baseline = fx.storage.fileBytes
        var blocked = false
        do { try await fx.service.resumeShortenedDeletionIfJournaled(claimed) }
        catch is InterruptedOrdinaryDeleteBlocked { blocked = true }
        catch { if valid { throw error } }
        guard blocked == valid && fx.storage.attemptedPaths.isEmpty && fx.storage.fileBytes == baseline else {
            throw EncryptedVFSDeleteTombstoneFailure(description: "Shortened conflict classification must be read-only and require authentic complete wrapper")
        }
        if valid {
            await fx.service.recoverFileDeleteRevisionConflicts()
            let receipt = try fx.sync.providerDeletionReceipt(stableId: stable, operationId: intent.operationId)
            let visible = try fx.database.listChildren(parentId: "ROOT").filter { $0.name == name }
            guard receipt?.state == "cancelled", receipt?.errorCode == "delete-conflict-restored", visible.count == 1,
                  try fx.database.stableItemIdentifier(for: visible[0].id) != stable,
                  try fx.sync.getMetadataPersistent(fileId: visible[0].id)?.syncStatus == .cloudOnly,
                  try fx.service.queue.allItemsPersistent().isEmpty,
                  fx.storage.attemptedPaths.isEmpty else { throw EncryptedVFSDeleteTombstoneFailure(description: "Valid current shortened file did not return as a fresh cloud-only identity") }
        }
    }
    print("SHORTENED CONFLICT RESTORE PASS authentic current wrapper restored, malformed wrapper safely paused")
}


func runDirectoryRestoreOverlayReleaseRegression() throws {
    let vid = "directory-release-" + UUID().uuidString
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(vid)
    defer { try? FileManager.default.removeItem(at: tmp) }
    let db = VFSDatabase(vaultId: vid, directory: tmp)
    try db.initialize(vaultId: vid, basePath: "/fixture")
    let dir = UUID().uuidString, path = "/fixture/folder.c9r"
    let stable = "fp_" + UUID().uuidString
    _ = try db.insertDirectoryCreateAcceptance(id: dir, name: "folder", parentId: "ROOT", remotePath: path,
        modifiedAt: Date(), expectedStableId: stable, token: UUID().uuidString, priorDeleteToken: nil)
    let entry = AcceptedDirectoryDeleteEntry(objectId: dir, stableId: stable, parentId: "ROOT", name: "folder", isDirectory: true, entryPath: path, contentDirectoryPath: "/fixture/contents", acceptedETag: nil)
    let snapshot = AcceptedDirectoryDeleteSnapshot(vaultId: vid, root: entry, children: [], snapshotComplete: true)
    let token = UUID().uuidString
    try db.hideDirectoryDeleteTree(snapshot, token: token)
    try db.retireHiddenDirectoryDeleteTree(snapshot, token: token)
    try db.releaseRestoredDirectoryDeleteTree(snapshot, token: token)
    try db.insertDirectory(id: dir, name: "folder", parentId: "ROOT", encryptedId: dir, remotePath: path)
    let newStable = try db.stableItemIdentifier(for: dir)
    try db.releaseRestoredDirectoryDeleteTree(snapshot, token: token) // replay after new online publication
    guard newStable != stable, try db.stableItemIdentifier(for: dir) == newStable,
          try !db.isHiddenDirectoryDeleteEntry(dir), try db.getDirectory(id: dir) != nil else {
        throw EncryptedVFSDeleteTombstoneFailure(description: "Restored same UUID must get new stable identity, old release replay must not touch it")
    }
    print("DIRECTORY RESTORE OVERLAY RELEASE PASS fresh identity and idempotent replay")
}
