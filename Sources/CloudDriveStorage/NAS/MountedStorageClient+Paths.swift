import Foundation
import CloudDriveContracts
import CloudDriveSupport
import NetFS
import UniformTypeIdentifiers
import CryptoKit

extension MountedStorageClient {
    func resolveMountURL(for remotePath: String) throws -> URL {
        let mountPath = try ensureMounted()
        let root = URL(fileURLWithPath: mountPath).standardizedFileURL.resolvingSymlinksInPath()
        func components(_ value: String) throws -> [String] {
            let parts = value.split(separator: "/", omittingEmptySubsequences: true).map(String.init)
            guard parts.allSatisfy(NASFileTransaction.validComponent) else { throw StorageError.invalidOperation }
            return parts
        }
        func checked(_ parts: [String], under parent: URL) throws -> URL {
            var current = parent
            for part in parts {
                current = current.appendingPathComponent(part, isDirectory: false)
                _ = try NASFileTransaction.statItem(current) // reject existing symlinks
            }
            return current.standardizedFileURL
        }
        let base = try checked(components(mountedSubpath), under: root)
        let candidate = try checked(components(remotePath), under: base)
        guard candidate.path == base.path || candidate.path.hasPrefix(base.path + "/") else { throw StorageError.invalidOperation }
        return candidate
    }

    /// Derive a sibling transaction area only on the verified mounted export.
    /// Checking device identity and listed components prevents crossing a
    /// nested volume, following links, or accepting an unlisted SMB alias.
    func mountedTransactionRoot(dataRoot: URL) throws -> URL {
        guard managedWrites else { throw StorageError.notSupported("NAS writes require a validated dedicated cooperating namespace") }
        let mount = URL(fileURLWithPath: try ensureMounted()).standardizedFileURL
        let parts = mountedSubpath.split(separator: "/").map(String.init)
        guard !parts.isEmpty, dataRoot.path.hasPrefix(mount.path + "/") else {
            throw StorageError.notSupported("Mounted NAS writes require a non-root data directory with an external transaction area")
        }
        var current = mount
        for part in parts {
            let entries = try fileManager.contentsOfDirectory(atPath: current.path)
            guard !entries.contains(where: NASFileTransaction.isCryptomatorMarker) else {
                throw StorageError.notSupported("Configured mounted NAS root is inside an existing Cryptomator vault; its external transaction area cannot be proven")
            }
            let matches = entries.filter {
                NASFileTransaction.foldedName($0) == NASFileTransaction.foldedName(part)
            }
            guard matches.count == 1 else { throw StorageError.invalidOperation }
            current = current.appendingPathComponent(matches[0])
            guard let info = try NASFileTransaction.statItem(current), NASFileTransaction.isDirectory(info) else { throw StorageError.invalidOperation }
        }
        let parent = dataRoot.deletingLastPathComponent()
        guard let rootInfo = try NASFileTransaction.statItem(dataRoot), let parentInfo = try NASFileTransaction.statItem(parent),
              NASFileTransaction.isDirectory(rootInfo), NASFileTransaction.isDirectory(parentInfo),
              rootInfo.st_dev == parentInfo.st_dev else { throw StorageError.notSupported("Mounted NAS data root and external transaction directory are not on the same volume") }
        try requireNoMountedLegacyArtifacts(dataRoot)
        let reserved = parent.appendingPathComponent(NASFileTransaction.transactionsName, isDirectory: true)
        let transaction = reserved.appendingPathComponent(NASFileTransaction.namespace("/" + parts.joined(separator: "/")), isDirectory: true)
        for dir in [reserved, transaction] {
            if try NASFileTransaction.statItem(dir) == nil {
                do { try fileManager.createDirectory(at: dir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700]) }
                catch { guard try NASFileTransaction.statItem(dir) != nil else { throw error } }
            }
            guard let info = try NASFileTransaction.statItem(dir), NASFileTransaction.isDirectory(info), info.st_dev == rootInfo.st_dev else {
                throw StorageError.notSupported("Mounted NAS transaction area is not a verified directory on the same volume")
            }
        }
        return transaction
    }

    func requireNoMountedLegacyArtifacts(_ directory: URL) throws {
        guard !(try fileManager.contentsOfDirectory(atPath: directory.path)).contains(where: NASFileTransaction.isReserved) else {
            throw StorageError.serverError(statusCode: 423, message: "Legacy NAS transaction artifact found in data directory; stop older clients and resolve manually")
        }
    }

    func requireNoMountedLegacyAncestors(_ directory: URL, dataRoot: URL) throws {
        var current = directory
        while current.path == dataRoot.path || current.path.hasPrefix(dataRoot.path + "/") {
            if let info = try NASFileTransaction.statItem(current) {
                guard NASFileTransaction.isDirectory(info) else { throw StorageError.invalidOperation }
                try requireNoMountedLegacyArtifacts(current)
            }
            if current.path == dataRoot.path { return }
            current = current.deletingLastPathComponent()
        }
        throw StorageError.invalidOperation
    }

    private func qualifyMountedTransactionArea(_ transaction: URL) throws {
        let probe = transaction.appendingPathComponent("qualification-" + UUID().uuidString)
        try fileManager.createDirectory(at: probe, withIntermediateDirectories: false)
        let a = probe.appendingPathComponent("source"), b = probe.appendingPathComponent("target")
        try fileManager.createDirectory(at: a, withIntermediateDirectories: false)
        try fileManager.createDirectory(at: b, withIntermediateDirectories: false)
        let source = a.appendingPathComponent("payload"), target = b.appendingPathComponent("payload")
        let bytes = Data(UUID().uuidString.utf8)
        try bytes.write(to: source, options: .withoutOverwriting)
        try NASFileTransaction.publish(source, to: target, noReplace: false)
        guard try NASFileTransaction.statItem(source) == nil, try Data(contentsOf: target) == bytes else {
            throw StorageError.notSupported("Mounted NAS external file rename did not verify")
        }
        let directory = a.appendingPathComponent("directory"), moved = b.appendingPathComponent("directory")
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: false)
        try NASFileTransaction.publish(directory, to: moved, noReplace: false)
        guard try NASFileTransaction.statItem(directory) == nil, let movedInfo = try NASFileTransaction.statItem(moved),
              NASFileTransaction.isDirectory(movedInfo) else { throw StorageError.notSupported("Mounted NAS external directory rename did not verify") }
        try fileManager.removeItem(at: target)
        try fileManager.removeItem(at: moved)
        try fileManager.removeItem(at: a)
        try fileManager.removeItem(at: b)
        try fileManager.removeItem(at: probe)
    }

    func withMountedMutation<T>(dataRoot: URL, _ body: (URL) throws -> T) throws -> T {
        let transaction = try mountedTransactionRoot(dataRoot: dataRoot)
        try requireNoMountedLegacyArtifacts(dataRoot)
        return try NASFileTransaction.withMutation(root: transaction, enabled: managedWrites) {
            try requireNoMountedLegacyArtifacts(dataRoot)
            if !hasQualifiedExternalArea() {
                try qualifyMountedTransactionArea(transaction)
                markQualifiedExternalArea()
            }
            return try body(transaction)
        }
    }

    public func verifyExternalTransactionArea() async throws -> Bool {
        let root = try resolveMountURL(for: "/")
        return try withMountedMutation(dataRoot: root) { _ in
            _ = try snapshotMountedTree(root)
            return true
        }
    }

}
