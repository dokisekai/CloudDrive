import Foundation
import CloudDriveContracts
import CryptomatorCryptoLib

extension VirtualFileSystem {
    // DEF-059 B9-F19（fail-closed 翻转）：探测辅助函数——StorageError.notFound 是合理「不存在」
    // 返回 false；传输/鉴权/5xx 等其他错误一律包装为 VFSError 上抛，杜绝 `(try? …) ?? false`
    // 把探测失败折叠成「文件不存在」导致 vault 路径误诊（返回未解析原路径继续解锁）。
    // 范式对齐 DEF-071 B0-F20（checkDirectoryExists catch notFound→false / catch→throw）。
    private func probeExists(_ storageClient: StorageClient, path: String) async throws -> Bool {
        do {
            return try await storageClient.exists(path: path)
        } catch StorageError.notFound {
            return false
        } catch {
            throw VFSError.fileOperationFailed("Vault path resolution failed: \(error) (probe path: \(path))")
        }
    }

    public func resolveVaultPath(storagePath: String, vaultId: String) async throws -> String {
        guard let storageClient = storageClient else { return storagePath }
        
        var cleanStorage = storagePath.trimmingCharacters(in: .whitespacesAndNewlines)
        if !cleanStorage.hasPrefix("/") {
            cleanStorage = "/" + cleanStorage
        }
        while cleanStorage.hasSuffix("/") && cleanStorage.count > 1 {
            cleanStorage = String(cleanStorage.dropLast())
        }
        
        // 候选 1: storagePath 自身（例如用户直接指定了 /MyVault，或者根目录 /）
        let basePath1 = cleanStorage == "/" ? "" : cleanStorage
        let hasMK1 = try await probeExists(storageClient, path: "\(basePath1)/masterkey.cryptomator")
        let hasSalt1 = try await probeExists(storageClient, path: "\(basePath1)/salt")
        let hasConfig1 = try await probeExists(storageClient, path: "\(basePath1)/vault.cryptomator")
        let hasD1 = try await probeExists(storageClient, path: "\(basePath1)/d")
        
        if hasMK1 || (hasSalt1 && hasConfig1) || hasD1 {
            return cleanStorage
        }
        
        // 候选 2: storagePath/vaultId（如果用户旧版创建时 storagePath 填了 "/"，真正的保险库在 /vaultId）
        let cleanVaultId = vaultId.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if !cleanVaultId.isEmpty {
            let pathWithVaultId = basePath1.isEmpty ? "/\(cleanVaultId)" : "\(basePath1)/\(cleanVaultId)"
            let hasMK2 = try await probeExists(storageClient, path: "\(pathWithVaultId)/masterkey.cryptomator")
            let hasSalt2 = try await probeExists(storageClient, path: "\(pathWithVaultId)/salt")
            let hasConfig2 = try await probeExists(storageClient, path: "\(pathWithVaultId)/vault.cryptomator")
            let hasD2 = try await probeExists(storageClient, path: "\(pathWithVaultId)/d")
            
            if hasMK2 || (hasSalt2 && hasConfig2) || hasD2 {
                return pathWithVaultId
            }
        }
        
        // 候选 3: storagePath/<lastPathComponent>（自愈处理历史重复路径，如 /MyVault/MyVault）
        let lastComponent = (cleanStorage as NSString).lastPathComponent
        if !lastComponent.isEmpty && lastComponent != "/" {
            let pathWithDuplicate = "\(basePath1)/\(lastComponent)"
            let hasMK3 = try await probeExists(storageClient, path: "\(pathWithDuplicate)/masterkey.cryptomator")
            let hasSalt3 = try await probeExists(storageClient, path: "\(pathWithDuplicate)/salt")
            let hasConfig3 = try await probeExists(storageClient, path: "\(pathWithDuplicate)/vault.cryptomator")
            let hasD3 = try await probeExists(storageClient, path: "\(pathWithDuplicate)/d")
            
            if hasMK3 || (hasSalt3 && hasConfig3) || hasD3 {
                // DEF-059 B9-F21：print 通道已删除（stdout 冗余+不经 Logger 脱敏管线），仅保留 logInfo
                logInfo(.system, "🔄 [VFS] Auto-healing: Found vault configuration at nested duplicate path '\(pathWithDuplicate)'")
                return pathWithDuplicate
            }
        }
        
        return cleanStorage
    }

    public func checkExistingVault(storagePath: String) async throws -> (exists: Bool, isStandardCryptomator: Bool, resolvedPath: String) {
        guard let storageClient = storageClient else {
            return (false, false, storagePath)
        }
        let resolved = try await resolveVaultPath(storagePath: storagePath, vaultId: "")
        let basePath = resolved == "/" ? "" : (resolved.hasSuffix("/") ? String(resolved.dropLast()) : resolved)
        
        let hasMK = try await probeExists(storageClient, path: "\(basePath)/masterkey.cryptomator")
        let hasConfig = try await probeExists(storageClient, path: "\(basePath)/vault.cryptomator")
        let hasD = try await probeExists(storageClient, path: "\(basePath)/d")
        let hasSalt = try await probeExists(storageClient, path: "\(basePath)/salt")
        
        if hasMK || (hasConfig && hasD) {
            return (true, true, resolved)
        }
        if hasSalt && hasConfig {
            return (true, false, resolved)
        }
        // DEF-059 B9-F20：单 hasD 弱判据已删除——仅凭 d 子目录存在不能判「标准 Cryptomator vault」
        // （任意含 d 子目录的普通文件夹会被误判）。强信号=masterkey.cryptomator 或 config+d（上方分支）。
        return (false, false, resolved)
    }
}
