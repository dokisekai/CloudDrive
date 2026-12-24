import Foundation

/// Result of applying a confirmed encrypted-upload receipt to the VFS.
///
/// `currentItem` is the object that still owns the logical identity. A rename
/// accepted while the upload was in flight therefore wins over the upload's
/// provisional replacement. `sourceKeyReused` tells downstream completion code
/// that the original path key now belongs to a different logical object and
/// must never be used for metadata, queue or WAL-wide cleanup.
public struct UploadReconciliationResult: Sendable {
    public let currentItem: VirtualFileItem
    public let didReconcile: Bool
    public let sourceKeyReused: Bool

    public init(currentItem: VirtualFileItem, didReconcile: Bool, sourceKeyReused: Bool) {
        self.currentItem = currentItem
        self.didReconcile = didReconcile
        self.sourceKeyReused = sourceKeyReused
    }
}

/// Short-lived local namespace admission; never an authorization to bypass a
/// remote version condition. Ownership is scoped to one caller/operation.
public protocol SyncNamespaceAdmission: AnyObject {
    func release()
}

/// The canonical first-create slot is either absent or a pinned, truncated
/// ciphertext. This is deletion evidence, never a successful upload receipt.
public struct AbortedUploadObservation: Codable, Equatable, Sendable {
    public let etag: String?
    public let ciphertextSize: Int64?
    // For an interrupted overwrite, the confirmed original revision may have
    // survived unchanged. This is distinct from authenticating partial bytes.
    public let retainedBaseRevision: Bool?
    public init(etag: String?, ciphertextSize: Int64?, retainedBaseRevision: Bool? = nil) {
        self.etag = etag; self.ciphertextSize = ciphertextSize; self.retainedBaseRevision = retainedBaseRevision
    }
}

/// Vault operations needed by durable replay. The vault module owns implementation.
/// References are weak: a locked or released vault must not be kept alive by sync.
public protocol SyncVaultAccess: AnyObject {
    var vaultId: String? { get }
    var isEncrypted: Bool { get }
    var directMappingRootPath: String? { get }
    /// True when macOS owns the lasting materialized content, separate from upload staging.
    var systemManagedLocalStorage: Bool { get }
    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem
    /// Queue uploads return the confirmed remote item without publishing local VFS/cache/metadata.
    /// The durable completion receipt is the sole owner of that later local commit.
    func uploadFileForSync(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem
    /// Verify an accepted upload against one pinned remote revision without publishing VFS state.
    /// A non-nil replacement is returned only after complete content proof succeeds.
    func verifyUploadForSync(localURL: URL, name: String, parentId: String, acceptedSize: Int64, acceptedModifiedAt: Date) async throws -> VirtualFileItem?
    /// Read-only, revision-pinned proof of decrypted bytes for an acknowledged move.
    func verifyCommittedMovePayload(remotePath: String, expectedETag: String, cleartextSize: Int64, sha256: String) async throws -> Bool
    /// Recompute the exact encrypted destination, not a mutable metadata hint.
    func recoveryUploadTarget(name: String, parentId: String) throws -> String?
    func observeAbortedUploadForDeletion(localURL: URL, name: String, parentId: String, targetPath: String, acceptedSize: Int64, expectedBaseETag: String?) async throws -> AbortedUploadObservation?

    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws
    func deleteRemoteItem(remotePath: String, directoryId: String?, expectedETag: String?) async throws
    /// Exact Cryptomator content directory for a persisted directory ID.
    /// Nil means the implementation cannot prove the physical layout; recursive
    /// deletion must fail closed rather than guessing a d/ path.
    func encryptedDirectoryContentPath(directoryId: String) throws -> String?
    func shortenedDeletionStagePath(contentsPath: String, expectedETag: String?) throws -> String?
    func prepareShortenedDeletionProof(contentsPath: String, expectedETag: String) async throws -> ShortenedDeletionProof
    func deleteShortenedContents(proof: ShortenedDeletionProof) async throws
    func cleanupShortenedDeletion(proof: ShortenedDeletionProof, allowSidecarDelete: Bool) async throws
    func prepareManagedFileMovePlan(operationId: String, oldName: String, oldParentId: String, expectedSourcePath: String, expectedSourceETag: String, newName: String, newParentId: String, retainedCiphertextURL: URL?) async throws -> ManagedFileMovePlan
    func reserveManagedFileMovePlan(_ plan: ManagedFileMovePlan) async throws -> ManagedMovePlanReceipt
    func reserveManagedMoveTargetWrapper(_ receipt: ManagedMovePlanReceipt) async throws
    func publishManagedMoveTargetName(_ receipt: ManagedMovePlanReceipt) async throws -> String?
    func publishManagedMoveTargetContent(_ receipt: ManagedMovePlanReceipt, targetNameETag: String?) async throws -> String
    func verifyManagedMoveTarget(_ receipt: ManagedMovePlanReceipt, targetNameETag: String?, targetContentETag: String) async throws -> Bool
    func deleteManagedMoveSourceContents(_ receipt: ManagedMovePlanReceipt, targetNameETag: String?, targetContentETag: String) async throws
    func cleanupManagedMoveSource(_ receipt: ManagedMovePlanReceipt, allowSidecarDelete: Bool) async throws
    func finishManagedMovePlan(_ receipt: ManagedMovePlanReceipt, targetNameETag: String?, targetContentETag: String) async throws
    func managedMoveCiphertextURL(operationId: String) throws -> URL
    func verifyManagedMoveCiphertextSnapshot(operationId: String, snapshot: ManagedMoveCiphertextSnapshot) throws -> Bool
    func releaseManagedMoveCiphertextSnapshot(operationId: String, snapshot: ManagedMoveCiphertextSnapshot) throws
    /// Hide only the exact accepted local file owner; keep identity and bytes for receipt recovery.
    func hideAcceptedFileDeletion(objectId: String, stableId: String, acceptanceToken: String, canonicalRemotePath: String) throws
    func isHiddenFileDeletion(objectId: String, stableId: String) throws -> Bool
    /// Read the current exact cleartext metadata without hydrating file contents.
    func readFileDeletionConflict(name: String, parentId: String, remotePath: String) async throws -> VirtualFileItem?
    /// Atomically retire the hidden old identity and publish a fresh cloud-only owner.
    func restoreFileDeletionConflict(objectId: String, stableId: String, acceptanceToken: String,
                                     replacement: FileMetadata, replacementStableId: String) throws
    func isManagedFileSlot(remotePath: String) throws -> Bool
    func moveManagedFileOwner(id: String, expectedStableId: String, oldRemotePath: String,
                              newCanonicalId: String, newParentId: String, newName: String, newRemotePath: String) throws
    func hiddenFileSlotOwners(remotePath: String) throws -> [ManagedFileSlotHiddenOwnerProof]
    func moveManagedFileOwner(id: String, expectedStableId: String, oldRemotePath: String,
                              newCanonicalId: String, newParentId: String, newName: String, newRemotePath: String,
                              targetHiddenOwners: [ManagedFileSlotHiddenOwnerProof]) throws
    func deleteFromLocalDatabaseOnly(itemId: String)
    func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws
    /// Download conflict content without changing metadata, returning its actual revision.
    func downloadConflictContent(fileId: String, remotePath: String, to destinationURL: URL) async throws -> String?
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem
    /// Acquire before claiming a queued mutation. Contention must not consume
    /// network retry budget. Non-encrypted compatibility implementations may return nil.
    func acquireQueuedNamespaceAdmission(operation: SyncOperation, sourceStableId: String?) throws -> (any SyncNamespaceAdmission)?
    /// The queue already owns the mkdir lease; this entry avoids a nested flock.
    func createDirectoryForSync(name: String, parentId: String, directoryId: String,
                                namespaceAdmission: (any SyncNamespaceAdmission)?) async throws -> VirtualFileItem
    /// Persist an uploaded item's VFS key swap. Implementations must make the old-row
    /// removal, target-row upsert and stable-identity migration atomic.
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws
    /// Register the accepted local snapshot and return its persistent identity.
    /// New objects must be registered before either sync track is written.
    func registerUploadSourceForSync(_ metadata: FileMetadata) throws -> String?
    /// Atomically validate or create a journal-first create registration. The
    /// implementation must honor the preallocated stable identity and token;
    /// returning any other identity is an ownership violation.
    func registerCreateAcceptanceForSync(_ metadata: FileMetadata,
                                         expectedStableId: String,
                                         acceptanceToken: String) throws -> String
    /// Proves whether an acceptance token has already published a VFS owner.
    /// A journal that never reached this point can be retired safely if no sync
    /// track exists; implementations without token inspection stay fail-closed.
    func hasCreateAcceptanceAnchor(acceptanceId: String, objectId: String,
                                   stableId: String) throws -> Bool
    /// True when a key or current identity is already occupied by an independently
    /// owned VFS object. Relocation must reject such a destination before journaling.
    func hasIndependentItemKey(_ id: String) throws -> Bool
    /// Returns the owning stable_id if `item_identities` still claims `id` with no live VFS row.
    func orphanedItemIdentity(for id: String) throws -> String?
    /// Retire an orphaned `item_identities` claim only if no live file or directory owns `currentId`.
    @discardableResult
    func retireOrphanedItemIdentity(stableId: String, currentId: String) throws -> Bool
    /// Capture the source object's persistent identity before its first upload attempt.
    /// Nil keeps compatibility with vault implementations that never rekey uploads.
    func uploadSourceStableIdentifier(for id: String) throws -> String?
    /// Recover an accepted VFS registration after a later sync-track write failed.
    /// The internal key may already have been renamed; no new identity is allocated.
    func recoverUploadSourceForSync(id: String) throws -> (metadata: FileMetadata, sourceStableId: String)?
    /// Resolve an acceptance-time stable identity to the object's current key.
    func resolveItemIdentifier(_ id: String) throws -> String
    /// Pre-upgrade operations have no identity proof. Implementations must reject
    /// a current key that shadows an older alias instead of guessing its owner.
    func resolveLegacyItemIdentifier(_ id: String) throws -> String
    /// Replay a receipt only against the source identity captured for that upload.
    @discardableResult
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem, expectedSourceStableId: String?) throws -> UploadReconciliationResult
    func resolveRelativePath(name: String, parentId: String) -> String?
}

public extension SyncVaultAccess {
    func shortenedDeletionStagePath(contentsPath: String, expectedETag: String?) throws -> String? { nil }
    func prepareShortenedDeletionProof(contentsPath: String, expectedETag: String) async throws -> ShortenedDeletionProof { throw CocoaError(.featureUnsupported) }
    func deleteShortenedContents(proof: ShortenedDeletionProof) async throws { throw CocoaError(.featureUnsupported) }
    func cleanupShortenedDeletion(proof: ShortenedDeletionProof, allowSidecarDelete: Bool) async throws { throw CocoaError(.featureUnsupported) }
    func prepareManagedFileMovePlan(operationId: String, oldName: String, oldParentId: String, expectedSourcePath: String, expectedSourceETag: String, newName: String, newParentId: String, retainedCiphertextURL: URL?) async throws -> ManagedFileMovePlan { throw CocoaError(.featureUnsupported) }
    func reserveManagedFileMovePlan(_ plan: ManagedFileMovePlan) async throws -> ManagedMovePlanReceipt { throw CocoaError(.featureUnsupported) }
    func reserveManagedMoveTargetWrapper(_ receipt: ManagedMovePlanReceipt) async throws { throw CocoaError(.featureUnsupported) }
    func publishManagedMoveTargetName(_ receipt: ManagedMovePlanReceipt) async throws -> String? { throw CocoaError(.featureUnsupported) }
    func publishManagedMoveTargetContent(_ receipt: ManagedMovePlanReceipt, targetNameETag: String?) async throws -> String { throw CocoaError(.featureUnsupported) }
    func verifyManagedMoveTarget(_ receipt: ManagedMovePlanReceipt, targetNameETag: String?, targetContentETag: String) async throws -> Bool { throw CocoaError(.featureUnsupported) }
    func deleteManagedMoveSourceContents(_ receipt: ManagedMovePlanReceipt, targetNameETag: String?, targetContentETag: String) async throws { throw CocoaError(.featureUnsupported) }
    func cleanupManagedMoveSource(_ receipt: ManagedMovePlanReceipt, allowSidecarDelete: Bool) async throws { throw CocoaError(.featureUnsupported) }
    func finishManagedMovePlan(_ receipt: ManagedMovePlanReceipt, targetNameETag: String?, targetContentETag: String) async throws { throw CocoaError(.featureUnsupported) }
    func managedMoveCiphertextURL(operationId: String) throws -> URL { throw CocoaError(.featureUnsupported) }
    func verifyManagedMoveCiphertextSnapshot(operationId: String, snapshot: ManagedMoveCiphertextSnapshot) throws -> Bool { throw CocoaError(.featureUnsupported) }
    func releaseManagedMoveCiphertextSnapshot(operationId: String, snapshot: ManagedMoveCiphertextSnapshot) throws { throw CocoaError(.featureUnsupported) }
    func hideAcceptedFileDeletion(objectId: String, stableId: String, acceptanceToken: String, canonicalRemotePath: String) throws {
        throw CocoaError(.featureUnsupported)
    }
    func isHiddenFileDeletion(objectId: String, stableId: String) throws -> Bool { false }
    func readFileDeletionConflict(name: String, parentId: String, remotePath: String) async throws -> VirtualFileItem? { nil }
    func restoreFileDeletionConflict(objectId: String, stableId: String, acceptanceToken: String,
                                     replacement: FileMetadata, replacementStableId: String) throws {
        throw CocoaError(.featureUnsupported)
    }
    func isManagedFileSlot(remotePath: String) throws -> Bool { false }
    func moveManagedFileOwner(id: String, expectedStableId: String, oldRemotePath: String,
                              newCanonicalId: String, newParentId: String, newName: String, newRemotePath: String) throws {
        throw CocoaError(.featureUnsupported)
    }

    func hiddenFileSlotOwners(remotePath: String) throws -> [ManagedFileSlotHiddenOwnerProof] {
        guard try !isManagedFileSlot(remotePath: remotePath) else { throw CocoaError(.featureUnsupported) }
        return []
    }
    func moveManagedFileOwner(id: String, expectedStableId: String, oldRemotePath: String,
                              newCanonicalId: String, newParentId: String, newName: String, newRemotePath: String,
                              targetHiddenOwners: [ManagedFileSlotHiddenOwnerProof]) throws {
        guard targetHiddenOwners.isEmpty else { throw CocoaError(.featureUnsupported) }
        try moveManagedFileOwner(id:id,expectedStableId:expectedStableId,oldRemotePath:oldRemotePath,
            newCanonicalId:newCanonicalId,newParentId:newParentId,newName:newName,newRemotePath:newRemotePath)
    }

    func acquireQueuedNamespaceAdmission(operation: SyncOperation, sourceStableId: String?) throws -> (any SyncNamespaceAdmission)? { nil }
    func createDirectoryForSync(name: String, parentId: String, directoryId: String,
                                namespaceAdmission: (any SyncNamespaceAdmission)?) async throws -> VirtualFileItem {
        try await createDirectory(name: name, parentId: parentId, directoryId: directoryId)
    }
    var systemManagedLocalStorage: Bool { false }
    func uploadFileForSync(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        try await uploadFile(localURL: localURL, name: name, parentId: parentId, expectedETag: expectedETag, progress: progress)
    }

    func verifyUploadForSync(localURL: URL, name: String, parentId: String, acceptedSize: Int64, acceptedModifiedAt: Date) async throws -> VirtualFileItem? {
        return nil
    }

    func recoveryUploadTarget(name: String, parentId: String) throws -> String? { nil }
    func observeAbortedUploadForDeletion(localURL: URL, name: String, parentId: String, targetPath: String, acceptedSize: Int64, expectedBaseETag: String?) async throws -> AbortedUploadObservation? { nil }

    func registerUploadSourceForSync(_ metadata: FileMetadata) throws -> String? {
        try uploadSourceStableIdentifier(for: metadata.fileId)
    }

    func registerCreateAcceptanceForSync(_ metadata: FileMetadata,
                                         expectedStableId: String,
                                         acceptanceToken: String) throws -> String {
        guard let registered = try registerUploadSourceForSync(metadata),
              registered == expectedStableId else {
            throw StorageError.notSupported("Preallocated create acceptance identity is unavailable")
        }
        return registered
    }

    func hasCreateAcceptanceAnchor(acceptanceId: String, objectId: String,
                                   stableId: String) throws -> Bool {
        // Compatibility implementations cannot prove token ownership. Treat the
        // acceptance as anchored so recovery never retires it speculatively.
        return true
    }

    func hasIndependentItemKey(_ id: String) throws -> Bool {
        // Non-indexing compatibility implementations have no key map to inspect.
        return false
    }

    func orphanedItemIdentity(for id: String) throws -> String? {
        return nil
    }

    @discardableResult
    func retireOrphanedItemIdentity(stableId: String, currentId: String) throws -> Bool {
        return false
    }

    func uploadSourceStableIdentifier(for id: String) throws -> String? {
        return nil
    }

    func recoverUploadSourceForSync(id: String) throws -> (metadata: FileMetadata, sourceStableId: String)? {
        return nil
    }

    func resolveItemIdentifier(_ id: String) throws -> String {
        throw StorageError.notSupported("Stable item identity resolution is unavailable")
    }

    func resolveLegacyItemIdentifier(_ id: String) throws -> String {
        // Compatibility for non-rekeying test/storage stubs. The production VFS
        // overrides this with alias-shadowing verification.
        return id
    }

    @discardableResult
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem, expectedSourceStableId: String?) throws -> UploadReconciliationResult {
        // A receipt carrying an identity must never be applied by an implementation
        // that cannot verify it. Legacy receipts remain recoverable through the old API.
        guard expectedSourceStableId == nil else {
            throw StorageError.notSupported("Upload source identity verification is unavailable")
        }
        try reconcileOfflineItem(oldId: oldId, item: item)
        return UploadReconciliationResult(currentItem: item, didReconcile: true, sourceKeyReused: false)
    }

    func resolveRelativePath(name: String, parentId: String) -> String? {
        return nil
    }
    func verifyCommittedMovePayload(remotePath: String, expectedETag: String, cleartextSize: Int64, sha256: String) async throws -> Bool { false }
    func downloadConflictContent(fileId: String, remotePath: String, to destinationURL: URL) async throws -> String? {
        try await downloadFile(fileId: fileId, to: destinationURL, progress: nil)
        return nil
    }
    func deleteRemoteItem(remotePath: String, directoryId: String?, expectedETag: String?) async throws {
        throw StorageError.notSupported("Version-aware vault deletion is unavailable")
    }

    func encryptedDirectoryContentPath(directoryId: String) throws -> String? {
        return nil
    }

    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?) async throws -> VirtualFileItem {
        try await uploadFile(localURL: localURL, name: name, parentId: parentId, expectedETag: expectedETag, progress: nil)
    }
    
    func downloadFile(fileId: String, to destinationURL: URL) async throws {
        try await downloadFile(fileId: fileId, to: destinationURL, progress: nil)
    }
}


public extension SyncVaultAccess {
    var directMappingRootPath: String? { nil }
}
