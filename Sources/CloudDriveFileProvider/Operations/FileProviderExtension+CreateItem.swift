import Foundation
import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore

/// Route system create requests without silently manufacturing content. A
/// package is a directory namespace, not a byte stream; an alias is a file.
enum FinderCreateRoute: Equatable {
    case directory, fileContents, emptyFile, reimportDataless, unsupported

    static func classify(contentType: UTType?, hasContents: Bool, mayAlreadyExist: Bool,
                         advertisedSize: Int64?) -> Self {
        guard let contentType, !contentType.conforms(to: .symbolicLink) else { return .unsupported }
        if contentType.conforms(to: .directory) { return hasContents ? .unsupported : .directory }
        if hasContents { return .fileContents }
        if mayAlreadyExist { return .reimportDataless }
        // A nil URL cannot represent a nonempty newly created file.
        if let advertisedSize, advertisedSize != 0 { return .unsupported }
        return .emptyFile
    }

    /// No guessing by case-insensitive name or by a different entity type.
    static func exactReimportMatch(name: String, directory: Bool, candidates: [VirtualFileItem]) -> VirtualFileItem? {
        let matches = candidates.filter { $0.name == name && $0.isDirectory == directory && $0.syncStatus != .pendingDelete }
        return matches.count == 1 ? matches[0] : nil
    }
}

extension FileProviderExtension {
    func createItem(basedOn itemTemplate: NSFileProviderItem,
                   fields: NSFileProviderItemFields,
                   contents url: URL?,
                   options: NSFileProviderCreateItemOptions = [],
                   request: NSFileProviderRequest,
                   completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
       
       let mayAlreadyExist = options.contains(.mayAlreadyExist)
       let route = FinderCreateRoute.classify(contentType: itemTemplate.contentType, hasContents: url != nil,
           mayAlreadyExist: mayAlreadyExist,
           advertisedSize: fields.contains(.contents) ? (itemTemplate.documentSize ?? nil)?.int64Value : nil)
       logInfo(.fileOps, "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
       logInfo(.fileOps, "📁 Starting createItem")
       logInfo(.fileOps, "Item name: \(itemTemplate.filename)")
       logInfo(.fileOps, "Item type: \(route == .directory ? "directory" : "file")")
       logInfo(.fileOps, "Parent item ID: \(itemTemplate.parentItemIdentifier.rawValue)")
       logInfo(.fileOps, "Options: \(options)")
       logInfo(.fileOps, "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
       
       let progress = Progress(totalUnitCount: 100)
       
       let task = Task { [weak self] in
           guard let self = self else {
               logError(.fileOps, "createItem failed: self is nil")
               completionHandler(nil, [], false, NSFileProviderError(.serverUnreachable))
               return
           }
           
           do {
               try Task.checkCancellation()
               try await self.ensureVaultUnlocked()
               _ = try self.verifiedNamespaceAdmissionVaultId()
               guard route != .unsupported else { throw CocoaError(.featureUnsupported) }
               let parentId = itemTemplate.parentItemIdentifier.rawValue
               let actualParentId: String
               if parentId == NSFileProviderItemIdentifier.rootContainer.rawValue {
                   actualParentId = "ROOT"
               } else {
                   let resolvedParent = try self.vfs.resolveItemIdentifier(parentId)
                   if self.vfs.isEncrypted {
                       // In encrypted mode, ID does not require leading slash
                       actualParentId = resolvedParent
                   } else {
                       // Ensure subdirectory ID is in full path format (prefixed with /)
                       actualParentId = resolvedParent.hasPrefix("/") ? resolvedParent : "/\(resolvedParent)"
                   }
               }
               
               try self.vfs.requireUserSystemAreaDestination(parentID: actualParentId, name: itemTemplate.filename)
               try self.syncManager.requireTransferWritable(actualParentId, addingChild: true)
               logInfo(.fileOps, "📁 FileProvider.createItem: Starting createItem")
               logInfo(.fileOps, "   Filename: \(itemTemplate.filename)")
               logInfo(.fileOps, "   Item type: \(route == .directory ? "directory" : "file")")
               logInfo(.fileOps, "   Original parentId: \(parentId)")
               logInfo(.fileOps, "   Actual parentId: \(actualParentId)")
               logInfo(.fileOps, "   Root container ID: \(NSFileProviderItemIdentifier.rootContainer.rawValue)")
               logInfo(.fileOps, "   Is root container: \(parentId == NSFileProviderItemIdentifier.rootContainer.rawValue)")
               
               logInfo(.fileOps, "🔍 Path validation:")
               logInfo(.fileOps, "   Original parentId: '\(parentId)'")
               logInfo(.fileOps, "   Processed parentId: '\(actualParentId)'")
               logInfo(.fileOps, "   Is root directory: \(actualParentId == "ROOT")")
               logInfo(.fileOps, "   Path format check: \(actualParentId.hasPrefix("/") || actualParentId == "ROOT" ? "✅" : "❌")")
               
               // Reimporting a dataless file is a lookup, never a zero-byte
               // upload. An absent local row is not proof of remote absence.
               if route == .reimportDataless || (mayAlreadyExist && route == .directory) {
                   let directory = route == .directory
                   let cached = try self.vfs.listDirectoryFromCache(directoryId: actualParentId)
                   var match = FinderCreateRoute.exactReimportMatch(name: itemTemplate.filename, directory: directory, candidates: cached)
                   if match == nil {
                       let refreshed = try await self.vfs.listDirectoryFromWebDAVAsync(directoryId: actualParentId)
                       match = FinderCreateRoute.exactReimportMatch(name: itemTemplate.filename, directory: directory, candidates: refreshed)
                   }
                   try Task.checkCancellation()
                   if let match {
                       let existing = try self.makeItem(vfsItem: match, isEncrypted: self.vfs.isEncrypted)
                       progress.completedUnitCount = 100
                       completionHandler(existing, [], false, nil)
                       return
                   }
                   if route == .reimportDataless {
                       // Apple's reimport contract: nil item after a successful
                       // lookup if a dataless file cannot be matched.
                       progress.completedUnitCount = 100
                       completionHandler(nil, [], false, nil)
                       return
                   }
               }

               // The namespace/journal acceptance path is still authoritative.
               if !mayAlreadyExist, !(self.vfs.isEncrypted && route == .directory) {
                   if let existingChildren = try? self.vfs.listDirectory(directoryId: actualParentId) {
                       if existingChildren.contains(where: { $0.name.localizedCaseInsensitiveCompare(itemTemplate.filename) == .orderedSame }) {
                           logWarning(.fileOps, "⚠️ FileProvider.createItem: Filename collision detected: \(itemTemplate.filename) in \(actualParentId)")
                           throw NSFileProviderError(.filenameCollision)
                       }
                   }
               }
               
               switch route {
               case .directory:
                   try await handleCreateDirectory(itemTemplate: itemTemplate, actualParentId: actualParentId, progress: progress, completionHandler: completionHandler)
               case .fileContents:
                   guard let url else { throw CocoaError(.fileReadUnknown) }
                   try await handleCreateContentFile(itemTemplate: itemTemplate, actualParentId: actualParentId, url: url, progress: progress, completionHandler: completionHandler)
               case .emptyFile:
                   try await handleCreateEmptyFile(itemTemplate: itemTemplate, actualParentId: actualParentId, progress: progress, completionHandler: completionHandler)
               case .reimportDataless, .unsupported:
                   throw CocoaError(.featureUnsupported)
               }
               
           } catch is CancellationError {
               completionHandler(nil, [], false, CocoaError(.userCancelled))
           } catch let error as VFSError {
               logError(.fileOps, "❌ FileProvider: VFSError in createItem: \(error)")
               let fpError = mapToFileProviderError(error)
               completionHandler(nil, [], false, fpError)
           } catch let error as CocoaError where error.code == .featureUnsupported {
               completionHandler(nil, [], false, error)
           } catch let error as NSFileProviderError {
               logError(.fileOps, "❌ FileProvider: NSFileProviderError in createItem: \(error)")
               completionHandler(nil, [], false, error)
           } catch {
               logError(.fileOps, "❌ FileProvider: Unknown error in createItem: \(error)")
               let fpError = mapToFileProviderError(error)
               completionHandler(nil, [], false, fpError)
           }
       }
        progress.cancellationHandler = { task.cancel() }
    return progress
   }
}
