import CloudDriveContracts
import CloudDriveSupport
//
//  VaultRegistry.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  保险库持久化注册中心 (UserDefaults + App Group + 共享配置文件)
//

import Foundation

public final class VaultRegistry: @unchecked Sendable {
    public static let shared = VaultRegistry()
    
    private let vaultsKey = "saved_vaults"
    private let sharedGroup = "5M96Q46T25.group.net.aabg.CloudDrive"
    private let userDefaults: UserDefaults
    private let sharedDefaults: UserDefaults?
    private let registryDB: RegistryDB
    
    public init(
        userDefaults: UserDefaults = .standard,
        sharedDefaults: UserDefaults? = UserDefaults(suiteName: "5M96Q46T25.group.net.aabg.CloudDrive"),
        registryDB: RegistryDB = .shared
    ) {
        self.userDefaults = userDefaults
        self.sharedDefaults = sharedDefaults
        self.registryDB = registryDB
    }
    
    private func hydrate(_ vault: VaultInfo) -> VaultInfo {
        var value = vault
        if CredentialStore.shared.getStoragePassword(for: vault.id) == nil, let secret = vault.storageConfig?.secret, !secret.isEmpty {
            _ = CredentialStore.shared.saveStoragePassword(secret, for: vault.id)
        }
        if let secret = CredentialStore.shared.getStoragePassword(for: vault.id) {
            value.storageConfig = value.storageConfig?.replacingSecret(secret)
        }
        // 百度网盘：凭证为应用级内置公共客户端，钥匙串缺失时自动回填，
        // 保证 token 刷新可用（clientSecret 为空会导致刷新失败）
        if case .baidupan(var cfg) = value.storageConfig {
            var changed = false
            if cfg.clientSecret.isEmpty { cfg.clientSecret = BaiduPanStorageConfig.builtInClientSecret; changed = true }
            if cfg.appKey.isEmpty { cfg.appKey = BaiduPanStorageConfig.builtInAppKey; changed = true }
            if cfg.appID.isEmpty { cfg.appID = BaiduPanStorageConfig.builtInAppID; changed = true }
            if cfg.appFolderName.isEmpty { cfg.appFolderName = BaiduPanStorageConfig.builtInAppFolderName; changed = true }
            if changed { value.storageConfig = .baidupan(cfg) }
        }
        return value
    }

    private func persistSecrets(_ vault: VaultInfo) -> Bool {
        guard let secret = vault.storageConfig?.secret, !secret.isEmpty else { return true }
        return CredentialStore.shared.saveStoragePassword(secret, for: vault.id)
    }

    // MARK: - 保险库列表持久化
    
    public func loadVaults() -> [VaultInfo] {
        // 主通道：registry.db（加密存储，跨进程共享）
        if let data = registryDB.getData(vaultsKey),
           let decoded = try? JSONDecoder().decode([VaultInfo].self, from: data) {
            return decoded.map { hydrate($0) }
        }
        // 自愈重建：saved_vaults 列表缺失/损坏（如测试污染、db 异常）时，
        // 从 vault_config_* 单库配置键重建。孤儿键仅在此场景产生——
        // 删除库会连带删除 vault_config_<id>（见 removeVaultConfig）。
        let configKeys = registryDB.keys(prefix: "vault_config_")
        if !configKeys.isEmpty {
            let rebuilt = configKeys.compactMap { key -> VaultInfo? in
                guard let data = registryDB.getData(key),
                      let vault = try? JSONDecoder().decode(VaultInfo.self, from: data) else { return nil }
                return vault
            }
            if !rebuilt.isEmpty {
                let hydrated = rebuilt.map { hydrate($0) }
                saveVaults(hydrated)
                return hydrated
            }
        }
        // 迁移回退：旧 UserDefaults 数据读到后写入 db（一次性迁移）
        if let data = userDefaults.data(forKey: vaultsKey),
           let decoded = try? JSONDecoder().decode([VaultInfo].self, from: data) {
            let hydrated = decoded.map { hydrate($0) }
            // F6-02：原 if/else 双分支均调用 saveVaults(hydrated)，为死代码；
            // 直接调用保持行为不变（persistSecrets 副作用与失败留痕由 saveVaults 内 guard 负责，见 F6-03）。
            saveVaults(hydrated)
            return hydrated
        }
        if let shared = sharedDefaults,
           let data = shared.data(forKey: vaultsKey),
           let decoded = try? JSONDecoder().decode([VaultInfo].self, from: data) {
            let hydrated = decoded.map { hydrate($0) }
            saveVaults(hydrated)
            return hydrated
        }
        return []
    }
    
    public func saveVaults(_ vaults: [VaultInfo]) {
        // F6-03：原 guard 静默 return 致凭据持久化失败无留痕；改为先逐个 persistSecrets 收集失败 vaultId，
        // 失败时补 warning 日志后 return（行为不变：仍不写库）。机密红线——只记失败数量与 vaultId，禁记凭据内容。
        let failedVaultIds = vaults.filter { !persistSecrets($0) }.map { $0.id }
        if !failedVaultIds.isEmpty {
            Logger.shared.warning(.system, "VaultRegistry: persistSecrets failed for \(failedVaultIds.count) vault(s): \(failedVaultIds.joined(separator: ","))")
            return
        }
        let sanitized = vaults.map { v -> VaultInfo in
            var copy = v
            copy.storageConfig = copy.storageConfig?.withoutSecrets
            return copy
        }
        guard let encoded = try? JSONEncoder().encode(sanitized) else { return }
        registryDB.setData(vaultsKey, encoded)
        for vault in sanitized {
            if let data = try? JSONEncoder().encode(vault) {
                registryDB.setData("vault_config_\(vault.id)", data)
            }
        }
        // 清理旧 UserDefaults 明文副本（一次性迁移收尾）
        userDefaults.removeObject(forKey: vaultsKey)
        sharedDefaults?.removeObject(forKey: vaultsKey)
    }
    
    // MARK: - 单一/活跃保险库配置持久化
    
    public func saveVaultConfig(_ vault: VaultInfo) {
        guard persistSecrets(vault) else { return }
        var sanitized = vault
        sanitized.storageConfig = sanitized.storageConfig?.withoutSecrets
        do {
            let data = try JSONEncoder().encode(sanitized)
            registryDB.setData("vault_config_\(vault.id)", data)
        } catch {
            Logger.shared.error(.system, "VaultRegistry: Failed to encode config for vault \(vault.id): \(error)")
        }
    }
    
    public func saveActiveVaultConfig(_ vault: VaultInfo) {
        saveVaultConfig(vault)
        guard persistSecrets(vault) else { return }
        var sanitized = vault
        sanitized.storageConfig = sanitized.storageConfig?.withoutSecrets
        do {
            let data = try JSONEncoder().encode(sanitized)
            registryDB.setData("vault_config", data)
            registryDB.setData("active_vault_config", data)
            registryDB.setString("active_vault_id", vault.id)
        } catch {
            Logger.shared.error(.system, "VaultRegistry: Failed to encode active config: \(error)")
        }
        // 旧 JSON 文件通道清理（一次性迁移收尾）
        let configURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".clouddrive_config.json")
        try? FileManager.default.removeItem(at: configURL)
    }
    
    public func loadActiveVaultConfig() -> VaultInfo? {
        // 主通道：registry.db
        if let data = registryDB.getData("active_vault_config"),
           let vault = try? JSONDecoder().decode(VaultInfo.self, from: data) {
            return hydrate(vault)
        }
        if let data = registryDB.getData("vault_config"),
           let vault = try? JSONDecoder().decode(VaultInfo.self, from: data) {
            return hydrate(vault)
        }
        // 迁移回退：旧 UserDefaults / JSON 文件
        if let shared = sharedDefaults {
            if let data = shared.data(forKey: "active_vault_config"),
               let vault = try? JSONDecoder().decode(VaultInfo.self, from: data) {
                return hydrate(vault)
            }
            if let data = shared.data(forKey: "vault_config"),
               let vault = try? JSONDecoder().decode(VaultInfo.self, from: data) {
                return hydrate(vault)
            }
        }
        let configURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".clouddrive_config.json")
        if let data = try? Data(contentsOf: configURL),
           let vault = try? JSONDecoder().decode(VaultInfo.self, from: data) {
            return hydrate(vault)
        }
        return nil
    }
    
    public func loadVaultConfig(for vaultId: String) -> VaultInfo? {
        if let data = registryDB.getData("vault_config_\(vaultId)"),
           let vault = try? JSONDecoder().decode(VaultInfo.self, from: data) {
            return hydrate(vault)
        }
        // 迁移回退：旧 UserDefaults
        if let shared = sharedDefaults,
           let data = shared.data(forKey: "vault_config_\(vaultId)"),
           let vault = try? JSONDecoder().decode(VaultInfo.self, from: data) {
            return hydrate(vault)
        }
        return loadVaults().first { $0.id == vaultId }
    }
    
    public func getActiveVaultId() -> String? {
        return registryDB.getString("active_vault_id")
            ?? sharedDefaults?.string(forKey: "active_vault_id")
    }
    
    public func setActiveVaultId(_ vaultId: String) {
        registryDB.setString("active_vault_id", vaultId)
    }
    
    /// 删除单个保险库的配置键（删除库时连带清理，防止 vault_config_* 孤儿
    /// 被自愈重建逻辑错误复活）
    public func removeVaultConfig(for vaultId: String) {
        registryDB.delete("vault_config_\(vaultId)")
        sharedDefaults?.removeObject(forKey: "vault_config_\(vaultId)")
    }
    
    public func clearActiveVaultConfig() {
        // 主通道（registry.db）：删除活跃配置三键。
        // loadActiveVaultConfig()/getActiveVaultId() 均优先读 registryDB（见 L157/L199），
        // 若不删则删除当前活跃库后下次启动会读到陈旧配置——与 L207-208 注释防的「孤儿复活」
        // 同类，发生在活跃键上（F6-01 双通道漂移修复）。
        registryDB.delete("active_vault_config")
        registryDB.delete("vault_config")
        registryDB.delete("active_vault_id")
        // legacy 兼容镜像（UserDefaults + JSON 文件）：同步清理防漂移。
        sharedDefaults?.removeObject(forKey: "vault_config")
        sharedDefaults?.removeObject(forKey: "active_vault_config")
        sharedDefaults?.removeObject(forKey: "active_vault_id")
        let configURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".clouddrive_config.json")
        try? FileManager.default.removeItem(at: configURL)
        if let containerURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: sharedGroup) {
            let sharedConfigURL = containerURL.appendingPathComponent("vault_config.json")
            try? FileManager.default.removeItem(at: sharedConfigURL)
        }
    }
}
