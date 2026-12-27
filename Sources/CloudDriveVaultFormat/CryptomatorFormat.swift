import CloudDriveContracts
import CloudDriveSupport
import CloudDriveCrypto
import Foundation
import CommonCrypto
import CryptoKit
import CryptomatorCryptoLib

public final class CryptomatorFormat {
    private let cryptor: Cryptor
    private let masterkey: Masterkey
    private let storageClient: StorageClient
    // Proof must use this vault’s configured client, never a separately supplied endpoint.
    var managedMoveProofStorage: StorageClient { storageClient }
    var managedMoveProofBasePath: String { basePath }
    var directoryProofCipherHeaderSize: Int64 { Int64(cryptor.fileHeaderSize) }
    /// Only the creation recovery path uses this to construct an encrypted
    /// backup for an already proven original directory ID.
    func encryptDirectoryCreationBackup(identity: Data, to destination: URL) async throws {
        let clear = FileManager.default.temporaryDirectory.appendingPathComponent("cd-dir-id-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: clear) }
        try identity.write(to: clear)
        try await cryptor.encryptContent(from: clear, to: destination)
    }
    private let basePath: String
    public let scheme: CryptorScheme
    public let shorteningThreshold: Int
    private var headerCache = [String: CryptomatorDecryptedHeader]()
    private let headerCacheLock = NSLock()
    private var dirIdCache = [String: String]()
    private var inflatedNameCache = [String: String]()
    private let dirIdCacheLock = NSLock()

    /// An accepted first CREATE that was interrupted can leave a real partial
    /// ciphertext. Only the already accepted exact directory DELETE may use
    /// this observation. A complete-but-different object is NOT treated as a
    /// partial create. Authenticate and compare all available complete chunks.
    public func observeAbortedUploadForDeletion(localURL: URL, name: String, parentDirId: Data,
                                     targetPath: String, acceptedSize: Int64, expectedBaseETag: String? = nil) async throws -> AbortedUploadObservation? {
        let layout = try getFileRemotePath(name: name, parentDirId: parentDirId)
        guard layout.remotePath == targetPath, acceptedSize >= 0, acceptedSize < Int64.max / 2,
              let localSize = try localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              Int64(localSize) == acceptedSize else { return nil }
        let storage = storageClient
        guard let resource = try await storage.currentResource(path: targetPath) else {
            // A shortened wrapper may already contain its name metadata. The
            // ordinary absence proof cannot dispose of a populated wrapper.
            if let wrapper = layout.shortenedDirPath, try await storage.currentResource(path: wrapper) != nil { return nil }
            return AbortedUploadObservation(etag: nil, ciphertextSize: nil)
        }
        let expected = CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: acceptedSize)
        guard !resource.isDirectory, resource.contentLength >= 0,
              let tag = ContentRevision.canonicalStrongETag(resource.etag) else { return nil }
        // An unchanged confirmed base is exact evidence for the later delete,
        // even when its length differs from the abandoned edited generation.
        if let base = ContentRevision.canonicalStrongETag(expectedBaseETag), ContentRevision.sameStrongETag(tag, base) {
            return AbortedUploadObservation(etag:tag,ciphertextSize:resource.contentLength,retainedBaseRevision:true)
        }
        guard resource.contentLength < expected else { return nil }
        let chunks = max(0, resource.contentLength - CryptomatorRandomAccess.headerSize) / CryptomatorRandomAccess.fullCiphertextChunkSize
        let prefixSize = min(acceptedSize, chunks * CryptomatorRandomAccess.cleartextChunkSize)
        let local = try FileHandle(forReadingFrom: localURL)
        defer { try? local.close() }
        var offset: Int64 = 0
        while offset < prefixSize {
            try Task.checkCancellation()
            let count = min(1024 * 1024, prefixSize - offset)
            let actual = try await readCleartextRange(remotePath: targetPath,
                cleartextRange: offset...(offset + count - 1), expectedETag: tag)
            let accepted = try local.read(upToCount: Int(count)) ?? Data()
            guard actual.count == Int(count), accepted == actual else { return nil }
            offset += count
        }
        // Even a prefix shorter than one authenticated chunk has exact local
        // first-create ownership under the explicit single-writer assumption;
        // capture only its observed strong revision, never a guessed ETag.
        guard let after = try await storage.currentResource(path: targetPath), !after.isDirectory,
              after.contentLength == resource.contentLength,
              ContentRevision.sameStrongETag(after.etag, tag) else { return nil }
        return AbortedUploadObservation(etag: tag, ciphertextSize: resource.contentLength)
    }

    /// DEF-220（AD-185 R-4b 写侧清理）：官方 vault 长名 .c9s 双孤儿写侧清理墓碑桥。
    /// 远端 DELETE 旧无 `=` padding 的 27 字符 .c9s 孤儿成功后，经此闭包写 sync_tombstones 最小防复活元数据
    ///（spec §1.5/§5 O-07：object_id/remote_path/deleted_at/remote_confirmed=true，无恢复副本）。
    /// 上层 EncryptedVFSProvider.init 接线 syncManager.recordTombstone（同 DEF-043 B0-F06 先例）。
    /// 默认 nil=无桥（fail-open：清理 DELETE 仍执行，墓碑下轮 reconciliation 补建）；测试可注入捕获闭包。
    public var legacyPaddingCleanupTombstoneHook: ((_ objectId: String, _ name: String, _ remotePath: String, _ remoteConfirmed: Bool) -> Void)?

    public func getCachedDirId(for remotePath: String) -> String? {
        dirIdCacheLock.lock()
        defer { dirIdCacheLock.unlock() }
        return dirIdCache[remotePath]
    }
    
    public func setCachedDirId(_ id: String, for remotePath: String) {
        dirIdCacheLock.lock()
        defer { dirIdCacheLock.unlock() }
        if dirIdCache.count > 1000 {
            dirIdCache.removeAll()
        }
        dirIdCache[remotePath] = id
    }
    
    public func removeCachedDirId(for remotePath: String) {
        dirIdCacheLock.lock()
        defer { dirIdCacheLock.unlock() }
        dirIdCache.removeValue(forKey: remotePath)
        inflatedNameCache.removeValue(forKey: "\(remotePath)/name.c9s")
    }

    private func getCachedInflatedName(for nameFilePath: String) -> String? {
        dirIdCacheLock.lock()
        defer { dirIdCacheLock.unlock() }
        return inflatedNameCache[nameFilePath]
    }

    private func setCachedInflatedName(_ inflatedName: String, for nameFilePath: String) {
        dirIdCacheLock.lock()
        defer { dirIdCacheLock.unlock() }
        if inflatedNameCache.count > 2000 {
            inflatedNameCache.removeAll()
        }
        inflatedNameCache[nameFilePath] = inflatedName
    }
    
    public init(
        masterkey: Masterkey,
        storageClient: StorageClient,
        basePath: String,
        scheme: CryptorScheme = .sivGcm,
        shorteningThreshold: Int = 220
    ) {
        let parts = basePath.split(separator: "/").filter { !$0.isEmpty }
        self.basePath = parts.isEmpty ? "/" : "/" + parts.joined(separator: "/")
        self.scheme = scheme
        self.shorteningThreshold = shorteningThreshold
        self.masterkey = masterkey
        self.cryptor = Cryptor(masterkey: masterkey, scheme: scheme)
        self.storageClient = storageClient
    }
    
    public func dirIdData(from stringId: String) -> Data {
        if stringId == "ROOT" || stringId == "" {
            return Data([])
        }
        return stringId.data(using: .utf8) ?? Data([])
    }
    
    public func dirIdString(from data: Data) -> String {
        if data.isEmpty {
            return "ROOT"
        }
        return String(data: data, encoding: .utf8) ?? data.base64EncodedString()
    }

    /// R-1 (REQ001-B.1.3): trim trailing \r\n from a dir.c9r pointer payload before deriving
    /// the dirId string. Only .newlines are stripped (NOT .whitespacesAndNewlines) to preserve
    /// any legitimate leading space, deliberately differing from name.c9s parsing at L224.
    private func dirIdDataTrimmingNewlines(_ data: Data) -> Data {
        guard let s = String(data: data, encoding: .utf8) else { return data }
        return s.trimmingCharacters(in: .newlines).data(using: .utf8) ?? data
    }
    
    public func getDirPath(dirId: Data) throws -> String {
        let digest = try cryptor.encryptDirId(dirId)
        let i = digest.index(digest.startIndex, offsetBy: 2)
        let cleanBase = basePath.hasSuffix("/") ? String(basePath.dropLast()) : basePath
        return "\(cleanBase)/d/\(digest[..<i])/\(digest[i...])"
    }
    
    public func getEncryptedFileName(name: String, parentDirId: Data) throws -> String {
        let normalized = name.precomposedStringWithCanonicalMapping
        let ciphertextBaseName = try cryptor.encryptFileName(normalized, dirId: parentDirId)
        return "\(ciphertextBaseName).c9r"
    }
    
    public func getDecryptedFileName(ciphertextName: String, parentDirId: Data) throws -> String {
        guard ciphertextName.hasSuffix(".c9r") else {
            throw CryptomatorError.invalidCiphertextName
        }
        let baseName = String(ciphertextName.dropLast(4))
        let decrypted = try cryptor.decryptFileName(baseName, dirId: parentDirId)
        return decrypted.precomposedStringWithCanonicalMapping
    }
    
    public func sha1Base64Url(_ string: String) -> String {
        let data = string.data(using: .utf8) ?? Data()
        var digest = [UInt8](repeating: 0, count: Int(CC_SHA1_DIGEST_LENGTH))
        data.withUnsafeBytes { ptr in
            _ = CC_SHA1(ptr.baseAddress, CC_LONG(data.count), &digest)
        }
        // DEF-152（AD-185 R-3a）：保留 base64 标准 padding `=`，对齐官方 cryptofs/Guava
        // `BaseEncoding.base64Url()`（默认含 padding）与 docs.cryptomator.org spec 示例
        // `IjTsXtReTy6bAAuxzLPV9T0k2vg=.c9s`（28 字符含 `=`）。原 L109 `.replacingOccurrences(of:"=",with:"")`
        // 剥 padding 致 27 字符目录名与官方 28 字符不匹配=互操作断裂（链一打不开/链二双孤儿）。
        // L107/L108 的 `+`→`-`、`/`→`_` 是 base64Url 字母表替换（与官方一致，保留禁动）。
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
    }
    
    public func getFileRemotePath(name: String, parentDirId: Data) throws -> (remotePath: String, isShortened: Bool, encName: String, shortenedDirPath: String?) {
        let encName = try getEncryptedFileName(name: name, parentDirId: parentDirId)
        let parentDirPath = try getDirPath(dirId: parentDirId)
        if encName.count > shorteningThreshold {
            let deflatedBase = sha1Base64Url(encName)
            let deflatedDirPath = "\(parentDirPath)/\(deflatedBase).c9s"
            return ("\(deflatedDirPath)/contents.c9r", true, encName, deflatedDirPath)
        } else {
            return ("\(parentDirPath)/\(encName)", false, encName, nil)
        }
    }
    
    public func getDirectoryRemotePath(name: String, parentDirId: Data) throws -> (remotePath: String, isShortened: Bool, encName: String, shortenedDirPath: String?) {
        let encName = try getEncryptedFileName(name: name, parentDirId: parentDirId)
        let parentDirPath = try getDirPath(dirId: parentDirId)
        if encName.count > shorteningThreshold {
            let deflatedBase = sha1Base64Url(encName)
            let deflatedDirPath = "\(parentDirPath)/\(deflatedBase).c9s"
            return (deflatedDirPath, true, encName, deflatedDirPath)
        } else {
            let folderPath = "\(parentDirPath)/\(encName)"
            return (folderPath, false, encName, nil)
        }
    }

    /// The encrypted wrapper path is a reusable name slot, not a directory
    /// identity. Another process can delete/recreate it while this format
    /// instance still holds the old UUID. Every online listing therefore reads
    /// the current tiny dir.c9r pointer; clean local Finder metadata remains
    /// cached separately. Never use the path-only UUID cache as absence proof.
    private func readCurrentDirectoryIdForListing(wrapperPath: String) async throws -> String {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try await storageClient.downloadFile(path: wrapperPath + "/dir.c9r", to: temp) { _ in }
        let raw = dirIdDataTrimmingNewlines(try Data(contentsOf: temp))
        guard !raw.isEmpty, raw.count <= 128, let id = String(data: raw, encoding: .utf8), id != "ROOT",
              !id.contains("\u{0}"), !id.contains("\r"), !id.contains("\n") else { throw CryptomatorError.corruptedVault }
        setCachedDirId(id, for: wrapperPath)
        return id
    }

    public func listDirectory(dirId: Data) async throws -> [VirtualFileItem] {
        try await listDirectoryPresentation(dirId: dirId).items
    }

    public func listDirectoryPresentation(dirId: Data) async throws -> DirectoryPresentationListing {
        let dirPath = try getDirPath(dirId: dirId)
        var complete = true
        
        // A failed or incomplete read must never be reconciled as an empty directory.
        let resources = try await storageClient.listDirectoryMetadata(path: dirPath)
        
        var items: [VirtualFileItem] = []
        let parentIdStr = dirIdString(from: dirId)

        // DEF-152（AD-185 R-4a）读侧同名 .c9s 去重：同一父目录下若并存两个 .c9s 目录
        // （含 `=` 28 字符 vs 无 `=` 27 字符，或任何同名分叉孤儿），其 name.c9s 解密后明文名相同，
        // 取 contents.c9r / dir.c9r 较新者保留、跳过旧者——零写侧改动（写侧清理归 DEF-220）。
        var deflatedByName: [String: (item: VirtualFileItem, mtime: Date)] = [:]
        func recordDeflated(_ item: VirtualFileItem, cleartextName: String, mtime: Date) {
            if let existing = deflatedByName[cleartextName] {
                if mtime > existing.mtime {
                    deflatedByName[cleartextName] = (item, mtime)
                }
            } else {
                deflatedByName[cleartextName] = (item, mtime)
            }
        }

        for resource in resources {
            let name = resource.displayName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            
            // Skip metadata and sidecar files (especially AppleDouble ._* and hidden dotfiles created by macOS Finder/WebDAV)
            if Self.isSidecarEntryName(name) {
                continue
            }
            
            if name.hasSuffix(".c9r") {
                // 标准非缩短项目
                let cleartextName: String
                do {
                    cleartextName = try getDecryptedFileName(ciphertextName: name, parentDirId: dirId)
                } catch {
                    // REQ001-C.2.1.2 fail-closed：解密失败=损坏/篡改/错钥匙，抛出不静默跳过（防 deletedIds 误删级联；与 L213/L222 先例统一；DEF-027 方向对齐）
                    Logger.shared.error(.sync, "Refusing to list: unauthentic ciphertext name \(name) in dirId \(dirIdString(from: dirId)): \(error)")
                    throw CryptomatorError.corruptedVault
                }
                
                let itemPath = "\(dirPath)/\(name)"
                let isDirectory = resource.isDirectory
                let itemFileId: String
                
                if isDirectory {
                    do { itemFileId = try await readCurrentDirectoryIdForListing(wrapperPath: itemPath) }
                    catch {
                        // Invalid/missing legacy pointers remain unlisted, but
                        // VFS separately protects a still-existing wrapper from
                        // being treated as a confirmed deletion.
                        removeCachedDirId(for: itemPath)
                        if error is CancellationError || StorageError.isTransientOrRateLimitedError(error) { throw error }
                        Logger.shared.warning(.sync, "Skipping unreadable or missing directory pointer in \(itemPath): \(error)")
                        complete = false
                        continue
                    }
                } else {
                    itemFileId = "file_\(name)"
                }
                
                let cleartextSize: Int
                if isDirectory {
                    cleartextSize = 0
                } else {
                    let totalLen = Int(resource.contentLength)
                    if totalLen >= cryptor.fileHeaderSize {
                        // DEF-027 子项3：尺寸回落补 warning 日志使损坏可观测（值=0 行为不变，不抛错不连锁）。
                        // name 为密文态资源名（.c9r），零机密泄露。
                        do {
                            cleartextSize = try cryptor.calculateCleartextSize(totalLen - cryptor.fileHeaderSize)
                        } catch {
                            Logger.shared.warning(.sync, "Cleartext size calc failed for \(name) (cipherLen=\(totalLen)): \(error); falling back to 0")
                            cleartextSize = 0
                        }
                    } else {
                        cleartextSize = 0
                    }
                }
                
                let item = VirtualFileItem(
                    id: itemFileId,
                    name: cleartextName,
                    isDirectory: isDirectory,
                    size: Int64(cleartextSize),
                    modifiedAt: resource.lastModified ?? Date(),
                    parentId: parentIdStr,
                    syncStatus: .synced,
                    localPath: nil,
                    remotePath: itemPath,
                    etag: resource.etag
                )
                items.append(item)
            } else if name.hasSuffix(".c9s") {
                // 缩短长文件名项目 (.c9s 目录)
                let itemDirPath = "\(dirPath)/\(name)"
                
                let subResources = try await storageClient.listDirectoryMetadata(path: itemDirPath)
                
                guard subResources.contains(where: { $0.displayName.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "name.c9s" }) else {
                    throw CryptomatorError.corruptedVault
                }
                
                let nameFilePath = "\(itemDirPath)/name.c9s"
                let inflatedName: String
                if let cachedName = getCachedInflatedName(for: nameFilePath) {
                    inflatedName = cachedName
                } else {
                    let tempNameURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: tempNameURL) }
                    try await storageClient.downloadFile(path: nameFilePath, to: tempNameURL) { _ in }
                    let nameData = try Data(contentsOf: tempNameURL)
                    guard let inflatedNameRaw = String(data: nameData, encoding: .utf8) else {
                        throw CryptomatorError.corruptedVault
                    }
                    let trimmed = inflatedNameRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                    setCachedInflatedName(trimmed, for: nameFilePath)
                    inflatedName = trimmed
                }
                let cleartextName: String
                do {
                    cleartextName = try getDecryptedFileName(ciphertextName: inflatedName, parentDirId: dirId)
                } catch {
                    // REQ001-C.2.1.2 fail-closed：解密失败=损坏/篡改/错钥匙，抛出不静默跳过（防 deletedIds 误删级联；与 L213/L222 先例统一；DEF-027 方向对齐）
                    Logger.shared.error(.sync, "Refusing to list: unauthentic inflated ciphertext name \(inflatedName) in dirId \(dirIdString(from: dirId)): \(error)")
                    throw CryptomatorError.corruptedVault
                }

                if subResources.contains(where: { $0.displayName.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "dir.c9r" }) {
                    // 是目录
                    let childDirIdStr: String
                    do { childDirIdStr = try await readCurrentDirectoryIdForListing(wrapperPath: itemDirPath) }
                    catch {
                        removeCachedDirId(for: itemDirPath)
                        if error is CancellationError || StorageError.isTransientOrRateLimitedError(error) { throw error }
                        Logger.shared.warning(.sync, "Skipping unreadable or missing directory pointer in shortened dir \(itemDirPath): \(error)")
                        complete = false
                        continue
                    }
                    
                    let item = VirtualFileItem(
                        id: childDirIdStr,
                        name: cleartextName,
                        isDirectory: true,
                        size: 0,
                        modifiedAt: resource.lastModified ?? Date(),
                        parentId: parentIdStr,
                        syncStatus: .synced,
                        localPath: nil,
                        remotePath: itemDirPath
                    )
                    // DEF-152 R-4a：目录型 .c9s 同名去重，取 dir.c9r/resource mtime 较新者。
                    let dirMtime = subResources.first(where: {
                        $0.displayName.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "dir.c9r"
                    })?.lastModified ?? resource.lastModified ?? Date()
                    recordDeflated(item, cleartextName: cleartextName, mtime: dirMtime)
                } else if let contentsRes = subResources.first(where: { $0.displayName.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == "contents.c9r" }) {
                    // 是文件
                    let totalLen = Int(contentsRes.contentLength)
                    let cleartextSize: Int
                    if totalLen >= cryptor.fileHeaderSize {
                        // DEF-027 子项3：尺寸回落补 warning 日志使损坏可观测（值=0 行为不变，不抛错不连锁）。
                        // inflatedName 为密文态（name.c9s 解出的加密名），零机密泄露。
                        do {
                            cleartextSize = try cryptor.calculateCleartextSize(totalLen - cryptor.fileHeaderSize)
                        } catch {
                            Logger.shared.warning(.sync, "Cleartext size calc failed for \(inflatedName) (cipherLen=\(totalLen)): \(error); falling back to 0")
                            cleartextSize = 0
                        }
                    } else {
                        cleartextSize = 0
                    }
                    
                    let item = VirtualFileItem(
                        id: "file_\(inflatedName)",
                        name: cleartextName,
                        isDirectory: false,
                        size: Int64(cleartextSize),
                        modifiedAt: contentsRes.lastModified ?? resource.lastModified ?? Date(),
                        parentId: parentIdStr,
                        syncStatus: .synced,
                        localPath: nil,
                        remotePath: "\(itemDirPath)/contents.c9r",
                        etag: contentsRes.etag
                    )
                    // DEF-152 R-4a：文件型 .c9s 同名去重，取 contents.c9r mtime 较新者（孤儿对=旧内容目录被跳过）。
                    recordDeflated(item, cleartextName: cleartextName,
                                   mtime: contentsRes.lastModified ?? resource.lastModified ?? Date())
                } else {
                    complete = false
                }
            }
        }

        // DEF-152 R-4a：刷入去重后的 .c9s 条目（同名孤儿对仅保留较新者）。
        items.append(contentsOf: deflatedByName.values.map { $0.item })

        return DirectoryPresentationListing(items: items, isComplete: complete)
    }

    public func createDirectory(name: String, parentDirId: Data, directoryId: String? = nil) async throws -> VirtualFileItem {
        let newDirIdData = (directoryId ?? UUID().uuidString).data(using: .utf8)!
        let newDirIdStr = dirIdString(from: newDirIdData)
        let parentIdStr = dirIdString(from: parentDirId)
        
        let (folderC9rPath, isShortened, encName, shortenedDirPath) = try getDirectoryRemotePath(name: name, parentDirId: parentDirId)
        let parentDirPath = try getDirPath(dirId: parentDirId)
        
        if (try? await storageClient.exists(path: parentDirPath)) != true {
            try await storageClient.createDirectory(path: parentDirPath)
        }
        
        // A replay of an offline mkdir retains its original directory identity.
        // Never replace an existing pointer with a newly generated UUID.
        let pointerPath = "\(folderC9rPath)/dir.c9r"
        if try await storageClient.exists(path: pointerPath) {
            let pointerURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: pointerURL) }
            try await storageClient.downloadFile(path: pointerPath, to: pointerURL) { _ in }
            let existingId = dirIdDataTrimmingNewlines(try Data(contentsOf: pointerURL))
            guard directoryId != nil, existingId == newDirIdData else {
                throw StorageError.serverError(statusCode: 409, message: "A directory with this name already exists")
            }
            // A previous attempt may have committed the pointer but not the content directory.
            try await storageClient.createDirectory(path: getDirPath(dirId: existingId))
            return VirtualFileItem(id: newDirIdStr, name: name, isDirectory: true, size: 0, modifiedAt: Date(), parentId: parentIdStr, remotePath: folderC9rPath)
        }
        // 1. Create content directory on remote storage FIRST, before publishing pointer!
        let actualDirPath = try getDirPath(dirId: newDirIdData)
        try await storageClient.createDirectory(path: actualDirPath)
        
        // Backup the directory’s own ID, as Cryptomator DirectoryIdBackup does.
        let tempIdURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let ciphertextDirIdURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {
            try? FileManager.default.removeItem(at: tempIdURL)
            try? FileManager.default.removeItem(at: ciphertextDirIdURL)
        }
        if (try? newDirIdData.write(to: tempIdURL)) != nil {
            if (try? await cryptor.encryptContent(from: tempIdURL, to: ciphertextDirIdURL)) != nil {
                _ = try? await storageClient.uploadFile(localURL: ciphertextDirIdURL, to: "\(actualDirPath)/dirid.c9r", mode: .createIfAbsent) { _ in }
            }
        }

        try Task.checkCancellation()
        // 2. Ensure folder c9r entry exists
        try await storageClient.createDirectory(path: folderC9rPath)
        
        // 3. If shortened name, write name.c9s
        if isShortened, let sDir = shortenedDirPath {
            if (try? await storageClient.exists(path: sDir)) != true {
                try await storageClient.createDirectory(path: sDir)
            }
            let tempNameURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: tempNameURL) }
            if let encData = encName.data(using: .utf8) {
                try encData.write(to: tempNameURL)
                do {
                    _ = try await storageClient.uploadFile(localURL: tempNameURL, to: "\(sDir)/name.c9s", mode: .createIfAbsent) { _ in }
                } catch {
                    // G-6 (REQ001-B.1.2/AD-57 R-1a) 仿 L476 uploadFile name.c9s 幂等吸收：412→下载既有 name.c9s 比对字节，一致继续；不一致抛 409。
                    // DEF-027 子项1：原 L388 `_ = try?` 吞错致 name.c9s 缺失 → L239 读侧 corruptedVault 连锁（整目录列举失败）+
                    // Scenario B（dir.c9r 指针已提交后重试不可自愈）。非 412 错误抛出阻断 L397 指针提交，杜绝不可逆半成品。
                    // L239 读侧 fail-closed 不动（T-11a 钉现状，REQ001-C.2.1.2）。
                    guard (error as? StorageError)?.isPreconditionFailure == true else { throw error }
                    let nameCheckURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: nameCheckURL) }
                    guard (try? await storageClient.downloadFile(path: "\(sDir)/name.c9s", to: nameCheckURL) { _ in }) != nil,
                          let existing = try? Data(contentsOf: nameCheckURL), existing == encData else {
                        throw StorageError.serverError(statusCode: 409, message: "name.c9s 已存在且内容不一致")
                    }
                }
            }
        }
        
        // 4. Atomically commit pointer dir.c9r with createIfAbsent
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try newDirIdData.write(to: tempURL)
        do {
            try await storageClient.uploadFile(localURL: tempURL, to: pointerPath, mode: .createIfAbsent) { _ in }
        } catch {
            if (error as? StorageError)?.isPreconditionFailure == true {
                let pointerCheckURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: pointerCheckURL) }
                if (try? await storageClient.downloadFile(path: pointerPath, to: pointerCheckURL) { _ in }) != nil,
                   let existingId = (try? Data(contentsOf: pointerCheckURL)).map({ dirIdDataTrimmingNewlines($0) }),
                   directoryId != nil, existingId == newDirIdData {
                    setCachedDirId(newDirIdStr, for: folderC9rPath)
                    return VirtualFileItem(id: newDirIdStr, name: name, isDirectory: true, size: 0, modifiedAt: Date(), parentId: parentIdStr, remotePath: folderC9rPath)
                }
                throw StorageError.serverError(statusCode: 409, message: "A directory with this name already exists")
            }
            throw error
        }
        
        setCachedDirId(newDirIdStr, for: folderC9rPath)

        // DEF-220（AD-185 R-4b）：写新 28 字符 .c9s 成功后，检出并清理同父目录旧无 `=` padding 的
        // 27 字符 .c9s 孤儿（条件 DELETE + 墓碑）。失败不阻断主流程（清理失败≠写失败）。
        if isShortened {
            let deflatedBase = sha1Base64Url(encName)
            await cleanupLegacyUnpaddedC9sOrphan(
                deflatedBase: deflatedBase, parentDirPath: parentDirPath,
                objectId: newDirIdStr, cleartextName: name)
        }

        return VirtualFileItem(
            id: newDirIdStr,
            name: name,
            isDirectory: true,
            size: 0,
            modifiedAt: Date(),
            parentId: parentIdStr,
            syncStatus: .synced,
            localPath: nil,
            remotePath: folderC9rPath
        )
    }

    /// Read-only, strong-revision proof used to distinguish a rejected rename
    /// from an indeterminate move without using the directory cache.
    public func verifyDirectoryEntryIdentity(remotePath: String, directoryId: String) async throws -> Bool {
        let pointer = remotePath + "/dir.c9r"
        guard let resource = try await storageClient.currentResource(path: pointer),
              !resource.isDirectory, resource.contentLength <= 64,
              let revision = ContentRevision.canonicalStrongETag(resource.etag) else { return false }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let delivered = try await storageClient.downloadFile(path: pointer, to: temp,
            expectedETag: revision, maximumBytes: 64) { _ in }
        guard ContentRevision.sameStrongETag(delivered, revision) else { return false }
        return dirIdDataTrimmingNewlines(try Data(contentsOf: temp)) == dirIdData(from: directoryId)
    }

    /// Only for backends that persist a source plan before any mutation.
    /// An abandoned pre-plan move can be reconciled without touching cloud
    /// data. Unknown connection state or any active plan fails closed.
    public func verifyUnchangedDirectoryWithoutMovePlan(remotePath: String, directoryId: String) async throws -> Bool {
        guard basePath != "/" else { return false }
        let source = remotePath + "/dir.c9r"
        if !storageClient.supportsSourceScopedDirectoryMovePlan {
            return try await storageClient.verifyAbandonedDirectoryPointer(path: source, directoryID: dirIdData(from: directoryId))
        }
        let parent = (basePath as NSString).deletingLastPathComponent
        let external = (parent == "/" ? "" : parent) + "/.clouddrive-transactions"
        let lock = external + "/" + ContentRevision.digest(basePath) + "/dir-move-" + ContentRevision.digest(source)
        guard try await storageClient.currentResource(path: lock) == nil,
              try await verifyDirectoryEntryIdentity(remotePath: remotePath, directoryId: directoryId),
              try await storageClient.currentResource(path: lock) == nil else { return false }
        return try await verifyDirectoryEntryIdentity(remotePath: remotePath, directoryId: directoryId)
    }

    /// Cryptomator directories are links into a flattened content namespace.
    /// Move only the pinned dir.c9r pointer; the content directory, its directory
    /// backup ID, and all descendant ciphertext remain untouched.
    public func moveDirectoryEntry(directoryId: String, oldName: String, oldParentId: String,
                                   oldRemotePath: String, newName: String, newParentId: String) async throws -> VirtualFileItem {
        let id = dirIdData(from: directoryId)
        guard !id.isEmpty, id.count <= 36, newParentId != directoryId else { throw StorageError.invalidOperation }
        let old = try getDirectoryRemotePath(name: oldName, parentDirId: dirIdData(from: oldParentId))
        let target = try getDirectoryRemotePath(name: newName, parentDirId: dirIdData(from: newParentId))
        guard old.remotePath == oldRemotePath else {
            throw StorageError.serverError(statusCode: 412, message: "Directory source name or parent no longer matches")
        }
        let source = oldRemotePath + "/dir.c9r", destination = target.remotePath + "/dir.c9r"
        if source == destination {
            return VirtualFileItem(id: directoryId, name: newName, isDirectory: true, size: 0,
                                   modifiedAt: Date(), parentId: newParentId, remotePath: target.remotePath)
        }
        // Stable, source-scoped transaction paths are *outside* the vault. The
        // existing VFS row plus exact target pointer allows an interrupted
        // migration to finish without reissuing a stale conditional move.
        guard basePath != "/" else {
            throw StorageError.notSupported("Directory pointer migration requires an isolated external transaction namespace")
        }
        let parent = (basePath as NSString).deletingLastPathComponent
        let external = (parent == "/" ? "" : parent) + "/.clouddrive-transactions"
        func hex(_ value: String) -> String {
            CryptoKit.SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
        }
        let transactionRoot = external + "/" + hex(basePath)
        let lock = transactionRoot + "/dir-move-" + hex(source)
        let stage = transactionRoot + "/dir-empty-" + hex(source + "|" + directoryId + "|" + destination)
        func smallObject(_ path: String, maximum: Int64) async throws -> (Data, String)? {
            let observed: StorageResource?
            do {
                observed = try await storageClient.currentResource(path: path)
            } catch StorageError.notFound {
                // Some drivers implement exact lookup via listing the parent.
                // Before the destination wrapper exists, listing it throws
                // notFound instead of returning nil. Prove the wrapper itself
                // is absent in its existing parent; never turn a failed query
                // of an existing wrapper into permission to write or clean up.
                let wrapper = (path as NSString).deletingLastPathComponent
                guard !wrapper.isEmpty, wrapper != "/",
                      try await storageClient.currentResource(path: wrapper) == nil else {
                    throw StorageError.notFound
                }
                observed = nil
            }
            guard let resource = observed else { return nil }
            guard !resource.isDirectory, resource.contentLength >= 0, resource.contentLength <= maximum,
                  let revision = ContentRevision.canonicalStrongETag(resource.etag) else {
                throw StorageError.serverError(statusCode: 412, message: "Directory entry lacks a strong revision")
            }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temp) }
            let delivered = try await storageClient.downloadFile(path: path, to: temp, expectedETag: revision,
                                                                  maximumBytes: maximum) { _ in }
            guard ContentRevision.sameStrongETag(delivered, revision) else {
                throw StorageError.serverError(statusCode: 412, message: "Directory entry revision changed")
            }
            let bytes = try Data(contentsOf: temp)
            guard Int64(bytes.count) == resource.contentLength else { throw StorageError.invalidOperation }
            return (bytes, revision)
        }
        let numberOfNameBytes: Int64 = 8192
        let initialSource = try await smallObject(source, maximum: 64)
        let initialDestination = try await smallObject(destination, maximum: 64)
        if let initialSource, dirIdDataTrimmingNewlines(initialSource.0) != id {
            throw StorageError.serverError(statusCode: 412, message: "Directory source identity changed")
        }
        if let initialDestination, dirIdDataTrimmingNewlines(initialDestination.0) != id {
            throw StorageError.serverError(statusCode: 412, message: "Directory destination already belongs to another object")
        }
        guard initialSource != nil || initialDestination != nil else { throw StorageError.notFound }
        let oldNamePath = oldRemotePath + "/name.c9s"
        let targetNamePath = target.remotePath + "/name.c9s"
        let sourceName = old.isShortened ? try await smallObject(oldNamePath, maximum: numberOfNameBytes) : nil
        if let sourceName, sourceName.0 != Data(old.encName.utf8) {
            throw StorageError.serverError(statusCode: 412, message: "Directory source shortened name changed")
        }
        if old.isShortened && initialSource != nil && sourceName == nil {
            throw StorageError.serverError(statusCode: 412, message: "Directory source shortened name missing")
        }
        if try await storageClient.exists(path: oldRemotePath) {
            let names = Set(try await storageClient.listDirectoryMetadata(path: oldRemotePath).map(\.displayName))
            let permitted: Set<String> = old.isShortened ? ["dir.c9r", "name.c9s"] : ["dir.c9r"]
            guard names.isSubset(of: permitted) else {
                throw StorageError.indeterminateMutation("Unexpected source directory entry contents; retained")
            }
        }
        // Never create a nonexistent target parent content directory by mistake.
        let targetParent = try getDirPath(dirId: dirIdData(from: newParentId))
        guard try await storageClient.exists(path: targetParent),
              try await storageClient.exists(path: getDirPath(dirId: id)) else {
            throw StorageError.serverError(statusCode: 412, message: "Directory content or target parent missing")
        }
        // Reserve a source-scoped plan before creating a target wrapper; a
        // concurrent incompatible S3 move then leaves no orphan target entry.
        if let initialSource {
            try await storageClient.prepareDirectoryPointerMove(from: source, to: destination,
                expectedETag: initialSource.1, transactionPath: lock)
        }
        if try await storageClient.exists(path: target.remotePath) {
            let names = Set(try await storageClient.listDirectoryMetadata(path: target.remotePath).map(\.displayName))
            let permitted: Set<String> = target.isShortened ? ["dir.c9r", "name.c9s"] : ["dir.c9r"]
            guard names.isSubset(of: permitted) else {
                throw StorageError.serverError(statusCode: 412, message: "Directory target contains unrelated entries")
            }
        } else {
            try await storageClient.createDirectory(path: target.remotePath)
        }
        if target.isShortened {
            let bytes = Data(target.encName.utf8)
            if let existing = try await smallObject(targetNamePath, maximum: numberOfNameBytes) {
                guard existing.0 == bytes else { throw StorageError.serverError(statusCode: 412, message: "Directory target shortened name conflict") }
            } else {
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: temp) }
                try bytes.write(to: temp)
                do { _ = try await storageClient.uploadFile(localURL: temp, to: targetNamePath, mode: .createIfAbsent) { _ in } }
                catch let error as StorageError where error.isPreconditionFailure {
                    guard try await smallObject(targetNamePath, maximum: numberOfNameBytes)?.0 == bytes else { throw error }
                }
            }
        }
        if let initialSource {
            // Atomic pointer MOVE for WebDAV and native filesystems, and a
            // leased conditional copy/delete for object storage.
            try await storageClient.moveDirectoryPointer(from: source, to: destination,
                                                         expectedETag: initialSource.1, transactionPath: lock)
        }
        guard try await smallObject(source, maximum: 64) == nil,
              let confirmed = try await smallObject(destination, maximum: 64),
              dirIdDataTrimmingNewlines(confirmed.0) == id else {
            throw StorageError.indeterminateMutation("Directory pointer move could not be confirmed")
        }
        // Keep the content folder untouched. Remove only the verified old name
        // sidecar and the empty wrapper; a concurrent new entry is never deleted.
        if let sourceName {
            try await storageClient.delete(path: oldNamePath, expectedETag: sourceName.1)
        }
        try await storageClient.removeEmptyDirectory(path: oldRemotePath, stagingPath: stage)
        try await storageClient.finishDirectoryPointerMove(from: source, to: destination, transactionPath: lock)
        removeCachedDirId(for: oldRemotePath)
        setCachedDirId(directoryId, for: target.remotePath)
        return VirtualFileItem(id: directoryId, name: newName, isDirectory: true, size: 0,
                               modifiedAt: Date(), parentId: newParentId, remotePath: target.remotePath)
    }

    public func uploadFile(localURL: URL, name: String, parentDirId: Data, expectedETag: String? = nil) async throws -> VirtualFileItem {
        let mode: StorageWriteMode = expectedETag != nil ? .replace(expectedETag: expectedETag!) : .createIfAbsent
        return try await uploadFile(localURL: localURL, name: name, parentDirId: parentDirId, mode: mode)
    }

    public func uploadFile(localURL: URL, name: String, parentDirId: Data, mode: StorageWriteMode, progress: ((Double) -> Void)? = nil) async throws -> VirtualFileItem {
        let (fileC9rPath, isShortened, encName, shortenedDirPath) = try getFileRemotePath(name: name, parentDirId: parentDirId)
        let parentDirPath = try getDirPath(dirId: parentDirId)
        let attrs = (try? FileManager.default.attributesOfItem(atPath: localURL.path)) ?? [:]
        let fileSize = attrs[.size] as? Int64 ?? 0
        let modDate = attrs[.modificationDate] as? Date ?? Date()

        let tempDir = FileManager.default.temporaryDirectory
        let freeSpace = DiskSpaceHelper.currentDiskSpace(at: tempDir).availableBytes
        let requiredSpace = fileSize + 50 * 1024 * 1024
        if fileSize > 50 * 1024 * 1024 && freeSpace < requiredSpace {
            throw StorageError.serverError(statusCode: 507, message: "本地磁盘空间不足，无法暂存加密文件 (需 \(requiredSpace / 1024 / 1024)MB，剩余 \(freeSpace / 1024 / 1024)MB)")
        }

        let ciphertextURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: ciphertextURL) }
        
        try await cryptor.encryptContent(from: localURL, to: ciphertextURL)
        try Task.checkCancellation()
        
        if isShortened, let sDir = shortenedDirPath {
            if (try? await storageClient.exists(path: sDir)) != true {
                try await storageClient.createDirectory(path: sDir)
            }
            let tempNameURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: tempNameURL) }
            if let encData = encName.data(using: .utf8) {
                try encData.write(to: tempNameURL)
                do {
                    _ = try await storageClient.uploadFile(localURL: tempNameURL, to: "\(sDir)/name.c9s", mode: .createIfAbsent) { _ in }
                } catch {
                    // G-6 (REQ001-B.1.2/AD-57 R-1a) 仿 L369-384 dir.c9r 幂等吸收：412→下载 name.c9s 比对字节，一致继续；不一致抛 409。
                    guard (error as? StorageError)?.isPreconditionFailure == true else { throw error }
                    let nameCheckURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                    defer { try? FileManager.default.removeItem(at: nameCheckURL) }
                    guard (try? await storageClient.downloadFile(path: "\(sDir)/name.c9s", to: nameCheckURL) { _ in }) != nil,
                          let existing = try? Data(contentsOf: nameCheckURL), existing == encData else {
                        throw StorageError.serverError(statusCode: 409, message: "name.c9s 已存在且内容不一致")
                    }
                }
            }
        } else {
            if (try? await storageClient.exists(path: parentDirPath)) != true {
                try await storageClient.createDirectory(path: parentDirPath)
            }
        }
        
        let committedETag: String?
        do {
            let returned = try await storageClient.uploadFile(localURL: ciphertextURL, to: fileC9rPath, mode: mode) { p in progress?(p) }
            let hasStrongRevision = ContentRevision.canonicalStrongETag(returned) != nil
            let settled = hasStrongRevision ? nil : try await settledUploadRevision(ciphertextURL: ciphertextURL, remotePath: fileC9rPath)
            committedETag = settled ?? returned
        } catch {
            let attempt = error as? StorageUploadAttemptError
            let underlying = attempt?.underlying ?? error
            // A definitive response is never replaced by concurrent cancellation.
            if StorageContentVerification.isDefinitiveUploadRejection(underlying) { throw underlying }
            // Re-encryption uses fresh random nonces, so compare decrypted bytes,
            // not freshly generated ciphertext or only file metadata.
            if StorageContentVerification.mayHaveCommitted(underlying),
               let verified = try? await verifiedCleartextRevision(localURL: localURL, remotePath: fileC9rPath) {
                do { try Task.checkCancellation() }
                catch { throw StorageUploadAttemptError(underlying: error) }
                committedETag = verified
                progress?(1)
            } else if attempt != nil {
                throw error
            } else {
                // This call is the actual ciphertext content PUT. Local filename
                // encryption, disk-space checks and cleartext encryption above
                // remain ordinary pre-attempt failures and are never wrapped.
                throw StorageUploadAttemptError(underlying: underlying)
            }
        }
        
        let cachePrefix = "\(fileC9rPath.utf8.count):\(fileC9rPath)"
        headerCacheLock.withLock {
            headerCache = headerCache.filter { !$0.key.hasPrefix(cachePrefix) && $0.key != fileC9rPath }
        }

        // DEF-220（AD-185 R-4b）：写新 28 字符 .c9s 成功后，检出并清理同父目录旧无 `=` padding 的
        // 27 字符 .c9s 孤儿（条件 DELETE + 墓碑）。失败不阻断主流程（清理失败≠写失败）。
        if isShortened {
            let deflatedBase = sha1Base64Url(encName)
            await cleanupLegacyUnpaddedC9sOrphan(
                deflatedBase: deflatedBase, parentDirPath: parentDirPath,
                objectId: "file_\(encName)", cleartextName: name)
        }

        let parentIdStr = dirIdString(from: parentDirId)
        
        return VirtualFileItem(
            id: "file_\(encName)",
            name: name,
            isDirectory: false,
            size: fileSize,
            modifiedAt: modDate,
            parentId: parentIdStr,
            syncStatus: .synced,
            localPath: nil,
            remotePath: fileC9rPath,
            etag: committedETag
        )
    }

    /// Strong revision of a ciphertext the server just accepted without one. Later
    /// edits, moves and deletions are refused without it. Every encryption draws a
    /// fresh random header, so an equal header and size under that revision identify
    /// this very upload without downloading its content again. Nil means unproven;
    /// only cancellation throws, because the upload itself has already committed.
    private func settledUploadRevision(ciphertextURL: URL, remotePath: String) async throws -> String? {
        guard storageClient.requiresETagForUpdate, storageClient.capabilities.supportsRandomAccessDownload else { return nil }
        do {
            guard let settled = try await storageClient.settledStrongRevision(path: remotePath),
                  settled.resource.contentLength == Int64(try ciphertextURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1) else { return nil }
            let handle = try FileHandle(forReadingFrom: ciphertextURL)
            defer { try? handle.close() }
            guard let header = try handle.read(upToCount: cryptor.fileHeaderSize), header.count == cryptor.fileHeaderSize else { return nil }
            let remoteHeader = try await storageClient.downloadRange(path: remotePath, range: 0...Int64(header.count - 1),
                                                                     expectedETag: settled.revision)
            return remoteHeader == header ? settled.revision : nil
        } catch {
            try Task.checkCancellation()
            Logger.shared.warning(.sync, "Uploaded revision could not be settled: \(error)")
            return nil
        }
    }

    /// Re-prove an accepted encrypted upload without encrypting another candidate.
    /// Fresh nonces make ciphertext comparison invalid, so the pinned remote ciphertext
    /// is decrypted and every cleartext byte is compared before a replacement is built.
    public func verifyUploadForSync(
        localURL: URL,
        name: String,
        parentDirId: Data,
        acceptedSize: Int64,
        acceptedModifiedAt: Date
    ) async throws -> VirtualFileItem? {
        let (fileC9rPath, _, encName, _) = try getFileRemotePath(name: name, parentDirId: parentDirId)
        guard let provenETag = try await verifiedCleartextRevision(
            localURL: localURL,
            remotePath: fileC9rPath,
            acceptedSize: acceptedSize
        ) else { return nil }
        return VirtualFileItem(
            id: "file_\(encName)",
            name: name,
            isDirectory: false,
            size: acceptedSize,
            modifiedAt: acceptedModifiedAt,
            parentId: dirIdString(from: parentDirId),
            syncStatus: .synced,
            localPath: nil,
            remotePath: fileC9rPath,
            etag: provenETag
        )
    }

    /// DEF-220（AD-185 R-4b 写侧清理）：检出并条件删除同父目录下旧无 `=` padding 的 27 字符 .c9s 孤儿目录。
    ///
    /// 背景：DEF-152 读侧已保留 `=` padding（28 字符 base64Url）对齐官方 cryptofs，但历史本地写入的
    /// 27 字符无 padding 形态可能残留为孤儿目录（同一 name.c9s 明文名→两个 .c9s 目录）。本方法在写新
    /// 28 字符 .c9s 成功后调用，消双孤儿。
    ///
    /// 红线（sync-spec §1.4 / 任务约束）：
    /// - DELETE 带条件——currentResource 列父目录命中旧形态即「基线存在性确认」，命中条目的强 ETag
    ///   走 If-Match（collectionDeletionETag 归一）；无强 ETag 时以命中本身为基线兜底，绝不盲删。
    /// - 412 Precondition Failed → 旧目录被他人改动，放弃清理留痕（不重试不覆盖）。
    /// - 任何失败均不阻断主流程（清理失败≠写失败），Logger.error 留痕。
    ///
    /// 墓碑（spec §1.5/§5 O-07）：远端 DELETE 成功后经 `legacyPaddingCleanupTombstoneHook` 写
    /// sync_tombstones 最小防复活元数据。Hook nil 时 fail-open（墓碑下轮 reconciliation 补建）。
    private func cleanupLegacyUnpaddedC9sOrphan(
        deflatedBase: String,
        parentDirPath: String,
        objectId: String,
        cleartextName: String
    ) async {
        // 旧形态 = 新 28 字符 base64Url 剥 `=` padding → 27 字符（DEF-152 修复前本地写入产物）
        let legacyBase = deflatedBase.replacingOccurrences(of: "=", with: "")
        guard legacyBase != deflatedBase else { return }
        let legacyDirPath = "\(parentDirPath)/\(legacyBase).c9s"

        // 检出 + 取条件 ETag：currentResource 列父目录命中旧形态即「基线存在性确认」。
        let resource: StorageResource?
        do {
            resource = try await storageClient.currentResource(path: legacyDirPath)
        } catch {
            Logger.shared.error(.sync, "DEF-220 legacy .c9s orphan discovery failed (non-blocking): objectId=\(objectId) \(error.localizedDescription)")
            return
        }
        guard let legacy = resource else { return }  // 无旧孤儿，无需清理

        // 条件 DELETE：强 ETag→If-Match（412 可能）；无强 ETag→基线存在性已确认（nil ETag）。
        let revision = StorageContentVerification.collectionDeletionETag(legacy.etag)
        do {
            try await storageClient.delete(path: legacyDirPath, expectedETag: revision)
        } catch {
            if (error as? StorageError)?.isPreconditionFailure == true {
                Logger.shared.error(.sync, "DEF-220 legacy .c9s orphan DELETE returned 412 (directory changed remotely; cleanup skipped): objectId=\(objectId)")
            } else {
                Logger.shared.error(.sync, "DEF-220 legacy .c9s orphan DELETE failed (non-blocking): objectId=\(objectId) \(error.localizedDescription)")
            }
            return
        }

        // 远端 DELETE 成功 → 墓碑最小防复活元数据（O-07：remote_confirmed=true，无恢复副本）。
        if let hook = legacyPaddingCleanupTombstoneHook {
            hook(objectId, cleartextName, legacyDirPath, true)
        }
        headerCacheLock.withLock { _ = headerCache.removeValue(forKey: legacyDirPath) }
        removeCachedDirId(for: legacyDirPath)
        Logger.shared.info(.sync, "DEF-220 legacy .c9s orphan cleanup complete: objectId=\(objectId)")
    }
    

    private func verifiedCleartextRevision(localURL: URL, remotePath: String, acceptedSize: Int64? = nil) async throws -> String? {
        guard let resource = try await storageClient.currentResource(path: remotePath), !resource.isDirectory,
              let rawETag = resource.etag,
              let etag = try? StorageContentVerification.mutationETag(rawETag, required: true) else { return nil }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("cleartext-verify-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let localSize = try localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
        guard localSize >= 0, Int64(localSize) < Int64.max / 2 else { return nil }
        if let acceptedSize {
            guard acceptedSize >= 0, Int64(localSize) == acceptedSize else { return nil }
        }
        let cleartextSize = acceptedSize ?? Int64(localSize)
        let expectedCipherSize = CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: cleartextSize)
        guard resource.contentLength == expectedCipherSize else { return nil }
        let delivered = try await downloadFile(remotePath: remotePath, to: temporary, expectedETag: etag, maximumCiphertextBytes: expectedCipherSize)
        guard delivered == etag, try StorageContentVerification.identical(localURL, temporary) else { return nil }
        try Task.checkCancellation()
        return etag
    }

    /// Acknowledged MOVE fallback: validate an exact persisted upload's
    /// cleartext hash on a strong, bounded target snapshot, not an opaque tag.
    public func verifyCleartextDigest(remotePath:String,expectedETag:String,cleartextSize:Int64,sha256:String) async throws -> Bool {
        guard cleartextSize>=0,cleartextSize<Int64.max/2,sha256.count==64,
              sha256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
              let tag=ContentRevision.canonicalStrongETag(expectedETag),let resource=try await storageClient.currentResource(path:remotePath),
              !resource.isDirectory,ContentRevision.sameStrongETag(resource.etag,tag) else {return false}
        let expectedCipherSize=CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize:cleartextSize)
        guard resource.contentLength==expectedCipherSize else {return false}
        let temporary=FileManager.default.temporaryDirectory.appendingPathComponent("move-cleartext-proof-"+UUID().uuidString,isDirectory:true)
        try FileManager.default.createDirectory(at:temporary,withIntermediateDirectories:false,attributes:[.posixPermissions:0o700])
        defer {try? FileManager.default.removeItem(at:temporary)}
        let output=temporary.appendingPathComponent("payload")
        let delivered=try await downloadFile(remotePath:remotePath,to:output,expectedETag:tag,maximumCiphertextBytes:expectedCipherSize)
        guard ContentRevision.sameStrongETag(delivered,tag),let size=try output.resourceValues(forKeys:[.fileSizeKey]).fileSize,Int64(size)==cleartextSize else {return false}
        let handle=try FileHandle(forReadingFrom:output);defer {try? handle.close()}
        var hasher=SHA256()
        while true {
            try Task.checkCancellation()
            let data=try handle.read(upToCount:256*1024) ?? Data();if data.isEmpty {break};hasher.update(data:data)
        }
        return hasher.finalize().map{String(format:"%02x",$0)}.joined()==sha256
    }

    @discardableResult
    public func downloadFile(remotePath: String, to localURL: URL, expectedETag: String? = nil, maximumCiphertextBytes: Int64? = nil, progress: ((Double) -> Void)? = nil) async throws -> String? {
        let ciphertextURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: ciphertextURL) }
        
        let downloadedETag: String?
        if let maximumCiphertextBytes {
            downloadedETag = try await storageClient.downloadFile(path: remotePath, to: ciphertextURL, expectedETag: expectedETag, maximumBytes: maximumCiphertextBytes) { progress?($0 * 0.9) }
        } else {
            downloadedETag = try await storageClient.downloadFile(path: remotePath, to: ciphertextURL, expectedETag: expectedETag) { progress?($0 * 0.9) }
        }
        
        let parentDir = localURL.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: parentDir.path) {
            try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        }
        
        let cipherAttrs = (try? FileManager.default.attributesOfItem(atPath: ciphertextURL.path)) ?? [:]
        let cipherSize = cipherAttrs[.size] as? Int ?? 0
        // DEF-027 子项4：魔法数 68 → cryptor.fileHeaderSize（与 L213/L301 同源，Int 类型匹配，零行为变化）。
        guard cipherSize >= cryptor.fileHeaderSize else {
            throw CryptomatorError.corruptedVault
        }
        
        let cleartextStagedURL = parentDir.appendingPathComponent(".clouddrive-decrypt-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: cleartextStagedURL) }
        try await cryptor.decryptContent(from: ciphertextURL, to: cleartextStagedURL)
        try Task.checkCancellation()
        if FileManager.default.fileExists(atPath: localURL.path) {
            _ = try FileManager.default.replaceItemAt(localURL, withItemAt: cleartextStagedURL)
        } else {
            try FileManager.default.moveItem(at: cleartextStagedURL, to: localURL)
        }
        progress?(1.0)
        return downloadedETag
    }

    /// 32KB 分块随机解密与局部 Range 读取
    public func readCleartextRange(
        remotePath: String,
        cleartextRange: ClosedRange<Int64>,
        totalCiphertextSize: Int64? = nil,
        expectedETag: String? = nil
    ) async throws -> Data {
        guard scheme == .sivGcm else {
            throw StorageError.notSupported("Encrypted range reads require SIV_GCM cipher scheme")
        }
        guard cleartextRange.lowerBound >= 0, cleartextRange.upperBound < Int64.max / 2,
              cleartextRange.upperBound - cleartextRange.lowerBound < 16 * 1024 * 1024 else {
            throw StorageError.notSupported("Invalid or oversized cleartext range")
        }
        let revision: String?
        let snapshotSize: Int64?
        let cacheKey: String
        if storageClient.requiresETagForUpdate && storageClient.capabilities.supportsRandomAccessDownload {
            guard let resource = try await storageClient.currentResource(path: remotePath), !resource.isDirectory,
                  let etag = resource.etag, etag.hasPrefix("\""), etag.hasSuffix("\""), !etag.hasPrefix("W/") else {
                throw StorageError.notSupported("Encrypted range reads require a strong remote revision")
            }
            if let expectedETag, expectedETag != etag { throw StorageError.serverError(statusCode: 412, message: "Requested content revision is no longer current") }
            revision = etag
            snapshotSize = resource.contentLength
            cacheKey = "\(remotePath.utf8.count):\(remotePath)\(etag)"
        } else {
            // A provider without conditional reads cannot safely assemble two GETs.
            let snapshot = FileManager.default.temporaryDirectory.appendingPathComponent("cipher-range-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: snapshot) }
            let delivered = try await storageClient.downloadFile(path: remotePath, to: snapshot, expectedETag: expectedETag) { _ in }
            if let expectedETag, delivered != expectedETag { throw StorageError.serverError(statusCode: 412, message: "Requested content revision could not be verified") }
            let handle = try FileHandle(forReadingFrom: snapshot)
            defer { try? handle.close() }
            let headerData = try handle.read(upToCount: Int(CryptomatorRandomAccess.headerSize)) ?? Data()
            let header = try CryptomatorRandomAccess.decryptHeader(headerData: headerData, masterkey: masterkey)
            let size = try snapshot.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            return try readSnapshotRange(handle: handle, header: header, range: cleartextRange, ciphertextSize: Int64(size))
        }
        let (startChunk, endChunk) = CryptomatorRandomAccess.chunkRange(forCleartextRange: cleartextRange)
        
        // 1. 获取并解密 68 字节的文件头（优先内存缓存）
        let header: CryptomatorDecryptedHeader
        let cached = headerCacheLock.withLock { headerCache[cacheKey] }
        
        if let cached = cached {
            header = cached
        } else {
            let headerData = try await storageClient.downloadRange(
                path: remotePath,
                range: 0...(CryptomatorRandomAccess.headerSize - 1), expectedETag: revision
            )
            header = try CryptomatorRandomAccess.decryptHeader(headerData: headerData, masterkey: masterkey)
            headerCacheLock.withLock {
                if headerCache.count > 500 { headerCache.removeAll() }
                headerCache[cacheKey] = header
            }
        }
        
        // 2. 一次性通过 HTTP Range 请求下载覆盖从 startChunk 到 endChunk 的所有密文分块
        let cipherRange = CryptomatorRandomAccess.contiguousCiphertextRange(
            startChunk: startChunk,
            endChunk: endChunk,
            totalCiphertextSize: snapshotSize
        )
        let ciphertextData = try await storageClient.downloadRange(path: remotePath, range: cipherRange, expectedETag: revision)
        
        // 3. 逐块解密并提取所需的明文字节切片
        var result = Data()
        let fullChunkCipherSize = Int(CryptomatorRandomAccess.fullCiphertextChunkSize)
        
        for chunkIdx in startChunk...endChunk {
            let offsetInCiphertextData = Int(chunkIdx - startChunk) * fullChunkCipherSize
            guard offsetInCiphertextData < ciphertextData.count else { break }
            let chunkLen = min(fullChunkCipherSize, ciphertextData.count - offsetInCiphertextData)
            let chunkCiphertext = ciphertextData.subdata(in: offsetInCiphertextData..<(offsetInCiphertextData + chunkLen))
            
            let cleartextChunk = try CryptomatorRandomAccess.decryptChunk(
                chunkCiphertext: chunkCiphertext,
                chunkIndex: UInt64(chunkIdx),
                header: header
            )
            
            let chunkPlaintextStart = chunkIdx * CryptomatorRandomAccess.cleartextChunkSize
            let sliceStart = max(0, Int(cleartextRange.lowerBound - chunkPlaintextStart))
            let sliceEnd = min(cleartextChunk.count, Int(cleartextRange.upperBound - chunkPlaintextStart + 1))
            
            if sliceStart < sliceEnd && sliceStart < cleartextChunk.count {
                result.append(cleartextChunk.subdata(in: sliceStart..<sliceEnd))
            }
        }
        
        return result
    }
    

    private func readSnapshotRange(handle: FileHandle, header: CryptomatorDecryptedHeader, range: ClosedRange<Int64>, ciphertextSize: Int64) throws -> Data {
        let (start, end) = CryptomatorRandomAccess.chunkRange(forCleartextRange: range)
        var result = Data()
        for index in start...end {
            try Task.checkCancellation()
            let offset = CryptomatorRandomAccess.headerSize + index * CryptomatorRandomAccess.fullCiphertextChunkSize
            if offset >= ciphertextSize { break }
            try handle.seek(toOffset: UInt64(offset))
            let count = Int(min(CryptomatorRandomAccess.fullCiphertextChunkSize, ciphertextSize - offset))
            let cipher = try handle.read(upToCount: count) ?? Data()
            guard cipher.count == count else { throw StorageError.serverError(statusCode: 502, message: "Incomplete ciphertext snapshot") }
            let plain = try CryptomatorRandomAccess.decryptChunk(chunkCiphertext: cipher, chunkIndex: UInt64(index), header: header)
            let lower = Int(max(0, range.lowerBound - index * CryptomatorRandomAccess.cleartextChunkSize))
            let upper = Int(min(Int64(plain.count), range.upperBound - index * CryptomatorRandomAccess.cleartextChunkSize + 1))
            if lower < upper { result.append(plain.subdata(in: lower..<upper)) }
        }
        return result
    }

    /// Delete one Cryptomator entry.
    ///
    /// A directory entry (`dirIdData != nil`) and a shortened-name entry both
    /// exist remotely as a **non-empty** collection: `<enc>.c9r/` holds `dir.c9r`
    /// (plus `name.c9s` when the name is shortened) and `<sha1>.c9s/` holds
    /// `name.c9s` + `contents.c9r`. RFC 4918 §9.6.1 requires any header sent with
    /// a collection DELETE to apply to *every* member, so a single `If-Match`
    /// DELETE of such an entry is rejected by compliant servers — wsgidav answers
    /// 207 Multi-Status with a 412 child entry (while still deleting the subtree),
    /// Apache answers a hard 412 and deletes nothing — even though the entry
    /// itself is unchanged. Remove the known sidecars with their own strong
    /// revisions, verify nothing else remains, then unlink the empty collection.
    ///
    /// Plain file entries keep the single conditional DELETE. Descendant content
    /// directories under `d/` are reclaimed separately and are never walked here.
    public func deleteItem(remotePath: String, dirIdData: Data?, expectedETag: String? = nil) async throws {
        let physicalParent = (remotePath as NSString).deletingLastPathComponent
        let isShortened = remotePath.hasSuffix("/contents.c9r") && physicalParent.hasSuffix(".c9s")
        let shortenedParent = isShortened ? physicalParent : nil
        let targetPath = shortenedParent ?? remotePath
        if dirIdData != nil {
            try await deleteEntryCollection(targetPath, allowedSidecars: ["dir.c9r", "name.c9s"])
        } else if isShortened {
            // `expectedETag` is the strong revision of `contents.c9r`, not of the
            // enclosing `.c9s` collection; it must never be sent as If-Match
            // against that collection.
            if expectedETag == nil && !storageClient.requiresETagForUpdate {
                // Historical non-versioned local/test adapter contract only.
                // All six standard network protocols require a caller baseline.
                try await deleteEntryCollection(targetPath, allowedSidecars: ["contents.c9r", "name.c9s"])
            } else {
                try await deleteShortenedFile(contentsPath: remotePath, expectedETag: expectedETag)
            }
        } else {
            try await StorageContentVerification.deleteSingleWriterResource(storage: storageClient,
                path: targetPath, expectedETag: expectedETag, isDirectory: false)
        }
        headerCacheLock.withLock {
            headerCache.removeValue(forKey: remotePath)
            if let sp = shortenedParent { headerCache.removeValue(forKey: sp) }
        }
        removeCachedDirId(for: remotePath)
    }

    /// Exact external cleanup location for reconciliation after a potentially
    /// interrupted shortened-file deletion. No unknown stage may be swept by
    /// treating the original content path's absence as a complete receipt.
    public func shortenedDeletionStagePath(contentsPath: String, expectedETag: String?) throws -> String {
        let wrapper = (contentsPath as NSString).deletingLastPathComponent
        guard basePath != "/", contentsPath.hasPrefix(basePath + "/d/"), contentsPath.hasSuffix("/contents.c9r"), wrapper.hasSuffix(".c9s"),
              !contentsPath.split(separator: "/").contains(where: { $0 == ".." || $0 == "." }),
              let revision = ContentRevision.canonicalStrongETag(expectedETag) else {
            throw StorageError.notSupported("Shortened deletion requires an isolated cleanup namespace and accepted revision")
        }
        let parent = (basePath as NSString).deletingLastPathComponent
        return (parent == "/" ? "" : parent) + "/.clouddrive-transactions/" + ContentRevision.digest(basePath)
            + "/short-delete-" + ContentRevision.digest("\(wrapper.utf8.count):\(wrapper)\(revision)")
    }

    private func shortenedEntries(_ wrapper: String) async throws -> [StorageResource]? {
        // An empty S3 prefix listing is not proof that a wrapper exists;
        // FTP 550 alone is not proof it is absent. Resolve the exact wrapper
        // through the backend's authoritative parent/resource mechanism.
        func resource() async throws -> StorageResource? {
            do { return try await storageClient.currentResource(path: wrapper) }
            catch { if deletionTargetIsAbsent(error) { return nil }; throw error }
        }
        guard let entry = try await resource() else { return nil }
        guard entry.isDirectory else {
            throw StorageError.indeterminateMutation("Shortened wrapper path is not a collection")
        }
        do { return try await storageClient.listDirectoryPhysicalMetadata(path: wrapper) }
        catch {
            if deletionTargetIsAbsent(error), try await resource() == nil { return nil }
            throw error
        }
    }
    private func shortenedStageIsAbsent(_ stage: String, knownUnused: Bool) async throws -> Bool {
        try await storageClient.isExternalCleanupStageClear(path: stage, knownUnusedByAcceptedDriver: knownUnused)
    }
    private func validateShortenedDeletionProof(_ proof: ShortenedDeletionProof) throws {
        let wrapper = (proof.contentsPath as NSString).deletingLastPathComponent
        guard proof.wrapperPath == wrapper, proof.namePath == wrapper + "/name.c9s",
              proof.stagePath == (try shortenedDeletionStagePath(contentsPath: proof.contentsPath, expectedETag: proof.contentETag)),
              ContentRevision.canonicalStrongETag(proof.contentETag) == proof.contentETag,
              ContentRevision.canonicalStrongETag(proof.nameETag) == proof.nameETag,
              proof.contentSize >= 0, !proof.nameBytes.isEmpty, proof.nameBytes.count <= 8192,
              let cipher = String(data: proof.nameBytes, encoding: .utf8), cipher.hasSuffix(".c9r"),
              !cipher.contains("/"), !cipher.contains("\0"), !cipher.contains("\n"), !cipher.contains("\r") else {
            throw StorageError.serverError(statusCode: 412, message: "Shortened deletion proof is not the accepted wrapper layout")
        }
        let digest = sha1Base64Url(cipher), wrapperName = (wrapper as NSString).lastPathComponent
        guard wrapperName == digest + ".c9s" || wrapperName == digest.replacingOccurrences(of: "=", with: "") + ".c9s" else {
            throw StorageError.serverError(statusCode: 412, message: "Shortened file name does not authenticate its wrapper path")
        }
    }

    /// Read-only phase; callers must journal the exact proof before dispatch.
    public func prepareShortenedDeletionProof(contentsPath: String, expectedETag: String) async throws -> ShortenedDeletionProof {
        guard let revision = ContentRevision.canonicalStrongETag(expectedETag) else {
            throw StorageError.serverError(statusCode: 412, message: "Shortened file deletion requires the accepted contents revision")
        }
        let wrapper = (contentsPath as NSString).deletingLastPathComponent
        let stage = try shortenedDeletionStagePath(contentsPath: contentsPath, expectedETag: revision)
        let namePath = wrapper + "/name.c9s"
        guard try await shortenedStageIsAbsent(stage, knownUnused: storageClient.externalCleanupStageUnused) else {
            throw StorageError.indeterminateMutation("Shortened file has a retained cleanup stage")
        }
        guard let initial = try await shortenedEntries(wrapper) else { throw StorageError.notFound }
        guard initial.contains(where: { $0.displayName == "contents.c9r" }) else {
            throw StorageError.indeterminateMutation("Shortened file contents are absent but wrapper cleanup has no durable sidecar receipt")
        }
        guard initial.count == 2, Set(initial.map(\.displayName)) == Set(["contents.c9r", "name.c9s"]),
              initial.allSatisfy({ !$0.isDirectory }),
              let content = try await storageClient.currentResource(path: contentsPath), !content.isDirectory,
              content.contentLength >= 0, ContentRevision.sameStrongETag(content.etag, revision),
              let name = try await storageClient.currentResource(path: namePath), !name.isDirectory,
              name.contentLength > 0, name.contentLength <= 8192,
              let nameRevision = ContentRevision.canonicalStrongETag(name.etag) else {
            throw StorageError.serverError(statusCode: 412, message: "Shortened file wrapper or accepted contents revision changed")
        }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("short-delete-name-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let actual = try await storageClient.downloadFile(path: namePath, to: temp, expectedETag: nameRevision,
            maximumBytes: name.contentLength) { _ in }
        let bytes = try Data(contentsOf: temp)
        guard ContentRevision.sameStrongETag(actual, nameRevision), Int64(bytes.count) == name.contentLength else {
            throw StorageError.serverError(statusCode: 412, message: "Shortened file name sidecar lacks exact version evidence")
        }
        let proof = ShortenedDeletionProof(contentsPath: contentsPath, contentETag: revision, contentSize: content.contentLength,
            wrapperPath: wrapper, namePath: namePath, nameETag: nameRevision, nameBytes: bytes, stagePath: stage, externalStageUnused: storageClient.externalCleanupStageUnused)
        try validateShortenedDeletionProof(proof)
        return proof
    }

    /// Execute only the original contents mutation. The caller owns the
    /// journal transition to confirmed before invoking sidecar cleanup.
    public func deleteShortenedContents(proof: ShortenedDeletionProof) async throws {
        try validateShortenedDeletionProof(proof)
        guard let entries = try await shortenedEntries(proof.wrapperPath) else { return }
        guard let listedContent = entries.first(where: { $0.displayName == "contents.c9r" }) else {
            // The original contents are independently verified absent; the
            // persisted exact sidecar receipt remains the sole cleanup authority.
            return
        }
        guard entries.count == 2, Set(entries.map(\.displayName)) == Set(["contents.c9r", "name.c9s"]),
              entries.allSatisfy({ !$0.isDirectory }), listedContent.contentLength == proof.contentSize,
              (ContentRevision.canonicalStrongETag(listedContent.etag) == nil ||
               ContentRevision.sameStrongETag(listedContent.etag, proof.contentETag)),
              let name = try await storageClient.currentResource(path: proof.namePath), !name.isDirectory,
              name.contentLength == Int64(proof.nameBytes.count),
              ContentRevision.sameStrongETag(name.etag, proof.nameETag),
              try await shortenedStageIsAbsent(proof.stagePath, knownUnused: proof.externalStageUnused == true) else {
            throw StorageError.serverError(statusCode: 412, message: "Accepted shortened file changed before contents DELETE")
        }
        // Revalidate the accepted content through the common metadata/delete
        // primitives; the vault owns sequencing under the single-writer model.
        do { try await StorageContentVerification.deleteSingleWriterResource(storage: storageClient,
            path: proof.contentsPath, expectedETag: proof.contentETag, isDirectory: false) }
        catch {
            if StorageContentVerification.deletionOutcomeIsUncertain(error) || deletionTargetIsAbsent(error) {
                throw StorageError.indeterminateMutation("Shortened file contents deletion outcome is unverified; sidecar retained")
            }
            throw error
        }
    }

    /// Replayable exact-sidecar/empty-wrapper cleanup; no new content DELETE
    /// is ever attempted here. A new occupant is preserved (and if needed,
    /// the exact deterministic name is restored without an overwrite).
    public func cleanupShortenedDeletion(proof: ShortenedDeletionProof, allowSidecarDelete: Bool) async throws {
        try validateShortenedDeletionProof(proof)
        func repairConcurrentName(_ entries: [StorageResource]) async throws {
            if entries.contains(where: { $0.displayName == "contents.c9r" && !$0.isDirectory }) &&
                !entries.contains(where: { $0.displayName == "name.c9s" }) {
                let temp = FileManager.default.temporaryDirectory.appendingPathComponent("short-delete-restore-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: temp) }
                try proof.nameBytes.write(to: temp)
                _ = try await storageClient.uploadFile(localURL: temp, to: proof.namePath, mode: .createIfAbsent) { _ in }
            }
        }
        do {
            if let remaining = try await shortenedEntries(proof.wrapperPath), !remaining.isEmpty {
                guard remaining.count == 1, let listed = remaining.first,
                      listed.displayName == "name.c9s", !listed.isDirectory,
                      let sidecar = try await storageClient.currentResource(path: proof.namePath), !sidecar.isDirectory,
                      sidecar.contentLength == Int64(proof.nameBytes.count),
                      ContentRevision.sameStrongETag(sidecar.etag, proof.nameETag) else {
                    try await repairConcurrentName(remaining)
                    throw StorageError.indeterminateMutation("Shortened file wrapper changed; current occupant retained")
                }
                guard allowSidecarDelete else {
                    throw StorageError.indeterminateMutation("Previously attempted sidecar DELETE is not proven; matching sidecar retained")
                }
                try await StorageContentVerification.deleteSingleWriterResource(storage: storageClient, path: proof.namePath, expectedETag: proof.nameETag, isDirectory: false)
            }
            if let now = try await shortenedEntries(proof.wrapperPath), !now.isEmpty {
                try await repairConcurrentName(now)
                throw StorageError.indeterminateMutation("Shortened file wrapper reused; retained")
            }
            // Native rmdir, isolated empty-wrapper quarantine or S3 marker
            // unlink; never recursively DELETE a production wrapper.
            let wrapperExists = try await shortenedEntries(proof.wrapperPath) != nil
            let stageExists = try await !shortenedStageIsAbsent(proof.stagePath, knownUnused: proof.externalStageUnused == true)
            if stageExists || (wrapperExists && storageClient.requiresETagForUpdate) {
                // Preserve the driver's safe empty-directory removal and recovery path.
                try await storageClient.removeEmptyDirectory(path: proof.wrapperPath, stagingPath: proof.stagePath)
            } else if wrapperExists {
                try await StorageContentVerification.deleteSingleWriterResource(storage: storageClient,
                    path: proof.wrapperPath, expectedETag: nil, isDirectory: true)
            }
            let wrapperAbsent = try await shortenedEntries(proof.wrapperPath) == nil
            let stageAbsent = try await shortenedStageIsAbsent(proof.stagePath, knownUnused: proof.externalStageUnused == true)
            guard wrapperAbsent, stageAbsent else {
                throw StorageError.indeterminateMutation("Shortened file wrapper cleanup is unverified")
            }
        } catch {
            throw StorageError.indeterminateMutation("Shortened file contents removed; sidecar or wrapper cleanup awaits verification: \(error.localizedDescription)")
        }
    }

    private func deleteShortenedFile(contentsPath: String, expectedETag: String?) async throws {
        guard let revision = ContentRevision.canonicalStrongETag(expectedETag) else {
            throw StorageError.serverError(statusCode: 412, message: "Shortened file deletion requires the accepted contents revision")
        }
        let proof: ShortenedDeletionProof
        do { proof = try await prepareShortenedDeletionProof(contentsPath: contentsPath, expectedETag: revision) }
        catch { if deletionTargetIsAbsent(error) { return }; throw error }
        try await deleteShortenedContents(proof: proof)
        try await cleanupShortenedDeletion(proof: proof, allowSidecarDelete: true)
    }

    /// Two-phase unlink of a Cryptomator entry collection: `<enc>.c9r/` (holding
    /// `dir.c9r`) or `<sha1>.c9s/` (holding `name.c9s` + `contents.c9r`).
    ///
    /// Each member is checked against its own available observed revision under
    /// the one-writer model; the caller's collection tag is never reused as
    /// a member's revision. Any member outside the known sidecar set fails
    /// closed, and the collection is unlinked only after a fresh listing proves it
    /// empty. Collection ETags are optional (RFC 4918 §8.6), so a server that omits
    /// or weakens one yields an unconditional unlink of a proven-empty collection
    /// rather than a fabricated tag.
    private func deleteEntryCollection(_ collectionPath: String,
                                       allowedSidecars: Set<String>) async throws {
        let members: [StorageResource]
        do { members = try await storageClient.listDirectory(path: collectionPath) }
        catch { if deletionTargetIsAbsent(error) { return }; throw error }
        var sidecars: [(path: String, etag: String?)] = []
        for member in members {
            let name = member.displayName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            guard allowedSidecars.contains(name) else {
                throw StorageError.indeterminateMutation("Encrypted entry collection contains an unknown object: \(name)")
            }
            sidecars.append((collectionPath + "/" + name, member.etag))
        }
        for sidecar in sidecars {
            let revision = try StorageContentVerification.mutationETag(sidecar.etag,
                                                                       required: storageClient.requiresETagForUpdate)
            do { try await StorageContentVerification.deleteSingleWriterResource(storage: storageClient, path: sidecar.path, expectedETag: revision, isDirectory: false) }
            catch { if !deletionTargetIsAbsent(error) { throw error } }
        }
        let remaining: [StorageResource]
        do { remaining = try await storageClient.listDirectory(path: collectionPath) }
        catch { if deletionTargetIsAbsent(error) { return }; throw error }
        guard remaining.isEmpty else {
            throw StorageError.indeterminateMutation("Encrypted entry collection changed during deletion")
        }
        // Only a proven-empty collection is unlinked, so no concurrent content can
        // be destroyed. Read its revision now (never reuse a stale enumeration tag,
        // which would 412 forever after our own sidecar writes) and use it when the
        // server exposes a strong tag; collection tags are optional (RFC 4918 §8.6).
        let current: StorageResource?
        do { current = try await storageClient.currentResource(path: collectionPath) }
        catch { if deletionTargetIsAbsent(error) { return }; throw error }
        guard let current else { return }
        guard current.isDirectory else {
            throw StorageError.serverError(statusCode: 412, message: "Encrypted entry is no longer a collection")
        }
        let revision = StorageContentVerification.collectionDeletionETag(current.etag)
        do { try await storageClient.delete(path: collectionPath, expectedETag: revision) }
        catch { if !deletionTargetIsAbsent(error) { throw error } }
    }

    private func deletionTargetIsAbsent(_ error: Error) -> Bool {
        if case StorageError.notFound = error { return true }
        if let storage = error as? StorageError, case .serverError(let code, _) = storage { return code == 404 }
        return false
    }
}

// MARK: - VaultEntryPolicy
extension CryptomatorFormat: VaultEntryPolicy {
    /// 保险库远端元数据 / sidecar 名称集合的唯一真源。
    public static let knownSidecarNames: Set<String> = [
        ".DS_Store", "dir.c9r", "dirid.c9r", "symlink.c9r", "name.c9s", "contents.c9r"
    ]

    public static func isSidecarEntryName(_ name: String) -> Bool {
        if name.hasPrefix("._") { return true }
        return knownSidecarNames.contains(name)
    }

    public func isSidecarName(_ name: String) -> Bool {
        Self.isSidecarEntryName(name)
    }
}

public extension CryptomatorFormat {
    /// Independent diagnostic inventory: no directory identity cache, no repair,
    /// no payload reads and no suppression of malformed/duplicate encrypted entries.
    func diagnosticDirectoryInventory(directoryId: String) async throws -> [VirtualFileItem] {
        let dirId = dirIdData(from: directoryId)
        let path = try getDirPath(dirId: dirId)
        let resources = try await storageClient.listDirectoryMetadata(path: path)
        var result: [VirtualFileItem] = []
        func readMetadata(_ path: String, _ resource: StorageResource, limit: Int64) async throws -> Data {
            try Task.checkCancellation()
            guard !resource.isDirectory, resource.contentLength >= 0, resource.contentLength <= limit else { throw CryptomatorError.corruptedVault }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("cd-inventory-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temp) }
            _ = try await storageClient.downloadFile(path: path, to: temp, expectedETag: ContentRevision.canonicalStrongETag(resource.etag), maximumBytes: limit, progress: { _ in })
            let data = try Data(contentsOf: temp)
            guard Int64(data.count) == resource.contentLength else { throw CryptomatorError.corruptedVault }
            return data
        }
        func name(_ resource: StorageResource) -> String { resource.displayName.trimmingCharacters(in: CharacterSet(charactersIn: "/")) }
        func plaintextSize(_ resource: StorageResource) throws -> Int64 {
            guard resource.contentLength >= Int64(cryptor.fileHeaderSize), let total = Int(exactly: resource.contentLength) else { throw CryptomatorError.corruptedVault }
            return Int64(try cryptor.calculateCleartextSize(total - cryptor.fileHeaderSize))
        }
        for resource in resources {
            try Task.checkCancellation()
            let entry = name(resource)
            if Self.isSidecarEntryName(entry) { continue }
            // Non-format members are not downloadable cleartext files. Do not
            // silently count the namespace as complete if unexpected entries occur.
            guard !entry.contains("/"), entry.hasSuffix(".c9r") || entry.hasSuffix(".c9s") else { throw CryptomatorError.corruptedVault }
            let entryPath = "\(path)/\(entry)"
            var cipherName = entry
            var payload = resource
            var payloadPath = entryPath
            let isDirectory: Bool
            var id: String
            if resource.isDirectory {
                let members = try await storageClient.listDirectoryMetadata(path: entryPath)
                if entry.hasSuffix(".c9s") {
                    let names = members.filter { name($0) == "name.c9s" }
                    guard names.count == 1, let raw = String(data: try await readMetadata("\(entryPath)/name.c9s", names[0], limit: 64 * 1024), encoding: .utf8) else { throw CryptomatorError.corruptedVault }
                    cipherName = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard cipherName.hasSuffix(".c9r") else { throw CryptomatorError.corruptedVault }
                }
                let pointers = members.filter { name($0) == "dir.c9r" }
                let contents = members.filter { name($0) == "contents.c9r" }
                if pointers.count == 1 && contents.isEmpty {
                    let data = dirIdDataTrimmingNewlines(try await readMetadata("\(entryPath)/dir.c9r", pointers[0], limit: 4096))
                    guard !data.isEmpty, let text = String(data: data, encoding: .utf8), text != "ROOT", !text.contains("\0") else { throw CryptomatorError.corruptedVault }
                    id = text
                    isDirectory = true
                } else if pointers.isEmpty && contents.count == 1 && entry.hasSuffix(".c9s") {
                    payload = contents[0]; payloadPath = "\(entryPath)/contents.c9r"
                    guard !payload.isDirectory else { throw CryptomatorError.corruptedVault }
                    id = "file_\(cipherName)"; isDirectory = false
                } else { throw CryptomatorError.corruptedVault }
            } else {
                guard entry.hasSuffix(".c9r") else { throw CryptomatorError.corruptedVault }
                id = "file_\(cipherName)"; isDirectory = false
            }
            let clear = try getDecryptedFileName(ciphertextName: cipherName, parentDirId: dirId)
            guard !clear.isEmpty, clear != ".", clear != "..", !clear.contains("/") else { throw CryptomatorError.corruptedVault }
            result.append(VirtualFileItem(id: id, name: clear, isDirectory: isDirectory,
                size: isDirectory ? 0 : try plaintextSize(payload), modifiedAt: payload.lastModified ?? .distantPast,
                parentId: directoryId, remotePath: payloadPath, etag: isDirectory ? nil : payload.etag))
        }
        return result
    }
}
