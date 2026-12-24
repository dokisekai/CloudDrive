import Foundation
import CloudDriveContracts
import CloudDriveSupport

extension RemoteFilesystemStorageClient {
    private func snapshot(_ path: String, to local: URL, expected: String?, maximum: Int64? = nil) async throws -> String {
        let absolute = try remoteAbsolute(path)
        try await rawRead(absolute, local, maximum ?? -1)
        let tag = try NASFileTransaction.revision(local)
        if let expected, expected != tag { throw StorageError.serverError(statusCode: 412, message: "Remote filesystem downloaded revision mismatch") }
        return tag
    }

    public func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        _ = try await downloadFile(path: path, to: destinationURL, expectedETag: nil, progress: progress)
    }
    public func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        try await AsyncConcurrencyLimiter.storageDownloads.withPermit {
            try await self.downloadPinned(path, destinationURL, expectedETag, nil, progress)
        }
    }
    public func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64, progress: @escaping (Double) -> Void) async throws -> String? {
        try await AsyncConcurrencyLimiter.storageDownloads.withPermit {
            try await self.downloadPinned(path, destinationURL, expectedETag, maximumBytes, progress)
        }
    }
    private func downloadPinned(_ path: String, _ destination: URL, _ expected: String?, _ maximum: Int64?, _ progress: @escaping (Double) -> Void) async throws -> String {
        let parent = destination.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let temp = parent.appendingPathComponent(".remote-fs-stage-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let absolute = try remoteAbsolute(path)
        // A successful listing provides a size hint, not a revision. A server may
        // permit direct file reads but not parent enumeration.
        let hint = try? await listedEntry(path: path)
        try Task.checkCancellation()
        let size = hint?.isDirectory == false ? hint?.contentLength : nil
        if let maximum, maximum < 0 { throw StorageError.invalidOperation }
        if let maximum, let size, size > maximum { throw StorageError.invalidOperation }
        let reporter = RemoteReadProgress(total: size, callback: progress)
        let tag: String
        if capabilities.supportsVerifiedSegmentedDownload, let expected, Self.isPinnedSHA256(expected), let size, size > Self.resumeChunkBytes {
            // Only a pre-existing whole-content hash can authenticate a sequence
            // of reads using transports without conditional Range. Never enable
            // Finder random ranges on the basis of this full-download optimization.
            do {
                try await assemblePinnedDownload(absolute, to: temp, size: size, progress: reporter)
                let candidate = try NASFileTransaction.revision(temp)
                guard candidate == expected else {
                    throw StorageError.serverError(statusCode: 412, message: "Remote filesystem resumed revision mismatch")
                }
                tag = candidate
            } catch StorageError.notSupported {
                // Server rejected REST/offset reads, or adapter has no segmented
                // transport. Discard unverified assembly and safely restart.
                try? FileManager.default.removeItem(at: temp)
                try Task.checkCancellation()
                tag = try await downloadWhole(absolute, to: temp, expected: expected, maximum: maximum, progress: reporter)
            }
        } else {
            tag = try await downloadWhole(absolute, to: temp, expected: expected, maximum: maximum, progress: reporter)
        }
        try Task.checkCancellation()
        try NASFileTransaction.publish(temp, to: destination, noReplace: false)
        progress(1)
        return tag
    }

    private static var resumeChunkBytes: Int64 { 8 * 1024 * 1024 }
    private static func isPinnedSHA256(_ tag: String) -> Bool {
        guard tag.hasPrefix("\"sha256-"), tag.hasSuffix("\""), tag.count == 73 else { return false }
        return tag.dropFirst(8).dropLast().allSatisfy { "0123456789abcdef".contains($0) }
    }

    private func downloadWhole(_ absolute: String, to local: URL, expected: String?, maximum: Int64?, progress: RemoteReadProgress) async throws -> String {
        try await withObservedRead(local, offset: 0, length: nil, progress: progress) {
            try await rawRead(absolute, local, maximum ?? -1)
        }
        let tag = try NASFileTransaction.revision(local)
        if let expected, expected != tag {
            throw StorageError.serverError(statusCode: 412, message: "Remote filesystem downloaded revision mismatch")
        }
        return tag
    }

    private func assemblePinnedDownload(_ absolute: String, to local: URL, size: Int64, progress: RemoteReadProgress) async throws {
        guard FileManager.default.createFile(atPath: local.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw StorageError.fileSystemError("Cannot create download assembly")
        }
        let output = try FileHandle(forWritingTo: local)
        defer { try? output.close() }
        var offset: Int64 = 0
        var remainingRetries = 6
        while offset < size {
            try Task.checkCancellation()
            let length = min(Self.resumeChunkBytes, size - offset)
            let part = local.deletingLastPathComponent().appendingPathComponent(".remote-fs-part-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: part) }
            var retries = 0
            while true {
                do {
                    try await withObservedRead(part, offset: offset, length: length, progress: progress) {
                        try await rawReadRange(absolute, part, offset, length)
                    }
                    break
                } catch {
                    try? FileManager.default.removeItem(at: part)
                    try Task.checkCancellation()
                    guard case StorageError.networkError = error, retries < 2, remainingRetries > 0 else { throw error }
                    retries += 1
                    remainingRetries -= 1
                    try await Task.sleep(nanoseconds: UInt64(retries) * 500_000_000)
                }
            }
            guard try NASFileTransaction.requireRegular(part).st_size == length else {
                throw StorageError.serverError(statusCode: 412, message: "Remote filesystem segment length mismatch")
            }
            let input = try FileHandle(forReadingFrom: part)
            defer { try? input.close() }
            var copied: Int64 = 0
            while copied < length {
                try Task.checkCancellation()
                let bytes = try input.read(upToCount: Int(min(1024 * 1024, length - copied))) ?? Data()
                guard !bytes.isEmpty else { throw StorageError.invalidOperation }
                try output.write(contentsOf: bytes)
                copied += Int64(bytes.count)
            }
            offset += length
            progress.report(offset)
        }
        try output.synchronize()
        guard try NASFileTransaction.requireRegular(local).st_size == size else { throw StorageError.invalidOperation }
    }

    /// Observe actual bytes written by native transports, including their
    /// unbounded streaming path. No fabricated timer-based increments.
    private func withObservedRead(_ local: URL, offset: Int64, length: Int64?, progress: RemoteReadProgress, operation: () async throws -> Void) async throws {
        let monitor = Task {
            while !Task.isCancelled {
                if let stat = try? NASFileTransaction.requireRegular(local) {
                    let measured = max(Int64(0), Int64(stat.st_size))
                    progress.report(offset + min(length ?? measured, measured))
                }
                do { try await Task.sleep(nanoseconds: 100_000_000) } catch { break }
            }
        }
        do {
            try await operation()
            monitor.cancel()
            await monitor.value
            let measured = Int64(try NASFileTransaction.requireRegular(local).st_size)
            progress.report(offset + min(length ?? measured, measured))
        } catch {
            monitor.cancel()
            await monitor.value
            throw error
        }
    }

    public func downloadRange(path: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        try await AsyncConcurrencyLimiter.storageDownloads.withPermit {
            try await self.downloadRangeUnbounded(path: path, range: range, expectedETag: expectedETag)
        }
    }

    private func downloadRangeUnbounded(path: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        guard range.lowerBound >= 0, range.upperBound < Int64.max, range.upperBound - range.lowerBound < 32*1024*1024 else { throw StorageError.invalidOperation }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("remote-fs-range-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        _ = try await snapshot(path, to: tmp, expected: expectedETag)
        let handle = try FileHandle(forReadingFrom: tmp)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(range.lowerBound))
        return try handle.read(upToCount: Int(range.upperBound - range.lowerBound + 1)) ?? Data()
    }

    public func remoteFileProbe(path: String) async throws -> (size: Int64, etag: String?)? {
        guard let item = try await listedEntry(path: path), !item.isDirectory else { return nil }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("remote-fs-head-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let tag = try await snapshot(path, to: temp, expected: nil, maximum: item.contentLength)
        let size = try NASFileTransaction.requireRegular(temp).st_size
        guard size == item.contentLength else { throw StorageError.serverError(statusCode: 412, message: "Remote filesystem object changed during probe") }
        return (Int64(size), tag)
    }
    public func verifyUploadedContent(localURL: URL, remotePath: String) async throws -> String? {
        guard let item = try await listedEntry(path: remotePath), !item.isDirectory,
              let size = try localURL.resourceValues(forKeys: [.fileSizeKey]).fileSize, Int64(size) == item.contentLength else { return nil }
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("remote-fs-proof-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: tmp) }
        do {
            let etag = try await snapshot(remotePath, to: tmp, expected: nil, maximum: item.contentLength)
            guard try StorageContentVerification.identical(localURL, tmp) else { return nil }
            return etag
        } catch StorageError.serverError(let code, _) where code == 412 { return nil }

    }

    public func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        _ = try await uploadFile(localURL: localURL, to: remotePath, mode: .forceOverwrite, progress: progress)
    }
    @discardableResult
    public func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        try await AsyncConcurrencyLimiter.storageUploads.withPermit {
            try await self.uploadUnbounded(localURL: localURL, to: remotePath, mode: mode, progress: progress)
        }
    }

    private func uploadUnbounded(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        guard !remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty else { throw StorageError.invalidOperation }
        let target = try remoteAbsolute(remotePath)
        return try await withMutation {
            try await createParentsUnlocked(parent(remotePath))
            let ownedStage = try transactionStage("upload")
            try await rawMkdir(ownedStage)
            let staged = child(ownedStage, "payload")
            let verify = FileManager.default.temporaryDirectory.appendingPathComponent("remote-fs-upload-verify-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: verify) }
            let sourceTag = try NASFileTransaction.revision(localURL)
            let sourceSize = try NASFileTransaction.requireRegular(localURL).st_size
            var stagedExists = false
            var publicationAttempted = false
            do {
                // Unique staging name; source never visible at final path until verified.
                stagedExists = true
                let uploadProgress = RemoteReadProgress(total: Int64(sourceSize), callback: progress)
                try await rawWriteWithProgress(staged, localURL) { uploadProgress.report($0) }
                try await rawRead(staged, verify, Int64(sourceSize))
                guard try NASFileTransaction.revision(verify) == sourceTag else { throw StorageError.indeterminateMutation("Remote filesystem staged bytes unverified") }
                let existing = try await currentResource(path: remotePath)
                switch mode {
                case .createIfAbsent:
                    guard existing == nil else { throw StorageError.serverError(statusCode: 412, message: "Remote filesystem target exists") }
                case .replace(let expected):
                    guard let existing, !existing.isDirectory, existing.etag == expected else { throw StorageError.serverError(statusCode: 412, message: "Remote filesystem target revision changed") }
                case .forceOverwrite:
                    if existing?.isDirectory == true { throw StorageError.invalidOperation }
                }
                publicationAttempted = true
                do { try await rawRename(staged, target, replacing: existing != nil) }
                catch { throw StorageError.indeterminateMutation("Remote filesystem publication response unverified; reconcile before retry") }
                stagedExists = false
                // A cleanup error after publication must never trigger another PUT.
                try? await rawRmdir(ownedStage)
                guard try await verifyUploadedContent(localURL: localURL, remotePath: remotePath) == sourceTag else { throw StorageError.indeterminateMutation("Remote filesystem committed bytes unverified") }
                progress(1)
                return sourceTag
            } catch {
                if !publicationAttempted {
                    if stagedExists { try? await rawUnlink(staged) }
                    try? await rawRmdir(ownedStage)
                }
                throw error
            }
        }
    }
}

/// A single native download's real-byte high-water mark. Retries can pause
/// progress, but the bar never reports completion until verified publication.
private final class RemoteReadProgress: @unchecked Sendable {
    private let lock = NSLock()
    private let total: Int64?
    private let callback: (Double) -> Void
    private var highWater: Double = 0
    init(total: Int64?, callback: @escaping (Double) -> Void) {
        self.total = total; self.callback = callback
    }
    func report(_ bytes: Int64) {
        guard let total, total > 0, bytes > 0 else { return }
        let value = min(0.99, Double(bytes) / Double(total))
        lock.lock(); defer { lock.unlock() }
        guard value > highWater else { return }
        highWater = value
        callback(value)
    }
}
