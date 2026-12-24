//
//  RegistryDB.swift
//  CloudDriveSecurity
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  组容器统一注册库（registry.db）：替代 UserDefaults/JSON 文件的
//  持久化通道，存保险库注册表、活跃配置与跨进程状态标志。
//  所有值经 SecureEnvelope（AES.GCM，IOPlatformUUID 派生密钥）加密存放。
//  主 App 与 FileProvider 扩展共享同一 db（busy timeout 处理并发）。
//

import Foundation
import CloudDriveContracts
import SQLite3
import CloudDriveSupport
import CloudDrivePersistence

public final class RegistryDB: @unchecked Sendable {

    public static let shared = RegistryDB()

    private let conn: SQLiteConnection
    private let lock = NSLock()

    private init() {
        let dbPath = CloudDrivePaths.sharedDirectory.appendingPathComponent("registry.db")
        conn = SQLiteConnection(dbPath: dbPath)
        setupSchema()
    }

    /// 测试注入用：指定独立 db 路径，避免污染真实共享库
    public init(dbPath: URL) {
        conn = SQLiteConnection(dbPath: dbPath)
        setupSchema()
    }

    private func setupSchema() {
        lock.lock()
        defer { lock.unlock() }
        let pragma = "PRAGMA busy_timeout = 5000;"
        let create = """
        CREATE TABLE IF NOT EXISTS kv(
            key             TEXT PRIMARY KEY,
            encrypted_value TEXT NOT NULL,
            updated_at      REAL NOT NULL
        );
        """
        // DEF-078: 建库失败（获取 db handle 失败）补 Logger.error 可观测性——
        // 原先 try? 静默吞错，registry.db 无法打开时无任何线索，排查困难。
        // throws/Bool 重构不做（AD-13 O-3 已挂账，防范围蔓延；本任务仅补 Logger.error）。
        guard let handle = try? conn.getHandle() else {
            Logger.shared.error(.database, "RegistryDB.setupSchema: getHandle failed (database creation failed; registry.db could not be opened)")
            return
        }
        // DEF-078: PRAGMA prepare 失败补 Logger.error（建表/PRAGMA 失败可排查）
        if let stmt = try? SQLiteStatement(db: handle, sql: pragma) {
            _ = stmt.step()
        } else {
            Logger.shared.error(.database, "RegistryDB.setupSchema: PRAGMA busy_timeout prepare failed (schema setup failed)")
        }
        // DEF-078: CREATE TABLE prepare 失败补 Logger.error（建表失败可排查）
        if let stmt = try? SQLiteStatement(db: handle, sql: create) {
            _ = stmt.step()
        } else {
            Logger.shared.error(.database, "RegistryDB.setupSchema: CREATE TABLE kv prepare failed (schema setup failed)")
        }
    }

    // MARK: - Data 读写

    public func getData(_ key: String) -> Data? {
        lock.lock()
        defer { lock.unlock() }
        let sql = "SELECT encrypted_value FROM kv WHERE key = ?;"
        guard let handle = try? conn.getHandle(),
              let stmt = try? SQLiteStatement(db: handle, sql: sql) else { return nil }
        stmt.bindText(key, at: 1)
        guard stmt.step() == SQLITE_ROW,
              let plain = SecureEnvelope.decrypt(stmt.columnText(at: 0)) else { return nil }
        return plain.data(using: .utf8)
    }

    public func setData(_ key: String, _ data: Data) {
        guard let raw = String(data: data, encoding: .utf8),
              let encrypted = SecureEnvelope.encrypt(raw) else {
            // fail-closed：密钥不可用时不落盘（DEF-015）。仅 key 前缀，禁含明文（G-H.4）。
            // DEF-078：throws/Bool 重构不做（AD-13 O-3 已挂账，防范围蔓延；本任务仅补 setupSchema Logger.error 可观测性）。
            Logger.shared.error(.database, "RegistryDB.setData: encryption unavailable (fail-closed), key=\(key.prefix(8))…")
            return
        }
        upsert(key, encrypted)
    }

    // MARK: - String 读写

    public func getString(_ key: String) -> String? {
        lock.lock()
        defer { lock.unlock() }
        let sql = "SELECT encrypted_value FROM kv WHERE key = ?;"
        guard let handle = try? conn.getHandle(),
              let stmt = try? SQLiteStatement(db: handle, sql: sql) else { return nil }
        stmt.bindText(key, at: 1)
        guard stmt.step() == SQLITE_ROW else { return nil }
        return SecureEnvelope.decrypt(stmt.columnText(at: 0))
    }

    public func setString(_ key: String, _ value: String) {
        guard let encrypted = SecureEnvelope.encrypt(value) else {
            // fail-closed：密钥不可用时不落盘（DEF-015）。仅 key 前缀，禁含明文（G-H.4）。
            // DEF-078：throws/Bool 重构不做（AD-13 O-3 已挂账，防范围蔓延；本任务仅补 setupSchema Logger.error 可观测性）。
            Logger.shared.error(.database, "RegistryDB.setString: encryption unavailable (fail-closed), key=\(key.prefix(8))…")
            return
        }
        upsert(key, encrypted)
    }

    // MARK: - 删除

    public func delete(_ key: String) {
        lock.lock()
        defer { lock.unlock() }
        let sql = "DELETE FROM kv WHERE key = ?;"
        guard let handle = try? conn.getHandle(),
              let stmt = try? SQLiteStatement(db: handle, sql: sql) else { return }
        stmt.bindText(key, at: 1)
        _ = stmt.step()
    }

    /// 按前缀删除（清理迁移残留用）
    public func deleteAll(prefix: String) {
        lock.lock()
        defer { lock.unlock() }
        let sql = "DELETE FROM kv WHERE key LIKE ?;"
        guard let handle = try? conn.getHandle(),
              let stmt = try? SQLiteStatement(db: handle, sql: sql) else { return }
        stmt.bindText(prefix + "%", at: 1)
        _ = stmt.step()
    }

    /// 按前缀列出键（自愈重建用）
    public func keys(prefix: String) -> [String] {
        lock.lock()
        defer { lock.unlock() }
        let sql = "SELECT key FROM kv WHERE key LIKE ?;"
        guard let handle = try? conn.getHandle(),
              let stmt = try? SQLiteStatement(db: handle, sql: sql) else { return [] }
        stmt.bindText(prefix + "%", at: 1)
        var result: [String] = []
        while stmt.step() == SQLITE_ROW {
            result.append(stmt.columnText(at: 0))
        }
        return result
    }

    /// The selected unsigned-release path is configuration-only, regardless of
    /// historical login Keychain items which happen to reuse these vault IDs.
    /// An unavailable registry does not authorize a legacy secret fallback.
    public func allowsLegacyCredentialFallback(for vaultID: String) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let handle = try? conn.getHandle(),
              let stmt = try? SQLiteStatement(db: handle, sql: "SELECT 1 FROM kv WHERE key=?;") else { return false }
        stmt.bindText("legacy_config_only_" + vaultID, at: 1)
        return stmt.step() == SQLITE_DONE
    }

    /// Called ONLY behind the verified installer-owned maintenance marker.
    /// No VaultRegistry hydration, migration, app start, sync or credential
    /// singleton is used. A transaction either imports all or none.
    public static func importLegacyConfigurations(_ vaults: [VaultInfo], groupDirectory: URL) throws {
        try writeLegacyConfigurations(vaults, groupDirectory: groupDirectory, encrypt: { SecureEnvelope.encrypt($0) },
            authenticate: { SecureEnvelope.decryptExistingRegistryForUpgrade($0, groupDirectory: groupDirectory) })
    }

    // Internal transaction core, testable without accessing a real Keychain.
    public static func writeLegacyConfigurations(_ vaults: [VaultInfo], groupDirectory: URL,
        encrypt: (String) -> String?, authenticate: (String) -> String?) throws {
        guard !vaults.isEmpty, Set(vaults.map(\.id)).count == vaults.count, vaults.allSatisfy({ !$0.isAutoMount && !$0.isMounted && !$0.isUnlocked && $0.bookmarkData == nil }) else { throw LegacyConfigurationImport.Refusal.malformed }
        try LegacyConfigurationImport.requireCleanTarget(at: groupDirectory)
        let path = groupDirectory.appendingPathComponent("registry.db")
        // Explicit connection, no RegistryDB.shared initializer or fallback.
        let connection = SQLiteConnection(dbPath: path)
        if FileManager.default.fileExists(atPath: path.path) { try connection.openExisting(readOnly: false) }
        let handle = try connection.getHandle()
        func sql(_ command: String) throws {
            guard sqlite3_exec(handle, command, nil, nil, nil) == SQLITE_OK else {
                throw LegacyConfigurationImport.Refusal.transaction
            }
        }
        try sql("PRAGMA synchronous=FULL;")
        try sql("BEGIN IMMEDIATE;")
        var committed = false
        defer { if !committed { _ = sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil) } }
        let version = try SQLiteStatement(db: handle, sql: "PRAGMA user_version")
        guard version.step() == SQLITE_ROW, version.columnText(at: 0) == "0", version.step() == SQLITE_DONE else {
            throw LegacyConfigurationImport.Refusal.targetNotEmpty
        }
        try sql("CREATE TABLE IF NOT EXISTS kv(key TEXT PRIMARY KEY, encrypted_value TEXT NOT NULL, updated_at REAL NOT NULL);")
        let existing = try SQLiteStatement(db: handle, sql: "SELECT key, encrypted_value FROM kv;")
        let initial = existing.step()
        if initial == SQLITE_ROW {
            guard existing.columnText(at: 0) == "saved_vaults",
                  let plain = authenticate(existing.columnText(at: 1)),
                  let array = try? JSONDecoder().decode([VaultInfo].self, from: Data(plain.utf8)), array.isEmpty,
                  existing.step() == SQLITE_DONE else { throw LegacyConfigurationImport.Refusal.targetNotEmpty }
        } else if initial != SQLITE_DONE { throw LegacyConfigurationImport.Refusal.transaction }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        func encode<T: Encodable>(_ value: T) throws -> String {
            guard let text = try String(data: encoder.encode(value), encoding: .utf8) else {
                throw LegacyConfigurationImport.Refusal.malformed
            }
            return text
        }
        var entries = [(String, String)]()
        entries.append(("saved_vaults", try encode(vaults)))
        for vault in vaults {
            entries.append(("vault_config_" + vault.id, try encode(vault)))
            entries.append(("legacy_config_only_" + vault.id, "1"))
        }
        let insert = try SQLiteStatement(db: handle, sql: "INSERT INTO kv(key, encrypted_value, updated_at) VALUES(?,?,?) ON CONFLICT(key) DO UPDATE SET encrypted_value=excluded.encrypted_value, updated_at=excluded.updated_at;")
        let select = try SQLiteStatement(db: handle, sql: "SELECT encrypted_value FROM kv WHERE key=?;")
        for (key, plaintext) in entries {
            guard let cipher = encrypt(plaintext) else { throw LegacyConfigurationImport.Refusal.encryption }
            insert.reset(); insert.bindText(key, at: 1); insert.bindText(cipher, at: 2)
            insert.bindDouble(Date().timeIntervalSince1970, at: 3)
            guard insert.step() == SQLITE_DONE else { throw LegacyConfigurationImport.Refusal.transaction }
            select.reset(); select.bindText(key, at: 1)
            guard select.step() == SQLITE_ROW,
                  authenticate(select.columnText(at: 0)) == plaintext,
                  select.step() == SQLITE_DONE else { throw LegacyConfigurationImport.Refusal.transaction }
        }
        try sql("COMMIT;")
        committed = true
    }

    // MARK: - 内部

    private func upsert(_ key: String, _ encrypted: String) {
        lock.lock()
        defer { lock.unlock() }
        let sql = """
        INSERT INTO kv(key, encrypted_value, updated_at)
        VALUES(?, ?, ?)
        ON CONFLICT(key) DO UPDATE SET encrypted_value = excluded.encrypted_value,
                                       updated_at = excluded.updated_at;
        """
        guard let handle = try? conn.getHandle(),
              let stmt = try? SQLiteStatement(db: handle, sql: sql) else { return }
        stmt.bindText(key, at: 1)
        stmt.bindText(encrypted, at: 2)
        stmt.bindDouble(Date().timeIntervalSince1970, at: 3)
        _ = stmt.step()
    }
}
