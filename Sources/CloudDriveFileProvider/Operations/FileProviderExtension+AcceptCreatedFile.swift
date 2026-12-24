import Foundation
import FileProvider
import CloudDriveCore
import CloudDriveSupport

extension FileProviderExtension {
    /// Accept exactly one immutable input generation before publishing it to Finder.
    func createdFileDestination(itemTemplate: NSFileProviderItem, parentId: String) throws -> (fileId: String, remotePath: String, excluded: Bool) {
        let (fileId, remotePath) = try vfs.resolveFileDestination(
            name: itemTemplate.filename,
            parentId: parentId,
            rootStoragePath: vaultInfo?.storagePath ?? "/"
        )
        let checkPath = (try? exactIgnorePath(name: itemTemplate.filename, parentId: parentId)) ?? itemTemplate.filename
        let excluded = itemTemplate.filename.hasSuffix(".nosync")
            || IgnoreRuleEngine.shared.shouldIgnore(path: checkPath, name: itemTemplate.filename, isDirectory: false, vaultId: currentVaultIdentifier)
            || IgnoreRuleEngine.shared.isUserExcluded(vaultId: currentVaultIdentifier, path: itemTemplate.filename)
            || IgnoreRuleEngine.shared.isUserExcluded(vaultId: currentVaultIdentifier, path: checkPath)
            || IgnoreRuleEngine.shared.shouldIgnore(path: remotePath, name: itemTemplate.filename, isDirectory: false, vaultId: currentVaultIdentifier)
        return (fileId, remotePath, excluded)
    }

    func acceptCreatedFile(itemTemplate: NSFileProviderItem, parentId: String, staged: URL, preparedCacheId: String? = nil) throws -> FileProviderItem {
        let namespaceVaultId = try verifiedNamespaceAdmissionVaultId()
        let (canonicalId, remotePath, excluded) = try createdFileDestination(itemTemplate: itemTemplate, parentId: parentId)
        let size = Int64(try staged.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        let status: SyncStatus = excluded ? .localOnly : .pendingUpload
        let acceptedModifiedAt = Date()
        let accepted = try vfs.withNamespaceCreateAcceptance(parentId: parentId, name: itemTemplate.filename, isDirectory: false, protectPendingMoves: true) {
          try syncManager.withJournalCommit { () throws -> FileMetadata in
            try Task.checkCancellation()
            try syncManager.requireTransferWritable(parentId, addingChild: true)
            if !FileSlotTimelineFeature.isEnabled(forVaultId: namespaceVaultId, qualifiedEncryptedStorage: productionQualifiedEncryptedAdmission), let managed = try vfs.database.fileSlotSnapshot(remotePath: remotePath) {
                guard let owner = managed.visibleOwner,
                      syncManager.hasPendingCreateAcceptance(objectId: owner),
                      try vfs.resolveItemIdentifier(itemTemplate.itemIdentifier.rawValue) == owner else {
                    throw NSFileProviderError(.filenameCollision)
                }
            }
            let fileId: String
            do {
                fileId = try vfs.database.selectFileCreateKey(
                    canonicalId: canonicalId, parentId: parentId, name: itemTemplate.filename,
                    remotePath: remotePath, requestedStableId: itemTemplate.itemIdentifier.rawValue
                )
            } catch let error as StorageError where error.statusCode == 409 {
                throw NSFileProviderError(.filenameCollision)
            }
            // DEF-100: reject a visible collision before journaling or writing
            // either sync track. A pending journal-first acceptance for this exact
            // object is a retried save, not a collision: `acceptCreatedFile` still
            // fails closed unless every accepted identity matches byte-exactly.
            let isRetriedAcceptance = syncManager.hasPendingCreateAcceptance(objectId: fileId)
            if !isRetriedAcceptance, var conflict = try syncManager.inspectCreateKeyConflict(objectId: fileId) {
                switch conflict {
                case .liveLegacyMetadata, .livePendingOperation:
                    throw NSFileProviderError(.filenameCollision)
                case .liveSyncV2Item, .orphanedVFSIdentity:
                    if try vfs.getItem(id: fileId) != nil {
                        throw NSFileProviderError(.filenameCollision)
                    }
                    // Auto-heal provably orphaned identity / clean sync_v2 rows in place
                    // inside the commit lease instead of stalling Finder until manual repair.
                    if try syncManager.healSafeCreateKeyDrift(objectId: fileId) {
                        guard let remaining = try syncManager.inspectCreateKeyConflict(objectId: fileId) else {
                            break
                        }
                        conflict = remaining
                    }
                    switch conflict {
                    case .liveLegacyMetadata, .livePendingOperation:
                        throw NSFileProviderError(.filenameCollision)
                    case .liveSyncV2Item(let existingStatus):
                        throw VFSError.databaseError("Create preflight detected cross-store drift (sync_v2=\(existingStatus), missing VFS row) for \(fileId)")
                    case .orphanedVFSIdentity(let stableId):
                        throw VFSError.databaseError("Create preflight detected orphaned VFS identity \(stableId) for \(fileId)")
                    }
                }
            }
            let created = try syncManager.acceptCreatedFile(
                payloadURL: staged, objectId: fileId, parentId: parentId,
                name: itemTemplate.filename, remotePath: remotePath,
                size: size, acceptedModifiedAt: acceptedModifiedAt,
                isExcluded: excluded)
            let accepted = created.metadata
            // In system-first mode the journal-owned, content-addressed payload
            // is sufficient. Excluded files keep their old protected path until
            // the resume-sync and local-only migration are independently proven.
            if fileId == canonicalId, !cacheManager.systemManagedStorage || excluded {
                // Publish the same immutable payload, not the system URL which can
                // change or disappear. Cache failure never rewrites sync ownership.
                do {
                    if let preparedCacheId {
                        try cacheManager.cloneCache(from: preparedCacheId, to: fileId)
                        if let modifiedAt = accepted.localModifiedAt { cacheManager.bindAcceptedGeneration(fileId: fileId, modifiedAt: modifiedAt) }
                    } else {
                        try cacheManager.cacheFile(fileId: fileId, from: URL(fileURLWithPath: accepted.localPath ?? staged.path), policy: .automatic)
                    }
                    var cached = accepted
                    cached.localPath = cacheManager.localPath(for: fileId).path
                    try syncManager.updateMetadataPersistent(cached)
                } catch { logWarning(.sync, "Created file retained in immutable staging: \(error.localizedDescription)") }
            }
            return accepted
          }
        }
        // Both namespace and journal leases are closed here; the accepted create must now become
        // uploadable immediately (its journal was retired inside the lease).
        syncManager.processSyncQueue()
        OperationAuditLog.record(op: .upload, file: itemTemplate.filename, path: parentId, crypto: vfs.isEncrypted ? (remotePath.contains(".c9s") ? "ENCRYPTED(.c9s)" : "ENCRYPTED") : "PLAIN", result: excluded ? .skip : .queued, cache: cacheManager.systemManagedStorage && !excluded ? "STAGED" : "HIT", remote: remotePath, detail: "source=appex size=\(size)", vaultId: self.currentVaultIdentifier)
        return try makeItem(vfsItem: VirtualFileItem(id: accepted.fileId, name: itemTemplate.filename, isDirectory: false, size: size,
            modifiedAt: accepted.localModifiedAt ?? acceptedModifiedAt, parentId: parentId, syncStatus: status,
            localPath: accepted.localPath, remotePath: remotePath), isEncrypted: vfs.isEncrypted)
    }
}
