import CloudDriveContracts
import CloudDriveSupport
//
//  VFSEncryption.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  虚拟文件系统加密实现 (Powered by CryptomatorCryptoLib)
//

import Foundation
import CryptomatorCryptoLib

/// VFS 加密管理器 - 使用 Cryptomator 官方加密库
public class VFSEncryption {
    // 我们在此使用 SIV-GCM 方案作为 Cryptomator 默认格式
    private let scheme: CryptorScheme = .sivGcm

    public init() {}

    // MARK: - Key Management

    /// 生成新的主密钥 (Masterkey) 及其原始字节。
    ///
    /// 主密钥由 CryptomatorCryptoLib 内置工厂创建为安全随机字节（AES256 + MAC256 = 64 字节）。
    /// **不**在此处做密码派生——密码派生由 `MasterkeyFile.lock/unlock` 承担（PBKDF2 在密钥文件层完成）。
    /// 旧签名 `generateMasterKey(password:)` 的 `password` 形参从未被使用（DEF-026 ③），已废弃委托至本方法。
    public func generateMasterKey() throws -> (key: Masterkey, raw: Data) {
        let newMasterkey = try Masterkey.createNew()
        let rawData = Data(newMasterkey.rawKey)
        return (newMasterkey, rawData)
    }

    /// 从原始字节恢复主密钥（rawKey = 64 字节 = AES256 主密钥 + MAC256）。
    ///
    /// 旧签名 `deriveMasterKey(password:salt:)` 中 `salt` 形参实为 64 字节 rawKey、`password` 从未被使用（DEF-026 ③）。
    /// 本方法如实反映「从 rawKey 恢复」语义。
    public func recoverMasterKey(rawKey: Data) throws -> Masterkey {
        guard rawKey.count == 64 else {
            throw VFSError.encryptionFailed
        }
        return try Masterkey.createFromRaw(rawKey: [UInt8](rawKey))
    }

    /// 旧版 API：生成主密钥。`password` 形参从未被使用，已废弃。
    @available(*, deprecated, message: "password 形参从未被使用；改用 generateMasterKey()。密码派生由 MasterkeyFile.lock/unlock 承担。")
    public func generateMasterKey(password: String) throws -> (key: Masterkey, raw: Data) {
        return try generateMasterKey()
    }

    /// 旧版 API：派生主密钥。`salt` 形参实为 64 字节 rawKey、`password` 从未被使用，已废弃。
    @available(*, deprecated, message: "salt 形参实为 64 字节 rawKey、password 从未被使用；改用 recoverMasterKey(rawKey:)。")
    public func deriveMasterKey(password: String, salt: Data) throws -> Masterkey {
        return try recoverMasterKey(rawKey: salt)
    }

    // MARK: - File Content Encryption

    /// 加密文件内容
    public func encryptFileContent(data: Data, key: Masterkey) async throws -> Data {
        let tempCryptor = Cryptor(masterkey: key, scheme: scheme)
        return try await withSecureTempURLs(firstLabel: "clear", secondLabel: "cipher") { cleartextURL, ciphertextURL in
            // 明文落盘：独占子目录内（0700），文件 0600（DEF-026 ① 修复）
            try data.write(to: cleartextURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cleartextURL.path)
            VFSEncryption.secureTempCreatedURLReporter?(cleartextURL)
            // cryptolib 仅提供 URL 流式内容加解密（无 Data→Data 内存接口），临时文件机制不可消除
            try await tempCryptor.encryptContent(from: cleartextURL, to: ciphertextURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ciphertextURL.path)
            return try Data(contentsOf: ciphertextURL)
        }
    }

    /// 解密文件内容
    public func decryptFileContent(data: Data, key: Masterkey) async throws -> Data {
        let tempCryptor = Cryptor(masterkey: key, scheme: scheme)
        return try await withSecureTempURLs(firstLabel: "cipher", secondLabel: "clear") { ciphertextURL, cleartextURL in
            try data.write(to: ciphertextURL)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: ciphertextURL.path)
            try await tempCryptor.decryptContent(from: ciphertextURL, to: cleartextURL)
            // 解密后的明文落盘（敏感）—— 0600 权限（DEF-026 ① 修复）
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: cleartextURL.path)
            VFSEncryption.secureTempCreatedURLReporter?(cleartextURL)
            return try Data(contentsOf: cleartextURL)
        }
    }

    /// Stream into a private sibling staging file. Only publish completed
    /// authenticated output; cancellation and stream errors preserve the old target.
    public func decryptFile(from sourceCiphertextURL: URL, to destinationCleartextURL: URL, key: Masterkey) async throws {
        let tempCryptor = Cryptor(masterkey: key, scheme: scheme)
        try await withVerifiedOutput(destinationCleartextURL) { staged in
            try await tempCryptor.decryptContent(from: sourceCiphertextURL, to: staged)
        }
    }

    public func encryptFile(from sourceCleartextURL: URL, to destinationCiphertextURL: URL, key: Masterkey) async throws {
        let tempCryptor = Cryptor(masterkey: key, scheme: scheme)
        try await withVerifiedOutput(destinationCiphertextURL) { staged in
            try await tempCryptor.encryptContent(from: sourceCleartextURL, to: staged)
        }
    }

    private func withVerifiedOutput(_ destination: URL, _ body: (URL) async throws -> Void) async throws {
        try Task.checkCancellation()
        let fm = FileManager.default
        let parent = destination.deletingLastPathComponent()
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let stage = parent.appendingPathComponent(".clouddrive-crypto-" + UUID().uuidString)
        guard fm.createFile(atPath: stage.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw VFSError.encryptionFailed
        }
        defer { Self.secureTempCleanup(stage) }
        try await body(stage)
        try Task.checkCancellation()
        if fm.fileExists(atPath: destination.path) {
            _ = try fm.replaceItemAt(destination, withItemAt: stage)
        } else {
            try fm.moveItem(at: stage, to: destination)
        }
    }

    // MARK: - Directory ID Encryption

    /// 加密目录 ID
    public func encryptDirectoryId(_ dirId: String, key: Masterkey) throws -> String {
        let tempCryptor = Cryptor(masterkey: key, scheme: scheme)
        // 目录 ID 本身加密不需要另一个 dirId
        let targetDirId = dirId.data(using: .utf8)!
        return try tempCryptor.encryptDirId(targetDirId)
    }

    // MARK: - Generic Encryption/Decryption

    /// 加密任意数据
    public func encrypt(data: Data, key: Masterkey) async throws -> Data {
        return try await encryptFileContent(data: data, key: key)
    }

    /// 解密任意数据
    public func decrypt(data: Data, key: Masterkey) async throws -> Data {
        return try await decryptFileContent(data: data, key: key)
    }

    // MARK: - Secure Temp Infrastructure (DEF-026 ① 修复 / O-2)

    /// 安全临时文件对助手（O-2 收口）：
    /// - 在独占子目录 `temporaryDirectory/<bundle-id>-vfsCrypto/`（0700，首用惰性创建 + >1h 残留惰性清扫）下分配双 UUID URL；
    /// - defer 清理失败按 O-2 语义：重试一次，仍失败则 🟥 error 日志 + 返回成功（不抛错，保洁失败不惩罚加解密成功）；
    /// - cryptolib 仅提供 URL 流式内容加解密（事实 F4），临时文件机制不可消除，本助手收敛其安全处置。
    private func withSecureTempURLs<T>(
        firstLabel: String,
        secondLabel: String,
        _ body: (URL, URL) async throws -> T
    ) async throws -> T {
        let root = try Self.ensureSecureTempRoot()
        let firstURL = root.appendingPathComponent("\(firstLabel)_\(UUID().uuidString)")
        let secondURL = root.appendingPathComponent("\(secondLabel)_\(UUID().uuidString)")
        defer {
            Self.secureTempCleanup(firstURL)
            Self.secureTempCleanup(secondURL)
        }
        return try await body(firstURL, secondURL)
    }

    private static var sweepDone = false
    private static let sweepLock = DispatchQueue(label: "CloudDriveCrypto.vfsCrypto.secureTemp.sweep")

    /// 返回安全临时目录根。默认 `temporaryDirectory/<bundle-id>-vfsCrypto/`（0700，首用惰性创建 + >1h 残留惰性清扫）。
    /// 测试可通过 `secureTempRootOverride` 注入隔离根（AD-13 O-2 internal 钩子先例）。
    private static func ensureSecureTempRoot() throws -> URL {
        if let override = secureTempRootOverride {
            return override
        }
        let base = FileManager.default.temporaryDirectory
        let bundleId = Bundle.main.bundleIdentifier ?? "CloudDrive"
        let dir = base.appendingPathComponent("\(bundleId)-vfsCrypto")
        if !FileManager.default.fileExists(atPath: dir.path) {
            // 首用惰性创建独占子目录（0700）；🟡-1 R1：创建失败 fail-closed（拒绝在权限未保证的目录下落盘）
            do {
                try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            } catch {
                logError(.system, "🟥 [VFSEncryption] Secure temp root creation failed: \(dir.lastPathComponent) — \(error)")
                throw error
            }
        } else {
            // 🟡-2 R1：已存在目录幂等强制 0700（旧版本遗留/预创建权限更松场景）
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
        }
        // 首用惰性清扫 >1h 残留（O-2 确定性收口：进程崩溃残留兜底）
        sweepLock.sync {
            if !sweepDone {
                sweepDone = true
                sweepStaleSecureTempFiles(in: dir)
            }
        }
        return dir
    }

    /// 清扫独占子目录内修改时间超过 1 小时的残留临时文件（崩溃恢复兜底）。
    private static func sweepStaleSecureTempFiles(in dir: URL) {
        let threshold = Date().addingTimeInterval(-3600)
        guard let contents = try? FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: [.contentModificationDateKey], options: [.skipsHiddenFiles]) else {
            return
        }
        for url in contents {
            let mods = (try? url.resourceValues(forKeys: [.contentModificationDateKey])) ?? URLResourceValues()
            if let mtime = mods.contentModificationDate, mtime < threshold {
                try? FileManager.default.removeItem(at: url)
            }
        }
    }

    /// 清理单个安全临时文件（O-2 语义）：默认 `FileManager.removeItem`；失败重试一次；仍失败则 🟥 error 日志 + 返回成功。
    /// 日志仅含 UUID 文件名，无机密（文件名本身不泄露明文内容）。
    private static func secureTempCleanup(_ url: URL) {
        // 文件已不存在视为清理成功（幂等，避免对未写入的 URL 误报）
        if FileManager.default.fileExists(atPath: url.path) == false {
            return
        }
        let remover: (URL) throws -> Void = secureTempRemovalHook ?? { url in
            try FileManager.default.removeItem(at: url)
        }
        do {
            try remover(url)
        } catch {
            // O-2：清理失败重试一次
            do {
                try remover(url)
            } catch let finalError {
                // O-2：🟥 error 日志 + 返回成功（不抛错），保洁失败不惩罚加解密/解锁成功
                logError(.system, "🟥 [VFSEncryption] Secure temp cleanup failed (UUID filename only, no secret leaked via name): \(url.lastPathComponent) — \(finalError)")
                secureTempCleanupFailureReporter?(url, finalError)
            }
        }
    }

    // MARK: - Secure Temp Testing Hooks (internal, for CryptoSecureTempRegression)

    /// 测试钩子：覆盖安全临时目录根。nil = 默认 `temporaryDirectory/<bundle-id>-vfsCrypto/`。
    /// 仅供 `CryptoSecureTempRegression` 注入隔离根（T-3b/T-3c/T-3d 断言）。
    internal static var secureTempRootOverride: URL?

    /// 测试钩子：临时文件写入并 chmod 0600 后回调。
    /// 用于 T-3b（断言临时文件在独占子目录内）+ T-3d（快照 0600 权限）。
    internal static var secureTempCreatedURLReporter: ((URL) -> Void)?

    /// 测试钩子：覆盖清理动作。nil = `FileManager.removeItem`。测试注入抛错版本以触发 O-2 清理失败路径（T-3e）。
    internal static var secureTempRemovalHook: ((URL) throws -> Void)?

    /// 测试钩子：清理最终失败（重试一次后仍失败）回调。用于 T-3e 断言 O-2 🟥 日志可观测语义。
    internal static var secureTempCleanupFailureReporter: ((URL, Error) -> Void)?
}
