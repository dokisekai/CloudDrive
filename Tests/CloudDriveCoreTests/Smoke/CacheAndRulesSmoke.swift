import Foundation
import CryptoKit
import CryptomatorCryptoLib
import CloudDriveCore
import CloudDriveStorage

func runCacheAndRulesSmoke() async throws {
    let checks = SmokeChecks()
    let assert = checks.check
    // 13. IgnoreRuleEngine & ThumbnailManager Test Suite
    do {
        print("\n--- Testing IgnoreRuleEngine & Multi-Media Thumbnail Support ---")
        let engine = IgnoreRuleEngine.shared

        // 13.1 Builtin rules
        assert(engine.shouldIgnore(path: ".DS_Store", name: ".DS_Store", isDirectory: false, vaultId: "v1"), "Builtin .DS_Store ignored")
        assert(engine.shouldIgnore(path: "some/sub/folder/.DS_Store", name: ".DS_Store", isDirectory: false, vaultId: "v1"), "Subdirectory .DS_Store ignored")
        assert(engine.shouldIgnore(path: "Thumbs.db", name: "Thumbs.db", isDirectory: false, vaultId: "v1"), "Builtin Windows Thumbs.db ignored")

        // 13.2 Global patterns
        engine.setGlobalPatterns(["target/", "node_modules/", "*.pyc", "!important.pyc"])
        assert(engine.shouldIgnore(path: "target", name: "target", isDirectory: true, vaultId: "v1"), "Global rule target/ matches directory")
        assert(engine.shouldIgnore(path: "my-app/target/debug/build.o", name: "build.o", isDirectory: false, vaultId: "v1"), "Global rule target/ matches nested build artifacts")
        assert(engine.shouldIgnore(path: "frontend/node_modules/lodash/index.js", name: "index.js", isDirectory: false, vaultId: "v1"), "Global rule node_modules/ matches dependencies")
        assert(engine.shouldIgnore(path: "test.pyc", name: "test.pyc", isDirectory: false, vaultId: "v1"), "Global rule *.pyc matches python bytecode")
        assert(!engine.shouldIgnore(path: "important.pyc", name: "important.pyc", isDirectory: false, vaultId: "v1"), "Global negation rule !important.pyc restores item")

        // 13.3 Vault-level rules (from .clouddriveignore)
        engine.setVaultRules(vaultId: "vault_alpha", content: """
        # custom vault ignore
        my_secret_folder/
        *.vaultonly
        """)
        assert(engine.shouldIgnore(path: "my_secret_folder", name: "my_secret_folder", isDirectory: true, vaultId: "vault_alpha"), "Vault-level rule matches for vault_alpha")
        assert(!engine.shouldIgnore(path: "my_secret_folder", name: "my_secret_folder", isDirectory: true, vaultId: "vault_beta"), "Vault-level rule does NOT leak to vault_beta")
        assert(!engine.shouldIgnore(path: ".clouddriveignore", name: ".clouddriveignore", isDirectory: false, vaultId: "vault_alpha"), ".clouddriveignore file itself is NEVER ignored")

        // 13.4 User Finder Manual Exclusion
        engine.setUserExcluded(vaultId: "vault_alpha", path: "docs/manual_excluded_dir", isExcluded: true)
        assert(engine.shouldIgnore(path: "docs/manual_excluded_dir", name: "manual_excluded_dir", isDirectory: true, vaultId: "vault_alpha"), "User manually excluded directory ignored")
        assert(engine.shouldIgnore(path: "docs/manual_excluded_dir/child.txt", name: "child.txt", isDirectory: false, vaultId: "vault_alpha"), "Sub-items under user manually excluded directory ignored")

        // 13.5 ThumbnailManager multimedia format support
        let isVid = ThumbnailManager.isVideo(extension: "mp4") && ThumbnailManager.isVideo(extension: "mov") && ThumbnailManager.isVideo(extension: "mkv")
        let isDoc = ThumbnailManager.isDocument(extension: "pdf")
        let isImg = ThumbnailManager.isImage(extension: "png") && ThumbnailManager.isImage(extension: "jpg") && ThumbnailManager.isImage(extension: "heic")
        let isTxtNotVid = !ThumbnailManager.isVideo(extension: "txt")
        assert(isVid && isDoc && isImg && isTxtNotVid, "ThumbnailManager multimedia formats recognized correctly")

        // 13.6 ThumbnailCatalog Binary Serialization & Deserialization
        let catalog = ThumbnailCatalog()
        let fakeThumb1 = "PNG_SAMPLE_DATA_1".data(using: .utf8)!
        let fakeThumb2 = "JPG_SAMPLE_DATA_2".data(using: .utf8)!
        catalog.addOrUpdate(filename: "photo1.png", fileId: "id_photo_1", imageData: fakeThumb1, timestamp: 1700000000, width: 256, height: 256)
        catalog.addOrUpdate(filename: "video1.mp4", fileId: "id_video_1", imageData: fakeThumb2, timestamp: 1700000001, width: 512, height: 288)

        let catalogData = catalog.serialize()
        assert(catalogData.count > 0, "ThumbnailCatalog serialized into non-empty binary data")

        let restoredCatalog = ThumbnailCatalog.deserialize(from: catalogData)
        assert(restoredCatalog != nil, "ThumbnailCatalog successfully deserialized from binary data")
        assert(restoredCatalog?.count == 2, "Restored catalog contains exactly 2 entries")
        assert(restoredCatalog?.getImageData(forFileId: "id_photo_1") == fakeThumb1, "Restored entry 1 data matches byte-for-byte")
        assert(restoredCatalog?.getImageData(forFilename: "video1.mp4") == fakeThumb2, "Restored entry 2 data matches byte-for-byte")
        assert(engine.shouldIgnore(path: ".thumbnails.catalog", name: ".thumbnails.catalog", isDirectory: false, vaultId: "v1"), ".thumbnails.catalog is hidden by default ignore rules")

        // 13.7 DirectoryThumbnailCatalogManager Local Recording & Lookup
        let catalogVFS = VirtualFileSystem(vaultId: "catalog_test_vault")
        let catalogManager = DirectoryThumbnailCatalogManager.shared
        catalogManager.recordThumbnail(
            directoryId: "dir_test_123",
            filename: "doc.pdf",
            fileId: "file_pdf_999",
            imageData: "PDF_PREVIEW_DATA".data(using: .utf8)!,
            timestamp: 1700000002,
            width: 300,
            height: 400,
            vfs: catalogVFS
        )
        let retrievedData = catalogManager.getThumbnailData(directoryId: "dir_test_123", fileId: "file_pdf_999")
        assert(retrievedData == nil, "Native preview mode must not create a thumbnail catalog")
    }

    // 14. Cache Architecture & Eviction Improvements Test Suite
    do {
        print("\n--- Testing Cache Architecture Improvements (Eviction, Quota, Streaming & Stale Checks) ---")

        // 14.1 Configurable maxCacheSize
        let cacheMgr = CacheManager.shared
        let originalQuota = cacheMgr.maxCacheSize
        cacheMgr.maxCacheSize = 25 * 1024 * 1024 * 1024
        assert(cacheMgr.maxCacheSize == 25 * 1024 * 1024 * 1024, "CacheManager maxCacheSize successfully updated to 25GB")
        cacheMgr.maxCacheSize = originalQuota

        // 14.2 Evict file sets syncStatus to .cloudOnly
        let testEvictId = "test_evict_\(UUID().uuidString).txt"
        let testTempURL = FileManager.default.temporaryDirectory.appendingPathComponent(testEvictId)
        try "CACHE_SAMPLE_CONTENT".data(using: .utf8)?.write(to: testTempURL)
        try cacheMgr.cacheFile(fileId: testEvictId, from: testTempURL, policy: .automatic)
        assert(cacheMgr.isCached(fileId: testEvictId), "File cached successfully before eviction")

        SyncManager.shared.updateMetadata(FileMetadata(
            fileId: testEvictId,
            name: "test_evict.txt",
            parentId: "ROOT",
            isDirectory: false,
            syncStatus: .synced,
            size: 20
        ))
        assert(SyncManager.shared.getMetadata(fileId: testEvictId)?.syncStatus == .synced, "SyncStatus is synced before eviction")

        try cacheMgr.evictFile(fileId: testEvictId)
        assert(!cacheMgr.isCached(fileId: testEvictId), "File physical cache removed after evictFile")
        assert(SyncManager.shared.getMetadata(fileId: testEvictId)?.syncStatus == .cloudOnly, "File syncStatus marked as .cloudOnly after evictFile")
        try? FileManager.default.removeItem(at: testTempURL)

        // 14.3 Thumbnail timestamp invalidation
        let thumbMgr = ThumbnailManager.shared
        let keyWithoutTS = thumbMgr.cacheKey(fileId: "pic.jpg", size: CGSize(width: 256, height: 256), timestamp: nil)
        let keyWithTS = thumbMgr.cacheKey(fileId: "pic.jpg", size: CGSize(width: 256, height: 256), timestamp: 1710000000)
        assert(keyWithTS.contains("1710000000"), "Thumbnail cache key contains timestamp")
        assert(!keyWithoutTS.contains("1710000000"), "Thumbnail cache key without timestamp omits timestamp")

        // 14.4 Catalog merge & getEntry(forFileId:)
        let catA = ThumbnailCatalog()
        let catB = ThumbnailCatalog()
        let dataA = "DATA_A".data(using: .utf8)!
        let dataB = "DATA_B".data(using: .utf8)!
        catA.addOrUpdate(filename: "a.jpg", fileId: "id_a", imageData: dataA, timestamp: 100, width: 100, height: 100)
        catB.addOrUpdate(filename: "b.jpg", fileId: "id_b", imageData: dataB, timestamp: 200, width: 100, height: 100)

        catA.merge(with: catB)
        assert(catA.count == 2, "ThumbnailCatalog.merge merges entries from second catalog")
        assert(catA.getEntry(forFileId: "id_b")?.timestamp == 200, "ThumbnailCatalog.getEntry(forFileId:) finds merged entry")

        // 14.5 DirectoryThumbnailCatalogManager stale check
        let catalogManager = DirectoryThumbnailCatalogManager.shared
        let freshData = catalogManager.getThumbnailData(directoryId: "dir_test_123", fileId: "file_pdf_999", minTimestamp: 1600000000)
        assert(freshData == nil, "Native preview mode never returns app-generated thumbnails")
        let staleData = catalogManager.getThumbnailData(directoryId: "dir_test_123", fileId: "file_pdf_999", minTimestamp: 1800000000)
        assert(staleData == nil, "getThumbnailData with future minTimestamp returns nil (stale invalidated)")

        // 14.6 Streaming encryption roundtrip
        let encryption = VFSEncryption()
        let rawCleartextURL = FileManager.default.temporaryDirectory.appendingPathComponent("clear_\(UUID().uuidString).bin")
        let rawCiphertextURL = FileManager.default.temporaryDirectory.appendingPathComponent("cipher_\(UUID().uuidString).bin")
        let decryptedCleartextURL = FileManager.default.temporaryDirectory.appendingPathComponent("dec_\(UUID().uuidString).bin")
        let samplePayload = "STREAMING_CIPHER_TEST_PAYLOAD_12345".data(using: .utf8)!
        try samplePayload.write(to: rawCleartextURL)

        let testMasterkey = try Masterkey.createNew()
        try await encryption.encryptFile(from: rawCleartextURL, to: rawCiphertextURL, key: testMasterkey)
        assert(FileManager.default.fileExists(atPath: rawCiphertextURL.path), "encryptFile creates ciphertext file")

        try await encryption.decryptFile(from: rawCiphertextURL, to: decryptedCleartextURL, key: testMasterkey)
        assert(FileManager.default.fileExists(atPath: decryptedCleartextURL.path), "decryptFile creates decrypted cleartext file")
        let decryptedBytes = try Data(contentsOf: decryptedCleartextURL)
        assert(decryptedBytes == samplePayload, "decryptFile streaming decrypted bytes match original payload byte-for-byte")

        try? FileManager.default.removeItem(at: rawCleartextURL)
        try? FileManager.default.removeItem(at: rawCiphertextURL)
        try? FileManager.default.removeItem(at: decryptedCleartextURL)

        // 14.7 Pinned policy preservation on re-caching
        let pinTestId = "pinned_test_\(UUID().uuidString).txt"
        let pinTempURL = FileManager.default.temporaryDirectory.appendingPathComponent(pinTestId)
        try "PINNED_DATA".data(using: .utf8)!.write(to: pinTempURL)
        try cacheMgr.cacheFile(fileId: pinTestId, from: pinTempURL, policy: .pinned)
        assert(cacheMgr.getCacheMetadata(fileId: pinTestId)?.policy == .pinned, "File cached with .pinned policy")
        // Now simulate editing the file: call cacheFile with default .automatic policy
        try "PINNED_DATA_EDITED".data(using: .utf8)!.write(to: pinTempURL)
        try cacheMgr.cacheFile(fileId: pinTestId, from: pinTempURL, policy: .automatic)
        assert(cacheMgr.getCacheMetadata(fileId: pinTestId)?.policy == .pinned, "cacheFile preserves .pinned policy on modification")
        try? cacheMgr.removeCachedFile(fileId: pinTestId)
        try? FileManager.default.removeItem(at: pinTempURL)

        // 14.8 ThumbnailCatalog removal & compaction
        catA.remove(fileId: "id_a")
        assert(catA.count == 1, "ThumbnailCatalog.remove(fileId:) decreases count")
        assert(catA.getEntry(forFileId: "id_a") == nil, "Removed fileId no longer found in catalog")
        catA.compactIfNeeded()
        assert(catA.count == 1, "ThumbnailCatalog compaction preserves active entries")

        // 14.9 DirectoryThumbnailCatalogManager removal
        catalogManager.removeThumbnail(directoryId: "dir_test_123", fileId: "file_pdf_999")
        let removedData = catalogManager.getThumbnailData(directoryId: "dir_test_123", fileId: "file_pdf_999")
        assert(removedData == nil, "removeThumbnail successfully removes thumbnail entry from directory catalog")

        // 14.10 Direct data caching & pinFile/unpinFile toggling
        let directDataId = "direct_data_\(UUID().uuidString).bin"
        let sampleData = "SAMPLE_DIRECT_DATA".data(using: .utf8)!
        try cacheMgr.cacheFile(fileId: directDataId, data: sampleData)
        assert(cacheMgr.isCached(fileId: directDataId), "cacheFile(fileId:data:) writes file to disk")
        assert(cacheMgr.getCacheMetadata(fileId: directDataId)?.size == Int64(sampleData.count), "cacheFile(fileId:data:) records CacheMetadata with accurate size")

        cacheMgr.pinFile(fileId: directDataId)
        assert(cacheMgr.getCacheMetadata(fileId: directDataId)?.policy == .pinned, "pinFile sets policy to .pinned")
        cacheMgr.unpinFile(fileId: directDataId)
        assert(cacheMgr.getCacheMetadata(fileId: directDataId)?.policy == .automatic, "unpinFile restores policy to .automatic")
        try? cacheMgr.removeCachedFile(fileId: directDataId)

        // 14.11 Strict mode: neither thumbnail save nor invalidate serves data
        let thumbAId = "photo_img"
        let thumbBId = "photo_img_extended"
        let thumbDataA = "THUMB_A".data(using: .utf8)!
        let thumbDataB = "THUMB_B".data(using: .utf8)!
        let thumbSize = CGSize(width: 256, height: 256)

        thumbMgr.saveThumbnailToCache(data: thumbDataA, fileId: thumbAId, size: thumbSize)
        thumbMgr.saveThumbnailToCache(data: thumbDataB, fileId: thumbBId, size: thumbSize)

        // Compatibility invalidation is a no-op; neither entry was created.
        thumbMgr.invalidate(fileId: thumbAId)
        assert(thumbMgr.getCachedThumbnailData(fileId: thumbAId, size: thumbSize) == nil, "Thumbnail save and invalidate are disabled")
        assert(thumbMgr.getCachedThumbnailData(fileId: thumbBId, size: thumbSize) == nil, "No sibling thumbnail is generated or served")

        thumbMgr.invalidate(fileId: thumbBId)
    }

    // Coverage consolidated from the former XCTest target.
    do {
        let testVaultId = "test_\(UUID().uuidString)"
        let db = VFSDatabase(vaultId: testVaultId)
        try db.initialize(vaultId: testVaultId, basePath: "/test")

        // Setup hierarchy:
        // rootDir
        // ├── subDir1
        // │   └── file1
        // └── subDir2
        //     ├── file2
        //     └── nestedDir
        //         └── file3
        try db.insertDirectory(id: "rootDir", name: "rootDir", parentId: "ROOT", encryptedId: "rootDir", remotePath: "/rootDir")
        try db.insertDirectory(id: "subDir1", name: "subDir1", parentId: "rootDir", encryptedId: "subDir1", remotePath: "/rootDir/subDir1")
        try db.insertDirectory(id: "subDir2", name: "subDir2", parentId: "rootDir", encryptedId: "subDir2", remotePath: "/rootDir/subDir2")
        try db.insertDirectory(id: "nestedDir", name: "nestedDir", parentId: "subDir2", encryptedId: "nestedDir", remotePath: "/rootDir/subDir2/nestedDir")

        try db.insertFile(id: "file1", name: "file1.txt", parentId: "subDir1", size: 100, encryptedName: "file1.txt", remotePath: "/rootDir/subDir1/file1.txt")
        try db.insertFile(id: "file2", name: "file2.txt", parentId: "subDir2", size: 200, encryptedName: "file2.txt", remotePath: "/rootDir/subDir2/file2.txt")
        try db.insertFile(id: "file3", name: "file3.txt", parentId: "nestedDir", size: 300, encryptedName: "file3.txt", remotePath: "/rootDir/subDir2/nestedDir/file3.txt")

        let subDir2Children = try db.getAllDescendantFileIds(directoryId: "subDir2")
        assert(Set(subDir2Children) == Set(["file2", "file3"]), "testVFSDatabaseDescendantFileIds")

        let rootChildren = try db.getAllDescendantFileIds(directoryId: "rootDir")
        assert(Set(rootChildren) == Set(["file1", "file2", "file3"]), "testVFSDatabaseDescendantFileIds")

        let emptyChildren = try db.getAllDescendantFileIds(directoryId: "nonExistent")
        assert(emptyChildren.isEmpty, "testVFSDatabaseDescendantFileIds")
    } catch {
        assert(false, "testVFSDatabaseDescendantFileIds: \(error)")
    }

    do {
        let op = SyncOperation.move(itemId: "item123", sourceRemotePath: "/old/path.txt", targetRemotePath: "/new/path.txt")
        assert(op.fileId == "item123", "testSyncOperationMoveCodable")
        assert(op.description == "Move", "testSyncOperationMoveCodable")

        let data = try JSONEncoder().encode(op)
        let decoded = try JSONDecoder().decode(SyncOperation.self, from: data)
        if case .move(let id, let src, let dst) = decoded {
            assert(id == "item123", "testSyncOperationMoveCodable")
            assert(src == "/old/path.txt", "testSyncOperationMoveCodable")
            assert(dst == "/new/path.txt", "testSyncOperationMoveCodable")
        } else {
            assert(false, "Decoded operation mismatch")
        }
    } catch {
        assert(false, "testSyncOperationMoveCodable: \(error)")
    }

    do {
        let sync = SyncManager.shared
        let oldId = "pending_\(UUID().uuidString)"
        let newId = "file_\(UUID().uuidString)"

        // DEF-087：addToSyncQueue 已改 throws，此处 do/catch 已就位，补 try 传播持久化失败。
        try sync.addToSyncQueue(.upload(fileId: oldId, localPath: "/tmp/local", remotePath: "/old/remote"))
        assert(sync.hasPendingUpload(fileId: oldId), "testUpdatePendingOperationInSyncManager")

        sync.updatePendingOperation(oldFileId: oldId, newFileId: newId, newRemotePath: "/new/remote", newName: "new.txt", newParentId: "parentB")
        assert(sync.hasPendingUpload(fileId: newId), "testUpdatePendingOperationInSyncManager")
    } catch {
        assert(false, "testUpdatePendingOperationInSyncManager: \(error)")
    }

    try checks.finish()
}
