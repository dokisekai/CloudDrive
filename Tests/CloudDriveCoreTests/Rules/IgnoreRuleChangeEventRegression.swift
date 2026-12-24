//
//  IgnoreRuleChangeEventRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦岑
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.6.1.1「规则变更事件接线」回归测试套件
//
//  断言（蓝本 §6 T-1~T-12）：
//  - T-1/T-2: 进程内 NotificationCenter 事件到达（vault/global scope 载荷正确）
//  - T-3: SyncService 钩子 handler 被调用且参数匹配
//  - T-4: 多 vault 隔离（vault 事件不串台 + global 双实例均命中）
//  - T-5: 跨进程 DistributedNotificationCenter 同进程回环（载荷键集合最小化）
//  - T-6: 免回声——非发射变体零 post + 引擎规则已更新
//  - T-7: 死锁回归——observer 回调内同步调引擎方法正常返回（post 在 NSLock 外）
//  - T-8: 连发不丢不并（5 次 setVaultRules → 事件计数==5 + handler 计数==5）
//  - T-9(静态): 禁碰白名单——D.2.1 资产文件不含本任务新符号
//  - T-11(静态): app 层收口——EditVaultSheet/IgnoreSettingsView 走 applyLocalRulesEdit/postGlobalRulesChanged
//  - T-12(静态): appex 接线——FileProviderExtension 含 ignoreRulesChanged observer + removeObserver
//
//  跨进程真 e2e 说明：runner 单进程无法实证 app→appex 真实跨进程投递；
//  T-5 同进程回环 + T-11/T-12 收发配对静态核验 = 本任务证据上限。
//

import Foundation
@testable import CloudDriveSync
import CloudDriveContracts
import CloudDriveVFS
import CloudDrivePersistence
import CloudDriveSupport

private struct IgnoreRuleEventFailure: Error, CustomStringConvertible {
    let description: String
    init(_ m: String) { self.description = m }
}

func runIgnoreRuleChangeEventRegressionTests() throws {
    let engine = IgnoreRuleEngine.shared
    // 用例专属 vaultId 前缀（learnings #60 键空间隔离铁律）
    let prefix = "evt-\(UUID().uuidString.prefix(8))"
    let vaultA = "\(prefix)-A"
    let vaultB = "\(prefix)-B"

    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw IgnoreRuleEventFailure(message) }
    }

    // SyncService 夹具先例=SyncCommitJournalRegression.swift:12
    func makeSyncService(vaultId: String, root: URL) -> SyncService {
        let dir = root.appendingPathComponent(vaultId)
        return SyncService(
            vaultId: vaultId,
            metadataStore: SyncMetadataStore(metadataURL: dir.appendingPathComponent("metadata.json"), vaultId: vaultId),
            queue: OfflineSyncQueue(queueURL: dir.appendingPathComponent("queue.json")),
            automaticallyProcessesQueue: false,
            notifiesFileProvider: false
        )
    }

    let tmpRoot = FileManager.default.temporaryDirectory.appendingPathComponent("ignore-evt-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer {
        try? FileManager.default.removeItem(at: tmpRoot)
        // 清理 sync_v2.db 目录（UUID 前缀=唯一，不与他测试冲突）
        engine.applyVaultRulesNonEmitting(vaultId: vaultA, content: "")
        engine.applyVaultRulesNonEmitting(vaultId: vaultB, content: "")
        try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vaultA))
        try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vaultB))
    }

    print("▶ IgnoreRuleChangeEventRegression: T-1~T-12")

    // ── T-1: setVaultRules → 进程内事件到达，vaultId/scope 匹配 ──
    do {
        var eventCount = 0
        var recvVaultId: String?
        var recvScope: String?
        let token = NotificationCenter.default.addObserver(forName: .ignoreRulesDidChange, object: nil, queue: nil) { note in
            eventCount += 1
            recvVaultId = note.userInfo?[IgnoreRuleEvent.vaultIdKey] as? String
            recvScope = note.userInfo?[IgnoreRuleEvent.scopeKey] as? String
        }
        defer { NotificationCenter.default.removeObserver(token) }

        engine.setVaultRules(vaultId: vaultA, content: "node_modules/\n*.log")
        try require(eventCount == 1, "T-1: expected 1 event, got \(eventCount)")
        try require(recvVaultId == vaultA, "T-1: vaultId mismatch (\(recvVaultId ?? "nil"))")
        try require(recvScope == IgnoreRuleEvent.scopeVault, "T-1: scope mismatch")
        print("  ✅ T-1: setVaultRules → process-internal event (vault scope)")
    }

    // ── T-2: setGlobalPatterns → 进程内事件到达，vaultId==nil，scope==global ──
    do {
        var eventCount = 0
        var recvVaultId: String?
        var recvScope: String?
        let token = NotificationCenter.default.addObserver(forName: .ignoreRulesDidChange, object: nil, queue: nil) { note in
            eventCount += 1
            recvVaultId = note.userInfo?[IgnoreRuleEvent.vaultIdKey] as? String
            recvScope = note.userInfo?[IgnoreRuleEvent.scopeKey] as? String
        }
        defer { NotificationCenter.default.removeObserver(token) }

        engine.setGlobalPatterns(["*.bak", "*.tmp"])
        try require(eventCount == 1, "T-2: expected 1 event, got \(eventCount)")
        try require(recvVaultId == nil, "T-2: vaultId should be nil for global")
        try require(recvScope == IgnoreRuleEvent.scopeGlobal, "T-2: scope mismatch")
        print("  ✅ T-2: setGlobalPatterns → process-internal event (global scope, vaultId=nil)")
    }

    // ── T-3: SyncService 钩子 handler 被调用且参数匹配 ──
    do {
        var handlerCount = 0
        var handlerVaultId: String?
        let svc = makeSyncService(vaultId: vaultA, root: tmpRoot)
        svc.ignoreRulesChangedHandler = { vid in
            handlerCount += 1
            handlerVaultId = vid
        }

        engine.setVaultRules(vaultId: vaultA, content: "*.pyc")
        try require(handlerCount == 1, "T-3: handler called \(handlerCount) times")
        try require(handlerVaultId == vaultA, "T-3: handler vaultId mismatch")
        try require(svc.lastIgnoreRulesChangedAt != nil, "T-3: lastIgnoreRulesChangedAt not set")
        print("  ✅ T-3: SyncService handler invoked (vaultId=\(vaultA))")
    }

    // ── T-4: 多 vault 隔离 + global fan-out ──
    do {
        var countA = 0
        var countB = 0
        let svcA = makeSyncService(vaultId: vaultA, root: tmpRoot)
        let svcB = makeSyncService(vaultId: vaultB, root: tmpRoot)
        svcA.ignoreRulesChangedHandler = { _ in countA += 1 }
        svcB.ignoreRulesChangedHandler = { _ in countB += 1 }

        // vault A 事件：A 命中，B 不命中
        engine.setVaultRules(vaultId: vaultA, content: "*.iso")
        try require(countA == 1 && countB == 0, "T-4: vault isolation failed (A=\(countA), B=\(countB))")

        // global 事件：A/B 均命中（AD-55 R-2② vaultId=nil 原样送达）
        engine.setGlobalPatterns(["*.global"])
        try require(countA == 2 && countB == 1, "T-4: global fan-out failed (A=\(countA), B=\(countB))")
        print("  ✅ T-4: multi-vault isolation + global fan-out (A=2, B=1)")
    }

    // ── T-5: 跨进程分布式通知同进程回环 + 载荷键最小化 ──
    do {
        var distCount = 0
        var distUserInfo: [AnyHashable: Any]?
        let distToken = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(IgnoreRuleEvent.distributedNotificationName),
            object: nil, queue: nil
        ) { note in
            distCount += 1
            distUserInfo = note.userInfo
        }
        defer { DistributedNotificationCenter.default().removeObserver(distToken) }

        // T-5a: global post（公开方法 postGlobalRulesChanged）
        VaultIgnoreManager.shared.postGlobalRulesChanged()
        // 分布式通知可能异步投递，轮询等待
        let deadline = Date().addingTimeInterval(3.0)
        while distCount == 0 && Date() < deadline {
            Thread.sleep(forTimeInterval: 0.02)
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        try require(distCount >= 1, "T-5a: distributed event not received within 3s")

        // 载荷键集合断言：仅允许 {vaultId?, scope, revision}，禁止 content/rules/patterns
        if let info = distUserInfo {
            let allowedKeys: Set<String> = [IgnoreRuleEvent.vaultIdKey, IgnoreRuleEvent.scopeKey, IgnoreRuleEvent.revisionKey]
            let actualKeys = Set(info.keys.compactMap { $0 as? String })
            let forbidden = actualKeys.subtracting(allowedKeys)
            try require(forbidden.isEmpty, "T-5: forbidden payload keys: \(forbidden)")
            try require(info[IgnoreRuleEvent.scopeKey] as? String == IgnoreRuleEvent.scopeGlobal, "T-5: scope mismatch")
            // revision 存在且为 TimeInterval
            try require(info[IgnoreRuleEvent.revisionKey] != nil, "T-5: revision key missing")
        } else {
            throw IgnoreRuleEventFailure("T-5: userInfo nil")
        }

        // T-5b: vault-scoped 直接 post（vaultId 以 String 解码）
        distCount = 0
        distUserInfo = nil
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name(IgnoreRuleEvent.distributedNotificationName),
            object: nil,
            userInfo: [
                IgnoreRuleEvent.vaultIdKey: vaultA,
                IgnoreRuleEvent.scopeKey: IgnoreRuleEvent.scopeVault,
                IgnoreRuleEvent.revisionKey: Date().timeIntervalSince1970
            ],
            deliverImmediately: true
        )
        let deadline2 = Date().addingTimeInterval(3.0)
        while distCount == 0 && Date() < deadline2 {
            Thread.sleep(forTimeInterval: 0.02)
            RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
        try require(distCount >= 1, "T-5b: vault-scoped distributed event not received")
        if let info = distUserInfo {
            try require(info[IgnoreRuleEvent.vaultIdKey] as? String == vaultA, "T-5b: vaultId decode mismatch")
        }
        print("  ✅ T-5: distributed notification same-process loopback (payload keys minimalized)")
    }

    // ── T-6: 免回声——非发射变体零 post + 引擎规则已更新 ──
    do {
        var procCount = 0
        let procToken = NotificationCenter.default.addObserver(forName: .ignoreRulesDidChange, object: nil, queue: nil) { _ in
            procCount += 1
        }
        defer { NotificationCenter.default.removeObserver(procToken) }

        var distCount = 0
        let distToken = DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name(IgnoreRuleEvent.distributedNotificationName),
            object: nil, queue: nil
        ) { _ in distCount += 1 }
        defer { DistributedNotificationCenter.default().removeObserver(distToken) }

        engine.applyVaultRulesNonEmitting(vaultId: vaultA, content: "*.silent")
        // 短暂等待确认无异步通知
        Thread.sleep(forTimeInterval: 0.2)
        RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.1))

        try require(procCount == 0, "T-6: non-emitting variant fired process-internal event (\(procCount))")
        try require(distCount == 0, "T-6: non-emitting variant fired distributed event (\(distCount))")
        let rules = engine.getVaultRules(vaultId: vaultA)
        try require(!rules.isEmpty, "T-6: engine rules not updated by non-emitting variant")
        try require(rules.contains { $0.pattern == "*.silent" }, "T-6: rule content not applied correctly")
        print("  ✅ T-6: non-emitting variant — zero posts + engine updated (ping-pong break)")
    }

    // ── T-7: 死锁回归——observer 回调内同步调引擎方法正常返回 ──
    do {
        var deadlockCheckPassed = false
        let token = NotificationCenter.default.addObserver(forName: .ignoreRulesDidChange, object: nil, queue: nil) { _ in
            // 若 post 在 NSLock 内，此回调同步调 lock-protected 方法将死锁
            _ = engine.shouldIgnore(path: "test/foo.pyc", name: "foo.pyc", isDirectory: false, vaultId: vaultA)
            _ = engine.getVaultRules(vaultId: vaultA)
            deadlockCheckPassed = true
        }
        defer { NotificationCenter.default.removeObserver(token) }

        engine.setVaultRules(vaultId: vaultA, content: "*.deadlock")
        try require(deadlockCheckPassed, "T-7: deadlock regression — observer callback blocked")
        print("  ✅ T-7: no deadlock — post outside NSLock (observer sync engine calls OK)")
    }

    // ── T-8: 连发不丢不并——5 次 setVaultRules → 事件==5 + handler==5 ──
    do {
        var eventCount = 0
        let token = NotificationCenter.default.addObserver(forName: .ignoreRulesDidChange, object: nil, queue: nil) { _ in
            eventCount += 1
        }
        defer { NotificationCenter.default.removeObserver(token) }

        var handlerCount = 0
        let svc = makeSyncService(vaultId: vaultA, root: tmpRoot)
        svc.ignoreRulesChangedHandler = { _ in handlerCount += 1 }

        for i in 0..<5 {
            engine.setVaultRules(vaultId: vaultA, content: "*.batch\(i)")
        }
        try require(eventCount == 5, "T-8: expected 5 events, got \(eventCount)")
        try require(handlerCount == 5, "T-8: expected 5 handler calls, got \(handlerCount)")
        print("  ✅ T-8: burst 5x → events=5, handler=5 (no loss, no merge)")
    }

    // ── T-9(静态): 禁碰白名单——D.2.1 资产文件不含本任务新符号 ──
    do {
        let testsDir = "Tests/CloudDriveCoreTests/Rules/IgnoreRuleChangeEventRegression.swift"
        let forbiddenFiles: [(String, String)] = [
            ("SyncOperationsWALQueue", "Sources/CloudDriveSync/Queue/SyncOperationsWALQueue.swift"),
            ("SyncService+Scheduling", "Sources/CloudDriveSync/SyncService+Scheduling.swift"),
            ("SyncService+WALExecution", "Sources/CloudDriveSync/SyncService+WALExecution.swift"),
            ("EncryptedVFSProvider", "Sources/CloudDriveVFS/Providers/EncryptedVFSProvider.swift"),
        ]
        let newSymbols = ["IgnoreRuleEvent", "applyLocalRulesEdit", "notifyIgnoreRulesChanged",
                          "ignoreRulesDidChange", "ignoreRulesChangedHandler", "reloadRulesFromDatabase"]
        for (label, relPath) in forbiddenFiles {
            let absPath = #file.replacingOccurrences(of: testsDir, with: relPath)
            guard let src = try? String(contentsOfFile: absPath, encoding: .utf8) else { throw IgnoreRuleEventFailure("DEF-154: 源码不可读 \(absPath)") }  // DEF-154
            for sym in newSymbols {
                try require(!src.contains(sym), "T-9: forbidden file \(label) contains new symbol \(sym)")
            }
        }
        // useSyncV2Scheduling 行零触碰（grep 命中且行内容未改）
        let syncServicePath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveSync/SyncService.swift")
        guard let svcSrc = try? String(contentsOfFile: syncServicePath, encoding: .utf8) else { throw IgnoreRuleEventFailure("DEF-154: 源码不可读 \(syncServicePath)") }  // DEF-154
        try require(svcSrc.contains("public var useSyncV2Scheduling: Bool = false"),
                    "T-9: useSyncV2Scheduling declaration changed")
        print("  ✅ T-9: forbidden files clean (D.2.1 assets untouched)")
    }

    // ── T-11(静态): app 层收口——applyLocalRulesEdit / postGlobalRulesChanged ──
    do {
        let testsDir = "Tests/CloudDriveCoreTests/Rules/IgnoreRuleChangeEventRegression.swift"
        let editVaultPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDrive/Features/Vaults/EditVaultSheet.swift")
        let ignoreSettingsPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDrive/Features/Settings/IgnoreSettingsView.swift")

        guard let editSrc = try? String(contentsOfFile: editVaultPath, encoding: .utf8) else { throw IgnoreRuleEventFailure("DEF-154: 源码不可读 \(editVaultPath)") }  // DEF-154
        guard let settingsSrc = try? String(contentsOfFile: ignoreSettingsPath, encoding: .utf8) else { throw IgnoreRuleEventFailure("DEF-154: 源码不可读 \(ignoreSettingsPath)") }  // DEF-154

        // EditVaultSheet: saveChanges 走 applyLocalRulesEdit
        try require(editSrc.contains("VaultIgnoreManager.shared.applyLocalRulesEdit"),
                    "T-11: EditVaultSheet missing applyLocalRulesEdit")
        // IgnoreSettingsView: saveVaultRules 走 applyLocalRulesEdit
        try require(settingsSrc.contains("VaultIgnoreManager.shared.applyLocalRulesEdit"),
                    "T-11: IgnoreSettingsView missing applyLocalRulesEdit")
        // IgnoreSettingsView: saveSettings 含 postGlobalRulesChanged
        try require(settingsSrc.contains("VaultIgnoreManager.shared.postGlobalRulesChanged"),
                    "T-11: IgnoreSettingsView missing postGlobalRulesChanged")
        // saveSettings 内 post 位于写盘之后（行序断言：outputData.write 先于 postGlobalRulesChanged）
        if let writeIdx = settingsSrc.range(of: "outputData.write(to: settingsFile"),
           let postIdx = settingsSrc.range(of: "postGlobalRulesChanged") {
            try require(writeIdx.lowerBound < postIdx.lowerBound,
                        "T-11: postGlobalRulesChanged not after settings.json write")
        } else {
            throw IgnoreRuleEventFailure("T-11: cannot locate write/post anchors for order check")
        }
        print("  ✅ T-11: app layer routed to applyLocalRulesEdit / postGlobalRulesChanged (write-before-post)")
    }

    // ── T-12(静态): appex 接线——FileProviderExtension observer + removeObserver ──
    do {
        let testsDir = "Tests/CloudDriveCoreTests/Rules/IgnoreRuleChangeEventRegression.swift"
        let fpPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveFileProvider/FileProviderExtension.swift")
        guard let src = try? String(contentsOfFile: fpPath, encoding: .utf8) else { throw IgnoreRuleEventFailure("DEF-154: 源码不可读 \(fpPath)") }  // DEF-154

        // observer 注册
        try require(src.contains("IgnoreRuleEvent.distributedNotificationName"),
                    "T-12: FileProviderExtension missing distributed notification name")
        try require(src.contains("ignoreRulesObserver = center.addObserver"),
                    "T-12: FileProviderExtension missing ignoreRulesObserver registration")
        // handler
        try require(src.contains("handleIgnoreRulesChanged"),
                    "T-12: FileProviderExtension missing handleIgnoreRulesChanged handler")
        // invalidate 移除
        try require(src.contains("if let ignoreRulesObserver { DistributedNotificationCenter.default().removeObserver"),
                    "T-12: FileProviderExtension missing removeObserver in invalidate")
        print("  ✅ T-12: appex wired (observer + handler + removeObserver)")
    }

    print("✅ IgnoreRuleChangeEventRegression: T-1~T-12 all passed")
}
