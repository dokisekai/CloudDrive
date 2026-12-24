import Foundation
import CryptoKit
import SQLite3
#if canImport(CloudDrivePersistence)
import CloudDrivePersistence
#endif

func runUpgradeReadinessRegressionTests() throws {
    struct Failure: Error {}
    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("CloudDriveUpgradeFixture-" + UUID().uuidString, isDirectory: true)
    let vaultID = "synthetic-upgrade-fixture"
    let hash = SHA256.hash(data: Data(vaultID.utf8)).map { String(format: "%02x", $0) }.joined()
    let vault = root.appendingPathComponent("Vaults/" + hash, isDirectory: true)
    try fm.createDirectory(at: vault, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: root) }
    let schemaVersion = 23

    func db(_ dir: URL, _ name: String, _ sql: String) throws -> OpaquePointer {
        var handle: OpaquePointer?
        guard sqlite3_open(dir.appendingPathComponent(name).path, &handle) == SQLITE_OK, let handle else { throw Failure() }
        do { try execute(handle, sql) } catch { sqlite3_close(handle); throw error }
        return handle
    }
    func execute(_ handle: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(handle, sql, nil, nil, nil) == SQLITE_OK else { throw Failure() }
    }
    func create(_ dir: URL, _ name: String, _ sql: String) throws {
        sqlite3_close(try db(dir, name, sql))
    }
    func check(domainIDs: [String] = [], decrypt: (String) -> String? = { $0 }) throws {
        try UpgradeReadinessInspector.validate(groupDirectory: root, schemaVersion: schemaVersion, domainIDs: domainIDs, decryptRegistry: decrypt)
    }
    func reject(_ expected: UpgradeReadinessInspector.Refusal, decrypt: (String) -> String? = { $0 }) throws {
        do { try check(decrypt: decrypt); throw Failure() }
        catch let reason as UpgradeReadinessInspector.Refusal { guard reason == expected else { throw Failure() } }
    }

    try create(root, "registry.db", """
        CREATE TABLE kv(key TEXT PRIMARY KEY, encrypted_value TEXT NOT NULL, updated_at REAL);
        INSERT INTO kv VALUES ('saved_vaults', '[{"id":"synthetic-upgrade-fixture"}]', 0);
        INSERT INTO kv VALUES ('vault_config_retired-legacy', 'not-a-v2-envelope', 0);
        INSERT INTO kv VALUES ('vault_config_synthetic-upgrade-fixture', '{"id":"synthetic-upgrade-fixture"}', 0);
        """)
    try create(root, "credentials.db", "CREATE TABLE credentials(key TEXT PRIMARY KEY, encrypted_value TEXT NOT NULL, updated_at REAL)")
    let queueTables = ["sync_queue", "sync_commit_journal", "sync_quarantined_journals", "sync_relocation_gates", "sync_local_only_payloads", "sync_wal_legacy_links", "sync_queue_move_sources", "sync_queue_dependencies", "sync_queue_dependency_edges"]
    try create(vault, "sync_queue.db", queueTables.map { "CREATE TABLE \($0)(id TEXT);" }.joined())
    try create(vault, "sync_metadata.db", "CREATE TABLE sync_metadata(sync_status TEXT); INSERT INTO sync_metadata VALUES ('synced');")
    try create(vault, "vfs.db", "CREATE TABLE vault_info(vault_id TEXT); INSERT INTO vault_info VALUES ('synthetic-upgrade-fixture');" +
               ["directories", "files", "vault_settings"].map { "CREATE TABLE \($0)(id TEXT);" }.joined())
    let sync = try db(vault, "sync_v2.db", """
        PRAGMA journal_mode=WAL; PRAGMA wal_autocheckpoint=0; PRAGMA user_version=\(schemaVersion);
        CREATE TABLE sync_operations_wal(phase TEXT);
        CREATE TABLE sync_items(sync_status TEXT);
        CREATE TABLE item_generations(payload_path TEXT,is_dirty INTEGER,confirmed_at REAL);
        CREATE TABLE sync_tombstones(remote_confirmed INTEGER);
        CREATE TABLE sync_namespace_acceptances(state TEXT);
        CREATE TABLE cache_leases(expires_at REAL);
        INSERT INTO sync_operations_wal VALUES ('succeeded');
        INSERT INTO sync_items VALUES ('cloudOnly');
        """)
    defer { sqlite3_close(sync) }
    func digestAll() throws -> [String: Data] {
        var digests: [String: Data] = [:]
        let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: [.isRegularFileKey])!
        for case let file as URL in enumerator {
            if try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true {
                digests[file.path] = Data(SHA256.hash(data: try Data(contentsOf: file)))
            }
        }
        return digests
    }
    let before = try digestAll()
    try check()
    guard try digestAll() == before else { throw Failure() }
    try reject(.registryKeyUnavailable, decrypt: { _ in nil })
    try check(domainIDs: ["vault-" + vaultID], decrypt: { $0 == "not-a-v2-envelope" ? nil : $0 })
    do { try check(domainIDs: ["vault-unregistered"]); throw Failure() }
    catch UpgradeReadinessInspector.Refusal.orphanDomain {}
    guard try digestAll() == before else { throw Failure() }
    try execute(sync, "INSERT INTO sync_operations_wal VALUES ('sending');")
    let dirtyWAL = try digestAll()
    try reject(.unsettledOperations)
    guard try digestAll() == dirtyWAL else { throw Failure() }
    try execute(sync, "DELETE FROM sync_operations_wal WHERE phase='sending'; INSERT INTO item_generations VALUES ('fixture',1,NULL);")
    try reject(.unsettledOperations)
    try execute(sync, "DELETE FROM item_generations; PRAGMA user_version=24;")
    try reject(.incompatibleSchema)
    try execute(sync, "PRAGMA user_version=22;")
    try reject(.incompatibleSchema)
    try execute(sync, "PRAGMA user_version=23;")
    let queue = try db(vault, "sync_queue.db", "INSERT INTO sync_queue VALUES ('pending');")
    defer { sqlite3_close(queue) }
    try reject(.unsettledOperations)
    try execute(queue, "DELETE FROM sync_queue;")
    let stage = vault.appendingPathComponent("pending_uploads", isDirectory: true)
    try fm.createDirectory(at: stage, withIntermediateDirectories: false)
    let file = stage.appendingPathComponent("unsettled.txt")
    try Data("test only".utf8).write(to: file)
    try reject(.unconfirmedPayload)
    try fm.removeItem(at: file)
    let live = try db(root, "live_transfers.db", "CREATE TABLE live_progress(updated REAL); INSERT INTO live_progress VALUES (\(Date().timeIntervalSince1970));")
    defer { sqlite3_close(live) }
    try reject(.unsettledOperations)
    try execute(live, "DELETE FROM live_progress;")
    let finder = vault.appendingPathComponent("FileProvider", isDirectory: true)
    try fm.createDirectory(at: finder, withIntermediateDirectories: false)
    let finderState = finder.appendingPathComponent("state.json")
    try Data(#"{"containers":{},"materialized":[],"permanentTrashDeletions":["test"]}"#.utf8).write(to: finderState)
    try reject(.unsettledOperations)
    try Data(#"{"containers":{},"materialized":[],"unexpected":true}"#.utf8).write(to: finderState)
    try reject(.incompatibleSchema)
    try Data(#"{"containers":{},"materialized":[]}"#.utf8).write(to: finderState)
    try check()
    let vfs = try db(vault, "vfs.db", "UPDATE vault_info SET vault_id='wrong-fixture';")
    defer { sqlite3_close(vfs) }
    try reject(.vaultIdentityInvalid)
    try execute(vfs, "UPDATE vault_info SET vault_id='synthetic-upgrade-fixture';")
    try check()
    print("  ✅ UpgradeReadiness: encrypted-registry refusal, no source writes, WAL snapshot, dirty generation, old/future schema, legacy queue, staged payload, active transfer, Finder state, VFS identity")
}
