import Foundation
import CloudDriveContracts

extension RemoteFilesystemStorageClient {
    public func copy(from sourcePath: String, to destinationPath: String) async throws {
        _ = try await copy(from: sourcePath, to: destinationPath, expectedETag: nil)
    }
    public func copy(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        if let item = try await listedEntry(path: sourcePath), item.isDirectory {
            guard expectedETag == nil else { throw StorageError.notSupported("Conditional collection replacement is unsupported") }
            try await copyDirectoryTree(sourcePath, destinationPath)
            return nil
        }
        guard sourcePath != destinationPath, let source = try await remoteFileProbe(path: sourcePath), let revision = source.etag else {
            throw StorageError.invalidOperation
        }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("remote-fs-copy-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard try await downloadFile(path: sourcePath, to: temp, expectedETag: revision, maximumBytes: source.size, progress: {_ in}) == revision else {
            throw StorageError.indeterminateMutation("Remote copy snapshot not verified")
        }
        return try await uploadFile(localURL: temp, to: destinationPath, mode: expectedETag.map { .replace(expectedETag: $0) } ?? .createIfAbsent, progress: {_ in})
    }
}
