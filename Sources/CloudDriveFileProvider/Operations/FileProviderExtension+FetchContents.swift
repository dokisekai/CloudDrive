import Foundation
import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore
import CloudDriveSync
import CloudDriveContracts
import CloudDriveSupport

extension FileProviderExtension {
    func fetchContents(for itemIdentifier: NSFileProviderItemIdentifier,
                       version requestedVersion: NSFileProviderItemVersion?,
                       request: NSFileProviderRequest,
                       completionHandler: @escaping (URL?, NSFileProviderItem?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let task = Task { [weak self] in
            guard let self else { completionHandler(nil, nil, NSFileProviderError(.serverUnreachable)); return }
            var audit = FinderReadAudit(mode: .full, vaultId: currentVaultIdentifier)
            let id = itemIdentifier.rawValue
            var initialMetadata: FileMetadata?
            var startedMetadata: FileMetadata?
            var admission: FinderReadAdmission?
            var unclaimedHandoff: URL?
            defer {
                // Keep the read admission until failure rollback or completion finishes.
                withExtendedLifetime(admission) {}
                if let unclaimedHandoff { try? FileManager.default.removeItem(at: unclaimedHandoff) }
            }
            var effectiveId = id
            do {
                try Task.checkCancellation()
                try await ensureVaultUnlocked()
                audit.crypto = vfs.isEncrypted ? "ENCRYPTED" : "PLAIN"
                audit.phase = .localLookup
                var item = try findItem(identifier: id)
                effectiveId = item.id
                admission = try await FinderReadAdmission.acquire(vaultID: currentVaultIdentifier, fileID: effectiveId)
                try Task.checkCancellation()
                item = try findItem(identifier: id)
                guard item.id == effectiveId, !item.isDirectory else { throw NSFileProviderError(.versionNoLongerAvailable) }
                // DEF-188：绑定 item 标识，使远端读取失败行能指明「哪个文件」。
                audit.bind(itemName: item.name, parentID: item.parentId, remotePath: item.remotePath)
                cacheManager.beginAccess(fileId: effectiveId)
                defer { cacheManager.endAccess(fileId: effectiveId) }
                func completionItem(_ value: VirtualFileItem) throws -> FileProviderItem {
                    let presentedIdentifier = value.id == id ? try self.fileProviderIdentifier(for: value.id) : itemIdentifier
                    return FileProviderItem(vfsItem: value,
                                            isEncrypted: self.vfs.isEncrypted,
                                            cacheManager: self.cacheManager,
                                            syncManager: self.syncManager,
                                            itemIdentifier: presentedIdentifier,
                                            parentItemIdentifier: try self.fileProviderParentIdentifier(for: value.parentId))
                }
                var deliveredItem: FileProviderItem?
                let cachedHandoff: URL? = try syncManager.withJournalCommit {
                    try validateRequestedContentVersion(requestedVersion, item: item)
                    let metadata = try syncManager.getMetadataPersistent(fileId: effectiveId)
                    initialMetadata = metadata
                    let pending = try syncManager.queue.itemsForFilePersistent(fileId: effectiveId)
                    let protectsEdit = metadata?.syncStatus.protectsLocalChanges == true || !pending.isEmpty
                    // The body creates an independent handoff while the
                    // proof and publication lease are still held.
                    func snapshot(_ source: URL) throws -> URL {
                        let clone = try ContentHandoff.create(from: source, domain: domain)
                        unclaimedHandoff = clone
                        return clone
                    }
                    let verified: URL?
                    if protectsEdit {
                        verified = try metadata.flatMap {
                            try withAcceptedLocalRead(fileID: effectiveId, metadata: $0, pending: pending, snapshot)
                        }
                    } else {
                        verified = try cacheManager.withVerifiedLocalCache(
                            fileId: effectiveId, confirmedETag: metadata?.remoteETag, expectedSize: item.size, snapshot)
                    }
                    if let verified {
                        audit.phase = .localRead
                        audit.cache = "HIT"
                        cacheManager.updateLastAccessed(fileId: effectiveId)
                        deliveredItem = try completionItem(item)
                        return verified
                    }
                    guard !protectsEdit else { throw NSFileProviderError(.serverUnreachable) }
                    var downloading = metadata ?? FileMetadata(fileId: effectiveId, name: item.name, parentId: item.parentId, isDirectory: false, syncStatus: .cloudOnly, remotePath: item.remotePath, size: item.size)
                    downloading.remoteETag = metadata == nil ? item.etag : metadata?.remoteETag
                    downloading.remotePath = item.remotePath ?? downloading.remotePath
                    downloading.syncStatus = .downloading
                    downloading.downloadProgress = 0
                    try syncManager.updateMetadataPersistent(downloading)
                    startedMetadata = downloading
                    return nil
                }
                if let cachedHandoff {
                    unclaimedHandoff = cachedHandoff
                    try Task.checkCancellation()
                    OperationAuditLog.record(op: .download, file: item.name, path: item.parentId, crypto: self.vfs.isEncrypted ? "ENCRYPTED" : "PLAIN", result: .ok, cache: "HIT", remote: item.remotePath, detail: "source=appex mode=full", traceId: audit.traceId, vaultId: audit.vaultId, durationMs: audit.durationMs)
                    progress.completedUnitCount = 100
                    unclaimedHandoff = nil
                    completionHandler(cachedHandoff, deliveredItem, nil)
                    return
                }
                guard let remotePath = item.remotePath ?? initialMetadata?.remotePath else { throw NSFileProviderError(.cannotSynchronize) }
                let observedETag = initialMetadata == nil ? item.etag : initialMetadata?.remoteETag
                let expected = requestedETag(requestedVersion, fileId: effectiveId, remoteETag: observedETag) ?? ContentRevision.canonicalStrongETag(observedETag)
                let provisional = Self.isProvisionalReadVersion(requestedVersion, observedETag: observedETag)
                if let requestedVersion, !requestedVersion.contentVersion.isEmpty,
                   requestedVersion.contentVersion != NSFileProviderItemVersion.beforeFirstSyncComponent, expected == nil, !provisional {
                    throw NSFileProviderError(.versionNoLongerAvailable)
                }
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: tempURL) }
                // REQ001-C.4.6: 字节级进度透传驱动系统返回的 Progress 对象，150ms 节流防 KVO 风暴；
                // 仅在版本校验、缓存提交与交付成功后向 Finder 报告 100%。
                let size = item.size
                let transfer = LiveTransfer(fileId: effectiveId, fileName: item.name,
                                            vaultId: currentVaultIdentifier, totalBytes: size, kind: .downloading, stableId: itemIdentifier.rawValue)
                defer { transfer.finish(succeeded: false) }
                let progressLock = NSLock()
                var lastProgressTick: Date = .distantPast
                audit.phase = .remoteRead
                audit.cache = "MISS"
                let signpostState = PerformanceSignposts.beginInterval(PerformanceSignposts.remoteIO, name: "fetchContents")
                defer {
                    PerformanceSignposts.endInterval(PerformanceSignposts.remoteIO, name: "fetchContents", signpostState)
                }
                // Revision-aware download has no side effects on sync metadata.
                let remoteReadStarted = CFAbsoluteTimeGetCurrent()
                let deliveredETag = try await vfs.downloadConflictContent(fileId: effectiveId, remotePath: remotePath, to: tempURL, expectedETag: expected) { fraction in
                    progressLock.lock()
                    defer { progressLock.unlock() }
                    let now = Date()
                    if fraction >= 1.0 || now.timeIntervalSince(lastProgressTick) >= 0.15 {
                        lastProgressTick = now
                        let bounded = min(1, max(0, fraction))
                        progress.completedUnitCount = min(99, Int64(bounded * 100))
                        transfer.update(Int64(bounded * Double(size)))
                    }
                }
                let remoteReadMs = Int(max(0, (CFAbsoluteTimeGetCurrent() - remoteReadStarted) * 1000))
                try Task.checkCancellation()
                guard (try tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) == item.size else {
                    throw NSFileProviderError(.versionNoLongerAvailable)
                }
                audit.phase = .handoff
                let handoff = try syncManager.withJournalCommit {
                    let current = try syncManager.getMetadataPersistent(fileId: effectiveId)
                    guard let startedMetadata, FinderReadGeneration.ownsDownloading(current, started: startedMetadata),
                          (try syncManager.queue.itemsForFilePersistent(fileId: effectiveId)).isEmpty else {
                        throw NSFileProviderError(.versionNoLongerAvailable)
                    }
                    if let expected, !ContentRevision.sameStrongETag(deliveredETag, expected) { throw NSFileProviderError(.versionNoLongerAvailable) }
                    if provisional && ContentRevision.canonicalStrongETag(deliveredETag) == nil { throw NSFileProviderError(.versionNoLongerAvailable) }
                    // Finder owns successfully delivered clean bytes. Do not publish a second persistent plaintext copy.
                    let snapshot = try ContentHandoff.create(from: tempURL, domain: domain)
                    unclaimedHandoff = snapshot
                    var downloaded = current ?? FileMetadata(fileId: effectiveId, name: item.name, parentId: item.parentId, isDirectory: false, syncStatus: .synced, remotePath: remotePath, size: item.size)
                    downloaded.syncStatus = .synced
                    downloaded.etag = deliveredETag
                    downloaded.remoteETag = deliveredETag
                    downloaded.localPath = nil
                    downloaded.downloadProgress = 1
                    downloaded.lastSyncTime = Date()
                    downloaded.remoteModifiedAt = item.modifiedAt
                    try syncManager.updateMetadataPersistent(downloaded)
                    item.etag = deliveredETag
                    deliveredItem = try completionItem(item)
                    return snapshot
                }
                unclaimedHandoff = handoff
                item.etag = deliveredETag
                try Task.checkCancellation()
                OperationAuditLog.record(
                    op: .download,
                    file: item.name,
                    path: item.parentId,
                    crypto: self.vfs.isEncrypted ? "ENCRYPTED" : "PLAIN",
                    result: .ok,
                    cache: "MISS",
                    remote: remotePath,
                    detail: "source=appex mode=full size=\(item.size) remoteReadMs=\(remoteReadMs)",
                    traceId: audit.traceId,
                    vaultId: audit.vaultId,
                    durationMs: audit.durationMs
                )
                transfer.finish(succeeded: true)
                progress.completedUnitCount = 100
                unclaimedHandoff = nil
                completionHandler(handoff, deliveredItem, nil)
            } catch {
                try? syncManager.withJournalCommit {
                    if let startedMetadata, var current = try syncManager.getMetadataPersistent(fileId: effectiveId),
                       FinderReadGeneration.ownsDownloading(current, started: startedMetadata),
                       (try syncManager.queue.itemsForFilePersistent(fileId: effectiveId)).isEmpty {
                        // Only this admitted attempt may roll back its own generation.
                        let initialStatus = initialMetadata?.syncStatus ?? .cloudOnly
                        current.syncStatus = initialStatus == .downloading ? .cloudOnly : initialStatus
                        current.downloadProgress = initialStatus == .downloading ? 0 : (initialMetadata?.downloadProgress ?? 0)
                        try syncManager.updateMetadataPersistent(current)
                    }
                }
                let mapped: Error = isReadRevisionConflict(error) ? NSFileProviderError(.versionNoLongerAvailable) : error is CancellationError ? CocoaError(.userCancelled) : (error as? NSFileProviderError ?? mapToFileProviderError(error, logUnderlyingError: false))
                recordFinderDownloadFailure(error, mapped: mapped, audit: audit)
                completionHandler(nil, nil, mapped)
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }
}
