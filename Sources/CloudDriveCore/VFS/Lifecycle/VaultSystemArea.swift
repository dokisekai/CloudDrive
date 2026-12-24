import Foundation
import CloudDriveContracts

/// Logical names in the unlocked Cryptomator namespace. The backend must use
/// ordinary encrypted vault operations; these are never plaintext storage paths.
public struct VaultSystemAreaLayout: Codable, Equatable, Sendable {
    public static let rootName = ".clouddrive-system"
    public static let markerName = "schema.json"
    public static let formatIdentifier = "net.aabg.CloudDrive.system"
    public let format: String
    public let schemaVersion: Int
    public let namespaceID: String
    public let rootID: String
    public let trashID: String
    public let objectsID: String
    public let recordsID: String
    public let appDataID: String

    public init() {
        format = Self.formatIdentifier
        schemaVersion = 1
        namespaceID = UUID().uuidString
        rootID = UUID().uuidString
        trashID = UUID().uuidString
        objectsID = UUID().uuidString
        recordsID = UUID().uuidString
        appDataID = UUID().uuidString
    }

    public func validate() throws {
        let ids = [namespaceID, rootID, trashID, objectsID, recordsID, appDataID]
        guard format == Self.formatIdentifier, schemaVersion == 1,
              Set(ids).count == ids.count,
              ids.allSatisfy({ UUID(uuidString: $0)?.uuidString == $0 }) else {
            throw VaultSystemAreaError.invalidMarker
        }
    }

    public static func isRoot(_ id: String) -> Bool { id == "ROOT" || id == "/" || id.isEmpty }
    public static func isReservedRootName(_ name: String, parentID: String) -> Bool {
        isRoot(parentID) && name.precomposedStringWithCanonicalMapping.caseInsensitiveCompare(rootName) == .orderedSame
    }
}

public enum VaultSystemAreaError: Error, Equatable {
    case collision, invalidMarker, unexpectedIdentity, missingManagedEntry, planChanged, vaultChanged, incompleteListing
}

/// The creation intent is written into the existing encrypted local database
/// before the first remote directory is created. The marker is committed last.
public struct VaultSystemAreaPlan: Codable, Equatable, Sendable {
    public let layout: VaultSystemAreaLayout
    public let committed: Bool
    public init(layout: VaultSystemAreaLayout, committed: Bool) {
        self.layout = layout
        self.committed = committed
    }
}

/// One logical vault operation surface, not a new storage driver. All methods
/// must be scoped to one verified unlocked vault and exact directory identity.
public protocol VaultSystemAreaBackend {
    func loadPlan() throws -> VaultSystemAreaPlan?
    func savePlan(_ next: VaultSystemAreaPlan, replacing expected: VaultSystemAreaPlan?) throws
    func list(_ directoryID: String) async throws -> [VirtualFileItem]
    func createDirectory(name: String, parentID: String, expectedID: String) async throws -> VirtualFileItem
    func readMarker(_ item: VirtualFileItem) async throws -> Data
    func writeMarker(_ data: Data, parentID: String) async throws
}

public enum VaultSystemAreaProvisioner {
    private static func unique(_ name: String, in items: [VirtualFileItem]) throws -> VirtualFileItem? {
        let matches = items.filter { $0.name.precomposedStringWithCanonicalMapping.caseInsensitiveCompare(name) == .orderedSame }
        guard matches.count <= 1 else { throw VaultSystemAreaError.collision }
        guard let item = matches.first else { return nil }
        guard item.name == name else { throw VaultSystemAreaError.collision }
        return item
    }

    private static func requireDirectory(_ item: VirtualFileItem, name: String, parentID: String, id: String) throws {
        guard item.isDirectory, item.id == id, item.name == name,
              item.parentId == parentID || (VaultSystemAreaLayout.isRoot(parentID) && VaultSystemAreaLayout.isRoot(item.parentId)) else {
            throw VaultSystemAreaError.unexpectedIdentity
        }
    }

    private static func ensureDirectory(_ backend: any VaultSystemAreaBackend, name: String, parentID: String,
                                        id: String, mayCreate: Bool) async throws -> VirtualFileItem {
        if let current = try unique(name, in: await backend.list(parentID)) {
            try requireDirectory(current, name: name, parentID: parentID, id: id)
            return current
        }
        guard mayCreate else { throw VaultSystemAreaError.missingManagedEntry }
        let result = try await backend.createDirectory(name: name, parentID: parentID, expectedID: id)
        try requireDirectory(result, name: name, parentID: parentID, id: id)
        guard let confirmed = try unique(name, in: await backend.list(parentID)) else {
            throw VaultSystemAreaError.missingManagedEntry
        }
        try requireDirectory(confirmed, name: name, parentID: parentID, id: id)
        return confirmed
    }

    private static func marker(_ backend: any VaultSystemAreaBackend, root: VirtualFileItem) async throws -> VaultSystemAreaLayout? {
        guard let item = try unique(VaultSystemAreaLayout.markerName, in: await backend.list(root.id)) else { return nil }
        guard !item.isDirectory, item.parentId == root.id, item.size > 0, item.size <= 4096 else { throw VaultSystemAreaError.invalidMarker }
        let bytes = try await backend.readMarker(item)
        guard Int64(bytes.count) == item.size, bytes.count <= 4096 else { throw VaultSystemAreaError.invalidMarker }
        let decoded = try JSONDecoder().decode(VaultSystemAreaLayout.self, from: bytes)
        try decoded.validate()
        guard decoded.rootID == root.id else { throw VaultSystemAreaError.unexpectedIdentity }
        return decoded
    }

    /// Read-only in the cloud, for another device mounting an existing vault.
    /// An unrelated unmarked directory remains untouched and visible.
    public static func discover(_ backend: any VaultSystemAreaBackend) async throws -> VaultSystemAreaLayout? {
        let prior = try backend.loadPlan()
        try prior?.layout.validate()
        guard let root = try unique(VaultSystemAreaLayout.rootName, in: await backend.list("ROOT")) else {
            if prior?.committed == true { throw VaultSystemAreaError.missingManagedEntry }
            return nil
        }
        guard root.isDirectory, VaultSystemAreaLayout.isRoot(root.parentId),
              let layout = try await marker(backend, root: root) else { return nil }
        if let prior, prior.layout != layout { throw VaultSystemAreaError.unexpectedIdentity }
        let trash = try await ensureDirectory(backend, name: "trash", parentID: root.id, id: layout.trashID, mayCreate: false)
        _ = try await ensureDirectory(backend, name: "objects", parentID: trash.id, id: layout.objectsID, mayCreate: false)
        _ = try await ensureDirectory(backend, name: "records", parentID: trash.id, id: layout.recordsID, mayCreate: false)
        _ = try await ensureDirectory(backend, name: "app-data", parentID: root.id, id: layout.appDataID, mayCreate: false)
        guard try await marker(backend, root: root) == layout else { throw VaultSystemAreaError.invalidMarker }
        let verified = VaultSystemAreaPlan(layout: layout, committed: true)
        if prior != verified { try backend.savePlan(verified, replacing: prior) }
        return layout
    }

    /// Only explicit calls provision the area. Opening a vault or listing the
    /// normal namespace must never create cloud data. A foreign same-name root
    /// is never adopted or modified. An incomplete creation can be resumed only
    /// by the exact pre-recorded directory ids on this writer.
    public static func ensure(_ backend: any VaultSystemAreaBackend) async throws -> VaultSystemAreaLayout {
        var plan = try backend.loadPlan()
        var expectedPersistedPlan = plan
        try plan?.layout.validate()
        var existing = try unique(VaultSystemAreaLayout.rootName, in: await backend.list("ROOT"))
        if let found = existing {
            guard found.isDirectory else { throw VaultSystemAreaError.collision }
            guard VaultSystemAreaLayout.isRoot(found.parentId) else { throw VaultSystemAreaError.unexpectedIdentity }
            if let marked = try await marker(backend, root: found) {
                if let plan, plan.layout != marked { throw VaultSystemAreaError.unexpectedIdentity }
                // A valid marker is only trusted after all named directory IDs
                // are checked below; no repair-by-name of an established area.
                let verified = VaultSystemAreaPlan(layout: marked, committed: true)
                if plan == nil { plan = verified }
            } else {
                guard let plan, !plan.committed, plan.layout.rootID == found.id else { throw VaultSystemAreaError.collision }
            }
        } else {
            guard plan?.committed != true else { throw VaultSystemAreaError.missingManagedEntry }
            if plan == nil {
                let prepared = VaultSystemAreaPlan(layout: VaultSystemAreaLayout(), committed: false)
                try backend.savePlan(prepared, replacing: nil)
                expectedPersistedPlan = prepared
                plan = prepared
            }
            guard let plan else { throw VaultSystemAreaError.planChanged }
            existing = try await ensureDirectory(backend, name: VaultSystemAreaLayout.rootName, parentID: "ROOT", id: plan.layout.rootID, mayCreate: true)
        }
        guard let root = existing, let plan else { throw VaultSystemAreaError.planChanged }
        let layout = plan.layout
        try requireDirectory(root, name: VaultSystemAreaLayout.rootName, parentID: "ROOT", id: layout.rootID)
        let currentMarker = try await marker(backend, root: root)
        if let currentMarker, currentMarker != layout { throw VaultSystemAreaError.unexpectedIdentity }
        guard currentMarker != nil || !plan.committed else { throw VaultSystemAreaError.missingManagedEntry }
        let mayCreate = currentMarker == nil && !plan.committed
        let trash = try await ensureDirectory(backend, name: "trash", parentID: root.id, id: layout.trashID, mayCreate: mayCreate)
        _ = try await ensureDirectory(backend, name: "objects", parentID: trash.id, id: layout.objectsID, mayCreate: mayCreate)
        _ = try await ensureDirectory(backend, name: "records", parentID: trash.id, id: layout.recordsID, mayCreate: mayCreate)
        _ = try await ensureDirectory(backend, name: "app-data", parentID: root.id, id: layout.appDataID, mayCreate: mayCreate)
        if currentMarker == nil {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            try await backend.writeMarker(try encoder.encode(layout), parentID: root.id)
        }
        guard try await marker(backend, root: root) == layout else { throw VaultSystemAreaError.invalidMarker }
        let committed = VaultSystemAreaPlan(layout: layout, committed: true)
        if expectedPersistedPlan != committed { try backend.savePlan(committed, replacing: expectedPersistedPlan) }
        return layout
    }
}
