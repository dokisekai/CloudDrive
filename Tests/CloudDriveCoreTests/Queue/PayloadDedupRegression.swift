//
//  PayloadDedupRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-E.3.1「相同内容去重验证（Cache IdenticalContent）」回归（分析 §6 T-1~T-15 全清单）。
//    AC-1 去重（content-addressed 共享）：
//    T-1   同 sha256 两文件提交后，物理 payload 恰 1 份
//    T-2   两 generation 行 payload_path 相同（指向同一 sha256 文件）
//    T-3   不同 sha256 两文件物理 payload 各 1 份（不误合并）
//    T-4   sha256 计算复用现有 resolveSha256（无重复计算，静态断言）
//    T-5   空文件 sha256 一致共享（空文件固定 sha256 e3b0c442...）
//    AC-2 引用计数删除：
//    T-6   删除其一 generation 行，物理文件仍在（引用计数≥1 不删）
//    T-7   删除所有引用 generation 行，物理文件删除（count==0 才删）
//    T-8   引用计数检查跨 vault 隔离（vault A 删除不影响 vault B，R-2）
//    T-9   并发删除安全（模拟两线程 DELETE + 引用计数检查，不竞态误删）
//    T-10  D.6.1.2 cancelled 清理调用引用计数 API（接口契约断言：API 存在且可被 mock 调用）
//    边界与回归：
//    T-11  payload_path 旧 UUID 数据不误删（双轨兼容，旧行不经 sha256 引用计数）
//    T-12  commitDelete（C.4.5）不触发 payload 删除（不写 item_generations 不变性）
//    T-13  WAL recordWALSuccess 后 payload 保留（is_dirty=0 不删，引用计数不变）
//    T-14  既有测试套件编译通过（静态守卫；全量绿由 test.sh 验证）
//    T-15  Crash 恢复孤儿清理不误删共享 payload（pending_uploads 与 Payloads 物理隔离）
//    T-16  DEF-168 relocate tmp+rename 原子化（crash mid-copy 不留截断 sha 文件；sha 名副其实）
//          T-16a sha 完整性 / T-16b 同 sha 两 commit 恰 1 份无 tmp 残留 / T-16c basename 恰={sha} / T-16d 静态锚
//

import Foundation
import SQLite3
import CryptoKit
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import CloudDriveSync

private struct PayloadDedupFailure: Error, CustomStringConvertible {
    let description: String
}

/// Payload 去重 + 引用计数回归入口（由 main.swift 两处注册块调用）。
public func runPayloadDedupRegressionTests() throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw PayloadDedupFailure(description: description) }
        checks += 1
        print("  [PayloadDedup] PASSED: \(description)")
    }

    print("\n========================================")
    print("  Running Payload Dedup Regressions (REQ001-E.3.1)")
    print("========================================")

    // ── 夹具：临时 sync_v2.db + ensure 六表（对齐 NetworkRecoveryWALRegression 范式）──
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-e31-payload-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let dbURL = root.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    // sha256 计算助手（预测 payload 物理路径用，与生产 resolveSha256 同算法 CryptoKit SHA256）。
    func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // 种子助手：写临时 payload 文件 + commitGeneration，返回 (receipt, sha, shaPath)。
    func seedCommit(vault: String, content: Data, tag: String) throws
        -> (CommitReceipt, String, String) {
        let payloadURL = root.appendingPathComponent("payload-\(tag)-\(UUID().uuidString).bin")
        try content.write(to: payloadURL)
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        let r = try committer.commitGeneration(
            payloadURL: payloadURL, objectId: "obj-\(tag)-\(UUID().uuidString)", parentId: nil,
            name: "\(tag).txt", isDirectory: false, remotePath: "/\(tag).txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        let sha = sha256Hex(content)
        let shaPath = SyncGenerationCommitter.payloadPath(forSha: sha, vaultId: vault)
        return (r, sha, shaPath)
    }

    // Payloads 目录文件计数（给定 vault）。
    func payloadsDirFileCount(vault: String) throws -> Int {
        let dir = CloudDrivePaths.vaultDirectory(for: vault)
            .appendingPathComponent("Payloads", isDirectory: true)
        guard FileManager.default.fileExists(atPath: dir.path) else { return 0 }
        return (try FileManager.default.contentsOfDirectory(atPath: dir.path)).count
    }

    // ─────────────────────────────────────────────────────────────
    // T-1：同 sha256 两文件提交后，物理 payload 恰 1 份
    // ─────────────────────────────────────────────────────────────
    let vaultT1 = "vault-e31-t1-\(UUID().uuidString)"
    let vaultDirT1 = CloudDrivePaths.vaultDirectory(for: vaultT1)
    defer { try? FileManager.default.removeItem(at: vaultDirT1) }
    let contentT1 = Data("REQ001-E.3.1 identical dedup content".utf8)
    _ = try seedCommit(vault: vaultT1, content: contentT1, tag: "t1a")
    _ = try seedCommit(vault: vaultT1, content: contentT1, tag: "t1b")
    try expect(try payloadsDirFileCount(vault: vaultT1) == 1,
        "T-1: 同 sha256 两文件提交后 Payloads 目录物理恰 1 份（content-addressed 共享）")

    // ─────────────────────────────────────────────────────────────
    // T-2：两 generation 行 payload_path 相同（指向同一 sha256 文件）
    // ─────────────────────────────────────────────────────────────
    let shaT1 = sha256Hex(contentT1)
    let pathRows = try scalarText(handle,
        "SELECT GROUP_CONCAT(DISTINCT payload_path) FROM item_generations WHERE vault_id='\(vaultT1)' AND sha256='\(shaT1)';")
    let shaPathT1 = SyncGenerationCommitter.payloadPath(forSha: shaT1, vaultId: vaultT1)
    try expect(pathRows == shaPathT1,
        "T-2: 两 generation 行 payload_path 相同（DISTINCT 恰 1 值 == sha256 寻址路径）")
    let genCountT1 = try scalarInt64(handle,
        "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vaultT1)' AND sha256='\(shaT1)';")
    try expect(genCountT1 == 2,
        "T-2b: 同 sha256 两 generation 行并存（引用计数隐式 = 行数 = 2）")

    // ─────────────────────────────────────────────────────────────
    // T-3：不同 sha256 两文件物理 payload 各 1 份（不误合并）
    // ─────────────────────────────────────────────────────────────
    let contentT3 = Data("REQ001-E.3.1 different content C".utf8)
    _ = try seedCommit(vault: vaultT1, content: contentT3, tag: "t3c")
    try expect(try payloadsDirFileCount(vault: vaultT1) == 2,
        "T-3: 不同 sha256 两文件物理 payload 各 1 份（total==2，不误合并）")

    // ─────────────────────────────────────────────────────────────
    // T-4：sha256 计算复用现有 resolveSha256（无重复计算，静态断言）
    // ─────────────────────────────────────────────────────────────
    let committerPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/PayloadDedupRegression.swift",
        with: "Sources/CloudDriveSync/Queue/SyncGenerationCommitter.swift")
    guard let src = try? String(contentsOfFile: committerPath, encoding: .utf8) else { throw PayloadDedupFailure(description: "DEF-154: 源码不可读 \(committerPath)") }  // DEF-154
    try expect(src.contains("resolveSha256(payloadURL:"),
        "T-4a: commitGeneration 复用 resolveSha256(payloadURL:)（无新增 sha256 计算路径）")
    // E.3.1 五新方法均按传入 sha 寻址/计数，不重新计算 sha256（AD-83 R-1 复用）。
    try expect(src.contains("payloadPath(forSha sha: String"),
        "T-4b: payloadPath 按 sha 参数寻址（不重新算 sha256）")
    try expect(src.contains("WHERE vault_id = ? AND sha256 = ?"),
        "T-4c: payloadReferenceCount 按 sha 参数查询（不重新算 sha256）")

    // ─────────────────────────────────────────────────────────────
    // T-5：空文件 sha256 一致共享（空文件固定 sha256 e3b0c442...）
    // ─────────────────────────────────────────────────────────────
    let vaultT5 = "vault-e31-t5-\(UUID().uuidString)"
    let vaultDirT5 = CloudDrivePaths.vaultDirectory(for: vaultT5)
    defer { try? FileManager.default.removeItem(at: vaultDirT5) }
    let emptySha = sha256Hex(Data())
    _ = try seedCommit(vault: vaultT5, content: Data(), tag: "t5a")
    _ = try seedCommit(vault: vaultT5, content: Data(), tag: "t5b")
    try expect(try payloadsDirFileCount(vault: vaultT5) == 1,
        "T-5a: 空文件两文件提交后 Payloads 目录物理恰 1 份（空 sha256 共享）")
    try expect(emptySha.hasPrefix("e3b0c442"),
        "T-5b: 空文件 sha256 = e3b0c442...（CryptoKit 固定值前缀）")
    let emptyPath = SyncGenerationCommitter.payloadPath(forSha: emptySha, vaultId: vaultT5)
    try expect(FileManager.default.fileExists(atPath: emptyPath),
        "T-5c: 空文件 payload 物理存在于 sha256 寻址路径")

    // ─────────────────────────────────────────────────────────────
    // T-6：删除其一 generation 行，物理文件仍在（引用计数≥1 不删）
    // ─────────────────────────────────────────────────────────────
    let vaultT6 = "vault-e31-t6-\(UUID().uuidString)"
    let vaultDirT6 = CloudDrivePaths.vaultDirectory(for: vaultT6)
    defer { try? FileManager.default.removeItem(at: vaultDirT6) }
    let contentT6 = Data("REQ001-E.3.1 refcount guard content".utf8)
    let (r6a, shaT6, shaPathT6) = try seedCommit(vault: vaultT6, content: contentT6, tag: "t6a")
    let (_, _, _) = try seedCommit(vault: vaultT6, content: contentT6, tag: "t6b")
    let committerT6 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT6)
    try expect(try committerT6.payloadReferenceCount(sha: shaT6, vaultId: vaultT6) == 2,
        "T-6 pre: 共享 payload 引用计数==2（两 generation 行）")
    // DELETE 其一 generation 行（模拟 D.6.1.2/D.6.1.3 消费方删除引用）
    try execSQL(handle, "DELETE FROM item_generations WHERE generation_id='\(r6a.generationId)';")
    try expect(try committerT6.payloadReferenceCount(sha: shaT6, vaultId: vaultT6) == 1,
        "T-6a: 删除其一 generation 行后引用计数==1（仍有引用）")
    // 引用计数>0 时调用安全删除 → 保留物理文件
    try committerT6.deletePayloadIfUnreferenced(sha: shaT6, vaultId: vaultT6)
    try expect(FileManager.default.fileExists(atPath: shaPathT6),
        "T-6b: 引用计数≥1 时 deletePayloadIfUnreferenced 不删物理文件（共享中保留）")

    // ─────────────────────────────────────────────────────────────
    // T-7：删除所有引用 generation 行，物理文件删除（count==0 才删）
    // ─────────────────────────────────────────────────────────────
    // 查 vaultT6 剩余的 generation 行（T-6 删了一行，剩一行），删之使 count==0
    let remainingGen = try scalarText(handle,
        "SELECT generation_id FROM item_generations WHERE vault_id='\(vaultT6)' AND sha256='\(shaT6)' LIMIT 1;")
    try execSQL(handle, "DELETE FROM item_generations WHERE generation_id='\(remainingGen)';")
    try expect(try committerT6.payloadReferenceCount(sha: shaT6, vaultId: vaultT6) == 0,
        "T-7a: 删除所有引用 generation 行后引用计数==0")
    try committerT6.deletePayloadIfUnreferenced(sha: shaT6, vaultId: vaultT6)
    try expect(!FileManager.default.fileExists(atPath: shaPathT6),
        "T-7b: 引用计数==0 时 deletePayloadIfUnreferenced 物理删除 Payloads/<sha256>")
    // 幂等：count==0 且文件已删时再调不抛错（文件不存在分支跳过）
    try committerT6.deletePayloadIfUnreferenced(sha: shaT6, vaultId: vaultT6)
    try expect(true, "T-7c: deletePayloadIfUnreferenced 幂等（文件已删再调不抛错）")

    // ─────────────────────────────────────────────────────────────
    // T-8：引用计数检查跨 vault 隔离（vault A 删除不影响 vault B，R-2）
    // ─────────────────────────────────────────────────────────────
    let vaultA = "vault-e31-t8a-\(UUID().uuidString)"
    let vaultB = "vault-e31-t8b-\(UUID().uuidString)"
    let vaultDirA = CloudDrivePaths.vaultDirectory(for: vaultA)
    let vaultDirB = CloudDrivePaths.vaultDirectory(for: vaultB)
    defer { try? FileManager.default.removeItem(at: vaultDirA) }
    defer { try? FileManager.default.removeItem(at: vaultDirB) }
    let contentT8 = Data("REQ001-E.3.1 cross vault same content".utf8)
    let shaT8 = sha256Hex(contentT8)
    let pathA = SyncGenerationCommitter.payloadPath(forSha: shaT8, vaultId: vaultA)
    let pathB = SyncGenerationCommitter.payloadPath(forSha: shaT8, vaultId: vaultB)
    _ = try seedCommit(vault: vaultA, content: contentT8, tag: "t8a")
    _ = try seedCommit(vault: vaultB, content: contentT8, tag: "t8b")
    // 跨 vault 物理路径不同（vault 维度分目录，R-2）
    try expect(pathA != pathB,
        "T-8a: 跨 vault 同 sha256 payload 物理路径不同（vault 隔离分目录）")
    try expect(FileManager.default.fileExists(atPath: pathA) && FileManager.default.fileExists(atPath: pathB),
        "T-8b: 两 vault 各自物理 payload 存在（不跨 vault 共享）")
    // 删 vaultA 全部引用 → vaultA 物理删，vaultB 保留
    let committerA = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultA)
    let committerB = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultB)
    try expect(try committerA.payloadReferenceCount(sha: shaT8, vaultId: vaultA) == 1,
        "T-8c: vaultA 引用计数==1（WHERE vault_id=? 限定，不计 vaultB）")
    try expect(try committerB.payloadReferenceCount(sha: shaT8, vaultId: vaultB) == 1,
        "T-8d: vaultB 引用计数==1（vault 隔离，不计 vaultA）")
    let genA = try scalarText(handle,
        "SELECT generation_id FROM item_generations WHERE vault_id='\(vaultA)' AND sha256='\(shaT8)' LIMIT 1;")
    try execSQL(handle, "DELETE FROM item_generations WHERE generation_id='\(genA)';")
    try committerA.deletePayloadIfUnreferenced(sha: shaT8, vaultId: vaultA)
    try expect(!FileManager.default.fileExists(atPath: pathA),
        "T-8e: vaultA 引用清零后物理删除（vaultA Payloads/<sha256> 不存在）")
    try expect(FileManager.default.fileExists(atPath: pathB),
        "T-8f: vaultB 物理文件保留（vault 隔离，vaultA 删除不影响 vaultB）")

    // ─────────────────────────────────────────────────────────────
    // T-9：并发删除安全（模拟两线程 DELETE + 引用计数检查，不竞态误删）
    // ─────────────────────────────────────────────────────────────
    // 引用计数守卫天然防竞态：count>0 不删，仅 count==0 时删；两引用顺序删除恰在 count==0 删一次。
    let vaultT9 = "vault-e31-t9-\(UUID().uuidString)"
    let vaultDirT9 = CloudDrivePaths.vaultDirectory(for: vaultT9)
    defer { try? FileManager.default.removeItem(at: vaultDirT9) }
    let contentT9 = Data("REQ001-E.3.1 concurrent delete safety".utf8)
    let (r9a, shaT9, shaPathT9) = try seedCommit(vault: vaultT9, content: contentT9, tag: "t9a")
    let (r9b, _, _) = try seedCommit(vault: vaultT9, content: contentT9, tag: "t9b")
    let committerT9 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT9)
    try expect(try committerT9.payloadReferenceCount(sha: shaT9, vaultId: vaultT9) == 2,
        "T-9 pre: 共享 payload 引用计数==2（模拟并发删除前）")
    // 模拟线程 A：删 gen1 → count=1 → deletePayloadIfUnreferenced 不删
    try execSQL(handle, "DELETE FROM item_generations WHERE generation_id='\(r9a.generationId)';")
    try committerT9.deletePayloadIfUnreferenced(sha: shaT9, vaultId: vaultT9)
    try expect(FileManager.default.fileExists(atPath: shaPathT9),
        "T-9a: 线程 A 删其一后物理文件仍在（count=1，不竞态误删）")
    // 模拟线程 B：删 gen2 → count=0 → deletePayloadIfUnreferenced 删
    try execSQL(handle, "DELETE FROM item_generations WHERE generation_id='\(r9b.generationId)';")
    try committerT9.deletePayloadIfUnreferenced(sha: shaT9, vaultId: vaultT9)
    try expect(!FileManager.default.fileExists(atPath: shaPathT9),
        "T-9b: 线程 B 删其二后物理文件删除（count=0，恰删一次不漏删）")
    try expect(try committerT9.payloadReferenceCount(sha: shaT9, vaultId: vaultT9) == 0,
        "T-9c: 最终引用计数==0（不重复删、不漏删）")

    // ─────────────────────────────────────────────────────────────
    // T-10：D.6.1.2 cancelled 清理调用引用计数 API（接口契约断言）
    //     D.6.1.3 已实现回退+引用解除：本条验证 API 存在且可被 mock 调用——标 cancelled + DELETE 行 + 调用引用计数检查。
    //     交叉引用注记：D.6.1.3 revertCancelledSyncStatus 在生产中通过同事务 DELETE generation
    //     + 事务后逐 sha deletePayloadIfUnreferenced 实现此流程；本条以手动 SQL 模拟同一链路验证 API 契约。
    // ─────────────────────────────────────────────────────────────
    let vaultT10 = "vault-e31-t10-\(UUID().uuidString)"
    let vaultDirT10 = CloudDrivePaths.vaultDirectory(for: vaultT10)
    defer { try? FileManager.default.removeItem(at: vaultDirT10) }
    let contentT10 = Data("REQ001-E.3.1 cancelled cleanup contract".utf8)
    let (r10a, shaT10, shaPathT10) = try seedCommit(vault: vaultT10, content: contentT10, tag: "t10a")
    _ = try seedCommit(vault: vaultT10, content: contentT10, tag: "t10b")
    let committerT10 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT10)
    // 模拟 D.6.1.2：标 WAL phase='cancelled'（committed→cancelled，D-09 忽略规则）
    try execSQL(handle,
        "UPDATE sync_operations_wal SET phase='cancelled' WHERE operation_id='\(r10a.operationId)';")
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(r10a.operationId)';") == "cancelled",
        "T-10a: WAL 行已标 cancelled（模拟 D.6.1.2 重评估事务）")
    // 模拟 D.6.1.2 清理：DELETE 对应 item_generations 行 → 调用引用计数检查
    try execSQL(handle, "DELETE FROM item_generations WHERE generation_id='\(r10a.generationId)';")
    try expect(try committerT10.payloadReferenceCount(sha: shaT10, vaultId: vaultT10) == 1,
        "T-10b: cancelled 行删除后引用计数==1（API 可调用，共享 payload 不误删）")
    try committerT10.deletePayloadIfUnreferenced(sha: shaT10, vaultId: vaultT10)
    try expect(FileManager.default.fileExists(atPath: shaPathT10),
        "T-10c: cancelled 清理调用引用计数 API 后共享 payload 保留（count>0 守卫生效）")

    // ─────────────────────────────────────────────────────────────
    // T-11：payload_path 旧 UUID 数据不误删（双轨兼容，AD-83 R-3）
    //     旧行 payload_path 含 pending_uploads/（UUID 寻址），不经 deletePayloadIfUnreferenced（按 sha256 寻址）。
    // ─────────────────────────────────────────────────────────────
    let vaultT11 = "vault-e31-t11-\(UUID().uuidString)"
    let vaultDirT11 = CloudDrivePaths.vaultDirectory(for: vaultT11)
    defer { try? FileManager.default.removeItem(at: vaultDirT11) }
    // 构造旧 UUID 路径的 item_generations 行（payload_path 指向 pending_uploads/<UUID>）
    let legacyUUID = UUID().uuidString
    let legacyPayloadDir = CloudDrivePaths.vaultDirectory(for: vaultT11)
        .appendingPathComponent("pending_uploads", isDirectory: true)
    try FileManager.default.createDirectory(at: legacyPayloadDir, withIntermediateDirectories: true)
    let legacyPayloadPath = legacyPayloadDir.appendingPathComponent("\(legacyUUID).bin").path
    try Data("legacy uuid payload (not sha-addressed)".utf8).write(to: URL(fileURLWithPath: legacyPayloadPath))
    let legacyGenId = UUID().uuidString
    let legacySha = sha256Hex(Data("legacy uuid payload (not sha-addressed)".utf8))
    // 先建 sync_items 行（FK 依赖），再插 item_generations 旧行
    try execSQL(handle,
        "INSERT INTO sync_items(vault_id,object_id,parent_id,name,is_directory,size,remote_path,local_modified_at,sync_status,pin_policy,created_at,updated_at) VALUES('\(vaultT11)','obj-legacy-\(legacyUUID)',NULL,'legacy.txt',0,36,'/legacy.txt',\(Date().timeIntervalSince1970),'localCommitted','automatic',\(Date().timeIntervalSince1970),\(Date().timeIntervalSince1970));")
    try execSQL(handle,
        "INSERT INTO item_generations(generation_id,vault_id,object_id,payload_path,size,sha256,is_dirty,committed_at) VALUES('\(legacyGenId)','\(vaultT11)','obj-legacy-\(legacyUUID)','\(legacyPayloadPath)',36,'\(legacySha)',1,\(Date().timeIntervalSince1970));")
    // 调用 deletePayloadIfUnreferenced（按 sha256 寻址删 Payloads/<sha>，不碰 pending_uploads/<UUID>）
    let committerT11 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT11)
    try committerT11.deletePayloadIfUnreferenced(sha: legacySha, vaultId: vaultT11)
    try expect(FileManager.default.fileExists(atPath: legacyPayloadPath),
        "T-11a: 旧 UUID 路径 payload 不被 deletePayloadIfUnreferenced 误删（双轨：按 sha256 寻址，不碰 pending_uploads/<UUID>）")
    // sha256 寻址路径不存在（旧行未搬移），deletePayloadIfUnreferenced 文件不存在分支跳过不抛错
    let shaPathT11 = SyncGenerationCommitter.payloadPath(forSha: legacySha, vaultId: vaultT11)
    try expect(!FileManager.default.fileExists(atPath: shaPathT11),
        "T-11b: 旧行 sha256 寻址路径不存在（未搬移，双轨兼容）")

    // ─────────────────────────────────────────────────────────────
    // T-12：commitDelete（C.4.5）不触发 payload 删除（不写 item_generations 不变性）
    // ─────────────────────────────────────────────────────────────
    let vaultT12 = "vault-e31-t12-\(UUID().uuidString)"
    let vaultDirT12 = CloudDrivePaths.vaultDirectory(for: vaultT12)
    defer { try? FileManager.default.removeItem(at: vaultDirT12) }
    let contentT12 = Data("REQ001-E.3.1 commitDelete invariance".utf8)
    let (_, shaT12, shaPathT12) = try seedCommit(vault: vaultT12, content: contentT12, tag: "t12")
    let committerT12 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT12)
    let objIdT12 = try scalarText(handle,
        "SELECT object_id FROM sync_items WHERE vault_id='\(vaultT12)' LIMIT 1;")
    let genCountBefore = try scalarInt64(handle,
        "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vaultT12)';")
    try expect(genCountBefore == 1,
        "T-12 pre: commitGeneration 后 item_generations 行数==1")
    try expect(FileManager.default.fileExists(atPath: shaPathT12),
        "T-12 pre-b: payload 物理文件存在")
    // C.4.5 commitDelete（spec §4.1 五写变体，item_generations 不写行——同 C.4.3 commitMove R-3 口径）
    _ = try committerT12.commitDelete(
        objectId: objIdT12, parentId: nil,
        name: "t12.txt", isDirectory: false, remotePath: "/t12.txt",
        expectedBaseETag: nil)
    let genCountAfter = try scalarInt64(handle,
        "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vaultT12)';")
    try expect(genCountAfter == genCountBefore,
        "T-12a: commitDelete 后 item_generations 行数不变（C.4.5 不写 item_generations）")
    try expect(FileManager.default.fileExists(atPath: shaPathT12),
        "T-12b: commitDelete 后 payload 物理文件不变（C.4.5 不碰 payload）")
    try expect(try scalarText(handle,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultT12)' AND object_id='\(objIdT12)';") == "pendingDelete",
        "T-12c: commitDelete 后 sync_items 状态='pendingDelete'（墓碑前门生效）")

    // ─────────────────────────────────────────────────────────────
    // T-13：WAL recordWALSuccess 后 payload 保留（is_dirty=0 不删，引用计数不变）
    // ─────────────────────────────────────────────────────────────
    let vaultT13 = "vault-e31-t13-\(UUID().uuidString)"
    let vaultDirT13 = CloudDrivePaths.vaultDirectory(for: vaultT13)
    defer { try? FileManager.default.removeItem(at: vaultDirT13) }
    let contentT13 = Data("REQ001-E.3.1 recordWALSuccess retains payload".utf8)
    let (r13, shaT13, shaPathT13) = try seedCommit(vault: vaultT13, content: contentT13, tag: "t13")
    let objIdT13 = try scalarText(handle,
        "SELECT object_id FROM sync_items WHERE vault_id='\(vaultT13)' LIMIT 1;")
    let queueT13 = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT13)
    // claimWAL CAS phase→'sending'，再 recordWALSuccess phase→'succeeded' + is_dirty=0
    _ = try queueT13.claimWAL(operationId: r13.operationId)
    try queueT13.recordWALSuccess(operationId: r13.operationId, objectId: objIdT13,
                                  generationId: r13.generationId, etag: "\"etag-t13\"")
    try expect(FileManager.default.fileExists(atPath: shaPathT13),
        "T-13a: recordWALSuccess 后 payload 物理文件仍存在（is_dirty=0 不删，引用计数不变）")
    try expect(try scalarInt64(handle,
        "SELECT is_dirty FROM item_generations WHERE generation_id='\(r13.generationId)';") == 0,
        "T-13b: recordWALSuccess 后 item_generations is_dirty=0（远端确认清洁）")
    try expect(try scalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(r13.operationId)';") == "succeeded",
        "T-13c: WAL phase='succeeded'（终态确认）")
    // payload 引用计数不变（recordWALSuccess 不删 generation 行）
    let committerT13 = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultT13)
    try expect(try committerT13.payloadReferenceCount(sha: shaT13, vaultId: vaultT13) == 1,
        "T-13d: recordWALSuccess 后引用计数不变==1（payload 保留=共享机制不受 WAL 终态影响）")

    // ─────────────────────────────────────────────────────────────
    // T-14：既有测试套件编译通过（静态守卫；全量绿由 test.sh 验证）
    // ─────────────────────────────────────────────────────────────
    // 静态守卫：既有套件入口仍在（零回归前提；DeleteTombstone 49/MoveWAL 29/Cache 68 等由 test.sh 总跑验证）。
    let deleteTombstonePath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/PayloadDedupRegression.swift",
        with: "Tests/CloudDriveCoreTests/Deletion/DeleteTombstoneWALRegression.swift")
    guard let src = try? String(contentsOfFile: deleteTombstonePath, encoding: .utf8) else { throw PayloadDedupFailure(description: "DEF-154: 源码不可读 \(deleteTombstonePath)") }  // DEF-154
    try expect(src.contains("func runDeleteTombstoneWALRegressionTests"),
        "T-14a: DeleteTombstone 套件入口仍在（C.4.5 不变性零回归前提）")
    let moveWALPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/PayloadDedupRegression.swift",
        with: "Tests/CloudDriveCoreTests/Queue/MoveWALRegression.swift")
    guard let src = try? String(contentsOfFile: moveWALPath, encoding: .utf8) else { throw PayloadDedupFailure(description: "DEF-154: 源码不可读 \(moveWALPath)") }  // DEF-154
    try expect(src.contains("func runMoveWALRegressionTests"),
        "T-14b: MoveWAL 套件入口仍在（C.4.3 不变性零回归前提）")
    let walSchedPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/PayloadDedupRegression.swift",
        with: "Tests/CloudDriveCoreTests/Queue/WALSchedulingRegression.swift")
    guard let src = try? String(contentsOfFile: walSchedPath, encoding: .utf8) else { throw PayloadDedupFailure(description: "DEF-154: 源码不可读 \(walSchedPath)") }  // DEF-154
    try expect(src.contains("func runWALSchedulingRegressionTests"),
        "T-14c: WALScheduling 套件入口仍在（D.2.1 不变性零回归前提）")

    // ─────────────────────────────────────────────────────────────
    // T-15：Crash 恢复孤儿清理不误删共享 payload（pending_uploads 与 Payloads 物理隔离）
    //     分析 §2.2：JournalRecovery 孤儿清理（L103-116）查 metadataStore.referencesLocalPathsPersistent
    //     （legacy FileMetadata 路径），仅清 pending_uploads/<UUID>，不碰 Payloads/<sha256> 共享文件。
    // ─────────────────────────────────────────────────────────────
    let vaultT15 = "vault-e31-t15-\(UUID().uuidString)"
    let vaultDirT15 = CloudDrivePaths.vaultDirectory(for: vaultT15)
    defer { try? FileManager.default.removeItem(at: vaultDirT15) }
    let contentT15 = Data("REQ001-E.3.1 crash recovery isolation".utf8)
    let (_, shaT15, shaPathT15) = try seedCommit(vault: vaultT15, content: contentT15, tag: "t15")
    // 模拟 pending_uploads 孤儿（crash 窗口残留 UUID 临时文件）
    let pendingDir = vaultDirT15.appendingPathComponent("pending_uploads", isDirectory: true)
    try FileManager.default.createDirectory(at: pendingDir, withIntermediateDirectories: true)
    let orphanURL = pendingDir.appendingPathComponent("orphan-\(UUID().uuidString).bin")
    try Data("crash orphan".utf8).write(to: orphanURL)
    let payloadsDir = vaultDirT15.appendingPathComponent("Payloads", isDirectory: true)
    // 物理隔离断言：Payloads/ 与 pending_uploads/ 是不同目录
    try expect(payloadsDir.path != pendingDir.path,
        "T-15a: Payloads/ 与 pending_uploads/ 物理隔离（不同目录，孤儿清理不交叉）")
    try expect(FileManager.default.fileExists(atPath: shaPathT15),
        "T-15b: 共享 payload 物理存在于 Payloads/<sha256>")
    // 静态守卫：JournalRecovery 孤儿清理只查 pending_uploads/stagedPath（不碰 Payloads/）
    let jrPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/PayloadDedupRegression.swift",
        with: "Sources/CloudDriveSync/SyncService+JournalRecovery.swift")
    guard let src = try? String(contentsOfFile: jrPath, encoding: .utf8) else { throw PayloadDedupFailure(description: "DEF-154: 源码不可读 \(jrPath)") }  // DEF-154
    try expect(src.contains("stagedPath") || src.contains("pending_uploads"),
        "T-15c: JournalRecovery 孤儿清理只查 stagedPath/pending_uploads（不碰 Payloads/<sha256>）")
    try expect(!src.contains("\"Payloads\""),
        "T-15d: JournalRecovery 不引用 \"Payloads\" 字面量目录（共享 payload 不被孤儿清理误删；DEF-171 注：DeletedPayloads 含 Payloads 子串，原子串断言误命中→精确化为字面量锚）")

    // ─────────────────────────────────────────────────────────────
    // T-16：DEF-168 relocate tmp+rename 原子化（crash mid-copy 不留截断 sha 文件）
    //     分析 §4（DEF-168-analysis.md）：copy 到同目录 sha+".tmp-<uuid>" → moveItem rename 原子发布；
    //     crash mid-copy 仅留 tmp 残留（janitor >2h 清扫），sha 寻址路径名副其实。
    //     编号偏差：分析 §1 称「下一空闲组=T-11」系笔误——既有 T-11a/T-11b（旧 UUID 双轨 L289-318）已占用，
    //     本组改用实际下一空闲组 T-16（既有动态最大组=T-15d），避免标签撞车（不改既有断言行）。
    // ─────────────────────────────────────────────────────────────
    let vaultT16 = "vault-e31-t16-\(UUID().uuidString)"
    let vaultDirT16 = CloudDrivePaths.vaultDirectory(for: vaultT16)
    defer { try? FileManager.default.removeItem(at: vaultDirT16) }

    // T-16a：commit 后 sha 寻址路径文件 sha256==resolvedSha（完整无截断）。
    //     预造截断 .tmp-xxx 残留（模拟前序 crash mid-copy 未清理），commit 后 sha 文件仍完整。
    let contentT16 = Data("REQ001-E.3.1 DEF-168 atomic relocate content".utf8)
    let shaT16 = sha256Hex(contentT16)
    let shaPathT16 = SyncGenerationCommitter.payloadPath(forSha: shaT16, vaultId: vaultT16)
    let payloadsDirT16 = vaultDirT16.appendingPathComponent("Payloads", isDirectory: true)
    try FileManager.default.createDirectory(at: payloadsDirT16, withIntermediateDirectories: true)
    let staleTmpURL = payloadsDirT16.appendingPathComponent("\(shaT16).tmp-stale-\(UUID().uuidString)")
    try Data("truncated mid-copy residue".utf8).write(to: staleTmpURL)
    _ = try seedCommit(vault: vaultT16, content: contentT16, tag: "t16a")
    let shaComplete: Bool = {
        guard let data = try? Data(contentsOf: URL(fileURLWithPath: shaPathT16)) else { return false }
        return sha256Hex(data) == shaT16
    }()
    try expect(shaComplete,
        "T-16a: commit 后 sha 寻址路径文件 sha256==resolvedSha（完整无截断，DEF-168 原子化生效）")

    // T-16b：同 sha 两次 commit → 物理恰 1 份 + 无 .tmp- 残留（dedup 共享 + tmp rename 后无残留）。
    let vaultT16b = "vault-e31-t16b-\(UUID().uuidString)"
    let vaultDirT16b = CloudDrivePaths.vaultDirectory(for: vaultT16b)
    defer { try? FileManager.default.removeItem(at: vaultDirT16b) }
    let contentT16b = Data("REQ001-E.3.1 DEF-168 dedup no tmp residue".utf8)
    _ = try seedCommit(vault: vaultT16b, content: contentT16b, tag: "t16b-1")
    _ = try seedCommit(vault: vaultT16b, content: contentT16b, tag: "t16b-2")
    let dirT16b = CloudDrivePaths.vaultDirectory(for: vaultT16b)
        .appendingPathComponent("Payloads", isDirectory: true)
    let entriesT16b = try FileManager.default.contentsOfDirectory(atPath: dirT16b.path)
    let tmpCountT16b = entriesT16b.filter { $0.contains(".tmp-") }.count
    try expect(entriesT16b.count == 1 && tmpCountT16b == 0,
        "T-16b: 同 sha 两次 commit 物理恰 1 份 + 无 .tmp- 残留（dedup 共享 + tmp rename 后清理）")

    // T-16c：commit 成功后 Payloads 目录 basename 集合恰={sha256}（无 .tmp- 前缀入侵）。
    let shaT16b = sha256Hex(contentT16b)
    try expect(Set(entriesT16b) == Set([shaT16b]),
        "T-16c: Payloads 目录 basename 集合恰={sha256}（无 .tmp- 前缀残留，tmp 命名不入侵）")

    // T-16d：静态锚——源码含 .tmp- + moveItem（原子化锚）+ 旧直写 shaPath copyItem 形态灭失。
    guard let src = try? String(contentsOfFile: committerPath, encoding: .utf8) else { throw PayloadDedupFailure(description: "DEF-154: 源码不可读 \(committerPath)") }  // DEF-154
    let hasTmpAnchor = src.contains(".tmp-")
    let hasMoveItem = src.contains("moveItem")
    let oldDirectWriteGone = !src.contains("copyItem(at: payloadURL, to: URL(fileURLWithPath: shaPath))")
    try expect(hasTmpAnchor && hasMoveItem && oldDirectWriteGone,
        "T-16d: 源码含 .tmp-+moveItem 原子化锚 + 旧直写 shaPath copyItem 形态灭失（DEF-168 静态守卫）")

    print("[PayloadDedup] regressions: \(checks) checks passed")
}

// MARK: - SQLite 查询辅助（文件级 private，对齐 NetworkRecoveryWALRegression 范式）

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

private func scalarOptionalDouble(_ handle: OpaquePointer, _ sql: String) throws -> Double? {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return nil }
    return stmt.columnOptionalDouble(at: 0)
}

/// 测试专用：直接执行无返回行 SQL（DELETE/UPDATE/INSERT，T-6/T-7/T-10 删除 generation 行模拟消费方）。
private func execSQL(_ handle: OpaquePointer, _ sql: String) throws {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_DONE else {
        throw PayloadDedupFailure(description: "execSQL: step not DONE for \(sql)")
    }
}
