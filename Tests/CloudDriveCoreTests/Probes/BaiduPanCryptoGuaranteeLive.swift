//
//  BaiduPanCryptoGuaranteeLive.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  真实联调：加密保证专项验证（Cryptomator + 百度网盘后端）
//  ┌──────────┐   上传   ┌──────────┐   下载   ┌──────────┐
//  │ 本地明文  │ ───────▶ │ 网盘密文  │ ───────▶ │ 本地明文  │
//  └──────────┘  (加密)  └──────────┘  (解密)  └──────────┘
//  关键：用原始客户端绕过解密层直接抓取网盘上的字节，
//  证明远端存储的确实是密文（而非"看起来加密"）。
//  仅在设置 BAIDU_LIVE_AT / BAIDU_LIVE_RT 时运行。
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveStorage
import CloudDriveCore
import CloudDriveCrypto

public func runBaiduPanCryptoGuaranteeLive() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔒☁️ BaiduPan Crypto Guarantee LIVE Verification")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    guard let at = ProcessInfo.processInfo.environment["BAIDU_LIVE_AT"], !at.isEmpty,
          let rt = ProcessInfo.processInfo.environment["BAIDU_LIVE_RT"], !rt.isEmpty else {
        print("⏭️  Skipped: BAIDU_LIVE_AT / BAIDU_LIVE_RT not set")
        return
    }
    let env = ProcessInfo.processInfo.environment
    let config = BaiduPanStorageConfig(
        appID: env["BAIDU_LIVE_APP_ID"] ?? "25242870",
        appKey: env["BAIDU_LIVE_APP_KEY"] ?? "iedBrLIo0EStW1ATPK8nBdOqaWTo8o9E",
        clientSecret: env["BAIDU_LIVE_SECRET"] ?? "",
        appFolderName: env["BAIDU_LIVE_APP_FOLDER"] ?? "javatest",
        rootPath: "/",
        refreshToken: rt,
        accessToken: at,
        expiresAt: Date().addingTimeInterval(25 * 86400)
    )

    var passed = 0
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [CryptoLive] PASSED: \(name)")
            passed += 1
        } else {
            print("  ❌ [CryptoLive] FAILED: \(name)")
            fatalError("Crypto guarantee failed: \(name)")
        }
    }

    let client = BaiduPanStorageClient(config: config, vaultID: "crypto_live")
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory

    // 1. 建加密保险库
    print("▶ 1. Initialize encrypted vault...")
    assert(try await client.testConnection(), "1 testConnection")
    let vfs = VirtualFileSystem.shared
    vfs.configureStorage(client: client)
    let vaultName = "crypto-live-\(UUID().uuidString.prefix(8))"
    let password = "CryptoGuarantee-密码-2026!"
    let vaultId = try await vfs.initializeVault(name: vaultName, password: password, storagePath: "/")
    assert(!vaultId.isEmpty, "1 vault initialized")

    // 2. 上传带唯一标记的明文（300KB，跨多个 32KB 密文分块）
    print("▶ 2. Upload plaintext with unique marker...")
    let marker = "绝密标记-SECRET-7F3A9-do-not-leak"
    var payload = Data()
    while payload.count < 300 * 1024 {
        payload.append(Data("\(marker)-\(payload.count)\n".utf8))
    }
    payload = payload.prefix(300 * 1024)
    let localSrc = tmp.appendingPathComponent("crypto_src_\(UUID().uuidString).bin")
    try payload.write(to: localSrc)
    let fileItem = try await vfs.uploadFile(localURL: localSrc, name: "secret.bin", parentId: "ROOT")
    assert(fileItem.name == "secret.bin", "2 plaintext name returned to local side")

    // 3. 加密目录名验证
    print("▶ 3. Create directory with sensitive name...")
    let dirItem = try await vfs.createDirectory(name: "机密文件夹", parentId: "ROOT")
    assert(dirItem.name == "机密文件夹", "3 directory created (plaintext name local)")

    // 4. 【核心】原始客户端绕过解密层，直接抓网盘上的字节
    print("▶ 4. RAW fetch: prove remote storage is ciphertext...")
    let remoteCipherPath = fileItem.remotePath ?? ""
    assert(!remoteCipherPath.isEmpty, "4 remote ciphertext path recorded")
    assert(remoteCipherPath.hasSuffix(".c9r"), "5 remote filename is encrypted (.c9r)")
    assert(!remoteCipherPath.contains("secret") && !remoteCipherPath.contains("secret.bin"), "6 remote filename leaks no plaintext name")

    let rawCipherURL = tmp.appendingPathComponent("crypto_raw_\(UUID().uuidString)")
    try await client.downloadFile(path: remoteCipherPath, to: rawCipherURL) { _ in }
    let rawCipher = try Data(contentsOf: rawCipherURL)
    let expectedCipherSize = CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: Int64(payload.count))
    assert(rawCipher.count == Int(expectedCipherSize), "7 ciphertext size matches Cryptomator format (68-byte header + per-chunk overhead): \(rawCipher.count)")
    assert(rawCipher != payload, "8 remote bytes are NOT plaintext")
    assert(rawCipher.range(of: Data(marker.utf8)) == nil, "9 unique marker NOT found anywhere in ciphertext")
    assert(rawCipher.prefix(64) != payload.prefix(64), "10 ciphertext header region differs from plaintext prefix")

    // 5. 保险库结构文件：masterkey 与 vault config 不泄露口令
    print("▶ 5. Vault structure files leak no secrets...")
    let mkURL = tmp.appendingPathComponent("crypto_mk_\(UUID().uuidString)")
    try await client.downloadFile(path: "/\(vaultId)/masterkey.cryptomator", to: mkURL) { _ in }
    let mkData = try Data(contentsOf: mkURL)
    assert(mkData.range(of: Data(password.utf8)) == nil, "11 masterkey.cryptomator does not contain password")
    let vcURL = tmp.appendingPathComponent("crypto_vc_\(UUID().uuidString)")
    try await client.downloadFile(path: "/\(vaultId)/vault.cryptomator", to: vcURL) { _ in }
    let vcData = try Data(contentsOf: vcURL)
    assert(vcData.range(of: Data(password.utf8)) == nil, "12 vault.cryptomator does not contain password")
    assert(vcData.range(of: Data(marker.utf8)) == nil, "13 vault.cryptomator does not contain payload marker")

    // 6. 【核心】递归遍历网盘原始目录树：所有名字都必须加密
    print("▶ 6. RAW walk: every remote name is encrypted...")
    var rawNames: [String] = []
    func walk(_ path: String, depth: Int) async throws {
        if depth > 6 { return }
        let items = try await client.listDirectory(path: path)
        for item in items {
            rawNames.append(item.displayName)
            if item.isDirectory { try await walk(item.path, depth: depth + 1) }
        }
    }
    try await walk("/\(vaultId)", depth: 0)
    assert(!rawNames.isEmpty, "14 raw remote tree walked (\(rawNames.count) entries)")
    assert(!rawNames.contains("secret.bin"), "15 no plaintext filename anywhere in remote tree")
    assert(!rawNames.contains("机密文件夹"), "16 no plaintext directory name anywhere in remote tree")
    let plaintextLeaks = rawNames.filter { $0.range(of: "[\\u4e00-\\u9fff]", options: .regularExpression) != nil && !$0.hasSuffix(".c9r") && $0 != "d" && !$0.hasPrefix("vault") && !$0.hasPrefix("masterkey") }
    assert(plaintextLeaks.isEmpty, "17 no Chinese plaintext leaked in remote names: \(plaintextLeaks)")

    // 7. 【核心】网盘密文 → 本地下载解密还原
    print("▶ 7. Download via VFS: ciphertext decrypted back to plaintext...")
    let dlURL = tmp.appendingPathComponent("crypto_dl_\(UUID().uuidString)")
    try await vfs.downloadFile(fileId: fileItem.id, to: dlURL)
    let decrypted = try Data(contentsOf: dlURL)
    assert(decrypted == payload, "18 downloaded file decrypts to exact original plaintext (300KB)")
    assert(decrypted.range(of: Data(marker.utf8)) != nil, "19 marker present again after decryption")

    // 8. Range 随机读也是解密后的明文字节
    print("▶ 8. readRange returns decrypted cleartext...")
    let r1 = try await vfs.readRange(fileId: fileItem.id, range: 0...999)
    assert(r1 == payload.subdata(in: 0..<1000), "20 readRange [0,999] cleartext equal")
    let r2 = try await vfs.readRange(fileId: fileItem.id, range: Int64(payload.count - 2000)...Int64(payload.count - 1))
    assert(r2 == payload.suffix(2000), "21 readRange tail 2000 bytes cleartext equal")
    // 对照：原始客户端抓同区间密文，必须不同
    let cipherRange = try await client.downloadRange(path: remoteCipherPath, range: 0...999)
    assert(cipherRange != payload.subdata(in: 0..<1000), "22 same byte window is ciphertext on remote, cleartext locally")

    // 9. 目录列举（本地侧解密名字，远端侧加密名字对照）
    print("▶ 9. Listing: cleartext names locally, ciphertext remotely...")
    let localRoot = try await vfs.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
    assert(localRoot.contains(where: { $0.name == "secret.bin" }) && localRoot.contains(where: { $0.name == "机密文件夹" }), "23 local listing shows cleartext names")

    // 10. 清理
    print("▶ 10. Cleanup...")
    vfs.lock()
    for u in [localSrc, rawCipherURL, mkURL, vcURL, dlURL] { try? fm.removeItem(at: u) }
    try await client.delete(path: "/\(vaultId)")
    assert(try await !client.exists(path: "/\(vaultId)"), "24 remote vault fully cleaned")

    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🎉 ALL \(passed) Crypto Guarantee LIVE assertions passed!")
    print("   本地明文 → 网盘密文 → 下载解密：链路完整证明")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
}
