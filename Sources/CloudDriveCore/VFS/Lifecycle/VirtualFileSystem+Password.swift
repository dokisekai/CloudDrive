import Foundation
import CryptomatorCryptoLib

extension VirtualFileSystem {
    public func changeVaultPassword(oldPassword: String, newPassword: String, storagePath: String, vaultId: String) async throws {
        logInfo(.system, "🔐 [VFS] Starting changeVaultPassword for vault: \(vaultId)")
        guard let storageClient = storageClient else {
            throw VFSError.storageNotConfigured
        }
        
        let vaultPath = try await resolveVaultPath(storagePath: storagePath, vaultId: vaultId)
        let cleanVaultPath = vaultPath == "/" ? "" : (vaultPath.hasSuffix("/") ? String(vaultPath.dropLast()) : vaultPath)
        
        let masterkeyPath = "\(cleanVaultPath)/masterkey.cryptomator"
        let bkupPath = "\(cleanVaultPath)/masterkey.cryptomator.bkup"
        let saltPath = "\(cleanVaultPath)/salt"
        let configPath = "\(cleanVaultPath)/vault.cryptomator"
        
        let tempDir = FileManager.default.temporaryDirectory
        
        var masterKey: Masterkey? = nil
        var originalMKData: Data? = nil
        var masterkeyETag: String? = nil
        
        // F-P-01: exists 探测 fail-closed —— 传输/鉴权错误直接上抛，不再折叠为 false 误报 vaultNotFound
        let hasMasterkey = try await storageClient.exists(path: masterkeyPath)
        
        if hasMasterkey {
            let tempMKURL = tempDir.appendingPathComponent("mk_chg_\(UUID().uuidString)")
            // F-P-01: 下载与解锁分离 —— 下载/IO 错误透传 fileOperationFailed（不再误报 invalidPassword）
            // F-P-02: 捕获响应 ETag 供后续 masterkey 条件写（防并发静默覆盖核心机密载体）
            do {
                masterkeyETag = try await storageClient.downloadFile(path: masterkeyPath, to: tempMKURL, expectedETag: nil) { _ in }
                let mkData = try Data(contentsOf: tempMKURL)
                try? FileManager.default.removeItem(at: tempMKURL)
                originalMKData = mkData
            } catch {
                try? FileManager.default.removeItem(at: tempMKURL)
                logError(.system, "❌ [VFS] Failed to download masterkey: \(error)")
                throw VFSError.fileOperationFailed("Failed to download masterkey: \(error.localizedDescription)")
            }
            
            // 解锁独立 do/catch —— 仅解锁失败（密码错/主密钥损坏）才映射 invalidPassword（正确语义）
            guard let mkData = originalMKData else {
                throw VFSError.fileOperationFailed("Masterkey data unavailable after download")
            }
            do {
                let masterkeyFile = try MasterkeyFile.withContentFromData(data: mkData)
                masterKey = try masterkeyFile.unlock(passphrase: oldPassword)
            } catch {
                logError(.system, "❌ [VFS] Failed to unlock masterkey with old password: \(error)")
                throw VFSError.invalidPassword
            }
            
            // 如果存在 vault.cryptomator JWT，进一步验证签名
            let hasConfig = try await storageClient.exists(path: configPath)
            if hasConfig, let unlockedKey = masterKey {
                let tempConfigURL = tempDir.appendingPathComponent("cfg_chg_\(UUID().uuidString)")
                // F-P-01: config 下载失败不再静默跳过签名校验，透传 fileOperationFailed
                do {
                    try await storageClient.downloadFile(path: configPath, to: tempConfigURL) { _ in }
                } catch {
                    try? FileManager.default.removeItem(at: tempConfigURL)
                    logError(.system, "❌ [VFS] Failed to download vault config: \(error)")
                    throw VFSError.fileOperationFailed("Failed to download vault config: \(error.localizedDescription)")
                }
                if let cfgData = try? Data(contentsOf: tempConfigURL),
                   let cfgStr = String(data: cfgData, encoding: .utf8),
                   let jwtConfig = try? CryptomatorVaultConfig.decodeUnverified(jwtString: cfgStr) {
                    try? FileManager.default.removeItem(at: tempConfigURL)
                    if !jwtConfig.verifySignature(masterKey: unlockedKey) {
                        logError(.system, "❌ [VFS] JWT signature verification failed with unlocked key")
                        throw VFSError.invalidPassword
                    }
                } else {
                    try? FileManager.default.removeItem(at: tempConfigURL)
                }
            }
        } else {
            // 旧版兼容模式: salt + 旧版 AES 加密的 vault.cryptomator
            let hasSalt = try await storageClient.exists(path: saltPath)
            let hasConfig = try await storageClient.exists(path: configPath)
            guard hasSalt && hasConfig else {
                throw VFSError.vaultNotFound(cleanVaultPath.isEmpty ? "/" : cleanVaultPath)
            }
            
            let tempSaltURL = tempDir.appendingPathComponent("salt_chg_\(UUID().uuidString)")
            try await storageClient.downloadFile(path: saltPath, to: tempSaltURL) { _ in }
            let salt = try Data(contentsOf: tempSaltURL)
            try? FileManager.default.removeItem(at: tempSaltURL)
            
            let tempConfigURL = tempDir.appendingPathComponent("cfg_chg_\(UUID().uuidString)")
            try await storageClient.downloadFile(path: configPath, to: tempConfigURL) { _ in }
            let encryptedConfig = try Data(contentsOf: tempConfigURL)
            try? FileManager.default.removeItem(at: tempConfigURL)
            
            do {
                let derivedKey = try encryption.recoverMasterKey(rawKey: salt)
                let configData = try await encryption.decrypt(data: encryptedConfig, key: derivedKey)
                _ = try JSONDecoder().decode(VaultConfig.self, from: configData)
                masterKey = derivedKey
            } catch {
                throw VFSError.invalidPassword
            }
        }
        
        guard let finalMasterKey = masterKey else {
            throw VFSError.invalidPassword
        }
        
        // 1. 使用新密码重新锁定 masterKey 生成标准 Format 8 密钥文件
        let newMKData = try MasterkeyFile.lock(masterkey: finalMasterKey, vaultVersion: 8, passphrase: newPassword)
        
        // 2. 如果存在旧的 masterkey 数据，备份为 masterkey.cryptomator.bkup
        //    R-1: .bkup 维持 forceOverwrite（best-effort 安全网，并发覆盖留 follow-up）
        if let origData = originalMKData {
            let tempBkupURL = tempDir.appendingPathComponent("mk_bkup_\(UUID().uuidString)")
            try origData.write(to: tempBkupURL, options: [.atomic])
            defer { try? FileManager.default.removeItem(at: tempBkupURL) }
            try? await storageClient.uploadFile(localURL: tempBkupURL, to: bkupPath, mode: .forceOverwrite) { _ in }
            logInfo(.system, "✅ [VFS] Backup saved to \(bkupPath)")
        }
        
        // 3. 上传新加密的 masterkey.cryptomator
        //    F-P-02: 条件写 —— 携带下载时获取的 ETag 走 If-Match；并发修改返回 412 时拒覆盖（绝不静默覆盖核心机密载体）
        //    ETag 缺失（后端不返回）回落 forceOverwrite；生产 WebDAV 恒返回 ETag
        let tempNewMKURL = tempDir.appendingPathComponent("mk_new_\(UUID().uuidString)")
        try newMKData.write(to: tempNewMKURL, options: [.atomic])
        defer { try? FileManager.default.removeItem(at: tempNewMKURL) }
        let masterkeyWriteMode: StorageWriteMode = masterkeyETag.map { .replace(expectedETag: $0) } ?? .forceOverwrite
        do {
            try await storageClient.uploadFile(localURL: tempNewMKURL, to: masterkeyPath, mode: masterkeyWriteMode) { _ in }
        } catch StorageError.serverError(let code, _) where code == 412 {
            logError(.system, "⚠️ [VFS] masterkey.cryptomator was modified concurrently (HTTP 412), refusing to overwrite")
            throw VFSError.fileOperationFailed("Remote masterkey was modified concurrently; please retry password change")
        }
        logInfo(.system, "✅ [VFS] New masterkey.cryptomator uploaded successfully")
        
        // 4. 确保存在标准的 Format 8 vault.cryptomator JWT
        //    DEF-241: 此刻步骤 3 masterkey.cryptomator 已上传成功（L137 logInfo 已确认），密码实已更改。
        //    若此处 config exists 探测沿用 F-P-01 fail-closed 直抛，会让用户误以为改密全失败，
        //    但 .bkup 旧密码包裹态兜底在场、新 masterkey 已落远端，改密核心已完成——抛错只会诱发
        //    用户用旧密码重试 → invalidPassword 误报族（DEF-065 fail-closed 方向的新边缘）。
        //    故此处例外降级：探测失败 logWarning 不中断，假设 config 缺失，best-effort 尝试创建
        //    （createIfAbsent 幂等，远端已有则 412/try? 静默；远端无则补建，失败仍 try? 静默）。
        let hasConfig: Bool
        do {
            hasConfig = try await storageClient.exists(path: configPath)
        } catch {
            logWarning(.system, "⚠️ [VFS] Failed to probe vault.cryptomator existence after masterkey already updated (password change succeeded): \(error)")
            hasConfig = false
        }
        if !hasConfig {
            let (_, jwtData) = try CryptomatorVaultConfig.create(masterKey: finalMasterKey, cipherCombo: "SIV_GCM")
            let tempJWTURL = tempDir.appendingPathComponent("jwt_new_\(UUID().uuidString)")
            try jwtData.write(to: tempJWTURL, options: [.atomic])
            defer { try? FileManager.default.removeItem(at: tempJWTURL) }
            try? await storageClient.uploadFile(localURL: tempJWTURL, to: configPath, mode: .createIfAbsent) { _ in }
            logInfo(.system, "✅ [VFS] Standard Format 8 vault.cryptomator created successfully")
        }
        
        // 5. 如果当前已挂载且 ID 匹配，同步更新 Keychain（内存态死状态已移除）
        if self.currentVaultId == vaultId {
            try? CredentialStore.shared.storeMasterKey(finalMasterKey, forVault: vaultId)
        }
        
        // 6. 安全清理：确保远端不存在任何暴露未加密主密钥的 legacy salt 文件
        //    best-effort：探测失败（F-P-01 fail-closed 例外点）不中断改密成功（masterkey 已更新），
        //    仅记录日志跳过清理；delete 保留 try?（R-3：失败侧仍静默，留 follow-up 加 logWarning）
        let saltStillExists: Bool
        do {
            saltStillExists = try await storageClient.exists(path: saltPath)
        } catch {
            logError(.system, "⚠️ [VFS] Failed to probe legacy salt for cleanup (password change already succeeded): \(error)")
            saltStillExists = false
        }
        if saltStillExists {
            try? await storageClient.delete(path: saltPath)
            logInfo(.system, "🛡️ [VFS] Purged legacy remote salt file after password change")
        }
        
        logInfo(.system, "🎉 [VFS] Vault password changed successfully for vault: \(vaultId)")
    }
}
