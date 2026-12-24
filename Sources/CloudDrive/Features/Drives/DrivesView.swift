//
//  DrivesView.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  网盘管理主视图：列出已连接的网盘（百度网盘 + WebDAV），
//  每个网盘只连接一次；删除网盘不影响其上已有的加密库。
//

import SwiftUI
import CloudDriveCore
import CloudDriveStorage
import CloudDriveContracts

struct DrivesView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var router: AppRouter
    @ObservedObject private var localization = LocalizationManager.shared

    @State private var drives: [SavedDrive] = []
    @State private var driveToDelete: SavedDrive?
    @State private var showingDeleteAlert = false
    @State private var refreshTick = false
    @State private var searchText = ""
    @State private var aliasTarget: SavedDrive?
    @State private var aliasText = ""
    @State private var aliasError: String?

    private var hasAnyConfiguredDrive: Bool {
        drives.contains { $0.config.isEnabled }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if !hasAnyConfiguredDrive {
                // 空状态（仅当百度未授权且无任何 WebDAV 连接时显示）
                VStack(spacing: CDSpacing.lg) {
                    Spacer()
                    ZStack {
                        Circle()
                            .fill(Color.accentColor.opacity(0.1))
                            .frame(width: 72, height: 72)
                        Image(systemName: "externaldrive.connected.to.line.below")
                            .font(.system(size: 32))
                            .foregroundColor(.accentColor)
                    }
                    VStack(spacing: 6) {
                        Text(L("drives_empty_title"))
                            .font(.title3.weight(.semibold))
                        Text(L("drives_empty_desc"))
                            .font(.callout)
                            .foregroundColor(.secondary)
                            .multilineTextAlignment(.center)
                            .frame(maxWidth: 380)
                    }
                    Button {
                        router.activeSheet = .addDrive
                    } label: {
                        Label(L("drives_add"), systemImage: "plus")
                    }
                    .buttonStyle(.borderedProminent)
                    Spacer()
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        HStack(spacing: 16) {
                            CDPageHeading(title: L("ui.storage_providers.5791aff283"),
                                          subtitle: L("ui.1_configured_providers_right_click_to_manage.452e83a3e3", "\(drives.filter { $0.config.isEnabled }.count)"), icon: "externaldrive.connected.to.line.below")
                            Spacer(minLength: 0)
                            Button {
                                router.activeSheet = .addDrive
                            } label: {
                                Label(L("drives_add"), systemImage: "plus")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.regular)
                        }
                        .padding(.bottom, 6)

                        HStack(spacing: 7) {
                            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                            TextField(L("ui.search_providers.1b2b83632f"), text: $searchText)
                                .textFieldStyle(.plain)
                            if !searchText.isEmpty {
                                Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                                    .buttonStyle(.plain).help(L("ui.clear_search.3f4dec6fdc"))
                            }
                        }
                        .padding(6)
                        .background(CDColor.Surface.card, in: RoundedRectangle(cornerRadius: CDRadius.sm))
                        .overlay(RoundedRectangle(cornerRadius: CDRadius.sm).strokeBorder(CDColor.Border.subtle))
                        .frame(maxWidth: 320)
                        let filtered = drives.filter { drive in
                            drive.config.isEnabled && (searchText.isEmpty || drive.name.localizedCaseInsensitiveContains(searchText) || drive.localizedSummary.localizedCaseInsensitiveContains(searchText) || drive.storageType.localizedName.localizedCaseInsensitiveContains(searchText))
                        }
                        if filtered.isEmpty {
                            Text(L("ui.no_matching_providers.1de9dc1ba5")).foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, minHeight: 120)
                        } else {
                            LazyVGrid(columns: [GridItem(.adaptive(minimum: 300, maximum: 420), spacing: 16)], spacing: 16) {
                                ForEach(filtered) { drive in
                                    driveRow(drive)
                                }
                            }
                        }
                        if drives.contains(where: { $0.storageType == .baidupan }) {
                            DisclosureGroup(L("ui.legacy_connection_notice.2bc177b474")) {
                                CDInfoBanner(text: L("baidu_direct_disabled"), icon: "info.circle")
                            }
                            .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    .padding(24)
                }
            }
        }
        .background(CDColor.Surface.window)
        .onAppear { reload() }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("DriveStoreDidChange"))) { _ in
            reload()
        }
        .sheet(item: $aliasTarget) { drive in
            SheetContainer(title: L("ui.rename_provider.955a5844e9"), subtitle: drive.localizedSummary, errorMessage: aliasError, onClose: { aliasTarget = nil }) {
                VStack(alignment: .leading, spacing: 12) {
                    TextField(L("ui.display_alias.62920c9ce1"), text: $aliasText).textFieldStyle(.roundedBorder)
                    Text(L("ui.only_changes_the_in_app_label_not_server_address_acc.0d74670c8a"))
                        .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                }.padding(20)
            } footerActions: {
                Button(L("cancel")) { aliasTarget = nil }
                Button(L("ui.save_alias.8567ddede2")) {
                    if DriveStore.shared.rename(id: drive.id, name: aliasText) {
                        NotificationCenter.default.post(name: Notification.Name("DriveStoreDidChange"), object: nil)
                        aliasTarget = nil
                    } else { aliasError = L("ui.unable_to_save_alias_original_name_retained.b4e9aee4bb") }
                }
                .buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                .disabled(aliasText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }.frame(width: 460)
        }
        .alert(L("drives_delete_confirm_title"), isPresented: $showingDeleteAlert) {
            Button(L("cancel"), role: .cancel) { driveToDelete = nil }
            Button(L("remove"), role: .destructive) {
                if let drive = driveToDelete {
                    DriveStore.shared.remove(id: drive.id)
                    driveToDelete = nil
                    reload()
                }
            }
        } message: {
            if let drive = driveToDelete {
                Text(L("drives_delete_confirm_msg", isolatedConfirmationName(drive.name)))
            }
        }
    }

    // MARK: - 百度网盘固定条目

    private var baiduDriveRow: some View {
        let authorized = isBaiduAuthorized()
        let offline = appState.isBaiduOffline
        let baiduDrive = SavedDrive(
            id: "baidupan-app-level",
            name: L("drive_baidu_default_name"),
            storageType: .baidupan,
            config: .baidupan(BaiduPanStorageConfig())
        )
        return DriveCardView(
            icon: "cloud.fill",
            tint: .blue,
            name: L("drive_baidu_default_name"),
            summary: L("drive_baidu_summary"),
            status: offline ? .offline : (authorized ? .connected : .needsAuth),
            vaultCount: vaultCount(for: .baidupan),
            onEdit: { router.activeSheet = .editDrive(baiduDrive) },
            onDelete: nil,
            onNewVault: { router.activeSheet = .newVault(baiduDrive) },
            onImportVault: { router.activeSheet = .importVault(baiduDrive) },
            onAuthorize: { router.activeSheet = .addDrive }
        )
    }

    // MARK: - WebDAV 网盘条目

    private func driveRow(_ drive: SavedDrive) -> some View {
        DriveCardView(
            icon: drive.storageType.iconName,
            tint: drive.storageType.themeColor,
            name: drive.name,
            summary: drive.localizedSummary,
            protocolLabel: drive.storageType.localizedName,
            status: .configured,
            vaultCount: vaultCount(for: drive),
            onEdit: { router.activeSheet = .editDrive(drive) },
            onDelete: { driveToDelete = drive; showingDeleteAlert = true },
            onNewVault: { router.activeSheet = .newVault(drive) },
            onImportVault: { router.activeSheet = .importVault(drive) },
            onAuthorize: nil,
            onRename: { aliasText = drive.name; aliasError = nil; aliasTarget = drive },
            onDirectMount: { router.activeSheet = .directMount(drive) }
        )
    }

    private func vaultCount(for type: StorageType) -> Int {
        appState.vaults.filter { $0.storageType == type && ($0.isEncrypted || $0.isStorageEnabled) }.count
    }

    private func vaultCount(for drive: SavedDrive) -> Int {
        let driveIdentity = drive.config.withoutSecrets
        return appState.vaults.filter {
            ($0.isEncrypted || $0.isStorageEnabled) && $0.storageConfig?.withoutSecrets == driveIdentity
        }.count
    }

    private func isBaiduAuthorized() -> Bool {
        let record = BaiduPanTokenStore().ownUsableRecordPublic("default")
        return record != nil && !(record?.accessToken.isEmpty ?? true)
    }

    private func reload() {
        drives = DriveStore.shared.list()
        refreshTick.toggle()
    }
}

// MARK: - 网盘卡片

enum DriveStatus {
    case configured
    case connected
    case needsAuth
    /// token 失效（refresh_token 被服务端作废），需重新授权
    case offline
}

struct DriveCardView: View {
    let icon: String
    let tint: Color
    let name: String
    let summary: String
    var protocolLabel: String? = nil
    let status: DriveStatus
    let vaultCount: Int
    let onEdit: (() -> Void)?
    let onDelete: (() -> Void)?
    let onNewVault: (() -> Void)?
    let onImportVault: (() -> Void)?
    let onAuthorize: (() -> Void)?
    var onRename: (() -> Void)? = nil
    var onDirectMount: (() -> Void)? = nil

    @State private var isHovered = false

    private var statusBadgeTitle: String {
        switch status {
        case .configured: return L("ui.configured.b0740e7ebe")
        case .connected: return L("drive_status_connected")
        case .needsAuth: return L("drive_status_unauthorized")
        case .offline: return L("drive_status_offline")
        }
    }

    private var badgeKind: StatusBadge.Kind {
        switch status {
        case .configured: return .unmounted
        case .connected: return .mounted
        case .needsAuth: return .locked
        case .offline: return .error
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 10) {
                    Image(systemName: icon)
                        .font(.system(size: 18, weight: .semibold))
                        .foregroundStyle(tint)
                        .frame(width: 42, height: 42)
                        .background(tint.opacity(0.12), in: RoundedRectangle(cornerRadius: CDRadius.sm + 2))
                        .overlay(RoundedRectangle(cornerRadius: CDRadius.sm + 2).strokeBorder(tint.opacity(0.22)))
                    VStack(alignment: .leading, spacing: 4) {
                        HStack(spacing: 6) {
                            Text(name).font(.system(size: 15, weight: .semibold))
                                .lineLimit(1).truncationMode(.middle).help(name)
                            Spacer(minLength: 4)
                            StatusBadge(statusBadgeTitle, kind: badgeKind)
                                .fixedSize(horizontal: true, vertical: false)
                        }
                        HStack(spacing: 5) {
                            if let protocolLabel {
                                Text(protocolLabel).lineLimit(1)
                                Text("·").accessibilityHidden(true)
                            }
                            Text(L("drives_vault_count", vaultCount)).fixedSize(horizontal: true, vertical: false)
                        }
                        .font(.caption).foregroundStyle(.secondary)
                    }
                }
                Text(summary)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(1).truncationMode(.middle).help(summary)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            .padding(12)
            Divider()
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 6) {
                    if (status == .needsAuth || status == .offline), let onAuthorize {
                        Button(action: onAuthorize) {
                            Label(L("drives_reauth_button"), systemImage: "person.badge.key.fill")
                        }.buttonStyle(.borderedProminent)
                    } else {
                        if let onNewVault {
                            Button(action: onNewVault) { Label(L("drives_new_vault_button"), systemImage: "plus") }
                                .buttonStyle(.borderedProminent)
                        }
                        if let onImportVault {
                            Button(action: onImportVault) { Label(L("drives_import_vault_button"), systemImage: "square.and.arrow.down") }
                                .buttonStyle(.bordered)
                        }
                        if let onDirectMount {
                            Button(action: onDirectMount) { Label(L("ui.direct_mount.4cecfd5f4c"), systemImage: "folder") }
                                .buttonStyle(.bordered)
                        }
                    }
                    Spacer(minLength: 0)
                }
                HStack {
                    Menu {
                        if let onNewVault { Button(L("drives_new_vault_button"), action: onNewVault) }
                        if let onImportVault { Button(L("drives_import_vault_button"), action: onImportVault) }
                        if let onDirectMount { Button(L("ui.direct_mount.4cecfd5f4c"), action: onDirectMount) }
                        if let onAuthorize { Button(L("drives_reauth_button"), action: onAuthorize) }
                        if let onEdit { Button(L("ui.edit_connection.687ecbe420"), action: onEdit) }
                        if let onRename { Button(L("ui.rename.57d6490469"), action: onRename) }
                    } label: { Label(L("ui.manage_provider.4e91ef5d9b"), systemImage: "ellipsis.circle") }
                    Spacer(minLength: 0)
                }
            }
            .font(.system(size: 11))
            .controlSize(.small)
            .padding(.horizontal, 12).padding(.vertical, 8)
            .background(CDColor.Surface.elevated.opacity(0.5))
        }
        .cdCard(cornerRadius: CDRadius.lg,
                borderColor: isHovered ? tint.opacity(0.45) : CDColor.Border.subtle,
                borderWidth: isHovered ? 1.5 : 1,
                shadowOpacity: 0)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu {
            if (status == .needsAuth || status == .offline), let onAuthorize {
                Button {
                    onAuthorize()
                } label: {
                    Label(L("drives_reauth_button"), systemImage: "person.badge.key.fill")
                }
                Divider()
            } else {
                if let onNewVault {
                    Button {
                        onNewVault()
                    } label: {
                        Label(L("drives_new_vault_button"), systemImage: "plus.circle")
                    }
                }
                if let onImportVault {
                    Button {
                        onImportVault()
                    } label: {
                        Label(L("drives_import_vault_button"), systemImage: "square.and.arrow.down")
                    }
                }
                if let onDirectMount { Button(L("ui.direct_mount.4cecfd5f4c"), action: onDirectMount) }
                if onNewVault != nil || onImportVault != nil || onDirectMount != nil {
                    Divider()
                }
            }
            if let onEdit {
                Button {
                    onEdit()
                } label: {
                    Label(L("ui.edit_connection.a621550b2c"), systemImage: "pencil")
                }
            }
            if let onRename {
                Button(action: onRename) { Label(L("ui.rename.160e0e43e4"), systemImage: "character.cursor.ibeam") }
            }
            if let onDelete {
                Divider()
                Button(role: .destructive) {
                    onDelete()
                } label: {
                    Label(L("remove"), systemImage: "trash")
                }
            }
        }
    }
}
