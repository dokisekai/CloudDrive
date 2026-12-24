import Foundation

/// Exact directory membership at local MOVE admission. Child paths are
/// content-addressed by parent UUID and remain unchanged by pointer relocation.
public struct AcceptedDirectoryMoveMember: Codable, Equatable, Sendable {
    public let objectId:String
    public let stableId:String
    public let parentId:String
    public let name:String
    public let isDirectory:Bool
    public let entryPath:String
    public init(objectId:String,stableId:String,parentId:String,name:String,isDirectory:Bool,entryPath:String) {
        self.objectId=objectId;self.stableId=stableId;self.parentId=parentId;self.name=name
        self.isDirectory=isDirectory;self.entryPath=entryPath
    }
}

public struct AcceptedDirectoryMoveProjection: Codable, Equatable, Sendable {
    public let vaultId:String
    public let objectId:String
    public let stableId:String
    public let oldParentId:String
    public let oldName:String
    public let sourcePath:String
    public let newParentId:String
    public let newName:String
    public let targetPath:String
    public let contentDirectoryPath:String
    public let acceptanceToken:String
    public let priorDeleteToken:String?
    public let priorMoveToken:String?
    /// Earlier live projections of this exact stable owner whose slot
    /// dependency chain was proved by Sync. Absent in historical intents.
    public let earlierSlotMoveTokens:[String]?
    /// Exact current-source projection for a transitive same-owner return.
    public let sourceMoveToken:String?
    public let descendants:[AcceptedDirectoryMoveMember]
    public init(vaultId:String,objectId:String,stableId:String,oldParentId:String,oldName:String,sourcePath:String,
        newParentId:String,newName:String,targetPath:String,contentDirectoryPath:String,acceptanceToken:String,
        priorDeleteToken:String?,priorMoveToken:String?=nil,earlierSlotMoveTokens:[String]?=nil,sourceMoveToken:String?=nil,descendants:[AcceptedDirectoryMoveMember]) {
        self.vaultId=vaultId;self.objectId=objectId;self.stableId=stableId;self.oldParentId=oldParentId;self.oldName=oldName
        self.sourcePath=sourcePath;self.newParentId=newParentId;self.newName=newName;self.targetPath=targetPath
        self.contentDirectoryPath=contentDirectoryPath;self.acceptanceToken=acceptanceToken;self.priorDeleteToken=priorDeleteToken
        self.priorMoveToken=priorMoveToken;self.earlierSlotMoveTokens=earlierSlotMoveTokens;self.sourceMoveToken=sourceMoveToken;self.descendants=descendants
    }
}

public struct DirectoryMovePredecessorPermit: Sendable {
    public let projection:AcceptedDirectoryMoveProjection
    public let operationId:String
    public let generationId:String
    public let objectId:String
    public let stableId:String
    public let targetPath:String
    public init(projection:AcceptedDirectoryMoveProjection,operationId:String,generationId:String,objectId:String,stableId:String,targetPath:String) {
        self.projection=projection;self.operationId=operationId;self.generationId=generationId
        self.objectId=objectId;self.stableId=stableId;self.targetPath=targetPath
    }
}
