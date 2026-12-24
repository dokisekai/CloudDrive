import Foundation
import CloudDriveContracts
import CloudDriveStorage

private final class S3ProgressCapture: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Double] = []
    func append(_ value: Double) { lock.withLock { values.append(value) } }
    var snapshot: [Double] { lock.withLock { values } }
}

/// Real TCP responses; no mocked URLProtocol or synthetic progress.
func runS3DownloadRegression() async throws {
    guard let raw = ProcessInfo.processInfo.environment["CD_S3_DOWNLOAD_PORT"], let port = Int(raw), (1...65535).contains(port) else { throw StorageError.invalidOperation }
    let client = S3StorageClient(config: S3StorageConfig(endpoint: "http://127.0.0.1:\(port)", bucket: "fixture", accessKey: "fixture", secretKey: "fixture", usePathStyle: true, rootPrefix: "/"))
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("s3-regression-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let file = root.appendingPathComponent("result")
    let probe = S3ProgressCapture()
    let task = Task { try await client.downloadFile(path: "/slow", to: file, expectedETag: "stable", maximumBytes: 2 * 1024 * 1024, progress: probe.append) }
    try await Task.sleep(nanoseconds: 600_000_000)
    guard probe.snapshot.contains(where: { $0 > 0 && $0 < 1 }), !probe.snapshot.contains(1), !FileManager.default.fileExists(atPath: file.path) else { task.cancel(); throw StorageError.invalidOperation }
    guard try await task.value == "\"stable\"", probe.snapshot.last == 1, (try Data(contentsOf: file)).count == 2 * 1024 * 1024 else { throw StorageError.invalidOperation }
    print("S3 real streaming: partial progress before verified atomic publish")
    let cancelled = S3ProgressCapture()
    let original = try Data(contentsOf: file)
    let cancelTask = Task { try await client.downloadFile(path: "/cancel", to: file, expectedETag: "\"stable\"", maximumBytes: 2 * 1024 * 1024, progress: cancelled.append) }
    try await Task.sleep(nanoseconds: 400_000_000)
    cancelTask.cancel()
    do { _ = try await cancelTask.value; throw StorageError.invalidOperation }
    catch is CancellationError {}
    guard cancelled.snapshot.contains(where: { $0 > 0 && $0 < 1 }), !cancelled.snapshot.contains(1), try Data(contentsOf: file) == original else { throw StorageError.invalidOperation }
    print("S3 cancel preserved previous destination without completion")
    let range: ClosedRange<Int64> = 65536...69631
    for name in ["good", "retry", "drop"] {
        let result = try await client.downloadRange(path: "/\(name)", range: range, expectedETag: "\"stable\"")
        guard result == Data(range.map { UInt8($0 % 251) }) else { throw StorageError.invalidOperation }
    }
    let tail = try await client.downloadRange(path: "/good", range: 100000...100100, expectedETag: "stable")
    guard tail == Data((100000...100004).map { UInt8($0 % 251) }) else { throw StorageError.invalidOperation }
    for name in ["changed", "weak", "bad-total", "short", "ignored", "redirect", "oversize"] {
        var failed = false
        do { _ = try await client.downloadRange(path: "/\(name)", range: range, expectedETag: "\"stable\"") }
        catch {
            failed = true
            if name == "ignored" {
                guard case StorageError.notSupported = error else { throw error }
            } else if case StorageError.notSupported = error { throw StorageError.invalidOperation }
        }
        guard failed else { throw StorageError.invalidOperation }
    }
    do { _ = try await client.downloadRange(path: "/throttled", range: 1...1, expectedETag: "stable"); throw StorageError.invalidOperation }
    catch { guard StorageRetryAdvice.retryDelay(error) == 30 else { throw error } }
    print("S3 ranges: exact offsets, EOF, retry after 503/drop, invalid revision/size/redirect, throttling")
}


// Pacing a real receiver exercises URLSession's actual upload body callbacks.
// No response until all bytes are received and validated by the fixture.
func runHTTPUploadProgressRegression() async throws {
    guard let raw = ProcessInfo.processInfo.environment["CD_HTTP_UPLOAD_PORT"],
          let port = Int(raw), (1024...65535).contains(port) else { throw StorageError.invalidOperation }
    let url = "http://127.0.0.1:\(port)"
    let dav = WebDAVClient()
    dav.configure(baseURL: URL(string: url + "/dav")!, username: "fixture", password: "fixture")
    let clients: [(String, any StorageClient)] = [
        ("WebDAV", WebDAVStorageClient(webDAVClient: dav)),
        ("S3", S3StorageClient(config: S3StorageConfig(endpoint: url, bucket: "fixture", accessKey: "fixture", secretKey: "fixture", usePathStyle: true)))
    ]
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("http-upload-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: file) }
    try Data(repeating: 0xA7, count: 16 * 1024 * 1024 + 37).write(to: file)
    for (name, client) in clients {
        let samples = S3ProgressCapture()
        let task = Task { try await client.uploadFile(localURL: file, to: "/accepted", mode: .createIfAbsent, progress: samples.append) }
        try await Task.sleep(nanoseconds: 650_000_000)
        guard !samples.snapshot.contains(1) else { task.cancel(); throw StorageError.invalidOperation }
        let proof = try await task.value
        let trace = samples.snapshot
        let intermediate = trace.filter { $0 > 0 && $0 < 1 }
        print("HTTP UPLOAD \(name) intermediate=\(intermediate.count) first=\(intermediate.first ?? -1) last=\(trace.last ?? -1)")
        guard proof == "\"accepted\"", trace.last == 1, !trace.dropLast().contains(1),
              Set(intermediate).count >= 2, zip(trace, trace.dropFirst()).allSatisfy({ $0 <= $1 }) else { throw StorageError.invalidOperation }
        let rejected = S3ProgressCapture()
        do {
            _ = try await client.uploadFile(localURL: file, to: "/rejected", mode: .createIfAbsent, progress: rejected.append)
            throw StorageError.invalidOperation
        } catch {
            guard StorageContentVerification.isDefinitiveUploadRejection(error), !rejected.snapshot.contains(1) else { throw error }
        }
        print("HTTP UPLOAD PASS \(name): live byte progress; no 100% before receipt or on conflict")
    }
}
