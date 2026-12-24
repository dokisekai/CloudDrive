//
//  ResumeAtomicityGuardRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-094 + DEF-101（清洗棒3同址合并棒）——resume 路径原子性 + 线程模型族回归。
//
//  spec §4.1 原子性对齐：.nosync 恢复段（stage+commitGeneration+enqueuePersistent）整段包入
//  withJournalCommit 租约；CustomAction resumeSync 裸 commitGeneration 纳入同一租约。
//
//  断言：
//    T-RAG-1  ModifyItem .nosync 恢复段 withJournalCommit 覆盖 commitGeneration+enqueuePersistent（DEF-094/101 同址）
//    T-RAG-2  ModifyItem .nosync 恢复段 catch 清理 staged payload（DEF-094 入队失败防孤儿）
//    T-RAG-3  CustomAction performResumeSync commitGeneration 在 withJournalCommit 内（DEF-101 CustomAction 半）
//    T-RAG-4  withJournalCommit reentrant：内嵌 enqueuePersistent 不 deadlock + journalFaultInjector 失败传播
//    T-RAG-5  staged 清理安全：commitGeneration 搬移后删 staged 不毁 content-addressed 副本（WAL worker 数据源完好）
//

import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDrivePersistence
@testable import CloudDriveSync

private enum ResumeAtomicityGuardFailure: Error, CustomStringConvertible {
    case assertion(String)
    case crash
    var description: String {
        switch self {
        case .assertion(let m): return m
        case .crash: return "injected crash"
        }
    }
}

/// DEF-094+101 回归入口（不注册 main.swift，由编排者统一插行）。
/// 断言 resume 路径 journal 租约覆盖 + 入队失败 staged 清理。
func runResumeAtomicityGuardRegressionTests() throws {
    var checks = 0
    func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw ResumeAtomicityGuardFailure.assertion(message) }
        checks += 1
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🗂  Running Resume Atomicity Guard Regressions (DEF-094+101)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    let projectRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent()   // CloudDriveCoreTests/
        .deletingLastPathComponent()   // Tests/
        .deletingLastPathComponent()   // project root

    // ─────────────────────────────────────────────────────────────
    // T-RAG-1 (static): ModifyItem .nosync 恢复段 withJournalCommit 覆盖
    // DEF-094/101 同址修复：commitGeneration+enqueuePersistent 包入 withJournalCommit 租约。
    // ─────────────────────────────────────────────────────────────
    do {
        let srcURL = projectRoot
            .appendingPathComponent("Sources")
            .appendingPathComponent("CloudDriveFileProvider")
            .appendingPathComponent("Operations")
            .appendingPathComponent("FileProviderExtension+ModifyItem.swift")
        let src = (try? String(contentsOf: srcURL, encoding: .utf8)) ?? ""
        try require(!src.isEmpty, "T-RAG-1: 无法读取 ModifyItem.swift（路径 \(srcURL.path)）")

        // 提取 "Renamed away from .nosync" 恢复分支（到 "Signal enumerators" 标记）
        guard let resumeRange = src.range(of: "Renamed away from .nosync") else {
            throw ResumeAtomicityGuardFailure.assertion("T-RAG-1: 未找到 'Renamed away from .nosync' 分支")
        }
        let afterResume = String(src[resumeRange.lowerBound...])
        let endMarker = afterResume.range(of: "Signal enumerators")
        let resumeBody = endMarker.map { String(afterResume[..<($0.lowerBound)]) } ?? String(afterResume.prefix(2000))

        try require(resumeBody.contains("withJournalCommit"),
                    "T-RAG-1①: .nosync 恢复段应含 withJournalCommit（DEF-094/101 租约覆盖）")
        try require(resumeBody.contains("commitGeneration"),
                    "T-RAG-1②: .nosync 恢复段应含 commitGeneration")
        try require(resumeBody.contains("enqueuePersistent"),
                    "T-RAG-1③: .nosync 恢复段应含 enqueuePersistent")
        // withJournalCommit 应出现在 commitGeneration 之前（租约包裹，非裸调用）
        // 假阳性修正（编排者 2026-12-10）：原 range(of:"withJournalCommit"/"commitGeneration")
        // 命中 :22-23 注释文本（「整段包入 withJournalCommit 租约」「stage+commitGeneration+…」），
        // 注释序 ≠ 代码序致误判。改用调用形态锚（带花括号/参数列表）锁定真实调用点。
        if let leaseRange = resumeBody.range(of: "withJournalCommit {"),
           let commitRange = resumeBody.range(of: "commitGeneration(payloadURL") {
            try require(leaseRange.lowerBound < commitRange.lowerBound,
                        "T-RAG-1④: withJournalCommit 应在 commitGeneration 之前（租约包裹，非裸调用）")
        } else {
            throw ResumeAtomicityGuardFailure.assertion("T-RAG-1④: 无法定位 withJournalCommit{/commitGeneration(payloadURL 顺序")
        }

        print("✅ [RAG] T-RAG-1 ModifyItem .nosync 恢复段 withJournalCommit 覆盖 commitGeneration+enqueuePersistent")
    }

    // ─────────────────────────────────────────────────────────────
    // T-RAG-2 (static): ModifyItem .nosync 恢复段 catch 清理 staged payload
    // DEF-094: 入队失败 catch 块 removeItem(at: staged) 防孤儿。
    // ─────────────────────────────────────────────────────────────
    do {
        let srcURL = projectRoot
            .appendingPathComponent("Sources")
            .appendingPathComponent("CloudDriveFileProvider")
            .appendingPathComponent("Operations")
            .appendingPathComponent("FileProviderExtension+ModifyItem.swift")
        let src = (try? String(contentsOf: srcURL, encoding: .utf8)) ?? ""
        guard let resumeRange = src.range(of: "Renamed away from .nosync") else {
            throw ResumeAtomicityGuardFailure.assertion("T-RAG-2: 未找到恢复分支")
        }
        let afterResume = String(src[resumeRange.lowerBound...])
        let endMarker = afterResume.range(of: "Signal enumerators")
        let resumeBody = endMarker.map { String(afterResume[..<($0.lowerBound)]) } ?? String(afterResume.prefix(2000))

        try require(resumeBody.contains("catch"),
                    "T-RAG-2①: .nosync 恢复段应含 catch 块（入队失败清理路径）")
        try require(resumeBody.contains("removeItem(at: staged)"),
                    "T-RAG-2②: .nosync 恢复段应含 removeItem(at: staged)（DEF-094 孤儿清理）")
        // catch 应出现在 enqueuePersistent 之后（失败后清理）
        if let enqueueRange = resumeBody.range(of: "enqueuePersistent"),
           let catchRange = resumeBody.range(of: "catch") {
            try require(catchRange.lowerBound > enqueueRange.lowerBound,
                        "T-RAG-2③: catch 应在 enqueuePersistent 之后（入队失败后清理 staged）")
        }

        print("✅ [RAG] T-RAG-2 ModifyItem .nosync 恢复段 catch 清理 staged payload")
    }

    // ─────────────────────────────────────────────────────────────
    // T-RAG-3 (static): CustomAction performResumeSync commitGeneration 在 withJournalCommit 内
    // DEF-101 CustomAction 半：裸 commitGeneration 纳入租约（ModifyItem 半由 DEF-094 同址覆盖）。
    // ─────────────────────────────────────────────────────────────
    do {
        let srcURL = projectRoot
            .appendingPathComponent("Sources")
            .appendingPathComponent("CloudDriveFileProvider")
            .appendingPathComponent("Operations")
            .appendingPathComponent("FileProviderExtension+CustomAction.swift")
        let src = (try? String(contentsOf: srcURL, encoding: .utf8)) ?? ""
        try require(!src.isEmpty, "T-RAG-3: 无法读取 CustomAction.swift（路径 \(srcURL.path)）")

        guard let resumeRange = src.range(of: "func performResumeSync") else {
            throw ResumeAtomicityGuardFailure.assertion("T-RAG-3: 未找到 func performResumeSync")
        }
        let afterResume = String(src[resumeRange.lowerBound...])
        let endMarker = afterResume.range(of: "// MARK: - 7.")
        let resumeBody = endMarker.map { String(afterResume[..<($0.lowerBound)]) } ?? afterResume

        try require(resumeBody.contains("withJournalCommit"),
                    "T-RAG-3①: performResumeSync 应含 withJournalCommit（DEF-101 租约覆盖）")
        try require(resumeBody.contains("commitGeneration"),
                    "T-RAG-3②: performResumeSync 应含 commitGeneration")
        if let leaseRange = resumeBody.range(of: "withJournalCommit {"),
           let commitRange = resumeBody.range(of: "commitGeneration(payloadURL") {
            try require(leaseRange.lowerBound < commitRange.lowerBound,
                        "T-RAG-3③: withJournalCommit 应在 commitGeneration 之前（租约包裹，非裸调用）")
        } else {
            throw ResumeAtomicityGuardFailure.assertion("T-RAG-3③: 无法定位 withJournalCommit{/commitGeneration(payloadURL 顺序")
        }

        print("✅ [RAG] T-RAG-3 CustomAction performResumeSync commitGeneration 在 withJournalCommit 内")
    }

    // ─────────────────────────────────────────────────────────────
    // T-RAG-4 (behavioral): withJournalCommit reentrant + journalFaultInjector 失败传播
    // DEF-101 机理验证：外层 withJournalCommit 持有 SyncFileLease 时，内嵌 enqueuePersistent 的
    // withJournalCommit 经 threadDictionary reentrant 跳过重复获取（不 deadlock）；
    // journalFaultInjector 在 reentrant lease 内注入失败，错误正确传播出外层。
    // ─────────────────────────────────────────────────────────────
    do {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("rag094-t4-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: root) }

        func makeService(_ name: String) -> SyncService {
            SyncService(
                vaultId: nil,
                metadataStore: SyncMetadataStore(
                    metadataURL: root.appendingPathComponent(name).appendingPathComponent("metadata.db")),
                queue: OfflineSyncQueue(
                    queueURL: root.appendingPathComponent(name).appendingPathComponent("queue.db")),
                automaticallyProcessesQueue: false,
                notifiesFileProvider: false)
        }

        // T-RAG-4a 正锚：reentrant 不 deadlock + 成功入队
        let svcA = makeService("t4a-clean")
        try svcA.metadataStore.updateMetadataPersistent(
            FileMetadata(fileId: "/rag", name: "rag.txt", parentId: "ROOT",
                         isDirectory: false, syncStatus: .pendingUpload,
                         localPath: nil, remotePath: "/rag.txt"))
        try svcA.withJournalCommit {
            // enqueuePersistent 内部 withJournalCommit reentrant（threadDictionary 命中→直接执行 action）
            try svcA.enqueuePersistent(.upload(fileId: "/rag", localPath: "/tmp/rag.bin", remotePath: "/rag.txt"))
        }
        try require(svcA.queue.getCount() == 1,
                    "T-RAG-4a: withJournalCommit{enqueuePersistent} reentrant 成功入队（实际 \(svcA.queue.getCount())）")

        // T-RAG-4b 负锚：journalFaultInjector 注入失败 → 错误传播出外层 withJournalCommit
        let svcB = makeService("t4b-fault")
        try svcB.metadataStore.updateMetadataPersistent(
            FileMetadata(fileId: "/rag", name: "rag.txt", parentId: "ROOT",
                         isDirectory: false, syncStatus: .pendingUpload,
                         localPath: nil, remotePath: "/rag.txt"))
        svcB.journalFaultInjector = { if $0 == .enqueueMetadataWritten { throw ResumeAtomicityGuardFailure.crash } }
        var didThrow = false
        do {
            try svcB.withJournalCommit {
                try svcB.enqueuePersistent(.upload(fileId: "/rag", localPath: "/tmp/rag.bin", remotePath: "/rag.txt"))
            }
        } catch { didThrow = true }
        try require(didThrow, "T-RAG-4b: journalFaultInjector 注入失败应传播出 withJournalCommit（reentrant lease 内）")

        print("✅ [RAG] T-RAG-4 withJournalCommit reentrant 不 deadlock + journalFaultInjector 失败传播")
    }

    // ─────────────────────────────────────────────────────────────
    // T-RAG-5 (behavioral): staged 清理安全——删 staged 不毁 content-addressed 副本
    // DEF-094 安全性核心断言：commitGeneration 后 relocate 将 payload copy 至 Payloads/<vaultId>/<sha256>
    // （不删源 D-1）。catch 清理 removeItem(at: staged) 仅删 pending_uploads 源，content-addressed 副本
    // （WAL worker 经 item_generations.payload_path 取数）不受影响。
    // ─────────────────────────────────────────────────────────────
    do {
        let tmpRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("rag094-t5-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpRoot) }

        let dbURL = tmpRoot.appendingPathComponent("sync_v2.db")
        let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
        try SyncDatabaseSchema.ensure(on: connection)
        defer { connection.close() }

        let vaultId = "rag094-\(UUID().uuidString.prefix(8))"
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultId)

        // 创建 staged payload（模拟 PendingContentStager 产物：pending_uploads/<UUID>）
        let staged = tmpRoot.appendingPathComponent("staged-\(UUID().uuidString).bin")
        let payloadBytes = Data("DEF-094 staged cleanup 安全性测试 payload".utf8)
        try payloadBytes.write(to: staged)

        // commitGeneration：四写事务 + best-effort relocate（copy 至 content-addressed，不删源 D-1）
        let receipt = try committer.commitGeneration(
            payloadURL: staged, objectId: "rag-obj", parentId: nil,
            name: "rag.log", isDirectory: false, remotePath: "/rag.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        try require(!receipt.generationId.isEmpty,
                    "T-RAG-5a: commitGeneration 回执 generationId 非空（DB 事务已提交）")

        // 计算预期 content-addressed 路径（payloadPath 公开 API；sha256 与 committer 内部 resolveSha256 同算法）
        let sha = SHA256.hash(data: payloadBytes).map { String(format: "%02x", $0) }.joined()
        let contentAddressed = SyncGenerationCommitter.payloadPath(forSha: sha, vaultId: vaultId)
        try require(FileManager.default.fileExists(atPath: contentAddressed),
                    "T-RAG-5b: commitGeneration 后 content-addressed 副本应存在（relocate 成功）")
        try require(FileManager.default.fileExists(atPath: staged.path),
                    "T-RAG-5c: staged(pending_uploads) 源文件仍存在（relocate 不删源 D-1）")

        // 模拟 DEF-094 catch 清理：入队失败 → try? removeItem(at: staged)
        try? FileManager.default.removeItem(at: staged)
        try require(!FileManager.default.fileExists(atPath: staged.path),
                    "T-RAG-5d: catch 清理后 staged 已删除")
        // 核心安全断言：content-addressed 副本不受 staged 清理影响（WAL worker 经 payload_path 取副本）
        try require(FileManager.default.fileExists(atPath: contentAddressed),
                    "T-RAG-5e: 删 staged 后 content-addressed 副本仍存在（清理安全，不毁 WAL worker 数据源）")

        print("✅ [RAG] T-RAG-5 staged 清理安全：删 staged 不毁 content-addressed 副本（WAL worker 数据源完好）")
    }

    print("\n  ✅ [RAG] DEF-094+101 resume 原子性守卫回归完成（\(checks) 断言）")
}
