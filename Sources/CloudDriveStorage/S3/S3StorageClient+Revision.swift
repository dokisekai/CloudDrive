import Foundation
import CloudDriveContracts

extension S3StorageClient {
    public func remoteFileProbe(path: String) async throws -> (size: Int64, etag: String?)? {
        let (url, host) = try buildURL(key: resolveKey(path))
        var req = URLRequest(url: url)
        req.httpMethod = "HEAD"
        signRequest(&req, host: host)
        let (_, response) = try await boundedResponse(for: req)
        guard let http = response as? HTTPURLResponse else { throw StorageError.networkError("Invalid S3 HEAD response") }
        if http.statusCode == 404 { return nil }
        guard http.statusCode == 200 else { throw StorageError.serverError(statusCode: http.statusCode, message: "S3 HEAD rejected") }
        guard let length = http.value(forHTTPHeaderField: "Content-Length").flatMap(Int64.init), length >= 0 else { throw StorageError.invalidOperation }
        let tag = try? StorageContentVerification.mutationETag(http.value(forHTTPHeaderField: "ETag"), required: true)
        return (length, tag)
    }
    public func verifyUploadedContent(localURL: URL, remotePath: String) async throws -> String? {
        guard let probe = try await remoteFileProbe(path: remotePath), let etag = probe.etag,
              let localSize = try localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(localSize) == probe.size else { return nil }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("s3-proof-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            let delivered = try await downloadFile(path: remotePath, to: tmp, expectedETag: etag, maximumBytes: probe.size, progress: {_ in})
            guard delivered == etag, try StorageContentVerification.identical(localURL, tmp) else { return nil }
            try Task.checkCancellation()
            return etag
        } catch StorageError.serverError(let code, _) where code == 412 { return nil }
    }
}
