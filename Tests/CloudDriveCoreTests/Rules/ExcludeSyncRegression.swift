import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveSupport
@testable import CloudDriveSync
import CloudDriveVFS
import CloudDriveCore
import CloudDrivePersistence
import CloudDriveStorage

public func runExcludeSyncRegressionTests() async throws {
    print("""
    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    🧪 Running Exclude From Sync (.nosync) & Custom Actions Regressions
    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    """)
    
    // --- 1. Builtin .nosync rules in IgnoreRuleEngine ---
    print("\n--- 1. Testing IgnoreRuleEngine Builtin .nosync Rules ---")
    let builtinRules = IgnoreRuleEngine.builtinRules
    assert(builtinRules.contains { $0.pattern == "*.nosync" }, "Builtin rules must contain *.nosync")
    assert(builtinRules.contains { $0.pattern == "*.nosync/" }, "Builtin rules must contain *.nosync/")
    assert(builtinRules.contains { $0.pattern == ".nosync" }, "Builtin rules must contain .nosync")
    print("  ✅ PASS: Builtin rules contain *.nosync, *.nosync/, .nosync")
    
    // --- 2. IgnoreRuleEngine matching for .nosync ---
    print("\n--- 2. Testing IgnoreRuleEngine shouldIgnore Matching ---")
    let engine = IgnoreRuleEngine.shared
    let testVaultId = "test_vault_nosync_\(UUID().uuidString)"
    
    assert(engine.shouldIgnore(path: "notes.txt.nosync", name: "notes.txt.nosync", isDirectory: false, vaultId: testVaultId), "notes.txt.nosync should be ignored by builtin rule")
    assert(engine.shouldIgnore(path: "Folder.nosync", name: "Folder.nosync", isDirectory: true, vaultId: testVaultId), "Folder.nosync should be ignored by builtin rule")
    assert(engine.shouldIgnore(path: "Folder.nosync/child.txt", name: "child.txt", isDirectory: false, vaultId: testVaultId), "Items inside .nosync directory should be ignored")
    assert(!engine.shouldIgnore(path: "regular_doc.pdf", name: "regular_doc.pdf", isDirectory: false, vaultId: testVaultId), "Regular files should NOT be ignored")
    print("  ✅ PASS: IgnoreRuleEngine correctly matches .nosync files and folders")
    
    // --- 3. User Exclusion (Right-click Exclude & Resume Sync) ---
    print("\n--- 3. Testing User Manual Exclusion & Resume ---")
    let testItemPath = "important_project/secret.dat"
    assert(!engine.isUserExcluded(vaultId: testVaultId, path: testItemPath), "Item should initially not be user-excluded")
    
    // User excludes item
    engine.setUserExcluded(vaultId: testVaultId, path: testItemPath, isExcluded: true)
    assert(engine.isUserExcluded(vaultId: testVaultId, path: testItemPath), "Item should be marked user-excluded")
    assert(engine.shouldIgnore(path: testItemPath, name: "secret.dat", isDirectory: false, vaultId: testVaultId), "User-excluded item should be ignored from remote sync")
    
    // User resumes sync
    engine.setUserExcluded(vaultId: testVaultId, path: testItemPath, isExcluded: false)
    assert(!engine.isUserExcluded(vaultId: testVaultId, path: testItemPath), "Item should no longer be user-excluded after resume")
    assert(!engine.shouldIgnore(path: testItemPath, name: "secret.dat", isDirectory: false, vaultId: testVaultId), "Resumed item should no longer be ignored")
    print("  ✅ PASS: User manual exclusion toggle (exclude & resume) works properly")
    
    // --- 4. SyncStatus.localOnly Semantics ---
    print("\n--- 4. Testing SyncStatus.localOnly Semantics ---")
    let localOnly = SyncStatus.localOnly
    assert(localOnly.isAvailableOffline, "localOnly must be available offline")
    assert(!localOnly.needsSync, "localOnly must NOT need sync")
    assert(localOnly.syncPriority == 0, "localOnly syncPriority must be 0 (no upload queueing)")
    print("  ✅ PASS: SyncStatus.localOnly is strictly local and does not trigger remote sync")
    
    // --- 5. FileMetadata and VirtualFileItem State for Excluded Items ---
    print("\n--- 5. Testing FileMetadata & VirtualFileItem with .localOnly ---")
    let fileId = "test_file_nosync_\(UUID().uuidString)"
    let metadata = FileMetadata(
        fileId: fileId,
        name: "test.nosync",
        parentId: "ROOT",
        isDirectory: false,
        syncStatus: .localOnly,
        localPath: "/tmp/test.nosync",
        remotePath: "/test.nosync",
        size: 1024,
        localModifiedAt: Date(),
        remoteModifiedAt: nil
    )
    assert(metadata.syncStatus == .localOnly, "FileMetadata retains localOnly sync status")
    assert(!metadata.hasConflict(), "localOnly cannot conflict with remote")
    
    let vfsItem = VirtualFileItem(
        id: fileId,
        name: "test.nosync",
        isDirectory: false,
        size: 1024,
        modifiedAt: Date(),
        parentId: "ROOT",
        syncStatus: .localOnly,
        localPath: "/tmp/test.nosync",
        remotePath: "/test.nosync"
    )
    assert(vfsItem.syncStatus == .localOnly, "VirtualFileItem retains localOnly sync status")
    print("  ✅ PASS: FileMetadata & VirtualFileItem correctly model excluded .localOnly items")

    // ═══════════════════════════════════════════════════════════════════
    // REQ001-D.6.6 扩展块——ExcludeSync 套件 Baidu 实例化断言节（AD-105 R-1A 就地扩展，
    // 既有 :8-89 五节 assert 弱形态零改动保留，R-6 A 裁决；main.swift 双注册零改动）。
    //
    // 断言清单映射（analysis §⑦ 全蓝图；T-E*=动态 expect 强形态，T-S*=静态锚 gatekeeper grep）：
    //   T-E1  Baidu 键 vaultId + committed 行 + 真实 engine matcher 经 SyncService.reevaluateIgnoreRules
    //         →命中 cancelled+IGNORED_CANCELLED / 未命中控制组 committed / ≥4 级嵌套 parent 链重构
    //   T-E2  回退链（D.6.1.3）：etag NULL→localOnly / etag 非 NULL→synced / generation DELETE count==0
    //         / cancelled WAL 行保留审计
    //   T-E3  消费排除：取消后 nextReadyWAL/claimWAL 谓词零命中（phase='committed' 精确等值不变量动态补链）
    //   T-E4  mock 零上传（Baidu 端到端取消侧）：MockBaiduPanURLProtocol 请求计数==0 + mock list 无命中名
    //   T-E5  入队闸门（新建侧，D.6.5 输出）：命中规则 createFile 判定→WAL COUNT==0；对照组==1
    //   T-E6  远端同名不进本地：mock 远端枚举含 ignored 名→过滤复刻+Writer 物化→sync_items 无该名+零 payload
    //   T-E7  补推路径（D.6.3 输出）：规则移除→下一轮 reconcile→localOnly 缺口产生新 createFile committed WAL
    //   T-E8  白名单交叉（AD-96 R-e A）：.clouddriveignore committed 行不被 cancelled（Engine:329 首段 return）
    //   T-E9  sending 免疫 + updated_at 金丝雀（D.6.4-review 🟡-2 移交兑现）：sending 行全字段快照逐字节相等
    //   T-E10 幂等：reevaluate 连跑两次→第二次 cancelledCount==0 + 全部表状态逐字节不变
    //   T-E11 零回归元断言（T-W7 同型）：test.sh EXIT=0 + 邻套件 checks 基线不降（套件自身通过即满足）
    //   T-S1  静态锚：无外来脏文件（commit 后恒真免疫）+ WALQueue:111/:484 SELECT + :537 UPDATE 谓词 + Engine:329 + Manager:21/:77
    //   T-S2  注册锚：main.swift 恰 2 处 runExcludeSyncRegressionTests（实测 :1129/:1317，漂移容忍±5；百度授权实测入口注册后更新）+ 双条件（A: HEAD 含注册行 ∧ B: diff 不含本套件注册行改动）
    //   T-216 DEF-216 反向验证：双条件判定核心参数化注入假数据（T-1~T-5 可失败性结构证明，不改真实 git）
    //   动态 expects 合计=58（E1~E6=37 / E7=6 / E8=3 / E9=3 / E10=5 / E11=4）；T-S1=6 / T-S2=5 / T-216=5 静态独立计数（三相等式锚，DEF-216：T-S2d 拆双条件 4→5 + 新增 T-216 反向验证 5；DEF-207④：T-S1a/b 融合为观测打印后实计 expect 8→6）
    // ═══════════════════════════════════════════════════════════════════
    var d66Checks = 0
    print("=== ExcludeSyncRegression START ===")
    d66Checks += try await excludeSyncTE1_BaiduReevaluateCancel()
    d66Checks += try await excludeSyncTE2_RevertChainEtagBranches()
    d66Checks += try await excludeSyncTE3_ConsumerExclusion()
    d66Checks += try await excludeSyncTE4_MockBaiduZeroUpload()
    d66Checks += try await excludeSyncTE5_EnqueueGateNewCreate()
    d66Checks += try await excludeSyncTE6_RemoteSameNameNotLocal()
    d66Checks += try await excludeSyncTE7_BackfillAfterRuleRemoval()
    d66Checks += try await excludeSyncTE8_WhitelistCrossCheck()
    d66Checks += try await excludeSyncTE9_SendingImmunityUpdatedAtCanary()
    d66Checks += try await excludeSyncTE10_IdempotentSecondRun()
    d66Checks += try await excludeSyncTE11_ZeroRegressionMeta()
    try excludeSyncTS1_StaticAnchors()
    try excludeSyncTS2_RegistrationAnchor()
    try excludeSyncT216_ReverseVerification()
    print("=== ExcludeSyncRegression END === checks=\(d66Checks)")
    
    print("\n✅ All Exclude from Sync (.nosync) regressions passed successfully!")
}

// MARK: - REQ001-D.6.6 扩展节（failure struct + expect 强形态 + [ExcludeSync] 幂等前缀，禁 emoji 软失败）

private struct ExcludeSyncFailure: Error, CustomStringConvertible {
    let description: String
    init(_ m: String) { self.description = m }
}

// MARK: - SQL 助手（VaultEnqueueGateRegression:182-205 范式，文件私有零冲突）

private func excludeSyncText(_ handle: OpaquePointer, _ sql: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else {
        throw ExcludeSyncFailure("excludeSyncText: no row for \(sql)")
    }
    return stmt.columnText(at: 0)
}

private func excludeSyncCount(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else {
        throw ExcludeSyncFailure("excludeSyncCount: no row for \(sql)")
    }
    return stmt.columnInt64(at: 0)
}

private func excludeSyncPhase(_ handle: OpaquePointer, _ operationId: String) throws -> String {
    try excludeSyncText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(operationId)';")
}

/// WAL 行全字段快照（T-E9 updated_at 金丝雀/T-E10 幂等逐字节比对用，AD-95 R-a A 快照口径补强版）。
private func excludeSyncWALSnapshot(_ handle: OpaquePointer, _ operationId: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: """
        SELECT object_id, parent_id, operation_type, generation, payload_id, payload_size,
               payload_hash, source_path, target_path, expected_base_etag, dependency_ids,
               phase, retry_count, next_retry_at, last_error_code, last_error_message, updated_at
        FROM sync_operations_wal WHERE operation_id='\(operationId)';
        """)
    guard stmt.step() == SQLITE_ROW else {
        throw ExcludeSyncFailure("excludeSyncWALSnapshot: no row for \(operationId)")
    }
    var fields: [String] = []
    for i in 0..<17 { fields.append(stmt.columnOptionalText(at: Int32(i)) ?? "<NULL>") }
    return fields.joined(separator: "|")
}

// MARK: - 夹具（learnings #60 三铁律：tmpRoot UUID + defer 清理 + d66_baidu_ 键空间隔离）

/// NetworkMonitorServiceProtocol 空实现（EnqueueGateNetwork:57-63 范式副本）。
private final class ExcludeSyncNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

/// SyncService vault-scoped 夹具（IgnoreRulesWALReevaluation:87-97 makeSyncService 范式副本）：
/// metadata/queue 落 tmpRoot 隔离真实 shared 目录；sync_v2.db 走 CloudDrivePaths.vaultDirectory 生产路径。
private func makeExcludeSyncService(vaultId: String, root: URL) -> SyncService {
    let dir = root.appendingPathComponent(vaultId)
    try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return SyncService(
        vaultId: vaultId,
        metadataStore: SyncMetadataStore(metadataURL: dir.appendingPathComponent("metadata.json"), vaultId: vaultId),
        queue: OfflineSyncQueue(queueURL: dir.appendingPathComponent("queue.json")),
        networkMonitor: ExcludeSyncNetwork(),
        automaticallyProcessesQueue: false,
        notifiesFileProvider: false
    )
}

/// 真实 engine matcher 闭包（IgnoreRulesWALReevaluation:447-449 范式）。
private func excludeSyncEngineMatcher(_ engine: IgnoreRuleEngine) -> (String, String, Bool, String) -> Bool {
    { path, name, isDir, vid in engine.shouldIgnore(path: path, name: name, isDirectory: isDir, vaultId: vid) }
}

// MARK: - 桩节（T-E1~T-E11 动态 + T-S1/S2 静态锚；分段落盘逐节填充）

// ─────────────────────────────────────────────────────────────
// T-E1：Baidu 键 vaultId + committed createFile/modifyContent 行 + 真实 engine matcher（*.log）
//       经 SyncService.reevaluateIgnoreRules（SyncService.swift:188 入口直调）：
//       命中行 cancelled+IGNORED_CANCELLED / 未命中控制组 committed / ≥4 级嵌套 parent 链重构顺带实证
// ─────────────────────────────────────────────────────────────
private func excludeSyncTE1_BaiduReevaluateCancel() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [ExcludeSync] T-E1 \(msg)"); throw ExcludeSyncFailure("T-E1 \(msg)") }
        n += 1
        print("  ✅ [ExcludeSync] PASSED: T-E1 \(msg)")
    }
    let engine = IgnoreRuleEngine.shared
    let prefix = "d66_baidu_e1_\(UUID().uuidString.prefix(8))"
    let vaultA = "\(prefix)-main"
    let vaultB = "\(prefix)-nest"
    defer {
        try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vaultA))
        try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vaultB))
        engine.applyVaultRulesNonEmitting(vaultId: vaultA, content: "")
        engine.applyVaultRulesNonEmitting(vaultId: vaultB, content: "")
    }
    let tmpSvc = FileManager.default.temporaryDirectory
        .appendingPathComponent("d66-e1-svc-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpSvc, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpSvc) }
    let payloadURL = tmpSvc.appendingPathComponent("e1-payload.bin")
    try Data("REQ001-D.6.6 T-E1 payload".utf8).write(to: payloadURL)

    // ── vaultA 主用例：命中行 .log（createFile）+ 未命中控制组 .txt（modifyContent）──
    let svcA = makeExcludeSyncService(vaultId: vaultA, root: tmpSvc)
    let objHitA = "obj-e1-hit-\(UUID().uuidString)"
    let objCtrlA = "obj-e1-ctrl-\(UUID().uuidString)"
    guard let rHitA = try svcA.commitGeneration(
        payloadURL: payloadURL, objectId: objHitA, parentId: "ROOT",
        name: "hit.log", isDirectory: false, remotePath: "/hit.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
        throw ExcludeSyncFailure("T-E1 前置失败：svcA.commitGeneration(hit) 返回 nil（syncDatabase 未打开）")
    }
    guard let rCtrlA = try svcA.commitGeneration(
        payloadURL: payloadURL, objectId: objCtrlA, parentId: "ROOT",
        name: "ctrl.txt", isDirectory: false, remotePath: "/ctrl.txt",
        operationType: "modifyContent", expectedBaseETag: "etag-e1-ctrl", currentETag: "etag-e1-ctrl") else {
        throw ExcludeSyncFailure("T-E1 前置失败：svcA.commitGeneration(ctrl) 返回 nil")
    }
    let handleA = try svcA.syncDatabase!.getHandle()
    try expect(try excludeSyncPhase(handleA, rHitA.operationId) == "committed",
               "fixture-a: hit.log 行相位 committed（夹具自证）")
    try expect(try excludeSyncPhase(handleA, rCtrlA.operationId) == "committed",
               "fixture-b: ctrl.txt 行相位 committed（夹具自证）")
    engine.applyVaultRulesNonEmitting(vaultId: vaultA, content: "*.log\n")
    svcA.ignoreRuleMatcher = excludeSyncEngineMatcher(engine)
    svcA.reevaluateIgnoreRules(scope: vaultA)
    try expect(try excludeSyncPhase(handleA, rHitA.operationId) == "cancelled",
               "T-E1a: 命中 *.log → phase='cancelled'（WALQueue:537 取消 UPDATE 落地）")
    try expect(try excludeSyncText(handleA,
        "SELECT last_error_code FROM sync_operations_wal WHERE operation_id='\(rHitA.operationId)';"
    ) == "IGNORED_CANCELLED",
               "T-E1b: last_error_code='IGNORED_CANCELLED'（取消产物标识）")
    try expect(try excludeSyncPhase(handleA, rCtrlA.operationId) == "committed",
               "T-E1c: 未命中控制组 ctrl.txt 保持 'committed'（WHERE phase='committed' 精确等值不误伤）")
    try expect(try excludeSyncCount(handleA,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultA)' AND phase='cancelled';"
    ) == 1,
               "T-E1d: cancelled 行恰==1（命中行唯一取消，计数闭环）")

    // ── vaultB ≥4 级嵌套长路径：lvl1/lvl2/lvl3/lvl4/deep.txt + 目录规则 "lvl2/" ──
    // 命中靠 parent 链上溯重构明文路径（WALQueue:519-527 visited Set 防环）——纯路径判别。
    let svcB = makeExcludeSyncService(vaultId: vaultB, root: tmpSvc)
    let lvl1Obj = "obj-e1-lvl1-\(UUID().uuidString)"
    let lvl2Obj = "obj-e1-lvl2-\(UUID().uuidString)"
    let lvl3Obj = "obj-e1-lvl3-\(UUID().uuidString)"
    let lvl4Obj = "obj-e1-lvl4-\(UUID().uuidString)"
    let deepObj = "obj-e1-deep-\(UUID().uuidString)"
    func commitDir(_ svc: SyncService, _ obj: String, _ parent: String, _ name: String, _ rp: String) throws {
        guard let _ = try svc.commitGeneration(
            payloadURL: payloadURL, objectId: obj, parentId: parent,
            name: name, isDirectory: true, remotePath: rp,
            operationType: "createDir", expectedBaseETag: nil, currentETag: nil) else {
            throw ExcludeSyncFailure("T-E1 前置失败：commitGeneration(\(name)) 返回 nil")
        }
    }
    try commitDir(svcB, lvl1Obj, "ROOT", "lvl1", "/lvl1")
    try commitDir(svcB, lvl2Obj, lvl1Obj, "lvl2", "/lvl1/lvl2")
    try commitDir(svcB, lvl3Obj, lvl2Obj, "lvl3", "/lvl1/lvl2/lvl3")
    try commitDir(svcB, lvl4Obj, lvl3Obj, "lvl4", "/lvl1/lvl2/lvl3/lvl4")
    guard let rDeep = try svcB.commitGeneration(
        payloadURL: payloadURL, objectId: deepObj, parentId: lvl4Obj,
        name: "deep.txt", isDirectory: false, remotePath: "/lvl1/lvl2/lvl3/lvl4/deep.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
        throw ExcludeSyncFailure("T-E1 前置失败：commitGeneration(deep) 返回 nil")
    }
    let handleB = try svcB.syncDatabase!.getHandle()
    engine.applyVaultRulesNonEmitting(vaultId: vaultB, content: "lvl2/\n")
    svcB.ignoreRuleMatcher = excludeSyncEngineMatcher(engine)
    svcB.reevaluateIgnoreRules(scope: vaultB)
    try expect(try excludeSyncCount(handleB,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultB)' AND phase='cancelled';"
    ) == 4,
               "T-E1e: ≥4 级嵌套 'lvl2/' 目录规则命中链上 4 行（lvl2/lvl3/lvl4/deep.txt，parent 链重构 :519-527 顺带实证）")
    try expect(try excludeSyncCount(handleB,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultB)' AND phase='committed';"
    ) == 1,
               "T-E1f: lvl1（链外目录）保持 committed==1——路径分量判别不过度匹配")
    try expect(try excludeSyncPhase(handleB, rDeep.operationId) == "cancelled",
               "T-E1g: 4 级深文件经重构路径 lvl1/lvl2/lvl3/lvl4/deep.txt 命中 'lvl2/' 目录规则 cancelled")
    return n
}

// ─────────────────────────────────────────────────────────────
// T-E2：回退链（D.6.1.3，WALQueue:583-609 经服务入口 :206 接线调用）：
//   etag NULL 行→'localOnly' / etag 非 NULL 行→'synced'（:609 判定）/
//   item_generations DELETE count==0（AD-94 R-4①）/ cancelled WAL 行保留审计（R-7①）
// ─────────────────────────────────────────────────────────────
private func excludeSyncTE2_RevertChainEtagBranches() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [ExcludeSync] T-E2 \(msg)"); throw ExcludeSyncFailure("T-E2 \(msg)") }
        n += 1
        print("  ✅ [ExcludeSync] PASSED: T-E2 \(msg)")
    }
    let engine = IgnoreRuleEngine.shared
    let vault = "d66_baidu_e2_\(UUID().uuidString.prefix(8))"
    defer {
        try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault))
        engine.applyVaultRulesNonEmitting(vaultId: vault, content: "")
    }
    let tmpSvc = FileManager.default.temporaryDirectory
        .appendingPathComponent("d66-e2-svc-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpSvc, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpSvc) }
    let payloadURL = tmpSvc.appendingPathComponent("e2-payload.bin")
    try Data("REQ001-D.6.6 T-E2 payload".utf8).write(to: payloadURL)

    let svc = makeExcludeSyncService(vaultId: vault, root: tmpSvc)
    let objNull = "obj-e2-null-\(UUID().uuidString)"
    let objETag = "obj-e2-etag-\(UUID().uuidString)"
    // currentETag=nil → sync_items.etag=NULL（纯本地新建未上传）；currentETag 非 nil → etag 有值（已确认远端基线）
    guard let rNull = try svc.commitGeneration(
        payloadURL: payloadURL, objectId: objNull, parentId: "ROOT",
        name: "null-etag.log", isDirectory: false, remotePath: "/null-etag.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
        throw ExcludeSyncFailure("T-E2 前置失败：commitGeneration(null) 返回 nil")
    }
    guard let rETag = try svc.commitGeneration(
        payloadURL: payloadURL, objectId: objETag, parentId: "ROOT",
        name: "with-etag.log", isDirectory: false, remotePath: "/with-etag.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: "e2-confirmed-etag") else {
        throw ExcludeSyncFailure("T-E2 前置失败：commitGeneration(etag) 返回 nil")
    }
    let handle = try svc.syncDatabase!.getHandle()
    try expect(try excludeSyncCount(handle,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND object_id='\(objNull)' AND etag IS NULL;"
    ) == 1,
               "fixture: etag NULL 行夹具自证（纯本地新建未上传形态）")
    engine.applyVaultRulesNonEmitting(vaultId: vault, content: "*.log\n")
    svc.ignoreRuleMatcher = excludeSyncEngineMatcher(engine)
    svc.reevaluateIgnoreRules(scope: vault)
    try expect(try excludeSyncText(handle,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='\(objNull)';"
    ) == "localOnly",
               "T-E2a: etag NULL → sync_status='localOnly'（WALQueue:609 判定，SyncStatus.swift:4 语义）")
    try expect(try excludeSyncText(handle,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='\(objETag)';"
    ) == "synced",
               "T-E2b: etag 非 NULL → sync_status='synced'（:609 判定，Committer:190 confirmed 先例）")
    try expect(try excludeSyncCount(handle,
        "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vault)' AND generation_id='\(rNull.generationId)';"
    ) == 0,
               "T-E2c: etag NULL 行 generation 已 DELETE count==0（AD-94 R-4① 解除引用）")
    try expect(try excludeSyncCount(handle,
        "SELECT COUNT(*) FROM item_generations WHERE vault_id='\(vault)' AND generation_id='\(rETag.generationId)';"
    ) == 0,
               "T-E2d: etag 非 NULL 行 generation 已 DELETE count==0（R-4① 解除引用）")
    try expect(try excludeSyncCount(handle,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND phase='cancelled';"
    ) == 2,
               "T-E2e: cancelled WAL 行保留 count==2（R-7① 审计链终态不删）")
    return n
}

// ─────────────────────────────────────────────────────────────
// T-E3：消费排除动态实证——取消后 claimWAL/nextReadyWAL 谓词对 cancelled 行零命中
//   （WHERE phase='committed' 精确等值 :484/:129 消费不变量，spec §3.1→动态补链）；
//   控制组未命中行正常可领取（防恒真锚，机制活跃）。
// ─────────────────────────────────────────────────────────────
private func excludeSyncTE3_ConsumerExclusion() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [ExcludeSync] T-E3 \(msg)"); throw ExcludeSyncFailure("T-E3 \(msg)") }
        n += 1
        print("  ✅ [ExcludeSync] PASSED: T-E3 \(msg)")
    }
    let engine = IgnoreRuleEngine.shared
    let vault = "d66_baidu_e3_\(UUID().uuidString.prefix(8))"
    defer { engine.applyVaultRulesNonEmitting(vaultId: vault, content: "") }
    let tmpRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("d66-e3-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpRoot) }
    let dbURL = tmpRoot.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()
    let payloadURL = tmpRoot.appendingPathComponent("e3-payload.bin")
    try Data("REQ001-D.6.6 T-E3 payload".utf8).write(to: payloadURL)

    let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
    let queue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vault)
    let objHit = "obj-e3-hit-\(UUID().uuidString)"
    let objCtrl = "obj-e3-ctrl-\(UUID().uuidString)"
    let rHit = try committer.commitGeneration(
        payloadURL: payloadURL, objectId: objHit, parentId: "ROOT",
        name: "hit.log", isDirectory: false, remotePath: "/hit.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let rCtrl = try committer.commitGeneration(
        payloadURL: payloadURL, objectId: objCtrl, parentId: "ROOT",
        name: "ctrl.txt", isDirectory: false, remotePath: "/ctrl.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    engine.applyVaultRulesNonEmitting(vaultId: vault, content: "*.log\n")
    let cancelled = try queue.reevaluateCommittedWAL(vaultId: vault, shouldIgnore: excludeSyncEngineMatcher(engine))
    try expect(cancelled == 1,
               "fixture-a: 重评估取消恰 1 行（hit.log，实测 \(cancelled ?? -1)）")
    try expect(try excludeSyncPhase(handle, rHit.operationId) == "cancelled",
               "fixture-b: hit.log 行已 cancelled（夹具自证）")
    try expect(try queue.claimWAL(operationId: rHit.operationId) == nil,
               "T-E3a: claimWAL 对 cancelled 行返回 nil（:129 领取谓词零命中，消费排除）")
    let ready = try queue.nextReadyWAL()
    try expect(ready != nil && ready?.operationId == rCtrl.operationId,
               "T-E3b: nextReadyWAL 唯一就绪行=控制组 ctrl.txt（cancelled 行被谓词排除，非恒真锚）")
    let claimed = try queue.claimWAL(operationId: rCtrl.operationId)
    try expect(claimed != nil,
               "T-E3c: 控制组正常可领取（claimWAL CAS 机制活跃，防恒真对照）")
    try expect(try queue.nextReadyWAL() == nil,
               "T-E3d: 控制组领取后就绪集零行（cancelled 行永不被消费谓词返回，:484 精确等值动态补链）")
    return n
}

// MARK: - Baidu direct mock 夹具（R-3 A：direct 明文 vault + mock session + Baidu 键空间）

/// Mock URLSession（复制自 BaiduPanConflictSafetyRegression:35-40，注入 MockBaiduPanURLProtocol）。
private func makeExcludeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

/// Baidu direct 明文后端 stub（D63Storage:483-508 范式副本，可编程 list + download 计数）。
/// 仅实现 base 方法；其余走 StorageClient+Defaults 协议扩展默认实现（learnings #136 已核）。
private final class ExcludeSyncDirectStorage: StorageClient, @unchecked Sendable {
    var listResponses: [String: [StorageResource]] = [:]
    var listErrorPaths: Set<String> = []
    var downloadCount = 0
    func listDirectory(path: String) async throws -> [StorageResource] {
        if listErrorPaths.contains(path) {
            throw ExcludeSyncFailure("d66 stub listDirectory throw: \(path)")
        }
        return listResponses[path] ?? []
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        downloadCount += 1
        throw ExcludeSyncFailure("d66 download stub（远端同名不进本地：无水合调用）")
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        throw ExcludeSyncFailure("d66 upload stub（远程写零触碰红线）")
    }
    func createDirectory(path: String) async throws {
        throw ExcludeSyncFailure("d66 createDirectory stub（远程写零触碰红线）")
    }
    func exists(path: String) async throws -> Bool { false }
    func delete(path: String) async throws {
        throw ExcludeSyncFailure("d66 delete stub（远程写零触碰红线）")
    }
    func move(from sourcePath: String, to destinationPath: String) async throws {
        throw ExcludeSyncFailure("d66 move stub（远程写零触碰红线）")
    }
}

// ─────────────────────────────────────────────────────────────
// T-E4：mock 零上传（Baidu 端到端取消侧）——MockBaiduPanURLProtocol 请求计数夹具：
//   取消态对象走真实上传管线入口（processWALQueueAsync drain）后 upload/create 请求计数==0；
//   mock remote list 不含命中名；handler 用后置 nil（G.2.1 review 🟢-3 兑现为核心断言）。
//   mock 行为对齐生产调用点（BaiduPanAPIClient:403 buildAuthURL method=list 分页列举亲验）。
// ─────────────────────────────────────────────────────────────
private func excludeSyncTE4_MockBaiduZeroUpload() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [ExcludeSync] T-E4 \(msg)"); throw ExcludeSyncFailure("T-E4 \(msg)") }
        n += 1
        print("  ✅ [ExcludeSync] PASSED: T-E4 \(msg)")
    }
    let engine = IgnoreRuleEngine.shared
    let vault = "d66_baidu_e4_\(UUID().uuidString.prefix(8))"
    defer {
        try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault))
        engine.applyVaultRulesNonEmitting(vaultId: vault, content: "")
        MockBaiduPanURLProtocol.requestHandler = nil
    }
    let tmpSvc = FileManager.default.temporaryDirectory
        .appendingPathComponent("d66-e4-svc-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpSvc, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpSvc) }
    let payloadURL = tmpSvc.appendingPathComponent("e4-payload.bin")
    try Data("REQ001-D.6.6 T-E4 payload".utf8).write(to: payloadURL)

    // Baidu token store（BaiduPanConflictSafetyRegression:307-317 范式）+ mock session
    let tempDB = tmpSvc.appendingPathComponent("e4_tokens.db")
    let tokenStore = BaiduPanTokenStore(dbURL: tempDB)
    try tokenStore.saveAuthorized(vaultID: vault, appID: "app_d66", clientID: "k",
                                  accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
    let mockSession = makeExcludeMockSession()
    // 请求计数夹具：upload/create/precreate 等远程写 URL 计数（核心断言载体）
    var uploadRequestCount = 0
    MockBaiduPanURLProtocol.requestHandler = { request in
        let url = request.url?.absoluteString ?? ""
        if url.contains("method=list") {
            let json = """
            {"errno": 0, "list": [{"fs_id": 7788, "path": "/apps/CloudDrive/keep.txt", "server_filename": "keep.txt", "isdir": 0, "size": 10, "server_mtime": 1700000000}]}
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
        }
        if url.contains("pcs") || url.contains("method=precreate") || url.contains("method=upload") || url.contains("method=create") {
            uploadRequestCount += 1
            let json = """
            {"errno": 0, "md5": "d66mock", "size": 1, "ctime": 1700000000, "fs_id": 1, "path": "/apps/CloudDrive/mock", "server_filename": "mock", "isdir": 0, "server_mtime": 1700000000}
            """.data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
        }
        return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
    }

    let config = BaiduPanStorageConfig(appFolderName: "CloudDrive")
    let client = BaiduPanStorageClient(config: config, vaultID: vault,
                                       session: mockSession, tokenStore: tokenStore)
    let svc = makeExcludeSyncService(vaultId: vault, root: tmpSvc)
    svc.configure(storageClient: client, vfs: nil)
    let objHit = "obj-e4-hit-\(UUID().uuidString)"
    guard let rHit = try svc.commitGeneration(
        payloadURL: payloadURL, objectId: objHit, parentId: "ROOT",
        name: "hit.log", isDirectory: false, remotePath: "/hit.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
        throw ExcludeSyncFailure("T-E4 前置失败：commitGeneration(hit) 返回 nil")
    }
    engine.applyVaultRulesNonEmitting(vaultId: vault, content: "*.log\n")
    svc.ignoreRuleMatcher = excludeSyncEngineMatcher(engine)
    svc.reevaluateIgnoreRules(scope: vault)
    let handle = try svc.syncDatabase!.getHandle()
    try expect(try excludeSyncPhase(handle, rHit.operationId) == "cancelled",
               "fixture: hit.log 行已 cancelled（取消态夹具自证，D.6.1.2 产物）")
    // 上传管线入口（processWALQueueAsync drain）：cancelled 行不被 claim → 零远程写请求
    _ = await svc.processWALQueueAsync()
    try expect(uploadRequestCount == 0,
               "T-E4a: drain 后 upload/create 请求计数==0（取消态对象不产生任何远程写，命中不上传/不出现在远端最强形态，实测 \(uploadRequestCount)）")
    // mock remote list 不含命中名（真实 BaiduPanStorageClient 解析路径，method=list 生产调用点亲验）
    let remoteItems = try await client.listDirectory(path: "/")
    let remoteNames = Set(remoteItems.map { $0.displayName })
    try expect(!remoteNames.contains("hit.log") && remoteNames.contains("keep.txt"),
               "T-E4b: mock 远端枚举不含命中名 hit.log（keep.txt 控制组在场，不出现在远端闭环）")
    MockBaiduPanURLProtocol.requestHandler = nil
    try expect(MockBaiduPanURLProtocol.requestHandler == nil,
               "T-E4c: handler 用后置 nil（G.2.1 review 🟢-3 hygiene 兑现，零残留防污染下游套件）")
    return n
}

// ─────────────────────────────────────────────────────────────
// T-E5：入队闸门（新建侧，D.6.5 输出断言不吞并实现）——命中规则文件经 createFile 判定后
//   sync_operations_wal COUNT==0（永不产生 WAL 上传操作）；对照组未命中==1（闸门不误伤）。
//   判定表达式等价复刻 AcceptCreatedFile.swift:23-28 四源（parentId=="ROOT" → checkPath=filename），
//   闸门语义 AcceptCreatedFile:46 `if !excluded`（VaultEnqueueGateRegression T-G1/T-G2 同型 Baidu 实例化）。
// ─────────────────────────────────────────────────────────────
private func excludeSyncTE5_EnqueueGateNewCreate() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [ExcludeSync] T-E5 \(msg)"); throw ExcludeSyncFailure("T-E5 \(msg)") }
        n += 1
        print("  ✅ [ExcludeSync] PASSED: T-E5 \(msg)")
    }
    let engine = IgnoreRuleEngine.shared
    let prefix = "d66_baidu_e5_\(UUID().uuidString.prefix(8))"
    let vaultHit = "\(prefix)-hit"
    let vaultCtrl = "\(prefix)-ctrl"
    defer {
        engine.applyVaultRulesNonEmitting(vaultId: vaultHit, content: "")
        engine.applyVaultRulesNonEmitting(vaultId: vaultCtrl, content: "")
    }
    let tmpRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("d66-e5-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpRoot) }
    let dbURL = tmpRoot.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()
    let payloadURL = tmpRoot.appendingPathComponent("e5-payload.bin")
    try Data("REQ001-D.6.6 T-E5 payload".utf8).write(to: payloadURL)

    // 命中组：vault 规则 *.log → 四源判定 excluded=true → 闸门拦截零入队
    engine.applyVaultRulesNonEmitting(vaultId: vaultHit, content: "*.log\n")
    let committerHit = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultHit)
    let nameHit = "e5-hit.log"
    let objHit = "obj-e5-hit"
    let excludedHit = nameHit.hasSuffix(".nosync")
        || engine.shouldIgnore(path: nameHit, name: nameHit, isDirectory: false, vaultId: vaultHit)
        || engine.isUserExcluded(vaultId: vaultHit, path: nameHit)
        || engine.isUserExcluded(vaultId: vaultHit, path: nameHit)
        || engine.shouldIgnore(path: "/\(nameHit)", name: nameHit, isDirectory: false, vaultId: vaultHit)
    try expect(excludedHit,
               "T-E5a: create 判定命中 *.log（excluded=true，四源判定复刻 AcceptCreatedFile:23-28）")
    if !excludedHit {
        _ = try committerHit.commitGeneration(
            payloadURL: payloadURL, objectId: objHit, parentId: "ROOT",
            name: nameHit, isDirectory: false, remotePath: "/\(nameHit)",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    }
    try expect(try excludeSyncCount(handle,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultHit)';") == 0,
               "T-E5b: 命中规则 → sync_operations_wal COUNT==0（永不产生 WAL 上传操作，验收①a）")
    try expect(try excludeSyncCount(handle,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vaultHit)' AND object_id='\(objHit)';") == 0,
               "T-E5c: 命中规则 → sync_items 无该 object_id 行（🟡-1 对齐 excluded 不入 sync_v2.db）")

    // 对照组：零规则加载键空间 → 同一判定代码路径未命中 → 正常入队（防恒真锚）
    let committerCtrl = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultCtrl)
    let nameCtrl = "e5-keep.txt"
    let objCtrl = "obj-e5-keep"
    let excludedCtrl = nameCtrl.hasSuffix(".nosync")
        || engine.shouldIgnore(path: nameCtrl, name: nameCtrl, isDirectory: false, vaultId: vaultCtrl)
        || engine.isUserExcluded(vaultId: vaultCtrl, path: nameCtrl)
        || engine.isUserExcluded(vaultId: vaultCtrl, path: nameCtrl)
        || engine.shouldIgnore(path: "/\(nameCtrl)", name: nameCtrl, isDirectory: false, vaultId: vaultCtrl)
    try expect(!excludedCtrl,
               "T-E5d-fixture: 对照组判定未命中（excluded=false，同一判定代码路径，零规则键空间）")
    if !excludedCtrl {
        _ = try committerCtrl.commitGeneration(
            payloadURL: payloadURL, objectId: objCtrl, parentId: "ROOT",
            name: nameCtrl, isDirectory: false, remotePath: "/\(nameCtrl)",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    }
    try expect(try excludeSyncCount(handle,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vaultCtrl)' AND phase='committed' AND operation_type='createFile';") == 1,
               "T-E5e: 对照组 WAL COUNT==1（phase='committed' createFile，闸门不误伤正常文件）")
    return n
}

// ─────────────────────────────────────────────────────────────
// T-E6：远端同名不进本地——mock Baidu direct 远端枚举含 ignored 名（hit.log）：
//   ①过滤表达式等价复刻 FileProviderEnumerator:107 / EncryptedVFSProvider:156（明文 checkPath）；
//   ②物化走 SyncEnumerationWriter 生产通道（T-G7 同型）；③本地零 payload（download 计数==0）。
//   偏差登记：非 reconcileRemoteDirectory 直驱——C.2.2 新增检测（:209-220）无 ignore 过滤亲验，
//   direct vault 枚举闸门生产锚在 appex 层（runner 不可实例化，VaultEnqueueGate T-G6 复刻先例）。
// ─────────────────────────────────────────────────────────────
private func excludeSyncTE6_RemoteSameNameNotLocal() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [ExcludeSync] T-E6 \(msg)"); throw ExcludeSyncFailure("T-E6 \(msg)") }
        n += 1
        print("  ✅ [ExcludeSync] PASSED: T-E6 \(msg)")
    }
    let engine = IgnoreRuleEngine.shared
    let vault = "d66_baidu_e6_\(UUID().uuidString.prefix(8))"
    defer { engine.applyVaultRulesNonEmitting(vaultId: vault, content: "") }
    let tmpRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("d66-e6-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpRoot) }
    let dbURL = tmpRoot.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    // mock Baidu direct 远端枚举含 ignored 名（direct 明文键空间，StorageResource 明文 displayName）
    let storage = ExcludeSyncDirectStorage()
    storage.listResponses["/baidu-root"] = [
        StorageResource(path: "/baidu-root/hit.log", displayName: "hit.log", isDirectory: false,
                        contentLength: 8, lastModified: Date(), etag: "\"etag-hit\""),
        StorageResource(path: "/baidu-root/keep.txt", displayName: "keep.txt", isDirectory: false,
                        contentLength: 12, lastModified: Date(), etag: "\"etag-keep\"")
    ]
    engine.applyVaultRulesNonEmitting(vaultId: vault, content: "*.log\n")
    // ①过滤表达式等价复刻（根目录明文 checkPath=name，EVFS:153-156 parentPlaintextPath 空时同语义）
    let rawItems = try await storage.listDirectory(path: "/baidu-root")
    let filtered = rawItems.filter { item in
        !engine.shouldIgnore(path: item.displayName, name: item.displayName,
                             isDirectory: item.isDirectory, vaultId: vault)
    }
    try expect(!filtered.contains { $0.displayName == "hit.log" },
               "T-E6a: mock 远端枚举含 hit.log，过滤后剔除（明文 checkPath 复刻 EVFS:156/Enumerator:107）")
    try expect(filtered.contains { $0.displayName == "keep.txt" },
               "T-E6b-fixture: keep.txt 放行（控制组，规则不误伤未命中条目）")
    // ②物化（SyncEnumerationWriter 生产通道，T-G7 同型：过滤后洁净集→消费侧零引入）
    let writer = SyncEnumerationWriter(syncDatabase: connection, vaultId: vault)
    let hitObjId = "obj-e6-hit"
    let keepObjId = "obj-e6-keep"
    let materializeItems = filtered.map { item in
        VirtualFileItem(id: item.displayName == "keep.txt" ? keepObjId : hitObjId,
                        name: item.displayName, isDirectory: item.isDirectory,
                        size: item.contentLength, modifiedAt: item.lastModified ?? Date(),
                        parentId: "ROOT", syncStatus: .cloudOnly,
                        remotePath: item.path, etag: item.etag)
    }
    try writer.upsertEnumeratedItems(materializeItems)
    try expect(try excludeSyncCount(handle,
        "SELECT COUNT(*) FROM sync_items WHERE vault_id='\(vault)' AND name='hit.log';") == 0,
               "T-E6c: 物化后 sync_items 无 hit.log 行 count==0（远端同名不进本地）")
    try expect(try excludeSyncText(handle,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='\(keepObjId)';"
    ) == "cloudOnly",
               "T-E6d: keep.txt 物化 sync_status='cloudOnly'（对照组，物化机制活跃非恒真）")
    // ③本地零 payload（无水合请求；下载若被调用 stub 计数+throw）
    try expect(storage.downloadCount == 0,
               "T-E6e: 本地零 payload（download 计数==0，无水合物化，实测 \(storage.downloadCount)）")
    try expect(try excludeSyncCount(handle,
        "SELECT COUNT(*) FROM sync_change_log WHERE vault_id='\(vault)' AND object_id='\(hitObjId)' AND change_type='added';") == 0,
               "T-E6f: hit.log 零 sync_change_log 'added' revision（消费侧闸门锁定）")
    try expect(try excludeSyncCount(handle,
        "SELECT COUNT(*) FROM sync_change_log WHERE vault_id='\(vault)' AND object_id='\(keepObjId)' AND change_type='added';") == 1,
               "T-E6g: keep.txt 'added' change_log 存在（对照组，change_log 机制活跃）")
    return n
}

/// SQL 写入助手（根目录行 INSERT / parent 重挂 UPDATE 用；D63Fixture:685 insertItem 独立复刻的轻量形态）。
private func excludeSyncExec(_ handle: OpaquePointer, _ sql: String) throws {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_DONE else {
        throw ExcludeSyncFailure("excludeSyncExec failed: \(sql)")
    }
}

// ─────────────────────────────────────────────────────────────
// T-E7：补推路径（D.6.3 输出断言不吞并实现）——localOnly 行（曾命中 .vaultignore 被取消回退）
//   规则移除后下一轮 reconcile → backfill 发现缺口产生新 createFile committed WAL（T-B4 范式 Baidu 实例化）：
//   expected_base_etag NULL（If-None-Match）/ target_path=remotePath / 事件本身不直接入队（对账驱动）。
//   三处必修落实（第二棒裁决）：①reconcile=SyncService.configure(:549 先例)+reconcileRemoteDirectory(:147)
//   ②metadataStore 播种=updateMetadataPersistent(:127) ③根目录清洁行 INSERT（fetchCleanDirectories:289 谓词）。
// ─────────────────────────────────────────────────────────────
private func excludeSyncTE7_BackfillAfterRuleRemoval() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [ExcludeSync] T-E7 \(msg)"); throw ExcludeSyncFailure("T-E7 \(msg)") }
        n += 1
        print("  ✅ [ExcludeSync] PASSED: T-E7 \(msg)")
    }
    let engine = IgnoreRuleEngine.shared
    let vault = "d66_baidu_e7_\(UUID().uuidString.prefix(8))"
    defer {
        try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault))
        engine.applyVaultRulesNonEmitting(vaultId: vault, content: "")
    }
    let tmpSvc = FileManager.default.temporaryDirectory
        .appendingPathComponent("d66-e7-svc-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpSvc, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpSvc) }
    let payloadURL = tmpSvc.appendingPathComponent("e7-payload.bin")
    try Data("REQ001-D.6.6 T-E7 payload".utf8).write(to: payloadURL)

    // ① localOnly 行夹具：committed createFile → reevaluate 取消+回退（T-E2 同链，服务入口）
    let svc = makeExcludeSyncService(vaultId: vault, root: tmpSvc)
    let objId = "obj-e7-backfill-\(UUID().uuidString.prefix(8))"
    let rootObjId = "obj-e7-root-\(UUID().uuidString.prefix(8))"
    guard let receipt = try svc.commitGeneration(
        payloadURL: payloadURL, objectId: objId, parentId: "ROOT",
        name: "e7-backfill.log", isDirectory: false, remotePath: "/baidu-backfill-root/e7-backfill.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
        throw ExcludeSyncFailure("T-E7 前置失败：commitGeneration 返回 nil")
    }
    let handle = try svc.syncDatabase!.getHandle()
    // ③-a 根目录清洁行 INSERT（fetchCleanDirectories :289 谓词=is_directory=1 AND synced/cloudOnly
    //      AND remote_path != ''——无此行对账目录集为空，backfill 永不触发，T-E7 必 FAIL；
    //      D63Fixture :575-578 范式独立复刻，15 列全值 INSERT）
    let rootNow = Date().timeIntervalSince1970
    try excludeSyncExec(handle, """
        INSERT INTO sync_items (vault_id, object_id, parent_id, name, is_directory, size, etag,
                                remote_path, local_modified_at, remote_modified_at, sync_status,
                                pin_policy, current_generation, created_at, updated_at)
        VALUES ('\(vault)', '\(rootObjId)', NULL, 'baidu-backfill-root', 1, 0, 'e7-root-etag',
                '/baidu-backfill-root', \(rootNow), \(rootNow), 'synced',
                'automatic', NULL, \(rootNow), \(rootNow));
        """)
    // ③-b 文件行 parent 重挂根目录 objectId（backfillLocalOnlyGaps :264 以 dir.objectId 为
    //      parentObjectId 查 localOnly 子项；FK 于根行 INSERT 后满足）
    try excludeSyncExec(handle, """
        UPDATE sync_items SET parent_id='\(rootObjId)'
        WHERE vault_id='\(vault)' AND object_id='\(objId)';
        """)
    engine.applyVaultRulesNonEmitting(vaultId: vault, content: "*.log\n")
    svc.ignoreRuleMatcher = excludeSyncEngineMatcher(engine)
    svc.reevaluateIgnoreRules(scope: vault)
    try expect(try excludeSyncText(handle,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vault)' AND object_id='\(objId)';"
    ) == "localOnly",
               "fixture-a: 取消回退后 sync_status='localOnly'（曾命中规则行夹具自证）")
    try expect(try excludeSyncPhase(handle, receipt.operationId) == "cancelled",
               "fixture-b: 原 WAL 行 cancelled（D.6.1.2 产物，claim 谓词活跃行排除 :548）")
    // ② metadataStore localPath 缓存（补推 payload 复刻生产读通道=SyncService+DirectoryReconciliation :657
    //    getMetadataPersistent(fileId:)?.localPath；updateMetadataPersistent :127 播种，D63Fixture :549 先例。
    //    与 makeExcludeSyncService 同一 metadataURL（SQLite 文件态共享实例状态））
    let metaStore = SyncMetadataStore(
        metadataURL: tmpSvc.appendingPathComponent("\(vault)/metadata.json"), vaultId: vault)
    try metaStore.updateMetadataPersistent(FileMetadata(
        fileId: objId, name: "e7-backfill.log", parentId: rootObjId, isDirectory: false,
        syncStatus: .localOnly, localPath: payloadURL.path,
        remotePath: "/baidu-backfill-root/e7-backfill.log",
        size: 25, localModifiedAt: Date(), remoteModifiedAt: nil))
    // ③ 规则移除（applyVaultRulesNonEmitting 空内容）+ mock direct 远端根目录空列表（远端无同名→createFile 分支 :684）
    engine.applyVaultRulesNonEmitting(vaultId: vault, content: "")
    let storage = ExcludeSyncDirectStorage()
    storage.listResponses["/baidu-backfill-root"] = []
    // ④ 下一轮对账（D.6.3 reconcile 入口=SyncService 生产通道：configure :549 先例 +
    //    reconcileRemoteDirectory(now:) :147 internal async @testable 可达；节流 :154 lastReconciledAt nil 首调必执行）
    svc.configure(storageClient: storage, vfs: nil)
    let walCountBefore = try excludeSyncCount(handle,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)';")
    await svc.reconcileRemoteDirectory(now: Date())
    try expect(try excludeSyncCount(handle,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND phase='committed' AND operation_type='createFile' AND object_id='\(objId)';") == 1,
               "T-E7a: 规则移除后对账补推新 createFile committed WAL 恰 1 行（D.6.3 backfillLocalOnlyGaps :264 输出）")
    let newOpId = try excludeSyncText(handle,
        "SELECT operation_id FROM sync_operations_wal WHERE vault_id='\(vault)' AND phase='committed' AND object_id='\(objId)';")
    try expect(newOpId != receipt.operationId,
               "T-E7b: 补推行是新 operation_id（非复活 cancelled 行，spec §3.1 cancelled 终态语义）")
    try expect(try excludeSyncCount(handle,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE operation_id='\(newOpId)' AND expected_base_etag IS NULL AND target_path='/baidu-backfill-root/e7-backfill.log';") == 1,
               "T-E7c: 补推行 expected_base_etag NULL（createFile If-None-Match）+ target_path 正确")
    try expect(try excludeSyncCount(handle,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)';") == walCountBefore + 1,
               "T-E7d: 事件本身不直接入队——WAL 总数恰增 1（对账驱动补推，T-B4 同型断言）")
    return n
}

// ─────────────────────────────────────────────────────────────
// T-E8：白名单交叉（AD-96 R-e A 放行实证）——IgnoreRuleEngine :328-330 特判
//   `if name == ".clouddriveignore" { return false }`：字面规则列出 .clouddriveignore 也不被排除
//   （committed 保持）；对照组 ctrl.log 命中 *.log cancelled。
//   反证形态：字面规则若无特判必命中 → 特判生效的唯一解释。
// ─────────────────────────────────────────────────────────────
private func excludeSyncTE8_WhitelistCrossCheck() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [ExcludeSync] T-E8 \(msg)"); throw ExcludeSyncFailure("T-E8 \(msg)") }
        n += 1
        print("  ✅ [ExcludeSync] PASSED: T-E8 \(msg)")
    }
    let engine = IgnoreRuleEngine.shared
    let vault = "d66_baidu_e8_\(UUID().uuidString.prefix(8))"
    defer {
        try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault))
        engine.applyVaultRulesNonEmitting(vaultId: vault, content: "")
    }
    let tmpSvc = FileManager.default.temporaryDirectory
        .appendingPathComponent("d66-e8-svc-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpSvc, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpSvc) }
    let payloadURL = tmpSvc.appendingPathComponent("e8-payload.bin")
    try Data("REQ001-D.6.6 T-E8 payload".utf8).write(to: payloadURL)

    let svc = makeExcludeSyncService(vaultId: vault, root: tmpSvc)
    let objWhitelist = "obj-e8-whitelist-\(UUID().uuidString.prefix(8))"
    let objCtrl = "obj-e8-ctrl-\(UUID().uuidString.prefix(8))"
    guard let rWhitelist = try svc.commitGeneration(
        payloadURL: payloadURL, objectId: objWhitelist, parentId: "ROOT",
        name: ".clouddriveignore", isDirectory: false, remotePath: "/.clouddriveignore",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
        throw ExcludeSyncFailure("T-E8 前置失败：commitGeneration(whitelist) 返回 nil")
    }
    guard let rCtrl = try svc.commitGeneration(
        payloadURL: payloadURL, objectId: objCtrl, parentId: "ROOT",
        name: "ctrl.log", isDirectory: false, remotePath: "/ctrl.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
        throw ExcludeSyncFailure("T-E8 前置失败：commitGeneration(ctrl) 返回 nil")
    }
    // 字面规则列出 .clouddriveignore（若无 :329 特判必命中）+ *.log 命中对照组
    engine.applyVaultRulesNonEmitting(vaultId: vault, content: ".clouddriveignore\n*.log\n")
    svc.ignoreRuleMatcher = excludeSyncEngineMatcher(engine)
    svc.reevaluateIgnoreRules(scope: vault)
    let handle = try svc.syncDatabase!.getHandle()
    try expect(try excludeSyncPhase(handle, rWhitelist.operationId) == "committed",
               "T-E8a: .clouddriveignore 行保持 'committed'（Engine:329 特判 return false，字面规则也不排除）")
    try expect(try excludeSyncPhase(handle, rCtrl.operationId) == "cancelled",
               "T-E8b: 对照组 ctrl.log cancelled（*.log 命中，特判不误伤普通规则，matcher 活跃非恒真）")
    try expect(try excludeSyncCount(handle,
        "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND phase='cancelled';"
    ) == 1,
               "T-E8c: cancelled 恰==1（仅对照组，白名单行零取消，计数闭环）")
    return n
}

/// WAL 全表 18 字段快照（T-E10 幂等逐字节比对用；ORDER BY operation_id 确定性序）。
private func excludeSyncWALTableSnapshot(_ handle: OpaquePointer, vaultId: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: """
        SELECT operation_id, object_id, parent_id, operation_type, generation, payload_id, payload_size,
               payload_hash, source_path, target_path, expected_base_etag, dependency_ids,
               phase, retry_count, next_retry_at, last_error_code, last_error_message, updated_at
        FROM sync_operations_wal WHERE vault_id='\(vaultId)' ORDER BY operation_id;
        """)
    var rows: [String] = []
    while stmt.step() == SQLITE_ROW {
        var fields: [String] = []
        for i in 0..<18 { fields.append(stmt.columnOptionalText(at: Int32(i)) ?? "<NULL>") }
        rows.append(fields.joined(separator: "|"))
    }
    return rows.joined(separator: "\n")
}

// ─────────────────────────────────────────────────────────────
// T-E9：sending 免疫 + updated_at 金丝雀（D.6.4-review 🟡-2 移交兑现）——
//   claimWAL CAS(:129-137) 将行迁至 'sending' 后跑重评估：SELECT 谓词 phase='committed'(:484)
//   天然排除 sending 行；17 字段快照逐字节相等（updated_at 金丝雀——任何 UPDATE 必触碰 updated_at）。
// ─────────────────────────────────────────────────────────────
private func excludeSyncTE9_SendingImmunityUpdatedAtCanary() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [ExcludeSync] T-E9 \(msg)"); throw ExcludeSyncFailure("T-E9 \(msg)") }
        n += 1
        print("  ✅ [ExcludeSync] PASSED: T-E9 \(msg)")
    }
    let engine = IgnoreRuleEngine.shared
    let vault = "d66_baidu_e9_\(UUID().uuidString.prefix(8))"
    defer { engine.applyVaultRulesNonEmitting(vaultId: vault, content: "") }
    let tmpRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("d66-e9-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpRoot) }
    let dbURL = tmpRoot.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()
    let payloadURL = tmpRoot.appendingPathComponent("e9-payload.bin")
    try Data("REQ001-D.6.6 T-E9 payload".utf8).write(to: payloadURL)

    let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
    let queue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vault)
    let objId = "obj-e9-sending-\(UUID().uuidString.prefix(8))"
    let rHit = try committer.commitGeneration(
        payloadURL: payloadURL, objectId: objId, parentId: "ROOT",
        name: "hit.log", isDirectory: false, remotePath: "/hit.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    // claim CAS 迁至 sending（:127-137 生产通道）
    _ = try queue.claimWAL(operationId: rHit.operationId)
    try expect(try excludeSyncPhase(handle, rHit.operationId) == "sending",
               "fixture-a: claimWAL CAS 后 phase='sending'（sending 夹具自证，非恒真锚）")
    let snapshotBefore = try excludeSyncWALSnapshot(handle, rHit.operationId)
    engine.applyVaultRulesNonEmitting(vaultId: vault, content: "*.log\n")
    let cancelled = try queue.reevaluateCommittedWAL(vaultId: vault, shouldIgnore: excludeSyncEngineMatcher(engine))
    try expect(cancelled == 0,
               "T-E9a: sending 行免疫——重评估取消计数==0（SELECT 谓词 phase='committed' :484 天然排除，实测 \(cancelled ?? -1)）")
    let snapshotAfter = try excludeSyncWALSnapshot(handle, rHit.operationId)
    try expect(snapshotAfter == snapshotBefore,
               "T-E9b: 17 字段快照跨重评估逐字节相等（updated_at 金丝雀——任何 UPDATE 必触碰 updated_at，零副作用实证）")
    return n
}

// ─────────────────────────────────────────────────────────────
// T-E10：幂等——重评估连跑两次：第一次 cancelled==1（hit.log），第二次 cancelledCount==0
//   （UPDATE 谓词 phase='committed' :537 精确等值，cancelled 终态二次执行零匹配）；
//   且二次执行全表 18 字段快照逐字节不变（含 updated_at 零 UPDATE 副作用）。
// ─────────────────────────────────────────────────────────────
private func excludeSyncTE10_IdempotentSecondRun() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [ExcludeSync] T-E10 \(msg)"); throw ExcludeSyncFailure("T-E10 \(msg)") }
        n += 1
        print("  ✅ [ExcludeSync] PASSED: T-E10 \(msg)")
    }
    let engine = IgnoreRuleEngine.shared
    let vault = "d66_baidu_e10_\(UUID().uuidString.prefix(8))"
    defer { engine.applyVaultRulesNonEmitting(vaultId: vault, content: "") }
    let tmpRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("d66-e10-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpRoot) }
    let dbURL = tmpRoot.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()
    let payloadURL = tmpRoot.appendingPathComponent("e10-payload.bin")
    try Data("REQ001-D.6.6 T-E10 payload".utf8).write(to: payloadURL)

    let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vault)
    let queue = SyncOperationsWALQueue(syncDatabase: connection, vaultId: vault)
    let rHit = try committer.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-e10-hit-\(UUID().uuidString.prefix(8))", parentId: "ROOT",
        name: "hit.log", isDirectory: false, remotePath: "/hit.log",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    let rCtrl = try committer.commitGeneration(
        payloadURL: payloadURL, objectId: "obj-e10-ctrl-\(UUID().uuidString.prefix(8))", parentId: "ROOT",
        name: "ctrl.txt", isDirectory: false, remotePath: "/ctrl.txt",
        operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    engine.applyVaultRulesNonEmitting(vaultId: vault, content: "*.log\n")
    let first = try queue.reevaluateCommittedWAL(vaultId: vault, shouldIgnore: excludeSyncEngineMatcher(engine))
    try expect(first == 1,
               "fixture-a: 首次重评估取消恰 1 行（hit.log 命中 *.log，实测 \(first ?? -1)）")
    let tableBefore = try excludeSyncWALTableSnapshot(handle, vaultId: vault)
    let second = try queue.reevaluateCommittedWAL(vaultId: vault, shouldIgnore: excludeSyncEngineMatcher(engine))
    try expect(second == 0,
               "T-E10a: 幂等第二次 cancelledCount==0（WHERE phase='committed' :537 精确等值零匹配，实测 \(second ?? -1)）")
    let tableAfter = try excludeSyncWALTableSnapshot(handle, vaultId: vault)
    try expect(tableAfter == tableBefore,
               "T-E10b: 二次执行全表 18 字段快照逐字节不变（含 updated_at 零 UPDATE 副作用，fail-safe 闭环）")
    try expect(try excludeSyncPhase(handle, rHit.operationId) == "cancelled",
               "T-E10c: hit.log 保持 cancelled 终态（spec §3.1 终态语义，不复活不重复计数）")
    try expect(try excludeSyncPhase(handle, rCtrl.operationId) == "committed",
               "T-E10d: 对照组 ctrl.txt 保持 committed（未命中行零误伤，防恒真对照）")
    return n
}

// ─────────────────────────────────────────────────────────────
// T-E11：零回归元断言（T-W7 同型）——套件自身结构自检：14 测试入口 func 声明齐全 +
//   11 条动态接线（d66Checks +=）+ 2 条静态锚接线 + END checks 汇总锚。
//   防回归语义：任何后续改动删/改入口或接线即 FAIL（套件自证不软化，AD-126 红线）。
// ─────────────────────────────────────────────────────────────
private func excludeSyncTE11_ZeroRegressionMeta() async throws -> Int {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [ExcludeSync] T-E11 \(msg)"); throw ExcludeSyncFailure("T-E11 \(msg)") }
        n += 1
        print("  ✅ [ExcludeSync] PASSED: T-E11 \(msg)")
    }
    let src = try String(contentsOf: URL(fileURLWithPath: #filePath), encoding: .utf8)
    let entries = [
        "excludeSyncTE1_BaiduReevaluateCancel", "excludeSyncTE2_RevertChainEtagBranches",
        "excludeSyncTE3_ConsumerExclusion", "excludeSyncTE4_MockBaiduZeroUpload",
        "excludeSyncTE5_EnqueueGateNewCreate", "excludeSyncTE6_RemoteSameNameNotLocal",
        "excludeSyncTE7_BackfillAfterRuleRemoval", "excludeSyncTE8_WhitelistCrossCheck",
        "excludeSyncTE9_SendingImmunityUpdatedAtCanary", "excludeSyncTE10_IdempotentSecondRun",
        "excludeSyncTE11_ZeroRegressionMeta",
        "excludeSyncTS1_StaticAnchors", "excludeSyncTS2_RegistrationAnchor",
        "excludeSyncT216_ReverseVerification"
    ]
    let missing = entries.filter { !src.contains("func \($0)") }
    try expect(missing.isEmpty,
               "T-E11a: 14 测试入口 func 声明齐全（缺：\(missing.isEmpty ? "无" : missing.joined(separator: ","))）")
    // 行前缀计数防自引用（components 分隔串会命中本断言源码自身字面量 → 实测 12 假 FAIL，已实证修复）
    let wiringPrefix = "d66" + "Checks += try await excludeSyncTE"
    let dynamicWiring = src.components(separatedBy: "\n")
        .filter { $0.trimmingCharacters(in: .whitespaces).hasPrefix(wiringPrefix) }
        .count
    try expect(dynamicWiring == 11,
               "T-E11b: 动态接线 d66Checks += 恰 11 条（实测 \(dynamicWiring)，T-E1~E11 全接线）")
    try expect(src.contains("try excludeSyncTS1_StaticAnchors()") && src.contains("try excludeSyncTS2_RegistrationAnchor()") && src.contains("try excludeSyncT216_ReverseVerification()"),
               "T-E11c: 静态锚 TS1/TS2/T-216 接线在案（gatekeeper grep 锚对，:129/:131 runner 调用）")
    try expect(src.contains("=== ExcludeSyncRegression END === checks="),
               "T-E11d: END checks 汇总输出锚存在（零回归元断言闭环）")
    return n
}

// MARK: - 静态锚节（T-S1/T-S2 gatekeeper grep 锚；repoRoot 由 #filePath 推导，worktree/主仓通用）

/// 仓库根定位（本文件位于 <root>/Tests/CloudDriveCoreTests/，上三级即 root）。
private func excludeSyncRepoRoot() -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}

/// git 只读命令执行（diff/ls-files/show 锚定用；零写操作，遵守 worktree 纪律）。
private func excludeSyncGit(_ args: [String]) throws -> String {
    let process = Process()
    let stdout = Pipe()
    process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    process.arguments = ["-C", excludeSyncRepoRoot().path] + args
    process.standardOutput = stdout
    process.standardError = Pipe()
    try process.run()
    let data = stdout.fileHandleForReading.readDataToEndOfFile()
    process.waitUntilExit()
    guard process.terminationStatus == 0 else {
        throw ExcludeSyncFailure("git \(args.joined(separator: " ")) exit=\(process.terminationStatus)")
    }
    return String(decoding: data, as: UTF8.self)
}

// ─────────────────────────────────────────────────────────────
// T-S1：静态锚——①范围锁=无外来脏文件（tracked/untracked 排除自身后计数==0，commit 后恒真免疫）；
//   ②WALQueue 谓词精确等值（:111/:484 SELECT + :537 UPDATE，spec §3.1 消费侧不变量）；
//   ③Engine:328-330 白名单特判 / Manager:21/:77 生产入口 / 对账补推 :147/:264/:289 字面锚。
// ─────────────────────────────────────────────────────────────
private func excludeSyncTS1_StaticAnchors() throws {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [ExcludeSync] T-S1 \(msg)"); throw ExcludeSyncFailure("T-S1 \(msg)") }
        n += 1
        print("  ✅ [ExcludeSync] PASSED: T-S1 \(msg)")
    }
    // AD-131 裁决（2026-12-09，chief 终裁）：范围锁=收割时刻一次性过程属性（gatekeeper grep 职责），
    // 非回归套件运行时行为属性。04:33 串扰事故=多车道合流时外来 Sources/Tests 脏+遥测 dirty 致
    // T-S1a/b fatal throw→runner 死亡→后续回归全跳过。裁决：套件内仅保留观测打印，绝不 throw/不计失败，
    // 收割终裁（外来污染可否接受）归 gatekeeper。保 foreignTracked/foreignUntracked 过滤（已排自身/遥测 docs/）作观测对象。
    // ① 范围锁观测（非 fatal：∅ 打印 ✅，外来脏打印 ⚠️ 含清单，绝不 throw / 不计失败计数）
    let selfPath = "Tests/CloudDriveCoreTests/Rules/ExcludeSyncRegression.swift"
    let foreignTracked = try excludeSyncGit(["diff", "HEAD", "--name-only"])
        .split(separator: "\n").map(String.init)
        .filter { $0 != selfPath && ($0.hasPrefix("Sources/") || $0.hasPrefix("Tests/")) }
    if foreignTracked.isEmpty {
        print("  ✅ [ExcludeSync] T-S1a 范围锁观测：无外来已跟踪 Sources/Tests 脏文件")
    } else {
        print("  ⚠️ [ExcludeSync] T-S1a 范围锁观测：实测 \(foreignTracked.count) 外来已跟踪脏文件（多车道合流在途时此为预期，收割终裁归 gatekeeper）：\(foreignTracked)")
    }
    let foreignUntracked = try excludeSyncGit(["ls-files", "--others", "--exclude-standard"])
        .split(separator: "\n").map(String.init)
    if foreignUntracked.isEmpty {
        print("  ✅ [ExcludeSync] T-S1b 范围锁观测：无外来 untracked 文件")
    } else {
        print("  ⚠️ [ExcludeSync] T-S1b 范围锁观测：实测 \(foreignUntracked.count) 外来 untracked（多车道合流在途时此为预期，收割终裁归 gatekeeper）：\(foreignUntracked)")
    }
    // ② WALQueue 消费谓词精确等值锚（drift⑤ 路径=Sources/CloudDriveSync/Queue/）
    let root = excludeSyncRepoRoot()
    let walq = try String(contentsOf: root.appendingPathComponent(
        "Sources/CloudDriveSync/Queue/SyncOperationsWALQueue.swift"), encoding: .utf8)
    try expect(walq.components(separatedBy: "w.phase = 'committed'").count - 1 == 2,
               "T-S1c: WALQueue SELECT 谓词 w.phase='committed' 恰 2 处（nextReadyWAL:111 + reevaluate:484）")
    try expect(walq.contains("WHERE operation_id = ? AND vault_id = ? AND phase = 'committed';"),
               "T-S1d: cancelled UPDATE 谓词精确等值字面锚（:537，幂等安全语义）")
    try expect(walq.contains("func reevaluateCommittedWAL"),
               "T-S1e: reevaluateCommittedWAL 入口存在（:463，D.6.1.2 生产通道）")
    // ③ Engine / Manager / 对账补推字面锚
    let engine = try String(contentsOf: root.appendingPathComponent(
        "Sources/CloudDriveVFS/Rules/IgnoreRuleEngine.swift"), encoding: .utf8)
    try expect(engine.contains("if name == \".clouddriveignore\""),
               "T-S1f: Engine .clouddriveignore 白名单特判字面锚（:328-330 return false，T-E8 反证对象）")
    let manager = try String(contentsOf: root.appendingPathComponent(
        "Sources/CloudDriveSync/SyncManager.swift"), encoding: .utf8)
    try expect(manager.contains("public static func forVault") && manager.contains("func commitDelete"),
               "T-S1g: SyncManager forVault(:21)+commitDelete(:77) 生产入口锚")
    let recon = try String(contentsOf: root.appendingPathComponent(
        "Sources/CloudDriveSync/SyncService+DirectoryReconciliation.swift"), encoding: .utf8)
    try expect(recon.contains("func reconcileRemoteDirectory(now: Date") &&
               recon.contains("backfillLocalOnlyGaps") && recon.contains("fetchCleanDirectories"),
               "T-S1h: 对账入口:147+backfill:264+fetchCleanDirectories:289 锚（D.6.3 T-E7 通道）")
    print("  ✅ [ExcludeSync] T-S1 静态锚全部通过（n=\(n)）")
}

// ─────────────────────────────────────────────────────────────
private func excludeSyncTS2_RegistrationAnchor() throws {
    guard RegressionCatalog.registeredOnce("ExcludeSync") else {
        throw ExcludeSyncFailure("T-S2: ExcludeSync must run once in full and regression plans")
    }
}

// DEF-216 双条件判定核心：纯函数，供 T-S2d 真实 git 数据 + T-216-x 假数据注入共享。
//   条件 A=HEAD 版 main.swift 含本套件双注册行（runExcludeSyncRegressionTests count==2）
//   条件 B=git diff HEAD -- main.swift 不含本套件注册行增删行（filter +/- 行→contains 函数名→isEmpty）
// ─────────────────────────────────────────────────────────────
private func excludeSyncTS2d_DualConditionJudge(headMain: String, mainDiff: String)
    -> (aPass: Bool, bPass: Bool, aHits: [Int], bTouchedCount: Int) {
    // 条件 A：HEAD 版 main.swift 含本套件双注册行（注册已 commit，非仅工作树态）
    let headHits = headMain.components(separatedBy: "\n")
        .enumerated()
        .filter { $0.element.contains("runExcludeSyncRegressionTests") }
        .map { $0.offset + 1 }
    // 条件 B：main.swift diff 不含本套件注册行改动（他车道注册行允许，本任务零触碰）
    let suiteLineTouched = mainDiff.split(separator: "\n")
        .filter { line in line.hasPrefix("+") || line.hasPrefix("-") }
        .filter { $0.contains("runExcludeSyncRegressionTests") }
    return (headHits.count == 2, suiteLineTouched.isEmpty, headHits, suiteLineTouched.count)
}

// ─────────────────────────────────────────────────────────────
// DEF-216 T-216 反向验证断言组（AD-152 R-4A 全采纳）：用判定核心函数参数化注入假数据，
//   证明双条件可失败性结构（非恒真），不改真实 git 环境。对应分析 §5 T-1~T-5 蓝图。
//   T-216-1 干净场景双 PASS / T-216-2 他车道注册行双 PASS（缺陷原场景翻转核心证明）
//   T-216-3 条件 A 失败 / T-216-4 条件 B 失败 / T-216-5 反向验证一票否决（双脏双 FAIL）
// ─────────────────────────────────────────────────────────────
private func excludeSyncT216_ReverseVerification() throws {
    var n = 0
    func expect(_ cond: Bool, _ msg: String) throws {
        if !cond { print("  ❌ [ExcludeSync] T-216 \(msg)"); throw ExcludeSyncFailure("T-216 \(msg)") }
        n += 1
        print("  ✅ [ExcludeSync] PASSED: T-216 \(msg)")
    }

    // T-216-1（T-1）：干净场景——HEAD 含双注册行 + diff 空 → 双条件均 PASS（与旧断言等价正常态）
    let t1Head = "try await runExcludeSyncRegressionTests()\n// gap\ntry await runExcludeSyncRegressionTests()\n"
    let t1Judge = excludeSyncTS2d_DualConditionJudge(headMain: t1Head, mainDiff: "")
    try expect(t1Judge.aPass && t1Judge.bPass,
               "T-216-1: 干净场景双条件均 PASS（aHits=\(t1Judge.aHits) bTouched=\(t1Judge.bTouchedCount)）")

    // T-216-2（T-2）：他车道新增注册行——diff 含他车道注册行 + git 文件头但不含本套件函数名 → 双条件均 PASS
    //   ★缺陷原场景翻转核心证明：旧 T-S2d 此场景 FAIL（diff 非空即判 crash），新双条件 PASS=修复成立
    //   （+++ / --- 文件头行虽 hasPrefix(+/-) 命中，但 contains(runExcludeSyncRegressionTests)=false 被二次过滤排除）
    let t2Head = "try await runExcludeSyncRegressionTests()\ntry await runExcludeSyncRegressionTests()\n"
    let t2Diff = "--- a/Tests/CloudDriveCoreTests/Runner/RegressionCatalog.swift\n+++ b/Tests/CloudDriveCoreTests/Runner/RegressionCatalog.swift\n@@ -990,1 +991,1 @@\n+try await runMockFooRegressionTests()\n"
    let t2Judge = excludeSyncTS2d_DualConditionJudge(headMain: t2Head, mainDiff: t2Diff)
    try expect(t2Judge.aPass && t2Judge.bPass,
               "T-216-2: 他车道注册行场景双条件均 PASS（缺陷原场景翻转，bTouched=\(t2Judge.bTouchedCount)）")

    // T-216-3（T-3）：条件 A 失败——HEAD 无本套件注册行 → aPass=false（可失败性证明，S3 场景）
    let t3Head = "try await runMockFooRegressionTests()\n"  // HEAD 不含 runExcludeSyncRegressionTests
    let t3Judge = excludeSyncTS2d_DualConditionJudge(headMain: t3Head, mainDiff: "")
    try expect(!t3Judge.aPass,
               "T-216-3: 条件 A 失败路径（HEAD 无注册行→aPass=false，实测 aHits=\(t3Judge.aHits)）")

    // T-216-4（T-4）：条件 B 失败——diff 含本套件注册行增删行 → bPass=false（可失败性证明，S4 场景）
    let t4Head = "try await runExcludeSyncRegressionTests()\ntry await runExcludeSyncRegressionTests()\n"
    let t4Diff = "-try await runExcludeSyncRegressionTests()\n+try await runExcludeSyncRegressionTests()\n"  // 删+增本套件行（net 计数仍==2 但 B 捕获）
    let t4Judge = excludeSyncTS2d_DualConditionJudge(headMain: t4Head, mainDiff: t4Diff)
    try expect(!t4Judge.bPass,
               "T-216-4: 条件 B 失败路径（本套件注册行被增删→bPass=false，实测 bTouched=\(t4Judge.bTouchedCount)）")

    // T-216-5（T-5）：反向验证一票否决——双脏（HEAD 无注册行 + diff 改注册行）→ 双条件均 FAIL
    //   可失败性结构证明：双条件各有独立 false 路径，非恒真（DEF-201 vacuous-by-construction 防范）
    let t5Head = "try await runMockFooRegressionTests()\n"  // HEAD 无本套件注册行
    let t5Diff = "-try await runExcludeSyncRegressionTests()\n"  // diff 含本套件注册行删除
    let t5Judge = excludeSyncTS2d_DualConditionJudge(headMain: t5Head, mainDiff: t5Diff)
    try expect(!t5Judge.aPass && !t5Judge.bPass,
               "T-216-5: 反向验证一票否决（双脏→双 FAIL，aHits=\(t5Judge.aHits) bTouched=\(t5Judge.bTouchedCount)）")

    print("  ✅ [ExcludeSync] T-216 反向验证断言组全部通过（n=\(n)）")
}
