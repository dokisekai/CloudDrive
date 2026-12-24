import Foundation

/// 可注入时钟抽象，便于对 TTL、熔断器冷却与指数退避做毫秒级确定性测试。
public protocol SyncClock: Sendable {
    var now: Date { get }
}

public struct SystemSyncClock: SyncClock {
    public init() {}
    public var now: Date { Date() }
}

/// 仅供测试使用的可控虚拟时钟（线程安全）。
public final class ManualSyncClock: SyncClock, @unchecked Sendable {
    private let lock = NSLock()
    private var currentDate: Date

    public init(startAt: Date = Date()) {
        self.currentDate = startAt
    }

    public var now: Date {
        lock.withLock { currentDate }
    }

    public func advance(by seconds: TimeInterval) {
        lock.withLock {
            currentDate = currentDate.addingTimeInterval(seconds)
        }
    }

    public func set(_ date: Date) {
        lock.withLock {
            currentDate = date
        }
    }
}
