import Foundation
import Darwin
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveSync
import CloudDriveCache
import CloudDrivePersistence

/// Local edits are copied from an immutable snapshot, never from stale cloud bytes.
enum VFSLocalCopy {
    static func prepare(sourceId: String, targetId: String, name: String, parentId: String,
                        remotePath: String, encrypted: Bool, vaultId: String,
                        sync: SyncManager, cache: CacheManager, database: VFSDatabase) throws -> VirtualFileItem {
        try sync.withJournalCommit {
            try Task.checkCancellation()
            try sync.requireCreateAcceptanceContext(vaultId: vaultId)
            guard let sourceMetadata = try sync.getMetadataPersistent(fileId: sourceId) else { throw VFSError.fileNotFound }
            guard try sync.getMetadataPersistent(fileId: targetId) == nil, !sync.hasPendingOperation(fileId: targetId) else {
                // Preserve callers' local precondition contract without accepting a new destination.
                throw StorageError.serverError(statusCode: 412, message: "Copy destination already exists locally")
            }
            let source: URL
            if let path = sourceMetadata.localPath, FileManager.default.fileExists(atPath: path) { source = URL(fileURLWithPath: path) }
            else if cache.isCached(fileId: sourceId) { source = cache.localPath(for: sourceId) }
            else { throw VFSError.fileNotFound }
            let directory = sync.queue.persistenceURL.deletingLastPathComponent().appendingPathComponent("pending_uploads")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let staged = directory.appendingPathComponent(UUID().uuidString)
            var mayBeReferenced = false
            defer { if !mayBeReferenced { try? FileManager.default.removeItem(at: staged) } }
            do {
                guard try source.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]).isRegularFile == true,
                      try source.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != true else { throw VFSError.fileNotFound }
                if copyfile(source.path, staged.path, nil, copyfile_flags_t(COPYFILE_CLONE)) != 0 {
                    try FileManager.default.copyItem(at: source, to: staged)
                }
                let handle = try FileHandle(forWritingTo: staged)
                defer { try? handle.close() }
                try handle.synchronize()
                let fd = open(directory.path, O_RDONLY)
                guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                defer { close(fd) }
                guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            } catch { try? FileManager.default.removeItem(at: staged); throw error }
            let size = Int64(try staged.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
            var parent = parentId
            var components = [name]
            var seen: Set<String> = []
            while !["ROOT", "/", ""].contains(parent) {
                guard seen.insert(parent).inserted, let directory = try database.getDirectory(id: parent) else {
                    throw VFSError.parentNotFound
                }
                components.append(directory.name)
                parent = directory.parentId ?? "ROOT"
            }
            let targetPlainPath = "/" + components.reversed().joined(separator: "/")
            let ignore = IgnoreRuleEngine.shared
            let excluded = name.hasSuffix(".nosync")
                || ignore.shouldIgnore(path: targetPlainPath, name: name, isDirectory: false, vaultId: vaultId)
                || ignore.isUserExcluded(vaultId: vaultId, path: name)
                || ignore.isUserExcluded(vaultId: vaultId, path: targetPlainPath)
            try Task.checkCancellation()
            mayBeReferenced = true
            let accepted = try sync.acceptCreatedFile(
                payloadURL: staged, objectId: targetId, parentId: parentId, name: name,
                remotePath: remotePath, size: size, acceptedModifiedAt: Date(), isExcluded: excluded
            ).metadata
            if accepted.localPath != staged.path { try? FileManager.default.removeItem(at: staged) }
            return VirtualFileItem(id: accepted.fileId, name: accepted.name, isDirectory: false, size: accepted.size,
                modifiedAt: accepted.localModifiedAt ?? Date(), parentId: accepted.parentId,
                syncStatus: accepted.syncStatus, localPath: accepted.localPath, remotePath: accepted.remotePath)
        }
    }
}
