import Foundation

/// Immutable Format 8 layout for an ordinary file, including name sidecar for
/// deflated ciphertext names. Not a transport transaction or write authority.
public struct ManagedFileMoveLayout: Codable, Equatable, Sendable {
    public let parentId: String
    public let name: String
    public let parentPath: String
    public let canonicalId: String
    public let contentPath: String
    public let wrapperPath: String?
    public let namePath: String?
    public let expectedNameBytes: Data?
    public init(parentId:String,name:String,parentPath:String,canonicalId:String,contentPath:String,wrapperPath:String?,namePath:String?,expectedNameBytes:Data?) {
        self.parentId=parentId;self.name=name;self.parentPath=parentPath;self.canonicalId=canonicalId
        self.contentPath=contentPath;self.wrapperPath=wrapperPath;self.namePath=namePath;self.expectedNameBytes=expectedNameBytes
    }
}

public struct ManagedFileMoveProof: Codable, Equatable, Sendable {
    public let source: ManagedFileMoveLayout
    public let target: ManagedFileMoveLayout
    public let contentETag: String
    public let contentSize: Int64
    public let sourceNameETag: String?
    /// Exact encrypted bytes; a transport-specific ETag is not assumed to be
    /// stable after moving or copying a file to a different physical path.
    public let ciphertextSHA256: String
    public let externalStageUnused: Bool?
    public let retainedCiphertextSnapshot: ManagedMoveCiphertextSnapshot?
    public init(source:ManagedFileMoveLayout,target:ManagedFileMoveLayout,contentETag:String,contentSize:Int64,
                sourceNameETag:String?,ciphertextSHA256:String,externalStageUnused:Bool?=nil,retainedCiphertextSnapshot:ManagedMoveCiphertextSnapshot?=nil) {
        self.source=source;self.target=target;self.contentETag=contentETag;self.contentSize=contentSize
        self.sourceNameETag=sourceNameETag;self.ciphertextSHA256=ciphertextSHA256;self.externalStageUnused=externalStageUnused;self.retainedCiphertextSnapshot=retainedCiphertextSnapshot
    }
}
public struct ManagedFileMovePlan: Codable, Equatable, Sendable {
    public let operationId:String
    public let proof:ManagedFileMoveProof
    public let transactionPath:String
    public init(operationId:String,proof:ManagedFileMoveProof,transactionPath:String) {
        self.operationId=operationId;self.proof=proof;self.transactionPath=transactionPath
    }
}
public struct ManagedMovePlanReceipt: Codable, Equatable, Sendable {
    public let plan:ManagedFileMovePlan
    public let planETag:String
    public init(plan:ManagedFileMovePlan,planETag:String) { self.plan=plan;self.planETag=planETag }
}

