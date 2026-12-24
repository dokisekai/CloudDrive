//
//  MultiDeviceConflictRegression.swift
//  CloudDriveCoreTests
//
//  常驻多设备并发冲突、W1 自动 fork 后连续陈旧写/删防护、
//  离线设备重连合并与冲突副本完整生命周期回归套件（纯内存条件写后端，零外部依赖）。
//

import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import CloudDriveCrypto
import CloudDriveVaultFormat
import CloudDriveSync
import CloudDriveCache
import CloudDriveVFS
import CryptomatorCryptoLib

private struct MultiDeviceConflictFailure: Error, CustomStringConvertible {
    let description: String
}

private func mdcRequire(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    if !condition() {
        throw MultiDeviceConflictFailure(description: message)
    }
}

private func mdcFixedMasterKey() throws -> Masterkey {
    let raw = Data((0..<64).map { UInt8(($0 &* 11 &+ 29) & 0xFF) })
    return try VFSEncryption().recoverMasterKey(rawKey: raw)
}

/// 内存态条件写共享存储（严格执行 If-Match / If-None-Match 与 DELETE ETag 校验，返回 HTTP 412）。
private final class InMemoryConditionalStore {
    struct ObjectEntry {
        var isDirectory: Bool
        var data: Data
        var etag: String
        var modifiedAt: Date
    }

    private let lock = NSLock()
    private var entries: [String: ObjectEntry] = [
        "/": ObjectEntry(isDirectory: true, data: Data(), etag: "dir-0", modifiedAt: Date())
    ]
    private var etagSeq: Int = 1

    private func norm(_ raw: String) -> String {
        var parts = raw.split(separator: "/").map(String.init)
        if parts.isEmpty { return "/" }
        return "/" + parts.joined(separator: "/")
    }

    private func nextETag() -> String {
        etagSeq += 1
        return "\"etag-\(etagSeq)\""
    }

    func createDirectory(path: String) {
        lock.withLock {
            let p = norm(path)
            if entries[p] == nil {
                entries[p] = ObjectEntry(isDirectory: true, data: Data(), etag: nextETag(), modifiedAt: Date())
            }
            let comps = p.split(separator: "/").map(String.init)
            var prefix = ""
            for c in comps {
                prefix += "/" + c
                if entries[prefix] == nil {
                    entries[prefix] = ObjectEntry(isDirectory: true, data: Data(), etag: nextETag(), modifiedAt: Date())
                }
            }
        }
    }

    func listDirectory(path: String) throws -> [StorageResource] {
        try lock.withLock {
            let dir = norm(path)
            guard let dirEntry = entries[dir], dirEntry.isDirectory else {
                throw StorageError.notFound
            }
            let prefix = dir == "/" ? "/" : dir + "/"
            var result: [StorageResource] = []
            for (k, v) in entries where k != dir && k.hasPrefix(prefix) {
                let remainder = String(k.dropFirst(prefix.count))
                guard !remainder.isEmpty, !remainder.contains("/") else { continue }
                result.append(StorageResource(
                    path: k,
                    displayName: remainder,
                    isDirectory: v.isDirectory,
                    contentLength: v.isDirectory ? 0 : Int64(v.data.count),
                    lastModified: v.modifiedAt,
                    etag: v.etag
                ))
            }
            return result.sorted { $0.path < $1.path }
        }
    }

    func upload(data: Data, to path: String, mode: StorageWriteMode) throws -> String {
        try lock.withLock {
            let p = norm(path)
            let existing = entries[p]
            switch mode {
            case .createIfAbsent:
                if existing != nil {
                    throw StorageError.serverError(statusCode: 412, message: "Precondition Failed")
                }
            case .replace(let expected):
                guard let current = existing else {
                    throw StorageError.notFound
                }
                if current.etag != expected {
                    throw StorageError.serverError(statusCode: 412, message: "Precondition Failed")
                }
            case .forceOverwrite:
                break
            }
            let etag = nextETag()
            entries[p] = ObjectEntry(isDirectory: false, data: data, etag: etag, modifiedAt: Date())
            return etag
        }
    }

    func download(path: String, expectedETag: String?) throws -> (Data, String) {
        try lock.withLock {
            let p = norm(path)
            guard let entry = entries[p], !entry.isDirectory else {
                throw StorageError.notFound
            }
            if let expectedETag, entry.etag != expectedETag {
                throw StorageError.serverError(statusCode: 412, message: "Precondition Failed")
            }
            return (entry.data, entry.etag)
        }
    }

    func delete(path: String, expectedETag: String?) throws {
        try lock.withLock {
            let p = norm(path)
            guard let entry = entries[p] else {
                throw StorageError.notFound
            }
            if let expectedETag, entry.etag != expectedETag {
                throw StorageError.serverError(statusCode: 412, message: "Precondition Failed")
            }
            if entry.isDirectory {
                let prefix = p == "/" ? "/" : p + "/"
                entries = entries.filter { $0.key != p && !$0.key.hasPrefix(prefix) }
            } else {
                entries.removeValue(forKey: p)
            }
        }
    }

    func move(from src: String, to dst: String, expectedETag: String?) throws -> String {
        try lock.withLock {
            let s = norm(src)
            let d = norm(dst)
            guard let entry = entries[s] else {
                throw StorageError.notFound
            }
            if let expectedETag, entry.etag != expectedETag {
                throw StorageError.serverError(statusCode: 412, message: "Precondition Failed")
            }
            if entries[d] != nil {
                throw StorageError.serverError(statusCode: 412, message: "Precondition Failed")
            }
            let etag = nextETag()
            var moved = entry
            moved.etag = etag
            moved.modifiedAt = Date()
            entries.removeValue(forKey: s)
            entries[d] = moved
            return etag
        }
    }

    func resource(at path: String) -> StorageResource? {
        return lock.withLock {
            let p = norm(path)
            guard let entry = entries[p] else { return nil }
            let name = (p as NSString).lastPathComponent
            return StorageResource(
                path: p,
                displayName: name,
                isDirectory: entry.isDirectory,
                contentLength: entry.isDirectory ? 0 : Int64(entry.data.count),
                lastModified: entry.modifiedAt,
                etag: entry.etag
            )
        }
    }
}

private final class InMemoryConditionalClient: StorageClient {
    let store: InMemoryConditionalStore
    init(store: InMemoryConditionalStore) { self.store = store }

    var capabilities: StorageCapabilities {
        StorageCapabilities(supportsResumableDownload: true, supportsServerSideMove: true, supportsServerSideCopy: true)
    }
    var requiresETagForUpdate: Bool { true }
    var supportsStrongCollectionETag: Bool { false }
    func retryAfter(for error: Error) -> TimeInterval? { nil }

    func listDirectory(path: String) async throws -> [StorageResource] {
        try store.listDirectory(path: path)
    }

    func currentResource(path: String) async throws -> StorageResource? {
        store.resource(at: path)
    }

    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        let (data, _) = try store.download(path: path, expectedETag: nil)
        try data.write(to: destinationURL, options: .atomic)
        progress(1.0)
    }

    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        let (data, etag) = try store.download(path: path, expectedETag: expectedETag)
        try data.write(to: destinationURL, options: .atomic)
        progress(1.0)
        return etag
    }

    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64, progress: @escaping (Double) -> Void) async throws -> String? {
        let (data, etag) = try store.download(path: path, expectedETag: expectedETag)
        guard Int64(data.count) <= maximumBytes else { throw StorageError.notSupported("exceeds maxBytes") }
        try data.write(to: destinationURL, options: .atomic)
        progress(1.0)
        return etag
    }

    func downloadRange(path: String, range: ClosedRange<Int64>) async throws -> Data {
        let (data, _) = try store.download(path: path, expectedETag: nil)
        let lo = max(0, Int(range.lowerBound))
        let hi = min(data.count - 1, Int(range.upperBound))
        guard lo <= hi else { return Data() }
        return data[lo...hi]
    }

    func downloadRange(path: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        let (data, _) = try store.download(path: path, expectedETag: expectedETag)
        let lo = max(0, Int(range.lowerBound))
        let hi = min(data.count - 1, Int(range.upperBound))
        guard lo <= hi else { return Data() }
        return data[lo...hi]
    }

    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        let data = try Data(contentsOf: localURL)
        _ = try store.upload(data: data, to: remotePath, mode: .forceOverwrite)
        progress(1.0)
    }

    func uploadFile(localURL: URL, to remotePath: String, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        let data = try Data(contentsOf: localURL)
        let mode: StorageWriteMode = expectedETag.map { .replace(expectedETag: $0) } ?? .createIfAbsent
        let etag = try store.upload(data: data, to: remotePath, mode: mode)
        progress(1.0)
        return etag
    }

    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        let data = try Data(contentsOf: localURL)
        let etag = try store.upload(data: data, to: remotePath, mode: mode)
        progress(1.0)
        return etag
    }

    func createDirectory(path: String) async throws {
        store.createDirectory(path: path)
    }

    func delete(path: String) async throws {
        try store.delete(path: path, expectedETag: nil)
    }

    func delete(path: String, expectedETag: String?) async throws {
        try store.delete(path: path, expectedETag: expectedETag)
    }

    func move(from sourcePath: String, to destinationPath: String) async throws {
        _ = try store.move(from: sourcePath, to: destinationPath, expectedETag: nil)
    }

    func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        try store.move(from: sourcePath, to: destinationPath, expectedETag: expectedETag)
    }

    func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {
        _ = try store.move(from: sourcePath, to: destinationPath, expectedETag: expectedETag)
    }

    func copy(from sourcePath: String, to destinationPath: String) async throws {
        let (data, _) = try store.download(path: sourcePath, expectedETag: nil)
        _ = try store.upload(data: data, to: destinationPath, mode: .createIfAbsent)
    }

    func copy(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        let (data, _) = try store.download(path: sourcePath, expectedETag: expectedETag)
        return try store.upload(data: data, to: destinationPath, mode: .createIfAbsent)
    }

    func exists(path: String) async throws -> Bool {
        store.resource(at: path) != nil
    }

    func remoteFileProbe(path: String) async throws -> (size: Int64, etag: String?)? {
        guard let r = store.resource(at: path), !r.isDirectory else { return nil }
        return (r.contentLength, r.etag)
    }

    func verifyUploadedContent(localURL: URL, remotePath: String) async throws -> String? {
        let local = try Data(contentsOf: localURL)
        let (remote, etag) = try store.download(path: remotePath, expectedETag: nil)
        return local == remote ? etag : nil
    }

    func testConnection() async throws -> Bool { true }
}

private final class MDCVaultAdapter: SyncVaultAccess {
    let vaultId: String?
    let isEncrypted: Bool = true
    private let vfs: EncryptedVFSProvider
    private let format: CryptomatorFormat

    init(vaultId: String, vfs: EncryptedVFSProvider, format: CryptomatorFormat) {
        self.vaultId = vaultId
        self.vfs = vfs
        self.format = format
    }

    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        try await vfs.uploadFile(localURL: localURL, name: name, parentId: parentId, expectedETag: expectedETag, progress: progress)
    }

    func uploadFileForSync(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        try await vfs.uploadFileForSync(localURL: localURL, name: name, parentId: parentId, expectedETag: expectedETag, progress: progress)
    }

    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws {
        try await deleteRemoteItem(remotePath: remotePath, directoryId: directoryId, expectedETag: nil)
    }

    func deleteRemoteItem(remotePath: String, directoryId: String?, expectedETag: String?) async throws {
        try await format.deleteItem(
            remotePath: remotePath,
            dirIdData: directoryId.flatMap { $0.data(using: .utf8) },
            expectedETag: expectedETag
        )
    }

    func encryptedDirectoryContentPath(directoryId: String) throws -> String? { nil }
    func deleteFromLocalDatabaseOnly(itemId: String) {
        try? vfs.database.deleteFile(id: itemId)
        try? vfs.database.deleteDirectory(id: itemId)
    }

    func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws {
        try await vfs.downloadFile(fileId: fileId, to: destinationURL, progress: progress)
    }

    func downloadConflictContent(fileId: String, remotePath: String, to destinationURL: URL) async throws -> String? {
        try await format.downloadFile(remotePath: remotePath, to: destinationURL, expectedETag: nil)
    }

    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem {
        try await vfs.createDirectory(name: name, parentId: parentId)
    }

    func registerUploadSourceForSync(_ metadata: FileMetadata) throws -> String? {
        try vfs.database.insertFile(id: metadata.fileId, name: metadata.name, parentId: metadata.parentId,
            size: metadata.size, encryptedName: metadata.name, remotePath: metadata.remotePath ?? metadata.fileId,
            modifiedAt: metadata.localModifiedAt)
        return try vfs.database.stableItemIdentifier(for: metadata.fileId)
    }

    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws {
        _ = try vfs.database.reconcileUploadedItem(oldId: oldId, item: item)
    }

    func reconcileOfflineItem(oldId: String, item: VirtualFileItem, expectedSourceStableId: String?) throws -> UploadReconciliationResult {
        try vfs.database.reconcileUploadedItem(oldId: oldId, item: item, expectedSourceStableId: expectedSourceStableId)
    }

    // A renamed fork keeps its external identity even after its original key retires.
    func uploadSourceStableIdentifier(for id: String) throws -> String? { try vfs.database.stableItemIdentifier(for: id) }
    func resolveItemIdentifier(_ id: String) throws -> String { try vfs.database.resolveItemIdentifier(id) }
    func resolveLegacyItemIdentifier(_ id: String) throws -> String { try vfs.database.resolveLegacyItemIdentifier(id) }
    func hasIndependentItemKey(_ id: String) throws -> Bool { try vfs.database.hasItemOrIdentity(id: id) }
    func resolveRelativePath(name: String, parentId: String) -> String? {
        parentId == "ROOT" ? "/\(name)" : "\(parentId)/\(name)"
    }
}

private final class MDCDevice {
    let label: String
    let dir: URL
    let vfs: EncryptedVFSProvider
    let db: VFSDatabase
    let sync: SyncManager
    let cache: CacheManager
    private let adapter: MDCVaultAdapter

    init(label: String, root: URL, store: InMemoryConditionalStore, masterKey: Masterkey) throws {
        self.label = label
        self.dir = root.appendingPathComponent("dev_\(label)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let vaultId = "mdc-\(label)-\(UUID().uuidString.prefix(8))"
        let client = InMemoryConditionalClient(store: store)
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: client, basePath: "/")
        self.db = VFSDatabase(vaultId: vaultId, directory: dir)
        try db.initialize(vaultId: vaultId, basePath: "/")
        self.sync = SyncManager.forVault(vaultId)
        self.cache = CacheManager(service: CacheService(storage: CacheDiskStorage(cacheDirectory: dir.appendingPathComponent("cache", isDirectory: true)), vaultId: vaultId, syncManager: sync))
        self.vfs = EncryptedVFSProvider(
            vaultId: vaultId,
            cryptomatorFormat: format,
            storageClient: client,
            database: db,
            syncManager: sync,
            cacheManager: cache
        )
        self.adapter = MDCVaultAdapter(vaultId: vaultId, vfs: self.vfs, format: format)
        self.sync.configure(storageClient: client, vfs: self.adapter)
    }

    func flush() async {
        sync.processSyncQueue()
        try? await Task.sleep(nanoseconds: 250_000_000)
    }

    func close() {
        db.close()
        try? FileManager.default.removeItem(at: dir)
    }

    func writeTemp(_ text: String) throws -> URL {
        let url = dir.appendingPathComponent("tmp_\(UUID().uuidString).txt")
        try Data(text.utf8).write(to: url, options: .atomic)
        return url
    }

    func readItem(_ item: VirtualFileItem) async throws -> String {
        let dst = dir.appendingPathComponent("dl_\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: dst) }
        try await vfs.downloadFile(fileId: item.id, to: dst) { _ in }
        return String(decoding: try Data(contentsOf: dst), as: UTF8.self)
    }

    func listRootFresh() async throws -> [VirtualFileItem] {
        try await vfs.listDirectoryFromRemoteAsync(directoryId: "ROOT")
    }
}

private func mdcInitRootDir(store: InMemoryConditionalStore, masterKey: Masterkey) throws {
    let dummy = InMemoryConditionalClient(store: store)
    let format = CryptomatorFormat(masterkey: masterKey, storageClient: dummy, basePath: "/")
    let samplePath = try format.getFileRemotePath(name: "probe.txt", parentDirId: Data()).remotePath
    let rootDirPath = (samplePath as NSString).deletingLastPathComponent
    store.createDirectory(path: rootDirPath)
}

func runMultiDeviceConflictRegression() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("mdc_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let masterKey = try mdcFixedMasterKey()

    // ── 场景 1：W1 自动 fork 后连续陈旧 modifyFile 与陈旧 delete 防护 ──
    do {
        let store = InMemoryConditionalStore()
        try mdcInitRootDir(store: store, masterKey: masterKey)
        let devA = try MDCDevice(label: "A1", root: root, store: store, masterKey: masterKey)
        let devB = try MDCDevice(label: "B1", root: root, store: store, masterKey: masterKey)
        defer { devA.close(); devB.close() }

        let v1URL = try devA.writeTemp("v1")
        let createdA = try await devA.vfs.uploadFile(localURL: v1URL, name: "doc.txt", parentId: "ROOT", expectedETag: nil) { _ in }
        let listedB = try await devB.listRootFresh()
        guard let docB = listedB.first(where: { $0.name == "doc.txt" }) else {
            throw MultiDeviceConflictFailure(description: "W1: Device B did not see doc.txt")
        }
        _ = try await devA.readItem(createdA)
        _ = try await devB.readItem(docB)

        // B 胜出更新为 vB
        let vBURL = try devB.writeTemp("vB")
        _ = try await devB.vfs.modifyFile(fileId: docB.id, newContent: vBURL)

        // A 连续两次陈旧 modifyFile → 每次都必须自动 fork 出新副本，不能覆盖 vB
        let vA1URL = try devA.writeTemp("vA1")
        _ = try await devA.vfs.modifyFile(fileId: createdA.id, newContent: vA1URL)
        await devA.flush()
        let vA2URL = try devA.writeTemp("vA2")
        _ = try await devA.vfs.modifyFile(fileId: createdA.id, newContent: vA2URL)
        await devA.flush()

        // A 陈旧 delete → 必须抛错（412）且绝不能删掉远端胜者 vB
        var deleteRejected = false
        do {
            try await devA.vfs.delete(itemId: createdA.id)
        } catch {
            deleteRejected = true
        }
        try mdcRequire(deleteRejected, "W1: stale delete after auto-fork must be rejected")

        let afterB = try await devB.listRootFresh()
        let contents = try await withCheckedThrowingContinuation { (cont: CheckedContinuation<[String: String], Error>) in
            Task {
                do {
                    var map: [String: String] = [:]
                    for it in afterB where !it.isDirectory {
                        map[it.name] = try await devB.readItem(it)
                    }
                    cont.resume(returning: map)
                } catch { cont.resume(throwing: error) }
            }
        }
        try mdcRequire(contents["doc.txt"] == "vB", "W1: remote winner doc.txt must stay vB, got \(contents["doc.txt"] ?? "nil")")
        let vals = Set(contents.values)
        try mdcRequire(vals.contains("vA1") && vals.contains("vA2"), "W1: both forked copies vA1 and vA2 must survive, got \(contents)")

        // A 执行真实下载后，守卫应被清除并拿到 vB
        let freshA = try await devA.readItem(createdA)
        try mdcRequire(freshA == "vB", "W1: genuine downloadFile must fetch latest vB")
    }

    // ── 场景 2：3 设备并发风暴 + 离线设备重连连环修改 ──
    do {
        let store = InMemoryConditionalStore()
        try mdcInitRootDir(store: store, masterKey: masterKey)
        let devA = try MDCDevice(label: "A2", root: root, store: store, masterKey: masterKey)
        let devB = try MDCDevice(label: "B2", root: root, store: store, masterKey: masterKey)
        let devC = try MDCDevice(label: "C2", root: root, store: store, masterKey: masterKey)
        defer { devA.close(); devB.close(); devC.close() }

        let v1URL = try devA.writeTemp("v1")
        let itemA = try await devA.vfs.uploadFile(localURL: v1URL, name: "shared.txt", parentId: "ROOT", expectedETag: nil) { _ in }
        guard let itemB = (try await devB.listRootFresh()).first(where: { $0.name == "shared.txt" }),
              let itemC = (try await devC.listRootFresh()).first(where: { $0.name == "shared.txt" }) else {
            throw MultiDeviceConflictFailure(description: "3-device: B or C did not see shared.txt")
        }
        _ = try await devA.readItem(itemA)
        _ = try await devB.readItem(itemB)
        _ = try await devC.readItem(itemC) // C 拿着陈旧 v1 进入离线

        // A/B 交替更新 4 轮
        _ = try await devA.vfs.modifyFile(fileId: itemA.id, newContent: try devA.writeTemp("vA1"))
        _ = try await devB.readItem(itemB)
        _ = try await devB.vfs.modifyFile(fileId: itemB.id, newContent: try devB.writeTemp("vB1"))
        _ = try await devA.readItem(itemA)
        _ = try await devA.vfs.modifyFile(fileId: itemA.id, newContent: try devA.writeTemp("vA2"))
        _ = try await devB.readItem(itemB)
        _ = try await devB.vfs.modifyFile(fileId: itemB.id, newContent: try devB.writeTemp("vB2"))

        // 离线 C 重连，连环提交 3 次基于 v1 的陈旧修改
        _ = try await devC.vfs.modifyFile(fileId: itemC.id, newContent: try devC.writeTemp("vC1"))
        await devC.flush()
        _ = try await devC.vfs.modifyFile(fileId: itemC.id, newContent: try devC.writeTemp("vC2"))
        await devC.flush()
        _ = try await devC.vfs.modifyFile(fileId: itemC.id, newContent: try devC.writeTemp("vC3"))
        await devC.flush()

        // A 刷新并做最后一次胜出写入 vA3
        _ = try await devA.readItem(itemA)
        _ = try await devA.vfs.modifyFile(fileId: itemA.id, newContent: try devA.writeTemp("vA3"))

        let finalItems = try await devA.listRootFresh()
        var survivingContents = Set<String>()
        var mainValue: String?
        for it in finalItems where !it.isDirectory {
            let txt = try await devA.readItem(it)
            survivingContents.insert(txt)
            if it.name == "shared.txt" { mainValue = txt }
        }
        try mdcRequire(mainValue == "vA3", "3-device: main shared.txt must be vA3, got \(mainValue ?? "nil")")
        for expected in ["vC1", "vC2", "vC3"] {
            try mdcRequire(survivingContents.contains(expected), "3-device: offline rejoin copy \(expected) must survive, got \(survivingContents)")
        }
    }

    // ── 场景 3：冲突副本自身完整生命周期（修改 → 重命名 → 删除） ──
    do {
        let store = InMemoryConditionalStore()
        try mdcInitRootDir(store: store, masterKey: masterKey)
        let devA = try MDCDevice(label: "A3", root: root, store: store, masterKey: masterKey)
        let devB = try MDCDevice(label: "B3", root: root, store: store, masterKey: masterKey)
        defer { devA.close(); devB.close() }

        let noteA = try await devA.vfs.uploadFile(localURL: try devA.writeTemp("base"), name: "note.txt", parentId: "ROOT", expectedETag: nil) { _ in }
        guard let noteB = (try await devB.listRootFresh()).first(where: { $0.name == "note.txt" }) else {
            throw MultiDeviceConflictFailure(description: "Fork lifecycle: B did not see note.txt")
        }
        _ = try await devA.readItem(noteA)
        _ = try await devB.readItem(noteB)

        _ = try await devB.vfs.modifyFile(fileId: noteB.id, newContent: try devB.writeTemp("winner"))
        _ = try await devA.vfs.modifyFile(fileId: noteA.id, newContent: try devA.writeTemp("fork-v1"))
        await devA.flush()

        guard let forkItem = (try await devA.listRootFresh()).first(where: { $0.name != "note.txt" && !$0.isDirectory }) else {
            throw MultiDeviceConflictFailure(description: "Fork lifecycle: conflict copy not found")
        }
        // 先读取冲突副本建立基线 ETag，再执行修改 → 重命名 → 删除
        let preRead = try await devA.readItem(forkItem)
        let preMeta = devA.sync.getMetadata(fileId: forkItem.id)
        // 修改冲突副本
        do {
            _ = try await devA.vfs.modifyFile(fileId: forkItem.id, newContent: try devA.writeTemp("fork-v2"))
        } catch {
            throw MultiDeviceConflictFailure(description: "Fork lifecycle: modifyFile failed (preRead=\(preRead), metaStatus=\(String(describing: preMeta?.syncStatus)), metaETag=\(String(describing: preMeta?.etag))): \(error)")
        }
        let updatedFork = try await devA.readItem(forkItem)
        try mdcRequire(updatedFork == "fork-v2", "Fork lifecycle: modified fork must read fork-v2, got \(updatedFork)")

        // 重命名冲突副本
        let renamedFork: VirtualFileItem
        do {
            renamedFork = try await devA.vfs.moveItem(itemId: forkItem.id, newParentId: "ROOT", newName: "note-resolved.txt")
        } catch {
            throw MultiDeviceConflictFailure(description: "Fork lifecycle: moveItem failed: \(error)")
        }
        let afterRename = try await devB.listRootFresh()
        guard let resolvedOnB = afterRename.first(where: { $0.name == "note-resolved.txt" }) else {
            throw MultiDeviceConflictFailure(description: "Fork lifecycle: renamed fork note-resolved.txt not visible on B")
        }
        let resolvedText = try await devB.readItem(resolvedOnB)
        try mdcRequire(resolvedText == "fork-v2", "Fork lifecycle: renamed fork content must stay fork-v2")

        // 删除冲突副本，原胜者 note.txt 必须完好
        do {
            try await devA.vfs.delete(itemId: renamedFork.id)
        } catch {
            throw MultiDeviceConflictFailure(description: "Fork lifecycle: delete failed: \(error)")
        }
        devA.sync.processSyncQueue()
        try? await Task.sleep(nanoseconds: 250_000_000)
        let finalList = try await devB.listRootFresh()
        try mdcRequire(!finalList.contains(where: { $0.name == "note-resolved.txt" }), "Fork lifecycle: deleted fork must be gone")
        guard let winnerFinal = finalList.first(where: { $0.name == "note.txt" }) else {
            throw MultiDeviceConflictFailure(description: "Fork lifecycle: winner note.txt disappeared")
        }
        let winnerText = try await devB.readItem(winnerFinal)
        try mdcRequire(winnerText == "winner", "Fork lifecycle: winner note.txt must remain 'winner'")
    }

    print("✅ Multi-device conflict, W1 auto-fork guard & fork lifecycle regressions passed")
}
