//
//  IgnoreRulesReloadRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-180「.vaultignore 保存后引擎重载缺口」回归测试套件
//
//  缺口背景：VaultIgnoreManager.saveIgnoreRules 走 vfs.uploadFile(ROOT) 直写路径，
//  原不经 D.6.1.1 事件通道（notifyIgnoreRulesChanged）→ FP 入队闸门（D.6.5 三门）
//  与 WAL 重评估（D.6.1.2）以陈旧规则评估直至他事件触发或进程重启。
//
//  修法（对齐 FPExt:283-290 vault/global 双分支先例）：
//  ① 回灌用非发射变体 applyVaultRulesNonEmitting（emitting:false，与 DEF-179 global
//    分支 emitting:false 同族语义）防双触发；
//  ② 保存成功后显式 notifyIgnoreRulesChanged 为唯一触发点。
//
//  断言：
//  - T-1: 保存前引擎规则集为空（隔离干净）
//  - T-2: 保存后引擎规则集已刷新（getVaultRules 计数==2，规则内容即时生效）— 核心
//  - T-3: 保存后新规则即时命中闸门（shouldIgnore build/ 目录规则生效）
//  - T-4: 保存后新规则即时命中闸门（shouldIgnore *.special 通配规则生效）
//  - T-5: vfs.uploadFile(ROOT) 直写路径内容正确（桩回读）
//  - T-6: notifyIgnoreRulesChanged 恰触发 1 次（非发射回灌+显式 notify，防双触发；
//         对照 emitting+显式 notify 双触发==2，实证 emitting:false 断裂必要性）
//
//  注：本套件不注册进 main.swift（DEF-180 预留接线点，由后续质量链决定注册时机）。
//

import Foundation
import CloudDriveContracts
import CloudDriveVFS
import CloudDriveSync
import CloudDriveSupport

private struct IgnoreRulesReloadFailure: Error, CustomStringConvertible {
    let description: String
    init(_ m: String) { self.description = m }
}

/// DEF-180 回归入口（由 main.swift 注册块调用——本任务不注册，预留接线点）。
public func runIgnoreRulesReloadRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw IgnoreRulesReloadFailure(description) }
        checks += 1
        print("  ✅ [IgnoreRulesReload] PASSED: \(description)")
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🗂  Running Ignore-Rules Reload Regressions (DEF-180)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    let prefix = "def180-\(UUID().uuidString)"
    let vaultId = "\(prefix)-vault"
    let engine = IgnoreRuleEngine.shared

    // 隔离：清空该 vault 既有规则（非发射变体零 post，零污染后续测试）
    engine.applyVaultRulesNonEmitting(vaultId: vaultId, content: "")
    defer { engine.applyVaultRulesNonEmitting(vaultId: vaultId, content: "") }

    // 预注册 SyncManager.forVault 实例并装计数 handler：
    // saveIgnoreRules 内部经此注册表稳定实例显式 notifyIgnoreRulesChanged，
    // 故测试侧须先 prime 同一实例方能观测 handler 触发计数。
    let mgr = SyncManager.forVault(vaultId)
    var notifyCount = 0
    mgr.ignoreRulesChangedHandler = { _ in notifyCount += 1 }
    // vault 目录清理（SyncManager.forVault + VFSDatabase 各开一 db 于 vaultDirectory 下）
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vaultId)) }

    // 内存型 VFS delegate 桩：记录 uploadFile(ROOT) 直写内容
    let stub = DEF180StubVFS()

    // T-1：保存前引擎规则集为空（隔离干净）
    try expect(engine.getVaultRules(vaultId: vaultId).isEmpty,
               "T-1: 保存前引擎规则集为空（实测 \(engine.getVaultRules(vaultId: vaultId).count) 条）")
    try expect(notifyCount == 0, "T-1b: 保存前 notify 计数==0")

    // 执行保存（build/ 目录规则 + *.special 通配规则）
    let content = "build/\n*.special"
    try await VaultIgnoreManager.shared.saveIgnoreRules(vaultId: vaultId, vfs: stub, content: content)

    // T-2：保存后引擎规则集已刷新（核心断言——DEF-180 引擎重载缺口闭合）
    let rules = engine.getVaultRules(vaultId: vaultId)
    try expect(rules.count == 2,
               "T-2: 保存后引擎规则集已刷新（2 条规则即时生效，实测 \(rules.count)）")

    // T-3：保存后新规则即时命中闸门（build/ 目录规则）
    try expect(engine.shouldIgnore(path: "build/x.o", name: "x.o", isDirectory: false, vaultId: vaultId),
               "T-3: 保存后 build/ 目录规则即时命中闸门")

    // T-4：保存后新规则即时命中闸门（*.special 通配规则）
    try expect(engine.shouldIgnore(path: "foo.special", name: "foo.special", isDirectory: false, vaultId: vaultId),
               "T-4: 保存后 *.special 通配规则即时命中闸门")

    // T-5：vfs.uploadFile(ROOT) 直写路径内容正确（桩回读）
    try expect(stub.uploadedContent == content,
               "T-5: vfs.uploadFile(ROOT) 直写内容正确（实测 \(stub.uploadedContent ?? "nil")）")

    // T-6：notifyIgnoreRulesChanged 恰触发 1 次（非发射回灌+显式 notify，防双触发）
    // 对照：若误用发射变体 setVaultRules（post 事件→SyncService 观察者触发 1 次）+ 显式 notify（1 次）= 2。
    try expect(notifyCount == 1,
               "T-6: notifyIgnoreRulesChanged 恰触发 1 次（非发射回灌+显式 notify 防双触发，实测 \(notifyCount)）")

    print("  ℹ️ [IgnoreRulesReload] \(checks) checks passed")
}

/// 内存型 VaultIgnoreVFSDelegate 桩：仅记录 uploadFile 直写内容，list/download 空实现。
private final class DEF180StubVFS: VaultIgnoreVFSDelegate, @unchecked Sendable {
    var uploadedContent: String?

    func listDirectoryFromWebDAVAsync(directoryId: String) async throws -> [VirtualFileItem] { [] }

    func downloadConflictContent(fileId: String, remotePath: String, to destinationURL: URL) async throws -> String? { nil }

    func uploadFile(localURL: URL, name: String, parentId: String) async throws -> VirtualFileItem {
        uploadedContent = try? String(contentsOf: localURL, encoding: .utf8)
        return VirtualFileItem(
            id: "def180-stub-\(name)", name: name, isDirectory: false,
            size: Int64((uploadedContent ?? "").utf8.count), modifiedAt: Date(), parentId: parentId)
    }
}
