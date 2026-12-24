import Foundation
import CloudDriveContracts
import CloudDriveCore

/// End-to-end vault workflow, isolated to synthesized remote data and unique local
/// vault IDs. The second VFS unlocks independently rather than sharing the cache.
func runStandardProtocolVFSProbe(name: String, writerClient: any StorageClient, readerClient: any StorageClient,
                                 localRoot: URL, remoteRoot: String) async -> Int {
    let writer = VirtualFileSystem()
    let reader = VirtualFileSystem()
    writer.configureStorage(client: writerClient)
    reader.configureStorage(client: readerClient)
    let vaultName = "vfs-fixture-" + UUID().uuidString
    let password = "Fixture-Only-Protocol-2026!"
    let path = remoteRoot + "/" + vaultName
    var failures = 0
    func check(_ label: String, _ action: () async throws -> Bool) async {
        do {
            if try await action() { print("PROTOCOL PASS \(name) VFS \(label)") }
            else { failures += 1; print("PROTOCOL FAIL \(name) VFS \(label)") }
        } catch { failures += 1; print("PROTOCOL FAIL \(name) VFS \(label) \(error.localizedDescription)") }
    }
    await check("create actual Cryptomator vault") {
        _ = try await writer.initializeVault(name: vaultName, password: password, storagePath: path, vaultId: UUID().uuidString)
        let master = try await readerClient.exists(path: path + "/masterkey.cryptomator")
        let config = try await readerClient.exists(path: path + "/vault.cryptomator")
        let directory = try await readerClient.exists(path: path + "/d")
        return master && config && directory
    }
    guard failures == 0 else { return failures }
    await check("wrong vault password rejected") {
        let wrong = VirtualFileSystem()
        wrong.configureStorage(client: readerClient)
        do { try await wrong.unlockVault(password: "Wrong-Fixture-Password!", storagePath: path, vaultId: UUID().uuidString); return false }
        catch { return true }
    }
    let fixture = localRoot.appendingPathComponent("vfs-" + name + "-" + UUID().uuidString)
    let payload = Data((0..<100_031).map { UInt8($0 % 251) })
    do { try payload.write(to: fixture) } catch { return failures + 1 }
    var writerFolder: VirtualFileItem?, rootFile: VirtualFileItem?, childFile: VirtualFileItem?
    await check("create nested folder and two encrypted files using VFS") {
        writerFolder = try await writer.createDirectory(name: "VFS 子目录", parentId: "ROOT")
        rootFile = try await writer.uploadFile(localURL: fixture, name: "VFS 根文件.bin", parentId: "ROOT")
        guard let writerFolder else { return false }
        childFile = try await writer.uploadFile(localURL: fixture, name: "VFS 内部文件.bin", parentId: writerFolder.id)
        guard let a = rootFile?.remotePath, let b = childFile?.remotePath else { return false }
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            if try await readerClient.exists(path: a), try await readerClient.exists(path: b) { return true }
            writer.processSyncQueue()
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        return false
    }
    await check("independent vault ID unlock list and decrypt remote files") {
        // Fresh local identity guarantees that a matching display name cannot
        // pass by reading the writer's local file cache.
        try await reader.unlockVault(password: password, storagePath: path, vaultId: UUID().uuidString)
        let roots = try await reader.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
        guard let dir = roots.first(where: {$0.name == "VFS 子目录" && $0.isDirectory}),
              let file = roots.first(where: {$0.name == "VFS 根文件.bin" && !$0.isDirectory}) else { return false }
        let children = try await reader.listDirectoryFromWebDAVAsync(directoryId: dir.id)
        guard let nested = children.first(where: {$0.name == "VFS 内部文件.bin"}) else { return false }
        do {
            // Fresh independent VFS before full hydration. Drivers with
            // version-pinned ranges use independent remote access; others
            // may deliver only a fully verified snapshot.
            let independentRange = ["WebDAV", "S3"].contains(name)
            guard let remote = file.remotePath,
                  let tag = try await readerClient.currentResource(path: remote)?.etag,
                  ContentRevision.canonicalStrongETag(tag) != nil,
                  reader.supportsRemoteRange == independentRange,
                  readerClient.capabilities.supportsVerifiedSegmentedDownload == !independentRange,
                  !readerClient.capabilities.supportsResumableUpload else { return false }
            for (lower, upper): (Int64, Int64) in [(0, 17), (32764, 32776), (65000, 66000), (99990, 100030), (20, 50)] {
                let actual = try await reader.readRange(fileId: file.id, range: lower...upper, expectedETag: tag)
                guard actual == payload.subdata(in: Int(lower)..<Int(upper + 1)) else { return false }
            }
            var staleRejected = false
            do { _ = try await reader.readRange(fileId: file.id, range: 0...15, expectedETag: "\"stale-fixture\"") }
            catch { staleRejected = true }
            guard staleRejected else { return false }
            print("PROTOCOL PASS \(name) VFS encrypted disjoint range, chunk boundary, EOF and stale revision (\(independentRange ? "remote range" : "verified full fallback"))")
        }
        for item in [file,nested] {
            let out = localRoot.appendingPathComponent("vfs-unlocked-" + UUID().uuidString)
            try await reader.downloadFile(fileId: item.id, to: out)
            guard try Data(contentsOf: out) == payload else { return false }
        }
        return true
    }
    await check("VFS delete encrypted file and independently verify removal") {
        let roots = try await reader.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
        guard let file = roots.first(where: {$0.name == "VFS 根文件.bin"}), let remote = file.remotePath else { return false }
        try await reader.delete(itemId: file.id)
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            if try await !writerClient.exists(path: remote) {
                return try await !writer.listDirectoryFromWebDAVAsync(directoryId: "ROOT").contains {$0.name == "VFS 根文件.bin"}
            }
            reader.processSyncQueue()
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        return false
    }
    await check("VFS delete populated directory and independently refresh parent") {
        let roots = try await reader.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
        guard let folder = roots.first(where: {$0.name == "VFS 子目录" && $0.isDirectory}) else { return false }
        try await reader.delete(itemId: folder.id)
        let deadline = Date().addingTimeInterval(12)
        while Date() < deadline {
            let latest = try await writer.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
            if !latest.contains(where: {$0.name == "VFS 子目录"}) { return true }
            reader.processSyncQueue()
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        // Preserve the exact durable diagnostic when a real server deleted
        // content but the client could not prove completion.
        for item in reader.syncManager.getQueuedOperations() where item.operation.fileId == folder.id {
            print("PROTOCOL DIAGNOSTIC \(name) directory delete: \(item.lastError ?? "no error")")
        }
        return false
    }
    // Same production/default deletion entry as Finder, on a newly synthesized
    // vault. Multiple nested roots and independent child deletion exercise the
    // legacy worker with a more realistic membership and queue than one folder.
    if name == "NFS" {
        await check("default nested multi-directory delete, exact physical absence") {
            var roots: [VirtualFileItem] = []
            var physical: Set<String> = []
            for n in 0..<6 {
                let dir = try await writer.createDirectory(name: "DeleteMatrix-\(n)", parentId: "ROOT")
                let child = try await writer.createDirectory(name: "child", parentId: dir.id)
                let leaf = try await writer.createDirectory(name: "leaf", parentId: child.id)
                roots.append(dir)
                for entry in [dir, child, leaf] {
                    guard let wrapper = entry.remotePath,
                          let bucket = try writer.encryptedDirectoryContentPath(directoryId: entry.id) else { return false }
                    physical.insert(wrapper)
                    physical.insert(bucket)
                    for i in 0..<2 {
                        let f = try await writer.uploadFile(localURL: fixture, name: "sample-\(i).bin", parentId: entry.id)
                        guard let remote = f.remotePath else { return false }
                        physical.insert(remote)
                    }
                }
            }
            let ready = Date().addingTimeInterval(180)
            while Date() < ready, !writer.syncManager.getQueuedOperations().isEmpty {
                writer.processSyncQueue()
                try await Task.sleep(nanoseconds: 300_000_000)
            }
            guard writer.syncManager.getQueuedOperations().isEmpty else {
                print("NFS DELETE MATRIX prerequisite did not settle")
                return false
            }
            for path in physical {
                guard try await readerClient.exists(path: path) else {
                    print("NFS DELETE MATRIX prerequisite remote object absent")
                    return false
                }
            }
            for root in roots {
                try await writer.delete(itemId: root.id)
            }
            let until = Date().addingTimeInterval(180)
            while Date() < until {
                if writer.syncManager.getQueuedOperations().isEmpty {
                    var absent = true
                    for path in physical {
                        if try await readerClient.exists(path: path) { absent = false }
                    }
                    if absent { return true }
                }
                if writer.syncManager.getQueuedOperations().contains(where: { $0.lastError?.contains("delete-proof-required") == true }) { break }
                writer.processSyncQueue()
                try await Task.sleep(nanoseconds: 300_000_000)
            }
            for item in writer.syncManager.getQueuedOperations() {
                print("NFS DELETE MATRIX pending: \(item.lastError ?? "no error")")
            }
            return false
        }
    }
    await check("default cold subtree deletion without prior child listing") {
        guard writerClient.requiresVerifiedDirectoryDeleteAdmission, readerClient.requiresVerifiedDirectoryDeleteAdmission else {return false}
        let dir = try await writer.createDirectory(name: "ColdDeleteRoot", parentId: "ROOT")
        let child = try await writer.createDirectory(name: "ColdChild", parentId: dir.id)
        let f = try await writer.uploadFile(localURL: fixture, name: "cold.bin", parentId: child.id)
        guard let a = dir.remotePath, let b = child.remotePath, let c = f.remotePath,
              let d = try writer.encryptedDirectoryContentPath(directoryId: dir.id),
              let e = try writer.encryptedDirectoryContentPath(directoryId: child.id) else { return false }
        let physical = [a,b,c,d,e]
        let ready = Date().addingTimeInterval(60)
        while Date() < ready, !writer.syncManager.getQueuedOperations().isEmpty {
            writer.processSyncQueue()
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        guard writer.syncManager.getQueuedOperations().isEmpty else { return false }
        for target in physical {
            guard try await readerClient.exists(path: target) else { return false }
        }
        // Fresh local namespace: Finder has only enumerated the vault root.
        let cold = VirtualFileSystem()
        cold.configureStorage(client: readerClient)
        try await cold.unlockVault(password: password, storagePath: path, vaultId: UUID().uuidString)
        let rootItems = try await cold.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
        guard let current = rootItems.first(where: {$0.name == dir.name}), current.id == dir.id else { return false }
        let cached = try cold.syncManager.directoryDescendantsPersistent(forDirectoryId: current.id)
        print("COLD DELETE previously indexed descendants=\(cached.count)")
        guard cached.isEmpty else { return false }
        try await cold.delete(itemId: current.id)
        let deadline = Date().addingTimeInterval(45)
        while Date() < deadline {
            if cold.syncManager.getQueuedOperations().isEmpty {
                var absent = true
                for target in physical {
                    if try await writerClient.exists(path: target) { absent = false }
                }
                if absent { return true }
            }
            if cold.syncManager.getQueuedOperations().contains(where: { $0.lastError?.contains("delete-proof-required") == true }) { break }
            cold.processSyncQueue()
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        for item in cold.syncManager.getQueuedOperations() {
            print("COLD DELETE pending: \(item.lastError ?? "no error")")
        }
        return false
    }
    await check("partial remote index plus unopened grandchild deletion") {
        let dir = try await writer.createDirectory(name: "PartialDeleteRoot", parentId: "ROOT")
        let child = try await writer.createDirectory(name: "PartialChild", parentId: dir.id)
        let grand = try await writer.createDirectory(name: "PartialGrandchild", parentId: child.id)
        let top = try await writer.uploadFile(localURL: fixture, name: "top.bin", parentId: dir.id)
        let deep = try await writer.uploadFile(localURL: fixture, name: "deep.bin", parentId: grand.id)
        var physical: [String] = []
        for directory in [dir, child, grand] {
            guard let entry = directory.remotePath, let bucket = try writer.encryptedDirectoryContentPath(directoryId: directory.id) else {return false}
            physical += [entry,bucket]
        }
        guard let a = top.remotePath, let b = deep.remotePath else {return false}
        physical += [a,b]
        let ready = Date().addingTimeInterval(60)
        while Date() < ready, !writer.syncManager.getQueuedOperations().isEmpty {
            writer.processSyncQueue(); try await Task.sleep(nanoseconds: 300_000_000)
        }
        guard writer.syncManager.getQueuedOperations().isEmpty else {return false}
        let partial = VirtualFileSystem()
        partial.configureStorage(client: readerClient)
        try await partial.unlockVault(password: password, storagePath: path, vaultId: UUID().uuidString)
        let all = try await partial.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
        guard let current = all.first(where: {$0.id == dir.id}) else {return false}
        _ = try await partial.listDirectoryFromWebDAVAsync(directoryId: current.id)
        let indexed = try partial.syncManager.directoryDescendantsPersistent(forDirectoryId: current.id)
        guard indexed.count == 2, !indexed.contains(where: {$0.fileId == grand.id}) else {return false}
        try await partial.delete(itemId: current.id)
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            if partial.syncManager.getQueuedOperations().isEmpty {
                var absent = true
                for target in physical { if try await writerClient.exists(path: target) {absent=false} }
                if absent {return true}
            }
            if partial.syncManager.getQueuedOperations().contains(where: {$0.lastError?.contains("delete-proof-required") == true}) {break}
            partial.processSyncQueue(); try await Task.sleep(nanoseconds: 300_000_000)
        }
        return false
    }
    await check("unknown physical encrypted subtree member rejects before hiding or deleting") {
        let dir = try await writer.createDirectory(name: "ProtectedUnknown", parentId: "ROOT")
        let f = try await writer.uploadFile(localURL: fixture, name: "protected.bin", parentId: dir.id)
        guard let a = dir.remotePath, let b = f.remotePath, let bucket = try writer.encryptedDirectoryContentPath(directoryId: dir.id) else {return false}
        let ready = Date().addingTimeInterval(60)
        while Date() < ready, !writer.syncManager.getQueuedOperations().isEmpty {
            writer.processSyncQueue(); try await Task.sleep(nanoseconds: 300_000_000)
        }
        guard writer.syncManager.getQueuedOperations().isEmpty,
              let original = try await readerClient.currentResource(path: b)?.etag else {return false}
        let unknown = bucket + "/unexpected-fixture-marker"
        _ = try await readerClient.uploadFile(localURL: fixture, to: unknown, mode: .createIfAbsent, progress: {_ in})
        do { try await writer.delete(itemId: dir.id); return false } catch {}
        guard try writer.getItem(id: dir.id) != nil, writer.syncManager.getQueuedOperations().isEmpty else {return false}
        let rootPresent = try await readerClient.exists(path: a)
        let unknownPresent = try await readerClient.exists(path: unknown)
        let sameRevision = try await readerClient.currentResource(path: b)?.etag == original
        return rootPresent && unknownPresent && sameRevision
    }
    await check("changed previously known child revision rejects entire deletion before any mutation") {
        let dir = try await writer.createDirectory(name: "ProtectedChangedRevision", parentId: "ROOT")
        let f = try await writer.uploadFile(localURL: fixture, name: "changed.bin", parentId: dir.id)
        let sibling = try await writer.uploadFile(localURL: fixture, name: "unchanged.bin", parentId: dir.id)
        guard let a = dir.remotePath, let b = f.remotePath, let c = sibling.remotePath else {return false}
        let ready = Date().addingTimeInterval(60)
        while Date() < ready, !writer.syncManager.getQueuedOperations().isEmpty {
            writer.processSyncQueue(); try await Task.sleep(nanoseconds: 300_000_000)
        }
        guard writer.syncManager.getQueuedOperations().isEmpty,
              let original = try await readerClient.currentResource(path: b)?.etag,
              let other = try await readerClient.currentResource(path: c)?.etag else {return false}
        let replacement = localRoot.appendingPathComponent("changed-physical-fixture-"+UUID().uuidString)
        try Data((0..<150_001).map{UInt8($0 % 199)}).write(to: replacement)
        let changed = try await readerClient.uploadFile(localURL: replacement, to: b, mode: .replace(expectedETag: original), progress: {_ in})
        do {try await writer.delete(itemId: dir.id); return false} catch {}
        guard try writer.getItem(id: dir.id) != nil, writer.syncManager.getQueuedOperations().isEmpty else {return false}
        let rootPresent = try await readerClient.exists(path: a)
        let current = try await readerClient.currentResource(path: b)?.etag
        let siblingCurrent = try await readerClient.currentResource(path: c)?.etag
        return rootPresent && current == changed && siblingCurrent == other
    }
    return failures
}


/// Exercise the installed architecture’s unified encrypted VFS with a second
/// independently unlocked client. Child ciphertext must not move at all.
func runStandardDirectoryMoveProbe(name: String, writerClient: any StorageClient,
                                   readerClient: any StorageClient, localRoot: URL) async -> Int {
    let writer = VirtualFileSystem()
    writer.configureStorage(client: writerClient)
    let vaultName = "directory-move-" + UUID().uuidString
    let path = "/" + vaultName
    let password = "Fixture-Only-Directory-Move-2026!"
    let local = localRoot.appendingPathComponent(vaultName + "-sample")
    do {
        try Data((0..<89_123).map { UInt8($0 % 251) }).write(to: local)
        _ = try await writer.initializeVault(name: vaultName, password: password, storagePath: path, vaultId: UUID().uuidString)
        let a = try await writer.createDirectory(name: "来源", parentId: "ROOT")
        let b = try await writer.createDirectory(name: "目标", parentId: "ROOT")
        let moving = try await writer.createDirectory(name: "多层文件夹", parentId: a.id)
        let child = try await writer.createDirectory(name: "子目录", parentId: moving.id)
        let grand = try await writer.createDirectory(name: "第三层", parentId: child.id)
        let file1 = try await writer.uploadFile(localURL: local, name: "一级.bin", parentId: moving.id)
        let file2 = try await writer.uploadFile(localURL: local, name: "末级.bin", parentId: grand.id)
        guard let oldEntry = moving.remotePath, let remote1 = file1.remotePath, let remote2 = file2.remotePath else { return 1 }
        guard let contentRoot = try writer.encryptedDirectoryContentPath(directoryId: moving.id),
              let backupRevision = try await readerClient.remoteFileProbe(path: contentRoot + "/dirid.c9r")?.etag else { return 1 }
        let deadline = Date().addingTimeInterval(25)
        while Date() < deadline {
            if try await readerClient.exists(path: remote1), try await readerClient.exists(path: remote2) { break }
            writer.processSyncQueue()
            try await Task.sleep(nanoseconds: 300_000_000)
        }
        guard try await readerClient.exists(path: remote1), try await readerClient.exists(path: remote2),
              let tag1 = try await readerClient.remoteFileProbe(path: remote1)?.etag,
              let tag2 = try await readerClient.remoteFileProbe(path: remote2)?.etag else { return 1 }
        if ["S3", "SMB", "FTP", "FTPS", "NFS"].contains(name) {
            // Reproduce the historical orphan .pendingMove with no durable
            // operation. Read-only remote proof must restore the same identity
            // and publish a new presentation revision, without moving data.
            if ["SMB", "FTP", "FTPS", "NFS"].contains(name) {
                guard try await writerClient.verifyAbandonedDirectoryPointer(path: oldEntry + "/dir.c9r", directoryID: Data(moving.id.utf8)),
                      try await !writerClient.verifyAbandonedDirectoryPointer(path: oldEntry + "/dir.c9r", directoryID: Data("wrong-fixture-id".utf8)) else { return 1 }
            }
            guard var stale = try writer.syncManager.getMetadataPersistent(fileId: moving.id) else { return 1 }
            stale.syncStatus = .pendingMove
            let previous = writer.syncManager.currentChangeLogRevision() ?? 0
            try writer.syncManager.updateMetadataPersistent(stale)
            let resolved = try await writer.listOnlineDirectory(directoryId: a.id)
            guard resolved.contains(where: { $0.id == moving.id && $0.remotePath == oldEntry }),
                  try writer.syncManager.getMetadataPersistent(fileId: moving.id)?.syncStatus == .synced,
                  writer.syncManager.currentChangeLogRevision().map({$0 > previous}) == true,
                  try await readerClient.exists(path: oldEntry + "/dir.c9r"),
                  ContentRevision.sameStrongETag(try await readerClient.remoteFileProbe(path: remote1)?.etag, tag1),
                  ContentRevision.sameStrongETag(try await readerClient.remoteFileProbe(path: remote2)?.etag, tag2)
            else { print("ORPHAN RECOVERY FAIL \(name)"); return 1 }
            print("ORPHAN RECOVERY PASS \(name): confirmed original pointer, restored status, durable presentation event")
        }
        let freshReader = VirtualFileSystem()
        freshReader.configureStorage(client: readerClient)
        try await freshReader.unlockVault(password: password, storagePath: path, vaultId: UUID().uuidString)
        let collision = try await writer.createDirectory(name: "占用", parentId: b.id)
        var rejected = false
        do { _ = try await writer.moveItem(itemId: moving.id, newParentId: b.id, newName: "占用") }
        catch { rejected = true }
        guard rejected, try await readerClient.exists(path: oldEntry + "/dir.c9r"),
              try await readerClient.exists(path: collision.remotePath! + "/dir.c9r") else { return 1 }
        var cycleRejected = false
        do { _ = try await writer.moveItem(itemId: moving.id, newParentId: grand.id) }
        catch { cycleRejected = true }
        guard cycleRejected else { return 1 }
        let longName = "跨目录-" + String(repeating: "长", count: 80)
        let moved = try await writer.moveItem(itemId: moving.id, newParentId: b.id, newName: longName)
        guard moved.id == moving.id, let targetEntry = moved.remotePath,
              targetEntry.hasSuffix(".c9s"),
              try await !readerClient.exists(path: oldEntry),
              try await readerClient.exists(path: targetEntry + "/dir.c9r"),
              try await readerClient.exists(path: targetEntry + "/name.c9s") else { return 1 }
        let sourceChildren = try await freshReader.listDirectoryFromWebDAVAsync(directoryId: a.id)
        let targetChildren = try await freshReader.listDirectoryFromWebDAVAsync(directoryId: b.id)
        guard !sourceChildren.contains(where: { $0.id == moving.id }),
              targetChildren.contains(where: { $0.id == moving.id && $0.name == longName }),
              ContentRevision.sameStrongETag(try await readerClient.remoteFileProbe(path: remote1)?.etag, tag1),
              ContentRevision.sameStrongETag(try await readerClient.remoteFileProbe(path: remote2)?.etag, tag2) else { return 1 }
        let deep = try await freshReader.listDirectoryFromWebDAVAsync(directoryId: grand.id)
        guard deep.contains(where: { $0.remotePath == remote2 && $0.name == "末级.bin" }) else { return 1 }
        let received = localRoot.appendingPathComponent(vaultName + "-received")
        let leaf = deep.first(where: { $0.remotePath == remote2 })!
        try await freshReader.downloadFile(fileId: leaf.id, to: received)
        guard try Data(contentsOf: received) == Data(contentsOf: local) else { return 1 }
        let renamed = try await writer.moveItem(itemId: moving.id, newParentId: a.id, newName: "改名返回")
        guard renamed.id == moving.id, let final = renamed.remotePath, !final.hasSuffix(".c9s"),
              try await !readerClient.exists(path: targetEntry),
              try await readerClient.exists(path: final + "/dir.c9r"),
              ContentRevision.sameStrongETag(try await readerClient.remoteFileProbe(path: remote2)?.etag, tag2),
              ContentRevision.sameStrongETag(try await readerClient.remoteFileProbe(path: contentRoot + "/dirid.c9r")?.etag, backupRevision),
              (try await freshReader.listDirectoryFromWebDAVAsync(directoryId: a.id)).contains(where: { $0.id == moving.id && $0.name == "改名返回" }) else { return 1 }
        print("DIRECTORY MOVE PASS \(name): short→long→short, target conflict, cycle, stable directory ID, unchanged child ciphertext and independent download")
        return 0
    } catch {
        print("DIRECTORY MOVE FAIL \(name): \(error)")
        return 1
    }
}
