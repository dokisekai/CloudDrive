import Foundation
import FileProvider
import CloudDriveCore
import CloudDriveRecovery

final class FileProviderEnumerator: NSObject, NSFileProviderEnumerator {
    private let enumeratedItemIdentifier: NSFileProviderItemIdentifier
    private let vfs: VirtualFileSystem
    private weak var extensionRef: FileProviderExtension?
    private var activeTask: Task<Void, Never>?
    private var presentationRefreshLoop: Task<Void, Never>?
    private let presentationLoopLock = NSLock()
    private var presentationInvalidated = false

    // Paging is a frozen local presentation, never another remote listing.
    // A token belongs to exactly one live enumerator and sequential page offset.
    private struct PageCursor: Codable {
        let token: UUID
        let offset: Int
    }
    private struct PresentationPageSnapshot {
        let token: UUID
        let items: [FileProviderItem]
        let deferredRefresh: String?
        let anchor: NSFileProviderSyncAnchor?
        let createdAt: Date
        var nextOffset: Int
    }
    private let pageLock = NSLock()
    private var pageSnapshot: PresentationPageSnapshot?
    private var initialEnumerationToken: UUID?
    private var deliveredAnchor: NSFileProviderSyncAnchor?
    private var loadingAnchor: NSFileProviderSyncAnchor?
    private let presentationPageSize = 256
    private var vaultId: String { vfs.vaultId ?? extensionRef?.currentVaultIdentifier ?? "unconfigured" }
    private var state: FileProviderStateStore { FileProviderStateStore(vaultId: vaultId) }

    init(enumeratedItemIdentifier: NSFileProviderItemIdentifier, vfs: VirtualFileSystem, extensionRef: FileProviderExtension? = nil) {
        self.enumeratedItemIdentifier = enumeratedItemIdentifier
        self.vfs = vfs
        self.extensionRef = extensionRef
        super.init()
    }
    func invalidate() {
        activeTask?.cancel(); activeTask = nil
        pageLock.withLock { pageSnapshot = nil; initialEnumerationToken = nil; loadingAnchor = nil }
        presentationLoopLock.withLock {
            presentationInvalidated = true
            presentationRefreshLoop?.cancel(); presentationRefreshLoop = nil
        }
    }
    deinit { presentationRefreshLoop?.cancel() }

    private func identifier(for internalId: String) throws -> NSFileProviderItemIdentifier {
        NSFileProviderItemIdentifier(try vfs.stableItemIdentifier(for: internalId))
    }

    private func parentIdentifier(for internalId: String) throws -> NSFileProviderItemIdentifier {
        if internalId == "ROOT" || internalId == "/" || internalId.isEmpty { return .rootContainer }
        return try identifier(for: internalId)
    }

    private func makeItem(_ item: VirtualFileItem) throws -> FileProviderItem {
        if let ext = extensionRef { return try ext.makeItem(vfsItem: item, isEncrypted: vfs.isEncrypted) }
        return FileProviderItem(vfsItem: item,
                         isEncrypted: vfs.isEncrypted,
                         cacheManager: vfs.cacheManager,
                         syncManager: vfs.syncManager,
                         itemIdentifier: try identifier(for: item.id),
                         parentItemIdentifier: try parentIdentifier(for: item.parentId))
    }

    /// materialized 集合可能仍保存已删除或删除重建前的 Finder ID。全量快照应省略这些
    /// 确定失效的条目以让系统移除它们；数据库故障仍必须上抛，不能伪装成空目录。
    func resolveMaterializedItemIdentifier(_ id: String) throws -> String? {
        do {
            return try vfs.resolveItemIdentifier(id)
        } catch ItemIdentityError.retired, ItemIdentityError.unmapped {
            return nil
        }
    }

    private func listLocalChildren(in directory: String) throws -> [VirtualFileItem] {
        // Working-set enumeration is a local index read for every backend.
        // Walking materialized directory IDs must never spawn remote scans.
        try vfs.listDirectoryFromCache(directoryId: directory)
    }

    private func loadItems() async throws -> (items: [FileProviderItem], deferredRefresh: String?) {
        try Task.checkCancellation()
        if let ext = extensionRef {
            do {
                try await ext.ensureVaultUnlocked()
            } catch VFSError.vaultLocked {
                let center = DistributedNotificationCenter.default()
                center.postNotificationName(
                    NSNotification.Name("net.aabg.CloudDrive.requestUnlock"),
                    object: nil,
                    userInfo: ["vaultId": vaultId],
                    deliverImmediately: true
                )
                throw VFSError.vaultLocked
            }
        }
        let manager = vfs.syncManager
        var items: [String: VirtualFileItem] = [:]
        var deferredRefresh: String?
        if enumeratedItemIdentifier == .workingSet {
            let root = try listLocalChildren(in: "ROOT")
            for item in root { items[item.id] = item }

            // All records here are already scoped to this vault.
            for metadata in try manager.getAllMetadataPersistent() where metadata.syncStatus != .pendingDelete {
                let resolvedId = try vfs.resolveCurrentItemIdentifier(metadata.fileId)
                if try vfs.database.isHiddenFileOwner(resolvedId) { continue }
                if let item = try vfs.getItem(id: resolvedId) { items[item.id] = item }
                else if metadata.syncStatus.needsSync || metadata.syncStatus == .localOnly {
                    if try vfs.isRetiredItemIdentifier(resolvedId) {
                        logWarning(.fileOps, "🧹 FileProviderEnumerator: Skipping retired metadata row in workingSet: \(resolvedId)")
                        continue
                    }
                    items[resolvedId] = VirtualFileItem(id: resolvedId, name: metadata.name, isDirectory: metadata.isDirectory, size: metadata.size, modifiedAt: metadata.localModifiedAt ?? .distantPast, parentId: metadata.parentId, syncStatus: metadata.syncStatus, localPath: metadata.localPath, remotePath: metadata.remotePath, etag: metadata.etag)
                }
            }
            for id in vfs.cacheManager.getAllCachedFileIds() {
                let resolved = try vfs.resolveCurrentItemIdentifier(id)
                if let item = try vfs.getItem(id: resolved) { items[item.id] = item }
            }
            let materializedIds = try state.materializedIds()
            for id in materializedIds {
                guard let resolved = try resolveMaterializedItemIdentifier(id) else { continue }
                if let item = try vfs.getItem(id: resolved) { items[item.id] = item }
            }
            // Baidu working-set enumeration walks local entries only, even when stale.
            // Opening a directory or manually refreshing it still uses the remote path below.
            for id in materializedIds {
                guard let resolved = try resolveMaterializedItemIdentifier(id),
                      let item = try vfs.getItem(id: resolved), item.isDirectory else { continue }
                let children = try listLocalChildren(in: resolved)
                for child in children { items[child.id] = child }
            }
        } else if enumeratedItemIdentifier == .trashContainer {
            guard extensionRef?.usesRecoverableTrash == true else { return ([], nil) }
            let trashItems = try await vfs.systemTrashItems()
            return (try trashItems.map { try makeItem($0) }, nil)
        } else {
            let directory: String
            if enumeratedItemIdentifier == .rootContainer { directory = "ROOT" }
            else { directory = try vfs.resolveItemIdentifier(enumeratedItemIdentifier.rawValue) }
            if try vfs.isManagedSystemDirectory(directory) {
                guard extensionRef?.usesRecoverableTrash == true, let item = try vfs.getItem(id: directory),
                      try vfs.systemTrashPresentation(for: item) != nil else { throw NSFileProviderError(.noSuchItem) }
            }
            let children: [VirtualFileItem]
            let cacheState: String
            let pullSource: String
            let enumTraceId = OperationAuditLog.newTraceId()
            let enumStart = CFAbsoluteTimeGetCurrent()
            let signpostState = PerformanceSignposts.beginInterval(PerformanceSignposts.enumeration, name: "listDirectoryFromWebDAV")
            defer {
                PerformanceSignposts.endInterval(PerformanceSignposts.enumeration, name: "listDirectoryFromWebDAV", signpostState)
            }
            do {
                if let snapshot = try vfs.cachedDirectoryPresentation(directoryId: directory) {
                    children = snapshot.items
                    cacheState = "HIT"
                    pullSource = snapshot.isFresh ? "source=appex,verified-cache" : "source=appex,stale-cache"
                    if !snapshot.isFresh { deferredRefresh = directory }
                } else {
                    children = try await vfs.listDirectoryForFinder(directoryId: directory)
                    cacheState = "MISS"
                    pullSource = "source=appex,remote"
                }
            } catch let error as DirectoryPresentationReadError {
                // Keep Finder's previous namespace. An uncertain or contended
                // cache is neither a cold miss nor an authoritative empty list.
                throw error
            } catch VFSError.vaultLocked {
                let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - enumStart) * 1000)
                OperationAuditLog.record(op: .list, file: "-", path: directory, crypto: vfs.isEncrypted ? "ENCRYPTED" : "PLAIN", result: .fail, detail: "source=appex reason=vaultLocked", traceId: enumTraceId, vaultId: vaultId, durationMs: elapsedMs)
                throw VFSError.vaultLocked
            } catch VFSError.invalidPassword {
                let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - enumStart) * 1000)
                OperationAuditLog.record(op: .list, file: "-", path: directory, crypto: vfs.isEncrypted ? "ENCRYPTED" : "PLAIN", result: .fail, detail: "source=appex reason=invalidPassword", traceId: enumTraceId, vaultId: vaultId, durationMs: elapsedMs)
                throw VFSError.invalidPassword
            } catch {
                try Task.checkCancellation()
                if vfs.usesBaiduDirectoryListing {
                    let cached = try vfs.listDirectoryFromCache(directoryId: directory)
                    // No cached entries does not prove an unlisted remote directory is empty.
                    guard !cached.isEmpty || vfs.hasFreshDirectoryCache(directoryId: directory) else { throw error }
                    children = cached
                } else {
                    let cached = try vfs.listDirectoryFromCache(directoryId: directory)
                    // A failed listing plus an unknown/empty cache is not a successful
                    // empty directory. Keep Finder's previously known namespace intact.
                    guard !cached.isEmpty || vfs.hasFreshDirectoryCache(directoryId: directory) else { throw error }
                    children = cached
                }
                cacheState = "FALLBACK"
                pullSource = "source=appex,cache-fallback"
            }
            let elapsedMs = Int((CFAbsoluteTimeGetCurrent() - enumStart) * 1000)
            OperationAuditLog.record(
                op: .list,
                file: "-",
                path: directory,
                crypto: vfs.isEncrypted ? "ENCRYPTED" : "PLAIN",
                result: cacheState == "FALLBACK" ? .skip : .ok,
                cache: cacheState,
                detail: "\(pullSource) count=\(children.count)",
                traceId: enumTraceId,
                vaultId: vaultId,
                durationMs: elapsedMs
            )
            for child in children { items[child.id] = child }
            // Offline creates can be absent from a successful remote list. Resolve
            // stale S aliases before reading VFS T, and use T's current parent for
            // container ownership; otherwise S and T become duplicate stable IDs.
            for metadata in try manager.getPresentationOverlayMetadataPersistent() where metadata.syncStatus != .pendingDelete && (metadata.syncStatus.needsSync || metadata.syncStatus == .localOnly || metadata.syncStatus.protectsLocalChanges) {
                let resolvedId = try vfs.resolveCurrentItemIdentifier(metadata.fileId)
                if try vfs.database.isHiddenFileOwner(resolvedId) { continue }
                if let child = try vfs.getItem(id: resolvedId) {
                    if child.parentId == directory || (directory == "ROOT" && ["ROOT", "/", ""].contains(child.parentId)) {
                        items[child.id] = child
                    }
                } else if metadata.parentId == directory || (directory == "ROOT" && ["ROOT", "/", ""].contains(metadata.parentId)) {
                    if try vfs.isRetiredItemIdentifier(resolvedId) {
                        logWarning(.fileOps, "🧹 FileProviderEnumerator: Skipping retired metadata row in container \(directory): \(resolvedId)")
                        continue
                    }
                    items[resolvedId] = VirtualFileItem(
                        id: resolvedId,
                        name: metadata.name,
                        isDirectory: metadata.isDirectory,
                        size: metadata.size,
                        modifiedAt: metadata.localModifiedAt ?? Date(),
                        parentId: metadata.parentId,
                        syncStatus: metadata.syncStatus,
                        localPath: metadata.localPath,
                        remotePath: metadata.remotePath,
                        etag: metadata.etag
                    )
                }
            }
        }
        var systemAreaLayout = try vfs.systemAreaPlan()?.layout
        if vfs.isEncrypted, systemAreaLayout == nil,
           items.values.contains(where: { VaultSystemAreaLayout.isReservedRootName($0.name, parentID: $0.parentId) }) {
            // A reader recognizes a valid existing area only when it actually
            // appears in an enumeration; no write or scan when the root is absent.
            do { systemAreaLayout = try await vfs.discoverSystemArea() }
            catch { logWarning(.fileOps, "Management area not adopted; existing directory left visible and unchanged") }
        }
        let visibleItems = try items.values.filter { item in
            let isSystemJunk = item.name == ".DS_Store" || item.name.hasPrefix("._") || item.name == "Thumbs.db" || item.name == "desktop.ini" || item.name == ".thumbnails.catalog"
            if isSystemJunk { return false }
            if try vfs.isManagedSystemItem(item, verifiedLayout: systemAreaLayout) {
                guard extensionRef?.usesRecoverableTrash == true, try vfs.systemTrashPresentation(for: item) != nil else { return false }
            }
            return try manager.getMetadataPersistent(fileId: item.id)?.syncStatus != .pendingDelete
        }.sorted { $0.id < $1.id }
        var byStableIdentifier: [String: (item: FileProviderItem, isCurrent: Bool, internalId: String)] = [:]
        for item in visibleItems {
            var vfsItem = item
            let checkPath = vfsItem.remotePath ?? vfsItem.name
            let isIgnored = IgnoreRuleEngine.shared.shouldIgnore(path: checkPath, name: vfsItem.name, isDirectory: vfsItem.isDirectory, vaultId: vaultId)
            let isUserExcluded = IgnoreRuleEngine.shared.isUserExcluded(vaultId: vaultId, path: vfsItem.name) ||
                                 IgnoreRuleEngine.shared.isUserExcluded(vaultId: vaultId, path: checkPath)
            if (isIgnored || isUserExcluded || vfsItem.name.hasSuffix(".nosync")) && vfsItem.syncStatus != .localOnly {
                vfsItem.syncStatus = .localOnly
            }
            if try vfs.isRetiredItemIdentifier(vfsItem.id) {
                logWarning(.fileOps, "🧹 FileProviderEnumerator: Refusing to publish retired item identifier: \(vfsItem.id)")
                continue
            }
            let fileProviderItem = try makeItem(vfsItem)
            let isCurrent = try vfs.resolveCurrentItemIdentifier(vfsItem.id) == vfsItem.id
            let key = fileProviderItem.itemIdentifier.rawValue
            if let existing = byStableIdentifier[key] {
                // Current VFS T wins over stale metadata/remote-list S. Sorting by
                // internal ID provides a deterministic tie-break without relying
                // on dictionary iteration order.
                if isCurrent && !existing.isCurrent
                    || (isCurrent == existing.isCurrent && vfsItem.id < existing.internalId) {
                    byStableIdentifier[key] = (fileProviderItem, isCurrent, vfsItem.id)
                }
            } else {
                byStableIdentifier[key] = (fileProviderItem, isCurrent, vfsItem.id)
            }
        }
        return (byStableIdentifier.values.map(\.item).sorted {
            $0.itemIdentifier.rawValue < $1.itemIdentifier.rawValue
        }, deferredRefresh)
    }

    func enumerateItems(for observer: NSFileProviderEnumerationObserver, startingAt page: NSFileProviderPage) {
        let byName = page.rawValue == NSFileProviderPage.initialPageSortedByName as Data
        let byDate = page.rawValue == NSFileProviderPage.initialPageSortedByDate as Data
        let isInitial = byName || byDate
        let token = UUID()
        if isInitial {
            pageLock.withLock {
                initialEnumerationToken = token
                pageSnapshot = nil
            }
        }
        activeTask = Task {
            do {
                if isInitial {
                    // Capture the change-log anchor before reading the presentation.
                    // Events committed during loading/paging can subsequently replay.
                    let baseline = vfs.syncManager.currentChangeLogRevision().map { combinedAnchor(sync: $0, retirement: 0) }
                    pageLock.withLock { if initialEnumerationToken == token { loadingAnchor = baseline } }
                    let result = try await loadItems()
                    try Task.checkCancellation()
                    let ordered = result.items.sorted { left, right in
                        if byDate {
                            let lhs = left.contentModificationDate ?? .distantPast
                            let rhs = right.contentModificationDate ?? .distantPast
                            if lhs != rhs { return lhs > rhs }
                        }
                        let comparison = left.filename.localizedStandardCompare(right.filename)
                        if comparison != .orderedSame { return comparison == .orderedAscending }
                        return left.itemIdentifier.rawValue < right.itemIdentifier.rawValue
                    }
                    try pageLock.withLock {
                        guard initialEnumerationToken == token else { throw NSFileProviderError(.syncAnchorExpired) }
                        pageSnapshot = PresentationPageSnapshot(token: token, items: ordered,
                            deferredRefresh: result.deferredRefresh, anchor: baseline, createdAt: Date(), nextOffset: 0)
                    }
                    try deliverPresentationPage(observer: observer, cursor: PageCursor(token: token, offset: 0))
                } else {
                    guard let cursor = try? JSONDecoder().decode(PageCursor.self, from: page.rawValue) else {
                        throw NSFileProviderError(.syncAnchorExpired)
                    }
                    try deliverPresentationPage(observer: observer, cursor: cursor)
                }
            } catch {
                pageLock.withLock { if initialEnumerationToken == token { loadingAnchor = nil } }
                let mappedError: Error = error is CancellationError ? (CocoaError(.userCancelled) as Error) : (mapToFileProviderError(error) as Error)
                if let fpError = mappedError as? NSFileProviderError, fpError.code == .noSuchItem {
                    extensionRef?.signalWorkingSetReconcileIfNeeded(for: enumeratedItemIdentifier)
                }
                observer.finishEnumeratingWithError(mappedError)
                if let cacheError = error as? DirectoryPresentationReadError, case .unconfirmedMembership = cacheError {
                    if enumeratedItemIdentifier == .rootContainer {
                        startPresentationRefreshLoop(directory: "ROOT", immediately: true)
                    } else if enumeratedItemIdentifier != .workingSet && enumeratedItemIdentifier != .trashContainer,
                              let directory = try? vfs.resolveItemIdentifier(enumeratedItemIdentifier.rawValue) {
                        startPresentationRefreshLoop(directory: directory, immediately: true)
                    }
                }
            }
        }
    }

    private func deliverPresentationPage(observer: NSFileProviderEnumerationObserver, cursor: PageCursor) throws {
        try Task.checkCancellation()
        let result: (items: [FileProviderItem], nextPage: NSFileProviderPage?, terminal: Bool, refresh: String?) = try pageLock.withLock {
            guard var snapshot = pageSnapshot, snapshot.token == cursor.token,
                  snapshot.nextOffset == cursor.offset, cursor.offset >= 0, cursor.offset <= snapshot.items.count,
                  Date().timeIntervalSince(snapshot.createdAt) < 300 else {
                throw NSFileProviderError(.syncAnchorExpired)
            }
            let end = min(cursor.offset + presentationPageSize, snapshot.items.count)
            let items = Array(snapshot.items[cursor.offset..<end])
            if end == snapshot.items.count {
                // Mark a completed enumeration only at the final page. Do not
                // turn the first page into a complete folder or duplicate JSON history.
                try state.recordPresentationUpdate(container: enumeratedItemIdentifier.rawValue,
                                                   build: extensionRef?.presentationEpoch ?? 26)
                deliveredAnchor = snapshot.anchor
                pageSnapshot = nil
                loadingAnchor = nil
                return (items, nil, true, snapshot.deferredRefresh)
            }
            snapshot.nextOffset = end
            pageSnapshot = snapshot
            let next = try JSONEncoder().encode(PageCursor(token: snapshot.token, offset: end))
            return (items, NSFileProviderPage(next), false, nil)
        }
        observer.didEnumerate(result.items)
        observer.finishEnumerating(upTo: result.nextPage)
        guard result.terminal else { return }
        if enumeratedItemIdentifier == .workingSet { extensionRef?.resumeRecentPresentationRefresh() }
        else if enumeratedItemIdentifier != .trashContainer { extensionRef?.rememberRecentPresentationDirectory(enumeratedItemIdentifier) }
        // No refresh may race ahead of the frozen enumeration pages.
        if let directory = result.refresh {
            startPresentationRefreshLoop(directory: directory, immediately: true)
        } else if extensionRef != nil, enumeratedItemIdentifier == .rootContainer {
            startPresentationRefreshLoop(directory: "ROOT", immediately: false)
        } else if extensionRef != nil, enumeratedItemIdentifier != .workingSet && enumeratedItemIdentifier != .trashContainer,
                  let directory = try? vfs.resolveItemIdentifier(enumeratedItemIdentifier.rawValue) {
            startPresentationRefreshLoop(directory: directory, immediately: false)
        }
    }
    private func startPresentationRefreshLoop(directory: String, immediately: Bool) {
        presentationLoopLock.lock()
        defer { presentationLoopLock.unlock() }
        guard !presentationInvalidated else { return }
        presentationRefreshLoop?.cancel()
        let container = enumeratedItemIdentifier
        presentationRefreshLoop = Task { [weak extensionRef, vfs] in
            var first = true
            while !Task.isCancelled {
                if !first || !immediately {
                    // Only a live enumerator schedules work; no cold-tree walk.
                    guard extensionRef != nil else { return }
                    do { try await Task.sleep(nanoseconds: 45_000_000_000) }
                    catch { return }
                }
                first = false
                if let ext = extensionRef, ext.vfs !== vfs { return }
                do {
                    if try await vfs.refreshDirectoryPresentationInBackground(directoryId: directory),
                       let ext = extensionRef, ext.vfs === vfs {
                        // Only the durable feed is delivered; an incomplete
                        // listing cannot force an authoritative full refresh.
                        ext.signalEnumeratorDebounced(for: container, renewRecentHint: false)
                        ext.signalEnumeratorDebounced(for: .workingSet, renewRecentHint: false)
                    }
                } catch is CancellationError {
                    return
                } catch {
                    logWarning(.fileOps, "Directory refresh deferred: \(error.localizedDescription)")
                }
                if extensionRef == nil { return }
            }
        }
    }

    // Retirements use their own durable VFS revision. A legacy v2 anchor starts
    // at retirement zero; full snapshots cannot acknowledge an explicit delete.
    private func splitAnchor(_ anchor: NSFileProviderSyncAnchor) throws -> (sync: Data, retirement: Int64) {
        if SyncChangeLogFeed.parseAnchor(anchor.rawValue) != nil { return (anchor.rawValue, 0) }
        guard let value = String(data: anchor.rawValue, encoding: .utf8) else { throw NSFileProviderError(.syncAnchorExpired) }
        let parts = value.split(separator: ":")
        guard parts.count == 3, parts[0] == "v3", let sync = Int64(parts[1]), sync >= 0,
              let retirement = Int64(parts[2]), retirement >= 0 else { throw NSFileProviderError(.syncAnchorExpired) }
        return (SyncChangeLogFeed.makeAnchorData(sync), retirement)
    }

    private func combinedAnchor(sync: Int64, retirement: Int64) -> NSFileProviderSyncAnchor {
        NSFileProviderSyncAnchor(Data("v3:\(sync):\(retirement)".utf8))
    }

    func enumerateChanges(for observer: NSFileProviderChangeObserver, from anchor: NSFileProviderSyncAnchor) {
        activeTask = Task {
            do {
                try Task.checkCancellation()
                // The daemon may request deltas as the first event after an
                // appex restart; bind the current vault before reading its DB.
                if let ext = extensionRef { try await ext.ensureVaultUnlocked() }
                try Task.checkCancellation()
                // App's periodic root/working-set signal can be the first
                // callback after a daemon restart; resume saved hot hints.
                if enumeratedItemIdentifier == .rootContainer || enumeratedItemIdentifier == .workingSet {
                    extensionRef?.resumeRecentPresentationRefresh()
                }
                if enumeratedItemIdentifier == .trashContainer {
                    if extensionRef?.usesRecoverableTrash == true {
                        // Restoring changes container membership, not global
                        // object identity. Re-enumerate on that explicit signal.
                        if try state.claimPresentationUpdate(container: enumeratedItemIdentifier.rawValue, build: extensionRef?.presentationEpoch ?? 29) {
                            throw NSFileProviderError(.syncAnchorExpired)
                        }
                        let items = try await vfs.systemTrashItems().map { try makeItem($0) }
                        if !items.isEmpty { observer.didUpdate(items) }
                    }
                    let deleted = try state.takePermanentTrashDeletions()
                    if !deleted.isEmpty { observer.didDeleteItems(withIdentifiers: deleted) }
                    let revision = vfs.syncManager.currentChangeLogRevision()
                    let next = revision.map { combinedAnchor(sync: $0, retirement: 0) } ?? anchor
                    observer.finishEnumeratingChanges(upTo: next, moreComing: false)
                    return
                }
                if try state.claimPresentationUpdate(container: enumeratedItemIdentifier.rawValue, build: extensionRef?.presentationEpoch ?? 26) {
                    throw NSFileProviderError(.syncAnchorExpired)
                }
                let cursors = try splitAnchor(anchor)
                let retirementBatch = try vfs.database.finderRetirements(after: cursors.retirement)
                let volatileDeletes = extensionRef?.consumePendingRetiredDeletes(for: enumeratedItemIdentifier) ?? []
                let retiredDeletes = Set(retirementBatch.ids).union(volatileDeletes)
                // Independently deliver exact tombstones before even attempting
                // ambiguous legacy events or materializing updated rows.
                if !retiredDeletes.isEmpty {
                    try Task.checkCancellation()
                    let deleted = retiredDeletes.sorted().map(NSFileProviderItemIdentifier.init(rawValue:))
                    observer.didDeleteItems(withIdentifiers: deleted)
                    let delivered = combinedAnchor(sync: SyncChangeLogFeed.parseAnchor(cursors.sync)!, retirement: retirementBatch.revision)
                    observer.finishEnumeratingChanges(upTo: delivered, moreComing: true)
                    logInfo(.fileOps, "FileProvider: Delivered durable retirement events count=\(deleted.count)")
                    return
                }
                if retiredDeletes.isEmpty,
                   (enumeratedItemIdentifier == .rootContainer || enumeratedItemIdentifier == .workingSet),
                   extensionRef?.consumeFullReconcileNeeded(for: enumeratedItemIdentifier) == true {
                    throw NSFileProviderError(.syncAnchorExpired)
                }
                // REQ001-C.2.1.4（AD-106 R-2 一次性切换）：数据源=sync_change_log revision feed（v2 anchor）。
                let manager = vfs.syncManager
                let container: String
                if enumeratedItemIdentifier == .rootContainer {
                    container = SyncChangeLogFeed.rootContainerSentinel
                } else if enumeratedItemIdentifier == .workingSet {
                    container = SyncChangeLogFeed.workingSetContainerSentinel
                } else {
                    container = try vfs.resolveItemIdentifier(enumeratedItemIdentifier.rawValue)
                    if try vfs.isManagedSystemDirectory(container) {
                        guard extensionRef?.usesRecoverableTrash == true, let item = try vfs.getItem(id: container),
                              try vfs.systemTrashPresentation(for: item) != nil else { throw NSFileProviderError(.noSuchItem) }
                    }
                }
                let batch: SyncChangeLogFeed.ChangeBatch
                do {
                    batch = try manager.changeLogChanges(container: container, from: cursors.sync)
                } catch SyncChangeLogFeedError.invalidAnchor {
                    // v1/垃圾 anchor→syncAnchorExpired=系统全量重枚举兜底（NSFileProvider 契约内一次性成本）
                    throw NSFileProviderError(.syncAnchorExpired)
                } catch SyncChangeLogFeedError.deletionIdentityUnavailable {
                    // 删除事件缺少事件期稳定身份，禁止部分交付或误投给同键新对象。
                    throw NSFileProviderError(.syncAnchorExpired)
                } catch SyncChangeLogFeedError.syncItemMissing {
                    // added/updated 缺少权威行，无法证明归属；全量重枚举重建交付基线。
                    throw NSFileProviderError(.syncAnchorExpired)
                }
                try Task.checkCancellation()
                // updated/deleted 必须全部构造成功后才能交付；任何读取或标识错误都禁止推进 anchor。
                // 换键前/后的多条 change_log 必须折叠成同一个稳定 FP 项，避免重复目录项。
                let systemAreaLayout = try vfs.systemAreaPlan()?.layout
                var updatedByIdentifier: [String: FileProviderItem] = [:]
                var changedParents: Set<String> = []
                for objectId in batch.updated {
                    let resolvedId = try vfs.resolveCurrentItemIdentifier(objectId)
                    if let vfsItem = try vfs.getItem(id: resolvedId) {
                        if try vfs.isManagedSystemItem(vfsItem, verifiedLayout: systemAreaLayout) {
                            guard extensionRef?.usesRecoverableTrash == true, try vfs.systemTrashPresentation(for: vfsItem) != nil else { continue }
                        }
                        let item = try makeItem(vfsItem)
                        updatedByIdentifier[item.itemIdentifier.rawValue] = item
                        if enumeratedItemIdentifier == .workingSet { changedParents.insert(vfsItem.parentId) }
                        continue
                    }
                    // 真不存在时，只有能保护本地修改的持久 metadata 才允许补登；其余事件无法证明可交付，
                    // 必须使 anchor 失效，不能静默跳过后把同一 revision 标记为已消费。
                    guard try !vfs.isRetiredItemIdentifier(resolvedId),
                          let metadata = try manager.getMetadataPersistent(fileId: resolvedId),
                          metadata.syncStatus != .pendingDelete,
                          metadata.syncStatus.needsSync || metadata.syncStatus == .localOnly || metadata.syncStatus.protectsLocalChanges else {
                        throw NSFileProviderError(.syncAnchorExpired)
                    }
                    if metadata.isDirectory {
                        vfs.recordOfflineDirectory(id: resolvedId, name: metadata.name, parentId: metadata.parentId, remotePath: metadata.remotePath ?? "")
                    } else {
                        vfs.recordOfflineFile(id: resolvedId, name: metadata.name, parentId: metadata.parentId, size: metadata.size, remotePath: metadata.remotePath ?? "")
                    }
                    guard let vfsItem = try vfs.getItem(id: resolvedId) else {
                        throw NSFileProviderError(.syncAnchorExpired)
                    }
                    if try vfs.isManagedSystemItem(vfsItem, verifiedLayout: systemAreaLayout) {
                            guard extensionRef?.usesRecoverableTrash == true, try vfs.systemTrashPresentation(for: vfsItem) != nil else { continue }
                        }
                    let item = try makeItem(vfsItem)
                    updatedByIdentifier[item.itemIdentifier.rawValue] = item
                    if enumeratedItemIdentifier == .workingSet { changedParents.insert(vfsItem.parentId) }
                }
                // Every durable descendant transfer transition refreshes workingSet.
                // Also publish its exact current ancestor directories so Finder updates
                // their aggregate cloud state, even without a directory's own MKCOL event.
                // Deduplicate ancestor walks across a whole batch of sibling changes.
                if enumeratedItemIdentifier == .workingSet {
                    var visited = Set<String>()
                    for start in changedParents {
                        var cursor = start
                        while !cursor.isEmpty && cursor != "ROOT" && cursor != "/" && visited.insert(cursor).inserted {
                            guard let directory = try vfs.getItem(id: cursor), directory.isDirectory else { break }
                            if try vfs.isManagedSystemItem(directory, verifiedLayout: systemAreaLayout) {
                                guard extensionRef?.usesRecoverableTrash == true, try vfs.systemTrashPresentation(for: directory) != nil else { break }
                            }
                            let stableId = try identifier(for: cursor).rawValue
                            if updatedByIdentifier[stableId] == nil {
                                updatedByIdentifier[stableId] = try makeItem(directory)
                            }
                            cursor = directory.parentId
                        }
                    }
                }
                let updated = updatedByIdentifier.values.sorted { $0.itemIdentifier.rawValue < $1.itemIdentifier.rawValue }
                let deleted = try Set(batch.deleted.map { try identifier(for: $0) })
                    .filter { updatedByIdentifier[$0.rawValue] == nil }
                    .sorted { $0.rawValue < $1.rawValue }
                if !updated.isEmpty { observer.didUpdate(updated) }
                if !deleted.isEmpty { observer.didDeleteItems(withIdentifiers: deleted) }
                let delivered = combinedAnchor(sync: batch.newAnchor, retirement: retirementBatch.revision)
                observer.finishEnumeratingChanges(upTo: delivered, moreComing: false)
            } catch {
                let mappedError: Error = error is CancellationError ? (CocoaError(.userCancelled) as Error) : (mapToFileProviderError(error) as Error)
                if let fpError = mappedError as? NSFileProviderError {
                    if fpError.code == .noSuchItem {
                        extensionRef?.signalWorkingSetReconcileIfNeeded(for: enumeratedItemIdentifier)
                    } else if fpError.code == .syncAnchorExpired {
                        // The system requires a fresh full baseline. Never
                        // persist a retirement acknowledgement merely because
                        // the observer requested currentSyncAnchor afterwards.
                        pageLock.withLock {
                            deliveredAnchor = nil
                            loadingAnchor = nil
                            pageSnapshot = nil
                            initialEnumerationToken = nil
                        }
                    }
                }
                observer.finishEnumeratingWithError(mappedError)
            }
        }
    }
    func currentSyncAnchor(completionHandler: @escaping (NSFileProviderSyncAnchor?) -> Void) {
        // A frozen presentation must not acknowledge changes committed during
        // its loading or page delivery. The next change feed replays from its baseline.
        if let anchor = pageLock.withLock({ pageSnapshot?.anchor ?? loadingAnchor ?? deliveredAnchor }) {
            completionHandler(anchor)
        } else {
            let revision = vfs.syncManager.currentChangeLogRevision()
            completionHandler(revision.map { combinedAnchor(sync: $0, retirement: 0) })
        }
    }
}
