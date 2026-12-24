//
//  SettingsView.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  偏好设置中心 - 现代 macOS 侧边栏分栏架构 (通用、存储缓存、忽略规则、日志监控、产品关于)
//

import SwiftUI
import AppKit
import FileProvider
import CloudDriveCore
import CloudDriveSupport
import CloudDriveCache
import CloudDriveStorage
import CloudDriveSystem
import CloudDriveSync

enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "general"
    case transfers = "transfers"
    case cache = "cache"
    case ignore = "ignore"
    case logs = "logs"
    case about = "about"
    
    var id: String { rawValue }
    
    var title: String {
        switch self {
        case .general: return L("tab_general")
        case .transfers: return L("ui.transfers.71b553436f")
        case .cache: return L("ui.storage.5f47159f09")
        case .ignore: return L("tab_ignore_rules")
        case .logs: return L("ui.diagnostic_logs.5a425381b9")
        case .about: return L("tab_about")
        }
    }
    
    var icon: String {
        switch self {
        case .general: return "gearshape"
        case .transfers: return "arrow.up.arrow.down"
        case .cache: return "internaldrive"
        case .ignore: return "eye.slash"
        case .logs: return "doc.text"
        case .about: return "info.circle"
        }
    }
    
    var subtitle: String {
        switch self {
        case .general: return L("ui.language_menu_bar_and_startup_behavior.71f49e224a")
        case .transfers: return L("ui.upload_download_and_retry_policy.3f79f2fd95")
        case .cache: return L("ui.available_disk_space_and_temporary_app_storage.aec3d04a18")
        case .ignore: return L("ui.choose_which_files_remain_local_only.641a048b82")
        case .logs: return L("ui.module_logs_and_troubleshooting.cccb18705e")
        case .about: return L("ui.version_and_application_information.b122c87ebb")
        }
    }

    var color: Color {
        switch self {
        case .general: return .blue
        case .transfers: return .blue
        case .cache: return .purple
        case .ignore: return .orange
        case .logs: return .green
        case .about: return .cyan
        }
    }
}

struct SettingsView: View {
    @Environment(\.dismiss) var dismiss
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var localization = LocalizationManager.shared
    @State private var selectedTab: SettingsTab = .general
    
    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 3) {
                ForEach(SettingsTab.allCases.filter { $0 != .logs || Logger.isVerboseEnabled }) { tab in
                    SettingsSidebarRow(tab: tab, isSelected: selectedTab == tab) { selectedTab = tab }
                }
                Spacer()
            }
            .padding(.horizontal, 7).padding(.vertical, 10)
            .frame(width: LocalizedLayoutMetrics.settingsSidebarWidth(SettingsTab.allCases.filter { $0 != .logs || Logger.isVerboseEnabled }.map(\.title)))
            .background(CDColor.Surface.sidebar)
            Divider()
            
            // 右侧内容详情
            VStack(spacing: 0) {
                Group {
                    switch selectedTab {
                    case .general:
                        GeneralSettingsView()
                    case .transfers:
                        TransferSettingsView()
                    case .cache:
                        CacheSettingsView()
                    case .ignore:
                        IgnoreSettingsView()
                    case .logs:
                        LogManagementView(showsHeader: false)
                    case .about:
                        AboutView()
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .background(CDColor.Surface.window)
        }
        .frame(minWidth: 690, idealWidth: 780, minHeight: 490, idealHeight: 560)
    }
}

struct SettingsSidebarRow: View {
    let tab: SettingsTab
    let isSelected: Bool
    let action: () -> Void
    
    @State private var isHovered = false
    
    var body: some View {
        Button(action: action) {
            HStack(spacing: 9) {
                Image(systemName: tab.icon)
                    .font(.system(size: 14, weight: .regular))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.secondary)
                    .frame(width: 20)
                Text(tab.title)
                    .font(.callout.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(isSelected ? Color.accentColor : Color.primary)
                    .fixedSize(horizontal: false, vertical: true)
                    .layoutPriority(1)
                    .help(tab.title)
                Spacer()
            }
            .padding(.horizontal, 9)
            .padding(.vertical, 5)
            .background(
                RoundedRectangle(cornerRadius: 6)
                    .fill(isSelected ? Color.accentColor.opacity(0.12) : (isHovered ? CDColor.Surface.subtle : Color.clear))
            )
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .onHover { isHovered = $0 }
    }
}

struct GeneralSettingsView: View {
    @EnvironmentObject private var appState: AppState
    @State private var showOrphanDomains = false
    @ObservedObject private var localization = LocalizationManager.shared
    @ObservedObject private var settings = AppSettings.shared

    private var languageChoice: some View {
        CDSettingsChoice(label: L("ui.display_language.517c8601ea"),
                         selection: Binding(get: { localization.selectedLanguage }, set: { localization.setLanguage($0) }),
                         options: AppLanguage.allCases, title: { $0.displayName })
            .id(localization.currentEffectiveLanguage)
    }

    var body: some View {
        CDSettingsScroll {
            // MARK: 界面语言
            CDSettingsSection {
                ViewThatFits(in: .horizontal) {
                    HStack {
                        Text(L("ui.display_language.517c8601ea"))
                            .font(.callout)
                            .fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 12)
                        languageChoice
                    }
                    VStack(alignment: .leading, spacing: 6) {
                        Text(L("ui.display_language.517c8601ea"))
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                        languageChoice
                    }
                }
                Divider().opacity(0.55)
                Toggle(L("settings_menubar_toggle"), isOn: $settings.showMenuBarIcon)
                    .onChange(of: settings.showMenuBarIcon) { newValue in
                        StatusBarManager.shared.toggleMenuBarVisibility(newValue)
                    }
            } header: { Text(L("ui.appearance.5ff55e6dfa")) }
            
            // MARK: 启动行为
            CDSettingsSection {
                Toggle(L("settings_show_main_on_launch"), isOn: $settings.showMainWindowOnLaunch)
                Divider().opacity(0.55)
                Toggle(L("settings_auto_mount_on_launch"), isOn: $settings.autoMountOnLaunch)
                Divider().opacity(0.55)
                Toggle(L("settings_confirm_before_unmount"), isOn: $settings.confirmBeforeUnmount)
                Divider().opacity(0.55)
                Toggle(L("settings_show_notifications"), isOn: $settings.showNotifications)
            } header: {
                Text(L("settings_startup_behavior"))
            }
            CDSettingsSection {
                HStack {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(L("ui.orphaned_domain_cleanup.00fff5c280"))
                        Text(L("ui.remove_only_orphaned_finder_registrations_never_file.4e21b08ffa"))
                            .font(.caption).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Spacer()
                    Button { showOrphanDomains = true } label: {
                        Label(L("ui.inspect.03a1f7556d"), systemImage: "list.bullet.rectangle")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.regular)
                }
            } header: {
                Text(L("ui.advanced_maintenance.2d79182d46"))
            }
        }

        .sheet(isPresented: $showOrphanDomains) {
            OrphanDomainsView().environmentObject(appState)
        }
    }
}

struct TransferSettingsView: View {
    @ObservedObject private var settings = AppSettings.shared
    @ObservedObject private var localization = LocalizationManager.shared

    var body: some View {
        CDSettingsScroll {
            CDSettingsSection {
                HStack {
                    Label(L("ui.upload_concurrency_limit.72be2a016d"), systemImage: "arrow.up.circle")
                    Spacer()
                    CDSettingsChoice(label: L("ui.concurrent_uploads.7bd02bdc67"),
                                     selection: $settings.webDAVUploadConcurrency,
                                     options: Array(1...8), title: { localizedInteger($0) })
                }
                Divider().opacity(0.55)
                HStack {
                    Label(L("ui.download_concurrency_limit.cb2b975e07"), systemImage: "arrow.down.circle")
                    Spacer()
                    CDSettingsChoice(label: L("ui.concurrent_downloads.a14fef633b"),
                                     selection: $settings.webDAVDownloadConcurrency,
                                     options: Array(1...8), title: { localizedInteger($0) })
                }
            } header: {
                Text(L("ui.transfer_concurrency.1fc1d89251"))
            } footer: {
                Text(L("ui.the_same_per_process_limits_apply_to_storage_drivers.e84520a0c7"))
            }
            CDSettingsSection {
                HStack {
                    Label(L("ui.automatic_retry_backoff.4285b7b1bf"), systemImage: "arrow.clockwise.circle")
                    Spacer()
                    Label(L("ui.enabled.b62610f2dc"), systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.medium)).foregroundStyle(CDColor.Status.mounted)
                }
                Divider().opacity(0.55)
                Text(L("ui.transient_network_and_service_errors_use_increasing_.d52d075891"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text(L("ui.failure_handling.fecf780797"))
            }
        }
    }
}

struct CacheSettingsView: View {
    @EnvironmentObject var appState: AppState
    @ObservedObject private var localization = LocalizationManager.shared
    @ObservedObject private var settings = AppSettings.shared
    @State private var selectedVaultId: String = "all"
    
    @State private var diskSpaceInfo: DiskSpaceInfo? = nil
    /// REQ001-A.2.7：云端容量（free 可用 / total 总量）；nil=未知，行显示「计算中」占位（T-10 退化语义）
    @State private var cloudQuota: (free: Int64, total: Int64)? = nil
    @State private var dynamicCacheSize: String? = nil
    @State private var pinnedCacheSize: String? = nil
    @State private var pinnedCount: Int = 0
    
    @State private var isClearing = false
    @State private var showClearedAlert = false
    
    var body: some View {
        CDSettingsScroll {
            // MARK: - 存储与使用概览 (Storage & Usage Breakdown)
            CDSettingsSection {
                // Mac disk capacity is system-wide. Do not attribute usage to CloudDrive.
                VStack(alignment: .leading, spacing: 9) {
                    HStack {
                        Label(L("cache_mac_disk_space"), systemImage: "internaldrive")
                            .font(.body.weight(.medium))
                        Spacer()
                        if let disk = diskSpaceInfo {
                            Text(disk.formattedAvailable + L("ui.available.bc220bc1b2"))
                                .font(.body.weight(.semibold)).monospacedDigit()
                                .foregroundStyle(disk.freePercentage < 5 ? Color.orange : Color.primary)
                        } else { Text(L("settings_calculating")).foregroundStyle(.secondary) }
                    }
                    if let disk = diskSpaceInfo, disk.totalBytes > 0 {
                        ProgressView(value: min(1, max(0, 1 - disk.freePercentage / 100)))
                            .tint(disk.freePercentage < 5 ? .orange : .accentColor)
                            .accessibilityLabel(L("ui.mac_disk_usage.c881f7e4d7"))
                            .accessibilityValue(localizedPercent((100 - disk.freePercentage) / 100))
                        HStack {
                            Text(L("ui.total.522263539a") + disk.formattedTotal)
                            Spacer()
                            Text(localizedPercent(disk.freePercentage / 100) + L("ui.free.57910dc544"))
                        }.font(.caption).foregroundStyle(.secondary)
                        if disk.freePercentage < 5 {
                            Text(L("ui.less_than_5_of_mac_disk_capacity_is_free_check_syste.08c509ff62"))
                                .font(.caption).foregroundStyle(.orange)
                        }
                    }
                }.padding(.vertical, 4)
            } header: {
                Text(L("ui.mac_disk.ab31772b96"))
            } footer: {
                Text(L("ui.actual_free_space_on_this_mac_independent_of_the_vau.79628c19ec"))
            }

            CDSettingsSection {
                if !appState.vaults.isEmpty {
                    HStack {
                        Text(L("ui.choose_library.218fedbe35"))
                        Spacer()
                        CDSettingsChoice(label: L("ui.choose_library.218fedbe35"), selection: $selectedVaultId,
                                         options: ["all"] + appState.vaults.map(\.id),
                                         title: { id in id == "all" ? L("ui.all_libraries.a2e102f61b") :
                                             (appState.vaults.first(where: { $0.id == id })?.name ?? id) })
                        .onChange(of: selectedVaultId) { _ in
                            updateAll()
                        }
                    }
                }
                
                // 云端可用空间 (仅 BaiduPan 后端显示；REQ001-A.2.7 信息供给，AD-42 R-3α 不进驱逐判定式)
                if isBaiduPanVaultSelected {
                    HStack {
                        HStack(spacing: 6) {
                            Image(systemName: "cloud")
                                .foregroundStyle(.secondary)
                            Text(L("cache_cloud_quota"))
                        }
                        Spacer()
                        if let quota = cloudQuota {
                            Text(cloudQuotaSummary(quota))
                                .font(.system(.body, design: .monospaced))
                                .foregroundColor(.primary)
                        } else {
                            // T-10：拉取失败/未知时正常渲染并占位，无强制解包
                            Text(L("settings_calculating"))
                                .foregroundColor(.secondary)
                        }
                    }
                }

                // 动态临时缓存 (按需在线读取产生，受配额/智能模式淘汰管理)
                HStack {
                    HStack(spacing: 6) {
                        Image(systemName: "externaldrive")
                            .foregroundStyle(.secondary)
                        Text(L("ui.temporary_app_files.bfcdbe4ff0"))
                    }
                    Spacer()
                    Text(dynamicCacheSize ?? L("settings_calculating"))
                        .font(.system(.body, design: .monospaced))
                        .foregroundColor(.secondary)
                }
                
                // 始终保留在此 Mac (用户明确下载/保留，完全独立占用，绝不淘汰)
                HStack {
                    HStack(spacing: 6) {
                        Image(systemName: "pin")
                            .foregroundStyle(.secondary)
                        Text(L("ui.legacy_retained_copies.6d1cfba1c9"))
                    }
                    Spacer()
                    HStack(spacing: 4) {
                        Text(pinnedCacheSize ?? L("settings_calculating"))
                            .font(.system(.body, design: .monospaced))
                        Text("(\(L("cache_pinned_items_unit", pinnedCount)))")
                            .foregroundColor(.secondary)
                    }
                }
            } header: {
                Text(L("ui.clouddrive_temporary_storage.bbd56d962d"))
            } footer: {
                Text(L("ui.does_not_include_finder_downloads.826223860d"))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }
            
            // MARK: - System-owned local contents
            CDSettingsSection {
                HStack {
                    Text(L("ui.file_retention_and_storage.cdf8dbdcd1"))
                    Spacer()
                    Text(L("ui.managed_by_macos.e3983e69fa"))
                        .font(.caption.weight(.medium))
                        .foregroundColor(CDColor.Status.mounted)
                }
                Text(L("ui.finder_manages_downloads_retained_files_and_safe_evi.7fc633696c"))
                    .font(.caption).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } header: {
                Text(L("ui.system_first_storage.e0a9c99c6a"))
            }

            if pinnedCount > 0 {
                CDSettingsSection {
                    ViewThatFits(in: .horizontal) {
                        HStack {
                            Text(L("cache_pinned_unpin_all_title")).fixedSize(horizontal: true, vertical: false)
                            Spacer(minLength: 8)
                            Button(L("cache_pinned_unpin_all_btn")) { unpinAll() }
                                .buttonStyle(.bordered).controlSize(.regular)
                        }
                        VStack(alignment: .leading, spacing: 8) {
                            Text(L("cache_pinned_unpin_all_title")).fixedSize(horizontal: false, vertical: true)
                            CDAdaptiveActions {
                                Button(L("cache_pinned_unpin_all_btn")) { unpinAll() }
                                    .buttonStyle(.bordered).controlSize(.regular)
                            }
                            .frame(maxWidth: .infinity, alignment: .trailing)
                        }
                    }
                } header: {
                    Text(L("ui.legacy_copy_maintenance.dc1e228ae1"))
                } footer: {
                    Text(L("cache_pinned_unpin_all_desc"))
                }
            }
        }

        .onAppear {
            updateAll()
        }
        .alert(L("settings_alert_cache_cleared"), isPresented: $showClearedAlert) {
            Button(L("ok"), role: .cancel) { }
        }
    }
    
    private func updateAll() {
        updateDiskSpace()
        updateCacheSize()
        updatePinnedCount()
        updateCloudQuota()
    }

    private func updateDiskSpace() {
        let space = DiskSpaceHelper.currentDiskSpace()
        DispatchQueue.main.async {
            self.diskSpaceInfo = space
        }
    }

    /// 云端容量行可见性（REQ001-A.2.7）：仅当选中单一 BaiduPan 后端 vault（复用 vault.storageType 判定范式）
    private var isBaiduPanVaultSelected: Bool {
        guard selectedVaultId != "all",
              let vault = appState.vaults.first(where: { $0.id == selectedVaultId }) else { return false }
        return vault.isStorageEnabled && vault.storageType == .baidupan
    }

    /// REQ001-A.2.7：云端容量行数据源。缓存优先（B-6 限流：TTL 15min 内零网络渲染）；
    /// 缓存未知/过期才一次性拉取（AD-42 R-5α 一次性刷新，非订阅非轮询；B-2 失败静默占位）
    private func updateCloudQuota() {
        guard selectedVaultId != "all",
              let vault = appState.vaults.first(where: { $0.id == selectedVaultId }),
              vault.isStorageEnabled,
              let config = vault.storageConfig,
              case .baidupan(let panConfig) = config else {
            DispatchQueue.main.async { self.cloudQuota = nil }
            return
        }
        let client = BaiduPanStorageClient(config: panConfig, vaultID: selectedVaultId)
        if let cached = client.cachedQuotaInfo() {
            // 缓存路径无 free 列（无 schema 迁移），以 total-used 口径组装
            let free = max(cached.total - cached.used, 0)
            DispatchQueue.main.async { self.cloudQuota = (free: free, total: cached.total) }
            return
        }
        DispatchQueue.main.async { self.cloudQuota = nil }
        // DEF-135：捕获选中项快照，防快切 vault 后在途 Task 覆盖 B 选中态显示 A 数据
        // （选 A 缓存 miss→Task A 起飞→快切 B 缓存命中写 B 值→Task A 后至 last-write-wins 错乱）
        let snapshotVaultId = selectedVaultId
        Task {
            guard let fresh = try? await client.quotaInfo(),
                  let total = fresh.total, total > 0 else { return }
            // B-5：free 以服务端字段为准，缺省时才退化 total-used 本地口径
            let free = fresh.free ?? max(total - (fresh.used ?? 0), 0)
            // DEF-135：MainActor.run 回写前 guard 复核选中项仍为快照值，
            // 已切走则丢弃本次结果（selection-token 失效），杜绝 stale-write 覆盖
            await MainActor.run {
                guard self.selectedVaultId == snapshotVaultId else { return }
                self.cloudQuota = (free: free, total: total)
            }
        }
    }

    /// 云端容量摘要：free 可用 / total 总量（ByteCountFormatter 仓库范式）
    private func cloudQuotaSummary(_ quota: (free: Int64, total: Int64)) -> String {
        let formattedFree = ByteCountFormatter.string(fromByteCount: quota.free, countStyle: .file)
        let formattedTotal = ByteCountFormatter.string(fromByteCount: quota.total, countStyle: .file)
        return "\(formattedFree) / \(formattedTotal)"
    }
    
    private func triggerEvictionAndRefresh() {
        let vaultIds = appState.vaults.map { $0.id }
        let selected = selectedVaultId
        DispatchQueue.global(qos: .userInitiated).async {
            if selected == "all" {
                try? VirtualFileSystem.shared.cacheManager.cleanupIfNeeded()
                for vid in vaultIds {
                    try? CacheManager.forVault(vid).cleanupIfNeeded()
                }
            } else {
                try? CacheManager.forVault(selected).cleanupIfNeeded()
            }
            DispatchQueue.main.async {
                updateAll()
            }
        }
    }
    
    private func updatePinnedCount() {
        let vaultIds = appState.vaults.map { $0.id }
        let selected = selectedVaultId
        DispatchQueue.global(qos: .userInitiated).async {
            let count: Int
            if selected == "all" {
                count = CacheManager.allPinnedFileIdsAcrossAllVaults(knownVaultIds: vaultIds).count
            } else {
                count = CacheManager.forVault(selected).getAllPinnedFileIds().count
            }
            DispatchQueue.main.async {
                guard self.selectedVaultId == selected else { return }
                self.pinnedCount = count
            }
        }
    }
    
    private func unpinAll() {
        let vaultIds = appState.vaults.map { $0.id }
        let selected = selectedVaultId
        DispatchQueue.global(qos: .userInitiated).async {
            if selected == "all" {
                CacheManager.unpinAllAcrossAllVaults(knownVaultIds: vaultIds)
            } else {
                let mgr = CacheManager.forVault(selected)
                for fileId in mgr.getAllPinnedFileIds() {
                    mgr.unpinFile(fileId: fileId)
                }
            }
            DispatchQueue.main.async {
                updateAll()
            }
        }
    }
    
    private func updateCacheSize() {
        let vaultIds = appState.vaults.map { $0.id }
        let selected = selectedVaultId
        DispatchQueue.global(qos: .userInitiated).async {
            let dynamicSize: Int64
            let pinnedSize: Int64
            if selected == "all" {
                dynamicSize = CacheManager.totalDynamicCacheSizeAcrossAllVaults(knownVaultIds: vaultIds)
                pinnedSize = CacheManager.totalPinnedCacheSizeAcrossAllVaults(knownVaultIds: vaultIds)
            } else {
                let mgr = CacheManager.forVault(selected)
                dynamicSize = mgr.currentDynamicCacheSize()
                pinnedSize = mgr.currentPinnedCacheSize()
            }
            let formattedDynamic = dynamicSize == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: dynamicSize, countStyle: .file)
            let formattedPinned = pinnedSize == 0 ? "0 KB" : ByteCountFormatter.string(fromByteCount: pinnedSize, countStyle: .file)
            DispatchQueue.main.async {
                guard self.selectedVaultId == selected else { return }
                self.dynamicCacheSize = formattedDynamic
                self.pinnedCacheSize = formattedPinned
            }
        }
    }
    
    private func clearCache() {
        isClearing = true
        let allVaults = appState.vaults
        let vaultIds = allVaults.map { $0.id }
        let selected = selectedVaultId
        let targetVaults = selected == "all"
            ? allVaults.filter(\.isMounted)
            : allVaults.filter { $0.id == selected && $0.isMounted }

        Task {
            await Task.detached(priority: .userInitiated) {
                if selected == "all" {
                    try? CacheManager.clearAllCacheAcrossAllVaults(knownVaultIds: vaultIds)
                } else {
                    try? CacheManager.forVault(selected).clearAllCache()
                }
            }.value

            // 按 Apple File Provider 规范：通过 NSFileProviderManager.evictItem 驱逐访达中未固定的干净物化副本，
            // 并通知 enumerator 刷新角标与云端占位符状态，避免应用与访达状态不一致。
            for vault in targetVaults {
                await Self.evictCleanItemsAndSignalFinder(for: vault)
            }

            await MainActor.run {
                updateAll()
                isClearing = false
                showClearedAlert = true
            }
        }
    }

    private static func evictCleanItemsAndSignalFinder(for vault: VaultInfo) async {
        let domain = FileProviderDomainService.shared.makeDomain(for: vault)
        if let manager = NSFileProviderManager(for: domain) {
            let cacheMgr = CacheManager.forVault(vault.id)
            let pinnedIds = Set(cacheMgr.getAllPinnedFileIds())
            let metas = (try? SyncManager.forVault(vault.id).getAllMetadataPersistent()) ?? []
            for meta in metas where !meta.isDirectory && !pinnedIds.contains(meta.fileId) {
                guard meta.syncStatus == .synced || meta.syncStatus == .cloudOnly else { continue }
                try? await manager.evictItem(identifier: NSFileProviderItemIdentifier(meta.fileId))
            }
        }
        await EnumeratorSignaler.shared.signal(for: domain, containerItemIdentifiers: [.rootContainer, .workingSet])
    }
    

}

struct AboutView: View {
    @ObservedObject private var localization = LocalizationManager.shared
    
    var body: some View {
        VStack(spacing: 16) {
            Spacer()
            
            if let logoImage = NSImage(named: "Logo") {
                Image(nsImage: logoImage)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .frame(width: 88, height: 88)
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                    .shadow(color: Color.black.opacity(0.15), radius: 6, x: 0, y: 3)
            } else {
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: [Color.blue.opacity(0.2), Color.blue.opacity(0.05)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 80, height: 80)
                    
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 40))
                        .foregroundStyle(
                            LinearGradient(
                                colors: [.blue, .cyan],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                }
            }
            
            VStack(spacing: 4) {
                Text(L("app_name"))
                    .font(.title2)
                    .fontWeight(.bold)
                
                Text(appVersionString)
                    .font(.caption)
                    .foregroundColor(.secondary)
                
                Text(L("about_app_desc"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            
            Divider()
                .padding(.horizontal, 40)
                .padding(.vertical, 4)
            
            HStack(spacing: 24) {
                FeatureBadge(icon: "lock.fill", text: L("about_feature_crypto"))
                FeatureBadge(icon: "externaldrive.fill", text: L("ui.standard_storage_protocols.dd756405f7"))
                FeatureBadge(icon: "apple.logo", text: L("about_feature_fileprovider"))
                FeatureBadge(icon: "folder", text: L("ui.finder_on_demand_downloads.72565e66fc"))
            }
            
            HStack(spacing: 20) {
                Link(destination: URL(string: "https://clouddrive.aabg.net")!) {
                    Label(L("ui.website.ad80f52d3a"), systemImage: "globe")
                }
                Link(destination: URL(string: "https://github.com/dokisekai/CloudDrive")!) {
                    Label(L("ui.source_project.c750162eaa"), systemImage: "chevron.left.forwardslash.chevron.right")
                }
            }
            .font(.callout)
            .padding(.top, 8)
            .accessibilityElement(children: .contain)

            Spacer()
            
            Text("Copyright © 2026 李彦军. All rights reserved.")
                .font(.caption2)
                .foregroundColor(.secondary.opacity(0.7))
                .padding(.bottom, 12)
        }
        .padding()
    }
    
    private var appVersionString: String {
        let version = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        var dateStr = ""
        if let execPath = Bundle.main.executablePath,
           let attrs = try? FileManager.default.attributesOfItem(atPath: execPath),
           let date = attrs[.modificationDate] as? Date {
            dateStr = " (" + L("ui.build_label", localizedDateTime(date)) + ")"
        }
        return "v\(version) \(dateStr.isEmpty ? L("ui.build_label", build) : dateStr)"
    }
}

struct FeatureBadge: View {
    let icon: String
    let text: String
    
    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .foregroundColor(.secondary)
            Text(text)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
        }
    }
}

// Keep the system switch and its native accessibility, but align it to the
// trailing edge of the same settings row regardless of label length.
private struct CDSettingsToggleStyle: ToggleStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 12) {
            configuration.label
                .fixedSize(horizontal: false, vertical: true)
                .layoutPriority(1)
                .accessibilityHidden(true)
            Spacer(minLength: 12)
            Toggle(isOn: configuration.$isOn) { configuration.label }
                .toggleStyle(.switch)
                .labelsHidden()
                .fixedSize()
        }
    }
}

/// Native menu with a compact, consistent trailing control. A checkmarked
/// option makes the selection explicit without a second label or fixed popup width.
struct CDSettingsChoice<Option: Hashable>: View {
    let label: String
    @Binding var selection: Option
    let options: [Option]
    let title: (Option) -> String

    var body: some View {
        Menu {
            ForEach(options, id: \.self) { option in
                Button { selection = option } label: {
                    if option == selection {
                        Label(title(option), systemImage: "checkmark")
                    } else {
                        Text(title(option))
                    }
                }
            }
        } label: {
            HStack(spacing: 9) {
                Text(title(selection))
                    .font(.callout.weight(.medium))
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: 200, alignment: .trailing)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 10).padding(.vertical, 5)
            .background(CDColor.Surface.elevated, in: RoundedRectangle(cornerRadius: CDRadius.sm))
            .overlay(RoundedRectangle(cornerRadius: CDRadius.sm).strokeBorder(CDColor.Border.subtle))
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize(horizontal: true, vertical: false)
        .accessibilityLabel(label)
        .accessibilityValue(title(selection))
        .help(title(selection))
    }
}

struct CDSettingsScroll<Content: View>: View {
    @ViewBuilder let content: () -> Content
    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 9) {
                content()
            }
            .frame(maxWidth: 710, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .center)
            .padding(.horizontal, 18).padding(.vertical, 12)
        }
        .font(.callout)
        .controlSize(.regular)
        .toggleStyle(CDSettingsToggleStyle())
    }
}

struct CDSettingsSection<Content: View, Header: View, Footer: View>: View {
    @ViewBuilder let content: () -> Content
    @ViewBuilder let header: () -> Header
    @ViewBuilder let footer: () -> Footer

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            header().font(.caption.weight(.semibold)).foregroundStyle(.secondary).padding(.leading, 2)
            VStack(alignment: .leading, spacing: 8) {
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 12).padding(.vertical, 9)
            .background(CDColor.Surface.card, in: RoundedRectangle(cornerRadius: CDRadius.md))
            .overlay(RoundedRectangle(cornerRadius: CDRadius.md).strokeBorder(CDColor.Border.subtle))
            footer().font(.caption).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true).padding(.leading, 2)
        }
    }
}

extension CDSettingsSection where Footer == EmptyView {
    init(@ViewBuilder content: @escaping () -> Content, @ViewBuilder header: @escaping () -> Header) {
        self.init(content: content, header: header, footer: { EmptyView() })
    }
}
extension CDSettingsSection where Header == Text, Footer == EmptyView {
    init(_ title: String, @ViewBuilder content: @escaping () -> Content) {
        self.init(content: content, header: { Text(title) }, footer: { EmptyView() })
    }
}

extension CDSettingsSection where Header == Text {
    init(_ title: String, @ViewBuilder content: @escaping () -> Content,
         @ViewBuilder footer: @escaping () -> Footer) {
        self.init(content: content, header: { Text(title) }, footer: footer)
    }
}
