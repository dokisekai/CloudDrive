import Foundation
import os

/// 基于 Apple `OSSignposter` 的关键路径性能埋点（可在 Xcode Instruments 中直接查看火焰图与耗时分布）。
public enum PerformanceSignposts {
    public static let subsystem = "net.aabg.CloudDrive"

    public static let enumeration = OSSignposter(subsystem: subsystem, category: "Enumeration")
    public static let remoteIO = OSSignposter(subsystem: subsystem, category: "RemoteIO")
    public static let crypto = OSSignposter(subsystem: subsystem, category: "Crypto")
    public static let sync = OSSignposter(subsystem: subsystem, category: "Sync")

    @inline(__always)
    public static func beginInterval(_ signposter: OSSignposter, name: StaticString) -> OSSignpostIntervalState {
        let id = signposter.makeSignpostID()
        return signposter.beginInterval(name, id: id)
    }

    @inline(__always)
    public static func endInterval(_ signposter: OSSignposter, name: StaticString, _ state: OSSignpostIntervalState) {
        signposter.endInterval(name, state)
    }
}
