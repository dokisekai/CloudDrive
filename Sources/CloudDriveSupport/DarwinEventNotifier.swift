import Foundation

/// 跨进程零载荷 Darwin 通知桥接（沙盒安全，无任何敏感 payload）。
///
/// 适用场景：`.appex` 向共享 `audit_events.db` 写入新事件后发一条轻量通知，
/// 主 App 的 `SyncActivityStore` 收到后立即增量刷新，避免高频 SQLite 轮询。
public enum DarwinEventNotifier {
    public static let auditEventName = "net.aabg.CloudDrive.auditEventRecorded"

    private final class ObserverBox {
        let handler: () -> Void
        init(_ handler: @escaping () -> Void) { self.handler = handler }
    }

    private static let lock = NSLock()
    private static var observers: [UUID: (name: String, box: ObserverBox)] = [:]

    public static func post(_ name: String) {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(name as CFString),
            nil,
            nil,
            true
        )
    }

    @discardableResult
    public static func observe(_ name: String, handler: @escaping () -> Void) -> UUID {
        let id = UUID()
        let box = ObserverBox(handler)
        let pointer = Unmanaged.passRetained(box).toOpaque()
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterAddObserver(
            center,
            pointer,
            { _, observer, _, _, _ in
                guard let observer else { return }
                let box = Unmanaged<ObserverBox>.fromOpaque(observer).takeUnretainedValue()
                box.handler()
            },
            name as CFString,
            nil,
            .deliverImmediately
        )
        lock.withLock {
            observers[id] = (name: name, box: box)
        }
        return id
    }

    public static func removeObserver(_ id: UUID) {
        guard let removed = lock.withLock({ observers.removeValue(forKey: id) }) else {
            return
        }
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        let pointer = Unmanaged.passUnretained(removed.box).toOpaque()
        CFNotificationCenterRemoveObserver(center, pointer, CFNotificationName(removed.name as CFString), nil)
        Unmanaged.passUnretained(removed.box).release()
    }
}
