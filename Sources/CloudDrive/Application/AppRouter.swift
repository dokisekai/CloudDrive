//
//  AppRouter.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  统一导航与弹窗路由协调器（替代 NotificationCenter 字符串总线）
//

import SwiftUI
import AppKit
import CloudDriveCore
import CloudDriveContracts

enum SidebarDestination: Hashable {
    case allVaults
    case encryptedVaults
    case directVaults
    case drives
    case transfers
    case activity
    case fileBrowser(String)
}

enum ActiveSheet: Identifiable {
    case addDrive
    case editDrive(SavedDrive)
    case newVault(SavedDrive)
    case importVault(SavedDrive)
    case directMount(SavedDrive)
    case editVault(VaultInfo)
    case changePassword(VaultInfo)
    /// REQ001-F.3.1（G-C.2）：同步冲突中心面板。
    case conflictCenter

    var id: String {
        switch self {
        case .addDrive:                  return "addDrive"
        case .editDrive(let d):          return "editDrive-\(d.id)"
        case .newVault(let d):           return "newVault-\(d.id)"
        case .importVault(let d):        return "importVault-\(d.id)"
        case .directMount(let d):        return "directMount-\(d.id)"
        case .editVault(let v):          return "editVault-\(v.id)"
        case .changePassword(let v):     return "changePassword-\(v.id)"
        case .conflictCenter:            return "conflictCenter"
        }
    }
}

@MainActor
final class AppRouter: ObservableObject {
    static let shared = AppRouter()

    @Published var destination: SidebarDestination = .allVaults
    @Published var searchText: String = ""
    @Published var activeSheet: ActiveSheet?

    /// SwiftUI `openSettings` 环境动作（macOS 14+）。
    /// 注：macOS 26 已移除 `showSettingsWindow:` 选择器支持（静默失败），
    /// 必须由主窗口视图层级捕获该环境动作后调用。
    var openSettingsAction: (() -> Void)?

    private init() {}

    func bringMainWindowToFront() {
        NSApp.activate(ignoringOtherApps: true)
        if let window = NSApp.windows.first(where: { $0.canBecomeMain && !$0.title.contains("Settings") && !$0.frameAutosaveName.hasPrefix("LogWindow-") }) {
            window.makeKeyAndOrderFront(nil)
        }
    }

    func openSettingsWindow() {
        NSApp.activate(ignoringOtherApps: true)
        if let action = openSettingsAction {
            action()
            return
        }
        // 兜底：macOS 13-14 的旧式选择器（在 macOS 26 上无效，仅保留兼容）
        if !NSApp.sendAction(Selector(("showSettingsWindow:")), to: nil, from: nil) {
            NSApp.sendAction(Selector(("showPreferencesWindow:")), to: nil, from: nil)
        }
    }
}
