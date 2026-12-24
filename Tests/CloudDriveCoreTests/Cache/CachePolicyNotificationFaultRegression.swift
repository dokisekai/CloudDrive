//
//  CachePolicyNotificationFaultRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-223 / DEF-039: CacheService.setCachePolicy 写库失败不发通知回归。
//  生产修复（CacheService+Policy.swift L28-40）：setCachePolicy 包裹 withJournalCommit，
//  写库失败时 catch→return false；pinFile/unpinFile 守卫 setCachePolicy 返回值，
//  失败路径不再 postPolicyNotification。
//
//  注入方案修正（编排者 2026-12-10）：原设计 subclass SyncManager override
//  withJournalCommit 恒 throw——但 SyncManager 是 public 非 open 类，
//  Swift 禁止跨模块 subclass/override（编译错误）。故改为静态锚断言：
//  grep 生产源码核验失败路径结构（catch→return false、pin/unpin guard、
//  通知仅成功路径），与本套件「不注册 main.swift=编译期防回退守卫」定位一致。
//

import Foundation
import CloudDriveCore
import CloudDriveCache
import CloudDriveSync

private struct CachePolicyFaultFailure: Error, CustomStringConvertible {
    let description: String
}

/// DEF-223 / DEF-039: CacheService.setCachePolicy 写库失败不发通知静态锚。
/// Isolated runtime failure regression.
public func runCachePolicyNotificationFaultRegressionTests() throws {
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔔 DEF-039: CachePolicy Notification Fault Regression (static and runtime fault checks)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw CachePolicyFaultFailure(description: message) }
    }

    // 源码锚：CacheService+Policy.swift 失败路径结构核验
    let policyPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Cache/CachePolicyNotificationFaultRegression.swift",
        with: "Sources/CloudDriveCache/CacheService+Policy.swift")
    guard let src = try? String(contentsOfFile: policyPath, encoding: .utf8) else {
        throw CachePolicyFaultFailure(description: "DEF-223: 源码不可读 \(policyPath)")
    }

    // T-1：setCachePolicy 存在且返回 Bool（失败可判）
    try require(src.contains("public func setCachePolicy(fileId: String, policy: CachePolicy) -> Bool"),
                "T-1: setCachePolicy 返回 Bool（写库失败可判，DEF-039 修复签名）")
    // T-2：withJournalCommit 包裹 + catch 失败路径 return false
    try require(src.contains("withJournalCommit"),
                "T-2a: setCachePolicy 经 withJournalCommit 包裹（事务写库）")
    try require(src.contains("return false"),
                "T-2b: 写库失败路径 return false（fail-closed 可观测）")
    // T-3: both entrypoints return the same durable error decision and do not
    // falsely signal success. Use an actual blocked SQLite path; no mock of a
    // successful cache read and no production data touched.
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("CD-policy-fault-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root.appendingPathComponent("blocked.db"), withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = CacheMetadataStore(metadataURL: root.appendingPathComponent("blocked.db"))
    let manager = SyncManager(service: SyncService(metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("sync.db")),
        queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.db")), automaticallyProcessesQueue: false, notifiesFileProvider: false))
    let vault = "policy-fault-" + UUID().uuidString
    let service = CacheService(storage: CacheDiskStorage(cacheDirectory: root.appendingPathComponent("Files")), metadataStore: store,
        notifier: CacheNotificationService(vaultId: vault), syncManager: manager, maximumCacheSize: 1024)
    var count = 0
    let observer = NotificationCenter.default.addObserver(forName: NSNotification.Name("CloudDriveCacheDidEvictItem"), object: nil, queue: nil) { note in
        if note.userInfo?["vaultId"] as? String == vault && note.userInfo?["kind"] as? String == "policy" { count += 1 }
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    try require(!store.isHealthy, "Fault fixture must be genuinely unhealthy")
    try require(!service.pinFile(fileId: "fault-file") && !service.unpinFile(fileId: "fault-file"),
                "Both retention operations must report failure rather than pretend a missing entry is unpinned")
    try require(count == 0, "Failed operations must never emit a policy-success notification")
    print("✅ DEF-039 cache-policy fault anchors and actual blocked DB passed")
}
