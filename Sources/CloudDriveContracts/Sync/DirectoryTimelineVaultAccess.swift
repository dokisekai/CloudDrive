import Foundation

/// Experimental directory-specific admission and physical proof bridge.
/// The accepted UUID and stable identity are independent from the name slot.
public struct DirectoryDeletionAncestorPermit: Sendable {
    public let snapshot: AcceptedDirectoryDeleteSnapshot
    public let acceptanceToken: String
    public let operationId: String
    public let excludedRoot: AcceptedDirectoryExcludedOwner
    public init(snapshot:AcceptedDirectoryDeleteSnapshot,acceptanceToken:String,operationId:String,excludedRoot:AcceptedDirectoryExcludedOwner) {
        self.snapshot=snapshot;self.acceptanceToken=acceptanceToken;self.operationId=operationId;self.excludedRoot=excludedRoot
    }
}

public struct DirectoryDeletionPredecessorPermit: Sendable {
    public let snapshot: AcceptedDirectoryDeleteSnapshot
    public let acceptanceToken: String
    public let directoryDeleteOperationId: String
    public let operationId: String
    public let generationId: String
    public let objectId: String
    public let stableId: String
    public let targetPath: String
    public let priorMoveOperationId: String?
    public let acceptedMemberPath: String?
    public let excludedOwner: AcceptedDirectoryExcludedOwner?
    public let enclosingDeletes: [DirectoryDeletionAncestorPermit]
    public init(snapshot:AcceptedDirectoryDeleteSnapshot,acceptanceToken:String,directoryDeleteOperationId:String,
        operationId:String,generationId:String,objectId:String,stableId:String,targetPath:String,priorMoveOperationId:String?=nil,acceptedMemberPath:String?=nil,excludedOwner:AcceptedDirectoryExcludedOwner?=nil,enclosingDeletes:[DirectoryDeletionAncestorPermit]=[]) {
        self.snapshot=snapshot;self.acceptanceToken=acceptanceToken;self.directoryDeleteOperationId=directoryDeleteOperationId
        self.operationId=operationId;self.generationId=generationId;self.objectId=objectId;self.stableId=stableId;self.targetPath=targetPath
        self.priorMoveOperationId=priorMoveOperationId;self.acceptedMemberPath=acceptedMemberPath;self.excludedOwner=excludedOwner;self.enclosingDeletes=enclosingDeletes
    }
}

public struct DirectoryNamespaceMovePermit: Sendable {
    public let snapshot:AcceptedDirectoryDeleteSnapshot
    public let acceptanceToken:String
    public let deleteOperationId:String
    public let moveOperationId:String
    public let generationId:String
    public let objectId:String
    public let stableId:String
    public let sourcePath:String
    public let targetPath:String
    public let oldParentId:String
    public let newParentId:String
    public init(snapshot:AcceptedDirectoryDeleteSnapshot,acceptanceToken:String,deleteOperationId:String,moveOperationId:String,
        generationId:String,objectId:String,stableId:String,sourcePath:String,targetPath:String,oldParentId:String,newParentId:String) {
        self.snapshot=snapshot;self.acceptanceToken=acceptanceToken;self.deleteOperationId=deleteOperationId
        self.moveOperationId=moveOperationId;self.generationId=generationId;self.objectId=objectId;self.stableId=stableId
        self.sourcePath=sourcePath;self.targetPath=targetPath;self.oldParentId=oldParentId;self.newParentId=newParentId
    }
}

public protocol DirectoryTimelineVaultAccess: DirectorySnapshotVaultAccess {
    func registerDirectoryCreateAcceptance(metadata: FileMetadata, expectedStableId: String,
        acceptanceToken: String, priorDeleteToken: String?) throws -> String
    func registerDirectoryCreateAcceptance(metadata:FileMetadata,expectedStableId:String,
        acceptanceToken:String,priorDeleteToken:String?,priorMoveToken:String?) throws -> String
    func canonicalDirectoryEntryPath(name: String, parentId: String) throws -> String?
    func captureDirectoryCreationPhysicalReceipt(name: String, parentId: String, directoryId: String) async throws -> DirectoryCreationPhysicalReceipt
    func makeDirectoryCreationPlan(name:String,parentId:String,directoryId:String) throws -> DirectoryCreationPlan
    func reserveDirectoryCreationContent(_ plan:DirectoryCreationPlan) async throws
    func publishDirectoryCreationBackup(_ plan:DirectoryCreationPlan) async throws -> String
    func recoverDirectoryCreationBackup(_ plan:DirectoryCreationPlan) async throws -> String
    func reserveDirectoryCreationWrapper(_ plan:DirectoryCreationPlan) async throws
    func publishDirectoryCreationName(_ plan:DirectoryCreationPlan) async throws -> String?
    func publishDirectoryCreationPointer(_ plan:DirectoryCreationPlan,backupETag:String,nameETag:String?) async throws -> String
    func acquireDirectoryPredecessorAdmission(operation: SyncOperation, sourceStableId: String,
        permit: DirectoryDeletionPredecessorPermit) throws -> (any SyncNamespaceAdmission)?
    func prepareDirectoryDeletePhysicalProofs(snapshot: AcceptedDirectoryDeleteSnapshot, operationId: String,
        deferredObjectIDs: Set<String>, directoryCreationReceipts: [String: DirectoryCreationPhysicalReceipt]) async throws -> [AcceptedDirectoryPhysicalDeleteProof]
    func prepareDirectoryDeletePhysicalProofs(snapshot:AcceptedDirectoryDeleteSnapshot,operationId:String,
        deferredObjectIDs:Set<String>,directoryCreationReceipts:[String:DirectoryCreationPhysicalReceipt],
        additionalKnownEntryPaths:[String:Set<String>]) async throws -> [AcceptedDirectoryPhysicalDeleteProof]
    func acquireDirectoryDeletionMoveAdmission(operation:SyncOperation,sourceStableId:String,
        permit:DirectoryNamespaceMovePermit) throws -> (any SyncNamespaceAdmission)?
}

public extension DirectoryTimelineVaultAccess {
    func registerDirectoryCreateAcceptance(metadata:FileMetadata,expectedStableId:String,acceptanceToken:String,
        priorDeleteToken:String?,priorMoveToken:String?) throws -> String {
        guard priorMoveToken==nil else {throw StorageError.notSupported("Directory create prior MOVE proof unavailable")}
        return try registerDirectoryCreateAcceptance(metadata:metadata,expectedStableId:expectedStableId,
            acceptanceToken:acceptanceToken,priorDeleteToken:priorDeleteToken)
    }
}

public extension DirectoryTimelineVaultAccess {
    func prepareDirectoryDeletePhysicalProofs(snapshot:AcceptedDirectoryDeleteSnapshot,operationId:String,
        deferredObjectIDs:Set<String>,directoryCreationReceipts:[String:DirectoryCreationPhysicalReceipt],
        additionalKnownEntryPaths:[String:Set<String>]) async throws -> [AcceptedDirectoryPhysicalDeleteProof] {
        guard additionalKnownEntryPaths.isEmpty else {throw StorageError.notSupported("Directory MOVE path delta proof unavailable")}
        return try await prepareDirectoryDeletePhysicalProofs(snapshot:snapshot,operationId:operationId,
            deferredObjectIDs:deferredObjectIDs,directoryCreationReceipts:directoryCreationReceipts)
    }
    func acquireDirectoryDeletionMoveAdmission(operation:SyncOperation,sourceStableId:String,
        permit:DirectoryNamespaceMovePermit) throws -> (any SyncNamespaceAdmission)? {
        throw StorageError.notSupported("Directory deletion MOVE permit unavailable")
    }
}
