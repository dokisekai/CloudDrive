import Foundation
import Darwin
import CloudDriveContracts

extension CacheService {
    /// UI hint only: no lock or content handoff. Delivering bytes requires
    /// withVerifiedLocalCache, which validates under journal/content leases.
    public func hasVerifiedLocalCache(fileId: String, confirmedETag: String?, expectedSize: Int64) -> Bool {
        guard expectedSize >= 0, metadataStore.isHealthy,
              let tag = ContentRevision.canonicalStrongETag(confirmedETag),
              let entry = try? contentIndex.get(fileId), ContentRevision.sameStrongETag(entry.etag, tag),
              entry.size == expectedSize else { return false }
        return contentIndex.matches(entry, url: storage.localPath(for: fileId))
    }

    /// A non-authoritative presentation hint for an accepted local generation.
    public func hasVerifiedLocalGeneration(fileId: String, expectedModifiedAt: Date?,
                                           expectedSize: Int64) -> Bool {
        guard metadataStore.isHealthy, let expectedModifiedAt,
              let entry = try? contentIndex.get(fileId),
              entry.generation == expectedModifiedAt.timeIntervalSince1970,
              entry.size == expectedSize else { return false }
        return contentIndex.matches(entry, url: storage.localPath(for: fileId))
    }

    /// Consume only a confirmed clean replica. The synchronous body must finish
    /// reading or produce an independent handoff before returning, not retain
    /// the cache URL. Journal -> content -> publication is the lock order.
    /// A missing/unreadable proof is a cache miss, never a reason to erase bytes.
    public func withVerifiedLocalCache<Result>(fileId: String, confirmedETag: String?,
                                               expectedSize: Int64, _ body: (URL) throws -> Result) throws -> Result? {
        guard expectedSize >= 0,
              let tag = ContentRevision.canonicalStrongETag(confirmedETag) else { return nil }
        return try syncManager.withJournalCommit {
            guard metadataStore.isHealthy else { return nil }
            let ids = Set([accessKey(fileId), "/" + accessKey(fileId)])
            guard !syncManager.hasUnresolvedWALOperation(objectIds: ids) else { return nil }
            for id in ids {
                if syncManager.hasPendingOperation(fileId: id) || syncManager.hasPendingUpload(fileId: id) { return nil }
                if let metadata = try syncManager.getMetadataPersistent(fileId: id) {
                    guard !metadata.isDirectory, metadata.syncStatus == .synced || metadata.syncStatus == .cloudOnly else { return nil }
                    guard metadata.remoteETag == nil || ContentRevision.sameStrongETag(metadata.remoteETag, tag) else { return nil }
                }
            }
            let descriptor = leaseDescriptor(fileId: fileId)
            guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
            defer { close(descriptor) }
            var locked: Int32
            repeat { locked = flock(descriptor, LOCK_SH) } while locked != 0 && errno == EINTR
            guard locked == 0 else { throw CocoaError(.fileReadUnknown) }
            defer { _ = flock(descriptor, LOCK_UN) }
            return try withPublicationLease(fileId: fileId) {
                let url = storage.localPath(for: fileId)
                let existing = try? contentIndex.get(fileId)
                let proof = existing ?? (try? contentIndex.upgradeLegacy(fileId: fileId, url: url,
                                                                         expectedSize: expectedSize, confirmedETag: tag))
                guard let entry = proof, ContentRevision.sameStrongETag(entry.etag, tag),
                      entry.size == expectedSize, contentIndex.matches(entry, url: url) else { return nil }
                let result = try body(url)
                // Detect a concurrent external replacement even if it bypassed
                // our locks. Never authorize a handoff of unverified bytes.
                guard contentIndex.matches(entry, url: url) else { throw CocoaError(.fileReadUnknown) }
                return result
            }
        }
    }

    /// Read a cached accepted local generation, not an old clean replica. No
    /// metadata is created or repaired by this path; missing proof fails closed.
    public func withVerifiedLocalGeneration<Result>(fileId: String, expectedModifiedAt: Date?,
                                                     expectedSize: Int64, _ body: (URL) throws -> Result) throws -> Result? {
        guard expectedSize >= 0, let expectedModifiedAt else { return nil }
        let generation = expectedModifiedAt.timeIntervalSince1970
        return try syncManager.withJournalCommit {
            guard metadataStore.isHealthy else { return nil }
            let url = storage.localPath(for: fileId)
            var found = false
            for id in Set([accessKey(fileId), "/" + accessKey(fileId)]) {
                guard let metadata = try syncManager.getMetadataPersistent(fileId: id) else { continue }
                found = true
                guard !metadata.isDirectory, metadata.localPath == url.path,
                      metadata.localModifiedAt?.timeIntervalSince1970 == generation,
                      metadata.size == expectedSize else { return nil }
                switch metadata.syncStatus {
                case .pendingUpload, .uploading, .partialUpload, .localOnly, .conflict: break
                case .error where metadata.localModifiedAt.map({ $0 > (metadata.lastSyncTime ?? .distantPast) }) == true: break
                default: return nil
                }
            }
            guard found else { return nil }
            let descriptor = leaseDescriptor(fileId: fileId)
            guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
            defer { close(descriptor) }
            var locked: Int32
            repeat { locked = flock(descriptor, LOCK_SH) } while locked != 0 && errno == EINTR
            guard locked == 0 else { throw CocoaError(.fileReadUnknown) }
            defer { _ = flock(descriptor, LOCK_UN) }
            return try withPublicationLease(fileId: fileId) {
                let existing = try? contentIndex.get(fileId)
                let proof = existing ?? (try? contentIndex.upgradeLegacy(fileId: fileId, url: url,
                                                                         expectedSize: expectedSize, generation: generation))
                guard let entry = proof, entry.generation == generation,
                      entry.size == expectedSize, contentIndex.matches(entry, url: url) else { return nil }
                let result = try body(url)
                guard contentIndex.matches(entry, url: url) else { throw CocoaError(.fileReadUnknown) }
                return result
            }
        }
    }

    /// System-first migration primitive. Only remove the application's own
    /// confirmed replica, never evict the system's materialized file or unlink
    /// an accepted edit. The caller must supply an independently verified
    /// current remote revision, not infer authority from a cache record.
    public func releaseVerifiedCleanReplica(fileId: String, currentRemoteETag: String?,
                                            expectedSize: Int64, dryRun: Bool = true) throws -> Bool {
        guard expectedSize >= 0, let tag = ContentRevision.canonicalStrongETag(currentRemoteETag) else { return false }
        return try syncManager.withJournalCommit {
            let ids = Set([accessKey(fileId), "/" + accessKey(fileId)])
            guard metadataStore.isHealthy, !syncManager.hasUnresolvedWALOperation(objectIds: ids),
                  (try syncManager.queue.itemsForFilePersistent(fileId: fileId)).isEmpty else { return false }
            let descriptor = leaseDescriptor(fileId: fileId)
            guard descriptor >= 0 else { return false }
            defer { close(descriptor) }
            guard flock(descriptor, LOCK_EX | LOCK_NB) == 0 else { return false }
            defer { _ = flock(descriptor, LOCK_UN) }
            guard !isProtected(fileId: fileId) else { return false }
            return try withPublicationLease(fileId: fileId) {
                let url = storage.localPath(for: fileId)
                guard let metadata = try syncManager.getMetadataPersistent(fileId: fileId),
                      !metadata.isDirectory, metadata.syncStatus == .synced || metadata.syncStatus == .cloudOnly,
                      metadata.size == expectedSize, ContentRevision.sameStrongETag(metadata.etag, tag),
                      ContentRevision.sameStrongETag(metadata.remoteETag, tag),
                      metadata.localPath == nil || metadata.localPath == url.path,
                      let entry = try contentIndex.get(fileId), entry.size == expectedSize,
                      ContentRevision.sameStrongETag(entry.etag, tag), contentIndex.matches(entry, url: url),
                      try CacheDiskStorage.computeSHA256(of: url) == entry.hash,
                      contentIndex.matches(entry, url: url) else { return false }
                if dryRun { return true }
                // Invalidate the private path before removing it. Keep remote
                // sync state and independent native pin/access policy intact.
                var updated = metadata
                updated.localPath = nil
                try syncManager.updateMetadataPersistent(updated)
                try storage.remove(fileId: fileId)
                guard !storage.exists(fileId: fileId) else { throw CocoaError(.fileWriteUnknown) }
                try contentIndex.remove(fileId)
                _ = metadataStore.remove(for: fileId)
                metadataStore.save(immediate: true)
                // No postEvictionNotification, markEvictedIfClean or system evict.
                // Global blob sweeping is a separate audited migration step.
                return true
            }
        }
    }

    /// Best-effort promotion after a durable remote upload receipt. The caller
    /// supplies the SHA-256 of the immutable plaintext snapshot that received
    /// the strong ETag, not a hash derived from mutable sync metadata.
    public func promoteVerifiedCache(fileId: String, confirmedETag: String?,
                                     uploadedSHA256: String, expectedSize: Int64) -> Bool {
        guard expectedSize >= 0,
              let tag = ContentRevision.canonicalStrongETag(confirmedETag) else { return false }
        return (try? syncManager.withJournalCommit {
            let descriptor = leaseDescriptor(fileId: fileId)
            guard descriptor >= 0 else { throw CocoaError(.fileReadUnknown) }
            defer { close(descriptor) }
            var locked: Int32
            repeat { locked = flock(descriptor, LOCK_SH) } while locked != 0 && errno == EINTR
            guard locked == 0 else { throw CocoaError(.fileReadUnknown) }
            defer { _ = flock(descriptor, LOCK_UN) }
            return try withPublicationLease(fileId: fileId) {
                let url = storage.localPath(for: fileId)
                guard let entry = try contentIndex.get(fileId), entry.hash == uploadedSHA256,
                      entry.size == expectedSize, contentIndex.matches(entry, url: url) else { return false }
                try contentIndex.rebind(entry, etag: tag, generation: entry.generation)
                return true
            }
        }) ?? false
    }

    public func matchingConfirmedSource(for incomingFileId: String) -> (fileId: String, etag: String)? {
        guard metadataStore.isHealthy,
              let incoming = try? contentIndex.get(incomingFileId),
              contentIndex.matches(incoming, url: storage.localPath(for: incomingFileId)),
              let candidates = try? contentIndex.candidates(hash: incoming.hash, size: incoming.size) else { return nil }
        for candidate in candidates where candidate.fileId != incoming.fileId {
            do {
                let metadata = try syncManager.getMetadataPersistent(fileId: candidate.fileId) ?? syncManager.getMetadataPersistent(fileId: "/" + candidate.fileId)
                guard let metadata, !metadata.isDirectory, metadata.syncStatus == .synced,
                      metadata.size == incoming.size,
                      metadata.localPath == storage.localPath(for: metadata.fileId).path,
                      let tag = try? StorageContentVerification.mutationETag(metadata.etag, required: true),
                      metadata.remoteETag == nil || ContentRevision.sameStrongETag(metadata.remoteETag, tag),
                      contentIndex.matches(candidate, url: storage.localPath(for: metadata.fileId)),
                      !syncManager.hasPendingOperation(fileId: metadata.fileId) else { continue }
                let confirmed = ContentRevision.sameStrongETag(candidate.etag, tag) || (candidate.generation != nil && candidate.generation == metadata.localModifiedAt?.timeIntervalSince1970 && metadata.lastSyncTime.map { $0.timeIntervalSince1970 >= candidate.generation! } == true)
                if confirmed { return (metadata.fileId, tag) }
            } catch { continue }
        }
        return nil
    }

    /// Called only after publishing the immutable accepted creation snapshot.
    public func bindAcceptedGeneration(fileId: String, modifiedAt: Date) {
        try? withPublicationLease(fileId: fileId) {
            guard let entry = try contentIndex.get(fileId), contentIndex.matches(entry, url: storage.localPath(for: fileId)) else { return }
            try contentIndex.rebind(entry, etag: nil, generation: modifiedAt.timeIntervalSince1970)
        }
    }
}
