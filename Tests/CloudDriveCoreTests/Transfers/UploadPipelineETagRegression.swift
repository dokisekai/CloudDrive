//
//  UploadPipelineETagRegression.swift
//  CloudDriveCoreTests
//
//  DEF-050：FileUploader 上传 etag 条件写契约三子项回归套件
//  B1-F05（盲重载=无条件 PUT + etag 不落库）/ B1-F06（cacheFile try? 吞错）/ B1-F07（非抛出 updateMetadata 吞错）
//  裁决：AD-188（R-1① currentResource 回退 / R-2A 缓存失败降级 cloudOnly / R-3A metadataStore 直调抛出版）
//  键空间：d050_（learnings #60 隔离）；夹具形态：VFSMutationRevisionRegression.swift:66-68 管线直构造先例
//

import Foundation
import CloudDriveCore
import CloudDriveVFS
import CloudDriveCache
import CloudDriveContracts
import CloudDrivePersistence

private enum D050Failure: Error { case assertion(String) }

private final class D050Network: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

/// DEF-050 stub 远端：记录 mode 条件写入参；Void 盲重载与裸 expectedETag 重载=照妖镜（MutationRevisionStorage :22 同款）
private final class D050StubStorage: StorageClient {
    let requiresETagForUpdate = true
    var modes: [StorageWriteMode] = []
    var files: [String: Data] = [:]
    var etags: [String: String] = [:]
    var etagToReturn: String? = "\"d050_v2\""
    var failReplace412 = false
    var deleteSourceAfterUpload = false   // T-13 触发器：上传成功后删源文件使 cacheFile 真实失败
    var listDirectoryCalls = 0            // T-11 非永真锚：回退探测真实执行计数

    func listDirectory(path: String) async throws -> [StorageResource] {
        listDirectoryCalls += 1
        return files.keys.compactMap { key in
            let parent = (key as NSString).deletingLastPathComponent
            guard parent == path || (parent.isEmpty && path == "/") else { return nil }
            return StorageResource(
                path: key,
                displayName: (key as NSString).lastPathComponent,
                isDirectory: false,
                contentLength: Int64(files[key]?.count ?? 0),
                etag: etags[key]
            )
        }
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {}
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        throw D050Failure.assertion("Blind PUT")  // T-1 动态照妖镜：修复残留盲重载则当场炸
    }
    func uploadFile(localURL: URL, to remotePath: String, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        throw D050Failure.assertion("Bare expectedETag")  // 裸 expectedETag 重载 nil→forceOverwrite 陷阱（Defaults:41-47），禁用
    }
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        modes.append(mode)
        switch mode {
        case .createIfAbsent:
            if files[remotePath] != nil {
                throw StorageError.serverError(statusCode: 412, message: "Already exists")
            }
        case .replace:
            if failReplace412 {
                throw StorageError.serverError(statusCode: 412, message: "Newer revision")
            }
        case .forceOverwrite:
            break  // 仅记录；T-8/T-12 断言零调用
        }
        files[remotePath] = (try? Data(contentsOf: localURL)) ?? Data()
        if let etagToReturn { etags[remotePath] = etagToReturn }
        if deleteSourceAfterUpload { try? FileManager.default.removeItem(at: localURL) }
        progress(1.0)
        return etagToReturn
    }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {
        throw D050Failure.assertion("Blind MOVE")  // 协议无默认实现，照妖镜形态
    }
    func exists(path: String) async throws -> Bool { files[path] != nil }
}

private struct D050Fixture {
    let root: URL
    let storage: D050StubStorage
    let metadataStore: SyncMetadataStore
    let sync: SyncService
    let cache: CacheService
    let tracker: FileOperationTracker
    let uploader: FileUploader
}

func runUploadPipelineETagRegressionTests() async throws {
    func require(_ value: Bool, _ message: String) throws { if !value { throw D050Failure.assertion(message) } }
    /// RunLoop pump 轮询至条件满足或超时（CacheRegression:341-344 先例；tracker 经 DispatchQueue.main.async 派发必须 pump）
    func pumpMainUntil(_ timeout: TimeInterval = 2.0, _ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() && Date() < deadline {
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    // T-16（#62 生产参数形态）：全部用例 remotePath=/d050_dir/d050_a.txt、预置 meta parentId="ROOT" 哨兵
    let remotePath = "/d050_dir/d050_a.txt"
    let fileId = "d050_a"
    let payload = Data("d050 payload bytes".utf8)

    /// 夹具工厂：真 SyncMetadataStore/CacheService 临时目录实例（VFSMutationRevisionRegression:42-43 形态）；
    /// syncManager 必须显式注入——CacheService:36 缺省回落全局 .shared 会污染真实用户目录
    func makeFixture(etagToReturn: String? = "\"d050_v2\"", brokenDB: Bool = false) throws -> D050Fixture {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("d050-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let storage = D050StubStorage()
        storage.etagToReturn = etagToReturn
        let storeURL: URL
        if brokenDB {
            // T-15 触发器：父路径为文件→SQLite open 必失败
            let blocker = root.appendingPathComponent("d050_blocker")
            FileManager.default.createFile(atPath: blocker.path, contents: Data())
            storeURL = blocker.appendingPathComponent("d050_sync.db")
        } else {
            storeURL = root.appendingPathComponent("d050_sync.db")
        }
        let store = SyncMetadataStore(metadataURL: storeURL, vaultId: "d050_vault")
        let queue = OfflineSyncQueue(queueURL: root.appendingPathComponent("d050_queue.db"))
        let sync = SyncService(
            vaultId: "d050_vault",
            metadataStore: store,
            queue: queue,
            networkMonitor: D050Network(),
            automaticallyProcessesQueue: false,
            notifiesFileProvider: false
        )
        let cache = CacheService(
            storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("d050_files")),
            metadataStore: CacheMetadataStore(metadataURL: root.appendingPathComponent("d050_cache.db")),
            notifier: CacheNotificationService(vaultId: "d050_vault"),
            syncManager: SyncManager(service: sync),
            maximumCacheSize: 16 * 1024 * 1024
        )
        let tracker = FileOperationTracker()
        let uploader = FileUploader(context: FileOperationContext(storageClient: storage, cacheService: cache, syncService: sync, tracker: tracker))
        return D050Fixture(root: root, storage: storage, metadataStore: store, sync: sync, cache: cache, tracker: tracker, uploader: uploader)
    }

    func makeSource(_ root: URL) throws -> URL {
        let source = root.appendingPathComponent("d050_src.txt")
        try payload.write(to: source)
        return source
    }

    /// 预置修改场景基线（T-16：parentId="ROOT" 生产哨兵形态）
    func seedBaseline(_ store: SyncMetadataStore) throws {
        try store.updateMetadataPersistent(FileMetadata(
            fileId: fileId,
            name: "d050_a.txt",
            parentId: "ROOT",
            isDirectory: false,
            syncStatus: .synced,
            remotePath: remotePath,
            etag: "\"d050_v1\""
        ))
    }

    // ── T-1~T-7：静态源码断言（BaiduPanResumeRetryRegression:582 #file 先例）──
    do {
        print("  ▶ T-1~T-7: FileUploader source static contract")
        let testsDir = "Tests/CloudDriveCoreTests/Transfers/UploadPipelineETagRegression.swift"
        let uploaderPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveVFS/Operations/Pipelines/FileUploader.swift")
        let mainPath = #file.replacingOccurrences(of: testsDir, with: "Tests/CloudDriveCoreTests/Runner/RegressionCatalog.swift")
        guard let src = try? String(contentsOfFile: uploaderPath, encoding: .utf8) else { throw D050Failure.assertion("DEF-154: 源码不可读 \(uploaderPath)") }  // DEF-154
        guard let mainSrc = try? String(contentsOfFile: mainPath, encoding: .utf8) else { throw D050Failure.assertion("DEF-154: 源码不可读 \(mainPath)") }  // DEF-154
        try require(!src.isEmpty, "T-0: FileUploader.swift 源码可读")
        // T-1：盲重载已移除
        try require(!src.contains("uploadFile(localURL: localURL, to: remotePath)"), "T-1: 盲重载 uploadFile(localURL:to:progress:) 调用零残留")
        // T-2：条件写 mode 在场
        try require(src.contains(".replace(expectedETag:") && src.contains(".createIfAbsent"), "T-2: mode 条件写（replace/createIfAbsent）在场")
        // T-3：etag 落库赋值在场
        try require(src.contains("meta.etag ="), "T-3: meta.etag 落库赋值在场")
        // T-4：try? 吞错消除
        try require(!src.contains("try? self.context.cacheService.cacheFile"), "T-4: cacheFile try? 吞错零残留")
        // T-5：confirmedETag 透传在场（T-14 静态强化锚）
        try require(src.contains("confirmedETag:"), "T-5: confirmedETag 透传缓存调用在场")
        // T-6：抛出版替换
        try require(!src.contains("syncService.updateMetadata(meta)") && src.contains("updateMetadataPersistent"), "T-6: 非抛出 updateMetadata 零残留且 updateMetadataPersistent 在场")
        // T-7：回归清单单次注册
        let registrations = mainSrc.components(separatedBy: "runUploadPipelineETagRegressionTests").count - 1
        try require(registrations == 1, "T-7: 回归清单单次注册（实测 \(registrations) 处）")
    }

    // ── T-8：F05 新建条件写=createIfAbsent，forceOverwrite 零调用 ──
    do {
        print("  ▶ T-8: create upload uses .createIfAbsent (no baseline)")
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }
        try await fx.uploader.upload(localURL: makeSource(fx.root), remotePath: remotePath, fileId: fileId)
        try require(fx.storage.modes == [.createIfAbsent], "T-8: 新建上传必须 .createIfAbsent（实测 \(fx.storage.modes)）且 .forceOverwrite 零调用")
    }

    // ── T-9：F05 修改条件写=.replace(基线 etag) ──
    do {
        print("  ▶ T-9: modify upload uses .replace(expectedETag: baseline)")
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }
        try seedBaseline(fx.metadataStore)
        try await fx.uploader.upload(localURL: makeSource(fx.root), remotePath: remotePath, fileId: fileId)
        try require(fx.storage.modes == [.replace(expectedETag: "\"d050_v1\"")], "T-9: 修改上传必须携带基线 .replace(\"d050_v1\")（实测 \(fx.storage.modes)）")
    }

    // ── T-10：F05 etag 落库双写 + synced ──
    do {
        print("  ▶ T-10: response etag persisted (etag + remoteETag double write)")
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }
        try seedBaseline(fx.metadataStore)
        try await fx.uploader.upload(localURL: makeSource(fx.root), remotePath: remotePath, fileId: fileId)
        let meta = fx.metadataStore.getMetadata(fileId: fileId)
        try require(meta?.etag == "\"d050_v2\"", "T-10a: meta.etag==\"d050_v2\"（实测 \(meta?.etag ?? "nil")）")
        try require(meta?.remoteETag == "\"d050_v2\"", "T-10b: meta.remoteETag==\"d050_v2\"（FileDeleter:44 删除基线优先消费 remoteETag）")
        try require(meta?.syncStatus == .synced, "T-10c: syncStatus==.synced")
        try require(meta?.parentId == "ROOT", "T-10d/T-16: parentId 保持生产哨兵 \"ROOT\"（实测 \(meta?.parentId ?? "nil")）")
    }

    // ── T-11：F05 响应 nil 回退（currentResource 探测真实执行→仍 nil→保持旧值不抛错）──
    do {
        print("  ▶ T-11: nil response etag fallback keeps baseline")
        let fx = try makeFixture(etagToReturn: nil)
        defer { try? FileManager.default.removeItem(at: fx.root) }
        try seedBaseline(fx.metadataStore)
        try await fx.uploader.upload(localURL: makeSource(fx.root), remotePath: remotePath, fileId: fileId)
        let meta = fx.metadataStore.getMetadata(fileId: fileId)
        try require(fx.storage.listDirectoryCalls >= 1, "T-11a: currentResource 回退探测真实执行（非永真锚，实测 \(fx.storage.listDirectoryCalls) 次）")
        try require(meta?.etag == "\"d050_v1\"", "T-11b: 响应+探测均 nil 时 meta.etag 不被覆写，保持旧基线（实测 \(meta?.etag ?? "nil")）")
        try require(meta?.syncStatus == .synced, "T-11c: 回退路径不阻断 synced 标记（内容=本请求字节，基线缺失非内容不符）")
    }

    // ── T-12：F05 412 不静默覆盖（抛错 + 零 forceOverwrite + tracker .failed）──
    do {
        print("  ▶ T-12: 412 on replace propagates, never falls back to forceOverwrite")
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }
        fx.storage.failReplace412 = true
        try seedBaseline(fx.metadataStore)
        var thrown = false
        do { try await fx.uploader.upload(localURL: makeSource(fx.root), remotePath: remotePath, fileId: fileId) }
        catch let error as StorageError { thrown = error.isPreconditionFailure }
        try require(thrown, "T-12a: 412 必须显式上抛（isPreconditionFailure）")
        try require(fx.storage.modes == [.replace(expectedETag: "\"d050_v1\"")], "T-12b: 412 后 .forceOverwrite 零调用（绝不盲覆盖，实测 \(fx.storage.modes)）")
        pumpMainUntil { fx.tracker.operations.first?.status == .failed }
        try require(fx.tracker.operations.first?.status == .failed, "T-12c: tracker 终态 .failed（实测 \(String(describing: fx.tracker.operations.first?.status))）")
    }

    // ── T-13：F06 缓存失败降级 cloudOnly 不抛错（R-2A）──
    do {
        print("  ▶ T-13: cache failure degrades to cloudOnly without throwing")
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }
        fx.storage.deleteSourceAfterUpload = true  // 上传成功后删源文件→cacheFile 真实抛 fileNotFound
        try seedBaseline(fx.metadataStore)
        try await fx.uploader.upload(localURL: makeSource(fx.root), remotePath: remotePath, fileId: fileId)  // R-2A：不抛错
        let meta = fx.metadataStore.getMetadata(fileId: fileId)
        try require(meta?.syncStatus == .cloudOnly, "T-13a: 缓存失败降级 .cloudOnly（spec §2.2 状态诚实，实测 \(String(describing: meta?.syncStatus))）")
        try require(meta?.localPath == nil, "T-13b: 缓存失败 localPath==nil（不指向物理不存在的缓存文件，DEF-042 同族防护）")
        try require(fx.storage.files[remotePath] == payload, "T-13c: 远端字节已确认不回滚（降级非失败）")
    }

    // ── T-14：F06 confirmedETag 透传闭环（动态侧面：缓存真实落盘+localPath 指向存在文件；入参值由 T-5 静态钉死）──
    do {
        print("  ▶ T-14: cacheFile actually commits payload and localPath resolves")
        let fx = try makeFixture()
        defer { try? FileManager.default.removeItem(at: fx.root) }
        try seedBaseline(fx.metadataStore)
        try await fx.uploader.upload(localURL: makeSource(fx.root), remotePath: remotePath, fileId: fileId)
        let cachedPath = fx.cache.localPath(for: fileId)
        let meta = fx.metadataStore.getMetadata(fileId: fileId)
        try require(FileManager.default.fileExists(atPath: cachedPath.path), "T-14a: 缓存文件物理存在（cacheFile 真实执行，非 try? 静默跳过）")
        try require((try? Data(contentsOf: cachedPath)) == payload, "T-14b: 缓存字节==上传字节")
        try require(meta?.localPath == cachedPath.path, "T-14c: meta.localPath 指向真实缓存路径（不悬空）")
        // 注：confirmedETag 入参值（"d050_v2"）经 CacheContentIndex=internal 不可动态直读，由 T-5 静态断言钉死透传链（分析 §7 T-14 备选形态）
    }

    // ── T-15：F07 DB 写失败显式传播（tracker 非 .completed）──
    do {
        print("  ▶ T-15: metadata persistence failure propagates")
        let fx = try makeFixture(brokenDB: true)
        defer { try? FileManager.default.removeItem(at: fx.root) }
        var thrown = false
        do { try await fx.uploader.upload(localURL: makeSource(fx.root), remotePath: remotePath, fileId: fileId) }
        catch { thrown = true }
        try require(thrown, "T-15a: DB 写失败必须显式上抛（fail-closed，DEF-110 家族）")
        pumpMainUntil { fx.tracker.operations.first?.status == .failed }
        try require(fx.tracker.operations.first?.status != .completed && fx.tracker.operations.isEmpty == false, "T-15b: tracker 终态非 .completed（实测 \(String(describing: fx.tracker.operations.first?.status))）")
    }

    print("✅ DEF-050 upload pipeline etag/cache/metadata regression passed")
}
