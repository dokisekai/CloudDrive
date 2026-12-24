//
//  VaultDirectoryStructureRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-B.1.3「Vault 目录结构回归」测试套件
//
//  离线确定性套件（REQ001-B.1.3 分析 §6 权威）：
//  LocalStorageClient + 临时本地目录 = 假云端（B.1.1 先例，确定性零 mock）。
//  T-1 getDirPath 三锚定 / T-2 三级嵌套 id·parentId·isDirectory 链 /
//  T-3 空目录创建四件套 / T-4 空目录枚举 / T-5 删除恰 1 DELETE + 孤儿残留 /
//  T-6 读取失败传播 / T-7 长名缩短 .c9s / T-8 Unicode NFC round-trip /
//  T-9 dir.c9r 缺失跳过 / T-10 幂等重放 vs 409 / T-11 R-1 trim \r\n /
//  T-12 R-4 探针 createDirectory 幂等性。
//

import Foundation

import CloudDriveContracts
import CloudDriveCrypto
import CloudDriveVaultFormat
import CloudDriveStorage
import CryptomatorCryptoLib

public func runVaultDirectoryStructureRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📁 Running Vault Directory Structure Regressions (REQ001-B.1.3)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [VaultDirStructure] PASSED: \(name)")
        } else {
            print("  ❌ [VaultDirStructure] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    // 夹具小工具（B.1.1 先例：BaiduVaultFormatRWRegression L178-191）
    func newTempDir(prefix: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    // 公共夹具：masterkey（VFSEncryption 生产口径先例：BaiduVaultFormatRWRegression L194）
    let masterKey = try VFSEncryption().generateMasterKey().0
    let testVFS = VFSEncryption()

    // ROOT dirId = Data()（空数据），生产形态（dirIdString → "ROOT"）
    let ROOT: Data = Data()

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-1：getDirPath /d/XX/YYYY 结构 + 确定性 + encryptDirId 逐字符一致
    // R-5 三锚定降级：①形态正则 ②确定性（同 dirId 两次一致+前 2 字符=第一层）
    // ③与 cryptolib encryptDirId 输出逐字符一致（官方测试向量不可得，降级理由见 impl-notes）
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-1: getDirPath /d/XX/YYYY 结构 + 确定性 + encryptDirId 逐字符一致")
        let basePath = "/testvault"
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: basePath)

        let dirIdStr = "550e8400-e29b-41d4-a716-446655440000"
        let dirIdData = dirIdStr.data(using: .utf8)!

        // ① 形态正则（沿用 B.1.1 T-3 式：/d/[0-9A-Z]{2}/[0-9A-Z]+）
        let dirPath = try format.getDirPath(dirId: dirIdData)
        let regex = try NSRegularExpression(pattern: "^/testvault/d/[0-9A-Z]{2}/[0-9A-Z]+$")
        let range = NSRange(dirPath.startIndex..<dirPath.endIndex, in: dirPath)
        assert(regex.firstMatch(in: dirPath, range: range) != nil,
               "T-1a: getDirPath 输出「\(dirPath)」匹配 /d/[0-9A-Z]{2}/[0-9A-Z]+ 正则")

        // ② 确定性：同 dirId 两次输出一致 + 前 2 字符=第一层
        let dirPath2 = try format.getDirPath(dirId: dirIdData)
        assert(dirPath == dirPath2, "T-1b: 同 dirId 两次 getDirPath 输出一致（确定性）")
        let comps = dirPath.components(separatedBy: "/")
        assert(comps.count == 5 && comps[2] == "d" && comps[3].count == 2 && !comps[4].isEmpty,
               "T-1c: 两级结构强断言（/testvault/d/XX/YYYY，首层恰 2 字符，实际 \(dirPath)）")

        // ③ 与 cryptolib encryptDirId 输出逐字符一致（禁自证复算）
        let expectedDigest = try testVFS.encryptDirectoryId(dirIdStr, key: masterKey)
        let i = expectedDigest.index(expectedDigest.startIndex, offsetBy: 2)
        let expectedPath = "/testvault/d/\(expectedDigest[..<i])/\(expectedDigest[i...])"
        assert(dirPath == expectedPath,
               "T-1d: getDirPath 与 encryptDirId 推算路径逐字符一致")

        // 空 ROOT dirId 也走生产形态
        let rootPath = try format.getDirPath(dirId: ROOT)
        let rootRange = NSRange(rootPath.startIndex..<rootPath.endIndex, in: rootPath)
        assert(regex.firstMatch(in: rootPath, range: rootRange) != nil,
               "T-1e: ROOT=Data(empty) 输出「\(rootPath)」匹配正则（生产形态）")
        let rootPath2 = try format.getDirPath(dirId: ROOT)
        assert(rootPath == rootPath2, "T-1f: ROOT 确定性（两次调用一致）")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-2：三级嵌套 A→B→C id/parentId/isDirectory 链
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-2: 三级嵌套 A→B→C id/parentId/isDirectory 链")
        let localDir = newTempDir(prefix: "vds_t2")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: localDir.path)

        let itemA = try await format.createDirectory(name: "A", parentDirId: ROOT)
        let dirIdA = format.dirIdData(from: itemA.id)
        let itemB = try await format.createDirectory(name: "B", parentDirId: dirIdA)
        let dirIdB = format.dirIdData(from: itemB.id)
        let itemC = try await format.createDirectory(name: "C", parentDirId: dirIdB)

        // 根层列表
        let rootItems = try await format.listDirectory(dirId: ROOT)
        let aInRoot = rootItems.first(where: { $0.name == "A" })
        assert(aInRoot != nil, "T-2a: 根列表含 A")
        assert(aInRoot!.isDirectory == true, "T-2b: A isDirectory==true")
        assert(aInRoot!.id == itemA.id, "T-2c: A 项 id==其 dirId")
        assert(aInRoot!.parentId == "ROOT", "T-2d: A 项 parentId==ROOT（生产形态）")

        // A 层列表
        let aItems = try await format.listDirectory(dirId: dirIdA)
        let bInA = aItems.first(where: { $0.name == "B" })
        assert(bInA != nil && bInA!.isDirectory == true, "T-2e: A 列表含 B 且 isDirectory")
        assert(bInA!.id == itemB.id, "T-2f: B 项 id==其 dirId")
        assert(bInA!.parentId == itemA.id, "T-2g: B 项 parentId==当前层 dirId")

        // B 层列表
        let bItems = try await format.listDirectory(dirId: dirIdB)
        let cInB = bItems.first(where: { $0.name == "C" })
        assert(cInB != nil && cInB!.isDirectory == true, "T-2h: B 列表含 C 且 isDirectory")
        assert(cInB!.id == itemC.id, "T-2i: C 项 id==其 dirId")
        assert(cInB!.parentId == itemB.id, "T-2j: C 项 parentId==当前层 dirId")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-3：空目录创建四件套（folder 入口 + dir.c9r + d/<hash>/ + dirid.c9r）
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-3: 空目录创建四件套（folder 入口 + dir.c9r + d/<hash>/ + dirid.c9r）")
        let localDir = newTempDir(prefix: "vds_t3")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: localDir.path)

        let item = try await format.createDirectory(name: "testdir", parentDirId: ROOT)
        let dirIdData = format.dirIdData(from: item.id)

        // ① folder 入口目录存在
        let folderC9rPath = item.remotePath!
        assert(FileManager.default.fileExists(atPath: folderC9rPath),
               "T-3a: folder 入口 .c9r 目录存在（\(folderC9rPath)）")

        // ② dir.c9r 存在且字节==dirId UTF-8
        let dirC9rPath = "\(folderC9rPath)/dir.c9r"
        assert(FileManager.default.fileExists(atPath: dirC9rPath), "T-3b: dir.c9r 文件存在")
        let dirC9rData = try Data(contentsOf: URL(fileURLWithPath: dirC9rPath))
        assert(dirC9rData == dirIdData,
               "T-3c: dir.c9r 字节==dirId UTF-8（\(dirC9rData.count) bytes）")

        // ③ d/<hash>/ 内容目录存在
        let contentDirPath = try format.getDirPath(dirId: dirIdData)
        assert(FileManager.default.fileExists(atPath: contentDirPath),
               "T-3d: d/<hash>/ 内容目录存在（\(contentDirPath)）")

        // ④ dirid.c9r 存在且经 decryptContent 解出==自身 dirId 字节
        let diridC9rPath = "\(contentDirPath)/dirid.c9r"
        assert(FileManager.default.fileExists(atPath: diridC9rPath), "T-3e: dirid.c9r 文件存在")
        let diridCiphertext = try Data(contentsOf: URL(fileURLWithPath: diridC9rPath))
        let decryptedDirectoryId = try await testVFS.decryptFileContent(data: diridCiphertext, key: masterKey)
        assert(decryptedDirectoryId == dirIdData,
               "T-3f: dirid.c9r 解密为当前内容目录自身 ID（官方 DirectoryIdBackup）")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-4：空目录枚举（父列表含该项；对其 dirId 列表返回空数组）
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-4: 空目录枚举（父列表含该项；对其 dirId 列表返回空数组）")
        let localDir = newTempDir(prefix: "vds_t4")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: localDir.path)

        let item = try await format.createDirectory(name: "emptydir", parentDirId: ROOT)
        let dirIdData = format.dirIdData(from: item.id)

        // 父列表含该目录
        let parentItems = try await format.listDirectory(dirId: ROOT)
        assert(parentItems.contains(where: { $0.name == "emptydir" && $0.isDirectory }),
               "T-4a: 父 listDirectory 含 emptydir 目录项")

        // 对其 dirId listDirectory 返回空数组（非 nil 非 throw）
        let childItems = try await format.listDirectory(dirId: dirIdData)
        assert(childItems.isEmpty,
               "T-4b: 对其 dirId listDirectory 返回空数组（非 nil 非 throw）")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-5：空目录删除（父入口已删 + 父列表不出现 + d/ 孤儿仍存）
    // Cryptomator 目录入口在远端是含 dir.c9r 的非空集合，RFC 4918 §9.6.1 要求
    // 集合 DELETE 的条件头作用于每个成员，故客户端先按各自版本删 dir.c9r，
    // 复核集合为空后无条件 unlink。以文件系统状态间接证明：
    // 父入口已删 + d/ 内容目录及 dirid.c9r 仍存（0 子树 DELETE）。
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-5: 空目录删除（父入口已删 + 父列表不出现 + d/ 孤儿仍存）")
        let localDir = newTempDir(prefix: "vds_t5")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: localDir.path)

        let item = try await format.createDirectory(name: "deldir", parentDirId: ROOT)
        let dirIdData = format.dirIdData(from: item.id)
        let folderC9rPath = item.remotePath!
        let contentDirPath = try format.getDirPath(dirId: dirIdData)
        let diridC9rPath = "\(contentDirPath)/dirid.c9r"

        // 删除
        try await format.deleteItem(remotePath: folderC9rPath, dirIdData: dirIdData)

        // ① 父入口集合（及其已知 sidecar）已删除
        assert(!FileManager.default.fileExists(atPath: folderC9rPath),
               "T-5a: 父入口 .c9r 目录已删除（DELETE 发生于父入口路径）")
        assert(FileManager.default.fileExists(atPath: contentDirPath),
               "T-5b: d/<hash>/ 内容目录仍存（无子树 DELETE）")
        assert(FileManager.default.fileExists(atPath: diridC9rPath),
               "T-5c: dirid.c9r 仍存（无内容目录清理）→ 父入口清理不扩散到 d/")

        // ② 父 listDirectory 不再出现该项
        let parentItems = try await format.listDirectory(dirId: ROOT)
        assert(!parentItems.contains(where: { $0.name == "deldir" }),
               "T-5d: 父 listDirectory 不再出现 deldir")

        // ③ d/<hash>/ 孤儿目录仍存在（文档化行为钉死，R-2 残留=预期断言）
        assert(FileManager.default.fileExists(atPath: contentDirPath),
               "T-5e: d/<hash>/ 孤儿目录仍存在（R-2 残留=预期断言）")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-6：读取失败负向（d/ 内容目录被破坏 → listDirectory 抛错传播）
    // 生产语义 L140-141：A failed or incomplete read must never be reconciled as an empty directory.
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-6: 读取失败负向（d/ 内容目录被破坏 → listDirectory 抛错传播）")
        let localDir = newTempDir(prefix: "vds_t6")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: localDir.path)

        let item = try await format.createDirectory(name: "faildir", parentDirId: ROOT)
        let dirIdData = format.dirIdData(from: item.id)
        let contentDirPath = try format.getDirPath(dirId: dirIdData)

        // 破坏 d/ 内容目录（删除使其不可读）
        try FileManager.default.removeItem(atPath: contentDirPath)

        // listDirectory 应抛错传播（不返回空数组——L140-141 语义）
        var didThrow = false
        do {
            _ = try await format.listDirectory(dirId: dirIdData)
        } catch {
            didThrow = true
        }
        assert(didThrow, "T-6: d/ 内容目录被破坏后 listDirectory 抛错传播（不返回空数组）")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-7：长目录名（加密名>220 → .c9s/ + name.c9s + dir.c9r）
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-7: 长目录名（加密名>220 → .c9s/ + name.c9s + dir.c9r）")
        let localDir = newTempDir(prefix: "vds_t7")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: localDir.path)

        // 300 字符明文名 → 加密名远超 220 阈值
        let longName = String(repeating: "A", count: 300)
        let item = try await format.createDirectory(name: longName, parentDirId: ROOT)

        // 验证缩短路径结构
        let (_, isShortened, encName, shortenedDirPath) = try format.getDirectoryRemotePath(name: longName, parentDirId: ROOT)
        assert(isShortened, "T-7a: 加密名长度 \(encName.count) > 220 → isShortened==true")
        assert(encName.count > 220, "T-7b: 加密名实际长度 \(encName.count) > 220")
        guard let sDir = shortenedDirPath else {
            fatalError("T-7: shortenedDirPath 不应为空（isShortened==true）")
        }

        // 远端出现 <sha1>.c9s/ 目录
        assert(FileManager.default.fileExists(atPath: sDir),
               "T-7c: <sha1>.c9s/ 目录存在（\(sDir)）")
        // name.c9s 文件
        assert(FileManager.default.fileExists(atPath: "\(sDir)/name.c9s"),
               "T-7d: name.c9s 文件存在")
        // dir.c9r 文件
        assert(FileManager.default.fileExists(atPath: "\(sDir)/dir.c9r"),
               "T-7e: dir.c9r 文件存在")

        // listDirectory 还原 isDirectory 项且 id==dirId
        let parentItems = try await format.listDirectory(dirId: ROOT)
        let found = parentItems.first(where: { $0.name == longName })
        assert(found != nil, "T-7f: listDirectory 还原长名目录项")
        assert(found!.isDirectory == true, "T-7g: 还原项 isDirectory==true")
        assert(found!.id == item.id, "T-7h: 还原项 id==dirId")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-8：Unicode 目录名（中文/emoji/NFD）round-trip NFC 归一
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-8: Unicode 目录名（中文/emoji/NFD）round-trip NFC 归一")
        let localDir = newTempDir(prefix: "vds_t8")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: localDir.path)

        let cases: [(String, String)] = [
            ("中文", "测试目录"),
            ("emoji", "📁文件夹🎉"),
            ("NFD", "café\u{301}_dir")  // NFD: e + U+0301 组合符
        ]

        for (_, name) in cases {
            _ = try await format.createDirectory(name: name, parentDirId: ROOT)
        }

        let items = try await format.listDirectory(dirId: ROOT)
        for (tag, name) in cases {
            let nfc = name.precomposedStringWithCanonicalMapping
            let found = items.first(where: { $0.name.precomposedStringWithCanonicalMapping == nfc })
            assert(found != nil, "T-8[\(tag)]: createDirectory→listDirectory round-trip NFC 归一后相等")
            assert(found!.isDirectory == true, "T-8[\(tag)]: 还原项 isDirectory==true")
            // d/ 结构层级正确
            let dirId = format.dirIdData(from: found!.id)
            let contentPath = try format.getDirPath(dirId: dirId)
            assert(FileManager.default.fileExists(atPath: contentPath), "T-8[\(tag)]: d/ 结构层级正确")
        }
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-9：dir.c9r 缺失负向（父列表跳过该项、不 crash、兄弟项正常）
    // 生产语义 L180-183：download dir.c9r 失败 → catch → continue（跳过该项）
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-9: dir.c9r 缺失负向（父列表跳过、不 crash、兄弟项正常）")
        let localDir = newTempDir(prefix: "vds_t9")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: localDir.path)

        // 创建两个目录 A 和 B
        let itemA = try await format.createDirectory(name: "dirA", parentDirId: ROOT)
        _ = try await format.createDirectory(name: "dirB", parentDirId: ROOT)

        // 删除 A 的 dir.c9r（模拟指针 404）
        let dirC9rPathA = "\(itemA.remotePath!)/dir.c9r"
        try FileManager.default.removeItem(atPath: dirC9rPathA)

        // 清除 dirId 缓存（确保 listDirectory 重新读取 dir.c9r）
        format.removeCachedDirId(for: itemA.remotePath!)

        // 父列表应跳过 A（不 crash），包含 B
        let items = try await format.listDirectory(dirId: ROOT)
        assert(!items.contains(where: { $0.name == "dirA" }),
               "T-9a: dir.c9r 缺失 → 父列表跳过 dirA（不 crash）")
        assert(items.contains(where: { $0.name == "dirB" }),
               "T-9b: 兄弟项 dirB 正常")
    }

    // Separate format instances model the host and File Provider processes.
    do {
        let localDir = newTempDir(prefix: "vds_new_owner")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let writer = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: localDir.path)
        let reader = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: localDir.path)
        for name in ["same-dir", String(repeating: "L", count: 180)] {
            let old = try await writer.createDirectory(name: name, parentDirId: ROOT)
            let first = try await reader.listDirectory(dirId: ROOT)
            assert(first.contains { $0.name == name && $0.id == old.id }, "Warm separate reader with old directory UUID")
            try await writer.deleteItem(remotePath: old.remotePath!, dirIdData: writer.dirIdData(from: old.id))
            let new = try await writer.createDirectory(name: name, parentDirId: ROOT)
            assert(new.id != old.id && new.remotePath == old.remotePath, "Same wrapper reused for independent UUID")
            let second = try await reader.listDirectory(dirId: ROOT)
            assert(second.contains { $0.name == name && $0.id == new.id } && !second.contains { $0.name == name && $0.id == old.id },
                   "Fresh online enumeration must not return cached old UUID after same-name directory recreation")
        }
        print("  ▶ T-9c: independent normal/shortened directory wrapper recreation with warm stale reader cache passed")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-10：幂等重放（同 directoryId 返回同 id；异 id 同名抛 409）
    // 生产语义 L318-329：dir.c9r 已存在 + directoryId 匹配 → 幂等返回；
    // L323-325：directoryId==nil 或不匹配 → 抛 409
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-10: 幂等重放（同 directoryId 返回同 id；异 id 同名抛 409）")
        let localDir = newTempDir(prefix: "vds_t10")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: localDir.path)

        // Part a: 同 directoryId 二次 createDirectory → 返回同一 id 无 409
        let explicitId = "fixed-replay-id-12345"
        let item1 = try await format.createDirectory(name: "replayDir", parentDirId: ROOT, directoryId: explicitId)
        let item2 = try await format.createDirectory(name: "replayDir", parentDirId: ROOT, directoryId: explicitId)
        assert(item1.id == item2.id, "T-10a: 同 directoryId 二次 createDirectory 返回同一 id")
        assert(item1.id == format.dirIdString(from: explicitId.data(using: .utf8)!),
               "T-10b: 返回 id==dirIdString(directoryId)")

        // Part b: 异 id（nil → 自动新 UUID）同名 → 抛 409（L323-325 语义）
        var threw409 = false
        do {
            _ = try await format.createDirectory(name: "replayDir", parentDirId: ROOT)
        } catch let error as StorageError {
            threw409 = (error.statusCode == 409)
        } catch {
            threw409 = false
        }
        assert(threw409, "T-10c: 异 id 同名 createDirectory 抛 409（L323-325 语义）")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-11：R-1 修复验证（dir.c9r 尾部 \r\n → 解析 dirId==无换行基准）
    // AD-47 R-1：dirIdDataTrimmingNewlines 仅剥 .newlines（保前导空格，
    // 与 name.c9s 的 .whitespacesAndNewlines 刻意不对称）
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-11: R-1 修复验证（dir.c9r 尾部 \\r\\n → 解析 dirId==无换行基准）")
        let localDir = newTempDir(prefix: "vds_t11")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: localDir.path)

        let item = try await format.createDirectory(name: "trimtest", parentDirId: ROOT)
        let originalId = item.id
        let dirC9rPath = "\(item.remotePath!)/dir.c9r"

        // 读取原始 dir.c9r 内容
        let originalData = try Data(contentsOf: URL(fileURLWithPath: dirC9rPath))

        // 追加 \r\n（模拟互操作尾部换行）
        let modifiedData = originalData + Data("\r\n".utf8)
        try modifiedData.write(to: URL(fileURLWithPath: dirC9rPath))

        // 清除 dirId 缓存
        format.removeCachedDirId(for: item.remotePath!)

        // listDirectory 应解析出 dirId==无换行基准值（R-1: dirIdDataTrimmingNewlines）
        let items = try await format.listDirectory(dirId: ROOT)
        let found = items.first(where: { $0.name == "trimtest" })
        assert(found != nil, "T-11a: 解析含 trimtest（不 crash）")
        assert(found!.id == originalId,
               "T-11b: 解析 dirId==无换行基准值（R-1 修复：dirIdDataTrimmingNewlines 剥 .newlines）")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-12：R-4 探针（folder 入口/d/ 内容目录已存在时 createDirectory 幂等性）
    // 探针逻辑：正常创建 → 删 dir.c9r（不触发 L318 短路）→ 全路径重试
    // LocalStorageClient.createDirectory 对已存在目录幂等（L21-24: isDir → return），
    // 故 CryptomatorFormat L332/L348 调用不 throw → 探针结果=幂等 → 零生产改动
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-12: R-4 探针（folder 入口/d/ 已存在时 createDirectory 幂等性）")
        let localDir = newTempDir(prefix: "vds_t12")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: localDir.path)

        // 正常创建目录
        let item = try await format.createDirectory(name: "probetest", parentDirId: ROOT)
        let dirIdData = format.dirIdData(from: item.id)
        let contentDirPath = try format.getDirPath(dirId: dirIdData)
        let (folderC9rPath, _, _, _) = try format.getDirectoryRemotePath(name: "probetest", parentDirId: ROOT)
        let dirC9rPath = "\(folderC9rPath)/dir.c9r"

        // 仅删除 dir.c9r（使 L318 exists 检查不短路）
        try FileManager.default.removeItem(atPath: dirC9rPath)
        format.removeCachedDirId(for: folderC9rPath)

        // 探针前置：folder 入口和 d/ 内容目录均已存在，dir.c9r 不存在
        assert(FileManager.default.fileExists(atPath: contentDirPath),
               "T-12a: 探针前置——d/ 内容目录已存在")
        assert(FileManager.default.fileExists(atPath: folderC9rPath),
               "T-12b: 探针前置——folder 入口目录已存在")
        assert(!FileManager.default.fileExists(atPath: dirC9rPath),
               "T-12c: 探针前置——dir.c9r 已删除（不触发 L318 短路）")

        // 全路径重试 createDirectory（folder/d/ 已存在）
        let replayItem = try await format.createDirectory(name: "probetest", parentDirId: ROOT, directoryId: item.id)
        assert(replayItem.id == item.id,
               "T-12d: folder/d/ 已存在时 createDirectory 全路径重试成功（MKCOL 幂等性）")

        // dir.c9r 已重建
        assert(FileManager.default.fileExists(atPath: dirC9rPath),
               "T-12e: dir.c9r 已重建")
    }

    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📁 Vault Directory Structure Regressions: ALL PASSED")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
}
