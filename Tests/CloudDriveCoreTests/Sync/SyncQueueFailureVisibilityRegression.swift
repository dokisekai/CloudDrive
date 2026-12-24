//
//  SyncQueueFailureVisibilityRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-087 + DEF-088（合并棒·标准·fail-open 吞错族，OfflineSyncQueue 同域）——
//  同步入队失败可见性 + DELETE 静默吞删败 回归。
//
//  DEF-087：SyncService.addToSyncQueue（SyncService+Enqueue.swift）原 `do/catch` 吞掉
//  enqueuePersistent 持久化失败仅记日志返回 Void（危害弱于 DEF-033 幻影 return 但同违
//  sync-spec §1.2 先落盘原则的「失败可见」）。修法：改 throws 向上传播，调用方感知。
//
//  DEF-088：OfflineSyncQueue+Enqueue.swift 两处 DELETE（removePendingUploads/removeItemsForFile）
//  `_ = stmt.step()` 未检查 SQLITE_DONE 静默吞删败；并删除 DEF-033 9 行删除后残留的未用
//  import CloudDriveSupport（Logger.shared 唯一消费者已删）。
//
//  断言（静态源码核验，DEF-033/DEF-086 套件同范式）：
//    T-1  SyncService.addToSyncQueue 签名为 throws（失败向上传播，不再返回 Void 吞错）。
//    T-2  addToSyncQueue 函数体内不再含旧吞错模式（do/catch + Logger.shared.error）。
//    T-3  SyncManager.addToSyncQueue 同步改 throws 并以 try 转发。
//    T-4  main.swift 测试调用点已补 try（do/catch 就位）。
//    T-5  OfflineSyncQueue+Enqueue.swift 不再 import CloudDriveSupport（未用残留已删）。
//    T-6  removePendingUploads 以 guard delStmt.step() == SQLITE_DONE 检查返回码（不再 _ = 静默）。
//    T-7  removeItemsForFile 以 guard stmt.step() == SQLITE_DONE 检查返回码（不再 _ = 静默）。
//    T-8  负向防恒真：两处 guard ... == SQLITE_DONE else { throw SyncError.operationFailed } 在位
//         （learnings #106/#62：断言承重修复而非恒真——旧 `_ = .step()` 模式应已不存在于目标函数）。
//

import Foundation

private enum SyncQueueFailureVisibilityFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String {
        switch self {
        case .assertion(let m): return m
        }
    }
}

/// DEF-087 + DEF-088 回归入口（不注册 main.swift，由编排者统一插行）。
/// 断言入队失败可见性（throws 传播）+ DELETE 返回码检查 + 未用 import 清理。
func runSyncQueueFailureVisibilityRegressionTests() throws {
    var checks = 0
    func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw SyncQueueFailureVisibilityFailure.assertion(message) }
        checks += 1
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🛡  Running SyncQueue Failure Visibility Regressions (DEF-087 + DEF-088)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    let projectRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent()   // CloudDriveCoreTests/
        .deletingLastPathComponent()   // Tests/
        .deletingLastPathComponent()   // project root

    func readSource(_ relativePath: String) throws -> String {
        let url = projectRoot.appendingPathComponent(relativePath)
        let src = (try? String(contentsOf: url, encoding: .utf8)) ?? ""
        try require(!src.isEmpty, "无法读取源文件：\(relativePath)（路径 \(url.path)）")
        return src
    }

    // ─────────────────────────────────────────────────────────────
    // DEF-087：addToSyncQueue 失败可见（throws 传播）
    // ─────────────────────────────────────────────────────────────
    let enqueueSrc = try readSource("Sources/CloudDriveSync/SyncService+Enqueue.swift")

    // 截取 addToSyncQueue 函数体（从 func 声明到下一个 func/enqueuePersistent）
    guard let fnRange = enqueueSrc.range(of: "public func addToSyncQueue") else {
        throw SyncQueueFailureVisibilityFailure.assertion("T-1: 未找到 SyncService.addToSyncQueue 声明")
    }
    let nextFnAnchor = enqueueSrc.range(of: "public func enqueuePersistent", range: fnRange.upperBound..<enqueueSrc.endIndex)
    let addToSyncBody = nextFnAnchor.map { String(enqueueSrc[fnRange.lowerBound..<$0.lowerBound]) }
        ?? String(enqueueSrc[fnRange.lowerBound...])

    // T-1：签名含 throws（失败向上传播，不再返回 Void 吞错）
    try require(addToSyncBody.contains("func addToSyncQueue(_ operation: SyncOperation) throws"),
                "T-1: SyncService.addToSyncQueue 签名应为 `throws`（DEF-087 失败可见）")

    // T-2：旧吞错模式应已移除——不再含 do/catch + Logger.shared.error
    try require(!addToSyncBody.contains("do { try enqueuePersistent(operation) }"),
                "T-2a: addToSyncQueue 不应再含旧 `do { try enqueuePersistent }` 吞错块")
    try require(!addToSyncBody.contains("Logger.shared.error"),
                "T-2b: addToSyncQueue 不应再含 `Logger.shared.error` 吞错日志（已改 throws 传播）")

    // T-3：SyncManager.addToSyncQueue 同步改 throws + try 转发
    let managerSrc = try readSource("Sources/CloudDriveSync/SyncManager.swift")
    guard let mgrRange = managerSrc.range(of: "public func addToSyncQueue") else {
        throw SyncQueueFailureVisibilityFailure.assertion("T-3: 未找到 SyncManager.addToSyncQueue 声明")
    }
    let mgrNext = managerSrc.range(of: "public func enqueuePersistent", range: mgrRange.upperBound..<managerSrc.endIndex)
    let mgrBody = mgrNext.map { String(managerSrc[mgrRange.lowerBound..<$0.lowerBound]) }
        ?? String(managerSrc[mgrRange.lowerBound...])
    try require(mgrBody.contains("func addToSyncQueue(_ operation: SyncOperation) throws"),
                "T-3a: SyncManager.addToSyncQueue 签名应为 `throws`（与 SyncService 同步）")
    try require(mgrBody.contains("try service.addToSyncQueue(operation)"),
                "T-3b: SyncManager.addToSyncQueue 应以 `try service.addToSyncQueue(operation)` 转发（不吞错）")

    // T-4：main.swift 测试调用点已补 try
    let mainSrc = try readSource("Tests/CloudDriveCoreTests/Smoke/CacheAndRulesSmoke.swift")
    try require(mainSrc.contains("try sync.addToSyncQueue("),
                "T-4: main.swift 测试调用点应已补 `try sync.addToSyncQueue(`（适配 throws）")
    try require(!mainSrc.contains("sync.addToSyncQueue(.upload") || mainSrc.contains("try sync.addToSyncQueue(.upload"),
                "T-4b: main.swift 不应存在无 try 的 addToSyncQueue 调用（编译会报错，双重核验）")

    print("✅ [FV] DEF-087：addToSyncQueue 改 throws 传播 + 调用方适配（T-1~T-4）")

    // ─────────────────────────────────────────────────────────────
    // DEF-088：DELETE 返回码检查 + 未用 import 清理
    // ─────────────────────────────────────────────────────────────
    let queueEnqueueSrc = try readSource("Sources/CloudDriveSync/Queue/OfflineSyncQueue+Enqueue.swift")

    // T-5：不再 import CloudDriveSupport（DEF-033 9 行删除后残留已清理）
    // import 行精确匹配（避免误命中注释里的 CloudDriveSupport 字样——注释以 // 开头）
    let importLines = queueEnqueueSrc
        .split(separator: "\n", omittingEmptySubsequences: false)
        .filter { $0.hasPrefix("import ") }
    try require(!importLines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "import CloudDriveSupport" }),
                "T-5: OfflineSyncQueue+Enqueue.swift 不应再 import CloudDriveSupport（DEF-088 未用残留已删）")
    // 确认核心 import 仍在（防止误删整块）
    try require(importLines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "import CloudDriveContracts" }),
                "T-5b: import CloudDriveContracts 仍在位（未误删核心依赖）")
    try require(importLines.contains(where: { $0.trimmingCharacters(in: .whitespaces) == "import CloudDrivePersistence" }),
                "T-5c: import CloudDrivePersistence 仍在位（SQLiteStatement 依赖）")

    // 截取 removePendingUploads 函数体
    guard let rmPendRange = queueEnqueueSrc.range(of: "public func removePendingUploads") else {
        throw SyncQueueFailureVisibilityFailure.assertion("T-6: 未找到 removePendingUploads 声明")
    }
    let rmPendNext = queueEnqueueSrc.range(of: "public func removeItemsForFile", range: rmPendRange.upperBound..<queueEnqueueSrc.endIndex)
    let rmPendBody = rmPendNext.map { String(queueEnqueueSrc[rmPendRange.lowerBound..<$0.lowerBound]) }
        ?? String(queueEnqueueSrc[rmPendRange.lowerBound...])

    // T-6：removePendingUploads 以 guard delStmt.step() == SQLITE_DONE 检查
    try require(rmPendBody.contains("guard delStmt.step() == SQLiteStatement.doneCode else"),
                "T-6a: removePendingUploads 应含 `guard delStmt.step() == SQLiteStatement.doneCode else`（检查 DELETE 返回码）")
    // T-6b 假阳性修正（编排者 2026-12-10）：实现 :80 注释「不再 `_ = delStmt.step()` 静默吞删败」
    // 含目标子串致全串 contains 误命中。剥注释行后判定（行级 trim 后非 // 开头）。
    let rmPendCodeOnly = rmPendBody.components(separatedBy: "\n")
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
    try require(!rmPendCodeOnly.contains("_ = delStmt.step()"),
                "T-6b: removePendingUploads 不应再含 `_ = delStmt.step()`（旧静默吞删败模式，注释行已剥离）")

    // 截取 removeItemsForFile 函数体
    guard let rmItemsRange = queueEnqueueSrc.range(of: "public func removeItemsForFile") else {
        throw SyncQueueFailureVisibilityFailure.assertion("T-7: 未找到 removeItemsForFile 声明")
    }
    let rmItemsNext = queueEnqueueSrc.range(of: "public func hasPendingOperation", range: rmItemsRange.upperBound..<queueEnqueueSrc.endIndex)
    let rmItemsBody = rmItemsNext.map { String(queueEnqueueSrc[rmItemsRange.lowerBound..<$0.lowerBound]) }
        ?? String(queueEnqueueSrc[rmItemsRange.lowerBound...])

    // T-7：removeItemsForFile 以 guard stmt.step() == SQLITE_DONE 检查
    try require(rmItemsBody.contains("guard stmt.step() == SQLiteStatement.doneCode else"),
                "T-7a: removeItemsForFile 应含 `guard stmt.step() == SQLiteStatement.doneCode else`（检查 DELETE 返回码）")
    // T-7 假阳性修正（编排者 2026-12-10）：同 T-6b，实现注释含 `_ = stmt.step()` 文本，剥注释行判定。
    let rmItemsCodeOnly = rmItemsBody.components(separatedBy: "\n")
        .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
        .joined(separator: "\n")
    try require(!rmItemsCodeOnly.contains("_ = stmt.step()"),
                "T-7b: removeItemsForFile 不应再含 `_ = stmt.step()`（旧静默吞删败模式）")

    // T-8：负向防恒真——两处 else 分支均 throw SyncError.operationFailed（承重修复而非空 guard）
    try require(rmPendBody.contains("throw SyncError.operationFailed") && rmPendBody.contains("SQLiteStatement.doneCode"),
                "T-8a: removePendingUploads guard else 分支应 throw SyncError.operationFailed（非恒真空 guard）")
    try require(rmItemsBody.contains("throw SyncError.operationFailed") && rmItemsBody.contains("SQLiteStatement.doneCode"),
                "T-8b: removeItemsForFile guard else 分支应 throw SyncError.operationFailed（非恒真空 guard）")

    print("✅ [FV] DEF-088：DELETE 返回码检查 + 未用 import 清理（T-5~T-8）")

    print("\n  ✅ [FV] DEF-087 + DEF-088 同步队列失败可见性回归完成（\(checks) 断言）")
}
