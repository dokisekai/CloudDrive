import Foundation
import CloudDriveContracts

/// Shared file semantics for independently verified OS-mounted remote protocols.
/// This class is not a public connection type; concrete drivers validate their own mount.
public class MountedStorageClient: StorageClient {
    let mountedSubpath: String
    let managedWrites: Bool
    let fileManager = FileManager.default
    private let qualificationLock = NSLock()
    private var externalAreaQualified = false
    func hasQualifiedExternalArea() -> Bool {
        qualificationLock.lock(); defer { qualificationLock.unlock() }
        return externalAreaQualified
    }
    func markQualifiedExternalArea() {
        qualificationLock.lock(); defer { qualificationLock.unlock() }
        externalAreaQualified = true
    }
    public var requiresETagForUpdate: Bool { true }
    public var requiresVerifiedDirectoryDeleteAdmission: Bool { true }
    public var requiresVersionedFileDelete: Bool { true }
    public var hasPathIndependentStrongContentRevision: Bool { true }

    init(subpath: String, managedWrites: Bool) {
        self.mountedSubpath = subpath
        self.managedWrites = managedWrites
    }

    public func ensureMounted() throws -> String { throw StorageError.notConfigured }
}
