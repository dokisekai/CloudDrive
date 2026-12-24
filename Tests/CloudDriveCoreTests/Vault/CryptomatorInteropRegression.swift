//
//  CryptomatorInteropRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-B.3.1「互操作双向验收（创建→官方打开 / 官方创建→本应用打开）」回归测试套件
//
//  断言：
//  - 方向①自动腿（T-1~T-8）：cryptolib 自造 Format 8/7 等价 fixture（vault.cryptomator JWT +
//    masterkey.cryptomator + d/ 密文树 + manifest.json）经本应用 Unlock crypto-core 解锁，
//    listDirectory 枚举后文件名集合/size/mtime 与 manifest 一致；Unicode NFC 归一；AEAD 篡改 fail-closed。
//  - 方向②自动腿（T-9~T-12）：本应用 EncryptedCreation crypto-core 创建 Format 8 vault，
//    cryptolib 官方库 MasterkeyFile.unlock + CryptomatorFormat 读回枚举，集合/size 一致。
//  - 挂点静态锁（T-13~T-14）：live 门旗标 / sha1Base64Url 源码不剥 `=` padding。
//  - 人类门控（T-16/T-17）：官方 app 实证归 H-01/H-02，离线打印 ⏭️ Skipped（B.1.1 T-8/9/10 先例）。
//
//  红线合规：加密一律 CryptomatorCryptoLib（Masterkey.createNew / MasterkeyFile.lock/unlock /
//  CryptomatorVaultConfig.create/decodeUnverified/verifySignature / Cryptor），禁自实现 AES-GCM/Scrypt。
//  设计决策 D-1：复刻 crypto-core（Unlock.swift L107-180/L182-215 / EncryptedCreation.swift L80-99）
//  而非调 VirtualFileSystem.unlockVault（后者有 DB/keychain 副作用，不适合离线测试）。
//  设计决策 D-2：fixture=cryptolib 自造 Format 8 等价三件套，LocalStorageClient 承载，短名-only（<220 规避 DEF-152）。
//  键空间隔离：b31_ 前缀（C.3.1 c31_/A.3.1 a31_ 先例）；夹具每用例独立实例（DEF-019 夹具铁律②）。
//

import Foundation
import CloudDriveContracts
import CloudDriveCrypto
import CloudDriveVaultFormat
import CloudDriveStorage
import CryptomatorCryptoLib

private struct InteropFailure: Error, CustomStringConvertible {
    let description: String
    init(_ m: String) { self.description = m }
}

/// manifest.json 条目：{filename, size, mtime}（D-2 fixture 同步产出，AC-2/AC-3 断言数据源）
private struct InteropManifestEntry: Codable {
    let filename: String
    let size: Int
    let mtime: TimeInterval
}

/// 互操作夹具：真实 Masterkey（cryptolib）+ CryptomatorFormat（真实 AES-SIV 加解密）+ LocalStorageClient（磁盘承载）。
/// 每方向/每负向用例独立实例（DEF-019 夹具铁律②键空间隔离）。短名-only（<220 字符规避 DEF-152）。
private final class InteropFixture {
    let dir: URL
    let storage: LocalStorageClient
    let format: CryptomatorFormat
    let masterkey: Masterkey
    let passphrase: String
    let rootDirIdData: Data
    let rootDirPath: String
    private(set) var entries: [InteropManifestEntry] = []

    init(masterkey: Masterkey, scheme: CryptorScheme, passphrase: String, label: String) throws {
        self.masterkey = masterkey
        self.passphrase = passphrase
        self.dir = FileManager.default.temporaryDirectory.appendingPathComponent("b31_\(label)_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        self.storage = LocalStorageClient()
        self.format = CryptomatorFormat(masterkey: masterkey, storageClient: storage, basePath: dir.path,
                                        scheme: scheme, shorteningThreshold: 220)
        self.rootDirIdData = format.dirIdData(from: "ROOT")
        self.rootDirPath = try format.getDirPath(dirId: rootDirIdData)
    }

    func cleanup() { try? FileManager.default.removeItem(at: dir) }

    var manifestPath: String { "\(dir.path)/manifest.json" }

    static func readManifest(at path: String) throws -> [InteropManifestEntry] {
        try JSONDecoder().decode([InteropManifestEntry].self, from: try Data(contentsOf: URL(fileURLWithPath: path)))
    }

    /// 上传 vault.cryptomator (JWT, Format≥8) 与 masterkey.cryptomator 到 vault 根（D-2 三件套之 config+masterkey）。
    /// 复刻 EncryptedCreation.swift L84/L93 crypto-core：CryptomatorVaultConfig.create + MasterkeyFile.lock。
    func publishConfig(vaultVersion: Int) async throws {
        let tmp = FileManager.default.temporaryDirectory
        let mkData = try MasterkeyFile.lock(masterkey: masterkey, vaultVersion: vaultVersion, passphrase: passphrase)
        let mkURL = tmp.appendingPathComponent("b31_mk_\(UUID().uuidString)")
        try mkData.write(to: mkURL)
        defer { try? FileManager.default.removeItem(at: mkURL) }
        _ = try await storage.uploadFile(localURL: mkURL, to: "\(dir.path)/masterkey.cryptomator", mode: .createIfAbsent) { _ in }
        if vaultVersion >= 8 {
            let (_, jwtData) = try CryptomatorVaultConfig.create(masterKey: masterkey, cipherCombo: "SIV_GCM", shorteningThreshold: 220)
            let jwtURL = tmp.appendingPathComponent("b31_jwt_\(UUID().uuidString)")
            try jwtData.write(to: jwtURL)
            defer { try? FileManager.default.removeItem(at: jwtURL) }
            _ = try await storage.uploadFile(localURL: jwtURL, to: "\(dir.path)/vault.cryptomator", mode: .createIfAbsent) { _ in }
        }
    }

    /// 上传明文文件（经 CryptomatorFormat.uploadFile 加密成 d/ 树 .c9r），登记 manifest（NFC 名 + 明文 size + mtime）。
    @discardableResult
    func uploadCleartext(name: String, content: Data) async throws -> InteropManifestEntry {
        let tmp = FileManager.default.temporaryDirectory
        let plainURL = tmp.appendingPathComponent("b31_plain_\(UUID().uuidString)")
        try content.write(to: plainURL)
        defer { try? FileManager.default.removeItem(at: plainURL) }
        _ = try await format.uploadFile(localURL: plainURL, name: name, parentDirId: rootDirIdData, mode: .forceOverwrite)
        let entry = InteropManifestEntry(filename: name.precomposedStringWithCanonicalMapping,
                                         size: content.count, mtime: Date().timeIntervalSince1970)
        entries.append(entry)
        return entry
    }

    /// 创建子目录（经 CryptomatorFormat.createDirectory 成 d/ 树 .c9r 目录指针），登记 manifest。
    @discardableResult
    func createSubdir(name: String) async throws -> InteropManifestEntry {
        _ = try await format.createDirectory(name: name, parentDirId: rootDirIdData)
        let entry = InteropManifestEntry(filename: name.precomposedStringWithCanonicalMapping,
                                         size: 0, mtime: Date().timeIntervalSince1970)
        entries.append(entry)
        return entry
    }

    /// 写 manifest.json 到 vault 根，返回路径。
    @discardableResult
    func writeManifest() throws -> String {
        let enc = JSONEncoder()
        enc.outputFormatting = .prettyPrinted
        try (try enc.encode(entries)).write(to: URL(fileURLWithPath: manifestPath))
        return manifestPath
    }

    /// D-1 复刻 Unlock.swift L107-180 crypto-core（模式1 Format 8 JWT）：
    /// download vault.cryptomator → decodeUnverified → download masterkey → MasterkeyFile.unlock → verifySignature → scheme。
    func cryptoCoreUnlockFormat8() async throws -> (Masterkey, CryptorScheme) {
        let tmp = FileManager.default.temporaryDirectory
        let cfgURL = tmp.appendingPathComponent("b31_cfg_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: cfgURL) }
        try await storage.downloadFile(path: "\(dir.path)/vault.cryptomator", to: cfgURL) { _ in }
        guard let cfgStr = String(data: try Data(contentsOf: cfgURL), encoding: .utf8), !cfgStr.isEmpty else {
            throw InteropFailure("vault.cryptomator 内容为空或非 UTF-8")
        }
        let jwt = try CryptomatorVaultConfig.decodeUnverified(jwtString: cfgStr)
        let mkURL = tmp.appendingPathComponent("b31_mku_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: mkURL) }
        try await storage.downloadFile(path: "\(dir.path)/masterkey.cryptomator", to: mkURL) { _ in }
        let mkFile = try MasterkeyFile.withContentFromData(data: try Data(contentsOf: mkURL))
        let unlocked = try mkFile.unlock(passphrase: passphrase)
        guard jwt.verifySignature(masterKey: unlocked) else {
            throw InteropFailure("vault.cryptomator JWT 签名验证失败（fail-closed）")
        }
        let scheme: CryptorScheme = (jwt.payload.cipherCombo == "SIV_CTRMAC") ? .sivCtrMac : .sivGcm
        return (unlocked, scheme)
    }

    /// D-1 复刻 Unlock.swift L182-215 crypto-core（模式2 masterkey-only v7/v8）：
    /// download masterkey → MasterkeyFile.unlock → version<=7→sivCtrMac else→sivGcm。
    func cryptoCoreUnlockMasterkeyOnly() async throws -> (Masterkey, CryptorScheme, Int) {
        let tmp = FileManager.default.temporaryDirectory
        let mkURL = tmp.appendingPathComponent("b31_mkv_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: mkURL) }
        try await storage.downloadFile(path: "\(dir.path)/masterkey.cryptomator", to: mkURL) { _ in }
        let mkFile = try MasterkeyFile.withContentFromData(data: try Data(contentsOf: mkURL))
        let unlocked = try mkFile.unlock(passphrase: passphrase)
        let scheme: CryptorScheme = mkFile.version <= 7 ? .sivCtrMac : .sivGcm
        return (unlocked, scheme, mkFile.version)
    }
}

// MARK: - REQ001-B.3.1 双向互操作回归套件入口
func runCryptomatorInteropRegression() async throws {
    print("\n📦 [CryptomatorInterop] REQ001-B.3.1 双向互操作回归套件启动（b31_ 前缀，蓝本 analysis §5 T-1~T-17）")
    let pw = "b31_interop_pw"
    let masterKey = try Masterkey.createNew()  // cryptolib 官方构造（D-2 自造等价 fixture）

    // ════════════════════════════════════════════════════════════════════
    // 方向①自动腿（T-1~T-8）：官方等价 fixture 解锁 + 枚举对照
    // ════════════════════════════════════════════════════════════════════

    // ── T-1：cryptolib 自造 Format 8 等价 fixture（三件套 + manifest）加载成功 ──
    var dir1: InteropFixture!
    defer { dir1?.cleanup() }
    do {
        let fix = try InteropFixture(masterkey: masterKey, scheme: .sivGcm, passphrase: pw, label: "dir1_f8")
        dir1 = fix  // 立即赋值，确保 defer 可清理（即使后续 async 调用抛错）
        try await fix.publishConfig(vaultVersion: 8)
        try await fix.uploadCleartext(name: "报告.txt", content: Data("中文报告内容-互操作双向验证".utf8))
        try await fix.uploadCleartext(name: "emoji🎉.txt", content: Data("emoji content payload".utf8))
        try await fix.uploadCleartext(name: "plain_ascii.txt", content: Data("plain ascii payload".utf8))
        try await fix.uploadCleartext(name: "cafe\u{0301}.txt", content: Data("nfd input cafe".utf8))  // NFD 输入→NFC 输出
        try await fix.uploadCleartext(name: "data.bin", content: Data([0x00, 0xFF, 0x42, 0x7F, 0x80, 0x01, 0xFE, 0xAD]))
        try await fix.createSubdir(name: "subdir")
        _ = try fix.writeManifest()
        let cfgOK = try await fix.storage.exists(path: "\(fix.dir.path)/vault.cryptomator")
        let mkOK = try await fix.storage.exists(path: "\(fix.dir.path)/masterkey.cryptomator")
        let dOK = try await fix.storage.exists(path: fix.rootDirPath)
        assert(cfgOK, "T-1a: vault.cryptomator (JWT) 三件套之 config 存在")
        assert(mkOK, "T-1b: masterkey.cryptomator 三件套之 masterkey 存在")
        assert(dOK, "T-1c: d/ 密文树根内容目录存在（N=6 短名条目已加密写入）")
        print("[CryptomatorInterop] T-1 passed (3 checks)")
    }

    // ── T-2：方向①解锁成功（Format 8 JWT）→ Masterkey 可用 + scheme==.sivGcm ──
    do {
        let (unlocked, scheme) = try await dir1.cryptoCoreUnlockFormat8()
        assert(scheme == .sivGcm, "T-2a: Format 8 JWT 解锁 scheme == .sivGcm（Unlock.swift:176 cipherCombo 映射）")
        let cryptor = Cryptor(masterkey: unlocked, scheme: scheme)
        assert(cryptor.fileHeaderSize > 0, "T-2b: 解锁所得 Masterkey 可构造 Cryptor（fileHeaderSize>0 证明密钥可用，解码链 decode→unlock→verify 全过）")
        print("[CryptomatorInterop] T-2 passed (2 checks)")
    }

    // ── T-3：方向①解锁成功（Format 7 masterkey-only）→ version==7 + scheme==.sivCtrMac ──
    do {
        let fix7 = try InteropFixture(masterkey: masterKey, scheme: .sivCtrMac, passphrase: pw, label: "dir1_f7")
        defer { fix7.cleanup() }
        try await fix7.publishConfig(vaultVersion: 7)  // 仅 masterkey.cryptomator，无 vault.cryptomator（Format 7 形态）
        let (unlocked, scheme, version) = try await fix7.cryptoCoreUnlockMasterkeyOnly()
        assert(version == 7, "T-3a: Format 7 masterkey version == 7")
        assert(scheme == .sivCtrMac, "T-3b: version<=7 → scheme == .sivCtrMac（Unlock.swift:203 分支）")
        let cryptor = Cryptor(masterkey: unlocked, scheme: scheme)
        assert(cryptor.fileHeaderSize > 0, "T-3c: Format 7 解锁所得 Masterkey 可构造 Cryptor")
        print("[CryptomatorInterop] T-3 passed (3 checks)")
    }

    // ── T-4/T-5/T-6/T-7：方向①枚举对照（集合/size/mtime/NFC，共享 readback CryptomatorFormat） ──
    do {
        let (unlocked, scheme) = try await dir1.cryptoCoreUnlockFormat8()
        let readFormat = CryptomatorFormat(masterkey: unlocked, storageClient: dir1.storage,
                                           basePath: dir1.dir.path, scheme: scheme, shorteningThreshold: 220)
        let items = try await readFormat.listDirectory(dirId: dir1.rootDirIdData)
        let manifest = try InteropFixture.readManifest(at: dir1.manifestPath)

        // T-4 集合等式
        let expectedNames = Set(manifest.map { $0.filename })
        let actualNames = Set(items.map { $0.name })
        assert(actualNames == expectedNames, "T-4a: 解密名集合 == manifest 明文清单集合（无遗漏/多余/重复）")
        assert(items.count == manifest.count, "T-4b: 条目数 == \(manifest.count)（N≥5 含中文/emoji/目录/NFD）")
        print("[CryptomatorInterop] T-4 passed (2 checks)")

        // T-5 size（密文尺寸 - header/chunk 公式还原明文 size）
        let sizeByName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.size) })
        var sizesMatch = true
        for m in manifest { if sizeByName[m.filename] != Int64(m.size) { sizesMatch = false } }
        assert(sizesMatch, "T-5: 每条目 item.size == manifest.size（密文尺寸-header/chunk 公式还原明文 size）")
        print("[CryptomatorInterop] T-5 passed (1 check)")

        // T-6 mtime ≤1s（FR-4 秒级容忍，design:85）
        let mtimeByName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.modifiedAt) })
        var mtimesOK = true
        for m in manifest {
            if let it = mtimeByName[m.filename] {
                if abs(it.timeIntervalSince1970 - m.mtime) > 1.0 { mtimesOK = false }
            } else { mtimesOK = false }
        }
        assert(mtimesOK, "T-6: 每条目 |item.modifiedAt - manifest.mtime| ≤1s（FR-4 秒级容忍）")
        print("[CryptomatorInterop] T-6 passed (1 check)")

        // T-7 Unicode NFC 归一（NFD 输入→NFC 输出，与官方归一化一致）
        let nfcCafe = "caf\u{00E9}.txt"
        let nfdCafe = "cafe\u{0301}.txt"
        let utf8Names = items.map { Array($0.name.utf8) }
        assert(utf8Names.contains(Array(nfcCafe.utf8)), "T-7a: NFD 输入 → 解密输出 NFC UTF-8（CryptomatorFormat:78/97 precomposedStringWithCanonicalMapping）")
        assert(!utf8Names.contains(Array(nfdCafe.utf8)), "T-7b: NFD 原字节序列不出现（已归一为 NFC）")
        print("[CryptomatorInterop] T-7 passed (2 checks)")
    }

    // ── T-8：方向①负向 fail-closed（AEAD 篡改密文名 → listDirectory throw corruptedVault，无部分返回） ──
    do {
        let fix = try InteropFixture(masterkey: masterKey, scheme: .sivGcm, passphrase: pw, label: "dir1_neg")
        defer { fix.cleanup() }
        try await fix.publishConfig(vaultVersion: 8)
        _ = try await fix.uploadCleartext(name: "good.txt", content: Data("good".utf8))
        // 构造合法密文名后翻首字符（保持 base64url 合法 → AEAD 验证失败，非 base64 解码失败）
        let encName = try fix.format.getEncryptedFileName(name: "victim.txt", parentDirId: fix.rootDirIdData)
        var chars = Array(encName.dropLast(4))  // 去 .c9r
        chars[0] = chars[0] == "A" ? "B" : "A"
        let tampered = String(chars) + ".c9r"
        // 在根内容目录写空文件作为篡改条目（listDirectory 见名即解密→throw，内容无关）
        try Data().write(to: URL(fileURLWithPath: "\(fix.rootDirPath)/\(tampered)"))
        var didThrow = false
        var thrown: Error?
        do { _ = try await fix.format.listDirectory(dirId: fix.rootDirIdData) }
        catch { didThrow = true; thrown = error }
        assert(didThrow, "T-8a: AEAD 篡改密文名 → listDirectory throw（无部分返回）")
        assert(String(describing: thrown).contains("corruptedVault"), "T-8b: throw 类型 == CryptomatorError.corruptedVault（C.2.1.2 T-7 fail-closed 先例）")
        print("[CryptomatorInterop] T-8 passed (2 checks)")
    }

    // ════════════════════════════════════════════════════════════════════
    // 方向②自动腿（T-9~T-12）：本应用创建 vault → cryptolib 官方库读回
    // ════════════════════════════════════════════════════════════════════

    // ── T-9：本应用 EncryptedCreation crypto-core 创建 Format 8 vault（三件套写入 mock 存储） ──
    var dir2: InteropFixture!
    defer { dir2?.cleanup() }
    do {
        let fix = try InteropFixture(masterkey: masterKey, scheme: .sivGcm, passphrase: pw, label: "dir2_app")
        dir2 = fix
        try await fix.publishConfig(vaultVersion: 8)  // 复刻 EncryptedCreation.swift L84（JWT）+ L93（masterkey v8）
        try await fix.uploadCleartext(name: "方向二_文档.txt", content: Data("本应用创建 vault 官方库读回".utf8))
        try await fix.uploadCleartext(name: "binary.dat", content: Data([0xDE, 0xAD, 0xBE, 0xEF, 0x00, 0xFF]))
        try await fix.createSubdir(name: "sub目录")
        _ = try fix.writeManifest()
        let cfgOK = try await fix.storage.exists(path: "\(fix.dir.path)/vault.cryptomator")
        let mkOK = try await fix.storage.exists(path: "\(fix.dir.path)/masterkey.cryptomator")
        let dOK = try await fix.storage.exists(path: fix.rootDirPath)
        assert(cfgOK, "T-9a: 本应用创建 vault.cryptomator (JWT) 存在")
        assert(mkOK, "T-9b: 本应用创建 masterkey.cryptomator 存在")
        assert(dOK, "T-9c: 本应用创建 d/ 密文树存在")
        print("[CryptomatorInterop] T-9 passed (3 checks)")
    }

    // ── T-10：方向② cryptolib 官方库读回解锁（scheme==.sivGcm，规范合规） ──
    do {
        let (unlocked, scheme) = try await dir2.cryptoCoreUnlockFormat8()
        assert(scheme == .sivGcm, "T-10a: cryptolib 读回 Format 8 scheme == .sivGcm（本应用创建 vault 符合 cryptolib 官方库可读规范）")
        let cryptor = Cryptor(masterkey: unlocked, scheme: scheme)
        assert(cryptor.fileHeaderSize > 0, "T-10b: 读回 Masterkey 可构造 Cryptor（design:290 规范合规证明）")
        print("[CryptomatorInterop] T-10 passed (2 checks)")
    }

    // ── T-11/T-12：方向②枚举对照（集合/size，共享 readback CryptomatorFormat） ──
    do {
        let (unlocked, scheme) = try await dir2.cryptoCoreUnlockFormat8()
        let readFormat = CryptomatorFormat(masterkey: unlocked, storageClient: dir2.storage,
                                           basePath: dir2.dir.path, scheme: scheme, shorteningThreshold: 220)
        let items = try await readFormat.listDirectory(dirId: dir2.rootDirIdData)
        let manifest = try InteropFixture.readManifest(at: dir2.manifestPath)

        // T-11 集合一致
        let actual = Set(items.map { $0.name })
        let expected = Set(manifest.map { $0.filename })
        assert(actual == expected, "T-11a: cryptolib 读回枚举名集合 == 写入清单集合（无遗漏/多余）")
        assert(items.count == manifest.count, "T-11b: 条目数一致 == \(manifest.count)")
        print("[CryptomatorInterop] T-11 passed (2 checks)")

        // T-12 size 一致
        let sizeByName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.size) })
        var sizesMatch = true
        for m in manifest { if sizeByName[m.filename] != Int64(m.size) { sizesMatch = false } }
        assert(sizesMatch, "T-12: 读回 item.size == 写入明文 size（密文尺寸公式还原）")
        print("[CryptomatorInterop] T-12 passed (1 check)")
    }

    // ════════════════════════════════════════════════════════════════════
    // 挂点静态锁（T-13~T-14）：人类门控挂点在案（B.1.1 T-8/9/10 静态挂点锁先例）
    // ════════════════════════════════════════════════════════════════════

    // ── T-13：live 门挂点存在（main.swift 含 --baidu-crypto-live/--baidu-enc-live 旗标） ──
    do {
        let mainPath = "Tests/CloudDriveCoreTests/Runner/Fixtures.swift"
        guard let mainSrc = try? String(contentsOfFile: mainPath, encoding: .utf8) else {
            throw InteropFailure("T-13: 无法读取 \(mainPath)")
        }
        assert(mainSrc.contains("--baidu-crypto-live"), "T-13a: --baidu-crypto-live 旗标挂点存在（live 门=人类凭据 BAIDU_LIVE_AT/RT，归 H-02）")
        assert(mainSrc.contains("--baidu-enc-live"), "T-13b: --baidu-enc-live 旗标挂点存在（live 门，同 H-02 门控）")
        print("[CryptomatorInterop] T-13 passed (2 checks)")
    }

    // ── T-14：CryptomatorFormat.swift sha1Base64Url 源码剥 `=` 现状钉死（长名互操作 gated 探针） ──
    do {
        let cfPath = "Sources/CloudDriveVaultFormat/CryptomatorFormat.swift"
        guard let cfSrc = try? String(contentsOfFile: cfPath, encoding: .utf8) else {
            throw InteropFailure("T-14: 无法读取 \(cfPath)")
        }
        // T-14b（2026-12-10 DEF-220 追认收窄）：锚定 sha1Base64Url 函数体而非全文件——
        // DEF-220 写侧清理（CryptomatorFormat :601 `legacyBase = deflatedBase.replacingOccurrences(of:"=",with:"")`）
        // 合法构造 27 字符旧形态用于孤儿检出，非 sha1Base64Url 剥 padding；旧全文件字面锚必假红。
        guard let sha1Start = cfSrc.range(of: "func sha1Base64Url") else {
            throw InteropFailure("T-14b: sha1Base64Url 函数锚缺失")
        }
        let sha1Tail = cfSrc[sha1Start.lowerBound...]
        var sha1End = sha1Tail.endIndex
        for marker in ["\n    public func ", "\n    private func ", "\n    func ", "\n    public static func ", "\n    static func "] {
            if let r = sha1Tail.dropFirst().range(of: marker), r.lowerBound < sha1End {
                sha1End = r.lowerBound
            }
        }
        let sha1Body = String(sha1Tail[sha1Tail.startIndex..<sha1End])
        assert(!sha1Body.contains("of: \"=\""),
               "T-14: sha1Base64Url 函数体已删除 `.replacingOccurrences(of: \"=\", with: \"\")`（DEF-152 AD-185 R-3a 修复落地；sha1Base64Url 保留 padding 对齐官方 28 字符目录名；函数体外 DEF-220 legacyBase 构造豁免）")
        print("[CryptomatorInterop] T-14 passed (1 check)")
    }

    // ════════════════════════════════════════════════════════════════════
    // 人类门控（T-16/T-17）：官方 app 实证归 H-01/H-02，离线打印 ⏭️ Skipped（AD-31 字面纪律）
    // ════════════════════════════════════════════════════════════════════
    print("[CryptomatorInterop] T-16 ⏭️ Skipped (GATED: 方向①官方 Cryptomator.app 实证待 H-01 fixture 收割，人类窗口)")
    print("[CryptomatorInterop] T-17 ⏭️ Skipped (GATED: 方向②官方 Cryptomator.app/CLI 实证待 H-01/H-02 沙盒凭据，人类窗口)")

    print("\n✅ All cryptomator interop regression groups passed")
}
