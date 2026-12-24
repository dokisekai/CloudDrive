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
import CloudDriveStorage
import CloudDriveSupport
import CloudDriveSystem

extension SyncService {
    /// The legacy consumer can complete the same accepted upload as WAL.
    /// Record the actual consumer's outcome once, only after durable commit.
    private func recordLegacyUploadAudit(_ item: SyncQueueItem, metadata: FileMetadata?, remotePath: String?,
                                         startedAt: CFAbsoluteTime, phase: String, failure: Error? = nil) {
        let name: String
        let crypto: String
        switch item.operation {
        case .upload(_, _, let target):
            name = metadata?.name ?? URL(fileURLWithPath: target).lastPathComponent
            crypto = "PLAIN"
        case .encryptedUpload(_, let fileName, _, _, _):
            name = fileName
            crypto = "ENCRYPTED"
        default: return
        }
        let reason = failure.map(StorageAuditFailure.init)
        let result: OperationAuditLog.Result = failure == nil ? .ok :
            (reason?.reason == "cancelled" ? .skip : (Self.isConflict(failure!) ? .conflict : .fail))
        let size = item.acceptedSize ?? metadata?.size
        let fields = ["source=legacy", "opId=\(item.id)", "retry=\(item.retryCount)", "phase=\(phase)",
                      size.map { "size=\($0)" }, reason.map { "reason=\($0.reason)" }].compactMap { $0 }
        OperationAuditLog.record(op: .upload, file: name, path: metadata?.parentId ?? item.operation.parentId ?? "ROOT",
                                 crypto: crypto, result: result, remote: remotePath ?? item.operation.remotePath ?? metadata?.remotePath,
                                 detail: fields.joined(separator: " "),
                                 traceId: String(item.id.replacingOccurrences(of: "-", with: "").prefix(12)),
                                 vaultId: item.vaultId ?? item.operation.vaultId ?? vaultId,
                                 httpStatus: reason?.status, durationMs: Int(max(0, (CFAbsoluteTimeGetCurrent() - startedAt) * 1000)))
    }

    func processQueueAsync() async -> Date? {
        guard !UpgradeMaintenanceGate.isActive else { return nil }
        let lease: SyncFileLease
        do {
            guard let acquired = try queue.acquireConsumerLease() else {
                return Date().addingTimeInterval(2)
            }
            lease = acquired
        } catch {
            Logger.shared.error(.sync, "Cannot acquire queue lease: \(error.localizedDescription)")
            return Date().addingTimeInterval(10)
        }
        defer { lease.release() }
        let sleepAssertion = ProcessInfo.processInfo.beginActivity(
            options: [.idleSystemSleepDisabled, .userInitiated],
            reason: "CloudDrive WebDAV Sync in Progress"
        )
        defer { ProcessInfo.processInfo.endActivity(sleepAssertion) }
        // The OS lease proves no previous consumer remains alive.
        // Recover even tasks interrupted less than a minute before restart.
        let awaitingUploadProofInitially: Bool
        do {
            try withJournalCommit {}
            try queue.resetAbandonedItems(olderThan: 0)
            let awaitingUploads = try await recoverClaimedLegacyUploadsWithRemoteVerification()
            let awaitingDeletes = try await recoverClaimedLegacyDeletes()
            awaitingUploadProofInitially = awaitingUploads || awaitingDeletes
        }
        catch { return Date().addingTimeInterval(10) }
        var awaitingUploadProof = awaitingUploadProofInitially
        await recoverFileDeleteRevisionConflicts()
        var namespaceDeferred = Set<String>()
        var reconciliationBudget = AcceptedWorkReconciliationBudget()

        while !Task.isCancelled && !UpgradeMaintenanceGate.isActive {
            // A previous iteration released its namespace admission before this
            // optional maintenance; first claim is never delayed by a full scan.
            if reconciliationBudget.takeIfDue() {
                await reconcileRemoteDirectory()
                if Task.isCancelled { return nil }
            }
            let item: SyncQueueItem
            let namespaceAdmission: (any SyncNamespaceAdmission)?
            do {
                guard let selected = try queue.nextReadyItem(excluding: namespaceDeferred) else {
                    await recoverFileDeleteRevisionConflicts()
                    if !namespaceDeferred.isEmpty { return Date().addingTimeInterval(2) }
                    let cleanupRetry=reclaimConfirmedSystemPayloads()
                    // nextRetryDate() already takes the minimum of ordinary and
                    // claimed-upload proof wakeups. Only a proof outcome without
                    // a durable candidate needs the local 30-second fallback.
                    let retryDate=try queue.nextRetryDate()
                    return [retryDate,cleanupRetry,awaitingUploadProof ? Date().addingTimeInterval(30) : nil].compactMap{$0}.min()
                }
                if try !legacyTimelineCanClaim(selected) {
                    namespaceDeferred.insert(selected.id)
                    if namespaceDeferred.count >= 128 { return Date().addingTimeInterval(2) }
                    continue
                }
                let admitted: (any SyncNamespaceAdmission)?
                do { admitted = try queuedNamespaceAdmission(selected) }
                catch {
                    Logger.shared.warning(.sync, "Namespace admission deferred queued operation \(selected.id): \(error.localizedDescription)")
                    namespaceDeferred.insert(selected.id)
                    if namespaceDeferred.count >= 128 { return Date().addingTimeInterval(2) }
                    continue
                }
                do {
                    guard let claimed = try queue.claimItem(id: selected.id, expected: selected) else { admitted?.release(); continue }
                    try markLegacyTimelineAttempted(claimed)
                    reconciliationBudget.didClaim()
                    item = claimed
                    namespaceAdmission = admitted
                } catch { admitted?.release(); throw error }
            } catch {
                Logger.shared.error(.sync, "Cannot read sync journal: \(error.localizedDescription)")
                return Date().addingTimeInterval(10)
            }
            var batch=[ClaimedLegacyUpload(item:item,admission:namespaceAdmission)]
            var batchTailNeedsRecovery=false
            let limit=AppSettings.readUploadConcurrency()
            if limit>1, let first=parallelUploadIdentity(item), namespaceAdmission != nil {
                var objectIDs=Set([first.objectID])
                var stableIDs=Set([first.stableID])
                var slots=Set([first.slot])
                var bytes=first.size
                // Only consecutive ready independent, exactly-versioned uploads overlap. Any
                // other ready operation is a barrier; do not bypass it.
                while batch.count<limit && !Task.isCancelled && !UpgradeMaintenanceGate.isActive {
                    do {
                        guard let next=try queue.nextReadyItem(excluding:namespaceDeferred),
                              let key=parallelUploadIdentity(next),
                              !objectIDs.contains(key.objectID),!stableIDs.contains(key.stableID),!slots.contains(key.slot),
                              bytes+key.size<=128*1024*1024,
                              try legacyTimelineCanClaim(next),
                              let admission=try queuedNamespaceAdmission(next) else {break}
                        do {
                            guard let claimed=try queue.claimItem(id:next.id,expected:next) else {admission.release();break}
                            try markLegacyTimelineAttempted(claimed)
                            batch.append(.init(item:claimed,admission:admission))
                            objectIDs.insert(key.objectID);stableIDs.insert(key.stableID);slots.insert(key.slot);bytes+=key.size
                            reconciliationBudget.didClaim()
                        } catch { admission.release(); throw error }
                    } catch {
                        Logger.shared.warning(.sync,"Parallel upload batch tail deferred: \(error.localizedDescription)")
                        batchTailNeedsRecovery=true
                        break
                    }
                }
            }
            // Claims are owned by this one OS consumer lease. Wait for every
            // in-flight receipt before admitting a mutation barrier or releasing it.
            var outcomes=[LegacyClaimOutcome]()
            if batch.count == 1 {
                outcomes.append(await processClaimedLegacyItem(item,namespaceAdmission:namespaceAdmission))
            } else {
                Logger.shared.info(.sync,"WebDAV independent upload batch: count=\(batch.count)")
                await withTaskGroup(of:LegacyClaimOutcome.self) { group in
                    for claim in batch {
                        group.addTask { [self] in
                            await processClaimedLegacyItem(claim.item,namespaceAdmission:claim.admission)
                        }
                    }
                    for await outcome in group {outcomes.append(outcome)}
                }
            }
            awaitingUploadProof = awaitingUploadProof || outcomes.contains(where:{$0.awaitingProof})
            if outcomes.contains(where:{$0.stop}) {
                return outcomes.compactMap(\.retryAt).min()
            }
            // A failed tail claim may have reached started_at before its
            // attempt record was written. Drain the owned batch, then re-enter
            // normal crash recovery rather than leaving an uncertain claim idle.
            if batchTailNeedsRecovery {return Date().addingTimeInterval(10)}
        }
        return nil
    }

    private struct LegacyClaimOutcome: Sendable {
        let stop: Bool
        let retryAt: Date?
        let awaitingProof: Bool
    }
    // Admission has exclusive ownership by the one task handed this value.
    private struct ClaimedLegacyUpload: @unchecked Sendable {
        let item: SyncQueueItem
        let admission: (any SyncNamespaceAdmission)?
    }
    private struct ParallelUploadIdentity {
        let objectID:String
        let stableID:String
        let slot:String
        let size:Int64
    }

    /// Scope initial concurrency to the real WebDAV system-managed encrypted
    /// upload pipeline. No opt-in for old or ambiguous rows; updates need a
    /// strong exact revision. Rename/delete/cross-vault remain barriers.
    private func parallelUploadIdentity(_ item:SyncQueueItem) -> ParallelUploadIdentity? {
        guard getStorageClient() is WebDAVStorageClient,
              let vfs=activeVFS,vfs.isEncrypted,vfs.systemManagedLocalStorage,
              case .encryptedUpload(let id,let name,let parent,_,let operationVault)=item.operation,
              operationVault==vaultId,vfs.vaultId==operationVault,
              let stable=item.sourceStableId,!stable.isEmpty,
              let size=item.acceptedSize,size>=0,size<=64*1024*1024,
              item.acceptedModifiedAt != nil,
              let twin=try? legacyUploadWALTwin(for:item),twin.objectId==id else {return nil}
        switch twin.operationType {
        case "createFile": guard item.expectedETag==nil else{return nil}
        case "modifyContent": guard ContentRevision.canonicalStrongETag(item.expectedETag) != nil else{return nil}
        default:return nil
        }
        return .init(objectID:id,stableID:stable,
            slot:parent+"\u{0}"+name.precomposedStringWithCanonicalMapping.lowercased(),size:size)
    }

    private func processClaimedLegacyItem(_ item:SyncQueueItem,namespaceAdmission:(any SyncNamespaceAdmission)?) async -> LegacyClaimOutcome {
        var awaitingUploadProof=false
        // Keep the lease through receipt application, not just bytes on wire.
        defer { namespaceAdmission?.release() }
        let auditStarted = CFAbsoluteTimeGetCurrent()
        var auditPhase = "prepare"
        do {
            let metadataBeforeExecution: FileMetadata?
            switch item.operation {
            case .upload, .encryptedUpload:
                let accepted = try acceptedUploadSnapshot(for: item)
                metadataBeforeExecution = acceptedMetadataFallback(for: item.operation, snapshot: accepted)
            default:
                metadataBeforeExecution = try metadataStore.getMetadataPersistent(fileId: item.operation.fileId)
            }
            let sourceStableId = item.sourceStableId
            // Resolve the exact reverse WAL link before any network request. A
            // legacy-first upload that confirms the same acceptance must also
            // complete its WAL twin; otherwise a stale committed row would PUT
            // the same object again on the next WAL drain.
            let walTwin = try legacyUploadWALTwin(for: item) ?? legacyDeleteWALTwin(for: item) ?? legacyFileMoveWALTwin(for: item) ?? legacyDirectoryCreateWALTwin(for: item) ?? legacyDirectoryMoveWALTwin(for:item)
            if let walTwin, ["createFile", "modifyContent"].contains(walTwin.operationType) {
                _ = try validateLegacyLinkedUpload(item, wal: walTwin, snapshot: acceptedUploadSnapshot(for: item))
            }
            auditPhase = "execute"
            let result = try await processQueueItem(item, namespaceAdmission: namespaceAdmission)
            do {
                _ = try withJournalCommit {
                    try commitCompletedOperation(item, result: result, metadataFallback: metadataBeforeExecution,
                                                 wal: walTwin,
                                                 legacyItemId: walTwin == nil ? nil : item.id,
                                                 sourceStableId: sourceStableId)
                }
                result.liveTransfer?.finish(succeeded: true)
                recordLegacyUploadAudit(item, metadata: metadataBeforeExecution, remotePath: result.remotePath,
                                        startedAt: auditStarted, phase: "confirmed")
            } catch {
                // The remote mutation has already succeeded. Whether receipt
                // persistence or a later local commit failed, never reclassify
                // it as a network failure and issue another conditional write.
                Logger.shared.error(.sync, "Remote operation confirmed; local commit recovery pending: \(error.localizedDescription)")
                return LegacyClaimOutcome(stop:true,retryAt:Date().addingTimeInterval(10),awaitingProof:awaitingUploadProof)
            }
        } catch {
            // A durable remote receipt must be replayed locally, never retried
            // as another conditional network mutation.
            do {
                let hasDurableCompletion = try queue.hasCommitEntry(id: "completion:" + item.id)
                if hasVolatileCompletion(operationId: item.id) || hasDurableCompletion {
                    Logger.shared.error(.sync, "Remote operation confirmed; local commit recovery pending: \(error.localizedDescription)")
                    return LegacyClaimOutcome(stop:true,retryAt:Date().addingTimeInterval(10),awaitingProof:awaitingUploadProof)
                }
            } catch { return LegacyClaimOutcome(stop:true,retryAt:Date().addingTimeInterval(10),awaitingProof:awaitingUploadProof) }
            let attemptFailure = uploadAttemptFailure(error)
            let failureError = attemptFailure?.underlying ?? error
            recordLegacyUploadAudit(item, metadata: nil, remotePath: nil, startedAt: auditStarted,
                                    phase: auditPhase, failure: failureError)
            let deletionProof = historicalDeletionNeedsProof(item) || (try? linkedWALDeleteNeedsProof(item)) == true ||
                deletionFailureNeedsProof(item.operation, error: failureError)
            let requiresProof = attemptFailure?.requiresProof == true || deletionProof
            let conflict = Self.isConflict(failureError)
            let isLock = Self.isLockError(failureError)
            let isAuth = Self.isAuthError(failureError) || isLock
            let isPermanent = !isLock && Self.isPermanentError(failureError, retryCount: item.retryCount)
            // 删除意图永不丢失：删除是用户明确授权的操作，且删除流程幂等且 fail-closed
            // （404 吸收 / 已知 sidecar 白名单 / 空集合证明后才 unlink），重试本身安全。
            // 因此非鉴权/锁的删除失败（含 permanent/conflict 分类）一律落入有界退避重试，
            // 保持 .pendingDelete，绝不落 .error/永久挂起——意图持久保留在 sync_queue
            // 直至远端删除被确认（重试多次后仍一直留着可以重试，不能丢）。
            // 鉴权/锁失败保留各自专用恢复路径（resetAuthFailures / recoverQueueOnUnlock）。
            let isDeletion = Self.isDeletionOperation(item.operation)
            // A definite ordinary-file version conflict is not a
            // transient deletion failure. Keep the exact tombstone and both
            // durable representations, but stop sending automatic retries.
            let blockedDeleteConflict = isDeletion && !deletionProof && conflict
                && (try? acceptedFileDeletion(item: item)) != nil
                && Self.shortenedFileWrapper(item.operation.remotePath ?? "") == nil
            let effectiveConflict = blockedDeleteConflict || (!isDeletion && conflict)
            let moveProofPending = failureError is FileMoveRevisionPendingError || failureError is DirectoryCreateRevisionPendingError
            let effectivePermanent = (isDeletion || moveProofPending) ? false : isPermanent
            let retryAt: Date?
            if requiresProof {
                retryAt = Date().addingTimeInterval(deletionProof ? deletionProofDelay(for: failureError, operationId: item.id) : 30)
                awaitingUploadProof = true
            } else if moveProofPending {
                retryAt = Date().addingTimeInterval(300)
            } else if effectiveConflict || isAuth || effectivePermanent {
                retryAt = nil
            } else {
                // A.2.8: retryAfter 感知（AD-43），D.2.1 对齐时保留此增强
                let delay: TimeInterval
                if let storageError = failureError as? StorageError {
                    delay = max(Self.computeRetryDelay(retryCount: item.retryCount, error: storageError), getStorageClient()?.retryAfter(for: failureError) ?? 0)
                } else {
                    delay = min(300, pow(2, Double(min(item.retryCount + 1, 8))))
                }
                retryAt = Date().addingTimeInterval(delay)
            }
            do {
                if deletionProof {
                    try queue.deferDeletionProof(id: item.id, message: failureError.localizedDescription,
                                                 nextAttemptAt: retryAt ?? Date().addingTimeInterval(300))
                } else if requiresProof {
                    try queue.recordUploadProofRequired(
                        id: item.id, message: failureError.localizedDescription,
                        nextAttemptAt: retryAt ?? Date().addingTimeInterval(30))
                } else {
                    try queue.recordFailure(
                        id: item.id,
                        message: failureError.localizedDescription,
                        conflict: effectiveConflict,
                        nextAttemptAt: retryAt,
                        isAuthFailure: isAuth,
                        isPermanentFailure: effectivePermanent
                    )
                    if blockedDeleteConflict, let twin = try legacyDeleteWALTwin(for: item),
                       let db = syncDatabase, let vaultId {
                        let walQueue = SyncOperationsWALQueue(syncDatabase: db, vaultId: vaultId, legacyQueue: queue)
                        _ = try walQueue.recordWALFailure(operationId: twin.operationId,
                            errorMessage: failureError.localizedDescription, conflict: true, isAuth: false,
                            isPermanent: false, retryCount: item.retryCount, updateItemState: false)
                    }
                }
            } catch {
                Logger.shared.error(.sync, "Cannot persist failed sync operation: \(error.localizedDescription)")
            }
            var failureTargetId: String?
            var failureHasSuccessor = false
            do {
                let target = try resolveOperationFailureTarget(
                    fileId: item.operation.fileId, sourceStableId: item.sourceStableId,
                    legacyItemId: item.id)
                failureTargetId = target.fileId
                failureHasSuccessor = target.hasSuccessor
                if !target.hasSuccessor {
                    try metadataStore.mutateMetadata(fileId: target.fileId) { metadata in
                        metadata.syncStatus = isDeletion ? .pendingDelete : (effectiveConflict ? .conflict : ((effectivePermanent || (isAuth && !isLock)) ? .error : Self.pendingStatus(for: item.operation)))
                    }
                }
            } catch {
                // The exact queue failure is durable, but object ownership is
                // not provable. Keep every path-keyed mirror untouched.
                Logger.shared.error(.sync, "Cannot resolve failed sync item identity: \(error.localizedDescription)")
                failureTargetId = nil
            }
            // DEF-208（AD-187）：legacy 轨同构——create 语义（expectedETag==nil=If-None-Match:*）
            // 的 upload/encryptedUpload 412 → 异步分叉副本登记。do-catch 仅 Logger.error
            // （禁 rethrow/禁 try? 吞错，learnings #73①②）；syncDatabase==nil（shared 单例/打开失败）
            // 或无 vault 上下文时跳过（四写无载体，保持旧行为不变）。
            if conflict, item.expectedETag == nil, !failureHasSuccessor,
               let failureTargetId, let db = syncDatabase {
                let forkContext: (objectId: String, localPath: String, targetPath: String, isEncrypted: Bool, opVaultId: String?)?
                switch item.operation {
                case .upload(_, let localPath, let remotePath):
                    let currentPath = (try? metadataStore.getMetadataPersistent(fileId: failureTargetId))?.remotePath ?? remotePath
                    forkContext = (failureTargetId, localPath, currentPath, false, item.vaultId)
                case .encryptedUpload(_, _, _, let localPath, let opVaultId):
                    // 加密形态无 remotePath 可携（占位 ""，对齐 WAL 轨加密占位语义，impl-notes §7）
                    forkContext = (failureTargetId, localPath, "", true, opVaultId)
                default:
                    forkContext = nil
                }
                if let forkContext,
                   let resolvedVaultId = forkContext.opVaultId ?? vaultId,
                   !resolvedVaultId.isEmpty {
                    do {
                        _ = try withJournalCommit {
                            guard let vfs = self.activeVFS else {
                                throw SyncError.operationFailed("Create fork is waiting for its vault")
                            }
                            let walQueue = SyncOperationsWALQueue(
                                syncDatabase: db, vaultId: resolvedVaultId, legacyQueue: queue)
                            let linkedOperationId = try queue.walOperationId(forLegacyItem: item.id)
                            let originOperationId = linkedOperationId ?? item.id
                            let originGenerationId = try linkedOperationId.map {
                                try walQueue.generationId(forOperationId: $0)
                            } ?? nil
                            return try conflictResolver.forkForAsyncCreate(
                                originalOperationId: originOperationId,
                                originalObjectId: item.operation.fileId,
                                currentObjectId: forkContext.objectId,
                                originalGenerationId: originGenerationId,
                                payloadPath: forkContext.localPath,
                                originalTargetPath: forkContext.targetPath,
                                payloadSize: item.acceptedSize,
                                acceptedModifiedAt: item.acceptedModifiedAt,
                                isEncrypted: forkContext.isEncrypted,
                                coordinator: self.createAcceptanceCoordinator(vfs: vfs),
                                originalSourceStableId: item.sourceStableId)
                        }
                    } catch {
                        Logger.shared.error(.sync, "Create-fork registration failed: \(error.localizedDescription)")
                    }
                }
            }
            let failedParentId = failureTargetId.flatMap {
                (try? metadataStore.getMetadataPersistent(fileId: $0))?.parentId
            } ?? (failureTargetId == nil ? nil : item.operation.parentId)
            if notifiesFileProvider, let failureTargetId, let targetVault = vaultId ?? activeVFS?.vaultId {
                notifyFileChanged(vaultId: targetVault, fileId: failureTargetId, parentId: failedParentId)
            }
            if isLock {
                Logger.shared.warning(.sync, "Sync suspended because vault is locked: \(item.operation.fileId)")
                return LegacyClaimOutcome(stop:true,retryAt:nil,awaitingProof:awaitingUploadProof)
            }
            // Never execute a dependent successor after its predecessor failed.
            if deletionProof {
                Logger.shared.warning(.sync, "Delete outcome unverified; durable intent retained for read-only reconciliation: \(item.operation.fileId)")
            } else if isDeletion, retryAt != nil {
                // 删除失败不丢意图：持久队列项保留，退避后自动重试（现场可见的失败信号）。
                Logger.shared.warning(.sync, "Delete failed; durable intent retained, retry scheduled: \(item.operation.fileId) err=\(failureError.localizedDescription)")
            } else {
                Logger.shared.warning(.sync, "Sync suspended with original payload retained: \(item.operation.fileId)")
            }
            return LegacyClaimOutcome(stop:false,retryAt:nil,awaitingProof:awaitingUploadProof)
        }
        return LegacyClaimOutcome(stop:false,retryAt:nil,awaitingProof:awaitingUploadProof)
    }

    private func recoverClaimedLegacyDeletes() async throws -> Bool {
        var awaiting = false
        for item in try queue.allItemsPersistent() where item.startedAt != nil && Self.isDeletionOperation(item.operation) {
            if try queue.hasReplayableCompletion(operationId: item.id) { continue }
            do {
                try requireAcceptedDeletionRecoveryOwner(item)
                if let date = item.nextAttemptAt, date > Date(), !isPriorDeletionOwnerDeferral(item.lastError) {
                    awaiting = true; continue
                }
                let recovered: QueueResult?
                if let plan = try await executeAcceptedDirectoryDeletionIfPresent(item) { recovered = plan }
                else {
                    try await resumeShortenedDeletionIfJournaled(item)
                    if let proof = try await proveDeletionAbsent(item) { recovered = proof }
                    else { recovered = try await resumeInterruptedAcceptedOrdinaryDeletion(item) }
                }
                guard let result = recovered else {
                    try queue.deferDeletionProof(id: item.id, message: "Exact deletion target remains unverified", nextAttemptAt: Date().addingTimeInterval(300))
                    awaiting = true
                    continue
                }
                let twin = try legacyDeleteWALTwin(for: item)
                let fallback = try metadataStore.getMetadataPersistent(fileId: item.operation.fileId)
                _ = try withJournalCommit {
                    try commitCompletedOperation(item, result: result, metadataFallback: fallback,
                        wal: twin, legacyItemId: twin == nil ? nil : item.id, sourceStableId: item.sourceStableId)
                }
            } catch is AcceptedDeletionRecoveryAwaitingOwner {
                awaiting = true
                continue
            } catch is InterruptedOrdinaryDeleteBlocked {
                // The exact old revision is blocked; restore its current cloud
                // replacement in the normal conflict recovery pass.
                continue
            } catch {
                do { if try await recoverUndispatchedDirectoryRevisionConflict(item, error: error) { continue } }
                catch { Logger.shared.warning(.sync, "Directory conflict remains safely paused: \(error.localizedDescription)") }
                awaiting = true
                try queue.deferDeletionProof(id: item.id, message: error.localizedDescription, nextAttemptAt: Date().addingTimeInterval(deletionProofDelay(for: error, operationId: item.id)))
            }
        }
        return awaiting
    }

    /// A.2.8（AD-43 R-9）：退避时长纯函数。
    /// 公式 = max(min(300, 2^min(retryCount+1,8)), BaiduPanErrorMapping.retryAfter(error) ?? 0)。
    /// errno≠6 时 retryAfter=nil→0，行为与既有 min(300,2^n) 逐字一致（后向兼容）；
    /// errno=6（DR1-02 DRM 限制）首次起跳即 ≥600s。权威语义落在队列 next_attempt_at（WAL next_retry_at）。
    static func computeRetryDelay(retryCount: Int, error: StorageError) -> TimeInterval {
        max(min(300, pow(2, Double(min(retryCount + 1, 8)))), BaiduPanErrorMapping.retryAfter(error) ?? 0)
    }

    static func pendingStatus(for operation: SyncOperation) -> SyncStatus {
        switch operation {
        case .move: return .pendingMove
        case .delete, .deleteItem: return .pendingDelete
        case .download: return .cloudOnly
        default: return .pendingUpload
        }
    }


}
