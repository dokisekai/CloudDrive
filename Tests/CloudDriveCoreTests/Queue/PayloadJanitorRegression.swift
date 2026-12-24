//
//  PayloadJanitorRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.4.2「孤儿 payload 清理（>2h 无主）」回归（分析 §7 T-1~T-14 全清单，AD-90 基线）。
//    AC-1 清扫（spec §5 第 2 条：不在 DB 且 mtime>2h 的无主临时文件才允许物理删除）：
//    T-1   黄金路径：双池孤儿>2h 被删（生产真实形态，commitGeneration 四写落库，教训 #62）
//    T-7   mtime 阈值边界（=2h 整不删，>2h 删；严格 mtime < now-2h）
//    T-9   空库幂等（六表空集合为空集不崩溃，孤儿正常删）
//    T-10  目录不存在幂等（两池目录缺省无抛错、计数==0）
//    T-12  共享 payload 不误删（refcount>1：删一行仍保护，集合键空才删）
//    AC-2 保护（宁可漏删不可误删，fail-closed 三段铁律）：
//    T-2   item_generations 引用保护（sha 轨，payload_path basename 集命中）
//    T-3   WAL 在途引用保护（UUID 轨，'committed'+'sending' 双相位 payload_id 集命中）
//    T-4   legacy 引用保护（sync_metadata.local_path IN 查询键命中，R-g①）
//    T-5   legacy 查询失败 fail-closed（(try?) ?? true 视为受保护，Payloads 池不受影响）
//    T-6   mtime≤2h 不删（写中防护，§5.2）
//    T-8   TOCTOU 二次校验（快照后删除前经 commitGeneration 补落引用 → 跳过，§5.3）
//    T-11  cancelled 行 payload 非孤儿（拦截键在 generation 行 payload_path，R-f①）
//    AC-3/AC-4 接线与门控（静态锚，T-CR-10/T-CR-12 同型先例）：
//    T-13  接线点可达性（WALExecution 含 sweep 调用，位于 reconcileStaleTombstones 后、while 前）
//    T-14  flag=false 不可达（Scheduling 双轨分流行未改，现网零行为变更）
//

import Foundation
import SQLite3
import CryptoKit
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import CloudDriveSync

private struct PayloadJanitorFailure: Error, CustomStringConvertible {
    let description: String
}

/// Payload 清洁工回归入口（由 main.swift 两处注册块调用）。
public func runPayloadJanitorRegressionTests() throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw PayloadJanitorFailure(description: description) }
        checks += 1
        print("  [PayloadJanitor] PASSED: \(description)")
    }

    print("\n========================================")
    print("  Running Payload Janitor Regressions (REQ001-D.4.2)")
    print("========================================")

    // ── 夹具：临时 sync_v2.db + ensure 六表（对齐 PayloadDedupRegression 范式）──
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-d42-janitor-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let dbURL = root.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    // sha256 计算助手（与生产 resolveSha256 同算法 CryptoKit SHA256）。
    func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    // 池路径助手（R-a② 双池共址：同一 vault 目录下 pending_uploads 与 Payloads）。
    func vaultDir(_ vault: String) -> URL { CloudDrivePaths.vaultDirectory(for: vault) }
    func stagingDir(_ vault: String) -> URL {
        vaultDir(vault).appendingPathComponent("pending_uploads", isDirectory: true)
    }
    func payloadsDir(_ vault: String) -> URL {
        vaultDir(vault).appendingPathComponent("Payloads", isDirectory: true)
    }

    // 健康 legacy metadata store 助手（独立 db URL，每用例键空间隔离；不触生产默认路径）。
    func makeHealthyStore(_ tag: String) -> SyncMetadataStore {
        SyncMetadataStore(metadataURL: root.appendingPathComponent("meta-\(tag).db"))
    }

    // 种子助手：payloadURL 投 staging 池（生产 PendingContentStager 形态，教训 #62），
    // 经 commitGeneration 四写落库（sync_items+item_generations+WAL phase='committed'+change_log），
    // 事务后 best-effort copy relocate 至 Payloads/<sha256>（E.3.1 content-addressed）。
    // 返回 (receipt, stagingURL, shaHex)。
    func seedCommit(vault: String, content: Data, tag: String) throws -> (CommitReceipt, URL, String) {
        let dir = stagingDir(vault)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let payloadURL = dir.appendingPathComponent("\(UUID().uuidString).bin")
        try content.write(to: payloadURL)
        let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
        let receipt = try committer.commitGeneration(
            payloadURL: payloadURL, objectId: "obj-\(tag)-\(UUID().uuidString)", parentId: nil,
            name: "\(tag).txt", isDirectory: false, remotePath: "/\(tag).txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        return (receipt, payloadURL, sha256Hex(content))
    }

    // mtime 回拨助手（POSIX setAttributes，对齐 VFSEncryption:180-181 先例）。
    func rewindMtime(_ url: URL, secondsAgo: TimeInterval) throws {
        try FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSinceNow: -secondsAgo)], ofItemAtPath: url.path)
    }

    // 手工孤儿投放助手（无 DB 行的纯物理文件）。
    func dropOrphan(_ dir: URL, name: String, content: Data = Data("d42 orphan bytes".utf8)) throws -> URL {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let url = dir.appendingPathComponent(name)
        try content.write(to: url)
        return url
    }

    // SQL exec 助手（root sync_v2 handle，UPDATE/DELETE 夹具造态用）。
    func execSQL(_ sql: String) throws {
        let stmt = try SQLiteStatement(db: handle, sql: sql)
        let code = stmt.step()
        guard code == SQLITE_DONE || code == SQLITE_ROW else {
            throw PayloadJanitorFailure(description: "execSQL failed (SQLite \(code)): \(sql)")
        }
    }

    // ─────────────────────────────────────────────────────────────
    // T-1：黄金路径——双池孤儿>2h 被删（生产真实形态）
    //   commitGeneration 落 createFile（payload 真实写入 staging 池 UUID 文件）→ 模拟 WAL succeeded
    //   使 UUID 源文件脱 WAL 保护 → 双池各投一个无 DB 行纯孤儿 → mtime 全部回拨 3h → sweep。
    // ─────────────────────────────────────────────────────────────
    let vaultT1 = "vault-d42-t1-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(at: vaultDir(vaultT1)) }
    let storeT1 = makeHealthyStore("t1")
    let contentT1 = Data("REQ001-D.4.2 T-1 golden path content".utf8)
    let (r1, stagingURL1, sha1) = try seedCommit(vault: vaultT1, content: contentT1, tag: "t1")
    // 模拟远端确认成功：WAL phase='succeeded'（分析 §7 允许的等价造态之一）。
    try execSQL("UPDATE sync_operations_wal SET phase='succeeded' WHERE vault_id='\(vaultT1)' AND operation_id='\(r1.operationId)';")
    let orphanStaging1 = try dropOrphan(stagingDir(vaultT1), name: "orphan-staging-\(UUID().uuidString).bin")
    let orphanPayloads1 = try dropOrphan(payloadsDir(vaultT1), name: "orphan-payloads-\(UUID().uuidString).bin")
    let shaPath1 = URL(fileURLWithPath: SyncGenerationCommitter.payloadPath(forSha: sha1, vaultId: vaultT1))
    for url in [stagingURL1, orphanStaging1, orphanPayloads1, shaPath1] {
        try rewindMtime(url, secondsAgo: 3 * 3600)
    }
    let result1 = try PayloadJanitor(syncDatabase: connection, vaultId: vaultT1,
                                     legacyMetadataStore: storeT1).sweepOrphanPayloads()
    try expect(!FileManager.default.fileExists(atPath: orphanStaging1.path),
               "T-1: staging 池无 DB 行孤儿（mtime>2h）已被物理删除（AC-1）")
    try expect(!FileManager.default.fileExists(atPath: orphanPayloads1.path),
               "T-1b: Payloads 池无 DB 行孤儿（mtime>2h）已被物理删除（AC-1）")
    try expect(result1.stagingDeleted >= 1 && result1.payloadsDeleted >= 1,
               "T-1c: 双池删除计数覆盖孤儿（staging=\(result1.stagingDeleted)，payloads=\(result1.payloadsDeleted)）")
    try expect(FileManager.default.fileExists(atPath: shaPath1.path),
               "T-1d: generation 行 payload_path 引用的 sha 文件仍被保护未删（R-d① 集合键）")

    // ─────────────────────────────────────────────────────────────
    // T-2：item_generations 引用保护（sha 轨，WAL 'committed' 在途不脱保护）
    // ─────────────────────────────────────────────────────────────
    let vaultT2 = "vault-d42-t2-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(at: vaultDir(vaultT2)) }
    let storeT2 = makeHealthyStore("t2")
    let contentT2 = Data("REQ001-D.4.2 T-2 generation referenced content".utf8)
    _ = try seedCommit(vault: vaultT2, content: contentT2, tag: "t2")
    let shaPath2 = URL(fileURLWithPath: SyncGenerationCommitter.payloadPath(forSha: sha256Hex(contentT2), vaultId: vaultT2))
    try rewindMtime(shaPath2, secondsAgo: 3 * 3600)
    _ = try PayloadJanitor(syncDatabase: connection, vaultId: vaultT2,
                           legacyMetadataStore: storeT2).sweepOrphanPayloads()
    try expect(FileManager.default.fileExists(atPath: shaPath2.path),
               "T-2: sha 文件 basename ∈ generation payload_path 集命中保护，未被删除（AC-2/R-a②）")

    // ─────────────────────────────────────────────────────────────
    // T-3：WAL 在途引用保护（UUID 轨，'committed'+'sending' 双相位）
    // ─────────────────────────────────────────────────────────────
    let vaultT3 = "vault-d42-t3-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(at: vaultDir(vaultT3)) }
    let storeT3 = makeHealthyStore("t3")
    let (r3a, stagingURL3a, _) = try seedCommit(vault: vaultT3, content: Data("d42 t3 content A".utf8), tag: "t3a")
    let (r3b, stagingURL3b, _) = try seedCommit(vault: vaultT3, content: Data("d42 t3 content B".utf8), tag: "t3b")
    // 第二条经 claimWAL CAS 转 'sending' 相位（模拟执行器领取在途）。
    let claimed3b = try SyncOperationsWALQueue(syncDatabase: connection, vaultId: vaultT3)
        .claimWAL(operationId: r3b.operationId)
    try expect(claimed3b != nil, "T-3-prep: claimWAL CAS 成功将第二条 WAL 转入 'sending' 相位")
    try rewindMtime(stagingURL3a, secondsAgo: 3 * 3600)
    try rewindMtime(stagingURL3b, secondsAgo: 3 * 3600)
    _ = try PayloadJanitor(syncDatabase: connection, vaultId: vaultT3,
                           legacyMetadataStore: storeT3).sweepOrphanPayloads()
    try expect(FileManager.default.fileExists(atPath: stagingURL3a.path),
               "T-3: WAL 'committed' 相位 payload_id 引用的 staging 文件被保护未删（AC-2）")
    try expect(FileManager.default.fileExists(atPath: stagingURL3b.path),
               "T-3b: WAL 'sending' 相位 payload_id 引用的 staging 文件被保护未删（AC-2）")

    // ─────────────────────────────────────────────────────────────
    // T-4：legacy 引用保护（sync_metadata.local_path，R-g① IN 查询键）
    // ─────────────────────────────────────────────────────────────
    let vaultT4 = "vault-d42-t4-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(at: vaultDir(vaultT4)) }
    let metaURL4 = root.appendingPathComponent("meta-t4.db")
    let storeT4 = SyncMetadataStore(metadataURL: metaURL4)
    let orphan4 = try dropOrphan(stagingDir(vaultT4), name: "\(UUID().uuidString).bin")
    // 经 SQL INSERT 写入 legacy sync_metadata.local_path=孤儿全路径（分析 §7 授权的造态通道，
    // 对齐 referencesLocalPathsPersistent 的 local_path IN 查询键；写的是 legacy 表非 sync_items）。
    let metaConn4 = SQLiteConnection(dbPath: metaURL4)
    let metaHandle4 = try metaConn4.getHandle()
    let ins4 = try SQLiteStatement(db: metaHandle4, sql: """
        INSERT INTO sync_metadata(file_id, name, parent_id, sync_status, local_path)
        VALUES ('t4-orphan', 'orphan.bin', 'ROOT', 'pendingUpload', ?);
        """)
    ins4.bindText(orphan4.path, at: 1)
    let insertCode4 = ins4.step()
    guard insertCode4 == SQLITE_DONE else {
        let message = String(cString: sqlite3_errmsg(metaHandle4))
        throw PayloadJanitorFailure(description: "T-4-prep: legacy metadata INSERT failed (SQLite \(insertCode4)): \(message)")
    }
    metaConn4.close()
    try expect(try storeT4.getMetadataPersistent(fileId: "t4-orphan")?.localPath == orphan4.path,
               "T-4-prep: legacy metadata local_path 已持久化且可被独立连接读取")
    // contentsOfDirectory 在 macOS 会把 /var 解析为 /private/var；保护查询必须
    // 将这种同文件路径别名视为引用，不能因字符串不同而删除在途字节。
    try rewindMtime(orphan4, secondsAgo: 3 * 3600)
    _ = try PayloadJanitor(syncDatabase: connection, vaultId: vaultT4,
                           legacyMetadataStore: storeT4).sweepOrphanPayloads()
    try expect(FileManager.default.fileExists(atPath: orphan4.path),
               "T-4: legacy sync_metadata.local_path 引用的 staging 文件被保护未删（R-g①/AC-2）")

    // ─────────────────────────────────────────────────────────────
    // T-5：legacy 查询失败 fail-closed（(try?) ?? true，CacheRegression T-17 先例夹具）
    //   .db 路径造目录使 open 失败 → schemaError → referencesLocalPathsPersistent 抛错
    //   → janitor 视为受保护跳过；Payloads 池（纯 sync_v2 池）不受影响照常清扫。
    // ─────────────────────────────────────────────────────────────
    let vaultT5 = "vault-d42-t5-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(at: vaultDir(vaultT5)) }
    let brokenMetaURL5 = root.appendingPathComponent("broken-t5.db")
    try FileManager.default.createDirectory(at: brokenMetaURL5, withIntermediateDirectories: true)
    let brokenStoreT5 = SyncMetadataStore(metadataURL: brokenMetaURL5)
    let orphanStaging5 = try dropOrphan(stagingDir(vaultT5), name: "\(UUID().uuidString).bin")
    let orphanPayloads5 = try dropOrphan(payloadsDir(vaultT5), name: "\(UUID().uuidString).bin")
    try rewindMtime(orphanStaging5, secondsAgo: 3 * 3600)
    try rewindMtime(orphanPayloads5, secondsAgo: 3 * 3600)
    let result5 = try PayloadJanitor(syncDatabase: connection, vaultId: vaultT5,
                                     legacyMetadataStore: brokenStoreT5).sweepOrphanPayloads()
    try expect(FileManager.default.fileExists(atPath: orphanStaging5.path),
               "T-5: legacy 查询失败 fail-closed——staging 池孤儿按受保护跳过未删（R-g①/§5.4）")
    try expect(!FileManager.default.fileExists(atPath: orphanPayloads5.path),
               "T-5b: Payloads 池（纯 sync_v2 池）不受 legacy fail-closed 影响，孤儿正常删除")
    try expect(result5.stagingDeleted == 0 && result5.payloadsDeleted == 1,
               "T-5c: 计数印证（staging=0 整池跳过，payloads=1 孤儿删除）")

    // ─────────────────────────────────────────────────────────────
    // T-6：mtime≤2h 不删（阈值下界——刚写入的写中文件 mtime≈now 恒不过阈值，§5.2）
    // ─────────────────────────────────────────────────────────────
    let vaultT6 = "vault-d42-t6-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(at: vaultDir(vaultT6)) }
    let storeT6 = makeHealthyStore("t6")
    let orphan6 = try dropOrphan(payloadsDir(vaultT6), name: "\(UUID().uuidString).bin")  // mtime=now 不回拨
    _ = try PayloadJanitor(syncDatabase: connection, vaultId: vaultT6,
                           legacyMetadataStore: storeT6).sweepOrphanPayloads()
    try expect(FileManager.default.fileExists(atPath: orphan6.path),
               "T-6: mtime=now（未过 2h 阈值）的孤儿不被删除（写中防护，R-c①/§5.2）")

    // ─────────────────────────────────────────────────────────────
    // T-7：mtime 阈值边界（严格 mtime < now-2h：未过不删，已过删）
    //   分析原文 ±1s 边界；实测用 ±60s 放宽吸收「投放→sweep」毫秒级时钟漂移，语义等价。
    // ─────────────────────────────────────────────────────────────
    let vaultT7 = "vault-d42-t7-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(at: vaultDir(vaultT7)) }
    let storeT7 = makeHealthyStore("t7")
    let orphanBefore7 = try dropOrphan(payloadsDir(vaultT7), name: "before-\(UUID().uuidString).bin")
    let orphanAfter7 = try dropOrphan(payloadsDir(vaultT7), name: "after-\(UUID().uuidString).bin")
    try rewindMtime(orphanBefore7, secondsAgo: 7140)  // 2h-60s（未过阈值）
    try rewindMtime(orphanAfter7, secondsAgo: 7260)   // 2h+60s（已过阈值）
    _ = try PayloadJanitor(syncDatabase: connection, vaultId: vaultT7,
                           legacyMetadataStore: storeT7).sweepOrphanPayloads()
    try expect(FileManager.default.fileExists(atPath: orphanBefore7.path),
               "T-7: mtime=now-2h 以内（未过阈值）的孤儿不被删除（严格 < 下界，R-c①）")
    try expect(!FileManager.default.fileExists(atPath: orphanAfter7.path),
               "T-7b: mtime=now-2h 以外（已过阈值）的孤儿已被删除（AC-1）")

    // ─────────────────────────────────────────────────────────────
    // T-8：TOCTOU 二次校验（§5.3，snapshotObserver 测试缝）
    //   t0 快照加载时 sha-basename 孤儿无引用（候选删除）→ observer 在快照后、删除前
    //   经 commitGeneration 补落一条引用同 basename 的 generation 行（模拟并发 commit）
    //   → 删除前重读集合命中新引用 → 跳过。
    // ─────────────────────────────────────────────────────────────
    let vaultT8 = "vault-d42-t8-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(at: vaultDir(vaultT8)) }
    let storeT8 = makeHealthyStore("t8")
    let contentT8 = Data("REQ001-D.4.2 T-8 toc-tou race content".utf8)
    let sha8 = sha256Hex(contentT8)
    // 手工投放 sha-basename 孤儿（无 DB 行；relocate 届时因目标已存在跳过 copy 不覆盖）。
    let orphan8 = try dropOrphan(payloadsDir(vaultT8), name: sha8, content: contentT8)
    try rewindMtime(orphan8, secondsAgo: 3 * 3600)
    var observerFired8 = false
    // snapshotObserver 经 public init 参数注入（属性本身 internal 测试不可赋值；生产接线用默认 nil）。
    let janitorT8 = PayloadJanitor(syncDatabase: connection, vaultId: vaultT8,
                                   legacyMetadataStore: storeT8,
                                   snapshotObserver: {
        observerFired8 = true
        // 模拟并发 commit：补落 generation 行（payload_path basename == 孤儿 basename sha8）。
        _ = try seedCommit(vault: vaultT8, content: contentT8, tag: "t8")
    })
    let result8 = try janitorT8.sweepOrphanPayloads()
    try expect(observerFired8, "T-8-prep: snapshotObserver 测试缝在快照后删除前确实触发")
    try expect(FileManager.default.fileExists(atPath: orphan8.path),
               "T-8: 删除前二次校验命中快照后新落入的 generation 引用，孤儿被跳过未删（§5.3/AC-2）")
    try expect(result8.payloadsDeleted == 0,
               "T-8b: Payloads 池删除计数==0（重读集合保护生效，宁可漏删不可误删）")

    // ─────────────────────────────────────────────────────────────
    // T-9：空库幂等（全新 vaultId 六表空集，孤儿仍正常删除不崩溃，§5.5）
    // ─────────────────────────────────────────────────────────────
    let vaultT9 = "vault-d42-t9-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(at: vaultDir(vaultT9)) }
    let storeT9 = makeHealthyStore("t9")
    let orphan9 = try dropOrphan(payloadsDir(vaultT9), name: "\(UUID().uuidString).bin")
    try rewindMtime(orphan9, secondsAgo: 3 * 3600)
    let result9 = try PayloadJanitor(syncDatabase: connection, vaultId: vaultT9,
                                     legacyMetadataStore: storeT9).sweepOrphanPayloads()
    try expect(!FileManager.default.fileExists(atPath: orphan9.path),
               "T-9: 空库（保护集为空集）孤儿正常删除，无抛错（AC-1/§5.5）")
    try expect(result9.payloadsDeleted == 1,
               "T-9b: 空库删除计数==1（函数返回计数>0 印证）")

    // ─────────────────────────────────────────────────────────────
    // T-10：空目录/目录不存在幂等（两池目录缺省 → catch 跳过返回 0，§5.5）
    // ─────────────────────────────────────────────────────────────
    let vaultT10 = "vault-d42-t10-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(at: vaultDir(vaultT10)) }
    let storeT10 = makeHealthyStore("t10")
    // 不创建 pending_uploads / Payloads 目录（vaultDir 本身亦不创建）。
    let result10 = try PayloadJanitor(syncDatabase: connection, vaultId: vaultT10,
                                      legacyMetadataStore: storeT10).sweepOrphanPayloads()
    try expect(result10.stagingDeleted == 0 && result10.payloadsDeleted == 0,
               "T-10: 两池目录不存在时无抛错幂等跳过，计数==0（AC-1/§5.5）")

    // ─────────────────────────────────────────────────────────────
    // T-11：cancelled 行 payload 非孤儿（R-f①：拦截键在 generation 行 payload_path）
    //   commitGeneration → UPDATE WAL phase='cancelled'（模拟 D.6.1.2 产物）→
    //   generation 行保留（is_dirty=1）→ sha 文件回拨 3h → sweep → 命中保护。
    // ─────────────────────────────────────────────────────────────
    let vaultT11 = "vault-d42-t11-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(at: vaultDir(vaultT11)) }
    let storeT11 = makeHealthyStore("t11")
    let contentT11 = Data("REQ001-D.4.2 T-11 cancelled WAL content".utf8)
    let (r11, _, sha11) = try seedCommit(vault: vaultT11, content: contentT11, tag: "t11")
    try execSQL("UPDATE sync_operations_wal SET phase='cancelled' WHERE vault_id='\(vaultT11)' AND operation_id='\(r11.operationId)';")
    let shaPath11 = URL(fileURLWithPath: SyncGenerationCommitter.payloadPath(forSha: sha11, vaultId: vaultT11))
    try rewindMtime(shaPath11, secondsAgo: 3 * 3600)
    _ = try PayloadJanitor(syncDatabase: connection, vaultId: vaultT11,
                           legacyMetadataStore: storeT11).sweepOrphanPayloads()
    try expect(FileManager.default.fileExists(atPath: shaPath11.path),
               "T-11: cancelled WAL 的 payload 经 generation 行 payload_path 键命中保护未删（R-f①/AC-2）")

    // ─────────────────────────────────────────────────────────────
    // T-12：共享 payload 不误删（refcount>1 场景，集合键语义 R-d①）
    //   两次 commitGeneration 同内容（sha256 相同）落两行 generation 同 payload_path →
    //   删其一（SQL DELETE 单行，分析 §7 授权的夹具操作）→ 仍保护；再删第二行 → 集合键空删除。
    // ─────────────────────────────────────────────────────────────
    let vaultT12 = "vault-d42-t12-\(UUID().uuidString)"
    defer { try? FileManager.default.removeItem(at: vaultDir(vaultT12)) }
    let storeT12 = makeHealthyStore("t12")
    let contentT12 = Data("REQ001-D.4.2 T-12 shared payload content".utf8)
    let (r12a, _, sha12) = try seedCommit(vault: vaultT12, content: contentT12, tag: "t12a")
    let (r12b, _, _) = try seedCommit(vault: vaultT12, content: contentT12, tag: "t12b")
    let shaPath12 = URL(fileURLWithPath: SyncGenerationCommitter.payloadPath(forSha: sha12, vaultId: vaultT12))
    try rewindMtime(shaPath12, secondsAgo: 3 * 3600)
    let janitorT12 = PayloadJanitor(syncDatabase: connection, vaultId: vaultT12,
                                    legacyMetadataStore: storeT12)
    // 删第一行 generation（引用计数隐式 2→1）：另一行 payload_path 键仍命中保护。
    try execSQL("DELETE FROM item_generations WHERE vault_id='\(vaultT12)' AND generation_id='\(r12a.generationId)';")
    _ = try janitorT12.sweepOrphanPayloads()
    try expect(FileManager.default.fileExists(atPath: shaPath12.path),
               "T-12: 删其一 generation 行后共享 sha 文件仍被另一行引用保护未删（R-d①/AC-2）")
    // 删第二行 generation（引用计数 1→0）：集合键空且 mtime 过阈值 → 删除。
    try execSQL("DELETE FROM item_generations WHERE vault_id='\(vaultT12)' AND generation_id='\(r12b.generationId)';")
    _ = try janitorT12.sweepOrphanPayloads()
    try expect(!FileManager.default.fileExists(atPath: shaPath12.path),
               "T-12b: 全部引用 generation 行删除后共享 sha 文件已被物理删除（AC-1）")

    // ─────────────────────────────────────────────────────────────
    // T-13：接线点可达性（静态锚，T-CR-10 :440-446 同型先例，#file 定位）
    //   WALExecution 含 sweepOrphanPayloads 调用，且执行序位于
    //   reconcileStaleTombstones 之后、while 消费循环之前（对齐 D.4.1 AC-4 执行序）。
    // ─────────────────────────────────────────────────────────────
    let executionPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/PayloadJanitorRegression.swift",
        with: "Sources/CloudDriveSync/SyncService+WALExecution.swift")
    guard let execSource = try? String(contentsOfFile: executionPath, encoding: .utf8) else {
        throw PayloadJanitorFailure(description: "T-13: cannot read WALExecution source at \(executionPath)")
    }
    try expect(execSource.contains("sweepOrphanPayloads()"),
               "T-13: WALExecution 含 sweepOrphanPayloads 调用（接线点可达，AC-4/R-b①）")
    let rangeReconcile = execSource.range(of: "await reconcileStaleTombstones()")
    let rangeJanitor = execSource.range(of: "sweepOrphanPayloads()")
    let rangeWhile = execSource.range(of: "while !Task.isCancelled")
    try expect(rangeReconcile != nil && rangeJanitor != nil && rangeWhile != nil
               && rangeReconcile!.lowerBound < rangeJanitor!.lowerBound
               && rangeJanitor!.lowerBound < rangeWhile!.lowerBound,
               "T-13b: 清扫调用执行序位于 reconcileStaleTombstones 之后、while 消费循环之前（AC-4）")

    // ─────────────────────────────────────────────────────────────
    // T-14：flag=false 不可达（双轨门控静态锚，T-CR-12 同型先例）
    //   Scheduling 分流行未改：flag=false 走 legacy processQueueAsync，清扫不可达=现网零行为变更。
    // ─────────────────────────────────────────────────────────────
    let schedulingPath = #file.replacingOccurrences(
        of: "Tests/CloudDriveCoreTests/Queue/PayloadJanitorRegression.swift",
        with: "Sources/CloudDriveSync/SyncService+Scheduling.swift")
    guard let schedSource = try? String(contentsOfFile: schedulingPath, encoding: .utf8) else {
        throw PayloadJanitorFailure(description: "T-14: cannot read Scheduling source at \(schedulingPath)")
    }
    try expect(schedSource.contains("useSyncV2Scheduling ? processWALQueueAsync() : processQueueAsync()"),
               "T-14: Scheduling 双轨分流行未改——flag=false 时清扫不可达=现网零行为变更（AC-3/R-b①）")

    print("========================================")
    print("  Payload Janitor Regressions: \(checks) checks PASSED")
    print("========================================\n")
}
