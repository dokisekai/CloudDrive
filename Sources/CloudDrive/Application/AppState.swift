//
//  AppState.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  应用状态管理
//

import SwiftUI
import CloudDriveCore
import CloudDriveSupport
import CloudDriveSystem
import FileProvider
import Network
import AppKit
@preconcurrency import UserNotifications

/// 应用状态
@MainActor
class AppState: ObservableObject {
    @Published var vaults: [VaultInfo] = []
    @Published var isVaultUnlocked = false
    @Published var currentVault: VaultInfo?
    /// 百度网盘掉线（token 失效需重新授权），由定期轮换器聚合 needs_reauth 得出
    @Published var isBaiduOffline = false
    /// REQ001-F.2.1（AD-75 R-1 全局聚合）：限流退避重试时间（MIN over all baidupan vaults）。
    /// nil = 空闲（无退避任务）；非 nil 且 > Date() = 退避中（popover 展示限流横幅+秒级倒计时）。
    /// 由 refreshRateLimitState() 跨 vault 聚合（10s 轮询，popover 打开时 1s Timer 刷新倒计时）。
    @Published var rateLimitRetryAt: Date? = nil
    /// 统一抽象层限流快照（包含受影响库名、等待任务数、原因详情与统一分类）
    @Published var rateLimitInfo: StorageRateLimitInfo? = nil
    @Published var finderDownloadIncident: FinderDownloadIncident?
    @Published var finderSharedStateUnavailable = false
    /// token 轮换失败计数（按 vid 维度；AD-17 R-5：内存字典，重启重置无副作用，不扩 schema）
    var rotationFailureCounts: [String: Int] = [:]
    
    var vfs = VirtualFileSystem.shared
    let userDefaults = UserDefaults.standard
    let vaultsKey = "savedVaults"
    
    let refreshScheduler = AppRefreshScheduler()

    init() {
        NSLog("🚀 AppState: Initializing...")
        loadVaults()
        // 优先发起系统 FileProvider 域查询，减少启动时挂载状态闪烁等待
        refreshMountedDomains()
        if StorageType.baidupan.isAvailable { BaiduPanTokenStore().broadcastExistingTokens() }
        // 清理历史残留：锁定功能已移除（挂载即解锁），
        // 且 UserDefaults 明文 token 副本通道已废弃（统一走加密 db）
        let sharedDefaults = UserDefaults(suiteName: "5M96Q46T25.group.net.aabg.CloudDrive")
        sharedDefaults?.removeObject(forKey: "lockedVaultId")
        if let dict = sharedDefaults?.dictionaryRepresentation() {
            for key in dict.keys where key.hasPrefix("baidupan_token_") {
                sharedDefaults?.removeObject(forKey: key)
            }
        }
        startAutoRefreshEngine()
        if StorageType.baidupan.isAvailable { startBaiduTokenRotation() }
        // REQ001-F.2.1（AD-75 R-2 不补推送=轮询维持周期级）：启动限流退避状态聚合轮询（10s 周期）。
        startRateLimitPolling()
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("net.aabg.CloudDrive.requestUnlock"),
            object: nil,
            queue: .main
        ) { [weak self] note in
            let vaultId = note.userInfo?["vaultId"] as? String
            Task { @MainActor [weak self] in
                self?.handleRequestUnlock(vaultId: vaultId)
            }
        }

        autoMountEligibleVaults()
        NSLog("✅ AppState: Initialization complete")
    }
    
    // MARK: - 自动挂载所有符合条件的存储库（开机 / 启动 / 守护重启）
    public func autoMountEligibleVaults() {
        Task { @MainActor [weak self] in
            guard let self = self else { return }
            guard AppSettings.shared.autoMountOnLaunch else {
                NSLog("ℹ️ AppState: Auto-mount on launch is disabled in AppSettings")
                return
            }
            for vault in self.vaults where vault.isAutoMount {
                // 显式卸载保留配置和待同步数据，且重启后也不应自动访问旧存储源。
                if vault.isStorageEnabled {
                    if vault.isMounted && (!vault.isEncrypted || vault.isUnlocked) {
                        // 域已在系统持久注册（挂载时完成），此处不做任何操作。
                        // 此前每次启动都重新注册域：NSFileProviderManager.add 对已存在域
                        // 会走 516 → remove + re-add，导致扩展重启、访达盘符重演挂载
                        // （用户感知为"每次打开软件都要重新挂载一下"）。
                        continue
                    }
                    NSLog("📂 AppState: Auto-mounting eligible vault: \(vault.name)")
                    do {
                        try await self.remountVault(vault)
                        NSLog("✅ AppState: Auto-mounted vault successfully: \(vault.name)")
                    } catch {
                        NSLog("⚠️ AppState: Auto-mount failed for vault \(vault.name): \(error.localizedDescription)")
                    }
                }
            }
        }
    }
    
    // MARK: - 响应 Finder 侧边栏访问的解锁请求（纯静默，无解锁 UI）
    func handleRequestUnlock(vaultId: String?) {
        guard let vaultId = vaultId,
              let vault = vaults.first(where: { $0.id == vaultId }),
              vault.isStorageEnabled,
              vault.isEncrypted,
              !vault.isUnlocked else { return }
        
        // 系统默认一直解锁：密码在创建/载入时已持久化到加密 db，
        // 此处静默取用并解锁。密码失效仅在远端库被重新加密等极端场景发生，
        // 此时仅记录日志，不提供任何解锁 UI（锁定概念已从系统中移除）。
        if let password = getVaultPassword(for: vaultId), !password.isEmpty {
            NSLog("🔓 AppState: Auto-unlocking silently with stored credential for vault: \(vault.name)")
            Task { @MainActor [weak self] in
                do {
                    try await self?.unlockVault(vaultId: vaultId, password: password)
                } catch {
                    NSLog("⚠️ AppState: Silent unlock failed for \(vault.name): \(error.localizedDescription)")
                }
            }
            return
        }
        NSLog("⚠️ AppState: requestUnlock for \(vault.name) but no stored credential; skipping (no unlock UI)")
    }
    
    // MARK: - 系统级挂载 / 卸载通知 (依据 AppSettings.shared.showNotifications)
    
    public func postSystemNotification(title: String, subtitle: String = "", body: String) {
        guard AppSettings.shared.showNotifications else { return }
        let center = UNUserNotificationCenter.current()
        center.getNotificationSettings { settings in
            if settings.authorizationStatus == .notDetermined {
                UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound]) { granted, _ in
                    if granted {
                        Task { @MainActor in
                            self.deliverNotification(title: title, subtitle: subtitle, body: body)
                        }
                    }
                }
            } else if settings.authorizationStatus == .authorized {
                Task { @MainActor in
                    self.deliverNotification(title: title, subtitle: subtitle, body: body)
                }
            }
        }
    }
    
    private func deliverNotification(title: String, subtitle: String, body: String) {
        let content = UNMutableNotificationContent()
        content.title = title
        if !subtitle.isEmpty {
            content.subtitle = subtitle
        }
        content.body = body
        content.sound = .default
        let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
        UNUserNotificationCenter.current().add(request)
    }
}
