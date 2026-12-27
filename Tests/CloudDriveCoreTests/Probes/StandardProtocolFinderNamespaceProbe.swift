import Foundation
import CloudDriveContracts
import CloudDriveCore

/// Drives the journal-first entry points used by the Finder extension against an
/// actual server. `createDirectory` publishes synchronously and would bypass the
/// durable mkdir worker. Every stage is confirmed by an independent client, and a
/// failed stage does not hide the outcome of the unrelated ones.
func runStandardFinderNamespaceProbe(name: String, writerClient: any StorageClient,
                                     readerClient: any StorageClient, localRoot: URL) async -> Int {
    enum ProbeError: Error { case invariant(String) }
    let writer = VirtualFileSystem(), reader = VirtualFileSystem()
    writer.configureStorage(client: writerClient)
    reader.configureStorage(client: readerClient)
    let vaultName = "finder-namespace-" + UUID().uuidString
    let path = "/" + vaultName
    let password = "Fixture-Only-Finder-Namespace-2026!"
    let scratch = localRoot.appendingPathComponent(vaultName, isDirectory: true)
    defer { writer.lock(); reader.lock(); try? FileManager.default.removeItem(at: scratch) }
    var failures = 0
    // Diagnostic only: skips the durable retry delay to reveal what a later
    // attempt would do. A qualifying run leaves it unset.
    let forcesRetry = ProcessInfo.processInfo.environment["CD_TEST_FORCE_RETRY"] == "1"

    func stage(_ label: String, _ action: () async throws -> Void) async {
        let started = Date()
        do {
            try await action()
            print("FINDER NAMESPACE PASS \(name) \(label) seconds=\(String(format: "%.1f", Date().timeIntervalSince(started)))")
        } catch {
            failures += 1
            print("FINDER NAMESPACE FAIL \(name) \(label): \(error)")
            for item in writer.syncManager.getQueuedOperations() {
                print("FINDER NAMESPACE DIAGNOSTIC \(label): \(item.operation) error=\(item.lastError ?? "none")")
            }
        }
    }
    func acceptDirectory(_ filename: String, parentId: String) throws -> VirtualFileItem {
        guard let item = try writer.tryAcceptDirectoryTimelineCreate(name: filename, parentId: parentId, protectPendingMoves: true) else {
            throw ProbeError.invariant("durable mkdir admission disabled")
        }
        return item
    }
    func acceptFile(_ filename: String, parentId: String, payload: Data) throws -> FileMetadata {
        let input = scratch.appendingPathComponent(UUID().uuidString)
        try payload.write(to: input, options: .atomic)
        let target = try writer.resolveFileDestination(name: filename, parentId: parentId, rootStoragePath: path)
        let metadata = try writer.withNamespaceCreateAcceptance(parentId: parentId, name: filename, isDirectory: false, protectPendingMoves: true) {
            try writer.syncManager.withJournalCommit {
                let owner = try writer.database.selectFileCreateKey(canonicalId: target.fileId, parentId: parentId, name: filename, remotePath: target.remotePath)
                return try writer.syncManager.acceptCreatedFile(payloadURL: input, objectId: owner, parentId: parentId, name: filename,
                    remotePath: target.remotePath, size: Int64(payload.count), acceptedModifiedAt: Date(), isExcluded: false).metadata
            }
        }
        writer.syncManager.processSyncQueue()
        return metadata
    }
    func current(_ stableID: String) throws -> VirtualFileItem {
        guard let item = try writer.getItem(id: writer.resolveItemIdentifier(stableID)) else { throw ProbeError.invariant("local item missing") }
        return item
    }
    /// The server listing as seen by a vault that shares no local state.
    func awaitRemote(_ label: String, parentId: String, _ matches: ([VirtualFileItem]) -> Bool) async throws -> [VirtualFileItem] {
        let deadline = ContinuousClock.now.advanced(by: .seconds(45))
        while true {
            let listing = (try? await reader.listDirectoryFromWebDAVAsync(directoryId: parentId)) ?? []
            if matches(listing) { return listing }
            guard ContinuousClock.now < deadline else {
                throw ProbeError.invariant("server never showed \(label); visible=\(listing.map(\.name))")
            }
            if forcesRetry { writer.syncManager.retryNow() } else { writer.processSyncQueue() }
            try await Task.sleep(for: .milliseconds(forcesRetry ? 2000 : 300))
        }
    }
    func requireRemoteFile(_ filename: String, parentId: String, payload: Data) async throws {
        let listing = try await awaitRemote(filename, parentId: parentId) { $0.contains { $0.name == filename } }
        guard let item = listing.first(where: { $0.name == filename }) else { throw ProbeError.invariant("listing changed") }
        let received = scratch.appendingPathComponent(UUID().uuidString)
        try await reader.downloadFile(fileId: item.id, to: received)
        guard try Data(contentsOf: received) == payload else { throw ProbeError.invariant("remote bytes differ for \(filename)") }
    }
    /// The server shows a rename before its journal finishes locally. Finder keeps
    /// refusing work on the item until then, so wait for that state to clear.
    func settle(_ stableID: String) async throws -> VirtualFileItem {
        let deadline = ContinuousClock.now.advanced(by: .seconds(45))
        while try current(stableID).syncStatus == .pendingMove {
            guard ContinuousClock.now < deadline else { throw ProbeError.invariant("rename never settled locally") }
            if forcesRetry { writer.syncManager.retryNow() } else { writer.processSyncQueue() }
            try await Task.sleep(for: .milliseconds(forcesRetry ? 2000 : 300))
        }
        return try await writer.awaitSettledSystemTrashSource(current(stableID), stableID: stableID, timeout: .seconds(45)) { _ in }
    }
    func trash(_ stableID: String) async throws {
        let settled = try await settle(stableID)
        do {
            _ = try await writer.prepareSystemTrash(settled, stableID: stableID)
            _ = try await writer.movePreparedSystemTrash(stableID: stableID)
        } catch {
            let latest = try? current(stableID)
            print("FINDER NAMESPACE DIAGNOSTIC trash revision before=\(settled.etag ?? "nil") after=\(latest?.etag ?? "nil") id-unchanged=\(latest?.id == settled.id)")
            throw error
        }
    }
    /// Mirrors the extension's save journal: WAL generation first, then the queue.
    func acceptEdit(_ stableID: String, payload: Data) async throws {
        let item = try await settle(stableID)
        guard let vault = writer.vaultId, let remotePath = item.remotePath else { throw ProbeError.invariant("edit target unavailable") }
        let input = scratch.appendingPathComponent(UUID().uuidString)
        try payload.write(to: input, options: .atomic)
        let sync = writer.syncManager, savedAt = Date(), size = Int64(payload.count)
        try sync.withJournalCommit {
            let revision = try sync.getMetadataPersistent(fileId: item.id)?.etag
            print("FINDER NAMESPACE DIAGNOSTIC edit base revision=\(revision ?? "nil")")
            let operation = SyncOperation.encryptedUpload(fileId: item.id, fileName: item.name, parentId: item.parentId,
                                                          localPath: input.path, vaultId: vault)
            let owner = try sync.uploadSourceStableIdentifier(for: operation)
            _ = try sync.commitGeneration(payloadURL: input, objectId: item.id, parentId: item.parentId, name: item.name,
                isDirectory: false, remotePath: remotePath, operationType: "modifyContent", expectedBaseETag: revision,
                currentETag: revision, size: size, sourceStableId: owner, localModifiedAt: savedAt)
            let metadata = FileMetadata(fileId: item.id, name: item.name, parentId: item.parentId, isDirectory: false,
                syncStatus: .pendingUpload, localPath: input.path, remotePath: remotePath, size: size,
                localModifiedAt: savedAt, etag: revision, downloadProgress: 1)
            try sync.acceptSavePersistent(metadata: metadata, operation: operation, expectedETag: revision, sourceStableId: owner) {}
        }
        sync.processSyncQueue()
    }

    do {
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        _ = try await writer.initializeVault(name: vaultName, password: password, storagePath: path, vaultId: UUID().uuidString)
        try await reader.unlockVault(password: password, storagePath: path, vaultId: UUID().uuidString)
        let first = Data("stored right after mkdir".utf8), second = Data("stored after rename".utf8)
        let longName = "长名-" + String(repeating: "长", count: 80)

        let folder = try acceptDirectory("未命名文件夹", parentId: "ROOT")
        let folderID = try writer.stableItemIdentifier(for: folder.id)
        await stage("store into a folder that is still being created") {
            _ = try acceptFile("first.txt", parentId: folder.id, payload: first)
            _ = try await awaitRemote("new folder", parentId: "ROOT") { $0.contains { $0.name == "未命名文件夹" && $0.id == folder.id } }
            try await requireRemoteFile("first.txt", parentId: folder.id, payload: first)
        }
        await stage("rename the folder and store again") {
            _ = try await writer.moveItemValidatingDirectory(itemId: folder.id, newParentId: "ROOT", newName: "资料") { _ in }
            _ = try await awaitRemote("renamed folder", parentId: "ROOT") { items in
                items.contains { $0.name == "资料" && $0.id == folder.id } && !items.contains { $0.name == "未命名文件夹" }
            }
            // A folder rejects new children only while its own rename is pending.
            _ = try await settle(folderID)
            _ = try acceptFile("second.txt", parentId: folder.id, payload: second)
            try await requireRemoteFile("first.txt", parentId: folder.id, payload: first)
            try await requireRemoteFile("second.txt", parentId: folder.id, payload: second)
        }
        await stage("create and immediately rename a folder, as Finder does") {
            let quick = try acceptDirectory("快速", parentId: folder.id)
            _ = try await writer.moveItemValidatingDirectory(itemId: quick.id, newParentId: folder.id, newName: longName) { _ in }
            _ = try await awaitRemote("quick folder", parentId: folder.id) { items in
                items.contains { $0.name == longName && $0.id == quick.id } && !items.contains { $0.name == "快速" }
            }
            _ = try await settle(writer.stableItemIdentifier(for: quick.id))
            _ = try acceptFile("quick.txt", parentId: quick.id, payload: first)
            try await requireRemoteFile("quick.txt", parentId: quick.id, payload: first)
        }
        await stage("move and rename a file out of the folder") {
            let source = try writer.listDirectory(directoryId: folder.id).first { $0.name == "second.txt" }
            guard let source else { throw ProbeError.invariant("second.txt missing locally") }
            let stable = try writer.stableItemIdentifier(for: source.id)
            let settled = try await settle(stable)
            _ = try await writer.moveItemValidatingDirectory(itemId: settled.id, newParentId: "ROOT", newName: "moved.txt") { _ in }
            try await requireRemoteFile("moved.txt", parentId: "ROOT", payload: second)
            _ = try await awaitRemote("source removal", parentId: folder.id) { items in !items.contains { $0.name == "second.txt" } }
        }
        await stage("edit a file immediately after upload") {
            let source = try acceptFile("edited.txt", parentId: "ROOT", payload: first)
            let stable = try writer.stableItemIdentifier(for: source.fileId)
            try await acceptEdit(stable, payload: second)
            _ = try await settle(stable)
            try await requireRemoteFile("edited.txt", parentId: "ROOT", payload: second)
        }
        await stage("trash a settled file") {
            let source = try acceptFile("settled.txt", parentId: "ROOT", payload: first)
            let stable = try writer.stableItemIdentifier(for: source.fileId)
            _ = try await settle(stable)
            // Let the server's revision become strong before Finder deletes it.
            try await Task.sleep(for: .seconds(3))
            _ = try await writer.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
            try await trash(stable)
            _ = try await awaitRemote("trashed file removal", parentId: "ROOT") { items in !items.contains { $0.name == "settled.txt" } }
        }
        await stage("trash a file immediately after upload") {
            let source = try acceptFile("fresh.txt", parentId: "ROOT", payload: first)
            try await trash(writer.stableItemIdentifier(for: source.fileId))
            _ = try await awaitRemote("fresh file removal", parentId: "ROOT") { items in !items.contains { $0.name == "fresh.txt" } }
        }
        await stage("trash the folder with its contents") {
            try await trash(folderID)
            _ = try await awaitRemote("folder removal", parentId: "ROOT") { items in !items.contains { $0.id == folder.id } }
        }
    } catch {
        failures += 1
        print("FINDER NAMESPACE FAIL \(name) setup: \(error)")
    }
    return failures
}
