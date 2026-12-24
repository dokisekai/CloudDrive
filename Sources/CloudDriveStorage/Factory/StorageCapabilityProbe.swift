import Foundation
import CloudDriveContracts

/// Explicit, opt-in qualification of a dedicated connection. Tests never
/// touch pre-existing remote files. Ambiguous failures retain the probe name
/// for investigation, rather than recursively deleting unknown content.
public enum StorageCapabilityProbe {
    public static func verifyReadWrite(client: any StorageClient, dedicatedScratch: Bool = false) async throws -> Bool {
        if let nas = client as? RemoteFilesystemStorageClient { return try await nas.verifyExternalTransactionArea() }
        if let mounted = client as? MountedStorageClient { return try await mounted.verifyExternalTransactionArea() }
        guard dedicatedScratch else {
            throw StorageError.notSupported("Write probes require an isolated non-vault scratch namespace")
        }
        guard try await client.testConnection() else { return false }
        let root="/CloudDrive-probe-" + UUID().uuidString
        let first=root+"/a", second=root+"/b"
        let tmp=FileManager.default.temporaryDirectory.appendingPathComponent("cd-capability-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try Data(UUID().uuidString.utf8).write(to: tmp, options: .withoutOverwriting)
        guard try await !client.exists(path: root) else { throw StorageError.invalidOperation }
        try await client.createDirectory(path: root)
        do {
            guard try await client.listDirectoryMetadata(path: root).isEmpty else { throw StorageError.invalidOperation }
            guard let tag = try await client.uploadFile(localURL: tmp, to: first, mode: .createIfAbsent, progress: {_ in}),
                  try await client.verifyUploadedContent(localURL: tmp, remotePath: first) == tag else { throw StorageError.indeterminateMutation("Probe write unverifiable") }
            var duplicateRejected=false
            do { _ = try await client.uploadFile(localURL: tmp, to: first, mode: .createIfAbsent, progress: {_ in}) }
            catch let e as StorageError where e.isPreconditionFailure { duplicateRejected=true }
            guard duplicateRejected else { throw StorageError.notSupported("Server ignores conditional creation") }
            try Data(UUID().uuidString.utf8).write(to: tmp, options: .atomic)
            guard let replaced=try await client.uploadFile(localURL: tmp, to: first, mode:.replace(expectedETag:tag), progress:{_ in}),
                  try await client.verifyUploadedContent(localURL:tmp,remotePath:first)==replaced else { throw StorageError.indeterminateMutation("Probe conditional update unverifiable") }
            var staleRejected=false
            do { _ = try await client.uploadFile(localURL:tmp,to:first,mode:.replace(expectedETag:tag),progress:{_ in}) }
            catch let e as StorageError where e.isPreconditionFailure { staleRejected=true }
            guard staleRejected else { throw StorageError.notSupported("Server ignores stale revisions") }
            let moved=try await client.moveWithRevision(from:first,to:second,expectedETag:replaced)
            guard let verified=try await client.verifyUploadedContent(localURL:tmp,remotePath:second),
                  (moved == nil || moved == verified), try await !client.exists(path:first) else { throw StorageError.indeterminateMutation("Probe move unverifiable") }
            try await client.delete(path:second,expectedETag:verified)
            guard try await client.listDirectoryMetadata(path:root).isEmpty else { throw StorageError.indeterminateMutation("Probe directory not empty") }
            try await client.delete(path:root)
            guard try await !client.exists(path:root) else { throw StorageError.indeterminateMutation("Probe cleanup unverifiable") }
            return true
        } catch {
            throw StorageError.notSupported("Read/write qualification failed; isolated probe may need inspection: " + root + ". " + error.localizedDescription)
        }
    }
}
