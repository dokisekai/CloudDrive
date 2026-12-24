//
//  CredentialsDB.swift
//  CloudDriveSecurity
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  组容器 SQLite 凭据库：替代钥匙串的持久化主通道
//
//  背景：ad-hoc 签名 + 频繁重建的环境下，钥匙串写入受
//  data-protection keychain 权益缺失（-34018）与 ACL 绑定
//  code requirement 变化影响，写入持续失败，重启后密码丢失。
//  组容器 SQLite 是主 App 与 FileProvider 扩展唯一稳定的
//  跨进程共享通道，不依赖签名身份与描述文件。
//
//  安全模型：
//  - AES.GCM 加密存放；密钥派生自 IOPlatformUUID（绑定本机，
//    db 拷贝到其他机器无法解密）
//  - db 文件位于 App Group 容器内，受 macOS 沙箱边界保护
//

import Foundation
import SQLite3
import CloudDriveSupport
import CloudDrivePersistence

/// CredentialsDB 操作失败错误（DEF-023 fail-closed 错误传播，AD-32 R-2β）
public enum CredentialsDBError: Error {
    /// 加密通道关闭（SecureEnvelope key 不可用，fail-closed）。
    /// 关联值包装底层 SecureEnvelopeError，保持错误链可追溯（AD-32 R-2β）。
    case encryptionUnavailable(SecureEnvelopeError)
    /// 解密失败（key 不可用 / 密文损坏 / 跨机 db 拷贝）
    case decryptFailed
    /// 数据库错误（句柄/编译/step 失败：BUSY/IOERR/FULL/CORRUPT）。
    /// 仅携带 SQLite 错误码/阶段摘要，禁含 key/value 明文（G-H.4）。
    case database(String)
}

public final class CredentialsDB: @unchecked Sendable {

    public static let shared = CredentialsDB()

    private let conn: SQLiteConnection
    private let lock = NSLock()

    private init() {
        let dbPath = CloudDrivePaths.sharedDirectory.appendingPathComponent("credentials.db")
        conn = SQLiteConnection(dbPath: dbPath)
        setupSchema()
    }

    /// 测试注入用：指定独立 db 路径，避免污染真实共享库（AD-32 R-4α）。
    /// 生产代码仅经 shared 单例走固定路径；本初始化器供测试构造坏路径触发 db 故障。
    internal init(dbPath: URL) {
        conn = SQLiteConnection(dbPath: dbPath)
        setupSchema()
    }

    // MARK: - 建表

    private func setupSchema() {
        lock.lock()
        defer { lock.unlock() }
        // sqlite3_prepare 只编译单条语句，PRAGMA 与 DDL 分开执行
        let pragma = "PRAGMA busy_timeout = 5000;"
        let create = """
        CREATE TABLE IF NOT EXISTS credentials(
            key             TEXT PRIMARY KEY,
            encrypted_value TEXT NOT NULL,
            updated_at      REAL NOT NULL
        );
        """
        guard let handle = try? conn.getHandle() else { return }
        if let stmt = try? SQLiteStatement(db: handle, sql: pragma) { _ = stmt.step() }
        if let stmt = try? SQLiteStatement(db: handle, sql: create) { _ = stmt.step() }
    }

    // MARK: - 读写

    /// 读取并解密（DEF-023：区分缺失/解密失败/db 错，不再合并 nil）。
    /// - 返回 nil：键不存在（正常业务态，SQLITE_DONE）。
    /// - 抛 `decryptFailed`：db 有密文但解密失败（key 不可用 / 密文损坏 / 跨机 db 拷贝）。
    /// - 抛 `database`：句柄/编译/step 失败（BUSY/IOERR/CORRUPT）。
    public func get(_ key: String) throws -> String? {
        lock.lock()
        defer { lock.unlock() }
        let sql = "SELECT encrypted_value FROM credentials WHERE key = ?;"
        guard let handle = try? conn.getHandle() else {
            throw CredentialsDBError.database("get: getHandle failed")
        }
        guard let stmt = try? SQLiteStatement(db: handle, sql: sql) else {
            throw CredentialsDBError.database("get: prepare failed")
        }
        stmt.bindText(key, at: 1)
        let rc = stmt.step()
        if rc == SQLITE_DONE {
            // 键不存在：正常业务态，不抛错（与解密失败/db 错误区分）
            return nil
        }
        guard rc == SQLITE_ROW else {
            throw CredentialsDBError.database("get: step rc=\(rc)")
        }
        let cipher = stmt.columnText(at: 0)
        guard let value = SecureEnvelope.decrypt(cipher, context: "credentials:"+key) else {
            // db 有密文但本机不可解（key 不可用 / 密文损坏 / 跨机 db 拷贝）
            throw CredentialsDBError.decryptFailed
        }
        // Upgrade only successfully decrypted legacy records, using a CAS so
        // a simultaneous writer cannot be lost. No key available -> leave v1 intact.
        if !SecureEnvelope.isVersion2(cipher), let upgraded = SecureEnvelope.encrypt(value, context: "credentials:"+key),
           let update = try? SQLiteStatement(db: handle, sql: "UPDATE credentials SET encrypted_value = ? WHERE key = ? AND encrypted_value = ?;") {
            update.bindText(upgraded, at: 1);update.bindText(key, at: 2);update.bindText(cipher, at: 3)
            if update.step() != SQLITE_DONE { Logger.shared.warning(.database, "Credential encryption upgrade deferred") }
        }
        return value
    }

    /// 加密写入（upsert）。加密通道关闭或 db 故障时抛错（DEF-023：不再静默 return）。
    public func set(_ key: String, _ value: String) throws {
        guard let encrypted = SecureEnvelope.encrypt(value, context: "credentials:"+key) else {
            // fail-closed：密钥不可用时加密通道关闭，凭据不落盘（DEF-015）。
            // 仅写 key 前缀便于排查，禁含明文 value/密钥/uuid（G-H.4）。
            // DEF-023：Logger.error 保留可观测性后抛 encryptionUnavailable（AD-32 R-1α/R-2β）。
            Logger.shared.error(.database, "CredentialsDB.set: encryption unavailable (fail-closed), key=\(key.prefix(8))…")
            throw CredentialsDBError.encryptionUnavailable(.keyUnavailable)
        }
        lock.lock()
        defer { lock.unlock() }
        let sql = """
        INSERT INTO credentials(key, encrypted_value, updated_at)
        VALUES(?, ?, ?)
        ON CONFLICT(key) DO UPDATE SET encrypted_value = excluded.encrypted_value,
                                       updated_at = excluded.updated_at;
        """
        guard let handle = try? conn.getHandle() else {
            throw CredentialsDBError.database("set: getHandle failed")
        }
        guard let stmt = try? SQLiteStatement(db: handle, sql: sql) else {
            throw CredentialsDBError.database("set: prepare failed")
        }
        stmt.bindText(key, at: 1)
        stmt.bindText(encrypted, at: 2)
        stmt.bindDouble(Date().timeIntervalSince1970, at: 3)
        let rc = stmt.step()
        guard rc == SQLITE_DONE else {
            throw CredentialsDBError.database("set: step rc=\(rc)")
        }
    }

    /// 删除。键不存在时幂等正常返回（SQLITE_DONE）；db 故障时抛错（DEF-023：不再静默吞 step 结果）。
    /// delete 不涉加解密，key 不可用时不抛 encryptionUnavailable/decryptFailed（AD-32 R-6α）。
    public func delete(_ key: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let sql = "DELETE FROM credentials WHERE key = ?;"
        guard let handle = try? conn.getHandle() else {
            throw CredentialsDBError.database("delete: getHandle failed")
        }
        guard let stmt = try? SQLiteStatement(db: handle, sql: sql) else {
            throw CredentialsDBError.database("delete: prepare failed")
        }
        stmt.bindText(key, at: 1)
        let rc = stmt.step()
        guard rc == SQLITE_DONE else {
            throw CredentialsDBError.database("delete: step rc=\(rc)")
        }
    }
}
