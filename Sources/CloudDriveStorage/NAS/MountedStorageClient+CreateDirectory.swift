import Foundation
import CloudDriveContracts

extension MountedStorageClient {
    public func createDirectory(path: String) async throws {
        let root = try resolveMountURL(for: "/"), dir = try resolveMountURL(for: path)
        try withMountedMutation(dataRoot: root) { _ in
            try requireNoMountedLegacyAncestors(dir, dataRoot: root)
            if let s = try NASFileTransaction.statItem(dir) {
                guard NASFileTransaction.isDirectory(s) else { throw StorageError.serverError(statusCode: 412, message: "Mounted storage directory conflicts with object") }
                return
            }
            try fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
    }
}
