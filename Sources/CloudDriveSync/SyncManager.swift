//
//  SyncManager.swift
//  CloudDriveSync
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  文件同步管理器 - 向后兼容门面，委托至 SyncService
//

import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSystem
import Network

/// 文件同步管理器 (兼容旧 API 的门面)
public class SyncManager {
    public static let shared = SyncManager()
    private static let registryLock = NSLock()
    private static var scopedManagers: [String: SyncManager] = [:]

    /// Constructing a service performs migrations and journal recovery. Scanning
    /// must never launch that process as a side effect.
    public static func existingForDiagnostics(_ vaultId: String) -> SyncManager? {
        registryLock.withLock { scopedManagers[vaultId] }
    }

    public static func forVault(_ vaultId: String) -> SyncManager {
        registryLock.lock()
        defer { registryLock.unlock() }
        if let manager = scopedManagers[vaultId] { return manager }
        let manager = SyncManager(service: SyncService(vaultId: vaultId))
        scopedManagers[vaultId] = manager
        return manager
    }

    public var vaultId: String? { service.vaultId }
    public var diagnosticVFSDirectory: URL? { service.syncDatabase?.dbPath.deletingLastPathComponent() }
    
    let service: SyncService
    
    public var activeVFS: (any SyncVaultAccess)? {
        get { service.activeVFS }
        set { service.activeVFS = newValue }
    }
    
    public init(service: SyncService = SyncService.shared) {
        self.service = service
    }
    
    public func acceptSavePersistent(metadata: FileMetadata, operation: SyncOperation?, expectedETag: String? = nil, sourceStableId: String? = nil, validation: () throws -> Void) throws {
        try service.acceptSavePersistent(metadata: metadata, operation: operation, expectedETag: expectedETag, sourceStableId: sourceStableId, validation: validation)
    }

    /// Fast rejection for callers that have not yet staged destination bytes.
    /// Acceptance still revalidates its context and remains the only commit.
    public func requireCreateAcceptanceContext(vaultId: String) throws {
        guard service.vaultId == vaultId, service.syncDatabase != nil,
              service.activeVFS?.vaultId == vaultId else {
            throw SyncError.operationFailed("Create acceptance is waiting for its vault")
        }
    }

    public func acceptCreatedFile(payloadURL: URL, objectId: String, parentId: String,
                                  name: String, remotePath: String, size: Int64,
                                  acceptedModifiedAt: Date, isExcluded: Bool) throws -> CreatedFileAcceptance {
        try service.acceptCreatedFile(
            payloadURL: payloadURL, objectId: objectId, parentId: parentId,
            name: name, remotePath: remotePath, size: size,
            acceptedModifiedAt: acceptedModifiedAt, isExcluded: isExcluded)
    }

    public func matchesConfirmedLocalGeneration(_ token: String, metadata: FileMetadata, stableID: String) throws -> Bool {
        try service.matchesConfirmedLocalGeneration(token, metadata: metadata, stableID: stableID)
    }

    public func withJournalCommit<Result>(_ action: () throws -> Result, file:String = #fileID, line:Int = #line) throws -> Result {
        try service.withJournalCommit(action,file:file,line:line)
    }

    /// Fast presentation reads must not wait on or replay the sync journal.
    /// On contention Finder retains its existing namespace and can retry.
    public func withDirectoryPresentationRead<Result>(_ action: () throws -> Result) throws -> Result {
        try service.withCommitLease(nonBlocking: true, unavailableError: DirectoryPresentationReadError.busy, action)
    }

    public func releaseLocalOnlyCreatePayload(objectId: String) throws {
        try service.releaseLocalOnlyCreatePayload(objectId: objectId)
    }

    public func relocateLocalOnlyCreatePayload(oldObjectId: String, newObjectId: String,
                                               newName: String, newParentId: String,
                                               newTargetPath: String) throws {
        try service.relocateLocalOnlyCreatePayload(
            oldObjectId: oldObjectId, newObjectId: newObjectId,
            newName: newName, newParentId: newParentId,
            newTargetPath: newTargetPath)
    }

    /// Capture an upload identity inside the caller's acceptance lease and pass the
    /// same value to both sync_v2 and legacy persistence.
    public func uploadSourceStableIdentifier(for operation: SyncOperation) throws -> String? {
        try service.uploadSourceStableIdentifier(for: operation)
    }

    public func registerUploadSourceForSync(_ metadata: FileMetadata) throws -> String? {
        try service.registerUploadSourceForSync(metadata)
    }

    /// REQ001-D.1.3: spec §4.1 四写事务前门（sync_v2.db），委托至 SyncService。
    /// vault-scoped 实例执行四写并返回回执；shared singleton（vaultId=nil）返回 nil 不抛错。
    public func commitGeneration(payloadURL: URL, objectId: String, parentId: String?,
                                 name: String, isDirectory: Bool, remotePath: String,
                                 operationType: String, expectedBaseETag: String?,
                                 currentETag: String?, size: Int64? = nil,
                                 sha256: String? = nil, sourceStableId: String? = nil,
                                 localModifiedAt: Date? = nil,
                                 traceId: String? = nil) throws -> CommitReceipt? {
        try service.commitGeneration(payloadURL: payloadURL, objectId: objectId, parentId: parentId,
                                     name: name, isDirectory: isDirectory, remotePath: remotePath,
                                     operationType: operationType, expectedBaseETag: expectedBaseETag,
                                     currentETag: currentETag, size: size, sha256: sha256,
                                     sourceStableId: sourceStableId, localModifiedAt: localModifiedAt,
                                     traceId: traceId)
    }

    /// REQ001-C.4.3: 移动/重命名管线（AD-50 同事务安全换键），委托至 SyncService。
    /// vault-scoped 实例执行换键+WAL+change_log 并返回回执；shared singleton 返回 nil 不抛错。
    public func commitMove(oldObjectId: String, newObjectId: String, parentId: String?,
                           name: String, isDirectory: Bool, sourcePath: String, targetPath: String,
                           expectedBaseETag: String?, confirmed: Bool,
                           resultETag: String? = nil, suppressMoveOperation: Bool = false,
                           previousParentId: String? = nil,
                           traceId: String? = nil,
                           confirmedSourceStableId: String? = nil) throws -> CommitReceipt? {
        try service.commitMove(oldObjectId: oldObjectId, newObjectId: newObjectId, parentId: parentId,
                               name: name, isDirectory: isDirectory, sourcePath: sourcePath,
                               targetPath: targetPath, expectedBaseETag: expectedBaseETag,
                               confirmed: confirmed, resultETag: resultETag,
                               suppressMoveOperation: suppressMoveOperation,
                               previousParentId: previousParentId, traceId: traceId,
                               confirmedSourceStableId: confirmedSourceStableId)
    }

    public func recordPendingMovePresentation(oldObjectId: String, oldParentId: String,
                                              newParentId: String,
                                              sourceStableId: String? = nil) throws {
        try service.recordPendingMovePresentation(
            oldObjectId: oldObjectId, oldParentId: oldParentId, newParentId: newParentId,
            sourceStableId: sourceStableId)
    }

    /// Accept a rename/move of an *unstarted* pending upload S→M. All sync tracks
    /// (legacy queue, WAL operation, generation, sync_v2 mirror) and the VFS key
    /// move as one durable, replayable relocation. Returns `.claimedInFlight` when
    /// the upload already started so the caller keeps the S + move-successor flow.
    public func relocatePendingUploadForRename(
        oldObjectId: String, newObjectId: String, oldRemotePath: String?,
        newParentId: String, newName: String, newRemotePath: String,
        isEncrypted: Bool
    ) throws -> PendingRelocationOutcome {
        try service.relocatePendingUploadForRename(
            oldObjectId: oldObjectId, newObjectId: newObjectId,
            oldRemotePath: oldRemotePath, newParentId: newParentId,
            newName: newName, newRemotePath: newRemotePath, isEncrypted: isEncrypted)
    }

    public func acceptCreatedDirectory(directoryId: String, parentId: String, name: String, remotePath: String) throws -> CreatedDirectoryAcceptance {
        try service.acceptCreatedDirectory(directoryId: directoryId, parentId: parentId, name: name, remotePath: remotePath)
    }

    public func directoryDeletionPredecessor(objectId: String, stableId: String, entryPath: String, isDirectory: Bool) throws -> String? {
        try service.directoryDeletionPredecessor(objectId:objectId,stableId:stableId,entryPath:entryPath,isDirectory:isDirectory)
    }

    public func directoryExcludedPriorDelete(objectId:String,stableId:String,parentId:String,name:String,remotePath:String,isDirectory:Bool) throws -> AcceptedDirectoryExcludedOwner? {
        try service.directoryExcludedPriorDelete(objectId:objectId,stableId:stableId,parentId:parentId,name:name,remotePath:remotePath,isDirectory:isDirectory)
    }

    public func verifyLegacyDeleteCancellation(items:[SyncQueueItem],afterCommit:Bool) throws -> Bool {
        try service.verifyLegacyDeleteCancellation(items:items,afterCommit:afterCommit)
    }

    public func confirmedLegacyDirectoryBackupEvidence(snapshot: AcceptedDirectoryDeleteSnapshot) throws -> (parents: [String: Set<String>], strictOwners: Set<String>) {
        try service.confirmedLegacyDirectoryBackupEvidence(snapshot: snapshot)
    }

    public func acceptDirectoryDeletion(snapshot: AcceptedDirectoryDeleteSnapshot, recursive: Bool = true) async throws -> String {
        try await service.acceptDirectoryDeletion(snapshot: snapshot, recursive: recursive)
    }

    /// Journal-first directory pointer MOVE; independent directory UUID and
    /// child content addresses are unchanged.
    public func acceptQueuedDirectoryMove(objectId:String,stableId:String,oldParentId:String,oldName:String,sourcePath:String,
        newParentId:String,newName:String,targetPath:String,contentDirectoryPath:String,descendants:[AcceptedDirectoryMoveMember]) async throws -> String {
        try await service.acceptQueuedDirectoryMove(objectId:objectId,stableId:stableId,oldParentId:oldParentId,oldName:oldName,sourcePath:sourcePath,
            newParentId:newParentId,newName:newName,targetPath:targetPath,contentDirectoryPath:contentDirectoryPath,descendants:descendants)
    }

    public func acceptQueuedFileMove(objectId: String, stableId: String, oldParentId: String, oldName: String,
                                     sourcePath: String, newCanonicalId: String, newParentId: String, newName: String,
                                     targetPath: String, baseETag: String?) throws -> String {
        try service.acceptQueuedFileMove(objectId: objectId, stableId: stableId, oldParentId: oldParentId, oldName: oldName,
            sourcePath: sourcePath, newCanonicalId: newCanonicalId, newParentId: newParentId, newName: newName,
            targetPath: targetPath, baseETag: baseETag)
    }

    public func acceptQueuedFileDeletion(objectId: String, stableId: String, parentId: String, name: String,
                                         canonicalRemotePath: String, baseETag: String?) throws -> String {
        try service.acceptQueuedFileDeletion(objectId: objectId, stableId: stableId, parentId: parentId, name: name,
                                             canonicalRemotePath: canonicalRemotePath, baseETag: baseETag)
    }

    /// Durable observation by Finder's stable identity, never by a reusable path.
    public struct ProviderDeletionReceipt: Equatable {
        public let operationId: String
        public let objectId: String
        public let parentId: String
        public let state: String
        public let errorCode: String?
        public var confirmed: Bool { state == "confirmed" }
    }

    public func providerDeletionReceipt(stableId: String, operationId: String? = nil) throws -> ProviderDeletionReceipt? {
        try service.providerDeletionReceipt(stableId: stableId, operationId: operationId)
    }

    public func recordProviderDeletionError(stableId: String, operationId: String, code: String) throws {
        try service.recordProviderDeletionError(stableId: stableId, operationId: operationId, code: code)
        service.processSyncQueue()
    }

    /// REQ001-C.4.5: 删除管线（墓碑，AD-52 方案 B），委托至 SyncService。
    /// vault-scoped 实例执行五写（sync_items pendingDelete + 墓碑最小集 + WAL delete + change_log deleted
    /// + pending WAL 取消）并返回回执；shared singleton 返回 nil 不抛错。
    public func commitDelete(objectId: String, parentId: String?, name: String,
                             isDirectory: Bool, remotePath: String,
                             expectedBaseETag: String?, sourceStableId: String? = nil,
                             traceId: String? = nil) throws -> CommitReceipt? {
        try service.commitDelete(objectId: objectId, parentId: parentId, name: name,
                                 isDirectory: isDirectory, remotePath: remotePath,
                                 expectedBaseETag: expectedBaseETag, sourceStableId: sourceStableId, traceId: traceId)
    }

    /// DEF-043：删除路径墓碑桥（B0-F05/B0-F06），委托至 SyncService。
    /// vault-scoped 实例写 sync_v2.db sync_tombstones 最小防复活元数据（spec §1.5）；
    /// shared singleton（vaultId==nil）空转不抛错（service 内 guard-return，同 commitDelete 先例）。
    public func recordTombstone(objectId: String, name: String, remotePath: String,
                                baseEtag: String?, remoteConfirmed: Bool) throws {
        try service.recordTombstone(objectId: objectId, name: name, remotePath: remotePath,
                                    baseEtag: baseEtag, remoteConfirmed: remoteConfirmed)
    }

    /// 远端删除或目录对账确认目标不存在后，将 sync_v2.db 中洁净行推进为 'deleted'（绝不触碰活跃本地编辑）。
    public func confirmExactRemoteDeletion(objectId: String) throws {
        try service.confirmExactRemoteDeletion(objectId: objectId)
    }

    /// 自动、节流（300s）、备份优先地修复可证明安全的三库漂移，并在修复后通知访达刷新。
    @discardableResult
    public func autoHealConsistencyIfNeeded() -> StoreConsistencyRepairResult? {
        service.autoHealConsistencyIfNeeded()
    }

    /// REQ001-C.2.1.3: 枚举落库前门（G-B.3 数据面前置），委托至 SyncService。
    /// vault-scoped 实例执行 sync_items upsert + change_log；shared singleton 静默返回不抛错。
    /// etag 原样透传（AD-69①）。写失败由调用方 catch 不阻断枚举（AD-69④）。
    public func retiredEnumerationKeys(parentId: String) throws -> [String: String] {
        try service.retiredEnumerationKeys(parentId: parentId)
    }

    public func isSettledEnumerationPath(objectId: String, path: String) throws -> Bool {
        try service.isSettledEnumerationPath(objectId: objectId, path: path)
    }

    public func canReadmitConfirmedRetirement(objectId: String, path: String) throws -> Bool {
        try service.canReadmitConfirmedRetirement(objectId: objectId, path: path)
    }

    public func recordEnumeratedItems(_ items: [VirtualFileItem], verifiedReappearances: Set<String> = []) throws {
        try service.recordEnumeratedItems(items, verifiedReappearances: verifiedReappearances)
    }

    public func recordFinderPresentationChange(objectId: String) throws -> Bool {
        try service.recordFinderPresentationChange(objectId: objectId)
    }

    public func recordFinderPresentationChanges(objectIds: Set<String>) throws -> Int {
        try service.recordFinderPresentationChanges(objectIds: objectIds)
    }

    /// REQ001-C.2.1.4: 当前 change_log anchor revision（v2 MAX 轴），委托至 SyncService。
    /// db 不可达/未配置→nil（禁伪造 revision，T-11）。
    public func currentChangeLogRevision() -> Int64? {
        service.currentChangeLogRevision()
    }

    /// REQ001-C.2.1.4: enumerateChanges 数据源（sync_change_log feed，AD-106 R-2），委托至 SyncService。
    /// anchor 解析失败→invalidAnchor；含删除窗口→deletionIdentityUnavailable；
    /// 两者均由 Enumerator 映射 syncAnchorExpired，后者避免把旧删除误投给同键新稳定身份。
    public func changeLogChanges(container: String, from anchorData: Data) throws -> SyncChangeLogFeed.ChangeBatch {
        try service.changeLogChanges(container: container, from: anchorData)
    }
    
    public func configure(storageClient: StorageClient, vfs: (any SyncVaultAccess)? = nil) {
        service.configure(storageClient: storageClient, vfs: vfs)
    }
    
    public func getStorageClient() -> StorageClient? {
        return service.getStorageClient()
    }
    
    // MARK: - 网络监控
    
    public func getNetworkStatus() -> NetworkStatus {
        return service.getNetworkStatus()
    }
    
    // MARK: - 元数据管理
    
    public func updateMetadata(_ metadata: FileMetadata) {
        service.updateMetadata(metadata)
    }

    public func updateMetadataBatch(_ items: [FileMetadata]) {
        service.updateMetadataBatch(items)
    }

    public func updateMetadataPersistent(_ metadata: FileMetadata) throws {
        try service.metadataStore.updateMetadataPersistent(metadata)
    }

    public func updateMetadataBatchPersistent(_ items: [FileMetadata]) throws {
        try service.metadataStore.updateMetadataBatch(items)
    }
    
    /// Walk only this item's parent chain. Queue replay must remain able to
    /// finish accepted operations while interactive mutations are disabled.
    public func transferBlocksMutation(_ metadata: FileMetadata, addingChild: Bool = false) throws -> Bool {
        if metadata.syncStatus == .pendingMove { return true }
        return try hasUnsettledMove(fileId:metadata.fileId)
    }

    /// A stale metadata status or missing legacy mirror cannot release the
    /// interactive lock while a durable MOVE has not settled.
    public func hasUnsettledMove(fileId:String) throws -> Bool {
        if try queue.itemsForFilePersistent(fileId:fileId).contains(where:{
            if case .move = $0.operation {return true};return false
        }) {return true}
        guard let db=service.syncDatabase,let vaultId else {return false}
        let q=try SQLiteStatement(db:db.getHandle(),sql:"""
            SELECT 1 FROM sync_operations_wal WHERE vault_id=? AND object_id=?
            AND operation_type='move' AND phase NOT IN ('succeeded','cancelled') LIMIT 1;
            """)
        q.bindText(vaultId,at:1);q.bindText(fileId,at:2)
        let code=q.step()
        guard code==SQLiteStatement.rowCode || code==SQLiteStatement.doneCode else {throw SyncError.operationFailed("Cannot verify MOVE lock")}
        return code==SQLiteStatement.rowCode
    }

    /// Protect both vacated source and projected target until exact receipt.
    /// The slot list includes both encrypted file and directory representations.
    public func requireMoveSlotsWritable(paths:Set<String>,parentId:String,name:String) throws {
        guard !paths.isEmpty else {return}
        if try queue.hasPendingMoveAtPaths(paths) {throw CocoaError(.fileWriteNoPermission)}
        guard let db=service.syncDatabase,let vaultId else {return}
        let values=paths.sorted(), marks=values.map{_ in "?"}.joined(separator:",")
        let q=try SQLiteStatement(db:db.getHandle(),sql:"""
            SELECT 1 FROM sync_operations_wal WHERE vault_id=? AND operation_type='move'
            AND phase NOT IN ('succeeded','cancelled') AND (source_path IN (\(marks)) OR target_path IN (\(marks))) LIMIT 1;
            """)
        q.bindText(vaultId,at:1)
        for (i,path) in (values+values).enumerated(){q.bindText(path,at:Int32(i+2))}
        let code=q.step()
        guard code==SQLiteStatement.rowCode || code==SQLiteStatement.doneCode else {throw SyncError.operationFailed("Cannot verify MOVE slots")}
        guard code==SQLiteStatement.doneCode else {throw CocoaError(.fileWriteNoPermission)}
        // Cryptomator encoded paths are case sensitive; Finder slots are not.
        // Only examine unresolved typed MOVE intents, not the full file tree.
        let typed=try SQLiteStatement(db:db.getHandle(),sql:"""
            SELECT m.intent_json FROM sync_namespace_file_moves m
            JOIN sync_namespace_acceptances a ON a.operation_id=m.operation_id AND a.vault_id=m.vault_id
            WHERE m.vault_id=? AND a.state NOT IN ('confirmed','cancelled');
            """)
        typed.bindText(vaultId,at:1)
        let normalized=name.precomposedStringWithCanonicalMapping.lowercased()
        while true {
            let row=typed.step();if row==SQLiteStatement.doneCode {break}
            guard row==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Cannot verify file MOVE names")}
            let m=try JSONDecoder().decode(SyncFileMoveAcceptance.self,from:Data(typed.columnText(at:0).utf8))
            if (m.oldParentId==parentId && m.oldName.precomposedStringWithCanonicalMapping.lowercased()==normalized) ||
               (m.newParentId==parentId && m.newName.precomposedStringWithCanonicalMapping.lowercased()==normalized) {
                throw CocoaError(.fileWriteNoPermission)
            }
        }
    }

    public func requireTransferWritable(_ id: String, addingChild: Bool = false) throws {
        var cursor = id
        var seen = Set<String>()
        while cursor != "ROOT" && cursor != "/" && !cursor.isEmpty {
            guard seen.insert(cursor).inserted else { throw CocoaError(.fileWriteNoPermission) }
            guard let entry = try getMetadataPersistent(fileId: cursor) else {
                guard try !hasUnsettledMove(fileId:cursor) else {throw CocoaError(.fileWriteNoPermission)}
                return
            }
            guard try !transferBlocksMutation(entry, addingChild: addingChild || cursor != id) else {
                throw CocoaError(.fileWriteNoPermission)
            }
            cursor = entry.parentId
        }
    }

    public func getMetadataPersistent(fileId: String) throws -> FileMetadata? {
        try service.metadataStore.getMetadataPersistent(fileId: fileId)
    }

    /// DEF-134：驱逐回写双写 sync_v2.db sync_items.sync_status='cloudOnly'（spec §2.2 Evicted→CloudOnly），
    /// 委托至 SyncService.markEvictedInSyncV2。fail-open（sync_v2 不可用/写失败不 throw 仅记日志，
    /// 对照 AD-34 R-9 fileExists 守卫退避范式）——缓存驱逐路径不被同步库故障连坐，缺口留后续对账兜底。
    /// 调用方=CacheService.markEvictedIfClean（legacy 回写后紧跟调用）。
    public func markEvictedInSyncV2(fileId: String) {
        service.markEvictedInSyncV2(objectId: fileId)
    }

    public func getMetadata(fileId: String) -> FileMetadata? {
        return service.getMetadata(fileId: fileId)
    }

    /// A durable sending row can remain outstanding after a crash while no
    /// transport is running. Combine a live attempt with exact durable identity
    /// and current generation proof; never infer an upload from the file name.
    public func isCurrentUploadActiveForPresentation(metadata: FileMetadata, stableId: String) -> Bool {
        guard !metadata.isDirectory, [.pendingUpload, .partialUpload, .uploading].contains(metadata.syncStatus),
              !stableId.isEmpty, let vaultId, let path = metadata.localPath, let modifiedAt = metadata.localModifiedAt else { return false }
        let operationIDs = LiveTransferStore.shared.activeUploadOperationIDs(vaultId: vaultId, fileId: metadata.fileId)
        guard !operationIDs.isEmpty else { return false }
        do {
            for operationID in operationIDs {
                if let db = service.syncDatabase {
                    let statement = try SQLiteStatement(db: try db.getHandle(), sql: """
                        SELECT 1 FROM sync_operations_wal w
                        JOIN sync_items s ON s.vault_id = w.vault_id AND s.object_id = w.object_id AND s.current_generation = w.generation
                        JOIN item_generations g ON g.vault_id = w.vault_id AND g.object_id = w.object_id AND g.generation_id = w.generation
                        WHERE w.operation_id = ? AND w.vault_id = ? AND w.object_id = ?
                          AND w.source_stable_id = ? AND w.phase = 'sending'
                          AND w.operation_type IN ('createFile', 'modifyContent') AND s.is_directory = 0
                          AND g.payload_path = ? AND g.size = ? AND g.accepted_modified_at = ?
                        LIMIT 1;
                        """)
                    statement.bindText(operationID, at: 1)
                    statement.bindText(vaultId, at: 2)
                    statement.bindText(metadata.fileId, at: 3)
                    statement.bindText(stableId, at: 4)
                    statement.bindText(path, at: 5)
                    statement.bindInt64(metadata.size, at: 6)
                    statement.bindDouble(modifiedAt.timeIntervalSince1970, at: 7)
                    let code = statement.step()
                    if code == SQLiteStatement.rowCode { return true }
                    if code != SQLiteStatement.doneCode { return false }
                }
                if try service.queue.matchesActiveUpload(operationId: operationID, vaultId: vaultId,
                                                        stableId: stableId, metadata: metadata) { return true }
            }
        } catch { return false }
        return false
    }

    /// Indexed exact ancestry for presentation (not a namespace authority).
    public func transferAncestorIDs(fileId: String) -> [String] {
        var result: [String] = [], seen = Set<String>()
        var cursor = fileId
        while seen.insert(cursor).inserted,
              let item = try? getMetadataPersistent(fileId: cursor) {
            let parent = item.parentId
            if parent.isEmpty || parent == "/" || parent == "ROOT" { break }
            guard !seen.contains(parent), let metadata = try? getMetadataPersistent(fileId: parent),
                  metadata.isDirectory, metadata.syncStatus != .pendingDelete,
                  metadata.syncStatus != .localOnly else { break }
            result.append(parent)
            cursor = parent
        }
        return result
    }

    private func currentDescendantTransfers(directoryId: String) -> [ActiveTransferInfo] {
        guard let vaultId else { return [] }
        // Bounded by the actual active transports, not by the size of a vault.
        return LiveTransferStore.shared.getActiveTransfers().filter { transfer in
            guard transfer.vaultId == vaultId, !transfer.isPaused, let stableId = transfer.stableId,
                  FileProviderSync.shared.currentStableIdentifier(vaultId: vaultId, internalId: transfer.fileId) == stableId,
                  transferAncestorIDs(fileId: transfer.fileId).contains(directoryId),
                  let metadata = try? getMetadataPersistent(fileId: transfer.fileId) else { return false }
            if transfer.kind == .uploading {
                return isCurrentUploadActiveForPresentation(metadata: metadata, stableId: stableId)
            }
            return Self.canPresentLiveDownload(status: metadata.syncStatus)
        }
    }

    /// A genuine authenticated range request need not mutate durable file
    /// synchronization state. Only clean/read-related states can roll up its
    /// live progress; dirty generations and pending deletions are excluded.
    public static func canPresentLiveDownload(status: SyncStatus) -> Bool {
        [.synced, .cloudOnly, .downloading, .partialDownload].contains(status)
    }

    public func descendantUploadStatePersistent(forDirectoryId directoryId: String) throws -> (pending: Bool, uploading: Bool, failed: Bool) {
        let state = try service.metadataStore.descendantUploadStatePersistent(forDirectoryId: directoryId)
        let live = currentDescendantTransfers(directoryId: directoryId).contains { $0.kind == .uploading }
        return (state.pending, state.uploading || live, state.failed)
    }

    public func activeDownloadFraction(fileId: String, stableId: String) -> Double? {
        guard let vaultId,
              FileProviderSync.shared.currentStableIdentifier(vaultId: vaultId, internalId: fileId) == stableId,
              let metadata = try? getMetadataPersistent(fileId: fileId),
              !metadata.isDirectory, Self.canPresentLiveDownload(status: metadata.syncStatus) else { return nil }
        return LiveTransferStore.shared.getActiveTransfers().filter {
            $0.vaultId == vaultId && $0.fileId == fileId && $0.stableId == stableId &&
            $0.kind == .downloading && !$0.isPaused
        }.map(\.progressFraction).max()
    }

    public func descendantDownloadPresentation(forDirectoryId directoryId: String) -> (active: Bool, fraction: Double) {
        let active = currentDescendantTransfers(directoryId: directoryId).filter { $0.kind == .downloading }
        guard !active.isEmpty else { return (false, 0) }
        let total = active.reduce(0.0) { $0 + Double(max(1, $1.totalBytes)) }
        let completed = active.reduce(0.0) { $0 + Double(max(0, min($1.completedBytes, $1.totalBytes))) }
        return (true, min(0.99, completed / total))
    }

    public func directoryDescendantsPersistent(forDirectoryId directoryId: String) throws -> [FileMetadata] {
        try service.metadataStore.directoryDescendantsPersistent(forDirectoryId: directoryId)
    }
    
    public func getAllMetadata() -> [FileMetadata] {
        return service.getAllMetadata()
    }

    public func getAllMetadataPersistent() throws -> [FileMetadata] {
        try service.getAllMetadataPersistent()
    }

    public func getPresentationOverlayMetadataPersistent() throws -> [FileMetadata] {
        try service.getPresentationOverlayMetadataPersistent()
    }

    /// REQ001-F.3.1「同步冲突中心」（G-C.2）：冲突文件列表查询门面。
    /// 数据源= getAllMetadata()（SyncMetadataStore :173 O(n) 全表扫）filter `syncStatus == .conflict`，
    /// 读 legacy 镜像即时态（R-3 裁 A：决议作用面=legacy 镜像，读写给同一面才闭环）。
    public func conflictItems() -> [FileMetadata] {
        return getAllMetadata().filter { $0.syncStatus == .conflict }
    }

    public func fetchDeadLetterOperations(limit: Int = 100, offset: Int = 0) -> [(operationId: String, objectId: String, operationType: String, phase: String, reason: String?, errorMessage: String?, retryCount: Int)] {
        return service.fetchDeadLetterOperations(limit: limit, offset: offset)
    }

    @discardableResult
    public func retryDeadLetterOperation(operationId: String) -> Bool {
        return service.retryDeadLetterOperation(operationId: operationId)
    }

    @discardableResult
    public func dismissDeadLetterOperation(operationId: String) -> Bool {
        return service.dismissDeadLetterOperation(operationId: operationId)
    }

    /// REQ001-F.3.1「同步冲突中心」（G-C.2，R-2 fail-closed）：冲突决议门面。
    /// 从门面上下文凑齐六参委托 SyncConflictResolver.resolveConflict（:59-66 签名逐字）：
    /// - cacheManager：由调用方显式传入。CloudDriveSync 不依赖 CloudDriveCache（分层 L2 不互依），
    ///   无法在 Sync 层取 CacheManager.shared；App 层经 CloudDriveCore 伞模块可见 CacheManager.shared。
    /// - storageClient：取 self.getStorageClient()（:111），nil 时 fail-closed 抛错（对齐 Resolver :79 throw 风格，绝不伪造）。
    /// - vfs：取 self.activeVFS（:34-37）。nil-vfs 守卫：remoteWins/forkBoth 加密分流必需 vfs（Resolver :162），
    ///   nil 抛错；localWins 不依赖下载，nil 态可放行（按钮级差异化禁用）。
    public func resolveConflict(
        fileId: String,
        strategy: SyncConflictStrategy,
        cacheManager: any ConflictContentAccess
    ) async throws {
        guard let storageClient = getStorageClient() else {
            throw SyncError.operationFailed("Vault storage is not configured; mount the vault before resolving conflicts")
        }
        let vfs = activeVFS
        if vfs == nil, strategy != .localWins {
            throw SyncError.operationFailed("Vault accessor is not mounted; mount the vault before resolving conflicts")
        }
        try await service.conflictResolver.resolveConflict(
            fileId: fileId,
            strategy: strategy,
            storageClient: storageClient,
            vfs: vfs,
            syncManager: self,
            cacheManager: cacheManager
        )
    }

    public func removeMetadata(fileId: String) {
        service.removeMetadata(fileId: fileId)
    }
    
    public func moveMetadata(
        from oldFileId: String,
        to newFileId: String,
        newParentId: String,
        newName: String,
        newRemotePath: String,
        fallbackStatus: SyncStatus
    ) {
        service.moveMetadata(
            from: oldFileId,
            to: newFileId,
            newParentId: newParentId,
            newName: newName,
            newRemotePath: newRemotePath,
            fallbackStatus: fallbackStatus
        )
    }
    
    public func moveDirectoryMetadata(
        from oldDirId: String,
        to newDirId: String,
        newParentId: String,
        newName: String,
        newRemotePath: String
    ) {
        service.moveDirectoryMetadata(
            from: oldDirId,
            to: newDirId,
            newParentId: newParentId,
            newName: newName,
            newRemotePath: newRemotePath
        )
    }
    
    public func removeDirectoryMetadata(forDirectoryPrefix dirPrefix: String) {
        service.removeDirectoryMetadata(forDirectoryPrefix: dirPrefix)
    }
    
    public func getPendingSyncFiles() -> [FileMetadata] {
        return service.getPendingSyncFiles()
    }
    
    // MARK: - 同步队列管理

    /// DEF-087：转发改为 throws，与 `SyncService.addToSyncQueue` 同步传播持久化失败（不再吞错）。
    public func addToSyncQueue(_ operation: SyncOperation) throws {
        try service.addToSyncQueue(operation)
    }

    public func enqueuePersistent(_ operation: SyncOperation, startProcessing: Bool = true, expectedETag: String? = nil, sourceStableId: String? = nil, deletionReceipt: CommitReceipt? = nil, deletionMetadata: FileMetadata? = nil) throws {
        try service.enqueuePersistent(operation, startProcessing: startProcessing, expectedETag: expectedETag, sourceStableId: sourceStableId, deletionReceipt: deletionReceipt, deletionMetadata: deletionMetadata)
    }

    public func retryFailedOperations() {
        service.queue.retryFailedOperations()
        service.processSyncQueue()
    }

    public var queue: OfflineSyncQueue { service.queue }
    
    public func removeItem(id: String) {
        service.queue.removeItem(id: id)
    }

    public func getQueuedOperations() -> [SyncQueueItem] { service.queue.getAllItems() }
    
    public func updatePendingOperation(oldFileId: String, newFileId: String, newRemotePath: String, newName: String, newParentId: String, sourceRemotePath: String? = nil) {
        service.updatePendingOperation(oldFileId: oldFileId, newFileId: newFileId, newRemotePath: newRemotePath, newName: newName, newParentId: newParentId, sourceRemotePath: sourceRemotePath)
    }
    
    public func hasPendingUpload(fileId: String) -> Bool {
        return service.hasPendingUpload(fileId: fileId)
    }

    public func removePendingUploads(for fileId: String) {
        service.removePendingUploads(for: fileId)
    }

    public func hasPendingOperation(fileId: String) -> Bool {
        return service.hasPendingOperation(fileId: fileId)
    }

    public func hasUnresolvedWALOperation(objectIds: Set<String>) -> Bool {
        return service.hasUnresolvedWALOperation(objectIds: objectIds)
    }

    /// A retried save may reuse its own journal-first acceptance; the FileProvider
    /// uses this to distinguish it from a real filename collision.
    public func hasPendingCreateAcceptance(objectId: String) -> Bool {
        (try? service.hasPendingCreateAcceptance(objectId: objectId)) ?? false
    }

    public func inspectCreateKeyConflict(objectId: String) throws -> CreateKeyConflict? {
        try service.inspectCreateKeyConflict(objectId: objectId)
    }

    @discardableResult
    public func healSafeCreateKeyDrift(objectId: String) throws -> Bool {
        try service.healSafeCreateKeyDrift(objectId: objectId)
    }
    
    public func processSyncQueue() {
        service.processSyncQueue()
    }

    public func pauseSyncQueue() {
        service.pauseSyncQueue()
    }

    public func recoverQueueOnUnlock() {
        service.recoverQueueOnUnlock()
    }
    
    public func getSyncQueueCount() -> Int {
        return service.getSyncQueueCount()
    }

    // MARK: - REQ001-D.6.1.1 规则变更钩子（AD-55 R-5①，薄转发至 SyncService）

    /// 规则变更钩子转发（appex 跨进程 observer 接收后调用）。
    public func notifyIgnoreRulesChanged(vaultId: String?) {
        service.notifyIgnoreRulesChanged(vaultId: vaultId)
    }

    // MARK: - REQ001-D.6.1.2 忽略规则重评估接线（AD-86 R-1① + D-3，薄转发至 SyncService）

    /// shouldIgnore 闭包注入转发（Sync L2 不可 import VFS L3 层级硬约束，由 appex/app L4+ 注入引擎判定）。
    public var ignoreRuleMatcher: ((String, String, Bool, String) -> Bool)? {
        get { service.ignoreRuleMatcher }
        set { service.ignoreRuleMatcher = newValue }
    }

    public var vaultEntryPolicy: (any VaultEntryPolicy)? {
        get { service.vaultEntryPolicy }
        set { service.vaultEntryPolicy = newValue }
    }

    public var fileChangeNotifier: (String, String, String?, String?) -> Void {
        get { service.fileChangeNotifier }
        set { service.fileChangeNotifier = newValue }
    }

    public func notifyFileChanged(vaultId: String, fileId: String, parentId: String? = nil, oldParentId: String? = nil) {
        service.notifyFileChanged(vaultId: vaultId, fileId: fileId, parentId: parentId, oldParentId: oldParentId)
    }

    /// 规则变更 handler 注入转发（D.6.1.1 钩子接线点，D.6.1.2 重评估驱动）。
    public var ignoreRulesChangedHandler: ((String?) -> Void)? {
        get { service.ignoreRulesChangedHandler }
        set { service.ignoreRulesChangedHandler = newValue }
    }

    /// AD-86 R-6②：handler 触发路径异步派发串行队列（防观察者回调线程阻塞/自死锁）。
    /// D-3 范围补全：分析 §8.1 步 4.3.2 接线草图本身要求 SyncManager 侧可达重评估入口。
    public func scheduleIgnoreRuleReevaluation(scope: String?) {
        service.scheduleIgnoreRuleReevaluation(scope: scope)
    }

    // MARK: - 同步状态检测与目录同步
    
    public func detectSyncStatus(fileId: String, localPath: String?, remotePath: String?) async -> SyncStatus {
        return await service.detectSyncStatus(fileId: fileId, localPath: localPath, remotePath: remotePath)
    }
    
    public func syncDirectory(directoryId: String, localPath: String, remotePath: String) async throws -> [FileMetadata] {
        return try await service.syncDirectory(directoryId: directoryId, localPath: localPath, remotePath: remotePath)
    }

    // MARK: - REQ001-F.2.1 限流退避状态查询门面（AD-75 方案 A / R-1 全局聚合）

    /// 查询本 vault 最早的退避重试时间（委托至 SyncService.nextRetryDate，flag 双路径）。
    /// 返回 nil = 空闲；返回非 nil = 退避中（App 层 AppState 聚合多 vault MIN 展示限流横幅）。
    /// shared singleton（vaultId==nil）返回 nil 不抛错（同 commitGeneration/commitDelete 先例）。
    public func nextRetryDate(now: Date = Date()) -> Date? {
        try? service.nextRetryDate(now: now)
    }

    /// REQ001-F.2.1 R-5「立即重试」按钮门面（委托至 SyncService.retryNow）。
    /// 清零本 vault 退避并唤醒调度；仅限流态调用（掉线态横幅不显示按钮不可达）。
    public func retryNow() {
        service.retryNow()
    }
}
