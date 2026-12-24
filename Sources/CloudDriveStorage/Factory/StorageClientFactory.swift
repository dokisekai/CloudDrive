//
//  StorageClientFactory.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  存储客户端统一工厂 - 负责多协议客户端创建与实例化
//

import Foundation
@_exported import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence

/// 统一存储客户端工厂
public class StorageClientFactory {
    
    /// 根据配置创建对应的 StorageClient 实例
    public static func createClient(configuration: StorageConfiguration) -> StorageClient {
        guard configuration.isEnabled else { return DisabledStorageClient(type: configuration.type) }
        do { return try StandardProtocolRegistry.qualifiedClient(configuration: configuration, bridgeURL: bundledBridge(named: "libCloudDriveNFS.dylib"), smbBridgeURL: bundledBridge(named: "libCloudDriveSMB.dylib")) }
        catch { return DisabledStorageClient(type: configuration.type) }
    }
    
    private static func bundledBridge(named: String) -> URL? {
        let fm = FileManager.default
        var candidates: [URL] = []
        if let frameworks = Bundle.main.privateFrameworksURL {
            candidates.append(frameworks.appendingPathComponent(named))
        }
        if Bundle.main.bundleURL.pathExtension == "appex" {
            let appContents = Bundle.main.bundleURL.deletingLastPathComponent().deletingLastPathComponent()
            candidates.append(appContents.appendingPathComponent("Frameworks").appendingPathComponent(named))
        }
        return candidates.first { fm.fileExists(atPath: $0.path) }
    }

    /// 根据 VaultInfo 解析并创建对应的 StorageClient 实例 (具备向后兼容性)
    public static func createClient(
        for vault: VaultInfo,
        fallbackPassword: String? = nil
    ) -> StorageClient {
        guard vault.isStorageEnabled else { return DisabledStorageClient(type: vault.storageType) }
        // 1. 如果包含多协议存储配置，注入有效凭据（防止脱敏存储导致密码丢失）
        if let config = vault.storageConfig {
            let effectiveConfig: StorageConfiguration
            if (config.secret ?? "").isEmpty, let pass = fallbackPassword, !pass.isEmpty {
                effectiveConfig = config.replacingSecret(pass)
            } else {
                effectiveConfig = config
            }
            return createClient(configuration: effectiveConfig)
        }
        
        // 2. 向后兼容：判断是否为 WebDAV
        if let urlStr = vault.webdavURL, !urlStr.isEmpty, let username = vault.webdavUsername {
            // DEF-075: 凭据回退口径统一为 ""（与 createConfiguration 对齐）。
            //   旧实现 `?? "local"` 会在缺密时静默注入字面量 "local" 作为密码，
            //   远端必然 401 但错误归因困难（看似凭据错误而非缺失）。回退空串 +
            //   Logger.warning 显式标记缺密，把"静默错凭据 401"变成可观测的缺密告警。
            let pass = fallbackPassword ?? ""
            if pass.isEmpty {
                Logger.shared.warning(.system, "⚠️ [StorageClientFactory] WebDAV compatibility path missing password (fallbackPassword=nil); using empty string; authentication may return 401; supply valid credentials. vault=\(vault.id)")
            }
            let webdavConfig = WebDAVStorageConfig(baseURL: urlStr, username: username, password: pass)
            return WebDAVStorageClient(config: webdavConfig)
        }
        
        // 3. 向后兼容：判断为本地文件夹
        let localConfig = LocalStorageConfig(path: vault.storagePath, bookmarkData: vault.bookmarkData)
        return createClient(configuration: .local(localConfig))
    }
    
    /// 从 VaultInfo 解析出 StorageConfiguration
    public static func createConfiguration(from vault: VaultInfo, password: String? = nil) -> StorageConfiguration {
        if let config = vault.storageConfig {
            if (config.secret ?? "").isEmpty, let pass = password, !pass.isEmpty {
                return config.replacingSecret(pass)
            }
            return config
        }
        if let urlStr = vault.webdavURL, !urlStr.isEmpty, let username = vault.webdavUsername {
            // DEF-075: 凭据回退口径统一为 ""（与 createClient 对齐）。
            //   此处原本已是 `?? ""`，但与 createClient 的 `?? "local"` 口径不一；
            //   现两侧统一为空串回退 + Logger.warning 标记缺密，消除口径分歧。
            let pass = password ?? ""
            if pass.isEmpty {
                Logger.shared.warning(.system, "⚠️ [StorageClientFactory] createConfiguration WebDAV path missing password (password=nil); using empty string; authentication may return 401; supply valid credentials. vault=\(vault.id)")
            }
            return .webdav(WebDAVStorageConfig(baseURL: urlStr, username: username, password: pass))
        }
        return .local(LocalStorageConfig(path: vault.storagePath, bookmarkData: vault.bookmarkData))
    }
    
    /// 测试指定协议配置的连接有效性
    public static func testConnection(configuration: StorageConfiguration) async throws -> Bool {
        guard configuration.isEnabled else {
            throw StorageError.notSupported("Storage type \(configuration.type.displayName) is not enabled")
        }
        let client = try StandardProtocolRegistry.qualifiedClient(configuration: configuration, bridgeURL: bundledBridge(named: "libCloudDriveNFS.dylib"), smbBridgeURL: bundledBridge(named: "libCloudDriveSMB.dylib"))
        return try await client.testConnection()
    }
    public static func testVaultConnectionWithoutArtifacts(configuration: StorageConfiguration) async throws -> Bool {
        let client = try StandardProtocolRegistry.qualifiedClient(configuration: configuration, bridgeURL: bundledBridge(named: "libCloudDriveNFS.dylib"), smbBridgeURL: bundledBridge(named: "libCloudDriveSMB.dylib"))
        // Native conditional protocols use read-only connection verification.
        // Their destructive capability probes belong only to isolated fixtures.
        if client is RemoteFilesystemStorageClient || client is MountedStorageClient {
            return try await StorageCapabilityProbe.verifyReadWrite(client: client)
        }
        return try await client.testConnection()
    }
}
