import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CryptoKit
import UniformTypeIdentifiers

extension S3StorageClient {
    public func createDirectory(path: String) async throws {
        try await createDirectoryMarker(path: path, exclusive: false)
    }

    func createDirectoryMarker(path: String, exclusive: Bool) async throws {
        let key = resolveKey(path, isDirectory: true)
        if key.isEmpty || key == "/" { return }
        
        let (url, host) = try buildURL(key: key)
        var req = URLRequest(url: url)
        req.httpMethod = "PUT"
        req.setValue("application/x-directory", forHTTPHeaderField: "Content-Type")
        req.setValue("*", forHTTPHeaderField: "If-None-Match")
        let empty = Data()
        signRequest(&req, host: host, payloadData: empty)
        req.httpBody = empty
        
        let (_, resp) = try await boundedResponse(for: req)
        guard let http = resp as? HTTPURLResponse else { throw StorageError.invalidOperation }
        if http.statusCode == 412 {
            if exclusive { throw StorageError.serverError(statusCode: 412, message: "S3 destination marker exists") }
            // Marker already exists; creating a directory is idempotent.
            guard try await exists(path: path) else { throw StorageError.serverError(statusCode: 412, message: "S3 directory marker conflict") }
            return
        }
        guard (200...299).contains(http.statusCode) else { throw StorageError.serverError(statusCode: http.statusCode, message: "S3 directory marker rejected") }
    }
}
