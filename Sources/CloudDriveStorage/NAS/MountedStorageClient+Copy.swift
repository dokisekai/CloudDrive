import Foundation
import CloudDriveContracts

extension MountedStorageClient {
    public func copy(from sourcePath: String, to destinationPath: String) async throws {
        _ = try await copy(from: sourcePath, to: destinationPath, expectedETag: nil)
    }
    public func copy(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        let from = try resolveMountURL(for: sourcePath)
        if let info = try NASFileTransaction.statItem(from), NASFileTransaction.isDirectory(info) {
            guard expectedETag == nil else { throw StorageError.notSupported("Conditional directory replacement unsupported") }
            try copyMountedTree(from, resolveMountURL(for: destinationPath), root: resolveMountURL(for: "/"))
            return nil
        }
        guard sourcePath != destinationPath, let source = try await remoteFileProbe(path: sourcePath), let revision = source.etag else {
            throw StorageError.invalidOperation
        }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("mounted-copy-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        guard try await downloadFile(path: sourcePath, to: temp, expectedETag: revision, maximumBytes: source.size, progress: {_ in}) == revision else {
            throw StorageError.indeterminateMutation("Mounted copy snapshot not verified")
        }
        return try await uploadFile(localURL: temp, to: destinationPath, mode: expectedETag.map { .replace(expectedETag: $0) } ?? .createIfAbsent, progress: {_ in})
    }
}
