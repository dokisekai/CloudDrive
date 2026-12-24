import Foundation

/// Immutable target-slot evidence from the VFS owner table. The Sync journal
/// still has to bind each token to its exact accepted deletion and wait for
/// verified completion before any remote mutation.
public struct ManagedFileSlotHiddenOwnerProof: Codable, Equatable, Sendable {
    public let objectId: String
    public let stableId: String
    public let acceptedDeleteToken: String
    public let canonicalRemotePath: String

    public init(objectId: String, stableId: String, acceptedDeleteToken: String, canonicalRemotePath: String) {
        self.objectId = objectId
        self.stableId = stableId
        self.acceptedDeleteToken = acceptedDeleteToken
        self.canonicalRemotePath = canonicalRemotePath
    }
}
