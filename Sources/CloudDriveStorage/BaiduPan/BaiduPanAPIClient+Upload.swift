//
//  BaiduPanAPIClient+Upload.swift
//  CloudDriveStorage
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  上传编排：locateupload → precreate → superfile2(分片) → create
//
//  官方注意事项：
//  - 上传域名由 locateupload 动态下发，expire 仅 60 秒，**禁止缓存**
//  - precreate 的 path/size/isdir/rtype/block_list 必须与 create 阶段逐字一致
//  - 只上传 precreate 返回的 block_list 指定的分片（秒传/断点续传）
//  - 单文件分片数不得超过 1024
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CryptoKit

extension BaiduPanAPIClient {

    /// 单文件上传总流程（公共入口，含 31364/31365 降档恢复包装）。
    /// - Parameters:
    ///   - mode: `.createIfAbsent` → rtype=2（冲突报错 errno -8/31061）；`.replace`/`.forceOverwrite` → rtype=3（覆盖）
    ///   - progress: 0...1
    /// - Returns: 合成 ETag（百度不提供强 ETag，仅供乐观并发检测）
    ///
    /// REQ001-A.2.3.5（AD-93 R-h）：降档恢复链落本包装层——31364/31365 → userInfo() 重取 vip_type（D-08 第三触发，
    /// storeUserInfo UPSERT 自动更新 cachedTier）→ clearCheckpoint 废弃旧 uploadid（R-05：旧 sliceSize 分片与新 tier
    /// 不兼容，必须重 precreate 获取新 uploadid）→ 用新 tier 重试 uploadFileOnce。
    /// 降档重试上限=1（R-e）：新 tier 仍 31364/31365=真超限 → 第二次 throw 穿透给调用方（Sync 挂起），不无限降档。
    @discardableResult
    public func uploadFile(
        localURL: URL,
        remotePath: String,
        tier: BaiduPanTier,
        mode: StorageWriteMode,
        progress: @escaping (Double) -> Void
    ) async throws -> String {
        do {
            return try await uploadFileOnce(
                localURL: localURL,
                remotePath: remotePath,
                tier: tier,
                mode: mode,
                progress: progress
            )
        } catch let originalError {
            // R-b/R-f：isTierDowngradeError 判 .notSupported + message 含 errno 码 31364/31365
            guard BaiduPanErrorMapping.isTierDowngradeError(originalError) else { throw originalError }
            // D-08 第三触发：userInfo() 重取 vip_type（storeUserInfo UPSERT 覆盖 baidupan_user_info，cachedTier 下次自然读到新值）
            // userInfo 自身失败（网络/鉴权/404 等）时不掩盖原始降档错误——回抛原始 31364/31365 给调用方，
            // 保持 preflight 守卫「先于 precreate 网络」语义（A.2.3.1 T-3c：precreate hits==0 不变）。
            let newTier: BaiduPanTier
            do {
                let info = try await userInfo()
                newTier = BaiduPanTier(vipType: info.vip_type ?? 0)
            } catch {
                throw originalError  // AD-100：回抛原始降档错误——内层 catch 隐式 error 遮蔽已规避
            }
            // R-05：废弃旧 uploadid（旧 sliceSize 分片与新 tier 不兼容；clearCheckpoint 复用既有 DELETE，L1302）
            tokenStore.clearCheckpoint(path: remotePath)
            // R-e：降档重试上限=1——此 call 不再被 catch 包裹，新 tier 仍 throw isTierDowngradeError 时穿透给调用方
            return try await uploadFileOnce(
                localURL: localURL,
                remotePath: remotePath,
                tier: newTier,
                mode: mode,
                progress: progress
            )
        }
    }

    /// 单次上传编排（locateupload → precreate → superfile2 分片 → create），不含降档恢复。
    /// 被 `uploadFile` 包装层调用；31364/31365 抛出后由包装层决定是否降档重试。
    @discardableResult
    private func uploadFileOnce(
        localURL: URL,
        remotePath: String,
        tier: BaiduPanTier,
        mode: StorageWriteMode,
        progress: @escaping (Double) -> Void
    ) async throws -> String {

        try fence.assertWithinFence(remotePath)

        let attrs = try FileManager.default.attributesOfItem(atPath: localURL.path)
        let fileSize = (attrs[.size] as? NSNumber)?.int64Value ?? 0

        guard fileSize <= tier.maxFileSize else {
            throw StorageError.notSupported(
                "文件 \(fileSize) B 超过当前会员档位上限 \(tier.maxFileSize) B（errno 31365）"
            )
        }

        // 分片数不得超过 1024
        let sliceSize = tier.sliceSize
        let sliceCount = fileSize == 0 ? 1 : Int((fileSize + sliceSize - 1) / sliceSize)
        guard sliceCount <= 1024 else {
            throw StorageError.notSupported("分片数 \(sliceCount) 超过上限 1024")
        }

        // FR-11/R-05：首片（非末片）必须 ≥4MB。现行三档 sliceSize 均 ≥4MB（Support L27-33），
        // 本守卫把该结构前提显式化——防未来档位表变更破坏前提；单片文件（首片即末片）豁免。
        if sliceCount > 1 {
            guard sliceSize >= 4 * 1024 * 1024 else {
                throw StorageError.notSupported("首片大小 \(sliceSize) B 低于下限 4 MB（非末片约束）")
            }
        }

        let rtype: Int = (mode == .createIfAbsent) ? 2 : 3

        // 1) 计算全部分片 MD5
        let digests = try Self.sliceMD5s(of: localURL, sliceSize: sliceSize, sliceCount: sliceCount)
        let contentMD5 = (try? Self.fileMD5(of: localURL)) ?? ""
        let sliceMD5 = (try? Self.headMD5(of: localURL, length: min(256 * 1024, max(fileSize, 1)))) ?? ""

        // 2) precreate（含断点恢复：命中已有检查点时携带原 uploadid）
        let checkpointKey = Self.scopedVaultPathKey(vaultID: vaultID, path: remotePath)
        // DEF-070 D2：断点恢复前校验 checkpoint 与当前文件一致（size/rtype/sliceSize/blockMD5），
        // 任一不一致则丢弃 checkpoint 走全新 uploadid（幂等退化到全新上传），避免以旧 uploadid 续传新内容导致分片错位/损坏。
        // 不比对文件修改时间（AD-28 §6 步骤 3.3：修改时间易被 Finder 触动但内容未变，会误弃有效 checkpoint）。
        let rawCheckpoint = tokenStore.loadCheckpoint(path: checkpointKey)
        let existing: BaiduPanUploadCheckpoint? = {
            guard let cp = rawCheckpoint else { return nil }
            guard cp.size == fileSize,
                  cp.rtype == rtype,
                  cp.sliceSize == sliceSize,
                  cp.blockMD5 == digests else {
                Logger.shared.warning(.system, "⚠️ [BaiduPan] Checkpoint discarded (content mismatch) for \(checkpointKey)")
                return nil
            }
            return cp
        }()

        let (uploadid, missingSlices) = try await precreate(
            path: remotePath,
            size: fileSize,
            rtype: rtype,
            blockList: digests,
            contentMD5: contentMD5,
            sliceMD5: sliceMD5,
            resumeUploadID: existing?.uploadid
        )

        guard !missingSlices.isEmpty else {
            // 秒传命中：全部已在云端，直接进入 create
            progress(0.95)
            // G-1（A.2.3.2）：秒传路径补 progress(1.0)，与多片路径 L159 行为对齐；
            // createFile throw 时不到达=正确（失败不报 100%）；A.2.3.1 T-10 lastProgress>=0.9 零回归（1.0>=0.9）。
            let etag = try await createFile(
                remotePath: remotePath,
                size: fileSize,
                rtype: rtype,
                uploadID: uploadid,
                blockList: digests
            )
            tokenStore.clearCheckpoint(path: checkpointKey)
            progress(1.0)
            return etag
        }

        // 3) 获取上传域名（60 秒有效，禁止缓存）
        // DEF-123 ①D3：上传域名 expire 仅 60s，长上传分片循环复用单次取到的 host 中途可能过期。
        //   改 var host：分片遇 HTTP 4xx（域名失效特征）时重新 locateUpload 取新域名重试该片（见循环内 catch）。
        // DEF-123 ②D4：取消 resultMD5s——create 的 block_list 必须与 precreate 逐字一致（官方约束，文件头 L12），
        //   故 create 直接用本地 digests，不再以 superfile2 返回的 remoteMD5 替换（副带消除 resp.md5 ?? "" 空串污染）。
        var host = try await locateUpload(path: remotePath, uploadID: uploadid)

        var checkpoint = BaiduPanUploadCheckpoint(
            path: checkpointKey,
            uploadid: uploadid,
            size: fileSize,
            sliceSize: sliceSize,
            rtype: rtype,
            blockMD5: digests,
            completedSlices: [],
            sliceMD5s: digests,
            state: .uploading
        )
        tokenStore.saveCheckpoint(checkpoint)

        let uploadedBytes = (sliceCount - missingSlices.count) * Int(sliceSize)
        // DEF-123 ③：进度按各分片实际长度（sliceLength）累计——旧式 (index+1)*sliceLength(seq) 按当前片长度
        //   ×序数估算，末片偏短时累计偏小且与 uploadedBytes 的 sliceSize 口径不一致；改 prefix 累加各片实际长度。
        for (index, seq) in missingSlices.enumerated() {
            // DEF-123 ①D3：分片遇 HTTP 4xx（域名失效，排除 412 冲突/429 频控——重 locate 无益）→重新 locateUpload
            //   取新域名后重试该片一次；二次仍失败则穿透抛错。5xx/errno 业务错误/网络错误不重 locate（穿透）。
            // DEF-123 ②D4：不再回写 remoteMD5——superfile2 返回值仅作上传确认，不入 block_list（precreate↔create 逐字一致）。
            do {
                _ = try await uploadSlice(
                    host: host,
                    path: remotePath,
                    uploadID: uploadid,
                    seq: seq,
                    localURL: localURL,
                    offset: checkpoint.sliceOffset(seq),
                    length: checkpoint.sliceLength(seq)
                )
            } catch let sliceError {
                let hostStale: Bool
                if let se = sliceError as? StorageError, case .serverError(let code, _) = se {
                    hostStale = code >= 400 && code < 500 && code != 412 && code != 429
                } else {
                    hostStale = false
                }
                guard hostStale else { throw sliceError }
                host = try await locateUpload(path: remotePath, uploadID: uploadid)
                _ = try await uploadSlice(
                    host: host,
                    path: remotePath,
                    uploadID: uploadid,
                    seq: seq,
                    localURL: localURL,
                    offset: checkpoint.sliceOffset(seq),
                    length: checkpoint.sliceLength(seq)
                )
            }
            checkpoint.completedSlices.append(seq)
            checkpoint.state = .uploading
            tokenStore.saveCheckpoint(checkpoint)
            // 累计 0...index 各片的实际长度（含末片偏短），替代 (index+1)*sliceLength(seq) 错估
            let done = uploadedBytes + (0...index).reduce(0) { $0 + Int(checkpoint.sliceLength(missingSlices[$1])) }
            progress(fileSize == 0 ? 0.9 : min(0.95, Double(done) / Double(fileSize)))
        }

        checkpoint.state = .merging
        tokenStore.saveCheckpoint(checkpoint)

        // 5) create 合并
        // DEF-123 ②D4：block_list 用本地 digests（与 precreate 阶段逐字一致），不再用已取消的 resultMD5s。
        let etag = try await createFile(
            remotePath: remotePath,
            size: fileSize,
            rtype: rtype,
            uploadID: uploadid,
            blockList: digests
        )
        tokenStore.clearCheckpoint(path: checkpointKey)
        progress(1.0)
        return etag
    }

    // MARK: - 四段式

    private func precreate(
        path: String,
        size: Int64,
        rtype: Int,
        blockList: [String],
        contentMD5: String,
        sliceMD5: String,
        resumeUploadID: String?
    ) async throws -> (uploadID: String, missingBlockList: [Int]) {
        let url = try await buildAuthURL("\(Self.apiBase)/xpan/file", [
            URLQueryItem(name: "method", value: "precreate"),
        ])
        var body: [String: String] = [
            "path": path,
            "size": String(size),
            "isdir": "0",
            "autoinit": "1",
            "rtype": String(rtype),
            "block_list": Self.jsonStringArray(blockList),
        ]
        if !contentMD5.isEmpty { body["content-md5"] = contentMD5 }
        if !sliceMD5.isEmpty { body["slice-md5"] = sliceMD5 }
        if let resumeUploadID, !resumeUploadID.isEmpty {
            body["uploadid"] = resumeUploadID
        }
        let resp: BaiduPanPrecreateResponse = try await formPOST(url: url, body: body, as: BaiduPanPrecreateResponse.self)
        guard let uploadid = resp.uploadid, !uploadid.isEmpty else {
            throw StorageError.invalidOperation
        }
        let missing = resp.block_list ?? Array(0..<blockList.count)
        // The service returns zero-based indexes, not digests. Do not seek,
        // upload, or merge if it describes an impossible set of slices.
        guard missing.allSatisfy({ blockList.indices.contains($0) }),
              Set(missing).count == missing.count else {
            throw StorageError.serverError(statusCode: 502, message: "Invalid BaiduPan precreate slice indexes")
        }
        return (uploadid, missing)
    }

    /// 获取上传域名（expire 60 秒，必须现取现用）
    private func locateUpload(path: String, uploadID: String) async throws -> String {
        try limiter.checkServerCooldown()
        let token = try await accessToken()
        let appIDValue = config.appID.isEmpty ? "250528" : config.appID
        let url = try apiURL("\(Self.locateUploadBase)", [
            URLQueryItem(name: "method", value: "locateupload"),
            URLQueryItem(name: "appid", value: appIDValue),
            URLQueryItem(name: "access_token", value: token),
            URLQueryItem(name: "path", value: path),
            URLQueryItem(name: "uploadid", value: uploadID),
            URLQueryItem(name: "upload_version", value: "2.0"),
        ])
        let req = makeRequest(url)
        try await prepareDriveRequest()
        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else { throw StorageError.networkError("Invalid response") }
        if http.statusCode == 429 { _ = try validateHTTP(http, operation: "locateupload") }
        guard (200...299).contains(http.statusCode) else {
            throw StorageError.networkError("locateupload failed")
        }
        let resp = try decode(BaiduPanLocateUploadResponse.self, from: data)
        // REQ001-A.2.9 R-9A：改走 extractErrno(.locateUpload) 解析（防死代码，三套字段白名单分流）。
        // 行为等价：error_code==0/缺失 → extractErrno 返 nil（成功）；否则 → map(errno:errmsg:) throw。
        // 上方 try decode(BaiduPanLocateUploadResponse.self) 已成功，extractErrno 的 decode 同数据源必成功。
        if let (code, msg) = try BaiduPanErrorMapping.extractErrno(body: data, endpoint: .locateUpload) {
            throw mapServerError(errno: code, message: msg, operation: "locateupload")
        }
        var candidates: [String] = []
        if let h = resp.host, !h.isEmpty {
            candidates.append(h)
        }
        for s in (resp.servers ?? []) + (resp.bak_servers ?? []) {
            if !s.server.isEmpty {
                candidates.append(s.server)
            }
        }
        guard let rawHost = candidates.first(where: { $0.hasPrefix("https://") })
                ?? candidates.first else {
            throw StorageError.networkError("locateupload returned no usable host")
        }
        let host = (rawHost.hasPrefix("http://") || rawHost.hasPrefix("https://")) ? rawHost : "https://\(rawHost)"
        return host
    }

    /// 上传单个分片
    private func uploadSlice(
        host: String,
        path: String,
        uploadID: String,
        seq: Int,
        localURL: URL,
        offset: Int64,
        length: Int64
    ) async throws -> String {
        try limiter.checkServerCooldown()
        let token = try await accessToken()
        let url = try apiURL("\(host)/rest/2.0/pcs/superfile2", [
            URLQueryItem(name: "method", value: "upload"),
            URLQueryItem(name: "access_token", value: token),
            URLQueryItem(name: "type", value: "tmpfile"),
            URLQueryItem(name: "path", value: path),
            URLQueryItem(name: "uploadid", value: uploadID),
            URLQueryItem(name: "partseq", value: String(seq)),
        ])
        let boundary = "----CloudDriveBaiduPan\(UUID().uuidString)"
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"file\"; filename=\"part-\(seq)\"\r\n".data(using: .utf8)!)
        body.append("Content-Type: application/octet-stream\r\n\r\n".data(using: .utf8)!)
        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(offset))
        let chunk = (try handle.read(upToCount: Int(length))) ?? Data()
        guard Int64(chunk.count) == length else {
            throw StorageError.fileSystemError("The local file changed while staging an upload slice")
        }
        body.append(chunk)
        body.append("\r\n--\(boundary)--\r\n".data(using: .utf8)!)

        var req = makeRequest(url)
        req.httpMethod = "POST"
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")

        try await prepareDriveRequest(transfer: true)
        let (data, response) = try await session.upload(for: req, from: body)
        guard let http = response as? HTTPURLResponse else { throw StorageError.networkError("Invalid response") }
        if http.statusCode == 429 { _ = try validateHTTP(http, operation: "upload-slice") }
        guard (200...299).contains(http.statusCode) else {
            throw StorageError.serverError(statusCode: http.statusCode, message: "slice \(seq) upload failed")
        }
        let resp = try decode(BaiduPanSliceUploadResponse.self, from: data)
        if let errno = resp.errno, errno != 0 {
            throw mapServerError(errno: errno, message: nil, operation: "upload-slice")
        }
        return resp.md5 ?? ""
    }

    /// 合并分片生成文件
    private func createFile(
        remotePath: String,
        size: Int64,
        rtype: Int,
        uploadID: String,
        blockList: [String]
    ) async throws -> String {
        let url = try await buildAuthURL("\(Self.apiBase)/xpan/file", [
            URLQueryItem(name: "method", value: "create"),
            ])
        let resp: BaiduPanCreateResponse = try await formPOST(url: url, body: [
            "path": remotePath,
            "size": String(size),
            "isdir": "0",
            "rtype": String(rtype),
            "uploadid": uploadID,
            "block_list": Self.jsonStringArray(blockList),
        ], as: BaiduPanCreateResponse.self)
        // G-2（AD-88 R-c）：fs_id=数据类必需字段 nil→throw——防 `bp-0-…` 垃圾 ETag 入库污染合成 ETag 消费链
        //（区别于 path/size 校验类字段 nil→skip 的 AD-30 R-1 口径；500 永久失败保留 payload，fail-closed）。
        guard let fsID = resp.fs_id, fsID != 0 else {
            throw StorageError.serverError(statusCode: 500, message: "Server returned no fs_id")
        }
        let mtime = resp.mtime ?? 0
        // DEF-202（AD-129 R-3）：mtime==0 无守卫可产垃圾合成 ETag `bp-<fs_id>-<size>-0` 入库
        //（下次 modify 必 412 误分叉，与 DEF-187 同族异源）；补守卫与 :362 fs_id 守卫同范式，
        // 500 永久失败保留 payload fail-closed，绝不放行垃圾 ETag 进入合成消费链。
        guard mtime != 0 else {
            throw StorageError.serverError(statusCode: 500, message: "Server returned no mtime")
        }
        // D-03a：post-create 校验 resp.path == 请求路径（AD-30 R-1：resp.path==nil 跳过，信任 errno==0）。
        // rtype=2 下 block_list 不同→服务端擅自重命名（errno=0 且 resp.path≠请求路径）→ 等同冲突走 412 分叉
        // （spec §4.2），绝不静默接受错位路径（否则 sync_items.remote_path 与云端实际文件名错位）
        if let respPath = resp.path, respPath != remotePath {
            throw StorageError.serverError(statusCode: 412, message: "Server renamed to \(respPath)")
        }
        // G-1（AD-88 R-c）：「大小正确」显式校验——服务端 size 错位（截断/错位合并）=协议违反非冲突语义，
        // 走 serverError(500) 永久失败保留 payload，绝不走 412 分叉保留垃圾副本；nil→skip 同 AD-30 R-1 口径。
        if let serverSize = resp.size, serverSize != UInt64(size) {
            throw StorageError.serverError(statusCode: 500, message: "Server size mismatch: expected \(size), got \(serverSize)")
        }
        // 覆盖上传会更换 fsID，而 dlink 按路径缓存 8 小时；成功后必须作废旧链接，
        // 否则后续下载会在元数据已显示新尺寸时仍取回上一代密文。
        invalidateDlink(path: remotePath)
        // REQ001-A.2.10（AD-109 R-1B）：经 BaiduPanSyntheticETag.stringValue 产出 QUOTED 合成 ETag，
        // 统一三写入点格式（枚举落库/上传回写/meta 预探测均 QUOTED），消除 GAP-1（modify 二次循环假性 412）。
        return BaiduPanSyntheticETag(fsID: fsID, size: size, serverMtime: Int64(mtime)).stringValue
    }

    // MARK: - 摘要工具

    private static func jsonStringArray(_ items: [String]) -> String {
        let encoded = items.map { "\"\($0)\"" }.joined(separator: ",")
        return "[\(encoded)]"
    }

    private static func sliceMD5s(of url: URL, sliceSize: Int64, sliceCount: Int) throws -> [String] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var out: [String] = []
        out.reserveCapacity(sliceCount)
        for i in 0..<sliceCount {
            try handle.seek(toOffset: UInt64(Int64(i) * sliceSize))
            let data = (try handle.read(upToCount: Int(sliceSize))) ?? Data()
            out.append(md5Hex(data))
        }
        return out
    }

    private static func headMD5(of url: URL, length: Int64) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let data = (try handle.read(upToCount: Int(length))) ?? Data()
        return md5Hex(data)
    }

    private static func fileMD5(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = Insecure.MD5()
        while autoreleasepool(invoking: {
            guard let chunk = try? handle.read(upToCount: 1024 * 1024), !chunk.isEmpty else {
                return false
            }
            hasher.update(data: chunk)
            return true
        }) {}
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }

    static func md5Hex(_ data: Data) -> String {
        let digest = Insecure.MD5.hash(data: data)
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}