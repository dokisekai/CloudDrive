import Foundation
import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore
import CloudDriveSync
import CloudDriveSupport

extension FileProviderExtension {
    public func fetchPartialContents(
        for itemIdentifier: NSFileProviderItemIdentifier,
        version requestedVersion: NSFileProviderItemVersion,
        request: NSFileProviderRequest,
        minimalRange requestedRange: NSRange,
        aligningTo alignment: Int,
        options: NSFileProviderFetchContentsOptions = [],
        completionHandler: @escaping (URL?, NSFileProviderItem?, NSRange, NSFileProviderMaterializationFlags, (any Error)?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: 100)
        let task = Task { [weak self] in
            guard let self else { completionHandler(nil, nil, requestedRange, [], NSFileProviderError(.serverUnreachable)); return }
            var audit = FinderReadAudit(mode: .partial, vaultId: currentVaultIdentifier)
            var temporaryOutput: URL?
            var delivered = false
            defer { if !delivered, let temporaryOutput { try? FileManager.default.removeItem(at: temporaryOutput) } }
            do {
                try Task.checkCancellation()
                try await ensureVaultUnlocked()
                audit.crypto = vfs.isEncrypted ? "ENCRYPTED" : "PLAIN"
                audit.phase = .localLookup
                var item = try findItem(identifier: itemIdentifier.rawValue)
                // A directory has no byte stream, but its identity still
                // exists. Never turn a type mismatch into a Finder deletion.
                guard !item.isDirectory else { throw NSFileProviderError(.versionNoLongerAvailable) }
                let effectiveId = item.id
                let admission = try await FinderReadAdmission.acquire(vaultID: currentVaultIdentifier, fileID: effectiveId)
                defer { withExtendedLifetime(admission) {} }
                try Task.checkCancellation()
                item = try findItem(identifier: itemIdentifier.rawValue)
                guard item.id == effectiveId, !item.isDirectory else { throw NSFileProviderError(.versionNoLongerAvailable) }
                // DEF-188：绑定 item 标识，使分段读取失败行能指明「哪个文件」。
                audit.bind(itemName: item.name, parentID: item.parentId, remotePath: item.remotePath)
                cacheManager.beginAccess(fileId: effectiveId)
                defer { cacheManager.endAccess(fileId: effectiveId) }
                let bounds = try AlignedReadRange.calculate(location: requestedRange.location, length: requestedRange.length, alignment: alignment, fileSize: item.size)
                let expected = requestedETag(requestedVersion, fileId: effectiveId, remoteETag: item.etag)
                let temporaryDirectory = (try? NSFileProviderManager(for: domain)?.temporaryDirectoryURL()) ?? FileManager.default.temporaryDirectory
                let output = temporaryDirectory.appendingPathComponent("partial-" + UUID().uuidString)
                temporaryOutput = output
                guard FileManager.default.createFile(atPath: output.path, contents: Data()) else { throw CocoaError(.fileWriteUnknown) }
                let writer = try FileHandle(forWritingTo: output)
                defer { try? writer.close() }
                // A sparse output and bounded chunks keep large caller ranges from
                // allocating the entire requested range as one Data object.
                try writer.truncate(atOffset: UInt64(bounds.end))
                var initialReadMetadata: FileMetadata?
                var provisional = false
                var localSnapshot: URL?
                defer { if let localSnapshot { try? FileManager.default.removeItem(at: localSnapshot) } }
                var reader: FileHandle? = try syncManager.withJournalCommit {
                    try validateRequestedContentVersion(requestedVersion, item: item)
                    let metadata = try syncManager.getMetadataPersistent(fileId: effectiveId)
                    initialReadMetadata = metadata
                    provisional = Self.isProvisionalReadVersion(requestedVersion, observedETag: metadata?.remoteETag)
                    let queued = try syncManager.queue.itemsForFilePersistent(fileId: effectiveId)
                    let protectsEdit = metadata?.syncStatus.protectsLocalChanges == true || !queued.isEmpty
                    func snapshot(_ source: URL) throws -> URL {
                        let clone = try ContentHandoff.create(from: source, domain: domain)
                        localSnapshot = clone
                        return clone
                    }
                    let verified: URL?
                    if protectsEdit {
                        verified = try metadata.flatMap {
                            try withAcceptedLocalRead(fileID: effectiveId, metadata: $0, pending: queued, snapshot)
                        }
                    } else {
                        verified = try cacheManager.withVerifiedLocalCache(
                            fileId: effectiveId, confirmedETag: metadata?.remoteETag, expectedSize: item.size, snapshot)
                    }
                    if let verified {
                        audit.phase = .localRead
                        audit.cache = "HIT"
                        return try FileHandle(forReadingFrom: verified)
                    }
                    guard !protectsEdit, expected != nil || provisional else { throw NSFileProviderError(.versionNoLongerAvailable) }
                    return nil
                }
                // A backend without a native, revision-pinned range performs one
                // verified full hydration for this partial request, not one GET per chunk.
                var fallbackSnapshot: URL?
                var fallbackTag: String?
                defer { if let fallbackSnapshot { try? FileManager.default.removeItem(at: fallbackSnapshot) } }
                var fallbackTransfer: LiveTransfer?
                defer { fallbackTransfer?.finish(succeeded: delivered) }
                func openFullFallback() async throws -> FileHandle {
                    audit.phase = .remoteRead
                    audit.cache = "MISS"
                    let snapshot = temporaryDirectory.appendingPathComponent("partial-full-" + UUID().uuidString)
                    fallbackSnapshot = snapshot
                    let transfer = LiveTransfer(fileId: effectiveId, fileName: item.name,
                        vaultId: currentVaultIdentifier, totalBytes: item.size, kind: .downloading, stableId: itemIdentifier.rawValue)
                    fallbackTransfer = transfer
                    let size = item.size
                    let deliveredTag = try await vfs.downloadConflictContent(fileId: effectiveId, remotePath: item.remotePath ?? "", to: snapshot, expectedETag: expected) { fraction in
                        guard fraction.isFinite else { return }
                        let bounded = min(0.99, max(0, fraction))
                        progress.completedUnitCount = max(progress.completedUnitCount, Int64(bounded * 90))
                        transfer.update(Int64(Double(max(0, size)) * bounded))
                    }
                    guard ContentRevision.canonicalStrongETag(deliveredTag) != nil,
                          provisional || ContentRevision.sameStrongETag(deliveredTag, expected),
                          (try snapshot.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) == item.size else {
                        throw NSFileProviderError(.versionNoLongerAvailable)
                    }
                    fallbackTag = deliveredTag
                    audit.phase = .remoteRead
                    audit.cache = "MISS"
                    return try FileHandle(forReadingFrom: snapshot)
                }
                if reader == nil, bounds.length > 0, (!vfs.supportsRemoteRange || provisional) {
                    reader = try await openFullFallback()
                }
                defer { try? reader?.close() }
                if reader == nil, bounds.length > 0 {
                    // Repeated cached ranges are local reads until an actual
                    // missing range causes a network request.
                    audit.phase = .localRead
                    audit.cache = "HIT"
                }
                var transfer: LiveTransfer? = nil
                defer { transfer?.finish(succeeded: delivered) }
                var offset = bounds.start
                while offset < bounds.end {
                    try Task.checkCancellation()
                    let count = min(4 * 1024 * 1024, bounds.end - offset)
                    let bytes: Data
                    if let reader {
                        try reader.seek(toOffset: UInt64(offset))
                        bytes = try reader.read(upToCount: count) ?? Data()
                    } else {
                        if let revision = ContentRevision.canonicalStrongETag(expected) {
                            let key = FinderReadRangeCache.Key(vaultID: currentVaultIdentifier, objectID: effectiveId,
                                revision: revision, lower: Int64(offset), upper: Int64(offset + count - 1))
                            if let hit = await FinderReadRangeCache.shared.get(key) {
                                bytes = hit
                            } else {
                                audit.phase = .remoteRead
                                audit.cache = "MISS"
                                if transfer == nil {
                                    transfer = LiveTransfer(fileId: effectiveId, fileName: item.name, vaultId: currentVaultIdentifier,
                                        totalBytes: Int64(bounds.length), kind: .downloading, stableId: itemIdentifier.rawValue)
                                }
                                do {
                                    bytes = try await vfs.readRange(fileId: effectiveId, range: Int64(offset)...Int64(offset + count - 1), expectedETag: revision)
                                    if bytes.count == count { await FinderReadRangeCache.shared.put(bytes, key: key) }
                                } catch StorageError.notSupported {
                                    // Capability may be server/resource-specific. Only
                                    // explicit unsupported errors permit a verified
                                    // full read; stale, corrupt, or auth failures do not.
                                    transfer?.finish(succeeded: false)
                                    transfer = nil
                                    let full = try await openFullFallback()
                                    reader = full
                                    try full.seek(toOffset: UInt64(offset))
                                    bytes = try full.read(upToCount: count) ?? Data()
                                }
                            }
                        } else {
                            throw NSFileProviderError(.versionNoLongerAvailable)
                        }
                    }
                    guard bytes.count == count else { throw NSFileProviderError(.versionNoLongerAvailable) }
                    try writer.seek(toOffset: UInt64(offset))
                    try writer.write(contentsOf: bytes)
                    offset += count
                    transfer?.update(Int64(offset - bounds.start))
                    let sliceFraction = Double(offset - bounds.start) / Double(max(1, bounds.length))
                    let units = fallbackSnapshot == nil ? min(99, Int64(sliceFraction * 100)) : min(99, 90 + Int64(sliceFraction * 9))
                    progress.completedUnitCount = max(progress.completedUnitCount, units)
                }
                audit.phase = .handoff
                let completionItem: FileProviderItem = try syncManager.withJournalCommit {
                    // effectiveId 已是内部键；完成阶段不得再走外部稳定身份解析。
                    let current = try self.findCurrentItem(identifier: effectiveId)
                    if reader == nil || fallbackSnapshot != nil {
                        let currentMetadata = try syncManager.getMetadataPersistent(fileId: effectiveId)
                        let queued = try syncManager.queue.itemsForFilePersistent(fileId: effectiveId)
                        guard currentMetadata?.syncStatus.protectsLocalChanges != true, queued.isEmpty else {
                            throw NSFileProviderError(.versionNoLongerAvailable)
                        }
                    }
                    try self.validateRequestedContentVersion(requestedVersion, item: current)
                    // The full fallback is temporary, solely for producing this range.
                    // Never publish a persistent file or claim the entire item is downloaded.
                    if fallbackSnapshot != nil, let fallbackTag, let before = initialReadMetadata,
                       var observed = try syncManager.getMetadataPersistent(fileId: effectiveId),
                       FinderReadGeneration.sameCleanSnapshot(observed, before: before),
                       (provisional || ContentRevision.sameStrongETag(observed.remoteETag, fallbackTag)) {
                        observed.etag = fallbackTag
                        observed.remoteETag = fallbackTag
                        try syncManager.updateMetadataPersistent(observed)
                    }
                    let presentedIdentifier = current.id == itemIdentifier.rawValue ? try self.fileProviderIdentifier(for: current.id) : itemIdentifier
                    return FileProviderItem(vfsItem: current,
                                            isEncrypted: self.vfs.isEncrypted,
                                            cacheManager: self.cacheManager,
                                            syncManager: self.syncManager,
                                            itemIdentifier: presentedIdentifier,
                                            parentItemIdentifier: try self.fileProviderParentIdentifier(for: current.parentId))
                }
                try Task.checkCancellation()
                delivered = true
                audit.recordPartialSuccess(size: bounds.length)
                progress.completedUnitCount = 100
                completionHandler(output, completionItem, NSRange(location: bounds.start, length: bounds.length), [], nil)
            } catch {
                let mapped: Error = isReadRevisionConflict(error) ? NSFileProviderError(.versionNoLongerAvailable) : error is CancellationError ? CocoaError(.userCancelled) : (error as? NSFileProviderError ?? mapToFileProviderError(error, logUnderlyingError: false))
                recordFinderDownloadFailure(error, mapped: mapped, audit: audit)
                completionHandler(nil, nil, requestedRange, [], mapped)
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }
}
