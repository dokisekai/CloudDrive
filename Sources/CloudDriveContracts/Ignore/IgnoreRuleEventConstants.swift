//
//  IgnoreRuleEventConstants.swift
//  CloudDriveContracts
//
//  Copyright (c) 2026 李彦岑
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.6.1.1: 规则变更事件契约常量（AD-55 方案 A 双通道）
//

import Foundation

/// 规则变更事件常量（进程内 NotificationCenter + 跨进程 DistributedNotificationCenter）
///
/// AD-55 裁决摘要：
/// - R-1① 载荷 = vaultId + scope + revision 最小化（规则全文不出进程边界）
/// - R-2② global 事件 vaultId=nil 原样送达（fan-out 归 D.6.1.2）
/// - R-3② 不去抖（事件诚实）
/// - R-4①+② 双层并存（FPExt 跨进程 + SyncService 进程内）
/// - R-5① 钩子 = notifyIgnoreRulesChanged(vaultId:) = 日志+时间戳+可注入 handler
/// - R-6② enableBuiltinRules 不发事件
///
/// ⚠️ 安全约束：userInfo 载荷禁止携带规则全文（patterns/content/rules）。
/// 明文规则不出进程边界，接收方回读 db / settings.json 作为单一事实源。
public enum IgnoreRuleEvent {

    // MARK: - 跨进程分布式通知名（DistributedNotificationCenter，String 形态）

    /// 跨进程通知名（app 侧 3 保存点收口发射，appex setupNotificationObservers 观察）
    public static let distributedNotificationName = "net.aabg.CloudDrive.ignoreRulesChanged"

    // MARK: - userInfo 载荷键（AD-55 R-1① 最小化三键）

    /// vaultId 键（String?，nil = global scope；非 nil = 库级 scope）
    public static let vaultIdKey = "vaultId"

    /// scope 键（"vault" | "global"）
    public static let scopeKey = "scope"

    /// revision 键（TimeInterval，事件发射时间戳，用于接收方时序参考）
    public static let revisionKey = "revision"

    // MARK: - scope 枚举值

    /// 库级规则变更
    public static let scopeVault = "vault"

    /// 全局规则变更
    public static let scopeGlobal = "global"
}

/// 进程内规则变更通知名（NotificationCenter.default）
///
/// IgnoreRuleEngine 两个 setter（setVaultRules / setGlobalPatterns）在锁释放后发射。
/// 同进程 vault-scoped SyncService 在 init 注册观察者，按 vaultId 过滤接收。
extension Notification.Name {
    /// REQ001-D.6.1.1: 进程内规则变更事件（引擎 setter 锁外发射）
    public static let ignoreRulesDidChange = Notification.Name("net.aabg.CloudDrive.ignoreRulesDidChange")
}
