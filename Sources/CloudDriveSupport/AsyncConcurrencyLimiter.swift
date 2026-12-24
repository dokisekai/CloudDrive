import Foundation

/// 基于 Swift `actor` 的轻量级有界并发控制器。
///
/// 用途：限制批量上传/下载/列表拉取对单一存储源的并发请求数
/// （例如百度网盘建议 3，WebDAV 建议 6），防止 429 限流风暴与 `.appex` 内存峰值过高。
public actor AsyncConcurrencyLimiter {
    /// Shared process-local lanes for user transfers over standard protocols.
    /// App and File Provider share settings but keep independent process-local actors.
    public static let storageDownloads = AsyncConcurrencyLimiter(maxConcurrent: AppSettings.defaultWebDAVDownloadConcurrency, configuredLimit: { AppSettings.readDownloadConcurrency() })
    public static let storageUploads = AsyncConcurrencyLimiter(maxConcurrent: AppSettings.defaultWebDAVUploadConcurrency, configuredLimit: { AppSettings.readUploadConcurrency() })
    // Compatibility aliases: never introduce a second independent WebDAV lane.
    public static let webdavDefault = storageDownloads
    public static let webdavUploads = storageUploads
    public static let baiduPanDefault = AsyncConcurrencyLimiter(maxConcurrent: 3)

    private let maxConcurrent: Int
    private let configuredLimit: (@Sendable () -> Int)?
    private var running: Int = 0
    private struct Waiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }
    private var waiters: [Waiter] = []

    public init(maxConcurrent: Int, configuredLimit: (@Sendable () -> Int)? = nil) {
        self.maxConcurrent = max(1, maxConcurrent)
        self.configuredLimit = configuredLimit
    }

    public func withPermit<T: Sendable>(_ operation: @Sendable () async throws -> T) async throws -> T {
        try await acquire()
        defer { release() }
        // Cancellation can race the release that granted this permit. Never
        // start a cancelled network request; return its permit to the next waiter.
        try Task.checkCancellation()
        return try await operation()
    }

    private var currentLimit: Int { max(1, configuredLimit?() ?? maxConcurrent) }

    private func acquire() async throws {
        try Task.checkCancellation()
        if waiters.isEmpty && running < currentLimit {
            running += 1
            return
        }
        let id = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                // If cancellation occurred before registering, the handler may
                // have already looked for this ID. Do not leave a stale waiter.
                guard !Task.isCancelled else {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                waiters.append(Waiter(id: id, continuation: continuation))
                drainWaiters()
            }
        } onCancel: {
            Task { await self.cancelWaiter(id) }
        }
    }

    private func cancelWaiter(_ id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        waiters.remove(at: index).continuation.resume(throwing: CancellationError())
        drainWaiters()
    }

    private func release() {
        running = max(0, running - 1)
        drainWaiters()
    }

    private func drainWaiters() {
        // Honor decreased limits without interrupting in-flight transfers.
        // A newly increased limit frees existing FIFO waiters first.
        let limit=currentLimit
        while running < limit && !waiters.isEmpty {
            running += 1
            waiters.removeFirst().continuation.resume()
        }
    }
}
