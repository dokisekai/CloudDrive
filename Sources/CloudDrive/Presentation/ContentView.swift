//
//  ContentView.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  主界面 - 可收起图标轨道、可拖动分隔线与卡片网格工作台
//

import SwiftUI
import AppKit
import Darwin
import FileProvider
import QuickLook
import CloudDriveCore
import CloudDriveSystem
import CloudDriveStorage
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveSync

struct ContentView: View {
    @EnvironmentObject var appState: AppState
    @EnvironmentObject var router: AppRouter
    @ObservedObject private var localization = LocalizationManager.shared
    /// REQ001-F.3.1：观察冲突中心聚合状态，侧边栏冲突计数随 refreshConflictState 翻转刷新。
    @ObservedObject private var conflictStore = ConflictCenterStore.shared
    /// 同步活动状态中心，侧边栏实时展示活动/异常计数。
    @ObservedObject private var activityStore = SyncActivityStore.shared
    /// macOS 14+ 打开 Settings scene 的官方环境动作（替代已被移除的 showSettingsWindow: 选择器）
    @Environment(\.openSettings) private var openSettings
    @Environment(\.layoutDirection) private var layoutDirection

    // 删除与警告弹窗
    @State private var vaultToDelete: VaultInfo?
    @State private var showingDeleteAlert = false
    @State private var alertMessage = ""
    @State private var showAlert = false
    @State private var nativePreviewURL: URL?
    @State private var nativePreviewScope: URL?
    @State private var nativePreviewTemporary: URL?

    /// The system URL belongs to Finder. Never remove it when dismissing preview.
    private func releaseNativePreviewResources() {
        nativePreviewScope?.stopAccessingSecurityScopedResource()
        nativePreviewScope = nil
        if let temporary = nativePreviewTemporary {
            try? FileManager.default.removeItem(at: temporary)
            nativePreviewTemporary = nil
        }
    }

    // 实时传输计数 & 网盘计数刷新
    @State private var activeTransferCount = LiveTransferStore.shared.getActiveTransfers().count
    @State private var driveCountTick = false
    @State private var didApplyInitialRoute = false
    @State private var sidebarWidth: CGFloat = 208
    @State private var expandedSidebarWidth: CGFloat = 208
    @State private var sidebarDragOrigin: CGFloat?
    private var sidebarCollapsed: Bool { sidebarWidth < 164 }
    @State private var consistencyVault: VaultInfo?

    private var visibleVaults: [VaultInfo] {
        appState.vaults.filter { $0.isEncrypted || $0.isStorageEnabled }
    }

    private enum MountStatusFilter: Hashable { case all, mounted, unmounted }
    @State private var mountStatus: MountStatusFilter = .all
    @State private var lastVaultCategory: SidebarDestination = .allVaults

    private var encryptedVaults: [VaultInfo] { visibleVaults.filter(\.isEncrypted) }
    private var directVaults: [VaultInfo] { visibleVaults.filter { !$0.isEncrypted } }

    private var activeVaultCategory: SidebarDestination {
        switch router.destination {
        case .allVaults, .encryptedVaults, .directVaults: return router.destination
        case .fileBrowser: return lastVaultCategory
        default: return lastVaultCategory
        }
    }

    private var categoryVaults: [VaultInfo] {
        switch activeVaultCategory {
        case .encryptedVaults: return encryptedVaults
        case .directVaults: return directVaults
        default: return visibleVaults
        }
    }

    private func selectVaultCategory(_ category: SidebarDestination) {
        lastVaultCategory = category
        mountStatus = .all
        router.destination = category
    }

    private var filteredVaults: [VaultInfo] {
        let query = router.searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return categoryVaults.filter { vault in
            if !query.isEmpty && !vault.name.localizedCaseInsensitiveContains(query) { return false }
            switch mountStatus {
            case .all: return true
            case .mounted: return vault.isMounted
            case .unmounted: return !vault.isMounted
            }
        }
    }

    private var effectiveDriveCount: Int {
        _ = driveCountTick
        let savedDrives = DriveStore.shared.list()
        return savedDrives.filter { $0.config.isEnabled }.count
    }

    var body: some View {
        HStack(spacing: 0) {
            Group {
                if sidebarCollapsed { collapsedSidebar }
                else { sidebarView }
            }
            .frame(width: sidebarWidth)
            .frame(maxHeight: .infinity)
            .background(CDColor.Surface.sidebar)
            sidebarDivider
            VStack(spacing: 0) {
                if !appState.isBaiduOffline, let retryAt = appState.rateLimitRetryAt, retryAt > Date() {
                    let info = appState.rateLimitInfo ?? StorageRateLimitInfo(kind: .serverFrequencyLimit, retryAt: retryAt)
                    RateLimitBannerView(info: info, retryAt: retryAt) {
                        for vault in appState.vaults where vault.storageType == .baidupan && vault.isStorageEnabled {
                            SyncManager.forVault(vault.id).retryNow()
                        }
                        appState.refreshRateLimitState()
                    }
                }
                if appState.finderSharedStateUnavailable {
                    Label(L("ui.macos_finder_shared_state_is_unavailable_app_and_fin.3e849c958e"), systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 8)
                }
                if let incident = appState.finderDownloadIncident {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(L("ui.latest_finder_download_failed_1.8a7d18469b", localizedDateTime(incident.occurredAt, dateStyle: .none, timeStyle: .short)))
                            .font(.callout.weight(.semibold))
                        Text(incident.localizedUserHint(cooldownActive: appState.rateLimitInfo?.errorCode != nil && appState.rateLimitInfo?.isActive == true))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.orange.opacity(0.10))
                }
                detailView
            }
            .frame(minWidth: 660, maxWidth: .infinity, minHeight: 480, maxHeight: .infinity)
                .navigationTitle(L("field_baidupan_app_folder_placeholder"))
                .quickLookPreview($nativePreviewURL)
                .onChange(of: nativePreviewURL) { _, newValue in
                    if newValue == nil { releaseNativePreviewResources() }
                }
                .onDisappear {
                    nativePreviewURL = nil
                    releaseNativePreviewResources()
                }
                .sheet(item: $router.activeSheet) { sheet in
                    sheetContent(for: sheet)
                }
                .sheet(item: $consistencyVault) { vault in
                    StoreConsistencyView(vaults: [(id: vault.id, name: vault.name)], initialVaultId: vault.id, startsInRemoteMode: true)
                }
                .onAppear {
                    router.openSettingsAction = { openSettings() }
                    configureSyncActivityStore()
                    if !didApplyInitialRoute {
                        didApplyInitialRoute = true
                        if router.destination == .allVaults {
                            if visibleVaults.isEmpty { router.destination = .drives }
                        }
                    }
                }
                .alert(L("tip"), isPresented: $showAlert) {
                    Button(L("confirm"), role: .cancel) { }
                } message: {
                    Text(alertMessage)
                }
                .alert(L("ui.permanently_delete_local_library.443b2d9602"), isPresented: $showingDeleteAlert) {
                    Button(L("cancel"), role: .cancel) {
                        vaultToDelete = nil
                    }
                    Button(L("ui.permanently_delete_local_library.443b2d9602"), role: .destructive) {
                        if let vault = vaultToDelete {
                            appState.deleteVault(vault)
                            if case .fileBrowser(vault.id) = router.destination {
                                router.destination = .allVaults
                            }
                            vaultToDelete = nil
                        }
                    }
                } message: {
                    if let vault = vaultToDelete {
                        Text(L("ui.permanently_remove_the_local_library_arg_this_remove.16f06ca980", isolatedConfirmationName(vault.name)))
                        // REQ001-F.4.1（AD-99 R-b/R-d）：百度库追加远端回收站窗口教育提示——vip_type 取 cachedTier 权威缓存（6h TTL），vault.id→"default" 双键回退（EditVaultSheet 先例）；nil→区间兜底文案，不猜天数、不谎称「立即不可恢复」
                        if vault.storageType == .baidupan {
                            if let tier = BaiduPanTokenStore().cachedTier(vaultID: vault.id) ?? BaiduPanTokenStore().cachedTier(vaultID: "default") {
                                Text("\n\n" + L("vault_remove_recycle_window", tier.localizedName, "\(tier.recycleBinRetentionDays)"))
                            } else {
                                Text("\n\n" + L("vault_remove_recycle_window_unknown"))
                            }
                            Text("\n\n" + L("vault_remove_recycle_cipher_note"))
                        }
                    }
                }
        }
        .frame(minWidth: 840, idealWidth: 960, minHeight: 500, idealHeight: 640)
        .onReceive(NotificationCenter.default.publisher(for: FileProgressPublisher.transferDidUpdateNotification)) { _ in
            activeTransferCount = LiveTransferStore.shared.getActiveTransfers().count
        }
        .onReceive(NotificationCenter.default.publisher(for: FileProgressPublisher.transferDidCompleteNotification)) { _ in
            activeTransferCount = LiveTransferStore.shared.getActiveTransfers().count
        }
        .onReceive(NotificationCenter.default.publisher(for: Notification.Name("DriveStoreDidChange"))) { _ in
            driveCountTick.toggle()
        }
    }

    // MARK: - 侧边栏

    private func expandSidebar() {
        withAnimation(.easeInOut(duration: 0.16)) { sidebarWidth = expandedSidebarWidth }
    }

    private func collapseSidebar() {
        expandedSidebarWidth = min(250, max(188, sidebarWidth))
        withAnimation(.easeInOut(duration: 0.16)) { sidebarWidth = 56 }
    }

    private var sidebarControl: some View {
        Button(action: collapseSidebar) {
            Image(systemName: layoutDirection == .rightToLeft ? "sidebar.right" : "sidebar.left")
                .flipsForRightToLeftLayoutDirection(false)
                .font(.system(size: 15, weight: .medium))
                .foregroundStyle(.secondary)
                .frame(width: 26, height: 26)
        }
        .buttonStyle(.borderless)
        .help(L("ui.collapse_sidebar.4ce42d686c"))
        .accessibilityLabel(L("ui.collapse_sidebar.4ce42d686c"))
    }

    private var sidebarDivider: some View {
        Rectangle()
            .fill(Color.clear)
            .frame(width: 7)
            .overlay(Rectangle().fill(CDColor.Border.subtle).frame(width: 1))
            .contentShape(Rectangle())
            .onHover { hovering in
                if hovering { NSCursor.resizeLeftRight.push() } else { NSCursor.pop() }
            }
            .gesture(DragGesture(minimumDistance: 2, coordinateSpace: .global)
                .onChanged { value in
                    if sidebarDragOrigin == nil { sidebarDragOrigin = sidebarWidth }
                    // Global drag coordinates are physical: a leading sidebar is on the right in RTL.
                    let horizontalExpansion = layoutDirection == .rightToLeft ? -value.translation.width : value.translation.width
                    sidebarWidth = min(250, max(56, (sidebarDragOrigin ?? sidebarWidth) + horizontalExpansion))
                }
                .onEnded { _ in
                    sidebarDragOrigin = nil
                    if sidebarCollapsed {
                        withAnimation(.easeInOut(duration: 0.12)) { sidebarWidth = 56 }
                    } else {
                        expandedSidebarWidth = max(188, sidebarWidth)
                        sidebarWidth = expandedSidebarWidth
                    }
                })
            .onTapGesture(count: 2) {
                if sidebarCollapsed { expandSidebar() } else { collapseSidebar() }
            }
            .help(L("ui.drag_to_resize_double_click_to_expand_or_collapse.207488e490"))
            .accessibilityLabel(L("ui.sidebar_divider.54ad5a1ae4"))
            .accessibilityAction {
                if sidebarCollapsed { expandSidebar() } else { collapseSidebar() }
            }
    }

    private var collapsedSidebar: some View {
        VStack(spacing: 8) {
            Button(action: expandSidebar) {
                Image("Logo").resizable().scaledToFit().frame(width: 30, height: 30)
                    .frame(width: 40, height: 40)
            }
            .buttonStyle(.plain)
            .help(L("ui.expand_sidebar.8a0dd79799"))
            .accessibilityLabel(L("ui.expand_sidebar.8a0dd79799"))
            .padding(.top, 10)
            Divider().padding(.horizontal, 10)
            railButton(L("ui.overview.8d76c09249"), icon: "square.grid.2x2", selected: isVaultOverviewActive && activeVaultCategory == .allVaults) {
                selectVaultCategory(.allVaults)
            }
            railButton(L("ui.encrypted_vaults.32abedbbd8"), icon: "lock.shield", selected: isVaultOverviewActive && activeVaultCategory == .encryptedVaults) {
                selectVaultCategory(.encryptedVaults)
            }
            railButton(L("ui.direct_mounts.9a506e752b"), icon: "folder", selected: isVaultOverviewActive && activeVaultCategory == .directVaults) {
                selectVaultCategory(.directVaults)
            }
            Divider().padding(.horizontal, 10)
            railButton(L("sidebar_drives"), icon: "externaldrive.connected.to.line.below", selected: router.destination == .drives) {
                router.destination = .drives
            }
            railButton(L("ui.transfers.5c518d1800"), icon: "arrow.up.arrow.down.circle", selected: router.destination == .transfers,
                       count: activityStore.snapshot.summary.badgeCount + activityStore.deadLetterItems.count) {
                router.destination = .transfers
            }
            if conflictStore.conflictCount > 0 {
                railButton(L("conflict_center_title"), icon: "exclamationmark.triangle.fill", selected: false,
                           count: conflictStore.conflictCount) { router.activeSheet = .conflictCenter }
            }
            railButton(L("ui.activity_log.3cc3b357ca"), icon: "doc.text.magnifyingglass", selected: router.destination == .activity) {
                router.destination = .activity
            }
            Color.clear.frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .onTapGesture(perform: expandSidebar)
                .accessibilityHidden(true)
            Divider().padding(.horizontal, 10)
            railButton(L("ui.settings.8d4d0d8541"), icon: "gearshape", selected: false) { router.openSettingsWindow() }
                .padding(.bottom, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func railButton(_ title: String, icon: String, selected: Bool, count: Int = 0,
                            action: @escaping () -> Void) -> some View {
        Button(action: action) {
            ZStack(alignment: .topTrailing) {
                Image(systemName: icon)
                    .font(.system(size: 17, weight: .medium))
                    .foregroundStyle(selected ? Color.white : Color.secondary)
                    .frame(width: 38, height: 38)
                    .background(selected ? Color.accentColor : Color.clear, in: RoundedRectangle(cornerRadius: CDRadius.md))
                if count > 0 {
                    Text(count > 99 ? "99+" : "\(count)")
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 4).padding(.vertical, 2)
                        .background(Color.orange, in: Capsule())
                        .offset(x: 4, y: -3)
                }
            }
        }
        .buttonStyle(.plain)
        .help(count > 0 ? "\(title) · \(count)" : title)
        .accessibilityLabel(title)
        .accessibilityValue(count > 0 ? "\(count)" : "")
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var sidebarView: some View {
        VStack(spacing: 0) {
            // 顶部品牌区
            HStack(spacing: 10) {
                if let logo = NSImage(named: "Logo") {
                    Image(nsImage: logo)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 26, height: 26)
                        .accessibilityHidden(true)
                } else {
                    Image(systemName: "lock.icloud")
                        .font(.system(size: 21, weight: .medium))
                        .foregroundStyle(.blue)
                        .frame(width: 26, height: 26)
                        .accessibilityHidden(true)
                }

                VStack(alignment: .leading, spacing: 1) {
                    Text(L("app_name"))
                        .font(.system(size: 14, weight: .bold))
                        .foregroundColor(.primary)
                    Text(L("ui.cloud_workspace.7216cc8cef"))
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                }
                Spacer(minLength: 0)
                sidebarControl
            }
            .padding(.horizontal, 12)
            .padding(.top, 14)
            .padding(.bottom, 12)

            Divider()
                .padding(.horizontal, 10)

            ScrollView {
                VStack(alignment: .leading, spacing: CDSpacing.lg) {
                    // 1. 加密库列表：进入管理详情，文件操作由 Finder 负责。
                    VStack(alignment: .leading, spacing: 3) {
                        SidebarSectionHeader(title: L("ui.file_spaces.e93b04c492"))
                        SidebarFilterRow(
                            title: L("ui.overview.8d76c09249"), icon: "square.grid.2x2", count: visibleVaults.count,
                            iconColor: .blue, isSelected: isVaultOverviewActive && activeVaultCategory == .allVaults
                        ) { selectVaultCategory(.allVaults) }
                        SidebarFilterRow(
                            title: L("ui.encrypted_vaults.32abedbbd8"), icon: "lock.shield", count: encryptedVaults.count,
                            iconColor: .blue, isSelected: isVaultOverviewActive && activeVaultCategory == .encryptedVaults
                        ) { selectVaultCategory(.encryptedVaults) }
                        SidebarFilterRow(
                            title: L("ui.direct_mounts.9a506e752b"), icon: "folder", count: directVaults.count,
                            iconColor: .teal, isSelected: isVaultOverviewActive && activeVaultCategory == .directVaults
                        ) { selectVaultCategory(.directVaults) }
                    }

                    // 2. 存储源
                    VStack(alignment: .leading, spacing: 3) {
                        SidebarSectionHeader(title: L("ui.management.72c3c10add"))

                        SidebarFilterRow(
                            title: L("sidebar_drives"),
                            icon: "externaldrive.connected.to.line.below",
                            count: effectiveDriveCount,
                            iconColor: .blue,
                            isSelected: router.destination == .drives
                        ) {
                            router.destination = .drives
                        }

                        // 传输列表（面向日常用户：上传/下载/进度/已完成/异常）
                        SidebarFilterRow(
                            title: L("ui.transfers.5c518d1800"),
                            icon: "arrow.up.arrow.down.circle",
                            count: activityStore.snapshot.summary.badgeCount + activityStore.deadLetterItems.count,
                            iconColor: activityStore.snapshot.summary.hasAttentionItems ? .orange : .blue,
                            isSelected: router.destination == .transfers
                        ) {
                            router.destination = .transfers
                        }

                        // 对齐 iCloud 全自动冲突处理体验：正常 412 冲突已在后台自动保留双副本，
                        // 仅在极少数未自动分叉的边缘冲突存在时才在侧边栏显示入口。
                        if ConflictCenterStore.shared.conflictCount > 0 {
                            SidebarFilterRow(
                                title: L("conflict_center_title"),
                                icon: "exclamationmark.triangle.fill",
                                count: ConflictCenterStore.shared.conflictCount,
                                iconColor: .orange,
                                isSelected: false
                            ) {
                                router.activeSheet = .conflictCenter
                            }
                        }

                        SidebarFilterRow(
                            title: L("ui.activity_log.3cc3b357ca"), icon: "doc.text.magnifyingglass", count: 0,
                            iconColor: .secondary, isSelected: router.destination == .activity
                        ) { router.destination = .activity }
                    }
                }
                .padding(.vertical, 10)
            }

            // 底部轻量传输状态条
            if activeTransferCount > 0 {
                Divider()
                HStack(spacing: CDSpacing.sm) {
                    ProgressView()
                        .controlSize(.mini)
                    Text(L("sidebar_syncing_files", activeTransferCount))
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(CDColor.Status.syncing.opacity(0.08))
            }
            Divider()
                .padding(.horizontal, 10)
            SidebarFilterRow(title: L("ui.settings.8d4d0d8541"), icon: "gearshape", count: 0,
                             iconColor: .secondary, isSelected: false) {
                router.openSettingsWindow()
            }
            .padding(.vertical, 8)
        }
    }

    private var vaultFilterBar: some View {
        let mounted = categoryVaults.filter(\.isMounted).count
        return VStack(alignment: .leading, spacing: 12) {
            HStack(alignment: .center, spacing: 12) {
                CDPageHeading(title: detailTitle, subtitle: "",
                              icon: activeVaultCategory == .encryptedVaults ? "lock.shield" :
                                    activeVaultCategory == .directVaults ? "folder" : "square.grid.2x2")
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(L("ui.search_libraries.771eb4d0fa"), text: $router.searchText).textFieldStyle(.plain)
                    if !router.searchText.isEmpty {
                        Button { router.searchText = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain).help(L("ui.clear_search.4d75e7c6cf"))
                    }
                }
                .padding(9)
                .background(CDColor.Surface.card, in: RoundedRectangle(cornerRadius: CDRadius.md))
                .overlay(RoundedRectangle(cornerRadius: CDRadius.md).strokeBorder(CDColor.Border.subtle))
                .frame(width: 220)
            }
            HStack(spacing: 12) {
                CDCountTile(title: L("ui.overview.8d76c09249"), value: visibleVaults.count, icon: "square.grid.2x2",
                            tint: .accentColor, selected: activeVaultCategory == .allVaults) { selectVaultCategory(.allVaults) }
                CDCountTile(title: L("ui.encrypted_vaults.32abedbbd8"), value: encryptedVaults.count, icon: "lock.shield",
                            tint: .blue, selected: activeVaultCategory == .encryptedVaults) { selectVaultCategory(.encryptedVaults) }
                CDCountTile(title: L("ui.direct_mounts.9a506e752b"), value: directVaults.count, icon: "folder",
                            tint: .teal, selected: activeVaultCategory == .directVaults) { selectVaultCategory(.directVaults) }
            }
            HStack {
                Picker(L("ui.mount_status.493cfa25cf"), selection: $mountStatus) {
                    Text(L("log_level_all") + " · \(categoryVaults.count)").tag(MountStatusFilter.all)
                    Text(L("vault_status_mounted") + " · \(mounted)").tag(MountStatusFilter.mounted)
                    Text(L("vault_status_unmounted") + " · \(categoryVaults.count - mounted)").tag(MountStatusFilter.unmounted)
                }
                .pickerStyle(.segmented)
                .labelsHidden()
                .frame(maxWidth: 345)
                .accessibilityLabel(L("ui.mount_status.493cfa25cf"))
                Spacer()
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 20)
        .padding(.bottom, 8)
    }

    private var isVaultOverviewActive: Bool {
        switch router.destination {
        case .allVaults, .encryptedVaults, .directVaults, .fileBrowser: return true
        default: return false
        }
    }

    private func requestDeleteVault(_ vault: VaultInfo) {
        if vault.isMounted {
            alertMessage = L("ui.arg_is_mounted_unmount_it_before_removing_the_local_.642689e031", "\(vault.name)")
            showAlert = true
        } else {
            vaultToDelete = vault
            showingDeleteAlert = true
        }
    }

    // MARK: - 主画布

    @ViewBuilder
    private var detailView: some View {
        VStack(spacing: 0) {
            if router.destination == .drives {
                DrivesView()
            } else if router.destination == .transfers {
                TransferListView(
                    store: activityStore,
                    onOpenConflicts: { router.activeSheet = .conflictCenter },
                    onOpenActivityLog: { router.destination = .activity }
                )
            } else if router.destination == .activity {
                SyncActivityView(
                    store: activityStore,
                    vaults: appState.vaults.map { (id: $0.id, name: $0.name) },
                    onOpenConflicts: { router.activeSheet = .conflictCenter },
                    onOpenLogs: { LogWindowController.shared.openLogWindow(for: .fileOps) },
                    onRetryItem: { item in
                        guard item.canRetry && !item.isDeletionProofRequired else { return }
                        SyncManager.forVault(item.vaultId).processSyncQueue()
                        activityStore.scheduleRefresh()
                    },
                    onDismissItem: { item in
                        guard item.canDismiss else { return }
                        SyncManager.forVault(item.vaultId).removeItem(id: item.id)
                        activityStore.refreshNow()
                    },
                    onRevealItem: { _ in
                        selectVaultCategory(.allVaults)
                        mountStatus = .mounted
                    }
                )
            } else if case .fileBrowser(let vaultId) = router.destination,
                      let vault = appState.vaults.first(where: { $0.id == vaultId }) {
                if vault.isStorageEnabled {
                    fileBrowserView(for: vault).id(vault.id)
                } else {
                    VStack(spacing: 12) {
                        Image(systemName: "info.circle").font(.largeTitle)
                        Text(L("storage_disabled")).font(.title2)
                        Text(L("baidu_direct_disabled")).foregroundStyle(.secondary)
                            .multilineTextAlignment(.center).frame(maxWidth: 500)
                        Button(L("drives_add")) { router.activeSheet = .addDrive }
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .padding()
                }
            } else {
                vaultFilterBar
                if categoryVaults.isEmpty {
                    emptyVaultsView
                } else if filteredVaults.isEmpty {
                    emptyFilterResultsView
                } else {
                    VaultListView(
                        vaults: filteredVaults,
                        appState: appState,
                        onRequestDelete: { vault in
                            requestDeleteVault(vault)
                        },
                        onEdit: { vault in
                            router.activeSheet = .editVault(vault)
                        },
                        onChangePassword: { vault in
                            router.activeSheet = .changePassword(vault)
                        },
                        onOpenFileBrowser: { vault in
                            lastVaultCategory = activeVaultCategory
                            router.destination = .fileBrowser(vault.id)
                        },
                        onViewTransfers: { vault in
                            activityStore.transferVaultId = vault.id
                            router.destination = .transfers
                        },
                        onConsistencyCheck: { vault in consistencyVault = vault }
                    )
                }
            }
        }
        .background(CDColor.Surface.window)
    }

    private var emptyVaultsView: some View {
        VStack(spacing: CDSpacing.lg) {
            Spacer()
            ZStack {
                Circle()
                    .fill(Color.orange.opacity(0.1))
                    .frame(width: 84, height: 84)
                Image(systemName: activeVaultCategory == .directVaults ? "folder" : "lock.shield.fill")
                    .font(.system(size: 38))
                    .foregroundColor(.orange)
            }

            VStack(spacing: 6) {
                Text(activeVaultCategory == .directVaults ? L("ui.no_direct_mounts_yet.f3d073b0da") :
                     activeVaultCategory == .encryptedVaults ? L("ui.no_encrypted_vaults_yet.78272ebb43") : L("ui.no_libraries_yet.a405b6d348"))
                    .font(.title3.weight(.semibold))
                Text(activeVaultCategory == .directVaults
                     ? L("ui.choose_a_storage_connection_in_drive_management_and_.1177feb20a")
                     : activeVaultCategory == .encryptedVaults
                     ? L("ui.create_or_import_a_cryptomator_vault_in_drive_manage.074f73c228")
                     : L("ui.connect_storage_to_create_or_import_a_vault_or_mount.6e85f87ddc"))
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 420)
            }

            HStack(spacing: CDSpacing.md) {
                Button {
                    router.destination = .drives
                } label: {
                    Label(L("empty_vaults_go_drives"), systemImage: "externaldrive.fill")
                }
                .buttonStyle(.borderedProminent)

                Button {
                    router.activeSheet = .addDrive
                } label: {
                    Label(L("empty_vaults_add_drive"), systemImage: "plus")
                }
                .buttonStyle(.bordered)
            }
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyFilterResultsView: some View {
        VStack(spacing: 14) {
            Spacer()
            Image(systemName: "tray")
                .font(.system(size: 38))
                .foregroundColor(.secondary.opacity(0.5))

            Text(L("ui.no_matching_libraries.a1172e0967"))
                .font(.headline)
                .foregroundColor(.primary)

            Button(L("ui.clear_filters.5ea61be27e")) {
                router.searchText = ""
                mountStatus = .all
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - 工具栏与弹窗路由

    @ViewBuilder
    private func sheetContent(for sheet: ActiveSheet) -> some View {
        switch sheet {
        case .addDrive:
            AddDriveSheet {
                driveCountTick.toggle()
            }
            .environmentObject(appState)
        case .editDrive(let drive):
            AddDriveSheet(editingDrive: drive) {
                driveCountTick.toggle()
            }
            .environmentObject(appState)
        case .newVault(let drive):
            NewVaultSheet(drive: drive)
                .environmentObject(appState)
        case .importVault(let drive):
            ImportVaultSheet(drive: drive)
                .environmentObject(appState)
        case .directMount(let drive):
            ImportVaultSheet(drive: drive, directOnly: true)
                .environmentObject(appState)
        case .editVault(let vault):
            EditVaultSheet(vault: vault)
                .environmentObject(appState)
        case .changePassword(let vault):
            ChangeVaultPasswordSheet(vault: vault)
                .environmentObject(appState)
        case .conflictCenter:
            // REQ001-F.3.1（G-C.2）：同步冲突中心面板。
            ConflictCenterView()
                .environmentObject(appState)
        }
    }

    private func fileBrowserView(for vault: VaultInfo) -> some View {
        // Browser closures may outlive a mount switch, and preparation installs a new session.
        func requireVaultSession() throws -> VirtualFileSystem {
            let session = appState.vfs
            guard session.vaultId == vault.id, session.activeProvider?.vaultId == vault.id else {
                throw VFSError.vaultNotFound(L("ui.vault_session_changed_reopen_the_vault_and_retry.969a1efa9f"))
            }
            return session
        }
        let cryptoLabel = vault.isEncrypted ? "ENCRYPTED" : "PLAIN"
        func audit(
            op: OperationAuditLog.Op, file: String, path: String, crypto: String,
            result: OperationAuditLog.Result, cache: String? = nil, remote: String? = nil,
            detail: String? = nil, error: Error? = nil
        ) {
            let failure = error.map(StorageAuditFailure.init)
            let phase: String
            switch op {
            case .list: phase = "remoteRead"
            case .download: phase = "downloadPipeline"
            case .upload: phase = "uploadPipeline"
            default: phase = "appOperation"
            }
            let status = failure?.status
            let fields = ["source=app", detail, failure.map { "phase=\(phase) reason=\($0.reason)" }]
                .compactMap { $0 }.joined(separator: " ")
            OperationAuditLog.record(op: op, file: file, path: path, crypto: crypto, result: result,
                                     cache: cache, remote: remote, detail: fields, vaultId: vault.id,
                                     httpStatus: status)
        }

        return VaultFileBrowserView(
            vaultId: vault.id,
            vaultName: vault.name,
            isEncrypted: vault.isEncrypted,
            isBaiduVault: vault.storageType == .baidupan,
            onPrepareVault: {
                try await ensureBrowserVaultReady(vault)
            },
            onListDirectory: { dirId, _ in
                let vfs = try requireVaultSession()
                do {
                    let raw = try await vfs.listOnlineDirectory(directoryId: dirId)
                    var layout = try vfs.systemAreaPlan()?.layout
                    if vfs.isEncrypted, layout == nil,
                       raw.contains(where: { VaultSystemAreaLayout.isReservedRootName($0.name, parentID: $0.parentId) }) {
                        // Same identity-based recognition as Finder; never provision or hide an unrelated same-name root.
                        do { layout = try await vfs.discoverSystemArea() }
                        catch { logWarning(.fileOps, "Browser management area not adopted; foreign directory remains visible") }
                    }
                    guard try requireVaultSession() === vfs else { throw VFSError.vaultNotFound("Vault changed during listing") }
                    let result = try raw.filter { try !vfs.isManagedSystemItem($0, verifiedLayout: layout) }
                    audit(op: .list, file: "-", path: dirId, crypto: cryptoLabel, result: .ok, cache: "MISS", detail: "mode=online count=\(result.count)")
                    return result
                } catch {
                    audit(op: .list, file: "-", path: dirId, crypto: cryptoLabel, result: .fail, error: error)
                    throw error
                }
            },
            onListAllDirectories: {
                let vfs = try requireVaultSession()
                var result: [(id: String, path: String)] = [("ROOT", L("ui.root.7b9fab1755"))]
                func walk(parentId: String, prefix: String, depth: Int) {
                    guard depth < 6 else { return }
                    let children = (try? vfs.listDirectory(directoryId: parentId)) ?? []
                    for child in children where child.isDirectory {
                        if (try? vfs.isManagedSystemItem(child)) != false { continue }
                        let p = "\(prefix)/\(child.name)"
                        result.append((child.id, p))
                        walk(parentId: child.id, prefix: p, depth: depth + 1)
                    }
                }
                walk(parentId: "ROOT", prefix: "", depth: 0)
                return result
            },
            onInspectItem: { itemId in
                let vfs = try requireVaultSession()
                let diag = try vfs.inspectFileDiagnostic(itemId: itemId)
                audit(
                    op: .resolve,
                    file: diag.displayName,
                    path: diag.cleartextPath,
                    crypto: diag.isEncryptedVault ? (diag.isShortenedName ? "ENCRYPTED(.c9s)" : "ENCRYPTED") : "PLAIN",
                    result: .ok,
                    remote: diag.remoteCipherPath,
                    detail: "mode=path-diagnostic"
                )
                return diag
            },
            onPreviewItem: { item in
                let ext = (item.name as NSString).pathExtension
                let previewURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("clouddrive-preview-\(UUID().uuidString)")
                    .appendingPathExtension(ext.isEmpty ? "bin" : ext)
                var handedOff = false
                defer { if !handedOff { try? FileManager.default.removeItem(at: previewURL) } }
                var previewSource = "REMOTE"
                do {
                    let vfs = try requireVaultSession()
                    let sync = vfs.syncManager
                    func copyPendingEdit() throws -> Bool {
                        let metadata = try sync.getMetadataPersistent(fileId: item.id)
                        let queued = try sync.queue.itemsForFilePersistent(fileId: item.id)
                        guard metadata?.syncStatus != .pendingDelete else { throw VFSError.fileNotFound }
                        guard metadata?.syncStatus.protectsLocalChanges == true || !queued.isEmpty else { return false }
                        // Only the journal's own local file is authoritative for pending edits.
                        guard let path = metadata?.localPath else {
                            throw VFSError.fileOperationFailed(L("ui.local_changes_have_not_synced_unable_to_read_the_loc.88f4240325"))
                        }
                        if FileManager.default.fileExists(atPath: previewURL.path) {
                            try FileManager.default.removeItem(at: previewURL)
                        }
                        try FileManager.default.copyItem(at: URL(fileURLWithPath: path), to: previewURL)
                        return true
                    }
                    if try sync.withJournalCommit({ try copyPendingEdit() }) {
                        previewSource = "LOCAL_PENDING"
                    } else if vault.isMounted {
                        // Resolve the exact immutable File Provider identity, not a guessed file path.
                        // Opening this URL lets macOS reuse materialized bytes or fetch on demand.
                        let stableID = try vfs.stableItemIdentifier(for: item.id)
                        guard let manager = FileProviderDomainService.shared.getManager(for: vault) else {
                            throw VFSError.fileOperationFailed(L("ui.finder_file_is_unavailable_remount_the_vault.1153e946f1"))
                        }
                        let systemURL = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<URL, Error>) in
                            manager.getUserVisibleURL(for: NSFileProviderItemIdentifier(stableID)) { url, error in
                                if let error { continuation.resume(throwing: error) }
                                else if let url { continuation.resume(returning: url) }
                                else { continuation.resume(throwing: CocoaError(.fileReadNoSuchFile)) }
                            }
                        }
                        try Task.checkCancellation()
                        guard try requireVaultSession() === vfs,
                              try vfs.resolveItemIdentifier(stableID) == item.id else {
                            throw VFSError.fileOperationFailed(L("ui.file_identity_or_vault_changed_preview_again.35ea28d32c"))
                        }
                        // A newly accepted local save takes precedence over a previously resolved URL.
                        if try sync.withJournalCommit({ try copyPendingEdit() }) {
                            previewSource = "LOCAL_PENDING"
                        } else {
                            guard systemURL.startAccessingSecurityScopedResource() else {
                                throw CocoaError(.fileReadNoPermission)
                            }
                            previewSource = "SYSTEM_FILE_PROVIDER"
                            releaseNativePreviewResources()
                            nativePreviewScope = systemURL
                            nativePreviewURL = systemURL
                            audit(op: .resolve, file: item.name, path: item.parentId, crypto: cryptoLabel,
                                  result: .ok, remote: item.remotePath, detail: "mode=preview content=SYSTEM_FILE_PROVIDER")
                            return
                        }
                    } else {
                        guard let remotePath = item.remotePath, !remotePath.isEmpty else { throw VFSError.fileNotFound }
                        // An unmounted vault has no Finder file. Download only a temporary preview.
                        // Do not overwrite the shared cache or sync metadata.
                        _ = try await vfs.downloadConflictContent(fileId: item.id, remotePath: remotePath, to: previewURL)
                        guard try requireVaultSession() === vfs else {
                            throw VFSError.fileOperationFailed(L("ui.vault_switched_preview_again.041b83836a"))
                        }
                        // A local edit accepted while the request was running takes precedence.
                        if try sync.withJournalCommit({ try copyPendingEdit() }) { previewSource = "LOCAL_PENDING" }
                    }
                    try Task.checkCancellation()
                    // Quick Look owns only this short-lived preview copy; dismissal removes it.
                    releaseNativePreviewResources()
                    nativePreviewTemporary = previewURL
                    nativePreviewURL = previewURL
                    handedOff = true
                    audit(op: .download, file: item.name, path: item.parentId, crypto: cryptoLabel,
                          result: .ok, cache: previewSource == "REMOTE" ? "MISS" : "HIT",
                          remote: item.remotePath, detail: "mode=preview content=\(previewSource)")
                    activityStore.scheduleRefresh()
                } catch {
                    if !Task.isCancelled {
                        audit(op: .download, file: item.name, path: item.parentId, crypto: cryptoLabel,
                              result: .fail, remote: item.remotePath, detail: "mode=preview content=\(previewSource)", error: error)
                        activityStore.scheduleRefresh()
                    }
                    throw error
                }
            },
            onUploadFiles: { urls, parentId in
                for url in urls {
                    let vfs = try requireVaultSession()
                    let name = url.lastPathComponent
                    do {
                        try SyncManager.forVault(vault.id).requireTransferWritable(parentId, addingChild: true)
                    let (fileId, remotePath) = try vfs.resolveFileDestination(
                            name: name, parentId: parentId, rootStoragePath: vault.storagePath
                        )
                        let plainPath = try strictMutationPath(vfs: vfs, name: name, parentId: parentId)
                        let ignore = IgnoreRuleEngine.shared
                        let excluded = name.hasSuffix(".nosync")
                            || ignore.shouldIgnore(path: plainPath, name: name, isDirectory: false, vaultId: vault.id)
                            || ignore.isUserExcluded(vaultId: vault.id, path: name)
                            || ignore.isUserExcluded(vaultId: vault.id, path: plainPath)
                        let manager = SyncManager.forVault(vault.id)
                        let securityScoped = url.startAccessingSecurityScopedResource()
                        defer { if securityScoped { url.stopAccessingSecurityScopedResource() } }
                        let values = try url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey])
                        guard values.isRegularFile == true, values.isSymbolicLink != true, let size = values.fileSize else {
                            throw VFSError.invalidPath
                        }
                        let accepted = try vfs.withNamespaceCreateAcceptance(parentId: parentId, name: name, isDirectory: false, protectPendingMoves: true) {
                          try manager.withJournalCommit {
                            if !FileSlotTimelineFeature.isEnabled(forVaultId: vault.id, qualifiedEncryptedStorage: vault.isQualifiedEncryptedStorage), try vfs.database.isManagedFileSlot(remotePath: remotePath) {
                                throw NSFileProviderError(.filenameCollision)
                            }
                            let chosenId = try vfs.database.selectFileCreateKey(
                                canonicalId: fileId, parentId: parentId, name: name, remotePath: remotePath
                            )
                            guard try !vfs.database.listChildren(parentId: parentId).contains(where: {
                                $0.name.localizedCaseInsensitiveCompare(name) == .orderedSame
                            }), try manager.inspectCreateKeyConflict(objectId: chosenId) == nil else {
                                throw NSFileProviderError(.filenameCollision)
                            }
                            return try manager.acceptCreatedFile(
                                payloadURL: url, objectId: chosenId, parentId: parentId, name: name,
                                remotePath: remotePath, size: Int64(size), acceptedModifiedAt: Date(), isExcluded: excluded
                            )
                          }
                        }
                        audit(op: .upload, file: name, path: parentId, crypto: cryptoLabel,
                              result: excluded ? .skip : .queued, remote: remotePath)
                        FileProviderSync.shared.notifyFileChanged(vaultId: vault.id, fileId: accepted.metadata.fileId, parentId: parentId)
                    } catch {
                        audit(op: .upload, file: name, path: parentId, crypto: cryptoLabel, result: .fail, error: error)
                        throw error
                    }
                }
                activityStore.scheduleRefresh()
            },
            onReplaceFileContent: { item, localURL in
                let vfs = try requireVaultSession()
                do {
                    let manager = SyncManager.forVault(vault.id)
                    let scoped = localURL.startAccessingSecurityScopedResource()
                    defer { if scoped { localURL.stopAccessingSecurityScopedResource() } }
                    let attributes = try localURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                    guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else { throw VFSError.invalidPath }
                    try SyncManager.forVault(vault.id).requireTransferWritable(item.id)
                    let initial = try manager.getMetadataPersistent(fileId: item.id)
                    let directory = manager.queue.persistenceURL.deletingLastPathComponent().appendingPathComponent("pending_uploads")
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                    let staged = directory.appendingPathComponent(UUID().uuidString)
                    var mayBeReferenced = false
                    defer { if !mayBeReferenced { try? FileManager.default.removeItem(at: staged) } }
                    try FileManager.default.copyItem(at: localURL, to: staged)
                    let handle = try FileHandle(forWritingTo: staged)
                    defer { try? handle.close() }
                    try handle.synchronize()
                    let directoryFD = open(directory.path, O_RDONLY)
                    guard directoryFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    defer { _ = close(directoryFD) }
                    guard fsync(directoryFD) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                    let size = Int64(try staged.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
                    let metadata = try vfs.withNamespaceCreateAcceptance(parentId: item.parentId, name: item.name, isDirectory: false, protectPendingMoves: true) {
                      try manager.withJournalCommit {
                        guard try !vfs.database.isHiddenFileOwner(item.id),
                              let current = try vfs.getItem(id: item.id), !current.isDirectory,
                              current.name == item.name, current.parentId == item.parentId,
                              current.etag == item.etag, current.modifiedAt == item.modifiedAt,
                              let remote = current.remotePath, !remote.isEmpty else {
                            throw NSFileProviderError(.versionNoLongerAvailable)
                        }
                        let baseline = try manager.getMetadataPersistent(fileId: item.id)
                        guard baseline?.localPath == initial?.localPath,
                              baseline?.localModifiedAt == initial?.localModifiedAt,
                              baseline?.etag == initial?.etag,
                              baseline?.remoteETag == initial?.remoteETag,
                              baseline?.syncStatus != .pendingDelete else {
                            throw NSFileProviderError(.versionNoLongerAvailable)
                        }
                        let path = try strictMutationPath(vfs: vfs, name: current.name, parentId: current.parentId)
                        let excluded = baseline?.syncStatus == .localOnly || current.name.hasSuffix(".nosync")
                            || IgnoreRuleEngine.shared.shouldIgnore(path: path, name: current.name, isDirectory: false, vaultId: vault.id)
                            || IgnoreRuleEngine.shared.isUserExcluded(vaultId: vault.id, path: path)
                            || IgnoreRuleEngine.shared.isUserExcluded(vaultId: vault.id, path: current.name)
                        let modified = Date()
                        let etag = baseline?.etag ?? current.etag
                        var accepted = baseline ?? FileMetadata(fileId: item.id, name: current.name,
                            parentId: current.parentId, isDirectory: false, syncStatus: .pendingUpload)
                        accepted.syncStatus = excluded ? .localOnly : .pendingUpload
                        accepted.localPath = staged.path
                        accepted.remotePath = remote
                        accepted.localModifiedAt = modified
                        accepted.size = size
                        accepted.downloadProgress = 1
                        let operation: SyncOperation? = excluded ? nil : (vfs.isEncrypted
                            ? .encryptedUpload(fileId: item.id, fileName: current.name, parentId: current.parentId, localPath: staged.path, vaultId: vault.id)
                            : .upload(fileId: item.id, localPath: staged.path, remotePath: remote))
                        let stable = try operation.flatMap { try manager.uploadSourceStableIdentifier(for: $0) }
                        mayBeReferenced = true
                        if operation != nil {
                            _ = try manager.commitGeneration(payloadURL: staged, objectId: item.id,
                                parentId: current.parentId, name: current.name, isDirectory: false, remotePath: remote,
                                operationType: "modifyContent", expectedBaseETag: etag, currentETag: etag, size: size,
                                sourceStableId: stable, localModifiedAt: modified)
                        }
                        try manager.acceptSavePersistent(metadata: accepted, operation: operation, expectedETag: etag, sourceStableId: stable) {}
                        return accepted
                      }
                    }
                    audit(op: .upload, file: item.name, path: item.parentId, crypto: cryptoLabel,
                          result: metadata.syncStatus == .localOnly ? .skip : .queued, remote: metadata.remotePath, detail: "mode=replace")
                    FileProviderSync.shared.notifyFileChanged(vaultId: vault.id, fileId: metadata.fileId, parentId: metadata.parentId)
                } catch {
                    audit(op: .upload, file: item.name, path: item.parentId, crypto: cryptoLabel, result: .fail, remote: item.remotePath, detail: "mode=replace", error: error)
                    throw error
                }
                activityStore.scheduleRefresh()
            },
            onCreateFolder: { name, parentId in
                let vfs = try requireVaultSession()
                do {
                    let item: VirtualFileItem
                    try SyncManager.forVault(vault.id).requireTransferWritable(parentId, addingChild: true)
                    if let accepted = try vfs.tryAcceptDirectoryTimelineCreate(name: name, parentId: parentId, protectPendingMoves:true) {
                        item = accepted
                    } else {
                        item = try await vfs.createDirectory(name: name, parentId: parentId)
                    }
                    audit(op: .mkdir, file: name, path: parentId, crypto: cryptoLabel,
                          result: item.syncStatus == .pendingUpload ? .queued : .ok, remote: item.remotePath)
                    FileProviderSync.shared.notifyFileChanged(vaultId: vault.id, fileId: item.id, parentId: parentId)
                } catch {
                    audit(op: .mkdir, file: name, path: parentId, crypto: cryptoLabel, result: .fail, error: error)
                    throw error
                }
                activityStore.scheduleRefresh()
            },
            onRenameItem: { item, newName in
                let vfs = try requireVaultSession()
                do {
                    try SyncManager.forVault(vault.id).requireTransferWritable(item.id)
                    let moved = try await vfs.moveItemValidatingDirectory(itemId:item.id,newParentId:item.parentId,newName:newName) { current in
                        guard current.id==item.id,current.parentId==item.parentId,current.name==item.name,
                              current.modifiedAt==item.modifiedAt,current.etag==item.etag else { throw NSFileProviderError(.versionNoLongerAvailable) }
                    }
                    audit(op: .move, file: newName, path: item.parentId, crypto: cryptoLabel, result: moved.syncStatus == .pendingMove ? .queued : .ok, remote: moved.remotePath, detail: "from=\(item.name)")
                    FileProviderSync.shared.notifyFileChanged(vaultId: vault.id, fileId: moved.id, parentId: moved.parentId, oldParentId: item.parentId)
                } catch {
                    audit(op: .move, file: item.name, path: item.parentId, crypto: cryptoLabel, result: .fail, error: error)
                    throw error
                }
                activityStore.scheduleRefresh()
            },
            onMoveItem: { item, destParentId in
                let vfs = try requireVaultSession()
                do {
                    try SyncManager.forVault(vault.id).requireTransferWritable(item.id)
                    try SyncManager.forVault(vault.id).requireTransferWritable(destParentId, addingChild: true)
                    let moved = try await vfs.moveItemValidatingDirectory(itemId:item.id,newParentId:destParentId,newName:nil) { current in
                        guard current.id==item.id,current.parentId==item.parentId,current.name==item.name,
                              current.modifiedAt==item.modifiedAt,current.etag==item.etag else { throw NSFileProviderError(.versionNoLongerAvailable) }
                    }
                    audit(op: .move, file: item.name, path: destParentId, crypto: cryptoLabel, result: moved.syncStatus == .pendingMove ? .queued : .ok, remote: moved.remotePath, detail: "fromParent=\(item.parentId)")
                    FileProviderSync.shared.notifyFileChanged(vaultId: vault.id, fileId: moved.id, parentId: destParentId, oldParentId: item.parentId)
                } catch {
                    audit(op: .move, file: item.name, path: destParentId, crypto: cryptoLabel, result: .fail, error: error)
                    throw error
                }
                activityStore.scheduleRefresh()
            },
            onDeleteItem: { item in
                let vfs = try requireVaultSession()
                do {
                    let queued = try await vfs.acceptVaultDeletion(item, recursive: true) { current in
                        guard current.etag == item.etag, current.modifiedAt == item.modifiedAt, current.size == item.size else {
                            throw NSFileProviderError(.deletionRejected)
                        }
                    }
                    audit(op: .delete, file: item.name, path: item.parentId, crypto: cryptoLabel, result: queued ? .queued : .ok, remote: item.remotePath)
                    FileProviderSync.shared.notifyFileChanged(vaultId: vault.id, fileId: item.id, parentId: item.parentId)
                } catch {
                    audit(op: .delete, file: item.name, path: item.parentId, crypto: cryptoLabel, result: .fail, error: error)
                    throw error
                }
                activityStore.scheduleRefresh()
            },
            onDownloadItem: { item in
                let panel = NSSavePanel()
                panel.nameFieldStringValue = item.name
                guard panel.runModal() == .OK, let dest = panel.url else { return }
                let vfs = try requireVaultSession()
                let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("clouddrive-export-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: tempURL) }
                do {
                    guard let remotePath = item.remotePath, !remotePath.isEmpty else {
                        throw VFSError.fileNotFound
                    }
                    // 纯解密下载到临时文件，避免污染同步元数据中的 metadata.localPath
                    _ = try await vfs.downloadConflictContent(fileId: item.id, remotePath: remotePath, to: tempURL)
                    if FileManager.default.fileExists(atPath: dest.path) {
                        try FileManager.default.removeItem(at: dest)
                    }
                    try FileManager.default.copyItem(at: tempURL, to: dest)
                    audit(op: .download, file: item.name, path: dest.path, crypto: cryptoLabel, result: .ok, cache: "MISS", remote: remotePath, detail: "mode=export size=\(item.size)")
                } catch {
                    audit(op: .download, file: item.name, path: dest.path, crypto: cryptoLabel, result: .fail, remote: item.remotePath, detail: "mode=export", error: error)
                    throw error
                }
                activityStore.scheduleRefresh()
            },
            onRevealInFinder: { _ in
                VaultCardView.openRegisteredVaultInFinder(vault)
            },
            onClose: {
                router.destination = lastVaultCategory
            }
        )
    }

    /// 主 App 进程与 appex 进程各自持有独立的 VirtualFileSystem；
    /// 打开内置文件管理器前若当前库尚未在主 App 进程解锁，则自动从 Keychain 读取凭据并解锁。
    private func ensureBrowserVaultReady(_ vault: VaultInfo) async throws {
        if appState.vfs.vaultId == vault.id, appState.vfs.activeProvider != nil {
            return
        }
        let vaultPassword = appState.getVaultPassword(for: vault.id) ?? ""
        if vault.isEncrypted && vaultPassword.isEmpty {
            throw NSError(domain: "CloudDrive", code: -1, userInfo: [NSLocalizedDescriptionKey: L("ui.vault_password_unavailable_mount_or_unlock_the_vault.1bc8dc2c2e")])
        }
        let storagePassword = appState.getWebDAVPassword(for: vault.id) ?? ""
        try await appState.unlockVault(vaultId: vault.id, password: vault.isEncrypted ? vaultPassword : storagePassword)
    }

    private func strictMutationPath(vfs: VirtualFileSystem, name: String, parentId: String) throws -> String {
        var parent = parentId
        var names = [name]
        var seen: Set<String> = []
        while !["ROOT", "/", ""].contains(parent) {
            guard seen.insert(parent).inserted, let directory = try vfs.database.getDirectory(id: parent) else {
                throw VFSError.parentNotFound
            }
            names.append(directory.name)
            parent = directory.parentId ?? "ROOT"
        }
        return "/" + names.reversed().joined(separator: "/")
    }

    private func configureSyncActivityStore() {
        activityStore.configure(
            vaultNames: {
                Dictionary(appState.vaults.map { ($0.id, $0.name) }, uniquingKeysWith: { _, latest in latest })
            },
            vaultProtocols: {
                Dictionary(appState.vaults.map { ($0.id, $0.storageType.localizedName) }, uniquingKeysWith: { _, latest in latest })
            },
            loader: { names in
                var allItems: [SyncActivityItem] = []
                var running = 0
                var queued = 0
                var retryWait = 0
                var conflict = 0
                var failed = 0
                var completed = 0
                let activeTransfers = LiveTransferStore.shared.getActiveTransfers()

                for (vaultId, vaultName) in names {
                    let manager = SyncManager.forVault(vaultId)
                    let queueItems = (try? manager.queue.allItemsPersistent()) ?? []
                    let metas = (try? manager.getAllMetadataPersistent()) ?? []
                    let metaById = Dictionary(metas.map { ($0.fileId, $0) }, uniquingKeysWith: { _, latest in latest })
                    var progressMap: [String: SyncActivityTransferProgress] = [:]
                    let vaultTransfers = activeTransfers.filter { $0.vaultId == vaultId }
                    let queueById = Dictionary(queueItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
                    let proofItems = (try? manager.deletionProofActivityItems(vaultName: vaultName, queueItems: queueItems)) ?? []
                    let proofIds = Set(proofItems.map(\.id))
                    for t in vaultTransfers {
                        let queueRow = t.operationId.flatMap { queueById[$0] ?? manager.transferQueueItemId(for: $0).flatMap { queueById[$0] } }
                        if let queueRow, SyncActivitySnapshotProvider.isDeletionProofRequired(queueRow) || proofIds.contains(queueRow.id) {
                            continue
                        }
                        if let operationId = t.operationId, proofIds.contains("wal-proof:\(operationId)") {
                            continue
                        }
                        let kind: SyncActivityKind = t.kind == .downloading ? .download : .upload
                        if let queueRow, queueRow.startedAt != nil,
                           SyncActivitySnapshotProvider.activityKind(for: queueRow.operation) == kind {
                            progressMap[queueRow.id] = SyncActivityTransferProgress(
                                progress: t.progressFraction, completedBytes: t.completedBytes, totalBytes: t.totalBytes
                            )
                        } else {
                            // Finder hydrations don't necessarily create a queue row.
                            allItems.append(SyncActivityItem(
                                id: "live:\(t.id)", vaultId: vaultId, vaultName: vaultName,
                                fileId: t.fileId, displayName: t.fileName, relativePath: t.fileName,
                                kind: kind, phase: .running, progress: t.progressFraction,
                                totalBytes: t.totalBytes, completedBytes: t.completedBytes, updatedAt: t.lastUpdatedAt
                            ))
                            running += 1
                        }
                    }
                    let snap = SyncActivitySnapshotProvider.shared.buildSnapshot(
                        vaultId: vaultId,
                        vaultName: vaultName,
                        queueItems: queueItems,
                        metadataByFileId: metaById,
                        activeProgressByQueueId: progressMap,
                        walDeletionProofItems: proofItems
                    )
                    allItems.append(contentsOf: snap.items)
                    running += snap.summary.runningCount
                    queued += snap.summary.queuedCount
                    retryWait += snap.summary.retryWaitCount
                    conflict += snap.summary.conflictCount
                    failed += snap.summary.failedCount
                    completed += snap.summary.completedRecentCount
                }

                return SyncActivitySnapshot(
                    items: allItems,
                    summary: SyncActivitySummary(
                        runningCount: running,
                        queuedCount: queued,
                        retryWaitCount: retryWait,
                        conflictCount: conflict,
                        failedCount: failed,
                        completedRecentCount: completed
                    )
                )
            }
        )
    }

    private var detailTitle: String {
        switch router.destination {
        case .allVaults:       return L("ui.overview.8d76c09249")
        case .encryptedVaults: return L("ui.encrypted_vaults.32abedbbd8")
        case .directVaults:    return L("ui.direct_mounts.9a506e752b")
        case .drives:          return L("drives_title")
        case .transfers:       return L("ui.transfers.5c518d1800")
        case .activity:        return L("ui.activity.63aeb220a8")
        case .fileBrowser(let id): return (visibleVaults.first(where: { $0.id == id })?.name ?? "") + " · " + L("ui.file_viewer.3003e16ecb")
        }
    }

    private var subtitleText: String {
        switch router.destination {
        case .fileBrowser(let id):
            if let v = visibleVaults.first(where: { $0.id == id }) {
                let mount = v.isMounted ? L("sidebar_mounted") : L("status_unmounted")
                let storage = v.storageType.localizedName
                return "\(mount) · \(storage)"
            }
            return L("nav_subtitle_default")
        case .transfers:
            return L("ui.file_operation_progress_and_errors.97d720efeb")
        case .activity:
            return L("ui.operation_audit_cache_hits_and_trace_links.6f3579d754")
        case .drives:
            return L("ui.manage_configured_storage_providers.5ba31f1419")
        case .allVaults, .encryptedVaults, .directVaults:
            let count = categoryVaults.count
            return count == 0 ? L("nav_subtitle_default") : L("nav_subtitle_vault_count", count)
        }
    }
}

// MARK: - 侧边栏组件

private struct SidebarSectionHeader: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    let title: String

    var body: some View {
        Text(title)
            .font(.system(size: 10, weight: .bold))
            .foregroundColor(.secondary.opacity(0.8))
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 12)
            .padding(.bottom, 2)
    }
}

struct SidebarFilterRow: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    let title: String
    let icon: String
    let count: Int
    var iconColor: Color = .primary
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: icon)
                    .font(.system(size: 12))
                    .foregroundColor(isSelected ? .white : iconColor.opacity(0.85))
                    .frame(width: 18)

                Text(title)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(isSelected ? .white : .primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                    .help(title)

                Spacer(minLength: 4)

                if count > 0 {
                    Text("\(count)")
                        .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                        .monospacedDigit()
                        .foregroundColor(isSelected ? .white : .secondary)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1)
                        .background(
                            Capsule()
                                .fill(isSelected ? Color.white.opacity(0.24) : Color.secondary.opacity(0.12))
                        )
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: CDRadius.sm)
                    .fill(isSelected ? Color.accentColor : (isHovered ? CDColor.Surface.subtle : Color.clear))
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .padding(.horizontal, 6)
        .onHover { isHovered = $0 }
    }
}

struct SidebarVaultRow: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    let name: String
    let isMounted: Bool
    let isSelected: Bool
    let action: () -> Void

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: "lock.shield.fill")
                    .font(.system(size: 12))
                    .foregroundColor(isSelected ? .white : (isMounted ? CDColor.Status.mounted : .secondary))
                    .frame(width: 18)

                Text(name)
                    .font(.system(size: 12, weight: isSelected ? .semibold : .regular))
                    .foregroundColor(isSelected ? .white : .primary)
                    .lineLimit(1).help(name)

                Spacer()

                Circle()
                    .fill(isSelected ? Color.white.opacity(0.9) : (isMounted ? CDColor.Status.mounted : Color.secondary.opacity(0.4)))
                    .frame(width: 6, height: 6)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: CDRadius.sm)
                    .fill(isSelected ? Color.accentColor : (isHovered ? CDColor.Surface.subtle : Color.clear))
            )
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 6)
        .onHover { isHovered = $0 }
    }
}

struct ContentView_Previews: PreviewProvider {
    static var previews: some View {
        ContentView()
            .environmentObject(AppState())
            .environmentObject(AppRouter.shared)
    }
}

private struct RateLimitBannerView: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    let info: StorageRateLimitInfo
    let retryAt: Date
    let onRetryNow: () -> Void

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1.0)) { context in
            let remainingSeconds = max(0, Int(retryAt.timeIntervalSince(context.date).rounded(.up)))
            if remainingSeconds > 0 {
                HStack(alignment: .center, spacing: 10) {
                    Image(systemName: "hourglass.circle.fill")
                        .foregroundColor(.orange)
                        .font(.system(size: 16))
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(info.localizedTitle)
                                .font(.callout.weight(.semibold))
                                .foregroundColor(.primary)
                            if !info.affectedVaultNames.isEmpty {
                                Text(localizedNameList(info.affectedVaultNames))
                                    .font(.caption2.weight(.medium))
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(Color.orange.opacity(0.16))
                                    .clipShape(Capsule())
                            }
                            if info.waitingTaskCount > 0 {
                                Text(L("ui.1_tasks_waiting.01eb069c3d", localizedInteger(info.waitingTaskCount)))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                            }
                        }
                        Text(info.errorCode != nil
                             ? L("ui.manually_retry_in_finder_after_1_s_server_recovery_i.7a9cd3c05b", localizedInteger(remainingSeconds))
                             : L("ui.1_s_remaining_sync_retry_at_2_3.2f3136862f", localizedInteger(remainingSeconds), "\(localizedTime(retryAt))", "\(info.localizedHint)"))
                            .font(.caption)
                            .foregroundColor(.secondary)
                        if let detail = info.detail, !detail.isEmpty {
                            Text(L("ui.details_1.ae1f6049e3", "\(detail)"))
                                .font(.caption2)
                                .foregroundColor(.secondary.opacity(0.9))
                                .lineLimit(1)
                                .truncationMode(.tail)
                        }
                    }
                    Spacer()
                    Button(L("popover_rate_limit_retry_now"), action: onRetryNow)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(info.errorCode != nil && remainingSeconds > 0)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.10))
                .overlay(alignment: .bottom) {
                    Divider()
                }
            }
        }
    }
}
