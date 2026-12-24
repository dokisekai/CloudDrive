import Foundation
import CloudDriveContracts
import CloudDriveSupport

extension MountedStorageClient {
    func makeETag(for url: URL) throws -> String {
        try NASFileTransaction.revision(url)
    }

    public func remoteFileProbe(path: String) async throws -> (size: Int64, etag: String?)? {
        let url = try resolveMountURL(for: path)
        guard let info = try NASFileTransaction.statItem(url) else { return nil }
        guard NASFileTransaction.regular(info) else { return nil }
        let tag = try makeETag(for: url)
        let after = try NASFileTransaction.requireRegular(url)
        guard info.st_size == after.st_size && info.st_ino == after.st_ino && info.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec && info.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else {
            throw StorageError.serverError(statusCode: 412, message: "Mounted storage object changed during HEAD")
        }
        return (Int64(after.st_size), tag)
    }

    public func verifyUploadedContent(localURL: URL, remotePath: String) async throws -> String? {
        guard let remote = try await remoteFileProbe(path: remotePath), let tag = remote.etag,
              let size = try localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              Int64(size) == remote.size else { return nil }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("mounted-verify-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        do {
            let delivered = try await downloadFile(path: remotePath, to: temporary, expectedETag: tag, maximumBytes: remote.size, progress: {_ in})
            guard delivered == tag, try StorageContentVerification.identical(localURL, temporary) else { return nil }
            return tag
        } catch StorageError.serverError(let code, _) where code == 412 { return nil }
    }
}
