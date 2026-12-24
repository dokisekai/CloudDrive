import Foundation
import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore
import CloudDriveSupport

extension FileProviderExtension {
    func item(for identifier: NSFileProviderItemIdentifier, request: NSFileProviderRequest, completionHandler: @escaping (NSFileProviderItem?, Error?) -> Void) -> Progress {
        logInfo(.fileOps, "📁 FileProvider: Request item identifier: \(identifier.rawValue)")
        let progress = Progress(totalUnitCount: 1)
        
        let task = Task { [weak self] in
            guard let self = self else {
                logWarning(.fileOps, "⚠️ FileProvider: Self is nil, aborting item request")
                completionHandler(nil, NSFileProviderError(.serverUnreachable))
                progress.completedUnitCount = 1
                return
            }
            
            do {
                try Task.checkCancellation()
                guard !UpgradeMaintenanceGate.isActive else { throw NSFileProviderError(.serverUnreachable) }
                // Root directory - return directly, independent of VFS
                if identifier == .rootContainer {
                    logInfo(.fileOps, "📁 FileProvider: Returning root container item")
                    let item = makeItem(
                        identifier: .rootContainer,
                        parentIdentifier: .rootContainer,
                        filename: "CloudDrive",
                        contentType: .folder,
                        capabilities: [.allowsReading, .allowsAddingSubItems, .allowsContentEnumerating],
                        documentSize: nil,
                        contentModificationDate: Date(),
                        creationDate: Date(),
                        isEncrypted: self.vfs.isEncrypted,
                        resolvedFileId: identifier.rawValue
                    )
                    completionHandler(item, nil)
                    progress.completedUnitCount = 1
                    return
                }
                
                // Trash container - return valid container item to satisfy Finder and prevent -1005 errors
                if identifier == .trashContainer {
                    logInfo(.fileOps, "📁 FileProvider: Returning trash container item")
                    let item = makeItem(
                        identifier: .trashContainer,
                        parentIdentifier: .trashContainer,
                        filename: "Trash",
                        contentType: .folder,
                        capabilities: [.allowsReading, .allowsContentEnumerating],
                        documentSize: nil,
                        contentModificationDate: Date(),
                        creationDate: Date(),
                        isEncrypted: false,
                        resolvedFileId: identifier.rawValue
                    )
                    completionHandler(item, nil)
                    progress.completedUnitCount = 1
                    return
                }
                
                try await self.ensureVaultUnlocked()
                try Task.checkCancellation()
                
                // Retrieve file info from VFS
                logInfo(.fileOps, "🔍 FileProvider: Looking up item with ID: \(identifier.rawValue)")
                let vfsItem = try self.findItem(identifier: identifier.rawValue)
                if vfsItem.isDirectory { self.rememberRecentPresentationDirectory(identifier) }
                let presentedIdentifier = vfsItem.id == identifier.rawValue ? try self.fileProviderIdentifier(for: vfsItem.id) : identifier
                let item: FileProviderItem
                if self.usesRecoverableTrash, try self.vfs.isManagedSystemItem(vfsItem) {
                    item = try self.makeItem(vfsItem: vfsItem, isEncrypted: self.vfs.isEncrypted)
                } else { item = FileProviderItem(
                    vfsItem: vfsItem,
                    isEncrypted: self.vfs.isEncrypted,
                    cacheManager: self.cacheManager,
                    syncManager: self.syncManager,
                    itemIdentifier: presentedIdentifier,
                    parentItemIdentifier: try self.fileProviderParentIdentifier(for: vfsItem.parentId)
                ) }
                logSuccess(.fileOps, "✅ FileProvider: Found item: \(item.filename)")
                try Task.checkCancellation()
                completionHandler(item, nil)
                progress.completedUnitCount = 1
                
            } catch is CancellationError {
                completionHandler(nil, CocoaError(.userCancelled))
                progress.completedUnitCount = 1
            } catch let error as VFSError {
                logError(.fileOps, "❌ FileProvider: VFSError while getting item \(identifier.rawValue): \(error)")
                let fpError = mapToFileProviderError(error)
                completionHandler(nil, fpError)
                progress.completedUnitCount = 1
            } catch let error as NSFileProviderError {
                if error.code == .noSuchItem {
                    logInfo(.fileOps, "ℹ️ FileProvider: Item not found (-1005) while getting \(identifier.rawValue)")
                    // 严格按 ID 做 60s 冷却节流，避免 fileproviderd 重复查询旧句柄时触发 workingSet 枚举风暴
                    self.signalWorkingSetReconcileIfNeeded(for: identifier)
                } else {
                    logError(.fileOps, "❌ FileProvider: NSFileProviderError while getting item \(identifier.rawValue): code=\(error.code.rawValue) \(error.localizedDescription)")
                }
                completionHandler(nil, error)
                progress.completedUnitCount = 1
            } catch {
                let mapped = mapToFileProviderError(error)
                if mapped.code == .noSuchItem {
                    logInfo(.fileOps, "ℹ️ FileProvider: Retired/missing item \(identifier.rawValue) → .noSuchItem")
                    self.signalWorkingSetReconcileIfNeeded(for: identifier)
                } else {
                    logError(.fileOps, "❌ FileProvider: Unknown error while getting item \(identifier.rawValue): \(error)")
                }
                completionHandler(nil, mapped)
                progress.completedUnitCount = 1
            }
        }
        
        progress.cancellationHandler = { task.cancel() }
        return progress
    }

    private static let missingSignalLock = NSLock()
    private static var lastMissingSignalByIdentifier: [String: Date] = [:]
    private static var lastFullReconcileSignalAtByVault: [String: Date] = [:]
    private static var pendingFullReconcileByVault: [String: Set<NSFileProviderItemIdentifier>] = [:]
    private static var pendingRetiredDeletesByVault: [String: [NSFileProviderItemIdentifier: Set<String>]] = [:]
    private static let missingSignalCooldown: TimeInterval = 60

    func consumeFullReconcileNeeded(for container: NSFileProviderItemIdentifier) -> Bool {
        let vaultKey = currentVaultIdentifier
        return Self.missingSignalLock.withLock {
            Self.pendingFullReconcileByVault[vaultKey]?.remove(container) != nil
        }
    }

    func consumePendingRetiredDeletes(for container: NSFileProviderItemIdentifier) -> Set<String> {
        let vaultKey = currentVaultIdentifier
        return Self.missingSignalLock.withLock {
            guard let ids = Self.pendingRetiredDeletesByVault[vaultKey]?.removeValue(forKey: container) else {
                return []
            }
            return ids
        }
    }

    func signalWorkingSetReconcileIfNeeded(for identifier: NSFileProviderItemIdentifier) {
        guard identifier != .rootContainer && identifier != .workingSet && identifier != .trashContainer else { return }
        let isRetiredExternal: Bool = {
            do {
                _ = try self.vfs.resolveItemIdentifier(identifier.rawValue)
                return false
            } catch ItemIdentityError.retired {
                return true
            } catch {
                return false
            }
        }()
        let now = Date()
        let vaultKey = currentVaultIdentifier
        let shouldSignal = Self.missingSignalLock.withLock { () -> Bool in
            let key = "\(vaultKey):\(identifier.rawValue)"
            if let last = Self.lastMissingSignalByIdentifier[key],
               now.timeIntervalSince(last) < Self.missingSignalCooldown {
                return false
            }
            if Self.lastMissingSignalByIdentifier.count > 256 {
                Self.lastMissingSignalByIdentifier.removeAll()
            }
            Self.lastMissingSignalByIdentifier[key] = now
            if isRetiredExternal {
                // Retired IDs must be removed via explicit didDeleteItems in enumerateChanges:
                // fileproviderd treats syncAnchorExpired + enumerateItems on workingSet as additive,
                // leaving zombie directories on disk (collision → "demo 2" + Stale NFS file handle).
                for container in [NSFileProviderItemIdentifier.rootContainer, .workingSet] {
                    var bucket = Self.pendingRetiredDeletesByVault[vaultKey]?[container] ?? []
                    if bucket.count >= 256 { bucket.removeAll() }
                    bucket.insert(identifier.rawValue)
                    Self.pendingRetiredDeletesByVault[vaultKey, default: [:]][container] = bucket
                }
            } else if Self.lastFullReconcileSignalAtByVault[vaultKey].map({ now.timeIntervalSince($0) >= Self.missingSignalCooldown }) ?? true {
                Self.lastFullReconcileSignalAtByVault[vaultKey] = now
                Self.pendingFullReconcileByVault[vaultKey, default: []].formUnion([.rootContainer, .workingSet])
            }
            return true
        }
        if shouldSignal {
            if isRetiredExternal {
                logInfo(.fileOps, "🧹 FileProvider: Scheduling explicit didDeleteItems for retired \(identifier.rawValue)")
            } else {
                logInfo(.fileOps, "🔄 FileProvider: Signaling full root + workingSet reconcile (60s cooldown) for missing \(identifier.rawValue)")
            }
            self.signalEnumeratorDebounced(for: .rootContainer)
            self.signalEnumeratorDebounced(for: .workingSet)
            Task.detached(priority: .utility) { [weak self] in
                _ = self?.syncManager.autoHealConsistencyIfNeeded()
            }
        }
    }
    

}
