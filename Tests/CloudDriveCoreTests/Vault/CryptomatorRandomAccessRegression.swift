//
//  CryptomatorRandomAccessRegression.swift
//  CloudDriveTestsRunner
//
//  32KB 分块随机解密与 Range 局部读取完整回归测试套件
//

import Foundation
import CryptoKit
import CryptomatorCryptoLib
import CloudDriveContracts
import CloudDriveCore
import CloudDriveCrypto
import CloudDriveStorage
import CloudDriveVaultFormat

func runCryptomatorRandomAccessRegressionTests() async throws {
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🧪 Running Cryptomator Random-Access & Partial Range Regressions")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    
    var passed = 0
    var failed = 0
    
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ PASS: \(name)")
            passed += 1
        } else {
            print("  ❌ FAIL: \(name)")
            failed += 1
        }
    }
    
    // 1. 测试基础分块计算数学
    do {
        print("\n--- 1. Testing Chunk Math Calculations ---")
        let range1 = CryptomatorRandomAccess.chunkRange(forCleartextRange: 0...10)
        assert(range1.startChunk == 0 && range1.endChunk == 0, "Range 0...10 belongs to chunk (0, 0)")
        
        let rangeCross = CryptomatorRandomAccess.chunkRange(forCleartextRange: 32760...32780)
        assert(rangeCross.startChunk == 0 && rangeCross.endChunk == 1, "Boundary range 32760...32780 crosses chunk (0, 1)")
        
        let rangeFar = CryptomatorRandomAccess.chunkRange(forCleartextRange: 70000...100000)
        assert(rangeFar.startChunk == 2 && rangeFar.endChunk == 3, "Range 70000...100000 belongs to chunk (2, 3)")
        
        let cipherRange0 = CryptomatorRandomAccess.ciphertextRange(forChunkIndex: 0)
        assert(cipherRange0.lowerBound == 68 && cipherRange0.upperBound == 68 + 32796 - 1, "Ciphertext range for chunk 0 starts at 68 with length 32796")
        
        let cipherRange1 = CryptomatorRandomAccess.ciphertextRange(forChunkIndex: 1)
        assert(cipherRange1.lowerBound == 68 + 32796, "Ciphertext range for chunk 1 starts at 68 + 32796")
    }
    
    // 2. 测试 32KB 分块随机解密 (Header + Chunk Decryption)
    do {
        print("\n--- 2. Testing 32KB Block Decryption Integrity ---")
        let encryption = VFSEncryption()
        let (masterKey, _) = try encryption.generateMasterKey()
        
        // 创建 100,000 字节的结构化测试明文（跨 4 个 32KB 分块）
        var originalData = Data()
        for i in 0..<100_000 {
            originalData.append(UInt8(i % 251))
        }
        
        // 使用官方标准 Cryptor 加密
        let tempClearURL = FileManager.default.temporaryDirectory.appendingPathComponent("ra_clear_\(UUID().uuidString)")
        let tempCipherURL = FileManager.default.temporaryDirectory.appendingPathComponent("ra_cipher_\(UUID().uuidString)")
        defer {
            try? FileManager.default.removeItem(at: tempClearURL)
            try? FileManager.default.removeItem(at: tempCipherURL)
        }
        try originalData.write(to: tempClearURL)
        try await encryption.encryptFile(from: tempClearURL, to: tempCipherURL, key: masterKey)
        
        let ciphertextData = try Data(contentsOf: tempCipherURL)
        assert(ciphertextData.count > 100_000, "Ciphertext file generated with proper overhead")
        
        // 验证文件头解密
        let headerData = ciphertextData.prefix(68)
        let decryptedHeader = try CryptomatorRandomAccess.decryptHeader(headerData: headerData, masterkey: masterKey)
        assert(decryptedHeader.headerNonce.count == 12, "Decrypted header nonce length is 12 bytes")
        assert(decryptedHeader.contentKey.count == 32, "Decrypted content key length is 32 bytes")
        
        // 解密 Chunk 0 并比对明文
        let chunk0Cipher = ciphertextData.subdata(in: 68..<(68 + 32796))
        let chunk0Clear = try CryptomatorRandomAccess.decryptChunk(chunkCiphertext: chunk0Cipher, chunkIndex: 0, header: decryptedHeader)
        assert(chunk0Clear == originalData.subdata(in: 0..<32768), "Chunk 0 decrypted plaintext matches original bytes exactly")
        
        // 解密 Chunk 1 并比对明文
        let chunk1Cipher = ciphertextData.subdata(in: (68 + 32796)..<(68 + 2 * 32796))
        let chunk1Clear = try CryptomatorRandomAccess.decryptChunk(chunkCiphertext: chunk1Cipher, chunkIndex: 1, header: decryptedHeader)
        assert(chunk1Clear == originalData.subdata(in: 32768..<65536), "Chunk 1 decrypted plaintext matches original bytes exactly")
        
        // 解密 Chunk 3（末尾非完整块）
        let chunk3Start = 68 + 3 * 32796
        let chunk3Cipher = ciphertextData.subdata(in: chunk3Start..<ciphertextData.count)
        let chunk3Clear = try CryptomatorRandomAccess.decryptChunk(chunkCiphertext: chunk3Cipher, chunkIndex: 3, header: decryptedHeader)
        assert(chunk3Clear == originalData.subdata(in: 98304..<100_000), "Chunk 3 (trailing partial chunk) decrypted plaintext matches exactly")
    }
    
    // 3. 测试 CryptomatorFormat.readCleartextRange 端到端局部读取
    do {
        print("\n--- 3. Testing CryptomatorFormat.readCleartextRange ---")
        let encryption = VFSEncryption()
        let (masterKey, _) = try encryption.generateMasterKey()
        
        var originalData = Data()
        for i in 0..<120_000 {
            originalData.append(UInt8((i * 7 + 13) % 256))
        }
        
        let tempStorageDir = FileManager.default.temporaryDirectory.appendingPathComponent("storage_ra_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempStorageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempStorageDir) }
        
        let localClient = LocalStorageClient()
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: localClient, basePath: tempStorageDir.path)
        
        // 创建明文源并加密到存储目录
        let sourcePlainURL = tempStorageDir.appendingPathComponent("source.bin")
        let remoteCipherURL = tempStorageDir.appendingPathComponent("encrypted.c9r")
        try originalData.write(to: sourcePlainURL)
        try await encryption.encryptFile(from: sourcePlainURL, to: remoteCipherURL, key: masterKey)
        
        // 场景 A: 读取头部前 20 字节
        let headBytes = try await format.readCleartextRange(remotePath: remoteCipherURL.path, cleartextRange: 0...19)
        assert(headBytes == originalData.subdata(in: 0..<20), "Read range 0...19 matches original start")
        
        // 场景 B: 读取单分块内部片段 (1024...2048)
        let midBytes = try await format.readCleartextRange(remotePath: remoteCipherURL.path, cleartextRange: 1024...2048)
        assert(midBytes == originalData.subdata(in: 1024..<2049), "Read range 1024...2048 within chunk 0 matches")
        
        // 场景 C: 跨分块边界读取 (32750...32800, 跨越 Chunk 0 与 Chunk 1)
        let crossBytes = try await format.readCleartextRange(remotePath: remoteCipherURL.path, cleartextRange: 32750...32800)
        assert(crossBytes == originalData.subdata(in: 32750..<32801), "Read range crossing chunk boundary 32750...32800 matches seamlessly")
        
        // 场景 D: 大范围多块跨越读取 (30000...70000, 跨越 Chunk 0, 1, 2)
        let multiChunkBytes = try await format.readCleartextRange(remotePath: remoteCipherURL.path, cleartextRange: 30000...70000)
        assert(multiChunkBytes == originalData.subdata(in: 30000..<70001), "Read range crossing multiple chunks 30000...70000 matches all bytes")
        
        // 场景 E: 文件末尾精确读取 (119900...119999)
        let tailBytes = try await format.readCleartextRange(remotePath: remoteCipherURL.path, cleartextRange: 119900...119999)
        assert(tailBytes == originalData.subdata(in: 119900..<120000), "Read tail range 119900...119999 matches trailing bytes")
    }
    
    // 4. 测试 StorageClient.downloadRange
    do {
        print("\n--- 4. Testing StorageClient.downloadRange ---")
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("storage_range_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        
        let client = LocalStorageClient()
        let sampleFile = tempDir.appendingPathComponent("sample.txt")
        let sampleContent = "0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz"
        try sampleContent.write(to: sampleFile, atomically: true, encoding: .utf8)
        
        let slice = try await client.downloadRange(path: sampleFile.path, range: 10...35)
        let sliceString = String(data: slice, encoding: .utf8)
        assert(sliceString == "ABCDEFGHIJKLMNOPQRSTUVWXYZ", "downloadRange extracted exact byte slice 10...35")
    }

    // ── §6 REQ001-B.2.2 随机访问解密在 Range 下载的应用（T-1~T-28）──
    // AD-59 方案 A：生产代码零改动，纯测试覆盖加固。既有节 1-4 全保留。
    // T-18 标记可选（headerCache TRUE 分支需 requiresETagForUpdate=true/WebDAV，B.2.2 范围=BaiduPan else 分支，N/A 跳过）。
    // T-24/T-25 由 test.sh 全量出口观测（非套件内 assert）。

    // §6.4 T-23：既有节 1-4 仍 PASS（执行至本处 failed==0 即无累积失败）
    assert(failed == 0, "T-23: existing sections 1-4 still PASS (no failures accumulated before §6)")

    // §6.1 算法层断言（CryptomatorRandomAccess 本体，T-1~T-10）
    do {
        print("\n--- 6.1 REQ001-B.2.2 Algorithm Layer (CryptomatorRandomAccess) T-1~T-10 ---")

        // T-1~T-3: chunkRange 大规模 + 边界 ±1（chunkRange 取 ClosedRange<Int64>）
        let r1 = CryptomatorRandomAccess.chunkRange(forCleartextRange: 0...32767)
        assert(r1.startChunk == 0 && r1.endChunk == 0, "T-1: chunkRange(0...32767) == (0,0) — full chunk 0")
        let r2 = CryptomatorRandomAccess.chunkRange(forCleartextRange: 32767...32769)
        assert(r2.startChunk == 0 && r2.endChunk == 1, "T-2: chunkRange(32767...32769) == (0,1) — boundary ±1 cross chunk 0/1")
        let r3 = CryptomatorRandomAccess.chunkRange(forCleartextRange: 1048576...1048577)
        assert(r3.startChunk == 32 && r3.endChunk == 32, "T-3: chunkRange(1048576...1048577) == (32,32) — ≥32 chunk large scale")

        // T-4: ciphertextRange(forChunkIndex: 32) lowerBound == 68 + 32*32796
        // D-1 偏差：分析 §6.1 T-4 期望 1049480 系算术误差（32*32796=1049472，+68=1049540）。实测=1049540。
        let cr32 = CryptomatorRandomAccess.ciphertextRange(forChunkIndex: 32)
        assert(cr32.lowerBound == 68 + 32 * 32796, "T-4: ciphertextRange(chunk 32).lowerBound == 68+32*32796 == 1049540 (got \(cr32.lowerBound)) [D-1: 分析期望 1049480 系算术误差]")

        // T-5~T-7: calculateCiphertextSize
        assert(CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: 0) == 68, "T-5: calculateCiphertextSize(0) == 68 (header only)")
        assert(CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: 32768) == 32864, "T-6: calculateCiphertextSize(32768) == 32864 (exactly 1 full chunk: 68+32796)")
        // D-2 偏差：分析 §6.1 T-7 期望 65661 系公式误用（误以全明文 32769 作 partial 明文）。
        //   正确分解：32769 = 1 full chunk(32768) + 1-byte partial；remainder=1（非 32769）。
        //   密文 = header(68) + fullChunk(32796) + partial(1+28=29) = 32893。
        assert(CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: 32769) == 32893, "T-7: calculateCiphertextSize(32769) == 32893 (1 full + 1-byte partial: 68+32796+29) [D-2: 分析期望 65661 系公式误用，实测 32893]")

        // T-8~T-10: 负向断言（需合法 header：加密空文件取 68 字节 header）
        let encryption = VFSEncryption()
        let (masterKey, _) = try encryption.generateMasterKey()
        let emptyPlain = FileManager.default.temporaryDirectory.appendingPathComponent("b22_empty_\(UUID().uuidString)")
        let emptyCipher = FileManager.default.temporaryDirectory.appendingPathComponent("b22_empty_c_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: emptyPlain); try? FileManager.default.removeItem(at: emptyCipher) }
        try Data().write(to: emptyPlain)
        try await encryption.encryptFile(from: emptyPlain, to: emptyCipher, key: masterKey)
        let cipherData = try Data(contentsOf: emptyCipher)
        let header = try CryptomatorRandomAccess.decryptHeader(headerData: cipherData.prefix(68), masterkey: masterKey)

        // T-8: decryptChunk(<11 字节>) throw（< nonceSize+tagSize=28）
        do {
            _ = try CryptomatorRandomAccess.decryptChunk(chunkCiphertext: Data(repeating: 0, count: 11), chunkIndex: 0, header: header)
            assert(false, "T-8: decryptChunk(11 bytes) should throw (< 28) but did not")
        } catch {
            assert(error is CryptoError, "T-8: decryptChunk(11 bytes) throws CryptoError.invalidParameter (< nonceSize+tagSize=28, got \(type(of: error)))")
        }

        // T-9: decryptChunk(<28 字节 nonce+tag 无明文>) 返回空 Data
        //   构造合法最小 chunk：用 contentKey + AD(chunkIndex BE + headerNonce) 加密空明文 → combined=nonce(12)+tag(16)=28B
        var chunkNumBE = UInt64(0).bigEndian
        var ad = withUnsafeBytes(of: &chunkNumBE) { Data($0) }
        ad.append(header.headerNonce)
        var t9Ok = false
        do {
            let sealed = try AES.GCM.seal(Data(), using: SymmetricKey(data: header.contentKey), authenticating: ad)
            let minChunk = sealed.combined ?? Data()
            let t9Plain = try CryptomatorRandomAccess.decryptChunk(chunkCiphertext: minChunk, chunkIndex: 0, header: header)
            t9Ok = t9Plain.isEmpty
        } catch { t9Ok = false }
        assert(t9Ok, "T-9: decryptChunk(28-byte nonce+tag, 0 plaintext) returns empty Data (minimal legal chunk)")

        // T-10: decryptHeader(<67 字节>) throw（< headerSize=68）
        do {
            _ = try CryptomatorRandomAccess.decryptHeader(headerData: Data(repeating: 0, count: 67), masterkey: masterKey)
            assert(false, "T-10: decryptHeader(67 bytes) should throw (< 68) but did not")
        } catch {
            assert(error is CryptoError, "T-10: decryptHeader(67 bytes) throws CryptoError.invalidParameter (< headerSize=68, got \(type(of: error)))")
        }
    }

    // §6.2 readCleartextRange 端到端断言（Local 后端，T-11~T-17）
    do {
        print("\n--- 6.2 REQ001-B.2.2 readCleartextRange End-to-End (Local backend) T-11~T-17 ---")
        let encryption = VFSEncryption()
        let (masterKey, _) = try encryption.generateMasterKey()

        // 1MB 确定性明文 byte[i] = i % 251
        var plain1mb = Data()
        plain1mb.reserveCapacity(1_048_576)
        for i in 0..<1_048_576 { plain1mb.append(UInt8(i % 251)) }

        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("b22_ra_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }

        let localClient = LocalStorageClient()
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: localClient, basePath: tempDir.path)

        let sourceURL = tempDir.appendingPathComponent("source_1mb.bin")
        let cipherURL = tempDir.appendingPathComponent("encrypted_1mb.c9r")
        try plain1mb.write(to: sourceURL)
        try await encryption.encryptFile(from: sourceURL, to: cipherURL, key: masterKey)

        // T-11: readCleartextRange(0...1048575) 全量 1MB 逐字节匹配
        let full = try await format.readCleartextRange(remotePath: cipherURL.path, cleartextRange: 0...1048575)
        assert(full == plain1mb, "T-11: readCleartextRange(0...1048575) returns full 1048576 bytes byte-matching")

        // T-12: readCleartextRange(32767...32769) 跨 chunk 0/1 边界 ±1，3 字节
        let cross = try await format.readCleartextRange(remotePath: cipherURL.path, cleartextRange: 32767...32769)
        assert(cross == plain1mb.subdata(in: 32767..<32770), "T-12: readCleartextRange(32767...32769) returns 3 bytes matching chunk boundary ±1")

        // T-13: readCleartextRange(1048576...1048576) 越界（upperBound==文件大小）→ 空 Data（R-3 A）
        //   readSnapshotRange: offset=68+32*32796==ciphertextSize → break → 空 Data
        let oob = try await format.readCleartextRange(remotePath: cipherURL.path, cleartextRange: 1048576...1048576)
        assert(oob.isEmpty, "T-13: readCleartextRange(1048576...1048576) out-of-bounds returns empty Data (R-3 A: offset==ciphertextSize→break)")

        // T-14: readCleartextRange(0...16MB) 超 16MB 限制 throw notSupported（L538）
        do {
            _ = try await format.readCleartextRange(remotePath: cipherURL.path, cleartextRange: Int64(0)...Int64(16 * 1024 * 1024))
            assert(false, "T-14: readCleartextRange(0...16MB) should throw notSupported but did not")
        } catch let storageErr as StorageError {
            if case .notSupported = storageErr {
                assert(true, "T-14: readCleartextRange(0...16MB) throws notSupported (16MB protection L538)")
            } else {
                assert(false, "T-14: readCleartextRange(0...16MB) should throw .notSupported, got \(storageErr)")
            }
        } catch {
            assert(false, "T-14: readCleartextRange(0...16MB) should throw StorageError.notSupported, got \(error)")
        }

        // T-15: readCleartextRange(0...(Int64.max/2)) 溢出保护 throw notSupported（L537）
        do {
            _ = try await format.readCleartextRange(remotePath: cipherURL.path, cleartextRange: Int64(0)...(Int64.max / 2))
            assert(false, "T-15: readCleartextRange(0...(Int64.max/2)) should throw notSupported but did not")
        } catch let storageErr as StorageError {
            if case .notSupported = storageErr {
                assert(true, "T-15: readCleartextRange(0...(Int64.max/2)) throws notSupported (overflow protection L537)")
            } else {
                assert(false, "T-15: readCleartextRange(0...(Int64.max/2)) should throw .notSupported, got \(storageErr)")
            }
        } catch {
            assert(false, "T-15: readCleartextRange(0...(Int64.max/2)) should throw StorageError.notSupported, got \(error)")
        }

        // T-16: 空文件 readCleartextRange(0...0) → 空 Data（R-4 A：合法 Cryptomator，仅 68 字节 header）
        let emptyPlainURL = tempDir.appendingPathComponent("empty.bin")
        let emptyCipherURL = tempDir.appendingPathComponent("empty.c9r")
        try Data().write(to: emptyPlainURL)
        try await encryption.encryptFile(from: emptyPlainURL, to: emptyCipherURL, key: masterKey)
        let emptyRead = try await format.readCleartextRange(remotePath: emptyCipherURL.path, cleartextRange: 0...0)
        assert(emptyRead.isEmpty, "T-16: empty file readCleartextRange(0...0) returns empty Data (R-4 A: offset==ciphertextSize→break)")

        // T-17: 50000 字节明文（1 full chunk + 17232 partial）readCleartextRange(40000...49999) 10000 字节匹配
        var plain50k = Data()
        plain50k.reserveCapacity(50_000)
        for i in 0..<50_000 { plain50k.append(UInt8((i * 7 + 13) % 251)) }
        let p50Source = tempDir.appendingPathComponent("source_50k.bin")
        let p50Cipher = tempDir.appendingPathComponent("enc_50k.c9r")
        try plain50k.write(to: p50Source)
        try await encryption.encryptFile(from: p50Source, to: p50Cipher, key: masterKey)
        let tail = try await format.readCleartextRange(remotePath: p50Cipher.path, cleartextRange: 40000...49999)
        assert(tail == plain50k.subdata(in: 40000..<50000), "T-17: 50000-byte file readCleartextRange(40000...49999) returns 10000 bytes matching trailing partial chunk")
    }

    // §6.3 BaiduPan 后端端到端断言（T-19~T-22，复用 A.2.2 MockBaiduPanURLProtocol）
    do {
        print("\n--- 6.3 REQ001-B.2.2 BaiduPan Backend End-to-End (Mock) T-19~T-22 ---")
        BaiduPanTokenStore.clearInMemoryTokens()

        let encryption = VFSEncryption()
        let (masterKey, _) = try encryption.generateMasterKey()

        // 1MB 确定性明文 + 加密（mock 全量返回此密文 blob）
        var plain1mb = Data()
        plain1mb.reserveCapacity(1_048_576)
        for i in 0..<1_048_576 { plain1mb.append(UInt8(i % 251)) }
        let srcURL = FileManager.default.temporaryDirectory.appendingPathComponent("b22_bp_src_\(UUID().uuidString)")
        let cipherFileURL = FileManager.default.temporaryDirectory.appendingPathComponent("b22_bp_cipher_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: srcURL); try? FileManager.default.removeItem(at: cipherFileURL) }
        try plain1mb.write(to: srcURL)
        try await encryption.encryptFile(from: srcURL, to: cipherFileURL, key: masterKey)
        let encryptedBytes = try Data(contentsOf: cipherFileURL)

        // mock session（AD-29 R-2：makeMockSession 文件私有，套件内就地构造）
        let mockConfig = URLSessionConfiguration.ephemeral
        mockConfig.protocolClasses = [MockBaiduPanURLProtocol.self]
        let mockSession = URLSession(configuration: mockConfig)

        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("b22_bp_\(UUID().uuidString).db")
        defer {
            try? FileManager.default.removeItem(at: tempDB)
            try? FileManager.default.removeItem(at: tempDB.appendingPathExtension("wal"))
            try? FileManager.default.removeItem(at: tempDB.appendingPathExtension("shm"))
        }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        try store.saveAuthorized(vaultID: "b22_vault", appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        let dlinkMarker = "https://d.pcs.baidu.com/file/b22_full_1mb"
        var fullDownloadCount = 0   // dlink GET 无 Range（downloadFile 全量下载）
        var rangeDownloadCount = 0  // dlink GET 带 Range（downloadRange）

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // DEF-071：meta() stage 1（search）+ stage 2 listDirectory(父=root) 现透传；补空命中落 stage 3（method=meta&dlink=1 既有 handler）。
            if url.contains("method=search") || url.contains("method=list") {
                let json = "{\"errno\": 0, \"list\": []}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            // meta with dlink=1 → 返回 dlink（resolveDlink 首次调用，后续走 tokenStore 缓存）
            if url.contains("method=meta") && url.contains("dlink=1") {
                let json = """
                {"errno": 0, "list": [{"fs_id": 7788, "path": "/apps/CloudDrive/b22_1mb.bin", "server_filename": "b22_1mb.bin", "size": \(encryptedBytes.count), "isdir": 0, "dlink": "\(dlinkMarker)"}]}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            // dlink GET → 返回完整密文 blob（全量下载，N-08 语义）
            if url.contains("b22_full_1mb") {
                if request.value(forHTTPHeaderField: "Range") != nil { rangeDownloadCount += 1 }
                else { fullDownloadCount += 1 }
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, encryptedBytes)
            }
            // 其余（search/list/meta without dlink=1，含 currentETag 兜底）→ 404（currentETag 用 try? 容错返回 nil）
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let config = BaiduPanStorageConfig(appID: "app_1", appKey: "key_1", clientSecret: "secret_1", appFolderName: "CloudDrive")
        let baiduClient = BaiduPanStorageClient(config: config, vaultID: "b22_vault", session: mockSession, tokenStore: store)
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: baiduClient, basePath: FileManager.default.temporaryDirectory.path)

        // T-19: readCleartextRange(0...999) 1000 字节匹配
        let head = try await format.readCleartextRange(remotePath: "/b22_1mb.bin", cleartextRange: 0...999)
        assert(head == plain1mb.subdata(in: 0..<1000), "T-19: BaiduPan readCleartextRange(0...999) returns 1000 bytes matching")

        // T-20: readCleartextRange(32767...32769) 跨 chunk 边界 ±1，3 字节
        let cross = try await format.readCleartextRange(remotePath: "/b22_1mb.bin", cleartextRange: 32767...32769)
        assert(cross == plain1mb.subdata(in: 32767..<32770), "T-20: BaiduPan readCleartextRange(32767...32769) returns 3 bytes matching chunk boundary")

        // T-21: spy 单次 readCleartextRange 触发 downloadFile==1 且 downloadRange==0（N-08 全量下载语义）
        fullDownloadCount = 0; rangeDownloadCount = 0
        _ = try await format.readCleartextRange(remotePath: "/b22_1mb.bin", cleartextRange: 0...99)
        assert(fullDownloadCount == 1 && rangeDownloadCount == 0, "T-21: single readCleartextRange triggers 1 full download (downloadFile) + 0 range downloads (N-08 full-download semantics, got full=\(fullDownloadCount) range=\(rangeDownloadCount))")

        // T-22: 多次调用 downloadFile 计数==调用次数（else 分支无 headerCache，每次重新全量下载）
        fullDownloadCount = 0; rangeDownloadCount = 0
        let callCount = 3
        for _ in 0..<callCount {
            _ = try await format.readCleartextRange(remotePath: "/b22_1mb.bin", cleartextRange: 0...9)
        }
        assert(fullDownloadCount == callCount, "T-22: \(callCount) readCleartextRange calls trigger \(callCount) full downloads (else branch no headerCache, got \(fullDownloadCount))")
    }

    // §6.5 静态 grep 断言（T-26~T-28，防重复定义/分支前提回归）
    do {
        print("\n--- 6.5 REQ001-B.2.2 Static Grep Guards T-26~T-28 ---")
        let testsDir = "Tests/CloudDriveCoreTests/Vault/CryptomatorRandomAccessRegression.swift"
        let cryptomatorFormatPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveVaultFormat/CryptomatorFormat.swift")
        let baiduPanStorageClientPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanStorageClient.swift")

        // T-26: func readCleartextRange 唯一定义（grep -c 语义=行计数）
        do {
            guard let src = try? String(contentsOfFile: cryptomatorFormatPath, encoding: .utf8) else { throw NSError(domain: "CryptomatorRandomAccessRegression", code: 1, userInfo: nil) }  // DEF-154
            let count = src.components(separatedBy: "\n").filter { $0.contains("func readCleartextRange") }.count
            assert(count == 1, "T-26: CryptomatorFormat.swift has exactly 1 'func readCleartextRange' definition (got \(count))")
        }

        // T-27: func readSnapshotRange 唯一定义
        do {
            guard let src = try? String(contentsOfFile: cryptomatorFormatPath, encoding: .utf8) else { throw NSError(domain: "CryptomatorRandomAccessRegression", code: 1, userInfo: nil) }  // DEF-154
            let count = src.components(separatedBy: "\n").filter { $0.contains("func readSnapshotRange") }.count
            assert(count == 1, "T-27: CryptomatorFormat.swift has exactly 1 'func readSnapshotRange' definition (got \(count))")
        }

        // T-28: BaiduPanStorageClient requiresETagForUpdate 命中 false（BaiduPan 走 else 分支前提）
        do {
            guard let src = try? String(contentsOfFile: baiduPanStorageClientPath, encoding: .utf8) else { throw NSError(domain: "CryptomatorRandomAccessRegression", code: 1, userInfo: nil) }  // DEF-154
            let reqLine = src.components(separatedBy: "\n").first(where: { $0.contains("requiresETagForUpdate") })
            assert(reqLine != nil && reqLine!.contains("false"), "T-28: BaiduPanStorageClient requiresETagForUpdate == false (BaiduPan walks else branch, got \(reqLine ?? "nil"))")
        }
    }

    // §6.4 T-24/T-25：test.sh 全量出口观测（非套件内 assert）
    // T-24: test.sh exit==0（本套件完工后由全量回归出口体现）
    // T-25: BaiduPanDownloadRangeRegression（A.2.2 套件）仍 PASS（BaiduPan 传输层不回归）

    // ── §7 REQ001-C.3.3 部分读取（PartialContentFetching）FP 层证据补强（T-1~T-16）──
    // G-E.1 已 ✅（口径① 已缓存态随机访问）。本节=FP 层验证硬化补证据，不重复翻转（AD-31）。
    // 缓存=明文（CryptomatorFormat.downloadFile L540 decryptContent 解密后落盘）→
    //   FP fetchPartialContents 已缓存分叉（L61-63 reader.seek/read）= 明文字节直拷，无逐块解密。
    // chunk 边界对齐属 format 层（B.2.2 T-1~T-28=42 断言已证，本节交叉引用 T-17 不重测）。
    // 夹具三铁律（教训 #60）：c33_ 键空间前缀 + 用例专属临时文件名 + 独立临时目录。
    do {
        print("\n--- 7. REQ001-C.3.3 Partial-Content Fetching (FP-layer evidence) T-1~T-16 ---")

        // ── §7.1 AlignedReadRange partial-read 算术边界（contracts 层纯函数，T-1~T-5）──
        // 算术按 AlignedReadRange.swift L10-22 公式实测记录（learnings #52：禁静默迁就字面）。

        // T-1: calculate(32760, 30, align=4096, size=100000)
        //   start=min((32760/4096)*4096, 100000)=min(28672,100000)=28672
        //   boundedEnd=32790; remainder=22; addition=4074; rounded=36864; end=min(36864,100000)=36864
        let t1 = try AlignedReadRange.calculate(location: 32760, length: 30, alignment: 4096, fileSize: 100000)
        assert(t1.start == (32760 / 4096) * 4096 && t1.start == 28672 && t1.end == 36864 && t1.end <= 100000 && t1.length == 8192 && t1.length > 0, "T-1: AlignedReadRange(32760,30,align=4096,size=100000) → start=28672 end=36864 length=8192 (got start=\(t1.start) end=\(t1.end) length=\(t1.length))")

        // T-2: calculate(32767, 2, align=32768, size=100000)（Cryptomator chunk 对齐模拟）
        //   start=min((32767/32768)*32768,100000)=0；boundedEnd=32769; remainder=1; addition=32767; rounded=65536; end=65536
        let t2 = try AlignedReadRange.calculate(location: 32767, length: 2, alignment: 32768, fileSize: 100000)
        assert(t2.start == 0 && t2.end == 65536 && t2.length == 65536, "T-2: AlignedReadRange(32767,2,align=32768,size=100000) → start=0 end=65536 (covers chunk 0/1 boundary, got start=\(t2.start) end=\(t2.end) length=\(t2.length))")

        // T-3: calculate(200000, 100, align=4096, size=100000)（越界钳到文件尾）
        //   start=min(196608,100000)=100000；boundedEnd=100000; end=100000 → length=0
        let t3 = try AlignedReadRange.calculate(location: 200000, length: 100, alignment: 4096, fileSize: 100000)
        assert(t3.start == 100000 && t3.length == 0, "T-3: AlignedReadRange(200000,100,align=4096,size=100000) out-of-bounds → start=100000 length=0 (clamped to size, got start=\(t3.start) length=\(t3.length))")

        // T-4: calculate(5000, 0, align=4096, size=100000)（length=0 提前返回 L16）
        //   start=min(4096,100000)=4096；length==0 → return (4096,4096)
        let t4 = try AlignedReadRange.calculate(location: 5000, length: 0, alignment: 4096, fileSize: 100000)
        assert(t4.length == 0 && t4.start == 4096 && t4.start % 4096 == 0, "T-4: AlignedReadRange(5000,0,align=4096,size=100000) → length=0 start=4096 aligned (early return L16, got start=\(t4.start) length=\(t4.length))")

        // T-5: calculate(Int.max, 1, align=4096, size=100000)（溢出 L11-12 throw invalidOperation）
        //   单 assert flag 形式：未抛/抛非 invalidOperation → flag=false → assert 响亮失败（防恒真负路径）。
        var t5InvalidOp = false
        do {
            _ = try AlignedReadRange.calculate(location: Int.max, length: 1, alignment: 4096, fileSize: 100000)
        } catch let storageErr as StorageError {
            if case .invalidOperation = storageErr { t5InvalidOp = true }
        } catch {
            // 非 StorageError → t5InvalidOp 保持 false（负路径响亮失败）
        }
        assert(t5InvalidOp, "T-5: AlignedReadRange(Int.max,1,...) throws StorageError.invalidOperation (overflow guard L11-12)")

        // ── §7.2 已缓存明文 seek-read 仿真（复制 FP L56-72 读循环，T-6~T-11）──
        // 缓存=明文（downloadFile L540 decryptContent 解密落盘）→ reader.seek/read=明文字节直拷。
        // 仿真忠实复制 FP fetchPartialContents L35-40/L51-72：createFile+truncate 稀疏占位 +
        //   FileHandle(forReadingFrom:)+seek/read(upToCount:min(4MB,end-offset))+write，禁简化为一次性 read
        //   （否则失去流式正确性证据，learnings #191②）。
        func c33_simulateFPCachedRead(source: URL, output: URL, bounds: AlignedReadRange) throws -> Int {
            FileManager.default.createFile(atPath: output.path, contents: Data())           // FP L35
            let writer = try FileHandle(forWritingTo: output)                                // FP L36
            defer { try? writer.close() }
            try writer.truncate(atOffset: UInt64(bounds.end))                                // FP L40 稀疏占位（输出文件=bounds.end 字节，bounds.start 前为稀疏零，交付内容=output[bounds.start..<bounds.end] 对应 FP L83 NSRange(bounds.start, length)）
            let reader = try FileHandle(forReadingFrom: source)                              // FP L51 已缓存明文
            defer { try? reader.close() }
            var offset = bounds.start                                                         // FP L56
            var iterations = 0
            while offset < bounds.end {                                                       // FP L57
                let count = min(4 * 1024 * 1024, bounds.end - offset)                         // FP L59（4MB 流式，非 32KB chunk）
                try reader.seek(toOffset: UInt64(offset))                                     // FP L62
                let bytes = try reader.read(upToCount: count) ?? Data()                       // FP L63
                guard bytes.count == count else { throw StorageError.invalidOperation }       // FP L67 短读守卫
                try writer.seek(toOffset: UInt64(offset))                                     // FP L68
                try writer.write(contentsOf: bytes)                                           // FP L69
                offset += count                                                               // FP L70
                iterations += 1
            }
            return iterations
        }

        // 构造 100000 字节确定性明文缓存 byte[i]=UInt8(i%251)（同 B.2.2 §6.2 L248 形态，learnings #62）
        var c33_plain100k = Data()
        c33_plain100k.reserveCapacity(100_000)
        for i in 0..<100_000 { c33_plain100k.append(UInt8(i % 251)) }
        let c33_cacheDir = FileManager.default.temporaryDirectory.appendingPathComponent("c33_cache_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: c33_cacheDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: c33_cacheDir) }
        let c33_cache100kURL = c33_cacheDir.appendingPathComponent("c33_cache_100k.bin")
        try c33_plain100k.write(to: c33_cache100kURL)

        // T-6（头部，alignment=4096 对齐扩展）：bounds=calculate(0,20,4096,100000)→(0,4096)
        let t6Bounds = try AlignedReadRange.calculate(location: 0, length: 20, alignment: 4096, fileSize: 100000)
        let t6OutURL = c33_cacheDir.appendingPathComponent("c33_out_t6.bin")
        _ = try c33_simulateFPCachedRead(source: c33_cache100kURL, output: t6OutURL, bounds: t6Bounds)
        let t6Out = try Data(contentsOf: t6OutURL)
        assert(t6Out.subdata(in: t6Bounds.start..<t6Bounds.end) == c33_plain100k.subdata(in: t6Bounds.start..<t6Bounds.end) && t6Bounds.start == 0 && t6Bounds.end == 4096, "T-6: cached head read (0,20,align=4096)→aligned(0,4096) delivered slice byte-matches plaintext (bounds start=\(t6Bounds.start) end=\(t6Bounds.end) length=\(t6Bounds.length))")

        // T-7（跨 32KB chunk 边界，核心）：bounds=calculate(32760,30,1,100000)→(32760,32790) 跨 32767/32768
        //   alignment=1 使 bounds==请求范围（§7 比较 subdata(32760..<32790) 需 bounds==请求范围，learnings #52 实测）
        let t7Bounds = try AlignedReadRange.calculate(location: 32760, length: 30, alignment: 1, fileSize: 100000)
        let t7OutURL = c33_cacheDir.appendingPathComponent("c33_out_t7.bin")
        _ = try c33_simulateFPCachedRead(source: c33_cache100kURL, output: t7OutURL, bounds: t7Bounds)
        let t7Out = try Data(contentsOf: t7OutURL)
        assert(t7Out.subdata(in: t7Bounds.start..<t7Bounds.end) == c33_plain100k.subdata(in: 32760..<32790) && t7Bounds.start == 32760 && t7Bounds.end == 32790, "T-7: cached cross-chunk-boundary read (32760,30,align=1)→(32760,32790) delivered slice byte-matches (spans 32767/32768, length=\(t7Bounds.length))")

        // T-8（尾部 partial）：bounds=calculate(99980,20,1,100000)→(99980,100000)
        let t8Bounds = try AlignedReadRange.calculate(location: 99980, length: 20, alignment: 1, fileSize: 100000)
        let t8OutURL = c33_cacheDir.appendingPathComponent("c33_out_t8.bin")
        _ = try c33_simulateFPCachedRead(source: c33_cache100kURL, output: t8OutURL, bounds: t8Bounds)
        let t8Out = try Data(contentsOf: t8OutURL)
        assert(t8Out.subdata(in: t8Bounds.start..<t8Bounds.end) == c33_plain100k.subdata(in: 99980..<100000) && t8Bounds.start == 99980 && t8Bounds.end == 100000, "T-8: cached tail partial read (99980,20,align=1)→(99980,100000) delivered slice byte-matches (length=\(t8Bounds.length))")

        // T-11（alignment=1 无对齐）：bounds=calculate(5000,100,1,100000)→(5000,5100)
        let t11Bounds = try AlignedReadRange.calculate(location: 5000, length: 100, alignment: 1, fileSize: 100000)
        let t11OutURL = c33_cacheDir.appendingPathComponent("c33_out_t11.bin")
        _ = try c33_simulateFPCachedRead(source: c33_cache100kURL, output: t11OutURL, bounds: t11Bounds)
        let t11Out = try Data(contentsOf: t11OutURL)
        assert(t11Out.subdata(in: t11Bounds.start..<t11Bounds.end) == c33_plain100k.subdata(in: 5000..<5100) && t11Bounds.start == 5000, "T-11: cached no-align read (5000,100,align=1)→(5000,5100) delivered slice byte-matches (start unaligned=5000, length=\(t11Bounds.length))")

        // T-10（空文件）：0 字节明文缓存；bounds=calculate(0,0,4096,0)→(0,0) length=0；循环不执行；输出 0 字节
        let c33_emptyURL = c33_cacheDir.appendingPathComponent("c33_cache_empty.bin")
        try Data().write(to: c33_emptyURL)
        let t10Bounds = try AlignedReadRange.calculate(location: 0, length: 0, alignment: 4096, fileSize: 0)
        let t10OutURL = c33_cacheDir.appendingPathComponent("c33_out_t10.bin")
        _ = try c33_simulateFPCachedRead(source: c33_emptyURL, output: t10OutURL, bounds: t10Bounds)
        let t10Out = try Data(contentsOf: t10OutURL)
        assert(t10Bounds.length == 0 && t10Out.count == 0, "T-10: empty cache file seek read → 0-byte output (bounds length=\(t10Bounds.length), out=\(t10Out.count) bytes)")

        // T-9（大文件>4MB 流式）：5MB 明文 byte[i]=UInt8(i%251)；bounds=calculate(0,5MB,1,5MB)→(0,5242880)
        //   4MB chunk 分次：5242880/4194304=1.25 → 2 次（4194304 + 1048576）
        let c33_5mb = 5 * 1024 * 1024
        var c33_plain5mb = Data()
        c33_plain5mb.reserveCapacity(c33_5mb)
        for i in 0..<c33_5mb { c33_plain5mb.append(UInt8(i % 251)) }
        let c33_cache5mbURL = c33_cacheDir.appendingPathComponent("c33_cache_5mb.bin")
        try c33_plain5mb.write(to: c33_cache5mbURL)
        let t9Bounds = try AlignedReadRange.calculate(location: 0, length: c33_5mb, alignment: 1, fileSize: Int64(c33_5mb))
        let t9OutURL = c33_cacheDir.appendingPathComponent("c33_out_t9.bin")
        let t9Iters = try c33_simulateFPCachedRead(source: c33_cache5mbURL, output: t9OutURL, bounds: t9Bounds)
        let t9Out = try Data(contentsOf: t9OutURL)
        assert(t9Out.subdata(in: t9Bounds.start..<t9Bounds.end) == c33_plain5mb.subdata(in: t9Bounds.start..<t9Bounds.end) && t9Iters >= 2, "T-9: 5MB cached streaming read delivered slice byte-matches full + 4MB-chunk iterations≥2 (iters=\(t9Iters), length=\(t9Bounds.length))")

        // ── §7.3 FP hunk 静态锚（源码文本断言防拆，T-12~T-15）──
        // 用 #file 相对路径读源文件文本（同 B.2.2 T-26~T-28 形态 L408-416），避免新增 @testable import
        //   CloudDriveFileProvider 触发跨 target 依赖漂移（learnings #34/#55）。
        // 源文件缺失→空串→contains 返回 false→assert 响亮失败（防恒真：负路径响亮失败，非静默通过）。
        let c33TestsDir = "Tests/CloudDriveCoreTests/Vault/CryptomatorRandomAccessRegression.swift"
        let c33FetchPartialPath = #file.replacingOccurrences(of: c33TestsDir, with: "Sources/CloudDriveFileProvider/Operations/FileProviderExtension+FetchPartialContents.swift")
        let c33FormatPath = #file.replacingOccurrences(of: c33TestsDir, with: "Sources/CloudDriveVaultFormat/CryptomatorFormat.swift")
        guard let c33FetchSrc = try? String(contentsOfFile: c33FetchPartialPath, encoding: .utf8) else { throw NSError(domain: "CryptomatorRandomAccessRegression", code: 1, userInfo: nil) }  // DEF-154
        guard let c33FormatSrc = try? String(contentsOfFile: c33FormatPath, encoding: .utf8) else { throw NSError(domain: "CryptomatorRandomAccessRegression", code: 1, userInfo: nil) }  // DEF-154

        // T-12: FP 入口对齐调用存在（L30）
        assert(c33FetchSrc.contains("AlignedReadRange.calculate(location:"), "T-12: FetchPartialContents.swift contains 'AlignedReadRange.calculate(location:' (FP entry alignment call L30)")

        // T-13: 已缓存分叉=FileHandle 直读明文（L62-63，不经 format 解密）
        assert(c33FetchSrc.contains("reader.seek(toOffset: UInt64(offset))") && c33FetchSrc.contains("reader.read(upToCount: count)"), "T-13: FetchPartialContents.swift contains reader.seek + reader.read (cached branch direct byte read L62-63)")

        // T-14: 未缓存分叉委派 facade（L65）
        assert(c33FetchSrc.contains("vfs.readRange(fileId: effectiveId, range:"), "T-14: FetchPartialContents.swift contains 'vfs.readRange(fileId: effectiveId, range:' (uncached branch delegates to facade L65)")

        // T-15: 读租约防线（L28-29）
        assert(c33FetchSrc.contains("cacheManager.beginAccess(fileId: effectiveId)") && c33FetchSrc.contains("cacheManager.endAccess(fileId: effectiveId)"), "T-15: FetchPartialContents.swift contains beginAccess + endAccess (read lease L28-29)")

        // ── §7.4 缓存=明文根因锚（G-E.1 口径①前提，T-16）──
        // T-16: downloadFile L540 decryptContent 解密后 L543/L545 move/replace 明文到目的 URL（缓存=明文根因）
        assert(c33FormatSrc.contains("cryptor.decryptContent(from: ciphertextURL, to: cleartextStagedURL)") && (c33FormatSrc.contains("FileManager.default.moveItem(at: cleartextStagedURL, to: localURL)") || c33FormatSrc.contains("FileManager.default.replaceItemAt(localURL, withItemAt: cleartextStagedURL)")), "T-16: CryptomatorFormat.swift decryptContent + move/replace (cache=plaintext root cause L540/L543/L545)")

        // §7.5 交叉引用（非本任务重测，证据在案，T-17/T-18）
        // T-17（交叉引用）: B.2.2 ✅ format 层 chunk 边界对齐（T-2/T-12/T-17 chunkRange 跨边界 / readCleartextRange
        //   跨 chunk 0/1 ±1 / 尾 partial）在案且全绿——本节 §7.2 T-7 跨 32KB 边界仿真与之拼合满足验收字面。
        // T-18（交叉引用）: C.3.2 ✅ 缓存=明文（downloadFile L540 decryptContent + FP L95 cacheFile from 明文 tempURL）在案——
        //   本节 §7.4 T-16 静态锚钉死该前提根因。
        // T-19~T-22: 由 test.sh 全量出口观测与 git diff 自证（非套件内 assert）——见 impl-notes §3/§1。
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    if failed == 0 {
        print("🎉 All Cryptomator Random-Access & Partial Range Regressions PASSED (\(passed) passed)")
    } else {
        print("❌ Cryptomator Random-Access Regressions FAILED (\(passed) passed, \(failed) failed)")
        throw NSError(domain: "CryptomatorRandomAccessRegression", code: 1, userInfo: nil)
    }
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
}
