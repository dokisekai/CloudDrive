import Foundation

/// The content request has been handed to the backend. Lower layers use this
/// boundary only after local validation/encryption, so workers can distinguish
/// an ambiguous remote attempt from a failure that happened before any PUT.
public struct StorageUploadAttemptError: Error, LocalizedError {
    public let underlying: Error
    public init(underlying: Error) { self.underlying = underlying }
    public var errorDescription: String? { underlying.localizedDescription }
}

public enum StorageContentVerification {
    /// Compare every byte with bounded memory; metadata equality is not proof.
    public static func identical(_ left: URL, _ right: URL) throws -> Bool {
        let lhs = try FileHandle(forReadingFrom: left)
        let rhs = try FileHandle(forReadingFrom: right)
        defer { try? lhs.close(); try? rhs.close() }
        while true {
            try Task.checkCancellation()
            let a = try lhs.read(upToCount: 1024 * 1024) ?? Data()
            let b = try rhs.read(upToCount: 1024 * 1024) ?? Data()
            if a != b { return false }
            if a.isEmpty { return true }
        }
    }
    /// A collection deletion is an explicit whole-directory intent. Use a
    /// verified strong collection tag when available, without substituting a
    /// child pointer's tag or fabricating a strong tag from a weak one.
    public static func collectionDeletionETag(_ value: String?) -> String? {
        try? mutationETag(value, required: false)
    }

    /// Managed moves must use the original confirmed generation, not silently
    /// adopt a newer remote observation. Old metadata can retain a bare ETag:
    /// use the wire-format observation only when it denotes that exact same
    /// strong revision. Never manufacture a validator from bare/weak text alone.
    public static func managedMoveBaseline(accepted: String?, observed: String?) -> String? {
        if let strong = try? mutationETag(accepted, required: true) { return strong }
        guard let accepted, let observed = try? mutationETag(observed, required: true),
              ContentRevision.sameStrongETag(accepted, observed) else { return nil }
        return observed
    }

    public static func mutationETag(_ value: String?, required: Bool) throws -> String? {
        guard let value else {
            if required { throw StorageError.serverError(statusCode: 412, message: "Mutation has no verified remote revision") }
            return nil
        }
        let tag = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tag.count >= 2, tag.first == "\"", tag.last == "\"",
              !tag.dropFirst().dropLast().contains("\""),
              !tag.unicodeScalars.contains(where: { $0.value < 0x21 || $0.value == 0x7f }) else {
            throw StorageError.serverError(statusCode: 412, message: "Mutation requires a strong remote revision")
        }
        return tag
    }

    /// Under the vault's single-writer rule, independently observe the current
    /// resource before every basic DELETE and prove absence afterwards. Do not
    /// bypass the preflight merely because a provider advertises revision-aware
    /// writes: that does not establish that its DELETE honors If-Match.
    /// This does not promise atomicity against a simultaneous external writer.
    public static func deleteSingleWriterResource(storage: any StorageClient, path: String,
                                                   expectedETag: String?, isDirectory: Bool) async throws {
        func current() async throws -> StorageResource? {
            do { return try await storage.currentResource(path: path) }
            catch StorageError.notFound { return nil }
            catch StorageError.serverError(let code, _) where code == 404 { return nil }
        }
        guard let resource = try await current() else { return }
        guard resource.isDirectory == isDirectory else {
            throw StorageError.serverError(statusCode: 412, message: "Deletion resource type changed")
        }
        if let expectedETag {
            guard ContentRevision.sameStrongETag(resource.etag, expectedETag) else {
                throw StorageError.serverError(statusCode: 412, message: "Accepted deletion revision changed")
            }
        }
        if isDirectory, try await !storage.listDirectoryPhysicalMetadata(path: path).isEmpty {
            throw StorageError.indeterminateMutation("Delete requires an empty physical directory")
        }
        // Only explicitly qualified drivers require versioned file deletion.
        // Keep WebDAV's verified basic DELETE; never substitute a newly observed
        // revision for the accepted one on a conditional driver.
        let requiredRevision = !isDirectory && storage.requiresVersionedFileDelete
            ? try mutationETag(expectedETag, required: true) : nil
        do {
            if let requiredRevision {
                try await storage.delete(path: path, expectedETag: requiredRevision)
            } else {
                try await storage.delete(path: path)
            }
        }
        catch StorageError.notFound { }
        catch StorageError.serverError(let code, _) where code == 404 { }
        catch {
            if deletionOutcomeIsUncertain(error) {
                throw StorageError.indeterminateMutation("Delete outcome unverified; absence proof required")
            }
            throw error
        }
        guard try await current() == nil else {
            throw StorageError.indeterminateMutation("Deleted resource remains present; absence proof required")
        }
    }

    public static func deletionOutcomeIsUncertain(_ error: Error) -> Bool {
        if error is URLError || error is CancellationError { return true }
        if let storage = error as? StorageError {
            switch storage {
            case .networkError, .indeterminateMutation: return true
            case .serverError(let code, _): return code >= 500
            default: return false
            }
        }
        return false
    }

    public static func isDefinitiveUploadRejection(_ error: Error) -> Bool {
        if let error = error as? StorageError {
            switch error {
            case .serverError(let code, _): return (400...499).contains(code) && code != 408
            case .authenticationFailed, .permissionDenied, .notFound: return true
            default: return false
            }
        }
        return false
    }

    public static func mayHaveCommitted(_ error: Error) -> Bool {
        if let attempt = error as? StorageUploadAttemptError {
            return mayHaveCommitted(attempt.underlying)
        }
        if Task.isCancelled { return false }
        if let error = error as? URLError { return error.code != .cancelled }
        if let error = error as? StorageError {
            switch error {
            case .indeterminateMutation: return true
            case .serverError(let code, _): return code >= 500 || code == 408
            default: return false
            }
        }
        return false
    }
}

public extension StorageClient {
    func currentResource(path: String) async throws -> StorageResource? {
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        let resources = try await listDirectory(path: parent.isEmpty ? "/" : parent)
        let matches = resources.filter { $0.displayName == name }
        guard matches.count <= 1 else { throw StorageError.serverError(statusCode: 502, message: "Ambiguous revision snapshot") }
        return matches.first
    }
}
