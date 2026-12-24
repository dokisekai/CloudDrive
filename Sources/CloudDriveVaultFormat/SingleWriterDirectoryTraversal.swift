import Foundation
import CloudDriveContracts
import CloudDriveCrypto
import CloudDriveSupport
import CryptomatorCryptoLib

public extension CryptomatorFormat {
    /// Discover the latest direct members, not historical per-file versions.
    /// Only authenticated canonical names, pointers and backup metadata are
    /// accepted. Ordinary encrypted file payloads are never downloaded.
    func prepareSingleWriterDeleteFrame(node: SingleWriterDeleteNode,
        allowedLegacyParents: Set<String> = [], requireBackup: Bool = false) async throws -> SingleWriterDeleteFrame {
        let storage = managedMoveProofStorage
        let bad = SingleWriterDeletionFailure.structureError
        func normal(_ r: StorageResource) -> String { r.isDirectory && r.path.hasSuffix("/") ? String(r.path.dropLast()) : r.path }
        func lookup(_ path: String) async throws -> StorageResource? {
            do { return try await storage.currentResource(path: path) }
            catch StorageError.notFound { return nil }
            catch StorageError.serverError(let code, _) where code == 404 { return nil }
        }
        func children(_ path: String) async throws -> [String: StorageResource] {
            guard let p = try await lookup(path), p.isDirectory, normal(p) == path else { throw bad }
            var result = [String: StorageResource]()
            for r in try await storage.listDirectoryPhysicalMetadata(path: path) {
                let key = normal(r)
                let name = (key as NSString).lastPathComponent
                guard (key as NSString).deletingLastPathComponent == path, name == r.displayName,
                      !name.contains("/"), !name.contains("\\") && !name.contains("\u{0}"),
                      name != ".", name != "..", r.contentLength >= 0,
                      result.updateValue(r, forKey: key) == nil else { throw bad }
            }
            return result
        }
        func cleanName(_ name: String) throws -> String {
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/") && !name.contains("\\") && !name.contains("\u{0}"), !["vault.cryptomator","masterkey.cryptomator","dirid.c9r"].contains(name.lowercased()) else { throw bad }
            return name
        }
        func revision(_ r: StorageResource) -> String? {
            ContentRevision.canonicalStrongETag(r.etag).flatMap { $0 == "\"*\"" ? nil : $0 }
        }
        func small(_ r: StorageResource, maximum: Int64, decrypted: Bool = false) async throws -> Data {
            guard !r.isDirectory, r.contentLength > 0, r.contentLength <= maximum else { throw bad }
            let temp = FileManager.default.temporaryDirectory.appendingPathComponent("cd-delete-frame-"+UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: temp) }
            let tag = revision(r)
            let delivered: String?
            if decrypted {
                do { delivered = try await downloadFile(remotePath: normal(r), to: temp, expectedETag: tag, maximumCiphertextBytes: r.contentLength) }
                catch CryptomatorError.corruptedVault { throw bad }
                catch CryptoError.unauthenticCiphertext { throw bad }
                catch CryptoError.invalidParameter(_) { throw bad }
                catch where SingleWriterDeletionFailure.isStructuralReadConflict(error) { throw bad }
            } else {
                do { delivered = try await storage.downloadFile(path: normal(r), to: temp, expectedETag: tag, maximumBytes: r.contentLength) { _ in } }
                catch where SingleWriterDeletionFailure.isStructuralReadConflict(error) { throw bad }
            }
            if let tag { guard ContentRevision.sameStrongETag(delivered, tag) else { throw bad } }
            let bytes = try Data(contentsOf: temp)
            guard Int64(bytes.count) <= maximum, decrypted || Int64(bytes.count) == r.contentLength else { throw bad }
            return bytes
        }
        func dirID(_ r: StorageResource) async throws -> String {
            var bytes = try await small(r, maximum: 64)
            while let last=bytes.last, last == 10 || last == 13 { bytes.removeLast() }
            guard let id = String(data: bytes, encoding: .utf8), !id.isEmpty, id != "ROOT",
                  !id.contains("\u{0}"), !id.contains("\n"), !id.contains("\r") else { throw bad }
            return id
        }
        func member(_ resource: StorageResource) -> SingleWriterDeleteAction {
            .init(path: normal(resource), isDirectory: false, observedRevision: revision(resource))
        }
        let parent = dirIdData(from: node.parentId)
        _ = try cleanName(node.name)
        if let id = node.directoryId {
            let expected = try getDirectoryRemotePath(name: node.name, parentDirId: parent)
            guard expected.remotePath == node.entryPath, id != node.parentId, id != "ROOT", !id.isEmpty else { throw bad }
            let content = try getDirPath(dirId: dirIdData(from: id))
            guard content != (try getDirPath(dirId: Data())), content != node.entryPath else { throw bad }
            // Both independently derived locations absent is an idempotent
            // completion. A missing pointer with surviving contents is not.
            if try await lookup(node.entryPath) == nil {
                guard try await lookup(content) == nil else { throw bad }
                return .init(node:node,children:[],actions:[])
            }
            let pointerPath = node.entryPath + "/dir.c9r", namePath = node.entryPath + "/name.c9s"
            let wrapper = try await children(node.entryPath)
            guard Set(wrapper.keys) == Set(expected.isShortened ? [pointerPath,namePath] : [pointerPath]),
                  let pointer = wrapper[pointerPath], try await dirID(pointer) == id else { throw bad }
            if expected.isShortened {
                guard let side = wrapper[namePath], try await small(side, maximum: 8192) == Data(expected.encName.utf8) else { throw bad }
            }
            let listing = try await children(content)
            let backupPath = content + "/dirid.c9r"
            if let backup = listing[backupPath] {
                let raw = try await small(backup, maximum: 8192, decrypted: true)
                guard raw == dirIdData(from: id) || allowedLegacyParents.contains(where: { dirIdData(from: $0) == raw }) else {
                    // A directory identifier is not file content or a cleartext
                    // filename. Limit the diagnostic to authenticated UUIDs;
                    // never log arbitrary decrypted bytes.
                    let observed = raw.isEmpty ? "empty" : (String(data: raw, encoding: .utf8).flatMap(UUID.init(uuidString:))?.uuidString ?? "non-UUID")
                    Logger.shared.warning(.sync, "Directory delete backup identity mismatch: expected=\(id), parent=\(node.parentId), observed=\(observed), strict=\(requireBackup)")
                    throw bad
                }
            } else if requireBackup { throw bad }
            var nodes = [SingleWriterDeleteNode](), names = Set<String>()
            let currentParent = dirIdData(from: id)
            for key in listing.keys.sorted() where key != backupPath {
                guard let r = listing[key] else { throw bad }
                let encrypted = (key as NSString).lastPathComponent
                var childCipher = encrypted
                var dir: String?
                var shortened = false
                if encrypted.hasSuffix(".c9s") {
                    guard r.isDirectory else { throw bad }
                    let parts = try await children(key), nameSidecar = key+"/name.c9s"
                    guard let n = parts[nameSidecar], let value = String(data: try await small(n, maximum: 8192), encoding: .utf8) else { throw bad }
                    childCipher=value; shortened=true
                    if let d=parts[key+"/dir.c9r"], Set(parts.keys)==Set([nameSidecar,key+"/dir.c9r"]) { dir=try await dirID(d) }
                    else { guard let file=parts[key+"/contents.c9r"],!file.isDirectory,Set(parts.keys)==Set([nameSidecar,key+"/contents.c9r"]) else { throw bad } }
                } else if encrypted.hasSuffix(".c9r") && r.isDirectory {
                    let parts=try await children(key)
                    guard Set(parts.keys)==[key+"/dir.c9r"],let p=parts[key+"/dir.c9r"] else { throw bad }
                    dir=try await dirID(p)
                } else { guard encrypted.hasSuffix(".c9r"),!r.isDirectory else { throw bad } }
                let name: String
                do { name = try cleanName(getDecryptedFileName(ciphertextName: childCipher,parentDirId:currentParent)) }
                catch CryptomatorError.invalidCiphertextName { throw bad }
                catch CryptoError.unauthenticCiphertext { throw bad }
                catch CryptoError.invalidParameter(_) { throw bad }
                guard names.insert(name).inserted else { throw bad }
                if let dir {
                    let canonical=try getDirectoryRemotePath(name:name,parentDirId:currentParent)
                    guard dir != id, canonical.remotePath==key,canonical.isShortened==shortened else { throw bad }
                    nodes.append(.init(name:name,parentId:id,entryPath:key,directoryId:dir))
                } else {
                    let canonical=try getFileRemotePath(name:name,parentDirId:currentParent)
                    guard canonical.remotePath==(shortened ? key+"/contents.c9r" : key), canonical.isShortened==shortened else { throw bad }
                    nodes.append(.init(name:name,parentId:id,entryPath:canonical.remotePath,directoryId:nil))
                }
            }
            var actions=[SingleWriterDeleteAction]()
            if let backup=listing[backupPath] { actions.append(member(backup)) }
            actions.append(.init(path:content,isDirectory:true))
            actions.append(member(pointer))
            if let side=wrapper[namePath] { actions.append(member(side)) }
            actions.append(.init(path:node.entryPath,isDirectory:true))
            return .init(node:node,children:nodes,actions:actions)
        }
        let expected=try getFileRemotePath(name:node.name,parentDirId:parent)
        guard expected.remotePath==node.entryPath else { throw bad }
        if let wrapper=expected.shortenedDirPath {
            let parts=try await children(wrapper), namePath=wrapper+"/name.c9s"
            guard Set(parts.keys)==Set([node.entryPath,namePath]),let content=parts[node.entryPath],!content.isDirectory,
                  let side=parts[namePath],try await small(side,maximum:8192)==Data(expected.encName.utf8) else { throw bad }
            return .init(node:node,children:[],actions:[member(content),member(side),.init(path:wrapper,isDirectory:true)])
        }
        if let resource=try await lookup(node.entryPath) {
            guard !resource.isDirectory,normal(resource)==node.entryPath else { throw bad }
            return .init(node:node,children:[],actions:[member(resource)])
        }
        return .init(node:node,children:[],actions:[])
    }
}
