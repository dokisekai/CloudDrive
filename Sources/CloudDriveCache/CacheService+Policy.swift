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

extension CacheService {
    public func effectivePolicy(fileId: String) -> CachePolicy {
        // Presentation can conservatively fall back on a corrupt ancestry;
        // eviction must use the throwing variant and reject uncertain ownership.
        (try? effectivePolicyPersistent(fileId: fileId)) ?? .automatic
    }

    func effectivePolicyPersistent(fileId: String) throws -> CachePolicy {
        guard metadataStore.isHealthy else { throw CocoaError(.fileReadCorruptFile) }
        let own = metadataStore.get(for: fileId)?.policy ?? .automatic
        if own == .pinned { return own }
        if let item = try syncManager.getMetadataPersistent(fileId: fileId) {
            // Cryptomator IDs are flat. Only the persisted parent-ID chain is
            // authoritative; a filename/path prefix must never grant another
            // directory its policy after a move or rename.
            var parent = item.parentId
            var seen: Set<String> = [item.fileId]
            while !parent.isEmpty && parent != "ROOT" && parent != "/" {
                guard seen.insert(parent).inserted else { throw CocoaError(.fileReadCorruptFile) }
                if let row = try syncManager.getMetadataPersistent(fileId: parent) {
                    guard row.isDirectory, row.syncStatus != .pendingDelete else { throw CocoaError(.fileReadCorruptFile) }
                    if metadataStore.get(for: row.fileId)?.policy == .pinned { return .pinned }
                    parent = row.parentId
                } else if item.fileId.hasPrefix("/"), parent.hasPrefix("/"), item.fileId.hasPrefix(parent + "/") {
                    // An old path-based cache may know a child without a row
                    // for its parent. Only a strict ancestor path can bridge it.
                    if metadataStore.get(for: parent)?.policy == .pinned { return .pinned }
                    parent = (parent as NSString).deletingLastPathComponent
                } else {
                    throw CocoaError(.fileReadCorruptFile)
                }
            }
        } else if fileId.hasPrefix("/") {
            // Legacy path-keyed entries can predate sync metadata. This fallback
            // is intentionally unavailable to opaque, non-path identities.
            var parent = (fileId as NSString).deletingLastPathComponent
            while !parent.isEmpty && parent != "/" {
                if metadataStore.get(for: parent)?.policy == .pinned { return .pinned }
                parent = (parent as NSString).deletingLastPathComponent
            }
        }
        let rootPinned = metadataStore.get(for: "ROOT")?.policy == .pinned || metadataStore.get(for: "/")?.policy == .pinned
        guard metadataStore.isHealthy else { throw CocoaError(.fileReadCorruptFile) }
        return rootPinned ? .pinned : own
    }

    /// Notify Finder of a status-only policy transition. Cache policy is local;
    /// its revision events must not rewrite any remote generation or queue.
    /// Returning true requests an enumeration fallback for an unavailable feed.
    private func publishPolicyPresentation(fileId: String) -> Bool {
        do {
            return try syncManager.withJournalCommit {
                if fileId == "ROOT" || fileId == "/" { return true }
                guard let item = try syncManager.getMetadataPersistent(fileId: fileId),
                      item.syncStatus != .pendingDelete else { return true }
                var ids: Set<String> = [item.fileId]
                if item.isDirectory {
                    let children = try syncManager.directoryDescendantsPersistent(forDirectoryId: item.fileId)
                    ids.formUnion(children.filter { $0.syncStatus != .pendingDelete }.map(\.fileId))
                }
                return try syncManager.recordFinderPresentationChanges(objectIds: ids) != ids.count
            }
        } catch {
            Logger.shared.warning(.cache, "Cache policy presentation delivery deferred")
            return true
        }
    }

    /// 设置缓存策略，仅在持久化提交成功后返回 true（DEF-039：修正失败/成功路径通知语义）。
    @discardableResult
    public func setCachePolicy(fileId: String, policy: CachePolicy) -> Bool {
        do {
            try syncManager.withJournalCommit {
                metadataStore.setPolicy(for: fileId, policy: policy)
                metadataStore.save(immediate: true)
                guard metadataStore.isHealthy, metadataStore.get(for: fileId)?.policy == policy,
                      metadataStore.isHealthy else { throw CocoaError(.fileWriteUnknown) }
            }
        } catch {
            Logger.shared.error(.cache, "Cache policy change failed: \(error)")
            return false
        }
        Logger.shared.info(.cache, "Set cache policy: \(fileId) -> \(policy.rawValue)")
        return true
    }

    public func getAllPinnedFileIds() -> [String] {
        metadataStore.getAllPinnedFileIds()
    }

    /// The policy callback acknowledges only a healthy persistent decision.
    /// A lookup failure masquerading as nil must not become an unpin success.
    private func changeRetention(fileId: String, pinned: Bool, publishPresentation: Bool) -> Bool {
        var changed = false
        do {
            try syncManager.withJournalCommit {
                guard metadataStore.isHealthy else { throw CocoaError(.fileReadCorruptFile) }
                let current = metadataStore.get(for: fileId)?.policy
                guard metadataStore.isHealthy else { throw CocoaError(.fileReadCorruptFile) }
                if (current == .pinned) == pinned { return }
                let target: CachePolicy = pinned ? .pinned : .automatic
                metadataStore.setPolicy(for: fileId, policy: target)
                metadataStore.save(immediate: true)
                guard metadataStore.isHealthy, metadataStore.get(for: fileId)?.policy == target,
                      metadataStore.isHealthy else { throw CocoaError(.fileWriteUnknown) }
                changed = true
            }
        } catch {
            Logger.shared.warning(.cache, "Retention policy change failed")
            return false
        }
        if changed && publishPresentation { refreshRetentionPresentation(fileId: fileId) }
        return true
    }

    // Finder journals delivery before opting out of synchronous subtree work.
    public func refreshRetentionPresentation(fileId: String) {
        notifier.postPolicyNotification(fileId: fileId, needsFullRefresh: publishPolicyPresentation(fileId: fileId))
    }

    public func isDirectlyPinnedPersistent(fileId: String) throws -> Bool {
        guard metadataStore.isHealthy else { throw CocoaError(.fileReadCorruptFile) }
        let pinned = metadataStore.get(for: fileId)?.policy == .pinned
        guard metadataStore.isHealthy else { throw CocoaError(.fileReadCorruptFile) }
        return pinned
    }

    @discardableResult public func pinFile(fileId: String, publishPresentation: Bool = true) -> Bool {
        changeRetention(fileId: fileId, pinned: true, publishPresentation: publishPresentation)
    }

    @discardableResult public func unpinFile(fileId: String, publishPresentation: Bool = true) -> Bool {
        changeRetention(fileId: fileId, pinned: false, publishPresentation: publishPresentation)
    }
}
