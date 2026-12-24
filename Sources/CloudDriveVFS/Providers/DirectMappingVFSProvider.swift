//
//  DirectMappingVFSProvider.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  直接映射 VFS 驱动 (完全透明映射 WebDAV/S3/SMB/FTP/Local)
//

import Foundation
import Darwin
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import CloudDriveSync
import CloudDriveCache
import CloudDriveSystem

/// 直接透明映射 VFS 驱动实现
public final class DirectMappingVFSProvider: VFSProvider, @unchecked Sendable {
    public let vaultId: String
    public let storagePath: String
    public var isEncrypted: Bool { false }
    public let rootId: String = "ROOT"
    
    public let storageClient: StorageClient
    public var storageCapabilities: StorageCapabilities { storageClient.capabilities }
    public let database: VFSDatabase
    private let syncManager: SyncManager
    private let cacheManager: CacheManager
    private let operationManager: FileOperationTracker
    
    private var directoryCacheTimestamps: [String: Date] = [:]
    private let directoryCacheLock = NSLock()
    private let directoryCacheTTL: TimeInterval = 45.0
    
    public init(
        vaultId: String,
        storagePath: String,
        storageClient: StorageClient,
        database: VFSDatabase,
        syncManager: SyncManager = SyncManager.shared,
        cacheManager: CacheManager = CacheManager.shared,
        operationManager: FileOperationTracker = FileOperationTracker.shared
    ) {
        self.vaultId = vaultId
        self.storagePath = storagePath
        self.storageClient = storageClient
        self.database = database
        self.syncManager = syncManager
        self.cacheManager = cacheManager
        self.operationManager = operationManager
    }
    
    // MARK: - 查询项
    
    public func getItem(id: String) throws -> VirtualFileItem? {
        // DEF-111：try?→try 裸传播（AD-18 round-31 判例，fail-closed 上抛不吞）；移除原 do/catch 吞错。
        // nil 回退=ID 格式兼容链语义保留（真不存在仍逐变体回退），仅消除真实 DB 错误伪装「不存在」。
        // （DEF-112 注释随吞错行为消除一并移除——本函数已非 fail-open 点位。）
        var dirRecord = try database.getDirectory(id: id)
        if dirRecord == nil && !id.hasPrefix("/") {
            dirRecord = try database.getDirectory(id: "/\(id)")
        } else if dirRecord == nil && id.hasPrefix("/") {
            dirRecord = try database.getDirectory(id: String(id.dropFirst()))
        }
        if let dir = dirRecord {
            return VirtualFileItem(
                id: dir.id,
                name: dir.name,
                isDirectory: true,
                size: 0,
                modifiedAt: dir.modifiedAt,
                parentId: dir.parentId ?? rootId,
                syncStatus: syncManager.getMetadata(fileId: dir.id)?.syncStatus ?? .synced,
                remotePath: dir.remotePath.isEmpty ? dir.id : dir.remotePath
            )
        }

        var fileRecord = try database.getFile(id: id)
        if fileRecord == nil && !id.hasPrefix("file_") {
            fileRecord = try database.getFile(id: "file_\(id)")
        }
        if fileRecord == nil && !id.hasPrefix("/") {
            fileRecord = try database.getFile(id: "/\(id)")
        } else if fileRecord == nil && id.hasPrefix("/") {
            fileRecord = try database.getFile(id: String(id.dropFirst()))
        }
        if let file = fileRecord {
            let isCached = cacheManager.isCached(fileId: file.id)
            let meta = syncManager.getMetadata(fileId: file.id)
            let effectiveStatus: SyncStatus
            if let meta = meta {
                effectiveStatus = meta.syncStatus
            } else {
                effectiveStatus = .cloudOnly
            }
            return VirtualFileItem(
                id: file.id,
                name: file.name,
                isDirectory: false,
                size: file.size,
                modifiedAt: file.modifiedAt,
                parentId: file.parentId,
                syncStatus: effectiveStatus,
                localPath: isCached ? cacheManager.localPath(for: file.id).path : meta?.localPath,
                remotePath: file.remotePath.isEmpty ? file.id : file.remotePath,
                etag: meta?.etag
            )
        }
        return nil
    }
    
    // MARK: - 目录列举
    
    public func listDirectory(directoryId: String, forceRefresh: Bool = false) async throws -> [VirtualFileItem] {
        if forceRefresh {
            return try await listDirectoryFromRemoteAsync(directoryId: directoryId)
        }
        
        // DEF-112: 远端为准自愈——缓存枚举失败 nil→空数组兜底→走远端拉取，不影响远端语义（§6.2(b) 组3 枚举查询）
        let cachedItems = (try? database.listChildren(parentId: directoryId)) ?? []
        let isStale = directoryCacheLock.withLock {
            guard let lastFetch = directoryCacheTimestamps[directoryId] else { return true }
            return Date().timeIntervalSince(lastFetch) > directoryCacheTTL
        }
        
        if !cachedItems.isEmpty {
            if isStale {
                Task { [weak self] in
                    _ = try? await self?.listDirectoryFromRemoteAsync(directoryId: directoryId)
                }
            }
            return cachedItems
        }
        
        return try await listDirectoryFromRemoteAsync(directoryId: directoryId)
    }
    
    public func listOnlineDirectory(directoryId: String) async throws -> [VirtualFileItem] {
        try await listDirectoryFromRemoteAsync(directoryId: directoryId, remoteOnly: true)
    }

    public func listDirectoryPresentation(directoryId: String) async throws -> DirectoryPresentationListing {
        try await listDirectorySnapshot(directoryId: directoryId, remoteOnly: false)
    }

    public func listDirectoryFromRemoteAsync(directoryId: String, remoteOnly: Bool = false) async throws -> [VirtualFileItem] {
        try await listDirectorySnapshot(directoryId: directoryId, remoteOnly: remoteOnly).items
    }

    private func listDirectorySnapshot(directoryId: String, remoteOnly: Bool) async throws -> DirectoryPresentationListing {
        let remotePath: String
        // DEF-112: 远端为准自愈——目录存在性判定失败 nil→走 else 用 directoryId 兜底，不影响远端语义（§6.2(b) 组7 存在性）
        if let dir = try? database.getDirectory(id: directoryId), !dir.remotePath.isEmpty {
            remotePath = dir.remotePath
        } else {
            remotePath = (directoryId == rootId || directoryId == "/") ? storagePath : directoryId
        }
        // Capture the local namespace before I/O. A slow listing is not proof that
        // an item accepted or changed while that request was in flight disappeared.
        let listingStartedAt = Date()
        let absenceBaseline = try syncManager.withJournalCommit {
            try Dictionary(uniqueKeysWithValues: database.listChildren(parentId: directoryId).map { item in
                (item.id, (identity: try database.stableItemIdentifier(for: item.id),
                           metadata: try syncManager.getMetadataPersistent(fileId: item.id),
                           item: item))
            })
        }
        try DirectMappingBoundary.validate(remotePath, root: storagePath, allowRoot: true)
        let resources = try await storageClient.listDirectoryMetadata(path: remotePath)
        try requireOrdinaryEntries(resources.map(\.displayName))
        
        let items = resources.filter { (try? DirectMappingBoundary.validateName($0.displayName)) != nil }.map { resource -> VirtualFileItem in
            let fullPath: String
            if remotePath == "/" {
                fullPath = "/\(resource.displayName)"
            } else if remotePath.hasSuffix("/") {
                fullPath = "\(remotePath)\(resource.displayName)"
            } else {
                fullPath = "\(remotePath)/\(resource.displayName)"
            }
            
            return VirtualFileItem(
                id: fullPath,
                name: resource.displayName,
                isDirectory: resource.isDirectory,
                size: resource.contentLength,
                modifiedAt: resource.lastModified ?? Date(),
                parentId: directoryId,
                remotePath: fullPath,
                etag: resource.etag
            )
        }
        
        // DEF-112: 远端为准自愈——旧子项枚举失败 nil→空集兜底→跳过差量删除，不影响远端语义（§6.2(b) 组3 枚举查询）
        let previousItems = (try? database.listChildren(parentId: directoryId)) ?? []
        let previousIds = Set(previousItems.map { $0.id })
        let currentIds = Set(items.map { $0.id })
        let deletedIds = previousIds.subtracting(currentIds)
        // Serialize absence cleanup with create acceptance and upload receipts.
        // The authoritative queue/WAL and persisted metadata are rechecked inside
        // the same cross-process lease; missing proof means preserve the item.
        var retainedMissingIds = Set<String>()
        var feedComplete = true
        var retiredForNotification = Set<String>()
        try syncManager.withJournalCommit {
        let currentChildren = Dictionary(uniqueKeysWithValues: try database.listChildren(parentId: directoryId).map { ($0.id, $0) })
        for delId in deletedIds {
            guard let baseline = absenceBaseline[delId],
                  let current = currentChildren[delId],
                  try database.stableItemIdentifier(for: delId) == baseline.identity,
                  current.name == baseline.item.name, current.parentId == baseline.item.parentId,
                  current.modifiedAt == baseline.item.modifiedAt, current.size == baseline.item.size,
                  current.remotePath == baseline.item.remotePath,
                  try syncManager.getMetadataPersistent(fileId: delId) == baseline.metadata
            else { retainedMissingIds.insert(delId); continue }
            let subtree = Set(try database.subtreeItemIds(directoryId: delId)).union([delId])
            if syncManager.hasUnresolvedWALOperation(objectIds: subtree) ||
                subtree.contains(where: { syncManager.hasPendingOperation(fileId: $0) }) {
                retainedMissingIds.insert(delId)
                continue
            }
            // A child may have completed a mutation after the parent listing
            // started, even if the parent row itself did not change.
            if try subtree.contains(where: { id in
                guard let metadata = try syncManager.getMetadataPersistent(fileId: id) else { return false }
                return (metadata.lastSyncTime.map { $0 >= listingStartedAt } ?? false)
                    || (metadata.localModifiedAt.map { $0 >= listingStartedAt } ?? false)
            }) {
                retainedMissingIds.insert(delId)
                continue
            }
            if let meta = try syncManager.getMetadataPersistent(fileId: delId),
               meta.syncStatus.protectsLocalChanges {
                continue
            }
            if try database.getAllDescendantFileIds(directoryId: delId).contains(where: { try syncManager.getMetadataPersistent(fileId: $0)?.syncStatus.protectsLocalChanges == true }) {
                var protected = syncManager.getMetadata(fileId: delId) ?? FileMetadata(fileId: delId, name: previousItems.first(where: { $0.id == delId })?.name ?? delId, parentId: directoryId, isDirectory: true, syncStatus: .conflict)
                protected.syncStatus = .conflict
                syncManager.updateMetadata(protected)
                continue
            }
            let subtreeIds = (try? database.subtreeItemIds(directoryId: delId)) ?? []
            do {
                try database.deleteFile(id: delId)
                try database.deleteDirectory(id: delId)
                retiredForNotification.insert(delId)
            } catch {
                Logger.shared.error(.sync, "Reconciliation VFS row cleanup failed: vaultId=\(vaultId) objectId=\(delId) \(error.localizedDescription)")
            }
            let idsToMarkDeleted = subtreeIds.isEmpty ? [delId] : subtreeIds
            for targetId in idsToMarkDeleted {
                do {
                    try syncManager.confirmExactRemoteDeletion(objectId: targetId)
                } catch {
                    Logger.shared.error(.sync, "Reconciliation failed to mark sync_v2 row deleted: vaultId=\(vaultId) objectId=\(targetId) \(error.localizedDescription)")
                }
            }
            try? cacheManager.removeCachedFile(fileId: delId)
            cacheManager.removeDirectoryCache(forDirectoryPrefix: delId)
            syncManager.removeMetadata(fileId: delId)
            syncManager.removeDirectoryMetadata(forDirectoryPrefix: delId)
            ThumbnailManager.shared.invalidate(fileId: delId)
            DirectoryThumbnailCatalogManager.shared.removeThumbnail(directoryId: directoryId, fileId: delId)
        }
        }
        // Only notify after the journal/VFS writes are committed. The VFS
        // retirement outbox is durable even if the signaling process exits.
        for retiredId in retiredForNotification {
            syncManager.notifyFileChanged(vaultId: vaultId, fileId: retiredId, parentId: directoryId)
        }
        
        // Fail-closed precompute:
        // - Never auto-clear directory `.error` from a parent listing: `.error` is written
        //   for permanent/auth/permission failures and FileMetadata lacks error provenance.
        // - Only auto-clear directory `.conflict` when the directory exists remotely and
        //   neither legacy `sync_queue`, v2 `sync_operations_wal`, nor subtree metadata
        //   retains any unresolved/protected state.
        var staleConflictDirectoryIds: Set<String> = []
        var conflictDirCandidates: [VirtualFileItem] = []
        for dir in items where dir.isDirectory {
            let status = (try? syncManager.getMetadataPersistent(fileId: dir.id))?.syncStatus ?? syncManager.getMetadata(fileId: dir.id)?.syncStatus
            if status == .error {
                Logger.shared.info(.sync, "ℹ️ Retaining directory .error state (parent listing does not confirm permission, authentication, or I/O recovery): vaultId=\(vaultId) dirId=\(dir.id)")
            } else if status == .conflict {
                conflictDirCandidates.append(dir)
            }
        }
        if !conflictDirCandidates.isEmpty, let allMeta = try? syncManager.getAllMetadataPersistent() {
            for dir in conflictDirCandidates {
                guard !syncManager.hasPendingOperation(fileId: dir.id),
                      let subtreeRows = try? database.subtreeItemIds(directoryId: dir.id) else { continue }
                var subtree = Set(subtreeRows)
                subtree.insert(dir.id)
                var walObjectIds = subtree
                for row in allMeta where subtree.contains(row.parentId) {
                    walObjectIds.insert(row.fileId)
                }
                let hasProtectedMeta = allMeta.contains { row in
                    row.fileId != dir.id
                        && (subtree.contains(row.fileId) || subtree.contains(row.parentId))
                        && (row.syncStatus.protectsLocalChanges || syncManager.hasPendingOperation(fileId: row.fileId))
                }
                let hasPendingSubtreeOp = subtree.contains { $0 != dir.id && syncManager.hasPendingOperation(fileId: $0) }
                let hasUnresolvedWAL = syncManager.hasUnresolvedWALOperation(objectIds: walObjectIds)
                if !hasProtectedMeta && !hasPendingSubtreeOp && !hasUnresolvedWAL {
                    staleConflictDirectoryIds.insert(dir.id)
                } else {
                    Logger.shared.info(.sync, "ℹ️ Retaining directory conflict state: vaultId=\(vaultId) dirId=\(dir.id) hasProtectedMeta=\(hasProtectedMeta) hasPendingSubtreeOp=\(hasPendingSubtreeOp) hasUnresolvedWAL=\(hasUnresolvedWAL)")
                }
            }
        }
        
        var acceptedListingItems: [VirtualFileItem] = []
        var suppressedListingIds = Set<String>()
        try syncManager.withJournalCommit {
            let liveChildren = Dictionary(uniqueKeysWithValues: try database.listChildren(parentId: directoryId).map { ($0.id, $0) })
            var metadataToBatch: [FileMetadata] = []
            try database.connection.withTransaction {
                for item in items {
                    // A positive entry from an older listing must not recreate
                    // or rename a row whose identity/namespace changed during I/O.
                    if let baseline = absenceBaseline[item.id] {
                        guard let live = liveChildren[item.id],
                              try database.stableItemIdentifier(for: item.id) == baseline.identity,
                              live.name == baseline.item.name, live.parentId == baseline.item.parentId,
                              live.remotePath == baseline.item.remotePath else {
                            suppressedListingIds.insert(item.id)
                            continue
                        }
                    } else if liveChildren[item.id] != nil {
                        suppressedListingIds.insert(item.id)
                        continue
                    }
                    let previous = try syncManager.getMetadataPersistent(fileId: item.id)
                    if previous?.syncStatus == .pendingDelete { continue }
                    acceptedListingItems.append(item)
                    if var protected = previous, protected.syncStatus.protectsLocalChanges {
                        if item.isDirectory, try database.getDirectory(id: item.id) == nil {
                            try database.insertDirectory(id: item.id, name: item.name, parentId: item.parentId, encryptedId: item.name, remotePath: item.remotePath ?? "", modifiedAt: item.modifiedAt)
                        }
                        protected.remoteModifiedAt = item.modifiedAt
                        protected.remoteETag = item.etag
                        if item.isDirectory && protected.syncStatus == .conflict && staleConflictDirectoryIds.contains(item.id) {
                            protected.syncStatus = .synced
                            Logger.shared.info(.sync, "🧹 Cleared stale directory conflict warning: vaultId=\(vaultId) dirId=\(item.id)")
                        }
                        metadataToBatch.append(protected)
                        continue
                    }
                    if item.isDirectory {
                        try database.insertDirectory(id: item.id, name: item.name, parentId: item.parentId, encryptedId: item.name, remotePath: item.remotePath ?? "", modifiedAt: item.modifiedAt)
                    } else {
                        try database.insertFile(id: item.id, name: item.name, parentId: item.parentId, size: item.size, encryptedName: item.name, remotePath: item.remotePath ?? "", modifiedAt: item.modifiedAt)
                    }
                    let isCached = !item.isDirectory && cacheManager.isCached(fileId: item.id)
                    var metadata = previous ?? FileMetadata(fileId: item.id, name: item.name, parentId: item.parentId,
                        isDirectory: item.isDirectory, syncStatus: item.isDirectory ? .synced : .cloudOnly,
                        remotePath: item.remotePath, size: item.size, remoteModifiedAt: item.modifiedAt, remoteETag: item.etag)
                    metadata.remotePath = item.remotePath
                    metadata.remoteModifiedAt = item.modifiedAt
                    metadata.remoteETag = item.etag
                    // A listing can complete during fetchContents. Only a new revision
                    // may invalidate the in-flight download before its guarded commit.
                    let fetchingSameRevision = previous?.syncStatus == .downloading
                        && ContentRevision.sameStrongETag(previous?.remoteETag, item.etag) && previous?.remotePath == item.remotePath
                    if !item.isDirectory && !fetchingSameRevision {
                        let confirmed = isCached && ContentRevision.sameStrongETag(metadata.etag, item.etag)
                        metadata.syncStatus = confirmed ? .synced : .cloudOnly
                        metadata.downloadProgress = confirmed ? 1 : 0
                        if confirmed { metadata.localPath = cacheManager.localPath(for: item.id).path }
                        if !isCached { metadata.size = item.size }
                    }
                    metadataToBatch.append(metadata)
                }
            }
            if !metadataToBatch.isEmpty { try syncManager.updateMetadataBatchPersistent(metadataToBatch) }
            do { try syncManager.recordEnumeratedItems(acceptedListingItems) }
            catch { feedComplete = false; Logger.shared.error(.sync, "Directory enumeration persistence failed: \(error.localizedDescription)") }
        }

        directoryCacheLock.withLock {
            directoryCacheTimestamps[directoryId] = Date()
        }
        
        if remoteOnly { return DirectoryPresentationListing(items: items, isComplete: true) }
        var mergedItems = acceptedListingItems.compactMap { item -> VirtualFileItem? in
            if let meta = syncManager.getMetadata(fileId: item.id), meta.syncStatus == .pendingDelete {
                return nil
            }
            var localItem = (try? getItem(id: item.id)) ?? item
            if let metadata = syncManager.getMetadata(fileId: item.id) {
                localItem.syncStatus = metadata.syncStatus
                localItem.etag = metadata.etag
                localItem.localPath = metadata.localPath
            }
            return localItem
        }
        // Publish retained, concurrent local children to Finder rather than
        // letting a stale listing drop their icons. Online-only browsing has
        // already returned the unmodified remote snapshot above.
        for prev in try database.listChildren(parentId: directoryId) {
            if !currentIds.contains(prev.id) || suppressedListingIds.contains(prev.id) {
                if retainedMissingIds.contains(prev.id) || suppressedListingIds.contains(prev.id) || absenceBaseline[prev.id] == nil {
                    var retained = prev
                    if let meta = try syncManager.getMetadataPersistent(fileId: prev.id) {
                        if meta.syncStatus == .pendingDelete { continue }
                        retained.syncStatus = meta.syncStatus
                        retained.etag = meta.etag
                        retained.localPath = meta.localPath
                    }
                    mergedItems.append(retained)
                    continue
                }
                if let meta = syncManager.getMetadata(fileId: prev.id),
                   meta.syncStatus.protectsLocalChanges {
                    var protected = prev
                    protected.syncStatus = meta.syncStatus
                    protected.etag = meta.etag
                    mergedItems.append(protected)
                }
            }
        }
        return DirectoryPresentationListing(items: mergedItems, isComplete: feedComplete)
    }
    
    // MARK: - 目录创建
    
    public func createDirectory(name: String, parentId: String) async throws -> VirtualFileItem {
        try DirectMappingBoundary.validateName(name)
        let remotePath: String
        // DEF-112: 远端为准自愈——父目录存在性判定失败 nil→走 else 用 parentId 兜底，不影响远端语义（§6.2(b) 组7 存在性）
        if let parent = try? database.getDirectory(id: parentId) {
            let pPath = parent.remotePath.isEmpty ? parent.id : parent.remotePath
            if pPath == "/" || pPath.isEmpty || pPath == rootId {
                remotePath = rootChildPath(name)
            } else if pPath.hasSuffix("/") {
                remotePath = "\(pPath)\(name)"
            } else {
                remotePath = "\(pPath)/\(name)"
            }
        } else {
            if parentId == rootId || parentId == "/" || parentId.isEmpty {
                remotePath = rootChildPath(name)
            } else if parentId.hasSuffix("/") {
                remotePath = "\(parentId)\(name)"
            } else {
                remotePath = "\(parentId)/\(name)"
            }
        }
        
        try DirectMappingBoundary.validate(remotePath, root: storagePath)
        let opId = operationManager.addOperation(type: .create, fileName: name, filePath: remotePath)
        do {
            operationManager.updateOperation(id: opId, status: .inProgress)
            try await storageClient.createDirectory(path: remotePath)
        } catch {
            operationManager.updateOperation(id: opId, status: .failed, errorMessage: error.localizedDescription)
            throw VFSError.directoryCreationFailed(error.localizedDescription)
        }
        
        let dirId = remotePath
        // DEF-112: 远端为准自愈——远端已创建后本地登记失败→下次枚举对账补登，不影响远端语义（§6.2(b) 组5 写入记录）
        try? database.insertDirectory(id: dirId, name: name, parentId: parentId, encryptedId: name, remotePath: remotePath)
        
        let metadata = FileMetadata(
            fileId: dirId,
            name: name,
            parentId: parentId,
            isDirectory: true,
            syncStatus: .synced,
            remotePath: remotePath,
            localModifiedAt: Date(),
            remoteModifiedAt: Date()
        )
        syncManager.updateMetadata(metadata)
        operationManager.updateOperation(id: opId, status: .completed)
        
        return VirtualFileItem(
            id: dirId,
            name: name,
            isDirectory: true,
            size: 0,
            modifiedAt: Date(),
            parentId: parentId,
            syncStatus: .synced,
            remotePath: remotePath
        )
    }
    
    // MARK: - 上传
    
    public func uploadFile(localURL: URL, name: String, parentId: String) async throws -> VirtualFileItem {
        try await uploadFile(localURL: localURL, name: name, parentId: parentId, mode: .createIfAbsent)
    }

    public func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?) async throws -> VirtualFileItem {
        try await uploadFile(localURL: localURL, name: name, parentId: parentId, expectedETag: expectedETag, progress: nil)
    }

    public func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        let mode: StorageWriteMode
        if let etag = expectedETag {
            mode = .replace(expectedETag: etag)
        } else {
            mode = .createIfAbsent
        }
        return try await uploadFile(localURL: localURL, name: name, parentId: parentId, mode: mode, progress: progress)
    }

    public func uploadFile(localURL: URL, name: String, parentId: String, mode: StorageWriteMode) async throws -> VirtualFileItem {
        try await uploadFile(localURL: localURL, name: name, parentId: parentId, mode: mode, progress: nil)
    }

    public func uploadFile(localURL: URL, name: String, parentId: String, mode: StorageWriteMode, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        try DirectMappingBoundary.validateName(name)
        let attrs = try? FileManager.default.attributesOfItem(atPath: localURL.path)
        let fileSize = attrs?[.size] as? UInt64 ?? 0
        
        let remoteFilePath: String
        // DEF-112: 远端为准自愈——父目录存在性判定失败 nil→走 else 用 parentId 兜底，不影响远端语义（§6.2(b) 组7 存在性）
        if let parent = try? database.getDirectory(id: parentId) {
            if parent.remotePath == "/" {
                remoteFilePath = rootChildPath(name)
            } else if parent.remotePath.hasSuffix("/") {
                remoteFilePath = "\(parent.remotePath)\(name)"
            } else {
                remoteFilePath = "\(parent.remotePath)/\(name)"
            }
        } else {
            if parentId == rootId || parentId == "/" {
                remoteFilePath = rootChildPath(name)
            } else if parentId.hasSuffix("/") {
                remoteFilePath = "\(parentId)\(name)"
            } else {
                remoteFilePath = "\(parentId)/\(name)"
            }
        }
        
        try DirectMappingBoundary.validate(remoteFilePath, root: storagePath)
        let fileId = remoteFilePath
        let cachePath = cacheManager.localPath(for: fileId).path
        let opId = operationManager.addOperation(type: .upload, fileName: name, filePath: remoteFilePath)
        let parentDir = URL(fileURLWithPath: remoteFilePath).deletingLastPathComponent().path
        if parentDir != "/" && !parentDir.isEmpty {
            try? await storageClient.createDirectory(path: parentDir)
        }
        
        let committedETag: String?
        do {
            committedETag = try await storageClient.uploadFile(localURL: localURL, to: remoteFilePath, mode: mode) { p in
                self.operationManager.updateProgress(id: opId, progress: p)
                progress?(p)
            }
        } catch {
            operationManager.updateOperation(id: opId, status: .failed, errorMessage: error.localizedDescription)
            if (error as? StorageError)?.isPreconditionFailure == true {
                // DEF-042②：try?→do/catch+Logger；cacheFile 失败 localPath=nil（不指向虚构路径）
                do {
                    try cacheManager.cacheFile(fileId: fileId, from: localURL)
                } catch {
                    Logger.shared.warning(.sync, "createIfAbsent cacheFile(412) failed: \(fileId): \(error)")
                }
                let cachedOK = cacheManager.isCached(fileId: fileId)
                let conflictMeta = FileMetadata(
                    fileId: fileId,
                    name: name,
                    parentId: parentId,
                    isDirectory: false,
                    syncStatus: .conflict,
                    localPath: cachedOK ? cachePath : nil,
                    remotePath: remoteFilePath,
                    size: Int64(fileSize),
                    localModifiedAt: Date()
                )
                syncManager.updateMetadata(conflictMeta)
                // REQ001-C.4.2 / AD-20 O-1：412 自动分叉（sync-spec §4.2 四步，非加密分支）
                // 范围门限：C.4.2=modifyContent(.replace)；createIfAbsent 的 412=「文件已存在」属 C.4.1（AD-20 O-4），
                // 仅保留冲突标记+throw，不分叉。
                // R1 返修：do/catch 替代 try?。成功→返回分叉后原对象（不再 rethrow 412）；
                // 失败→rethrow 原 412（download-first 保证零副作用，Execution 保留重试幂等分叉）。
                if case .replace = mode {
                    let uploadError = error
                    let resolver = SyncConflictResolver()
                    do {
                        let forkedETag = try await resolver.autoForkOnPreconditionFailure(
                            fileId: fileId,
                            storageClient: storageClient,
                            isEncrypted: false,
                            vaultId: nil,
                            downloadConflict: { _, _, _ in
                                throw SyncError.operationFailed("Non-encrypted fork downloads via storageClient")
                            },
                            syncManager: syncManager,
                            cacheManager: cacheManager)
                        // 分叉成功：412 已被消费。persistRestored 已将原对象转 .synced + 远端 ETag。
                        let forkedMeta = syncManager.getMetadata(fileId: fileId)
                        // DEF-112: 远端为准自愈——冲突分叉后本地登记失败→下次枚举对账补登，不影响远端语义（§6.2(b) 组5 写入记录）
                        try? database.insertFile(id: fileId, name: name, parentId: parentId, size: Int64(fileSize), encryptedName: name, remotePath: remoteFilePath)
                        operationManager.updateOperation(id: opId, status: .completed)
                        // DEF-118（C.4.2 🟢3）：下行 return 的 size=本地新内容大小（Int64(fileSize)，非远端版本大小）；
                        // 语义可接受——persistRestored 已把远端字节发布到 cachePath，size 沿用本地待上传副本大小。
                        return VirtualFileItem(
                            id: fileId,
                            name: name,
                            isDirectory: false,
                            size: Int64(fileSize),
                            modifiedAt: forkedMeta?.localModifiedAt ?? Date(),
                            parentId: parentId,
                            syncStatus: .synced,
                            localPath: cachePath,
                            remotePath: remoteFilePath,
                            etag: forkedETag ?? forkedMeta?.etag)
                    } catch {
                        // 分叉失败（download-first 保证零副作用）：保留 .conflict 标记，rethrow 原 412
                        throw uploadError
                    }
                }
            }
            throw error
        }
        
        // DEF-112: 远端为准自愈——远端已上传后本地登记失败→下次枚举对账补登，不影响远端语义（§6.2(b) 组5 写入记录）
        try? database.insertFile(id: fileId, name: name, parentId: parentId, size: Int64(fileSize), encryptedName: name, remotePath: remoteFilePath)

        // The caller still owns the input. When Finder manages materialization,
        // a successful direct upload must not create a permanent plaintext copy.
        if !cacheManager.systemManagedStorage {
            do {
                try cacheManager.cacheFile(fileId: fileId, from: localURL)
            } catch {
                Logger.shared.warning(.sync, "createIfAbsent cacheFile failed: \(fileId): \(error)")
            }
        }
        let cachedOK = !cacheManager.systemManagedStorage && cacheManager.isCached(fileId: fileId)
        let committedStatus: SyncStatus = cacheManager.systemManagedStorage ? .cloudOnly : .synced
        let metadata = FileMetadata(
            fileId: fileId,
            name: name,
            parentId: parentId,
            isDirectory: false,
            syncStatus: committedStatus,
            localPath: cachedOK ? cachePath : nil,
            remotePath: remoteFilePath,
            size: Int64(fileSize),
            localModifiedAt: Date(),
            remoteModifiedAt: Date(),
            etag: committedETag,
            remoteETag: committedETag,
            lastSyncTime: Date()
        )
        syncManager.updateMetadata(metadata)
        operationManager.updateOperation(id: opId, status: .completed)

        return VirtualFileItem(
            id: fileId,
            name: name,
            isDirectory: false,
            size: Int64(fileSize),
            modifiedAt: Date(),
            parentId: parentId,
            syncStatus: committedStatus,
            localPath: cachedOK ? cachePath : nil,
            remotePath: remoteFilePath,
            etag: committedETag
        )
    }
    
    // MARK: - 下载
    
    public func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)? = nil) async throws {
        _ = try await downloadFile(fileId: fileId, to: destinationURL, expectedETag: nil, progress: progress)
    }

    public func downloadFile(fileId: String, to destinationURL: URL, expectedETag: String?, progress: ((Double) -> Void)? = nil) async throws -> String? {
        let parentDir = destinationURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parentDir.path) {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }
        
        let file = try database.getFile(id: fileId)
        let remotePath = file?.remotePath ?? fileId
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = destinationURL.deletingLastPathComponent().appendingPathComponent("download-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try DirectMappingBoundary.validate(remotePath, root: storagePath)
        let remoteRevisionAtStart = try syncManager.getMetadataPersistent(fileId: fileId)?.remoteETag
        let deliveredETag = try await storageClient.downloadFile(path: remotePath, to: temporary, expectedETag: expectedETag) { progress?($0) }
        try syncManager.withJournalCommit {
            var metadata = try syncManager.getMetadataPersistent(fileId: fileId) ?? FileMetadata(fileId: fileId, name: file?.name ?? destinationURL.lastPathComponent, parentId: file?.parentId ?? rootId, isDirectory: false, syncStatus: .synced)
            let pending = try syncManager.queue.itemsForFilePersistent(fileId: fileId)
            let protectsEdit = metadata.syncStatus.protectsLocalChanges || !pending.isEmpty
            if protectsEdit && (metadata.localPath == destinationURL.path || cacheManager.localPath(for: fileId).standardizedFileURL == destinationURL.standardizedFileURL) {
                throw SyncError.operationFailed("A newer local edit arrived during download")
            }
            guard rename(temporary.path, destinationURL.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if !protectsEdit {
                metadata.etag = deliveredETag
                // Record verified hydration as the accepted revision only if
                // no later directory observation changed remote authority.
                if metadata.remoteETag == remoteRevisionAtStart, let deliveredETag {
                    metadata.remoteETag = deliveredETag
                }
                metadata.remotePath = remotePath
                metadata.syncStatus = .synced
                metadata.localPath = destinationURL.path
                metadata.lastSyncTime = Date()
                try syncManager.updateMetadataPersistent(metadata)
            }
        }
        return deliveredETag
    }

    public func readRange(fileId: String, range: ClosedRange<Int64>) async throws -> Data {
        try await readRange(fileId: fileId, range: range, expectedETag: nil)
    }

    public func readRange(fileId: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        let file = try database.getFile(id: fileId)
        let remotePath = file?.remotePath ?? fileId
        try DirectMappingBoundary.validate(remotePath, root: storagePath)
        return try await storageClient.downloadRange(path: remotePath, range: range, expectedETag: expectedETag)
    }
    
    // MARK: - 删除
    
    public func delete(itemId: String) async throws {
        guard itemId != rootId else { throw StorageError.invalidOperation }
        // DEF-112: 远端为准自愈——文件存在性判定失败 nil→走目录分支，不影响远端语义（§6.2(b) 组7 存在性）
        var fileRecord = try? database.getFile(id: itemId)
        if fileRecord == nil && !itemId.hasPrefix("/") {
            // DEF-112: 远端为准自愈——文件存在性回退查询失败 nil→走目录分支（§6.2(b) 组7 存在性）
            fileRecord = try? database.getFile(id: "/\(itemId)")
        } else if fileRecord == nil && itemId.hasPrefix("/") {
            // DEF-112: 远端为准自愈——文件存在性回退查询失败 nil→走目录分支（§6.2(b) 组7 存在性）
            fileRecord = try? database.getFile(id: String(itemId.dropFirst()))
        }
        if let file = fileRecord {
            let effectiveRemotePath = file.remotePath.isEmpty ? (file.id.hasPrefix("/") ? file.id : "/\(file.id)") : file.remotePath
            let fileName = URL(fileURLWithPath: itemId).lastPathComponent
            let opId = operationManager.addOperation(type: .delete, fileName: fileName, filePath: effectiveRemotePath)
            operationManager.updateOperation(id: opId, status: .inProgress)
            
            let deletionMetadata = try syncManager.getMetadataPersistent(fileId: file.id)
            guard !syncManager.hasPendingOperation(fileId: file.id),
                  !syncManager.hasUnresolvedWALOperation(objectIds: [file.id]) else {
                throw StorageError.notSupported("Wait for pending direct-file operations before deleting")
            }
            if deletionMetadata?.syncStatus != .localOnly {
                let baselineETag = deletionMetadata?.remoteETag ?? deletionMetadata?.etag
                let revision = try StorageContentVerification.mutationETag(baselineETag, required: storageClient.requiresETagForUpdate)
                try DirectMappingBoundary.validate(effectiveRemotePath, root: storagePath)
                try await storageClient.delete(path: effectiveRemotePath, expectedETag: revision)
            }
            do {
                try database.deleteFile(id: file.id)
                if itemId != file.id { try database.deleteFile(id: itemId) }
            } catch {
                Logger.shared.error(.sync, "File deletion VFS cleanup failed: vaultId=\(vaultId) objectId=\(file.id) \(error.localizedDescription)")
            }
            do {
                try syncManager.confirmExactRemoteDeletion(objectId: file.id)
                if itemId != file.id { try syncManager.confirmExactRemoteDeletion(objectId: itemId) }
            } catch {
                Logger.shared.error(.sync, "File deletion failed to mark sync_v2 row deleted: vaultId=\(vaultId) objectId=\(file.id) \(error.localizedDescription)")
            }
            try? cacheManager.removeCachedFile(fileId: file.id)
            try? cacheManager.removeCachedFile(fileId: itemId)
            syncManager.removeMetadata(fileId: file.id)
            syncManager.removeMetadata(fileId: itemId)
            operationManager.updateOperation(id: opId, status: .completed)
            return
        }
        
        // DEF-112: 远端为准自愈——目录存在性判定失败 nil→走兜底远端删，不影响远端语义（§6.2(b) 组7 存在性）
        var dirRecord = try? database.getDirectory(id: itemId)
        if dirRecord == nil && !itemId.hasPrefix("/") {
            // DEF-112: 远端为准自愈——目录存在性回退查询失败 nil→走兜底远端删（§6.2(b) 组7 存在性）
            dirRecord = try? database.getDirectory(id: "/\(itemId)")
        } else if dirRecord == nil && itemId.hasPrefix("/") {
            // DEF-112: 远端为准自愈——目录存在性回退查询失败 nil→走兜底远端删（§6.2(b) 组7 存在性）
            dirRecord = try? database.getDirectory(id: String(itemId.dropFirst()))
        }
        if let directory = dirRecord {
            let effectiveRemotePath = directory.remotePath.isEmpty ? (directory.id.hasPrefix("/") ? directory.id : "/\(directory.id)") : directory.remotePath
            let metadata = try syncManager.getMetadataPersistent(fileId: directory.id)
            try requireSettledDirectSubtree(directory.id)
            if metadata?.syncStatus != .localOnly {
                let revision = StorageContentVerification.collectionDeletionETag(metadata?.remoteETag ?? metadata?.etag)
                try DirectMappingBoundary.validate(effectiveRemotePath, root: storagePath)
                try await verifyOrdinarySubtree(effectiveRemotePath)
                do { try await storageClient.delete(path: effectiveRemotePath, expectedETag: revision) }
                catch {
                    if revision == nil, StorageContentVerification.deletionOutcomeIsUncertain(error) {
                        throw StorageError.indeterminateMutation("Collection DELETE must be checked before retrying")
                    }
                    throw error
                }
            }
            let childFileIds = try database.getAllDescendantFileIds(directoryId: directory.id)
            let subtreeIds = (try? database.subtreeItemIds(directoryId: directory.id)) ?? []
            for childId in childFileIds {
                try? cacheManager.removeCachedFile(fileId: childId)
                syncManager.removeMetadata(fileId: childId)
                ThumbnailManager.shared.invalidate(fileId: childId)
            }
            do {
                try database.deleteDirectory(id: directory.id)
                if itemId != directory.id { try database.deleteDirectory(id: itemId) }
            } catch {
                Logger.shared.error(.sync, "Directory deletion VFS cleanup failed: vaultId=\(vaultId) objectId=\(directory.id) \(error.localizedDescription)")
            }
            var deletedTargets = Set(subtreeIds.isEmpty ? [directory.id] : subtreeIds)
            deletedTargets.insert(directory.id)
            deletedTargets.insert(itemId)
            for targetId in deletedTargets {
                do {
                    try syncManager.confirmExactRemoteDeletion(objectId: targetId)
                } catch {
                    Logger.shared.error(.sync, "Directory deletion failed to mark sync_v2 row deleted: vaultId=\(vaultId) objectId=\(targetId) \(error.localizedDescription)")
                }
            }
            cacheManager.removeDirectoryCache(forDirectoryPrefix: directory.id)
            cacheManager.removeDirectoryCache(forDirectoryPrefix: itemId)
            syncManager.removeDirectoryMetadata(forDirectoryPrefix: directory.id)
            syncManager.removeDirectoryMetadata(forDirectoryPrefix: itemId)
            syncManager.removeMetadata(fileId: directory.id)
            syncManager.removeMetadata(fileId: itemId)
            return
        }
        
        let remotePath = itemId
        try DirectMappingBoundary.validate(remotePath, root: storagePath)
        let revision = try StorageContentVerification.mutationETag(try syncManager.getMetadataPersistent(fileId: itemId)?.etag, required: storageClient.requiresETagForUpdate)
        if storageClient.requiresETagForUpdate, (try syncManager.getMetadataPersistent(fileId: itemId))?.isDirectory != false {
            throw StorageError.serverError(statusCode: 412, message: "Unknown deletion target cannot be safely classified")
        }
        try await storageClient.delete(path: remotePath, expectedETag: revision)
        try? cacheManager.removeCachedFile(fileId: itemId)
        cacheManager.removeDirectoryCache(forDirectoryPrefix: itemId)
        syncManager.removeDirectoryMetadata(forDirectoryPrefix: itemId)
        syncManager.removeMetadata(fileId: itemId)
    }
    
    // MARK: - 移动与重命名
    
    public func moveItem(itemId: String, newParentId: String, newName: String? = nil) async throws -> VirtualFileItem {
        try await moveItem(itemId: itemId, newParentId: newParentId, newName: newName, validateDirectory: nil)
    }

    public func moveItem(itemId: String, newParentId: String, newName: String?,
                         validateDirectory: ((VirtualFileItem) throws -> Void)?) async throws -> VirtualFileItem {
        let sourcePath: String
        let itemName: String
        let isDirectory: Bool
        var fileSize: Int64 = 0
        
        // DEF-112: 远端为准自愈——文件存在性判定失败 nil→走目录分支，不影响远端语义（§6.2(b) 组7 存在性）
        var fileRecord = try? database.getFile(id: itemId)
        if fileRecord == nil && !itemId.hasPrefix("/") {
            // DEF-112: 远端为准自愈——文件存在性回退查询失败 nil→走目录分支（§6.2(b) 组7 存在性）
            fileRecord = try? database.getFile(id: "/\(itemId)")
        }
        // DEF-112: 远端为准自愈——目录存在性判定失败 nil→走兜底路径，不影响远端语义（§6.2(b) 组7 存在性）
        var dirRecord = try? database.getDirectory(id: itemId)
        if dirRecord == nil && !itemId.hasPrefix("/") {
            // DEF-112: 远端为准自愈——目录存在性回退查询失败 nil→走兜底路径（§6.2(b) 组7 存在性）
            dirRecord = try? database.getDirectory(id: "/\(itemId)")
        }
        
        if let file = fileRecord {
            sourcePath = file.remotePath.isEmpty ? (file.id.hasPrefix("/") ? file.id : "/\(file.id)") : file.remotePath
            itemName = newName ?? file.name
            isDirectory = false
            fileSize = file.size
        } else if let directory = dirRecord {
            sourcePath = directory.remotePath.isEmpty ? (directory.id.hasPrefix("/") ? directory.id : "/\(directory.id)") : directory.remotePath
            itemName = newName ?? directory.name
            isDirectory = true
        } else {
            sourcePath = itemId.hasPrefix("/") ? itemId : "/\(itemId)"
            itemName = newName ?? URL(fileURLWithPath: itemId).lastPathComponent
            if let meta = syncManager.getMetadata(fileId: itemId) {
                isDirectory = meta.isDirectory
            } else {
                isDirectory = itemId.hasSuffix("/")
            }
        }
        
        let destinationPath: String
        // DEF-112: 远端为准自愈——目标父目录存在性判定失败 nil→走 else 用 newParentId 兜底，不影响远端语义（§6.2(b) 组7 存在性）
        if let parent = try? database.getDirectory(id: newParentId) {
            let parentPath = parent.remotePath.isEmpty ? (parent.id.hasPrefix("/") ? parent.id : "/\(parent.id)") : parent.remotePath
            if parentPath == "/" || parentPath == rootId || parentPath.isEmpty {
                destinationPath = rootChildPath(itemName)
            } else {
                let trimmed = parentPath.hasSuffix("/") ? String(parentPath.dropLast()) : parentPath
                destinationPath = "\(trimmed)/\(itemName)"
            }
        } else {
            if newParentId == rootId || newParentId == "/" {
                destinationPath = rootChildPath(itemName)
            } else {
                let cleanParent = newParentId.hasPrefix("/") ? newParentId : "/\(newParentId)"
                let trimmed = cleanParent.hasSuffix("/") ? String(cleanParent.dropLast()) : cleanParent
                destinationPath = "\(trimmed)/\(itemName)"
            }
        }
        
        try DirectMappingBoundary.validateName(itemName)
        try DirectMappingBoundary.validate(sourcePath, root: storagePath)
        try DirectMappingBoundary.validate(destinationPath, root: storagePath)
        if sourcePath == destinationPath {
            guard let unchanged = try getItem(id: itemId) else { throw VFSError.itemNotFound }
            return unchanged
        }
        let opId = operationManager.addOperation(type: .move, fileName: itemName, filePath: destinationPath)
        var queuedMove = false
        var movedRevision: String? = nil
        var moveExpectedETag: String? = nil  // REQ001-C.4.3: hoist 供 commitMove expectedBaseETag
        let wasCached = cacheManager.isCached(fileId: itemId)
        let oldMeta = try syncManager.getMetadataPersistent(fileId: itemId)
        if isDirectory {
            try syncManager.withJournalCommit {
                guard let current = try getItem(id: itemId), current.isDirectory,
                      current.remotePath == sourcePath else { throw VFSError.itemNotFound }
                try requireSettledDirectSubtree(dirRecord?.id ?? itemId)
                try validateDirectory?(current)
            }
        }
        let acceptedSourceStableId = try? database.stableItemIdentifier(for: itemId)
        // DEF-042①：移除 .nosync 后缀检查——显式 MOVE 应让远端跟随路径变更，
        // 远端 MOVE 后被 *.nosync 内置忽略规则吸收（D-09「不追溯删除」适用规则变更不适用显式 MOVE）。
        let isLocalOnly = (oldMeta?.syncStatus == .localOnly)
        let isPending = syncManager.hasPendingUpload(fileId: itemId) || itemId.hasPrefix("pending_") || (oldMeta?.syncStatus == .pendingUpload)
        if isLocalOnly {
            Logger.shared.info(.sync, "DirectMappingVFS moveItem: Item is localOnly, skipping remote storageClient.move")
        } else if isPending {
            switch try syncManager.relocatePendingUploadForRename(
                oldObjectId: itemId, newObjectId: destinationPath,
                oldRemotePath: sourcePath, newParentId: newParentId,
                newName: itemName, newRemotePath: destinationPath,
                isEncrypted: false) {
            case .relocated(let relocated):
                return relocated
            case .claimedInFlight, .notApplicable:
                syncManager.updatePendingOperation(oldFileId: itemId, newFileId: destinationPath, newRemotePath: destinationPath, newName: itemName, newParentId: newParentId, sourceRemotePath: sourcePath)
            }
        } else {
            do {
                operationManager.updateOperation(id: opId, status: .inProgress)
                let baselineETag = oldMeta?.remoteETag ?? oldMeta?.etag
                let revision = try StorageContentVerification.mutationETag(baselineETag, required: !isDirectory && storageClient.requiresETagForUpdate)
                moveExpectedETag = revision
                if isDirectory { try await verifyOrdinarySubtree(sourcePath) }
                movedRevision = try await storageClient.moveWithRevision(from: sourcePath, to: destinationPath, expectedETag: revision)
            } catch {
                guard VFSOperationErrorPolicy.permitsOfflineRetry(error) else { throw error }
                // AD-49 R-2A：抑制 enqueuePersistent(.move)——D.2.1 执行器已覆盖 move 重试（WALExecution L61-63 mapOperation）
                queuedMove = true
            }
        }
        
        let newFileId = destinationPath
        let targetSyncStatus: SyncStatus
        if isDirectory {
            targetSyncStatus = isLocalOnly ? .localOnly : (queuedMove ? .pendingMove : (isPending ? .pendingUpload : .synced))
            try cacheManager.moveDirectoryCache(from: itemId, to: newFileId)
            try database.connection.withTransaction {
                // 子孙快照必须与目录换键及 alias 写入共享同一个 BEGIN IMMEDIATE；
                // 事务外读取会在快照与换键之间漏掉并发新增/移动的子孙身份。
                let subtreeIds = try database.subtreeItemIds(directoryId: itemId)
                try database.moveDirectory(oldId: itemId, newId: newFileId, newName: itemName, newParentId: newParentId, newRemotePath: destinationPath)
                // DirectMapping 的目录换键会同时改变所有子孙路径；逐一保留稳定身份，而非只映射根目录。
                for oldSubtreeId in subtreeIds {
                    let suffix = oldSubtreeId.hasPrefix(itemId) ? String(oldSubtreeId.dropFirst(itemId.count)) : ""
                    try database.recordItemAlias(from: oldSubtreeId, to: newFileId + suffix)
                }
            }
            syncManager.moveDirectoryMetadata(from: itemId, to: newFileId, newParentId: newParentId, newName: itemName, newRemotePath: destinationPath)
            if var metadata = syncManager.getMetadata(fileId: newFileId) {
                metadata.syncStatus = targetSyncStatus
                syncManager.updateMetadata(metadata)
            }
        } else {
            // VFS 换键与稳定标识必须同生共死；否则重启后旧 FP ID 会失去解析目标。
            try database.connection.withTransaction {
                let targetRowAlreadyExists = try database.getFile(id: newFileId) != nil
                try database.deleteFile(id: itemId, preservingIdentityForRekey: true)
                try database.insertFile(id: newFileId, name: itemName, parentId: newParentId, size: fileSize, encryptedName: itemName, remotePath: destinationPath)
                // 只有目标行原本不存在时，insertFile 才会在本事务登记未发布的临时身份。
                // 若目标已有行，其身份可能已发布，必须退役保留而非删除。
                try database.recordItemAlias(from: itemId, to: newFileId, discardTargetIdentity: !targetRowAlreadyExists)
            }
            var cacheMoved = false
            if cacheManager.isCached(fileId: itemId) {
                do {
                    try cacheManager.moveCache(from: itemId, to: newFileId)
                    cacheMoved = true
                } catch {
                    Logger.shared.warning(.sync, "moveItem moveCache failed: \(itemId) → \(newFileId): \(error)")
                }
            }
            targetSyncStatus = isLocalOnly ? .localOnly : (queuedMove ? .pendingMove : (isPending ? .pendingUpload : (wasCached ? .synced : (oldMeta?.syncStatus ?? .cloudOnly))))
            syncManager.moveMetadata(
                from: itemId,
                to: newFileId,
                newParentId: newParentId,
                newName: itemName,
                newRemotePath: destinationPath,
                fallbackStatus: targetSyncStatus
            )
            if var metadata = try syncManager.getMetadataPersistent(fileId: newFileId) {
                let oldCachePath = cacheManager.localPath(for: itemId).path
                if metadata.localPath == oldCachePath {
                    // DEF-042②：moveCache 失败→localPath=nil（不保留 oldCachePath 悬空）
                    metadata.localPath = cacheMoved ? cacheManager.localPath(for: newFileId).path : nil
                }
                if let tag = try? StorageContentVerification.mutationETag(movedRevision, required: true) {
                    metadata.remoteETag = tag
                    if oldMeta?.syncStatus == .synced && oldMeta?.etag == (oldMeta?.remoteETag ?? oldMeta?.etag) { metadata.etag = tag }
                }
                try syncManager.updateMetadataPersistent(metadata)
            }
        }
        // REQ001-C.4.3: WAL move 行登记（AD-50 同事务安全换键）——失败容忍=log 不 throw（远端已生效不得回滚远端事实）
        // AD-67 R-5：七处裸 try? 改 do/catch+Logger（commitMove 失败=WAL 登记丢失必须可观测）
        if isLocalOnly {
            do {
                try syncManager.relocateLocalOnlyCreatePayload(
                    oldObjectId: itemId, newObjectId: newFileId,
                    newName: itemName, newParentId: newParentId,
                    newTargetPath: destinationPath)
            } catch {
                Logger.shared.warning(.sync, "moveItem local-only payload owner relocation failed: \(itemId) → \(newFileId): \(error)")
            }
            // AD-67 R-3：isLocalOnly=纯本地改名——换键+pending 重写照做，但不写 WAL move 行（远端无此物=毒行）
            do {
                _ = try syncManager.commitMove(oldObjectId: itemId, newObjectId: newFileId, parentId: newParentId,
                                               name: itemName, isDirectory: isDirectory, sourcePath: sourcePath,
                                               targetPath: destinationPath, expectedBaseETag: oldMeta?.remoteETag ?? oldMeta?.etag,
                                               confirmed: false, suppressMoveOperation: true,
                                               previousParentId: oldMeta?.parentId)
            } catch {
                Logger.shared.warning(.sync, "🟥 moveItem commitMove(isLocalOnly) failed: \(itemId) → \(newFileId): \(error)")
            }
        } else if isPending {
            do {
                try syncManager.recordPendingMovePresentation(
                    oldObjectId: itemId,
                    oldParentId: oldMeta?.parentId ?? fileRecord?.parentId ?? dirRecord?.parentId ?? "ROOT",
                    newParentId: newParentId, sourceStableId: acceptedSourceStableId)
            } catch {
                Logger.shared.warning(.sync, "🟥 moveItem pending presentation failed: \(itemId) → \(newFileId): \(error)")
            }
        } else if queuedMove {
            do {
                _ = try syncManager.commitMove(oldObjectId: itemId, newObjectId: newFileId, parentId: newParentId,
                                               name: itemName, isDirectory: isDirectory, sourcePath: sourcePath,
                                               targetPath: destinationPath, expectedBaseETag: oldMeta?.remoteETag ?? oldMeta?.etag,
                                               confirmed: false, previousParentId: oldMeta?.parentId)
            } catch {
                Logger.shared.warning(.sync, "🟥 moveItem commitMove(queuedMove) failed: \(itemId) → \(newFileId): \(error)")
            }
        } else {
            do {
                // AD-67 R-2：在线 move 成功→透传远端新 ETag（清洗后）刷新 sync_items.etag，防陈旧基线假性 412
                let movedCleanETag = (try? StorageContentVerification.mutationETag(movedRevision, required: true)) ?? nil
                let confirmedOwner: String?
                if isDirectory, let sourceOwner = acceptedSourceStableId,
                   try database.stableItemIdentifier(for: newFileId) == sourceOwner {
                    confirmedOwner = sourceOwner
                } else { confirmedOwner = nil }
                _ = try syncManager.commitMove(oldObjectId: itemId, newObjectId: newFileId, parentId: newParentId,
                                               name: itemName, isDirectory: isDirectory, sourcePath: sourcePath,
                                               targetPath: destinationPath, expectedBaseETag: moveExpectedETag,
                                               confirmed: true, resultETag: movedCleanETag,
                                               previousParentId: oldMeta?.parentId,
                                               confirmedSourceStableId: confirmedOwner)
            } catch {
                Logger.shared.warning(.sync, "🟥 moveItem commitMove(online confirmed) failed: \(itemId) → \(newFileId): \(error)")
            }
        }
        operationManager.updateOperation(id: opId, status: queuedMove || isPending ? .pending : .completed)
        if queuedMove { syncManager.processSyncQueue() }
        
        return VirtualFileItem(
            id: newFileId,
            name: itemName,
            isDirectory: isDirectory,
            size: fileSize,
            modifiedAt: Date(),
            parentId: newParentId,
            syncStatus: targetSyncStatus,
            remotePath: destinationPath
        )
    }
    
    // MARK: - 复制
    
    public func copyItem(itemId: String, newParentId: String, newName: String? = nil) async throws -> VirtualFileItem {
        try await copyItemInternal(itemId: itemId, newParentId: newParentId, newName: newName, cachedContentOverride: nil, expectedSourceETag: nil)
    }
    public func copyItem(itemId: String, newParentId: String, newName: String?, cachedContentOverride: String, expectedSourceETag: String) async throws -> VirtualFileItem {
        try await copyItemInternal(itemId: itemId, newParentId: newParentId, newName: newName, cachedContentOverride: cachedContentOverride, expectedSourceETag: expectedSourceETag)
    }
    private func copyItemInternal(itemId: String, newParentId: String, newName: String?, cachedContentOverride: String?, expectedSourceETag: String?) async throws -> VirtualFileItem {
        let sourcePath: String
        let itemName: String
        let isDirectory: Bool
        var fileSize: Int64 = 0
        
        // DEF-112: 远端为准自愈——文件存在性判定失败 nil→走目录分支，不影响远端语义（§6.2(b) 组7 存在性）
        var fileRecord = try? database.getFile(id: itemId)
        if fileRecord == nil && !itemId.hasPrefix("/") {
            // DEF-112: 远端为准自愈——文件存在性回退查询失败 nil→走目录分支（§6.2(b) 组7 存在性）
            fileRecord = try? database.getFile(id: "/\(itemId)")
        }
        // DEF-112: 远端为准自愈——目录存在性判定失败 nil→走兜底路径，不影响远端语义（§6.2(b) 组7 存在性）
        var dirRecord = try? database.getDirectory(id: itemId)
        if dirRecord == nil && !itemId.hasPrefix("/") {
            // DEF-112: 远端为准自愈——目录存在性回退查询失败 nil→走兜底路径（§6.2(b) 组7 存在性）
            dirRecord = try? database.getDirectory(id: "/\(itemId)")
        }
        
        if let file = fileRecord {
            sourcePath = file.remotePath.isEmpty ? (file.id.hasPrefix("/") ? file.id : "/\(file.id)") : file.remotePath
            itemName = newName ?? file.name
            isDirectory = false
            fileSize = file.size
        } else if let directory = dirRecord {
            sourcePath = directory.remotePath.isEmpty ? (directory.id.hasPrefix("/") ? directory.id : "/\(directory.id)") : directory.remotePath
            itemName = newName ?? directory.name
            isDirectory = true
        } else {
            sourcePath = itemId.hasPrefix("/") ? itemId : "/\(itemId)"
            itemName = newName ?? URL(fileURLWithPath: itemId).lastPathComponent
            if let meta = syncManager.getMetadata(fileId: itemId) {
                isDirectory = meta.isDirectory
            } else {
                isDirectory = itemId.hasSuffix("/")
            }
        }
        
        let destinationPath: String
        // DEF-112: 远端为准自愈——目标父目录存在性判定失败 nil→走 else 用 newParentId 兜底，不影响远端语义（§6.2(b) 组7 存在性）
        if let parent = try? database.getDirectory(id: newParentId) {
            let parentPath = parent.remotePath.isEmpty ? (parent.id.hasPrefix("/") ? parent.id : "/\(parent.id)") : parent.remotePath
            if parentPath == "/" || parentPath == rootId || parentPath.isEmpty {
                destinationPath = rootChildPath(itemName)
            } else {
                let trimmed = parentPath.hasSuffix("/") ? String(parentPath.dropLast()) : parentPath
                destinationPath = "\(trimmed)/\(itemName)"
            }
        } else {
            if newParentId == rootId || newParentId == "/" {
                destinationPath = rootChildPath(itemName)
            } else {
                let cleanParent = newParentId.hasPrefix("/") ? newParentId : "/\(newParentId)"
                let trimmed = cleanParent.hasSuffix("/") ? String(cleanParent.dropLast()) : cleanParent
                destinationPath = "\(trimmed)/\(itemName)"
            }
        }
        
        try DirectMappingBoundary.validateName(itemName)
        try DirectMappingBoundary.validate(sourcePath, root: storagePath)
        try DirectMappingBoundary.validate(destinationPath, root: storagePath)
        if destinationPath == sourcePath || (isDirectory && destinationPath.hasPrefix(sourcePath.hasSuffix("/") ? sourcePath : sourcePath + "/")) {
            throw StorageError.serverError(statusCode: 400, message: "Cannot copy an item onto itself or into its own descendants")
        }
        let sourceId = fileRecord?.id ?? dirRecord?.id ?? itemId
        let sourceMetadata = try syncManager.getMetadataPersistent(fileId: sourceId)
        if let expectedSourceETag {
            guard !isDirectory, sourceMetadata?.syncStatus == .synced,
                  sourceMetadata?.etag == expectedSourceETag,
                  (sourceMetadata?.remoteETag ?? sourceMetadata?.etag) == expectedSourceETag,
                  !syncManager.hasPendingOperation(fileId: sourceId) else {
                throw StorageError.serverError(statusCode: 412, message: "Cached COPY source revision changed")
            }
        }
        let dirty = sourceMetadata?.syncStatus.protectsLocalChanges == true || syncManager.hasPendingOperation(fileId: sourceId)
        if dirty {
            guard !isDirectory else { throw StorageError.notSupported("Synchronize pending directory edits before copying the directory") }
            let local = try VFSLocalCopy.prepare(sourceId: sourceId, targetId: destinationPath, name: itemName, parentId: newParentId,
                remotePath: destinationPath, encrypted: false, vaultId: vaultId, sync: syncManager, cache: cacheManager, database: database)
            return local
        }
        if isDirectory {
            try requireSettledDirectSubtree(sourceId)
            // A single server COPY scales with directory size without downloading
            // payloads or duplicating every child cache in the client.
            for childId in try database.getAllDescendantFileIds(directoryId: sourceId) {
                if (try syncManager.getMetadataPersistent(fileId: childId))?.syncStatus.protectsLocalChanges == true || syncManager.hasPendingOperation(fileId: childId) {
                    throw StorageError.notSupported("Synchronize pending descendant edits before copying the directory")
                }
            }
        }
        let revision = isDirectory ? StorageContentVerification.collectionDeletionETag(sourceMetadata?.remoteETag ?? sourceMetadata?.etag) : try StorageContentVerification.mutationETag(sourceMetadata?.remoteETag ?? sourceMetadata?.etag, required: storageClient.requiresETagForUpdate)
        try syncManager.withJournalCommit {
            guard try syncManager.getMetadataPersistent(fileId: destinationPath) == nil,
                  !syncManager.hasPendingOperation(fileId: destinationPath),
                  !cacheManager.isCached(fileId: destinationPath) else {
                throw StorageError.serverError(statusCode: 412, message: "COPY destination has local state")
            }
        }
        if isDirectory { try await verifyOrdinarySubtree(sourcePath) }
        let returnedETag = try await storageClient.copyVerifiedSource(from: sourcePath, to: destinationPath, sourceETag: revision)
        let committedETag = try? StorageContentVerification.mutationETag(returnedETag, required: true)
        return try syncManager.withJournalCommit {
            guard try syncManager.getMetadataPersistent(fileId: destinationPath) == nil,
                  !syncManager.hasPendingOperation(fileId: destinationPath),
                      !cacheManager.isCached(fileId: destinationPath) else {
                throw StorageError.serverError(statusCode: 412, message: "COPY destination changed during the request")
            }
            let currentSource = try syncManager.getMetadataPersistent(fileId: sourceId)
            let sourceUnchanged = currentSource?.syncStatus == sourceMetadata?.syncStatus
                && currentSource?.etag == sourceMetadata?.etag && currentSource?.remoteETag == sourceMetadata?.remoteETag
                && currentSource?.localModifiedAt == sourceMetadata?.localModifiedAt && currentSource?.localPath == sourceMetadata?.localPath
                && !syncManager.hasPendingOperation(fileId: sourceId)
            var cloned = false
            if (cachedContentOverride != nil || sourceUnchanged), !isDirectory, committedETag != nil, sourceMetadata?.syncStatus == .synced,
               (cachedContentOverride != nil || sourceMetadata?.lastSyncTime != nil), sourceMetadata?.etag == revision, cacheManager.isCached(fileId: cachedContentOverride ?? sourceId) {
                do {
                    try cacheManager.cloneCache(from: cachedContentOverride ?? sourceId, to: destinationPath, confirmedETag: committedETag)
                    cloned = true
                } catch {
                    cloned = false
                    Logger.shared.warning(.sync, "🟥 copyItemInternal cloneCache failed source=\(sourceId) dst=\(destinationPath) error=\(error)")
                }
            }
            if isDirectory { try database.insertDirectory(id: destinationPath, name: itemName, parentId: newParentId, encryptedId: itemName, remotePath: destinationPath) }
            else { try database.insertFile(id: destinationPath, name: itemName, parentId: newParentId, size: fileSize, encryptedName: itemName, remotePath: destinationPath) }
            let status: SyncStatus = isDirectory || cloned ? .synced : .cloudOnly
            let metadata = FileMetadata(fileId: destinationPath, name: itemName, parentId: newParentId, isDirectory: isDirectory,
                syncStatus: status, localPath: cloned ? cacheManager.localPath(for: destinationPath).path : nil,
                remotePath: destinationPath, size: fileSize, etag: committedETag, remoteETag: committedETag,
                downloadProgress: cloned ? 1 : 0, lastSyncTime: cloned ? Date() : nil)
            try syncManager.updateMetadataPersistent(metadata)
            return VirtualFileItem(id: destinationPath, name: itemName, isDirectory: isDirectory, size: fileSize,
                modifiedAt: Date(), parentId: newParentId, syncStatus: status, localPath: metadata.localPath,
                remotePath: destinationPath, etag: committedETag)
        }
    }

    // MARK: - 修改
    
    public func modifyFile(fileId: String, newContent: URL) async throws -> VirtualFileItem {
        let file = try database.getFile(id: fileId)
        let previous = syncManager.getMetadata(fileId: fileId)
        let remotePath = file?.remotePath ?? fileId
        try DirectMappingBoundary.validate(remotePath, root: storagePath)
        let fileName = file?.name ?? URL(fileURLWithPath: fileId).lastPathComponent
        let parentId = file?.parentId ?? URL(fileURLWithPath: fileId).deletingLastPathComponent().path
        let fileSize = (try FileManager.default.attributesOfItem(atPath: newContent.path)[.size] as? NSNumber)?.int64Value ?? 0
        var metadata = previous ?? FileMetadata(fileId: fileId, name: fileName, parentId: parentId, isDirectory: false, syncStatus: .pendingUpload)
        metadata.syncStatus = .pendingUpload
        metadata.localPath = cacheManager.localPath(for: fileId).path
        metadata.remotePath = remotePath
        metadata.size = fileSize
        metadata.localModifiedAt = Date()
        syncManager.updateMetadata(metadata)
        try cacheManager.cacheFile(fileId: fileId, from: newContent)
        do {
            if storageClient.requiresETagForUpdate && metadata.etag == nil {
                throw StorageError.notSupported("Download the current revision before replacing a WebDAV file without a saved ETag")
            }
            try DirectMappingBoundary.validate(remotePath, root: storagePath)
            let committedRevision = try await storageClient.uploadFile(localURL: cacheManager.localPath(for: fileId), to: remotePath, mode: metadata.etag.map { .replace(expectedETag: $0) } ?? .createIfAbsent) { _ in }
            // The returned revision belongs to the accepted new bytes. Never
            // leave the prior remoteETag as authority for the next move/delete.
            metadata.etag = committedRevision
            metadata.remoteETag = committedRevision
            metadata.syncStatus = .synced
            metadata.remoteModifiedAt = Date()
            metadata.lastSyncTime = Date()
            try database.insertFile(id: fileId, name: fileName, parentId: parentId, size: fileSize, encryptedName: fileName, remotePath: remotePath, modifiedAt: metadata.localModifiedAt)
            syncManager.updateMetadata(metadata)
        } catch {
            if (error as? StorageError)?.isPreconditionFailure == true {
                metadata.syncStatus = .conflict
                syncManager.updateMetadata(metadata)
                // REQ001-C.4.2 / AD-20 O-1：412 自动分叉（sync-spec §4.2 四步，非加密分支）
                // 范围门限：modifyFile 用 metadata.etag.map { .replace } ?? .createIfAbsent——etag!=nil 即 .replace（C.4.2 范围）；
                // etag==nil 走 createIfAbsent，412=文件已存在属 C.4.1（AD-20 O-4），仅标记+throw。
                // R1 返修：do/catch 替代 try?。成功→返回分叉后原对象（不再 rethrow 412）；
                // 失败→rethrow 原 412（download-first 保证零副作用，Execution 保留重试幂等分叉）。
                if metadata.etag != nil {
                    let uploadError = error
                    let resolver = SyncConflictResolver()
                    do {
                        let forkedETag = try await resolver.autoForkOnPreconditionFailure(
                            fileId: fileId,
                            storageClient: storageClient,
                            isEncrypted: false,
                            vaultId: nil,
                            downloadConflict: { _, _, _ in
                                throw SyncError.operationFailed("Non-encrypted fork downloads via storageClient")
                            },
                            syncManager: syncManager,
                            cacheManager: cacheManager)
                        let forkedMeta = syncManager.getMetadata(fileId: fileId)
                        // DEF-118（C.4.2 🟢3）：下行 return 的 size=本地新内容大小（fileSize，非远端版本大小）；
                        // 语义可接受——persistRestored 已把远端字节发布到缓存，size 沿用本地待上传副本大小。
                        return VirtualFileItem(
                            id: fileId,
                            name: fileName,
                            isDirectory: false,
                            size: fileSize,
                            modifiedAt: forkedMeta?.localModifiedAt ?? metadata.localModifiedAt ?? Date(),
                            parentId: parentId,
                            syncStatus: .synced,
                            localPath: metadata.localPath,
                            remotePath: remotePath,
                            etag: forkedETag ?? forkedMeta?.etag)
                    } catch {
                        // 分叉失败（download-first 保证零副作用）：保留 .conflict 标记，rethrow 原 412
                        throw uploadError
                    }
                }
            }
            throw error
        }
        return VirtualFileItem(id: fileId, name: fileName, isDirectory: false, size: fileSize, modifiedAt: metadata.localModifiedAt!, parentId: parentId, syncStatus: .synced, localPath: metadata.localPath, remotePath: remotePath, etag: metadata.etag)
    }

    public func invalidateDirectoryCache(directoryId: String?) {
        directoryCacheLock.withLock {
            if let dirId = directoryId {
                directoryCacheTimestamps.removeValue(forKey: dirId)
            } else {
                directoryCacheTimestamps.removeAll()
            }
        }
    }
    
    private func requireOrdinaryEntries(_ names: [String]) throws {
        let lower = Set(names.map { $0.lowercased() })
        guard !lower.contains("masterkey.cryptomator"), !lower.contains("vault.cryptomator"),
              !(lower.contains("salt") && lower.contains("d")) else {
            throw StorageError.notSupported("Encrypted vault cannot be opened or mutated as ordinary plaintext")
        }
    }

    private func verifyOrdinarySubtree(_ root: String) async throws {
        var todo = [root]
        var visited = Set<String>()
        while let path = todo.popLast() {
            try Task.checkCancellation()
            try DirectMappingBoundary.validate(path, root: storagePath)
            guard visited.insert(path).inserted else { throw StorageError.invalidOperation }
            let entries = try await storageClient.listDirectoryMetadata(path: path)
            try requireOrdinaryEntries(entries.map(\.displayName))
            for entry in entries where entry.isDirectory {
                try DirectMappingBoundary.validateName(entry.displayName)
                todo.append(path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty
                            ? "/" + entry.displayName
                            : (try DirectMappingBoundary.canonical(path)) + "/" + entry.displayName)
            }
        }
    }

    private func requireSettledDirectSubtree(_ id: String) throws {
        let subtree = Set(try database.subtreeItemIds(directoryId: id)).union([id])
        guard !syncManager.hasUnresolvedWALOperation(objectIds: subtree) else {
            throw StorageError.notSupported("Direct-directory operations must wait for unfinished persistent operations")
        }
        for item in subtree {
            let protected = (try syncManager.getMetadataPersistent(fileId: item))?.syncStatus.protectsLocalChanges == true
            if syncManager.hasPendingOperation(fileId: item) || protected {
                throw StorageError.notSupported("Wait for pending direct-directory operations before moving or deleting")
            }
        }
    }

    private func rootChildPath(_ name: String) -> String {
        storagePath == "/" || storagePath.isEmpty ? "/\(name)" : "/" + storagePath.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/" + name
    }
}
