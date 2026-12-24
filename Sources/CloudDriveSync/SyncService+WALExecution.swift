//
//  SyncService+WALExecution.swift
//  CloudDriveSync
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-D.2.1「WAL 通道执行器与消费循环」。
//    - mapOperation：operation_type 字符串 → SyncOperation（R-6 据 configuredVFS.isEncrypted 分流）。
//    - processWALItem：复用 Execution processQueueItem 网络执行 + R-9 Payload fileExists 守卫。
//    - processWALQueueAsync：消费循环（范式复刻 Replay L17-105：lease→reset→claim→execute→record）。
//
//  范围锁：复用 Execution 既有 isConflict/isPermanentError/isAuthError/isLockError 静态方法 + processQueueItem；
//  不改 legacy Replay processQueueAsync 本体；不碰 C.4.2 autoFork 区（412→blocked，fork 留 C.4.2/DEF-115）。
//

import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveSystem

/// HEAD has already proved the remote mutation succeeded. Any later local error
/// must leave the row sending (or retain its receipt), never authorize another PUT.
private struct ConfirmedWALRecoveryError: Error, LocalizedError {
    let underlying: Error
    var errorDescription: String? { underlying.localizedDescription }
}

extension SyncService {
    private func storageCircuitKey(vaultId: String) -> String {
        guard let identity = getStorageClient()?.retryIdentity else { return "vault:" + vaultId }
        return "source:" + SHA256.hash(data:Data(identity.utf8)).map { String(format:"%02x",$0) }.joined()
    }


    /// A historical encrypted row may have lost its accepted parent due to
    /// sync_items FK normalization. Recover only from its exact legacy mirror
    /// or an independently matching encrypted root target; never infer root.
    func acceptedWALUploadParent(_ item: WALQueueItem) throws -> String {
        if let parent = item.parentId, !parent.isEmpty { return parent }
        guard let vfs = contextLock.withLock({ configuredVFS }), vfs.isEncrypted else { return "ROOT" }
        if let legacyID = try queue.legacyItemId(forWALOperation: item.operationId),
           let exact = try queue.itemsForFilesPersistent(fileIds: [item.objectId], excludeId: "").first(where: { $0.id == legacyID }),
           exact.sourceStableId == item.sourceStableId || (exact.sourceStableId == nil && item.sourceStableId == nil),
           let parent = exact.operation.parentId {
            if let name = item.acceptedName ?? (item.currentGeneration == item.generation ? item.name : nil),
               let target = try vfs.recoveryUploadTarget(name: name, parentId: parent), target != item.targetPath {
                throw SyncError.operationFailed("Accepted WAL parent and target disagree")
            }
            return parent
        }
        if let name = item.acceptedName ?? (item.currentGeneration == item.generation ? item.name : nil),
           let rootTarget = try vfs.recoveryUploadTarget(name: name, parentId: "ROOT"), rootTarget == item.targetPath { return "ROOT" }
        // Test/non-rekeying vaults with no identity proof must not guess a
        // historical nested destination. Unknown production rows stay retained.
        throw SyncError.operationFailed("Historical WAL encrypted parent is unverified; original payload retained")
    }

    // MARK: - operation_type → SyncOperation 映射（R-6）

    /// R-6：按 `configuredVFS.isEncrypted` 分流——加密 vault 'createFile'→.encryptedUpload，非加密→.upload。
    /// 加密是 vault 上下文属性非 operation 维度（Committer L61 注释「D.1.3 透传，不合成加密路径」印证）。
    /// WAL operation_type 字符串集合（'createFile'/'modifyContent'/'createDir'/'move'/'delete'）不含加密特化变体。
    func mapOperation(_ item: WALQueueItem) throws -> SyncOperation {
        let vfs = contextLock.withLock { configuredVFS }
        let isEncrypted = vfs?.isEncrypted ?? false
        // 加密 vault 的 operationVault 取 SyncService.vaultId（processWALQueueAsync 入口已 guard 非 nil），
        // 退回 item.vaultId（WAL 行自带，非空）。非加密 operation 不使用 operationVault。
        let operationVault = vaultId ?? item.vaultId
        let parentId = item.parentId ?? "ROOT"
        let localPath = item.payloadPath ?? ""
        switch item.operationType {
        case "createFile", "modifyContent":
            let accepted = try acceptedUploadSnapshot(for: item)
            if isEncrypted {
                return .encryptedUpload(fileId: item.objectId, fileName: accepted.name,
                                        parentId: accepted.parentId, localPath: localPath, vaultId: operationVault)
            } else {
                return .upload(fileId: item.objectId, localPath: localPath, remotePath: item.targetPath)
            }
        case "createDir":
            if isEncrypted {
                let actualParent: String
                if item.parentId != nil { actualParent = parentId }
                else if let legacyID = try queue.legacyItemId(forWALOperation: item.operationId),
                        let exact = try queue.itemsForFilesPersistent(fileIds: [item.objectId], excludeId: "").first(where: { $0.id == legacyID }),
                        let provenParent = exact.operation.parentId, exact.operation.remotePath == item.targetPath { actualParent = provenParent }
                else if let root = try vfs?.encryptedDirectoryContentPath(directoryId: "ROOT"),
                        item.targetPath.hasPrefix(root + "/"), !item.targetPath.dropFirst(root.count + 1).contains("/") { actualParent = "ROOT" }
                else { throw SyncError.operationFailed("Historical WAL directory parent is unverified") }
                return .encryptedCreateDirectory(directoryId: item.objectId, name: item.name,
                                                 parentId: actualParent, remotePath: item.targetPath, vaultId: operationVault)
            } else {
                return .createDirectory(directoryId: item.objectId, name: item.name,
                                        parentId: parentId, remotePath: item.targetPath)
            }
        case "delete":
            if isEncrypted {
                return .deleteItem(fileId: item.objectId, remotePath: item.targetPath,
                                   isDirectory: item.isDirectory, directoryId: item.isDirectory ? item.objectId : nil,
                                   vaultId: operationVault)
            } else {
                return .delete(fileId: item.objectId, remotePath: item.targetPath)
            }
        case "move":
            return .move(itemId: item.objectId,
                         sourceRemotePath: item.sourcePath ?? "", targetRemotePath: item.targetPath)
        default:
            throw SyncError.operationFailed("Unknown WAL operation_type: \(item.operationType)")
        }
    }

    // MARK: - WAL 单项执行（processWALItem，复用 Execution + R-9 守卫）

    /// R-9：领取后 `guard fileManager.fileExists(payload_path)` 守卫（cache_leases 属 D.3.x，不实现）。
    /// Payload 缺失 → 抛 SyncError.operationFailed（非 permanent/conflict/auth，走 recordWALFailure 退避）。
    /// 成功 → 复用 processQueueItem（Execution L111）网络执行，返回 QueueResult（etag/remotePath/replacement）。
    func processWALItem(_ item: WALQueueItem, namespaceAdmission: (any SyncNamespaceAdmission)? = nil) async throws -> QueueResult {
        let operation = try mapOperation(item)
        // R-9 Payload fileExists 守卫（仅 upload 类操作需要 Payload；createDir/delete/move 不需要）。
        switch operation {
        case .upload, .encryptedUpload:
            guard let payloadPath = item.payloadPath, !payloadPath.isEmpty,
                  fileManager.fileExists(atPath: payloadPath) else {
                throw SyncError.operationFailed("Pending WAL upload payload is missing")
            }
        default:
            break
        }
        // expectedETag 取 WAL.expected_base_etag（C.4.2 合成产物，D.1.3 透传）作 If-Match 头。
        let syncItem = SyncQueueItem(
            id: item.operationId,
            operation: operation,
            createdAt: item.createdAt,
            retryCount: item.retryCount,
            lastError: item.lastErrorMessage,
            expectedETag: item.expectedBaseETag,
            vaultId: item.vaultId,
            sourceStableId: item.sourceStableId
        )
        if let result = try await executeAcceptedDirectoryDeletionIfPresent(syncItem, namespaceAdmission: namespaceAdmission) { return result }
        if Self.isDeletionOperation(operation) {
            let legacyId = try queue.legacyItemId(forWALOperation: item.operationId)
            let legacyRows = try queue.allItemsPersistent()
            let mirror = legacyRows.first { $0.id == legacyId }
            let unlinkedPeer = legacyId == nil && legacyRows.contains { Self.isDeletionOperation($0.operation) && $0.operation.fileId == item.objectId }
            let mirrorAttempted = mirror.map { $0.startedAt != nil || $0.retryCount > 0 || $0.lastError?.contains("delete-proof-required") == true } ?? false
            if historicalDeletionNeedsProof(syncItem, directory: item.isDirectory) || item.lastErrorCode == "delete-proof-required" || mirrorAttempted || unlinkedPeer {
                try await resumeShortenedDeletionIfJournaled(syncItem)
                guard let result = try await proveDeletionAbsent(syncItem, directory: item.isDirectory, legacyItemId: legacyId) else {
                    throw StorageError.indeterminateMutation("Historical delete requires exact absence verification")
                }
                return result
            }
        }
        return try await processQueueItem(syncItem, namespaceAdmission: namespaceAdmission)
    }

    // MARK: - WAL 消费循环（processWALQueueAsync，范式复刻 Replay L17-105）

    /// 双轨门控 flag=true 时由 drainPendingOperations 分流调用。
    /// 范式复刻 processQueueAsync：acquireConsumerLease（R-8 同锁）→ resetAbandonedWAL（R-5）
    /// → while { nextReadyWAL → claimWAL(CAS) → processWALItem → recordWALSuccess/recordWALFailure }。
    /// flag=false 时不被调用（drainPendingOperations 走 legacy processQueueAsync），WAL 行堆积不触发。
    func processWALQueueAsync() async -> Date? {
        guard !UpgradeMaintenanceGate.isActive else { return nil }
        guard let db = syncDatabase, let vid = vaultId else { return nil }
        let walQueue = SyncOperationsWALQueue(syncDatabase: db, vaultId: vid, legacyQueue: queue)

        // REQ001-D.6.1.2（DEF-151 / AD-86 R-4① + D-1）：drain 前惰性兜底重评估。
        // D-1 插入点=acquireConsumerLease 之前——SyncFileLease flock 非重入（同进程二次
        // LOCK_EX|LOCK_NB 必 EWOULDBLOCK，SyncFileStore.swift:52-68 亲验），插在其后=兜底永久 defer 失效。
        // 冷启动 catch-up（lastReevaluatedAt==nil：事件先于 SyncService 实例到达）+
        // 漏事件兜底（lastIgnoreRulesChangedAt>lastReevaluatedAt）。matcher 未注入时跳过（guard 空转无副作用）。
        let needsReevaluation: Bool
        if let reevaluated = lastReevaluatedAt {
            needsReevaluation = lastIgnoreRulesChangedAt.map { $0 > reevaluated } ?? false
        } else {
            needsReevaluation = true
        }
        if needsReevaluation, ignoreRuleMatcher != nil {
            reevaluateIgnoreRules(scope: vid)
        }

        let lease: SyncFileLease
        do {
            guard let acquired = try walQueue.acquireConsumerLease() else {
                return Date().addingTimeInterval(2)
            }
            lease = acquired
        } catch {
            Logger.shared.error(.sync, "Cannot acquire WAL queue lease: \(error.localizedDescription)")
            return Date().addingTimeInterval(10)
        }
        defer { lease.release() }
        let sleepAssertion = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .userInitiated],
            reason: "CloudDrive WAL Sync in Progress"
        )
        defer { ProcessInfo.processInfo.endActivity(sleepAssertion) }

        // 已确认远端操作的 completion receipt 必须先于 abandoned-WAL 网络核对重放；
        // 否则本地换键失败会被 HEAD 补交提前销账，永久丢失身份迁移。
        do { try withJournalCommit {} }
        catch {
            Logger.shared.error(.sync, "Cannot replay confirmed WAL completion receipts: \(error.localizedDescription)")
            return Date().addingTimeInterval(10)
        }

        // REQ001-D.4.1 / G-C.3 第二环：崩溃恢复在途核对（HEAD/meta probe）逐行裁决。
        // An overall recovery failure is not evidence that every remote mutation
        // missed. Leave sending rows intact and retry verification; never blind-reset
        // a HEAD-confirmed upload into another conditional PUT.
        let awaitingUploadProofInitially: Bool
        do { awaitingUploadProofInitially = try await recoverAbandonedWALWithRemoteVerification(walQueue: walQueue) }
        catch {
            Logger.shared.error(.sync, "WAL crash recovery remote verification failed; sending rows retained: \(error.localizedDescription)")
            return Date().addingTimeInterval(10)
        }
        var awaitingUploadProof = awaitingUploadProofInitially
        await recoverFileDeleteRevisionConflicts()

        // REQ001-D.5.1（AD-77 R-4A flag=true 接入点）：对账消费滞留墓碑（remote_confirmed=0）。
        // lease 内单消费者互斥下安全；位于 D.4.1 恢复块之后、while 循环之前。
        // flag=false legacy 兜底由 JournalRecovery finalize 链承担（R-4A 既定，本任务不重复接线——见 impl-notes）。
        await reconcileStaleTombstones()
        // Optional full reconciliation is deferred until accepted work starts;
        // exact WAL recovery and stale-delete proof above remain unchanged.
        // 自动、节流、备份优先地自愈可证明安全的三库漂移，并主动刷新访达。
        autoHealConsistencyIfNeeded()
        // REQ001-D.5.2（AD-89 R-a①）：墓碑最小集物理清理 pass——confirmed+过期（零窗口）墓碑与
        // sync_items 'deleted' 行归档，payload 引用计数归零物理删除。单行最小接线（合并序归 chief）。
        // 幂等空转、无网络依赖；位于 reconcile 之后、while 循环之前（启动序列次序=对账先于清理）。
        archiveConfirmedTombstones()
        // DEF-171+176：滞留镜像行对账 + dormant DeletedPayloads 备份 sweep（fail-open 包裹 try?，
        // 不阻塞 WAL 消费循环；位于 archive 之后、PayloadJanitor 之前）。两 sweep 幂等无交互：
        // reconcileStrandedMirrorRows 清 legacy sync_metadata orphan 行；sweepDormantDeletedPayloadBackups
        // 清磁盘 dormant 备份残留（AD-89 R-b 撤销恢复窗口通道后零生产引用）。
        try? reconcileStrandedMirrorRows()
        try? sweepDormantDeletedPayloadBackups()

        // REQ001-D.4.2（AD-90 R-b①）：孤儿 payload 清扫（>2h 无主，spec §5 第 2 条）。
        // lease+sleepAssertion 持有期、while 消费循环前单轮执行；flag=false 本函数不可达=现网零行为变更。
        // 执行序：archive（墓碑归档+引用计数清理）先于 janitor（无主孤儿兜底清扫），两 pass 幂等无交互。
        // fail-closed：任何抛错仅记日志不阻塞 WAL 消费（sweep 内部三段铁律见 PayloadJanitor 头注）。
        do {
            try withCommitLease {
                let janitor = PayloadJanitor(
                    syncDatabase: db, vaultId: vid, legacyMetadataStore: metadataStore,
                    createAcceptanceQueue: queue, systemFirst: activeVFS?.systemManagedLocalStorage == true)
                _ = try janitor.sweepOrphanPayloads()
            }
        } catch {
            Logger.shared.error(.sync, "Payload janitor sweep failed (WAL consumption continues): \(error.localizedDescription)")
        }

        let circuitKey = storageCircuitKey(vaultId: vid)
        var namespaceDeferred = Set<String>()
        var reconciliationBudget = AcceptedWorkReconciliationBudget()
        while !Task.isCancelled && !UpgradeMaintenanceGate.isActive {
            if reconciliationBudget.takeIfDue() {
                await reconcileRemoteDirectory()
                if Task.isCancelled { return nil }
            }
            if !StorageCircuitBreaker.shared.allowRequest(for: circuitKey) {
                let openUntil = StorageCircuitBreaker.shared.snapshot(for: circuitKey).openUntil
                    ?? Date().addingTimeInterval(30)
                Logger.shared.warning(.sync, "⚡ WAL circuit breaker open for \(circuitKey); deferring drain until \(openUntil)")
                return openUntil
            }
            let item: WALQueueItem
            let namespaceAdmission: (any SyncNamespaceAdmission)?
            do {
                guard let selected = try walQueue.nextReadyWAL(excluding: namespaceDeferred) else {
                    await recoverFileDeleteRevisionConflicts()
                    if !namespaceDeferred.isEmpty { return Date().addingTimeInterval(2) }
                    let cleanupRetry=reclaimConfirmedSystemPayloads()
                    // nextRetryDateWAL() already takes the minimum of ordinary
                    // and sending-upload proof wakeups; never let a later
                    // unrelated retry suppress the 30-second recovery fallback.
                    let retryDate=try walQueue.nextRetryDateWAL()
                    return [retryDate,cleanupRetry,awaitingUploadProof ? Date().addingTimeInterval(30) : nil].compactMap{$0}.min()
                }
                let admitted: (any SyncNamespaceAdmission)?
                do {
                    let operation = try mapOperation(selected)
                    let pending = SyncQueueItem(id: selected.operationId, operation: operation, createdAt: selected.createdAt,
                        retryCount: selected.retryCount, lastError: selected.lastErrorMessage, expectedETag: selected.expectedBaseETag,
                        vaultId: selected.vaultId, sourceStableId: selected.sourceStableId)
                    admitted = try queuedNamespaceAdmission(pending)
                } catch {
                    Logger.shared.warning(.sync, "Namespace admission deferred WAL operation \(selected.operationId): \(error.localizedDescription)")
                    namespaceDeferred.insert(selected.operationId)
                    if namespaceDeferred.count >= 128 { return Date().addingTimeInterval(2) }
                    continue
                }
                do {
                    guard let claimed = try walQueue.claimWAL(operationId: selected.operationId, expected: selected) else { admitted?.release(); continue }
                    reconciliationBudget.didClaim()
                    item = claimed
                    namespaceAdmission = admitted
                } catch { admitted?.release(); throw error }
            } catch {
                Logger.shared.error(.sync, "Cannot read WAL journal: \(error.localizedDescription)")
                return Date().addingTimeInterval(10)
            }
            defer { namespaceAdmission?.release() }
            var legacyItemId: String?
            var auditPhase = "prepare"
            let walOpStart = CFAbsoluteTimeGetCurrent()
            let walSignpost = PerformanceSignposts.beginInterval(PerformanceSignposts.sync, name: "processWALItem")
            defer {
                PerformanceSignposts.endInterval(PerformanceSignposts.sync, name: "processWALItem", walSignpost)
            }
            do {
                // Resolve the independently-generated legacy row before remote success.
                // The durable operationId↔legacyItemId link is exact; a missing link
                // means pure-WAL work and never authorizes heuristic queue deletion.
                legacyItemId = try queue.legacyItemId(forWALOperation: item.operationId)
                let operation = try mapOperation(item)
                let metadataBeforeExecution: FileMetadata?
                switch operation {
                case .upload, .encryptedUpload:
                    let accepted = try acceptedUploadSnapshot(for: item)
                    metadataBeforeExecution = acceptedMetadataFallback(for: operation, snapshot: accepted)
                default:
                    metadataBeforeExecution = try acceptedMetadataFallback(
                        fileId: item.objectId, sourceStableId: item.sourceStableId)
                }
                let accepted = try? acceptedUploadSnapshot(for: item)
                let syncItem = SyncQueueItem(id: item.operationId, operation: operation,
                                             createdAt: item.createdAt, retryCount: item.retryCount,
                                             expectedETag: item.expectedBaseETag, vaultId: item.vaultId,
                                             sourceStableId: item.sourceStableId,
                                             acceptedSize: accepted?.size,
                                             acceptedModifiedAt: accepted?.modifiedAt)
                let sourceStableId = item.sourceStableId
                auditPhase = "execute"
                let result = try await processWALItem(item, namespaceAdmission: namespaceAdmission)
                let walDoneMs = Int((CFAbsoluteTimeGetCurrent() - walOpStart) * 1000)
                StorageCircuitBreaker.shared.recordSuccess(for: circuitKey)
                let completion = SyncWALCompletion(operationId: item.operationId, objectId: item.objectId,
                                                   generationId: item.generation, operationType: item.operationType)
                do {
                    _ = try withJournalCommit {
                        try commitCompletedOperation(syncItem, result: result,
                                                     metadataFallback: metadataBeforeExecution, wal: completion,
                                                     legacyItemId: legacyItemId, sourceStableId: sourceStableId)
                    }
                    result.liveTransfer?.finish(succeeded: true)
                    OperationAuditLog.record(
                        op: Self.auditOp(for: item.operationType),
                        file: item.name,
                        path: item.parentId ?? "ROOT",
                        crypto: item.targetPath.contains(".c9r") ? (item.targetPath.contains(".c9s") ? "ENCRYPTED(.c9s)" : "ENCRYPTED") : "-",
                        result: .ok,
                        remote: item.targetPath,
                        detail: "source=wal opId=\(item.operationId) size=\(item.payloadSize) retry=\(item.retryCount)",
                        traceId: item.traceId,
                        vaultId: item.vaultId,
                        durationMs: walDoneMs
                    )
                } catch {
                    // A confirmed remote operation is never sent again merely
                    // because its receipt or local identity commit needs recovery.
                    Logger.shared.error(.sync, "WAL remote operation confirmed; local commit recovery pending: \(error.localizedDescription)")
                    return Date().addingTimeInterval(10)
                }
            } catch {
                // A durable remote receipt is local recovery work. Never classify a
                // failed VFS/identity/queue commit as a transient network failure.
                do {
                    let hasDurableCompletion = try queue.hasCommitEntry(id: "completion:" + item.operationId)
                    if hasVolatileCompletion(operationId: item.operationId) || hasDurableCompletion {
                        Logger.shared.error(.sync, "WAL remote operation confirmed; local commit recovery pending: \(error.localizedDescription)")
                        return Date().addingTimeInterval(10)
                    }
                } catch { return Date().addingTimeInterval(10) }
                let attemptFailure = uploadAttemptFailure(error)
                let failureError = attemptFailure?.underlying ?? error
                let isDeletionWAL = item.operationType == "delete" || item.operationType == "deleteItem"
                let deletionProof: Bool
                if isDeletionWAL {
                    let operation = try? mapOperation(item)
                    deletionProof = item.lastErrorCode == "delete-proof-required" || item.retryCount > 0 && item.isDirectory ||
                        (operation.map { deletionFailureNeedsProof($0, error: failureError, directory: item.isDirectory) } ?? true)
                } else { deletionProof = false }
                let requiresProof = attemptFailure?.requiresProof == true
                if requiresProof || deletionProof { awaitingUploadProof = true }
                let conflict = Self.isConflict(failureError)
                let isLock = Self.isLockError(failureError)
                let isAuth = Self.isAuthError(failureError) || isLock
                let isPermanent = !isLock && Self.isPermanentError(failureError, retryCount: item.retryCount)
                // 双轨 parity：删除意图永不丢失——与 legacy Replay 失败分支同语义，
                // 非鉴权/锁的删除失败（含 permanent/conflict 分类）落入有界退避重试
                // （phase='committed' + next_retry_at），不落 phase='failed' 死信挂起。
                let blockedDeleteConflict: Bool
                if isDeletionWAL, !deletionProof, conflict,
                   !item.isDirectory, Self.shortenedFileWrapper(item.targetPath) == nil,
                   let operation = try? mapOperation(item) {
                    let syncItem = SyncQueueItem(id: item.operationId, operation: operation,
                        createdAt: item.createdAt, expectedETag: item.expectedBaseETag,
                        vaultId: item.vaultId, sourceStableId: item.sourceStableId)
                    blockedDeleteConflict = (try? acceptedFileDeletion(item: syncItem)) != nil
                } else { blockedDeleteConflict = false }
                let effectiveConflict = blockedDeleteConflict || (!isDeletionWAL && conflict)
                let moveProofPending = failureError is FileMoveRevisionPendingError || failureError is DirectoryCreateRevisionPendingError
                let effectivePermanent = (isDeletionWAL || moveProofPending) ? false : isPermanent
                var failureTargetId: String?
                var failureHasExternalSuccessor = false
                do {
                    let target = try resolveOperationFailureTarget(
                        fileId: item.objectId, sourceStableId: item.sourceStableId,
                        legacyItemId: legacyItemId)
                    failureTargetId = target.fileId
                    failureHasExternalSuccessor = target.hasSuccessor
                } catch {
                    // The exact WAL row can still be failed safely. Without proof
                    // of object ownership every path-keyed mirror stays untouched.
                    Logger.shared.error(.sync, "Cannot resolve failed WAL item identity: \(error.localizedDescription)")
                }
                let walElapsedMs = Int((CFAbsoluteTimeGetCurrent() - walOpStart) * 1000)
                let auditFailure = StorageAuditFailure(failureError)
                OperationAuditLog.record(
                    op: Self.auditOp(for: item.operationType),
                    file: item.name,
                    path: item.parentId ?? "ROOT",
                    crypto: item.targetPath.contains(".c9r") ? (item.targetPath.contains(".c9s") ? "ENCRYPTED(.c9s)" : "ENCRYPTED") : "-",
                    result: conflict ? .conflict : .fail,
                    remote: item.targetPath,
                    detail: "source=wal opId=\(item.operationId) retry=\(item.retryCount) phase=\(auditPhase) reason=\(auditFailure.reason)",
                    traceId: item.traceId,
                    vaultId: item.vaultId,
                    httpStatus: auditFailure.status,
                    durationMs: walElapsedMs
                )
                if !effectiveConflict && !effectivePermanent && !deletionProof && !moveProofPending {
                    StorageCircuitBreaker.shared.recordFailure(
                        for: circuitKey,
                        errorSummary: failureError.localizedDescription
                    )
                }
                var didUpdateItemState = false
                do {
                    didUpdateItemState = try walQueue.recordWALFailure(
                        operationId: item.operationId,
                        errorMessage: failureError.localizedDescription,
                        conflict: effectiveConflict, isAuth: isAuth, isPermanent: effectivePermanent,
                        retryCount: item.retryCount,
                        targetObjectId: failureTargetId,
                        hasExternalSuccessor: failureHasExternalSuccessor,
                        updateItemState: failureTargetId != nil,
                        proofRequired: requiresProof,
                        deletionProofRequired: deletionProof,
                        durationMs: walElapsedMs,
                        retryDelayOverride: moveProofPending ? 300 : (deletionProof ? deletionProofDelay(for: failureError, operationId: item.operationId) : max(getStorageClient()?.retryAfter(for: failureError) ?? 0, StorageCircuitBreaker.retryDelay(attempt: item.retryCount)))
                    )
                    if blockedDeleteConflict, let legacyItemId {
                        try queue.recordFailure(id: legacyItemId, message: failureError.localizedDescription,
                                                conflict: true, nextAttemptAt: nil)
                    }
                    if didUpdateItemState, let failureTargetId {
                        try metadataStore.mutateMetadata(fileId: failureTargetId) { metadata in
                            metadata.syncStatus = isDeletionWAL ? .pendingDelete : (effectiveConflict ? .conflict
                                : ((effectivePermanent || (isAuth && !isLock)) ? .error : (item.operationType == "move" ? .pendingMove : .pendingUpload)))
                        }
                    }
                } catch {
                    Logger.shared.error(.sync, "Cannot persist failed WAL state: \(error.localizedDescription)")
                }
                // DEF-208（AD-187）：createFile 412 → 异步分叉副本登记（sync-spec §4.2 步骤 3 create 变体）。
                // Only the failed generation's current object may fork. A newer
                // generation/move or an unprovable reused source key suppresses all
                // object-level metadata and fork writes while retaining the exact WAL failure.
                if conflict && item.operationType == "createFile",
                   didUpdateItemState, let failureTargetId {
                    do {
                        let currentTargetPath = (try? metadataStore.getMetadataPersistent(fileId: failureTargetId))?.remotePath
                            ?? item.targetPath
                        _ = try withJournalCommit {
                            guard let vfs = self.activeVFS else {
                                throw SyncError.operationFailed("Create fork is waiting for its vault")
                            }
                            return try conflictResolver.forkForAsyncCreate(
                                originalOperationId: item.operationId,
                                originalObjectId: item.objectId,
                                currentObjectId: failureTargetId,
                                originalGenerationId: item.generation,
                                payloadPath: item.payloadPath ?? "",
                                originalTargetPath: currentTargetPath,
                                payloadSize: item.contentSize,
                                acceptedModifiedAt: item.localModifiedAt,
                                isEncrypted: vfs.isEncrypted,
                                coordinator: self.createAcceptanceCoordinator(vfs: vfs),
                                originalSourceStableId: item.sourceStableId)
                        }
                    } catch {
                        Logger.shared.error(.sync, "Create-fork registration failed: \(error.localizedDescription)")
                    }
                }
                if notifiesFileProvider, let failureTargetId, let targetVault = vaultId ?? activeVFS?.vaultId {
                    let currentParentId = (try? metadataStore.getMetadataPersistent(fileId: failureTargetId))?.parentId
                        ?? item.parentId
                    notifyFileChanged(vaultId: targetVault, fileId: failureTargetId, parentId: currentParentId)
                }
                if isLock {
                    Logger.shared.warning(.sync, "WAL sync suspended because vault is locked: \(item.objectId)")
                    return nil
                }
                continue
            }
        }
        return nil
    }

    // MARK: - 崩溃恢复在途核对（REQ001-D.4.1 / G-C.3 第二环）

    /// Receipt replay precedes this pass. Only idempotent non-upload rows may be
    /// reset blindly. An upload becomes complete solely after full-byte content
    /// proof; every other outcome remains sending and is retried as recovery work.
    @discardableResult
    func recoverAbandonedWALWithRemoteVerification(walQueue: SyncOperationsWALQueue) async throws -> Bool {
        let abandoned = try walQueue.abandonedSendingWAL()
        var awaitingUploadProof = false
        for item in abandoned {
            switch item.operationType {
            case "createDir", "move":
                try walQueue.resetWALToCommitted(operationId: item.operationId)
            case "delete", "deleteItem":
                if let date = item.nextRetryAt, date > Date(), !isPriorDeletionOwnerDeferral(item.lastErrorMessage) {
                    awaitingUploadProof = true; continue
                }
                do {
                    let completed = try await recoverAbandonedWALDeletion(item, walQueue: walQueue)
                    if !completed {
                        try walQueue.deferDeletionProof(operationId: item.operationId, message: "Exact deletion target remains unverified", nextAttemptAt: Date().addingTimeInterval(300))
                        awaitingUploadProof = true
                    }
                } catch is AcceptedDeletionRecoveryAwaitingOwner {
                    awaitingUploadProof = true
                    continue
                } catch is InterruptedOrdinaryDeleteBlocked {
                    continue
                } catch {
                    awaitingUploadProof = true
                    if try !queue.hasReplayableCompletion(operationId: item.operationId) {
                        try walQueue.deferDeletionProof(operationId: item.operationId, message: error.localizedDescription, nextAttemptAt: Date().addingTimeInterval(deletionProofDelay(for: error, operationId: item.operationId)))
                    }
                }
            case "createFile", "modifyContent":
                do {
                    let completed = try await recoverSingleAbandonedWAL(item, walQueue: walQueue)
                    awaitingUploadProof = awaitingUploadProof || !completed
                } catch let confirmed as ConfirmedWALRecoveryError {
                    awaitingUploadProof = true
                    Logger.shared.error(.sync, "WAL remote success confirmed; local completion pending for \(item.operationId): \(confirmed.localizedDescription)")
                } catch {
                    awaitingUploadProof = true
                    Logger.shared.warning(.sync, "WAL upload remains sending because remote content is unproven: \(error.localizedDescription)")
                }
            default:
                // Unknown operations have no idempotence or content proof contract.
                awaitingUploadProof = true
                Logger.shared.error(.sync, "Unknown sending WAL operation retained fail-closed: \(item.operationType)")
            }
        }
        return awaitingUploadProof
    }

    private func recoverAbandonedWALDeletion(_ item: WALQueueItem, walQueue: SyncOperationsWALQueue) async throws -> Bool {
        guard walQueue.vaultId == vaultId, item.vaultId == vaultId else { return false }
        if try queue.hasReplayableCompletion(operationId: item.operationId) { return true }
        let operation = try mapOperation(item)
        let legacyId = try queue.legacyItemId(forWALOperation: item.operationId)
        let syncItem = SyncQueueItem(id: item.operationId, operation: operation, createdAt: item.createdAt,
                                     retryCount: item.retryCount, lastError: item.lastErrorMessage,
                                     expectedETag: item.expectedBaseETag, vaultId: item.vaultId,
                                     sourceStableId: item.sourceStableId)
        try requireAcceptedDeletionRecoveryOwner(syncItem)
        let recovered: QueueResult?
        if let result = try await executeAcceptedDirectoryDeletionIfPresent(syncItem) { recovered = result }
        else {
            try await resumeShortenedDeletionIfJournaled(syncItem)
            if let proof = try await proveDeletionAbsent(syncItem, directory: item.isDirectory, legacyItemId: legacyId) {
                recovered = proof
            } else { recovered = try await resumeInterruptedAcceptedOrdinaryDeletion(syncItem, legacyItemId: legacyId) }
        }
        guard let result = recovered else { return false }
        let fallback = try metadataStore.getMetadataPersistent(fileId: item.objectId)
        let completion = SyncWALCompletion(operationId: item.operationId, objectId: item.objectId,
                                          generationId: item.generation, operationType: item.operationType)
        _ = try withJournalCommit {
            try commitCompletedOperation(syncItem, result: result, metadataFallback: fallback,
                                         wal: completion, legacyItemId: legacyId, sourceStableId: item.sourceStableId)
        }
        return true
    }

    /// Returns true only when the exact operation/generation completed through the
    /// normal durable receipt pipeline. No branch resets an upload to committed.
    private func recoverSingleAbandonedWAL(_ item: WALQueueItem,
                                           walQueue: SyncOperationsWALQueue) async throws -> Bool {
        guard walQueue.vaultId == vaultId, item.vaultId == vaultId else {
            throw SyncError.operationFailed("Abandoned WAL recovery belongs to a different vault")
        }
        let accepted = try acceptedUploadSnapshot(for: item)
        let operation = try mapOperation(item)
        guard let result = try await proveAcceptedUpload(
            operation: operation, snapshot: accepted,
            payloadHash: item.payloadHash, hashRequired: true) else { return false }

        // Content proof is positive. From this point onward every failure is local
        // completion work, never evidence that another PUT is safe.
        do {
            let fallback = acceptedMetadataFallback(for: operation, snapshot: accepted)
            let syncItem = SyncQueueItem(
                id: item.operationId, operation: operation,
                createdAt: item.createdAt, retryCount: item.retryCount,
                expectedETag: item.expectedBaseETag, vaultId: item.vaultId,
                sourceStableId: item.sourceStableId,
                acceptedSize: accepted.size, acceptedModifiedAt: accepted.modifiedAt)
            let legacyItemId = try queue.legacyItemId(forWALOperation: item.operationId)
            let completion = SyncWALCompletion(
                operationId: item.operationId, objectId: item.objectId,
                generationId: item.generation, operationType: item.operationType)
            _ = try withJournalCommit {
                try commitCompletedOperation(
                    syncItem, result: result, metadataFallback: fallback,
                    wal: completion, legacyItemId: legacyItemId,
                    sourceStableId: item.sourceStableId)
            }
            return true
        } catch {
            throw ConfirmedWALRecoveryError(underlying: error)
        }
    }

    private static func auditOp(for operationType: String) -> OperationAuditLog.Op {
        switch operationType {
        case "createFile", "modifyContent": return .upload
        case "delete", "deleteItem":        return .delete
        case "move", "moveItem":            return .move
        case "createDir":                   return .mkdir
        default:                            return .resolve
        }
    }

    // MARK: - 死信查询与手动重投门面（供上层 UI / 诊断调用）

    /// 查询当前保险库处于终态失败或阻塞（`failed` / `blocked`）的 WAL 操作。
    public func fetchDeadLetterOperations(limit: Int = 100, offset: Int = 0) -> [(operationId: String, objectId: String, operationType: String, phase: String, reason: String?, errorMessage: String?, retryCount: Int)] {
        guard let db = syncDatabase, let vid = vaultId, !vid.isEmpty else { return [] }
        let walQueue = SyncOperationsWALQueue(syncDatabase: db, vaultId: vid, legacyQueue: queue)
        return (try? walQueue.fetchDeadLetterWAL(limit: limit, offset: offset)) ?? []
    }

    /// 手动将一条死信 WAL 操作重新投递至 `committed`，并立即解除当前保险库的熔断器冷却。
    @discardableResult
    public func retryDeadLetterOperation(operationId: String) -> Bool {
        guard let db = syncDatabase, let vid = vaultId, !vid.isEmpty else { return false }
        let walQueue = SyncOperationsWALQueue(syncDatabase: db, vaultId: vid, legacyQueue: queue)
        let ok = (try? walQueue.resetDeadLetterWAL(operationId: operationId)) ?? false
        if ok {
            StorageCircuitBreaker.shared.reset(for: storageCircuitKey(vaultId: vid))
            processSyncQueue()
        }
        return ok
    }

    public func dismissDeadLetterOperation(operationId: String) -> Bool {
        guard let db = syncDatabase, let vid = vaultId, !vid.isEmpty else { return false }
        let walQueue = SyncOperationsWALQueue(syncDatabase: db, vaultId: vid, legacyQueue: queue)
        let ok = (try? walQueue.dismissDeadLetterWAL(operationId: operationId)) ?? false
        if ok {
            StorageCircuitBreaker.shared.reset(for: storageCircuitKey(vaultId: vid))
            queue.removeItem(id: operationId)
            processSyncQueue()
        }
        return ok
    }
}
