import Foundation
import CloudDriveContracts

/// Strict phase primitives for the gated directory creation journal. They must
/// not infer ownership after an uncertain exclusive-create response. Every
/// mutating call is separately dispatched and acknowledged by the durable
/// queue; a later phase may be invoked only with its prior accepted evidence.
public extension CryptomatorFormat {
    func makeDirectoryCreationPlan(name: String, parentDirectoryId: String,
                                   directoryId: String) throws -> DirectoryCreationPlan {
        let storage = managedMoveProofStorage
        let base = managedMoveProofBasePath
        let parentID = dirIdData(from: parentDirectoryId)
        guard storage.supportsManagedFileMovePhases, storage.requiresETagForUpdate,
              UUID(uuidString: directoryId) != nil, directoryId != parentDirectoryId,
              !parentDirectoryId.isEmpty, parentID.count <= 64,
              !parentID.contains(0), !parentID.contains(10), !parentID.contains(13),
              !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\u{0}"),
              base.hasPrefix("/"), base.split(separator: "/").allSatisfy({
                  $0 != "." && $0 != ".." && !$0.contains("\u{0}") && !$0.contains("\\")
              }) else {
            throw StorageError.notSupported("Managed directory creation requires a canonical UUID and exclusive storage operations")
        }
        let dataRoot = (base == "/" ? "" : base) + "/d"
        let layout = try getDirectoryRemotePath(name: name, parentDirId: parentID)
        let content = try getDirPath(dirId: dirIdData(from: directoryId))
        let parentPath = try getDirPath(dirId: parentID)
        guard layout.remotePath.hasPrefix(dataRoot + "/"), content.hasPrefix(dataRoot + "/"),
              (layout.remotePath as NSString).deletingLastPathComponent == parentPath,
              content != parentPath, content != layout.remotePath,
              content != (try getDirPath(dirId: Data())) else { throw StorageError.invalidOperation }
        let nameBytes = layout.isShortened ? Data(layout.encName.utf8) : nil
        guard nameBytes.map({ !$0.isEmpty && $0.count <= 8192 }) ?? true else { throw StorageError.invalidOperation }
        return DirectoryCreationPlan(directoryId: directoryId, name: name, parentId: parentDirectoryId,
            entryPath: layout.remotePath, contentDirectoryPath: content,
            namePath: layout.isShortened ? layout.remotePath + "/name.c9s" : nil, nameBytes: nameBytes)
    }

    /// Reserve a new hashed directory at the accepted UUID. Only the fixed
    /// two-character shared hash shard may use idempotent generic mkdir; the
    /// leaf is an exclusive create, never an adopt-existing directory.
    func reserveDirectoryCreationContent(_ plan: DirectoryCreationPlan) async throws {
        try validateDirectoryCreationPlan(plan)
        let storage = managedMoveProofStorage
        try await requireDirectoryCreationParent(plan)
        try await requireDirectoryCreationAbsent(plan.entryPath)
        try await requireDirectoryCreationAbsent(plan.contentDirectoryPath)
        let base = managedMoveProofBasePath
        let dataRoot = (base == "/" ? "" : base) + "/d"
        let shard = (plan.contentDirectoryPath as NSString).deletingLastPathComponent
        guard (shard as NSString).deletingLastPathComponent == dataRoot,
              (shard as NSString).lastPathComponent.utf8.count == 2 else { throw StorageError.invalidOperation }
        if try await directoryCreationResource(shard) == nil {
            // Shared Format 8 system namespace, not a logical user collection.
            try await requireDirectoryCreationCollection(dataRoot)
            try Task.checkCancellation()
            try await storage.createDirectory(path: shard)
        }
        try await requireDirectoryCreationCollection(shard)
        try await requireDirectoryCreationAbsent(plan.entryPath)
        try Task.checkCancellation()
        try await storage.createManagedMoveWrapperIfAbsent(path: plan.contentDirectoryPath)
        try await requireDirectoryCreationShape(plan.contentDirectoryPath, expectedFiles: [])
        try Task.checkCancellation()
    }

    /// Only after a confirmed exclusive content reservation. An existing
    /// backup, even an identical-looking one, is not adopted by this fresh
    /// publication phase; see recoverDirectoryCreationBackup for lost outcomes.
    func publishDirectoryCreationBackup(_ plan: DirectoryCreationPlan) async throws -> String {
        try validateDirectoryCreationPlan(plan)
        try await requireDirectoryCreationParent(plan)
        try await requireDirectoryCreationAbsent(plan.entryPath)
        try await requireDirectoryCreationShape(plan.contentDirectoryPath, expectedFiles: [])
        try await requireDirectoryCreationAbsent(plan.backupPath)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("cd-mkdir-backup-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try await encryptDirectoryCreationBackup(identity: dirIdData(from: plan.directoryId), to: temporary)
        try await requireDirectoryCreationAbsent(plan.entryPath)
        try await requireDirectoryCreationShape(plan.contentDirectoryPath, expectedFiles: [])
        try Task.checkCancellation()
        let tag = try await publishNewDirectoryCreationMember(path: plan.backupPath, file: temporary)
        try await requireDirectoryCreationShape(plan.contentDirectoryPath, expectedFiles: [plan.backupPath])
        _ = try await verifyDirectoryCreationMember(path: plan.backupPath, expectedTag: tag,
            expectedBytes: dirIdData(from: plan.directoryId), maximum: 8192, decrypted: true)
        return tag
    }

    /// Read-only recovery of a backup whose publication was dispatched but not
    /// acknowledged. Only a member that this vault's key authenticates as the
    /// accepted UUID, alone in the content directory reserved for that UUID,
    /// with no entry published yet, is recognized as the lost outcome.
    func recoverDirectoryCreationBackup(_ plan: DirectoryCreationPlan) async throws -> String {
        try validateDirectoryCreationPlan(plan)
        try await requireDirectoryCreationParent(plan)
        try await requireDirectoryCreationAbsent(plan.entryPath)
        try await requireDirectoryCreationShape(plan.contentDirectoryPath, expectedFiles: [plan.backupPath])
        return try await verifyDirectoryCreationMember(path: plan.backupPath, expectedTag: nil,
            expectedBytes: dirIdData(from: plan.directoryId), maximum: 8192, decrypted: true)
    }

    /// Reserve the canonical encrypted entry wrapper, exclusively. The caller
    /// has already durably confirmed the content/backup phases. Never attach
    /// a new pointer to a wrapper that another owner had created previously.
    func reserveDirectoryCreationWrapper(_ plan: DirectoryCreationPlan) async throws {
        try validateDirectoryCreationPlan(plan)
        try await requireDirectoryCreationParent(plan)
        try await requireDirectoryCreationAbsent(plan.entryPath)
        try await requireDirectoryCreationShape(plan.contentDirectoryPath, expectedFiles: [plan.backupPath])
        _ = try await verifyDirectoryCreationMember(path: plan.backupPath, expectedTag: nil,
            expectedBytes: dirIdData(from: plan.directoryId), maximum: 8192, decrypted: true)
        try Task.checkCancellation()
        try await managedMoveProofStorage.createManagedMoveWrapperIfAbsent(path: plan.entryPath)
        try await requireDirectoryCreationShape(plan.entryPath, expectedFiles: [])
        try Task.checkCancellation()
    }

    /// For ordinary names the phase proves the wrapper is empty and returns
    /// nil. A shortened wrapper admits only the exact deterministic encrypted
    /// name, with a create-only publication and strong returned revision.
    func publishDirectoryCreationName(_ plan: DirectoryCreationPlan) async throws -> String? {
        try validateDirectoryCreationPlan(plan)
        try await requireDirectoryCreationParent(plan)
        try await requireDirectoryCreationShape(plan.contentDirectoryPath, expectedFiles: [plan.backupPath])
        _ = try await verifyDirectoryCreationMember(path: plan.backupPath, expectedTag: nil,
            expectedBytes: dirIdData(from: plan.directoryId), maximum: 8192, decrypted: true)
        try await requireDirectoryCreationShape(plan.entryPath, expectedFiles: [])
        guard let namePath = plan.namePath, let nameBytes = plan.nameBytes else { return nil }
        try await requireDirectoryCreationAbsent(namePath)
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("cd-mkdir-name-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try nameBytes.write(to: temporary)
        try await requireDirectoryCreationShape(plan.entryPath, expectedFiles: [])
        try Task.checkCancellation()
        let tag = try await publishNewDirectoryCreationMember(path: namePath, file: temporary)
        try await requireDirectoryCreationShape(plan.entryPath, expectedFiles: [namePath])
        _ = try await verifyDirectoryCreationMember(path: namePath, expectedTag: tag, expectedBytes: nameBytes, maximum: 8192)
        return tag
    }

    /// Last publication: prove the previously acknowledged exact backup and
    /// optional name revisions, and no unknown content or wrapper occupant.
    /// The original UUID pointer is written with create-if-absent; this method
    /// never swallows a lost response and never retries the PUT itself.
    func publishDirectoryCreationPointer(_ plan: DirectoryCreationPlan, backupETag: String,
                                         nameETag: String?) async throws -> String {
        try validateDirectoryCreationPlan(plan)
        guard let acceptedBackup = directoryCreationStrongTag(backupETag),
              (nameETag != nil) == (plan.namePath != nil),
              nameETag == nil || directoryCreationStrongTag(nameETag) != nil else {
            throw StorageError.indeterminateMutation("Directory pointer lacks accepted backup/name revisions")
        }
        try await requireDirectoryCreationParent(plan)
        let identity = dirIdData(from: plan.directoryId)
        let expectedWrapper = Set(plan.namePath.map { [$0] } ?? [])
        func validatePrerequisites() async throws {
            try await requireDirectoryCreationShape(plan.contentDirectoryPath, expectedFiles: [plan.backupPath])
            _ = try await verifyDirectoryCreationMember(path: plan.backupPath, expectedTag: acceptedBackup,
                expectedBytes: identity, maximum: 8192, decrypted: true)
            try await requireDirectoryCreationShape(plan.entryPath, expectedFiles: expectedWrapper)
            if let name = plan.namePath, let bytes = plan.nameBytes {
                guard let tag = directoryCreationStrongTag(nameETag) else { throw StorageError.invalidOperation }
                _ = try await verifyDirectoryCreationMember(path: name, expectedTag: tag, expectedBytes: bytes, maximum: 8192)
            }
            try await requireDirectoryCreationAbsent(plan.pointerPath)
        }
        try await validatePrerequisites()
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("cd-mkdir-pointer-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try identity.write(to: temp)
        // Cover mutations during local staging, while acknowledging these are
        // separate protocol requests, not a cross-server atomic transaction.
        try await validatePrerequisites()
        try Task.checkCancellation()
        let tag = try await publishNewDirectoryCreationMember(path: plan.pointerPath, file: temp)
        // Receipt capture is strictly read-only. In particular, do not repair a
        // backup that vanished after an accepted earlier backup publication.
        let receipt = try await captureDirectoryCreationPhysicalReceipt(name: plan.name, parentDirectoryId: plan.parentId,
                                                                       directoryId: plan.directoryId)
        guard receipt.entryPath == plan.entryPath, receipt.contentDirectoryPath == plan.contentDirectoryPath,
              receipt.pointerETag == tag, receipt.backupETag == acceptedBackup,
              receipt.nameETag == directoryCreationStrongTag(nameETag) else {
            throw StorageError.indeterminateMutation("Directory pointer publication receipt changed")
        }
        return tag
    }

    private func validateDirectoryCreationPlan(_ plan: DirectoryCreationPlan) throws {
        let expected = try makeDirectoryCreationPlan(name: plan.name, parentDirectoryId: plan.parentId, directoryId: plan.directoryId)
        guard expected == plan else { throw StorageError.invalidOperation }
    }

    private func directoryCreationStrongTag(_ raw: String?) -> String? {
        guard raw != "*", let canonical = ContentRevision.canonicalStrongETag(raw), canonical != "\"*\"" else { return nil }
        return canonical
    }

    private func directoryCreationResource(_ path: String) async throws -> StorageResource? {
        do { return try await managedMoveProofStorage.currentResource(path: path) }
        catch StorageError.notFound { return nil }
        catch StorageError.serverError(let code, _) where code == 404 { return nil }
    }

    private func directoryCreationMatches(_ resource: StorageResource, path: String, collection: Bool) -> Bool {
        let canonical = resource.isDirectory && resource.path.hasSuffix("/") ? String(resource.path.dropLast()) : resource.path
        return canonical == path && resource.displayName == (path as NSString).lastPathComponent
            && resource.isDirectory == collection && resource.contentLength >= 0
    }

    private func requireDirectoryCreationAbsent(_ path: String) async throws {
        // A prefix/collection can exist even without a standalone object;
        // require both authoritative exact resource and existence checks.
        guard try await directoryCreationResource(path) == nil,
              try await !managedMoveProofStorage.exists(path: path) else {
            throw StorageError.serverError(statusCode: 412, message: "Directory creation path already exists")
        }
    }

    private func requireDirectoryCreationCollection(_ path: String) async throws {
        guard let found = try await directoryCreationResource(path),
              directoryCreationMatches(found, path: path, collection: true) else {
            throw StorageError.indeterminateMutation("Required directory creation collection is absent or ambiguous")
        }
    }

    private func requireDirectoryCreationParent(_ plan: DirectoryCreationPlan) async throws {
        let base = managedMoveProofBasePath
        let dataRoot = (base == "/" ? "" : base) + "/d"
        try await requireDirectoryCreationCollection(dataRoot)
        try await requireDirectoryCreationCollection(getDirPath(dirId: dirIdData(from: plan.parentId)))
    }

    private func requireDirectoryCreationShape(_ path: String, expectedFiles: Set<String>) async throws {
        try await requireDirectoryCreationCollection(path)
        let entries = try await managedMoveProofStorage.listDirectoryPhysicalMetadata(path: path)
        var seen = Set<String>()
        guard entries.count == expectedFiles.count else {
            throw StorageError.indeterminateMutation("Directory creation collection contains missing or unknown physical members")
        }
        for entry in entries {
            guard expectedFiles.contains(entry.path), directoryCreationMatches(entry, path: entry.path, collection: false),
                  (entry.path as NSString).deletingLastPathComponent == path, seen.insert(entry.path).inserted else {
                throw StorageError.indeterminateMutation("Directory creation collection physical ownership changed")
            }
        }
        guard seen == expectedFiles else { throw StorageError.invalidOperation }
    }

    private func publishNewDirectoryCreationMember(path: String, file: URL) async throws -> String {
        // Existence was explicitly checked by the caller, but an external
        // concurrent write between checks is still prevented by create-if-absent.
        let result = try await managedMoveProofStorage.publishNewFileWithStrongRevision(localURL: file, to: path)
        guard let tag = directoryCreationStrongTag(result) else {
            throw StorageError.indeterminateMutation("Directory creation member acknowledged without strong revision")
        }
        return tag
    }

    private func verifyDirectoryCreationMember(path: String, expectedTag: String?, expectedBytes: Data,
                                               maximum: Int64, decrypted: Bool = false) async throws -> String {
        let storage = managedMoveProofStorage
        let failure = StorageError.indeterminateMutation("Directory creation member bytes or revision changed")
        guard let member = try await directoryCreationResource(path),
              directoryCreationMatches(member, path: path, collection: false),
              member.contentLength > 0, member.contentLength <= maximum,
              let revision = directoryCreationStrongTag(member.etag),
              expectedTag == nil || directoryCreationStrongTag(expectedTag) == revision else { throw failure }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("cd-mkdir-proof-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let delivered: String?
        if decrypted {
            delivered = try await downloadFile(remotePath: path, to: temporary, expectedETag: revision,
                                               maximumCiphertextBytes: member.contentLength)
        } else {
            delivered = try await storage.downloadFile(path: path, to: temporary, expectedETag: revision,
                                                       maximumBytes: member.contentLength, progress: { _ in })
        }
        guard directoryCreationStrongTag(delivered) == revision,
              try Data(contentsOf: temporary) == expectedBytes,
              let latest = try await directoryCreationResource(path),
              directoryCreationMatches(latest, path: path, collection: false),
              latest.contentLength == member.contentLength,
              directoryCreationStrongTag(latest.etag) == revision else { throw failure }
        return revision
    }
}
