//
//  PayloadJanitor.swift
//  CloudDriveSync
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.4.2「孤儿 payload 清理（>2h 无主）」（G-C.4 / sync-spec §5 第 2 条 / AD-90 R-a~R-g）。
//    spec §5 原文锚定：「扫描 Payloads/ 目录下的所有文件，与 item_generations 和
//    sync_operations_wal 对账。任何不在数据库中、且修改时间超过 2 小时的无主临时文件
//    才允许安全物理删除。」
//
//  裁决落地（AD-90 七项全采纳推荐）：
//    R-a②  basename 语义双键对账（payload_path basename 集 ∪ WAL.payload_id basename 集，
//            不分池统一判定；E.3.1 双轨期 UUID/sha256 混合共存均覆盖，拒启发式正则分流）。
//    R-b①  接线点=SyncService+WALExecution processWALQueueAsync 内（lease+sleepAssertion
//            持有期、flag=false 不可达=现网零行为变更最保守侧）；flag=false 留缝=DEF-172 登记。
//    R-c①  时间源=contentModificationDate（mtime；VFSEncryption sweepStaleSecureTempFiles
//            >1h 先例），阈值严格 mtime < now-2h（等于 2h 整不删，宁保守）。
//    R-d①  集合键判定（sha 文件被 N 行 generation 引用时 basename ∈ payload_path 集即保护，
//            与计数具体值无关；payloadReferenceCount 逐文件调用=O(n) SQL 浪费拒②）。
//            ③touch mtime 加固=登记不预先实现（YAGNI，引用保护已 fail-closed）。
//    R-e①  G-C.4 字面翻转条件（AD-31 口径）——翻转裁决归 gatekeeper/chief，本任务不管。
//    R-f①  cancelled 行天然非孤儿（AD-86 R-3 方案③不删行口径：generation 行保留→
//            payload_path 引用链完整→集合键命中保护；物理清理归 D.6.1.3 引用计数驱动，
//            本清洁工绝不物理删除任何 DB 有引用行的 payload）。
//    R-g①  legacy 共享池 fail-closed 键必采（pending_uploads 为 legacy/sync_v2 共享物理池：
//            SyncConflictResolver 分叉副本/VFSLocalCopy 等在途暂存仅 sync_metadata.local_path
//            记录；referencesLocalPathsPersistent 查询失败 `(try?) ?? true`=视为受保护跳过，
//            JournalRecovery:120 先例；查询失败的键按 protected 处理，fail-closed 不可逆方向）。
//
//  fail-closed 三段铁律（宁可漏删不可误删）：
//    ① sync_v2 集合快照加载失败 → 整轮抛错返回零删除（调用方 do-catch 只记日志）；
//    ② legacy metadata 查询失败/legacyMetadataStore==nil → staging 池视为全部受保护跳过，
//      Payloads 池（纯 sync_v2 池）不受影响照常清扫；
//    ③ 删除前二次校验（TOCTOU）：快照加载→枚举→判定→删除窗口内新落入引用的文件
//      在删除动作前重读集合命中即跳过；重读失败同样按受保护跳过。
//  写中防护（分析 §5.2）：2h 阈值余量——正在写入的文件 mtime 持续刷新≈now，绝无可能过阈值。
//  日志纪律：仅输出计数与 basename（UUID/sha256 文件名属密文态派生，非明文机密，
//            对齐 VFSEncryption 头注先例）。
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence

/// 孤儿 payload 清洁工（纯值类型工具，持 sync_v2 连接与 vaultId）。
public struct PayloadJanitor {

    private let syncDatabase: SQLiteConnection
    private let vaultId: String
    /// legacy 引用键来源（R-g①）。nil → staging 池整轮 fail-closed 跳过（引用状态未知绝不删字节）。
    private let legacyMetadataStore: SyncMetadataStore?
    /// Journal-first creates own payload bytes before either sync track exists.
    private let createAcceptanceQueue: OfflineSyncQueue?
    private let systemFirst: Bool

    /// T-8 测试缝（默认 nil=无行为变更）：初始集合快照加载完成后、任何删除动作前触发一次。
    /// 用于在测试中模拟「快照后、删除前并发 commit 落引用行」的 TOCTOU 竞态（分析 §5.3）。
    /// 生产接线不注入（WALExecution 用便捷 init，恒 nil）。
    var snapshotObserver: (() throws -> Void)?

    public init(syncDatabase: SQLiteConnection, vaultId: String,
                legacyMetadataStore: SyncMetadataStore? = nil,
                createAcceptanceQueue: OfflineSyncQueue? = nil,
                snapshotObserver: (() throws -> Void)? = nil, systemFirst: Bool = false) {
        self.syncDatabase = syncDatabase
        self.vaultId = vaultId
        self.legacyMetadataStore = legacyMetadataStore
        self.createAcceptanceQueue = createAcceptanceQueue
        self.snapshotObserver = snapshotObserver
        self.systemFirst = systemFirst
    }

    // MARK: - 公开入口（sweepOrphanPayloads）

    /// 双池清扫：先 staging 池（pending_uploads，含 legacy 引用键）后 Payloads 池（纯 sync_v2）。
    /// threshold 取判定时刻单次快照 now-7200s（R-c①，避免逐文件时钟漂移）。
    /// - Returns: 两池各自物理删除计数（供日志与测试断言）。
    /// - Throws: sync_v2 集合快照加载失败（fail-closed ①，整轮零删除，调用方 do-catch 记日志）。
    @discardableResult
    public func sweepOrphanPayloads() throws -> (stagingDeleted: Int, payloadsDeleted: Int) {
        let threshold = Date().addingTimeInterval(-7200)
        if systemFirst {
            guard let queue = createAcceptanceQueue, legacyMetadataStore != nil else { return (0, 0) }
            let journal = try queue.commitJournalContents()
            guard journal.entries.isEmpty, journal.malformedEntryIDs.isEmpty else { return (0, 0) }
        }
        // ① 初始集合快照（fail-closed ①：任一 SELECT 失败整轮抛错零删除）。
        var protected = try loadWALPayloadIdSet()
        protected.formUnion(try loadGenerationBasenameSet())
        if let createAcceptanceQueue {
            protected.formUnion(try createAcceptanceQueue.createAcceptancePayloadBasenames())
        }

        // T-8 测试缝：快照后、删除前注入（生产恒 nil）。
        try snapshotObserver?()

        let vaultDir = CloudDrivePaths.vaultDirectory(for: vaultId)
        let stagingDir = vaultDir.appendingPathComponent("pending_uploads", isDirectory: true)
        let payloadsDir = vaultDir.appendingPathComponent("Payloads", isDirectory: true)

        // ② staging 池：legacyMetadataStore==nil → 整池 fail-closed 跳过（R-g①）。
        var stagingDeleted = 0
        if legacyMetadataStore != nil {
            stagingDeleted = try sweepPool(dir: stagingDir, protectedBasenames: protected,
                                           threshold: threshold, useLegacyKey: true,
                                           poolLabel: "pending_uploads")
        } else {
            Logger.shared.warning(.sync, "Payload janitor: legacy metadata store unavailable, skipping staging pool (fail-closed)")
        }
        // ③ Payloads 池（纯 sync_v2 池，无 legacy 消费方，不受 fail-closed ②影响）。
        let payloadsDeleted = try sweepPool(dir: payloadsDir, protectedBasenames: protected,
                                            threshold: threshold, useLegacyKey: false,
                                            poolLabel: "Payloads")
        if stagingDeleted > 0 || payloadsDeleted > 0 {
            Logger.shared.info(.sync, "Payload janitor swept vault: staging deleted=\(stagingDeleted), payloads deleted=\(payloadsDeleted)")
        }
        return (stagingDeleted, payloadsDeleted)
    }

    // System-first cleanup is separate from legacy orphan GC. Historical
    // generation rows are kept: only their now-unneeded physical bytes go away.
    // Caller must hold the same cross-process commit lease used by Finder
    // acceptance/read snapshots, and the consumer lease for queue sweeps.
    func reclaimConfirmedPayloads(candidates:[URL]? = nil) throws -> Int {
        guard let store = legacyMetadataStore, let queue = createAcceptanceQueue else { return 0 }
        let directory = CloudDrivePaths.vaultDirectory(for: vaultId).appendingPathComponent("Payloads", isDirectory: true)
        let files:[URL]
        if let candidates { files=candidates } else {
            guard let listing = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey], options: [.skipsHiddenFiles]) else { return 0 }
            files=listing
        }
        // No in-flight journal can authorize physical reclaim, even if its
        // reference has not reached one or both databases yet.
        let journal = try queue.commitJournalContents()
        guard journal.entries.isEmpty, journal.malformedEntryIDs.isEmpty else { return 0 }
        let acceptance = try queue.createAcceptancePayloadBasenames()
        let pending = try queue.allItemsPersistent()
        var deleted = 0
        for url in files {
            let hash = url.lastPathComponent
            guard hash.count == 64, hash.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }),
                  !acceptance.contains(hash),
                  url.standardizedFileURL.path == SyncGenerationCommitter.payloadPath(forSha: hash, vaultId: vaultId),
                  let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]),
                  info.isRegularFile == true, info.isSymbolicLink == false, let size = info.fileSize,
                  !pending.contains(where: { Self.references($0.operation, url: url) }),
                  try !store.referencesLocalPathsPersistent([url.path]) else { continue }

            let stmt = try SQLiteStatement(db: try syncDatabase.getHandle(), sql: """
                SELECT g.object_id, g.size, g.is_dirty, g.confirmed_at, g.etag_received,
                       g.sha256, g.generation_id, s.current_generation, s.sync_status,
                       EXISTS(SELECT 1 FROM sync_operations_wal w WHERE w.vault_id=g.vault_id
                           AND w.generation=g.generation_id AND w.phase='succeeded'
                           AND w.operation_type IN ('createFile','modifyContent')),
                       EXISTS(SELECT 1 FROM sync_operations_wal w WHERE w.vault_id=g.vault_id
                           AND w.generation=g.generation_id AND w.phase<>'succeeded'),
                       EXISTS(SELECT 1 FROM cache_leases l WHERE l.vault_id=g.vault_id
                           AND l.object_id=g.object_id AND l.expires_at>?)
                FROM item_generations g LEFT JOIN sync_items s ON s.vault_id=g.vault_id AND s.object_id=g.object_id
                WHERE g.vault_id=? AND (g.payload_path=? OR g.sha256=?);
                """)
            stmt.bindDouble(Date().timeIntervalSince1970, at: 1)
            stmt.bindText(vaultId, at: 2)
            stmt.bindText(url.path, at: 3)
            stmt.bindText(hash, at: 4)
            var sawGeneration = false
            var safe = true
            while true {
                let code = stmt.step()
                if code == SQLiteStatement.doneCode { break }
                guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect confirmed payload owners") }
                sawGeneration = true
                let object = stmt.columnText(at: 0)
                guard stmt.columnInt64(at: 1) == Int64(size), !stmt.columnBool(at: 2),
                      stmt.columnOptionalDouble(at: 3) != nil,
                      let tag = ContentRevision.canonicalStrongETag(stmt.columnOptionalText(at: 4)),
                      stmt.columnText(at: 5) == hash, stmt.columnText(at: 8) == "synced",
                      stmt.columnBool(at: 9), !stmt.columnBool(at: 10), !stmt.columnBool(at: 11),
                      !pending.contains(where: { $0.operation.fileId == object }),
                      let metadata = try store.getMetadataPersistent(fileId: object),
                      metadata.syncStatus == .cloudOnly || metadata.syncStatus == .synced,
                      metadata.localPath == nil,
                      ContentRevision.canonicalStrongETag(metadata.remoteETag) != nil else {
                    safe = false
                    break
                }
                if stmt.columnText(at: 6) == stmt.columnOptionalText(at: 7),
                   (!ContentRevision.sameStrongETag(metadata.remoteETag, tag) || metadata.size != Int64(size)) {
                    safe = false
                    break
                }
            }
            guard sawGeneration && safe, try !hasUnconfirmedOwner(url: url, hash: hash) else { continue }
            // Only canonical immutable payload names are eligible; the hash
            // protects against corrupt or replaced local bytes.
            guard try CreateAcceptanceCoordinator.sha256Hex(of: url) == hash else { continue }
            try FileManager.default.removeItem(at: url)
            deleted += 1
        }
        if deleted > 0 { Logger.shared.info(.sync, "Reclaimed confirmed upload payloads: count=\(deleted)") }
        return deleted
    }

    // A successful WAL operation may still have its original UUID source
    // after the shared hash payload was published. The same durable ownership
    // checks apply, including on restart after receipt retirement.
    func reclaimConfirmedStages(candidates:[URL]? = nil) throws -> Int {
        let directory = CloudDrivePaths.vaultDirectory(for: vaultId).appendingPathComponent("pending_uploads", isDirectory: true)
        let files:[URL]
        if let candidates { files=candidates } else {
            guard let listing = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.fileSizeKey], options: [.skipsHiddenFiles]) else { return 0 }
            files=listing
        }
        var deleted = 0
        for url in files {
            guard try canRemoveCompletedStage(url),
                  let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { continue }
            let stmt = try SQLiteStatement(db: try syncDatabase.getHandle(), sql: """
                SELECT w.phase, w.payload_size, w.payload_hash, g.is_dirty, g.confirmed_at, g.etag_received
                FROM sync_operations_wal w LEFT JOIN item_generations g ON g.vault_id=w.vault_id
                   AND g.generation_id=w.generation
                WHERE w.vault_id=? AND w.payload_id=?;
                """)
            stmt.bindText(vaultId, at: 1)
            stmt.bindText(url.lastPathComponent, at: 2)
            var hash: String?
            var safe = true
            while true {
                let code = stmt.step()
                if code == SQLiteStatement.doneCode { break }
                guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect completed staging owners") }
                guard stmt.columnText(at: 0) == "succeeded", stmt.columnInt64(at: 1) == Int64(size),
                      let digest = stmt.columnOptionalText(at: 2), digest.count == 64,
                      (hash == nil || hash == digest), !stmt.columnBool(at: 3),
                      stmt.columnOptionalDouble(at: 4) != nil,
                      ContentRevision.canonicalStrongETag(stmt.columnOptionalText(at: 5)) != nil,
                      try !hasUnconfirmedOwner(url: url, hash: digest) else {
                    safe = false
                    break
                }
                hash = digest
            }
            guard safe, let hash, try CreateAcceptanceCoordinator.sha256Hex(of: url) == hash else { continue }
            // A dirty shared generation might need this UUID fallback if
            // publication failed; never remove it while a hash owner is pending.
            try FileManager.default.removeItem(at: url)
            deleted += 1
        }
        if deleted > 0 { Logger.shared.info(.sync, "Reclaimed confirmed staging sources: count=\(deleted)") }
        return deleted
    }

    // UUID staging is not content-addressed; other pending tasks and recovery
    // records may still refer to the same URL. Unknown ownership is fail-closed.
    func canRemoveCompletedStage(_ url: URL) throws -> Bool {
        guard let store = legacyMetadataStore, let queue = createAcceptanceQueue else { return false }
        let root = CloudDrivePaths.vaultDirectory(for: vaultId).appendingPathComponent("pending_uploads", isDirectory: true)
        guard url.deletingLastPathComponent().resolvingSymlinksInPath().standardizedFileURL == root.resolvingSymlinksInPath().standardizedFileURL,
              let info = try? url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey]),
              info.isRegularFile == true, info.isSymbolicLink == false else { return false }
        let journal = try queue.commitJournalContents()
        guard journal.entries.isEmpty, journal.malformedEntryIDs.isEmpty,
              try !queue.createAcceptancePayloadBasenames().contains(url.lastPathComponent),
              try !queue.allItemsPersistent().contains(where: { Self.references($0.operation, url: url) }),
              try !store.referencesLocalPathsPersistent([url.path]),
              try !loadGenerationBasenameSet().contains(url.lastPathComponent),
              try !hasUnconfirmedOwner(url: url, hash: nil) else { return false }
        return true
    }

    private static func references(_ operation: SyncOperation, url: URL) -> Bool {
        let path: String
        switch operation {
        case .upload(_, let p, _), .encryptedUpload(_, _, _, let p, _), .download(_, _, let p): path = p
        default: return false
        }
        return URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL == url.resolvingSymlinksInPath().standardizedFileURL
            || URL(fileURLWithPath: path).lastPathComponent == url.lastPathComponent
    }

    private func hasUnconfirmedOwner(url: URL, hash: String?) throws -> Bool {
        let stmt = try SQLiteStatement(db: try syncDatabase.getHandle(), sql: """
            SELECT 1 FROM sync_operations_wal WHERE vault_id=? AND phase<>'succeeded'
              AND (payload_id=? OR payload_hash=?)
            UNION ALL
            SELECT 1 FROM sync_tombstones WHERE vault_id=?
              AND (recovery_payload_id=? OR recovery_payload_id=?)
            LIMIT 1;
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(url.lastPathComponent, at: 2)
        stmt.bindOptionalText(hash, at: 3)
        stmt.bindText(vaultId, at: 4)
        stmt.bindText(url.lastPathComponent, at: 5)
        stmt.bindText(url.path, at: 6)
        switch stmt.step() {
        case SQLiteStatement.rowCode: return true
        case SQLiteStatement.doneCode: break
        default: throw SyncError.operationFailed("Cannot verify remaining upload payload owners")
        }
        if let hash {
            let generations = try SQLiteStatement(db: try syncDatabase.getHandle(), sql: """
                SELECT is_dirty, confirmed_at, etag_received FROM item_generations
                WHERE vault_id=? AND sha256=?;
                """)
            generations.bindText(vaultId, at: 1)
            generations.bindText(hash, at: 2)
            while true {
                let code = generations.step()
                if code == SQLiteStatement.doneCode { break }
                guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot verify shared generation ownership") }
                if generations.columnBool(at: 0) || generations.columnOptionalDouble(at: 1) == nil
                    || ContentRevision.canonicalStrongETag(generations.columnOptionalText(at: 2)) == nil { return true }
            }
        }
        return false
    }

    // MARK: - DB 集合快照加载（R-a② basename 语义双键）

    /// WAL 非终态相位保护集：payload_id（=staging UUID 文件 basename）入集。
    /// 保护相位='prepared','committed','sending'（终态 succeeded/failed/blocked/cancelled 不拦
    /// ——cancelled 的真正拦截键在 generation 行 payload_path，R-f①）。
    private func loadWALPayloadIdSet() throws -> Set<String> {
        let handle = try syncDatabase.getHandle()
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT payload_id FROM sync_operations_wal
            WHERE vault_id = ? AND (phase IN ('prepared','committed','sending')
              OR (? = 1 AND phase <> 'succeeded'))
              AND payload_id IS NOT NULL;
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindInt64(systemFirst ? 1 : 0, at: 2)
        var set = Set<String>()
        while true {
            let code = stmt.step()
            if code == SQLiteStatement.doneCode { break }
            guard code == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Payload janitor: cannot load WAL payload_id set (SQLite \(code))")
            }
            set.insert(stmt.columnText(at: 0))
        }
        return set
    }

    /// generation 引用集：payload_path 全路径取 basename 入集（兼容 UUID 旧轨与 sha256 新轨，R-a②）。
    private func loadGenerationBasenameSet() throws -> Set<String> {
        let handle = try syncDatabase.getHandle()
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT payload_path FROM item_generations WHERE vault_id = ?;
            """)
        stmt.bindText(vaultId, at: 1)
        var set = Set<String>()
        while true {
            let code = stmt.step()
            if code == SQLiteStatement.doneCode { break }
            guard code == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Payload janitor: cannot load generation basename set (SQLite \(code))")
            }
            set.insert(URL(fileURLWithPath: stmt.columnText(at: 0)).lastPathComponent)
        }
        return set
    }

    // MARK: - 池枚举与判定（mtime 闸门 + 集合键 + 删除前二次校验）

    /// 清扫单池：目录不存在 → 返回 0 幂等跳过（不创建目录，对齐分析 §8 1.4.2）。
    /// 判定链（全部满足才删）：①正规文件 ②mtime < threshold（严格，R-c①）
    /// ③basename ∉ 初始快照集 ④staging 池追加 legacy 键（fail-closed ②）
    /// ⑤删除前重读集合二次校验（TOCTOU，分析 §5.3） ⑥重读失败按受保护跳过。
    /// 逐文件 do-catch 隔离：单文件失败只记日志不中断整轮（宁可漏删不可误删）。
    private func sweepPool(dir: URL, protectedBasenames: Set<String>, threshold: Date,
                           useLegacyKey: Bool, poolLabel: String) throws -> Int {
        let fm = FileManager.default
        guard let contents = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey, .isRegularFileKey],
                options: [.skipsHiddenFiles]) else {
            return 0
        }
        var deleted = 0
        for url in contents {
            do {
                let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .isRegularFileKey])
                guard values.isRegularFile == true else { continue }
                // ② mtime 闸门：写中文件 mtime≈now 恒不过阈值（分析 §5.2）。
                guard let mtime = values.contentModificationDate, mtime < threshold else { continue }
                let basename = url.lastPathComponent
                // ③ 初始快照键（R-a② basename 语义，双池统一判定）。
                guard !protectedBasenames.contains(basename) else { continue }
                // ④ legacy 引用键（R-g① fail-closed：查询失败/nil `(try?) ?? true`=受保护跳过）。
                if useLegacyKey, let store = legacyMetadataStore {
                    let referenced = (try? store.referencesLocalPathsPersistent([url.path])) ?? true
                    if referenced { continue }
                }
                // ⑤ TOCTOU 二次校验：删除前重读集合（t0→t3 窗口新落入引用即跳过，分析 §5.3）。
                //    新 commit 的 payload 文件 mtime≈now 本就被闸门②排除，本道是双保险。
                let walSet: Set<String>
                let genSet: Set<String>
                let createAcceptanceSet: Set<String>
                do {
                    walSet = try loadWALPayloadIdSet()
                    genSet = try loadGenerationBasenameSet()
                    createAcceptanceSet = try createAcceptanceQueue?.createAcceptancePayloadBasenames() ?? []
                } catch {
                    // ⑥ 重读失败按受保护跳过（fail-closed，绝不误删）。
                    Logger.shared.warning(.sync, "Payload janitor: re-check failed for \(basename) in \(poolLabel), treating as protected")
                    continue
                }
                guard !walSet.contains(basename), !genSet.contains(basename),
                      !createAcceptanceSet.contains(basename) else { continue }
                if systemFirst {
                    guard let queue = createAcceptanceQueue, let store = legacyMetadataStore,
                          try !queue.allItemsPersistent().contains(where: { Self.references($0.operation, url: url) }),
                          try !store.referencesLocalPathsPersistent([url.path]),
                          try !hasUnconfirmedOwner(url: url, hash: basename.count == 64 ? basename : nil),
                          let info = try? url.resourceValues(forKeys: [.isSymbolicLinkKey]),
                          info.isSymbolicLink == false else { continue }
                    let journal = try queue.commitJournalContents()
                    guard journal.entries.isEmpty, journal.malformedEntryIDs.isEmpty else { continue }
                }
                // ⑦ 物理删除（日志仅 basename+池名，密文态派生文件名非机密）。
                try fm.removeItem(at: url)
                deleted += 1
                Logger.shared.info(.sync, "Payload janitor removed orphan (\(poolLabel)): \(basename)")
            } catch {
                Logger.shared.warning(.sync, "Payload janitor: skip \(url.lastPathComponent) in \(poolLabel): \(error.localizedDescription)")
                continue
            }
        }
        return deleted
    }
}
