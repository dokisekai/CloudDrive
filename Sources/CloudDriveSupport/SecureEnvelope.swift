//
//  SecureEnvelope.swift
//  CloudDriveSupport
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  统一的本地数据加密原语：AES.GCM 加解密，
//  v2 密钥为随机 AES 密钥，置于本机登录 Keychain 中的签名应用 ACL；v1 UUID 仅用于兼容解密。
//  供 credentials.db / baidupan.db / registry.db 等所有持久层复用。
//
//  安全模型（DEF-015 fail-closed 修复）：
//  - IOPlatformUUID 不可读时**绝不**回退到常量派生弱密钥（旧 fail-open 已废弃）；
//    密钥不可用时 encrypt/decrypt 返回 nil，加密通道关闭，调用方按「本机不可解密」处理。
//  - 失败路径一次性 Logger.error（仅级别摘要，禁打 uuid 原值/派生材料/明文，G-H.4）。
//

import Foundation
import CryptoKit
import IOKit
import Security

/// SecureEnvelope 加密失败时抛出的错误（fail-closed 语义）
public enum SecureEnvelopeError: Error {
    /// IOPlatformUUID 不可读，无法派生本机绑定密钥（加密通道关闭）
    case keyUnavailable
}

public enum SecureEnvelope {

    // MARK: - 密钥派生（进程内派生一次后冻结；测试可通过 _resetKeyForTesting 重置）

    private static var _key: SymmetricKey?
    private static let _keyLock = NSLock()
    private static let magic = Data([0x43,0x44,0x45,0x32,0x00,0x6b,0x65,0x79])
    private static let keyService = "net.aabg.CloudDrive.secure-envelope.v2"

    // In a real app, use the shared signed-application ACL in the login Keychain and a randomly
    // generated, non-synchronizable AES key. Never derive new keys from device ID.
    // The test runner has no production app group; its injected fixture key is
    // intentionally separate, deterministic only for synthetic regression data.
    private static func protectedKey(create: Bool) -> SymmetricKey? {
        _keyLock.lock()
        defer { _keyLock.unlock() }
        if let cached = _key { return cached }
        if ProcessInfo.processInfo.processName == "CloudDriveTestsRunner" {
            guard let fixture = _platformUUIDProvider() else {
                Logger.shared.error(.database, "SecureEnvelope: IOPlatformUUID unavailable in isolated fixture")
                return nil
            }
            let k = SymmetricKey(data: SHA256.hash(data: Data(("fixture-only-v2|" + fixture).utf8)))
            _key = k; return k
        }
        // The current macOS-style App Group cannot be used as a data-protection
        // keychain group without provisioning. Instead use the protected login
        // Keychain with an ACL explicitly trusting this signed app and its embedded
        // File Provider executable, verified on separate signed sandbox processes.
        guard let shared = CloudDrivePaths.appGroupSharedDirectory else { return nil }
        let marker = shared.appendingPathComponent("envelope-v2-key.initialized")
        let query: [String:Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keyService,
            kSecAttrAccount as String: "envelope-key"
        ]
        func readKey() -> (OSStatus, Data?) {
            var q = query; q[kSecReturnData as String] = true; q[kSecMatchLimit as String] = kSecMatchLimitOne
            q[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
            var result: CFTypeRef?
            let status = SecItemCopyMatching(q as CFDictionary, &result)
            return (status, result as? Data)
        }
        var (status, bytes) = readKey()
        if status == errSecItemNotFound {
            // A missing key must never silently replace a previously initialized
            // key: it would strand all v2 records. Decryption does not create keys.
            guard create, !FileManager.default.fileExists(atPath: marker.path) else {
                Logger.shared.error(.database, "SecureEnvelope: existing protected key missing; no replacement generated")
                return nil
            }
            var generated = Data(count: 32)
            let randomStatus = generated.withUnsafeMutableBytes { buffer in
                SecRandomCopyBytes(kSecRandomDefault, buffer.count, buffer.baseAddress!)
            }
            guard randomStatus == errSecSuccess else { return nil }
            let currentBundle = Bundle.main.bundleURL
            let appURL: URL
            if currentBundle.pathExtension == "appex" {
                appURL = currentBundle.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            } else { appURL = currentBundle }
            guard appURL.pathExtension == "app",
                  let mainExecutable = Bundle(url:appURL)?.executableURL,
                  let extensionExecutable = Bundle(url:appURL.appendingPathComponent("Contents/PlugIns/CloudDriveFileProvider.appex"))?.executableURL else {
                Logger.shared.error(.database, "SecureEnvelope: signed application pair unavailable")
                return nil
            }
            var trusted: [SecTrustedApplication] = []
            for executable in [mainExecutable, extensionExecutable] {
                var application: SecTrustedApplication?
                let result = SecTrustedApplicationCreateFromPath(executable.path, &application)
                guard result == errSecSuccess, let application else { return nil }
                trusted.append(application)
            }
            var access: SecAccess?
            guard SecAccessCreate("CloudDrive envelope key" as CFString, trusted as CFArray, &access) == errSecSuccess, let access else { return nil }
            var q = query; q[kSecValueData as String] = generated; q[kSecAttrAccess as String] = access
            let added = SecItemAdd(q as CFDictionary, nil)
            guard added == errSecSuccess || added == errSecDuplicateItem else {
                Logger.shared.error(.database, "SecureEnvelope: protected Keychain key creation failed (status \(added))")
                return nil
            }
            // Read winner after a possible cross-process race; no overwrite.
            (status, bytes) = readKey()
        }
        guard status == errSecSuccess, let bytes, bytes.count == 32 else {
            Logger.shared.error(.database, "SecureEnvelope: protected Keychain key unavailable (status \(status))")
            return nil
        }
        if create && !FileManager.default.fileExists(atPath: marker.path) {
            do {
                try Data("v2".utf8).write(to: marker, options: .withoutOverwriting)
                try FileManager.default.setAttributes([.posixPermissions:0o600], ofItemAtPath:marker.path)
            } catch {
                guard FileManager.default.fileExists(atPath: marker.path) else { return nil }
            }
        }
        let k = SymmetricKey(data: bytes)
        // Cache newly generated/read key only with persistent marker, preventing
        // any v2 write from bypassing the key-loss guard.
        if FileManager.default.fileExists(atPath: marker.path) { _key=k }
        return k
    }

    /// Upgrade admission must never create a Keychain item, cache a key,
    /// prompt, touch the group marker or invoke Logger/CloudDrivePaths.
    /// Authenticate only existing v2 registry envelopes and return their
    /// plaintext to the caller for in-memory validation.
    public static func decryptExistingRegistryForUpgrade(_ encoded: String, groupDirectory: URL) -> String? {
        guard FileManager.default.fileExists(atPath: groupDirectory.appendingPathComponent("envelope-v2-key.initialized").path),
              let combined = Data(base64Encoded: encoded), combined.starts(with: magic) else { return nil }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keyService,
            kSecAttrAccount as String: "envelope-key",
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
            kSecUseAuthenticationUI as String: kSecUseAuthenticationUIFail
        ]
        var result: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let bytes = result as? Data, bytes.count == 32,
              let sealed = try? AES.GCM.SealedBox(combined: Data(combined.dropFirst(magic.count))),
              let plain = try? AES.GCM.open(sealed, using: SymmetricKey(data: bytes), authenticating: Data()) else { return nil }
        return String(data: plain, encoding: .utf8)
    }

    public static var isKeyAvailable: Bool { protectedKey(create: false) != nil }
    internal static var _platformUUIDProvider: () -> String? = { platformUUID() }
    internal static func _resetKeyForTesting() {
        _keyLock.lock(); defer { _keyLock.unlock() }; _key = nil
    }

    // Legacy UUID-derived AES key is read-only, solely to recover v1 envelopes.
    private static var legacyKey: SymmetricKey? {
        guard let uuid = _platformUUIDProvider() else { return nil }
        return SymmetricKey(data: SHA256.hash(data: Data((uuid + "|net.aabg.CloudDrive.secure-envelope").utf8)))
    }
    public static func isVersion2(_ encoded: String) -> Bool {
        Data(base64Encoded: encoded)?.starts(with: magic) == true
    }

    private static func platformUUID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        defer { IOObjectRelease(service) }
        guard service != 0,
              let prop = IORegistryEntryCreateCFProperty(service, "IOPlatformUUID" as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue(),
              let uuid = prop as? String, !uuid.isEmpty else {
            return nil
        }
        return uuid
    }

    // MARK: - Data 级

    public static func encrypt(_ plain: Data, context: String = "") -> Data? {
        guard let key = protectedKey(create: true), let sealed = try? AES.GCM.seal(plain, using: key, authenticating: Data(context.utf8)), let combined = sealed.combined else { return nil }
        return magic + combined
    }
    public static func decrypt(_ combined: Data, context: String = "") -> Data? {
        if combined.starts(with: magic) {
            guard let key = protectedKey(create: false), let sealed = try? AES.GCM.SealedBox(combined: Data(combined.dropFirst(magic.count))) else { return nil }
            return try? AES.GCM.open(sealed, using: key, authenticating: Data(context.utf8))
        }
        guard let legacyKey, let sealed = try? AES.GCM.SealedBox(combined: combined) else { return nil }
        return try? AES.GCM.open(sealed, using: legacyKey)
    }
    public static func encrypt(_ plain: String, context: String = "") -> String? {
        encrypt(Data(plain.utf8), context: context)?.base64EncodedString()
    }
    public static func decrypt(_ base64: String, context: String = "") -> String? {
        guard let combined = Data(base64Encoded: base64), let plain = decrypt(combined, context: context) else { return nil }
        return String(data:plain, encoding:.utf8)
    }
}
