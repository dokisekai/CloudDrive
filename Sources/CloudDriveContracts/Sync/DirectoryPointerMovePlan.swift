import Foundation

/// One immutable Cryptomator directory-link migration. The content directory
/// belongs to the same original UUID on both sides; it and all descendants
/// are never copied, moved or deleted by this plan.
public struct DirectoryPointerMovePlan: Codable, Equatable, Sendable {
    public let operationId: String
    public let source: DirectoryCreationPlan
    public let target: DirectoryCreationPlan
    public let sourcePointerETag: String
    public let sourceBackupETag: String
    public let sourceNameETag: String?
    /// Keep the original bounded pointer bytes, including legacy trailing CRLF.
    public let sourcePointerBytes: Data
    public let markerPath: String
    public let sourceWrapperStagePath: String
    public let externalStageUnused: Bool

    public init(operationId: String, source: DirectoryCreationPlan, target: DirectoryCreationPlan,
                sourcePointerETag: String, sourceBackupETag: String, sourceNameETag: String?, sourcePointerBytes: Data,
                markerPath: String, sourceWrapperStagePath: String, externalStageUnused: Bool) {
        self.operationId = operationId
        self.source = source
        self.target = target
        self.sourcePointerETag = sourcePointerETag
        self.sourceBackupETag = sourceBackupETag
        self.sourceNameETag = sourceNameETag
        self.sourcePointerBytes = sourcePointerBytes
        self.markerPath = markerPath
        self.sourceWrapperStagePath = sourceWrapperStagePath
        self.externalStageUnused = externalStageUnused
    }
}

public struct DirectoryPointerMoveMarkerReceipt: Codable, Equatable, Sendable {
    public let plan: DirectoryPointerMovePlan
    public let markerETag: String

    public init(plan: DirectoryPointerMovePlan, markerETag: String) {
        self.plan = plan
        self.markerETag = markerETag
    }
}
