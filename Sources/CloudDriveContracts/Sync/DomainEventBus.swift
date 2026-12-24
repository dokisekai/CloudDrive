import Foundation

/// 跨模块轻量领域事件（仅用于最终一致性的副作用解耦，如缩略图失效、缓存驱逐、UI 刷新）。
///
/// 红线：主状态变更（WAL / Tombstone / 条件写 / 密钥解锁）绝不依赖本总线；
/// 所有消费者必须幂等、可重试，且消费失败不得阻塞主文件事务。
public enum DomainEvent: Sendable, Equatable {
    case itemChanged(vaultId: String, fileId: String, parentId: String?, oldParentId: String?)
    case itemDeleted(vaultId: String, fileId: String, parentId: String?)
    case itemEvicted(vaultId: String?, fileId: String?)
    case ignoreRulesChanged(vaultId: String?, scope: String)
}

/// 进程内轻量发布/订阅事件总线（零外部依赖，线程安全）。
public final class DomainEventBus: @unchecked Sendable {
    public typealias Handler = @Sendable (DomainEvent) -> Void

    public static let shared = DomainEventBus()

    private let lock = NSLock()
    private var subscribers: [UUID: Handler] = [:]

    public init() {}

    @discardableResult
    public func subscribe(_ handler: @escaping Handler) -> UUID {
        let token = UUID()
        lock.lock()
        subscribers[token] = handler
        lock.unlock()
        return token
    }

    public func unsubscribe(_ token: UUID) {
        lock.lock()
        subscribers.removeValue(forKey: token)
        lock.unlock()
    }

    /// 异步非阻塞分发事件给当前全部订阅者。
    public func publish(_ event: DomainEvent) {
        lock.lock()
        let handlers = Array(subscribers.values)
        lock.unlock()
        guard !handlers.isEmpty else { return }
        for handler in handlers {
            handler(event)
        }
    }
}
