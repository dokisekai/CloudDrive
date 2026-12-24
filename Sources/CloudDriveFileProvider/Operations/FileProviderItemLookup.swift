import Foundation
import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore

/// Resolves identifiers using VFS reads and pending local metadata.
struct FileProviderItemLookup {
    let vfs: VirtualFileSystem
    let syncManager: SyncManager
    let mapError: (Error) -> NSFileProviderError

    func find(identifier: String, in directoryId: String? = nil) throws -> VirtualFileItem {
        do {
            // Finder 持有的外部稳定标识只在入口解析一次。
            let resolvedIdentifier = try vfs.resolveItemIdentifier(identifier)
            let item = try findResolvedItem(resolvedIdentifier, in: directoryId)
            if try vfs.isManagedSystemItem(item) {
                guard VaultTrashFeature.isEnabled(forVaultId: vfs.vaultId,
                          qualifiedEncryptedStorage: vfs.isEncrypted && syncManager.vaultId == vfs.vaultId && syncManager.getStorageClient()?.supportsProductionVaultTrash == true),
                      try vfs.systemTrashPresentation(for: item) != nil else { throw NSFileProviderError(.noSuchItem) }
            }
            return item
        } catch {
            // 未知/已退役标识映射为 noSuchItem；数据库等泛化错误由统一映射器保留故障语义。
            throw mapError(error)
        }
    }

    /// 读取同步/缓存已经持有的内部键。当前行优先于历史 alias，且绝不把内部键
    /// 当成 Finder 外部稳定 ID 再解析（已退役的同名外部身份可能属于旧对象）。
    func findCurrentItem(identifier: String, in directoryId: String? = nil) throws -> VirtualFileItem {
        do {
            let resolvedIdentifier = try vfs.resolveCurrentItemIdentifier(identifier)
            let item = try findResolvedItem(resolvedIdentifier, in: directoryId)
            if try vfs.isManagedSystemItem(item) {
                guard VaultTrashFeature.isEnabled(forVaultId: vfs.vaultId,
                          qualifiedEncryptedStorage: vfs.isEncrypted && syncManager.vaultId == vfs.vaultId && syncManager.getStorageClient()?.supportsProductionVaultTrash == true),
                      try vfs.systemTrashPresentation(for: item) != nil else { throw NSFileProviderError(.noSuchItem) }
            }
            return item
        } catch {
            throw mapError(error)
        }
    }

    private func findResolvedItem(_ resolvedIdentifier: String, in directoryId: String?) throws -> VirtualFileItem {
        guard try !vfs.database.isHiddenFileOwner(resolvedIdentifier) else {
            throw NSFileProviderError(.noSuchItem)
        }
        // 0. Try direct lookup by ID (for encrypted mode and direct ID queries)
        if let item = try vfs.getItem(id: resolvedIdentifier) {
            return item
        }

        // If search directory is specified, search directly within it
        if let directoryId = directoryId {
            let items = try vfs.listDirectory(directoryId: directoryId)
            if let item = items.first(where: { $0.id == resolvedIdentifier }) {
                return item
            }
        }

        // 1. Try lookup via parent directory (for direct mapping mode where identifier is path)
        if resolvedIdentifier.hasPrefix("/") {
            let parentPath = URL(fileURLWithPath: resolvedIdentifier).deletingLastPathComponent().path
            let parentId = (parentPath == "/" || parentPath.isEmpty) ? "ROOT" : parentPath
            let parentItems = try vfs.listDirectory(directoryId: parentId)
            if let item = parentItems.first(where: { $0.id == resolvedIdentifier }) {
                return item
            }
        }

        // 2. Check root directory
        let rootItems = try vfs.listDirectory(directoryId: "ROOT")
        if let item = rootItems.first(where: { $0.id == resolvedIdentifier }) {
            return item
        }

        // 3. Fallback recursive search (depth limited to 3 to prevent network stall)
        func searchRecursively(in dirId: String, depth: Int = 0) throws -> VirtualFileItem? {
            guard depth < 3 else { return nil }
            let items = try vfs.listDirectory(directoryId: dirId)
            if let found = items.first(where: { $0.id == resolvedIdentifier }) {
                return found
            }
            for item in items where item.isDirectory {
                if let found = try searchRecursively(in: item.id, depth: depth + 1) {
                    return found
                }
            }
            return nil
        }

        if let found = try searchRecursively(in: "ROOT") {
            return found
        }

        // 4. Fallback: check SyncManager metadata (handles offline pending uploads/creates)
        let candidateMeta = syncManager.getMetadata(fileId: resolvedIdentifier)
            ?? (resolvedIdentifier.hasPrefix("/") ? syncManager.getMetadata(fileId: String(resolvedIdentifier.dropFirst())) : syncManager.getMetadata(fileId: "/\(resolvedIdentifier)"))

        if let meta = candidateMeta {
            return VirtualFileItem(
                id: meta.fileId,
                name: meta.name,
                isDirectory: meta.isDirectory,
                size: meta.size,
                modifiedAt: meta.localModifiedAt ?? Date(),
                parentId: meta.parentId,
                syncStatus: meta.syncStatus,
                remotePath: meta.remotePath
            )
        }

        throw NSFileProviderError(.noSuchItem)
    }
}

extension FileProviderExtension {
    func findItem(identifier: String, in directoryId: String? = nil) throws -> VirtualFileItem {
        try FileProviderItemLookup(vfs: vfs, syncManager: syncManager, mapError: mapToFileProviderError).find(identifier: identifier, in: directoryId)
    }

    func findCurrentItem(identifier: String, in directoryId: String? = nil) throws -> VirtualFileItem {
        try FileProviderItemLookup(vfs: vfs, syncManager: syncManager, mapError: mapToFileProviderError).findCurrentItem(identifier: identifier, in: directoryId)
    }
}
