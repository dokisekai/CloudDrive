//
//  CreateAcceptanceRegression.swift
//  CloudDriveCoreTests
//
//  Journal-first new-file acceptance (`acceptCreatedFile`) focused regression:
//    T-1  normal create: exact identity persistence (1 generation / WAL / legacy
//         row / exact link / 1 `added` event), payload content-addressed, both
//         tracks ready only after activation.
//    T-2  every fault point (journal, payload, VFS, WAL prepared, metadata gated
//         legacy+link, WAL activation): nothing ready/claimable/networked before
//         both-track activation; cold reopen + replayed journal keeps the exact
//         stable/object/generation/WAL/legacy IDs and produces no duplicates.
//    T-3  retry idempotency: a matching pending acceptance is reused (same IDs,
//         no duplicates); a non-matching one fails closed.
//    T-4  WAL scheduling gate (schema v5): a committed create row whose acceptance
//         journal is still pending is invisible to nextReady/claim, and nextReady
//         continues past it; pure-WAL compatibility only for NULL acceptance IDs.
//    T-5  create-412 fork: exact lineage, independent same-hash/same-prefix forks,
//         retry after rename/status change, fork-of-fork suppression, ambiguous
//         origin failure with zero writes, lineage surviving original deletion.
//    T-6  payload janitor: malformed create journals fail closed; a pending
//         acceptance protects staging+Payloads in the initial snapshot AND in the
//         pre-delete recheck; production wiring passes the acceptance queue.
//    T-7  completion receipt identity validation + earliest upload-proof wakeup.
//
//  Fixtures are isolated per vault UUID (payload/metadata/queue/sync_v2 all keyed
//  by the vault), so each fault point starts from a clean durable state.
//

import Foundation
import SQLite3
import CryptoKit
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import CloudDriveStorage
@testable import CloudDriveSync

private enum CAAFailure: Error, CustomStringConvertible {
    case injected
    case assertion(String)
    var description: String {
        switch self {
        case .injected: return "injected fault"
        case .assertion(let message): return message
        }
    }
}

/// Minimal vault stub with the production token contract: a preallocated create
/// identity is registered once and re-registration is accepted only for the exact
/// same token/snapshot. No network is ever reachable from this stub.
private final class CAAVaultStub: SyncVaultAccess {
    let vaultId: String?
    var isEncrypted = false
    var systemManagedLocalStorage = false
    private(set) var registrations: [String: (stableId: String, token: String, metadata: FileMetadata)] = [:]
    private(set) var tokens: [String: String] = [:]

    init(vaultId: String) { self.vaultId = vaultId }

    func registerCreateAcceptanceForSync(_ metadata: FileMetadata,
                                         expectedStableId: String,
                                         acceptanceToken: String) throws -> String {
        if let existing = registrations[metadata.fileId] {
            guard existing.stableId == expectedStableId,
                  existing.token == acceptanceToken,
                  existing.metadata == metadata else {
                throw CAAFailure.assertion("VFS create acceptance re-registered with different ownership: stable \(existing.stableId) vs \(expectedStableId), token \(existing.token) vs \(acceptanceToken), metadataEqual=\(existing.metadata == metadata)")
            }
            return existing.stableId
        }
        guard tokens[acceptanceToken] == nil else {
            throw CAAFailure.assertion("VFS create acceptance token reused by another object")
        }
        registrations[metadata.fileId] = (expectedStableId, acceptanceToken, metadata)
        tokens[acceptanceToken] = metadata.fileId
        return expectedStableId
    }

    func hasCreateAcceptanceAnchor(acceptanceId: String, objectId: String,
                                   stableId: String) throws -> Bool {
        guard tokens[acceptanceId] == objectId else { return false }
        return registrations[objectId]?.stableId == stableId
    }

    func forgetRegistration(fileId: String) {
        registrations.removeValue(forKey: fileId)
        tokens = tokens.filter { $0.value != fileId }
    }

    func uploadSourceStableIdentifier(for id: String) throws -> String? {
        registrations[id]?.stableId
    }

    func resolveItemIdentifier(_ id: String) throws -> String { id }
    func resolveLegacyItemIdentifier(_ id: String) throws -> String { id }

    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?,
                    progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        throw CAAFailure.assertion("Create acceptance must not contact the network")
    }
    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws {}
    func deleteFromLocalDatabaseOnly(itemId: String) {}
    func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws {}
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem {
        throw CAAFailure.assertion("Create acceptance must not create directories")
    }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws {}
}

// MARK: - SQLite helpers

private func caaCount(_ handle: OpaquePointer, _ sql: String, _ binds: [String] = []) throws -> Int64 {
    let statement = try SQLiteStatement(db: handle, sql: sql)
    for (index, value) in binds.enumerated() { statement.bindText(value, at: Int32(index + 1)) }
    let code = statement.step()
    guard code == SQLITE_ROW else { throw CAAFailure.assertion("scalar query failed (SQLite \(code)): \(sql)") }
    return statement.columnInt64(at: 0)
}

private func caaText(_ handle: OpaquePointer, _ sql: String, _ binds: [String] = []) throws -> String? {
    let statement = try SQLiteStatement(db: handle, sql: sql)
    for (index, value) in binds.enumerated() { statement.bindText(value, at: Int32(index + 1)) }
    switch statement.step() {
    case SQLITE_ROW: return statement.columnOptionalText(at: 0)
    case SQLITE_DONE: return nil
    default: throw CAAFailure.assertion("text query failed: \(sql)")
    }
}

private func caaOptionalInt64(_ handle: OpaquePointer, _ sql: String, _ binds: [String] = []) throws -> Int64? {
    let statement = try SQLiteStatement(db: handle, sql: sql)
    for (index, value) in binds.enumerated() { statement.bindText(value, at: Int32(index + 1)) }
    switch statement.step() {
    case SQLITE_ROW: return statement.columnOptionalInt64(at: 0)
    case SQLITE_DONE: return nil
    default: throw CAAFailure.assertion("numeric query failed: \(sql)")
    }
}

private func caaExecute(_ handle: OpaquePointer, _ sql: String, _ binds: [String] = []) throws {
    let statement = try SQLiteStatement(db: handle, sql: sql)
    for (index, value) in binds.enumerated() { statement.bindText(value, at: Int32(index + 1)) }
    guard statement.step() == SQLITE_DONE else {
        throw CAAFailure.assertion("statement failed: \(sql)")
    }
}

private func caaSha256(_ data: Data) -> String {
    SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
}

// MARK: - Suite entry

public func runCreateAcceptanceRegressionTests() throws {
    let directorySource = try String(contentsOfFile: "Sources/CloudDriveFileProvider/Operations/FileProviderExtension+CreateDirectory.swift", encoding: .utf8)
    guard let durableDispatch = directorySource.range(of: "try acceptEncryptedFinderDirectory("),
          let oldOnlineDispatch = directorySource.range(of: "let vfsItem = try await self.vfs.createDirectory("),
          durableDispatch.lowerBound < oldOnlineDispatch.lowerBound,
          directorySource.contains("try syncManager.acceptSavePersistent("),
          directorySource.contains(".encryptedCreateDirectory(directoryId: id,"),
          directorySource.contains("metadata.fileId == requestedId"),
          directorySource.contains("queuedVault == vaultId"),
          directorySource.contains("NSFileProviderError(.filenameCollision)") else {
        throw CAAFailure.assertion("Finder encrypted mkdir persists and replays an exact accepted UUID before any network write")
    }

    var checks = 0
    func expect(_ condition: Bool, _ message: String) throws {
        guard condition else { throw CAAFailure.assertion(message) }
        checks += 1
        print("  [CreateAcceptance] PASSED: \(message)")
    }
    func expectThrows(_ label: String, _ body: () throws -> Void) throws {
        var threw = false
        do { try body() } catch { threw = true }
        try expect(threw, "\(label): expected an explicit failure")
    }

    print("\n========================================")
    print("  Running create acceptance regressions (journal-first create / WAL gate)")
    print("========================================")

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-create-acceptance-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    var createdVaults: [String] = []
    defer {
        for vault in createdVaults {
            try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault))
        }
        try? FileManager.default.removeItem(at: root)
    }
    func newVault(_ label: String) -> String {
        let vault = "caa-\(label)-\(UUID().uuidString)"
        createdVaults.append(vault)
        return vault
    }
    func makeService(_ vault: String, _ directory: URL) -> SyncService {
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return SyncService(
            vaultId: vault,
            metadataStore: SyncMetadataStore(
                metadataURL: directory.appendingPathComponent("metadata.db"), vaultId: vault),
            queue: OfflineSyncQueue(queueURL: directory.appendingPathComponent("queue.db")),
            automaticallyProcessesQueue: false,
            notifiesFileProvider: false)
    }
    func writePayload(_ directory: URL, _ name: String, _ bytes: Data) throws -> URL {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try bytes.write(to: url)
        return url
    }
    func walQueue(_ service: SyncService, _ vault: String) throws -> SyncOperationsWALQueue {
        guard let db = service.syncDatabase else {
            throw CAAFailure.assertion("Create acceptance requires sync_v2")
        }
        return SyncOperationsWALQueue(syncDatabase: db, vaultId: vault, legacyQueue: service.queue)
    }
    func handle(_ service: SyncService) throws -> OpaquePointer {
        guard let db = service.syncDatabase else {
            throw CAAFailure.assertion("Create acceptance requires sync_v2")
        }
        return try db.getHandle()
    }

    // System-managed Finder keeps its own content. The durable hash payload
    // owns the queued save; a redundant UUID stage must not block later upgrades.
    do {
        let vault = newVault("system-stage-reclaim")
        let service = makeService(vault, root.appendingPathComponent("system-stage-reclaim"))
        let stub = CAAVaultStub(vaultId: vault)
        stub.systemManagedLocalStorage = true
        service.activeVFS = stub
        let stageDir = CloudDrivePaths.vaultDirectory(for: vault).appendingPathComponent("pending_uploads")
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true)
        let bytes = Data("durable system payload".utf8)
        let staged = try writePayload(stageDir, UUID().uuidString + ".txt", bytes)
        let accepted = try service.acceptCreatedFile(payloadURL: staged, objectId: "/stage.txt", parentId: "ROOT",
            name: "stage.txt", remotePath: "/stage.txt", size: Int64(bytes.count), acceptedModifiedAt: Date(), isExcluded: false)
        let hash = caaSha256(bytes)
        let immutable = URL(fileURLWithPath: SyncGenerationCommitter.payloadPath(forSha: hash, vaultId: vault))
        try expect(!FileManager.default.fileExists(atPath: staged.path), "System-managed accepted create retires redundant UUID stage")
        try expect(try Data(contentsOf: immutable) == bytes && accepted.metadata.localPath == immutable.path,
                   "Accepted generation's immutable bytes are unchanged and still available to upload")
        try expect(try service.queue.pendingCommitEntries().isEmpty, "System stage cleanup happens only after journal retirement")
        let excluded = try writePayload(stageDir, UUID().uuidString + ".txt", Data("excluded".utf8))
        _ = try service.acceptCreatedFile(payloadURL: excluded, objectId: "/excluded.txt", parentId: "ROOT",
            name: "excluded.txt", remotePath: "/excluded.txt", size: 8, acceptedModifiedAt: Date(), isExcluded: true)
        try expect(FileManager.default.fileExists(atPath: excluded.path), "Excluded local-only source remains protected")
        let externalDir = root.appendingPathComponent("external-system-stage")
        try FileManager.default.createDirectory(at: externalDir, withIntermediateDirectories: true)
        let external = try writePayload(externalDir, "external.txt", bytes)
        _ = try service.acceptCreatedFile(payloadURL: external, objectId: "/external.txt", parentId: "ROOT",
            name: "external.txt", remotePath: "/external.txt", size: Int64(bytes.count), acceptedModifiedAt: Date(), isExcluded: false)
        try expect(FileManager.default.fileExists(atPath: external.path), "Never remove an input outside app-owned staging")
        let interrupted = try writePayload(stageDir, UUID().uuidString + ".txt", bytes)
        service.journalFaultInjector = { if $0 == .createAcceptanceWALActivated { throw CAAFailure.injected } }
        do {
            _ = try service.acceptCreatedFile(payloadURL: interrupted, objectId: "/interrupted.txt", parentId: "ROOT",
                name: "interrupted.txt", remotePath: "/interrupted.txt", size: Int64(bytes.count), acceptedModifiedAt: Date(), isExcluded: false)
            throw CAAFailure.assertion("Expected interrupted create")
        } catch CAAFailure.injected {}
        try expect(FileManager.default.fileExists(atPath: interrupted.path), "Interrupted acceptance retains its original staging source")
        service.journalFaultInjector = nil
    }

    // MARK: - T-1 normal create

    do {
        let vault = newVault("normal")
        let directory = root.appendingPathComponent("normal")
        let service = makeService(vault, directory)
        let stub = CAAVaultStub(vaultId: vault)
        service.activeVFS = stub
        let bytes = Data("create acceptance payload".utf8)
        let payload = try writePayload(directory, "source.txt", bytes)
        let accepted = try service.acceptCreatedFile(
            payloadURL: payload, objectId: "/normal.txt", parentId: "ROOT", name: "normal.txt",
            remotePath: "/normal.txt", size: Int64(bytes.count),
            acceptedModifiedAt: Date(), isExcluded: false)
        let hash = caaSha256(bytes)
        let expectedPayloadPath = SyncGenerationCommitter.payloadPath(forSha: hash, vaultId: vault)
        try expect(accepted.metadata.localPath == expectedPayloadPath,
                   "T-1 accepted metadata must point at the immutable payload")
        try expect(FileManager.default.fileExists(atPath: expectedPayloadPath)
            && (try Data(contentsOf: URL(fileURLWithPath: expectedPayloadPath))) == bytes,
                   "T-1 published payload must be byte-exact")
        try expect(try service.queue.pendingCommitEntries().isEmpty,
                   "T-1 a completed acceptance must retire its journal")
        try expect(stub.registrations["/normal.txt"]?.stableId == accepted.sourceStableId,
                   "T-1 VFS registration must use the accepted stable identity")
        let h = try handle(service)
        try expect(try caaCount(h, "SELECT COUNT(*) FROM sync_items WHERE vault_id=? AND object_id=?",
                                [vault, "/normal.txt"]) == 1,
                   "T-1 exactly one sync_items row")
        try expect(try caaText(h, "SELECT current_generation FROM sync_items WHERE vault_id=? AND object_id=?",
                               [vault, "/normal.txt"]) == accepted.generationId,
                   "T-1 sync_items must own the accepted generation")
        try expect(try caaCount(h, """
            SELECT COUNT(*) FROM item_generations WHERE vault_id=? AND object_id=?
              AND generation_id=? AND is_dirty=1 AND payload_path=? AND sha256=?
            """, [vault, "/normal.txt", accepted.generationId, expectedPayloadPath, hash]) == 1,
                   "T-1 exactly one dirty generation with accepted payload proof")
        try expect(try caaCount(h, """
            SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id=? AND operation_id=?
              AND object_id=? AND operation_type='createFile' AND phase='committed'
              AND generation=? AND source_stable_id=? AND create_acceptance_id IS NOT NULL
            """, [vault, accepted.operationId, "/normal.txt", accepted.generationId,
                  accepted.sourceStableId]) == 1,
                   "T-1 exactly one committed WAL row carrying the acceptance gate id")
        try expect(try caaCount(h, """
            SELECT COUNT(*) FROM sync_change_log WHERE vault_id=? AND object_id=? AND change_type='added'
            """, [vault, "/normal.txt"]) == 1,
                   "T-1 exactly one added enumeration event")
        let qh = try service.queue.conn.getHandle()
        try expect(try caaCount(qh, """
            SELECT COUNT(*) FROM sync_queue WHERE id=? AND file_id=?
              AND create_acceptance_ready=1 AND source_stable_id=?
            """, [accepted.legacyItemId, "/normal.txt", accepted.sourceStableId]) == 1,
                   "T-1 exactly one activated legacy mirror with the accepted stable id")
        try expect(try caaOptionalInt64(qh, "SELECT accepted_size FROM sync_queue WHERE id=?",
                                        [accepted.legacyItemId]) == Int64(bytes.count),
                   "T-1 legacy mirror must pin the accepted plaintext size")
        try expect(try caaCount(qh, """
            SELECT COUNT(*) FROM sync_wal_legacy_links WHERE wal_operation_id=? AND legacy_item_id=?
            """, [accepted.operationId, accepted.legacyItemId]) == 1,
                   "T-1 exact WAL↔legacy link must be durable (no thread handoff needed)")
        try expect(try walQueue(service, vault).nextReadyWAL()?.operationId == accepted.operationId,
                   "T-1 WAL row becomes ready only after activation")
        try expect(try service.queue.nextReadyItem()?.id == accepted.legacyItemId,
                   "T-1 legacy mirror becomes ready only after activation")
        // A cache publication failure (outside sync ownership) must leave the
        // accepted payload and queue row uploadable: acceptance never depends on
        // the cache layer having materialized its copy.
        try expect(try caaOptionalInt64(h, """
            SELECT is_dirty FROM item_generations WHERE generation_id=?
            """, [accepted.generationId]) == 1,
                   "T-1 missing cache copy must not dirty/clear the accepted generation")
    }

    // MARK: - T-2 fault points (cold reopen, journal replay, no duplicates)

    let faultPoints: [(String, SyncService.JournalFaultPoint)] = [
        ("journaled", .createAcceptanceJournaled),
        ("payload", .createAcceptancePayloadPublished),
        ("vfs", .createAcceptanceVFSRegistered),
        ("wal-prepared", .createAcceptanceWALPrepared),
        ("legacy", .createAcceptanceLegacyPrepared),
        ("wal-activated", .createAcceptanceWALActivated),
    ]
    for (label, point) in faultPoints {
        let vault = newVault("fault-\(label)")
        let directory = root.appendingPathComponent("fault-\(label)")
        let first = makeService(vault, directory)
        let stub = CAAVaultStub(vaultId: vault)
        first.activeVFS = stub
        let bytes = Data("create acceptance fault \(label)".utf8)
        let payload = try writePayload(directory, "source.txt", bytes)
        let objectId = "/fault-\(label).txt"
        first.journalFaultInjector = { injected in
            if injected == point { throw CAAFailure.injected }
        }
        do {
            _ = try first.acceptCreatedFile(
                payloadURL: payload, objectId: objectId, parentId: "ROOT",
                name: "fault-\(label).txt", remotePath: objectId, size: Int64(bytes.count),
                acceptedModifiedAt: Date(timeIntervalSince1970: 1_700_000_000), isExcluded: false)
            throw CAAFailure.assertion("T-2 \(label): expected the injected fault")
        } catch CAAFailure.injected {}
        try expect(first.getStorageClient() == nil,
                   "T-2 \(label): acceptance must not require a storage client")
        let pending = try first.queue.pendingCommitEntries()
        try expect(pending.count == 1 && pending[0].kind == .createAcceptance,
                   "T-2 \(label): exactly one pending acceptance journal")
        guard let acceptance = pending[0].createAcceptance else {
            throw CAAFailure.assertion("T-2 \(label): journal lost its acceptance payload")
        }
        if label == "wal-activated" {
            let h = try handle(first)
            try expect(try caaText(h, "SELECT phase FROM sync_operations_wal WHERE operation_id=?",
                                   [acceptance.operationId]) == "committed",
                       "T-2 wal-activated: WAL row is already committed at the crash point")
        }

        // Cold reopen: a fresh process has no thread-local WAL handoff.
        let reopened = makeService(vault, directory)
        let reopenedWAL = try walQueue(reopened, vault)
        try expect(try reopened.queue.nextReadyItem() == nil,
                   "T-2 \(label): no legacy work may become ready before activation")
        try expect(try reopenedWAL.nextReadyWAL() == nil,
                   "T-2 \(label): no WAL work may become ready before activation")
        try expect(try reopenedWAL.claimWAL(operationId: acceptance.operationId) == nil,
                   "T-2 \(label): the WAL row must not be claimable before activation")

        // configure() replays after the VFS is installed and before scheduling.
        let replayStub = CAAVaultStub(vaultId: vault)
        reopened.activeVFS = replayStub
        try reopened.withJournalCommit {}
        try expect(try reopened.queue.pendingCommitEntries().isEmpty,
                   "T-2 \(label): replay must retire the acceptance journal")
        try expect(replayStub.registrations[objectId]?.stableId == acceptance.stableId,
                   "T-2 \(label): replay must reuse the accepted stable identity")

        let h = try handle(reopened)
        try expect(try caaCount(h, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id=? AND object_id=?",
                                [vault, objectId]) == 1,
                   "T-2 \(label): exactly one WAL row after replay")
        try expect(try caaText(h, "SELECT operation_id FROM sync_operations_wal WHERE vault_id=? AND object_id=?",
                               [vault, objectId]) == acceptance.operationId,
                   "T-2 \(label): replay must keep the accepted WAL operation id")
        try expect(try caaText(h, "SELECT generation FROM sync_operations_wal WHERE operation_id=?",
                               [acceptance.operationId]) == acceptance.generationId,
                   "T-2 \(label): replay must keep the accepted generation")
        try expect(try caaText(h, "SELECT source_stable_id FROM sync_operations_wal WHERE operation_id=?",
                               [acceptance.operationId]) == acceptance.stableId,
                   "T-2 \(label): replay must keep the accepted WAL stable id")
        try expect(try caaCount(h, "SELECT COUNT(*) FROM item_generations WHERE vault_id=? AND object_id=?",
                                [vault, objectId]) == 1,
                   "T-2 \(label): exactly one generation after replay")
        try expect(try caaCount(h, """
            SELECT COUNT(*) FROM sync_change_log WHERE vault_id=? AND object_id=? AND change_type='added'
            """, [vault, objectId]) == 1,
                   "T-2 \(label): exactly one added event after replay")
        let qh = try reopened.queue.conn.getHandle()
        try expect(try caaCount(qh, "SELECT COUNT(*) FROM sync_queue WHERE file_id=?", [objectId]) == 1,
                   "T-2 \(label): exactly one legacy mirror after replay")
        try expect(try caaCount(qh, "SELECT COUNT(*) FROM sync_queue WHERE id=? AND create_acceptance_ready=1",
                                [acceptance.legacyItemId]) == 1,
                   "T-2 \(label): replay must activate the exact legacy mirror")
        try expect(try caaCount(qh, """
            SELECT COUNT(*) FROM sync_wal_legacy_links WHERE wal_operation_id=? AND legacy_item_id=?
            """, [acceptance.operationId, acceptance.legacyItemId]) == 1,
                   "T-2 \(label): the exact WAL↔legacy link survives a cold reopen")
        try expect(try reopenedWAL.nextReadyWAL()?.operationId == acceptance.operationId,
                   "T-2 \(label): the WAL row is ready after activation")
        try expect(try reopened.queue.nextReadyItem()?.id == acceptance.legacyItemId,
                   "T-2 \(label): the legacy mirror is ready after activation")
    }

    // MARK: - T-3 retry idempotency

    do {
        let vault = newVault("retry")
        let directory = root.appendingPathComponent("retry")
        let service = makeService(vault, directory)
        let stub = CAAVaultStub(vaultId: vault)
        service.activeVFS = stub
        let bytes = Data("retried create payload".utf8)
        let payload = try writePayload(directory, "source.bin", bytes)
        let acceptedModifiedAt = Date(timeIntervalSince1970: 1_700_000_100)
        service.journalFaultInjector = {
            if $0 == .createAcceptanceWALActivated { throw CAAFailure.injected }
        }
        do {
            _ = try service.acceptCreatedFile(
                payloadURL: payload, objectId: "/retry.bin", parentId: "ROOT", name: "retry.bin",
                remotePath: "/retry.bin", size: Int64(bytes.count),
                acceptedModifiedAt: acceptedModifiedAt, isExcluded: false)
            throw CAAFailure.assertion("T-3: expected the pre-retire fault")
        } catch CAAFailure.injected {}
        guard let pending = try service.queue.pendingCommitEntries().first?.createAcceptance else {
            throw CAAFailure.assertion("T-3: missing pending acceptance")
        }
        service.journalFaultInjector = nil
        let retried = try service.acceptCreatedFile(
            payloadURL: payload, objectId: "/retry.bin", parentId: "ROOT", name: "retry.bin",
            remotePath: "/retry.bin", size: Int64(bytes.count),
            acceptedModifiedAt: acceptedModifiedAt, isExcluded: false)
        try expect(retried.generationId == pending.generationId
            && retried.operationId == pending.operationId
            && retried.legacyItemId == pending.legacyItemId
            && retried.sourceStableId == pending.stableId,
                   "T-3 a pre-retire retry must reuse the exact accepted identities")
        try expect(try service.queue.pendingCommitEntries().isEmpty,
                   "T-3 the reused acceptance must retire its journal")
        let h = try handle(service)
        try expect(try caaCount(h, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id=? AND object_id=?",
                                [vault, "/retry.bin"]) == 1,
                   "T-3 retry must not create a second WAL row")
        try expect(try caaCount(h, "SELECT COUNT(*) FROM item_generations WHERE vault_id=? AND object_id=?",
                                [vault, "/retry.bin"]) == 1,
                   "T-3 retry must not create a second generation")
        let qh = try service.queue.conn.getHandle()
        try expect(try caaCount(qh, "SELECT COUNT(*) FROM sync_queue WHERE file_id=?", ["/retry.bin"]) == 1,
                   "T-3 retry must not create a second legacy mirror")

        // A different create for the same object key must fail closed instead of
        // allocating a second acceptance.
        let mismatchVault = newVault("retry-mismatch")
        let mismatchDirectory = root.appendingPathComponent("retry-mismatch")
        let mismatchService = makeService(mismatchVault, mismatchDirectory)
        let mismatchServiceStub = CAAVaultStub(vaultId: mismatchVault)
        mismatchService.activeVFS = mismatchServiceStub
        let mismatchPayload = try writePayload(mismatchDirectory, "source.bin", Data("first".utf8))
        mismatchService.journalFaultInjector = {
            if $0 == .createAcceptanceWALPrepared { throw CAAFailure.injected }
        }
        do {
            _ = try mismatchService.acceptCreatedFile(
                payloadURL: mismatchPayload, objectId: "/mismatch.bin", parentId: "ROOT",
                name: "first-name.bin", remotePath: "/mismatch.bin", size: 5,
                acceptedModifiedAt: acceptedModifiedAt, isExcluded: false)
            throw CAAFailure.assertion("T-3 mismatch: expected the injected fault")
        } catch CAAFailure.injected {}
        mismatchService.journalFaultInjector = nil
        try expectThrows("T-3 mismatched retry") {
            _ = try mismatchService.acceptCreatedFile(
                payloadURL: mismatchPayload, objectId: "/mismatch.bin", parentId: "ROOT",
                name: "second-name.bin", remotePath: "/mismatch.bin", size: 5,
                acceptedModifiedAt: acceptedModifiedAt, isExcluded: false)
        }
        // Recovery finished the original acceptance during the retried call; the
        // mismatch must still never allocate a second identity or WAL row.
        try expect(try mismatchService.queue.pendingCommitEntries().isEmpty,
                   "T-3 a mismatched retry must not leave a second pending acceptance")
        let mismatchHandle = try handle(mismatchService)
        try expect(try caaCount(mismatchHandle,
            "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id=? AND object_id=?",
            [mismatchVault, "/mismatch.bin"]) == 1,
                   "T-3 a mismatched retry must not add another WAL row")
        try expect(try mismatchService.queue.getCount() == 1
            && mismatchService.metadataStore.getMetadata(fileId: "/mismatch.bin")?.name == "first-name.bin",
                   "T-3 a mismatched retry must keep the originally accepted object")
    }

    // MARK: - T-4 WAL scheduling gate + continuation

    do {
        let vault = newVault("gate")
        let directory = root.appendingPathComponent("gate")
        let service = makeService(vault, directory)
        let serviceStub = CAAVaultStub(vaultId: vault)
        service.activeVFS = serviceStub
        let bytes = Data("gated create payload".utf8)
        let payload = try writePayload(directory, "gated.bin", bytes)
        service.journalFaultInjector = {
            if $0 == .createAcceptanceWALActivated { throw CAAFailure.injected }
        }
        do {
            _ = try service.acceptCreatedFile(
                payloadURL: payload, objectId: "/gated.bin", parentId: "ROOT", name: "gated.bin",
                remotePath: "/gated.bin", size: Int64(bytes.count),
                acceptedModifiedAt: Date(timeIntervalSince1970: 1_700_000_200), isExcluded: false)
            throw CAAFailure.assertion("T-4: expected the pre-retire fault")
        } catch CAAFailure.injected {}
        guard let gated = try service.queue.pendingCommitEntries().first?.createAcceptance else {
            throw CAAFailure.assertion("T-4: missing gated acceptance")
        }
        // An ordinary pure-WAL row created after the gated one must still be
        // reachable: the gate is a hole in queue order, not the end of the queue.
        let ordinaryPayload = try writePayload(directory, "ordinary.bin", Data("ordinary".utf8))
        guard let ordinary = try service.commitGeneration(
            payloadURL: ordinaryPayload, objectId: "/ordinary.bin", parentId: nil,
            name: "ordinary.bin", isDirectory: false, remotePath: "/ordinary.bin",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
            throw CAAFailure.assertion("T-4: missing ordinary WAL receipt")
        }
        let reopened = makeService(vault, directory)
        let gatedQueue = try walQueue(reopened, vault)
        try expect(try gatedQueue.claimWAL(operationId: gated.operationId) == nil,
                   "T-4 claimWAL must refuse a gated create")
        let selected = try gatedQueue.nextReadyWAL()
        try expect(selected?.operationId == ordinary.operationId,
                   "T-4 nextReadyWAL must continue past the gated row")
        let h = try handle(reopened)
        try expect(try caaText(h, "SELECT phase FROM sync_operations_wal WHERE operation_id=?",
                               [gated.operationId]) == "committed",
                   "T-4 the gated row is committed and blocked only by its pending journal")
        let ignoredWhileActive = try gatedQueue.reevaluateCommittedWAL(vaultId: vault) { _, name, _, _ in
            name == "gated.bin"
        }
        let stillCommitted = try caaText(
            h, "SELECT phase FROM sync_operations_wal WHERE operation_id=?",
            [gated.operationId])
        try expect(ignoredWhileActive == 0 && stillCommitted == "committed",
                   "T-4 an active create acceptance must not be cancelled by ignore reevaluation")
        let reopenedStub = CAAVaultStub(vaultId: vault)
        reopened.activeVFS = reopenedStub
        try reopened.withJournalCommit {}
        try expect(try gatedQueue.nextReadyWAL()?.operationId == gated.operationId,
                   "T-4 after journal retirement the earlier create is selected first again")

        // Pure-WAL composition (legacyQueue == nil): rows without an acceptance id
        // keep pre-v5 behaviour, but a row carrying one cannot prove activation and
        // is therefore held fail-closed.
        let pureWAL = SyncOperationsWALQueue(syncDatabase: try reopened.syncDatabase!, vaultId: vault)
        try expect(try pureWAL.nextReadyWAL()?.operationId == ordinary.operationId,
                   "T-4 a NULL acceptance id keeps pure-WAL compatibility (and the gate stays a hole)")
        try expect(try pureWAL.claimWAL(operationId: gated.operationId) == nil,
                   "T-4 an unprovable acceptance id must not be claimable by a pure-WAL consumer")
        try expect(try pureWAL.claimWAL(operationId: ordinary.operationId) != nil,
                   "T-4 an ordinary NULL-id row stays claimable by a pure-WAL consumer")
    }

    // MARK: - T-5 create-412 fork exact lineage

    do {
        let vault = newVault("fork")
        let directory = root.appendingPathComponent("fork")
        let service = makeService(vault, directory)
        let stub = CAAVaultStub(vaultId: vault)
        service.activeVFS = stub
        let coordinator = try service.createAcceptanceCoordinator(vfs: stub)
        let bytes = Data("fork payload bytes".utf8)
        let payload = try writePayload(directory, "fork.bin", bytes)
        let acceptedModifiedAt = Date(timeIntervalSince1970: 1_700_000_300)
        func seedConflict(objectId: String, name: String, remotePath: String) throws {
            try service.metadataStore.updateMetadataPersistent(FileMetadata(
                fileId: objectId, name: name, parentId: "ROOT", isDirectory: false,
                syncStatus: .conflict, localPath: payload.path, remotePath: remotePath,
                size: Int64(bytes.count), localModifiedAt: acceptedModifiedAt))
        }
        try seedConflict(objectId: "/fork-target.txt", name: "report", remotePath: "/fork-target.txt")
        let originOperationId = "origin-op-\(UUID().uuidString)"
        let originGenerationId = "origin-gen-\(UUID().uuidString)"
        let forkId = try service.conflictResolver.forkForAsyncCreate(
            originalOperationId: originOperationId, originalObjectId: "/fork-target.txt",
            currentObjectId: "/fork-target.txt", originalGenerationId: originGenerationId,
            payloadPath: payload.path, originalTargetPath: "/fork-target.txt",
            payloadSize: Int64(bytes.count), acceptedModifiedAt: acceptedModifiedAt,
            isEncrypted: false, coordinator: coordinator,
            originalSourceStableId: "stable-fork-target")
        guard let forkId else { throw CAAFailure.assertion("T-5: fork was not created") }
        let h = try handle(service)
        let lineageHandle = try service.queue.conn.getHandle()
        try expect(try caaText(lineageHandle, """
            SELECT fork_object_id FROM sync_create_lineage WHERE origin_operation_id=?
            """, [originOperationId]) == forkId,
                   "T-5 lineage must name the exact fork object")
        try expect(try caaText(lineageHandle, """
            SELECT origin_object_id FROM sync_create_lineage WHERE origin_operation_id=?
            """, [originOperationId]) == "/fork-target.txt",
                   "T-5 lineage must name the exact origin object")
        try expect(try caaText(lineageHandle, """
            SELECT origin_generation_id FROM sync_create_lineage WHERE origin_operation_id=?
            """, [originOperationId]) == originGenerationId,
                   "T-5 lineage must name the exact origin generation")
        guard let forkOperationId = try caaText(lineageHandle, """
            SELECT fork_operation_id FROM sync_create_lineage WHERE origin_operation_id=?
            """, [originOperationId]) else {
            throw CAAFailure.assertion("T-5: lineage lost the fork operation id")
        }
        try expect(try caaCount(h, """
            SELECT COUNT(*) FROM sync_operations_wal WHERE operation_id=? AND object_id=?
              AND operation_type='createFile' AND phase='committed'
            """, [forkOperationId, forkId]) == 1,
                   "T-5 exactly one committed fork WAL operation")
        try expect(try caaCount(try service.queue.conn.getHandle(),
            "SELECT COUNT(*) FROM sync_queue WHERE file_id=?", [forkId]) == 1,
                   "T-5 exactly one legacy mirror for the fork")
        try expect(try service.metadataStore.getMetadataPersistent(fileId: forkId)?.name
            .hasPrefix("report (与远端冲突的副本 ") == true,
                   "T-5 fork name must follow spec §4.2")

        // Retry after a rename/status change must return the same fork.
        try service.metadataStore.updateMetadataPersistent(FileMetadata(
            fileId: "/fork-target.txt", name: "report", parentId: "ROOT", isDirectory: false,
            syncStatus: .synced, localPath: payload.path, remotePath: "/fork-target.txt",
            size: Int64(bytes.count), localModifiedAt: acceptedModifiedAt))
        let retriedFork = try service.conflictResolver.forkForAsyncCreate(
            originalOperationId: originOperationId, originalObjectId: "/different-derived-origin.txt",
            currentObjectId: "/renamed-away.txt", originalGenerationId: "different-derived-generation",
            payloadPath: payload.path, originalTargetPath: "/renamed-away.txt",
            payloadSize: Int64(bytes.count), acceptedModifiedAt: acceptedModifiedAt,
            isEncrypted: false, coordinator: coordinator)
        try expect(retriedFork == forkId,
                   "T-5 a retried 412 must reuse its fork even when derived origin ids changed")
        try expect(try caaCount(lineageHandle, "SELECT COUNT(*) FROM sync_create_lineage WHERE origin_operation_id=?",
                                [originOperationId]) == 1,
                   "T-5 retry must not add lineage")

        // Fork of a fork is suppressed.
        try seedConflict(objectId: forkId, name: "fork-child", remotePath: "/fork-child")
        let forkOfFork = try service.conflictResolver.forkForAsyncCreate(
            originalOperationId: forkOperationId, originalObjectId: forkId,
            currentObjectId: forkId, originalGenerationId: nil,
            payloadPath: payload.path, originalTargetPath: "/fork-child",
            payloadSize: Int64(bytes.count), acceptedModifiedAt: acceptedModifiedAt,
            isEncrypted: false, coordinator: coordinator)
        try expect(forkOfFork == nil, "T-5 fork-of-fork must be suppressed")
        try expect(try caaCount(lineageHandle, "SELECT COUNT(*) FROM sync_create_lineage") == 1,
                   "T-5 fork-of-fork must not add lineage")

        // Missing origin (no conflict state) is a visible no-op with zero writes.
        let beforeRows = try caaCount(h, "SELECT COUNT(*) FROM sync_operations_wal")
        let missing = try service.conflictResolver.forkForAsyncCreate(
            originalOperationId: "missing-origin-op", originalObjectId: "/absent.txt",
            currentObjectId: "/absent.txt", originalGenerationId: nil,
            payloadPath: payload.path, originalTargetPath: "/absent.txt",
            payloadSize: Int64(bytes.count), acceptedModifiedAt: acceptedModifiedAt,
            isEncrypted: false, coordinator: coordinator)
        try expect(missing == nil, "T-5 a missing/non-conflict origin must not fork")
        try expect(try caaCount(h, "SELECT COUNT(*) FROM sync_operations_wal") == beforeRows,
                   "T-5 a missing origin must not write any WAL row")

        // Same payload hash AND same name prefix from a different origin stays
        // independent: bytes and names never establish fork ownership.
        try seedConflict(objectId: "/fork-other.txt", name: "report", remotePath: "/fork-other.txt")
        let otherOrigin = "origin-op-\(UUID().uuidString)"
        let otherFork = try service.conflictResolver.forkForAsyncCreate(
            originalOperationId: otherOrigin, originalObjectId: "/fork-other.txt",
            currentObjectId: "/fork-other.txt", originalGenerationId: "other-gen",
            payloadPath: payload.path, originalTargetPath: "/fork-other.txt",
            payloadSize: Int64(bytes.count), acceptedModifiedAt: acceptedModifiedAt,
            isEncrypted: false, coordinator: coordinator,
            originalSourceStableId: "stable-fork-other")
        try expect(otherFork != nil && otherFork != forkId,
                   "T-5 same hash/name prefix from another origin must fork independently")
        try expect(try caaCount(lineageHandle, "SELECT COUNT(*) FROM sync_create_lineage") == 2,
                   "T-5 each origin owns exactly its own lineage row")

        // Ambiguous origin (two pending journals claim it) must fail visibly with
        // zero new writes.
        let origin = SyncCreateForkOrigin(
            operationId: "ambiguous-origin", objectId: "/amb-a.txt",
            generationId: "amb-gen", sourceStableId: nil)
        let ambOne = try CreateAcceptanceCoordinator.makeAcceptance(
            vaultId: vault, objectId: "/amb-a.txt", parentId: "ROOT", name: "amb-a.txt",
            size: Int64(bytes.count), acceptedModifiedAt: acceptedModifiedAt,
            sourceURL: payload, targetPath: "/amb-a.txt", vfsRemotePath: "/amb-a.txt",
            metadataRemotePath: "/amb-a.txt", isEncrypted: false, isExcluded: false,
            origin: origin)
        let ambTwo = try CreateAcceptanceCoordinator.makeAcceptance(
            vaultId: vault, objectId: "/amb-b.txt", parentId: "ROOT", name: "amb-b.txt",
            size: Int64(bytes.count), acceptedModifiedAt: acceptedModifiedAt,
            sourceURL: payload, targetPath: "/amb-b.txt", vfsRemotePath: "/amb-b.txt",
            metadataRemotePath: "/amb-b.txt", isEncrypted: false, isExcluded: false,
            origin: origin)
        try expect(ambOne.acceptanceId != ambTwo.acceptanceId,
                   "T-5 ambiguous fixture must own two distinct journal identities")
        try service.queue.persistCommitEntry(SyncCommitEntry(
            id: ambOne.journalId, kind: .createAcceptance, createAcceptance: ambOne))
        try service.queue.persistCommitEntry(SyncCommitEntry(
            id: ambTwo.journalId, kind: .createAcceptance, createAcceptance: ambTwo))
        let lineageBefore = try caaCount(lineageHandle, "SELECT COUNT(*) FROM sync_create_lineage")
        let walBefore = try caaCount(h, "SELECT COUNT(*) FROM sync_operations_wal")
        try expectThrows("T-5 ambiguous origin") {
            _ = try service.conflictResolver.forkForAsyncCreate(
                originalOperationId: "ambiguous-origin", originalObjectId: "/amb-a.txt",
                currentObjectId: "/amb-a.txt", originalGenerationId: "amb-gen",
                payloadPath: payload.path, originalTargetPath: "/amb-a.txt",
                payloadSize: Int64(bytes.count), acceptedModifiedAt: acceptedModifiedAt,
                isEncrypted: false, coordinator: coordinator)
        }
        try expect(try caaCount(lineageHandle, "SELECT COUNT(*) FROM sync_create_lineage") == lineageBefore,
                   "T-5 an ambiguous origin must not add lineage")
        try expect(try caaCount(h, "SELECT COUNT(*) FROM sync_operations_wal") == walBefore,
                   "T-5 an ambiguous origin must not add WAL rows")
        try expect(try service.queue.pendingCommitEntries().count == 2,
                   "T-5 an ambiguous origin must leave both journal claims intact")
        // Retire the two synthetic claims so later assertions see a clean journal.
        try service.queue.removeCommitEntry(id: ambOne.journalId)
        try service.queue.removeCommitEntry(id: ambTwo.journalId)

        // Lineage survives deletion of the original object (no FK to sync_items).
        let originPayload = try writePayload(directory, "origin.bin", Data("origin bytes".utf8))
        _ = try service.commitGeneration(
            payloadURL: originPayload, objectId: "/fork-target.txt", parentId: nil,
            name: "report", isDirectory: false, remotePath: "/fork-target.txt",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil)
        try caaExecute(h, "DELETE FROM sync_items WHERE vault_id=? AND object_id=?",
                       [vault, "/fork-target.txt"])
        try service.metadataStore.removeMetadataPersistent(fileId: "/fork-target.txt")
        let afterDeletion = try service.conflictResolver.forkForAsyncCreate(
            originalOperationId: originOperationId, originalObjectId: "/fork-target.txt",
            currentObjectId: "/fork-target.txt", originalGenerationId: originGenerationId,
            payloadPath: payload.path, originalTargetPath: "/fork-target.txt",
            payloadSize: Int64(bytes.count), acceptedModifiedAt: acceptedModifiedAt,
            isEncrypted: false, coordinator: coordinator)
        try expect(afterDeletion == forkId,
                   "T-5 lineage must survive deletion of the original object")
        try expect(try caaCount(lineageHandle, "SELECT COUNT(*) FROM sync_create_lineage") == 2,
                   "T-5 deletion of the origin must not add another fork")
    }

    // MARK: - T-6 payload janitor fail-closed + protection

    do {
        let vault = newVault("janitor")
        let directory = root.appendingPathComponent("janitor")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let db = try SyncDatabaseOpener.openSyncDatabase(at: directory.appendingPathComponent("sync_v2.db"))
        try SyncDatabaseSchema.ensure(on: db)
        let queue = OfflineSyncQueue(queueURL: directory.appendingPathComponent("queue.db"))
        let store = SyncMetadataStore(metadataURL: directory.appendingPathComponent("metadata.db"), vaultId: vault)
        try queue.checkMigrationIfNeeded()
        let vaultDirectory = CloudDrivePaths.vaultDirectory(for: vault)
        let stagingDirectory = vaultDirectory.appendingPathComponent("pending_uploads", isDirectory: true)
        let payloadsDirectory = vaultDirectory.appendingPathComponent("Payloads", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: payloadsDirectory, withIntermediateDirectories: true)
        func oldFile(_ url: URL, _ bytes: Data) throws {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try bytes.write(to: url)
            try FileManager.default.setAttributes(
                [.modificationDate: Date().addingTimeInterval(-3 * 3600)], ofItemAtPath: url.path)
        }
        let bytes = Data("janitor protected payload".utf8)
        let hash = caaSha256(bytes)
        let source = stagingDirectory.appendingPathComponent(UUID().uuidString)
        try oldFile(source, bytes)
        let acceptance = try CreateAcceptanceCoordinator.makeAcceptance(
            vaultId: vault, objectId: "/janitor.bin", parentId: "ROOT", name: "janitor.bin",
            size: Int64(bytes.count), acceptedModifiedAt: Date(timeIntervalSince1970: 1_700_000_400),
            sourceURL: source, targetPath: "/janitor.bin", vfsRemotePath: "/janitor.bin",
            metadataRemotePath: "/janitor.bin", isEncrypted: false, isExcluded: false)
        try oldFile(URL(fileURLWithPath: acceptance.payloadPath), bytes)
        try oldFile(URL(fileURLWithPath: acceptance.payloadTemporaryPath), bytes)
        try queue.persistCommitEntry(SyncCommitEntry(
            id: acceptance.journalId, kind: .createAcceptance, createAcceptance: acceptance))

        // Snapshot protection: source (staging pool), final and temporary payload
        // (Payloads pool) all survive while the acceptance journal exists.
        let protectedJanitor = PayloadJanitor(
            syncDatabase: db, vaultId: vault, legacyMetadataStore: store,
            createAcceptanceQueue: queue)
        let protectedResult = try protectedJanitor.sweepOrphanPayloads()
        try expect(protectedResult.stagingDeleted == 0 && protectedResult.payloadsDeleted == 0,
                   "T-6 a pending create journal must protect its payloads in the initial snapshot")
        try expect(FileManager.default.fileExists(atPath: acceptance.payloadPath)
            && FileManager.default.fileExists(atPath: acceptance.payloadTemporaryPath)
            && FileManager.default.fileExists(atPath: source.path),
                   "T-6 protected create files must still exist")
        try queue.removeCommitEntry(id: acceptance.journalId)
        // Retire the formerly-protected files so the late-journal case is isolated.
        for path in [acceptance.payloadPath, acceptance.payloadTemporaryPath, source.path] {
            try? FileManager.default.removeItem(atPath: path)
        }

        // Pre-delete recheck: a journal created after the initial snapshot still
        // protects both pools (snapshotObserver runs between snapshot and delete).
        let lateSource = stagingDirectory.appendingPathComponent(UUID().uuidString)
        try oldFile(lateSource, bytes)
        let lateAcceptance = try CreateAcceptanceCoordinator.makeAcceptance(
            vaultId: vault, objectId: "/late.bin", parentId: "ROOT", name: "late.bin",
            size: Int64(bytes.count), acceptedModifiedAt: Date(timeIntervalSince1970: 1_700_000_500),
            sourceURL: lateSource, targetPath: "/late.bin", vfsRemotePath: "/late.bin",
            metadataRemotePath: "/late.bin", isEncrypted: false, isExcluded: false)
        try oldFile(URL(fileURLWithPath: lateAcceptance.payloadPath), bytes)
        try oldFile(URL(fileURLWithPath: lateAcceptance.payloadTemporaryPath), bytes)
        var lateJanitor = PayloadJanitor(
            syncDatabase: db, vaultId: vault, legacyMetadataStore: store,
            createAcceptanceQueue: queue)
        lateJanitor.snapshotObserver = {
            try queue.persistCommitEntry(SyncCommitEntry(
                id: lateAcceptance.journalId, kind: .createAcceptance,
                createAcceptance: lateAcceptance))
        }
        let lateResult = try lateJanitor.sweepOrphanPayloads()
        try expect(lateResult.stagingDeleted == 0 && lateResult.payloadsDeleted == 0,
                   "T-6 the pre-delete recheck must protect a post-snapshot create journal")
        try expect(FileManager.default.fileExists(atPath: lateAcceptance.payloadPath)
            && FileManager.default.fileExists(atPath: lateAcceptance.payloadTemporaryPath)
            && FileManager.default.fileExists(atPath: lateSource.path),
                   "T-6 post-snapshot create files must still exist")
        try queue.removeCommitEntry(id: lateAcceptance.journalId)

        // Malformed create journal: the whole pass fails closed, nothing deleted.
        let orphan = payloadsDirectory.appendingPathComponent(UUID().uuidString)
        try oldFile(orphan, Data("unreferenced".utf8))
        let statement = try SQLiteStatement(db: queue.conn.getHandle(), sql: """
            INSERT INTO sync_commit_journal(id, entry_json) VALUES (?,?);
            """)
        statement.bindText("createAcceptance:malformed-\(UUID().uuidString)", at: 1)
        statement.bindText("{not a create acceptance", at: 2)
        try expect(statement.step() == SQLITE_DONE, "T-6 malformed journal fixture insert")
        let malformedJanitor = PayloadJanitor(
            syncDatabase: db, vaultId: vault, legacyMetadataStore: store,
            createAcceptanceQueue: queue)
        try expectThrows("T-6 malformed create journal") {
            _ = try malformedJanitor.sweepOrphanPayloads()
        }
        try expect(FileManager.default.fileExists(atPath: orphan.path),
                   "T-6 a malformed create journal must fail the pass closed before any delete")

        // Production wiring anchor: the WAL execution janitor receives the queue.
        let walExecSource = try String(contentsOfFile: "Sources/CloudDriveSync/SyncService+WALExecution.swift",
                                       encoding: .utf8)
        try expect(walExecSource.contains("createAcceptanceQueue: queue"),
                   "T-6 production PayloadJanitor must receive the acceptance journal queue")
    }

    // MARK: - T-7 completion receipt identity + proof wakeup scheduling

    do {
        let directory = root.appendingPathComponent("identity")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let queue = OfflineSyncQueue(queueURL: directory.appendingPathComponent("queue.db"))
        let item = SyncQueueItem(
            id: "op-identity",
            operation: .upload(fileId: "/identity.txt", localPath: "/tmp/identity", remotePath: "/identity.txt"),
            createdAt: Date(), vaultId: "identity-vault")
        func receipt(wal: SyncWALCompletion?, legacy: String?) -> SyncCompletionReceipt {
            SyncCompletionReceipt(
                item: item, etag: nil, remotePath: nil, replacement: nil, stagedPath: nil,
                deleted: false, metadataFallback: nil, wal: wal, legacyItemId: legacy,
                sourceStableId: nil)
        }
        try queue.validateCompletionReceiptIdentity(
            receipt(wal: nil, legacy: nil), entryId: "completion:op-identity")
        try expectThrows("T-7 foreign entry id") {
            try queue.validateCompletionReceiptIdentity(
                receipt(wal: nil, legacy: nil), entryId: "completion:op-other")
        }
        try expectThrows("T-7 WAL object mismatch") {
            try queue.validateCompletionReceiptIdentity(
                receipt(wal: SyncWALCompletion(operationId: "op-identity", objectId: "/other",
                                               generationId: "generation", operationType: "createFile"), legacy: nil),
                entryId: "completion:op-identity")
        }
        try expectThrows("T-7 unlinked legacy mirror") {
            try queue.validateCompletionReceiptIdentity(
                receipt(wal: nil, legacy: "legacy-mirror"), entryId: "completion:op-identity")
        }
        try queue.insertItemInternal(SyncQueueItem(
            id: "legacy-mirror",
            operation: .upload(fileId: "/identity.txt", localPath: "/tmp/identity", remotePath: "/identity.txt"),
            createdAt: Date(), vaultId: "identity-vault"))
        try queue.linkLegacyItem(id: "legacy-mirror", toWALOperation: "op-identity")
        try queue.validateCompletionReceiptIdentity(
            receipt(wal: SyncWALCompletion(operationId: "op-identity", objectId: "/identity.txt",
                                           generationId: "generation", operationType: "createFile"), legacy: "legacy-mirror"),
            entryId: "completion:op-identity")
        try expectThrows("T-7 wrong exact link") {
            try queue.persistCommitEntry(SyncCommitEntry(
                id: "completion:op-identity", kind: .completion,
                receipt: receipt(wal: nil, legacy: "different-mirror")))
        }
        try expect(try !queue.hasCommitEntry(id: "completion:op-identity"),
                   "T-7 an invalid receipt identity must never become durable")
    }

    do {
        let vault = newVault("proof-wakeup")
        let directory = root.appendingPathComponent("proof-wakeup")
        let service = makeService(vault, directory)
        let firstPayload = try writePayload(directory, "proof-a.bin", Data("proof-a".utf8))
        let secondPayload = try writePayload(directory, "proof-b.bin", Data("proof-b".utf8))
        guard let sending = try service.commitGeneration(
            payloadURL: firstPayload, objectId: "/proof-a.bin", parentId: nil,
            name: "proof-a.bin", isDirectory: false, remotePath: "/proof-a.bin",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil),
              let later = try service.commitGeneration(
            payloadURL: secondPayload, objectId: "/proof-b.bin", parentId: nil,
            name: "proof-b.bin", isDirectory: false, remotePath: "/proof-b.bin",
            operationType: "createFile", expectedBaseETag: nil, currentETag: nil) else {
            throw CAAFailure.assertion("T-7 missing proof wakeup fixtures")
        }
        let h = try handle(service)
        let now = Date()
        try caaExecute(h, """
            UPDATE sync_operations_wal SET phase='sending', next_retry_at=NULL
            WHERE operation_id=? AND vault_id=?;
            """, [sending.operationId, vault])
        let laterRetry = now.addingTimeInterval(600)
        let statement = try SQLiteStatement(db: h, sql: """
            UPDATE sync_operations_wal SET next_retry_at=? WHERE operation_id=? AND vault_id=?;
            """)
        statement.bindDouble(laterRetry.timeIntervalSince1970, at: 1)
        statement.bindText(later.operationId, at: 2)
        statement.bindText(vault, at: 3)
        guard statement.step() == SQLITE_DONE else {
            throw CAAFailure.assertion("T-7 cannot set later retry")
        }
        let proofQueue = try walQueue(service, vault)
        let earliest = try proofQueue.nextRetryDateWAL(now: now)
        try expect(earliest != nil
            && abs(earliest!.timeIntervalSince(now.addingTimeInterval(30))) < 2,
                   "T-7 a claimed upload without a retry date must schedule a 30s proof wakeup ahead of a later retry")
        try expect(try proofQueue.nextReadyWAL(now: now) == nil,
                   "T-7 a sending upload is never ready for another PUT")
        let persisted = now.addingTimeInterval(5)
        let setPersisted = try SQLiteStatement(db: h, sql: """
            UPDATE sync_operations_wal SET next_retry_at=? WHERE operation_id=? AND vault_id=?;
            """)
        setPersisted.bindDouble(persisted.timeIntervalSince1970, at: 1)
        setPersisted.bindText(sending.operationId, at: 2)
        setPersisted.bindText(vault, at: 3)
        guard setPersisted.step() == SQLITE_DONE else {
            throw CAAFailure.assertion("T-7 cannot set proof retry")
        }
        let earliestPersisted = try proofQueue.nextRetryDateWAL(now: now)
        try expect(earliestPersisted != nil
            && abs(earliestPersisted!.timeIntervalSince(persisted)) < 1,
                   "T-7 a persisted proof retry date must be honored")
    }


    // MARK: - T-8 local-only (excluded) create keeps a durable payload owner

    do {
        let vault = newVault("local-only")
        let directory = root.appendingPathComponent("local-only")
        let service = makeService(vault, directory)
        let stub = CAAVaultStub(vaultId: vault)
        service.activeVFS = stub
        let bytes = Data("local only payload that must survive a cache failure".utf8)
        let payload = try writePayload(directory, "local.bin", bytes)
        let accepted = try service.acceptCreatedFile(
            payloadURL: payload, objectId: "/local.nosync", parentId: "ROOT",
            name: "local.nosync", remotePath: "/local.nosync", size: Int64(bytes.count),
            acceptedModifiedAt: Date(), isExcluded: true)
        let h = try handle(service)
        try expect(try caaCount(h, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id=?", [vault]) == 0
            && (try caaCount(h, "SELECT COUNT(*) FROM item_generations WHERE vault_id=?", [vault])) == 0
            && (try caaCount(h, "SELECT COUNT(*) FROM sync_items WHERE vault_id=?", [vault])) == 0,
                   "T-8 local-only creates intentionally write no WAL/generation/items row")
        try expect(try service.queue.pendingCommitEntries().isEmpty,
                   "T-8 the local-only journal retires after registration")
        try expect(try caaCount(try service.queue.conn.getHandle(),
            "SELECT COUNT(*) FROM sync_local_only_payloads WHERE object_id=?", ["/local.nosync"]) == 1,
                   "T-8 local-only acceptance keeps a durable payload owner")
        let metadata = try service.metadataStore.getMetadataPersistent(fileId: "/local.nosync")
        try expect(metadata?.localPath == accepted.metadata.localPath
            && FileManager.default.fileExists(atPath: accepted.metadata.localPath ?? ""),
                   "T-8 metadata points at the immutable payload (no cache copy required)")
        try FileManager.default.setAttributes(
            [.modificationDate: Date().addingTimeInterval(-3 * 3600)],
            ofItemAtPath: accepted.metadata.localPath ?? "")
        let janitor = PayloadJanitor(
            syncDatabase: try service.syncDatabase!, vaultId: vault,
            legacyMetadataStore: service.metadataStore, createAcceptanceQueue: service.queue)
        let swept = try janitor.sweepOrphanPayloads()
        try expect(swept.payloadsDeleted == 0
            && FileManager.default.fileExists(atPath: accepted.metadata.localPath ?? ""),
                   "T-8 a local-only payload must survive the janitor without a cache copy")
    }

    // MARK: - T-9 truncated temporary + replacement source

    do {
        let vault = newVault("payload-recovery")
        let directory = root.appendingPathComponent("payload-recovery")
        let service = makeService(vault, directory)
        let serviceStub = CAAVaultStub(vaultId: vault)
        service.activeVFS = serviceStub
        let bytes = Data("replacement source must match the journal".utf8)
        let payload = try writePayload(directory, "source.bin", bytes)
        let acceptedModifiedAt = Date(timeIntervalSince1970: 1_700_000_600)
        service.journalFaultInjector = {
            if $0 == .createAcceptanceJournaled { throw CAAFailure.injected }
        }
        do {
            _ = try service.acceptCreatedFile(
                payloadURL: payload, objectId: "/recover.bin", parentId: "ROOT",
                name: "recover.bin", remotePath: "/recover.bin", size: Int64(bytes.count),
                acceptedModifiedAt: acceptedModifiedAt, isExcluded: false)
            throw CAAFailure.assertion("T-9: expected the journal-only fault")
        } catch CAAFailure.injected {}
        guard let pending = try service.queue.pendingCommitEntries().first?.createAcceptance else {
            throw CAAFailure.assertion("T-9: missing pending acceptance")
        }
        // A truncated uniquely-owned temporary must be dropped, not trusted; the
        // original staged path is gone, so only the verified replacement remains.
        let truncatedTemporary = URL(fileURLWithPath: pending.payloadTemporaryPath)
        try FileManager.default.createDirectory(
            at: truncatedTemporary.deletingLastPathComponent(),
            withIntermediateDirectories: true)
        try Data("truncated".utf8).write(to: truncatedTemporary)
        try FileManager.default.removeItem(at: payload)
        service.journalFaultInjector = nil
        let replacement = try writePayload(directory, "replacement.bin", bytes)
        let recovered = try service.acceptCreatedFile(
            payloadURL: replacement, objectId: "/recover.bin", parentId: "ROOT",
            name: "recover.bin", remotePath: "/recover.bin", size: Int64(bytes.count),
            acceptedModifiedAt: acceptedModifiedAt, isExcluded: false)
        try expect(recovered.operationId == pending.operationId
            && recovered.generationId == pending.generationId,
                   "T-9 replacement-bytes retry keeps the exact accepted identities")
        try expect(try Data(contentsOf: URL(fileURLWithPath: pending.payloadPath)) == bytes,
                   "T-9 the final payload is the verified replacement content")

        // Without any usable source the acceptance must fail closed, not publish junk.
        let deadVault = newVault("payload-dead")
        let deadDirectory = root.appendingPathComponent("payload-dead")
        let deadService = makeService(deadVault, deadDirectory)
        let deadServiceStub = CAAVaultStub(vaultId: deadVault)
        deadService.activeVFS = deadServiceStub
        let deadBytes = Data("dead source".utf8)
        let deadPayload = try writePayload(deadDirectory, "dead.bin", deadBytes)
        deadService.journalFaultInjector = {
            if $0 == .createAcceptanceJournaled { throw CAAFailure.injected }
        }
        do {
            _ = try deadService.acceptCreatedFile(
                payloadURL: deadPayload, objectId: "/dead.bin", parentId: "ROOT",
                name: "dead.bin", remotePath: "/dead.bin", size: Int64(deadBytes.count),
                acceptedModifiedAt: acceptedModifiedAt, isExcluded: false)
            throw CAAFailure.assertion("T-9: expected the journal-only fault")
        } catch CAAFailure.injected {}
        guard let deadPending = try deadService.queue.pendingCommitEntries().first?.createAcceptance else {
            throw CAAFailure.assertion("T-9: missing dead acceptance")
        }
        try FileManager.default.removeItem(at: deadPayload)
        let deadCoordinator = try deadService.createAcceptanceCoordinator(vfs: deadService.activeVFS!)
        try expectThrows("T-9 unavailable source") {
            _ = try deadCoordinator.execute(deadPending, persistIfMissing: false)
        }
        try expect(!FileManager.default.fileExists(atPath: deadPending.payloadPath),
                   "T-9 an unavailable source must never publish unverified bytes")
    }

    // MARK: - T-10 superseded create retires without resurrection

    do {
        let vault = newVault("superseded")
        let directory = root.appendingPathComponent("superseded")
        let service = makeService(vault, directory)
        let serviceStub = CAAVaultStub(vaultId: vault)
        service.activeVFS = serviceStub
        let bytes = Data("superseded create".utf8)
        let payload = try writePayload(directory, "superseded.bin", bytes)
        service.journalFaultInjector = {
            if $0 == .createAcceptanceLegacyPrepared { throw CAAFailure.injected }
        }
        do {
            _ = try service.acceptCreatedFile(
                payloadURL: payload, objectId: "/superseded.bin", parentId: "ROOT",
                name: "superseded.bin", remotePath: "/superseded.bin", size: Int64(bytes.count),
                acceptedModifiedAt: Date(timeIntervalSince1970: 1_700_000_700), isExcluded: false)
            throw CAAFailure.assertion("T-10: expected the gated-legacy fault")
        } catch CAAFailure.injected {}
        guard let pending = try service.queue.pendingCommitEntries().first?.createAcceptance else {
            throw CAAFailure.assertion("T-10: missing pending acceptance")
        }
        // Accept a delete intent while both tracks are still gated.
        _ = try service.commitDelete(
            objectId: "/superseded.bin", parentId: "ROOT", name: "superseded.bin",
            isDirectory: false, remotePath: "/superseded.bin", expectedBaseETag: nil)
        // The delete flow also removes the legacy mirror row before the journal is
        // replayed; replaying a superseded create must never recreate it.
        try service.metadataStore.removeMetadataPersistent(fileId: "/superseded.bin")
        service.journalFaultInjector = nil
        try service.withJournalCommit {}
        try expect(try service.queue.pendingCommitEntries().isEmpty,
                   "T-10 a superseded create must retire its journal")
        try expect(try caaCount(try service.queue.conn.getHandle(),
            "SELECT COUNT(*) FROM sync_queue WHERE file_id=?", ["/superseded.bin"]) == 0,
                   "T-10 the never-schedulable gated mirror is removed with the journal")
        try expect(try service.metadataStore.getMetadataPersistent(fileId: "/superseded.bin") == nil,
                   "T-10 replay must not resurrect accepted metadata over the delete intent")
        let walQueue = try walQueue(service, vault)
        let ready = try walQueue.nextReadyWAL()
        try expect(ready?.operationId != pending.operationId
            && (ready == nil || ready?.operationType == "delete")
            && (try service.queue.nextReadyItem()) == nil,
                   "T-10 the superseded create never becomes schedulable (only the delete intent remains)")
        let h = try handle(service)
        try expect(try caaText(h, "SELECT phase FROM sync_operations_wal WHERE operation_id=?",
                               [pending.operationId]) == "failed",
                   "T-10 the exact WAL row stays terminally superseded")
    }

    // MARK: - T-11 one unsatisfiable create must not wedge other intents

    do {
        let vault = newVault("wedge")
        let directory = root.appendingPathComponent("wedge")
        let service = makeService(vault, directory)
        let serviceStub = CAAVaultStub(vaultId: vault)
        service.activeVFS = serviceStub
        let brokenBytes = Data("broken acceptance".utf8)
        let brokenPayload = try writePayload(directory, "broken.bin", brokenBytes)
        service.journalFaultInjector = {
            if $0 == .createAcceptanceJournaled { throw CAAFailure.injected }
        }
        do {
            _ = try service.acceptCreatedFile(
                payloadURL: brokenPayload, objectId: "/broken.bin", parentId: "ROOT",
                name: "broken.bin", remotePath: "/broken.bin", size: Int64(brokenBytes.count),
                acceptedModifiedAt: Date(timeIntervalSince1970: 1_700_000_800), isExcluded: false)
            throw CAAFailure.assertion("T-11: expected the journal-only fault")
        } catch CAAFailure.injected {}
        guard let broken = try service.queue.pendingCommitEntries().first?.createAcceptance else {
            throw CAAFailure.assertion("T-11: missing broken acceptance")
        }
        // The broken acceptance can never publish: its only source disappears.
        try FileManager.default.removeItem(at: brokenPayload)
        // A second, satisfiable acceptance is queued after it.
        let goodBytes = Data("good acceptance".utf8)
        let goodPayload = try writePayload(directory, "good.bin", goodBytes)
        service.journalFaultInjector = {
            if $0 == .createAcceptanceWALActivated { throw CAAFailure.injected }
        }
        do {
            _ = try service.acceptCreatedFile(
                payloadURL: goodPayload, objectId: "/good.bin", parentId: "ROOT",
                name: "good.bin", remotePath: "/good.bin", size: Int64(goodBytes.count),
                acceptedModifiedAt: Date(timeIntervalSince1970: 1_700_000_801), isExcluded: false)
            throw CAAFailure.assertion("T-11: expected the pre-retire fault")
        } catch CAAFailure.injected {}
        try expect(try service.queue.pendingCommitEntries().count == 2,
                   "T-11 both intents must be journaled before recovery")
        service.journalFaultInjector = nil
        // Recovery must not throw for the broken entry, must complete the good one,
        // and must keep the broken journal (its gate stays closed).
        try service.withJournalCommit {}
        try expect(service.isCreateAcceptanceQuarantined(broken.acceptanceId),
                   "T-11 the unsatisfiable acceptance is quarantined")
        let remaining = try service.queue.pendingCommitEntries()
        try expect(remaining.count == 1 && remaining[0].createAcceptance?.acceptanceId == broken.acceptanceId,
                   "T-11 only the unsatisfiable acceptance stays journaled")
        try expect(try service.queue.nextReadyItem()?.operation.fileId == "/good.bin",
                   "T-11 the satisfiable create becomes schedulable despite the quarantined entry")
        // A malformed create journal is contained the same way (never wedges intents).
        let malformed = try SQLiteStatement(db: service.queue.conn.getHandle(), sql: """
            INSERT INTO sync_commit_journal(id, entry_json) VALUES (?,?);
            """)
        malformed.bindText("createAcceptance:malformed-\(UUID().uuidString)", at: 1)
        malformed.bindText("{broken", at: 2)
        try expect(malformed.step() == SQLITE_DONE, "T-11 malformed journal fixture insert")
        try service.withJournalCommit {}
        try expect(try service.queue.pendingCommitEntries().count == 1,
                   "T-11 malformed create entries are logged, not thrown, and stay durable")
    }

    // MARK: - T-12 gated create rows are not removable by generic cancel paths

    do {
        let vault = newVault("gated-cancel")
        let directory = root.appendingPathComponent("gated-cancel")
        let service = makeService(vault, directory)
        let serviceStub = CAAVaultStub(vaultId: vault)
        service.activeVFS = serviceStub
        let bytes = Data("gated cancel".utf8)
        let payload = try writePayload(directory, "gated-cancel.bin", bytes)
        service.journalFaultInjector = {
            if $0 == .createAcceptanceLegacyPrepared { throw CAAFailure.injected }
        }
        do {
            _ = try service.acceptCreatedFile(
                payloadURL: payload, objectId: "/gated-cancel.bin", parentId: "ROOT",
                name: "gated-cancel.bin", remotePath: "/gated-cancel.bin",
                size: Int64(bytes.count),
                acceptedModifiedAt: Date(timeIntervalSince1970: 1_700_000_900), isExcluded: false)
            throw CAAFailure.assertion("T-12: expected the gated-legacy fault")
        } catch CAAFailure.injected {}
        guard let pending = try service.queue.pendingCommitEntries().first?.createAcceptance else {
            throw CAAFailure.assertion("T-12: missing pending acceptance")
        }
        let removed = try service.queue.removeUnstartedItemsPersistent(ids: [pending.legacyItemId])
        try expect(removed.isEmpty
            && (try service.queue.allItemsPersistent().contains { $0.id == pending.legacyItemId }),
                   "T-12 remove-unstarted must skip a gated create mirror")
        try service.queue.removeItemsPersistent(ids: [pending.legacyItemId])
        try expect(try service.queue.allItemsPersistent().contains { $0.id == pending.legacyItemId },
                   "T-12 generic cleanup must skip a gated create mirror")
        // The WAL target rewrite path must likewise leave acceptance-owned rows alone.
        let committerSource = try String(
            contentsOfFile: "Sources/CloudDriveSync/Queue/SyncGenerationCommitter.swift",
            encoding: .utf8)
        try expect(committerSource.contains("AND create_acceptance_id IS NULL"),
                   "T-12 acceptance-owned WAL rows are skipped by the pending-target rewrite")
    }

    // MARK: - T-13 lineage survives derivation/link changes

    do {
        let vault = newVault("lineage")
        let directory = root.appendingPathComponent("lineage")
        let service = makeService(vault, directory)
        let stub = CAAVaultStub(vaultId: vault)
        service.activeVFS = stub
        let coordinator = try service.createAcceptanceCoordinator(vfs: stub)
        let bytes = Data("lineage payload".utf8)
        let payload = try writePayload(directory, "lineage.bin", bytes)
        let acceptedAt = Date(timeIntervalSince1970: 1_700_001_000)
        try service.metadataStore.updateMetadataPersistent(FileMetadata(
            fileId: "/lineage-origin.txt", name: "lineage", parentId: "ROOT", isDirectory: false,
            syncStatus: .conflict, localPath: payload.path, remotePath: "/lineage-origin.txt",
            size: Int64(bytes.count), localModifiedAt: acceptedAt))
        let originOperationId = "lineage-origin-op-\(UUID().uuidString)"
        let forkId = try service.conflictResolver.forkForAsyncCreate(
            originalOperationId: originOperationId, originalObjectId: "/lineage-origin.txt",
            currentObjectId: "/lineage-origin.txt", originalGenerationId: "lineage-gen",
            payloadPath: payload.path, originalTargetPath: "/lineage-origin.txt",
            payloadSize: Int64(bytes.count), acceptedModifiedAt: acceptedAt,
            isEncrypted: false, coordinator: coordinator,
            originalSourceStableId: "lineage-stable")
        guard let forkId else { throw CAAFailure.assertion("T-13: fork missing") }
        // Link/derivation loss: a new derived operation id with the same immutable
        // source identity must reuse the exact fork instead of creating a second one.
        let recoveredByStable = try service.conflictResolver.forkForAsyncCreate(
            originalOperationId: "lineage-legacy-op-\(UUID().uuidString)",
            originalObjectId: "/lineage-origin.txt",
            currentObjectId: "/lineage-origin.txt", originalGenerationId: nil,
            payloadPath: payload.path, originalTargetPath: "/lineage-origin.txt",
            payloadSize: Int64(bytes.count), acceptedModifiedAt: acceptedAt,
            isEncrypted: false, coordinator: coordinator,
            originalSourceStableId: "lineage-stable")
        try expect(recoveredByStable == forkId,
                   "T-13 a lost operation-id link must reuse the fork by immutable source identity")
        // Fork-of-fork suppression must not depend on the fork's operation id.
        let forkOfFork = try service.conflictResolver.forkForAsyncCreate(
            originalOperationId: "unknown-fork-operation",
            originalObjectId: forkId, currentObjectId: forkId,
            originalGenerationId: nil, payloadPath: payload.path,
            originalTargetPath: "/lineage-fork", payloadSize: Int64(bytes.count),
            acceptedModifiedAt: acceptedAt, isEncrypted: false,
            coordinator: coordinator, originalSourceStableId: nil)
        try expect(forkOfFork == nil,
                   "T-13 a recorded fork object stays suppressed even with a different operation id")
        let lineageHandle = try service.queue.conn.getHandle()
        try expect(try caaCount(lineageHandle, "SELECT COUNT(*) FROM sync_create_lineage") == 1,
                   "T-13 resilient lookups must not add lineage rows")
        // Two lineages claiming one immutable source identity are ambiguous.
        try caaExecute(lineageHandle, """
            INSERT INTO sync_create_lineage(
                origin_operation_id, origin_object_id, origin_generation_id,
                fork_acceptance_id, fork_operation_id, fork_object_id, created_at,
                origin_source_stable_id)
            VALUES (?,?,?,?,?,?,?,?);
            """, ["ambiguous-lineage-op", "/lineage-origin.txt", "gen",
                  "ambiguous-acceptance", "ambiguous-operation", "/ambiguous-fork",
                  "1700001000", "lineage-stable"])
        try expectThrows("T-13 ambiguous immutable origin") {
            _ = try service.conflictResolver.forkForAsyncCreate(
                originalOperationId: "another-legacy-op",
                originalObjectId: "/lineage-origin.txt",
                currentObjectId: "/lineage-origin.txt", originalGenerationId: nil,
                payloadPath: payload.path, originalTargetPath: "/lineage-origin.txt",
                payloadSize: Int64(bytes.count), acceptedModifiedAt: acceptedAt,
                isEncrypted: false, coordinator: coordinator,
                originalSourceStableId: "lineage-stable")
        }
    }

    // MARK: - T-14 payload deletion respects journal/local-only owners

    do {
        let vault = newVault("payload-owner")
        let directory = root.appendingPathComponent("payload-owner")
        let service = makeService(vault, directory)
        guard let database = service.syncDatabase else {
            throw CAAFailure.assertion("T-14: missing sync_v2")
        }
        let bytes = Data("shared content-addressed create bytes".utf8)
        let sha = caaSha256(bytes)
        let source = try writePayload(directory, "owner-source.bin", bytes)
        let acceptance = try CreateAcceptanceCoordinator.makeAcceptance(
            vaultId: vault, objectId: "/local-owner.bin", parentId: "ROOT",
            name: "local-owner.bin", size: Int64(bytes.count),
            acceptedModifiedAt: Date(timeIntervalSince1970: 1_700_000_400),
            sourceURL: source, targetPath: "/local-owner.bin",
            vfsRemotePath: "/local-owner.bin", metadataRemotePath: "/local-owner.bin",
            isEncrypted: false, isExcluded: true)
        try service.queue.registerLocalOnlyCreatePayload(acceptance)
        try SyncGenerationCommitter.ensurePayloadDir(vaultId: vault)
        let durable = URL(fileURLWithPath: acceptance.payloadPath)
        try bytes.write(to: durable)
        let committer = SyncGenerationCommitter(syncDatabase: database, vaultId: vault)
        let owners = try service.queue.createAcceptancePayloadBasenames()
        let referenceCount = try committer.payloadReferenceCount(sha: sha, vaultId: vault)
        try expect(owners.contains(sha) && referenceCount == 0,
                   "T-14 a local-only owner must be visible even without a generation row")
        try committer.deletePayloadIfUnreferenced(
            sha: sha, vaultId: vault, protecting: owners)
        try expect(FileManager.default.fileExists(atPath: durable.path),
                   "T-14 sha cleanup must preserve a local-only/journal-owned payload")
        try committer.deletePayloadIfUnreferenced(sha: sha, vaultId: vault)
        try expect(!FileManager.default.fileExists(atPath: durable.path),
                   "T-14 unreferenced content-addressed bytes still delete normally")
    }

    // MARK: - T-15 historical create rows do not make a retried save ambiguous

    do {
        let vault = newVault("historical-create")
        let directory = root.appendingPathComponent("historical-create")
        let service = makeService(vault, directory)
        let stub = CAAVaultStub(vaultId: vault)
        service.activeVFS = stub
        let bytes = Data("historical create retry".utf8)
        let payload = try writePayload(directory, "historical.txt", bytes)
        let accepted = try service.acceptCreatedFile(
            payloadURL: payload, objectId: "/historical.txt", parentId: "ROOT",
            name: "historical.txt", remotePath: "/historical.txt", size: Int64(bytes.count),
            acceptedModifiedAt: Date(), isExcluded: false)
        let h = try handle(service)
        // A logically older create at the same key may survive a delete/recreate.
        // It must not make the current live create ambiguous.
        try caaExecute(h, """
            CREATE TEMP TABLE historical_wal AS
            SELECT * FROM sync_operations_wal WHERE operation_id=?;
            """, [accepted.operationId])
        try caaExecute(h, """
            UPDATE historical_wal
            SET operation_id='historical-op', generation='historical-generation',
                phase='succeeded', create_acceptance_id='historical-acceptance',
                idempotency_key='historical-op|historical-generation|createFile';
            """)
        try caaExecute(h, "INSERT INTO sync_operations_wal SELECT * FROM historical_wal;")
        try caaExecute(h, "DROP TABLE historical_wal;")
        let retried = try service.completedCreateAcceptance(
            objectId: "/historical.txt", parentId: "ROOT", name: "historical.txt",
            remotePath: "/historical.txt", payloadHash: caaSha256(bytes),
            size: Int64(bytes.count))
        try expect(retried?.operationId == accepted.operationId
            && retried?.generationId == accepted.generationId,
                   "T-15 only the current-generation create defines a retried save")
        let historicalCount = try caaCount(h, """
            SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id=? AND object_id=?
            """, [vault, "/historical.txt"])
        try expect(historicalCount == 2,
                   "T-15 the historical row stays as audit history, without ambiguity")
    }

    // MARK: - T-16 a journal-only dead acceptance can be retired for a new save

    do {
        let vault = newVault("dead-journal")
        let directory = root.appendingPathComponent("dead-journal")
        let service = makeService(vault, directory)
        let initialStub = CAAVaultStub(vaultId: vault)
        service.activeVFS = initialStub
        let oldBytes = Data("lost before any owner existed".utf8)
        let oldPayload = try writePayload(directory, "dead-source.bin", oldBytes)
        service.journalFaultInjector = {
            if $0 == .createAcceptanceJournaled { throw CAAFailure.injected }
        }
        do {
            _ = try service.acceptCreatedFile(
                payloadURL: oldPayload, objectId: "/recreated.bin", parentId: "ROOT",
                name: "recreated.bin", remotePath: "/recreated.bin", size: Int64(oldBytes.count),
                acceptedModifiedAt: Date(timeIntervalSince1970: 1_700_000_500), isExcluded: false)
            throw CAAFailure.assertion("T-16: expected journal-only fault")
        } catch CAAFailure.injected {}
        try expect(try service.queue.pendingCommitEntries().count == 1,
                   "T-16 the dead acceptance is durable before classification")
        try FileManager.default.removeItem(at: oldPayload)

        let reopened = makeService(vault, directory)
        let stub = CAAVaultStub(vaultId: vault)
        reopened.activeVFS = stub
        try reopened.withJournalCommit {}

        let newBytes = Data("new save after unanchored retirement".utf8)
        let newPayload = try writePayload(directory, "new-source.bin", newBytes)
        let accepted = try reopened.withJournalCommit { () throws -> CreatedFileAcceptance in
            try reopened.acceptCreatedFile(
                payloadURL: newPayload, objectId: "/recreated.bin", parentId: "ROOT",
                name: "recreated.bin", remotePath: "/recreated.bin", size: Int64(newBytes.count),
                acceptedModifiedAt: Date(timeIntervalSince1970: 1_700_000_600), isExcluded: false)
        }
        try expect(accepted.metadata.size == Int64(newBytes.count)
            && stub.registrations["/recreated.bin"]?.stableId == accepted.sourceStableId,
                   "T-16 a fresh save succeeds with its own identity after unanchored retirement")
        try expect(try reopened.queue.pendingCommitEntries().isEmpty,
                   "T-16 the replacement save completes its journal")
    }

    // MARK: - T-17 local-only owner follows rename/delete

    do {
        let vault = newVault("local-owner-lifecycle")
        let directory = root.appendingPathComponent("local-owner-lifecycle")
        let service = makeService(vault, directory)
        guard let database = service.syncDatabase else {
            throw CAAFailure.assertion("T-17: missing sync_v2")
        }
        let bytes = Data("local-only owner lifecycle".utf8)
        let sha = caaSha256(bytes)
        let source = try writePayload(directory, "local-owner-source.bin", bytes)
        let acceptance = try CreateAcceptanceCoordinator.makeAcceptance(
            vaultId: vault, objectId: "/local-life.bin", parentId: "ROOT",
            name: "local-life.bin", size: Int64(bytes.count),
            acceptedModifiedAt: Date(timeIntervalSince1970: 1_700_000_700),
            sourceURL: source, targetPath: "/local-life.bin",
            vfsRemotePath: "/local-life.bin", metadataRemotePath: "/local-life.bin",
            isEncrypted: false, isExcluded: true)
        try service.queue.registerLocalOnlyCreatePayload(acceptance)
        try SyncGenerationCommitter.ensurePayloadDir(vaultId: vault)
        let durable = URL(fileURLWithPath: acceptance.payloadPath)
        try bytes.write(to: durable)
        try service.relocateLocalOnlyCreatePayload(
            oldObjectId: "/local-life.bin", newObjectId: "/local-life-renamed.bin",
            newName: "local-life-renamed.bin", newParentId: "FOLDER",
            newTargetPath: "/FOLDER/local-life-renamed.bin")
        let qh = try service.queue.conn.getHandle()
        try expect(try caaCount(qh, """
            SELECT COUNT(*) FROM sync_local_only_payloads
            WHERE object_id=? AND name=? AND parent_id=? AND target_path=?
            """, ["/local-life-renamed.bin", "local-life-renamed.bin", "FOLDER",
                  "/FOLDER/local-life-renamed.bin"]) == 1,
                   "T-17 a local-only rename keeps one aligned durable owner")
        try service.releaseLocalOnlyCreatePayload(objectId: "/local-life-renamed.bin")
        try expect(try caaCount(qh, """
            SELECT COUNT(*) FROM sync_local_only_payloads WHERE object_id IN (?,?)
            """, ["/local-life.bin", "/local-life-renamed.bin"]) == 0,
                   "T-17 deleting a local-only object releases its owner rows")
        let referenceCount = try SyncGenerationCommitter(syncDatabase: database, vaultId: vault)
            .payloadReferenceCount(sha: sha, vaultId: vault)
        try expect(!FileManager.default.fileExists(atPath: durable.path) && referenceCount == 0,
                   "T-17 the last local-only owner releases its content-addressed bytes")
    }

    // MARK: - T-18 local-only delete allows same-key re-create

    do {
        let vault = newVault("local-recreate")
        let directory = root.appendingPathComponent("local-recreate")
        let service = makeService(vault, directory)
        let stub = CAAVaultStub(vaultId: vault)
        service.activeVFS = stub
        let firstBytes = Data("first excluded generation".utf8)
        let firstPayload = try writePayload(directory, "first.nosync", firstBytes)
        let first = try service.acceptCreatedFile(
            payloadURL: firstPayload, objectId: "/recreate.nosync", parentId: "ROOT",
            name: "recreate.nosync", remotePath: "/recreate.nosync",
            size: Int64(firstBytes.count),
            acceptedModifiedAt: Date(timeIntervalSince1970: 1_700_000_800), isExcluded: true)
        try service.releaseLocalOnlyCreatePayload(objectId: "/recreate.nosync")
        try expect(try service.metadataStore.getMetadataPersistent(fileId: "/recreate.nosync") == nil,
                   "T-18 local-only delete removes its sync metadata mirror")
        stub.forgetRegistration(fileId: "/recreate.nosync")
        let secondBytes = Data("second excluded generation at same key".utf8)
        let secondPayload = try writePayload(directory, "second.nosync", secondBytes)
        let second = try service.acceptCreatedFile(
            payloadURL: secondPayload, objectId: "/recreate.nosync", parentId: "ROOT",
            name: "recreate.nosync", remotePath: "/recreate.nosync",
            size: Int64(secondBytes.count),
            acceptedModifiedAt: Date(timeIntervalSince1970: 1_700_000_900), isExcluded: true)
        try expect(second.metadata.size == Int64(secondBytes.count)
            && second.generationId != first.generationId
            && second.sourceStableId != first.sourceStableId,
                   "T-18 same-key local-only re-create receives a fresh generation and identity")
        let pendingAfterRecreate = try service.queue.pendingCommitEntries()
        let localOwnerAfterRecreate = try service.queue.localOnlyCreateAcceptance(
            forObjectId: "/recreate.nosync")
        try expect(pendingAfterRecreate.isEmpty && localOwnerAfterRecreate != nil,
                   "T-18 the fresh local-only acceptance is complete and owned")
    }

    // MARK: - T-19 real VFSDatabase create_acceptance_tokens retirement & stale-claim self-heal
    do {
        let dir = root.appendingPathComponent("real-vfs-tokens")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let vfsDB = VFSDatabase(vaultId: "t19-vault", directory: dir)
        try vfsDB.initialize(vaultId: "t19-vault", basePath: "/d")
        defer { vfsDB.close() }
        let ts = Date(timeIntervalSince1970: 1_700_001_000)

        // 1. Delete file retires its token, allowing fresh same-key create acceptance
        try vfsDB.insertCreateAcceptance(
            id: "file_same.c9r", name: "a.mp4", parentId: "ROOT", size: 12,
            remotePath: "/d/a.c9r", modifiedAt: ts,
            expectedStableId: "fp_stable_1", token: "tok_1")
        try expect(try vfsDB.hasCreateAcceptanceAnchor(
            token: "tok_1", objectId: "file_same.c9r", stableId: "fp_stable_1"),
                   "T-19a initial acceptance token anchor exists")
        try vfsDB.deleteFile(id: "file_same.c9r")
        try expect(!(try vfsDB.hasCreateAcceptanceAnchor(
            token: "tok_1", objectId: "file_same.c9r", stableId: "fp_stable_1")),
                   "T-19b deleteFile retires its create_acceptance_tokens row")
        try vfsDB.insertCreateAcceptance(
            id: "file_same.c9r", name: "a.mp4", parentId: "ROOT", size: 24,
            remotePath: "/d/a.c9r", modifiedAt: ts.addingTimeInterval(1),
            expectedStableId: "fp_stable_2", token: "tok_2")
        try expect(try vfsDB.hasCreateAcceptanceAnchor(
            token: "tok_2", objectId: "file_same.c9r", stableId: "fp_stable_2"),
                   "T-19c same-key recreate succeeds with fresh token after deleteFile")

        // 2. Delete directory retires descendant token rows
        try vfsDB.insertDirectory(id: "dir_sub", name: "sub", parentId: "ROOT", encryptedId: "sub", remotePath: "/d/sub")
        try vfsDB.insertCreateAcceptance(
            id: "file_child.c9r", name: "b.mp4", parentId: "dir_sub", size: 10,
            remotePath: "/d/sub/b.c9r", modifiedAt: ts,
            expectedStableId: "fp_child_1", token: "tok_child_1")
        try vfsDB.deleteDirectory(id: "dir_sub")
        try expect(!(try vfsDB.hasCreateAcceptanceAnchor(
            token: "tok_child_1", objectId: "file_child.c9r", stableId: "fp_child_1")),
                   "T-19d deleteDirectory retires descendant create_acceptance_tokens rows")

        // 3. Legacy orphaned row (object_id removed from files & item_identities) self-heals on recreate
        try vfsDB.connection.execute(sql: """
            INSERT INTO create_acceptance_tokens(token, stable_id, object_id, created_at)
            VALUES ('tok_legacy_orphan', 'fp_legacy_orphan', 'file_orphan.c9r', 1.0);
            """)
        try vfsDB.insertCreateAcceptance(
            id: "file_orphan.c9r", name: "orphan.mp4", parentId: "ROOT", size: 99,
            remotePath: "/d/orphan.c9r", modifiedAt: ts,
            expectedStableId: "fp_orphan_new", token: "tok_orphan_new")
        try expect(!(try vfsDB.hasCreateAcceptanceAnchor(
            token: "tok_legacy_orphan", objectId: "file_orphan.c9r", stableId: "fp_legacy_orphan"))
            && (try vfsDB.hasCreateAcceptanceAnchor(
                token: "tok_orphan_new", objectId: "file_orphan.c9r", stableId: "fp_orphan_new")),
                   "T-19e legacy orphaned create_acceptance_tokens row is replaced on fresh acceptance")

        // 4. Reusing an already-claimed stable_id still fails closed
        var stableIdRejected = false
        do {
            try vfsDB.insertCreateAcceptance(
                id: "file_other.c9r", name: "other.mp4", parentId: "ROOT", size: 5,
                remotePath: "/d/other.c9r", modifiedAt: ts,
                expectedStableId: "fp_orphan_new", token: "tok_steal_stable")
        } catch {
            stableIdRejected = true
        }
        try expect(stableIdRejected, "T-19f stealing an existing stable_id fails closed")

        // 5. Same-key insert against a live file still fails closed
        var liveCollisionRejected = false
        do {
            try vfsDB.insertCreateAcceptance(
                id: "file_orphan.c9r", name: "orphan.mp4", parentId: "ROOT", size: 99,
                remotePath: "/d/orphan.c9r", modifiedAt: ts,
                expectedStableId: "fp_orphan_collision", token: "tok_orphan_collision")
        } catch {
            liveCollisionRejected = true
        }
        try expect(liveCollisionRejected, "T-19g colliding with a live VFS file fails closed")
    }

    // MARK: - T-20 real 3-store recreate, preflight drift guard, quarantined persistence & diagnostic repair
    do {
        final class RealVFSVaultAdapter: SyncVaultAccess {
            let vaultId: String?
            let isEncrypted = false
            let db: VFSDatabase
            init(vaultId: String, db: VFSDatabase) { self.vaultId = vaultId; self.db = db }
            func registerCreateAcceptanceForSync(_ metadata: FileMetadata, expectedStableId: String, acceptanceToken: String) throws -> String {
                try db.insertCreateAcceptance(
                    id: metadata.fileId, name: metadata.name, parentId: metadata.parentId,
                    size: metadata.size, remotePath: metadata.remotePath ?? metadata.fileId,
                    modifiedAt: metadata.localModifiedAt ?? Date(),
                    expectedStableId: expectedStableId, token: acceptanceToken)
            }
            func hasCreateAcceptanceAnchor(acceptanceId: String, objectId: String, stableId: String) throws -> Bool {
                try db.hasCreateAcceptanceAnchor(token: acceptanceId, objectId: objectId, stableId: stableId)
            }
            func hasIndependentItemKey(_ id: String) throws -> Bool { try db.hasItemOrIdentity(id: id) }
            func orphanedItemIdentity(for id: String) throws -> String? { try db.hasOrphanedItemIdentity(id: id) }
            @discardableResult
            func retireOrphanedItemIdentity(stableId: String, currentId: String) throws -> Bool {
                try db.retireOrphanedItemIdentity(stableId: stableId, currentId: currentId)
            }
            func uploadSourceStableIdentifier(for id: String) throws -> String? { try db.itemAliasRepo.stableIdentifier(for: id) }
            func resolveItemIdentifier(_ id: String) throws -> String { try db.itemAliasRepo.resolve(id) }
            func resolveLegacyItemIdentifier(_ id: String) throws -> String { id }
            func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
                throw CAAFailure.assertion("No network")
            }
            func deleteRemoteItem(remotePath: String, directoryId: String?) async throws {}
            func deleteFromLocalDatabaseOnly(itemId: String) {}
            func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws {}
            func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem {
                throw CAAFailure.assertion("No mkdir")
            }
            func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws {}
        }

        let vault = newVault("t20-three-store")
        let dir = root.appendingPathComponent("t20-three-store")
        let backupDir = root.appendingPathComponent("t20-backups")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let vfsDB = VFSDatabase(vaultId: vault, directory: dir)
        try vfsDB.initialize(vaultId: vault, basePath: "/")
        defer { vfsDB.close() }

        let service = makeService(vault, dir)
        let manager = SyncManager(service: service)
        let adapter = RealVFSVaultAdapter(vaultId: vault, db: vfsDB)
        service.activeVFS = adapter
        let sh = try service.syncDatabase!.getHandle()

        // 1. Create -> confirm deletion across VFS + sync_v2 + legacy -> same-key recreate succeeds
        let bytes1 = Data("t20 first generation".utf8)
        let p1 = try writePayload(dir, "clip1.mp4", bytes1)
        let first = try service.acceptCreatedFile(
            payloadURL: p1, objectId: "/clip.mp4", parentId: "ROOT",
            name: "clip.mp4", remotePath: "/clip.mp4", size: Int64(bytes1.count),
            acceptedModifiedAt: Date(timeIntervalSince1970: 1_700_002_000), isExcluded: false)
        // Mark the WAL row completed and item synced/deleted cleanly
        try service.syncDatabase!.execute(sql: "UPDATE sync_operations_wal SET phase='succeeded' WHERE operation_id='\(first.operationId)';")
        try service.syncDatabase!.execute(sql: "UPDATE sync_items SET sync_status='synced' WHERE vault_id='\(vault)' AND object_id='/clip.mp4';")
        try service.confirmExactRemoteDeletion(objectId: "/clip.mp4")
        try vfsDB.deleteFile(id: "/clip.mp4")
        try service.metadataStore.removeMetadataPersistent(fileId: "/clip.mp4")
        try service.queue.removeUnstartedItemsPersistent(ids: [first.legacyItemId])
        try expect(try service.inspectCreateKeyConflict(objectId: "/clip.mp4") == nil,
                   "T-20a deleted sync_v2 row does not block same-key recreate preflight")
        let bytes2 = Data("t20 second generation after remote delete".utf8)
        let p2 = try writePayload(dir, "clip2.mp4", bytes2)
        let second = try service.acceptCreatedFile(
            payloadURL: p2, objectId: "/clip.mp4", parentId: "ROOT",
            name: "clip.mp4", remotePath: "/clip.mp4", size: Int64(bytes2.count),
            acceptedModifiedAt: Date(timeIntervalSince1970: 1_700_002_100), isExcluded: false)
        try expect(second.generationId != first.generationId
            && second.sourceStableId != first.sourceStableId
            && (try caaText(sh, "SELECT sync_status FROM sync_items WHERE vault_id=? AND object_id=?", [vault, "/clip.mp4"])) == "localCommitted",
                   "T-20b same-key recreate revives deleted sync_items row with fresh identity and generation")

        // 2. Preflight detects orphaned VFS identity & live sync_v2 drift without creating a dead journal
        try vfsDB.connection.execute(sql: "DELETE FROM files WHERE id='/orphan_id.mp4';")
        try vfsDB.connection.execute(sql: "INSERT INTO item_identities(stable_id, current_id, created_at) VALUES ('fp_orphan_id', '/orphan_id.mp4', 1.0);")
        let conflictOrphan = try service.inspectCreateKeyConflict(objectId: "/orphan_id.mp4")
        try expect(conflictOrphan == .orphanedVFSIdentity(stableId: "fp_orphan_id"),
                   "T-20c preflight detects orphaned item_identities without live VFS row")

        try vfsDB.connection.execute(sql: "INSERT INTO create_acceptance_tokens(token, stable_id, object_id, created_at) VALUES ('tok_t20_orphan', 'fp_t20_tok', '/tok_orphan.mp4', 1.0);")
        try service.syncDatabase!.execute(sql: """
            INSERT INTO sync_items(vault_id, object_id, parent_id, name, is_directory, size, remote_path, local_modified_at, sync_status, pin_policy, created_at, updated_at)
            VALUES ('\(vault)', '/clean_missing.mp4', NULL, 'clean_missing.mp4', 0, 10, '/clean_missing.mp4', 1.0, 'synced', 'automatic', 1.0, 1.0),
                   ('\(vault)', '/dirty_missing.mp4', NULL, 'dirty_missing.mp4', 0, 10, '/dirty_missing.mp4', 1.0, 'localCommitted', 'automatic', 1.0, 1.0);
            """)
        let conflictDirty = try service.inspectCreateKeyConflict(objectId: "/dirty_missing.mp4")
        try expect(conflictDirty == .liveSyncV2Item(status: "localCommitted"),
                   "T-20d preflight detects live sync_v2 row missing from VFS")

        // 3. Quarantined journal persists across cold reopen
        try service.queue.recordQuarantinedJournal(
            entryId: "createAcceptance:dead-t20", acceptanceId: "dead-t20",
            objectId: "/dead.mp4", name: "dead.mp4", reason: "Simulated dead journal")
        let fakeAcceptance = SyncCreateAcceptance(
            acceptanceId: "dead-t20", vaultId: vault, generationId: "g-dead", operationId: "op-dead",
            legacyItemId: "leg-dead", stableId: "fp_dead",
            metadata: FileMetadata(fileId: "/dead.mp4", name: "dead.mp4", parentId: "ROOT", isDirectory: false, syncStatus: .pendingUpload, size: 1),
            targetPath: "/dead.mp4", vfsRemotePath: "/dead.mp4",
            payloadSourcePath: "", payloadTemporaryPath: "", payloadPath: "",
            payloadSHA256: "00", isEncrypted: false, isExcluded: false, createdAt: Date())
        try service.queue.persistCommitEntry(SyncCommitEntry(id: fakeAcceptance.journalId, kind: .createAcceptance, createAcceptance: fakeAcceptance))
        let reopened = makeService(vault, dir)
        reopened.configure(storageClient: LocalStorageClient(), vfs: adapter)
        try expect(reopened.isCreateAcceptanceQuarantined("dead-t20"),
                   "T-20e quarantined journal state persists across cold reopen")

        // 4. Diagnostic scan & backup-first safe repair
        let before = try StoreConsistencyDiagnostic.scan(vaultId: vault, syncManager: manager, vfsDatabase: vfsDB)
        let hasOrphanId = before.issues.contains { $0.kind == .orphanedVFSIdentity && $0.objectId == "/orphan_id.mp4" }
        let hasOrphanTok = before.issues.contains { $0.kind == .orphanedAcceptanceToken && $0.objectId == "/tok_orphan.mp4" }
        let hasCleanMissing = before.issues.contains { $0.kind == .syncItemMissingVFS && $0.objectId == "/clean_missing.mp4" && $0.safeToRepair }
        let hasDirtyMissing = before.issues.contains { $0.kind == .syncItemMissingVFS && $0.objectId == "/dirty_missing.mp4" && !$0.safeToRepair }
        let hasQuarantined = before.issues.contains { $0.kind == .quarantinedJournal && $0.entryId == "createAcceptance:dead-t20" && $0.safeToRepair }
        try expect(hasOrphanId && hasOrphanTok && hasCleanMissing && hasDirtyMissing && hasQuarantined,
                   "T-20f diagnostic scan detects all 5 anomaly categories with accurate safety classification")

        let repaired = try StoreConsistencyDiagnostic.repairSafeIssues(vaultId: vault, syncManager: manager, vfsDatabase: vfsDB, backupRoot: backupDir)
        let backupContents = (try? FileManager.default.contentsOfDirectory(atPath: repaired.backupDirectory.path)) ?? []
        try expect(!backupContents.isEmpty
            && repaired.repairedIdentities == 1
            && repaired.repairedTokens == 1
            && repaired.repairedSyncItems == 1
            && repaired.repairedJournals == 1
            && repaired.errors.isEmpty,
                   "T-20g safe repair creates DB backups and fixes only provably safe items")

        let after = try StoreConsistencyDiagnostic.scan(vaultId: vault, syncManager: manager, vfsDatabase: vfsDB)
        try expect(after.repairableCount == 0
            && after.issues.count == 1
            && after.issues[0].objectId == "/dirty_missing.mp4",
                   "T-20h dirty localCommitted sync_v2 row is preserved for manual review")

        // 5. Transient replay errors must never be persisted as quarantined
        try expect(SyncService.isTransientQuarantineError(SyncError.operationFailed("database is locked"))
            && SyncService.isTransientQuarantineError(SyncError.operationFailed("Cannot inspect WAL (SQLite 5)"))
            && SyncService.isTransientQuarantineError(SyncError.operationFailed("Create acceptance is waiting for its vault"))
            && !SyncService.isTransientQuarantineError(VFSError.databaseError("Preallocated VFS identity is already owned")),
                   "T-20i transient errors skip persistent quarantine while deterministic ownership errors stay quarantined")

        // 6. Explicit retireQuarantinedJournal refuses to drop a journal still gating a legacy queue row
        try service.queue.conn.execute(sql: """
            INSERT INTO sync_queue(id, vault_id, file_id, operation_json, created_at, create_acceptance_id, create_acceptance_ready)
            VALUES ('q-gated-t20', '\(vault)', '/gated.mp4', '{}', 1.0, 'gated-acc-t20', 0);
            """)
        var gatedRejected = false
        do {
            try StoreConsistencyDiagnostic.retireQuarantinedJournal(
                entryId: "createAcceptance:gated-acc-t20", vaultId: vault,
                syncManager: manager, vfsDatabase: vfsDB, backupRoot: backupDir)
        } catch {
            gatedRejected = true
        }
        try expect(gatedRejected, "T-20j retireQuarantinedJournal refuses to orphan a gated sync_queue row")

        // 7. T-22 healSafeCreateKeyDrift auto-heals safe orphan identity & clean sync_v2 rows,
        //    while refusing to touch dirty localCommitted rows or active WAL rows.
        try vfsDB.connection.execute(sql: """
            INSERT INTO item_identities(stable_id, current_id, created_at)
            VALUES ('fp_t22_orphan', '/t22_orphan.mp4', 1.0);
            """)
        try service.syncDatabase!.execute(sql: """
            INSERT INTO sync_items(vault_id, object_id, parent_id, name, is_directory, size, remote_path, local_modified_at, sync_status, pin_policy, created_at, updated_at)
            VALUES ('\(vault)', '/t22_clean.mp4', NULL, 't22_clean.mp4', 0, 10, '/t22_clean.mp4', 1.0, 'synced', 'automatic', 1.0, 1.0),
                   ('\(vault)', '/t22_dirty.mp4', NULL, 't22_dirty.mp4', 0, 10, '/t22_dirty.mp4', 1.0, 'localCommitted', 'automatic', 1.0, 1.0),
                   ('\(vault)', '/t22_active_wal.mp4', NULL, 't22_active_wal.mp4', 0, 10, '/t22_active_wal.mp4', 1.0, 'synced', 'automatic', 1.0, 1.0);
            INSERT INTO sync_operations_wal(operation_id, vault_id, object_id, generation, operation_type, target_path, phase, idempotency_key, created_at, updated_at)
            VALUES ('op_t22_wal', '\(vault)', '/t22_active_wal.mp4', 'g_t22', 'createFile', '/t22_active_wal.mp4', 'pending', 'op_t22_wal|g_t22|createFile', 1.0, 1.0);
            """)
        try vfsDB.connection.execute(sql: """
            INSERT INTO item_identities(stable_id, current_id, created_at)
            VALUES ('fp_t22_clean', '/t22_clean.mp4', 1.0);
            """)
        let healedOrphan = try service.healSafeCreateKeyDrift(objectId: "/t22_orphan.mp4")
        try expect(healedOrphan && (try service.inspectCreateKeyConflict(objectId: "/t22_orphan.mp4")) == nil,
                   "T-22a healSafeCreateKeyDrift retires orphaned item_identities row in place")
        let healedClean = try service.healSafeCreateKeyDrift(objectId: "/t22_clean.mp4")
        try expect(healedClean
            && (try service.inspectCreateKeyConflict(objectId: "/t22_clean.mp4")) == nil
            && (try caaText(sh, "SELECT sync_status FROM sync_items WHERE vault_id=? AND object_id=?", [vault, "/t22_clean.mp4"])) == "deleted",
                   "T-22b healSafeCreateKeyDrift transitions clean orphaned sync_v2 row to deleted and retires identity")
        let refusedDirty = try service.healSafeCreateKeyDrift(objectId: "/t22_dirty.mp4")
        try expect(!refusedDirty
            && (try caaText(sh, "SELECT sync_status FROM sync_items WHERE vault_id=? AND object_id=?", [vault, "/t22_dirty.mp4"])) == "localCommitted",
                   "T-22c healSafeCreateKeyDrift refuses to touch dirty localCommitted row")
        let refusedWAL = try service.healSafeCreateKeyDrift(objectId: "/t22_active_wal.mp4")
        try expect(!refusedWAL
            && (try caaText(sh, "SELECT sync_status FROM sync_items WHERE vault_id=? AND object_id=?", [vault, "/t22_active_wal.mp4"])) == "synced",
                   "T-22d healSafeCreateKeyDrift refuses to touch object with active WAL operation")
    }

    // MARK: - T-21 auto-heal consistency, throttle, zero-backup clean scan & backup pruning
    do {
        let vault = newVault("t21-auto-heal")
        let dir = root.appendingPathComponent("t21-auto-heal")
        let backupDir = root.appendingPathComponent("t21-backups")
        let missingDir = root.appendingPathComponent("t21-missing-vfs")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let service = makeService(vault, dir)
        var notifiedVaults: [String] = []
        service.vaultReconciledNotifier = { notifiedVaults.append($0) }
        let t0 = Date(timeIntervalSince1970: 1_700_005_000)

        // 1. Missing vfs.db is a safe no-op and does not consume throttle quota or create dir
        let noVFSResult = service.autoHealConsistencyIfNeeded(
            now: t0, vfsDirectory: missingDir, backupRoot: backupDir, throttleSeconds: 300)
        try expect(noVFSResult == nil
            && service.lastAutoHealAt == nil
            && !FileManager.default.fileExists(atPath: missingDir.path)
            && notifiedVaults.isEmpty,
                   "T-21a missing vfs.db returns nil without creating directories, throttling, or notifying")

        let vfsDB = VFSDatabase(vaultId: vault, directory: dir)
        try vfsDB.initialize(vaultId: vault, basePath: "/")
        defer { vfsDB.close() }

        // Seed safe orphan drift
        try vfsDB.connection.execute(sql: """
            INSERT INTO item_identities(stable_id, current_id, created_at)
            VALUES ('fp_t21_orphan', '/t21_orphan.mp4', 1.0);
            INSERT INTO create_acceptance_tokens(token, stable_id, object_id, created_at)
            VALUES ('tok_t21_orphan', 'fp_t21_tok', '/t21_tok_orphan.mp4', 1.0);
            """)

        // 2. First pass repairs safe drift, backs up DBs, and notifies Finder
        let healed = service.autoHealConsistencyIfNeeded(
            now: t0, vfsDirectory: dir, backupRoot: backupDir, throttleSeconds: 300)
        let backupsAfterHeal = (try? FileManager.default.contentsOfDirectory(
            atPath: backupDir.path).filter { !$0.hasPrefix(".") }) ?? []
        try expect(healed?.repairedIdentities == 1
            && healed?.repairedTokens == 1
            && healed?.totalRepaired == 2
            && healed?.errors.isEmpty == true
            && backupsAfterHeal.count == 1
            && notifiedVaults == [vault],
                   "T-21b autoHealConsistencyIfNeeded repairs safe drift, creates 1 backup, and notifies Finder")

        // 3. Call within throttle window is a no-op
        try vfsDB.connection.execute(sql: """
            INSERT INTO item_identities(stable_id, current_id, created_at)
            VALUES ('fp_t21_throttled', '/t21_throttled.mp4', 1.0);
            """)
        let throttled = service.autoHealConsistencyIfNeeded(
            now: t0.addingTimeInterval(60), vfsDirectory: dir, backupRoot: backupDir, throttleSeconds: 300)
        try expect(throttled == nil
            && notifiedVaults.count == 1
            && (try vfsDB.orphanedItemIdentities()).count == 1,
                   "T-21c autoHealConsistencyIfNeeded throttles repeat calls within 300s")

        // 4. Clean scan after throttle creates zero backups and does not notify
        try vfsDB.connection.execute(sql: "DELETE FROM item_identities WHERE stable_id='fp_t21_throttled';")
        let cleanPass = service.autoHealConsistencyIfNeeded(
            now: t0.addingTimeInterval(301), vfsDirectory: dir, backupRoot: backupDir, throttleSeconds: 300)
        let backupsAfterClean = (try? FileManager.default.contentsOfDirectory(
            atPath: backupDir.path).filter { !$0.hasPrefix(".") }) ?? []
        try expect(cleanPass == nil
            && backupsAfterClean.count == 1
            && notifiedVaults.count == 1,
                   "T-21d clean scan past throttle creates zero extra backups and skips Finder notify")

        // 5. Dirty localCommitted row missing from VFS is never auto-repaired or backed up
        try service.syncDatabase!.execute(sql: """
            INSERT INTO sync_items(vault_id, object_id, parent_id, name, is_directory, size, remote_path, local_modified_at, sync_status, pin_policy, created_at, updated_at)
            VALUES ('\(vault)', '/t21_dirty.mp4', NULL, 't21_dirty.mp4', 0, 10, '/t21_dirty.mp4', 1.0, 'localCommitted', 'automatic', 1.0, 1.0);
            """)
        let dirtyPass = service.autoHealConsistencyIfNeeded(
            now: t0.addingTimeInterval(602), vfsDirectory: dir, backupRoot: backupDir, throttleSeconds: 300)
        let backupsAfterDirty = (try? FileManager.default.contentsOfDirectory(
            atPath: backupDir.path).filter { !$0.hasPrefix(".") }) ?? []
        let dirtyStatus = try caaText(
            try service.syncDatabase!.getHandle(),
            "SELECT sync_status FROM sync_items WHERE vault_id=? AND object_id=?",
            [vault, "/t21_dirty.mp4"])
        try expect(dirtyPass == nil
            && dirtyStatus == "localCommitted"
            && backupsAfterDirty.count == 1
            && notifiedVaults.count == 1,
                   "T-21e autoHealConsistencyIfNeeded refuses to touch dirty localCommitted rows")

        // 6. Backup retention caps DiagnosticBackups at 10 directories
        let retentionRoot = root.appendingPathComponent("t21-retention")
        try FileManager.default.createDirectory(at: retentionRoot, withIntermediateDirectories: true)
        for i in 0..<12 {
            let fake = retentionRoot.appendingPathComponent(String(format: "20260101-0000%02d-aaaaaa", i))
            try FileManager.default.createDirectory(at: fake, withIntermediateDirectories: true)
        }
        let manager = SyncManager(service: service)
        _ = try StoreConsistencyDiagnostic.repairSafeIssues(
            vaultId: vault, syncManager: manager, vfsDatabase: vfsDB, backupRoot: retentionRoot)
        let retained = (try? FileManager.default.contentsOfDirectory(
            atPath: retentionRoot.path).filter { !$0.hasPrefix(".") }) ?? []
        try expect(retained.count == 10,
                   "T-21f DiagnosticBackups retention caps backup directories at 10 (got \(retained.count))")
    }

    // 7. T-23: Uninitialized vfs.db (missing files/directories tables) fails closed without raw SQLite error
    do {
        let vault = "create-acceptance-uninit-\(UUID().uuidString.prefix(8))"
        let dir = root.appendingPathComponent("t23-\(vault)")
        let backupDir = root.appendingPathComponent("t23-backups")
        defer {
            try? FileManager.default.removeItem(at: dir)
            try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault))
        }
        let vfsDB = VFSDatabase(vaultId: vault, directory: dir)
        try vfsDB.open()
        defer { vfsDB.close() }
        try expect(!(try vfsDB.hasCoreTables()),
                   "T-23a VFSDatabase opened without initialize reports missing core tables")

        let service = makeService(vault, dir)
        defer { service.syncDatabase?.close() }
        let manager = SyncManager(service: service)
        try service.syncDatabase!.execute(sql: """
            INSERT INTO sync_items(vault_id, object_id, parent_id, name, is_directory, size, remote_path, local_modified_at, sync_status, pin_policy, created_at, updated_at)
            VALUES ('\(vault)', '/t23_keep.txt', NULL, 't23_keep.txt', 0, 5, '/t23_keep.txt', 1.0, 'synced', 'automatic', 1.0, 1.0);
            """)

        var scanThrewTypedError = false
        do {
            _ = try StoreConsistencyDiagnostic.scan(vaultId: vault, syncManager: manager, vfsDatabase: vfsDB)
        } catch let error as StoreConsistencyDiagnosticError {
            scanThrewTypedError = (error == .vfsNotInitialized(vaultId: vault))
        }
        try expect(scanThrewTypedError,
                   "T-23b scan fails with vfsNotInitialized instead of raw no such table: files")

        var repairThrewTypedError = false
        do {
            _ = try StoreConsistencyDiagnostic.repairSafeIssues(
                vaultId: vault, syncManager: manager, vfsDatabase: vfsDB, backupRoot: backupDir)
        } catch let error as StoreConsistencyDiagnosticError {
            repairThrewTypedError = (error == .vfsNotInitialized(vaultId: vault))
        }
        let rowStatusAfterRepair = try caaText(
            try service.syncDatabase!.getHandle(),
            "SELECT sync_status FROM sync_items WHERE vault_id=? AND object_id=?",
            [vault, "/t23_keep.txt"])
        let backupExists = FileManager.default.fileExists(atPath: backupDir.path)
        try expect(repairThrewTypedError && rowStatusAfterRepair == "synced" && !backupExists,
                   "T-23c repairSafeIssues fails closed with zero backups and leaves sync_items untouched")

        let autoHealResult = service.autoHealConsistencyIfNeeded(
            now: Date().addingTimeInterval(600), vfsDirectory: dir, backupRoot: backupDir, throttleSeconds: 300)
        try expect(autoHealResult == nil,
                   "T-23d autoHealConsistencyIfNeeded skips uninitialized vfs.db cleanly")
    }

    print("✅ create acceptance regression passed (\(checks) checks)")
}
