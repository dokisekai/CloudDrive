import SwiftUI
import CloudDriveCore
import CloudDriveStorage
import FileProvider
import Network

extension AppState {
    /// 规范化远端路径：去首尾空白与斜杠、合并连续斜杠、统一小写。
    private static func normalizeVaultPath(_ raw: String) -> String {
        let components = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .split(separator: "/")
            .map { $0.lowercased() }
        return components.joined(separator: "/")
    }

    /// 规范化 URL/端点字符串。
    private static func normalizeEndpoint(_ raw: String) -> String {
        raw.trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
    }

    // WebDAV 路径和用户名可能区分大小写。只折叠 URL 的 scheme 和 host。
    private static func webDAVSourceKey(url: String, username: String) -> String {
        let raw = url.trimmingCharacters(in: .whitespacesAndNewlines)
        var components = URLComponents(string: raw)
        let scheme = components?.scheme?.lowercased()
        let host = components?.host?.lowercased()
        components?.scheme = scheme
        components?.host = host
        if (scheme == "https" && components?.port == 443) || (scheme == "http" && components?.port == 80) {
            components?.port = nil
        }
        if var path = components?.percentEncodedPath {
            while path.hasSuffix("/") { path.removeLast() }
            components?.percentEncodedPath = path
        }
        let endpoint = components?.string ?? raw
        return "webdav|url=\(endpoint.utf8.count):\(endpoint)|user=\(username.utf8.count):\(username)"
    }

    /// 计算存储源的规范化唯一标识（用于区分「同一源重复载入」与「不同源同名加密库」）。
    static func storageSourceKey(
        storageType: StorageType,
        configuration: StorageConfiguration?,
        webdavURL: String?,
        webdavUsername: String?
    ) -> String {
        if let config = configuration { return config.connectionIdentity }
        if storageType == .webdav {
            return StorageConfiguration.webdav(WebDAVStorageConfig(baseURL: webdavURL ?? "", username: webdavUsername ?? "", password: "")).connectionIdentity
        }
        let endpoint = normalizeEndpoint(webdavURL ?? "")
        let user = (webdavUsername ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return "\(storageType.rawValue)|url=\(endpoint)|user=\(user)"
    }

    /// 计算保险库的逻辑唯一键（存储源唯一标识 + 远端路径 + 是否加密），用于真正防止同一加密库重复载入，
    /// 同时允许不同存储源上的同名加密库并存。
    func vaultIdentityKey(
        storageType: StorageType,
        configuration: StorageConfiguration?,
        webdavURL: String?,
        webdavUsername: String?,
        remotePath: String,
        isEncrypted: Bool
    ) -> String {
        let source = Self.storageSourceKey(
            storageType: storageType,
            configuration: configuration,
            webdavURL: webdavURL,
            webdavUsername: webdavUsername
        )
        let normalizedPath = storageType == .s3
            ? remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            : remotePath.split(separator: "/").joined(separator: "/")
        return "\(source)|path=\(normalizedPath.utf8.count):\(normalizedPath)|enc=\(isEncrypted ? 1 : 0)"
    }

    func vaultIdentityKey(for vault: VaultInfo) -> String {
        vaultIdentityKey(
            storageType: vault.storageType,
            configuration: vault.storageConfig,
            webdavURL: vault.webdavURL,
            webdavUsername: vault.webdavUsername,
            remotePath: vault.storagePath,
            isEncrypted: vault.isEncrypted
        )
    }

    /// 按逻辑唯一键查找本地已载入的加密库。
    func findExistingVault(
        storageType: StorageType,
        configuration: StorageConfiguration?,
        webdavURL: String? = nil,
        webdavUsername: String? = nil,
        remotePath: String,
        isEncrypted: Bool
    ) -> VaultInfo? {
        let key = vaultIdentityKey(
            storageType: storageType,
            configuration: configuration,
            webdavURL: webdavURL,
            webdavUsername: webdavUsername,
            remotePath: remotePath,
            isEncrypted: isEncrypted
        )
        return vaults.first { vaultIdentityKey(for: $0) == key }
    }

    /// 为同名但不同源（或同源不同路径）的加密库生成可区分的兼容展示名。
    func sourceDisplayLabel(
        storageType: StorageType,
        configuration: StorageConfiguration?,
        webdavURL: String? = nil
    ) -> String {
        if let config = configuration {
            switch config {
            case .baidupan(let cfg):
                let folder = cfg.appFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                return folder.isEmpty ? "百度网盘" : "百度网盘/\(folder)"
            case .webdav(let cfg):
                if let host = URL(string: cfg.baseURL)?.host, !host.isEmpty {
                    return host
                }
                return "WebDAV"
            case .s3(let cfg):
                return cfg.bucket.isEmpty ? "S3" : "S3/\(cfg.bucket)"
            case .smb(let cfg):
                return cfg.host.isEmpty ? "SMB" : "SMB/\(cfg.host)"
            case .nfs(let cfg): return "NFS/\(cfg.host)"
            case .ftp(let cfg):
                return cfg.host.isEmpty ? "FTP" : "FTP/\(cfg.host)"
            case .pan123:
                return "123云盘"
            case .local:
                return "本地"
            }
        }
        if let webdavURL, let host = URL(string: webdavURL)?.host, !host.isEmpty {
            return host
        }
        return storageType.displayName
    }

    /// 若已有同名加密库，自动追加来源后缀（如 `iphone (nas.local)` / `iphone (百度网盘/javatest)`），
    /// 若仍冲突则追加 `#2`、`#3` 编号，保证多个源同名库也可正常导入并在访达与列表中区分。
    func resolveUniqueDisplayName(
        baseName: String,
        storageType: StorageType,
        configuration: StorageConfiguration?,
        webdavURL: String? = nil,
        excludingVaultId: String? = nil
    ) -> String {
        let trimmed = baseName.trimmingCharacters(in: .whitespacesAndNewlines)
        let candidateBase = trimmed.isEmpty ? "Vault" : trimmed
        let existingNames = Set(
            vaults
                .filter { $0.id != excludingVaultId }
                .map { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() }
        )
        if !existingNames.contains(candidateBase.lowercased()) {
            return candidateBase
        }
        let label = sourceDisplayLabel(storageType: storageType, configuration: configuration, webdavURL: webdavURL)
        let suffixed = "\(candidateBase) (\(label))"
        if !existingNames.contains(suffixed.lowercased()) {
            return suffixed
        }
        var index = 2
        while existingNames.contains("\(candidateBase) (\(label) #\(index))".lowercased()) {
            index += 1
        }
        return "\(candidateBase) (\(label) #\(index))"
    }

    /// 按逻辑唯一键插入或更新保险库，防止同一个云端加密库被重复添加到列表中。
    @discardableResult
    func upsertVaultByIdentity(_ vault: VaultInfo) -> VaultInfo {
        let key = vaultIdentityKey(for: vault)
        if let index = vaults.firstIndex(where: { vaultIdentityKey(for: $0) == key }) {
            vaults[index] = vault
            return vault
        }
        vaults.append(vault)
        return vault
    }

    func loadVaults() {
        var result: [VaultInfo] = []
        let loaded = VaultRegistry.shared.loadVaults()
        if !loaded.isEmpty {
            result = loaded
            print("📂 AppState: Loaded \(loaded.count) vaults via VaultRegistry (hydrated)")
        } else if let data = userDefaults.data(forKey: vaultsKey),
                  let decoded = try? JSONDecoder().decode([VaultInfo].self, from: data) {
            result = decoded
            print("📂 AppState: Loaded \(decoded.count) vaults from userDefaults")
        }
        
        // Also check if there are any vaults in App Group sharedDefaults that weren't in result
        if let sharedDefaults = UserDefaults(suiteName: "5M96Q46T25.group.net.aabg.CloudDrive"),
           let data = sharedDefaults.data(forKey: "saved_vaults"),
           let decoded = try? JSONDecoder().decode([VaultInfo].self, from: data) {
            for v in decoded where !result.contains(where: { $0.id == v.id || vaultIdentityKey(for: $0) == vaultIdentityKey(for: v) }) {
                result.append(v)
            }
        }
        
        vaults = result
        if !vaults.isEmpty {
            VaultRegistry.shared.saveVaults(vaults)
        }
    }

    func saveVaults() {
        VaultRegistry.shared.saveVaults(vaults)
        if let encoded = try? JSONEncoder().encode(vaults) {
            userDefaults.set(encoded, forKey: vaultsKey)
            print("💾 AppState: Saved \(vaults.count) vaults")
        }
    }

    func saveVaultConfigToSharedFile(_ vault: VaultInfo) {
        SharedVaultConfigurationWriter.write(vault)
    }
}
