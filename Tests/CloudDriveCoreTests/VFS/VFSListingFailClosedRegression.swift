import Foundation
import FileProvider
@testable import CloudDriveFileProvider
@testable import CloudDriveSync
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveStorage
@testable import CloudDriveCore

// DEF-061 回归套件：VirtualFileSystem+Listing fail-closed 化 + sync-over-async 消除
//
// 任务定位：AD-299 方案 A 批准 —— 同步 listDirectory 消除 semaphore sync-over-async（L81-97 删除），
// L99 无 provider 且缓存空由静默返回 [] 改为 throw VFSError.vaultNotFound（与异步变体 guard 逐字对齐）。
//
// 覆盖断言（对应分析 §5 T-1/T-2/T-4/T-5/T-6/T-7/T-8/T-9/T-10）：
//   T-1  动态：activeProvider == nil + DB 缓存空 → listDirectory 抛 VFSError.vaultNotFound（非返回 []）
//   T-2  动态：activeProvider == nil + DB 缓存非空 → 返回缓存 items（fail-closed 仅裁「无 provider 且空缓存」）
//   T-4  静态：Listing.swift 零命中 DispatchSemaphore / Task.detached / DirectoryListingResultBox
//   T-5  静态：Listing.swift 零命中 import CryptomatorCryptoLib
//   T-6  静态：Listing.swift listDirectory 函数体内含 throw VFSError.vaultNotFound("No active vault mounted")
//   T-7  动态：有 provider + DB 缓存空 → listDirectory 即时返回 []（无 15s wait），provider.listDirectory 零调用
//   T-8  动态：有 provider + DB 缓存非空 + stale → 返回缓存且后台 Task 触发 provider.listDirectory（异步非阻塞）
//   T-9  静态钉板：applyingPersistentSyncState / itemByApplyingSyncMetadata 逻辑保持（synced→cloudOnly 降级语义）
//   T-10 静态钉板：listDirectoryForThumbnails 委托 listDirectoryFromWebDAVAsync（无 provider 仍抛 vaultNotFound）
//
// T-3（Enumerator 集成 finishEnumeratingWithError）由 R-2 静态核验覆盖（见 impl-notes §4），本套件不重复。
// 夹具范式：MountUnlockRegression（verify 计数器 + readSource 静态断言 + UUID 键空间隔离）。
// 键空间隔离（learnings #60）：全部 vaultId/db 文件名均 UUID 唯一，defer 清理 vault 目录。

private enum VFSListingFailClosedFailure: Error { case regression(String) }

/// 最小 VFSProvider 桩：仅 listDirectory 有意义，其余写/删操作抛 notSupported（本套件不触及）。
/// 线程安全：listDirectoryCallCount 经 NSLock 保护（后台 Task 跨线程读写）。
private final class ListingStubProvider: VFSProvider, @unchecked Sendable {
    let vaultId: String
    let isEncrypted: Bool = false
    let rootId: String = "ROOT"
    var stubItems: [VirtualFileItem] = []
    var listDirectoryShouldThrow: Error?
    var listingIsComplete = false
    var delayNanoseconds: UInt64 = 0

    private let counterLock = NSLock()
    private var _listDirectoryCallCount = 0
    var listDirectoryCallCount: Int { counterLock.withLock { _listDirectoryCallCount } }

    init(vaultId: String) { self.vaultId = vaultId }

    func getItem(id: String) throws -> VirtualFileItem? { nil }

    func listDirectory(directoryId: String, forceRefresh: Bool) async throws -> [VirtualFileItem] {
        counterLock.withLock { _listDirectoryCallCount += 1 }
        if delayNanoseconds > 0 { try await Task.sleep(nanoseconds: delayNanoseconds) }
        if let error = listDirectoryShouldThrow { throw error }
        return stubItems
    }

    func listDirectoryPresentation(directoryId: String) async throws -> DirectoryPresentationListing {
        DirectoryPresentationListing(items: try await listDirectory(directoryId: directoryId, forceRefresh: true), isComplete: listingIsComplete)
    }

    func createDirectory(name: String, parentId: String) async throws -> VirtualFileItem { throw StorageError.notSupported("ListingStubProvider") }
    func uploadFile(localURL: URL, name: String, parentId: String) async throws -> VirtualFileItem { throw StorageError.notSupported("ListingStubProvider") }
    func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws { throw StorageError.notSupported("ListingStubProvider") }
    func delete(itemId: String) async throws { throw StorageError.notSupported("ListingStubProvider") }
    func moveItem(itemId: String, newParentId: String, newName: String?) async throws -> VirtualFileItem { throw StorageError.notSupported("ListingStubProvider") }
    func copyItem(itemId: String, newParentId: String, newName: String?) async throws -> VirtualFileItem { throw StorageError.notSupported("ListingStubProvider") }
    func modifyFile(fileId: String, newContent: URL) async throws -> VirtualFileItem { throw StorageError.notSupported("ListingStubProvider") }
    func invalidateDirectoryCache(directoryId: String?) {}
}

private final class DirectoryCacheTestObserver: NSObject, NSFileProviderEnumerationObserver {
    private let lock = NSLock()
    private var result: (Int, Error?)?
    private var count = 0
    func didEnumerate(_ updatedItems: [NSFileProviderItem]) { lock.withLock { count += updatedItems.count } }
    func finishEnumerating(upTo nextPage: NSFileProviderPage?) { lock.withLock { result = (count, nil) } }
    func finishEnumeratingWithError(_ error: Error) { lock.withLock { result = (count, error) } }
    func snapshot() -> (Int, Error?)? { lock.withLock { result } }
}

private final class DirectoryPagingTestObserver: NSObject, NSFileProviderEnumerationObserver {
    private let lock = NSLock()
    private var ids: [String] = []
    private var pageSizes: [Int] = []
    private var finished = false
    private var failure: Error?
    var onNext: ((NSFileProviderPage) -> Void)?
    func didEnumerate(_ updatedItems: [NSFileProviderItem]) {
        lock.withLock {
            ids += updatedItems.map { $0.itemIdentifier.rawValue }
            pageSizes.append(updatedItems.count)
        }
    }
    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        if let nextPage { onNext?(nextPage) }
        else { lock.withLock { finished = true } }
    }
    func finishEnumeratingWithError(_ error: Error) {
        lock.withLock { failure = error; finished = true }
    }
    func result() -> (ids: [String], sizes: [Int], failure: Error?)? {
        lock.withLock { finished ? (ids, pageSizes, failure) : nil }
    }
}

func runVFSListingFailClosedRegressionTests() async throws {
    print("""

    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    🧪 Running VFS Listing Fail-Closed Regressions (DEF-061)
    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    """)

    // 由 #filePath 推导仓库根：Tests/CloudDriveCoreTests/X.swift → Tests/ → 仓库根
    let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent()   // Tests/CloudDriveCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // 仓库根

    var passed = 0
    var failed = 0
    var failureMessages: [String] = []

    func verify(_ id: String, _ ok: Bool, _ message: String) {
        if ok {
            print("✅ \(id): \(message)")
            passed += 1
        } else {
            print("❌ \(id): \(message)")
            failureMessages.append("\(id) — \(message)")
            failed += 1
        }
    }

    func readSource(_ relativePath: String) -> String {
        let url = repoRoot.appendingPathComponent(relativePath)
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    let fm = FileManager.default

    // ──────────────────────────────────────────────────────────────
    // T-4（静态）：Listing.swift 零命中 DispatchSemaphore / Task.detached / DirectoryListingResultBox
    // ──────────────────────────────────────────────────────────────
    let listing = readSource("Sources/CloudDriveCore/VFS/Lifecycle/VirtualFileSystem+Listing.swift")
    verify("T-4",
           !listing.contains("DispatchSemaphore")
            && !listing.contains("Task.detached")
            && !listing.contains("DirectoryListingResultBox"),
           "sync-over-async 三件套已消除：DispatchSemaphore/Task.detached/DirectoryListingResultBox 零命中")

    // ──────────────────────────────────────────────────────────────
    // T-5（静态）：Listing.swift 零命中 import CryptomatorCryptoLib（未使用 import 已删）
    // ──────────────────────────────────────────────────────────────
    verify("T-5",
           !listing.contains("import CryptomatorCryptoLib"),
           "未使用 import CryptomatorCryptoLib 已删除（文件仅用 Foundation + CloudDriveContracts）")

    // ──────────────────────────────────────────────────────────────
    // T-6（静态）：listDirectory 函数体内含 throw VFSError.vaultNotFound("No active vault mounted")
    //   与异步变体 guard throw 逐字对齐（fail-closed 锚）
    // ──────────────────────────────────────────────────────────────
    verify("T-6",
           listing.contains("guard activeProvider != nil else {")
            && listing.contains("throw VFSError.vaultNotFound(\"No active vault mounted\")"),
           "同步变体无 provider 且缓存空 → throw VFSError.vaultNotFound（与异步变体 guard 逐字对齐）")

    // ──────────────────────────────────────────────────────────────
    // T-9（静态钉板）：applyingPersistentSyncState / itemByApplyingSyncMetadata 逻辑保持
    //   synced→cloudOnly 降级 + protectsLocalChanges 覆盖语义零改动
    // ──────────────────────────────────────────────────────────────
    verify("T-9",
           listing.contains("func applyingPersistentSyncState(_ item: VirtualFileItem) throws -> VirtualFileItem")
            && listing.contains("metadata.syncStatus == .synced && !localAvailable ? SyncStatus.cloudOnly : metadata.syncStatus")
            && listing.contains("let protects = status.protectsLocalChanges"),
           "applyingPersistentSyncState/itemByApplyingSyncMetadata 钉板在（synced→cloudOnly 降级 + protectsLocalChanges 覆盖语义保持）")

    // ──────────────────────────────────────────────────────────────
    // T-10（静态钉板）：listDirectoryForThumbnails 委托 listDirectoryFromWebDAVAsync（无 provider 仍抛 vaultNotFound）
    //   本修不动该委托，回归保护
    // ──────────────────────────────────────────────────────────────
    let vfsSrc = readSource("Sources/CloudDriveCore/VirtualFileSystem.swift")
    let thumbnailTransport = vfsSrc.components(separatedBy: "// MARK: - Disabled legacy thumbnail transport").last?
        .components(separatedBy: "// MARK: - VaultIgnoreVFSDelegate Conformance").first ?? ""
    verify("T-10",
           thumbnailTransport.components(separatedBy: "throw CocoaError(.featureUnsupported)").count == 4
            && !thumbnailTransport.contains("try await"),
           "Legacy thumbnail listing, download and upload must not call storage")

    // ──────────────────────────────────────────────────────────────
    // T-1（动态）：activeProvider == nil + 已初始化的 DB 空缓存 → listDirectory 抛 VFSError.vaultNotFound
    //   未打开/损坏的数据库现在必须上抛持久化错误，不能再折叠成空缓存；本项只验证合法空缓存语义。
    // ──────────────────────────────────────────────────────────────
    let vid1 = "vfslist-fc-\(UUID().uuidString.prefix(8))"
    let vfs1 = VirtualFileSystem(vaultId: vid1)
    defer { try? fm.removeItem(at: CloudDrivePaths.vaultDirectory(for: vid1)) }
    try vfs1.database.initialize(vaultId: vid1, basePath: fm.temporaryDirectory.path)

    var t1ThrewVaultNotFound = false
    var t1ThrewOther = false
    do {
        _ = try vfs1.listDirectory(directoryId: "ROOT")
    } catch VFSError.vaultNotFound {
        t1ThrewVaultNotFound = true
    } catch {
        t1ThrewOther = true
    }
    verify("T-1",
           t1ThrewVaultNotFound && !t1ThrewOther,
           "无 provider + 缓存空 → throw VFSError.vaultNotFound（实测 vaultNotFound=\(t1ThrewVaultNotFound) other=\(t1ThrewOther)），非静默返回 []")

    // ──────────────────────────────────────────────────────────────
    // T-2（动态）：activeProvider == nil + DB 缓存非空 → 返回缓存 items
    //   夹具：fresh VFS + database.initialize（建表）+ insertDirectory（seed 缓存）；activeProvider 保持 nil
    // ──────────────────────────────────────────────────────────────
    let vid2 = "vfslist-fc-\(UUID().uuidString.prefix(8))"
    let vfs2 = VirtualFileSystem(vaultId: vid2)
    defer { try? fm.removeItem(at: CloudDrivePaths.vaultDirectory(for: vid2)) }
    try vfs2.database.initialize(vaultId: vid2, basePath: fm.temporaryDirectory.path)
    try vfs2.database.insertDirectory(id: "fc-child-2", name: "child2", parentId: "ROOT", encryptedId: "enc2", remotePath: "/child2")

    var t2Items: [VirtualFileItem] = []
    var t2Threw = false
    do {
        t2Items = try vfs2.listDirectory(directoryId: "ROOT")
    } catch {
        t2Threw = true
    }
    verify("T-2",
           !t2Threw && t2Items.count == 1 && t2Items.first?.id == "fc-child-2",
           "无 provider + 缓存非空 → 返回缓存 items（实测 count=\(t2Items.count) first=\(t2Items.first?.id ?? "nil") threw=\(t2Threw)），fail-closed 仅裁空缓存+无 provider")

    // ──────────────────────────────────────────────────────────────
    // T-7（动态）：有 provider + 已初始化的 DB 空缓存 → listDirectory 即时返回 []（无 15s wait），provider.listDirectory 零调用
    //   方案 A：同步变体不再内联调 provider；远端列举走异步变体。合法空缓存 → return []（空 map）。
    // ──────────────────────────────────────────────────────────────
    let vid7 = "vfslist-fc-\(UUID().uuidString.prefix(8))"
    let vfs7 = VirtualFileSystem(vaultId: vid7)
    defer { try? fm.removeItem(at: CloudDrivePaths.vaultDirectory(for: vid7)) }
    try vfs7.database.initialize(vaultId: vid7, basePath: fm.temporaryDirectory.path)
    let stub7 = ListingStubProvider(vaultId: vid7)
    vfs7.activeProvider = stub7   // @testable 注入（storageClient nil → didSet 早退无副作用）

    let t7Start = Date()
    var t7Items: [VirtualFileItem] = []
    var t7Threw = false
    do {
        t7Items = try vfs7.listDirectory(directoryId: "ROOT")
    } catch {
        t7Threw = true
    }
    let t7Elapsed = Date().timeIntervalSince(t7Start)
    verify("T-7",
           !t7Threw && t7Items.isEmpty && t7Elapsed < 5.0 && stub7.listDirectoryCallCount == 0,
           "有 provider + 缓存空 → 即时返回 []（empty=\(t7Items.isEmpty) elapsed=\(String(format: "%.3f", t7Elapsed))s provider调用=\(stub7.listDirectoryCallCount)），无 15s semaphore wait")

    // ──────────────────────────────────────────────────────────────
    // T-8（动态）：有 provider + DB 缓存非空 + stale → 返回缓存且后台 Task 触发 provider.listDirectory
    //   stale 触发：directoryCacheTimestamps 无记录 → lastFetch == nil → isStale == true → L66-68 后台 Task
    //   后台 Task 调 listDirectoryFromWebDAVAsync → provider.listDirectory（stub 计数器 +1）
    // ──────────────────────────────────────────────────────────────
    let vid8 = "vfslist-fc-\(UUID().uuidString.prefix(8))"
    let vfs8 = VirtualFileSystem(vaultId: vid8)
    defer { try? fm.removeItem(at: CloudDrivePaths.vaultDirectory(for: vid8)) }
    try vfs8.database.initialize(vaultId: vid8, basePath: fm.temporaryDirectory.path)
    try vfs8.database.insertDirectory(id: "fc-child-8", name: "child8", parentId: "ROOT", encryptedId: "enc8", remotePath: "/child8")
    let stub8 = ListingStubProvider(vaultId: vid8)
    stub8.stubItems = [VirtualFileItem(id: "fc-child-8", name: "child8", isDirectory: true, size: 0, modifiedAt: Date(), parentId: "ROOT", remotePath: "/child8")]
    vfs8.activeProvider = stub8

    let t8Start = Date()
    var t8Items: [VirtualFileItem] = []
    var t8Threw = false
    do {
        t8Items = try vfs8.listDirectory(directoryId: "ROOT")
    } catch {
        t8Threw = true
    }
    let t8SyncElapsed = Date().timeIntervalSince(t8Start)
    // 后台 Task 异步触发 provider.listDirectory；轮询确认（最长 ~2s）
    var t8BgCalled = false
    for _ in 0..<20 {
        if stub8.listDirectoryCallCount >= 1 { t8BgCalled = true; break }
        try await Task.sleep(nanoseconds: 100_000_000)  // 0.1s
    }
    verify("T-8",
           !t8Threw && !t8Items.isEmpty && t8Items.first?.id == "fc-child-8" && t8SyncElapsed < 5.0 && t8BgCalled,
           "有 provider + 缓存非空 + stale → 返回缓存（count=\(t8Items.count) syncElapsed=\(String(format: "%.3f", t8SyncElapsed))s）+ 后台 Task 触发 provider.listDirectory（bgCalled=\(t8BgCalled) count=\(stub8.listDirectoryCallCount)）")

    // Persistent completed directory snapshots, including known empty versus unknown.
    verify("CACHE-1", try vfs7.cachedDirectoryPresentation(directoryId: "ROOT") == nil,
           "An unlisted empty folder has no trusted cache")
    _ = try await vfs7.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
    verify("CACHE-2", try vfs7.cachedDirectoryPresentation(directoryId: "ROOT") == nil,
           "An incomplete server listing cannot certify an empty folder")
    var rejectedColdPartial = false
    do { _ = try await vfs7.listDirectoryForFinder(directoryId: "ROOT") }
    catch DirectoryPresentationReadError.unconfirmedMembership { rejectedColdPartial = true }
    verify("CACHE-14", rejectedColdPartial, "A cold Finder enumeration rejects an incomplete result")
    stub7.listingIsComplete = true
    _ = try await vfs7.listDirectoryForFinder(directoryId: "ROOT")
    let knownEmpty = try vfs7.cachedDirectoryPresentation(directoryId: "ROOT")
    verify("CACHE-3", knownEmpty?.items.isEmpty == true && knownEmpty?.isFresh == true,
           "A complete reconciled empty folder is cached")
    verify("CACHE-4", try vfs8.cachedDirectoryPresentation(directoryId: "ROOT") == nil,
           "The same ROOT in another vault has an independent stamp")

    stub8.listingIsComplete = true
    _ = try await vfs8.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
    let cached = try vfs8.cachedDirectoryPresentation(directoryId: "ROOT")
    verify("CACHE-5", cached?.items.count == 1 && cached?.isFresh == true,
           "Completed nonempty listing produces a durable cache")
    let reopened = VirtualFileSystem(vaultId: vid8)
    try reopened.database.initialize(vaultId: vid8, basePath: fm.temporaryDirectory.path)
    let slow = ListingStubProvider(vaultId: vid8)
    slow.stubItems = stub8.stubItems
    slow.listingIsComplete = true
    slow.delayNanoseconds = 2_000_000_000
    reopened.activeProvider = slow
    verify("CACHE-6", try reopened.cachedDirectoryPresentation(directoryId: "ROOT")?.items.count == 1 && slow.listDirectoryCallCount == 0,
           "Reopened VFS reads persisted directory membership with zero server requests")

    let key = "directory_presentation_v2:ROOT"
    let raw = try reopened.database.vaultSettingsRepo.get(key: key)!
    var stamp = try JSONSerialization.jsonObject(with: Data(raw.utf8)) as! [String: Any]
    stamp["validatedAt"] = Date(timeIntervalSinceNow: -90).timeIntervalSinceReferenceDate
    let stampData = try JSONSerialization.data(withJSONObject: stamp)
    try reopened.database.vaultSettingsRepo.set(key: key, value: String(decoding: stampData, as: UTF8.self))
    // Real NSFileProvider enumeration callback, followed by a deliberately slow refresh.
    let observer = DirectoryCacheTestObserver()
    let enumerator = FileProviderEnumerator(enumeratedItemIdentifier: .rootContainer, vfs: reopened)
    let started = Date()
    enumerator.enumerateItems(for: observer, startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data))
    for _ in 0..<100 {
        if observer.snapshot() != nil { break }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    let observed = observer.snapshot()
    verify("CACHE-7", observed?.0 == 1 && observed?.1 == nil && Date().timeIntervalSince(started) < 1.5,
           "Finder observer receives the cached page before the simulated 2-second remote response")
    for _ in 0..<60 {
        if (try? reopened.cachedDirectoryPresentation(directoryId: "ROOT"))?.isFresh == true { break }
        try await Task.sleep(nanoseconds: 100_000_000)
    }
    let refreshedSnapshot = try reopened.cachedDirectoryPresentation(directoryId: "ROOT")
    verify("CACHE-8", slow.listDirectoryCallCount == 1 && refreshedSnapshot?.isFresh == true,
           "Background refresh completes and updates the persisted timestamp")

    slow.delayNanoseconds = 250_000_000
    let callsBefore = slow.listDirectoryCallCount
    async let first = reopened.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
    async let second = reopened.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
    _ = try await (first, second)
    verify("CACHE-9", slow.listDirectoryCallCount == callsBefore + 1,
           "Concurrent presentation requests for one directory share a remote listing")

    let leaseURL = reopened.syncManager.service.queue.persistenceURL.appendingPathExtension("commit.lock").standardizedFileURL.resolvingSymlinksInPath()
    if let lease = try SyncFileLease(url: leaseURL, nonBlocking: true) {
        let leaseStart = Date()
        var busy = false
        do { _ = try reopened.cachedDirectoryPresentation(directoryId: "ROOT") }
        catch DirectoryPresentationReadError.busy { busy = true }
        lease.release()
        verify("CACHE-10", busy && Date().timeIntervalSince(leaseStart) < 0.5,
               "A contended commit lease returns immediately without replay or remote I/O")
    } else {
        verify("CACHE-10", false, "Could not acquire isolated test commit lease")
    }
    // Accepted local membership growth updates presentation without a remote round trip.
    try reopened.database.insertDirectory(id: "fc-child-new", name: "new", parentId: "ROOT", encryptedId: "new", remotePath: "/new")
    let changed = try reopened.cachedDirectoryPresentation(directoryId: "ROOT")
    verify("CACHE-11", changed?.items.count == 2 && changed?.isFresh == false,
           "New local index member is visible immediately and triggers refresh")
    // A stable directory moved out of ROOT is verified by its actual new parent.
    let oldIdentity = try reopened.database.stableItemIdentifier(for: "fc-child-8")
    try reopened.database.moveDirectory(oldId: "fc-child-8", newId: "fc-child-8", newName: "child8", newParentId: "fc-child-new", newRemotePath: "/new/child8")
    let afterMove = try reopened.cachedDirectoryPresentation(directoryId: "ROOT")
    let movedIdentity = try reopened.database.stableItemIdentifier(for: "fc-child-8")
    verify("CACHE-15", afterMove?.items.map(\.id) == ["fc-child-new"] && movedIdentity == oldIdentity,
           "Verified move changes the source listing while retaining the moved directory identity")
    try reopened.database.moveDirectory(oldId: "fc-child-8", newId: "fc-child-8", newName: "child8", newParentId: "ROOT", newRemotePath: "/child8")
    // Fault injection only: remove a row without retiring its logical identity.
    try reopened.database.connection.execute(sql: "DELETE FROM directories WHERE id='fc-child-8';")
    var unknownDepartureRejected = false
    do { _ = try reopened.cachedDirectoryPresentation(directoryId: "ROOT") }
    catch DirectoryPresentationReadError.unconfirmedMembership { unknownDepartureRejected = true }
    verify("CACHE-12", unknownDepartureRejected,
           "Missing cached row without identity retirement or verified move is not published")
    enumerator.invalidate()

    // Indexed overlay query must match the previously used status predicate exactly.
    let overlayStatuses: [SyncStatus] = [.localOnly, .cloudOnly, .synced, .uploading, .downloading, .conflict, .pendingUpload, .pendingDelete, .error, .partialUpload, .partialDownload, .verifying, .locked, .pendingMove, .temporary]
    for status in overlayStatuses {
        try vfs7.syncManager.updateMetadataPersistent(FileMetadata(fileId: "overlay-\(status.rawValue)", name: status.rawValue, parentId: "ROOT", isDirectory: false, syncStatus: status))
    }
    let old = try vfs7.syncManager.getAllMetadataPersistent().filter { $0.syncStatus != .pendingDelete && ($0.syncStatus.needsSync || $0.syncStatus == .localOnly || $0.syncStatus.protectsLocalChanges) }.map(\.fileId).sorted()
    let new = try vfs7.syncManager.getPresentationOverlayMetadataPersistent().map(\.fileId).sorted()
    verify("CACHE-13", old == new, "Indexed status query preserves exactly the previous overlay predicate")

    // Large directory: one batched identity witness, no network on cached read.
    for i in 0..<1000 {
        let id = "bulk-\(i)"
        try vfs7.database.insertFile(id: id, name: id, parentId: "ROOT", size: 0, encryptedName: id, remotePath: "/"+id)
    }
    stub7.stubItems = try vfs7.database.listChildren(parentId: "ROOT")
    _ = try await vfs7.listDirectoryForFinder(directoryId: "ROOT")
    let calls = stub7.listDirectoryCallCount
    let bulkStart = Date()
    let bulk = try vfs7.cachedDirectoryPresentation(directoryId: "ROOT")
    let bulkElapsed = Date().timeIntervalSince(bulkStart)
    verify("CACHE-16", bulk?.items.count == 1000 && stub7.listDirectoryCallCount == calls && bulkElapsed < 5,
           "1000-child cached index read, no network, elapsed=\(bulkElapsed)s")

    // Actual observer pagination: frozen snapshot, exact no-duplicate delivery,
    // and the anchor cannot acknowledge a later local change during paging.
    let pageVault = "vfslist-page-\(UUID().uuidString)"
    let pagedVFS = VirtualFileSystem(vaultId: pageVault)
    defer { try? fm.removeItem(at: CloudDrivePaths.vaultDirectory(for: pageVault)) }
    try pagedVFS.database.initialize(vaultId: pageVault, basePath: fm.temporaryDirectory.path)
    let pageStub = ListingStubProvider(vaultId: pageVault)
    pageStub.listingIsComplete = true
    for i in 0..<520 {
        let id = "page-\(i)"
        try pagedVFS.database.insertFile(id: id, name: id, parentId: "ROOT", size: 0, encryptedName: id, remotePath: "/"+id)
    }
    pageStub.stubItems = try pagedVFS.database.listChildren(parentId: "ROOT")
    pagedVFS.activeProvider = pageStub
    _ = try await pagedVFS.listDirectoryForFinder(directoryId: "ROOT")
    let pageBaseline = pagedVFS.syncManager.currentChangeLogRevision()
    let pageCalls = pageStub.listDirectoryCallCount
    let pagedEnumerator = FileProviderEnumerator(enumeratedItemIdentifier: .rootContainer, vfs: pagedVFS)
    let pagingObserver = DirectoryPagingTestObserver()
    var injected = false
    pagingObserver.onNext = { next in
        if !injected {
            injected = true
            do {
                try pagedVFS.database.insertFile(id: "later", name: "later", parentId: "ROOT", size: 0, encryptedName: "later", remotePath: "/later")
                let later = VirtualFileItem(id: "later", name: "later", isDirectory: false, size: 0, modifiedAt: Date(), parentId: "ROOT", remotePath: "/later")
                try pagedVFS.syncManager.recordEnumeratedItems([later])
            } catch { pagingObserver.finishEnumeratingWithError(error); return }
        }
        pagedEnumerator.enumerateItems(for: pagingObserver, startingAt: next)
    }
    pagedEnumerator.enumerateItems(for: pagingObserver, startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data))
    for _ in 0..<500 {
        if pagingObserver.result() != nil { break }
        try await Task.sleep(nanoseconds: 20_000_000)
    }
    let pageResult = pagingObserver.result()
    let expectedIDs = Set(try pageStub.stubItems.map { try pagedVFS.database.stableItemIdentifier(for: $0.id) })
    verify("CACHE-17", pageResult?.failure == nil && pageResult?.sizes == [256, 256, 8]
           && pageResult?.ids.count == 520 && Set(pageResult?.ids ?? []) == expectedIDs
           && pageStub.listDirectoryCallCount == pageCalls,
           "520-item Finder presentation is frozen across three pages without remote relisting")
    var delivered: NSFileProviderSyncAnchor?
    pagedEnumerator.currentSyncAnchor { delivered = $0 }
    let afterPageRevision = pagedVFS.syncManager.currentChangeLogRevision()
    let expectedAnchor = pageBaseline.map { "v3:\($0):0" }
    verify("CACHE-18", delivered.flatMap { String(data: $0.rawValue, encoding: .utf8) } == expectedAnchor
           && (afterPageRevision ?? 0) > (pageBaseline ?? 0),
           "Change committed during paging remains after the presented baseline")
    let invalidObserver = DirectoryCacheTestObserver()
    pagedEnumerator.enumerateItems(for: invalidObserver, startingAt: NSFileProviderPage(Data("invalid-page".utf8)))
    for _ in 0..<100 {
        if invalidObserver.snapshot() != nil { break }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    verify("CACHE-19", (invalidObserver.snapshot()?.1 as? NSFileProviderError)?.code == .syncAnchorExpired,
           "Invalid/expired page token restarts enumeration, never an empty directory")
    pagedEnumerator.invalidate()
    pagingObserver.onNext = nil

    // The OS may discard a directory enumerator before the next remote change.
    // Access hints instead survive a new store/process, remain isolated, and
    // never renew merely because the background scheduler reads them.
    let hotVault = "vfslist-recent-\(UUID().uuidString)"
    let otherHotVault = "vfslist-recent-other-\(UUID().uuidString)"
    defer { try? fm.removeItem(at: CloudDrivePaths.vaultDirectory(for: hotVault)); try? fm.removeItem(at: CloudDrivePaths.vaultDirectory(for: otherHotVault)) }
    let hot = FileProviderStateStore(vaultId: hotVault)
    let now = Date()
    for i in 0..<12 { try hot.rememberRecentPresentationDirectory("recent-\(i)", now: now.addingTimeInterval(Double(i))) }
    let reopenedHot = FileProviderStateStore(vaultId: hotVault)
    verify("CACHE-20", try reopenedHot.recentPresentationDirectoryIDs(now: now.addingTimeInterval(20)) == (4..<12).reversed().map { "recent-\($0)" },
           "Recent access hints survive reopen and retain only eight newest exact stable IDs")
    try hot.rememberRecentPresentationDirectory(NSFileProviderItemIdentifier.workingSet.rawValue, now: now.addingTimeInterval(30))
    try hot.rememberRecentPresentationDirectory(NSFileProviderItemIdentifier.trashContainer.rawValue, now: now.addingTimeInterval(30))
    verify("CACHE-21", try hot.recentPresentationDirectoryIDs(now: now.addingTimeInterval(30)).count == 8 && FileProviderStateStore(vaultId: otherHotVault).recentPresentationDirectoryIDs(now: now.addingTimeInterval(30)).isEmpty,
           "Working set and trash cannot become remote polling targets and vaults remain isolated")
    _ = try reopenedHot.recentPresentationDirectoryIDs(now: now.addingTimeInterval(599))
    verify("CACHE-22", try reopenedHot.recentPresentationDirectoryIDs(now: now.addingTimeInterval(612)).isEmpty,
           "Polling reads do not renew expired recent-directory hints")

    // ──────────────────────────────────────────────────────────────
    // 汇总
    // ──────────────────────────────────────────────────────────────
    let total = passed + failed
    print("📋 VFSListingFailClosedRegression: \(passed)/\(total) checks passed（T-1/T-2/T-4/T-5/T-6/T-7/T-8/T-9/T-10；T-3 归 R-2 静态核验）")
    if failed > 0 {
        print("❌ 失败项: \(failureMessages.joined(separator: "; "))")
        throw VFSListingFailClosedFailure.regression("\(failed) check(s) failed")
    }
    print("✅ VFSListingFailClosedRegression 全部通过（T-1/T-2/T-4/T-5/T-6/T-7/T-8/T-9/T-10）")
}
