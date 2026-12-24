import Foundation

/// DAV methods and Authorization must not be rewritten or forwarded by redirects.
final class WebDAVTransferDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let progress: (Double) -> Void
    private let maximumBytes: Int64?
    init(progress: @escaping (Double) -> Void = { _ in }, maximumBytes: Int64? = nil) {
        self.progress = progress
        self.maximumBytes = maximumBytes
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Self.redirectedRequest(task: task, request: request))
    }

    static func redirectedRequest(task: URLSessionTask, request: URLRequest) -> URLRequest? {
        // Only idempotent read methods may redirect; never forward credentials
        // to a cross-origin signed CDN URL or downgrade HTTPS.
        guard let original = task.originalRequest,
              let method = original.httpMethod?.uppercased(),
              ["GET", "HEAD", "PROPFIND"].contains(method),
              let old = original.url, let new = request.url,
              let oldScheme = old.scheme?.lowercased(), let newScheme = new.scheme?.lowercased(),
              ["http", "https"].contains(newScheme), !(oldScheme == "https" && newScheme != "https"),
              new.user == nil, new.password == nil else { return nil }
        let sameOrigin = oldScheme == newScheme && old.host?.lowercased() == new.host?.lowercased() &&
            (old.port ?? (oldScheme == "https" ? 443 : 80)) == (new.port ?? (newScheme == "https" ? 443 : 80))
        guard request.httpMethod?.uppercased() == method, sameOrigin || method == "GET" else { return nil }
        var redirected = request
        if !sameOrigin { redirected.setValue(nil, forHTTPHeaderField: "Authorization") }
        return redirected
    }
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {}
    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64, totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        if let maximumBytes, totalBytesWritten > maximumBytes || totalBytesExpectedToWrite > maximumBytes {
            downloadTask.cancel()
            return
        }
        if totalBytesExpectedToWrite > 0 { progress(min(1, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))) }
    }
    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if totalBytesExpectedToSend > 0 { progress(min(1, Double(totalBytesSent) / Double(totalBytesExpectedToSend))) }
    }
}


/// The async URLSession.download(for:delegate:) adapter does not call
/// URLSessionDownloadDelegate.didWriteData on the tested macOS runtime.
/// Explicit delegate-driven tasks preserve real streaming progress, limits
/// and per-task cancellation, without growing an in-memory response buffer.
final class WebDAVDownloadCoordinator: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let allowsRedirects: Bool
    init(allowsRedirects: Bool = true) { self.allowsRedirects = allowsRedirects }
    private let lock = NSLock()
    private var states: [Int: State] = [:]

    private final class Handle: @unchecked Sendable {
        private let lock = NSLock()
        private var task: URLSessionTask?
        private var cancelled = false
        var isCancelled: Bool { lock.withLock { cancelled } }
        func bind(_ task: URLSessionTask) {
            let cancel = lock.withLock { self.task = task; return cancelled }
            if cancel { task.cancel() }
        }
        func cancel() {
            let task = lock.withLock { cancelled = true; return self.task }
            task?.cancel()
        }
    }

    private final class State {
        let continuation: CheckedContinuation<(URL, URLResponse), Error>
        let progress: (Double) -> Void
        let maximumBytes: Int64?
        let handle: Handle
        var file: URL?
        var failure: Error?
        var exceededLimit = false
        init(_ continuation: CheckedContinuation<(URL, URLResponse), Error>, progress: @escaping (Double) -> Void,
             maximumBytes: Int64?, handle: Handle) {
            self.continuation = continuation
            self.progress = progress
            self.maximumBytes = maximumBytes
            self.handle = handle
        }
    }

    func download(session: URLSession, request: URLRequest, maximumBytes: Int64? = nil,
                  progress: @escaping (Double) -> Void = { _ in }) async throws -> (URL, URLResponse) {
        let handle = Handle()
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let task = session.downloadTask(with: request)
                lock.withLock {
                    states[task.taskIdentifier] = State(continuation, progress: progress,
                        maximumBytes: maximumBytes, handle: handle)
                }
                handle.bind(task)
                task.resume()
            }
        }, onCancel: { handle.cancel() })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(allowsRedirects ? WebDAVTransferDelegate.redirectedRequest(task: task, request: request) : nil)
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didWriteData bytesWritten: Int64,
                    totalBytesWritten: Int64, totalBytesExpectedToWrite: Int64) {
        let callback: ((Double) -> Void)? = lock.withLock {
            guard let state = states[downloadTask.taskIdentifier], !state.handle.isCancelled,
                  state.failure == nil else { return nil }
            if let limit = state.maximumBytes, totalBytesWritten > limit || totalBytesExpectedToWrite > limit {
                // Preserve the caller's existing limit-error mapping while
                // distinguishing it from explicit Swift task cancellation.
                state.exceededLimit = true
                state.failure = URLError(.cancelled)
                return nil
            }
            // A 4xx/5xx error response is not successful file progress.
            guard let status = (downloadTask.response as? HTTPURLResponse)?.statusCode,
                  (200...299).contains(status), totalBytesExpectedToWrite > 0 else { return nil }
            return state.progress
        }
        if lock.withLock({ states[downloadTask.taskIdentifier]?.failure != nil }) {
            downloadTask.cancel()
            return
        }
        if let callback {
            // Completion is emitted by the verified transfer caller only.
            callback(min(0.999, max(0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite))))
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        guard let state = lock.withLock({ states[downloadTask.taskIdentifier] }) else { return }
        guard !state.handle.isCancelled, state.failure == nil else { return }
        // The OS temporary URL is only valid during this callback. Hand ownership
        // to the caller through a new private temporary URL, including on retries.
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("webdav-download-" + UUID().uuidString)
        do {
            let size = try location.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
            if let limit = state.maximumBytes, size < 0 || Int64(size) > limit {
                lock.withLock { state.exceededLimit = true; state.failure = URLError(.cancelled) }
                return
            }
            try FileManager.default.moveItem(at: location, to: file)
            lock.withLock { state.file = file }
        } catch {
            try? FileManager.default.removeItem(at: file)
            lock.withLock { state.failure = error }
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let state = lock.withLock({ states.removeValue(forKey: task.taskIdentifier) }) else { return }
        // A large error body must not hide an already-known 412/429/5xx.
        // A 200 to a bounded Range likewise proves the server ignored Range.
        // Return the status without its body; a malformed oversized 206 still fails.
        if !state.handle.isCancelled, state.exceededLimit,
           let response = task.response as? HTTPURLResponse,
           (400...599).contains(response.statusCode) ||
             (response.statusCode == 200 && task.originalRequest?.value(forHTTPHeaderField: "Range") != nil) {
            if let file = state.file { try? FileManager.default.removeItem(at: file) }
            let empty = FileManager.default.temporaryDirectory.appendingPathComponent("webdav-error-" + UUID().uuidString)
            do {
                try Data().write(to: empty, options: .withoutOverwriting)
                state.continuation.resume(returning: (empty, response))
            } catch {
                state.continuation.resume(throwing: state.failure ?? error)
            }
            return
        }
        if state.handle.isCancelled || state.failure != nil || error != nil || state.file == nil || task.response == nil {
            if let file = state.file { try? FileManager.default.removeItem(at: file) }
            if state.handle.isCancelled { state.continuation.resume(throwing: CancellationError()) }
            else { state.continuation.resume(throwing: state.failure ?? error ?? URLError(.badServerResponse)) }
        } else if let file = state.file, let response = task.response {
            state.continuation.resume(returning: (file, response))
        }
    }
}
