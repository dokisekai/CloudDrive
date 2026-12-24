//
//  EncryptedNameMappingRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-C.2.1.2「加密文件名解密映射到逻辑节点」回归测试套件
//
//  断言（T-1~T-12）：
//  - T-1/T-2 双 scheme（sivCtrMac / sivGcm）名映射正确性：合法加密名 .c9r → listDirectory
//    返回 item.name == 原明文名（含中文「报告.txt」）。R-1A：Format 8/9 同代码路径=sivGcm 一例覆盖。
//  - T-3/T-4 长名 .c9s 文件/目录还原：>220 字符名 → 远端 <sha1>.c9s 目录 → 枚举还原原长明文名。
//  - T-5 文件名集合等式（FR-4）：N=5 合法条目（含 1 目录 1 .c9s）→ 名称集合无遗漏/多余/重复。
//  - T-6 size 一致（FR-4）：contents 密文尺寸 = calculateCiphertextSize(N) → item.size == N。
//  - T-7/T-8 解密失败 fail-closed（方案 A 核心）：AEAD 篡改密文 / 非 base64 密文 → throw corruptedVault，无部分返回。
//  - T-9 Unicode 归一化：NFD 输入 → NFC 输出；emoji 名往返一致。
//  - T-10 mtime：mock lastModified → item.modifiedAt 等式（离线精确）。
//  - T-11 双 dirId 形态（教训 #62 生产参数形态）：ROOT（Data(empty)）+ 子目录（UUID 字节）各枚举一次。
//  - T-12 既有套件零回归：由 ./scripts/test.sh 全量验证（VaultIgnoreGate/BaiduVaultFormatRW 等）。
//  - T-13 .c9s 分支 fail-closed H2 负向覆盖（DEF-155）：篡改 name.c9s 内容（翻 1 base64url 字符）→
//    throw corruptedVault。T-7/T-8 仅覆盖 .c9r 分支（H1）；本用例补 .c9s 分支（H2）零运行期负向缺口。
//
//  夹具（教训 #62）：真实 Masterkey + CryptomatorFormat（真实 AES-SIV 加解密）+ 内存 StorageClient mock。
//  合法密文一律经 format.getEncryptedFileName 计算后植入 mock（禁手编假密文串）。
//  方案 A vs 官方「跳过坏条目」展示集合分叉（R-2A）：本套件 T-7/T-8 断言 throw 而非跳过，
//  分叉说明写入 impl-notes 供 B.3.1 互操作对照。
//

import Foundation
import CloudDriveContracts
import CloudDriveCrypto
import CloudDriveVaultFormat
import CryptomatorCryptoLib

private struct NameMappingFailure: Error, CustomStringConvertible {
    let description: String
    init(_ m: String) { self.description = m }
}

/// 内存型 StorageClient：按密文路径返回植入的 StorageResource，按路径回放 dir.c9r / name.c9s 字节。
/// 仅实现 base 方法；其余走 StorageClient+Defaults 协议扩展默认实现（先例：VaultIgnoreGateRegression IgnoreGateStorage）。
private final class NameMappingStorage: StorageClient, @unchecked Sendable {
    var resourcesByPath: [String: [StorageResource]] = [:]
    var fileData: [String: Data] = [:]

    func listDirectory(path: String) async throws -> [StorageResource] {
        return resourcesByPath[path] ?? []
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        guard let data = fileData[path] else { throw StorageError.notFound }
        try data.write(to: destinationURL)
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        fileData[remotePath] = (try? Data(contentsOf: localURL)) ?? Data()
    }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func exists(path: String) async throws -> Bool { fileData[path] != nil || resourcesByPath[path] != nil }
}

/// 夹具：真实 CryptomatorFormat（可配 scheme）+ 内存 mock。每用例独立实例（DEF-019 夹具铁律②键空间隔离）。
private final class NameMappingFixture {
    let format: CryptomatorFormat
    let storage: NameMappingStorage
    let rootDirIdData: Data
    let rootDirPath: String
    let cryptor: Cryptor

    init(scheme: CryptorScheme = .sivGcm) throws {
        let key = try VFSEncryption().generateMasterKey().0
        let storage = NameMappingStorage()
        let format = CryptomatorFormat(masterkey: key, storageClient: storage, basePath: "/vault", scheme: scheme)
        self.format = format
        self.storage = storage
        self.cryptor = Cryptor(masterkey: key, scheme: scheme)
        let rootDirIdData = format.dirIdData(from: "ROOT")
        self.rootDirIdData = rootDirIdData
        self.rootDirPath = try format.getDirPath(dirId: rootDirIdData)
    }

    /// 植入普通短名 .c9r 文件到根目录，返回期望 VFS id（"file_<encName>"）。
    @discardableResult
    func plantFile(name: String, contentLength: Int64 = 0, lastModified: Date = Date()) -> String {
        let encName = try! format.getEncryptedFileName(name: name, parentDirId: rootDirIdData)
        let itemPath = "\(rootDirPath)/\(encName)"
        var res = storage.resourcesByPath[rootDirPath] ?? []
        res.append(StorageResource(
            path: itemPath, displayName: encName, isDirectory: false,
            contentLength: contentLength, lastModified: lastModified, etag: "\"\(encName)\""))
        storage.resourcesByPath[rootDirPath] = res
        return "file_\(encName)"
    }

    /// 植入普通短名 .c9r 目录到根目录，返回期望 VFS id（= dirId）。
    @discardableResult
    func plantDirectory(name: String, dirId: String) -> String {
        let encName = try! format.getEncryptedFileName(name: name, parentDirId: rootDirIdData)
        let itemPath = "\(rootDirPath)/\(encName)"
        var res = storage.resourcesByPath[rootDirPath] ?? []
        res.append(StorageResource(
            path: itemPath, displayName: encName, isDirectory: true,
            contentLength: 0, lastModified: Date()))
        storage.resourcesByPath[rootDirPath] = res
        storage.fileData["\(itemPath)/dir.c9r"] = dirId.data(using: .utf8)!
        return dirId
    }

    /// 植入长名 .c9s 文件（>threshold）到根目录：root 下 <sha1>.c9s 目录条目 + 子 contents.c9r + name.c9s。
    @discardableResult
    func plantShortenedFile(name: String, contentLength: Int64 = 0) -> String {
        let (_, _, encName, shortenedDirPath) = try! format.getFileRemotePath(name: name, parentDirId: rootDirIdData)
        let dirPath = shortenedDirPath!
        let deflatedBase = format.sha1Base64Url(encName)
        let dirDisplayName = "\(deflatedBase).c9s"
        var rootRes = storage.resourcesByPath[rootDirPath] ?? []
        rootRes.append(StorageResource(
            path: dirPath, displayName: dirDisplayName, isDirectory: true,
            contentLength: 0, lastModified: Date()))
        storage.resourcesByPath[rootDirPath] = rootRes
        storage.resourcesByPath[dirPath] = [
            StorageResource(path: "\(dirPath)/contents.c9r", displayName: "contents.c9r",
                            isDirectory: false, contentLength: contentLength, lastModified: Date()),
            StorageResource(path: "\(dirPath)/name.c9s", displayName: "name.c9s",
                            isDirectory: false, contentLength: Int64(encName.count), lastModified: Date())
        ]
        storage.fileData["\(dirPath)/name.c9s"] = encName.data(using: .utf8)!
        return "file_\(encName)"
    }

    /// 植入长名 .c9s 目录（>threshold）：root 下 <sha1>.c9s 目录条目 + 子 dir.c9r + name.c9s。
    @discardableResult
    func plantShortenedDirectory(name: String, dirId: String) -> String {
        let (_, _, encName, shortenedDirPath) = try! format.getDirectoryRemotePath(name: name, parentDirId: rootDirIdData)
        let dirPath = shortenedDirPath!
        let deflatedBase = format.sha1Base64Url(encName)
        let dirDisplayName = "\(deflatedBase).c9s"
        var rootRes = storage.resourcesByPath[rootDirPath] ?? []
        rootRes.append(StorageResource(
            path: dirPath, displayName: dirDisplayName, isDirectory: true,
            contentLength: 0, lastModified: Date()))
        storage.resourcesByPath[rootDirPath] = rootRes
        storage.resourcesByPath[dirPath] = [
            StorageResource(path: "\(dirPath)/dir.c9r", displayName: "dir.c9r",
                            isDirectory: false, contentLength: 0, lastModified: Date()),
            StorageResource(path: "\(dirPath)/name.c9s", displayName: "name.c9s",
                            isDirectory: false, contentLength: Int64(encName.count), lastModified: Date())
        ]
        storage.fileData["\(dirPath)/name.c9s"] = encName.data(using: .utf8)!
        storage.fileData["\(dirPath)/dir.c9r"] = dirId.data(using: .utf8)!
        return dirId
    }

    /// 植入任意密文名（T-7/T-8 负向用例）：displayName 由调用方提供（可能被篡改/非法）。
    func plantRawCiphertextFile(displayName: String, contentLength: Int64 = 0) {
        let itemPath = "\(rootDirPath)/\(displayName)"
        var res = storage.resourcesByPath[rootDirPath] ?? []
        res.append(StorageResource(
            path: itemPath, displayName: displayName, isDirectory: false,
            contentLength: contentLength, lastModified: Date()))
        storage.resourcesByPath[rootDirPath] = res
    }
}

// MARK: - REQ001-C.2.1.2 Encrypted Name Mapping Regression Suite

public func runEncryptedNameMappingRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running Encrypted Name Mapping Regressions (REQ001-C.2.1.2 / FR-4)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func require(_ condition: Bool, _ name: String) throws {
        if condition {
            print("  ✅ [NameMap] PASSED: \(name)")
        } else {
            print("  ❌ [NameMap] FAILED: \(name)")
            throw NameMappingFailure("Regression failed: \(name)")
        }
    }

    // ── T-1 Format 7 代表（scheme=.sivCtrMac）：合法加密名 .c9r → item.name == 原明文名（含中文） ──
    do {
        let fix = try NameMappingFixture(scheme: .sivCtrMac)
        _ = fix.plantFile(name: "报告.txt")
        _ = fix.plantFile(name: "readme.md")
        let items = try await fix.format.listDirectory(dirId: fix.rootDirIdData)
        let names = Set(items.map { $0.name })
        try require(names == ["报告.txt", "readme.md"], "T-1 sivCtrMac 名映射：中文+ascii 明文还原正确")
    }

    // ── T-2 Format 8/9 代表（scheme=.sivGcm）：同 T-1 断言（R-1A：8/9 同代码路径一例覆盖） ──
    do {
        let fix = try NameMappingFixture(scheme: .sivGcm)
        _ = fix.plantFile(name: "报告.txt")
        _ = fix.plantFile(name: "data.bin")
        let items = try await fix.format.listDirectory(dirId: fix.rootDirIdData)
        let names = Set(items.map { $0.name })
        try require(names == ["报告.txt", "data.bin"], "T-2 sivGcm 名映射：中文+ascii 明文还原正确（Format 8/9 同路径）")
    }

    // ── T-3 长名哈希目录（文件）：>220 字符名 → .c9s/contents.c9r → 枚举还原原长明文名 ──
    do {
        let fix = try NameMappingFixture()
        let longName = String(repeating: "longname_segment_", count: 15) + ".txt" // >220 字符
        try require(longName.count > 220, "T-3 前置：长名 > threshold(220)")
        _ = fix.plantShortenedFile(name: longName)
        let items = try await fix.format.listDirectory(dirId: fix.rootDirIdData)
        try require(items.count == 1, "T-3 长名 .c9s 文件枚举返回 1 条")
        try require(items[0].name == longName, "T-3 长名 .c9s 文件还原原长明文名")
        try require((items[0].remotePath ?? "").hasSuffix("/contents.c9r"), "T-3 remotePath 尾 = contents.c9r")
        try require(!items[0].isDirectory, "T-3 长名 .c9s 判定为文件（非目录）")
    }

    // ── T-4 长名哈希目录（目录）：缩短目录含 dir.c9r 指针 → item.isDirectory+id+name 正确 ──
    do {
        let fix = try NameMappingFixture()
        let longDirName = String(repeating: "verylongdirname_", count: 15) // >220 字符
        try require(longDirName.count > 220, "T-4 前置：长目录名 > threshold(220)")
        let childDirId = UUID().uuidString
        _ = fix.plantShortenedDirectory(name: longDirName, dirId: childDirId)
        let items = try await fix.format.listDirectory(dirId: fix.rootDirIdData)
        try require(items.count == 1, "T-4 长名 .c9s 目录枚举返回 1 条")
        try require(items[0].name == longDirName, "T-4 长名 .c9s 目录还原原长明文名")
        try require(items[0].isDirectory, "T-4 长名 .c9s 判定为目录")
        try require(items[0].id == childDirId, "T-4 dir.c9r 指针字节 → item.id == dirId 字符串")
    }

    // ── T-5 文件名集合等式（FR-4）：N=5 合法条目（含 1 目录 1 .c9s）→ 名称集合无遗漏/多余/重复 ──
    do {
        let fix = try NameMappingFixture()
        _ = fix.plantFile(name: "alpha.txt")
        _ = fix.plantFile(name: "beta.dat")
        _ = fix.plantFile(name: "gamma.bin")
        _ = fix.plantDirectory(name: "subdir", dirId: UUID().uuidString)
        let longName = String(repeating: "x", count: 225) + ".log"
        _ = fix.plantShortenedFile(name: longName)
        let items = try await fix.format.listDirectory(dirId: fix.rootDirIdData)
        let names = Set(items.map { $0.name })
        let expected: Set<String> = ["alpha.txt", "beta.dat", "gamma.bin", "subdir", longName]
        try require(names == expected, "T-5 集合等式：5 条（含 1 目录 1 .c9s）名称无遗漏/多余/重复")
        try require(items.count == 5, "T-5 条目数 == 5（无重复 id）")
    }

    // ── T-6 size 一致（FR-4）：密文尺寸 = calculateCiphertextSize(N) → item.size == N ──
    do {
        let fix = try NameMappingFixture(scheme: .sivGcm)
        let headerSize = fix.cryptor.fileHeaderSize
        for n in [0, 1, 32768, 40000] {
            let cipherSize = Int(CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: Int64(n)))
            _ = fix.plantFile(name: "size_\(n).txt", contentLength: Int64(cipherSize))
        }
        let items = try await fix.format.listDirectory(dirId: fix.rootDirIdData)
        let sizeByName = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.size) })
        for n in [0, 1, 32768, 40000] {
            let got = sizeByName["size_\(n).txt"]
            try require(got != nil, "T-6[\(n)] size_\(n).txt 条目存在")
            let cipherSize = Int(CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: Int64(n)))
            // 生产公式：calculateCleartextSize(cipherSize - fileHeaderSize)；cipherSize 含 headerSize(68)==fileHeaderSize
            let expected = n == 0 ? 0 : Int(try fix.cryptor.calculateCleartextSize(cipherSize - headerSize))
            try require(got! == Int64(expected), "T-6[\(n)] item.size == \(expected)（密文 \(cipherSize) - header \(headerSize) → 明文 \(expected)）")
        }
    }

    // ── T-7 解密失败 fail-closed（AEAD 篡改）：合法密文名翻 1 个 base64url 字符 → throw corruptedVault ──
    do {
        let fix = try NameMappingFixture()
        _ = fix.plantFile(name: "good.txt")
        // 构造合法密文名后翻首字符（保持 base64url 合法 → AEAD 验证失败，非 base64 解码失败）
        let encName = try fix.format.getEncryptedFileName(name: "victim.txt", parentDirId: fix.rootDirIdData)
        var baseChars = Array(encName.dropLast(4)) // 去 .c9r
        let originalFirst = baseChars[0]
        baseChars[0] = originalFirst == "A" ? "B" : "A"
        let tampered = String(baseChars) + ".c9r"
        fix.plantRawCiphertextFile(displayName: tampered)
        var didThrow = false
        var thrownError: Error?
        do { _ = try await fix.format.listDirectory(dirId: fix.rootDirIdData) }
        catch { didThrow = true; thrownError = error }
        try require(didThrow, "T-7 AEAD 篡改密文 → listDirectory throw（无部分返回）")
        try require(String(describing: thrownError).contains("corruptedVault"), "T-7 throw 类型 == CryptomatorError.corruptedVault")
    }

    // ── T-8 解密失败 fail-closed（非 base64）：!!!bad.c9r 伪名 → throw corruptedVault ──
    do {
        let fix = try NameMappingFixture()
        _ = fix.plantFile(name: "keep.txt")
        fix.plantRawCiphertextFile(displayName: "!!!bad.c9r") // '!' 非 base64url 字符
        var didThrow = false
        var thrownError: Error?
        do { _ = try await fix.format.listDirectory(dirId: fix.rootDirIdData) }
        catch { didThrow = true; thrownError = error }
        try require(didThrow, "T-8 非 base64 密文 → listDirectory throw（不静默 continue）")
        try require(String(describing: thrownError).contains("corruptedVault"), "T-8 throw 类型 == CryptomatorError.corruptedVault")
    }

    // ── T-9 Unicode 归一化：NFD 输入 → NFC 输出；emoji 名往返一致 ──
    do {
        let fix = try NameMappingFixture()
        // NFD 形式 café：e + combining acute (U+0065 U+0301)
        let nfdName = "cafe\u{0301}.txt"
        let nfcName = "caf\u{00E9}.txt"
        // Swift String == 做规范等价比较，NFD/NFC 恒等；改用 UTF-8 字节序列区分（NFD=10 字节, NFC=8 字节）
        try require(Array(nfdName.utf8) != Array(nfcName.utf8), "T-9 前置：NFD 与 NFC 的 UTF-8 字节序列不同")
        _ = fix.plantFile(name: nfdName)
        // emoji 名（已 NFC 兼容）
        let emojiName = "🎉party.txt"
        _ = fix.plantFile(name: emojiName)
        let items = try await fix.format.listDirectory(dirId: fix.rootDirIdData)
        let namesByUtf8 = items.map { Array($0.name.utf8) }
        // 加密侧 L78 NFC 归一 + 解密侧 L89 NFC 归一 → 解密输出 UTF-8 == NFC UTF-8
        try require(namesByUtf8.contains(Array(nfcName.utf8)), "T-9 NFD 输入 → 解密输出 NFC UTF-8 编码（与官方归一化一致）")
        try require(!namesByUtf8.contains(Array(nfdName.utf8)), "T-9 NFD 原字节序列不出现（已归一为 NFC）")
        try require(items.map { $0.name }.contains(emojiName), "T-9 emoji 名往返一致")
    }

    // ── T-10 mtime：mock lastModified → item.modifiedAt 等式（离线精确） ──
    do {
        let fix = try NameMappingFixture()
        let fixedDate = Date(timeIntervalSince1970: 1_700_000_000)
        _ = fix.plantFile(name: "timed.txt", lastModified: fixedDate)
        let items = try await fix.format.listDirectory(dirId: fix.rootDirIdData)
        try require(items.count == 1, "T-10 枚举返回 1 条")
        try require(items[0].modifiedAt == fixedDate, "T-10 item.modifiedAt == mock lastModified（离线精确）")
    }

    // ── T-11 双 dirId 形态（教训 #62 生产参数形态）：ROOT（Data(empty)）+ 子目录（UUID 字节）各枚举一次 ──
    do {
        let fix = try NameMappingFixture()
        // ① ROOT 形态：dirId=Data(empty)（"ROOT" 哨兵，生产接线点真实形态）
        _ = fix.plantFile(name: "root_file.txt")
        let rootItems = try await fix.format.listDirectory(dirId: fix.rootDirIdData)
        try require(Set(rootItems.map { $0.name }) == ["root_file.txt"], "T-11a ROOT(dirId=Data(empty)) 名映射正确")

        // ② 子目录形态：dirId=UUID 字节（生产真实加密 dirId 形态）
        let childDirId = UUID().uuidString
        let childDirIdData = childDirId.data(using: .utf8)!
        let childDirPath = try fix.format.getDirPath(dirId: childDirIdData)
        let childEncName = try fix.format.getEncryptedFileName(name: "child_file.txt", parentDirId: childDirIdData)
        fix.storage.resourcesByPath[childDirPath] = [
            StorageResource(path: "\(childDirPath)/\(childEncName)", displayName: childEncName,
                            isDirectory: false, contentLength: 0, lastModified: Date())
        ]
        let childItems = try await fix.format.listDirectory(dirId: childDirIdData)
        try require(Set(childItems.map { $0.name }) == ["child_file.txt"], "T-11b 子目录(dirId=UUID 字节) 名映射正确（AEAD AD 差异覆盖）")
    }

    // ── T-12 既有套件零回归：由 ./scripts/test.sh 全量验证 ──
    // VaultIgnoreGateRegression（C.2.1.1，27 断言）、BaiduVaultFormatRW（B.1.1，48 断言）、
    // BaiduPanListPagination（A.2.1，T-1~T-8）全绿且基数不低于基线。
    // 本套件不重复断言（test.sh EXIT=0 + PASSED 基数比对即 T-12 判定）。
    print("  ℹ️ [NameMap] T-12 既有套件零回归：由 ./scripts/test.sh 全量验证")

    // ── T-13 .c9s 分支 fail-closed（H2 负向覆盖，DEF-155）：篡改 name.c9s 内容（翻 1 base64url 字符）→ throw corruptedVault ──
    // 守卫：CryptomatorFormat.swift .c9s 分支 name.c9s 解密失败 catch → throw corruptedVault（H2 fail-closed）。
    // T-7/T-8 仅覆盖 .c9r 分支（H1）；本用例补 .c9s 分支（H2）零运行期负向覆盖缺口（DEF-155）。
    // 翻 1 个 base64url 字符（保持合法 UTF-8 + .c9r 后缀不变）→ SIV 认证失败 → fail-closed throw，无部分返回。
    // DEF-155: 被测守卫 = CryptomatorFormat.swift .c9s 分支 `else if name.hasSuffix(".c9s")` +
    //          name.c9s 解密失败 catch → throw CryptomatorError.corruptedVault（卡面 L229-233 漂移至 L247-273）。
    do {
        let fix = try NameMappingFixture()
        let longName = String(repeating: "x", count: 225) + ".log" // >220 → deflate → .c9s 目录
        _ = fix.plantShortenedFile(name: longName)
        // 取合法 inflated 密文名（name.c9s 字节 == encName UTF-8，含 .c9r）
        let encName = try fix.format.getEncryptedFileName(name: longName, parentDirId: fix.rootDirIdData)
        // 翻首字符（保持 base64url 合法 + .c9r 后缀不变 → AEAD 认证失败，非 base64/UTF-8/后缀失败）
        var baseChars = Array(encName.dropLast(4)) // 去 .c9r
        let originalFirst = baseChars[0]
        baseChars[0] = originalFirst == "A" ? "B" : "A"
        let tamperedInflated = String(baseChars) + ".c9r"
        // 覆写 name.c9s 字节为篡改后的密文名（植入 .c9s 目录内，name.c9s 仍在 → 存在守卫通过；UTF-8 合法 → UTF-8 守卫通过）
        let (_, _, _, shortenedDirPath) = try fix.format.getFileRemotePath(name: longName, parentDirId: fix.rootDirIdData)
        let nameC9sPath = "\(shortenedDirPath!)/name.c9s"
        fix.storage.fileData[nameC9sPath] = tamperedInflated.data(using: .utf8)!
        var didThrow = false
        var thrownError: Error?
        do { _ = try await fix.format.listDirectory(dirId: fix.rootDirIdData) }
        catch { didThrow = true; thrownError = error }
        try require(didThrow, "T-13 .c9s 篡改 name.c9s（翻 1 base64url 字符）→ listDirectory throw（H2 fail-closed 无部分返回）")
        try require(String(describing: thrownError).contains("corruptedVault"), "T-13 throw 类型 == CryptomatorError.corruptedVault")
    }

    print("\n✅ All Encrypted Name Mapping (REQ001-C.2.1.2 / FR-4) regressions passed!")
}
