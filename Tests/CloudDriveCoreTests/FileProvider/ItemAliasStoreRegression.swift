import Foundation
import FileProvider
import CloudDriveSupport
import CloudDrivePersistence
import CloudDriveContracts
@testable import CloudDriveCore
@testable import CloudDriveFileProvider

func runItemAliasStoreRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🧪 Running ItemAliasStore & ID Redirection Regressions")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    
    let store = ItemAliasStore.shared
    store.clear()
    
    // 1. 基本映射与直接解析
    print("\n--- 1. Testing Basic Mapping & Resolution ---")
    store.recordAlias(from: "file_old_1", to: "file_new_1")
    assert(store.resolve("file_old_1") == "file_new_1", "Direct alias must resolve to new ID")
    assert(store.resolve("file_new_1") == "file_new_1", "Unmapped target resolves to itself")
    assert(store.resolve("non_existent") == "non_existent", "Unknown ID resolves to itself")
    assert(store.hasAlias(for: "file_old_1"), "hasAlias must return true for mapped source")
    assert(!store.hasAlias(for: "file_new_1"), "hasAlias must return false for target")
    print("  ✅ PASS: Basic mapping and direct resolution verified")
    
    // 2. 链式映射与压平 (A -> B -> C -> D)
    print("\n--- 2. Testing Chained Resolution Flattening ---")
    store.recordAlias(from: "doc_v1", to: "doc_v2")
    store.recordAlias(from: "doc_v2", to: "doc_v3")
    store.recordAlias(from: "doc_v3", to: "doc_v4")
    assert(store.resolve("doc_v1") == "doc_v4", "Chained alias v1 must resolve directly to v4")
    assert(store.resolve("doc_v2") == "doc_v4", "Chained alias v2 must resolve directly to v4")
    assert(store.resolve("doc_v3") == "doc_v4", "Chained alias v3 must resolve directly to v4")
    print("  ✅ PASS: Multi-hop chain flattened to latest target ID")
    
    // 3. 循环依赖安全防环测试 (A -> B -> A)
    print("\n--- 3. Testing Cyclic Reference Protection ---")
    store.recordAlias(from: "cycle_a", to: "cycle_b")
    store.recordAlias(from: "cycle_b", to: "cycle_a") // Attempt circular mapping
    let resolvedA = store.resolve("cycle_a")
    let resolvedB = store.resolve("cycle_b")
    assert(!resolvedA.isEmpty && !resolvedB.isEmpty, "Resolution must terminate gracefully without infinite recursion")
    assert(store.stableIdentifier(for: "cycle_a") == "cycle_a", "A→B→A self-anchor must retain A as stable ID")
    assert(store.stableIdentifier(for: "cycle_b") == "cycle_a", "A→B→A predecessor must resolve to the same stable ID")
    print("  ✅ PASS: Cyclic mapping safely defended without infinite loop")
    
    // 4. 删除与清理测试
    print("\n--- 4. Testing Alias Invalidation & Removal ---")
    store.recordAlias(from: "temp_del_src", to: "temp_del_dst")
    assert(store.resolve("temp_del_src") == "temp_del_dst")
    store.removeAlias(for: "temp_del_src")
    assert(store.resolve("temp_del_src") == "temp_del_src", "Removed source alias must resolve to itself")
    
    store.recordAlias(from: "src_clean", to: "dst_clean")
    store.removeAlias(for: "dst_clean") // Removing target should also decouple source
    assert(store.resolve("src_clean") == "src_clean", "Decoupled source alias must resolve to itself")
    print("  ✅ PASS: Invalidation and bidirectional cleanup verified")
    
    // 5. 并发压力测试
    print("\n--- 5. Testing Concurrent Thread Safety ---")
    await withTaskGroup(of: Void.self) { group in
        for i in 0..<50 {
            group.addTask {
                for j in 0..<20 {
                    let from = "concur_\(i)_\(j)"
                    let to = "concur_\(i)_\(j + 1)"
                    store.recordAlias(from: from, to: to)
                    _ = store.resolve(from)
                }
            }
        }
    }
    print("  ✅ PASS: Concurrent multi-threaded reads/writes safely completed")
    
    // 6. 持久映射：连续换键、关闭/重开数据库、改回旧键与事务回滚
    print("\n--- 6. Testing Persistent Aliases Across Reopen ---")
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-item-alias-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    func persistentResolve(_ database: VFSDatabase, _ id: String) -> String {
        (try? database.resolveItemIdentifier(id)) ?? "<read-error>"
    }
    func persistentStable(_ database: VFSDatabase, _ id: String) -> String {
        (try? database.stableItemIdentifier(for: id)) ?? "<read-error>"
    }
    func persistentCurrent(_ database: VFSDatabase, _ id: String) -> String {
        (try? database.resolveCurrentItemIdentifier(id)) ?? "<read-error>"
    }
    func persistentCheck(_ condition: Bool, _ message: String) throws {
        guard condition else {
            throw NSError(domain: "ItemAliasStoreRegression", code: 1, userInfo: [NSLocalizedDescriptionKey: message])
        }
    }
    func insertFile(_ database: VFSDatabase, _ id: String) throws {
        try database.insertFile(id: id, name: URL(fileURLWithPath: id).lastPathComponent, parentId: "ROOT", size: 1, encryptedName: "name", remotePath: id)
    }
    do {
        let database = VFSDatabase(directory: root)
        try database.recordItemAlias(from: "id_A", to: "id_B")
        try database.recordItemAlias(from: "id_B", to: "id_C")
        assert(persistentResolve(database, "id_A") == "id_C", "Persistent chain must resolve to current ID")
        assert(persistentStable(database, "id_C") == "id_A", "Persistent chain must retain earliest stable ID")
        database.close()
    }
    do {
        let database = VFSDatabase(directory: root)
        assert(persistentResolve(database, "id_A") == "id_C", "Alias chain must survive database reopen")
        assert(persistentStable(database, "id_C") == "id_A", "Stable ID must survive database reopen")
        try database.recordItemAlias(from: "id_C", to: "id_A")
        for id in ["id_A", "id_B", "id_C"] {
            assert(persistentResolve(database, id) == "id_A", "Return to earlier key must resolve whole chain to current ID: \(id)")
            assert(persistentStable(database, id) == "id_A", "Return to earlier key must preserve original stable ID: \(id)")
        }
        try database.connection.execute(sql: """
        CREATE TRIGGER reject_predecessor_alias
        BEFORE UPDATE ON item_aliases
        WHEN NEW.source_id='id_B' AND NEW.target_id='id_D'
        BEGIN SELECT RAISE(ABORT, 'forced predecessor failure'); END;
        """)
        do {
            try database.recordItemAlias(from: "id_A", to: "id_D")
            assert(false, "Forced alias failure must be propagated")
        } catch {
            // Expected: the source update and predecessor flattening share one transaction.
        }
        assert(persistentResolve(database, "id_A") == "id_A", "Failed alias transaction must roll back source row")
        assert(persistentResolve(database, "id_C") == "id_A", "Failed alias transaction must roll back predecessor flattening")
        database.close()
    }
    do {
        let database = VFSDatabase(directory: root)
        assert(persistentResolve(database, "id_B") == "id_A", "Rolled-back alias state must survive another reopen")
        assert(persistentStable(database, "id_A") == "id_A", "Stable identity anchor must survive rollback and reopen")
        database.close()
    }
    print("  ✅ PASS: Persistent chain, reopen, return-to-old-key and rollback verified")

    // 7. 路径键复用：旧稳定 ID 与新对象的内部当前键必须分开解析。
    print("\n--- 7. Testing Stable Identity Across Path-key Reuse ---")
    let reuseRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-item-identity-\(UUID().uuidString)")
    let reuseVault = "identity-reuse-\(UUID().uuidString)"
    try FileManager.default.createDirectory(at: reuseRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: reuseRoot) }
    do {
        let database = VFSDatabase(vaultId: reuseVault, directory: reuseRoot)
        try database.initialize(vaultId: reuseVault, basePath: "/")

        try insertFile(database, "/deleted.txt")
        let deletedStable = persistentStable(database, "/deleted.txt")
        try database.deleteFile(id: "/deleted.txt")
        do {
            _ = try database.resolveItemIdentifier(deletedStable)
            try persistentCheck(false, "Deleted file identity must retire before any key reuse")
        } catch ItemIdentityError.retired {}
        try insertFile(database, "/deleted.txt")
        let recreatedStable = persistentStable(database, "/deleted.txt")
        try persistentCheck(deletedStable == "/deleted.txt", "First object must use its original key as stable ID")
        try persistentCheck(recreatedStable != deletedStable, "Delete/recreate at the same key must allocate a fresh FP ID")
        try persistentCheck(persistentResolve(database, recreatedStable) == "/deleted.txt", "Fresh FP ID must resolve to recreated object")
        try persistentCheck(persistentResolve(database, deletedStable) != "/deleted.txt", "Retired FP ID must not resolve to recreated object")
        try persistentCheck(persistentCurrent(database, "/deleted.txt") == "/deleted.txt", "Internal current-key lookup must resolve recreated row")
        try insertFile(database, "/deleted.txt")
        try persistentCheck(persistentStable(database, "/deleted.txt") == recreatedStable, "Upsert of an existing row must preserve its FP ID")

        try insertFile(database, "/original.txt")
        try database.deleteFile(id: "/original.txt", preservingIdentityForRekey: true)
        try insertFile(database, "/renamed.txt")
        try database.recordItemAlias(from: "/original.txt", to: "/renamed.txt", discardTargetIdentity: true)
        try persistentCheck(persistentStable(database, "/renamed.txt") == "/original.txt", "Rename must retain the original stable ID")
        try persistentCheck(persistentResolve(database, "/renamed.txt") == "/renamed.txt", "Current target key must remain resolvable")
        try insertFile(database, "/original.txt")
        let pathReuseStable = persistentStable(database, "/original.txt")
        try persistentCheck(pathReuseStable != "/original.txt", "Reusing a renamed object's old path must allocate a fresh FP ID")
        try persistentCheck(persistentResolve(database, "/original.txt") == "/renamed.txt", "Old external ID must still resolve to the renamed old object")
        try persistentCheck(persistentResolve(database, pathReuseStable) == "/original.txt", "New object's FP ID must resolve to the new path row")
        try persistentCheck(persistentCurrent(database, "/original.txt") == "/original.txt", "Current-key lookup must not follow old object's alias")

        try database.deleteFile(id: "/renamed.txt")
        try insertFile(database, "/renamed.txt")
        try persistentCheck(persistentStable(database, "/renamed.txt") != "/original.txt", "Recreating renamed key must not revive old object's identity")
        try persistentCheck(persistentResolve(database, "/original.txt") != "/renamed.txt", "Retired original identity must not resolve to replacement object")

        try database.insertDirectory(id: "/dir", name: "dir", parentId: "ROOT", encryptedId: "dir", remotePath: "/dir")
        let directoryStable = persistentStable(database, "/dir")
        try database.deleteDirectory(id: "/dir")
        do {
            _ = try database.resolveItemIdentifier(directoryStable)
            try persistentCheck(false, "Deleted directory identity must retire before any key reuse")
        } catch ItemIdentityError.retired {}
        try database.insertDirectory(id: "/dir", name: "dir", parentId: "ROOT", encryptedId: "dir", remotePath: "/dir")
        try persistentCheck(persistentStable(database, "/dir") != directoryStable, "Directory delete/recreate must allocate a fresh FP ID")
        try persistentCheck(persistentResolve(database, directoryStable) != "/dir", "Retired directory ID must not resolve to replacement")
        database.close()
    }
    do {
        let database = VFSDatabase(vaultId: reuseVault, directory: reuseRoot)
        try database.initialize(vaultId: reuseVault, basePath: "/")
        try persistentCheck(persistentCurrent(database, "/deleted.txt") == "/deleted.txt", "Current-key resolution must survive reopen")
        try persistentCheck(persistentResolve(database, "/deleted.txt") != "/deleted.txt", "Retired identity must survive reopen")
        let activeStable = persistentStable(database, "/deleted.txt")
        try persistentCheck(persistentResolve(database, activeStable) == "/deleted.txt", "Active recreated identity must survive reopen")
        try persistentCheck(persistentResolve(database, "/original.txt") != "/renamed.txt", "Retired rename identity must survive reopen")
        database.close()
    }
    print("  ✅ PASS: Delete/recreate, rename/path-reuse, directories and reopen verified")

    // 8. 中央插入事务回滚不能留下身份行，否则重试会误发新 FP ID。
    print("\n--- 8. Testing Identity Registration Rollback ---")
    do {
        let database = VFSDatabase(vaultId: reuseVault, directory: reuseRoot)
        try database.initialize(vaultId: reuseVault, basePath: "/")
        try database.connection.execute(sql: """
        CREATE TRIGGER reject_identity_file
        BEFORE INSERT ON files
        WHEN NEW.id='/rollback.txt'
        BEGIN SELECT RAISE(ABORT, 'forced VFS row failure'); END;
        """)
        var forcedFailure = false
        do {
            try insertFile(database, "/rollback.txt")
        } catch {
            forcedFailure = true
        }
        try persistentCheck(forcedFailure, "Forced VFS row failure must be propagated")
        try database.connection.execute(sql: "DROP TRIGGER reject_identity_file;")
        try insertFile(database, "/rollback.txt")
        try persistentCheck(persistentStable(database, "/rollback.txt") == "/rollback.txt", "Rolled-back identity must not turn retry into key reuse")

        try insertFile(database, "/delete-rollback.txt")
        try database.connection.execute(sql: """
        CREATE TRIGGER reject_identity_delete
        BEFORE DELETE ON files
        WHEN OLD.id='/delete-rollback.txt'
        BEGIN SELECT RAISE(ABORT, 'forced VFS delete failure'); END;
        """)
        var forcedDeleteFailure = false
        do { try database.deleteFile(id: "/delete-rollback.txt") }
        catch { forcedDeleteFailure = true }
        try persistentCheck(forcedDeleteFailure, "Forced VFS delete failure must be propagated")
        try persistentCheck(try database.getFile(id: "/delete-rollback.txt") != nil,
                            "Failed deletion must restore the VFS row")
        try persistentCheck(persistentResolve(database, "/delete-rollback.txt") == "/delete-rollback.txt",
                            "Failed deletion must roll back identity retirement")
        try database.connection.execute(sql: "DROP TRIGGER reject_identity_delete;")
        database.close()
    }
    print("  ✅ PASS: Central VFS insertion/deletion rolls identity back atomically")

    // 9. Direct 目录换入已删除目标：目标及其子孙已发布身份必须退役，不能删除后指向换入对象。
    print("\n--- 9. Testing Directory Move Onto Retired Target Identities ---")
    func isRetired(_ database: VFSDatabase, _ id: String) -> Bool {
        do {
            _ = try database.resolveItemIdentifier(id)
            return false
        } catch ItemIdentityError.retired {
            return true
        } catch {
            return false
        }
    }
    func isUnmapped(_ error: Error) -> Bool {
        if case ItemIdentityError.unmapped = error { return true }
        return false
    }
    func expectUnmapped(_ database: VFSDatabase, _ id: String, stable: Bool = false) throws {
        do {
            if stable {
                _ = try database.stableItemIdentifier(for: id)
            } else {
                _ = try database.resolveItemIdentifier(id)
            }
        } catch {
            try persistentCheck(isUnmapped(error), "Expected .unmapped for \(id), got \(error)")
            return
        }
        try persistentCheck(false, "Unknown identifier must not resolve to its raw input: \(id)")
    }
    do {
        let database = VFSDatabase(vaultId: reuseVault, directory: reuseRoot)
        try database.initialize(vaultId: reuseVault, basePath: "/")
        for root in ["/move-source", "/move-target"] {
            try database.insertDirectory(id: root, name: String(root.dropFirst()), parentId: "ROOT", encryptedId: root, remotePath: root)
            try database.insertDirectory(id: root + "/sub", name: "sub", parentId: root, encryptedId: "sub", remotePath: root + "/sub")
            try database.insertFile(id: root + "/sub/file.txt", name: "file.txt", parentId: root + "/sub", size: 1, encryptedName: "file.txt", remotePath: root + "/sub/file.txt")
        }
        let targetStable = persistentStable(database, "/move-target")
        let targetChildStable = persistentStable(database, "/move-target/sub")
        let targetFileStable = persistentStable(database, "/move-target/sub/file.txt")
        try database.deleteDirectory(id: "/move-target")
        for deletedId in [targetStable, targetChildStable, targetFileStable] {
            try persistentCheck(isRetired(database, deletedId),
                                "Directory deletion must immediately retire every descendant identity: \(deletedId)")
            try persistentCheck(try database.isRetiredItemIdentifier(deletedId),
                                "isRetiredItemIdentifier must return true before key reuse: \(deletedId)")
        }

        let sourceIds = try database.subtreeItemIds(directoryId: "/move-source")
        try database.connection.withTransaction {
            try database.moveDirectory(oldId: "/move-source", newId: "/move-target", newName: "move-target", newParentId: "ROOT", newRemotePath: "/move-target")
            for oldId in sourceIds {
                let suffix = String(oldId.dropFirst("/move-source".count))
                try database.recordItemAlias(from: oldId, to: "/move-target" + suffix)
            }
        }
        try persistentCheck(persistentStable(database, "/move-target") == "/move-source", "Moved directory must retain source stable ID")
        try persistentCheck(persistentStable(database, "/move-target/sub/file.txt") == "/move-source/sub/file.txt", "Moved descendant must retain source stable ID")
        for oldTargetId in [targetStable, targetChildStable, targetFileStable] {
            try persistentCheck(isRetired(database, oldTargetId), "Deleted target identity must remain retired: \(oldTargetId)")
            // Key has been reused as a live current_id for /move-source*, so enumerator suppression must stay false.
            try persistentCheck(!(try database.isRetiredItemIdentifier(oldTargetId)),
                                "isRetiredItemIdentifier must return false once key is reused by a live VFS object: \(oldTargetId)")
        }
        try persistentCheck(!(try database.isRetiredItemIdentifier("/move-source")),
                            "isRetiredItemIdentifier must return false for a live stable identity")
        try persistentCheck(!(try database.isRetiredItemIdentifier("/never-mapped-id")),
                            "isRetiredItemIdentifier must return false for an unmapped identity")
        database.close()
    }
    do {
        let database = VFSDatabase(vaultId: reuseVault, directory: reuseRoot)
        try database.initialize(vaultId: reuseVault, basePath: "/")
        for oldTargetId in ["/move-target", "/move-target/sub", "/move-target/sub/file.txt"] {
            try persistentCheck(isRetired(database, oldTargetId), "Retired target identity must survive reopen: \(oldTargetId)")
            try persistentCheck(!(try database.isRetiredItemIdentifier(oldTargetId)),
                                "isRetiredItemIdentifier must stay false for reused live key after reopen: \(oldTargetId)")
        }
        try persistentCheck(persistentResolve(database, "/move-source/sub/file.txt") == "/move-target/sub/file.txt", "Source descendant alias must survive reopen")
        database.close()
    }
    print("  ✅ PASS: Retired directory target identities cannot resolve to the incoming subtree")

    // 10. 升级回填：legacy VFS 行保留已暴露的原始 ID；删除重建必须分配新 ID，部分回填也可续作。
    print("\n--- 10. Testing Legacy Identity Backfill ---")
    let legacyRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-legacy-identity-\(UUID().uuidString)")
    let legacyVault = "legacy-identity-\(UUID().uuidString)"
    try FileManager.default.createDirectory(at: legacyRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: legacyRoot) }
    do {
        let legacy = VFSDatabase(vaultId: legacyVault, directory: legacyRoot)
        try legacy.connection.open()
        for table in [DatabaseTable.directories, .files] {
            for sql in table.createSchemaStatements { try legacy.connection.execute(sql: sql) }
        }
        try legacy.directoryRepo.insertDirectory(id: "/legacy-dir", name: "legacy-dir", parentId: "ROOT", encryptedId: "legacy-dir", remotePath: "/legacy-dir")
        try legacy.fileItemRepo.insertFile(id: "/legacy-file.txt", name: "legacy-file.txt", parentId: "ROOT", size: 1, encryptedName: "legacy-file.txt", remotePath: "/legacy-file.txt")
        try legacy.fileItemRepo.insertFile(id: "/partially-backfilled.txt", name: "partially-backfilled.txt", parentId: "ROOT", size: 1, encryptedName: "partially-backfilled.txt", remotePath: "/partially-backfilled.txt")
        // 模拟中断升级：身份表已建，只有一行完成回填。
        try legacy.itemAliasRepo.ensureTableExists()
        _ = try legacy.itemAliasRepo.registerItemIdentity(for: "/partially-backfilled.txt", forceNew: false)
        legacy.close()
    }
    do {
        let upgraded = VFSDatabase(vaultId: legacyVault, directory: legacyRoot)
        try upgraded.open()
        try persistentCheck(persistentStable(upgraded, "/legacy-dir") == "/legacy-dir", "Legacy directory must retain its already-exposed raw ID")
        try persistentCheck(persistentStable(upgraded, "/legacy-file.txt") == "/legacy-file.txt", "Legacy file must retain its already-exposed raw ID")
        try persistentCheck(persistentStable(upgraded, "/partially-backfilled.txt") == "/partially-backfilled.txt", "Partial backfill must preserve existing identities")

        try upgraded.deleteFile(id: "/legacy-file.txt")
        try insertFile(upgraded, "/legacy-file.txt")
        let recreatedStable = persistentStable(upgraded, "/legacy-file.txt")
        try persistentCheck(recreatedStable != "/legacy-file.txt", "Recreated legacy file must receive a fresh FP ID")
        try persistentCheck(isRetired(upgraded, "/legacy-file.txt"), "Backfilled legacy file ID must retire after key reuse")
        try persistentCheck(persistentResolve(upgraded, recreatedStable) == "/legacy-file.txt", "Fresh legacy replacement ID must resolve to its row")

        try upgraded.deleteDirectory(id: "/legacy-dir")
        try upgraded.insertDirectory(id: "/legacy-dir", name: "legacy-dir", parentId: "ROOT", encryptedId: "legacy-dir", remotePath: "/legacy-dir")
        try persistentCheck(persistentStable(upgraded, "/legacy-dir") != "/legacy-dir", "Recreated legacy directory must receive a fresh FP ID")
        try persistentCheck(isRetired(upgraded, "/legacy-dir"), "Backfilled legacy directory ID must retire after key reuse")
        upgraded.close()
    }
    do {
        let reopened = VFSDatabase(vaultId: legacyVault, directory: legacyRoot)
        try reopened.open()
        try persistentCheck(isRetired(reopened, "/legacy-file.txt"), "Legacy retired file identity must survive reopen")
        try persistentCheck(isRetired(reopened, "/legacy-dir"), "Legacy retired directory identity must survive reopen")
        try persistentCheck(persistentResolve(reopened, persistentStable(reopened, "/legacy-file.txt")) == "/legacy-file.txt", "Backfilled replacement identity must survive reopen")
        reopened.close()
    }
    print("  ✅ PASS: Legacy and partial identity backfill survive delete/recreate and reopen")

    // 11. 离线上传换键：旧行删除、目标 upsert、alias/身份必须原子；回执重放幂等。
    print("\n--- 11. Testing Atomic Uploaded-item Reconciliation ---")
    let uploadRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-upload-reconcile-\(UUID().uuidString)")
    let uploadVault = "upload-reconcile-\(UUID().uuidString)"
    try FileManager.default.createDirectory(at: uploadRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: uploadRoot) }
    let oldUploadId = "/pending-upload.txt"
    let newUploadId = "file_confirmed ciphertext.c9r"
    let uploaded = VirtualFileItem(id: newUploadId, name: "upload.txt", isDirectory: false,
                                   size: 9, modifiedAt: Date(), parentId: "ROOT",
                                   remotePath: "/remote/confirmed.c9r", etag: "\"accepted\"")
    let occupiedOldId = "/pending-occupied-source.txt"
    let occupiedTargetId = "file_preexisting target.c9r"
    let occupiedUpload = VirtualFileItem(id: occupiedTargetId, name: "occupied.txt", isDirectory: false,
                                         size: 12, modifiedAt: Date(), parentId: "ROOT",
                                         remotePath: "/remote/preexisting.c9r", etag: "\"occupied\"")
    var occupiedSourceStable = ""
    var occupiedTargetStable = ""
    do {
        let database = VFSDatabase(vaultId: uploadVault, directory: uploadRoot)
        try database.initialize(vaultId: uploadVault, basePath: "/")
        // 先删除重建，确保来源稳定 ID 是 fp_UUID，而非恰好等于来源内部键。
        try insertFile(database, oldUploadId)
        try database.deleteFile(id: oldUploadId)
        try insertFile(database, oldUploadId)
        let sourceStable = persistentStable(database, oldUploadId)
        try persistentCheck(sourceStable.hasPrefix("fp_"), "Fixture must use a non-raw stable identity")
        try database.connection.execute(sql: """
        CREATE TRIGGER reject_upload_alias
        BEFORE INSERT ON item_aliases
        WHEN NEW.source_id='/pending-upload.txt'
        BEGIN SELECT RAISE(ABORT, 'forced alias failure'); END;
        """)
        var forcedFailure = false
        do { try database.reconcileUploadedItem(oldId: oldUploadId, item: uploaded) }
        catch { forcedFailure = true }
        try persistentCheck(forcedFailure, "Alias failure must escape the VFS transaction")
        try persistentCheck(try database.getFile(id: oldUploadId) != nil, "Alias failure must restore the old VFS row")
        try persistentCheck(try database.getFile(id: newUploadId) == nil, "Alias failure must roll back the target VFS row")
        try persistentCheck(persistentStable(database, oldUploadId) == sourceStable, "Alias failure must preserve the source identity")
        try persistentCheck(persistentResolve(database, sourceStable) == oldUploadId, "Alias failure must not publish a dangling identity")
        try expectUnmapped(database, newUploadId)
        try database.connection.execute(sql: "DROP TRIGGER reject_upload_alias;")

        try database.reconcileUploadedItem(oldId: oldUploadId, item: uploaded)
        try persistentCheck(try database.getFile(id: oldUploadId) == nil && database.getFile(id: newUploadId) != nil,
                            "Successful reconciliation must leave exactly the target VFS row")
        try persistentCheck(persistentStable(database, newUploadId) == sourceStable, "Uploaded replacement must retain its source stable ID")
        try persistentCheck(persistentResolve(database, sourceStable) == newUploadId, "Stable identity must resolve to the uploaded target")
        try persistentCheck(persistentResolve(database, newUploadId) == newUploadId, "An initially empty target's temporary raw identity must not be retired")
        // 模拟 metadata/queue 在 VFS 提交后失败，completion receipt 重放同一换键。
        try database.reconcileUploadedItem(oldId: oldUploadId, item: uploaded)
        try persistentCheck(persistentStable(database, newUploadId) == sourceStable, "Receipt replay must be idempotent for fp_UUID identities")
        try persistentCheck(persistentResolve(database, newUploadId) == newUploadId, "Receipt replay must preserve the empty target's current raw key")

        // remote-only 首次协调前目标已有独立身份时，来源与目标所有权均不可猜测。
        // 必须 fail-closed，不能删除目标、退役其 Finder ID 或把来源身份迁移过去。
        try insertFile(database, occupiedOldId)
        try insertFile(database, occupiedTargetId)
        occupiedSourceStable = persistentStable(database, occupiedOldId)
        occupiedTargetStable = persistentStable(database, occupiedTargetId)
        try persistentCheck(occupiedSourceStable != occupiedTargetStable, "Fixture requires independent source and target identities")
        var occupiedTargetRejected = false
        do { try database.reconcileUploadedItem(oldId: occupiedOldId, item: occupiedUpload) }
        catch { occupiedTargetRejected = true }
        try persistentCheck(occupiedTargetRejected, "A preexisting independent target must reject receipt reconciliation")
        try persistentCheck(!isRetired(database, occupiedTargetStable), "A rejected target identity must remain live")
        try persistentCheck(persistentResolve(database, occupiedSourceStable) == occupiedOldId, "Rejected receipt must preserve the source identity")
        try persistentCheck(persistentStable(database, occupiedTargetId) == occupiedTargetStable, "Rejected receipt must not re-identify the occupied target")
        try persistentCheck(database.getFile(id: occupiedOldId) != nil && database.getFile(id: occupiedTargetId) != nil,
                            "Rejected receipt must preserve both VFS rows without a destructive upsert")
        do {
            let vfs = VirtualFileSystem()
            vfs.database = database
            let lookup = FileProviderItemLookup(vfs: vfs, syncManager: vfs.syncManager, mapError: mapToFileProviderError)
            let found = try lookup.find(identifier: occupiedTargetStable)
            try persistentCheck(found.id == occupiedTargetId, "Lookup must retain the independent target identity")
        }
        var occupiedReplayRejected = false
        do { try database.reconcileUploadedItem(oldId: occupiedOldId, item: occupiedUpload) }
        catch { occupiedReplayRejected = true }
        try persistentCheck(occupiedReplayRejected && !isRetired(database, occupiedTargetStable),
                            "Ambiguous receipt replay must remain fail-closed without retiring the target")
        database.close()
    }
    do {
        let reopened = VFSDatabase(vaultId: uploadVault, directory: uploadRoot)
        try reopened.initialize(vaultId: uploadVault, basePath: "/")
        let sourceStable = persistentStable(reopened, newUploadId)
        try persistentCheck(persistentResolve(reopened, sourceStable) == newUploadId, "Atomic uploaded-item identity must survive reopen")
        try persistentCheck(persistentResolve(reopened, newUploadId) == newUploadId, "Empty target raw-key resolution must survive reopen")
        try persistentCheck(!isRetired(reopened, occupiedTargetStable), "Rejected target identity must remain live after reopen")
        try persistentCheck(persistentResolve(reopened, occupiedSourceStable) == occupiedOldId, "Rejected source ownership must survive reopen")
        do {
            let vfs = VirtualFileSystem()
            vfs.database = reopened
            let lookup = FileProviderItemLookup(vfs: vfs, syncManager: vfs.syncManager, mapError: mapToFileProviderError)
            let found = try lookup.find(identifier: occupiedTargetStable)
            try persistentCheck(found.id == occupiedTargetId, "Independent target lookup must survive reopen")
        }
        try reopened.reconcileUploadedItem(oldId: oldUploadId, item: uploaded)
        try persistentCheck(persistentResolve(reopened, newUploadId) == newUploadId, "Receipt replay after reopen must preserve empty-target semantics")
        try persistentCheck(try reopened.getFile(id: oldUploadId) == nil && reopened.getFile(id: newUploadId) != nil,
                            "Uploaded-item rollback/commit state must survive reopen without duplicates")
        reopened.close()
    }
    print("  ✅ PASS: Uploaded-item key swap is atomic, replayable and fail-closed for occupied targets")

    // 12. 未知外部 ID fail-closed：内存 alias 不兜底；Lookup 保留持久故障的错误语义。
    print("\n--- 12. Testing Unknown IDs and Lookup Error Mapping ---")
    let lookupRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-lookup-identity-\(UUID().uuidString)")
    let lookupVault = "lookup-identity-\(UUID().uuidString)"
    let knownId = "/lookup-known.txt"
    let unknownId = "fp_unknown_\(UUID().uuidString)"
    let legacySourceId = "legacy_alias_source"
    let legacyTargetId = "legacy_alias_target"
    try FileManager.default.createDirectory(at: lookupRoot, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: lookupRoot) }
    store.recordAlias(from: unknownId, to: knownId)
    defer { store.removeAlias(for: unknownId) }

    func caughtError(_ body: () throws -> Void) -> Error? {
        do { try body(); return nil } catch { return error }
    }
    func checkUnknownAndLookup(_ database: VFSDatabase, _ vfs: VirtualFileSystem) throws {
        try expectUnmapped(database, unknownId)
        try expectUnmapped(database, unknownId, stable: true)
        let lookup = FileProviderItemLookup(vfs: vfs, syncManager: vfs.syncManager, mapError: mapToFileProviderError)
        let error = caughtError { _ = try lookup.find(identifier: unknownId) }
        try persistentCheck((error as? NSFileProviderError)?.code == .noSuchItem,
                            "Unknown lookup must be noSuchItem without using the in-memory alias: \(String(describing: error))")
    }
    func checkAliasOnlyEvidence(_ database: VFSDatabase) throws {
        try persistentCheck(persistentResolve(database, legacySourceId) == legacyTargetId, "Alias-only source evidence must resolve")
        try persistentCheck(persistentResolve(database, legacyTargetId) == legacyTargetId, "Alias-only current target evidence must resolve")
        try persistentCheck(persistentStable(database, legacyTargetId) == legacySourceId, "Alias-only evidence must retain its earliest stable ID")
    }

    let lookupDatabase = VFSDatabase(vaultId: lookupVault, directory: lookupRoot)
    try lookupDatabase.initialize(vaultId: lookupVault, basePath: "/")
    try insertFile(lookupDatabase, knownId)
    try lookupDatabase.connection.execute(sql: """
    INSERT INTO item_aliases(source_id, target_id, created_at)
    VALUES('\(legacySourceId)', '\(legacyTargetId)', 1);
    """)
    let lookupVFS = VirtualFileSystem()
    lookupVFS.database = lookupDatabase
    try persistentCheck(persistentResolve(lookupDatabase, knownId) == knownId, "A registered current internal key must still resolve")
    try persistentCheck(persistentStable(lookupDatabase, knownId) == knownId, "A registered current internal key must retain its stable ID")
    try checkAliasOnlyEvidence(lookupDatabase)
    try checkUnknownAndLookup(lookupDatabase, lookupVFS)
    lookupDatabase.close()

    let reopenedLookup = VFSDatabase(vaultId: lookupVault, directory: lookupRoot)
    try reopenedLookup.initialize(vaultId: lookupVault, basePath: "/")
    lookupVFS.database = reopenedLookup
    try checkAliasOnlyEvidence(reopenedLookup)
    try checkUnknownAndLookup(reopenedLookup, lookupVFS)
    try persistentCheck(persistentResolve(reopenedLookup, knownId) == knownId, "Current-key resolution must remain consistent after reopen")

    // A disabled legacy backend must never turn a known Finder item into a deletion.
    try persistentCheck(mapToFileProviderError(StorageError.notSupported("Baidu Pan direct access disabled")).code == .serverUnreachable,
                        "Disabled storage must preserve Finder placeholders rather than report noSuchItem")
    try persistentCheck(mapToFileProviderError(StorageError.notSupported("Unsupported storage operation")).code == .serverUnreachable,
                        "An unsupported operation is not evidence of remote absence")
    let unavailableErrors: [Error] = [StorageError.notConfigured, StorageError.networkError("offline"),
        StorageError.permissionDenied, StorageError.authenticationFailed, StorageError.notFound,
        StorageError.serverError(statusCode: 404, message: "auxiliary object missing"),
        StorageError.serverError(statusCode: 429, message: "rate limited"),
        VFSError.vaultNotFound("session changed"), VFSError.storageNotConfigured,
        VFSError.vaultLocked, VFSError.parentNotFound, VFSError.fileNotFound,
        VFSError.itemNotFound, VFSError.invalidPath, VFSError.databaseError("database unavailable"),
        CryptomatorError.notFound]
    for failure in unavailableErrors {
        try persistentCheck(mapToFileProviderError(failure).code != .noSuchItem,
                            "Ambiguous storage/metadata failure must not remove Finder items: \(failure)")
    }
    try persistentCheck(mapToFileProviderError(NSFileProviderError(.noSuchItem)).code == .noSuchItem,
                        "Explicit logical absence must still report noSuchItem")

    // 身份读取成功、VFS 行读取失败：getItem/listDirectory 的 DatabaseError 不得伪装成 noSuchItem。
    try reopenedLookup.connection.execute(sql: """
    DROP TABLE files;
    CREATE VIEW files AS SELECT 1 AS deliberately_broken_file_row;
    """)
    let lookup = FileProviderItemLookup(vfs: lookupVFS, syncManager: lookupVFS.syncManager, mapError: mapToFileProviderError)
    let getError = caughtError { _ = try lookup.find(identifier: knownId) }
    try persistentCheck((getError as? NSFileProviderError)?.code == .serverUnreachable,
                        "Lookup getItem database failures must map to serverUnreachable, got \(String(describing: getError))")
    let listError = caughtError { _ = try lookupVFS.listDirectory(directoryId: "ROOT") }
    try persistentCheck(listError != nil && mapToFileProviderError(listError!).code == .serverUnreachable,
                        "listDirectory must propagate database failures instead of manufacturing an empty listing")

    // 身份库自身故障时，即使当前键或内存 alias 可用，也必须上抛原始持久错误。
    try reopenedLookup.connection.execute(sql: """
    DROP TABLE item_identities;
    CREATE VIEW item_identities AS SELECT 1 AS deliberately_broken_identity_row;
    """)
    for id in [knownId, unknownId] {
        let resolveError = caughtError { _ = try lookupVFS.resolveItemIdentifier(id) }
        try persistentCheck(resolveError != nil && !(resolveError is ItemIdentityError),
                            "Identity DB failures must not fall back to a current key or ItemAliasStore: \(id)")
        if let resolveError {
            try persistentCheck(mapToFileProviderError(resolveError).code == .serverUnreachable,
                                "Identity DB failures must use the generic File Provider error mapper")
        }
    }
    reopenedLookup.close()
    print("  ✅ PASS: Unknown IDs, memory-alias isolation, reopen and lookup persistence errors verified")

    store.clear()
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🎉 All ItemAliasStore Regressions PASSED (12/12 passed)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
}
