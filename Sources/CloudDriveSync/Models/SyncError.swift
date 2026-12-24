//
//  SyncError.swift
//  CloudDriveSync
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  同步子系统错误定义
//

import Foundation
import CloudDriveContracts

/// 同步错误枚举
public enum SyncError: Error, LocalizedError {
    case storageNotConfigured
    case networkUnavailable
    case conflictDetected
    case operationFailed(String)
    
    public var errorDescription: String? {
        switch self {
        case .storageNotConfigured:
            return "Storage not configured"
        case .networkUnavailable:
            return "Network unavailable"
        case .conflictDetected:
            return "Conflict detected"
        case .operationFailed(let detail):
            return "Operation failed: \(detail)"
        }
    }
}
