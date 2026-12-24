import Foundation
import CloudDriveContracts
import CloudDriveSupport

enum WebDAVRetryPolicy {
    /// Non-transient errors that should fail fast instead of stalling callers for 7s (1s+2s+4s).
    /// Note: transient wake/offline recovery is handled at the SyncService / File Provider layer.
    static let nonRetryableURLErrorCodes: Set<URLError.Code> = [
        .cancelled,
        .cannotFindHost,
        .badURL,
        .unsupportedURL,
        .appTransportSecurityRequiresSecureConnection,
        .serverCertificateHasBadDate,
        .serverCertificateUntrusted,
        .serverCertificateHasUnknownRoot,
        .serverCertificateNotYetValid,
        .clientCertificateRejected,
        .clientCertificateRequired,
    ]

    static func isRetryable(_ error: URLError) -> Bool {
        !nonRetryableURLErrorCodes.contains(error.code)
    }

    /// DEF-188 收尾：5xx 末次诊断的错误体读取上限。错误体只进白名单分类摘要
    /// （WebDAVDiagnostics.bodySummary：empty/html/xml/json/text/binary + 长度），
    /// 键名/标签名/值/链接等原文成分绝不落日志。
    static let errorBodyDiagnosticLimit: Int64 = 4096

    /// 从已流式落盘的响应体读取有界前缀用于诊断。
    /// 返回 nil 表示「不可读取」（非文件结果、文件缺失、打开失败、读取抛错）——与
    /// 「真实空体」严格区分，调用方必须把 nil 记为 unavailable 而非 empty。
    /// 成功打开且成功执行 read 后，非抛错的 EOF（read 返回 nil 且未抛错）映射为
    /// Data()（empty 档），不得误判为 unavailable；打开或 read 抛错均返回 nil。
    static func errorBodySample(_ result: Any, limit: Int64 = errorBodyDiagnosticLimit) -> Data? {
        guard let url = result as? URL, url.isFileURL else { return nil }
        // 必须先成功打开文件：打开失败（缺失/不可读/非文件）→ nil（unavailable）。
        guard let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        // 成功打开后执行有界读取：read 抛错 → nil（unavailable，fail-safe）；
        // read 成功返回非 nil 数据 → 白名单分类档；read 成功但返回 nil（EOF，
        // 文件为空或已读到末尾）→ Data()（empty 档）。EOF 是「成功读取但无更多
        // 数据」，与「打开/读取失败」严格区分，绝不混为 unavailable。
        do {
            if let data = try handle.read(upToCount: Int(limit)) { return data }
            return Data()
        } catch {
            return nil
        }
    }

    /// - Parameters:
    ///   - sleep: 退避等待注入点（测试用）。
    ///   - describeRequest: 可选的脱敏诊断描述器。返回发起中的 request 以便日志
    ///     记录方法/host/路径形状；返回 nil 时日志形态与既有完全一致（零行为变化）。
    ///     该参数必须位于 operation 之前，以允许 `perform(describeRequest:) { ... }` 尾闭包调用。
    ///   - operation: 实际请求。
    static func perform<T>(
        sleep: (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        retryHTTPStatus: (Int) -> Bool = { [500, 502, 503, 504].contains($0) },
        describeRequest: @escaping () -> URLRequest? = { nil },
        operation: () async throws -> (T, URLResponse)
    ) async throws -> (T, URLResponse) {
        let maxRetries = 3
        var retries = 0
        var backoff: UInt64 = 1_000_000_000 // 1秒

        while true {
            let result: (T, URLResponse)
            do {
                result = try await operation()
            } catch let error as URLError {
                if error.code == .cancelled || Task.isCancelled { throw error }
                if !isRetryable(error) {
                    Logger.shared.warning(.webdav, "WebDAV: Non-retryable network error (URLError: \(error.code.rawValue)); failing fast\(diagnosticSuffix(describeRequest))")
                    throw error
                }
                if retries >= maxRetries { throw error }
                Logger.shared.warning(.webdav, "WebDAV: Network request failed (URLError: \(error.code.rawValue)), retrying \(retries + 1)/\(maxRetries)...\(diagnosticSuffix(describeRequest))")
                try await sleep(backoff)
                retries += 1
                backoff *= 2
                continue
            }

            if let httpResponse = result.1 as? HTTPURLResponse {
                let statusCode = httpResponse.statusCode
                // Leave 429 to the caller's cooldown policy; do not retry against a server throttle.
                if retryHTTPStatus(statusCode), StorageRetryAdvice.throttledResponse(httpResponse) == nil {
                    // DEF-188：5xx 是「访达读不了」的主要根因面。记录脱敏形状诊断
                    // （方法/host/路径段数/响应体形态），使日志能区分「反代直接吐 500」
                    // 与「上游驱动错误体透传」——二者处置方向完全不同。
                    // 响应体仅在 5xx 时读取且有大小上限，只进白名单分类摘要
                    // （bodySummary：固定枚举分类+长度），键名/标签名/值绝不落日志。
                    let diagnostic = serverErrorDiagnostic(
                        response: httpResponse,
                        describeRequest: describeRequest,
                        result: result.0
                    )
                    Logger.shared.warning(.webdav, "WebDAV: Server returned status \(statusCode)\(diagnostic), retrying \(retries + 1)/\(maxRetries)...")
                    if retries >= maxRetries {
                        // 末次仍 5xx：不再重试，但必须留下可定位证据——把末次尝试的
                        // 响应体白名单分类摘要与形状诊断如实记入 webdav 日志，避免
                        // 只留一个孤立的 http=500。重试/退避语义零变化（仍不重试）。
                        // 三档严格区分：unavailable=不可读取（非 URL 结果/文件缺失/
                        // 读取失败）；empty=真实空体；其余=白名单分类+长度。
                        // 不可用绝不得记为 empty，否则会把「没读到」误判为「服务端空体」。
                        if let finalBody = errorBodySample(result.0) {
                            let bodySummary = WebDAVDiagnostics.bodySummary(finalBody)
                            Logger.shared.error(.webdav, "WebDAV: Server returned status \(statusCode) after \(retries + 1) attempts; giving up \(diagnosticSuffix(describeRequest)) \(bodySummary)")
                        } else {
                            Logger.shared.error(.webdav, "WebDAV: Server returned status \(statusCode) after \(retries + 1) attempts; giving up \(diagnosticSuffix(describeRequest)) body=unavailable")
                        }
                        // 末次仍 5xx：把诊断如实上抛给审计层，避免只留一个孤立的 http=500。
                        return result
                    }
                    if let temporaryURL = result.0 as? URL, temporaryURL.isFileURL {
                        try? FileManager.default.removeItem(at: temporaryURL)
                    }
                    try await sleep(backoff)
                    retries += 1
                    backoff *= 2
                    continue
                }
            }

            return result
        }
    }

    /// 网络错误诊断后缀（无 request 描述器时退化为空串，保持既有日志形态）。
    /// URLError 路径没有 HTTP 响应，故只记方法/host/路径形状——host 对 -1003
    /// cannotFindHost 与反代指向错误的定位最为关键。
    private static func diagnosticSuffix(_ describeRequest: () -> URLRequest?) -> String {
        guard let request = describeRequest(), let url = request.url else { return "" }
        let parts = [WebDAVDiagnostics.method(request),
                     WebDAVDiagnostics.hostFingerprint(url),
                     WebDAVDiagnostics.pathShape(url.path)]
        return " [\(parts.joined(separator: " "))]"
    }

    /// 5xx 脱敏诊断串。任何提取失败都退化为空串——诊断绝不影响请求语义。
    private static func serverErrorDiagnostic<T>(
        response: HTTPURLResponse,
        describeRequest: () -> URLRequest?,
        result: T
    ) -> String {
        guard let request = describeRequest() else { return "" }
        let pathText = request.url.map { WebDAVDiagnostics.pathShape($0.path) } ?? ""
        let hostText = request.url.map { WebDAVDiagnostics.hostFingerprint($0) } ?? ""
        let methodText = WebDAVDiagnostics.method(request)
        // Content-Length 优先：流式下载体的真实内容不便回读，头部长度已足够区分空体/大页。
        let lengthHint = response.value(forHTTPHeaderField: "Content-Length")
        let serverHint = response.value(forHTTPHeaderField: "Server") ?? response.value(forHTTPHeaderField: "X-Powered-By")
        var parts = [methodText, hostText, pathText].filter { !$0.isEmpty }
        if let lengthHint, !lengthHint.isEmpty { parts.append("contentLength=\(lengthHint)") }
        if let serverHint, !serverHint.isEmpty { parts.append("server=\(serverHint)") }
        return parts.isEmpty ? "" : " [\(parts.joined(separator: " "))]"
    }
    
}
