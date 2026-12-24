import CloudDriveContracts
import CloudDriveSupport
//
//  SQLiteConnection.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  SQLite 原生安全连接包装 (支持惰性自动连接)
//

import Foundation
import SQLite3
import Darwin

/// SQLite 原生安全连接管理类
public final class SQLiteConnection: @unchecked Sendable {
    private var db: OpaquePointer?
    private var transactionFailure: Error?
    public let dbPath: URL
    private let lock = NSRecursiveLock()
    
    public init(dbPath: URL) {
        self.dbPath = dbPath
    }
    
    deinit {
        close()
    }
    
    /// 获取有效数据库句柄（如果未打开则自动连接）
    public func getHandle() throws -> OpaquePointer {
        lock.lock()
        defer { lock.unlock() }
        
        if let transactionFailure { throw transactionFailure }
        if let existing = db {
            return existing
        }
        
        try openInternal()
        
        guard let validDb = db else {
            throw DatabaseError.notOpened
        }
        return validDb
    }
    
    public var rawHandle: OpaquePointer? {
        lock.lock()
        defer { lock.unlock() }
        guard transactionFailure == nil else { return nil }
        if let existing = db {
            return existing
        }
        try? openInternal()
        return db
    }
    
    public var isOpen: Bool {
        lock.lock()
        defer { lock.unlock() }
        return db != nil
    }
    
    public func open() throws {
        lock.lock()
        defer { lock.unlock() }
        try openInternal()
    }
    
    /// Opening even a read-only WAL connection may create or update -shm.
    /// Diagnostics use this only on private copies, never on the source.
    public func openExisting(readOnly: Bool) throws {
        lock.lock()
        defer { lock.unlock() }
        guard db == nil else { throw DatabaseError.connectionFailed(path: dbPath.path, code: SQLITE_MISUSE, message: "Already open") }
        try openInternal(existingOnly: true, readOnly: readOnly)
    }

    private func openInternal(existingOnly: Bool = false, readOnly: Bool = false) throws {
        if db != nil { return }
        
        let dbDir = dbPath.deletingLastPathComponent()
        if !existingOnly && !FileManager.default.fileExists(atPath: dbDir.path) {
            try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true, attributes: nil)
        }
        
        let pathStr = dbPath.path
        var handle: OpaquePointer?
        let flags = (readOnly ? SQLITE_OPEN_READONLY : SQLITE_OPEN_READWRITE)
            | (existingOnly ? 0 : SQLITE_OPEN_CREATE) | SQLITE_OPEN_FULLMUTEX
        let result = sqlite3_open_v2(pathStr, &handle, flags, nil)
        
        guard result == SQLITE_OK, let validDb = handle else {
            let errMsg = handle != nil ? String(cString: sqlite3_errmsg(handle)) : "Unknown"
            if let h = handle { sqlite3_close(h) }
            throw DatabaseError.connectionFailed(path: pathStr, code: result, message: errMsg)
        }
        
        // Publish the handle only after every required setting succeeds.
        do {
            guard sqlite3_busy_timeout(validDb, 5_000) == SQLITE_OK else {
                throw DatabaseError.connectionFailed(path: pathStr, code: sqlite3_errcode(validDb), message: "Cannot configure database timeout")
            }
            let settings = existingOnly ? [] : ["PRAGMA journal_mode = WAL;", "PRAGMA synchronous = NORMAL;", "PRAGMA wal_autocheckpoint = 500;"]
            for sql in settings {
                var error: UnsafeMutablePointer<CChar>?
                let code = sqlite3_exec(validDb, sql, nil, nil, &error)
                let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(validDb))
                sqlite3_free(error)
                guard code == SQLITE_OK else {
                    throw DatabaseError.stepFailed(sql: sql, code: code, message: message)
                }
            }
            self.db = validDb
        } catch {
            sqlite3_close_v2(validDb)
            throw error
        }
    }

    private var transactionDepth = 0

    /// Clone the main files and WALs without opening a SQLite handle on the
    /// originals. SQLite rebuilds the transient WAL index in the private folder.
    /// A changing source or an unavailable clone is never treated as an empty DB.
    public static func withDiagnosticCopies<T>(of sources: [URL], _ action: ([URL]) throws -> T) throws -> T {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent("CloudDrive-scan-\(UUID().uuidString)")
        try fm.createDirectory(at: root, withIntermediateDirectories: false,
                               attributes: CloudDrivePaths.secureDirectoryAttributes)
        defer { try? fm.removeItem(at: root) }
        func stamps() throws -> [String: [Int64]] {
            var result: [String: [Int64]] = [:]
            for file in sources {
                for suffix in ["", "-wal", "-journal"] {
                    let path = file.path + suffix
                    var info = stat()
                    if lstat(path, &info) != 0 {
                        if errno == ENOENT && !suffix.isEmpty { continue }
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    guard (info.st_mode & S_IFMT) == S_IFREG, suffix != "-journal" else {
                        throw VFSError.databaseError("Unsupported or recovering diagnostic source")
                    }
                    result[path] = [Int64(bitPattern: info.st_ino), info.st_size,
                                    Int64(info.st_mtimespec.tv_sec), Int64(info.st_mtimespec.tv_nsec),
                                    Int64(info.st_ctimespec.tv_sec), Int64(info.st_ctimespec.tv_nsec)]
                }
            }
            return result
        }
        let before = try stamps()
        var copies: [URL] = []
        for (index, file) in sources.enumerated() {
            let folder = root.appendingPathComponent(String(index))
            try fm.createDirectory(at: folder, withIntermediateDirectories: false)
            let copy = folder.appendingPathComponent(file.lastPathComponent)
            for suffix in ["", "-wal"] where before[file.path + suffix] != nil {
                guard clonefile(file.path + suffix, copy.path + suffix, 0) == 0 else {
                    throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                }
            }
            copies.append(copy)
        }
        guard try stamps() == before else { throw VFSError.databaseError("Stores changed during scan. Retry.") }
        return try action(copies)
    }

    /// SQLite copies a consistent snapshot including committed WAL frames.
    public func backup(to destination: URL) throws {
        lock.lock()
        defer { lock.unlock() }
        guard let db, transactionDepth == 0, transactionFailure == nil,
              FileManager.default.fileExists(atPath: dbPath.path),
              !FileManager.default.fileExists(atPath: destination.path) else {
            throw DatabaseError.notOpened
        }
        var output: OpaquePointer?
        let code = sqlite3_open_v2(destination.path, &output, SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE, nil)
        defer { if let output { sqlite3_close_v2(output) } }
        guard code == SQLITE_OK, let output,
              let copy = sqlite3_backup_init(output, "main", db, "main") else {
            throw DatabaseError.connectionFailed(path: destination.path, code: code, message: "Cannot start SQLite backup")
        }
        let step = sqlite3_backup_step(copy, -1)
        let finish = sqlite3_backup_finish(copy)
        guard step == SQLITE_DONE, finish == SQLITE_OK else {
            throw DatabaseError.stepFailed(sql: "sqlite3_backup", code: step == SQLITE_DONE ? finish : step,
                                           message: String(cString: sqlite3_errmsg(output)))
        }
    }

    public func close() {
        lock.lock()
        defer { lock.unlock() }
        // A reentrant caller cannot invalidate the handle held by its transaction.
        guard transactionDepth == 0 else { return }
        if let currentDb = db {
            // Outstanding read statements may still exist. close_v2 keeps their
            // handle alive until finalization instead of leaking a BUSY connection.
            sqlite3_close_v2(currentDb)
            self.db = nil
        }
        transactionFailure = nil
    }

    public func execute(sql: String) throws {
        lock.lock()
        defer { lock.unlock() }
        let currentDb = try getHandle()
        var error: UnsafeMutablePointer<CChar>?
        // Execute the complete script; silently running only its first statement
        // previously skipped indexes and other schema initialization.
        let code = sqlite3_exec(currentDb, sql, nil, nil, &error)
        let message = error.map { String(cString: $0) } ?? String(cString: sqlite3_errmsg(currentDb))
        sqlite3_free(error)
        guard code == SQLITE_OK else {
            throw DatabaseError.stepFailed(sql: sql, code: code, message: message)
        }
    }

    public func withTransaction<T>(_ block: () throws -> T) throws -> T {
        lock.lock()
        defer { lock.unlock() }
        let handle = try getHandle()
        sqlite3_mutex_enter(sqlite3_db_mutex(handle))
        defer { sqlite3_mutex_leave(sqlite3_db_mutex(handle)) }
        let originalDepth = transactionDepth
        let savepoint = "clouddrive_nested_\(originalDepth)"
        if originalDepth == 0 {
            try execute(sql: "BEGIN IMMEDIATE TRANSACTION;")
        } else {
            try execute(sql: "SAVEPOINT \(savepoint);")
        }
        transactionDepth = originalDepth + 1
        do {
            let result = try block()
            if let transactionFailure { throw transactionFailure }
            // Keep ownership until COMMIT actually succeeds. A failed COMMIT
            // leaves SQLite's transaction open and must also be rolled back.
            if originalDepth == 0 { try execute(sql: "COMMIT;") }
            else { try execute(sql: "RELEASE SAVEPOINT \(savepoint);") }
            transactionDepth = originalDepth
            return result
        } catch {
            if originalDepth == 0 {
                // Bypass the poisoned wrapper to give the outer transaction a
                // final opportunity to recover a failed nested savepoint.
                let code = sqlite3_exec(handle, "ROLLBACK;", nil, nil, nil)
                if sqlite3_get_autocommit(handle) != 0 { transactionFailure = nil }
                else { transactionFailure = DatabaseError.stepFailed(sql: "ROLLBACK", code: code, message: "Transaction recovery failed; reopen the connection") }
            } else {
                let rollbackCode = sqlite3_exec(handle, "ROLLBACK TO SAVEPOINT \(savepoint);", nil, nil, nil)
                let releaseCode = sqlite3_exec(handle, "RELEASE SAVEPOINT \(savepoint);", nil, nil, nil)
                if rollbackCode != SQLITE_OK || releaseCode != SQLITE_OK {
                    transactionFailure = DatabaseError.stepFailed(sql: "ROLLBACK TO SAVEPOINT", code: rollbackCode != SQLITE_OK ? rollbackCode : releaseCode, message: "Nested transaction recovery failed")
                }
            }
            transactionDepth = originalDepth
            throw error
        }
    }

    // MARK: - 轻量 SQLite3 出口（隔离上层对 SQLite3 C 模块的直接依赖）

    public static func changesCount(on handle: OpaquePointer) -> Int32 {
        sqlite3_changes(handle)
    }

    public static func lastInsertRowId(on handle: OpaquePointer) -> Int64 {
        sqlite3_last_insert_rowid(handle)
    }

    public static func lastErrorMessage(on handle: OpaquePointer) -> String {
        String(cString: sqlite3_errmsg(handle))
    }
}
