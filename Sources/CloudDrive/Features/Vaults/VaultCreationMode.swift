//
//  VaultCreationMode.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  保险库创建模式枚举
//

import Foundation

enum VaultCreationMode: String, CaseIterable, Identifiable {
    case createEncrypted = "createEncrypted"
    case openExisting = "openExisting"
    case directWebDAV = "directWebDAV"

    var id: String { rawValue }

    var title: String {
        switch self {
        case .createEncrypted: return L("vault_mode_new")
        case .openExisting: return L("vault_mode_open")
        case .directWebDAV: return L("vault_mode_direct")
        }
    }

    var description: String {
        switch self {
        case .createEncrypted: return L("vault_mode_new_desc")
        case .openExisting: return L("vault_mode_open_desc")
        case .directWebDAV: return L("vault_mode_direct_desc")
        }
    }

    var icon: String {
        switch self {
        case .createEncrypted:
            return "lock.shield.fill"
        case .openExisting:
            return "lock.open.trianglebadge.exclamationmark.fill"
        case .directWebDAV:
            return "arrow.triangle.2.circlepath"
        }
    }
}
