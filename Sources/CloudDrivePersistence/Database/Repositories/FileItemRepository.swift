import CloudDriveContracts
import CloudDriveSupport
//
//  FileItemRepository.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  文件仓储数据访问层
//

import Foundation
import SQLite3

/// 文件项仓储数据访问层
public final class FileItemRepository: Sendable {
    private let connection: SQLiteConnection
    
    public init(connection: SQLiteConnection) {
        self.connection = connection
    }
    
    public func insertFile(id: String, name: String, parentId: String, size: Int64, encryptedName: String, remotePath: String, modifiedAt: Date? = nil) throws {
        let db = try connection.getHandle()
        
        let sql = """
        INSERT INTO files (id, name, parent_id, size, encrypted_name, remote_path, created_at, modified_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(id) DO UPDATE SET name=excluded.name, parent_id=excluded.parent_id, size=excluded.size, encrypted_name=excluded.encrypted_name, remote_path=excluded.remote_path, modified_at=COALESCE(?, files.modified_at);
        """
        let stmt = try SQLiteStatement(db: db, sql: sql)
        stmt.bindText(id, at: 1)
        stmt.bindText(name, at: 2)
        stmt.bindText(parentId, at: 3)
        stmt.bindInt64(size, at: 4)
        stmt.bindText(encryptedName, at: 5)
        stmt.bindText(remotePath, at: 6)
        let now = Date().timeIntervalSince1970
        stmt.bindDouble(now, at: 7)
        stmt.bindDouble((modifiedAt ?? Date()).timeIntervalSince1970, at: 8)
        if let date = modifiedAt { stmt.bindDouble(date.timeIntervalSince1970, at: 9) } else { stmt.bindNull(at: 9) }
        
        // DEF-019: 捕获真实 step 返回码，禁止硬编码 SQLITE_ERROR 覆盖真实故障码（BUSY/CONSTRAINT/CORRUPT）
        let rc = stmt.step()
        if rc != SQLITE_DONE {
            let msg = String(cString: sqlite3_errmsg(db))
            stmt.reset()
            throw DatabaseError.stepFailed(sql: sql, code: rc, message: msg)
        }
    }
    
    public func getFile(id: String) throws -> VirtualFile? {
        let db = try connection.getHandle()
        
        let sql = "SELECT id, name, parent_id, size, encrypted_name, remote_path, modified_at FROM files WHERE id = ?;"
        let stmt = try SQLiteStatement(db: db, sql: sql)
        stmt.bindText(id, at: 1)
        
        // DEF-019: 读路径三分支——ROW→返回文件 / DONE→nil（真不存在）/ 其余→throw（禁止 fail-open 把出错伪装成不存在）
        let rc = stmt.step()
        if rc == SQLITE_ROW {
            return VirtualFile(
                id: stmt.columnText(at: 0),
                name: stmt.columnText(at: 1),
                parentId: stmt.columnText(at: 2),
                size: stmt.columnInt64(at: 3),
                encryptedName: stmt.columnText(at: 4),
                remotePath: stmt.columnText(at: 5),
                modifiedAt: Date(timeIntervalSince1970: stmt.columnDouble(at: 6))
            )
        }
        if rc == SQLITE_DONE {
            return nil
        }
        let msg = String(cString: sqlite3_errmsg(db))
        stmt.reset()
        throw DatabaseError.stepFailed(sql: sql, code: rc, message: msg)
    }
    
    public func deleteFile(id: String) throws {
        let db = try connection.getHandle()
        
        let sql = "DELETE FROM files WHERE id = ?;"
        let stmt = try SQLiteStatement(db: db, sql: sql)
        stmt.bindText(id, at: 1)
        
        // DEF-019: 捕获真实 step 返回码，禁止硬编码 SQLITE_ERROR 覆盖真实故障码
        let rc = stmt.step()
        if rc != SQLITE_DONE {
            let msg = String(cString: sqlite3_errmsg(db))
            stmt.reset()
            throw DatabaseError.stepFailed(sql: sql, code: rc, message: msg)
        }
    }
    
    /// 获取指定父目录下的所有直接子项 (子目录与子文件合并)
    public func listChildren(parentId: String) throws -> [VirtualFileItem] {
        let db = try connection.getHandle()
        
        var items: [VirtualFileItem] = []
        
        // 1. 查询子目录 (兼顾 parent_id IS NULL 且 parentId == 'ROOT' 的情况)
        let dirSql = "SELECT id, name, modified_at, remote_path FROM directories WHERE (parent_id = ? OR (parent_id IS NULL AND ? = 'ROOT')) AND id != 'ROOT';"
        let dirStmt = try SQLiteStatement(db: db, sql: dirSql)
        dirStmt.bindText(parentId, at: 1)
        dirStmt.bindText(parentId, at: 2)
        
        // DEF-019: 循环仅在 ROW 时累加；退出码非 DONE 即 throw（禁止返回部分列表伪装空/部分目录）
        var dirRC: Int32 = 0
        repeat {
            dirRC = dirStmt.step()
            if dirRC == SQLITE_ROW {
                let id = dirStmt.columnText(at: 0)
                let name = dirStmt.columnText(at: 1)
                let mtime = Date(timeIntervalSince1970: dirStmt.columnDouble(at: 2))
                
                items.append(VirtualFileItem(
                    id: id,
                    name: name,
                    isDirectory: true,
                    size: 0,
                    modifiedAt: mtime,
                    parentId: parentId,
                    remotePath: dirStmt.columnText(at: 3)
                ))
            }
        } while dirRC == SQLITE_ROW
        if dirRC != SQLITE_DONE {
            let msg = String(cString: sqlite3_errmsg(db))
            dirStmt.reset()
            throw DatabaseError.stepFailed(sql: dirSql, code: dirRC, message: msg)
        }
        
        // 2. 查询子文件
        let fileSql = "SELECT id, name, size, modified_at, remote_path FROM files WHERE parent_id = ?;"
        let fileStmt = try SQLiteStatement(db: db, sql: fileSql)
        fileStmt.bindText(parentId, at: 1)
        
        // DEF-019: 同 dir 循环——即使 dir 已累加，file 循环出错仍 throw，禁止部分返回
        var fileRC: Int32 = 0
        repeat {
            fileRC = fileStmt.step()
            if fileRC == SQLITE_ROW {
                let id = fileStmt.columnText(at: 0)
                let name = fileStmt.columnText(at: 1)
                let size = fileStmt.columnInt64(at: 2)
                let mtime = Date(timeIntervalSince1970: fileStmt.columnDouble(at: 3))
                
                items.append(VirtualFileItem(
                    id: id,
                    name: name,
                    isDirectory: false,
                    size: size,
                    modifiedAt: mtime,
                    parentId: parentId,
                    remotePath: fileStmt.columnText(at: 4)
                ))
            }
        } while fileRC == SQLITE_ROW
        if fileRC != SQLITE_DONE {
            let msg = String(cString: sqlite3_errmsg(db))
            fileStmt.reset()
            throw DatabaseError.stepFailed(sql: fileSql, code: fileRC, message: msg)
        }
        
        return items
    }
}
