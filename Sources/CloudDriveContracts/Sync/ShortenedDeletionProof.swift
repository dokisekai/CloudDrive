import Foundation

/// Persist before submitting the first conditional contents DELETE. The
/// immutable accepted operation, generation, vault and stable owner bind this
/// proof in the sync journal; none is inferred from a new remote observation.
public struct ShortenedDeletionProof: Codable, Equatable, Sendable {
    public let contentsPath: String
    public let contentETag: String
    public let contentSize: Int64
    public let wrapperPath: String
    public let namePath: String
    public let nameETag: String
    public let nameBytes: Data
    public let stagePath: String
    public let externalStageUnused: Bool?
    public init(contentsPath:String, contentETag:String, contentSize:Int64, wrapperPath:String,
                namePath:String, nameETag:String, nameBytes:Data, stagePath:String, externalStageUnused:Bool? = nil) {
        self.contentsPath=contentsPath; self.contentETag=contentETag; self.contentSize=contentSize
        self.wrapperPath=wrapperPath; self.namePath=namePath; self.nameETag=nameETag
        self.nameBytes=nameBytes; self.stagePath=stagePath; self.externalStageUnused=externalStageUnused
    }
}
