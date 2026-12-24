import Foundation
import CloudDriveContracts
import CloudDriveSupport

/// ETag 规范化：去掉 W/ 前缀和首尾引号，用于比较。
/// 弱 ETag（W/"abc"）和强 ETag（"abc"）在内容相同时视为同一修订。
/// 此函数在 CloudDriveStorage 和 CloudDriveFileProvider 之间共享。
public func normalizeETag(_ tag: String) -> String {
    var normalized = tag.trimmingCharacters(in: .whitespacesAndNewlines)
    // 去掉 W/ 前缀（弱 ETag 标记）
    if normalized.hasPrefix("W/") {
        normalized = String(normalized.dropFirst(2))
    }
    // 去掉首尾引号
    if normalized.count >= 2, normalized.hasPrefix("\""), normalized.hasSuffix("\"") {
        normalized = String(normalized.dropFirst().dropLast())
    }
    return normalized
}

extension WebDAVClient {
    public func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        _ = try await downloadFile(path: path, to: destinationURL, expectedETag: nil, progress: progress)
    }

    @discardableResult
    public func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        try await downloadFile(path: path, to: destinationURL, expectedETag: expectedETag, maximumBytes: nil, progress: progress)
    }

    public func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64?, progress: @escaping (Double) -> Void) async throws -> String? {
        // DEF-188 后续：Alist 对 If-Match 条件 GET 返回 500，导致访达下载全部失败。
        // 降级策略：带 If-Match 的 GET 失败（5xx）时，降级为无条件 GET，下载后仍验证 ETag。
        // 只影响读取路径；写入路径（PUT/DELETE）仍强制条件写，语义不变。
        if let expectedETag = expectedETag {
            do {
                return try await downloadFileWithConditionalGET(
                    path: path,
                    to: destinationURL,
                    expectedETag: expectedETag,
                    maximumBytes: maximumBytes,
                    progress: progress
                )
            } catch let error as WebDAVError {
                // Only the observed compatibility failure qualifies, never 412 or a gateway outage.
                if case .serverError(500) = error {
                    Logger.shared.warning(.webdav, "WebDAV: Conditional GET failed with 500; falling back to unconditional GET (ETag verification retained)")
                    return try await downloadFileUnconditional(
                        path: path,
                        to: destinationURL,
                        expectedETag: expectedETag,
                        maximumBytes: maximumBytes,
                        progress: progress
                    )
                }
                throw error
            }
        } else {
            return try await downloadFileUnconditional(
                path: path,
                to: destinationURL,
                expectedETag: nil,
                maximumBytes: maximumBytes,
                progress: progress
            )
        }
    }

    /// 带 If-Match 的条件 GET（原语义：服务端拒绝不匹配的条件）。
    private func downloadFileWithConditionalGET(
        path: String,
        to destinationURL: URL,
        expectedETag: String,
        maximumBytes: Int64?,
        progress: @escaping (Double) -> Void
    ) async throws -> String? {
        var request = URLRequest(url: try buildURL(for: path))
        request.httpMethod = "GET"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        addAuthentication(to: &request)
        request.setValue(try WebDAVEntityTag.strong(expectedETag), forHTTPHeaderField: "If-Match")
        let (temporaryURL, response): (URL, URLResponse)
        do {
            let immutableRequest = request
            let sp = PerformanceSignposts.beginInterval(PerformanceSignposts.remoteIO, name: "webdavDownload")
            defer { PerformanceSignposts.endInterval(PerformanceSignposts.remoteIO, name: "webdavDownload", sp) }
            (temporaryURL, response) = try await AsyncConcurrencyLimiter.storageDownloads.withPermit {
                try await WebDAVRetryPolicy.perform(retryHTTPStatus: { [502, 503, 504].contains($0) }, describeRequest: { immutableRequest }) {
                    try await self.downloadCoordinator.download(session: self.downloadSession, request: immutableRequest, maximumBytes: maximumBytes, progress: progress)
                }
            }
        } catch let error as URLError where maximumBytes != nil && error.code == .cancelled && !Task.isCancelled {
            throw StorageError.notSupported("Verification download exceeded its expected payload size")
        }
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        if let throttle = StorageRetryAdvice.throttledResponse(response) { throw throttle }
        guard let http = response as? HTTPURLResponse else { throw WebDAVError.invalidResponse }
        guard http.statusCode == 200 else { throw WebDAVError.serverError(http.statusCode) }
        if let encoding = http.value(forHTTPHeaderField: "Content-Encoding"), encoding.lowercased() != "identity" { throw WebDAVError.invalidResponse }
        // Compare strong validators only; weak tags cannot prove identical bytes.
        let responseETag = http.value(forHTTPHeaderField: "ETag")
        if !ContentRevision.sameStrongETag(expectedETag, responseETag) {
            throw WebDAVError.invalidResponse
        }
        if let maximumBytes {
            let size = try temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
            guard size >= 0, Int64(size) <= maximumBytes else { throw StorageError.notSupported("Verification download exceeded its expected payload size") }
        }
        try Task.checkCancellation()
        let manager = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let staged = parent.appendingPathComponent(".clouddrive-download-" + UUID().uuidString)
        defer { try? manager.removeItem(at: staged) }
        do {
            try manager.moveItem(at: temporaryURL, to: staged)
        } catch {
            try manager.copyItem(at: temporaryURL, to: staged)
        }
        if manager.fileExists(atPath: destinationURL.path) {
            _ = try manager.replaceItemAt(destinationURL, withItemAt: staged)
        } else {
            try manager.moveItem(at: staged, to: destinationURL)
        }
        progress(1.0)
        return responseETag
    }

    /// 无条件 GET + 客户端 ETag 验证（降级路径）。
    /// 服务端不支持条件 GET 时的 fallback：下载后自行比对 ETag，不一致则报 412 冲突。
    private func downloadFileUnconditional(
        path: String,
        to destinationURL: URL,
        expectedETag: String?,
        maximumBytes: Int64?,
        progress: @escaping (Double) -> Void
    ) async throws -> String? {
        var request = URLRequest(url: try buildURL(for: path))
        request.httpMethod = "GET"
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        addAuthentication(to: &request)
        // 不带 If-Match：无条件请求
        let (temporaryURL, response): (URL, URLResponse)
        do {
            let immutableRequest = request
            let sp = PerformanceSignposts.beginInterval(PerformanceSignposts.remoteIO, name: "webdavDownloadUnconditional")
            defer { PerformanceSignposts.endInterval(PerformanceSignposts.remoteIO, name: "webdavDownloadUnconditional", sp) }
            (temporaryURL, response) = try await AsyncConcurrencyLimiter.storageDownloads.withPermit {
                try await WebDAVRetryPolicy.perform(retryHTTPStatus: { expectedETag == nil && [500, 502, 503, 504].contains($0) }, describeRequest: { immutableRequest }) {
                    try await self.downloadCoordinator.download(session: self.downloadSession, request: immutableRequest, maximumBytes: maximumBytes, progress: progress)
                }
            }
        } catch let error as URLError where maximumBytes != nil && error.code == .cancelled && !Task.isCancelled {
            throw StorageError.notSupported("Verification download exceeded its expected payload size")
        }
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        if let throttle = StorageRetryAdvice.throttledResponse(response) { throw throttle }
        guard let http = response as? HTTPURLResponse else { throw WebDAVError.invalidResponse }
        guard http.statusCode == 200 else { throw WebDAVError.serverError(http.statusCode) }
        if let encoding = http.value(forHTTPHeaderField: "Content-Encoding"), encoding.lowercased() != "identity" { throw WebDAVError.invalidResponse }
        // 客户端验证：下载后的 ETag 必须与期望一致，否则报 412 冲突。
        // Compare strong validators only; weak tags cannot prove identical bytes.
        if let expectedETag {
            let responseETag = http.value(forHTTPHeaderField: "ETag")
            if !ContentRevision.sameStrongETag(expectedETag, responseETag) {
                Logger.shared.error(.webdav, "WebDAV: Unconditional GET returned mismatched ETag; remote revision changed during download")
                throw StorageError.serverError(statusCode: 412, message: "Remote revision changed during unconditional download")
            }
        }
        if let maximumBytes {
            let size = try temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
            guard size >= 0, Int64(size) <= maximumBytes else { throw StorageError.notSupported("Verification download exceeded its expected payload size") }
        }
        try Task.checkCancellation()
        let manager = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        try manager.createDirectory(at: parent, withIntermediateDirectories: true)
        let staged = parent.appendingPathComponent(".clouddrive-download-" + UUID().uuidString)
        defer { try? manager.removeItem(at: staged) }
        do {
            try manager.moveItem(at: temporaryURL, to: staged)
        } catch {
            try manager.copyItem(at: temporaryURL, to: staged)
        }
        if manager.fileExists(atPath: destinationURL.path) {
            _ = try manager.replaceItemAt(destinationURL, withItemAt: staged)
        } else {
            try manager.moveItem(at: staged, to: destinationURL)
        }
        progress(1.0)
        return http.value(forHTTPHeaderField: "ETag")
    }

    /// 下载指定字节范围 (HTTP Range: bytes=start-end)
    public func downloadRange(path: String, range: ClosedRange<Int64>) async throws -> Data {
        try await downloadRange(path: path, range: range, expectedETag: nil)
    }

    public func downloadRange(path: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        guard range.lowerBound >= 0, range.upperBound < Int64.max,
              range.upperBound - range.lowerBound < 32 * 1024 * 1024 else {
            throw WebDAVError.invalidPath
        }
        let requestedLength = range.upperBound - range.lowerBound + 1
        var request = URLRequest(url: try buildURL(for: path))
        request.httpMethod = "GET"
        addAuthentication(to: &request)
        request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        request.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        if let expectedETag { request.setValue(try WebDAVEntityTag.strong(expectedETag), forHTTPHeaderField: "If-Match") }
        // Stream to disk: a server ignoring Range must not load a huge file into RAM.
        let (temporaryURL, response): (URL, URLResponse)
        do {
            let rangeRequest = request
            (temporaryURL, response) = try await AsyncConcurrencyLimiter.storageDownloads.withPermit {
                try Task.checkCancellation()
                return try await WebDAVRetryPolicy.perform(describeRequest: { rangeRequest }) {
                    try await self.downloadCoordinator.download(session: self.downloadSession, request: rangeRequest, maximumBytes: requestedLength)
                }
            }
        } catch let error as URLError where error.code == .cancelled && !Task.isCancelled {
            throw WebDAVError.invalidResponse
        }
        defer { try? FileManager.default.removeItem(at: temporaryURL) }
        if let throttle = StorageRetryAdvice.throttledResponse(response) { throw throttle }
        guard let http = response as? HTTPURLResponse else { throw WebDAVError.invalidResponse }
        guard http.statusCode == 206 else {
            if http.statusCode == 200 { throw StorageError.notSupported("WebDAV server ignored Range") }
            throw WebDAVError.serverError(http.statusCode)
        }
        if let encoding = http.value(forHTTPHeaderField: "Content-Encoding"), encoding.lowercased() != "identity" { throw WebDAVError.invalidResponse }
        // Compare strong validators only; weak tags cannot prove identical bytes.
        if let expectedETag {
            let responseETag = http.value(forHTTPHeaderField: "ETag")
            if !ContentRevision.sameStrongETag(expectedETag, responseETag) { throw WebDAVError.invalidResponse }
        }
        guard let contentRange = http.value(forHTTPHeaderField: "Content-Range"),
              contentRange.hasPrefix("bytes ") else { throw WebDAVError.invalidResponse }
        let parts = contentRange.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2 else { throw WebDAVError.invalidResponse }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]),
              start == range.lowerBound, end >= start, end <= range.upperBound,
              parts[1] == "*" || (Int64(parts[1]).map { $0 > end } ?? false) else { throw WebDAVError.invalidResponse }
        let requiredEnd = Int64(parts[1]).map { min(range.upperBound, $0 - 1) } ?? range.upperBound
        guard end == requiredEnd else { throw WebDAVError.invalidResponse }
        let size = try temporaryURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
        guard size == end - start + 1, size <= requestedLength else { throw WebDAVError.invalidResponse }
        try Task.checkCancellation()
        return try Data(contentsOf: temporaryURL)
    }

    public func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        _ = try await uploadFile(localURL: localURL, to: remotePath, expectedETag: nil, progress: progress)
    }

    /// If-Match / If-None-Match conditional upload
    @discardableResult
    public func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        guard FileManager.default.fileExists(atPath: localURL.path) else { throw WebDAVError.fileNotFound }
        var request = URLRequest(url: try mutationURL(for: remotePath))
        request.httpMethod = "PUT"
        addAuthentication(to: &request)
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        switch mode {
        case .createIfAbsent:
            request.setValue("*", forHTTPHeaderField: "If-None-Match")
        case .replace(let expectedETag):
            request.setValue(try WebDAVEntityTag.strong(expectedETag), forHTTPHeaderField: "If-Match")
        case .forceOverwrite:
            break
        }
        // An ambiguous transport/5xx failure is not replayed: PUT may already
        // have committed. A definitive 412 remains a conflict and is never proved away.
        do {
            let immutableRequest=request
            let http=try await AsyncConcurrencyLimiter.storageUploads.withPermit {
                try Task.checkCancellation()
                return try await self.uploadCoordinator.upload(session:self.uploadSession,request:immutableRequest,source:localURL,progress:progress)
            }
            // A received definitive response outranks concurrent cancellation.
            // In particular, cancellation must never hide a real 412 conflict.
            guard [200, 201, 204].contains(http.statusCode) else {
                if http.statusCode == 412 { throw StorageError.serverError(statusCode: 412, message: "Precondition Failed") }
                throw WebDAVError.serverError(http.statusCode)
            }
            try Task.checkCancellation()
            progress(1.0)
            return http.value(forHTTPHeaderField: "ETag")
        } catch {
            if StorageContentVerification.isDefinitiveUploadRejection(error) { throw error }
            // Only a lost reply or server-side ambiguous failure can represent
            // our prior commit. All-byte comparison of a revision-bound GET proves it.
            if StorageContentVerification.mayHaveCommitted(error),
               let verified = try? await verifyUploadedContent(localURL: localURL, remotePath: remotePath) {
                do { try Task.checkCancellation() }
                catch { throw StorageUploadAttemptError(underlying: error) }
                progress(1.0)
                return verified
            }
            // Local source/URL/ETag validation above is outside this boundary.
            // Everything else escaped from the started request remains unproven.
            throw StorageUploadAttemptError(underlying: error)
        }
    }

    /// All-byte proof for one exact strong revision. The Depth: 0 snapshot selects
    /// the validator, If-Match pins the GET, and the response must repeat that tag.
    public func verifyUploadedContent(localURL: URL, remotePath: String) async throws -> String? {
        let storage = WebDAVStorageClient(webDAVClient: self)
        guard let resource = try await storage.currentResource(path: remotePath), !resource.isDirectory,
              let rawETag = resource.etag,
              let etag = try? WebDAVEntityTag.strong(rawETag) else { return nil }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("dav-verify-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let size = try localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
        guard size >= 0, resource.contentLength == Int64(size) else { return nil }
        let delivered: String?
        do {
            delivered = try await downloadFile(path: remotePath, to: temporary, expectedETag: etag, maximumBytes: Int64(size)) { _ in }
        } catch WebDAVError.serverError(let code) where code == 412 {
            // The pinned revision changed between the PROPFIND snapshot and the
            // If-Match GET. Proof is read-only: "not proven" is nil, not an error.
            return nil
        }
        guard delivered == etag, try StorageContentVerification.identical(localURL, temporary) else { return nil }
        try Task.checkCancellation()
        return etag
    }

    /// If-Match makes the server reject a stale editor without changing remote bytes.
    @discardableResult
    public func uploadFile(localURL: URL, to remotePath: String, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        if let etag = expectedETag {
            return try await uploadFile(localURL: localURL, to: remotePath, mode: .replace(expectedETag: etag), progress: progress)
        } else {
            return try await uploadFile(localURL: localURL, to: remotePath, mode: .forceOverwrite, progress: progress)
        }
    }

}
