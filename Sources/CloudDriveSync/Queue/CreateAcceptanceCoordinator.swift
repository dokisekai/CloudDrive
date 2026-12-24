import Foundation
import Darwin
import CryptoKit
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence

enum CreateAcceptanceStage {
    case journaled
    case payloadPublished
    case vfsRegistered
    case walPrepared
    case legacyPrepared
    case walActivated
}

struct CreateAcceptanceCoordinator {
    let syncDatabase: SQLiteConnection
    let vaultId: String
    let metadataStore: SyncMetadataStore
    let queue: OfflineSyncQueue
    let registerVFS: (FileMetadata, String, String) throws -> String

    static func makeAcceptance(
        vaultId: String,
        objectId: String,
        parentId: String,
        name: String,
        size: Int64,
        acceptedModifiedAt: Date,
        sourceURL: URL,
        targetPath: String,
        vfsRemotePath: String,
        metadataRemotePath: String?,
        isEncrypted: Bool,
        isExcluded: Bool,
        origin: SyncCreateForkOrigin? = nil,
        knownPayloadHash: String? = nil
    ) throws -> SyncCreateAcceptance {
        let attributes = try FileManager.default.attributesOfItem(atPath: sourceURL.path)
        guard (attributes[.size] as? NSNumber)?.int64Value == size else {
            throw SyncError.operationFailed("Create source size changed before acceptance")
        }
        let hash = try knownPayloadHash ?? sha256Hex(of: sourceURL)
        let acceptanceId = UUID().uuidString
        let payloadPath = SyncGenerationCommitter.payloadPath(forSha: hash, vaultId: vaultId)
        let metadata = FileMetadata(
            fileId: objectId, name: name, parentId: parentId, isDirectory: false,
            syncStatus: isExcluded ? .localOnly : .pendingUpload,
            localPath: payloadPath, remotePath: metadataRemotePath, size: size,
            localModifiedAt: acceptedModifiedAt, downloadProgress: 1)
        return SyncCreateAcceptance(
            acceptanceId: acceptanceId, vaultId: vaultId,
            generationId: UUID().uuidString, operationId: UUID().uuidString,
            legacyItemId: UUID().uuidString, stableId: "fp_\(UUID().uuidString)",
            metadata: metadata, targetPath: targetPath, vfsRemotePath: vfsRemotePath,
            payloadSourcePath: sourceURL.path,
            payloadTemporaryPath: payloadPath + ".accepting-" + acceptanceId,
            payloadPath: payloadPath, payloadSHA256: hash,
            isEncrypted: isEncrypted, isExcluded: isExcluded,
            createdAt: Date(), origin: origin)
    }

    static func sha256Hex(of url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            let bytes = try handle.read(upToCount: 1024 * 1024) ?? Data()
            if bytes.isEmpty { break }
            hasher.update(data: bytes)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    func execute(
        _ acceptance: SyncCreateAcceptance,
        persistIfMissing: Bool,
        replacementSourceURL: URL? = nil,
        retireSystemManagedStage: Bool = false,
        stageObserver: ((CreateAcceptanceStage) throws -> Void)? = nil
    ) throws -> FileMetadata {
        guard acceptance.vaultId == vaultId else {
            throw SyncError.operationFailed("Create acceptance belongs to another vault")
        }
        if let existing = try queue.createAcceptanceEntry(id: acceptance.journalId) {
            guard existing.createAcceptance == acceptance else {
                throw SyncError.operationFailed("Create acceptance journal identity changed")
            }
        } else {
            guard persistIfMissing else {
                throw SyncError.operationFailed("Create acceptance journal is missing")
            }
            // This is deliberately the first durable write in the acceptance.
            try queue.persistCommitEntry(SyncCommitEntry(
                id: acceptance.journalId, kind: .createAcceptance,
                createAcceptance: acceptance))
        }
        try stageObserver?(.journaled)

        let committer = SyncGenerationCommitter(syncDatabase: syncDatabase, vaultId: vaultId)
        // A concurrent delete/ignore may have superseded the exact WAL row before
        // both tracks were activated. That is "nothing to upload": retire the
        // acceptance (and its still-gated mirror) instead of resurrecting bytes.
        // A succeeded row retires locally too; its remote upload already happened.
        switch try committer.createOutcome(acceptance) {
        case .succeeded:
            try queue.activateCreateAcceptance(acceptance, allowMissingMirror: true)
            return acceptance.metadata
        case .superseded:
            try queue.retireSupersededCreateAcceptance(acceptance)
            return acceptance.metadata
        case .pending:
            break
        }

        try Self.publishPayload(acceptance, replacementSourceURL: replacementSourceURL)
        try stageObserver?(.payloadPublished)

        var vfsMetadata = acceptance.metadata
        vfsMetadata.remotePath = acceptance.vfsRemotePath
        let registeredStableId = try registerVFS(
            vfsMetadata, acceptance.stableId, acceptance.acceptanceId)
        guard registeredStableId == acceptance.stableId else {
            throw SyncError.operationFailed("VFS returned a different create acceptance identity")
        }
        try stageObserver?(.vfsRegistered)

        if !acceptance.isExcluded {
            _ = try committer.prepareCreate(acceptance)
            try stageObserver?(.walPrepared)
        }
        try metadataStore.persistCreateAcceptanceMetadata(acceptance.metadata)
        if acceptance.isExcluded {
            // Excluded creates have no generation/WAL row; this durable owner keeps
            // the only accepted Payloads copy out of the orphan janitor.
            try queue.registerLocalOnlyCreatePayload(acceptance)
        } else {
            try queue.persistGatedCreateAcceptance(acceptance)
        }
        try stageObserver?(.legacyPrepared)

        if !acceptance.isExcluded {
            try committer.activatePreparedCreate(acceptance)
            try stageObserver?(.walActivated)
        }
        let phase = try committer.createPhase(acceptance)
        try queue.activateCreateAcceptance(
            acceptance, allowMissingMirror: phase == "succeeded")
        // Publication verified the immutable hash payload and all durable
        // owners are active. System-managed Finder needs no separate UUID
        // copy. Retire only app staging, under the caller's journal lease;
        // failure is best-effort cleanup, never failure of the accepted save.
        if retireSystemManagedStage && !acceptance.isExcluded {
            retireRedundantStage(acceptance, source: URL(fileURLWithPath: acceptance.payloadSourcePath))
            if let replacementSourceURL, replacementSourceURL.path != acceptance.payloadSourcePath {
                retireRedundantStage(acceptance, source: replacementSourceURL)
            }
        }
        return acceptance.metadata
    }

    private func retireRedundantStage(_ acceptance: SyncCreateAcceptance, source: URL) {
        let immutable = URL(fileURLWithPath: acceptance.payloadPath)
        guard source.standardizedFileURL != immutable.standardizedFileURL else { return }
        let janitor = PayloadJanitor(syncDatabase: syncDatabase, vaultId: vaultId,
            legacyMetadataStore: metadataStore, createAcceptanceQueue: queue)
        do {
            // The janitor checks scope, regular-file identity, every journal,
            // metadata, queue and generation reference. No arbitrary user
            // source is ever removed, and a pending owner can veto cleanup.
            guard try janitor.canRemoveCompletedStage(source),
                  let facts = try? source.resourceValues(forKeys: [.fileSizeKey]),
                  Int64(facts.fileSize ?? -1) == acceptance.metadata.size,
                  try Self.sha256Hex(of: source) == acceptance.payloadSHA256 else { return }
            // publishPayload verified immutable before activation under this
            // same commit lease; independently ensure the file still exists
            // and has the expected size. It remains the queued source.
            let immutableFacts = try immutable.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
            guard immutableFacts.isRegularFile == true, immutableFacts.isSymbolicLink == false,
                  Int64(immutableFacts.fileSize ?? -1) == acceptance.metadata.size else { return }
            try FileManager.default.removeItem(at: source)
        } catch {
            Logger.shared.warning(.sync, "Accepted create staging cleanup deferred: \(error.localizedDescription)")
        }
    }

    /// Publish through a same-directory temporary file, fsync the bytes, then
    /// atomically rename with RENAME_EXCL and fsync the parent. Existing final or
    /// temporary destinations are reused only after complete size+SHA-256 proof.
    /// A uniquely owned truncated temporary is removed; if the journal's original
    /// source is gone, an optional replacement whose bytes match the journal
    /// exactly is accepted without changing any identity.
    private static func publishPayload(_ acceptance: SyncCreateAcceptance,
                                       replacementSourceURL: URL?) throws {
        try SyncGenerationCommitter.ensurePayloadDir(vaultId: acceptance.vaultId)
        let final = URL(fileURLWithPath: acceptance.payloadPath)
        let temporary = URL(fileURLWithPath: acceptance.payloadTemporaryPath)
        let fileManager = FileManager.default

        if fileManager.fileExists(atPath: final.path) {
            try verify(final, acceptance: acceptance)
            return
        }
        if fileManager.fileExists(atPath: temporary.path) {
            do {
                try verify(temporary, acceptance: acceptance)
            } catch {
                // The temporary name embeds this acceptance id, so it is uniquely
                // owned by this journal; a truncated/unverified copy is safe to drop.
                try? fileManager.removeItem(at: temporary)
            }
        }
        if !fileManager.fileExists(atPath: temporary.path) {
            var candidates = [URL(fileURLWithPath: acceptance.payloadSourcePath)]
            if let replacementSourceURL { candidates.append(replacementSourceURL) }
            var lastError: Error = SyncError.operationFailed(
                "Create acceptance source and durable payload are both unavailable")
            var published = false
            for candidate in candidates where fileManager.fileExists(atPath: candidate.path) {
                do {
                    try fileManager.copyItem(at: candidate, to: temporary)
                    let copied = try FileHandle(forWritingTo: temporary)
                    do {
                        try copied.synchronize()
                        try copied.close()
                    } catch {
                        try? copied.close()
                        throw error
                    }
                    try verify(temporary, acceptance: acceptance)
                    published = true
                    break
                } catch {
                    lastError = error
                    try? fileManager.removeItem(at: temporary)
                }
            }
            guard published else { throw lastError }
        }

        guard renamex_np(temporary.path, final.path, UInt32(RENAME_EXCL)) == 0 else {
            let code = errno
            if fileManager.fileExists(atPath: final.path) {
                // A concurrent acceptance may have published identical bytes.
                // The final path is trusted only after complete verification;
                // the still-journaled temporary copy is left fail-closed.
                try verify(final, acceptance: acceptance)
                try fsyncParent(of: final)
                return
            }
            throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO)
        }
        try fsyncParent(of: final)
        try verify(final, acceptance: acceptance)
    }

    private static func verify(_ url: URL, acceptance: SyncCreateAcceptance) throws {
        let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
        guard (attributes[.size] as? NSNumber)?.int64Value == acceptance.metadata.size,
              try sha256Hex(of: url) == acceptance.payloadSHA256 else {
            throw SyncError.operationFailed("Create acceptance payload destination failed full content verification")
        }
    }

    private static func fsyncParent(of file: URL) throws {
        let descriptor = open(file.deletingLastPathComponent().path, O_RDONLY)
        guard descriptor >= 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        defer { close(descriptor) }
        guard fsync(descriptor) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }
}
