import SwiftUI
import CloudDriveCore
import CloudDriveSupport
import CloudDriveStorage
import FileProvider
import Network

extension AppState {

    func updateVault(_ updatedVault: VaultInfo, newStoragePassword: String? = nil, newVaultPassword: String? = nil) throws {
        if let index = vaults.firstIndex(where: { $0.id == updatedVault.id }) {
            let existing = vaults[index]
            if existing.storageType != updatedVault.storageType
                || (existing.storageType == .webdav && vaultIdentityKey(for: existing) != vaultIdentityKey(for: updatedVault)) {
                throw VFSError.fileOperationFailed(LocalizationCatalog.shared.text("err_switch_storage", language: .english))
            }
            vaults[index] = updatedVault
            saveVaults()
            VaultRegistry.shared.saveVaults(vaults)
            
            if let sp = newStoragePassword, !sp.isEmpty {
                // DEF-130：捕获 Bool，失败时 Logger.error（fail-open→可观测），UI 感知=Logs 窗口
                if !CredentialStore.shared.saveStoragePassword(sp, for: updatedVault.id) {
                    Logger.shared.error(.database, "AppState.updateVault: saveStoragePassword failed (vaultId=\(updatedVault.id.prefix(8))…)")
                }
            }
            if let vp = newVaultPassword, !vp.isEmpty {
                // DEF-130：捕获 Bool，失败时 Logger.error（fail-open→可观测），UI 感知=Logs 窗口
                if !CredentialStore.shared.saveVaultPassword(vp, for: updatedVault.id) {
                    Logger.shared.error(.database, "AppState.updateVault: saveVaultPassword failed (vaultId=\(updatedVault.id.prefix(8))…)")
                }
            }
            if currentVault?.id == updatedVault.id {
                currentVault = updatedVault
                VaultRegistry.shared.saveActiveVaultConfig(updatedVault)
            }
        }
    }

    func changeVaultPassword(vault: VaultInfo, oldPassword: String, newPassword: String) async throws {
        try await VaultLifecycleService.shared.changeVaultPassword(vault: vault, oldPassword: oldPassword, newPassword: newPassword)
        // DEF-130：经 AppState.saveVaultPassword 包装器覆盖——失败时 Logger.error（fail-open→可观测）
        saveVaultPassword(newPassword, for: vault.id)
    }

    func updateBookmark(for vaultId: String, bookmark: Data) {
        if let index = vaults.firstIndex(where: { $0.id == vaultId }) {
            var updated = vaults[index]
            updated.bookmarkData = bookmark
            vaults[index] = updated
            saveVaults()
            if let sharedDefaults = UserDefaults(suiteName: "5M96Q46T25.group.net.aabg.CloudDrive") {
                sharedDefaults.set(bookmark, forKey: "vault_bookmark_\(vaultId)")
                sharedDefaults.set(bookmark, forKey: "active_vault_bookmark")
            }
        }
    }
}
