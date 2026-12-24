//
//  ExpiredPhysicalReclaimRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.5.3「过期物理回收」回归（AD-120 六裁 R-1~R-6 全 A / O-07 零窗口）。
//  定性=验证锁定型（零生产改动）：「超时后物理删除」核心语义已被 D.5.2 archiveConfirmedTombstones
//  全量交付（JournalRecovery:263-373 三段式 pass + WALExecution:162 drain 接线 + 镜像消费 d7dea77
//  + payload 引用计数归零通道），本套件=测试锁定已交付资产 + 钉死防吞并边界。
//  12 checks 三相等式（analysis §7 == suite 计数器 == banner），d53_ 键空间隔离（learnings #60）。
//
//    T-1   过期清理全链：confirmed+retention_until=deleted_at（零窗口）→ 墓碑/sync_items/generations
//          清零 + payload 物理删除（parentId="ROOT" 哨兵例，教训 #62）
//    T-2   retention_until 未来时防御谓词：confirmed+retention_until=now+3600 → archive → 三表行全保留
//          （字面「超时」守护，R-4 调和；DEF-150 迁移误删列照妖镜）
//    T-3   unconfirmed 墓碑保护：remote_confirmed=0 → archive → 保留
//    T-4   generation DELETE→janitor 衔接（AD-94 R-4① 通道）：generation 行 DELETE 后 sha 文件 >2h
//          被 sweep 物理删；反向 WAL 'committed' payload_id 引用文件 >2h 保护（加密形态 objectId=
//          file_<hex> 例，教训 #62）
//    T-5   共享 payload 保护：两对象同 sha → 其一 archive → payload 保留（refcount==1）→ 其二也
//          archive → payload 删除（refcount==0）
//    T-6   DEF-171 归属锁定（静态锚）：sweep 仍在 WALExecution 接线且 fail-open（行为面由
//          TombstoneMirrorSweepRegression 动态覆盖）
//    T-7   drain 接线次序+flag 现状（静态锚）：archive 单行计数==1 且行序 ∈ (reconcile, janitor)
//          开区间 + useSyncV2Scheduling 默认 false 计数==1
//    T-8   DEF-173/176/172 归属锁定（静态锚）：三行各计数==1（173/172 在池 ⬜；176 销号态 ✅+7ea034c，2026-12-10 翻转）
//    T-9   store dormant+零调用点（静态锚）：生产调用点==0（两跳排除定义文件，教训 #65）+ 定义点
//          ==1 + Package.swift 含 CloudDriveRecovery
//    T-10  spec 锚（静态锚）：O-07 归档物理清理条款 + 2h 孤儿清理条款各计数==1（读主仓规格权威）
//    T-11  断网安全：storageClient=nil 下 archive 照常执行（D.5.2 T-11 复刻）
//    T-12  幂等空转+RESTRICT 容错：空集双跑无变化 + 子孙滞留父对象 skippedCount 路径（其余对象仍
//          清理）（D.5.2 T-3/T-10 复刻）
//

import Foundation
import SQLite3
import CryptoKit
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
@testable import CloudDriveSync

private struct ExpiredReclaimFailure: Error, CustomStringConvertible {
    let description: String
}

// MARK: - scalar 助手（与 TombstoneCleanup/PayloadJanitor 同范式，fileprivate 供本套件复用）

private func erScalarInt64(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return 0 }
    return stmt.columnInt64(at: 0)
}
private func erScalarText(_ handle: OpaquePointer, _ sql: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return "" }
    return stmt.columnText(at: 0)
}

// MARK: - 静态锚读取（readSource 形态参照既有套件；团队簿记文件读主仓=权威单源，AD-120 R-6）

/// 主仓绝对路径根（簿记权威单源：DEF 行/spec 条款/生产锚钉死主仓合并目标态）。
private let erMainRepoRoot: String = {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent() // CloudDriveCoreTests
        .deletingLastPathComponent() // Tests
        .deletingLastPathComponent() // repo root
        .path
}()

private func erReadMainRepo(_ relative: String) throws -> String {
    let path = erMainRepoRoot + "/" + relative
    guard let content = try? String(contentsOfFile: path, encoding: .utf8) else {
        throw ExpiredReclaimFailure(description: "cannot read main repo source at \(path)")
    }
    return content
}

/// 计数子串出现次数（components count 形态，与既有套件同）。
private func erOccurrences(_ content: String, _ needle: String) -> Int {
    content.components(separatedBy: needle).count - 1
}

/// REQ001-D.5.3 过期物理回收回归入口（由 main.swift 两处注册块调用）。
public func runExpiredPhysicalReclaimRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw ExpiredReclaimFailure(description: description) }
        checks += 1
        print("  [ExpiredPhysicalReclaim] PASSED: \(description)")
    }
    /// 夹具前置条件（失败=测试失败但不计 checks，三相等式只数 12 断言本体）。
    func require(_ value: Bool, _ description: String) throws {
        guard value else { throw ExpiredReclaimFailure(description: "SETUP: " + description) }
    }

    print("\n========================================")
    print("  Running Expired Physical Reclaim Regressions (REQ001-D.5.3)")
    print("========================================")

    // ── 夹具：临时根目录 ExpiredReclaim-<UUID>/ + 每用例独立 vaultId 键空间隔离（d53_/#60）──
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("ExpiredReclaim-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    func makeService(vault: String) throws -> SyncService {
        let queue = OfflineSyncQueue(queueURL: root.appendingPathComponent("legacy-\(vault).db"))
        let stub = NetworkRecoveryStubNetwork()
        return SyncService(vaultId: vault, queue: queue, networkMonitor: stub,
                           automaticallyProcessesQueue: false, notifiesFileProvider: false)
    }

    /// 造形助手：commitGeneration 落 generation+payload → commitDelete → confirm → 'deleted'+confirmed 墓碑。
    /// 返回 (svc, shaHex, shaPath)；sha=nil 形态（纯 delete 无 generation）不在此助手。
    func seedConfirmedDeletedWithPayload(vault: String, obj: String, name: String,
                                         remotePath: String, content: Data,
                                         parentId: String? = nil) throws -> (SyncService, String, String) {
        let svc = try makeService(vault: vault)
        let committer = SyncGenerationCommitter(syncDatabase: svc.syncDatabase!, vaultId: vault)
        let payloadURL = root.appendingPathComponent("\(name)-\(UUID().uuidString).bin")
        try content.write(to: payloadURL)
        _ = try committer.commitGeneration(payloadURL: payloadURL, objectId: obj, parentId: parentId,
                                           name: name, isDirectory: false, remotePath: remotePath,
                                           operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        _ = try committer.commitDelete(objectId: obj, parentId: parentId, name: name,
                                       isDirectory: false, remotePath: remotePath,
                                       expectedBaseETag: "\"e-\(name)\"")
        try svc.confirmTombstoneRemoteDeleted(objectId: obj)
        try retireSyntheticDeleteIntent(svc, objectId: obj)
        let sha = SHA256.hash(data: content).map { String(format: "%02x", $0) }.joined()
        return (svc, sha, SyncGenerationCommitter.payloadPath(forSha: sha, vaultId: vault))
    }

    // ─────────────────────────────────────────────────────────────
    // T-1：过期物理回收全链——confirmed+retention_until=deleted_at（零窗口=确认即过期）
    //     → 墓碑/sync_items 'deleted'/item_generations 三清零 + payload 物理删除。
    //     parentId="ROOT" 哨兵例（教训 #62，resolveParentId 归一 NULL 不违 FK）。
    //     防恒真触发器：谓词 remote_confirmed=1 删 → 行不清理 → COUNT!=0 红。
    // ─────────────────────────────────────────────────────────────
    let vault1 = "d53_t1-\(UUID().uuidString)"
    let dir1 = CloudDrivePaths.vaultDirectory(for: vault1)
    defer { try? FileManager.default.removeItem(at: dir1) }
    let obj1 = "obj-d53t1-\(UUID().uuidString)"
    let (svc1, _, shaPath1) = try seedConfirmedDeletedWithPayload(
        vault: vault1, obj: obj1, name: "t1.txt", remotePath: "/t1.txt",
        content: Data("REQ001-D.5.3 T-1 expired reclaim payload".utf8), parentId: "ROOT")
    let handle1 = try svc1.syncDatabase!.getHandle()
    try require(FileManager.default.fileExists(atPath: shaPath1),
                "T-1 pre: content-addressed payload 物理存在（commitGeneration 搬移）")
    try require(try erScalarInt64(handle1,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault1)' AND object_id='\(obj1)' AND remote_confirmed=1;") == 1,
        "T-1 pre: 墓碑已确认（remote_confirmed=1，retention_until=deleted_at 零窗口）")
    svc1.archiveConfirmedTombstones()
    try expect(try erScalarInt64(handle1,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault1)' AND object_id='\(obj1)';") == 0
        && erScalarInt64(handle1,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault1)' AND object_id='\(obj1)';") == 0
        && erScalarInt64(handle1,
        "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vault1)' AND object_id='\(obj1)';") == 0
        && !FileManager.default.fileExists(atPath: shaPath1),
        "T-1: 过期物理回收全链——confirmed+零窗口过期墓碑→墓碑/sync_items 'deleted'/generations 三清零+payload 物理删除（AC「超时后物理删除」，AD-89 R-a① 禁宽限期）")

    // ─────────────────────────────────────────────────────────────
    // T-2：retention_until 未来时防御谓词锁定——confirmed+retention_until=now+3600
    //     → archive → 墓碑/sync_items/generations 行全保留（字面「超时」守护，R-4 调和；
    //     DEF-150 迁移误删列照妖镜；DEF-173 闭环时可直接复用本断言）。
    //     防恒真触发器：谓词 retention_until<=? 子句删/改 → 未来时行被删 → 红。
    // ─────────────────────────────────────────────────────────────
    let vault2 = "d53_t2-\(UUID().uuidString)"
    let dir2 = CloudDrivePaths.vaultDirectory(for: vault2)
    defer { try? FileManager.default.removeItem(at: dir2) }
    let obj2 = "obj-d53t2-\(UUID().uuidString)"
    let (svc2, _, shaPath2) = try seedConfirmedDeletedWithPayload(
        vault: vault2, obj: obj2, name: "t2.txt", remotePath: "/t2.txt",
        content: Data("REQ001-D.5.3 T-2 future retention payload".utf8))
    let handle2 = try svc2.syncDatabase!.getHandle()
    let retentionStmt2 = try SQLiteStatement(db: handle2, sql: """
        UPDATE sync_tombstones SET retention_until = ?
        WHERE vault_id = ? AND object_id = ? AND remote_confirmed = 1;
        """)
    retentionStmt2.bindDouble(Date().timeIntervalSince1970 + 3600, at: 1)
    retentionStmt2.bindText(vault2, at: 2)
    retentionStmt2.bindText(obj2, at: 3)
    try require(retentionStmt2.step() == SQLITE_DONE,
                "T-2 setup: retention_until 未来窗口造形成功（防御谓词验证锚）")
    svc2.archiveConfirmedTombstones()
    try expect(try erScalarInt64(handle2,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault2)' AND object_id='\(obj2)';") == 1
        && erScalarInt64(handle2,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault2)' AND object_id='\(obj2)';") == 1
        && erScalarInt64(handle2,
        "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vault2)' AND object_id='\(obj2)';") == 1
        && FileManager.default.fileExists(atPath: shaPath2),
        "T-2: retention_until=now+3600 未来窗口墓碑保留——retention_until<=now 防御谓词不命中，三表行+payload 全保留（字面「超时」守护，R-4）")

    // ─────────────────────────────────────────────────────────────
    // T-3：unconfirmed 墓碑保护——remote_confirmed=0 → archive → 保留（远端未删=防复活源仍在）。
    //     防恒真触发器：谓词 remote_confirmed=1 改 0/删 → 未确认行被删 → 红。
    // ─────────────────────────────────────────────────────────────
    let vault3 = "d53_t3-\(UUID().uuidString)"
    let dir3 = CloudDrivePaths.vaultDirectory(for: vault3)
    defer { try? FileManager.default.removeItem(at: dir3) }
    let obj3 = "obj-d53t3-\(UUID().uuidString)"
    let svc3 = try makeService(vault: vault3)
    let committer3 = SyncGenerationCommitter(syncDatabase: svc3.syncDatabase!, vaultId: vault3)
    _ = try committer3.commitDelete(objectId: obj3, parentId: nil, name: "t3.txt",
                                    isDirectory: false, remotePath: "/t3.txt",
                                    expectedBaseETag: "\"e3\"")
    let handle3 = try svc3.syncDatabase!.getHandle()
    try require(try erScalarInt64(handle3,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault3)' AND object_id='\(obj3)' AND remote_confirmed=0;") == 1,
        "T-3 pre: 未确认墓碑存在（remote_confirmed=0，防复活最小集）")
    svc3.archiveConfirmedTombstones()
    try expect(try erScalarInt64(handle3,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault3)' AND object_id='\(obj3)';") == 1
        && erScalarText(handle3,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vault3)' AND object_id='\(obj3)';") == "pendingDelete",
        "T-3: unconfirmed 墓碑+sync_items 'pendingDelete' 行保留（remote_confirmed=0 绝不清理，防复活源仍在）")

    // ─────────────────────────────────────────────────────────────
    // T-4：generation DELETE→janitor 衔接（AD-94 R-4① 通道端到端锁定）
    //     ①造 generation 行+payload（sha 轨）mtime=now-3h → 纯 SQL DELETE generation 行
    //       （模拟 D.6.1.3 形态，不调其生产函数=不吞并领土）→ sweep → sha 文件消失；
    //     ②反向：WAL phase='committed' payload_id 引用 staging 文件 mtime=now-3h → sweep → 保留。
    //     加密形态 objectId=file_<hex> 例（教训 #62）。
    //     防恒真触发器：loadGenerationBasenameSet 删 → ①误删不成立；WAL 保护集删 → ②被误删 → 红。
    // ─────────────────────────────────────────────────────────────
    let vault4 = "d53_t4-\(UUID().uuidString)"
    let dir4 = CloudDrivePaths.vaultDirectory(for: vault4)
    defer { try? FileManager.default.removeItem(at: dir4) }
    let dbURL4 = root.appendingPathComponent("d53-t4-sync_v2.db")
    let conn4 = try SyncDatabaseOpener.openSyncDatabase(at: dbURL4)
    try SyncDatabaseSchema.ensure(on: conn4)
    defer { conn4.close() }
    let handle4 = try conn4.getHandle()
    let committer4 = SyncGenerationCommitter(syncDatabase: conn4, vaultId: vault4)
    let staging4 = dir4.appendingPathComponent("pending_uploads", isDirectory: true)
    try FileManager.default.createDirectory(at: staging4, withIntermediateDirectories: true)
    // ① generation 行+payload（sha 轨，加密形态 objectId=file_<hex>）
    let content4A = Data("REQ001-D.5.3 T-4 generation-janitor channel payload".utf8)
    let stagingURL4A = staging4.appendingPathComponent("\(UUID().uuidString).bin")
    try content4A.write(to: stagingURL4A)
    let receipt4A = try committer4.commitGeneration(
        payloadURL: stagingURL4A, objectId: "file_\(String(UUID().uuidString.replacingOccurrences(of: "-", with: "")).lowercased())",
        parentId: nil, name: "t4a.txt", isDirectory: false, remotePath: "/d/t4a.c9r",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let sha4A = SHA256.hash(data: content4A).map { String(format: "%02x", $0) }.joined()
    let shaPath4A = SyncGenerationCommitter.payloadPath(forSha: sha4A, vaultId: vault4)
    try require(FileManager.default.fileExists(atPath: shaPath4A),
                "T-4 pre-a: sha 轨 payload 物理存在（commitGeneration 搬移）")
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSinceNow: -3 * 3600)], ofItemAtPath: shaPath4A)
    // 纯 SQL DELETE generation 行（模拟 D.6.1.3 形态=不吞并领土）→ sha basename 脱落保护集。
    let delGen4 = try SQLiteStatement(db: handle4, sql: """
        DELETE FROM item_generations WHERE vault_id = ? AND generation_id = ?;
        """)
    delGen4.bindText(vault4, at: 1)
    delGen4.bindText(receipt4A.generationId, at: 2)
    try require(delGen4.step() == SQLITE_DONE,
                "T-4 setup: generation 行 DELETE 成功（引用脱落，basename 从保护集消失）")
    // ② 反向：WAL 'committed' payload_id 引用 staging 文件（mtime=now-3h）
    let content4B = Data("REQ001-D.5.3 T-4 reverse WAL protection payload".utf8)
    let stagingURL4B = staging4.appendingPathComponent("\(UUID().uuidString).bin")
    try content4B.write(to: stagingURL4B)
    let receipt4B = try committer4.commitGeneration(
        payloadURL: stagingURL4B, objectId: "obj-d53t4b-\(UUID().uuidString)",
        parentId: nil, name: "t4b.txt", isDirectory: false, remotePath: "/t4b.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSinceNow: -3 * 3600)], ofItemAtPath: stagingURL4B.path)
    try require(try erScalarInt64(handle4,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault4)' AND operation_id='\(receipt4B.operationId)' AND phase='committed';") == 1,
        "T-4 pre-b: WAL 'committed' 行 payload_id 引用 staging 文件造形成功（保护集反向锚）")
    let store4 = SyncMetadataStore(metadataURL: root.appendingPathComponent("meta-d53t4.db"))
    _ = try PayloadJanitor(syncDatabase: conn4, vaultId: vault4,
                           legacyMetadataStore: store4).sweepOrphanPayloads()
    try expect(!FileManager.default.fileExists(atPath: shaPath4A)
        && FileManager.default.fileExists(atPath: stagingURL4B.path),
        "T-4: generation DELETE→janitor 衔接——sha 文件引用脱落后 >2h 被 sweep 物理删（AD-94 R-4① 通道）；反向 WAL 'committed' payload_id 引用文件 >2h 保护未删（保护集双向锁定）")

    // ─────────────────────────────────────────────────────────────
    // T-5：共享 payload 保护——两对象 generation 同 sha256 → 其一 archive → payload 保留
    //     （payloadReferenceCount==1）→ 其二也 archive → payload 删除（count==0）。
    //     防恒真触发器：deletePayloadIfUnreferenced 的 count==0 guard 删 → 共享中误删 → 红。
    // ─────────────────────────────────────────────────────────────
    let vault5 = "d53_t5-\(UUID().uuidString)"
    let dir5 = CloudDrivePaths.vaultDirectory(for: vault5)
    defer { try? FileManager.default.removeItem(at: dir5) }
    let obj5A = "obj-d53t5a-\(UUID().uuidString)"
    let obj5B = "obj-d53t5b-\(UUID().uuidString)"
    let content5 = Data("REQ001-D.5.3 T-5 shared payload content".utf8)
    let sha5 = SHA256.hash(data: content5).map { String(format: "%02x", $0) }.joined()
    let shaPath5 = SyncGenerationCommitter.payloadPath(forSha: sha5, vaultId: vault5)
    let svc5 = try makeService(vault: vault5)
    let committer5 = SyncGenerationCommitter(syncDatabase: svc5.syncDatabase!, vaultId: vault5)
    // 两对象同内容 commitGeneration → 两行 generation 共享同 sha256（refcount==2）。
    for (obj, name) in [(obj5A, "t5a.txt"), (obj5B, "t5b.txt")] {
        let payloadURL5 = root.appendingPathComponent("\(name)-\(UUID().uuidString).bin")
        try content5.write(to: payloadURL5)
        _ = try committer5.commitGeneration(payloadURL: payloadURL5, objectId: obj, parentId: nil,
                                            name: name, isDirectory: false, remotePath: "/\(name)",
                                            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    }
    try require(try committer5.payloadReferenceCount(sha: sha5, vaultId: vault5) == 2
        && FileManager.default.fileExists(atPath: shaPath5),
        "T-5 pre: 共享 sha 引用计数==2+payload 物理存在（共享造形成功）")
    // 其一（obj5A）进 archive 清理；obj5B 保持未确认不在本轮谓词集。
    _ = try committer5.commitDelete(objectId: obj5A, parentId: nil, name: "t5a.txt",
                                    isDirectory: false, remotePath: "/t5a.txt",
                                    expectedBaseETag: "\"e5a\"")
    try svc5.confirmTombstoneRemoteDeleted(objectId: obj5A)
    try retireSyntheticDeleteIntent(svc5, objectId: obj5A)
    svc5.archiveConfirmedTombstones()
    let handle5 = try svc5.syncDatabase!.getHandle()
    let t5RefAfterFirst = try committer5.payloadReferenceCount(sha: sha5, vaultId: vault5)
    let t5GenAfterFirst = try erScalarInt64(handle5,
        "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vault5)' AND object_id='\(obj5A)';")
    let t5First = FileManager.default.fileExists(atPath: shaPath5)
        && t5RefAfterFirst == 1 && t5GenAfterFirst == 0
    // 其二（obj5B）也 archive 清理 → 引用归零 → payload 物理删除。
    _ = try committer5.commitDelete(objectId: obj5B, parentId: nil, name: "t5b.txt",
                                    isDirectory: false, remotePath: "/t5b.txt",
                                    expectedBaseETag: "\"e5b\"")
    try svc5.confirmTombstoneRemoteDeleted(objectId: obj5B)
    try retireSyntheticDeleteIntent(svc5, objectId: obj5B)
    svc5.archiveConfirmedTombstones()
    let t5RefAfterSecond = try committer5.payloadReferenceCount(sha: sha5, vaultId: vault5)
    let t5GenAfterSecond = try erScalarInt64(handle5,
        "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vault5)' AND object_id='\(obj5B)';")
    let t5Second = !FileManager.default.fileExists(atPath: shaPath5)
        && t5RefAfterSecond == 0 && t5GenAfterSecond == 0
    try expect(t5First && t5Second,
        "T-5: 共享 payload 保护——其一 archive 后 payload 保留（refcount==1 共享引用存活）；其二也 archive 后 refcount==0 物理删除（AD-83 R-2 通道）")

    // ─────────────────────────────────────────────────────────────
    // T-6：DEF-171（DeletedPayloads/ 一次性 sweep）行为归属——
    //     该 sweep 的行为本身由 TombstoneMirrorSweepRegression S-1/S-2 动态覆盖
    //     （sweepDormantDeletedPayloadBackups 幂等空转 + 目录清理）；此处仅锁定
    //     WALExecution 接线存在与 fail-open 形态，防接线被删。
    // ─────────────────────────────────────────────────────────────
    let execSrc6 = try erReadMainRepo("Sources/CloudDriveSync/SyncService+WALExecution.swift")
    try expect(erOccurrences(execSrc6, "try? sweepDormantDeletedPayloadBackups()") == 1,
        "T-6: DEF-171 dormant DeletedPayloads sweep 仍在 WALExecution 接线且为 fail-open（try? 包裹）")

    // ─────────────────────────────────────────────────────────────
    // T-7：drain 接线次序+flag 现状锁定（静态锚）——WALExecution 中 archiveConfirmedTombstones()
    //     计数==1 且行序 ∈ (reconcileStaleTombstones, sweepOrphanPayloads) 开区间（启动序列次序=
    //     对账→归档→清扫，DEC-01 意图等价）；SyncService.swift useSyncV2Scheduling 默认 false
    //     计数==1（DEF-173 留缝现状如实锁定，不吞并不施工）。
    //     锚串亲验（开工 grep）：三锚各计数==1。
    //     防恒真触发器：接线被删/移位（如移到 janitor 后）→ 区间断言红；flag 默认改 true → 计数 0 红。
    // ─────────────────────────────────────────────────────────────
    let execSrc7 = try erReadMainRepo("Sources/CloudDriveSync/SyncService+WALExecution.swift")
    let syncSvcSrc7 = try erReadMainRepo("Sources/CloudDriveSync/SyncService.swift")
    let reconcileRange7 = execSrc7.range(of: "await reconcileStaleTombstones()")
    let archiveRange7 = execSrc7.range(of: "archiveConfirmedTombstones()")
    let janitorRange7 = execSrc7.range(of: "sweepOrphanPayloads()")
    try expect(erOccurrences(execSrc7, "archiveConfirmedTombstones()") == 1
        && reconcileRange7 != nil && archiveRange7 != nil && janitorRange7 != nil
        && execSrc7.distance(from: execSrc7.startIndex, to: reconcileRange7!.lowerBound)
            < execSrc7.distance(from: execSrc7.startIndex, to: archiveRange7!.lowerBound)
        && execSrc7.distance(from: execSrc7.startIndex, to: archiveRange7!.lowerBound)
            < execSrc7.distance(from: execSrc7.startIndex, to: janitorRange7!.lowerBound)
        && erOccurrences(syncSvcSrc7, "useSyncV2Scheduling: Bool = false") == 1,
        "T-7: drain 接线次序锁定——archiveConfirmedTombstones() 单行计数==1 且行序 ∈ (reconcile, janitor) 开区间（DEC-01 次序守护）；useSyncV2Scheduling 默认 false 现状锁定（DEF-173 留缝如实登记不吞并）")

    // ─────────────────────────────────────────────────────────────
    // T-8：DEF-173/DEF-172 留缝现状锁定（静态锚，行为面而非簿记面）。
    //     DEF-173：reconcileStrandedMirrorRows（DEF-176 sweep）与 DEF-171 sweep 均以
    //     fail-open try? 接线，抛错不阻塞 WAL 消费循环。
    //     DEF-172：PayloadJanitor 接线点在 processWALQueueAsync 内，而该循环由
    //     useSyncV2Scheduling 门控（默认 false）→ 生产默认路径不可达=零行为变更留缝。
    //     防恒真触发器：任一 sweep 改回硬 try → 红；useSyncV2Scheduling 默认改 true → 红。
    // ─────────────────────────────────────────────────────────────
    let execSrc8 = try erReadMainRepo("Sources/CloudDriveSync/SyncService+WALExecution.swift")
    let syncSvcSrc8 = try erReadMainRepo("Sources/CloudDriveSync/SyncService.swift")
    let janitorIdx8 = execSrc8.range(of: "janitor.sweepOrphanPayloads()")
    let loopIdx8 = execSrc8.range(of: "while !Task.isCancelled")
    try expect(erOccurrences(execSrc8, "try? reconcileStrandedMirrorRows()") == 1
        && erOccurrences(execSrc8, "try? sweepDormantDeletedPayloadBackups()") == 1
        && janitorIdx8 != nil && loopIdx8 != nil
        && execSrc8.distance(from: execSrc8.startIndex, to: janitorIdx8!.lowerBound)
            < execSrc8.distance(from: execSrc8.startIndex, to: loopIdx8!.lowerBound)
        && erOccurrences(syncSvcSrc8, "useSyncV2Scheduling: Bool = false") == 1,
        "T-8: DEF-176/171 两 sweep 均 fail-open try? 接线；PayloadJanitor 接线位于 while 消费循环之前且被 useSyncV2Scheduling 默认 false 门控（DEF-172/DEF-173 留缝现状锁定）")

    // ─────────────────────────────────────────────────────────────
    // T-9：store dormant+零调用点锁定（静态锚）——Sources 全量（两跳排除定义文件，教训 #65）
    //     DeletedPayloadBackupStore( 生产调用点计数==0 + 定义点 public final class 计数==1
    //     （文件仍在 dormant 保留）+ Package.swift 含 CloudDriveRecovery（R-b① 不摘模块）。
    //     锚串亲验（开工 grep）：调用点==0/定义点==1/Package.swift 计数==2（≥1 口径）。
    //     防恒真触发器：store 文件被删 → 定义点计数 0 红；调用点复活 → 计数!=0 红。
    // ─────────────────────────────────────────────────────────────
    let mainSourcesRoot9 = URL(fileURLWithPath: erMainRepoRoot).appendingPathComponent("Sources")
    var callSites9 = 0
    var scanned9 = 0
    if let enumerator9 = FileManager.default.enumerator(atPath: mainSourcesRoot9.path) {
        for case let rel9 as String in enumerator9 {
            guard rel9.hasSuffix(".swift") else { continue }
            // 两跳排除定义文件自身（教训 #65：定义点非调用点）。
            guard rel9 != "CloudDriveRecovery/DeletedPayloadBackupStore.swift" else { continue }
            guard let content9 = try? String(contentsOfFile: mainSourcesRoot9.appendingPathComponent(rel9).path,
                                             encoding: .utf8) else { throw ExpiredReclaimFailure(description: "DEF-154: 源码不可读 \(mainSourcesRoot9.appendingPathComponent(rel9).path)") }  // DEF-154
            scanned9 += 1
            callSites9 += erOccurrences(content9, "DeletedPayloadBackupStore(")
        }
    }
    let storeDefSrc9 = try erReadMainRepo("Sources/CloudDriveRecovery/DeletedPayloadBackupStore.swift")
    let packageSrc9 = try erReadMainRepo("Package.swift")
    try expect(scanned9 > 0 && callSites9 == 0
        && erOccurrences(storeDefSrc9, "public final class DeletedPayloadBackupStore") == 1
        && packageSrc9.contains("CloudDriveRecovery"),
        "T-9: store dormant 锁定——DeletedPayloadBackupStore( 生产调用点计数==0（两跳排除定义文件，扫描 \(scanned9) 文件）+ 定义点计数==1（文件仍在）+ Package.swift 含 CloudDriveRecovery（AD-89 R-b① dormant 保留裁决）")

    // ─────────────────────────────────────────────────────────────
    // T-10：O-07 无恢复副本语义锁定（静态锚，断言行代码而非文档）——
    //     墓碑 INSERT 列 recovery_payload_id 显式 NULL、retention_until=deleted_at（零窗口）；
    //     O-07 取消「本地恢复副本 + 30 天保留」，删除即删除。
    //     PayloadJanitor 阈值 2h 严格小于（mtime < now-2h，等于 2h 不删）。
    //     防恒真触发器：恢复副本列复活 → 红；零窗口改宽限 → 红；阈值放宽 → 红。
    // ─────────────────────────────────────────────────────────────
    let committerSrc10 = try erReadMainRepo("Sources/CloudDriveSync/Queue/SyncGenerationCommitter.swift")
    let janitorSrc10 = try erReadMainRepo("Sources/CloudDriveSync/Queue/PayloadJanitor.swift")
    try expect(erOccurrences(committerSrc10, "recovery_payload_id, retention_until)") == 2
        && erOccurrences(committerSrc10, "VALUES (?,?,?,?,?,?,?,0,NULL,?);") == 1
        && erOccurrences(committerSrc10, "retention_until=deleted_at（零窗口=O-07）") == 1
        && erOccurrences(janitorSrc10, "addingTimeInterval(-7200)") == 1,
        "T-10: O-07 语义锁定——墓碑 INSERT 两路径（单项 + 目录级联）均无恢复副本（recovery_payload_id NULL）+ retention_until 零窗口；PayloadJanitor 孤儿阈值严格 >2h（R-4 O-07 权威）")

    // ─────────────────────────────────────────────────────────────
    // T-11：断网安全——storageClient=nil 形态下 archive 照常执行（无网络依赖，纯 DB+本地文件，
    //     D.5.2 T-11 复刻）。防恒真触发器：archive 内引入 storage 依赖 → nil 时跳过/抛错 → 红。
    // ─────────────────────────────────────────────────────────────
    let vault11 = "d53_t11-\(UUID().uuidString)"
    let dir11 = CloudDrivePaths.vaultDirectory(for: vault11)
    defer { try? FileManager.default.removeItem(at: dir11) }
    let obj11 = "obj-d53t11-\(UUID().uuidString)"
    let svc11 = try makeService(vault: vault11)
    let committer11 = SyncGenerationCommitter(syncDatabase: svc11.syncDatabase!, vaultId: vault11)
    _ = try committer11.commitDelete(objectId: obj11, parentId: nil, name: "t11.txt",
                                     isDirectory: false, remotePath: "/t11.txt",
                                     expectedBaseETag: "\"e11\"")
    try svc11.confirmTombstoneRemoteDeleted(objectId: obj11)
    try retireSyntheticDeleteIntent(svc11, objectId: obj11)
    // storageClient=nil（断网/无探测能力）：archive 纯 DB+本地文件，无网络依赖。
    try require(svc11.getStorageClient() == nil, "T-11 pre: storageClient=nil（断网形态）")
    svc11.archiveConfirmedTombstones()
    let handle11 = try svc11.syncDatabase!.getHandle()
    try expect(try erScalarInt64(handle11,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault11)' AND object_id='\(obj11)';") == 0
        && erScalarInt64(handle11,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault11)' AND object_id='\(obj11)';") == 0,
        "T-11: 断网（storageClient=nil）archive 照常执行——墓碑+sync_items 'deleted' 行物理清理（无网络依赖，纯 DB+本地文件）")

    // ─────────────────────────────────────────────────────────────
    // T-12：幂等空转+RESTRICT 容错（D.5.2 T-3/T-10 复刻）——
    //     ①空集（零 confirmed 墓碑）archive 连跑两次：无行变化无抛错，被引用 generation payload
    //       零误删（deletePayloadIfUnreferenced 零调用可观察代理）；
    //     ②RESTRICT 阻塞：父对象 P（confirmed+deleted）有未确认子孙 C（parent_id 引用 FK RESTRICT
    //       滞留）→ P 走 skippedCount 路径保留；同 pass 独立 confirmed 兄弟 Q 照常清理
    //       （per-object do-catch 容错，其余对象不受影响）。
    //     防恒真触发器：空集 guard 删 → 后续逻辑异常/计数错 → 红；per-object 容错改全事务回滚 →
    //     其余对象未清理 → 红。
    // ─────────────────────────────────────────────────────────────
    // ① 空集幂等空转（含被引用 generation payload 保护代理）
    let vault12A = "d53_t12a-\(UUID().uuidString)"
    let dir12A = CloudDrivePaths.vaultDirectory(for: vault12A)
    defer { try? FileManager.default.removeItem(at: dir12A) }
    let obj12A = "obj-d53t12a-\(UUID().uuidString)"
    let svc12A = try makeService(vault: vault12A)
    let committer12A = SyncGenerationCommitter(syncDatabase: svc12A.syncDatabase!, vaultId: vault12A)
    let content12A = Data("REQ001-D.5.3 T-12 idempotent empty payload".utf8)
    let payloadURL12A = root.appendingPathComponent("t12a-\(UUID().uuidString).bin")
    try content12A.write(to: payloadURL12A)
    _ = try committer12A.commitGeneration(payloadURL: payloadURL12A, objectId: obj12A, parentId: nil,
                                          name: "t12a.txt", isDirectory: false, remotePath: "/t12a.txt",
                                          operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let sha12A = SHA256.hash(data: content12A).map { String(format: "%02x", $0) }.joined()
    let shaPath12A = SyncGenerationCommitter.payloadPath(forSha: sha12A, vaultId: vault12A)
    svc12A.archiveConfirmedTombstones()
    svc12A.archiveConfirmedTombstones()
    let handle12A = try svc12A.syncDatabase!.getHandle()
    let t12Empty = try erScalarInt64(handle12A,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault12A)';") == 0
        && erScalarInt64(handle12A,
        "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vault12A)' AND object_id='\(obj12A)';") == 1
        && FileManager.default.fileExists(atPath: shaPath12A)

    // ② RESTRICT 阻塞容错：P confirmed+deleted（archive 目标），C 未确认子孙（parent_id FK 引用滞留）
    let vault12B = "d53_t12b-\(UUID().uuidString)"
    let dir12B = CloudDrivePaths.vaultDirectory(for: vault12B)
    defer { try? FileManager.default.removeItem(at: dir12B) }
    let obj12P = "obj-d53t12p-\(UUID().uuidString)"  // 父目录（confirmed+deleted → RESTRICT 被阻塞）
    let obj12C = "obj-d53t12c-\(UUID().uuidString)"  // 未确认子孙（parent_id=obj12P，FK RESTRICT 滞留锚）
    let obj12Q = "obj-d53t12q-\(UUID().uuidString)"  // 独立 confirmed 兄弟（对照组=照常清理）
    let svc12B = try makeService(vault: vault12B)
    let committer12B = SyncGenerationCommitter(syncDatabase: svc12B.syncDatabase!, vaultId: vault12B)
    // P 目录对象先行落行（resolveParentId 需要父行存在才绑真实 parent_id FK）。
    _ = try committer12B.commitDelete(objectId: obj12P, parentId: nil, name: "t12dir",
                                      isDirectory: true, remotePath: "/t12dir",
                                      expectedBaseETag: "\"e12p\"")
    // C 子孙：parent_id=obj12P 真实 FK 绑定；remote_path 故意不在 P 的 LIKE 级联前缀下
    // （/t12unrelated-c.txt 不命中 /t12dir/% → confirm P 的目录级联不翻转 C，C 保持未确认滞留）。
    _ = try committer12B.commitDelete(objectId: obj12C, parentId: obj12P, name: "t12unrelated-c.txt",
                                      isDirectory: false, remotePath: "/t12unrelated-c.txt",
                                      expectedBaseETag: "\"e12c\"")
    _ = try committer12B.commitDelete(objectId: obj12Q, parentId: nil, name: "t12q.txt",
                                      isDirectory: false, remotePath: "/t12q.txt",
                                      expectedBaseETag: "\"e12q\"")
    try svc12B.confirmTombstoneRemoteDeleted(objectId: obj12P)
    try retireSyntheticDeleteIntent(svc12B, objectId: obj12P)
    try svc12B.confirmTombstoneRemoteDeleted(objectId: obj12Q)
    try retireSyntheticDeleteIntent(svc12B, objectId: obj12Q)
    let handle12B = try svc12B.syncDatabase!.getHandle()
    try require(try erScalarInt64(handle12B,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault12B)' AND object_id='\(obj12C)' AND parent_id='\(obj12P)';") == 1,
        "T-12 pre: 子孙行 parent_id FK 真实绑定（RESTRICT 造形成功）")
    svc12B.archiveConfirmedTombstones()
    let t12Restrict = try erScalarInt64(handle12B,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault12B)' AND object_id='\(obj12P)';") == 1
        && erScalarInt64(handle12B,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault12B)' AND object_id='\(obj12P)';") == 1
        && erScalarInt64(handle12B,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault12B)' AND object_id='\(obj12C)';") == 1
        && erScalarInt64(handle12B,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault12B)' AND object_id='\(obj12C)';") == 1
        && erScalarInt64(handle12B,
        "SELECT COUNT(*) FROM sync_tombstones WHERE vault_id='\(vault12B)' AND object_id='\(obj12Q)';") == 0
        && erScalarInt64(handle12B,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault12B)' AND object_id='\(obj12Q)';") == 0
    try expect(t12Empty && t12Restrict,
        "T-12: 幂等空转+RESTRICT 容错——空集连跑两次无行变化无抛错且被引用 payload 零误删（零调用代理）；子孙滞留父对象走 skippedCount 路径保留（FK RESTRICT 容错），独立 confirmed 兄弟照常清理（per-object 容错不回滚）")

    print("ExpiredPhysicalReclaimRegression: \(checks) passed")
}
