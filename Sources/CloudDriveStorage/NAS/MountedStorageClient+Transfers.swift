import Foundation
import CloudDriveContracts
import CloudDriveSupport

extension MountedStorageClient {
    public func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        _ = try await downloadFile(path: path, to: destinationURL, expectedETag: nil, progress: progress)
    }

    public func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        try await AsyncConcurrencyLimiter.storageDownloads.withPermit {
            try self.snapshotToLocal(path: path, destination: destinationURL, expected: expectedETag, maximum: nil, progress: progress)
        }
    }

    public func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64, progress: @escaping (Double) -> Void) async throws -> String? {
        try await AsyncConcurrencyLimiter.storageDownloads.withPermit {
            try self.snapshotToLocal(path: path, destination: destinationURL, expected: expectedETag, maximum: maximumBytes, progress: progress)
        }
    }

    private func snapshotToLocal(path: String, destination: URL, expected: String?, maximum: Int64?, progress: (Double) -> Void) throws -> String {
        let source = try resolveMountURL(for: path)
        let parent = destination.deletingLastPathComponent()
        let fm = FileManager.default
        try fm.createDirectory(at: parent, withIntermediateDirectories: true)
        let staging = parent.appendingPathComponent(".clouddrive-download-" + UUID().uuidString)
        defer { try? fm.removeItem(at: staging) }
        let tag = try NASFileTransaction.snapshot(source, to: staging, maximumBytes: maximum, expected: expected, progress: progress)
        try NASFileTransaction.publish(staging, to: destination, noReplace: false)
        progress(1)
        return tag
    }

    public func downloadRange(path: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        guard range.lowerBound >= 0, range.upperBound < Int64.max, range.upperBound - range.lowerBound < 32*1024*1024 else { throw StorageError.invalidOperation }
        let snapshot = fileManager.temporaryDirectory.appendingPathComponent("mounted-range-" + UUID().uuidString)
        defer { try? fileManager.removeItem(at: snapshot) }
        // Honest fallback: hash and verify complete revision before returning a range.
        _ = try await downloadFile(path: path, to: snapshot, expectedETag: expectedETag, progress: {_ in})
        let handle = try FileHandle(forReadingFrom: snapshot)
        defer { try? handle.close() }
        try handle.seek(toOffset: UInt64(range.lowerBound))
        return try handle.read(upToCount: Int(range.upperBound - range.lowerBound + 1)) ?? Data()
    }

    public func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        _ = try await uploadFile(localURL: localURL, to: remotePath, mode: .forceOverwrite, progress: progress)
    }

    @discardableResult
    public func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        try await AsyncConcurrencyLimiter.storageUploads.withPermit {
            try self.uploadUnbounded(localURL: localURL, to: remotePath, mode: mode, progress: progress)
        }
    }

    private func uploadUnbounded(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) throws -> String? {
        let root = try resolveMountURL(for: "/")
        let destination = try resolveMountURL(for: remotePath)
        guard destination.path != root.path else { throw StorageError.invalidOperation }
        return try withMountedMutation(dataRoot: root) { transaction in
            let parent = destination.deletingLastPathComponent()
            try requireNoMountedLegacyAncestors(parent, dataRoot: root)
            try fileManager.createDirectory(at: parent, withIntermediateDirectories: true)
            let ownedStage = transaction.appendingPathComponent("upload-" + UUID().uuidString)
            try fileManager.createDirectory(at: ownedStage, withIntermediateDirectories: false)
            let stage = ownedStage.appendingPathComponent("payload")
            var publicationAttempted = false
            defer {
                if !publicationAttempted {
                    try? fileManager.removeItem(at: stage)
                    try? fileManager.removeItem(at: ownedStage)
                }
            }
            let stagedRevision = try NASFileTransaction.snapshot(localURL, to: stage, maximumBytes: nil, expected: nil, progress: progress)
            // Compare under NAS-side lease immediately before publication.
            let existing = try NASFileTransaction.statItem(destination)
            let exclusive: Bool
            switch mode {
            case .createIfAbsent:
                guard existing == nil else { throw StorageError.serverError(statusCode: 412, message: "Mounted storage target exists") }
                exclusive = true
            case .replace(let expected):
                guard existing != nil else { throw StorageError.serverError(statusCode: 412, message: "Mounted storage target absent") }
                try NASFileTransaction.validateRevision(destination, expected: expected)
                exclusive = false
            case .forceOverwrite:
                if let existing, !NASFileTransaction.regular(existing) { throw StorageError.invalidOperation }
                exclusive = existing == nil
            }
            publicationAttempted = true
            do { try NASFileTransaction.publish(stage, to: destination, noReplace: exclusive, cooperatingLease: true) }
            catch { throw StorageError.indeterminateMutation("Mounted NAS upload publication not confirmed") }
            // Remove only an empty owned directory after confirmed publication.
            if (try? fileManager.contentsOfDirectory(atPath: ownedStage.path).isEmpty) == true { try? fileManager.removeItem(at: ownedStage) }
            guard try makeETag(for: destination) == stagedRevision else { throw StorageError.indeterminateMutation("Mounted storage published revision not verified") }
            progress(1)
            return stagedRevision
        }
    }
}
