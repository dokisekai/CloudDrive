import SwiftUI
import CloudDriveCore
import CloudDriveStorage
import FileProvider
import Network

extension AppState {
    func remountVault(_ vault: VaultInfo, force: Bool = false) async throws {
        guard vault.isStorageEnabled else {
            throw StorageError.notSupported("Only WebDAV is enabled")
        }
        print("📂 AppState: Remounting vault: \(vault.name)")
        
        // 检查是否已经挂载且驱动正常活跃
        if !force, vault.isMounted, currentVault?.id == vault.id, vfs.activeProvider != nil {
            print("✅ AppState: Vault already mounted and provider active, skipping")
            return
        }
        
        let vfs = VirtualFileSystem()
        var activeVault = vault
        if let config = activeVault.storageConfig {
            let storagePassword = getWebDAVPassword(for: activeVault.id) ?? ""
            let effectiveConfig = (config.secret ?? "").isEmpty && !storagePassword.isEmpty ? config.replacingSecret(storagePassword) : config
            print("⚙️ AppState: Remounting multi-protocol vault [\(effectiveConfig.type.rawValue)]: \(effectiveConfig.summaryDescription)")
            vfs.configureStorage(configuration: effectiveConfig, targetVaultId: vault.id)

            
            let effectivePath = activeVault.storagePath.isEmpty ? "/" : activeVault.storagePath
            if activeVault.isEncrypted {
                print("📂 AppState: Mounting with encrypted mode")
                guard let vaultPassword = getVaultPassword(for: activeVault.id) else {
                    throw appPresentationError("err_cannot_get_password")
                }
                try await vfs.unlockVault(password: vaultPassword, storagePath: effectivePath, vaultId: activeVault.id)
                activeVault.isUnlocked = true
            } else if effectivePath == "/" {
                print("📂 AppState: Mounting with direct mapping mode")
                try await vfs.remountDirectMappingVault(vaultId: activeVault.id, storagePath: effectivePath)
                activeVault.isUnlocked = true
            } else {
                try await vfs.mountVaultWithoutEncryption(storagePath: effectivePath, vaultId: activeVault.id)
                activeVault.isUnlocked = true
            }
        } else {
            guard let webdavURL = vault.webdavURL,
                  let webdavUsername = vault.webdavUsername else {
                throw appPresentationError("err_incomplete_vault_config")
            }
            
            // 从 Keychain 获取 WebDAV 密码
            guard let webdavPassword = getWebDAVPassword(for: vault.id) else {
                throw appPresentationError("err_cannot_get_webdav_password")
            }
            
            print("✅ AppState: Retrieved password from Keychain")
            
            guard let url = URL(string: webdavURL) else {
                throw appPresentationError("err_invalid_webdav_url")
            }
            
            // 配置 WebDAV
            vfs.configureWebDAV(baseURL: url, username: webdavUsername, password: webdavPassword)
            
            // 配置 SyncManager
            print("✅ AppState: Storage configured")
            
            if vault.isEncrypted {
                print("📂 AppState: Mounting with encrypted mode")
                guard let vaultPassword = getVaultPassword(for: vault.id) else {
                    throw appPresentationError("err_cannot_get_password")
                }
                try await vfs.unlockVault(password: vaultPassword, storagePath: vault.storagePath, vaultId: vault.id)
                activeVault.isUnlocked = true
            } else if vault.storagePath == "/" {
                print("📂 AppState: Mounting with direct mapping mode")
                // 使用直接映射模式挂载
                try await vfs.remountDirectMappingVault(vaultId: vault.id, storagePath: vault.storagePath)
                activeVault.isUnlocked = true
            } else {
                print("📂 AppState: Mounting with legacy mode")
                // 使用传统模式挂载（无加密）
                try await vfs.mountVaultWithoutEncryption(storagePath: vault.storagePath, vaultId: vault.id)
                activeVault.isUnlocked = true
            }
        }
        
        // 更新当前保险库和状态
        self.vfs = vfs
        currentVault = activeVault
        isVaultUnlocked = activeVault.isUnlocked
        saveVaultConfigToSharedFile(activeVault)
        saveCredentialsToAppGroup( // DEF-130：经 AppState 包装器覆盖（失败→Logger.error→Logs 窗口）
            vaultId: activeVault.id,
            webdavPassword: activeVault.webdavUsername != nil ? getWebDAVPassword(for: activeVault.id) : nil,
            vaultPassword: (activeVault.isEncrypted && activeVault.isUnlocked) ? getVaultPassword(for: activeVault.id) : nil
        )
        
        // Only report mounted after the operating system confirms the domain.
        try await registerFileProviderDomain(for: activeVault)
        // 更新挂载与解锁状态
        if let index = vaults.firstIndex(where: { $0.id == activeVault.id }) {
            // 创建新的 VaultInfo 实例，触发 SwiftUI 更新
            var updatedVault = vaults[index]
            updatedVault.isMounted = true
            updatedVault.isUnlocked = activeVault.isUnlocked
            updatedVault.isAutoMount = true
            vaults[index] = updatedVault
            saveVaults()
        }
        

        // 恢复并重跑同步队列，重置在途与鉴权失败任务
        SyncManager.forVault(activeVault.id).recoverQueueOnUnlock()
        
        let sharedDefaults = UserDefaults(suiteName: "5M96Q46T25.group.net.aabg.CloudDrive")
        RegistryDB.shared.delete("lockedVaultId")
        RegistryDB.shared.setString("unlockedVaultId", activeVault.id)
        sharedDefaults?.removeObject(forKey: "lockedVaultId")
        sharedDefaults?.set(activeVault.id, forKey: "unlockedVaultId")

        // 广播挂载通知
        FileProviderSync.shared.notifyVaultUnlocked(vaultId: activeVault.id)
        let center = DistributedNotificationCenter.default()
        center.postNotificationName(
            NSNotification.Name("net.aabg.CloudDrive.vaultUnlocked"),
            object: nil,
            userInfo: ["vaultId": activeVault.id],
            deliverImmediately: true
        )

        Task {
            await syncFilesToFileProvider(vaultId: activeVault.id)
        }

        postSystemNotification(title: "CloudDrive", body: L("ui.storage_1_mounted_successfully.a1d5434d5f", "\(activeVault.name)"))
        print("✅ AppState: Vault remounted successfully")
    }
}
