//
//  BaiduPanTokenStore.swift
//  CloudDriveStorage
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  跨进程令牌存储与 single-flight 刷新
//
//  为什么需要这么复杂：
//  主进程 CloudDrive.app 与扩展进程 CloudDriveFileProvider.appex 共享同一个 Vault。
//  access_token 30 天过期；refresh_token **一次性消耗**（每次刷新返回新的）。
//  两个进程同时检测到过期并同时刷新 → 后者拿到已失效的 refresh_token → 用户被迫重新扫码。
//  这不是偶现，是每次 token 到期必现。
//
//  方案：SQLite BEGIN IMMEDIATE 做跨进程互斥 + generation CAS + 30 秒租约。
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import CloudDriveSecurity

public final class BaiduPanTokenStore: @unchecked Sendable {

    public struct Record: Sendable {
        public let vaultID: String
        public let accessToken: String
        public let refreshToken: String
        public let expiresAt: Date
        public let generation: Int
        public let needsReauth: Bool

        public init(
            vaultID: String,
            accessToken: String,
            refreshToken: String,
            expiresAt: Date,
            generation: Int,
            needsReauth: Bool
        ) {
            self.vaultID = vaultID
            self.accessToken = accessToken
            self.refreshToken = refreshToken
            self.expiresAt = expiresAt
            self.generation = generation
            self.needsReauth = needsReauth
        }
    }

    public struct TokenPayload: Codable, Sendable {
        public let vaultID: String
        public let appID: String
        public let clientID: String
        public let accessToken: String
        public let refreshToken: String
        public let expiresAt: Date
        public let generation: Int
        public let needsReauth: Bool

        public init(
            vaultID: String,
            appID: String,
            clientID: String,
            accessToken: String,
            refreshToken: String,
            expiresAt: Date,
            generation: Int = 0,
            needsReauth: Bool = false
        ) {
            self.vaultID = vaultID
            self.appID = appID
            self.clientID = clientID
            self.accessToken = accessToken
            self.refreshToken = refreshToken
            self.expiresAt = expiresAt
            self.generation = generation
            self.needsReauth = needsReauth
        }
    }

    // MARK: - 内存高速缓存 (保证跨沙盒、零延迟、免除 SQLite 锁/路径故障)
    private static var inMemoryTokens: [String: Record] = [:]
    private static let inMemoryLock = NSLock()

    public static func setInMemoryToken(
        vaultID: String,
        appID: String,
        clientID: String,
        accessToken: String,
        refreshToken: String,
        expiresAt: Date,
        generation: Int = 0,
        needsReauth: Bool = false
    ) {
        guard !accessToken.isEmpty else { return }
        inMemoryLock.lock()
        defer { inMemoryLock.unlock() }
        // F-B-04：移除原 max(expiresAt, now+25d) 无条件 floor。
        // 百度 access_token 服务端 expires_in=2592000（30 天，见百度 OAuth 文档），floor 会把
        // 服务端/Keychain/db 返回的真实（可能更短的）过期时间强行拉长到 25 天，致使已过期 token
        // 被内存快路径当作有效返回。改为尊重调用方传入的权威 expiresAt：
        //   - saveAuthorized/commitRefresh 传服务端 expires_in（30 天）；
        //   - bootstrap 手填 access token 时显式传 25 天（无服务端值时的保守启发，见 bootstrap L740）；
        //   - readRecord 仅在 Date()<expiresAt 时才缓存（L265），过期 token 天然不进快路径。
        let record = Record(
            vaultID: vaultID,
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: expiresAt,
            generation: generation,
            needsReauth: needsReauth   // F-B-07：原硬编码 false 致入参被忽略（cloneCredentials 传 src.needsReauth=true 时被吞）；改为透传
        )
        inMemoryTokens[vaultID] = record
        if vaultID != "default" {
            inMemoryTokens["default"] = record
        }
        Logger.shared.info(.system, "🔐 [BaiduPanTokenStore] Updated in-memory token for vault \(vaultID) (length: \(accessToken.count), expiresAt: \(expiresAt))")
    }

    public static func getInMemoryToken(vaultID: String) -> Record? {
        inMemoryLock.lock()
        defer { inMemoryLock.unlock() }
        if let record = inMemoryTokens[vaultID] {
            return record
        }
        if vaultID != "default", let def = inMemoryTokens["default"] {
            return def
        }
        return nil
    }

    /// 清空进程内静态 token 缓存。
    /// 用于测试隔离（同一进程多次执行回归套件）与登出/清除凭据场景。
    public static func clearInMemoryTokens() {
        inMemoryLock.lock()
        inMemoryTokens.removeAll()
        inMemoryLock.unlock()
    }

    /// 精确命中本 vault 的内存凭据（**不**经 default 模板回退继承）。
    /// 用于 bootstrap/保护逻辑区分"自己的凭据"与"继承的凭据"。
    public static func exactInMemoryToken(vaultID: String) -> Record? {
        inMemoryLock.lock()
        defer { inMemoryLock.unlock() }
        return inMemoryTokens[vaultID]
    }

    /// 租约时长：超过则判定持有进程已崩溃，可被接管
    private static let leaseDuration: TimeInterval = 30
    /// 提前刷新余量
    private static let refreshMargin: TimeInterval = 300
    // DEF-103 F-B-01：62×500ms=31s > leaseDuration(30s)，确保等待方能观测 stale 转变并接管崩溃残留租约
    private static let maxWaitIterations = 62
    // DEF-103 F-B-01 修复：原 500_000=0.5ms（与注释声称的 500ms 差 1000 倍），改 500_000_000=500ms
    private static let pollInterval: UInt64 = 500_000_000 // 500ms

    private let conn: SQLiteConnection
    private let lock = NSLock()
    private let sharedDefaults = UserDefaults(suiteName: "5M96Q46T25.group.net.aabg.CloudDrive")

    // 稳定性观测记录器（维护态解除的真实环境验证配套；纯诊断、fail-safe，不改变令牌语义）。
    // 独立 db 文件，与凭据库职责隔离；record 失败一律吞掉，绝不影响令牌主流程。
    private let stabilityRecorder = BaiduPanStabilityRecorder()

    public init(dbURL: URL = CloudDrivePaths.sharedDirectory.appendingPathComponent("baidupan.db")) {
        self.conn = SQLiteConnection(dbPath: dbURL)
        ensureSchema()
        broadcastExistingTokens()
        // D-06 凭据收口：广播 db→Keychain 副本之后，一次性清理 sharedDefaults 中
        // `baidupan_token_*` 明文残留键（先迁移至加密 db，后删明文，崩溃安全）。
        migrateLegacyDefaultsOnce()
    }

    private func ensureSchema() {
        let ddl = """
        CREATE TABLE IF NOT EXISTS baidupan_tokens (
            vault_id         TEXT PRIMARY KEY,
            app_id           TEXT NOT NULL,
            client_id        TEXT NOT NULL,
            access_token     TEXT NOT NULL,
            refresh_token    TEXT NOT NULL,
            expires_at       REAL NOT NULL,
            generation       INTEGER NOT NULL DEFAULT 0,
            refreshing_by    TEXT,
            refreshing_since REAL,
            needs_reauth     INTEGER NOT NULL DEFAULT 0,
            updated_at       REAL NOT NULL
        );
        """
        try? conn.execute(sql: ddl)

        let dlinkDDL = """
        CREATE TABLE IF NOT EXISTS baidupan_dlinks (
            path       TEXT PRIMARY KEY,
            fs_id      INTEGER NOT NULL,
            dlink      TEXT NOT NULL,
            expires_at REAL NOT NULL,
            updated_at REAL NOT NULL
        );
        """
        try? conn.execute(sql: dlinkDDL)

        let checkpointDDL = """
        CREATE TABLE IF NOT EXISTS baidupan_upload_checkpoints (
            path             TEXT PRIMARY KEY,
            uploadid         TEXT NOT NULL,
            size             INTEGER NOT NULL,
            slice_size       INTEGER NOT NULL,
            rtype            INTEGER NOT NULL,
            block_md5        TEXT NOT NULL,
            completed        TEXT NOT NULL,
            slice_md5s       TEXT NOT NULL,
            state            TEXT NOT NULL,
            updated_at       REAL NOT NULL
        );
        """
        try? conn.execute(sql: checkpointDDL)

        let userInfoDDL = """
        CREATE TABLE IF NOT EXISTS baidupan_user_info (
            vault_id   TEXT PRIMARY KEY,
            uk         INTEGER,
            baidu_name TEXT,
            netdisk_name TEXT,
            vip_type   INTEGER NOT NULL DEFAULT 0,
            total      INTEGER,
            used       INTEGER,
            fetched_at REAL NOT NULL
        );
        """
        try? conn.execute(sql: userInfoDDL)
    }

    public func readRecordPublic(_ vaultID: String) throws -> Record? {
        try readRecord(vaultID)
    }

    /// 公开访问：本 vault 自身持有的有效凭据（不经 default 继承）。
    public func ownUsableRecordPublic(_ vaultID: String) -> Record? {
        ownUsableRecord(vaultID)
    }

    private func readRecord(_ vaultID: String, preferCache: Bool = true) throws -> Record? {
        // 1. 优先本 vault 自己的内存凭据（精确命中，不经 default 继承）
        if preferCache, let memRecord = Self.exactInMemoryToken(vaultID: vaultID),
           !memRecord.accessToken.isEmpty, Date() < memRecord.expiresAt, !memRecord.needsReauth {
            return memRecord
        }

        // 2. 本 vault 自己的 SQLite 记录（原样返回：调用方必须能看到 refreshToken / needsReauth / 过期状态）
        lock.lock()
        let sql = """
        SELECT vault_id, access_token, refresh_token, expires_at, generation, needs_reauth
        FROM baidupan_tokens WHERE vault_id = ? LIMIT 1;
        """
        var ownRow: Record? = nil
        if let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: sql) {
            stmt.bindText(vaultID, at: 1)
            if stmt.step() == SQLiteStatement.rowCode {
                ownRow = Record(
                    vaultID: stmt.columnText(at: 0),
                    accessToken: decryptToken(stmt.columnText(at: 1)),
                    refreshToken: decryptToken(stmt.columnText(at: 2)),
                    expiresAt: Date(timeIntervalSince1970: stmt.columnDouble(at: 3)),
                    generation: Int(stmt.columnInt64(at: 4)),
                    needsReauth: stmt.columnInt64(at: 5) != 0
                )
            }
        }
        lock.unlock()
        if let record = ownRow {
            if !record.accessToken.isEmpty, Date() < record.expiresAt, !record.needsReauth {
                Self.setInMemoryToken(
                    vaultID: record.vaultID,
                    appID: "",
                    clientID: "",
                    accessToken: record.accessToken,
                    refreshToken: record.refreshToken,
                    expiresAt: record.expiresAt,
                    generation: record.generation,
                    needsReauth: false
                )
            }
            return record
        }

        // 3. default 模板继承：仅当本 vault **完全没有**自有记录时才允许
        if vaultID != "default" {
            if let defRecord = Self.exactInMemoryToken(vaultID: "default"),
               !defRecord.accessToken.isEmpty, Date() < defRecord.expiresAt, !defRecord.needsReauth {
                return defRecord
            }
            lock.lock()
            let defSQL = """
            SELECT vault_id, access_token, refresh_token, expires_at, generation, needs_reauth
            FROM baidupan_tokens WHERE vault_id = 'default' LIMIT 1;
            """
            var defRow: Record? = nil
            if let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: defSQL) {
                if stmt.step() == SQLiteStatement.rowCode {
                    defRow = Record(
                        vaultID: stmt.columnText(at: 0),
                        accessToken: decryptToken(stmt.columnText(at: 1)),
                        refreshToken: decryptToken(stmt.columnText(at: 2)),
                        expiresAt: Date(timeIntervalSince1970: stmt.columnDouble(at: 3)),
                        generation: Int(stmt.columnInt64(at: 4)),
                        needsReauth: stmt.columnInt64(at: 5) != 0
                    )
                }
            }
            lock.unlock()
            if let def = defRow, !def.accessToken.isEmpty, Date() < def.expiresAt, !def.needsReauth {
                return def
            }
        }

        // 4. 灾难恢复通道（Keychain 救生圈）：仅在前三步（内存/加密 db/default 继承）全失败时触发。
        //    定位=尽力而为的灾难恢复读通道，非权威源；读取仅限 db 不可读时兜底，读成功即回写权威 db（baidupan_tokens）。
        //    内容清单=TokenPayload 8 字段：vaultID / appID / clientID / accessToken / refreshToken /
        //    expiresAt / generation / needsReauth（与 design §5.1 / DEF-001⑤ 一致）。
        //    最高优先级保底，不受沙盒 SQLite 路径隔离限制。
        if let kcData = CredentialStore.shared.getBaiduPanToken(for: vaultID) ?? (vaultID != "default" ? CredentialStore.shared.getBaiduPanToken(for: "default") : nil),
           let payload = try? JSONDecoder().decode(TokenPayload.self, from: kcData),
           !payload.accessToken.isEmpty,
           Date() < payload.expiresAt {
            Logger.shared.info(.system, "🎉 [BaiduPanTokenStore] Restored valid token for \(vaultID) directly from Keychain (expiresAt: \(payload.expiresAt))")
            Self.setInMemoryToken(
                vaultID: vaultID,
                appID: payload.appID,
                clientID: payload.clientID,
                accessToken: payload.accessToken,
                refreshToken: payload.refreshToken,
                expiresAt: payload.expiresAt,
                generation: payload.generation,
                needsReauth: false
            )
            // 写入本地 SQLite，解除 needs_reauth
            let upsertSQL = """
            INSERT INTO baidupan_tokens
                (vault_id, app_id, client_id, access_token, refresh_token, expires_at,
                 generation, refreshing_by, refreshing_since, needs_reauth, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, 0, NULL, NULL, 0, ?)
            ON CONFLICT(vault_id) DO UPDATE SET
                app_id = excluded.app_id,
                client_id = excluded.client_id,
                access_token = excluded.access_token,
                refresh_token = excluded.refresh_token,
                expires_at = excluded.expires_at,
                needs_reauth = 0,
                updated_at = excluded.updated_at;
            """
            if SecureEnvelope.isKeyAvailable, let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: upsertSQL) {
                let now = Date().timeIntervalSince1970
                stmt.bindText(vaultID, at: 1)
                stmt.bindText(payload.appID, at: 2)
                stmt.bindText(payload.clientID, at: 3)
                stmt.bindText(try encryptToken(payload.accessToken), at: 4)
                stmt.bindText(try encryptToken(payload.refreshToken), at: 5)
                stmt.bindDouble(payload.expiresAt.timeIntervalSince1970, at: 6)
                stmt.bindDouble(now, at: 7)
                _ = stmt.step()
            }
            return Record(
                vaultID: vaultID,
                accessToken: payload.accessToken,
                refreshToken: payload.refreshToken,
                expiresAt: payload.expiresAt,
                generation: payload.generation,
                needsReauth: false
            )
        }
        // 回退链终止：内存→加密 db→default 继承→Keychain 救生圈 全失败时返回 nil。
        // UserDefaults 明文读路径已随 D-06 凭据收口移除，
        // 违 AGENTS.md「禁止明文 plist / JSON 通道存任何机密（提交 ded7b34）」红线。
        return nil
    }

    public func saveToDefaults(
        vaultID: String,
        appID: String,
        clientID: String,
        accessToken: String,
        refreshToken: String,
        expiresAt: Date,
        generation: Int = 0
    ) {
        // 不再向 UserDefaults 写明文 token（明文落 plist 是泄露点）；
        // 跨进程共享走共享 db（加密存储），仅保留 Keychain 救生圈（尽力而为）。
        let payload = TokenPayload(
            vaultID: vaultID,
            appID: appID,
            clientID: clientID,
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: expiresAt,
            generation: generation
        )
        if let data = try? JSONEncoder().encode(payload) {
            _ = CredentialStore.shared.saveBaiduPanToken(data: data, for: vaultID)
            if vaultID == "default" {
                _ = CredentialStore.shared.saveBaiduPanToken(data: data, for: "default")
            }
        }
    }

    /// 自动将当前本地数据库中现存的有效 Token 广播导出至 Keychain 与 Defaults
    public func broadcastExistingTokens() {
        let sql = "SELECT vault_id, app_id, client_id, access_token, refresh_token, expires_at, generation, needs_reauth FROM baidupan_tokens;"
        guard let handle = try? conn.getHandle(),
              let stmt = try? SQLiteStatement(db: handle, sql: sql) else { return }
        while stmt.step() == SQLiteStatement.rowCode {
            let vid = stmt.columnText(at: 0)
            let aid = stmt.columnText(at: 1)
            let cid = stmt.columnText(at: 2)
            let rawAcc = stmt.columnText(at: 3)
            let rawRef = stmt.columnText(at: 4)
            let acc = decryptToken(rawAcc)
            let ref = decryptToken(rawRef)
            let exp = Date(timeIntervalSince1970: stmt.columnDouble(at: 5))
            let gen = Int(stmt.columnInt64(at: 6))
            let nra = stmt.columnInt64(at: 7) != 0
            // 旧明文静默迁移为加密存储（密钥丢失等解密失败场景会跳过，不写坏数据）
            migratePlaintextIfNeeded(vaultID: vid, accessToken: rawAcc, refreshToken: rawRef)
            if !acc.isEmpty && Date() < exp {
                saveToDefaults(
                    vaultID: vid,
                    appID: aid,
                    clientID: cid,
                    accessToken: acc,
                    refreshToken: ref,
                    expiresAt: exp
                )
            }
        }
    }

    /// 首启迁移（D-06 凭据收口 / DEF-001⑤）：扫描 sharedDefaults 中 `baidupan_token_*` 前缀的
    /// 明文残留键，迁移至加密 db（baidupan_tokens）后清理明文。
    ///
    /// 策略（AD-11 R-1~R-4 裁决）：
    /// - **R-1**：`dictionaryRepresentation()` 全扫 + `baidupan_token_` 前缀过滤，覆盖已删除 vault 的残留键。
    /// - **db 有行 → 跳过写入**（db 是权威，明文副本可能过期，绝不让明文覆盖 db 更新代次），仅清理明文键。
    /// - **db 无行 → 先写加密 db**（generation=0、needs_reauth=0），**写成功后再清理明文键**（崩溃安全：
    ///   进程在「写 db」与「清明文」之间被杀，明文残留至下次启动，幂等重跑清理；绝不先删明文后写 db）。
    /// - 无价值明文（无法解码 TokenPayload 或 accessToken 为空）→ 直接清理。
    /// - 幂等：键不存在=已完成，二次调用空操作；不写 sharedDefaults 布尔标记（违反「不写 sharedDefaults」精神）。
    /// - 日志脱敏：仅 vaultID + accessLen 摘要，禁 accessToken/refreshToken 明文插值（AGENTS.md 红线）。
    private func migrateLegacyDefaultsOnce() {
        guard let defaults = sharedDefaults else { return }
        let prefix = "baidupan_token_"
        let legacyKeys = defaults.dictionaryRepresentation().keys.filter { $0.hasPrefix(prefix) }
        guard !legacyKeys.isEmpty else { return }
        var migratedCount = 0
        var removedCount = 0
        for key in legacyKeys {
            guard let data = defaults.data(forKey: key) else {
                // 前缀键按定义即遗留机密容器；读不出 Data（类型异常/竞态消失）亦无迁移价值，
                // 一并清除防每次启动重复扫描（AC-3「前缀键全消灭」，review 🟢1）。
                defaults.removeObject(forKey: key)
                removedCount += 1
                continue
            }
            let vaultID = String(key.dropFirst(prefix.count))
            // 解码明文 TokenPayload；失败或 access 为空视为无价值明文，直接清理
            guard let payload = try? JSONDecoder().decode(TokenPayload.self, from: data),
                  !payload.accessToken.isEmpty else {
                defaults.removeObject(forKey: key)
                removedCount += 1
                continue
            }
            // db 是否已有权威行？有行则跳过写入（绝不让可能过期的明文覆盖 db 更新代次，AD-11 迁移写入策略）
            let dbHasRow = baidupanTokenRowExists(vaultID: vaultID)
            if !dbHasRow {
                // 先写加密 db（崩溃安全：写成功后才清理明文）
                let wrote = insertMigratedToken(payload: payload, vaultID: vaultID)
                if !wrote {
                    // db 写失败（沙盒无写权限 / 路径不可达等）→ 保留明文键，下次启动幂等重试，
                    // 绝不丢失灾难恢复数据（先写后删顺序保证：写未成功则不删）。
                    Logger.shared.error(.system, "⚠️ [BaiduPanTokenStore] migrate write failed for vault \(vaultID) (accessLen: \(payload.accessToken.count)); keeping legacy key for next run")
                    continue
                }
                migratedCount += 1
            }
            // 后清理明文键（先写后删，崩溃窗口内明文残留可幂等重跑）
            defaults.removeObject(forKey: key)
            removedCount += 1
            Logger.shared.info(.system, "🧹 [BaiduPanTokenStore] Migrated legacy defaults for vault \(vaultID) (accessLen: \(payload.accessToken.count), dbHadRow: \(dbHasRow))")
        }
        if removedCount > 0 {
            Logger.shared.info(.system, "🧹 [BaiduPanTokenStore] Removed \(removedCount) legacy baidupan_token_* keys from UserDefaults (migrated: \(migratedCount))")
        }
    }

    /// 查询 baidupan_tokens 表是否已有指定 vaultID 的行（迁移写入前置判断）。
    /// 查询失败（db 不可达）返回 false，由调用方决定后续写入与清理策略。
    private func baidupanTokenRowExists(vaultID: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let sql = "SELECT COUNT(*) FROM baidupan_tokens WHERE vault_id = ? LIMIT 1;"
        guard let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: sql) else { return false }
        stmt.bindText(vaultID, at: 1)
        if stmt.step() == SQLiteStatement.rowCode {
            return stmt.columnInt64(at: 0) > 0
        }
        return false
    }

    /// 迁移写入：仅 db 无行时调用，INSERT（generation=0、needs_reauth=0）。
    /// 用 `ON CONFLICT(vault_id) DO NOTHING` 防御 app+appex 双进程并发 INSERT 竞态（败者 no-op，不报错）。
    /// 返回 true 表示写入就绪（stmt 创建且 step==DONE，含并发 no-op）；false 表示 db 不可写。
    private func insertMigratedToken(payload: TokenPayload, vaultID: String) -> Bool {
        guard SecureEnvelope.isKeyAvailable else { return false }
        lock.lock()
        defer { lock.unlock() }
        let sql = """
        INSERT INTO baidupan_tokens
            (vault_id, app_id, client_id, access_token, refresh_token, expires_at,
             generation, refreshing_by, refreshing_since, needs_reauth, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, 0, NULL, NULL, 0, ?)
        ON CONFLICT(vault_id) DO NOTHING;
        """
        guard let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: sql) else { return false }
        let now = Date().timeIntervalSince1970
        guard let encAccess = try? encryptToken(payload.accessToken),
              let encRefresh = try? encryptToken(payload.refreshToken) else { return false }
        stmt.bindText(vaultID, at: 1)
        stmt.bindText(payload.appID, at: 2)
        stmt.bindText(payload.clientID, at: 3)
        stmt.bindText(encAccess, at: 4)
        stmt.bindText(encRefresh, at: 5)
        stmt.bindDouble(payload.expiresAt.timeIntervalSince1970, at: 6)
        stmt.bindDouble(now, at: 7)
        return stmt.step() == SQLiteStatement.doneCode
    }

    private func readLeaseOwner(_ vaultID: String) throws -> (owner: String?, since: Date?)? {
        lock.lock()
        defer { lock.unlock() }
        let sql = "SELECT refreshing_by, refreshing_since FROM baidupan_tokens WHERE vault_id = ? LIMIT 1;"
        let stmt = try SQLiteStatement(db: conn.getHandle(), sql: sql)
        stmt.bindText(vaultID, at: 1)
        guard stmt.step() == SQLiteStatement.rowCode else { return nil }
        let owner: String? = stmt.columnText(at: 0)
        let raw = stmt.columnDouble(at: 1)
        return (owner, raw > 0 ? Date(timeIntervalSince1970: raw) : nil)
    }

    // MARK: - 写

    /// 原子抢占租约（DEF-103 F-B-02）：单条 UPDATE 含「空闲 OR stale」CAS 条件，
    /// 以 sqlite3_changes()==1 判定是否抢到。未抢到返回 false（调用方 sleep+continue）。
    // DEF-122 ⑤：throws 在 DEF-103 基线无 throw 路径（全 try?，stmt-nil return false）=冗余；
    // DEF-121（独立任务，在途）补 throw 路径（stmt-nil → throw StorageError.fileSystemError）后即合规，
    // 此处保留 throws 不删——防与 DEF-121 在途改动冲突（去冗余会立即被 DEF-121 的补 throw 路径还原）。
    private func acquireLease(vaultID: String, owner: String) throws -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        // WHERE：refreshing_by 为空（空闲）OR refreshing_since 为空 OR now-since >= leaseDuration（stale 可接管）
        let sql = """
        UPDATE baidupan_tokens
           SET refreshing_by = ?, refreshing_since = ?
         WHERE vault_id = ?
           AND (refreshing_by IS NULL OR refreshing_since IS NULL OR ? - refreshing_since >= ?);
        """
        // DEF-121：stmt-nil（db 坏：无法获取句柄/编译语句）由原 return false 改为直接 throw，
        // 与 commitRefresh（L1006 乐观 return true，AD-22 R-1 fail-open）的「db 坏单独发信号」哲学对齐。
        // 区分「db 坏」(throw) vs「被抢」(CAS 不匹配 → sqlite3_changes()==0 → return false)：
        //   - commitRefresh 内存已更新，db 坏时乐观 return true 不影响 winner 读新 token；
        //   - acquireLease 无内存等价态可乐观授权——未持久化的租约无 single-flight 意义，
        //     故 fail-loud（throw），让唯一调用方 validAccessToken(L1180) 立即失败而非误判「被抢」
        //     空转 maxWaitIterations 后冒泡误导性 networkError("lease wait timed out")。
        // 调用方评估：acquireLease 为 private，仅 1 处生产调用（L1180，已 try），throw 不在 L1207
        // do/catch 内（该块仅包 refresh+commitRefresh），直接冒泡出 validAccessToken(async throws)，无适配爆炸。
        let handle: OpaquePointer
        let stmt: SQLiteStatement
        do {
            handle = try conn.getHandle()
            stmt = try SQLiteStatement(db: handle, sql: sql)
        } catch {
            Logger.shared.error(.system, "❌ [BaiduPanTokenStore] acquireLease db unavailable vaultID=\(vaultID) owner=\(owner.prefix(8)): \(error)")
            throw StorageError.fileSystemError("BaiduPanTokenStore.acquireLease: SQLite unavailable (\(error.localizedDescription))")
        }
        stmt.bindText(owner, at: 1)
        stmt.bindDouble(now, at: 2)
        stmt.bindText(vaultID, at: 3)
        stmt.bindDouble(now, at: 4)
        stmt.bindDouble(Self.leaseDuration, at: 5)
        _ = stmt.step()
        let acquired = (SQLiteConnection.changesCount(on: handle) > 0)
        // DEF-122 ④：acquireLease 成功路径静默（原每试 info 日志=62 行/vault 噪音），仅失败时记
        if !acquired {
            Logger.shared.info(.system, "🔐 [BaiduPanTokenStore] acquireLease vaultID=\(vaultID) owner=\(owner.prefix(8)) acquired=false (CAS missed; waiting before retry)")
        }
        return acquired
    }

    /// 释放租约（DEF-103 F-B-02）：仅清自己持有的租约（WHERE refreshing_by = owner），
    /// 防止被接管后误放接管方的租约。
    private func releaseLease(vaultID: String, owner: String) {
        lock.lock()
        defer { lock.unlock() }
        let sql = "UPDATE baidupan_tokens SET refreshing_by = NULL, refreshing_since = NULL WHERE vault_id = ? AND refreshing_by = ?;"
        guard let handle = try? conn.getHandle(),
              let stmt = try? SQLiteStatement(db: handle, sql: sql) else { return }
        stmt.bindText(vaultID, at: 1)
        stmt.bindText(owner, at: 2)
        _ = stmt.step()
    }

    /// 首次授权或重新授权后写入完整凭据。
    public func saveAuthorized(
        vaultID: String,
        appID: String,
        clientID: String,
        accessToken: String,
        refreshToken: String,
        expiresIn: Int
    ) throws {
        Self.setInMemoryToken(
            vaultID: vaultID,
            appID: appID,
            clientID: clientID,
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: Date(timeIntervalSince1970: Date().timeIntervalSince1970 + TimeInterval(expiresIn))
        )
        lock.lock()
        defer { lock.unlock() }
        let sql = """
        INSERT INTO baidupan_tokens
            (vault_id, app_id, client_id, access_token, refresh_token, expires_at,
             generation, refreshing_by, refreshing_since, needs_reauth, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, 0, NULL, NULL, 0, ?)
        ON CONFLICT(vault_id) DO UPDATE SET
            app_id = excluded.app_id,
            client_id = excluded.client_id,
            access_token = excluded.access_token,
            refresh_token = excluded.refresh_token,
            expires_at = excluded.expires_at,
            generation = baidupan_tokens.generation + 1,
            refreshing_by = NULL,
            refreshing_since = NULL,
            needs_reauth = 0,
            updated_at = excluded.updated_at;
        """
        let stmt = try SQLiteStatement(db: conn.getHandle(), sql: sql)
        let now = Date().timeIntervalSince1970
        stmt.bindText(vaultID, at: 1)
        stmt.bindText(appID, at: 2)
        stmt.bindText(clientID, at: 3)
        stmt.bindText(try encryptToken(accessToken), at: 4)
        stmt.bindText(try encryptToken(refreshToken), at: 5)
        stmt.bindDouble(now + TimeInterval(expiresIn), at: 6)
        stmt.bindDouble(now, at: 7)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: sql, code: -1, message: "saveAuthorized failed")
        }
        saveToDefaults(
            vaultID: vaultID,
            appID: appID,
            clientID: clientID,
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: Date(timeIntervalSince1970: now + TimeInterval(expiresIn))
        )
    }

    /// 判断是否疑似百度网盘 access_token。
    /// 实测（device_token 授权流程，2026-12 验证）：
    ///   - access_token  以 `126.` 开头
    ///   - refresh_token 以 `127.` 开头
    /// 旧启发式把 126/127 搞反了：把 refresh token 误判为 access token 存入后，
    /// 请求立即收到 errno 20017（token 无效），且 refresh="" 无法自救。
    /// 其余 24./121. 前缀保留为历史观察样本；122./127. 明确视为 refresh token。
    /// 加密存储辅助：token 列在 db 中以 AES.GCM（IOPlatformUUID 派生密钥）加密存放。
    /// 写入前 encryptToken（fail-closed：密钥不可用时抛错，绝不回退明文落 db，DEF-015）；
    /// 读出后 decryptToken；decrypt 失败视为旧明文并原样返回（向后兼容）。
    private func encryptToken(_ value: String) throws -> String {
        guard let encrypted = SecureEnvelope.encrypt(value) else {
            throw SecureEnvelopeError.keyUnavailable
        }
        return encrypted
    }

    private func decryptToken(_ raw: String) -> String {
        if let decrypted = SecureEnvelope.decrypt(raw) { return decrypted }
        return raw
    }

    /// 旧明文记录的静默迁移：读到明文 token 时加密写回 db。
    /// key 不可用时 decrypt 恒 nil 会把已加密 token 误判为明文——isKeyAvailable 短路避免误判重加密（DEF-015）。
    private func migratePlaintextIfNeeded(vaultID: String, accessToken: String, refreshToken: String) {
        guard SecureEnvelope.isKeyAvailable else { return }
        guard !accessToken.isEmpty, SecureEnvelope.decrypt(accessToken) == nil else { return }
        guard let encAccess = try? encryptToken(accessToken),
              let encRefresh = try? encryptToken(refreshToken) else { return }
        lock.lock()
        defer { lock.unlock() }
        let sql = "UPDATE baidupan_tokens SET access_token = ?, refresh_token = ? WHERE vault_id = ?;"
        guard let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: sql) else { return }
        stmt.bindText(encAccess, at: 1)
        stmt.bindText(encRefresh, at: 2)
        stmt.bindText(vaultID, at: 3)
        _ = stmt.step()
    }

    public static func isLikelyAccessToken(_ token: String) -> Bool {
        let clean = token.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.hasPrefix("126.") || clean.hasPrefix("24.") || clean.hasPrefix("121.") {
            return true
        }
        if clean.hasPrefix("127.") || clean.hasPrefix("122.") {
            return false
        }
        return clean.filter { $0 == "." }.count >= 2
    }

    /// 仅查询本 vault 自身持有的有效凭据（**不**继承 default 模板）。
    /// 用于 bootstrap 保护判断：继承来的 default 凭据不算"自己已有"。
    private func ownUsableRecord(_ vaultID: String) -> Record? {
        if let mem = Self.exactInMemoryToken(vaultID: vaultID),
           !mem.accessToken.isEmpty, Date() < mem.expiresAt {
            return mem
        }
        lock.lock()
        defer { lock.unlock() }
        let sql = """
        SELECT vault_id, access_token, refresh_token, expires_at, generation, needs_reauth
        FROM baidupan_tokens WHERE vault_id = ? LIMIT 1;
        """
        guard let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: sql) else { return nil }
        stmt.bindText(vaultID, at: 1)
        guard stmt.step() == SQLiteStatement.rowCode else { return nil }
        let rawAccess = stmt.columnText(at: 1)
        let rawRefresh = stmt.columnText(at: 2)
        let record = Record(
            vaultID: stmt.columnText(at: 0),
            accessToken: decryptToken(rawAccess),
            refreshToken: decryptToken(rawRefresh),
            expiresAt: Date(timeIntervalSince1970: stmt.columnDouble(at: 3)),
            generation: Int(stmt.columnInt64(at: 4)),
            needsReauth: stmt.columnInt64(at: 5) != 0
        )
        // 旧明文静默迁移为加密存储
        migratePlaintextIfNeeded(vaultID: record.vaultID, accessToken: rawAccess, refreshToken: rawRefresh)
        guard !record.accessToken.isEmpty, Date() < record.expiresAt else { return nil }
        return record
    }

    /// 预置已有 Token（支持自动识别 Access Token 或 Refresh Token）
    /// - 若为 Access Token (如 126.xxx / 24.xxx)：直接存为有效凭据（赋予 25 天有效期），可立即免刷新使用；
    /// - 若为 Refresh Token (如 127.xxx)：存为待刷新凭据，首次使用时自动走 OAuth 刷新流程。
    public func bootstrap(
        vaultID: String,
        appID: String,
        clientID: String,
        refreshToken: String
    ) throws {
        let clean = refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else { return }

        // Access Token 形态：用户显式提供完整凭证，直接覆盖写入本 vault，立即可用。
        if Self.isLikelyAccessToken(clean) {
            Self.setInMemoryToken(
                vaultID: vaultID,
                appID: appID,
                clientID: clientID,
                accessToken: clean,
                refreshToken: "",
                expiresAt: Date().addingTimeInterval(25 * 86400)
            )
            lock.lock()
            defer { lock.unlock() }
            // 用户直接填入 Access Token：赋予 25 天有效期（2,160,000 秒），直接可用
            let now = Date().timeIntervalSince1970
            let sql = """
            INSERT INTO baidupan_tokens
                (vault_id, app_id, client_id, access_token, refresh_token, expires_at,
                 generation, refreshing_by, refreshing_since, needs_reauth, updated_at)
            VALUES (?, ?, ?, ?, '', ?, 0, NULL, NULL, 0, ?)
            ON CONFLICT(vault_id) DO UPDATE SET
                app_id = excluded.app_id,
                client_id = excluded.client_id,
                access_token = excluded.access_token,
                expires_at = excluded.expires_at,
                needs_reauth = 0,
                updated_at = excluded.updated_at;
            """
            let stmt = try SQLiteStatement(db: conn.getHandle(), sql: sql)
            stmt.bindText(vaultID, at: 1)
            stmt.bindText(appID, at: 2)
            stmt.bindText(clientID, at: 3)
            stmt.bindText(try encryptToken(clean), at: 4)
            stmt.bindDouble(now + (25 * 86400), at: 5)
            stmt.bindDouble(now, at: 6)
            // DEF-104: 透传真实 sqlite step 返回码，禁止硬编码 -1 丢失归因（对齐 DEF-019 理想 code: rc）
            let rc = stmt.step()
            guard rc == SQLiteStatement.doneCode else {
                throw DatabaseError.stepFailed(sql: sql, code: rc, message: "bootstrap access_token failed")
            }
            return
        }

        // Refresh Token 形态的关键防护：仅当本 vault **自己**已有有效 access_token 时保护现有凭据，
        // 防止被仅有 refresh_token 的配置覆盖。default 模板继承不算"自己已有"。
        if let existing = ownUsableRecord(vaultID) {
            Logger.shared.info(.system, "🛡️ [BaiduPanTokenStore] Preserving active accessToken during bootstrap for vault \(vaultID)")
            lock.lock()
            defer { lock.unlock() }
            let sql = """
            INSERT INTO baidupan_tokens
                (vault_id, app_id, client_id, access_token, refresh_token, expires_at,
                 generation, refreshing_by, refreshing_since, needs_reauth, updated_at)
            VALUES (?, ?, ?, ?, ?, ?, 0, NULL, NULL, 0, ?)
            ON CONFLICT(vault_id) DO UPDATE SET
                app_id = excluded.app_id,
                client_id = excluded.client_id,
                access_token = CASE WHEN excluded.access_token != '' THEN excluded.access_token ELSE baidupan_tokens.access_token END,
                refresh_token = excluded.refresh_token,
                expires_at = CASE WHEN excluded.expires_at > 0 THEN excluded.expires_at ELSE baidupan_tokens.expires_at END,
                needs_reauth = 0,
                updated_at = excluded.updated_at;
            """
            let stmt = try SQLiteStatement(db: conn.getHandle(), sql: sql)
            let now = Date().timeIntervalSince1970
            stmt.bindText(vaultID, at: 1)
            stmt.bindText(appID, at: 2)
            stmt.bindText(clientID, at: 3)
            stmt.bindText(try encryptToken(existing.accessToken), at: 4)
            stmt.bindText(try encryptToken(clean), at: 5)
            stmt.bindDouble(existing.expiresAt.timeIntervalSince1970, at: 6)
            stmt.bindDouble(now, at: 7)
            // DEF-104: 透传真实 sqlite step 返回码，禁止硬编码 -1 丢失归因（对齐 DEF-019 理想 code: rc）
            let rc = stmt.step()
            guard rc == SQLiteStatement.doneCode else {
                throw DatabaseError.stepFailed(sql: sql, code: rc, message: "bootstrap preserve-access failed")
            }
            return
        }

        lock.lock()
        defer { lock.unlock() }
        let now = Date().timeIntervalSince1970
        let sql = """
        INSERT INTO baidupan_tokens
            (vault_id, app_id, client_id, access_token, refresh_token, expires_at,
             generation, refreshing_by, refreshing_since, needs_reauth, updated_at)
        VALUES (?, ?, ?, '', ?, 0, 0, NULL, NULL, 0, ?)
        ON CONFLICT(vault_id) DO UPDATE SET
            app_id = excluded.app_id,
            client_id = excluded.client_id,
            refresh_token = excluded.refresh_token,
            needs_reauth = 0,
            updated_at = excluded.updated_at;
        """
        let stmt = try SQLiteStatement(db: conn.getHandle(), sql: sql)
        stmt.bindText(vaultID, at: 1)
        stmt.bindText(appID, at: 2)
        stmt.bindText(clientID, at: 3)
        stmt.bindText(try encryptToken(clean), at: 4)
        stmt.bindDouble(now, at: 5)
        // DEF-104: 透传真实 sqlite step 返回码，禁止硬编码 -1 丢失归因（对齐 DEF-019 理想 code: rc）
        let rc = stmt.step()
        guard rc == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: sql, code: rc, message: "bootstrap failed")
        }
    }

    /// 克隆凭据（用于新建保险库时从 default 模板继承有效授权，避免消耗/旋转 refresh_token）
    public func cloneCredentials(from sourceVaultID: String, to targetVaultID: String) {
        if let src = Self.getInMemoryToken(vaultID: sourceVaultID), !src.accessToken.isEmpty {
            let targetExisting = Self.getInMemoryToken(vaultID: targetVaultID)
            if targetExisting == nil || targetExisting?.accessToken.isEmpty == true {
                Self.setInMemoryToken(
                    vaultID: targetVaultID,
                    appID: "",
                    clientID: "",
                    accessToken: src.accessToken,
                    refreshToken: src.refreshToken,
                    expiresAt: src.expiresAt,
                    generation: src.generation,
                    needsReauth: src.needsReauth
                )
            }
        }
        lock.lock()
        defer { lock.unlock() }
        let sql = """
        INSERT INTO baidupan_tokens
            (vault_id, app_id, client_id, access_token, refresh_token, expires_at,
             generation, refreshing_by, refreshing_since, needs_reauth, updated_at)
        SELECT ?, app_id, client_id, access_token, refresh_token, expires_at,
               generation, NULL, NULL, 0, ?
          FROM baidupan_tokens
         WHERE vault_id = ?
        ON CONFLICT(vault_id) DO UPDATE SET
            app_id = excluded.app_id,
            client_id = excluded.client_id,
            access_token = excluded.access_token,
            refresh_token = excluded.refresh_token,
            expires_at = excluded.expires_at,
            needs_reauth = 0,
            updated_at = excluded.updated_at;
        """
        guard let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: sql) else { return }
        stmt.bindText(targetVaultID, at: 1)
        stmt.bindDouble(Date().timeIntervalSince1970, at: 2)
        stmt.bindText(sourceVaultID, at: 3)
        _ = stmt.step()
        // db 行已克隆（密文随 INSERT...SELECT 复制），不再传播 UserDefaults 明文副本
        if let data = CredentialStore.shared.getBaiduPanToken(for: sourceVaultID) ?? CredentialStore.shared.getBaiduPanToken(for: "default") {
            _ = CredentialStore.shared.saveBaiduPanToken(data: data, for: targetVaultID)
        }
    }

    /// 强制将指定 vaultID 的 access_token 设为过期（用于收到 errno -6 强制走 OAuth 刷新）
    public func forceInvalidateToken(vaultID: String) {
        Self.inMemoryLock.lock()
        if let existing = Self.inMemoryTokens[vaultID] {
            Self.inMemoryTokens[vaultID] = Record(
                vaultID: existing.vaultID,
                accessToken: "",
                refreshToken: existing.refreshToken,
                expiresAt: Date(timeIntervalSince1970: 0),
                generation: existing.generation,
                needsReauth: false
            )
        }
        if vaultID != "default", let def = Self.inMemoryTokens["default"] {
            Self.inMemoryTokens["default"] = Record(
                vaultID: def.vaultID,
                accessToken: "",
                refreshToken: def.refreshToken,
                expiresAt: Date(timeIntervalSince1970: 0),
                generation: def.generation,
                needsReauth: false
            )
        }
        Self.inMemoryLock.unlock()

        lock.lock()
        defer { lock.unlock() }
        let sql = """
        UPDATE baidupan_tokens
           SET expires_at = 0, needs_reauth = 0, updated_at = ?
         WHERE vault_id = ?;
        """
        guard let handle = try? conn.getHandle(),
              let stmt = try? SQLiteStatement(db: handle, sql: sql) else { return }
        stmt.bindDouble(Date().timeIntervalSince1970, at: 1)
        stmt.bindText(vaultID, at: 2)
        _ = stmt.step()
    }

    /// 标记该 vaultID 的凭据需要重新授权（refresh_token 已失效）。
    /// 持久化到 db 并同步内存快照；下次成功授权/刷新时由 saveAuthorized/commitRefresh 解除。
    public func markNeedsReauth(_ vaultID: String) {
        Logger.shared.error(.system, "🚨 [BaiduPanTokenStore] Marking needs_reauth=1 for vaultID: \(vaultID)")
        // 稳定性观测：记录 needs_reauth 置位（掉线频率信号；fail-safe，不影响置位主流程）。
        stabilityRecorder.record(.needsReauthSet, vaultID: vaultID)
        Self.inMemoryLock.lock()
        if let existing = Self.inMemoryTokens[vaultID] {
            Self.inMemoryTokens[vaultID] = Record(
                vaultID: existing.vaultID,
                accessToken: existing.accessToken,
                refreshToken: existing.refreshToken,
                expiresAt: existing.expiresAt,
                generation: existing.generation,
                needsReauth: true
            )
        }
        Self.inMemoryLock.unlock()

        lock.lock()
        defer { lock.unlock() }
        let sql = """
        UPDATE baidupan_tokens
           SET needs_reauth = 1, refreshing_by = NULL, refreshing_since = NULL, updated_at = ?
         WHERE vault_id = ?;
        """
        guard let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: sql) else { return }
        stmt.bindDouble(Date().timeIntervalSince1970, at: 1)
        stmt.bindText(vaultID, at: 2)
        _ = stmt.step()
    }

    /// 查询是否存在任一需要重新授权的记录（掉线检测聚合用）。
    public func anyNeedsReauth() -> Bool {
        let sql = "SELECT COUNT(*) FROM baidupan_tokens WHERE needs_reauth = 1 AND access_token != '';"
        guard let handle = try? conn.getHandle(),
              let stmt = try? SQLiteStatement(db: handle, sql: sql),
              stmt.step() == SQLiteStatement.rowCode else { return false }
        return stmt.columnInt64(at: 0) > 0
    }

    /// 刷新成功后写回。CAS 失败说明期间被别的进程刷新过，返回 false。
    private func commitRefresh(
        vaultID: String,
        accessToken: String,
        refreshToken: String,
        expiresIn: Int,
        expectedGeneration: Int
    ) throws -> Bool {
        let now = Date().timeIntervalSince1970
        let newExpiresAt = Date(timeIntervalSince1970: now + TimeInterval(expiresIn))

        // 持久化一致性（DEF-126 后续）：加密必须先行。若 encryptToken 抛 keyUnavailable（密钥不可用），
        // 在更新内存【之前】就抛错——内存与 db 都保持旧值，避免「内存有新 token 但 db 没写」的跨进程不一致
        // （其它进程读 db 得旧 token → 用旧 refresh_token 刷新 → 误判掉线）。原顺序「先更新内存后加密」
        // 在加密失败时留下不一致窗口；提前加密后，失败即抛错，两侧一致保持旧值，上层重试。
        let encAccess = try encryptToken(accessToken)
        let encRefresh = try encryptToken(refreshToken)

        lock.lock()
        defer { lock.unlock() }
        let sql = """
        UPDATE baidupan_tokens
           SET access_token = ?, refresh_token = ?, expires_at = ?,
               generation = generation + 1,
               refreshing_by = NULL, refreshing_since = NULL,
               needs_reauth = 0, updated_at = ?
         WHERE vault_id = ? AND generation = ?;
        """
        let handle = try conn.getHandle()
        let stmt = try SQLiteStatement(db: handle, sql: sql)
        stmt.bindText(encAccess, at: 1)
        stmt.bindText(encRefresh, at: 2)
        stmt.bindDouble(now + TimeInterval(expiresIn), at: 3)
        stmt.bindDouble(now, at: 4)
        stmt.bindText(vaultID, at: 5)
        stmt.bindInt64(Int64(expectedGeneration), at: 6)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw StorageError.fileSystemError("Failed to persist the rotated Baidu OAuth credentials")
        }
        guard SQLiteConnection.changesCount(on: handle) > 0 else { return false }
        // The refresh token is single-use. Never publish a losing CAS value to
        // either memory or Keychain before the shared database accepts the pair.
        Self.setInMemoryToken(
            vaultID: vaultID,
            appID: "",
            clientID: "",
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: newExpiresAt,
            generation: expectedGeneration + 1
        )
        stabilityRecorder.record(.generationBump, vaultID: vaultID, detail: "gen \(expectedGeneration)->\(expectedGeneration + 1)")
        saveToDefaults(
            vaultID: vaultID,
            appID: "",
            clientID: "",
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresAt: newExpiresAt,
            generation: expectedGeneration + 1
        )
        return true
    }

    public func delete(vaultID: String) {
        // F-B-08：db/内存/Keychain 三处同步清理。原实现仅删 db 行，致内存快路径与 Keychain
        // 救生圈仍返回已删除凭据（readRecord L315 救生圈读成功会回写 db，使 delete 实际失效）。
        // 1) 内存：移除本 vault 条目；若 "default" 镜像当前正指向同一 vault，一并移除（setInMemoryToken
        //    在 vaultID!="default" 时会把同一 Record 写入 "default" 键作镜像，mirror.vaultID 即源 vaultID）。
        Self.inMemoryLock.lock()
        Self.inMemoryTokens.removeValue(forKey: vaultID)
        if vaultID != "default",
           let mirror = Self.inMemoryTokens["default"],
           mirror.vaultID == vaultID {
            Self.inMemoryTokens.removeValue(forKey: "default")
        }
        Self.inMemoryLock.unlock()
        // 2) Keychain 救生圈副本（saveToDefaults 写入的 baidupan-token-<vaultID>）
        CredentialStore.shared.deleteBaiduPanToken(for: vaultID)
        // 3) 加密 db 权威行
        lock.lock()
        defer { lock.unlock() }
        guard let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: "DELETE FROM baidupan_tokens WHERE vault_id = ?;") else { return }
        stmt.bindText(vaultID, at: 1)
        _ = stmt.step()
    }

    public func needsReauth(vaultID: String) -> Bool {
        (try? readRecord(vaultID))??.needsReauth ?? false
    }

    /// DEF-126：判定 token refresh 失败是否为认证失效（需用户重新扫码授权）。
    /// - `authenticationFailed` / `serverError(401)` → true（refresh_token 真失效，官方：refresh 失败即失效）
    /// - `URLError` / `networkError` / 超时 / 5xx / `DecodingError` → false（瞬态，不置 needs_reauth，让上层重试）
    private static func isRefreshAuthFailure(_ error: Error) -> Bool {
        guard let se = error as? StorageError else { return false }
        switch se {
        case .authenticationFailed:
            return true
        case .serverError(let statusCode, _) where statusCode == 401:
            return true
        default:
            return false
        }
    }

    // MARK: - 对外：取有效 access_token（必要时跨进程 single-flight 刷新）

    /// 返回可用 access_token；必要时执行刷新。
    /// - Parameter refresh: 真正的网络刷新动作，由 APIClient 注入，避免本层依赖 URLSession。
    public func validAccessToken(
        vaultID: String,
        refresh: (_ refreshToken: String) async throws -> (access: String, refresh: String, expiresIn: Int)
    ) async throws -> String {

        let owner = "\(ProcessInfo.processInfo.processIdentifier)-\(UUID().uuidString)"

        for _ in 0..<Self.maxWaitIterations {
            try Task.checkCancellation()
            // —— 快路径 ——
            var record = try readRecord(vaultID)
            if record == nil, vaultID != "default" {
                // 当前 vaultID 尚无记录时，尝试从 default 克隆凭据
                if let def = try? readRecord("default"), !def.accessToken.isEmpty {
                    Logger.shared.info(.system, "🔄 [BaiduPanTokenStore] Auto-cloning credentials from default to \(vaultID)")
                    cloneCredentials(from: "default", to: vaultID)
                    record = try? readRecord(vaultID)
                }
            }
            if record == nil {
                record = Self.getInMemoryToken(vaultID: vaultID) ?? (vaultID != "default" ? Self.getInMemoryToken(vaultID: "default") : nil)
            }
            guard let current = record else {
                Logger.shared.error(.system, "❌ [BaiduPanTokenStore] No record found for vaultID: \(vaultID) in db: \(self.conn.dbPath.path)")
                throw StorageError.authenticationFailed
            }
            Logger.shared.info(.system, "🔑 [BaiduPan validAccessToken] vaultID: \(vaultID), accessLen: \(current.accessToken.count), refreshLen: \(current.refreshToken.count), expiresAt: \(current.expiresAt), needsReauth: \(current.needsReauth ? 1 : 0)")
            // 只要当前 accessToken 依然有效且非空，直接使用，绝不因历史 needsReauth 误杀
            if !current.accessToken.isEmpty {
                if Date().addingTimeInterval(Self.refreshMargin) < current.expiresAt {
                    return current.accessToken
                }
                // Manually provided access tokens are usable until their actual expiry,
                // but never keep sending a known expired token indefinitely.
                if current.refreshToken.isEmpty, Date() < current.expiresAt {
                    return current.accessToken
                }
            }
            if current.needsReauth {
                // 灾难恢复通道（Keychain 救生圈）：refresh_token 失效（needs_reauth=1）但 Keychain 副本
                // access_token 仍有效（非空 + 未过期）时临时救援。读成功即回写权威 db（baidupan_tokens），
                // 解除 needs_reauth=0 并覆盖 access/refresh/expiresAt 为副本有效值（与 readRecord 救生圈路径 A 语义一致）。
                // 内容清单=TokenPayload 8 字段：vaultID/appID/clientID/accessToken/refreshToken/expiresAt/generation/needsReauth。
                if let kcData = CredentialStore.shared.getBaiduPanToken(for: vaultID) ?? (vaultID != "default" ? CredentialStore.shared.getBaiduPanToken(for: "default") : nil),
                   let kcPayload = try? JSONDecoder().decode(TokenPayload.self, from: kcData),
                   !kcPayload.accessToken.isEmpty,
                   Date() < kcPayload.expiresAt {
                    Logger.shared.info(.system, "🎉 [BaiduPanTokenStore] Rescued from needsReauth via Keychain token for \(vaultID)!")
                    Self.setInMemoryToken(
                        vaultID: vaultID,
                        appID: kcPayload.appID,
                        clientID: kcPayload.clientID,
                        accessToken: kcPayload.accessToken,
                        refreshToken: kcPayload.refreshToken,
                        expiresAt: kcPayload.expiresAt,
                        generation: kcPayload.generation,
                        needsReauth: false
                    )
                    // DEF-097：密钥不可用时短路救援回写，直接返回明文 token（fail-open 吞错族）。
                    // 对齐同文件 readRecord:351（`if SecureEnvelope.isKeyAvailable, let stmt`）
                    // 与 migratePlaintextIfNeeded:669（`guard isKeyAvailable else { return }`）的 skip-write 降级先例，
                    // 防下方 rescueUpsert 绑定阶段的 `try encryptToken` 在密钥不可用时抛 SecureEnvelopeError.keyUnavailable
                    // 穿透 async validAccessToken（救援通道宗旨=fail-open 尽力返回 token，内存已更新，回写非必需）。
                    guard SecureEnvelope.isKeyAvailable else { return kcPayload.accessToken }
                    // 回写权威 db（D-06 凭据收口 / AC-4）：INSERT...ON CONFLICT 全覆盖 access/refresh/expiresAt、
                    // needs_reauth=0；generation 保留现有不递增（`generation = baidupan_tokens.generation`）——
                    // 救援是恢复非刷新，递增会破坏 single-flight CAS 语义（A.1.3 租约前提，AD-11 R-3）。
                    // 回写失败（沙盒无写权限，stmt 为 nil）不阻塞返回（内存已更新，与 commitRefresh 同策略）。
                    let rescueUpsert = """
                    INSERT INTO baidupan_tokens
                        (vault_id, app_id, client_id, access_token, refresh_token, expires_at,
                         generation, refreshing_by, refreshing_since, needs_reauth, updated_at)
                    VALUES (?, ?, ?, ?, ?, ?, 0, NULL, NULL, 0, ?)
                    ON CONFLICT(vault_id) DO UPDATE SET
                        app_id = excluded.app_id,
                        client_id = excluded.client_id,
                        access_token = excluded.access_token,
                        refresh_token = excluded.refresh_token,
                        expires_at = excluded.expires_at,
                        needs_reauth = 0,
                        generation = baidupan_tokens.generation,
                        updated_at = excluded.updated_at;
                    """
                    if let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: rescueUpsert) {
                        let now = Date().timeIntervalSince1970
                        stmt.bindText(vaultID, at: 1)
                        stmt.bindText(kcPayload.appID, at: 2)
                        stmt.bindText(kcPayload.clientID, at: 3)
                        stmt.bindText(try encryptToken(kcPayload.accessToken), at: 4)
                        stmt.bindText(try encryptToken(kcPayload.refreshToken), at: 5)
                        stmt.bindDouble(kcPayload.expiresAt.timeIntervalSince1970, at: 6)
                        stmt.bindDouble(now, at: 7)
                        _ = stmt.step()
                    }
                    return kcPayload.accessToken
                }
                Logger.shared.error(.system, "❌ [BaiduPanTokenStore] Record needsReauth for vaultID: \(vaultID)")
                throw StorageError.authenticationFailed
            }

            // —— 是否有活跃租约 ——
            if let lease = try readLeaseOwner(vaultID),
               let since = lease.since,
               let leaseOwner = lease.owner,
               leaseOwner != owner,
               Date().timeIntervalSince(since) < Self.leaseDuration {
                try await Task.sleep(nanoseconds: Self.pollInterval)
                continue
            }

            // —— 原子抢占租约（空闲或 stale 方可抢，单条 UPDATE + changes 判定，DEF-103 F-B-02）——
            let acquired = try acquireLease(vaultID: vaultID, owner: owner)
            guard acquired else {
                try await Task.sleep(nanoseconds: Self.pollInterval)
                continue
            }
            defer { releaseLease(vaultID: vaultID, owner: owner) }

            // —— 抢占后双检：可能已有其他进程刚刷完 ——
            guard let afterLease = (try? readRecord(vaultID)) ?? Self.getInMemoryToken(vaultID: vaultID) else {
                Logger.shared.error(.system, "❌ [BaiduPanTokenStore] afterLease record not found for vaultID: \(vaultID)")
                throw StorageError.authenticationFailed
            }
            if Date().addingTimeInterval(Self.refreshMargin) < afterLease.expiresAt, !afterLease.accessToken.isEmpty {
                return afterLease.accessToken
            }
            if afterLease.needsReauth {
                Logger.shared.error(.system, "❌ [BaiduPanTokenStore] afterLease needsReauth for vaultID: \(vaultID)")
                throw StorageError.authenticationFailed
            }
            guard !afterLease.refreshToken.isEmpty else {
                Logger.shared.error(.system, "❌ [BaiduPanTokenStore] afterLease refreshToken is empty for vaultID: \(vaultID)")
                markNeedsReauth(vaultID)
                throw StorageError.authenticationFailed
            }

            // —— 网络 I/O（锁外）——
            let expectedGeneration = afterLease.generation
            do {
                let result = try await refresh(afterLease.refreshToken)
                let committed = try commitRefresh(
                    vaultID: vaultID,
                    accessToken: result.access,
                    refreshToken: result.refresh,
                    expiresIn: result.expiresIn,
                    expectedGeneration: expectedGeneration
                )
                if committed {
                    return result.access
                }
                // 期间被别人刷新过 → 读对方的值
                guard let winner = try readRecord(vaultID, preferCache: false),
                      winner.vaultID == vaultID, winner.generation > expectedGeneration,
                      !winner.needsReauth, !winner.accessToken.isEmpty, winner.expiresAt > Date() else {
                    throw StorageError.networkError("Baidu OAuth refresh was superseded; wait for the current credential")
                }
                return winner.accessToken
            } catch {
                // DEF-126：原 catch 无差别 markNeedsReauth，导致 URLError/超时/5xx 等瞬态网络错误
                // 也被置位 needs_reauth，迫使用户重新扫码授权。按错误类型区分：
                // - authenticationFailed / refreshToken 真失效（401）→ markNeedsReauth（用户需重新授权）
                // - URLError / networkError / 超时 / 5xx / 解码错误 → 仅 rethrow，不置位，让上层重试
                if Self.isRefreshAuthFailure(error) {
                    // DEF-126 后续（防 needs_reauth 震荡）：auth 类失败置位前先重读 db 权威态。
                    // 场景：进程 B 用「过期 refresh_token」刷新（进程 A 已刷新并换发新的），失败后
                    //   若直接 markNeedsReauth 会把整个 vault 判死——但 A 其实已刷出有效新 token。
                    // 判定：若 db generation 已 > 本进程刷新前的 expectedGeneration，且新记录未过期、
                    //   非 needsReauth → 说明别的进程已刷成功，本进程是「用了旧值」的假失效，
                    //   不置 needs_reauth，直接复用新 token（消除掉线/恢复震荡）。
                    //   generation 未变 = 单进程真失效 → 维持原行为 markNeedsReauth。
                    //   ⚠️ winner.vaultID == vaultID 守卫：readRecord 在本 vault 无可用自有记录时会
                    //   继承 default 模板（返回 vaultID="default" 的记录），其 generation 与本 vault 的
                    //   expectedGeneration 不可比——必须排除，否则会把 default 的「继承记录」误判为
                    //   「peer 已刷成功」，掩盖本 vault 真失效。只认本 vault 自有行（与 commitRefresh
                    //   只写本 vault 行、expectedGeneration 只针对本 vault 行的语义一致）。
                    if let winner = try? readRecord(vaultID),
                       winner.vaultID == vaultID,
                       winner.generation > expectedGeneration,
                       !winner.accessToken.isEmpty,
                       Date().addingTimeInterval(Self.refreshMargin) < winner.expiresAt,
                       !winner.needsReauth {
                        Logger.shared.info(.system, "🔄 [BaiduPanTokenStore] Auth-failure oscillation guard: peer already refreshed vaultID=\(vaultID) (gen \(expectedGeneration)→\(winner.generation)); reusing peer token, NOT marking needsReauth")
                        Self.setInMemoryToken(
                            vaultID: vaultID,
                            appID: "",
                            clientID: "",
                            accessToken: winner.accessToken,
                            refreshToken: winner.refreshToken,
                            expiresAt: winner.expiresAt,
                            generation: winner.generation,
                            needsReauth: false
                        )
                        return winner.accessToken
                    }
                    markNeedsReauth(vaultID)
                }
                throw error
            }
        }

        throw StorageError.networkError("BaiduPan token refresh lease wait timed out")
    }

    // MARK: - dlink 缓存（8 小时有效）

    public func cachedDlink(path: String) -> (dlink: String, fsID: UInt64)? {
        lock.lock()
        defer { lock.unlock() }
        let sql = "SELECT fs_id, dlink, expires_at FROM baidupan_dlinks WHERE path = ? LIMIT 1;"
        guard let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: sql) else { return nil }
        stmt.bindText(path, at: 1)
        guard stmt.step() == SQLiteStatement.rowCode else { return nil }
        let expires = stmt.columnDouble(at: 2)
        guard Date().timeIntervalSince1970 < expires else { return nil }
        return (stmt.columnText(at: 1), UInt64(bitPattern: stmt.columnInt64(at: 0)))
    }

    public func storeDlink(path: String, dlink: String, fsID: UInt64, validFor: TimeInterval = 8 * 3600) {
        lock.lock()
        defer { lock.unlock() }
        let sql = """
        INSERT INTO baidupan_dlinks (path, fs_id, dlink, expires_at, updated_at)
        VALUES (?, ?, ?, ?, ?)
        ON CONFLICT(path) DO UPDATE SET
            fs_id = excluded.fs_id, dlink = excluded.dlink,
            expires_at = excluded.expires_at, updated_at = excluded.updated_at;
        """
        guard let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: sql) else { return }
        let now = Date().timeIntervalSince1970
        stmt.bindText(path, at: 1)
        stmt.bindInt64(Int64(bitPattern: fsID), at: 2)
        stmt.bindText(dlink, at: 3)
        stmt.bindDouble(now + validFor - 300, at: 4) // 提前 5 分钟失效
        stmt.bindDouble(now, at: 5)
        _ = stmt.step()
    }

    public func invalidateDlink(path: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: "DELETE FROM baidupan_dlinks WHERE path = ?;") else { return }
        stmt.bindText(path, at: 1)
        _ = stmt.step()
    }

    // MARK: - 上传检查点

    public func loadCheckpoint(path: String) -> BaiduPanUploadCheckpoint? {
        lock.lock()
        defer { lock.unlock() }
        let sql = """
        SELECT uploadid, size, slice_size, rtype, block_md5, completed, slice_md5s, state
        FROM baidupan_upload_checkpoints WHERE path = ? LIMIT 1;
        """
        guard let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: sql) else { return nil }
        stmt.bindText(path, at: 1)
        guard stmt.step() == SQLiteStatement.rowCode else { return nil }
        let decoder = JSONDecoder()
        let blockMD5 = (try? decoder.decode([String].self, from: Data(stmt.columnText(at: 4).utf8))) ?? []
        let completed = (try? decoder.decode([Int].self, from: Data(stmt.columnText(at: 5).utf8))) ?? []
        let sliceMD5s = (try? decoder.decode([String].self, from: Data(stmt.columnText(at: 6).utf8))) ?? []
        let state = BaiduPanUploadCheckpoint.State(rawValue: stmt.columnText(at: 7)) ?? .precreated
        return BaiduPanUploadCheckpoint(
            path: path,
            uploadid: stmt.columnText(at: 0),
            size: stmt.columnInt64(at: 1),
            sliceSize: stmt.columnInt64(at: 2),
            rtype: Int(stmt.columnInt64(at: 3)),
            blockMD5: blockMD5,
            completedSlices: completed,
            sliceMD5s: sliceMD5s,
            state: state
        )
    }

    public func saveCheckpoint(_ cp: BaiduPanUploadCheckpoint) {
        lock.lock()
        defer { lock.unlock() }
        let encoder = JSONEncoder()
        let blockData = (try? encoder.encode(cp.blockMD5)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let completedData = (try? encoder.encode(cp.completedSlices)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let sliceData = (try? encoder.encode(cp.sliceMD5s)).flatMap { String(data: $0, encoding: .utf8) } ?? "[]"
        let sql = """
        INSERT INTO baidupan_upload_checkpoints
            (path, uploadid, size, slice_size, rtype, block_md5, completed, slice_md5s, state, updated_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(path) DO UPDATE SET
            uploadid = excluded.uploadid, size = excluded.size,
            slice_size = excluded.slice_size, rtype = excluded.rtype,
            block_md5 = excluded.block_md5, completed = excluded.completed,
            slice_md5s = excluded.slice_md5s, state = excluded.state,
            updated_at = excluded.updated_at;
        """
        guard let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: sql) else { return }
        stmt.bindText(cp.path, at: 1)
        stmt.bindText(cp.uploadid, at: 2)
        stmt.bindInt64(cp.size, at: 3)
        stmt.bindInt64(cp.sliceSize, at: 4)
        stmt.bindInt64(Int64(cp.rtype), at: 5)
        stmt.bindText(blockData, at: 6)
        stmt.bindText(completedData, at: 7)
        stmt.bindText(sliceData, at: 8)
        stmt.bindText(cp.state.rawValue, at: 9)
        stmt.bindDouble(Date().timeIntervalSince1970, at: 10)
        _ = stmt.step()
    }

    public func clearCheckpoint(path: String) {
        lock.lock()
        defer { lock.unlock() }
        guard let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: "DELETE FROM baidupan_upload_checkpoints WHERE path = ?;") else { return }
        stmt.bindText(path, at: 1)
        _ = stmt.step()
    }

    // MARK: - 用户信息 / 会员档位缓存

    public func cachedTier(vaultID: String, maxAge: TimeInterval = 6 * 3600) -> BaiduPanTier? {
        lock.lock()
        defer { lock.unlock() }
        let sql = "SELECT vip_type, fetched_at FROM baidupan_user_info WHERE vault_id = ? LIMIT 1;"
        guard let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: sql) else { return nil }
        stmt.bindText(vaultID, at: 1)
        guard stmt.step() == SQLiteStatement.rowCode else { return nil }
        let fetchedAt = stmt.columnDouble(at: 1)
        guard Date().timeIntervalSince1970 - fetchedAt < maxAge else { return nil }
        return BaiduPanTier(vipType: Int(stmt.columnInt64(at: 0)))
    }

    public func storeUserInfo(vaultID: String, uk: UInt64?, baiduName: String?, netdiskName: String?, vipType: Int, total: Int64?, used: Int64?) {
        lock.lock()
        defer { lock.unlock() }
        let sql = """
        INSERT INTO baidupan_user_info
            (vault_id, uk, baidu_name, netdisk_name, vip_type, total, used, fetched_at)
        VALUES (?, ?, ?, ?, ?, ?, ?, ?)
        ON CONFLICT(vault_id) DO UPDATE SET
            uk = excluded.uk, baidu_name = excluded.baidu_name,
            netdisk_name = excluded.netdisk_name, vip_type = excluded.vip_type,
            total = excluded.total, used = excluded.used, fetched_at = excluded.fetched_at;
        """
        guard let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: sql) else { return }
        stmt.bindText(vaultID, at: 1)
        stmt.bindInt64(Int64(bitPattern: uk ?? 0), at: 2)
        stmt.bindText(baiduName ?? "", at: 3)
        stmt.bindText(netdiskName ?? "", at: 4)
        stmt.bindInt64(Int64(vipType), at: 5)
        stmt.bindInt64(total ?? 0, at: 6)
        stmt.bindInt64(used ?? 0, at: 7)
        stmt.bindDouble(Date().timeIntervalSince1970, at: 8)
        _ = stmt.step()
    }

    /// REQ001-A.2.7：云端容量缓存读取器（仿 cachedTier 范式；AD-42 R-2 裁决 TTL 15min——quota 变动显著快于 vip 档位）
    /// 0 值 nil 化（B-4 / R-2 注）：新账号 storeUserInfo 以 `?? 0` 入库，total<=0 视为「未知」返回 nil，防 UI 显示假 0
    public func cachedQuota(vaultID: String, maxAge: TimeInterval = 15 * 60) -> (total: Int64, used: Int64)? {
        lock.lock()
        defer { lock.unlock() }
        let sql = "SELECT total, used, fetched_at FROM baidupan_user_info WHERE vault_id = ? LIMIT 1;"
        guard let stmt = try? SQLiteStatement(db: conn.getHandle(), sql: sql) else { return nil }
        stmt.bindText(vaultID, at: 1)
        guard stmt.step() == SQLiteStatement.rowCode else { return nil }
        let fetchedAt = stmt.columnDouble(at: 2)
        guard Date().timeIntervalSince1970 - fetchedAt < maxAge else { return nil }
        let total = stmt.columnInt64(at: 0)
        let used = stmt.columnInt64(at: 1)
        guard total > 0 else { return nil }
        return (total, used)
    }
}