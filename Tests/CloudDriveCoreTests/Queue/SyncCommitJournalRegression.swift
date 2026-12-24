import Foundation
@testable import CloudDriveSync
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import SQLite3

private enum JournalRegressionFailure: Error { case interrupted, assertion(String) }

private final class JournalVaultStub: SyncVaultAccess {
    let vaultId: String?
    var isEncrypted = true
    var systemManagedLocalStorage = false
    var reconcileError: Error?
    var reconciliationItem: VirtualFileItem?
    var reconciliationSourceKeyReused = false
    var currentIdByStable: [String: String] = [:]
    var stableIdByInternal: [String: String] = [:]
    private(set) var reconcileCalls: [(String, String)] = []
    init(vaultId: String) { self.vaultId = vaultId }
    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        throw JournalRegressionFailure.assertion("Recovery must not upload again")
    }
    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws {}
    func deleteFromLocalDatabaseOnly(itemId: String) {}
    func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws {}
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem {
        throw JournalRegressionFailure.assertion("Unexpected directory creation")
    }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws {
        reconcileCalls.append((oldId, item.id))
        if let reconcileError { throw reconcileError }
    }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem,
                              expectedSourceStableId: String?) throws -> UploadReconciliationResult {
        reconcileCalls.append((oldId, item.id))
        if let reconcileError { throw reconcileError }
        return UploadReconciliationResult(currentItem: reconciliationItem ?? item,
            didReconcile: true, sourceKeyReused: reconciliationSourceKeyReused)
    }
    func uploadSourceStableIdentifier(for id: String) throws -> String? {
        stableIdByInternal[id]
    }
    func resolveItemIdentifier(_ id: String) throws -> String {
        currentIdByStable[id] ?? id
    }
}

func runSyncCommitJournalRegressionTests() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("sync-commit-journal-\(UUID().uuidString)")
    defer { try? FileManager.default.removeItem(at: root) }
    func service(_ name: String) -> SyncService {
        let directory = root.appendingPathComponent(name)
        return SyncService(vaultId: "journal", metadataStore: SyncMetadataStore(metadataURL: directory.appendingPathComponent("metadata.json"), vaultId: "journal"), queue: OfflineSyncQueue(queueURL: directory.appendingPathComponent("queue.json")), automaticallyProcessesQueue: false, notifiesFileProvider: false)
    }
    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw JournalRegressionFailure.assertion(message) }
    }
    let original = FileMetadata(fileId: "/report", name: "report", parentId: "/", isDirectory: false, syncStatus: .synced, localPath: "/tmp/original", remotePath: "/report", etag: "\"base\"")
    for (name, point) in [("prepared", SyncService.JournalFaultPoint.enqueuePrepared), ("metadata-written", .enqueueMetadataWritten)] {
        let first = service(name)
        try first.metadataStore.updateMetadataPersistent(original)
        first.journalFaultInjector = { if $0 == point { throw JournalRegressionFailure.interrupted } }
        do {
            try first.enqueuePersistent(.upload(fileId: "/report", localPath: "/tmp/original", remotePath: "/report"), startProcessing: false)
            throw JournalRegressionFailure.assertion("Expected enqueue interruption")
        } catch JournalRegressionFailure.interrupted { }
        try require(first.queue.getCount() == 0 && (try first.queue.pendingCommitEntries()).count == 1, "Unaccepted enqueue must retain its recovery intent without runnable remote work")
        let reopened = service(name)
        try require(reopened.metadataStore.getMetadata(fileId: "/report")?.syncStatus == .synced && reopened.queue.getCount() == 0, "Reopen must roll back a prepared metadata change without uploading")
        try require(try reopened.queue.pendingCommitEntries().isEmpty, "Prepared recovery must be retired durably")
    }
    let first = service("newer-edit")
    try first.metadataStore.updateMetadataPersistent(original)
    first.journalFaultInjector = { if $0 == .enqueueMetadataWritten { throw JournalRegressionFailure.interrupted } }
    do { try first.enqueuePersistent(.upload(fileId: "/report", localPath: "/tmp/original", remotePath: "/report"), startProcessing: false) }
    catch JournalRegressionFailure.interrupted { }
    var newer = original
    newer.localPath = "/tmp/newer-edit"
    newer.localModifiedAt = Date()
    newer.syncStatus = .pendingUpload
    try first.metadataStore.updateMetadataPersistent(newer)
    let reopenedNewer = service("newer-edit")
    try require(reopenedNewer.metadataStore.getMetadata(fileId: "/report")?.localPath == newer.localPath, "Prepared rollback must not overwrite a newer FileProvider edit")

    for (name, point) in [("receipt-written", SyncService.JournalFaultPoint.completionReceiptWritten),
                          ("completion-metadata-written", .completionMetadataWritten),
                          ("completion-change-log-written", .completionChangeLogWritten)] {
        let first = service(name)
        try first.metadataStore.updateMetadataPersistent(original)
        let staged = root.appendingPathComponent(name).appendingPathComponent("pending-payload")
        try Data("accepted content".utf8).write(to: staged)
        try first.enqueuePersistent(.upload(fileId: "/report", localPath: staged.path, remotePath: "/report"), startProcessing: false)
        guard let item = try first.queue.nextReadyItem(), let claimed = try first.queue.claimItem(id: item.id) else { throw JournalRegressionFailure.assertion("Missing queued upload") }
        first.journalFaultInjector = { if $0 == point { throw JournalRegressionFailure.interrupted } }
        do {
            _ = try first.withJournalCommit {
                try first.commitCompletedOperation(claimed, result: SyncService.QueueResult(etag: "\"remote-accepted\"", remotePath: "/report", stagedPath: staged.path))
            }
            throw JournalRegressionFailure.assertion("Expected completion interruption")
        } catch JournalRegressionFailure.interrupted { }
        try require(first.queue.getCount() == 1 && FileManager.default.fileExists(atPath: staged.path), "Interrupted local commit must retain queued work and payload")
        let reopened = service(name)
        try require(reopened.queue.getCount() == 0 && (try reopened.queue.pendingCommitEntries()).isEmpty, "Reopen must complete the saved remote receipt without another network mutation")
        try require(reopened.metadataStore.getMetadata(fileId: "/report")?.etag == "\"remote-accepted\"" && reopened.metadataStore.getMetadata(fileId: "/report")?.syncStatus == .cloudOnly, "Recovered metadata must confirm the remote version without claiming missing local bytes are downloaded")
        try require(!FileManager.default.fileExists(atPath: staged.path), "Payload cleanup must follow both durable commits")
        guard let db = reopened.syncDatabase else {
            throw JournalRegressionFailure.assertion("Completion recovery requires sync_v2")
        }
        let event = try SQLiteStatement(db: db.getHandle(), sql: """
            SELECT COUNT(*) FROM sync_change_log WHERE vault_id='journal' AND event_id=?;
            """)
        event.bindText("completion:" + claimed.id, at: 1)
        try require(event.step() == SQLITE_ROW && event.columnInt64(at: 0) == 1,
                    "Completion replay must persist exactly one event_id before receipt retirement")
    }
    // The first durable receipt write can fail after storage has accepted the
    // exact QueueResult. Every reset/unlock entry must preserve that result until
    // the same process replays it; no second network execution is involved.
    let prePersist = service("receipt-persisting")
    try prePersist.metadataStore.updateMetadataPersistent(original)
    let prePersistStage = root.appendingPathComponent("receipt-persisting/pending-payload")
    try Data("first accepted result".utf8).write(to: prePersistStage)
    try prePersist.enqueuePersistent(
        .upload(fileId: "/report", localPath: prePersistStage.path, remotePath: "/report"),
        startProcessing: false)
    guard let prePersistReady = try prePersist.queue.nextReadyItem(),
          let prePersistClaimed = try prePersist.queue.claimItem(id: prePersistReady.id) else {
        throw JournalRegressionFailure.assertion("Missing pre-persist completion upload")
    }
    prePersist.journalFaultInjector = {
        if $0 == .completionReceiptPersisting { throw JournalRegressionFailure.interrupted }
    }
    do {
        _ = try prePersist.withJournalCommit {
            try prePersist.commitCompletedOperation(prePersistClaimed,
                result: SyncService.QueueResult(etag: "\"first-result\"", remotePath: "/report",
                                                stagedPath: prePersistStage.path),
                metadataFallback: original)
        }
        throw JournalRegressionFailure.assertion("Expected pre-persist receipt interruption")
    } catch JournalRegressionFailure.interrupted { }
    try require((try prePersist.queue.pendingCommitEntries()).isEmpty
        && prePersist.hasVolatileCompletion(operationId: prePersistClaimed.id),
        "Pre-persist failure must retain the first real result only in volatile recovery")
    try prePersist.queue.resetAbandonedItems(olderThan: 0)
    try prePersist.queue.resetStartedAt(id: prePersistClaimed.id)
    prePersist.queue.recoverFailedAndAbandonedOperations()
    try prePersist.queue.recordFailure(id: prePersistClaimed.id, message: "must not overwrite",
        conflict: true, nextAttemptAt: nil, isAuthFailure: true, isPermanentFailure: true)
    guard let protectedItem = try prePersist.queue.allItemsPersistent().first(where: { $0.id == prePersistClaimed.id }) else {
        throw JournalRegressionFailure.assertion("Protected completion row disappeared")
    }
    try require(protectedItem.startedAt != nil && protectedItem.retryCount == 0
        && protectedItem.blockedByConflict != true && protectedItem.isAuthFailure != true
        && protectedItem.isPermanentFailure != true,
        "Reset/failure/unlock primitives must not reclassify a confirmed upload")
    prePersist.journalFaultInjector = nil
    try prePersist.withJournalCommit {}
    try prePersist.withJournalCommit {}
    try require(prePersist.queue.getCount() == 0
        && (try prePersist.queue.pendingCommitEntries()).isEmpty
        && !prePersist.hasVolatileCompletion(operationId: prePersistClaimed.id)
        && prePersist.metadataStore.getMetadata(fileId: "/report")?.etag == "\"first-result\"",
        "Volatile replay must retire the exact first result once, without another upload")

    let coldPrePersist = service("cold-receipt-persisting")
    try coldPrePersist.enqueuePersistent(
        .upload(fileId: "/cold", localPath: "/tmp/cold", remotePath: "/cold"),
        startProcessing: false)
    guard let coldReady = try coldPrePersist.queue.nextReadyItem(),
          let coldClaimed = try coldPrePersist.queue.claimItem(id: coldReady.id) else {
        throw JournalRegressionFailure.assertion("Missing cold pre-persist upload")
    }
    coldPrePersist.journalFaultInjector = {
        if $0 == .completionReceiptPersisting { throw JournalRegressionFailure.interrupted }
    }
    do {
        _ = try coldPrePersist.commitCompletedOperation(coldClaimed,
            result: SyncService.QueueResult(etag: "\"uncold\"", remotePath: "/cold"))
    } catch JournalRegressionFailure.interrupted { }
    let coldReopened = service("cold-receipt-persisting")
    try coldReopened.queue.resetAbandonedItems(olderThan: 0)
    coldReopened.queue.recoverFailedAndAbandonedOperations()
    try require(try coldReopened.queue.allItemsPersistent().first(where: { $0.id == coldClaimed.id })?.startedAt != nil
        && coldReopened.queue.nextReadyItem() == nil,
        "Cold restart without receipt or proof must leave legacy upload claimed, never blind-reset")

    // A completion event is immutable. A second accepted rekey before receipt
    // retirement must prove M and N share the original identity, then retire U
    // without touching a new object that reused S.
    let rekeyService = service("completion-event-rekey")
    try rekeyService.metadataStore.updateMetadataPersistent(original)
    let rekeyRoot = root.appendingPathComponent("completion-event-rekey")
    try FileManager.default.createDirectory(at: rekeyRoot, withIntermediateDirectories: true)
    _ = try rekeyService.enqueuePersistent(
        .upload(fileId: "/report", localPath: "/tmp/original", remotePath: "/report"),
        startProcessing: false, sourceStableId: "stable-report")
    guard let readyRekey = try rekeyService.queue.nextReadyItem(),
          let claimedRekey = try rekeyService.queue.claimItem(id: readyRekey.id) else {
        throw JournalRegressionFailure.assertion("Missing rekey completion upload")
    }
    // The stub must model the receipt's independently confirmed destination: the
    // production claimed-path rekey is accompanied by a queue MOVE successor, so
    // a receipt for "/report" may only be applied to an item whose current
    // destination is also "/report" (see PendingUploadRelocationRegression R8).
    let movedM = VirtualFileItem(id: "/moved-m", name: "moved-m", isDirectory: false,
        size: 0, modifiedAt: Date(), parentId: "/", syncStatus: .pendingUpload,
        remotePath: "/report")
    let rekeyVault = JournalVaultStub(vaultId: "journal")
    rekeyVault.isEncrypted = false
    rekeyVault.reconciliationItem = movedM
    rekeyVault.currentIdByStable = ["stable-report": movedM.id]
    rekeyVault.stableIdByInternal = [movedM.id: "stable-report"]
    rekeyService.activeVFS = rekeyVault
    rekeyService.journalFaultInjector = {
        if $0 == .completionChangeLogWritten { throw JournalRegressionFailure.interrupted }
    }
    do {
        _ = try rekeyService.withJournalCommit {
            try rekeyService.commitCompletedOperation(claimedRekey,
                result: SyncService.QueueResult(etag: "\"accepted-rekey\"", remotePath: "/report"),
                metadataFallback: original, sourceStableId: "stable-report")
        }
        throw JournalRegressionFailure.assertion("Expected completion change-log interruption")
    } catch JournalRegressionFailure.interrupted { }
    let independentSource = FileMetadata(fileId: "/report", name: "independent", parentId: "/",
        isDirectory: false, syncStatus: .pendingUpload, remotePath: "/report", etag: "\"independent\"")
    try rekeyService.metadataStore.updateMetadataPersistent(independentSource)
    let movedN = VirtualFileItem(id: "/moved-n", name: "moved-n", isDirectory: false,
        size: 0, modifiedAt: Date(), parentId: "/", syncStatus: .pendingUpload,
        remotePath: "/report")
    rekeyVault.reconciliationItem = movedN
    rekeyVault.reconciliationSourceKeyReused = true
    rekeyVault.currentIdByStable = ["stable-report": movedN.id]
    rekeyVault.stableIdByInternal = [movedM.id: "stable-report", movedN.id: "stable-report"]
    try rekeyService.withJournalCommit {}
    try rekeyService.withJournalCommit {}
    guard let rekeyDB = rekeyService.syncDatabase else {
        throw JournalRegressionFailure.assertion("Rekey completion requires sync_v2")
    }
    let rekeyEvent = try SQLiteStatement(db: rekeyDB.getHandle(), sql: """
        SELECT COUNT(*), MIN(object_id) FROM sync_change_log WHERE vault_id='journal' AND event_id=?;
        """)
    rekeyEvent.bindText("completion:" + claimedRekey.id, at: 1)
    try require(rekeyEvent.step() == SQLITE_ROW && rekeyEvent.columnInt64(at: 0) == 1
        && rekeyEvent.columnText(at: 1) == movedM.id,
        "Completion replay after M→N must retain exactly one historical event")
    try require(rekeyService.queue.getCount() == 0
        && (try rekeyService.queue.pendingCommitEntries()).isEmpty
        && rekeyService.metadataStore.getMetadata(fileId: movedN.id)?.etag == "\"accepted-rekey\"",
        "Identity-proved replay must retire the original upload and confirm N")
    try require(rekeyService.metadataStore.getMetadata(fileId: "/report")?.etag == "\"independent\"",
        "Completion replay must not rewrite a new object that reused source key S")

    let replacementService = service("missing-replacement-metadata")
    let provisional = try replacementService.queue.enqueuePersistent(.encryptedUpload(fileId: "pending-id", fileName: "new-report", parentId: "ROOT", localPath: "/tmp/payload", vaultId: "journal"))
    let confirmed = VirtualFileItem(id: "confirmed-id", name: "new-report", isDirectory: false, size: 123, modifiedAt: Date(), parentId: "ROOT", remotePath: "/encrypted-object", etag: "\"confirmed\"")
    replacementService.journalFaultInjector = { if $0 == .completionReceiptWritten { throw JournalRegressionFailure.interrupted } }
    do {
        _ = try replacementService.withJournalCommit { try replacementService.commitCompletedOperation(provisional, result: SyncService.QueueResult(etag: confirmed.etag, remotePath: confirmed.remotePath, replacement: confirmed)) }
    } catch JournalRegressionFailure.interrupted { }
    let replacementReopened = service("missing-replacement-metadata")
    let replacementVault = JournalVaultStub(vaultId: "journal")
    replacementReopened.activeVFS = replacementVault
    try replacementReopened.withJournalCommit {}
    try require(replacementReopened.metadataStore.getMetadata(fileId: confirmed.id)?.size == 123 && replacementReopened.queue.getCount() == 0, "Receipt must rebuild missing replacement metadata before removing accepted work")
    try require(replacementVault.reconcileCalls.count == 1 && replacementVault.reconcileCalls[0].0 == provisional.operation.fileId && replacementVault.reconcileCalls[0].1 == confirmed.id, "Receipt replay must perform the persisted VFS key swap exactly once")

    let localFailureService = service("replacement-local-failure")
    let localFailureItem = try localFailureService.queue.enqueuePersistent(.encryptedUpload(fileId: "pending-local", fileName: "local", parentId: "ROOT", localPath: "/tmp/local", vaultId: "journal"))
    let localFailureVault = JournalVaultStub(vaultId: "journal")
    localFailureVault.reconcileError = JournalRegressionFailure.interrupted
    localFailureService.activeVFS = localFailureVault
    do {
        _ = try localFailureService.commitCompletedOperation(localFailureItem, result: SyncService.QueueResult(etag: "\"accepted\"", remotePath: "/encrypted-local", replacement: VirtualFileItem(id: "confirmed-local", name: "local", isDirectory: false, size: 7, modifiedAt: Date(), parentId: "ROOT", remotePath: "/encrypted-local", etag: "\"accepted\"")))
        throw JournalRegressionFailure.assertion("Expected local VFS reconciliation failure")
    } catch JournalRegressionFailure.interrupted {}
    try require(localFailureService.queue.getCount() == 1 && (try localFailureService.queue.hasCommitEntry(id: "completion:" + localFailureItem.id)), "A failed local key swap must retain both accepted work and its durable receipt")
    localFailureVault.reconcileError = nil
    try localFailureService.withJournalCommit {}
    try require(localFailureService.queue.getCount() == 0 && localFailureVault.reconcileCalls.count == 2, "Retrying local recovery must not re-execute network work")

    // An exact remote-success receipt with a damaged identity must not
    // block the whole vault, reissue either track, or discard accepted bytes.
    let missingIdentity = service("receipt-unmapped-isolation")
    let missingVault = JournalVaultStub(vaultId: "journal")
    missingIdentity.activeVFS = missingVault
    let missingRoot = root.appendingPathComponent("receipt-unmapped-isolation")
    let missingPayload = missingRoot.appendingPathComponent("payload")
    try FileManager.default.createDirectory(at: missingRoot, withIntermediateDirectories: true)
    try Data().write(to: missingPayload)
    let missingObject = "pending-unmapped-fixture"
    let missingItem = try missingIdentity.queue.enqueuePersistent(
        .encryptedUpload(fileId: missingObject, fileName: "empty-copy", parentId: "ROOT",
                         localPath: missingPayload.path, vaultId: "journal"),
        vaultId: "journal", sourceStableId: "fp_unmapped-fixture")
    guard let claimedMissing = try missingIdentity.queue.claimItem(id: missingItem.id),
          let missingDB = missingIdentity.syncDatabase else {
        throw JournalRegressionFailure.assertion("Missing claimed upload fixture")
    }
    let missingWAL = try SyncGenerationCommitter(syncDatabase: missingDB, vaultId: "journal")
        .commitGeneration(payloadURL: missingPayload, objectId: missingObject, parentId: nil,
                          name: "empty-copy", isDirectory: false, remotePath: "/encrypted-empty-copy",
                          operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
    try missingIdentity.queue.linkLegacyItem(id: missingItem.id, toWALOperation: missingWAL.operationId)
    let missingTwin = SyncWALCompletion(operationId: missingWAL.operationId, objectId: missingObject,
        generationId: missingWAL.generationId, operationType: "createFile")
    let missingConfirmed = VirtualFileItem(id: missingObject, name: "empty-copy", isDirectory: false,
        size: 0, modifiedAt: Date(), parentId: "ROOT", remotePath: "/encrypted-empty-copy", etag: "confirmed-tag")
    missingVault.reconcileError = ItemIdentityError.unmapped
    do {
        _ = try missingIdentity.commitCompletedOperation(claimedMissing,
            result: SyncService.QueueResult(etag: missingConfirmed.etag, remotePath: missingConfirmed.remotePath,
                                           replacement: missingConfirmed, stagedPath: missingPayload.path),
            wal: missingTwin, legacyItemId: missingItem.id, sourceStableId: "fp_unmapped-fixture")
        throw JournalRegressionFailure.assertion("Expected missing identity")
    } catch ItemIdentityError.unmapped {}
    var unrelatedRan = false
    try missingIdentity.withJournalCommit { unrelatedRan = true }
    let missingScheduler = SyncOperationsWALQueue(syncDatabase: missingDB, vaultId: "journal",
                                                  legacyQueue: missingIdentity.queue)
    try require(unrelatedRan && (try missingIdentity.queue.hasReplayableCompletion(operationId: missingItem.id))
        && (try missingIdentity.queue.allQuarantinedJournals()).contains(where: { $0.entryId == "completion:" + missingItem.id })
        && (try missingScheduler.claimWAL(operationId: missingWAL.operationId)) == nil
        && FileManager.default.fileExists(atPath: missingPayload.path),
        "Missing identity must preserve durable receipt and payload, gate exact WAL twin and permit unrelated work")
    missingVault.reconcileError = nil
    try missingIdentity.withJournalCommit {}
    try require(!(try missingIdentity.queue.hasReplayableCompletion(operationId: missingItem.id))
                && !(try missingIdentity.queue.allQuarantinedJournals()).contains(where: { $0.entryId == "completion:" + missingItem.id }),
        "A repaired identity must finish the original receipt, not submit a second upload")
    print("RECEIPT PASS missing identity quarantines exact confirmed upload; unrelated work progresses")

    let deletionService = service("delete-metadata-recovery")
    try deletionService.metadataStore.updateMetadataPersistent(original)
    let deletion = try deletionService.queue.enqueuePersistent(.delete(fileId: "/report", remotePath: "/report"), expectedETag: original.etag)
    deletionService.journalFaultInjector = { if $0 == .completionReceiptWritten { throw JournalRegressionFailure.interrupted } }
    do {
        _ = try deletionService.withJournalCommit { try deletionService.commitCompletedOperation(deletion, result: SyncService.QueueResult(deleted: true)) }
    } catch JournalRegressionFailure.interrupted { }
    try require(deletionService.metadataStore.getMetadata(fileId: "/report") != nil, "Confirmed delete must persist its receipt before changing local metadata")
    let deletionReopened = service("delete-metadata-recovery")
    try require(deletionReopened.metadataStore.getMetadata(fileId: "/report") == nil && deletionReopened.queue.getCount() == 0, "Delete receipt must recover metadata removal together with queue completion")
    let referencedPayload = service("referenced-clean-payload")
    let retainedStage = root.appendingPathComponent("referenced-clean-payload").appendingPathComponent("pending_uploads/current")
    try FileManager.default.createDirectory(at: retainedStage.deletingLastPathComponent(), withIntermediateDirectories: true)
    try Data("latest accepted bytes".utf8).write(to: retainedStage)
    var stageMetadata = original
    stageMetadata.localPath = retainedStage.path
    try referencedPayload.acceptSavePersistent(metadata: stageMetadata, operation: .upload(fileId: "/report", localPath: retainedStage.path, remotePath: "/report")) {}
    guard let stageOperation = try referencedPayload.queue.nextReadyItem() else { throw JournalRegressionFailure.assertion("Missing staged save") }
    _ = try referencedPayload.withJournalCommit {
        try referencedPayload.commitCompletedOperation(stageOperation, result: SyncService.QueueResult(etag: "\"current\"", remotePath: "/report", stagedPath: retainedStage.path), metadataFallback: stageMetadata)
    }
    try require(referencedPayload.queue.getCount() == 0 && referencedPayload.metadataStore.getMetadata(fileId: "/report")?.syncStatus == .synced && FileManager.default.fileExists(atPath: retainedStage.path), "Confirmed upload must retain staged bytes while clean metadata still references them")
    try require(try Data(contentsOf: retainedStage) == Data("latest accepted bytes".utf8), "Retained clean staging replica must contain the accepted version")
    // System-first runtime: accepted stage may be retired only after the
    // exact successful remote receipt, never because a save started.
    let systemVaultId = "system-first-completion-" + UUID().uuidString
    let systemRoot = CloudDrivePaths.vaultDirectory(for: systemVaultId)
    let systemStage = systemRoot.appendingPathComponent("pending_uploads", isDirectory: true)
    try FileManager.default.createDirectory(at: systemStage, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: systemRoot) }
    let systemService = SyncService(vaultId: systemVaultId,
        metadataStore: SyncMetadataStore(metadataURL: systemRoot.appendingPathComponent("metadata.db"), vaultId: systemVaultId),
        queue: OfflineSyncQueue(queueURL: systemRoot.appendingPathComponent("queue.db")),
        automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let systemStub = JournalVaultStub(vaultId: systemVaultId)
    systemStub.isEncrypted = false
    systemStub.systemManagedLocalStorage = true
    systemService.activeVFS = systemStub
    func completeSystemFixture(_ name: String, laterVersion: Bool, strong: Bool) throws {
        let id = "/" + name
        let url = systemStage.appendingPathComponent(name)
        let content = Data(("payload-" + name).utf8)
        try content.write(to: url)
        let before = FileMetadata(fileId: id, name: name, parentId: "ROOT", isDirectory: false,
            syncStatus: .pendingUpload, localPath: url.path, remotePath: id, size: Int64(content.count),
            localModifiedAt: Date(timeIntervalSince1970: 1000), etag: "\"old\"", remoteETag: "\"old\"")
        try systemService.acceptSavePersistent(metadata: before, operation: .upload(fileId: id, localPath: url.path, remotePath: id), expectedETag: before.etag) { }
        guard let upload = try systemService.queue.nextReadyItem(), upload.operation.fileId == id else { throw JournalRegressionFailure.assertion("Missing exact accepted stage") }
        try require(FileManager.default.fileExists(atPath: url.path), "Not yet confirmed bytes must remain")
        if laterVersion { try systemService.metadataStore.mutateMetadata(fileId: id) { $0.remoteETag = "\"later\"" } }
        _ = try systemService.withJournalCommit {
            try systemService.commitCompletedOperation(upload, result: SyncService.QueueResult(etag: strong ? "\"confirmed\"" : nil, remotePath: id, stagedPath: url.path), metadataFallback: before)
        }
        let after = try systemService.metadataStore.getMetadataPersistent(fileId: id)
        if strong && !laterVersion {
            try require(after?.localPath == nil && after?.syncStatus == .cloudOnly && after?.remoteETag == "\"confirmed\"" && !FileManager.default.fileExists(atPath: url.path), "System-owned clean completion releases only its exact staging replica")
        } else {
            try require(after?.localPath == url.path && FileManager.default.fileExists(atPath: url.path), "Uncertain or superseded revision must retain staging bytes")
        }
    }
    try completeSystemFixture("system-clean", laterVersion: false, strong: true)
    try completeSystemFixture("system-later", laterVersion: true, strong: true)
    try completeSystemFixture("system-weak", laterVersion: false, strong: false)
    // Both generations own one shared content-addressed payload. The first
    // successful receipt must not reclaim anything still owned by the second.
    guard let systemDB = systemService.syncDatabase else { throw JournalRegressionFailure.assertion("Missing scoped sync database") }
    let sharedBytes = Data("shared accepted bytes".utf8)
    let sharedStage = systemStage.appendingPathComponent(UUID().uuidString)
    try sharedBytes.write(to: sharedStage)
    let committer = SyncGenerationCommitter(syncDatabase: systemDB, vaultId: systemVaultId)
    let walQueue = SyncOperationsWALQueue(syncDatabase: systemDB, vaultId: systemVaultId)
    let sharedA = try committer.commitGeneration(payloadURL: sharedStage, objectId: "shared-a", parentId: nil,
        name: "shared-a", isDirectory: false, remotePath: "/shared-a", operationType: "createFile",
        expectedBaseETag: nil, currentETag: nil)
    let sharedB = try committer.commitGeneration(payloadURL: sharedStage, objectId: "shared-b", parentId: nil,
        name: "shared-b", isDirectory: false, remotePath: "/shared-b", operationType: "createFile",
        expectedBaseETag: nil, currentETag: nil)
    let sharedHash = try CreateAcceptanceCoordinator.sha256Hex(of: sharedStage)
    let sharedPath = SyncGenerationCommitter.payloadPath(forSha: sharedHash, vaultId: systemVaultId)
    let reclaim = PayloadJanitor(syncDatabase: systemDB, vaultId: systemVaultId,
        legacyMetadataStore: systemService.metadataStore, createAcceptanceQueue: systemService.queue)
    func confirmShared(_ receipt: CommitReceipt, _ id: String, _ tag: String) throws {
        try walQueue.recordWALSuccess(operationId: receipt.operationId, objectId: id,
            generationId: receipt.generationId, etag: tag, operationType: "createFile")
        try systemService.metadataStore.updateMetadataPersistent(FileMetadata(fileId: id, name: id,
            parentId: "ROOT", isDirectory: false, syncStatus: .cloudOnly, remotePath: "/" + id,
            size: Int64(sharedBytes.count), etag: tag, remoteETag: tag))
    }
    try confirmShared(sharedA, "shared-a", "strong-a")
    try require(try reclaim.reclaimConfirmedPayloads() == 0 && FileManager.default.fileExists(atPath: sharedPath),
        "Shared in-flight generation must protect bytes")
    try require(try reclaim.reclaimConfirmedStages() == 0 && FileManager.default.fileExists(atPath: sharedStage.path),
        "Shared pending WAL must protect original staging source")
    try confirmShared(sharedB, "shared-b", "W/weak-b")
    try require(try reclaim.reclaimConfirmedPayloads() == 0 && FileManager.default.fileExists(atPath: sharedPath),
        "Weak receipt must protect bytes")
    try confirmShared(sharedB, "shared-b", "strong-b")
    try systemService.metadataStore.mutateMetadata(fileId: "shared-b") { $0.localPath = sharedPath }
    try require(try reclaim.reclaimConfirmedPayloads() == 0 && FileManager.default.fileExists(atPath: sharedPath),
        "Local metadata reference must protect shared bytes")
    try systemService.metadataStore.mutateMetadata(fileId: "shared-b") { $0.localPath = nil }
    let blocker = try systemService.queue.enqueuePersistent(.upload(fileId: "another-owner", localPath: sharedPath, remotePath: "/another-owner"))
    try require(try reclaim.reclaimConfirmedPayloads() == 0 && FileManager.default.fileExists(atPath: sharedPath),
        "Legacy upload queue must protect shared bytes across objects")
    systemService.queue.removeItem(id: blocker.id)
    try require(try reclaim.reclaimConfirmedPayloads() == 1 && !FileManager.default.fileExists(atPath: sharedPath),
        "All exact confirmed owners released; reclaim shared bytes")
    try require(try committer.payloadReferenceCount(sha: sharedHash, vaultId: systemVaultId) == 2,
        "Keep confirmed generation history after physical cleanup")
    try require(try reclaim.reclaimConfirmedPayloads() == 0,
        "Shared reclaim must be idempotent")
    try require(try reclaim.reclaimConfirmedStages() == 1 && !FileManager.default.fileExists(atPath: sharedStage.path),
        "After both receipts and ownership checks, reclaim original staging source")
    try require(try reclaim.reclaimConfirmedStages() == 0, "Staging source reclaim is idempotent")
    print("✅ Shared confirmed upload reclaim preserves pending, weak and referenced bytes")
    print("✅ System-first upload completion preserves uncertain and superseded data")
    print("✅ Prepared enqueue CAS rollback and confirmed completion crash recovery passed")

    // MARK: - DEF-233（AD-194 方案 b2）守卫侧快照归一化回归组
    // 盲区闭环：守卫接受路径（回滚执行）携带全精度 Date 的用例此前全仓不存在（分析 §7）。
    // 日期比较一律在存储可表示域内进行（norm 双射），与生产守卫同口径。
    func storageDomainEqual(_ a: Date?, _ b: Date?) -> Bool {
        switch (a, b) {
        case (nil, nil): return true
        case let (a?, b?): return Date(timeIntervalSince1970: a.timeIntervalSince1970) == Date(timeIntervalSince1970: b.timeIntervalSince1970)
        default: return false
        }
    }
    func requireSameSnapshot(_ actual: FileMetadata?, _ expected: FileMetadata, _ label: String) throws {
        guard let actual else { throw JournalRegressionFailure.assertion("\(label): metadata missing after rollback") }
        try require(actual.fileId == expected.fileId && actual.name == expected.name && actual.parentId == expected.parentId && actual.isDirectory == expected.isDirectory && actual.syncStatus == expected.syncStatus && actual.localPath == expected.localPath && actual.remotePath == expected.remotePath && actual.size == expected.size && actual.etag == expected.etag && actual.remoteETag == expected.remoteETag && actual.downloadProgress == expected.downloadProgress && actual.uploadProgress == expected.uploadProgress, "\(label): scalar fields differ after rollback")
        try require(storageDomainEqual(actual.localModifiedAt, expected.localModifiedAt) && storageDomainEqual(actual.remoteModifiedAt, expected.remoteModifiedAt) && storageDomainEqual(actual.lastSyncTime, expected.lastSyncTime), "\(label): date fields differ after rollback (storage domain)")
    }

    // T-1：确定性 ULP 红证——扫描器 4096 内必中（不中 = 平台前提破裂，反恒真保险）。
    // 候选必须在 timeIntervalSinceReferenceDate 域生成：Date(timeIntervalSince1970:) 构造值
    // 本身就是存储往返不动点（§2.3），永不可命中；真实缺陷样本 = Date() 同款全精度内部值。
    func findRoundTripMismatch() throws -> Date {
        let base = Date().timeIntervalSinceReferenceDate
        let step = pow(2.0, -23.0)
        for k in 0..<4096 {
            let candidate = Date(timeIntervalSinceReferenceDate: base + Double(k) * step)
            if Date(timeIntervalSince1970: candidate.timeIntervalSince1970) != candidate { return candidate }
        }
        throw JournalRegressionFailure.assertion("T-1a: no Date storage round-trip mismatch within 4096 samples (platform premise broken)")
    }
    let mismatchDate = try findRoundTripMismatch()
    let ulpGuard = service("def233-ulp-guard")
    let ulpPrepared = FileMetadata(fileId: "/ulp", name: "ulp", parentId: "/", isDirectory: false, syncStatus: .pendingUpload, localPath: "/tmp/ulp", remotePath: "/ulp", localModifiedAt: mismatchDate, remoteModifiedAt: mismatchDate, lastSyncTime: mismatchDate)
    try ulpGuard.metadataStore.updateMetadataPersistent(ulpPrepared)
    try ulpGuard.metadataStore.restorePreparedMetadata(fileId: "/ulp", previous: nil, prepared: ulpPrepared)
    try require(ulpGuard.metadataStore.getMetadata(fileId: "/ulp") == nil, "T-1b: ULP-level mismatch must not block the exact-snapshot rollback (orphan metadata residue)")

    // T-2：全精度 100 采样（Date()×96 + 4 边界日期）persist→restore 回滚保真
    let sampler = service("def233-sampler")
    var sampleDates = (0..<96).map { _ in Date() }
    sampleDates.append(contentsOf: [Date(timeIntervalSince1970: 0), Date(timeIntervalSince1970: 978_307_200), Date(timeIntervalSince1970: 2_147_483_647), Date(timeIntervalSince1970: 4_102_444_800)])
    for (index, sample) in sampleDates.enumerated() {
        let fid = "/t2-\(index)"
        let baseline = FileMetadata(fileId: fid, name: "f\(index)", parentId: "/", isDirectory: false, syncStatus: .synced, localPath: "/tmp/prev\(index)", remotePath: "/prev\(index)", size: Int64(index), localModifiedAt: sample.addingTimeInterval(-86_400), etag: "\"prev\(index)\"", lastSyncTime: sample.addingTimeInterval(-3_600))
        var preparedSample = baseline
        preparedSample.syncStatus = .pendingUpload
        preparedSample.localPath = "/tmp/prepared\(index)"
        preparedSample.localModifiedAt = sample
        preparedSample.remoteModifiedAt = sample
        preparedSample.lastSyncTime = sample
        try sampler.metadataStore.updateMetadataPersistent(preparedSample)
        try sampler.metadataStore.restorePreparedMetadata(fileId: fid, previous: baseline, prepared: preparedSample)
        try requireSameSnapshot(sampler.metadataStore.getMetadata(fileId: fid), baseline, "T-2 sample \(index)")
    }

    // T-3：并发守卫负向（红线锁定）——并发编辑落盘后守卫必须仍拒绝回滚
    let concurrentGuard = service("def233-concurrent-guard")
    let guardPrepared = FileMetadata(fileId: "/guard", name: "guard", parentId: "/", isDirectory: false, syncStatus: .pendingUpload, localPath: "/tmp/guard", remotePath: "/guard", localModifiedAt: Date(), remoteModifiedAt: Date(), lastSyncTime: Date())
    try concurrentGuard.metadataStore.updateMetadataPersistent(guardPrepared)
    try concurrentGuard.metadataStore.mutateMetadata(fileId: "/guard") { metadata in
        metadata.etag = "\"concurrent-edit\""
        metadata.localModifiedAt = Date()
    }
    try concurrentGuard.metadataStore.restorePreparedMetadata(fileId: "/guard", previous: nil, prepared: guardPrepared)
    let guarded = try concurrentGuard.metadataStore.getMetadataPersistent(fileId: "/guard")
    try require(guarded?.etag == "\"concurrent-edit\"" && guarded?.syncStatus == .pendingUpload, "T-3: guard must still reject rollback after a concurrent edit (red line)")

    // T-4：current==nil 早退 parity——不抛、保持缺失、不写回 previous
    let missingCurrent = service("def233-missing-current")
    let orphanPrepared = FileMetadata(fileId: "/absent", name: "absent", parentId: "/", isDirectory: false, syncStatus: .pendingUpload, localPath: "/tmp/absent", remotePath: "/absent", localModifiedAt: Date())
    let orphanPrevious = FileMetadata(fileId: "/absent", name: "absent", parentId: "/", isDirectory: false, syncStatus: .synced, localPath: "/tmp/absent-old", remotePath: "/absent", etag: "\"old\"")
    try missingCurrent.metadataStore.restorePreparedMetadata(fileId: "/absent", previous: orphanPrevious, prepared: orphanPrepared)
    try require(missingCurrent.metadataStore.getMetadata(fileId: "/absent") == nil, "T-4: missing current must stay missing (no rollback write)")

    // T-5：全 nil-Date 夹具 parity——回滚行为与修复前逐字一致
    let nilDates = service("def233-nil-dates")
    let nilPrevious = FileMetadata(fileId: "/nil", name: "nil", parentId: "/", isDirectory: false, syncStatus: .synced, localPath: "/tmp/nil-old", remotePath: "/nil", etag: "\"nil-base\"")
    var nilPrepared = nilPrevious
    nilPrepared.syncStatus = .pendingUpload
    nilPrepared.localPath = "/tmp/nil-prepared"
    try nilDates.metadataStore.updateMetadataPersistent(nilPrepared)
    try nilDates.metadataStore.restorePreparedMetadata(fileId: "/nil", previous: nilPrevious, prepared: nilPrepared)
    try requireSameSnapshot(nilDates.metadataStore.getMetadata(fileId: "/nil"), nilPrevious, "T-5")
    try require(nilDates.metadataStore.getMetadata(fileId: "/nil")?.localModifiedAt == nil, "T-5: nil Date fields must stay nil")

    // T-6：端到端 W2 微缩复现（DEF-032 事故形状）——新建文件（previous=nil）+ 全精度 Date
    // 崩于 .enqueueMetadataWritten 窗；重开恢复必须删除孤儿元数据并销账 journal 意图
    let w2 = service("def233-w2-e2e")
    let w2Metadata = FileMetadata(fileId: "/w2", name: "w2", parentId: "/", isDirectory: false, syncStatus: .pendingUpload, localPath: "/tmp/w2-payload", remotePath: "/w2", localModifiedAt: Date())
    w2.journalFaultInjector = { if $0 == .enqueueMetadataWritten { throw JournalRegressionFailure.interrupted } }
    do {
        try w2.acceptSavePersistent(metadata: w2Metadata, operation: .upload(fileId: "/w2", localPath: "/tmp/w2-payload", remotePath: "/w2")) {}
        throw JournalRegressionFailure.assertion("T-6: expected W2 interruption")
    } catch JournalRegressionFailure.interrupted { }
    let w2Reopened = service("def233-w2-e2e")
    try require(w2Reopened.metadataStore.getMetadata(fileId: "/w2") == nil, "T-6: W2 crash recovery must remove orphaned prepared metadata")
    try require(try w2Reopened.queue.pendingCommitEntries().isEmpty, "T-6: journal intent must be retired after recovery")

    // T-7：norm 不动点包络（分析 §2.3 证明的经验复核）——1970-01-01..2100-01-01 确定性扫描 × 亚微秒扰动。
    // 在 referenceDate 域扫描：候选为全精度原始值（Date() 同款），逐点断言 norm 后往返恒等；
    // nextUp 扰动在该全域恒为亚微秒（|x|≤3.2e9 ⇒ ULP≤2^-21≈4.8e-7 s）。
    // 注：蓝图「步长 37 s」与 §2.3「万级扫描」矛盾（37 s 步长 = 1.1 亿点）；取 37 天步长达成万级，
    // 不动点证明不依赖采样密度，边界年代另由 T-2 经真实持久化链路精确覆盖（偏离登记 impl-notes §7）。
    var sweepCount = 0
    var sweepX = -978_307_200.0 // 1970-01-01 的 timeIntervalSinceReferenceDate
    let sweepEnd = 4_102_444_800.0 - 978_307_200.0 // 2100-01-01
    while sweepX <= sweepEnd {
        var probe = sweepX
        for _ in 0..<8 {
            let candidate = Date(timeIntervalSinceReferenceDate: probe)
            let normalized = Date(timeIntervalSince1970: candidate.timeIntervalSince1970)
            try require(Date(timeIntervalSince1970: normalized.timeIntervalSince1970) == normalized, "T-7: norm fixed-point violated at reference offset \(probe)")
            sweepCount += 1
            probe = probe.nextUp
        }
        sweepX += 37.0 * 86_400.0
    }
    try require(sweepCount > 10_000, "T-7: sweep density too low (\(sweepCount))")
    print("✅ DEF-233 storage-domain snapshot guard normalization regression passed")
}
