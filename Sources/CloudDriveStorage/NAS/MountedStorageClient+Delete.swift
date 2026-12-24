import Foundation
import CloudDriveContracts
import Darwin

extension MountedStorageClient {
    public func delete(path: String) async throws { try await delete(path: path, expectedETag: nil) }
    public func delete(path: String, expectedETag: String?) async throws {
        let root = try resolveMountURL(for: "/"), url = try resolveMountURL(for: path)
        guard url.path != root.path else { throw StorageError.invalidOperation }
        try withMountedMutation(dataRoot: root) { transaction in
            try requireNoMountedLegacyAncestors(url.deletingLastPathComponent(), dataRoot: root)
            guard let info = try NASFileTransaction.statItem(url) else { return }
            if NASFileTransaction.isDirectory(info) {
                guard expectedETag == nil else { throw StorageError.invalidOperation }
                try removeMountedTree(url, transaction: transaction)
            } else {
                try NASFileTransaction.validateRevision(url, expected: expectedETag)
                let result = url.withUnsafeFileSystemRepresentation { p in p.map { Darwin.unlink($0) } ?? -1 }
                guard result == 0 else { throw StorageError.indeterminateMutation("Mounted storage file deletion not confirmed") }
            }
        }
    }
}
