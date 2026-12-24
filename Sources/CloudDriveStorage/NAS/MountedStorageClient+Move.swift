import Foundation
import CloudDriveContracts

extension MountedStorageClient {
    public func move(from sourcePath: String, to destinationPath: String) async throws {
        _ = try await moveWithRevision(from: sourcePath, to: destinationPath, expectedETag: nil)
    }
    public func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {
        _ = try await moveWithRevision(from: sourcePath, to: destinationPath, expectedETag: expectedETag)
    }
    public func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        let root = try resolveMountURL(for: "/")
        let source = try resolveMountURL(for: sourcePath), destination = try resolveMountURL(for: destinationPath)
        guard source.path != root.path, destination.path != root.path, source != destination else { throw StorageError.invalidOperation }
        return try withMountedMutation(dataRoot: root) { _ in
            try requireNoMountedLegacyAncestors(source.deletingLastPathComponent(), dataRoot: root)
            try requireNoMountedLegacyAncestors(destination.deletingLastPathComponent(), dataRoot: root)
            guard let info = try NASFileTransaction.statItem(source) else { throw StorageError.notFound }
            if NASFileTransaction.regular(info) { try NASFileTransaction.validateRevision(source, expected: expectedETag) }
            else {
                guard NASFileTransaction.isDirectory(info), expectedETag == nil else { throw StorageError.invalidOperation }
                _ = try snapshotMountedTree(source)
            }
            guard try NASFileTransaction.statItem(destination) == nil else { throw StorageError.serverError(statusCode: 412, message: "Mounted storage destination exists") }
            try fileManager.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            try NASFileTransaction.publish(source, to: destination, noReplace: true, cooperatingLease: true)
            if NASFileTransaction.regular(info) {
                let tag = try makeETag(for: destination)
                guard tag == expectedETag else { throw StorageError.indeterminateMutation("Mounted storage moved revision mismatch") }
                return tag
            }
            guard try NASFileTransaction.statItem(source) == nil,
                  let moved = try NASFileTransaction.statItem(destination), NASFileTransaction.isDirectory(moved) else {
                throw StorageError.indeterminateMutation("Mounted directory rename result unverified")
            }
            return nil
        }
    }
}
