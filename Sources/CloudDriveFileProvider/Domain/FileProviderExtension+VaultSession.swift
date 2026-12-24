import Foundation
import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore
import CloudDriveStorage

extension FileProviderExtension {
    func configureAndLoadVault(_ vault: VaultInfo) {
        logInfo(.system, "⚙️ Configuring and loading vault: \(vault.name) (isEncrypted: \(vault.isEncrypted), type: \(vault.storageType.rawValue))")
        self.vfs = VirtualFileSystem(vaultId: vault.id)
        
        unlockTask = Task {
            guard vault.isStorageEnabled else {
                throw StorageError.notSupported(vault.storageType == .baidupan ? "Baidu Pan direct access disabled due to API rate limits. Use WebDAV." : "Only WebDAV is enabled")
            }
            let targetVault = vault
            
            // Prefer the saved WebDAV configuration.
            if let config = targetVault.storageConfig {
                let storagePassword = self.webdavPasswordFromUserInfo ?? self.getWebDAVPassword(for: targetVault.id) ?? ""
                let effectiveConfig = (config.secret ?? "").isEmpty && !storagePassword.isEmpty ? config.replacingSecret(storagePassword) : config
                if case .baidupan(let panConfig) = targetVault.storageConfig {
                    let tokenStore = BaiduPanTokenStore()
                    tokenStore.cloneCredentials(from: "default", to: targetVault.id)
                    // 防陈旧 token 覆盖（对齐 BaiduPanAPIClient.init L57-77 的 ownUsableRecord 守卫）：
                    // panConfig 里的 accessToken 是 vault 配置持久化的快照，可能早于主 App 刷新轮换。
                    // refresh_token 一次性消耗，用旧值覆盖刷新后的新 token 必然 invalid_grant → 强制重扫码。
                    // 故仅当克隆 default 后本 vault 仍无可用凭据时，才回退用 panConfig 快照。
                    if !panConfig.accessToken.isEmpty,
                       tokenStore.ownUsableRecordPublic(targetVault.id) == nil {
                        try? tokenStore.saveAuthorized(
                            vaultID: targetVault.id,
                            appID: panConfig.appID,
                            clientID: panConfig.appKey,
                            accessToken: panConfig.accessToken,
                            refreshToken: panConfig.refreshToken,
                            expiresIn: 25 * 86400
                        )
                        try? tokenStore.saveAuthorized(
                            vaultID: "default",
                            appID: panConfig.appID,
                            clientID: panConfig.appKey,
                            accessToken: panConfig.accessToken,
                            refreshToken: panConfig.refreshToken,
                            expiresIn: 25 * 86400
                        )
                    }
                }
                var finalVault = targetVault
                finalVault.storageConfig = effectiveConfig
                let client = StorageClientFactory.createClient(for: finalVault, fallbackPassword: storagePassword)
                self.vfs.configureStorage(client: client)
                
                let effectiveStoragePath = targetVault.storagePath.isEmpty ? "/" : targetVault.storagePath
                if targetVault.isEncrypted {
                    logInfo(.system, "🔐 Vault is encrypted mode, unlocking (path: \(effectiveStoragePath))...")
                    guard let vaultPassword = self.vaultPasswordFromUserInfo ?? self.getVaultPassword(for: targetVault.id) else {
                        logError(.system, "❌ Failed to get vault encryption password")
                        throw VFSError.vaultLocked
                    }
                    try await self.vfs.unlockVault(password: vaultPassword, storagePath: effectiveStoragePath, vaultId: targetVault.id)
                    logSuccess(.system, "✅ Encrypted vault unlocked successfully")
                } else {
                    logInfo(.system, "📂 Vault is direct mapping mode")
                    try await self.vfs.initializeDirectMappingVault(vaultId: targetVault.id, storagePath: effectiveStoragePath)
                    logSuccess(.system, "✅ Direct mapping vault initialized successfully")
                }
                await VaultIgnoreManager.shared.loadIgnoreRules(vaultId: targetVault.id, vfs: self.vfs)
                self.syncManager.recoverQueueOnUnlock()
                _ = self.syncManager.autoHealConsistencyIfNeeded()
                self.resumeRetentionDelivery()
                await EnumeratorSignaler.shared.signalAuthResolved(for: self.domain)
                await EnumeratorSignaler.shared.signalImmediately(for: self.domain)
                return
            }
            
            if let webdavURL = targetVault.webdavURL,
               let webdavUsername = targetVault.webdavUsername,
               let url = URL(string: webdavURL) {
                
                logInfo(.webdav, "🔧 Configuring WebDAV storage")
                let password = self.webdavPasswordFromUserInfo ?? self.getWebDAVPassword(for: targetVault.id) ?? ""
                
                self.vfs.configureWebDAV(baseURL: url, username: webdavUsername, password: password)
                
                let effectiveStoragePath = targetVault.storagePath
                
                if targetVault.isEncrypted {
                    logInfo(.system, "🔐 Vault is encrypted mode, unlocking (path: \(effectiveStoragePath))...")
                    guard let vaultPassword = self.vaultPasswordFromUserInfo ?? self.getVaultPassword(for: targetVault.id) else {
                        logError(.system, "❌ Failed to get vault encryption password")
                        throw VFSError.vaultLocked
                    }
                    try await self.vfs.unlockVault(password: vaultPassword, storagePath: effectiveStoragePath, vaultId: targetVault.id)
                    logSuccess(.system, "✅ Encrypted vault unlocked successfully")
                } else {
                    logInfo(.system, "📂 Vault is direct mapping mode")
                    try await self.vfs.initializeDirectMappingVault(vaultId: targetVault.id, storagePath: effectiveStoragePath)
                    logSuccess(.system, "✅ Direct mapping vault initialized successfully")
                }
                await VaultIgnoreManager.shared.loadIgnoreRules(vaultId: targetVault.id, vfs: self.vfs)
                self.syncManager.recoverQueueOnUnlock()
                _ = self.syncManager.autoHealConsistencyIfNeeded()
                self.resumeRetentionDelivery()
                await EnumeratorSignaler.shared.signalAuthResolved(for: self.domain)
                await EnumeratorSignaler.shared.signalImmediately(for: self.domain)
                return
            } else {
                throw StorageError.notConfigured
            }
        }
    }
    
    func getWebDAVPassword(for vaultId: String) -> String? {
        return CredentialStore.shared.getStoragePassword(for: vaultId)
    }
    
    func getVaultPassword(for vaultId: String) -> String? {
        return CredentialStore.shared.getVaultPassword(for: vaultId)
    }
    
}
