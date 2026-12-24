import Foundation
import CloudDriveContracts

extension RemoteFilesystemStorageClient {
    private func managedMovePlanDirectory(_ path: String) throws -> String {
        let components=path.split(separator:"/").map(String.init)
        guard components.contains(NASFileTransaction.transactionsName),
              let name=components.last, name.hasPrefix("managed-file-move-"),
              name.dropFirst("managed-file-move-".count).count == 64,
              name.dropFirst("managed-file-move-".count).allSatisfy({ $0.isHexDigit }) else { throw StorageError.invalidOperation }
        // Public logical paths intentionally reject the reserved transaction
        // namespace. Resolve only this narrowly scoped internal marker into
        // the already qualified backend's external sibling transaction root.
        return child(try transactionRoot(), "managed-file-move-" + ContentRevision.digest(path))
    }
    public var externalCleanupStageUnused: Bool { true }
    public func isExternalCleanupStageClear(path: String, knownUnusedByAcceptedDriver: Bool) async throws -> Bool {
        let components=path.split(separator:"/").map(String.init)
        guard knownUnusedByAcceptedDriver, path.hasPrefix("/"), components.count >= 3,
              !components.contains(where: { $0 == "." || $0 == ".." }),
              components[components.count-3] == NASFileTransaction.transactionsName,
              components[components.count-2].count == 64,
              components[components.count-2].allSatisfy({ $0.isHexDigit }),
              let name=components.last,
              let prefix=["short-delete-","file-move-empty-","directory-delete-"].first(where: { name.hasPrefix($0) }),
              name.dropFirst(prefix.count).count == 64,
              name.dropFirst(prefix.count).allSatisfy({ $0.isHexDigit }) else {
            throw StorageError.indeterminateMutation("External cleanup stage has no accepted native-rmdir proof")
        }
        // This backend's removeEmptyDirectory uses native rmdir. It never
        // creates a quarantine path for the virtual stage argument.
        return true
    }
    public func createManagedMoveWrapperIfAbsent(path:String) async throws {
        guard managedWrites else { throw StorageError.permissionDenied }
        let absolute=try remoteAbsolute(path)
        try await withMutation {
            guard let parentEntry=try await listedEntry(path: parent(path)), parentEntry.isDirectory,
                  try await listedEntry(path:path) == nil else { throw StorageError.serverError(statusCode:412,message:"Managed move wrapper target exists or parent missing") }
            try await rawMkdir(absolute)
            guard let result=try await listedEntry(path:path), result.isDirectory,
                  try await rawList(absolute,logicalPath:path).isEmpty else {
                throw StorageError.indeterminateMutation("Managed move wrapper creation unverified")
            }
        }
    }
    private func readManagedPlan(_ directory:String, contents:Data) async throws -> String? {
        let parentEntries=try await rawList(parent(directory),logicalPath:"/")
        let name=(directory as NSString).lastPathComponent
        guard let node=parentEntries.first(where:{$0.displayName==name}) else { return nil }
        guard node.isDirectory else { throw StorageError.indeterminateMutation("Managed move plan namespace occupied") }
        let entries=try await rawList(directory,logicalPath:"/")
        guard entries.count==1, entries[0].displayName=="owner", !entries[0].isDirectory,
              entries[0].contentLength==Int64(contents.count) else {
            throw StorageError.indeterminateMutation("Managed move plan incomplete or belongs elsewhere")
        }
        let temp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:temp) }
        try await rawRead(child(directory,"owner"),temp,Int64(contents.count))
        guard try Data(contentsOf:temp)==contents else { throw StorageError.serverError(statusCode:423,message:"Another managed move owns source plan") }
        return try NASFileTransaction.revision(temp)
    }
    public func reserveManagedFileMovePlan(path:String,contents:Data) async throws -> String {
        guard managedWrites, !contents.isEmpty, contents.count<=65536 else { throw StorageError.invalidOperation }
        let directory=try managedMovePlanDirectory(path)
        return try await withMutation {
            if let existing=try await readManagedPlan(directory,contents:contents) { return existing }
            try await rawMkdir(directory)
            let temp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at:temp) }
            try contents.write(to:temp)
            try await rawWrite(child(directory,"owner"),temp)
            guard let tag=try await readManagedPlan(directory,contents:contents) else {
                throw StorageError.indeterminateMutation("Managed move external plan not verified")
            }
            return tag
        }
    }
    public func verifyManagedFileMovePlan(path:String,contents:Data,expectedETag:String) async throws -> Bool {
        guard managedWrites, !contents.isEmpty, contents.count<=65536 else { throw StorageError.invalidOperation }
        let directory=try managedMovePlanDirectory(path)
        return try await withMutation { ContentRevision.sameStrongETag(try await readManagedPlan(directory,contents:contents),expectedETag) }
    }
    public func releaseManagedFileMovePlan(path:String,contents:Data,expectedETag:String) async throws {
        let directory=try managedMovePlanDirectory(path)
        try await withMutation {
            guard let tag=try await readManagedPlan(directory,contents:contents) else { return }
            guard ContentRevision.sameStrongETag(tag,expectedETag) else {
                throw StorageError.indeterminateMutation("Managed move exact plan receipt changed")
            }
            try await rawUnlink(child(directory,"owner"))
            try await rawRmdir(directory)
        }
    }
}
