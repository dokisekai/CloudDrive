import Foundation
import CryptomatorCryptoLib

// DEF-067 子缺陷 8b（AD-186 R-4 A-minimal）：unlockVault 最小重入防护。
// VirtualFileSystem 是 class（非 actor），并发 unlockVault 会交错裸写
// currentVaultId/database/cryptomatorFormat/activeProvider；本守卫仅防同实例重入，
// 深度线程模型（actor 化）归 DEF-058。
private final class UnlockReentryGuard: @unchecked Sendable {
    private let lock = NSLock()
    private var inProgress = Set<ObjectIdentifier>()

    /// 进入临界区；同实例已有解锁进行中时返回 false（调用方据此抛错拒绝重入）。
    func enter(_ object: AnyObject) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return inProgress.insert(ObjectIdentifier(object)).inserted
    }

    func leave(_ object: AnyObject) {
        lock.lock()
        defer { lock.unlock() }
        inProgress.remove(ObjectIdentifier(object))
    }
}

private let unlockReentryGuard = UnlockReentryGuard()

private enum VaultUnlockCacheKeys {
    static let configJWT = "cached_vault_config_jwt"
    static let masterkeyJSON = "cached_masterkey_json"
    static let resolvedPath = "cached_vault_resolved_path"
    static let storagePath = "cached_vault_storage_path"
}

extension VirtualFileSystem {
    public func unlockVault(password: String, storagePath: String, vaultId: String) async throws {
        // DEF-067 子缺陷 8b：重入即抛错，不交错裸写会话状态
        guard unlockReentryGuard.enter(self) else {
            throw VFSError.fileOperationFailed("unlock already in progress")
        }
        defer { unlockReentryGuard.leave(self) }
        // DEF-067 子缺陷 2：入口提前写 currentVaultId 已移除——仅成功路径末尾单次赋值，
        // 失败路径零残留（didSet 会抹 activeProvider/isEncryptedVault，提前写会污染上一个健康 vault 会话）
        print("🔓 [VFS] Unlocking vault")
        print("   Vault ID: \(vaultId)")
        print("   Storage path: \(storagePath)")
        
        guard let storageClient = storageClient else {
            throw VFSError.storageNotConfigured
        }

        // 快速路径：优先使用本地已存在的 vfs.db 中缓存的 Format 8 vault.cryptomator 与 masterkey.cryptomator 密文快照。
        // 仅当 vfs.db 已存在（避免失败解锁时新建空 DB 违背零写不变量）、storagePath 一致、本地密码解封 masterkey 成功且 JWT HMAC 签名校验通过时才直接就绪（零网络请求）。
        // 若缓存缺失、损坏、storagePath 变更或密码本地解封失败（例如其他设备修改了密码），自动回退到下方远端流程。
        if let cachedDB = try? {
            let dbPath = CloudDrivePaths.vaultDirectory(for: vaultId).appendingPathComponent("vfs.db")
            guard FileManager.default.fileExists(atPath: dbPath.path) else {
                throw VFSError.databaseError("No cached vfs.db")
            }
            let db = VFSDatabase(vaultId: vaultId)
            try db.load(vaultId: vaultId, basePath: "")
            return db
        }(),
           let cachedStoragePath = try? cachedDB.vaultSettingsRepo.get(key: VaultUnlockCacheKeys.storagePath),
           cachedStoragePath == storagePath,
           let cachedResolvedPath = try? cachedDB.vaultSettingsRepo.get(key: VaultUnlockCacheKeys.resolvedPath),
           let cachedConfigStr = try? cachedDB.vaultSettingsRepo.get(key: VaultUnlockCacheKeys.configJWT),
           let cachedMKJSON = try? cachedDB.vaultSettingsRepo.get(key: VaultUnlockCacheKeys.masterkeyJSON),
           let cachedMKData = cachedMKJSON.data(using: .utf8),
           let jwtConfig = try? CryptomatorVaultConfig.decodeUnverified(jwtString: cachedConfigStr),
           let masterkeyFile = try? MasterkeyFile.withContentFromData(data: cachedMKData),
           let unlockedKey = try? masterkeyFile.unlock(passphrase: password),
           jwtConfig.verifySignature(masterKey: unlockedKey) {
            let cachedScheme: CryptorScheme = (jwtConfig.payload.cipherCombo == "SIV_CTRMAC") ? .sivCtrMac : .sivGcm
            let cachedThreshold = jwtConfig.payload.shorteningThreshold
            let format = CryptomatorFormat(
                masterkey: unlockedKey,
                storageClient: storageClient,
                basePath: cachedResolvedPath,
                scheme: cachedScheme,
                shorteningThreshold: cachedThreshold
            )
            let rootRemotePath = try format.getDirPath(dirId: Data([]))
            try? cachedDB.insertDirectory(
                id: rootId,
                name: "Root",
                parentId: nil,
                encryptedId: "",
                remotePath: rootRemotePath
            )
            self.database = cachedDB
            self.cryptomatorFormat = format
            self.currentVaultId = vaultId
            syncManager.vaultEntryPolicy = format
            self.isEncryptedVault = true
            self.isDirectMappingVault = false
            self.activeProvider = EncryptedVFSProvider(
                vaultId: vaultId,
                cryptomatorFormat: format,
                storageClient: storageClient,
                database: cachedDB,
                syncManager: syncManager,
                cacheManager: cacheManager
            )
            try? CredentialStore.shared.storeMasterKey(unlockedKey, forVault: vaultId)
            logInfo(.system, "⚡ [VFS] Vault unlocked from local encrypted cache (0 network requests): \(vaultId)")
            return
        }

        let vaultPath = try await resolveVaultPath(storagePath: storagePath, vaultId: vaultId)
        var resolvedVaultPath = vaultPath == "/" ? "" : (vaultPath.hasSuffix("/") ? String(vaultPath.dropLast()) : vaultPath)
        print("📁 [VFS] Resolved vault path: '\(resolvedVaultPath.isEmpty ? "/" : resolvedVaultPath)'")
        
        var configPath = "\(resolvedVaultPath)/vault.cryptomator"
        var masterkeyPath = "\(resolvedVaultPath)/masterkey.cryptomator"
        var saltPath = "\(resolvedVaultPath)/salt"
        
        var masterKey: Masterkey? = nil
        var detectedScheme: CryptorScheme = .sivGcm
        var shorteningThreshold: Int = 220
        var cachedFormat8ConfigStr: String? = nil
        var cachedFormat8MKData: Data? = nil
        let tempDir = FileManager.default.temporaryDirectory
        
        // DEF-067 子缺陷 6（AD-186 R-3A）：两块调试整目录 LIST 已删除（隐私噪音+每次解锁 2 次远程 IO）
        // DEF-067 子缺陷 1（fail-closed 不变量 1）：探测错误一律上抛，不再折叠为 false——
        // 传输错误被误判「vault 不存在」会触发写侧自愈初始化，属 fail-open 红线
        var hasConfig: Bool
        var hasMasterkey: Bool
        do {
            hasConfig = try await storageClient.exists(path: configPath)
            hasMasterkey = try await storageClient.exists(path: masterkeyPath)
        } catch {
            logError(.system, "❌ [VFS] Failed to probe vault files (configPath: \(configPath), masterkeyPath: \(masterkeyPath)): \(error)")
            throw VFSError.fileOperationFailed("Failed to probe vault files existence: \(error)")
        }
        logInfo(.system, "🔍 [VFS] Checking vault files existence - configPath: \(configPath) (exists: \(hasConfig)), masterkeyPath: \(masterkeyPath) (exists: \(hasMasterkey))")
        
        // 自愈容错：如果指定子目录未找到配置或密钥，自动探测根目录是否有 masterkey/config
        // DEF-067 子缺陷 3（AD-186 R-2B）：重定向行为保留，但探测必须正面成功才采纳（fail-closed 不变量 3），
        // 采纳时 logWarning 显式留痕（静默改挂另一 vault 位置属语义重定向风险）；探测失败=解锁失败，不静默换目标
        if !hasConfig && !hasMasterkey && !resolvedVaultPath.isEmpty {
            let rootConfig = "/vault.cryptomator"
            let rootMK = "/masterkey.cryptomator"
            let rootHasConfig: Bool
            let rootHasMK: Bool
            do {
                rootHasConfig = try await storageClient.exists(path: rootConfig)
                rootHasMK = try await storageClient.exists(path: rootMK)
            } catch {
                logError(.system, "❌ [VFS] Failed to probe root vault files (configPath: \(rootConfig), masterkeyPath: \(rootMK)): \(error)")
                throw VFSError.fileOperationFailed("Failed to probe root vault files existence: \(error)")
            }
            if rootHasConfig || rootHasMK {
                logWarning(.system, "🔄 [VFS] Auto-healing: Found vault configuration at root directory instead of '\(resolvedVaultPath)'")
                resolvedVaultPath = ""
                configPath = rootConfig
                masterkeyPath = rootMK
                saltPath = "/salt"
                hasConfig = rootHasConfig
                hasMasterkey = rootHasMK
            } else {
                let lastComponent = (resolvedVaultPath as NSString).lastPathComponent
                if !lastComponent.isEmpty && lastComponent != "/" {
                    let dupConfig = "\(resolvedVaultPath)/\(lastComponent)/vault.cryptomator"
                    let dupMK = "\(resolvedVaultPath)/\(lastComponent)/masterkey.cryptomator"
                    let dupHasConfig: Bool
                    let dupHasMK: Bool
                    do {
                        dupHasConfig = try await storageClient.exists(path: dupConfig)
                        dupHasMK = try await storageClient.exists(path: dupMK)
                    } catch {
                        logError(.system, "❌ [VFS] Failed to probe nested duplicate vault directory '\(resolvedVaultPath)/\(lastComponent)': \(error)")
                        throw VFSError.fileOperationFailed("Failed to probe nested duplicate vault directory: \(error)")
                    }
                    if dupHasConfig || dupHasMK {
                        logWarning(.system, "🔄 [VFS] Auto-healing: Found vault configuration at nested duplicate directory '\(resolvedVaultPath)/\(lastComponent)'")
                        resolvedVaultPath = "\(resolvedVaultPath)/\(lastComponent)"
                        configPath = dupConfig
                        masterkeyPath = dupMK
                        saltPath = "\(resolvedVaultPath)/salt"
                        hasConfig = dupHasConfig
                        hasMasterkey = dupHasMK
                    }
                }
            }
        }
        
        // 自愈创建：若远端目录完全未初始化（既无 vault.cryptomator，也无 masterkey.cryptomator，且无 d 目录），
        // 且用户提供了合法密码，自动补齐标准 Cryptomator Format 8 初始化
        // DEF-067 子缺陷 1（fail-closed 不变量 2）：自动初始化只基于正面证据——持有成功的 LIST 结果
        // 且其证明目录为空/无 vault 痕迹；任何探测错误=拒绝初始化并上抛。
        // 注：listDirectory 对不存在目录的行为后端不一致（Local/Baidu→notFound，WebDAV→serverError(404)），
        // 本闸门严格传播不设 notFound 特判（AD-186 R-1B 字面口径）——不存在目录的 auto-init 现抛错（见 impl-notes §6）
        if !hasConfig && !hasMasterkey {
            let dDirPath = "\(resolvedVaultPath)/d"
            let hasDDir: Bool
            do {
                hasDDir = try await storageClient.exists(path: dDirPath)
            } catch {
                logError(.system, "❌ [VFS] Failed to probe vault d directory (path: \(dDirPath)): \(error)")
                throw VFSError.fileOperationFailed("Failed to probe vault d directory: \(error)")
            }
            if !hasDDir {
                // 检查目录内是否存在其他非隐藏数据文件，仅当 LIST 成功返回且为空时才执行安全自愈初始化
                let existingItems: [StorageResource]
                do {
                    existingItems = try await storageClient.listDirectory(path: resolvedVaultPath)
                } catch {
                    logError(.system, "❌ [VFS] Failed to list vault directory before auto-healing initialization (path: \(resolvedVaultPath.isEmpty ? "/" : resolvedVaultPath)): \(error)")
                    throw VFSError.fileOperationFailed("Failed to list vault directory before auto-healing initialization: \(error)")
                }
                let hasMeaningfulData = existingItems.contains { !$0.displayName.hasPrefix(".") }
                if !hasMeaningfulData {
                    logInfo(.system, "🛠️ [VFS] Remote vault is uninitialized or aborted in previous run. Performing auto-healing initialization with provided password...")
                    let vaultName = (resolvedVaultPath as NSString).lastPathComponent.isEmpty ? "Vault" : (resolvedVaultPath as NSString).lastPathComponent
                    do {
                        _ = try await self.initializeVault(name: vaultName, password: password, storagePath: resolvedVaultPath, vaultId: vaultId)
                        do {
                            hasConfig = try await storageClient.exists(path: configPath)
                            hasMasterkey = try await storageClient.exists(path: masterkeyPath)
                        } catch {
                            logError(.system, "❌ [VFS] Failed to verify vault files after auto-healing initialization: \(error)")
                            throw VFSError.fileOperationFailed("Failed to verify vault files after auto-healing initialization: \(error)")
                        }
                        logSuccess(.system, "🎉 [VFS] Auto-healing initialization succeeded! configExists: \(hasConfig), masterkeyExists: \(hasMasterkey)")
                    } catch {
                        logError(.system, "❌ [VFS] Auto-healing initialization failed: \(error)")
                        if let vfsError = error as? VFSError {
                            throw vfsError
                        }
                        throw VFSError.fileOperationFailed("Auto-healing initialization failed: \(error)")
                    }
                }
            }
        }
        
        // 模式 1: 标准 Cryptomator Format 8 (具有 vault.cryptomator JWT 配置)
        if hasConfig {
            let tempConfigURL = tempDir.appendingPathComponent("config_\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tempConfigURL) }
            
            do {
                try await storageClient.downloadFile(path: configPath, to: tempConfigURL) { _ in }
            } catch {
                logError(.system, "❌ [VFS] Failed to download vault.cryptomator (path: \(configPath)): \(error)")
                throw VFSError.fileOperationFailed("Failed to read vault.cryptomator: \(error)")
            }
            
            guard let configData = try? Data(contentsOf: tempConfigURL),
                  let configStr = String(data: configData, encoding: .utf8) else {
                throw VFSError.fileOperationFailed("Corrupted vault.cryptomator content")
            }
            
            // 解析 Format 8 JWT（严格白名单校验算法、kid 穿越、格式等，必须 fail closed）
            let jwtConfig: CryptomatorVaultConfig
            do {
                jwtConfig = try CryptomatorVaultConfig.decodeUnverified(jwtString: configStr)
            } catch {
                logError(.system, "❌ [VFS] Invalid vault.cryptomator JWT configuration: \(error)")
                throw VFSError.fileOperationFailed("Invalid or tampered vault.cryptomator configuration")
            }
            
            print("📥 [VFS] Detected standard Format 8 vault.cryptomator JWT, kid: \(jwtConfig.header.kid), cipherCombo: \(jwtConfig.payload.cipherCombo)")
            logInfo(.system, "📥 [VFS] Detected standard Format 8 vault.cryptomator JWT, kid: \(jwtConfig.header.kid), cipherCombo: \(jwtConfig.payload.cipherCombo)")
            
            var mkPath = masterkeyPath
            if jwtConfig.header.kid.hasPrefix("masterkeyfile:") {
                let mkFile = String(jwtConfig.header.kid.dropFirst(14))
                mkPath = "\(resolvedVaultPath)/\(mkFile)"
            }
            
            let tempMKURL = tempDir.appendingPathComponent("mk_\(UUID().uuidString)")
            defer { try? FileManager.default.removeItem(at: tempMKURL) }
            let mkData: Data
            do {
                logInfo(.system, "📥 [VFS] Preparing to download masterkey: \(mkPath)")
                try await storageClient.downloadFile(path: mkPath, to: tempMKURL) { _ in }
                mkData = try Data(contentsOf: tempMKURL)
            } catch {
                logError(.system, "❌ [VFS] Failed to download Format 8 masterkey (path: \(mkPath)): \(error)")
                throw VFSError.fileOperationFailed("Failed to download masterkey: \(error)")
            }
            
            let masterkeyFile: MasterkeyFile
            let unlockedKey: Masterkey
            do {
                logInfo(.system, "📥 [VFS] Successfully read masterkey data (\(mkData.count) bytes), unlocking...")
                masterkeyFile = try MasterkeyFile.withContentFromData(data: mkData)
                unlockedKey = try masterkeyFile.unlock(passphrase: password)
            } catch {
                print("❌ [VFS] masterkey unlock failed, password may be incorrect: \(error)")
                logError(.system, "❌ [VFS] Format 8 masterkey decryption failed (password may be incorrect): \(error)")
                throw VFSError.invalidPassword
            }
            
            // 验证 JWT HMAC 签名完整性
            guard jwtConfig.verifySignature(masterKey: unlockedKey) else {
                logError(.system, "❌ [VFS] vault.cryptomator JWT signature verification failed")
                throw VFSError.fileOperationFailed("Vault configuration signature verification failed")
            }
            
            print("✅ [VFS] vault.cryptomator JWT signature verification succeeded!")
            logSuccess(.system, "✅ [VFS] vault.cryptomator JWT signature verification succeeded!")
            
            masterKey = unlockedKey
            detectedScheme = (jwtConfig.payload.cipherCombo == "SIV_CTRMAC") ? .sivCtrMac : .sivGcm
            shorteningThreshold = jwtConfig.payload.shorteningThreshold
            cachedFormat8ConfigStr = configStr
            cachedFormat8MKData = mkData
            print("✅ [VFS] Standard Cryptomator Format 8 unlocked successfully, cipher: \(detectedScheme.rawValue), threshold: \(shorteningThreshold)")
            logSuccess(.system, "✅ [VFS] Standard Cryptomator Format 8 unlocked successfully, cipher: \(detectedScheme.rawValue), threshold: \(shorteningThreshold)")
        }
        
        // 模式 2: 标准 Cryptomator Format 7 (无 vault.cryptomator，仅 masterkey.cryptomator)
        if masterKey == nil && hasMasterkey {
            print("📥 [VFS] Detected standard masterkey.cryptomator (Format 7/8), unlocking...")
            logInfo(.system, "📥 [VFS] Detected standard masterkey.cryptomator (Format 7/8), unlocking...")
            let tempMKURL = tempDir.appendingPathComponent("mk_\(UUID().uuidString)")
            let mkData: Data
            do {
                logInfo(.system, "📥 [VFS] Preparing to download Format 7 masterkey: \(masterkeyPath)")
                try await storageClient.downloadFile(path: masterkeyPath, to: tempMKURL) { _ in }
                mkData = try Data(contentsOf: tempMKURL)
                try? FileManager.default.removeItem(at: tempMKURL)
            } catch {
                try? FileManager.default.removeItem(at: tempMKURL)
                logError(.system, "❌ [VFS] Failed to download Format 7 masterkey (path: \(masterkeyPath)): \(error)")
                throw VFSError.fileOperationFailed("Failed to download Format 7 masterkey: \(error)")
            }
            
            do {
                logInfo(.system, "📥 [VFS] Successfully read masterkey data (\(mkData.count) bytes), unlocking...")
                let masterkeyFile = try MasterkeyFile.withContentFromData(data: mkData)
                masterKey = try masterkeyFile.unlock(passphrase: password)
                if masterkeyFile.version <= 7 {
                    detectedScheme = .sivCtrMac
                } else {
                    detectedScheme = .sivGcm
                }
                print("✅ [VFS] Standard masterkey unlocked successfully (version \(masterkeyFile.version), cipher: \(detectedScheme.rawValue))")
                logSuccess(.system, "✅ [VFS] Standard masterkey unlocked successfully (version \(masterkeyFile.version), cipher: \(detectedScheme.rawValue))")
            } catch {
                print("❌ [VFS] masterkey unlock failed: \(error)")
                logError(.system, "❌ [VFS] Format 7 masterkey decryption failed (password may be incorrect): \(error)")
                throw VFSError.invalidPassword
            }
        }
        
        // 模式 3: 兼容早期自定义版本（salt + 旧版 AES 加密的 vault.cryptomator）
        if masterKey == nil {
            // DEF-067 子缺陷 1：salt 探测 fail-closed——传输错误上抛，不再折叠为 vaultNotFound 误诊
            let hasSalt: Bool
            do {
                hasSalt = try await storageClient.exists(path: saltPath)
            } catch {
                logError(.system, "❌ [VFS] Failed to probe legacy salt (path: \(saltPath)): \(error)")
                throw VFSError.fileOperationFailed("Failed to probe legacy salt existence: \(error)")
            }
            guard hasSalt && hasConfig else {
                throw VFSError.vaultNotFound(resolvedVaultPath.isEmpty ? "/" : resolvedVaultPath)
            }
            
            print("📥 [VFS] Falling back to read salt and custom vault.cryptomator...")
            let tempSaltURL = tempDir.appendingPathComponent("salt_\(UUID().uuidString)")
            try await storageClient.downloadFile(path: saltPath, to: tempSaltURL) { _ in }
            let salt = try Data(contentsOf: tempSaltURL)
            try? FileManager.default.removeItem(at: tempSaltURL)
            
            let tempConfigURL = tempDir.appendingPathComponent("config_\(UUID().uuidString)")
            try await storageClient.downloadFile(path: configPath, to: tempConfigURL) { _ in }
            let encryptedConfig = try Data(contentsOf: tempConfigURL)
            try? FileManager.default.removeItem(at: tempConfigURL)
            
            do {
                let derivedKey = try encryption.recoverMasterKey(rawKey: salt)
                let configData = try await encryption.decrypt(data: encryptedConfig, key: derivedKey)
                _ = try JSONDecoder().decode(VaultConfig.self, from: configData)
                masterKey = derivedKey
                detectedScheme = .sivGcm
                print("✅ [VFS] Legacy custom configuration decrypted and verified successfully")
                
                // 自动平滑升级为官方标准 Format 8 (masterkey.cryptomator + vault.cryptomator JWT)
                // DEF-067 子缺陷 5：两处上传改条件写 .createIfAbsent（冲突=其他客户端已升级，跳过即正确），
                // 失败记 logWarning 不再 try? 静默吞错；legacy salt 删除维持但失败记日志
                Task.detached { [storageClient, masterkeyPath, configPath, saltPath] in
                    if let masterKey = masterKey {
                        if let mkData = try? MasterkeyFile.lock(masterkey: masterKey, vaultVersion: 8, passphrase: password) {
                            let tempMK = tempDir.appendingPathComponent("upgrade_mk_\(UUID().uuidString)")
                            if (try? mkData.write(to: tempMK)) != nil {
                                do {
                                    try await storageClient.uploadFile(localURL: tempMK, to: masterkeyPath, mode: .createIfAbsent) { _ in }
                                } catch {
                                    logWarning(.system, "⚠️ [VFS] Format 8 upgrade: masterkey upload skipped/failed (path: \(masterkeyPath)): \(error)")
                                }
                                try? FileManager.default.removeItem(at: tempMK)
                            }
                        }
                        if let (_, jwtData) = try? CryptomatorVaultConfig.create(masterKey: masterKey, cipherCombo: "SIV_GCM") {
                            let tempJWT = tempDir.appendingPathComponent("upgrade_jwt_\(UUID().uuidString)")
                            if (try? jwtData.write(to: tempJWT)) != nil {
                                do {
                                    try await storageClient.uploadFile(localURL: tempJWT, to: configPath, mode: .createIfAbsent) { _ in }
                                } catch {
                                    logWarning(.system, "⚠️ [VFS] Format 8 upgrade: vault.cryptomator upload skipped/failed (path: \(configPath)): \(error)")
                                }
                                try? FileManager.default.removeItem(at: tempJWT)
                            }
                        }
                        print("🎉 [VFS] Automatically upgraded and saved standard Cryptomator Format 8 configuration")
                        // 清理升级前的遗留明文 salt 文件
                        do {
                            try await storageClient.delete(path: saltPath)
                        } catch {
                            logWarning(.system, "⚠️ [VFS] Format 8 upgrade: legacy salt cleanup failed (path: \(saltPath)): \(error)")
                        }
                    }
                }
            } catch {
                print("❌ [VFS] Configuration decryption failed, password may be incorrect: \(error)")
                throw VFSError.invalidPassword
            }
        }
        
        guard let finalMasterKey = masterKey else {
            throw VFSError.invalidPassword
        }
        
        // 安全防护：确保远端不再残留任何暴露未加密主密钥的兼容 salt 文件
        // DEF-067 子缺陷 5：探测/删除失败记 logWarning 跳过，不再 try? 静默吞错
        Task.detached { [storageClient, saltPath] in
            do {
                if try await storageClient.exists(path: saltPath) {
                    try await storageClient.delete(path: saltPath)
                    logInfo(.system, "🛡️ [VFS] Safely purged unencrypted legacy salt from cloud storage to prevent key leakage")
                }
            } catch {
                logWarning(.system, "⚠️ [VFS] Legacy salt probe/purge skipped (path: \(saltPath)): \(error)")
            }
        }
        
        // 4. 加载或初始化本地数据库（容错设计：作为本地元数据缓存，不可因本地数据库异常阻断核心保险库挂载）
        print("💾 [VFS] Loading local database...")
        self.database = VFSDatabase(vaultId: vaultId)
        do {
            try database.load(vaultId: vaultId, basePath: resolvedVaultPath)
            print("✅ [VFS] Database loaded successfully")
        } catch {
            print("ℹ️ [VFS] Database verification failed, initializing local database...")
            do {
                try database.initialize(vaultId: vaultId, basePath: resolvedVaultPath)
                print("✅ [VFS] Database initialized successfully")
            } catch {
                print("⚠️ [VFS] Local cache database initialization failed, ignoring and continuing in cloud direct read mode: \(error)")
            }
        }

        // 持久化 Format 8 密文配置快照到 vfs.db（供下次重启零网络秒开；失败不阻断解锁）
        if let cachedConfig = cachedFormat8ConfigStr,
           let cachedMKData = cachedFormat8MKData,
           let cachedMKJSON = String(data: cachedMKData, encoding: .utf8) {
            try? database.vaultSettingsRepo.set(key: VaultUnlockCacheKeys.storagePath, value: storagePath)
            try? database.vaultSettingsRepo.set(key: VaultUnlockCacheKeys.resolvedPath, value: resolvedVaultPath)
            try? database.vaultSettingsRepo.set(key: VaultUnlockCacheKeys.configJWT, value: cachedConfig)
            try? database.vaultSettingsRepo.set(key: VaultUnlockCacheKeys.masterkeyJSON, value: cachedMKJSON)
        }
        
        // 5. 配置 CryptomatorFormat，传入匹配的 scheme 和 shorteningThreshold
        // DEF-067 子缺陷 8a：局部 let format 重构，消除两处强解
        let format = CryptomatorFormat(
            masterkey: finalMasterKey,
            storageClient: storageClient,
            basePath: resolvedVaultPath,
            scheme: detectedScheme,
            shorteningThreshold: shorteningThreshold
        )
        cryptomatorFormat = format
        
        // 6. 确保根目录映射存在
        let rootDirData = Data([])
        let rootRemotePath = try format.getDirPath(dirId: rootDirData)
        // DEF-067 子缺陷 1：根目录映射探测 fail-closed；createDirectory 的 try? 保留（并发创建冲突容忍）
        let rootDirExists: Bool
        do {
            rootDirExists = try await storageClient.exists(path: rootRemotePath)
        } catch {
            logError(.system, "❌ [VFS] Failed to probe root directory mapping (path: \(rootRemotePath)): \(error)")
            throw VFSError.fileOperationFailed("Failed to probe root directory mapping: \(error)")
        }
        if !rootDirExists {
            try? await storageClient.createDirectory(path: rootRemotePath)
        }
        // DEF-112: 远端为准自愈——根目录登记失败→下次枚举对账补登，不影响远端语义（§6.2(b) 组5 写入记录）
        try? database.insertDirectory(
            id: rootId,
            name: "Root",
            parentId: nil,
            encryptedId: "",
            remotePath: rootRemotePath
        )
        print("✅ [VFS] Root directory mapping ready: \(rootRemotePath)")
        
        // 7. 保存主密钥到密钥链（内存态死状态已移除，主密钥由 CryptomatorFormat 持有）
        self.currentVaultId = vaultId
        syncManager.vaultEntryPolicy = format
        self.isEncryptedVault = true
        self.isDirectMappingVault = false
        self.activeProvider = EncryptedVFSProvider(
            vaultId: vaultId,
            cryptomatorFormat: format,
            storageClient: storageClient,
            database: database,
                syncManager: syncManager,
                cacheManager: cacheManager
        )
        do {
            try CredentialStore.shared.storeMasterKey(finalMasterKey, forVault: vaultId)
            print("✅ [VFS] Master key saved to keychain")
        } catch {
            print("⚠️ [VFS] Failed to save master key to keychain (saved in memory, vault unlocked successfully): \(error)")
        }
        print("✅ [VFS] Vault unlocked successfully (encrypted mode active, cipher scheme: \(detectedScheme.rawValue))")
    }
}
