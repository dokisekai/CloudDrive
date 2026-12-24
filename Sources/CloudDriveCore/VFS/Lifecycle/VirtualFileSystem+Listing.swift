import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveStorage

extension VirtualFileSystem {
    /// File Provider 标识是逻辑对象的稳定身份；VFS 密文名/路径换键通过持久映射解析。
    public func resolveItemIdentifier(_ id: String) throws -> String {
        try database.resolveItemIdentifier(id)
    }

    /// 同步、缓存和变更日志使用内部当前键；与 Finder 持有的稳定外部标识分开解析。
    public func resolveCurrentItemIdentifier(_ id: String) throws -> String {
        try database.resolveCurrentItemIdentifier(id)
    }

    public func stableItemIdentifier(for id: String) throws -> String {
        // 外部稳定身份只能来自持久映射。数据库错误必须上抛，禁止把进程内别名
        // 或当前内部键误发布成新的 File Provider 标识。
        try database.stableItemIdentifier(for: id)
    }

    public func isRetiredItemIdentifier(_ id: String) throws -> Bool {
        try database.isRetiredItemIdentifier(id)
    }

    public func resolveLegacyItemIdentifier(_ id: String) throws -> String {
        try database.resolveLegacyItemIdentifier(id)
    }

    public func getItem(id: String) throws -> VirtualFileItem? {
        if isEncrypted, try database.isHiddenFileOwner(id) { return nil }
        if let provider = activeProvider {
            return try provider.getItem(id: id).map { try applyingPersistentSyncState($0) }
        }
        return try fallbackGetItem(id: id).map { try applyingPersistentSyncState($0) }
    }

    func fallbackGetItem(id: String) throws -> VirtualFileItem? {
        // DEF-111：try?→try 裸传播（AD-18 round-31 判例，fail-closed 上抛不吞）。
        // nil 回退=ID 格式兼容链语义保留（真不存在仍逐变体回退），仅消除真实 DB 错误伪装「不存在」。
        var dirRecord = try database.getDirectory(id: id)
        if dirRecord == nil && !id.hasPrefix("/") {
            dirRecord = try database.getDirectory(id: "/\(id)")
        } else if dirRecord == nil && id.hasPrefix("/") {
            dirRecord = try database.getDirectory(id: String(id.dropFirst()))
        }
        if let dir = dirRecord {
            return VirtualFileItem(
                id: dir.id,
                name: dir.name,
                isDirectory: true,
                size: 0,
                modifiedAt: dir.modifiedAt,
                parentId: dir.parentId ?? rootId,
                syncStatus: .synced,
                remotePath: dir.remotePath.isEmpty ? dir.id : dir.remotePath
            )
        }
        
        var fileRecord = try database.getFile(id: id)
        if fileRecord == nil && !id.hasPrefix("file_") {
            fileRecord = try database.getFile(id: "file_\(id)")
        }
        if fileRecord == nil && !id.hasPrefix("/") {
            fileRecord = try database.getFile(id: "/\(id)")
        } else if fileRecord == nil && id.hasPrefix("/") {
            fileRecord = try database.getFile(id: String(id.dropFirst()))
        }
        if let file = fileRecord {
            return VirtualFileItem(
                id: file.id,
                name: file.name,
                isDirectory: false,
                size: file.size,
                modifiedAt: file.modifiedAt,
                parentId: file.parentId,
                syncStatus: .synced,
                remotePath: file.remotePath.isEmpty ? file.id : file.remotePath
            )
        }
        return nil
    }

    /// A stamp is stored inside the existing per-vault encrypted VFS database.
    /// No duplicate item list or cloud metadata is created. A membership witness
    /// ensures an incomplete/rebuilt local index cannot pass as a cached listing.
    private struct DirectoryPresentationStamp: Codable {
        let validatedAt: Date
        let members: [String]
    }

    private func presentationStampKey(directoryId: String) throws -> String {
        let identity: String
        if directoryId == rootId { identity = "ROOT" }
        else {
            guard try database.getDirectory(id: directoryId) != nil else { throw VFSError.vaultNotFound("Directory identity unavailable") }
            identity = try database.stableItemIdentifier(for: directoryId)
        }
        return "directory_presentation_v2:" + identity
    }

    private func presentationMembership(_ items: [VirtualFileItem]) throws -> [String] {
        // Store only the membership witness (stable IDs), not another names/content index.
        try database.itemAliasRepo.stableIdentifiers(forCurrentIDs: items.map(\.id)).sorted()
    }

    private func provePresentationDeparture(stableId: String, directoryId: String) throws -> Bool {
        let current: String
        do { current = try database.resolveItemIdentifier(stableId) }
        catch ItemIdentityError.retired { return true }
        catch ItemIdentityError.unmapped { return false }
        // A moved item keeps its stable identity and a durable current parent.
        // Missing rows, an unresolved hidden owner, and name reuse are not proof.
        if let child = try database.getDirectory(id: current) {
            let parent = child.parentId ?? rootId
            return parent != directoryId && !(directoryId == rootId && (parent == "/" || parent.isEmpty))
        }
        if let child = try database.getFile(id: current) {
            return child.parentId != directoryId && !(directoryId == rootId && (child.parentId == "/" || child.parentId.isEmpty))
        }
        return false
    }

    public func cachedDirectoryPresentation(directoryId: String, now: Date = Date()) throws
        -> (items: [VirtualFileItem], isFresh: Bool)? {
        guard activeProvider != nil else { return nil }
        return try syncManager.withDirectoryPresentationRead {
            let key = try presentationStampKey(directoryId: directoryId)
            guard let raw = try database.vaultSettingsRepo.get(key: key),
                  let data = raw.data(using: .utf8),
                  let stamp = try? JSONDecoder().decode(DirectoryPresentationStamp.self, from: data) else { return nil }
            let items = try database.listChildren(parentId: directoryId)
            let members = try presentationMembership(items)
            let changed = members != stamp.members
            if changed {
                // Accepted local additions and relocations update the index immediately.
                // Do not delay the Finder on a network call just because members changed.
                for missing in Set(stamp.members).subtracting(members) {
                    guard try provePresentationDeparture(stableId: missing, directoryId: directoryId) else {
                        throw DirectoryPresentationReadError.unconfirmedMembership
                    }
                }
            }
            let elapsed = now.timeIntervalSince(stamp.validatedAt)
            return (try items.map { try applyingPersistentSyncState($0) }, !changed && elapsed >= 0 && elapsed <= directoryCacheTTL)
        }
    }

    private func recordDirectoryPresentation(directoryId: String, listing: DirectoryPresentationListing, startedAt: Date) throws {
        guard listing.isComplete else { return }
        try syncManager.withJournalCommit {
            let key = try presentationStampKey(directoryId: directoryId)
            let local = try database.listChildren(parentId: directoryId)
            let witness = try presentationMembership(local)
            guard try presentationMembership(listing.items) == witness else { return }
            // Do not extend freshness using a late/older concurrent response.
            if let raw = try database.vaultSettingsRepo.get(key: key), let data = raw.data(using: .utf8),
               let previous = try? JSONDecoder().decode(DirectoryPresentationStamp.self, from: data),
               previous.validatedAt > startedAt && previous.members == witness { return }
            let stamp = DirectoryPresentationStamp(validatedAt: startedAt, members: witness)
            let data = try JSONEncoder().encode(stamp)
            try database.vaultSettingsRepo.set(key: key, value: String(decoding: data, as: UTF8.self))
        }
    }

    public func hasFreshDirectoryCache(directoryId: String) -> Bool {
        // The former volatile timestamp could certify an unknown empty cache.
        // Only a complete reconciled listing with matching durable membership may.
        (try? cachedDirectoryPresentation(directoryId: directoryId))?.isFresh == true
    }

    /// Returns true only when a bounded, rate-limited background attempt was made.
    /// The caller may notify Finder after completion; this never serves as write proof.
    public func refreshDirectoryPresentationInBackground(directoryId: String) async throws -> Bool {
        do {
            if let cached = try cachedDirectoryPresentation(directoryId: directoryId), cached.isFresh { return false }
        } catch DirectoryPresentationReadError.unconfirmedMembership {
            // Refresh the untrusted projection without returning it to Finder.
        } catch DirectoryPresentationReadError.busy {
            return false
        }
        let started = directoryCacheLock.withLock {
            let now = Date()
            if directoryRefreshLastAttempt.count > 256 {
                directoryRefreshLastAttempt = directoryRefreshLastAttempt.filter {
                    now.timeIntervalSince($0.value) < directoryRefreshBackoff
                }
            }
            guard directoryRefreshInProgress.count < maximumBackgroundDirectoryRefreshes,
                  !directoryRefreshInProgress.contains(directoryId),
                  directoryRefreshLastAttempt[directoryId].map({ now.timeIntervalSince($0) >= directoryRefreshBackoff }) ?? true
            else { return false }
            directoryRefreshInProgress.insert(directoryId)
            directoryRefreshLastAttempt[directoryId] = now
            return true
        }
        guard started else { return false }
        defer { directoryCacheLock.withLock { _ = directoryRefreshInProgress.remove(directoryId) } }
        _ = try await listDirectoryFromWebDAVAsync(directoryId: directoryId)
        return true
    }

    public func listDirectory(directoryId: String) throws -> [VirtualFileItem] {
        // 缓存枚举的持久化错误必须上抛；把故障伪装成空目录会使 Lookup 误报 noSuchItem。
        let cachedItems = try database.listChildren(parentId: directoryId)
        
        directoryCacheLock.lock()
        let lastFetch = directoryCacheTimestamps[directoryId]
        let isStale = lastFetch == nil || Date().timeIntervalSince(lastFetch!) > directoryCacheTTL
        directoryCacheLock.unlock()
        
        if !cachedItems.isEmpty {
            if isStale {
                Task { [weak self] in
                    _ = try? await self?.refreshDirectoryPresentationInBackground(directoryId: directoryId)
                }
            }
            return try cachedItems.map { try applyingPersistentSyncState($0) }
        }
        
        // 方案 A（AD-299）：消除 sync-over-async。缓存空时不再内联等待远端列举——
        // 远端刷新统一走异步变体 listDirectoryFromWebDAVAsync（上方 stale 后台触发 / Enumerator 主路径）。
        // 无 provider 且缓存空 → fail-closed（与异步变体 guard throw 逐字对齐），不静默返回 []。
        guard activeProvider != nil else {
            throw VFSError.vaultNotFound("No active vault mounted")
        }
        return try cachedItems.map { try applyingPersistentSyncState($0) }
    }

    /// Finder's background working set must not schedule a remote refresh.
    public var usesBaiduDirectoryListing: Bool { storageClient is BaiduPanStorageClient }

    public func listDirectoryFromCache(directoryId: String) throws -> [VirtualFileItem] {
        try database.listChildren(parentId: directoryId).map { try applyingPersistentSyncState($0) }
    }

    /// The administration browser checks the actual server, not Finder's
    /// cached namespace or locally accepted changes. Never hide remote errors.
    public func listOnlineDirectory(directoryId: String) async throws -> [VirtualFileItem] {
        guard let provider = activeProvider else { throw VFSError.vaultNotFound("No active vault mounted") }
        let items = try await provider.listOnlineDirectory(directoryId: directoryId)
        guard currentVaultId == provider.vaultId, activeProvider === provider else {
            throw VFSError.vaultNotFound("Vault changed during listing")
        }
        return items
    }

    public func listDirectoryFromWebDAVAsync(directoryId: String) async throws -> [VirtualFileItem] {
        try await fetchDirectoryPresentation(directoryId: directoryId, requireComplete: false)
    }

    /// Finder must never finish a cold enumeration with a partial projection.
    public func listDirectoryForFinder(directoryId: String) async throws -> [VirtualFileItem] {
        try await fetchDirectoryPresentation(directoryId: directoryId, requireComplete: true)
    }

    private func fetchDirectoryPresentation(directoryId: String, requireComplete: Bool) async throws -> [VirtualFileItem] {
        guard let provider = activeProvider else {
            throw VFSError.vaultNotFound("No active vault mounted")
        }
        // All standard drivers coalesce presentation requests for the exact mounted
        // provider and directory. Fresh online-only mutation proofs remain separate.
        let startedAt = Date()
        let listing = try await DirectoryListFlights.shared.run(provider: provider, directoryId: directoryId)
        guard currentVaultId == provider.vaultId, activeProvider === provider else {
            throw VFSError.vaultNotFound("Vault changed during listing")
        }
        let items = try listing.items.map { try applyingPersistentSyncState($0) }
        if listing.isComplete {
            do { try recordDirectoryPresentation(directoryId: directoryId, listing: listing, startedAt: startedAt) }
            catch { logWarning(.sync, "Directory presentation stamp not persisted: \(error.localizedDescription)") }
        }
        if requireComplete && !listing.isComplete {
            throw DirectoryPresentationReadError.unconfirmedMembership
        }
        directoryCacheLock.withLock { directoryCacheTimestamps[directoryId] = Date() }
        return items
    }

    /// Cached database listings contain remote structure, not live sync state.
    /// Overlay durable metadata without treating an arbitrary cache file as proof
    /// that the current remote revision has been downloaded.
    func applyingPersistentSyncState(_ item: VirtualFileItem) throws -> VirtualFileItem {
        let meta = try syncManager.getMetadataPersistent(fileId: item.id)
        let isCached = cacheManager.isCached(fileId: item.id)
        let cachePath = isCached ? cacheManager.localPath(for: item.id).path : nil
        return Self.itemByApplyingSyncMetadata(item, metadata: meta, isCached: isCached, cacheLocalPath: cachePath)
    }

    static func itemByApplyingSyncMetadata(_ item: VirtualFileItem, metadata: FileMetadata?, isCached: Bool = false, cacheLocalPath: String? = nil) -> VirtualFileItem {
        if let metadata {
            let fileExistsAtLocalPath = metadata.localPath.map { FileManager.default.fileExists(atPath: $0) } == true
            let localAvailable = item.isDirectory || fileExistsAtLocalPath || isCached
            let status = metadata.syncStatus == .synced && !localAvailable ? SyncStatus.cloudOnly : metadata.syncStatus
            let protects = status.protectsLocalChanges
            let effectiveLocalPath = fileExistsAtLocalPath ? metadata.localPath : (cacheLocalPath ?? metadata.localPath)
            return VirtualFileItem(id: item.id, name: protects ? metadata.name : item.name, isDirectory: item.isDirectory,
                size: protects ? metadata.size : item.size, modifiedAt: protects ? (metadata.localModifiedAt ?? item.modifiedAt) : item.modifiedAt,
                parentId: protects ? metadata.parentId : item.parentId, syncStatus: status,
                localPath: effectiveLocalPath, remotePath: metadata.remotePath ?? item.remotePath, etag: protects ? metadata.etag : (metadata.remoteETag ?? item.etag ?? metadata.etag))
        }
        let localAvailable = item.isDirectory || isCached
        return VirtualFileItem(id: item.id, name: item.name, isDirectory: item.isDirectory, size: item.size,
            modifiedAt: item.modifiedAt, parentId: item.parentId, syncStatus: localAvailable ? .synced : .cloudOnly,
            localPath: cacheLocalPath, remotePath: item.remotePath, etag: item.etag)
    }

    public func invalidateDirectoryCache(directoryId: String? = nil) {
        directoryCacheLock.lock()
        if let dirId = directoryId {
            directoryCacheTimestamps.removeValue(forKey: dirId)
        } else {
            directoryCacheTimestamps.removeAll()
        }
        directoryCacheLock.unlock()
        if let directoryId {
            do { try database.vaultSettingsRepo.remove(key: presentationStampKey(directoryId: directoryId)) }
            catch { logWarning(.sync, "Directory presentation invalidation failed: \(error.localizedDescription)") }
        } else {
            // A bounded local settings query; remove only presentation stamps, never vault config.
            do {
                for key in try database.vaultSettingsRepo.getAll().keys where key.hasPrefix("directory_presentation_v2:") {
                    try database.vaultSettingsRepo.remove(key: key)
                }
            } catch { logWarning(.sync, "Directory presentation invalidation failed: \(error.localizedDescription)") }
        }
        activeProvider?.invalidateDirectoryCache(directoryId: directoryId)
    }
}

/// Coalesce requests for the same directory on the same mounted provider only.
/// Separate mounts can have different credentials and must never share results.
actor DirectoryListFlights {
    static let shared = DirectoryListFlights()

    private struct Key: Hashable {
        let provider: ObjectIdentifier
        let directoryId: String
    }

    private struct Flight {
        let token: UUID
        let work: Task<Void, Never>
        var waiters: [UUID: CheckedContinuation<DirectoryPresentationListing, Error>]
    }

    private var flights: [Key: Flight] = [:]

    func run(provider: any VFSProvider, directoryId: String) async throws -> DirectoryPresentationListing {
        let key = Key(provider: ObjectIdentifier(provider), directoryId: directoryId)
        let waiter = UUID()
        return try await withTaskCancellationHandler {
            try Task.checkCancellation()
            let result: DirectoryPresentationListing = try await withCheckedThrowingContinuation { continuation in
                if var flight = flights[key] {
                    flight.waiters[waiter] = continuation
                    flights[key] = flight
                } else {
                    let token = UUID()
                    let work = Task {
                        let result: Result<DirectoryPresentationListing, Error>
                        do {
                            try Task.checkCancellation()
                            result = .success(try await provider.listDirectoryPresentation(directoryId: directoryId))
                        } catch {
                            result = .failure(error)
                        }
                        finish(key: key, token: token, result: result)
                    }
                    flights[key] = Flight(token: token, work: work, waiters: [waiter: continuation])
                }
            }
            try Task.checkCancellation()
            return result
        } onCancel: {
            Task { await self.cancel(key: key, waiter: waiter) }
        }
    }

    private func finish(key: Key, token: UUID, result: Result<DirectoryPresentationListing, Error>) {
        guard let flight = flights[key], flight.token == token else { return }
        flights.removeValue(forKey: key)
        for waiter in flight.waiters.values { waiter.resume(with: result) }
    }

    private func cancel(key: Key, waiter: UUID) {
        guard var flight = flights[key], let continuation = flight.waiters.removeValue(forKey: waiter) else { return }
        if flight.waiters.isEmpty {
            flights.removeValue(forKey: key)
            flight.work.cancel()
        } else {
            flights[key] = flight
        }
        continuation.resume(throwing: CancellationError())
    }
}
