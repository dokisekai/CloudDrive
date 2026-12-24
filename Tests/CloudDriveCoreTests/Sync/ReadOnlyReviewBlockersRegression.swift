import Foundation
import FileProvider
import SQLite3
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport
import CloudDriveCache
import CloudDriveVFS
import CloudDriveVaultFormat
@testable import CloudDriveSync
@testable import CloudDriveCore
@testable import CloudDriveFileProvider

private enum ReviewBlockerFailure: Error {
    case assertion(String)
    case injectedInterruption
}

private final class ReviewBlockerNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

private final class ReviewOneShotInterrupt {
    var handle: OpaquePointer?
    var callbacks = 0
    var fired = false
}

private enum ReviewFailureKind: String, CaseIterable {
    case transient, permanent, auth, conflict

    var storageError: StorageError {
        switch self {
        case .transient: return .serverError(statusCode: 503, message: "review transient")
        case .permanent: return .serverError(statusCode: 400, message: "review permanent")
        case .auth: return .serverError(statusCode: 401, message: "review auth")
        case .conflict: return .serverError(statusCode: 412, message: "review conflict")
        }
    }

    var walPhase: String {
        switch self {
        case .transient: return "sending"
        case .permanent: return "failed"
        case .auth, .conflict: return "blocked"
        }
    }

    var walErrorCode: String {
        switch self {
        case .transient: return "proof-required"
        case .permanent: return "permanent"
        case .auth: return "auth"
        case .conflict: return "conflict"
        }
    }
}

private final class ReviewFailureStorage: StorageClient, @unchecked Sendable {
    let error: StorageError
    var onUpload: (() throws -> Void)?
    private(set) var uploadCount = 0

    init(error: StorageError) { self.error = error }

    func listDirectory(path: String) async throws -> [StorageResource] {
        throw StorageError.networkError("review reconciliation disabled")
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        throw StorageError.notFound
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        try await failUpload()
    }
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode,
                    progress: @escaping (Double) -> Void) async throws -> String? {
        try await failUpload()
    }
    func uploadFile(localURL: URL, to remotePath: String, expectedETag: String?,
                    progress: @escaping (Double) -> Void) async throws -> String? {
        try await failUpload()
    }
    private func failUpload() async throws -> String? {
        uploadCount += 1
        try onUpload?()
        throw error
    }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func exists(path: String) async throws -> Bool { false }
}

private func reviewRequire(_ condition: Bool, _ message: String) throws {
    guard condition else { throw ReviewBlockerFailure.assertion(message) }
}

private func reviewInsertFile(_ database: VFSDatabase, _ id: String, size: Int64 = 1) throws {
    try database.insertFile(id: id, name: URL(fileURLWithPath: id).lastPathComponent,
                            parentId: "ROOT", size: size, encryptedName: "name", remotePath: id)
}

private func reviewMakeService(vaultId: String, root: URL) -> SyncService {
    SyncService(vaultId: vaultId,
                metadataStore: SyncMetadataStore(metadataURL: root.appendingPathComponent("metadata.db"), vaultId: vaultId),
                queue: OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.db")),
                networkMonitor: ReviewBlockerNetwork(),
                automaticallyProcessesQueue: false,
                notifiesFileProvider: false)
}

/// 四个只读复核阻断项的聚焦回归；独立 runner flag 避免触发完整测试套件。
func runReadOnlyReviewBlockersRegressionTests() async throws {
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("readonly-review-blockers-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    try runUploadReceiptIdentityChecks(root: root.appendingPathComponent("upload"))
    try runInflightMoveReceiptChecks(root: root.appendingPathComponent("inflight-move"))
    try runContinuousPendingColdReopenChecks(root: root.appendingPathComponent("continuous-pending-reopen"))
    try runSameKeyInflightReceiptChecks(root: root.appendingPathComponent("same-key-inflight"))
    try runSameKeyInflightReceiptChecks(root: root.appendingPathComponent("same-key-unknown-successor"),knownIdentity:false)
    try runSameKeyReusedSourceCompletionChecks(root: root.appendingPathComponent("same-key-reused-completion"))
    try runDirectUploadReceiptChecks(root: root.appendingPathComponent("direct-upload-receipt"))
    try await runFailureOwnershipChecks(root: root.appendingPathComponent("failure-ownership"))
    try await runRemoteOnlyPreconditionChecks(root: root.appendingPathComponent("remote-only-412"))
    try runDirectorySnapshotTransactionCheck()
    try runCurrentIdentifierLookupChecks(root: root.appendingPathComponent("lookup"))
    try runCascadeInterruptRollbackCheck(root: root.appendingPathComponent("cascade"))
    print("✅ Read-only review blockers: receipt/failure identity, remote-only 412, subtree transaction, internal lookup and cascade errors passed")
}

private func runUploadReceiptIdentityChecks(root: URL) throws {
    let vaultId = "receipt-identity-\(UUID().uuidString)"
    let database = VFSDatabase(vaultId: vaultId, directory: root)
    try database.initialize(vaultId: vaultId, basePath: "/")
    defer { database.close() }
    let vfs = VirtualFileSystem(vaultId: vaultId)
    vfs.database = database
    vfs.isEncryptedVault = true
    let service = reviewMakeService(vaultId: vaultId, root: root)
    service.activeVFS = vfs

    let sourceId = "/pending-upload.txt"
    let targetId = "confirmed-upload.c9r"
    try reviewInsertFile(database, sourceId, size: 7)
    let sourceStableId = try database.stableItemIdentifier(for: sourceId)
    let item = try service.queue.enqueuePersistent(.encryptedUpload(
        fileId: sourceId, fileName: "upload.txt", parentId: "ROOT",
        localPath: "/tmp/readonly-review-payload", vaultId: vaultId))
    let capturedStableId = try service.uploadSourceStableIdentifier(for: item.operation)
    try reviewRequire(capturedStableId == sourceStableId,
                      "The pre-network helper must capture the source object's stable identity")
    let confirmed = VirtualFileItem(id: targetId, name: "upload.txt", isDirectory: false,
                                    size: 7, modifiedAt: Date(), parentId: "ROOT",
                                    remotePath: "/remote/confirmed.c9r", etag: "\"accepted\"")

    // 崩溃点位于 VFS S→T 与 metadata 已提交、legacy queue/receipt 尚未销账之间。
    service.journalFaultInjector = {
        if $0 == .completionMetadataWritten { throw ReviewBlockerFailure.injectedInterruption }
    }
    do {
        _ = try service.withJournalCommit {
            try service.commitCompletedOperation(
                item,
                result: SyncService.QueueResult(etag: confirmed.etag, remotePath: confirmed.remotePath,
                                                replacement: confirmed),
                sourceStableId: capturedStableId)
        }
        throw ReviewBlockerFailure.assertion("Expected the completion crash injection")
    } catch ReviewBlockerFailure.injectedInterruption {}

    let pending = try service.queue.pendingCommitEntries()
    try reviewRequire(pending.count == 1 && pending[0].receipt?.sourceStableId == sourceStableId,
                      "The durable completion receipt must contain the pre-upload stable identity")
    try reviewRequire(try database.getFile(id: sourceId) == nil && database.getFile(id: targetId) != nil,
                      "The crash fixture must reach the S→T VFS commit before replay")

    guard let receipt = pending[0].receipt else {
        throw ReviewBlockerFailure.assertion("Missing persisted receipt")
    }
    var legacyJSONObject = try JSONSerialization.jsonObject(with: JSONEncoder().encode(receipt)) as! [String: Any]
    legacyJSONObject.removeValue(forKey: "sourceStableId")
    let legacyReceipt = try JSONDecoder().decode(
        SyncCompletionReceipt.self,
        from: JSONSerialization.data(withJSONObject: legacyJSONObject))
    try reviewRequire(legacyReceipt.sourceStableId == nil,
                      "Pre-upgrade receipt JSON without sourceStableId must still decode")

    // S 在 crash 后被新对象复用。带身份 receipt 的重放应识别 T 已完成，不得再碰新 S。
    try reviewInsertFile(database, sourceId, size: 99)
    let reusedStableId = try database.stableItemIdentifier(for: sourceId)
    try reviewRequire(reusedStableId != sourceStableId,
                      "The source-key reuse fixture must allocate a fresh identity")
    service.journalFaultInjector = nil
    try service.withJournalCommit {}
    try reviewRequire(try database.getFile(id: sourceId)?.size == 99,
                      "Receipt replay must not delete or overwrite the new object at reused key S")
    try reviewRequire(try database.stableItemIdentifier(for: sourceId) == reusedStableId,
                      "Receipt replay must not migrate the reused key's new identity")
    try reviewRequire(try database.getFile(id: targetId) != nil
                      && database.stableItemIdentifier(for: targetId) == sourceStableId,
                      "Idempotent replay must preserve the confirmed target and its original identity")
    try reviewRequire(service.queue.getCount() == 0 && (try service.queue.pendingCommitEntries()).isEmpty,
                      "A verified idempotent replay must finish local receipt/queue recovery")

    // 一个已持久化、但当前 vault 模式无法安全落地的 receipt：重放必须 fail-closed
    // 且保留 receipt，绝不能部分改写本地状态。条目身份必须与 receipt.item.id 一致，
    // 否则持久化阶段就会拒绝（比这里更强的前置门）。
    let legacyQueueItemId = "legacy-\(item.id)"
    let staleItem = SyncQueueItem(
        id: legacyQueueItemId,
        operation: .upload(fileId: sourceId, localPath: "/tmp/readonly-review-payload",
                           remotePath: confirmed.remotePath ?? "/remote/confirmed.c9r"),
        createdAt: Date(), vaultId: vaultId)
    let staleReplacement = FileMetadata(
        fileId: confirmed.id, name: confirmed.name, parentId: confirmed.parentId,
        isDirectory: false, syncStatus: .pendingUpload, remotePath: confirmed.remotePath,
        size: confirmed.size, localModifiedAt: confirmed.modifiedAt, etag: confirmed.etag)
    let staleReceipt = SyncCompletionReceipt(
        item: staleItem, etag: confirmed.etag, remotePath: confirmed.remotePath,
        replacement: staleReplacement, stagedPath: nil, deleted: false, metadataFallback: nil,
        wal: nil, legacyItemId: nil, sourceStableId: sourceStableId)
    let legacyEntryId = "completion:" + legacyQueueItemId
    try service.queue.persistCommitEntry(SyncCommitEntry(id: legacyEntryId, kind: .completion, receipt: staleReceipt))
    var legacyReplayFailed = false
    do { try service.withJournalCommit {} } catch { legacyReplayFailed = true }
    try reviewRequire(legacyReplayFailed && (try service.queue.hasCommitEntry(id: legacyEntryId)),
                      "A stale-identity receipt must remain durable and fail closed on replay")
    try reviewRequire(legacyReceipt.sourceStableId == nil,
                      "Pre-upgrade receipts without identity must still decode (compatibility)")
    try reviewRequire(try database.getFile(id: sourceId)?.size == 99
                      && database.stableItemIdentifier(for: sourceId) == reusedStableId,
                      "Legacy replay must leave the reused source object and identity untouched")

    // 首次执行（T 尚未由该身份确认）身份不符时，删除、upsert、身份迁移均不得发生。
    let mismatchSource = "/mismatch-source.txt"
    let mismatchTarget = "mismatch-target.c9r"
    try reviewInsertFile(database, mismatchSource, size: 3)
    let firstUploadStableId = try database.stableItemIdentifier(for: mismatchSource)
    try database.deleteFile(id: mismatchSource)
    try reviewInsertFile(database, mismatchSource, size: 44)
    let replacementStableId = try database.stableItemIdentifier(for: mismatchSource)
    let mismatchItem = VirtualFileItem(id: mismatchTarget, name: "mismatch.txt", isDirectory: false,
                                       size: 3, modifiedAt: Date(), parentId: "ROOT",
                                       remotePath: "/remote/mismatch.c9r")
    var mismatchFailed = false
    do {
        try database.reconcileUploadedItem(oldId: mismatchSource, item: mismatchItem,
                                           expectedSourceStableId: firstUploadStableId)
    } catch { mismatchFailed = true }
    try reviewRequire(mismatchFailed, "A first-upload identity mismatch must abort reconciliation")
    try reviewRequire(try database.getFile(id: mismatchSource)?.size == 44
                      && database.stableItemIdentifier(for: mismatchSource) == replacementStableId,
                      "A mismatched receipt must not delete or re-identify the replacement source")
    try reviewRequire(try database.getFile(id: mismatchTarget) == nil,
                      "A mismatched receipt must not upsert its target")

    // 更旧的 receipt 连 stableId 都没有：S→M 已接受、T 已物化但尚未折叠，
    // 随后新对象复用 S。仅凭当前 S/T 无法证明旧上传所有权，必须保留现场并失败关闭。
    let legacySource = "/legacy-inflight-source.c9r"
    let legacyMoved = "legacy-inflight-moved.c9r"
    let legacyTemporary = "legacy-inflight-temporary.c9r"
    try database.insertFile(id: legacySource, name: "legacy-before.txt", parentId: "ROOT", size: 5,
                            encryptedName: "legacy-before.txt", remotePath: "/remote/legacy-before.c9r")
    let legacyOriginalStable = try database.stableItemIdentifier(for: legacySource)
    try database.connection.withTransaction {
        try database.deleteFile(id: legacySource, preservingIdentityForRekey: true)
        try database.insertFile(id: legacyMoved, name: "legacy-after.txt", parentId: "ROOT", size: 5,
                                encryptedName: "legacy-after.txt", remotePath: "/remote/legacy-after.c9r")
        try database.recordItemAlias(from: legacySource, to: legacyMoved, discardTargetIdentity: true)
    }
    try database.insertFile(id: legacyTemporary, name: "legacy-before.txt", parentId: "ROOT", size: 5,
                            encryptedName: "legacy-before.txt", remotePath: "/remote/legacy-before.c9r")
    try database.insertFile(id: legacySource, name: "legacy-new-source.txt", parentId: "ROOT", size: 55,
                            encryptedName: "legacy-new-source.txt", remotePath: "/remote/legacy-new-source.c9r")
    let legacyReusedStable = try database.stableItemIdentifier(for: legacySource)
    let unownedReceipt = VirtualFileItem(
        id: legacyTemporary, name: "legacy-before.txt", isDirectory: false, size: 5,
        modifiedAt: Date(), parentId: "ROOT", remotePath: "/remote/legacy-before.c9r", etag: "legacy-etag")
    var unownedReplayFailed = false
    do {
        try database.reconcileUploadedItem(oldId: legacySource, item: unownedReceipt)
    } catch { unownedReplayFailed = true }
    try reviewRequire(unownedReplayFailed,
                      "A legacy first reconciliation must fail closed when a new identity shadows S→M")
    try reviewRequire(try database.getFile(id: legacySource)?.size == 55
                      && database.stableItemIdentifier(for: legacySource) == legacyReusedStable,
                      "Ambiguous legacy replay must preserve the new S row and identity")
    try reviewRequire(try database.getFile(id: legacyMoved)?.name == "legacy-after.txt"
                      && database.resolveItemIdentifier(legacyOriginalStable) == legacyMoved
                      && database.getFile(id: legacyTemporary) != nil
                      && database.resolveCurrentItemIdentifier(legacySource) == legacySource,
                      "Ambiguous legacy replay must retain M, unmerged T and the original S→M chain")

    // remote-only 上传不会先物化临时 T。receipt 首次协调时若 T 已有独立
    // 当前身份，它属于另一个对象；旧 U 不得删除 T、退役其 Finder ID 或写 T→M。
    let occupiedSource = "/occupied-target-source.c9r"
    let occupiedMoved = "occupied-target-moved.c9r"
    let occupiedTarget = "occupied-target-independent.c9r"
    try database.insertFile(id: occupiedSource, name: "occupied-before.txt", parentId: "ROOT", size: 8,
                            encryptedName: "occupied-before.txt", remotePath: "/remote/occupied-before.c9r")
    let occupiedSourceStable = try database.stableItemIdentifier(for: occupiedSource)
    try database.connection.withTransaction {
        try database.deleteFile(id: occupiedSource, preservingIdentityForRekey: true)
        try database.insertFile(id: occupiedMoved, name: "occupied-after.txt", parentId: "ROOT", size: 8,
                                encryptedName: "occupied-after.txt", remotePath: "/remote/occupied-after.c9r")
        try database.recordItemAlias(from: occupiedSource, to: occupiedMoved, discardTargetIdentity: true)
    }
    try database.insertFile(id: occupiedTarget, name: "independent-target.txt", parentId: "ROOT", size: 88,
                            encryptedName: "independent-target.txt", remotePath: "/remote/independent-target.c9r")
    let occupiedTargetStable = try database.stableItemIdentifier(for: occupiedTarget)
    let occupiedReceipt = VirtualFileItem(
        id: occupiedTarget, name: "occupied-before.txt", isDirectory: false, size: 8,
        modifiedAt: Date(), parentId: "ROOT", remotePath: "/remote/occupied-before.c9r", etag: "old-upload")
    var occupiedTargetFailed = false
    do {
        try database.reconcileUploadedItem(
            oldId: occupiedSource, item: occupiedReceipt, expectedSourceStableId: occupiedSourceStable)
    } catch { occupiedTargetFailed = true }
    try reviewRequire(occupiedTargetFailed,
                      "A live independently-owned target T must make receipt coordination fail closed")
    try reviewRequire(try database.getFile(id: occupiedTarget)?.size == 88
                      && database.stableItemIdentifier(for: occupiedTarget) == occupiedTargetStable
                      && database.resolveItemIdentifier(occupiedTargetStable) == occupiedTarget
                      && !database.hasItemAlias(from: occupiedTarget),
                      "Target-key reuse must preserve the new T row, stable identity and alias ownership")
    try reviewRequire(try database.getFile(id: occupiedMoved)?.name == "occupied-after.txt"
                      && database.resolveItemIdentifier(occupiedSourceStable) == occupiedMoved,
                      "Target-key ambiguity must leave the original object's accepted M untouched")
}

private func runInflightMoveReceiptChecks(root: URL) throws {
    let vaultId = "inflight-move-\(UUID().uuidString)"
    let database = VFSDatabase(vaultId: vaultId, directory: root)
    try database.initialize(vaultId: vaultId, basePath: "/")
    defer { database.close() }
    let vfs = VirtualFileSystem(vaultId: vaultId)
    vfs.database = database
    vfs.isEncryptedVault = true
    let service = reviewMakeService(vaultId: vaultId, root: root)
    service.activeVFS = vfs
    let syncDatabase = try reviewUnwrap(service.syncDatabase, "Missing vault sync_v2 database")
    let committer = SyncGenerationCommitter(syncDatabase: syncDatabase, vaultId: vaultId)
    let payload = root.appendingPathComponent("payload.bin")
    try Data("original accepted bytes".utf8).write(to: payload)

    let sourceId = "/pending-source.c9r"
    let movedId = "moved-successor.c9r"
    let temporaryId = "upload-temporary.c9r"
    try database.insertFile(id: sourceId, name: "before.txt", parentId: "ROOT", size: 7,
                            encryptedName: "before.txt", remotePath: "/remote/before.c9r")
    let sourceStableId = try database.stableItemIdentifier(for: sourceId)
    let originalMetadata = FileMetadata(
        fileId: sourceId, name: "before.txt", parentId: "ROOT", isDirectory: false,
        syncStatus: .pendingUpload, localPath: payload.path, remotePath: "/remote/before.c9r",
        size: 7, localModifiedAt: Date())
    try service.metadataStore.updateMetadataPersistent(originalMetadata)

    let pair = try service.withJournalCommit { () throws -> (CommitReceipt, SyncQueueItem) in
        let wal = try committer.commitGeneration(
            payloadURL: payload, objectId: sourceId, parentId: "ROOT",
            name: "before.txt", isDirectory: false, remotePath: "/remote/before.c9r",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil, sourceStableId: sourceStableId)
        let legacy = try service.queue.enqueuePersistent(.encryptedUpload(
            fileId: sourceId, fileName: "before.txt", parentId: "ROOT",
            localPath: payload.path, vaultId: vaultId), vaultId: vaultId, sourceStableId: sourceStableId)
        return (wal, legacy)
    }
    let uploadWAL = pair.0
    let legacyUpload = pair.1
    guard let ready = try service.queue.nextReadyItem(), ready.id == legacyUpload.id,
          let claimed = try service.queue.claimItem(id: ready.id) else {
        throw ReviewBlockerFailure.assertion("Cannot claim the original in-flight upload")
    }
    let walQueue = SyncOperationsWALQueue(syncDatabase: syncDatabase, vaultId: vaultId, legacyQueue: service.queue)
    try reviewRequire(try walQueue.claimWAL(operationId: uploadWAL.operationId) != nil,
                      "The original WAL operation must be sending while the user renames")

    // 真机 legacy 在途改名：VFS/metadata S→M；原上传保留，另建 M 的 move successor；
    // isPending 分支不调用 commitMove，因此 sync_v2 此时仍全部位于 S。
    try database.connection.withTransaction {
        try database.deleteFile(id: sourceId, preservingIdentityForRekey: true)
        try database.insertFile(id: movedId, name: "after.txt", parentId: "ROOT", size: 7,
                                encryptedName: "after.txt", remotePath: "/remote/after.c9r")
        try database.recordItemAlias(from: sourceId, to: movedId, discardTargetIdentity: true)
    }
    service.metadataStore.moveMetadata(from: sourceId, to: movedId, newParentId: "ROOT",
                                       newName: "after.txt", newRemotePath: "/remote/after.c9r",
                                       fallbackStatus: .pendingMove)
    try reviewRequire(service.queue.updatePendingOperation(
        oldFileId: sourceId, newFileId: movedId, newRemotePath: "/remote/after.c9r",
        newName: "after.txt", newParentId: "ROOT", sourceRemotePath: "/remote/before.c9r"),
                      "Cannot create the real legacy move successor")
    let moveItems = try service.queue.itemsForFilePersistent(fileId: movedId)
    try reviewRequire(moveItems.count == 1 && moveItems[0].id != legacyUpload.id,
                      "The in-flight rename must retain upload S and add a distinct move M")

    let exactMoves = try service.queue.itemsForFilePersistent(fileId:movedId)
    let exactSuccessor = try service.queue.findMoveSuccessor(sourcePath:"/remote/before.c9r",excludeId:legacyUpload.id)
    try reviewRequire(exactMoves.count==1 && exactMoves[0].sourceStableId==sourceStableId &&
                      exactSuccessor?.movedId==movedId && exactSuccessor?.targetPath=="/remote/after.c9r",
                      "Positive fixture requires actual same-owner persisted dependency, not path inference")

    // 生产 remote-only 旧上传按原名称成功，返回 T 但不预先物化本地行；
    // 故障发生在任何 receipt 本地协调之前。
    let confirmed = VirtualFileItem(
        id: temporaryId, name: "before.txt", isDirectory: false, size: 7,
        modifiedAt: Date(), parentId: "ROOT", remotePath: "/remote/before.c9r", etag: "etag-upload")
    let completion = SyncWALCompletion(
        operationId: uploadWAL.operationId, objectId: sourceId,
        generationId: uploadWAL.generationId, operationType: "createFile")
    let synthetic = SyncQueueItem(id: uploadWAL.operationId, operation: claimed.operation, vaultId: vaultId, sourceStableId: sourceStableId)
    service.journalFaultInjector = {
        if $0 == .completionReceiptWritten { throw ReviewBlockerFailure.injectedInterruption }
    }
    do {
        _ = try service.commitCompletedOperation(
            synthetic,
            result: SyncService.QueueResult(etag: "etag-upload", remotePath: confirmed.remotePath,
                                            replacement: confirmed),
            metadataFallback: originalMetadata, wal: completion,
            legacyItemId: legacyUpload.id, sourceStableId: sourceStableId)
        throw ReviewBlockerFailure.assertion("Expected receipt-written interruption")
    } catch ReviewBlockerFailure.injectedInterruption {}
    try reviewRequire(try database.getFile(id: movedId) != nil && database.getFile(id: temporaryId) == nil,
                      "The remote-only crash fixture must stop before registering T→M")

    // 首次 receipt 协调之前，S 已被真正的新对象复用；为其准备完全不同的五层状态。
    try database.insertFile(id: sourceId, name: "new-object.txt", parentId: "ROOT", size: 99,
                            encryptedName: "new-object.txt", remotePath: "/remote/new-object.c9r")
    let reusedStableId = try database.stableItemIdentifier(for: sourceId)
    try reviewRequire(reusedStableId != sourceStableId,
                      "Source-key reuse must allocate a fresh stable identity")
    let newMetadata = FileMetadata(
        fileId: sourceId, name: "new-object.txt", parentId: "ROOT", isDirectory: false,
        syncStatus: .pendingUpload, localPath: payload.path, remotePath: "/remote/new-object.c9r",
        size: 99, localModifiedAt: Date(), etag: "new-base", remoteETag: "new-base")
    try service.metadataStore.updateMetadataPersistent(newMetadata)
    let newWAL = try committer.commitGeneration(
        payloadURL: payload, objectId: sourceId, parentId: "ROOT",
        name: "new-object.txt", isDirectory: false, remotePath: "/remote/new-object.c9r",
        operationType: "modifyContent", expectedBaseETag: "new-base", currentETag: "new-base", sourceStableId: reusedStableId)
    let newLegacy = try service.queue.enqueuePersistent(.encryptedUpload(
        fileId: sourceId, fileName: "new-object.txt", parentId: "ROOT",
        localPath: payload.path, vaultId: vaultId), expectedETag: "new-base", vaultId: vaultId, sourceStableId: reusedStableId)

    service.journalFaultInjector = nil
    try service.withJournalCommit {}

    // VFS：M 获胜；remote-only T 仅保留内部 T→M；新 S 及其身份不受影响。
    try reviewRequire(try database.getFile(id: movedId)?.name == "after.txt"
                      && database.getFile(id: temporaryId) == nil
                      && database.getFile(id: sourceId)?.size == 99,
                      "Receipt recovery must retain M, remove only temporary T and preserve new S")
    try reviewRequire(try database.resolveItemIdentifier(sourceStableId) == movedId
                      && database.resolveCurrentItemIdentifier(temporaryId) == movedId
                      && database.stableItemIdentifier(for: sourceId) == reusedStableId,
                      "Stable identity must remain on M and reused S must retain its new identity")
    // metadata/legacy：M 仍是 pendingMove 并收到上传基线；新 S 的操作与状态完全隔离。
    let recoveredMove = try service.metadataStore.getMetadataPersistent(fileId: movedId)
    let untouchedNew = try service.metadataStore.getMetadataPersistent(fileId: sourceId)
    try reviewRequire(recoveredMove?.name == "after.txt" && recoveredMove?.remotePath == "/remote/after.c9r"
                      && recoveredMove?.syncStatus == .pendingMove && recoveredMove?.etag == "etag-upload",
                      "M metadata must retain the user move and only merge the confirmed base revision")
    try reviewRequire(untouchedNew?.name == "new-object.txt" && untouchedNew?.size == 99
                      && untouchedNew?.remotePath == "/remote/new-object.c9r"
                      && untouchedNew?.syncStatus == .pendingUpload && untouchedNew?.etag == "new-base",
                      "Receipt recovery must not rewrite metadata for the new object at S")
    let remainingMoves = try service.queue.itemsForFilePersistent(fileId: movedId)
    let remainingNew = try service.queue.itemsForFilePersistent(fileId: sourceId)
    try reviewRequire(remainingMoves.count == 1 && remainingMoves[0].expectedETag == "etag-upload",
                      "Only M's move successor remains and receives the exact upload revision")
    try reviewRequire(remainingNew.count == 1 && remainingNew[0].id == newLegacy.id
                      && remainingNew[0].expectedETag == "new-base"
                      && service.queue.getCount() == 2,
                      "Original upload completion must leave new S legacy work untouched")
    try reviewRequire(try service.queue.legacyItemId(forWALOperation: uploadWAL.operationId) == nil
                      && !service.queue.pendingCommitEntries().contains { $0.id == "completion:\(uploadWAL.operationId)" },
                      "Recovery must retire only the original upload mirror, link and receipt")

    // sync_v2：O_U/G_U 精确归 M；O_N/G_N 与新 S 镜像保持 committed/dirty/原字段。
    let handle = try syncDatabase.getHandle()
    func scalar(_ sql: String) throws -> String {
        let statement = try SQLiteStatement(db: handle, sql: sql)
        statement.bindText(vaultId, at: 1)
        try reviewRequire(statement.step() == SQLITE_ROW, "Missing sync_v2 verification row")
        return statement.columnText(at: 0)
    }
    try reviewRequire(try scalar("SELECT object_id || '|' || phase FROM sync_operations_wal WHERE vault_id=? AND operation_id='\(uploadWAL.operationId)';") == "\(movedId)|succeeded"
                      && scalar("SELECT object_id || '|' || is_dirty FROM item_generations WHERE vault_id=? AND generation_id='\(uploadWAL.generationId)';") == "\(movedId)|0",
                      "Only the original upload operation and generation may move to M and complete")
    try reviewRequire(try scalar("SELECT name || '|' || remote_path || '|' || sync_status || '|' || etag FROM sync_items WHERE vault_id=? AND object_id='\(movedId)';") == "after.txt|/remote/after.c9r|localCommitted|etag-upload",
                      "M sync_v2 mirror must retain its pending move with the confirmed base ETag")
    try reviewRequire(try scalar("SELECT object_id || '|' || phase FROM sync_operations_wal WHERE vault_id=? AND operation_id='\(newWAL.operationId)';") == "\(sourceId)|committed"
                      && scalar("SELECT object_id || '|' || is_dirty FROM item_generations WHERE vault_id=? AND generation_id='\(newWAL.generationId)';") == "\(sourceId)|1",
                      "New S WAL and generation must remain pending and dirty")
    try reviewRequire(try scalar("SELECT name || '|' || remote_path || '|' || sync_status || '|' || current_generation FROM sync_items WHERE vault_id=? AND object_id='\(sourceId)';") == "new-object.txt|/remote/new-object.c9r|localCommitted|\(newWAL.generationId)",
                      "New S sync_v2 row must retain its own content state and current generation")
}

private func runContinuousPendingColdReopenChecks(root: URL) throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let vaultId = "continuous-pending-reopen-\(UUID().uuidString)"
    let sourceId = "continuous-source.c9r"
    let movedId = "continuous-moved.c9r"
    let finalId = "continuous-final.c9r"
    let temporaryId = "continuous-upload-temporary.c9r"
    let sourceRemotePath = "/remote/continuous-before.c9r"
    let movedRemotePath = "/remote/continuous-moved.c9r"
    let finalRemotePath = "/remote/continuous-final.c9r"
    let payload = root.appendingPathComponent("payload.bin")
    let acceptedBytes = Data("continuous pending accepted bytes".utf8)
    try acceptedBytes.write(to: payload)
    let acceptedAt = Date(timeIntervalSince1970: 1_700_000_321)
    let originalMetadata = FileMetadata(
        fileId: sourceId, name: "before.txt", parentId: "ROOT", isDirectory: false,
        syncStatus: .pendingUpload, localPath: payload.path, remotePath: sourceRemotePath,
        size: Int64(acceptedBytes.count), localModifiedAt: acceptedAt)

    // Accept and claim U at S, then accept S→M. All service/VFS instances are
    // discarded before M→N so the second relocation must use persisted identity.
    let seed: (wal: CommitReceipt, legacy: SyncQueueItem, claimed: SyncQueueItem, stableId: String) = try {
        let database = VFSDatabase(vaultId: vaultId, directory: root)
        try database.initialize(vaultId: vaultId, basePath: "/")
        defer { database.close() }
        let vfs = VirtualFileSystem(vaultId: vaultId)
        vfs.database = database
        vfs.isEncryptedVault = true
        let service = reviewMakeService(vaultId: vaultId, root: root)
        service.activeVFS = vfs
        let syncDatabase = try reviewUnwrap(service.syncDatabase, "Missing continuous-pending sync_v2 database")
        try database.insertFile(id: sourceId, name: "before.txt", parentId: "ROOT",
                                size: Int64(acceptedBytes.count), encryptedName: "before.txt",
                                remotePath: sourceRemotePath, modifiedAt: acceptedAt)
        let stableId = try database.stableItemIdentifier(for: sourceId)
        try service.metadataStore.updateMetadataPersistent(originalMetadata)
        let pair = try service.withJournalCommit { () throws -> (CommitReceipt, SyncQueueItem) in
            let wal = try service.commitGeneration(
                payloadURL: payload, objectId: sourceId, parentId: "ROOT",
                name: "before.txt", isDirectory: false, remotePath: sourceRemotePath,
                operationType: "createFile", expectedBaseETag: nil, currentETag: nil,
                sourceStableId: stableId, localModifiedAt: acceptedAt)
            let legacy = try service.queue.enqueuePersistent(.encryptedUpload(
                fileId: sourceId, fileName: "before.txt", parentId: "ROOT",
                localPath: payload.path, vaultId: vaultId),
                vaultId: vaultId, sourceStableId: stableId)
            return (try reviewUnwrap(wal, "Missing continuous-pending WAL receipt"), legacy)
        }
        guard let claimed = try service.queue.claimItem(id: pair.1.id) else {
            throw ReviewBlockerFailure.assertion("Continuous-pending fixture cannot claim L_U")
        }
        let walQueue = SyncOperationsWALQueue(
            syncDatabase: syncDatabase, vaultId: vaultId, legacyQueue: service.queue)
        try reviewRequire(try walQueue.claimWAL(operationId: pair.0.operationId) != nil,
                          "Continuous-pending fixture must keep O_U sending")

        try database.connection.withTransaction {
            try database.deleteFile(id: sourceId, preservingIdentityForRekey: true)
            try database.insertFile(id: movedId, name: "moved.txt", parentId: "ROOT",
                                    size: Int64(acceptedBytes.count), encryptedName: "moved.txt",
                                    remotePath: movedRemotePath, modifiedAt: acceptedAt)
            try database.recordItemAlias(from: sourceId, to: movedId, discardTargetIdentity: true)
        }
        service.metadataStore.moveMetadata(
            from: sourceId, to: movedId, newParentId: "ROOT", newName: "moved.txt",
            newRemotePath: movedRemotePath, fallbackStatus: .pendingMove)
        try reviewRequire(service.queue.updatePendingOperation(
            oldFileId: sourceId, newFileId: movedId, newRemotePath: movedRemotePath,
            newName: "moved.txt", newParentId: "ROOT", sourceRemotePath: sourceRemotePath),
                          "Continuous-pending fixture cannot accept S→M")
        try service.recordPendingMovePresentation(
            oldObjectId: sourceId, oldParentId: "ROOT", newParentId: "ROOT",
            sourceStableId: stableId)
        try reviewRequire(try database.resolveItemIdentifier(stableId) == movedId
                          && service.queue.itemsForFilePersistent(fileId: sourceId).count == 1
                          && service.queue.itemsForFilePersistent(fileId: movedId).count == 1,
                          "S→M must persist one claimed upload and one pending move before reopen")
        return (pair.0, pair.1, claimed, stableId)
    }()

    do {
        let database = VFSDatabase(vaultId: vaultId, directory: root)
        try database.initialize(vaultId: vaultId, basePath: "/")
        defer { database.close() }
        let vfs = VirtualFileSystem(vaultId: vaultId)
        vfs.database = database
        vfs.isEncryptedVault = true
        let service = reviewMakeService(vaultId: vaultId, root: root)
        service.activeVFS = vfs
        let syncDatabase = try reviewUnwrap(service.syncDatabase, "Missing reopened continuous-pending sync_v2 database")
        try reviewRequire(try database.resolveItemIdentifier(seed.stableId) == movedId
                          && database.stableItemIdentifier(for: movedId) == seed.stableId,
                          "Cold reopen must restore the original stable identity at M")

        // Accept M→N without any live object from the S→M process. The old
        // upload remains claimed at S; only its unique presentation mirror moves.
        try database.connection.withTransaction {
            try database.deleteFile(id: movedId, preservingIdentityForRekey: true)
            try database.insertFile(id: finalId, name: "final.txt", parentId: "ROOT",
                                    size: Int64(acceptedBytes.count), encryptedName: "final.txt",
                                    remotePath: finalRemotePath, modifiedAt: acceptedAt)
            try database.recordItemAlias(from: movedId, to: finalId, discardTargetIdentity: true)
        }
        service.metadataStore.moveMetadata(
            from: movedId, to: finalId, newParentId: "ROOT", newName: "final.txt",
            newRemotePath: finalRemotePath, fallbackStatus: .pendingMove)
        try reviewRequire(service.queue.updatePendingOperation(
            oldFileId: movedId, newFileId: finalId, newRemotePath: finalRemotePath,
            newName: "final.txt", newParentId: "ROOT", sourceRemotePath: movedRemotePath),
                          "Cold-reopened service cannot accept M→N")
        try service.recordPendingMovePresentation(
            oldObjectId: movedId, oldParentId: "ROOT", newParentId: "ROOT",
            sourceStableId: seed.stableId)

        let originalUploads = try service.queue.itemsForFilePersistent(fileId: sourceId)
        let finalMoves = try service.queue.itemsForFilePersistent(fileId: finalId)
        try reviewRequire(originalUploads.count == 1 && originalUploads[0].id == seed.legacy.id
                          && originalUploads[0].startedAt != nil
                          && service.queue.itemsForFilePersistent(fileId: movedId).isEmpty
                          && finalMoves.count == 1,
                          "M→N must retain only claimed L_U at S and one rewritten move at N")
        if case let .move(_, source, target) = finalMoves[0].operation {
            try reviewRequire(source == sourceRemotePath && target == finalRemotePath,
                              "Continuous pending move must keep the original remote source and final target")
        } else {
            throw ReviewBlockerFailure.assertion("Continuous-pending successor is not a move")
        }

        let confirmed = VirtualFileItem(
            id: temporaryId, name: "before.txt", isDirectory: false,
            size: Int64(acceptedBytes.count), modifiedAt: acceptedAt, parentId: "ROOT",
            remotePath: sourceRemotePath, etag: "continuous-upload-etag")
        let completion = SyncWALCompletion(
            operationId: seed.wal.operationId, objectId: sourceId,
            generationId: seed.wal.generationId, operationType: "createFile")
        let synthetic = SyncQueueItem(
            id: seed.wal.operationId, operation: seed.claimed.operation, vaultId: vaultId, sourceStableId: seed.stableId)
        try service.withJournalCommit {
            _ = try service.commitCompletedOperation(
                synthetic,
                result: SyncService.QueueResult(
                    etag: "continuous-upload-etag", remotePath: sourceRemotePath,
                    replacement: confirmed),
                metadataFallback: originalMetadata, wal: completion,
                legacyItemId: seed.legacy.id, sourceStableId: seed.stableId)
        }

        try reviewRequire(try database.getFile(id: finalId)?.name == "final.txt"
                          && database.getFile(id: sourceId) == nil
                          && database.getFile(id: movedId) == nil
                          && database.getFile(id: temporaryId) == nil
                          && database.resolveItemIdentifier(seed.stableId) == finalId
                          && database.resolveCurrentItemIdentifier(temporaryId) == finalId,
                          "Old upload completion must fold T into the current N without resurrecting S or M")
        let finalMetadata = try service.metadataStore.getMetadataPersistent(fileId: finalId)
        try reviewRequire(finalMetadata?.name == "final.txt"
                          && finalMetadata?.remotePath == finalRemotePath
                          && finalMetadata?.size == Int64(acceptedBytes.count)
                          && finalMetadata?.localModifiedAt == acceptedAt
                          && finalMetadata?.syncStatus == .pendingMove
                          && finalMetadata?.etag == "continuous-upload-etag",
                          "Completion must preserve N presentation and merge only U's confirmed base revision")
        let remaining = try service.queue.itemsForFilePersistent(fileId: finalId)
        try reviewRequire(remaining.count == 1 && remaining[0].expectedETag == "continuous-upload-etag"
                          && service.queue.getCount() == 1
                          && !service.queue.hasCommitEntry(id: "completion:\(seed.wal.operationId)"),
                          "Completion must retire only L_U/receipt and hand its ETag to the N move")

        let handle = try syncDatabase.getHandle()
        func scalar(_ sql: String) throws -> String {
            let statement = try SQLiteStatement(db: handle, sql: sql)
            statement.bindText(vaultId, at: 1)
            try reviewRequire(statement.step() == SQLITE_ROW, "Missing continuous-pending verification row")
            return statement.columnText(at: 0)
        }
        try reviewRequire(try scalar("SELECT object_id || '|' || phase FROM sync_operations_wal WHERE vault_id=? AND operation_id='\(seed.wal.operationId)';") == "\(finalId)|succeeded"
                          && scalar("SELECT object_id || '|' || is_dirty FROM item_generations WHERE vault_id=? AND generation_id='\(seed.wal.generationId)';") == "\(finalId)|0",
                          "Only O_U/G_U may move through the stable identity chain to N and complete")
        try reviewRequire(try scalar("SELECT name || '|' || remote_path || '|' || sync_status || '|' || etag FROM sync_items WHERE vault_id=? AND object_id='\(finalId)';") == "final.txt|\(finalRemotePath)|localCommitted|continuous-upload-etag",
                          "N sync_v2 mirror must retain the final user location and pending successor")
        try reviewRequire(try scalar("SELECT accepted_name || '|' || accepted_modified_at FROM item_generations WHERE vault_id=? AND generation_id='\(seed.wal.generationId)';") == "before.txt|\(acceptedAt.timeIntervalSince1970)",
                          "Generation metadata must remain the accepted U snapshot after S→M→N")
    }

    // A second cold reopen proves Finder identity, queue ownership and receipt
    // retirement are durable rather than same-process alias state.
    do {
        let database = VFSDatabase(vaultId: vaultId, directory: root)
        try database.initialize(vaultId: vaultId, basePath: "/")
        defer { database.close() }
        let service = reviewMakeService(vaultId: vaultId, root: root)
        try reviewRequire(try database.resolveItemIdentifier(seed.stableId) == finalId
                          && database.stableItemIdentifier(for: finalId) == seed.stableId
                          && database.resolveCurrentItemIdentifier(temporaryId) == finalId,
                          "Second cold reopen must preserve one stable Finder item at N")
        let finalMoves = try service.queue.itemsForFilePersistent(fileId: finalId)
        try reviewRequire(finalMoves.count == 1 && finalMoves[0].expectedETag == "continuous-upload-etag"
                          && service.queue.getCount() == 1
                          && service.queue.pendingCommitEntries().isEmpty,
                          "Second cold reopen must retain only N's pending move with the confirmed base ETag")
    }
}

private func runSameKeyInflightReceiptChecks(root: URL, knownIdentity:Bool = true) throws {
    let vaultId = "same-key-inflight-\(UUID().uuidString)"
    let database = VFSDatabase(vaultId: vaultId, directory: root)
    try database.initialize(vaultId: vaultId, basePath: "/")
    defer { database.close() }
    let vfs = VirtualFileSystem(vaultId: vaultId)
    vfs.database = database
    vfs.isEncryptedVault = true
    let service = reviewMakeService(vaultId: vaultId, root: root)
    service.activeVFS = vfs

    let sourceId = "file_same-key-source.c9r"
    let movedId = "file_same-key-moved.c9r"
    try database.insertFile(id: sourceId, name: "same-before.txt", parentId: "ROOT", size: 17,
                            encryptedName: "same-before.txt", remotePath: "/remote/same-before.c9r")
    let sourceStableId = try database.stableItemIdentifier(for: sourceId)
    let metadata = FileMetadata(
        fileId: sourceId, name: "same-before.txt", parentId: "ROOT", isDirectory: false,
        syncStatus: .pendingUpload, localPath: root.appendingPathComponent("payload").path,
        remotePath: "/remote/same-before.c9r", size: 17, localModifiedAt: Date())
    try service.metadataStore.updateMetadataPersistent(metadata)
    let upload = try service.queue.enqueuePersistent(.encryptedUpload(
        fileId: sourceId, fileName: "same-before.txt", parentId: "ROOT",
        localPath: metadata.localPath ?? "", vaultId: vaultId), vaultId: vaultId, sourceStableId: knownIdentity ? sourceStableId : nil)
    guard let claimed = try service.queue.claimItem(id: upload.id) else {
        throw ReviewBlockerFailure.assertion("Same-key fixture cannot claim its upload")
    }
    try database.connection.withTransaction {
        try database.deleteFile(id: sourceId, preservingIdentityForRekey: true)
        try database.insertFile(id: movedId, name: "same-after.txt", parentId: "ROOT", size: 17,
                                encryptedName: "same-after.txt", remotePath: "/remote/same-after.c9r")
        try database.recordItemAlias(from: sourceId, to: movedId, discardTargetIdentity: true)
    }
    service.metadataStore.moveMetadata(
        from: sourceId, to: movedId, newParentId: "ROOT", newName: "same-after.txt",
        newRemotePath: "/remote/same-after.c9r", fallbackStatus: .pendingMove)
    try reviewRequire(service.queue.updatePendingOperation(
        oldFileId: sourceId, newFileId: movedId, newRemotePath: "/remote/same-after.c9r",
        newName: "same-after.txt", newParentId: "ROOT", sourceRemotePath: "/remote/same-before.c9r"),
                      "Same-key fixture cannot create its move successor")

    let exactMoves = try service.queue.itemsForFilePersistent(fileId:movedId)
    let exactSuccessor = try service.queue.findMoveSuccessor(sourcePath:"/remote/same-before.c9r",excludeId:upload.id)
    try reviewRequire(exactMoves.count==1 && (knownIdentity
        ? exactMoves[0].sourceStableId==sourceStableId && exactSuccessor?.movedId==movedId
        : exactMoves[0].sourceStableId==nil && exactSuccessor==nil),
        "Positive must own exact dependency; historical nil identity must not be inferred by path")
    // 生产 Cryptomator 上传按原名称确认时 T==S。修复后的 provider 见此 alias
    // 不再预先物化 S；receipt 仍须完成 M 的 metadata/legacy handoff。
    let confirmed = VirtualFileItem(
        id: sourceId, name: "same-before.txt", isDirectory: false, size: 17,
        modifiedAt: Date(), parentId: "ROOT", remotePath: "/remote/same-before.c9r", etag: "same-key-etag")
    if !knownIdentity {
        var held = false
        do {
            _ = try service.withJournalCommit {
                try service.commitCompletedOperation(claimed,
                    result:SyncService.QueueResult(etag:confirmed.etag,remotePath:confirmed.remotePath,replacement:confirmed),
                    metadataFallback:metadata,sourceStableId:sourceStableId)
            }
        } catch is PendingRelocationRetryableError { held = true }
        let remaining = try service.queue.itemsForFilePersistent(fileId:movedId)
        try reviewRequire(held && remaining.count==1 && remaining[0].expectedETag==nil &&
            service.queue.hasCommitEntry(id:"completion:\(claimed.id)") &&
            database.getFile(id:sourceId)==nil && database.resolveItemIdentifier(sourceStableId)==movedId,
            "Unproven historical successor retains receipt and owner, never adopts an old revision by path")
        return
    }
    _ = try service.withJournalCommit {
        try service.commitCompletedOperation(
            claimed,
            result: SyncService.QueueResult(etag: "same-key-etag", remotePath: confirmed.remotePath,
                                            replacement: confirmed),
            metadataFallback: metadata, sourceStableId: sourceStableId)
    }
    try reviewRequire(try database.getFile(id: sourceId) == nil
                      && database.getFile(id: movedId)?.name == "same-after.txt"
                      && database.resolveItemIdentifier(sourceStableId) == movedId,
                      "T==S must not recreate the old source beside the user's M")
    let successor = try service.queue.itemsForFilePersistent(fileId: movedId)
    try reviewRequire(successor.count == 1 && successor[0].expectedETag == "same-key-etag"
                      && service.queue.getCount() == 1
                      && service.metadataStore.getMetadataPersistent(fileId: movedId)?.syncStatus == .pendingMove,
                      "T==S completion must retire only L_U and hand off the confirmed revision to V_M")

    // 若真实新对象已经复用 S，同键回执不得把新 S 当作临时项删除或退休。
    try database.insertFile(id: sourceId, name: "genuinely-new.txt", parentId: "ROOT", size: 99,
                            encryptedName: "genuinely-new.txt", remotePath: "/remote/genuinely-new.c9r")
    let reusedStable = try database.stableItemIdentifier(for: sourceId)
    let reusedResult = try database.reconcileUploadedItem(
        oldId: sourceId, item: confirmed, expectedSourceStableId: sourceStableId)
    try reviewRequire(reusedResult.currentItem.id == movedId && reusedResult.sourceKeyReused
                      && !reusedResult.didReconcile,
                      "T==S with a genuine new S must report source reuse and retain M")
    try reviewRequire(try database.getFile(id: sourceId)?.size == 99
                      && database.stableItemIdentifier(for: sourceId) == reusedStable
                      && database.getFile(id: movedId) != nil,
                      "T==S source reuse must preserve both the new S identity and original M")

    let repositoryRoot = reviewRepositoryRoot()
    let providerSource = try String(contentsOf: repositoryRoot
        .appendingPathComponent("Sources/CloudDriveVFS/Providers/EncryptedVFSProvider.swift"), encoding: .utf8)
    try reviewRequire(providerSource.contains("guard materializeLocally else { return item }\n        try insertItemIntoDatabase(item)")
                      && providerSource.contains("progress: progress, materializeLocally: false"),
                      "Queue uploads must be remote-only; an alias check cannot make later cache/metadata writes atomic")
    let executionSource = try String(contentsOf: repositoryRoot
        .appendingPathComponent("Sources/CloudDriveSync/SyncService+Execution.swift"), encoding: .utf8)
    try reviewRequire(executionSource.contains("vfs.uploadFileForSync(localURL:")
                      && !executionSource.contains("mutateMetadata(fileId: uploaded.id)"),
                      "Execution must not persist metadata through an unverified uploaded.id before receipt coordination")
    let recoverySource = try String(contentsOf: repositoryRoot
        .appendingPathComponent("Sources/CloudDriveSync/SyncService+JournalRecovery.swift"), encoding: .utf8)
    try reviewRequire(!recoverySource.contains("confirmed.id != originalId"),
                      "Every encrypted upload replacement, including T==S, must enter receipt identity coordination")
}

private func runSameKeyReusedSourceCompletionChecks(root: URL) throws {
    let vaultId = "same-key-reused-completion-\(UUID().uuidString)"
    let database = VFSDatabase(vaultId: vaultId, directory: root)
    try database.initialize(vaultId: vaultId, basePath: "/")
    defer { database.close() }
    let vfs = VirtualFileSystem(vaultId: vaultId)
    vfs.database = database
    vfs.isEncryptedVault = true
    let service = reviewMakeService(vaultId: vaultId, root: root)
    service.activeVFS = vfs
    let syncDatabase = try reviewUnwrap(service.syncDatabase, "Missing same-key completion sync_v2 database")
    let committer = SyncGenerationCommitter(syncDatabase: syncDatabase, vaultId: vaultId)
    let payload = root.appendingPathComponent("payload.bin")
    try Data("same-key reused source payload".utf8).write(to: payload)

    let sourceId = "file_same-key-reused-source.c9r"
    let movedId = "file_same-key-reused-moved.c9r"
    try database.insertFile(id: sourceId, name: "before.txt", parentId: "ROOT", size: 17,
                            encryptedName: "before.txt", remotePath: "/remote/before.c9r")
    let sourceStableId = try database.stableItemIdentifier(for: sourceId)
    let originalMetadata = FileMetadata(
        fileId: sourceId, name: "before.txt", parentId: "ROOT", isDirectory: false,
        syncStatus: .pendingUpload, localPath: payload.path,
        remotePath: "/remote/before.c9r", size: 17, localModifiedAt: Date())
    try service.metadataStore.updateMetadataPersistent(originalMetadata)
    let pair = try service.withJournalCommit { () throws -> (CommitReceipt, SyncQueueItem) in
        let wal = try committer.commitGeneration(
            payloadURL: payload, objectId: sourceId, parentId: "ROOT",
            name: "before.txt", isDirectory: false, remotePath: "/remote/before.c9r",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil, sourceStableId: sourceStableId)
        let legacy = try service.queue.enqueuePersistent(.encryptedUpload(
            fileId: sourceId, fileName: "before.txt", parentId: "ROOT",
            localPath: payload.path, vaultId: vaultId), vaultId: vaultId, sourceStableId: sourceStableId)
        return (wal, legacy)
    }
    let uploadWAL = pair.0
    let legacyUpload = pair.1
    guard let claimed = try service.queue.claimItem(id: legacyUpload.id) else {
        throw ReviewBlockerFailure.assertion("Same-key reused-source fixture cannot claim L_U")
    }

    // 用户 S→M 已被接受；生产 legacy-only move 不改写 sync_v2 的 S 镜像。
    try database.connection.withTransaction {
        try database.deleteFile(id: sourceId, preservingIdentityForRekey: true)
        try database.insertFile(id: movedId, name: "after.txt", parentId: "ROOT", size: 17,
                                encryptedName: "after.txt", remotePath: "/remote/after.c9r")
        try database.recordItemAlias(from: sourceId, to: movedId, discardTargetIdentity: true)
    }
    service.metadataStore.moveMetadata(
        from: sourceId, to: movedId, newParentId: "ROOT", newName: "after.txt",
        newRemotePath: "/remote/after.c9r", fallbackStatus: .pendingMove)
    try reviewRequire(service.queue.updatePendingOperation(
        oldFileId: sourceId, newFileId: movedId, newRemotePath: "/remote/after.c9r",
        newName: "after.txt", newParentId: "ROOT", sourceRemotePath: "/remote/before.c9r"),
                      "Same-key reused-source fixture cannot create V_M")

    let exactMoves = try service.queue.itemsForFilePersistent(fileId:movedId)
    let exactSuccessor = try service.queue.findMoveSuccessor(sourcePath:"/remote/before.c9r",excludeId:legacyUpload.id)
    try reviewRequire(exactMoves.count==1 && exactMoves[0].sourceStableId==sourceStableId &&
                      exactSuccessor?.movedId==movedId && exactSuccessor?.targetPath=="/remote/after.c9r",
                      "Positive fixture requires actual same-owner persisted dependency, not path inference")

    // 在 finalizeCompletion 之前，真正的另一对象复用了 S，并拥有独立五层状态。
    try database.insertFile(id: sourceId, name: "new-source.txt", parentId: "ROOT", size: 99,
                            encryptedName: "new-source.txt", remotePath: "/remote/new-source.c9r")
    let reusedStableId = try database.stableItemIdentifier(for: sourceId)
    try reviewRequire(reusedStableId != sourceStableId,
                      "Same-key source reuse must allocate a fresh stable identity")
    let newMetadata = FileMetadata(
        fileId: sourceId, name: "new-source.txt", parentId: "ROOT", isDirectory: false,
        syncStatus: .pendingUpload, localPath: payload.path, remotePath: "/remote/new-source.c9r",
        size: 99, localModifiedAt: Date(), etag: "new-source-base", remoteETag: "new-source-base")
    try service.metadataStore.updateMetadataPersistent(newMetadata)
    let newWAL = try committer.commitGeneration(
        payloadURL: payload, objectId: sourceId, parentId: "ROOT",
        name: "new-source.txt", isDirectory: false, remotePath: "/remote/new-source.c9r",
        operationType: "modifyContent", expectedBaseETag: "new-source-base", currentETag: "new-source-base", sourceStableId: reusedStableId)
    let newLegacy = try service.queue.enqueuePersistent(.encryptedUpload(
        fileId: sourceId, fileName: "new-source.txt", parentId: "ROOT",
        localPath: payload.path, vaultId: vaultId), expectedETag: "new-source-base", vaultId: vaultId, sourceStableId: reusedStableId)

    // T==S 不物化临时行；当前 S 已是新对象。第一次完成推进到 WAL 后崩溃，
    // 随后由持久 receipt 重放，覆盖真实 finalizeCompletion 与 crash replay 两条路径。
    let confirmed = VirtualFileItem(
        id: sourceId, name: "before.txt", isDirectory: false, size: 17,
        modifiedAt: Date(), parentId: "ROOT", remotePath: "/remote/before.c9r", etag: "same-key-reused-etag")
    let synthetic = SyncQueueItem(id: uploadWAL.operationId, operation: claimed.operation, vaultId: vaultId, sourceStableId: sourceStableId)
    let completion = SyncWALCompletion(
        operationId: uploadWAL.operationId, objectId: sourceId,
        generationId: uploadWAL.generationId, operationType: "createFile")
    service.journalFaultInjector = {
        if $0 == .completionWALWritten { throw ReviewBlockerFailure.injectedInterruption }
    }
    do {
        _ = try service.commitCompletedOperation(
            synthetic,
            result: SyncService.QueueResult(etag: confirmed.etag, remotePath: confirmed.remotePath,
                                            replacement: confirmed),
            metadataFallback: originalMetadata, wal: completion,
            legacyItemId: legacyUpload.id, sourceStableId: sourceStableId)
        throw ReviewBlockerFailure.assertion("Expected same-key reused-source post-WAL interruption")
    } catch ReviewBlockerFailure.injectedInterruption {}

    let handle = try syncDatabase.getHandle()
    func scalar(_ sql: String) throws -> String {
        let statement = try SQLiteStatement(db: handle, sql: sql)
        statement.bindText(vaultId, at: 1)
        try reviewRequire(statement.step() == SQLITE_ROW, "Missing same-key completion verification row")
        return statement.columnText(at: 0)
    }
    func verifyPreservedSource(_ phase: String) throws {
        try reviewRequire(try database.getFile(id: sourceId)?.size == 99
                          && database.stableItemIdentifier(for: sourceId) == reusedStableId
                          && database.getFile(id: movedId)?.name == "after.txt"
                          && database.resolveItemIdentifier(sourceStableId) == movedId,
                          "\(phase): T==S completion must preserve new S and original M identities")
        let currentNewMetadata = try service.metadataStore.getMetadataPersistent(fileId: sourceId)
        try reviewRequire(currentNewMetadata?.name == "new-source.txt"
                          && currentNewMetadata?.size == 99
                          && currentNewMetadata?.syncStatus == .pendingUpload
                          && currentNewMetadata?.etag == "new-source-base",
                          "\(phase): receipt must not mutate the genuinely new S metadata")
        try reviewRequire(try scalar("SELECT name || '|' || remote_path || '|' || sync_status || '|' || etag || '|' || current_generation FROM sync_items WHERE vault_id=? AND object_id='\(sourceId)';") == "new-source.txt|/remote/new-source.c9r|localCommitted|new-source-base|\(newWAL.generationId)",
                          "\(phase): new S sync_items mirror must remain byte-for-byte owned by its new generation")
        try reviewRequire(try scalar("SELECT object_id || '|' || phase FROM sync_operations_wal WHERE vault_id=? AND operation_id='\(newWAL.operationId)';") == "\(sourceId)|committed"
                          && scalar("SELECT object_id || '|' || is_dirty FROM item_generations WHERE vault_id=? AND generation_id='\(newWAL.generationId)';") == "\(sourceId)|1",
                          "\(phase): new S WAL/generation must remain pending and dirty")
        let remainingNew = try service.queue.itemsForFilePersistent(fileId: sourceId)
        let preservedNewOperation = remainingNew.first { $0.id == newLegacy.id }
        try reviewRequire(preservedNewOperation?.expectedETag == "new-source-base"
                          && preservedNewOperation?.operation.fileId == sourceId,
                          "\(phase): new S legacy operation must remain untouched")
    }
    try verifyPreservedSource("first completion")
    try reviewRequire(try service.queue.hasCommitEntry(id: "completion:\(uploadWAL.operationId)")
                      && service.queue.itemsForFilePersistent(fileId: movedId).count == 1
                      && service.queue.getCount() == 3,
                      "Post-WAL interruption must retain L_U, V_M, new S operation and the durable receipt")

    service.journalFaultInjector = nil
    try service.withJournalCommit {}
    try verifyPreservedSource("crash replay")
    let remainingMoves = try service.queue.itemsForFilePersistent(fileId: movedId)
    try reviewRequire(remainingMoves.count == 1 && remainingMoves[0].expectedETag == "same-key-reused-etag"
                      && service.queue.getCount() == 2
                      && !service.queue.hasCommitEntry(id: "completion:\(uploadWAL.operationId)"),
                      "Replay must retire only L_U/receipt and hand the confirmed ETag to V_M")
    try reviewRequire(try scalar("SELECT object_id || '|' || phase FROM sync_operations_wal WHERE vault_id=? AND operation_id='\(uploadWAL.operationId)';") == "\(movedId)|succeeded"
                      && scalar("SELECT object_id || '|' || is_dirty FROM item_generations WHERE vault_id=? AND generation_id='\(uploadWAL.generationId)';") == "\(movedId)|0",
                      "Only original O_U/G_U may be reassociated to M and confirmed")
    try reviewRequire(try scalar("SELECT name || '|' || remote_path || '|' || sync_status || '|' || etag FROM sync_items WHERE vault_id=? AND object_id='\(movedId)';") == "after.txt|/remote/after.c9r|localCommitted|same-key-reused-etag"
                      && service.metadataStore.getMetadataPersistent(fileId: movedId)?.syncStatus == .pendingMove,
                      "M must retain its user location and pending move after first completion and replay")
}

private func runDirectUploadReceiptChecks(root: URL) throws {
    // Ordinary direct upload (T==S): accepted size/mtime survive receipt coordination.
    do {
        let vaultId = "direct-same-key-\(UUID().uuidString)"
        let database = VFSDatabase(vaultId: vaultId, directory: root.appendingPathComponent("ordinary"))
        try database.initialize(vaultId: vaultId, basePath: "/")
        defer { database.close() }
        let vfs = VirtualFileSystem(vaultId: vaultId)
        vfs.database = database
        let service = reviewMakeService(vaultId: vaultId, root: root.appendingPathComponent("ordinary"))
        service.activeVFS = vfs
        let sourceId = "/direct-normal.txt"
        let acceptedAt = Date(timeIntervalSince1970: 1_700_000_123)
        let payload = root.appendingPathComponent("ordinary-payload.bin")
        try Data(repeating: 0x5a, count: 23).write(to: payload)
        try database.insertFile(id: sourceId, name: "direct-normal.txt", parentId: "ROOT", size: 23,
                                encryptedName: "direct-normal.txt", remotePath: sourceId,
                                modifiedAt: acceptedAt)
        let stableId = try database.stableItemIdentifier(for: sourceId)
        let metadata = FileMetadata(fileId: sourceId, name: "direct-normal.txt", parentId: "ROOT",
                                    isDirectory: false, syncStatus: .pendingUpload,
                                    localPath: payload.path, remotePath: sourceId, size: 23,
                                    localModifiedAt: acceptedAt)
        try service.metadataStore.updateMetadataPersistent(metadata)
        let upload = try service.queue.enqueuePersistent(.upload(
            fileId: sourceId, localPath: payload.path, remotePath: sourceId),
            vaultId: vaultId, sourceStableId: stableId)
        _ = try service.withJournalCommit {
            try service.commitCompletedOperation(
                upload, result: SyncService.QueueResult(etag: "direct-normal-etag", remotePath: sourceId),
                metadataFallback: metadata, sourceStableId: stableId)
        }
        let persisted = try service.metadataStore.getMetadataPersistent(fileId: sourceId)
        try reviewRequire(persisted?.size == 23 && persisted?.localModifiedAt == acceptedAt
                          && persisted?.etag == "direct-normal-etag" && persisted?.syncStatus == .synced,
                          "Direct T==S completion must preserve accepted size/mtime and commit its confirmed ETag")
        try reviewRequire(try database.getFile(id: sourceId)?.size == 23
                          && database.getFile(id: sourceId)?.modifiedAt == acceptedAt
                          && database.stableItemIdentifier(for: sourceId) == stableId,
                          "Direct T==S completion must retain one VFS row and its original stable identity")
        try reviewRequire(service.queue.getCount() == 0 && (try service.queue.pendingCommitEntries()).isEmpty,
                          "Direct T==S completion must retire its queue row and receipt")
    }

    // Direct S→M with a genuinely new S: no old receipt write may leak into the new object.
    do {
        let vaultId = "direct-reused-key-\(UUID().uuidString)"
        let caseRoot = root.appendingPathComponent("reused")
        let database = VFSDatabase(vaultId: vaultId, directory: caseRoot)
        try database.initialize(vaultId: vaultId, basePath: "/")
        defer { database.close() }
        let vfs = VirtualFileSystem(vaultId: vaultId)
        vfs.database = database
        let service = reviewMakeService(vaultId: vaultId, root: caseRoot)
        service.activeVFS = vfs
        let syncDatabase = try reviewUnwrap(service.syncDatabase, "Missing direct receipt sync_v2 database")
        let committer = SyncGenerationCommitter(syncDatabase: syncDatabase, vaultId: vaultId)
        let payload = caseRoot.appendingPathComponent("payload.bin")
        try Data("direct reused source payload".utf8).write(to: payload)
        let sourceId = "/direct-before.txt"
        let movedId = "/direct-after.txt"
        let acceptedAt = Date(timeIntervalSince1970: 1_700_000_223)
        try database.insertFile(id: sourceId, name: "direct-before.txt", parentId: "ROOT", size: 17,
                                encryptedName: "direct-before.txt", remotePath: sourceId,
                                modifiedAt: acceptedAt)
        let oldStableId = try database.stableItemIdentifier(for: sourceId)
        let oldMetadata = FileMetadata(fileId: sourceId, name: "direct-before.txt", parentId: "ROOT",
                                       isDirectory: false, syncStatus: .pendingUpload,
                                       localPath: payload.path, remotePath: sourceId, size: 17,
                                       localModifiedAt: acceptedAt)
        try service.metadataStore.updateMetadataPersistent(oldMetadata)
        let pair = try service.withJournalCommit { () throws -> (CommitReceipt, SyncQueueItem) in
            let wal = try committer.commitGeneration(
                payloadURL: payload, objectId: sourceId, parentId: nil,
                name: "direct-before.txt", isDirectory: false, remotePath: sourceId,
                operationType: "createFile", expectedBaseETag: nil, currentETag: nil,
                sourceStableId: oldStableId, localModifiedAt: acceptedAt)
            let legacy = try service.queue.enqueuePersistent(.upload(
                fileId: sourceId, localPath: payload.path, remotePath: sourceId),
                vaultId: vaultId, sourceStableId: oldStableId)
            return (wal, legacy)
        }
        guard let claimed = try service.queue.claimItem(id: pair.1.id) else {
            throw ReviewBlockerFailure.assertion("Direct reused-key fixture cannot claim its upload")
        }
        try database.connection.withTransaction {
            try database.deleteFile(id: sourceId, preservingIdentityForRekey: true)
            try database.insertFile(id: movedId, name: "direct-after.txt", parentId: "ROOT", size: 17,
                                    encryptedName: "direct-after.txt", remotePath: movedId,
                                    modifiedAt: acceptedAt)
            try database.recordItemAlias(from: sourceId, to: movedId, discardTargetIdentity: true)
        }
        service.metadataStore.moveMetadata(from: sourceId, to: movedId, newParentId: "ROOT",
                                           newName: "direct-after.txt", newRemotePath: movedId,
                                           fallbackStatus: .pendingMove)
        try reviewRequire(service.queue.updatePendingOperation(
            oldFileId: sourceId, newFileId: movedId, newRemotePath: movedId,
            newName: "direct-after.txt", newParentId: "ROOT", sourceRemotePath: sourceId),
                          "Direct reused-key fixture cannot create its move successor")

        try database.insertFile(id: sourceId, name: "direct-new.txt", parentId: "ROOT", size: 99,
                                encryptedName: "direct-new.txt", remotePath: sourceId)
        let newStableId = try database.stableItemIdentifier(for: sourceId)
        let newMetadata = FileMetadata(fileId: sourceId, name: "direct-new.txt", parentId: "ROOT",
                                       isDirectory: false, syncStatus: .pendingUpload,
                                       localPath: payload.path, remotePath: sourceId, size: 99,
                                       localModifiedAt: Date(timeIntervalSince1970: 1_700_000_333),
                                       etag: "direct-new-base", remoteETag: "direct-new-base")
        try service.metadataStore.updateMetadataPersistent(newMetadata)
        let newWAL = try committer.commitGeneration(
            payloadURL: payload, objectId: sourceId, parentId: nil,
            name: "direct-new.txt", isDirectory: false, remotePath: sourceId,
            operationType: "modifyContent", expectedBaseETag: "direct-new-base",
            currentETag: "direct-new-base", sourceStableId: newStableId,
            localModifiedAt: newMetadata.localModifiedAt)
        let newLegacy = try service.queue.enqueuePersistent(.upload(
            fileId: sourceId, localPath: payload.path, remotePath: sourceId),
            expectedETag: "direct-new-base", vaultId: vaultId, sourceStableId: newStableId)
        let synthetic = SyncQueueItem(id: pair.0.operationId, operation: claimed.operation,
                                      createdAt: claimed.createdAt, retryCount: claimed.retryCount,
                                      expectedETag: claimed.expectedETag, vaultId: vaultId,
                                      sourceStableId: oldStableId)
        let completion = SyncWALCompletion(operationId: pair.0.operationId, objectId: sourceId,
                                           generationId: pair.0.generationId, operationType: "createFile")
        _ = try service.withJournalCommit {
            try service.commitCompletedOperation(
                synthetic, result: SyncService.QueueResult(etag: "direct-old-etag", remotePath: sourceId),
                metadataFallback: oldMetadata, wal: completion, legacyItemId: claimed.id,
                sourceStableId: oldStableId)
        }

        try reviewRequire(try database.getFile(id: sourceId)?.size == 99
                          && database.stableItemIdentifier(for: sourceId) == newStableId
                          && database.getFile(id: movedId)?.name == "direct-after.txt"
                          && database.resolveItemIdentifier(oldStableId) == movedId,
                          "Direct reused-S receipt must preserve new S and the original object's current M")
        let currentNew = try service.metadataStore.getMetadataPersistent(fileId: sourceId)
        try reviewRequire(currentNew?.name == "direct-new.txt" && currentNew?.size == 99
                          && currentNew?.etag == "direct-new-base"
                          && currentNew?.localModifiedAt == newMetadata.localModifiedAt,
                          "Direct old receipt must not overwrite new S metadata")
        let remainingNew = try service.queue.itemsForFilePersistent(fileId: sourceId)
        try reviewRequire(remainingNew.count == 1 && remainingNew[0].id == newLegacy.id
                          && remainingNew[0].expectedETag == "direct-new-base",
                          "Direct old receipt must not consume or rewrite the new S legacy operation")
        let moves = try service.queue.itemsForFilePersistent(fileId: movedId)
        try reviewRequire(moves.count == 1 && moves[0].expectedETag == "direct-old-etag"
                          && service.metadataStore.getMetadataPersistent(fileId: movedId)?.syncStatus == .pendingMove,
                          "Direct old receipt may only retire L_U and hand its ETag to the existing M move")
        let handle = try syncDatabase.getHandle()
        func scalar(_ sql: String) throws -> String {
            let statement = try SQLiteStatement(db: handle, sql: sql)
            statement.bindText(vaultId, at: 1)
            try reviewRequire(statement.step() == SQLITE_ROW, "Missing direct receipt verification row")
            return statement.columnText(at: 0)
        }
        try reviewRequire(try scalar("SELECT object_id || '|' || phase FROM sync_operations_wal WHERE vault_id=? AND operation_id='\(pair.0.operationId)';") == "\(movedId)|succeeded"
                          && scalar("SELECT object_id || '|' || is_dirty FROM item_generations WHERE vault_id=? AND generation_id='\(pair.0.generationId)';") == "\(movedId)|0",
                          "Only the original direct WAL/generation may move to M and complete")
        try reviewRequire(try scalar("SELECT object_id || '|' || phase FROM sync_operations_wal WHERE vault_id=? AND operation_id='\(newWAL.operationId)';") == "\(sourceId)|committed"
                          && scalar("SELECT object_id || '|' || is_dirty FROM item_generations WHERE vault_id=? AND generation_id='\(newWAL.generationId)';") == "\(sourceId)|1",
                          "New direct S WAL/generation must remain pending and dirty")
        try reviewRequire(try scalar("SELECT name || '|' || sync_status || '|' || etag || '|' || current_generation FROM sync_items WHERE vault_id=? AND object_id='\(sourceId)';") == "direct-new.txt|localCommitted|direct-new-base|\(newWAL.generationId)",
                          "New direct S sync_items row must retain its own generation and revision")
    }
}

private enum ReviewFailureTrack: String, CaseIterable {
    case legacy, wal
}

/// Drive the real legacy/WAL catch blocks while the source is renamed and its old
/// path key is reused during the failed request. Every failure class must update
/// only its own operation; the accepted move and the genuinely new S stay intact.
private func runFailureOwnershipChecks(root: URL) async throws {
    for kind in ReviewFailureKind.allCases {
        for track in ReviewFailureTrack.allCases {
            try await runFailureOwnershipCheck(
                root: root.appendingPathComponent("\(track.rawValue)-\(kind.rawValue)"),
                kind: kind, track: track)
        }
    }
    print("✅ Failure ownership: legacy/WAL transient, permanent, auth and 412 preserve reused S and accepted M")
}

private func runFailureOwnershipCheck(root: URL, kind: ReviewFailureKind,
                                      track: ReviewFailureTrack) async throws {
    let label = "\(track.rawValue)/\(kind.rawValue)"
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let vaultId = "failure-owner-\(track.rawValue)-\(kind.rawValue)-\(UUID().uuidString)"
    let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vaultId)
    defer { try? FileManager.default.removeItem(at: vaultDirectory) }
    let database = VFSDatabase(vaultId: vaultId, directory: root.appendingPathComponent("vfs"))
    try database.initialize(vaultId: vaultId, basePath: "/")
    defer { database.close() }
    let vfs = VirtualFileSystem(vaultId: vaultId)
    vfs.database = database
    let service = reviewMakeService(vaultId: vaultId, root: root)
    service.activeVFS = vfs
    let syncDatabase = try reviewUnwrap(service.syncDatabase, "\(label): missing sync_v2")
    let committer = SyncGenerationCommitter(syncDatabase: syncDatabase, vaultId: vaultId)
    let storage = ReviewFailureStorage(error: kind.storageError)
    let payload = root.appendingPathComponent("payload.bin")
    try Data(repeating: 0x41, count: 17).write(to: payload)
    let sourceId = "/failure-before.txt"
    let movedId = "/failure-after.txt"
    let acceptedAt = Date(timeIntervalSince1970: 1_700_000_401)
    try database.insertFile(id: sourceId, name: "failure-before.txt", parentId: "ROOT", size: 17,
                            encryptedName: "failure-before.txt", remotePath: sourceId,
                            modifiedAt: acceptedAt)
    let oldStableId = try database.stableItemIdentifier(for: sourceId)
    let oldMetadata = FileMetadata(
        fileId: sourceId, name: "failure-before.txt", parentId: "ROOT", isDirectory: false,
        syncStatus: .pendingUpload, localPath: payload.path, remotePath: sourceId,
        size: 17, localModifiedAt: acceptedAt)
    try service.metadataStore.updateMetadataPersistent(oldMetadata)

    var oldLegacy: SyncQueueItem?
    var oldWAL: CommitReceipt?
    var newLegacyId = ""
    var newStableId = ""
    var newWAL: CommitReceipt?
    storage.onUpload = {
        // The user mutation is accepted after the old request claimed its stable
        // identity but before that request reports its failure.
        try database.connection.withTransaction {
            try database.deleteFile(id: sourceId, preservingIdentityForRekey: true)
            try database.insertFile(id: movedId, name: "failure-after.txt", parentId: "ROOT", size: 17,
                                    encryptedName: "failure-after.txt", remotePath: movedId,
                                    modifiedAt: acceptedAt)
            try database.recordItemAlias(from: sourceId, to: movedId, discardTargetIdentity: true)
        }
        service.metadataStore.moveMetadata(
            from: sourceId, to: movedId, newParentId: "ROOT", newName: "failure-after.txt",
            newRemotePath: movedId, fallbackStatus: .pendingMove)
        try reviewRequire(service.queue.updatePendingOperation(
            oldFileId: sourceId, newFileId: movedId, newRemotePath: movedId,
            newName: "failure-after.txt", newParentId: "ROOT", sourceRemotePath: sourceId),
                          "\(label): cannot accept the in-flight move")

        try database.insertFile(id: sourceId, name: "failure-new.txt", parentId: "ROOT", size: 99,
                                encryptedName: "failure-new.txt", remotePath: sourceId)
        newStableId = try database.stableItemIdentifier(for: sourceId)
        try reviewRequire(newStableId != oldStableId, "\(label): reused S did not get a new identity")
        let newModifiedAt = Date(timeIntervalSince1970: 1_700_000_402)
        let newPayload = root.appendingPathComponent("new-payload.bin")
        try Data(repeating: 0x42, count: 99).write(to: newPayload)
        let newMetadata = FileMetadata(
            fileId: sourceId, name: "failure-new.txt", parentId: "ROOT", isDirectory: false,
            syncStatus: .pendingUpload, localPath: newPayload.path, remotePath: sourceId,
            size: 99, localModifiedAt: newModifiedAt, etag: "new-base", remoteETag: "new-base")
        try service.metadataStore.updateMetadataPersistent(newMetadata)
        if track == .wal {
            newWAL = try committer.commitGeneration(
                payloadURL: newPayload, objectId: sourceId, parentId: nil,
                name: "failure-new.txt", isDirectory: false, remotePath: sourceId,
                operationType: "modifyContent", expectedBaseETag: "new-base", currentETag: "new-base",
                sourceStableId: newStableId, localModifiedAt: newModifiedAt)
        }
        let newLegacy = try service.queue.enqueuePersistent(.upload(
            fileId: sourceId, localPath: newPayload.path, remotePath: sourceId),
            expectedETag: "new-base", vaultId: vaultId, sourceStableId: newStableId)
        newLegacyId = newLegacy.id

        // Keep successors out of this drain so the assertions isolate the old
        // operation's catch block rather than a later operation's result.
        let future = Date().addingTimeInterval(3_600).timeIntervalSince1970
        let oldId = try reviewUnwrap(oldLegacy?.id, "\(label): original legacy row missing")
        let deferSuccessors = try SQLiteStatement(db: service.queue.conn.getHandle(), sql:
            "UPDATE sync_queue SET next_attempt_at=? WHERE id != ?;")
        deferSuccessors.bindDouble(future, at: 1)
        deferSuccessors.bindText(oldId, at: 2)
        try reviewRequire(deferSuccessors.step() == SQLITE_DONE,
                          "\(label): cannot defer legacy successors")
        if let newWAL {
            let deferNewWAL = try SQLiteStatement(db: syncDatabase.getHandle(), sql:
                "UPDATE sync_operations_wal SET next_retry_at=? WHERE operation_id=?;")
            deferNewWAL.bindDouble(future, at: 1)
            deferNewWAL.bindText(newWAL.operationId, at: 2)
            try reviewRequire(deferNewWAL.step() == SQLITE_DONE,
                              "\(label): cannot defer the new S WAL generation")
        }
    }
    service.configure(storageClient: storage)

    if track == .wal {
        let pair = try service.withJournalCommit { () throws -> (CommitReceipt, SyncQueueItem) in
            let wal = try committer.commitGeneration(
                payloadURL: payload, objectId: sourceId, parentId: nil,
                name: "failure-before.txt", isDirectory: false, remotePath: sourceId,
                operationType: "createFile", expectedBaseETag: nil, currentETag: nil,
                sourceStableId: oldStableId, localModifiedAt: acceptedAt)
            let legacy = try service.queue.enqueuePersistent(.upload(
                fileId: sourceId, localPath: payload.path, remotePath: sourceId),
                vaultId: vaultId, sourceStableId: oldStableId)
            return (wal, legacy)
        }
        oldWAL = pair.0
        oldLegacy = pair.1
        _ = await service.processWALQueueAsync()
    } else {
        oldLegacy = try service.queue.enqueuePersistent(.upload(
            fileId: sourceId, localPath: payload.path, remotePath: sourceId),
            vaultId: vaultId, sourceStableId: oldStableId)
        _ = await service.processQueueAsync()
    }

    let tag = "Failure ownership \(label)"
    try reviewRequire(storage.uploadCount == 1, "\(tag): exactly the original request may execute")
    try reviewRequire(try database.getFile(id: sourceId)?.size == 99
                      && database.stableItemIdentifier(for: sourceId) == newStableId
                      && database.getFile(id: movedId)?.name == "failure-after.txt"
                      && database.resolveItemIdentifier(oldStableId) == movedId
                      && database.listChildren(parentId: "ROOT").count == 2,
                      "\(tag): VFS preserves new S and original M without duplicate rows")
    let currentNew = try service.metadataStore.getMetadataPersistent(fileId: sourceId)
    let currentMoved = try service.metadataStore.getMetadataPersistent(fileId: movedId)
    try reviewRequire(currentNew?.name == "failure-new.txt" && currentNew?.size == 99
                      && currentNew?.syncStatus == .pendingUpload && currentNew?.etag == "new-base"
                      && currentMoved?.syncStatus == .pendingUpload,
                      "\(tag): failure cannot rewrite new S metadata or the accepted move state")

    let sourceItems = try service.queue.itemsForFilePersistent(fileId: sourceId)
    let movedItems = try service.queue.itemsForFilePersistent(fileId: movedId)
    let allItems = sourceItems + movedItems.filter { moved in !sourceItems.contains(where: { $0.id == moved.id }) }
    let originalId = try reviewUnwrap(oldLegacy?.id, "\(tag): old legacy ID missing")
    let failedLegacy = try reviewUnwrap(allItems.first { $0.id == originalId }, "\(tag): old legacy row missing")
    let preservedNew = try reviewUnwrap(allItems.first { $0.id == newLegacyId }, "\(tag): new S legacy row missing")
    if track == .legacy {
        let expectedLeaseState = kind == .transient ? failedLegacy.startedAt != nil : failedLegacy.startedAt == nil
        try reviewRequire(failedLegacy.retryCount == 1 && failedLegacy.lastError != nil
                          && expectedLeaseState && failedLegacy.sourceStableId == oldStableId,
                          "\(tag): only the exact original legacy row records the failure")
        switch kind {
        case .transient:
            try reviewRequire(failedLegacy.nextAttemptAt != nil
                              && failedLegacy.blockedByConflict != true
                              && failedLegacy.isAuthFailure != true && failedLegacy.isPermanentFailure != true,
                              "\(tag): transient failure uses retry backoff")
        case .permanent:
            try reviewRequire(failedLegacy.isPermanentFailure == true && failedLegacy.nextAttemptAt == nil,
                              "\(tag): permanent failure is terminal on its own row")
        case .auth:
            try reviewRequire(failedLegacy.isAuthFailure == true && failedLegacy.nextAttemptAt == nil,
                              "\(tag): auth failure blocks only its own row")
        case .conflict:
            try reviewRequire(failedLegacy.blockedByConflict == true && failedLegacy.nextAttemptAt == nil,
                              "\(tag): 412 blocks only its own row")
        }
    } else {
        try reviewRequire(failedLegacy.retryCount == 0 && failedLegacy.lastError == nil
                          && failedLegacy.sourceStableId == oldStableId,
                          "\(tag): dormant legacy mirror is not misclassified as the failed WAL operation")
    }
    let expectedQueueCount = track == .legacy ? 3 : 2
    try reviewRequire(preservedNew.retryCount == 0 && preservedNew.lastError == nil
                      && preservedNew.blockedByConflict != true && preservedNew.isAuthFailure != true
                      && preservedNew.isPermanentFailure != true && preservedNew.sourceStableId == newStableId
                      && movedItems.count == 1 && allItems.count == expectedQueueCount,
                      "\(tag): new S and move successor remain pending; 412 creates no successor-owned fork")

    let handle = try syncDatabase.getHandle()
    func scalar(_ sql: String) throws -> String {
        let statement = try SQLiteStatement(db: handle, sql: sql)
        statement.bindText(vaultId, at: 1)
        try reviewRequire(statement.step() == SQLITE_ROW, "\(tag): missing SQL verification row")
        return statement.columnText(at: 0)
    }
    if let oldWAL {
        let newWAL = try reviewUnwrap(newWAL, "\(tag): new S WAL missing")
        try reviewRequire(try scalar("SELECT phase || '|' || last_error_code FROM sync_operations_wal WHERE vault_id=? AND operation_id='\(oldWAL.operationId)';") == "\(kind.walPhase)|\(kind.walErrorCode)",
                          "\(tag): exact WAL row records \(kind.rawValue)")
        try reviewRequire(try scalar("SELECT phase FROM sync_operations_wal WHERE vault_id=? AND operation_id='\(newWAL.operationId)';") == "committed"
                          && scalar("SELECT is_dirty FROM item_generations WHERE vault_id=? AND generation_id='\(newWAL.generationId)';") == "1",
                          "\(tag): new S WAL/generation remain pending and dirty")
        let newMirror = try scalar("SELECT name || '|' || size || '|' || sync_status || '|' || etag || '|' || current_generation FROM sync_items WHERE vault_id=? AND object_id='\(sourceId)';")
        try reviewRequire(newMirror == "failure-new.txt|99|localCommitted|new-base|\(newWAL.generationId)",
                          "\(tag): new S sync_items mirror remains owned by its new generation (actual=\(newMirror))")
        try reviewRequire(try scalar("SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id=?;") == "2",
                          "\(tag): WAL track contains only original and new S operations")
    } else {
        try reviewRequire(try scalar("SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id=?;") == "0",
                          "\(tag): legacy-only failure cannot manufacture WAL/fork state")
    }
}

/// Queue-owned encrypted uploads are remote-only. A real Cryptomator 412 must
/// return before any cache, VFS, metadata, queue, WAL or auto-fork materialization.
private func runRemoteOnlyPreconditionChecks(root: URL) async throws {
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    let vaultId = "remote-only-412-\(UUID().uuidString)"
    let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vaultId)
    defer { try? FileManager.default.removeItem(at: vaultDirectory) }
    let database = VFSDatabase(vaultId: vaultId, directory: root.appendingPathComponent("vfs"))
    try database.initialize(vaultId: vaultId, basePath: "/vault")
    defer { database.close() }
    let service = reviewMakeService(vaultId: vaultId, root: root)
    let sync = SyncManager(service: service)
    let cacheMetadata = CacheMetadataStore(metadataURL: root.appendingPathComponent("cache-metadata.db"))
    let cacheRoot = root.appendingPathComponent("cache-files")
    let cache = CacheManager(service: CacheService(
        storage: CacheDiskStorage(cacheDirectory: cacheRoot), metadataStore: cacheMetadata,
        notifier: CacheNotificationService(vaultId: vaultId), syncManager: sync,
        maximumCacheSize: 1024 * 1024))
    let storage = ReviewFailureStorage(error: ReviewFailureKind.conflict.storageError)
    let masterkey = try VFSEncryption().generateMasterKey().0
    let format = CryptomatorFormat(masterkey: masterkey, storageClient: storage, basePath: "/vault")
    let provider = EncryptedVFSProvider(
        vaultId: vaultId, cryptomatorFormat: format, storageClient: storage, database: database,
        syncManager: sync, cacheManager: cache, operationManager: FileOperationTracker())
    let payload = root.appendingPathComponent("plaintext.bin")
    try Data("remote-only precondition payload".utf8).write(to: payload)
    let syncDatabase = try reviewUnwrap(service.syncDatabase, "remote-only 412: missing sync_v2")
    let handle = try syncDatabase.getHandle()
    func count(_ table: String) throws -> Int64 {
        let allowed: Set<String> = ["sync_items", "sync_operations_wal", "item_generations", "sync_change_log"]
        try reviewRequire(allowed.contains(table), "remote-only 412: invalid verification table")
        let statement = try SQLiteStatement(db: handle, sql: "SELECT COUNT(*) FROM \(table) WHERE vault_id=?;")
        statement.bindText(vaultId, at: 1)
        try reviewRequire(statement.step() == SQLITE_ROW, "remote-only 412: count query failed")
        return statement.columnInt64(at: 0)
    }

    for expectedETag in [nil, "remote-baseline"] {
        let operation = expectedETag == nil ? "create" : "replace"
        var rejected = false
        do {
            _ = try await provider.uploadFileForSync(
                localURL: payload, name: "remote-only.txt", parentId: "ROOT",
                expectedETag: expectedETag, progress: nil)
        } catch let error as StorageError {
            rejected = error.isPreconditionFailure
        }
        let cacheFiles = FileManager.default.fileExists(atPath: cacheRoot.path)
            ? try FileManager.default.contentsOfDirectory(atPath: cacheRoot.path) : []
        let children = try database.listChildren(parentId: "ROOT")
        try reviewRequire(rejected && children.isEmpty,
                          "remote-only 412 \(operation): rethrow before VFS materialization")
        try reviewRequire(try service.metadataStore.getAllMetadataPersistent().isEmpty
                          && cacheMetadata.getAllMetadata().isEmpty && cacheFiles.isEmpty,
                          "remote-only 412 \(operation): zero metadata/cache side effects")
        try reviewRequire(service.queue.getCount() == 0
                          && (try service.queue.pendingCommitEntries()).isEmpty
                          && count("sync_items") == 0 && count("sync_operations_wal") == 0
                          && count("item_generations") == 0 && count("sync_change_log") == 0,
                          "remote-only 412 \(operation): zero queue/WAL/generation/change-feed/auto-fork state")
    }
    try reviewRequire(storage.uploadCount == 2,
                      "remote-only 412: both create and replace execute one conditional request")
    print("✅ Remote-only encrypted 412: create/replace have zero persistent local side effects")
}

private func reviewUnwrap<T>(_ value: T?, _ message: String) throws -> T {
    guard let value else { throw ReviewBlockerFailure.assertion(message) }
    return value
}

private func runDirectorySnapshotTransactionCheck() throws {
    let source = try String(contentsOf: reviewRepositoryRoot()
        .appendingPathComponent("Sources/CloudDriveVFS/Providers/DirectMappingVFSProvider.swift"), encoding: .utf8)
    guard let start = source.range(of: "if isDirectory {\n            targetSyncStatus =") else {
        throw ReviewBlockerFailure.assertion("Cannot locate DirectMapping directory move branch")
    }
    let tail = source[start.lowerBound...]
    guard let end = tail.range(of: "\n        } else {") else {
        throw ReviewBlockerFailure.assertion("Cannot delimit DirectMapping directory move branch")
    }
    let branch = String(tail[..<end.lowerBound])
    guard let transaction = branch.range(of: "try database.connection.withTransaction"),
          let snapshot = branch.range(of: "let subtreeIds = try database.subtreeItemIds"),
          let move = branch.range(of: "try database.moveDirectory"),
          let alias = branch.range(of: "try database.recordItemAlias") else {
        throw ReviewBlockerFailure.assertion("Directory move transaction/snapshot/alias anchors are missing")
    }
    try reviewRequire(transaction.lowerBound < snapshot.lowerBound
                      && snapshot.lowerBound < move.lowerBound
                      && move.lowerBound < alias.lowerBound,
                      "The subtree snapshot must be inside BEGIN IMMEDIATE before moveDirectory and alias writes")
    try reviewRequire(branch.components(separatedBy: "try database.connection.withTransaction").count == 2,
                      "Directory move must use one shared VFS transaction for snapshot, rekey and aliases")
}

private func runCurrentIdentifierLookupChecks(root: URL) throws {
    let vaultId = "current-lookup-\(UUID().uuidString)"
    let database = VFSDatabase(vaultId: vaultId, directory: root)
    try database.initialize(vaultId: vaultId, basePath: "/")
    defer { database.close() }
    let sourceId = "/lookup-source.txt"
    let targetId = "lookup-target.c9r"
    try reviewInsertFile(database, sourceId)
    try reviewInsertFile(database, targetId)
    let sourceStableId = try database.stableItemIdentifier(for: sourceId)
    let targetExternalId = try database.stableItemIdentifier(for: targetId)
    let target = VirtualFileItem(id: targetId, name: "lookup.txt", isDirectory: false,
                                 size: 1, modifiedAt: Date(), parentId: "ROOT", remotePath: targetId)
    var occupiedTargetFailed = false
    do {
        try database.reconcileUploadedItem(oldId: sourceId, item: target,
                                           expectedSourceStableId: sourceStableId)
    } catch { occupiedTargetFailed = true }
    try reviewRequire(occupiedTargetFailed,
                      "A normal S→T receipt must also reject an independently occupied target")

    let vfs = VirtualFileSystem(vaultId: vaultId)
    vfs.database = database
    let lookup = FileProviderItemLookup(vfs: vfs, syncManager: vfs.syncManager, mapError: mapToFileProviderError)
    let externalTarget = try lookup.find(identifier: targetExternalId)
    try reviewRequire(externalTarget.id == targetId
                      && database.stableItemIdentifier(for: targetId) == targetExternalId
                      && database.resolveItemIdentifier(sourceStableId) == sourceId,
                      "Rejected target reconciliation must preserve both objects' external identities")
    let current = try lookup.findCurrentItem(identifier: targetId)
    try reviewRequire(current.id == targetId,
                      "Internal completion lookup must read the independently-owned current target")

    // ROOT 有 decoy 行使同步 listDirectory 可读到缓存，从而到达共享 metadata fallback。
    try reviewInsertFile(database, "/decoy.txt")
    let metadataOnlyId = "/metadata-only.txt"
    vfs.syncManager.updateMetadata(FileMetadata(fileId: metadataOnlyId, name: "metadata-only.txt",
                                                parentId: "ROOT", isDirectory: false,
                                                syncStatus: .pendingUpload, remotePath: metadataOnlyId))
    defer { vfs.syncManager.removeMetadata(fileId: metadataOnlyId) }
    let metadataItem = try lookup.findCurrentItem(identifier: metadataOnlyId)
    try reviewRequire(metadataItem.id == metadataOnlyId && metadataItem.syncStatus == .pendingUpload,
                      "Internal-key lookup must retain the shared SyncManager metadata fallback")

    let partialSource = try String(contentsOf: reviewRepositoryRoot()
        .appendingPathComponent("Sources/CloudDriveFileProvider/Operations/FileProviderExtension+FetchPartialContents.swift"), encoding: .utf8)
    try reviewRequire(partialSource.contains("findCurrentItem(identifier: effectiveId)")
                      && !partialSource.contains("findItem(identifier: effectiveId)"),
                      "Partial-fetch completion must not externally resolve its internal effectiveId")
}

private func runCascadeInterruptRollbackCheck(root: URL) throws {
    let vaultId = "cascade-interrupt-\(UUID().uuidString)"
    let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vaultId)
    defer { try? FileManager.default.removeItem(at: vaultDirectory) }
    let service = reviewMakeService(vaultId: vaultId, root: root)
    guard let database = service.syncDatabase else {
        throw ReviewBlockerFailure.assertion("Missing vault sync database")
    }
    let handle = try database.getHandle()

    func insertItem(_ objectId: String, parentId: String?, path: String, directory: Bool) throws {
        let statement = try SQLiteStatement(db: handle, sql: """
            INSERT INTO sync_items(
                vault_id, object_id, parent_id, name, is_directory, size, etag, remote_path,
                local_modified_at, remote_modified_at, sync_status, pin_policy,
                current_generation, created_at, updated_at)
            VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
            """)
        statement.bindText(vaultId, at: 1)
        statement.bindText(objectId, at: 2)
        statement.bindOptionalText(parentId, at: 3)
        statement.bindText(objectId, at: 4)
        statement.bindBool(directory, at: 5)
        statement.bindInt64(1, at: 6)
        statement.bindText("\"etag\"", at: 7)
        statement.bindText(path, at: 8)
        statement.bindDouble(1, at: 9)
        statement.bindNull(at: 10)
        statement.bindText("synced", at: 11)
        statement.bindText("automatic", at: 12)
        statement.bindNull(at: 13)
        statement.bindDouble(1, at: 14)
        statement.bindDouble(1, at: 15)
        try reviewRequire(statement.step() == SQLITE_DONE, "Cannot seed cascade row \(objectId)")
    }
    try insertItem("parent", parentId: nil, path: "/parent", directory: true)
    try insertItem("child-dir", parentId: "parent", path: "/parent/child", directory: true)
    try insertItem("child-file", parentId: "child-dir", path: "/parent/child/file.txt", directory: false)

    let interrupt = ReviewOneShotInterrupt()
    interrupt.handle = handle
    let interruptContext = Unmanaged.passRetained(interrupt).toOpaque()
    var caught: Error?
    do {
        try database.withTransaction {
            let parentUpdate = try SQLiteStatement(db: handle, sql: """
                UPDATE sync_items SET sync_status='deleted'
                WHERE vault_id=? AND object_id='child-dir' AND sync_status='synced';
                """)
            parentUpdate.bindText(vaultId, at: 1)
            try reviewRequire(parentUpdate.step() == SQLITE_DONE, "Cannot stage parent deletion")

            // 只让级联 SELECT 的第一次 sqlite3_step 返回 SQLITE_INTERRUPT；后续语句
            // 恢复执行，旧 while-step==ROW 实现因此会把错误当 DONE 并错误提交。
            // progress handler 在 prepare 阶段也会运行，因此不能按回调次数猜测阶段；
            // 只在目标 statement 已链接且 sqlite3_stmt_busy=true（正在 step）时触发。
            sqlite3_progress_handler(handle, 1, { context in
                guard let context else { return 0 }
                let state = Unmanaged<ReviewOneShotInterrupt>.fromOpaque(context).takeUnretainedValue()
                state.callbacks += 1
                guard !state.fired, let handle = state.handle else { return 0 }
                var statement = sqlite3_next_stmt(handle, nil)
                while let current = statement {
                    if sqlite3_stmt_busy(current) != 0,
                       let sql = sqlite3_sql(current),
                       String(cString: sql).contains("SELECT object_id FROM sync_items") {
                        state.fired = true
                        return 1
                    }
                    statement = sqlite3_next_stmt(handle, current)
                }
                return 0
            }, interruptContext)
            try service.cascadeReconciledDescendants(handle: handle, vaultId: vaultId,
                                                      parentRemotePath: "/parent/child",
                                                      parentObjectId: "child-dir", now: 2)
        }
    } catch { caught = error }
    sqlite3_progress_handler(handle, 0, nil, nil)
    Unmanaged<ReviewOneShotInterrupt>.fromOpaque(interruptContext).release()

    guard case let DatabaseError.stepFailed(sql, code, _)? = caught else {
        throw ReviewBlockerFailure.assertion("Cascade SQLITE_INTERRUPT must propagate as DatabaseError.stepFailed, got \(String(describing: caught))")
    }
    try reviewRequire(code == SQLITE_INTERRUPT && sql.contains("descendants"),
                      "Cascade scan must report the real SQLITE_INTERRUPT rc from its SELECT")
    try reviewRequire(interrupt.fired, "The cascade interrupt fixture must actually fire")

    func scalar(_ sql: String) throws -> String {
        let statement = try SQLiteStatement(db: handle, sql: sql)
        statement.bindText(vaultId, at: 1)
        try reviewRequire(statement.step() == SQLITE_ROW, "Scalar verification query failed")
        return statement.columnText(at: 0)
    }
    try reviewRequire(try scalar("SELECT sync_status FROM sync_items WHERE vault_id=? AND object_id='child-dir';") == "synced",
                      "An interrupted cascade must roll back the parent deletion in the same transaction")
    try reviewRequire(try scalar("SELECT sync_status FROM sync_items WHERE vault_id=? AND object_id='child-file';") == "synced",
                      "An interrupted cascade must leave clean descendants unchanged")
    try reviewRequire(try scalar("SELECT COUNT(*) FROM sync_tombstones WHERE vault_id=?;") == "0"
                      && scalar("SELECT COUNT(*) FROM sync_change_log WHERE vault_id=?;") == "0",
                      "An interrupted cascade must not commit tombstones or deletion events")
}

private func reviewRepositoryRoot() -> URL {
    URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()
}
