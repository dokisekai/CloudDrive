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
import Darwin
import CryptoKit

extension CacheService {
    public func localPath(for fileId: String) -> URL {
        storage.localPath(for: fileId)
    }

    public func isCached(fileId: String) -> Bool {
        storage.exists(fileId: fileId)
    }

    public func cacheFile(fileId: String, data: Data, policy: CachePolicy = .automatic, confirmedETag: String? = nil) throws {
        if let tag = ContentRevision.canonicalStrongETag(confirmedETag) {
            // Use the same immutable-snapshot publication path as file downloads.
            let temp = storage.cacheDirectory.deletingLastPathComponent().appendingPathComponent(".verified-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temp) }
            try data.write(to: temp, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
            return try cacheFile(fileId: fileId, from: temp, policy: policy, confirmedETag: tag)
        }
        beginAccess(fileId: fileId)
        defer { endAccess(fileId: fileId) }
        try withPublicationLease(fileId: fileId) {
            try storage.write(data: data, for: fileId)
            try? contentIndex.remove(fileId)
            
            let existingPolicy = metadataStore.get(for: fileId)?.policy
            let effectivePolicy: CachePolicy = (policy == .automatic && existingPolicy == .pinned) ? .pinned : policy
            
            metadataStore.set(CacheMetadata(
                fileId: fileId,
                size: Int64(data.count),
                downloadedAt: Date(),
                lastAccessedAt: Date(),
                policy: effectivePolicy
            ))
            metadataStore.save(immediate: true)
            
        }
        try cleanupIfNeeded()
    }

    public func cacheFile(fileId: String, from sourceURL: URL, policy: CachePolicy = .automatic, confirmedETag: String? = nil) throws {
        beginAccess(fileId: fileId)
        defer { endAccess(fileId: fileId) }
        try withPublicationLease(fileId: fileId) {
            var contentHash: String?
            let size = try storage.cache(from: sourceURL, for: fileId, onHashedContent: { contentHash = $0 })
            if let contentHash {
                let metadata = try? syncManager.getMetadataPersistent(fileId: fileId)
                let acceptsLocalGeneration = metadata.map { [.pendingUpload, .localOnly, .uploading, .partialUpload].contains($0.syncStatus) && $0.localPath == sourceURL.path } ?? false
                let generation = acceptsLocalGeneration ? metadata?.localModifiedAt?.timeIntervalSince1970 : nil
                try? contentIndex.record(fileId: fileId, hash: contentHash, etag: confirmedETag, generation: generation, url: storage.localPath(for: fileId))
            } else { try? contentIndex.remove(fileId) }
            
            let existingPolicy = metadataStore.get(for: fileId)?.policy
            let effectivePolicy: CachePolicy = (policy == .automatic && existingPolicy == .pinned) ? .pinned : policy
            
            metadataStore.set(CacheMetadata(
                fileId: fileId,
                size: size,
                downloadedAt: Date(),
                lastAccessedAt: Date(),
                policy: effectivePolicy
            ))
            metadataStore.save(immediate: true)
            
            Logger.shared.success(.cache, "File cached: \(fileId)")
            Logger.shared.info(.cache, "Size: \(size) bytes, policy: \(effectivePolicy.rawValue)")
            
        }
        try cleanupIfNeeded()
    }

    public func readCachedFile(fileId: String) throws -> Data {
        try storage.read(fileId: fileId)
    }

    public func removeCachedFile(fileId: String) throws {
        guard try withEvictionLease(fileId: fileId, {
            try storage.remove(fileId: fileId)
            // Best-effort: withEvictionLease verifies the payload is gone before
            // returning, so a stale index cannot resurrect bytes or hide a real
            // deletion/metadata failure.
            try? contentIndex.remove(fileId)
            _ = metadataStore.remove(for: fileId)
            metadataStore.save(immediate: true)
        }) else { throw CocoaError(.fileWriteNoPermission) }
        notifier.postEvictionNotification(fileId: fileId)
    }

    /// Removes exact cache IDs for an explicit user deletion, never for eviction.
    /// All active leases are acquired before `acceptingDeletion` runs. The closure
    /// must perform every no-side-effect barrier and durably accept the delete;
    /// only then are bytes removed. Consequently a lease/barrier/persistence error
    /// cannot leave a refused deletion with its dirty cache or writer discarded.
    ///
    /// This is deliberately not a cross-store transaction: if a physical remove
    /// fails after acceptance, the error is surfaced while the durable delete
    /// remains accepted. No cloudOnly/eviction metadata write or eviction
    /// notification is emitted, and ordinary secure eviction remains unchanged.
    public func removeCachedFilesForExplicitDelete(fileIds: [String], acceptingDeletion: () throws -> Void) throws {
        let ids = Array(Set(fileIds)).sorted()
        guard try withExplicitDeleteLeases(fileIds: ids, body: {
            try acceptingDeletion()
            for fileId in ids {
                try storage.remove(fileId: fileId)
                guard !storage.exists(fileId: fileId) else { throw CocoaError(.fileWriteUnknown) }
                try? contentIndex.remove(fileId)
                _ = metadataStore.remove(for: fileId)
                guard metadataStore.isHealthy else { throw CocoaError(.fileWriteUnknown) }
            }
            if !ids.isEmpty { metadataStore.save(immediate: true) }
        }) else { throw CocoaError(.fileWriteNoPermission) }
    }

    /// - Note: 不持 publication/eviction 租约（豁免依据，区别于同文件 `cacheFile`/`cloneCache` 的「写新字节」路径）。
    ///   1. `storage.move` 底层走 `FileManager.moveItem` → `rename(2)`（POSIX 原子操作），单文件搬移不产生
    ///      partial-bytes；而 `withPublicationLease` 的职责是防驱逐器在「半写字节」期间触碰，rename 无此风险。
    ///   2. `isProtected`（CacheService+Access.swift）仍守 dirty·pinned·pending（activeAccesses + syncStatus ∉
    ///      {.synced,.cloudOnly} + syncManager pendingOperation/pendingUpload），move 不改这些状态 →
    ///      sync-spec §1.3 红线（脏/活跃文件零驱逐）不破。
    ///   3. 驱逐器（CacheService+Eviction）仅清 `.synced`/`.cloudOnly` 清洁文件，被搬文件的清洁副本被逐
    ///      仅触发 cache-miss，下次 read 自愈再下载，无数据丢失/损坏路径。
    ///   4. 等价载体：AD-46 R-1 注记——`cache_leases` SQL 表生产不使用，租约事实源 = flock 文件租约
    ///      （withEvictionLease LOCK_EX|LOCK_NB）+ activeAccesses + isProtected（fail-closed）。
    /// - SeeAlso: DEF-038-analysis.md §1.3 三场景/三支柱、sync-spec §1.3。
    /// - R-3 增强（登记不实施，超 S 范围）：单文件路径可包裹 `withPublicationLeases([oldFileId, newFileId])`
    ///   作为 defense-in-depth 闭合 cache-miss perf 窗口（无 journal 交叉、无锁序环，无死锁）。
    public func moveCache(from oldFileId: String, to newFileId: String) throws {
        try storage.move(from: oldFileId, to: newFileId)
        
        if let oldMeta = metadataStore.remove(for: oldFileId) {
            metadataStore.set(CacheMetadata(
                fileId: newFileId,
                size: oldMeta.size,
                downloadedAt: oldMeta.downloadedAt,
                lastAccessedAt: Date(),
                policy: oldMeta.policy
            ))
            metadataStore.save(immediate: true)
        }
        Logger.shared.info(.cache, "Moved cache: \(oldFileId) -> \(newFileId)")
    }

    /// - Note: 不持 publication/eviction 租约（豁免依据同 `moveCache`，额外补述目录级）。
    ///   1. `storage.moveDirectory` 底层走 `FileManager.moveItem` → `rename(2)`（POSIX 原子操作），目录整体
    ///      搬移不产生 partial-bytes；rename(2) 的目录原子性使逐子项 publication lease 无必要。
    ///   2. 「目录级租约不可行」：前缀下子项集合动态（运行时由 `getAllMetadata().hasPrefix` 枚举），逐项
    ///      持 flock 与驱逐器的 `withEvictionLease`（LOCK_EX|LOCK_NB）锁序交互复杂，且循环内 fileId 与
    ///      清扫器 `getAllMetadata().keys`（Eviction.swift:25/29）的可见中间态交互不可控；强行包裹反而加深
    ///      纪律裂痕。`rename(2)` 目录原子性 + `isProtected` 逐子项 fail-closed 已覆盖红线。
    ///   3. `isProtected` 仍守每个子项的 dirty·pinned·pending（逐子项查询，fail-closed），move 不改子项
    ///      sync_status/activeAccesses/syncManager pending → sync-spec §1.3 红线不破。
    ///   4. metadata 前缀循环（remove old key → set new key）非原子：中途崩溃 → 部分子项已迁、部分未迁，
    ///      字节已在新路径、metadata 仍在 old key 的中间态。既有自愈路径 = `CacheReconciler.reconcile()`
    ///      （Reconciliation/CacheReconciler.swift:28）启动对账：① 磁盘有字节但 metadata 缺失 → 补齐；
    ///      ② metadata 存在但物理文件已丢失 → 清除 stale（policy != .pinned）。
    ///   5. 等价载体：AD-46 R-1——`cache_leases` SQL 表生产不使用，租约事实源 = flock + activeAccesses +
    ///      isProtected。sync-spec §1.3 / §1.4（目标已存在抛 `.fileWriteFileExists` 不覆盖）。
    /// - SeeAlso: DEF-038-analysis.md §1.3 场景 C / §3.1 边界「前缀循环非原子」、DEF-018（交叉登记）。
    public func moveDirectoryCache(from oldDirId: String, to newDirId: String) throws {
        try storage.moveDirectory(from: oldDirId, to: newDirId)
        
        let oldPrefix = oldDirId.hasSuffix("/") ? oldDirId : "\(oldDirId)/"
        let newPrefix = newDirId.hasSuffix("/") ? newDirId : "\(newDirId)/"
        
        let allMetas = metadataStore.getAllMetadata()
        for (key, oldMeta) in allMetas where key.hasPrefix(oldPrefix) {
            _ = metadataStore.remove(for: key)
            let newKey = newPrefix + key.dropFirst(oldPrefix.count)
            metadataStore.set(CacheMetadata(
                fileId: newKey,
                size: oldMeta.size,
                downloadedAt: oldMeta.downloadedAt,
                lastAccessedAt: Date(),
                policy: oldMeta.policy
            ))
        }
        metadataStore.save(immediate: true)
        Logger.shared.info(.cache, "Moved directory cache: \(oldDirId) -> \(newDirId)")
    }

    public func removeDirectoryCache(forDirectoryPrefix dirPrefix: String) {
        let normalized = dirPrefix.hasPrefix("/") ? dirPrefix : "/" + dirPrefix
        let prefix = normalized.hasSuffix("/") ? normalized : normalized + "/"
        let candidates = Set(storage.listAllDiskFiles() + Array(metadataStore.getAllMetadata().keys))
        for key in candidates {
            let canonical = key.hasPrefix("/") ? key : "/" + key
            guard canonical == normalized || canonical.hasPrefix(prefix) else { continue }
            do { try removeCachedFile(fileId: key) }
            catch { Logger.shared.warning(.cache, "Retaining protected directory cache: \(key)") }
        }
    }

    public func cloneCache(from sourceFileId: String, to destinationFileId: String, confirmedETag: String? = nil) throws {
        beginAccess(fileId: sourceFileId)
        beginAccess(fileId: destinationFileId)
        defer { endAccess(fileId: destinationFileId); endAccess(fileId: sourceFileId) }
        try withPublicationLeases(fileIds: [sourceFileId, destinationFileId]) {
            try storage.clone(from: sourceFileId, to: destinationFileId)
            if let source = try? contentIndex.get(sourceFileId), contentIndex.matches(source, url: storage.localPath(for: sourceFileId)) {
                try? contentIndex.record(fileId: destinationFileId, hash: source.hash, etag: confirmedETag, generation: nil, url: storage.localPath(for: destinationFileId))
            } else { try? contentIndex.remove(destinationFileId) }
            if let srcMeta = metadataStore.get(for: sourceFileId) {
                metadataStore.set(CacheMetadata(
                    fileId: destinationFileId,
                    size: srcMeta.size,
                    downloadedAt: Date(),
                    lastAccessedAt: Date(),
                    policy: srcMeta.policy
                ))
                metadataStore.save(immediate: true)
            }
            Logger.shared.info(.cache, "Cloned cache: \(sourceFileId) -> \(destinationFileId)")
        }
    }
}
