import Foundation
import FileProvider
import UniformTypeIdentifiers
import SQLite3
import CloudDriveCore
import CloudDriveCache
import CloudDriveSupport
@testable import CloudDriveSystem
@testable import CloudDriveFileProvider

// MARK: - REQ001-C.3.1 dataless 占位生成 — 静态/交叉引用/手动断言锚点注记
// 以下静态断言由 gatekeeper 独立 grep 跑（D.6.1.2 T-13/14 先例），此处仅登记锚点不内联判定：
// - T-2（静态）：Sources/CloudDriveFileProvider/Items/FileProviderItem.swift:262 注释含
//   "由 isDownloaded == false 驱动 macOS 自动呈现 iCloud 云朵下载图标" → ☁️ 原生渲染机制锚点。
// - T-4（静态）：枚举落库 cloudOnly 行不经 cacheFile 写入（EncryptedVFSProvider:1039 /
//   DirectMappingVFSProvider:1039 只写 sync_items，无 cacheFile 调用）→ 缓存目录无 payload。
// - T-5（交叉引用，非本任务重测）：G-A.1 第三要素"点击打开后转为下载态"由 C.3.2 ✅ FileOpenSyncStatus
//   套件 T-11×3 真实持久化序列（cloudOnly→downloading→synced）承载，C.3.1 不吞并下载链。
// - T-8（静态）：Sources/CloudDriveFileProvider/ 无对 cloudOnly 文件主动调
//   cacheFile/downloadFile/downloadConflictContent 的 eager 路径（仅 FetchContents:95 /
//   FetchPartialContents 用户触发合法缺失面）→ 无 eager 下载路径。
// - T-9（手动，挂 H-03 窗口，G-H.2 不翻转）：真机挂载后观察未点击文件无后台下载活动（AD-31 口径）。

private enum PresentationFailure: Error { case assertion(String) }

private final class PresentationItemObserver: NSObject, NSFileProviderEnumerationObserver {
    private let completed = DispatchSemaphore(value: 0)
    private var recordedItems: [[NSFileProviderItem]] = []
    private var recordedErrors: [Error] = []
    private var successfulFinishes = 0

    func didEnumerate(_ updatedItems: [NSFileProviderItem]) {
        recordedItems.append(updatedItems)
    }

    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        successfulFinishes += 1
        completed.signal()
    }

    func finishEnumeratingWithError(_ error: Error) {
        recordedErrors.append(error)
        completed.signal()
    }

    func wait() -> (items: [[NSFileProviderItem]], errors: [Error], successfulFinishes: Int)? {
        guard completed.wait(timeout: .now() + 15) == .success else { return nil }
        return (recordedItems, recordedErrors, successfulFinishes)
    }
}

private final class PresentationChangeObserver: NSObject, NSFileProviderChangeObserver {
    private let lock = NSLock()
    private let completed = DispatchSemaphore(value: 0)
    private var recordedUpdates: [[NSFileProviderItem]] = []
    private var recordedDeletions: [[NSFileProviderItemIdentifier]] = []
    private var recordedAnchors: [NSFileProviderSyncAnchor] = []
    private var recordedErrors: [Error] = []

    func didUpdate(_ changedItems: [NSFileProviderItem]) {
        lock.withLock { recordedUpdates.append(changedItems) }
    }

    func didDeleteItems(withIdentifiers deletedItemIdentifiers: [NSFileProviderItemIdentifier]) {
        lock.withLock { recordedDeletions.append(deletedItemIdentifiers) }
    }

    func finishEnumeratingChanges(upTo anchor: NSFileProviderSyncAnchor, moreComing: Bool) {
        lock.withLock { recordedAnchors.append(anchor) }
        completed.signal()
    }

    func finishEnumeratingWithError(_ error: Error) {
        lock.withLock { recordedErrors.append(error) }
        completed.signal()
    }

    func wait() -> (updates: [[NSFileProviderItem]], deletions: [[NSFileProviderItemIdentifier]],
                    anchors: [NSFileProviderSyncAnchor], errors: [Error])? {
        guard completed.wait(timeout: .now() + 15) == .success else { return nil }
        return lock.withLock { (recordedUpdates, recordedDeletions, recordedAnchors, recordedErrors) }
    }
}

func runFileProviderPresentationRegressionTests() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("fp-presentation-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let id = "/state-" + UUID().uuidString
    let sync = SyncManager(service: SyncService(metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("sync.db")), queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.db")), automaticallyProcessesQueue: false, notifiesFileProvider: false))
    let cache = CacheManager(service: CacheService(storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("files")), metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("cache.db")), notifier: CacheNotificationService(vaultId: "presentation"), vaultId: "presentation", syncManager: sync, maximumCacheSize: 1024 * 1024))
    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw PresentationFailure.assertion(message) }
    }
    func item() -> FileProviderItem {
        FileProviderItem(identifier: NSFileProviderItemIdentifier(id), parentIdentifier: .rootContainer, filename: String(repeating: "long-name", count: 30), contentType: .data, capabilities: [.allowsReading, .allowsWriting], documentSize: 4, cacheManager: cache, syncManager: sync, resolvedFileId: id)
    }
    do {
        let moving = UUID().uuidString
        let nested = UUID().uuidString
        func folder(_ id: String, _ parent: String, _ status: SyncStatus) throws {
            try sync.updateMetadataPersistent(FileMetadata(fileId: id, name: id, parentId: parent, isDirectory: true, syncStatus: status))
        }
        try folder(moving, "ROOT", .pendingMove)
        try folder(nested, moving, .synced)
        try sync.updateMetadataPersistent(FileMetadata(fileId: id, name: "leaf", parentId: nested, isDirectory: false, syncStatus: .synced))
        func directoryItem(_ directoryID: String, _ parent: String) -> FileProviderItem {
            FileProviderItem(identifier: NSFileProviderItemIdentifier(directoryID), parentIdentifier: NSFileProviderItemIdentifier(parent), filename: directoryID, contentType: .folder, capabilities: [.allowsReading, .allowsContentEnumerating, .allowsAddingSubItems, .allowsRenaming, .allowsDeleting, .allowsReparenting], cacheManager: cache, syncManager: sync, resolvedFileId: directoryID)
        }
        let lockedRoot = directoryItem(moving, "ROOT")
        let lockedDirectory = directoryItem(nested, moving)
        for protected in [lockedRoot, lockedDirectory] {
            try require(protected.capabilities.contains(.allowsReading) && protected.capabilities.contains(.allowsContentEnumerating) && !protected.capabilities.contains(.allowsAddingSubItems), "A pending directory move must retain browsing but revoke adding children at every protected directory")
        }
        let locked = item()
        try require(locked.userInfo == nil, "A descendant must not persist its ancestor lock")
        try require(locked.capabilities.contains(.allowsReading) && !locked.capabilities.contains(.allowsWriting), "Moving ancestor must protect a readable grandchild")
        do {
            try sync.requireTransferWritable(nested, addingChild: true)
            throw CocoaError(.fileWriteUnknown)
        } catch CocoaError.fileWriteNoPermission {}
        let sibling = UUID().uuidString
        try folder(sibling, "ROOT", .synced)
        try sync.requireTransferWritable(sibling, addingChild: true)
        try folder(moving, "ROOT", .synced)
        try require(directoryItem(moving, "ROOT").capabilities.contains(.allowsAddingSubItems) && directoryItem(nested, moving).capabilities.contains(.allowsAddingSubItems), "Confirmed directory move must restore adding children")
        try sync.requireTransferWritable(id)
        let unlocked = item()
        try require(unlocked.capabilities.contains(.allowsWriting) && unlocked.itemVersion.metadataVersion != locked.itemVersion.metadataVersion, "Confirmation must refresh descendant permissions")
        sync.removeMetadata(fileId: id)
    }
    // Folder upload presentation is the exact accepted descendant aggregate, not
    // a receipt for MKCOL alone, a path prefix match, or other vault activity.
    do {
        let tree = "/aggregate-" + UUID().uuidString
        let nested = "nested-" + UUID().uuidString
        let sibling = tree + "-sibling"
        let child = "child-" + UUID().uuidString
        let unrelated = tree + "/misleading-prefix"
        for (id, parent) in [(tree, "ROOT"), (nested, tree), (sibling, "ROOT")] {
            try sync.updateMetadataPersistent(FileMetadata(fileId: id, name: id, parentId: parent, isDirectory: true, syncStatus: .synced))
        }
        func folder(_ id: String, _ parent: String) -> FileProviderItem {
            FileProviderItem(identifier: NSFileProviderItemIdentifier(id), parentIdentifier: NSFileProviderItemIdentifier(parent), filename: id, contentType: .folder, capabilities: [.allowsReading, .allowsContentEnumerating], isEncrypted: true, cacheManager: cache, syncManager: sync, resolvedFileId: id)
        }
        var metadata = FileMetadata(fileId: child, name: "leaf.txt", parentId: nested, isDirectory: false, syncStatus: .cloudOnly, remoteETag: "remote")
        try sync.updateMetadataPersistent(metadata)
        try sync.updateMetadataPersistent(FileMetadata(fileId: unrelated, name: "unrelated", parentId: sibling, isDirectory: false, syncStatus: .pendingUpload))
        let clean = folder(tree, "ROOT")
        try require(clean.isUploaded && !clean.isUploading && clean.isDownloaded, "Unrelated pending file with same path prefix must not affect this folder")
        metadata.syncStatus = .pendingUpload
        try sync.updateMetadataPersistent(metadata)
        let pending = folder(tree, "ROOT")
        try require(!pending.isUploaded && !pending.isUploading && pending.decorations?.contains(NSFileProviderItemDecorationIdentifier("com.clouddrive.decoration.pending")) == true, "Nested queued copy must be visible at its outer folder")
        try require(!folder(nested, tree).isUploaded && clean.isUploaded, "Aggregate state must follow exact ancestors and preserve immutable snapshots")
        metadata.syncStatus = .uploading
        try sync.updateMetadataPersistent(metadata)
        let active = folder(tree, "ROOT")
        try require(!active.isUploaded && active.isUploading && !folder(sibling, "ROOT").isUploading, "Only actual uploading descendants make their folders active")
        try require(active.itemVersion.contentVersion == clean.itemVersion.contentVersion &&
                    active.itemVersion.metadataVersion != pending.itemVersion.metadataVersion, "Aggregate state changes must invalidate metadata only")
        metadata.syncStatus = .error
        metadata.localModifiedAt = Date()
        try sync.updateMetadataPersistent(metadata)
        let failed = folder(tree, "ROOT")
        try require(!failed.isUploaded && failed.uploadingError != nil, "A failed descendant upload must remain visibly incomplete")
        metadata.localModifiedAt = nil
        metadata.syncStatus = .downloading
        try sync.updateMetadataPersistent(metadata)
        let downloading = folder(tree, "ROOT")
        try require(downloading.isUploaded && !downloading.isUploading && downloading.uploadingError == nil, "A child's download must not masquerade as a folder upload")
        metadata.syncStatus = .synced
        try sync.updateMetadataPersistent(metadata)
        let complete = folder(tree, "ROOT")
        try require(complete.isUploaded && !complete.isUploading &&
                    complete.itemVersion.metadataVersion == clean.itemVersion.metadataVersion, "All accepted descendants confirmed must restore original folder presentation")
        [child, unrelated, nested, tree, sibling].forEach { sync.removeMetadata(fileId: $0) }
    }

    // Native retention menu is driven by explicit pin intent, not the
    // effective inherited state. Test the exact predicates delivered to Finder.
    do {
        let folderID = "pin-folder-" + UUID().uuidString, leafID = "pin-leaf-" + UUID().uuidString
        try sync.updateMetadataPersistent(FileMetadata(fileId: folderID, name: folderID, parentId: "ROOT", isDirectory: true, syncStatus: .synced))
        try sync.updateMetadataPersistent(FileMetadata(fileId: leafID, name: leafID, parentId: folderID, isDirectory: false, syncStatus: .cloudOnly, size: 11))
        defer { cache.unpinFile(fileId: leafID); cache.unpinFile(fileId: folderID); sync.removeMetadata(fileId: leafID); sync.removeMetadata(fileId: folderID) }
        func snapshot(_ fileID: String, _ directory: Bool) -> FileProviderItem {
            FileProviderItem(identifier: NSFileProviderItemIdentifier(fileID), parentIdentifier: directory ? .rootContainer : NSFileProviderItemIdentifier(folderID),
                filename: fileID, contentType: directory ? .folder : .data, capabilities: [.allowsReading, .allowsDeleting], documentSize: directory ? nil : 11,
                cacheManager: cache, syncManager: sync, resolvedFileId: fileID)
        }
        let repo = URL(fileURLWithPath: #file).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: repo.appendingPathComponent("Sources/CloudDriveFileProvider/Info.plist")), format: nil) as? [String: Any]
        let actions = ((plist?["NSExtension"] as? [String: Any])?["NSExtensionFileProviderActions"] as? [[String: Any]]) ?? []
        func visible(_ action: String, _ items: [FileProviderItem]) -> Bool {
            guard let rule = actions.first(where: { $0["NSExtensionFileProviderActionIdentifier"] as? String == "net.aabg.CloudDrive.action." + action })?["NSExtensionFileProviderActionActivationRule"] as? String else { return false }
            return NSPredicate(format: rule).evaluate(with: ["fileproviderItems": items])
        }
        let before = snapshot(leafID, false)
        try require(visible("pin", [before]) && !visible("unpin", [before]) && before.contentPolicy == .inherited, "Cloud-only regular file exposes pin only")
        cache.pinFile(fileId: folderID)
        let parent = snapshot(folderID, true), inherited = snapshot(leafID, false)
        try require(parent.contentPolicy == .downloadEagerlyAndKeepDownloaded && visible("unpin", [parent]) && !visible("pin", [parent]), "Direct folder pin exposes unpin")
        try require(before.capabilities.contains(.allowsEvicting) && !inherited.capabilities.contains(.allowsEvicting)
                    && !parent.capabilities.contains(.allowsEvicting) && inherited.capabilities.contains(.allowsTrashing)
                    && parent.capabilities.contains(.allowsDeleting), "Inherited and direct folder retention forbid eviction without forbidding trash or deletion")
        try require(inherited.contentPolicy == .inherited && inherited.decorations?.contains(NSFileProviderItemDecorationIdentifier("com.clouddrive.decoration.pinned")) == true && visible("pin", [inherited]) && !visible("unpin", [inherited]), "Descendant inherits pin but is not independently unpinnable")
        cache.pinFile(fileId: leafID)
        let direct = snapshot(leafID, false)
        try require(direct.contentPolicy == .downloadEagerlyAndKeepDownloaded && visible("unpin", [direct]) && !visible("pin", [direct]) && direct.itemVersion.metadataVersion != inherited.itemVersion.metadataVersion && direct.itemVersion.contentVersion == inherited.itemVersion.contentVersion, "Independent child pin changes presentation only")
        try require(!direct.capabilities.contains(.allowsEvicting) && direct.capabilities.contains(.allowsTrashing), "Direct leaf retention forbids eviction but allows trash")
        cache.unpinFile(fileId: folderID)
        try require(snapshot(leafID, false).contentPolicy == .downloadEagerlyAndKeepDownloaded, "Cancelling parent's pin preserves independent child pin")
        cache.unpinFile(fileId: leafID)
        let after = snapshot(leafID, false)
        try require(after.contentPolicy == .inherited && visible("pin", [after]) && !visible("unpin", [after]) && after.decorations?.contains(NSFileProviderItemDecorationIdentifier("com.clouddrive.decoration.pinned")) != true, "Cancelling the final direct pin restores inherited lazy policy without eviction")
        try require(after.capabilities.contains(.allowsEvicting) && after.capabilities.contains(.allowsTrashing), "Unpin restores native eviction without changing trash")
        let virtualRoot = FileProviderItem(identifier: .rootContainer, parentIdentifier: .rootContainer, filename: "ROOT", contentType: .folder, capabilities: [.allowsReading], cacheManager: cache, syncManager: sync, resolvedFileId: "ROOT")
        try require(virtualRoot.contentPolicy == .downloadLazily && !visible("pin", [virtualRoot]) && !visible("unpin", [direct, virtualRoot]), "Virtual roots and mixed unsupported selections cannot expose retention actions")
    }

    // Production FileProvider presentation: a directory observation timestamp
    // can change after a child upload, without changing its namespace owner.
    do {
        let vault = "plain-directory-relocation-" + UUID().uuidString
        let scoped = SyncManager(service: SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("direct-relocation-meta.db")),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("direct-relocation-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false))
        try scoped.updateMetadataPersistent(FileMetadata(fileId: "/folder", name: "folder", parentId: "ROOT", isDirectory: true, syncStatus: .synced))
        func directory(stable: String = "stable-direct-A", parent: String = "parent-A", name: String = "folder", date: TimeInterval, encrypted: Bool = false, etag: String? = nil) -> FileProviderItem {
            FileProviderItem(identifier: NSFileProviderItemIdentifier(stable), parentIdentifier: NSFileProviderItemIdentifier(parent),
                filename: name, contentType: .folder, capabilities: [.allowsReading,.allowsRenaming,.allowsReparenting],
                documentSize: 0, contentModificationDate: Date(timeIntervalSince1970: date), isEncrypted: encrypted,
                remoteETag: etag, cacheManager: cache, syncManager: scoped, resolvedFileId: "/folder")
        }
        let before = directory(date: 100)
        let after = directory(date: 101)
        try require(before.itemVersion.contentVersion != after.itemVersion.contentVersion,
            "Direct observation content version remains strict for DELETE")
        try require(after.matchesDirectDirectoryRelocation(before.itemVersion),
            "Pure direct relocation survives a child change with exact stable namespace evidence")
        try require(!directory(stable: "stable-direct-B", date: 101).matchesDirectDirectoryRelocation(before.itemVersion) &&
            !directory(parent: "parent-B", date: 101).matchesDirectDirectoryRelocation(before.itemVersion) &&
            !directory(name: "renamed", date: 101).matchesDirectDirectoryRelocation(before.itemVersion),
            "Different identity, parent or name cannot use the direct relocation proof")
        try require(!directory(date: 101, encrypted: true).matchesDirectDirectoryRelocation(before.itemVersion) &&
            !directory(date: 101, etag: "\"strong-directory-revision\"").matchesDirectDirectoryRelocation(before.itemVersion),
            "Encrypted or strongly versioned directory cannot use weak direct proof")
        try scoped.updateMetadataPersistent(FileMetadata(fileId: "/folder", name: "folder", parentId: "ROOT", isDirectory: true, syncStatus: .pendingMove))
        try require(!directory(date: 101).matchesDirectDirectoryRelocation(before.itemVersion),
            "Unfinished directory move cannot use earlier namespace proof")
    }

    // A live download is descendant-scoped, byte-weighted and metadata-only.
    // Pending or stale transport snapshots must not decorate unrelated folders.
    do {
        let vault = "download-presentation-" + UUID().uuidString
        let scoped = SyncManager(service: SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("download-state.db")),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("download-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false))
        for (id, parent) in [("outer", "ROOT"), ("nested", "outer"), ("other", "ROOT")] {
            try scoped.updateMetadataPersistent(FileMetadata(fileId: id, name: id, parentId: parent, isDirectory: true, syncStatus: .synced))
        }
        try scoped.updateMetadataPersistent(FileMetadata(fileId: "leaf", name: "leaf.bin", parentId: "nested",
            isDirectory: false, syncStatus: .downloading, size: 1000))
        let token = FileProviderSync.shared.registerStableItemIdentifierResolver(forVaultId: vault) { "stable-" + $0 }
        defer { FileProviderSync.shared.unregisterStableItemIdentifierResolver(forVaultId: vault, token: token) }
        let publisher = FileProgressPublisher.shared
        defer { publisher.cancelTransfers(for: vault) }
        func folder(_ id: String, _ parent: String) -> FileProviderItem {
            FileProviderItem(identifier: NSFileProviderItemIdentifier("stable-" + id),
                parentIdentifier: NSFileProviderItemIdentifier(parent), filename: id, contentType: .folder,
                capabilities: [.allowsReading, .allowsContentEnumerating], cacheManager: cache,
                syncManager: scoped, resolvedFileId: id)
        }
        try scoped.recordEnumeratedItems([
            VirtualFileItem(id: "outer", name: "outer", isDirectory: true, size: 0, modifiedAt: Date(), parentId: "ROOT", syncStatus: .synced),
            VirtualFileItem(id: "nested", name: "nested", isDirectory: true, size: 0, modifiedAt: Date(), parentId: "outer", syncStatus: .synced),
            VirtualFileItem(id: "leaf", name: "leaf.bin", isDirectory: false, size: 1000, modifiedAt: Date(), parentId: "nested", syncStatus: .cloudOnly)
        ])
        let startRevision = scoped.currentChangeLogRevision()!
        let emitted = try scoped.recordFinderPresentationChanges(objectIds: ["outer", "nested", "leaf", "absent"])
        let batch = try scoped.changeLogChanges(container: SyncChangeLogFeed.workingSetContainerSentinel,
            from: SyncChangeLogFeed.makeAnchorData(startRevision))
        try require(emitted == 3 && Set(batch.updated) == ["outer", "nested", "leaf"] && batch.deleted.isEmpty,
            "Live transition emits exact existing presentation events and never creates missing objects")
        try require(try scoped.getMetadataPersistent(fileId: "leaf")?.syncStatus == .downloading,
            "Presentation feed update must not mutate accepted metadata")
        let baseline = folder("outer", "ROOT")
        publisher.startProgress(fileId: "download-foreign-owner", fileName: "leaf.bin", vaultId: vault,
            totalBytes: 1000, kind: .downloading, sourceFileId: "leaf", stableId: "retired", publishNative: false)
        try require(!folder("outer", "ROOT").isDownloading, "Stale native download attempt must not decorate a new owner")
        publisher.startProgress(fileId: "current-download", fileName: "leaf.bin", vaultId: vault,
            totalBytes: 1000, kind: .downloading, sourceFileId: "leaf", stableId: "stable-leaf", publishNative: false)
        publisher.updateProgress(fileId: "current-download", completedBytes: 400)
        let outer = folder("outer", "ROOT")
        try require(outer.isDownloading && outer.downloadProgress == 0.4 && !outer.isUploading && outer.isUploaded,
            "Outer directory shows actual descendant download fraction, not upload")
        try require(folder("nested", "outer").isDownloading && !folder("other", "ROOT").isDownloading,
            "Download state applies only to exact ancestor chain")
        try require(outer.itemVersion.contentVersion == baseline.itemVersion.contentVersion &&
            outer.itemVersion.metadataVersion != baseline.itemVersion.metadataVersion, "Download roll-up only changes metadata")
        publisher.finishProgress(fileId: "current-download")
        try require(!folder("outer", "ROOT").isDownloading, "Completed attempt clears download state without adopting stale owner")
        // A range read may leave the persistent state cloudOnly. The live
        // owner proves active progress and must not claim complete hydration.
        try scoped.updateMetadataPersistent(FileMetadata(fileId: "leaf", name: "leaf.bin", parentId: "nested",
            isDirectory: false, syncStatus: .cloudOnly, size: 1000))
        func leaf() -> FileProviderItem {
            FileProviderItem(identifier: NSFileProviderItemIdentifier("stable-leaf"), parentIdentifier: NSFileProviderItemIdentifier("stable-nested"),
                filename: "leaf.bin", contentType: .data, capabilities: [.allowsReading], documentSize: 1000,
                cacheManager: cache, syncManager: scoped, resolvedFileId: "leaf")
        }
        let cloudBaseline = leaf()
        publisher.startProgress(fileId: "current-range", fileName: "leaf.bin", vaultId: vault,
            totalBytes: 100, kind: .downloading, sourceFileId: "leaf", stableId: "stable-leaf", publishNative: false)
        publisher.updateProgress(fileId: "current-range", completedBytes: 50)
        let partiallyReading = leaf()
        try require(partiallyReading.isDownloading && !partiallyReading.isDownloaded && partiallyReading.downloadProgress == 0.5,
            "Live range request is downloading but is not a full local file")
        try require(folder("outer", "ROOT").isDownloading && !folder("other", "ROOT").isDownloading,
            "Range reads roll up to exact ancestors only")
        try require(partiallyReading.itemVersion.contentVersion == cloudBaseline.itemVersion.contentVersion && partiallyReading.itemVersion.metadataVersion != cloudBaseline.itemVersion.metadataVersion,
            "Range progress changes presentation only")
        publisher.finishProgress(fileId: "current-range")
        try require(!leaf().isDownloading && !leaf().isDownloaded && !folder("outer", "ROOT").isDownloading,
            "Range completion neither claims hydration nor leaves an active indicator")
        let package = FileProviderItem(identifier: NSFileProviderItemIdentifier("stable-nested"), parentIdentifier: NSFileProviderItemIdentifier("stable-outer"), filename: "Sample.rtfd", contentType: .package,
            capabilities: [.allowsReading, .allowsAddingSubItems, .allowsContentEnumerating], cacheManager: cache, syncManager: scoped, resolvedFileId: "nested")
        try require(package.contentType.conforms(to: .package) && package.capabilities.contains(.allowsContentEnumerating) && !package.capabilities.contains(.allowsEvicting) && package.contentPolicy == .inherited,
            "A registered package represented by directory metadata uses structural directory capabilities and policy")
        let dotted = FileProviderItem(vfsItem: VirtualFileItem(id: "other", name: "Ordinary.txt", isDirectory: true, size: 0, modifiedAt: Date(), parentId: "ROOT"), cacheManager: cache, syncManager: scoped,
            itemIdentifier: NSFileProviderItemIdentifier("stable-other"), parentItemIdentifier: .rootContainer)
        try require(dotted.contentType == .folder, "A dotted directory with no registered package type stays an ordinary folder")

    }

    // FP-01: the production notification path must invalidate the actual nested parent,
    // not merely root/workingSet. Include an old parent to cover moves and deduplicate roots.
    let nestedParent = NSFileProviderItemIdentifier("nested-container-" + UUID().uuidString)
    let oldNestedParent = NSFileProviderItemIdentifier("old-nested-container-" + UUID().uuidString)
    let nestedContainers = FileProviderSync.enumeratorContainers(parentId: nestedParent.rawValue, oldParentId: oldNestedParent.rawValue)
    try require(Set(nestedContainers) == [.rootContainer, .workingSet, nestedParent, oldNestedParent] && nestedContainers.count == 4,
                "Nested completion must signal both current and old parent containers in addition to root and workingSet")
    let rootContainers = FileProviderSync.enumeratorContainers(parentId: "/", oldParentId: "ROOT")
    try require(rootContainers == [.rootContainer, .workingSet],
                "Root aliases must map to rootContainer without inventing ROOT or slash item identifiers")
    let unchangedContainers = FileProviderSync.enumeratorContainers(parentId: nestedParent.rawValue, oldParentId: nestedParent.rawValue)
    try require(Set(unchangedContainers) == [.rootContainer, .workingSet, nestedParent] && unchangedContainers.count == 3,
                "Same-container state transitions must signal the nested parent exactly once")
    let extensionVaultId = UUID().uuidString
    let extensionDomain = NSFileProviderDomain(
        identifier: NSFileProviderDomainIdentifier("vault-\(extensionVaultId)"),
        displayName: "FP-01"
    )
    FileProviderSync.shared.register(domain: extensionDomain)
    try require(FileProviderSync.shared.registeredDomain(forVaultId: extensionVaultId)?.identifier == extensionDomain.identifier,
                "Appex completion signaling must reuse the extension-owned domain instead of rediscovering domains")

    // FP-01 call-site anchors: failure badges and both sides of an appex move must use the same conversion path.
    let repositoryRoot = URL(fileURLWithPath: #file).deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func source(_ relativePath: String) throws -> String {
        try String(contentsOf: repositoryRoot.appendingPathComponent(relativePath), encoding: .utf8)
    }
    let walExecutionSource = try source("Sources/CloudDriveSync/SyncService+WALExecution.swift")
    let replaySource = try source("Sources/CloudDriveSync/SyncService+Replay.swift")
    let journalRecoverySource = try source("Sources/CloudDriveSync/SyncService+JournalRecovery.swift")
    try require(walExecutionSource.contains("try commitCompletedOperation(syncItem, result: result,")
                && journalRecoverySource.contains("notifyFileChanged(vaultId: targetVault, fileId: effectiveId,"),
                "WAL completion must notify the persisted parent through the shared durable finalizer")
    try require(replaySource.contains("?? (failureTargetId == nil ? nil : item.operation.parentId)")
                && replaySource.contains("fileId: failureTargetId, parentId: failedParentId"),
                "Legacy failure notification must target the accepted identity and use its persisted parent")
    try require(journalRecoverySource.contains("try walQueue.recordWALSuccess(operationId: wal.operationId, objectId: wal.objectId,")
                && journalRecoverySource.contains("try metadataStore.mutateMetadata(fileId: effectiveId) { metadata in")
                && !journalRecoverySource.contains("try? metadataStore.mutateMetadata(fileId: effectiveId)"),
                "Successful WAL metadata mirroring must report persistence failures instead of silently ignoring them")
    let reparentSource = try source("Sources/CloudDriveFileProvider/Operations/FileProviderExtension+ReparentItem.swift")
    let modifySource = try source("Sources/CloudDriveFileProvider/Operations/FileProviderExtension+ModifyItem.swift")
    let createDirectorySource = try source("Sources/CloudDriveFileProvider/Operations/FileProviderExtension+CreateDirectory.swift")
    try require(reparentSource.contains("fileId: vfsItem.id, parentId: vfsItem.parentId, oldParentId: originalVfsItem.parentId")
                && modifySource.contains("fileId: movedItem.id, parentId: movedItem.parentId, oldParentId: originalVfsItem.parentId"),
                "Appex move notifications must invalidate both new and old nested parent containers")
    try require(createDirectorySource.contains("fileId: vfsItem.id, parentId: vfsItem.parentId"),
                "Appex directory creation must invalidate its actual nested parent container")

    // 已提交业务后的 parent 映射只能产生稳定容器；失败时精确降级为 root+workingSet。
    let stableParent = NSFileProviderItemIdentifier("fp-post-commit-parent")
    let mappedContainers = FileProviderExtension.postCommitEnumeratorContainers(parentId: "internal-parent") { _ in stableParent }
    try require(mappedContainers == [stableParent], "Successful post-commit mapping must retain only the stable nested parent")
    let fallbackContainers = FileProviderExtension.postCommitEnumeratorContainers(parentId: "internal-parent") { _ in
        throw PresentationFailure.assertion("injected parent mapping failure")
    }
    try require(fallbackContainers == [.rootContainer, .workingSet],
                "Failed post-commit mapping must fall back to exactly rootContainer+workingSet without raw IDs")
    let deleteSource = try source("Sources/CloudDriveFileProvider/Operations/FileProviderExtension+DeleteItem.swift")
    let customActionSource = try source("Sources/CloudDriveFileProvider/Operations/FileProviderExtension+CustomAction.swift")
    guard let nativeDelete = deleteSource.range(of: "func deleteItem(identifier:") else {
        throw PresentationFailure.assertion("Missing required native delete callback")
    }
    let nativeDeleteBody = String(deleteSource[nativeDelete.lowerBound...])
    try require(nativeDeleteBody.contains("validateProviderDeletionBase(version, item: item, identifier: identifier)")
                && deleteSource.contains("try vfs.resolveItemIdentifier(identifier.rawValue) == item.id")
                && deleteSource.contains("usesConfirmedDeletionCallbacks, vaultInfo?.storageType == .webdav, item.isDirectory")
                && deleteSource.contains("ContentRevision.isLegacyUnverifiedDirectoryToken(version.contentVersion)")
                && deleteSource.contains("try validateBaseVersion(version, item: item)")
                && nativeDeleteBody.contains("try await self.acceptVersionedProviderDeletion(item, identifier: identifier, version: version,")
                && deleteSource.contains("vfs.acceptVaultDeletion(item, recursive: recursive, validate: validate)")
                && !deleteSource.contains("try await self.vfs.delete(itemId: item.id)")
                && nativeDeleteBody.contains("completionHandler(nil)")
                && nativeDeleteBody.contains("signalEnumeratorAfterCommittedChange"),
                "Native deletion validates the stable revision, durably accepts the mutation and completes the system operation")
    let exactVault = "test-finder-exact-ignore-\(UUID().uuidString)"
    let otherVault = "test-finder-exact-ignore-other-\(UUID().uuidString)"
    let engine = IgnoreRuleEngine.shared
    let exactPath = "项目 A/同名.txt"
    let exactRule = IgnoreRuleEngine.exactFileRule(path: exactPath)
    try require(exactRule == "/项目 A/同名.txt"
                && IgnoreRuleEngine.exactFileRule(path: "a/*.txt") == nil
                && IgnoreRuleEngine.exactFileRule(path: "a/../b") == nil,
                "Finder exclusions must be literal and root-anchored")
    engine.setVaultRules(vaultId: exactVault, content: exactRule!)
    try require(engine.shouldIgnore(path: exactPath, name: "同名.txt", isDirectory: false, vaultId: exactVault)
                && engine.hasExactFileExclusion(vaultId: exactVault, path: exactPath)
                && !engine.shouldIgnore(path: "项目 B/同名.txt", name: "同名.txt", isDirectory: false, vaultId: exactVault)
                && !engine.shouldIgnore(path: exactPath, name: "同名.txt", isDirectory: false, vaultId: otherVault),
                "Identical filenames and different vaults must not be excluded")
    // Finder's actual activation predicates must agree with the exact-rule
    // policy. A broad ignore is not editable by a one-file action.
    do {
        let vault = "finder-ignore-menu-" + UUID().uuidString
        let menuSync = SyncManager(service: SyncService(vaultId: vault,
            metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("ignore-menu-meta.db")),
            queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("ignore-menu-queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false))
        let menuCache = CacheManager(service: CacheService(
            storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("ignore-menu-files")),
            metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("ignore-menu-cache.db")),
            notifier: CacheNotificationService(vaultId: vault), vaultId: vault, syncManager: menuSync, maximumCacheSize: 1024 * 1024))
        let folder = "parent-" + UUID().uuidString
        let leaf = "leaf-" + UUID().uuidString
        let file = "contract-menu.bin"
        let rule = "/project/" + file
        try menuSync.updateMetadataPersistent(FileMetadata(fileId: folder, name: "project", parentId: "ROOT", isDirectory: true, syncStatus: .synced))
        defer { engine.setVaultRules(vaultId: vault, content: ""); menuSync.removeMetadata(fileId: leaf); menuSync.removeMetadata(fileId: folder) }
        let plistData = Data(try source("Sources/CloudDriveFileProvider/Info.plist").utf8)
        let plist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
        let actions = ((plist?["NSExtension"] as? [String: Any])?["NSExtensionFileProviderActions"] as? [[String: Any]]) ?? []
        func visible(_ action: String, _ items: [FileProviderItem]) -> Bool {
            guard let rule = actions.first(where: { $0["NSExtensionFileProviderActionIdentifier"] as? String == "net.aabg.CloudDrive.action." + action })?["NSExtensionFileProviderActionActivationRule"] as? String else { return false }
            return NSPredicate(format: rule).evaluate(with: ["fileproviderItems": items])
        }
        func item(status: SyncStatus = .cloudOnly, encrypted: Bool = true, filename: String = file,
                  parent: String = folder, isDirectory: Bool = false) throws -> FileProviderItem {
            try menuSync.updateMetadataPersistent(FileMetadata(fileId: leaf, name: filename, parentId: parent, isDirectory: isDirectory,
                syncStatus: status, remotePath: "/fixture", size: 3))
            return FileProviderItem(identifier: NSFileProviderItemIdentifier(leaf), parentIdentifier: NSFileProviderItemIdentifier(parent),
                filename: filename, contentType: isDirectory ? .folder : .data, capabilities: [.allowsReading, .allowsWriting],
                documentSize: 3, isEncrypted: encrypted, cacheManager: menuCache, syncManager: menuSync, resolvedFileId: leaf)
        }
        func hidden(_ item: FileProviderItem) -> Bool {
            !visible("excludeFromSync", [item]) && !visible("resumeSync", [item])
        }
        engine.setVaultRules(vaultId: vault, content: "")
        let initial = try item()
        try require(visible("excludeFromSync", [initial]) && !visible("resumeSync", [initial]), "Stable encrypted ordinary file exposes ignore only")
        try require(!visible("excludeFromSync", [initial, initial]), "Multi-selection never exposes a per-file ignore mutation")
        try require(hidden(try item(status: .pendingUpload)) && hidden(try item(status: .conflict)) &&
                    hidden(try item(encrypted: false)) && hidden(try item(isDirectory: true)),
                    "Busy, conflict, direct and directory items cannot expose ignore actions")
        try require(hidden(try item(filename: ".clouddriveignore")) && hidden(try item(filename: ".DS_Store")) &&
                    hidden(try item(filename: "a[1].txt")) && hidden(try item(parent: "missing-parent")),
                    "Protected metadata, ambiguous globs and incomplete path identities cannot expose ignore actions")
        engine.setVaultRules(vaultId: vault, content: rule)
        let ignored = try item()
        try require(visible("resumeSync", [ignored]) && !visible("excludeFromSync", [ignored]) &&
                    ignored.itemVersion.contentVersion == initial.itemVersion.contentVersion &&
                    ignored.itemVersion.metadataVersion != initial.itemVersion.metadataVersion,
                    "Exact exclusion exposes resume and changes Finder presentation without a content revision")
        engine.setVaultRules(vaultId: vault, content: "*.bin")
        try require(hidden(try item()), "Broader rules expose neither per-file action")
        engine.setVaultRules(vaultId: vault, content: "*.bin\n" + rule)
        try require(hidden(try item()), "Removing an exact line cannot claim to resume while a broader rule still matches")
        try require(engine.wouldIgnoreAfterRemovingExactFileRule(path: "project/" + file, name: file,
            vaultId: vault, vaultRuleContent: "*.bin\n" + rule) &&
            !engine.wouldIgnoreAfterRemovingExactFileRule(path: "project/" + file, name: file,
                vaultId: vault, vaultRuleContent: rule),
            "Actual remote document preview distinguishes exact-only from broader ignore without changing cached rules")
    }
    guard let ignoreStart = customActionSource.range(of: "private func performExcludeFromSync("),
          let ignoreEnd = customActionSource.range(of: "// MARK: - 6.", range: ignoreStart.upperBound..<customActionSource.endIndex) else {
        throw PresentationFailure.assertion("Missing safe Finder ignore action")
    }
    let ignoreBody = String(customActionSource[ignoreStart.lowerBound..<ignoreEnd.lowerBound])
    try require(ignoreBody.contains("uploadFileForSync(localURL: local, name: VaultIgnoreManager.ignoreFileName")
                && ignoreBody.contains("expectedETag: expectedETag")
                && ignoreBody.contains("applyLocalRulesEdit(vaultId: vaultID")
                && !ignoreBody.contains("vfs.moveItem(") && !ignoreBody.contains("vfs.delete(")
                && !ignoreBody.contains("removePendingUploads("),
                "Finder exclusion updates only the versioned ignore file, without renaming/deleting selected files")
    let appDeleteSource = try source("Sources/CloudDrive/Features/Vaults/VaultFileBrowserView.swift")
    let confirmKey = "ui.confirm_permanent_deletion.7b2b4f9dbd"
    let deleteKey = "ui.delete_permanently.77b500bb1c"
    let catalog = LocalizationCatalog.shared
    try require(appDeleteSource.contains(".alert(L(\"\(confirmKey)\")")
                && appDeleteSource.contains("Button(L(\"\(deleteKey)\"), role: .destructive)")
                && catalog.text(confirmKey, language: .english) == "Confirm Permanent Deletion"
                && catalog.text(deleteKey, language: .english) == "Delete Permanently"
                && catalog.text(confirmKey, language: .chinese).contains("删除")
                && catalog.text(deleteKey, language: .chinese).contains("删除")
                && appDeleteSource.contains("try await onDeleteItem(target)"),
                "The dedicated test browser retains explicit confirmation for test mutations")
    try require(appDeleteSource.contains("FileSlotTimelineFeature.isLiveFixtureAdmissionCompiled && FileSlotTimelineFeature.isLiveFixtureVault(vaultId)")
                && appDeleteSource.contains("testFileActionsEnabled = false")
                && appDeleteSource.contains("guard allowsTestFileActions else { return }")
                && appDeleteSource.contains("guard allowsTestFileActions, loadFailureMessage == nil")
                && appDeleteSource.contains("if !allowsTestFileActions {"),
                "Normal vault diagnostics are read-only, including drag and keyboard mutation paths")
    try require(customActionSource.contains("signalEnumeratorAfterCommittedChange")
                && !customActionSource.contains("signalEnumeratorDebounced(for: try self.fileProviderParentIdentifier"),
                "Custom actions must route post-mutation parent notifications through the nonthrowing fallback")

    let fullRead = try source("Sources/CloudDriveFileProvider/Operations/FileProviderExtension+FetchContents.swift")
    let partialRead = try source("Sources/CloudDriveFileProvider/Operations/FileProviderExtension+FetchPartialContents.swift")
    try require(!fullRead.contains("cacheManager.cacheFile(") && fullRead.contains("ContentHandoff.create(from: tempURL, domain: domain)")
                && fullRead.contains("downloaded.localPath = nil") && fullRead.contains("withAcceptedLocalRead(")
                && fullRead.contains("FinderReadGeneration.ownsDownloading"),
                "System-owned full download must keep strong version and pending-edit protection without a second persistent file")
    try require(!partialRead.contains("cacheManager.cacheFile(") && partialRead.contains("defer { if let fallbackSnapshot")
                && partialRead.contains("withAcceptedLocalRead(") && !partialRead.contains("observed.syncStatus = .synced"),
                "Partial fallback must remain temporary and never advertise a fully hydrated file")
    guard let pinBegin = customActionSource.range(of: "private func performPin("),
          let pinEnd = customActionSource.range(of: "private func performUnpin(") else {
        throw PresentationFailure.assertion("Missing native pin/unpin actions")
    }
    let pinBody = String(customActionSource[pinBegin.lowerBound..<pinEnd.lowerBound])
    try require(pinBody.contains("acceptRetention(identifier: identifier, fileId: item.id, pinned: true, requestNativeDownload: true)")
                && customActionSource.contains("prepareRetentionDelivery(identifier:")
                && customActionSource.contains("pinFile(fileId: fileId, publishPresentation: false)")
                && customActionSource.contains("try await manager.requestDownloadForItem(withIdentifier: identifier)")
                && !pinBody.contains("requestDownloadForItem(")
                && !pinBody.contains("downloadConflictContent(") && !pinBody.contains("cacheManager.cacheFile("),
                "Pin sets the system content policy and requests native hydration, never creates a duplicate plaintext file")

    // Durable, exact-ID delivery survives a new store instance. A late
    // completion cannot acknowledge a newer unpin or another vault.
    let retentionVault = "retention-delivery-" + UUID().uuidString
    let retentionStore = FileProviderStateStore(vaultId: retentionVault)
    let firstPolicy = try retentionStore.prepareRetentionDelivery(identifier: "stable-file",
        pinned: true, requestNativeDownload: true)
    let reopenedRetention = FileProviderStateStore(vaultId: retentionVault)
    try require(try reopenedRetention.pendingRetentionDeliveries()["stable-file"] == firstPolicy.current,
                "Pin delivery survives restart")
    let unpinPolicy = try reopenedRetention.prepareRetentionDelivery(identifier: "stable-file",
        pinned: false, requestNativeDownload: false)
    try retentionStore.finishRetentionDelivery(identifier: "stable-file", token: firstPolicy.current.token)
    try require(try reopenedRetention.pendingRetentionDeliveries()["stable-file"] == unpinPolicy.current
                && !unpinPolicy.current.requestNativeDownload, "Late pin acknowledgement cannot clear unpin")
    let repinPolicy = try reopenedRetention.prepareRetentionDelivery(identifier: "stable-file",
        pinned: true, requestNativeDownload: true)
    try reopenedRetention.finishRetentionDelivery(identifier: "stable-file", token: repinPolicy.current.token,
        restore: repinPolicy.previous)
    try require(try reopenedRetention.pendingRetentionDeliveries()["stable-file"] == unpinPolicy.current,
                "Failed policy commit restores prior pending delivery")
    try reopenedRetention.finishRetentionDelivery(identifier: "stable-file", token: unpinPolicy.current.token)
    try require(try retentionStore.pendingRetentionDeliveries().isEmpty, "Confirmed delivery clears exact token")


    var metadata = FileMetadata(fileId: id, name: "file", parentId: "/", isDirectory: false, syncStatus: .synced, size: 4, etag: "\"v1\"", remoteETag: "\"v1\"")
    try sync.updateMetadataPersistent(metadata)
    let mounted = item()
    try require(mounted.isUploaded && !mounted.isDownloaded && !mounted.isMostRecentVersionDownloaded, "Mounted synced metadata without bytes must retain a download cloud")
    try cache.cacheFile(fileId: id, data: Data("old!".utf8))
    let unverified = item()
    try require(unverified.isDownloaded && !unverified.isMostRecentVersionDownloaded,
                "A physically present cache without a content proof is not the latest remote copy")
    try cache.cacheFile(fileId: id, data: Data("old!".utf8), confirmedETag: "\"v1\"")
    metadata.localPath = cache.localPath(for: id).path
    metadata.syncStatus = .cloudOnly
    try sync.updateMetadataPersistent(metadata)
    let available = item()
    try require(available.isDownloaded && available.isMostRecentVersionDownloaded && available.isUploaded, "Opening a confirmed matching cache must display local availability")
    try require(available.itemVersion.contentVersion == mounted.itemVersion.contentVersion && available.itemVersion.metadataVersion != mounted.itemVersion.metadataVersion, "Availability change must update metadata without requesting new content")
    metadata.remoteETag = "\"v2\""
    try sync.updateMetadataPersistent(metadata)
    let stale = item()
    try require(stale.isDownloaded && !stale.isMostRecentVersionDownloaded, "Old physical cache must not claim the newest remote version")
    try require(stale.itemVersion.contentVersion == Data("etag:\"v2\"".utf8), "Content version must track the latest listed remote revision")
    let stagedRoot = CloudDrivePaths.vaultDirectory(for: "presentation").appendingPathComponent("pending_uploads")
    try FileManager.default.createDirectory(at: stagedRoot, withIntermediateDirectories: true)
    let stage = stagedRoot.appendingPathComponent("accepted-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: stage) }
    try Data("new!".utf8).write(to: stage)
    metadata.localPath = stage.path
    metadata.localModifiedAt = Date()
    metadata.syncStatus = .pendingUpload
    try sync.updateMetadataPersistent(metadata)
    let queued = item()
    try require(!queued.isUploaded && !queued.isUploading && queued.isDownloaded && queued.isMostRecentVersionDownloaded, "New copy waiting in the queue must be local and pending, not actively uploading")
    try require(queued.decorations?.contains(NSFileProviderItemDecorationIdentifier("com.clouddrive.decoration.pending")) == true, "Queued copy must expose the pending decoration")
    metadata.syncStatus = .uploading
    try sync.updateMetadataPersistent(metadata)
    let active = item()
    try require(active.isUploading && !queued.isUploading, "Each item must retain one immutable status snapshot")
    try require(active.itemVersion.contentVersion == queued.itemVersion.contentVersion && active.itemVersion.metadataVersion != queued.itemVersion.metadataVersion, "Transfer state must change metadata only")
    metadata.syncStatus = .synced
    try sync.updateMetadataPersistent(metadata)
    let uploaded = item()
    try require(uploaded.isUploaded && !uploaded.isUploading, "Confirmed sync must replace the stale pending snapshot with isUploaded=true")
    try require(uploaded.decorations?.contains(NSFileProviderItemDecorationIdentifier("com.clouddrive.decoration.pending")) != true,
                "Confirmed sync must not retain the Waiting to Upload decoration")
    try require(uploaded.itemVersion.metadataVersion != active.itemVersion.metadataVersion,
                "Uploading to synced must invalidate Finder's metadata snapshot")
    try require(uploaded.itemVersion.contentVersion == Data("etag:\"v2\"".utf8),
                "A confirmed local generation must adopt its confirmed remote revision identity")
    metadata.etag = "\"v3\""
    metadata.remoteETag = "\"v3\""
    try cache.cacheFile(fileId: id, data: Data("new!".utf8), confirmedETag: "\"v3\"")
    metadata.localPath = cache.localPath(for: id).path
    try sync.updateMetadataPersistent(metadata)
    let confirmedRevision = item()
    metadata.syncStatus = .pendingMove
    try sync.updateMetadataPersistent(metadata)
    let moving = item()
    try require(moving.userInfo?["transferProtected.inherited"] as? Bool == true && confirmedRevision.userInfo?["transferProtected.inherited"] == nil, "Only a pending move publishes the inherited flag")
    try require(moving.isUploaded && !moving.isUploading && moving.isMostRecentVersionDownloaded, "Moving an uploaded file must not masquerade as a content upload")
    try require(moving.itemVersion.contentVersion == confirmedRevision.itemVersion.contentVersion, "A move must preserve the content version")
    for status: SyncStatus in [.pendingMove, .pendingDelete, .partialDownload] {
        metadata.syncStatus = status
        try sync.updateMetadataPersistent(metadata)
        let snapshot = item()
        try require(snapshot.isUploaded && snapshot.decorations?.contains(NSFileProviderItemDecorationIdentifier("com.clouddrive.decoration.pending")) != true,
                    "An uploaded item must never display Waiting to Upload for \(status)")
    }
    metadata.syncStatus = .synced
    metadata.remoteETag = "\"" + String(repeating: "large-tag", count: 50) + "\""
    try sync.updateMetadataPersistent(metadata)
    let bounded = item()
    try require(bounded.itemVersion.contentVersion.count <= 128 && bounded.itemVersion.metadataVersion.count <= 128, "Long names, paths and ETags must respect File Provider version component limits")
    let folder = FileCloudState(metadata: FileMetadata(fileId: "/folder", name: "folder", parentId: "/", isDirectory: true, syncStatus: .pendingUpload), remoteETag: nil, hasLocalBytes: false, isDirectory: true, isExcluded: false)
    try require(folder.isDownloaded && !folder.isUploaded && !folder.isUploading, "Locally created directories still require confirmed remote creation")
    let missingExcluded = FileCloudState(metadata: nil, remoteETag: nil, hasLocalBytes: false, isDirectory: false, isExcluded: true)
    try require(!missingExcluded.isDownloaded, "Exclusion does not make missing bytes locally available")
    let failedRead = FileCloudState(metadata: FileMetadata(fileId: "/remote", name: "remote", parentId: "/", isDirectory: false, syncStatus: .error, remoteETag: "\"server-version\""), remoteETag: nil, hasLocalBytes: false, isDirectory: false, isExcluded: false)
    try require(failedRead.isUploaded && failedRead.hasDownloadError && !failedRead.hasUploadError, "A failed remote open must not turn into an upload failure")

    // MARK: - REQ001-C.3.1 dataless 占位生成（cloudOnly + 无 payload → ☁️ 占位 + 无缓存 + lazy hydration）
    // 用例专属 fileId 键空间 c31_ 前缀（教训 #60 夹具隔离铁律），复用 L11-16 fixture（sync/cache）。
    // etag 用 D-01 生产真实合成形态非 nil（AD-114 R-1，禁 nil 绕开，教训 #62）。
    let cloudFileId = "c31_" + UUID().uuidString
    let cloudMeta = FileMetadata(fileId: cloudFileId, name: "cloud-file", parentId: "/", isDirectory: false, syncStatus: .cloudOnly, etag: "\"bp-c31\"", remoteETag: "\"bp-c31\"")
    try sync.updateMetadataPersistent(cloudMeta)
    // T-7 前置：构造前缓存目录无 payload（CacheService+Content:22-24 → storage.exists==false）
    try require(!cache.isCached(fileId: cloudFileId), "cloudOnly file must have no payload before item construction")
    let cloudItem = FileProviderItem(identifier: NSFileProviderItemIdentifier(cloudFileId), parentIdentifier: .rootContainer, filename: "cloud-file", contentType: .data, capabilities: [.allowsReading], documentSize: 4, cacheManager: cache, syncManager: sync, resolvedFileId: cloudFileId)
    // T-1：☁️ 占位三元组（isDownloaded==false 驱动 macOS 原生云朵，FileProviderItem:262 注释；
    //   isUploaded=true 由 FileCloudState:49 cloudOnly 分支；isMostRecentVersionDownloaded=false 因无字节）
    try require(!cloudItem.isDownloaded && cloudItem.isUploaded && !cloudItem.isMostRecentVersionDownloaded, "cloudOnly without payload must show cloud placeholder, be uploaded, and not claim newest local version")
    // T-3：缓存目录无 payload（CacheService+Content:22-24 → storage.exists==false）
    try require(!cache.isCached(fileId: cloudFileId), "cloudOnly file must have no payload in cache directory")
    // T-6：hydration 防护策略前提（FileProviderItem:201-207 非 pinned 非 folder → .downloadLazily，macOS 13+ API）
    if #available(macOS 13.0, *) {
        try require(cloudItem.contentPolicy == .inherited, "Non-pinned items inherit the root lazy policy or an explicitly pinned ancestor")
    }
    // T-7：构造动作无副作用下载（构造前后 isCached 均 false，FileProviderItem:137-138 只读 isCached/getMetadata 不写缓存）
    try require(!cache.isCached(fileId: cloudFileId), "cloudOnly item construction must not trigger side-effect hydration")

    // 删除重建 observer 原子性：真实 Enumerator + 独立 vault sync_v2/VFS 数据库。
    // Direct 重建故意不写 added，覆盖旧实现会向同键新 fp_UUID 误投旧删除的窗口。
    func appendChange(_ service: SyncService, vaultId: String, objectId: String, type: String) throws {
        let db = try requireValue(service.syncDatabase, "Observer fixture requires sync_v2")
        let statement = try SQLiteStatement(db: db.getHandle(), sql: """
            INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at)
            VALUES (?, ?, ?, ?);
            """)
        statement.bindText(vaultId, at: 1)
        statement.bindText(objectId, at: 2)
        statement.bindText(type, at: 3)
        statement.bindDouble(Date().timeIntervalSince1970, at: 4)
        try require(statement.step() == SQLITE_DONE, "Observer fixture change_log insert failed")
    }
    func requireValue<T>(_ value: T?, _ message: String) throws -> T {
        guard let value else { throw PresentationFailure.assertion(message) }
        return value
    }
    func insertDirect(_ vfs: VirtualFileSystem, id: String, directory: Bool) throws {
        if directory {
            try vfs.database.insertDirectory(id: id, name: "folder", parentId: "ROOT", encryptedId: id, remotePath: "/remote/folder")
        } else {
            try vfs.database.insertFile(id: id, name: "file.txt", parentId: "ROOT", size: 4, encryptedName: id, remotePath: "/remote/file")
        }
    }
    func removeDirect(_ vfs: VirtualFileSystem, id: String, directory: Bool) throws {
        if directory { try vfs.database.deleteDirectory(id: id) }
        else { try vfs.database.deleteFile(id: id) }
    }
    func observerItem(_ id: String, name: String = "file.txt") -> VirtualFileItem {
        VirtualFileItem(id: id, name: name, isDirectory: false, size: 4,
                        modifiedAt: Date(), parentId: "ROOT", remotePath: "/remote/\(name)")
    }
    func makeChangeFixture(_ label: String) throws -> (vault: String, vfs: VirtualFileSystem, service: SyncService, enumerator: FileProviderEnumerator) {
        let vault = "\(label)-" + UUID().uuidString
        let vfs = VirtualFileSystem(vaultId: vault)
        try vfs.database.initialize(vaultId: vault, basePath: "/")
        let service = SyncService(vaultId: vault, automaticallyProcessesQueue: false, notifiesFileProvider: false)
        return (vault, vfs, service, FileProviderEnumerator(enumeratedItemIdentifier: .rootContainer, vfs: vfs))
    }
    func expectChangeFailure(_ label: String, enumerator: FileProviderEnumerator,
                             code expectedCode: NSFileProviderError.Code = .syncAnchorExpired) throws {
        defer { enumerator.invalidate() }
        let observer = PresentationChangeObserver()
        enumerator.enumerateChanges(for: observer, from: NSFileProviderSyncAnchor(SyncChangeLogFeed.makeAnchorData(0)))
        let result = try requireValue(observer.wait(), "\(label): observer completion timed out")
        try require(result.updates.isEmpty && result.deletions.isEmpty && result.anchors.isEmpty,
                    "\(label): failure must not partially update/delete/advance anchor")
        try require(result.errors.count == 1, "\(label): expected one terminal error")
        let error = try requireValue(result.errors[0] as? NSFileProviderError, "\(label): expected NSFileProviderError")
        try require(error.code == expectedCode, "\(label): expected \(expectedCode), got \(error.code)")
    }
    func corruptMetadata(vault: String, fileId: String) throws {
        let connection = SQLiteConnection(dbPath: CloudDrivePaths.vaultDirectory(for: vault).appendingPathComponent("sync_metadata.db"))
        defer { connection.close() }
        let statement = try SQLiteStatement(db: connection.getHandle(), sql: "UPDATE sync_metadata SET sync_status='corrupted' WHERE file_id=?;")
        statement.bindText(fileId, at: 1)
        try require(statement.step() == SQLITE_DONE, "Corrupt metadata fixture update failed")
    }
    func runDeletionObserverScenario(_ label: String, directory: Bool,
                                     setup: (VirtualFileSystem, SyncService, String, String) throws -> [String]) throws {
        let vault = "observer-" + UUID().uuidString
        let key = directory ? "/observer-folder" : "/observer-file.txt"
        let vfs = VirtualFileSystem(vaultId: vault)
        try vfs.database.initialize(vaultId: vault, basePath: "/")
        let service = SyncService(vaultId: vault, automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let forbidden = try Set(setup(vfs, service, vault, key))
        let enumerator = FileProviderEnumerator(enumeratedItemIdentifier: .rootContainer, vfs: vfs)
        let oldAnchor = NSFileProviderSyncAnchor(SyncChangeLogFeed.makeAnchorData(0))

        let expectedRetired = try Set(vfs.database.finderRetirements(after: 0).ids)
        try require(!expectedRetired.isEmpty, "\(label): durable retirement outbox missing")
        // Reopen the VFS connection and retry the same, unacknowledged anchor:
        // exact events must survive process interruption and be idempotent.
        vfs.database.close()
        try vfs.database.open()
        var acknowledged: NSFileProviderSyncAnchor?
        for _ in 0..<2 {
            let observer = PresentationChangeObserver()
            enumerator.enumerateChanges(for: observer, from: oldAnchor)
            let result = try requireValue(observer.wait(), "\(label): retirement delivery timed out")
            try require(result.errors.isEmpty && result.updates.isEmpty && result.anchors.count == 1,
                        "\(label): only proved retirements may be delivered before legacy recovery")
            let delivered = Set(result.deletions.flatMap { $0 }.map(\.rawValue))
            try require(delivered == expectedRetired, "\(label): expected exact retired identifiers")
            try require(delivered.isDisjoint(with: forbidden.subtracting(expectedRetired)),
                        "\(label): must never delete current same-name identity")
            acknowledged = result.anchors[0]
        }
        let legacyObserver = PresentationChangeObserver()
        enumerator.enumerateChanges(for: legacyObserver, from: try requireValue(acknowledged, "Missing retirement anchor"))
        let legacy = try requireValue(legacyObserver.wait(), "\(label): ambiguous legacy batch timed out")
        try require(legacy.updates.isEmpty && legacy.deletions.isEmpty && legacy.anchors.isEmpty &&
                    (legacy.errors.first as? NSFileProviderError)?.code == .syncAnchorExpired,
                    "\(label): legacy ambiguity must still fail closed")
        // A full snapshot alone cannot acknowledge external deletion. Replaying
        // the exact old keys is safe; the next acknowledged anchor is empty.
        var recoveredAnchor: NSFileProviderSyncAnchor?
        enumerator.currentSyncAnchor { recoveredAnchor = $0 }
        let recovery = PresentationChangeObserver()
        enumerator.enumerateChanges(for: recovery, from: try requireValue(recoveredAnchor, "Missing recovery anchor"))
        let replay = try requireValue(recovery.wait(), "Recovery retirement replay timed out")
        try require(replay.errors.isEmpty && Set(replay.deletions.flatMap { $0 }.map(\.rawValue)) == expectedRetired,
                    "\(label): full snapshot must not swallow retired identities")
        let finalObserver = PresentationChangeObserver()
        enumerator.enumerateChanges(for: finalObserver, from: try requireValue(replay.anchors.first, "Missing replay anchor"))
        let final = try requireValue(finalObserver.wait(), "\(label): final observer timed out")
        try require(final.errors.isEmpty && final.updates.isEmpty && final.deletions.isEmpty && final.anchors.count == 1,
                    "\(label): acknowledged cursor must not replay again")
        enumerator.invalidate()
    }

    try runDeletionObserverScenario("Direct file delete/recreate without added", directory: false) { vfs, service, vault, key in
        try insertDirect(vfs, id: key, directory: false)
        let old = try vfs.database.stableItemIdentifier(for: key)
        try removeDirect(vfs, id: key, directory: false)
        try insertDirect(vfs, id: key, directory: false)
        let current = try vfs.database.stableItemIdentifier(for: key)
        try require(old != current && current.hasPrefix("fp_"), "Direct file fixture must allocate a fresh stable identity")
        try appendChange(service, vaultId: vault, objectId: key, type: "deleted")
        return [old, current]
    }
    try runDeletionObserverScenario("Direct directory delete/recreate without added", directory: true) { vfs, service, vault, key in
        try insertDirect(vfs, id: key, directory: true)
        let old = try vfs.database.stableItemIdentifier(for: key)
        try removeDirect(vfs, id: key, directory: true)
        try insertDirect(vfs, id: key, directory: true)
        let current = try vfs.database.stableItemIdentifier(for: key)
        try require(old != current && current.hasPrefix("fp_"), "Direct directory fixture must allocate a fresh stable identity")
        try appendChange(service, vaultId: vault, objectId: key, type: "deleted")
        return [old, current]
    }
    try runDeletionObserverScenario("Delete/recreate/delete with no surviving row", directory: false) { vfs, service, vault, key in
        try insertDirect(vfs, id: key, directory: false)
        let old = try vfs.database.stableItemIdentifier(for: key)
        try removeDirect(vfs, id: key, directory: false)
        try insertDirect(vfs, id: key, directory: false)
        let middle = try vfs.database.stableItemIdentifier(for: key)
        try removeDirect(vfs, id: key, directory: false)
        try appendChange(service, vaultId: vault, objectId: key, type: "deleted")
        try appendChange(service, vaultId: vault, objectId: key, type: "deleted")
        return [old, middle]
    }
    try runDeletionObserverScenario("Delete/recreate/delete/recreate generations", directory: true) { vfs, service, vault, key in
        try insertDirect(vfs, id: key, directory: true)
        let old = try vfs.database.stableItemIdentifier(for: key)
        try removeDirect(vfs, id: key, directory: true)
        try insertDirect(vfs, id: key, directory: true)
        let middle = try vfs.database.stableItemIdentifier(for: key)
        try removeDirect(vfs, id: key, directory: true)
        try insertDirect(vfs, id: key, directory: true)
        let current = try vfs.database.stableItemIdentifier(for: key)
        try appendChange(service, vaultId: vault, objectId: key, type: "deleted")
        try appendChange(service, vaultId: vault, objectId: key, type: "deleted")
        return [old, middle, current]
    }
    try runDeletionObserverScenario("Unrelated update sharing a deleted batch", directory: false) { vfs, service, vault, key in
        let unrelated = "/observer-unrelated.txt"
        try insertDirect(vfs, id: unrelated, directory: false)
        let item = VirtualFileItem(id: unrelated, name: "unrelated.txt", isDirectory: false, size: 4,
                                   modifiedAt: Date(), parentId: "ROOT", remotePath: "/remote/unrelated")
        try service.recordEnumeratedItems([item])
        try insertDirect(vfs, id: key, directory: false)
        let old = try vfs.database.stableItemIdentifier(for: key)
        try removeDirect(vfs, id: key, directory: false)
        try insertDirect(vfs, id: key, directory: false)
        let current = try vfs.database.stableItemIdentifier(for: key)
        try appendChange(service, vaultId: vault, objectId: key, type: "deleted")
        return [old, current]
    }
    // Upgrade old persisted retired rows, test rollback atomicity, and prove
    // the nested enumerator can deliver without a noSuchItem/user read.
    let durable = try makeChangeFixture("durable-retirement-upgrade")
    let db = durable.vfs.database
    let parent = "/nested"
    let child = "/nested/file.txt"
    try db.insertDirectory(id: parent, name: "nested", parentId: "ROOT", encryptedId: parent, remotePath: parent)
    try db.insertFile(id: child, name: "file.txt", parentId: parent, size: 4, encryptedName: child, remotePath: child)
    let oldStable = try db.stableItemIdentifier(for: child)
    enum SimulatedCrash: Error { case rollback }
    do {
        try db.connection.withTransaction {
            try db.deleteFile(id: child)
            throw SimulatedCrash.rollback
        }
    } catch SimulatedCrash.rollback {}
    try require(try db.finderRetirements(after: 0).ids.isEmpty, "Rollback must not publish a retirement")
    try require(try db.resolveItemIdentifier(oldStable) == child, "Rollback must preserve current identity")
    try db.deleteFile(id: child)
    // Emulate a pre-upgrade database: it has the durable identity tombstone
    // but no outbox table. Only this isolated test database is altered.
    try db.connection.execute(sql: "DROP TRIGGER finder_identity_retired; DROP TABLE finder_retirement_events;")
    db.close()
    try db.open()
    try require(try db.finderRetirements(after: 0).ids == [oldStable], "Upgrade must backfill exact retired ID")
    try db.insertFile(id: child, name: "file.txt", parentId: parent, size: 4, encryptedName: child, remotePath: child)
    let newStable = try db.stableItemIdentifier(for: child)
    try require(newStable != oldStable, "Recreate must allocate a new identity")
    let nested = FileProviderEnumerator(enumeratedItemIdentifier: NSFileProviderItemIdentifier(try db.stableItemIdentifier(for: parent)), vfs: durable.vfs)
    let nestedObserver = PresentationChangeObserver()
    nested.enumerateChanges(for: nestedObserver, from: NSFileProviderSyncAnchor(SyncChangeLogFeed.makeAnchorData(0)))
    let nestedResult = try requireValue(nestedObserver.wait(), "Nested retirement did not finish")
    try require(nestedResult.errors.isEmpty &&
                nestedResult.deletions.flatMap { $0 }.map(\.rawValue) == [oldStable],
                "Nested refresh must remove only the retired identifier without opening it")
    nested.invalidate()
    print("RETIREMENT PASS transaction rollback, upgrade backfill, fresh nested delivery without file access")

    // workingSet 的 materialized 历史可包含删除重建前的稳定 ID。确定 retired/unmapped
    // 应从新全量快照省略，而当前代次稳定 ID 仍正常解析，避免永久枚举失败。
    let materializedHistory = try makeChangeFixture("materialized-retired")
    let materializedKey = "/materialized-recreated.txt"
    try insertDirect(materializedHistory.vfs, id: materializedKey, directory: false)
    let retiredMaterialized = try materializedHistory.vfs.database.stableItemIdentifier(for: materializedKey)
    try removeDirect(materializedHistory.vfs, id: materializedKey, directory: false)
    try insertDirect(materializedHistory.vfs, id: materializedKey, directory: false)
    let currentMaterialized = try materializedHistory.vfs.database.stableItemIdentifier(for: materializedKey)
    let materializedEnumerator = FileProviderEnumerator(enumeratedItemIdentifier: .workingSet, vfs: materializedHistory.vfs)
    try require(try materializedEnumerator.resolveMaterializedItemIdentifier(retiredMaterialized) == nil,
                "Retired materialized ID must be omitted from the next full working-set snapshot")
    try require(try materializedEnumerator.resolveMaterializedItemIdentifier("unknown-materialized") == nil,
                "Unknown materialized ID must be omitted without being reinterpreted as a current key")
    try require(try materializedEnumerator.resolveMaterializedItemIdentifier(currentMaterialized) == materializedKey,
                "Current-generation materialized ID must resolve to the recreated row")
    materializedEnumerator.invalidate()

    // 非 working-set overlay：当前 VFS T 与滞留 metadata S 同时存在时，
    // 二者经 alias 映射到同一稳定 FP ID；只能交付当前 T，不能出现重复目录项。
    let overlay = try makeChangeFixture("non-working-overlay")
    let overlayParent = "/overlay-parent"
    let overlaySource = "/overlay-parent/old.txt"
    let overlayTarget = "/overlay-parent/new.txt"
    try overlay.vfs.database.insertDirectory(id: overlayParent, name: "parent", parentId: "ROOT",
                                             encryptedId: overlayParent, remotePath: overlayParent)
    try overlay.vfs.database.insertFile(id: overlaySource, name: "old.txt", parentId: overlayParent,
                                        size: 4, encryptedName: overlaySource, remotePath: overlaySource)
    let overlayStable = try overlay.vfs.database.stableItemIdentifier(for: overlaySource)
    try overlay.vfs.database.connection.withTransaction {
        try overlay.vfs.database.deleteFile(id: overlaySource, preservingIdentityForRekey: true)
        try overlay.vfs.database.insertFile(id: overlayTarget, name: "new.txt", parentId: overlayParent,
                                            size: 9, encryptedName: overlayTarget, remotePath: overlayTarget)
        try overlay.vfs.database.recordItemAlias(from: overlaySource, to: overlayTarget, discardTargetIdentity: true)
    }
    try overlay.vfs.syncManager.updateMetadataPersistent(FileMetadata(
        fileId: overlaySource, name: "old.txt", parentId: overlayParent, isDirectory: false,
        syncStatus: .pendingUpload, remotePath: overlaySource, size: 4, localModifiedAt: Date()))
    let overlayParentStable = try overlay.vfs.database.stableItemIdentifier(for: overlayParent)
    let overlayEnumerator = FileProviderEnumerator(
        enumeratedItemIdentifier: NSFileProviderItemIdentifier(overlayParentStable), vfs: overlay.vfs)
    let overlayObserver = PresentationItemObserver()
    overlayEnumerator.enumerateItems(for: overlayObserver, startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data))
    let overlayResult = try requireValue(overlayObserver.wait(), "Non-working-set overlay enumeration timed out")
    let overlayItems = overlayResult.items.flatMap { $0 }
    let overlayMatches = overlayItems.filter { $0.itemIdentifier.rawValue == overlayStable }
    try require(overlayResult.errors.isEmpty && overlayResult.successfulFinishes == 1
                && overlayMatches.count == 1 && overlayMatches[0].filename == "new.txt"
                && overlayMatches[0].documentSize == 9,
                "Stale S metadata must not duplicate current VFS T under one stable itemIdentifier")
    overlayEnumerator.invalidate()

    // Failed online enumeration and an unproven empty cache cannot authoritatively
    // publish an empty directory (which would remove existing Finder placeholders).
    let unavailable = try makeChangeFixture("unavailable-empty-listing")
    let unavailableObserver = PresentationItemObserver()
    unavailable.enumerator.enumerateItems(for: unavailableObserver,
        startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data))
    let unavailableResult = try requireValue(unavailableObserver.wait(), "Unavailable listing timed out")
    try require(unavailableResult.items.isEmpty && unavailableResult.successfulFinishes == 0
                && unavailableResult.errors.count == 1
                && (unavailableResult.errors[0] as? NSFileProviderError)?.code != .noSuchItem,
                "Unavailable vault cannot publish an empty directory or signal logical deletion")
    unavailable.enumerator.invalidate()

    // added/updated 缺权威行：同批正常项也不得先交付，Enumerator 映射全量重枚举。
    let missingRow = try makeChangeFixture("observer-missing-row")
    let missingRowValid = "/observer-missing-row-valid.txt"
    try insertDirect(missingRow.vfs, id: missingRowValid, directory: false)
    try missingRow.service.recordEnumeratedItems([observerItem(missingRowValid)])
    try appendChange(missingRow.service, vaultId: missingRow.vault, objectId: "/observer-missing-row-absent.txt", type: "added")
    try expectChangeFailure("Missing sync_items row", enumerator: missingRow.enumerator)

    // 权威行存在但 VFS/metadata 都不能证明可交付时必须失效，不能跳过事件推进 anchor。
    let missingMetadata = try makeChangeFixture("observer-missing-metadata")
    let missingMetadataId = "/observer-no-metadata.txt"
    try missingMetadata.service.recordEnumeratedItems([observerItem(missingMetadataId)])
    try expectChangeFailure("Missing persistent metadata", enumerator: missingMetadata.enumerator)

    let pendingDelete = try makeChangeFixture("observer-pending-delete")
    let pendingDeleteId = "/observer-pending-delete.txt"
    try pendingDelete.service.recordEnumeratedItems([observerItem(pendingDeleteId)])
    try pendingDelete.vfs.syncManager.updateMetadataPersistent(FileMetadata(
        fileId: pendingDeleteId, name: "file.txt", parentId: "ROOT", isDirectory: false, syncStatus: .pendingDelete))
    try expectChangeFailure("Pending-delete metadata", enumerator: pendingDelete.enumerator)

    // 合格的离线 metadata 仍可补登并正常交付，证明 fail-closed 未误伤合法离线新建。
    let offline = try makeChangeFixture("observer-offline-create")
    let offlineId = "/observer-offline-create.txt"
    try offline.service.recordEnumeratedItems([observerItem(offlineId)])
    try offline.vfs.syncManager.updateMetadataPersistent(FileMetadata(
        fileId: offlineId, name: "file.txt", parentId: "ROOT", isDirectory: false, syncStatus: .pendingUpload,
        remotePath: "/remote/file.txt", size: 4, localModifiedAt: Date()))
    let offlineObserver = PresentationChangeObserver()
    offline.enumerator.enumerateChanges(for: offlineObserver, from: NSFileProviderSyncAnchor(SyncChangeLogFeed.makeAnchorData(0)))
    let offlineResult = try requireValue(offlineObserver.wait(), "Offline create observer timed out")
    try require(offlineResult.errors.isEmpty && offlineResult.deletions.isEmpty && offlineResult.anchors.count == 1
                && offlineResult.updates.flatMap { $0 }.count == 1,
                "Eligible offline metadata must be registered and delivered exactly once with a new anchor")
    offline.enumerator.invalidate()

    // 损坏状态读取不得被当成 metadata 缺失或空目录；已构造的正常项也不能部分交付。
    let corrupted = try makeChangeFixture("observer-corrupted-metadata")
    let corruptedValidId = "/observer-corrupt-valid.txt"
    let corruptedId = "/observer-corrupt.txt"
    try insertDirect(corrupted.vfs, id: corruptedValidId, directory: false)
    try corrupted.service.recordEnumeratedItems([observerItem(corruptedValidId), observerItem(corruptedId)])
    try corrupted.vfs.syncManager.updateMetadataPersistent(FileMetadata(
        fileId: corruptedId, name: "file.txt", parentId: "ROOT", isDirectory: false, syncStatus: .pendingUpload))
    try corruptMetadata(vault: corrupted.vault, fileId: corruptedId)
    try expectChangeFailure("Corrupted metadata", enumerator: corrupted.enumerator, code: .serverUnreachable)

    // loadItems 同样不得把损坏的 metadata 全表读取折叠成空 overlay 后交付部分 workingSet。
    let workingSetObserver = PresentationItemObserver()
    let workingSetEnumerator = FileProviderEnumerator(enumeratedItemIdentifier: .workingSet, vfs: corrupted.vfs)
    workingSetEnumerator.enumerateItems(for: workingSetObserver, startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data))
    let workingSetResult = try requireValue(workingSetObserver.wait(), "Corrupted workingSet enumeration timed out")
    try require(workingSetResult.items.isEmpty && workingSetResult.successfulFinishes == 0 && workingSetResult.errors.count == 1,
                "Corrupted workingSet metadata must fail before any partial item or successful finish")
    workingSetEnumerator.invalidate()

    // 物化状态 JSON 损坏必须上抛；通知消费方才可选择全局降级，业务枚举不得按空集成功。
    let stateVault = "observer-corrupt-state-" + UUID().uuidString
    let stateDirectory = CloudDrivePaths.vaultDirectory(for: stateVault).appendingPathComponent("FileProvider")
    try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: stateVault)) }
    try Data("corrupted-state".utf8).write(to: stateDirectory.appendingPathComponent("state.json"))
    var stateReadThrew = false
    do { _ = try FileProviderStateStore(vaultId: stateVault).materializedIds() }
    catch { stateReadThrew = true }
    try require(stateReadThrew, "Corrupted materialized state must throw instead of becoming an empty set")

    let extensionSource = try source("Sources/CloudDriveFileProvider/FileProviderExtension.swift")
    try require(extensionSource.contains("let resolvedId = try vfs.resolveCurrentItemIdentifier(fileId)")
                && extensionSource.contains("guard let item = try vfs.getItem(id: resolvedId)")
                && extensionSource.contains("for stableId in try stateStore.materializedIds()")
                && !extensionSource.contains("resolveCurrentItemIdentifier(fileId)) ?? fileId"),
                "Cache notifications must globally degrade missing items and must not fall back to raw IDs or hide materialized-state read failures")

    // MARK: - DEF-188 收尾：WebDAVError 直达审计层的分类（reason 不再只留 unknown）
    // 加密下载链路的 WebDAVError 不经 StorageError 映射；不识别则 WebDAV 5xx/429
    // 在审计行里只留 reason=unknown，无法与服务端错误区分。recordFinderDownloadFailure
    // 必须把 WebDAVError 映射为可行动分类，且审计 detail 携带 webdav= 形态与状态码。
    // 判定细节已抽为独立离线函数 runWebDAVErrorAuditRegression()（三号可单独调用），
    // 本处仅保留套件内调用。
    try runWebDAVErrorAuditRegression()

    print("✅ Change observer fail-closed regressions: missing rows/metadata, pending delete, SQLite-backed status corruption and offline recovery")
    print("✅ Deletion observer atomicity: Direct file/folder recreation, multi-generation and mixed batches fail closed")
    print("✅ REQ001-C.3.1 dataless placeholder: cloudOnly no-payload triple, no cache payload, lazy hydration policy passed")
    print("✅ FP-01 nested parent signaling: current/old containers, root aliases, synced decoration and state versioning passed")
    print("✅ Finder cloud snapshots: mount, cache open, stale revisions, new copies, moves and bounded versions passed")
}

// MARK: - DEF-188 收尾：WebDAVError 直达审计层分类的纯离线回归（三号可单独调用）
//
// 加密下载链路的 WebDAVError 不经 StorageError 映射；不识别则 WebDAV 5xx/429
// 在审计行里只留 reason=unknown，无法与服务端错误区分。recordFinderDownloadFailure
// 必须把 WebDAVError 映射为可行动分类，且审计 detail 携带 webdav= 形态与状态码。
//
// 本函数为纯离线回归：
// - 不实例化 VFS / SyncManager / FileProviderSync（仅构造 FinderReadAudit 值类型与
//   NSFileProviderError 值类型，无磁盘/网络/数据库副作用）；
// - 用 OperationAuditLog.eventSink 捕获审计行，defer 恢复原 sink，绝不污染真实共享日志；
// - 审计 detail 只含固定分类与枚举形态，隐私红线断言绝不携带原始错误描述文本。
// 套件 runFileProviderPresentationRegressionTests() 保留调用；本函数亦可被入口
// （如三号审查场景）独立调用，无需改 main.swift。
func runWebDAVErrorAuditRegression() throws {
    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw PresentationFailure.assertion(message) }
    }
    var audit = FinderReadAudit(mode: .full, vaultId: "webdav-audit")
    audit.bind(itemName: "file.c9r", parentID: "parent", remotePath: "/d/AB/file.c9r")
    let mapped = NSFileProviderError(.serverUnreachable)
    // 用事件 sink 捕获审计行，避免污染真实共享日志；defer 恢复原 sink。
    let savedSink = OperationAuditLog.eventSink
    var captured: [OperationAuditEntry] = []
    OperationAuditLog.eventSink = { captured.append($0) }
    defer { OperationAuditLog.eventSink = savedSink }

    recordFinderDownloadFailure(WebDAVError.serverError(500), mapped: mapped, audit: audit)
    let line500 = captured.last?.rawLine ?? ""
    try require(line500.contains("reason=unknown") && line500.contains("webdav=serverError(500)") && line500.contains("http=500"),
                "WebDAV 5xx 审计行必须携带 webdav=serverError(500) 与 http=500（实得 \(line500)）")

    captured.removeAll()
    recordFinderDownloadFailure(WebDAVError.serverError(429), mapped: mapped, audit: audit)
    let line429 = captured.last?.rawLine ?? ""
    try require(line429.contains("reason=rateLimited") && line429.contains("webdav=serverError(429)"),
                "WebDAV 429 审计行必须分类为 rateLimited（实得 \(line429)）")

    captured.removeAll()
    recordFinderDownloadFailure(WebDAVError.serverError(504), mapped: mapped, audit: audit)
    let line504 = captured.last?.rawLine ?? ""
    try require(line504.contains("reason=timedOut") && line504.contains("webdav=serverError(504)"),
                "WebDAV 504 审计行必须分类为 timedOut（实得 \(line504)）")

    captured.removeAll()
    recordFinderDownloadFailure(WebDAVError.authenticationFailed, mapped: mapped, audit: audit)
    let lineAuth = captured.last?.rawLine ?? ""
    try require(lineAuth.contains("reason=authentication") && lineAuth.contains("webdav=authenticationFailed"),
                "WebDAV 认证失败审计行必须分类为 authentication（实得 \(lineAuth)）")

    captured.removeAll()
    recordFinderDownloadFailure(WebDAVError.timeout, mapped: mapped, audit: audit)
    let lineTimeout = captured.last?.rawLine ?? ""
    try require(lineTimeout.contains("reason=network") && lineTimeout.contains("webdav=timeout"),
                "WebDAV timeout 审计行必须分类为 network（实得 \(lineTimeout)）")

    // 隐私红线：审计 detail 只含固定分类与枚举形态，不携带原始错误描述文本。
    try require(!line500.contains("Server error"),
                "审计 detail 不携带原始错误描述（实得 \(line500)）")
}
