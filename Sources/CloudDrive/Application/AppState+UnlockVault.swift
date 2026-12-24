import SwiftUI
import CloudDriveCore
import CloudDriveStorage
import FileProvider
import Network

extension AppState {
    func unlockVault(vaultId: String, password: String) async throws {
        guard let vault = vaults.first(where: { $0.id == vaultId }) else {
            throw appPresentationError("err_vault_not_found")
        }
        
        guard vault.isStorageEnabled else {
            throw StorageError.notSupported("Only WebDAV is enabled")
        }
        // DEF-226: currentVaultId 赋值已移至解锁/重挂载成功之后——入口提前写会在解锁失败路径残留
        // （didSet 会抹 activeProvider/isEncryptedVault，提前写污染上一个健康 vault 会话；DEF-067 同型范式）
        print("🔓 AppState: Mounting vault: \(vault.name)")
        
        // Never reconfigure the old vault's live VFS during a source switch.
        let vfs = VirtualFileSystem()
        // 配置存储
        if let config = vault.storageConfig {
            if case .baidupan(let panConfig) = config {
                if !panConfig.refreshToken.isEmpty {
                    try? BaiduPanTokenStore().bootstrap(
                        vaultID: vaultId,
                        appID: panConfig.appID,
                        clientID: panConfig.appKey,
                        refreshToken: panConfig.refreshToken
                    )
                    try? BaiduPanTokenStore().bootstrap(
                        vaultID: "default",
                        appID: panConfig.appID,
                        clientID: panConfig.appKey,
                        refreshToken: panConfig.refreshToken
                    )
                }
                BaiduPanTokenStore().cloneCredentials(from: "default", to: vaultId)
            }
            let storagePassword = vault.isEncrypted ? (getWebDAVPassword(for: vaultId) ?? "") : password
            let effectiveConfig = (config.secret ?? "").isEmpty && !storagePassword.isEmpty ? config.replacingSecret(storagePassword) : config
            print("⚙️ AppState: Configuring storage for vault [\(effectiveConfig.type.rawValue)]: \(effectiveConfig.summaryDescription)")
            vfs.configureStorage(configuration: effectiveConfig, targetVaultId: vaultId)
        } else if let webdavURL = vault.webdavURL,
           let webdavUsername = vault.webdavUsername,
           let url = URL(string: webdavURL) {
            let webdavPassword = vault.isEncrypted ? (getWebDAVPassword(for: vaultId) ?? password) : password
            vfs.configureWebDAV(baseURL: url, username: webdavUsername, password: webdavPassword)
            
            // 配置 SyncManager
            print("✅ AppState: Storage configured")
        }
        
        let effectiveStoragePath = vault.storagePath
        
        if vault.isEncrypted {
            try await vfs.unlockVault(password: password, storagePath: effectiveStoragePath, vaultId: vaultId)
            saveVaultPassword(password, for: vaultId) // DEF-130：经 AppState 包装器覆盖（失败→Logger.error→Logs 窗口）
        } else if vault.storagePath == "/" {
            try await vfs.remountDirectMappingVault(vaultId: vaultId, storagePath: vault.storagePath)
            saveWebDAVPassword(password, for: vaultId) // DEF-130：经 AppState 包装器覆盖（失败→Logger.error→Logs 窗口）
        } else {
            try await vfs.mountVaultWithoutEncryption(storagePath: vault.storagePath, vaultId: vaultId)
            saveWebDAVPassword(password, for: vaultId) // DEF-130：经 AppState 包装器覆盖（失败→Logger.error→Logs 窗口）
        }
        // DEF-226: currentVaultId 仅在解锁/重挂载/无加密挂载三分支成功后赋值——失败路径零残留。
        // didSet 有 oldValue != currentVaultId 守卫，同值再赋不触发 activeProvider 抹除（VFS 成功路径已先赋同值）。
        vfs.currentVaultId = vaultId

        self.vfs = vfs
        currentVault = vault
        isVaultUnlocked = true
        saveVaultConfigToSharedFile(vault)
        saveCredentialsToAppGroup( // DEF-130：经 AppState 包装器覆盖（失败→Logger.error→Logs 窗口）
            vaultId: vault.id,
            webdavPassword: vault.webdavUsername != nil ? getWebDAVPassword(for: vault.id) : nil,
            vaultPassword: vault.isEncrypted ? getVaultPassword(for: vault.id) : nil
        )
        
        // Only report mounted after the operating system confirms the domain.
        try await registerFileProviderDomain(for: vault)
        // 更新挂载与解锁状态
        if let index = vaults.firstIndex(where: { $0.id == vaultId }) {
            // 创建新的 VaultInfo 实例，触发 SwiftUI 更新
            var updatedVault = vaults[index]
            updatedVault.isMounted = true
            updatedVault.isUnlocked = true
            updatedVault.isAutoMount = true
            vaults[index] = updatedVault
            saveVaults()
        }
        

        // 恢复并重跑同步队列，重置在途与鉴权失败任务
        SyncManager.forVault(vaultId).recoverQueueOnUnlock()
        
        let sharedDefaults = UserDefaults(suiteName: "5M96Q46T25.group.net.aabg.CloudDrive")
        RegistryDB.shared.delete("lockedVaultId")
        RegistryDB.shared.setString("unlockedVaultId", vaultId)
        sharedDefaults?.removeObject(forKey: "lockedVaultId")
        sharedDefaults?.set(vaultId, forKey: "unlockedVaultId")

        // 广播保险库解锁通知
        FileProviderSync.shared.notifyVaultUnlocked(vaultId: vaultId)
        // DEF-246（AD-307 ④ 同罪裁定）：通知通道降级 vaultId-only——baiduToken/vaultPassword/
        // storagePassword/webdavPassword 明文注入块整体移除。DistributedNotificationCenter 无访问控制，
        // 同用户任意进程可 addObserver 嗅探 userInfo（暴露面大于域 userInfo），明文投递=红线违反；
        // appex 唤醒后由 DomainConfiguration.resolve → 组容器加密 db（CredentialsDB）自读凭据。
        let unlockUserInfo: [AnyHashable: Any] = ["vaultId": vaultId]
        let center = DistributedNotificationCenter.default()
        center.postNotificationName(
            NSNotification.Name("net.aabg.CloudDrive.vaultUnlocked"),
            object: nil,
            userInfo: unlockUserInfo,
            deliverImmediately: true
        )
        
        Task {
            await syncFilesToFileProvider(vaultId: vaultId)
        }
        
        postSystemNotification(title: "CloudDrive", body: L("ui.vault_1_unlocked_successfully.12402eda15", "\(vault.name)"))
        print("✅ AppState: Vault unlocked successfully")
    }
}
