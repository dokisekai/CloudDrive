import CloudDriveContracts
import CloudDriveSupport
import Foundation
import Security
import CryptomatorCryptoLib

/// Secrets live in Keychain. Old preference values are read only for migration.
public final class CredentialStore: @unchecked Sendable {
    public static let shared = CredentialStore()
    public static let sharedGroup = "5M96Q46T25.group.net.aabg.CloudDrive"
    public static let serviceName = "net.aabg.CloudDrive"
    
    private struct VaultCredentialsRecord: Codable {
        var storagePassword: String?
        var vaultPassword: String?
    }
    
    private init() {}

    private func queries(account: String) -> [[String: Any]] {
        let base: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account, kSecAttrService as String: Self.serviceName]
        var shared = base
        shared[kSecUseDataProtectionKeychain as String] = true
        shared[kSecAttrAccessGroup as String] = Self.sharedGroup
        return [shared, base]
    }

    private func read(account: String, vaultId: String) -> String? {
        // 主通道：组容器加密 db（不受签名/重建影响，跨进程共享）
        // DEF-023：get 改 throws。decryptFailed（db 有密文本机不可解）与 database（db 故障）
        // 均回退 Keychain 独立明文源兜底（AD-32 R-5β——Keychain 是独立数据源，非解密 db 密文）。
        do {
            if let value = try CredentialsDB.shared.get(account), !value.isEmpty {
                return value
            }
        } catch {
            // get 仅抛 CredentialsDBError（decryptFailed/database）；R-5β 统一回退 Keychain
            Logger.shared.error(.database, "CredentialStore.read: db get failed, account=\(account.prefix(12))…, fallback to Keychain")
        }
        guard RegistryDB.shared.allowsLegacyCredentialFallback(for: vaultId) else { return nil }
        // 迁移回退：旧钥匙串数据读到后写入 db（一次性迁移）
        for var query in queries(account: account) {
            query[kSecReturnData as String] = true
            query[kSecMatchLimit as String] = kSecMatchLimitOne
            var item: CFTypeRef?
            if SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
               let data = item as? Data, let value = String(data: data, encoding: .utf8), !value.isEmpty {
                // 迁移回写：失败不阻断本次返回 value，仅记日志（DEF-023；当前路径本就不调 removeLegacy）
                do {
                    try CredentialsDB.shared.set(account, value)
                } catch {
                    Logger.shared.error(.database, "CredentialStore.read: migration write-back failed, account=\(account.prefix(12))…")
                }
                return value
            }
        }
        return nil
    }

    private func write(_ value: String, account: String) -> Bool {
        // 唯一持久化通道：组容器加密 db。
        // 不再触碰钥匙串——ad-hoc 签名下钥匙串写入既慢（SecItemUpdate 阻塞主线程）
        // 又不可靠（-34018 + 重建后 ACL 失效），read() 仍保留钥匙串回退用于旧数据迁移。
        // DEF-023：set 失败必须传播为 false，断开 AD-27 致丢链（write 无条件 return true 已删除）。
        do {
            try CredentialsDB.shared.set(account, value)
            return true
        } catch {
            Logger.shared.error(.database, "CredentialStore.write: persist failed, account=\(account.prefix(12))…")
            return false
        }
    }

    private func removeLegacy(vaultId: String, keys: [String], activeKeys: [String]) {
        // Configuration-only imports deliberately keep old preferences untouched.
        guard RegistryDB.shared.allowsLegacyCredentialFallback(for: vaultId) else { return }
        guard let defaults = UserDefaults(suiteName: Self.sharedGroup) else { return }
        keys.forEach { defaults.removeObject(forKey: "\($0)_\(vaultId)") }
        if defaults.string(forKey: "active_vault_id") == vaultId {
            activeKeys.forEach { defaults.removeObject(forKey: $0) }
        }
    }
    
    private func loadBundle(for vaultId: String) -> VaultCredentialsRecord {
        var record = VaultCredentialsRecord()
        if let jsonStr = read(account: "vault-credentials-\(vaultId)", vaultId: vaultId),
           let data = jsonStr.data(using: .utf8),
           let decoded = try? JSONDecoder().decode(VaultCredentialsRecord.self, from: data) {
            record = decoded
        }
        
        // Backward compatibility fallback to individual legacy accounts
        if record.storagePassword == nil {
            record.storagePassword = read(account: "storage-password-\(vaultId)", vaultId: vaultId) ?? read(account: "webdav-password-\(vaultId)", vaultId: vaultId)
        }
        if record.vaultPassword == nil {
            record.vaultPassword = read(account: "vault-password-\(vaultId)", vaultId: vaultId)
        }
        return record
    }
    
    private func persistBundle(_ record: VaultCredentialsRecord, for vaultId: String) -> Bool {
        guard let data = try? JSONEncoder().encode(record),
              let jsonStr = String(data: data, encoding: .utf8) else {
            return false
        }
        return write(jsonStr, account: "vault-credentials-\(vaultId)")
    }

    @discardableResult
    public func saveStoragePassword(_ password: String, for vaultId: String) -> Bool {
        var bundle = loadBundle(for: vaultId)
        bundle.storagePassword = password
        guard persistBundle(bundle, for: vaultId) else { return false }
        removeLegacy(vaultId: vaultId, keys: ["webdav_password", "storage_password"],
            activeKeys: ["active_webdav_password", "active_storage_password"])
        return true
    }

    public func getStoragePassword(for vaultId: String) -> String? {
        let bundle = loadBundle(for: vaultId)
        if let value = bundle.storagePassword, !value.isEmpty {
            removeLegacy(vaultId: vaultId, keys: ["webdav_password", "storage_password"],
                activeKeys: ["active_webdav_password", "active_storage_password"])
            return value
        }
        guard RegistryDB.shared.allowsLegacyCredentialFallback(for: vaultId) else { return nil }
        let defaults = UserDefaults(suiteName: Self.sharedGroup)
        if let legacy = defaults?.string(forKey: "storage_password_\(vaultId)") ?? defaults?.string(forKey: "webdav_password_\(vaultId)"), !legacy.isEmpty {
            _ = saveStoragePassword(legacy, for: vaultId)
            return legacy
        }
        return nil
    }

    public func deleteStoragePassword(for vaultId: String) {
        var bundle = loadBundle(for: vaultId)
        bundle.storagePassword = nil
        // DEF-022（合并跟踪 DEF-023 gate 🟡2）：persistBundle 写盘失败不再 `_ =` 静默丢弃——
        // 失败时 db 主通道残留 storagePassword，getStoragePassword 经 read() 仍读到旧值（同族残留风险）。
        // 范围锁内不改 throws 签名（调用方在应用层 3 文件 + 测试 16 处，越锁），以日志出口实现错误可观测。
        if !persistBundle(bundle, for: vaultId) {
            Logger.shared.error(.database, "CredentialStore.deleteStoragePassword: persist failed, primary database entry remains, vaultId=\(vaultId.prefix(8))…")
        }
        for account in ["storage-password-\(vaultId)", "webdav-password-\(vaultId)"] {
            queries(account: account).forEach { SecItemDelete($0 as CFDictionary) }
        }
        removeLegacy(vaultId: vaultId, keys: ["webdav_password", "storage_password"],
            activeKeys: ["active_webdav_password", "active_storage_password"])
    }

    @discardableResult
    public func saveVaultPassword(_ password: String, for vaultId: String) -> Bool {
        var bundle = loadBundle(for: vaultId)
        bundle.vaultPassword = password
        guard persistBundle(bundle, for: vaultId) else { return false }
        removeLegacy(vaultId: vaultId, keys: ["vault_password"], activeKeys: ["active_vault_password"])
        return true
    }

    public func getVaultPassword(for vaultId: String) -> String? {
        let bundle = loadBundle(for: vaultId)
        if let value = bundle.vaultPassword, !value.isEmpty {
            removeLegacy(vaultId: vaultId, keys: ["vault_password"], activeKeys: ["active_vault_password"])
            return value
        }
        guard RegistryDB.shared.allowsLegacyCredentialFallback(for: vaultId) else { return nil }
        if let legacy = UserDefaults(suiteName: Self.sharedGroup)?.string(forKey: "vault_password_\(vaultId)"), !legacy.isEmpty {
            _ = saveVaultPassword(legacy, for: vaultId)
            return legacy
        }
        return nil
    }

    public func deleteVaultPassword(for vaultId: String) {
        var bundle = loadBundle(for: vaultId)
        bundle.vaultPassword = nil
        // DEF-022（合并跟踪 DEF-023 gate 🟡2）：persistBundle 写盘失败不再 `_ =` 静默丢弃——
        // 失败时 db 主通道残留 vaultPassword，getVaultPassword 经 read() 仍读到旧值（同族残留风险）。
        if !persistBundle(bundle, for: vaultId) {
            Logger.shared.error(.database, "CredentialStore.deleteVaultPassword: persist failed, primary database entry remains, vaultId=\(vaultId.prefix(8))…")
        }
        queries(account: "vault-password-\(vaultId)").forEach { SecItemDelete($0 as CFDictionary) }
        removeLegacy(vaultId: vaultId, keys: ["vault_password"], activeKeys: ["active_vault_password"])
    }

    public func saveCredentialsToAppGroup(vaultId: String, storagePassword: String?, vaultPassword: String?) {
        UserDefaults(suiteName: Self.sharedGroup)?.set(vaultId, forKey: "active_vault_id")
        if let value = storagePassword { _ = saveStoragePassword(value, for: vaultId) }
        if let value = vaultPassword { _ = saveVaultPassword(value, for: vaultId) }
    }

    // DEF-238: legacy 残壳，待整体移除裁决（storeMasterKey no-op 内存态，当前主密钥不入 Keychain）
    public func storeMasterKey(_ key: Masterkey, forVault vaultId: String) throws {
        // Master key is held securely in active memory session; skip redundant Keychain disk writes to avoid prompt fatigue
    }
    // DEF-238: legacy 残壳，待整体移除裁决（getMasterKey 恒返 nil，Keychain 主密钥通道已废弃）
    public func getMasterKey(forVault vaultId: String) throws -> Masterkey? {
        return nil
    }
    public func deleteMasterKey(forVault vaultId: String) throws {
        // DEF-238: 去 try? 改 throws 透传——激活 DEF-063 lock.swift catch 留痕链路
        // （上游吞错消除后 catch 块可触发）。deleteMasterKey 仅清遗留 Keychain legacy blob
        // （storeMasterKey 已 no-op），非活跃主密钥残留；KeychainService.deleteMasterKey
        // 已排除 errSecItemNotFound，仅在真正删除失败时抛 NSError。
        try KeychainService.deleteMasterKey(forVault: vaultId)
    }

    @discardableResult
    public func saveBaiduPanToken(data: Data, for vaultId: String) -> Bool {
        return write(data.base64EncodedString(), account: "baidupan-token-\(vaultId)")
    }

    public func getBaiduPanToken(for vaultId: String) -> Data? {
        if let b64 = read(account: "baidupan-token-\(vaultId)", vaultId: vaultId) {
            return Data(base64Encoded: b64)
        }
        return nil
    }

    public func deleteBaiduPanToken(for vaultId: String) {
        // DEF-022：补删 CredentialsDB 主通道。write() 不再写 Keychain（L62-63 注释），
        // 故仅删 Keychain 时 db 主通道仍残留 token——getBaiduPanToken 经 read()→CredentialsDB.get
        // 仍命中旧值（WALK-batch-2 D2-1）。CredentialsDB.delete 已 throws（DEF-023 R-6α 预留签名）。
        let account = "baidupan-token-\(vaultId)"
        do {
            try CredentialsDB.shared.delete(account)
        } catch {
            // delete 失败（db 故障 BUSY/IOERR/CORRUPT）记日志：token 残留 db 主通道，
            // 下次 getBaiduPanToken 仍读到旧值。account 是 key 名非凭据明文，仅记前缀（G-H.4）。
            Logger.shared.error(.database, "CredentialStore.deleteBaiduPanToken: db delete failed, account=\(account.prefix(12))…")
        }
        // 保留 Keychain 清理：旧版本曾把 token 写 Keychain，此处作历史数据扫除（无则无害）。
        queries(account: account).forEach { SecItemDelete($0 as CFDictionary) }
    }
}
