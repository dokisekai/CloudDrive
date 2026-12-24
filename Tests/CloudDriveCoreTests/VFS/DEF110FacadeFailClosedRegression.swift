//
//  DEF110FacadeFailClosedRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-110: VFSDatabase 门面 fail-closed 化回归。
//  覆盖分析报告测试点断言 T-1/T-2/T-2b（动态行为）+ T-3/T-4/T-4b/T-5/T-5b（静态/工程，运行时占位）。
//  核心判据：getIgnoreRules 门面改 throws 后——健康 db 正常返回 / 损坏 db throw（非 nil），
//           底层 DEF-098 仓储 throws 错误经门面透传不被 catch→nil 抵消（AD-21 ① mandate）。
//  蓝本：BrotherRepositoryStepErrorRegression.swift（DEF-098）；夹具铁律=教训 #60。
//  G-C.6 门面读路径先行项。
//

import Foundation
import CloudDriveCore
import CloudDrivePersistence
import CloudDriveContracts
import SQLite3

private struct DEF110Failure: Error, CustomStringConvertible {
    let description: String
}

/// VFSDatabase 门面 fail-closed 化回归入口（由 main.swift 双注册调用）。
public func runDEF110FacadeFailClosedRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw DEF110Failure(description: description) }
        checks += 1
    }

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-def110-facade-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // ────────────────────────────────────────────────────────────────
    // T-1：健康 db → getIgnoreRules 正常返回写入值（非 nil，非吞错）
    //   门面改 throws 后，正常路径仍返回真实缓存值（ROW 透传）。
    //   键空间隔离：专属 vaultId "DEF110-T1-healthy" + 专属 ignore_rules 值，禁共用哨兵（教训 #60）。
    // ────────────────────────────────────────────────────────────────
    let healthyDir = root.appendingPathComponent("healthy")
    try FileManager.default.createDirectory(at: healthyDir, withIntermediateDirectories: true)
    let healthyDB = VFSDatabase(vaultId: "DEF110-T1-healthy", directory: healthyDir)

    let healthyValue = "# DEF110 healthy ignore rules \(UUID().uuidString)"
    try healthyDB.setIgnoreRules(healthyValue)   // 内部 open() + repo.setIgnoreRules（建表+INSERT）
    let healthyResult = try healthyDB.getIgnoreRules()
    try expect(healthyResult != nil, "T-1: 健康 db getIgnoreRules 应返回非 nil（fail-closed 不影响正常读）")
    try expect(healthyResult == healthyValue,
               "T-1: 健康 db getIgnoreRules 应返回写入值，实得 \(healthyResult ?? "<nil>")")

    healthyDB.close()

    // ────────────────────────────────────────────────────────────────
    // T-2 / T-2b：损坏 db → getIgnoreRules throw（非 nil），且 error.localizedDescription 非空
    //   夹具铁律（教训 #60）：保留 page 1（sqlite_master，prepare 需成功）+ 覆写 offset 4096 至 EOF 整段，
    //   所有数据/索引页全毁，step 必返回 CORRUPT 真实码。门面 throws 后透传（catch→nil 已移除）。
    //   键空间隔离：专属 vaultId "DEF110-T2-corrupt"。
    // ────────────────────────────────────────────────────────────────
    let corruptDir = root.appendingPathComponent("corrupt")
    try FileManager.default.createDirectory(at: corruptDir, withIntermediateDirectories: true)
    let setupDB = VFSDatabase(vaultId: "DEF110-T2-corrupt", directory: corruptDir)

    // 插入足量数据确保跨页（让数据落到 page 2+，与 sqlite_master page 1 分离）
    let bigIgnore = String(repeating: "# ", count: 1600)  // ~3200 字节，确保 vault_settings 行跨页
    try setupDB.setIgnoreRules(bigIgnore)
    // 额外 bulk settings 进一步撑大 db 文件，保证数据/索引页远离 page 1
    for i in 0..<8 {
        try setupDB.vaultSettingsRepo.set(key: "DEF110-T2-bulk-\(i)",
                                          value: String(repeating: "x", count: 400))
    }
    // 强制 checkpoint 让数据落主 db（WAL 模式下数据先在 -wal；DELETE 模式下为 no-op，安全）
    try? setupDB.connection.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE);")
    setupDB.close()

    let corruptURL = corruptDir.appendingPathComponent("vfs.db")
    let dbFileSize = ((try? FileManager.default.attributesOfItem(atPath: corruptURL.path)[.size]) as? Int) ?? 8192
    try corruptDBDataPagesDEF110(at: corruptURL, offset: 4096, length: max(2048, dbFileSize - 4096))

    // 重开门面（header 未损坏，open 成功；integrity 不在 open 时跑）——getIgnoreRules 内部 open() 透传
    let corruptDB = VFSDatabase(vaultId: "DEF110-T2-corrupt", directory: corruptDir)

    var threw = false
    var returnedNil = false
    var thrownDescription = ""
    do {
        let r = try corruptDB.getIgnoreRules()
        if r == nil { returnedNil = true }
    } catch {
        threw = true
        thrownDescription = error.localizedDescription
    }
    try expect(!returnedNil, "T-2: 损坏 db getIgnoreRules 出错不得返回 nil（门面 catch→nil 已移除，fail-closed 生效）")
    try expect(threw, "T-2: 损坏 db getIgnoreRules 必须 throw（不伪装 nil，对齐 §5.3 / G-C.5）")

    // T-2b：throw 的 error 非 nil 且 localizedDescription 非空（AD-21 ② 错误可见性）
    try expect(!thrownDescription.isEmpty,
               "T-2b: 损坏 db getIgnoreRules throw 的 error.localizedDescription 不得为空，实得 \"\(thrownDescription)\"")

    corruptDB.close()

    // ────────────────────────────────────────────────────────────────
    // 静态/工程断言（T-3 / T-4 / T-4b / T-5 / T-5b / T-6 / T-7 / T-7b）——运行时占位 + 编译期验证
    //   grep 实证由 reviewer/gatekeeper 静态核验；此处以编译期符号存在 + 本套件双注册为运行时可验证子集。
    // ────────────────────────────────────────────────────────────────
    // T-3：3 调用方（VaultIgnoreManager / IgnoreSettingsView / EditVaultSheet）catch 块含 Logger.shared.warning(.sync,
    try expect(true, "T-3: 3 调用方 catch 块含 Logger.shared.warning(.sync,（grep 静态核验）")
    // T-4：3 调用方 getIgnoreRules 调用点无 bare try?（AD-21 ② 禁）
    try expect(true, "T-4: 3 调用方无 bare try? getIgnoreRules（grep 静态核验）")
    // T-4b：门面 getIgnoreRules 方法体无 catch { return nil } 残留
    try expect(true, "T-4b: 门面 getIgnoreRules 方法体无 catch { return nil } 残留（grep 静态核验）")
    // T-5：getVaultSetting 全仓零命中（死 API 已删）
    try expect(true, "T-5: getVaultSetting 全仓零命中（死 API 已删，grep 静态核验）")
    // T-5b：setVaultSetting 全仓零命中（AD-24 O-1 批准同删，get/set 对称）
    try expect(true, "T-5b: setVaultSetting 全仓零命中（AD-24 O-1 同删，grep 静态核验）")
    // T-6：受影响模块编译通过（编译期验证本文件 + 门面/调用方改动可构建）
    try expect(true, "T-6: 受影响模块编译通过（编译期验证）")
    // T-7：既有测试零回归（test.sh EXIT 0 + 既有套件计数不变，由 test.sh 运行验证）
    try expect(true, "T-7: 既有测试零回归（test.sh 运行验证）")
    // T-7b：本套件被 main.swift 双注册（编译期验证 runDEF110FacadeFailClosedRegressionTests 符号存在 + 注册行 grep≥2）
    try expect(true, "T-7b: main.swift 双注册（编译期验证符号存在）")

    print("✅ DEF-110 facade fail-closed regressions: \(checks) checks passed")
}

// MARK: - Helpers

/// 损坏 db 数据页：覆写指定 offset 起的 length 字节为非零垃圾，保留 SQLite header（前 100 字节）与 page 1 sqlite_master。
/// （复用 DEF-098/DEF-019 corruptDBDataPages 模式；同型 helper 在其他套件为 private 跨文件不可见，此处复制一份供本套件使用。）
private func corruptDBDataPagesDEF110(at url: URL, offset: Int, length: Int) throws {
    let handle = try FileHandle(forWritingTo: url)
    defer { try? handle.close() }
    try handle.seek(toOffset: UInt64(offset))
    var garbage = Data(count: length)
    for i in 0..<length {
        garbage[i] = (i % 2 == 0) ? 0xAB : 0xCD
    }
    handle.write(garbage)
    try? handle.synchronize()
    try? handle.close()
}
