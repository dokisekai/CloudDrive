import Foundation
import CloudDriveCore
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveCache

extension FileProviderExtension {
    /// Resolve only the accepted immutable local generation. A dirty row must
    /// never fall back to an arbitrary cache file from an earlier remote version.
    /// The journal lock protects staged-generation ownership until the body returns.
    func withAcceptedLocalRead<Result>(fileID: String, metadata: FileMetadata,
                                       pending: [SyncQueueItem], _ body: (URL) throws -> Result) throws -> Result? {
        guard !metadata.isDirectory, metadata.syncStatus != .pendingDelete else { return nil }
        if let modified = metadata.localModifiedAt,
           let result = try cacheManager.withVerifiedLocalGeneration(fileId: fileID,
                                        expectedModifiedAt: modified, expectedSize: metadata.size, body) {
            return result
        }
        let stageRoot = CloudDrivePaths.vaultDirectory(for: currentVaultIdentifier)
            .appendingPathComponent("pending_uploads", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
        let payloadRoot = CloudDrivePaths.vaultDirectory(for: currentVaultIdentifier)
            .appendingPathComponent("Payloads", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path
        func safeStage(_ path: String) throws -> URL? {
            let url = URL(fileURLWithPath: path).standardizedFileURL
            let parent = url.deletingLastPathComponent().resolvingSymlinksInPath().path
            guard parent == stageRoot || parent == payloadRoot,
                  let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  info.isRegularFile == true, info.isSymbolicLink == false,
                  info.fileSize.map(Int64.init) == metadata.size else { return nil }
            if parent == payloadRoot {
                let digest = url.lastPathComponent
                guard digest.count == 64, digest.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                      try CacheDiskStorage.computeSHA256(of: url) == digest else { return nil }
            }
            return url
        }
        // The current metadata may point at an immutable accepted stage before
        // cache publication. Queue identity, size and generation prove it.
        if let modified = metadata.localModifiedAt {
            for entry in pending where entry.acceptedSize == metadata.size && entry.acceptedModifiedAt == modified {
                let path: String?
                switch entry.operation {
                case .upload(let id, let local, _), .encryptedUpload(let id, _, _, let local, _):
                    path = id == fileID ? local : nil
                default: path = nil
                }
                if let path, let source = try safeStage(path) { return try body(source) }
            }
            // Excluded local-only files have no queue by design. Their metadata
            // points directly to the durable stage until cache publication.
            if metadata.syncStatus == .localOnly, let path = metadata.localPath,
               let source = try safeStage(path) { return try body(source) }
        }
        return nil
    }
}
