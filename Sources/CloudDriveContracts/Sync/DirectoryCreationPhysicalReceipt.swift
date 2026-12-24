import Foundation

/// Exact physical response evidence for a particular accepted directory create.
/// The queue separately binds it to the accepted stable owner, generation and
/// operation. A directory's logical collection ETag is not a pointer revision.
public struct DirectoryCreationPhysicalReceipt: Codable, Equatable, Sendable {
    public let directoryId: String
    public let name: String
    public let parentId: String
    public let entryPath: String
    public let contentDirectoryPath: String
    public let pointerETag: String
    public let backupETag: String
    public let nameETag: String?

    public init(directoryId: String, name: String, parentId: String, entryPath: String,
                contentDirectoryPath: String, pointerETag: String, backupETag: String, nameETag: String?) {
        self.directoryId = directoryId
        self.name = name
        self.parentId = parentId
        self.entryPath = entryPath
        self.contentDirectoryPath = contentDirectoryPath
        self.pointerETag = pointerETag
        self.backupETag = backupETag
        self.nameETag = nameETag
    }
}
