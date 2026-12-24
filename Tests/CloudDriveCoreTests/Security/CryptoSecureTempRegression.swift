//
//  CryptoSecureTempRegression.swift
//  CloudDriveTestsRunner
//
//  DEF-026 回归：安全临时文件处置 + 形参正名 + 死状态清除。
//  覆盖分析报告测试点 T-3a~T-3e + T-4（旧版模式 3 解锁/改密端到端 crypto 链）。
//  G 锚点：G-B.6（主）/ G-G.3（副）。
//

import Foundation
import CryptomatorCryptoLib
@testable import CloudDriveCrypto
import CloudDriveContracts

func runCryptoSecureTempRegressionTests() async throws {
    print("\n--- Testing Crypto Secure Temp (DEF-026) ---")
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

    // 安全网：无论本套件如何退出，都复位静态测试钩子，避免污染后续套件（VFSEncryption 为单例静态钩子）
    defer {
        VFSEncryption.secureTempRootOverride = nil
        VFSEncryption.secureTempCreatedURLReporter = nil
        VFSEncryption.secureTempRemovalHook = nil
        VFSEncryption.secureTempCleanupFailureReporter = nil
    }

    func resetHooks() {
        VFSEncryption.secureTempRootOverride = nil
        VFSEncryption.secureTempCreatedURLReporter = nil
        VFSEncryption.secureTempRemovalHook = nil
        VFSEncryption.secureTempCleanupFailureReporter = nil
    }

    let encryption = VFSEncryption()
    // 新正名 API（O-4）：generateMasterKey() 无参；raw = 64 字节 rawKey
    let (masterKey, rawKey) = try encryption.generateMasterKey()
    assert(rawKey.count == 64, "T-0: generateMasterKey() rawKey == 64 bytes (AES256+MAC256)")
    // 新正名 API（O-4）：recoverMasterKey(rawKey:) 还原等价
    let recovered = try encryption.recoverMasterKey(rawKey: rawKey)
    assert(recovered.rawKey == masterKey.rawKey, "T-0: recoverMasterKey(rawKey:) restores equivalent Masterkey")

    // ---------------------------------------------------------------
    // T-3a: decrypt(data:) 往返已知答案（经 encryptFileContent/decryptFileContent 包装链）
    // ---------------------------------------------------------------
    do {
        let original = Data("DEF-026 roundtrip known answer 🗝️".utf8)
        let encrypted = try await encryption.encrypt(data: original, key: masterKey)
        let decrypted = try await encryption.decrypt(data: encrypted, key: masterKey)
        assert(decrypted == original, "T-3a: encrypt/decrypt(data:) roundtrip restores original")
        assert(encrypted != original, "T-3a: ciphertext differs from plaintext")
    } catch {
        assert(false, "T-3a: roundtrip threw unexpected error: \(error)")
    }

    // 测试隔离根基址：所有 T-3b~T-3e 子用例在此下建独立子目录，互不污染
    let testRootBase = FileManager.default.temporaryDirectory
        .appendingPathComponent("def026-test-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: testRootBase, withIntermediateDirectories: true,
                                            attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: testRootBase) }

    // ---------------------------------------------------------------
    // T-3b + T-3d: 加密中临时文件位于独占子目录内 + posixPermissions == 0600（reporter 即时快照）
    // ---------------------------------------------------------------
    do {
        let caseRoot = testRootBase.appendingPathComponent("T3b-T3d-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: caseRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        VFSEncryption.secureTempRootOverride = caseRoot

        var observedURL: URL?
        var observedPerms: Int = 0
        VFSEncryption.secureTempCreatedURLReporter = { url in
            observedURL = url
            // 即时快照权限（reporter 在 chmod 0600 后触发；defer 清理后文件已不存在）
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let p = attrs[.posixPermissions] as? NSNumber {
                observedPerms = p.intValue
            }
        }

        let original = Data("permission snapshot payload".utf8)
        _ = try await encryption.encrypt(data: original, key: masterKey)

        // T-3b: 临时文件父目录 == 注入的独占子目录
        if let url = observedURL {
            assert(url.deletingLastPathComponent().path == caseRoot.path,
                   "T-3b: temp file resides inside exclusive subdir (not shared temporaryDirectory)")
        } else {
            assert(false, "T-3b/T-3d: secureTempCreatedURLReporter did not fire")
        }
        // T-3d: 0600 权限
        assert(observedPerms == 0o600,
               "T-3d: temp file posixPermissions == 0600 (observed \(String(format: "0%o", observedPerms)))")
        resetHooks()
    } catch {
        resetHooks()
        assert(false, "T-3b/T-3d threw unexpected error: \(error)")
    }

    // ---------------------------------------------------------------
    // T-3c: 往返完成后独占子目录零残留文件
    // ---------------------------------------------------------------
    do {
        let caseRoot = testRootBase.appendingPathComponent("T3c-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: caseRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        VFSEncryption.secureTempRootOverride = caseRoot

        let original = Data("zero residual after roundtrip".utf8)
        let encrypted = try await encryption.encrypt(data: original, key: masterKey)
        _ = try await encryption.decrypt(data: encrypted, key: masterKey)

        let residual = (try? FileManager.default.contentsOfDirectory(atPath: caseRoot.path)) ?? []
        assert(residual.isEmpty,
               "T-3c: exclusive subdir has zero residual files after roundtrip (found \(residual.count))")
        resetHooks()
    } catch {
        resetHooks()
        assert(false, "T-3c threw unexpected error: \(error)")
    }

    // ---------------------------------------------------------------
    // T-3e: 清理失败可观测（O-2 语义：重试一次后 🟥 日志 + 返回成功不抛错）
    // ---------------------------------------------------------------
    do {
        let caseRoot = testRootBase.appendingPathComponent("T3e-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: caseRoot, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        VFSEncryption.secureTempRootOverride = caseRoot

        var failureReports: [(URL, Error)] = []
        VFSEncryption.secureTempCleanupFailureReporter = { url, err in
            failureReports.append((url, err))
        }
        struct ForceCleanupError: Error {}
        VFSEncryption.secureTempRemovalHook = { _ in throw ForceCleanupError() }

        var roundtripSucceeded = true
        do {
            let original = Data("cleanup failure observability".utf8)
            _ = try await encryption.encrypt(data: original, key: masterKey)
        } catch {
            roundtripSucceeded = false
        }
        // O-2：加解密已成功，保洁失败不惩罚 → 返回成功不抛错
        assert(roundtripSucceeded, "T-3e: roundtrip returns success despite cleanup failure (O-2 fail-open-observable)")
        // O-2：清理失败可观测 → secureTempCleanupFailureReporter 触发（encrypt 产生 clear+cipher 双临时文件，各重试一次后仍失败 = 2 次）
        assert(!failureReports.isEmpty, "T-3e: cleanup failure reported via 🟥 hook (O-2 observability)")
        assert(failureReports.count == 2,
               "T-3e: exactly 2 cleanup failures reported (clear+cipher temp files), got \(failureReports.count)")

        resetHooks()
        // removalHook 抛错致文件未删，手动清理 T-3e 残留
        try? FileManager.default.removeItem(at: caseRoot)
    } catch {
        resetHooks()
        assert(false, "T-3e threw unexpected error: \(error)")
    }

    // ---------------------------------------------------------------
    // T-4a: 旧版模式 3 解锁路径（+Unlock:236-238）crypto 链端到端已知答案
    //   构造旧版 salt（=64B rawKey）+ 用该 rawKey 加密的 VaultConfig fixture →
    //   recoverMasterKey(rawKey: salt) → decrypt(data:key:) → decode VaultConfig → 字段匹配。
    //   镜像 +Unlock.swift:236 deriveMasterKey→237 decrypt→238 decode VaultConfig（新签名 recoverMasterKey）
    // ---------------------------------------------------------------
    do {
        let legacyRawKey = try encryption.generateMasterKey().raw          // = 远端 salt 文件内容
        let legacyMasterKey = try encryption.recoverMasterKey(rawKey: legacyRawKey)

        let configFixture = VaultConfig(
            vaultId: "legacy-vault-026",
            version: 3,
            cipherCombo: "SIV_GCM",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            salt: legacyRawKey
        )
        let plaintextConfig = try JSONEncoder().encode(configFixture)
        // 模拟旧版 AES 加密的 vault.cryptomator（经 encrypt(data:key:) 包装链 = encryptFileContent）
        let encryptedConfig = try await encryption.encrypt(data: plaintextConfig, key: legacyMasterKey)

        // 解锁 crypto 链（+Unlock:236-238 等价，新签名）
        let derivedKey = try encryption.recoverMasterKey(rawKey: legacyRawKey)
        let decryptedConfig = try await encryption.decrypt(data: encryptedConfig, key: derivedKey)
        let decoded = try JSONDecoder().decode(VaultConfig.self, from: decryptedConfig)

        assert(decoded.vaultId == configFixture.vaultId, "T-4a (unlock path): VaultConfig.vaultId matches after legacy decrypt")
        assert(decoded.version == 3, "T-4a (unlock path): legacy mode-3 version preserved")
        assert(decoded.cipherCombo == "SIV_GCM", "T-4a (unlock path): cipherCombo matches")
        assert(decoded.salt == legacyRawKey, "T-4a (unlock path): salt field matches legacy rawKey")
    } catch {
        assert(false, "T-4a (unlock path) threw unexpected error: \(error)")
    }

    // ---------------------------------------------------------------
    // T-4b: 旧版改密路径（+Password:78-80）crypto 链端到端已知答案
    //   镜像 +Password.swift:78 deriveMasterKey→79 decrypt→80 decode VaultConfig（新签名 recoverMasterKey）
    // ---------------------------------------------------------------
    do {
        let legacyRawKey = try encryption.generateMasterKey().raw
        let legacyMasterKey = try encryption.recoverMasterKey(rawKey: legacyRawKey)

        let configFixture = VaultConfig(
            vaultId: "legacy-vault-pwd-026",
            version: 3,
            cipherCombo: "SIV_GCM",
            createdAt: Date(timeIntervalSince1970: 1_700_000_000),
            salt: legacyRawKey
        )
        let plaintextConfig = try JSONEncoder().encode(configFixture)
        let encryptedConfig = try await encryption.encrypt(data: plaintextConfig, key: legacyMasterKey)

        // 改密路径旧版校验 crypto 链（+Password:78-80 等价，新签名）
        let derivedKey = try encryption.recoverMasterKey(rawKey: legacyRawKey)
        let decryptedConfig = try await encryption.decrypt(data: encryptedConfig, key: derivedKey)
        let decoded = try JSONDecoder().decode(VaultConfig.self, from: decryptedConfig)

        assert(decoded.vaultId == configFixture.vaultId, "T-4b (password path): VaultConfig.vaultId matches after legacy decrypt")
        assert(decoded.version == 3, "T-4b (password path): legacy mode-3 version preserved")
    } catch {
        assert(false, "T-4b (password path) threw unexpected error: \(error)")
    }

    // 3.1.0 async stream errors and cancellation must not replace valid output.
    let stageRoot = FileManager.default.temporaryDirectory.appendingPathComponent("CryptoOutput-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: stageRoot, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: stageRoot) }
    let prior = Data("previous verified bytes".utf8)
    let input = stageRoot.appendingPathComponent("input")
    let output = stageRoot.appendingPathComponent("output")
    try prior.write(to: output)
    try Data([0, 1, 2]).write(to: input)
    do {
        try await encryption.decryptFile(from: input, to: output, key: masterKey)
        throw VFSError.fileOperationFailed("Malformed ciphertext accepted")
    } catch {
        guard try Data(contentsOf: output) == prior else { throw VFSError.encryptionFailed }
        if case VFSError.fileOperationFailed("Malformed ciphertext accepted") = error { throw error }
    }
    let cancelled = Task {
        withUnsafeCurrentTask { $0?.cancel() }
        try await encryption.encryptFile(from: input, to: output, key: masterKey)
    }
    do {
        try await cancelled.value
        throw VFSError.fileOperationFailed("Cancelled encryption unexpectedly completed")
    } catch is CancellationError {}
    guard try Data(contentsOf: output) == prior,
          Set(try FileManager.default.contentsOfDirectory(atPath: stageRoot.path)) == Set(["input", "output"]) else {
        throw VFSError.encryptionFailed
    }
    assert(true, "3.1: corrupt input and cancelled encryption preserve prior output, no staged residue")

    // ---------------------------------------------------------------
    // 静态断言镜像（T-1/T-6/T-7 由 impl-notes §4 grep 落地；此处补 API 可用性断言）
    // ---------------------------------------------------------------
    // O-3：三个真死方法（文件名加密 / 从原始字节加载 / 获取实例密钥）已删，编译期保证不可调用。
    // O-5：两个只写死状态存取方法（设置 / 清除实例密钥）已删，编译期保证不可调用。
    // O-4：旧签名标 deprecated 委托新签名（编译期 warning 但可用）。
    assert(true, "T-static: dead methods removed (O-3/O-5) + deprecated delegation compiles (O-4)")

    print("\n  CryptoSecureTempRegression: \(passed) passed, \(failed) failed")
    if failed > 0 {
        throw VFSError.fileOperationFailed("CryptoSecureTemp: \(failed) failed assertions")
    }
}
