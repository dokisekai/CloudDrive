import Foundation
@testable import CloudDriveSync
import CloudDriveContracts

// DEF-093: performResumeSync 元数据裸写改包事务。
// 修复方案 A：删裸写 updateMetadataPersistent + enqueuePersistent 两步，复用 acceptSavePersistent 单一原子事务。
// 验收=「入队失败不留悬空 localPath」。测试点 T-1~T-7（分析 §7），journalFaultInjector 注入入队中途失败。

private enum ResumeSyncAtomicityFailure: Error { case assertion(String), crash }

func runResumeSyncAtomicityRegressionTests() throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("d093-resume-sync-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }

    func service(_ name: String) -> SyncService {
        SyncService(
            metadataStore: SyncMetadataStore(
                metadataURL: root.appendingPathComponent(name).appendingPathComponent("metadata.db")),
            queue: OfflineSyncQueue(
                queueURL: root.appendingPathComponent(name).appendingPathComponent("queue.db")),
            automaticallyProcessesQueue: false,
            notifiesFileProvider: false)
    }
    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw ResumeSyncAtomicityFailure.assertion(message) }
    }

    let baselineMeta = { (fileId: String, name: String, remotePath: String) in
        FileMetadata(fileId: fileId, name: name, parentId: "ROOT",
                     isDirectory: false, syncStatus: .pendingUpload,
                     localPath: nil, remotePath: remotePath)
    }

    // ── T-1 正锚：acceptSavePersistent 成功路径（模拟 performResumeSync 的 .upload 分支）──
    // 修复后 performResumeSync 调用 acceptSavePersistent(metadata: meta, operation: .upload)。
    // 成功 → sync_metadata.localPath == staged 且 sync_queue 含对应任务。
    do {
        let svc = service("t1-success")
        try svc.metadataStore.updateMetadataPersistent(baselineMeta("/doc", "doc.txt", "/doc.txt"))

        let stagedPath = "/Payloads/vault/gen-\(UUID().uuidString)"
        var meta = baselineMeta("/doc", "doc.txt", "/doc.txt")
        meta.localPath = stagedPath

        try svc.acceptSavePersistent(
            metadata: meta,
            operation: .upload(fileId: "/doc", localPath: stagedPath, remotePath: "/doc.txt"),
            expectedETag: nil) {}

        let after = svc.metadataStore.getMetadata(fileId: "/doc")
        try require(after?.localPath == stagedPath,
                    "T-1: 成功后 localPath 应==staged（实际 \(after?.localPath ?? "nil")）")
        try require(svc.queue.getCount() == 1,
                    "T-1: 成功后 sync_queue 应含 1 任务（实际 \(svc.queue.getCount())）")
        print("✅ d093 T-1 正锚：acceptSavePersistent 成功路径 localPath+queue 一致")
    }

    // ── T-2 负锚：journalFaultInjector 在 .enqueueMetadataWritten 注入失败 ──
    // acceptSavePersistent 抛错 → sync_metadata.localPath 不留悬空 staged（回滚至 baseline）。
    do {
        let svc = service("t2-fault")
        try svc.metadataStore.updateMetadataPersistent(baselineMeta("/doc", "doc.txt", "/doc.txt"))

        let stagedPath = "/Payloads/vault/gen-\(UUID().uuidString)"
        var meta = baselineMeta("/doc", "doc.txt", "/doc.txt")
        meta.localPath = stagedPath

        svc.journalFaultInjector = { if $0 == .enqueueMetadataWritten { throw ResumeSyncAtomicityFailure.crash } }
        var didThrow = false
        do {
            try svc.acceptSavePersistent(
                metadata: meta,
                operation: .upload(fileId: "/doc", localPath: stagedPath, remotePath: "/doc.txt"),
                expectedETag: nil) {}
        } catch ResumeSyncAtomicityFailure.crash { didThrow = true }

        try require(didThrow, "T-2: acceptSavePersistent 应在注入点抛错")
        // 新建 service 共享同一 db（模拟 appex 重启），withJournalCommit 内 recoverJournalCommits 对账。
        let recovered = service("t2-fault")
        try recovered.withJournalCommit { }
        try require(recovered.queue.getCount() == 0,
                    "T-2: 失败后 sync_queue 应为空（实际 \(recovered.queue.getCount())）")
        let afterMeta = recovered.metadataStore.getMetadata(fileId: "/doc")
        try require(afterMeta?.localPath != stagedPath,
                    "T-2: 失败后 localPath 不应==staged（悬空 localPath 未留存，实际 \(afterMeta?.localPath ?? "nil")）")
        print("✅ d093 T-2 负锚：入队失败注入后 localPath 未悬空 + queue 干净")
    }

    // ── T-3 恒真检测（防恒真三阶段 #219）──
    // T-3a：无注入 → 必成功且 localPath==staged
    // T-3b：注入 → 必失败且 localPath!=staged
    // 两分支都断言，避免只测成功路径恒真。
    do {
        // T-3a 正分支
        let svcA = service("t3a-clean")
        try svcA.metadataStore.updateMetadataPersistent(baselineMeta("/doc", "doc.txt", "/doc.txt"))
        let stagedA = "/Payloads/vault/gen-t3a"
        var metaA = baselineMeta("/doc", "doc.txt", "/doc.txt")
        metaA.localPath = stagedA
        try svcA.acceptSavePersistent(
            metadata: metaA,
            operation: .upload(fileId: "/doc", localPath: stagedA, remotePath: "/doc.txt"),
            expectedETag: nil) {}
        try require(svcA.metadataStore.getMetadata(fileId: "/doc")?.localPath == stagedA,
                    "T-3a: 无注入必成功 localPath==staged")

        // T-3b 负分支
        let svcB = service("t3b-fault")
        try svcB.metadataStore.updateMetadataPersistent(baselineMeta("/doc", "doc.txt", "/doc.txt"))
        let stagedB = "/Payloads/vault/gen-t3b"
        var metaB = baselineMeta("/doc", "doc.txt", "/doc.txt")
        metaB.localPath = stagedB
        svcB.journalFaultInjector = { if $0 == .enqueueMetadataWritten { throw ResumeSyncAtomicityFailure.crash } }
        var threwB = false
        do {
            try svcB.acceptSavePersistent(
                metadata: metaB,
                operation: .upload(fileId: "/doc", localPath: stagedB, remotePath: "/doc.txt"),
                expectedETag: nil) {}
        } catch ResumeSyncAtomicityFailure.crash { threwB = true }
        try require(threwB, "T-3b: 注入必失败")
        let recoveredB = service("t3b-fault")
        try recoveredB.withJournalCommit { }
        try require(recoveredB.metadataStore.getMetadata(fileId: "/doc")?.localPath != stagedB,
                    "T-3b: 失败后 localPath!=staged")
        print("✅ d093 T-3 恒真检测：正负双分支都断言，非恒真")
    }

    // ── T-4 孤儿 payload 检测（负锚延伸）──
    // 入队失败后 sync_metadata.localPath 不指向 staged（验收卡原文：「不留悬空 localPath」）。
    // 注：staged 物理文件可能仍存在（§5.2 孤儿清理 2h 兜底），但 DEF-093 验收=localPath 不悬空。
    do {
        let svc = service("t4-orphan")
        try svc.metadataStore.updateMetadataPersistent(baselineMeta("/doc", "doc.txt", "/doc.txt"))
        let stagedPath = "/Payloads/vault/gen-t4"
        var meta = baselineMeta("/doc", "doc.txt", "/doc.txt")
        meta.localPath = stagedPath
        svc.journalFaultInjector = { if $0 == .enqueueMetadataWritten { throw ResumeSyncAtomicityFailure.crash } }
        do {
            try svc.acceptSavePersistent(
                metadata: meta,
                operation: .upload(fileId: "/doc", localPath: stagedPath, remotePath: "/doc.txt"),
                expectedETag: nil) {}
        } catch ResumeSyncAtomicityFailure.crash { }
        let recovered = service("t4-orphan")
        try recovered.withJournalCommit { }
        let after = recovered.metadataStore.getMetadata(fileId: "/doc")
        try require(after?.localPath != stagedPath,
                    "T-4: 失败后 localPath 不指向 staged（不留悬空 localPath，实际 \(after?.localPath ?? "nil")）")
        print("✅ d093 T-4 孤儿 payload 检测：localPath 不悬空（staged 物理清理归 §5.2 兜底）")
    }

    // ── T-5 双轨一致性（正锚延伸）──
    // acceptSavePersistent 成功后 sync_metadata.syncStatus==pendingUpload（performResumeSync 期望状态）。
    // 注：完整四表（sync_items/sync_operations_wal/item_generations/sync_change_log）一致性需 commitGeneration 集成测试。
    do {
        let svc = service("t5-consistency")
        var cloudBaseline = baselineMeta("/doc", "doc.txt", "/doc.txt")
        cloudBaseline.syncStatus = .cloudOnly
        try svc.metadataStore.updateMetadataPersistent(cloudBaseline)
        let stagedPath = "/Payloads/vault/gen-t5"
        var meta = cloudBaseline
        meta.localPath = stagedPath
        meta.syncStatus = .pendingUpload
        try svc.acceptSavePersistent(
            metadata: meta,
            operation: .upload(fileId: "/doc", localPath: stagedPath, remotePath: "/doc.txt"),
            expectedETag: nil) {}
        let after = svc.metadataStore.getMetadata(fileId: "/doc")
        try require(after?.syncStatus == .pendingUpload,
                    "T-5: 成功后 syncStatus==pendingUpload（实际 \(String(describing: after?.syncStatus))）")
        try require(after?.localPath == stagedPath,
                    "T-5: 成功后 localPath==staged")
        try require(svc.queue.getCount() == 1,
                    "T-5: 成功后 queue 含 1 任务")
        print("✅ d093 T-5 双轨一致性：acceptSavePersistent 后 syncStatus/localPath/queue 一致")
    }

    // ── T-6 加密/非加密双分支 ──
    // isEncrypted=true → .encryptedUpload（含 vaultId/fileName）
    // isEncrypted=false → .upload（含 remotePath=resumeRemotePath）
    do {
        // 非加密分支
        let svcPlain = service("t6-plain")
        try svcPlain.metadataStore.updateMetadataPersistent(baselineMeta("/doc", "doc.txt", "/doc.txt"))
        let stagedPlain = "/Payloads/vault/gen-t6p"
        var metaPlain = baselineMeta("/doc", "doc.txt", "/doc.txt")
        metaPlain.localPath = stagedPlain
        try svcPlain.acceptSavePersistent(
            metadata: metaPlain,
            operation: .upload(fileId: "/doc", localPath: stagedPlain, remotePath: "/doc.txt"),
            expectedETag: nil) {}
        try require(svcPlain.metadataStore.getMetadata(fileId: "/doc")?.localPath == stagedPlain,
                    "T-6: 非加密分支成功")

        // 加密分支
        let svcEnc = service("t6-encrypted")
        try svcEnc.metadataStore.updateMetadataPersistent(baselineMeta("/doc2", "enc.txt", "/d/enc.txt"))
        let stagedEnc = "/Payloads/vault/gen-t6e"
        var metaEnc = baselineMeta("/doc2", "enc.txt", "/d/enc.txt")
        metaEnc.localPath = stagedEnc
        try svcEnc.acceptSavePersistent(
            metadata: metaEnc,
            operation: .encryptedUpload(fileId: "/doc2", fileName: "enc.txt", parentId: "ROOT",
                                        localPath: stagedEnc, vaultId: "vault-1"),
            expectedETag: nil) {}
        try require(svcEnc.metadataStore.getMetadata(fileId: "/doc2")?.localPath == stagedEnc,
                    "T-6: 加密分支成功")
        print("✅ d093 T-6 加密/非加密双分支 acceptSavePersistent 均成功")
    }

    // ── T-7 崩溃恢复（§5 对账）──
    // acceptSavePersistent 走 prepareEnqueueLocked → persistCommitEntry（journal 条目留存）。
    // 注入失败后新建 service（模拟 appex 重启）→ withJournalCommit 内 recoverJournalCommits 对账 → 无悬空 localPath。
    do {
        let dir = root.appendingPathComponent("t7-recovery")
        let mkSvc = {
            SyncService(
                metadataStore: SyncMetadataStore(metadataURL: dir.appendingPathComponent("metadata.db")),
                queue: OfflineSyncQueue(queueURL: dir.appendingPathComponent("queue.db")),
                automaticallyProcessesQueue: false, notifiesFileProvider: false)
        }
        let svc = mkSvc()
        try svc.metadataStore.updateMetadataPersistent(baselineMeta("/doc", "doc.txt", "/doc.txt"))
        let stagedPath = "/Payloads/vault/gen-t7"
        var meta = baselineMeta("/doc", "doc.txt", "/doc.txt")
        meta.localPath = stagedPath
        svc.journalFaultInjector = { if $0 == .enqueueMetadataWritten { throw ResumeSyncAtomicityFailure.crash } }
        do {
            try svc.acceptSavePersistent(
                metadata: meta,
                operation: .upload(fileId: "/doc", localPath: stagedPath, remotePath: "/doc.txt"),
                expectedETag: nil) {}
        } catch ResumeSyncAtomicityFailure.crash { }

        // 模拟 appex 重启：新 service 共享同一 db 路径
        let restarted = mkSvc()
        // withJournalCommit :92 首次调用时 recoverJournalCommits 对账
        try restarted.withJournalCommit { }
        let recovered = restarted.metadataStore.getMetadata(fileId: "/doc")
        try require(recovered?.localPath != stagedPath,
                    "T-7: recoverJournalCommits 对账后 localPath 不悬空（实际 \(recovered?.localPath ?? "nil")）")
        try require(restarted.queue.getCount() == 0,
                    "T-7: 对账后 queue 为空")
        print("✅ d093 T-7 崩溃恢复：recoverJournalCommits 对账后无悬空 localPath")
    }

    // ── T-3c 对照锚（静态源码级）：修复后 CustomAction 使用 acceptSavePersistent，enqueuePersistent 已消除 ──
    // 确保测试能区分修复前后行为（非恒真）：修复前用裸 updateMetadataPersistent+enqueuePersistent，修复后用 acceptSavePersistent。
    do {
        let testFile = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let srcURL = testFile
            .deletingLastPathComponent()   // CloudDriveCoreTests/
            .deletingLastPathComponent()   // Tests/
            .deletingLastPathComponent()   // project root
            .appendingPathComponent("Sources")
            .appendingPathComponent("CloudDriveFileProvider")
            .appendingPathComponent("Operations")
            .appendingPathComponent("FileProviderExtension+CustomAction.swift")
        let src = (try? String(contentsOf: srcURL, encoding: .utf8)) ?? ""
        try require(!src.isEmpty,
                    "T-3c: 无法读取 FileProviderExtension+CustomAction.swift 源码（路径 \(srcURL.path)）")

        // 提取 performResumeSync 函数体（从定义到下一个 MARK）
        guard let resumeRange = src.range(of: "func performResumeSync") else {
            throw ResumeSyncAtomicityFailure.assertion("T-3c: 未找到 func performResumeSync 定义")
        }
        let afterResume = String(src[resumeRange.lowerBound...])
        let endMarker = afterResume.range(of: "// MARK: - 7.")
        let resumeBody = endMarker.map { String(afterResume[..<($0.lowerBound)]) } ?? afterResume

        let acceptCount = resumeBody.components(separatedBy: "acceptSavePersistent(").count - 1
        try require(acceptCount >= 1,
                    "T-3c①: performResumeSync 段应含 acceptSavePersistent( 调用（实际 \(acceptCount)）")

        let enqueueCount = resumeBody.components(separatedBy: "enqueuePersistent(").count - 1
        try require(enqueueCount == 0,
                    "T-3c②: performResumeSync 段不应含 enqueuePersistent(（修复后已吸收，实际 \(enqueueCount)）")

        let bareWriteCount = resumeBody.components(separatedBy: "updateMetadataPersistent(meta)").count - 1
        try require(bareWriteCount == 0,
                    "T-3c③: performResumeSync 段不应含裸 updateMetadataPersistent(meta)（修复后已吸收，实际 \(bareWriteCount)）")

        print("✅ d093 T-3c 对照锚：源码级验证 acceptSavePersistent 存在 + enqueuePersistent/裸写已消除（非恒真）")
    }

    print("✅ All DEF-093 resume sync atomicity regressions passed (T-1~T-7)")
}
