import Foundation
@testable import CloudDriveStorage
import CloudDriveContracts

private enum DAVBoundaryFailure: Error { case assertion(String) }
private final class ProgressSamples: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [(Double, Date)] = []
    func record(_ value: Double) { lock.withLock { values.append((value, Date())) } }
    func snapshot() -> [(Double, Date)] { lock.withLock { values } }
}

private final class DAVBoundaryProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, [String: String], Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        do {
            let (status, headers, bytes) = try Self.handler!(request)
            let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: "HTTP/1.1", headerFields: headers)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: bytes)
            client?.urlProtocolDidFinishLoading(self)
        } catch { client?.urlProtocol(self, didFailWithError: error) }
    }
    override func stopLoading() {}
}
func runWebDAVBoundaryRegressionTests() async throws {
    func require(_ value: Bool, _ message: String) throws { if !value { throw DAVBoundaryFailure.assertion(message) } }
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [DAVBoundaryProtocol.self]
    let session = URLSession(configuration: config)
    defer { session.invalidateAndCancel(); DAVBoundaryProtocol.handler = nil }
    let client = WebDAVClient(baseURL: URL(string: "https://fixture.invalid/root/dav")!, username: "fixture", password: "fixture", session: session)
    let local = FileManager.default.temporaryDirectory.appendingPathComponent("boundary-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: local) }
    try Data("existing bytes".utf8).write(to: local)
    DAVBoundaryProtocol.handler = { _ in (206, ["Content-Range": "bytes 0-1/10"], Data("xx".utf8)) }
    var rejected = false
    do { try await client.downloadFile(path: "/a", to: local) { _ in } } catch { rejected = true }
    try require(rejected && (try Data(contentsOf: local)) == Data("existing bytes".utf8), "A partial HTTP response must not replace a complete local file")
    rejected = false
    do { _ = try await client.downloadRange(path: "/a", range: 0...3) } catch { rejected = true }
    try require(rejected, "Short non-EOF Content-Range must not be accepted as a complete selection")
    DAVBoundaryProtocol.handler = { _ in (200, ["ETag": "\"different\""], Data("other".utf8)) }
    rejected = false
    do { _ = try await client.downloadFile(path: "/a", to: local, expectedETag: "\"requested\"") { _ in } } catch { rejected = true }
    try require(rejected && (try Data(contentsOf: local)) == Data("existing bytes".utf8), "A server ignoring If-Match must not publish the wrong revision")
    DAVBoundaryProtocol.handler = { _ in (200, [:], Data(repeating: 1, count: 4096)) }
    rejected = false
    do { _ = try await client.downloadFile(path: "/a", to: local, expectedETag: nil, maximumBytes: 16) { _ in } } catch { rejected = true }
    try require(rejected, "Verification downloads must enforce their payload limit")
    // Exercise the production GET entry points with a local URLProtocol fixture.
    let expected = "\"requested\""
    for (conditional, finalStatus, tag, succeeds, requestCount): (Int, Int, String?, Bool, Int) in [
        (500, 200, expected, true, 2),
        (500, 200, nil, false, 2),
        (500, 200, "W/" + expected, false, 2),
        (500, 200, "\"other\"", false, 2),
        (500, 500, nil, false, 2),
        (412, 200, expected, false, 1)
    ] {
        let existing = Data("keep".utf8)
        let received = Data("replacement".utf8)
        try existing.write(to: local)
        var conditions: [String?] = []
        DAVBoundaryProtocol.handler = { request in
            try require(request.httpMethod == "GET", "Fallback may only use GET")
            conditions.append(request.value(forHTTPHeaderField: "If-Match"))
            if conditions.count == 1 { return (conditional, [:], Data()) }
            return (finalStatus, tag.map { ["ETag": $0] } ?? [:], received)
        }
        var success = false
        do {
            let revision = try await client.downloadFile(path: "/a", to: local, expectedETag: expected) { _ in }
            success = revision == expected
        } catch {}
        try require(success == succeeds && conditions.count == requestCount && conditions.first == .some(expected),
                    "Unexpected status/ETag fallback result: \(conditional) / \(finalStatus) / \(tag ?? "missing")")
        if requestCount == 2 { try require(conditions[1] == nil, "Fallback GET must drop If-Match only once") }
        try require(try Data(contentsOf: local) == (succeeds ? received : existing), "Only verified bytes may replace a local file")
    }
    var ranges: [String?] = []
    DAVBoundaryProtocol.handler = { request in
        ranges.append(request.value(forHTTPHeaderField: "If-Match"))
        return (412, [:], Data())
    }
    do {
        _ = try await client.downloadRange(path: "/a", range: 0...3, expectedETag: expected)
        throw DAVBoundaryFailure.assertion("Range 412 must propagate")
    } catch WebDAVError.serverError(412) {}
    try require(ranges == [expected], "Range reads must not drop If-Match or become full downloads")
    if let port = ProcessInfo.processInfo.environment["CLOUDDRIVE_WEBDAV_LOOPBACK_PORT"].flatMap(UInt16.init),
       port > 0 {
        let base = URL(string: "http://127.0.0.1:\(port)/dav")!
        let wireSession = URLSession(configuration: .ephemeral)
        defer { wireSession.invalidateAndCancel() }
        let wire = WebDAVClient(baseURL: base, username: "fixture", password: "fixture", session: wireSession)
        for (name, succeeds) in [("match", true), ("conflict", false), ("mismatch", false)] {
            let original = Data("existing bytes".utf8)
            try original.write(to: local)
            var success = false
            do {
                let etag = try await wire.downloadFile(path: "/" + name, to: local, expectedETag: expected) { _ in }
                success = etag == expected
            } catch WebDAVError.serverError(412) where name == "conflict" {
                // Propagate the server's original precondition failure.
            } catch let error as StorageError where name == "mismatch" && error.isPreconditionFailure {
                // Do not publish bytes without a matching revision.
            }
            try require(success == succeeds, "Unexpected loopback result for " + name)
            try require(try Data(contentsOf: local) == (succeeds ? Data("verified bytes".utf8) : original),
                        "Interrupted loopback download must preserve the local target")
        }
        // Independently recorded wire requests must transfer just the selected
        // bytes (not a complete 9 MiB file), and must preserve the validator on retry.
        for (endpoint, lower, upper): (String, Int64, Int64) in [
            ("range-good", 0, 4095), ("range-good", 4194304, 4198399),
            ("range-good", 9437184, 9437196), ("range-retry", 65536, 69631)
        ] {
            let bytes = try await wire.downloadRange(path: "/" + endpoint, range: lower...upper, expectedETag: expected)
            try require(bytes == Data((lower...upper).map { UInt8($0 % 251) }), "Wire range bytes mismatch")
        }
        for (endpoint, tag) in [("range-changed", expected), ("range-short", expected),
                                ("range-ignored", expected), ("range-good", "\"stale\"")] {
            var failed = false
            do { _ = try await wire.downloadRange(path: "/" + endpoint, range: 0...4095, expectedETag: tag) }
            catch { failed = true }
            try require(failed, "Invalid/stale wire range must be rejected: " + endpoint)
        }
        // The error response body can exceed a tiny requested range. A known
        // HTTP 412 must remain a version rejection instead of a size error.
        do {
            _ = try await wire.downloadRange(path: "/range-stale-body", range: 0...0, expectedETag: "\"stale\"")
            throw DAVBoundaryFailure.assertion("Oversized 412 body must remain a stale-version rejection")
        } catch WebDAVError.serverError(412) {}
        // Real TCP streaming, not a mock callback sequence. Both conditional
        // and ordinary reads must deliver intermediate byte-based fractions.
        for (endpoint, tag): (String, String?) in [("progress-conditional", expected), ("progress-plain", nil)] {
            let samples = ProgressSamples()
            let start = Date()
            let result = try await wire.downloadFile(path: "/" + endpoint, to: local, expectedETag: tag) { value in
                samples.record(value)
            }
            let values = samples.snapshot()
            let intermediates = values.filter { $0.0 > 0 && $0.0 < 1 }
            try require(result == expected && (try Data(contentsOf: local)).count == 2 * 1024 * 1024,
                        "Slow download must publish exact verified length")
            try require(intermediates.count >= 3 && intermediates.allSatisfy { $0.1 < Date() },
                        "Slow real download must report multiple intermediate values, got \(values.map { $0.0 })")
            try require(zip(values, values.dropFirst()).allSatisfy { $0.0.0 <= $0.1.0 }
                        && values.last?.0 == 1 && intermediates.first!.1.timeIntervalSince(start) < 1.2,
                        "Byte progress must be nondecreasing and start before download completes")
            print("✅ Real streaming progress \(endpoint): \(intermediates.count) intermediate callbacks, first after \(intermediates.first!.1.timeIntervalSince(start))s")
        }
        let unknown = ProgressSamples()
        _ = try await wire.downloadFile(path: "/progress-unknown", to: local, expectedETag: expected) { unknown.record($0) }
        try require(unknown.snapshot().allSatisfy { $0.0 == 1 }, "Unknown response length must not fabricate percentage")
        let protected = Data("leave original intact".utf8)
        try protected.write(to: local)
        let cancellationSamples = ProgressSamples()
        let task = Task {
            try await wire.downloadFile(path: "/progress-cancel", to: local, expectedETag: expected) { cancellationSamples.record($0) }
        }
        try await Task.sleep(nanoseconds: 350_000_000)
        task.cancel()
        var cancelled = false
        do { _ = try await task.value } catch { cancelled = true }
        try require(cancelled && (try Data(contentsOf: local)) == protected && !cancellationSamples.snapshot().contains { $0.0 >= 1 },
                    "Cancelling a real stream must preserve existing file and never report success")
        print("✅ Slow streaming cancellation preserved original bytes; unknown-length progress remained honest")
        print("✅ TCP loopback WebDAV conditional/fallback bytes verified")
    }
    let entityXML = "<?xml version=\"1.0\" encoding=\"UTF-32\"?><!DOCTYPE D:multistatus [<!ENTITY x \"expanded\">]><D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>/root/dav/a</D:href><D:propstat><D:prop><D:displayname>&x;</D:displayname></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>"
    DAVBoundaryProtocol.handler = { _ in (207, [:], entityXML.data(using: .utf32BigEndian)!) }
    rejected = false
    do { _ = try await client.listDirectory(path: "/") } catch { rejected = true }
    try require(rejected, "UTF-32 DTD/entity declarations must be rejected before expansion")
    for fakeMutation in ["<multistatus><response><status>HTTP/1.1 200 OK</status></response></multistatus>", "<D:multistatus xmlns:D=\"DAV:\"><D:status>HTTP/1.1 200 OK</D:status></D:multistatus>"] {
        DAVBoundaryProtocol.handler = { _ in (207, [:], Data(fakeMutation.utf8)) }
        rejected = false
        do { try await client.delete(path: "/a", expectedETag: "\"baseline\"") } catch { rejected = true }
        try require(rejected, "Mutation acknowledgements must have DAV response structure")
    }
    var created: [String] = []
    DAVBoundaryProtocol.handler = { request in
        try require(request.httpMethod == "MKCOL", "Unexpected recursive mkdir request")
        created.append(request.url!.path)
        return (201, [:], Data())
    }
    try await client.createDirectory(path: "/child/grand")
    try require(created == ["/root/dav/child", "/root/dav/child/grand"], "Recursive mkdir must not recreate configured root prefixes as child folders")
    try require(client.buildURL(for: "/root/dav").path == "/root/dav/root/dav", "A child matching the collection prefix must not alias root")
    created = []
    do { try await client.delete(path: "/"); throw NSError(domain: "audit", code: 1) }
    catch WebDAVError.invalidPath {}
    try require(created.isEmpty, "Root delete must stop before network request")
    rejected = false
    do { try await client.createDirectory(path: "/valid/../outside") } catch { rejected = true }
    try require(rejected && created.isEmpty, "Validate the complete mkdir path before making any remote changes")
    DAVBoundaryProtocol.handler = { request in
        if request.httpMethod == "MKCOL" { return (405, [:], Data()) }
        let xml = "<D:multistatus xmlns:D=\"DAV:\"><D:response><D:href>/root/dav/file</D:href><D:propstat><D:prop><D:resourcetype/></D:prop><D:status>HTTP/1.1 200 OK</D:status></D:propstat></D:response></D:multistatus>"
        return (207, [:], Data(xml.utf8))
    }
    rejected = false
    do { try await client.createDirectory(path: "/file") } catch { rejected = true }
    try require(rejected, "MKCOL 405 must not label an existing file as a directory")
    let invalidRoot = WebDAVClient(baseURL: URL(string: "https://fixture.invalid/dav/%2e%2e/private")!, username: "fixture", password: "fixture", session: session)
    rejected = false
    do { _ = try invalidRoot.buildURL(for: "/a") } catch { rejected = true }
    try require(rejected, "Configured root must reject encoded traversal components")
    for advertisedLength in [true, false] {
        DAVBoundaryProtocol.handler = { request in
            if request.httpMethod == "PUT" {
                try require(request.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Basic ") == true, "Streamed upload must retain authentication")
                let headers = advertisedLength ? ["Content-Length": String(2 * 1024 * 1024)] : [:]
                return (201, headers, Data(repeating: 7, count: 2 * 1024 * 1024))
            }
            return (403, [:], Data()) // Prevent content proof from hiding a rejected response.
        }
        rejected = false
        do { _ = try await client.uploadFile(localURL: local, to: "/a", mode: .createIfAbsent) { _ in } }
        catch let error as StorageUploadAttemptError {
            // The attempt boundary may wrap a definite local/response failure; the
            // underlying status is still authoritative here.
            if let storage = error.underlying as? StorageError,
               case .serverError(let status, _) = storage { rejected = status == 502 }
        }
        catch let error as StorageError {
            if case .serverError(let status, _) = error { rejected = status == 502 }
        }
        try require(rejected, "PUT responses must be bounded with and without Content-Length")
    }
    let cancelledUpload = Task {
        try await client.uploadFile(localURL: local, to: "/a", mode: .createIfAbsent) { _ in }
    }
    cancelledUpload.cancel()
    var cancelled = false
    do { _ = try await cancelledUpload.value }
    catch is CancellationError { cancelled = true }
    catch let error as StorageUploadAttemptError where error.underlying is CancellationError { cancelled = true }
    try require(cancelled, "Upload cancellation must propagate and must not trigger commit proof")
    try require(!WebDAVRetryPolicy.isRetryable(URLError(.cannotFindHost)),
                "DNS cannotFindHost (-1003) must fail fast without retrying")
    try require(!WebDAVRetryPolicy.isRetryable(URLError(.serverCertificateUntrusted)),
                "Untrusted TLS certificate must fail fast without retrying")
    try require(WebDAVRetryPolicy.isRetryable(URLError(.timedOut)),
                "Transient timeout should remain retryable")
    var dnsAttempts = 0
    var dnsSleeps: [UInt64] = []
    var dnsFailedFast = false
    do {
        _ = try await WebDAVRetryPolicy.perform(
            sleep: { dnsSleeps.append($0) },
            operation: { () async throws -> (Data, URLResponse) in
                dnsAttempts += 1
                throw URLError(.cannotFindHost)
            }
        )
    } catch let error as URLError where error.code == .cannotFindHost {
        dnsFailedFast = true
    }
    try require(dnsFailedFast && dnsAttempts == 1 && dnsSleeps.isEmpty,
                "cannotFindHost must fail after 1 attempt with zero retry sleeps")
    var timeoutAttempts = 0
    var timeoutSleeps: [UInt64] = []
    var timeoutExhausted = false
    do {
        _ = try await WebDAVRetryPolicy.perform(
            sleep: { timeoutSleeps.append($0) },
            operation: { () async throws -> (Data, URLResponse) in
                timeoutAttempts += 1
                throw URLError(.timedOut)
            }
        )
    } catch let error as URLError where error.code == .timedOut {
        timeoutExhausted = true
    }
    try require(timeoutExhausted && timeoutAttempts == 4 && timeoutSleeps == [1_000_000_000, 2_000_000_000, 4_000_000_000],
                "timedOut must retry 3 times with 1s/2s/4s backoff")
    var throttledAttempts = 0
    var throttledSleeps: [UInt64] = []
    let (_, throttleResponse) = try await WebDAVRetryPolicy.perform(
        sleep: { throttledSleeps.append($0) },
        operation: { () async throws -> (Data, URLResponse) in
            throttledAttempts += 1
            return (Data(), HTTPURLResponse(url: URL(string: "https://dav.example.invalid/")!, statusCode: 429, httpVersion: nil,
                                            headerFields: ["Retry-After": "90"])!)
        }
    )
    try require((throttleResponse as? HTTPURLResponse)?.statusCode == 429
                && throttledAttempts == 1 && throttledSleeps.isEmpty,
                "WebDAV HTTP 429 must propagate after one request without automatic retry")

    // ────────────────────────────────────────────────────────────────
    // DEF-188：WebDAV 5xx 脱敏诊断（describeRequest 注入 + 形状提取 + 隐私零泄露）
    // 断言对象=生产源码 WebDAVDiagnostics 的真实行为，不读任何文档。
    // ────────────────────────────────────────────────────────────────
    do {
        // 1) pathShape：只记段数与段长，绝不回显段内容（密文文件名不得进日志）。
        let secretPath = "/demo/d/EV/ZZZZZZZZZZZZZZZZZZ/qqqqqqqqqqqqqqqqqqqq.c9r"
        let shape = WebDAVDiagnostics.pathShape(secretPath)
        try require(shape == "segments=5 lens=[4,1,2,18,24]",
                    "pathShape 只记形状（实得 \(shape)）")
        try require(!shape.contains("ZZZZ") && !shape.contains("qqqq"),
                    "pathShape 零明文泄露（输出不得含原路径字符）")
        try require(WebDAVDiagnostics.pathShape("") == "segments=0"
                    && WebDAVDiagnostics.pathShape("/") == "segments=0",
                    "pathShape 空路径/根路径退化为 segments=0")
        // 超深路径截断保护：>6 段只记前 6 + 余量计数，防日志膨胀。
        let deep = "/" + Array(repeating: "a", count: 9).joined(separator: "/")
        try require(WebDAVDiagnostics.pathShape(deep).contains("+3"),
                    "pathShape 超 6 段记余量计数（实得 \(WebDAVDiagnostics.pathShape(deep))）")

        // 2) hostFingerprint：只取 host/port，绝不含 userinfo 凭据或 path。
        let credURL = URL(string: "https://user:pw@alist.example.invalid:5244/dav/x.c9r")!
        let hostFP = WebDAVDiagnostics.hostFingerprint(credURL)
        try require(hostFP == "host=alist.example.invalid:5244",
                    "hostFingerprint 只记 host:port（实得 \(hostFP)）")
        try require(!hostFP.contains("pw") && !hostFP.contains("user") && !hostFP.contains("dav"),
                    "hostFingerprint 零凭据/路径泄露")

        // 3) bodySummary：HTML 判定先于 XML（网关错误页不得被误判为 DAV 错误体）。
        let htmlBody = Data("<!doctype html><html><head><title>500</title></head></html>".utf8)
        let htmlSummary = WebDAVDiagnostics.bodySummary(htmlBody)
        try require(htmlSummary == "body=html len=\(htmlBody.count)",
                    "bodySummary 网关错误页判为 html 而非 xml（实得 \(htmlSummary)）")

        // 4) bodySummary：XML 只输出固定分类+长度，绝不输出标签名/值（审查红线：
        //    标签名本身可能是令牌/账户/个人路径，不属于白名单）。
        let xmlBody = Data(#"<d:error xmlns:d="DAV:"><d:message>leaked-secret-value</d:message></d:error>"#.utf8)
        let xmlSummary = WebDAVDiagnostics.bodySummary(xmlBody)
        try require(xmlSummary == "body=xml len=\(xmlBody.count)",
                    "bodySummary XML 只输出固定分类+长度（实得 \(xmlSummary)）")
        try require(!xmlSummary.contains("leaked-secret-value") && !xmlSummary.contains("message") && !xmlSummary.contains("error"),
                    "bodySummary 绝不输出 XML 标签名或值（标签名可能是令牌/账户/路径）")

        // 5) bodySummary：JSON 只输出固定分类+长度，绝不输出键名/值（审查红线：
        //    键名本身可能是令牌/账户/个人路径，不属于白名单）。
        let jsonBody = Data(#"{"error":"boom","token":"TOPSECRET_VALUE","path":"/etc/passwd"}"#.utf8)
        let jsonSummary = WebDAVDiagnostics.bodySummary(jsonBody)
        try require(jsonSummary == "body=json len=\(jsonBody.count)",
                    "bodySummary JSON 只输出固定分类+长度（实得 \(jsonSummary)）")
        try require(!jsonSummary.contains("TOPSECRET_VALUE") && !jsonSummary.contains("/etc/passwd")
                    && !jsonSummary.contains("token") && !jsonSummary.contains("error") && !jsonSummary.contains("path"),
                    "bodySummary 绝不输出 JSON 键名或值（键名可能是令牌/账户/路径）")

        // 5b) 对抗测试：秘密分别藏在 JSON 键、XML 标签、值与链接中，均不得泄露。
        let secret = "sk-***"
        let adversarialJSON = Data("{\"\(secret)\":\"https://x.example/\(secret)\"}".utf8)
        let adversarialJSONSummary = WebDAVDiagnostics.bodySummary(adversarialJSON)
        try require(adversarialJSONSummary == "body=json len=\(adversarialJSON.count)"
                    && !adversarialJSONSummary.contains(secret),
                    "bodySummary 秘密在 JSON 键与值中均不泄露（实得 \(adversarialJSONSummary)）")
        let adversarialXML = Data("<\(secret)>https://x.example/\(secret)</\(secret)>".utf8)
        let adversarialXMLSummary = WebDAVDiagnostics.bodySummary(adversarialXML)
        try require(adversarialXMLSummary == "body=xml len=\(adversarialXML.count)"
                    && !adversarialXMLSummary.contains(secret),
                    "bodySummary 秘密在 XML 标签与值中均不泄露（实得 \(adversarialXMLSummary)）")
        let adversarialText = Data("token=\(secret) at /Users/victim/\(secret)".utf8)
        let adversarialTextSummary = WebDAVDiagnostics.bodySummary(adversarialText)
        try require(adversarialTextSummary == "body=text len=\(adversarialText.count)"
                    && !adversarialTextSummary.contains(secret),
                    "bodySummary 秘密在 text 体中不泄露（实得 \(adversarialTextSummary)）")

        // 6) 空体/非 UTF8 边界：空体是「网关直接吐 5xx」的关键信号。
        try require(WebDAVDiagnostics.bodySummary(nil) == "body=empty"
                    && WebDAVDiagnostics.bodySummary(Data()) == "body=empty",
                    "bodySummary 空体判为 empty（区分网关直吐与上游错误体）")
        try require(WebDAVDiagnostics.bodySummary(Data([0xFF, 0xFE, 0x00])) == "body=binary len=3",
                    "bodySummary 非 UTF8 退化为 binary+len")

        // 7) describeRequest：缺省描述器（nil）时重试行为与既有完全一致——零行为变化。
        var bareAttempts = 0
        var bareSleeps: [UInt64] = []
        do {
            _ = try await WebDAVRetryPolicy.perform(
                sleep: { bareSleeps.append($0) },
                operation: { () async throws -> (Data, URLResponse) in
                    bareAttempts += 1
                    throw URLError(.timedOut)
                })
        } catch { }
        try require(bareAttempts == 4 && bareSleeps == [1_000_000_000, 2_000_000_000, 4_000_000_000],
                    "缺省 describeRequest 时重试次数与退避序列零变化（尝试=\(bareAttempts) 退避=\(bareSleeps)）")

        // 8) 注入描述器后 5xx 重试语义不变（诊断只加日志，不改重试决策）。
        var diagAttempts = 0
        var diagSleeps: [UInt64] = []
        var diagRequest = URLRequest(url: URL(string: "https://alist.example.invalid/dav/x.c9r")!)
        diagRequest.httpMethod = "GET"
        do {
            _ = try await WebDAVRetryPolicy.perform(
                sleep: { diagSleeps.append($0) },
                describeRequest: { diagRequest },
                operation: { () async throws -> (Data, URLResponse) in
                    diagAttempts += 1
                    return (Data(), HTTPURLResponse(url: diagRequest.url!, statusCode: 500, httpVersion: nil,
                                                    headerFields: ["Content-Length": "210"])!)
                })
        } catch { }
        try require(diagAttempts == 4 && diagSleeps == [1_000_000_000, 2_000_000_000, 4_000_000_000],
                    "注入 describeRequest 后 5xx 仍重试 3 次且退避不变（尝试=\(diagAttempts)）")

        // 9) errorBodySample：流式落盘响应体的有界读取（5xx 末次诊断的数据源）。
        //    只读白名单分类所需的前缀；读取失败/非文件结果退化为 nil（fail-safe）。
        let bodyFile = FileManager.default.temporaryDirectory.appendingPathComponent("dav-body-" + UUID().uuidString)
        let bodyBytes = Data(String(repeating: "x", count: 10_000).utf8)
        try bodyBytes.write(to: bodyFile)
        defer { try? FileManager.default.removeItem(at: bodyFile) }
        let sampled = WebDAVRetryPolicy.errorBodySample(bodyFile)
        try require(sampled?.count == Int(WebDAVRetryPolicy.errorBodyDiagnosticLimit),
                    "errorBodySample 读取受上限约束的前缀（实得 \(sampled?.count ?? -1)）")
        try require(WebDAVRetryPolicy.errorBodySample(Data()) == nil,
                    "errorBodySample 非文件结果退化为 nil（fail-safe）")
        let missingFile = FileManager.default.temporaryDirectory.appendingPathComponent("dav-missing-" + UUID().uuidString)
        try require(WebDAVRetryPolicy.errorBodySample(missingFile) == nil,
                    "errorBodySample 缺失文件退化为 nil（fail-safe）")

        // 10) 5xx 末次诊断只加日志、不改重试语义：URL 结果（流式下载形态）末次
        //     仍 5xx 时重试次数与退避序列与缺省完全一致。
        var urlBodyAttempts = 0
        var urlBodySleeps: [UInt64] = []
        var urlBodyRequest = URLRequest(url: URL(string: "https://alist.example.invalid/dav/x.c9r")!)
        urlBodyRequest.httpMethod = "GET"
        do {
            _ = try await WebDAVRetryPolicy.perform(
                sleep: { urlBodySleeps.append($0) },
                describeRequest: { urlBodyRequest },
                operation: { () async throws -> (URL, URLResponse) in
                    urlBodyAttempts += 1
                    return (bodyFile, HTTPURLResponse(url: urlBodyRequest.url!, statusCode: 500, httpVersion: nil,
                                                      headerFields: ["Content-Length": "210"])!)
                })
        } catch { }
        try require(urlBodyAttempts == 4 && urlBodySleeps == [1_000_000_000, 2_000_000_000, 4_000_000_000],
                    "URL 结果末次 5xx 重试语义零变化（尝试=\(urlBodyAttempts) 退避=\(urlBodySleeps)）")

        // 11) 5xx 末次诊断三档分类互斥（DEF-188 收尾审查点：不可用 ≠ 空体）。
        //     日志三档：unavailable=不可读取（非文件结果/文件缺失/读取失败）；
        //     empty=真实空体；其余=白名单分类+长度。不可用绝不得记为 empty，
        //     否则会把「没读到」误判为「服务端空体」。本测试钉板三档的数据源边界：
        //     errorBodySample 对不可读取输入一律返回 nil，真实空体返回非 nil 空数据。
        try require(WebDAVRetryPolicy.errorBodySample(Data()) == nil
                    && WebDAVRetryPolicy.errorBodySample(URL(string: "https://example.invalid/x")!) == nil
                    && WebDAVRetryPolicy.errorBodySample(missingFile) == nil,
                    "errorBodySample 不可读取输入（非文件结果/非文件 URL/缺失文件）一律 nil → 日志 unavailable 档")
        let emptyFile = FileManager.default.temporaryDirectory.appendingPathComponent("dav-empty-" + UUID().uuidString)
        try Data().write(to: emptyFile)
        defer { try? FileManager.default.removeItem(at: emptyFile) }
        try require(WebDAVRetryPolicy.errorBodySample(emptyFile)?.isEmpty == true,
                    "errorBodySample 真实空文件返回非 nil 空数据 → 日志 empty 档（bodySummary(nil)==empty 由测试 6 钉板）")
        // 非空样本单独创建 UUID 临时文件：不复用测试 9 的 bodyFile——测试 10 的
        // perform 5xx 重试分支会删除 URL 结果文件（WebDAVRetryPolicy L117-119），
        // bodyFile 在测试 11 执行时已不存在。此夹具独立于重试删除路径。
        let nonEmptyFile = FileManager.default.temporaryDirectory.appendingPathComponent("dav-nonempty-" + UUID().uuidString)
        try Data(String(repeating: "y", count: 128).utf8).write(to: nonEmptyFile)
        defer { try? FileManager.default.removeItem(at: nonEmptyFile) }
        try require(WebDAVRetryPolicy.errorBodySample(nonEmptyFile) != nil,
                    "errorBodySample 可读非空文件返回非 nil → 日志白名单分类档（非 unavailable）")
        // 对抗：不可读取输入（打开失败或 read 抛错）→ nil（unavailable），绝不误判 empty。
        // 用目录 URL 构造：目录非普通文件，FileHandle(forReadingFrom:) 打开或后续 read
        // 必失败（打开抛错或 EISDIR）。此夹具钉板「非普通文件/不可读取」仍归 unavailable 档，
        // 与「成功打开+成功 read 但 EOF→Data()」严格区分。
        let directoryURL = FileManager.default.temporaryDirectory
        try require(WebDAVRetryPolicy.errorBodySample(directoryURL) == nil,
                    "errorBodySample 目录（不可读取）返回 nil → 日志 unavailable 档，绝不误判 empty")
        // 对抗：不可读取输入经 bodySummary 不得被判为 empty（三档互斥，杜绝「没读到」误判为「空体」）。
        // 注意：bodySummary(nil) 原设计即返回 "body=empty"（guard let 兜底），生产代码通过
        // if-let finalBody 绕开 nil 走 body=unavailable 分支，故直接对 nil 调 bodySummary 无法
        // 复现日志三档。此处仅钉板数据源边界：errorBodySample 对不可读取输入一律返回 nil，
        // 真实空文件返回非 nil 空数据；日志「unavailable≠empty」由生产 if-let 路径保证，
        // Logger 无注入点（shared 单例、无 sink），最终日志文案的端到端断言存在覆盖缺口（见汇报）。
        try require(WebDAVDiagnostics.bodySummary(Data()) == "body=empty",
                    "真实空体（非 nil 空数据）经 bodySummary 判为 empty——与 unavailable 严格区分")
    }

    print("✅ WebDAV response, XML encoding, mkdir and path boundary regressions passed")
}
