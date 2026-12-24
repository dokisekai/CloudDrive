import CloudDriveContracts
import CloudDriveSupport
//
//  VaultInfoRepository.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  Vault Info 仓储操作
//

import Foundation
import SQLite3

/// 保险库基本信息仓储
public final class VaultInfoRepository: Sendable {
    private let connection: SQLiteConnection
    
    public init(connection: SQLiteConnection) {
        self.connection = connection
    }
    
    public func saveVaultInfo(vaultId: String, basePath: String) throws {
        // DEF-020: DELETE+INSERT 事务化（W11-5-1）。原先两条 autocommit：DELETE 成功后 INSERT 失败 →
        // vault_info 空表（保险库元数据静默丢失）。用 withTransaction 包裹：BEGIN IMMEDIATE → DELETE →
        // INSERT → COMMIT，任一步失败即 ROLLBACK 恢复已删行，保证「全有或全无」原子性。
        try connection.withTransaction {
            let db = try connection.getHandle()

            try connection.execute(sql: "DELETE FROM vault_info;")

            let sql = "INSERT INTO vault_info (vault_id, base_path, created_at) VALUES (?, ?, ?);"
            let stmt = try SQLiteStatement(db: db, sql: sql)
            stmt.bindText(vaultId, at: 1)
            stmt.bindText(basePath, at: 2)
            stmt.bindDouble(Date().timeIntervalSince1970, at: 3)

            // DEF-098: 捕获真实 step 返回码，禁止硬编码 SQLITE_ERROR 覆盖真实故障码（BUSY/CONSTRAINT/CORRUPT）
            let rc = stmt.step()
            if rc != SQLITE_DONE {
                let msg = String(cString: sqlite3_errmsg(db))
                stmt.reset()
                throw DatabaseError.stepFailed(sql: sql, code: rc, message: msg)
            }
        }
    }
    
    public func getVaultInfo() throws -> (vaultId: String, basePath: String)? {
        guard let db = connection.rawHandle else { throw DatabaseError.notOpened }
        
        let sql = "SELECT vault_id, base_path FROM vault_info LIMIT 2;"
        let stmt = try SQLiteStatement(db: db, sql: sql)
        
        // DEF-098: 读路径三分支——ROW→返回 / DONE→nil（真不存在）/ 其余→throw（禁止 fail-open 把出错伪装成不存在）
        let rc = stmt.step()
        if rc == SQLITE_ROW {
            let vaultId = stmt.columnText(at: 0)
            let basePath = stmt.columnText(at: 1)
            let next = stmt.step()
            guard next == SQLITE_DONE else {
                throw DatabaseError.stepFailed(sql: sql, code: next, message: "Unreadable or ambiguous vault identity")
            }
            return (vaultId, basePath)
        }
        if rc == SQLITE_DONE {
            return nil
        }
        let msg = String(cString: sqlite3_errmsg(db))
        stmt.reset()
        throw DatabaseError.stepFailed(sql: sql, code: rc, message: msg)
    }
}
