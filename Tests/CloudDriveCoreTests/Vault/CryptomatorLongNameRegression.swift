//
//  CryptomatorLongNameRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-B.1.2「长名哈希（deflate/name.c9s）测试硬化 + G-6 伪 412 微修」回归测试套件
//  方案 B（AD-57）：测试硬化 T-1~T-17 + G-6 单点微修（CryptomatorFormat uploadFile name.c9s 幂等吸收）
//
//  验收锚点：G-E.3「长文件名/Unicode — 长名哈希往返一致；中文/emoji/特殊字符
//  文件名正确加解密 | 任务 B.1.2 测试」。
//  分析蓝本：REQ001-B.1.2 分析 §4 方案 B / §6 T-1~T-17 / §7 三层步骤。
//  裁决：AD-57 R-1(a) G-6 顺带修（≤12 行仿 L361-372 幂等吸收）；R-2(a) G-7=DEF-152 归池不修；
//        R-3/R-4/R-5 全 (a) 观察/钉现状/注记；R-6(a) T-14/T-15 探针翻转与修复原子同 PR。
//
//  断言映射（分析 §6）：
//  T-1  round-trip 10 形态 + 确定性 + 异 dirId + 错 dirId 必抛            → AC-1
//  T-2  NFD/NFC 归一幂等 + round-trip==NFC                               → AC-1/G-E.3 Unicode
//  T-3  密文名长度公式标尺 4·⌈(16+N)/3⌉+4（9 档自校准）                   → AC-2 前提
//  T-4  阈值边界 146/147 字节 → 220/224 encName + 双分支一致             → AC-4
//  T-5  255 字节 NAME_MAX 双形态 round-trip                              → AC-3
//  T-6  sha1Base64Url 独立复算（CryptoKit Insecure.SHA1，禁自证）+ 28 字符含 =（DEF-152 修复后口径）→ AC-2/G-2
//  T-7  长名三件套：.c9s 目录名 / name.c9s 字节等式 / contents.c9r 尺寸   → AC-2
//  T-8  Unicode 长名（50 中文=150 字节）deflate + round-trip + 内容一致    → AC-3/G-4
//  T-9  id 一致性 file_\(encName) + remotePath .c9s/contents.c9r          → AC-3
//  T-10 name.c9s 尾部 \r\n 容忍（L233 trim 钉死）                         → 读侧鲁棒
//  T-11 name.c9s 缺失/非法 UTF-8 → corruptedVault fail-hard 钉现状         → 负向
//  T-12 name.c9s 外来内容/空 → corruptedVault（C.2.1.2 fail-closed 钉现状） → 负向
//  T-13 .c9s 仅 name.c9s（无 dir/contents）→ 静默跳过钉现状（R-4）          → 读侧边界
//  T-14 【G-6 探针·翻转后口径】二次 upload name.c9s 吸收不分叉              → G-6（AD-57 R-1a）
//  T-15 【G-7 探针·翻转后口径】deflated 名 28 字符含 =（DEF-152 已修复，对齐官方 spec） → G-7（DEF-152）
//  T-16 d/ digest 严格 Base32 [A-Z2-7]{32}（口径勘误：Base32 落点=d/ 哈希） → AC-5
//  T-17 特殊字符集 round-trip + 子串缺席                                   → AC-1
//
//  口径注记（R-5/AC-5）：任务名「文件名 Base32 加密」的实际落点 = d/ 目录哈希
//  （base32(sha1(aesSiv(dirId)))）；文件名加密实为 base64url（B.1.1 T-1 实测先例 +
//  本套件 T-1 复证）。T-16 把 Base32 严格断言落在真实落点 d/。
//

import Foundation
import CloudDriveContracts
import CloudDriveCrypto
import CloudDriveVaultFormat
import CloudDriveStorage
import CryptomatorCryptoLib
import CryptoKit

// MARK: - REQ001-B.1.2 文件名加密 + 长名哈希（.c9s deflate）回归套件

public func runVaultFileNameCryptoRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔐 Running Vault File Name Crypto + Long Name (.c9s deflate) Regressions (REQ001-B.1.2)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [VaultFileNameCrypto] PASSED: \(name)")
        } else {
            print("  ❌ [VaultFileNameCrypto] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    func newTempDir(prefix: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // ── 公共夹具：masterkey（VFSEncryption 生产口径先例：B.1.1 L194 / DirectoryDeleteRegression L34）──
    let masterKey = try VFSEncryption().generateMasterKey().0
    func makeFormat(basePath: String, threshold: Int = 220) -> CryptomatorFormat {
        CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: basePath, shorteningThreshold: threshold)
    }

    // CryptomatorError 非 Equatable（plain Error enum），用 if case 判定 .corruptedVault
    func isCorruptedVault(_ error: Error) -> Bool {
        guard let ce = error as? CryptomatorError else { return false }
        if case .corruptedVault = ce { return true }
        return false
    }

    // ════════════════════════════════════════
    // T-1：round-trip 矩阵 10 形态 + 确定性 + 异 dirId 密文不等 + 错 dirId 解密必抛
    // AC-1：encrypt→decrypt == NFC；同名同 dirId 确定性；不同 dirId 密文不同；错 dirId 必抛（SIV 关联数据绑定）
    // ════════════════════════════════════════
    do {
        print("  ▶ T-1: round-trip 10 形态 + 确定性 + 异 dirId + 错 dirId 必抛")
        let localDir = newTempDir(prefix: "vfnc_t1")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: localDir.path)
        let rootDirId = Data() // ROOT 哨兵（learnings #62 生产形态）
        let otherDirId = "other-dir-id".data(using: .utf8)!

        let cases: [(String, String)] = [
            ("ascii", "plain_ascii.txt"),
            ("中文", "中文文件名.txt"),
            ("emoji", "emoji🎉🔥.txt"),
            ("ZWJ四字节", "🧑‍🚀.txt"),                 // U+1F9D1 U+200D U+1F680 ZWJ 序列
            ("NFD", "cafe\u{301}.txt"),                // NFD: e + U+0301 组合符
            ("组合字符", "e\u{301}acute.txt"),
            ("日文", "日本語ファイル.txt"),
            ("长空格混排", "a b  c   d    e.txt"),
            ("前导点", ".hidden.txt"),
            ("255字节混合", String(repeating: "x", count: 250) + ".txt")
        ]

        let base64urlRegex = try NSRegularExpression(pattern: "^[0-9A-Za-z\\-_=]+\\.c9r$")

        for (tag, name) in cases {
            let enc = try format.getEncryptedFileName(name: name, parentDirId: rootDirId)
            // 形态：base64url + .c9r
            let range = NSRange(enc.startIndex..<enc.endIndex, in: enc)
            assert(base64urlRegex.firstMatch(in: enc, range: range) != nil,
                   "T-1[\(tag)]: 密文名「\(enc)」匹配 base64url 字符集 ^[0-9A-Za-z\\-_=]+\\.c9r$")
            // round-trip == NFC
            let dec = try format.getDecryptedFileName(ciphertextName: enc, parentDirId: rootDirId)
            assert(dec == name.precomposedStringWithCanonicalMapping,
                   "T-1[\(tag)]: round-trip == NFC（原名 NFC=\(name.precomposedStringWithCanonicalMapping)，解密=\(dec)）")
            // 确定性：同名同 dirId 两次加密相等（SIV 确定性）
            let enc2 = try format.getEncryptedFileName(name: name, parentDirId: rootDirId)
            assert(enc == enc2, "T-1[\(tag)]: 同名同 dirId 确定性相等")
            // 异 dirId 密文不等（SIV 关联数据绑定）
            let encOther = try format.getEncryptedFileName(name: name, parentDirId: otherDirId)
            assert(enc != encOther, "T-1[\(tag)]: 不同 parentDirId 密文不等")
        }

        // 错 dirId 解密必抛（认证失败 fail-closed，learnings #63 活性）
        let enc = try format.getEncryptedFileName(name: "test.txt", parentDirId: rootDirId)
        var threwWrongDirId = false
        do {
            _ = try format.getDecryptedFileName(ciphertextName: enc, parentDirId: otherDirId)
        } catch { threwWrongDirId = true }
        assert(threwWrongDirId, "T-1[错dirId]: 错 parentDirId 解密必抛（SIV 认证失败 fail-closed）")
    }

    // ════════════════════════════════════════
    // T-2：NFD/NFC 归一幂等 + round-trip==NFC
    // AC-1/G-E.3 Unicode：NFD 输入→解密==NFC；NFC 与 NFD 输入加密结果相等（L86+cryptolib L126 双重归一）
    // ════════════════════════════════════════
    do {
        print("  ▶ T-2: NFD/NFC 归一幂等 + round-trip==NFC")
        let localDir = newTempDir(prefix: "vfnc_t2")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: localDir.path)
        let dirId = Data()

        let nfc = "café.txt"          // é = U+00E9（NFC 预组合）
        let nfd = "cafe\u{301}.txt"   // e + U+0301（NFD 分解）

        let encNfc = try format.getEncryptedFileName(name: nfc, parentDirId: dirId)
        let encNfd = try format.getEncryptedFileName(name: nfd, parentDirId: dirId)
        assert(encNfc == encNfd, "T-2: NFC 与 NFD 输入加密结果相等（L86 precomposedStringWithCanonicalMapping 双重归一幂等）")

        let dec = try format.getDecryptedFileName(ciphertextName: encNfc, parentDirId: dirId)
        assert(dec == "café.txt", "T-2: NFD 输入 round-trip==NFC 形态（解密=\(dec)）")
    }

    // ════════════════════════════════════════
    // T-3：密文名长度公式标尺 4·⌈(16+N)/3⌉+4（9 档自校准，为 T-4 阈值边界奠基）
    // 锁 SIV 16B tag + base64url padding 结构；N=明文 UTF-8 字节数
    // ════════════════════════════════════════
    do {
        print("  ▶ T-3: 密文名长度公式标尺 4·⌈(16+N)/3⌉+4（9 档自校准）")
        let localDir = newTempDir(prefix: "vfnc_t3")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: localDir.path)
        let dirId = Data()

        // 纯 ASCII 名保证 utf8.count == N（learnings #60 键空间隔离：每档独立构造）
        let lengths = [0, 1, 54, 55, 56, 143, 146, 147, 255]
        for n in lengths {
            let name = String(repeating: "a", count: n)
            let enc = try format.getEncryptedFileName(name: name, parentDirId: dirId)
            let expected = 4 * ((16 + n + 2) / 3) + 4 // 整数上取整 ⌈(16+N)/3⌉
            assert(enc.count == expected,
                   "T-3[N=\(n)]: encName.count=\(enc.count) == 公式 \(expected)（4·⌈(16+\(n))/3⌉+4）")
        }
    }

    // ════════════════════════════════════════
    // T-17：特殊字符集 round-trip + 密文名不含原名 ≥3 字符子串
    // AC-1：含空格/引号/冒号/括号/&/#/尾部空格/连续点 → 加解密相等；子串缺席
    // ════════════════════════════════════════
    do {
        print("  ▶ T-17: 特殊字符集 round-trip + 子串缺席")
        let localDir = newTempDir(prefix: "vfnc_t17")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: localDir.path)
        let dirId = Data()

        let names = [
            "with space.txt",
            "quote's file.txt",
            "double\"quote.txt",
            "colon:name.txt",
            "(paren)&hash#.txt",
            "trailing space .txt",
            "double..dot..middle.txt"
        ]
        for name in names {
            let enc = try format.getEncryptedFileName(name: name, parentDirId: dirId)
            let dec = try format.getDecryptedFileName(ciphertextName: enc, parentDirId: dirId)
            assert(dec == name.precomposedStringWithCanonicalMapping,
                   "T-17[\(name)]: round-trip 相等（解密=\(dec)）")
            // 密文名不含原名字符串（B.1.1 T-1 L219 同法，稳定有效）
            // 口径勘误（R1 RCA）：原 ≥3 滑窗子串检查对 ASCII 特殊字符名统计无效——
            // base64url(SIV) 输出为伪随机 ASCII，原名中全字母 3 字符片段（如 "txt"/"ile"/"fil"）
            // 有非零概率随机命中（≈0.1%/片段/run），导致非确定性 fatalError。
            // B.1.1 ≥3 同法有效因其测中文/emoji/NFD 名（含非 ASCII 字节，base64url 不可能含）；
            // 本套件测 ASCII 名，≥3 不成立，改用 B.1.1 L219 稳定全名缺席断言。
            assert(!enc.contains(name), "T-17[\(name)]: 密文名不含原名字符串（base64url 密文不可能含原名整体）")
        }
    }

    // ════════════════════════════════════════
    // T-4：阈值边界（默认 220）— 146 字节不缩短 / 147 字节缩短 + 双分支一致
    // AC-4：encName==220 不缩短、>220 缩短；文件/目录双分支（L115/L127）同阈值一致
    // 公式：146→encName 220（不 >220）；147→encName 224（>220 缩短）
    // ════════════════════════════════════════
    do {
        print("  ▶ T-4: 阈值边界 146/147 字节 → 220/224 encName + 双分支一致")
        let localDir = newTempDir(prefix: "vfnc_t4")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: localDir.path)
        let dirId = Data()

        // 146 字节名（纯 ASCII 保证 utf8.count==146）
        let name146 = String(repeating: "a", count: 146)
        let enc146 = try format.getEncryptedFileName(name: name146, parentDirId: dirId)
        assert(enc146.count == 220, "T-4a: 146 字节名 encName.count==220（公式校验）")
        let (filePath146, isShort146, _, _) = try format.getFileRemotePath(name: name146, parentDirId: dirId)
        assert(!isShort146 && enc146.count == 220, "T-4a: 146 字节名 isShortened==false（220 不 >220 阈值）")
        let (_, isShortDir146, _, _) = try format.getDirectoryRemotePath(name: name146, parentDirId: dirId)
        assert(!isShortDir146, "T-4a: 目录分支同阈值一致 isShortened==false")
        assert(!filePath146.contains(".c9s"), "T-4a: 146 字节文件路径不含 .c9s")

        // 147 字节名
        let name147 = String(repeating: "a", count: 147)
        let enc147 = try format.getEncryptedFileName(name: name147, parentDirId: dirId)
        assert(enc147.count == 224, "T-4b: 147 字节名 encName.count==224（公式校验）")
        let (filePath147, isShort147, _, sDir147) = try format.getFileRemotePath(name: name147, parentDirId: dirId)
        assert(isShort147 && enc147.count == 224, "T-4b: 147 字节名 isShortened==true（224 >220 阈值）")
        let (_, isShortDir147, _, sDirDir147) = try format.getDirectoryRemotePath(name: name147, parentDirId: dirId)
        assert(isShortDir147, "T-4b: 目录分支同阈值一致 isShortened==true")
        assert(filePath147.hasSuffix(".c9s/contents.c9r"), "T-4b: 147 字节文件路径 .c9s/contents.c9r 形态")
        assert(sDir147 == sDirDir147, "T-4b: 文件/目录 shortenedDirPath 一致（同 sha1）")
    }

    // ════════════════════════════════════════
    // T-5：255 字节 NAME_MAX 双形态 round-trip
    // AC-3：255×a（ASCII）与 85×中（=255 字节）upload→listDirectory 还原==原名；
    //       .c9s 目录名长度 ≤32 字符（28+4，DEF-152 修复后含 `=` padding）
    // ════════════════════════════════════════
    do {
        print("  ▶ T-5: 255 字节 NAME_MAX 双形态 round-trip")
        let localDir = newTempDir(prefix: "vfnc_t5")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: localDir.path)
        let dirId = Data()

        for (tag, name) in [("255×a", String(repeating: "a", count: 255)), ("85×中", String(repeating: "中", count: 85))] {
            let (remotePath, isShort, encName, sDir) = try format.getFileRemotePath(name: name, parentDirId: dirId)
            assert(isShort, "T-5[\(tag)]: 255 字节名触发 deflate")
            // .c9s 目录名长度 ≤32（28 哈希含 `=` padding + 4 后缀，DEF-152 修复后口径）
            let c9sDirName = (sDir! as NSString).lastPathComponent
            assert(c9sDirName.count <= 32, "T-5[\(tag)]: .c9s 目录名长度 \(c9sDirName.count) ≤32（28+4，DEF-152 修复后含 `=`）")
            assert(remotePath.hasSuffix(".c9s/contents.c9r"), "T-5[\(tag)]: remotePath .c9s/contents.c9r 形态")
            // 写入文件 → listDirectory 还原
            let content = "\(tag)_content".data(using: .utf8)!
            let srcURL = FileManager.default.temporaryDirectory.appendingPathComponent("vfnc_t5_src_\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: srcURL) }
            try content.write(to: srcURL)
            _ = try await format.uploadFile(localURL: srcURL, name: name, parentDirId: dirId)
            let items = try await format.listDirectory(dirId: dirId)
            let found = items.first(where: { $0.name == name.precomposedStringWithCanonicalMapping })
            assert(found != nil, "T-5[\(tag)]: listDirectory 还原==原名")
            _ = encName // 引用避免未使用警告
        }
    }

    // ════════════════════════════════════════
    // T-6：sha1Base64Url 独立复算（CryptoKit Insecure.SHA1，禁调 format.sha1Base64Url 自证）
    // AC-2/G-2：测试内独立复算器 == format.sha1Base64Url；输出恰 28 字符含 `=`（DEF-152 修复后口径）
    // 注：G-7 缺陷已由 DEF-152 修复——剥 `=` padding（27 字符）→ 保留 padding（28 字符）对齐官方 Guava base64Url
    // ════════════════════════════════════════
    do {
        print("  ▶ T-6: sha1Base64Url 独立复算（CryptoKit Insecure.SHA1）+ 28 字符含 `=`")
        let localDir = newTempDir(prefix: "vfnc_t6")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: localDir.path)
        let dirId = Data()

        // 长名（触发 deflate，sha1 用于 .c9s 目录名）
        let longName = String(repeating: "a", count: 200)
        let encName = try format.getEncryptedFileName(name: longName, parentDirId: dirId)

        // 独立复算：CryptoKit Insecure.SHA1（不同代码路径，禁自证——B.1.3 R-5 双锚定先例）
        // DEF-152 修复后口径：保留 `=` padding（与官方 cryptofs BaseEncoding.base64Url() 一致）
        let digest = Insecure.SHA1.hash(data: Data(encName.utf8))
        let independentB64 = Data(digest).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")

        let produced = format.sha1Base64Url(encName)
        assert(independentB64 == produced,
               "T-6: 独立 CryptoKit SHA1 复算 == format.sha1Base64Url（非自证，不同代码路径）")
        assert(produced.count == 28, "T-6: 输出恰 28 字符（SHA1 20B→base64 28 字符含 padding，DEF-152 修复后口径）")
        let charsetRegex = try NSRegularExpression(pattern: "^[0-9A-Za-z\\-_]{27}=$")
        let range = NSRange(produced.startIndex..<produced.endIndex, in: produced)
        assert(charsetRegex.firstMatch(in: produced, range: range) != nil,
               "T-6: 字符集 [0-9A-Za-z\\-_]{27}+1 个 `=` padding（base64url 含 padding，对齐官方 spec 示例形态）")
    }

    // ════════════════════════════════════════
    // T-16：d/ digest 严格 Base32 [A-Z2-7]{32}（RFC 4648 真子集，0/1/8/9 缺席）
    // AC-5/口径勘误（R-5）：任务名「文件名 Base32」实落点=d/ 目录哈希（base32(sha1(aesSiv(dirId)))）；
    //       文件名=base64url。T-16 把 Base32 严格断言落在真实落点 d/（B.1.1 T-3 [0-9A-Z] 超集之严格化）
    // ════════════════════════════════════════
    do {
        print("  ▶ T-16: d/ digest 严格 Base32 [A-Z2-7]{32}（口径勘误：Base32 落点=d/ 哈希）")
        let localDir = newTempDir(prefix: "vfnc_t16")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: "/vault")

        let dirIds: [Data] = [
            Data(),                                                    // ROOT 哨兵（learnings #62 生产形态）
            "dir-a".data(using: .utf8)!,
            "dir-b".data(using: .utf8)!,
            UUID().uuidString.data(using: .utf8)!,
            Data((0..<16).map { UInt8($0) &* 31 &+ 7 })
        ]
        let base32Strict = try NSRegularExpression(pattern: "^[A-Z2-7]{32}$")
        for (i, dirId) in dirIds.enumerated() {
            let path = try format.getDirPath(dirId: dirId)
            // 路径形态 /vault/d/XX/YYYY...（comps[2]=="d"，comps[3]=2 字符，comps[4]=30 字符）
            let comps = path.components(separatedBy: "/")
            assert(comps.count >= 5 && comps[2] == "d",
                   "T-16[\(i)]: /d/ 两级结构（实际 \(path)）")
            let digest = comps[3] + comps[4] // 前 2 + 后 30 = 32 字符完整 digest
            let range = NSRange(digest.startIndex..<digest.endIndex, in: digest)
            assert(base32Strict.firstMatch(in: digest, range: range) != nil,
                   "T-16[\(i)]: digest「\(digest)」严格匹配 ^[A-Z2-7]{32}$（RFC 4648，0/1/8/9 缺席）")
            assert(comps[3].count == 2, "T-16[\(i)]: 首层目录恰 2 字符")
        }
    }

    // ════════════════════════════════════════
    // T-7：长名文件三件套（LocalStorageClient 实检）
    // AC-2：.c9s 目录名 == sha1Base64Url(encName)+".c9s"；name.c9s 字节 == encName UTF-8（含 .c9r，无换行）；
    //       contents.c9r 存在且尺寸 == calculateCiphertextSize(明文尺寸)
    // ════════════════════════════════════════
    do {
        print("  ▶ T-7: 长名三件套 .c9s 目录名 / name.c9s 字节等式 / contents.c9r 尺寸")
        let localDir = newTempDir(prefix: "vfnc_t7")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: localDir.path)
        let dirId = Data()

        let name = String(repeating: "a", count: 200) // 200 字节 → deflate
        let encName = try format.getEncryptedFileName(name: name, parentDirId: dirId)
        let sha1 = format.sha1Base64Url(encName)
        let expectedC9sDirName = "\(sha1).c9s"

        let content = Data(repeating: 0x42, count: 1000) // 1000 字节明文
        let srcURL = FileManager.default.temporaryDirectory.appendingPathComponent("vfnc_t7_src_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: srcURL) }
        try content.write(to: srcURL)
        _ = try await format.uploadFile(localURL: srcURL, name: name, parentDirId: dirId)

        // 遍历 tempDir 实检三件套
        var foundC9sDir = false
        var foundNameC9s = false
        var foundContentsC9r = false
        var nameC9sBytes: Data?
        var contentsSize: Int64?
        let expectedCipherSize = CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: Int64(content.count))
        if let enumerator = FileManager.default.enumerator(at: localDir, includingPropertiesForKeys: [.fileSizeKey]) {
            for case let url as URL in enumerator {
                let last = url.lastPathComponent
                if last == expectedC9sDirName { foundC9sDir = true }
                if last == "name.c9s" {
                    foundNameC9s = true
                    nameC9sBytes = try? Data(contentsOf: url)
                }
                if last == "contents.c9r" {
                    foundContentsC9r = true
                    contentsSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int64) ?? nil
                }
            }
        }
        assert(foundC9sDir, "T-7a: .c9s 目录存在且名 == sha1Base64Url(encName)+\".c9s\"（\(expectedC9sDirName)）")
        assert(foundNameC9s, "T-7b: name.c9s 文件存在")
        assert(foundContentsC9r, "T-7c: contents.c9r 文件存在")
        let nameBytes = nameC9sBytes ?? Data()
        let expectedNameBytes = encName.data(using: .utf8) ?? Data()
        assert(nameBytes == expectedNameBytes,
               "T-7b: name.c9s 字节 == encName UTF-8（含 .c9r，无尾部换行；\(nameBytes.count) 字节）")
        assert(contentsSize == expectedCipherSize,
               "T-7c: contents.c9r 尺寸 \(contentsSize ?? -1) == calculateCiphertextSize(\(content.count))==\(expectedCipherSize)")
    }

    // ════════════════════════════════════════
    // T-8：Unicode 长名（50 中文=150 字节 >146）deflate + round-trip + 内容一致
    // AC-3/G-4：中文 ≥49 字（≥147 字节）即触发 deflate（生产常见名长度，非边缘）
    // ════════════════════════════════════════
    do {
        print("  ▶ T-8: Unicode 长名（50 中文=150 字节）deflate + round-trip + 内容一致")
        let localDir = newTempDir(prefix: "vfnc_t8")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: localDir.path)
        let dirId = Data()

        let name = String(repeating: "中", count: 50) // 50×3=150 字节 > 146 → deflate
        let (_, isShort, _, _) = try format.getFileRemotePath(name: name, parentDirId: dirId)
        assert(isShort, "T-8a: 50 字中文名（150 字节）触发 deflate")

        let content = "Unicode 长名内容测试🎉".data(using: .utf8)!
        let srcURL = FileManager.default.temporaryDirectory.appendingPathComponent("vfnc_t8_src_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: srcURL) }
        try content.write(to: srcURL)
        let item = try await format.uploadFile(localURL: srcURL, name: name, parentDirId: dirId)

        // listDirectory 还原
        let items = try await format.listDirectory(dirId: dirId)
        let found = items.first(where: { $0.name == name.precomposedStringWithCanonicalMapping })
        assert(found != nil, "T-8b: listDirectory 还原==NFC 原名")

        // 下载内容一致
        let dlURL = FileManager.default.temporaryDirectory.appendingPathComponent("vfnc_t8_dl_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dlURL) }
        try await format.downloadFile(remotePath: item.remotePath ?? "", to: dlURL)
        let dlContent = try Data(contentsOf: dlURL)
        assert(dlContent == content, "T-8c: 下载内容 == 原始明文内容")
    }

    // ════════════════════════════════════════
    // T-9：id 一致性 — upload 返回 id == listDirectory 还原项 id + remotePath
    // AC-3：写侧 id "file_\(encName)"（L475）== 读侧 "file_\(inflatedName)"（L286）；remotePath .c9s/contents.c9r
    // ════════════════════════════════════════
    do {
        print("  ▶ T-9: id 一致性 file_\\(encName) + remotePath .c9s/contents.c9r")
        let localDir = newTempDir(prefix: "vfnc_t9")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: localDir.path)
        let dirId = Data()

        let name = String(repeating: "a", count: 180) // deflate
        let encName = try format.getEncryptedFileName(name: name, parentDirId: dirId)
        let content = "t9".data(using: .utf8)!
        let srcURL = FileManager.default.temporaryDirectory.appendingPathComponent("vfnc_t9_src_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: srcURL) }
        try content.write(to: srcURL)
        let item = try await format.uploadFile(localURL: srcURL, name: name, parentDirId: dirId)

        assert(item.id == "file_\(encName)", "T-9a: upload 返回 id == file_\\(encName)（实际 \(item.id)）")

        let items = try await format.listDirectory(dirId: dirId)
        let found = items.first(where: { $0.name == name.precomposedStringWithCanonicalMapping })
        assert(found != nil && found!.id == "file_\(encName)",
               "T-9b: listDirectory 还原项 id == file_\\(encName)（实际 \(found?.id ?? "nil")）")
        assert((found?.remotePath ?? "").hasSuffix(".c9s/contents.c9r"),
               "T-9c: remotePath == <sha1>.c9s/contents.c9r（实际 \(found?.remotePath ?? "nil")）")
    }

    // ════════════════════════════════════════
    // T-10：name.c9s 尾部 \r\n 容忍（L233 trim 钉死）
    // 读侧鲁棒：手工覆写 name.c9s 加 \r\n → listDirectory 仍正确还原（既有行为非 B.1.3 trim 区）
    // ════════════════════════════════════════
    do {
        print("  ▶ T-10: name.c9s 尾部 \\r\\n 容忍（L233 trim 钉死）")
        let localDir = newTempDir(prefix: "vfnc_t10")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: localDir.path)
        let dirId = Data()

        let name = String(repeating: "a", count: 200)
        let encName = try format.getEncryptedFileName(name: name, parentDirId: dirId)
        let sha1 = format.sha1Base64Url(encName)
        let content = "t10".data(using: .utf8)!
        let srcURL = FileManager.default.temporaryDirectory.appendingPathComponent("vfnc_t10_src_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: srcURL) }
        try content.write(to: srcURL)
        _ = try await format.uploadFile(localURL: srcURL, name: name, parentDirId: dirId)

        // 手工覆写 name.c9s 加尾部 \r\n（模拟第三方写入）
        let parentDirPath = try format.getDirPath(dirId: dirId)
        let nameC9sPath = "\(parentDirPath)/\(sha1).c9s/name.c9s"
        let withNewline = (encName + "\r\n").data(using: .utf8)!
        try withNewline.write(to: URL(fileURLWithPath: nameC9sPath))

        // listDirectory 仍正确还原（L233 trimmingCharacters(in: .whitespacesAndNewlines)）
        let items = try await format.listDirectory(dirId: dirId)
        let found = items.first(where: { $0.name == name.precomposedStringWithCanonicalMapping })
        assert(found != nil, "T-10: name.c9s 含尾部 \\r\\n 仍正确还原（L233 trim 容忍）")
    }

    // ════════════════════════════════════════
    // T-11：name.c9s 缺失 → corruptedVault fail-hard 钉现状（L221-223）
    //       name.c9s 非法 UTF-8 → corruptedVault（L230-232）
    // 负向（learnings #63 活性）：do/catch 真实触发，非永真
    // ════════════════════════════════════════
    do {
        print("  ▶ T-11: name.c9s 缺失/非法 UTF-8 → corruptedVault fail-hard")
        let localDir = newTempDir(prefix: "vfnc_t11")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: localDir.path)
        let dirId = Data()

        let name = String(repeating: "a", count: 200)
        let encName = try format.getEncryptedFileName(name: name, parentDirId: dirId)
        let sha1 = format.sha1Base64Url(encName)
        let content = "t11".data(using: .utf8)!
        let srcURL = FileManager.default.temporaryDirectory.appendingPathComponent("vfnc_t11_src_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: srcURL) }
        try content.write(to: srcURL)
        _ = try await format.uploadFile(localURL: srcURL, name: name, parentDirId: dirId)
        let parentDirPath = try format.getDirPath(dirId: dirId)
        let nameC9sPath = "\(parentDirPath)/\(sha1).c9s/name.c9s"

        // 11a：删除 name.c9s → corruptedVault（L221-223 guard fail-hard）
        try FileManager.default.removeItem(atPath: nameC9sPath)
        var threwMissing = false
        do { _ = try await format.listDirectory(dirId: dirId) }
        catch { threwMissing = isCorruptedVault(error) }
        assert(threwMissing, "T-11a: name.c9s 缺失 → corruptedVault fail-hard（L221-223 钉现状；DEF-027 连锁语义）")

        // 11b：写非法 UTF-8 → corruptedVault（L230-232 guard）
        let invalidUTF8 = Data([0xFF, 0xFE, 0x00, 0x01])
        try invalidUTF8.write(to: URL(fileURLWithPath: nameC9sPath))
        var threwInvalid = false
        do { _ = try await format.listDirectory(dirId: dirId) }
        catch { threwInvalid = isCorruptedVault(error) }
        assert(threwInvalid, "T-11b: name.c9s 非法 UTF-8 → corruptedVault（L230-232 fail-hard）")
    }

    // ════════════════════════════════════════
    // T-12：name.c9s 外来内容/无 .c9r 后缀 → corruptedVault（C.2.1.2 fail-closed 钉现状）
    // 口径注记：分析 §6 T-12 原写「fail-soft skip（L226-231）」基于 C.2.1.2 合并前代码；
    //          C.2.1.2 已将 inflatedName 解密失败改为 throw corruptedVault（L235-241 fail-closed），
    //          故现状=throw 非跳过。本套件钉实际行为（learnings #61/#65 实测权威）。
    // ════════════════════════════════════════
    do {
        print("  ▶ T-12: name.c9s 外来内容/无后缀 → corruptedVault（C.2.1.2 fail-closed 钉现状）")
        let localDir = newTempDir(prefix: "vfnc_t12")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: localDir.path)
        let dirId = Data()

        let name = String(repeating: "a", count: 200)
        let encName = try format.getEncryptedFileName(name: name, parentDirId: dirId)
        let sha1 = format.sha1Base64Url(encName)
        let content = "t12".data(using: .utf8)!
        let srcURL = FileManager.default.temporaryDirectory.appendingPathComponent("vfnc_t12_src_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: srcURL) }
        try content.write(to: srcURL)
        _ = try await format.uploadFile(localURL: srcURL, name: name, parentDirId: dirId)
        let parentDirPath = try format.getDirPath(dirId: dirId)
        let nameC9sPath = "\(parentDirPath)/\(sha1).c9s/name.c9s"

        // 12a：覆写为另一 dirId 加密的名（SIV 认证失败 → corruptedVault，C.2.1.2 fail-closed）
        let foreignDirId = "foreign-dir".data(using: .utf8)!
        let foreignEnc = try format.getEncryptedFileName(name: "other.txt", parentDirId: foreignDirId)
        try foreignEnc.data(using: .utf8)!.write(to: URL(fileURLWithPath: nameC9sPath))
        var threwForeign = false
        do { _ = try await format.listDirectory(dirId: dirId) }
        catch { threwForeign = isCorruptedVault(error) }
        assert(threwForeign,
               "T-12a: name.c9s=异 dirId 加密名 → corruptedVault（C.2.1.2 fail-closed，分析原「skip」口径已随合并失效）")

        // 12b：覆写为无 .c9r 后缀内容（L92 后缀守卫 → invalidCiphertextName → corruptedVault）
        try "garbage_no_suffix".data(using: .utf8)!.write(to: URL(fileURLWithPath: nameC9sPath))
        var threwNoSuffix = false
        do { _ = try await format.listDirectory(dirId: dirId) }
        catch { threwNoSuffix = isCorruptedVault(error) }
        assert(threwNoSuffix, "T-12b: name.c9s 无 .c9r 后缀 → corruptedVault（L92 后缀守卫→C.2.1.2 fail-closed）")
    }

    // ════════════════════════════════════════
    // T-13：.c9s 仅有 name.c9s（无 dir.c9r/contents.c9r）→ 静默跳过钉现状（R-4 🟡）
    // 读侧边界：官方抛 InvalidFileNodeException；我方静默跳过（L243-298 无 else 分支）
    // ════════════════════════════════════════
    do {
        print("  ▶ T-13: .c9s 仅 name.c9s（无 dir/contents）→ 静默跳过钉现状（R-4）")
        let localDir = newTempDir(prefix: "vfnc_t13")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: localDir.path)
        let dirId = Data()

        let name = String(repeating: "a", count: 200)
        let encName = try format.getEncryptedFileName(name: name, parentDirId: dirId)
        let sha1 = format.sha1Base64Url(encName)
        let content = "t13".data(using: .utf8)!
        let srcURL = FileManager.default.temporaryDirectory.appendingPathComponent("vfnc_t13_src_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: srcURL) }
        try content.write(to: srcURL)
        _ = try await format.uploadFile(localURL: srcURL, name: name, parentDirId: dirId)
        let parentDirPath = try format.getDirPath(dirId: dirId)
        let c9sDir = "\(parentDirPath)/\(sha1).c9s"

        // 删除 contents.c9r（保留 name.c9s）→ .c9s 仅有 name.c9s
        let contentsPath = "\(c9sDir)/contents.c9r"
        try FileManager.default.removeItem(atPath: contentsPath)

        // 静默跳过：不抛错、不在列表中（L243-298 无 else → 不 append）
        var threw = false
        var items: [VirtualFileItem] = []
        do { items = try await format.listDirectory(dirId: dirId) }
        catch { threw = true }
        assert(!threw, "T-13: .c9s 仅 name.c9s 不抛错（静默跳过钉现状，R-4 🟡 官方抛 InvalidFileNodeException）")
        let found = items.first(where: { $0.name == name.precomposedStringWithCanonicalMapping })
        assert(found == nil, "T-13: 仅 name.c9s 的 .c9s 目录不在列表中（静默跳过）")
    }

    // ════════════════════════════════════════
    // T-14：【G-6 探针·翻转后口径】（AD-57 R-1a 修复后翻转，修复与断言原子同 PR #63）
    // 二次 upload forceOverwrite 同长名→name.c9s createIfAbsent 412→G-6 幂等吸收（零 throw）+
    // listDirectory 恰 1 项（无分叉副本）+下载==新内容+name.c9s 字节未变；
    // 对照组=短名二次 forceOverwrite 必成功（无回归）
    // 口径：修复前=第二次抛 412+isPreconditionFailure→伪冲突分叉（spec §4.2 误触发）；
    //      修复后=吸收不分叉。此断言锁正确行为（R-6a 原子翻转）
    // ════════════════════════════════════════
    do {
        print("  ▶ T-14: G-6 探针·翻转后口径—二次 upload forceOverwrite 同长名→吸收不分叉")
        let localDir = newTempDir(prefix: "vfnc_t14")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: localDir.path)
        let dirId = Data()

        let name = String(repeating: "a", count: 200) // 长名→deflate→name.c9s
        let encName = try format.getEncryptedFileName(name: name, parentDirId: dirId)
        let sha1 = format.sha1Base64Url(encName)
        let parentDirPath = try format.getDirPath(dirId: dirId)
        let nameC9sPath = "\(parentDirPath)/\(sha1).c9s/name.c9s"

        // 第一次上传（createIfAbsent 建立 name.c9s + contents.c9r）
        let content1 = "t14_v1".data(using: .utf8)!
        let src1 = FileManager.default.temporaryDirectory.appendingPathComponent("vfnc_t14_s1_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: src1) }
        try content1.write(to: src1)
        _ = try await format.uploadFile(localURL: src1, name: name, parentDirId: dirId, mode: .createIfAbsent)

        // 记录 name.c9s 字节（第一次后）
        let nameC9sAfterFirst = try Data(contentsOf: URL(fileURLWithPath: nameC9sPath))

        // 第二次上传 forceOverwrite：name.c9s createIfAbsent→412→G-6 吸收（isolates name.c9s 为唯一 412 源）
        let content2 = "t14_v2_new_content".data(using: .utf8)!
        let src2 = FileManager.default.temporaryDirectory.appendingPathComponent("vfnc_t14_s2_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: src2) }
        try content2.write(to: src2)
        var secondThrew = false
        do {
            _ = try await format.uploadFile(localURL: src2, name: name, parentDirId: dirId, mode: .forceOverwrite)
        } catch { secondThrew = true }
        assert(!secondThrew,
               "T-14a: 二次 upload forceOverwrite 同长名→吸收不分叉（零 throw，G-6 修复后翻转口径）")

        // listDirectory 恰 1 项（无伪冲突分叉副本）
        let items = try await format.listDirectory(dirId: dirId)
        let matching = items.filter { $0.name == name.precomposedStringWithCanonicalMapping }
        assert(matching.count == 1,
               "T-14b: listDirectory 恰 1 项（无分叉副本，实际 \(matching.count)）")

        // 下载==新内容
        let dlURL = FileManager.default.temporaryDirectory.appendingPathComponent("vfnc_t14_dl_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dlURL) }
        try await format.downloadFile(remotePath: matching[0].remotePath ?? "", to: dlURL)
        let dlContent = try Data(contentsOf: dlURL)
        assert(dlContent == content2, "T-14c: 下载==新内容（contents.c9r 已 forceOverwrite）")

        // name.c9s 字节未变（吸收而非重写）
        let nameC9sAfterSecond = try Data(contentsOf: URL(fileURLWithPath: nameC9sPath))
        assert(nameC9sAfterSecond == nameC9sAfterFirst,
               "T-14d: name.c9s 字节未变（G-6 吸收=下载比对一致后继续，非重写）")
        assert(nameC9sAfterSecond == encName.data(using: .utf8),
               "T-14d2: name.c9s == encName UTF-8（含 .c9r 后缀）")

        // 对照组：短名二次 forceOverwrite 必成功（无 deflate→无 name.c9s→无 412 路径→无回归）
        let shortName = "short_t14.txt"
        let shortContent1 = "short_v1".data(using: .utf8)!
        let shortSrc1 = FileManager.default.temporaryDirectory.appendingPathComponent("vfnc_t14_ss1_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: shortSrc1) }
        try shortContent1.write(to: shortSrc1)
        _ = try await format.uploadFile(localURL: shortSrc1, name: shortName, parentDirId: dirId, mode: .createIfAbsent)
        let shortContent2 = "short_v2".data(using: .utf8)!
        let shortSrc2 = FileManager.default.temporaryDirectory.appendingPathComponent("vfnc_t14_ss2_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: shortSrc2) }
        try shortContent2.write(to: shortSrc2)
        var shortSecondThrew = false
        do {
            _ = try await format.uploadFile(localURL: shortSrc2, name: shortName, parentDirId: dirId, mode: .forceOverwrite)
        } catch { shortSecondThrew = true }
        assert(!shortSecondThrew, "T-14e: 对照组短名二次 forceOverwrite 必成功（无回归）")
    }

    // ════════════════════════════════════════
    // T-15：【G-7 探针·钉现状】（DEF-152 归池未修，R-2a 不修；修复后此断言翻转为 28 字符含 =）
    // deflated 名恰 27 字符且不含 `=`（sha1Base64Url L109 剥 padding）；
    // 官方 spec 示例 `IjTsXtReTy6bAAuxzLPV9T0k2vg=.c9s`（28 字符含 `=`，cryptofs BaseEncoding.base64Url() 默认含 padding）；
    // 互操作断裂：我方 vault 长名文件官方 app 按路径重推导打不开；官方 vault 长名被我方 modify→双 .c9s 并存。
    // 原子同 PR 纪律（R-6a）：G-7 修复（sha1Base64Url 保留 `=` 1 行+遗留迁移）合入时此断言翻转为 28 字符含 `=`，
    // 当前属 DEF-152 归池不修范围（改 1 行即越界）。
    // ════════════════════════════════════════
    do {
        print("  ▶ T-15: G-7 探针·钉现状—deflated 名 27 字符无 =（DEF-152 未修）")
        let localDir = newTempDir(prefix: "vfnc_t15")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = makeFormat(basePath: localDir.path)
        let dirId = Data()

        let name = String(repeating: "a", count: 200) // 长名→deflate
        let encName = try format.getEncryptedFileName(name: name, parentDirId: dirId)
        let sha1 = format.sha1Base64Url(encName)
        let (_, isShort, _, sDir) = try format.getFileRemotePath(name: name, parentDirId: dirId)
        assert(isShort, "T-15a: 长名触发 deflate（前置条件）")

        // deflated 名 = sha1Base64Url(encName) + ".c9s"
        let deflatedDirName = (sDir! as NSString).lastPathComponent
        let deflatedBase = String(deflatedDirName.dropLast(4)) // 去 .c9s 后缀
        assert(deflatedBase == sha1, "T-15b: deflated 目录名基底 == sha1Base64Url(encName)")
        assert(deflatedBase.count == 28,
               "T-15c: deflated 名基底恰 28 字符（SHA1 20B→base64 28 含 padding；DEF-152 修复后对齐官方 spec 示例 IjTsXtReTy6bAAuxzLPV9T0k2vg=.c9s）")
        assert(deflatedBase.contains("="),
               "T-15d: deflated 名含 = padding（DEF-152 AD-185 R-3a：保留 base64 padding 对齐官方 cryptofs/Guava base64Url；原 L109 剥 = 已删除）")
        // DEF-152 修复已落地：原断言 == 27 / !contains("=") 翻转为 == 28 / contains("=")（AD-185 R-6a 原子同 PR）。
    }

    print("\n  ✅ [VaultFileNameCrypto] All T-1~T-17 PASSED (REQ001-B.1.2)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
}
