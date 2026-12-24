import Foundation
import CloudDriveContracts

/// Gated durable directory-link MOVE. Only the tiny dir.c9r pointer and its
/// optional encrypted name move. Each method owns one bounded network phase;
/// the caller persists the exact acknowledgement before the next phase.
/// The original hashed contents (including its encrypted ID backup) are read
/// only for identity proof, and no descendant names/payload are enumerated for
/// copy, moved, or deleted.
public extension CryptomatorFormat {
    func prepareDirectoryPointerMovePlan(operationId: String, oldName: String, oldParentId: String,
                                         directoryId: String, sourcePointerETag: String, sourceBackupETag: String,
                                         sourceNameETag: String?, newName: String,
                                         newParentId: String) async throws -> DirectoryPointerMovePlan {
        let source = try makeDirectoryCreationPlan(name: oldName, parentDirectoryId: oldParentId, directoryId: directoryId)
        let target = try makeDirectoryCreationPlan(name: newName, parentDirectoryId: newParentId, directoryId: directoryId)
        guard UUID(uuidString: operationId) != nil, source.entryPath != target.entryPath,
              source.contentDirectoryPath == target.contentDirectoryPath,
              let pointerTag = directoryMoveTag(sourcePointerETag), let backupTag = directoryMoveTag(sourceBackupETag),
              (source.namePath != nil) == (sourceNameETag != nil),
              sourceNameETag == nil || directoryMoveTag(sourceNameETag) != nil else { throw StorageError.invalidOperation }
        let bytes = try await verifyDirectoryMoveLink(source, pointerTag: pointerTag,
            backupTag: backupTag, nameTag: directoryMoveTag(sourceNameETag))
        let paths = try directoryMovePaths(operationId: operationId, source: source)
        let plan = DirectoryPointerMovePlan(operationId: operationId, source: source, target: target,
            sourcePointerETag: pointerTag, sourceBackupETag: backupTag, sourceNameETag: directoryMoveTag(sourceNameETag),
            sourcePointerBytes: bytes, markerPath: paths.marker, sourceWrapperStagePath: paths.stage,
            externalStageUnused: managedMoveProofStorage.externalCleanupStageUnused)
        try validateDirectoryPointerMovePlan(plan)
        try await requireDirectoryMoveParent(target)
        try await requireDirectoryMoveAbsent(target.entryPath)
        guard try await managedMoveProofStorage.isExternalCleanupStageClear(path: plan.sourceWrapperStagePath,
                  knownUnusedByAcceptedDriver: plan.externalStageUnused) else { throw directoryMoveFailure() }
        try await verifyDirectoryMoveSource(plan)
        return plan
    }

    /// Source-scoped exact marker in the existing external managed MOVE
    /// namespace. A lost marker reply alone may be recovered by exact
    /// operation-specific bytes; a different source owner/target may not.
    func reserveDirectoryMoveMarker(_ plan: DirectoryPointerMovePlan) async throws -> DirectoryPointerMoveMarkerReceipt {
        try validateDirectoryPointerMovePlan(plan)
        try await verifyDirectoryMoveSource(plan)
        try await requireDirectoryMoveParent(plan.target)
        try await requireDirectoryMoveAbsent(plan.target.entryPath)
        let storage = managedMoveProofStorage
        let payload = try directoryMoveMarkerPayload(plan)
        let returned = try await storage.reserveManagedFileMovePlan(path: plan.markerPath, contents: payload)
        guard let tag = directoryMoveTag(returned),
              try await storage.verifyManagedFileMovePlan(path: plan.markerPath, contents: payload, expectedETag: tag) else {
            throw directoryMoveFailure()
        }
        return DirectoryPointerMoveMarkerReceipt(plan: plan, markerETag: tag)
    }

    /// Exclusive new wrapper. Unknown lost MKCOL/MKD outcome with a present
    /// wrapper must not be adopted or retried by the caller.
    func reserveDirectoryMoveWrapper(_ receipt: DirectoryPointerMoveMarkerReceipt) async throws {
        try await requireDirectoryMoveMarker(receipt)
        let plan = receipt.plan
        try await verifyDirectoryMoveSource(plan)
        try await requireDirectoryMoveParent(plan.target)
        try await requireDirectoryMoveAbsent(plan.target.entryPath)
        try Task.checkCancellation()
        try await managedMoveProofStorage.createManagedMoveWrapperIfAbsent(path: plan.target.entryPath)
        try await requireDirectoryMoveWrapperShape(plan.target.entryPath, files: [])
        try Task.checkCancellation()
    }

    func publishDirectoryMoveName(_ receipt: DirectoryPointerMoveMarkerReceipt) async throws -> String? {
        try await requireDirectoryMoveMarker(receipt)
        let plan = receipt.plan
        try await verifyDirectoryMoveSource(plan)
        try await requireDirectoryMoveWrapperShape(plan.target.entryPath, files: [])
        guard let path = plan.target.namePath, let bytes = plan.target.nameBytes else { return nil }
        try await requireDirectoryMoveAbsent(path)
        let tag = try await publishDirectoryMovePlain(path: path, bytes: bytes, maximum: 8192)
        try await requireDirectoryMoveWrapperShape(plan.target.entryPath, files: [path])
        return tag
    }

    /// Publish an exact copy of the original 1...64-byte UUID pointer, only.
    /// The original pointer is deliberately retained. A lost target PUT reply
    /// must not be converted into a returned tag by rereading matching UUID
    /// bytes; only an already durably recorded target tag may authorize old
    /// pointer removal.
    func publishDirectoryMoveTargetPointer(_ receipt: DirectoryPointerMoveMarkerReceipt,
                                           targetNameETag: String?) async throws -> String {
        try await requireDirectoryMoveMarker(receipt)
        let plan = receipt.plan
        try await verifyDirectoryMoveSource(plan)
        try await verifyDirectoryMoveTargetReservation(plan, nameETag: targetNameETag)
        try await requireDirectoryMoveAbsent(plan.target.pointerPath)
        try Task.checkCancellation()
        let targetTag = try await publishDirectoryMovePlain(path: plan.target.pointerPath,
            bytes: plan.sourcePointerBytes, maximum: 64)
        _ = try await verifyDirectoryMoveTargetWithoutMarker(plan, targetNameETag: targetNameETag,
                                                            targetPointerETag: targetTag)
        return targetTag
    }

    /// Read-only proof of a previously acknowledged target receipt. A newly
    /// observed strong version or equal UUID is not a substitute for it.
    func verifyDirectoryMoveTarget(_ receipt: DirectoryPointerMoveMarkerReceipt,
                                   targetNameETag: String?, targetPointerETag: String) async throws -> DirectoryCreationPhysicalReceipt {
        try await requireDirectoryMoveMarker(receipt)
        return try await verifyDirectoryMoveTargetWithoutMarker(receipt.plan,
            targetNameETag: targetNameETag, targetPointerETag: targetPointerETag)
    }

    /// The worker must have committed the exact target tag first. This is the
    /// only phase that conditionally removes the original dir.c9r pointer.
    func deleteDirectoryMoveSourcePointer(_ receipt: DirectoryPointerMoveMarkerReceipt,
                                          targetNameETag: String?, targetPointerETag: String) async throws {
        _ = try await verifyDirectoryMoveTarget(receipt, targetNameETag: targetNameETag, targetPointerETag: targetPointerETag)
        let plan = receipt.plan
        // Do not turn old absence into a new successful delete request. Unknown
        // or committed absence is reconciled through the read-only method.
        try await verifyDirectoryMoveSource(plan)
        try Task.checkCancellation()
        try await managedMoveProofStorage.delete(path: plan.source.pointerPath, expectedETag: plan.sourcePointerETag)
        guard try await verifyDirectoryMoveSourcePointerAbsent(receipt, targetNameETag: targetNameETag,
                                                               targetPointerETag: targetPointerETag) else { throw directoryMoveFailure() }
    }

    func verifyDirectoryMoveSourcePointerAbsent(_ receipt: DirectoryPointerMoveMarkerReceipt,
                                                targetNameETag: String?, targetPointerETag: String) async throws -> Bool {
        _ = try await verifyDirectoryMoveTarget(receipt, targetNameETag: targetNameETag, targetPointerETag: targetPointerETag)
        return try await directoryMoveIsAbsent(receipt.plan.source.pointerPath)
    }

    /// Separate source-name phase. If it had been attempted and the exact
    /// sidecar still exists, retain it; do not blindly send another DELETE.
    func cleanupDirectoryMoveSourceName(_ receipt: DirectoryPointerMoveMarkerReceipt,
                                        targetNameETag: String?, targetPointerETag: String,
                                        allowDelete: Bool) async throws {
        guard try await verifyDirectoryMoveSourcePointerAbsent(receipt, targetNameETag: targetNameETag,
                                                               targetPointerETag: targetPointerETag) else { throw directoryMoveFailure() }
        let plan = receipt.plan
        guard let namePath = plan.source.namePath, let nameBytes = plan.source.nameBytes else {
            if try await !directoryMoveIsAbsent(plan.source.entryPath) {
                try await requireDirectoryMoveWrapperShape(plan.source.entryPath, files: [])
            }
            return
        }
        if try await directoryMoveIsAbsent(namePath) {
            if try await !directoryMoveIsAbsent(plan.source.entryPath) {
                try await requireDirectoryMoveWrapperShape(plan.source.entryPath, files: [])
            }
            return
        }
        guard allowDelete, let nameTag = plan.sourceNameETag else { throw directoryMoveFailure() }
        try await requireDirectoryMoveWrapperShape(plan.source.entryPath, files: [namePath])
        guard try await readDirectoryMovePlain(path: namePath, expectedTag: nameTag, maximum: 8192) == nameBytes else {
            throw directoryMoveFailure()
        }
        _ = try await verifyDirectoryMoveTarget(receipt, targetNameETag: targetNameETag, targetPointerETag: targetPointerETag)
        try Task.checkCancellation()
        try await managedMoveProofStorage.delete(path: namePath, expectedETag: nameTag)
        guard try await directoryMoveIsAbsent(namePath) else { throw directoryMoveFailure() }
    }

    /// Independent old wrapper cleanup after the old pointer and name have
    /// confirmed absence. An attempted but still present empty wrapper may be
    /// a recreated foreign collection, and is not destroyed on replay.
    func cleanupDirectoryMoveSourceWrapper(_ receipt: DirectoryPointerMoveMarkerReceipt,
                                           targetNameETag: String?, targetPointerETag: String,
                                           allowDelete: Bool) async throws {
        guard try await verifyDirectoryMoveSourcePointerAbsent(receipt, targetNameETag: targetNameETag,
                                                               targetPointerETag: targetPointerETag) else { throw directoryMoveFailure() }
        let plan = receipt.plan
        if let namePath = plan.source.namePath {
            guard try await directoryMoveIsAbsent(namePath) else { throw directoryMoveFailure() }
        }
        let storage = managedMoveProofStorage
        guard try await storage.isExternalCleanupStageClear(path: plan.sourceWrapperStagePath,
                  knownUnusedByAcceptedDriver: plan.externalStageUnused) else { throw directoryMoveFailure() }
        if try await directoryMoveIsAbsent(plan.source.entryPath) { return }
        guard allowDelete else { throw directoryMoveFailure() }
        try await requireDirectoryMoveWrapperShape(plan.source.entryPath, files: [])
        _ = try await verifyDirectoryMoveTarget(receipt, targetNameETag: targetNameETag, targetPointerETag: targetPointerETag)
        try Task.checkCancellation()
        try await storage.removeEmptyDirectory(path: plan.source.entryPath, stagingPath: plan.sourceWrapperStagePath)
        guard try await directoryMoveIsAbsent(plan.source.entryPath),
              try await storage.isExternalCleanupStageClear(path: plan.sourceWrapperStagePath,
                  knownUnusedByAcceptedDriver: plan.externalStageUnused) else { throw directoryMoveFailure() }
    }

    /// Retire only the exact external marker, after final target proof and
    /// source wrapper absence. Unlike a user-object DELETE, the marker has
    /// operation-specific payload and version, and may be absent on replay.
    func finishDirectoryMoveMarker(_ receipt: DirectoryPointerMoveMarkerReceipt,
                                   targetNameETag: String?, targetPointerETag: String) async throws {
        let plan = receipt.plan
        try validateDirectoryPointerMovePlan(plan)
        guard directoryMoveTag(receipt.markerETag) == receipt.markerETag else { throw directoryMoveFailure() }
        _ = try await verifyDirectoryMoveTargetWithoutMarker(plan, targetNameETag: targetNameETag,
                                                            targetPointerETag: targetPointerETag)
        guard try await directoryMoveIsAbsent(plan.source.pointerPath),
              try await directoryMoveIsAbsent(plan.source.entryPath),
              try await managedMoveProofStorage.isExternalCleanupStageClear(path: plan.sourceWrapperStagePath,
                  knownUnusedByAcceptedDriver: plan.externalStageUnused) else { throw directoryMoveFailure() }
        if let sidecar = plan.source.namePath {
            guard try await directoryMoveIsAbsent(sidecar) else { throw directoryMoveFailure() }
        }
        try await managedMoveProofStorage.releaseManagedFileMovePlan(path: plan.markerPath,
            contents: directoryMoveMarkerPayload(plan), expectedETag: receipt.markerETag)
    }

    private func directoryMoveFailure() -> StorageError {
        StorageError.indeterminateMutation("Directory pointer move ownership or revision is incomplete or changed")
    }

    private func directoryMoveTag(_ value: String?) -> String? {
        guard value != "*", let tag = ContentRevision.canonicalStrongETag(value), tag != "\"*\"" else { return nil }
        return tag
    }

    private func directoryMovePaths(operationId: String, source: DirectoryCreationPlan) throws -> (marker: String, stage: String) {
        let base = managedMoveProofBasePath
        // Configured root cannot qualify a sibling transaction namespace.
        guard base != "/", UUID(uuidString: operationId) != nil else {
            throw StorageError.notSupported("Directory pointer move requires a qualified external transaction namespace")
        }
        let parent = (base as NSString).deletingLastPathComponent
        let external = (parent == "/" ? "" : parent) + "/.clouddrive-transactions/" + ContentRevision.digest(base)
        // Shared existing managed-file-move marker primitive, source scoped.
        // Payload distinguishes directory pointer operations from file moves.
        let stageIdentity = "\(operationId.utf8.count):\(operationId)\(source.entryPath.utf8.count):\(source.entryPath)"
        return (external + "/managed-file-move-" + ContentRevision.digest(source.pointerPath),
                external + "/file-move-empty-" + ContentRevision.digest(stageIdentity))
    }

    private func validateDirectoryPointerMovePlan(_ plan: DirectoryPointerMovePlan) throws {
        let source = try makeDirectoryCreationPlan(name: plan.source.name, parentDirectoryId: plan.source.parentId, directoryId: plan.source.directoryId)
        let target = try makeDirectoryCreationPlan(name: plan.target.name, parentDirectoryId: plan.target.parentId, directoryId: plan.source.directoryId)
        let paths = try directoryMovePaths(operationId: plan.operationId, source: source)
        var pointer = plan.sourcePointerBytes
        while let byte = pointer.last, byte == 10 || byte == 13 { pointer.removeLast() }
        guard source == plan.source, target == plan.target, source.entryPath != target.entryPath,
              source.directoryId == target.directoryId, source.contentDirectoryPath == target.contentDirectoryPath,
              pointer == dirIdData(from: source.directoryId), plan.sourcePointerBytes.count <= 64,
              directoryMoveTag(plan.sourcePointerETag) == plan.sourcePointerETag,
              directoryMoveTag(plan.sourceBackupETag) == plan.sourceBackupETag,
              (plan.sourceNameETag != nil) == (source.namePath != nil),
              plan.sourceNameETag == nil || directoryMoveTag(plan.sourceNameETag) == plan.sourceNameETag,
              paths.marker == plan.markerPath, paths.stage == plan.sourceWrapperStagePath else { throw StorageError.invalidOperation }
    }

    private func directoryMoveMarkerPayload(_ plan: DirectoryPointerMovePlan) throws -> Data {
        try validateDirectoryPointerMovePlan(plan)
        // No plaintext filenames or registry/local owner IDs in remote marker.
        return try JSONEncoder().encode(["managed-directory-pointer-v1", plan.operationId,
            plan.source.pointerPath, plan.target.pointerPath, plan.source.contentDirectoryPath,
            plan.sourcePointerETag, plan.sourceBackupETag, plan.sourceNameETag ?? "",
            plan.sourcePointerBytes.base64EncodedString(), plan.source.namePath ?? "",
            plan.target.namePath ?? "", plan.source.nameBytes?.base64EncodedString() ?? "",
            plan.target.nameBytes?.base64EncodedString() ?? "", plan.sourceWrapperStagePath,
            plan.externalStageUnused ? "native-rmdir" : "verify-stage"])
    }

    private func requireDirectoryMoveMarker(_ receipt: DirectoryPointerMoveMarkerReceipt) async throws {
        try validateDirectoryPointerMovePlan(receipt.plan)
        guard directoryMoveTag(receipt.markerETag) == receipt.markerETag,
              try await managedMoveProofStorage.verifyManagedFileMovePlan(path: receipt.plan.markerPath,
                  contents: directoryMoveMarkerPayload(receipt.plan), expectedETag: receipt.markerETag) else { throw directoryMoveFailure() }
    }

    private func verifyDirectoryMoveSource(_ plan: DirectoryPointerMovePlan) async throws {
        let bytes = try await verifyDirectoryMoveLink(plan.source, pointerTag: plan.sourcePointerETag,
            backupTag: plan.sourceBackupETag, nameTag: plan.sourceNameETag)
        guard bytes == plan.sourcePointerBytes else { throw directoryMoveFailure() }
    }

    /// Exact fixed-object proof for pointer MOVE. Unlike a directory deletion
    /// or initial creation receipt, MOVE never owns the directory's children,
    /// so listing them provides no additional authority and scales poorly.
    /// Verify only the exact known wrapper shape, original pointer and name,
    /// original encrypted ID backup, and hashed content directory identity.
    private func verifyDirectoryMoveLink(_ layout: DirectoryCreationPlan,
                                         pointerTag: String, backupTag: String,
                                         nameTag: String?) async throws -> Data {
        let expectedID = dirIdData(from: layout.directoryId)
        let wrapperFiles = Set([layout.pointerPath] + (layout.namePath.map { [$0] } ?? []))
        guard directoryMoveTag(pointerTag) == pointerTag,
              directoryMoveTag(backupTag) == backupTag,
              (layout.namePath != nil) == (nameTag != nil) else { throw directoryMoveFailure() }
        try await requireDirectoryMoveWrapperShape(layout.entryPath, files: wrapperFiles)
        let bytes = try await readDirectoryMovePlain(path: layout.pointerPath, expectedTag: pointerTag, maximum: 64)
        var trimmed = bytes
        while let byte = trimmed.last, byte == 10 || byte == 13 { trimmed.removeLast() }
        guard trimmed == expectedID else { throw directoryMoveFailure() }
        if let path = layout.namePath, let expected = layout.nameBytes, let nameTag {
            guard directoryMoveTag(nameTag) == nameTag,
                  try await readDirectoryMovePlain(path: path, expectedTag: nameTag, maximum: 8192) == expected else {
                throw directoryMoveFailure()
            }
        } else if layout.namePath != nil || nameTag != nil { throw directoryMoveFailure() }
        guard let content = try await directoryMoveResource(layout.contentDirectoryPath),
              directoryMoveMatches(content, path: layout.contentDirectoryPath, isDirectory: true),
              let backup = try await directoryMoveResource(layout.backupPath),
              directoryMoveMatches(backup, path: layout.backupPath, isDirectory: false),
              backup.contentLength > 0, backup.contentLength <= 8192,
              directoryMoveTag(backup.etag) == backupTag else { throw directoryMoveFailure() }
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("cd-dir-move-backup-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: local) }
        let returned = try await downloadFile(remotePath: layout.backupPath, to: local,
            expectedETag: backupTag, maximumCiphertextBytes: backup.contentLength)
        guard directoryMoveTag(returned) == backupTag, try Data(contentsOf: local) == expectedID else {
            throw directoryMoveFailure()
        }
        // Revalidate all proof-bearing members following the encrypted read.
        // No direct-child listing of the hash directory is needed here.
        try await requireDirectoryMoveWrapperShape(layout.entryPath, files: wrapperFiles)
        guard let finalContent = try await directoryMoveResource(layout.contentDirectoryPath),
              directoryMoveMatches(finalContent, path: layout.contentDirectoryPath, isDirectory: true),
              let finalBackup = try await directoryMoveResource(layout.backupPath),
              directoryMoveMatches(finalBackup, path: layout.backupPath, isDirectory: false),
              finalBackup.contentLength == backup.contentLength,
              directoryMoveTag(finalBackup.etag) == backupTag,
              let finalPointer = try await directoryMoveResource(layout.pointerPath),
              directoryMoveMatches(finalPointer, path: layout.pointerPath, isDirectory: false),
              finalPointer.contentLength == Int64(bytes.count),
              directoryMoveTag(finalPointer.etag) == pointerTag else { throw directoryMoveFailure() }
        if let path = layout.namePath, let expected = layout.nameBytes, let nameTag {
            guard let finalName = try await directoryMoveResource(path),
                  directoryMoveMatches(finalName, path: path, isDirectory: false),
                  finalName.contentLength == Int64(expected.count),
                  directoryMoveTag(finalName.etag) == nameTag else { throw directoryMoveFailure() }
        }
        try Task.checkCancellation()
        return bytes
    }

    private func verifyDirectoryMoveTargetReservation(_ plan: DirectoryPointerMovePlan, nameETag: String?) async throws {
        let target = plan.target
        guard (nameETag != nil) == (target.namePath != nil) else { throw directoryMoveFailure() }
        if let path = target.namePath, let bytes = target.nameBytes, let tag = directoryMoveTag(nameETag) {
            try await requireDirectoryMoveWrapperShape(target.entryPath, files: [path])
            guard try await readDirectoryMovePlain(path: path, expectedTag: tag, maximum: 8192) == bytes else { throw directoryMoveFailure() }
        } else {
            guard target.namePath == nil else { throw directoryMoveFailure() }
            try await requireDirectoryMoveWrapperShape(target.entryPath, files: [])
        }
    }

    private func verifyDirectoryMoveTargetWithoutMarker(_ plan: DirectoryPointerMovePlan,
                                                        targetNameETag: String?, targetPointerETag: String) async throws -> DirectoryCreationPhysicalReceipt {
        let target = plan.target
        guard let pointerTag = directoryMoveTag(targetPointerETag),
              (target.namePath != nil) == (targetNameETag != nil),
              targetNameETag == nil || directoryMoveTag(targetNameETag) != nil else { throw directoryMoveFailure() }
        let nameTag = directoryMoveTag(targetNameETag)
        let bytes = try await verifyDirectoryMoveLink(target, pointerTag: pointerTag,
            backupTag: plan.sourceBackupETag, nameTag: nameTag)
        guard bytes == plan.sourcePointerBytes else { throw directoryMoveFailure() }
        return DirectoryCreationPhysicalReceipt(directoryId: target.directoryId, name: target.name,
            parentId: target.parentId, entryPath: target.entryPath, contentDirectoryPath: target.contentDirectoryPath,
            pointerETag: pointerTag, backupETag: plan.sourceBackupETag, nameETag: nameTag)
    }

    private func directoryMoveResource(_ path: String) async throws -> StorageResource? {
        do { return try await managedMoveProofStorage.currentResource(path: path) }
        catch StorageError.notFound { return nil }
        catch StorageError.serverError(let code, _) where code == 404 { return nil }
    }
    private func directoryMoveIsAbsent(_ path: String) async throws -> Bool {
        guard try await directoryMoveResource(path) == nil else { return false }
        return try await !managedMoveProofStorage.exists(path: path)
    }
    private func requireDirectoryMoveAbsent(_ path: String) async throws {
        guard try await directoryMoveIsAbsent(path) else { throw StorageError.serverError(statusCode: 412, message: "Directory move target is occupied") }
    }
    private func directoryMoveMatches(_ resource: StorageResource, path: String, isDirectory: Bool) -> Bool {
        let actual = resource.isDirectory && resource.path.hasSuffix("/") ? String(resource.path.dropLast()) : resource.path
        return actual == path && resource.isDirectory == isDirectory
            && resource.displayName == (path as NSString).lastPathComponent && resource.contentLength >= 0
    }
    private func requireDirectoryMoveParent(_ target: DirectoryCreationPlan) async throws {
        let path = try getDirPath(dirId: dirIdData(from: target.parentId))
        guard let resource = try await directoryMoveResource(path),
              directoryMoveMatches(resource, path: path, isDirectory: true) else { throw directoryMoveFailure() }
    }
    private func requireDirectoryMoveWrapperShape(_ path: String, files: Set<String>) async throws {
        guard let collection = try await directoryMoveResource(path),
              directoryMoveMatches(collection, path: path, isDirectory: true) else { throw directoryMoveFailure() }
        let listed = try await managedMoveProofStorage.listDirectoryPhysicalMetadata(path: path)
        var names = Set<String>()
        guard listed.count == files.count else { throw directoryMoveFailure() }
        for entry in listed {
            guard files.contains(entry.path), directoryMoveMatches(entry, path: entry.path, isDirectory: false),
                  (entry.path as NSString).deletingLastPathComponent == path, names.insert(entry.path).inserted else {
                throw directoryMoveFailure()
            }
        }
        guard names == files else { throw directoryMoveFailure() }
    }
    private func readDirectoryMovePlain(path: String, expectedTag: String, maximum: Int64) async throws -> Data {
        let storage = managedMoveProofStorage
        guard let member = try await directoryMoveResource(path), directoryMoveMatches(member, path: path, isDirectory: false),
              member.contentLength > 0, member.contentLength <= maximum,
              let tag = directoryMoveTag(expectedTag), directoryMoveTag(member.etag) == tag else { throw directoryMoveFailure() }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("cd-dir-move-proof-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let delivered = try await storage.downloadFile(path: path, to: temporary, expectedETag: tag,
                                                       maximumBytes: member.contentLength, progress: { _ in })
        let bytes = try Data(contentsOf: temporary)
        guard directoryMoveTag(delivered) == tag, Int64(bytes.count) == member.contentLength,
              let latest = try await directoryMoveResource(path), directoryMoveMatches(latest, path: path, isDirectory: false),
              latest.contentLength == member.contentLength, directoryMoveTag(latest.etag) == tag else { throw directoryMoveFailure() }
        return bytes
    }
    private func publishDirectoryMovePlain(path: String, bytes: Data, maximum: Int64) async throws -> String {
        guard !bytes.isEmpty, Int64(bytes.count) <= maximum else { throw StorageError.invalidOperation }
        let temporary = FileManager.default.temporaryDirectory.appendingPathComponent("cd-dir-move-publish-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        try bytes.write(to: temporary)
        try Task.checkCancellation()
        let returned = try await managedMoveProofStorage.uploadFile(localURL: temporary, to: path, mode: .createIfAbsent, progress: { _ in })
        guard let tag = directoryMoveTag(returned),
              try await readDirectoryMovePlain(path: path, expectedTag: tag, maximum: maximum) == bytes else { throw directoryMoveFailure() }
        return tag
    }
}
