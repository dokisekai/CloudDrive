import Foundation
import CloudDriveContracts

extension RemoteFilesystemStorageClient {
    public func listDirectoryMetadata(path: String) async throws -> [StorageResource] {
        try await listNamesOnly(path: path)
    }
    public func listDirectoryPhysicalMetadata(path: String) async throws -> [StorageResource] {
        do { return try await rawList(remoteAbsolute(path), logicalPath: path) }
        catch let error as StorageError where isPossiblyMissing(error) {
            // FTP/FTPS 550 is ambiguous: CWD can fail for an absent directory
            // OR for permission denied. Only an independent physical parent
            // listing may turn that response into a confirmed notFound.
            guard !path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty,
                  try await !physicalEntryExists(path: path) else { throw error }
            throw StorageError.notFound
        }
    }

    private func physicalEntryExists(path: String) async throws -> Bool {
        let parentPath = parent(path)
        let name = (path as NSString).lastPathComponent
        do {
            return try await rawList(remoteAbsolute(parentPath), logicalPath: parentPath)
                .contains { $0.displayName == name }
        } catch let error as StorageError where isPossiblyMissing(error) {
            guard parentPath != "/", parentPath != path else { throw error }
            guard try await physicalEntryExists(path: parentPath) else { return false }
            throw error // the parent exists; access failure is not absence
        }
    }
    /// Resolve exactly one target with a strong full-content revision, not every sibling.
    public func currentResource(path: String) async throws -> StorageResource? {
        guard let item = try await listedEntry(path: path) else { return nil }
        if item.isDirectory { return item }
        guard let probe = try await remoteFileProbe(path: path) else { return nil }
        return StorageResource(path: item.path, displayName: item.displayName, isDirectory: false, contentLength: probe.size, lastModified: item.lastModified, etag: probe.etag)
    }

    public func listDirectory(path: String) async throws -> [StorageResource] {
        // Listing revisions are required by Cryptomator conditional member deletion;
        // Remote filesystem has no portable strong HASH so hash actual content (correctness first).
        var entries = try await listNamesOnly(path: path)
        for i in entries.indices where !entries[i].isDirectory {
            let snapshot = FileManager.default.temporaryDirectory.appendingPathComponent("remote-fs-revision-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: snapshot) }
            try await rawRead(remoteAbsolute(entries[i].path), snapshot, entries[i].contentLength)
            let tag = try NASFileTransaction.revision(snapshot)
            // StorageResource fields are immutable; make new revisioned resource.
            let e = entries[i]
            entries[i] = StorageResource(path: e.path, displayName: e.displayName, isDirectory: false, contentLength: e.contentLength, etag: tag)
        }
        return entries
    }

    /// A 550 is ambiguous (missing OR denied). Only return absence after a
    /// successful listing of an ancestor proves the requested parent missing.
    func listedEntry(path: String) async throws -> StorageResource? {
        _ = try remoteAbsolute(path)
        let parentPath = parent(path)
        let name = (path as NSString).lastPathComponent
        do {
            return try await listNamesOnly(path: parentPath).first { $0.displayName == name }
        } catch let error as StorageError where isPossiblyMissing(error) {
            guard parentPath != "/", parentPath != path else { throw error }
            guard let parentEntry = try await listedEntry(path: parentPath) else { return nil }
            guard parentEntry.isDirectory else { throw StorageError.invalidOperation }
            throw error // existing parent, potentially denied; fail closed
        }
    }

    public func exists(path: String) async throws -> Bool {
        if path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty {
            _ = try await listNamesOnly(path: "/")
            return true
        }
        return try await listedEntry(path: path) != nil
    }
}
