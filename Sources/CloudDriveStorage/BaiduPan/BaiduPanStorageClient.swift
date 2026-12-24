//
//  BaiduPanStorageClient.swift
//  CloudDriveStorage
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  百度网盘存储客户端 —— 实现统一 StorageClient 协议
//  官方文档: https://pan.baidu.com/union/doc/
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport

public class BaiduPanStorageClient: StorageClient {

    public let config: BaiduPanStorageConfig
    public let api: BaiduPanAPIClient
    private let session: URLSession
    private let vaultID: String

    /// 会员档位决定分片大小与单文件上限（错误码 31365），必须运行时解析
    /// ⚠️ DEF-072③（WALK-batch-2 D2-7）：跨异步任务无锁读写（resolveTier/uploadFile/testConnection 写、
    /// capabilities 读）。最坏交错=读到旧档位，仅影响分片参数不损坏数据（errno 31365 自愈）。
    /// 接受良性竞争；否决 NSLock（async await 后持锁风险）与 actor（StorageClient 协议 AnyObject
    /// 约束冲突+爆炸半径）。
    private var resolvedTier: BaiduPanTier

    /// 百度网盘无 HTTP 原生强 ETag / If-Match / If-None-Match；条件写经合成 ETag
    /// （bp- 方言，BaiduPanSyntheticETag）+ meta 预探测应用层 412 通道替代（D-02/D-11）。
    /// requiresETagForUpdate=false 保持 nil 容忍（meta 预探测失败时 fail-safe 放行，AD-121 选项 B）。
    public var requiresETagForUpdate: Bool { false }

    public func retryAfter(for error: Error) -> TimeInterval? {
        guard let storageError = error as? StorageError else { return nil }
        return BaiduPanErrorMapping.retryAfter(storageError)
    }

    public var capabilities: StorageCapabilities {
        StorageCapabilities(
            supportsResumableDownload: true,   // dlink 支持 Range
            supportsResumableUpload: true,     // precreate 返回缺片清单
            supportsFastUpload: true,          // slice-md5 + content-md5 秒传
            supportsServerSideMove: true,      // filemanager opera=move
            supportsServerSideCopy: true,      // filemanager opera=copy
            maxUploadFileSize: resolvedTier.maxFileSize,
            preferredSliceSize: resolvedTier.sliceSize
        )
    }

    public init(
        config: BaiduPanStorageConfig,
        vaultID: String = "default",
        session: URLSession = .shared,
        tokenStore: BaiduPanTokenStore = BaiduPanTokenStore(),
        cachedTier: BaiduPanTier? = nil
    ) {
        self.config = config
        self.vaultID = vaultID
        self.session = session
        self.resolvedTier = cachedTier ?? .standard
        self.api = BaiduPanAPIClient(
            config: config,
            vaultID: vaultID,
            session: session,
            tokenStore: tokenStore
        )
    }

    /// 刷新会员档位（连接建立后调用一次）
    @discardableResult
    public func resolveTier() async -> BaiduPanTier {
        if let cached = api.cachedTier() {
            resolvedTier = cached
            return cached
        }
        if let info = try? await api.userInfo() {
            let tier = BaiduPanTier(vipType: info.vip_type ?? 0)
            resolvedTier = tier
            return tier
        }
        return resolvedTier
    }

    public var requiresReauthorization: Bool { api.requiresReauthorization }

    // MARK: - 列举

    public func listDirectory(path: String) async throws -> [StorageResource] {
        let items = try await api.listDirectory(path)
        return items.compactMap { item in
            guard let remotePath = item.path, !item.name.isEmpty else { return nil }
            return StorageResource(
                path: api.fence.toLogicalPath(remotePath),
                displayName: item.name,
                isDirectory: item.isDirectory,
                contentLength: item.byteSize,
                contentType: nil,
                creationDate: item.createdAt,
                lastModified: item.modifiedAt,
                etag: item.synthesizedETag()
            )
        }
    }

    /// CDQA-20261210：重写 Contracts 默认 currentResource，缓解 listDirectory 间歇性假 404
    /// （errno=0 空列表，见 metaWithProbeRetry 注记）。默认实现单次 listDirectory 无匹配
    /// 即返回 nil → deletionRevision alreadyAbsent 分支把「探测失败」误判为「远端已删」→
    /// 删除静默跳过（fail-open：对象残留、墓碑/legacy 不登记）。此处对「成功但无匹配」
    /// 退避重试（0/300ms/600ms），listDirectory 的 throw 保持 fail-closed 透传
    /// （DEF-071 语义不变，5xx/网络错误不做重试降级）；连续 3 次无匹配定论 nil。
    /// 多匹配歧义 502 与默认实现同语义。
    public func currentResource(path: String) async throws -> StorageResource? {
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let directory = parent.isEmpty ? "/" : parent
        let backoffNanos: [UInt64] = [0, 300_000_000, 600_000_000]
        for (index, delay) in backoffNanos.enumerated() {
            if index > 0 {
                try await Task.sleep(nanoseconds: delay)
            }
            let resources = try await listDirectory(path: directory)
            let matches = resources.filter { $0.displayName == name }
            guard matches.count <= 1 else {
                throw StorageError.serverError(statusCode: 502, message: "Ambiguous revision snapshot")
            }
            if let match = matches.first {
                return match
            }
        }
        return nil
    }

    // MARK: - 下载

    public func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        try await downloadFile(path: path, to: destinationURL, expectedETag: nil, maximumBytes: .max, progress: progress)
    }

    @discardableResult
    public func downloadFile(
        path: String,
        to destinationURL: URL,
        expectedETag: String?,
        progress: @escaping (Double) -> Void
    ) async throws -> String? {
        try await downloadFile(path: path, to: destinationURL, expectedETag: expectedETag, maximumBytes: .max, progress: progress)
    }

    @discardableResult
    public func downloadFile(
        path: String,
        to destinationURL: URL,
        expectedETag: String?,
        maximumBytes: Int64,
        progress: @escaping (Double) -> Void
    ) async throws -> String? {
        let remote = try api.fence.resolve(path)
        if let expectedETag {
            // A versioned full read, just like a range read, may not use a
            // cached dlink obtained for an unknown revision.
            return try await downloadRemote(
                remotePath: remote, range: nil, expectedETag: expectedETag,
                to: destinationURL, maximumBytes: maximumBytes, progress: progress
            )
        }
        return try await downloadRemote(
            remotePath: remote, range: nil, to: destinationURL,
            maximumBytes: maximumBytes, progress: progress
        )
    }

    public func downloadRange(path: String, range: ClosedRange<Int64>) async throws -> Data {
        try await downloadRange(path: path, range: range, expectedETag: nil)
    }

    public func downloadRange(path: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        guard range.lowerBound >= 0, range.upperBound < Int64.max else {
            throw StorageError.notSupported("Invalid BaiduPan byte range")
        }
        let remote = try api.fence.resolve(path)
        let length = range.upperBound - range.lowerBound + 1
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("bp_range_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        _ = try await downloadRemote(
            remotePath: remote,
            range: range,
            expectedETag: expectedETag,
            to: tempURL,
            maximumBytes: length,
            progress: { _ in }
        )
        guard let data = try? Data(contentsOf: tempURL) else { throw StorageError.notFound }
        return data
    }

    /// 通过 dlink 下载。`range == nil` 表示整文件。
    ///
    /// ⚠️ dlink 签名位于 query string 内，**禁止**用 URLComponents 重新编码（否则 errno 31362）。
    private func downloadRemote(
        remotePath: String,
        range: ClosedRange<Int64>?,
        expectedETag: String? = nil,
        to destinationURL: URL,
        maximumBytes: Int64,
        progress: @escaping (Double) -> Void
    ) async throws -> String? {
        // All stale-link signals share one renewal budget. Different HTTP/JSON
        // errors must not chain into repeated metadata requests.
        var renewedLink = false

        while true {
            try Task.checkCancellation()

            let expectedTotal: Int64?
            let linkedETag: String?
            var dlink: String
            if let expectedETag {
                // A Baidu synthetic tag is not a CDN ETag. Obtain the revision and link
                // from the same metadata lookup; never use an unversioned cached link here.
                guard let item = try await api.meta(remotePath: remotePath, withDlink: true) else {
                    throw StorageError.notFound
                }
                guard !item.isDirectory, let reportedSize = item.size, let byteSize = Int64(exactly: reportedSize),
                      BaiduPanSyntheticETag.revisionMatches(item.synthesizedETag(), expectedETag) else {
                    throw StorageError.serverError(statusCode: 412, message: "Requested BaiduPan content revision is no longer current")
                }
                guard let link = item.dlink, !link.isEmpty else { throw StorageError.notFound }
                expectedTotal = byteSize
                linkedETag = item.synthesizedETag()
                dlink = link
            } else {
                expectedTotal = nil
                let link = try await api.resolveDlinkWithItem(remotePath: remotePath)
                dlink = link.dlink
                // A fresh dlink already brought back its revision. Avoid a second
                // path lookup. For old cache rows without an etag, keep the
                // existing pre-download metadata lookup for full files only.
                if let etag = link.etag {
                    linkedETag = etag
                } else if range == nil {
                    linkedETag = try await currentETag(path: api.fence.toLogicalPath(remotePath))
                } else {
                    linkedETag = nil
                }
            }

            // 拼接 token：字符串直拼，不重新编码
            let token = try await api.currentAccessToken()
            dlink = dlink.contains("?") ? "\(dlink)&access_token=\(token)" : "\(dlink)?access_token=\(token)"
            guard let url = URL(string: dlink) else {
                throw StorageError.invalidOperation
            }

            var req = URLRequest(url: url)
            req.setValue(BaiduPanAPIClient.userAgent, forHTTPHeaderField: "User-Agent")
            req.timeoutInterval = 300
            if let range {
                req.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
                req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            }

            // tempURL 需在 do 之前声明，供 catch 清理残留下载文件
            var tempURLToClean: URL?
            do {
                // REQ001-A.2.2：接入 BaiduPan 专属下载 delegate（302 重定向保留 UA+Range 头，AD-36 R-2β 最小集）
                let delegate = BaiduPanDownloadDelegate(
                    onProgress: progress,
                    userAgent: BaiduPanAPIClient.userAgent,
                    rangeHeader: range.map { "bytes=\($0.lowerBound)-\($0.upperBound)" }
                )
                try await api.prepareDriveRequest(transfer: true)
                let (tempURL, response) = try await session.download(for: req, delegate: delegate)
                tempURLToClean = tempURL
                try Task.checkCancellation()
                guard let http = response as? HTTPURLResponse else {
                    throw StorageError.networkError("Invalid response")
                }

                // 百度 CDN 节点防盗链或链接过期常返回 HTTP 401/403/404/410，触发主动失效并重新申请换链
                if [401, 403, 404, 410].contains(http.statusCode) && !renewedLink {
                    renewedLink = true
                    if let tempURLToClean { try? FileManager.default.removeItem(at: tempURLToClean) }
                    api.invalidateDlink(path: remotePath)
                    continue
                }

                let operation = range == nil ? "download" : "download-range"
                _ = try api.validateHTTP(http, operation: operation)

                // 百度网盘业务错误即使在 HTTP 200 时，也可能返回包含 errno 的小型 JSON 响应体（如 31360 dlink 已过期）
                // 只读前 64KB 做错误信封判定，避免把多 GB 下载文件整读入内存
                var errorEnvelope: BaiduPanResponse? = nil
                var requestID: UInt64?
                // A partial 206 body is file data, even if it happens to be JSON containing errno.
                if range == nil || http.statusCode != 206, let handle = try? FileHandle(forReadingFrom: tempURL) {
                    let head = (try? handle.read(upToCount: 64 * 1024)) ?? Data()
                    try? handle.close()
                    errorEnvelope = try? JSONDecoder().decode(BaiduPanResponse.self, from: head)
                    if let errno = errorEnvelope?.errno, errno != 0 {
                        requestID = BaiduPanAPIClient.requestID(in: head)
                    }
                }
                if let envelope = errorEnvelope,
                   let errno = envelope.errno, errno != 0 {
                    try? FileManager.default.removeItem(at: tempURL)
                    if [BaiduPanErrorMapping.dlinkExpiredCode, 31066, -9].contains(errno), !renewedLink {
                        renewedLink = true
                        api.invalidateDlink(path: remotePath)
                        continue
                    }
                    // AD-36 R-4β：31326/31362 诊断日志（不改 taxonomy，A.2.9 边界）
                    // ⚠️ 日志禁出 dlink URL 明文（含 access_token query）——仅出 errno + 诊断提示
                    if errno == 31326 {
                        Logger.shared.error(.system, "❌ [BaiduPan] errno 31326: hotlink protection triggered; verify User-Agent is pan.baidu.com, including after 302 redirects")
                    } else if errno == 31362 {
                        Logger.shared.error(.system, "❌ [BaiduPan] errno 31362: invalid download signature; check whether URLComponents re-encoded the dlink URL")
                    }
                    throw api.mapServerError(errno: errno, message: envelope.errmsg ?? envelope.show_msg,
                                             operation: operation, requestID: requestID,
                                             retryAfter: BaiduPanErrorMapping.httpRetryAfter(http.value(forHTTPHeaderField: "Retry-After")))
                }

                let size = Int64((try? tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize).map(Int64.init) ?? -1)
                if let range {
                    try validateRange(http, requested: range, actualSize: size, expectedTotal: expectedTotal)
                } else {
                    guard http.statusCode == 200, size >= 0 else {
                        throw StorageError.serverError(statusCode: 502, message: "BaiduPan did not return a complete file")
                    }
                    if let expectedTotal, size != expectedTotal {
                        throw StorageError.serverError(statusCode: 412, message: "BaiduPan content size changed after revision lookup")
                    }
                }
                if maximumBytes != .max, size > maximumBytes {
                    try? FileManager.default.removeItem(at: tempURL)
                    throw StorageError.notSupported("Download exceeded expected payload size")
                }

                let parentDir = destinationURL.deletingLastPathComponent()
                try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
                let staging = parentDir.appendingPathComponent(".clouddrive_bp_" + UUID().uuidString)
                try? FileManager.default.removeItem(at: staging)
                try FileManager.default.moveItem(at: tempURL, to: staging)
                // DEF-072②（WALK-batch-2 D2-6/staging 孤儿）：tempURLToClean 迁移式管理——
                // moveItem 到 staging 后原 tempURL 已不存在，更新指向 staging；
                // replaceItemAt/moveItem 成功消费 staging 后置 nil，catch 自动覆盖清理残留（与既有模式对称）。
                tempURLToClean = staging
                if FileManager.default.fileExists(atPath: destinationURL.path) {
                    _ = try FileManager.default.replaceItemAt(destinationURL, withItemAt: staging)
                    tempURLToClean = nil  // replaceItemAt 已消费 staging（原子性契约：成功消费，失败抛错且 staging 仍残留）
                } else {
                    try FileManager.default.moveItem(at: staging, to: destinationURL)
                    tempURLToClean = nil  // staging 已迁至 destinationURL
                }
                progress(1.0)
                return linkedETag
            } catch let error as StorageError {
                if let tempURLToClean { try? FileManager.default.removeItem(at: tempURLToClean) }
                throw error
            } catch {
                if let tempURLToClean { try? FileManager.default.removeItem(at: tempURLToClean) }
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                // Cancellation and local storage errors must not invalidate links or retry.
                if (error as NSError).domain == NSCocoaErrorDomain {
                    throw StorageError.fileSystemError(error.localizedDescription)
                }
                // The outer scheduler can retry a transient network failure
                // with backoff; do not amplify it here into three CDN requests.
                if let error = error as? URLError {
                    throw StorageError.networkError("BaiduPan download transport failed (URL error \(error.code.rawValue))")
                }
                throw StorageError.networkError("BaiduPan download failed")
            }
        }
    }

    private func validateRange(_ response: HTTPURLResponse, requested: ClosedRange<Int64>,
                               actualSize: Int64, expectedTotal: Int64?) throws {
        guard response.statusCode == 206,
              response.value(forHTTPHeaderField: "Content-Encoding").map({ $0.lowercased() == "identity" }) ?? true,
              let value = response.value(forHTTPHeaderField: "Content-Range"),
              value.lowercased().hasPrefix("bytes ") else {
            throw StorageError.serverError(statusCode: 502, message: "BaiduPan did not return an identity 206 byte range")
        }
        let fields = value.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard fields.count == 2 else {
            throw StorageError.serverError(statusCode: 502, message: "Invalid BaiduPan Content-Range")
        }
        let bounds = fields[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, Int64(bounds[0]) == requested.lowerBound, Int64(bounds[1]) == requested.upperBound,
              actualSize == requested.upperBound - requested.lowerBound + 1,
              fields[1] == "*" || (Int64(fields[1]).map { $0 > requested.upperBound } ?? false) else {
            throw StorageError.serverError(statusCode: 502, message: "BaiduPan response does not match the requested bytes")
        }
        if let expectedTotal, let reportedTotal = Int64(fields[1]), expectedTotal != reportedTotal {
            throw StorageError.serverError(statusCode: 412, message: "BaiduPan content size changed after revision lookup")
        }
    }

    // MARK: - 上传

    public func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        try await uploadFile(localURL: localURL, to: remotePath, mode: .forceOverwrite, progress: progress)
    }

    @discardableResult
    public func uploadFile(
        localURL: URL,
        to remotePath: String,
        expectedETag: String?,
        progress: @escaping (Double) -> Void
    ) async throws -> String? {
        if let expectedETag {
            return try await uploadFile(localURL: localURL, to: remotePath, mode: .replace(expectedETag: expectedETag), progress: progress)
        }
        return try await uploadFile(localURL: localURL, to: remotePath, mode: .forceOverwrite, progress: progress)
    }

    @discardableResult
    public func uploadFile(
        localURL: URL,
        to remotePath: String,
        mode: StorageWriteMode,
        progress: @escaping (Double) -> Void
    ) async throws -> String? {
        if resolvedTier == .standard, let tier = api.cachedTier() {
            resolvedTier = tier
        }

        switch mode {
        case .createIfAbsent:
            if try await exists(path: remotePath) {
                throw StorageError.serverError(statusCode: 412, message: "Target already exists")
            }
        case .replace(let expectedETag):
            // 百度网盘无条件写：只能靠写前比对合成 ETag 做乐观并发检测
            // DEF-187：revisionMatches 引号归一化比对，防存量 UNQUOTED etag 误触发一次性冲突分叉
            let current = try await currentETag(path: remotePath)
            guard BaiduPanSyntheticETag.revisionMatches(current, expectedETag) else {
                throw StorageError.serverError(
                    statusCode: 412,
                    message: "BaiduPan revision changed: expected \(expectedETag), got \(current ?? "none")"
                )
            }
        case .forceOverwrite:
            break
        }

        let remote = try api.fence.resolve(remotePath)
        return try await api.uploadFile(
            localURL: localURL,
            remotePath: remote,
            tier: resolvedTier,
            mode: mode,
            progress: progress
        )
    }

    // MARK: - 目录 / 删除 / 移动 / 复制

    public func createDirectory(path: String) async throws {
        let remote = try api.fence.resolve(path)
        // D-04b：删显式 rtype:1 实参吃默认 0；D-04d：errno=-8 已存在→幂等成功（不报错不重命名，对齐 API §8.5）
        do {
            _ = try await api.createFolder(remotePath: remote)
        } catch let StorageError.serverError(statusCode: 412, message: msg) where msg.hasPrefix("文件或目录已存在") {
            Logger.shared.info(.system, "📁 [BaiduPan] createDirectory already exists; reusing: \(remote)")
        }
    }

    public func delete(path: String) async throws {
        let remote = try api.fence.resolve(path)
        try await api.delete(remotePath: remote)
        // AD-38 R-2α：post-delete 探测（远端删除确认可探测）——容忍 1 次、间隔 1s、上限 2 次。
        // 复用既有 exists(path:) 三路探测（meta + checkDirectoryExists + checkParentContains），不改 exists 实现。
        let maxProbes = 2
        var probes = 0
        while probes < maxProbes {
            if try await !exists(path: path) { return } // 确认删除成功
            probes += 1
            if probes < maxProbes {
                // 百度删除最终一致性窗口：服务端缓存延迟可能短暂仍返回旧值，1s 后再探一次。
                try await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
        // AD-38 R-4α：仍存在→不确定突变（不自动二次删除，对照 WebDAVClient+Delete 破坏性突变原则，让 Sync 层决定后续）。
        throw StorageError.indeterminateMutation("BaiduPan delete returned success but path still exists: \(path)")
    }

    public func delete(path: String, expectedETag: String?) async throws {
        if let expectedETag {
            let current = try await currentETag(path: path)
            // DEF-187：引号归一化比对，防存量 UNQUOTED etag 误触发 412
            guard BaiduPanSyntheticETag.revisionMatches(current, expectedETag) else {
                throw StorageError.serverError(statusCode: 412, message: "BaiduPan revision changed")
            }
        }
        try await delete(path: path)
    }

    public func move(from sourcePath: String, to destinationPath: String) async throws {
        let source = try api.fence.resolve(sourcePath)
        let dest = try api.fence.resolve(destinationPath)
        let destDir = (dest as NSString).deletingLastPathComponent
        let newname = (dest as NSString).lastPathComponent
        guard BaiduPanPathFence.isValidFileName(newname) else { throw StorageError.invalidOperation }
        try await api.move(from: source, to: destDir, newname: newname)
    }

    public func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {
        if let expectedETag {
            let current = try await currentETag(path: sourcePath)
            // DEF-187：引号归一化比对，防存量 UNQUOTED etag 误触发 412
            guard BaiduPanSyntheticETag.revisionMatches(current, expectedETag) else {
                throw StorageError.serverError(statusCode: 412, message: "BaiduPan revision changed")
            }
        }
        try await move(from: sourcePath, to: destinationPath)
    }

    @discardableResult
    public func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        try await move(from: sourcePath, to: destinationPath, expectedETag: expectedETag)
        return try await currentETag(path: destinationPath)
    }

    public func copy(from sourcePath: String, to destinationPath: String) async throws {
        let source = try api.fence.resolve(sourcePath)
        let dest = try api.fence.resolve(destinationPath)
        let destDir = (dest as NSString).deletingLastPathComponent
        let newname = (dest as NSString).lastPathComponent
        guard BaiduPanPathFence.isValidFileName(newname) else { throw StorageError.invalidOperation }
        try await api.copy(from: source, to: destDir, newname: newname)
    }

    @discardableResult
    public func copy(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        if let expectedETag {
            let current = try await currentETag(path: sourcePath)
            // DEF-187：引号归一化比对，防存量 UNQUOTED etag 误触发 412
            guard BaiduPanSyntheticETag.revisionMatches(current, expectedETag) else {
                throw StorageError.serverError(statusCode: 412, message: "BaiduPan revision changed")
            }
        }
        try await copy(from: sourcePath, to: destinationPath)
        return try await currentETag(path: destinationPath)
    }

    // MARK: - 查询

    public func exists(path: String) async throws -> Bool {
        let remote: String
        do {
            remote = try api.fence.resolve(path)
        } catch {
            return false
        }

        // 1. 应用根目录自身始终视为存在
        if remote == api.fence.prefix {
            return true
        }

        let name = (remote as NSString).lastPathComponent
        let looksLikeFile = name.contains(".") && !name.hasPrefix(".")

        // 2. 带有常规扩展名时优先探测 meta 普通文件，减少目录探测的失败开销
        if looksLikeFile {
            // DEF-071：meta 现已 throw；此处 try? 故意 fail-open（exists 契约），待 DEF-085 族治理（但 429 频控与鉴权失败直接透传防雪崩）
            do {
                if let item = try await api.meta(remotePath: remote, withDlink: false),
                   (item.errno == nil || item.errno == 0), item.path != nil {
                    return true
                }
            } catch let error as StorageError where error.isRateLimited || error.statusCode == 401 || error.statusCode == 403 {
                throw error
            } catch {
                // 非频控/鉴权错误保留回退探测（exists 契约）
            }
            // DEF-071：meta 现已 throw；此处 try? 故意 fail-open（exists 契约），待 DEF-085 族治理（但 429 频控与鉴权失败直接透传防雪崩）
            do {
                if try await api.checkDirectoryExists(remotePath: remote) {
                    return true
                }
            } catch let error as StorageError where error.isRateLimited || error.statusCode == 401 || error.statusCode == 403 {
                throw error
            } catch {
                // 同上保留回退
            }
        } else {
            // 3. 否则优先探测目录 (method=list&dir=remote&limit=1)
            // DEF-071：meta 现已 throw；此处 try? 故意 fail-open（exists 契约），待 DEF-085 族治理（但 429 频控与鉴权失败直接透传防雪崩）
            do {
                if try await api.checkDirectoryExists(remotePath: remote) {
                    return true
                }
            } catch let error as StorageError where error.isRateLimited || error.statusCode == 401 || error.statusCode == 403 {
                throw error
            } catch {
                // 同上保留回退
            }
            // DEF-071：meta 现已 throw；此处 try? 故意 fail-open（exists 契约），待 DEF-085 族治理（但 429 频控与鉴权失败直接透传防雪崩）
            do {
                if let item = try await api.meta(remotePath: remote, withDlink: false),
                   (item.errno == nil || item.errno == 0), item.path != nil {
                    return true
                }
            } catch let error as StorageError where error.isRateLimited || error.statusCode == 401 || error.statusCode == 403 {
                throw error
            } catch {
                // 同上保留回退
            }
        }

        // 4. 列举父目录子项：标准 method=list 兜底校验（支持文件与文件夹）
        if await checkParentContains(remotePath: remote) {
            return true
        }

        return false
    }

    private func checkParentContains(remotePath: String) async -> Bool {
        guard remotePath != api.fence.prefix else { return true }
        let parentRemote = (remotePath as NSString).deletingLastPathComponent
        let targetName = (remotePath as NSString).lastPathComponent
        guard !targetName.isEmpty, parentRemote.hasPrefix(api.fence.prefix) else { return false }
        
        let parentLogical = api.fence.toLogicalPath(parentRemote)
        guard let items = try? await api.listDirectory(parentLogical) else { return false }
        return items.contains { $0.name == targetName }
    }

    public func testConnection() async throws -> Bool {
        // Verify the authorized path first. Membership and capacity are
        // informational, not connectivity checks, and already have their own APIs.
        do {
            try await api.probeRootDirectory()
        } catch StorageError.notFound {
            // 全新应用的围栏目录尚未创建（实测：method=list 返回 errno -9）：
            // 先创建 /apps/{产品名称} 围栏根目录，再复验一次
            let root = try api.fence.resolve("/")
            // D-04c：删显式 rtype:1 实参吃默认 0；D-04d：errno=-8 已存在→幂等成功
            do {
                _ = try await api.createFolder(remotePath: root)
            } catch let StorageError.serverError(statusCode: 412, message: msg) where msg.hasPrefix("文件或目录已存在") {
                Logger.shared.info(.system, "📁 [BaiduPan] root ensure already exists; reusing: \(root)")
            }
            try await api.probeRootDirectory()
        }
        return true
    }

    /// REQ001-A.2.7：云端容量门面（供 UI/未来上传前置检查消费；AD-42 R-3α 信息供给，不改驱逐判定式）
    /// 新鲜拉取：直透 api.quota()（显式刷新用）。缓存写通道为既有 userInfo() 顺带 upsert，本方法不落库
    public func quotaInfo() async throws -> BaiduPanQuotaResponse {
        return try await api.quota()
    }

    /// 缓存读取（TTL 15min，0 值 nil 化）：零网络渲染路径；nil=未知/过期，消费方须退化处理
    public func cachedQuotaInfo() -> (total: Int64, used: Int64)? {
        return api.cachedQuota()
    }

    /// 读取路径当前的合成 ETag（不存在返回 nil）
    private func currentETag(path: String) async throws -> String? {
        let remote: String
        do {
            remote = try api.fence.resolve(path)
        } catch {
            return nil
        }
        // DEF-203：原 `guard let item = try? await api.meta(...) else { return nil }` 无差别吞错
        // （含鉴权失败）→返回 nil→调用方（.replace/delete/move/copy expectedETag 分支）走 412
        // 上传预检路径 `guard current == expectedETag else { throw .serverError(412, ...) }`
        // →authenticationFailed 被误串味成冲突分叉（auth 应走 isAuthError 而非 conflict）。
        // 改细分 catch：BaiduPan errno 的 auth 子集（token 四码 -6/20016/20017/31045 经
        // BaiduPanSupport.map 渲染为 .authenticationFailed；OAuth refresh 失败同；含
        // .serverError(401)，对齐 DEF-126 isRefreshAuthFailure 分型先例）→throw 透传不吞 nil；
        // 非 auth 错误（notFound/transient 5xx/permissionDenied/412/network/DecodingError 等）
        // 保留 nil 降级（与原 try? 语义对称，调用方降级处理）。
        do {
            guard let item = try await metaWithProbeRetry(remotePath: remote) else {
                return nil
            }
            return item.synthesizedETag()
        } catch StorageError.authenticationFailed {
            // DEF-203：auth 子集透传，不吞 nil 致 412 误分叉
            throw StorageError.authenticationFailed
        } catch let error as StorageError {
            // DEF-203：serverError(401) 同属 auth 失效（对齐 DEF-126 isRefreshAuthFailure），透传；
            // 429 频控同样透传（避免误判 412 冲突分叉且阻止重试雪崩）；其余保留 nil 降级。
            if error.statusCode == 401 || error.isRateLimited {
                throw error
            }
            return nil
        } catch {
            if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                throw CancellationError()
            }
            // DEF-203：URLError/DecodingError 等非 StorageError 保留 nil 降级
            return nil
        }
    }

    /// CDQA-20261210（R2 清理真机观测）：百度 search/list 对密文名条目存在间歇性假 404
    /// （errno=0 且 list=[]，秒级翻转；对象实际存在、fs_id 稳定——同一对象 14:08/14:31/14:49
    /// search 结果翻转、probe diag 5/6 命中实证）。单次探测 nil 的下游危害：
    /// ① currentETag→nil→delete(path:expectedETag:) 比对 nil≠expected→误抛 412 conflict
    ///   （fail-closed 但语义错：探测失败被误归版本冲突，任务挂起等决议）；
    /// ② currentResource→nil→deletionRevision alreadyAbsent→删除静默跳过
    ///   （fail-open：远端对象残留、墓碑/legacy 不登记）。
    /// 缓解：nil 前退避重试（0/300ms/600ms 共 3 次），单次抖动率 p 的连败率压至 p³。
    /// auth 子集与 401 不重试（DEF-203 透传语义保持）；notFound/5xx/network 参与重试
    /// （假 404 可能以 errno -9 呈现），3 次全败维持调用方原 nil 降级语义。
    private func metaWithProbeRetry(remotePath: String) async throws -> BaiduPanFileItem? {
        let backoffNanos: [UInt64] = [0, 300_000_000, 600_000_000]
        for (index, delay) in backoffNanos.enumerated() {
            try Task.checkCancellation()
            if index > 0 {
                try await Task.sleep(nanoseconds: delay)
            }
            do {
                if let item = try await api.meta(remotePath: remotePath, withDlink: false) {
                    return item
                }
            } catch StorageError.authenticationFailed {
                throw StorageError.authenticationFailed
            } catch let error as StorageError {
                if error.statusCode == 401 || error.isRateLimited {
                    throw error
                }
                // notFound/5xx/network：参与重试，末次失败落回 nil 降级
            } catch {
                if Task.isCancelled || error is CancellationError || (error as? URLError)?.code == .cancelled {
                    throw CancellationError()
                }
                // URLError/DecodingError 等非 StorageError：同上参与重试
            }
        }
        return nil
    }

    /// REQ001-D.4.1 / G-C.3 第二环：远端文件探测（崩溃恢复补交成功判断）。
    /// fence.resolve → api.meta(withDlink:false) → 校验 errno==0 && fs_id 非 0 && path 非空
    /// → 返回 (byteSize, synthesizedETag)；否则 nil（远端不存在 / 虚拟根条目 / errno≠0）。
    /// 判定细节（D-05）：fs_id==0 为 fence.prefix 虚拟根条目非真实文件；errno -9/31066 为不存在语义。
    /// etag 合成复用 BaiduPanFileItem.synthesizedETag()（带引号 "bp-<fs_id>-<size>-<server_mtime>" 格式）。
    public func remoteFileProbe(path: String) async throws -> (size: Int64, etag: String?)? {
        let remote: String
        do {
            remote = try api.fence.resolve(path)
        } catch {
            return nil
        }
        // 应用根目录虚拟条目（fs_id==0）非真实文件，探测返回 nil。
        guard remote != api.fence.prefix else { return nil }
        guard let item = try? await api.meta(remotePath: remote, withDlink: false) else { return nil }
        let errno = item.errno ?? 0
        // D-05：errno==0（nil 视为 0）&& fs_id 非 nil 且非 0 && path 非空 → 真实远端文件。
        guard errno == 0,
              let fsId = item.fs_id, fsId != 0,
              item.path != nil else { return nil }
        return (item.byteSize, item.synthesizedETag())
    }
}