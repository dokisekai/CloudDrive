//
//  VaultSettingsRepository.swift
//  CloudDrivePersistence
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  加密库专属设置仓储（存储于库本地 vfs.db 中，管理该库的忽略规则等配置）
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveSupport

/// 加密库专属设置仓储
public final class VaultSettingsRepository: Sendable {
    private let connection: SQLiteConnection
    
    public init(connection: SQLiteConnection) {
        self.connection = connection
    }
    
    public func ensureTableExists() throws {
        guard connection.rawHandle != nil else { throw DatabaseError.notOpened }
        let sql = """
        CREATE TABLE IF NOT EXISTS vault_settings (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL,
            updated_at REAL NOT NULL
        );
        """
        try connection.execute(sql: sql)
    }
    
    public func get(key: String) throws -> String? {
        try ensureTableExists()
        guard let db = connection.rawHandle else { throw DatabaseError.notOpened }
        let sql = "SELECT value FROM vault_settings WHERE key = ? LIMIT 1;"
        let stmt = try SQLiteStatement(db: db, sql: sql)
        stmt.bindText(key, at: 1)
        // DEF-098: 读路径三分支——ROW→返回 / DONE→nil / 其余→throw（fail-closed）
        let rc = stmt.step()
        if rc == SQLITE_ROW {
            return stmt.columnText(at: 0)
        }
        if rc == SQLITE_DONE {
            return nil
        }
        let msg = String(cString: sqlite3_errmsg(db))
        stmt.reset()
        throw DatabaseError.stepFailed(sql: sql, code: rc, message: msg)
    }
    
    public func set(key: String, value: String) throws {
        try ensureTableExists()
        guard let db = connection.rawHandle else { throw DatabaseError.notOpened }
        let sql = "INSERT OR REPLACE INTO vault_settings (key, value, updated_at) VALUES (?, ?, ?);"
        let stmt = try SQLiteStatement(db: db, sql: sql)
        stmt.bindText(key, at: 1)
        stmt.bindText(value, at: 2)
        stmt.bindDouble(Date().timeIntervalSince1970, at: 3)
        // DEF-098: 捕获真实 step 返回码，禁止硬编码 SQLITE_ERROR
        let rc = stmt.step()
        if rc != SQLITE_DONE {
            let msg = String(cString: sqlite3_errmsg(db))
            stmt.reset()
            throw DatabaseError.stepFailed(sql: sql, code: rc, message: msg)
        }
    }
    
    public func remove(key: String) throws {
        try ensureTableExists()
        guard let db = connection.rawHandle else { throw DatabaseError.notOpened }
        let sql = "DELETE FROM vault_settings WHERE key = ?;"
        let stmt = try SQLiteStatement(db: db, sql: sql)
        stmt.bindText(key, at: 1)
        // DEF-098: 捕获真实 step 返回码，禁止硬编码 SQLITE_ERROR
        let rc = stmt.step()
        if rc != SQLITE_DONE {
            let msg = String(cString: sqlite3_errmsg(db))
            stmt.reset()
            throw DatabaseError.stepFailed(sql: sql, code: rc, message: msg)
        }
    }
    
    /// Read a single application namespace without deserializing unrelated
    /// vault settings. Prefix is bound literally (not a LIKE wildcard).
    public func getValues(withPrefix prefix: String) throws -> [String: String] {
        try ensureTableExists()
        guard let db = connection.rawHandle else { throw DatabaseError.notOpened }
        let sql = "SELECT key, value FROM vault_settings WHERE substr(key, 1, length(?)) = ? ORDER BY key;"
        let stmt = try SQLiteStatement(db: db, sql: sql)
        stmt.bindText(prefix, at: 1); stmt.bindText(prefix, at: 2)
        var values: [String: String] = [:]
        while true {
            let rc = stmt.step()
            if rc == SQLITE_ROW { values[stmt.columnText(at: 0)] = stmt.columnText(at: 1); continue }
            if rc == SQLITE_DONE { return values }
            let msg = String(cString: sqlite3_errmsg(db)); stmt.reset()
            throw DatabaseError.stepFailed(sql: sql, code: rc, message: msg)
        }
    }

    public func getAll() throws -> [String: String] {
        try ensureTableExists()
        guard let db = connection.rawHandle else { throw DatabaseError.notOpened }
        let sql = "SELECT key, value FROM vault_settings;"
        let stmt = try SQLiteStatement(db: db, sql: sql)
        var results: [String: String] = [:]
        // DEF-098: 循环仅在 ROW 时累加；退出码非 DONE 即 throw（禁止返回部分字典）
        var rc: Int32 = 0
        repeat {
            rc = stmt.step()
            if rc == SQLITE_ROW {
                let key = stmt.columnText(at: 0)
                let val = stmt.columnText(at: 1)
                results[key] = val
            }
        } while rc == SQLITE_ROW
        if rc != SQLITE_DONE {
            let msg = String(cString: sqlite3_errmsg(db))
            stmt.reset()
            throw DatabaseError.stepFailed(sql: sql, code: rc, message: msg)
        }
        return results
    }
    
    /// 获取当前加密库持久化的忽略规则内容
    public func getIgnoreRules() throws -> String? {
        try get(key: "ignore_rules")
    }
    
    /// 设置当前加密库持久化的忽略规则内容
    public func setIgnoreRules(_ rules: String) throws {
        try set(key: "ignore_rules", value: rules)
    }
}
