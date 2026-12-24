//
//  LogManagementView.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  日志管理视图 - 统一现代 macOS 模块面板 (支持多语言)
//

import SwiftUI
import AppKit
import CloudDriveCore
import CloudDriveSupport

struct LogManagementView: View {
    var showsHeader: Bool = true
    @StateObject private var windowController = LogWindowController.shared
    @ObservedObject private var localization = LocalizationManager.shared
    
    var body: some View {
        VStack(spacing: 0) {
            // 顶栏操作区
            HStack {
                if showsHeader {
                    CDPageHeading(title: L("ui.diagnostic_logs.5a425381b9"), subtitle: "", icon: "doc.text.magnifyingglass", tint: .teal)
                }
                Spacer()
                
                Button {
                    openLogDirectory()
                } label: {
                    Label(L("log_btn_browse_dir"), systemImage: "folder")
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                
                if !windowController.openWindows.isEmpty {
                    Button(role: .destructive) {
                        closeAllWindows()
                    } label: {
                        Label(L("log_btn_close_all"), systemImage: "xmark.circle")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
            }
            .padding(.horizontal, 18).padding(.top, 12).padding(.bottom, 2)
            
            // 模块卡片列表
            CDSettingsScroll {
                CDSettingsSection {
                    ForEach(Array(Logger.Category.allCases.enumerated()), id: \.element) { index, category in
                        if index > 0 { Divider().opacity(0.6) }
                        LogCategoryCard(category: category, isOpen: isWindowOpen(for: category)) {
                            toggleLogWindow(for: category)
                        }
                    }
                } header: { Text(L("ui.log_modules.85b592cbab")) }
            }

        }
    }
    
    private func isWindowOpen(for category: Logger.Category) -> Bool {
        windowController.openWindows.contains { $0.category == category }
    }
    
    private func toggleLogWindow(for category: Logger.Category) {
        if isWindowOpen(for: category) {
            windowController.closeWindow(for: category)
        } else {
            windowController.openLogWindow(for: category)
        }
    }
    
    private func closeAllWindows() {
        windowController.closeAllWindows()
    }
    
    private func openLogDirectory() {
        let logDir = CloudDrivePaths.sharedDirectory.appendingPathComponent("Logs", isDirectory: true)
        NSWorkspace.shared.open(logDir)
    }
    
    private func categoryDisplayName(_ cat: Logger.Category) -> String {
        switch cat {
        case .system: return L("cat_system")
        case .fileOps: return L("cat_file_ops")
        case .webdav: return L("cat_webdav")
        case .cache: return L("cat_cache")
        case .database: return L("cat_database")
        case .sync: return L("cat_sync")
        }
    }
}

struct LogCategoryCard: View {
    let category: Logger.Category
    let isOpen: Bool
    let onToggle: () -> Void
    
    @ObservedObject private var localization = LocalizationManager.shared
    @State private var isHovered = false
    
    var body: some View {
        HStack(spacing: 9) {
            Image(systemName: category.icon)
                .font(.system(size: 13, weight: .regular))
                .foregroundStyle(.secondary)
                .frame(width: 18)
            // 说明
            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text(categoryDisplayName(category))
                        .font(.callout.weight(.medium))
                    
                    if isOpen {
                        Text(L("log_status_running"))
                            .font(.system(size: 10, weight: .medium))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.15))
                            .foregroundColor(.green)
                            .cornerRadius(4)
                    }
                }
                

            }
            
            Spacer(minLength: 4)
            
            // 操作按钮
            if isOpen {
                Button(L("log_btn_close"), action: onToggle)
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
            } else {
                Button(L("log_btn_open"), action: onToggle)
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
            }
        }
        .padding(.vertical, 3)
        .help(categoryDescription(category))

    }
    
    private func categoryDisplayName(_ cat: Logger.Category) -> String {
        switch cat {
        case .system: return L("cat_system")
        case .fileOps: return L("cat_file_ops")
        case .webdav: return L("cat_webdav")
        case .cache: return L("cat_cache")
        case .database: return L("cat_database")
        case .sync: return L("cat_sync")
        }
    }
    
    private func categoryDescription(_ cat: Logger.Category) -> String {
        switch cat {
        case .system: return L("cat_system_desc")
        case .fileOps: return L("cat_file_ops_desc")
        case .webdav: return L("cat_webdav_desc")
        case .cache: return L("cat_cache_desc")
        case .database: return L("cat_database_desc")
        case .sync: return L("cat_sync_desc")
        }
    }
}

extension Logger.Category {
    var icon: String {
        switch self {
        case .system:
            return "gearshape.2.fill"
        case .fileOps:
            return "doc.fill"
        case .webdav:
            return "externaldrive.fill"
        case .cache:
            return "memorychip.fill"
        case .database:
            return "cylinder.fill"
        case .sync:
            return "arrow.triangle.2.circlepath"
        }
    }
    
    var color: Color {
        switch self {
        case .system:
            return .blue
        case .fileOps:
            return .green
        case .webdav:
            return .orange
        case .cache:
            return .purple
        case .database:
            return .red
        case .sync:
            return .cyan
        }
    }
}
