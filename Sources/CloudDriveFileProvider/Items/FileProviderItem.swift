//
//  FileProviderItem.swift
//  CloudDriveFileProvider
//
//  File Provider Item Implementation - iCloud Style
//

import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore
import CloudDriveSupport
import AppKit
import os.log
import CryptoKit

class FileProviderItem: NSObject, NSFileProviderItem, NSFileProviderItemDecorating {
    
    let itemIdentifier: NSFileProviderItemIdentifier
    let parentItemIdentifier: NSFileProviderItemIdentifier
    let filename: String
    let contentType: UTType
    let capabilities: NSFileProviderItemCapabilities
    let userInfo: [AnyHashable: Any]?
    let documentSize: NSNumber?
    let contentModificationDate: Date?
    let creationDate: Date?
    let itemVersion: NSFileProviderItemVersion
    let isEncrypted: Bool
    
    // Cache manager and sync manager
    private let cacheManager: CacheManager
    private let syncManager: SyncManager
    private let remoteETag: String?
    
    private let fileId: String
    private let syncMetadata: FileMetadata?
    private let cloudState: FileCloudState
    private let descendantUploadState: (pending: Bool, uploading: Bool, failed: Bool)
    private let activeOwnUpload: Bool
    private let descendantDownloadState: (active: Bool, fraction: Double)
    private let ownLiveDownloadFraction: Double?
    private let excludedFromSync: Bool
    private let cachePolicy: CachePolicy
    private let directPin: Bool
    private let snapshotLastUsedDate: Date?
    private let metadataRevisionSuffix: String

    var isExcludedFromSync: Bool { excludedFromSync }
    var isUploaded: Bool {
        cloudState.isUploaded && !descendantUploadState.pending && !descendantUploadState.uploading && !descendantUploadState.failed
    }
    var isUploading: Bool { cloudState.isUploading || activeOwnUpload || descendantUploadState.uploading }
    var uploadingError: Error? { (cloudState.hasUploadError || descendantUploadState.failed) ? NSFileProviderError(.serverUnreachable) : nil }
    var isDownloaded: Bool { cloudState.isDownloaded }
    var isDownloading: Bool { cloudState.isDownloading || ownLiveDownloadFraction != nil || descendantDownloadState.active }
    var downloadProgress: Double { descendantDownloadState.active ? descendantDownloadState.fraction : (ownLiveDownloadFraction ?? cloudState.downloadProgress) }
    var downloadingError: Error? { cloudState.hasDownloadError ? NSFileProviderError(.serverUnreachable) : nil }
    var isMostRecentVersionDownloaded: Bool { cloudState.isMostRecentVersionDownloaded }

    // Required properties: File capabilities
    var mostRecentEditorNameComponents: PersonNameComponents? {
        return nil
    }
    
    var contentTypeIdentifier: String {
        return contentType.identifier
    }
    
    // Optional properties with defaults
    var tagData: Data? {
        return nil
    }
    
    var isShared: Bool {
        return false
    }
    
    var lastUsedDate: Date? { snapshotLastUsedDate ?? contentModificationDate }

    init(identifier: NSFileProviderItemIdentifier,
         parentIdentifier: NSFileProviderItemIdentifier,
         filename: String,
         contentType: UTType,
         capabilities: NSFileProviderItemCapabilities,
         documentSize: Int64? = nil,
         contentModificationDate: Date? = nil,
         creationDate: Date? = nil,
         isEncrypted: Bool = false,
         remoteETag: String? = nil,
         cacheManager: CacheManager = .shared,
         syncManager: SyncManager = .shared,
         resolvedFileId: String,
         isTrashPresentation: Bool = false) {
        
        self.itemIdentifier = identifier
        self.parentItemIdentifier = parentIdentifier
        self.filename = filename
        self.contentType = contentType
        var effectiveCapabilities = capabilities
        // Finder's native Trash action is accepted as a permanent delete
        // after its system warning. No recoverable cloud trash is stored.
        if !isTrashPresentation && effectiveCapabilities.contains(.allowsDeleting) && parentIdentifier != .trashContainer {
            effectiveCapabilities.insert(.allowsTrashing)
        } else {
            effectiveCapabilities.remove(.allowsTrashing)
        }
        if identifier == .rootContainer || identifier == .workingSet || identifier == .trashContainer
            || ["masterkey.cryptomator", "masterkey.bkup", "vault.cryptomator", "dirid.c9r"].contains(filename.lowercased()) {
            effectiveCapabilities.subtract([.allowsDeleting, .allowsTrashing])
        }
        if !isTrashPresentation && !contentType.conforms(to: .directory) && parentIdentifier != .trashContainer {
            effectiveCapabilities.insert(.allowsEvicting)
        }
        if #available(macOS 13.0, *) {
            effectiveCapabilities.remove(.allowsExcludingFromSync)
        }

        self.documentSize = documentSize.map { NSNumber(value: $0) }
        self.contentModificationDate = contentModificationDate
        self.creationDate = creationDate
        self.isEncrypted = isEncrypted
        self.remoteETag = remoteETag
        self.cacheManager = cacheManager
        self.syncManager = syncManager
        
        let resolvedId = resolvedFileId
        self.fileId = resolvedId
        let metadata: FileMetadata?
        let metadataAvailable: Bool
        do {
            metadata = try syncManager.getMetadataPersistent(fileId: resolvedId)
            metadataAvailable = true
        } catch {
            metadata = nil
            metadataAvailable = false
        }
        self.syncMetadata = metadata
        let directory = metadata?.isDirectory == true || contentType.conforms(to: .directory)
        let vault = cacheManager.vaultId ?? ""
        let ownMove:Bool
        do {
            if let metadata { ownMove=try syncManager.transferBlocksMutation(metadata) }
            else {ownMove=try syncManager.hasUnsettledMove(fileId:resolvedId)}
        } catch {ownMove=true}
        var readOnly = !metadataAvailable || ownMove
        var plainComponents = [filename]
        var currentParent = metadata?.parentId ?? parentIdentifier.rawValue
        var visited = Set<String>()
        while !currentParent.isEmpty && currentParent != "ROOT" && currentParent != "/" && visited.insert(currentParent).inserted {
            do {
                guard let parent=try syncManager.getMetadataPersistent(fileId:currentParent),parent.isDirectory else {
                    if try syncManager.hasUnsettledMove(fileId:currentParent){readOnly=true}
                    break
                }
                if try syncManager.transferBlocksMutation(parent,addingChild:true){readOnly=true}
                plainComponents.insert(parent.name,at:0)
                currentParent=parent.parentId
            } catch {readOnly=true;break}
        }
        // Only the root publishes the inherited policy. All descendants'
        // capabilities independently reflect the same lock and are refreshed
        // by acceptance/confirmation events, never permanently marked.
        var menuInfo: [AnyHashable: Any] = ownMove ? ["transferProtected.inherited":true] : [:]
        if readOnly {
            effectiveCapabilities.subtract([.allowsWriting,.allowsAddingSubItems,.allowsDeleting,.allowsTrashing,.allowsRenaming,.allowsReparenting])
        }
        let path = plainComponents.joined(separator: "/")
        let excluded = !isTrashPresentation && (filename.hasSuffix(".nosync") || metadata?.syncStatus == .localOnly || (!vault.isEmpty && (
            IgnoreRuleEngine.shared.shouldIgnore(path: path, name: filename, isDirectory: directory, vaultId: vault) ||
            IgnoreRuleEngine.shared.isUserExcluded(vaultId: vault, path: filename) ||
            IgnoreRuleEngine.shared.isUserExcluded(vaultId: vault, path: resolvedId) ||
            IgnoreRuleEngine.shared.isUserExcluded(vaultId: vault, path: path))))
        self.excludedFromSync = excluded
        let effectiveRetention = cacheManager.effectivePolicy(fileId: resolvedId)
        self.cachePolicy = effectiveRetention
        // The native content policy is authoritative on macOS 13+; keep
        // the legacy capability consistent for Finder UI consumers as well.
        // Inherited pins must not advertise eviction, but remain deletable.
        if effectiveRetention == .pinned {
            effectiveCapabilities.remove(.allowsEvicting)
        }
        self.capabilities = effectiveCapabilities
        let directPolicy = cacheManager.getCacheMetadata(fileId: resolvedId)
        let directPin = directPolicy?.policy == .pinned
        self.directPin = directPin
        let reserved = identifier == .rootContainer || identifier == .workingSet || identifier == .trashContainer ||
            [".clouddriveignore", "masterkey.cryptomator", "masterkey.bkup", "vault.cryptomator", "dirid.c9r"].contains(filename.lowercased())
        if isEncrypted && !reserved && !excluded && VaultTrashFeature.isEnabled(forVaultId: syncManager.vaultId,
            qualifiedEncryptedStorage: syncManager.getStorageClient()?.supportsProductionVaultTrash == true) {
            menuInfo["trash.recoverable"] = true
        }
        let retentionAllowed = !isTrashPresentation && metadataAvailable && metadata != nil && metadata?.syncStatus != .pendingDelete && !readOnly && !excluded && !reserved
        if retentionAllowed {
            menuInfo["retention.allowed"] = true
            menuInfo["retention.canPin"] = !directPin
            menuInfo["retention.canUnpin"] = directPin
        }
        self.snapshotLastUsedDate = directPolicy?.lastAccessedAt
        let localBytes = cacheManager.isCached(fileId: resolvedId) || metadata?.localPath.map { FileManager.default.fileExists(atPath: $0) } == true
        let currentRemoteETag = metadata == nil ? remoteETag : metadata?.remoteETag
        let verifiedRemoteBytes = !directory && cacheManager.hasVerifiedLocalCache(
            fileId: resolvedId, confirmedETag: currentRemoteETag, expectedSize: metadata?.size ?? documentSize ?? -1)
        // A dirty cache from an older generation is not the accepted edit.
        // Durable staging is authoritative when its exact metadata path and size agree.
        let stagedLocalEdit: Bool = {
            guard let metadata, metadata.localModifiedAt != nil,
                  let rawPath = metadata.localPath, !vault.isEmpty else { return false }
            let vaultRoot = CloudDrivePaths.vaultDirectory(for: vault)
            let stageRoot = vaultRoot.appendingPathComponent("pending_uploads").resolvingSymlinksInPath().standardizedFileURL.path
            let payloadRoot = vaultRoot.appendingPathComponent("Payloads").resolvingSymlinksInPath().standardizedFileURL.path
            let staged = URL(fileURLWithPath: rawPath).standardizedFileURL
            let parent = staged.deletingLastPathComponent().resolvingSymlinksInPath().path
            guard parent == stageRoot || parent == payloadRoot,
                  let info = try? staged.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  info.isRegularFile == true, info.isSymbolicLink == false else { return false }
            if parent == payloadRoot {
                let name = staged.lastPathComponent
                guard name.count == 64, name.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else { return false }
            }
            // Presentation only: actual accepted reads verify bytes/hash under journal lease.
            return info.fileSize.map(Int64.init) == metadata.size
        }()
        let verifiedLocalEdit = stagedLocalEdit || (metadata?.localPath == cacheManager.localPath(for: resolvedId).path &&
            cacheManager.hasVerifiedLocalGeneration(fileId: resolvedId, expectedModifiedAt: metadata?.localModifiedAt,
                                                    expectedSize: metadata?.size ?? -1))
        let state = FileCloudState(metadata: metadata, remoteETag: currentRemoteETag, hasLocalBytes: localBytes, isDirectory: directory, isExcluded: excluded, metadataAvailable: metadataAvailable, hasVerifiedRemoteBytes: verifiedRemoteBytes, hasVerifiedLocalEditBytes: verifiedLocalEdit)
        self.cloudState = state
        self.ownLiveDownloadFraction = !excluded && !directory && metadataAvailable && !state.isMostRecentVersionDownloaded
            ? syncManager.activeDownloadFraction(fileId: resolvedId, stableId: identifier.rawValue) : nil
        // Legacy metadata remains pending during WAL transport. Only an exact
        // live attempt that still owns the durable accepted generation can add
        // an active upload indication; stale sending rows are not proof.
        self.activeOwnUpload = !excluded && !directory &&
            metadata.map { syncManager.isCurrentUploadActiveForPresentation(metadata: $0, stableId: identifier.rawValue) } == true
        // The custom action edits a versioned, root-anchored rule in an
        // encrypted library. A global rule is not a per-file toggle. Do not
        // advertise the action on stale/locked/virtual or busy presentations.
        // Repeat all checks on execution: Finder can retain stale menu state.
        if isEncrypted && !reserved && !isTrashPresentation && !directory &&
            !readOnly && !vault.isEmpty && effectiveCapabilities.contains(.allowsWriting) &&
            (currentParent == "ROOT" || currentParent == "/"),
            let metadata, metadata.name == filename,
            [.cloudOnly, .synced, .localOnly].contains(metadata.syncStatus),
            IgnoreRuleEngine.exactFileRule(path: path) != nil,
            !state.isUploading && !state.isDownloading && !state.hasUploadError && !state.hasDownloadError &&
            !activeOwnUpload && ownLiveDownloadFraction == nil &&
            !syncManager.hasPendingOperation(fileId: resolvedId) &&
            !syncManager.hasUnresolvedWALOperation(objectIds: [resolvedId]) {
            let engine = IgnoreRuleEngine.shared
            let exact = engine.hasExactFileExclusion(vaultId: vault, path: path)
            if !excluded && !exact && metadata.syncStatus != .localOnly {
                menuInfo["ignore.canExclude"] = true
            } else if !filename.hasSuffix(".nosync") &&
                !engine.isUserExcluded(vaultId: vault, path: filename) &&
                !engine.isUserExcluded(vaultId: vault, path: resolvedId) &&
                !engine.isUserExcluded(vaultId: vault, path: path) &&
                (exact || metadata.syncStatus == .localOnly) &&
                !engine.wouldIgnoreAfterRemovingExactFileRule(path: path, name: filename, vaultId: vault) {
                // Local-only after an interrupted resume may still need to
                // submit its accepted bytes even when the exact line is gone.
                if metadata.syncStatus != .localOnly || (verifiedLocalEdit && metadata.remotePath?.isEmpty == false) {
                    menuInfo["ignore.canResume"] = true
                }
            }
        }
        self.userInfo = menuInfo.isEmpty ? nil : menuInfo
        // A folder's MKCOL receipt is not proof that its accepted descendants
        // have reached the cloud. Only use this directory's durable parent-id
        // subtree; never the vault-wide queue or a path-prefix heuristic.
        let descendantState: (pending: Bool, uploading: Bool, failed: Bool)
        if directory && !excluded && metadataAvailable && identifier != .rootContainer &&
            identifier != .workingSet && identifier != .trashContainer {
            descendantState = (try? syncManager.descendantUploadStatePersistent(forDirectoryId: resolvedId))
                ?? (false, false, true)
        } else {
            descendantState = (false, false, false)
        }
        self.descendantUploadState = descendantState
        self.descendantDownloadState = directory && !excluded && metadataAvailable && identifier != .rootContainer && identifier != .workingSet && identifier != .trashContainer
            ? syncManager.descendantDownloadPresentation(forDirectoryId: resolvedId) : (false, 0)
        let cleanEncryptedDirectory = directory && isEncrypted && metadataAvailable && !excluded
            && (metadata == nil || metadata?.syncStatus == .synced || metadata?.syncStatus == .cloudOnly)
        let versionString = cleanEncryptedDirectory
            ? ContentRevision.encryptedDirectoryNamespaceToken(stableId: identifier.rawValue, parentId: parentIdentifier.rawValue, name: filename)
            : ContentRevision.token(metadata: metadata, remoteETag: remoteETag, modifiedAt: contentModificationDate, size: documentSize)
        let versionData = Data(versionString.utf8)
        // Status-only changes must refresh Finder without invalidating content.
        // Preserve the exact previous v5 presentation formula for safe legacy
        // namespace admission; the old timestamp alone is never proof.
        let suffix = (readOnly ? ":readOnly" : "") + ":\(metadata?.syncStatus.rawValue ?? "remote"):\(state.isUploaded):\(state.isUploading):\(state.hasUploadError):\(state.isDownloaded):\(state.isDownloading):\(state.hasDownloadError):\(state.isMostRecentVersionDownloaded):\(excluded):\(self.cachePolicy.rawValue):\(state.downloadProgress)"
        self.metadataRevisionSuffix = suffix
        // Keep the established metadata/content version for unaffected items;
        // publish aggregate changes as metadata-only so hydration isn't restarted.
        let descendantSuffix = descendantState.pending || descendantState.uploading || descendantState.failed
            ? ":descendants:\(descendantState.pending):\(descendantState.uploading):\(descendantState.failed)" : ""
        let activeUploadSuffix = activeOwnUpload && !state.isUploading ? ":activeUpload" : ""
        let metadataVersionString = "v5:\(parentIdentifier.rawValue):\(filename):\(versionString)" + suffix + descendantSuffix + activeUploadSuffix + (descendantDownloadState.active ? ":descendantDownload" : "") + (ownLiveDownloadFraction != nil && !state.isDownloading ? ":activeRangeDownload" : "") + (directPin ? ":directPin" : "") + (menuInfo["trash.recoverable"] != nil ? ":recoverableTrash" : "") + (isTrashPresentation ? ":trashProjectionPurge2" : "") + (menuInfo["ignore.canExclude"] != nil ? ":ignoreCanExclude" : "") + (menuInfo["ignore.canResume"] != nil ? ":ignoreCanResume" : "")
        let metadataVersionData = Data(SHA256.hash(data: Data(metadataVersionString.utf8)))
        // Do not replace the directory content version with a namespace token
        // in direct mode: DELETE must keep its existing version protection.
        let versionlessDirectDirectory = directory && !isEncrypted && metadataAvailable && !excluded
            && (metadata == nil || metadata?.syncStatus == .synced || metadata?.syncStatus == .cloudOnly)
            && [metadata?.remoteETag, remoteETag, metadata?.etag].compactMap { $0 }.allSatisfy { $0.isEmpty }
        let finalMetadataVersion = versionlessDirectDirectory
            ? ContentRevision.directDirectoryMetadataVersion(proof: ContentRevision.directDirectoryRelocationProof(
                stableId: identifier.rawValue, parentId: parentIdentifier.rawValue, name: filename), presentation: metadataVersionData)
            : metadataVersionData
        self.itemVersion = NSFileProviderItemVersion(contentVersion: versionData, metadataVersion: finalMetadataVersion)

        super.init()
    }
    
    /// A Finder task may have captured a pre-upgrade provisional timestamp.
    /// Admit only a pure relocation and only if its *metadata* component
    /// exactly matches this current authenticated identity, name and parent.
    func matchesLegacyEncryptedDirectoryRelocation(_ version: NSFileProviderItemVersion) -> Bool {
        guard isEncrypted, contentType.conforms(to: .directory) || syncMetadata?.isDirectory == true,
              !excludedFromSync, cloudState.isUploaded,
              syncMetadata == nil || syncMetadata?.syncStatus == .synced || syncMetadata?.syncStatus == .cloudOnly,
              ContentRevision.isLegacyUnverifiedDirectoryToken(version.contentVersion),
              let legacy = String(data: version.contentVersion, encoding: .utf8) else { return false }
        let presentation = "v5:\(parentItemIdentifier.rawValue):\(filename):\(legacy)" + metadataRevisionSuffix
        return version.metadataVersion == Data(SHA256.hash(data: Data(presentation.utf8)))
    }

    /// Only ordinary versionless directories may use the independent namespace
    /// proof. A historical v5 token must still reproduce the exact clean
    /// presentation; a timestamp alone is never authorization.
    func matchesDirectDirectoryRelocation(_ version: NSFileProviderItemVersion) -> Bool {
        guard !isEncrypted, contentType.conforms(to: .directory), !excludedFromSync, isUploaded,
              syncMetadata == nil || syncMetadata?.syncStatus == .synced || syncMetadata?.syncStatus == .cloudOnly,
              [syncMetadata?.remoteETag, remoteETag, syncMetadata?.etag].compactMap({ $0 }).allSatisfy({ $0.isEmpty }),
              ContentRevision.isLegacyUnverifiedDirectoryToken(version.contentVersion),
              let legacy = String(data: version.contentVersion, encoding: .utf8) else { return false }
        let proof = ContentRevision.directDirectoryRelocationProof(stableId: itemIdentifier.rawValue,
            parentId: parentItemIdentifier.rawValue, name: filename)
        if ContentRevision.matchesDirectDirectoryRelocationProof(version.metadataVersion, proof: proof) { return true }
        let presentation = "v5:\(parentItemIdentifier.rawValue):\(filename):\(legacy)" + metadataRevisionSuffix
        return version.metadataVersion == Data(SHA256.hash(data: Data(presentation.utf8)))
    }

    convenience init(vfsItem: VirtualFileItem,
                     isEncrypted: Bool = false,
                     cacheManager: CacheManager = .shared,
                     syncManager: SyncManager = .shared,
                     itemIdentifier: NSFileProviderItemIdentifier,
                     parentItemIdentifier: NSFileProviderItemIdentifier,
                     trashPresentation: VaultTrashPresentation? = nil) {
        let identifier = itemIdentifier
        let parentIdentifier = parentItemIdentifier
        
        var capabilities: NSFileProviderItemCapabilities = [.allowsReading, .allowsDeleting, .allowsRenaming, .allowsReparenting]
        
        if #available(macOS 13.0, *) {
            capabilities.remove(.allowsExcludingFromSync)
        }
        
        if vfsItem.isDirectory {
            capabilities.insert(.allowsAddingSubItems)
            capabilities.insert(.allowsContentEnumerating)
        } else {
            capabilities.insert(.allowsWriting)
            capabilities.insert(.allowsEvicting)
        }
        
        if let trashPresentation {
            // Finder recursively preflights POSIX write and delete permissions
            // on every child before invoking deleteItem for a trashed directory.
            // The managed-area mutation routes still reject normal writes and
            // creation. Only exact permanent deletion and top-level restore
            // are admitted by the dedicated Trash operations.
            capabilities = [.allowsReading, .allowsWriting, .allowsDeleting]
            if trashPresentation.isTopLevel { capabilities.insert(.allowsReparenting) }
            if vfsItem.isDirectory { capabilities.insert(.allowsContentEnumerating) }
        }
        let displayName = trashPresentation.flatMap { $0.isTopLevel ? $0.intent.record.originalName : nil } ?? vfsItem.name
        let ext = (displayName as NSString).pathExtension
        let contentType: UTType
        if vfsItem.isDirectory {
            // Preserve existing package presentation compatibility. Do not
            // expand suffix-based recognition until opaque package snapshot
            // upload/download has its own durable transaction protocol.
            if !ext.isEmpty, let packageType = UTType(filenameExtension: ext), packageType.conforms(to: .package) {
                contentType = packageType
            } else {
                contentType = .folder
            }
        } else {
            if !ext.isEmpty, let utType = UTType(filenameExtension: ext) {
                contentType = utType
            } else {
                contentType = .data
            }
        }
        
        self.init(
            identifier: identifier,
            parentIdentifier: parentIdentifier,
            filename: displayName,
            contentType: contentType,
            capabilities: capabilities,
            documentSize: vfsItem.isDirectory ? nil : vfsItem.size,
            contentModificationDate: vfsItem.modifiedAt,
            creationDate: vfsItem.modifiedAt,
            isEncrypted: isEncrypted,
            remoteETag: vfsItem.etag,
            cacheManager: cacheManager,
            syncManager: syncManager,
            resolvedFileId: vfsItem.id,
            isTrashPresentation: trashPresentation != nil
        )
    }
    
    @available(macOS 13.0, *)
    var contentPolicy: NSFileProviderContentPolicy {
        if directPin { return .downloadEagerlyAndKeepDownloaded }
        if itemIdentifier == .rootContainer { return .downloadLazily }
        // The OS inherits the nearest directory policy. A descendant's
        // inherited pin must never be advertised as an independent pin.
        return .inherited
    }
}

// MARK: - NSFileProviderItemDecorating
extension FileProviderItem {
    
    /// Indicates whether the item is encrypted (either from encrypted vault or ciphertext file format)
    var isEncryptedItem: Bool {
        guard itemIdentifier != .rootContainer else {
            return false
        }
        return isEncrypted
            || filename.hasSuffix(".c9r")
            || filename.hasSuffix(".c9s")
            || filename.hasSuffix(".cryptomator")
            || filename == "vault.cryptomator"
            || filename == "masterkey.cryptomator"
            || filename == "dirid.c9r"
    }
    
    /// Indicates whether the item is fully synced between local and cloud
    var isSynced: Bool {
        itemIdentifier != .rootContainer && !cloudState.isPending && !isUploading && !isDownloading && isUploaded && isMostRecentVersionDownloaded && !isExcludedFromSync
    }

    var decorations: [NSFileProviderItemDecorationIdentifier]? {
        guard itemIdentifier != .rootContainer else {
            return nil
        }
        
        var result: [NSFileProviderItemDecorationIdentifier] = []
        
        // 0. 排除同步状态：展示排除角标
        if isExcludedFromSync {
            result.append(NSFileProviderItemDecorationIdentifier("com.clouddrive.decoration.excluded"))
        }
        
        // 1. 同步错误与冲突状态：展示警告角标
        if syncMetadata?.syncStatus == .error || syncMetadata?.syncStatus == .conflict || descendantUploadState.failed {
            result.append(NSFileProviderItemDecorationIdentifier("com.clouddrive.decoration.warning"))
        } else if !isExcludedFromSync && ((!activeOwnUpload && (syncMetadata?.syncStatus == .pendingUpload ||
                                        syncMetadata?.syncStatus == .partialUpload)) || (descendantUploadState.pending && !descendantUploadState.uploading)) {
            // An accepted descendant waiting for upload is also pending at its folder.
            result.append(NSFileProviderItemDecorationIdentifier("com.clouddrive.decoration.pending"))
        }
        
        // 2. 固定状态（用户显式设置“始终保留在此设备上”）
        if cachePolicy == .pinned {
            result.append(NSFileProviderItemDecorationIdentifier("com.clouddrive.decoration.pinned"))
        }
        
        // 参考原生 iCloud 体验规范：
        // 1. 锁图标（locked）：全部去除，避免视觉噪点（整个保险库为全量透明加密）。
        // 2. 已同步本地文件：无任何角标，呈现 macOS 原生纯净图标质感。
        // 3. 复制型扩展的原生下载图标由系统根据实际交付的内容管理，私有缓存仅供内部判断。
        // 4. 正在上传/下载文件：由 NSProgress 驱动呈现动态饼图进度圈。
        
        return result.isEmpty ? nil : result
    }
}