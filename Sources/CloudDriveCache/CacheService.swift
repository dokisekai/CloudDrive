//
//  CacheService.swift
//  CloudDriveCache
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  缓存统一门面服务 (Cache Facade)
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveSync
import Darwin
import CryptoKit

/// 统一缓存服务类，组合物理存储、元数据、策略引擎、对账与通知
public final class CacheService: @unchecked Sendable {
    public static let shared = CacheService()
    
    public let storage: CacheDiskStorageProtocol
    public let metadataStore: CacheMetadataStoreProtocol
    public let policyEngine: CachePolicyEngineProtocol
    public let reconciler: CacheReconciler
    public let notifier: CacheNotificationService
    /// 磁盘空间探测注入缝（默认真实盘探测；测试注入固定快照，AD-72 方案 A）
    public let diskSpaceProvider: @Sendable (URL) -> DiskSpaceInfo
    public let vaultId: String?
    /// System-managed volumes never automatically evict Finder content on a private-cache quota.
    public let systemManagedStorage: Bool
    let contentIndex: CacheContentIndex
    let accessLock = NSLock()
    var activeAccesses: [String: Int] = [:]
    var accessDescriptors: [String: Int32] = [:]
    let injectedSyncManager: SyncManager?
    var configuredMaximumSize: Int64?
    var syncManager: SyncManager { injectedSyncManager ?? vaultId.map { SyncManager.forVault($0) } ?? .shared }

    static var sharedUserDefaults: UserDefaults {
        return UserDefaults(suiteName: "5M96Q46T25.group.net.aabg.CloudDrive") ?? UserDefaults.standard
    }
    
    /// 用户可配置的最大缓存上限（默认 10GB）
    public var maxCacheSize: Int64 {
        get {
            if let configuredMaximumSize { return configuredMaximumSize }
            let defaults = Self.sharedUserDefaults
            let userVal = defaults.object(forKey: "clouddrive_max_cache_size") as? Int64
            return (userVal != nil && userVal! > 0) ? userVal! : (10 * 1024 * 1024 * 1024)
        }
        set {
            if configuredMaximumSize != nil { configuredMaximumSize = newValue; try? cleanupIfNeeded(); return }
            let defaults = Self.sharedUserDefaults
            defaults.set(newValue, forKey: "clouddrive_max_cache_size")
            try? cleanupIfNeeded()
        }
    }
    
    public init(
        storage: CacheDiskStorageProtocol = CacheDiskStorage(),
        metadataStore: CacheMetadataStoreProtocol = CacheMetadataStore(),
        policyEngine: CachePolicyEngineProtocol = CachePolicyEngine(),
        notifier: CacheNotificationService = CacheNotificationService.shared,
        vaultId: String? = nil,
        syncManager: SyncManager? = nil,
        maximumCacheSize: Int64? = nil,
        systemManagedStorage: Bool = false,
        diskSpaceProvider: @escaping @Sendable (URL) -> DiskSpaceInfo = DiskSpaceHelper.currentDiskSpace
    ) {
        self.storage = storage
        self.contentIndex = CacheContentIndex(url: storage.cacheDirectory.deletingLastPathComponent().appendingPathComponent("content-index.db"))
        self.metadataStore = metadataStore
        self.policyEngine = policyEngine
        self.notifier = notifier
        self.vaultId = vaultId
        self.injectedSyncManager = syncManager
        self.configuredMaximumSize = maximumCacheSize
        self.systemManagedStorage = systemManagedStorage
        self.diskSpaceProvider = diskSpaceProvider
        self.reconciler = CacheReconciler(storage: storage, metadataStore: metadataStore)
        
        // 启动时自动执行对账
        self.reconciler.reconcile()
    }

}
