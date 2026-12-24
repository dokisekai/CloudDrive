//
//  CacheMetadataStoreProtocol.swift
//  CloudDriveCache
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  缓存元数据仓储协议
//

import Foundation
import CloudDriveContracts

/// 缓存元数据仓储协议
public protocol CacheMetadataStoreProtocol: AnyObject, Sendable {
    var isHealthy: Bool { get }
    func get(for fileId: String) -> CacheMetadata?
    func set(_ metadata: CacheMetadata)
    func remove(for fileId: String) -> CacheMetadata?
    func removePrefix(_ prefix: String) -> [String]
    func updateLastAccessed(for fileId: String, date: Date)
    func setPolicy(for fileId: String, policy: CachePolicy)
    func getAllMetadata() -> [String: CacheMetadata]
    func getAllKeys() -> [String]
    func getAllPinnedFileIds() -> [String]
    func getStatistics() -> (totalSize: Int64, fileCount: Int)
    func getDynamicStatistics() -> (totalSize: Int64, fileCount: Int)
    func getPinnedStatistics() -> (totalSize: Int64, fileCount: Int)
    func clearAll()
    func save(immediate: Bool)
    func reloadIfNeeded()
    /// LRU 驱逐候选。⚠️ 默认实现仅按 `policy` 过滤、不感知活跃租约 / 脏代次（sync-spec §1.3
    /// 红线由消费方双闸门承担，详见默认实现处 DEF-040 注记）。
    func getEvictionCandidates(limit: Int) -> [CacheMetadata]
}

public extension CacheMetadataStoreProtocol {
    var isHealthy: Bool { true }
    func getDynamicStatistics() -> (totalSize: Int64, fileCount: Int) {
        let metas = getAllMetadata().values.filter { $0.policy != .pinned }
        return (metas.reduce(0) { $0 + $1.size }, metas.count)
    }

    func getPinnedStatistics() -> (totalSize: Int64, fileCount: Int) {
        let metas = getAllMetadata().values.filter { $0.policy == .pinned }
        return (metas.reduce(0) { $0 + $1.size }, metas.count)
    }

    /// 返回 LRU 驱逐候选（默认实现，sync-spec §1.3 红线注记 DEF-040）。
    ///
    /// ⚠️ `CacheMetadata` 仅携带 `policy` 字段，**不含**活跃租约与脏代次（is_dirty / 未确认
    /// 远端）信息——架构必然：租约事实源 = CacheService flock 文件租约 + activeAccesses +
    /// sync_queue/sync_metadata（AD-46 R-1：cache_leases SQL 表生产不使用）。本默认实现仅按
    /// `policy != .pinned` 单维过滤，**不能**单独保证「LRU 驱逐绝对禁止清理持有活跃租约或
    /// 未确认远端代次的文件」红线。红线合规由**消费方**承担：生产消费方 `CacheService+Eviction`
    /// 双闸门（`isProtected` fail-closed + `withEvictionLease`）。新消费方须满足以下任一条件：
    ///   ① 走 `CacheService+Eviction.cleanupIfNeeded` 既有双闸门路径（推荐）；或
    ///   ② 自行实现等价 `isProtected` 过滤，对活跃租约 / 脏代次 fail-closed；或
    ///   ③ 禁止裸用本方法直接驱逐（不经闸门即违 §1.3 红线）。
    /// 详见 DEF-040-analysis.md §3.3 / AD-72④ / AD-46 R-1。
    func getEvictionCandidates(limit: Int = 100) -> [CacheMetadata] {
        getAllMetadata().values
            .filter { $0.policy != .pinned }
            .sorted { (lhs, rhs) -> Bool in
                if lhs.policy == .temporary && rhs.policy != .temporary { return true }
                if lhs.policy != .temporary && rhs.policy == .temporary { return false }
                return lhs.lastAccessedAt < rhs.lastAccessedAt
            }
            .prefix(limit)
            .map { $0 }
    }
}
