import Foundation
import CloudDriveContracts

extension RemoteFilesystemStorageClient {
    /// NAS/FTP adapters all use the same validated external mutation lease.
    /// Acquiring it proves there is no cooperating in-flight pointer MOVE.
    /// Read the exact, strongly pinned source under that lease; never replay
    /// or delete any data on recovery.
    public func verifyAbandonedDirectoryPointer(path: String, directoryID: Data) async throws -> Bool {
        guard !directoryID.isEmpty, directoryID.count <= 36,
              (path as NSString).lastPathComponent == "dir.c9r" else { return false }
        return try await withMutation {
            guard let item = try await currentResource(path: path), !item.isDirectory,
                  item.contentLength > 0, item.contentLength <= 64,
                  let revision = ContentRevision.canonicalStrongETag(item.etag) else { return false }
            let tmp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: tmp) }
            let read = try await downloadFile(path: path, to: tmp, expectedETag: revision,
                                             maximumBytes: 64) { _ in }
            let raw = try Data(contentsOf: tmp)
            let normalized = String(data: raw, encoding: .utf8)?.trimmingCharacters(in: .newlines).data(using: .utf8) ?? raw
            guard normalized == directoryID, ContentRevision.sameStrongETag(read, revision),
                  let final = try await currentResource(path: path), !final.isDirectory,
                  ContentRevision.sameStrongETag(final.etag, revision) else { return false }
            return true
        }
    }


    func createParentsUnlocked(_ path: String) async throws {
        var current = "/"
        for part in path.split(separator: "/").map(String.init) {
            let next = child(current, part)
            try await requireNoLegacyArtifacts(remoteAbsolute(current))
            if let existing = try await listNamesOnly(path: current).first(where: {$0.displayName == part}) {
                guard existing.isDirectory else { throw StorageError.serverError(statusCode: 412, message: "Remote filesystem directory conflicts with object") }
            } else { try await rawMkdir(remoteAbsolute(next)) }
            current = next
        }
        try await requireNoLegacyArtifacts(remoteAbsolute(current))
    }
    public func removeEmptyDirectory(path: String, stagingPath: String) async throws {
        let absolute = try remoteAbsolute(path)
        try await withMutation {
            guard let entry = try await listedEntry(path: path) else { return }
            guard entry.isDirectory, try await rawList(absolute, logicalPath: path).isEmpty else {
                throw StorageError.serverError(statusCode: 409, message: "Directory wrapper is not empty")
            }
            // The native rmdir itself refuses a directory that gains content.
            try await rawRmdir(absolute)
        }
    }

    public func createDirectory(path: String) async throws {
        _ = try remoteAbsolute(path)
        try await withMutation { try await createParentsUnlocked(path) }
    }

    public func delete(path: String) async throws { try await delete(path: path, expectedETag: nil) }
    public func delete(path: String, expectedETag: String?) async throws {
        guard !path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty else { throw StorageError.invalidOperation }
        let absolute = try remoteAbsolute(path)
        try await withMutation {
            try await requireNoLegacyArtifacts(parent(absolute))
            guard let item = try await currentResource(path: path) else { return }
            if item.isDirectory {
                guard expectedETag == nil else { throw StorageError.invalidOperation }
                try await deleteDirectoryTree(absolute)
            } else {
                guard let expected = try StorageContentVerification.mutationETag(expectedETag, required: true), item.etag == expected else { throw StorageError.serverError(statusCode: 412, message: "Remote filesystem delete revision changed") }
                try await rawUnlink(absolute)
            }
        }
    }

    public func move(from sourcePath: String, to destinationPath: String) async throws {
        _ = try await moveWithRevision(from: sourcePath, to: destinationPath, expectedETag: nil)
    }
    public func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {
        _ = try await moveWithRevision(from: sourcePath, to: destinationPath, expectedETag: expectedETag)
    }
    public func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        guard sourcePath != destinationPath, !sourcePath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty,
              !destinationPath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty else { throw StorageError.invalidOperation }
        let src = try remoteAbsolute(sourcePath), dst = try remoteAbsolute(destinationPath)
        return try await withMutation {
            try await requireNoLegacyArtifacts(parent(src))
            guard let item = try await currentResource(path: sourcePath) else { throw StorageError.notFound }
            if !item.isDirectory {
                guard let expected = try StorageContentVerification.mutationETag(expectedETag, required: true), item.etag == expected else { throw StorageError.serverError(statusCode: 412, message: "Remote filesystem source revision changed") }
            } else {
                guard expectedETag == nil else { throw StorageError.invalidOperation }
                _ = try await snapshotTree(src)
            }
            try await createParentsUnlocked(parent(destinationPath))
            guard try await !exists(path: destinationPath) else { throw StorageError.serverError(statusCode: 412, message: "Remote filesystem target exists") }
            do { try await rawRename(src, dst) }
            catch { throw StorageError.indeterminateMutation("Remote filesystem rename outcome unverified; reconcile before retry") }
            if item.isDirectory {
                guard try await !exists(path: sourcePath), let moved = try await listedEntry(path: destinationPath), moved.isDirectory else {
                    throw StorageError.indeterminateMutation("Directory rename result unverified")
                }
                return nil
            }
            guard let revision = try await remoteFileProbe(path: destinationPath)?.etag, revision == item.etag, try await !exists(path: sourcePath) else { throw StorageError.indeterminateMutation("Remote filesystem moved revision unverified") }
            return revision
        }
    }
}
