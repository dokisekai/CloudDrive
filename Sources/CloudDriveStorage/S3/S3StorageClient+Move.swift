import Foundation
import CloudDriveContracts

extension S3StorageClient {
    public var supportsSourceScopedDirectoryMovePlan: Bool { true }
    /// S3 has no atomic MOVE. A conditional, source-scoped lease outside the
    /// vault lets cooperating clients resume the same pointer migration, while
    /// a different destination cannot create a second live directory link.
    public func prepareDirectoryPointerMove(from source: String, to destination: String, expectedETag: String,
                                            transactionPath: String) async throws {
        _ = try await acquireDirectoryPointerPlan(from: source, to: destination, expectedETag: expectedETag,
                                                transactionPath: transactionPath)
    }

    private func acquireDirectoryPointerPlan(from source: String, to destination: String, expectedETag: String,
                                             transactionPath: String) async throws -> (String, Bool) {
        guard let revision = ContentRevision.canonicalStrongETag(expectedETag) else {
            throw StorageError.serverError(statusCode: 412, message: "S3 directory pointer requires strong revision")
        }
        let data = try JSONEncoder().encode([source, destination, revision])
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try data.write(to: temporary)
        var acquired = false
        if try await remoteFileProbe(path: transactionPath) == nil {
            guard try await remoteFileProbe(path: destination) == nil else {
                throw StorageError.serverError(statusCode: 412, message: "S3 directory pointer destination exists without a move plan")
            }
            do {
                _ = try await uploadFile(localURL: temporary, to: transactionPath, mode: .createIfAbsent) { _ in }
                acquired = true
            } catch let error as StorageError where error.isPreconditionFailure {
                // Check the exact persisted plan instead of stealing a lease.
            }
        }
        guard let leaseTag = try await verifyUploadedContent(localURL: temporary, remotePath: transactionPath),
              ContentRevision.canonicalStrongETag(leaseTag) != nil else {
            throw StorageError.serverError(statusCode: 423, message: "S3 directory pointer move has another active transaction")
        }
        guard let original = try await remoteFileProbe(path: source),
              ContentRevision.sameStrongETag(original.etag, revision) else {
            if acquired, try await remoteFileProbe(path: destination) == nil {
                try await delete(path: transactionPath, expectedETag: leaseTag)
            }
            throw StorageError.serverError(statusCode: 412, message: "S3 directory pointer changed")
        }
        return (leaseTag, acquired)
    }

    public func moveDirectoryPointer(from source: String, to destination: String, expectedETag: String,
                                     transactionPath: String) async throws {
        let (leaseTag, acquired) = try await acquireDirectoryPointerPlan(from: source, to: destination,
            expectedETag: expectedETag, transactionPath: transactionPath)
        guard let revision = ContentRevision.canonicalStrongETag(expectedETag) else { throw StorageError.invalidOperation }
        if try await remoteFileProbe(path: destination) != nil {
            if acquired {
                try await delete(path: transactionPath, expectedETag: leaseTag)
                throw StorageError.serverError(statusCode: 412, message: "S3 directory pointer destination exists")
            }
            // Only a persisted matching plan may finish a partially copied
            // pointer. Prove full bytes against the pinned original first.
            let snapshot = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: snapshot) }
            _ = try await downloadFile(path: source, to: snapshot, expectedETag: revision, maximumBytes: 64) { _ in }
            guard try await verifyUploadedContent(localURL: snapshot, remotePath: destination) != nil else {
                throw StorageError.indeterminateMutation("S3 directory pointer destination differs; both retained")
            }
            try await delete(path: source, expectedETag: revision)
        } else {
            _ = try await moveWithRevision(from: source, to: destination, expectedETag: revision)
        }
        guard try await remoteFileProbe(path: source) == nil,
              try await remoteFileProbe(path: destination) != nil else {
            throw StorageError.indeterminateMutation("S3 directory pointer migration not confirmed")
        }
        // The common layer must prove directory identity and finish old wrapper
        // cleanup before releasing this lease.
    }

    public func finishDirectoryPointerMove(from source: String, to destination: String,
                                           transactionPath: String) async throws {
        guard let lease = try await remoteFileProbe(path: transactionPath),
              let leaseTag = lease.etag else { return }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        _ = try await downloadFile(path: transactionPath, to: temporary, expectedETag: leaseTag,
                                   maximumBytes: 8192) { _ in }
        let plan = try JSONDecoder().decode([String].self, from: Data(contentsOf: temporary))
        guard plan.count == 3, plan[0] == source, plan[1] == destination,
              try await remoteFileProbe(path: source) == nil,
              try await remoteFileProbe(path: destination) != nil else {
            throw StorageError.indeterminateMutation("S3 directory pointer lease cannot be retired")
        }
        try await delete(path: transactionPath, expectedETag: leaseTag)
    }

    public func move(from sourcePath: String, to destinationPath: String) async throws {
        _ = try await moveWithRevision(from: sourcePath, to: destinationPath, expectedETag: nil)
    }
    public func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {
        _ = try await moveWithRevision(from: sourcePath, to: destinationPath, expectedETag: expectedETag)
    }
    public func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        guard sourcePath != destinationPath else { throw StorageError.invalidOperation }
        if let before = try await remoteFileProbe(path: sourcePath) {
            guard let revision = try StorageContentVerification.mutationETag(expectedETag, required: true), before.etag == revision else {
                throw StorageError.serverError(statusCode: 412, message: "S3 source revision unavailable or changed")
            }
            let tag = try await copyPinnedObject(from: sourcePath, to: destinationPath, revision: revision, size: before.size, mode: .createIfAbsent)
            do { try await delete(path: sourcePath, expectedETag: revision) }
            catch { throw StorageError.indeterminateMutation("S3 destination exists; source delete uncertain or rejected; reconcile before retry") }
            return tag
        }
        guard expectedETag == nil, try await exists(path: sourcePath) else { throw StorageError.notFound }
        let original = try await snapshotPrefix(sourcePath)
        try await copyPrefix(from: sourcePath, to: destinationPath, captured: original)
        // Verify the source tree is unchanged before deleting known members.
        let latest = try await snapshotPrefix(sourcePath)
        func signatures(_ values: [StorageResource]) -> [String] {
            values.map { "\($0.path.utf8.count):\($0.path)|\($0.isDirectory)|\($0.contentLength)|\($0.etag ?? "")" }.sorted()
        }
        guard signatures(original) == signatures(latest) else {
            throw StorageError.indeterminateMutation("S3 directory copied; source changed and retained")
        }
        do {
            for item in original.reversed() {
                if item.isDirectory { try await deleteEmptyMarker(item.path) }
                else { try await delete(path: item.path, expectedETag: item.etag) }
            }
            try await deleteEmptyMarker(sourcePath)
        } catch { throw StorageError.indeterminateMutation("S3 directory move is non-atomic; destination copied, source removal requires reconciliation") }
        return nil
    }
}
