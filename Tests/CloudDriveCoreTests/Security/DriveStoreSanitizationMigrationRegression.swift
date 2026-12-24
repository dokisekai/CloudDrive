import Foundation
import CloudDriveCore

// DEF-092 回归：历史落盘 DriveStore JSON 残留秘密清洗迁移（启动时检测 + 重新脱敏落盘）
//
// 缺陷：DEF-006 修复（AD-14 R-1 方案 C）只防未来写入；修复前版本 withoutSecrets
//   只清 clientSecret 而放跑 refreshToken/accessToken/expiresAt，用户既有 drives.json
//   可能已含明文残留（AGENTS.md ded7b34 红线「禁止明文 JSON 存机密」的存量面）。
//
// 修复（AD-306 裁决，方案 A）：Contracts 新增 SavedDriveSanitizer 纯函数
//   （检测判据 = config != config.withoutSecrets，结构性锚定 replacingSecret 唯一变换入口），
//   DriveStore.load() 内联调用：命中即 persist() .atomic 重写清洁副本 + 只计数日志；
//   干净库零 IO，迁移幂等（二次启动零变更）。
//
// 覆盖断言（对应 DEF-092-analysis §5.2 矩阵 T-1~T-9）：
//   T-1  干净库无迁移：changedCount==0 且 cleaned 与输入逐行等值（防恒脏回归）
//   T-2  残留库迁移成功：脏 baidupan 行四字段清空、changedCount==1、re-encode JSON 字节级无标记串
//   T-3  混合行：仅脏行被改，干净行逐字段等值，changedCount==1
//   T-4  幂等二次运行：第二次 changedCount==0 且 cleaned 与第一次全等
//   T-5  全类型对称检测：webdav/s3/smb/ftp/pan123 脏行判脏且清对应字段，local 恒净
//   T-6  检测判据自洽不变量：七型×净/脏 14 态 containsResidualSecret == (c != c.withoutSecrets)
//   T-7  getter 盲区锁定：expiresAt-only / accessToken-only 脏行 secret=="" 仍判脏并清洁
//   T-8  JSON 字节级往返：encode(脏)→decode→sanitize→re-encode，终态无标记串且落盘态即幂等态
//   T-9  非秘密字段保留：脏行清洗后 appID/appKey/appFolderName/rootPath/限额/createdAt/name/id 全等
//
// 传递覆盖（DEF-006 T-6 先例）：DriveStore 在 CloudDriveApp target，CloudDriveTestsRunner
//   不可达；load() 接线（sanitize → 命中 persist + 计数日志）由静态锚 grep + 人工静态审查兜底
//   （learnings #83：app 层不进 test.sh 编译闭包）。本套件经「JSON Data → decode → sanitize →
//   re-encode」字节级往返模拟 load→migrate→persist 全数据路径（与生产同为 Foundation 默认策略）。
//   T-10  ./scripts/test.sh exit 0（邻套件 CredentialSanitization 既有 10 checks 零漂移）。
//
// 日志红线（§4.5）：断言输出只打印布尔/计数；失败消息不含夹具标记串本体。

private enum DriveSanitizeFailure: Error { case assertion(String) }

public func runDriveStoreSanitizationMigrationRegressionTests() throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🧹 Running DriveStore Sanitization Migration Regressions (DEF-092)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func require(_ value: Bool, _ message: String) throws {
        if value {
            print("  ✅ [DriveStoreSanitization] PASSED: \(message)")
        } else {
            print("  ❌ [DriveStoreSanitization] FAILED: \(message)")
            throw DriveSanitizeFailure.assertion(message)
        }
    }

    // MARK: - 夹具（纯内存，标记串全仓唯一）

    let leakedRefresh = "leaked_refresh_DEF092"
    let leakedAccess = "leaked_access_DEF092"
    let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)

    func cleanWebdavDrive() -> SavedDrive {
        SavedDrive(id: "drv-clean-webdav", name: "Clean WebDAV", storageType: .webdav,
                   config: .webdav(WebDAVStorageConfig(baseURL: "https://dav.example.com", username: "u", password: "")),
                   createdAt: fixedDate)
    }
    func cleanBaidupanDrive() -> SavedDrive {
        SavedDrive(id: "drv-clean-baidu", name: "Clean Baidu", storageType: .baidupan,
                   config: .baidupan(BaiduPanStorageConfig(clientSecret: "", refreshToken: "", accessToken: "", expiresAt: nil)),
                   createdAt: fixedDate)
    }
    func cleanLocalDrive() -> SavedDrive {
        SavedDrive(id: "drv-clean-local", name: "Clean Local", storageType: .local,
                   config: .local(LocalStorageConfig(path: "/tmp/local_test")), createdAt: fixedDate)
    }
    /// legacy 脏行：模拟修复前版本落盘——clientSecret 已被旧版清掉，refreshToken/accessToken/expiresAt 逃逸残留
    func legacyDirtyBaidupanDrive() -> SavedDrive {
        SavedDrive(id: "drv-dirty-baidu", name: "Legacy Baidu", storageType: .baidupan,
                   config: .baidupan(BaiduPanStorageConfig(clientSecret: "", refreshToken: leakedRefresh,
                                                           accessToken: leakedAccess, expiresAt: fixedDate)),
                   createdAt: fixedDate)
    }

    // ─────────────────────────────────────────────────────────────────
    // T-1：干净库无迁移（changedCount==0，逐行等值；防恒脏实现 → 本用例必 FAIL）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-1: clean store → no migration (changedCount == 0, rows unchanged)")
        let input = [cleanWebdavDrive(), cleanBaidupanDrive(), cleanLocalDrive()]
        try require(input.allSatisfy { !SavedDriveSanitizer.containsResidualSecret($0.config) },
                    "T-1: precondition — all fixture rows are clean")
        let result = SavedDriveSanitizer.sanitize(input)
        try require(result.changedCount == 0, "T-1: changedCount == 0 on clean store")
        try require(result.cleaned == input, "T-1: cleaned array equals input row-by-row (zero IO semantic)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-2：残留库迁移成功（四字段清空 + 计数 + 字节级无标记串）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-2: dirty store → migrated (4 secret fields cleared, JSON byte-clean)")
        let input = [legacyDirtyBaidupanDrive()]
        try require(SavedDriveSanitizer.containsResidualSecret(input[0].config),
                    "T-2: precondition — fixture row is dirty")
        let result = SavedDriveSanitizer.sanitize(input)
        try require(result.changedCount == 1, "T-2: changedCount == 1")
        guard case .baidupan(let c) = result.cleaned[0].config else {
            throw DriveSanitizeFailure.assertion("T-2: cleaned config is not .baidupan")
        }
        try require(c.clientSecret == "", "T-2: clientSecret == \"\" after sanitize")
        try require(c.refreshToken == "", "T-2: refreshToken == \"\" after sanitize")
        try require(c.accessToken == "", "T-2: accessToken == \"\" after sanitize")
        try require(c.expiresAt == nil, "T-2: expiresAt == nil after sanitize")
        let json = String(data: try JSONEncoder().encode(result.cleaned), encoding: .utf8) ?? ""
        try require(!json.contains(leakedRefresh), "T-2: re-encoded JSON lacks leaked-refresh marker substring")
        try require(!json.contains(leakedAccess), "T-2: re-encoded JSON lacks leaked-access marker substring")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-3：混合行（仅脏行被改，干净行逐字段等值）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-3: mixed rows → only dirty row touched")
        let input = [cleanWebdavDrive(), legacyDirtyBaidupanDrive(), cleanLocalDrive()]
        let result = SavedDriveSanitizer.sanitize(input)
        try require(result.changedCount == 1, "T-3: changedCount == 1 (exactly one dirty row)")
        try require(result.cleaned.count == 3, "T-3: row count preserved")
        try require(result.cleaned[0] == input[0], "T-3: clean webdav row untouched (full field equality)")
        try require(result.cleaned[2] == input[2], "T-3: clean local row untouched (full field equality)")
        try require(result.cleaned[1] != input[1], "T-3: dirty baidupan row was the one modified")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-4：幂等二次运行（二次 sanitize 零变更 → 落到 DriveStore 即二次启动零 IO）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-4: idempotence — second sanitize pass is a no-op")
        let first = SavedDriveSanitizer.sanitize([legacyDirtyBaidupanDrive()])
        try require(first.changedCount == 1, "T-4: precondition — first pass changed 1 row")
        let second = SavedDriveSanitizer.sanitize(first.cleaned)
        try require(second.changedCount == 0, "T-4: second pass changedCount == 0")
        try require(second.cleaned == first.cleaned, "T-4: second pass output identical to first (idempotent)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-5：全类型对称检测（各型脏行判脏且清对应字段；pan123 禁用仍对称判定；local 恒净）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-5: symmetric detection across all storage types")
        let webdav = StorageConfiguration.webdav(WebDAVStorageConfig(baseURL: "https://dav.example.com", username: "u", password: "p"))
        try require(SavedDriveSanitizer.containsResidualSecret(webdav), "T-5: webdav with password judged dirty")
        guard case .webdav(let wc) = webdav.withoutSecrets else { throw DriveSanitizeFailure.assertion("T-5: not webdav") }
        try require(wc.password == "", "T-5: webdav password cleared")

        let s3 = StorageConfiguration.s3(S3StorageConfig(bucket: "bkt", accessKey: "ak", secretKey: "sk"))
        try require(SavedDriveSanitizer.containsResidualSecret(s3), "T-5: s3 with secretKey judged dirty")
        guard case .s3(let sc) = s3.withoutSecrets else { throw DriveSanitizeFailure.assertion("T-5: not s3") }
        try require(sc.secretKey == "", "T-5: s3 secretKey cleared")

        let smb = StorageConfiguration.smb(SMBStorageConfig(host: "nas.local", share: "Data", username: "u", password: "p"))
        try require(SavedDriveSanitizer.containsResidualSecret(smb), "T-5: smb with password judged dirty")
        guard case .smb(let mc) = smb.withoutSecrets else { throw DriveSanitizeFailure.assertion("T-5: not smb") }
        try require(mc.password == "", "T-5: smb password cleared")

        let ftp = StorageConfiguration.ftp(FTPStorageConfig(host: "ftp.example.com", username: "u", password: "p"))
        try require(SavedDriveSanitizer.containsResidualSecret(ftp), "T-5: ftp with password judged dirty")
        guard case .ftp(let fc) = ftp.withoutSecrets else { throw DriveSanitizeFailure.assertion("T-5: not ftp") }
        try require(fc.password == "", "T-5: ftp password cleared")

        let pan123 = StorageConfiguration.pan123(Pan123StorageConfig(clientID: "cid", clientSecret: "cs", accessToken: "at"))
        try require(SavedDriveSanitizer.containsResidualSecret(pan123), "T-5: pan123 with clientSecret+accessToken judged dirty")
        guard case .pan123(let pc) = pan123.withoutSecrets else { throw DriveSanitizeFailure.assertion("T-5: not pan123") }
        try require(pc.clientSecret == "" && pc.accessToken == nil, "T-5: pan123 clientSecret cleared + accessToken nilled")

        let local = StorageConfiguration.local(LocalStorageConfig(path: "/tmp/local_test"))
        try require(!SavedDriveSanitizer.containsResidualSecret(local), "T-5: local row is always clean (no secret field)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-6：检测判据自洽不变量（七型×净/脏 14 态：判据 == (c != c.withoutSecrets) 且符合预期）
    //   —— 把检测判据与 replacingSecret 唯一变换入口结构性锚定，未来新后端分支只改一处
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-6: detection criterion invariant — 7 types × clean/dirty states")
        let states: [(String, StorageConfiguration, Bool)] = [
            ("webdav-clean", .webdav(WebDAVStorageConfig(baseURL: "https://d", username: "u", password: "")), false),
            ("webdav-dirty", .webdav(WebDAVStorageConfig(baseURL: "https://d", username: "u", password: "x")), true),
            ("s3-clean", .s3(S3StorageConfig(bucket: "b", accessKey: "a", secretKey: "")), false),
            ("s3-dirty", .s3(S3StorageConfig(bucket: "b", accessKey: "a", secretKey: "x")), true),
            ("smb-clean", .smb(SMBStorageConfig(host: "h", share: "s", username: "u", password: "")), false),
            ("smb-dirty", .smb(SMBStorageConfig(host: "h", share: "s", username: "u", password: "x")), true),
            ("ftp-clean", .ftp(FTPStorageConfig(host: "h", username: "u", password: "")), false),
            ("ftp-dirty", .ftp(FTPStorageConfig(host: "h", username: "u", password: "x")), true),
            ("pan123-clean", .pan123(Pan123StorageConfig(clientID: "c", clientSecret: "", accessToken: nil)), false),
            ("pan123-dirty", .pan123(Pan123StorageConfig(clientID: "c", clientSecret: "x", accessToken: "y")), true),
            ("local-clean", .local(LocalStorageConfig(path: "/tmp/a")), false),
            ("local-dirty-state", .local(LocalStorageConfig(path: "/tmp/b")), false), // local 无秘密字段，任何形态恒净
            ("baidupan-clean", .baidupan(BaiduPanStorageConfig(clientSecret: "", refreshToken: "", accessToken: "", expiresAt: nil)), false),
            ("baidupan-dirty", .baidupan(BaiduPanStorageConfig(clientSecret: "", refreshToken: "x", accessToken: "", expiresAt: nil)), true),
        ]
        try require(states.count == 14, "T-6: fixture covers 14 states (7 types × 2)")
        for (label, config, expected) in states {
            let detected = SavedDriveSanitizer.containsResidualSecret(config)
            try require(detected == (config != config.withoutSecrets) && detected == expected,
                        "T-6: \(label) — containsResidualSecret == (config != withoutSecrets) == \(expected)")
        }
    }

    // ─────────────────────────────────────────────────────────────────
    // T-7：getter 盲区锁定（secret getter 对此两态返回 ""，证明 != withoutSecrets 判据必要性）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-7: getter blind spots — expiresAt-only / accessToken-only residue still judged dirty")
        // 行 A：tokens 全空但 expiresAt≠nil
        let rowA = StorageConfiguration.baidupan(BaiduPanStorageConfig(clientSecret: "", refreshToken: "", accessToken: "", expiresAt: fixedDate))
        try require((rowA.secret ?? "").isEmpty, "T-7: row A secret getter is blind (returns empty)")
        try require(SavedDriveSanitizer.containsResidualSecret(rowA), "T-7: row A (expiresAt-only) judged dirty")
        guard case .baidupan(let ca) = rowA.withoutSecrets else { throw DriveSanitizeFailure.assertion("T-7: row A not baidupan") }
        try require(ca.expiresAt == nil, "T-7: row A expiresAt cleared after sanitize")

        // 行 B：clientSecret/refreshToken 空但 accessToken≠""
        let rowB = StorageConfiguration.baidupan(BaiduPanStorageConfig(clientSecret: "", refreshToken: "", accessToken: leakedAccess, expiresAt: nil))
        try require((rowB.secret ?? "").isEmpty, "T-7: row B secret getter is blind (returns empty)")
        try require(SavedDriveSanitizer.containsResidualSecret(rowB), "T-7: row B (accessToken-only) judged dirty")
        guard case .baidupan(let cb) = rowB.withoutSecrets else { throw DriveSanitizeFailure.assertion("T-7: row B not baidupan") }
        try require(cb.accessToken == "", "T-7: row B accessToken cleared after sanitize")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-8：JSON 字节级往返（模拟 load→migrate→persist 全数据路径）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-8: JSON byte-level round trip (encode → decode → sanitize → re-encode)")
        let dirtyJSON = try JSONEncoder().encode([legacyDirtyBaidupanDrive()])
        let dirtyString = String(data: dirtyJSON, encoding: .utf8) ?? ""
        try require(dirtyString.contains(leakedRefresh) && dirtyString.contains(leakedAccess),
                    "T-8: precondition — fixture JSON contains both markers before migration")

        let decoded = try JSONDecoder().decode([SavedDrive].self, from: dirtyJSON)
        let migration = SavedDriveSanitizer.sanitize(decoded)
        try require(migration.changedCount == 1, "T-8: decoded legacy store migrated (changedCount == 1)")

        let finalData = try JSONEncoder().encode(migration.cleaned)
        let finalString = String(data: finalData, encoding: .utf8) ?? ""
        try require(!finalString.contains(leakedRefresh), "T-8: persisted JSON lacks leaked-refresh marker substring")
        try require(!finalString.contains(leakedAccess), "T-8: persisted JSON lacks leaked-access marker substring")

        // 落盘态即幂等态：终态 JSON 再 load（decode+sanitize）零变更
        let reloaded = try JSONDecoder().decode([SavedDrive].self, from: finalData)
        let second = SavedDriveSanitizer.sanitize(reloaded)
        try require(second.changedCount == 0, "T-8: persisted state is idempotent (reload changedCount == 0)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-9：非秘密字段保留（只动秘密字段，identity/摘要不漂移）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-9: non-secret fields preserved through sanitize")
        let dirty = SavedDrive(
            id: "drv-dirty-t9", name: "My Baidu", storageType: .baidupan,
            config: .baidupan(BaiduPanStorageConfig(appID: "appid_t9", appKey: "appkey_t9", clientSecret: "",
                                                    appFolderName: "folder_t9", rootPath: "/sub",
                                                    refreshToken: leakedRefresh, accessToken: leakedAccess,
                                                    expiresAt: fixedDate,
                                                    maxRequestsPerMinute: 120, maxRequestsPerDay: 1000)),
            createdAt: fixedDate)
        let result = SavedDriveSanitizer.sanitize([dirty])
        let cleaned = result.cleaned[0]
        guard case .baidupan(let orig) = dirty.config, case .baidupan(let c) = cleaned.config else {
            throw DriveSanitizeFailure.assertion("T-9: configs are not .baidupan")
        }
        try require(cleaned.id == dirty.id, "T-9: id preserved")
        try require(cleaned.name == dirty.name, "T-9: name preserved")
        try require(cleaned.createdAt == dirty.createdAt, "T-9: createdAt preserved")
        try require(c.appID == orig.appID, "T-9: appID preserved")
        try require(c.appKey == orig.appKey, "T-9: appKey preserved")
        try require(c.appFolderName == orig.appFolderName, "T-9: appFolderName preserved")
        try require(c.rootPath == orig.rootPath, "T-9: rootPath preserved")
        try require(c.maxRequestsPerMinute == orig.maxRequestsPerMinute, "T-9: maxRequestsPerMinute preserved")
        try require(cleaned.identity == dirty.identity, "T-9: identity stable (dedup semantics unchanged)")
    }

    print("✅ All drive store sanitization migration regressions passed")
}
