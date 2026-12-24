import Foundation

/// 存储层统一的限流/退避分类（Layer 0 抽象，不含特定网盘厂商私有常量）
public enum StorageRateLimitKind: String, Sendable, Equatable {
    /// 服务端频率控制（如 HTTP 429 / QPS 超限）
    case serverFrequencyLimit
    /// 服务端强制冷却（如 DRM 限制或带 Retry-After 下限的 503）
    case serverCooldown
    /// 客户端本地请求配额保护触发
    case localQuotaExceeded
    /// 服务端瞬态繁忙（如异步任务冲突 503）
    case transientBusy
    /// 未分类退避
    case unknown
}

/// 存储层统一的限流与退避状态快照（供驱动层上报、Sync/App 层聚合展示）
public struct StorageRateLimitInfo: Sendable, Equatable {
    public let kind: StorageRateLimitKind
    public let retryAt: Date?
    public let detail: String?
    public let errorCode: String?
    public let usedPerMinute: Int?
    public let maxPerMinute: Int?
    public let usedPerDay: Int?
    public let maxPerDay: Int?
    public let affectedVaultNames: [String]
    public let waitingTaskCount: Int

    public init(
        kind: StorageRateLimitKind,
        retryAt: Date? = nil,
        detail: String? = nil,
        errorCode: String? = nil,
        usedPerMinute: Int? = nil,
        maxPerMinute: Int? = nil,
        usedPerDay: Int? = nil,
        maxPerDay: Int? = nil,
        affectedVaultNames: [String] = [],
        waitingTaskCount: Int = 0
    ) {
        self.kind = kind
        self.retryAt = retryAt
        self.detail = detail
        self.errorCode = errorCode
        self.usedPerMinute = usedPerMinute
        self.maxPerMinute = maxPerMinute
        self.usedPerDay = usedPerDay
        self.maxPerDay = maxPerDay
        self.affectedVaultNames = affectedVaultNames
        self.waitingTaskCount = waitingTaskCount
    }

    public var isActive: Bool {
        guard let retryAt else { return false }
        return retryAt > Date()
    }

    /// 面向用户的统一标题
    public var displayTitle: String {
        switch kind {
        case .serverFrequencyLimit:
            return "网盘接口频控退避中"
        case .serverCooldown:
            return "网盘服务端冷却中"
        case .localQuotaExceeded:
            return "已达本地请求保护上限"
        case .transientBusy:
            return "网盘服务端繁忙，等待重试"
        case .unknown:
            return "同步任务退避重试中"
        }
    }

    /// 面向用户的统一说明（区分官方是否给出解封时间）
    public var displayHint: String {
        switch kind {
        case .serverFrequencyLimit:
            return "服务端不返回精确解封时间，已按退避策略自动重试"
        case .serverCooldown:
            return "触发服务端冷却策略，建议等待倒计时结束后自动恢复"
        case .localQuotaExceeded:
            return "客户端保护阈值已触发，防止继续高频请求加剧限流"
        case .transientBusy:
            return "服务端正在处理其他任务，稍后会自动重试"
        case .unknown:
            return "正在等待下一次自动重试"
        }
    }
}

public extension StorageError {
    /// 是否属于频控（HTTP 429）
    var isRateLimited: Bool {
        statusCode == 429
    }

    /// 是否属于可退避的瞬态服务端错误（HTTP 429 / 503）
    var isTransientServiceError: Bool {
        guard let code = statusCode else { return false }
        return code == 429 || code == 503
    }

    /// 统一判定任意错误（含被上层包装为 NSError / VFSError 的错误）是否为频控或瞬态服务端错误。
    /// UI 与上层编排仅依赖本抽象，不再直接硬编码具体网盘的私有 errno 或英文文案。
    static func isTransientOrRateLimitedError(_ error: Error) -> Bool {
        if let storageError = error as? StorageError {
            return storageError.isTransientServiceError
        }
        let message = error.localizedDescription.lowercased()
        return message.contains("statuscode: 429")
            || message.contains("状态码 429")
            || message.contains("statuscode: 503")
            || message.contains("状态码 503")
            || message.contains("触发接口频控限制")
            || message.contains("rate limit exceeded")
            || message.contains("frequenc")
    }
}
