import Foundation
import CloudDriveCore
import CloudDriveStorage
import CloudDriveSupport

extension AppState {
    /// Import retains the exact old library ID and location but no old secret
    /// or trust qualification. Explicit user entry verifies the remote before
    /// saving new local credentials and registering a new eligible domain.
    func authorizeImportedLegacyVault(vaultID: String, storagePassword: String, vaultPassword: String) async throws {
        guard !UpgradeMaintenanceGate.isActive,
              RegistryDB.shared.getString("legacy_config_only_" + vaultID) == "1",
              let vault = vaults.first(where: { $0.id == vaultID }),
              !vault.isMounted, vault.isStorageEnabled else {
            throw VFSError.vaultLocked
        }

        let config: StorageConfiguration
        if let stored = vault.storageConfig {
            config = stored.replacingSecret(storagePassword)
        } else if vault.storageType == .webdav, let url = vault.webdavURL, let username = vault.webdavUsername {
            config = .webdav(WebDAVStorageConfig(baseURL: url, username: username, password: storagePassword))
        } else {
            throw VFSError.storageNotConfigured
        }
        // The storage qualification gate is not weakened for legacy files.
        guard try await StorageClientFactory.testConnection(configuration: config) else {
            throw StorageError.authenticationFailed
        }
        if vault.isEncrypted {
            guard !vaultPassword.isEmpty else { throw VFSError.invalidPassword }
            // Reads and authenticates the existing Cryptomator vault format;
            // no masterkey rewrite or new vault creation.
            let validation = VirtualFileSystem()
            validation.configureStorage(configuration: config, targetVaultId: vault.id)
            try await validation.unlockVault(password: vaultPassword,
                storagePath: vault.storagePath.isEmpty ? "/" : vault.storagePath, vaultId: vault.id)
        }

        guard !UpgradeMaintenanceGate.isActive,
              let current = vaults.first(where: { $0.id == vaultID }), !current.isMounted,
              current.storagePath == vault.storagePath,
              current.storageConfig == vault.storageConfig,
              current.webdavURL == vault.webdavURL, current.webdavUsername == vault.webdavUsername else {
            throw VFSError.vaultLocked
        }
        guard CredentialStore.shared.saveStoragePassword(storagePassword, for: vaultID) else {
            throw CocoaError(.fileWriteUnknown)
        }
        if vault.isEncrypted, !CredentialStore.shared.saveVaultPassword(vaultPassword, for: vaultID) {
            throw CocoaError(.fileWriteUnknown)
        }

        try await remountVault(current, force: true)
        RegistryDB.shared.setString("legacy_authorized_" + vaultID, "1")
        // Keep legacy_config_only forever: future reads must not fall back
        // to credentials associated with an untrusted historical installation.
    }
}
