import Foundation
import CloudDriveContracts

/// 传输进度轻量输入（屏蔽上层 FileProgressPublisher 具体类型）。
public struct SyncActivityTransferProgress: Sendable, Equatable {
    public let progress: Double
    public let completedBytes: Int64?
    public let totalBytes: Int64?

    public init(progress: Double, completedBytes: Int64? = nil, totalBytes: Int64? = nil) {
        self.progress = min(max(progress, 0.0), 1.0)
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
    }
}

/// 同步活动只读快照聚合器（零 SQLite3 / 存储驱动直接依赖）。
///
/// 聚合来源：
/// 1. 队列待办/执行/重试/失败项（`SyncQueueItem`）
/// 2. 元数据冲突与展示名（`FileMetadata`）
/// 3. 实时传输字节进度（可选）
/// 4. 最近完成环形缓冲（有界，默认上限 100）
public final class SyncActivitySnapshotProvider: @unchecked Sendable {
    public static let shared = SyncActivitySnapshotProvider()

    private let lock = NSLock()
    private let maxCompletedHistory: Int
    private var completedBuffer: [SyncActivityItem] = []

    public init(maxCompletedHistory: Int = 100) {
        self.maxCompletedHistory = max(1, maxCompletedHistory)
    }

    public func recordCompleted(_ item: SyncActivityItem) {
        lock.lock()
        completedBuffer.removeAll { $0.id == item.id }
        completedBuffer.insert(item, at: 0)
        if completedBuffer.count > maxCompletedHistory {
            completedBuffer.removeLast(completedBuffer.count - maxCompletedHistory)
        }
        lock.unlock()
    }

    public func recentCompleted(vaultId: String? = nil) -> [SyncActivityItem] {
        lock.lock()
        defer { lock.unlock() }
        guard let vaultId else { return completedBuffer }
        return completedBuffer.filter { $0.vaultId == vaultId }
    }

    public func clearCompleted(vaultId: String? = nil) {
        lock.lock()
        if let vaultId {
            completedBuffer.removeAll { $0.vaultId == vaultId }
        } else {
            completedBuffer.removeAll()
        }
        lock.unlock()
    }

    /// 构建单库只读快照，按「执行中 → 冲突 → 失败 → 等待重试 → 等待中 → 最近完成」排序。
    public func buildSnapshot(
        vaultId: String,
        vaultName: String,
        queueItems: [SyncQueueItem],
        metadataByFileId: [String: FileMetadata],
        activeProgressByFileId: [String: SyncActivityTransferProgress] = [:],
        activeProgressByQueueId: [String: SyncActivityTransferProgress] = [:],
        now: Date = Date(),
        walDeletionProofItems: [SyncActivityItem] = []
    ) -> SyncActivitySnapshot {
        var activeItems: [SyncActivityItem] = []
        var coveredConflictFileIds: Set<String> = []

        // WAL proof rows are read-only status, including cases with no legacy
        // mirror. Replace only the exactly-linked mirror's presentation.
        var proofById = Dictionary(walDeletionProofItems.filter { $0.kind == .delete && ($0.isDeletionProofRequired || $0.phase == .conflict) && $0.vaultId == vaultId }.map { ($0.id, $0) },
                                   uniquingKeysWith: { first, _ in first })
        for q in queueItems {
            if let proof = proofById[q.id], q.operation.fileId == proof.fileId,
               Self.activityKind(for: q.operation) == .delete {
                activeItems.append(proof)
                proofById.removeValue(forKey: q.id)
                continue
            }
            let meta = metadataByFileId[q.operation.fileId]
            let prog = activeProgressByQueueId[q.id] ?? activeProgressByFileId[q.operation.fileId]
            let mapped = Self.mapQueueItem(
                q,
                vaultId: vaultId,
                vaultName: vaultName,
                metadata: meta,
                progress: prog,
                now: now
            )
            if mapped.phase == .conflict {
                coveredConflictFileIds.insert(mapped.fileId)
            }
            activeItems.append(mapped)
        }

        activeItems.append(contentsOf: proofById.values)

        // 元数据中存在冲突但已无队列项的条目也要呈现在「冲突」区
        for meta in metadataByFileId.values where meta.syncStatus == .conflict && !coveredConflictFileIds.contains(meta.fileId) {
            activeItems.append(
                SyncActivityItem(
                    id: "conflict:\(meta.fileId)",
                    vaultId: vaultId,
                    vaultName: vaultName,
                    fileId: meta.fileId,
                    displayName: meta.name,
                    relativePath: meta.remotePath ?? meta.name,
                    kind: .conflict,
                    phase: .conflict,
                    lastErrorMessage: "Remote revision changed; conflict awaits resolution",
                    updatedAt: meta.localModifiedAt ?? now,
                    canRetry: false,
                    canRevealInFinder: true
                )
            )
        }

        let completed = recentCompleted(vaultId: vaultId)
        let allItems = (activeItems + completed).sorted { lhs, rhs in
            let lOrder = Self.sortPriority(lhs.phase)
            let rOrder = Self.sortPriority(rhs.phase)
            if lOrder != rOrder { return lOrder < rOrder }
            return lhs.updatedAt > rhs.updatedAt
        }

        let summary = SyncActivitySummary(
            runningCount: activeItems.filter { $0.phase == .running }.count,
            queuedCount: activeItems.filter { $0.phase == .queued }.count,
            retryWaitCount: activeItems.filter { $0.phase == .retryWait }.count,
            conflictCount: activeItems.filter { $0.phase == .conflict }.count,
            failedCount: activeItems.filter { $0.phase == .failed }.count,
            completedRecentCount: completed.count
        )

        return SyncActivitySnapshot(items: allItems, summary: summary, capturedAt: now)
    }

    public static func mapQueueItem(
        _ item: SyncQueueItem,
        vaultId: String,
        vaultName: String,
        metadata: FileMetadata?,
        progress: SyncActivityTransferProgress?,
        now: Date = Date()
    ) -> SyncActivityItem {
        let kind = activityKind(for: item.operation)
        let phase = activityPhase(for: item, now: now)
        let displayName = resolveDisplayName(operation: item.operation, metadata: metadata)
        let relativePath = metadata?.remotePath ?? item.operation.remotePath ?? displayName
        let isAuth = item.isAuthFailure == true
        let canRetry = (phase == .failed || phase == .retryWait) && item.isPermanentFailure != true && !isAuth && !isDeletionProofRequired(item)
        let canReveal = kind != .delete && phase != .failed

        return SyncActivityItem(
            id: item.id,
            vaultId: vaultId,
            vaultName: vaultName,
            fileId: item.operation.fileId,
            displayName: displayName,
            relativePath: relativePath,
            kind: kind,
            phase: phase,
            progress: phase == .running ? progress?.progress : nil,
            totalBytes: isDeletionProofRequired(item) ? nil : (progress?.totalBytes ?? item.acceptedSize ?? metadata?.size),
            completedBytes: phase == .running ? progress?.completedBytes : nil,
            retryCount: item.retryCount,
            nextAttemptAt: phase == .retryWait ? item.nextAttemptAt : nil,
            lastErrorMessage: item.lastError,
            updatedAt: item.startedAt ?? item.createdAt,
            isAuthFailure: isAuth,
            canRetry: canRetry,
            canRevealInFinder: canReveal
        )
    }

    public static func activityKind(for operation: SyncOperation) -> SyncActivityKind {
        switch operation {
        case .upload, .encryptedUpload:
            return .upload
        case .download:
            return .download
        case .delete, .deleteItem:
            return .delete
        case .move:
            return .move
        case .createDirectory, .encryptedCreateDirectory:
            return .createDirectory
        }
    }

    public static func isDeletionProofRequired(_ item: SyncQueueItem) -> Bool {
        activityKind(for: item.operation) == .delete && item.lastError?.hasPrefix("[delete-proof-required]") == true
    }

    public static func activityPhase(for item: SyncQueueItem, now: Date) -> SyncActivityPhase {
        if isDeletionProofRequired(item) { return .failed }
        if item.blockedByConflict == true { return .conflict }
        if item.isPermanentFailure == true || item.isAuthFailure == true { return .failed }
        if item.startedAt != nil { return .running }
        if let next = item.nextAttemptAt, next > now { return .retryWait }
        return .queued
    }

    /// Construct a read-only activity row for a WAL operation that cannot be
    /// safely retried or discarded. The exact durable link selects the mirror.
    public static func mapWALDeletionProof(
        _ wal: WALQueueItem, linkedLegacyId: String? = nil, vaultName: String
    ) -> SyncActivityItem? {
        let blockedConflict = wal.lastErrorCode == "conflict"
        guard (wal.lastErrorCode == "delete-proof-required" || blockedConflict),
              wal.operationType == "delete" || wal.operationType == "deleteItem" else { return nil }
        let name = wal.acceptedName ?? (wal.name.isEmpty ? (wal.targetPath as NSString).lastPathComponent : wal.name)
        return SyncActivityItem(
            id: linkedLegacyId ?? "wal-proof:\(wal.operationId)",
            vaultId: wal.vaultId,
            vaultName: vaultName,
            fileId: wal.objectId,
            displayName: name.isEmpty ? wal.objectId : name,
            relativePath: wal.targetPath,
            kind: .delete,
            phase: blockedConflict ? .conflict : .failed,
            retryCount: wal.retryCount,
            lastErrorMessage: blockedConflict ? (wal.lastErrorMessage ?? "Remote revision changed; deletion paused") : "[delete-proof-required]",
            updatedAt: wal.createdAt,
            canRetry: false,
            canRevealInFinder: false
        )
    }

    private static func resolveDisplayName(operation: SyncOperation, metadata: FileMetadata?) -> String {
        if let name = metadata?.name, !name.isEmpty { return name }
        switch operation {
        case .encryptedUpload(_, let fileName, _, _, _):
            return fileName
        case .createDirectory(_, let name, _, _), .encryptedCreateDirectory(_, let name, _, _, _):
            return name
        case .upload(_, _, let remotePath), .download(_, let remotePath, _), .delete(_, let remotePath), .deleteItem(_, let remotePath, _, _, _):
            let last = (remotePath as NSString).lastPathComponent
            return last.isEmpty ? operation.fileId : last
        case .move(_, _, let targetRemotePath):
            let last = (targetRemotePath as NSString).lastPathComponent
            return last.isEmpty ? operation.fileId : last
        }
    }

    private static func sortPriority(_ phase: SyncActivityPhase) -> Int {
        switch phase {
        case .running:   return 0
        case .conflict:  return 1
        case .failed:    return 2
        case .retryWait: return 3
        case .queued:    return 4
        case .completed: return 5
        }
    }
}

// Activity-only read surface: does not claim, reset, replay or dismiss any WAL
// operation. Sending rows retain their durable destructive intent.
extension SyncManager {
    public func deletionProofActivityItems(vaultName: String, queueItems: [SyncQueueItem]) throws -> [SyncActivityItem] {
        guard let database = service.syncDatabase, let vaultId = service.vaultId else { return [] }
        let walQueue = SyncOperationsWALQueue(syncDatabase: database, vaultId: vaultId, legacyQueue: queue)
        let rows = try walQueue.abandonedSendingWAL() + walQueue.blockedDeletionConflictWAL()
        let byId = Dictionary(queueItems.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return try rows.compactMap { wal in
            guard (wal.lastErrorCode == "delete-proof-required" || wal.lastErrorCode == "conflict"),
                  wal.operationType == "delete" || wal.operationType == "deleteItem" else { return nil }
            let linkedId = try queue.legacyItemId(forWALOperation: wal.operationId)
            let mirror = linkedId.flatMap { byId[$0] }
            let exactId = mirror.flatMap { item -> String? in
                guard item.operation.fileId == wal.objectId,
                      SyncActivitySnapshotProvider.activityKind(for: item.operation) == .delete else { return nil }
                return item.id
            }
            return SyncActivitySnapshotProvider.mapWALDeletionProof(wal, linkedLegacyId: exactId, vaultName: vaultName)
        }
    }
}
