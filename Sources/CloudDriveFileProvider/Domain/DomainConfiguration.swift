//
//  DomainConfiguration.swift
//  CloudDriveFileProvider
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  FileProvider 扩展域配置与凭据解析器（凭据主通道=组容器加密 db CredentialsDB/RegistryDB/baidupan.db；
//  userInfo 仅非秘密配置 vaultConfig/bookmarkData——DEF-084 / AD-307 方案 C）
//

import Foundation
import FileProvider
import CloudDriveCore

/// 域配置解析结果
public struct ResolvedDomainConfig: Sendable {
    public let vault: VaultInfo?
    public let webdavPassword: String?
    public let vaultPassword: String?
    public let bookmarkData: Data?
    
    public init(
        vault: VaultInfo?,
        webdavPassword: String?,
        vaultPassword: String?,
        bookmarkData: Data?
    ) {
        self.vault = vault
        self.webdavPassword = webdavPassword
        self.vaultPassword = vaultPassword
        self.bookmarkData = bookmarkData
    }
}

public struct DomainConfiguration: Sendable {
    
    /// 解析指定 FileProviderDomain 的配置及凭据
    public static func resolve(domain: NSFileProviderDomain) -> ResolvedDomainConfig {
        let domainId = domain.identifier.rawValue
        let vaultId = domainId.hasPrefix("vault-") ? String(domainId.dropFirst("vault-".count)) : domainId
        var resolvedVault: VaultInfo? = VaultRegistry.shared.loadVaultConfig(for: vaultId)
        var resolvedBookmarkData: Data?
        if #available(macOS 15.0, *) {
            let keys = domain.userInfo?.keys.map { String(describing: $0) } ?? []
            Logger.shared.info(.system, "🔍 [DomainConfiguration] Resolving domain \(domainId), hasUserInfo: \(domain.userInfo != nil), keys: \(keys)")
            NSLog("🔍 [DomainConfiguration] Resolving domain %@, hasUserInfo: %d, keys: %@", domainId, domain.userInfo != nil, keys)
            if let info = domain.userInfo {
            if let json = info["vaultConfig"] as? String, let data = json.data(using: .utf8),
               let vault = try? JSONDecoder().decode(VaultInfo.self, from: data), vault.id == vaultId {
                resolvedVault = resolvedVault ?? vault
            }
            if resolvedBookmarkData == nil, let b64 = (info["bookmarkData"] as? String) {
                resolvedBookmarkData = Data(base64Encoded: b64)
            }
            // DEF-084 / AD-307 方案 C：userInfo 不再携带任何秘密键（密码/baiduToken/clientSecret），
            // 原「userInfo→db 回种」与「秘密补空」消费块整体移除；凭据唯一来源=组容器加密 db。
            }
        }
        let defaults = UserDefaults(suiteName: "5M96Q46T25.group.net.aabg.CloudDrive")
        if resolvedVault == nil, let data = defaults?.data(forKey: "vault_config_\(vaultId)"),
           let vault = try? JSONDecoder().decode(VaultInfo.self, from: data), vault.id == vaultId {
            resolvedVault = vault
        }
        resolvedBookmarkData = resolvedBookmarkData ?? defaults?.data(forKey: "vault_bookmark_\(vaultId)") ?? resolvedVault?.bookmarkData
        let resolvedWebDAVPassword = CredentialStore.shared.getStoragePassword(for: vaultId)
        let resolvedVaultPassword = CredentialStore.shared.getVaultPassword(for: vaultId)

        if let secret = resolvedWebDAVPassword, !secret.isEmpty {
            if let config = resolvedVault?.storageConfig, (config.secret ?? "").isEmpty {
                resolvedVault?.storageConfig = config.replacingSecret(secret)
            }
        }

        return ResolvedDomainConfig(
            vault: resolvedVault,
            webdavPassword: resolvedWebDAVPassword,
            vaultPassword: resolvedVaultPassword,
            bookmarkData: resolvedBookmarkData
        )
    }
}
