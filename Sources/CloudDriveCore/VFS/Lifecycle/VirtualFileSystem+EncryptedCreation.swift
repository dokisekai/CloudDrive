import Foundation
import CryptomatorCryptoLib

extension VirtualFileSystem {
    public func initializeVault(name: String, password: String, storagePath: String, vaultId requestedVaultId: String? = nil) async throws -> String {
        // DEF-060 子项1（方案B）：缺省回退由 name 改为 UUID，根除同名 vault 撞库 / Keychain 键覆盖风险。
        // AppState+CreateVault 已显式传 UUID（安全路径）；VaultLifecycleService 由方案 C 显式传 UUID。
        // 任何未来忘传调用方自动获 UUID，匹配 openExistingEncryptedVault 的 UUID-based 惯例。
        let vaultId = requestedVaultId ?? UUID().uuidString
        logInfo(.system, "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        logInfo(.system, "🔧 [VFS] Initializing vault")
        logInfo(.system, "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        logInfo(.system, "📂 [VFS] Storage path: \(storagePath)")
        logInfo(.system, "🏠 [VFS] Storage client: \(storageClient.map { String(describing: type(of: $0)) } ?? "unconfigured")")
        
        guard let storageClient = storageClient else {
            logError(.system, "❌ [VFS] storageClient not configured")
            throw VFSError.storageNotConfigured
        }
        logInfo(.system, "✅ [VFS] storageClient configured")
        
        // 1. 生成主密钥
        logInfo(.system, "🔑 [VFS] Generating master key...")
        let (masterKey, _) = try encryption.generateMasterKey()
        logInfo(.system, "✅ [VFS] Master key generated successfully")
        
        // 2. 创建加密的保险库结构（vaultPath 由显示名 name 派生，与 vaultId 无关——vaultId 仅作本地命名空间键）
        let cleanStoragePath = storagePath == "/" ? "" : storagePath
        let vaultPath: String
        if cleanStoragePath.hasSuffix("/\(name)") || cleanStoragePath == name || cleanStoragePath == "/\(name)" {
            vaultPath = cleanStoragePath.hasPrefix("/") ? cleanStoragePath : "/\(cleanStoragePath)"
        } else {
            vaultPath = "\(cleanStoragePath)/\(name)"
        }
        logInfo(.system, "📁 [VFS] Vault path: \(vaultPath)")
        
        let configPath = "\(vaultPath)/vault.cryptomator"
        let masterkeyPath = "\(vaultPath)/masterkey.cryptomator"
        let saltPath = "\(vaultPath)/salt"
        let dDirPath = "\(vaultPath)/d"

        // 检查是否已存在保险库，严禁覆盖现有保险库及其主密钥
        let configExists = try await storageClient.exists(path: configPath)
        let masterkeyExists = try await storageClient.exists(path: masterkeyPath)
        let dDirExists = try await storageClient.exists(path: dDirPath)
        let saltExists = try await storageClient.exists(path: saltPath)
        if configExists || masterkeyExists || dDirExists || saltExists {
            logError(.system, "❌ [VFS] Vault already exists at \(vaultPath), aborting initialization to prevent key destruction")
            throw VFSError.vaultAlreadyExists(vaultPath)
        }
        
        // 创建保险库目录结构
        do {
            logInfo(.system, "📁 [VFS] Creating root directory...")
            try await storageClient.createDirectory(path: vaultPath)
            logInfo(.system, "✅ [VFS] Root directory created successfully")
            
            logInfo(.system, "⏳ [VFS] Waiting 1 second for WebDAV server cache delay...")
            try await Task.sleep(nanoseconds: 1_000_000_000)
            
            logInfo(.system, "📁 [VFS] Creating d directory (Cryptomator storage directory)...")
            try await storageClient.createDirectory(path: dDirPath)
            logInfo(.system, "✅ [VFS] d directory created successfully")
            
            // 验证目录是否真的创建成功
            let dExists = try await storageClient.exists(path: dDirPath)
            logInfo(.system, "🔍 [VFS] Directory verification - d: \(dExists ? "✅" : "❌")")
            
            if !dExists {
                throw VFSError.directoryCreationFailed("d directory verification failed after creation")
            }
            
        } catch let vfsError as VFSError {
            throw vfsError
        } catch {
            logError(.system, "❌ [VFS] Failed to create directory: \(error)")
            throw VFSError.directoryCreationFailed(error.localizedDescription)
        }
        
        // 3. 创建保险库配置文件
        logInfo(.system, "📝 [VFS] Creating vault configuration...")
        
        do {
            let tempDir = FileManager.default.temporaryDirectory
            
            // 1. 创建并保存标准 Cryptomator Format 8 vault.cryptomator (JWT 配置文件)
            let (_, jwtData) = try CryptomatorVaultConfig.create(masterKey: masterKey, cipherCombo: "SIV_GCM", shorteningThreshold: 220)
            let tempConfigURL = tempDir.appendingPathComponent("config_\(UUID().uuidString)")
            try jwtData.write(to: tempConfigURL, options: [.atomic])
            logInfo(.system, "💾 [VFS] Writing standard Format 8 vault.cryptomator: \(tempConfigURL.path)")
            defer { try? FileManager.default.removeItem(at: tempConfigURL) }
            try await storageClient.uploadFile(localURL: tempConfigURL, to: configPath, mode: .createIfAbsent) { _ in }
            logInfo(.system, "✅ [VFS] Standard vault.cryptomator (JWT) uploaded successfully")
            
            // 2. 创建并保存标准 Cryptomator masterkey.cryptomator 文件
            let masterkeyData = try MasterkeyFile.lock(masterkey: masterKey, vaultVersion: 8, passphrase: password)
            let tempMasterkeyURL = tempDir.appendingPathComponent("masterkey_\(UUID().uuidString)")
            try masterkeyData.write(to: tempMasterkeyURL, options: [.atomic])
            logInfo(.system, "💾 [VFS] Writing temporary masterkey file: \(tempMasterkeyURL.path)")
            defer { try? FileManager.default.removeItem(at: tempMasterkeyURL) }
            try await storageClient.uploadFile(localURL: tempMasterkeyURL, to: masterkeyPath, mode: .createIfAbsent) { _ in }
            logInfo(.system, "✅ [VFS] Standard masterkey.cryptomator written successfully")
            // Standard Format 8 does not store unencrypted raw masterkey on remote storage.
        } catch let vfsError as VFSError {
            throw vfsError
        } catch StorageError.serverError(let code, _) where code == 412 {
            throw VFSError.vaultAlreadyExists(vaultPath)
        } catch {
            logError(.system, "❌ [VFS] Configuration file creation failed: \(error)")
            throw VFSError.fileOperationFailed("Configuration file creation failed: \(error.localizedDescription)")
        }
        
        // 4. 初始化本地数据库
        logInfo(.system, "💾 [VFS] Initializing local database...")
        self.currentVaultId = vaultId
        self.database = VFSDatabase(vaultId: vaultId)
        do {
            try database.initialize(vaultId: vaultId, basePath: vaultPath)
            logInfo(.system, "✅ [VFS] Database initialized successfully")
        } catch {
            logError(.system, "❌ [VFS] Database initialization failed: \(error)")
            logError(.system, "   Error details: \(error.localizedDescription)")
            if let nsError = error as NSError? {
                logError(.system, "   Domain: \(nsError.domain)")
                logError(.system, "   Code: \(nsError.code)")
                logError(.system, "   UserInfo: \(nsError.userInfo)")
            }
            throw error
        }
        
        if let client = self.storageClient {
            cryptomatorFormat = CryptomatorFormat(masterkey: masterKey, storageClient: client, basePath: vaultPath, scheme: .sivGcm, shorteningThreshold: 220)
            syncManager.vaultEntryPolicy = cryptomatorFormat
        }

        // 5. 创建根目录映射
        // DEF-060 子项3：拆分 do-catch——远端 createDirectory 错误映射 fileOperationFailed（非 databaseError），
        //   db insertDirectory 错误保留 databaseError。原实现统一包 databaseError 致存储错误误标数据库错误。
        // DEF-060 子项4：cryptomatorFormat 强解改为 guard-let（防御性，L128-130 已保证非 nil 但对重构脆弱）。
        logInfo(.system, "📁 [VFS] Creating root directory mapping...")
        let rootDirId = ""
        let rootDirData = Data([]) // ROOT is empty data in CryptomatorFormat
        let rootRemotePath: String
        do {
            guard let cf = cryptomatorFormat else {
                throw VFSError.storageNotConfigured
            }
            rootRemotePath = try cf.getDirPath(dirId: rootDirData)
            logInfo(.system, "🔐 [VFS] Root directory ID encrypted: ROOT, remote path: \(rootRemotePath)")
            
            // 在远程存储上创建加密根目录
            try await storageClient.createDirectory(path: rootRemotePath)
            logInfo(.system, "📁 [VFS] Remote encrypted root directory created")
        } catch let vfsError as VFSError {
            throw vfsError
        } catch {
            // 远端 createDirectory / 加密根路径派生失败 → fileOperationFailed（存储/加密层错误，非数据库错误）
            logError(.system, "❌ [VFS] Failed to create remote encrypted root directory: \(error)")
            throw VFSError.fileOperationFailed("Failed to create remote encrypted root directory: \(error.localizedDescription)")
        }
        do {
            try database.insertDirectory(
                id: rootId,
                name: "Root",
                parentId: nil,
                encryptedId: rootDirId,
                remotePath: rootRemotePath
            )
            logInfo(.system, "✅ [VFS] Root directory mapping created")
        } catch {
            // db insertDirectory 失败 → databaseError（真正的数据库错误）
            logError(.system, "❌ [VFS] Failed to insert root directory mapping into database: \(error)")
            throw VFSError.databaseError("Failed to insert root directory mapping: \(error.localizedDescription)")
        }
        
        // 6. 保存主密钥到密钥链（内存态死状态已移除，主密钥由 CryptomatorFormat 持有）
        self.currentVaultId = vaultId
        self.isEncryptedVault = true
        self.isDirectMappingVault = false
        if let cf = self.cryptomatorFormat, let sc = self.storageClient {
            self.activeProvider = EncryptedVFSProvider(
                vaultId: vaultId,
                cryptomatorFormat: cf,
                storageClient: sc,
                database: database,
                syncManager: syncManager,
                cacheManager: cacheManager
            )
        }
        do {
            try CredentialStore.shared.storeMasterKey(masterKey, forVault: vaultId)
            logInfo(.system, "🔑 [VFS] Master key saved to memory and keychain (encrypted mode active)")
        } catch {
            logError(.system, "⚠️ [VFS] Failed to save master key to keychain (saved in memory, encrypted mode active normally): \(error)")
        }
        
        logInfo(.system, "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        logInfo(.system, "✅ [VFS] Vault initialization completed")
        logInfo(.system, "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        
        return vaultId
    }
}
