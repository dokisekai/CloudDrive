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
import CloudDriveSupport


// A short File Provider session must make progress on already accepted writes
// before optional collection-wide reconciliation monopolizes the connection.
// Once work has started, bound the maintenance deferral by attempts or uptime;
// this is merely a fairness budget, never an operation identity/order rule.
struct AcceptedWorkReconciliationBudget {
    private var attempts = 0
    private var batchStarted: TimeInterval?
    mutating func didClaim(now: TimeInterval = ProcessInfo.processInfo.systemUptime) {
        if batchStarted == nil { batchStarted = now }
        attempts += 1
    }
    mutating func takeIfDue(now: TimeInterval = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard let batchStarted, attempts > 0,
              attempts >= 4 || now - batchStarted >= 3 else { return false }
        attempts = 0
        self.batchStarted = nil
        return true
    }
}

extension SyncService {
    /// Queue drain owns its consumer lease. Confirmed-byte cleanup is optional
    /// idle maintenance: enumerate outside commit.lock and take a separate,
    /// nonblocking exact-owner lease for each candidate. A bounded slice lets
    /// Finder acceptance and uploads advance between cleanups; every deletion
    /// retains the janitor's original durable receipt, revision and hash checks.
    func reclaimConfirmedSystemPayloads() -> Date? {
        guard activeVFS?.systemManagedLocalStorage == true, let db = syncDatabase, let vid = vaultId else { return nil }
        let root=CloudDrivePaths.vaultDirectory(for:vid)
        var candidates:[(key:String,url:URL,payload:Bool)]=[]
        for (pool,isPayload) in [("Payloads",true),("pending_uploads",false)] {
            let dir=root.appendingPathComponent(pool,isDirectory:true)
            guard let files=try? FileManager.default.contentsOfDirectory(at:dir,includingPropertiesForKeys:nil,options:[.skipsHiddenFiles]) else {continue}
            for url in files {candidates.append((pool+"/"+url.lastPathComponent,url,isPayload))}
        }
        candidates.sort{$0.key<$1.key}
        let remaining=candidates.filter{item in confirmedReclaimCursor.map{item.key>$0} ?? true}
        let started=Date()
        let janitor=PayloadJanitor(syncDatabase:db,vaultId:vid,legacyMetadataStore:metadataStore,createAcceptanceQueue:queue)
        for (index,item) in remaining.enumerated() {
            if index>=8 || Date().timeIntervalSince(started)>0.12 {
                return Date().addingTimeInterval(2)
            }
            if Task.isCancelled{return nil}
            do {
                try withCommitLease(nonBlocking:true) {
                    if item.payload { _ = try janitor.reclaimConfirmedPayloads(candidates:[item.url]) }
                    else { _ = try janitor.reclaimConfirmedStages(candidates:[item.url]) }
                }
            } catch {
                // Retry this candidate only when the journal is available.
                // An invalid ownership proof still never authorizes deletion.
                Logger.shared.warning(.sync,"Confirmed upload payload cleanup deferred: \(error.localizedDescription)")
                return Date().addingTimeInterval(5)
            }
            confirmedReclaimCursor=item.key
        }
        confirmedReclaimCursor=nil
        return nil
    }

    // MARK: - 队列消费执行
    
    public func processSyncQueue() {
        guard !UpgradeMaintenanceGate.isActive, automaticallyProcessesQueue else { return }
        guard getStorageClient() != nil else { return }
        processingLock.lock()
        guard !isProcessingQueue else {
            hasPendingQueueCheck = true
            processingLock.unlock()
            return
        }
        isProcessingQueue = true
        hasPendingQueueCheck = false
        scheduledRetry?.cancel()
        scheduledRetry = nil
        // DEF-029：代次 token 与标志位翻转、Task 注册同在 processingLock 临界区内完成，
        // 消除「置 isProcessingQueue → 解锁 → 注册 activeDrainTask」之间的窗口。
        // 快照值作为 drain 的持有者凭证传入，退出复位时校验。
        drainGeneration &+= 1
        let generation = drainGeneration
        let task = Task { [weak self] in
            guard let self else { return }
            await self.drainPendingOperations(generation: generation)
        }
        activeDrainTask = task
        processingLock.unlock()
    }

    /// 暂停同步队列消费（例如保险库被锁定或卸载时，优雅中断执行中的上传并防死循环）
    public func pauseSyncQueue() {
        processingLock.withLock {
            hasPendingQueueCheck = false
            scheduledRetry?.cancel()
            scheduledRetry = nil
            activeDrainTask?.cancel()
            activeDrainTask = nil
            isProcessingQueue = false
        }
    }

    /// 保险库解锁/重新挂载时调用：重置残留的在途租约、鉴权失败状态，并将元数据恢复为可上传状态后立即执行队列
    public func recoverQueueOnUnlock() {
        guard !UpgradeMaintenanceGate.isActive else { return }
        do { try withJournalCommit {} }
        catch {
            Logger.shared.error(.sync, "Cannot recover confirmed operations during unlock: \(error.localizedDescription)")
            return
        }
        queue.recoverFailedAndAbandonedOperations()
        let queuedItems = queue.getAllItems()
        for item in queuedItems {
            // A claimed operation may already have reached storage. Its original
            // metadata and lease stay untouched until receipt/content recovery.
            if item.startedAt != nil { continue }
            // DEF-225（标准·吞错族）：解锁恢复路径原两处 try? 静默吞错——
            // getMetadataPersistent / mutateMetadata 失败时该 item 的 error/uploading 状态无法
            // 回退为 pendingStatus，激活（recoverQueueOnUnlock）静默失效且无任何可见痕迹。
            // 改为 do/catch 留痕，保留原控制流：失败仅跳过该 item，不影响队列其余项与后续 processSyncQueue。
            let meta: FileMetadata?
            do {
                meta = try metadataStore.getMetadataPersistent(fileId: item.operation.fileId)
            } catch {
                Logger.shared.warning(.sync, "DEF-225 recoverQueueOnUnlock getMetadataPersistent failed; item skipped (status rollback unavailable) fileId=\(item.operation.fileId): \(error.localizedDescription)")
                continue
            }
            guard let meta else { continue }
            if meta.syncStatus == .error || meta.syncStatus == .uploading {
                do {
                    try metadataStore.mutateMetadata(fileId: item.operation.fileId) { m in
                        m.syncStatus = Self.pendingStatus(for: item.operation)
                    }
                } catch {
                    Logger.shared.warning(.sync, "DEF-225 recoverQueueOnUnlock mutateMetadata failed; status not rolled back (item may remain in error/uploading) fileId=\(item.operation.fileId): \(error.localizedDescription)")
                }
            }
        }
        processSyncQueue()
    }

    /// Await one drain for explicit synchronization and deterministic callers.
    public func processPendingOperations() async {
        guard !UpgradeMaintenanceGate.isActive else { return }
        guard getStorageClient() != nil else { return }
        // DEF-029（F2a）：注册原子化——标志位翻转、代次自增、Task 创建、activeDrainTask
        // 赋值全部收敛进单个 processingLock 临界区。原两段式锁（置 isProcessingQueue →
        // 解锁 → 再锁写 activeDrainTask）存在窗口：窗口内 pauseSyncQueue 可复位标志位却
        // cancel 不到尚未注册的 drain，随后另一路 processSyncQueue 见 false 启动新 drain，
        // 再被 L86 的 activeDrainTask 赋值覆写句柄 → 双 drain 并发执行 processQueueAsync。
        let task: Task<Void, Never>? = processingLock.withLock { () -> Task<Void, Never>? in
            guard !isProcessingQueue else {
                hasPendingQueueCheck = true
                return nil
            }
            isProcessingQueue = true
            hasPendingQueueCheck = false
            scheduledRetry?.cancel()
            scheduledRetry = nil
            drainGeneration &+= 1
            let generation = drainGeneration
            let task = Task { [weak self] in
                guard let self else { return }
                await self.drainPendingOperations(generation: generation)
            }
            activeDrainTask = task
            return task
        }
        guard let task else { return }
        await task.value
    }

    /// DEF-029（WALK-batch-7 F2）：持有者校验的 drain。
    ///
    /// 签名演变：原为 `func drainPendingOperations()`（无持有者凭证）；DEF-029 增加
    /// `generation` 参数，使每次 drain 携带注册时快照的代次 token。退出复位（取消退出 /
    /// 自然完成 / while 条件退出三处）仅在 `drainGeneration == generation`（仍为当前
    /// 持有者）时清 `isProcessingQueue`/`activeDrainTask`。若 pauseSyncQueue 取消本 drain
    /// 后新 drain 已注册（代次自增），本 drain 的复位即为 no-op，不覆写新 drain 状态——
    /// 闭合「旧 drain 退出无条件复位 → 清掉新 drain 状态 → 第三个 drain 并发」的竞态。
    /// 跨进程单消费者选举仍由 consumer.lock（flock）承担，本守卫只补同进程内 drain 间隙。
    private func drainPendingOperations(generation: UInt64) async {
        guard !UpgradeMaintenanceGate.isActive else {
            processingLock.withLock {
                if drainGeneration == generation {
                    isProcessingQueue = false
                    activeDrainTask = nil
                }
            }
            return
        }
        // REQ001-D.5.1（AD-87 R-4A legacy 兜底）：drain 启动墓碑对账——flag 无关双轨统一兜底
        //（flag=false 下 finalize confirm 瞬时失败的滞留墓碑清扫路径；幂等空转 T-D5-11/12 已证）。
        await reconcileStaleTombstones()
        // Full optional remote reconciliation runs after the accepted-write
        // consumer, with a bounded fairness promotion inside each consumer.
        // Exact receipt replay, tombstone proof and residual cleanup stay ahead
        // of mutation dispatch; reconciliation is not a prerequisite to claim.
        // 自动、节流、备份优先地自愈可证明安全的三库漂移，并主动刷新访达。
        autoHealConsistencyIfNeeded()
        // DEF-144（R-7 收口·D.2.1 双轨窗口）：drain 启动 legacy 残留对账——flag 无关双轨统一兜底
        //（与上方 reconcileStaleTombstones 同一 AD-87 R-4A 理由）。幂等清理 WAL phase='succeeded'
        // 行对应的 legacy sync_queue 残留行，消除崩溃落 recordWALSuccess 两步之间→flag 回切 false
        // 后 legacy 重复上传 412 误 fork 冲突噪音。纯双 db 本地操作零网络依赖，shared singleton 空转。
        reconcileLegacyCounterpartResiduals()
        while !Task.isCancelled && !UpgradeMaintenanceGate.isActive {
            // DEF-149：断网守卫——网络离线时不调用任一通道（不 claim→不烧 retry_count），
            // 直接安排短退避后重试。复网回调（onStatusChanged→processSyncQueue）即时唤醒，
            // 故此退避仅作兜底周期。双通道 parity：单派发点统一守卫，WAL 与 legacy 均不燃尽 retry_count。
            // 修前缺陷：断网时 drain 仍调用通道→claim→网络错→recordWALFailure(retry_count+1)→
            // 指数退避 min(300,2^n) 和≈766s→rc≥10→isPermanentError→phase='failed' 终态不可救。
            var retryAt: Date?
            if !networkMonitor.isOnline {
                retryAt = Date().addingTimeInterval(Self.offlineDrainRetryInterval)
            } else {
                // REQ001-D.2.1（AD-34 R-2）：双轨门控分流——flag=true 走 WAL 消费循环，false 走 legacy。
                retryAt = await (useSyncV2Scheduling ? processWALQueueAsync() : processQueueAsync())
                if !Task.isCancelled, !UpgradeMaintenanceGate.isActive, let resolutionRetry = await flushProviderDeletionErrorResolutions() {
                    retryAt = min(retryAt ?? resolutionRetry, resolutionRetry)
                }
                if !Task.isCancelled, !UpgradeMaintenanceGate.isActive { await reconcileRemoteDirectory() }
            }
            let rerun = processingLock.withLock { () -> Bool in
                if Task.isCancelled || UpgradeMaintenanceGate.isActive {
                    // DEF-029：取消退出——仅当前持有者可复位。pauseSyncQueue 或后继注册可能已
                    // 推进 drainGeneration，此时新 drain 已接管槽位，本 drain 不得清其状态。
                    if drainGeneration == generation {
                        isProcessingQueue = false
                        activeDrainTask = nil
                    }
                    return false
                }
                if hasPendingQueueCheck {
                    hasPendingQueueCheck = false
                    return true
                }
                // Install the retry and release ownership atomically. A newer
                // drain cannot cancel this timer before we have installed it.
                if automaticallyProcessesQueue, let retryAt { scheduleRetryLocked(at: retryAt) }
                // DEF-029：自然完成——本 drain 在整个循环周期内持有 isProcessingQueue==true
                // （阻塞并发注册），故仍为当前持有者；除非 pauseSyncQueue 在取消传播前抢先复位
                // （此时 Task.isCancelled 尚未可见，落入本分支），代次校验兜底该窗口。
                if drainGeneration == generation {
                    isProcessingQueue = false
                    activeDrainTask = nil
                }
                return false
            }
            if !rerun { return }
        }
        // DEF-029：while 条件退出（Task.isCancelled 于循环顶观测到）。同持有者校验——
        // await 期间可能有新 drain 注册，不得无条件覆写其状态。
        processingLock.withLock {
            if drainGeneration == generation {
                isProcessingQueue = false
                activeDrainTask = nil
            }
        }
    }

    /// DEF-149：断网 drain 退避间隔（秒）。断网时 drain 不调用任一通道（不 claim→不烧 retry_count），
    /// 安排此间隔后重试兜底；复网回调（onStatusChanged→processSyncQueue）即时唤醒，故此值仅作兜底周期。
    /// 计算属性形态——extension 禁 stored property 纪律（对齐 remoteReconciliationThrottleSeconds 先例）。
    static var offlineDrainRetryInterval: TimeInterval { 30 }

    /// Called only while holding processingLock.
    private func scheduleRetryLocked(at date: Date) {
        let delay = max(0.05, date.timeIntervalSinceNow)
        scheduledRetry?.cancel()
        scheduledRetry = Task { [weak self] in
            do { try await Task.sleep(nanoseconds: UInt64(min(delay, 300) * 1_000_000_000)) }
            catch { return }
            guard !Task.isCancelled else { return }
            self?.processSyncQueue()
        }
    }

    /// An exclusive OS lease elects one consumer for this vault. Work is read
    /// afresh after every completion, so operations added during an upload drain.

    // MARK: - REQ001-F.2.1 限流退避状态查询 facade（AD-75 方案 A / R-1 全局聚合 / R-3 不扩 Contracts）

    /// 查询本 vault 最早的退避重试时间（phase='committed' AND next_retry_at>now 的 MIN）。
    /// 返回 nil = 无退避任务（空闲态）；返回非 nil = 退避中，App 层据此展示限流横幅+倒计时。
    ///
    /// 双路径（AD-34 R-2 flag 门控，对称 drainPendingOperations L93 分流）：
    /// - useSyncV2Scheduling=true  → SyncOperationsWALQueue.nextRetryDateWAL(now:)（public，WALQueue L296）
    /// - useSyncV2Scheduling=false → legacy OfflineSyncQueue.nextRetryDate()（internal，Queries L75，硬编码 Date()）
    ///
    /// 只读查询零 schema 改零状态机改；返回绝对时间点，App 层自算 Date().distance(to:) 倒计时（R-3 不扩 DTO）。
    /// vault-scoped 实例（syncDatabase != nil 且 WAL 路径 / queue 非 nil）执行查询；
    /// shared singleton（vaultId==nil）返回 nil 不抛错（同 commitGeneration/commitDelete 先例）。
    public func nextRetryDate(now: Date = Date()) throws -> Date? {
        if useSyncV2Scheduling {
            guard let db = syncDatabase, let vid = vaultId else { return nil }
            return try SyncOperationsWALQueue(syncDatabase: db, vaultId: vid, legacyQueue: queue).nextRetryDateWAL(now: now)
        } else {
            // legacy path：nextRetryDate() 硬编码 Date()（Queries L82），不接受 now 参数；
            // 对于"查询下一个绝对重试时间点"语义，调用时取当前时刻是正确的（返回值是绝对时间，App 层再与 Date() 比较算倒计时）。
            // 不改 Queries 源码（禁碰区），接受 now 参数不传递的微小语义偏差（测试 T-3 覆盖 parity）。
            return try queue.nextRetryDate()
        }
    }

    /// REQ001-F.2.1 R-5「立即重试」按钮入口：清零本 vault 退避（phase='committed' 行 next_retry_at=NULL）
    /// 并唤醒调度。双路径对称网络恢复 handler（SyncService.swift L97-112）：
    /// - useSyncV2Scheduling=true  → retryTransientWAL()（清 WAL committed 行退避）
    /// - useSyncV2Scheduling=false → retryTransientOperations()（清 legacy sync_queue 行退避）
    /// 随后调 processSyncQueue() 唤醒 drain 循环重选被清零的行。
    /// 仅限流态调用（掉线态 isBaiduOffline=true 时横幅不显示，按钮不可达——AD-75 R-5 errno=-6 禁用语义由横幅显隐兜底）。
    public func retryNow() {
        if useSyncV2Scheduling, let db = syncDatabase, let vid = vaultId {
            do {
                try SyncOperationsWALQueue(syncDatabase: db, vaultId: vid, legacyQueue: queue).retryTransientWAL()
            } catch {
                Logger.shared.error(.sync, "Cannot reset WAL backoff for retry-now: \(error.localizedDescription)")
            }
        } else {
            queue.retryTransientOperations()
        }
        processSyncQueue()
    }
}
