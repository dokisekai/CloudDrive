import Foundation
import CloudDriveContracts

/// Common remote filesystem transaction semantics. Protocol adapters only implement transport primitives.
/// This preserves protocol-independent conditional writes, revision-pinned reads and recovery.
public class RemoteFilesystemStorageClient: StorageClient {
    let subpath: String
    let managedWrites: Bool
    let leaseIdentity: String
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
    public var retryIdentity: String? { leaseIdentity }
    public var requiresETagForUpdate: Bool { true }
    public var requiresVerifiedDirectoryDeleteAdmission: Bool { true }
    public var requiresVersionedFileDelete: Bool { true }
    public var supportsManagedFileMovePhases: Bool { managedWrites }
    public var supportsProductionVaultTrash: Bool { managedWrites }
    public var hasPathIndependentStrongContentRevision: Bool { true }
    var allowsVerifiedSegmentedDownload: Bool { false }
    public var capabilities: StorageCapabilities {
        StorageCapabilities(supportsVerifiedSegmentedDownload: allowsVerifiedSegmentedDownload)
    }
    init(subpath: String, managedWrites: Bool, leaseIdentity: String = "") { self.subpath = subpath; self.managedWrites = managedWrites; self.leaseIdentity = leaseIdentity.isEmpty ? subpath : leaseIdentity }

    func rawList(_ absolute: String, logicalPath: String) async throws -> [StorageResource] { throw StorageError.notConfigured }
    func listNamesOnly(path: String) async throws -> [StorageResource] {
        try await rawList(remoteAbsolute(path), logicalPath: path).filter { !NASFileTransaction.isReserved($0.displayName) }
    }
    func rawRead(_ path: String, _ local: URL, _ maximum: Int64) async throws { throw StorageError.notConfigured }
    /// Exact bounded transport read. Not a strong revision proof: only use for
    /// temporary assembly verified against the full pinned SHA-256 before publication.
    func rawReadRange(_ path: String, _ local: URL, _ offset: Int64, _ length: Int64) async throws {
        throw StorageError.notSupported("Remote filesystem has no bounded read transport")
    }
    func rawWrite(_ path: String, _ local: URL) async throws { throw StorageError.notConfigured }
    func rawWriteWithProgress(_ path: String, _ local: URL, _ progress: @escaping (Int64) -> Void) async throws {
        try await rawWrite(path, local)
    }
    func rawMkdir(_ path: String) async throws { throw StorageError.notConfigured }
    func rawRmdir(_ path: String) async throws { throw StorageError.notConfigured }
    func rawUnlink(_ path: String) async throws { throw StorageError.notConfigured }
    func rawRename(_ from: String, _ to: String, replacing: Bool = false) async throws { throw StorageError.notConfigured }
    func isDuplicateDirectory(_ error: StorageError) -> Bool { error.statusCode == 412 }
    func isPossiblyMissing(_ error: StorageError) -> Bool { error.statusCode == 404 }

    func remoteAbsolute(_ path: String) throws -> String {
        func parts(_ value: String) throws -> [String] {
            let components = value.split(separator: "/").map(String.init)
            guard components.allSatisfy(NASFileTransaction.validComponent) else { throw StorageError.invalidOperation }
            return components
        }
        return "/" + (try parts(subpath) + parts(path)).joined(separator: "/")
    }
    /// A sibling namespace within the same configured share/export/chroot.
    /// The configured data root itself may never host transaction artifacts.
    func transactionRoot() throws -> String {
        let root = try remoteAbsolute("/")
        guard root != "/" else {
            throw StorageError.notSupported("NAS writes require a non-root data directory with a writable external transaction namespace")
        }
        return child(child(parent(root), NASFileTransaction.transactionsName), NASFileTransaction.namespace(root))
    }
    func transactionStage(_ kind: String) throws -> String {
        child(try transactionRoot(), kind + "-" + UUID().uuidString)
    }
    func child(_ parent: String, _ name: String) -> String { parent == "/" ? "/" + name : parent + "/" + name }
    func parent(_ path: String) -> String {
        let value = (path as NSString).deletingLastPathComponent
        return value.isEmpty ? "/" : value
    }
}
