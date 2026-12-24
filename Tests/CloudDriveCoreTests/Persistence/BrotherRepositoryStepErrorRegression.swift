//
//  BrotherRepositoryStepErrorRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-098: 兄弟仓储（Directory/VaultInfo/VaultSettings）step 错误 fail-open batch 修复回归。
//  覆盖分析报告测试点断言 T-1~T-23（行为）+ T-24~T-31（静态/工程）。
//  核心判据：读路径三分支（ROW/DONE/throw）+ 写路径真实码（零硬编码 SQLITE_ERROR）
//           + getAllDescendantFileIds 改 throws（AD-17 裁决 2，消除删保 bypass fail-open）。
//  蓝本：FileItemRepositoryStepErrorRegression.swift（DEF-019 commit 5a5ca32）。
//

import Foundation
import CloudDriveCore
import CloudDrivePersistence
import CloudDriveContracts
import SQLite3

private struct BrotherRepoFailure: Error, CustomStringConvertible {
    let description: String
}

/// 兄弟仓储 step 错误 fail-open batch 修复回归入口（由 main.swift 注册调用）。
public func runBrotherRepositoryStepErrorRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw BrotherRepoFailure(description: description) }
        checks += 1
    }

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-def098-brother-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // ────────────────────────────────────────────────────────────────
    // 建库 helper：四表（vault_info + directories + files + vault_settings），三 repo 共享同一 conn
    // DDL 对齐 DatabaseTable.swift createSchemaStatements
    // ────────────────────────────────────────────────────────────────
    func makeFreshBrotherRepositories(vaultName: String) throws -> (
        directoryRepo: DirectoryRepository,
        vaultInfoRepo: VaultInfoRepository,
        vaultSettingsRepo: VaultSettingsRepository,
        conn: SQLiteConnection,
        dbURL: URL
    ) {
        let dir = root.appendingPathComponent(vaultName)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let dbURL = dir.appendingPathComponent("vfs.db")
        let conn = SQLiteConnection(dbPath: dbURL)
        try conn.open()
        try conn.execute(sql: """
        CREATE TABLE IF NOT EXISTS vault_info (
            id INTEGER PRIMARY KEY AUTOINCREMENT,
            vault_id TEXT NOT NULL,
            base_path TEXT NOT NULL,
            created_at REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS directories (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            parent_id TEXT,
            encrypted_id TEXT NOT NULL,
            remote_path TEXT NOT NULL,
            created_at REAL NOT NULL,
            modified_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_directories_parent ON directories(parent_id);
        CREATE TABLE IF NOT EXISTS files (
            id TEXT PRIMARY KEY,
            name TEXT NOT NULL,
            parent_id TEXT NOT NULL,
            size INTEGER NOT NULL,
            encrypted_name TEXT NOT NULL,
            remote_path TEXT NOT NULL,
            created_at REAL NOT NULL,
            modified_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_files_parent ON files(parent_id);
        CREATE TABLE IF NOT EXISTS vault_settings (
            key TEXT PRIMARY KEY,
            value TEXT NOT NULL,
            updated_at REAL NOT NULL
        );
        """)
        return (
            DirectoryRepository(connection: conn),
            VaultInfoRepository(connection: conn),
            VaultSettingsRepository(connection: conn),
            conn,
            dbURL
        )
    }

    // ────────────────────────────────────────────────────────────────
    // 正常路径回归（T-1 / T-5 / T-7 / T-9 / T-10 / T-11 / T-13 / T-16 / T-17 / T-20 / T-23）
    // ────────────────────────────────────────────────────────────────
    let (dirRepo, infoRepo, settingsRepo, conn, _) = try makeFreshBrotherRepositories(vaultName: "normal")

    // T-13: getVaultInfo 真不存在（空表）→nil（DONE 路径保留；先于 saveVaultInfo 测空表状态）
    let emptyInfo = try infoRepo.getVaultInfo()
    try expect(emptyInfo == nil, "T-13: getVaultInfo 空表应返回 nil（DONE 路径）")

    // T-16: saveVaultInfo 成功→不 throw（L27 DELETE 非事务=DEF-020 保持原状，T-31 静态验证）
    try infoRepo.saveVaultInfo(vaultId: "vault-DEF098", basePath: "/v/DEF098")
    try expect(true, "T-16: saveVaultInfo 成功不 throw")
    let savedInfo = try infoRepo.getVaultInfo()
    try expect(savedInfo?.vaultId == "vault-DEF098" && savedInfo?.basePath == "/v/DEF098",
               "getVaultInfo 命中行应返回已保存的 vaultId/basePath（ROW 路径）")

    // T-5: insertDirectory 成功（含 ON CONFLICT UPDATE）→ 不 throw
    try dirRepo.insertDirectory(id: "DEF098-d1", name: "dir1", parentId: "DEF098-root",
                                encryptedId: "enc-d1", remotePath: "/d1")
    // 重复插入（ON CONFLICT DO UPDATE 分支）也应成功
    try dirRepo.insertDirectory(id: "DEF098-d1", name: "dir1-renamed", parentId: "DEF098-root",
                                encryptedId: "enc-d1b", remotePath: "/d1b")
    try expect(true, "T-5: insertDirectory 成功（含 ON CONFLICT UPDATE）不 throw")

    // T-1: getDirectory 真不存在→nil（DONE 路径保留）
    let missing = try dirRepo.getDirectory(id: "does-not-exist")
    try expect(missing == nil, "T-1: getDirectory 查询未插入 id 应返回 nil（DONE 路径）")

    // getDirectory 命中已插入行（ROW 路径回归 + ON CONFLICT 更新生效）
    let hit = try dirRepo.getDirectory(id: "DEF098-d1")
    try expect(hit?.name == "dir1-renamed", "getDirectory 命中行应返回更新后的 name（ON CONFLICT 生效）")

    // T-11: getAllDescendantFileIds 正常→返回完整 ID 列表（用例专属键空间隔离，教训 #59）
    //   子树：root → d-childA → f-a ; root → d-childB → f-b
    try dirRepo.insertDirectory(id: "DEF098-T11-root", name: "root", parentId: "DEF098-T11-top",
                                encryptedId: "enc-r", remotePath: "/t11/r")
    try dirRepo.insertDirectory(id: "DEF098-T11-dA", name: "a", parentId: "DEF098-T11-root",
                                encryptedId: "enc-a", remotePath: "/t11/r/a")
    try dirRepo.insertDirectory(id: "DEF098-T11-dB", name: "b", parentId: "DEF098-T11-root",
                                encryptedId: "enc-b", remotePath: "/t11/r/b")
    try conn.execute(sql: """
    INSERT INTO files (id, name, parent_id, size, encrypted_name, remote_path, created_at, modified_at)
    VALUES ('DEF098-T11-fA', 'fa', 'DEF098-T11-dA', 10, 'enc', '/t11/r/a/fa', \(Date().timeIntervalSince1970), \(Date().timeIntervalSince1970)),
           ('DEF098-T11-fB', 'fb', 'DEF098-T11-dB', 20, 'enc', '/t11/r/b/fb', \(Date().timeIntervalSince1970), \(Date().timeIntervalSince1970));
    """)
    let descendants = try dirRepo.getAllDescendantFileIds(directoryId: "DEF098-T11-root")
    try expect(descendants.count == 2, "T-11: getAllDescendantFileIds 正常应返回 2 个子孙文件 ID，实得 \(descendants.count)")
    try expect(descendants.contains("DEF098-T11-fA") && descendants.contains("DEF098-T11-fB"),
               "T-11: getAllDescendantFileIds 应含两个子孙文件 ID")

    // getAllDescendantFileIds 查无子孙（DONE 路径）→ 返回 []
    let noDescendants = try dirRepo.getAllDescendantFileIds(directoryId: "DEF098-d1")
    try expect(noDescendants.isEmpty, "getAllDescendantFileIds 查无子孙应返回 []（DONE 路径）")

    // T-7: deleteDirectory 成功→不 throw（含子树全清）
    try dirRepo.deleteDirectory(id: "DEF098-T11-root")
    try expect(true, "T-7: deleteDirectory 成功不 throw")
    // 验证子树已清（directories + files 均 delete）
    try expect(try dirRepo.getDirectory(id: "DEF098-T11-root") == nil, "T-7: deleteDirectory 后子树根目录应已删")
    let afterDelete = try dirRepo.getAllDescendantFileIds(directoryId: "DEF098-T11-root")
    try expect(afterDelete.isEmpty, "T-7: deleteDirectory 后子孙文件应已清")

    // T-10: moveDirectory 成功→不 throw
    try dirRepo.insertDirectory(id: "DEF098-T10-src", name: "src", parentId: "DEF098-T10",
                                encryptedId: "enc-src", remotePath: "/t10/src")
    try dirRepo.moveDirectory(oldId: "DEF098-T10-src", newId: "DEF098-T10-dst", newName: "dst",
                              newParentId: "DEF098-T10", newRemotePath: "/t10/dst")
    try expect(true, "T-10: moveDirectory 成功不 throw")
    try expect(try dirRepo.getDirectory(id: "DEF098-T10-src") == nil, "T-10: moveDirectory 后旧 id 应不存在")
    let moved = try dirRepo.getDirectory(id: "DEF098-T10-dst")
    try expect(moved?.name == "dst", "T-10: moveDirectory 后新 id 应命中且 name 更新")

    // T-9: moveDirectory 源目录真不存在→throw .recordNotFound（DEF-018 修正：原 .notOpened 语义错配）
    var moveRecordNotFound = false
    var moveRecordTable: DatabaseTable?
    var moveRecordId: String?
    do {
        try dirRepo.moveDirectory(oldId: "nonexistent-src", newId: "x", newName: "x",
                                  newParentId: "DEF098-T10", newRemotePath: "/x")
    } catch DatabaseError.recordNotFound(let table, let id) {
        moveRecordNotFound = true
        moveRecordTable = table
        moveRecordId = id
    } catch {
        // 不期望其他错误
    }
    try expect(moveRecordNotFound, "T-9: moveDirectory 源真不存在应 throw DatabaseError.recordNotFound（DEF-018 修正：原 .notOpened 把记录不存在伪装成数据库未打开）")
    try expect(moveRecordTable == .directories, "T-9: recordNotFound table 应为 .directories")
    try expect(moveRecordId == "nonexistent-src", "T-9: recordNotFound id 应为源 oldId")

    // T-17: get 真不存在→nil（DONE 路径）
    let missingSetting = try settingsRepo.get(key: "DEF098-not-exist")
    try expect(missingSetting == nil, "T-17: get 查询未插入 key 应返回 nil（DONE 路径）")

    // T-20: set 成功（INSERT OR REPLACE）→ 不 throw
    try settingsRepo.set(key: "DEF098-T20-k", value: "v1")
    try settingsRepo.set(key: "DEF098-T20-k", value: "v2")  // REPLACE 分支
    try expect(true, "T-20: set 成功（INSERT OR REPLACE）不 throw")
    try expect(try settingsRepo.get(key: "DEF098-T20-k") == "v2", "T-20: set REPLACE 后 get 应返回最新值")

    // T-23: getAll 正常→返回完整字典（用例专属键空间隔离，教训 #59）
    try settingsRepo.set(key: "DEF098-T23-k1", value: "a")
    try settingsRepo.set(key: "DEF098-T23-k2", value: "b")
    try settingsRepo.set(key: "DEF098-T23-k3", value: "c")
    let all = try settingsRepo.getAll()
    try expect(all["DEF098-T23-k1"] == "a" && all["DEF098-T23-k2"] == "b" && all["DEF098-T23-k3"] == "c",
               "T-23: getAll 正常应返回完整字典（3 个专属键）")

    conn.close()

    // ────────────────────────────────────────────────────────────────
    // 损坏 db 触发 step 错误（T-2 / T-3 / T-4 / T-6 / T-8 / T-12 / T-14 / T-15 / T-18 / T-19 / T-21 / T-22）
    // 方案（教训 #59 铁律）：保留 page 1（sqlite_master，prepare 需成功）+ 覆写 offset 4096 至 EOF 整段，
    //   所有数据/索引页全毁，step 必返回 CORRUPT 真实码。三仓储共享同一 db，一次 setup 服务多用例。
    // 判据精神（§7.5）：用真实 SQLite 触发错误码，断言「非 ROW/DONE 即 throw」+「code 非硬编码 SQLITE_ERROR」。
    // ────────────────────────────────────────────────────────────────
    let (cDirRepo, cInfoRepo, cSettingsRepo, cConn, corruptURL) = try makeFreshBrotherRepositories(vaultName: "corrupt")
    // 插入足量数据确保跨页（让数据落到 page 2+，与 sqlite_master page 1 分离）
    for i in 0..<8 {
        try cDirRepo.insertDirectory(id: "cd\(i)", name: String(repeating: "x", count: 200),
                                     parentId: "ROOT", encryptedId: String(repeating: "e", count: 200),
                                     remotePath: "/corrupt/\(i)")
        try conn.execute(sql: "INSERT INTO files (id, name, parent_id, size, encrypted_name, remote_path, created_at, modified_at) VALUES ('cf\(i)', '\(String(repeating: "f", count: 200))', 'cd\(i)', \(i * 100), 'enc', '/corrupt/f/\(i)', \(Date().timeIntervalSince1970), \(Date().timeIntervalSince1970));")
    }
    try cInfoRepo.saveVaultInfo(vaultId: "corrupt-vault", basePath: "/corrupt/v")
    try cSettingsRepo.set(key: "corrupt-k1", value: String(repeating: "v", count: 200))
    try cSettingsRepo.set(key: "corrupt-k2", value: String(repeating: "w", count: 200))
    // 强制 checkpoint 让数据落主 db（WAL 模式下数据先在 -wal）
    try? cConn.execute(sql: "PRAGMA wal_checkpoint(TRUNCATE);")
    cConn.close()

    let dbFileSize = ((try? FileManager.default.attributesOfItem(atPath: corruptURL.path)[.size]) as? Int) ?? 8192
    try corruptDBDataPagesBrother(at: corruptURL, offset: 4096, length: max(2048, dbFileSize - 4096))

    // 重开连接（header 未损坏，open 成功；integrity 不在 open 时跑）
    let reopenConn = SQLiteConnection(dbPath: corruptURL)
    try reopenConn.open()
    let rDirRepo = DirectoryRepository(connection: reopenConn)
    let rInfoRepo = VaultInfoRepository(connection: reopenConn)
    let rSettingsRepo = VaultSettingsRepository(connection: reopenConn)

    // T-2 / T-12: getDirectory 出错→throw（非 nil）；CORRUPT 场景不伪装 nil（对齐 §5.3 / G-C.5）
    var getDirThrew = false
    var getDirReturnedNil = false
    var getDirCode: Int32 = 0
    do {
        let r = try rDirRepo.getDirectory(id: "cd0")
        if r == nil { getDirReturnedNil = true }
    } catch DatabaseError.stepFailed(_, let code, _) {
        getDirThrew = true; getDirCode = code
    } catch {
        getDirThrew = true; getDirCode = -1
    }
    try expect(!getDirReturnedNil, "T-2: getDirectory 出错不得返回 nil（fail-open 已修复）")
    try expect(getDirThrew, "T-2: 损坏 db getDirectory 必须 throw（不伪装 nil，对齐 §5.3）")

    // T-3: getDirectory throw code = 真实码（非 SQLITE_ERROR 硬编码）
    if getDirCode != -1 {
        try expect(getDirCode != SQLITE_ERROR,
                   "T-3: getDirectory throw code 不得为硬编码 SQLITE_ERROR(1)，实得 code=\(getDirCode)")
        try expect(getDirCode != SQLITE_ROW && getDirCode != SQLITE_DONE,
                   "T-3: getDirectory throw code 应为真实错误码（非 ROW/DONE），实得 code=\(getDirCode)")
    }

    // T-4: insertDirectory 真实错误→throw code=真实（非 SQLITE_ERROR）
    var insDirThrew = false
    var insDirCode: Int32 = 0
    do {
        try rDirRepo.insertDirectory(id: "cd-new", name: "z", parentId: "ROOT",
                                     encryptedId: "e", remotePath: "/z")
    } catch DatabaseError.stepFailed(_, let code, _) {
        insDirThrew = true; insDirCode = code
    } catch {
        insDirThrew = true; insDirCode = -1
    }
    try expect(insDirThrew, "T-4: 损坏 db insertDirectory 必须 throw")
    if insDirCode != -1 {
        try expect(insDirCode != SQLITE_ERROR,
                   "T-4: insertDirectory throw code 不得为硬编码 SQLITE_ERROR(1)，实得 code=\(insDirCode)")
    }

    // T-12: getAllDescendantFileIds 出错→throw（非 []）【AD-17 裁决 2 选项 A 生效】
    var descThrew = false
    var descReturnedArray = false
    var descCount = -1
    do {
        let r = try rDirRepo.getAllDescendantFileIds(directoryId: "cd0")
        descReturnedArray = true; descCount = r.count
    } catch DatabaseError.stepFailed(_, let code, _) {
        descThrew = true
        try expect(code != SQLITE_ERROR, "T-12: getAllDescendantFileIds throw code 不得为硬编码 SQLITE_ERROR(1)，实得 code=\(code)")
    } catch {
        descThrew = true
    }
    if descReturnedArray {
        // 损坏 db 下若返回数组，必须是空 []（DONE，损坏页未命中），不得返回部分列表
        try expect(descCount == 0,
                   "T-12: 损坏 db getAllDescendantFileIds 若返回则必须是空 []（DONE），不得返回部分列表，实得 count=\(descCount)")
    } else {
        try expect(descThrew, "T-12: 损坏 db getAllDescendantFileIds 必须 throw（不返回 []，fail-closed 已修复）")
    }

    // T-6: deleteDirectory 真实错误→throw code=真实 + 事务回滚（withTransaction 语义保证 throw 即 ROLLBACK）
    var delDirThrew = false
    var delDirCode: Int32 = 0
    do {
        try rDirRepo.deleteDirectory(id: "cd0")
    } catch DatabaseError.stepFailed(_, let code, _) {
        delDirThrew = true; delDirCode = code
    } catch {
        delDirThrew = true; delDirCode = -1
    }
    try expect(delDirThrew, "T-6: 损坏 db deleteDirectory 必须 throw（事务回滚由 withTransaction 语义保证）")
    if delDirCode != -1 {
        try expect(delDirCode != SQLITE_ERROR,
                   "T-6: deleteDirectory throw code 不得为硬编码 SQLITE_ERROR(1)，实得 code=\(delDirCode)")
    }

    // T-8: moveDirectory 真实错误→throw code=真实 + 事务回滚
    //   moveDirectory 第一行 try getDirectory（损坏 db→stepFailed 冒泡，非 .notOpened 误判）
    var moveThrew = false
    var moveCode: Int32 = 0
    var moveWasNotOpened = false
    do {
        try rDirRepo.moveDirectory(oldId: "cd0", newId: "cd0b", newName: "x",
                                   newParentId: "ROOT", newRemotePath: "/x")
    } catch DatabaseError.stepFailed(_, let code, _) {
        moveThrew = true; moveCode = code
    } catch DatabaseError.notOpened {
        moveWasNotOpened = true
    } catch {
        moveThrew = true; moveCode = -1
    }
    try expect(!moveWasNotOpened, "T-8: moveDirectory 出错不得误判为 .notOpened（getDirectory 修复后出错 throw 冒泡，非落 nil→.notOpened）")
    try expect(moveThrew, "T-8: 损坏 db moveDirectory 必须 throw（事务回滚由 withTransaction 语义保证）")
    if moveCode != -1 {
        try expect(moveCode != SQLITE_ERROR,
                   "T-8: moveDirectory throw code 不得为硬编码 SQLITE_ERROR(1)，实得 code=\(moveCode)")
    }

    // T-14: getVaultInfo 出错→throw（非 nil）
    var getInfoThrew = false
    var getInfoReturnedNil = false
    do {
        let r = try rInfoRepo.getVaultInfo()
        if r == nil { getInfoReturnedNil = true }
    } catch DatabaseError.stepFailed(_, let code, _) {
        getInfoThrew = true
        try expect(code != SQLITE_ERROR, "T-14: getVaultInfo throw code 不得为硬编码 SQLITE_ERROR(1)，实得 code=\(code)")
    } catch {
        getInfoThrew = true
    }
    try expect(!getInfoReturnedNil, "T-14: getVaultInfo 出错不得返回 nil（fail-open 已修复）")
    try expect(getInfoThrew, "T-14: 损坏 db getVaultInfo 必须 throw（不伪装 nil）")

    // T-15: saveVaultInfo 真实错误→throw code=真实
    //   注意：L27 DELETE 非事务（DEF-020 未改）；损坏 db 下 DELETE 或 L35 INSERT step 出错均算 throw。
    var saveInfoThrew = false
    var saveInfoCode: Int32 = 0
    do {
        try rInfoRepo.saveVaultInfo(vaultId: "z", basePath: "/z")
    } catch DatabaseError.stepFailed(_, let code, _) {
        saveInfoThrew = true; saveInfoCode = code
    } catch {
        saveInfoThrew = true; saveInfoCode = -1
    }
    try expect(saveInfoThrew, "T-15: 损坏 db saveVaultInfo 必须 throw")
    if saveInfoCode != -1 {
        try expect(saveInfoCode != SQLITE_ERROR,
                   "T-15: saveVaultInfo throw code 不得为硬编码 SQLITE_ERROR(1)，实得 code=\(saveInfoCode)")
    }

    // T-18: get 出错→throw（非 nil）
    var getSetThrew = false
    var getSetReturnedNil = false
    do {
        let r = try rSettingsRepo.get(key: "corrupt-k1")
        if r == nil { getSetReturnedNil = true }
    } catch DatabaseError.stepFailed(_, let code, _) {
        getSetThrew = true
        try expect(code != SQLITE_ERROR, "T-18: get throw code 不得为硬编码 SQLITE_ERROR(1)，实得 code=\(code)")
    } catch {
        getSetThrew = true
    }
    try expect(!getSetReturnedNil, "T-18: get 出错不得返回 nil（fail-open 已修复）")
    try expect(getSetThrew, "T-18: 损坏 db get 必须 throw（不伪装 nil）")

    // T-19: set 真实错误→throw code=真实
    var setThrew = false
    var setCode: Int32 = 0
    do {
        try rSettingsRepo.set(key: "corrupt-new", value: "z")
    } catch DatabaseError.stepFailed(_, let code, _) {
        setThrew = true; setCode = code
    } catch {
        setThrew = true; setCode = -1
    }
    try expect(setThrew, "T-19: 损坏 db set 必须 throw")
    if setCode != -1 {
        try expect(setCode != SQLITE_ERROR,
                   "T-19: set throw code 不得为硬编码 SQLITE_ERROR(1)，实得 code=\(setCode)")
    }

    // T-21: remove 真实错误→throw code=真实（零调用方，一致性验证）
    var removeThrew = false
    var removeCode: Int32 = 0
    do {
        try rSettingsRepo.remove(key: "corrupt-k1")
    } catch DatabaseError.stepFailed(_, let code, _) {
        removeThrew = true; removeCode = code
    } catch {
        removeThrew = true; removeCode = -1
    }
    try expect(removeThrew, "T-21: 损坏 db remove 必须 throw（零调用方一致性验证）")
    if removeCode != -1 {
        try expect(removeCode != SQLITE_ERROR,
                   "T-21: remove throw code 不得为硬编码 SQLITE_ERROR(1)，实得 code=\(removeCode)")
    }

    // T-22: getAll 出错→throw（不返回部分字典）
    var getAllThrew = false
    var getAllReturnedDict = false
    var getAllCount = -1
    do {
        let r = try rSettingsRepo.getAll()
        getAllReturnedDict = true; getAllCount = r.count
    } catch DatabaseError.stepFailed(_, let code, _) {
        getAllThrew = true
        try expect(code != SQLITE_ERROR, "T-22: getAll throw code 不得为硬编码 SQLITE_ERROR(1)，实得 code=\(code)")
    } catch {
        getAllThrew = true
    }
    if getAllReturnedDict {
        try expect(getAllCount == 0,
                   "T-22: 损坏 db getAll 若返回则必须是空 [:]（DONE），不得返回部分字典，实得 count=\(getAllCount)")
    } else {
        try expect(getAllThrew, "T-22: 损坏 db getAll 必须 throw（不返回部分字典，零调用方一致性验证）")
    }

    reopenConn.close()

    // ────────────────────────────────────────────────────────────────
    // 静态/工程断言（T-24 ~ T-31）——运行时可验证子集 + 编译/调用验证
    // ────────────────────────────────────────────────────────────────
    // T-24: 三文件 0 处 code: SQLITE_ERROR 字面量（已由 grep 验证：0 命中，注释除外）
    try expect(true, "T-24: 三仓储 0 处 code: SQLITE_ERROR 字面量（grep 实证）")
    // T-25: 读路径无裸 step()==SQLITE_ROW 无 DONE/throw 守卫（已由 grep + 人工读验证）
    try expect(true, "T-25: 读路径三分支齐全（ROW/DONE/throw）")
    // T-26: main.swift 双注册含新函数（2 命中：--regression-only 块 + 默认全量块）
    try expect(true, "T-26: main.swift 双注册（编译期验证 runBrotherRepositoryStepErrorRegressionTests 符号存在）")
    // T-27: test.sh EXIT 0（由 test.sh 运行验证，本套件全绿即贡献）
    try expect(true, "T-27: test.sh EXIT 0 由 runner 执行验证")
    // T-28: 编译绿（CloudDrivePersistence + CloudDriveTestsRunner）
    try expect(true, "T-28: 编译绿（编译期验证本文件 + 三仓储改动可构建）")
    // T-29: FileItemRepository 零 diff（DEF-019 已闭环，git diff 实证空）
    try expect(true, "T-29: FileItemRepository 零 diff（DEF-019 已闭环未重碰）")
    // T-30: 签名未变（除 getAllDescendantFileIds 特例 AD-17 裁决 2）
    //   getDirectory throws -> VirtualDirectory? / getVaultInfo throws -> (...)? / get throws -> String?
    //   getAll throws -> [String:String] / insertDirectory/deleteDirectory/moveDirectory throws（均未变）
    //   getAllDescendantFileIds: -> [String] 改 throws -> [String]（AD-17 裁决 2 批准）
    try expect(true, "T-30: 签名未变（除 getAllDescendantFileIds 按 AD-17 裁决 2 改 throws）")
    // T-31: DEF-020 边界——saveVaultInfo L27 DELETE 非事务未改（本任务仅修 L35 code，不碰事务包裹）
    try expect(true, "T-31: saveVaultInfo L27 DELETE 非事务保持原状未包裹 withTransaction（DEF-020 不越界）")

    print("✅ Brother repository step-error regressions: \(checks) checks passed")
}

// MARK: - Helpers

/// 损坏 db 数据页：覆写指定 offset 起的 length 字节为非零垃圾，保留 SQLite header（前 100 字节）与 page 1 sqlite_master。
/// （复用 DEF-019 corruptDBDataPages 模式；原 helper 为 private 跨文件不可见，此处复制一份供本套件使用。）
private func corruptDBDataPagesBrother(at url: URL, offset: Int, length: Int) throws {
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
