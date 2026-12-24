import Foundation

/// 轻量级进程内熔断器与退避工具（无外部中间件依赖）。
///
/// 用途：按存储源（例如 `webdav:<host>` / `baidupan:<vaultId>`）隔离连续故障，
/// 避免弱网、限流（429）或鉴权失效（401）时后台同步队列疯狂重试打爆接口与日志。
public final class StorageCircuitBreaker {
    public enum State: String, Sendable, Equatable {
        case closed
        case open
        case halfOpen
    }

    public struct Snapshot: Sendable, Equatable {
        public let key: String
        public let state: State
        public let consecutiveFailures: Int
        public let openUntil: Date?
        public let lastErrorSummary: String?
    }

    public static let shared = StorageCircuitBreaker()

    private struct Entry {
        var state: State = .closed
        var consecutiveFailures: Int = 0
        var openUntil: Date?
        var lastErrorSummary: String?
    }

    private let lock = NSLock()
    private var entries: [String: Entry] = [:]
    private let failureThreshold: Int
    private let cooldownSeconds: TimeInterval
    private let clock: any SyncClock

    public init(failureThreshold: Int = 5, cooldownSeconds: TimeInterval = 30, clock: any SyncClock = SystemSyncClock()) {
        self.failureThreshold = max(1, failureThreshold)
        self.cooldownSeconds = max(1, cooldownSeconds)
        self.clock = clock
    }

    /// 检查某个存储源当前是否允许发起请求（`open` 且未过冷却期时返回 `false`）。
    public func allowRequest(for key: String, now: Date? = nil) -> Bool {
        let current = now ?? clock.now
        return lock.withLock {
            guard var entry = entries[key] else { return true }
            switch entry.state {
            case .closed:
                return true
            case .open, .halfOpen:
                if let openUntil = entry.openUntil, current >= openUntil {
                    // A single half-open attempt per source; a bounded lease
                    // prevents a cancelled attempt from blocking forever.
                    entry.state = .halfOpen
                    entry.openUntil = current.addingTimeInterval(cooldownSeconds)
                    entries[key] = entry
                    return true
                }
                return false
            }
        }
    }

    /// 请求成功后复位熔断器。
    public func recordSuccess(for key: String) {
        lock.withLock {
            entries[key] = Entry()
        }
    }

    /// 记录一次失败；达到阈值后进入 `open` 冷却态，并返回更新后的状态。
    @discardableResult
    public func recordFailure(for key: String, errorSummary: String? = nil, now: Date? = nil) -> State {
        let current = now ?? clock.now
        return lock.withLock {
            var entry = entries[key] ?? Entry()
            entry.consecutiveFailures += 1
            entry.lastErrorSummary = errorSummary
            if entry.state == .halfOpen || entry.consecutiveFailures >= failureThreshold {
                entry.state = .open
                entry.openUntil = current.addingTimeInterval(cooldownSeconds)
            }
            entries[key] = entry
            return entry.state
        }
    }

    /// 获取指定存储源的熔断状态快照。
    public func snapshot(for key: String) -> Snapshot {
        lock.withLock {
            let entry = entries[key] ?? Entry()
            return Snapshot(
                key: key,
                state: entry.state,
                consecutiveFailures: entry.consecutiveFailures,
                openUntil: entry.openUntil,
                lastErrorSummary: entry.lastErrorSummary
            )
        }
    }

    /// 手动复位指定存储源（例如用户重新登录后立即解除熔断）。
    public func reset(for key: String) {
        _ = lock.withLock {
            entries.removeValue(forKey: key)
        }
    }

    /// 复位全部存储源熔断器（例如网络从断开恢复为在线时立即解除冷却）。
    public func resetAll() {
        lock.withLock {
            entries.removeAll()
        }
    }

    /// 指数退避 + 抖动计算（秒），供同步队列重试调度复用。
    public static func retryDelay(attempt: Int, baseSeconds: TimeInterval = 2, maxSeconds: TimeInterval = 300) -> TimeInterval {
        let clampedAttempt = max(0, min(attempt, 10))
        let exponential = min(maxSeconds, baseSeconds * pow(2.0, Double(clampedAttempt)))
        let jitter = Double.random(in: 0.8...1.2)
        return min(maxSeconds, max(0.5, exponential * jitter))
    }
}
