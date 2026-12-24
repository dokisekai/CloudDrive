import Foundation
import Darwin
import CloudDriveContracts
import CloudDriveVFS
import CloudDrivePersistence
import CloudDriveSync

public enum VaultConsistencyMode: String, CaseIterable, Sendable { case full, recent }
public enum VaultConsistencyFindingKind: String, Sendable {
    case remoteOnly, remoteMissing, identityMismatch, revisionMismatch, pending, conflict, ignored, unavailable, noBaseline, changedDuringScan
}
public struct VaultConsistencyFinding: Identifiable, Sendable {
    public let id = UUID()
    public let path: String
    public let kind: VaultConsistencyFindingKind
}
public struct VaultConsistencyScanReport: Sendable {
    public let vaultId: String
    public let mode: VaultConsistencyMode
    public let startedAt: Date
    public let finishedAt: Date
    public let recentSince: Date?
    public var checkpointRevision: Int64? = nil
    public var previousCheckpointRevision: Int64? = nil
    public var checkpointAdvanced = false
    public var fellBackToFull = false
    public let requestedDirectories: Int
    public let scannedDirectories: Int
    public let verifiedRevisions: Int
    public var findings: [VaultConsistencyFinding]
    public var incomplete: Bool { findings.contains { [.unavailable, .changedDuringScan].contains($0.kind) } }
}

/// Scanner intentionally accepts metadata-only inventory functions. It cannot
/// perform mutation/reconciliation or read file contents through this API.
public enum VaultNamespaceConsistencyScanner {
    public struct LocalEntry {
        public let item: VirtualFileItem
        public let metadata: FileMetadata?
        public let pending: Bool
        public init(item: VirtualFileItem, metadata: FileMetadata?, pending: Bool = false) { self.item = item; self.metadata = metadata; self.pending = pending }
    }
    private static func fingerprint(_ entries: [LocalEntry]) -> [String] {
        entries.map { e in
            let i = e.item, m = e.metadata
            return [i.id, i.name, i.parentId, i.remotePath ?? "", String(i.isDirectory), String(i.size), String(i.modifiedAt.timeIntervalSince1970), m?.syncStatus.rawValue ?? "", m?.etag ?? "", m?.remoteETag ?? "", String(m?.localModifiedAt?.timeIntervalSince1970 ?? 0), String(m?.lastSyncTime?.timeIntervalSince1970 ?? 0), String(e.pending)].joined(separator: "\u{0}")
        }.sorted()
    }
    public static func scan(vaultId: String, mode: VaultConsistencyMode, since: Date?, selectedDirectories: Set<String>, ancestorDirectories: Set<String>, unresolvedScope: Bool,
                            local: (String) throws -> [LocalEntry], remote: (String, String) async throws -> [VirtualFileItem],
                            ignored: (String, VirtualFileItem) -> Bool) async throws -> VaultConsistencyScanReport {
        let start = Date()
        var findings: [VaultConsistencyFinding] = []
        var scanned = 0, verified = 0
        var visited = Set<String>(), compared = Set<String>()
        var observedLocal: [String: [String]] = [:]
        var frontier: [(String, String, String)] = [("ROOT", "", "")]
        if unresolvedScope { findings.append(.init(path: "/", kind: .unavailable)) }
        if mode == .recent && selectedDirectories.isEmpty { frontier = [] }
        while let (directory, path, remotePath) = frontier.popLast() {
            try Task.checkCancellation()
            guard visited.insert(directory).inserted else { findings.append(.init(path: path, kind: .identityMismatch)); findings.append(.init(path: path, kind: .unavailable)); continue }
            let compare = mode == .full || selectedDirectories.contains(directory)
            let before: [LocalEntry], online: [VirtualFileItem]
            do {
                if compare { before = try local(directory) } else { before = [] }
                online = try await remote(directory, remotePath)
                try Task.checkCancellation()
                if compare, fingerprint(before) != fingerprint(try local(directory)) {
                    findings.append(.init(path: path.isEmpty ? "/" : path, kind: .changedDuringScan)); continue
                }
            } catch is CancellationError { throw CancellationError() }
            catch { findings.append(.init(path: path.isEmpty ? "/" : path, kind: .unavailable)); continue }
            if compare { scanned += 1; compared.insert(directory); observedLocal[directory] = fingerprint(before) }
            let remoteGroups = Dictionary(grouping: online, by: \.name)
            let localGroups = Dictionary(grouping: before, by: { $0.item.name })
            let names = Set(remoteGroups.keys).union(localGroups.keys)
            for name in names.sorted() {
                try Task.checkCancellation()
                let childrenPath = path.isEmpty ? name : "\(path)/\(name)"
                let r = remoteGroups[name] ?? [], l = localGroups[name] ?? []
                guard r.count <= 1, l.count <= 1 else { findings.append(.init(path: childrenPath, kind: .identityMismatch)); if r.contains(where: \.isDirectory) || l.contains(where: { $0.item.isDirectory }) { findings.append(.init(path: childrenPath, kind: .unavailable)) }; continue }
                let remoteItem = r.first, localItem = l.first
                guard let item = remoteItem ?? localItem?.item else { continue }
                if ignored(childrenPath, item) { if compare { findings.append(.init(path: childrenPath, kind: .ignored)) }; if let r = remoteItem, r.isDirectory, selectedDirectories.contains(r.id) { compared.insert(r.id) }; continue }
                if let ri = remoteItem, ri.isDirectory,
                   mode == .full || selectedDirectories.contains(ri.id) || ancestorDirectories.contains(ri.id) {
                    if let remotePath = ri.remotePath { frontier.append((ri.id, childrenPath, remotePath)) }
                    else { findings.append(.init(path: childrenPath, kind: .unavailable)) }
                }
                if !compare { continue }
                if let l = localItem {
                    if l.metadata?.syncStatus == .conflict { findings.append(.init(path: childrenPath, kind: .conflict)); continue }
                    if l.pending || l.metadata?.syncStatus.protectsLocalChanges == true || l.item.syncStatus.protectsLocalChanges { findings.append(.init(path: childrenPath, kind: .pending)); continue }
                    guard let r = remoteItem else { findings.append(.init(path: childrenPath, kind: .remoteMissing)); continue }
                    guard l.item.id == r.id, l.item.isDirectory == r.isDirectory, l.item.remotePath == r.remotePath else { findings.append(.init(path: childrenPath, kind: .identityMismatch)); continue }
                    if r.isDirectory { continue }
                    // Compare only the persisted same remote object's byte validator, never plaintext hashes or mtime guesses.
                    guard let m = l.metadata, m.remotePath == r.remotePath,
                          let baseline = ContentRevision.canonicalStrongETag(m.etag),
                          let current = ContentRevision.canonicalStrongETag(r.etag) else { findings.append(.init(path: childrenPath, kind: .noBaseline)); continue }
                    if ContentRevision.sameStrongETag(baseline, current) && l.item.size == r.size { verified += 1 }
                    else { findings.append(.init(path: childrenPath, kind: .revisionMismatch)) }
                } else { findings.append(.init(path: childrenPath, kind: .remoteOnly)) }
            }
        }
        for (id, baseline) in observedLocal {
            try Task.checkCancellation()
            do { if fingerprint(try local(id)) != baseline { findings.append(.init(path: "/", kind: .changedDuringScan)) } }
            catch { findings.append(.init(path: "/", kind: .unavailable)) }
        }
        if mode == .recent && !selectedDirectories.isSubset(of: compared) { findings.append(.init(path: "/", kind: .unavailable)) }
        return .init(vaultId: vaultId, mode: mode, startedAt: start, finishedAt: Date(), recentSince: since,
                     requestedDirectories: mode == .full ? scanned : selectedDirectories.count,
                     scannedDirectories: scanned, verifiedRevisions: verified, findings: findings)
    }
}

/// Local-only compare-and-swap checkpoint with cross-process locking. No lock
/// is held during network IO. Invalid/mismatched checkpoint forces full scan.
public struct VaultScanCheckpoint: Codable, Equatable, Sendable {
    public let schema: Int
    public let identity: String
    public let revision: Int64
    public let prefixDigest: String
    public let startedAt: Date
    public init(identity: String, revision: Int64, prefixDigest: String, startedAt: Date) {
        self.schema = 1; self.identity = identity; self.revision = revision; self.prefixDigest = prefixDigest; self.startedAt = startedAt
    }
}
public struct VaultScanCheckpointStore {
    public let directory: URL
    public init(directory: URL) { self.directory = directory }
    private var file: URL { directory.appendingPathComponent("remote-consistency-checkpoint.json") }
    private func withLock<T>(_ body: () throws -> T) throws -> T {
        let lock = directory.appendingPathComponent("remote-consistency-checkpoint.lock")
        let fd = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw StorageError.invalidOperation }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw StorageError.invalidOperation }
        defer { _ = flock(fd, LOCK_UN) }
        return try body()
    }
    private func bytes() throws -> Data? {
        let fd = open(file.path, O_RDONLY | O_NOFOLLOW)
        if fd < 0 && errno == ENOENT { return nil }
        guard fd >= 0 else { throw StorageError.invalidOperation }
        let h = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? h.close() }
        var statBuffer = stat()
        guard fstat(fd, &statBuffer) == 0, statBuffer.st_mode & S_IFMT == S_IFREG, statBuffer.st_size <= 16384 else { throw StorageError.invalidOperation }
        return try h.readToEnd() ?? Data()
    }
    public func load() throws -> (checkpoint: VaultScanCheckpoint?, token: Data?) {
        try withLock {
            let raw = try bytes()
            let checkpoint = raw.flatMap { try? JSONDecoder().decode(VaultScanCheckpoint.self, from: $0) }
            return (checkpoint?.schema == 1 && (checkpoint?.revision ?? -1) >= 0 ? checkpoint : nil, raw)
        }
    }
    public func advance(expected: Data?, to checkpoint: VaultScanCheckpoint) throws -> Bool {
        try withLock {
            try Task.checkCancellation()
            guard try bytes() == expected else { return false }
            let data = try JSONEncoder().encode(checkpoint)
            let stage = directory.appendingPathComponent(".remote-consistency-" + UUID().uuidString)
            let fd = open(stage.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
            guard fd >= 0 else { throw StorageError.invalidOperation }
            let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
            defer { try? handle.close(); try? FileManager.default.removeItem(at: stage) }
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try Task.checkCancellation()
            guard rename(stage.path, file.path) == 0 else { throw StorageError.invalidOperation }
            return true
        }
    }
}

public extension VirtualFileSystem {
    func scanVaultConsistency(mode: VaultConsistencyMode) async throws -> VaultConsistencyScanReport {
        guard let vaultId = currentVaultId, let manager = SyncManager.existingForDiagnostics(vaultId), let provider = activeProvider,
              provider.vaultId == vaultId, let info = try database.getVaultInfo(), info.vaultId == vaultId,
              let directory = manager.diagnosticVFSDirectory, let connection = storageClient?.retryIdentity else { throw StorageError.notConfigured }
        let db = database
        let checkpointStore = VaultScanCheckpointStore(directory: directory)
        let prior = try checkpointStore.load()
        let startedAt = Date()
        let window = try manager.diagnosticChangeWindow(after: mode == .recent ? prior.checkpoint?.revision : nil)
        let identity = ContentRevision.digest(vaultId + "\0" + connection + "\0" + info.basePath + "\0" + window.databaseIdentity)
        let validPrior = prior.checkpoint.flatMap { cp in
            cp.identity == identity && cp.revision <= window.upperRevision && cp.prefixDigest == window.priorPrefixDigest && window.intervalContinuous ? cp : nil
        }
        var actual = mode
        if mode == .recent && validPrior == nil { actual = .full }
        var selected = Set<String>(), ancestors = Set<String>(), unresolved = false
        if actual == .recent {
            let metadata = Dictionary(try manager.getAllMetadataPersistent().map { ($0.fileId, $0) }, uniquingKeysWith: { first, _ in first })
            for event in window.changes {
                let id = event.objectId
                if let old = event.oldParentId { selected.insert(old) }
                if let current = event.currentParentId { selected.insert(current) }
                if id == "ROOT" { selected.insert("ROOT"); continue }
                // Include both original and resolved parent evidence. A retired
                // object without old/current parent cannot narrow scope safely.
                let resolved = (try? db.resolveCurrentItemIdentifier(id)) ?? id
                if let dir = try db.getDirectory(id: resolved) { selected.insert(dir.id); selected.insert(dir.parentId ?? "ROOT") }
                else if let file = try db.getFile(id: resolved) { selected.insert(file.parentId) }
                else if let item = metadata[id] ?? metadata[resolved] { selected.insert(item.parentId) }
                else if event.currentParentId == nil && event.oldParentId == nil { unresolved = true }
            }
            // Resolve each directory's current ancestry. Missing/deleted or
            // unmapped parent means full-root fallback, not an apparently clean partial scan.
            for id in selected {
                var cursor = id, chain = Set<String>()
                while cursor != "ROOT" {
                    guard chain.insert(cursor).inserted, let dir = try db.getDirectory(id: cursor) else { unresolved = true; break }
                    cursor = dir.parentId ?? "ROOT"; ancestors.insert(cursor)
                }
            }
            if unresolved { actual = .full; selected.removeAll(); ancestors.removeAll(); unresolved = false }
        }
        let direct = provider as? DirectMappingVFSProvider
        let encrypted = provider as? EncryptedVFSProvider
        guard direct != nil || encrypted != nil else { throw StorageError.notConfigured }
        var report = try await VaultNamespaceConsistencyScanner.scan(vaultId: vaultId, mode: actual, since: validPrior?.startedAt, selectedDirectories: selected, ancestorDirectories: ancestors, unresolvedScope: unresolved, local: { id in
            let pending = try manager.diagnosticPendingObjects()
            return try db.listChildren(parentId: id).map { item in
                .init(item: item, metadata: try manager.getMetadataPersistent(fileId: item.id), pending: pending.contains(item.id))
            }
        }, remote: { id, path in
            guard self.currentVaultId == vaultId, self.activeProvider?.vaultId == vaultId else { throw StorageError.notConfigured }
            if let encrypted { return try await encrypted.cryptomatorFormat.diagnosticDirectoryInventory(directoryId: id) }
            guard let direct else { throw StorageError.notConfigured }
            let base = id == "ROOT" ? direct.storagePath : path
            guard !base.isEmpty else { throw StorageError.invalidOperation }
            return try await direct.storageClient.listDirectoryMetadata(path: base).map { r in
                let name = r.displayName
                guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else { throw StorageError.invalidOperation }
                let full = base.hasSuffix("/") ? base + name : base + "/" + name
                return VirtualFileItem(id: full, name: name, isDirectory: r.isDirectory, size: r.contentLength,
                    modifiedAt: r.lastModified ?? .distantPast, parentId: id, remotePath: full, etag: r.etag)
            }
        }, ignored: { path, item in
            IgnoreRuleEngine.shared.shouldIgnore(path: path, name: item.name, isDirectory: item.isDirectory, vaultId: vaultId)
        })
        if self.currentVaultId != vaultId {
            report.findings.append(.init(path: "/", kind: .changedDuringScan))
        }
        report.previousCheckpointRevision = validPrior?.revision
        report.checkpointRevision = window.upperRevision
        report.fellBackToFull = actual != mode
        // New events beyond the captured start boundary remain eligible next time.
        // Snapshot instability is conservative: do not advance until a complete scan.
        if !report.incomplete {
            try Task.checkCancellation()
            let end = try manager.diagnosticChangeWindow(after: window.upperRevision)
            guard end.databaseIdentity == window.databaseIdentity, end.priorPrefixDigest == window.prefixDigest, end.upperRevision >= window.upperRevision, end.intervalContinuous,
                  self.currentVaultId == vaultId, self.storageClient?.retryIdentity == connection else {
                report.findings.append(.init(path: "/", kind: .changedDuringScan)); return report
            }
            report.checkpointAdvanced = try checkpointStore.advance(expected: prior.token, to: .init(identity: identity, revision: window.upperRevision, prefixDigest: window.prefixDigest, startedAt: startedAt))
            if !report.checkpointAdvanced { report.findings.append(.init(path: "/", kind: .changedDuringScan)) }
        }
        return report
    }
}
