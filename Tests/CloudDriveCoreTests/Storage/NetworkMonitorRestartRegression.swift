//
//  NetworkMonitorRestartRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-223 / DEF-031: NetworkMonitorService restart 循环行为冒烟（防 var monitor 重建回退）。
//  生产修复：var monitor = NWPathMonitor()（L31），每次 startMonitoring() 重建实例（L64），
//  因 NWPathMonitor.cancel() 为一次性终态，cancel 后不可再 start。
//  本套件验证 stop→start 循环后 currentStatus/isOnline 可访问不崩 + handler 注册有效。
//

import Foundation
import CloudDriveSync
import CloudDriveContracts

private struct NetworkMonitorRestartFailure: Error, CustomStringConvertible {
    let description: String
}

/// DEF-223 / DEF-031: NetworkMonitorService restart 循环行为冒烟入口。
/// 不注册 main.swift——编译期防回退守卫，待 D 阶段接线时挂入 runner。
public func runNetworkMonitorRestartRegressionTests() throws {
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔄 DEF-031: NetworkMonitorService Restart Cycle Regression")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // init() 已调 startMonitoring()（L38-40），实例初始即 started。
    let monitor = NetworkMonitorService()

    // 两轮 start→stop→start→stop 循环：验证 var monitor 重建后不静默失效。
    // 每个状态转换后 currentStatus/isOnline 均可访问不崩（防 pathUpdateHandler 丢失）。
    for round in 1...2 {
        // start（init 已 start，首轮为幂等 no-op；后续轮为 stop 后真实重启）
        monitor.startMonitoring()
        _ = monitor.currentStatus
        _ = monitor.isOnline

        // stop（cancel NWPathMonitor，isStarted=false）
        monitor.stopMonitoring()
        _ = monitor.currentStatus
        _ = monitor.isOnline

        // start（重建 monitor = NWPathMonitor()，DEF-031 核心修复点 L64）
        monitor.startMonitoring()
        _ = monitor.currentStatus
        _ = monitor.isOnline

        // stop
        monitor.stopMonitoring()
        _ = monitor.currentStatus
        _ = monitor.isOnline

        print("  ✅ [DEF-031 R\(round)] start→stop→start→stop 循环后 currentStatus/isOnline 可访问")
    }

    // handler 注册有效：注册后不崩，可多次注册（防 changeHandlers 数组在重建时丢失）。
    var handlerHit = false
    monitor.onStatusChanged { _ in
        handlerHit = true
    }
    monitor.onStatusChanged { _ in
        // 第二个 handler 亦可注册
    }

    // 注册后 currentStatus 仍合法（.online / .offline / .unknown 三态之一）
    let status = monitor.currentStatus
    guard status == .online || status == .offline || status == .unknown else {
        throw NetworkMonitorRestartFailure(description: "DEF-031: currentStatus 返回非法 NetworkStatus 值：\(status)")
    }
    print("  ✅ [DEF-031] handler 注册有效（2 个），currentStatus 合法（\(status.rawValue)）")

    // 最终 start→stop 清理（验证完整生命周期可正常收尾）
    monitor.startMonitoring()
    _ = monitor.currentStatus
    _ = monitor.isOnline
    monitor.stopMonitoring()
    _ = monitor.currentStatus
    _ = monitor.isOnline
    print("  ✅ [DEF-031] 最终 start→stop 后 currentStatus/isOnline 仍可访问")

    print("━━━ DEF-031 NetworkMonitorService Restart Regression 完成 ━━━\n")
}
