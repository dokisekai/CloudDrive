import Foundation
import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore

extension FileProviderExtension {
    func handleCreateDirectory(itemTemplate: NSFileProviderItem, actualParentId: String, progress: Progress, completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) async throws {
        logInfo(.fileOps, "📁 FileProvider: Creating directory")
        logInfo(.fileOps, "   Calling: vfs.createDirectory(name: \(itemTemplate.filename), parentId: \(actualParentId))")
        
        let checkPath = (try? exactIgnorePath(name: itemTemplate.filename, parentId: actualParentId)) ?? itemTemplate.filename
        let vaultId = self.currentVaultIdentifier
        let isExcluded = itemTemplate.filename.hasSuffix(".nosync")
            || IgnoreRuleEngine.shared.shouldIgnore(path: checkPath, name: itemTemplate.filename, isDirectory: true, vaultId: vaultId)
            || IgnoreRuleEngine.shared.isUserExcluded(vaultId: vaultId, path: itemTemplate.filename)
            || IgnoreRuleEngine.shared.isUserExcluded(vaultId: vaultId, path: checkPath)

        if isExcluded {
            let item = try self.vfs.withNamespaceCreateAcceptance(parentId: actualParentId, name: itemTemplate.filename, isDirectory: true, protectPendingMoves: true) {
            try self.syncManager.requireTransferWritable(actualParentId, addingChild: true)
            if vfs.isEncrypted, try vfs.database.listChildren(parentId: actualParentId).contains(where: {
                $0.name.localizedCaseInsensitiveCompare(itemTemplate.filename) == .orderedSame
            }) {
                throw NSFileProviderError(.filenameCollision)
            }
            logInfo(.fileOps, "📁 FileProvider: Creating directory locally as .localOnly (excluded from sync): \(itemTemplate.filename)")
            let dirId: String
            let remotePath: String
            if self.vfs.isEncrypted {
                dirId = UUID().uuidString
                remotePath = dirId
            } else {
                remotePath = actualParentId == "ROOT" ? "/\(itemTemplate.filename)" : "\(actualParentId)/\(itemTemplate.filename)"
                dirId = remotePath
            }
            
            self.vfs.recordOfflineDirectory(id: dirId, name: itemTemplate.filename, parentId: actualParentId, remotePath: remotePath)
            self.syncManager.updateMetadata(FileMetadata(
                fileId: dirId,
                name: itemTemplate.filename,
                parentId: actualParentId,
                isDirectory: true,
                syncStatus: .localOnly,
                remotePath: remotePath,
                localModifiedAt: Date(),
                remoteModifiedAt: Date()
            ))
            
            let vfsItem = VirtualFileItem(
                id: dirId,
                name: itemTemplate.filename,
                isDirectory: true,
                size: 0,
                modifiedAt: Date(),
                parentId: actualParentId,
                syncStatus: .localOnly,
                remotePath: remotePath
            )
            return try self.makeItem(vfsItem: vfsItem, isEncrypted: self.vfs.isEncrypted)
            }
            progress.completedUnitCount = 100
            self.signalEnumeratorAfterCommittedChange(parentId: actualParentId)
            self.signalEnumeratorDebounced(for: .workingSet)
            completionHandler(item, [], false, nil)
            logSuccess(.fileOps, "✅ Excluded directory created locally: \(itemTemplate.filename)")
            return
        }
        
        if vfs.isEncrypted {
            let item = try acceptEncryptedFinderDirectory(itemTemplate, parentId: actualParentId)
            signalEnumeratorAfterCommittedChange(parentId: actualParentId)
            signalEnumeratorDebounced(for: .workingSet)
            progress.completedUnitCount = 100
            completionHandler(item, [], false, nil)
            syncManager.processSyncQueue()
            return
        }

        let operationId = operationManager.addOperation(
            type: .create,
            fileName: itemTemplate.filename,
            filePath: actualParentId
        )
        
        do {
            let vfsItem = try await self.vfs.createDirectory(
                name: itemTemplate.filename,
                parentId: actualParentId
            )
            
            operationManager.updateOperation(id: operationId, status: .completed)
            
            logSuccess(.fileOps, "✅ FileProvider: VFS directory creation succeeded")
            logInfo(.fileOps, "   Returned VFS item ID: \(vfsItem.id)")
            logInfo(.fileOps, "   Returned VFS item name: \(vfsItem.name)")
            
            progress.completedUnitCount = 100
            
            let item = try self.makeItem(vfsItem: vfsItem, isEncrypted: self.vfs.isEncrypted)
            
            self.syncManager.updateMetadata(FileMetadata(
                fileId: vfsItem.id,
                name: vfsItem.name,
                parentId: vfsItem.parentId,
                isDirectory: true,
                syncStatus: .synced,
                remotePath: vfsItem.remotePath ?? "",
                localModifiedAt: Date(),
                remoteModifiedAt: Date()
            ))
            
            // Notify host app that file has changed
            if let vaultId = self.vaultInfo?.id {
                logInfo(.sync, "📤 Sending directory created notification - Vault: \(vaultId), Dir: \(vfsItem.id)")
                self.sync.notifyFileChanged(vaultId: vaultId, fileId: vfsItem.id, parentId: vfsItem.parentId)
                logSuccess(.sync, "✅ Directory creation notification sent")
            } else {
                logWarning(.sync, "⚠️ No vault info, unable to send notification")
            }
            
            logSuccess(.fileOps, "✅ Directory created: \(itemTemplate.filename)")
            OperationAuditLog.record(
                op: .mkdir,
                file: itemTemplate.filename,
                path: actualParentId,
                crypto: self.vfs.isEncrypted ? "ENCRYPTED" : "PLAIN",
                result: .ok,
                remote: vfsItem.remotePath,
                detail: "source=appex",
                vaultId: self.currentVaultIdentifier
            )
            self.signalEnumeratorAfterCommittedChange(parentId: actualParentId)
            self.signalEnumeratorDebounced(for: .workingSet)
            completionHandler(item, [], false, nil)
        } catch {
            try Task.checkCancellation()
            guard self.isOfflineFailure(error) else { throw error }
            logError(.fileOps, "⚠️ Directory creation failed remotely, queuing for offline creation: \(error.localizedDescription)")
            let (dirId, remotePath) = try self.vfs.resolveOfflineDirectoryDestination(
                name: itemTemplate.filename,
                parentId: actualParentId
            )
            
            self.vfs.recordOfflineDirectory(id: dirId, name: itemTemplate.filename, parentId: actualParentId, remotePath: remotePath)
            
            try self.syncManager.enqueuePersistent(.createDirectory(directoryId: dirId, name: itemTemplate.filename, parentId: actualParentId, remotePath: remotePath))

            self.syncManager.updateMetadata(FileMetadata(
                fileId: dirId,
                name: itemTemplate.filename,
                parentId: actualParentId,
                isDirectory: true,
                syncStatus: .pendingUpload,
                remotePath: remotePath,
                localModifiedAt: Date(),
                remoteModifiedAt: Date()
            ))
            
            let tempItem = self.makeItem(
                identifier: try self.fileProviderIdentifier(for: dirId),
                parentIdentifier: itemTemplate.parentItemIdentifier,
                filename: itemTemplate.filename,
                contentType: .folder,
                capabilities: [.allowsReading, .allowsWriting, .allowsRenaming, .allowsDeleting, .allowsReparenting, .allowsAddingSubItems, .allowsContentEnumerating],
                documentSize: nil,
                contentModificationDate: Date(),
                creationDate: Date(),
                isEncrypted: self.vfs.isEncrypted,
                resolvedFileId: dirId
            )
            
            self.signalEnumeratorAfterCommittedChange(parentId: actualParentId)
            self.signalEnumeratorDebounced(for: .workingSet)
            progress.completedUnitCount = 100
            completionHandler(tempItem, [], false, nil)
        }
        
    }

    /// Reserve the directory identity before the first remote mutation. Replay
    /// uses this exact UUID; an ambiguous MKDIR reply must not create a new one.
    private func acceptEncryptedFinderDirectory(_ template: NSFileProviderItem, parentId: String) throws -> FileProviderItem {
        let name = template.filename
        let vaultId = currentVaultIdentifier
        do {
            if let accepted = try vfs.tryAcceptDirectoryTimelineCreate(name: name, parentId: parentId,
                requestedStableId: template.itemIdentifier.rawValue, protectPendingMoves: true) {
                return try makeItem(vfsItem: accepted, isEncrypted: true)
            }
        } catch let error as StorageError where error.statusCode == 409 {
            throw NSFileProviderError(.filenameCollision)
        }
        return try vfs.withNamespaceCreateAcceptance(parentId: parentId, name: name, isDirectory: true, protectPendingMoves: true) {
          try syncManager.withJournalCommit {
            try syncManager.requireTransferWritable(parentId, addingChild: true)
            try Task.checkCancellation()
            let matches = try syncManager.getAllMetadataPersistent().filter {
                $0.parentId == parentId && $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
            }
            if !matches.isEmpty {
                // An existing name is not proof of a retry. Accept only the same
                // stable Finder identity with its still-present exact mkdir intent.
                let requestedId = try? vfs.resolveItemIdentifier(template.itemIdentifier.rawValue)
                guard matches.count == 1, let metadata = matches.first, metadata.fileId == requestedId,
                      metadata.isDirectory, metadata.syncStatus == .pendingUpload,
                      let target = metadata.remotePath,
                      try syncManager.queue.itemsForFilePersistent(fileId: metadata.fileId).contains(where: { row in
                          if case .encryptedCreateDirectory(let id, let queuedName, let parent, let path, let queuedVault) = row.operation {
                              return id == metadata.fileId && queuedName == name && parent == parentId && path == target && queuedVault == vaultId
                          }
                          return false
                      }) else {
                    throw NSFileProviderError(.filenameCollision)
                }
                return try makeAcceptedEncryptedDirectory(metadata, target: target)
            }
            guard try !vfs.database.listChildren(parentId: parentId).contains(where: {
                $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
            }) else { throw NSFileProviderError(.filenameCollision) }

            let (id, target) = try vfs.resolveOfflineDirectoryDestination(name: name, parentId: parentId)
            let now = Date()
            let metadata = FileMetadata(fileId: id, name: name, parentId: parentId, isDirectory: true,
                                        syncStatus: .pendingUpload, remotePath: target, localModifiedAt: now)
            try syncManager.acceptSavePersistent(
                metadata: metadata,
                operation: .encryptedCreateDirectory(directoryId: id, name: name, parentId: parentId, remotePath: target, vaultId: vaultId),
                validation: { try Task.checkCancellation() }
            )
            return try makeAcceptedEncryptedDirectory(metadata, target: target)
          }
        }
    }

    private func makeAcceptedEncryptedDirectory(_ metadata: FileMetadata, target: String) throws -> FileProviderItem {
        if try vfs.database.getDirectory(id: metadata.fileId) == nil {
            try vfs.database.insertDirectory(id: metadata.fileId, name: metadata.name, parentId: metadata.parentId,
                                             encryptedId: metadata.name, remotePath: target,
                                             modifiedAt: metadata.localModifiedAt)
        }
        let item = VirtualFileItem(id: metadata.fileId, name: metadata.name, isDirectory: true,
                                   size: 0, modifiedAt: metadata.localModifiedAt ?? Date(),
                                   parentId: metadata.parentId, syncStatus: .pendingUpload, remotePath: target)
        return try makeItem(vfsItem: item, isEncrypted: true)
    }

}
