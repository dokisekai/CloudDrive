import Foundation

/// Stable, non-secret error classification retained in the durable proof queue.
/// Directory identity is independent of legacy Finder timestamp versions.
public enum SingleWriterDeletionFailure {
    public static let structureReason = "Encrypted directory structure cannot be authenticated; remaining contents retained"
    public static let structureError = StorageError.indeterminateMutation(structureReason)

    public static func isStructureMessage(_ message: String?) -> Bool {
        guard let message else { return false }
        let canonical = structureError.localizedDescription
        return message == canonical || message == "[delete-proof-required] " + canonical
    }

    /// A pinned read of structural metadata can fail because the observed
    /// resource disappeared or changed. Neither proves a network outage nor
    /// authorizes deletion of the remaining tree.
    public static func isStructuralReadConflict(_ error: Error) -> Bool {
        guard let error = error as? StorageError else { return false }
        switch error {
        case .notFound: return true
        case .serverError(let status, _): return status == 404 || status == 412
        default: return false
        }
    }

    /// Only a transport failure or a lost DELETE response can use the shorter
    /// journal-aware verification interval. Structural/authentication failures
    /// and unexpected children retain the original conservative delay.
    public static func isTransientProofError(_ error: Error) -> Bool {
        if error is URLError { return true }
        guard let error = error as? StorageError else { return false }
        switch error {
        case .networkError: return true
        case .indeterminateMutation(let reason): return reason == "Delete outcome unverified; absence proof required"
        case .serverError(let status, _): return status >= 500 || status == 408 || status == 429
        default: return false
        }
    }
}

/// Only one directory level is discovered at a time. A node's canonical
/// encrypted location and directory UUID are immutable after registration.
/// A later online listing must resolve the current directory pointer instead
/// of treating the reusable encrypted entry path as an identity.
public struct SingleWriterDeleteNode: Codable, Equatable, Sendable {
    public let name: String
    public let parentId: String
    public let entryPath: String
    public let directoryId: String?
    public init(name: String, parentId: String, entryPath: String, directoryId: String?) {
        self.name = name; self.parentId = parentId; self.entryPath = entryPath; self.directoryId = directoryId
    }
}

public struct SingleWriterDeleteAction: Codable, Equatable, Sendable {
    public let path: String
    public let isDirectory: Bool
    /// Only used if a previously dispatched action needs recovery.
    public let observedRevision: String?
    public init(path: String, isDirectory: Bool, observedRevision: String? = nil) {
        self.path = path; self.isDirectory = isDirectory; self.observedRevision = observedRevision
    }
}

public struct SingleWriterDeleteFrame: Codable, Equatable, Sendable {
    public let node: SingleWriterDeleteNode
    public let children: [SingleWriterDeleteNode]
    public let actions: [SingleWriterDeleteAction]
    public init(node: SingleWriterDeleteNode, children: [SingleWriterDeleteNode], actions: [SingleWriterDeleteAction]) {
        self.node = node; self.children = children; self.actions = actions
    }
}

public protocol SingleWriterDirectoryTraversalVaultAccess: DirectorySnapshotVaultAccess {
    func prepareSingleWriterDeleteFrame(node: SingleWriterDeleteNode,
        allowedLegacyParents: Set<String>, requireBackup: Bool) async throws -> SingleWriterDeleteFrame
}
