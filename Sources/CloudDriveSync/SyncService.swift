//
//  SyncService.swift
//  CloudDriveSync
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  同步子系统统一门面服务
//

import Foundation
import CloudDriveContracts
import CloudDriveSystem
import CloudDriveSupport
import CloudDrivePersistence

/// 统一同步服务类
public final class SyncService: @unchecked Sendable {
    public static let shared = SyncService()
    
    let fileManager = FileManager.default
    public let metadataStore: SyncMetadataStore
    public let queue: OfflineSyncQueue
    public let networkMonitor: NetworkMonitorServiceProtocol
    public let conflictResolver: SyncConflictResolver
    
    // MARK: - 队列消费重入守卫（WALK B9-F12 走查备注闭环）
    // processingLock + isProcessingQueue + hasPendingQueueCheck 三件套构成 processSyncQueue()
    // （定义于 SyncService+Scheduling 扩展）的重入/并发守卫：并发的 processSyncQueue 入口
    // （网络恢复回调 onStatusChanged、configure、scheduledRetry、recoverQueueOnUnlock）发现
    // isProcessingQueue==true 时置 hasPendingQueueCheck=true 后即返回，运行中的 drain 在当前
    // 迭代结束后据该标志重跑（见 drainPendingOperations 的 hasPendingQueueCheck 分支）。
    // flag 定义于本文件而消费于扩展；锁+flag+pending 跨文件契约自洽，无重入缺陷（WALK 结论同）。
    let processingLock = NSLock()
    var isProcessingQueue = false
    var hasPendingQueueCheck = false
    var journalFaultInjector: ((JournalFaultPoint) throws -> Void)?

    /// First real remote result, captured before the initial receipt write.
    /// It is deliberately volatile: a cold restart uses the durable receipt or
    /// strict remote content proof instead of trusting process memory.
    let completionReceiptLock = NSLock()
    var volatileCompletionReceipts: [String: SyncCompletionReceipt] = [:]

    /// Journal-first creates that failed replay in this process. Their journal and
    /// scheduler gates stay in place (never uploaded), while every other commit
    /// intent keeps flowing instead of being wedged by one unsatisfiable entry.
    let createAcceptanceQuarantineLock = NSLock()
    var quarantinedCreateAcceptances: Set<String> = []
    
    public let vaultId: String?

    /// REQ001-D.1.3: sync_v2.db 连接（spec §4.1 四写事务载体）。
    /// vault-scoped 实例（vaultId != nil）在 init 中打开并 ensure schema；shared singleton（vaultId==nil）为 nil。
    public let syncDatabase: SQLiteConnection?

    let contextLock = NSLock()
    var storageClient: StorageClient?
    weak var configuredVFS: (any SyncVaultAccess)?
    // Idle payload sweep cursor is owned by the queue consumer lease. Never
    // retain the commit lock across namespace traversal or the whole sweep.
    var confirmedReclaimCursor: String?
    var scheduledRetry: Task<Void, Never>?
    var activeDrainTask: Task<Void, Never>?
    /// DEF-029（WALK-batch-7 F2）：同进程 drain 代次 token。每次 drain 注册在
    /// processingLock 下自增并快照；drain 退出复位时仅当 `drainGeneration == 快照值`
    /// 才清 `isProcessingQueue`/`activeDrainTask`，防止被取消的旧 drain 覆写新 drain 状态。
    /// 跨进程单消费者选举仍由 consumer.lock（flock）承担，本字段只闭合同进程内
    /// drain 注册窗口与退出复位竞态（L70-88/L112-115）。
    var drainGeneration: UInt64 = 0
    let automaticallyProcessesQueue: Bool
    let notifiesFileProvider: Bool

    /// 可注入的跨进程变更通知出口（默认桥接 FileProviderSync.shared），
    /// 避免同步引擎各扩展直接依赖全局通知单例。
    public var fileChangeNotifier: (String, String, String?, String?) -> Void = { vaultId, fileId, parentId, oldParentId in
        FileProviderSync.shared.notifyFileChanged(vaultId: vaultId, fileId: fileId, parentId: parentId, oldParentId: oldParentId)
    }

    /// 远端对账或三库自动自愈发生变更时的通知出口（nil 时按 notifiesFileProvider 默认走 FileProviderSync.shared）。
    public var vaultReconciledNotifier: ((String) -> Void)?

    /// The notification is domain-scoped, and is not a second operation callback.
    /// Injection also allows the outbox to be tested without contacting macOS.
    public var providerDeletionErrorResolvedNotifier: (String, String) async -> Bool = { vaultId, code in
        await FileProviderSync.shared.signalDeletionErrorResolved(vaultId: vaultId, code: code)
    }


    /// 由宿主在解锁加密保险库时注入，作为对账 sidecar 判定的唯一真源。
    public var vaultEntryPolicy: (any VaultEntryPolicy)?

    func notifyFileChanged(vaultId: String, fileId: String, parentId: String? = nil, oldParentId: String? = nil) {
        fileChangeNotifier(vaultId, fileId, parentId, oldParentId)
    }

    func notifyVaultReconciled(vaultId: String) {
        if let notifier = vaultReconciledNotifier {
            notifier(vaultId)
        } else if notifiesFileProvider {
            FileProviderSync.shared.notifyVaultReconciled(vaultId: vaultId)
        }
    }

    public var activeVFS: (any SyncVaultAccess)? {
        get { contextLock.withLock { configuredVFS } }
        set {
            guard newValue == nil || vaultId == nil || newValue?.vaultId == vaultId else {
                Logger.shared.error(.sync, "Refusing VFS from a different vault")
                return
            }
            contextLock.withLock { configuredVFS = newValue }
        }
    }

    /// REQ001-D.2.1（AD-34 R-2）：双轨门控运行期属性——true 时 drainPendingOperations 分流到
    /// processWALQueueAsync（消费 sync_operations_wal），false 时走 legacy processQueueAsync。
    /// 默认 false = 零行为变更（既有上传路径不破）；测试可注入 true。无需 schema/配置迁移。
    public var useSyncV2Scheduling: Bool = false

    // MARK: - REQ001-D.6.1.1 规则变更钩子入口（AD-55 R-5①）
    // stored property 禁入 extension → 放主声明（任务纪律）。
    // 钩子本体=日志+时间戳+可注入 handler（默认 nil）；重评估事务=D.6.1.2，本任务不吞并。
    public var ignoreRulesChangedHandler: ((String?) -> Void)?
    public private(set) var lastIgnoreRulesChangedAt: Date?
    private var ignoreRulesObserverToken: NSObjectProtocol?

    // MARK: - REQ001-D.6.1.2 忽略规则重评估注入点（AD-86 R-1①/D-2）
    // stored property 禁入 extension → 放主声明（与 D.6.1.1 同纪律）。
    /// shouldIgnore 闭包注入点——Sync L2 不可 import VFS L3（层级硬约束，analysis §2.7），
    /// 由 appex/app（L4+）注入 IgnoreRuleEngine.shared.shouldIgnore。
    /// 签名 (path, name, isDirectory, vaultId) -> Bool；nil=未接线（重评估 guard 空转不抛错）。
    public var ignoreRuleMatcher: ((String, String, Bool, String) -> Bool)?
    /// DEF-151 兜底比对源（D-2 defer-retry 语义核心）：仅成功重评估（非 lease busy deferred）后更新。
    public private(set) var lastReevaluatedAt: Date?

    // MARK: - REQ001-C.2.2 远端对账节流属性（AD-104 R-4A）
    /// 最近一次远端对账执行时间戳（节流守卫 300s，对齐 scheduleRetryLocked 退避上限）。
    /// internal(set)：extension（SyncService+DirectoryReconciliation）同模块可写；测试跨模块不可写——
    /// T-11 节流三分支经 reconcileRemoteDirectory(now:) 时钟参数注入验证（无 test-only 后门）。
    /// 语义：仅实质对账执行后更新；storageClient 未配置的空转不消费节流配额（首启不被推迟 300s）。
    public internal(set) var lastReconciledAt: Date?
    private let reconcileLock = NSLock()
    private var isReconciling = false
    private var reconcileWaiters: [CheckedContinuation<Void, Never>] = []

    func beginRemoteReconciliation(now: Date, throttleSeconds: TimeInterval) -> Bool {
        reconcileLock.withLock {
            guard !isReconciling else { return false }
            if let last = lastReconciledAt, now.timeIntervalSince(last) < throttleSeconds {
                return false
            }
            isReconciling = true
            return true
        }
    }

    func acquireRemoteReconciliation(now: Date, throttleSeconds: TimeInterval) async -> Bool {
        while true {
            enum Action {
                case acquired
                case throttled
                case wait
            }
            let action = reconcileLock.withLock { () -> Action in
                if isReconciling { return .wait }
                if let last = lastReconciledAt, now.timeIntervalSince(last) < throttleSeconds {
                    return .throttled
                }
                isReconciling = true
                return .acquired
            }
            switch action {
            case .acquired:
                return true
            case .throttled:
                return false
            case .wait:
                await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                    let shouldResumeImmediately = reconcileLock.withLock { () -> Bool in
                        if !isReconciling { return true }
                        reconcileWaiters.append(continuation)
                        return false
                    }
                    if shouldResumeImmediately {
                        continuation.resume()
                    }
                }
            }
        }
    }

    func endRemoteReconciliation(successAt: Date?) {
        let waiters = reconcileLock.withLock { () -> [CheckedContinuation<Void, Never>] in
            if let successAt {
                lastReconciledAt = successAt
            }
            isReconciling = false
            let pending = reconcileWaiters
            reconcileWaiters.removeAll(keepingCapacity: false)
            return pending
        }
        for waiter in waiters {
            waiter.resume()
        }
    }
    /// 最近一次三库一致性自动自愈扫描时间戳（节流守卫 300s）。
    public internal(set) var lastAutoHealAt: Date?
    private let autoHealLock = NSLock()

    func shouldAttemptAutoHeal(now: Date, interval: TimeInterval) -> Bool {
        autoHealLock.withLock {
            if let last = lastAutoHealAt, now.timeIntervalSince(last) < interval {
                return false
            }
            lastAutoHealAt = now
            return true
        }
    }
    /// AD-86 R-6②：handler 触发路径异步派发的串行队列（观察者回调线程不确定，防阻塞投递线程）；
    /// 串行化保证事件风暴下重评估不并发。DEF-151 兜底路径绕开本队列同步直调 worker。
    private let ignoreRuleReevalQueue = DispatchQueue(label: "net.aabg.CloudDrive.sync.ignoreRuleReeval")

    public init(
        vaultId: String? = nil,
        metadataStore: SyncMetadataStore? = nil,
        queue: OfflineSyncQueue? = nil,
        networkMonitor: NetworkMonitorServiceProtocol = NetworkMonitorService.shared,
        conflictResolver: SyncConflictResolver = SyncConflictResolver(),
        automaticallyProcessesQueue: Bool = true,
        notifiesFileProvider: Bool = true
    ) {
        self.vaultId = vaultId
        // WALK B9-F11 闭环确认：下方 .json 后缀 URL 为「逻辑/迁移源 URL」，非明文 JSON 持久化。
        // SyncMetadataStore / OfflineSyncQueue 内部剥离 .json 追加 .db → 实存 SQLite
        // （sync_metadata.db / sync_queue.db），符合 AGENTS.md「持久层统一为加密 SQLite db」。
        // .json 后缀保留仅为兼容两库的 legacy JSON→SQLite 一次性迁移探针
        // （pathExtension=="json" && fileExists → 解码入库后改名 .bak）；改字面量为 .db 会
        // 静默关闭该探针致存量 .json 孤儿不迁移，故有意保留。落盘内容=纯文件元数据+同步操作队列
        // （file_id/name/parent_id/sync_status/local_path/remote_path/size/etag/operation_json 等），
        // 无凭据/密钥/token——不触 AGENTS.md「机密禁明文通道」红线。
        self.metadataStore = metadataStore ?? SyncMetadataStore(metadataURL: SyncStoragePaths.directory(for: vaultId).appendingPathComponent("sync_metadata.json"), vaultId: vaultId)
        self.queue = queue ?? OfflineSyncQueue(queueURL: SyncStoragePaths.directory(for: vaultId).appendingPathComponent("sync_queue.json"))
        self.automaticallyProcessesQueue = automaticallyProcessesQueue
        self.notifiesFileProvider = notifiesFileProvider
        self.networkMonitor = networkMonitor
        self.conflictResolver = conflictResolver

        // REQ001-D.1.3: vault-scoped 实例打开 sync_v2.db（spec §4.1 四写事务载体）。
        // shared singleton（vaultId==nil）不打开——只 vault-scoped 实例打开。
        if let vaultId {
            self.syncDatabase = Self.openSyncDatabase(for: vaultId)
        } else {
            self.syncDatabase = nil
        }

        do { try withJournalCommit {} }
        catch { Logger.shared.error(.sync, "Cannot recover local sync commits: \(error.localizedDescription)") }

        // 注册网络恢复回调
        self.networkMonitor.onStatusChanged { [weak self] status in
            if status == .online {
                self?.queue.retryTransientOperations()
                // REQ001-D.2.2：网络恢复时清零 WAL committed 行退避（对称 legacy retryTransientOperations）。
                // flag 门控——仅 useSyncV2Scheduling=true 且 vault-scoped（syncDatabase/vaultId 非 nil）时执行；
                // flag=false 零行为变更（AD-34 R-2，legacy L92 无条件调用不变=AD-51 R-2A）。
                // 先于 processSyncQueue：退避清零后本轮 drain 立即重选被恢复的行（任务核心意图）。
                if self?.useSyncV2Scheduling == true, let self, let db = self.syncDatabase, let vid = self.vaultId {
                    do {
                        try SyncOperationsWALQueue(syncDatabase: db, vaultId: vid, legacyQueue: self.queue).retryTransientWAL()
                    } catch {
                        Logger.shared.error(.sync, "Cannot reset WAL transient backoff: \(error.localizedDescription)")
                    }
                }
                self?.processSyncQueue()
            }
        }

        // REQ001-D.6.1.1（AD-55 R-4② 进程内层）：注册进程内规则变更观察者。
        // 过滤条件：event.vaultId == nil（global 全命中）|| == self.vaultId（vault-scoped）。
        // shared singleton（vaultId==nil）仅接收 global 事件；vault-scoped 接收 global + 本库。
        // 🟢-1（REQ001-D.6.1.2 顺手修）：过滤式删 `|| self.vaultId == nil` 析取支——
        // 原析取支使 shared 对他库 vault-scoped 事件也放行，污染 lastIgnoreRulesChangedAt
        // 驱动语义（D.6.1.2 使该时间戳成为重评估操作语义）；修后与注释口径一致（shared 仅收 global）。
        ignoreRulesObserverToken = NotificationCenter.default.addObserver(
            forName: .ignoreRulesDidChange,
            object: nil,
            queue: nil
        ) { [weak self] note in
            guard let self else { return }
            let eventVaultId = note.userInfo?[IgnoreRuleEvent.vaultIdKey] as? String
            if eventVaultId == nil || eventVaultId == self.vaultId {
                self.notifyIgnoreRulesChanged(vaultId: eventVaultId)
            }
        }
        
        // Configuration starts the consumer; avoid an unstructured init scan
        // racing that consumer and starving the first accepted write in a
        // short-lived File Provider session. No new timer is needed.
        Logger.shared.info(.sync, "SyncService initialized")
    }

    deinit {
        if let ignoreRulesObserverToken {
            NotificationCenter.default.removeObserver(ignoreRulesObserverToken)
        }
    }
    
    // MARK: - REQ001-D.6.1.1 规则变更钩子（AD-55 R-5①）
    // 本体=日志+时间戳+可注入 handler；重评估事务（WAL 逐条 shouldIgnore）=D.6.1.2。
    // 与 lastIgnoreRulesChangedAt 同文件（private(set) 访问范围限制），故不入 extension。
    public func notifyIgnoreRulesChanged(vaultId: String?) {
        lastIgnoreRulesChangedAt = Date()
        Logger.shared.info(.sync, "📌 Ignore rules changed (vaultId=\(vaultId ?? "global")) — reevaluation hook invoked")
        ignoreRulesChangedHandler?(vaultId)
    }

    // MARK: - REQ001-D.6.1.2 WAL 重评估（AD-86 R-1①/D-2）

    /// 忽略规则重评估入口（同步 worker）。命中规则变更后逐条 shouldIgnore 已排队 committed WAL 行。
    /// guard：syncDatabase/vaultId/ignoreRuleMatcher 任一 nil → 返回不抛错（shared/未接线，同 commitGeneration 先例）。
    /// D-2：reevaluateCommittedWAL 返回 nil（lease busy deferred）时不更新 lastReevaluatedAt——
    /// DEF-151 兜底比对 lastIgnoreRulesChangedAt>lastReevaluatedAt 下轮 drain 重试（defer-retry 语义核心）。
    /// R-6② 线程模型：事件驱动路径经 scheduleIgnoreRuleReevaluation 异步派发；本 worker 同步执行
    /// （DEF-151 兜底 drain 入口直调，drain 未持 lease 安全）。幂等：WHERE phase='committed' 精确等值二次零匹配。
    public func reevaluateIgnoreRules(scope: String?) {
        guard let db = syncDatabase, let vid = vaultId, let matcher = ignoreRuleMatcher else { return }
        let walQueue = SyncOperationsWALQueue(syncDatabase: db, vaultId: vid, legacyQueue: queue)
        do {
            let cancelled = try walQueue.reevaluateCommittedWAL(vaultId: vid, shouldIgnore: matcher)
            guard let cancelled else {
                Logger.shared.info(.sync, "📌 Ignore-rules WAL reevaluation deferred (consumer lease busy, vaultId=\(vid))")
                return
            }
            lastReevaluatedAt = Date()
            if cancelled > 0 {
                Logger.shared.info(.sync, "📌 Ignore-rules reevaluation cancelled \(cancelled) committed WAL operations (vaultId=\(vid), scope=\(scope ?? "global"))")
            }
            // REQ001-D.6.1.3 接线：cancelled WAL 行 sync_status 回退（R-2① 独立事务，AD-86 R-7① 边界）。
            // reevaluateCommittedWAL 标 cancelled 后 sync_status 仍 'localCommitted' → 本调用补齐回退
            // → synced/localOnly（R-3① etag 判定）+ DELETE generation 解除引用（R-4①）
            // + 事务后逐 sha payload 清理（R-5①）。非依赖 cancelled 计数——冷启动 DEF-151 路径
            // cancelled==0 但有滞留 cancelled 行时亦补做（T-24 崩溃恢复）。幂等：二次执行零副作用（T-23）。
            let reverted = try withJournalCommit {
                try walQueue.revertCancelledSyncStatus(vaultId: vid)
            }
            if reverted > 0 {
                Logger.shared.info(.sync, "📌 Ignore-rules revert: \(reverted) cancelled WAL rows sync_status reverted (vaultId=\(vid))")
            }
        } catch {
            Logger.shared.error(.sync, "Cannot reevaluate WAL ignore rules (vaultId=\(vid)): \(error.localizedDescription)")
        }
    }

    /// AD-86 R-6②：handler 触发路径异步派发入口——派发到串行队列执行 reevaluateIgnoreRules
    /// （观察者回调线程不确定，防阻塞投递线程；串行化保证事件风暴下重评估不并发）。
    /// DEF-151 兜底/测试直调 reevaluateIgnoreRules 同步 worker；本方法仅供事件驱动路径。
    public func scheduleIgnoreRuleReevaluation(scope: String?) {
        ignoreRuleReevalQueue.async { [weak self] in
            self?.reevaluateIgnoreRules(scope: scope)
        }
    }

    public func configure(storageClient: StorageClient, vfs: (any SyncVaultAccess)? = nil) {
        guard vfs == nil || vaultId == nil || vfs?.vaultId == vaultId else {
            Logger.shared.error(.sync, "Refusing storage configuration from a different vault")
            return
        }
        contextLock.withLock {
            self.storageClient = storageClient
            if let vfs { self.configuredVFS = vfs }
        }
        do {
            // Replays journal-first creates after their VFS becomes available and
            // before either scheduler can observe a prepared/gated operation.
            try withJournalCommit {}
        } catch {
            Logger.shared.error(.sync, "Cannot replay vault create acceptance journals: \(error.localizedDescription)")
            return
        }
        processSyncQueue()
    }
    
    var productionQualifiedEncryptedAdmission: Bool {
        let context = contextLock.withLock { (configuredVFS, storageClient) }
        guard let vfs = context.0, let vaultId, vfs.vaultId == vaultId, vfs.isEncrypted else { return false }
        return context.1?.supportsProductionVaultTrash == true
    }

    public func getStorageClient() -> StorageClient? {
        return contextLock.withLock { storageClient }
    }
    
    public func getNetworkStatus() -> NetworkStatus {
        networkMonitor.currentStatus
    }

    // MARK: - REQ001-D.1.3 sync_v2.db 四写事务前门

    /// spec §4.1 四写事务入口（委托至 SyncGenerationCommitter）。
    /// vault-scoped 实例（syncDatabase != nil）执行四写并返回回执；shared singleton 返回 nil（不抛错）。
    /// 四写先于 legacy acceptSavePersistent（并存期：四写不落后于 legacy；四写失败则整事务 ROLLBACK 并向上抛）。
    public func commitGeneration(payloadURL: URL, objectId: String, parentId: String?,
                                 name: String, isDirectory: Bool, remotePath: String,
                                 operationType: String, expectedBaseETag: String?,
                                 currentETag: String?, size: Int64? = nil,
                                 sha256: String? = nil, sourceStableId: String? = nil,
                                 localModifiedAt: Date? = nil,
                                 traceId: String? = nil) throws -> CommitReceipt? {
        guard let db = syncDatabase, let vid = vaultId else { return nil }
        let acceptedSourceStableId = try sourceStableId ?? activeVFS?.uploadSourceStableIdentifier(for: objectId)
        return try SyncGenerationCommitter(syncDatabase: db, vaultId: vid).commitGeneration(
            payloadURL: payloadURL, objectId: objectId, parentId: parentId, name: name,
            isDirectory: isDirectory, remotePath: remotePath, operationType: operationType,
            expectedBaseETag: expectedBaseETag, currentETag: currentETag,
            size: size, sha256: sha256, sourceStableId: acceptedSourceStableId,
            localModifiedAt: localModifiedAt, traceId: traceId)
    }

    /// 打开 vault 的 sync_v2.db 并 ensure 六表 schema。
    /// 损坏时 opener 已归档（Payloads 保留）；并存期降级为 legacy-only，不阻塞 SyncService 启动。

    // MARK: - REQ001-C.4.5 删除管线（墓碑，AD-52 方案 B）

    /// spec §2.1 PendingDelete 前门（委托至 SyncGenerationCommitter.commitDelete）。
    /// vault-scoped 实例（syncDatabase != nil）执行五写（sync_items pendingDelete + 墓碑最小集 + WAL delete
    /// committed + change_log deleted + pending WAL 取消）并返回回执；shared singleton 返回 nil（不抛错）。
    /// 远端确认翻转由 JournalRecovery.confirmTombstoneRemoteDeleted 承担（方案 B）。
    public func commitDelete(objectId: String, parentId: String?, name: String,
                             isDirectory: Bool, remotePath: String,
                             expectedBaseETag: String?, sourceStableId: String? = nil,
                             traceId: String? = nil) throws -> CommitReceipt? {
        guard let db = syncDatabase, let vid = vaultId else { return nil }
        return try SyncGenerationCommitter(syncDatabase: db, vaultId: vid).commitDelete(
            objectId: objectId, parentId: parentId, name: name, isDirectory: isDirectory,
            remotePath: remotePath, expectedBaseETag: expectedBaseETag, sourceStableId: sourceStableId, traceId: traceId)
    }

    // MARK: - REQ001-C.4.3 移动/重命名管线（AD-50 同事务安全换键）

    /// spec §4.1 move 三写事务入口（委托至 SyncGenerationCommitter.commitMove）。
    /// vault-scoped 实例（syncDatabase != nil）执行换键+WAL+change_log 并返回回执；
    /// shared singleton 返回 nil（不抛错）。
    /// AD-50：同事务安全换键（INSERT 新行+三子表 re-point+DELETE 旧行），禁 DELETE+INSERT 裸操作。
    public func commitMove(oldObjectId: String, newObjectId: String, parentId: String?,
                           name: String, isDirectory: Bool, sourcePath: String, targetPath: String,
                           expectedBaseETag: String?, confirmed: Bool,
                           resultETag: String? = nil, suppressMoveOperation: Bool = false,
                           previousParentId: String? = nil,
                           traceId: String? = nil,
                           confirmedSourceStableId: String? = nil) throws -> CommitReceipt? {
        guard let db = syncDatabase, let vid = vaultId else { return nil }
        return try SyncGenerationCommitter(syncDatabase: db, vaultId: vid).commitMove(
            oldObjectId: oldObjectId, newObjectId: newObjectId, parentId: parentId, name: name,
            isDirectory: isDirectory, sourcePath: sourcePath, targetPath: targetPath,
            expectedBaseETag: expectedBaseETag, confirmed: confirmed,
            resultETag: resultETag, suppressMoveOperation: suppressMoveOperation,
            previousParentId: previousParentId, traceId: traceId,
            confirmedSourceStableId: confirmedSourceStableId)
    }

    /// Pending uploads already changed ownership in legacy/VFS. Record only the
    /// presentation projection on their unique old sync_v2 mirror: no move WAL,
    /// child re-point, name/path rewrite or pending target mutation is allowed.
    public func recordPendingMovePresentation(oldObjectId: String, oldParentId: String,
                                              newParentId: String,
                                              sourceStableId: String? = nil) throws {
        guard let db = syncDatabase, let vid = vaultId else { return }
        try db.withTransaction {
            let handle = try db.getHandle()
            let mirrorObjectId: String
            if let sourceStableId {
                // S→M→N keeps one presentation mirror while VFS/legacy rekey.
                // Locate that mirror only through the identity persisted with its
                // accepted content operations; never guess from the current path.
                let mirrors = try SQLiteStatement(db: handle, sql: """
                    SELECT DISTINCT w.object_id FROM sync_operations_wal w
                    JOIN sync_items s ON s.vault_id=w.vault_id AND s.object_id=w.object_id
                    WHERE w.vault_id=? AND w.source_stable_id=?
                      AND w.operation_type IN ('createFile', 'modifyContent', 'createDir');
                    """)
                mirrors.bindText(vid, at: 1)
                mirrors.bindText(sourceStableId, at: 2)
                var ids: [String] = []
                while true {
                    let code = mirrors.step()
                    if code == SQLiteStatement.doneCode { break }
                    guard code == SQLiteStatement.rowCode else {
                        throw SyncError.operationFailed("Cannot resolve pending move mirror (SQLite \(code))")
                    }
                    ids.append(mirrors.columnText(at: 0))
                }
                guard ids.count == 1, let unique = ids.first else {
                    throw SyncError.operationFailed("Pending move identity has no unique sync_v2 presentation mirror")
                }
                mirrorObjectId = unique
            } else {
                // Pre-v2 compatibility is limited to the explicitly supplied key.
                // New production callers always provide acceptance-time identity.
                mirrorObjectId = oldObjectId
            }
            let current = try SQLiteStatement(db: handle, sql: """
                SELECT parent_id FROM sync_items WHERE vault_id=? AND object_id=? LIMIT 1;
                """)
            current.bindText(vid, at: 1)
            current.bindText(mirrorObjectId, at: 2)
            let code = current.step()
            guard code == SQLiteStatement.rowCode else {
                throw SyncError.operationFailed("Pending move has no unique sync_v2 presentation mirror")
            }
            // The persisted mirror is authoritative. SQL NULL is a real ROOT
            // parent, not an unknown value that may be replaced by caller state.
            let eventOldParent = current.columnOptionalText(at: 0)
                ?? SyncChangeLogFeed.rootContainerSentinel
            let resolvedNewParent: String? = ["ROOT", "/", ""].contains(newParentId) ? nil : newParentId
            let update = try SQLiteStatement(db: handle, sql: """
                UPDATE sync_items SET parent_id=?, updated_at=? WHERE vault_id=? AND object_id=?;
                """)
            update.bindOptionalText(resolvedNewParent, at: 1)
            update.bindDouble(Date().timeIntervalSince1970, at: 2)
            update.bindText(vid, at: 3)
            update.bindText(mirrorObjectId, at: 4)
            guard update.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot project pending move container")
            }
            let event = try SQLiteStatement(db: handle, sql: """
                INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at, old_parent_id)
                VALUES (?, ?, 'updated', ?, ?);
                """)
            event.bindText(vid, at: 1)
            event.bindText(mirrorObjectId, at: 2)
            event.bindDouble(Date().timeIntervalSince1970, at: 3)
            event.bindText(eventOldParent, at: 4)
            guard event.step() == SQLiteStatement.doneCode else {
                throw SyncError.operationFailed("Cannot record pending move presentation")
            }
        }
    }

    // MARK: - REQ001-C.2.1.3 枚举落库（G-B.3 数据面前置）

    /// spec §2.2 枚举流落库入口（委托至 SyncEnumerationWriter）。
    /// vault-scoped 实例（syncDatabase != nil）执行 sync_items upsert + sync_change_log；
    /// shared singleton（vaultId==nil）静默返回不抛错（AD-34 降级先例，同 commitGeneration）。
    /// etag 原样透传（AD-69①），不重序列化；目录→'synced'、文件→'cloudOnly'（AD-69③）。
    /// 写失败由调用方 do/catch + Logger error 不阻断枚举展示（AD-69④）。
    public func retiredEnumerationKeys(parentId: String) throws -> [String: String] {
        guard let db = syncDatabase, let vid = vaultId else { return [:] }
        return try SyncEnumerationWriter(syncDatabase: db, vaultId: vid).retiredKeys(parentId: parentId)
    }

    public func isSettledEnumerationPath(objectId: String, path: String) throws -> Bool {
        guard let db = syncDatabase, let vid = vaultId else { return false }
        guard try !queue.allItemsPersistent().contains(where: { row in
            row.operation.fileId == objectId || row.operation.remotePath == path || {
                if case .move(_, let source, _) = row.operation { return source == path }; return false
            }()
        }) else { return false }
        return try SyncEnumerationWriter(syncDatabase: db, vaultId: vid).isSettledEnumerationPath(objectId: objectId, path: path)
    }

    public func canReadmitConfirmedRetirement(objectId: String, path: String) throws -> Bool {
        guard let db = syncDatabase, let vid = vaultId, try isSettledEnumerationPath(objectId: objectId, path: path) else { return false }
        return try SyncEnumerationWriter(syncDatabase: db, vaultId: vid).canReadmitConfirmedRetirement(objectId: objectId, path: path)
    }

    public func recordEnumeratedItems(_ items: [VirtualFileItem], verifiedReappearances: Set<String> = []) throws {
        guard let db = syncDatabase, let vid = vaultId else { return }
        for item in items where verifiedReappearances.contains(item.id) {
            guard try canReadmitConfirmedRetirement(objectId: item.id, path: item.remotePath ?? "") else {
                throw SyncError.operationFailed("External reappearance lost its settled journal proof")
            }
        }
        try SyncEnumerationWriter(syncDatabase: db, vaultId: vid).upsertEnumeratedItems(items, verifiedReappearances: verifiedReappearances)
    }

    /// Finder policy/decorations changed without changing remote bytes or
    /// sync_items content. Publish only a scoped presentation update event.
    public func recordFinderPresentationChange(objectId: String) throws -> Bool {
        try recordFinderPresentationChanges(objectIds: [objectId]) > 0
    }

    /// Batch only the exact live item and its verified parent chain. These
    /// records advance the enumeration feed, not the sync generation or remote
    /// revision, and do not create or resurrect a missing/deleted row.
    public func recordFinderPresentationChanges(objectIds: Set<String>) throws -> Int {
        guard let db = syncDatabase, let vid = vaultId, !objectIds.isEmpty else { return 0 }
        return try withJournalCommit {
            try db.withTransaction {
                let handle = try db.getHandle()
                let now = Date().timeIntervalSince1970
                var count = 0
                for objectId in objectIds.sorted() {
                    let statement = try SQLiteStatement(db: handle, sql: """
                        INSERT INTO sync_change_log(vault_id, object_id, change_type, changed_at)
                        SELECT vault_id, object_id, 'updated', ? FROM sync_items
                        WHERE vault_id = ? AND object_id = ? AND sync_status NOT IN ('deleted','pendingDelete');
                        """)
                    statement.bindDouble(now, at: 1)
                    statement.bindText(vid, at: 2)
                    statement.bindText(objectId, at: 3)
                    guard statement.step() == SQLiteStatement.doneCode else {
                        throw SyncError.operationFailed("Cannot publish Finder presentation update")
                    }
                    count += Int(SQLiteConnection.changesCount(on: handle))
                }
                return count
            }
        }
    }

    // MARK: - REQ001-C.2.1.4 枚举 anchor feed（sync_change_log revision 消费，AD-106 R-1/R-2）

    /// 当前 change_log anchor 的 revision（v2:<MAX(revision)> 轴）。
    /// db 不可达/未配置 vault→nil（禁静默伪造 revision，T-11；系统视作无 anchor 合法兜底）。
    public func currentChangeLogRevision() -> Int64? {
        guard let db = syncDatabase, let vid = vaultId else { return nil }
        do {
            return try SyncChangeLogFeed(syncDatabase: db, vaultId: vid).currentRevision()
        } catch {
            Logger.shared.error(.sync, "C.2.1.4 currentChangeLogRevision read failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// enumerateChanges 数据源：revision>anchor 区间消费（普通 added/updated 折叠+容器归属）。
    /// anchor 解析失败（v1/垃圾）→抛 invalidAnchor（调用方映射 syncAnchorExpired，T-7）；
    /// 含删除窗口→抛 deletionIdentityUnavailable（同样全量恢复，禁止用当前同键身份反查旧删除）；
    /// db 不可达→抛 vaultUnconfigured（禁伪造，T-11）。feed 不加 useSyncV2Scheduling 门控（AD-106 R-2）。
    public func changeLogChanges(container: String, from anchorData: Data) throws -> SyncChangeLogFeed.ChangeBatch {
        guard let after = SyncChangeLogFeed.parseAnchor(anchorData) else { throw SyncChangeLogFeedError.invalidAnchor }
        guard let db = syncDatabase, let vid = vaultId else { throw SyncChangeLogFeedError.vaultUnconfigured }
        return try SyncChangeLogFeed(syncDatabase: db, vaultId: vid).changes(container: container, after: after)
    }

    private static func openSyncDatabase(for vaultId: String) -> SQLiteConnection? {
        let dbURL = CloudDrivePaths.vaultDirectory(for: vaultId).appendingPathComponent("sync_v2.db")
        do {
            let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
            try SyncDatabaseSchema.ensure(on: connection)
            return connection
        } catch {
            Logger.shared.error(.sync, "Cannot open sync_v2.db for vault \(vaultId): \(error.localizedDescription)")
            return nil
        }
    }

}
