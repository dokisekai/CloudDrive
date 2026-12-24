import Foundation
import CryptoKit
import CryptomatorCryptoLib
import CloudDriveCore
import CloudDriveStorage

func runStorageSmoke() async throws {
    let checks = SmokeChecks()
    let assert = checks.check
    // LocalWebDAVServer Test
    do {
        print("\n--- Testing LocalWebDAVServer (Loopback Bridge) ---")
        let server = LocalWebDAVServer.shared
        server.start()

        let tempTestDir = FileManager.default.temporaryDirectory.appendingPathComponent("test_local_webdav_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempTestDir, withIntermediateDirectories: true)

        // Write a test file
        let testFileName = "test_file.txt"
        let testContent = "Hello from LocalWebDAVServer!"
        let testFileURL = tempTestDir.appendingPathComponent(testFileName)
        try testContent.write(to: testFileURL, atomically: true, encoding: .utf8)

        // Register vault
        let testVaultId = "test_vault_\(UUID().uuidString.prefix(6))"
        server.register(vaultId: testVaultId, localURL: tempTestDir)

        let vaultBaseURL = server.baseURL(for: testVaultId)
        assert(vaultBaseURL.absoluteString.contains("127.0.0.1"), "Server baseURL points to 127.0.0.1")

        // Connect WebDAVClient
        let client = WebDAVClient()
        client.configure(baseURL: vaultBaseURL, username: "local", password: "local")

        // Test OPTIONS (testConnection)
        let canConnect = try await client.testConnection()
        assert(canConnect, "WebDAVClient connects to LocalWebDAVServer")

        // Test listDirectory (PROPFIND Depth 1)
        let items = try await client.listDirectory(path: "/")
        assert(items.contains(where: { $0.displayName == testFileName }), "listDirectory finds test_file.txt")

        // Test downloadFile (GET)
        let downloadDest = FileManager.default.temporaryDirectory.appendingPathComponent("downloaded_\(UUID().uuidString).txt")
        try await client.downloadFile(path: "/\(testFileName)", to: downloadDest, progress: { _ in })
        let downloadedStr = try String(contentsOf: downloadDest, encoding: .utf8)
        assert(downloadedStr == testContent, "downloadFile downloaded exact content")

        // Test uploadFile (PUT)
        let uploadSrc = FileManager.default.temporaryDirectory.appendingPathComponent("upload_\(UUID().uuidString).txt")
        let uploadedContent = "Uploaded via LocalWebDAVServer PUT!"
        try uploadedContent.write(to: uploadSrc, atomically: true, encoding: .utf8)
        try await client.uploadFile(localURL: uploadSrc, to: "/new_upload.txt", progress: { _ in })

        let localCreatedFile = tempTestDir.appendingPathComponent("new_upload.txt")
        // DEF-170: 文件未生成竞态根因修复——uploadFile await 返回仅保证 URLSession
        // 收到 HTTP 响应；服务端 NWConnection.send 为异步投递（response data 入队后
        // completion 才回调 connection.cancel），serverQueue 上的 body.write 与测试
        // async 上下文的 fileExists 之间无显式同步屏障。并行测试负载下调度器争用
        // 可使 fileExists 先于目录项刷新可见。轮询等待（最多 2s）消除竞态窗口。
        var _def170FileReady = false
        for _ in 0..<20 {
            if FileManager.default.fileExists(atPath: localCreatedFile.path) {
                _def170FileReady = true
                break
            }
            try await Task.sleep(nanoseconds: 100_000_000) // 100ms
        }
        assert(_def170FileReady, "uploadFile created file on local filesystem")
        let localCreatedContent = try String(contentsOf: localCreatedFile, encoding: .utf8)
        assert(localCreatedContent == uploadedContent, "Uploaded file content matches")

        // Test delete (DELETE)
        try await client.delete(path: "/new_upload.txt")
        assert(!FileManager.default.fileExists(atPath: localCreatedFile.path), "delete removed file on local filesystem")

        // Test move / rename (MOVE)
        try await client.move(from: "/\(testFileName)", to: "/renamed_file.txt")
        let renamedLocalFile = tempTestDir.appendingPathComponent("renamed_file.txt")
        let originalLocalFile = tempTestDir.appendingPathComponent(testFileName)
        assert(FileManager.default.fileExists(atPath: renamedLocalFile.path), "move renamed file on local filesystem")
        assert(!FileManager.default.fileExists(atPath: originalLocalFile.path), "move removed original file on local filesystem")

        // Test VFS direct mapping moveItem
        let vfs = VirtualFileSystem(vaultId: testVaultId)
        vfs.configureWebDAV(baseURL: vaultBaseURL, username: "local", password: "local")
        try await vfs.initializeDirectMappingVault(vaultId: testVaultId, storagePath: "/")

        // Preload directory into VFS database
        _ = try await vfs.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
        let itemBeforeMove = try vfs.getItem(id: "/renamed_file.txt")
        assert(itemBeforeMove != nil, "vfs.getItem finds /renamed_file.txt in database")

        // Perform moveItem via VFS
        let movedVfsItem = try await vfs.moveItem(itemId: "/renamed_file.txt", newParentId: "ROOT", newName: "final_moved.txt")
        assert(movedVfsItem.id == "/final_moved.txt", "vfs.moveItem returns correct new ID")
        assert(movedVfsItem.name == "final_moved.txt", "vfs.moveItem returns correct new name")

        let finalLocalFile = tempTestDir.appendingPathComponent("final_moved.txt")
        assert(FileManager.default.fileExists(atPath: finalLocalFile.path), "vfs.moveItem updated local storage")

        let itemAfterMove = try vfs.getItem(id: "/final_moved.txt")
        assert(itemAfterMove != nil, "vfs.getItem finds moved file in database")
        let oldItemAfterMove = try vfs.getItem(id: "/renamed_file.txt")
        assert(oldItemAfterMove == nil, "old file record deleted from database")

        // Test createDirectory
        let subfolderItem = try await vfs.createDirectory(name: "subfolder", parentId: "ROOT")
        assert(subfolderItem.isDirectory, "vfs.createDirectory creates directory item")
        let subfolderLocal = tempTestDir.appendingPathComponent("subfolder")
        assert(FileManager.default.fileExists(atPath: subfolderLocal.path), "subfolder created on local filesystem")

        // Test moveItem into subdirectory
        let movedIntoSub = try await vfs.moveItem(itemId: "/final_moved.txt", newParentId: "/subfolder", newName: nil)
        assert(movedIntoSub.id == "/subfolder/final_moved.txt", "moved item into subfolder has correct ID")
        assert(movedIntoSub.parentId == "/subfolder", "moved item has correct subfolder parentId")
        let fileInSubLocal = subfolderLocal.appendingPathComponent("final_moved.txt")
        assert(FileManager.default.fileExists(atPath: fileInSubLocal.path), "file exists in subfolder on local filesystem")
        assert(!FileManager.default.fileExists(atPath: finalLocalFile.path), "old root file removed from local filesystem")

        // Test rename directory
        let renamedDir = try await vfs.moveItem(itemId: "/subfolder", newParentId: "ROOT", newName: "renamed_subfolder")
        assert(renamedDir.id == "/renamed_subfolder", "renamed directory has correct new ID")
        assert(renamedDir.name == "renamed_subfolder", "renamed directory has correct new name")
        let renamedDirLocal = tempTestDir.appendingPathComponent("renamed_subfolder")
        assert(FileManager.default.fileExists(atPath: renamedDirLocal.path), "renamed directory exists on filesystem")
        assert(!FileManager.default.fileExists(atPath: subfolderLocal.path), "old directory path removed from filesystem")

        // Test delete directory
        try await vfs.delete(itemId: "/renamed_subfolder")
        assert(!FileManager.default.fileExists(atPath: renamedDirLocal.path), "deleted directory removed from filesystem")
        let deletedDirRecord = try vfs.getItem(id: "/renamed_subfolder")
        assert(deletedDirRecord == nil, "deleted directory record removed from database")

        // Clean up
        server.unregister(vaultId: testVaultId)
        server.stop()
        try? FileManager.default.removeItem(at: tempTestDir)
        try? FileManager.default.removeItem(at: downloadDest)
        try? FileManager.default.removeItem(at: uploadSrc)
    } catch {
        print("❌ Unexpected error in LocalWebDAVServer tests: \(error)")
        checks.failed += 1
    }

    // 8. Multi-Protocol Cloud Storage Tests (S3, SMB, FTP, WebDAV, Local)
    do {
        print("\n--- Testing Multi-Protocol Cloud Storage Suite ---")

        // 8.1 StorageType and Configuration Serialization
        let webdavConfig = WebDAVStorageConfig(baseURL: "https://dav.example.com", username: "user", password: "pwd")
        let s3Config = S3StorageConfig(endpoint: "https://s3.amazonaws.com", region: "us-east-1", bucket: "test-bucket", accessKey: "AKIA123", secretKey: "sec456", usePathStyle: false, rootPrefix: "myvault")
        let smbConfig = SMBStorageConfig(host: "192.0.2.10", share: "Public", path: "/docs", username: "admin", password: "pwd", domain: "WORKGROUP", port: 445)
        let ftpConfig = FTPStorageConfig(host: "ftp.example.com", port: 21, username: "ftpuser", password: "ftppassword", path: "/home", useTLS: true)
        let localConfig = LocalStorageConfig(path: "/tmp/local_test")

        assert(StorageType.webdav.displayName == "WebDAV", "StorageType WebDAV displayName")
        assert(StorageType.s3.displayName.contains("S3"), "StorageType S3 displayName")
        assert(StorageType.smb.displayName.contains("SMB"), "StorageType SMB displayName")
        assert(StorageType.ftp.displayName.contains("FTP"), "StorageType FTP displayName")

        // Test JSON Codable
        let s3EnumConfig = StorageConfiguration.s3(s3Config)
        let encodedS3 = try JSONEncoder().encode(s3EnumConfig)
        let decodedS3 = try JSONDecoder().decode(StorageConfiguration.self, from: encodedS3)
        assert(decodedS3.type == .s3, "StorageConfiguration S3 decodes correctly")

        let smbEnumConfig = StorageConfiguration.smb(smbConfig)
        let encodedSMB = try JSONEncoder().encode(smbEnumConfig)
        let decodedSMB = try JSONDecoder().decode(StorageConfiguration.self, from: encodedSMB)
        assert(decodedSMB.type == .smb, "StorageConfiguration SMB decodes correctly")

        let ftpEnumConfig = StorageConfiguration.ftp(ftpConfig)
        let encodedFTP = try JSONEncoder().encode(ftpEnumConfig)
        let decodedFTP = try JSONDecoder().decode(StorageConfiguration.self, from: encodedFTP)
        assert(decodedFTP.type == .ftp, "StorageConfiguration FTP decodes correctly")

        // 8.2 StorageClientFactory Creation
        let webdavClient = StorageClientFactory.createClient(configuration: .webdav(webdavConfig))
        assert(webdavClient is WebDAVStorageClient, "Factory creates WebDAVStorageClient")

        let s3Client = StorageClientFactory.createClient(configuration: s3EnumConfig)
        assert(!(s3Client is WebDAVStorageClient), "Factory creates disabled non-WebDAV client for S3")

        let smbClient = StorageClientFactory.createClient(configuration: smbEnumConfig)
        assert(!(smbClient is WebDAVStorageClient), "Factory creates disabled non-WebDAV client for SMB")

        let ftpClient = StorageClientFactory.createClient(configuration: ftpEnumConfig)
        assert(!(ftpClient is WebDAVStorageClient), "Factory creates disabled non-WebDAV client for FTP")

        let localClient = StorageClientFactory.createClient(configuration: .local(localConfig))
        assert(!(localClient is WebDAVStorageClient), "Factory creates disabled non-WebDAV client for Local")

        // 8.3 VaultInfo Multi-Protocol & Backward Compatibility
        let s3Vault = VaultInfo(
            id: "s3_vault_001",
            name: "My S3 Vault",
            storagePath: "/",
            createdAt: Date(),
            storageType: .s3,
            storageConfig: s3EnumConfig,
            isMounted: true,
            isEncrypted: true
        )
        let encodedVault = try JSONEncoder().encode(s3Vault)
        let decodedVault = try JSONDecoder().decode(VaultInfo.self, from: encodedVault)
        assert(decodedVault.storageType == .s3, "VaultInfo storageType preserved across serialization")
        assert(!decodedVault.isLocal, "S3 vault is not local")

        // Legacy JSON string without storageType (must fallback to WebDAV)
        let legacyJSON = """
        {
            "id": "legacy_001",
            "name": "Legacy WebDAV",
            "storagePath": "/",
            "createdAt": 1727880000,
            "webdavURL": "https://dav.test.com",
            "webdavUsername": "legacyuser",
            "isEncrypted": false
        }
        """.data(using: .utf8)!
        let legacyVault = try JSONDecoder().decode(VaultInfo.self, from: legacyJSON)
        assert(legacyVault.storageType == .webdav, "Legacy vault without storageType defaults to .webdav")
        assert(!legacyVault.isLocal, "Legacy WebDAV vault correctly recognized as non-local")

        // 8.4 Non-WebDAV Protocol Operation Rejection Checks
        var s3Rejected = false
        do { _ = try await s3Client.exists(path: "/") } catch StorageError.notSupported { s3Rejected = true } catch {}
        assert(s3Rejected, "S3 operations correctly rejected when WebDAV-only enabled")

        var smbRejected = false
        do { _ = try await smbClient.listDirectory(path: "/") } catch StorageError.notSupported { smbRejected = true } catch {}
        assert(smbRejected, "SMB operations correctly rejected when WebDAV-only enabled")

        var ftpRejected = false
        do { _ = try await ftpClient.testConnection() } catch StorageError.notSupported { ftpRejected = true } catch {}
        assert(ftpRejected, "FTP operations correctly rejected when WebDAV-only enabled")

        // 8.5 VFS configured with StorageConfiguration
        let uniqueVaultId = "multi_proto_\(UUID().uuidString.prefix(8))"
        let multiVFS = VirtualFileSystem(vaultId: uniqueVaultId)
        multiVFS.configureStorage(configuration: .webdav(webdavConfig))
        assert(multiVFS.getStorageClient() is WebDAVStorageClient, "VFS configureStorage sets WebDAV storageClient")
    } catch {
        print("❌ Unexpected error in Multi-Protocol tests: \(error)")
        checks.failed += 1
    }

    try checks.finish()
}
