import Foundation
import CloudDriveContracts

extension S3StorageClient {
    /// S3 signs the exact origin and request; redirects are never followed.
    func boundedResponse(for request: URLRequest, maximumBytes: Int64 = 8 * 1024 * 1024) async throws -> (Data, URLResponse) {
        let delegate = S3PinnedDownloadDelegate(progress: {_ in}, maximumBytes: request.httpMethod == "HEAD" ? nil : maximumBytes)
        let (temp, response) = try await session.download(for: request, delegate: delegate)
        defer { try? FileManager.default.removeItem(at: temp) }
        if let throttle = StorageRetryAdvice.throttledResponse(response) { throw throttle }
        guard let length = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              length >= 0, Int64(length) <= maximumBytes else { throw StorageError.invalidOperation }
        return (try Data(contentsOf: temp), response)
    }
}
