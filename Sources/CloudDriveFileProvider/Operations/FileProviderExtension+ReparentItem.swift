import Foundation
import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore
import CloudDriveSupport

extension FileProviderExtension {
    func reparentItem(identifier: NSFileProviderItemIdentifier,
                      toParentItemIdentifier parentItemIdentifier: NSFileProviderItemIdentifier,
                      newName: String?,
                      baseVersion version: NSFileProviderItemVersion,
                      request: NSFileProviderRequest,
                      completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
       
       logInfo(.fileOps, "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
       logInfo(.fileOps, "📁 Starting reparentItem")
       logInfo(.fileOps, "Item ID: \(identifier.rawValue)")
       logInfo(.fileOps, "Target parent ID: \(parentItemIdentifier.rawValue)")
       logInfo(.fileOps, "New name: \(newName ?? "unchanged")")
       logInfo(.fileOps, "Base version: \(version)")
       logInfo(.fileOps, "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
       
       let progress = Progress(totalUnitCount: 100)
       
       let task = Task { [weak self] in
           guard let self = self else {
               logError(.fileOps, "reparentItem failed: self is nil")
               completionHandler(nil, NSFileProviderError(.serverUnreachable))
               return
           }
           
           do {
               try Task.checkCancellation()
               try await self.ensureVaultUnlocked()
               let namespaceVaultId = try self.verifiedNamespaceAdmissionVaultId()
               let requestedFileId = identifier.rawValue
               let originalVfsItem = try self.findItem(identifier: requestedFileId)
               try self.syncManager.requireTransferWritable(originalVfsItem.id)
               let ignorePath = try self.exactIgnorePath(name: originalVfsItem.name, parentId: originalVfsItem.parentId)
               guard parentItemIdentifier == .trashContainer || !IgnoreRuleEngine.shared.hasExactFileExclusion(vaultId: self.currentVaultIdentifier, path: ignorePath) else {
                   throw CocoaError(.fileWriteNoPermission)
               }
               let fileId = originalVfsItem.id
               let oldParentIdentifier = try self.fileProviderParentIdentifier(for: originalVfsItem.parentId)
               
               if !originalVfsItem.isDirectory { try self.validateBaseVersion(version, item: originalVfsItem) }
               if parentItemIdentifier == .trashContainer {
                   let acknowledged = try await self.acceptNativeTrash(item: originalVfsItem, identifier: identifier, version: version)
                   progress.completedUnitCount = 100
                   completionHandler(acknowledged, nil)
                   self.signalNativeTrashCompletion(parentId: originalVfsItem.parentId)
                   return
               }

               if !DirectoryMoveFeature.isEnabled(forVaultId: namespaceVaultId, qualifiedEncryptedStorage: self.productionQualifiedEncryptedAdmission), let acknowledged = try await self.acknowledgeRevertedLegacyDirectoryRelocation(version,
                   item: originalVfsItem, requestedName: newName ?? originalVfsItem.name, requestedParent: parentItemIdentifier) {
                   progress.completedUnitCount = 100
                   completionHandler(acknowledged, nil)
                   self.signalEnumeratorDebounced(for: parentItemIdentifier)
                   self.signalEnumeratorDebounced(for: .workingSet)
                   return
               }
               try self.validateBaseVersion(version, item: originalVfsItem,
                   allowLegacyDirectoryRelocation: originalVfsItem.isDirectory && !DirectoryMoveFeature.isEnabled(forVaultId: namespaceVaultId, qualifiedEncryptedStorage: self.productionQualifiedEncryptedAdmission),
                   allowDirectDirectoryRelocation: originalVfsItem.isDirectory)
               let targetParentId = parentItemIdentifier.rawValue
               let actualTargetParentId: String
               if targetParentId == NSFileProviderItemIdentifier.rootContainer.rawValue {
                   actualTargetParentId = "ROOT"
               } else {
                   let resolvedTargetParent = try self.vfs.resolveItemIdentifier(targetParentId)
                   if self.vfs.isEncrypted {
                       actualTargetParentId = resolvedTargetParent
                   } else {
                       actualTargetParentId = resolvedTargetParent.hasPrefix("/") ? resolvedTargetParent : "/\(resolvedTargetParent)"
                   }
               }
               
               let finalName = newName ?? originalVfsItem.name
               try self.vfs.requireUserSystemAreaDestination(parentID: actualTargetParentId, name: finalName)
               try self.syncManager.requireTransferWritable(actualTargetParentId, addingChild: true)
               if let existingChildren = try? self.vfs.listDirectory(directoryId: actualTargetParentId) {
                   if existingChildren.contains(where: { $0.name.localizedCaseInsensitiveCompare(finalName) == .orderedSame && $0.id != fileId }) {
                       logWarning(.fileOps, "⚠️ FileProvider.reparentItem: Filename collision detected: \(finalName) in parent \(actualTargetParentId)")
                       throw NSFileProviderError(.filenameCollision)
                   }
               }
               
               logInfo(.fileOps, "📁 FileProvider.reparentItem: Starting reparentItem")
               logInfo(.fileOps, "   Source file ID: \(fileId)")
               logInfo(.fileOps, "   Target parent ID: \(actualTargetParentId)")
               logInfo(.fileOps, "   Final name: \(finalName)")
               
               let operationId = operationManager.addOperation(
                   type: .move,
                   fileName: finalName,
                   filePath: actualTargetParentId
               )
               
               let vfsItem = try await self.vfs.moveItemValidatingDirectory(itemId:fileId,newParentId:actualTargetParentId,newName:newName) { current in
                   guard try self.vfs.resolveItemIdentifier(identifier.rawValue)==current.id else {throw NSFileProviderError(.versionNoLongerAvailable)}
                   try self.syncManager.requireTransferWritable(current.id)
                   try self.syncManager.requireTransferWritable(actualTargetParentId, addingChild: true)
                   try self.validateBaseVersion(version,item:current, allowDirectDirectoryRelocation: current.isDirectory)
               }

               
               operationManager.updateOperation(id: operationId, status: .completed)
               
               let moveQueued = vfsItem.syncStatus == .pendingMove
               logSuccess(.fileOps, moveQueued ? "File Provider accepted move; remote confirmation pending" : "File Provider move completed")
               logInfo(.fileOps, "   Returned VFS item ID: \(vfsItem.id)")
               logInfo(.fileOps, "   Returned VFS item name: \(vfsItem.name)")
               
               progress.completedUnitCount = 100
               
               let item = try self.makeItem(vfsItem: vfsItem, isEncrypted: self.vfs.isEncrypted)
               
               // Notify host app that file has changed
               if let vaultId = self.vaultInfo?.id {
                   logInfo(.sync, "📤 Sending file moved/renamed notification - Vault: \(vaultId), File: \(vfsItem.id)")
                   self.sync.notifyFileChanged(vaultId: vaultId, fileId: vfsItem.id, parentId: vfsItem.parentId, oldParentId: originalVfsItem.parentId)
                   logSuccess(.sync, "✅ File move/rename notification sent")
               } else {
                   logWarning(.sync, "⚠️ No vault info, unable to send notification")
               }
               
               OperationAuditLog.record(op: .move, file: finalName, path: actualTargetParentId, crypto: self.vfs.isEncrypted ? "ENCRYPTED" : "PLAIN", result: moveQueued ? .queued : .ok, remote: vfsItem.remotePath, detail: "source=appex from=\(originalVfsItem.name)", vaultId: self.currentVaultIdentifier)
               self.signalEnumeratorDebounced(for: parentItemIdentifier)
               if oldParentIdentifier != parentItemIdentifier {
                   self.signalEnumeratorDebounced(for: oldParentIdentifier)
               }
               self.signalEnumeratorDebounced(for: .workingSet)
               completionHandler(item, nil)
               
           } catch is CancellationError {
               completionHandler(nil, CocoaError(.userCancelled))
           } catch let error as VFSError {
               logError(.fileOps, "❌ FileProvider: VFSError in reparentItem: \(error)")
               let fpError = mapToFileProviderError(error)
               progress.completedUnitCount = 100
               completionHandler(nil, fpError)
           } catch let error as NSFileProviderError {
               logError(.fileOps, "❌ FileProvider: NSFileProviderError in reparentItem: \(error)")
               progress.completedUnitCount = 100
               completionHandler(nil, error)
           } catch {
               logError(.fileOps, "❌ FileProvider: Unknown error in reparentItem: \(error)")
               let fpError = mapToFileProviderError(error)
               progress.completedUnitCount = 100
               completionHandler(nil, fpError)
           }
       }
        progress.cancellationHandler = { task.cancel() }
    return progress
   }
}
