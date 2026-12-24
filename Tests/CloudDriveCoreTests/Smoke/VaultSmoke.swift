import Foundation
import CryptoKit
import CryptomatorCryptoLib
import CloudDriveCore
import CloudDriveStorage

func runVaultSmoke() async throws {
    let checks = SmokeChecks()
    let assert = checks.check
    // 1. VFSEncryption Test
    do {
        print("\n--- Testing VFSEncryption (AES-256-GCM) ---")
        let encryption = VFSEncryption()
        let password = "SuperSecretPassword123!@#"
        let (masterKey, salt) = try encryption.generateMasterKey()

        let originalText = "Hello, on-demand encrypted cloud storage with Cryptomator style!"
        let originalData = Data(originalText.utf8)

        // Encrypt data
        let encryptedData = try await encryption.encrypt(data: originalData, key: masterKey)
        assert(encryptedData != originalData, "Encrypted data differs from original")

        // Derive key again
        let derivedKey = try encryption.recoverMasterKey(rawKey: salt)
        let decryptedData = try await encryption.decrypt(data: encryptedData, key: derivedKey)
        let decryptedText = String(data: decryptedData, encoding: .utf8)
        assert(decryptedText == originalText, "Decrypted data matches original text")

        // Test MasterkeyFile with password verification
        let mkData = try MasterkeyFile.lock(masterkey: masterKey, vaultVersion: 8, passphrase: password)
        let unlockedMk = try MasterkeyFile.withContentFromData(data: mkData).unlock(passphrase: password)
        assert(unlockedMk.rawKey == masterKey.rawKey, "Masterkey unlocked matches original")

        var wrongPasswordFailed = false
        do {
            _ = try MasterkeyFile.withContentFromData(data: mkData).unlock(passphrase: "WrongPassword456")
        } catch {
            wrongPasswordFailed = true
        }
        assert(wrongPasswordFailed, "Masterkey with wrong password throws error")

        // Directory ID encryption (deterministic)
        let dirId = "ROOT_DOCUMENTS_2026"
        let encDirId1 = try encryption.encryptDirectoryId(dirId, key: masterKey)
        let encDirId2 = try encryption.encryptDirectoryId(dirId, key: masterKey)
        assert(!encDirId1.isEmpty, "Directory ID encrypted is non-empty")
        assert(encDirId1 == encDirId2, "Directory ID encryption is deterministic")
    } catch {
        print("❌ Unexpected error in encryption tests: \(error)")
        checks.failed += 1
    }

    // 2. VaultInfo Serialization Test
    do {
        print("\n--- Testing VaultInfo Dual-Mode Serialization ---")
        let directVault = VaultInfo(
            id: "vault-direct-001",
            name: "Direct WebDAV",
            storagePath: "/",
            createdAt: Date(),
            webdavURL: "https://dav.example.com",
            webdavUsername: "admin",
            isMounted: true,
            isEncrypted: false
        )

        let directEncoded = try JSONEncoder().encode(directVault)
        let directDecoded = try JSONDecoder().decode(VaultInfo.self, from: directEncoded)
        assert(directDecoded.id == directVault.id, "Direct vault ID preserved")
        assert(directDecoded.isEncrypted == false, "Direct vault isEncrypted is false")

        let encVault = VaultInfo(
            id: "vault-enc-001",
            name: "AES Encrypted Vault",
            storagePath: "/",
            createdAt: Date(),
            webdavURL: "https://dav.example.com",
            webdavUsername: "admin",
            isMounted: true,
            isEncrypted: true
        )

        let encEncoded = try JSONEncoder().encode(encVault)
        let encDecoded = try JSONDecoder().decode(VaultInfo.self, from: encEncoded)
        assert(encDecoded.id == encVault.id, "Encrypted vault ID preserved")
        assert(encDecoded.isEncrypted == true, "Encrypted vault isEncrypted is true")
    } catch {
        print("❌ Unexpected error in VaultInfo tests: \(error)")
        checks.failed += 1
    }

    // 3. VirtualFileSystem On-Demand Engine Test
    do {
        print("\n--- Testing VirtualFileSystem Mode Switching ---")
        let vfs = VirtualFileSystem.shared
        vfs.configureWebDAV(baseURL: URL(string: "https://dav.example.com")!, username: "testuser", password: "testpassword")

        // Test direct mapping initialization
        try await vfs.initializeDirectMappingVault(vaultId: "direct-vault-test", storagePath: "/")
        assert(!vfs.isEncrypted, "Direct mapping vault is not marked encrypted")
        assert(vfs.isVaultMounted(vaultId: "direct-vault-test"), "Direct mapping vault reports mounted")

        vfs.lock()
        assert(!vfs.isVaultMounted(vaultId: "direct-vault-test"), "VFS lock resets mounted vault ID")
    } catch {
        print("❌ Unexpected error in VirtualFileSystem tests: \(error)")
        checks.failed += 1
    }

    // 4. VirtualFileSystem Encrypted Vault Lifecycle Test
    do {
        print("\n--- Testing VirtualFileSystem Encrypted Vault Lifecycle ---")
        let vfs = VirtualFileSystem.shared
        let localClient = LocalStorageClient()
        let tempStorageDir = FileManager.default.temporaryDirectory.appendingPathComponent("vault_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempStorageDir, withIntermediateDirectories: true)

        vfs.configureStorage(client: localClient)

        let vaultPassword = "MySecretVaultPassword123"
        let vaultId = try await vfs.initializeVault(name: "TestVault", password: vaultPassword, storagePath: tempStorageDir.path)
        assert(!vaultId.isEmpty, "Encrypted vault initialized with valid ID")
        assert(vfs.isEncrypted, "VFS is in encrypted mode")
        assert(vfs.isVaultMounted(vaultId: vaultId), "Encrypted vault is mounted")

        // Lock vault
        vfs.lock()
        assert(!vfs.isEncrypted, "VFS is no longer in encrypted mode after lock")
        assert(!vfs.isVaultMounted(vaultId: vaultId), "Vault is no longer mounted after lock")

        // Unlock vault（AD-300 同型修正：vaultId=UUID≠name，解析走名字面量派生路径）
        try await vfs.unlockVault(password: vaultPassword, storagePath: "\(tempStorageDir.path)/TestVault", vaultId: vaultId)
        assert(vfs.isEncrypted, "VFS is in encrypted mode after unlock")
        assert(vfs.isVaultMounted(vaultId: vaultId), "Vault is mounted after unlock")

        // Test unlocking with wrong password fails
        vfs.lock()
        var wrongPassFailed = false
        do {
            try await vfs.unlockVault(password: "IncorrectPassword456", storagePath: "\(tempStorageDir.path)/TestVault", vaultId: vaultId)
        } catch {
            wrongPassFailed = true
        }
        assert(wrongPassFailed, "Unlocking vault with wrong password throws error")

        // Clean up
        vfs.lock()
        try? FileManager.default.removeItem(at: tempStorageDir)
    } catch {
        print("❌ Unexpected error in encrypted vault lifecycle tests: \(error)")
        checks.failed += 1
    }

    // 5. Encrypted File Upload / Download / Directory Test
    do {
        print("\n--- Testing Encrypted File Upload & Directory Operations ---")
        let vfs = VirtualFileSystem.shared
        let localClient = LocalStorageClient()
        let tempStorageDir = FileManager.default.temporaryDirectory.appendingPathComponent("vault_ops_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempStorageDir, withIntermediateDirectories: true)

        vfs.configureStorage(client: localClient)
        let vaultPassword = "OpsSecretPassword123!"
        let vaultId = try await vfs.initializeVault(name: "OpsVault", password: vaultPassword, storagePath: tempStorageDir.path)

        // Create encrypted directory
        let dirItem = try await vfs.createDirectory(name: "TestFolder", parentId: "ROOT")
        assert(dirItem.name == "TestFolder", "Encrypted directory created with correct name")
        assert(dirItem.isDirectory == true, "Created directory is marked as directory")

        // Upload file to ROOT
        let localSrcFile = FileManager.default.temporaryDirectory.appendingPathComponent("upload_test_\(UUID().uuidString).txt")
        let testContent = "Confidential payload encrypted with Cryptomator Format 8!"
        try testContent.write(to: localSrcFile, atomically: true, encoding: .utf8)

        let fileItem = try await vfs.uploadFile(localURL: localSrcFile, name: "SecretDoc.txt", parentId: "ROOT")
        assert(fileItem.name == "SecretDoc.txt", "Encrypted file uploaded with cleartext name")
        assert(fileItem.size == Int64(testContent.utf8.count), "Encrypted file item size matches cleartext size")

        // Upload file into subdirectory
        let subFileItem = try await vfs.uploadFile(localURL: localSrcFile, name: "SubDoc.txt", parentId: dirItem.id)
        assert(subFileItem.name == "SubDoc.txt", "Encrypted file in subdirectory uploaded")

        // List root directory
        let rootItems = try await vfs.listDirectoryFromWebDAVAsync(directoryId: "ROOT")
        assert(rootItems.contains(where: { $0.name == "TestFolder" }), "Root contains TestFolder")
        assert(rootItems.contains(where: { $0.name == "SecretDoc.txt" }), "Root contains SecretDoc.txt")

        // Download and verify content
        let downloadedURL = FileManager.default.temporaryDirectory.appendingPathComponent("downloaded_\(UUID().uuidString).txt")
        try await vfs.downloadFile(fileId: fileItem.id, to: downloadedURL)
        let downloadedContent = try String(contentsOf: downloadedURL, encoding: .utf8)
        assert(downloadedContent == testContent, "Decrypted downloaded file content matches original")

        // Clean up
        try? FileManager.default.removeItem(at: localSrcFile)
        try? FileManager.default.removeItem(at: downloadedURL)
        vfs.lock()
        try? FileManager.default.removeItem(at: tempStorageDir)
    } catch {
        print("❌ Unexpected error in encrypted upload/download tests: \(error)")
        checks.failed += 1
    }

    // 5. Cryptomator Format 8 JWT and Cryptomator Interoperability Tests
    do {
        print("\n--- Testing Cryptomator Format 8 JWT Specification ---")
        let masterKey = try Masterkey.createNew()
        let (config, jwtData) = try CryptomatorVaultConfig.create(masterKey: masterKey, cipherCombo: "SIV_GCM", shorteningThreshold: 220)
        let jwtString = String(data: jwtData, encoding: .utf8)!

        assert(jwtString.components(separatedBy: ".").count == 3, "JWT has 3 dot-separated parts")
        assert(config.header.kid == "masterkeyfile:masterkey.cryptomator", "JWT header kid points to masterkeyfile")
        assert(config.header.typ == "JWT", "JWT header typ is JWT")
        assert(config.header.alg == "HS256", "JWT header alg is HS256")
        assert(config.payload.format == 8, "JWT payload format is 8")
        assert(config.payload.cipherCombo == "SIV_GCM", "JWT payload cipherCombo is SIV_GCM")
        assert(config.payload.shorteningThreshold == 220, "JWT payload shorteningThreshold is 220")

        // Verify signature with correct key
        assert(config.verifySignature(masterKey: masterKey), "JWT signature verified with masterKey rawKey")

        // Tamper test: other key must fail
        let wrongKey = try Masterkey.createNew()
        assert(!config.verifySignature(masterKey: wrongKey), "JWT signature fails with wrong key")

        // Decode unverified
        let parsed = try CryptomatorVaultConfig.decodeUnverified(jwtString: jwtString)
        assert(parsed.payload.format == 8, "Parsed unverified payload format matches")
        assert(parsed.verifySignature(masterKey: masterKey), "Parsed config signature verifies successfully")
    } catch {
        print("❌ Unexpected error in Cryptomator Format 8 JWT tests: \(error)")
        checks.failed += 1
    }

    // 6. Cryptomator Format 8 Vault Lifecycle & Unlock Test
    do {
        print("\n--- Testing Cryptomator Format 8 Vault Initialization & Unlock ---")
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cm_format8_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let localClient = LocalStorageClient()
        localClient.configureSecurityScope(url: tempDir)
        let vfs = VirtualFileSystem.shared
        vfs.configureStorage(client: localClient)

        let password = "CryptomatorCompatible2026!"
        let vaultId = try await vfs.initializeVault(name: "MyFormat8Vault", password: password, storagePath: tempDir.path)

        // Verify files on storage
        // AD-300：远端 vault 目录名由显示名 name 派生（EncryptedCreation L27-31），与 vaultId 无关。
        // 方案 B 下 vaultId=UUID≠name，路径派生须用名字面量 "MyFormat8Vault"（vaultId 变量保留作 unlockVault 的 vaultId: 参数）。
        let vaultPath = "\(tempDir.path)/MyFormat8Vault"
        let hasConfig = try await localClient.exists(path: "\(vaultPath)/vault.cryptomator")
        let hasMK = try await localClient.exists(path: "\(vaultPath)/masterkey.cryptomator")
        let hasD = try await localClient.exists(path: "\(vaultPath)/d")

        assert(hasConfig, "vault.cryptomator exists on storage")
        assert(hasMK, "masterkey.cryptomator exists on storage")
        assert(hasD, "d directory exists on storage")

        // Verify vault.cryptomator is standard JWT
        let configURL = URL(fileURLWithPath: "\(vaultPath)/vault.cryptomator")
        let configContent = try String(contentsOf: configURL, encoding: .utf8)
        let decodedConfig = try CryptomatorVaultConfig.decodeUnverified(jwtString: configContent)
        assert(decodedConfig.payload.format == 8, "Created vault is Cryptomator Format 8")

        // Lock and unlock vault
        vfs.lock()
        assert(vfs.isEncrypted == false, "VFS is locked")

        try await vfs.unlockVault(password: password, storagePath: "\(tempDir.path)/MyFormat8Vault", vaultId: vaultId)
        assert(vfs.isEncrypted == true, "VFS successfully unlocked Format 8 vault")

        vfs.lock()
        try? FileManager.default.removeItem(at: tempDir)
    } catch {
        print("❌ Unexpected error in Cryptomator Format 8 lifecycle tests: \(error)")
        checks.failed += 1
    }

    // 7. Cryptomator Format 7 Interoperability Test
    do {
        print("\n--- Testing Cryptomator Format 7 Interoperability (SIV_CTRMAC fallback) ---")
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cm_format7_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let localClient = LocalStorageClient()
        localClient.configureSecurityScope(url: tempDir)
        let vfs = VirtualFileSystem.shared
        vfs.configureStorage(client: localClient)

        let password = "OldFormat7Password!"
        let masterKey = try Masterkey.createNew()

        // Create Format 7 masterkey (version 7, no vault.cryptomator JWT)
        let mkData = try MasterkeyFile.lock(masterkey: masterKey, vaultVersion: 7, passphrase: password)
        let mkURL = tempDir.appendingPathComponent("masterkey.cryptomator")
        try mkData.write(to: mkURL)

        // Create d directory
        let dURL = tempDir.appendingPathComponent("d")
        try FileManager.default.createDirectory(at: dURL, withIntermediateDirectories: true)

        // Unlock Format 7 vault
        let vaultId = "format7_test"
        try await vfs.unlockVault(password: password, storagePath: tempDir.path, vaultId: vaultId)
        assert(vfs.isEncrypted == true, "Format 7 vault successfully unlocked")

        vfs.lock()
        try? FileManager.default.removeItem(at: tempDir)
    } catch {
        print("❌ Unexpected error in Cryptomator Format 7 interoperability test: \(error)")
        checks.failed += 1
    }

    // 8. Cryptomator Name Shortening (.c9s) Test
    do {
        print("\n--- Testing Cryptomator Name Shortening (.c9s) ---")
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("cm_c9s_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)

        let localClient = LocalStorageClient()
        localClient.configureSecurityScope(url: tempDir)
        let masterKey = try Masterkey.createNew()

        // Set shorteningThreshold to 40 so test filenames trigger .c9s
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: localClient, basePath: tempDir.path, scheme: .sivGcm, shorteningThreshold: 40)

        // Root directory
        let rootDir = try format.getDirPath(dirId: Data([]))
        try await localClient.createDirectory(path: rootDir)

        // Create a file with a name long enough to exceed threshold 40
        let longFileName = "VeryLongDocumentNameThatDefinitelyExceedsFortyCharactersWhenEncrypted.pdf"
        let sampleContent = "Content inside long filename document."
        let tempSampleURL = FileManager.default.temporaryDirectory.appendingPathComponent("long_\(UUID().uuidString).pdf")
        try sampleContent.write(to: tempSampleURL, atomically: true, encoding: .utf8)

        let uploadedItem = try await format.uploadFile(localURL: tempSampleURL, name: longFileName, parentDirId: Data([]))
        assert(uploadedItem.name == longFileName, "Uploaded item cleartext name matches")

        guard let remotePath = uploadedItem.remotePath else {
            fatalError("uploadedItem remotePath is nil")
        }
        assert(remotePath.contains(".c9s/contents.c9r"), "Shortened file remote path contains .c9s/contents.c9r")

        // Verify .c9s directory contains name.c9s
        let shortenedDir = (remotePath as NSString).deletingLastPathComponent
        let hasNameC9s = try await localClient.exists(path: "\(shortenedDir)/name.c9s")
        assert(hasNameC9s, "Shortened directory contains name.c9s mapping file")

        // Verify listDirectory inflates .c9s back to cleartext name
        let listedItems = try await format.listDirectory(dirId: Data([]))
        let found = listedItems.first(where: { $0.name == longFileName })
        assert(found != nil, "listDirectory successfully inflates .c9s item")
        assert(found?.size == Int64(sampleContent.utf8.count), "listDirectory correctly calculates cleartext size for .c9s item")

        // Download and verify content
        let downloadedURL = FileManager.default.temporaryDirectory.appendingPathComponent("down_c9s_\(UUID().uuidString).pdf")
        try await format.downloadFile(remotePath: remotePath, to: downloadedURL)
        let downloadedStr = try String(contentsOf: downloadedURL, encoding: .utf8)
        assert(downloadedStr == sampleContent, "Downloaded content of .c9s file matches original")

        // Test delete shortened item
        try await format.deleteItem(remotePath: remotePath, dirIdData: nil)
        let existsAfterDelete = try await localClient.exists(path: shortenedDir)
        assert(!existsAfterDelete, "Deleting .c9s item completely deletes the shortened directory")

        try? FileManager.default.removeItem(at: tempSampleURL)
        try? FileManager.default.removeItem(at: downloadedURL)
        try? FileManager.default.removeItem(at: tempDir)
    } catch {
        print("❌ Unexpected error in name shortening tests: \(error)")
        checks.failed += 1
    }

    try checks.finish()
}
