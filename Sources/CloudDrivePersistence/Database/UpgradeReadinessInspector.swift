import Foundation
import CryptoKit
import SQLite3

/// Strict upgrade admission. The production app supplies the existing App
/// Group directory and a noninteractive, read-only registry decryptor.
/// Nothing in this reader opens or initializes the normal data singletons.
public enum UpgradeReadinessInspector {
    public enum Refusal: String, Error {
        case missingEvidence = "missing-evidence"
        case unsafeFilesystem = "unsafe-filesystem"
        case incompatibleSchema = "incompatible-schema"
        case storeUnreadable = "store-unreadable"
        case registryUnreadable = "registry-unreadable"
        case registryKeyUnavailable = "registry-envelope-unavailable"
        case registryListInvalid = "registry-list-invalid"
        case registryConfigMissing = "registry-config-missing"
        case registryConfigUnavailable = "registry-config-unavailable"
        case registryConfigInvalid = "registry-config-invalid"
        case vaultIdentityInvalid = "vault-identity-invalid"
        case orphanDomain = "orphan-domain"
        case unsettledOperations = "unsettled-operations"
        case unconfirmedPayload = "unconfirmed-payload"
        case changedDuringInspection = "changed-during-inspection"
    }

    private struct VaultRecord: Decodable { let id: String }
    private struct FinderSnapshot: Decodable { let sequence: UInt64; let versions: [String: Data] }
    private struct FinderContainer: Decodable { let current: FinderSnapshot; let history: [FinderSnapshot] }
    private struct FinderRetentionDelivery: Decodable { let token: UUID; let pinned: Bool; let requestNativeDownload: Bool }
    private struct FinderState: Decodable {
        let containers: [String: FinderContainer]
        let materialized: Set<String>
        let permanentTrashDeletions: Set<String>?
        let retentionDeliveries: [String: FinderRetentionDelivery]?
        let presentationBuilds: [String: Int]?
        let presentationSignalBuild: Int?
        let pendingPolicyRefresh: Set<String>?
        let recentPresentationDirectories: [String: Date]?
    }

    public static func validate(groupDirectory: URL, schemaVersion: Int,
                                domainIDs: [String] = [],
                                validateRegistry: (String, Bool) -> Bool = { _, _ in true },
                                decryptRegistry: (String) -> String?) throws {
        let inspection = try Inspection()
        try inspection.validate(groupDirectory: groupDirectory, schemaVersion: schemaVersion,
                                domainIDs: domainIDs, validateRegistry: validateRegistry, decryptRegistry: decryptRegistry)
    }

    private final class Inspection {
        let fm = FileManager.default
        let scratch: URL
        // Compare the original sources again after every store has been read.
        // A caller must additionally exclude writers across the upgrade.
        private var observed: [URL: Stamp?] = [:]

        init() throws {
            scratch = fm.temporaryDirectory.appendingPathComponent("CloudDriveUpgradeInspection-" + UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: scratch, withIntermediateDirectories: false,
                                   attributes: [.posixPermissions: 0o700])
        }
        deinit { try? fm.removeItem(at: scratch) }

        private struct Stamp: Equatable {
            let size: UInt64
            let inode: UInt64
            let modified: Date
            let type: FileAttributeType
        }

        private func stamp(_ url: URL) throws -> Stamp? {
            let a: [FileAttributeKey: Any]
            do { a = try fm.attributesOfItem(atPath: url.path) }
            catch let error as NSError {
                if error.domain == NSCocoaErrorDomain && (error.code == NSFileNoSuchFileError || error.code == NSFileReadNoSuchFileError) { return nil }
                throw Refusal.unsafeFilesystem
            }
            guard let type = a[.type] as? FileAttributeType, let size = (a[.size] as? NSNumber)?.uint64Value,
                  let inode = (a[.systemFileNumber] as? NSNumber)?.uint64Value,
                  let modified = a[.modificationDate] as? Date,
                  type == .typeRegular || type == .typeDirectory else { throw Refusal.unsafeFilesystem }
            return Stamp(size: size, inode: inode, modified: modified, type: type)
        }

        private func observe(_ url: URL) throws -> Stamp? {
            let current = try stamp(url)
            if let previous = observed[url], previous != current { throw Refusal.changedDuringInspection }
            observed.updateValue(current, forKey: url)
            return current
        }

        private func requireDirectory(_ url: URL) throws {
            guard try observe(url)?.type == .typeDirectory else { throw Refusal.missingEvidence }
        }

        private func requireAbsent(_ url: URL) throws {
            guard try observe(url) == nil else { throw Refusal.incompatibleSchema }
        }

        /// Open only a private copy. sqlite3 in read-only WAL mode may create
        /// or update a shared-memory index; never open the actual source DB.
        private func database(_ url: URL, required: Bool = true) throws -> ReadDatabase? {
            guard let source = try observe(url) else {
                if required { throw Refusal.missingEvidence }
                // A stray WAL or rollback journal without a main DB is not clean.
                for suffix in ["-wal", "-shm", "-journal"] { try requireAbsent(URL(fileURLWithPath: url.path + suffix)) }
                return nil
            }
            guard source.type == .typeRegular else { throw Refusal.unsafeFilesystem }
            let copyDir = scratch.appendingPathComponent(UUID().uuidString, isDirectory: true)
            try fm.createDirectory(at: copyDir, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            let copy = copyDir.appendingPathComponent("store.db")
            let wal = URL(fileURLWithPath: url.path + "-wal")
            let shm = URL(fileURLWithPath: url.path + "-shm")
            let walStamp = try observe(wal)
            _ = try observe(shm)
            try requireAbsent(URL(fileURLWithPath: url.path + "-journal"))
            do {
                try fm.copyItem(at: url, to: copy)
                if let walStamp {
                    guard walStamp.type == .typeRegular else { throw Refusal.unsafeFilesystem }
                    try fm.copyItem(at: wal, to: URL(fileURLWithPath: copy.path + "-wal"))
                }
            } catch { throw Refusal.storeUnreadable }
            guard try observe(url) == source, try observe(wal) == walStamp else { throw Refusal.changedDuringInspection }
            let reader = try ReadDatabase(copy)
            guard try reader.rows("PRAGMA quick_check") == ["ok"] else { throw Refusal.storeUnreadable }
            return reader
        }

        func validate(groupDirectory: URL, schemaVersion: Int, domainIDs: [String], validateRegistry: (String, Bool) -> Bool,
                      decryptRegistry: (String) -> String?) throws {
            try requireDirectory(groupDirectory)
            guard let registry = try database(groupDirectory.appendingPathComponent("registry.db")),
                  try registry.rows("PRAGMA user_version") == ["0"],
                  let stored = try registry.rows("SELECT encrypted_value FROM kv WHERE key='saved_vaults'").only else {
                throw Refusal.registryUnreadable
            }
            guard let plain = decryptRegistry(stored) else { throw Refusal.registryKeyUnavailable }
            guard validateRegistry(plain, true), let data = plain.data(using: .utf8),
                  let vaults = try? JSONDecoder().decode([VaultRecord].self, from: data) else { throw Refusal.registryListInvalid }
            let ids = vaults.map(\.id)
            guard Set(ids).count == ids.count, ids.allSatisfy({ !$0.isEmpty }) else { throw Refusal.registryListInvalid }
            guard Set(domainIDs).isSubset(of: Set(ids.map { "vault-" + $0 })) else { throw Refusal.orphanDomain }
            // A successfully authenticated saved_vaults is authoritative in
            // VaultRegistry.loadVaults. Old per-vault orphan configs may remain
            // after historical tests/removals; they must neither block upgrade
            // nor be decrypted, restored, rewritten or deleted here. Every
            // registered ID must still have its matching authenticated config.
            for id in ids {
                guard let encoded = try registry.rows("SELECT encrypted_value FROM kv WHERE key=?", parameter: "vault_config_" + id).only else {
                    throw Refusal.registryConfigMissing
                }
                guard let decoded = decryptRegistry(encoded) else { throw Refusal.registryConfigUnavailable }
                guard validateRegistry(decoded, false), let json = decoded.data(using: .utf8),
                      (try? JSONDecoder().decode(VaultRecord.self, from: json))?.id == id else {
                    throw Refusal.registryConfigInvalid
                }
            }

            if let credentials = try database(groupDirectory.appendingPathComponent("credentials.db"), required: !ids.isEmpty) {
                // Only inspect schema/integrity; never decode storage passwords.
                guard try credentials.rows("PRAGMA user_version") == ["0"] else { throw Refusal.incompatibleSchema }
                _ = try credentials.rows("SELECT COUNT(*) FROM credentials WHERE encrypted_value IS NULL OR length(encrypted_value)=0").requireZero()
            }
            if let live = try database(groupDirectory.appendingPathComponent("live_transfers.db"), required: false) {
                // Stale heartbeats may remain after a graceful stop. A future
                // or fresh timestamp is not proof of quiescence.
                let cutoff = Date().timeIntervalSince1970 - 30
                try live.rows("SELECT COUNT(*) FROM live_progress WHERE updated IS NULL OR updated >= \(cutoff)").requireZero()
            }
            // Global legacy queue/staging may contain activity outside vault
            // namespaces, so inspect it too. Never open unregistered orphan
            // vault directories: the normal startup must not mutate them.
            try inspectSyncStores(groupDirectory, schemaVersion: schemaVersion, vaultID: nil, required: false)
            let vaultRoot = groupDirectory.appendingPathComponent("Vaults", isDirectory: true)
            if !ids.isEmpty { try requireDirectory(vaultRoot) }
            for id in ids {
                let hash = SHA256.hash(data: Data(id.utf8)).map { String(format: "%02x", $0) }.joined()
                let folder = vaultRoot.appendingPathComponent(hash, isDirectory: true)
                try requireDirectory(folder)
                try inspectSyncStores(folder, schemaVersion: schemaVersion, vaultID: id, required: true)
                try inspectFinderState(folder)
            }
            for (url, previous) in observed {
                guard try stamp(url) == previous else { throw Refusal.changedDuringInspection }
            }
        }

        private func inspectSyncStores(_ root: URL, schemaVersion: Int, vaultID: String?, required: Bool) throws {
            for legacy in ["sync_queue.json", "sync_metadata.json"] { try requireAbsent(root.appendingPathComponent(legacy)) }
            if let queue = try database(root.appendingPathComponent("sync_queue.db"), required: required) {
                guard try queue.rows("PRAGMA user_version") == ["0"] else { throw Refusal.incompatibleSchema }
                for table in ["sync_queue", "sync_commit_journal", "sync_quarantined_journals", "sync_relocation_gates",
                              "sync_local_only_payloads", "sync_wal_legacy_links", "sync_queue_move_sources", "sync_queue_dependencies", "sync_queue_dependency_edges"] {
                    try queue.rows("SELECT COUNT(*) FROM \(table)").requireZero()
                }
            }
            if let metadata = try database(root.appendingPathComponent("sync_metadata.db"), required: required) {
                guard try metadata.rows("PRAGMA user_version") == ["0"] else { throw Refusal.incompatibleSchema }
                try metadata.rows("SELECT COUNT(*) FROM sync_metadata WHERE sync_status IS NULL OR sync_status NOT IN ('synced','cloudOnly')").requireZero()
            }
            var cleanPayloadPaths: Set<String> = []
            if let sync = try database(root.appendingPathComponent("sync_v2.db"), required: required) {
                // This version's rollback is application-only and so must
                // never cross a persistent database schema boundary.
                guard try sync.rows("PRAGMA user_version") == [String(schemaVersion)] else { throw Refusal.incompatibleSchema }
                try sync.rows("SELECT COUNT(*) FROM sync_operations_wal WHERE phase IS NULL OR phase NOT IN ('succeeded','cancelled')").requireZero()
                try sync.rows("SELECT COUNT(*) FROM sync_items WHERE sync_status IS NULL OR sync_status NOT IN ('synced','cloudOnly','deleted','evicted')").requireZero()
                try sync.rows("SELECT COUNT(*) FROM item_generations WHERE is_dirty IS NULL OR is_dirty<>0").requireZero()
                try sync.rows("SELECT COUNT(*) FROM sync_tombstones WHERE remote_confirmed IS NULL OR remote_confirmed<>1").requireZero()
                try sync.rows("SELECT COUNT(*) FROM sync_namespace_acceptances WHERE state IS NULL OR state NOT IN ('confirmed','cancelled')").requireZero()
                try sync.rows("SELECT COUNT(*) FROM cache_leases WHERE expires_at IS NULL OR expires_at >= \(Date().timeIntervalSince1970)").requireZero()
                cleanPayloadPaths = Set(try sync.rows("SELECT payload_path FROM item_generations WHERE is_dirty=0 AND confirmed_at IS NOT NULL"))
            }
            if let vfs = try database(root.appendingPathComponent("vfs.db"), required: required) {
                guard try vfs.rows("PRAGMA user_version") == ["0"] else { throw Refusal.incompatibleSchema }
                if let vaultID {
                    guard try vfs.rows("SELECT vault_id FROM vault_info") == [vaultID] else { throw Refusal.vaultIdentityInvalid }
                }
                for table in ["vault_info", "directories", "files", "vault_settings"] {
                    _ = try vfs.rows("SELECT COUNT(*) FROM \(table)")
                }
                // Optional lazy tables: if created, unresolved reservation or
                // namespace projections are not safe to cross an upgrade.
                let tables = Set(try vfs.rows("SELECT name FROM sqlite_master WHERE type='table'"))
                if tables.contains("vfs_file_slots") {
                    try vfs.rows("SELECT COUNT(*) FROM vfs_file_slots WHERE reserved_owner IS NOT NULL").requireZero()
                    try vfs.rows("SELECT COUNT(*) FROM vfs_file_slot_owners WHERE hidden_token IS NOT NULL AND retired<>1").requireZero()
                    try vfs.rows("SELECT COUNT(*) FROM vfs_hidden_directory_delete_entries WHERE retired<>1").requireZero()
                    try vfs.rows("SELECT COUNT(*) FROM vfs_directory_move_projections WHERE released<>1").requireZero()
                }
            }
            try inspectPayloadPool(root.appendingPathComponent("pending_uploads", isDirectory: true), allowedPaths: [])
            try inspectPayloadPool(root.appendingPathComponent("Payloads", isDirectory: true), allowedPaths: cleanPayloadPaths)
        }

        private func inspectFinderState(_ root: URL) throws {
            let folder = root.appendingPathComponent("FileProvider", isDirectory: true)
            guard let entry = try observe(folder) else { return }
            guard entry.type == .typeDirectory else { throw Refusal.unsafeFilesystem }
            let file = folder.appendingPathComponent("state.json")
            guard let value = try observe(file) else { return }
            guard value.type == .typeRegular,
                  let data = try? Data(contentsOf: file),
                  let fields = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  Set(fields.keys).isSubset(of: ["containers", "materialized", "permanentTrashDeletions", "retentionDeliveries",
                    "presentationBuilds", "presentationSignalBuild", "pendingPolicyRefresh", "recentPresentationDirectories"]),
                  let state = try? JSONDecoder().decode(FinderState.self, from: data) else { throw Refusal.incompatibleSchema }
            guard state.permanentTrashDeletions?.isEmpty != false, state.retentionDeliveries?.isEmpty != false else {
                throw Refusal.unsettledOperations
            }
        }

        private func inspectPayloadPool(_ pool: URL, allowedPaths: Set<String>) throws {
            guard let entry = try observe(pool) else { return }
            guard entry.type == .typeDirectory else { throw Refusal.unsafeFilesystem }
            let contents = try fm.contentsOfDirectory(at: pool, includingPropertiesForKeys: nil)
            for file in contents {
                guard try observe(file)?.type == .typeRegular, allowedPaths.contains(file.path) else { throw Refusal.unconfirmedPayload }
            }
        }
    }

    private final class ReadDatabase {
        private var db: OpaquePointer?
        init(_ url: URL) throws {
            guard sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK, db != nil else {
                if let db { sqlite3_close(db) }
                db = nil
                throw Refusal.storeUnreadable
            }
        }
        deinit { if let db { sqlite3_close(db) } }
        func rows(_ sql: String, parameter: String? = nil) throws -> [String] {
            var stmt: OpaquePointer?
            guard sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK, let stmt else {
                throw Refusal.incompatibleSchema
            }
            defer { sqlite3_finalize(stmt) }
            if let parameter {
                guard sqlite3_bind_text(stmt, 1, parameter, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self)) == SQLITE_OK else {
                    throw Refusal.storeUnreadable
                }
            }
            var results: [String] = []
            while true {
                let rc = sqlite3_step(stmt)
                if rc == SQLITE_DONE { return results }
                guard rc == SQLITE_ROW, let value = sqlite3_column_text(stmt, 0) else { throw Refusal.storeUnreadable }
                results.append(String(cString: value))
            }
        }
    }
}

private extension Array where Element == String {
    var only: String? { count == 1 ? first : nil }
    @discardableResult func requireZero() throws -> Bool {
        guard self == ["0"] else { throw UpgradeReadinessInspector.Refusal.unsettledOperations }
        return true
    }
}
