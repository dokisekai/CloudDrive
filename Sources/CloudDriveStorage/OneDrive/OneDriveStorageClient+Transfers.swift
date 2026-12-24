import Foundation
import CloudDriveContracts
import CloudDriveSupport

extension OneDriveStorageClient {
    private struct UploadSession: Decodable { let uploadUrl: String }
    private struct UploadStatus: Decodable { let nextExpectedRanges: [String] }

    public func downloadFile(path: String, to destinationURL: URL,
                             progress: @escaping (Double) -> Void) async throws {
        _ = try await downloadFile(path: path, to: destinationURL, expectedETag: nil, progress: progress)
    }

    public func downloadFile(path: String, to destinationURL: URL, expectedETag: String?,
                             progress: @escaping (Double) -> Void) async throws -> String? {
        try await downloadLatest(path: path, destination: destinationURL, expectedETag: expectedETag,
                                 maximumBytes: nil, progress: progress)
    }

    public func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64,
                             progress: @escaping (Double) -> Void) async throws -> String? {
        try await downloadLatest(path: path, destination: destinationURL, expectedETag: expectedETag,
                                 maximumBytes: maximumBytes, progress: progress)
    }

    private func downloadedBytes(path: String, range: ClosedRange<Int64>? = nil, maximumBytes: Int64?,
                                 progress: @escaping (Double) -> Void) async throws -> (URL, HTTPURLResponse, Int64) {
        try await AsyncConcurrencyLimiter.storageDownloads.withPermit {
            try await self.downloadedBytesUnbounded(path: path, range: range, maximumBytes: maximumBytes, progress: progress)
        }
    }

    private func downloadedBytesUnbounded(path: String, range: ClosedRange<Int64>? = nil, maximumBytes: Int64?,
                                 progress: @escaping (Double) -> Void) async throws -> (URL, HTTPURLResponse, Int64) {
        let item = try await metadata(physicalParts(path), includeDownloadURL: true)
        guard item.file != nil, let size = item.size, size >= 0,
              let downloadURL = item.downloadURL else {
            throw StorageError.invalidOperation
        }
        if range == nil, let maximumBytes, (maximumBytes < 0 || size > maximumBytes) {
            throw StorageError.invalidOperation
        }
        // Signed transfer URLs are server-supplied and short-lived. Pass no
        // OAuth bearer or cookies; redirects are rejected by the coordinator.
        var request = try Self.signedRequest(Self.requireHTTPS(URL(string: downloadURL)))
        if let range {
            request.setValue("bytes=\(range.lowerBound)-\(range.upperBound)", forHTTPHeaderField: "Range")
        }
        let (temporary, raw): (URL, URLResponse)
        do {
            (temporary, raw) = try await downloadCoordinator.download(session: downloadSession,
                request: request, maximumBytes: maximumBytes ?? (range == nil ? size : nil), progress: progress)
        } catch {
            if Task.isCancelled { throw CancellationError() }
            // URLError can carry the complete preauthenticated URL.
            throw StorageError.networkError("OneDrive download did not complete")
        }
        do {
            guard let http = raw as? HTTPURLResponse else {
                throw StorageError.networkError("Invalid OneDrive download response")
            }
            if range != nil && http.statusCode == 200 {
                throw StorageError.notSupported("OneDrive server ignored byte range")
            }
            try Self.checkStatus(http, accepted: [range == nil ? 200 : 206])
            guard http.value(forHTTPHeaderField: "Content-Encoding")?.lowercased() ?? "identity" == "identity" else {
                throw StorageError.invalidOperation
            }
            return (temporary, http, size)
        } catch {
            try? FileManager.default.removeItem(at: temporary)
            throw error
        }
    }

    private func downloadLatest(path: String, destination: URL, expectedETag: String?, maximumBytes: Int64?,
                                progress: @escaping (Double) -> Void) async throws -> String? {
        // Graph documents If-None-Match for /content, not a positive-match
        // revision constraint for the CDN. Do not pretend a preflight and
        // subsequent download of a mutable item are a revision-pinned read.
        guard expectedETag == nil else {
            throw StorageError.notSupported("OneDrive revision-pinned download is not qualified")
        }
        let (temporary, http, size) = try await downloadedBytes(path: path, maximumBytes: maximumBytes, progress: progress)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let bytes = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? -1
        guard bytes >= 0, Int64(bytes) == size,
              maximumBytes.map({ Int64(bytes) <= $0 }) ?? true,
              http.value(forHTTPHeaderField: "Content-Length").map({ Int64($0) == Int64(bytes) }) ?? true else {
            throw StorageError.invalidOperation
        }
        try Task.checkCancellation()
        let fm = FileManager.default
        try fm.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        let stage = destination.deletingLastPathComponent().appendingPathComponent(".clouddrive_onedrive_" + UUID().uuidString)
        defer { try? fm.removeItem(at: stage) }
        do { try fm.moveItem(at: temporary, to: stage) }
        catch { try fm.copyItem(at: temporary, to: stage) }
        try Task.checkCancellation()
        if fm.fileExists(atPath: destination.path) { _ = try fm.replaceItemAt(destination, withItemAt: stage) }
        else { try fm.moveItem(at: stage, to: destination) }
        progress(1)
        // A signed CDN response ETag is not necessarily the Graph driveItem ETag.
        return nil
    }

    public func downloadRange(path: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        guard expectedETag == nil else {
            throw StorageError.notSupported("OneDrive revision-pinned range is not qualified")
        }
        guard range.lowerBound >= 0, range.upperBound < Int64.max,
              range.upperBound - range.lowerBound < 32 * 1024 * 1024 else {
            throw StorageError.invalidOperation
        }
        let length = range.upperBound - range.lowerBound + 1
        let (temporary, http, size) = try await downloadedBytes(path: path, range: range, maximumBytes: length, progress: { _ in })
        defer { try? FileManager.default.removeItem(at: temporary) }
        guard let contentRange = http.value(forHTTPHeaderField: "Content-Range"), contentRange.hasPrefix("bytes "),
              size > range.lowerBound else { throw StorageError.invalidOperation }
        let end = min(range.upperBound, size - 1)
        guard contentRange == "bytes \(range.lowerBound)-\(end)/\(size)",
              let count = try temporary.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              Int64(count) == end - range.lowerBound + 1 else { throw StorageError.invalidOperation }
        try Task.checkCancellation()
        return try Data(contentsOf: temporary)
    }

    public func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        _ = try await uploadFile(localURL: localURL, to: remotePath, mode: .createIfAbsent, progress: progress)
    }

    @discardableResult
    public func uploadFile(localURL: URL, to remotePath: String, expectedETag: String?,
                           progress: @escaping (Double) -> Void) async throws -> String? {
        try await uploadFile(localURL: localURL, to: remotePath,
                             mode: expectedETag.map { .replace(expectedETag: $0) } ?? .createIfAbsent,
                             progress: progress)
    }

    @discardableResult
    public func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode,
                           progress: @escaping (Double) -> Void) async throws -> String? {
        try await AsyncConcurrencyLimiter.storageUploads.withPermit {
            try await self.uploadUnbounded(localURL: localURL, to: remotePath, mode: mode, progress: progress)
        }
    }

    private func uploadUnbounded(localURL: URL, to remotePath: String, mode: StorageWriteMode,
                           progress: @escaping (Double) -> Void) async throws -> String? {
        let behavior: String
        switch mode {
        case .createIfAbsent: behavior = "fail"
        case .forceOverwrite: behavior = "replace"
        case .replace:
            // Microsoft's If-Match promise is at session initiation, not the
            // final byte commit. A remote change during upload could otherwise
            // silently be overwritten. Block this rather than simulate safety.
            throw StorageError.notSupported("OneDrive conditional replacement at final commit is not qualified")
        }
        let logical = try Self.components(remotePath)
        guard let name = logical.last else { throw StorageError.invalidOperation }
        let values = try localURL.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink != true, let rawSize = values.fileSize,
              rawSize >= 0, Int64(rawSize) <= (capabilities.maxUploadFileSize ?? Int64.max) else {
            throw StorageError.invalidOperation
        }
        let size = Int64(rawSize)
        let parent = try await metadata(physicalParts(Self.logicalPath(Array(logical.dropLast()))))
        guard parent.folder != nil else { throw StorageError.invalidOperation }
        // The destination address uses the resolved parent ID, not a path
        // that could silently point to a replacement folder during transfer.
        let destination = Self.itemAddress(parent.id) + ":/" + Self.encode(name) + ":"
        progress(0)
        if size == 0 {
            // Graph's driveItem metadata contract defines conflictBehavior on
            // PUT. Zero-byte files cannot carry a valid Content-Range.
            var request = try await graphRequest(Self.graphURL(destination + "/content?%40microsoft.graph.conflictBehavior=" + behavior), method: "PUT")
            request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data()
            if mode == .createIfAbsent { request.setValue("*", forHTTPHeaderField: "If-None-Match") }
            do {
                let (data, http) = try await response(request, accepted: [200, 201])
                guard mode != .createIfAbsent || http.statusCode == 201 else {
                    throw StorageError.indeterminateMutation("OneDrive create-only did not return a creation receipt")
                }
                let revision = try verifiedUploadReply(data, name: name, size: size, parentID: parent.id)
                progress(1)
                return revision
            } catch {
                if StorageContentVerification.isDefinitiveUploadRejection(error) { throw error }
                throw StorageUploadAttemptError(underlying: error)
            }
        }

        let body = try JSONSerialization.data(withJSONObject: [
            "item": ["@microsoft.graph.conflictBehavior": behavior, "name": name]
        ])
        let request = try await graphRequest(Self.graphURL(destination + "/createUploadSession"), method: "POST", body: body)
        let (data, _) = try await response(request)
        let created = try Self.decode(UploadSession.self, data)
        let uploadURL = try Self.requireHTTPS(URL(string: created.uploadUrl))
        // 10 MiB is divisible by Graph's required 320 KiB fragment multiple.
        let chunkSize = 10 * 1024 * 1024
        let handle = try FileHandle(forReadingFrom: localURL)
        defer { try? handle.close() }
        var offset: Int64 = 0
        do {
            while offset < size {
                try Task.checkCancellation()
                let count = Int(min(Int64(chunkSize), size - offset))
                guard let bytes = try handle.read(upToCount: count), bytes.count == count else {
                    throw StorageError.fileSystemError("OneDrive upload source changed")
                }
                var chunk = try Self.signedRequest(uploadURL, method: "PUT")
                chunk.httpBody = bytes
                chunk.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
                chunk.setValue(String(count), forHTTPHeaderField: "Content-Length")
                let end = offset + Int64(count)
                chunk.setValue("bytes \(offset)-\(end - 1)/\(size)", forHTTPHeaderField: "Content-Range")
                let (reply, http) = try await response(chunk, accepted: [200, 201, 202])
                if http.statusCode == 202 {
                    let status = try Self.decode(UploadStatus.self, reply)
                    guard end < size, let first = status.nextExpectedRanges.first,
                          first.split(separator: "-", omittingEmptySubsequences: false).first.flatMap({ Int64($0) }) == end else {
                        throw StorageError.indeterminateMutation("Unexpected OneDrive upload continuation")
                    }
                    offset = end
                    progress(min(0.999, Double(offset) / Double(size)))
                    continue
                }
                guard mode != .createIfAbsent || http.statusCode == 201 else {
                    throw StorageError.indeterminateMutation("OneDrive create-only did not return a creation receipt")
                }
                guard end == size else {
                    throw StorageError.indeterminateMutation("OneDrive reported completion before final fragment")
                }
                let revision = try verifiedUploadReply(reply, name: name, size: size, parentID: parent.id)
                progress(1)
                return revision
            }
        } catch {
            // Do not retry or silently create a new upload session after an
            // ambiguous commit. WAL must distinguish a sent attempt. Preserve
            // definitive Graph 4xx conflicts/throttling without losing the code.
            if StorageContentVerification.isDefinitiveUploadRejection(error) { throw error }
            throw StorageUploadAttemptError(underlying: error)
        }
        throw StorageError.indeterminateMutation("OneDrive upload did not produce final item metadata")
    }

    private func verifiedUploadReply(_ data: Data, name: String, size: Int64, parentID: String) throws -> String? {
        let item = try Self.decode(Item.self, data)
        guard item.file != nil, item.folder == nil, item.remoteItem == nil,
              item.size == size, item.name.utf8.elementsEqual(name.utf8), item.parentReference?.id.map({ $0 == parentID }) ?? true else {
            throw StorageError.indeterminateMutation("Unexpected OneDrive upload result")
        }
        return item.revision
    }

    public func copy(from sourcePath: String, to destinationPath: String) async throws {
        _ = try await copyRaw(from: sourcePath, to: destinationPath)
    }

    private func copyRaw(from sourcePath: String, to destinationPath: String) async throws -> String? {
        let source = try Self.components(sourcePath), target = try Self.components(destinationPath)
        guard !source.isEmpty, !target.isEmpty,
              !Self.isSameOrDescendant(target, of: source) else { throw StorageError.invalidOperation }
        let item = try await metadata(physicalParts(sourcePath))
        guard try await existing(physicalParts(destinationPath)) == nil else {
            throw StorageError.serverError(statusCode: 412, message: "OneDrive copy destination already exists")
        }
        if item.folder != nil {
            // List before creating the target so an inaccessible source doesn't
            // leave a spurious empty destination. Exclusive creation avoids
            // merging the copy into any preexisting directory.
            let children = try await listDirectory(path: sourcePath)
            let latest = try await metadata(physicalParts(sourcePath))
            guard latest.id == item.id, latest.revision == item.revision else {
                throw StorageError.serverError(statusCode: 412, message: "OneDrive copy source directory changed")
            }
            try await createFolder(physicalParts(destinationPath), exclusive: true)
            do {
                for child in children {
                    _ = try await copyRaw(from: child.path, to: Self.logicalPath(target + [child.displayName]))
                }
                let settled = try await metadata(physicalParts(sourcePath))
                guard settled.id == item.id, settled.revision == item.revision else {
                    throw StorageError.indeterminateMutation("OneDrive copy source directory changed")
                }
            } catch {
                // Raw recursive copy is not atomic. Never report a simple
                // rejection after publishing parts of a directory tree, nor
                // blindly clean up a potentially changed destination.
                throw StorageError.indeterminateMutation("OneDrive directory copy may be partial")
            }
            return nil
        }
        let stage = FileManager.default.temporaryDirectory.appendingPathComponent("onedrive-copy-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: stage) }
        try await downloadFile(path: sourcePath, to: stage) { _ in }
        // The CDN read is not revision-pinned. A changed source identity or
        // observed revision is grounds to stop, not proof of immutable bytes.
        let latest = try await metadata(physicalParts(sourcePath))
        guard latest.id == item.id, latest.revision == item.revision else {
            throw StorageError.serverError(statusCode: 412, message: "OneDrive copy source changed")
        }
        return try await uploadFile(localURL: stage, to: destinationPath, mode: .createIfAbsent) { _ in }
    }

    public func copy(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? {
        guard expectedETag == nil else {
            throw StorageError.notSupported("OneDrive conditional copy replacement is not qualified")
        }
        return try await copyRaw(from: sourcePath, to: destinationPath)
    }

    public func copyVerifiedSource(from sourcePath: String, to destinationPath: String, sourceETag: String?) async throws -> String? {
        throw StorageError.notSupported("OneDrive revision-pinned copy is not qualified")
    }
}
