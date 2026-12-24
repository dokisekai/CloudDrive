import Foundation
import CloudDriveContracts

extension S3StorageClient {
    public func copy(from sourcePath: String, to destinationPath: String) async throws {
        _ = try await copy(from: sourcePath, to: destinationPath, expectedETag: nil)
    }
    public func copy(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        guard sourcePath != destinationPath else { throw StorageError.invalidOperation }
        // Exact source probe + pinned download + conditional destination write.
        guard let source = try await remoteFileProbe(path: sourcePath), let etag = source.etag else {
            guard expectedETag == nil, try await exists(path: sourcePath) else { throw StorageError.notFound }
            try await copyPrefix(from: sourcePath, to: destinationPath)
            return nil
        }
        return try await copyPinnedObject(from: sourcePath, to: destinationPath, revision: etag,
                                          size: source.size, mode: expectedETag.map { .replace(expectedETag: $0) } ?? .createIfAbsent)
    }

    func copyPinnedObject(from source: String, to destination: String, revision: String, size: Int64, mode: StorageWriteMode) async throws -> String? {
        let staged = FileManager.default.temporaryDirectory.appendingPathComponent("s3-copy-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: staged) }
        guard try await downloadFile(path: source, to: staged, expectedETag: revision, maximumBytes: size, progress: {_ in}) == revision else {
            throw StorageError.serverError(statusCode: 412, message: "S3 source changed")
        }
        let tag = try await uploadFile(localURL: staged, to: destination, mode: mode, progress: {_ in})
        guard let verified = try await verifyUploadedContent(localURL: staged, remotePath: destination), verified == tag else {
            throw StorageError.indeterminateMutation("S3 destination copy unverified")
        }
        return verified
    }
}
