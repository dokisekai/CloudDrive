//
//  CryptomatorLongNameDeflatePaddingRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-152「Cryptomator 长名 deflate 哈希剥 `=` padding（27 字符）vs 官方 cryptofs/Guava
//  base64Url 含 padding（28 字符）=互操作断裂」修复验证回归套件
//
//  修复本体：CryptomatorFormat.swift sha1Base64Url 删除 `.replacingOccurrences(of: "=", with: "")`
//  （AD-185 R-3a 写侧直接切，对齐官方 cryptofs `BaseEncoding.base64Url()` 默认含 padding 与
//  docs.cryptomator.org spec 示例 `IjTsXtReTy6bAAuxzLPV9T0k2vg=.c9s`）。
//  配套：listDirectory 读侧同名 .c9s dedup（AD-185 R-4a，取 contents.c9r/dir.c9r mtime 较新者）。
//
//  测试点：T-2~T-12（三类场景：28 形态写出 / 27 形态旧 vault 读回 / cryptolib 自造 fixture 互开）。
//  原 T-1「task-board 含 DEF-152 字面」为文档簿记断言，docs/team 删除后移除。
//  裁决基线：AD-185 八裁（R-2 读侧永久兼容 27 形态 / R-5 cryptolib 自造 fixture / R-8 独立复算+spec 锚）。
//
//  键空间隔离：d152_ 前缀 + 每用例独立 tempDir + 独立 masterkey（learnings #60，DEF-019 夹具铁律②）。
//  断言纪律：全二元可判禁恒真（learnings #63）；T-3 独立复算禁调 format 自证（B.1.2 T-6 范式）；
//           T-2/T-12 tamper 钉死「修复前红→修复后绿」双态语义。
//

import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDriveCrypto
import CloudDriveVaultFormat
import CloudDriveStorage
import CryptomatorCryptoLib

// MARK: - DEF-152 长名 deflate padding 修复验证套件
public func runCryptomatorLongNameDeflatePaddingRegression() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔐 Running Cryptomator Long-Name Deflate Padding Regressions (DEF-152, d152_ 前缀)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [CryptomatorDeflatePadding] PASSED: \(name)")
        } else {
            print("  ❌ [CryptomatorDeflatePadding] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    func newTempDir(prefix: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    /// 长名夹具：UTF-8 字节数落在 [147, 255] 窗口（>146 触发 encName>220 deflate；≤255 防 NAME_MAX，分析 §8.2）。
    /// "d152_" (5) + tag + "_" (1) + 74×"名" (222) + ".txt" (4) ≈ 234 字节。
    func d152LongName(_ tag: String) -> String {
        "d152_\(tag)_" + String(repeating: "名", count: 74) + ".txt"
    }

    /// 独立复算器（T-3/T-8 用）：CryptoKit Insecure.SHA1 + Foundation base64 + 字母表替换，
    /// **保留 `=` padding**（与官方 Guava base64Url 一致）。禁调 format.sha1Base64Url 自证（B.1.2 T-6 R-5 双锚定先例）。
    func independentDeflateBase(_ encName: String) -> String {
        let digest = Insecure.SHA1.hash(data: Data(encName.utf8))
        return Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
    }

    /// 上传一个短名种子文件，返回其磁盘 .c9r 密文路径与明文尺寸（供手工 .c9s 目录夹具取真实密文）。
    func seedCipherPath(format: CryptomatorFormat, dirId: Data, seedName: String, plainSize: Int) async throws -> String {
        let srcURL = FileManager.default.temporaryDirectory.appendingPathComponent("d152_seed_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: srcURL) }
        try Data(repeating: 0x5A, count: plainSize).write(to: srcURL)
        _ = try await format.uploadFile(localURL: srcURL, name: seedName, parentDirId: dirId)
        let parentDirPath = try format.getDirPath(dirId: dirId)
        let seedEnc = try format.getEncryptedFileName(name: seedName, parentDirId: dirId)
        return "\(parentDirPath)/\(seedEnc)"
    }

    /// 手工构造 .c9s 目录（形态 A=27 字符无 `=` / 形态 B·C=28 字符含 `=` 均可模拟）：
    /// 建目录 + 写 name.c9s（encName UTF-8）+ 复制种子密文为 contents.c9r + 可选设置 contents.c9r mtime。
    /// 返回 .c9s 目录磁盘路径。
    func plantC9sDir(format: CryptomatorFormat, dirId: Data, encName: String, base: String,
                     cipherPath: String, mtime: Date? = nil) async throws -> String {
        let parentDirPath = try format.getDirPath(dirId: dirId)
        let c9sDir = "\(parentDirPath)/\(base).c9s"
        try FileManager.default.createDirectory(atPath: c9sDir, withIntermediateDirectories: true)
        try Data(encName.utf8).write(to: URL(fileURLWithPath: "\(c9sDir)/name.c9s"))
        let contentsPath = "\(c9sDir)/contents.c9r"
        try FileManager.default.copyItem(atPath: cipherPath, toPath: contentsPath)
        if let mtime {
            try FileManager.default.setAttributes([.modificationDate: mtime], ofItemAtPath: contentsPath)
        }
        return c9sDir
    }

    /// 磁盘上 parentDirPath 下所有 .c9s 目录名集合（实检，不经生产代码）。
    func diskC9sDirNames(under parentDirPath: String) -> [String] {
        let urls = (try? FileManager.default.contentsOfDirectory(at: URL(fileURLWithPath: parentDirPath),
                                                                 includingPropertiesForKeys: [.isDirectoryKey])) ?? []
        return urls.filter {
            (try? $0.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true && $0.lastPathComponent.hasSuffix(".c9s")
        }.map { $0.lastPathComponent }.sorted()
    }

    // ════════════════════════════════════════
    // T-2：tamper 静态 — CryptomatorFormat.swift 源码不含 `of: "=", with: ""`
    // 双态钉死：修复前源码含该行（剥 `=` → 27 字符，红）；修复后该行删除（保留 `=` → 28 字符，绿）。
    // 注：生产文件注释中留有免空格变体 `.replacingOccurrences(of:"=",with:"")` 字样（历史注记），
    //     本探针用含空格精确形 `of: "=", with: ""` 不匹配注释、只匹配真实代码行。
    // ════════════════════════════════════════
    do {
        print("  ▶ T-2: tamper 静态—sha1Base64Url 不再剥 `=` padding")
        let cfPath = "Sources/CloudDriveVaultFormat/CryptomatorFormat.swift"
        let cfSrc = try String(contentsOfFile: cfPath, encoding: .utf8)
        // T-2（2026-12-10 DEF-220 追认收窄，同 CryptomatorInterop T-14b 先例）：锚定 sha1Base64Url 函数体——
        // DEF-220 写侧清理（:601 legacyBase 构造 27 字符旧形态检出用）非 sha1Base64Url 剥 padding，旧全文件锚必假红。
        guard let sha1Start = cfSrc.range(of: "func sha1Base64Url") else {
            print("  ❌ [CryptomatorDeflatePadding] FAILED: T-2 sha1Base64Url 函数锚缺失")
            fatalError("Regression failed: T-2 anchor missing")
        }
        let sha1Tail = cfSrc[sha1Start.lowerBound...]
        var sha1End = sha1Tail.endIndex
        for marker in ["\n    public func ", "\n    private func ", "\n    func ", "\n    public static func ", "\n    static func "] {
            if let r = sha1Tail.dropFirst().range(of: marker), r.lowerBound < sha1End {
                sha1End = r.lowerBound
            }
        }
        let sha1Body = String(sha1Tail[sha1Tail.startIndex..<sha1End])
        assert(!sha1Body.contains("of: \"=\", with: \"\""),
               "T-2: CryptomatorFormat.swift 不含 `.replacingOccurrences(of: \"=\", with: \"\")`（修复前红/修复后绿双态）")
        print("[CryptomatorDeflatePadding] T-2 passed (1 check)")
    }

    // ════════════════════════════════════════
    // T-3：独立复算器 == format.sha1Base64Url（禁自证）+ 恰 28 字符 + 末尾含 1 个 `=`
    // SHA-1 输出固定 20 字节 → base64 ⌈20/3⌉×4=28 字符（20%3==2 → 末组 3 数据字符+1 padding）。
    // ════════════════════════════════════════
    do {
        print("  ▶ T-3: sha1Base64Url 独立复算（CryptoKit Insecure.SHA1，保留 `=`）== 生产输出，28 字符含 `=`")
        let localDir = newTempDir(prefix: "d152_t3")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let masterkey = try Masterkey.createNew()
        let format = CryptomatorFormat(masterkey: masterkey, storageClient: LocalStorageClient(),
                                       basePath: localDir.path, shorteningThreshold: 220)
        let dirId = Data()
        let encName = try format.getEncryptedFileName(name: d152LongName("t3"), parentDirId: dirId)

        let independent = independentDeflateBase(encName)
        let produced = format.sha1Base64Url(encName)
        assert(independent == produced,
               "T-3a: 独立 CryptoKit SHA1 复算（保留 `=`）== format.sha1Base64Url（非自证，不同代码路径）")
        assert(produced.count == 28,
               "T-3b: 输出恰 28 字符（SHA1 20B→base64 28 含 padding；实际 \(produced.count)）")
        assert(produced.hasSuffix("="),
               "T-3c: 末尾含 1 个 `=` padding（20%3==2 → 末组 1 padding）")
        print("[CryptomatorDeflatePadding] T-3 passed (3 checks)")
    }

    // ════════════════════════════════════════
    // T-4：getFileRemotePath / getDirectoryRemotePath 长名 → deflatedBase 恰 28 字符含 `=`，双分支一致
    // ════════════════════════════════════════
    do {
        print("  ▶ T-4: getFileRemotePath/getDirectoryRemotePath 长名 → 28 字符含 `=` 双分支一致")
        let localDir = newTempDir(prefix: "d152_t4")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let masterkey = try Masterkey.createNew()
        let format = CryptomatorFormat(masterkey: masterkey, storageClient: LocalStorageClient(),
                                       basePath: localDir.path, shorteningThreshold: 220)
        let dirId = Data()
        let name = d152LongName("t4")
        assert(name.utf8.count >= 147 && name.utf8.count <= 255,
               "T-4a: 长名夹具字节数 \(name.utf8.count) ∈ [147,255]（>146 触发 deflate，≤255 防 NAME_MAX）")

        let (filePath, isShortF, _, sDirF) = try format.getFileRemotePath(name: name, parentDirId: dirId)
        let (_, isShortD, _, sDirD) = try format.getDirectoryRemotePath(name: name, parentDirId: dirId)
        assert(isShortF && isShortD && sDirF != nil && sDirD != nil,
               "T-4b: 长名触发 deflate（文件/目录双分支 isShortened==true）")
        let baseF = String((sDirF! as NSString).lastPathComponent.dropLast(4)) // 去 .c9s
        let baseD = String((sDirD! as NSString).lastPathComponent.dropLast(4))
        assert(baseF.count == 28 && baseF.hasSuffix("="),
               "T-4c: 文件分支 deflatedBase 恰 28 字符含 `=`（实际 \(baseF.count)「\(baseF)」）")
        assert(baseD == baseF,
               "T-4d: 目录分支 deflatedBase == 文件分支（同 sha1，双分支一致）")
        assert(filePath.hasSuffix(".c9s/contents.c9r"),
               "T-4e: 文件 remotePath == <base>.c9s/contents.c9r 形态")
        print("[CryptomatorDeflatePadding] T-4 passed (5 checks)")
    }

    // ════════════════════════════════════════
    // T-5：uploadFile 长名（LocalStorageClient 实检）→ 磁盘恰 1 个 .c9s 目录、名基底 28 字符含 `=`、
    //      name.c9s 字节==encName UTF-8、contents.c9r 存在且尺寸==calculateCiphertextSize(明文)
    // ════════════════════════════════════════
    do {
        print("  ▶ T-5: uploadFile 长名磁盘实检—.c9s 目录名 28 字符含 `=` + name.c9s/contents.c9r 三件套")
        let localDir = newTempDir(prefix: "d152_t5")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let masterkey = try Masterkey.createNew()
        let format = CryptomatorFormat(masterkey: masterkey, storageClient: LocalStorageClient(),
                                       basePath: localDir.path, shorteningThreshold: 220)
        let dirId = Data()
        let name = d152LongName("t5")
        let encName = try format.getEncryptedFileName(name: name, parentDirId: dirId)

        let content = Data("d152_t5 plaintext payload".utf8)
        let srcURL = FileManager.default.temporaryDirectory.appendingPathComponent("d152_t5_src_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: srcURL) }
        try content.write(to: srcURL)
        _ = try await format.uploadFile(localURL: srcURL, name: name, parentDirId: dirId)

        let parentDirPath = try format.getDirPath(dirId: dirId)
        let c9sDirs = diskC9sDirNames(under: parentDirPath)
        assert(c9sDirs.count == 1,
               "T-5a: 磁盘恰 1 个 .c9s 目录（实际 \(c9sDirs.count)：\(c9sDirs)）")
        let base = String(c9sDirs[0].dropLast(4))
        assert(base.count == 28 && base.hasSuffix("="),
               "T-5b: .c9s 目录名基底恰 28 字符含 `=`（实际 \(base.count)「\(base)」）")
        assert(base == independentDeflateBase(encName),
               "T-5c: 磁盘目录名基底 == 独立复算 sha1Base64Url(encName)（写侧==官方规范）")

        let nameC9sBytes = try Data(contentsOf: URL(fileURLWithPath: "\(parentDirPath)/\(c9sDirs[0])/name.c9s"))
        assert(nameC9sBytes == Data(encName.utf8),
               "T-5d: name.c9s 字节 == encName UTF-8（含 .c9r 后缀，无尾部换行）")
        let contentsPath = "\(parentDirPath)/\(c9sDirs[0])/contents.c9r"
        let contentsSize = (try? FileManager.default.attributesOfItem(atPath: contentsPath)[.size] as? Int64) ?? -1
        let expectedCipher = CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: Int64(content.count))
        assert(contentsSize == expectedCipher && expectedCipher > 0,
               "T-5e: contents.c9r 存在且尺寸 \(contentsSize) == calculateCiphertextSize(\(content.count))==\(expectedCipher)")
        print("[CryptomatorDeflatePadding] T-5 passed (5 checks)")
    }

    // ════════════════════════════════════════
    // T-6：形态 A 读回 — 手工构造 27 字符无 `=` 的遗留 .c9s 目录（我方修复前产物形态）→
    //      listDirectory 正确还原明文名 + size（读侧兼容双形态，AD-185 R-2(a) 永久兼容）
    // ════════════════════════════════════════
    do {
        print("  ▶ T-6: 形态 A（27 字符无 `=` 遗留目录）读侧兼容读回")
        let localDir = newTempDir(prefix: "d152_t6")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let masterkey = try Masterkey.createNew()
        let format = CryptomatorFormat(masterkey: masterkey, storageClient: LocalStorageClient(),
                                       basePath: localDir.path, shorteningThreshold: 220)
        let dirId = Data()
        let name = d152LongName("t6")
        let encName = try format.getEncryptedFileName(name: name, parentDirId: dirId)

        // 遗留形态 A 基底 = 修复后 28 字符含 `=` 基底剥去 padding（模拟修复前写侧产物）
        let legacy27 = format.sha1Base64Url(encName).replacingOccurrences(of: "=", with: "")
        assert(legacy27.count == 27 && !legacy27.contains("="),
               "T-6a: 构造的形态 A 基底恰 27 字符且不含 `=`（遗留模拟自证形态正确）")

        let plainSize = 300
        let seedCipher = try await seedCipherPath(format: format, dirId: dirId, seedName: "d152_t6_seed.txt", plainSize: plainSize)
        _ = try await plantC9sDir(format: format, dirId: dirId, encName: encName, base: legacy27, cipherPath: seedCipher)

        let items = try await format.listDirectory(dirId: dirId)
        let found = items.first(where: { $0.name == name.precomposedStringWithCanonicalMapping })
        assert(found != nil,
               "T-6b: listDirectory 从 27 字符无 `=` .c9s 目录正确还原明文名（读侧不按名重推导，L215 按后缀枚举）")
        assert(found?.isDirectory == false && Int64(plainSize) == found?.size,
               "T-6c: 还原项为文件且 size==\(plainSize)（contents.c9r 密文尺寸公式还原）")
        assert(items.filter { $0.name == name.precomposedStringWithCanonicalMapping }.count == 1,
               "T-6d: 该名恰 1 项（无重复）")
        print("[CryptomatorDeflatePadding] T-6 passed (4 checks)")
    }

    // ════════════════════════════════════════
    // T-7：形态 B/C 读回 — 手工构造 28 字符含 `=` 的 .c9s 目录（官方 vault / 修复后新写形态）→
    //      listDirectory 正确还原（读侧双形态兼容的另一腿）
    // ════════════════════════════════════════
    do {
        print("  ▶ T-7: 形态 B/C（28 字符含 `=` 目录）读侧读回")
        let localDir = newTempDir(prefix: "d152_t7")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let masterkey = try Masterkey.createNew()
        let format = CryptomatorFormat(masterkey: masterkey, storageClient: LocalStorageClient(),
                                       basePath: localDir.path, shorteningThreshold: 220)
        let dirId = Data()
        let name = d152LongName("t7")
        let encName = try format.getEncryptedFileName(name: name, parentDirId: dirId)

        let official28 = independentDeflateBase(encName) // 与修复后 format.sha1Base64Url 一致（T-3 已证）
        assert(official28.count == 28 && official28.hasSuffix("="),
               "T-7a: 构造的形态 B/C 基底恰 28 字符含 `=`（官方 vault 形态自证正确）")

        let plainSize = 700
        let seedCipher = try await seedCipherPath(format: format, dirId: dirId, seedName: "d152_t7_seed.txt", plainSize: plainSize)
        _ = try await plantC9sDir(format: format, dirId: dirId, encName: encName, base: official28, cipherPath: seedCipher)

        let items = try await format.listDirectory(dirId: dirId)
        let found = items.first(where: { $0.name == name.precomposedStringWithCanonicalMapping })
        assert(found != nil,
               "T-7b: listDirectory 从 28 字符含 `=` .c9s 目录正确还原明文名（官方 vault 可读）")
        assert(found?.isDirectory == false && Int64(plainSize) == found?.size,
               "T-7c: 还原项为文件且 size==\(plainSize)")
        print("[CryptomatorDeflatePadding] T-7 passed (3 checks)")
    }

    // ════════════════════════════════════════
    // T-8：互开方向① — cryptolib 自造 Format 8 vault fixture（Masterkey.createNew + MasterkeyFile.lock
    //      + CryptomatorVaultConfig.create + LocalStorageClient 承载，b31_ 范式）上传长名文件 →
    //      磁盘 .c9s 目录名 == 独立复算 28 字符含 `=`（本应用写侧==官方规范，AD-41/AD-143 等价 fixture）
    // ════════════════════════════════════════
    do {
        print("  ▶ T-8: 互开①—Format 8 vault fixture 长名写出 == 独立复算 28 字符含 `=`")
        let localDir = newTempDir(prefix: "d152_t8")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let masterkey = try Masterkey.createNew()
        let passphrase = "d152_t8_pw"
        let storage = LocalStorageClient()
        let format = CryptomatorFormat(masterkey: masterkey, storageClient: storage,
                                       basePath: localDir.path, shorteningThreshold: 220)
        let dirId = Data()

        // 发布 vault 三件套之 masterkey + config（Format 8 JWT），复刻 EncryptedCreation crypto-core
        let tmp = FileManager.default.temporaryDirectory
        let mkData = try MasterkeyFile.lock(masterkey: masterkey, vaultVersion: 8, passphrase: passphrase)
        let mkURL = tmp.appendingPathComponent("d152_mk_\(UUID().uuidString)")
        try mkData.write(to: mkURL)
        defer { try? FileManager.default.removeItem(at: mkURL) }
        _ = try await storage.uploadFile(localURL: mkURL, to: "\(localDir.path)/masterkey.cryptomator", mode: .createIfAbsent) { _ in }
        let (_, jwtData) = try CryptomatorVaultConfig.create(masterKey: masterkey, cipherCombo: "SIV_GCM", shorteningThreshold: 220)
        let jwtURL = tmp.appendingPathComponent("d152_jwt_\(UUID().uuidString)")
        try jwtData.write(to: jwtURL)
        defer { try? FileManager.default.removeItem(at: jwtURL) }
        _ = try await storage.uploadFile(localURL: jwtURL, to: "\(localDir.path)/vault.cryptomator", mode: .createIfAbsent) { _ in }
        assert(FileManager.default.fileExists(atPath: "\(localDir.path)/masterkey.cryptomator")
               && FileManager.default.fileExists(atPath: "\(localDir.path)/vault.cryptomator"),
               "T-8a: Format 8 fixture 三件套 masterkey.cryptomator + vault.cryptomator 落盘")

        let name = d152LongName("t8")
        let encName = try format.getEncryptedFileName(name: name, parentDirId: dirId)
        let content = Data("d152_t8 interop payload".utf8)
        let srcURL = tmp.appendingPathComponent("d152_t8_src_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: srcURL) }
        try content.write(to: srcURL)
        _ = try await format.uploadFile(localURL: srcURL, name: name, parentDirId: dirId)

        let parentDirPath = try format.getDirPath(dirId: dirId)
        let c9sDirs = diskC9sDirNames(under: parentDirPath)
        assert(c9sDirs.count == 1,
               "T-8b: fixture vault 长名写出恰 1 个 .c9s 目录")
        let base = String(c9sDirs[0].dropLast(4))
        assert(base == independentDeflateBase(encName),
               "T-8c: 磁盘 .c9s 目录名基底 == 独立复算（CryptoKit SHA1，保留 `=`）")
        assert(base.count == 28 && base.hasSuffix("="),
               "T-8d: 基底恰 28 字符含 `=`（与官方 cryptofs LongFileNameProvider.deflate 输出形态一致）")
        print("[CryptomatorDeflatePadding] T-8 passed (4 checks)")
    }

    // ════════════════════════════════════════
    // T-9：互开方向② — 同 fixture masterkey 经 MasterkeyFile.lock→withContentFromData→unlock 往返后，
    //      fresh CryptomatorFormat 实例 listDirectory 正确还原长名（官方库解锁路径可开我方修复后 vault）
    // ════════════════════════════════════════
    do {
        print("  ▶ T-9: 互开②—masterkey lock→unlock 往返后 fresh 实例读回长名")
        let localDir = newTempDir(prefix: "d152_t9")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let masterkey = try Masterkey.createNew()
        let passphrase = "d152_t9_pw"
        let storage = LocalStorageClient()
        let format = CryptomatorFormat(masterkey: masterkey, storageClient: storage,
                                       basePath: localDir.path, shorteningThreshold: 220)
        let dirId = Data()

        let tmp = FileManager.default.temporaryDirectory
        let mkData = try MasterkeyFile.lock(masterkey: masterkey, vaultVersion: 8, passphrase: passphrase)
        let mkURL = tmp.appendingPathComponent("d152_mk_\(UUID().uuidString)")
        try mkData.write(to: mkURL)
        defer { try? FileManager.default.removeItem(at: mkURL) }
        _ = try await storage.uploadFile(localURL: mkURL, to: "\(localDir.path)/masterkey.cryptomator", mode: .createIfAbsent) { _ in }

        let name = d152LongName("t9")
        let content = Data(repeating: 0x42, count: 512)
        let srcURL = tmp.appendingPathComponent("d152_t9_src_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: srcURL) }
        try content.write(to: srcURL)
        _ = try await format.uploadFile(localURL: srcURL, name: name, parentDirId: dirId)

        // 官方库解锁路径往返：读 masterkey 文件 → withContentFromData → unlock → 新 Masterkey
        let mkRead = try Data(contentsOf: URL(fileURLWithPath: "\(localDir.path)/masterkey.cryptomator"))
        let mkFile = try MasterkeyFile.withContentFromData(data: mkRead)
        let unlocked = try mkFile.unlock(passphrase: passphrase)
        let freshFormat = CryptomatorFormat(masterkey: unlocked, storageClient: storage,
                                            basePath: localDir.path, shorteningThreshold: 220)
        let items = try await freshFormat.listDirectory(dirId: Data())
        let matched = items.filter { $0.name == name.precomposedStringWithCanonicalMapping }
        assert(matched.count == 1,
               "T-9a: lock→unlock 往返后 fresh 实例 listDirectory 恰 1 项还原长名（实际 \(matched.count)）")
        assert(matched.first?.isDirectory == false && matched.first?.size == Int64(content.count),
               "T-9b: 还原项为文件且 size==\(content.count)")
        let dlURL = tmp.appendingPathComponent("d152_t9_dl_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dlURL) }
        try await freshFormat.downloadFile(remotePath: matched[0].remotePath ?? "", to: dlURL)
        assert((try? Data(contentsOf: dlURL)) == content,
               "T-9c: 下载内容 == 原始明文（往返后密钥可用，vault 互开）")
        print("[CryptomatorDeflatePadding] T-9 passed (3 checks)")
    }

    // ════════════════════════════════════════
    // T-10：幂等/链二消除 + 读侧 dedup
    //  10a【链二消除】：手工预建 28 字符含 `=` 目录（模拟官方 vault 长名），uploadFile 同名 modify →
    //      exists 复用该目录不新建 → 磁盘恰 1 个 .c9s + listDirectory 恰 1 项 + 内容==新。
    //      双态钉死：修复前同操作算出 27 字符无 `=` 目录名 → exists 找不到官方含 `=` 目录 → 新建 → 双 .c9s（红）。
    //  10b【R-4a dedup】：同一明文名并存 27/28 双目录（孤儿对），mtime 较新者保留、双向各证一次。
    // ════════════════════════════════════════
    do {
        print("  ▶ T-10: 链二消除（modify 官方含 `=` 目录不产双 .c9s）+ 孤儿对 dedup mtime 较新者保留")
        let localDir = newTempDir(prefix: "d152_t10")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let masterkey = try Masterkey.createNew()
        let format = CryptomatorFormat(masterkey: masterkey, storageClient: LocalStorageClient(),
                                       basePath: localDir.path, shorteningThreshold: 220)
        let dirId = Data()
        let parentDirPath = try format.getDirPath(dirId: dirId)

        // ── 10a：官方目录复用（链二消除） ──
        let name = d152LongName("t10a")
        let encName = try format.getEncryptedFileName(name: name, parentDirId: dirId)
        let official28 = independentDeflateBase(encName)
        let oldSeed = try await seedCipherPath(format: format, dirId: dirId, seedName: "d152_t10a_old.txt", plainSize: 128)
        _ = try await plantC9sDir(format: format, dirId: dirId, encName: encName, base: official28, cipherPath: oldSeed)

        // 修复后 modify：算出含 `=` 同名目录 → exists 命中 → 复用（修复前算出 27 字符 → 不命中 → 新建第二个目录=红）
        let newContent = Data("d152_t10a modified content v2".utf8)
        let srcURL = FileManager.default.temporaryDirectory.appendingPathComponent("d152_t10a_src_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: srcURL) }
        try newContent.write(to: srcURL)
        _ = try await format.uploadFile(localURL: srcURL, name: name, parentDirId: dirId, mode: .forceOverwrite)

        let c9sAfterModify = diskC9sDirNames(under: parentDirPath).filter {
            $0 == "\(official28).c9s" || $0 == "\(official28.replacingOccurrences(of: "=", with: "")).c9s"
        }
        assert(c9sAfterModify.count == 1 && c9sAfterModify[0] == "\(official28).c9s",
               "T-10a1: modify 官方含 `=` 目录后磁盘恰 1 个 .c9s 且即原目录（修复前=新建 27 字符目录产双 .c9s 红）")
        let itemsA = try await format.listDirectory(dirId: dirId)
        let matchedA = itemsA.filter { $0.name == name.precomposedStringWithCanonicalMapping }
        assert(matchedA.count == 1,
               "T-10a2: listDirectory 恰 1 项（无孤儿并列条目，实际 \(matchedA.count)）")
        let dlURL = FileManager.default.temporaryDirectory.appendingPathComponent("d152_t10a_dl_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dlURL) }
        try await format.downloadFile(remotePath: matchedA[0].remotePath ?? "", to: dlURL)
        assert((try? Data(contentsOf: dlURL)) == newContent,
               "T-10a3: 下载 == 新内容（modify 落入原含 `=` 目录，官方内容已被条件覆写）")

        // ── 10b：孤儿对 dedup（R-4a，mtime 较新者保留，双向证明） ──
        let smallSeed = try await seedCipherPath(format: format, dirId: dirId, seedName: "d152_t10b_small.txt", plainSize: 100)
        let bigSeed = try await seedCipherPath(format: format, dirId: dirId, seedName: "d152_t10b_big.txt", plainSize: 5000)
        let now = Date()

        // 孤儿对甲：27 目录较新（100B）vs 28 目录较旧（5000B）→ 期望保留 27 目录内容 size==100
        let nameA = d152LongName("t10bA")
        let encA = try format.getEncryptedFileName(name: nameA, parentDirId: dirId)
        let base28A = independentDeflateBase(encA)
        let base27A = base28A.replacingOccurrences(of: "=", with: "")
        _ = try await plantC9sDir(format: format, dirId: dirId, encName: encA, base: base27A,
                                  cipherPath: smallSeed, mtime: now)
        _ = try await plantC9sDir(format: format, dirId: dirId, encName: encA, base: base28A,
                                  cipherPath: bigSeed, mtime: now.addingTimeInterval(-3600))

        // 孤儿对乙：27 目录较旧（5000B）vs 28 目录较新（100B）→ 期望保留 28 目录内容 size==100
        let nameB = d152LongName("t10bB")
        let encB = try format.getEncryptedFileName(name: nameB, parentDirId: dirId)
        let base28B = independentDeflateBase(encB)
        let base27B = base28B.replacingOccurrences(of: "=", with: "")
        _ = try await plantC9sDir(format: format, dirId: dirId, encName: encB, base: base27B,
                                  cipherPath: bigSeed, mtime: now.addingTimeInterval(-3600))
        _ = try await plantC9sDir(format: format, dirId: dirId, encName: encB, base: base28B,
                                  cipherPath: smallSeed, mtime: now)

        let plantedDirs = diskC9sDirNames(under: parentDirPath)
        assert(plantedDirs.contains("\(base27A).c9s") && plantedDirs.contains("\(base28A).c9s")
               && plantedDirs.contains("\(base27B).c9s") && plantedDirs.contains("\(base28B).c9s"),
               "T-10b1: 两对孤儿目录（27 无 `=` + 28 含 `=`）已按夹具植入磁盘")

        let itemsB = try await format.listDirectory(dirId: dirId)
        let matchedPairA = itemsB.filter { $0.name == nameA.precomposedStringWithCanonicalMapping }
        assert(matchedPairA.count == 1 && matchedPairA.first?.size == 100,
               "T-10b2: 孤儿对甲 dedup 恰 1 项且保留较新者（27 目录 100B 新 > 28 目录 5000B 旧 → size==100，实际 \(matchedPairA.count)/\(matchedPairA.first?.size ?? -1)）")
        let matchedPairB = itemsB.filter { $0.name == nameB.precomposedStringWithCanonicalMapping }
        assert(matchedPairB.count == 1 && matchedPairB.first?.size == 100,
               "T-10b3: 孤儿对乙 dedup 恰 1 项且保留较新者（28 目录 100B 新 > 27 目录 5000B 旧 → size==100，双向证明 mtime 裁决非目录名偏好，实际 \(matchedPairB.count)/\(matchedPairB.first?.size ?? -1)）")
        print("[CryptomatorDeflatePadding] T-10 passed (6 checks)")
    }

    // ════════════════════════════════════════
    // T-11：spec 字面锚 — docs.cryptomator.org 官方 Name Shortening 示例
    //      `IjTsXtReTy6bAAuxzLPV9T0k2vg=.c9s`（27 数据字符 + 1 个 `=` = 28 字符基底含 padding）
    //      与我方修复后输出结构等价（同一正则形态）
    // ════════════════════════════════════════
    do {
        print("  ▶ T-11: spec 字面锚 IjTsXtReTy6bAAuxzLPV9T0k2vg=.c9s（28 字符含 `=`）结构等价")
        let specExample = "IjTsXtReTy6bAAuxzLPV9T0k2vg=.c9s" // docs.cryptomator.org/security/vault Name Shortening 官方示例
        assert(specExample.count == 32,
               "T-11a: spec 示例全长 32（28 基底 + 4 后缀，实际 \(specExample.count)）")
        let specBase = String(specExample.dropLast(4))
        let specRegex = try NSRegularExpression(pattern: "^[0-9A-Za-z\\-_]{27}=$")
        let specRange = NSRange(specBase.startIndex..<specBase.endIndex, in: specBase)
        assert(specBase.count == 28 && specRegex.firstMatch(in: specBase, range: specRange) != nil,
               "T-11b: spec 示例基底恰 28 字符且匹配 ^[0-9A-Za-z\\-_]{27}=$（27 urlsafe 数据字符 + 1 padding）")

        // 我方修复后输出与官方示例同正则形态（结构等价，非等值——输入不同哈希自异）
        let localDir = newTempDir(prefix: "d152_t11")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let masterkey = try Masterkey.createNew()
        let format = CryptomatorFormat(masterkey: masterkey, storageClient: LocalStorageClient(),
                                       basePath: localDir.path, shorteningThreshold: 220)
        let encName = try format.getEncryptedFileName(name: d152LongName("t11"), parentDirId: Data())
        let produced = format.sha1Base64Url(encName)
        let prodRange = NSRange(produced.startIndex..<produced.endIndex, in: produced)
        assert(specRegex.firstMatch(in: produced, range: prodRange) != nil,
               "T-11c: 我方修复后 deflated 基底「\(produced)」与 spec 示例同形态 ^[0-9A-Za-z\\-_]{27}=$（结构等价官方规范）")
        print("[CryptomatorDeflatePadding] T-11 passed (3 checks)")
    }

    // ════════════════════════════════════════
    // T-12：tamper 汇总 — 金色向量钉死（红→绿双态闭环）
    //  sha1("abc") = a9993e364706816aba3e25717850c26c9cd0d89d（RFC 3174 经典向量）
    //  → base64 qZk+NkcGgWq6PiVxeFDCbJzQ2J0= → base64Url qZk-NkcGgWq6PiVxeFDCbJzQ2J0=（28 字符含 `=`）
    //  修复前：剥 `=` → "qZk-NkcGgWq6PiVxeFDCbJzQ2J0"（27 字符）≠ 金色向量 → 红；
    //  修复后：保留 `=` → == 金色向量 → 绿。
    //  同法钉死 T-3/T-4/T-5（27/无`=` 红 vs 28/含`=` 绿）与 T-10a（双 .c9s 红 vs 单目录复用绿）双态语义。
    // ════════════════════════════════════════
    do {
        print("  ▶ T-12: tamper 汇总—金色向量 sha1Base64Url(\"abc\") == qZk-NkcGgWq6PiVxeFDCbJzQ2J0=")
        let localDir = newTempDir(prefix: "d152_t12")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let masterkey = try Masterkey.createNew()
        let format = CryptomatorFormat(masterkey: masterkey, storageClient: LocalStorageClient(),
                                       basePath: localDir.path, shorteningThreshold: 220)
        let golden = "qZk-NkcGgWq6PiVxeFDCbJzQ2J0=" // RFC 3174 sha1("abc") → base64Url 含 padding
        let produced = format.sha1Base64Url("abc")
        assert(produced == golden,
               "T-12a: 金色向量钉死 sha1Base64Url(\"abc\") == \"\(golden)\"（修复前=27 字符无 `=` 红 / 修复后=28 字符含 `=` 绿，实际「\(produced)」）")
        assert(independentDeflateBase("abc") == golden,
               "T-12b: 独立复算器（CryptoKit 保留 `=`）对同一输入 == 同一金色向量（双路径互证）")
        print("[CryptomatorDeflatePadding] T-12 passed (2 checks)")
    }

    print("\n✅ [CryptomatorDeflatePadding] All T-1~T-12 PASSED (DEF-152，28 字符含 `=` 写出 / 27 形态读回 / 互开 / dedup)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
}
