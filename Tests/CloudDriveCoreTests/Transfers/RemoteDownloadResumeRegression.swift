import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDriveSupport
@testable import CloudDriveStorage

private final class ResumeFakeRemote: RemoteFilesystemStorageClient {
    var bytes: Data
    var ranges: [Int64] = []
    var wholeReads = 0
    var failOffset: Int64?
    var unsupportedOffset: Int64?
    var mutateOffset: Int64?
    var cancelOffset: Int64?
    init(_ bytes: Data) {
        self.bytes = bytes
        super.init(subpath: "/fixture", managedWrites: false)
    }
    override var allowsVerifiedSegmentedDownload: Bool { true }
    override func rawList(_ absolute: String, logicalPath: String) async throws -> [StorageResource] {
        [StorageResource(path: "/file", displayName: "file", isDirectory: false, contentLength: Int64(bytes.count))]
    }
    override func rawRead(_ path: String, _ local: URL, _ maximum: Int64) async throws {
        wholeReads += 1
        if maximum >= 0 && bytes.count > maximum { throw StorageError.invalidOperation }
        try bytes.write(to: local, options: .withoutOverwriting)
    }
    override func rawReadRange(_ path: String, _ local: URL, _ offset: Int64, _ length: Int64) async throws {
        ranges.append(offset)
        if cancelOffset == offset { throw CancellationError() }
        if unsupportedOffset == offset { throw StorageError.notSupported("fixture rejects offset") }
        let begin = Int(offset), end = begin + Int(length)
        if failOffset == offset {
            failOffset = nil
            try bytes[begin..<min(end, begin + 128)].write(to: local, options: .withoutOverwriting)
            throw StorageError.networkError("fixture disconnected")
        }
        if mutateOffset == offset { bytes[begin] ^= 0xff }
        let handleData = bytes[begin..<end]
        try handleData.write(to: local, options: .withoutOverwriting)
    }
}
private actor RemoteTransferPeak {
    var active = 0
    var peak = 0
    func begin() { active += 1; peak = max(peak, active) }
    func finish() { active -= 1 }
    func maximum() -> Int { peak }
}
private final class ConcurrentRemoteFixture: RemoteFilesystemStorageClient {
    let tracker: RemoteTransferPeak
    init(_ tracker: RemoteTransferPeak) {
        self.tracker = tracker
        super.init(subpath: "/fixture", managedWrites: false)
    }
    override func rawList(_ absolute: String, logicalPath: String) async throws -> [StorageResource] {
        [StorageResource(path: "/file", displayName: "file", isDirectory: false, contentLength: 3)]
    }
    override func rawRead(_ path: String, _ local: URL, _ maximum: Int64) async throws {
        await tracker.begin()
        do {
            try await Task.sleep(nanoseconds: 150_000_000)
            try Data([1, 2, 3]).write(to: local)
        } catch { await tracker.finish(); throw error }
        await tracker.finish()
    }
}
private final class ResumeProgressRecorder: @unchecked Sendable {
    let lock = NSLock()
    private var values: [Double] = []
    func record(_ value: Double) { lock.lock(); defer { lock.unlock() }; values.append(value) }
    func get() -> [Double] { lock.lock(); defer { lock.unlock() }; return values }
}

func runRemoteDownloadResumeRegression() async throws {
    func check(_ ok: Bool, _ title: String) throws {
        guard ok else { throw NSError(domain:"RemoteDownloadResume", code:1, userInfo:[NSLocalizedDescriptionKey:title]) }
        print("RESUME PASS \(title)")
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("resume-qa-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories:false)
    defer { try? FileManager.default.removeItem(at:root) }
    // Native SMB/NFS/FTP adapters share RemoteFilesystemStorageClient.
    // Exercise both complete and range transfers, across independent clients,
    // without modifying the user's actual app-group preferences.
    let cap = AppSettings.readDownloadConcurrency()
    let peak = RemoteTransferPeak()
    try await withThrowingTaskGroup(of: Void.self) { group in
        for index in 0..<(cap * 2 + 1) {
            group.addTask {
                let driver = ConcurrentRemoteFixture(peak)
                if index.isMultiple(of: 2) {
                    let target = root.appendingPathComponent("concurrent-\(index)")
                    defer { try? FileManager.default.removeItem(at: target) }
                    _ = try await driver.downloadFile(path: "/file", to: target, expectedETag: nil, progress: {_ in})
                    guard try Data(contentsOf: target) == Data([1, 2, 3]) else { throw StorageError.invalidOperation }
                } else {
                    guard try await driver.downloadRange(path: "/file", range: 0...2, expectedETag: nil) == Data([1, 2, 3]) else { throw StorageError.invalidOperation }
                }
            }
        }
        try await group.waitForAll()
    }
    let measured = await peak.maximum()
    try check(measured == cap, "mixed full/range remote reads across clients respect shared download ceiling")
    let chunk = 8 * 1024 * 1024
    var payload = Data(repeating: 0x31, count: chunk * 2 + 19)
    payload[chunk] = 0x55
    payload[chunk * 2] = 0x77
    let etag = String(UnicodeScalar(34)) + "sha256-" + SHA256.hash(data: payload).map { String(format:"%02x", $0) }.joined() + String(UnicodeScalar(34))
    let destination = root.appendingPathComponent("destination")
    let fake = ResumeFakeRemote(payload), recorder = ResumeProgressRecorder()
    fake.failOffset = Int64(chunk)
    let proof = try await fake.downloadFile(path:"/file",to:destination,expectedETag:etag,maximumBytes:Int64(payload.count),progress:recorder.record)
    try check(fake.ranges == [0,Int64(chunk),Int64(chunk),Int64(chunk*2)] && fake.wholeReads == 0,"retry restarts failed segment, not the complete object")
    try check(proof == etag && Data(contentsOf:destination) == payload,"only full verified bytes are delivered")
    let progress = recorder.get()
    try check(progress.filter { $0 > 0 && $0 < 1 }.count >= 2 && progress.last == 1 && zip(progress,progress.dropFirst()).allSatisfy { $0.0 <= $0.1 },"progress advances with bytes, 100 only after proof")
    try check(fake.capabilities.supportsVerifiedSegmentedDownload && !fake.capabilities.supportsRandomAccessDownload,"full verified resume does not advertise independent random ranges")
    let legacy = StorageCapabilities()
    let legacyEncoded = try JSONEncoder().encode(legacy)
    let legacyDecoded = try JSONDecoder().decode(StorageCapabilities.self, from: legacyEncoded)
    try check(!legacyDecoded.supportsVerifiedSegmentedDownload && !legacyDecoded.supportsRandomAccessDownload,
              "legacy capability document defaults to safe full reads")
    let capabilities = try JSONDecoder().decode(StorageCapabilities.self, from: JSONEncoder().encode(fake.capabilities))
    try check(capabilities.supportsVerifiedSegmentedDownload && !capabilities.supportsRandomAccessDownload,
              "segmented verification capability survives serialization")
    let fallback = ResumeFakeRemote(payload)
    fallback.unsupportedOffset = Int64(chunk)
    _ = try await fallback.downloadFile(path:"/file",to:destination,expectedETag:etag,progress:{_ in })
    try check(fallback.wholeReads == 1 && Data(contentsOf:destination) == payload,"offset unsupported discards assembly and falls back safely")
    let noProof = ResumeFakeRemote(payload)
    _ = try await noProof.downloadFile(path:"/file",to:destination,expectedETag:nil,progress:{_ in })
    try check(noProof.ranges.isEmpty && noProof.wholeReads == 1,"without pinned content digest use whole native download")
    let stale = ResumeFakeRemote(payload)
    stale.mutateOffset = Int64(chunk)
    let failedProgress = ResumeProgressRecorder()
    var rejected = false
    do { _ = try await stale.downloadFile(path:"/file",to:destination,expectedETag:etag,progress:failedProgress.record) }
    catch let error as StorageError { rejected = error.isPreconditionFailure }
    try check(rejected && Data(contentsOf:destination) == payload && !failedProgress.get().contains(1),"mixed revision fails closed, preserves original and never reports 100")
    let cancelled = ResumeFakeRemote(payload)
    cancelled.cancelOffset = Int64(chunk)
    var stopped = false
    do { _ = try await cancelled.downloadFile(path:"/file",to:destination,expectedETag:etag,progress:{_ in}) }
    catch is CancellationError { stopped = true }
    try check(stopped && Data(contentsOf:destination) == payload,"cancellation preserves existing destination")
    let leftovers = try FileManager.default.contentsOfDirectory(atPath:root.path)
    try check(leftovers == ["destination"],"no temporary parts or assemblies remain")
}
