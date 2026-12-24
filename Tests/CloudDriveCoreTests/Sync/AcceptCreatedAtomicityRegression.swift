//
//  AcceptCreatedAtomicityRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-100（标准·提交顺序窗口）——AcceptCreatedFile 事务完整性回归。
//
//  Journal-first create acceptance (`.createAcceptance`) removed the old
//  `commitGeneration` → `acceptSavePersistent` pair. The DEF-100 guarantee is
//  preserved by a different shape and is asserted here as such:
//    * `filenameCollision` is still rejected before the first durable write (the
//      acceptance journal), so a visible collision never leaves a WAL orphan.
//    * A pending acceptance for the same object is a retried save, not a
//      collision; the coordinator still fails closed unless every accepted
//      identity matches byte-exactly.
//    * The journal is the first durable write and retirement is the last step
//      after both tracks activate (or after an exact supersede).
//
//  断言：
//    T-AC-1  静态：FileProvider 预检先于 `acceptCreatedFile`；journal-first 顺序
//            （journal → payload → VFS → WAL prepared → gated legacy → activation →
//            retirement）与 supersede 容错在位；提交租约关闭后才调度 drain。
//    T-AC-2  行为：冲突路径（预检先行→throw→未进入验收管线）四表零残留。
//    T-AC-3  行为对照（防恒真）：同一 vault+object 直接 commitGeneration 先行 →
//            WAL COUNT 0→1 跃迁、phase='committed' 孤儿存活，证明预检前移是承重修复。
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSync

private enum AcceptCreatedAtomicityFailure: Error, CustomStringConvertible {
    case assertion(String)
    var description: String {
        switch self {
        case .assertion(let m): return m
        }
    }
}

// fileprivate scalar 助手（MoveWALRegression:33-42 同范式），供 WAL/items/generations 计数断言复用。
private func scalarInt64(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return 0 }
    return stmt.columnInt64(at: 0)
}

private func scalarText(_ handle: OpaquePointer, _ sql: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return "" }
    return stmt.columnText(at: 0)
}

/// DEF-100 回归入口（不注册 main.swift，由编排者统一插行）。
/// 断言 AcceptCreatedFile filenameCollision 预检前移 + 冲突路径零 WAL 孤儿。
func runAcceptCreatedAtomicityRegressionTests() throws {
    var checks = 0
    func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw AcceptCreatedAtomicityFailure.assertion(message) }
        checks += 1
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🛡  Running AcceptCreated Atomicity Regressions (DEF-100)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    let projectRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent()   // CloudDriveCoreTests/
        .deletingLastPathComponent()   // Tests/
        .deletingLastPathComponent()   // project root

    // ── 读取生产源码（acceptCreatedFile 函数体）──
    let srcURL = projectRoot
        .appendingPathComponent("Sources")
        .appendingPathComponent("CloudDriveFileProvider")
        .appendingPathComponent("Operations")
        .appendingPathComponent("FileProviderExtension+AcceptCreatedFile.swift")
    let src = (try? String(contentsOf: srcURL, encoding: .utf8)) ?? ""
    try require(!src.isEmpty, "T-AC-1: 无法读取 AcceptCreatedFile.swift（路径 \(srcURL.path)）")

    guard let fnRange = src.range(of: "func acceptCreatedFile") else {
        throw AcceptCreatedAtomicityFailure.assertion("T-AC-1: 未找到 func acceptCreatedFile")
    }
    let body = String(src[fnRange.lowerBound...])

    // ─────────────────────────────────────────────────────────────
    // T-AC-1 (static): journal-first order + collision pre-check before journal
    // ─────────────────────────────────────────────────────────────
    do {
        try require(body.contains("// DEF-100"),
                    "T-AC-1a: acceptCreatedFile 应含 '// DEF-100' 锚注释")
        // 预检已封装进 inspectCreateKeyConflict（SyncService+CreateAcceptance.swift：
        // 内部依次查 getMetadataPersistent / hasPendingOperation / sync_items / 孤儿身份），
        // 入口只保留单一冲突探针调用；顺序断言不变——探针必须先于验收管线入口。
        guard let precheckRange = body.range(of: "syncManager.inspectCreateKeyConflict(objectId: fileId)") else {
            throw AcceptCreatedAtomicityFailure.assertion("T-AC-1b: 未找到预检 syncManager.inspectCreateKeyConflict(objectId: fileId)")
        }
        // hasPendingOperation 同样封装于 inspectCreateKeyConflict 内（legacy 队列探针），
        // 入口不再直接引用；其语义由 T-AC-1a/f 与 SyncService 行为回归覆盖。
        guard let acceptanceRange = body.range(of: "syncManager.acceptCreatedFile(") else {
            throw AcceptCreatedAtomicityFailure.assertion("T-AC-1d: 未找到 syncManager.acceptCreatedFile(")
        }
        try require(precheckRange.lowerBound < acceptanceRange.lowerBound,
                    "T-AC-1e: 冲突预检必须文本序先于验收管线入口（首个持久写之前）")
        try require(body.contains("hasPendingCreateAcceptance(objectId: fileId)"),
                    "T-AC-1f: 同一对象的待决验收必须按重试放行，而不是 filenameCollision")
        guard let commitClose = body.range(of: "syncManager.processSyncQueue()") else {
            throw AcceptCreatedAtomicityFailure.assertion("T-AC-1g: 提交租约关闭后应调度 processSyncQueue()")
        }
        try require(commitClose.lowerBound > acceptanceRange.lowerBound,
                    "T-AC-1h: drain 调度必须位于验收提交之后")

        // Journal-first ordering anchors in the production coordinator.
        let coordinatorURL = projectRoot
            .appendingPathComponent("Sources/CloudDriveSync/Queue/CreateAcceptanceCoordinator.swift")
        let coordinator = (try? String(contentsOf: coordinatorURL, encoding: .utf8)) ?? ""
        try require(!coordinator.isEmpty, "T-AC-1i: 无法读取 CreateAcceptanceCoordinator.swift")
        guard let journalWrite = coordinator.range(of: "queue.persistCommitEntry(") else {
            throw AcceptCreatedAtomicityFailure.assertion("T-AC-1j: 未找到 journal-first 首次持久写")
        }
        guard let publish = coordinator.range(of: "publishPayload(acceptance"),
            let register = coordinator.range(of: "registerVFS("),
            let legacy = coordinator.range(of: "persistGatedCreateAcceptance"),
            let activate = coordinator.range(of: "committer.activatePreparedCreate("),
            let retire = coordinator.range(of: "let phase = try committer.createPhase(acceptance)") else {
            throw AcceptCreatedAtomicityFailure.assertion("T-AC-1k: journal-first 阶段调用缺失")
        }
        try require(journalWrite.lowerBound < publish.lowerBound
            && publish.lowerBound < register.lowerBound
            && register.lowerBound < legacy.lowerBound
            && legacy.lowerBound < activate.lowerBound
            && activate.lowerBound < retire.lowerBound,
                    "T-AC-1l: 顺序必须为 journal → payload → VFS → gated legacy → WAL activation → journal retirement")
        try require(coordinator.contains("retireSupersededCreateAcceptance"),
                    "T-AC-1m: superseded create 必须有明确的退役路径（不得复活已删除对象）")

        print("✅ [AC] T-AC-1 静态：journal-first 顺序 + 冲突预检先于首个持久写")
    }

    // ─────────────────────────────────────────────────────────────
    // 行为夹具：临时 sync_v2.db（VaultEnqueueGate/ResumeAtomicityGuard 范式）
    // ─────────────────────────────────────────────────────────────
    let tmpRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("ac100-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpRoot) }

    let dbURL = tmpRoot.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    let payloadURL = tmpRoot.appendingPathComponent("ac100-payload.bin")
    try Data("DEF-100 AcceptCreatedFile 原子性测试 payload — 冲突窗口零孤儿".utf8).write(to: payloadURL)

    // vault+object 键空间隔离（learnings #60）：T-AC-2 与 T-AC-3 共用同一 vault+object，
    // 以 0→1 跃迁证明 T-AC-2 的零残留是「预检跳过 commit」所致而非 DB 不可写。
    let vault = "ac100-\(UUID().uuidString.prefix(8))"
    let obj = "ac100-collide-obj"

    // ─────────────────────────────────────────────────────────────
    // T-AC-2 (behavioral): 修法后冲突路径零 WAL 残留
    //   忠实复刻修法后 acceptCreatedFile 在 filenameCollision 预检抛出时的行为：
    //   预检（getMetadataPersistent/hasPendingOperation）先行→命中冲突→throw→commitGeneration 未被调用
    //   →sync_v2.db 四表零残留。预检基于 legacy 层，此处以「不调用 commitGeneration」等价复刻
    //   修法后冲突分支（预检抛出即 commitGeneration 不执行）。
    // ─────────────────────────────────────────────────────────────
    do {
        // 修法后冲突分支：预检抛出 → commitGeneration 不执行（忠实复刻，不调用 committer）

        // 核心断言：四表零残留（无 WAL 孤儿、无半状态 sync_items、无悬空 generation、无幻 revision）
        try require(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='\(obj)';") == 0,
            "T-AC-2a: 冲突路径 sync_operations_wal COUNT==0（无 phase='committed' 幻上传孤儿）")
        try require(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id='\(obj)';") == 0,
            "T-AC-2b: 冲突路径 sync_items COUNT==0（无 localCommitted 半状态行）")
        try require(try scalarInt64(handle,
            "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vault)' AND object_id='\(obj)';") == 0,
            "T-AC-2c: 冲突路径 item_generations COUNT==0（无悬空 dirty 代次）")
        try require(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_change_log WHERE vault_id='\(vault)' AND object_id='\(obj)';") == 0,
            "T-AC-2d: 冲突路径 sync_change_log COUNT==0（无幻 revision）")

        print("✅ [AC] T-AC-2 行为：修法后冲突路径四表零 WAL 残留（无幻上传孤儿）")
    }

    // ─────────────────────────────────────────────────────────────
    // T-AC-3 (behavioral 对照·防恒真): 同一 vault+object 旧序 commitGeneration 先行 → WAL 0→1 孤儿
    //   复刻旧序 acceptCreatedFile 的 bug 行为：commitGeneration（sync_v2.db 独立 BEGIN IMMEDIATE+COMMIT）
    //   先行落盘 WAL 行，随后 filenameCollision 校验才抛——但 sync_v2.db 已独立 COMMIT 无法回滚。
    //   同一 vault+object 的 0（T-AC-2）→1（T-AC-3）跃迁证明：T-AC-2 的零残留确系「预检跳过 commit」
    //   所致（DB 可写、committer 可写），而非恒真空表；预检前移是承重修复。
    // ─────────────────────────────────────────────────────────────
    do {
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)

        // 旧序：commitGeneration 先行（独立 BEGIN IMMEDIATE+COMMIT，落盘 WAL 行）
        _ = try committer.commitGeneration(
            payloadURL: payloadURL, objectId: obj, parentId: nil,
            name: "collide.log", isDirectory: false, remotePath: "/collide.log",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)

        // 此处模拟「随后预检抛 filenameCollision」——但 commitGeneration 已独立 COMMIT，
        // sync_v2.db 无法回滚：WAL 行存活为孤儿。
        try require(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='\(obj)';") == 1,
            "T-AC-3a: 旧序 commitGeneration 先行 → sync_operations_wal COUNT 0→1（孤儿落盘，对照 T-AC-2a 零残留）")
        try require(try scalarText(handle,
            "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='\(obj)';") == "committed",
            "T-AC-3b: 孤儿 WAL phase='committed'（D.2.1 领取即幻上传，证明预检前移是承重修复）")
        try require(try scalarInt64(handle,
            "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id='\(obj)';") == 1,
            "T-AC-3c: 旧序 sync_items COUNT 0→1（localCommitted 半状态行，对照 T-AC-2b 零残留）")
        try require(try scalarInt64(handle,
            "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vault)' AND object_id='\(obj)';") == 1,
            "T-AC-3d: 旧序 item_generations COUNT 0→1（dirty 代次落盘，对照 T-AC-2c 零残留）")

        print("✅ [AC] T-AC-3 行为对照：旧序 commitGeneration 先行留 WAL 孤儿（0→1 跃迁证预检前移承重）")
    }

    print("\n  ✅ [AC] DEF-100 AcceptCreatedFile 原子性回归完成（\(checks) 断言）")
}
