import Foundation
import CryptoKit
import Darwin
import CloudDriveContracts

/// Shared primitives for native mounted NAS drivers. Writes use a NAS-side
/// atomic mkdir lease in a **dedicated CloudDrive-only namespace**. It is not
/// a general compare-and-swap guarantee against third-party non-cooperating
/// clients. Existing/configured drives stay read-only until expressly qualified.
enum NASFileTransaction {
    static let lockName = ".clouddrive-nas-lock"
    static let stagePrefix = ".clouddrive-nas-stage-"

    static let transactionsName = ".clouddrive-transactions"

    // Windows/SMB ignores these suffixes and some servers are case-insensitive.
    // Refuse ambiguous user components across all NAS adapters.
    static func foldedName(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.lowercased()
    }

    static func isReserved(_ name: String) -> Bool {
        let trimmed = foldedName(name).replacingOccurrences(of: "[ .]+$", with: "", options: .regularExpression)
        return trimmed == transactionsName || trimmed == lockName || trimmed.hasPrefix(stagePrefix)
    }

    static func isCryptomatorMarker(_ name: String) -> Bool {
        let normalized = foldedName(name).replacingOccurrences(of: "[ .]+$", with: "", options: .regularExpression)
        return normalized == "vault.cryptomator" || normalized == "masterkey.cryptomator"
    }

    static func validComponent(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.hasSuffix(".") && !name.hasSuffix(" ") &&
            !name.contains("/") && !name.contains("\\") && !name.contains(":") &&
            !name.unicodeScalars.contains(where: { $0.value < 32 || $0.value == 127 }) && !isReserved(name)
    }

    static func namespace(_ configuredRoot: String) -> String {
        SHA256.hash(data: Data(foldedName(configuredRoot).utf8)).map { String(format: "%02x", $0) }.joined()
    }

    static func statItem(_ url: URL) throws -> stat? {
        var info = stat()
        let result = url.withUnsafeFileSystemRepresentation { p in
            p.map { Darwin.lstat($0, &info) } ?? -1
        }
        if result == 0 {
            guard (info.st_mode & S_IFMT) != S_IFLNK else { throw StorageError.permissionDenied }
            return info
        }
        if errno == ENOENT { return nil }
        throw StorageError.fileSystemError("NAS metadata lookup failed (errno \(errno))")
    }

    static func isDirectory(_ s: stat) -> Bool { (s.st_mode & S_IFMT) == S_IFDIR }
    static func regular(_ s: stat) -> Bool { (s.st_mode & S_IFMT) == S_IFREG }

    static func requireRegular(_ url: URL) throws -> stat {
        guard let s = try statItem(url) else { throw StorageError.notFound }
        guard regular(s) else { throw StorageError.invalidOperation }
        return s
    }

    /// Hash actual bytes, not mutable timestamp/size metadata. A changing
    /// object cannot be represented as a verified revision.
    static func revision(_ url: URL) throws -> String {
        let before = try requireRegular(url)
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hash = SHA256()
        var count: Int64 = 0
        while true {
            try Task.checkCancellation()
            let bytes = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if bytes.isEmpty { break }
            count += Int64(bytes.count)
            hash.update(data: bytes)
        }
        let after = try requireRegular(url)
        guard before.st_ino == after.st_ino, before.st_dev == after.st_dev,
              before.st_size == after.st_size, count == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw StorageError.serverError(statusCode: 412, message: "NAS object changed during revision read")
        }
        return "\"sha256-" + hash.finalize().map { String(format: "%02x", $0) }.joined() + "\""
    }

    static func validateRevision(_ url: URL, expected: String?) throws {
        guard let expected = try StorageContentVerification.mutationETag(expected, required: true),
              try revision(url) == expected else {
            throw StorageError.serverError(statusCode: 412, message: "NAS object revision mismatch")
        }
    }

    /// Stream a bounded snapshot to local staging; no partial destination is
    /// published. Verify the bytes delivered against the requested revision.
    static func snapshot(_ source: URL, to staging: URL, maximumBytes: Int64?, expected: String?, progress: (Double) -> Void) throws -> String {
        let before = try requireRegular(source)
        if let maximumBytes, before.st_size > maximumBytes { throw StorageError.invalidOperation }
        if let expected { _ = try StorageContentVerification.mutationETag(expected, required: true) }
        let fm = FileManager.default
        guard fm.createFile(atPath: staging.path, contents: nil, attributes: [.posixPermissions: 0o600]) else { throw StorageError.fileSystemError("Cannot create NAS staging file") }
        let input = try FileHandle(forReadingFrom: source), output = try FileHandle(forWritingTo: staging)
        defer { try? input.close(); try? output.close() }
        var hash = SHA256(), total: Int64 = 0
        while true {
            try Task.checkCancellation()
            let bytes = try input.read(upToCount: 1024*1024) ?? Data()
            if bytes.isEmpty { break }
            total += Int64(bytes.count)
            if let maximumBytes, total > maximumBytes { throw StorageError.invalidOperation }
            hash.update(data: bytes)
            try output.write(contentsOf: bytes)
            if before.st_size > 0 { progress(min(0.99, Double(total) / Double(before.st_size))) }
        }
        try output.synchronize()
        let after = try requireRegular(source)
        guard before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_size == after.st_size, total == after.st_size,
              before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              before.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec,
              before.st_ctimespec.tv_sec == after.st_ctimespec.tv_sec,
              before.st_ctimespec.tv_nsec == after.st_ctimespec.tv_nsec else {
            throw StorageError.serverError(statusCode: 412, message: "NAS object changed during transfer")
        }
        let delivered = "\"sha256-" + hash.finalize().map { String(format: "%02x", $0) }.joined() + "\""
        if let expected, delivered != expected { throw StorageError.serverError(statusCode: 412, message: "NAS delivered revision mismatch") }
        return delivered
    }

    /// A crash leaves the lease visible and blocks later writers rather than
    /// guessing when it is safe to reclaim. Never break another client's lease.
    static func withMutation<T>(root: URL, enabled: Bool, _ body: () throws -> T) throws -> T {
        guard enabled else { throw StorageError.notSupported("NAS writes require a validated dedicated cooperating namespace") }
        guard let info = try statItem(root), isDirectory(info) else { throw StorageError.notFound }
        let lock = root.appendingPathComponent(lockName)
        let until = Date().addingTimeInterval(5)
        while true {
            try Task.checkCancellation()
            let outcome = lock.withUnsafeFileSystemRepresentation { p in p.map { Darwin.mkdir($0, 0o700) } ?? -1 }
            if outcome == 0 { break }
            let reason = errno
            guard reason == EEXIST, Date() < until else {
                throw StorageError.serverError(statusCode: reason == EEXIST ? 423 : 503, message: "NAS mutation lease unavailable; never auto-remove an existing lease")
            }
            Thread.sleep(forTimeInterval: 0.05)
        }
        let marker = lock.appendingPathComponent("owner")
        let token = Data(UUID().uuidString.utf8)
        // If owner creation fails, leave the ambiguous lease intact.
        try token.write(to: marker, options: .withoutOverwriting)
        defer {
            if (try? Data(contentsOf: marker)) == token {
                try? FileManager.default.removeItem(at: marker)
                _ = lock.withUnsafeFileSystemRepresentation { p in p.map { Darwin.rmdir($0) } ?? -1 }
            }
        }
        return try body()
    }

    /// On supporting filesystems RENAME_EXCL is a server-side no-clobber
    /// operation. Unsupported servers must fail rather than emulate via a
    /// check followed by an unconditional rename.
    static func publish(_ staging: URL, to target: URL, noReplace: Bool, cooperatingLease: Bool = false) throws {
        let status = staging.withUnsafeFileSystemRepresentation { a in
            target.withUnsafeFileSystemRepresentation { b -> Int32 in
                guard let a, let b else { return -1 }
                if noReplace { return Darwin.renamex_np(a, b, UInt32(RENAME_EXCL)) }
                return Darwin.rename(a, b)
            }
        }
        if status != 0 {
            let code = errno
            if code == EEXIST || code == ENOTEMPTY {
                throw StorageError.serverError(statusCode: 412, message: "NAS target exists")
            }
            if noReplace && (code == ENOTSUP || code == EINVAL) {
                // On servers lacking renamex_np, an atomic hard-link creation is
                // a true no-clobber publication for regular files. It creates
                // a complete file, never an empty reservation or partial bytes.
                // Both names can coexist if cleanup fails; report uncertainty.
                guard let info = try statItem(staging) else { throw StorageError.notFound }
                if !regular(info) {
                    guard cooperatingLease else {
                        throw StorageError.notSupported("NAS backend lacks no-clobber directory rename")
                    }
                    try publishInCooperatingLease(staging, to: target)
                    return
                }
                let linked = staging.withUnsafeFileSystemRepresentation { a in
                    target.withUnsafeFileSystemRepresentation { b -> Int32 in
                        guard let a, let b else { return -1 }
                        return Darwin.link(a, b)
                    }
                }
                if linked != 0 {
                    let linkCode = errno
                    if linkCode == EEXIST { throw StorageError.serverError(statusCode: 412, message: "NAS target exists") }
                    if cooperatingLease && (linkCode == ENOTSUP || linkCode == EINVAL) {
                        // Only inside the explicitly qualified, exclusively
                        // cooperating namespace. General SMB sharing cannot
                        // claim server-native CAS, so default callers fail closed.
                        try publishInCooperatingLease(staging, to: target)
                        return
                    }
                    throw StorageError.notSupported("NAS atomic no-clobber publication unsupported (rename=\(code), link=\(linkCode))")
                }
                let removed = staging.withUnsafeFileSystemRepresentation { p in p.map { Darwin.unlink($0) } ?? -1 }
                guard removed == 0 else { throw StorageError.indeterminateMutation("NAS target linked; original name cleanup uncertain") }
                return
            }
            if code == ENOTSUP || code == EINVAL {
                throw StorageError.notSupported("NAS backend cannot guarantee requested atomic rename (errno \(code))")
            }
            throw StorageError.indeterminateMutation("NAS rename failed (errno \(code)); verify before retry")
        }
    }

    private static func publishInCooperatingLease(_ source: URL, to destination: URL) throws {
        guard try statItem(destination) == nil else {
            throw StorageError.serverError(statusCode: 412, message: "NAS destination exists")
        }
        let status = source.withUnsafeFileSystemRepresentation { a in
            destination.withUnsafeFileSystemRepresentation { b -> Int32 in
                guard let a, let b else { return -1 }
                return Darwin.rename(a, b)
            }
        }
        guard status == 0 else { throw StorageError.indeterminateMutation("NAS coordinated rename not confirmed (errno \(errno))") }
    }

}
