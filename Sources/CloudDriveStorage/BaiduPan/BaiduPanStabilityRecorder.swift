//
//  BaiduPanStabilityRecorder.swift
//  CloudDriveStorage
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  百度网盘 token 稳定性观测记录器（维护态解除的真实环境验证配套）。
//
//  背景：维护态标记的根因是 token 获取/轮换稳定性。要判断「能否解除维护态」，
//  需要在真实环境跑满一个 access_token 周期（30 天）并观测稳定性信号。本记录器
//  让稳定性信号「随着日常使用自然积累」，无需专门测试模式：
//
//  - 埋点位置（BaiduPan 令牌生命周期关键节点）：
//    · 主动轮换结果        → rotation_success / rotation_failure_auth / rotation_failure_transient
//    · 掉线态翻转          → offline_flip_on / offline_flip_off
//    · needs_reauth 置位   → needs_reauth_set
//    · token 成功刷新留痕  → generation_bump（主动轮换 + API 触发刷新两条路径的共同终点）
//
//  设计约束（最小侵入 / fail-safe）：
//  - 纯诊断新增：不改变任何同步 / token / 条件写语义，只在既有路径上「加记录」。
//  - fail-safe：所有写库/查询失败一律吞掉（仅 Debug 日志），绝不向上抛错影响主流程。
//  - 脱敏：只记录事件类型 / vaultID / 时间戳 / 短 detail（错误短名），绝不落 token 明文。
//  - 独立 db 文件（baidupan_stability.db），与凭据库 baidupan.db 职责隔离，互不干扰锁。
//  - SQLiteConnection 已配 busy_timeout=5s + WAL + FULLMUTEX，app/appex 跨进程写入安全。
//

import Foundation
import CloudDriveSupport
import CloudDrivePersistence

public final class BaiduPanStabilityRecorder: @unchecked Sendable {

    // MARK: - 事件类型（稳定性的核心可观测信号）

    public enum Event: String, Sendable, CaseIterable {
        /// 主动轮换成功（rotateBaiduTokens 内 forceRefresh 成功）
        case rotationSuccess = "rotation_success"
        /// 主动轮换失败·认证类（refresh_token 真失效，authenticationFailed/401）
        case rotationFailureAuth = "rotation_failure_auth"
        /// 主动轮换失败·瞬态类（网络/超时/5xx 等，退避重试）
        case rotationFailureTransient = "rotation_failure_transient"
        /// 掉线态翻转→掉线（isBaiduOffline false→true）
        case offlineFlipOn = "offline_flip_on"
        /// 掉线态翻转→恢复（isBaiduOffline true→false）
        case offlineFlipOff = "offline_flip_off"
        /// needs_reauth 置位（markNeedsReauth）
        case needsReauthSet = "needs_reauth_set"
        /// token 成功刷新留痕（commitRefresh CAS 命中，generation+1）
        case generationBump = "generation_bump"
    }

    // MARK: - 汇总

    /// 指定时间窗口内的稳定性汇总（各事件计数 + 派生指标）。
    public struct Summary: Sendable {
        public let windowStart: Date
        public let rotationSuccess: Int
        public let rotationFailureAuth: Int
        public let rotationFailureTransient: Int
        public let offlineFlipOn: Int
        public let offlineFlipOff: Int
        public let needsReauthSet: Int
        public let generationBump: Int

        /// 观测天数（windowStart→now，向下取整至少 0）。
        public let observedDays: Int
        /// 掉线翻转频率 = offlineFlipOn / observedDays（0 观测天记 0）。
        public let flipRatePerDay: Double
        /// 轮换成功率 = success / (success + auth + transient)；0 次尝试记 1.0（无失败即稳定）。
        public let rotationSuccessRate: Double

        public var totalCount: Int {
            rotationSuccess + rotationFailureAuth + rotationFailureTransient
                + offlineFlipOn + offlineFlipOff + needsReauthSet + generationBump
        }

        /// 单行结构化汇总（grep "BaiduPanStability" 可回溯趋势）。
        public var oneLineReport: String {
            // 纯字符串插值（避免 String(format:) 的 CVarArg/%d 陷阱与 %@ 误用）。
            return "📊 [BaiduPanStability] window=\(observedDays)d "
                + "rotation=\(rotationSuccess)OK/\(rotationFailureAuth)Auth/\(rotationFailureTransient)Transient, "
                + "offline_flips=\(offlineFlipOn)ON/\(offlineFlipOff)OFF, "
                + "needs_reauth=\(needsReauthSet), gen_bump=\(generationBump), "
                + String(format: "flip_rate=%.3f/day, success_rate=%.2f", flipRatePerDay, rotationSuccessRate)
        }
    }

    // MARK: - 存储

    private let conn: SQLiteConnection
    private let lock = NSLock()

    public init(dbURL: URL = CloudDrivePaths.sharedDirectory.appendingPathComponent("baidupan_stability.db")) {
        self.conn = SQLiteConnection(dbPath: dbURL)
        ensureSchema()
    }

    private func ensureSchema() {
        let ddl = """
        CREATE TABLE IF NOT EXISTS stability_events (
            id         INTEGER PRIMARY KEY AUTOINCREMENT,
            event      TEXT NOT NULL,
            vault_id   TEXT NOT NULL,
            timestamp  REAL NOT NULL,
            detail     TEXT
        );
        CREATE INDEX IF NOT EXISTS idx_stability_events_ts ON stability_events(timestamp);
        """
        do {
            try conn.execute(sql: ddl)
        } catch {
            // fail-safe：schema 创建失败不阻塞主流程，仅 Debug 留痕。
            Logger.shared.warning(.system, "⚠️ [BaiduPanStabilityRecorder] ensureSchema failed: \(error)")
        }
    }

    // MARK: - 记录（fail-safe，绝不抛错）

    /// 记录一个稳定性事件。detail 只允许短字符串（错误短名等），调用方负责不落敏感明文。
    public func record(_ event: Event, vaultID: String, detail: String? = nil) {
        lock.lock()
        defer { lock.unlock() }
        let sql = """
        INSERT INTO stability_events (event, vault_id, timestamp, detail)
        VALUES (?, ?, ?, ?);
        """
        guard let handle = try? conn.getHandle(),
              let stmt = try? SQLiteStatement(db: handle, sql: sql) else {
            Logger.shared.warning(.system, "⚠️ [BaiduPanStabilityRecorder] record prepare failed for \(event.rawValue)")
            return
        }
        stmt.bindText(event.rawValue, at: 1)
        stmt.bindText(vaultID, at: 2)
        stmt.bindDouble(Date().timeIntervalSince1970, at: 3)
        stmt.bindOptionalText(detail, at: 4)
        _ = stmt.step()
    }

    // MARK: - 汇总查询（fail-safe，查询失败返回零值汇总）

    /// 统计 since 以来各事件计数，计算派生稳定性指标。
    public func summary(since: Date) -> Summary {
        let now = Date()
        let observedDays = max(0, Int(now.timeIntervalSince(since) / 86400))

        lock.lock()
        defer { lock.unlock() }

        var counts: [Event: Int] = [:]
        for event in Event.allCases {
            counts[event] = countEvent(event, since: since) ?? 0
        }

        let rotationSuccess = counts[.rotationSuccess] ?? 0
        let rotationFailureAuth = counts[.rotationFailureAuth] ?? 0
        let rotationFailureTransient = counts[.rotationFailureTransient] ?? 0
        let offlineFlipOn = counts[.offlineFlipOn] ?? 0
        let offlineFlipOff = counts[.offlineFlipOff] ?? 0
        let needsReauthSet = counts[.needsReauthSet] ?? 0
        let generationBump = counts[.generationBump] ?? 0

        let attempts = rotationSuccess + rotationFailureAuth + rotationFailureTransient
        let successRate = attempts == 0 ? 1.0 : Double(rotationSuccess) / Double(attempts)
        let flipRate = observedDays == 0 ? 0.0 : Double(offlineFlipOn) / Double(observedDays)

        return Summary(
            windowStart: since,
            rotationSuccess: rotationSuccess,
            rotationFailureAuth: rotationFailureAuth,
            rotationFailureTransient: rotationFailureTransient,
            offlineFlipOn: offlineFlipOn,
            offlineFlipOff: offlineFlipOff,
            needsReauthSet: needsReauthSet,
            generationBump: generationBump,
            observedDays: observedDays,
            flipRatePerDay: flipRate,
            rotationSuccessRate: successRate
        )
    }

    private func countEvent(_ event: Event, since: Date) -> Int? {
        let sql = """
        SELECT COUNT(*) FROM stability_events
         WHERE event = ? AND timestamp >= ?;
        """
        guard let handle = try? conn.getHandle(),
              let stmt = try? SQLiteStatement(db: handle, sql: sql) else { return nil }
        stmt.bindText(event.rawValue, at: 1)
        stmt.bindDouble(since.timeIntervalSince1970, at: 2)
        guard stmt.step() == SQLiteStatement.rowCode else { return nil }
        return Int(stmt.columnInt64(at: 0))
    }

    // MARK: - 汇总日志输出（随使用自然写入 system 日志，供日志窗口观测）

    /// 输出一行稳定性汇总到 Logger（.system 类别，进 system-*.log 可回溯）。
    /// 调用方在轮换循环每轮结束时调用即可——随日常使用自然积累趋势，无需新 UI。
    public func logSummary(since: Date) {
        let summary = summary(since: since)
        Logger.shared.info(.system, summary.oneLineReport)
    }
}
