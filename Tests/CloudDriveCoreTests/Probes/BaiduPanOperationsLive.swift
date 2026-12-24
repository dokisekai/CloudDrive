//
//  BaiduPanOperationsLive.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  真实联调：百度网盘后端全文件操作验证（协议级 + VFS 直连级 + 缓存）
//  仅在设置环境变量时运行（默认跳过，CI 安全）：
//    BAIDU_LIVE_AT / BAIDU_LIVE_RT
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveStorage
import CloudDriveCore

public func runBaiduPanOperationsLive() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🧪☁️ BaiduPan ALL-Operations LIVE Verification")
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
            print("  ✅ [BaiduOpsLive] PASSED: \(name)")
            passed += 1
        } else {
            print("  ❌ [BaiduOpsLive] FAILED: \(name)")
            fatalError("Live ops failed: \(name)")
        }
    }
    func expectThrow(_ name: String, _ body: () async throws -> Void) async {
        do {
            _ = try await body()
            print("  ❌ [BaiduOpsLive] FAILED: \(name) (expected throw, got success)")
            fatalError("Live ops failed: \(name)")
        } catch {
            print("  ✅ [BaiduOpsLive] PASSED: \(name) (threw as expected)")
            passed += 1
        }
    }

    let client = BaiduPanStorageClient(config: config, vaultID: "ops_live_raw")
    let base = "/ops-live-\(UUID().uuidString.prefix(8))"
    let fm = FileManager.default
    let tmp = fm.temporaryDirectory

    // ━━━ Part A: StorageClient 协议全操作 ━━━
    print("▶ A1. testConnection / capabilities / userInfo / quota...")
    assert(try await client.testConnection(), "A1 testConnection")
    let caps = client.capabilities
    assert(caps.supportsResumableDownload && caps.supportsResumableUpload && caps.supportsFastUpload && caps.supportsServerSideMove && caps.supportsServerSideCopy, "A2 capabilities flags (resume/fast-upload/move/copy)")
    _ = try await client.api.userInfo()
    assert(true, "A3 userInfo query succeeded")
    _ = try await client.api.quota()
    assert(true, "A4 quota query succeeded")

    print("▶ A5. createDirectory / exists...")
    try await client.createDirectory(path: "\(base)/dirA/dirB")
    assert(try await client.exists(path: "\(base)/dirA/dirB"), "A5 nested directory created")
    assert(try await !client.exists(path: "\(base)/no-such-thing"), "A6 exists=false for missing path")

    print("▶ A7. upload small / empty / 2MB...")
    let smallText = "中文文件名测试 hello BaiduPan \(Date())\n"
    let smallData = Data(smallText.utf8)
    let smallLocal = tmp.appendingPathComponent("ops_small_\(UUID().uuidString).txt")
    try smallData.write(to: smallLocal)
    try await client.uploadFile(localURL: smallLocal, to: "\(base)/你好-hello.txt") { _ in }
    assert(try await client.exists(path: "\(base)/你好-hello.txt"), "A7 upload small (Chinese name)")

    let emptyLocal = tmp.appendingPathComponent("ops_empty_\(UUID().uuidString)")
    try Data().write(to: emptyLocal)
    try await client.uploadFile(localURL: emptyLocal, to: "\(base)/empty.bin") { _ in }
    assert(try await client.exists(path: "\(base)/empty.bin"), "A8 upload empty file (0 bytes)")

    var rng = SystemRandomNumberGenerator()
    let bigData = Data((0..<(2 * 1024 * 1024)).map { _ in UInt8.random(in: 0...255, using: &rng) })
    let bigLocal = tmp.appendingPathComponent("ops_big_\(UUID().uuidString).bin")
    try bigData.write(to: bigLocal)
    try await client.uploadFile(localURL: bigLocal, to: "\(base)/dirA/big.bin") { _ in }
    assert(try await client.exists(path: "\(base)/dirA/big.bin"), "A9 upload 2MB random")

    print("▶ A10. fast upload (秒传: same md5 re-precreate)...")
    let fastStart = Date()
    try await client.uploadFile(localURL: bigLocal, to: "\(base)/dirA/dirB/big-fast.bin") { _ in }
    let fastElapsed = Date().timeIntervalSince(fastStart)
    assert(try await client.exists(path: "\(base)/dirA/dirB/big-fast.bin"), "A10 fast upload landed (\(String(format: "%.1f", fastElapsed))s)")

    print("▶ A11. listDirectory names/sizes/etag format...")
    let rootList = try await client.listDirectory(path: base)
    assert(rootList.contains(where: { $0.displayName == "你好-hello.txt" }), "A11 root listing contains Chinese-named file")
    assert(rootList.contains(where: { $0.displayName == "empty.bin" && $0.contentLength == 0 }), "A12 empty file listed with size 0")
    let dirAList = try await client.listDirectory(path: "\(base)/dirA")
    let bigItem = dirAList.first(where: { $0.displayName == "big.bin" })
    assert(bigItem?.contentLength == Int64(bigData.count), "A13 2MB file listed with correct size")
    if let etag = bigItem?.etag {
        assert(etag.hasPrefix("\"") && etag.hasSuffix("\""), "A14 etag is quoted strong tag: \(etag)")
    } else { assert(false, "A14 etag present for file item") }
    assert(dirAList.contains(where: { $0.displayName == "dirB" && $0.isDirectory }), "A15 subdirectory listed as directory")

    print("▶ A12. downloadFile full byte-equality...")
    let dlSmall = tmp.appendingPathComponent("ops_dl_small_\(UUID().uuidString)")
    try await client.downloadFile(path: "\(base)/你好-hello.txt", to: dlSmall) { _ in }
    assert((try Data(contentsOf: dlSmall)) == smallData, "A16 download small byte-equal")
    let dlBig = tmp.appendingPathComponent("ops_dl_big_\(UUID().uuidString)")
    try await client.downloadFile(path: "\(base)/dirA/big.bin", to: dlBig) { _ in }
    assert((try Data(contentsOf: dlBig)) == bigData, "A17 download 2MB byte-equal")

    print("▶ A13. downloadRange head/mid/tail/single...")
    let head = try await client.downloadRange(path: "\(base)/dirA/big.bin", range: 0...99)
    assert(head == bigData.subdata(in: 0..<100), "A18 Range head [0,99]")
    let mid = try await client.downloadRange(path: "\(base)/dirA/big.bin", range: 1_000_000...1_001_023)
    assert(mid == bigData.subdata(in: 1_000_000..<1_001_024), "A19 Range mid [1MB,1MB+1023]")
    let tail = try await client.downloadRange(path: "\(base)/dirA/big.bin", range: Int64(bigData.count - 512)...Int64(bigData.count - 1))
    assert(tail == bigData.suffix(512), "A20 Range tail 512 bytes")
    let single = try await client.downloadRange(path: "\(base)/dirA/big.bin", range: 123456...123456)
    assert(single.count == 1 && single[0] == bigData[123456], "A21 Range single byte")

    print("▶ A14. move rename / cross-dir...")
    try await client.move(from: "\(base)/你好-hello.txt", to: "\(base)/renamed-你好.txt")
    assert(try await !client.exists(path: "\(base)/你好-hello.txt"), "A22 old path gone after rename")
    assert(try await client.exists(path: "\(base)/renamed-你好.txt"), "A23 new path exists after rename")
    try await client.move(from: "\(base)/renamed-你好.txt", to: "\(base)/dirA/dirB/moved-你好.txt")
    assert(try await client.exists(path: "\(base)/dirA/dirB/moved-你好.txt"), "A24 cross-directory move")

    print("▶ A15. copy cross-dir + content verify...")
    try await client.copy(from: "\(base)/dirA/big.bin", to: "\(base)/dirA/dirB/big-copy.bin")
    assert(try await client.exists(path: "\(base)/dirA/dirB/big-copy.bin"), "A25 server-side copy landed")
    let dlCopy = tmp.appendingPathComponent("ops_dl_copy_\(UUID().uuidString)")
    try await client.downloadFile(path: "\(base)/dirA/dirB/big-copy.bin", to: dlCopy) { _ in }
    assert((try Data(contentsOf: dlCopy)) == bigData, "A26 copied file byte-equal")

    print("▶ A16. delete file / recursive dir / negative paths...")
    try await client.delete(path: "\(base)/dirA/dirB/big-copy.bin")
    assert(try await !client.exists(path: "\(base)/dirA/dirB/big-copy.bin"), "A27 delete file")
    try await client.delete(path: "\(base)/dirA")
    assert(try await !client.exists(path: "\(base)/dirA"), "A28 recursive delete dirA")
    await expectThrow("A29 download nonexistent throws") { try await client.downloadFile(path: "\(base)/gone.txt", to: tmp.appendingPathComponent("x")) { _ in } }
    // 百度 filemanager 删除是幂等的：删除不存在路径返回 errno 0（实测确认），
    // 与 WebDAV 的 404 语义不同。验证幂等成功且目标确实不存在。
    try await client.delete(path: "\(base)/gone.txt")
    assert(try await !client.exists(path: "\(base)/gone.txt"), "A30 delete nonexistent is idempotent (Baidu semantics, differs from WebDAV 404)")

    // 清理 A 部分临时文件
    for u in [smallLocal, emptyLocal, bigLocal, dlSmall, dlBig, dlCopy] { try? fm.removeItem(at: u) }
    try await client.delete(path: base)
    assert(try await !client.exists(path: base), "A31 raw test root fully cleaned")

    // ━━━ Part B: VFS 直连映射（非加密）+ 缓存 ━━━
    print("▶ B1. Direct-mapping vault on Baidu backend...")
    let vfs = VirtualFileSystem.shared
    vfs.configureStorage(client: client)
    let vaultName = "ops-live-dm-\(UUID().uuidString.prefix(8))"
    let vaultId = try await vfs.initializeVaultWithoutEncryption(name: vaultName, storagePath: "/")
    assert(!vaultId.isEmpty, "B1 direct-mapping vault initialized: \(vaultId)")

    print("▶ B2. VFS upload + cache assertions...")
    let docText = "VFS direct-mapping cache verification \(Date())\n"
    let docData = Data(docText.utf8)
    let docLocal = tmp.appendingPathComponent("ops_doc_\(UUID().uuidString).txt")
    try docData.write(to: docLocal)
    let docItem = try await vfs.uploadFile(localURL: docLocal, name: "doc1.txt", parentId: "ROOT")
    assert(docItem.name == "doc1.txt" && docItem.size == Int64(docData.count), "B2 VFS upload returns correct item")
    let cache = CacheManager.forVault(vaultId)
    assert(cache.isCached(fileId: docItem.id), "B3 upload populated vault cache")
    assert((try Data(contentsOf: cache.localPath(for: docItem.id))) == docData, "B4 cached bytes equal upload")
    let fetched = try vfs.getItem(id: docItem.id)
    assert(fetched?.localPath == cache.localPath(for: docItem.id).path, "B5 getItem localPath points at cache")

    print("▶ B3. VFS createDirectory / list / download / readRange...")
    let folderItem = try await vfs.createDirectory(name: "SubFolder", parentId: "ROOT")
    assert(folderItem.isDirectory, "B6 VFS createDirectory")
    let rootItems = try await vfs.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
    assert(rootItems.contains(where: { $0.name == "doc1.txt" }) && rootItems.contains(where: { $0.name == "SubFolder" }), "B7 VFS remote listing")
    let dlDoc = tmp.appendingPathComponent("ops_vfs_dl_\(UUID().uuidString)")
    try await vfs.downloadFile(fileId: docItem.id, to: dlDoc)
    assert((try Data(contentsOf: dlDoc)) == docData, "B8 VFS download byte-equal")
    let r = try await vfs.readRange(fileId: docItem.id, range: 0...min(10, Int64(docData.count - 1)))
    assert(r == docData.subdata(in: 0..<(min(10, docData.count - 1) + 1)), "B9 VFS readRange byte-equal")

    print("▶ B4. VFS move / copy / delete...")
    let movedDoc = try await vfs.moveItem(itemId: docItem.id, newParentId: folderItem.id, newName: "doc-moved.txt")
    assert(movedDoc.name == "doc-moved.txt", "B10 VFS move+rename")
    let copiedDoc = try await vfs.copyItem(itemId: movedDoc.id, newParentId: "ROOT", newName: "doc-copy.txt")
    assert(copiedDoc.name == "doc-copy.txt", "B11 VFS copy")
    try await vfs.delete(itemId: copiedDoc.id)
    let afterDel = try await vfs.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
    assert(!afterDel.contains(where: { $0.name == "doc-copy.txt" }), "B12 VFS delete removed from listing")

    print("▶ B5. cleanup...")
    vfs.lock()
    try? fm.removeItem(at: docLocal)
    try? fm.removeItem(at: dlDoc)
    try await client.delete(path: "/\(vaultId)")
    assert(try await !client.exists(path: "/\(vaultId)"), "B13 direct-mapping vault fully cleaned")

    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🎉 ALL \(passed) BaiduPan Operations LIVE assertions passed!")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
}
