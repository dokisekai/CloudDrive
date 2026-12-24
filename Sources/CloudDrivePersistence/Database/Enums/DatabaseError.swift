import CloudDriveContracts
import CloudDriveSupport
//
//  DatabaseError.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  数据库结构化错误枚举
//

import Foundation

/// 结构化数据库错误类型
public enum DatabaseError: Error, LocalizedError, Sendable {
    case notOpened
    case connectionFailed(path: String, code: Int32, message: String)
    case prepareFailed(sql: String, code: Int32, message: String)
    case stepFailed(sql: String, code: Int32, message: String)
    case recordNotFound(table: DatabaseTable, id: String)
    case corrupted(path: String, backupPath: String?)
    
    public var errorDescription: String? {
        switch self {
        case .notOpened:
            return "Database is not open"
        case .connectionFailed(let path, let code, let msg):
            return "Database connection failed [\(path)]: (\(code)) \(msg)"
        case .prepareFailed(let sql, let code, let msg):
            return "SQL preparation failed [\(sql)]: (\(code)) \(msg)"
        case .stepFailed(let sql, let code, let msg):
            return "SQL execution failed [\(sql)]: (\(code)) \(msg)"
        case .recordNotFound(let table, let id):
            return "Record not found [table \(table.rawValue), ID: \(id)]"
        case .corrupted(let path, let backup):
            return "Database corrupted [\(path)], backup: \(backup ?? "none")"
        }
    }
}
