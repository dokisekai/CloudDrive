import Foundation

/// 同步活动的操作类型（覆盖上传、下载、删除、移动、创建目录与冲突）。
public enum SyncActivityKind: String, Codable, Sendable, CaseIterable {
    case upload
    case download
    case delete
    case move
    case createDirectory
    case conflict

    public var displayTitle: String {
        switch self {
        case .upload:          return "上传"
        case .download:        return "下载"
        case .delete:          return "删除"
        case .move:            return "移动"
        case .createDirectory: return "新建目录"
        case .conflict:        return "冲突"
        }
    }

    public var symbolName: String {
        switch self {
        case .upload:          return "arrow.up.circle.fill"
        case .download:        return "arrow.down.circle.fill"
        case .delete:          return "trash.circle.fill"
        case .move:            return "arrow.left.arrow.right.circle.fill"
        case .createDirectory: return "folder.badge.plus"
        case .conflict:        return "exclamationmark.triangle.fill"
        }
    }
}

/// 同步活动的生命周期阶段。
public enum SyncActivityPhase: String, Codable, Sendable, CaseIterable {
    case queued       // 已入队等待调度
    case running      // 执行中（上传/下载带 progress）
    case retryWait    // 瞬态失败退避等待
    case conflict     // 远端版本冲突（HTTP 412）
    case failed       // 永久失败或鉴权失败
    case completed    // 最近完成

    public var displayTitle: String {
        switch self {
        case .queued:    return "等待中"
        case .running:   return "执行中"
        case .retryWait: return "等待重试"
        case .conflict:  return "冲突"
        case .failed:    return "失败"
        case .completed: return "已完成"
        }
    }
}

/// 单条同步活动视图模型（只含脱敏后的展示元数据，严禁承载凭据/密钥）。
public struct SyncActivityItem: Identifiable, Codable, Sendable, Equatable {
    public let id: String
    public let vaultId: String
    public let vaultName: String
    public let fileId: String
    public let displayName: String
    public let relativePath: String
    public let kind: SyncActivityKind
    public let phase: SyncActivityPhase
    public let progress: Double?
    public let totalBytes: Int64?
    public let completedBytes: Int64?
    public let retryCount: Int
    public let nextAttemptAt: Date?
    public let lastErrorMessage: String?
    public let updatedAt: Date
    public let isAuthFailure: Bool
    public let canRetry: Bool
    public let canRevealInFinder: Bool

    /// A retained destructive intent must be verified read-only, not reissued or
    /// discarded via the ordinary failed-operation actions. Computed from the
    /// existing persisted marker; this does not change the activity wire format.
    public var isDeletionProofRequired: Bool {
        kind == .delete && lastErrorMessage?.hasPrefix("[delete-proof-required]") == true
    }
    public var canDismiss: Bool { phase == .failed && !isDeletionProofRequired }

    public init(
        id: String,
        vaultId: String,
        vaultName: String,
        fileId: String,
        displayName: String,
        relativePath: String,
        kind: SyncActivityKind,
        phase: SyncActivityPhase,
        progress: Double? = nil,
        totalBytes: Int64? = nil,
        completedBytes: Int64? = nil,
        retryCount: Int = 0,
        nextAttemptAt: Date? = nil,
        lastErrorMessage: String? = nil,
        updatedAt: Date = Date(),
        isAuthFailure: Bool = false,
        canRetry: Bool = false,
        canRevealInFinder: Bool = false
    ) {
        self.id = id
        self.vaultId = vaultId
        self.vaultName = vaultName
        self.fileId = fileId
        self.displayName = displayName
        self.relativePath = relativePath
        self.kind = kind
        self.phase = phase
        self.progress = progress
        self.totalBytes = totalBytes
        self.completedBytes = completedBytes
        self.retryCount = retryCount
        self.nextAttemptAt = nextAttemptAt
        self.lastErrorMessage = lastErrorMessage
        self.updatedAt = updatedAt
        self.isAuthFailure = isAuthFailure
        self.canRetry = canRetry
        self.canRevealInFinder = canRevealInFinder
    }
}

/// 同步活动汇总统计（用于顶部 KPI 与侧边栏角标）。
public struct SyncActivitySummary: Codable, Sendable, Equatable {
    public let runningCount: Int
    public let queuedCount: Int
    public let retryWaitCount: Int
    public let conflictCount: Int
    public let failedCount: Int
    public let completedRecentCount: Int

    public var badgeCount: Int {
        runningCount + queuedCount + retryWaitCount + conflictCount + failedCount
    }

    public var hasAttentionItems: Bool {
        conflictCount > 0 || failedCount > 0
    }

    public init(
        runningCount: Int = 0,
        queuedCount: Int = 0,
        retryWaitCount: Int = 0,
        conflictCount: Int = 0,
        failedCount: Int = 0,
        completedRecentCount: Int = 0
    ) {
        self.runningCount = runningCount
        self.queuedCount = queuedCount
        self.retryWaitCount = retryWaitCount
        self.conflictCount = conflictCount
        self.failedCount = failedCount
        self.completedRecentCount = completedRecentCount
    }
}

/// 一次完整的只读活动快照。
public struct SyncActivitySnapshot: Codable, Sendable, Equatable {
    public let items: [SyncActivityItem]
    public let summary: SyncActivitySummary
    public let capturedAt: Date

    public init(items: [SyncActivityItem], summary: SyncActivitySummary, capturedAt: Date = Date()) {
        self.items = items
        self.summary = summary
        self.capturedAt = capturedAt
    }

    public static let empty = SyncActivitySnapshot(items: [], summary: SyncActivitySummary())
}
