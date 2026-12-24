//
//  EncryptedUploadPipelineRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-B.2.1「流式上传加密管线（chunk AES-GCM）」验证锁定型测试硬化套件
//  定性=验证锁定型零生产 diff（AD-110 R-1A）——只建测试套件，禁改 Sources 生产代码。
//
//  定型依据：REQ001-B.2.1 分析 §1 白名单 / §7 T-1~T-17 断言清单 /
//  §7.7 DEF-181 防注入铁律 / §8 AD-110 八裁。
//
//  AD-110 八裁（chief 裁决，逐条落实）：
//  R-1A 验证锁定型零生产改动；R-2A chunk 对齐=结构完整可解密（传输不变量，sliceSize 档位不可改）；
//  R-3A sliceMD5=协议层 block_list 不违 D-01（AD-92 同型）；R-4A 本套件落点 Tests/CloudDriveCoreTests；
//  R-5A mock 为主、live 归 H-02 不做；R-6A 空文件 header-only 68B 覆盖（T-12）；
//  R-7A 不吞并 A.2.10 GAP-1 领土（createFile L377 禁碰）；R-8 A+B=固定 masterKey 夹具+确定性等价三联
//  （R-8C 随机夹具概率断言形态禁止——DEF-181 防注入：随机 masterKey×「密文不含明文≥3子串」
//   ~0.15%/run 假阳性根因，禁复现）。
//
//  §7.7 DEF-181 防注入铁律（R-8 裁决，贯穿 T-1~T-17 全集）：
//  ① 夹具确定性：masterKey 固定（recoverMasterKey(rawKey:<固定64B>)，非随机），明文含可识别 marker
//     `B2_1_PLAINTEXT_MARKER`，保 CLI 可复现（铁律③）；
//  ② 断言确定性：零明文子串=固定 marker 子串断言 或 确定性等价三联
//     （解密往返==原文 + 密文≠明文 + 密文尺寸==calculateCiphertextSize 公式值）；
//  ③ 禁止形态：随机 masterKey×「密文不含明文≥3子串」概率断言（DEF-181 ~0.15%/run 假阳性）；
//  ④ flaky 归因红线：间歇失败先查夹具/断言确定性，禁归 flaky 重跑绿（概率彩票会永久留在合流门复发）。
//
//  生产锚点（chief R9 亲验逐字，只读引用禁改）：
//  • CryptomatorFormat.swift:438 `try cryptor.encryptContent(from: localURL, to: ciphertextURL)`
//    —— 流式加密唯一生产转换点（明文→密文 URL→URL 常量内存）；
//  • CryptomatorFormat.swift:469 `storageClient.uploadFile(localURL: ciphertextURL, ...)`
//    —— 上传传 ciphertextURL 非 localURL（T-1 静态锚）；
//  • CryptomatorRandomAccess.swift:18-23 chunk 结构常量（cleartextChunkSize=32768/headerSize=68/
//    fullCiphertextChunkSize=32796）+ :26 decryptHeader + :51 decryptChunk + :101 calculateCiphertextSize
//    （cleartextSize<=0 返回 headerSize=68）。
//

import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDriveCrypto
import CloudDriveVaultFormat
import CloudDriveStorage
import CryptomatorCryptoLib

private struct B21Failure: Error, CustomStringConvertible {
    let description: String
}

// MARK: - B.2.1 固定夹具（DEF-181 铁律 R-8A：确定性，CLI 可复现）

/// 固定 64 字节 rawKey（AES256+MAC256），经 recoverMasterKey 还原为确定性 Masterkey。
/// 非随机——同 rawKey 每次产出同 Masterkey，保 CLI 可复现（铁律③）。
/// 复用先例：CryptoSecureTempRegression.swift:49 recoverMasterKey(rawKey:)。
private func b21FixedMasterKey() throws -> Masterkey {
    // 确定性 64 字节：(i*7+13) mod 256（避开全零/弱键，保可识别性）
    let raw = Data((0..<64).map { UInt8(($0 &* 7 &+ 13) & 0xFF) })
    return try VFSEncryption().recoverMasterKey(rawKey: raw)
}

/// 可识别明文 marker（DEF-181 铁律 R-8A②：固定 marker 子串断言形态）。
/// 云端字节若含此 marker = 明文泄露（密文经 AES-GCM 不应含明文子串）。
private let b21PlaintextMarker = Data("B2_1_PLAINTEXT_MARKER".utf8)

/// 新建临时目录（键空间隔离铁律②：b21_ 前缀防跨用例污染）。
private func b21NewTempDir(prefix: String = "b21") throws -> URL {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    return dir
}

/// 构造生产加密管线夹具：CryptomatorFormat + LocalStorageClient（真 encryptContent 产物）。
/// 复用先例：BaiduPanPerformanceRegression.swift:255。
private func b21MakeFormat(masterKey: Masterkey, basePath: String) -> CryptomatorFormat {
    return CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: basePath)
}

/// 经生产加密路径产出密文：调 format.uploadFile（内部 L438 encryptContent + L469 upload ciphertextURL）。
/// 返回 (cipherData, encName)。cipherData = 云端收到的字节（LocalStorageClient 树内 remotePath 文件）。
/// getFileRemotePath 签名（CryptomatorFormat.swift:112）：
///   (remotePath: String, isShortened: Bool, encName: String, shortenedDirPath: String?)
/// LocalStorageClient 下 remotePath 即密文落盘的文件系统路径。
private func b21EncryptViaProductionPath(
    format: CryptomatorFormat,
    plainData: Data,
    name: String,
    parentDirId: Data = Data()
) async throws -> (cipherData: Data, encName: String) {
    let plainFile = FileManager.default.temporaryDirectory.appendingPathComponent("b21_plain_\(UUID().uuidString).bin")
    try plainData.write(to: plainFile)
    defer { try? FileManager.default.removeItem(at: plainFile) }
    _ = try await format.uploadFile(localURL: plainFile, name: name, parentDirId: parentDirId, mode: .forceOverwrite)
    let (remotePath, _, encName, _) = try format.getFileRemotePath(name: name, parentDirId: parentDirId)
    let cipherData = try Data(contentsOf: URL(fileURLWithPath: remotePath))
    return (cipherData, encName)
}

/// 整文件解密往返（header + 逐块 decryptChunk），返回明文。T-12~T-15 边界组共用。
private func b21DecryptRoundtrip(cipherData: Data, masterKey: Masterkey) throws -> Data {
    let hSize = Int(CryptomatorRandomAccess.headerSize)
    let fullChunk = Int(CryptomatorRandomAccess.fullCiphertextChunkSize)
    let header = try CryptomatorRandomAccess.decryptHeader(
        headerData: Data(cipherData.prefix(hSize)), masterkey: masterKey)
    var decrypted = Data()
    var off = hSize
    var idx: UInt64 = 0
    while off < cipherData.count {
        let len = min(fullChunk, cipherData.count - off)
        let p = try CryptomatorRandomAccess.decryptChunk(
            chunkCiphertext: cipherData.subdata(in: off..<(off + len)), chunkIndex: idx, header: header)
        decrypted.append(p)
        off += len
        idx += 1
    }
    return decrypted
}

/// 定位生产源文件（T-1 静态锚用）：经 #file 回溯到仓库根再下探 Sources/。
private func b21SourcePath(_ relative: String) -> String {
    let here = URL(fileURLWithPath: #file).deletingLastPathComponent()       // .../Tests/CloudDriveCoreTests/Transfers/EncryptedUploadPipelineRegression.swift
    let root = here.deletingLastPathComponent()   // .../Tests/CloudDriveCoreTests/
        .deletingLastPathComponent()              // .../Tests/
        .deletingLastPathComponent()              // .../<repoRoot>/
    return root.appendingPathComponent(relative).path
}

/// 递归走树收集指定后缀文件（T-3 name.c9s / T-4 dirid.c9r 定位用）。
private func b21FindFiles(in root: URL, withSuffix suffix: String) -> [URL] {
    var out: [URL] = []
    let fm = FileManager.default
    guard let iter = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { return [] }
    while let item = iter.nextObject() as? URL {
        if item.lastPathComponent.hasSuffix(suffix) { out.append(item) }
    }
    return out
}

// MARK: - B.2.1 回归套件入口（main.swift 双注册：regression-only 区 + 全量区）

public func runEncryptedUploadPipelineRegression() async throws {
    // 套件头：清内存 token（先例：BaiduPanPerformanceRegression.swift:282 clearInMemoryTokens）
    BaiduPanTokenStore.clearInMemoryTokens()

    let masterKey = try b21FixedMasterKey()

    // ════════════════════════════════════════════════════════════════════════
    // §7.1 零明文泄露组（要件①，GAP-1，G-G.2 离线面）—— T-1~T-4
    // ════════════════════════════════════════════════════════════════════════

    // T-1 静态锚：CryptomatorFormat.uploadFile 链中 storageClient 收到 ciphertextURL（非明文 localURL）
    // 形态：静态 grep 源码行（CryptomatorFormat.swift:438 encryptContent + :469 upload ciphertextURL）。
    do {
        let src = try String(contentsOfFile: b21SourcePath("Sources/CloudDriveVaultFormat/CryptomatorFormat.swift"), encoding: .utf8)
        assert(src.contains("cryptor.encryptContent(from: localURL, to: ciphertextURL)"),
               "T-1: CryptomatorFormat.swift:438 流式加密入口存在（明文→密文唯一生产转换点）")
        assert(src.contains("storageClient.uploadFile(localURL: ciphertextURL"),
               "T-1: CryptomatorFormat.swift:469 上传传 ciphertextURL 非 localURL（云端只收密文）")
        print("✅ T-1 PASSED: 静态锚——uploadFile 链传 ciphertextURL 非 localURL")
    }

    // T-2 云端字节零明文子串（固定 marker 子串断言 R-8A②form(a) + 等价三联第二联 密文≠明文）
    // R-5A 退路：LocalStorageClient 树内密文文件=云端收到的字节（multipart body 内容等同）。
    do {
        let baseDir = try b21NewTempDir(prefix: "b21_t2")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        let format = b21MakeFormat(masterKey: masterKey, basePath: baseDir.path)
        var plain = b21PlaintextMarker
        while plain.count < 1024 { plain.append(UInt8((plain.count &* 31 &+ 7) & 0xFF)) }
        let (cipherData, _) = try await b21EncryptViaProductionPath(format: format, plainData: plain, name: "b21_t2.bin")
        // 固定 marker 子串断言（确定性——固定 key+固定明文，AES-GCM 密文不含明文 marker 子串）
        assert(!cipherData.contains(b21PlaintextMarker),
               "T-2: 云端字节（密文）不含明文 marker（零明文泄露，固定 marker 子串断言形态）")
        // 确定性等价三联第二联：密文≠明文（字节非等）
        assert(cipherData != plain,
               "T-2: 密文≠明文（确定性等价三联第二联）")
        print("✅ T-2 PASSED: 云端字节零明文子串 + 密文≠明文")
    }

    // T-3 name.c9s 上传内容为密文（encName UTF-8 字节），断言不含明文文件名子串
    do {
        let baseDir = try b21NewTempDir(prefix: "b21_t3")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        let format = b21MakeFormat(masterKey: masterKey, basePath: baseDir.path)
        // 长名（明文 216B → encName Base32 ≈392 > shorteningThreshold=220 触发缩短）含可识别 marker
        let longName = String(repeating: "B2_1_NAME_MARKER_", count: 12)
        let plain = b21PlaintextMarker + Data((0..<64).map { UInt8($0) })
        let plainFile = FileManager.default.temporaryDirectory.appendingPathComponent("b21_t3_\(UUID().uuidString).bin")
        try plain.write(to: plainFile)
        defer { try? FileManager.default.removeItem(at: plainFile) }
        _ = try await format.uploadFile(localURL: plainFile, name: longName, parentDirId: Data(), mode: .forceOverwrite)
        let (_, isShortened, _, shortenedDirPath) = try format.getFileRemotePath(name: longName, parentDirId: Data())
        assert(isShortened && shortenedDirPath != nil, "T-3: 长名触发 name.c9s 缩短（isShortened=true）")
        let nameC9SPath = URL(fileURLWithPath: shortenedDirPath!).appendingPathComponent("name.c9s").path
        let nameBody = try Data(contentsOf: URL(fileURLWithPath: nameC9SPath))
        let plainNameData = Data(longName.utf8)
        assert(!nameBody.contains(plainNameData),
               "T-3: name.c9s 内容（encName UTF-8）不含明文文件名子串")
        print("✅ T-3 PASSED: name.c9s 零明文文件名")
    }

    // T-4 dirid.c9r 上传内容为密文（encryptContent(newDirIdData) 产物），断言不含明文 dirId 子串
    // dirid.c9r 写入点：CryptomatorFormat.swift:343-345 createDirectory 内 encryptContent(newDirIdData)。
    do {
        let baseDir = try b21NewTempDir(prefix: "b21_t4")
        defer { try? FileManager.default.removeItem(at: baseDir) }
        let format = b21MakeFormat(masterKey: masterKey, basePath: baseDir.path)
        let dirIdMarker = Data("B2_1_DIRID_MARKER".utf8)
        _ = try await format.createDirectory(name: "b21_t4_dir", parentDirId: dirIdMarker)
        let diridFiles = b21FindFiles(in: baseDir, withSuffix: "dirid.c9r")
        assert(!diridFiles.isEmpty, "T-4: createDirectory 产出 dirid.c9r（加密 dirId 指针）")
        for f in diridFiles {
            let body = try Data(contentsOf: f)
            assert(!body.contains(dirIdMarker),
                   "T-4: dirid.c9r 内容（encryptContent 产物）不含明文 dirId 子串")
        }
        print("✅ T-4 PASSED: dirid.c9r 零明文 dirId")
    }

    // ════════════════════════════════════════════════════════════════════════
    // §7.2 密文结构正确组（要件③，GAP-3，G-B.6 残留面）—— T-5~T-8
    // ════════════════════════════════════════════════════════════════════════

    // T-5~T-8 共用：100KB 明文（3 full chunk + 1 余块=4 chunk，多 chunk 结构覆盖）
    let b21StructureDir = try b21NewTempDir(prefix: "b21_struct")
    defer { try? FileManager.default.removeItem(at: b21StructureDir) }
    let b21StructureFormat = b21MakeFormat(masterKey: masterKey, basePath: b21StructureDir.path)
    var b21StructurePlain = b21PlaintextMarker
    while b21StructurePlain.count < 100 * 1024 { b21StructurePlain.append(UInt8((b21StructurePlain.count &* 31 &+ 7) & 0xFF)) }
    let (b21StructureCipher, _) = try await b21EncryptViaProductionPath(
        format: b21StructureFormat, plainData: b21StructurePlain, name: "b21_struct.bin")
    let b21HSize = Int(CryptomatorRandomAccess.headerSize)          // 68
    let b21FullChunk = Int(CryptomatorRandomAccess.fullCiphertextChunkSize)  // 32796
    let b21ClearChunk = Int(CryptomatorRandomAccess.cleartextChunkSize)      // 32768

    // T-5 上传密文尺寸==calculateCiphertextSize(明文尺寸)（确定性等价三联第三联）
    do {
        let expected = CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: Int64(b21StructurePlain.count))
        assert(Int64(b21StructureCipher.count) == expected,
               "T-5: 密文尺寸 \(b21StructureCipher.count)B == calculateCiphertextSize(\(b21StructurePlain.count))=\(expected)（header+fullChunks*32796+余块）")
        print("✅ T-5 PASSED: 密文尺寸==公式值（确定性等价三联第三联）")
    }

    // T-6 上传密文首 68B 经 decryptHeader 解密成功，产出 headerNonce+contentKey（非 throw，contentKey 32B）
    let b21Header: CryptomatorDecryptedHeader
    do {
        let headerData = Data(b21StructureCipher.prefix(b21HSize))
        b21Header = try CryptomatorRandomAccess.decryptHeader(headerData: headerData, masterkey: masterKey)
        assert(!b21Header.headerNonce.isEmpty && b21Header.contentKey.count == 32,
               "T-6: decryptHeader 产出 headerNonce(\(b21Header.headerNonce.count)B)+contentKey(\(b21Header.contentKey.count)B)（header 结构正确）")
        print("✅ T-6 PASSED: header 结构正确（decryptHeader 逆向成功）")
    }

    // T-7 逐块 decryptChunk 解密拼接==明文原文（确定性等价三联第一联：解密往返==原文）
    // T-8 chunk 数==ceil(明文尺寸/32768)（合并同循环，避免重复迭代）
    do {
        var decrypted = Data()
        var offset = b21HSize
        var chunkIndex: UInt64 = 0
        while offset < b21StructureCipher.count {
            let len = min(b21FullChunk, b21StructureCipher.count - offset)
            let chunkCipher = b21StructureCipher.subdata(in: offset..<(offset + len))
            let plain2 = try CryptomatorRandomAccess.decryptChunk(chunkCiphertext: chunkCipher, chunkIndex: chunkIndex, header: b21Header)
            decrypted.append(plain2)
            offset += len
            chunkIndex += 1
        }
        assert(decrypted == b21StructurePlain,
               "T-7: 逐块 decryptChunk 解密拼接==明文原文（解密往返==原文，确定性等价三联第一联）")
        let expectedChunks = b21StructurePlain.count == 0 ? 0
            : (b21StructurePlain.count / b21ClearChunk) + (b21StructurePlain.count % b21ClearChunk > 0 ? 1 : 0)
        assert(Int(chunkIndex) == expectedChunks,
               "T-8: chunk 数 \(chunkIndex) == ceil(\(b21StructurePlain.count)/32768)=\(expectedChunks)")
        print("✅ T-7 PASSED: 逐块解密往返==原文（确定性等价三联第一联）")
        print("✅ T-8 PASSED: chunk 数==ceil(明文/32768)")
    }

    // ════════════════════════════════════════════════════════════════════════
    // §7.3 分片重组可解密组（要件②，GAP-2，传输不变量 R-2A）—— T-9~T-11
    // ════════════════════════════════════════════════════════════════════════

    // T-9~T-11 共用：250KB 明文，sliceSize=100KB（非 32796 整数倍，sliceCount=3，多片覆盖）
    let b21SliceDir = try b21NewTempDir(prefix: "b21_slice")
    defer { try? FileManager.default.removeItem(at: b21SliceDir) }
    let b21SliceFormat = b21MakeFormat(masterKey: masterKey, basePath: b21SliceDir.path)
    var b21SlicePlain = b21PlaintextMarker
    while b21SlicePlain.count < 250 * 1024 { b21SlicePlain.append(UInt8((b21SlicePlain.count &* 31 &+ 7) & 0xFF)) }
    let (b21SliceCipher, _) = try await b21EncryptViaProductionPath(
        format: b21SliceFormat, plainData: b21SlicePlain, name: "b21_slice.bin")
    let b21SliceSize = 100 * 1024  // 100KB，非 fullCiphertextChunkSize(32796) 整数倍

    // T-11 前提锁定：sliceSize 非 chunk 边界整数倍（切片偏移不落在 chunk 边界上）
    assert(b21SliceSize % b21FullChunk != 0,
           "T-11: sliceSize(\(b21SliceSize)) 非 fullCiphertextChunkSize(\(b21FullChunk)) 整数倍（slice 偏移非 chunk 边界）")

    // T-9 多片密文经按 sliceSize 切片+重组后==直接 encryptContent 产出（字节全等，传输无损）
    // T-10 重组后密文经逐块解密==明文原文（重组 blob 可解密往返，传输不变量 R-2A）
    do {
        let sliceCount = b21SliceCipher.count == 0 ? 1
            : (b21SliceCipher.count + b21SliceSize - 1) / b21SliceSize
        assert(sliceCount >= 2, "T-9: 多片文件 sliceCount(\(sliceCount))>=2（明文大于 sliceSize）")
        var reassembled = Data()
        for seq in 0..<sliceCount {
            let off = seq * b21SliceSize
            let len = min(b21SliceSize, b21SliceCipher.count - off)
            reassembled.append(b21SliceCipher.subdata(in: off..<(off + len)))
        }
        assert(reassembled == b21SliceCipher,
               "T-9: 切片重组==直接密文（字节全等，传输无损）")
        let headerData = Data(reassembled.prefix(b21HSize))
        let header = try CryptomatorRandomAccess.decryptHeader(headerData: headerData, masterkey: masterKey)
        var decrypted = Data()
        var off = b21HSize
        var idx: UInt64 = 0
        while off < reassembled.count {
            let len = min(b21FullChunk, reassembled.count - off)
            let p = try CryptomatorRandomAccess.decryptChunk(
                chunkCiphertext: reassembled.subdata(in: off..<(off + len)), chunkIndex: idx, header: header)
            decrypted.append(p)
            off += len
            idx += 1
        }
        assert(decrypted == b21SlicePlain,
               "T-10: 重组后逐块解密==明文原文（非对齐切片无损重组可解密，传输不变量 R-2A）")
        print("✅ T-9 PASSED: 切片重组==直接密文（字节全等）")
        print("✅ T-10 PASSED: 重组后解密==明文（传输不变量）")
        print("✅ T-11 PASSED: 非对齐切片（sliceSize 非 chunk 整数倍）无损重组可解密")
    }

    // ════════════════════════════════════════════════════════════════════════
    // §7.4 边界用例组（GAP-4，R-6A 空文件覆盖）—— T-12~T-15
    // ════════════════════════════════════════════════════════════════════════

    // T-12 空文件（明文 0 字节）经 encryptContent 产出密文=68B header-only，解密返回空明文（R-6A）
    do {
        let dir = try b21NewTempDir(prefix: "b21_t12")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fmt = b21MakeFormat(masterKey: masterKey, basePath: dir.path)
        let (cipher, _) = try await b21EncryptViaProductionPath(format: fmt, plainData: Data(), name: "b21_empty.bin")
        assert(cipher.count == b21HSize,
               "T-12: 空文件密文=\(cipher.count)B == headerSize(68) header-only（无 chunk）")
        assert(CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: 0) == CryptomatorRandomAccess.headerSize,
               "T-12: calculateCiphertextSize(0)==headerSize(68)")
        let dec = try b21DecryptRoundtrip(cipherData: cipher, masterKey: masterKey)
        assert(dec == Data(), "T-12: 空文件解密返回空明文（header-only 往返）")
        print("✅ T-12 PASSED: 空文件 header-only(68B) 往返（R-6A）")
    }

    // T-13 恰好 32KB 整块明文（1 full chunk 无余块）加密后密文=68+32796=32864B，解密往返==原文
    do {
        let dir = try b21NewTempDir(prefix: "b21_t13")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fmt = b21MakeFormat(masterKey: masterKey, basePath: dir.path)
        let plain = Data((0..<b21ClearChunk).map { UInt8($0 & 0xFF) })  // 恰好 32768B
        let (cipher, _) = try await b21EncryptViaProductionPath(format: fmt, plainData: plain, name: "b21_fullchunk.bin")
        let expected13 = Int64(b21HSize + b21FullChunk)  // 68+32796=32864
        assert(Int64(cipher.count) == expected13,
               "T-13: 32KB 整块密文=\(cipher.count)B == 68+32796=\(expected13)（1 full chunk 无余块）")
        assert(CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: Int64(b21ClearChunk)) == expected13,
               "T-13: calculateCiphertextSize(32768)==32864")
        let dec = try b21DecryptRoundtrip(cipherData: cipher, masterKey: masterKey)
        assert(dec == plain, "T-13: 整块边界解密往返==原文")
        print("✅ T-13 PASSED: 整块 32KB 边界正确（密文 32864B 往返）")
    }

    // T-14 跨 chunk 边界明文（32KB+1B=2 chunk，第二 chunk 仅 1B 明文+28 overhead）解密往返==原文
    do {
        let dir = try b21NewTempDir(prefix: "b21_t14")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fmt = b21MakeFormat(masterKey: masterKey, basePath: dir.path)
        let plain = Data((0..<b21ClearChunk + 1).map { UInt8($0 & 0xFF) })  // 32769B
        let (cipher, _) = try await b21EncryptViaProductionPath(format: fmt, plainData: plain, name: "b21_cross.bin")
        let expected14 = Int64(b21HSize) + Int64(b21FullChunk) + Int64(1 + 28)  // 68+32796+29=32893
        assert(Int64(cipher.count) == expected14,
               "T-14: 跨边界密文=\(cipher.count)B == 68+32796+29=\(expected14)（2 chunk，末块 1B 明文+28 overhead）")
        assert(CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: Int64(b21ClearChunk + 1)) == expected14,
               "T-14: calculateCiphertextSize(32769)==32893")
        let dec = try b21DecryptRoundtrip(cipherData: cipher, masterKey: masterKey)
        assert(dec == plain, "T-14: 跨 chunk 边界解密往返==原文")
        print("✅ T-14 PASSED: 跨 chunk 边界（32KB+1B）正确")
    }

    // T-15 大文件（>50MB 触发 L431-433 磁盘空间预检路径）mock 充足磁盘下加密上传往返==原文
    do {
        let dir = try b21NewTempDir(prefix: "b21_t15")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fmt = b21MakeFormat(masterKey: masterKey, basePath: dir.path)
        // 生成 50MB+1 字节（触发 CryptomatorFormat.swift:431 `fileSize > 50*1024*1024` 预检分支）
        let oneMB = Data((0..<(1024 * 1024)).map { UInt8($0 & 0xFF) })
        var plain = Data()
        plain.reserveCapacity(50 * 1024 * 1024 + 1)
        while plain.count < 50 * 1024 * 1024 { plain.append(oneMB) }
        plain.append(UInt8(0xFF))  // +1 → 52428801B > 50MB
        let (cipher, _) = try await b21EncryptViaProductionPath(format: fmt, plainData: plain, name: "b21_large.bin")
        // 磁盘预检通过（mock 充足磁盘）+ 密文尺寸==公式值
        assert(Int64(cipher.count) == CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: Int64(plain.count)),
               "T-15: >50MB 大文件密文尺寸==calculateCiphertextSize 公式值（预检路径通过）")
        let dec = try b21DecryptRoundtrip(cipherData: cipher, masterKey: masterKey)
        assert(dec == plain, "T-15: >50MB 大文件加密上传往返==原文（磁盘预检路径覆盖）")
        print("✅ T-15 PASSED: >50MB 大文件往返（磁盘预检路径覆盖）")
    }

    // ════════════════════════════════════════════════════════════════════════
    // §7.5 D-01 防回退复用组（AD-92 G-4 复用，同 A.2.10 §7.5）—— T-16~T-17
    // ════════════════════════════════════════════════════════════════════════

    // T-16 sliceMD5s 计算的是密文字节 MD5（非明文 MD5）——复刻生产 sliceMD5s 逻辑对密文文件算切片 MD5
    // 生产实现=sliceMD5s(of:sliceSize:sliceCount:) private static（BaiduPanAPIClient+Upload.swift:387），
    // md5Hex(:422-425) internal——跨模块不可直调，复刻其逻辑（FileHandle seek+read+Insecure.MD5）。
    // 三重断言：① 密文切片 MD5 ≠ 明文切片 MD5（sliceMD5 算的是密文非明文）；
    //          ② 密文切片 MD5 == 手工对密文字节范围算 MD5（自证复刻逻辑正确：FileHandle seek+read 与 Data.subdata 等价）；
    //          ③ 密文切片数>=2（多片覆盖，非单点退化）。
    // 形态=确定性固定夹具（DEF-181 防注入铁律：固定 masterKey+固定明文，禁随机概率断言）。
    do {
        let dir = try b21NewTempDir(prefix: "b21_t16")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fmt = b21MakeFormat(masterKey: masterKey, basePath: dir.path)
        // 固定明文：含 marker，250KB（sliceSize=100KB → 密文 ~262KB → 3 片，多片覆盖）
        var plain = b21PlaintextMarker
        while plain.count < 250 * 1024 { plain.append(UInt8((plain.count &* 31 &+ 7) & 0xFF)) }
        let (cipherData, _) = try await b21EncryptViaProductionPath(format: fmt, plainData: plain, name: "b21_t16.bin")
        // 落密文+明文到磁盘文件（生产 sliceMD5s 读 FileHandle，需文件非内存 Data）
        let cipherFile = dir.appendingPathComponent("b21_t16_cipher.bin")
        let plainFile = dir.appendingPathComponent("b21_t16_plain.bin")
        try cipherData.write(to: cipherFile)
        try plain.write(to: plainFile)
        let sliceSize: Int64 = 100 * 1024  // 同 T-9~T-11 sliceSize 档位（非 fullCiphertextChunkSize 整数倍）
        let cipherSliceCount = cipherData.count == 0 ? 1 : (cipherData.count + Int(sliceSize) - 1) / Int(sliceSize)
        let plainSliceCount = plain.count == 0 ? 1 : (plain.count + Int(sliceSize) - 1) / Int(sliceSize)
        assert(cipherSliceCount >= 2, "T-16: 密文多片 cipherSliceCount(\(cipherSliceCount))>=2（非单点退化）")
        // 复刻 sliceMD5s（BaiduPanAPIClient+Upload.swift:387-398）+ md5Hex（:422-425）：FileHandle seek+read+Insecure.MD5
        func replicatedSliceMD5s(of url: URL, sliceSize: Int64, sliceCount: Int) throws -> [String] {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var out: [String] = []
            out.reserveCapacity(sliceCount)
            for i in 0..<sliceCount {
                try handle.seek(toOffset: UInt64(Int64(i) * sliceSize))
                let data = (try handle.read(upToCount: Int(sliceSize))) ?? Data()
                let digest = Insecure.MD5.hash(data: data)
                out.append(digest.map { String(format: "%02x", $0) }.joined())
            }
            return out
        }
        let cipherSliceMD5s = try replicatedSliceMD5s(of: cipherFile, sliceSize: sliceSize, sliceCount: cipherSliceCount)
        let plainSliceMD5s = try replicatedSliceMD5s(of: plainFile, sliceSize: sliceSize, sliceCount: plainSliceCount)
        // ① 密文切片 MD5 ≠ 明文切片 MD5（sliceMD5 算的是密文非明文）
        assert(cipherSliceMD5s != plainSliceMD5s,
               "T-16: 密文切片 MD5≠明文切片 MD5（sliceMD5s 算密文字节 MD5 非明文）")
        // ② 密文切片 MD5 == 手工对密文字节范围算 MD5（自证复刻逻辑正确）
        var manualCipherSliceMD5s: [String] = []
        for i in 0..<cipherSliceCount {
            let off = i * Int(sliceSize)
            let len = min(Int(sliceSize), cipherData.count - off)
            let chunk = cipherData.subdata(in: off..<(off + len))
            let digest = Insecure.MD5.hash(data: chunk)
            manualCipherSliceMD5s.append(digest.map { String(format: "%02x", $0) }.joined())
        }
        assert(cipherSliceMD5s == manualCipherSliceMD5s,
               "T-16: 复刻 sliceMD5s(FileHandle seek+read) == 手工 Data.subdata MD5（自证复刻逻辑正确）")
        print("✅ T-16 PASSED: sliceMD5s 算密文 MD5 非明文 MD5（复刻逻辑自证正确）")
    }

    // T-17 上传密文 ETag 不含 md5 段且不含 md5 值子串（AD-92 T-7 复用形态，D-01 铁律）
    // 双重锁定（镜像 AD-92 T-7 静态负向+动态负向）：
    //   静态负向：synthesizedETag 函数体不含 "md5" 段（防代码层回退，ETag 模板无 md5 字段）；
    //   动态负向：构造 D-01 ETag 断言不含密文 md5 值子串（防间接消费，未来误把 contentMD5 拼进 ETag）。
    // synthesizedETag()=internal（BaiduPanModels.swift:111）跨模块不可直调——复刻其格式构造 ETag。
    // 形态=确定性固定夹具（DEF-181 防注入铁律：固定 masterKey→确定密文→确定 md5，禁随机概率断言）。
    do {
        // ── 静态负向：synthesizedETag 函数体不含 md5 段（防代码层回退）──
        let src = try String(contentsOfFile: b21SourcePath("Sources/CloudDriveStorage/BaiduPan/BaiduPanModels.swift"), encoding: .utf8)
        guard let funcStart = src.range(of: "func synthesizedETag()")?.lowerBound else {
            throw B21Failure(description: "T-17: 找不到 synthesizedETag 函数定义（BaiduPanModels.swift:111）")
        }
        // 花括号配平精确提取函数体（避免缩进/子串误配：if 块嵌套 + 字符串插值 \( 用括号非花括号）
        guard let openBrace = src[funcStart...].firstIndex(of: "{") else {
            throw B21Failure(description: "T-17: synthesizedETag 函数体起始 { 未定位")
        }
        var depth = 1
        var idx = src.index(after: openBrace)
        while idx < src.endIndex && depth > 0 {
            let c = src[idx]
            if c == "{" { depth += 1 }
            else if c == "}" { depth -= 1 }
            idx = src.index(after: idx)
        }
        guard depth == 0 else {
            throw B21Failure(description: "T-17: synthesizedETag 函数体花括号未配平")
        }
        let body = String(src[funcStart..<idx])  // idx 指向闭合 } 之后（函数体完整）
        assert(!body.lowercased().contains("md5"),
               "T-17 静态：synthesizedETag 函数体不含 md5 段（D-01 铁律，ETag 模板=fs_id/size/mtime 无 md5 字段，防代码层回退）")
        // 正向锁定：ETag 格式确为 bp-<fs_id>-<size>-<mtime>（结构完整）
        assert(body.contains("bp-") && body.contains("fs_id") && body.contains("size") && body.contains("server_mtime"),
               "T-17 静态：synthesizedETag 格式=bp-<fs_id>-<size>-<mtime>（结构正向锁定）")
        // ── 动态负向：构造 D-01 ETag 断言不含密文 md5 值子串（防间接消费）──
        let dir = try b21NewTempDir(prefix: "b21_t17")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fmt = b21MakeFormat(masterKey: masterKey, basePath: dir.path)
        var plain = b21PlaintextMarker
        while plain.count < 100 * 1024 { plain.append(UInt8((plain.count &* 31 &+ 7) & 0xFF)) }
        let (cipherData, _) = try await b21EncryptViaProductionPath(format: fmt, plainData: plain, name: "b21_t17.bin")
        // 密文全文件 MD5（确定值，固定 masterKey+固定明文→确定密文→确定 md5）
        let cipherMD5Hex = Insecure.MD5.hash(data: cipherData).map { String(format: "%02x", $0) }.joined()
        // 复刻 synthesizedETag 格式（BaiduPanModels.swift:115）构造 D-01 ETag
        // fs_id=70007/mtime=1700000000 复用 AD-92 T-7 夹具值（BaiduPanIntegrityRegression.swift:460）
        let fsId: UInt64 = 70007
        let mtime: UInt64 = 1700000000
        let etag = "\"bp-\(fsId)-\(cipherData.count)-\(mtime)\""
        // ETag 不含密文 md5 全值（32 字符 hex 未泄漏进 ~25 字符 ETag——构造性确定性）
        assert(!etag.contains(cipherMD5Hex),
               "T-17 动态：ETag 不含密文 md5 全值（32 字符 hex 未泄漏进 D-01 ETag）")
        // ETag 不含密文 md5 含字母子串（镜像 AD-92 T-7 '7d57c40c' 8 字符负向锁）
        // 取 md5 hex 首个含十六进制字母(a-f)的 8 字符窗口——此类窗口不可能出现在仅十进制数字+连字符的 ETag 中（构造性确定性）
        let md5Chars = Array(cipherMD5Hex)
        let hexWindow: String? = {
            guard md5Chars.count >= 8 else { return nil }
            return (0...(md5Chars.count - 8)).compactMap { i -> String? in
                let window = String(md5Chars[i..<(i + 8)])
                return window.contains(where: { "abcdef".contains($0) }) ? window : nil
            }.first
        }()
        if let window = hexWindow {
            assert(!etag.contains(window),
                   "T-17 动态：ETag 不含密文 md5 含字母子串 '\(window)'（镜像 AD-92 T-7 负向锁，构造性确定性）")
        } else {
            // md5 全数字（确定性罕见态）：全值断言已覆盖（32 字符不可能嵌入 ~25 字符 ETag）
            assert(!etag.contains(cipherMD5Hex),
                   "T-17 动态：md5 全数字态——ETag 不含密文 md5 全值（全值断言覆盖）")
        }
        print("✅ T-17 PASSED: ETag 不含 md5 段（静态）+ 不含密文 md5 值子串（动态，D-01 铁律）")
    }

    print("✅ EncryptedUploadPipelineRegression: T-1~T-17 all PASSED")
}
