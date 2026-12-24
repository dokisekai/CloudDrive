//
//  BaiduPanEncryptedLive.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  真实联调冒烟测试：Cryptomator 加密保险库 + 百度网盘后端 + 缓存
//  仅在设置以下环境变量时运行（默认跳过，CI 安全）：
//    BAIDU_LIVE_AT  - access_token (126.x)
//    BAIDU_LIVE_RT  - refresh_token (127.x)
//    BAIDU_LIVE_APP_ID     (可选, 默认 25242870)
//    BAIDU_LIVE_APP_KEY    (可选)
//    BAIDU_LIVE_APP_FOLDER (可选, 默认 javatest)
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveStorage
import CloudDriveCore

public func runBaiduPanEncryptedLiveSmoke() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔐☁️ BaiduPan Encrypted Vault LIVE Smoke Test")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    guard let at = ProcessInfo.processInfo.environment["BAIDU_LIVE_AT"], !at.isEmpty,
          let rt = ProcessInfo.processInfo.environment["BAIDU_LIVE_RT"], !rt.isEmpty else {
        print("⏭️  Skipped: BAIDU_LIVE_AT / BAIDU_LIVE_RT not set")
        return
    }
    let env = ProcessInfo.processInfo.environment
    let appID = env["BAIDU_LIVE_APP_ID"] ?? "25242870"
    let appKey = env["BAIDU_LIVE_APP_KEY"] ?? "iedBrLIo0EStW1ATPK8nBdOqaWTo8o9E"
    let folder = env["BAIDU_LIVE_APP_FOLDER"] ?? "javatest"

    var passed = 0
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [BaiduEncLive] PASSED: \(name)")
            passed += 1
        } else {
            print("  ❌ [BaiduEncLive] FAILED: \(name)")
            fatalError("Live smoke failed: \(name)")
        }
    }

    let config = BaiduPanStorageConfig(
        appID: appID,
        appKey: appKey,
        clientSecret: env["BAIDU_LIVE_SECRET"] ?? "",
        appFolderName: folder,
        rootPath: "/",
        refreshToken: rt,
        accessToken: at,
        expiresAt: Date().addingTimeInterval(25 * 86400)
    )
    let client = BaiduPanStorageClient(config: config, vaultID: "enc_live_smoke")

    // 1. 连接测试（uinfo + quota + 围栏目录）
    print("▶ 1. testConnection...")
    assert(try await client.testConnection(), "testConnection against real Baidu Pan")

    // 2. 配置 VFS 使用百度后端，创建 Cryptomator 加密保险库
    print("▶ 2. Initialize encrypted vault on Baidu backend...")
    let vfs = VirtualFileSystem.shared
    vfs.configureStorage(client: client)
    let vaultName = "enc-live-\(UUID().uuidString.prefix(8))"
    let password = "LiveSmoke2026!"
    let vaultId = try await vfs.initializeVault(name: vaultName, password: password, storagePath: "/")
    assert(!vaultId.isEmpty, "Vault initialized: \(vaultId)")

    // 3. 校验保险库结构真实落在围栏目录内
    print("▶ 3. Verify vault structure on remote storage...")
    assert(try await client.exists(path: "/\(vaultId)/vault.cryptomator"), "vault.cryptomator exists remotely")
    assert(try await client.exists(path: "/\(vaultId)/masterkey.cryptomator"), "masterkey.cryptomator exists remotely")
    assert(try await client.exists(path: "/\(vaultId)/d"), "d/ ciphertext directory exists remotely")

    // 4. 创建加密目录
    print("▶ 4. Create encrypted directory...")
    let dirItem = try await vfs.createDirectory(name: "LiveFolder", parentId: "ROOT")
    assert(dirItem.name == "LiveFolder", "Encrypted directory created")
    assert(dirItem.isDirectory, "Directory flag set")

    // 5. 上传 128KB 随机二进制 + 小文本文件
    print("▶ 5. Upload files (encryption + upload pipeline)...")
    var rng = SystemRandomNumberGenerator()
    let payloadBytes = (0..<(128 * 1024)).map { _ in UInt8.random(in: 0...255, using: &rng) }
    let payload = Data(payloadBytes)
    let localPayload = FileManager.default.temporaryDirectory.appendingPathComponent("live_payload_\(UUID().uuidString).bin")
    try payload.write(to: localPayload)
    let payloadItem = try await vfs.uploadFile(localURL: localPayload, name: "payload.bin", parentId: "ROOT")
    assert(payloadItem.name == "payload.bin", "Cleartext name returned for uploaded file")
    assert(payloadItem.size == Int64(payload.count), "Cleartext size reported correctly")

    let note = "百度网盘 + Cryptomator 加密库联调成功 ✅ — \(Date())"
    let noteData = Data(note.utf8)
    let localNote = FileManager.default.temporaryDirectory.appendingPathComponent("live_note_\(UUID().uuidString).txt")
    try noteData.write(to: localNote)
    let noteItem = try await vfs.uploadFile(localURL: localNote, name: "note.txt", parentId: dirItem.id)
    assert(noteItem.name == "note.txt", "File uploaded into encrypted subdirectory")

    // 6. 缓存验证：上传后明文应进入本 vault 隔离的 CacheManager
    print("▶ 6. Verify cache layer (vault-scoped)...")
    let cache = CacheManager.forVault(vaultId)
    assert(cache.isCached(fileId: payloadItem.id), "Uploaded plaintext is cached (payload.bin)")
    let cachedURL = cache.localPath(for: payloadItem.id)
    let cachedData = try Data(contentsOf: cachedURL)
    assert(cachedData == payload, "Cached plaintext bytes match original upload")
    assert(cache.isCached(fileId: noteItem.id), "Uploaded plaintext is cached (note.txt)")
    // getItem 应反映缓存后的 localPath
    let itemAfterCache = try vfs.getItem(id: payloadItem.id)
    assert(itemAfterCache?.localPath == cachedURL.path, "getItem localPath points to cache after upload")

    // 7. 远程列举（解密文件名）
    print("▶ 7. Remote listing with decrypted names...")
    let rootItems = try await vfs.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
    assert(rootItems.contains(where: { $0.name == "LiveFolder" }), "Root listing contains LiveFolder")
    assert(rootItems.contains(where: { $0.name == "payload.bin" }), "Root listing contains payload.bin")
    let subItems = try await vfs.listDirectoryFromWebDAVAsync(directoryId: dirItem.id)
    assert(subItems.contains(where: { $0.name == "note.txt" }), "Subdirectory listing contains note.txt")

    // 8. 下载解密验证
    print("▶ 8. Download + decrypt verification...")
    let downloadedURL = FileManager.default.temporaryDirectory.appendingPathComponent("live_download_\(UUID().uuidString).bin")
    try await vfs.downloadFile(fileId: payloadItem.id, to: downloadedURL)
    let downloadedData = try Data(contentsOf: downloadedURL)
    assert(downloadedData == payload, "Downloaded+decrypted bytes match original (128KB)")

    // 9. Range 随机读（密文偏移映射 + dlink Range，对齐明文区间）
    print("▶ 9. Random-access readRange over ciphertext...")
    let rangeData = try await vfs.readRange(fileId: payloadItem.id, range: 1000...2999)
    assert(rangeData == payload.subdata(in: 1000..<3000), "readRange returns exact cleartext bytes [1000,2999]")

    // 10. 移动 / 复制 / 删除
    print("▶ 10. Move / copy / delete...")
    let movedNote = try await vfs.moveItem(itemId: noteItem.id, newParentId: "ROOT", newName: "note-renamed.txt")
    assert(movedNote.name == "note-renamed.txt", "Move+rename encrypted file")
    let copiedPayload = try await vfs.copyItem(itemId: payloadItem.id, newParentId: dirItem.id, newName: "payload-copy.bin")
    assert(copiedPayload.name == "payload-copy.bin", "Server-side copy inside encrypted vault")
    let copiedDownload = FileManager.default.temporaryDirectory.appendingPathComponent("live_copy_\(UUID().uuidString).bin")
    try await vfs.downloadFile(fileId: copiedPayload.id, to: copiedDownload)
    assert((try Data(contentsOf: copiedDownload)) == payload, "Copied file decrypts to identical bytes")
    try await vfs.delete(itemId: copiedPayload.id)
    try await vfs.delete(itemId: movedNote.id)
    let afterDelete = try await vfs.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
    assert(!afterDelete.contains(where: { $0.name == "note-renamed.txt" }), "Deleted file no longer listed")
    assert(afterDelete.contains(where: { $0.name == "payload.bin" }), "Remaining file still listed")

    // 11. 清理：锁定保险库并删除远端整个保险库目录
    print("▶ 11. Cleanup remote vault...")
    vfs.lock()
    try? FileManager.default.removeItem(at: localPayload)
    try? FileManager.default.removeItem(at: localNote)
    try? FileManager.default.removeItem(at: downloadedURL)
    try? FileManager.default.removeItem(at: copiedDownload)
    try await client.delete(path: "/\(vaultId)")
    let gone = try await client.exists(path: "/\(vaultId)")
    assert(!gone, "Remote vault directory fully deleted")

    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🎉 ALL \(passed) BaiduPan Encrypted LIVE assertions passed!")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
}
