import Foundation
#if os(macOS)
import MetricKit

/// 离线本地诊断收集器（基于 Apple `MetricKit`），不向任何外部服务器上报数据。
/// 仅将卡顿、异常退出、峰值内存摘要记录到系统日志 `.system`，便于排查稳定性问题。
public final class MetricDiagnosticsMonitor: NSObject, MXMetricManagerSubscriber {
    public static let shared = MetricDiagnosticsMonitor()

    private let lock = NSLock()
    private var isStarted = false

    private override init() {
        super.init()
    }

    public func start() {
        let shouldRegister = lock.withLock { () -> Bool in
            guard !isStarted else { return false }
            isStarted = true
            return true
        }
        guard shouldRegister else { return }
        MXMetricManager.shared.add(self)
    }

    public func didReceive(_ payloads: [MXMetricPayload]) {
        for payload in payloads {
            let begin = payload.timeStampBegin
            let end = payload.timeStampEnd
            let peakMemory = payload.memoryMetrics?.peakMemoryUsage.converted(to: .megabytes).value
            let memText = peakMemory.map { String(format: "%.1fMB", $0) } ?? "-"
            logInfo(.system, "📊 [MetricKit] Metrics window \(begin)..\(end) peakMemory=\(memText)")
        }
    }

    public func didReceive(_ payloads: [MXDiagnosticPayload]) {
        for payload in payloads {
            let crashCount = payload.crashDiagnostics?.count ?? 0
            let hangCount = payload.hangDiagnostics?.count ?? 0
            let cpuCount = payload.cpuExceptionDiagnostics?.count ?? 0
            let diskCount = payload.diskWriteExceptionDiagnostics?.count ?? 0
            logWarning(
                .system,
                "⚠️ [MetricKit] Diagnostics received: crashes=\(crashCount) hangs=\(hangCount) cpuExceptions=\(cpuCount) diskExceptions=\(diskCount)"
            )
        }
    }
}
#endif
