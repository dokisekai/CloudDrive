import Foundation
import FileProvider
import CloudDriveCore
import CloudDriveSupport

extension FileProviderExtension {
    func thumbnailIdentifier(_ id: String) -> String {
        let vault = currentVaultIdentifier
        return vault.utf8.map { String(format: "%02x", $0) }.joined() + ":" + id.utf8.map { String(format: "%02x", $0) }.joined()
    }

    func isOfflineFailure(_ error: Error) -> Bool {
        if let error = error as? URLError { return [.notConnectedToInternet, .networkConnectionLost, .cannotConnectToHost, .timedOut, .cannotFindHost, .dnsLookupFailed].contains(error.code) }
        if let error = error as? StorageError {
            switch error { case .networkError, .notConfigured: return true; case .serverError(let code, _): return code >= 500; default: return false }
        }
        if let error = error as? VFSError {
            switch error { case .networkError, .storageNotConfigured: return true; default: return false }
        }
        return (error as? NSFileProviderError)?.code == .serverUnreachable
    }

    static func cleanCacheMatchesReadRevision(localETag: String?, remoteETag: String?) -> Bool {
        ContentRevision.sameStrongETag(localETag, remoteETag)
    }

    func isReadRevisionConflict(_ error: Error) -> Bool {
        return (error as? StorageError)?.isPreconditionFailure == true
    }

    func requestedETag(_ version: NSFileProviderItemVersion?, fileId: String? = nil, remoteETag: String? = nil) -> String? {
        guard let bytes = version?.contentVersion, let value = String(data: bytes, encoding: .utf8) else { return nil }
        var candidates = [remoteETag]
        if let fileId, let metadata = try? syncManager.getMetadataPersistent(fileId: fileId) {
            candidates += [metadata.remoteETag, metadata.etag]
        }
        let matches = candidates.compactMap { $0 }.filter { ContentRevision.matchesETagToken(value, etag: $0) }
        // Prefer an actually observed wire-format strong validator.
        if let observed = matches.first(where: { ContentRevision.canonicalStrongETag($0) == $0 }) { return observed }
        if let observed = matches.first { return ContentRevision.canonicalStrongETag(observed) }
        guard value.hasPrefix("etag:") else { return nil }
        return ContentRevision.canonicalStrongETag(String(value.dropFirst(5)))
    }

    /// Metadata-only NAS listings deliberately have no byte validator.
    /// A current provisional version may hydrate once into a strong snapshot;
    /// it is never permission to deliver stale cached bytes or to mutate remote content.
    static func isProvisionalReadVersion(_ version: NSFileProviderItemVersion?, observedETag: String?) -> Bool {
        guard observedETag == nil, let version,
              let value = String(data: version.contentVersion, encoding: .utf8) else { return false }
        return value.hasPrefix("unverified:")
    }

    func validateRequestedContentVersion(_ version: NSFileProviderItemVersion?, item: VirtualFileItem) throws {
        guard let version, !version.contentVersion.isEmpty,
              version.contentVersion != NSFileProviderItemVersion.beforeFirstSyncComponent else { return }
        let metadata = try syncManager.getMetadataPersistent(fileId: item.id)
        let current = try makeItem(vfsItem: item, isEncrypted: vfs.isEncrypted).itemVersion.contentVersion
        if ContentRevision.sameVersion(version.contentVersion, current, observedETags: [item.etag, metadata?.etag, metadata?.remoteETag].compactMap { $0 }) { return }
        if let metadata, isUploadedGenerationBase(version.contentVersion, metadata: metadata, item: item) {
            logInfo(.fileOps, "🕰️ validateRequestedContentVersion: Accepted creation-time local baseline (upload state change not yet published to the system)item=\(item.name)")
            return
        }
        logWarning(.fileOps, "Finder read rejected: content revision changed (versionNoLongerAvailable)")
        throw NSFileProviderError(.versionNoLongerAvailable)
    }

    /// Reverting a rejected rename, regardless of stale version token format,
    /// to the exact current namespace is
    /// not a mutation. Never acknowledge from the local VFS row alone: prove
    /// the same directory pointer in a fresh remote parent listing, then
    /// recheck the resolved stable identity and pending state under the lease.
    func acknowledgeRevertedLegacyDirectoryRelocation(_ version: NSFileProviderItemVersion,
        item: VirtualFileItem, requestedName: String, requestedParent: NSFileProviderItemIdentifier) async throws -> FileProviderItem? {
        // A retried identical relocation after confirmed MOVE is a no-op in
        // either provider. The actual directory (plain path or encrypted
        // pointer), active identity, parent and pending state must still match.
        guard item.isDirectory,
              requestedName == item.name,
              requestedParent == (try fileProviderParentIdentifier(for: item.parentId)),
              let path = item.remotePath, !path.isEmpty,
              let meta = try syncManager.getMetadataPersistent(fileId: item.id),
              meta.syncStatus == .synced || meta.syncStatus == .cloudOnly || meta.syncStatus == .pendingMove,
              !syncManager.hasPendingOperation(fileId: item.id),
              !syncManager.hasUnresolvedWALOperation(objectIds: [item.id]) else { return nil }
        let identity = try fileProviderIdentifier(for: item.id)
        let entries = try await vfs.listOnlineDirectory(directoryId: item.parentId)
        guard entries.contains(where: { $0.isDirectory && $0.id == item.id && $0.name == item.name
            && $0.parentId == item.parentId && $0.remotePath == path }) else { return nil }
        return try syncManager.withJournalCommit {
            guard let latest = try vfs.getItem(id: item.id), latest.isDirectory,
                  latest.name == item.name, latest.parentId == item.parentId, latest.remotePath == path,
                  try fileProviderIdentifier(for: latest.id) == identity,
                  let current = try syncManager.getMetadataPersistent(fileId: latest.id),
                  current.syncStatus == .synced || current.syncStatus == .cloudOnly,
                  !syncManager.hasPendingOperation(fileId: latest.id),
                  !syncManager.hasUnresolvedWALOperation(objectIds: [latest.id]) else { return nil }
            return try makeItem(vfsItem: latest, isEncrypted: vfs.isEncrypted)
        }
    }

    func validateBaseVersion(_ version: NSFileProviderItemVersion, item: VirtualFileItem, preserving contents: URL? = nil, allowLegacyDirectoryRelocation: Bool = false, allowDirectDirectoryRelocation: Bool = false) throws {
        let metadata = try syncManager.getMetadataPersistent(fileId: item.id)
        let presentation = try makeItem(vfsItem: item, isEncrypted: vfs.isEncrypted)
        let current = presentation.itemVersion.contentVersion
        // All new interactive mutations are blocked for an unresolved MOVE.
        // Keep the legacy version checks for settled items only.
        try syncManager.requireTransferWritable(item.id)
        guard !version.contentVersion.isEmpty,
              version.contentVersion != NSFileProviderItemVersion.beforeFirstSyncComponent,
              !ContentRevision.sameVersion(version.contentVersion, current, observedETags: [item.etag, metadata?.etag, metadata?.remoteETag].compactMap { $0 }) else { return }
        if let metadata, isUploadedGenerationBase(version.contentVersion, metadata: metadata, item: item) {
            logInfo(.fileOps, "🕰️ validateBaseVersion: Accepted creation-time local baseline (upload state change not yet published to the system)item=\(item.name)")
            return
        }
        if allowLegacyDirectoryRelocation, item.isDirectory, vfs.isEncrypted, contents == nil,
           !syncManager.hasPendingOperation(fileId: item.id),
           presentation.matchesLegacyEncryptedDirectoryRelocation(version) {
            logInfo(.fileOps, "Encrypted directory relocation accepted: exact legacy namespace presentation")
            return
        }
        if allowDirectDirectoryRelocation, !vfs.isEncrypted, item.isDirectory, contents == nil,
           !syncManager.hasPendingOperation(fileId: item.id),
           !syncManager.hasUnresolvedWALOperation(objectIds: [item.id]),
           presentation.matchesDirectDirectoryRelocation(version) {
            logInfo(.fileOps, "Direct directory relocation accepted: exact namespace presentation")
            return
        }
        // Saving a stale Finder edit cannot replace the newer revision.
        // REQ001-D.5.2（O-07/AD-89 R-b①）：恢复通道撤销——被拒绝的过期写入不再独立备份，直接拒绝。
        // preserving 形参 dormant 保留（调用面签名稳定，不再消费）。
        signalEnumeratorDebounced(for: .workingSet)
        logWarning(.fileOps, "Finder edit rejected: content revision changed (versionNoLongerAvailable)")
        throw NSFileProviderError(.versionNoLongerAvailable)
    }

    /// 版本基座翻转容忍（2026-12-10 删除/编辑卡死根因）：上传成功把 contentVersion 基座从
    /// `local:<hash>` 翻转为 `etag:<…>`，但 recordWALSuccess 不写 sync_change_log（AD-73⑦），
    /// fileproviderd 的版本记录停留在创建期 `local:` 且把该版本钉死在操作任务里重试，
    /// 导致删除/编辑/移动被 -2009 永久卡住。此处用 ContentRevision.localGenerationToken
    /// 重放创建期 token：相等则证明系统所据版本正是已上传的那个代次（mtime/size/localPath
    /// 任一变化都会产生不同 token），予以放行。数据安全的最终守卫在远端条件写
    /// （If-Match / If-None-Match，412 → 冲突分叉/阻断），本层放行不会静默覆盖远端新版本。
    private func isUploadedGenerationBase(_ data: Data, metadata: FileMetadata, item: VirtualFileItem) -> Bool {
        guard let value = String(data: data, encoding: .utf8), value.hasPrefix("local:") else { return false }
        // 精确重放：与当前元数据的创建期 token 逐字节一致（同一代次的幂等重试）。
        if value == ContentRevision.localGenerationToken(metadata: metadata, fallbackModifiedAt: item.modifiedAt) { return true }
        // 翻转宽容：元数据已干净同步（synced=不存在任何未上传本地代次）时，系统持有的
        // local: 基座只可能是「已上传那一代」的创建期版本——local: 版本仅在脏态投递，
        // 脏代次既已上传完成，该基座指向的内容即远端当前内容（创建瞬间的 localPath/mtime
        // 等精确输入可能已不可重放，故不强制逐字节相等）。远端若另有更新版本，由远端条件
        // 删除/条件写的 If-Match→412 冲突链兜底（无静默数据丢失），本层放行以消除
        // fileproviderd 钉死版本重试导致的 -2009 永久卡死。
        if metadata.syncStatus == .synced { return true }
        // System-managed content releases the app staging cache on upload
        // confirmation. Replay an exact confirmed current-generation WAL
        // witness rather than accepting all cloudOnly local: versions.
        if metadata.syncStatus == .cloudOnly,
           let stable = sync.currentStableIdentifier(vaultId: currentVaultIdentifier, internalId: item.id),
           (try? syncManager.matchesConfirmedLocalGeneration(value, metadata: metadata, stableID: stable)) == true {
            return true
        }
        // 若云端未见更新修订（remoteETag 未偏离已同步 etag）且本地缓存字节仍在，允许沿用创建期版本读取缓存（防误降级后阻断离线预览）
        if ContentRevision.sameStrongETag(metadata.etag, metadata.remoteETag) && cacheManager.isCached(fileId: item.id) {
            return true
        }
        return false
    }
}
