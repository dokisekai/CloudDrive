//
//  FetchProgressRegression.swift
//  CloudDriveTestsRunner
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-C.4.6: fetchContents 按需水合进度透传回归测试
//  验证 downloadConflictContent 的可选 progress 参数透传至底层 storageClient.downloadFile，
//  默认 nil 兼容旧调用形态，以及核心层在高频回调下不丢回调（节流属 appex 层职责）。
//

import Foundation
import CryptomatorCryptoLib
import CloudDriveContracts
import CloudDriveCrypto
import CloudDriveStorage
import CloudDriveVaultFormat
@testable import CloudDriveCore

/// Mock StorageClient：在 downloadFile 中按预设序列回调 progress，用于验证透传链路。
private final class FetchProgressMockStorage: StorageClient {
    var requiresETagForUpdate: Bool { true }
    var files: [String: Data] = [:]
    var tags: [String: String] = [:]
    /// downloadFile 内部按此序列逐个回调 progress 闭包。
    var progressSequence: [Double] = []

    func listDirectory(path: String) async throws -> [StorageResource] { return [] }

    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        _ = try await downloadFile(path: path, to: destinationURL, expectedETag: nil, progress: progress)
    }

    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        if let expectedETag, tags[path] != expectedETag {
            throw StorageError.serverError(statusCode: 412, message: "Revision changed")
        }
        guard let bytes = files[path] else { throw StorageError.notFound }
        try bytes.write(to: destinationURL)
        for fraction in progressSequence {
            progress(fraction)
        }
        return tags[path]
    }

    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        _ = try await uploadFile(localURL: localURL, to: remotePath, mode: .createIfAbsent, progress: progress)
    }

    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        files[remotePath] = try Data(contentsOf: localURL)
        tags[remotePath] = "\"mock-etag\""
        return tags[remotePath]
    }

    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func exists(path: String) async throws -> Bool { files[path] != nil }
}

/// REQ001-C.4.6 回归入口（由 main.swift 两处注册块调用）。
public func runFetchProgressRegressionTests() async throws {
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("[FetchProgress] Running fetchContents progress passthrough regressions")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    var passed = 0
    var failed = 0

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  [FetchProgress] PASS: \(name)")
            passed += 1
        } else {
            print("  [FetchProgress] FAIL: \(name)")
            failed += 1
        }
    }

    // --- 夹具：非加密直映射 VFS + mock 存储 ---
    let vfs = VirtualFileSystem(vaultId: "fetch-progress-vault")
    let storage = FetchProgressMockStorage()
    let payload = Data(repeating: 0xAB, count: 1024)
    let remotePath = "/test/file.bin"
    let expectedETag = "\"etag-abc\""
    storage.files[remotePath] = payload
    storage.tags[remotePath] = expectedETag
    storage.progressSequence = [0.3, 0.7, 1.0]
    vfs.configureStorage(client: storage)

    let tempDir = FileManager.default.temporaryDirectory
        .appendingPathComponent("fetch-progress-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }

    // ----------------------------------------------------
    // T-1: downloadConflictContent progress 透传
    // mock storageClient 按序列 [0.3, 0.7, 1.0] 回调 → 透传闭包收到同序列
    // ----------------------------------------------------
    print("\n--- T-1: progress passthrough (direct mapping) ---")
    do {
        let dest = tempDir.appendingPathComponent("t1.bin")
        var received: [Double] = []
        let etag = try await vfs.downloadConflictContent(
            fileId: "f1",
            remotePath: remotePath,
            to: dest,
            expectedETag: expectedETag,
            progress: { fraction in received.append(fraction) }
        )
        assert(etag == expectedETag, "T-1: downloadConflictContent returns correct ETag with progress closure")
        assert(received == [0.3, 0.7, 1.0], "T-1: progress closure receives exact sequence [0.3, 0.7, 1.0] (got \(received))")
        assert(FileManager.default.fileExists(atPath: dest.path), "T-1: downloaded file exists at destination")
    } catch {
        assert(false, "T-1: downloadConflictContent with progress threw unexpected error: \(error)")
    }

    // ----------------------------------------------------
    // T-2: 默认 nil 兼容（旧调用形态零改动编译通过 + 行为不变）
    // ----------------------------------------------------
    print("\n--- T-2: default nil compatibility ---")
    do {
        // T-2a: 带 expectedETag 但不传 progress（默认 nil）
        let dest2a = tempDir.appendingPathComponent("t2a.bin")
        let etag2a = try await vfs.downloadConflictContent(
            fileId: "f2",
            remotePath: remotePath,
            to: dest2a,
            expectedETag: nil
        )
        assert(etag2a == expectedETag, "T-2a: downloadConflictContent(expectedETag:nil) without progress returns correct ETag")
    } catch {
        assert(false, "T-2a: threw unexpected error: \(error)")
    }

    do {
        // T-2b: 便捷重载（无 expectedETag、无 progress）——旧调用形态完全不变
        let dest2b = tempDir.appendingPathComponent("t2b.bin")
        let etag2b = try await vfs.downloadConflictContent(
            fileId: "f3",
            remotePath: remotePath,
            to: dest2b
        )
        assert(etag2b == expectedETag, "T-2b: convenience overload (no expectedETag, no progress) returns correct ETag")
    } catch {
        assert(false, "T-2b: convenience overload threw unexpected error: \(error)")
    }

    // ----------------------------------------------------
    // T-3: 核心透传完整性——高频回调下核心层不丢回调
    // 节流属 appex 层职责（FileProviderExtension+FetchContents.swift 内联 150ms 节流），
    // 核心层（VirtualFileSystem+Operations.swift）必须无遗漏转发全部回调。
    // D-1: 节流器内联在 appex 层不可从 CloudDriveCoreTests 动态测试，
    //      此处验证核心透传无丢帧 + 尾值 1.0 可达；appex 节流逻辑由静态审查覆盖。
    // ----------------------------------------------------
    print("\n--- T-3: core passthrough integrity under rapid callbacks ---")
    do {
        storage.progressSequence = (0..<200).map { Double($0) / 199.0 }  // 0.0...1.0 inclusive, 200 callbacks
        let dest3 = tempDir.appendingPathComponent("t3.bin")
        var received: [Double] = []
        _ = try await vfs.downloadConflictContent(
            fileId: "f4",
            remotePath: remotePath,
            to: dest3,
            expectedETag: nil,
            progress: { fraction in received.append(fraction) }
        )
        assert(received.count == 200, "T-3: core forwards ALL 200 rapid callbacks without loss (throttle is appex job, got \(received.count))")
        assert(received.last == 1.0, "T-3: final callback value 1.0 is forwarded to closure (tail must reach)")
        assert(received.first == 0.0, "T-3: first callback value 0.0 is forwarded to closure (head must reach)")
    } catch {
        assert(false, "T-3: rapid callback test threw unexpected error: \(error)")
    }

    // ----------------------------------------------------
    // T-4: ETag 不匹配时 412 透传不受 progress 影响
    // ----------------------------------------------------
    print("\n--- T-4: 412 precondition failure passthrough with progress ---")
    do {
        let dest4 = tempDir.appendingPathComponent("t4.bin")
        _ = try await vfs.downloadConflictContent(
            fileId: "f5",
            remotePath: remotePath,
            to: dest4,
            expectedETag: "\"wrong-etag\"",
            progress: { _ in }
        )
        assert(false, "T-4: expected 412 but download succeeded")
    } catch let error as StorageError {
        assert(error.isPreconditionFailure, "T-4: 412 precondition failure preserved when progress closure is supplied")
    } catch {
        assert(false, "T-4: expected StorageError 412 but got \(error)")
    }

    // ----------------------------------------------------
    // DEF-166 / T-5: 加密 vault 夹具下 downloadConflictContent progress 透传动态断言
    //   覆盖 VirtualFileSystem+Operations.swift:55-56 加密分支 `format.downloadFile(...progress: progress)` 透传行
    //   （T-1~T-4 全走非加密 storageClient.downloadFile 路径，本项补加密路径动态覆盖；卡面 L547/L516 为旧行号）。
    //   夹具：真 CryptomatorFormat + LocalStorageClient + VFSEncryption.encryptFile 预置有效密文（镜像
    //   CryptomatorRandomAccessRegression:105-124 round-trip 范式 + EncryptedVFSDeleteTombstoneRegression:266-273
    //   @testable 直设 cryptomatorFormat/isEncryptedVault 接线，免 unlockVault DB/keychain/masterkey 文件重副作用）。
    //   透传链：LocalStorageClient.downloadFile progress(1.0) → CryptomatorFormat L660/L662 progress?($0*0.9)=0.9
    //   → CryptomatorFormat L686 尾帧 progress?(1.0)（缓释：尾帧既有，保证终值 1.0 可达）。
    //   期望序列 [0.9, 1.0]：0.9 证 L56 透传抵达 storage 层回调（非仅尾帧），1.0 证尾帧缓释。
    // ----------------------------------------------------
    print("\n--- T-5: encrypted vault progress passthrough (CryptomatorFormat branch) ---")
    do {
        // 加密夹具：生成主密钥 + 预置有效密文到磁盘（encryptFile 经 Cryptor.encryptContent，与 format.downloadFile
        // 的 cryptor.decryptContent 同 Cryptor 类同 key/scheme 对称，round-trip 成立）
        let encEncryption = VFSEncryption()
        let (encMasterKey, _) = try encEncryption.generateMasterKey()
        let encStorageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("fetch-progress-enc-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: encStorageDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: encStorageDir) }

        let plaintext = Data(repeating: 0xCD, count: 4096)
        let plainURL = encStorageDir.appendingPathComponent("plain.bin")
        let cipherURL = encStorageDir.appendingPathComponent("encrypted.c9r")
        try plaintext.write(to: plainURL)
        try await encEncryption.encryptFile(from: plainURL, to: cipherURL, key: encMasterKey)

        // 装配加密 VFS（@testable 直设内部成员，镜像 EncryptedVFSDeleteTombstoneRegression:270-273 生产装配）
        let encStorage = LocalStorageClient()
        let encFormat = CryptomatorFormat(masterkey: encMasterKey, storageClient: encStorage, basePath: encStorageDir.path)
        let encVfs = VirtualFileSystem(vaultId: "fetch-progress-enc-vault")
        encVfs.configureStorage(client: encStorage)
        encVfs.cryptomatorFormat = encFormat
        encVfs.isEncryptedVault = true

        assert(encVfs.isEncrypted, "T-5: 加密夹具 VFS isEncrypted==true（加密分支激活，否则透传断言无意义）")
        assert(encVfs.cryptomatorFormat != nil, "T-5: 加密夹具 VFS cryptomatorFormat 已装配")

        let dest5 = tempDir.appendingPathComponent("t5-decrypted.bin")
        var received: [Double] = []
        let etag5 = try await encVfs.downloadConflictContent(
            fileId: "enc-f1",
            remotePath: cipherURL.path,
            to: dest5,
            expectedETag: nil,
            progress: { fraction in received.append(fraction) }
        )
        // LocalStorageClient 无 ETag → CryptomatorFormat.downloadFile 返回 nil（加密路径不验 ETag，重点=progress）
        assert(etag5 == nil, "T-5: 加密 downloadConflictContent 返回 nil ETag（LocalStorageClient 无 ETag，非重点仅防回归）")
        assert(!received.isEmpty, "T-5: 加密分支 progress 闭包被调用（L56 format.downloadFile 透传激活）")
        assert(received.contains(0.9), "T-5: 加密分支透传 storage 层回调×0.9（CryptomatorFormat L660/L662 progress?($0*0.9) 经 L56 透传抵达闭包，got \(received))")
        assert(received.last == 1.0, "T-5: 加密分支尾帧 progress?(1.0) 抵达闭包（CryptomatorFormat L686 缓释，got \(received))")
        assert(received == [0.9, 1.0], "T-5: 加密分支 progress 序列==[0.9, 1.0]（storage 1.0→format×0.9→尾帧 1.0，got \(received))")
        // round-trip 完整性：解密落盘内容==原文（证 downloadConflictContent 确经 format.downloadFile 端到端解密，非 stub）
        let decrypted = try Data(contentsOf: dest5)
        assert(decrypted == plaintext, "T-5: 解密内容==原文（round-trip 成功，证经 CryptomatorFormat.downloadFile 解密落盘）")
        assert(FileManager.default.fileExists(atPath: dest5.path), "T-5: 解密文件落盘于目标路径")
    } catch {
        assert(false, "T-5: encrypted downloadConflictContent threw unexpected error: \(error)")
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    if failed == 0 {
        print("[FetchProgress] ALL regressions passed (\(passed) checks)")
    } else {
        print("[FetchProgress] FAILED (\(passed) passed, \(failed) failed)")
        exit(1)
    }
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
}
