import Foundation
import CloudDriveContracts
import CloudDriveSync

private enum DeletionProofActivityFailure: Error {
    case assertion(String)
}

func runDeletionProofActivityRegression() throws {
    func require(_ condition: Bool, _ description: String) throws {
        if !condition { throw DeletionProofActivityFailure.assertion(description) }
    }
    let now = Date()
    let proof = SyncQueueItem(
        id: "legacy-proof",
        operation: .deleteItem(fileId: "folder", remotePath: "/folder", isDirectory: true, directoryId: nil, vaultId: "v"),
        retryCount: 2, lastError: "[delete-proof-required] verification pending",
        nextAttemptAt: now.addingTimeInterval(15), blockedByConflict: true, startedAt: now
    )
    let ordinary = SyncQueueItem(id: "ordinary-delete",
        operation: .delete(fileId: "other", remotePath: "/other"))
    let upload = SyncQueueItem(id: "upload", operation: .upload(fileId: "unrelated", localPath: "/tmp/data", remotePath: "/dest"), startedAt: now)
    let mapped = SyncActivitySnapshotProvider.mapQueueItem(proof, vaultId: "v", vaultName: "Vault",
        metadata: nil, progress: .init(progress: 0.5, completedBytes: 10, totalBytes: 20), now: now)
    try require(mapped.kind == .delete && mapped.isDeletionProofRequired, "Proof marker is retained as a deletion status")
    try require(mapped.phase == .failed && !mapped.canRetry && !mapped.canDismiss && !mapped.canRevealInFinder,
        "Read-only verification is attention-only, never a manual reissue/dismiss")
    try require(mapped.progress == nil && mapped.completedBytes == nil && mapped.totalBytes == nil && mapped.nextAttemptAt == nil,
        "Awaiting proof is neither active upload nor a retry countdown")
    try require(SyncActivitySnapshotProvider.activityPhase(for: ordinary, now: now) == .queued,
        "Ordinary pending delete remains a separate lifecycle state")

    let wal = WALQueueItem(operationId: "wal-proof", vaultId: "v", objectId: "folder",
        parentId: "ROOT", operationType: "deleteItem", generation: "g", payloadId: nil, payloadSize: 0,
        payloadHash: nil, sourcePath: nil, targetPath: "/folder", expectedBaseETag: nil,
        dependencyIds: nil, retryCount: 2, nextRetryAt: now, lastErrorCode: "delete-proof-required",
        lastErrorMessage: "verification pending", createdAt: now, payloadPath: nil,
        name: "folder", isDirectory: true)
    guard let walOnly = SyncActivitySnapshotProvider.mapWALDeletionProof(wal, vaultName: "Vault"),
          let linked = SyncActivitySnapshotProvider.mapWALDeletionProof(wal, linkedLegacyId: proof.id, vaultName: "Vault") else {
        throw DeletionProofActivityFailure.assertion("WAL proof must be visible with or without a mirror")
    }
    try require(walOnly.id == "wal-proof:wal-proof" && walOnly.isDeletionProofRequired && !walOnly.canDismiss,
                "WAL-only operation is visible and protected")
    let provider = SyncActivitySnapshotProvider()
    let merged = provider.buildSnapshot(vaultId: "v", vaultName: "Vault", queueItems: [proof, ordinary, upload],
        metadataByFileId: [:], now: now, walDeletionProofItems: [linked])
    try require(merged.items.filter(\.isDeletionProofRequired).count == 1 && merged.items.count == 3,
        "Exactly-linked WAL and legacy mirrors are shown once")
    try require(merged.summary.runningCount == 1 && merged.summary.retryWaitCount == 0
        && merged.summary.queuedCount == 1 && merged.summary.failedCount == 1,
        "Proof does not contribute to the active ticker or retry counts")
    let only = provider.buildSnapshot(vaultId: "v", vaultName: "Vault", queueItems: [],
        metadataByFileId: [:], now: now, walDeletionProofItems: [walOnly])
    try require(only.items.count == 1 && only.summary.runningCount == 0 && only.summary.retryWaitCount == 0,
        "WAL-only proof does not start the active ticker")
    let blocked = WALQueueItem(operationId: "wal-conflict", vaultId: "v", objectId: "other",
        parentId: "ROOT", operationType: "delete", generation: "g2", payloadId: nil, payloadSize: 0,
        payloadHash: nil, sourcePath: nil, targetPath: "/other", expectedBaseETag: "\"old\"",
        dependencyIds: nil, retryCount: 1, nextRetryAt: nil, lastErrorCode: "conflict",
        lastErrorMessage: "Accepted deletion revision changed", createdAt: now, payloadPath: nil,
        name: "other", isDirectory: false)
    guard let durableConflict = SyncActivitySnapshotProvider.mapWALDeletionProof(blocked,
        linkedLegacyId: ordinary.id, vaultName: "Vault") else {
        throw DeletionProofActivityFailure.assertion("Paused deletion conflict must be visible after restart")
    }
    let mergedConflict = provider.buildSnapshot(vaultId: "v", vaultName: "Vault",
        queueItems: [ordinary], metadataByFileId: [:], now: now, walDeletionProofItems: [durableConflict])
    try require(mergedConflict.items.count == 1 && mergedConflict.items[0].phase == .conflict &&
                !mergedConflict.items[0].canRetry && !mergedConflict.items[0].canDismiss &&
                mergedConflict.summary.conflictCount == 1 && mergedConflict.summary.queuedCount == 0,
                "Authoritative WAL conflict overrides reconstructed queued legacy mirror without allowing destructive dismiss")

}
