//
//  AppState+TokenRotation.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  百度网盘 token 定期轮换与掉线检测：每个进程只有一个调度器。
//  仅考虑已挂载保险库自身的凭据，采用驱动层已有的按需刷新/租约。
//  临时错误独立退避，永远不会触发零延时循环。
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveStorage
import CloudDriveSync

extension AppState {

    /// 与 TokenStore 的按需刷新窗口一致，只在真正接近到期时轮换。
    private static let rotateMargin: TimeInterval = 5 * 60
    private static let checkInterval: TimeInterval = 6 * 3600
    private static let minimumCheckDelay: TimeInterval = 60
    private static let baseRetryDelay: TimeInterval = 300
    private static let maxRetryDelay: TimeInterval = 3600

    private static weak var rotationOwner: AppState?
    private static var rotationTask: Task<Void, Never>?
    private static var rotationRetries: [String: (generation: Int, notBefore: Date)] = [:]

    /// AppState.init may be invoked more than once; only one live owner schedules.
    func startBaiduTokenRotation() {
        guard StorageType.baidupan.isAvailable, Self.rotationOwner == nil else { return }
        Self.rotationTask?.cancel()
        Self.rotationOwner = self
        Self.rotationRetries.removeAll()
        Self.rotationTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                guard let delay = await self?.rotateBaiduTokens() else { return }
                // The weak owner is not retained across this sleep.
                do { try await Task.sleep(for: .seconds(delay)) } catch { return }
            }
        }
    }

    private var baiduRotationVaultIDs: Set<String> {
        Set(vaults.filter { $0.storageType == .baidupan && $0.isStorageEnabled && $0.isMounted }.map { $0.id })
    }

    /// Compute the next check from persisted expiration and independent retry timers.
    private func nextRotationDeadline(store: BaiduPanTokenStore, now: Date = Date()) -> TimeInterval {
        var delay = Self.checkInterval
        for vid in baiduRotationVaultIDs {
            guard let record = try? store.readRecordPublic(vid), record.vaultID == vid,
                  !record.refreshToken.isEmpty, !record.needsReauth else { continue }
            let refreshAt = record.expiresAt.addingTimeInterval(-Self.rotateMargin)
            let retryAt = Self.rotationRetries[vid].flatMap { $0.generation == record.generation ? $0.notBefore : nil }
            delay = min(delay, max(refreshAt, retryAt ?? .distantPast).timeIntervalSince(now))
        }
        // A stale/invalid deadline or very short issued lifetime must never spin.
        return max(Self.minimumCheckDelay, delay.isFinite ? delay : Self.checkInterval)
    }

    /// 失败重试退避间隔（AC-2）：min(baseRetryDelay * 2^n, maxRetryDelay)。
    /// n=0→300s(5min), 1→600(10min), 2→1200(20min), 3→2400(40min), 4→3600(60min 封顶)。
    /// 用 Double 幂运算避免大 n 位移溢出；n≥4 后恒为封顶值。
    static func scheduleRetryAfter(failureCount: Int) -> TimeInterval {
        let raw = Double(baseRetryDelay) * pow(2.0, Double(failureCount))
        return min(raw, maxRetryDelay)
    }

    /// 解析 vault 的真实 BaiduPan 配置（AD-17 R-2 / B-7）。
    /// 优先从持久化 vaults 读真实 storageConfig（模式参考 AppState+Credentials L58-62）；
    /// "default" 合成项或 vault 无持久化 baidupan config 时使用默认鉴权服务。
    static func resolveBaiduConfig(for vid: String, in vaults: [VaultInfo]) -> BaiduPanStorageConfig {
        if let vault = vaults.first(where: { $0.id == vid }),
           let cfg = vault.storageConfig,
           case .baidupan(let c) = cfg {
            return c
        }
        return BaiduPanStorageConfig()
    }

    /// Perform one round and return the next delay to the single owning task.
    private func rotateBaiduTokens() async -> TimeInterval {
        let store = BaiduPanTokenStore()
        let stability = BaiduPanStabilityRecorder()
        let vaultIDs = baiduRotationVaultIDs
        Self.rotationRetries = Self.rotationRetries.filter { vaultIDs.contains($0.key) }
        rotationFailureCounts = rotationFailureCounts.filter { vaultIDs.contains($0.key) }

        for vid in vaultIDs.sorted() {
            guard !Task.isCancelled else { return Self.checkInterval }
            let now = Date()
            guard let record = try? store.readRecordPublic(vid), record.vaultID == vid,
                  !record.refreshToken.isEmpty, !record.needsReauth,
                  record.expiresAt.timeIntervalSince(now) <= Self.rotateMargin else { continue }

            if let retry = Self.rotationRetries[vid] {
                if retry.generation != record.generation {
                    Self.rotationRetries[vid] = nil
                    rotationFailureCounts[vid] = nil
                } else if retry.notBefore > now {
                    continue
                }
            }
            var config = Self.resolveBaiduConfig(for: vid, in: vaults)
            guard config.usesAuthService || !config.clientSecret.isEmpty else {
                Self.rotationRetries[vid] = (record.generation, now.addingTimeInterval(Self.checkInterval))
                continue
            }
            // This is an existing authoritative database record; never seed an
            // expired or rotated grant from a historical vault configuration.
            config.accessToken = ""
            config.refreshToken = ""
            config.expiresAt = nil
            let client = BaiduPanAPIClient(config: config, vaultID: vid)
            do {
                // Recheck through TokenStore and reuse the shared lease. Unlike
                // forceRefresh(), this cannot invalidate a fresh peer token.
                _ = try await client.currentAccessToken()
                Self.rotationRetries[vid] = nil
                rotationFailureCounts[vid] = nil
                if let current = try? store.readRecordPublic(vid), current.vaultID == vid,
                   current.generation > record.generation {
                    Logger.shared.info(.system, "✅ [TokenRotation] rotated token for \(vid)")
                    stability.record(.rotationSuccess, vaultID: vid)
                }
            } catch is CancellationError {
                return Self.checkInterval
            } catch let error as URLError where error.code == .cancelled {
                return Self.checkInterval
            } catch StorageError.authenticationFailed {
                // Driver records a real revoked grant; do not try it repeatedly
                // if the local record has not yet reflected needsReauth.
                Self.rotationRetries[vid] = (record.generation, Date().addingTimeInterval(Self.checkInterval))
                rotationFailureCounts[vid] = nil
                stability.record(.rotationFailureAuth, vaultID: vid)
            } catch StorageError.notConfigured {
                Self.rotationRetries[vid] = (record.generation, Date().addingTimeInterval(Self.checkInterval))
            } catch {
                let n = rotationFailureCounts[vid] ?? 0
                let delay = Self.scheduleRetryAfter(failureCount: n)
                rotationFailureCounts[vid] = min(n + 1, 4)
                Self.rotationRetries[vid] = (record.generation, Date().addingTimeInterval(delay))
                let category = Self.shortErrorName(error)
                Logger.shared.warning(.system, "⚠️ [TokenRotation] refresh failed for \(vid) (retry in \(Int(delay))s): \(category)")
                stability.record(.rotationFailureTransient, vaultID: vid, detail: category)
            }
        }

        refreshBaiduOfflineState()
        stability.logSummary(since: Date().addingTimeInterval(-30 * 86400))
        return nextRotationDeadline(store: store)
    }

    /// REQ001-A.1.4（AD-35 R-2/R-4）：掉线状态即时聚合 + 翻转去重。
    /// 维持 anyNeedsReauth 唯一状态源（不新增双轨）；翻转去重逻辑保持（L138-143 原有）。
    /// - true 方向：发系统通知（去重，仅首次翻转）。
    /// - false 方向（重连恢复）：复位受影响 baidupan vault 的 auth 失败队列项 +
    ///   唤醒 SyncService 调度（AC-3 自动恢复）+ 刷新菜单栏展示面。
    /// 此方法可由轮换循环与重连成功路径（BaiduPanFormView completeAuthorization）即时调用，
    /// 消除重连后 UI 掉线态滞留至下一轮检查的问题。
    func refreshBaiduOfflineState() {
        guard StorageType.baidupan.isAvailable else { isBaiduOffline = false; return }
        let store = BaiduPanTokenStore()
        let offline = store.anyNeedsReauth()
        guard offline != isBaiduOffline else { return }
        let wasOffline = isBaiduOffline
        isBaiduOffline = offline

        // 稳定性观测：掉线态翻转留痕（翻转频率=震荡核心信号）。vaultID 用聚合态 "aggregate"。
        let stability = BaiduPanStabilityRecorder()
        if offline {
            stability.record(.offlineFlipOn, vaultID: "aggregate")
        } else {
            stability.record(.offlineFlipOff, vaultID: "aggregate")
        }

        if offline {
            // true 方向：系统通知（去重——仅首次翻转时发送）
            postSystemNotification(title: "CloudDrive", body: L("notify_baidu_offline"))
        } else if wasOffline {
            // false 方向（重连恢复，AD-35 R-4）：
            // ① 复位 baidupan vault 的 auth 失败队列项（AC-3 自动恢复）
            // ② 唤醒 SyncService 调度（既有公开入口，只调用不修改 D.2.1 他车道文件）
            for vault in vaults where vault.storageType == .baidupan {
                let manager = SyncManager.forVault(vault.id)
                manager.queue.resetAuthFailures(vaultId: vault.id)
                manager.processSyncQueue()
            }
            // 可选「已恢复」通知（复用既有 postSystemNotification 通道）
            postSystemNotification(title: "CloudDrive", body: L("notify_baidu_recovered"))
        }

        // REQ001-A.1.4（AD-35 R-3）：翻转后即时刷新菜单栏展示面
        //（StatusBarManager 不自动订阅 isBaiduOffline 变化，§4.4 最小改动案=直接调）
        StatusBarManager.shared.updateStatusIcon()
        StatusBarManager.shared.updatePopoverContent()
    }

    /// 稳定性观测辅助：提取错误类型短名（仅用于 detail 分类统计，不落敏感明文）。
    /// 例：URLError → "URLError"；StorageError.networkError → "networkError"；其余取类型名。
    static func shortErrorName(_ error: Error) -> String {
        switch error {
        case is URLError:
            return "URLError"
        case let se as StorageError:
            switch se {
            case .networkError: return "networkError"
            case .serverError(let code, _): return "serverError\(code)"
            case .authenticationFailed: return "authenticationFailed"
            default: return String(describing: type(of: se))
            }
        default:
            return String(describing: type(of: error))
        }
    }
}
