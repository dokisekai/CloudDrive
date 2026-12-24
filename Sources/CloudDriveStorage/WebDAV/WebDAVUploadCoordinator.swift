import Foundation
import CloudDriveContracts

/// Uploads file bytes without retaining the server's response body in memory.
/// One coordinator serves a persistent session, preserving connection reuse.
final class WebDAVUploadCoordinator: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private static let responseLimit: Int64 = 1024 * 1024
    private let lock = NSLock()
    private var states: [Int: State] = [:]
    private var responseObserverForTesting: ((HTTPURLResponse) -> Void)?

    /// An internal regression hook observes the exact delegate receipt boundary.
    /// Tests must not assume URLProtocol delivery has reached URLSession.
    func setResponseObserverForTesting(_ observer: ((HTTPURLResponse) -> Void)?) {
        lock.withLock { responseObserverForTesting = observer }
    }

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
        let continuation: CheckedContinuation<HTTPURLResponse, Error>
        let progress: (Double) -> Void
        let handle: Handle
        var responseBytes: Int64 = 0
        var failure: Error?
        var definitiveRejection: HTTPURLResponse?
        init(continuation: CheckedContinuation<HTTPURLResponse, Error>, progress: @escaping (Double) -> Void, handle: Handle) {
            self.continuation = continuation
            self.progress = progress
            self.handle = handle
        }
    }

    func upload(session: URLSession, request: URLRequest, source: URL, progress: @escaping (Double) -> Void) async throws -> HTTPURLResponse {
        let handle = Handle()
        return try await withTaskCancellationHandler(operation: {
            try Task.checkCancellation()
            return try await withCheckedThrowingContinuation { continuation in
                let task = session.uploadTask(with: request, fromFile: source)
                lock.withLock { states[task.taskIdentifier] = State(continuation: continuation, progress: progress, handle: handle) }
                handle.bind(task)
                task.resume()
            }
        }, onCancel: { handle.cancel() })
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive response: URLResponse, completionHandler: @escaping (URLSession.ResponseDisposition) -> Void) {
        let excessive = response.expectedContentLength > Self.responseLimit
        let http = response as? HTTPURLResponse
        let observer = lock.withLock { () -> ((HTTPURLResponse) -> Void)? in
            guard let state = states[dataTask.taskIdentifier] else { return nil }
            // Retain a definitive rejection at the actual delegate boundary:
            // URLSession can clear task.response during cancellation later.
            if let http, (400...499).contains(http.statusCode) { state.definitiveRejection = http }
            if excessive {
                state.failure = StorageError.serverError(statusCode: 502, message: "WebDAV PUT response exceeded its size limit")
            }
            return responseObserverForTesting
        }
        completionHandler(excessive ? .cancel : .allow)
        if let http { observer?(http) }
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        let excessive = lock.withLock {
            guard let state = states[dataTask.taskIdentifier] else { return false }
            // Check before adding to avoid integer overflow on hostile streams.
            if Int64(data.count) > Self.responseLimit - state.responseBytes {
                state.failure = StorageError.serverError(statusCode: 502, message: "WebDAV PUT response exceeded its size limit")
                return true
            }
            state.responseBytes += Int64(data.count)
            return false
        }
        // Response bytes are discarded, including bodies with no Content-Length.
        if excessive { dataTask.cancel() }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64, totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        guard totalBytesExpectedToSend > 0 else { return }
        let progress = lock.withLock { states[task.taskIdentifier]?.progress }
        // Sending the body is not a commit receipt. Drivers report 100% only on accepted success.
        progress?(min(0.99, max(0, Double(totalBytesSent) / Double(totalBytesExpectedToSend))))
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let state = lock.withLock({ states.removeValue(forKey: task.taskIdentifier) }) else { return }
        // URLSession may report cancellation together with an already received
        // definitive response. Preserve a 4xx (especially 412) for conflict/auth
        // classification; successful responses still pass through cancellation
        // checks in the upload caller and therefore remain proof-required.
        if let response = state.definitiveRejection {
            state.continuation.resume(returning: response)
        } else if let response = task.response as? HTTPURLResponse, (400...499).contains(response.statusCode) {
            state.continuation.resume(returning: response)
        }
        else if state.handle.isCancelled { state.continuation.resume(throwing: CancellationError()) }
        else if let failure = state.failure { state.continuation.resume(throwing: failure) }
        else if let error { state.continuation.resume(throwing: error) }
        else if let response = task.response as? HTTPURLResponse { state.continuation.resume(returning: response) }
        else { state.continuation.resume(throwing: WebDAVError.invalidResponse) }
    }
}
