import Foundation
import Darwin
import CryptoKit
import CloudDriveContracts
import CloudDriveSupport

extension RemoteFilesystemStorageClient {
    private struct LeaseRecord: Codable {
        let token: String
        let pid: Int32
        var finished: Bool
    }
    private var leaseRecords: URL {
        let hash = SHA256.hash(data: Data(leaseIdentity.utf8)).map { String(format: "%02x", $0) }.joined()
        return CloudDrivePaths.sharedDirectory.appendingPathComponent("remote-leases-v3", isDirectory: true).appendingPathComponent(hash, isDirectory: true)
    }
    private func persistLease(_ record: LeaseRecord, at url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try JSONEncoder().encode(record).write(to: url, options: .atomic)
    }
    private func releaseOwned(_ record: LeaseRecord, lock: String) async throws {
        let owner = child(lock, "owner")
        let confirmation = FileManager.default.temporaryDirectory.appendingPathComponent("remote-fs-owner-read-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: confirmation) }
        try await rawRead(owner, confirmation, 128)
        guard try Data(contentsOf: confirmation) == Data(record.token.utf8) else {
            throw StorageError.indeterminateMutation("Remote filesystem lease ownership changed")
        }
        try await rawUnlink(owner)
        try await rawRmdir(lock)
    }
    /// Never reclaim by time alone. Only our persisted owner record belonging to
    /// a dead process (or a completed local operation) can authorize cleanup.
    /// Missing owner markers are inherently ambiguous and require manual repair.
    private func recoverOwnedLeases(lock: String) async {
        guard FileManager.default.fileExists(atPath: leaseRecords.path) else { return }
        let guardPath = leaseRecords.appendingPathComponent(".recovery-lock").path
        let fd = Darwin.open(guardPath, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { return }
        defer { Darwin.close(fd) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { return }
        defer { flock(fd, LOCK_UN) }
        guard let files = try? FileManager.default.contentsOfDirectory(at: leaseRecords, includingPropertiesForKeys: nil) else { return }
        for file in files where file.pathExtension == "json" {
            guard let bytes = try? Data(contentsOf: file), let record = try? JSONDecoder().decode(LeaseRecord.self, from: bytes),
                  record.pid > 0, file.deletingPathExtension().lastPathComponent == record.token else { continue }
            let dead = kill(record.pid, 0) != 0 && errno == ESRCH
            guard record.finished || dead else { continue }
            do {
                try await releaseOwned(record, lock: lock)
                try? FileManager.default.removeItem(at: file)
            } catch { /* stale/foreign/unavailable owner: retain diagnosis, never delete blindly */ }
        }
    }
    /// Require a unique listed directory, not an unlisted DOS alias or symlink.
    private func listedDirectory(parent directory: String, named name: String, rejectVaultAncestor: Bool = false) async throws -> StorageResource? {
        let entries = try await rawList(directory, logicalPath: "/")
        if rejectVaultAncestor && entries.contains(where: { NASFileTransaction.isCryptomatorMarker($0.displayName) }) {
            throw StorageError.notSupported("Configured NAS data root is inside an existing Cryptomator vault; an external transaction area cannot be proven")
        }
        let matches = entries.filter {
            NASFileTransaction.foldedName($0.displayName) == NASFileTransaction.foldedName(name)
        }
        guard matches.count <= 1 else { throw StorageError.invalidOperation }
        guard let found = matches.first else { return nil }
        guard found.isDirectory else { throw StorageError.invalidOperation }
        return found
    }

    private func ensureTransactionDirectory(_ path: String) async throws {
        let directory = parent(path), name = (path as NSString).lastPathComponent
        if try await listedDirectory(parent: directory, named: name) != nil { return }
        do { try await rawMkdir(path) }
        catch let error as StorageError where isDuplicateDirectory(error) { /* verify below; 550 alone cannot prove existence */ }
        guard try await listedDirectory(parent: directory, named: name) != nil else {
            throw StorageError.notSupported("External NAS transaction directory cannot be verified")
        }
    }

    private func prepareTransactionRoot() async throws -> String {
        let root = try remoteAbsolute("/")
        let transaction = try transactionRoot()
        var current = "/"
        // Traverse the configured root by actual listed directory components.
        for part in root.split(separator: "/").map(String.init) {
            guard try await listedDirectory(parent: current, named: part, rejectVaultAncestor: true) != nil else {
                throw StorageError.notSupported("Configured NAS data root is not a verified directory")
            }
            current = child(current, part)
        }
        try await requireNoLegacyArtifacts(root)
        try await ensureTransactionDirectory(parent(transaction))
        try await ensureTransactionDirectory(transaction)
        return transaction
    }

    func requireNoLegacyArtifacts(_ directory: String) async throws {
        guard try await !rawList(directory, logicalPath: "/").contains(where: { NASFileTransaction.isReserved($0.displayName) }) else {
            throw StorageError.serverError(statusCode: 423, message: "Legacy NAS transaction artifact found in data directory; stop older clients and resolve manually")
        }
    }

    private func verifyLockPrimitive(in transaction: String) async throws {
        let probe = child(transaction, "qualification-" + UUID().uuidString)
        // Unique probe; preserve any uncertain state rather than deleting blindly.
        try await rawMkdir(probe)
        do { try await rawMkdir(probe); throw StorageError.notSupported("Remote filesystem accepted duplicate MKD") }
        catch let error as StorageError { guard isDuplicateDirectory(error) else { throw error } }
        let source = child(probe, "source"), target = child(probe, "target")
        try await rawMkdir(source)
        try await rawMkdir(target)
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("nas-external-probe-" + UUID().uuidString)
        let receipt = FileManager.default.temporaryDirectory.appendingPathComponent("nas-external-proof-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: local); try? FileManager.default.removeItem(at: receipt) }
        let marker = Data(UUID().uuidString.utf8)
        try marker.write(to: local, options: .withoutOverwriting)
        let original = child(source, "payload"), renamed = child(target, "payload")
        try await rawWrite(original, local)
        try await rawRename(original, renamed)
        guard try await !rawList(source, logicalPath: "/").contains(where: { $0.displayName == "payload" }) else {
            throw StorageError.notSupported("External NAS file rename was not atomic")
        }
        try await rawRead(renamed, receipt, Int64(marker.count))
        guard try Data(contentsOf: receipt) == marker else {
            throw StorageError.notSupported("External NAS rename content did not verify")
        }
        let directory = child(source, "directory"), moved = child(target, "directory")
        try await rawMkdir(directory)
        try await rawRename(directory, moved)
        guard try await listedDirectory(parent: source, named: "directory") == nil,
              try await listedDirectory(parent: target, named: "directory") != nil else {
            throw StorageError.notSupported("External NAS directory rename did not verify")
        }
        try await rawUnlink(renamed)
        try await rawRmdir(moved)
        try await rawRmdir(source)
        try await rawRmdir(target)
        try await rawRmdir(probe)
    }

    /// Qualification uses only external transaction artifacts. Existing data is
    /// inspected, not mutated. Older writers must be stopped before migration.
    public func verifyExternalTransactionArea() async throws -> Bool {
        try await withMutation {
            _ = try await snapshotTree(remoteAbsolute("/"))
            return true
        }
    }

    func withMutation<T>(_ body: () async throws -> T) async throws -> T {
        guard managedWrites else { throw StorageError.notSupported("Remote filesystem writes require a dedicated qualified cooperating namespace") }
        let transaction = try await prepareTransactionRoot()
        try await requireNoLegacyArtifacts(remoteAbsolute("/"))
        let lock = child(transaction, NASFileTransaction.lockName)
        await recoverOwnedLeases(lock: lock)
        if !hasQualifiedExternalArea() {
            try await verifyLockPrimitive(in: transaction)
            markQualifiedExternalArea()
        }
        var record = LeaseRecord(token: UUID().uuidString, pid: getpid(), finished: false)
        let journal = leaseRecords.appendingPathComponent(record.token + ".json")
        try persistLease(record, at: journal)
        let deadline = Date().addingTimeInterval(5)
        var acquired = false
        do {
            while true {
                try Task.checkCancellation()
                do { try await rawMkdir(lock); acquired=true; break }
                catch let error as StorageError where isDuplicateDirectory(error) {
                    guard Date() < deadline else { throw StorageError.serverError(statusCode: 423, message: "Remote lease busy; unverified locks are never removed") }
                    try await Task.sleep(nanoseconds: 200_000_000)
                }
            }
            let local = FileManager.default.temporaryDirectory.appendingPathComponent("remote-fs-owner-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: local) }
            try Data(record.token.utf8).write(to: local, options: .withoutOverwriting)
            try await rawWrite(child(lock, "owner"), local)
            try await requireNoLegacyArtifacts(remoteAbsolute("/"))
            let outcome = try await body()
            // The operation has returned confirmed success. A failed cleanup
            // must not convert success into another network mutation.
            do {
                try await releaseOwned(record, lock: lock)
                try? FileManager.default.removeItem(at: journal)
            } catch {
                record.finished=true
                try? persistLease(record, at: journal)
                Logger.shared.warning(.sync, "Remote operation committed; owned lease cleanup deferred")
            }
            return outcome
        } catch {
            if acquired {
                let finishedRecord = record
                let released = await Task.detached {
                    do { try await self.releaseOwned(finishedRecord, lock: lock); return true }
                    catch { return false }
                }.value
                if released { try? FileManager.default.removeItem(at: journal) }
                else {
                    record.finished=true;try? persistLease(record, at: journal)
                    Logger.shared.warning(.sync, "Remote lease recovery pending; unverified lock retained")
                }
            } else {
                // MKD may have succeeded without a reply. Do not delete an
                // unknown remote lock. Keep journal for the next verified check.
                if (error as? StorageError)?.statusCode == 423 { try? FileManager.default.removeItem(at: journal) }
                else { record.finished=true;try? persistLease(record, at: journal) }
            }
            throw error
        }
    }
}
