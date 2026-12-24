//
//  AppState+RateLimit.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-F.2.1「限流退避状态 UI 展示」App 聚合层（AD-75 方案 A / R-1 全局聚合 / R-2 不补推送）。
//  跨 vault 取最早 nextRetryDate（MIN），翻转去重后即时刷新菜单栏展示面（复用 A.1.4 直接调模式）。
//  退避状态源=SyncOperationsWALQueue.nextRetryDateWAL（A.2.8 已交付，SyncManager.nextRetryDate 暴露）。
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
import CloudDriveSupport

extension AppState {
    private static let baiduCooldownReader = BaiduPanRateLimiter()
    private static let finderGroupAccessAtStart = CloudDrivePaths.appGroupSharedDirectory != nil

    static func baiduServerCooldown(now: Date = Date()) -> StorageRateLimitInfo? {
        guard StorageType.baidupan.isAvailable else { return nil }
        let snapshot = baiduCooldownReader.snapshot(now: now)
        guard snapshot.retryAt.map({ $0 > now }) == true else { return nil }
        return snapshot
    }

    /// REQ001-F.2.1（AD-75 R-1 全局聚合）：跨 vault 聚合 MIN nextRetryDate 与统一限流快照。
    /// 遍历 baidupan vaults，调 SyncManager.forVault(vid).nextRetryDate()，取最早值；
    /// 同时汇总受影响的库名、等待任务数与最近一条错误原因，供主窗口与菜单栏横幅统一展示。
    func refreshRateLimitState() {
        var minRetryAt: Date? = nil
        var affectedVaults: [String] = []
        var waitingTaskCount = 0
        var latestDetail: String? = nil
        var detectedKind: StorageRateLimitKind = .unknown
        let now = Date()
        let canShareWithFinder = vaults.isEmpty || Self.finderGroupAccessAtStart
        if finderSharedStateUnavailable == canShareWithFinder { finderSharedStateUnavailable = !canShareWithFinder }
        let incident = canShareWithFinder ? FinderDownloadIncident.latest(at: now) : nil
        if finderDownloadIncident != incident { finderDownloadIncident = incident }

        // A WAL retry may be a connectivity error or an upload-proof wakeup.
        // Neither is evidence that the service rate-limited a request.
        let activeBaiduVaults = vaults.filter { $0.storageType == .baidupan && $0.isStorageEnabled && $0.isMounted }
        for vault in activeBaiduVaults {
            let manager = SyncManager.forVault(vault.id)
            guard let wake = manager.nextRetryDate(now: now), wake > now else { continue }
            let items = (try? manager.queue.allItemsPersistent()) ?? []
            let limited = items.compactMap { item -> (Date, String, StorageRateLimitKind)? in
                guard let next = item.nextAttemptAt, next > now, let error = item.lastError else { return nil }
                let kind = Self.classifyRateLimitKind(from: error)
                guard kind == .serverFrequencyLimit || kind == .localQuotaExceeded || kind == .serverCooldown else {
                    return nil
                }
                return (next, error, kind)
            }
            if let first = limited.min(by: { $0.0 < $1.0 }) {
                affectedVaults.append(vault.name)
                waitingTaskCount += limited.count
                if minRetryAt.map({ first.0 < $0 }) ?? true {
                    minRetryAt = first.0
                    latestDetail = first.1
                    detectedKind = first.2
                }
            }
        }

        // Finder reads may be limited without creating any queue rows.
        let serverCooldown = activeBaiduVaults.isEmpty ? nil : Self.baiduServerCooldown(now: now)
        if let cooldown = serverCooldown, let deadline = cooldown.retryAt {
            minRetryAt = max(minRetryAt ?? deadline, deadline)
            detectedKind = cooldown.kind
            latestDetail = cooldown.detail
            affectedVaults = activeBaiduVaults.map(\.name)
        }

        let newInfo: StorageRateLimitInfo? = minRetryAt.map {
            StorageRateLimitInfo(
                kind: detectedKind,
                retryAt: $0,
                detail: latestDetail,
                errorCode: serverCooldown?.errorCode,
                affectedVaultNames: affectedVaults,
                waitingTaskCount: waitingTaskCount
            )
        }

        // 翻转去重：时间与快照均无变化时不触发多余刷新
        guard minRetryAt != rateLimitRetryAt || newInfo != rateLimitInfo else { return }
        let retryAtChanged = (minRetryAt != rateLimitRetryAt)
        rateLimitRetryAt = minRetryAt
        rateLimitInfo = newInfo
        if retryAtChanged {
            StatusBarManager.shared.updateStatusIcon()
            StatusBarManager.shared.updatePopoverContent()
        }
    }

    private static func classifyRateLimitKind(from message: String) -> StorageRateLimitKind {
        let lower = message.lowercased()
        if lower.contains("per-minute rate limit") || lower.contains("daily rate limit") {
            return .localQuotaExceeded
        }
        if lower.contains("drm") || lower.contains("[errno:6]") {
            return .serverCooldown
        }
        if lower.contains("状态码 429") || lower.contains("http 429") || lower.contains("频控") || lower.contains("frequency") {
            return .serverFrequencyLimit
        }
        if lower.contains("503") || lower.contains("异步任务") {
            return .transientBusy
        }
        return .unknown
    }

    /// REQ001-F.2.1（AD-75 R-2 不补推送=轮询维持周期级）：10s 周期轮询限流退避状态。
    /// popover 打开时秒级倒计时刷新由 StatusBarPopoverView 内 Timer.publish(every: 1) 承担（R-3），
    /// 本轮询只负责退避进入/退出翻转检测（图标态+横幅显隐），10s 粒度足够（退避窗口 2~300s）。
    func startRateLimitPolling() {
        Task { @MainActor [weak self] in
            while !Task.isCancelled {
                self?.refreshRateLimitState()
                try? await Task.sleep(nanoseconds: 10 * 1_000_000_000)
            }
        }
    }
}
