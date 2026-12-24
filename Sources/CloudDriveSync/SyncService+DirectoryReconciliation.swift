import Foundation
import Darwin
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence

extension SyncService {
    public func syncDirectory(directoryId: String, localPath: String, remotePath: String) async throws -> [FileMetadata] {
        guard let storageClient = getStorageClient() else { throw SyncError.storageNotConfigured }
        guard networkMonitor.isOnline else { throw SyncError.networkUnavailable }
        // Both snapshots must be complete before reconciliation can accept work.
        let remoteFiles = try await storageClient.listDirectory(path: remotePath)
        let localRoot = URL(fileURLWithPath: localPath)
        let localFiles = fileManager.fileExists(atPath: localPath)
            ? try fileManager.contentsOfDirectory(at: localRoot, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey]) : []
        var remoteMap: [String: StorageResource] = [:]
        for resource in remoteFiles {
            let name = resource.displayName
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\"), remoteMap[name] == nil else {
                throw SyncError.operationFailed("Directory snapshot contains an invalid or duplicate child")
            }
            remoteMap[name] = resource
        }
        let localMap = Dictionary(localFiles.map { ($0.lastPathComponent, $0) }, uniquingKeysWith: { _, latest in latest })
        let prefix = remotePath == "/" ? "" : remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let parent = remotePath.hasPrefix("/") ? "/" + prefix : prefix
        var reconciled: [FileMetadata] = []
        // Read current metadata after network suspension, under the same journal
        // lock as enqueue/completion. Never publish a stale whole-directory batch.
        try withJournalCommit {
            for name in Set(remoteMap.keys).union(localMap.keys).sorted() {
                let fileId = parent.isEmpty || parent == "/" ? "/" + name : parent + "/" + name
                let existing = try metadataStore.getMetadataPersistent(fileId: fileId)
                if let existing, queue.hasPendingOperation(fileId: fileId) || Self.protectDuringReconciliation(existing.syncStatus) {
                    reconciled.append(existing)
                    continue
                }
                let remote = remoteMap[name]
                let local = localMap[name]
                if let local {
                    let values = try local.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey, .contentModificationDateKey, .isSymbolicLinkKey])
                    guard values.isSymbolicLink != true else { throw SyncError.operationFailed("Refusing to synchronize a symbolic link") }
                    var metadata = FileMetadata(fileId: fileId, name: name, parentId: directoryId,
                        isDirectory: values.isDirectory == true, syncStatus: .localOnly,
                        localPath: local.path, remotePath: remote?.path,
                        size: Int64(values.fileSize ?? 0), localModifiedAt: values.contentModificationDate,
                        remoteModifiedAt: remote?.lastModified, etag: existing?.etag, remoteETag: remote?.etag,
                        lastSyncTime: existing?.lastSyncTime)
                    if let remote {
                        metadata.syncStatus = Self.reconciledStatus(local: metadata, remote: remote)
                        // Retain the downloaded baseline until bytes are refreshed.
                        if metadata.syncStatus == .pendingUpload && !metadata.isDirectory {
                            let staged = try stageReconciliationUpload(local)
                            metadata.localPath = staged.path
                            try acceptSavePersistent(metadata: metadata, operation: .upload(fileId: fileId, localPath: staged.path, remotePath: remote.path), expectedETag: existing?.etag) {}
                        } else { try metadataStore.updateMetadataPersistent(metadata) }
                    } else {
                        let operation: SyncOperation
                        if metadata.isDirectory {
                            operation = .createDirectory(directoryId: fileId, name: name, parentId: directoryId, remotePath: fileId)
                        } else {
                            let staged = try stageReconciliationUpload(local)
                            metadata.localPath = staged.path
                            operation = .upload(fileId: fileId, localPath: staged.path, remotePath: fileId)
                        }
                        metadata.syncStatus = .pendingUpload
                        // A missing remote object is always create-if-absent, even
                        // when historical metadata still carries an old validator.
                        metadata.etag = nil
                        try acceptSavePersistent(metadata: metadata, operation: operation) {}
                    }
                    reconciled.append(metadata)
                } else if let remote {
                    let metadata = FileMetadata(fileId: fileId, name: name, parentId: directoryId,
                        isDirectory: remote.isDirectory, syncStatus: .cloudOnly,
                        remotePath: remote.path, size: remote.contentLength,
                        remoteModifiedAt: remote.lastModified, etag: nil, remoteETag: remote.etag)
                    try metadataStore.updateMetadataPersistent(metadata)
                    reconciled.append(metadata)
                }
            }
        }
        processSyncQueue()
        return reconciled
    }

    static func protectDuringReconciliation(_ status: SyncStatus) -> Bool {
        switch status {
        case .synced, .cloudOnly: return false
        default: return true
        }
    }

    static func reconciledStatus(local: FileMetadata, remote: StorageResource) -> SyncStatus {
        guard local.isDirectory == remote.isDirectory else { return .conflict }
        let localChanged = local.lastSyncTime.map { time in local.localModifiedAt.map { $0 > time } ?? true } ?? true
        let remoteChanged: Bool
        if let baseline = local.etag, let revision = remote.etag { remoteChanged = baseline != revision }
        else { remoteChanged = local.lastSyncTime.map { time in remote.lastModified.map { $0 > time } ?? true } ?? true }
        if localChanged && remoteChanged { return .conflict }
        if localChanged { return .pendingUpload }
        if remoteChanged { return .cloudOnly }
        return local.size == remote.contentLength ? .synced : .conflict
    }

    private func stageReconciliationUpload(_ source: URL) throws -> URL {
        let directory = queue.persistenceURL.deletingLastPathComponent().appendingPathComponent("pending_uploads")
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        let destination = directory.appendingPathComponent(UUID().uuidString)
        do {
            let before = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            if copyfile(source.path, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE)) != 0 {
                try fileManager.copyItem(at: source, to: destination)
            }
            let after = try source.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            guard before.fileSize == after.fileSize, before.contentModificationDate == after.contentModificationDate else {
                throw SyncError.operationFailed("Local content changed while preparing upload")
            }
            let handle = try FileHandle(forWritingTo: destination)
            defer { try? handle.close() }
            try handle.synchronize()
            let fd = open(directory.path, O_RDONLY)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            return destination
        } catch {
            try? fileManager.removeItem(at: destination)
            throw error
        }
    }
}

// MARK: - REQ001-C.2.2 远端对账 pass（AD-104 全 A 定型）
// 挂点：SyncService init 一次性 + drain（Scheduling:96，flag 无关双轨兜底）+ WAL flag=true（WALExecution:158）。
// 远程写零触碰（detect-only + 本地 db 写入 + exists GET 探测）；零 WAL operation 写入（补推=D.6.3 领土）。
// DEF-184④（AD-108⑦🟢-4）：T-15 注释「源码 requireT 断言调用点」无 try 前缀=grep 自净无次生污染——
// requireT 仅为测试 helper（Tests/CloudDriveCoreTests/DirectoryReconciliationRegression.swift），源码无 requireT
// 调用，grep 自净零命中=无次生污染。已证非缺陷，仅登记（本文件无需修复）。
extension SyncService {

    /// 节流窗（秒）：对齐 scheduleRetryLocked 退避上限（SyncService+Scheduling min(delay,300)）。
    /// 计算属性形态——extension 禁 stored property 纪律的零风险实现。
    static var remoteReconciliationThrottleSeconds: TimeInterval { 300 }

    /// 远端对账入口。now 时钟参数注入——T-11 节流三分支（t0 执行 → t0+10s 空转 → t0+301s 执行）
    /// 可确定性验证，无 test-only 后门（impl-notes §2）。
    internal func reconcileRemoteDirectory(now: Date = Date()) async {
        // 守卫①：vault-scoped（T-10 shared singleton 空转不抛错）。
        guard !Task.isCancelled, let vaultId, let db = syncDatabase else { return }
        // 守卫②：storageClient 未配置 → 空转，不消费节流配额
        //（init 触发必走此路——configure 在其后；首启对账不被推迟 300s）。
        guard let storage = getStorageClient() else { return }
        // DEF-184①（AD-108⑦🟢-1）：lastReconciledAt 读(:154)/写(:157) 无锁——良性竞态，择注释豁免（非锁）。
        // 竞态窗口：init 一次性 Task（:152 storageClient==nil 必空转，零实质重叠）+ drain（processingLock/
        // flock 单消费者互斥）+ 手动调用。两调用方同时通过守卫的最坏后果=重复 listDirectory/exists API 调用
        // （冗余网络，无数据损坏）；performRemoteReconciliation 全部 DB 写入幂等（CAS 谓词 sync_status IN
        // ('synced','cloudOnly')+changes==1 守卫、墓碑/级联 NOT EXISTS 防重、INSERT 幂等 SELECT 守卫），
        // lastReconciledAt=now 写入本身幂等（纯时间戳覆写）。fail-closed：不丢数据、不误删、不增殖墓碑。
        // 不加 contextLock：①NSLock 跨 await performRemoteReconciliation（网络 I/O）= 线程阻塞+死锁反模式；
        // ②仅保护读/写两行（不含中间网络工作）对防重复执行无效——两调用方仍可同时过守卫；③单消费者互斥
        // （drain processingLock/flock）已覆盖主触发路径，手动并发调用=低频运维操作，重复 API 成本可接受。
        // 守卫③：节流——last 非 nil 且距 now < 300s → 幂等空转（挂点重复触发零开销）。
        guard await acquireRemoteReconciliation(now: now, throttleSeconds: Self.remoteReconciliationThrottleSeconds) else { return }
        var succeededAt: Date?
        defer { endRemoteReconciliation(successAt: succeededAt) }
        guard !Task.isCancelled else { return }
        let revisionBefore = currentChangeLogRevision() ?? 0
        do {
            try await performRemoteReconciliation(vaultId: vaultId, db: db, storage: storage, now: now.timeIntervalSince1970)
            succeededAt = now
            let revisionAfter = currentChangeLogRevision() ?? revisionBefore
            if revisionAfter > revisionBefore {
                Logger.shared.info(.sync, "🔄 Remote reconciliation found changes (revision \(revisionBefore)→\(revisionAfter)); notifying Finder to refresh vaultId=\(vaultId)")
                notifyVaultReconciled(vaultId: vaultId)
            }
        } catch {
            // 🔴-2 返修后语义更新（AD-108②）：整 pass 作废仅在「全目录失败」时触发（successCount==0 向上抛）。
            // 单目录 throw 已被 performRemoteReconciliation 内 per-dir do-catch 吸收（WARNING 后继续下一目录），
            // ≥1 成功即正常返回并更新节流。日志仅 vaultId（非机密标识符），不触明文机密红线。
            Logger.shared.error(.sync, "REQ001-C.2.2 Remote reconciliation failed (fail-closed: discard pass on directory failure; throttle unchanged) vaultId=\(vaultId): \(error.localizedDescription)")
        }
    }

    /// 自动、节流（300s）、备份优先地修复可证明安全的三库漂移，并在实际修复后主动通知访达刷新。
    /// 绝不触碰 localCommitted/sending/conflict 等可能包含未上传修改的脏行；无安全可修项时零写入、零备份。
    @discardableResult
    internal func autoHealConsistencyIfNeeded(
        now: Date = Date(),
        vfsDirectory: URL? = nil,
        backupRoot: URL? = nil,
        throttleSeconds: TimeInterval = 300
    ) -> StoreConsistencyRepairResult? {
        guard let vaultId, syncDatabase != nil else { return nil }
        guard let expectedFolder = vfsDirectory ?? syncDatabase?.dbPath.deletingLastPathComponent() else { return nil }
        let expectedDBPath = expectedFolder.appendingPathComponent("vfs.db")
        guard FileManager.default.fileExists(atPath: expectedDBPath.path) else { return nil }
        guard shouldAttemptAutoHeal(now: now, interval: throttleSeconds) else { return nil }
        let vfsDB = VFSDatabase(directory: expectedFolder)
        do {
            let manager = SyncManager(service: self)
            let report = try StoreConsistencyDiagnostic.scan(vaultId: vaultId, syncManager: manager, vfsDatabase: vfsDB)
            guard report.repairableCount > 0 else { return nil }
            let result = try StoreConsistencyDiagnostic.repairSafeIssues(
                vaultId: vaultId, syncManager: manager, vfsDatabase: vfsDB, backupRoot: backupRoot)
            if result.totalRepaired > 0 {
                Logger.shared.info(.sync, "🧹 Automatic cross-database consistency repair complete vaultId=\(vaultId) repaired=\(result.totalRepaired) (identities=\(result.repairedIdentities) tokens=\(result.repairedTokens) syncItems=\(result.repairedSyncItems) journals=\(result.repairedJournals) meta=\(result.repairedMetadata))")
                notifyVaultReconciled(vaultId: vaultId)
            }
            if !result.errors.isEmpty {
                Logger.shared.warning(.sync, "⚠️ Automatic consistency repair partially failed vaultId=\(vaultId): \(result.errors.joined(separator: "; "))")
            }
            return result
        } catch {
            Logger.shared.warning(.sync, "⚠️ Automatic cross-database consistency repair skipped vaultId=\(vaultId): \(error.localizedDescription)")
            return nil
        }
    }

    // MARK: - DEF-043 删除路径墓碑桥（B0-F05/B0-F06 共享前置）

    /// 删除路径墓碑桥——VFS 对账删除（listDirectoryFromRemoteAsync deletedIds）与用户 delete()
    /// 远端删成功后调用，写入 sync_v2.db sync_tombstones 最小防复活元数据（spec §1.5）。
    ///
    /// SQL 模板复用本文件 insertReconciledTombstone（:462-476）10 列绑定——schema 实测仍 10 列
    /// （recovery_payload_id+retention_until 在产，O-07 口径绑 NULL/零窗口，C.4.5 AD-52 R-4A 先例）。
    /// 幂等守卫 SELECT 1 ... LIMIT 1：已有墓碑不增殖；remoteConfirmed=true 会将既有
    /// remote_confirmed=0 精确升级为 1（目录 worker 单项 DELETE/404 确认），false 绝不降级。
    /// 其余 remote_confirmed 生命周期由 commitDelete/confirmTombstoneRemoteDeleted/reconcileStaleTombstones 承担。
    /// remote_confirmed 参数化 bindInt64（true=远端已删确认 / false=localOnly 远端无物防本地复活标记）。
    /// 自开 syncDatabase.withTransaction（与 VFS DB 无嵌套；sync_v2 独立连接）。
    /// vault-scoped（syncDatabase/vaultId 非 nil）执行；shared singleton 空转返回（同 confirmTombstoneRemoteDeleted 先例）。
    public func recordTombstone(objectId: String, name: String, remotePath: String,
                                baseEtag: String?, remoteConfirmed: Bool) throws {
        guard let db = syncDatabase, let vid = vaultId else { return }
        // DEF-228 ② 治空路径源：空 remotePath 无远端语义，写墓碑无防复活价值且会进入 reconcile 探测链
        // 触发 exists("") 行为不定（EncryptedVFSProvider remotePath `?? ""` fallback 源）。skip 建桥+warning。
        // 日志仅 vaultId（非机密标识符，对齐 reconcileRemoteDirectory:162 口径），不输出路径/名称（密文态）。
        guard !remotePath.isEmpty else {
            Logger.shared.warning(.sync, "🟥 recordTombstone bridge skip empty remotePath (vaultId=\(vid), no remote semantics, no anti-revival value)")
            return
        }
        let now = Date().timeIntervalSince1970
        try db.withTransaction {
            let handle = try db.getHandle()
            // Idempotent upsert of physical confirmation. A pending tombstone may
            // have been created by commitDelete before the worker deleted this exact
            // entry; a later confirmed DELETE/404 must upgrade it, never downgrade it.
            let guardStmt = try SQLiteStatement(db: handle, sql:
                "SELECT 1 FROM sync_tombstones WHERE vault_id = ? AND object_id = ? LIMIT 1;")
            guardStmt.bindText(vid, at: 1)
            guardStmt.bindText(objectId, at: 2)
            if guardStmt.step() == SQLiteStatement.rowCode {
                if remoteConfirmed {
                    let update = try SQLiteStatement(db: handle, sql: """
                        UPDATE sync_tombstones SET remote_confirmed = 1
                        WHERE vault_id = ? AND object_id = ? AND remote_confirmed = 0;
                        """)
                    update.bindText(vid, at: 1)
                    update.bindText(objectId, at: 2)
                    guard update.step() == SQLiteStatement.doneCode else {
                        throw DatabaseError.stepFailed(sql: "UPDATE sync_tombstones (recordTombstone confirmation)", code: 0, message: "step did not return DONE")
                    }
                }
                return
            }
            let stmt = try SQLiteStatement(db: handle, sql: """
                INSERT INTO sync_tombstones(
                    tombstone_id, vault_id, object_id, last_known_name, remote_path,
                    base_etag, deleted_at, remote_confirmed, recovery_payload_id, retention_until)
                VALUES (?,?,?,?,?,?,?,?,?,?);
                """)
            stmt.bindText(UUID().uuidString, at: 1)
            stmt.bindText(vid, at: 2)
            stmt.bindText(objectId, at: 3)
            stmt.bindText(name, at: 4)
            stmt.bindText(remotePath, at: 5)
            stmt.bindOptionalText(baseEtag, at: 6)
            stmt.bindDouble(now, at: 7)                          // deleted_at
            stmt.bindInt64(remoteConfirmed ? 1 : 0, at: 8)       // remote_confirmed（参数化）
            stmt.bindNull(at: 9)                                 // recovery_payload_id=NULL（O-07 无恢复副本）
            stmt.bindDouble(now, at: 10)                         // retention_until=deleted_at（零窗口=O-07）
            guard stmt.step() == SQLiteStatement.doneCode else {
                throw DatabaseError.stepFailed(sql: "INSERT sync_tombstones (recordTombstone bridge)", code: 0, message: "step did not return DONE")
            }
        }
    }

    /// Advance only the exact v2 row whose physical entry and, for a directory,
    /// content directory have both reached DELETE/404. Flat Cryptomator IDs cannot
    /// use remote_path prefix cascades. Active edit states remain untouched so the
    /// archiver can never cascade-delete a newer generation or its payload.
    public func confirmExactRemoteDeletion(objectId: String) throws {
        guard let db = syncDatabase, let vid = vaultId else { return }
        let now = Date().timeIntervalSince1970
        try db.withTransaction {
            let handle = try db.getHandle()
            let statement = try SQLiteStatement(db: handle, sql: """
                UPDATE sync_items SET sync_status = 'deleted', updated_at = ?
                WHERE vault_id = ? AND object_id = ?
                  AND sync_status IN ('synced','cloudOnly','pendingDelete','downloading');
                """)
            statement.bindDouble(now, at: 1)
            statement.bindText(vid, at: 2)
            statement.bindText(objectId, at: 3)
            guard statement.step() == SQLiteStatement.doneCode else {
                throw DatabaseError.stepFailed(sql: "UPDATE sync_items exact remote deletion", code: 0, message: "step did not return DONE")
            }
        }
    }

    // MARK: - DEF-134 驱逐回写双写 sync_v2.db（spec §2.2 Evicted→CloudOnly）

    /// DEF-134：驱逐回写双写——把 sync_v2.db sync_items.sync_status 由 'synced' 置 'cloudOnly'
    /// （spec §2.2 Evicted→CloudOnly 状态转换，权威 db 此前未落）。
    ///
    /// 调用方=CacheService.markEvictedIfClean（经 SyncManager 门面），仅当 legacy sync_metadata
    /// 已确认 .synced 后才调用（缓存层 CacheService+Access.swift:66-68 守卫）。本方法对 sync_v2.db
    /// 加 `WHERE sync_status='synced'` 守卫——仅清洁行可转 cloudOnly，绝不覆盖 localCommitted/sending/
    /// conflict/pendingDelete 等 dirty 态（防丢失未上传脏信号，对齐 spec §2.2「仅 synced 清洁文件可驱逐」不变量）。
    ///
    /// fail-open 纪律（对照 AD-34 R-9 fileExists 守卫退避范式）：sync_v2 不可用
    /// （shared singleton vaultId==nil / syncDatabase==nil）或写失败时**不 throw 仅记日志**——
    /// 缓存驱逐路径不被同步库故障连坐，legacy 回写已先行落盘（markEvictedIfClean :71），
    /// 双写缺口留后续对账兜底（spec §5 启动对账 / AD-34 R-9 守卫）。
    /// 自开 syncDatabase.withTransaction（与 VFS DB 无嵌套；sync_v2 独立连接，同 recordTombstone 先例）。
    public func markEvictedInSyncV2(objectId: String) {
        guard let db = syncDatabase, let vid = vaultId else { return }
        let now = Date().timeIntervalSince1970
        do {
            try db.withTransaction {
                let handle = try db.getHandle()
                // 仅 'synced' 清洁行转 'cloudOnly'（spec §2.2 Evicted 守卫）。
                // dirty 态（localCommitted/sending/conflict/pendingDelete/deleted）跳过，防丢失脏信号。
                let stmt = try SQLiteStatement(db: handle, sql:
                    "UPDATE sync_items SET sync_status = 'cloudOnly', updated_at = ? WHERE vault_id = ? AND object_id = ? AND sync_status = 'synced';")
                stmt.bindDouble(now, at: 1)
                stmt.bindText(vid, at: 2)
                stmt.bindText(objectId, at: 3)
                guard stmt.step() == SQLiteStatement.doneCode else {
                    throw DatabaseError.stepFailed(sql: "UPDATE sync_items cloudOnly (DEF-134)", code: 0, message: "step did not return DONE")
                }
            }
        } catch {
            // fail-open：sync_v2 写失败不连坐缓存驱逐（legacy 回写已落盘，缺口留对账兜底）。
            Logger.shared.warning(.sync, "🟥 DEF-134 markEvictedInSyncV2 fail-open (sync_v2 write failed; cache eviction continues; legacy updated; reconciliation will repair the gap) vaultId=\(vid): \(error.localizedDescription)")
        }
    }

    // MARK: - 对账执行体（R-8A 逐目录 depth 限定）

    private func performRemoteReconciliation(vaultId: String, db: SQLiteConnection, storage: StorageClient, now: Double) async throws {
        // DEF-184②（AD-108⑦🟢-2）：case_sensitive_like=ON 防 LIKE ASCII 大小写不敏感误级联。
        // 现状：SQLite 默认 LIKE 对 ASCII A-Z 大小写不敏感 → remote_path LIKE '/Docs/%' 误命中 '/docs/x'。
        // 密文 vault：base32 路径全大写，无大小写歧义=免疫；明文 WebDAV vault：'/Docs/' 与 '/docs/' 是
        // 不同目录，大小写不敏感 LIKE 致级联删除误伤兄弟目录子孙（窄窗口误级联）。pragma 连接级，必须在
        // 事务外设置（SQLite 限制：case_sensitive_like 不得在事务中切换），故置于函数顶（循环+事务之前）。
        // 作用域：本函数内唯一 LIKE = cascadeReconciledDescendants 三条查询（:624/:642/:660），其余查询均
        // = ?/IN 谓词无 LIKE；drain/flock 单消费者互斥保证无并发 sync 操作同连接。defer 恢复 OFF 防 cascade
        // 外 LIKE（reconcileStaleTombstones/Committer 等）行为漂移；try? 吞恢复失败（连接中毒=已需重开，pragma 残留非首要问题）。
        try db.execute(sql: "PRAGMA case_sensitive_like = ON;")
        defer { try? db.execute(sql: "PRAGMA case_sensitive_like = OFF;") }
        let handle = try db.getHandle()
        // R-8A：sync_items 清洁目录行逐目录列表比对；remote_path 空串行排除（保守，防 storage 对空路径行为未定义）。
        let directories = try fetchCleanDirectories(handle: handle, vaultId: vaultId)
        var successCount = 0
        var firstError: Error?
        for dir in directories {
            try Task.checkCancellation()
            // 🔴-2 返修（AD-108②）：per-dir do-catch 继续（对齐 reconcileStaleTombstones:230-232 per-row 先例）——
            // 单目录 listDirectory throw（已删目录必 404/errno≠0）不再整 pass 作废，WARNING 日志后继续下一目录；
            // 失败目录本轮跳过（列表不可用 ≠ 空目录，保守零写入），父目录墓碑落地不被子目录顺序楔死。
            do {
                let resources = try await storage.listDirectory(path: dir.remotePath)
                try Task.checkCancellation()
                // sidecar 守卫复刻 CryptomatorFormat:150（独立实现零触碰既有 private 函数）。
                let children = resources.filter {
                    let name = $0.displayName
                    if let policy = self.vaultEntryPolicy {
                        return !policy.isSidecarName(name)
                    }
                    return !Self.isReconciliationSidecar(name: name)
                }
                let remoteChildPaths = Set(children.map { $0.path })

                // 删除候选预计算（事务外）——exists 是网络调用，不可在 withTransaction 同步闭包内 await。
                let localRows = try fetchCleanChildren(handle: handle, vaultId: vaultId, parentObjectId: dir.objectId)
                var confirmedDeletions: [ReconciliationDeletion] = []
                for row in localRows where !remoteChildPaths.contains(row.remotePath) {
                    if try isProtectedManagedFileSlot(remotePath: row.remotePath) { continue }
                    // R-7A：shouldIgnore 豁免（ignoreRuleMatcher D.6.1.2 同签名注入；命中规则=用户明示忽略，不建墓碑）。
                    // DEF-183（清洗棒11裁决·修法②双形态匹配）：加密 vault 主链 sync_items.name 经 :268
                    // child.displayName 密文透传落库（对账链路无 CryptomatorFormat 实例，修法①解密层注入
                    // 不可行），明文 ignore 规则匹配不到密文名→豁免失效→忽略文件被远端删建墓碑（parity 缺口）。
                    // 双形态匹配：①密文态 row.name（sync_v2.db 原值）+ ②明文态 metadataStore.getMetadataPersistent
                    // (fileId:).name（VFS 枚举侧 cryptomatorFormat 解密后落 legacy 元数据存储的明文名，
                    // EncryptedVFSProvider:238 先例）。任一命中即豁免（fail-safe：明文源缺失=退回密文态
                    // 单匹配=现状行为，不劣化）。
                    if let matcher = ignoreRuleMatcher {
                        if matcher(row.remotePath, row.name, row.isDirectory, vaultId) { continue }
                        // FileMetadata.name 为非可选 String；try?+可选返回扁平化后 meta 非可选（编译器强制）
                        if let meta = try? metadataStore.getMetadataPersistent(fileId: row.objectId) {
                            let plaintextName = meta.name
                            if !plaintextName.isEmpty, plaintextName != row.name,
                               matcher(row.remotePath, plaintextName, row.isDirectory, vaultId) { continue }
                        }
                    }
                    // R-2cA：exists 二次确认（BaiduPanStorageClient:447-479 D-05 语义）——
                    // throw → per-row 跳过（最终一致性窗口误伤防护，fail-closed per-row 先例）。
                    let stillExists: Bool
                    do {
                        if Self.shortenedFileWrapper(row.remotePath) != nil {
                            stillExists = try await !provenRemoteDeletionAbsent(path: row.remotePath, baseline: row.etag, storage: storage,
                                vfs: contextLock.withLock({ configuredVFS }))
                        } else { stillExists = try await storage.exists(path: row.remotePath) }
                    }
                    catch {
                        Logger.shared.warning(.sync, "REQ001-C.2.2 exists verification failed; skipping row vaultId=\(vaultId) objectId=\(row.objectId)")
                        continue
                    }
                    try Task.checkCancellation()
                    if stillExists { continue }  // 远端实际仍在（列表缺口=后端最终一致性窗口），不误伤
                    confirmedDeletions.append(ReconciliationDeletion(objectId: row.objectId, name: row.name,
                                                                     isDirectory: row.isDirectory, remotePath: row.remotePath,
                                                                     etag: row.etag))
                }

                // 单目录一事务：新增 + 修改 + 删除 落库原子（对齐 spec §4.1 WAL 事务纪律；网络调用已全部在事务外完成）。
                try Task.checkCancellation()
                try db.withTransaction {
                    let tx = try db.getHandle()
                    // A. 新增检测：远端 child 在 sync_items 无 remote_path 行 → INSERT 15 列
                    //（dir→'synced'/file→'cloudOnly'，AD-69③）+ change_log 'added'。
                    for child in children {
                        if try isProtectedManagedFileSlot(remotePath: child.path) { continue }
                        if try !reconciliationRowExists(handle: tx, vaultId: vaultId, remotePath: child.path) {
                            let objectId = UUID().uuidString
                            // DEF-183（修法② 接受密文透传）：child.displayName=密文态（storage.listDirectory
                            // 原始后端），经 insertReconciledRow :443 直写 name 列=密文。修法①解密层注入不可行
                            //（对账链路无 CryptomatorFormat 实例），改由 :243 shouldIgnore 双形态匹配补偿
                            //（密文态 row.name + 明文态 metadataStore.name 双匹配），name 列保留密文态。
                            try insertReconciledRow(handle: tx, vaultId: vaultId, objectId: objectId,
                                                    parentObjectId: dir.objectId,
                                                    name: child.displayName, isDirectory: child.isDirectory,
                                                    remotePath: child.path,
                                                    size: child.contentLength, etag: child.etag,
                                                    remoteModifiedAt: child.lastModified?.timeIntervalSince1970, now: now)
                            _ = try insertReconciliationChangeLog(handle: tx, vaultId: vaultId, objectId: objectId,
                                                                  changeType: "added", now: now)
                        }
                    }
                    // B. 修改检测（R-3A）：etag 不等且非 dirty → sync_status='cloudOnly'（本地缓存 stale 标记）
                    // + etag/size/远端时间更新为远端新值 + change_log 'updated'。
                    for child in children {
                        if try isProtectedManagedFileSlot(remotePath: child.path) { continue }
                        guard let etag = child.etag else { continue }  // 无 etag 无法比对，保守跳过
                        guard let row = try fetchReconciliationRow(handle: tx, vaultId: vaultId,
                                                                   remotePath: child.path) else { continue }
                        guard row.syncStatus == "synced" || row.syncStatus == "cloudOnly" else { continue }  // dirty 保护（T-4/R-7A）
                        guard row.etag != etag else { continue }  // 无变化幂等零写入（T-3 范式）
                        let updated = try markReconciledRowStale(handle: tx, vaultId: vaultId, objectId: row.objectId,
                                                                 etag: etag, size: child.contentLength,
                                                                 remoteModifiedAt: child.lastModified?.timeIntervalSince1970,
                                                                 now: now)
                        if updated {
                            _ = try insertReconciliationChangeLog(handle: tx, vaultId: vaultId, objectId: row.objectId,
                                                                  changeType: "updated", now: now)
                        }
                    }
                    // C. 删除落库（🔴-1 返修，AD-108①方案 B）：条件 UPDATE（synced/cloudOnly → 'deleted' 终态）——
                    // 对账型删除=exists 二次确认远端已删→spec §2.2 'deleted'（远端已删终态）语义吻合，
                    // 且与 D.5.2 archive sync_items DELETE 守卫（sync_status='deleted'，JournalRecovery:310-313）
                    // 正好匹配=墓碑→archive→sync_items 协同物理清理生命周期闭合（O-07 删除即删除）。
                    // sqlite3_changes==1 校验——并发 dirty 化的行 UPDATE 零变更，墓碑不建（防误伤，WALQueue:150 CAS 范式）。
                    for del in confirmedDeletions {
                        if try isProtectedManagedFileSlot(remotePath: del.remotePath) { continue }
                        let marked = try markReconciliationDeleted(handle: tx, vaultId: vaultId,
                                                                   objectId: del.objectId, now: now)
                        guard marked else { continue }
                        try insertReconciledTombstone(handle: tx, vaultId: vaultId, objectId: del.objectId,
                                                      name: del.name, remotePath: del.remotePath,
                                                      baseEtag: del.etag, now: now)
                        _ = try insertReconciliationChangeLog(handle: tx, vaultId: vaultId, objectId: del.objectId,
                                                              changeType: "deleted", now: now)
                        if del.isDirectory {
                            try cascadeReconciledDescendants(handle: tx, vaultId: vaultId,
                                                             parentRemotePath: del.remotePath,
                                                             parentObjectId: del.objectId, now: now)
                        }
                    }
                }
                // D. REQ001-D.6.3 localOnly 缺口检测→补推入队（AD-110 R-1A 逐目录事务之后扩展）。
                // detect-only 留土闭合（C.2.2 :138 注释「补推=D.6.3 领土」）：localOnly 行突破 fetchCleanChildren
                // synced/cloudOnly 谓词，对账发现「本地有、远端无/同名」→入队 createFile/modifyContent（R-3A 迁移语义）。
                // 非抛出（R-4A fail-safe per-row）：补推是机会性 backfill，不得破坏 C.2.2 detect-only pass 的成功计数。
                backfillLocalOnlyGaps(vaultId: vaultId, db: db, parentObjectId: dir.objectId,
                                      children: children, now: now)
                successCount += 1
            } catch {
                if Task.isCancelled { throw CancellationError() }
                // per-dir fail-closed：失败目录本轮跳过零写入，WARNING 后继续下一目录（reconcileStaleTombstones:230-232 per-row 先例扩展至 per-dir）。
                Logger.shared.warning(.sync, "REQ001-C.2.2 Directory reconciliation failed; skipping directory and continuing pass vaultId=\(vaultId) remotePath=\(dir.remotePath): \(error.localizedDescription)")
                if firstError == nil { firstError = error }
            }
        }
        // 🔴-2 节流语义保持（AD-108②）：整 pass ≥1 目录成功才正常返回（reconcileRemoteDirectory 随之更新
        // lastReconciledAt）；全失败（successCount==0 且目录集非空）→ 向上抛 → 节流不更新、下轮挂点重试
        //（T-9a 单目录 throw 形态保持）；目录集为空=空转成功，节流照常更新。
        if successCount == 0, let firstError { throw firstError }
    }

    // MARK: - 查询 helper（独立实现零触碰既有 private 函数，Writer:91 同纪律）

    private struct ReconciliationDirectory {
        let objectId: String
        let remotePath: String
    }

    /// DEF-182：对账目录游标（vault-scoped 跨 pass 续拉位置）。
    /// (length, remote_path) 二元组对应 ORDER BY length(remote_path) ASC, remote_path ASC 的确定性排序——
    /// 游标 > (cursorLength, cursorPath) 取下一批，耗尽（本批 < limit）后清零从头（覆盖新增浅层目录）。
    private struct ReconciliationCursor {
        let length: Int
        let path: String
    }

    /// DEF-182：每 pass 目录批量上限——界对账 API 预算（原 SELECT 无 LIMIT/depth，清洁目录集巨大时
    /// 单 pass ≤300s 节流窗内突发 N 次 listDirectory 打满后端配额）。200/pass × 300s 节流 ≈ 40 次/min，
    /// 留 exists() 复核余量。计算属性（extension 禁 instance stored property 纪律的零风险实现，对齐 L143）。
    static var remoteReconciliationBatchLimit: Int { 200 }

    /// DEF-182：vault-scoped 游标记忆（keyed by vaultId）。static stored property 合法于 extension（非 instance），
    /// NSLock 防 vault 间并发 reconcile 竞写。remote_path 为密文态路径（非凭据，无明文机密红线）。
    private static var reconciliationCursors: [String: ReconciliationCursor] = [:]
    private static let reconciliationCursorLock = NSLock()

    private static func readReconciliationCursor(vaultId: String) -> ReconciliationCursor? {
        reconciliationCursorLock.lock(); defer { reconciliationCursorLock.unlock() }
        return reconciliationCursors[vaultId]
    }
    private static func writeReconciliationCursor(vaultId: String, cursor: ReconciliationCursor) {
        reconciliationCursorLock.lock(); defer { reconciliationCursorLock.unlock() }
        reconciliationCursors[vaultId] = cursor
    }
    private static func clearReconciliationCursor(vaultId: String) {
        reconciliationCursorLock.lock(); defer { reconciliationCursorLock.unlock() }
        reconciliationCursors.removeValue(forKey: vaultId)
    }

    /// R-8A 对账范围：清洁目录行（is_directory=1 且 synced/cloudOnly）；remote_path 空串排除（保守）。
    /// 🔴-2 返修（AD-108②）：ORDER BY length(remote_path) ASC 父先子后契约化——原无 ORDER BY 顺序由
    /// SQLite 索引计划决定（非契约），子目录先 throw 则父目录永不处理→远端删除目录永久楔死。
    ///
    /// DEF-182（triage ② LIMIT 批量分页+游标续拉）：原 SELECT 无 LIMIT/depth，清洁目录集巨大时单 pass
    /// （≤300s 节流窗）突发 N 次 listDirectory 打满后端配额。改每 pass 仅拉 remoteReconciliationBatchLimit 个，
    /// 游标 (length, remote_path) 记忆续拉位置，下 pass 从游标之后继续——既界预算又保深度覆盖（多 pass 全量覆盖）。
    /// R-8A 父先子后保持：ORDER BY length(remote_path) ASC 为主序（父路径必短于子路径=父先），
    /// 追加 remote_path ASC 仅作同长度兄弟行确定性 tiebreaker（游标稳定性所必需，非 R-8A 回归）。
    /// per-dir do-catch（:232）不回归：LIMIT 仅截断目录集，逐目录 try/catch 形态不变。
    private func fetchCleanDirectories(handle: OpaquePointer, vaultId: String) throws -> [ReconciliationDirectory] {
        let cursor = Self.readReconciliationCursor(vaultId: vaultId)
        let limit = Self.remoteReconciliationBatchLimit
        // 游标续拉谓词：(length > cursor.length) OR (length == cursor.length AND remote_path > cursor.path)
        // 无游标（首 pass 或上 pass 耗尽清零）→ 不加谓词从头拉一批。
        var sql = """
            SELECT object_id, remote_path FROM sync_items
            WHERE vault_id = ? AND is_directory = 1 AND sync_status IN ('synced','cloudOnly') AND remote_path != ''
            """
        if cursor != nil {
            sql += " AND (length(remote_path) > ? OR (length(remote_path) = ? AND remote_path > ?))"
        }
        sql += " ORDER BY length(remote_path) ASC, remote_path ASC LIMIT ?;"
        let stmt = try SQLiteStatement(db: handle, sql: sql)
        var idx: Int32 = 1
        stmt.bindText(vaultId, at: idx); idx += 1
        if let cursor {
            stmt.bindInt64(Int64(cursor.length), at: idx); idx += 1
            stmt.bindInt64(Int64(cursor.length), at: idx); idx += 1
            stmt.bindText(cursor.path, at: idx); idx += 1
        }
        stmt.bindInt64(Int64(limit), at: idx)
        var rows: [ReconciliationDirectory] = []
        while stmt.step() == SQLiteStatement.rowCode {
            rows.append(ReconciliationDirectory(objectId: stmt.columnText(at: 0),
                                                remotePath: stmt.columnText(at: 1)))
        }
        // 游标推进：满批 → 末行作下 pass 游标续拉；本批 < limit → 已到末尾，清零下 pass 从头（覆盖新增浅层目录）。
        if rows.count < limit {
            Self.clearReconciliationCursor(vaultId: vaultId)
        } else if let last = rows.last {
            Self.writeReconciliationCursor(vaultId: vaultId,
                                           cursor: ReconciliationCursor(length: last.remotePath.count, path: last.remotePath))
        }
        return rows
    }

    private struct ReconciliationChildRow {
        let objectId: String
        let name: String
        let isDirectory: Bool
        let remotePath: String
        let etag: String?
    }

    /// 删除候选源：父行直接子项中的清洁行（dirty 集合 {staging,localCommitted,sending,conflict,pendingDelete}
    /// 天然排除=R-7A protectsLocalChanges+FR-13 豁免守卫复刻）。
    /// DEF-184③（AD-108⑦🟢-3）：orphan parent_id 行删除检测**不做**——随 DEF-177 一并吸收。本查询谓词
    /// parent_id=? 仅覆盖父行直接子项，parent_id 指向已删行的孤儿行不在直接子项内（删除检测遗漏）；
    /// 现状由 cascadeReconciledDescendants LIKE 前缀兜底（子孙按 remote_path 前缀级联，非按 parent_id）。
    /// DEF-177 修复 orphan parent_id 行检测时一并闭合此处缺口，本任务不并修（领土隔离）。
    private func fetchCleanChildren(handle: OpaquePointer, vaultId: String, parentObjectId: String) throws -> [ReconciliationChildRow] {
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT object_id, name, is_directory, remote_path, etag FROM sync_items
            WHERE vault_id = ? AND parent_id = ? AND sync_status IN ('synced','cloudOnly');
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(parentObjectId, at: 2)
        var rows: [ReconciliationChildRow] = []
        while stmt.step() == SQLiteStatement.rowCode {
            rows.append(ReconciliationChildRow(
                objectId: stmt.columnText(at: 0),
                name: stmt.columnText(at: 1),
                isDirectory: stmt.columnInt64(at: 2) != 0,
                remotePath: stmt.columnText(at: 3),
                etag: stmt.columnOptionalText(at: 4)
            ))
        }
        return rows
    }

    private struct ReconciliationDeletion {
        let objectId: String
        let name: String
        let isDirectory: Bool
        let remotePath: String
        let etag: String?
    }

    private struct ReconciliationExistingRow {
        let objectId: String
        let etag: String?
        let syncStatus: String
    }

    private func reconciliationRowExists(handle: OpaquePointer, vaultId: String, remotePath: String) throws -> Bool {
        let stmt = try SQLiteStatement(db: handle, sql:
            "SELECT 1 FROM sync_items WHERE vault_id = ? AND remote_path = ? LIMIT 1;")
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(remotePath, at: 2)
        return stmt.step() == SQLiteStatement.rowCode
    }

    private func fetchReconciliationRow(handle: OpaquePointer, vaultId: String, remotePath: String) throws -> ReconciliationExistingRow? {
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT object_id, etag, sync_status FROM sync_items
            WHERE vault_id = ? AND remote_path = ? LIMIT 1;
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(remotePath, at: 2)
        guard stmt.step() == SQLiteStatement.rowCode else { return nil }
        return ReconciliationExistingRow(
            objectId: stmt.columnText(at: 0),
            etag: stmt.columnOptionalText(at: 1),
            syncStatus: stmt.columnText(at: 2)
        )
    }

    // MARK: - 写入 helper（语义对齐 SyncEnumerationWriter/SyncGenerationCommitter，独立实现）

    /// INSERT 15 列（对齐 Writer insertEnumeratedRow:151-180）：dir→'synced'/file→'cloudOnly'、
    /// pin_policy='automatic' 字面量、current_generation=NULL、local_modified_at=now。
    private func insertReconciledRow(handle: OpaquePointer, vaultId: String, objectId: String,
                                     parentObjectId: String,
                                     name: String, isDirectory: Bool, remotePath: String,
                                     size: Int64, etag: String?, remoteModifiedAt: Double?, now: Double) throws {
        let stmt = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_items(
                vault_id, object_id, parent_id, name, is_directory, size, etag, remote_path,
                local_modified_at, remote_modified_at, sync_status, pin_policy,
                current_generation, created_at, updated_at)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        stmt.bindText(parentObjectId, at: 3)
        stmt.bindText(name, at: 4)  // DEF-183：name 可能=密文态（见 :268 注释），修法②接受
        stmt.bindBool(isDirectory, at: 5)
        stmt.bindInt64(size, at: 6)
        stmt.bindOptionalText(etag, at: 7)
        stmt.bindText(remotePath, at: 8)
        stmt.bindDouble(now, at: 9)                 // local_modified_at：对账无本地修改，记 now（Writer:170 同语义）
        stmt.bindOptionalDouble(remoteModifiedAt, at: 10)
        stmt.bindText(isDirectory ? "synced" : "cloudOnly", at: 11)
        stmt.bindText("automatic", at: 12)
        stmt.bindNull(at: 13)                        // current_generation：枚举/对账无代次
        stmt.bindDouble(now, at: 14)
        stmt.bindDouble(now, at: 15)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "INSERT sync_items (reconciliation)", code: 0, message: "step did not return DONE")
        }
    }

    /// 修改迁移（R-3A）：sync_status='cloudOnly' + etag/size/remote_modified_at/updated_at 更新为远端新值。
    /// 条件谓词 sync_status IN ('synced','cloudOnly')——并发 dirty 化时 UPDATE 零变更（防误伤）。
    /// 返回 sqlite3_changes==1（实际迁移）供 change_log 门控（WALQueue:150 CAS 范式）。
    private func markReconciledRowStale(handle: OpaquePointer, vaultId: String, objectId: String,
                                        etag: String, size: Int64, remoteModifiedAt: Double?, now: Double) throws -> Bool {
        let stmt = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_items SET
                sync_status = 'cloudOnly', etag = ?, size = ?, remote_modified_at = ?, updated_at = ?
            WHERE vault_id = ? AND object_id = ? AND sync_status IN ('synced','cloudOnly');
            """)
        stmt.bindText(etag, at: 1)
        stmt.bindInt64(size, at: 2)
        stmt.bindOptionalDouble(remoteModifiedAt, at: 3)
        stmt.bindDouble(now, at: 4)
        stmt.bindText(vaultId, at: 5)
        stmt.bindText(objectId, at: 6)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "UPDATE sync_items stale (reconciliation)", code: 0, message: "step did not return DONE")
        }
        return SQLiteConnection.changesCount(on: handle) == 1
    }

    /// 删除迁移（🔴-1 返修，AD-108①方案 B）：synced/cloudOnly → 'deleted' 终态（非 pendingDelete）——
    /// 对账型删除=exists 二次确认远端已删，spec §2.2 'deleted'（远端已删终态）语义吻合；
    /// 与 D.5.2 archive sync_items DELETE 守卫（sync_status='deleted'，JournalRecovery:310-313）匹配，
    /// 墓碑→archive→sync_items 协同物理清理生命周期闭合（O-07 删除即删除）。
    /// 返回 changes==1（并发 dirty 化防护，WALQueue:150 CAS 范式）。
    private func markReconciliationDeleted(handle: OpaquePointer, vaultId: String, objectId: String,
                                           now: Double) throws -> Bool {
        let stmt = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_items SET sync_status = 'deleted', updated_at = ?
            WHERE vault_id = ? AND object_id = ? AND sync_status IN ('synced','cloudOnly');
            """)
        stmt.bindDouble(now, at: 1)
        stmt.bindText(vaultId, at: 2)
        stmt.bindText(objectId, at: 3)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "UPDATE sync_items deleted (reconciliation)", code: 0, message: "step did not return DONE")
        }
        return SQLiteConnection.changesCount(on: handle) == 1
    }

    /// 墓碑最小集 INSERT（R-2bA：remote_confirmed=1 直接确认——远端缺失已经列表缺口 + exists 二次确认）。
    /// 10 列对齐 DDL（Schema:146-160）；recovery_payload_id=NULL、retention_until=deleted_at（零窗口=O-07），
    /// 产出即可被 D.5.2 archive pass 消费（生命周期闭合）。
    /// 幂等守卫**适配**：同 object_id 无墓碑才插（区别于 Committer:398-403 的 remote_confirmed=0 守卫——
    /// 本 pass 产出 remote_confirmed=1，防重复墓碑增殖）。
    private func insertReconciledTombstone(handle: OpaquePointer, vaultId: String, objectId: String,
                                           name: String, remotePath: String, baseEtag: String?, now: Double) throws {
        let guardStmt = try SQLiteStatement(db: handle, sql:
            "SELECT 1 FROM sync_tombstones WHERE vault_id = ? AND object_id = ? LIMIT 1;")
        guardStmt.bindText(vaultId, at: 1)
        guardStmt.bindText(objectId, at: 2)
        if guardStmt.step() == SQLiteStatement.rowCode { return }  // 幂等：已有墓碑（任意 confirmed 值），跳过 INSERT

        let stmt = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_tombstones(
                tombstone_id, vault_id, object_id, last_known_name, remote_path,
                base_etag, deleted_at, remote_confirmed, recovery_payload_id, retention_until)
            VALUES (?,?,?,?,?,?,?,1,NULL,?);
            """)
        stmt.bindText(UUID().uuidString, at: 1)
        stmt.bindText(vaultId, at: 2)
        stmt.bindText(objectId, at: 3)
        stmt.bindText(name, at: 4)
        stmt.bindText(remotePath, at: 5)
        stmt.bindOptionalText(baseEtag, at: 6)
        stmt.bindDouble(now, at: 7)   // deleted_at
        stmt.bindDouble(now, at: 8)   // retention_until=deleted_at（零窗口=O-07）
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "INSERT sync_tombstones (reconciliation)", code: 0, message: "step did not return DONE")
        }
    }

    /// 目录级联（删除传播，🔴-1 返修同步）：清洁子孙 → 'deleted' 终态 + 墓碑批量 + change_log 'deleted'。
    /// LIKE ESCAPE '\'（密文/明文路径均可能含 _/%，需转义）——语义复刻 Committer:428-463，
    /// dirty 子孙由 sync_status 谓词排除（R-7A 保护本地修改）；change_log 只记录本次实际状态迁移，
    /// 不能用全历史 object_id 去重，否则同键第二代删除不会触发 File Provider 全量恢复。
    /// 子孙落 'deleted' 终态与父行同步（review 🔴-1 证据③：FK RESTRICT 下子孙滞留 pendingDelete
    /// 会阻塞父行 archive 物理清理=楔死；必须同步终态保证生命周期闭合）。
    /// DEF-184②（AD-108⑦🟢-2）：本函数三条 LIKE 查询的 ASCII 大小写不敏感由 performRemoteReconciliation
    /// 函数顶 PRAGMA case_sensitive_like=ON 闭合（事务外设置，连接级生效）。密文 base32 全大写=pragma no-op
    /// 行为不变；明文 WebDAV '/Docs/%' 不再误命中 '/docs/x'，消除兄弟目录误级联。与 Committer:428-463 同型
    /// 缺口（Committer/JournalRecovery LIKE 同属大小写不敏感，随池登记不并修——本任务领土限本文件）。
    // internal for focused SQLITE_INTERRUPT/rollback regression tests.
    func cascadeReconciledDescendants(handle: OpaquePointer, vaultId: String, parentRemotePath: String,
                                              parentObjectId: String, now: Double) throws {
        let likePattern = Self.escapeReconciliationLike(parentRemotePath) + "/%"
        // 先固定本次 clean→deleted 的对象集。重复对账不会再次选中；同键重建后恢复 clean
        // 的第二代会再次选中并产生新的 revision，与是否存在第一代 deleted 日志无关。
        var transitioningIds: [String] = []
        do {
            let select = try SQLiteStatement(db: handle, sql: """
                SELECT object_id FROM sync_items
                WHERE vault_id = ? AND remote_path LIKE ? ESCAPE '\\' AND object_id != ?
                  AND sync_status IN ('synced','cloudOnly')
                ORDER BY object_id;
                """)
            select.bindText(vaultId, at: 1)
            select.bindText(likePattern, at: 2)
            select.bindText(parentObjectId, at: 3)
            while true {
                let rc = select.step()
                if rc == SQLiteStatement.doneCode { break }
                guard rc == SQLiteStatement.rowCode else {
                    let message = SQLiteConnection.lastErrorMessage(on: handle)
                    select.reset()
                    throw DatabaseError.stepFailed(
                        sql: "SELECT sync_items descendants (reconciliation cascade)",
                        code: rc,
                        message: message
                    )
                }
                transitioningIds.append(select.columnText(at: 0))
            }
        }

        // 子孙 sync_items → 'deleted' 终态（谓词 sync_status IN ('synced','cloudOnly')——dirty 子孙跳过）。
        let upd = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_items SET sync_status = 'deleted', updated_at = ?
            WHERE vault_id = ? AND remote_path LIKE ? ESCAPE '\\' AND object_id != ?
              AND sync_status IN ('synced','cloudOnly');
            """)
        upd.bindDouble(now, at: 1)
        upd.bindText(vaultId, at: 2)
        upd.bindText(likePattern, at: 3)
        upd.bindText(parentObjectId, at: 4)
        guard upd.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "UPDATE sync_items cascade (reconciliation)", code: 0, message: "step did not return DONE")
        }
        // 子孙墓碑批量（remote_confirmed=1；NOT EXISTS 防重；tombstone_id=lower(hex(randomblob(16))) 唯一）。
        let ins = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_tombstones(
                tombstone_id, vault_id, object_id, last_known_name, remote_path,
                base_etag, deleted_at, remote_confirmed, recovery_payload_id, retention_until)
            SELECT lower(hex(randomblob(16))), s.vault_id, s.object_id, s.name, s.remote_path,
                   s.etag, ?, 1, NULL, ?
            FROM sync_items s
            WHERE s.vault_id = ? AND s.remote_path LIKE ? ESCAPE '\\' AND s.object_id != ?
              AND s.sync_status = 'deleted'
              AND NOT EXISTS (SELECT 1 FROM sync_tombstones t
                              WHERE t.vault_id = s.vault_id AND t.object_id = s.object_id);
            """)
        ins.bindDouble(now, at: 1)   // deleted_at
        ins.bindDouble(now, at: 2)   // retention_until=deleted_at（零窗口=O-07）
        ins.bindText(vaultId, at: 3)
        ins.bindText(likePattern, at: 4)
        ins.bindText(parentObjectId, at: 5)
        guard ins.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "INSERT sync_tombstones cascade (reconciliation)", code: 0, message: "step did not return DONE")
        }
        // 只为上面选定的实际迁移写删除事件。五列日志由消费端统一触发全量恢复；
        // 每一代都必须留下 deleted，不能因第一代同键日志而静默吞掉后续删除。
        for objectId in transitioningIds {
            _ = try insertReconciliationChangeLog(handle: handle, vaultId: vaultId, objectId: objectId,
                                                  changeType: "deleted", now: now)
        }
    }

    /// change_log INSERT（对齐 Writer:208-222 模式，独立实现，返回 revision）。
    private func insertReconciliationChangeLog(handle: OpaquePointer, vaultId: String, objectId: String,
                                               changeType: String, now: Double) throws -> Int64 {
        let stmt = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at)
            VALUES (?,?,?,?);
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(objectId, at: 2)
        stmt.bindText(changeType, at: 3)
        stmt.bindDouble(now, at: 4)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "INSERT sync_change_log (reconciliation)", code: 0, message: "step did not return DONE")
        }
        return SQLiteConnection.lastInsertRowId(on: handle)
    }

    // MARK: - 静态 helper

    /// sidecar 守卫复刻 CryptomatorFormat:150（独立实现零触碰）：AppleDouble ._* 前缀 + macOS/vault 元文件。
    static func isReconciliationSidecar(name: String) -> Bool {
        if name.hasPrefix("._") { return true }
        switch name {
        case ".DS_Store", "dir.c9r", "dirid.c9r", "symlink.c9r", "name.c9s", "contents.c9r":
            return true
        default:
            return false
        }
    }

    /// LIKE 转义复刻（JournalRecovery:390 为 private，按纪律独立实现零触碰）：\ → \\、% → \%、_ → \_。
    private static func escapeReconciliationLike(_ value: String) -> String {
        var result = ""
        for ch in value {
            if ch == "\\" || ch == "%" || ch == "_" { result.append("\\") }
            result.append(ch)
        }
        return result
    }

    // MARK: - REQ001-D.6.3 localOnly 缺口补推（AD-110 七裁：R-1A/R-3A/R-4A/R-5A/R-7A）
    //
    // C.2.2 detect-only 留土闭合（:138 注释「补推=D.6.3 领土」）：path D 在 performRemoteReconciliation
    // 逐目录事务（C.2.2 withTransaction）之后、successCount 前执行（R-1A）。
    // localOnly 行（D.6.1.3 revert 产出，etag NULL）被 fetchCleanChildren synced/cloudOnly 谓词排除=对账盲区，
    // 本节突破谓词补视野：远端无同名→createFile（If-None-Match:*）；远端同名→modifyContent（If-Match 远端 etag，
    // 412 自然走 spec §4.2 冲突分叉，零新增协议语义，R-3A）。入队复用 commitGeneration 四写+acceptSavePersistent
    // legacy（R-5A，禁止裸 db INSERT WAL）；CAS 谓词 WHERE sync_status='localOnly'+changes==1 保幂等（R-7A→localCommitted）。

    /// localOnly 子项行查询（T-S1 静态锚：谓词含 sync_status='localOnly'，突破 fetchCleanChildren）。
    /// 复用 ReconciliationChildRow 形态（objectId/name/isDirectory/remotePath/etag）；size 由 commitGeneration
    /// 从 payloadURL 解析（resolveSize），无需 DB 读。
    /// DEF-196 L-2（AD-128 R-2=A 谓词式）：谓词追加 is_directory=0——目录行不再查出（与现状行为等价：
    /// 目录行本就撞 :687-692 无缓存守卫跳过），消 300s 周期 warning 噪音；目录补推留 D.2.x createDir 领土。
    private func fetchLocalOnlyChildren(handle: OpaquePointer, vaultId: String, parentObjectId: String) throws -> [ReconciliationChildRow] {
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT object_id, name, is_directory, remote_path, etag FROM sync_items
            WHERE vault_id = ? AND parent_id = ? AND sync_status = 'localOnly' AND is_directory = 0;
            """)
        stmt.bindText(vaultId, at: 1)
        stmt.bindText(parentObjectId, at: 2)
        var rows: [ReconciliationChildRow] = []
        while stmt.step() == SQLiteStatement.rowCode {
            rows.append(ReconciliationChildRow(
                objectId: stmt.columnText(at: 0),
                name: stmt.columnText(at: 1),
                isDirectory: stmt.columnInt64(at: 2) != 0,
                remotePath: stmt.columnText(at: 3),
                etag: stmt.columnOptionalText(at: 4)
            ))
        }
        return rows
    }

    /// R-7A 幂等 CAS 谓词：localOnly→localCommitted（sqlite3_changes==1 守卫，二次对账不重复入队）。
    /// commitGeneration 的 updateItemRow（Committer:909）用 WHERE vault_id+object_id 无 sync_status 谓词（非幂等），
    /// 故本 claim 先于 commitGeneration 原子迁移状态——changes==0=并发已迁出 localOnly（ModifyItem 触发等）→跳过防重复。
    /// T-S4 静态锚：UPDATE 谓词含 sync_status='localOnly' + changes==1 守卫。
    ///
    /// DEF-196 返修（AD-130 R-1=A，reviewer 🔴-1 修复）：claim 同语句置 current_generation = NULL。
    /// 生产 localOnly 行唯一来源=D.6.1.3 revertCancelledSyncStatus（WALQueue:612-627：UPDATE 仅 sync_status/updated_at，
    /// 随即 DELETE item_generations 行），故行携带**悬空非 NULL current_generation**（代次行已删，值本即垃圾指针）。
    /// claim 顺手置 NULL 双重语义：①清除悬空指针（卫生收益，generation 行已不存在）；②保证 commitGeneration 失败
    /// 回滚后（四写 withTransaction 整体回滚）列还原为 NULL，使既有补偿谓词 `current_generation IS NULL`
    /// （revertFailedBackfillClaim 下方）对生产形态同样命中——修前该谓词对悬空非 NULL 行永不命中致孤儿滞留。
    /// nil 夹具（T-B15 addLocalOnlyFile currentGeneration=nil）下置 NULL 为幂等 no-op，T-S-196a 锚与 T-B15 八断言零改写。
    /// CAS changes==1 守卫与 WHERE sync_status='localOnly' 谓词保持不变。
    /// T-S-196c 静态锚（文件级限定）：本文件内 `current_generation = NULL` 恰 1 命中（本 SET 子句；
    ///   Committer:684 注释含同字符串但不在本文件，锚文件级限定规避串计）。
    private func claimLocalOnlyForBackfill(handle: OpaquePointer, vaultId: String, objectId: String, now: Double) throws -> Bool {
        let stmt = try SQLiteStatement(db: handle, sql: """
            UPDATE sync_items SET sync_status = 'localCommitted', current_generation = NULL, updated_at = ?
            WHERE vault_id = ? AND object_id = ? AND sync_status = 'localOnly';
            """)
        stmt.bindDouble(now, at: 1)
        stmt.bindText(vaultId, at: 2)
        stmt.bindText(objectId, at: 3)
        guard stmt.step() == SQLiteStatement.doneCode else {
            throw DatabaseError.stepFailed(sql: "UPDATE sync_items localOnly claim (D.6.3)", code: 0, message: "step did not return DONE")
        }
        return SQLiteConnection.changesCount(on: handle) == 1
    }

    /// DEF-196（AD-128 R-1=A）：claim 成功后 commitGeneration/acceptSavePersistent 抛错路径的补偿 CAS 回退。
    /// 谓词 sync_status='localCommitted' AND current_generation IS NULL 精确判别三种间隙态：
    /// - commitGeneration 失败（四写回滚，generation 未落）→ changes==1 回退 'localOnly'（下轮重试）。
    /// - commitGeneration 成功但 acceptSavePersistent 失败（generation 已非 NULL+WAL 已存）→ 谓词不匹配
    ///   changes==0 **不回退**（该行非孤儿：spec §2.2 不变量成立、spec §5 WAL 悬空对账可救方向）。
    /// - 并发 ModifyItem 写入新代次（generation 非 NULL）→ changes==0 不误伤并发新代次。
    /// changes==0 静默跳过（非错误）；补偿自身失败降级 warning（回到现状孤儿，不比现状更差，边界④）。
    /// T-S-196a 静态锚：谓词含 current_generation IS NULL；T-S-196b 静态锚：调用点 claimed 标记接线。
    private func revertFailedBackfillClaim(handle: OpaquePointer, vaultId: String, objectId: String, now: Double) {
        do {
            let stmt = try SQLiteStatement(db: handle, sql: """
                UPDATE sync_items SET sync_status = 'localOnly', updated_at = ?
                WHERE vault_id = ? AND object_id = ? AND sync_status = 'localCommitted' AND current_generation IS NULL;
                """)
            stmt.bindDouble(now, at: 1)
            stmt.bindText(vaultId, at: 2)
            stmt.bindText(objectId, at: 3)
            guard stmt.step() == SQLiteStatement.doneCode else {
                throw DatabaseError.stepFailed(sql: "UPDATE sync_items backfill claim revert (DEF-196)", code: 0, message: "step did not return DONE")
            }
        } catch {
            Logger.shared.warning(.sync, "REQ001-D.6.3 Push recovery rollback failed (row remains an orphan in localCommitted; editing again can repair it) vaultId=\(vaultId) objectId=\(objectId): \(error.localizedDescription)")
        }
    }

    /// D.6.3 localOnly 缺口补推执行体（AD-110 R-1A/R-3A/R-4A/R-5A/R-7A）。
    /// 非抛出——R-4A fail-safe per-row：单行失败记 warning 并跳过继续，不整 pass abort
    /// （对齐 reconcileStaleTombstones:230-232 per-row 先例）；db 句柄/查询级失败亦降级返回不破坏 C.2.2 successCount。
    ///
    /// payload 来源（R-4A）：localOnly 行经 D.6.1.3 DELETE item_generations → payload 物理文件 2h 后被 PayloadJanitor sweep；
    /// 本地缓存文件（legacy sync_metadata.localPath）可能已被 LRU 驱逐→无内容→降级跳过留下轮（T-D11）。
    /// 有缓存则 stageReconciliationUpload clone+fsync（syncDirectory:54/63 先例）→commitGeneration 四写→acceptSavePersistent。
    private func backfillLocalOnlyGaps(vaultId: String, db: SQLiteConnection, parentObjectId: String,
                                       children: [StorageResource], now: Double) {
        let handle: OpaquePointer
        do { handle = try db.getHandle() } catch {
            Logger.shared.warning(.sync, "REQ001-D.6.3 Push recovery degraded: database handle unavailable vaultId=\(vaultId): \(error.localizedDescription)")
            return
        }
        let localOnlyRows: [ReconciliationChildRow]
        do { localOnlyRows = try fetchLocalOnlyChildren(handle: handle, vaultId: vaultId, parentObjectId: parentObjectId) }
        catch {
            Logger.shared.warning(.sync, "REQ001-D.6.3 Push recovery degraded: localOnly query failed vaultId=\(vaultId): \(error.localizedDescription)")
            return
        }
        guard !localOnlyRows.isEmpty else { return }
        let isEncrypted = (contextLock.withLock { configuredVFS })?.isEncrypted ?? false
        for row in localOnlyRows {
            // DEF-196（AD-128 R-1=A）：claim 成功标记+staged 追踪——catch 补偿 CAS 回退与顺手清理的判别输入。
            var claimed = false
            var staged: URL?
            do {
                // R-4A fail-safe：payload 来源定位——本地缓存文件 stage（stageReconciliationUpload:107 先例）。
                let existingMetadata = try metadataStore.getMetadataPersistent(fileId: row.objectId)
                guard let cachePath = existingMetadata?.localPath,
                      !cachePath.isEmpty,
                      fileManager.fileExists(atPath: cachePath) else {
                    Logger.shared.warning(.sync, "REQ001-D.6.3 Push recovery degraded: localOnly row has no usable local cache; retry next pass vaultId=\(vaultId) objectId=\(row.objectId)")
                    continue
                }
                let acceptedModifiedAt = existingMetadata?.localModifiedAt ?? Date()
                let stagedFile = try stageReconciliationUpload(URL(fileURLWithPath: cachePath))
                staged = stagedFile
                // R-7A CAS 幂等：localOnly→localCommitted（changes==1 守卫，二次对账不重复入队，T-S4）。
                // changes==0=并发已迁出 localOnly → 清理 staged 跳过防重复（幂等）。
                guard try claimLocalOnlyForBackfill(handle: handle, vaultId: vaultId, objectId: row.objectId, now: now) else {
                    try? fileManager.removeItem(at: stagedFile)
                    continue
                }
                claimed = true
                // R-3A 迁移语义：localOnly+远端同名→modifyContent（If-Match 远端 etag，412 走 spec §4.2）；
                // localOnly+远端无→createFile（If-None-Match:*，T-S3 expectedBaseETag=nil）。
                let remoteMatch = children.first { $0.path == row.remotePath }
                let operationType: String
                let expectedBaseETag: String?
                let currentETag: String?
                if let remote = remoteMatch {
                    operationType = "modifyContent"
                    expectedBaseETag = remote.etag   // If-Match（412 自然走 spec §4.2 冲突分叉，零新增）
                    currentETag = remote.etag        // 行 etag 更新为远端基线（updateItemRow COALESCE(?,etag)）
                } else {
                    operationType = "createFile"
                    expectedBaseETag = nil            // If-None-Match:*（T-S3）
                    currentETag = nil
                }
                // acceptSavePersistent 唤醒调度（legacy 并存；加密分流 AcceptCreatedFile:40-41 先例）。
                // legacy SyncStatus 无 localCommitted case（sync_v2.db 字符串态独立）——用 .pendingUpload
                // 对齐 AcceptCreatedFile:35 + prepareEnqueueLocked default 分支（.upload→.pendingUpload）。
                let operation: SyncOperation
                if isEncrypted {
                    operation = .encryptedUpload(fileId: row.objectId, fileName: row.name, parentId: parentObjectId,
                                                 localPath: stagedFile.path, vaultId: vaultId)
                } else {
                    operation = .upload(fileId: row.objectId, localPath: stagedFile.path, remotePath: row.remotePath)
                }
                let acceptedSize = existingMetadata?.size
                    ?? Int64((try? stagedFile.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0)
                let metadata = FileMetadata(fileId: row.objectId, name: row.name, parentId: parentObjectId,
                                            isDirectory: false, syncStatus: .pendingUpload,
                                            localPath: stagedFile.path, remotePath: row.remotePath,
                                            size: acceptedSize, localModifiedAt: acceptedModifiedAt)
                let acceptedSourceStableId = try registerUploadSourceForSync(metadata)
                // R-5A 复用 commitGeneration 四写通道（sync_items+item_generations+sync_operations_wal+sync_change_log，
                // 禁止裸 db INSERT WAL）。row 已存在（D.6.1.3 revert 不删行）→ updateItemRow 分支落 localCommitted（R-7A）。
                _ = try commitGeneration(payloadURL: stagedFile, objectId: row.objectId, parentId: parentObjectId,
                                         name: row.name, isDirectory: false, remotePath: row.remotePath,
                                         operationType: operationType, expectedBaseETag: expectedBaseETag,
                                         currentETag: currentETag, sourceStableId: acceptedSourceStableId,
                                         localModifiedAt: acceptedModifiedAt)
                try acceptSavePersistent(metadata: metadata, operation: operation, expectedETag: expectedBaseETag,
                                         sourceStableId: acceptedSourceStableId) {}
            } catch {
                // DEF-196（AD-128 R-1=A 方案①补偿 CAS 回退）：claim 成功后的失败路径补偿——
                // commitGeneration 抛错（四写 withTransaction 整体回滚，current_generation 未落）→
                // CAS 回退 'localOnly'，下轮对账 fetchLocalOnlyChildren 谓词重新命中可重试
                //（治孤儿行被 localOnly 谓词永久排除 + spec §2.2「localCommitted⇒∃committed WAL+dirty
                // generation」不变量破缺 + spec §5 无 WAL 可救三后果）。
                // 反向判别：commitGeneration 成功但 acceptSavePersistent 抛错（generation 已非 NULL+WAL 已存）
                // → 谓词 current_generation IS NULL 不匹配零变更，**不回退**（spec §5 WAL 悬空对账可救方向）；
                // 并发 ModifyItem 写入新代次（generation 非 NULL）同理不误伤。
                // 纪律（边界④/learnings #73 同族）：补偿后禁 rethrow 原错误，per-row fail-safe 语义不变。
                if claimed {
                    revertFailedBackfillClaim(handle: handle, vaultId: vaultId, objectId: row.objectId, now: now)
                }
                // DEF-205（崩溃恢复族·复合失败 WAL payload 营救，2026-12-10 裁决=文档化不修）：
                // 复合失败场景=commitGeneration 成功（WAL committed，generation.payload_path=sha256 寻址路径）
                // 但 relocate（Committer:141 `try?` 吞错）失败+acceptSavePersistent 抛错叠加。
                // 卡面提议「relocate 失败则保留 staged 移交 WAL / 改写 payload_id 指向原 cachePath」——
                // 现场裁决两法**均不操作**：WAL 上传链（processWALItem R-9 守卫 WALExecution:79 +
                // mapOperation localPath :36）解析 payload **独走 item_generations.payload_path**（sha256 路径，
                // Queue SELECT LEFT JOIN g.payload_path :109），**不经 WAL.payload_id**（staged UUID 仅入
                // PayloadJanitor 保护集 :118 不参与上传解析）。故保留 staged / 改写 payload_id 对上传零效果——
                // sha256 路径缺失（relocate 失败）则 WAL 必败，删 staged 不恶化（反优于留=少一孤儿）。
                // fail-safe：原 cachePath（metadataStore.localPath :831）未丢；用户重编辑=自愈入口（新 staging+
                // commit 生成新 generation+payload_path）。行滞留 localCommitted 非 localOnly，fetchLocalOnlyChildren
                // 不重取（下轮对账不自动重 stage），但不构成数据丢失（内容在 cachePath）。真根因=Committer:141
                // `try?` 吞 relocate 错（DEF-167(b) fail-open 吞错族交叉）——去 `try?` 则 commitGeneration throw→
                // catch 走 revertFailedBackfillClaim 正确回退（current_generation IS NULL 命中→localOnly→重 stage）。
                //
                // staged 顺手清理（修正 D-1 事实：relocate 不删源 payloadURL，见 Committer:1069-1071/1093）：
                // commitGeneration 成功路径 relocate 已 copy 出 sha256 路径→删 staged 为正确清理（staged 冗余副本，
                // WAL 用 sha256 路径不依赖 staged）；commitGeneration 失败路径 staged 仍在 pending_uploads→删之
                // 清孤儿（WAL 未提交无 payload_id 引用）。
                if let staged {
                    try? fileManager.removeItem(at: staged)
                }
                // R-4A fail-safe per-row：单行失败记 warning 并跳过继续，不整 pass abort。
                Logger.shared.warning(.sync, "REQ001-D.6.3 Push recovery failed for one row; continuing with next row vaultId=\(vaultId) objectId=\(row.objectId): \(error.localizedDescription)")
            }
        }
    }
}
