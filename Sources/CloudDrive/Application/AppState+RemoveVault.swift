import SwiftUI
import CloudDriveCore
import CloudDriveCache
import CloudDriveSupport
import CloudDriveStorage
import FileProvider
import Network

extension AppState {
    func deleteVault(_ vault: VaultInfo) {
        guard !vault.isMounted else {
            Logger.shared.warning(.system, "⚠️ AppState: Refused to delete mounted vault: \(vault.name)")
            OperationAuditLog.record(
                op: .delete,
                file: vault.name,
                path: "vault-\(vault.id)",
                crypto: "-",
                result: .fail,
                detail: "deleteRejectedStillMounted"
            )
            return
        }

        print("🗑️ AppState: Completely deleting local vault: \(vault.name)")

        // 1. 从列表中移除并持久化（防止并发回调把该库重新写回）
        vaults.removeAll { $0.id == vault.id }
        saveVaults()

        if currentVault?.id == vault.id {
            vfs.lock()
            isVaultUnlocked = false
            currentVault = nil
        }

        // 2. 彻底清理全部本地数据（凭据、主密钥、registry 配置、同步队列、缓存与整个库目录）
        deleteVaultResources(vault: vault, removeDomain: false)

        // 3. 防御性确保无残留 File Provider Domain
        Task { @MainActor in
            let removed = await removeFileProviderDomain(for: vault)
            OperationAuditLog.record(
                op: .delete,
                file: vault.name,
                path: "vault-\(vault.id)",
                crypto: "-",
                result: removed ? .ok : .fail,
                detail: "deleteLocalVaultFullWipe domainRemoved=\(removed)"
            )
            if removed {
                postSystemNotification(title: "CloudDrive", body: L("ui.local_vault_1_permanently_removed_remote_data_unaffe.7745cad1d2", "\(vault.name)"))
            } else {
                postSystemNotification(title: "CloudDrive", body: L("ui.local_vault_1_removed_but_finder_domain_cleanup_was_.96de89425c", "\(vault.name)"))
            }
        }

        print("✅ AppState: Local vault completely deleted")
    }

    func deleteVaultResources(vault: VaultInfo, removeDomain: Bool = true) {
        print("🧹 AppState: Completely wiping local vault resources: \(vault.name)")
        
        // 1. 从 Keychain/db 中删除密码与主密钥
        deleteWebDAVPassword(for: vault.id)
        deleteVaultPassword(for: vault.id)
        // DEF-239: 去 try? 改 catch + Logger 留痕不 rethrow（外层 UI 删除路径不中断，但零静默）。
        // 对齐 DEF-063 lock.swift 修法：deleteMasterKey 失败留痕，不阻断后续 vault 资源清理。
        // vault.id 是逻辑 ID 非机密，prefix(8) 脱敏与 CredentialStore 日志范式一致。
        do {
            try CredentialStore.shared.deleteMasterKey(forVault: vault.id)
        } catch {
            Logger.shared.error(.system, "⚠️ [AppState] Failed to delete legacy masterkey (vaultId=\(vault.id.prefix(8))…): \(error.localizedDescription)")
        }
        
        // 2. 删除 registry.db 中的单库配置键，防止孤儿被自愈重建复活
        VaultRegistry.shared.removeVaultConfig(for: vault.id)
        
        // 3. 清理共享文件
        cleanupSharedFiles()
        
        // 4. 停止同步队列与活跃进度
        SyncManager.forVault(vault.id).pauseSyncQueue()
        FileProgressPublisher.shared.cancelTransfers(for: vault.id)

        // 5. 彻底清空本地缓存与整个 Vault 数据目录（vfs.db / WAL / SHM / Cache / 元数据）
        do {
            try CacheManager.forVault(vault.id).clearAllCache()
        } catch {
            Logger.shared.error(.system, "⚠️ [AppState] Failed to clear local cache (vaultId=\(vault.id.prefix(8))…): \(error.localizedDescription)")
        }

        let vaultDir = CloudDrivePaths.vaultDirectory(for: vault.id)
        if FileManager.default.fileExists(atPath: vaultDir.path) {
            do {
                try FileManager.default.removeItem(at: vaultDir)
                Logger.shared.info(.system, "✅ AppState: Removed local vault directory for vault-\(vault.id.prefix(8))…")
            } catch {
                Logger.shared.error(.system, "⚠️ [AppState] Failed to remove local vault directory (vaultId=\(vault.id.prefix(8))…): \(error.localizedDescription)")
            }
        }
        
        // 6. 移除 File Provider Domain
        if removeDomain {
            Task {
                await removeFileProviderDomain(for: vault)
            }
        }
    }

    func cleanupSharedFiles() {
        VaultRegistry.shared.clearActiveVaultConfig()
    }

    func removeFileProviderDomain(for vault: VaultInfo) async -> Bool {
        do {
            try await FileProviderDomainService.shared.unregisterDomain(for: vault)
            Logger.shared.info(.system, "✅ AppState: File Provider domain removed: vault-\(vault.id)")
            OperationAuditLog.record(op: .delete, file: vault.name, path: "vault-\(vault.id)", crypto: "-", result: .ok, detail: "unmountDomain")
            return true
        } catch {
            Logger.shared.error(.system, "❌ AppState: Failed to remove File Provider domain vault-\(vault.id): \(error.localizedDescription)")
            OperationAuditLog.record(op: .delete, file: vault.name, path: "vault-\(vault.id)", crypto: "-", result: .fail, detail: "unmountDomain err=\(error.localizedDescription)")
            return false
        }
    }
    
    func unmountVault(_ vault: VaultInfo) {
        print("📤 AppState: Unmounting vault: \(vault.name)")
        
        // 1. 暂停同步队列，防止正在传输的任务发生循环报错或损坏
        SyncManager.forVault(vault.id).pauseSyncQueue()
        
        // 2. 取消该保险库的所有活跃进度指示与系统圆环
        FileProgressPublisher.shared.cancelTransfers(for: vault.id)
        
        // 3. 标记用户主动卸载（关闭 isAutoMount，防止 refreshMountedDomains 立刻又把域注册回来）
        if let index = vaults.firstIndex(where: { $0.id == vault.id }) {
            var updatedVault = vaults[index]
            updatedVault.isAutoMount = false
            vaults[index] = updatedVault
            saveVaults()
        }
        
        if currentVault?.id == vault.id {
            vfs.lock()
            currentVault = nil
            isVaultUnlocked = false
        }
        
        // 4. 真正等待系统 File Provider Domain 移除完成后再更新 UI 状态，避免假报成功
        Task { @MainActor in
            let removed = await removeFileProviderDomain(for: vault)
            if removed {
                if let index = vaults.firstIndex(where: { $0.id == vault.id }) {
                    var updatedVault = vaults[index]
                    updatedVault.isMounted = false
                    updatedVault.isUnlocked = false
                    vaults[index] = updatedVault
                    saveVaults()
                }
                postSystemNotification(title: "CloudDrive", body: L("ui.storage_1_unmounted.60b9d5293b", "\(vault.name)"))
            } else {
                refreshMountedDomains()
                postSystemNotification(title: "CloudDrive", body: L("ui.failed_to_unmount_1_see_logs.a92837caef", "\(vault.name)"))
            }
        }
    }
}
