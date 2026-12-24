import CloudDriveContracts
import CloudDriveSupport
//
//  DirectoryRepository.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  目录仓储数据访问层
//

import Foundation
import SQLite3

/// 目录仓储数据访问层
public final class DirectoryRepository: Sendable {
    private let connection: SQLiteConnection
    
    public init(connection: SQLiteConnection) {
        self.connection = connection
    }
    
    public func insertDirectory(id: String, name: String, parentId: String?, encryptedId: String, remotePath: String, modifiedAt: Date? = nil) throws {
        let db = try connection.getHandle()
        
        let sql = """
        INSERT INTO directories (id, name, parent_id, encrypted_id, remote_path, created_at, modified_at)
        VALUES (?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET name=excluded.name, parent_id=excluded.parent_id, encrypted_id=excluded.encrypted_id, remote_path=excluded.remote_path, modified_at=COALESCE(?, directories.modified_at);
        """
        let stmt = try SQLiteStatement(db: db, sql: sql)
        stmt.bindText(id, at: 1)
        stmt.bindText(name, at: 2)
        if let pid = parentId {
            stmt.bindText(pid, at: 3)
        } else {
            stmt.bindNull(at: 3)
        }
        stmt.bindText(encryptedId, at: 4)
        stmt.bindText(remotePath, at: 5)
        let now = Date().timeIntervalSince1970
        stmt.bindDouble(now, at: 6)
        stmt.bindDouble((modifiedAt ?? Date()).timeIntervalSince1970, at: 7)
        if let date = modifiedAt { stmt.bindDouble(date.timeIntervalSince1970, at: 8) } else { stmt.bindNull(at: 8) }
        
        // DEF-098: 捕获真实 step 返回码，禁止硬编码 SQLITE_ERROR 覆盖真实故障码（BUSY/CONSTRAINT/CORRUPT）
        let rc = stmt.step()
        if rc != SQLITE_DONE {
            let msg = String(cString: sqlite3_errmsg(db))
            stmt.reset()
            throw DatabaseError.stepFailed(sql: sql, code: rc, message: msg)
        }
    }

    public func getDirectory(id: String) throws -> VirtualDirectory? {
        let db = try connection.getHandle()
        
        let sql = """
        SELECT id, name, parent_id, encrypted_id, remote_path, modified_at
        FROM directories WHERE id = ? LIMIT 1;
        """
        let stmt = try SQLiteStatement(db: db, sql: sql)
        stmt.bindText(id, at: 1)
        
        // DEF-098: 读路径三分支——ROW→返回目录 / DONE→nil（真不存在）/ 其余→throw（禁止 fail-open 把出错伪装成不存在）
        let rc = stmt.step()
        if rc == SQLITE_ROW {
            return VirtualDirectory(
                id: stmt.columnText(at: 0),
                name: stmt.columnText(at: 1),
                parentId: stmt.columnOptionalText(at: 2),
                encryptedId: stmt.columnText(at: 3),
                remotePath: stmt.columnText(at: 4),
                modifiedAt: Date(timeIntervalSince1970: stmt.columnDouble(at: 5))
            )
        }
        if rc == SQLITE_DONE {
            return nil
        }
        let msg = String(cString: sqlite3_errmsg(db))
        stmt.reset()
        throw DatabaseError.stepFailed(sql: sql, code: rc, message: msg)
    }
    
    /// 递归获取目录下所有子孙文件的 ID (使用 SQLite WITH RECURSIVE CTE 毫秒级返回)
    public func getAllDescendantFileIds(directoryId: String) throws -> [String] {
        // AD-17 裁决 2 / DEF-098: 签名改 throws——消除三重 fail-open（getHandle try? 吞 [] / while 出错返部分 / catch 全吞 []）。
        // 删保检查路径（DirectMapping/Encrypted 删除前 dirty 检查）出错返 [] 会放行删除含未同步修改目录，fail-closed 必须上抛。
        let db = try connection.getHandle()

        let sql = """
        WITH RECURSIVE Subtree AS (
            SELECT id FROM directories WHERE id = ?
            UNION
            SELECT d.id FROM directories d JOIN Subtree s ON d.parent_id = s.id
        )
        SELECT f.id FROM files f JOIN Subtree s ON f.parent_id = s.id;
        """

        let stmt = try SQLiteStatement(db: db, sql: sql)
        stmt.bindText(directoryId, at: 1)

        var result: [String] = []
        // DEF-098: 循环仅在 ROW 时累加；退出码非 DONE 即 throw（禁止返回部分列表伪装空/部分）
        var rc: Int32 = 0
        repeat {
            rc = stmt.step()
            if rc == SQLITE_ROW {
                result.append(stmt.columnText(at: 0))
            }
        } while rc == SQLITE_ROW
        if rc != SQLITE_DONE {
            let msg = String(cString: sqlite3_errmsg(db))
            stmt.reset()
            throw DatabaseError.stepFailed(sql: sql, code: rc, message: msg)
        }
        return result
    }
    
    public func deleteDirectory(id: String) throws {
        try connection.withTransaction {
            let db = try connection.getHandle()
            let subtree = "WITH RECURSIVE subtree(id) AS (SELECT id FROM directories WHERE id=? UNION SELECT d.id FROM directories d JOIN subtree s ON d.parent_id=s.id) "
            for sql in [subtree + "DELETE FROM files WHERE parent_id IN (SELECT id FROM subtree);",
                        subtree + "DELETE FROM directories WHERE id IN (SELECT id FROM subtree);"] {
                let stmt = try SQLiteStatement(db: db, sql: sql)
                stmt.bindText(id, at: 1)
                let rc = stmt.step()
                guard rc == SQLITE_DONE else {
                    let msg = String(cString: sqlite3_errmsg(db))
                    stmt.reset()
                    throw DatabaseError.stepFailed(sql: sql, code: rc, message: msg)
                }
            }
        }
    }

    public func moveDirectory(oldId: String, newId: String, newName: String, newParentId: String, newRemotePath: String) throws {
        guard let oldDirectory = try getDirectory(id: oldId) else { throw DatabaseError.recordNotFound(table: .directories, id: oldId) }
        try connection.withTransaction {
            let db = try connection.getHandle()
            func rewrite(table: String, column: String, old: String, new: String) throws {
                let prefix = old.hasSuffix("/") ? old : old + "/"
                let replacement = new.hasSuffix("/") ? new : new + "/"
                let sql = "UPDATE \(table) SET \(column)=? || substr(\(column),length(?)+1) WHERE substr(\(column),1,length(?))=?;"
                let stmt = try SQLiteStatement(db: db, sql: sql)
                stmt.bindText(replacement, at: 1)
                stmt.bindText(prefix, at: 2)
                stmt.bindText(prefix, at: 3)
                stmt.bindText(prefix, at: 4)
                let rc = stmt.step()
                guard rc == SQLITE_DONE else {
                    let msg = String(cString: sqlite3_errmsg(db))
                    stmt.reset()
                    throw DatabaseError.stepFailed(sql: sql, code: rc, message: msg)
                }
            }
            if oldId != newId {
                for table in ["files", "directories"] {
                    try rewrite(table: table, column: "id", old: oldId, new: newId)
                    try rewrite(table: table, column: "parent_id", old: oldId, new: newId)
                    try rewrite(table: table, column: "remote_path", old: oldDirectory.remotePath, new: newRemotePath)
                    let stmt = try SQLiteStatement(db: db, sql: "UPDATE \(table) SET parent_id=? WHERE parent_id=?;")
                    stmt.bindText(newId, at: 1); stmt.bindText(oldId, at: 2)
                    let rc = stmt.step()
                    guard rc == SQLITE_DONE else {
                        let msg = String(cString: sqlite3_errmsg(db))
                        stmt.reset()
                        throw DatabaseError.stepFailed(sql: "move descendants", code: rc, message: msg)
                    }
                }
            }
            let sql = "UPDATE directories SET id=?, name=?, parent_id=?, remote_path=?, modified_at=? WHERE id=?;"
            let stmt = try SQLiteStatement(db: db, sql: sql)
            stmt.bindText(newId, at: 1); stmt.bindText(newName, at: 2)
            stmt.bindText(newParentId, at: 3); stmt.bindText(newRemotePath, at: 4)
            stmt.bindDouble(Date().timeIntervalSince1970, at: 5); stmt.bindText(oldId, at: 6)
            let rc = stmt.step()
            guard rc == SQLITE_DONE else {
                let msg = String(cString: sqlite3_errmsg(db))
                stmt.reset()
                throw DatabaseError.stepFailed(sql: sql, code: rc, message: msg)
            }
        }
    }
}
