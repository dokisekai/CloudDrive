import CloudDriveContracts
import CloudDriveSupport
//
//  VFSDatabase.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  Virtual File System Local Database (向后兼容门面，底层由模块化 Repositories 驱动)
//

import Foundation
import SQLite3

///// VFS Local Database Manager
public class VFSDatabase {
    public let connection: SQLiteConnection
    public let vaultInfoRepo: VaultInfoRepository
    public let directoryRepo: DirectoryRepository
    public let fileItemRepo: FileItemRepository
    public let vaultSettingsRepo: VaultSettingsRepository
    public let itemAliasRepo: ItemAliasRepository
    public let dbPath: URL
    let fileSlotSchemaLock = NSLock()
    var fileSlotSchemaReady = false
    
    public init(vaultId: String? = nil, directory: URL? = nil) {
        let appDir = directory ?? CloudDrivePaths.sharedDirectory
        let path: URL
        if let vid = vaultId, !vid.isEmpty {
            let folder = directory ?? CloudDrivePaths.vaultDirectory(for: vid)
            try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            path = folder.appendingPathComponent("vfs.db")
            // Old databases are caches. Retain originals, rebuild under an unambiguous namespace.
        } else {
            path = appDir.appendingPathComponent("vfs.db")
        }
        self.dbPath = path
        let conn = SQLiteConnection(dbPath: path)
        self.connection = conn
        self.vaultInfoRepo = VaultInfoRepository(connection: conn)
        self.directoryRepo = DirectoryRepository(connection: conn)
        self.fileItemRepo = FileItemRepository(connection: conn)
        self.vaultSettingsRepo = VaultSettingsRepository(connection: conn)
        self.itemAliasRepo = ItemAliasRepository(connection: conn)
        print("📁 Database path: \(path.path)")
    }
    
    deinit {
        close()
    }
    
    // MARK: - Database Management
    
    public func initialize(vaultId: String, basePath: String) throws {
        print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        print("💾 Initializing database")
        print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        print("   Vault ID: \(vaultId)")
        print("   Base path: \(basePath)")
        
        do {
            if FileManager.default.fileExists(atPath: dbPath.path) {
                print("ℹ️ Database file already exists")
                do {
                    if !connection.isOpen { try connection.openExisting(readOnly: false) }
                    // An initial load may have created just the auxiliary tables.
                    // A read failure must never be interpreted as a vault switch.
                    let hasInfo = try hasVaultInfoTable()
                    if !hasInfo, try hasCoreTables() {
                        throw VFSError.databaseError("Existing VFS has no vault identity")
                    }
                    if hasInfo, let info = try getVaultInfo(), info.vaultId == vaultId {
                        guard try hasCoreTables() else {
                            throw VFSError.databaseError("Incomplete VFS schema")
                        }
                        close()
                        try open()
                        print("✅ Database exists and vault ID matches, skipping initialization")
                        print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
                        print("✅ Database initialization completed (using existing database)")
                        print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
                        return
                    }
                    print("⚠️ Vault ID mismatch, reinitialization required")
                    close()
                    
                    let backupPath = dbPath.path + ".backup.\(Date().timeIntervalSince1970)"
                    try Self.archiveStore(at: dbPath, to: URL(fileURLWithPath: backupPath))
                    print("✅ Old database backed up to: \(backupPath)")
                    
                } catch {
                    // B0-F04（DEF-016）：错误分类——仅损坏类才归档重建，瞬时/IO 错误原样上抛不归档。
                    // sync-specification.md §5.3：损坏才归档（<basename>_corrupted_<ts>.db 语义），
                    // 瞬时错误（IO 抖动 / BUSY / CANTOPEN 等）应重试或报错，绝不静默重建。
                    if Self.isCorruptionError(error) {
                        print("🧨 Database corrupt; archiving and rebuilding per sync-spec §5.3: \(error.localizedDescription)")
                        close()
                        let archiveURL = Self.makeCorruptedArchiveURL(for: dbPath)
                        do {
                            try Self.archiveStore(at: dbPath, to: archiveURL)
                            print("✅ Corrupt database archived to: \(archiveURL.lastPathComponent)")
                        } catch {
                            // 归档失败（磁盘满/只读）：原始损坏 db 原样保留，绝不退化为静默重建（sync-spec §5.3）。
                            print("⚠️ Archive failed (disk full or read-only); original corrupt database preserved: \(error.localizedDescription)")
                            throw VFSError.databaseError(LocalizationCatalog.shared.text("database_archiving_failed_prefix", language: .english) + error.localizedDescription)
                        }
                        // 损坏归档完成 → fall-through 至下方 open() 重建空库（保留原行为）。
                    } else {
                        // 瞬时/IO 类错误：不归档、不重建，原样向上抛，由调用方重试或报错。
                        print("⚠️ Transient database open error (not corruption); propagating without archive or rebuild: \(error.localizedDescription)")
                        close()
                        throw error
                    }
                }
            }
            
            try open()
            print("✅ Step 1/3: Database opened successfully")
            
            try createTables()
            print("✅ Step 2/3: Tables created successfully")
            
            try saveVaultInfo(vaultId: vaultId, basePath: basePath)
            print("✅ Step 3/3: Vault info saved successfully")
            
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            print("✅ Database initialization completed")
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        } catch {
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            print("❌ Database initialization failed: \(error.localizedDescription)")
            print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
            throw error
        }
    }
    
    public func load(vaultId: String, basePath: String) throws {
        print("💾 Loading database...")
        do {
            try open()
            print("✅ Database opened successfully")
            
            guard let info = try getVaultInfo(), info.vaultId == vaultId else {
                print("❌ Vault ID mismatch")
                throw VFSError.databaseError("Vault ID mismatch")
            }
            print("✅ Vault info validated successfully")
        } catch {
            print("❌ Database load failed: \(error)")
            throw VFSError.databaseError("Database load failed: \(error.localizedDescription)")
        }
    }
    
    public func open() throws {
        print("   🔓 Opening database...")
        guard FileManager.default.fileExists(atPath: dbPath.path) ||
                !["-wal", "-shm"].contains(where: { FileManager.default.fileExists(atPath: dbPath.path + $0) }) else {
            throw VFSError.databaseError("Missing VFS database with remaining WAL/SHM files")
        }
        let dbDir = dbPath.deletingLastPathComponent()
        if !FileManager.default.fileExists(atPath: dbDir.path) {
            try FileManager.default.createDirectory(at: dbDir, withIntermediateDirectories: true, attributes: nil)
        }
        try connection.open()
        try? vaultSettingsRepo.ensureTableExists()
        try itemAliasRepo.ensureTableExists()
        try ensureCreateAcceptanceTableExists()
        try ensureFileSlotTables()
        try backfillItemIdentities()
        print("   ✅ SQLite database opened (DELETE mode)")
    }

    /// 升级前已经暴露给 Finder 的 VFS 行使用原始内部键作为稳定身份。
    /// 回填必须在任何新对象登记前完成，否则老对象删除后同键重建会再次分配原始 ID。
    /// 每次打开按 current_id 补缺，兼容中断后的部分回填；已有身份和 alias 均不改写。
    private func backfillItemIdentities() throws {
        try connection.withTransaction {
            let handle = try connection.getHandle()
            for table in [DatabaseTable.directories, .files] {
                let tableName = table.rawValue
                let existsStatement = try SQLiteStatement(
                    db: handle,
                    sql: "SELECT 1 FROM sqlite_master WHERE type='table' AND name=? LIMIT 1;"
                )
                existsStatement.bindText(tableName, at: 1)
                let existsCode = existsStatement.step()
                guard existsCode != SQLITE_DONE else { continue }
                guard existsCode == SQLITE_ROW else {
                    let message = String(cString: sqlite3_errmsg(handle))
                    throw DatabaseError.stepFailed(sql: "Check VFS table before identity backfill", code: existsCode, message: message)
                }

                let sql = """
                SELECT id FROM \(tableName)
                WHERE NOT EXISTS (SELECT 1 FROM item_identities WHERE current_id=\(tableName).id);
                """
                let statement = try SQLiteStatement(db: handle, sql: sql)
                var ids: [String] = []
                while true {
                    let code = statement.step()
                    if code == SQLITE_DONE { break }
                    guard code == SQLITE_ROW else {
                        let message = String(cString: sqlite3_errmsg(handle))
                        statement.reset()
                        throw DatabaseError.stepFailed(sql: sql, code: code, message: message)
                    }
                    ids.append(statement.columnText(at: 0))
                }
                for id in ids {
                    try itemAliasRepo.registerItemIdentity(for: id, forceNew: false)
                }
            }
        }
    }
    
    public func close() {
        connection.close()
        fileSlotSchemaLock.withLock { fileSlotSchemaReady = false }
        print("   🔒 Database closed")
    }

    // MARK: - Corruption Classification (B0-F04 / DEF-016)

    /// Called after closing the connection. Move the main file last. Never
    /// open a replacement database after a partial or failed archive.
    static func archiveStore(at source: URL, to destination: URL) throws {
        let fm = FileManager.default
        let suffixes = ["-wal", "-shm", ""]
        guard !suffixes.contains(where: { fm.fileExists(atPath: destination.path + $0) }) else {
            throw VFSError.databaseError("VFS archive destination already exists")
        }
        var moved: [String] = []
        do {
            for suffix in suffixes where suffix.isEmpty || fm.fileExists(atPath: source.path + suffix) {
                try fm.moveItem(atPath: source.path + suffix, toPath: destination.path + suffix)
                moved.append(suffix)
            }
        } catch {
            for suffix in moved.reversed() {
                try fm.moveItem(atPath: destination.path + suffix, toPath: source.path + suffix)
            }
            throw error
        }
    }

    private func hasVaultInfoTable() throws -> Bool {
        let stmt = try SQLiteStatement(db: try connection.getHandle(), sql:
            "SELECT 1 FROM sqlite_master WHERE type='table' AND name='vault_info';")
        switch stmt.step() {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw VFSError.databaseError("Cannot inspect vault_info schema")
        }
    }

    /// 判定数据库错误是否属于「损坏类」（sync-specification.md §5.3）。
    /// 仅损坏类错误才允许走归档重建路径；瞬时/IO 类错误应原样向上抛，由调用方重试或报错。
    /// 损坏类 primary code：SQLITE_CORRUPT(11) / SQLITE_NOTADB(26) / SQLITE_FORMAT(24)。
    /// 扩展码高位为 vfs 层信息，用 `& 0xFF` 归一到 primary code 后判断。
    /// prepareFailed 与 stepFailed 同为 SQLiteStatement 执行期错误：header 损坏
    /// （NOTADB）既可能在 prepare 阶段也可能在 step 阶段暴露，两者都必须参与损坏判定，
    /// 否则归档重建路径会被「瞬时错误」分支错误吞掉（DEF-016 fail-closed 回归）。
    private static func isCorruptionError(_ error: Error) -> Bool {
        guard let dbError = error as? DatabaseError else { return false }
        let code: Int32
        switch dbError {
        case .connectionFailed(_, let c, _), .stepFailed(_, let c, _), .prepareFailed(_, let c, _):
            code = c
        case .corrupted:
            return true
        case .notOpened, .recordNotFound:
            return false
        }
        let primary = code & 0xFF
        return primary == SQLITE_CORRUPT || primary == SQLITE_NOTADB || primary == SQLITE_FORMAT
    }

    /// 生成损坏归档路径：`<dir>/vfs_corrupted_<yyyyMMdd_HHmmss>.db`。
    /// 对照 sync-specification.md §5.3（sync_v2_corrupted_<ts>.db 语义，VFS db 对应 vfs 变体）。
    /// 同秒碰撞时按 +1s 递增避开（保持 yyyyMMdd_HHmmss 正则形态）。
    private static func makeCorruptedArchiveURL(for dbURL: URL) -> URL {
        let dir = dbURL.deletingLastPathComponent()
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyyMMdd_HHmmss"
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone.current
        let now = Date()
        var candidate = dir.appendingPathComponent("vfs_corrupted_\(formatter.string(from: now)).db")
        var bump = 0
        while FileManager.default.fileExists(atPath: candidate.path) {
            bump += 1
            if bump > 10 { break }  // 极端连续同秒碰撞：放弃避让，交由 moveItem 报错走归档失败分支
            let bumped = Date(timeIntervalSince1970: now.timeIntervalSince1970 + Double(bump))
            candidate = dir.appendingPathComponent("vfs_corrupted_\(formatter.string(from: bumped)).db")
        }
        return candidate
    }

    private func createTables() throws {
        print("   📋 Creating tables...")
        var count = 0
        let allTables: [DatabaseTable] = [.vaultInfo, .directories, .files, .vaultSettings]
        for table in allTables {
            for sql in table.createSchemaStatements {
                try connection.execute(sql: sql)
                count += 1
                print("   ✅ Table/index \(count) created successfully")
            }
        }
    }
    
    // MARK: - Vault Info
    
    private func saveVaultInfo(vaultId: String, basePath: String) throws {
        print("   💾 Saving vault info...")
        try vaultInfoRepo.saveVaultInfo(vaultId: vaultId, basePath: basePath)
        print("   ✅ Vault info saved")
    }
    
    public func getVaultInfo() throws -> (vaultId: String, basePath: String)? {
        try vaultInfoRepo.getVaultInfo()
    }
    
    // MARK: - Directory Operations
    
    public func insertDirectory(id: String, name: String, parentId: String?, encryptedId: String, remotePath: String, modifiedAt: Date? = nil) throws {
        try connection.withTransaction {
            let isNewObject = try directoryRepo.getDirectory(id: id) == nil
            try itemAliasRepo.registerItemIdentity(for: id, forceNew: isNewObject)
            try directoryRepo.insertDirectory(id: id, name: name, parentId: parentId, encryptedId: encryptedId, remotePath: remotePath, modifiedAt: modifiedAt)
        }
    }
    
    /// Publish exactly one journal-pinned UUID and stable Finder ID. Existing
    /// rows are retries only if this exact token already owns them.
    public func insertDirectoryCreateAcceptance(id: String, name: String, parentId: String, remotePath: String,
        modifiedAt: Date, expectedStableId: String, token: String, priorDeleteToken: String?, priorMoveToken: String? = nil) throws -> String {
        guard UUID(uuidString: id) != nil, expectedStableId.hasPrefix("fp_"), !token.isEmpty else {
            throw VFSError.databaseError("Invalid accepted directory identity")
        }
        try ensureFileSlotTables()
        return try connection.withTransaction {
            try ensureCreateAcceptanceTableExists()
            let h = try connection.getHandle()
            let q = try SQLiteStatement(db: h, sql: "SELECT stable_id,object_id FROM create_acceptance_tokens WHERE token=?;")
            q.bindText(token, at: 1)
            let rc=q.step()
            if rc==SQLITE_ROW {
                guard q.columnText(at:0)==expectedStableId, q.columnText(at:1)==id,
                      let row=try directoryRepo.getDirectory(id:id), row.name.utf8.elementsEqual(name.utf8),
                      row.parentId==parentId,row.remotePath==remotePath,row.encryptedId==id,
                      try itemAliasRepo.stableIdentifier(for:id)==expectedStableId else {
                    throw VFSError.databaseError("Directory create token does not own the exact row")
                }
                return expectedStableId
            }
            guard rc==SQLITE_DONE, try !hasItemOrIdentity(id: id), try !isHiddenDirectoryDeleteEntry(id) else {
                throw VFSError.databaseError("Directory create UUID already belongs to another owner")
            }
            try validateDirectoryCreateSlot(id:id,stableId:expectedStableId,parentId:parentId,name:name,remotePath:remotePath,priorDeleteToken:priorDeleteToken)
            try validateDirectoryMoveSlotPredecessor(id:id,stableId:expectedStableId,parentId:parentId,name:name,path:remotePath,priorMoveToken:priorMoveToken)
            try itemAliasRepo.registerItemIdentity(for:id,forceNew:true,expectedStableId:expectedStableId)
            try directoryRepo.insertDirectory(id:id,name:name,parentId:parentId,encryptedId:id,remotePath:remotePath,modifiedAt:modifiedAt)
            let insertion=try SQLiteStatement(db:h,sql:"INSERT INTO create_acceptance_tokens(token,stable_id,object_id,created_at) VALUES(?,?,?,?);")
            insertion.bindText(token,at:1);insertion.bindText(expectedStableId,at:2);insertion.bindText(id,at:3)
            insertion.bindDouble(Date().timeIntervalSince1970,at:4)
            guard insertion.step()==SQLITE_DONE else {throw VFSError.databaseError("Cannot persist directory create identity")}
            return expectedStableId
        }
    }

    public func getDirectory(id: String) throws -> VirtualDirectory? {
        try directoryRepo.getDirectory(id: id)
    }
    
    public func getAllDescendantFileIds(directoryId: String) throws -> [String] {
        try directoryRepo.getAllDescendantFileIds(directoryId: directoryId)
    }
    
    public func deleteDirectory(id: String, preservingIdentityForRekey: Bool = false) throws {
        try connection.withTransaction {
            if !preservingIdentityForRekey {
                let subtreeIds = try subtreeItemIds(directoryId: id)
                for child in subtreeIds { try retireFileSlotOwner(id: child, preservingIdentityForRekey: false) }
                try itemAliasRepo.retireItemIdentities(forCurrentIds: subtreeIds)
                try retireCreateAcceptanceTokens(forObjectIds: subtreeIds)
            }
            try directoryRepo.deleteDirectory(id: id)
        }
    }
    
    public func moveDirectory(oldId: String, newId: String, newName: String, newParentId: String, newRemotePath: String) throws {
        try directoryRepo.moveDirectory(oldId: oldId, newId: newId, newName: newName, newParentId: newParentId, newRemotePath: newRemotePath)
    }
    
    // MARK: - File Operations
    
    public func insertFile(id: String, name: String, parentId: String, size: Int64, encryptedName: String, remotePath: String, modifiedAt: Date? = nil) throws {
        try connection.withTransaction {
            try verifyExistingManagedFileWrite(id: id, parentId: parentId, name: name, remotePath: remotePath)
            let isNewObject = try fileItemRepo.getFile(id: id) == nil
            try itemAliasRepo.registerItemIdentity(for: id, forceNew: isNewObject)
            try fileItemRepo.insertFile(id: id, name: name, parentId: parentId, size: size, encryptedName: encryptedName, remotePath: remotePath, modifiedAt: modifiedAt)
        }
    }

    private func ensureCreateAcceptanceTableExists() throws {
        try connection.execute(sql: """
        CREATE TABLE IF NOT EXISTS create_acceptance_tokens (
            token TEXT PRIMARY KEY,
            stable_id TEXT NOT NULL UNIQUE,
            object_id TEXT NOT NULL UNIQUE,
            created_at REAL NOT NULL
        );
        """)
    }

    private func retireCreateAcceptanceTokens(forObjectIds objectIds: [String]) throws {
        guard !objectIds.isEmpty else { return }
        try ensureCreateAcceptanceTableExists()
        let handle = try connection.getHandle()
        for objectId in objectIds {
            let delete = try SQLiteStatement(db: handle, sql: """
                DELETE FROM create_acceptance_tokens WHERE object_id = ?;
                """)
            delete.bindText(objectId, at: 1)
            let code = delete.step()
            guard code == SQLITE_DONE else {
                let detail = String(cString: sqlite3_errmsg(handle))
                throw VFSError.databaseError("Cannot retire VFS create acceptance token (SQLite \(code): \(detail))")
            }
        }
    }

    /// Atomically register a preallocated create identity and its VFS row.
    /// Replay is accepted only when the durable token, stable identity, current
    /// object key and complete accepted snapshot all match. Existing untokened
    /// rows are independent objects and are never upserted.
    @discardableResult
    public func insertCreateAcceptance(
        id: String, name: String, parentId: String, size: Int64,
        remotePath: String, modifiedAt: Date,
        expectedStableId: String, token: String
    ) throws -> String {
        try connection.withTransaction {
            try ensureCreateAcceptanceTableExists()
            let handle = try connection.getHandle()
            let tokenQuery = try SQLiteStatement(db: handle, sql: """
                SELECT stable_id, object_id FROM create_acceptance_tokens WHERE token = ? LIMIT 1;
                """)
            tokenQuery.bindText(token, at: 1)
            let tokenCode = tokenQuery.step()
            let tokenRow: (stableId: String, objectId: String)?
            switch tokenCode {
            case SQLITE_ROW:
                tokenRow = (tokenQuery.columnText(at: 0), tokenQuery.columnText(at: 1))
            case SQLITE_DONE:
                tokenRow = nil
            default:
                throw VFSError.databaseError("Cannot inspect VFS create acceptance token")
            }
            if let tokenRow {
                guard tokenRow.stableId == expectedStableId, tokenRow.objectId == id else {
                    throw VFSError.databaseError("VFS create acceptance token ownership mismatch")
                }
            }

            if let existing = try fileItemRepo.getFile(id: id) {
                guard tokenRow != nil,
                      existing.name == name,
                      existing.parentId == parentId,
                      existing.size == size,
                      existing.remotePath == remotePath,
                      existing.modifiedAt.timeIntervalSince1970 == modifiedAt.timeIntervalSince1970,
                      try itemAliasRepo.stableIdentifier(for: id) == expectedStableId else {
                    throw VFSError.databaseError("VFS create key is independently owned")
                }
                try registerFileSlotCreateOwner(id: id, stableId: expectedStableId, parentId: parentId, name: name, remotePath: remotePath)
                return expectedStableId
            }
            guard tokenRow == nil else {
                throw VFSError.databaseError("VFS create acceptance token has no owned row")
            }

            let identity = try SQLiteStatement(db: handle, sql: """
                SELECT stable_id, current_id FROM item_identities
                WHERE stable_id = ? OR current_id = ? LIMIT 1;
                """)
            identity.bindText(expectedStableId, at: 1)
            identity.bindText(id, at: 2)
            guard identity.step() == SQLITE_DONE else {
                throw VFSError.databaseError("Preallocated VFS identity is already owned")
            }

            guard try directoryRepo.getDirectory(id: id) == nil else {
                throw VFSError.databaseError("VFS create key is owned by a directory")
            }

            // Retire stale object_id claims left behind after deletion (legacy versions)
            // or rename/rekey (preservingIdentityForRekey moved oldStableId to a new key).
            // Never steal an existing stable_id.
            let staleQuery = try SQLiteStatement(db: handle, sql: """
                SELECT token, stable_id, object_id FROM create_acceptance_tokens
                WHERE object_id = ? OR stable_id = ?;
                """)
            staleQuery.bindText(id, at: 1)
            staleQuery.bindText(expectedStableId, at: 2)
            var staleTokensToRetire: [(token: String, stableId: String, objectId: String)] = []
            while true {
                let code = staleQuery.step()
                if code == SQLITE_DONE { break }
                guard code == SQLITE_ROW else {
                    let detail = String(cString: sqlite3_errmsg(handle))
                    throw VFSError.databaseError("Cannot inspect prior VFS create acceptance tokens (SQLite \(code): \(detail))")
                }
                let oldToken = staleQuery.columnText(at: 0)
                let oldStableId = staleQuery.columnText(at: 1)
                let oldObjectId = staleQuery.columnText(at: 2)
                if oldStableId == expectedStableId {
                    throw VFSError.databaseError("Preallocated VFS stable identity already has an acceptance token")
                }
                if oldObjectId == id {
                    staleTokensToRetire.append((oldToken, oldStableId, oldObjectId))
                }
            }
            for stale in staleTokensToRetire {
                let deleteStale = try SQLiteStatement(db: handle, sql: """
                    DELETE FROM create_acceptance_tokens
                    WHERE token = ? AND stable_id = ? AND object_id = ?;
                    """)
                deleteStale.bindText(stale.token, at: 1)
                deleteStale.bindText(stale.stableId, at: 2)
                deleteStale.bindText(stale.objectId, at: 3)
                let code = deleteStale.step()
                guard code == SQLITE_DONE else {
                    let detail = String(cString: sqlite3_errmsg(handle))
                    throw VFSError.databaseError("Cannot retire stale VFS create acceptance token (SQLite \(code): \(detail))")
                }
            }

            try itemAliasRepo.registerItemIdentity(
                for: id, forceNew: true, expectedStableId: expectedStableId)
            try fileItemRepo.insertFile(
                id: id, name: name, parentId: parentId, size: size,
                encryptedName: name, remotePath: remotePath, modifiedAt: modifiedAt)
            try registerFileSlotCreateOwner(id: id, stableId: expectedStableId, parentId: parentId, name: name, remotePath: remotePath)
            let insertToken = try SQLiteStatement(db: handle, sql: """
                INSERT INTO create_acceptance_tokens(token, stable_id, object_id, created_at)
                VALUES (?,?,?,?);
                """)
            insertToken.bindText(token, at: 1)
            insertToken.bindText(expectedStableId, at: 2)
            insertToken.bindText(id, at: 3)
            insertToken.bindDouble(Date().timeIntervalSince1970, at: 4)
            let insertCode = insertToken.step()
            guard insertCode == SQLITE_DONE else {
                let detail = String(cString: sqlite3_errmsg(handle))
                throw VFSError.databaseError("Cannot persist VFS create acceptance token (SQLite \(insertCode): \(detail))")
            }
            return expectedStableId
        }
    }
    
    /// True only for the exact VFS acceptance token. An independently existing
    /// row at the same key is not evidence that this acceptance published it.
    public func hasCreateAcceptanceAnchor(token: String, objectId: String,
                                          stableId: String) throws -> Bool {
        let statement = try SQLiteStatement(db: try connection.getHandle(), sql: """
            SELECT 1 FROM create_acceptance_tokens
            WHERE token = ? AND object_id = ? AND stable_id = ? LIMIT 1;
            """)
        statement.bindText(token, at: 1)
        statement.bindText(objectId, at: 2)
        statement.bindText(stableId, at: 3)
        let code = statement.step()
        if code == SQLITE_ROW { return true }
        guard code == SQLITE_DONE else {
            throw VFSError.databaseError("Cannot inspect VFS create acceptance ownership")
        }
        return false
    }

    public func hasItemOrIdentity(id: String) throws -> Bool {
        let statement = try SQLiteStatement(db: try connection.getHandle(), sql: """
            SELECT 1 FROM files WHERE id = ?
            UNION ALL SELECT 1 FROM directories WHERE id = ?
            UNION ALL SELECT 1 FROM item_identities WHERE current_id = ?
            LIMIT 1;
            """)
        statement.bindText(id, at: 1)
        statement.bindText(id, at: 2)
        statement.bindText(id, at: 3)
        switch statement.step() {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw VFSError.databaseError("Cannot inspect VFS item key ownership")
        }
    }

    public func hasCoreTables() throws -> Bool {
        // Same lazy-open contract as liveNonRootItemCount/hasLiveItem: getHandle()
        // opens the database on demand, so a not-yet-opened connection must not be
        // misreported as "no core tables" (the original no such table: files root cause).
        let statement = try SQLiteStatement(
            db: try connection.getHandle(),
            sql: "SELECT COUNT(*) FROM sqlite_master WHERE type='table' AND name IN ('files','directories');"
        )
        let code = statement.step()
        guard code == SQLITE_ROW else {
            throw VFSError.databaseError("Cannot inspect VFS schema tables")
        }
        return statement.columnInt64(at: 0) == 2
    }

    public func hasDiagnosticTables() throws -> Bool {
        guard try hasCoreTables() else { return false }
        let statement = try SQLiteStatement(db: try connection.getHandle(), sql: """
            SELECT COUNT(*) FROM sqlite_master WHERE type='table'
            AND name IN ('vault_info','item_identities','create_acceptance_tokens');
            """)
        guard statement.step() == SQLITE_ROW else { throw VFSError.databaseError("Cannot inspect VFS ownership tables") }
        return statement.columnInt64(at: 0) == 3
    }

    public func liveNonRootItemCount() throws -> Int64 {
        let statement = try SQLiteStatement(
            db: try connection.getHandle(),
            sql: "SELECT (SELECT COUNT(*) FROM files) + (SELECT COUNT(*) FROM directories WHERE id <> 'ROOT');"
        )
        let code = statement.step()
        guard code == SQLITE_ROW else {
            throw VFSError.databaseError("Cannot count live VFS items")
        }
        return statement.columnInt64(at: 0)
    }

    /// Snapshot only for skipping present objects during diagnostic sweeps.
    /// A missing ID is never deletion authority: callers recheck the exact
    /// live row and queue/WAL before performing any repair.
    public func liveItemIDs() throws -> Set<String> {
        let q=try SQLiteStatement(db:try connection.getHandle(),sql:"SELECT id FROM files UNION SELECT id FROM directories;")
        var ids=Set<String>()
        while true {
            let rc=q.step()
            if rc==SQLITE_DONE{return ids}
            guard rc==SQLITE_ROW else{throw VFSError.databaseError("Cannot snapshot live VFS item identities")}
            ids.insert(q.columnText(at:0))
        }
    }

    public func hasLiveItem(id: String) throws -> Bool {
        let statement = try SQLiteStatement(db: try connection.getHandle(), sql: """
            SELECT 1 FROM files WHERE id = ?
            UNION ALL SELECT 1 FROM directories WHERE id = ?
            LIMIT 1;
            """)
        statement.bindText(id, at: 1)
        statement.bindText(id, at: 2)
        switch statement.step() {
        case SQLITE_ROW: return true
        case SQLITE_DONE: return false
        default: throw VFSError.databaseError("Cannot inspect VFS live item ownership")
        }
    }

    /// Returns the owning stable_id if `item_identities.current_id == id` exists
    /// while neither `files` nor `directories` contains `id`.
    public func hasOrphanedItemIdentity(id: String) throws -> String? {
        try itemAliasRepo.ensureTableExists()
        let statement = try SQLiteStatement(db: try connection.getHandle(), sql: """
            SELECT i.stable_id FROM item_identities i
            WHERE i.current_id = ?
              AND NOT EXISTS (SELECT 1 FROM files f WHERE f.id = i.current_id)
              AND NOT EXISTS (SELECT 1 FROM directories d WHERE d.id = i.current_id)
            LIMIT 1;
            """)
        statement.bindText(id, at: 1)
        let code = statement.step()
        if code == SQLITE_ROW { return statement.columnText(at: 0) }
        guard code == SQLITE_DONE else {
            throw VFSError.databaseError("Cannot inspect orphaned VFS identity")
        }
        return nil
    }

    public func orphanedItemIdentities() throws -> [(stableId: String, currentId: String)] {
        let statement = try SQLiteStatement(db: try connection.getHandle(), sql: """
            SELECT i.stable_id, i.current_id FROM item_identities i
            WHERE i.current_id IS NOT NULL
              AND NOT EXISTS (SELECT 1 FROM files f WHERE f.id = i.current_id)
              AND NOT EXISTS (SELECT 1 FROM directories d WHERE d.id = i.current_id);
            """)
        var results: [(stableId: String, currentId: String)] = []
        while true {
            let code = statement.step()
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else {
                throw VFSError.databaseError("Cannot list orphaned VFS identities")
            }
            results.append((statement.columnText(at: 0), statement.columnText(at: 1)))
        }
        return results
    }

    public func orphanedCreateAcceptanceTokens() throws -> [(token: String, stableId: String, objectId: String)] {
        let statement = try SQLiteStatement(db: try connection.getHandle(), sql: """
            SELECT t.token, t.stable_id, t.object_id FROM create_acceptance_tokens t
            WHERE NOT EXISTS (SELECT 1 FROM files f WHERE f.id = t.object_id)
              AND NOT EXISTS (SELECT 1 FROM directories d WHERE d.id = t.object_id)
              AND NOT EXISTS (SELECT 1 FROM item_identities i WHERE i.current_id = t.object_id);
            """)
        var results: [(token: String, stableId: String, objectId: String)] = []
        while true {
            let code = statement.step()
            if code == SQLITE_DONE { break }
            guard code == SQLITE_ROW else {
                throw VFSError.databaseError("Cannot list orphaned create acceptance tokens")
            }
            results.append((statement.columnText(at: 0), statement.columnText(at: 1), statement.columnText(at: 2)))
        }
        return results
    }

    /// Retire (set current_id=NULL, preserving stable_id) only if neither files nor directories owns currentId.
    @discardableResult
    public func retireOrphanedItemIdentity(stableId: String, currentId: String) throws -> Bool {
        try connection.withTransaction {
            guard try !hasLiveItem(id: currentId) else { return false }
            let handle = try connection.getHandle()
            let stmt = try SQLiteStatement(db: handle, sql: """
                UPDATE item_identities SET current_id = NULL
                WHERE stable_id = ? AND current_id = ?;
                """)
            stmt.bindText(stableId, at: 1)
            stmt.bindText(currentId, at: 2)
            let code = stmt.step()
            guard code == SQLITE_DONE else {
                let detail = String(cString: sqlite3_errmsg(handle))
                throw VFSError.databaseError("Cannot retire orphaned VFS identity (SQLite \(code): \(detail))")
            }
            return sqlite3_changes(handle) > 0
        }
    }

    /// Delete a create_acceptance_tokens row only if no file, directory, or current identity owns objectId.
    @discardableResult
    public func retireOrphanedCreateAcceptanceToken(token: String, stableId: String, objectId: String) throws -> Bool {
        try connection.withTransaction {
            guard try !hasItemOrIdentity(id: objectId) else { return false }
            let handle = try connection.getHandle()
            let stmt = try SQLiteStatement(db: handle, sql: """
                DELETE FROM create_acceptance_tokens
                WHERE token = ? AND stable_id = ? AND object_id = ?;
                """)
            stmt.bindText(token, at: 1)
            stmt.bindText(stableId, at: 2)
            stmt.bindText(objectId, at: 3)
            let code = stmt.step()
            guard code == SQLITE_DONE else {
                let detail = String(cString: sqlite3_errmsg(handle))
                throw VFSError.databaseError("Cannot retire orphaned create acceptance token (SQLite \(code): \(detail))")
            }
            return sqlite3_changes(handle) > 0
        }
    }

    public func getFile(id: String) throws -> VirtualFile? {
        try fileItemRepo.getFile(id: id)
    }
    
    public func deleteFile(id: String, preservingIdentityForRekey: Bool = false) throws {
        try connection.withTransaction {
            try retireFileSlotOwner(id: id, preservingIdentityForRekey: preservingIdentityForRekey)
            if !preservingIdentityForRekey {
                try itemAliasRepo.retireItemIdentities(forCurrentIds: [id])
                try retireCreateAcceptanceTokens(forObjectIds: [id])
            }
            try fileItemRepo.deleteFile(id: id)
        }
    }

    /// 远端上传已确认后的 VFS 换键。旧行删除、目标 upsert 与稳定身份迁移必须
    /// 同生共死；completion receipt 重放时，只有首次上传携带的稳定身份才能证明幂等。
    /// 若上传在途已发生 S→M，用户后继 M 保留为当前对象，临时 T 只登记 T→M，
    /// 绝不能覆盖既有 S→M 或把旧上传名称/父目录重新发布成当前状态。
    @discardableResult
    public func reconcileUploadedItem(oldId: String, item: VirtualFileItem, expectedSourceStableId: String? = nil) throws -> UploadReconciliationResult {
        return try connection.withTransaction {
            func currentItem(id: String) throws -> VirtualFileItem? {
                if item.isDirectory {
                    guard let directory = try directoryRepo.getDirectory(id: id) else { return nil }
                    return VirtualFileItem(id: directory.id, name: directory.name, isDirectory: true,
                                           size: 0, modifiedAt: directory.modifiedAt,
                                           parentId: directory.parentId ?? item.parentId,
                                           syncStatus: id == item.id ? item.syncStatus : .pendingMove,
                                           remotePath: directory.remotePath, etag: item.etag)
                }
                guard let file = try fileItemRepo.getFile(id: id) else { return nil }
                return VirtualFileItem(id: file.id, name: file.name, isDirectory: false,
                                       size: file.size, modifiedAt: file.modifiedAt, parentId: file.parentId,
                                       syncStatus: id == item.id ? item.syncStatus : .pendingMove,
                                       remotePath: file.remotePath, etag: item.etag)
            }

            if !item.isDirectory, let path = item.remotePath,
               let localOwner = try managedFileReceiptOwner(oldId: oldId, stableId: expectedSourceStableId, remotePath: path) {
                guard var current = try currentItem(id: localOwner) else { throw VFSError.databaseError("Managed receipt local owner missing") }
                current.syncStatus = try isHiddenFileOwner(localOwner) ? .pendingDelete : (current.remotePath == path ? item.syncStatus : .pendingMove)
                // No rekey to the canonical ciphertext-derived file ID. The
                // old hidden row still owns its receipt; a newer visible row
                // at the same physical path must remain untouched.
                return UploadReconciliationResult(currentItem: current, didReconcile: false, sourceKeyReused: false)
            }

            // 身份读取、重放判定与换键必须处于同一个 BEGIN IMMEDIATE 事务。
            let targetRowAlreadyExists = try currentItem(id: item.id) != nil
            let resolvedSourceId = try itemAliasRepo.resolveCurrentIdentifier(oldId)
            let resolvedTargetId = try itemAliasRepo.resolveCurrentIdentifier(item.id)
            let targetHasPersistentIdentity = targetRowAlreadyExists || resolvedTargetId != item.id

            // 同键旧回执没有任何可证明的当前行或换键链时，禁止把已删除/未知对象
            // 重新插入 VFS。S→M 后 T==S 的正常情形会沿 alias 解析到 M，不在此列。
            if expectedSourceStableId == nil, oldId == item.id, !targetRowAlreadyExists,
               resolvedSourceId == oldId, resolvedTargetId == oldId {
                throw VFSError.databaseError("Upload receipt source item is missing")
            }

            if let expectedSourceStableId {
                // 稳定身份是回执唯一所有权凭据。即使新对象已复用 S 并遮蔽 S→M，
                // 仍可直接定位原对象当前的 M/T，而不是从复用键反推或误判失败。
                let confirmedCurrentId = try itemAliasRepo.resolve(expectedSourceStableId)
                guard let current = try currentItem(id: confirmedCurrentId) else {
                    throw VFSError.databaseError("Upload receipt current item is missing")
                }
                let sourceKeyReused = resolvedSourceId != confirmedCurrentId
                if oldId == item.id, sourceKeyReused {
                    // T==S 且当前 S 已属于新对象。确认项没有独立临时键可删除；
                    // 新 S 的行、身份和缓存必须原样保留，只返回原对象当前 M。
                    return UploadReconciliationResult(
                        currentItem: current, didReconcile: false, sourceKeyReused: true)
                }
                if resolvedTargetId == confirmedCurrentId, targetHasPersistentIdentity {
                    return UploadReconciliationResult(
                        currentItem: current, didReconcile: false,
                        sourceKeyReused: sourceKeyReused)
                }
                if targetRowAlreadyExists, resolvedTargetId == item.id, confirmedCurrentId != item.id {
                    // Queue uploads are remote-only: a live T already present at
                    // first coordination is not proof of our temporary row. Never
                    // delete a different object or retire/rebind its Finder ID.
                    throw VFSError.databaseError("Upload receipt target item is independently owned")
                }
                if confirmedCurrentId != oldId {
                    // 用户后继已经换键。T 只是旧上传的临时物化，删除并退役其身份，
                    // 保留 confirmedCurrentId 的行、稳定身份与既有 S→M 链。
                    if item.isDirectory {
                        try deleteDirectory(id: item.id)
                    } else {
                        try deleteFile(id: item.id)
                    }
                    try itemAliasRepo.recordRetiredAlias(from: item.id, toCurrentTargetId: confirmedCurrentId)
                    return UploadReconciliationResult(
                        currentItem: current, didReconcile: true,
                        sourceKeyReused: sourceKeyReused)
                }
                // confirmedCurrentId == oldId：仍是首次正常 S→T，落到下方原子换键。
            } else {
                let sourceStableId = try itemAliasRepo.stableIdentifier(for: resolvedSourceId)
                // 无身份旧 receipt 遇到当前键遮蔽任一旧 alias 链时必须失败关闭。
                guard try !itemAliasRepo.currentIdentityShadowsAlias(from: oldId) else {
                    throw VFSError.databaseError("Legacy upload receipt source identity is ambiguous")
                }
                if resolvedSourceId == resolvedTargetId, targetHasPersistentIdentity,
                   sourceStableId == (try itemAliasRepo.stableIdentifier(for: resolvedTargetId)) {
                    guard let current = try currentItem(id: resolvedTargetId) else {
                        throw VFSError.databaseError("Legacy upload receipt current item is missing")
                    }
                    return UploadReconciliationResult(currentItem: current, didReconcile: false, sourceKeyReused: false)
                }
                if targetRowAlreadyExists, resolvedTargetId == item.id, resolvedSourceId != item.id {
                    throw VFSError.databaseError("Legacy upload receipt target item is independently owned")
                }
            }

            if resolvedSourceId != oldId {
                // S→M 是用户已接受的后继换键。删除上传物化的临时 T 并退役其临时身份，
                // 保留 M 行、S→M 与 M 的稳定身份；内部 T 引用只沿 T→M 收敛。
                guard let current = try currentItem(id: resolvedSourceId) else {
                    throw VFSError.databaseError("Upload successor item is missing")
                }
                if item.isDirectory {
                    try deleteDirectory(id: item.id)
                } else {
                    try deleteFile(id: item.id)
                }
                try itemAliasRepo.recordRetiredAlias(from: item.id, toCurrentTargetId: resolvedSourceId)
                return UploadReconciliationResult(currentItem: current, didReconcile: true, sourceKeyReused: false)
            }

            if item.isDirectory {
                try deleteDirectory(id: resolvedSourceId, preservingIdentityForRekey: true)
                try insertDirectory(id: item.id, name: item.name, parentId: item.parentId,
                                    encryptedId: item.id, remotePath: item.remotePath ?? item.id,
                                    modifiedAt: item.modifiedAt)
            } else {
                try deleteFile(id: resolvedSourceId, preservingIdentityForRekey: true)
                try insertFile(id: item.id, name: item.name, parentId: item.parentId,
                               size: item.size, encryptedName: item.name,
                               remotePath: item.remotePath ?? item.id, modifiedAt: item.modifiedAt)
            }
            // 空目标的身份由本次 insert 临时登记，可安全丢弃；预存在目标的身份已独立发布，
            // 必须退役保留，禁止旧 Finder 引用指向换入对象。
            try recordItemAlias(from: resolvedSourceId, to: item.id, discardTargetIdentity: !targetRowAlreadyExists)
            return UploadReconciliationResult(currentItem: item, didReconcile: true, sourceKeyReused: false)
        }
    }

    // MARK: - File Provider 稳定标识

    public func recordItemAlias(from sourceId: String, to targetId: String, discardTargetIdentity: Bool = false) throws {
        try itemAliasRepo.recordAlias(from: sourceId, to: targetId, discardTargetIdentity: discardTargetIdentity)
    }

    public func hasItemAlias(from id: String) throws -> Bool {
        try itemAliasRepo.hasAlias(from: id)
    }

    public func resolveItemIdentifier(_ id: String) throws -> String {
        try itemAliasRepo.resolve(id)
    }

    public func resolveCurrentItemIdentifier(_ id: String) throws -> String {
        try itemAliasRepo.resolveCurrentIdentifier(id)
    }

    public func resolveLegacyItemIdentifier(_ id: String) throws -> String {
        try itemAliasRepo.resolveLegacyIdentifier(id)
    }

    public func stableItemIdentifier(for id: String) throws -> String {
        try itemAliasRepo.stableIdentifier(for: id)
    }

    public func finderRetirements(after revision: Int64) throws -> (ids: [String], revision: Int64) {
        try open()
        return try itemAliasRepo.finderRetirements(after: revision)
    }

    public func isRetiredItemIdentifier(_ id: String) throws -> Bool {
        try itemAliasRepo.isRetired(id)
    }

    /// 返回目录自身及全部子孙目录/文件 ID，供 DirectMapping 目录换键时保存整棵标识链。
    public func subtreeItemIds(directoryId: String) throws -> [String] {
        try open()
        let db = try connection.getHandle()
        let sql = """
        WITH RECURSIVE subtree(id) AS (
            SELECT id FROM directories WHERE id=?
            UNION
            SELECT d.id FROM directories d JOIN subtree s ON d.parent_id=s.id
        )
        SELECT id FROM subtree
        UNION
        SELECT f.id FROM files f JOIN subtree s ON f.parent_id=s.id;
        """
        let stmt = try SQLiteStatement(db: db, sql: sql)
        stmt.bindText(directoryId, at: 1)
        var result: [String] = []
        while true {
            let rc = stmt.step()
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                let message = String(cString: sqlite3_errmsg(db))
                stmt.reset()
                throw DatabaseError.stepFailed(sql: sql, code: rc, message: message)
            }
            result.append(stmt.columnText(at: 0))
        }
        return result
    }
    
    /// Capture exact namespace identity and membership in one indexed SQLite
    /// snapshot. MOVE does not need per-file cache status or hydration.
    public func directoryMoveMembers(directoryId:String) throws -> [AcceptedDirectoryMoveMember] {
        try open()
        try ensureFileSlotTables()
        try itemAliasRepo.ensureTableExists()
        let db=try connection.getHandle(),sql="""
            WITH RECURSIVE subtree(id) AS (
                SELECT id FROM directories WHERE id=?
                UNION SELECT d.id FROM directories d JOIN subtree s ON d.parent_id=s.id
            ), members(id,parent_id,name,kind,path) AS (
                SELECT d.id,d.parent_id,d.name,1,d.remote_path FROM directories d JOIN subtree s ON s.id=d.id
                UNION ALL SELECT f.id,f.parent_id,f.name,0,f.remote_path FROM files f JOIN subtree s ON s.id=f.parent_id
            )
            SELECT m.id,m.parent_id,m.name,m.kind,m.path,i.stable_id,
                CASE WHEN h.object_id IS NOT NULL OR o.hidden_token IS NOT NULL OR o.retired=1 THEN 1 ELSE 0 END
            FROM members m LEFT JOIN item_identities i ON i.current_id=m.id
            LEFT JOIN vfs_hidden_directory_delete_entries h ON h.object_id=m.id
            LEFT JOIN vfs_file_slot_owners o ON o.object_id=m.id
            ORDER BY m.id;
            """
        let q=try SQLiteStatement(db:db,sql:sql);q.bindText(directoryId,at:1)
        var rows:[AcceptedDirectoryMoveMember]=[],seen=Set<String>(),root=false
        while true {
            let rc=q.step();if rc==SQLITE_DONE{break}
            guard rc==SQLITE_ROW else{throw DatabaseError.stepFailed(sql:sql,code:rc,message:String(cString:sqlite3_errmsg(db)))}
            let id=q.columnText(at:0),kind=q.columnInt64(at:3)==1,path=q.columnText(at:4)
            guard seen.insert(id).inserted,q.columnInt64(at:6)==0 else {
                throw StorageError.indeterminateMutation("Directory MOVE contains a hidden or duplicate owner")
            }
            if id==directoryId {guard kind else{throw StorageError.invalidOperation};root=true;continue}
            guard let parent=q.columnOptionalText(at:1),!parent.isEmpty else{throw StorageError.indeterminateMutation("Directory MOVE member has no parent")}
            let stable=try q.columnOptionalText(at:5) ?? itemAliasRepo.stableIdentifier(for:id)
            rows.append(.init(objectId:id,stableId:stable,parentId:parent,name:q.columnText(at:2),isDirectory:kind,entryPath:path.isEmpty ? id:path))
            guard rows.count<=100_000 else{throw StorageError.notSupported("Directory MOVE requires bounded exact membership (100,000 descendants)")}
        }
        guard root else{throw StorageError.indeterminateMutation("Directory MOVE source no longer exists")}
        return rows
    }

    // MARK: - List Children
    
    public func listChildren(parentId: String) throws -> [VirtualFileItem] {
        let hidden = try hiddenFileOwnerIDs(parentId: parentId)
        return try fileItemRepo.listChildren(parentId: parentId).filter { !hidden.contains($0.id) }
    }
    
    // MARK: - Vault Settings (加密库专属配置)
    
    /// 获取当前加密库持久化的忽略规则内容
    /// DEF-110：门面 fail-closed 化（AD-21 ①）。移除 do/catch→nil 静默吞错，底层仓储 throws 错误直传调用方。
    /// G-C.6 门面读路径先行项。
    public func getIgnoreRules() throws -> String? {
        try open()
        return try vaultSettingsRepo.getIgnoreRules()
    }
    
    /// 设置当前加密库持久化的忽略规则内容
    public func setIgnoreRules(_ rules: String) throws {
        try open()
        try vaultSettingsRepo.setIgnoreRules(rules)
    }
}
