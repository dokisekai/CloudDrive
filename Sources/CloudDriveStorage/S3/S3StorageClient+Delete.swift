import Foundation
import CloudDriveContracts

extension S3StorageClient {
    public func delete(path: String) async throws { try await delete(path: path, expectedETag: nil) }

    /// Candidate S3 backend: no implicit recursive deletion. The caller must
    /// specify a confirmed single-object revision; object stores do not provide
    /// a single atomic transaction over an entire prefix.
    public func delete(path: String, expectedETag: String?) async throws {
        guard !path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty else { throw StorageError.invalidOperation }
        let key = resolveKey(path)
        let expected: String
        if let expectedETag {
            guard let tag = try StorageContentVerification.mutationETag(expectedETag, required: true) else { throw StorageError.invalidOperation }
            expected = tag
        } else {
            guard try await remoteFileProbe(path: path) == nil else { throw StorageError.serverError(statusCode: 412, message: "Object delete requires a verified revision") }
            let members = try await snapshotPrefix(path)
            var started = false
            do {
                for item in members.reversed() {
                    started = true
                    if item.isDirectory { try await deleteEmptyMarker(item.path) }
                    else {
                        guard let tag = try StorageContentVerification.mutationETag(item.etag, required: true) else { throw StorageError.invalidOperation }
                        try await delete(path: item.path, expectedETag: tag)
                    }
                }
                try await deleteEmptyMarker(path)
                return
            } catch {
                if started { throw StorageError.indeterminateMutation("S3 prefix delete is non-atomic; some members may have been deleted. Reconcile before retry.") }
                throw error
            }
        }
        let (url, host) = try buildURL(key: key)
        var req = URLRequest(url: url)
        req.httpMethod = "DELETE"
        req.setValue(expected, forHTTPHeaderField: "If-Match")
        signRequest(&req, host: host)
        let (_, response) = try await boundedResponse(for: req)
        guard let http = response as? HTTPURLResponse else { throw StorageError.indeterminateMutation("S3 delete response unavailable") }
        guard (200...299).contains(http.statusCode) else {
            throw StorageError.serverError(statusCode: http.statusCode, message: "S3 conditional delete rejected")
        }
    }
}
