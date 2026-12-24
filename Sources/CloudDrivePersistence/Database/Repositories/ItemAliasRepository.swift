import Foundation
import SQLite3

public enum ItemIdentityError: Error {
    /// 稳定标识所属对象已删除；禁止回退为同名内部路径键并命中删除重建的新对象。
    case retired
    /// 没有任何持久身份或换键证据；禁止把未知输入发布成新的稳定标识。
    case unmapped
}

/// File Provider 对外稳定标识与 VFS 当前标识的持久映射。
/// item_aliases 保存内部换键链；item_identities 保存稳定 FP 标识的对象归属。
/// current_id 为 NULL 的归属表示对象已删除；无论旧键是否立即被复用，都禁止旧 Finder 引用指向新对象。
public final class ItemAliasRepository: Sendable {
    private struct Entry {
        let targetId: String
        let createdAt: TimeInterval
    }

    private struct Identity {
        let stableId: String
        let currentId: String?
        let createdAt: TimeInterval
    }

    private struct IdentitySnapshot {
        var byStable: [String: Identity] = [:]
        var byCurrent: [String: Identity] = [:]
    }

    private let connection: SQLiteConnection

    public init(connection: SQLiteConnection) {
        self.connection = connection
    }

    public func ensureTableExists() throws {
        try connection.execute(sql: """
        CREATE TABLE IF NOT EXISTS item_aliases (
            source_id TEXT PRIMARY KEY,
            target_id TEXT NOT NULL,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_item_aliases_target ON item_aliases(target_id);
        CREATE TABLE IF NOT EXISTS item_identities (
            stable_id TEXT PRIMARY KEY,
            current_id TEXT UNIQUE,
            created_at REAL NOT NULL
        );
        CREATE INDEX IF NOT EXISTS idx_item_identities_current ON item_identities(current_id);
        """)
        // The usual hot identity lookup does not need a schema write transaction.
        let schema = try SQLiteStatement(db: connection.getHandle(), sql: "SELECT COUNT(*) FROM sqlite_master WHERE (type='table' AND name='finder_retirement_events') OR (type='trigger' AND name='finder_identity_retired');")
        guard schema.step() == SQLITE_ROW else { throw ItemIdentityError.unmapped }
        if schema.columnInt64(at: 0) == 2 { return }
        // Local durable outbox: the event and identity retirement share the VFS
        // transaction. Backfill only when the outbox is first installed.
        try connection.withTransaction {
            let db = try connection.getHandle()
            let existing = try SQLiteStatement(db: db, sql: "SELECT 1 FROM sqlite_master WHERE type='table' AND name='finder_retirement_events';")
            let result = existing.step()
            guard result == SQLITE_ROW || result == SQLITE_DONE else { throw ItemIdentityError.unmapped }
            try connection.execute(sql: """
                CREATE TABLE IF NOT EXISTS finder_retirement_events (
                    revision INTEGER PRIMARY KEY AUTOINCREMENT,
                    stable_id TEXT NOT NULL UNIQUE
                );
                CREATE TRIGGER IF NOT EXISTS finder_identity_retired
                AFTER UPDATE OF current_id ON item_identities
                WHEN OLD.current_id IS NOT NULL AND NEW.current_id IS NULL
                BEGIN
                    INSERT OR IGNORE INTO finder_retirement_events(stable_id) VALUES (NEW.stable_id);
                END;
                """)
            if result == SQLITE_DONE {
                try connection.execute(sql: """
                    INSERT OR IGNORE INTO finder_retirement_events(stable_id)
                    SELECT stable_id FROM item_identities WHERE current_id IS NULL;
                    """)
            }
        }
    }

    /// Exact external IDs, not current path keys. Reading is repeatable: the
    /// File Provider anchor, rather than a volatile queue, acknowledges delivery.
    public func finderRetirements(after revision: Int64) throws -> (ids: [String], revision: Int64) {
        try ensureTableExists()
        return try connection.withTransaction {
            let db = try connection.getHandle()
            let stmt = try SQLiteStatement(db: db, sql: """
                SELECT e.revision, e.stable_id, i.current_id IS NULL AND i.stable_id IS NOT NULL
                FROM finder_retirement_events e
                LEFT JOIN item_identities i ON i.stable_id=e.stable_id
                WHERE e.revision>? ORDER BY e.revision;
                """)
            stmt.bindInt64(revision, at: 1)
            var cursor = revision
            var ids: [String] = []
            while true {
                let rc = stmt.step()
                if rc == SQLITE_DONE { break }
                guard rc == SQLITE_ROW else { throw ItemIdentityError.unmapped }
                cursor = stmt.columnInt64(at: 0)
                if stmt.columnBool(at: 2) { ids.append(stmt.columnText(at: 1)) }
            }
            return (ids, cursor)
        }
    }

    /// 登记 VFS 行对应的逻辑对象。forceNew 仅用于确认该键此前没有有效 VFS 行的创建路径；
    /// 相同行的 upsert/离线重放保留已有身份，删除后同键重建则取得新的稳定标识。
    @discardableResult
    public func registerItemIdentity(for id: String, forceNew: Bool, expectedStableId: String? = nil) throws -> String {
        guard !id.isEmpty else { return id }
        try ensureTableExists()
        return try connection.withTransaction {
            let identities = try exactIdentityPair(id)
            if let expectedStableId {
                guard !expectedStableId.isEmpty else { throw ItemIdentityError.unmapped }
                let expectedPair = expectedStableId == id ? identities : try exactIdentityPair(expectedStableId)
                if let expected = expectedPair.byStable[expectedStableId] {
                    guard expected.currentId == id,
                          identities.byCurrent[id]?.stableId == expectedStableId else {
                        throw ItemIdentityError.unmapped
                    }
                    return expectedStableId
                }
                // A create-acceptance identity is preallocated and must never
                // replace a current or retired identity that it does not own.
                guard identities.byCurrent[id] == nil else { throw ItemIdentityError.unmapped }
                let stableId = expectedStableId
                try insertIdentity(stableId: stableId, currentId: id, createdAt: Date().timeIntervalSince1970)
                return stableId
            }
            if let existing = identities.byCurrent[id], !forceNew { return existing.stableId }

            // 同键重建是一个新逻辑对象。退役旧稳定 ID，防止它经路径/alias 回退而命中新对象。
            if let previous = identities.byCurrent[id] {
                try retireIdentity(stableId: previous.stableId)
            }
            let stableId: String
            let aliased = try hasSourceAlias(id)
            if identities.byCurrent[id] == nil && !aliased && identities.byStable[id] == nil {
                stableId = id
            } else {
                stableId = freshIdentifier()
            }
            try insertIdentity(stableId: stableId, currentId: id, createdAt: Date().timeIntervalSince1970)
            return stableId
        }
    }

    /// discardTargetIdentity 仅允许用于同一 VFS 换键事务中刚由 insertFile/insertDirectory
    /// 登记且从未对外发布的目标临时身份。目录换键或来源不明的目标身份必须退役保留。
    public func recordAlias(from sourceId: String, to targetId: String, discardTargetIdentity: Bool = false) throws {
        guard !sourceId.isEmpty, !targetId.isEmpty, sourceId != targetId else { return }
        try ensureTableExists()
        // 本仓储可被外层 VFS 换键事务嵌套；不得在此提前写进程内 alias，
        // 否则外层回滚会留下指向不存在新键的悬空重定向。
        try connection.withTransaction {
            var aliases = try loadAliases()
            let identities = try loadIdentities()
            let now = Date().timeIntervalSince1970
            let sourceCurrent = resolveInternal(sourceId, aliases: aliases)
            // 当前键若被新对象复用，其旧 alias 属于另一个对象，不得压平那条旧链。
            let isShadowedCurrentKey = identities.byCurrent[sourceId] != nil && sourceCurrent != sourceId
            let returnsToEarlierId = !isShadowedCurrentKey && resolveInternal(targetId, aliases: aliases) == sourceId
            // targetId 是本次真实写入的当前键；即使它曾是历史键，也不能再重定向到旧对象。
            let resolvedTarget = targetId
            let stableId = identities.byCurrent[sourceId]?.stableId ?? stableIdentifierInternal(sourceId, aliases: aliases)
            let sourceCreatedAt = identities.byCurrent[sourceId]?.createdAt ?? aliases[sourceId]?.createdAt ?? now
            let predecessors = isShadowedCurrentKey ? [:] : aliases.filter { resolveInternal($0.key, aliases: aliases) == sourceId }

            aliases[sourceId] = Entry(targetId: resolvedTarget, createdAt: sourceCreatedAt)
            try upsert(sourceId: sourceId, targetId: resolvedTarget, createdAt: sourceCreatedAt)
            for (id, entry) in predecessors where id != sourceId && id != resolvedTarget {
                aliases[id] = Entry(targetId: resolvedTarget, createdAt: entry.createdAt)
                try upsert(sourceId: id, targetId: resolvedTarget, createdAt: entry.createdAt)
            }
            if returnsToEarlierId {
                let targetCreatedAt = aliases[resolvedTarget]?.createdAt ?? now
                aliases[resolvedTarget] = Entry(targetId: resolvedTarget, createdAt: targetCreatedAt)
                try upsert(sourceId: resolvedTarget, targetId: resolvedTarget, createdAt: targetCreatedAt)
            }

            // 文件换键可显式声明目标身份是本次插入且未发布的临时身份，允许清理，
            // 使空目标的当前内部键仍可解析。其余目标一律退役而非删除：Direct 目录
            // 换键不会先插入目标行，目标处可能仍保存已删除对象已发布的身份；删除
            // 会让旧 FP ID 经原始路径键命中换入对象。源对象稳定 ID 原位迁移。
            if let targetIdentity = identities.byCurrent[resolvedTarget], targetIdentity.stableId != stableId {
                if discardTargetIdentity {
                    try deleteIdentity(stableId: targetIdentity.stableId)
                } else {
                    try retireIdentity(stableId: targetIdentity.stableId)
                }
            }
            try moveIdentity(stableId: stableId, currentId: resolvedTarget, createdAt: sourceCreatedAt)
        }
    }

    /// 为上传产生的临时键保留内部解析链，但不迁移其身份，也不替换目标身份。
    /// 上传在途换键后，当前对象必须留在后继键；临时键的已发布身份由调用方退役。
    public func recordRetiredAlias(from sourceId: String, toCurrentTargetId targetId: String) throws {
        guard !sourceId.isEmpty, !targetId.isEmpty, sourceId != targetId else { return }
        try ensureTableExists()
        try connection.withTransaction {
            let identities = try loadIdentities()
            guard identities.byCurrent[sourceId] == nil, identities.byCurrent[targetId] != nil else {
                throw ItemIdentityError.unmapped
            }
            let aliases = try loadAliases()
            let createdAt = aliases[sourceId]?.createdAt ?? Date().timeIntervalSince1970
            try upsert(sourceId: sourceId, targetId: targetId, createdAt: createdAt)
        }
    }

    /// 上传返回键是否已有历史换键链。存在链时，上传物化必须交由 completion
    /// receipt 按稳定身份协调，不能先把旧键或新对象覆盖成 `.synced`。
    public func hasAlias(from id: String) throws -> Bool {
        guard !id.isEmpty else { return false }
        try ensureTableExists()
        return try loadAliases()[id] != nil
    }

    /// 实际删除时退役当前内部键对应的整组外部身份。调用方必须在同一事务中删除
    /// VFS 行；换键不能使用本方法，而应迁移原有身份到目标键。
    public func retireItemIdentities(forCurrentIds ids: [String]) throws {
        guard !ids.isEmpty else { return }
        try ensureTableExists()
        try connection.withTransaction {
            let identities = try loadIdentities()
            for id in Set(ids) {
                if let identity = identities.byCurrent[id] {
                    try retireIdentity(stableId: identity.stableId)
                }
            }
        }
    }

    /// 解析 Finder/fileproviderd 持有的外部标识。稳定 ID 的对象归属优先于同名内部路径键。
    public func resolve(_ id: String) throws -> String {
        guard !id.isEmpty else { return id }
        try ensureTableExists()
        let exact = try exactIdentityPair(id)
        if let identity = exact.byStable[id] {
            guard let currentId = identity.currentId else { throw ItemIdentityError.retired }
            return currentId
        }
        if exact.byCurrent[id] != nil { return id }
        let identities = try loadIdentities()
        if let identity = identities.byStable[id] {
            guard let currentId = identity.currentId else { throw ItemIdentityError.retired }
            return currentId
        }
        if identities.byCurrent[id] != nil { return id }
        let aliases = try loadAliases()
        guard hasAliasEvidence(for: id, aliases: aliases) else { throw ItemIdentityError.unmapped }
        let resolved = resolveInternal(id, aliases: aliases)
        if identities.byCurrent[resolved] == nil,
           let owner = identities.byStable[stableIdentifierInternal(id, aliases: aliases)],
           owner.currentId == nil {
            throw ItemIdentityError.retired
        }
        return resolved
    }

    /// 解析 sync_change_log/cache/metadata 持有的内部键。当前有效行优先于历史 alias。
    public func resolveCurrentIdentifier(_ id: String) throws -> String {
        guard !id.isEmpty else { return id }
        try ensureTableExists()
        if try exactIdentityPair(id).byCurrent[id] != nil { return id }
        return resolveInternal(id, aliases: try loadAliases())
    }

    /// 旧 completion receipt 没有稳定身份字段时，只能用它识别「来源键已被新对象复用」
    /// 这一不可安全重放的情形。当前身份与来源键上的历史 alias 同时存在时禁止把它
    /// 当作旧回执的所有权证明；临时目标 T 是否已折叠到同一链与来源歧义无关。
    func currentIdentityShadowsAlias(from sourceId: String) throws -> Bool {
        try ensureTableExists()
        guard try exactIdentityPair(sourceId).byCurrent[sourceId] != nil else { return false }
        return try hasSourceAlias(sourceId)
    }

    /// Resolve an operation persisted before acceptance-time identities existed.
    /// A live current identity shadowing an old alias proves that the source key
    /// has been reused; no current-row lookup can establish the old operation's owner.
    public func resolveLegacyIdentifier(_ id: String) throws -> String {
        guard !id.isEmpty else { return id }
        guard try !currentIdentityShadowsAlias(from: id) else { throw ItemIdentityError.unmapped }
        return try resolveCurrentIdentifier(id)
    }

    /// 返回该逻辑对象最早对外发布的标识。输入为当前内部键或已知稳定标识。
    public func stableIdentifier(for id: String) throws -> String {
        guard !id.isEmpty else { return id }
        try ensureTableExists()
        let exact = try exactIdentityPair(id)
        // 当前内部键优先：旧稳定 ID 与新对象的当前路径键可能恰好同名。
        if let identity = exact.byCurrent[id] { return identity.stableId }
        if exact.byStable[id] != nil { return id }
        let identities = try loadIdentities()
        if let identity=identities.byCurrent[id] {return identity.stableId}
        if identities.byStable[id] != nil {return id}
        let aliases = try loadAliases()
        guard hasAliasEvidence(for: id, aliases: aliases) else { throw ItemIdentityError.unmapped }
        let resolved = resolveInternal(id, aliases: aliases)
        if let identity = identities.byCurrent[resolved] { return identity.stableId }
        return stableIdentifierInternal(id, aliases: aliases)
    }

    /// Common directory membership witness: indexed current-key lookup in
    /// bounded SQL batches. Rare alias-only rows retain the existing resolver.
    public func stableIdentifiers(forCurrentIDs ids: [String]) throws -> [String] {
        guard !ids.isEmpty else { return [] }
        try ensureTableExists()
        let db = try connection.getHandle()
        let unique = Array(Set(ids))
        var known: [String: String] = [:]
        for start in stride(from: 0, to: unique.count, by: 400) {
            let batch = unique[start..<min(start + 400, unique.count)]
            let sql = "SELECT current_id,stable_id FROM item_identities WHERE current_id IN (" + batch.map { _ in "?" }.joined(separator: ",") + ");"
            let statement = try SQLiteStatement(db: db, sql: sql)
            for (index, id) in batch.enumerated() { statement.bindText(id, at: Int32(index + 1)) }
            while true {
                let result = statement.step()
                if result == SQLITE_DONE { break }
                guard result == SQLITE_ROW else {
                    throw DatabaseError.stepFailed(sql: sql, code: result, message: String(cString: sqlite3_errmsg(db)))
                }
                known[statement.columnText(at: 0)] = statement.columnText(at: 1)
            }
        }
        return try ids.map { id in
            if let stable = known[id] { return stable }
            return try stableIdentifier(for: id)
        }
    }

    /// True when `id` (or the alias chain it belongs to) resolves only to a retired
    /// `stable_id` (`current_id IS NULL`) and does not belong to any live VFS object.
    public func isRetired(_ id: String) throws -> Bool {
        guard !id.isEmpty else { return false }
        try ensureTableExists()
        let exact=try exactIdentityPair(id)
        if exact.byCurrent[id] != nil {return false}
        if let identity=exact.byStable[id] {return identity.currentId == nil}
        let identities = try loadIdentities()
        if identities.byCurrent[id] != nil { return false }
        if let identity = identities.byStable[id] { return identity.currentId == nil }
        let aliases = try loadAliases()
        guard hasAliasEvidence(for: id, aliases: aliases) else { return false }
        let resolved = resolveInternal(id, aliases: aliases)
        if identities.byCurrent[resolved] != nil { return false }
        let stable = stableIdentifierInternal(id, aliases: aliases)
        guard let owner = identities.byStable[stable] else { return false }
        return owner.currentId == nil
    }

    private func hasAliasEvidence(for id: String, aliases: [String: Entry]) -> Bool {
        aliases[id] != nil || aliases.contains { $0.value.targetId == id }
    }

    private func loadAliases() throws -> [String: Entry] {
        let db = try connection.getHandle()
        let sql = "SELECT source_id, target_id, created_at FROM item_aliases;"
        let stmt = try SQLiteStatement(db: db, sql: sql)
        var result: [String: Entry] = [:]
        while true {
            let rc = stmt.step()
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                let message = String(cString: sqlite3_errmsg(db))
                stmt.reset()
                throw DatabaseError.stepFailed(sql: sql, code: rc, message: message)
            }
            result[stmt.columnText(at: 0)] = Entry(targetId: stmt.columnText(at: 1), createdAt: stmt.columnDouble(at: 2))
        }
        return result
    }

    /// Exact identity hot path uses both unique indexes in one SQLite snapshot.
    /// Preserve both rows if a retired stable ID shadows a reused current key.
    /// Do not scan the whole identity table for every descendant of a MOVE.
    private func exactIdentityPair(_ id:String) throws -> IdentitySnapshot {
        let db=try connection.getHandle()
        let sql="SELECT stable_id,current_id,created_at FROM item_identities WHERE stable_id=? OR current_id=?;"
        let stmt=try SQLiteStatement(db:db,sql:sql);stmt.bindText(id,at:1);stmt.bindText(id,at:2)
        var result=IdentitySnapshot()
        while true {
            let rc=stmt.step();if rc==SQLITE_DONE {return result}
            guard rc==SQLITE_ROW else {throw DatabaseError.stepFailed(sql:sql,code:rc,message:String(cString:sqlite3_errmsg(db)))}
            let identity=Identity(stableId:stmt.columnText(at:0),currentId:stmt.columnOptionalText(at:1),createdAt:stmt.columnDouble(at:2))
            result.byStable[identity.stableId]=identity
            if let current=identity.currentId {result.byCurrent[current]=identity}
        }
    }

    private func hasSourceAlias(_ id:String) throws -> Bool {
        let db=try connection.getHandle(),sql="SELECT 1 FROM item_aliases WHERE source_id=?;"
        let stmt=try SQLiteStatement(db:db,sql:sql);stmt.bindText(id,at:1)
        let rc=stmt.step();if rc==SQLITE_ROW {return true};if rc==SQLITE_DONE {return false}
        throw DatabaseError.stepFailed(sql:sql,code:rc,message:String(cString:sqlite3_errmsg(db)))
    }

    private func loadIdentities() throws -> IdentitySnapshot {
        let db = try connection.getHandle()
        let sql = "SELECT stable_id, current_id, created_at FROM item_identities;"
        let stmt = try SQLiteStatement(db: db, sql: sql)
        var result = IdentitySnapshot()
        while true {
            let rc = stmt.step()
            if rc == SQLITE_DONE { break }
            guard rc == SQLITE_ROW else {
                let message = String(cString: sqlite3_errmsg(db))
                stmt.reset()
                throw DatabaseError.stepFailed(sql: sql, code: rc, message: message)
            }
            let identity = Identity(stableId: stmt.columnText(at: 0), currentId: stmt.columnOptionalText(at: 1), createdAt: stmt.columnDouble(at: 2))
            result.byStable[identity.stableId] = identity
            if let currentId = identity.currentId { result.byCurrent[currentId] = identity }
        }
        return result
    }

    private func upsert(sourceId: String, targetId: String, createdAt: TimeInterval) throws {
        let db = try connection.getHandle()
        let sql = """
        INSERT INTO item_aliases (source_id, target_id, created_at) VALUES (?, ?, ?)
        ON CONFLICT(source_id) DO UPDATE SET target_id=excluded.target_id;
        """
        let stmt = try SQLiteStatement(db: db, sql: sql)
        stmt.bindText(sourceId, at: 1)
        stmt.bindText(targetId, at: 2)
        stmt.bindDouble(createdAt, at: 3)
        try finish(stmt, sql: sql, db: db)
    }

    private func insertIdentity(stableId: String, currentId: String, createdAt: TimeInterval) throws {
        let db = try connection.getHandle()
        let sql = "INSERT INTO item_identities (stable_id, current_id, created_at) VALUES (?, ?, ?);"
        let stmt = try SQLiteStatement(db: db, sql: sql)
        stmt.bindText(stableId, at: 1)
        stmt.bindText(currentId, at: 2)
        stmt.bindDouble(createdAt, at: 3)
        try finish(stmt, sql: sql, db: db)
    }

    private func moveIdentity(stableId: String, currentId: String, createdAt: TimeInterval) throws {
        let db = try connection.getHandle()
        let sql = """
        INSERT INTO item_identities (stable_id, current_id, created_at) VALUES (?, ?, ?)
        ON CONFLICT(stable_id) DO UPDATE SET current_id=excluded.current_id;
        """
        let stmt = try SQLiteStatement(db: db, sql: sql)
        stmt.bindText(stableId, at: 1)
        stmt.bindText(currentId, at: 2)
        stmt.bindDouble(createdAt, at: 3)
        try finish(stmt, sql: sql, db: db)
    }

    private func retireIdentity(stableId: String) throws {
        let db = try connection.getHandle()
        let sql = "UPDATE item_identities SET current_id=NULL WHERE stable_id=?;"
        let stmt = try SQLiteStatement(db: db, sql: sql)
        stmt.bindText(stableId, at: 1)
        try finish(stmt, sql: sql, db: db)
    }

    private func deleteIdentity(stableId: String) throws {
        let db = try connection.getHandle()
        let sql = "DELETE FROM item_identities WHERE stable_id=?;"
        let stmt = try SQLiteStatement(db: db, sql: sql)
        stmt.bindText(stableId, at: 1)
        try finish(stmt, sql: sql, db: db)
    }

    private func finish(_ stmt: SQLiteStatement, sql: String, db: OpaquePointer) throws {
        let rc = stmt.step()
        guard rc == SQLITE_DONE else {
            let message = String(cString: sqlite3_errmsg(db))
            stmt.reset()
            throw DatabaseError.stepFailed(sql: sql, code: rc, message: message)
        }
    }

    private func freshIdentifier() -> String {
        "fp_\(UUID().uuidString)"
    }

    private func resolveInternal(_ id: String, aliases: [String: Entry]) -> String {
        var current = id
        var visited = Set<String>()
        while let entry = aliases[current], entry.targetId != current, visited.insert(current).inserted {
            current = entry.targetId
        }
        return current
    }

    private func stableIdentifierInternal(_ id: String, aliases: [String: Entry]) -> String {
        var current = resolveInternal(id, aliases: aliases)
        var visited = Set<String>()
        while visited.insert(current).inserted {
            // A→A 是改回最早键时写入的身份锚点，不能继续向其他前驱回溯。
            if aliases[current]?.targetId == current { return current }
            let predecessors = aliases.filter { $0.value.targetId == current && $0.key != current }
            guard let oldest = predecessors.min(by: {
                if $0.value.createdAt == $1.value.createdAt { return $0.key < $1.key }
                return $0.value.createdAt < $1.value.createdAt
            }) else { break }
            current = oldest.key
        }
        return current
    }
}
