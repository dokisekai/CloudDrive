import Foundation
import CryptomatorCryptoLib
import CloudDriveSupport
import CloudDriveContracts
import CloudDriveSync

extension VirtualFileSystem {
    public func getNetworkStatus() -> NetworkStatus {
        return syncManager.getNetworkStatus()
    }

    public func syncDirectory(directoryId: String, localPath: String, remotePath: String) async throws -> [FileMetadata] {
        return try await syncManager.syncDirectory(directoryId: directoryId, localPath: localPath, remotePath: remotePath)
    }

    public func getPendingSyncCount() -> Int {
        return syncManager.getSyncQueueCount()
    }

    public func processSyncQueue() {
        syncManager.processSyncQueue()
    }

    public func deleteRemoteItem(remotePath: String, directoryId: String?) async throws {
        guard let client = storageClient else { throw VFSError.storageNotConfigured }
        if isEncrypted {
            guard let format = cryptomatorFormat else { throw VFSError.vaultLocked }
            let dirData = directoryId.map { format.dirIdData(from: $0) }
            try await format.deleteItem(remotePath: remotePath, dirIdData: dirData)
        } else {
            try await client.delete(path: remotePath)
        }
    }

    public func deleteRemoteItem(remotePath: String, directoryId: String?, expectedETag: String?) async throws {
        guard let client = storageClient else { throw VFSError.storageNotConfigured }
        if isEncrypted {
            guard let format = cryptomatorFormat else { throw VFSError.vaultLocked }
            let dirIdData = directoryId.map { format.dirIdData(from: $0) }
            try await format.deleteItem(remotePath: remotePath, dirIdData: dirIdData, expectedETag: expectedETag)
        } else {
            let revision = try StorageContentVerification.mutationETag(expectedETag, required: client.requiresETagForUpdate)
            try await client.delete(path: remotePath, expectedETag: revision)
        }
    }

    public func encryptedDirectoryContentPath(directoryId: String) throws -> String? {
        guard isEncrypted else { return nil }
        guard let format = cryptomatorFormat else { throw VFSError.vaultLocked }
        return try format.getDirPath(dirId: format.dirIdData(from: directoryId))
    }

    public func registerUploadSourceForSync(_ metadata: FileMetadata) throws -> String? {
        try registerOfflineFile(id: metadata.fileId, name: metadata.name, parentId: metadata.parentId,
                                size: metadata.size, remotePath: metadata.remotePath ?? metadata.fileId,
                                modifiedAt: metadata.localModifiedAt)
    }

    public func registerCreateAcceptanceForSync(_ metadata: FileMetadata,
                                                expectedStableId: String,
                                                acceptanceToken: String) throws -> String {
        guard let modifiedAt = metadata.localModifiedAt else {
            throw VFSError.databaseError("Create acceptance requires an immutable modification timestamp")
        }
        return try database.insertCreateAcceptance(
            id: metadata.fileId, name: metadata.name, parentId: metadata.parentId,
            size: metadata.size, remotePath: metadata.remotePath ?? metadata.fileId,
            modifiedAt: modifiedAt, expectedStableId: expectedStableId,
            token: acceptanceToken)
    }

    public func hasCreateAcceptanceAnchor(acceptanceId: String, objectId: String,
                                          stableId: String) throws -> Bool {
        try database.hasCreateAcceptanceAnchor(
            token: acceptanceId, objectId: objectId, stableId: stableId)
    }

    public func hasIndependentItemKey(_ id: String) throws -> Bool {
        try database.hasItemOrIdentity(id: id)
    }

    public func orphanedItemIdentity(for id: String) throws -> String? {
        try database.hasOrphanedItemIdentity(id: id)
    }

    @discardableResult
    public func retireOrphanedItemIdentity(stableId: String, currentId: String) throws -> Bool {
        try database.retireOrphanedItemIdentity(stableId: stableId, currentId: currentId)
    }

    public func uploadSourceStableIdentifier(for id: String) throws -> String? {
        try stableItemIdentifier(for: id)
    }

    public func recoverUploadSourceForSync(id: String) throws -> (metadata: FileMetadata, sourceStableId: String)? {
        let currentId = try resolveCurrentItemIdentifier(id)
        guard let item = try getItem(id: currentId), !item.isDirectory else { return nil }
        let stableId = try stableItemIdentifier(for: item.id)
        let remotePath = isEncrypted && item.remotePath == item.id ? nil : item.remotePath
        let metadata = FileMetadata(
            fileId: item.id, name: item.name, parentId: item.parentId, isDirectory: false,
            syncStatus: .pendingUpload, remotePath: remotePath, size: item.size,
            localModifiedAt: item.modifiedAt)
        return (metadata, stableId)
    }

    public func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws {
        try reconcileOfflineItem(oldId: oldId, item: item, expectedSourceStableId: nil)
    }

    @discardableResult
    public func reconcileOfflineItem(oldId: String, item: VirtualFileItem, expectedSourceStableId: String?) throws -> UploadReconciliationResult {
        // 远端上传已完成，本地 VFS 换键必须原子提交：旧行删除、目标行 upsert
        // 与稳定身份迁移任一失败都整体回滚。调用方先写持久完成回执，因此这里
        // 抛错只会重放本地提交，不会把已成功的 PUT 再发一次。
        let result = try database.reconcileUploadedItem(oldId: oldId, item: item, expectedSourceStableId: expectedSourceStableId)
        // Cache 与 VFS 是不同存储，不能假装参与同一 SQLite 事务。回执空转时来源键
        // 可能已复用，不能搬缓存；S→M→T 时 M 已持有用户后继缓存，仅在 M 缺失时
        // 才将上传产生的 T 副本收敛过去，绝不反向覆盖 M。
        if result.didReconcile {
            if result.currentItem.id == item.id {
                try? cacheManager.moveCache(from: oldId, to: item.id)
            } else if !cacheManager.isCached(fileId: result.currentItem.id) {
                try? cacheManager.moveCache(from: item.id, to: result.currentItem.id)
            }
        }
        return result
    }
}
