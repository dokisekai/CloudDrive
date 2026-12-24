import Foundation

/// Captured at explicit directory deletion acceptance, while exact VFS owners
/// and parent links are still live under the namespace admission lease.
/// It is not a later remote listing or mutable queue presentation.
public struct AcceptedDirectoryDeleteEntry: Codable, Equatable, Sendable {
    public let objectId: String
    public let stableId: String
    public let parentId: String
    public let name: String
    public let isDirectory: Bool
    public let entryPath: String
    public let contentDirectoryPath: String?
    public let acceptedETag: String?
    public let localOnly: Bool
    public let predecessorOperationId: String?
    public init(objectId: String, stableId: String, parentId: String, name: String, isDirectory: Bool,
                entryPath: String, contentDirectoryPath: String?, acceptedETag: String?, localOnly: Bool = false,
                predecessorOperationId: String? = nil) {
        self.objectId = objectId; self.stableId = stableId; self.parentId = parentId; self.name = name
        self.isDirectory = isDirectory; self.entryPath = entryPath; self.contentDirectoryPath = contentDirectoryPath
        self.acceptedETag = acceptedETag; self.localOnly = localOnly; self.predecessorOperationId = predecessorOperationId
    }
}

/// Immutable prior-delete ownership. Excluded owners are never assigned
/// physical actions in the later root plan, even when the name has been reused.
public struct AcceptedDirectoryExcludedOwner: Codable, Equatable, Sendable {
    public let objectId,stableId,parentId,name,entryPath:String
    public let isDirectory:Bool
    public let priorDeleteOperationId,priorDeleteGenerationId:String
    public let priorDeleteSequence:Int64
    public let priorDeleteToken,priorDeleteRootId,priorDeleteRootStableId,priorDeleteRootPath:String
    public init(objectId:String,stableId:String,parentId:String,name:String,entryPath:String,isDirectory:Bool,
        priorDeleteOperationId:String,priorDeleteGenerationId:String,priorDeleteSequence:Int64,
        priorDeleteToken:String,priorDeleteRootId:String,priorDeleteRootStableId:String,priorDeleteRootPath:String) {
        self.objectId=objectId;self.stableId=stableId;self.parentId=parentId;self.name=name;self.entryPath=entryPath
        self.isDirectory=isDirectory;self.priorDeleteOperationId=priorDeleteOperationId;self.priorDeleteGenerationId=priorDeleteGenerationId
        self.priorDeleteSequence=priorDeleteSequence;self.priorDeleteToken=priorDeleteToken;self.priorDeleteRootId=priorDeleteRootId
        self.priorDeleteRootStableId=priorDeleteRootStableId;self.priorDeleteRootPath=priorDeleteRootPath
    }
}

public struct AcceptedDirectoryDeleteSnapshot: Codable, Equatable, Sendable {
    public let vaultId: String
    public let root: AcceptedDirectoryDeleteEntry
    public let children: [AcceptedDirectoryDeleteEntry]
    /// Only the VFS capture/format implementation can establish completeness.
    /// Offline partial listings must never be treated as an exhaustive tree.
    public let snapshotComplete: Bool
    public let excludedOwners: [AcceptedDirectoryExcludedOwner]?
    public init(vaultId: String, root: AcceptedDirectoryDeleteEntry, children: [AcceptedDirectoryDeleteEntry], snapshotComplete: Bool, excludedOwners: [AcceptedDirectoryExcludedOwner]? = nil) {
        self.vaultId = vaultId; self.root = root; self.children = children; self.snapshotComplete = snapshotComplete; self.excludedOwners = excludedOwners
    }
    public var entries: [AcceptedDirectoryDeleteEntry] { [root] + children }
}

/// Ordered, format-verified physical actions for one accepted directory entry.
/// A member action is an exact strong-revision conditional file unlink; an
/// empty collection action must use the protocol's safe nonrecursive removal.
public struct AcceptedDirectoryPhysicalDeleteAction: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable { case member, emptyCollection }
    public let kind: Kind
    public let path: String
    public let etag: String?
    public let stagePath: String?
    public let externalStageUnused: Bool?
    public let role: String
    public init(kind: Kind, path: String, etag: String? = nil, stagePath: String? = nil,
                externalStageUnused: Bool? = nil, role: String) {
        self.kind = kind; self.path = path; self.etag = etag; self.stagePath = stagePath
        self.externalStageUnused = externalStageUnused; self.role = role
    }
}

public struct AcceptedDirectoryPhysicalDeleteProof: Codable, Equatable, Sendable {
    public let objectId: String
    public let stableId: String
    public let actions: [AcceptedDirectoryPhysicalDeleteAction]
    public init(objectId: String, stableId: String, actions: [AcceptedDirectoryPhysicalDeleteAction]) {
        self.objectId = objectId; self.stableId = stableId; self.actions = actions
    }
}

/// Opt-in bridge. A vault unable to prove/hide the complete accepted namespace
/// must not create a new durable snapshot or silently fall back to path recursion.
public protocol DirectorySnapshotVaultAccess: SyncVaultAccess {
    func validateSettledDirectoryDeleteSnapshot(_ snapshot: AcceptedDirectoryDeleteSnapshot) throws
    func hideAcceptedDirectoryDeletion(snapshot: AcceptedDirectoryDeleteSnapshot, acceptanceToken: String) throws
    func validateHiddenDirectoryDeletion(snapshot: AcceptedDirectoryDeleteSnapshot, acceptanceToken: String) throws
    func retireAcceptedDirectoryDeletion(snapshot: AcceptedDirectoryDeleteSnapshot, acceptanceToken: String) throws
    func prepareSettledDirectoryDeletePhysicalProofs(snapshot: AcceptedDirectoryDeleteSnapshot, operationId: String) async throws -> [AcceptedDirectoryPhysicalDeleteProof]
    func prepareAcceptedDirectoryPhysicalDeleteProof(entry: AcceptedDirectoryDeleteEntry, operationId: String) async throws -> AcceptedDirectoryPhysicalDeleteProof
    /// Release the exact retired overlay only after journaled cancellation.
    func releaseRestoredDirectoryDeletion(snapshot: AcceptedDirectoryDeleteSnapshot, acceptanceToken: String) throws
}

public extension DirectorySnapshotVaultAccess {
    func releaseRestoredDirectoryDeletion(snapshot: AcceptedDirectoryDeleteSnapshot, acceptanceToken: String) throws {
        throw StorageError.notSupported("Directory conflict restoration unavailable")
    }
    /// Compatibility for isolated proof fixtures. Real encrypted format adapters
    /// must override this to verify complete physical membership before admission.
    func prepareSettledDirectoryDeletePhysicalProofs(snapshot: AcceptedDirectoryDeleteSnapshot, operationId: String) async throws -> [AcceptedDirectoryPhysicalDeleteProof] {
        var proofs: [AcceptedDirectoryPhysicalDeleteProof] = []
        for entry in snapshot.entries {
            proofs.append(try await prepareAcceptedDirectoryPhysicalDeleteProof(entry: entry, operationId: operationId))
        }
        return proofs
    }
}
