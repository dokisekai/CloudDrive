import Foundation
import CloudDriveContracts
import CloudDriveCore

/// Plaintext VFS acceptance: all mutations target a unique loopback fixture.
func runStandardProtocolDirectMappingProbe(name: String, writerClient: any StorageClient,
                                          readerClient: any StorageClient, localRoot: URL) async -> Int {
    let root = "/direct-fixture-" + UUID().uuidString
    let writer = VirtualFileSystem(), reader = VirtualFileSystem()
    writer.configureStorage(client: writerClient)
    reader.configureStorage(client: readerClient)
    defer { writer.lock(); reader.lock() }
    var failures = 0
    func check(_ title: String, _ body: () async throws -> Void) async -> Bool {
        do { try await body(); print("DIRECT PASS \(name) \(title)"); return true }
        catch { failures += 1; print("DIRECT FAIL \(name) \(title): \(error)"); return false }
    }
    func require(_ ok: Bool, _ reason: String) throws {
        if !ok { throw VFSError.fileOperationFailed(reason) }
    }
    func expectRejected(_ body: () async throws -> Void) async throws {
        do { try await body() } catch { return }
        throw VFSError.fileOperationFailed("Unsafe operation was accepted")
    }
    let payload = Data((0..<70_003).map { UInt8($0 % 251) })
    let edited = Data((0..<33_013).map { UInt8(($0 * 2) % 251) })
    let plain = localRoot.appendingPathComponent("plain-" + UUID().uuidString)
    let update = localRoot.appendingPathComponent("edited-" + UUID().uuidString)
    do { try payload.write(to: plain); try edited.write(to: update) } catch { return 1 }
    func verify(_ path: String, _ expected: Data) async throws {
        let until = Date().addingTimeInterval(12)
        while Date() < until {
            if let remote = try await readerClient.currentResource(path: path), !remote.isDirectory {
                let out = localRoot.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: out) }
                try await readerClient.downloadFile(path: path, to: out) { _ in }
                if try Data(contentsOf: out) == expected { return }
            }
            writer.processSyncQueue()
            reader.processSyncQueue()
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        throw VFSError.fileOperationFailed("Remote plaintext did not equal accepted payload")
    }
    var folder: VirtualFileItem?, child: VirtualFileItem?, file: VirtualFileItem?
    guard await check("initialize ordinary remote folder, no encryption artifacts", {
        try await writerClient.createDirectory(path: root)
        try await writer.initializeDirectMappingVault(vaultId: UUID().uuidString, storagePath: root)
        try await reader.initializeDirectMappingVault(vaultId: UUID().uuidString, storagePath: root)
        try require(writer.isDirectMapping && !writer.isEncrypted && reader.isDirectMapping, "Wrong mount mode")
        let entries = try await readerClient.listDirectoryMetadata(path: root)
        try require(entries.isEmpty, "Mount must not create Cryptomator files")
    }) else { return failures }
    guard await check("create nested directories, upload original plaintext names and bytes", {
        folder = try await writer.createDirectory(name: "一级目录", parentId: "ROOT")
        guard let folder else { throw VFSError.itemNotFound }
        child = try await writer.createDirectory(name: "二级目录", parentId: folder.id)
        guard let child else { throw VFSError.itemNotFound }
        file = try await writer.uploadFile(localURL: plain, name: "原始文件.bin", parentId: "ROOT")
        _ = try await writer.uploadFile(localURL: plain, name: "子文件.bin", parentId: child.id)
        try await verify(root + "/原始文件.bin", payload)
        try await verify(root + "/一级目录/二级目录/子文件.bin", payload)
    }) else { return failures }
    guard await check("independent VFS lists and cold reads the same bytes", {
        let items = try await reader.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
        guard let remote = items.first(where: { $0.name == "原始文件.bin" && !$0.isDirectory }) else { throw VFSError.itemNotFound }
        let out = localRoot.appendingPathComponent(UUID().uuidString)
        try await reader.downloadFile(fileId: remote.id, to: out)
        try require(try Data(contentsOf: out) == payload, "Cold content mismatch")
    }) else { return failures }
    guard await check("modify existing file and independently verify new bytes", {
        guard let file else { throw VFSError.itemNotFound }
        _ = try await writer.modifyFile(fileId: file.id, newContent: update)
        try await verify(root + "/原始文件.bin", edited)
    }) else { return failures }
    guard await check("rename and move file, retain exact bytes", {
        guard let file, let folder else { throw VFSError.itemNotFound }
        let moved = try await writer.moveItem(itemId: file.id, newParentId: folder.id, newName: "移动.bin")
        try await verify(root + "/一级目录/移动.bin", edited)
        try require(!(try await readerClient.exists(path: root + "/原始文件.bin")), "Old source remains")
        _ = moved
    }) else { return failures }
    guard await check("copy file and folder as independent plaintext objects", {
        guard let folder else { throw VFSError.itemNotFound }
        let children = try await writer.listDirectoryFromWebDAVAsync(directoryId: folder.id)
        guard let moved = children.first(where: { $0.name == "移动.bin" }) else { throw VFSError.itemNotFound }
        let copied = try await writer.copyItem(itemId: moved.id, newParentId: "ROOT", newName: "副本.bin")
        try await verify(root + "/副本.bin", edited)
        try require(copied.id != moved.id, "Copy reused source identity")
        _ = try await writer.copyItem(itemId: folder.id, newParentId: "ROOT", newName: "目录副本")
        try await verify(root + "/目录副本/二级目录/子文件.bin", payload)
    }) else { return failures }
    guard await check("move nested directory without altering contents", {
        guard let folder else { throw VFSError.itemNotFound }
        var rejectedValidation = false
        try await expectRejected {
            _ = try await writer.moveItemValidatingDirectory(itemId: folder.id, newParentId: "ROOT", newName: "不应移动") { current in
                try require(current.id == folder.id && current.name == folder.name, "Validation saw wrong source")
                rejectedValidation = true
                throw VFSError.fileOperationFailed("Fixture rejects stale namespace")
            }
        }
        try require(rejectedValidation, "Direct VFS skipped shared validation")
        try require(!(try await readerClient.exists(path: root + "/不应移动")), "Rejected validation touched destination")
        try await verify(root + "/一级目录/二级目录/子文件.bin", payload)
        var acceptedValidation = false
        _ = try await writer.moveItemValidatingDirectory(itemId: folder.id, newParentId: "ROOT", newName: "迁移目录") { current in
            try require(current.id == folder.id && current.name == folder.name, "Validation saw wrong source")
            acceptedValidation = true
        }
        try require(acceptedValidation, "Direct VFS skipped positive shared validation")
        try await verify(root + "/迁移目录/二级目录/子文件.bin", payload)
        try await verify(root + "/迁移目录/移动.bin", edited)
        try require(!(try await readerClient.exists(path: root + "/一级目录")), "Old folder remains")
    }) else { return failures }
    guard await check("scope guards reject root delete, traversal, and out-of-mount writes", {
        try await expectRejected { try await writer.delete(itemId: "ROOT") }
        try await expectRejected { _ = try await writer.createDirectory(name: "../escape", parentId: "ROOT") }
        try await expectRejected { _ = try await writer.uploadFile(localURL: plain, name: "outside.bin", parentId: "/outside-" + UUID().uuidString) }
        try await verify(root + "/副本.bin", edited)
    }) else { return failures }
    guard await check("durable plain upload queue replays and rejects an out-of-root operation", {
        let target = root + "/queued.bin"
        try await expectRejected {
            try writer.syncManager.enqueuePersistent(.upload(fileId: "/other-fixture/escape", localPath: plain.path, remotePath: "/other-fixture/escape"), startProcessing: false)
        }
        let meta = FileMetadata(fileId: target, name: "queued.bin", parentId: "ROOT", isDirectory: false,
                                syncStatus: .pendingUpload, localPath: plain.path, remotePath: target, size: Int64(payload.count))
        try writer.database.insertFile(id: target, name: "queued.bin", parentId: "ROOT", size: Int64(payload.count), encryptedName: "queued.bin", remotePath: target)
        try writer.syncManager.updateMetadataPersistent(meta)
        try writer.syncManager.enqueuePersistent(.upload(fileId: target, localPath: plain.path, remotePath: target), startProcessing: false)
        try require(writer.syncManager.hasPendingOperation(fileId: target), "Upload was not persisted")
        writer.processSyncQueue()
        try await verify(target, payload)
        let end = Date().addingTimeInterval(15)
        while writer.syncManager.hasPendingOperation(fileId: target) {
            guard Date() < end else { throw VFSError.fileOperationFailed("Plain upload queue still pending") }
            writer.processSyncQueue()
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }) else { return failures }
    guard await check("stale move cannot overwrite a later external file version", {
        let target = root + "/conflict.bin"
        let original = try await writer.uploadFile(localURL: plain, name: "conflict.bin", parentId: "ROOT")
        guard let version = try await readerClient.currentResource(path: target)?.etag else { throw VFSError.fileOperationFailed("No source revision") }
        _ = try await readerClient.uploadFile(localURL: update, to: target, mode: .replace(expectedETag: version)) { _ in }
        try await expectRejected { _ = try await writer.moveItem(itemId: original.id, newParentId: "ROOT", newName: "conflict-moved.bin") }
        try await verify(target, edited)
        try require(!(try await readerClient.exists(path: root + "/conflict-moved.bin")), "Stale move created target")
        // Explicitly hydrate the new verified remote revision before a later
        // delete; a metadata-only refresh on NAS may not prove a strong tag.
        _ = try await writer.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
        guard let latest = try await readerClient.currentResource(path: target)?.etag else { throw VFSError.itemNotFound }
        let verified = localRoot.appendingPathComponent(UUID().uuidString)
        let delivered = try await writer.downloadFile(fileId: original.id, to: verified, expectedETag: latest, progress: nil)
        let clear = try Data(contentsOf: verified)
        try require(delivered == latest && clear == edited, "Fresh revision content mismatch")
    }) else { return failures }
    guard await check("protect nested encrypted control directory from direct recursive deletion", {
        let parent = try await writer.createDirectory(name: "protected-parent", parentId: "ROOT")
        let nested = root + "/protected-parent/unknown-vault"
        try await readerClient.createDirectory(path: nested)
        _ = try await readerClient.uploadFile(localURL: plain, to: nested + "/vault.cryptomator", mode: .createIfAbsent) { _ in }
        try await expectRejected { try await writer.delete(itemId: parent.id) }
        try await verify(nested + "/vault.cryptomator", payload)
        // Synthetic fixture teardown only, after proving the app refused.
        let marker = nested + "/vault.cryptomator"
        guard let revision = try await readerClient.currentResource(path: marker)?.etag else { throw VFSError.itemNotFound }
        try await readerClient.delete(path: marker, expectedETag: revision)
        try await readerClient.delete(path: nested)
    }) else { return failures }
    _ = await check("delete independent copies and nested source, verify physical absence", {
        let listed = try await writer.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
        let first = listed.first(where: { $0.name == "副本.bin" })
        guard let first else { throw VFSError.itemNotFound }
        try await writer.delete(itemId: first.id)
        let deadline = Date().addingTimeInterval(15)
        while try await readerClient.exists(path: root + "/副本.bin") {
            guard Date() < deadline else { throw VFSError.fileOperationFailed("Delete did not settle") }
            writer.processSyncQueue()
            try await Task.sleep(nanoseconds: 250_000_000)
        }
        try await verify(root + "/迁移目录/移动.bin", edited)
        for item in try await writer.listDirectoryFromWebDAVAsync(directoryId: "ROOT") {
            try await writer.delete(itemId: item.id)
        }
        let end = Date().addingTimeInterval(18)
        while !(try await readerClient.listDirectoryMetadata(path: root)).isEmpty {
            guard Date() < end else { throw VFSError.fileOperationFailed("Recursive delete did not settle") }
            writer.processSyncQueue()
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    })
    return failures
}
