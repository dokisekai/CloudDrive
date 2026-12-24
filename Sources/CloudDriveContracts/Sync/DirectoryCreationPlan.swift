import Foundation

/// Canonical layout of a specific, preaccepted directory UUID. Physical phase
/// acknowledgements belong to the durable queue, not this immutable plan.
public struct DirectoryCreationPlan: Codable, Equatable, Sendable {
    public let directoryId: String
    public let name: String
    public let parentId: String
    public let entryPath: String
    public let contentDirectoryPath: String
    public let namePath: String?
    public let nameBytes: Data?

    public var pointerPath: String { entryPath + "/dir.c9r" }
    public var backupPath: String { contentDirectoryPath + "/dirid.c9r" }

    public init(directoryId: String, name: String, parentId: String, entryPath: String,
                contentDirectoryPath: String, namePath: String?, nameBytes: Data?) {
        self.directoryId = directoryId
        self.name = name
        self.parentId = parentId
        self.entryPath = entryPath
        self.contentDirectoryPath = contentDirectoryPath
        self.namePath = namePath
        self.nameBytes = nameBytes
    }
}
