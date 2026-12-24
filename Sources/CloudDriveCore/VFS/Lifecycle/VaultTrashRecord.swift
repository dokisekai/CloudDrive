import Foundation
import CloudDriveContracts

public enum VaultTrashError: Error, Equatable {
    case invalidRecord, conflictingIntent, uncertainObject, invalidTransition, destinationConflict
    case relocationProof(String)
}

/// Stored as one normal encrypted file beside the corresponding UUID-named
/// payload. No absolute host path, credentials, cache indexes or local domain
/// UUID appear in the cloud record. Parent and directory IDs are Cryptomator's
/// logical identities; a local File Provider stable ID is kept separately.
public struct VaultTrashRecord: Codable, Equatable, Sendable {
    public let schemaVersion: Int
    public let namespaceID: String
    public let entryID: String
    public let originalParentID: String
    public let originalName: String
    public let originalObjectID: String
    public let isDirectory: Bool
    public let originalSize: Int64
    public let originalRevision: String?
    public let deletedAt: Date

    public init(layout: VaultSystemAreaLayout, source: VirtualFileItem, entryID: String = UUID().uuidString, deletedAt: Date = Date()) {
        schemaVersion = 1
        namespaceID = layout.namespaceID
        self.entryID = entryID
        originalParentID = source.parentId
        originalName = source.name
        originalObjectID = source.id
        isDirectory = source.isDirectory
        originalSize = source.size
        originalRevision = source.etag
        self.deletedAt = deletedAt
    }

    public var recordName: String { entryID + ".json" }
    public var payloadName: String { entryID }

    public func validate(in layout: VaultSystemAreaLayout) throws {
        try layout.validate()
        guard schemaVersion == 1, namespaceID == layout.namespaceID,
              UUID(uuidString: entryID)?.uuidString == entryID,
              originalSize >= 0, !originalObjectID.isEmpty,
              !VaultSystemAreaLayout.isRoot(originalObjectID),
              Self.validName(originalName),
              !VaultSystemAreaLayout.isReservedRootName(originalName, parentID: originalParentID),
              ![layout.rootID, layout.trashID, layout.objectsID, layout.recordsID, layout.appDataID].contains(originalParentID),
              deletedAt.timeIntervalSince1970.isFinite else { throw VaultTrashError.invalidRecord }
    }

    public static func validName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".." && !name.contains("/") && !name.contains("\0") && name.utf8.count <= 1024
    }
}

public enum VaultTrashPhase: String, Codable, Sendable {
    case prepared, movingToTrash, trashed, restoring, restored, purging, purged
    public func permits(_ next: Self) -> Bool {
        if self == next { return true }
        switch (self, next) {
        case (.prepared, .movingToTrash), (.movingToTrash, .trashed),
             (.trashed, .restoring), (.restoring, .restored),
             (.trashed, .purging), (.purging, .purged): return true
        default: return false
        }
    }
}

/// Existing encrypted per-vault local settings store holds this journal row.
/// A new move, restore or purge cannot reuse an unresolved operation ID. The
/// phase describes verified progress, not the user's cloud content state.
public struct VaultTrashIntent: Codable, Equatable, Sendable {
    public let record: VaultTrashRecord
    public let stableID: String
    public let phase: VaultTrashPhase
    public let restoreParentID: String?
    public let restoreName: String?

    public init(record: VaultTrashRecord, stableID: String) {
        self.record = record; self.stableID = stableID
        phase = .prepared; restoreParentID = nil; restoreName = nil
    }

    private init(record: VaultTrashRecord, stableID: String, phase: VaultTrashPhase, restoreParentID: String?, restoreName: String?) {
        self.record = record; self.stableID = stableID; self.phase = phase
        self.restoreParentID = restoreParentID; self.restoreName = restoreName
    }

    public func validate(in layout: VaultSystemAreaLayout) throws {
        try record.validate(in: layout)
        guard !stableID.isEmpty, !VaultSystemAreaLayout.isRoot(stableID) else { throw VaultTrashError.invalidRecord }
        if phase == .restoring || phase == .restored {
            guard let parent = restoreParentID, let name = restoreName, VaultTrashRecord.validName(name),
                  !VaultSystemAreaLayout.isReservedRootName(name, parentID: parent),
                  ![layout.rootID, layout.trashID, layout.objectsID, layout.recordsID, layout.appDataID].contains(parent) else {
                throw VaultTrashError.invalidRecord
            }
        } else if restoreParentID != nil || restoreName != nil { throw VaultTrashError.invalidRecord }
    }

    public func transitioning(to next: VaultTrashPhase, restoreParent: String? = nil, restoreName: String? = nil,
                              in layout: VaultSystemAreaLayout) throws -> Self {
        try validate(in: layout)
        guard phase.permits(next) else { throw VaultTrashError.invalidTransition }
        let parent: String?, name: String?
        if next == .restoring {
            parent = self.restoreParentID ?? restoreParent ?? record.originalParentID
            name = self.restoreName ?? restoreName ?? record.originalName
            if let restoreParent, parent != restoreParent { throw VaultTrashError.conflictingIntent }
            if let restoreName, name != restoreName { throw VaultTrashError.conflictingIntent }
        } else if next == .restored {
            guard restoreParent == nil, restoreName == nil else { throw VaultTrashError.conflictingIntent }
            parent = self.restoreParentID; name = self.restoreName
        } else {
            guard restoreParent == nil, restoreName == nil else { throw VaultTrashError.conflictingIntent }
            parent = nil; name = nil
        }
        let updated = Self(record: record, stableID: stableID, phase: next, restoreParentID: parent, restoreName: name)
        try updated.validate(in: layout)
        return updated
    }
}
