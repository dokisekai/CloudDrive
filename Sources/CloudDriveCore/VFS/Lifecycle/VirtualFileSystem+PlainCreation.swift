import Foundation
import CryptomatorCryptoLib

extension VirtualFileSystem {
    public func initializeVaultWithoutEncryption(name: String, storagePath: String) async throws -> String {
        // DEF-085 F-PC-03：print → Logger.shared（经 CloudDriveSupport 全局 log* helper，与 Unlock.swift 同一通道，无明文机密）
        logInfo(.system, "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        logInfo(.system, "🔧 [VFS] Initializing vault (unencrypted mode)")
        logInfo(.system, "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        logInfo(.system, "📂 [VFS] Storage path: \(storagePath)")
        logInfo(.system, "🏠 [VFS] Storage type: WebDAV")
        
        guard let storageClient = storageClient else {
            logError(.system, "❌ [VFS] storageClient not configured")
            throw VFSError.storageNotConfigured
        }
        logInfo(.system, "✅ [VFS] storageClient configured")
        
        // 1. 生成保险库 ID
        // DEF-085 F-PC-02：vaultId 直接取自用户输入 name，必须净化——
        // 拒绝空名、含路径分隔符 "/" 或目录穿越 ".."，否则会拼出意外远端 vaultPath（如 name="a/b" 越界子目录、".." 穿越父级）
        let vaultId = name
        guard !vaultId.isEmpty,
              !vaultId.contains("/"),
              !vaultId.contains("..") else {
            logError(.system, "❌ [VFS] Invalid vault name '\(vaultId)' (must be non-empty, must not contain '/' or '..')")
            throw VFSError.invalidPath
        }
        let cleanStoragePath = storagePath == "/" ? "" : storagePath
        let vaultPath = "\(cleanStoragePath)/\(vaultId)"
        logInfo(.system, "📁 [VFS] Vault path: \(vaultPath)")

        let configPath = "\(vaultPath)/vault.config"
        let filesDirPath = "\(vaultPath)/files"
        // DEF-085 F-PC-01：exists 探测严格传播错误（fail-closed）——
        // 不再用 (try? await exists) ?? false 把传输/存储错误折叠为「不存在」，那会跳过 vaultAlreadyExists
        // 检查误入创建路径（config 上传的 .createIfAbsent 412 兜底已在下方 catch 捕获真实并发冲突，此处不重复设特判）
        let configExists: Bool
        let filesExists: Bool
        do {
            configExists = try await storageClient.exists(path: configPath)
            filesExists = try await storageClient.exists(path: filesDirPath)
        } catch {
            logError(.system, "❌ [VFS] Failed to probe existing vault files (configPath: \(configPath), filesDirPath: \(filesDirPath)): \(error)")
            throw VFSError.fileOperationFailed("Failed to probe existing vault files existence: \(error)")
        }
        if configExists || filesExists {
            logError(.system, "❌ [VFS] Vault already exists at \(vaultPath), aborting initialization")
            throw VFSError.vaultAlreadyExists(vaultPath)
        }
        
        // 2. 创建保险库目录结构
        do {
            logInfo(.system, "📁 [VFS] Creating root directory...")
            try await storageClient.createDirectory(path: vaultPath)
            logSuccess(.system, "✅ [VFS] Root directory created successfully")
            
            logInfo(.system, "📁 [VFS] Creating files directory (storing files)...")
            try await storageClient.createDirectory(path: filesDirPath)
            logSuccess(.system, "✅ [VFS] files directory created successfully")
            
            // 验证目录是否真的创建成功
            let filesExists = try await storageClient.exists(path: filesDirPath)
            logInfo(.system, "🔍 [VFS] Directory verification - files: \(filesExists ? "✅" : "❌")")
            
            if !filesExists {
                throw VFSError.directoryCreationFailed("Directory verification failed after creation")
            }
            
        } catch let vfsError as VFSError {
            throw vfsError
        } catch {
            logError(.system, "❌ [VFS] Failed to create directory: \(error)")
            throw VFSError.directoryCreationFailed(error.localizedDescription)
        }
        
        // 3. 创建保险库配置文件（无加密）
        logInfo(.system, "📝 [VFS] Creating vault configuration...")
        
        do {
            let vaultConfig = VaultConfigNoEncryption(
                vaultId: vaultId,
                version: 1,
                encrypted: false,
                createdAt: Date()
            )
            
            let configData = try JSONEncoder().encode(vaultConfig)
            logInfo(.system, "📊 [VFS] Configuration data size: \(configData.count) bytes")
            
            // 使用临时文件上传
            let tempDir = FileManager.default.temporaryDirectory
            let tempConfigURL = tempDir.appendingPathComponent("config_\(UUID().uuidString)")
            
            try configData.write(to: tempConfigURL, options: [.atomic])
            logInfo(.system, "💾 [VFS] Writing temporary configuration file: \(tempConfigURL.path)")
            defer { try? FileManager.default.removeItem(at: tempConfigURL) }
            
            // 通过 storageClient 上传配置文件 (createIfAbsent)
            // DEF-085 F-PC-01：412 兜底已在此 catch（真实并发冲突→vaultAlreadyExists），上方 exists 探测严格传播不重复设特判
            try await storageClient.uploadFile(localURL: tempConfigURL, to: configPath, mode: .createIfAbsent) { _ in }
            logSuccess(.system, "✅ [VFS] Configuration file written successfully")
            
        } catch let vfsError as VFSError {
            throw vfsError
        } catch StorageError.serverError(let code, _) where code == 412 {
            throw VFSError.vaultAlreadyExists(vaultPath)
        } catch {
            logError(.system, "❌ [VFS] Configuration file creation failed: \(error)")
            throw VFSError.fileOperationFailed("Configuration file creation failed: \(error.localizedDescription)")
        }
        
        // 4. 初始化本地数据库
        // DEF-085 F-PC-04：currentVaultId/database 赋值移到 initialize 成功之后——
        // 先用局部 db 完成 initialize，成功才提交到实例状态；失败抛出则实例状态零半初始化残留
        // （currentVaultId 的 didSet 会清 activeProvider/isEncryptedVault/isDirectMappingVault，提前写会污染上一个健康 vault 会话）
        logInfo(.system, "💾 [VFS] Initializing local database...")
        let db = VFSDatabase(vaultId: vaultId)
        do {
            try db.initialize(vaultId: vaultId, basePath: vaultPath)
            // 成功后才提交实例状态（防半初始化残留）
            self.database = db
            self.currentVaultId = vaultId
            logSuccess(.system, "✅ [VFS] Database initialized successfully")
        } catch {
            logError(.system, "❌ [VFS] Database initialization failed: \(error)")
            throw error
        }
        
        // 5. 创建根目录映射（无加密）
        logInfo(.system, "📁 [VFS] Creating root directory mapping...")
        do {
            try database.insertDirectory(
                id: rootId,
                name: "Root",
                parentId: nil,
                encryptedId: rootId,
                remotePath: "\(vaultPath)/files"
            )
            logSuccess(.system, "✅ [VFS] Root directory mapping created")
        } catch {
            logError(.system, "❌ [VFS] Failed to create root directory mapping: \(error)")
            throw VFSError.databaseError("Failed to create root directory mapping: \(error.localizedDescription)")
        }
        
        // 6. 保存保险库 ID 并激活驱动
        self.currentVaultId = vaultId
        self.isEncryptedVault = false
        self.isDirectMappingVault = true
        self.activeProvider = DirectMappingVFSProvider(
            vaultId: vaultId,
            storagePath: "\(cleanStoragePath)/\(vaultId)",
            storageClient: storageClient,
            database: database,
                syncManager: syncManager,
                cacheManager: cacheManager
        )
        logSuccess(.system, "🔑 [VFS] Vault ID saved & DirectMapping provider activated")
        
        logInfo(.system, "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        logSuccess(.system, "✅ [VFS] Vault initialization completed (unencrypted mode)")
        logInfo(.system, "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        
        return vaultId
    }
}
