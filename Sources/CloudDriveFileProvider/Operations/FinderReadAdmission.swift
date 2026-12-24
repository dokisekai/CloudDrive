import Foundation
import Darwin
import CloudDriveContracts
import CloudDriveSupport

/// Cross-process admission for one vault/object, including full and sparse reads.
/// A bounded set of durable lock inodes prevents path aliasing and unbounded disk
/// entries. The lock never protects writes; their generation checks remain mandatory.
/// An abandoned process releases its flock automatically. Do not unlink lock files.
final class FinderReadAdmission: @unchecked Sendable {
    private let descriptor: Int32

    private init(descriptor: Int32) { self.descriptor = descriptor }
    deinit { _ = flock(descriptor, LOCK_UN); close(descriptor) }

    static func shard(for fileID: String) -> String {
        String(ContentRevision.digest(fileID).prefix(3))
    }

    static func acquire(vaultID: String, fileID: String) async throws -> FinderReadAdmission {
        let base = CloudDrivePaths.vaultDirectory(for: vaultID)
            .appendingPathComponent("FileProvider", isDirectory: true)
            .appendingPathComponent("ReadAdmission", isDirectory: true)
        return try await acquire(in: base, fileID: fileID)
    }

    static func acquire(in directory: URL, fileID: String) async throws -> FinderReadAdmission {
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        let path = directory.appendingPathComponent(shard(for: fileID) + ".lock")
        let fd = open(path.path, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        var acquired = false
        defer { if !acquired { close(fd) } }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              info.st_uid == getuid(), info.st_nlink == 1 else {
            throw POSIXError(.EACCES)
        }
        while true {
            try Task.checkCancellation()
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                // A cancellation raced with acquisition: release via close.
                try Task.checkCancellation()
                acquired = true
                return FinderReadAdmission(descriptor: fd)
            }
            let failure = errno
            if failure == EINTR { continue }
            guard failure == EWOULDBLOCK || failure == EAGAIN else {
                throw POSIXError(POSIXErrorCode(rawValue: failure) ?? .EIO)
            }
            // Poll asynchronously, not on a blocked cooperative-executor thread.
            try await Task.sleep(nanoseconds: 50_000_000)
        }
    }
}

/// Persistent metadata belongs to a particular read generation, not a caller.
/// A write, path change, newly observed remote revision, or a replacement
/// invalidates the guard even while a read lease is held.
enum FinderReadGeneration {
    static func sameOptionalRevision(_ a: String?, _ b: String?) -> Bool {
        if a == b { return true }
        return ContentRevision.sameStrongETag(a, b)
    }

    static func sameCleanSnapshot(_ actual: FileMetadata, before: FileMetadata) -> Bool {
        guard !actual.syncStatus.protectsLocalChanges, !before.syncStatus.protectsLocalChanges,
              actual.syncStatus == before.syncStatus, actual.fileId == before.fileId,
              actual.parentId == before.parentId, actual.name == before.name,
              actual.remotePath == before.remotePath, actual.localPath == before.localPath,
              actual.localModifiedAt == before.localModifiedAt, actual.lastSyncTime == before.lastSyncTime,
              actual.size == before.size,
              sameOptionalRevision(actual.etag, before.etag),
              sameOptionalRevision(actual.remoteETag, before.remoteETag) else { return false }
        if ContentRevision.canonicalStrongETag(actual.remoteETag) == nil { return actual.remoteModifiedAt == before.remoteModifiedAt }
        return true
    }

    static func ownsDownloading(_ actual: FileMetadata?, started: FileMetadata) -> Bool {
        guard let actual, actual.syncStatus == .downloading,
              actual.fileId == started.fileId, actual.parentId == started.parentId,
              actual.name == started.name, actual.remotePath == started.remotePath,
              actual.localPath == started.localPath, actual.localModifiedAt == started.localModifiedAt,
              actual.lastSyncTime == started.lastSyncTime, actual.size == started.size,
              sameOptionalRevision(actual.etag, started.etag),
              sameOptionalRevision(actual.remoteETag, started.remoteETag) else { return false }
        // When the server has no strong revision, do not ignore metadata changes.
        if ContentRevision.canonicalStrongETag(actual.remoteETag) == nil {
            return actual.remoteModifiedAt == started.remoteModifiedAt
        }
        return true
    }
}
