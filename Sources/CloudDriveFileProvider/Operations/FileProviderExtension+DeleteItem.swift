import Foundation
import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore
import CloudDriveSupport

extension FileProviderExtension {
    /// Old Finder tasks can pin a pre-upgrade timestamp-only directory version
    /// across an extension restart. For the single-writer vault, an exact live
    /// stable identity is authoritative for deletion, not a directory mtime.
    /// The encrypted traversal still authenticates that UUID before deleting;
    /// retired IDs never resolve to a newly created same-name directory.
    private func validateProviderDeletionBase(_ version: NSFileProviderItemVersion,
        item: VirtualFileItem, identifier: NSFileProviderItemIdentifier) throws {
        guard try vfs.resolveItemIdentifier(identifier.rawValue) == item.id else {
            throw NSFileProviderError(.deletionRejected)
        }
        if usesConfirmedDeletionCallbacks, vaultInfo?.storageType == .webdav, item.isDirectory,
           ContentRevision.isLegacyUnverifiedDirectoryToken(version.contentVersion),
           let metadata = try syncManager.getMetadataPersistent(fileId: item.id),
           metadata.syncStatus == .synced || metadata.syncStatus == .cloudOnly {
            logInfo(.fileOps, "Single-writer directory deletion accepted: exact stable identity with legacy timestamp base")
            return
        }
        try validateBaseVersion(version, item: item)
    }

    /// A feature-enabled encrypted directory must use an exact settled
    /// identity or throw; absence of proof is not a legacy-delete fallback.
    private func acceptVersionedProviderDeletion(_ item: VirtualFileItem,
        identifier: NSFileProviderItemIdentifier, version: NSFileProviderItemVersion, recursive: Bool) async throws -> Bool {
        let validate: (VirtualFileItem) throws -> Void = { current in
            try self.validateProviderDeletionBase(version, item: current, identifier: identifier)
        }
        do { return try await vfs.acceptVaultDeletion(item, recursive: recursive, validate: validate) }
        catch is DirectoryDeleteRequiresRecursive { throw NSFileProviderError(.directoryNotEmpty) }
    }

    var usesConfirmedDeletionCallbacks: Bool {
        productionQualifiedEncryptedAdmission &&
            FileSlotTimelineFeature.isEnabled(forVaultId: currentVaultIdentifier, qualifiedEncryptedStorage: productionQualifiedEncryptedAdmission)
    }

    /// Wait for the specific durable operation, without holding namespace or
    /// queue locks. Cancelling/expiring this request never cancels its accepted
    /// backend work. A later request rejoins by stable identity, not path.
    func awaitProviderDeletion(_ receipt: SyncManager.ProviderDeletionReceipt,
                               identifier: NSFileProviderItemIdentifier) async throws {
        let manager = syncManager
        let deadline = ContinuousClock.now.advanced(by: .seconds(25))
        var current = receipt
        func reportedError(_ code: NSFileProviderError.Code, durableCode: String) -> NSFileProviderError {
            do { try manager.recordProviderDeletionError(stableId: identifier.rawValue, operationId: receipt.operationId, code: durableCode) }
            catch { logWarning(.sync, "Unable to record Finder deletion recovery notification: \(error.localizedDescription)") }
            logInfo(.fileOps, "Finder deletion request error: operation=\(receipt.operationId) code=\(durableCode)")
            return NSFileProviderError(code)
        }
        manager.processSyncQueue()
        while true {
            try Task.checkCancellation()
            guard manager.vaultId == currentVaultIdentifier, vfs.vaultId == manager.vaultId else {
                throw NSFileProviderError(.notAuthenticated)
            }
            if current.confirmed { return }
            switch current.state {
            case "paused":
                throw reportedError(.cannotSynchronize, durableCode: "cannotSynchronize")
            case "failed", "blocked", "cancelled":
                if current.errorCode == "auth" { throw reportedError(.notAuthenticated, durableCode: "notAuthenticated") }
                if current.errorCode == "conflict" || current.errorCode == "delete-conflict-restored" {
                    throw NSFileProviderError(.deletionRejected)
                }
                throw reportedError(.cannotSynchronize, durableCode: "cannotSynchronize")
            default: break
            }
            guard ContinuousClock.now < deadline else { throw reportedError(.serverUnreachable, durableCode: "serverUnreachable") }
            try await Task.sleep(nanoseconds: 200_000_000)
            guard let updated = try manager.providerDeletionReceipt(stableId: identifier.rawValue,
                                                                    operationId: receipt.operationId) else {
                throw NSFileProviderError(.cannotSynchronize)
            }
            current = updated
        }
    }

    func resumeProviderDeletion(identifier: NSFileProviderItemIdentifier,
                                version: NSFileProviderItemVersion) async throws -> SyncManager.ProviderDeletionReceipt? {
        guard vfs.isEncrypted, vfs.vaultId == currentVaultIdentifier, syncManager.vaultId == currentVaultIdentifier else { return nil }
        guard identifier != .rootContainer, identifier != .workingSet, identifier != .trashContainer,
              !version.contentVersion.isEmpty,
              version.contentVersion != NSFileProviderItemVersion.beforeFirstSyncComponent else {
            throw NSFileProviderError(.deletionRejected)
        }
        guard let receipt = try syncManager.providerDeletionReceipt(stableId: identifier.rawValue) else { return nil }
        try await awaitProviderDeletion(receipt, identifier: identifier)
        return receipt
    }

    private func confirmProviderDeletionIfQueued(_ queued: Bool, identifier: NSFileProviderItemIdentifier) async throws {
        guard usesConfirmedDeletionCallbacks, queued else { return }
        guard let receipt = try syncManager.providerDeletionReceipt(stableId: identifier.rawValue) else {
            throw NSFileProviderError(.cannotSynchronize)
        }
        try await awaitProviderDeletion(receipt, identifier: identifier)
    }

    func rememberNativeTrashDeletion(_ identifier: NSFileProviderItemIdentifier) {
        do { try stateStore.rememberPermanentTrashDeletion(identifier.rawValue) }
        catch { logWarning(.fileOps, "Could not persist transient Trash deletion notification; full enumeration remains empty") }
    }

    /// Finder's native Move to Trash hands us a parent change. A transparent
    /// system alert explains that this provider permanently deletes instead of
    /// storing recoverable trash. Return the system's transient trashed item
    /// only as an acknowledgement, then enumerate its deletion from Trash.
    func acceptNativeTrash(item: VirtualFileItem, identifier: NSFileProviderItemIdentifier,
                           version: NSFileProviderItemVersion) async throws -> FileProviderItem {
        guard identifier != .rootContainer, identifier != .workingSet, identifier != .trashContainer,
              item.id != "ROOT", item.id != "/",
              !["masterkey.cryptomator", "masterkey.bkup", "vault.cryptomator", "dirid.c9r"].contains(item.name.lowercased()),
              !version.contentVersion.isEmpty,
              version.contentVersion != NSFileProviderItemVersion.beforeFirstSyncComponent else {
            throw NSFileProviderError(.deletionRejected)
        }
        do { try validateProviderDeletionBase(version, item: item, identifier: identifier) }
        catch { throw NSFileProviderError(.deletionRejected) }
        let original = try makeItem(vfsItem: item, isEncrypted: vfs.isEncrypted)
        let acknowledgment = makeItem(identifier: identifier, parentIdentifier: .trashContainer,
            filename: item.name, contentType: original.contentType, capabilities: [.allowsDeleting],
            documentSize: item.size, contentModificationDate: item.modifiedAt,
            isEncrypted: vfs.isEncrypted, resolvedFileId: item.id)
        try Task.checkCancellation()
        let queued = try await acceptVersionedProviderDeletion(item, identifier: identifier, version: version, recursive: true)
        // The system sees a pending request until remote deletion is confirmed.
        // The local durable tombstone already hides the item during this wait.
        try await confirmProviderDeletionIfQueued(queued, identifier: identifier)
        rememberNativeTrashDeletion(identifier)
        OperationAuditLog.record(op: .delete, file: item.name, path: item.parentId,
            crypto: vfs.isEncrypted ? "ENCRYPTED" : "PLAIN",
            result: queued ? .queued : .ok,
            remote: item.remotePath, detail: "source=appex action=nativeTrashPermanent",
            vaultId: currentVaultIdentifier)
        return acknowledgment
    }

    // Finder may optimistically remove the local directory even if our
    // mutation admission fails. Invalidate the affected presentation anchor
    // so authoritative state (including any already committed intent) is
    // re-enumerated; never fabricate success or restore an old path blindly.
    func refreshAfterRejectedDeletion(parentId: String?) {
        guard vaultInfo?.isEncrypted == true, vaultInfo?.storageType == .webdav || recoverableTrashConfigured else { return }
        let parents = parentId.map { Self.postCommitEnumeratorContainers(parentId: $0) { try fileProviderParentIdentifier(for: $0) } } ?? [.rootContainer]
        let containers = Set(parents + [.workingSet])
        for container in containers {
            do { try stateStore.requestPolicyRefresh(container: container.rawValue) }
            catch { logWarning(.fileOps, "Rejected deletion presentation refresh deferred: \(error.localizedDescription)") }
            signalEnumeratorDebounced(for: container)
        }
    }

    func signalNativeTrashCompletion(parentId: String) {
        signalEnumeratorAfterCommittedChange(parentId: parentId)
        signalEnumeratorDebounced(for: .workingSet)
        signalEnumeratorDebounced(for: .trashContainer)
    }

    func deleteItem(identifier: NSFileProviderItemIdentifier,
                    baseVersion version: NSFileProviderItemVersion,
                    options: NSFileProviderDeleteItemOptions = [],
                    request: NSFileProviderRequest,
                    completionHandler: @escaping (Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        // Only the native delete capability is advertised; native exclusion
        // and recoverable Trash are not. Finder owns removing the accepted
        // item from its filesystem representation.
        let task = Task { [weak self] in
            guard let self else { completionHandler(NSFileProviderError(.providerNotFound)); return }
            var rejectedParent: String?
            do {
                try Task.checkCancellation()
                guard identifier != .rootContainer, identifier != .workingSet, identifier != .trashContainer else {
                    throw NSFileProviderError(.deletionRejected)
                }
                try await self.ensureVaultUnlocked()
                if try await self.purgeRecoverableTrash(identifier: identifier, version: version) {
                    progress.completedUnitCount = 1
                    completionHandler(nil)
                    return
                }
                // A retry may arrive after local identity retirement. Rejoin
                // the durable operation before interpreting noSuchItem as success.
                if let receipt = try await self.resumeProviderDeletion(identifier: identifier, version: version) {
                    self.signalEnumeratorAfterCommittedChange(parentId: receipt.parentId)
                    self.signalEnumeratorDebounced(for: .workingSet)
                    progress.completedUnitCount = 1
                    completionHandler(nil)
                    return
                }
                let item: VirtualFileItem
                do {
                    item = try self.findItem(identifier: identifier.rawValue)
                } catch let error as NSFileProviderError where error.code == .noSuchItem {
                    // Apple's delete contract: an already-absent stable item
                    // is a success, not a stale icon requiring repeated delete.
                    progress.completedUnitCount = 1
                    completionHandler(nil)
                    return
                }
                rejectedParent = item.parentId
                if self.usesRecoverableTrash, let projection = try self.vfs.systemTrashPresentation(for: item) {
                    guard !projection.isTopLevel, projection.intent.phase == .trashed,
                          !version.contentVersion.isEmpty,
                          version.contentVersion != NSFileProviderItemVersion.beforeFirstSyncComponent else {
                        throw NSFileProviderError(.deletionRejected)
                    }
                    try self.validateBaseVersion(version, item: item, allowLegacyDirectoryRelocation: item.isDirectory)
                    try await self.vfs.purgeSystemTrashDescendant(item, stableID: identifier.rawValue,
                        recursive: options.contains(.recursive)) { current in
                            try self.validateBaseVersion(version, item: current, allowLegacyDirectoryRelocation: current.isDirectory)
                        }
                    self.signalNativeTrashCompletion(parentId: item.parentId)
                    progress.completedUnitCount = 1
                    completionHandler(nil)
                    return
                }
                guard item.id != "ROOT", item.id != "/",
                      !["masterkey.cryptomator", "masterkey.bkup", "vault.cryptomator", "dirid.c9r"].contains(item.name.lowercased()) else {
                    throw NSFileProviderError(.deletionRejected)
                }
                guard !version.contentVersion.isEmpty,
                      version.contentVersion != NSFileProviderItemVersion.beforeFirstSyncComponent else {
                    throw NSFileProviderError(.deletionRejected)
                }
                do { try self.validateProviderDeletionBase(version, item: item, identifier: identifier) }
                catch { throw NSFileProviderError(.deletionRejected) }
                try Task.checkCancellation()
                let queued = try await self.acceptVersionedProviderDeletion(item, identifier: identifier, version: version,
                    recursive: options.contains(.recursive))
                try await self.confirmProviderDeletionIfQueued(queued, identifier: identifier)
                OperationAuditLog.record(op: .delete, file: item.name, path: item.parentId,
                    crypto: self.vfs.isEncrypted ? "ENCRYPTED" : "PLAIN",
                    result: queued ? .queued : .ok,
                    remote: item.remotePath, detail: "source=appex action=nativeDelete",
                    vaultId: self.currentVaultIdentifier)
                self.signalEnumeratorAfterCommittedChange(parentId: item.parentId)
                self.signalEnumeratorDebounced(for: .workingSet)
                progress.completedUnitCount = 1
                completionHandler(nil)
            } catch {
                let mapped: Error = error is CancellationError ? CocoaError(.userCancelled) : mapToFileProviderError(error)
                completionHandler(mapped)
                self.refreshAfterRejectedDeletion(parentId: rejectedParent)
            }
        }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }
}
