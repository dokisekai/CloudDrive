import Foundation
import Network

/// 基于 Apple `Network.framework` (`NWPathMonitor`) 的轻量级网络状态监听。
///
/// 用途：断网时供同步调度器立即暂停远端重试，网络恢复时回调通知以便立即重放与熔断器复位。
public final class NetworkReachabilityMonitor {
    public struct Status: Sendable, Equatable {
        public let isOnline: Bool
        public let isExpensive: Bool
        public let isConstrained: Bool

        public static let unknown = Status(isOnline: true, isExpensive: false, isConstrained: false)
    }

    public static let shared = NetworkReachabilityMonitor()

    private let monitor = NWPathMonitor()
    private let queue = DispatchQueue(label: "net.aabg.CloudDrive.networkReachability", qos: .utility)
    private let lock = NSLock()
    private var isStarted = false
    private var currentStatus: Status = .unknown
    private var observers: [UUID: (Status, Status) -> Void] = [:]

    private init() {}

    public var status: Status {
        lock.withLock { currentStatus }
    }

    public var isOnline: Bool {
        status.isOnline
    }

    public func start() {
        let shouldStart = lock.withLock { () -> Bool in
            guard !isStarted else { return false }
            isStarted = true
            return true
        }
        guard shouldStart else { return }

        monitor.pathUpdateHandler = { [weak self] path in
            guard let self else { return }
            let next = Status(
                isOnline: path.status == .satisfied,
                isExpensive: path.isExpensive,
                isConstrained: path.isConstrained
            )
            let callbacks: [(Status, [(Status, Status) -> Void])] = [self.lock.withLock {
                let prev = self.currentStatus
                self.currentStatus = next
                return (prev, Array(self.observers.values))
            }]
            for (prev, handlers) in callbacks where prev != next {
                for handler in handlers {
                    handler(prev, next)
                }
            }
        }
        monitor.start(queue: queue)
    }

    @discardableResult
    public func subscribe(_ handler: @escaping (_ previous: Status, _ current: Status) -> Void) -> UUID {
        let id = UUID()
        lock.withLock {
            observers[id] = handler
        }
        start()
        return id
    }

    public func unsubscribe(_ id: UUID) {
        _ = lock.withLock {
            observers.removeValue(forKey: id)
        }
    }
}
