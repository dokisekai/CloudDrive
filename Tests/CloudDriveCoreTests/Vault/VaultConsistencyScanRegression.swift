import Foundation
import CloudDriveCore
import CloudDriveContracts
import CloudDriveCrypto
import CloudDriveStorage
import CloudDriveSync
import CloudDriveVaultFormat

func runVaultConsistencyScanRegression() async throws {
    func require(_ condition: Bool, _ message: String) throws {
        guard condition else { print("FAIL: " + message); throw StorageError.invalidOperation }
    }
    func item(_ id: String, _ name: String, _ parent: String, dir: Bool = false, tag: String? = nil) -> VirtualFileItem {
        VirtualFileItem(id: id, name: name, isDirectory: dir, size: dir ? 0 : 3, modifiedAt: .distantPast, parentId: parent, remotePath: "/" + id, etag: tag)
    }
    func local(_ item: VirtualFileItem, _ state: SyncStatus = .synced, _ tag: String? = nil, pending: Bool = false) -> VaultNamespaceConsistencyScanner.LocalEntry {
        .init(item: item, metadata: FileMetadata(fileId: item.id, name: item.name, parentId: item.parentId, isDirectory: item.isDirectory, syncStatus: state, remotePath: item.remotePath, size: item.size, etag: tag), pending: pending)
    }
    let a = item("A", "A", "ROOT", dir: true), b = item("B", "B", "A", dir: true), c = item("C", "C", "ROOT", dir: true)
    let good = item("good", "good", "B", tag: "\"match\""), missing = item("missing", "missing", "B"), dirty = item("dirty", "dirty", "B"), conflict = item("conflict", "conflict", "B"), ignored = item("ignored", "ignored", "B"), remoteOnly = item("remote", "remote", "B"), changed = item("changed", "changed", "B", tag: "\"new\""), weak = item("weak", "weak", "B", tag: "W/\"old\"")
    let localEntries = ["ROOT":[local(a), local(c)], "A":[local(b)], "B":[local(good,.synced,"\"match\""),local(missing),local(dirty,.pendingUpload),local(conflict,.conflict),local(ignored),local(changed,.synced,"\"old\""),local(weak,.synced,"\"old\"")], "C":[]]
    let remoteEntries = ["ROOT":[a,c], "A":[b], "B":[good,remoteOnly,changed,weak], "C":[]]
    var calls: [String] = []
    let result = try await VaultNamespaceConsistencyScanner.scan(vaultId: "fixture", mode: .full, since: nil, selectedDirectories: [], ancestorDirectories: [], unresolvedScope: false, local: { localEntries[$0] ?? [] }, remote: { id,_ in calls.append(id); return remoteEntries[id] ?? [] }, ignored: { _, entry in entry.id == "ignored" })
    try require(result.scannedDirectories == 4 && result.verifiedRevisions == 1 && !result.incomplete, "full nested scan")
    try require(Set(result.findings.map(\.kind.rawValue)) == Set(["remoteMissing","remoteOnly","pending","conflict","ignored","revisionMismatch","noBaseline"]), "distinct finding classes")
    calls.removeAll()
    let incremental = try await VaultNamespaceConsistencyScanner.scan(vaultId: "fixture", mode: .recent, since: Date(), selectedDirectories: ["B"], ancestorDirectories: ["ROOT","A"], unresolvedScope: false, local: { localEntries[$0] ?? [] }, remote: { id,_ in calls.append(id); return remoteEntries[id] ?? [] }, ignored: { _, entry in entry.id == "ignored" })
    try require(calls == ["ROOT","A","B"] && incremental.scannedDirectories == 1 && !incremental.incomplete, "incremental visits ancestors, excludes unrelated C")
    let offline = try await VaultNamespaceConsistencyScanner.scan(vaultId: "fixture", mode: .full, since: nil, selectedDirectories: [], ancestorDirectories: [], unresolvedScope: false, local: { localEntries[$0] ?? [] }, remote: { id,_ in if id == "B" { throw StorageError.networkError("offline") }; return remoteEntries[id] ?? [] }, ignored: { _,_ in false })
    try require(offline.incomplete && !offline.findings.contains(where: { $0.kind == .remoteMissing && $0.path.hasPrefix("A/B/") }), "offline not remote absence")
    let noChanges = try await VaultNamespaceConsistencyScanner.scan(vaultId: "fixture", mode: .recent, since: Date(), selectedDirectories: [], ancestorDirectories: [], unresolvedScope: false, local: { _ in throw StorageError.invalidOperation }, remote: { _,_ in throw StorageError.invalidOperation }, ignored: { _,_ in false })
    try require(noChanges.scannedDirectories == 0 && !noChanges.incomplete, "zero known changes, no remote requests")
    let temp = FileManager.default.temporaryDirectory.appendingPathComponent("cd-checkpoint-fixture-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: temp) }
    let store = VaultScanCheckpointStore(directory: temp)
    let initial = try store.load(), cp = VaultScanCheckpoint(identity: "fixture", revision: 42, prefixDigest: "fixture", startedAt: Date())
    try require(initial.checkpoint == nil, "new checkpoint absent")
    let advanced = try store.advance(expected: initial.token, to: cp)
    try require(advanced, "initial atomic checkpoint")
    let loaded = try store.load()
    try require(loaded.checkpoint == cp, "durable exact checkpoint")
    let raced = try store.advance(expected: initial.token, to: .init(identity: "fixture", revision: 50, prefixDigest: "next", startedAt: Date()))
    try require(!raced, "stale concurrent checkpoint CAS rejected")
    // Persistent change log: upper boundary is captured before later events.
    let vid = "scan-regression-" + UUID().uuidString
    let service = SyncService(vaultId: vid, automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let manager = SyncManager(service: service)
    guard let db = service.syncDatabase else { throw StorageError.notConfigured }
    try db.execute(sql: "INSERT INTO sync_change_log(vault_id,object_id,change_type,changed_at,old_parent_id) VALUES ('\(vid)','moved','updated',1,'A');")
    let first = try manager.diagnosticChangeWindow(after: nil)
    try db.execute(sql: "INSERT INTO sync_change_log(vault_id,object_id,change_type,changed_at,old_parent_id) VALUES ('\(vid)','removed','deleted',2,'B');")
    try db.execute(sql: "INSERT INTO sync_change_log(vault_id,object_id,change_type,changed_at,old_parent_id) VALUES ('other-test-vault','irrelevant','added',3,'ROOT');")
    let second = try manager.diagnosticChangeWindow(after: first.upperRevision)
    try require(second.priorPrefixDigest == first.prefixDigest && second.upperRevision > first.upperRevision && second.changes.count == 1 && second.changes.first?.oldParentId == "B", "bounded high water and vault isolation")
    try db.execute(sql: "DELETE FROM sync_change_log WHERE vault_id='\(vid)' AND object_id='moved';")
    let trimmed = try manager.diagnosticChangeWindow(after: first.upperRevision)
    try require(trimmed.priorPrefixDigest != first.prefixDigest, "trimmed history invalidates checkpoint")
    let scanDir = temp.appendingPathComponent("vault")
    try FileManager.default.createDirectory(at: scanDir, withIntermediateDirectories: true)
    let key = try VFSEncryption().generateMasterKey().0
    let format = CryptomatorFormat(masterkey: key, storageClient: LocalStorageClient(), basePath: scanDir.path, shorteningThreshold: 40)
    let dir = try await format.createDirectory(name: "nested", parentDirId: Data())
    let file = temp.appendingPathComponent("source")
    try Data("abc".utf8).write(to: file)
    let longName = String(repeating: "longname", count: 8)
    _ = try await format.uploadFile(localURL: file, name: longName, parentDirId: format.dirIdData(from: dir.id), mode: .createIfAbsent)
    let root = try await format.diagnosticDirectoryInventory(directoryId: "ROOT")
    try require(root.count == 1 && root.first?.id == dir.id, "fresh encrypted directory ID")
    let nested = try await format.diagnosticDirectoryInventory(directoryId: dir.id)
    try require(nested.count == 1 && nested.first?.name == longName && nested.first?.size == 3, "shortened encrypted inventory plaintext name and size")
    print("Vault consistency scan: nested full, incremental scope, offline, distinct statuses, checkpoint CAS, encrypted inventory passed")
}
