import Foundation
import CloudDriveContracts

extension RemoteFilesystemStorageClient {
    struct TreeMember {
        let relative: String
        let directory: Bool
        let size: Int64
    }
    /// Snapshot the exact directory membership before mutation, bounded and
    /// fail-closed on malformed listings. Under the server-side cooperating lease.
    func snapshotTree(_ root: String) async throws -> [TreeMember] {
        var result = [TreeMember]()
        func visit(_ absolute: String, relative: String, depth: Int) async throws {
            guard depth <= 128, result.count < 100_000 else { throw StorageError.invalidOperation }
            try Task.checkCancellation()
            for item in try await rawList(absolute, logicalPath: "/") {
                let name = item.displayName
                guard !NASFileTransaction.isReserved(name) else { throw StorageError.serverError(statusCode: 423, message: "Legacy NAS transaction artifact found in data tree; manual recovery required") }
                guard NASFileTransaction.validComponent(name),
                      result.count < 100_000 else { throw StorageError.invalidOperation }
                let member = relative.isEmpty ? name : relative + "/" + name
                let entry = TreeMember(relative: member, directory: item.isDirectory, size: item.contentLength)
                result.append(entry)
                if item.isDirectory { try await visit(child(absolute, name), relative: member, depth: depth + 1) }
            }
        }
        try await visit(root, relative: "", depth: 0)
        return result
    }

    func removeTree(_ absolute: String, members: [TreeMember]) async throws {
        for member in members.reversed() {
            try Task.checkCancellation()
            let path = child(absolute, member.relative)
            if member.directory { try await rawRmdir(path) }
            else { try await rawUnlink(path) }
        }
        try await rawRmdir(absolute)
    }

    /// Whole-directory intent. Publish removal as a rename to an owned hidden
    /// tombstone. If cleanup fails, preserve remaining data and report uncertainty.
    func deleteDirectoryTree(_ absolute: String) async throws {
        let snapshot = try await snapshotTree(absolute)
        if snapshot.isEmpty { try await rawRmdir(absolute); return }
        let tombstone = try transactionStage("delete")
        do { try await rawRename(absolute, tombstone) }
        catch { throw StorageError.indeterminateMutation("Directory removal rename outcome unverified") }
        do { try await removeTree(tombstone, members: snapshot) }
        catch { throw StorageError.indeterminateMutation("Directory removed from original name; residual owned tombstone retained for recovery") }
    }

    /// Copy complete tree into a unique staging directory before publication.
    /// No target directory is made visible while copying files.
    func copyDirectoryTree(_ sourcePath: String, _ destinationPath: String) async throws {
        let source = try remoteAbsolute(sourcePath), destination = try remoteAbsolute(destinationPath)
        guard source != destination, !destination.hasPrefix(source + "/") else { throw StorageError.invalidOperation }
        try await withMutation {
            guard try await !exists(path: destinationPath) else { throw StorageError.serverError(statusCode: 412, message: "Destination exists") }
            let snapshot = try await snapshotTree(source)
            try await createParentsUnlocked(parent(destinationPath))
            let stage = try transactionStage("copy")
            try await rawMkdir(stage)
            var completed = [TreeMember]()
            var publicationAttempted = false
            do {
                for member in snapshot {
                    try Task.checkCancellation()
                    let stagedPath = child(stage, member.relative)
                    if member.directory { try await rawMkdir(stagedPath); completed.append(member); continue }
                    let local = FileManager.default.temporaryDirectory.appendingPathComponent("remote-copy-" + UUID().uuidString)
                    let verified = FileManager.default.temporaryDirectory.appendingPathComponent("remote-copy-proof-" + UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: local); try? FileManager.default.removeItem(at: verified) }
                    try await rawRead(child(source, member.relative), local, member.size)
                    guard Int64(try NASFileTransaction.requireRegular(local).st_size) == member.size else { throw StorageError.indeterminateMutation("Source size changed during directory copy") }
                    try await rawWrite(stagedPath, local)
                    completed.append(member)
                    try await rawRead(stagedPath, verified, member.size)
                    guard try StorageContentVerification.identical(local, verified) else { throw StorageError.indeterminateMutation("Directory copy verification failed") }
                }
                guard try await !exists(path: destinationPath) else { throw StorageError.serverError(statusCode: 412, message: "Destination exists") }
                publicationAttempted = true
                try await rawRename(stage, destination)
                guard let entry = try await listedEntry(path: destinationPath), entry.isDirectory else { throw StorageError.indeterminateMutation("Directory copy not visible") }
            } catch {
                if publicationAttempted { throw StorageError.indeterminateMutation("Directory copy publication uncertain; reconcile before retry") }
                try? await removeTree(stage, members: completed)
                throw error
            }
        }
    }
}
