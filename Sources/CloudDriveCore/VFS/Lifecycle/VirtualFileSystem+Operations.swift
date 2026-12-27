import Foundation
import CryptomatorCryptoLib

extension VirtualFileSystem {
    public func hideAcceptedFileDeletion(objectId: String, stableId: String, acceptanceToken: String,
                                        canonicalRemotePath: String) throws {
        guard isEncrypted, let provider = activeProvider as? EncryptedVFSProvider,
              provider.vaultId == currentVaultId else { throw VFSError.vaultLocked }
        if try !database.isHiddenFileDeletion(objectId: objectId, stableId: stableId) {
            guard let row = try database.getFile(id: objectId), let format = cryptomatorFormat,
                  row.remotePath == canonicalRemotePath,
                  try format.getFileRemotePath(name: row.name, parentDirId: format.dirIdData(from: row.parentId)).remotePath == canonicalRemotePath else {
                throw VFSError.databaseError("Deletion overlay target is not the canonical encrypted slot")
            }
        }
        try database.hideAcceptedFileDeletion(objectId: objectId, stableId: stableId,
            acceptanceToken: acceptanceToken, canonicalRemotePath: canonicalRemotePath)
    }

    public func readFileDeletionConflict(name: String, parentId: String, remotePath: String) async throws -> VirtualFileItem? {
        guard isEncrypted, let provider = activeProvider as? EncryptedVFSProvider,
              provider.vaultId == currentVaultId, let format = cryptomatorFormat,
              try format.getFileRemotePath(name: name, parentDirId: format.dirIdData(from: parentId)).remotePath == remotePath else {
            throw VFSError.vaultLocked
        }
        let matches = try await listOnlineDirectory(directoryId: parentId).filter {
            !$0.isDirectory && $0.parentId == parentId && $0.name == name && $0.remotePath == remotePath
        }
        return matches.count == 1 ? matches[0] : nil
    }

    public func restoreFileDeletionConflict(objectId: String, stableId: String, acceptanceToken: String,
                                            replacement: FileMetadata, replacementStableId: String) throws {
        guard isEncrypted, let provider = activeProvider as? EncryptedVFSProvider,
              provider.vaultId == currentVaultId, let format = cryptomatorFormat,
              try format.getFileRemotePath(name: replacement.name, parentDirId: format.dirIdData(from: replacement.parentId)).remotePath == replacement.remotePath else {
            throw VFSError.vaultLocked
        }
        try database.restoreFileDeletionConflict(objectId: objectId, stableId: stableId,
            acceptanceToken: acceptanceToken, replacement: replacement, replacementStableId: replacementStableId)
    }

    public func hiddenFileSlotOwners(remotePath:String) throws -> [ManagedFileSlotHiddenOwnerProof] {
        guard isEncrypted,let provider=activeProvider as? EncryptedVFSProvider,provider.vaultId==currentVaultId else{throw VFSError.vaultLocked}
        return try database.hiddenFileSlotOwners(remotePath:remotePath)
    }

    public func moveManagedFileOwner(id: String, expectedStableId: String, oldRemotePath: String,
                                     newCanonicalId: String, newParentId: String, newName: String,
                                     newRemotePath: String) throws {
        try moveManagedFileOwner(id:id,expectedStableId:expectedStableId,oldRemotePath:oldRemotePath,
            newCanonicalId:newCanonicalId,newParentId:newParentId,newName:newName,newRemotePath:newRemotePath,targetHiddenOwners:[])
    }

    public func moveManagedFileOwner(id: String, expectedStableId: String, oldRemotePath: String,
                                     newCanonicalId: String, newParentId: String, newName: String,
                                     newRemotePath: String,targetHiddenOwners:[ManagedFileSlotHiddenOwnerProof]) throws {
        guard isEncrypted, let format = cryptomatorFormat,
              let provider = activeProvider as? EncryptedVFSProvider, provider.vaultId == currentVaultId else { throw VFSError.vaultLocked }
        let target=try format.getFileRemotePath(name: newName, parentDirId: format.dirIdData(from: newParentId))
        guard target.remotePath == newRemotePath, "file_" + target.encName == newCanonicalId else {
            throw VFSError.databaseError("Managed relocation target is not the canonical encrypted slot")
        }
        var initialCanonicalSourceId: String?
        if try !database.isManagedFileOwner(id) {
            guard let source = try database.getFile(id: id), source.remotePath == oldRemotePath else {
                throw VFSError.databaseError("Managed relocation has no initial canonical source")
            }
            let layout = try format.managedFileMoveLayout(name: source.name, parentId: source.parentId)
            guard layout.canonicalId == id, layout.contentPath == oldRemotePath else {
                throw VFSError.databaseError("Initial managed move source identity is not canonical")
            }
            initialCanonicalSourceId = layout.canonicalId
        }
        try database.moveManagedFileOwner(id: id, expectedStableId: expectedStableId, oldRemotePath: oldRemotePath,
            newCanonicalId: newCanonicalId, newParentId: newParentId, newName: newName,
            newRemotePath: newRemotePath, allowPendingPredecessors: true, initialCanonicalSourceId: initialCanonicalSourceId,
            targetHiddenOwners:targetHiddenOwners)
    }

    public func shortenedDeletionStagePath(contentsPath: String, expectedETag: String?) throws -> String? {
        guard isEncrypted, contentsPath.hasSuffix("/contents.c9r"),
              (contentsPath as NSString).deletingLastPathComponent.hasSuffix(".c9s") else { return nil }
        guard let format = cryptomatorFormat, let provider = activeProvider as? EncryptedVFSProvider,
              provider.vaultId == currentVaultId else { throw VFSError.vaultLocked }
        return try format.shortenedDeletionStagePath(contentsPath: contentsPath, expectedETag: expectedETag)
    }

    private func shortenedDeletionFormat() throws -> CryptomatorFormat {
        guard isEncrypted, let format = cryptomatorFormat,
              let provider = activeProvider as? EncryptedVFSProvider, provider.vaultId == currentVaultId else { throw VFSError.vaultLocked }
        return format
    }

    public func prepareShortenedDeletionProof(contentsPath: String, expectedETag: String) async throws -> ShortenedDeletionProof {
        try await shortenedDeletionFormat().prepareShortenedDeletionProof(contentsPath: contentsPath, expectedETag: expectedETag)
    }
    public func deleteShortenedContents(proof: ShortenedDeletionProof) async throws {
        try await shortenedDeletionFormat().deleteShortenedContents(proof: proof)
    }
    public func cleanupShortenedDeletion(proof: ShortenedDeletionProof, allowSidecarDelete: Bool) async throws {
        try await shortenedDeletionFormat().cleanupShortenedDeletion(proof: proof, allowSidecarDelete: allowSidecarDelete)
    }

    public func prepareManagedFileMovePlan(operationId: String, oldName: String, oldParentId: String, expectedSourcePath: String, expectedSourceETag: String, newName: String, newParentId: String, retainedCiphertextURL: URL?) async throws -> ManagedFileMovePlan {
        let format=try shortenedDeletionFormat()
        if let retained=retainedCiphertextURL {
            let expected=try managedMoveCiphertextURL(operationId:operationId)
            guard retained.isFileURL, retained.standardizedFileURL==expected.standardizedFileURL else { throw VFSError.databaseError("Managed move ciphertext is outside its accepted operation directory") }
            let prepared=try CryptomatorFormat.prepareManagedMoveCiphertextDirectory(root:expected.deletingLastPathComponent().deletingLastPathComponent(),operationId:operationId)
            guard prepared.standardizedFileURL==expected.standardizedFileURL else {throw VFSError.databaseError("Managed move ciphertext directory mismatch")}
        }
        let proof=try await format.captureManagedFileMoveProof(oldName:oldName,oldParentId:oldParentId,expectedSourcePath:expectedSourcePath,
            expectedSourceETag:expectedSourceETag,newName:newName,newParentId:newParentId,retainedCiphertextURL:retainedCiphertextURL)
        return try format.makeManagedFileMovePlan(operationId:operationId,proof:proof)
    }
    public func reserveManagedFileMovePlan(_ plan: ManagedFileMovePlan) async throws -> ManagedMovePlanReceipt {
        try await shortenedDeletionFormat().reserveManagedFileMovePlan(plan)
    }
    public func reserveManagedMoveTargetWrapper(_ receipt: ManagedMovePlanReceipt) async throws {
        try await shortenedDeletionFormat().reserveManagedMoveTargetWrapper(receipt)
    }
    public func publishManagedMoveTargetName(_ receipt: ManagedMovePlanReceipt) async throws -> String? {
        try await shortenedDeletionFormat().publishManagedMoveTargetName(receipt)
    }
    public func publishManagedMoveTargetContent(_ receipt: ManagedMovePlanReceipt, targetNameETag: String?) async throws -> String {
        try await shortenedDeletionFormat().publishManagedMoveTargetContent(receipt,targetNameETag:targetNameETag)
    }
    public func verifyManagedMoveTarget(_ receipt: ManagedMovePlanReceipt, targetNameETag: String?, targetContentETag: String) async throws -> Bool {
        try await shortenedDeletionFormat().verifyManagedMoveTarget(receipt,targetNameETag:targetNameETag,targetContentETag:targetContentETag)
    }
    public func deleteManagedMoveSourceContents(_ receipt: ManagedMovePlanReceipt, targetNameETag: String?, targetContentETag: String) async throws {
        try await shortenedDeletionFormat().deleteManagedMoveSourceContents(receipt,targetNameETag:targetNameETag,targetContentETag:targetContentETag)
    }
    public func cleanupManagedMoveSource(_ receipt: ManagedMovePlanReceipt, allowSidecarDelete: Bool) async throws {
        try await shortenedDeletionFormat().cleanupManagedMoveSource(receipt,allowSidecarDelete:allowSidecarDelete)
    }
    public func finishManagedMovePlan(_ receipt: ManagedMovePlanReceipt, targetNameETag: String?, targetContentETag: String) async throws {
        try await shortenedDeletionFormat().finishManagedMovePlan(receipt,targetNameETag:targetNameETag,targetContentETag:targetContentETag)
    }

    public func managedMoveCiphertextURL(operationId: String) throws -> URL {
        guard UUID(uuidString:operationId) != nil,isEncrypted,
              let provider=activeProvider as? EncryptedVFSProvider,provider.vaultId==currentVaultId else {throw VFSError.vaultLocked}
        return CloudDrivePaths.vaultDirectory(for:provider.vaultId).appendingPathComponent("ManagedMovePayloads",isDirectory:true)
            .appendingPathComponent(operationId,isDirectory:true).appendingPathComponent("ciphertext")
    }
    public func verifyManagedMoveCiphertextSnapshot(operationId: String, snapshot: ManagedMoveCiphertextSnapshot) throws -> Bool {
        guard URL(fileURLWithPath:snapshot.path).standardizedFileURL == (try managedMoveCiphertextURL(operationId:operationId)).standardizedFileURL else {
            throw VFSError.databaseError("Managed move payload ownership mismatch")
        }
        return try shortenedDeletionFormat().verifyManagedMoveCiphertextSnapshot(snapshot)
    }
    public func releaseManagedMoveCiphertextSnapshot(operationId: String, snapshot: ManagedMoveCiphertextSnapshot) throws {
        guard URL(fileURLWithPath:snapshot.path).standardizedFileURL == (try managedMoveCiphertextURL(operationId:operationId)).standardizedFileURL else {
            throw VFSError.databaseError("Managed move payload ownership mismatch")
        }
        try shortenedDeletionFormat().releaseManagedMoveCiphertextSnapshot(snapshot)
    }

    public func isHiddenFileDeletion(objectId: String, stableId: String) throws -> Bool {
        try database.isHiddenFileDeletion(objectId: objectId, stableId: stableId)
    }

    public func isManagedFileSlot(remotePath: String) throws -> Bool {
        isEncrypted ? try database.isManagedFileSlot(remotePath: remotePath) : false
    }

    public func withNamespaceCreateAcceptance<T>(parentId:String,name:String,isDirectory:Bool,protectPendingMoves:Bool=false,
                                                _ body: () throws -> T) throws -> T {
        guard isEncrypted else {
            if protectPendingMoves {try syncManager.requireTransferWritable(parentId,addingChild:true)}
            return try body()
        }
        guard let provider = activeProvider as? EncryptedVFSProvider, provider.vaultId == currentVaultId else { throw VFSError.vaultLocked }
        return try provider.withNamespaceCreateAcceptance(parentId:parentId,name:name,isDirectory:isDirectory,protectPendingMoves:protectPendingMoves,body)
    }

    public func acquireQueuedNamespaceAdmission(operation: SyncOperation, sourceStableId: String?) throws -> (any SyncNamespaceAdmission)? {
        guard isEncrypted else { return nil }
        guard let provider = activeProvider as? EncryptedVFSProvider, provider.vaultId == currentVaultId else { throw VFSError.vaultLocked }
        return try provider.acquireQueuedNamespaceAdmission(operation: operation, sourceStableId: sourceStableId)
    }

    public func createDirectoryForSync(name: String, parentId: String, directoryId: String,
                                       namespaceAdmission: (any SyncNamespaceAdmission)?) async throws -> VirtualFileItem {
        guard let provider = activeProvider as? EncryptedVFSProvider, provider.vaultId == currentVaultId else { throw VFSError.vaultLocked }
        return try await provider.createDirectoryForSync(name: name, parentId: parentId, directoryId: directoryId, namespaceAdmission: namespaceAdmission)
    }

    public func createDirectory(name: String, parentId: String) async throws -> VirtualFileItem {
        guard let provider = activeProvider else {
            throw VFSError.vaultNotFound("No active vault mounted")
        }
        return try await provider.createDirectory(name: name, parentId: parentId)
    }

    public func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem {
        guard let provider = activeProvider as? EncryptedVFSProvider else {
            throw VFSError.fileOperationFailed("Encrypted directory requires an unlocked encrypted vault")
        }
        return try await provider.createDirectory(name: name, parentId: parentId, directoryId: directoryId)
    }

    public func uploadFile(localURL: URL, name: String, parentId: String) async throws -> VirtualFileItem {
        guard let provider = activeProvider else {
            throw VFSError.vaultNotFound("No active vault mounted")
        }
        return try await provider.uploadFile(localURL: localURL, name: name, parentId: parentId)
    }

    public func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?) async throws -> VirtualFileItem {
        try await uploadFile(localURL: localURL, name: name, parentId: parentId, expectedETag: expectedETag, progress: nil)
    }

    public func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        guard let provider = activeProvider else { throw VFSError.vaultNotFound("No active vault mounted") }
        if let encrypted = provider as? EncryptedVFSProvider {
            return try await encrypted.uploadFile(localURL: localURL, name: name, parentId: parentId, expectedETag: expectedETag, progress: progress)
        }
        if let direct = provider as? DirectMappingVFSProvider {
            return try await direct.uploadFile(localURL: localURL, name: name, parentId: parentId, expectedETag: expectedETag, progress: progress)
        }
        throw VFSError.fileOperationFailed("Conditional upload is unavailable")
    }

    public func uploadFileForSync(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        guard let provider = activeProvider else { throw VFSError.vaultNotFound("No active vault mounted") }
        if let encrypted = provider as? EncryptedVFSProvider {
            return try await encrypted.uploadFileForSync(localURL: localURL, name: name, parentId: parentId, expectedETag: expectedETag, progress: progress)
        }
        if let direct = provider as? DirectMappingVFSProvider {
            return try await direct.uploadFile(localURL: localURL, name: name, parentId: parentId, expectedETag: expectedETag, progress: progress)
        }
        throw VFSError.fileOperationFailed("Conditional upload is unavailable")
    }

    /// Build a completion replacement only after the backend proves the accepted bytes.
    /// This path deliberately performs no VFS/cache/metadata materialization.
    public func verifyUploadForSync(localURL: URL, name: String, parentId: String, acceptedSize: Int64, acceptedModifiedAt: Date) async throws -> VirtualFileItem? {
        guard let provider = activeProvider else { throw VFSError.vaultNotFound("No active vault mounted") }
        if let encrypted = provider as? EncryptedVFSProvider {
            return try await encrypted.verifyUploadForSync(localURL: localURL, name: name, parentId: parentId,
                                                           acceptedSize: acceptedSize, acceptedModifiedAt: acceptedModifiedAt)
        }
        guard let direct = provider as? DirectMappingVFSProvider else { return nil }
        let localSize = try localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
        guard acceptedSize >= 0, localSize >= 0, Int64(localSize) == acceptedSize else { return nil }

        func rootChildPath(_ childName: String) -> String {
            direct.storagePath == "/" || direct.storagePath.isEmpty
                ? "/\(childName)"
                : "/" + direct.storagePath.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/" + childName
        }
        let remoteFilePath: String
        // Mirror DirectMappingVFSProvider's accepted upload path exactly, including
        // its persisted parent remotePath and root storagePath handling.
        if let parent = try? database.getDirectory(id: parentId) {
            if parent.remotePath == "/" {
                remoteFilePath = rootChildPath(name)
            } else if parent.remotePath.hasSuffix("/") {
                remoteFilePath = "\(parent.remotePath)\(name)"
            } else {
                remoteFilePath = "\(parent.remotePath)/\(name)"
            }
        } else if parentId == direct.rootId || parentId == "/" {
            remoteFilePath = rootChildPath(name)
        } else if parentId.hasSuffix("/") {
            remoteFilePath = "\(parentId)\(name)"
        } else {
            remoteFilePath = "\(parentId)/\(name)"
        }

        guard let provenETag = try await direct.storageClient.verifyUploadedContent(localURL: localURL, remotePath: remoteFilePath) else {
            return nil
        }
        return VirtualFileItem(
            id: remoteFilePath,
            name: name,
            isDirectory: false,
            size: acceptedSize,
            modifiedAt: acceptedModifiedAt,
            parentId: parentId,
            syncStatus: .synced,
            localPath: nil,
            remotePath: remoteFilePath,
            etag: provenETag
        )
    }

    public func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)? = nil) async throws {
        guard let provider = activeProvider else {
            throw VFSError.vaultNotFound("No active vault mounted")
        }
        try await provider.downloadFile(fileId: fileId, to: destinationURL, progress: progress)
    }

    public func verifyCommittedMovePayload(remotePath: String, expectedETag: String, cleartextSize: Int64, sha256: String) async throws -> Bool {
        guard isEncrypted, let format=cryptomatorFormat else {return false}
        let verified=try await format.verifyCleartextDigest(remotePath:remotePath,expectedETag:expectedETag,cleartextSize:cleartextSize,sha256:sha256)
        guard cryptomatorFormat === format else {return false}
        return verified
    }

    public func downloadConflictContent(fileId: String, remotePath: String, to destinationURL: URL) async throws -> String? {
        try await downloadConflictContent(fileId: fileId, remotePath: remotePath, to: destinationURL, expectedETag: nil, progress: nil)
    }

    // REQ001-C.4.6: 可选 progress 透传使 fetchContents 按需水合可驱动 Finder 字节级进度（默认 nil 零破坏旧调用方）
    public func downloadConflictContent(fileId: String, remotePath: String, to destinationURL: URL, expectedETag: String?, progress: ((Double) -> Void)? = nil) async throws -> String? {
        if isEncrypted {
            guard let format = cryptomatorFormat else { throw VFSError.vaultLocked }
            return try await format.downloadFile(remotePath: remotePath, to: destinationURL, expectedETag: expectedETag, progress: progress)
        }
        guard let storageClient else { throw VFSError.vaultNotFound("No active storage") }
        return try await storageClient.downloadFile(path: remotePath, to: destinationURL, expectedETag: expectedETag) { fraction in
            progress?(fraction)
        }
    }

    public func downloadFile(fileId: String, to destinationURL: URL, expectedETag: String?, progress: ((Double) -> Void)? = nil) async throws -> String? {
        guard let provider = activeProvider else { throw VFSError.vaultNotFound("No active vault mounted") }
        return try await provider.downloadFile(fileId: fileId, to: destinationURL, expectedETag: expectedETag, progress: progress)
    }

    public func readRange(fileId: String, range: ClosedRange<Int64>) async throws -> Data {
        try await readRange(fileId: fileId, range: range, expectedETag: nil)
    }

    public func readRange(fileId: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        guard let provider = activeProvider else { throw VFSError.vaultNotFound("No active vault mounted") }
        return try await provider.readRange(fileId: fileId, range: range, expectedETag: expectedETag)
    }

    /// Shared logical vault deletion entry. Callers supply a logical item
    /// and their presentation-version validator, never a ciphertext path.
    /// The existing VFS/provider, format and durable sync authorities remain
    /// responsible for the actual transaction and its remote receipt.
    @discardableResult
    public func acceptVaultDeletion(_ snapshot: VirtualFileItem, recursive: Bool,
                                    validate: (VirtualFileItem) throws -> Void) async throws -> Bool {
        guard try !isManagedSystemItem(snapshot) else { throw StorageError.permissionDenied }
        return try await acceptVaultDeletionCore(snapshot, recursive: recursive, validate: validate)
    }

    /// Internal transaction entry only. The system trash service must prove a
    /// specific recorded payload/record before using this; ordinary callers
    /// remain protected above. No unverified raw storage deletion is exposed.
    @discardableResult
    func acceptVaultDeletionCore(_ snapshot: VirtualFileItem, recursive: Bool,
                                 validate: (VirtualFileItem) throws -> Void) async throws -> Bool {
        guard let provider = activeProvider, provider.vaultId == currentVaultId,
              snapshot.id != "ROOT", snapshot.id != "/" else { throw VFSError.vaultLocked }
        let reserved = ["masterkey.cryptomator", "masterkey.bkup", "vault.cryptomator", "dirid.c9r", ".clouddriveignore"]
        guard !isEncrypted || !reserved.contains(snapshot.name.lowercased()) else {
            throw StorageError.permissionDenied
        }
        // Only the interactive MOVE admission gate is local. All deletion
        // proof, callbacks, recovery and metadata semantics remain upstream.
        func checkMoveProtection(_ id:String) throws {
            if let encrypted=provider as? EncryptedVFSProvider {
                _=try encrypted.requireInteractiveMutationWritable(id)
            } else {
                try syncManager.requireTransferWritable(id)
            }
        }
        func checked(_ item:VirtualFileItem) throws {
            try checkMoveProtection(item.id)
            try validate(item)
        }
        try Task.checkCancellation()
        try checkMoveProtection(snapshot.id)
        guard let current = try getItem(id: snapshot.id), current.id == snapshot.id,
              current.name == snapshot.name, current.parentId == snapshot.parentId,
              current.remotePath == snapshot.remotePath, current.isDirectory == snapshot.isDirectory else {
            throw StorageError.serverError(statusCode: 412, message: "Deletion logical owner changed")
        }
        try checked(current)
        if current.isDirectory {
            if try await tryAcceptSettledDirectoryDeletion(current, recursive: recursive, validate: checked) { return true }
            if !recursive {
                let online = try await listOnlineDirectory(directoryId: current.id)
                let local = try listDirectory(directoryId: current.id)
                guard online.isEmpty && local.isEmpty else { throw DirectoryDeleteRequiresRecursive() }
            }
        } else if try tryAcceptOverlappingFileDelete(current, validate: checked) { return true }
        // Compatibility for ordinary settled files and non-managed providers.
        // A remote-backed local-only item must not disappear as local-only.
        let metadata = try syncManager.getMetadataPersistent(fileId: current.id)
        if isEncrypted && metadata?.syncStatus == .localOnly &&
            (metadata?.etag != nil || metadata?.remoteETag != nil || current.isDirectory) {
            throw StorageError.indeterminateMutation("Local-only deletion has an unresolved remote counterpart")
        }
        guard activeProvider === provider, provider.vaultId == currentVaultId else { throw VFSError.vaultLocked }
        guard let latest = try getItem(id: current.id), latest.name == current.name,
              latest.parentId == current.parentId, latest.remotePath == current.remotePath else {
            throw StorageError.serverError(statusCode: 412, message: "Deletion logical owner changed")
        }
        try checked(latest)
        if let encrypted = provider as? EncryptedVFSProvider {
            try await encrypted.delete(itemId: latest.id, validate: checked)
        } else {
            try await provider.delete(itemId: latest.id)
        }
        return metadata?.syncStatus != .localOnly
    }

    public func delete(itemId: String) async throws {
        guard let provider = activeProvider else { throw VFSError.vaultNotFound("No active vault mounted") }
        guard isEncrypted else { try await provider.delete(itemId: itemId); return }
        guard let snapshot = try getItem(id: itemId) else { throw VFSError.fileNotFound }
        _ = try await acceptVaultDeletion(snapshot, recursive: true) { current in
            // The public snapshot includes persistent sync metadata; the
            // provider's namespace callback returns the raw directory record.
            // Compare the same projection, including its accepted revision.
            let projected = try applyingPersistentSyncState(current)
            guard projected.modifiedAt == snapshot.modifiedAt, projected.etag == snapshot.etag,
                  projected.size == snapshot.size else {
                throw StorageError.serverError(statusCode: 412, message: "Deletion version changed")
            }
        }
    }

    public func modifyFile(fileId: String, newContent: URL) async throws -> VirtualFileItem {
        guard let provider = activeProvider else {
            throw VFSError.vaultNotFound("No active vault mounted")
        }
        return try await provider.modifyFile(fileId: fileId, newContent: newContent)
    }

    public func moveItem(itemId: String, newParentId: String, newName: String? = nil) async throws -> VirtualFileItem {
        guard let provider = activeProvider else {
            throw VFSError.vaultNotFound("No active vault mounted")
        }
        return try await provider.moveItem(itemId: itemId, newParentId: newParentId, newName: newName)
    }

    public func moveItemValidatingDirectory(itemId:String,newParentId:String,newName:String?,
        validate: @escaping (VirtualFileItem) throws -> Void) async throws -> VirtualFileItem {
        if isEncrypted {
            guard let provider=activeProvider as? EncryptedVFSProvider,
                  provider.vaultId==currentVaultId else { throw VFSError.vaultLocked }
            _=try provider.requireInteractiveMutationWritable(itemId)
            _=try provider.requireInteractiveMutationWritable(newParentId)
            return try await provider.moveItem(itemId:itemId,newParentId:newParentId,newName:newName,validateDirectory:{current in
                // Recheck after acquiring the actual local namespace lease.
                _=try provider.requireInteractiveMutationWritable(current.id)
                try provider.requireInteractiveMoveSlotWritable(parentId:newParentId,name:newName ?? current.name)
                try validate(current)
            })
        }
        try syncManager.requireTransferWritable(itemId)
        try syncManager.requireTransferWritable(newParentId,addingChild:true)
        guard let provider = activeProvider as? DirectMappingVFSProvider,
              provider.vaultId == currentVaultId else { throw VFSError.vaultLocked }
        return try await provider.moveItem(itemId: itemId, newParentId: newParentId, newName: newName, validateDirectory: validate)
    }

    public func copyItem(itemId: String, newParentId: String, newName: String? = nil) async throws -> VirtualFileItem {
        guard let provider = activeProvider else {
            throw VFSError.vaultNotFound("No active vault mounted")
        }
        return try await provider.copyItem(itemId: itemId, newParentId: newParentId, newName: newName)
    }
    public func copyItem(itemId: String, newParentId: String, newName: String?, cachedContentOverride: String, expectedSourceETag: String) async throws -> VirtualFileItem {
        guard let provider = activeProvider else { throw VFSError.vaultNotFound("No active vault mounted") }
        return try await provider.copyItem(itemId: itemId, newParentId: newParentId, newName: newName, cachedContentOverride: cachedContentOverride, expectedSourceETag: expectedSourceETag)
    }

    public func resolveRelativePath(name: String, parentId: String) -> String? {
        guard parentId != "ROOT" && parentId != "/" && !parentId.isEmpty else {
            return name
        }
        var components = [name]
        var currentParent = parentId
        var visited = Set<String>()
        while currentParent != "ROOT" && currentParent != "/" && !currentParent.isEmpty && !visited.contains(currentParent) {
            visited.insert(currentParent)
            // DEF-112: 远端为准自愈——父目录存在性判定失败 nil→break 截断路径，不影响远端语义（§6.2(b) 组7 存在性）
            if let dir = try? database.getDirectory(id: currentParent) {
                components.insert(dir.name, at: 0)
                currentParent = dir.parentId ?? "ROOT"
            } else {
                break
            }
        }
        return components.joined(separator: "/")
    }

    public func observeAbortedUploadForDeletion(localURL: URL, name: String, parentId: String, targetPath: String, acceptedSize: Int64, expectedBaseETag: String?) async throws -> AbortedUploadObservation? {
        guard isEncrypted, let format = cryptomatorFormat else { return nil }
        return try await format.observeAbortedUploadForDeletion(localURL: localURL, name: name,
            parentDirId: format.dirIdData(from: parentId), targetPath: targetPath, acceptedSize: acceptedSize, expectedBaseETag: expectedBaseETag)
    }

    public func recoveryUploadTarget(name: String, parentId: String) throws -> String? {
        guard isEncrypted else { return nil }
        return try resolveFileDestination(name: name, parentId: parentId, rootStoragePath: "").remotePath
    }

    /// 统一解析新文件在目标父目录下的内部 ID 与远端路径（隐藏加密库密文路径计算）。
    public func resolveFileDestination(name: String, parentId: String, rootStoragePath: String) throws -> (fileId: String, remotePath: String) {
        if isEncrypted {
            guard let format = cryptomatorFormat else { throw VFSError.vaultLocked }
            let (path, _, encryptedName, _) = try format.getFileRemotePath(name: name, parentDirId: format.dirIdData(from: parentId))
            return ("file_\(encryptedName)", path)
        }
        let parent: String
        if parentId == "ROOT" || parentId == "/" {
            parent = rootStoragePath
        } else {
            parent = (try database.getDirectory(id: parentId))?.remotePath ?? parentId
        }
        let normalized = parent.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let remotePath = normalized.isEmpty ? "/" + name : "/" + normalized + "/" + name
        return (remotePath, remotePath)
    }

    /// 统一解析离线新建目录的内部 ID 与远端路径（隐藏加密库密文路径计算）。
    public func resolveOfflineDirectoryDestination(name: String, parentId: String) throws -> (directoryId: String, remotePath: String) {
        if isEncrypted {
            guard let format = cryptomatorFormat else { throw VFSError.vaultLocked }
            let remotePath = try format.getDirectoryRemotePath(name: name, parentDirId: format.dirIdData(from: parentId)).0
            return (UUID().uuidString, remotePath)
        }
        let remotePath = parentId == "ROOT" ? "/\(name)" : "\(parentId)/\(name)"
        return (remotePath, remotePath)
    }

    /// 返回单个文件/目录的只读诊断快照（明文路径 vs 远端密文路径、是否长名缩短、缓存与同步状态）。
    /// 仅供管理端内置文件浏览器与诊断面板使用，不包含任何凭据或密钥。
    public func inspectFileDiagnostic(itemId: String) throws -> VaultFileDiagnostic {
        guard let item = try getItem(id: itemId) else {
            throw VFSError.itemNotFound
        }
        let metadata = try? syncManager.getMetadataPersistent(fileId: item.id)
        let relative = resolveRelativePath(name: item.name, parentId: item.parentId) ?? item.name
        let cleartextPath = relative.hasPrefix("/") ? relative : "/\(relative)"
        let remotePath = metadata?.remotePath ?? item.remotePath
        let isShortened = remotePath?.contains(".c9s") ?? false
        let isCached = item.isDirectory ? false : cacheManager.isCached(fileId: item.id)
        let rawStatus = metadata?.syncStatus ?? item.syncStatus
        let status: SyncStatus = (!item.isDirectory && !isCached && rawStatus == .synced) ? .cloudOnly : rawStatus
        let etag = metadata?.etag ?? metadata?.remoteETag ?? item.etag

        let lastError = (try? syncManager.queue.itemsForFilePersistent(fileId: item.id))?.compactMap(\.lastError).first
        return VaultFileDiagnostic(
            fileId: item.id,
            displayName: item.name,
            isDirectory: item.isDirectory,
            isEncryptedVault: isEncrypted,
            cleartextPath: cleartextPath,
            remoteCipherPath: remotePath,
            isShortenedName: isShortened,
            isCachedLocally: isCached,
            size: item.size,
            etag: etag,
            syncStatus: status,
            lastErrorMessage: lastError
        )
    }

}


extension VirtualFileSystem {
    /// An ordinary file with an exact settled revision also needs a
    /// managed slot: a Finder delete may be immediately followed by creating
    /// the same plaintext name while the old cloud ciphertext still exists.
    /// Other unqualified legacy cases retain their established delete route.
    public func tryAcceptOverlappingFileDelete(_ snapshot: VirtualFileItem,
                                               validate: (VirtualFileItem) throws -> Void) throws -> Bool {
        guard isEncrypted, !snapshot.isDirectory, let vaultId, let path = snapshot.remotePath, !path.isEmpty,
              !["masterkey.cryptomator", "masterkey.bkup", "vault.cryptomator", "dirid.c9r"].contains(snapshot.name.lowercased()) else { return false }
        guard let provider = activeProvider as? EncryptedVFSProvider, provider.vaultId == vaultId else { throw VFSError.vaultLocked }
        let (accepted, manager) = try provider.withFileTimelineDeleteAdmission(parentId:snapshot.parentId,name:snapshot.name) { manager in
            let accepted = try manager.withJournalCommit {
                guard self.vaultId == vaultId, self.activeProvider === provider else { throw VFSError.vaultLocked }
                let metadata = try manager.getMetadataPersistent(fileId: snapshot.id)
                let slot = try database.fileSlotSnapshot(remotePath: path)
                guard FileSlotTimelineFeature.isEnabled(forVaultId: currentVaultId, qualifiedEncryptedStorage: isEncrypted && storageClient?.supportsProductionVaultTrash == true) else {
                    if slot != nil { throw StorageError.indeterminateMutation("Local file slot deletion is temporarily unavailable") }
                    return false
                }
                let exactQueue = try manager.queue.itemsForFilePersistent(fileId: snapshot.id).filter { $0.operation.fileId == snapshot.id }
                let settledRevision = path.hasSuffix(".c9r")
                    && (metadata?.syncStatus == .synced || metadata?.syncStatus == .cloudOnly)
                    && ContentRevision.canonicalStrongETag(metadata?.etag ?? snapshot.etag) != nil
                guard slot != nil || !exactQueue.isEmpty || metadata?.syncStatus == .uploading || settledRevision else { return false }
                guard let current = try getItem(id: snapshot.id), !current.isDirectory,
                      current.name == snapshot.name, current.parentId == snapshot.parentId, current.remotePath == path,
                      try !database.isHiddenFileOwner(current.id) else { throw VFSError.fileNotFound }
                try validate(current)
                let stableId = try stableItemIdentifier(for: current.id)
                _ = try manager.acceptQueuedFileDeletion(objectId: current.id, stableId: stableId,
                    parentId: current.parentId, name: current.name, canonicalRemotePath: path,
                    baseETag: metadata?.etag ?? current.etag)
                return true
            }
            return (accepted, manager)
        }
        if accepted { manager.processSyncQueue() }
        return accepted
    }
}

public struct DirectoryDeleteRequiresRecursive: Error, LocalizedError {
    public init() {}
    public var errorDescription: String? { "The directory is not empty; recursive deletion must be explicitly authorized." }
}

extension VirtualFileSystem: DirectoryMoveVaultAccess {
    private func ownsDirectoryMoveToken(_ p: AcceptedDirectoryMoveProjection) throws -> Bool {
        try database.hasExactDirectoryMoveToken(token:p.acceptanceToken,objectId:p.objectId,stableId:p.stableId,
            oldParent:p.oldParentId,oldName:p.oldName,sourcePath:p.sourcePath,newParent:p.newParentId,newName:p.newName,
            targetPath:p.targetPath,priorDeleteToken:p.priorDeleteToken,priorMoveToken:p.priorMoveToken)
    }

    public func validateDirectoryMoveMembers(_ p:AcceptedDirectoryMoveProjection) throws {
        guard p.vaultId==vaultId,isEncrypted,
              try database.directoryMoveMembers(directoryId:p.objectId)==p.descendants.sorted(by:{$0.objectId<$1.objectId}) else {
            throw StorageError.indeterminateMutation("Directory MOVE exact member identity or presentation changed")
        }
    }

    public func projectDirectoryMove(_ p: AcceptedDirectoryMoveProjection) throws {
        guard p.vaultId==vaultId,isEncrypted,
              try canonicalDirectoryEntryPath(name:p.oldName,parentId:p.oldParentId)==p.sourcePath,
              try canonicalDirectoryEntryPath(name:p.newName,parentId:p.newParentId)==p.targetPath,
              try encryptedDirectoryContentPath(directoryId:p.objectId)==p.contentDirectoryPath else {
            throw StorageError.indeterminateMutation("Directory MOVE canonical layout changed")
        }
        try database.connection.withTransaction {
            if try ownsDirectoryMoveToken(p) {return}
            let captured=try database.directoryMoveMembers(directoryId:p.objectId)
            guard captured.count==p.descendants.count,Set(captured.map(\.objectId))==Set(p.descendants.map(\.objectId)),
                  !captured.contains(where:{$0.objectId==p.newParentId}),
                  captured==p.descendants.sorted(by:{$0.objectId<$1.objectId}) else {
                throw StorageError.indeterminateMutation("Directory MOVE exact member identity or presentation changed")
            }
            try database.projectAcceptedDirectoryMove(token:p.acceptanceToken,objectId:p.objectId,stableId:p.stableId,
                oldParent:p.oldParentId,oldName:p.oldName,sourcePath:p.sourcePath,newParent:p.newParentId,newName:p.newName,
                targetPath:p.targetPath,priorDeleteToken:p.priorDeleteToken,priorMoveToken:p.priorMoveToken,
                earlierSlotMoveTokens:p.earlierSlotMoveTokens ?? [],sourceMoveToken:p.sourceMoveToken)
        }
    }

    public func validateDirectoryMoveProjection(_ p: AcceptedDirectoryMoveProjection) throws {
        guard p.vaultId==vaultId,isEncrypted,try ownsDirectoryMoveToken(p),
              let live=try database.getDirectory(id:p.objectId),try database.stableItemIdentifier(for:p.objectId)==p.stableId,
              try encryptedDirectoryContentPath(directoryId:p.objectId)==p.contentDirectoryPath else {
            throw StorageError.indeterminateMutation("Directory MOVE no longer owns its exact local projection")
        }
        if live.remotePath==p.targetPath,live.parentId==p.newParentId,live.name==p.newName {return}
        // A later accepted local MOVE may have changed the visible path.
        // Never move it back on replay; the pre-existing immutable token must
        // still refer to the same stable directory UUID and current projection.
        guard try database.hasExactDirectoryMoveProjection(objectId:p.objectId,stableId:p.stableId,
            parentId:live.parentId ?? "ROOT",name:live.name,path:live.remotePath) else {
            throw StorageError.indeterminateMutation("Directory MOVE has no exact current successor projection")
        }
    }

    public func releaseDirectoryMoveProjection(_ p: AcceptedDirectoryMoveProjection) throws {
        guard p.vaultId==vaultId,isEncrypted,try ownsDirectoryMoveToken(p) else {throw VFSError.vaultLocked}
        try database.releaseAcceptedDirectoryMoveSlots(token:p.acceptanceToken,objectId:p.objectId,stableId:p.stableId,
                                                        sourcePath:p.sourcePath,targetPath:p.targetPath)
    }

    public func acquireDirectoryMoveAdmission(_ p: AcceptedDirectoryMoveProjection) throws -> (any SyncNamespaceAdmission)? {
        try acquireDirectoryMoveAdmission(p,deletePermit:nil)
    }

    public func acquireDirectoryMoveAdmission(_ p:AcceptedDirectoryMoveProjection,deletePermit:DirectoryNamespaceMovePermit?) throws -> (any SyncNamespaceAdmission)? {
        guard isEncrypted,let provider=activeProvider as? EncryptedVFSProvider,provider.vaultId==currentVaultId else {throw VFSError.vaultLocked}
        try validateDirectoryMoveProjection(p)
        if let permit=deletePermit {
            try validateHiddenDirectoryDeletion(snapshot:permit.snapshot,acceptanceToken:permit.acceptanceToken)
        }
        return try provider.acquireDirectoryMoveAdmission(p,deletePermit:deletePermit)
    }

    public func acquireDirectoryDeletionMoveAdmission(operation:SyncOperation,sourceStableId:String,
        permit:DirectoryNamespaceMovePermit) throws -> (any SyncNamespaceAdmission)? {
        guard isEncrypted,let provider=activeProvider as? EncryptedVFSProvider,provider.vaultId==currentVaultId else {throw VFSError.vaultLocked}
        try validateHiddenDirectoryDeletion(snapshot:permit.snapshot,acceptanceToken:permit.acceptanceToken)
        return try provider.acquireDirectoryDeletionMoveAdmission(operation:operation,sourceStableId:sourceStableId,permit:permit)
    }

    public func acquireDirectoryMovePredecessorAdmission(operation:SyncOperation,sourceStableId:String,
        permit:DirectoryMovePredecessorPermit) throws -> (any SyncNamespaceAdmission)? {
        guard isEncrypted,let provider=activeProvider as? EncryptedVFSProvider,provider.vaultId==currentVaultId else {throw VFSError.vaultLocked}
        try validateDirectoryMoveProjection(permit.projection)
        return try provider.acquireDirectoryMovePredecessorAdmission(operation:operation,sourceStableId:sourceStableId,permit:permit)
    }

    public func prepareDirectoryPointerMovePlan(operationId:String,oldName:String,oldParentId:String,directoryId:String,
        sourcePointerETag:String,sourceBackupETag:String,sourceNameETag:String?,newName:String,newParentId:String) async throws -> DirectoryPointerMovePlan {
        try await shortenedDeletionFormat().prepareDirectoryPointerMovePlan(operationId:operationId,oldName:oldName,oldParentId:oldParentId,
            directoryId:directoryId,sourcePointerETag:sourcePointerETag,sourceBackupETag:sourceBackupETag,sourceNameETag:sourceNameETag,
            newName:newName,newParentId:newParentId)
    }
    public func reserveDirectoryMoveMarker(_ plan:DirectoryPointerMovePlan) async throws -> DirectoryPointerMoveMarkerReceipt {
        try await shortenedDeletionFormat().reserveDirectoryMoveMarker(plan)
    }
    public func reserveDirectoryMoveWrapper(_ receipt:DirectoryPointerMoveMarkerReceipt) async throws {
        try await shortenedDeletionFormat().reserveDirectoryMoveWrapper(receipt)
    }
    public func publishDirectoryMoveName(_ receipt:DirectoryPointerMoveMarkerReceipt) async throws -> String? {
        try await shortenedDeletionFormat().publishDirectoryMoveName(receipt)
    }
    public func publishDirectoryMoveTargetPointer(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?) async throws -> String {
        try await shortenedDeletionFormat().publishDirectoryMoveTargetPointer(receipt,targetNameETag:targetNameETag)
    }
    public func verifyDirectoryMoveTarget(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String) async throws -> DirectoryCreationPhysicalReceipt {
        try await shortenedDeletionFormat().verifyDirectoryMoveTarget(receipt,targetNameETag:targetNameETag,targetPointerETag:targetPointerETag)
    }
    public func deleteDirectoryMoveSourcePointer(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String) async throws {
        try await shortenedDeletionFormat().deleteDirectoryMoveSourcePointer(receipt,targetNameETag:targetNameETag,targetPointerETag:targetPointerETag)
    }
    public func verifyDirectoryMoveSourcePointerAbsent(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String) async throws -> Bool {
        try await shortenedDeletionFormat().verifyDirectoryMoveSourcePointerAbsent(receipt,targetNameETag:targetNameETag,targetPointerETag:targetPointerETag)
    }
    public func cleanupDirectoryMoveSourceName(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String,allowDelete:Bool) async throws {
        try await shortenedDeletionFormat().cleanupDirectoryMoveSourceName(receipt,targetNameETag:targetNameETag,targetPointerETag:targetPointerETag,allowDelete:allowDelete)
    }
    public func cleanupDirectoryMoveSourceWrapper(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String,allowDelete:Bool) async throws {
        try await shortenedDeletionFormat().cleanupDirectoryMoveSourceWrapper(receipt,targetNameETag:targetNameETag,targetPointerETag:targetPointerETag,allowDelete:allowDelete)
    }
    public func finishDirectoryMoveMarker(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String) async throws {
        try await shortenedDeletionFormat().finishDirectoryMoveMarker(receipt,targetNameETag:targetNameETag,targetPointerETag:targetPointerETag)
    }

    /// Journal-first encrypted mkdir. One slot may have both an old hidden
    /// owner and an independently visible new UUID when the service supplies
    /// exact deletion authority for the prior owner.
    public func tryAcceptDirectoryTimelineCreate(name: String, parentId: String,
        requestedStableId: String? = nil, protectPendingMoves: Bool = false) throws -> VirtualFileItem? {
        guard FileSlotTimelineFeature.isEnabled(forVaultId: currentVaultId, qualifiedEncryptedStorage: isEncrypted && storageClient?.supportsProductionVaultTrash == true), isEncrypted else { return nil }
        guard let provider = activeProvider as? EncryptedVFSProvider, provider.vaultId == currentVaultId,
              let target = try canonicalDirectoryEntryPath(name: name, parentId: parentId) else { throw VFSError.vaultLocked }
        let result = try provider.withDirectoryTimelineCreateAdmission(parentId: parentId, name: name) { manager in
            try manager.withJournalCommit {
                try Task.checkCancellation()
                if protectPendingMoves {try provider.requireInteractiveMoveSlotWritable(parentId:parentId,name:name)}
                let normalized = name.precomposedStringWithCanonicalMapping.lowercased()
                let visible = try database.listChildren(parentId: parentId).filter {
                    $0.name.precomposedStringWithCanonicalMapping.lowercased() == normalized
                }
                let directoryId: String
                if !visible.isEmpty {
                    guard visible.count==1, let existing=visible.first, existing.isDirectory,
                          existing.name.utf8.elementsEqual(name.utf8),existing.remotePath==target,
                          let requestedStableId, try database.stableItemIdentifier(for:existing.id)==requestedStableId,
                          try manager.getMetadataPersistent(fileId:existing.id)?.syncStatus == .pendingUpload else {
                        throw StorageError.serverError(statusCode:409,message:"Directory destination is already visible")
                    }
                    directoryId=existing.id
                } else { directoryId=UUID().uuidString }
                let creation=try manager.acceptCreatedDirectory(directoryId:directoryId,parentId:parentId,name:name,remotePath:target)
                let metadata=creation.metadata
                let item=VirtualFileItem(id:metadata.fileId,name:metadata.name,isDirectory:true,size:0,
                    modifiedAt:metadata.localModifiedAt ?? Date(),parentId:metadata.parentId,syncStatus:.pendingUpload,remotePath:metadata.remotePath)
                return (item,manager)
            }
        }
        result.1.processSyncQueue()
        return result.0
    }

    public func registerDirectoryCreateAcceptance(metadata: FileMetadata, expectedStableId: String,
        acceptanceToken: String, priorDeleteToken: String?) throws -> String {
        try registerDirectoryCreateAcceptance(metadata:metadata,expectedStableId:expectedStableId,
            acceptanceToken:acceptanceToken,priorDeleteToken:priorDeleteToken,priorMoveToken:nil)
    }

    public func registerDirectoryCreateAcceptance(metadata: FileMetadata, expectedStableId: String,
        acceptanceToken: String, priorDeleteToken: String?, priorMoveToken: String?) throws -> String {
        guard metadata.isDirectory,metadata.syncStatus == .pendingUpload,
              let remote=metadata.remotePath,let date=metadata.localModifiedAt,
              try canonicalDirectoryEntryPath(name:metadata.name,parentId:metadata.parentId)==remote else {
            throw StorageError.indeterminateMutation("Accepted directory create is not its canonical target")
        }
        return try database.insertDirectoryCreateAcceptance(id:metadata.fileId,name:metadata.name,parentId:metadata.parentId,
            remotePath:remote,modifiedAt:date,expectedStableId:expectedStableId,token:acceptanceToken,
            priorDeleteToken:priorDeleteToken,priorMoveToken:priorMoveToken)
    }

    public func canonicalDirectoryEntryPath(name: String, parentId: String) throws -> String? {
        guard isEncrypted else { return nil }
        guard !name.isEmpty,name != ".",name != "..",!name.contains("/"),!name.contains("\u{0}") else { throw StorageError.invalidOperation }
        let format=try shortenedDeletionFormat()
        return try format.getDirectoryRemotePath(name:name,parentDirId:format.dirIdData(from:parentId)).remotePath
    }

    public func captureDirectoryCreationPhysicalReceipt(name: String, parentId: String, directoryId: String) async throws -> DirectoryCreationPhysicalReceipt {
        try await shortenedDeletionFormat().captureDirectoryCreationPhysicalReceipt(name:name,parentDirectoryId:parentId,directoryId:directoryId)
    }

    public func makeDirectoryCreationPlan(name: String, parentId: String, directoryId: String) throws -> DirectoryCreationPlan {
        try shortenedDeletionFormat().makeDirectoryCreationPlan(name:name,parentDirectoryId:parentId,directoryId:directoryId)
    }
    public func reserveDirectoryCreationContent(_ plan: DirectoryCreationPlan) async throws {
        try await shortenedDeletionFormat().reserveDirectoryCreationContent(plan)
    }
    public func publishDirectoryCreationBackup(_ plan: DirectoryCreationPlan) async throws -> String {
        try await shortenedDeletionFormat().publishDirectoryCreationBackup(plan)
    }
    public func recoverDirectoryCreationBackup(_ plan: DirectoryCreationPlan) async throws -> String {
        try await shortenedDeletionFormat().recoverDirectoryCreationBackup(plan)
    }
    public func reserveDirectoryCreationWrapper(_ plan: DirectoryCreationPlan) async throws {
        try await shortenedDeletionFormat().reserveDirectoryCreationWrapper(plan)
    }
    public func publishDirectoryCreationName(_ plan: DirectoryCreationPlan) async throws -> String? {
        try await shortenedDeletionFormat().publishDirectoryCreationName(plan)
    }
    public func publishDirectoryCreationPointer(_ plan: DirectoryCreationPlan, backupETag: String, nameETag: String?) async throws -> String {
        try await shortenedDeletionFormat().publishDirectoryCreationPointer(plan,backupETag:backupETag,nameETag:nameETag)
    }

    public func acquireDirectoryPredecessorAdmission(operation: SyncOperation, sourceStableId: String,
        permit: DirectoryDeletionPredecessorPermit) throws -> (any SyncNamespaceAdmission)? {
        guard isEncrypted,let provider=activeProvider as? EncryptedVFSProvider,provider.vaultId==currentVaultId else {throw VFSError.vaultLocked}
        try validateHiddenDirectoryDeletion(snapshot:permit.snapshot,acceptanceToken:permit.acceptanceToken)
        return try provider.acquireDirectoryPredecessorAdmission(operation:operation,sourceStableId:sourceStableId,permit:permit)
    }

    private func directoryDeleteCompatibility(_ snapshot: AcceptedDirectoryDeleteSnapshot) throws -> (parents: [String: Set<String>], strictOwners: Set<String>) {
        guard storageClient is WebDAVStorageClient else { return ([:], []) }
        return try syncManager.confirmedLegacyDirectoryBackupEvidence(snapshot: snapshot)
    }

    public func prepareDirectoryDeletePhysicalProofs(snapshot: AcceptedDirectoryDeleteSnapshot, operationId: String,
        deferredObjectIDs: Set<String>, directoryCreationReceipts: [String: DirectoryCreationPhysicalReceipt]) async throws -> [AcceptedDirectoryPhysicalDeleteProof] {
        let legacy = try directoryDeleteCompatibility(snapshot)
        return try await shortenedDeletionFormat().prepareSettledDirectoryDeletePhysicalProofs(snapshot:snapshot,operationId:operationId,
            deferredObjectIDs:deferredObjectIDs,directoryCreationReceipts:directoryCreationReceipts,
            allowAuthenticatedLegacyParentBackup: storageClient is WebDAVStorageClient,
            allowLocalOnlyAbsenceProof: storageClient is WebDAVStorageClient,
            confirmedHistoricalLegacyParents: legacy.parents, strictBackupOwners: legacy.strictOwners)
    }

    public func prepareDirectoryDeletePhysicalProofs(snapshot:AcceptedDirectoryDeleteSnapshot,operationId:String,
        deferredObjectIDs:Set<String>,directoryCreationReceipts:[String:DirectoryCreationPhysicalReceipt],
        additionalKnownEntryPaths:[String:Set<String>]) async throws -> [AcceptedDirectoryPhysicalDeleteProof] {
        let legacy = try directoryDeleteCompatibility(snapshot)
        return try await shortenedDeletionFormat().prepareSettledDirectoryDeletePhysicalProofs(snapshot:snapshot,operationId:operationId,
            deferredObjectIDs:deferredObjectIDs,directoryCreationReceipts:directoryCreationReceipts,
            additionalKnownEntryPaths:additionalKnownEntryPaths,
            allowAuthenticatedLegacyParentBackup: storageClient is WebDAVStorageClient,
            allowLocalOnlyAbsenceProof: storageClient is WebDAVStorageClient,
            confirmedHistoricalLegacyParents: legacy.parents, strictBackupOwners: legacy.strictOwners)
    }

    /// Return false only when this feature is inapplicable. A failed
    /// experimental preflight must never fall back to the older path delete.
    public func tryAcceptSettledDirectoryDeletion(_ snapshot: VirtualFileItem, recursive: Bool,
        validate: (VirtualFileItem) throws -> Void) async throws -> Bool {
        guard FileSlotTimelineFeature.isEnabled(forVaultId: currentVaultId, qualifiedEncryptedStorage: isEncrypted && storageClient?.supportsProductionVaultTrash == true), isEncrypted, snapshot.isDirectory else { return false }
        guard let provider = activeProvider as? EncryptedVFSProvider, provider.vaultId == currentVaultId,
              let vaultId, !["ROOT", "/"].contains(snapshot.id) else { throw VFSError.vaultLocked }
        let acceptedManager = try await provider.withSettledDirectoryDeleteAdmission(snapshot) { latest, manager in
            try Task.checkCancellation()
            try validate(latest)
            let identities = try database.subtreeItemIds(directoryId: latest.id)
            // WebDAV's physical proof format already supports 100,000 exact
            // entries. Admit a conservative 16,384-member bound for WebDAV so
            // a 10k import can be safely cancelled by deleting its directory.
            // Keep all other protocol limits and every ownership/revision proof.
            let maximumMembers = provider.storageClient is WebDAVStorageClient ? 16_384 : 4_096
            guard identities.contains(latest.id), identities.count <= maximumMembers else {
                throw StorageError.notSupported("Directory deletion requires a bounded, complete settled snapshot")
            }
            var excludedOwners: [AcceptedDirectoryExcludedOwner] = []
            let entries = try identities.compactMap { id -> AcceptedDirectoryDeleteEntry? in
                if try database.isHiddenFileOwner(id) {
                    let d = try database.getDirectory(id: id)
                    let f = try d == nil ? database.getFile(id: id) : nil
                    let stable = try database.stableItemIdentifier(for: id)
                    guard let path = d?.remotePath ?? f?.remotePath,
                          let name = d?.name ?? f?.name,
                          let parent = d?.parentId ?? f?.parentId,
                          let prior = try manager.directoryExcludedPriorDelete(objectId:id,stableId:stable,
                              parentId:parent,name:name,remotePath:path,isDirectory:d != nil),
                          try !database.excludedDirectoryDeleteOwnerRetired(objectId:id,stableId:stable,
                              parentId:parent,name:name,entryPath:path,token:prior.priorDeleteToken,priorRootId:prior.priorDeleteRootId)
                    else {
                        throw StorageError.indeterminateMutation("Cannot identify an independently hidden directory member")
                    }
                    excludedOwners.append(prior)
                    return nil
                }
                guard let item = try provider.getItem(id: id),
                      let meta = try manager.getMetadataPersistent(fileId: id),
                      meta.name == item.name, meta.parentId == item.parentId, meta.isDirectory == item.isDirectory,
                      let path = item.remotePath, path == meta.remotePath else {
                    throw StorageError.indeterminateMutation("Cannot capture an exact directory member")
                }
                // A local-only edit may have a previously confirmed remote
                // version. Explicit recursive deletion must include that exact
                // remote counterpart rather than silently deleting only the
                // local copy. Preserve the ordinary local-only path if no
                // remote version exists; contradictory tags remain a conflict.
                let isWebDAV = provider.storageClient is WebDAVStorageClient
                // Excluded directories created by the earlier Finder path use
                // their local UUID as a placeholder, not a remote address. They
                // are never treated as a remote-backed directory just because
                // they carry a local ID; the format must prove absence at the
                // independently derived canonical wrapper and content address.
                let canonicalDirectory = item.isDirectory && isWebDAV ? try canonicalDirectoryEntryPath(name: item.name, parentId: item.parentId) : nil
                let remoteBackedLocalOnly = isWebDAV && meta.syncStatus == .localOnly &&
                    (item.isDirectory ? path == canonicalDirectory : (meta.etag != nil || meta.remoteETag != nil))
                if remoteBackedLocalOnly && !item.isDirectory {
                    guard let baseline = ContentRevision.canonicalStrongETag(meta.etag ?? meta.remoteETag), baseline != "\"*\"",
                          meta.etag == nil || meta.remoteETag == nil || ContentRevision.sameStrongETag(meta.etag, meta.remoteETag) else {
                        throw StorageError.indeterminateMutation("Local-only directory member remote revision cannot be proven")
                    }
                }
                let localOnly = meta.syncStatus == .localOnly && !remoteBackedLocalOnly
                let stable = try database.stableItemIdentifier(for: id)
                let predecessor: String?
                if localOnly {
                    guard meta.etag == nil, meta.remoteETag == nil,
                          !item.isDirectory || (isWebDAV && path == item.id) else {
                        throw StorageError.indeterminateMutation("Local-only directory membership has an unresolved remote counterpart")
                    }
                    predecessor = nil
                } else if meta.syncStatus == .synced || meta.syncStatus == .cloudOnly || remoteBackedLocalOnly {
                    guard isWebDAV || meta.etag == nil || meta.remoteETag == nil || ContentRevision.sameStrongETag(meta.etag, meta.remoteETag) else {
                        throw StorageError.indeterminateMutation("Directory member revisions differ")
                    }
                    predecessor = nil
                } else {
                    guard (meta.syncStatus == .pendingMove && DirectoryMoveFeature.isEnabled(forVaultId: currentVaultId, qualifiedEncryptedStorage: isEncrypted && storageClient?.supportsProductionVaultTrash == true))
                          || [.pendingUpload,.uploading,.partialUpload].contains(meta.syncStatus),
                          let exact = try manager.directoryDeletionPredecessor(objectId:id,stableId:stable,entryPath:path,isDirectory:item.isDirectory) else {
                        throw StorageError.serverError(statusCode: 423, message: "Directory member lacks an exact accepted predecessor")
                    }
                    predecessor = exact
                }
                let content = item.isDirectory ? try encryptedDirectoryContentPath(directoryId: id) : nil
                return AcceptedDirectoryDeleteEntry(objectId: id, stableId: stable, parentId: item.parentId, name: item.name,
                    isDirectory: item.isDirectory, entryPath: path, contentDirectoryPath: content,
                    acceptedETag: item.isDirectory ? nil : (meta.etag ?? meta.remoteETag), localOnly: localOnly,
                    predecessorOperationId:predecessor)
            }
            // rmdir is legal once the last visible child has already been
            // accepted for deletion, even if its exact hidden owner must
            // remain until its receipt. Never treat a visible child as empty.
            if !recursive, entries.count != 1 { throw DirectoryDeleteRequiresRecursive() }
            guard let root = entries.first(where: { $0.objectId == latest.id }) else { throw VFSError.itemNotFound }
            // The local tree is exact. The manager additionally verifies the
            // entire physical tree independently before the first journal write.
            let acceptedSnapshot = AcceptedDirectoryDeleteSnapshot(vaultId: vaultId, root: root,
                children: entries.filter { $0.objectId != latest.id }.sorted { $0.objectId < $1.objectId }, snapshotComplete: true,
                excludedOwners: excludedOwners.isEmpty ? nil : excludedOwners.sorted { $0.objectId < $1.objectId })
            _ = try await manager.acceptDirectoryDeletion(snapshot: acceptedSnapshot, recursive: recursive)
            return manager
        }
        acceptedManager.processSyncQueue()
        return true
    }

    public func validateSettledDirectoryDeleteSnapshot(_ snapshot: AcceptedDirectoryDeleteSnapshot) throws {
        guard snapshot.vaultId == vaultId, isEncrypted else { throw VFSError.vaultLocked }
        let members = Set(snapshot.entries.map(\.objectId))
        let actual = Set(try database.subtreeItemIds(directoryId: snapshot.root.objectId))
        var expectedNow = members
        var seen = members
        for prior in snapshot.excludedOwners ?? [] {
            guard seen.insert(prior.objectId).inserted else {
                throw StorageError.indeterminateMutation("Directory snapshot repeats an excluded owner")
            }
            if try !database.excludedDirectoryDeleteOwnerRetired(objectId:prior.objectId,stableId:prior.stableId,
                parentId:prior.parentId,name:prior.name,entryPath:prior.entryPath,token:prior.priorDeleteToken,
                priorRootId:prior.priorDeleteRootId) {
                expectedNow.insert(prior.objectId)
            }
        }
        guard actual == expectedNow else {
            throw StorageError.indeterminateMutation("Directory snapshot membership changed")
        }
        for entry in snapshot.entries {
            guard try database.stableItemIdentifier(for: entry.objectId) == entry.stableId else {
                throw StorageError.indeterminateMutation("Directory member stable identity changed")
            }
            if entry.isDirectory {
                guard let d = try database.getDirectory(id: entry.objectId), d.name == entry.name,
                      (d.parentId ?? "ROOT") == entry.parentId, d.remotePath == entry.entryPath else {
                    throw StorageError.indeterminateMutation("Directory owner changed")
                }
            } else {
                guard let f = try database.getFile(id: entry.objectId), f.name == entry.name,
                      f.parentId == entry.parentId, f.remotePath == entry.entryPath else {
                    throw StorageError.indeterminateMutation("Directory file owner changed")
                }
            }
        }
    }

    public func hideAcceptedDirectoryDeletion(snapshot: AcceptedDirectoryDeleteSnapshot, acceptanceToken: String) throws {
        try database.connection.withTransaction {
            if try database.isHiddenDirectoryDeleteEntry(snapshot.root.objectId) {
                try validateHiddenDirectoryDeletion(snapshot: snapshot, acceptanceToken: acceptanceToken)
                return
            }
            try validateSettledDirectoryDeleteSnapshot(snapshot)
            try database.hideDirectoryDeleteTree(snapshot, token: acceptanceToken)
        }
    }

    public func validateHiddenDirectoryDeletion(snapshot: AcceptedDirectoryDeleteSnapshot, acceptanceToken: String) throws {
        guard snapshot.vaultId == vaultId, isEncrypted else { throw VFSError.vaultLocked }
        if try database.validateHiddenDirectoryDeleteTree(snapshot, token: acceptanceToken) {
            guard try database.getDirectory(id: snapshot.root.objectId) == nil else {
                throw StorageError.indeterminateMutation("Retired directory owner unexpectedly reappeared")
            }
        } else {
            try validateSettledDirectoryDeleteSnapshot(snapshot)
        }
    }

    public func retireAcceptedDirectoryDeletion(snapshot: AcceptedDirectoryDeleteSnapshot, acceptanceToken: String) throws {
        guard snapshot.vaultId == vaultId, isEncrypted else { throw VFSError.vaultLocked }
        try database.connection.withTransaction {
            if try database.getDirectory(id: snapshot.root.objectId) != nil {
                try validateSettledDirectoryDeleteSnapshot(snapshot)
            }
            try database.retireHiddenDirectoryDeleteTree(snapshot, token: acceptanceToken)
        }
    }

    public func releaseRestoredDirectoryDeletion(snapshot: AcceptedDirectoryDeleteSnapshot, acceptanceToken: String) throws {
        guard snapshot.vaultId == vaultId, isEncrypted, activeProvider?.vaultId == vaultId else { throw VFSError.vaultLocked }
        try database.releaseRestoredDirectoryDeleteTree(snapshot, token: acceptanceToken)
    }

    public func prepareAcceptedDirectoryPhysicalDeleteProof(entry: AcceptedDirectoryDeleteEntry,
        operationId: String) async throws -> AcceptedDirectoryPhysicalDeleteProof {
        throw StorageError.notSupported("Directory deletion requires a complete physical proof")
    }

    public func prepareSettledDirectoryDeletePhysicalProofs(snapshot: AcceptedDirectoryDeleteSnapshot,
        operationId: String) async throws -> [AcceptedDirectoryPhysicalDeleteProof] {
        let format = try shortenedDeletionFormat()
        let legacy = try directoryDeleteCompatibility(snapshot)
        return try await format.prepareSettledDirectoryDeletePhysicalProofs(snapshot: snapshot, operationId: operationId,
            allowAuthenticatedLegacyParentBackup: storageClient is WebDAVStorageClient,
            allowLocalOnlyAbsenceProof: storageClient is WebDAVStorageClient,
            confirmedHistoricalLegacyParents: legacy.parents, strictBackupOwners: legacy.strictOwners)
    }
}

extension VirtualFileSystem: SingleWriterDirectoryTraversalVaultAccess {
    public func prepareSingleWriterDeleteFrame(node: SingleWriterDeleteNode,
        allowedLegacyParents: Set<String>, requireBackup: Bool) async throws -> SingleWriterDeleteFrame {
        guard isEncrypted, activeProvider?.vaultId == currentVaultId, let format = cryptomatorFormat else { throw VFSError.vaultLocked }
        return try await format.prepareSingleWriterDeleteFrame(node: node,
            allowedLegacyParents: allowedLegacyParents, requireBackup: requireBackup)
    }
}
