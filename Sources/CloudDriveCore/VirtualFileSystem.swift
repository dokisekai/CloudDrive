//
//  VirtualFileSystem.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  虚拟文件系统 - 类似 Cryptomator 的架构
//  在本地维护文件结构映射，WebDAV 只存储加密数据
//

import Foundation
import CryptomatorCryptoLib
import CloudDriveStorage
import CloudDriveSystem


/// 虚拟文件系统管理器
public class VirtualFileSystem: SyncVaultAccess {
    public static let shared = VirtualFileSystem()
    
    public internal(set) var database: VFSDatabase
    public internal(set) var cryptomatorFormat: CryptomatorFormat?
    let encryption: VFSEncryption
    var storageClient: StorageClient? {
        didSet {
            guard let client = storageClient, let provider = activeProvider, provider.vaultId == currentVaultId else { return }
            syncManager.configure(storageClient: client, vfs: self)
        }
    }
    
    public var systemManagedLocalStorage: Bool { cacheManager.systemManagedStorage }

    public var supportsRemoteRange: Bool { storageClient?.capabilities.supportsRandomAccessDownload == true }

    // 同步管理器
    public var syncManager: SyncManager {
        currentVaultId.map { SyncManager.forVault($0) } ?? .shared
    }
    
    // Cache manager
    public var cacheManager: CacheManager {
        currentVaultId.map { CacheManager.forVault($0) } ?? .shared
    }
    
    // 操作管理器
    let operationManager = FileOperationManager.shared
    
    // 当前保险库 ID，用于密钥链访问
    public var currentVaultId: String? {
        didSet {
            if oldValue != currentVaultId {
                unregisterStableItemIdentifierResolver()
                if let oldValue { SyncManager.forVault(oldValue).activeVFS = nil }
                activeProvider = nil
                directoryCacheLock.withLock {
                    directoryCacheTimestamps.removeAll()
                    directoryRefreshLastAttempt.removeAll()
                    directoryRefreshInProgress.removeAll()
                }
                isEncryptedVault = false
                isDirectMappingVault = false
                registerStableItemIdentifierResolver()
            }
        }
    }
    private var stableItemIdentifierResolverRegistration: (vaultId: String, token: UUID)?
    public var vaultId: String? { return currentVaultId }
    
    // 是否为加密保险库模式
    var isEncryptedVault: Bool = false
    public var isEncrypted: Bool { return isEncryptedVault }
    
    // 是否为直接映射 WebDAV 模式
    var isDirectMappingVault: Bool = false
    public var isDirectMapping: Bool { return isDirectMappingVault }
    public var directMappingRootPath: String? { (activeProvider as? DirectMappingVFSProvider)?.storagePath }
    
    // 活跃驱动提供者
    public internal(set) var activeProvider: VFSProvider? {
        didSet {
            guard let provider = activeProvider, provider.vaultId == currentVaultId,
                  let client = storageClient else { return }
            isEncryptedVault = provider.isEncrypted
            isDirectMappingVault = !provider.isEncrypted
            syncManager.configure(storageClient: client, vfs: self)
        }
    }
    
    // 虚拟根目录 ID
    let rootId = "ROOT"
    
    // Directory DB cache TTL management (45s default avoids redundant network calls, auto background refresh upon expiration)
    var directoryCacheTimestamps: [String: Date] = [:]
    let directoryCacheLock = NSLock()
    let directoryCacheTTL: TimeInterval = 45.0
    // Foreground presentation bypasses this backoff; it only limits opportunistic refreshes.
    var directoryRefreshInProgress = Set<String>()
    var directoryRefreshLastAttempt: [String: Date] = [:]
    let directoryRefreshBackoff: TimeInterval = 15
    let maximumBackgroundDirectoryRefreshes = 4
    
    public init(vaultId: String? = nil) {
        self.currentVaultId = vaultId
        self.database = VFSDatabase(vaultId: vaultId)
        self.encryption = VFSEncryption()
        registerStableItemIdentifierResolver()
    }

    deinit {
        unregisterStableItemIdentifierResolver()
    }

    /// App 与 appex 都经 VFS vault 生命周期注册解析器；闭包弱持有 self，
    /// FileProviderSync（System 层）无需反向依赖 VFS，也不会形成持有环。
    private func registerStableItemIdentifierResolver() {
        guard let vaultId = currentVaultId, stableItemIdentifierResolverRegistration == nil else { return }
        let token = FileProviderSync.shared.registerStableItemIdentifierResolver(forVaultId: vaultId) { [weak self] internalId in
            guard let self, self.currentVaultId == vaultId else {
                throw VFSError.vaultNotFound("VFS is no longer active for vault \(vaultId)")
            }
            return try self.stableItemIdentifier(for: internalId)
        }
        stableItemIdentifierResolverRegistration = (vaultId, token)
    }

    private func unregisterStableItemIdentifierResolver() {
        guard let registration = stableItemIdentifierResolverRegistration else { return }
        FileProviderSync.shared.unregisterStableItemIdentifierResolver(forVaultId: registration.vaultId, token: registration.token)
        stableItemIdentifierResolverRegistration = nil
    }
    
    public func configureStorage(client: StorageClient) {
        self.storageClient = client
        // REQ001-C.1.2 / D-08 触发①第二点（AD-101 双点接线）：client: 直调入口（appex VaultSession/changeVaultPassword）同刷新 vip_type；fire-and-forget 禁 await（AC-1 优先）。
        if let baidu = client as? BaiduPanStorageClient {
            Task { await baidu.resolveTier() }
        }
        print("✅ [VFS] Custom storage client configured successfully")
    }
    
    /// 获取当前配置的 storageClient
    public func getStorageClient() -> StorageClient? {
        return storageClient
    }
    
}

// MARK: - Disabled legacy thumbnail transport
extension VirtualFileSystem: ThumbnailRemoteSyncDelegate {
    public func listDirectoryForThumbnails(directoryId: String) async throws -> [VirtualFileItem] {
        throw CocoaError(.featureUnsupported)
    }
    public func downloadThumbnailFile(fileId: String, to destinationURL: URL) async throws {
        throw CocoaError(.featureUnsupported)
    }
    public func uploadThumbnailFile(localURL: URL, name: String, parentId: String) async throws {
        throw CocoaError(.featureUnsupported)
    }
}

// MARK: - VaultIgnoreVFSDelegate Conformance
extension VirtualFileSystem: VaultIgnoreVFSDelegate {}
