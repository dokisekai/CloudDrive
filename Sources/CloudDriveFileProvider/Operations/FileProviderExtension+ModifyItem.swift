import Foundation
import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore

/// Classifies the callback by fields, not by whether the supplied filename or
/// parent happens to match our current metadata. A mixed callback is never
/// allowed down the local-only path.
enum FinderModifyRoute: Equatable {
    case localPolicy
    case localAccess
    case versionedMutation
    case unsupported

    // macOS applications can attach known metadata-only fields to a real save
    // or relocation (TextEdit sends .extendedAttributes with .contents).
    // They are not part of portable Cryptomator content, and must remain
    // pending rather than falsely being acknowledged as synchronized.
    static let deferredMetadata: NSFileProviderItemFields = [.tagData, .favoriteRank, .creationDate,
        .fileSystemFlags, .extendedAttributes, .typeAndCreator]

    static func classify(fields: NSFileProviderItemFields, hasContents: Bool, isDirectory: Bool = false) -> Self {
        if !hasContents {
            if fields.isEmpty { return .localPolicy }
            if fields == .lastUsedDate { return .localAccess }
        }

        let supported: NSFileProviderItemFields = [.filename, .parentItemIdentifier, .contents, .contentModificationDate, .lastUsedDate]
        guard fields.subtracting(supported.union(deferredMetadata)).isEmpty else { return .unsupported }
        // A write needs both its field advertisement and the actual payload.
        guard fields.contains(.contents) == hasContents else { return .unsupported }
        let relocates = fields.contains(.filename) || fields.contains(.parentItemIdentifier)
        // File Provider can attach mtime to a folder's rename/reparent
        // without sending bytes. It is a companion field, not authorization
        // to write a timestamp, bypass the typed relocation, or mutate a file.
        let directoryRelocation = isDirectory && !hasContents && relocates
        guard !fields.contains(.contentModificationDate) || hasContents || directoryRelocation else { return .unsupported }
        guard hasContents || relocates else {
            return .unsupported
        }
        return .versionedMutation
    }
}

extension FileProviderExtension {
    func modifyItem(_ item: NSFileProviderItem,
                    baseVersion version: NSFileProviderItemVersion,
                    changedFields: NSFileProviderItemFields,
                    contents newContents: URL?,
                    options: NSFileProviderModifyItemOptions = [],
                    request: NSFileProviderRequest,
                    completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) -> Progress {
        
        logInfo(.fileOps, "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        logInfo(.fileOps, "📁 Starting modifyItem")
        logInfo(.fileOps, "Item name: \(item.filename)")
        logInfo(.fileOps, "Item ID: \(item.itemIdentifier.rawValue)")
        logInfo(.fileOps, "Changed fields: \(changedFields)")
        logInfo(.fileOps, "Options: \(options)")
        logInfo(.fileOps, "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        
        let progress = Progress(totalUnitCount: 100)
        
        let task = Task { [weak self] in
            guard let self = self else {
                logError(.fileOps, "modifyItem failed: self is nil")
                completionHandler(nil, [], false, NSFileProviderError(.serverUnreachable))
                return
            }
            
            var rejectedTrashParent: String?
            let isTrashRequest = item.parentItemIdentifier == .trashContainer
            var trashAccepted = false
            defer {
                if isTrashRequest && !trashAccepted { self.refreshAfterRejectedDeletion(parentId: rejectedTrashParent) }
            }
            do {
                try Task.checkCancellation()
               try await self.ensureVaultUnlocked()
               let namespaceVaultId = try self.verifiedNamespaceAdmissionVaultId()
                let requestedFileId = item.itemIdentifier.rawValue
                if isTrashRequest {
                    guard newContents == nil, changedFields.contains(.parentItemIdentifier),
                          changedFields.subtracting([.parentItemIdentifier, .filename, .lastUsedDate]).isEmpty else {
                        throw NSFileProviderError(.deletionRejected)
                    }
                    // On upgrade a previously accepted permanent-delete
                    // request must rejoin its durable receipt, not create a
                    // new recoverable object. Active Trash intents take priority.
                    let existingTrash = try self.vfs.trashIntent(stableID: requestedFileId)
                    if existingTrash == nil, let receipt = try await self.resumeProviderDeletion(identifier: item.itemIdentifier, version: version) {
                        self.rememberNativeTrashDeletion(item.itemIdentifier)
                        progress.completedUnitCount = 100
                        trashAccepted = true
                        completionHandler(item, [], false, nil)
                        self.signalNativeTrashCompletion(parentId: receipt.parentId)
                        return
                    }
                }
                
                // 1. Retrieve recorded local info prior to changes (to know source parent and previous name)
                // 外部 ID 必须成功解析并物化。退役 ID 绝不能回退为原始字符串，
                // 否则删除重建后旧 Finder 引用会命中同键的新对象并绕过版本验证。
                let originalVfsItem = try self.findItem(identifier: requestedFileId)
                let fileId = originalVfsItem.id
                if isTrashRequest {
                    rejectedTrashParent = originalVfsItem.parentId
                    let priorTrash = self.usesRecoverableTrash ? try self.vfs.trashIntent(stableID: requestedFileId) : nil
                    if priorTrash == nil {
                        try self.syncManager.requireTransferWritable(fileId)
                    }
                    // Accept only a pure native trash movement, not mixed writes.
                    guard newContents == nil, changedFields.contains(.parentItemIdentifier),
                          changedFields.subtracting([.parentItemIdentifier, .filename, .lastUsedDate]).isEmpty else {
                        throw NSFileProviderError(.deletionRejected)
                    }
                    let acknowledged: FileProviderItem
                    guard !self.recoverableTrashConfigured || self.usesRecoverableTrash else {
                        throw NSFileProviderError(.notAuthenticated)
                    }
                    if self.usesRecoverableTrash {
                        acknowledged = try await self.acceptRecoverableTrash(item: originalVfsItem, identifier: item.itemIdentifier, version: version)
                    } else {
                        acknowledged = try await self.acceptNativeTrash(item: originalVfsItem,
                            identifier: item.itemIdentifier, version: version)
                    }
                    progress.completedUnitCount = 100
                    trashAccepted = true
                    completionHandler(acknowledged, [], false, nil)
                    self.signalNativeTrashCompletion(parentId: originalVfsItem.parentId)
                    return
                }
                if self.usesRecoverableTrash,
                   try self.vfs.isManagedSystemItem(originalVfsItem) || self.vfs.trashIntent(stableID: requestedFileId)?.phase == .restoring {
                    guard newContents == nil else { throw CocoaError(.fileWriteNoPermission) }
                    if changedFields.isEmpty || changedFields == .lastUsedDate {
                        let retained = try self.makeItem(vfsItem: originalVfsItem, isEncrypted: self.vfs.isEncrypted)
                        progress.completedUnitCount = 100
                        completionHandler(retained, [], false, nil)
                        return
                    }
                    let restored = try await self.restoreRecoverableTrash(item: originalVfsItem, template: item, version: version, changedFields: changedFields)
                    progress.completedUnitCount = 100
                    completionHandler(restored, [], false, nil)
                    return
                }
                let route = FinderModifyRoute.classify(fields: changedFields, hasContents: newContents != nil,
                    isDirectory: originalVfsItem.isDirectory)
                switch route {
                case .localPolicy, .localAccess:
                    // This callback can carry an old content revision. It only
                    // changes local policy/access state for the authenticated,
                    // resolved current identity; never trust supplied name/parent.
                    try Task.checkCancellation()
                    defer { if route == .localPolicy { self.resumeRetentionDelivery(force: true) } }
                    if route == .localPolicy {
                        if #available(macOS 13.0, *), let policy = item.contentPolicy {
                            switch policy {
                            case .downloadEagerlyAndKeepDownloaded:
                                try self.acceptRetention(identifier: item.itemIdentifier, fileId: fileId,
                                    pinned: true, requestNativeDownload: false)
                            case .downloadLazily, .inherited:
                                try self.acceptRetention(identifier: item.itemIdentifier, fileId: fileId,
                                    pinned: false, requestNativeDownload: false)
                            default:
                                throw CocoaError(.featureUnsupported)
                            }
                        }
                    } else {
                        self.cacheManager.updateLastAccessed(fileId: fileId)
                    }
                    let updated = try self.makeItem(vfsItem: originalVfsItem, isEncrypted: self.vfs.isEncrypted)
                    progress.completedUnitCount = 100
                    completionHandler(updated, [], false, nil)
                    return
                case .unsupported:
                    // Acknowledge no unsupported or mixed fields. In particular,
                    // never partially accept remote mutations or any supplied bytes.
                    if newContents == nil && !changedFields.contains(.contents)
                        && !changedFields.contains(.filename) && !changedFields.contains(.parentItemIdentifier) {
                        let unchanged = try self.makeItem(vfsItem: originalVfsItem, isEncrypted: self.vfs.isEncrypted)
                        progress.completedUnitCount = 100
                        completionHandler(unchanged, changedFields, false, nil)
                        return
                    }
                    throw CocoaError(.featureUnsupported)
                case .versionedMutation:
                    break
                }

                let pendingLocalMetadata = changedFields.intersection(FinderModifyRoute.deferredMetadata)
                let pureDirectoryRelocation = originalVfsItem.isDirectory && newContents == nil
                    && !changedFields.intersection([.filename, .parentItemIdentifier]).isEmpty
                    && changedFields.subtracting([.filename, .parentItemIdentifier, .lastUsedDate, .contentModificationDate]).subtracting(pendingLocalMetadata).isEmpty
                try self.syncManager.requireTransferWritable(fileId)
                if newContents != nil && (changedFields.contains(.filename) || changedFields.contains(.parentItemIdentifier)) {
                    let parentBeforeSave=try self.fileProviderParentIdentifier(for:originalVfsItem.parentId)
                    guard item.filename==originalVfsItem.name,item.parentItemIdentifier==parentBeforeSave else {
                        throw CocoaError(.fileWriteNoPermission)
                    }
                }
                let initialSaveMetadata = try self.syncManager.getMetadataPersistent(fileId: fileId)
                if pureDirectoryRelocation, !DirectoryMoveFeature.isEnabled(forVaultId: namespaceVaultId, qualifiedEncryptedStorage: self.productionQualifiedEncryptedAdmission),
                   let acknowledged = try await self.acknowledgeRevertedLegacyDirectoryRelocation(version,
                       item: originalVfsItem, requestedName: item.filename, requestedParent: item.parentItemIdentifier) {
                    logInfo(.fileOps, "Legacy directory relocation reverted to remotely confirmed namespace")
                    progress.completedUnitCount = 100
                    completionHandler(acknowledged, pendingLocalMetadata, false, nil)
                    self.signalEnumeratorDebounced(for: item.parentItemIdentifier)
                    self.signalEnumeratorDebounced(for: .workingSet)
                    return
                }
                try self.validateBaseVersion(version, item: originalVfsItem, preserving: newContents,
                    allowLegacyDirectoryRelocation: pureDirectoryRelocation && !DirectoryMoveFeature.isEnabled(forVaultId: namespaceVaultId, qualifiedEncryptedStorage: self.productionQualifiedEncryptedAdmission),
                    allowDirectDirectoryRelocation: pureDirectoryRelocation)
                let oldParentIdentifier = try self.fileProviderParentIdentifier(for: originalVfsItem.parentId)
                // A stale template must not smuggle an unadvertised rename or
                // reparent into the code that computes the destination of a save.
                guard changedFields.contains(.filename) || item.filename == originalVfsItem.name,
                      changedFields.contains(.parentItemIdentifier) || item.parentItemIdentifier == oldParentIdentifier else {
                    throw NSFileProviderError(.versionNoLongerAvailable)
                }
                var currentVfsItem: VirtualFileItem? = originalVfsItem
                
                // 2. Check and handle Move/Reparent and Rename
                let isReparenting = changedFields.contains(.parentItemIdentifier) && (oldParentIdentifier != item.parentItemIdentifier)
                let isRenaming = changedFields.contains(.filename) && (originalVfsItem.name != item.filename)
                
                if isReparenting || isRenaming {
                    let oldPath = try self.exactIgnorePath(name: originalVfsItem.name, parentId: originalVfsItem.parentId)
                    if IgnoreRuleEngine.shared.hasExactFileExclusion(vaultId: self.currentVaultIdentifier, path: oldPath) {
                        // A locally excluded file must not rename or move its remote counterpart.
                        throw CocoaError(.fileWriteNoPermission)
                    }
                    let targetParentRaw = item.parentItemIdentifier.rawValue
                    let actualTargetParentId: String
                    if item.parentItemIdentifier == .rootContainer || targetParentRaw == "ROOT" {
                        actualTargetParentId = "ROOT"
                    } else {
                        let resolvedTargetParent = try self.vfs.resolveItemIdentifier(targetParentRaw)
                        if self.vfs.isEncrypted {
                            actualTargetParentId = resolvedTargetParent
                        } else {
                            actualTargetParentId = resolvedTargetParent.hasPrefix("/") ? resolvedTargetParent : "/\(resolvedTargetParent)"
                        }
                    }
                    
                    let newName = isRenaming ? item.filename : nil
                    let finalTargetName = newName ?? originalVfsItem.name
                    try self.vfs.requireUserSystemAreaDestination(parentID: actualTargetParentId, name: finalTargetName)
                    try self.syncManager.requireTransferWritable(actualTargetParentId, addingChild: true)
                    if let existingChildren = try? self.vfs.listDirectory(directoryId: actualTargetParentId) {
                        if existingChildren.contains(where: { $0.name.localizedCaseInsensitiveCompare(finalTargetName) == .orderedSame && $0.id != fileId }) {
                            logWarning(.fileOps, "⚠️ FileProvider.modifyItem: Filename collision detected: \(finalTargetName) in parent \(actualTargetParentId)")
                            throw NSFileProviderError(.filenameCollision)
                        }
                    }
                    logInfo(.fileOps, "📁 FileProvider: Executing move/rename - Source ID: \(fileId), Target Parent ID: \(actualTargetParentId), New Name: \(newName ?? "unchanged")")
                    
                    let movedItem = try await self.vfs.moveItemValidatingDirectory(itemId:fileId,newParentId:actualTargetParentId,newName:newName) { current in
                        guard current.id==originalVfsItem.id,current.parentId==originalVfsItem.parentId,
                              current.name==originalVfsItem.name else {throw NSFileProviderError(.versionNoLongerAvailable)}
                        try self.syncManager.requireTransferWritable(current.id)
                        try self.syncManager.requireTransferWritable(actualTargetParentId, addingChild: true)
                        try self.validateBaseVersion(version,item:current, allowDirectDirectoryRelocation: pureDirectoryRelocation)
                    }
                    currentVfsItem = movedItem
                    let moveQueued = movedItem.syncStatus == .pendingMove
                    logSuccess(.fileOps, moveQueued ? "File Provider accepted move; remote confirmation pending" : "File Provider move completed")
                    OperationAuditLog.record(
                        op: .move,
                        file: movedItem.name,
                        path: actualTargetParentId,
                        crypto: self.vfs.isEncrypted ? "ENCRYPTED" : "PLAIN",
                        result: moveQueued ? .queued : .ok,
                        remote: movedItem.remotePath,
                        detail: "source=appex from=\(originalVfsItem.name) fromParent=\(originalVfsItem.parentId)"
                    )

                    if isRenaming, let newName = newName {
                        let oldName = originalVfsItem.name
                        if newName.hasSuffix(".nosync") && !oldName.hasSuffix(".nosync") {
                            // Renamed to .nosync: exclude from sync
                            self.syncManager.removePendingUploads(for: fileId)
                            self.syncManager.removePendingUploads(for: movedItem.id)
                            var meta = self.syncManager.getMetadata(fileId: movedItem.id) ?? FileMetadata(
                                fileId: movedItem.id,
                                name: newName,
                                parentId: movedItem.parentId,
                                isDirectory: movedItem.isDirectory,
                                syncStatus: .localOnly,
                                localPath: movedItem.localPath,
                                size: movedItem.size
                            )
                            meta.syncStatus = .localOnly
                            self.syncManager.updateMetadata(meta)
                            let relPath = movedItem.parentId == "ROOT" ? newName : "\(movedItem.parentId)/\(newName)"
                            IgnoreRuleEngine.shared.setUserExcluded(vaultId: self.currentVaultIdentifier, path: relPath, isExcluded: true)
                            logInfo(.sync, "🚫 modifyItem: Renamed to .nosync, set to localOnly: \(newName)")
                        } else if oldName.hasSuffix(".nosync") && !newName.hasSuffix(".nosync") {
                            // Renamed away from .nosync: resume sync
                            let oldRelPath = originalVfsItem.parentId == "ROOT" ? oldName : "\(originalVfsItem.parentId)/\(oldName)"
                            let newRelPath = movedItem.parentId == "ROOT" ? newName : "\(movedItem.parentId)/\(newName)"
                            IgnoreRuleEngine.shared.setUserExcluded(vaultId: self.currentVaultIdentifier, path: oldRelPath, isExcluded: false)
                            IgnoreRuleEngine.shared.setUserExcluded(vaultId: self.currentVaultIdentifier, path: newRelPath, isExcluded: false)
                            var meta = self.syncManager.getMetadata(fileId: movedItem.id) ?? FileMetadata(
                                fileId: movedItem.id,
                                name: newName,
                                parentId: movedItem.parentId,
                                isDirectory: movedItem.isDirectory,
                                syncStatus: .pendingUpload,
                                localPath: movedItem.localPath,
                                size: movedItem.size
                            )
                            meta.syncStatus = .pendingUpload
                            self.syncManager.updateMetadata(meta)
                            if !movedItem.isDirectory {
                                let cacheURL = self.cacheManager.localPath(for: movedItem.id)
                                if FileManager.default.fileExists(atPath: cacheURL.path) {
                                    let staged = try PendingContentStager(vaultId: self.currentVaultIdentifier).stage(cacheURL, filename: newName)
                                    let nosyncRemotePath = movedItem.parentId == "ROOT" ? "/\(newName)" : "\(movedItem.parentId)/\(newName)"
                                    // DEF-094 + DEF-101: spec §4.1 原子性——.nosync 恢复段（stage+commitGeneration+enqueuePersistent）
                                    // 整段包入 withJournalCommit 租约，对齐主路径(:260)与 AcceptCreatedFile(:42) 既有范式。租约内
                                    // commitGeneration 与 enqueuePersistent 共享 SyncFileLease（reentrant），消除裸路径 BEGIN IMMEDIATE
                                    // 写锁竞争 SQLITE_BUSY（DEF-101）；入队失败 catch 清理 staged payload 防孤儿（DEF-094）。
                                    do {
                                        try self.syncManager.withJournalCommit {
                                            let acceptedModifiedAt = Date()
                                            meta.localModifiedAt = acceptedModifiedAt
                                            let resumeOperation: SyncOperation
                                            if self.vfs.isEncrypted {
                                                resumeOperation = .encryptedUpload(
                                                    fileId: movedItem.id,
                                                    fileName: newName,
                                                    parentId: movedItem.parentId,
                                                    localPath: staged.path,
                                                    vaultId: self.currentVaultIdentifier
                                                )
                                            } else {
                                                resumeOperation = .upload(
                                                    fileId: movedItem.id,
                                                    localPath: staged.path,
                                                    remotePath: nosyncRemotePath
                                                )
                                            }
                                            let acceptedSourceStableId = try self.syncManager.registerUploadSourceForSync(meta)
                                            // REQ001-D.1.3: spec §4.1 四写事务（.nosync 恢复上传，createFile 语义），与 legacy enqueuePersistent 并存。
                                            _ = try self.syncManager.commitGeneration(payloadURL: staged, objectId: movedItem.id,
                                                                                     parentId: movedItem.parentId, name: newName, isDirectory: false,
                                                                                     remotePath: nosyncRemotePath, operationType: "createFile",
                                                                                     expectedBaseETag: nil, currentETag: nil,
                                                                                     sourceStableId: acceptedSourceStableId, localModifiedAt: acceptedModifiedAt,
                                                                                     traceId: OperationAuditLog.newTraceId())
                                            try self.syncManager.enqueuePersistent(resumeOperation, sourceStableId: acceptedSourceStableId)
                                        }
                                    } catch {
                                        // DEF-094: 入队失败清理 staged payload 防孤儿。commitGeneration 失败→DB 无引用，staged 纯孤儿；
                                        // commitGeneration 成功但 enqueuePersistent 失败→payload 已 best-effort copy 至 content-addressed
                                        // （relocate 不删源 D-1），WAL worker 经 item_generations.payload_path 取副本，staged 无人消费，清理防堆积。
                                        try? FileManager.default.removeItem(at: staged)
                                        throw error
                                    }
                                }
                            }
                            self.syncManager.processSyncQueue()
                            logInfo(.sync, "🔄 modifyItem: Renamed from .nosync, queued for sync: \(newName)")
                        }
                    }
                    
                    // Signal enumerators for target directory, source directory, and working set
                    self.signalEnumeratorDebounced(for: item.parentItemIdentifier)
                    if oldParentIdentifier != item.parentItemIdentifier {
                        self.signalEnumeratorDebounced(for: oldParentIdentifier)
                    }
                    self.signalEnumeratorDebounced(for: .workingSet)
                    
                    if let vaultId = self.vaultInfo?.id {
                        self.sync.notifyFileChanged(vaultId: vaultId, fileId: movedItem.id, parentId: movedItem.parentId, oldParentId: originalVfsItem.parentId)
                    }
                }
                
                // 4. Check and handle content modification and upload
                if let newContents = newContents {
                    logInfo(.fileOps, "📄 FileProvider: Modifying file content (asynchronous queue mode): \(item.filename)")
                    let parentId = item.parentItemIdentifier.rawValue
                    let actualParentId: String
                    if item.parentItemIdentifier == .rootContainer || parentId == "ROOT" {
                        actualParentId = "ROOT"
                    } else {
                        let resolvedParent = try self.vfs.resolveItemIdentifier(parentId)
                        if self.vfs.isEncrypted {
                            actualParentId = resolvedParent
                        } else {
                            actualParentId = resolvedParent.hasPrefix("/") ? resolvedParent : "/\(resolvedParent)"
                        }
                    }
                    
                    let effectiveFileId = currentVfsItem?.id ?? fileId
                    
                    let savedLocalURL = try PendingContentStager(vaultId: currentVaultIdentifier).stage(newContents, filename: item.filename)
                    let effectivePath = savedLocalURL.path
                    let newSize = (try FileManager.default.attributesOfItem(atPath: effectivePath)[.size] as? NSNumber)?.int64Value ?? 0
                    let acceptedModifiedAt = Date()
                    let existingRemotePath = currentVfsItem?.remotePath ?? effectiveFileId
                    let modifyTraceId = OperationAuditLog.newTraceId()
                    try self.syncManager.withJournalCommit {
                        try self.syncManager.requireTransferWritable(actualParentId, addingChild: true)
                        let baseline = try self.syncManager.getMetadataPersistent(fileId: effectiveFileId)
                        try self.syncManager.requireTransferWritable(effectiveFileId)
                        let checkPath = (try? self.exactIgnorePath(name: item.filename, parentId: actualParentId)) ?? item.filename
                        let isExcluded = item.filename.hasSuffix(".nosync")
                            || baseline?.syncStatus == .localOnly
                            || IgnoreRuleEngine.shared.isUserExcluded(vaultId: self.currentVaultIdentifier, path: item.filename)
                            || IgnoreRuleEngine.shared.isUserExcluded(vaultId: self.currentVaultIdentifier, path: checkPath)
                            || IgnoreRuleEngine.shared.shouldIgnore(path: checkPath, name: item.filename, isDirectory: false, vaultId: self.currentVaultIdentifier)
                            || IgnoreRuleEngine.shared.shouldIgnore(path: existingRemotePath, name: item.filename, isDirectory: false, vaultId: self.currentVaultIdentifier)
                        let status: SyncStatus = isExcluded ? .localOnly : .pendingUpload
                        let etag = self.requestedETag(version, fileId: effectiveFileId) ?? baseline?.etag
                        let accepted = FileMetadata(fileId: effectiveFileId, name: item.filename, parentId: actualParentId, isDirectory: false, syncStatus: status, localPath: effectivePath, remotePath: existingRemotePath, size: newSize, localModifiedAt: acceptedModifiedAt, remoteModifiedAt: baseline?.remoteModifiedAt, etag: etag, downloadProgress: 1, lastSyncTime: baseline?.lastSyncTime)
                        let operation: SyncOperation?
                        if isExcluded { operation = nil }
                        else if self.vfs.isEncrypted {
                            operation = .encryptedUpload(fileId: effectiveFileId, fileName: item.filename, parentId: actualParentId, localPath: effectivePath, vaultId: self.currentVaultIdentifier)
                        } else {
                            let path = existingRemotePath.hasPrefix("/") ? existingRemotePath : (actualParentId == "ROOT" ? "/\(item.filename)" : "\(actualParentId.trimmingCharacters(in: CharacterSet(charactersIn: "/")))/\(item.filename)")
                            operation = .upload(fileId: effectiveFileId, localPath: effectivePath, remotePath: path.hasPrefix("/") ? path : "/" + path)
                        }
                        let acceptedSourceStableId: String?
                        if let operation {
                            acceptedSourceStableId = try self.syncManager.uploadSourceStableIdentifier(for: operation)
                        } else {
                            acceptedSourceStableId = nil
                        }
                        // REQ001-D.1.3/C.4.2: spec §4.1 四写事务（modifyContent），与 legacy 三表并存。
                        // baseline.etag 已是 D-01 合成 ETag（枚举落库 synthesizedETag，BaiduPanModels），透传至 WAL expected_base_etag。
                        // 🟡-1 评审返修（2026-12-08）：排除文件（.nosync/localOnly/ignore 规则）= localOnly 不入 sync_v2.db，
                        // 对齐 legacy operation=nil 语义，防 D.2.1 领取 phase='committed' 行幻上传被排除文件。
                        if !isExcluded {
                            _ = try self.syncManager.commitGeneration(payloadURL: savedLocalURL, objectId: effectiveFileId,
                                                                     parentId: actualParentId, name: item.filename, isDirectory: false,
                                                                     remotePath: existingRemotePath, operationType: "modifyContent",
                                                                     expectedBaseETag: etag, currentETag: etag, size: newSize,
                                                                     sourceStableId: acceptedSourceStableId, localModifiedAt: acceptedModifiedAt,
                                                                     traceId: modifyTraceId)
                        }
                        try self.syncManager.acceptSavePersistent(metadata: accepted, operation: operation, expectedETag: etag,
                                                                  sourceStableId: acceptedSourceStableId) {
                            if let current = currentVfsItem,
                               originalVfsItem.id != current.id || originalVfsItem.name != current.name || originalVfsItem.parentId != current.parentId {
                                // This request may rename and save together. Its own rename
                                // changes the identity, but never authorizes replacing a
                                // local content generation accepted by another request.
                                let latest = try self.syncManager.getMetadataPersistent(fileId: effectiveFileId)
                                guard latest?.localModifiedAt == initialSaveMetadata?.localModifiedAt,
                                      latest?.size == initialSaveMetadata?.size else {
                                    // REQ001-D.5.2（O-07/AD-89 R-b①）：恢复通道撤销——过期保存直接拒绝，不再独立备份。
                                    throw NSFileProviderError(.versionNoLongerAvailable)
                                }
                            } else {
                                let current = currentVfsItem ?? originalVfsItem
                                try self.validateBaseVersion(version, item: current, preserving: savedLocalURL)
                            }
                        }
                        // The accepted immutable stage and queue own pending data.
                        // Do not maintain an additional cache replica for ordinary saves.
                        if !self.cacheManager.systemManagedStorage || isExcluded {
                            // Cache and listing publication share the accepted generation's
                            // lock. A late earlier request cannot overwrite a newer cache.
                            do {
                                try self.cacheManager.cacheFile(fileId: effectiveFileId, from: savedLocalURL, policy: .automatic)
                                if var published = try self.syncManager.getMetadataPersistent(fileId: effectiveFileId), published.localPath == effectivePath {
                                    published.localPath = self.cacheManager.localPath(for: effectiveFileId).path
                                    try self.syncManager.updateMetadataPersistent(published)
                                }
                            } catch {
                                // The accepted immutable stage remains authoritative if cache
                                // publication or its metadata confirmation cannot complete.
                                logWarning(.sync, "Saved edit retained in staging after cache publication failure: \(error.localizedDescription)")
                            }
                        }
                        currentVfsItem = VirtualFileItem(id: effectiveFileId, name: item.filename, isDirectory: false, size: newSize, modifiedAt: acceptedModifiedAt, parentId: actualParentId, syncStatus: status, localPath: effectivePath, remotePath: existingRemotePath, etag: etag)
                    }
                    let modifiedIsExcluded = (currentVfsItem?.syncStatus == .localOnly)
                    OperationAuditLog.record(
                        op: .upload,
                        file: item.filename,
                        path: actualParentId,
                        crypto: self.vfs.isEncrypted ? (existingRemotePath.contains(".c9s") ? "ENCRYPTED(.c9s)" : "ENCRYPTED") : "PLAIN",
                        result: modifiedIsExcluded ? .skip : .queued,
                        cache: self.cacheManager.systemManagedStorage && !modifiedIsExcluded ? "STAGED" : "HIT",
                        remote: existingRemotePath,
                        detail: "source=appex mode=modify size=\(newSize) excluded=\(modifiedIsExcluded)",
                        traceId: modifyTraceId,
                        vaultId: self.currentVaultIdentifier
                    )
                    ThumbnailManager.shared.invalidate(fileId: self.thumbnailIdentifier(effectiveFileId))
                    self.signalEnumeratorDebounced(for: item.parentItemIdentifier)
                    self.signalEnumeratorDebounced(for: .workingSet)

                }

            // Access metadata accompanying a successful remote mutation must
            // never authorize or precede that mutation.
            if changedFields.contains(.lastUsedDate) {
                self.cacheManager.updateLastAccessed(fileId: currentVfsItem?.id ?? fileId)
            }

            // 4. Return latest item metadata to system
            let finalItem: FileProviderItem
            if let vfsItem = currentVfsItem {
                finalItem = try self.makeItem(vfsItem: vfsItem, isEncrypted: self.vfs.isEncrypted)
            } else {
                finalItem = self.makeItem(
                    identifier: item.itemIdentifier,
                    parentIdentifier: item.parentItemIdentifier,
                    filename: item.filename,
                    contentType: item.contentType ?? .data,
                    capabilities: [.allowsReading, .allowsWriting, .allowsDeleting, .allowsRenaming, .allowsReparenting, .allowsEvicting],
                    documentSize: item.documentSize as? Int64,
                    contentModificationDate: Date(),
                    creationDate: Date(),
                    isEncrypted: self.vfs.isEncrypted,
                    resolvedFileId: fileId
                )
            }
            
            progress.completedUnitCount = 100
            completionHandler(finalItem, pendingLocalMetadata, false, nil)
            
        } catch is CancellationError {
            completionHandler(nil, [], false, CocoaError(.userCancelled))
        } catch let error as VFSError {
            logError(.fileOps, "❌ FileProvider: VFSError in modifyItem: \(error)")
            let fpError = mapToFileProviderError(error)
            completionHandler(nil, [], false, fpError)
        } catch let error as CocoaError where error.code == .featureUnsupported || error.code == .fileWriteNoPermission {
            completionHandler(nil, [], false, error)
        } catch let error as NSFileProviderError {
            logError(.fileOps, "❌ FileProvider: NSFileProviderError in modifyItem: \(error)")
            completionHandler(nil, [], false, error)
        } catch {
            logError(.fileOps, "❌ FileProvider: Unknown error in modifyItem: \(error)")
            let fpError = mapToFileProviderError(error)
            completionHandler(nil, [], false, fpError)
        }
    }
        progress.cancellationHandler = { task.cancel() }
        return progress
    }
}
