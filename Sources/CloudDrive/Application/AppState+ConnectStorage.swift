import SwiftUI
import CloudDriveCore
import CloudDriveSupport
import CloudDriveStorage
import FileProvider
import Network

extension AppState {
    func connectUnifiedStorage(
        name: String,
        mode: VaultCreationMode,
        configuration: StorageConfiguration,
        remotePath: String = "/",
        vaultPassword: String? = nil,
        isAutoMount: Bool = true,
        bookmarkData: Data? = nil
    ) async throws {
        guard configuration.isEnabled else {
            throw StorageError.notSupported("Storage protocol not enabled")
        }
        print("🔗 AppState: Unified storage connection: [\(configuration.type.rawValue)] Mode: \(mode.rawValue)")

        let cleanRemotePath = remotePath.isEmpty ? "/" : remotePath
        let encryptedTargetVaultPath = "/" + (cleanRemotePath + "/" + name).split(separator: "/").joined(separator: "/")
        let persistedPath = mode == .createEncrypted
            ? encryptedTargetVaultPath
            : cleanRemotePath
        let isEncrypted = (mode != .directWebDAV)

        var fallbackWebDAVURL: String? = nil
        var fallbackWebDAVUser: String? = nil
        if case .webdav(let wc) = configuration {
            fallbackWebDAVURL = wc.baseURL
            fallbackWebDAVUser = wc.username
        }

        let source = Self.storageSourceKey(storageType: configuration.type, configuration: configuration,
                                           webdavURL: fallbackWebDAVURL, webdavUsername: fallbackWebDAVUser)
        for vault in vaults where !isEncrypted || !vault.isEncrypted {
            let existingSource = Self.storageSourceKey(storageType: vault.storageType, configuration: vault.storageConfig,
                                                       webdavURL: vault.webdavURL, webdavUsername: vault.webdavUsername)
            if source == existingSource, try DirectMappingBoundary.overlaps(persistedPath, vault.storagePath) {
                throw StorageError.notSupported("A direct mount must not overlap another mounted namespace")
            }
        }
        if mode == .directWebDAV {
            let selected = try DirectMappingBoundary.canonical(cleanRemotePath)
            try DirectMappingBoundary.validate(selected, root: "/", allowRoot: true)
            let client = StorageClientFactory.createClient(configuration: configuration)
            let result = try await StorageDirectoryBrowser.browse(client: client, path: selected)
            guard !result.currentIsVault, !result.folders.contains(where: { $0.isVault }) else {
                throw StorageError.notSupported("Select a normal directory without encrypted vaults")
            }
            var parent = selected
            while parent != "/" {
                parent = String(parent[..<(parent.lastIndex(of: "/") ?? parent.startIndex)])
                if parent.isEmpty { parent = "/" }
                let prefix = parent == "/" ? "" : parent
                let hasMaster = try await client.exists(path: prefix + "/masterkey.cryptomator")
                let hasConfig = try await client.exists(path: prefix + "/vault.cryptomator")
                guard !hasMaster, !hasConfig else { throw StorageError.notSupported("Cannot directly mount inside an encrypted vault") }
            }
        }

        // 真正唯一性校验：同一存储源 + 同一远端路径已载入时禁止重复载入（不同源同名允许并存）
        if let existing = findExistingVault(
            storageType: configuration.type,
            configuration: configuration,
            webdavURL: fallbackWebDAVURL,
            webdavUsername: fallbackWebDAVUser,
            remotePath: persistedPath,
            isEncrypted: isEncrypted
        ) {
            OperationAuditLog.record(
                op: .resolve,
                file: name,
                path: persistedPath,
                crypto: "-",
                result: .skip,
                detail: "duplicateVaultBlocked existingId=\(existing.id)"
            )
            throw appPresentationError(existing.isMounted ? "err_duplicate_vault_mounted" : "err_duplicate_vault_unmounted", code: -409, arguments: [existing.name])
        }

        // 同名跨源兼容展示名（无冲突保持原名，有冲突自动追加来源标识）
        let displayName = resolveUniqueDisplayName(
            baseName: name,
            storageType: configuration.type,
            configuration: configuration,
            webdavURL: fallbackWebDAVURL
        )
        
        let vaultId = UUID().uuidString

        print("🆔 AppState: Generated vault ID: \(vaultId)")
        
        // 若为百度网盘存储，将当前 default 模板凭据克隆至新生成的 vaultId，避免重复刷新消耗 token
        if case .baidupan(let panConfig) = configuration {
            let tokenStore = BaiduPanTokenStore()
            tokenStore.cloneCredentials(from: "default", to: vaultId)
            if !panConfig.accessToken.isEmpty {
                try? tokenStore.saveAuthorized(
                    vaultID: vaultId,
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

        // 配置 VFS 与 SyncManager
        let vfs = VirtualFileSystem()
        vfs.configureStorage(configuration: configuration, targetVaultId: vaultId)
        
        // 提取并保存密码/密钥
        let secret: String? = configuration.secret
        
        if let sec = secret {
            guard CredentialStore.shared.saveStoragePassword(sec, for: vaultId),
                  CredentialStore.shared.getStoragePassword(for: vaultId) == sec else { throw StorageError.fileSystemError("Storage credential could not be securely saved") }
            saveWebDAVPassword(sec, for: vaultId) // DEF-130：经 AppState 包装器覆盖（失败→Logger.error→Logs 窗口）
        }
        if let vp = vaultPassword {
            guard CredentialStore.shared.saveVaultPassword(vp, for: vaultId),
                  CredentialStore.shared.getVaultPassword(for: vaultId) == vp else { throw StorageError.fileSystemError("Vault credential could not be securely saved") }
            saveVaultPassword(vp, for: vaultId) // DEF-130：经 AppState 包装器覆盖（失败→Logger.error→Logs 窗口）
        }
        saveCredentialsToAppGroup(vaultId: vaultId, webdavPassword: secret, vaultPassword: vaultPassword) // DEF-130：经 AppState 包装器覆盖（失败→Logger.error→Logs 窗口）

        switch mode {
        case .directWebDAV:
            try await vfs.initializeDirectMappingVault(vaultId: vaultId, storagePath: cleanRemotePath)
        case .createEncrypted:
            guard let vp = vaultPassword, !vp.isEmpty else {
                throw appPresentationError("err_set_vault_password")
            }
            _ = try await vfs.initializeVault(name: displayName, password: vp, storagePath: encryptedTargetVaultPath, vaultId: vaultId)
        case .openExisting:
            guard let vp = vaultPassword, !vp.isEmpty else {
                throw appPresentationError("err_enter_vault_password")
            }
            try await vfs.unlockVault(password: vp, storagePath: cleanRemotePath, vaultId: vaultId)
        }
        
        var vaultInfo = VaultInfo(
            id: vaultId,
            name: displayName,
            storagePath: persistedPath,
            createdAt: Date(),
            storageType: configuration.type,
            storageConfig: configuration,
            webdavURL: fallbackWebDAVURL,
            webdavUsername: fallbackWebDAVUser,
            isMounted: false,
            isEncrypted: isEncrypted,
            // 密码已在本函数内验证且 VFS 已解锁，直接标记已解锁，
            // 避免落库 isUnlocked=false 导致卡片显示「已锁定」并二次弹窗
            isUnlocked: true,
            bookmarkData: bookmarkData,
            isAutoMount: isAutoMount
        )
        
        saveVaultConfigToSharedFile(vaultInfo)
        
        // Persist an unmounted, recoverable entry first: remote vault creation
        // may have succeeded, and a failed Finder registration must not orphan it.
        upsertVaultByIdentity(vaultInfo)
        saveVaults()
        try await registerFileProviderDomain(for: vaultInfo)
        vaultInfo.isMounted = true
        upsertVaultByIdentity(vaultInfo)
        saveVaultConfigToSharedFile(vaultInfo)
        saveVaults()

        self.vfs = vfs
        currentVault = vaultInfo
        isVaultUnlocked = true
        
        Task {
            await syncFilesToFileProvider(vaultId: vaultId)
        }
    }
}
