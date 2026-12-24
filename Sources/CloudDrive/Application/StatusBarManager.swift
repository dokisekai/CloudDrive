//
//  StatusBarManager.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  系统状态栏图标与托盘控制台管理 (实时挂载状态、快速挂载/卸载、Finder 直达)
//

import SwiftUI
import AppKit
import Combine
import FileProvider
import CloudDriveCore
import CloudDriveSystem
import CloudDriveSync

@MainActor
class StatusBarManager: ObservableObject {
    static let shared = StatusBarManager()
    
    private var statusItem: NSStatusItem?
    private var popover: NSPopover?
    weak var appState: AppState?
    private var showMenuBarIcon: Bool {
        get { AppSettings.shared.showMenuBarIcon }
        set { AppSettings.shared.showMenuBarIcon = newValue }
    }
    
    private init() {
        setupStatusBar()
    }
    
    func configure(with appState: AppState) {
        self.appState = appState
        updatePopoverContent()
        updateStatusIcon()
    }
    
    func setupStatusBar() {
        guard showMenuBarIcon else {
            removeStatusBar()
            return
        }
        
        if statusItem == nil {
            statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
            if let button = statusItem?.button {
                updateStatusIcon()
                button.imagePosition = .imageOnly
                button.target = self
                button.action = #selector(togglePopover)
            }
        }
        
        if popover == nil {
            popover = NSPopover()
            popover?.behavior = .transient
            popover?.contentSize = NSSize(width: 340, height: 420)
        }
        
        updatePopoverContent()
    }
    
    func removeStatusBar() {
        if let item = statusItem {
            NSStatusBar.system.removeStatusItem(item)
            statusItem = nil
        }
        popover = nil
    }
    
    func toggleMenuBarVisibility(_ show: Bool) {
        showMenuBarIcon = show
        if show {
            setupStatusBar()
        } else {
            removeStatusBar()
        }
    }
    
    /// Native vector symbols stay sharp at menu-bar scale and follow system appearance.
    /// Keep a compatible fallback for older supported macOS versions.
    private func statusImage(_ symbol: String, fallback: String, description: String) -> NSImage? {
        guard let base = NSImage(systemSymbolName: symbol, accessibilityDescription: description)
            ?? NSImage(systemSymbolName: fallback, accessibilityDescription: description) else { return nil }
        let image = base.withSymbolConfiguration(.init(pointSize: 16, weight: .regular, scale: .medium)) ?? base
        image.isTemplate = true
        image.accessibilityDescription = description
        return image
    }

    /// REQ001-A.1.4（AD-35 R-3）：掉线图标优先级高于传输/挂载两路。
    /// isBaiduOffline=true → exclamationmark.icloud（警示态），菜单栏为系统通知的冗余通道（B-5）。
    /// REQ001-F.2.1（AD-75 R-4）：限流退避图标优先级 掉线>限流>传输——hourglass.arrow.circle（沙漏+循环，语义=等待重试）。
    func updateStatusIcon() {
        guard let button = statusItem?.button else { return }

        // 掉线态最高优先级（AD-35 R-3）
        if let appState = appState, appState.isBaiduOffline {
            button.image = statusImage("exclamationmark.icloud", fallback: "exclamationmark.triangle", description: L("popover_baidu_offline_banner"))
            return
        }

        // 限流退避态第二优先级（AD-75 R-4，掉线>限流>传输）
        if let appState = appState, let retryAt = appState.rateLimitRetryAt, retryAt > Date() {
            button.image = statusImage("clock.arrow.circlepath", fallback: "hourglass", description: L("ui.rate_limited.4d214914e2"))
            return
        }

        let activeCount = LiveTransferStore.shared.getActiveTransfers().count
        if activeCount > 0 {
            button.image = statusImage("arrow.triangle.2.circlepath.icloud", fallback: "arrow.triangle.2.circlepath", description: L("status_syncing"))
            return
        }
        
        if let appState = appState {
            let mountedCount = appState.vaults.filter(\.isMounted).count
            if mountedCount > 0 {
                button.image = statusImage("lock.icloud", fallback: "icloud.fill", description: "CloudDrive")
            } else {
                button.image = statusImage("icloud", fallback: "cloud", description: "CloudDrive")
            }
        } else {
            button.image = statusImage("icloud", fallback: "cloud", description: "CloudDrive")
        }
    }
    
    /// REQ001-A.1.4：改为 internal（跨文件调用，SE-0169 private 限制）。
    func updatePopoverContent() {
        guard let popover = popover else { return }
        let contentView = StatusBarPopoverView(statusBarManager: self)
            .environmentObject(LocalizationManager.shared)
        let hostingController = NSHostingController(rootView: LocalizedHost(content: contentView))
        popover.contentViewController = hostingController
    }
    
    @objc private func togglePopover() {
        guard let button = statusItem?.button, let popover = popover else { return }
        if popover.isShown {
            popover.performClose(nil)
        } else {
            updatePopoverContent()
            updateStatusIcon()
            // REQ001-F.3.1（R-4A pull 最小案）：popover 打开时刷新冲突聚合（复刻 :132-134 打开即更新模式）。
            if let appState = appState {
                Task { @MainActor in
                    ConflictCenterStore.shared.refreshConflictState(vaults: appState.vaults)
                }
            }
            popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        }
    }
    
    func closePopover() {
        popover?.performClose(nil)
    }
}

// MARK: - 状态栏弹出控制面板视图

struct StatusBarPopoverView: View {
    @ObservedObject var statusBarManager: StatusBarManager
    @ObservedObject private var localization = LocalizationManager.shared
    /// REQ001-F.3.1：观察冲突中心聚合状态，横幅计数随 refreshConflictState 翻转刷新。
    @ObservedObject private var conflictStore = ConflictCenterStore.shared
    @State private var activeTransfers: [ActiveTransferInfo] = LiveTransferStore.shared.getActiveTransfers()
    /// REQ001-F.2.1（AD-75 R-3）：popover 打开时秒级倒计时刷新计时器（关闭即停，零后台轮询）。
    /// rateLimitTick 变化触发 SwiftUI 重算倒计时文本（retryAt.timeIntervalSinceNow 每秒不同）。
    @State private var rateLimitTick = 0
    
    private var appState: AppState? {
        statusBarManager.appState
    }
    
    var body: some View {
        VStack(spacing: 0) {
            // 1. 顶部 Header
            HStack(spacing: 10) {
                Image("Logo")
                    .resizable().scaledToFit().frame(width: 36, height: 36)
                    .accessibilityHidden(true)
                
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("app_name"))
                        .font(.headline)
                        .fontWeight(.semibold)
                    
                    if let appState = appState {
                        let total = appState.vaults.count
                        let mounted = appState.vaults.filter(\.isMounted).count
                        Text(L("popover_vaults_count", mounted, total))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                
                Spacer()
                
                Button {
                    openMainWindow()
                } label: {
                    Label(L("log_btn_open"), systemImage: "arrow.up.forward.app")
                        .font(.callout.weight(.medium))
                }
                .buttonStyle(.plain)
                .help(L("menu_open_main_window"))
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .background(Color(NSColor.controlBackgroundColor))
            
            Divider()
            
            // REQ001-A.1.4（AD-35 R-3）：掉线横幅区——Header 之后、传输列表之前
            //（系统通知单通道不可靠 B-5，菜单栏横幅为冗余通道；优先级高于传输/挂载展示）
            if let appState = appState, appState.isBaiduOffline {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .font(.system(size: 13))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("popover_baidu_offline_banner"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.orange)
                        Text(L("notify_baidu_offline"))
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                            .lineLimit(2)
                    }
                    Spacer()
                    Button(L("popover_baidu_reauth_button")) {
                        statusBarManager.closePopover()
                        AppRouter.shared.activeSheet = .addDrive
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))

                Divider()
            }

            // REQ001-F.2.1（AD-75 R-3/R-4/R-5）：限流退避横幅区——掉线横幅后、传输列表前。
            // 仅 !isBaiduOffline 且 rateLimitRetryAt>now 时显示（掉线优先级高，AD-75 R-5 errno=-6 禁用语义
            // 由横幅显隐兜底——掉线时 token 失效，WAL 鉴权失败行 phase='blocked' 不计入 nextRetryDateWAL，
            // 且 isBaiduOffline=true 时横幅不显示→按钮不存在=禁用）。
            // 倒计时由 rateLimitTick（Timer 1s）驱动重算（R-3，popover 关闭即停）。
            if let appState = appState, !appState.isBaiduOffline,
               let retryAt = appState.rateLimitRetryAt, retryAt > Date() {
                let remainingSeconds = max(0, Int(retryAt.timeIntervalSinceNow))
                HStack(spacing: 8) {
                    Image(systemName: "hourglass.arrow.circle")
                        .foregroundColor(.yellow)
                        .font(.system(size: 13))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("popover_rate_limit_banner"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.yellow)
                        Text(appState.rateLimitInfo?.errorCode != nil
                             ? L("ui.retry_manually_in_finder_after_1_s.af83f368a5", "\(remainingSeconds)")
                             : L("popover_rate_limit_retry_in", remainingSeconds))
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button(L("popover_rate_limit_retry_now")) {
                        // REQ001-F.2.1 R-5：立即重试——清退避并唤醒调度（SyncManager.retryNow 双路径）。
                        // DEF-163：聚合 MIN 来源可能非首个 baidupan vault——仅清首个会导致 MIN 来源 vault
                        // 退避未清、横幅倒计时不变（用户感知「点了没反应」）；遍历全部 baidupan vault 调
                        // retryNow() 保证贡献 MIN 的 vault 退避一并清零（对称 refreshRateLimitState 聚合范式）。
                        for vault in appState.vaults where vault.storageType == .baidupan && vault.isStorageEnabled {
                            SyncManager.forVault(vault.id).retryNow()
                        }
                        // 立即刷新状态（退避清零后 rateLimitRetryAt 应翻转为 nil）
                        appState.refreshRateLimitState()
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(appState.rateLimitInfo?.errorCode != nil && retryAt > Date())
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.yellow.opacity(0.08))

                Divider()
            }

            if let appState, let incident = appState.finderDownloadIncident {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("ui.last_finder_download_failed.061d15851a"))
                        .font(.system(size: 11, weight: .semibold))
                    Text(incident.localizedUserHint(cooldownActive: appState.rateLimitInfo?.errorCode != nil && appState.rateLimitInfo?.isActive == true))
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))
                Divider()
            }

            // REQ001-F.3.1（G-C.2 / R-4A）：冲突待决议横幅区——限流横幅后、传输列表前。
            // 仅 conflictCount > 0 时显示；点击打开冲突中心（conflict_center_title 键引用+点击打开 conflictCenter 锚双连，T-10）。
            if let appState = appState, conflictStore.conflictCount > 0 {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundColor(.orange)
                        .font(.system(size: 13))
                    VStack(alignment: .leading, spacing: 2) {
                        Text(L("conflict_banner_title"))
                            .font(.system(size: 11, weight: .semibold))
                            .foregroundColor(.orange)
                        Text(L("conflict_banner_subtitle", conflictStore.conflictCount))
                            .font(.system(size: 9))
                            .foregroundColor(.secondary)
                    }
                    Spacer()
                    Button(L("conflict_banner_open")) {
                        statusBarManager.closePopover()
                        AppRouter.shared.activeSheet = .conflictCenter
                    }
                    .font(.system(size: 10, weight: .semibold))
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color.orange.opacity(0.08))

                Divider()
            }

            let isRateLimited = appState.map {
                !$0.isBaiduOffline && ($0.rateLimitRetryAt.map { $0 > Date() } ?? false)
            } ?? false
            let hasBlockingBanner = (appState?.isBaiduOffline ?? false) || isRateLimited || conflictStore.conflictCount > 0

            // 2. 状态管理面板 (参考 iCloud: 传输中展示实时进度列表，空闲且无掉线/限流/冲突横幅时展示“已全部同步/最新状态”)
            if !activeTransfers.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    HStack {
                        Label(L("popover_syncing_title", activeTransfers.count), systemImage: "arrow.triangle.2.circlepath")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundColor(.secondary)
                        Spacer()
                        Text("\(activeTransfers.count)")
                            .font(.caption2)
                            .fontWeight(.semibold)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.blue.opacity(0.15))
                            .foregroundColor(.blue)
                            .clipShape(Capsule())
                    }
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    
                    ScrollView {
                        VStack(spacing: 6) {
                            ForEach(activeTransfers) { item in
                                StatusBarTransferRow(transfer: item)
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.bottom, 6)
                    }
                    .frame(maxHeight: 140)
                    
                    Divider()
                }
            } else if let appState = appState, !hasBlockingBanner, appState.vaults.contains(where: \.isMounted) {
                // iCloud 风格：所有文件已同步完成的轻量状态提示
                HStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundColor(.green)
                        .font(.system(size: 13))
                    Text(L("ui.no_live_file_transfers.b1ed7f11e3"))
                        .font(.system(size: 11))
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(Color(NSColor.controlBackgroundColor).opacity(0.4))
                
                Divider()
            }
            
            // 3. 保险库快速操作列表
            if let appState = appState, !appState.vaults.isEmpty {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(appState.vaults) { vault in
                            StatusBarVaultRow(vault: vault, appState: appState)
                        }
                    }
                    .padding(10)
                }
                .frame(maxHeight: 220)
            } else {
                VStack(spacing: 8) {
                    Image(systemName: "externaldrive.badge.plus")
                        .font(.system(size: 28))
                        .foregroundColor(.secondary.opacity(0.6))
                    Text(L("popover_no_vaults"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 100)
            }
            
            Divider()
            
            HStack(spacing: 12) {
                Button { openCloudStorageInFinder() } label: {
                    Label(L("popover_open_finder"), systemImage: "folder")
                }
                Spacer()
                Button { NSApplication.shared.terminate(nil) } label: {
                    Label(L("popover_quit"), systemImage: "power")
                }
            }
            .buttonStyle(.borderless)
            .font(.callout)
            .padding(.horizontal, 14)
            .padding(.vertical, 11)
        }
        .frame(width: 350)
        .onReceive(NotificationCenter.default.publisher(for: FileProgressPublisher.transferDidUpdateNotification)) { _ in
            activeTransfers = LiveTransferStore.shared.getActiveTransfers()
        }
        .onReceive(NotificationCenter.default.publisher(for: FileProgressPublisher.transferDidCompleteNotification)) { _ in
            activeTransfers = LiveTransferStore.shared.getActiveTransfers()
        }
        .onAppear {
            activeTransfers = LiveTransferStore.shared.getActiveTransfers()
        }
        // REQ001-F.2.1（AD-75 R-3）：popover 打开时秒级倒计时刷新（rateLimitTick 变化触发倒计时文本重算）。
        // DEF-165 注释求实：.transient 关闭仅隐藏弹窗、不销毁视图——contentViewController（:123 新建 NSHostingController）
        // 由 popover 持有，autoconnect Timer 在 popover 存活期持续 1Hz 跳动，关闭后并非零后台轮询。
        // 真实停表点仅有二：①下次 updatePopoverContent 替换 hostingController 释放旧视图树；②removeStatusBar() 置 popover=nil 释放整条持有链。
        .onReceive(Timer.publish(every: 1, on: .main, in: .common).autoconnect()) { _ in
            rateLimitTick += 1
        }
    }
    
    private func openMainWindow() {
        statusBarManager.closePopover()
        AppRouter.shared.bringMainWindowToFront()
    }
    
    private func openCloudStorageInFinder() {
        statusBarManager.closePopover()
        VaultCardView.revealFolderInFinder(CloudDrivePaths.cloudStorageDirectory)
    }
    
}

// MARK: - 状态栏保险库行卡片

struct StatusBarVaultRow: View {
    let vault: VaultInfo
    @ObservedObject var appState: AppState
    @ObservedObject private var localization = LocalizationManager.shared
    
    @State private var isProcessing = false
    
    var body: some View {
        HStack(spacing: 8) {
            // 优雅的 iCloud 风格挂载图标
            Image(systemName: vault.isMounted ? "icloud.fill" : "icloud")
                .font(.system(size: 14))
                .foregroundColor(vault.isMounted ? .blue : .secondary.opacity(0.6))
            
            VStack(alignment: .leading, spacing: 2) {
                Text(vault.name)
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
                
                HStack(spacing: 4) {
                    Text(vault.storageType.localizedName)
                        .font(.system(size: 9))
                        .foregroundColor(.secondary)
                    
                    Text("•")
                        .font(.system(size: 8))
                        .foregroundColor(.secondary.opacity(0.5))
                    
                    Text(vault.isMounted ? L("vault_status_mounted") : L("vault_status_unmounted"))
                        .font(.system(size: 9))
                        .foregroundColor(vault.isMounted ? .green : .secondary)
                    

                }
            }
            
            Spacer()
            
            if isProcessing {
                ProgressView()
                    .scaleEffect(0.5)
                    .frame(width: 14, height: 14)
            } else {
                if vault.isMounted {
                    // Finder 按钮
                    Button {
                        openInFinder(vault: vault)
                    } label: {
                        Image(systemName: "folder")
                            .font(.system(size: 11))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(L("vault_card_open_in_finder"))
                    
                    // 卸载按钮
                    Button {
                        isProcessing = true
                        appState.unmountVault(vault)
                        isProcessing = false
                    } label: {
                        Image(systemName: "eject.fill")
                            .font(.system(size: 10))
                            .foregroundColor(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help(L("popover_quick_unmount"))
                } else {
                    // 挂载按钮
                    Button {
                        doMount()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "play.fill")
                                .font(.system(size: 8))
                            Text(L("vault_card_mount"))
                                .font(.system(size: 10, weight: .semibold))
                        }
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(Color.accentColor.opacity(0.15))
                        .foregroundColor(.accentColor)
                        .cornerRadius(4)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(CDColor.Surface.card, in: RoundedRectangle(cornerRadius: CDRadius.md))
        .overlay(RoundedRectangle(cornerRadius: CDRadius.md).strokeBorder(CDColor.Border.subtle))

    }
    
    private func doMount() {
        // 无解锁 UI：密码始终持久化于加密 db，直接静默挂载；
        // 密码缺失属于异常态，错误仅记录日志。
        isProcessing = true
        Task {
            do {
                try await appState.remountVault(vault)
            } catch {
                NSLog("⚠️ StatusBarManager: mount failed for \(vault.name): \(error.localizedDescription)")
            }
            await MainActor.run {
                isProcessing = false
            }
        }
    }
    
    private func openInFinder(vault: VaultInfo) {
        VaultCardView.openRegisteredVaultInFinder(vault)
    }

}

// MARK: - 状态栏传输任务行卡片

struct StatusBarTransferRow: View {
    let transfer: ActiveTransferInfo
    @ObservedObject private var localization = LocalizationManager.shared
    
    private var speedText: String {
        if transfer.isPaused {
            return L("transfer_paused")
        }
        guard transfer.speedBytesPerSec > 0 else { return "-- KB/s" }
        return localizedFileSize(transfer.speedBytesPerSec) + "/s"
    }
    
    private var progressText: String {
        let completed = localizedFileSize(transfer.completedBytes)
        if transfer.totalBytes > 0 {
            let total = localizedFileSize(transfer.totalBytes)
            return "\(completed) / \(total)"
        } else {
            return completed
        }
    }
    
    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 8) {
                Image(systemName: transfer.kind == .downloading ? "icloud.and.arrow.down.fill" : "icloud.and.arrow.up.fill")
                    .foregroundColor(transfer.kind == .downloading ? .indigo : .blue)
                    .font(.system(size: 13))
                
                Text(transfer.fileName)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                
                Spacer()
                
                Text(speedText)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
            
            ProgressView(value: transfer.progressFraction)
                .progressViewStyle(.linear)
            
            HStack {
                Text(progressText)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .monospacedDigit()
                
                Spacer()
                
                Text(localizedPercent((transfer.progressFraction * 100).rounded(.towardZero) / 100, digits: 0))
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .monospacedDigit()
            }
        }
        .padding(8)
        .background(Color(NSColor.controlBackgroundColor).opacity(0.6))
        .cornerRadius(6)
    }
}

extension StorageType {
    var themeColor: Color {
        switch self {
        case .webdav: return .teal
        case .s3: return .orange
        case .baidupan: return .blue
        case .smb: return .purple
        case .ftp: return .yellow
        case .nfs: return .teal
        case .pan123: return .cyan
        case .local: return .green
        }
    }
}