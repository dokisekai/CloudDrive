//
//  VaultCardView.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  单个保险库卡片组件（语义化状态、显性主次操作、异步缓存统计）
//

import SwiftUI
import AppKit
import FileProvider
import CloudDriveCore
import CloudDriveContracts
import CloudDriveCache
import CloudDriveRecovery
import CloudDriveSystem
import CloudDriveSync
import CloudDriveSupport

struct VaultCardView: View {
    let vaultId: String
    @ObservedObject var appState: AppState
    @ObservedObject private var localization = LocalizationManager.shared
    let onRequestDelete: () -> Void
    var onEdit: ((VaultInfo) -> Void)? = nil
    var onChangePassword: ((VaultInfo) -> Void)? = nil
    var onOpenFileBrowser: ((VaultInfo) -> Void)? = nil
    var onViewTransfers: ((VaultInfo) -> Void)? = nil
    var onConsistencyCheck: ((VaultInfo) -> Void)? = nil

    @State private var isMounting = false
    @State private var mountErrorMessage: String?
    @State private var showingUnmountAlert = false
    @State private var showingLegacyAuthorization = false
    @State private var isHovered = false
    @State private var copiedTooltip = false
    @State private var activeTransferCount: Int = 0

    private var vault: VaultInfo? {
        appState.vaults.first { $0.id == vaultId }
    }

    var body: some View {
        if let vault {
            cardContent(for: vault)
                .task(id: vault.id) {
                    await refreshAsyncStats(for: vault)
                }
                .onReceive(NotificationCenter.default.publisher(for: FileProgressPublisher.transferDidUpdateNotification)) { _ in
                    activeTransferCount = LiveTransferStore.shared.getActiveTransfers()
                        .filter { $0.vaultId == vault.id }
                        .count
                }
                .onReceive(NotificationCenter.default.publisher(for: FileProgressPublisher.transferDidCompleteNotification)) { _ in
                    activeTransferCount = LiveTransferStore.shared.getActiveTransfers()
                        .filter { $0.vaultId == vault.id }
                        .count
                }
        }
    }

    @ViewBuilder
    private func cardContent(for vault: VaultInfo) -> some View {
        let isMounted = vault.isMounted
        let endpoint = displayEndpoint(for: vault)

        VStack(alignment: .leading, spacing: 0) {
            // 1. 紧凑主体信息区
            VStack(alignment: .leading, spacing: 8) {
                HStack(alignment: .center, spacing: 10) {
                    // 协议图标底座
                    ZStack {
                        RoundedRectangle(cornerRadius: CDRadius.sm + 2)
                            .fill(
                                LinearGradient(
                                    colors: [
                                        vault.storageType.themeColor.opacity(0.18),
                                        vault.storageType.themeColor.opacity(0.06)
                                    ],
                                    startPoint: .topLeading,
                                    endPoint: .bottomTrailing
                                )
                            )
                            .frame(width: 42, height: 42)
                            .overlay(
                                RoundedRectangle(cornerRadius: CDRadius.sm + 2)
                                    .stroke(vault.storageType.themeColor.opacity(0.25), lineWidth: 1)
                            )

                        if isMounting {
                            ProgressView()
                                .scaleEffect(0.6)
                        } else {
                            Image(systemName: vault.storageType.iconName)
                                .font(.system(size: 18, weight: .semibold))
                                .foregroundColor(vault.storageType.themeColor)
                        }
                    }

                    // 名称 + 状态
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(alignment: .center, spacing: 6) {
                            Text(vault.name)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundColor(.primary)
                                .lineLimit(1).truncationMode(.middle).help(vault.name)

                            Spacer(minLength: 4)

                            statusBadge(for: vault).fixedSize(horizontal: true, vertical: false)
                        }

                        HStack(spacing: 5) {
                            Text(vault.storageType.localizedName)
                            Text("·")
                            Label(vault.isEncrypted ? L("ui.encrypted_vault.8ded8ea4ad") : L("ui.direct_mount_plaintext.486ca326b8"),
                                  systemImage: vault.isEncrypted ? "lock.shield" : "folder")
                                .foregroundStyle(.secondary)
                                .layoutPriority(1)
                            if activeTransferCount > 0 {
                                Text("·")
                                Text(L("ui.1_active.ad92d35478", "\(activeTransferCount)"))
                                    .foregroundStyle(Color.accentColor)
                            }
                            if FileSlotTimelineFeature.isLiveFixtureAdmissionCompiled &&
                                FileSlotTimelineFeature.isLiveFixtureVault(vault.id) {
                                Text("·")
                                Label(L("ui.test_vault.9c4c229e36"), systemImage: "flask")
                                    .foregroundStyle(CDColor.Status.locked)
                            }
                        }
                        .font(.caption).foregroundStyle(.secondary).lineLimit(1)

                    }
                }

            }
            .padding(12)

            Divider()

            // 2. 文本化主要操作；危险配置动作归入更多菜单。
            HStack(spacing: 6) {
                if !vault.isStorageEnabled {
                    Text(vault.storageType == .baidupan ? L("baidu_direct_disabled") : L("storage_disabled"))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if isMounted {
                        Button { triggerUnmount(vault) } label: {
                            Image(systemName: "eject.fill")
                        }
                        .help(L("vault_card_unmount_menu"))
                    }
                } else if isMounted {
                    Button {
                        openInFinder(vault: vault)
                    } label: {
                        Label(L("card_reveal_finder"), systemImage: "folder.fill")
                            .font(.system(size: 11, weight: .medium))
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .help(L("vault_card_open_in_finder"))


                } else {
                    Button {
                        doMount(vault)
                    } label: {
                        Group {
                            if isMounting {
                                ProgressView()
                                    .scaleEffect(0.55)
                            } else {
                                Label(L("popover_quick_mount"), systemImage: "play.fill")
                                    .font(.system(size: 11))
                            }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(isMounting)
                    .help(L("vault_card_mount"))
                }

                if let onOpenFileBrowser, isMounted && vault.isStorageEnabled {
                    Button { onOpenFileBrowser(vault) } label: {
                        Label(L("ui.view_files.a5586a28f4"), systemImage: "doc.text.magnifyingglass")
                            .font(.system(size: 11))
                    }
                    .buttonStyle(.bordered).controlSize(.small)
                    .help(L("ui.view_the_remote_file_list_read_only_use_finder_for_f.80a119e50d"))
                }
                Spacer(minLength: 0)
                // Mount/unmount are frequent primary actions for either library
                // kind. Use the existing confirmation-aware path for unmount.
                if isMounted && vault.isStorageEnabled {
                    Button { triggerUnmount(vault) } label: {
                        Image(systemName: "eject")
                            .font(.system(size: 13, weight: .medium))
                            .frame(width: 24, height: 21)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help(L("vault_card_unmount"))
                    .accessibilityLabel(L("vault_card_unmount"))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 8)
            .background(CDColor.Surface.elevated.opacity(0.5))

            // 3. 挂载错误提示条
            if let err = mountErrorMessage {
                HStack(spacing: CDSpacing.sm) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundColor(CDColor.Status.error)
                        .font(.system(size: 12))
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundColor(CDColor.Status.error)
                        .fixedSize(horizontal: false, vertical: true)
                        .layoutPriority(1)
                        .help(err)
                    Spacer()
                    Button(L("vault_card_retry")) {
                        mountErrorMessage = nil
                        doMount(vault)
                    }
                    .buttonStyle(.borderless)
                    .font(.system(size: 11, weight: .medium))

                    Button {
                        mountErrorMessage = nil
                    } label: {
                        Image(systemName: "xmark")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(CDColor.Status.error.opacity(0.08))
            }
        }
        .cdCard(
            cornerRadius: CDRadius.lg,
            borderColor: isHovered
                ? vault.storageType.themeColor.opacity(0.45)
                : CDColor.Border.subtle,
            borderWidth: isHovered ? 1.5 : 1,
            shadowOpacity: 0,
            shadowRadius: isHovered ? 8 : 2,
            shadowY: isHovered ? 3 : 1
        )
        .onHover { isHovered = $0 }
        .contextMenu {
            cardMenuItems(for: vault, endpoint: endpoint)
        }
        .sheet(isPresented: $showingLegacyAuthorization) {
            LegacyVaultAuthorizationSheet(vault: vault, appState: appState)
        }
        .alert(L("alert_confirm_unmount"), isPresented: $showingUnmountAlert) {
            Button(L("cancel"), role: .cancel) { }
            Button(L("vault_card_unmount"), role: .destructive) {
                appState.unmountVault(vault)
            }
        } message: {
            Text(L("alert_confirm_unmount_msg", vault.name))
        }
    }

    // MARK: - 辅助组件

    @ViewBuilder
    private func statusBadge(for vault: VaultInfo) -> some View {
        if !vault.isStorageEnabled {
            StatusBadge(L("storage_disabled"), kind: .unmounted)
        } else if isMounting {
            StatusBadge(L("ui.mounting.6a86559161"), kind: .syncing, showProgress: true)
        } else if vault.isMounted {
            // 无锁定态：挂载即运行
            StatusBadge(L("sidebar_mounted"), kind: .mounted)
        } else {
            StatusBadge(L("status_unmounted"), kind: .unmounted)
        }
    }

    private func tagPill(icon: String? = nil, text: String, color: Color) -> some View {
        HStack(spacing: 3) {
            if let icon {
                Image(systemName: icon)
                    .font(.system(size: 8))
            }
            Text(text)
                .font(.system(size: 10, weight: .medium))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 2)
        .background(color.opacity(0.1))
        .foregroundColor(color)
        .cornerRadius(CDRadius.sm - 2)
    }

    @ViewBuilder
    private func cardMenuItems(for vault: VaultInfo, endpoint: String) -> some View {
        // 1. 主要动作
        if !vault.isStorageEnabled {
            if vault.isMounted {
                Button { triggerUnmount(vault) } label: { Label(L("popover_quick_unmount"), systemImage: "eject") }
            }
        } else if vault.isMounted {
            Button {
                openInFinder(vault: vault)
            } label: {
                Label(L("card_reveal_finder"), systemImage: "folder")
            }

            if let onOpenFileBrowser {
                Button { onOpenFileBrowser(vault) } label: {
                    Label(L("ui.view_files_read_only.2f7b1c526f"), systemImage: "doc.text.magnifyingglass")
                }
            }

            Button {
                triggerUnmount(vault)
            } label: {
                Label(L("popover_quick_unmount"), systemImage: "eject")
            }
        } else {
            Button {
                doMount(vault)
            } label: {
                Label(L("popover_quick_mount"), systemImage: "play")
            }
        }

        Divider()

        if let onViewTransfers {
            Button { onViewTransfers(vault) } label: {
                Label(L("ui.view_transfers_and_issues.864e9bd07e"), systemImage: "arrow.up.arrow.down.circle")
            }
        }
        if let onConsistencyCheck {
            Button { onConsistencyCheck(vault) } label: {
                Label(L("ui.consistency_check.165061e444"), systemImage: "stethoscope")
            }
            .disabled(!vault.isMounted || !vault.isStorageEnabled)
        }
        Divider()

        // 2. 配置与信息
        Button {
            onEdit?(vault)
        } label: {
            Label(vault.isEncrypted ? L("ui.edit_encrypted_vault.0e8faa33a8") : L("ui.edit_direct_mount.14100df0db"), systemImage: "pencil")
        }

        if vault.isEncrypted && vault.isStorageEnabled {
            Button {
                onChangePassword?(vault)
            } label: {
                Label(L("ui.change_password.f0f414199e"), systemImage: "key.horizontal")
            }
        }

        Button {
            copyPath(endpoint)
        } label: {
            Label(L("ui.copy_path.d614a7144e"), systemImage: "doc.on.doc")
        }

        Divider()

        // 3. 危险操作（必须先卸载）
        Button(role: .destructive, action: onRequestDelete) {
            Label(vault.isMounted ? L("ui.delete_local_vault_unmount_first.4634923a70") : L("ui.delete_local_vault.4e97595199"), systemImage: "trash")
        }
        .disabled(vault.isMounted)
    }

    // MARK: - 操作逻辑

    private func refreshAsyncStats(for vault: VaultInfo) async {
        activeTransferCount = LiveTransferStore.shared.getActiveTransfers()
            .filter { $0.vaultId == vault.id }
            .count

    }

    private func triggerUnmount(_ vault: VaultInfo) {
        if AppSettings.shared.confirmBeforeUnmount {
            showingUnmountAlert = true
        } else {
            appState.unmountVault(vault)
        }
    }

    private func displayEndpoint(for vault: VaultInfo) -> String {
        if let config = vault.storageConfig {
            switch config {
            case .webdav(let c): return c.baseURL
            case .baidupan(let c): return L("ui.baidu_netdisk_apps_1.93d8e30c20", "\(c.appFolderName)")
            case .s3(let c): return "\(c.bucket) @ \(c.endpoint)"
            case .smb(let c): return "smb://\(c.host)/\(c.share)"
            case .ftp(let c): return "\(c.scheme)://\(c.host):\(c.port)\(c.path)"
            case .nfs(let c): return "nfs://\(c.host):\(c.port)\(c.export)"
            case .pan123(let c):
                let root = c.rootFolderID == 0 ? L("ui.root_folder.c9aff86589") : "ID: \(c.rootFolderID)"
                return L("ui.123_cloud_drive_1.103b6463d1", "\(root)")
            case .local(let c): return c.path
            }
        }
        if let url = vault.webdavURL, !url.isEmpty {
            return url
        }
        return vault.storagePath
    }

    private func copyPath(_ text: String) {
        let pb = NSPasteboard.general
        pb.clearContents()
        pb.setString(text, forType: .string)
        withAnimation {
            copiedTooltip = true
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            copiedTooltip = false
        }
    }

    private func doMount(_ vault: VaultInfo) {
        if RegistryDB.shared.getString("legacy_config_only_" + vault.id) == "1",
           RegistryDB.shared.getString("legacy_authorized_" + vault.id) != "1" {
            showingLegacyAuthorization = true
            return
        }
        // 无解锁 UI：密码持久化于加密 db，直接静默挂载；
        // 密码缺失属于异常态，以错误提示条呈现（非解锁入口）。
        isMounting = true
        mountErrorMessage = nil

        Task {
            do {
                try await appState.remountVault(vault)
            } catch {
                await MainActor.run {
                    mountErrorMessage = UIError(error)
                }
            }
            await MainActor.run {
                isMounting = false
            }
        }
    }

    static func revealFolderInFinder(_ url: URL) {
        // 沙盒内不得用 NSWorkspace.open([url], withApplicationAt:) 或直接扫描 ~/Library/CloudStorage；
        // 改为在取得 security-scoped 访问权后，通过 activateFileViewerSelecting 交由 Finder 定位目标。
        let accessed = url.startAccessingSecurityScopedResource()
        defer {
            if accessed {
                url.stopAccessingSecurityScopedResource()
            }
        }
        NSWorkspace.shared.activateFileViewerSelecting([url])
        OperationAuditLog.record(
            op: .list,
            file: url.lastPathComponent,
            path: url.path,
            crypto: "-",
            result: .ok,
            detail: "revealInFinder(activateFileViewerSelecting scoped=\(accessed))"
        )
    }

    private func revealFolderInFinder(_ url: URL) {
        Self.revealFolderInFinder(url)
    }

    static func openRegisteredVaultInFinder(_ vault: VaultInfo) {
        func unavailable() {
            OperationAuditLog.record(
                op: .list, file: vault.name, path: "rootContainer", crypto: "-",
                result: .skip, detail: "System mount path unavailable; Finder path was not inferred from display name", vaultId: vault.id
            )
            let alert = NSAlert()
            alert.messageText = L("ui.unable_to_open_this_vault_in_finder.dcbfcbdf1b")
            alert.informativeText = L("ui.mount_this_vault_and_try_again_clouddrive_will_not_o.20b695b8bc")
            alert.addButton(withTitle: L("ok"))
            alert.runModal()
        }
        guard let manager = FileProviderDomainService.shared.getManager(for: vault) else {
            unavailable()
            return
        }
        manager.getUserVisibleURL(for: NSFileProviderItemIdentifier.rootContainer) { url, _ in
            DispatchQueue.main.async {
                guard let url else { unavailable(); return }
                revealFolderInFinder(url)
            }
        }
    }

    private func openInFinder(vault: VaultInfo) {
        Self.openRegisteredVaultInFinder(vault)
    }
}
