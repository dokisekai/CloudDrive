import Foundation
import CloudDriveContracts

extension S3StorageClient {
    /// Capture exact members, including strong object versions, before
    /// a multi-object operation. S3 has no atomic directory transaction.
    func snapshotPrefix(_ path: String) async throws -> [StorageResource] {
        var members: [StorageResource] = []
        var visited = Set<String>()
        func visit(_ prefix: String, depth: Int) async throws {
            guard depth <= 128, visited.insert(prefix).inserted else { throw StorageError.invalidOperation }
            for item in try await listDirectory(path: prefix) {
                try Task.checkCancellation()
                let clean = "/" + prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/"
                guard item.path.hasPrefix(clean), item.path != clean,
                      members.count < 100_000 else { throw StorageError.invalidOperation }
                members.append(item)
                if item.isDirectory { try await visit(item.path, depth: depth + 1) }
                else { _ = try StorageContentVerification.mutationETag(item.etag, required: true) }
            }
        }
        try await visit(path, depth: 0)
        return members
    }
    public func removeEmptyDirectory(path: String, stagingPath: String) async throws {
        if try await exists(path: path) { try await deleteEmptyMarker(path) }
    }
    func deleteEmptyMarker(_ path: String) async throws {
        guard try await listDirectory(path: path).isEmpty else {
            throw StorageError.serverError(statusCode: 409, message: "S3 directory gained new content")
        }
        let key = resolveKey(path, isDirectory: true)
        let (url, host) = try buildURL(key: key)
        var head = URLRequest(url: url); head.httpMethod = "HEAD"; signRequest(&head, host: host)
        let (_, response) = try await boundedResponse(for: head)
        guard let http = response as? HTTPURLResponse else { throw StorageError.networkError("Invalid S3 marker response") }
        if http.statusCode == 404 { return }
        guard http.statusCode == 200, http.value(forHTTPHeaderField: "Content-Length") == "0",
              let tag = try StorageContentVerification.mutationETag(http.value(forHTTPHeaderField: "ETag"), required: true) else {
            throw StorageError.serverError(statusCode: 412, message: "Empty S3 marker has no verified revision")
        }
        var req = URLRequest(url: url); req.httpMethod = "DELETE"; req.setValue(tag, forHTTPHeaderField: "If-Match"); signRequest(&req, host: host)
        let (_, deletion) = try await boundedResponse(for: req)
        guard let d = deletion as? HTTPURLResponse, (200...299).contains(d.statusCode) else {
            throw StorageError.indeterminateMutation("S3 directory marker deletion unverified")
        }
    }
    func copyPrefix(from source: String, to destination: String, captured: [StorageResource]? = nil) async throws {
        let src = "/" + source.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let dst = "/" + destination.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard src != "/", dst != "/", dst != src, !dst.hasPrefix(src + "/"),
              try await !exists(path: dst) else { throw StorageError.serverError(statusCode: 412, message: "S3 directory target exists or is unsafe") }
        let members: [StorageResource]
        if let captured { members = captured } else { members = try await snapshotPrefix(src) }
        try await createDirectoryMarker(path: dst, exclusive: true)
        do {
            for item in members {
                let target = dst + String(item.path.dropFirst(src.count))
                if item.isDirectory { try await createDirectory(path: target) }
                else {
                    guard let revision = item.etag, let current = try await remoteFileProbe(path: item.path), current.etag == revision else {
                        throw StorageError.serverError(statusCode: 412, message: "S3 source object changed")
                    }
                    _ = try await copyPinnedObject(from: item.path, to: target, revision: revision, size: current.size, mode: .createIfAbsent)
                }
            }
        } catch { throw StorageError.indeterminateMutation("S3 prefix copy is non-atomic; completed copies are retained. Reconcile before retry.") }
    }
}
