import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CryptoKit
import UniformTypeIdentifiers

extension S3StorageClient {
    public func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        _ = try await downloadFile(path: path, to: destinationURL, expectedETag: nil, progress: progress)
    }

    public func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        try await downloadPinned(path: path, to: destinationURL, expectedETag: expectedETag, maximumBytes: nil, progress: progress)
    }

    public func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64, progress: @escaping (Double) -> Void) async throws -> String? {
        try await downloadPinned(path: path, to: destinationURL, expectedETag: expectedETag, maximumBytes: maximumBytes, progress: progress)
    }

    /// Signed reads are replayable, but only the same requested byte interval / revision.
    /// Retry transport and gateway errors, never rate limits, revision failures or cancellation.
    private func signedDownload(path: String, range: ClosedRange<Int64>? = nil,
                                expectedETag: String?, maximumBytes: Int64?,
                                progress: @escaping (Double) -> Void) async throws -> (URL, HTTPURLResponse) {
        let (url, host) = try buildURL(key: resolveKey(path))
        let condition: String?
        if let expectedETag {
            guard let strong = ContentRevision.canonicalStrongETag(expectedETag) else {
                throw StorageError.serverError(statusCode: 412, message: "S3 requires a strong revision")
            }
            condition = strong
        } else { condition = nil }
        for attempt in 0...3 {
            try Task.checkCancellation()
            var req = URLRequest(url: url)
            req.httpMethod = "GET"
            req.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
            if let range { req.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range") }
            if let condition { req.setValue(condition, forHTTPHeaderField: "If-Match") }
            // Re-sign every retry; an old signed request must not be replayed.
            signRequest(&req, host: host)
            let result: (URL, URLResponse)
            do {
                let request = req
                result = try await AsyncConcurrencyLimiter.storageDownloads.withPermit {
                    try await self.downloadCoordinator.download(session: self.downloadSession, request: request,
                                                                maximumBytes: maximumBytes, progress: progress)
                }
            } catch let error as URLError {
                if error.code == .cancelled && !Task.isCancelled && maximumBytes != nil { throw StorageError.invalidOperation }
                guard !Task.isCancelled, attempt < 3, WebDAVRetryPolicy.isRetryable(error) else { throw error }
                try await Task.sleep(nanoseconds: UInt64(1 << attempt) * 1_000_000_000)
                continue
            }
            let (temp, response) = result
            guard let http = response as? HTTPURLResponse else {
                try? FileManager.default.removeItem(at: temp)
                throw StorageError.networkError("Invalid S3 response")
            }
            if let throttle = StorageRetryAdvice.throttledResponse(http) {
                try? FileManager.default.removeItem(at: temp)
                throw throttle
            }
            if attempt < 3, [500, 502, 503, 504].contains(http.statusCode) {
                try? FileManager.default.removeItem(at: temp)
                try await Task.sleep(nanoseconds: UInt64(1 << attempt) * 1_000_000_000)
                continue
            }
            return (temp, http)
        }
        throw StorageError.networkError("S3 download retries exhausted")
    }

    private func downloadPinned(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64?, progress: @escaping (Double) -> Void) async throws -> String? {
        let (tempURL, http) = try await signedDownload(path: path, expectedETag: expectedETag, maximumBytes: maximumBytes, progress: progress)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        guard http.statusCode == 200 else { throw StorageError.serverError(statusCode: http.statusCode, message: "S3 GET rejected") }
        if let encoding = http.value(forHTTPHeaderField: "Content-Encoding"), encoding.lowercased() != "identity" { throw StorageError.invalidOperation }
        let delivered = try? StorageContentVerification.mutationETag(http.value(forHTTPHeaderField: "ETag"), required: true)
        if let expectedETag, !ContentRevision.sameStrongETag(delivered, expectedETag) {
            throw StorageError.serverError(statusCode: 412, message: "S3 response revision mismatch")
        }
        let size = try tempURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
        guard size >= 0, maximumBytes.map({ Int64(size) <= $0 }) ?? true,
              http.value(forHTTPHeaderField: "Content-Length").map({ Int64($0) == Int64(size) }) ?? true else { throw StorageError.invalidOperation }
        try Task.checkCancellation()
        let fm = FileManager.default
        let parent = destinationURL.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let stage = parent.appendingPathComponent(".clouddrive_staging_" + UUID().uuidString)
        defer { try? fm.removeItem(at: stage) }
        do { try fm.moveItem(at: tempURL, to: stage) }
        catch { try fm.copyItem(at: tempURL, to: stage) }
        try Task.checkCancellation()
        if fm.fileExists(atPath: destinationURL.path) { _ = try fm.replaceItemAt(destinationURL, withItemAt: stage) }
        else { try fm.moveItem(at: stage, to: destinationURL) }
        progress(1)
        return delivered
    }

    public func downloadRange(path: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        guard range.lowerBound >= 0, range.upperBound < Int64.max, range.upperBound - range.lowerBound < 32 * 1024 * 1024 else { throw StorageError.invalidOperation }
        let length = range.upperBound - range.lowerBound + 1
        let (temp, http) = try await signedDownload(path: path, range: range, expectedETag: expectedETag, maximumBytes: length, progress: {_ in})
        defer { try? FileManager.default.removeItem(at: temp) }
        if http.statusCode == 200 { throw StorageError.notSupported("S3 server ignored Range") }
        guard http.statusCode == 206 else { throw StorageError.serverError(statusCode: http.statusCode, message: "S3 Range rejected") }
        if let encoding = http.value(forHTTPHeaderField: "Content-Encoding"), encoding.lowercased() != "identity" { throw StorageError.invalidOperation }
        if let expectedETag, !ContentRevision.sameStrongETag(try? StorageContentVerification.mutationETag(http.value(forHTTPHeaderField: "ETag"), required: true), expectedETag) {
            throw StorageError.serverError(statusCode: 412, message: "S3 response revision mismatch")
        }
        guard let contentRange = http.value(forHTTPHeaderField: "Content-Range"), contentRange.hasPrefix("bytes ") else { throw StorageError.invalidOperation }
        let parts = contentRange.dropFirst(6).split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 2, let total = Int64(parts[1]), total > 0 else { throw StorageError.invalidOperation }
        let bounds = parts[0].split(separator: "-", omittingEmptySubsequences: false)
        guard bounds.count == 2, let start = Int64(bounds[0]), let end = Int64(bounds[1]),
              start == range.lowerBound, end >= start, end == min(range.upperBound, total - 1) else { throw StorageError.invalidOperation }
        let size = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
        guard size >= 0, Int64(size) == end - start + 1, Int64(size) <= length,
              http.value(forHTTPHeaderField: "Content-Length").map({ Int64($0) == Int64(size) }) ?? true else { throw StorageError.invalidOperation }
        try Task.checkCancellation()
        return try Data(contentsOf: temp)
    }

    public func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        try await uploadFile(localURL: localURL, to: remotePath, mode: .forceOverwrite, progress: progress)
    }
    
    @discardableResult
    public func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        let key = resolveKey(remotePath)
        
        guard !remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty else { throw StorageError.invalidOperation }
        let condition: (String, String)?
        switch mode {
        case .createIfAbsent: condition = ("If-None-Match", "*")
        case .replace(let expectedETag):
            guard let tag = try StorageContentVerification.mutationETag(expectedETag, required: true) else { throw StorageError.invalidOperation }
            condition = ("If-Match", tag)
        case .forceOverwrite: condition = nil
        }

        let payloadHash = try computeSHA256(of: localURL)
        let (url, host) = try buildURL(key: key)
        
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        if let condition { req.setValue(condition.1, forHTTPHeaderField: condition.0) }
        
        let ext = localURL.pathExtension
        let contentType = UTType(filenameExtension: ext)?.preferredMIMEType ?? "application/octet-stream"
        req.setValue(contentType, forHTTPHeaderField: "Content-Type")
        
        signRequest(&req, host: host, payloadHash: payloadHash)
        
        let http: HTTPURLResponse
        let request = req
        http = try await AsyncConcurrencyLimiter.storageUploads.withPermit {
            do { return try await self.uploadCoordinator.upload(session: self.uploadSession, request: request, source: localURL, progress: progress) }
            catch { throw StorageUploadAttemptError(underlying:error) }
        }
        if let throttle = StorageRetryAdvice.throttledResponse(http) { throw throttle }
        guard (200...299).contains(http.statusCode) else {
            throw StorageError.serverError(statusCode: http.statusCode, message: "S3 PUT rejected")
        }
        progress(1.0)
        return try? StorageContentVerification.mutationETag(http.value(forHTTPHeaderField: "ETag"), required: true)
    }
    
    func computeSHA256(of localURL: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }
        var hasher = SHA256()
        let chunkSize = 64 * 1024
        while true {
            let chunk = try handle.read(upToCount: chunkSize) ?? Data()
            if chunk.isEmpty { break }
            hasher.update(data: chunk)
        }
        let digest = hasher.finalize()
        return digest.map { String(format: "%02x", $0) }.joined()
    }
}


final class S3PinnedDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    let progress: (Double) -> Void
    let maximumBytes: Int64?
    init(progress: @escaping (Double) -> Void, maximumBytes: Int64?) {
        self.progress = progress; self.maximumBytes = maximumBytes
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if let maximumBytes, totalBytesWritten > maximumBytes || totalBytesExpectedToWrite > maximumBytes { downloadTask.cancel(); return }
        if totalBytesExpectedToWrite > 0 { progress(min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))) }
    }
}
