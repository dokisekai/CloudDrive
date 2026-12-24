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
import CloudDriveSupport
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSystem

private enum LegacyWebDAVPathReview {
    static let cutoff: TimeInterval? = {
        let file = CloudDrivePaths.sharedDirectory.appendingPathComponent("webdav-logical-path-v2.cutoff")
        guard let raw = try? String(contentsOf:file,encoding:.utf8) else { return nil }
        return Double(raw)
    }()
}
extension SyncService {
    struct QueueResult {
        var liveTransfer: LiveTransfer?
        var etag: String? = nil
        var remotePath: String? = nil
        var replacement: VirtualFileItem? = nil
        var stagedPath: String? = nil
        var deleted = false
        var deletionProof: DeletionProofSnapshot? = nil
        var directoryCreationProof: DirectoryCreationPhysicalReceipt? = nil
        var directoryMoveProof: DirectoryCreationPhysicalReceipt? = nil
    }

    /// The backend request has begun. Until a definitive response or strict
    /// content proof decides the outcome, workers must not make the upload runnable.
    struct UploadAttemptError: Error, LocalizedError {
        let underlying: Error
        var errorDescription: String? { underlying.localizedDescription }
    }

    func uploadAttemptFailure(_ error: Error) -> (underlying: Error, requiresProof: Bool)? {
        guard let attempt = error as? UploadAttemptError else { return nil }
        return (attempt.underlying, !Self.isDefinitiveUploadRejection(attempt.underlying))
    }

    private static func isDefinitiveUploadRejection(_ error: Error) -> Bool {
        if isConflict(error) { return true }
        if let storage = error as? StorageError {
            switch storage {
            case .serverError(let code, _): return (400...499).contains(code) && code != 408
            case .authenticationFailed, .permissionDenied, .notFound: return true
            default: return false
            }
        }
        return false
    }

    static func isConflict(_ error: Error) -> Bool {
        if let syncError = error as? SyncError, case .conflictDetected = syncError { return true }
        if let storageError = error as? StorageError, case .serverError(let code, _) = storageError { return code == 412 }
        return false
    }

    static func isLockError(_ error: Error) -> Bool {
        // 枚举精确匹配：VFSError.vaultLocked 是权威锁态信号。
        if let vfsError = error as? VFSError, case .vaultLocked = vfsError {
            return true
        }
        // SyncError.operationFailed 仅对已知锁态文案做精确等值判定，
        // 避免子串 "locked" 误配 "unlocked"（DEF-028：子串匹配陷阱——
        // "The target encrypted vault is not unlocked" 之类文案被 contains("locked") 捕获，
        // 任何含 "unlocked" 的无关文案同样会被误判为锁态）。
        if let syncError = error as? SyncError, case .operationFailed(let msg) = syncError {
            if msg == "The target encrypted vault is not unlocked" {
                return true
            }
        }
        // 不再依赖 localizedDescription 子串兜底：上述枚举/精确等值已覆盖全部已知锁态错误，
        // 子串 contains("vault locked") 会误配 "vault unlocked" 产生假阳性，移除以根除陷阱。
        return false
    }

    static func isAuthError(_ error: Error) -> Bool {
        if let storageError = error as? StorageError {
            if case .authenticationFailed = storageError { return true }
            if case .serverError(let code, _) = storageError { return code == 401 || code == 403 }
        }
        if let vfsError = error as? VFSError {
            switch vfsError {
            case .invalidPassword, .vaultLocked, .authenticationFailed: return true
            default: return false
            }
        }
        return false
    }

    static func isPermanentError(_ error: Error, retryCount: Int) -> Bool {
        if let storageError = error as? StorageError {
            switch storageError {
            case .indeterminateMutation: return true
            case .serverError(let code, _):
                return code == 400 || code == 405 || code == 413
            default:
                break
            }
        }
        if retryCount >= 10 {
            return true
        }
        return false
    }

    /// 删除意图操作判定（.delete / .deleteItem）。删除是用户明确授权的操作：
    /// 失败分类时删除意图永不丢弃、永不落 .error/永久挂起（见 SyncService+Replay
    /// 失败分支），非鉴权/锁失败一律退避重试直至远端删除被确认。
    static func isDeletionOperation(_ operation: SyncOperation) -> Bool {
        switch operation {
        case .delete, .deleteItem: return true
        default: return false
        }
    }

    public func resolveRelativePath(fileId: String, name: String, parentId: String? = nil, remotePath: String? = nil, visitedParentIds: Set<String> = []) -> String {
        // 1. Direct parentId given
        if let parentId = parentId, !parentId.isEmpty, parentId != "ROOT", parentId != "/" {
            if parentId.hasPrefix("/") {
                let cleaned = parentId.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                return cleaned.isEmpty ? name : "\(cleaned)/\(name)"
            }
            let vfs = contextLock.withLock { configuredVFS }
            if let resolved = vfs?.resolveRelativePath(name: name, parentId: parentId) {
                return resolved
            }
        }
        
        // 2. Try looking up in metadataStore
        if let meta = metadataStore.getMetadata(fileId: fileId) {
            let metaParent = meta.parentId
            // DEF-028：visitedParentIds 破环——branch 1 对 parentId 解析失败（vfs 不可用 /
            // SyncVaultAccess 协议默认实现返回 nil）后落到此分支，若以同一 fileId 重新派生同一
            // metaParent 递归将无限递归→栈溢出。仅对未试过的 parent 继续，否则落入 branch 3 兜底。
            if !metaParent.isEmpty && metaParent != "ROOT" && metaParent != "/" && !visitedParentIds.contains(metaParent) {
                return resolveRelativePath(fileId: fileId, name: meta.name.isEmpty ? name : meta.name, parentId: metaParent, remotePath: remotePath, visitedParentIds: visitedParentIds.union([metaParent]))
            }
        }
        
        // 3. Try remotePath
        if let remotePath = remotePath, !remotePath.isEmpty {
            let cleaned = remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if !cleaned.isEmpty {
                return cleaned
            }
        }
        
        return name
    }

    private func currentResourceForDeletion(_ path: String, storageClient: StorageClient) async throws -> StorageResource? {
        do { return try await storageClient.currentResource(path: path) }
        catch {
            if isDeletionNotFound(error) { return nil }
            throw error
        }
    }

    static func shortenedFileWrapper(_ path: String) -> String? {
        guard path.hasSuffix("/contents.c9r") else { return nil }
        let wrapper = (path as NSString).deletingLastPathComponent
        return wrapper.hasSuffix(".c9s") ? wrapper : nil
    }

    /// For an encrypted shortened file, absence of contents is not absence of
    /// the original collection or its deterministic external cleanup stage.
    /// Historical missing source revisions cannot authorize completion.
    func provenRemoteDeletionAbsent(path: String, baseline: String?, storage: StorageClient,
                                    vfs: (any SyncVaultAccess)?, knownUnusedStage: Bool = false) async throws -> Bool {
        guard try await currentResourceForDeletion(path, storageClient: storage) == nil else { return false }
        guard let wrapper = Self.shortenedFileWrapper(path) else { return true }
        guard let vfs else { return false }
        guard vfs.isEncrypted else { return true }
        guard try await currentResourceForDeletion(wrapper, storageClient: storage) == nil,
              baseline != "*", let tag = ContentRevision.canonicalStrongETag(baseline),
              let stage = try vfs.shortenedDeletionStagePath(contentsPath: path, expectedETag: tag), !stage.isEmpty,
              try await storage.isExternalCleanupStageClear(path: stage, knownUnusedByAcceptedDriver: knownUnusedStage) else { return false }
        return true
    }

    /// Resolve the conditional revision for a deletion target.
    ///
    /// `requiresStrongTag` must be `false` for collections. RFC 4918 §8.6 makes
    /// collection ETags optional, so requiring one rejects servers that omit it
    /// (wsgidav, rclone) or expose only a weak tag (Apache). The caller that owns
    /// the collection — `CryptomatorFormat.deleteItem` or
    /// `deleteEncryptedDirectoryContent` — instead verifies the exact membership
    /// and then unlinks the verified-empty collection, so no strong collection
    /// tag is fabricated or substituted.
    /// An absence observation never authorizes deleting a later occupant. A
    /// shortened wrapper must also remain absent; no cleanup stage was created
    /// for this undispatched DELETE with an absent source.
    private func confirmInterruptedUploadAbsence(_ intent:SyncFileDeleteAcceptance, storage:StorageClient,
                                                  vfs:(any SyncVaultAccess)?) async throws -> Bool {
        guard let observation=try interruptedUploadObservationForFileDelete(intent),observation.etag==nil else {return false}
        guard let vfs,vfs.vaultId==intent.vaultId,try vfs.isHiddenFileDeletion(objectId:intent.objectId,stableId:intent.stableId),
              try await currentResourceForDeletion(intent.targetPath,storageClient:storage)==nil else {
            throw StorageError.indeterminateMutation("Previously absent interrupted upload target changed")
        }
        if let wrapper=Self.shortenedFileWrapper(intent.targetPath) {
            guard try await currentResourceForDeletion(wrapper,storageClient:storage)==nil else {
                throw StorageError.indeterminateMutation("Previously absent interrupted shortened wrapper changed")
            }
        }
        return true
    }

    private func deletionRevision(remotePath: String,
                                  baseline: String?,
                                  storageClient: StorageClient,
                                  requiresStrongTag: Bool = true) async throws -> (revision: String?, alreadyAbsent: Bool) {
        if let baseline, let revision = StorageContentVerification.collectionDeletionETag(baseline) {
            return (revision, false)
        }
        guard storageClient.requiresETagForUpdate else { return (nil, false) }
        // A missing baseline is not permission for an unconditional DELETE. Read
        // the exact remote entry: absence is idempotent success; presence requires
        // a server-issued strong revision for If-Match.
        guard let resource = try await currentResourceForDeletion(remotePath, storageClient: storageClient) else {
            if Self.shortenedFileWrapper(remotePath) != nil,
               contextLock.withLock({ configuredVFS?.isEncrypted }) != false {
                guard try await provenRemoteDeletionAbsent(path: remotePath, baseline: baseline, storage: storageClient,
                    vfs: contextLock.withLock({ configuredVFS })) else { throw StorageError.indeterminateMutation("Shortened file wrapper or external cleanup stage is unverified") }
            }
            return (nil, true)
        }
        guard requiresStrongTag else {
            return (StorageContentVerification.collectionDeletionETag(resource.etag), false)
        }
        return (try StorageContentVerification.mutationETag(resource.etag, required: true), false)
    }

    private func isDeletionNotFound(_ error: Error) -> Bool {
        if case StorageError.notFound = error { return true }
        if let storage = error as? StorageError, case .serverError(let code, _) = storage { return code == 404 }
        return false
    }

    private func cancelUnstartedMutations(fileIds: Set<String>, excluding operationId: String) throws {
        guard !fileIds.isEmpty else { return }
        let mutations = try queue.itemsForFilesPersistent(fileIds: fileIds, excludeId: operationId).filter { item in
            switch item.operation {
            case .download: return false
            default: return true
            }
        }
        // A move can carry the only copy outside the deleted subtree. Never
        // discard it for convenience: leave both durable operations in place so
        // the move can finish and the deletion can retry with a fresh snapshot.
        guard !mutations.contains(where: {
            if case .move = $0.operation { return true }
            return false
        }) else {
            throw SyncError.operationFailed("Directory deletion is waiting for a descendant move")
        }
        // Uploads, creates and nested deletes are safe to supersede only before
        // their first remote write. A started operation may already have an
        // indeterminate remote receipt, so fail closed instead of resurrecting
        // or deleting the wrong revision.
        guard !mutations.contains(where: { $0.startedAt != nil || $0.retryCount != 0 || $0.lastError != nil || Self.isDeletionOperation($0.operation) }) else {
            throw SyncError.operationFailed("Directory deletion is waiting for an attempted or independent descendant mutation")
        }
        // The legacy queue does not carry WAL-track rows. A createFile or
        // modifyContent row registered after the delete intent (a new child
        // saved during an earlier failed attempt, an autosave racing the
        // deletion) would otherwise be claimed after this worker confirmed the
        // exact deletion and PUT its bytes back into the deleted subtree, or
        // after the tombstone was already archived. Supersede pending WAL work
        // with the same semantics and markers as commitDelete's acceptance-time
        // cancellation; 'sending' rows stay untouched (single-consumer execution
        // context, G-C.3 reconciliation owns them) and delete rows keep running
        // idempotently.
        try cancelPendingWALRows(objectIds: fileIds)
        for item in mutations {
                guard let operationId=try queue.walOperationId(forLegacyItem:item.id) else {continue}
                guard let db=syncDatabase,let vid=vaultId else {throw SyncError.operationFailed("Linked descendant cancellation store unavailable")}
                let s=try SQLiteStatement(db:db.getHandle(),sql:"""
                    SELECT 1 FROM sync_namespace_acceptances a JOIN sync_operations_wal w ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id
                    WHERE a.operation_id=? AND a.vault_id=? AND a.object_id=? AND a.source_stable_id IS ?
                      AND w.object_id=a.object_id AND w.source_stable_id IS a.source_stable_id AND w.target_path=a.current_target_path
                      AND a.state='cancelled' AND a.attempted=0 AND w.retry_count=0
                      AND w.phase='failed' AND w.last_error_code='superseded-by-delete'
                      AND EXISTS(SELECT 1 FROM sync_tombstones t WHERE t.vault_id=w.vault_id AND t.object_id=w.object_id AND t.remote_path=w.target_path);
                    """)
                s.bindText(operationId,at:1);s.bindText(vid,at:2);s.bindText(item.operation.fileId,at:3);s.bindOptionalText(item.sourceStableId,at:4)
                guard s.step()==SQLiteStatement.rowCode else {throw SyncError.operationFailed("Linked descendant mutation has no proven never-dispatched cancellation")}
        }
        let removed=try queue.removeUnstartedItemsPersistent(ids: mutations.map(\.id))
        guard removed==Set(mutations.map(\.id)) else {throw SyncError.operationFailed("Directory mutation cancellation changed during admission")}
    }

    /// Supersede pending (never network-started) non-delete WAL rows for the
    /// deletion scope. Mirrors SyncGenerationCommitter.cancelPendingWAL exactly:
    /// phase IN ('prepared','committed') → 'failed' with the superseded marker,
    /// excluding operation_type='delete' so queued deletion rows keep their
    /// idempotent retry. Runs in one transaction; a failure leaves both the WAL
    /// rows and the legacy queue untouched for the next persisted retry.
    private func cancelPendingWALRows(objectIds: Set<String>) throws {
        guard !objectIds.isEmpty, let db = syncDatabase, let vid = vaultId else { return }
        let now = Date().timeIntervalSince1970
        try db.withTransaction {
            let handle = try db.getHandle()
            for objectId in objectIds.sorted() {
                let stmt = try SQLiteStatement(db: handle, sql: """
                    UPDATE sync_operations_wal
                    SET phase = 'failed', last_error_code = 'superseded-by-delete',
                        last_error_message = 'Superseded by delete intent', updated_at = ?
                    WHERE vault_id = ? AND object_id = ?
                      AND phase IN ('prepared', 'committed') AND operation_type IN ('createFile','modifyContent','createDir')
                      AND retry_count=0
                      AND EXISTS (SELECT 1 FROM sync_namespace_acceptances a WHERE a.operation_id=sync_operations_wal.operation_id
                        AND a.vault_id=sync_operations_wal.vault_id AND a.object_id=sync_operations_wal.object_id
                        AND a.source_stable_id IS sync_operations_wal.source_stable_id AND a.current_target_path=sync_operations_wal.target_path
                        AND a.attempted=0 AND a.state IN ('prepared','committed'))
                      AND EXISTS (SELECT 1 FROM sync_tombstones t JOIN sync_items i ON i.vault_id=t.vault_id AND i.object_id=t.object_id
                        WHERE t.vault_id=sync_operations_wal.vault_id AND t.object_id=sync_operations_wal.object_id
                          AND t.remote_path=sync_operations_wal.target_path AND i.remote_path=t.remote_path
                          AND i.sync_status IN ('pendingDelete','deleted'));
                    """)
                stmt.bindDouble(now, at: 1)
                stmt.bindText(vid, at: 2)
                stmt.bindText(objectId, at: 3)
                guard stmt.step() == SQLiteStatement.doneCode else {
                    throw DatabaseError.stepFailed(sql: "UPDATE sync_operations_wal supersede pending (delete execution)", code: 0, message: "step did not return DONE")
                }
                // Unknown or independently attempted operations remain a
                // barrier. Do not remove their legacy mirrors or delete data.
                let unsafe=try SQLiteStatement(db:handle,sql:"""
                    SELECT 1 FROM sync_operations_wal w WHERE w.vault_id=? AND w.object_id=?
                      AND w.operation_type<>'delete' AND w.phase<>'succeeded'
                      AND (w.phase<>'cancelled' OR EXISTS (SELECT 1 FROM sync_namespace_acceptances a
                        WHERE a.operation_id=w.operation_id AND a.vault_id=w.vault_id AND a.state NOT IN ('confirmed','cancelled')))
                      AND NOT (w.phase='failed' AND w.last_error_code='superseded-by-delete' AND w.retry_count=0
                        AND EXISTS(SELECT 1 FROM sync_namespace_acceptances a WHERE a.operation_id=w.operation_id AND a.vault_id=w.vault_id
                          AND a.object_id=w.object_id AND a.source_stable_id IS w.source_stable_id AND a.current_target_path=w.target_path
                          AND a.state='cancelled' AND a.attempted=0))
                    LIMIT 1;
                    """)
                unsafe.bindText(vid,at:1);unsafe.bindText(objectId,at:2)
                guard unsafe.step()==SQLiteStatement.doneCode else {throw SyncError.operationFailed("Directory deletion awaits unresolved WAL mutation")}

            }
        }
    }

    private func listDirectoryForDeletion(_ path: String, storageClient: StorageClient) async throws -> [StorageResource]? {
        do { return try await storageClient.listDirectory(path: path) }
        catch {
            if isDeletionNotFound(error) { return nil }
            throw error
        }
    }

    /// Reclaim exactly one snapshotted Cryptomator content directory. The parent
    /// entry is deliberately handled separately by CryptomatorFormat.deleteItem.
    /// No recursive DELETE is sent to actualDirPath: only its known dirid.c9r is
    /// removed, the listing must then be empty, and the empty collection itself
    /// is conditionally removed. Any unknown/concurrent object blocks the parent.
    private func deleteEncryptedDirectoryContent(directoryId: String,
                                                  vfs: SyncVaultAccess,
                                                  storageClient: StorageClient) async throws {
        guard let contentPath = try vfs.encryptedDirectoryContentPath(directoryId: directoryId), !contentPath.isEmpty else {
            throw StorageError.indeterminateMutation("Encrypted content directory path is unavailable")
        }
        let pointerPath = contentPath + "/dirid.c9r"
        guard let initial = try await listDirectoryForDeletion(contentPath, storageClient: storageClient) else {
            return // The exact content collection is already absent.
        }
        let sidecarName = "dirid.c9r"
        guard initial.count <= 1, initial.allSatisfy({
            !$0.isDirectory && $0.displayName.trimmingCharacters(in: CharacterSet(charactersIn: "/")) == sidecarName
        }) else {
            throw StorageError.indeterminateMutation("Encrypted content directory contains an object outside the persisted deletion snapshot")
        }
        if let pointer = initial.first {
            let resolution = try await deletionRevision(remotePath: pointerPath, baseline: pointer.etag, storageClient: storageClient)
            if !resolution.alreadyAbsent {
                do { try await StorageContentVerification.deleteSingleWriterResource(storage: storageClient, path: pointerPath, expectedETag: resolution.revision, isDirectory: false) }
                catch { if !isDeletionNotFound(error) { throw error } }
            }
        }
        guard let remaining = try await listDirectoryForDeletion(contentPath, storageClient: storageClient) else {
            return // Deleting the last child may also remove the collection on some backends.
        }
        guard remaining.isEmpty else {
            throw StorageError.indeterminateMutation("Encrypted content directory changed during deletion")
        }
        guard let collection = try await currentResourceForDeletion(contentPath, storageClient: storageClient) else { return }
        guard collection.isDirectory else {
            throw StorageError.indeterminateMutation("Encrypted content directory was replaced by a non-directory")
        }
        // The listing above proved this collection is empty, so an unconditional
        // unlink is safe; requiring a strong collection tag here would reject
        // servers that legally omit one (RFC 4918 §8.6).
        let revision = StorageContentVerification.collectionDeletionETag(collection.etag)
        do { try await storageClient.delete(path: contentPath, expectedETag: revision) }
        catch { if !isDeletionNotFound(error) { throw error } }
    }

    private func assertNoNewDirectoryDescendants(directoryId: String, snapshotIds: Set<String>) throws {
        let currentIds = Set(try metadataStore.directoryDescendantsPersistent(forDirectoryId: directoryId).map(\.fileId))
        guard currentIds.isSubset(of: snapshotIds) else {
            throw SyncError.operationFailed("Directory deletion snapshot changed; retrying with the new descendant paths")
        }
    }

    /// Delete only entries explicitly present in the persistent parent_id snapshot.
    /// No d/ scan, no remote enumeration of descendants, and no FP-callback network
    /// loop. Every retry starts before the parent entry DELETE, so a missing parent
    /// can never authorize skipping remaining children.
    private func deleteEncryptedDirectoryDescendants(directoryId: String,
                                                      queueItem: SyncQueueItem,
                                                      vfs: SyncVaultAccess,
                                                      storageClient: StorageClient) async throws {
        let descendants = try metadataStore.directoryDescendantsPersistent(forDirectoryId: directoryId)
        let snapshotIds = Set(descendants.map(\.fileId))
        let root = try metadataStore.getMetadataPersistent(fileId: directoryId)
        let mutationScope = (root.map { [$0] } ?? []) + descendants
        try cancelUnstartedMutations(fileIds: Set(mutationScope.map(\.fileId)), excluding: queueItem.id)
        let expectedVault = vfs.vaultId

        for snapshot in descendants {
            try Task.checkCancellation()
            let current = try metadataStore.getMetadataPersistent(fileId: snapshot.fileId)
            let status = current?.syncStatus ?? snapshot.syncStatus
            let remotePath = current?.remotePath?.isEmpty == false ? current?.remotePath : snapshot.remotePath
            if status == .localOnly {
                // A failed create may have left only the distributed content
                // collection behind even though no parent entry was accepted.
                // Reclaim that exact empty collection, but never unlink or
                // confirm a localOnly parent entry as remotely deleted.
                if snapshot.isDirectory {
                    try await deleteEncryptedDirectoryContent(directoryId: snapshot.fileId,
                                                               vfs: vfs, storageClient: storageClient)
                }
                try recordTombstone(objectId: snapshot.fileId, name: snapshot.name,
                                    remotePath: remotePath ?? "", baseEtag: snapshot.etag,
                                    remoteConfirmed: false)
                continue
            }
            guard let remotePath, !remotePath.isEmpty else {
                throw StorageError.indeterminateMutation("Encrypted directory deletion snapshot has no remote path")
            }
            // etag tracks our confirmed bytes and advances when an accepted in-flight
            // upload commits. Prefer the immutable deletion baseline otherwise; do not
            // chase a newer remoteETag observed after the user authorized deletion.
            let hadPendingUpload = snapshot.syncStatus == .pendingUpload || snapshot.syncStatus == .uploading || snapshot.syncStatus == .partialUpload
            let baseline = hadPendingUpload ? (current?.etag ?? snapshot.etag ?? snapshot.remoteETag) : (snapshot.etag ?? snapshot.remoteETag)
            let resolution = try await deletionRevision(remotePath: remotePath, baseline: baseline,
                                                        storageClient: storageClient,
                                                        requiresStrongTag: !snapshot.isDirectory)
            if snapshot.isDirectory {
                // The distributed content directory must be reclaimed even when
                // the parent entry vanished in an earlier attempt. Confirmation
                // below covers both physical locations, never just the unlink.
                try await deleteEncryptedDirectoryContent(directoryId: snapshot.fileId,
                                                           vfs: vfs, storageClient: storageClient)
            }
            if !resolution.alreadyAbsent {
                do {
                    try await vfs.deleteRemoteItem(remotePath: remotePath,
                                                   directoryId: snapshot.isDirectory ? snapshot.fileId : nil,
                                                   expectedETag: resolution.revision)
                    guard vfs.vaultId == expectedVault else {
                        throw SyncError.operationFailed("The vault changed during directory descendant deletion")
                    }
                } catch {
                    if !isDeletionNotFound(error) { throw error }
                }
            }
            // This flag describes this exact physical entry only. It must not be
            // inferred from the parent's logical unreachability.
            try recordTombstone(objectId: snapshot.fileId, name: snapshot.name,
                                remotePath: remotePath, baseEtag: baseline,
                                remoteConfirmed: true)
            try confirmExactRemoteDeletion(objectId: snapshot.fileId)
        }

        // Catch mutations accepted while the network loop was in progress, and
        // make sure a newly introduced child is handled by the next persisted retry.
        try cancelUnstartedMutations(fileIds: Set(mutationScope.map(\.fileId)), excluding: queueItem.id)
        try assertNoNewDirectoryDescendants(directoryId: directoryId, snapshotIds: snapshotIds)
        // The root's own d/<hash> directory is reclaimed only after every
        // descendant and before its parent entry. A second persistent mutation
        // pass closes operations accepted during the root enumeration/deletes.
        try await deleteEncryptedDirectoryContent(directoryId: directoryId,
                                                   vfs: vfs, storageClient: storageClient)
        try cancelUnstartedMutations(fileIds: Set(mutationScope.map(\.fileId)), excluding: queueItem.id)
        try assertNoNewDirectoryDescendants(directoryId: directoryId, snapshotIds: snapshotIds)
    }

    /// Historical or structurally unsafe proof is intentionally infrequent.
    /// An exact incremental traversal already journals each attempted action and
    /// independently verifies absence on recovery, so a lost transport response
    /// can be checked promptly without weakening any identity or structure guard.
    func deletionProofDelay(for error: Error, operationId: String? = nil) -> TimeInterval {
        var interval: TimeInterval = 300
        if SingleWriterDeletionFailure.isTransientProofError(error), let operationId,
           (try? isSingleWriterDeletionPlan(operationId)) == true { interval = 8 }
        return max(interval, getStorageClient()?.retryAfter(for: error) ?? 0)
    }

    func isSingleWriterDeletionPlan(_ operationId: String) throws -> Bool {
        guard let db = syncDatabase, let vaultId else { return false }
        let q = try SQLiteStatement(db: db.getHandle(), sql: "SELECT intent_json FROM sync_directory_delete_plans WHERE vault_id=? AND (operation_id=? OR legacy_item_id=?);")
        q.bindText(vaultId, at: 1); q.bindText(operationId, at: 2); q.bindText(operationId, at: 3)
        let step = q.step(); if step == SQLiteStatement.doneCode { return false }
        guard step == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot inspect exact traversal plan") }
        let intent = try JSONDecoder().decode(SyncDirectoryDeleteAcceptance.self, from: Data(q.columnText(at: 0).utf8))
        return intent.singleWriterTraversal == true && intent.snapshot.vaultId == vaultId
    }

    /// Historical retries predate durable delete proof. A directory retry or
    /// an explicit uncertain outcome must be observed, not sent again.
    func historicalDeletionNeedsProof(_ item: SyncQueueItem, directory: Bool? = nil) -> Bool {
        guard Self.isDeletionOperation(item.operation) else { return false }
        let message = item.lastError?.lowercased() ?? ""
        if message.contains("delete-proof-required") || message.contains("directory delete must be checked") ||
            message.contains("indeterminate") || message.contains("outcome unverified") { return true }
        guard item.retryCount > 0 else { return false }
        if let directory { return directory }
        if case .deleteItem(_, _, let isDirectory, _, _) = item.operation { return isDirectory }
        return (try? metadataStore.getMetadataPersistent(fileId: item.operation.fileId))?.isDirectory ?? true
    }

    /// Match the actual persisted reverse link, never a same-path heuristic.
    func legacyDeleteWALTwin(for item: SyncQueueItem) throws -> SyncWALCompletion? {
        guard Self.isDeletionOperation(item.operation), let db = syncDatabase, let vaultId,
              let operationId = try queue.walOperationId(forLegacyItem: item.id) else { return nil }
        let stmt = try SQLiteStatement(db: try db.getHandle(), sql: "SELECT object_id, generation, operation_type, target_path, source_stable_id FROM sync_operations_wal WHERE operation_id = ? AND vault_id = ?;")
        stmt.bindText(operationId, at: 1); stmt.bindText(vaultId, at: 2)
        let code = stmt.step()
        if code == SQLiteStatement.doneCode { return nil }
        guard code == SQLiteStatement.rowCode, stmt.columnText(at: 0) == item.operation.fileId,
              stmt.columnText(at: 2) == "delete", stmt.columnOptionalText(at: 4) == item.sourceStableId else {
            throw SyncError.operationFailed("Linked deletion identity is unverified")
        }
        let target: String
        switch item.operation {
        case .delete(_, let path), .deleteItem(_, let path, _, _, _): target = path
        default: return nil
        }
        guard stmt.columnText(at: 3) == target else { throw SyncError.operationFailed("Linked deletion target changed") }
        return SyncWALCompletion(operationId: operationId, objectId: item.operation.fileId,
                                 generationId: stmt.columnText(at: 1), operationType: "delete")
    }

    func linkedWALDeleteNeedsProof(_ item: SyncQueueItem) throws -> Bool {
        guard Self.isDeletionOperation(item.operation), let db = syncDatabase, let vaultId else { return false }
        if let operationId = try queue.walOperationId(forLegacyItem: item.id) {
            _ = try legacyDeleteWALTwin(for: item)
            let stmt = try SQLiteStatement(db: try db.getHandle(), sql: "SELECT phase, retry_count FROM sync_operations_wal WHERE operation_id = ? AND vault_id = ?;")
            stmt.bindText(operationId, at: 1); stmt.bindText(vaultId, at: 2)
            let code = stmt.step()
            if code == SQLiteStatement.doneCode { return false }
            guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot verify linked deletion phase") }
            return stmt.columnText(at: 0) != "committed" || stmt.columnInt64(at: 1) > 0
        }
        // An old unlinked peer is evidence of uncertainty only. Never select it
        // as a mirror or complete it by guessing a path/object correspondence.
        // processWALItem also uses a synthetic SyncQueueItem whose id is
        // already the claimed WAL operationId. It cannot be its own peer.
        let stmt = try SQLiteStatement(db: try db.getHandle(), sql: "SELECT 1 FROM sync_operations_wal WHERE vault_id=? AND object_id=? AND operation_id != ? AND operation_type='delete' AND \(SyncGenerationCommitter.unresolvedWALPredicate) LIMIT 1;")
        stmt.bindText(vaultId, at: 1); stmt.bindText(item.operation.fileId, at: 2)
        stmt.bindText(item.id, at: 3)
        let code = stmt.step()
        if code == SQLiteStatement.rowCode { return true }
        guard code == SQLiteStatement.doneCode else { throw SyncError.operationFailed("Cannot inspect historical deletion peer") }
        return false
    }

    private func deletionTarget(_ operation: SyncOperation) -> String? {
        switch operation {
        case .delete(_, let path), .deleteItem(_, let path, _, _, _): return path
        default: return nil
        }
    }

    /// A known directory mutation can partially commit, even with a strong
    /// collection tag. Uncertain transport outcomes require exact absence proof.
    func deletionFailureNeedsProof(_ operation: SyncOperation, error: Error, directory: Bool? = nil) -> Bool {
        guard Self.isDeletionOperation(operation) else { return false }
        if StorageContentVerification.deletionOutcomeIsUncertain(error) { return true }
        if Self.isAuthError(error) || Self.isLockError(error) { return false }
        let isDirectory: Bool
        if let directory { isDirectory = directory }
        else if case .deleteItem(_, _, let value, _, _) = operation { isDirectory = value }
        else { isDirectory = (try? metadataStore.getMetadataPersistent(fileId: operation.fileId))?.isDirectory ?? true }
        return isDirectory
    }

    func assertNoDeletionProofMutations(item: SyncQueueItem, descendants: [FileMetadata],
                                        legacyItemId: String?, walOperationId: String? = nil) throws {
        let scope = Set([item.operation.fileId] + descendants.map(\.fileId))
        let exclusion = legacyItemId ?? item.id
        let queued = try queue.itemsForFilesPersistent(fileIds: scope, excludeId: exclusion)
        guard !queued.contains(where: {
            if case .download = $0.operation { return false }
            if Self.isDeletionOperation($0.operation), $0.operation.fileId == item.operation.fileId,
               $0.sourceStableId == item.sourceStableId, deletionTarget($0.operation) == deletionTarget(item.operation) {
                return false // read-only peer, not a linked completion
            }
            return true
        }) else {
            throw SyncError.operationFailed("Deletion proof is waiting for an accepted local mutation")
        }
        guard let db = syncDatabase, let vaultId else { return }
        let linked = try queue.walOperationId(forLegacyItem: exclusion)
        let stmt = try SQLiteStatement(db: try db.getHandle(), sql: "SELECT operation_id, object_id, operation_type, target_path, source_stable_id FROM sync_operations_wal WHERE vault_id = ? AND \(SyncGenerationCommitter.unresolvedWALPredicate);")
        stmt.bindText(vaultId, at: 1)
        while true {
            let code = stmt.step()
            if code == SQLiteStatement.doneCode { break }
            guard code == SQLiteStatement.rowCode else { throw SyncError.operationFailed("Cannot verify deletion mutation dependencies") }
            let op = stmt.columnText(at: 0)
            if op != item.id && op != linked && op != walOperationId && scope.contains(stmt.columnText(at: 1)) {
                if stmt.columnText(at: 2) == "delete", stmt.columnText(at: 1) == item.operation.fileId,
                   stmt.columnText(at: 3) == deletionTarget(item.operation), stmt.columnOptionalText(at: 4) == item.sourceStableId {
                    continue // independent peer can perform its own absence proof
                }
                throw SyncError.operationFailed("Deletion proof is waiting for an accepted WAL mutation")
            }
        }
    }

    /// A newly captured settled-file stable owner is retired when the provider
    /// removes its local index. Only its exact persisted deletion authority and
    /// absence of a replacement local key may permit the existing worker/proof
    /// path. An unknown or different stable identity never falls back to a key.
    func matchesAcceptedDeletionOwner(_ item: SyncQueueItem, walOperationId: String? = nil) throws -> Bool {
        do { return try resolveAcceptedItemIdentifier(fileId:item.operation.fileId,sourceStableId:item.sourceStableId)==item.operation.fileId }
        catch ItemIdentityError.retired {
            guard case .deleteItem(let objectId,let path,false,nil,let operationVault)=item.operation,
                  let stable=item.sourceStableId, let db=syncDatabase,let vaultId,
                  let vfs=activeVFS,vfs.isEncrypted,vfs.vaultId==vaultId,operationVault==vaultId,
                  try !vfs.hasIndependentItemKey(objectId) else { return false }
            let linked=try queue.walOperationId(forLegacyItem:item.id)
            if let linked,let walOperationId,linked != walOperationId {return false}
            let op=walOperationId ?? linked ?? item.id
            let proof=try SQLiteStatement(db:db.getHandle(),sql:"""
                SELECT 1 FROM sync_namespace_acceptances a JOIN sync_operations_wal w
                  ON w.operation_id=a.operation_id AND w.vault_id=a.vault_id AND w.object_id=a.object_id
                  AND w.source_stable_id=a.source_stable_id
                WHERE a.vault_id=? AND a.operation_id=? AND a.object_id=? AND a.source_stable_id=?
                  AND a.operation_type='delete' AND a.accepted_target_path=? AND a.current_target_path=?
                  AND a.state NOT IN ('cancelled','prepared') AND w.operation_type='delete' AND w.target_path=?
                  AND (a.legacy_item_id IS NULL OR a.legacy_item_id=? OR a.operation_id=?);
                """)
            proof.bindText(vaultId,at:1);proof.bindText(op,at:2);proof.bindText(objectId,at:3);proof.bindText(stable,at:4)
            proof.bindText(path,at:5);proof.bindText(path,at:6);proof.bindText(path,at:7);proof.bindText(item.id,at:8);proof.bindText(item.id,at:9)
            return try proof.step()==SQLiteStatement.rowCode
        }
    }

    func validateDeletionProofLocalScope(_ item: SyncQueueItem, snapshot: DeletionProofSnapshot,
                                         legacyItemId: String?, walOperationId: String?, replayingReceipt: Bool) throws {
        let root = try metadataStore.getMetadataPersistent(fileId: item.operation.fileId)
        if !replayingReceipt || root != nil {
            guard root == snapshot.root,
                  try matchesAcceptedDeletionOwner(item,walOperationId:walOperationId) else {
                throw SyncError.operationFailed("Deletion proof local identity changed")
            }
        }
        let current = snapshot.isDirectory ? try metadataStore.directoryDescendantsPersistent(forDirectoryId: item.operation.fileId) : []
        if replayingReceipt {
            guard current.allSatisfy({ snapshot.descendants.contains($0) }) else {
                throw SyncError.operationFailed("Accepted deletion proof has new descendants")
            }
        } else {
            guard current == snapshot.descendants else { throw SyncError.operationFailed("Deletion proof descendants changed") }
        }
        try assertNoDeletionProofMutations(item: item, descendants: current, legacyItemId: legacyItemId, walOperationId: walOperationId)
    }

    /// No remote mutation, no follow-the-current-path fallback. A persisted
    /// intent can retire only when the same accepted object and each exact
    /// Cryptomator physical location are independently shown absent.
    func proveDeletionAbsent(_ item: SyncQueueItem, directory: Bool? = nil,
                             legacyItemId: String? = nil) async throws -> QueueResult? {
        try validate(item)
        if let cancelled = try localOnlyAcceptedDeletionResult(item) { return cancelled }
        let context = contextLock.withLock { (storageClient, configuredVFS) }
        guard let storage = context.0 else { return nil }
        let vfs = context.1
        let path: String
        let directoryId: String?
        let knownDirectory: Bool?
        switch item.operation {
        case .delete(_, let remotePath):
            path = remotePath; directoryId = nil; knownDirectory = directory
        case .deleteItem(_, let remotePath, let isDirectory, let id, let operationVault):
            guard vfs == nil || vfs?.vaultId == operationVault else { return nil }
            path = remotePath; directoryId = id; knownDirectory = isDirectory
        default: return nil
        }
        guard !path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty else { return nil }
        if let cutoff = LegacyWebDAVPathReview.cutoff, item.createdAt.timeIntervalSince1970 < cutoff,
           storage.legacyAbsolutePathAmbiguous(path) { return nil }

        let objectId = item.operation.fileId
        let exclusion = legacyItemId ?? item.id
        func acceptedMetadata() throws -> FileMetadata? {
            guard try matchesAcceptedDeletionOwner(item) else {
                throw SyncError.operationFailed("Deletion ownership changed; proof retained")
            }
            let metadata = try metadataStore.getMetadataPersistent(fileId: objectId)
            if let metadata, let remote = metadata.remotePath, !remote.isEmpty, remote != path {
                throw SyncError.operationFailed("Deletion target path changed; proof retained")
            }
            return metadata
        }
        let metadata = try acceptedMetadata()
        let isDirectory = knownDirectory ?? metadata?.isDirectory
        guard let isDirectory else { return nil }
        if let metadata, metadata.isDirectory != isDirectory { return nil }
        let absentInterrupted:Bool
        if let accepted=try acceptedFileDeletion(item:item) {
            absentInterrupted=try await confirmInterruptedUploadAbsence(accepted,storage:storage,vfs:vfs)
        } else {absentInterrupted=false}
        if !absentInterrupted {
            let baseline:String?
            if Self.shortenedFileWrapper(path) != nil,let accepted=try acceptedFileDeletion(item:item) { baseline=try exactAcceptedDeletionRevision(accepted) }
            else { baseline=Self.shortenedFileWrapper(path) != nil ? item.expectedETag : (item.expectedETag ?? metadata?.etag ?? metadata?.remoteETag) }
            guard try await provenRemoteDeletionAbsent(path: path, baseline: baseline, storage: storage, vfs: vfs,
                  knownUnusedStage: try acceptedShortenedStageUnused(item)) else { return nil }
        }

        let descendants = isDirectory ? try metadataStore.directoryDescendantsPersistent(forDirectoryId: directoryId ?? objectId) : []
        try assertNoDeletionProofMutations(item: item, descendants: descendants, legacyItemId: legacyItemId)
        if vfs?.isEncrypted == true && isDirectory {
            guard let vfs else { return nil }
            let root = directoryId ?? objectId
            let allDirectories = [root] + descendants.filter(\.isDirectory).map(\.fileId)
            for id in allDirectories {
                guard let content = try vfs.encryptedDirectoryContentPath(directoryId: id), !content.isEmpty,
                      try await currentResourceForDeletion(content, storageClient: storage) == nil else { return nil }
            }
            for child in descendants {
                if child.syncStatus == .localOnly && child.remotePath == nil { continue }
                guard let remote = child.remotePath, !remote.isEmpty,
                      try await provenRemoteDeletionAbsent(path: remote, baseline: child.etag ?? child.remoteETag, storage: storage, vfs: vfs) else { return nil }
            }
            guard try metadataStore.directoryDescendantsPersistent(forDirectoryId: root) == descendants else { return nil }
        } else if directoryId != nil { return nil } // encrypted context unavailable

        guard contextLock.withLock({ storageClient === storage && configuredVFS === vfs }),
              try acceptedMetadata() == metadata else { return nil }
        var result = QueueResult()
        result.deleted = true
        result.remotePath = path
        let proof = DeletionProofSnapshot(root: metadata, descendants: descendants, isDirectory: isDirectory)
        result.deletionProof = proof
        try validateDeletionProofLocalScope(item, snapshot: proof, legacyItemId: legacyItemId,
                                           walOperationId: nil, replayingReceipt: false)
        return result
    }

    /// Worker schedulers call this before claiming a mutation so local namespace
    /// contention does not consume network retries or become an authentication error.
    func queuedNamespaceAdmission(_ item: SyncQueueItem) throws -> (any SyncNamespaceAdmission)? {
        if try historicalDeletionNeedsProof(item) || linkedWALDeleteNeedsProof(item) { return nil }
        let vfs = contextLock.withLock({ configuredVFS })
        // A shared consumer may have a storage connection but not the
        // accepted vault's exact hidden-owner projection. Defer before claim:
        // it is a local admission condition, not a failed remote DELETE;
        // otherwise the host can consume retry/backoff slots ahead of Finder.
        if Self.isDeletionOperation(item.operation), let deletion = try acceptedFileDeletion(item: item) {
            guard let vfs, vfs.vaultId == deletion.vaultId, vfs.isEncrypted,
                  try vfs.isHiddenFileDeletion(objectId: deletion.objectId, stableId: deletion.stableId) else {
                throw SyncError.operationFailed("File deletion awaits its exact unlocked vault owner")
            }
        }
        // A shared queue can be observed by a host process that has storage
        // configured but no unlocked VFS. A journaled encrypted MOVE is not
        // eligible for that consumer: defer before claim/attempt so the
        // domain extension can retain the lease and perform the exact proof.
        if case .move = item.operation {
            if let movement=try acceptedDirectoryMove(item:item) {
                guard let typed=vfs as? any DirectoryMoveVaultAccess,typed.isEncrypted,
                      typed.vaultId==movement.projection.vaultId else {
                    throw SyncError.operationFailed("Directory MOVE awaits its unlocked vault provider")
                }
                return try typed.acquireDirectoryMoveAdmission(movement.projection,deletePermit:try directoryDeletionMovePermit(item:item))
            }
            if let movement=try acceptedFileMove(item:item) {
                guard let vfs,vfs.isEncrypted,vfs.vaultId==movement.vaultId else {
                    throw SyncError.operationFailed("File MOVE awaits its unlocked vault provider")
                }
            }
        }
        guard let vfs,vfs.isEncrypted else { return nil }
        let deleteMovePermit=try directoryDeletionMovePermit(item:item)
        if let permit=deleteMovePermit {
            guard let typed=vfs as? any DirectoryTimelineVaultAccess,let stable=item.sourceStableId else {throw SyncError.operationFailed("File MOVE deletion-predecessor provider unavailable")}
            return try typed.acquireDirectoryDeletionMoveAdmission(operation:item.operation,sourceStableId:stable,permit:permit)
        }
        if let permit = try directoryPredecessorPermit(item:item) {
            guard let typed = vfs as? any DirectoryTimelineVaultAccess, let stable=item.sourceStableId else {
                throw SyncError.operationFailed("Directory predecessor requires exact namespace admission provider")
            }
            return try typed.acquireDirectoryPredecessorAdmission(operation:item.operation,sourceStableId:stable,permit:permit)
        }
        if let permit=try directoryMovePredecessorPermit(item:item) {
            guard let typed=vfs as? any DirectoryMoveVaultAccess,let stable=item.sourceStableId else {throw SyncError.operationFailed("Directory MOVE predecessor provider unavailable")}
            return try typed.acquireDirectoryMovePredecessorAdmission(operation:item.operation,sourceStableId:stable,permit:permit)
        }
        return try vfs.acquireQueuedNamespaceAdmission(operation: item.operation, sourceStableId: item.sourceStableId)
    }

    func processQueueItem(_ item: SyncQueueItem, namespaceAdmission: (any SyncNamespaceAdmission)? = nil) async throws -> QueueResult {
        try validate(item)
        if let cancelled = try localOnlyAcceptedDeletionResult(item) { return cancelled }
        if let result = try await executeAcceptedDirectoryDeletionIfPresent(item, namespaceAdmission: namespaceAdmission) { return result }
        if try historicalDeletionNeedsProof(item) || linkedWALDeleteNeedsProof(item) {
            try await resumeShortenedDeletionIfJournaled(item)
            guard let result = try await proveDeletionAbsent(item) else {
                throw StorageError.indeterminateMutation("Historical delete requires exact absence verification")
            }
            return result
        }
        let snapshot = contextLock.withLock { (storageClient, configuredVFS) }
        guard let storageClient = snapshot.0 else { throw SyncError.storageNotConfigured }
        let vfs = snapshot.1
        // Recovery/tests may invoke this entry directly. The ordinary schedulers
        // own admission from before claim through the durable completion commit.
        let ownedAdmission = namespaceAdmission == nil ? try queuedNamespaceAdmission(item) : nil
        defer { ownedAdmission?.release() }
        let effectiveAdmission = namespaceAdmission ?? ownedAdmission
        // The old WebDAV resolver accepted both absolute and logical paths.
        // Old pending intents carrying its base prefix are ambiguous. Preserve
        // payload and WAL row for explicit review, never retarget automatically.
        if let cutoff = LegacyWebDAVPathReview.cutoff,
           item.createdAt.timeIntervalSince1970 < cutoff {
            let paths: [String]
            switch item.operation {
            case .upload(_,_,let path), .download(_,let path,_), .delete(_,let path),
                 .createDirectory(_,_,_,let path), .encryptedCreateDirectory(_,_,_,let path,_),
                 .deleteItem(_,let path,_,_,_): paths=[path]
            case .move(_,let source,let target): paths=[source,target]
            case .encryptedUpload: paths=[]
            }
            if paths.contains(where:storageClient.legacyAbsolutePathAmbiguous) {
                throw StorageError.indeterminateMutation("Legacy WebDAV path requires review; queued data retained")
            }
        }
        var result = QueueResult()
        switch item.operation {
        case .upload(let fileId, let localPath, let remotePath):
            guard fileManager.fileExists(atPath: localPath) else { throw SyncError.operationFailed("Pending upload content is missing") }
            let fileName = URL(fileURLWithPath: remotePath).lastPathComponent
            let relativePath = resolveRelativePath(fileId: fileId, name: fileName, remotePath: remotePath)
            let cleartextSize = (try? fileManager.attributesOfItem(atPath: localPath)[.size] as? Int64) ?? 0
            
            let transfer = LiveTransfer(
                fileId: fileId,
                fileName: fileName,
                relativePath: relativePath,
                vaultId: vaultId,
                totalBytes: cleartextSize,
                kind: .uploading, operationId: item.id, stableId: item.sourceStableId
            )
            result.liveTransfer = transfer
            
            var lastUploadProgress: Double = 0.0
            var lastUploadTime = Date()
            let uploadProgress: (Double) -> Void = { fraction in
                let completed = Int64(fraction * Double(cleartextSize))
                transfer.update(completed)
                let now = Date()
                if fraction >= 1.0 || ((fraction - lastUploadProgress) >= 0.05 && now.timeIntervalSince(lastUploadTime) >= 0.25) {
                    lastUploadProgress = fraction
                    lastUploadTime = now
                    // Progress is in-memory plus an exact queue-row heartbeat.
                    // Persistent metadata belongs to the receipt commit: S may have
                    // moved and a genuinely new object may already own this path key.
                    try? self.queue.touchStartedAt(id: item.id)
                }
            }
            do {
                if let expectedETag = item.expectedETag {
                    result.etag = try await storageClient.uploadFile(localURL: URL(fileURLWithPath: localPath), to: remotePath, expectedETag: expectedETag, progress: uploadProgress)
                } else {
                    result.etag = try await storageClient.uploadFile(localURL: URL(fileURLWithPath: localPath), to: remotePath, mode: .createIfAbsent, progress: uploadProgress)
                }
            } catch let attempt as StorageUploadAttemptError {
                throw UploadAttemptError(underlying: attempt.underlying)
            } catch {
                // Protocol fakes and older backends may not carry the explicit
                // boundary. Preserve their established ambiguous-error behavior,
                // but never convert a definitive response or local validation miss.
                if Self.isDefinitiveUploadRejection(error) { throw error }
                if StorageContentVerification.mayHaveCommitted(error)
                    || error is CancellationError || Task.isCancelled {
                    throw UploadAttemptError(underlying: error)
                }
                throw error
            }
            result.remotePath = remotePath
            result.stagedPath = stagedPath(localPath)
            // Remote-only until commitCompletedOperation persists its receipt.
            // Final metadata, including the accepted size/mtime, is committed by
            // finalizeCompletion after stable-identity reconciliation.
        case .encryptedUpload(let fileId, let name, let parentId, let localPath, let operationVault):
            guard let vfs, vfs.isEncrypted, vfs.vaultId == operationVault else { throw SyncError.operationFailed("The target encrypted vault is not unlocked") }
            guard fileManager.fileExists(atPath: localPath) else { throw SyncError.operationFailed("Pending upload content is missing") }
            let relativePath = resolveRelativePath(fileId: fileId, name: name, parentId: parentId)
            let cleartextSize = (try? fileManager.attributesOfItem(atPath: localPath)[.size] as? Int64) ?? 0
            
            let transfer = LiveTransfer(
                fileId: fileId,
                fileName: name,
                relativePath: relativePath,
                vaultId: operationVault,
                totalBytes: cleartextSize,
                kind: .uploading, operationId: item.id, stableId: item.sourceStableId
            )
            result.liveTransfer = transfer
            
            var lastEncUploadProgress: Double = 0.0
            var lastEncUploadTime = Date()
            let uploaded: VirtualFileItem
            do {
                uploaded = try await vfs.uploadFileForSync(localURL: URL(fileURLWithPath: localPath), name: name, parentId: parentId, expectedETag: item.expectedETag) { fraction in
                    let completed = Int64(fraction * Double(cleartextSize))
                    transfer.update(completed)
                    let now = Date()
                    if fraction >= 1.0 || ((fraction - lastEncUploadProgress) >= 0.05 && now.timeIntervalSince(lastEncUploadTime) >= 0.25) {
                        lastEncUploadProgress = fraction
                        lastEncUploadTime = now
                        // Persistent metadata belongs to the receipt commit. During an
                        // in-flight S→M and subsequent reuse of S, writing through this
                        // captured key could otherwise mark a genuinely new object uploading.
                        try? self.queue.touchStartedAt(id: item.id)
                    }
                }
            } catch let attempt as StorageUploadAttemptError {
                throw UploadAttemptError(underlying: attempt.underlying)
            }
            // The content request has returned successfully. A later local vault
            // validation failure is therefore ambiguous and requires exact proof.
            guard vfs.vaultId == operationVault else {
                throw UploadAttemptError(underlying: SyncError.operationFailed("The vault changed during upload; the original edit is retained"))
            }
            // 本地换键延迟到持久 completion receipt 落盘之后；此处只返回远端成功结果。
            result.etag = uploaded.etag
            result.remotePath = uploaded.remotePath
            result.replacement = uploaded
            result.stagedPath = stagedPath(localPath)
            // Do not write through uploaded.id here: T==S may now belong to a new
            // logical object. finalizeCompletion verifies receipt ownership first.
        case .download(let fileId, let remotePath, let localPath):
            let url = URL(fileURLWithPath: localPath)
            let fileName = url.lastPathComponent
            let relativePath = resolveRelativePath(fileId: fileId, name: fileName, remotePath: remotePath)
            let totalSize = metadataStore.getMetadata(fileId: fileId)?.size ?? 0
            
            let transfer = LiveTransfer(
                fileId: fileId,
                fileName: fileName,
                relativePath: relativePath,
                vaultId: vaultId,
                totalBytes: totalSize,
                kind: .downloading, operationId: item.id, stableId: item.sourceStableId
            )
            result.liveTransfer = transfer
            
            try fileManager.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            var lastDownloadProgress: Double = 0.0
            var lastDownloadTime = Date()
            result.etag = try await storageClient.downloadFile(path: remotePath, to: url, expectedETag: item.expectedETag) { fraction in
                let completed = Int64(fraction * Double(totalSize))
                transfer.update(completed)
                let now = Date()
                if fraction >= 1.0 || ((fraction - lastDownloadProgress) >= 0.05 && now.timeIntervalSince(lastDownloadTime) >= 0.25) {
                    lastDownloadProgress = fraction
                    lastDownloadTime = now
                    try? self.metadataStore.mutateMetadata(fileId: fileId) { metadata in
                        metadata.downloadProgress = fraction
                        metadata.syncStatus = .downloading
                    }
                }
            }
            try metadataStore.mutateMetadata(fileId: fileId) { metadata in
                metadata.localPath = localPath
                metadata.downloadProgress = 1
                metadata.syncStatus = .downloading
            }
            result.remotePath = remotePath
        case .delete(let fileId, let remotePath):
            if let accepted = try acceptedFileDeletion(item: item) {
                guard let vfs, try vfs.isHiddenFileDeletion(objectId: fileId, stableId: accepted.stableId) else { throw SyncError.operationFailed("Accepted delete owner is not hidden") }
                if try await confirmInterruptedUploadAbsence(accepted,storage:storageClient,vfs:vfs) {result.deleted=true;result.remotePath=remotePath;break}
                let tag = try exactAcceptedDeletionRevision(accepted)
                // No fresh HEAD baseline and no path-based owner cleanup.
                do { try await StorageContentVerification.deleteSingleWriterResource(storage: storageClient, path: remotePath, expectedETag: tag, isDirectory: false) }
                catch { if !isDeletionNotFound(error) { throw error } }
                result.deleted = true
                break
            }
            let metadata = try metadataStore.getMetadataPersistent(fileId: fileId)
            if storageClient.requiresETagForUpdate && metadata == nil {
                // DEF-224：合成 serverError(412) 是规格悖反——sync-spec §4.2 要求 412 必须源自
                // 远端条件写失败（If-Match/If-None-Match 不满足），而此分支是客户端 pre-check
                // （删除目标未知，无远端响应）。伪 412 经 isConflict(:26 code==412→true) 误归
                // .conflict 路径（WALExecution:213 / Replay:95 → syncStatus=.conflict → C.4.2
                // autoFork），但本场景无远端新版本可下载分叉，autoFork download 失败留孤儿副本。
                // 改抛 indeterminateMutation（先例形态 :295/:317）→ isConflict=false 不进
                // .conflict，isPermanentError(:74)=true → fail-closed 用户决议（.error /
                // NSFileProviderError(.cannotSynchronize)，FileProviderErrorMapper L40）。
                throw StorageError.indeterminateMutation("Unknown deletion target cannot be safely classified")
            }
            let isDirectory = metadata?.isDirectory == true
            let effectivePath = metadata?.remotePath ?? remotePath
            if !isDirectory, let vfs, vfs.isEncrypted, Self.shortenedFileWrapper(effectivePath) != nil {
                guard vfs.vaultId == (item.vaultId ?? vaultId), effectivePath == remotePath else { throw SyncError.operationFailed("Shortened legacy deletion exact target unavailable") }
                try await executeNewShortenedDeletion(item, vfs: vfs, storage: storageClient)
                guard let verified = try await proveDeletionAbsent(item) else { throw StorageError.indeterminateMutation("Completed shortened legacy deletion awaits exact local/remote proof") }
                return verified
            }
            let revision = isDirectory ? StorageContentVerification.collectionDeletionETag(item.expectedETag) : try StorageContentVerification.mutationETag(item.expectedETag, required: storageClient.requiresETagForUpdate)
            do {
                if let vfs, vfs.isEncrypted {
                    let deletingVault = vfs.vaultId
                    try await vfs.deleteRemoteItem(remotePath: effectivePath, directoryId: isDirectory ? fileId : nil, expectedETag: revision)
                    guard vfs.vaultId == deletingVault else { throw SyncError.operationFailed("The vault changed during deletion") }
                    vfs.deleteFromLocalDatabaseOnly(itemId: fileId)
                } else {
                    // RFC 4918 collection DELETE lets the server delete the complete
                    // subtree in one request; the client never enumerates children.
                    try await storageClient.delete(path: effectivePath, expectedETag: revision)
                }
            } catch StorageError.notFound { }
            catch {
                if isDirectory && StorageContentVerification.deletionOutcomeIsUncertain(error) {
                    // Retain the exact guard/transport failure for diagnosis;
                    // the persisted outcome stays proof-required, never retryable.
                    let audit = StorageAuditFailure(error)
                    let missingSnapshot = (error as? StorageError)?.errorDescription == "Mutation outcome uncertain: Encrypted content directory contains an object outside the persisted deletion snapshot"
                    Logger.shared.error(.sync, "Directory DELETE requires independent proof: reason=\(missingSnapshot ? "snapshot-membership" : audit.reason) status=\(audit.status.map(String.init) ?? "none")")
                    throw StorageError.indeterminateMutation("Directory DELETE must be checked before retrying")
                }
                throw error
            }
            result.deleted = true
        case .deleteItem(let fileId, let remotePath, let isDirectory, let directoryId, let operationVault):
            if let accepted = try acceptedFileDeletion(item: item) {
                guard !isDirectory, directoryId == nil, let vfs, vfs.vaultId == operationVault,
                      try vfs.isHiddenFileDeletion(objectId: fileId, stableId: accepted.stableId) else { throw SyncError.operationFailed("Accepted delete owner is not hidden") }
                if try await confirmInterruptedUploadAbsence(accepted,storage:storageClient,vfs:vfs) {result.deleted=true;result.remotePath=remotePath;break}
                let tag = try exactAcceptedDeletionRevision(accepted)
                if vfs.isEncrypted,Self.shortenedFileWrapper(remotePath) != nil {
                    try await executeNewShortenedDeletion(item,vfs:vfs,storage:storageClient)
                    result.deleted=true
                    break
                }
                do {
                    if vfs.isEncrypted { try await vfs.deleteRemoteItem(remotePath: remotePath, directoryId: nil, expectedETag: tag) }
                    else { try await storageClient.delete(path: remotePath, expectedETag: tag) }
                } catch { if !isDeletionNotFound(error) { throw error } }
                result.deleted = true
                break
            }
            let metadata = try metadataStore.getMetadataPersistent(fileId: fileId)
            let effectivePath = metadata?.remotePath ?? remotePath
            let isEncryptedTarget = vfs?.isEncrypted == true
            if !isDirectory, isEncryptedTarget, item.sourceStableId != nil {
                guard metadata?.remotePath==remotePath,metadata?.syncStatus == .pendingDelete,
                      try matchesAcceptedDeletionOwner(item) else {throw StorageError.indeterminateMutation("Deletion owner or captured path changed")}
            }
            let encryptedDirectoryId = (isEncryptedTarget && isDirectory) ? (directoryId ?? fileId) : nil
            if isEncryptedTarget, !isDirectory, Self.shortenedFileWrapper(effectivePath) != nil {
                guard let vfs, vfs.vaultId == operationVault, effectivePath == remotePath else { throw SyncError.operationFailed("Shortened deletion exact target unavailable") }
                try await executeNewShortenedDeletion(item, vfs: vfs, storage: storageClient)
                guard let verified = try await proveDeletionAbsent(item) else { throw StorageError.indeterminateMutation("Completed shortened deletion awaits exact local/remote proof") }
                return verified
            }
            var targetAlreadyAbsent = false
            let revision: String?
            if isEncryptedTarget {
                // Every encrypted delete is version checked at execution time.
                // This also makes an offline file deletion without a persisted
                // baseline safe: a strong current revision (or exact 404) is
                // resolved before any unlink. Directory descendants still run
                // first, and a missing parent never skips their physical cleanup.
                let baseline = item.expectedETag ?? metadata?.etag ?? metadata?.remoteETag
                let resolution = try await deletionRevision(remotePath: effectivePath, baseline: baseline,
                                                            storageClient: storageClient,
                                                            requiresStrongTag: !isDirectory)
                revision = resolution.revision
                targetAlreadyAbsent = resolution.alreadyAbsent
            } else {
                revision = isDirectory ? StorageContentVerification.collectionDeletionETag(item.expectedETag) : try StorageContentVerification.mutationETag(item.expectedETag, required: storageClient.requiresETagForUpdate)
            }
            do {
                if let vfs, vfs.isEncrypted {
                    guard vfs.vaultId == operationVault else { throw SyncError.operationFailed("The deletion belongs to another vault") }
                    // The root operation needs the same anti-revival guard as a
                    // directory: a queued upload/create/move may otherwise write
                    // after this unlink. Moves are retained and retried, never
                    // silently cancelled with their only user payload.
                    try cancelUnstartedMutations(fileIds: [fileId], excluding: item.id)
                    if let encryptedDirectoryId {
                        try await deleteEncryptedDirectoryDescendants(directoryId: encryptedDirectoryId,
                                                                     queueItem: item,
                                                                     vfs: vfs,
                                                                     storageClient: storageClient)
                    }
                    if !targetAlreadyAbsent {
                        do {
                            try await vfs.deleteRemoteItem(remotePath: effectivePath, directoryId: isDirectory ? (directoryId ?? fileId) : nil, expectedETag: revision)
                        } catch {
                            if !isDeletionNotFound(error) { throw error }
                        }
                    }
                    guard vfs.vaultId == operationVault else { throw SyncError.operationFailed("The vault changed during deletion") }
                    if !isDirectory,item.sourceStableId != nil {
                        guard try matchesAcceptedDeletionOwner(item) else {throw StorageError.indeterminateMutation("Remote delete confirmed; local key now has different ownership")}
                    }
                    vfs.deleteFromLocalDatabaseOnly(itemId: fileId)
                } else {
                    guard directoryId == nil else { throw SyncError.operationFailed("The encrypted deletion target is unavailable") }
                    if let vfs, vfs.vaultId != operationVault { throw SyncError.operationFailed("The deletion belongs to another vault") }
                    do { try await storageClient.delete(path: effectivePath, expectedETag: revision) }
                    catch { if !isDeletionNotFound(error) { throw error } }
                }
            } catch {
                // A 404 is absorbed only by the exact probe/DELETE that owns it.
                // Never let a descendant lookup skip the remaining subtree or root.
                if isDirectory && StorageContentVerification.deletionOutcomeIsUncertain(error) {
                    // Retain the exact guard/transport failure for diagnosis;
                    // the persisted outcome stays proof-required, never retryable.
                    let audit = StorageAuditFailure(error)
                    let missingSnapshot = (error as? StorageError)?.errorDescription == "Mutation outcome uncertain: Encrypted content directory contains an object outside the persisted deletion snapshot"
                    Logger.shared.error(.sync, "Directory DELETE requires independent proof: reason=\(missingSnapshot ? "snapshot-membership" : audit.reason) status=\(audit.status.map(String.init) ?? "none")")
                    throw StorageError.indeterminateMutation("Directory DELETE must be checked before retrying")
                }
                throw error
            }
            result.deleted = true
        case .createDirectory(let directoryId, let name, let parentId, let remotePath):
            if let vfs, vfs.isEncrypted {
                let created = try await vfs.createDirectoryForSync(name: name, parentId: parentId, directoryId: directoryId, namespaceAdmission: effectiveAdmission)
                result.replacement = created
                result.remotePath = created.remotePath
            } else {
                try await storageClient.createDirectory(path: remotePath)
                result.remotePath = remotePath
                try metadataStore.mutateMetadata(fileId: directoryId) { $0.syncStatus = .pendingUpload }
            }
        case .encryptedCreateDirectory(let directoryId, let name, let parentId, _, let operationVault):
            guard let vfs, vfs.isEncrypted, vfs.vaultId == operationVault else { throw SyncError.operationFailed("The target encrypted vault is not unlocked") }
            if let acceptance=try acceptedDirectoryCreate(item:item) {
                guard let typed=vfs as? any DirectoryTimelineVaultAccess else {throw SyncError.operationFailed("Typed directory creation provider unavailable")}
                result.directoryCreationProof=try await executeManagedDirectoryCreate(acceptance,vfs:typed,storage:storageClient)
                result.replacement=VirtualFileItem(id:acceptance.objectId,name:acceptance.name,isDirectory:true,size:0,
                    modifiedAt:acceptance.createdAt,parentId:acceptance.parentId,syncStatus:.synced,remotePath:acceptance.targetPath)
                result.remotePath=acceptance.targetPath
            } else {
                let created = try await vfs.createDirectoryForSync(name: name, parentId: parentId, directoryId: directoryId, namespaceAdmission: effectiveAdmission)
                guard vfs.vaultId == operationVault else { throw SyncError.operationFailed("The vault changed during directory creation") }
                result.replacement = created
                result.remotePath = created.remotePath
            }
        case .move(_, let source, let target):
            if let movement=try acceptedDirectoryMove(item:item) {
                guard let typed=vfs as? any DirectoryMoveVaultAccess else {throw SyncError.operationFailed("Directory MOVE provider unavailable")}
                let proof=try await executeManagedDirectoryMove(movement,vfs:typed,storage:storageClient)
                result.directoryMoveProof=proof;result.etag=proof.pointerETag;result.remotePath=target
                break
            }
            if let movement = try acceptedFileMove(item: item) {
                guard let vfs, vfs.vaultId == movement.vaultId,
                      try vfs.resolveItemIdentifier(movement.stableId) == movement.objectId else { throw SyncError.operationFailed("Accepted move owner unavailable") }
                if let releases=movement.targetReleases,!releases.isEmpty {
                    guard let db=syncDatabase else{throw FileMoveRevisionPendingError(detail:"MOVE target release authority unavailable")}
                    do {try FileMoveTargetAuthority(db:db,vaultId:movement.vaultId).validate(movement,insertEdges:false,requireConfirmed:true)}
                    catch {throw FileMoveRevisionPendingError(detail:"MOVE target release remains unverified")}
                }
                if let committed = try committedMoveSourceRevision(movement) {
                    // This exact operation already received a successful MOVE
                    // response. No repeated mutation is permitted even if the
                    // source name was re-created by an external client.
                    result.etag = try await proveCommittedFileMoveRevision(movement, sourceRevision: committed, storage: storageClient)
                    result.remotePath = target
                    break
                }
                let tag = try exactOwnerRevision(predecessor: movement.predecessorOperationId, vaultId: movement.vaultId,
                    objectId: movement.objectId, stableId: movement.stableId, canonicalPath: source, baseETag: movement.baseETag)
                let payloadProof = try confirmedMoveSourcePayload(movement,sourceRevision:tag)
                let opaqueWithoutPayloadProof = !storageClient.hasPathIndependentStrongContentRevision && payloadProof == nil
                if Self.shortenedFileWrapper(source) != nil || Self.shortenedFileWrapper(target) != nil || (storageClient.supportsManagedFileMovePhases && opaqueWithoutPayloadProof) {
                    result.etag = try await executeManagedLongMove(movement, sourceTag: tag, vfs: vfs, storage: storageClient)
                    result.remotePath = target
                    break
                }
                guard let current = try await storageClient.currentResource(path: source), !current.isDirectory,
                      StorageContentVerification.collectionDeletionETag(current.etag) == tag,
                      try await storageClient.currentResource(path: target) == nil else {
                    throw StorageError.indeterminateMutation("Move source/target not proven; no new mutation issued")
                }
                // Backend provides its own conditional, no-overwrite MOVE and
                // verified destination revision. Do not invent that revision via HEAD.
                let movedTag = try await storageClient.moveWithRevision(from: source, to: target, expectedETag: tag)
                if let confirmed = try? StorageContentVerification.mutationETag(movedTag, required: true) {
                    result.etag = confirmed
                } else {
                    try recordMoveCommittedWithoutRevision(movement, sourceRevision: tag)
                    result.etag = try await proveCommittedFileMoveRevision(movement, sourceRevision: tag, storage: storageClient)
                }
                result.remotePath = target
                break
            }
            if storageClient.requiresETagForUpdate && item.expectedETag == nil {
                // DEF-224：合成 serverError(412) 是规格悖反——move 无基线 ETag 是客户端 pre-check
                // 失败（未持远端 revision，无远端条件写响应），非远端 If-Match 不满足。伪 412 经
                // isConflict(:26 code==412→true)→.conflict 路径会触发 C.4.2 autoFork 分叉，但本
                // 场景无远端新版本可供分叉下载，属不可决状态。改抛 indeterminateMutation（先例
                // :295/:317）→ isConflict=false 不进 .conflict，isPermanentError(:74)=true →
                // fail-closed 用户决议（.error / NSFileProviderError(.cannotSynchronize)）。
                throw StorageError.indeterminateMutation("Move has no verified remote revision")
            }
            try await storageClient.move(from: source, to: target, expectedETag: item.expectedETag)
            result.remotePath = target
        }
        return result
    }

    func stagedPath(_ path: String) -> String? {
        // Only journal-owned staging files may be removed after confirmation.
        let scopedStaging = queue.persistenceURL.deletingLastPathComponent().appendingPathComponent("pending_uploads").standardizedFileURL.path + "/"
        let normalized = URL(fileURLWithPath: path).standardizedFileURL.path
        return normalized.hasPrefix(scopedStaging) ? normalized : nil
    }


}
