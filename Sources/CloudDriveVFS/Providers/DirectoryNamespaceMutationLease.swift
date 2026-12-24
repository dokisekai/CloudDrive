import Foundation
import Darwin
import CloudDriveContracts

/// Cross-process, vault-local admission for intersecting namespace mutations.
/// The lock directory is local application state, never a vault resource.
/// Ancestors are shared, the moved/deleted directory is exclusive, and each
/// occupied source/destination name is exclusive. ROOT is never exclusive.
/// Lock acquisition is ordered and nonblocking; a conflict releases everything
/// and returns 423. No journal, database, cache or network lock is acquired here.
final class DirectoryNamespaceMutationLease: SyncNamespaceAdmission {
    struct Slot: Hashable {
        let parentId: String
        let name: String
        init(parentId: String, name: String) {
            self.parentId = parentId == "/" ? "ROOT" : parentId
            // Case/Unicode canonicalization is conservative for case-insensitive File Provider hosts.
            self.name = name.precomposedStringWithCanonicalMapping.lowercased()
        }
    }
    private var descriptors: [Int32] = []
    private init() {}

    static func acquire(directory: URL, sharedDirectories: Set<String>,
                        exclusiveDirectories: Set<String> = [], slots: Set<Slot> = [], remotePaths: Set<String> = [], localSlots: Set<Slot> = [],
                        localSharedDirectories: Set<String> = [], localExclusiveDirectories: Set<String> = []) throws -> DirectoryNamespaceMutationLease {
        guard !exclusiveDirectories.contains("ROOT"), !exclusiveDirectories.contains("/"),
              !localExclusiveDirectories.contains("ROOT"), !localExclusiveDirectories.contains("/") else { throw StorageError.invalidOperation }
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var requests: [String: Int32] = [:]
        for id in sharedDirectories { requests["directory:" + (id == "/" ? "ROOT" : id)] = LOCK_SH }
        for id in exclusiveDirectories { requests["directory:" + id] = LOCK_EX }
        for id in localSharedDirectories { requests["local-directory:" + (id == "/" ? "ROOT" : id)] = LOCK_SH }
        for id in localExclusiveDirectories { requests["local-directory:" + id] = LOCK_EX }
        for slot in slots {
            // Length prefix disambiguates arbitrary identifiers and names.
            requests["slot:\(slot.parentId.utf8.count):\(slot.parentId):\(slot.name)"] = LOCK_EX
        }
        for slot in localSlots { requests["local-slot:\(slot.parentId.utf8.count):\(slot.parentId):\(slot.name)"] = LOCK_EX }
        for path in remotePaths { requests["remote:" + path] = LOCK_EX }
        let lease = DirectoryNamespaceMutationLease()
        for (key, mode) in requests.sorted(by: { $0.key < $1.key }) {
            let url = directory.appendingPathComponent(ContentRevision.digest(key))
            let fd = open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { lease.release(); throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard flock(fd, mode | LOCK_NB) == 0 else {
                let reason = errno
                close(fd); lease.release()
                if reason == EWOULDBLOCK || reason == EAGAIN {
                    throw StorageError.serverError(statusCode: 423, message: "Intersecting directory namespace mutation is active; retry")
                }
                throw POSIXError(POSIXErrorCode(rawValue: reason) ?? .EIO)
            }
            lease.descriptors.append(fd)
        }
        return lease
    }

    func release() {
        // Never unlink a lock file: doing so admits a second inode while another
        // process still holds the first. close releases all leases after a crash.
        for fd in descriptors.reversed() { _ = flock(fd, LOCK_UN); close(fd) }
        descriptors.removeAll()
    }
    deinit { release() }
}
