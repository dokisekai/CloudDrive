//
//  SyncCreateForkRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-208 create-412 fork regression, journal-first form.
//
//  The fork is now a new journal-first create (`forkForAsyncCreate` →
//  `CreateAcceptanceCoordinator`), so the old closure-based mirror API and the
//  "WAL four-write then legacy mirror" order no longer exist. This suite asserts
//  the current invariants instead:
//    T9/T10  static anchors: WALExecution + Replay still invoke the fork only for
//            create semantics; the resolver owns the single fork-name source.
//    T11     the resolver is lineage-driven (no payload-hash/name ownership).
//    T1~T5   WAL-track 412 on a real BaiduPan mock: one forked create with spec
//            name, null base ETag, shared content-addressed bytes, an offline
//            retry left committed+backoff, original left blocked/conflict.
//    T6      two 412 rounds produce exactly one fork (origin lineage + fork-of-fork).
//    T7      encrypted fork shape and the non-conflict negative gate.
//    T8      legacy-track (`useSyncV2Scheduling=false`) 412 forks a mirror that the
//            legacy track actually uploads.
//    T12     WAL prepare failure window: the journal/VFS survive, retry reuses the
//            exact IDs and never creates a second VFS/WAL/legacy row.
//    T13     legacy mirror failure window: WAL stays `prepared` (never claimable)
//            until the gated mirror/link exists, then the retry activates once.
//

import Foundation
import SQLite3
import CloudDriveContracts
import CloudDriveCore
import CloudDriveSupport
import CloudDrivePersistence
@testable import CloudDriveSync
import CloudDriveStorage

private struct SyncCreateForkFailure: Error, CustomStringConvertible {
    let description: String
}

private func d208ScalarInt64(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return 0 }
    return stmt.columnInt64(at: 0)
}
private func d208ScalarText(_ handle: OpaquePointer, _ sql: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return "" }
    return stmt.columnText(at: 0)
}
private func d208ScalarOptText(_ handle: OpaquePointer, _ sql: String) throws -> String? {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return nil }
    return stmt.columnOptionalText(at: 0)
}

private func d208MakeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

private final class D208StubNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

/// Journal-first vault double: honors the preallocated create token/identity and
/// records every registration so the suite can prove VFS idempotency.
private final class D208VaultStub: SyncVaultAccess, @unchecked Sendable {
    let vaultId: String?
    var isEncrypted = false
    private(set) var registrations: [String: (stableId: String, token: String)] = [:]

    init(vaultId: String) { self.vaultId = vaultId }

    func registerCreateAcceptanceForSync(_ metadata: FileMetadata,
                                         expectedStableId: String,
                                         acceptanceToken: String) throws -> String {
        if let existing = registrations[metadata.fileId] {
            guard existing.stableId == expectedStableId, existing.token == acceptanceToken else {
                throw SyncCreateForkFailure(description: "d208: VFS create identity changed on replay")
            }
            return existing.stableId
        }
        registrations[metadata.fileId] = (expectedStableId, acceptanceToken)
        return expectedStableId
    }

    func uploadSourceStableIdentifier(for id: String) throws -> String? {
        registrations[id]?.stableId
    }
    func resolveItemIdentifier(_ id: String) throws -> String { id }
    func resolveLegacyItemIdentifier(_ id: String) throws -> String { id }
    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?,
                    progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        throw StorageError.notSupported("D208 uploads are performed by the storage client")
    }
    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws {
        throw StorageError.notSupported("D208 deletion is not used by this suite")
    }
    func downloadFile(fileId: String, to destinationURL: URL,
                      progress: ((Double) -> Void)?) async throws {
        throw StorageError.notSupported("D208 download is not used by this suite")
    }
    func deleteFromLocalDatabaseOnly(itemId: String) {}
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem {
        VirtualFileItem(id: directoryId, name: name, isDirectory: true, size: 0,
                        modifiedAt: Date(), parentId: parentId)
    }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws {}
    /// Non-rekeying vault double: the accepted identity is verifiable but no key
    /// swap is needed, so the confirmed item is returned unchanged.
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem,
                              expectedSourceStableId: String?) throws -> UploadReconciliationResult {
        UploadReconciliationResult(currentItem: item, didReconcile: false, sourceKeyReused: false)
    }
}

private final class D208Box: @unchecked Sendable {
    var createCount = 0
    var createPaths: [String] = []
    var offline = false
    let lock = NSLock()
}

/// DEF-208 journal-first create-412 fork regression entry.
public func runSyncCreateForkRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw SyncCreateForkFailure(description: description) }
        checks += 1
        print("  [SyncCreateFork] PASSED: \(description)")
    }

    print("\n[SyncCreateFork] Running journal-first create-412 fork regressions")

    // ════════════════════════════════════════════════════════════════════════
    // Static anchors (T9 ~ T11)
    // ════════════════════════════════════════════════════════════════════════
    let walExecSrc = try String(contentsOfFile: "Sources/CloudDriveSync/SyncService+WALExecution.swift", encoding: .utf8)
    let replaySrc = try String(contentsOfFile: "Sources/CloudDriveSync/SyncService+Replay.swift", encoding: .utf8)
    let resolverSrc = try String(contentsOfFile: "Sources/CloudDriveSync/Conflict/SyncConflictResolver.swift", encoding: .utf8)

    try expect(walExecSrc.contains("forkForAsyncCreate")
        && walExecSrc.contains("item.operationType == \"createFile\""),
               "d208-T9: WALExecution catch still forks only createFile operations")
    try expect(replaySrc.contains("forkForAsyncCreate")
        && replaySrc.contains("item.expectedETag == nil"),
               "d208-T10: legacy Replay still forks only create semantics (expectedETag == nil)")
    try expect(resolverSrc.contains("func forkForAsyncCreate")
        && resolverSrc.contains("与远端冲突的副本")
        && resolverSrc.contains("createLineage(forForkOperationId:"),
               "d208-T11: the resolver owns the fork-name single source and suppresses fork-of-fork via exact lineage")

    let temporaryRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("d208-journal-first-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: temporaryRoot, withIntermediateDirectories: true)
    var createdVaults: [String] = []
    defer {
        for vault in createdVaults { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vault)) }
        try? FileManager.default.removeItem(at: temporaryRoot)
    }
    func newVault(_ label: String) -> String {
        let vault = "d208-\(label)-\(UUID().uuidString)"
        createdVaults.append(vault)
        return vault
    }

    // ════════════════════════════════════════════════════════════════════════
    // T1~T6: WAL-track 412 through the real BaiduPan mock
    // ════════════════════════════════════════════════════════════════════════
    func makeBaiduClient(_ vault: String) throws -> (BaiduPanStorageClient, URL) {
        let tokenDB = temporaryRoot.appendingPathComponent("token-\(UUID().uuidString).db")
        let store = BaiduPanTokenStore(dbURL: tokenDB)
        try store.saveAuthorized(vaultID: vault, appID: "app_1", clientID: "k", accessToken: "tok",
                                 refreshToken: "ref", expiresIn: 3600)
        let session = d208MakeMockSession()
        return (BaiduPanStorageClient(
            config: BaiduPanStorageConfig(appFolderName: "CloudDrive"),
            vaultID: vault, session: session, tokenStore: store), tokenDB)
    }

    do {
        let vault = newVault("t1")
        let (client, tokenDB) = try makeBaiduClient(vault)
        defer { try? FileManager.default.removeItem(at: tokenDB) }
        let box = D208Box()
        MockBaiduPanURLProtocol.requestHandler = { request in
            box.lock.lock()
            let isOffline = box.offline
            box.lock.unlock()
            if isOffline { throw URLError(.notConnectedToInternet) }
            let url = request.url?.absoluteString ?? ""
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.contains("method=meta") || url.contains("method=search") || url.contains("method=list") {
                return (ok, "{\"errno\":-9,\"errmsg\":\"file not found\"}".data(using: .utf8)!)
            }
            if url.contains("method=precreate") {
                return (ok, "{\"errno\":0,\"uploadid\":\"mock_up_d208t1\",\"return_type\":1,\"block_list\":[0]}".data(using: .utf8)!)
            }
            if url.contains("method=locateupload") {
                return (ok, "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!)
            }
            if url.contains("superfile2") {
                return (ok, "{\"errno\":0,\"md5\":\"mock_slice_d208t1\"}".data(using: .utf8)!)
            }
            if url.contains("method=create") {
                let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                if bodyStr.contains("isdir=0") {
                    box.lock.lock()
                    box.createCount += 1
                    box.offline = true
                    box.lock.unlock()
                    let json = "{\"errno\":0,\"fs_id\":88001,\"path\":\"/apps/CloudDrive/d208-tampered.txt\",\"size\":2048,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                    return (ok, json)
                }
            }
            return (ok, "{\"errno\":0}".data(using: .utf8)!)
        }

        let metadataStore = SyncMetadataStore(
            metadataURL: temporaryRoot.appendingPathComponent("t1-meta-\(UUID().uuidString).db"), vaultId: vault)
        let queue = OfflineSyncQueue(queueURL: temporaryRoot.appendingPathComponent("t1-queue-\(UUID().uuidString).db"))
        let service = SyncService(vaultId: vault, metadataStore: metadataStore,
            queue: queue,
            networkMonitor: D208StubNetwork(), automaticallyProcessesQueue: false, notifiesFileProvider: false)
        service.useSyncV2Scheduling = true
        let vaultStub = D208VaultStub(vaultId: vault)
        service.configure(storageClient: client, vfs: vaultStub)
        guard let svcDb = service.syncDatabase else {
            throw SyncCreateForkFailure(description: "d208-T1: service.syncDatabase == nil")
        }
        let svcHandle = try svcDb.getHandle()
        let payloadURL = temporaryRoot.appendingPathComponent("t1-payload-\(UUID().uuidString).bin")
        try Data(repeating: 0x5A, count: 2048).write(to: payloadURL)
        _ = try service.commitGeneration(
            payloadURL: payloadURL, objectId: "/d208/t1.txt", parentId: nil, name: "t1.txt",
            isDirectory: false, remotePath: "/d208-t1.txt", operationType: "createFile",
            expectedBaseETag: nil, currentETag: nil)
        try metadataStore.updateMetadataPersistent(FileMetadata(
            fileId: "/d208/t1.txt", name: "t1.txt", parentId: "ROOT", isDirectory: false,
            syncStatus: .pendingUpload, localPath: payloadURL.path, remotePath: "/d208-t1.txt",
            size: 2048, localModifiedAt: Date()))

        await service.processPendingOperations()

        let forkCount = try d208ScalarInt64(svcHandle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile' AND object_id != '/d208/t1.txt';")
        try expect(forkCount == 1, "d208-T1a: exactly one forked createFile WAL row")
        let forkObjectId = try d208ScalarText(svcHandle, "SELECT object_id FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile' AND object_id != '/d208/t1.txt';")
        try expect(try d208ScalarOptText(svcHandle, "SELECT expected_base_etag FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='\(forkObjectId)';") == nil,
                   "d208-T1b: fork WAL keeps If-None-Match:* (null base ETag)")
        let forkPhaseT1 = try d208ScalarText(svcHandle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='\(forkObjectId)';")
        try expect(forkPhaseT1 == "committed" || forkPhaseT1 == "sending",
                   "d208-T1c: the fork is durably activated and recoverable after both-track activation (phase=\(forkPhaseT1))")
        try expect(try d208ScalarText(svcHandle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='/d208/t1.txt';") == "blocked"
            && (try d208ScalarText(svcHandle, "SELECT last_error_code FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='/d208/t1.txt';")) == "conflict",
                   "d208-T2a: original WAL stays blocked/conflict")
        try expect(metadataStore.getMetadata(fileId: "/d208/t1.txt")?.syncStatus == .conflict,
                   "d208-T2b: original metadata is marked conflict")
        let forkName = try d208ScalarText(svcHandle, "SELECT name FROM sync_items WHERE vault_id='\(vault)' AND object_id='\(forkObjectId)';")
        let namePattern = #"^t1 \(与远端冲突的副本 \d{4}-\d{2}-\d{2} \d{6}-[0-9A-F]{8}\)\.txt$"#
        try expect(forkName.range(of: namePattern, options: .regularExpression) != nil,
                   "d208-T3: fork name follows spec §4.2 exactly (\(forkName))")
        let origSha = try d208ScalarText(svcHandle, "SELECT sha256 FROM item_generations WHERE vault_id='\(vault)' AND object_id='/d208/t1.txt';")
        let forkSha = try d208ScalarText(svcHandle, "SELECT sha256 FROM item_generations WHERE vault_id='\(vault)' AND object_id='\(forkObjectId)';")
        try expect(!origSha.isEmpty && origSha == forkSha,
                   "d208-T4: fork generation shares the exact content-addressed bytes")
        let forkRetryAt = try d208ScalarOptText(svcHandle, "SELECT next_retry_at FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='\(forkObjectId)';")
        let forkPhaseAfterOffline = try d208ScalarText(svcHandle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='\(forkObjectId)';")
        try expect((forkPhaseAfterOffline == "committed" || forkPhaseAfterOffline == "sending")
            && forkRetryAt != nil,
                   "d208-T5: an ambiguous offline fork attempt stays recoverable with a retry/proof date (phase=\(forkPhaseAfterOffline))")
        // Lineage is exact: origin operation ↔ fork operation/object.
        let forkOperationId = try d208ScalarText(svcHandle, "SELECT operation_id FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='\(forkObjectId)';")
        try expect(try d208ScalarText(try queue.conn.getHandle(), "SELECT fork_operation_id FROM sync_create_lineage WHERE origin_object_id='/d208/t1.txt';") == forkOperationId,
                   "d208-T5b: fork operation is durably linked to its origin object")
    }

    // ── T6: two 412 rounds produce exactly one fork ──
    do {
        let vault = newVault("t6")
        let (client, tokenDB) = try makeBaiduClient(vault)
        defer { try? FileManager.default.removeItem(at: tokenDB) }
        let box = D208Box()
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.contains("method=meta") || url.contains("method=search") || url.contains("method=list") {
                return (ok, "{\"errno\":-9,\"errmsg\":\"file not found\"}".data(using: .utf8)!)
            }
            if url.contains("method=precreate") {
                return (ok, "{\"errno\":0,\"uploadid\":\"mock_up_d208t6\",\"return_type\":1,\"block_list\":[0]}".data(using: .utf8)!)
            }
            if url.contains("method=locateupload") {
                return (ok, "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!)
            }
            if url.contains("superfile2") {
                return (ok, "{\"errno\":0,\"md5\":\"mock_slice_d208t6\"}".data(using: .utf8)!)
            }
            if url.contains("method=create") {
                let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                if bodyStr.contains("isdir=0") {
                    box.lock.lock(); box.createCount += 1; box.lock.unlock()
                    let json = "{\"errno\":0,\"fs_id\":88006,\"path\":\"/apps/CloudDrive/d208-t6-tampered.txt\",\"size\":1024,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                    return (ok, json)
                }
            }
            return (ok, "{\"errno\":0}".data(using: .utf8)!)
        }
        let metadataStore = SyncMetadataStore(
            metadataURL: temporaryRoot.appendingPathComponent("t6-meta-\(UUID().uuidString).db"), vaultId: vault)
        let queue = OfflineSyncQueue(queueURL: temporaryRoot.appendingPathComponent("t6-queue-\(UUID().uuidString).db"))
        let service = SyncService(vaultId: vault, metadataStore: metadataStore,
            queue: queue,
            networkMonitor: D208StubNetwork(), automaticallyProcessesQueue: false, notifiesFileProvider: false)
        service.useSyncV2Scheduling = true
        let vaultStub = D208VaultStub(vaultId: vault)
        service.configure(storageClient: client, vfs: vaultStub)
        guard let svcDb = service.syncDatabase else {
            throw SyncCreateForkFailure(description: "d208-T6: service.syncDatabase == nil")
        }
        let svcHandle = try svcDb.getHandle()
        let payloadURL = temporaryRoot.appendingPathComponent("t6-payload-\(UUID().uuidString).bin")
        try Data(repeating: 0x66, count: 1024).write(to: payloadURL)
        _ = try service.commitGeneration(
            payloadURL: payloadURL, objectId: "/d208/t6.txt", parentId: nil, name: "t6.txt",
            isDirectory: false, remotePath: "/d208-t6.txt", operationType: "createFile",
            expectedBaseETag: nil, currentETag: nil)
        try metadataStore.updateMetadataPersistent(FileMetadata(
            fileId: "/d208/t6.txt", name: "t6.txt", parentId: "ROOT", isDirectory: false,
            syncStatus: .pendingUpload, localPath: payloadURL.path, remotePath: "/d208-t6.txt",
            size: 1024, localModifiedAt: Date()))

        await service.processPendingOperations()
        let reset = try SQLiteStatement(db: svcHandle, sql: "UPDATE sync_operations_wal SET phase='committed', next_retry_at=NULL WHERE vault_id='\(vault)';")
        guard reset.step() == SQLITE_DONE else {
            throw SyncCreateForkFailure(description: "d208-T6: WAL reset failed")
        }
        await service.processPendingOperations()
        let totalCreate = try d208ScalarInt64(svcHandle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile';")
        try expect(totalCreate == 2,
                   "d208-T6a: two 412 rounds keep exactly one fork (\(totalCreate) createFile rows, \(box.createCount) creates)")
        try expect(try d208ScalarInt64(try queue.conn.getHandle(), "SELECT COUNT(*) FROM sync_create_lineage WHERE origin_object_id='/d208/t6.txt';") == 1,
                   "d208-T6b: only one lineage row owns the origin object")
    }

    // ════════════════════════════════════════════════════════════════════════
    // T7: encrypted shape + non-conflict negative gate (direct journal-first API)
    // ════════════════════════════════════════════════════════════════════════
    do {
        let vault = newVault("t7")
        let metadataStore = SyncMetadataStore(
            metadataURL: temporaryRoot.appendingPathComponent("t7-meta-\(UUID().uuidString).db"), vaultId: vault)
        let queue = OfflineSyncQueue(queueURL: temporaryRoot.appendingPathComponent("t7-queue-\(UUID().uuidString).db"))
        let service = SyncService(vaultId: vault, metadataStore: metadataStore, queue: queue,
            networkMonitor: D208StubNetwork(), automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let svcDb = service.syncDatabase else {
            throw SyncCreateForkFailure(description: "d208-T7: service.syncDatabase == nil")
        }
        let svcHandle = try svcDb.getHandle()
        let stub = D208VaultStub(vaultId: vault)
        stub.isEncrypted = true
        service.activeVFS = stub
        let coordinator = try service.createAcceptanceCoordinator(vfs: stub)
        let payloadURL = temporaryRoot.appendingPathComponent("t7-payload-\(UUID().uuidString).bin")
        try Data(repeating: 0x77, count: 512).write(to: payloadURL)
        try metadataStore.updateMetadataPersistent(FileMetadata(
            fileId: "file_encorig", name: "secret.txt", parentId: "ROOT", isDirectory: false,
            syncStatus: .conflict, localPath: payloadURL.path, remotePath: nil,
            size: 512, localModifiedAt: Date()))
        let forkId = try service.conflictResolver.forkForAsyncCreate(
            originalOperationId: "enc-origin-op", originalObjectId: "file_encorig",
            currentObjectId: "file_encorig", originalGenerationId: "enc-origin-gen",
            payloadPath: payloadURL.path, originalTargetPath: "", payloadSize: 512,
            isEncrypted: true, coordinator: coordinator)
        try expect(forkId?.hasPrefix("pending_") == true,
                   "d208-T7a: encrypted fork object uses the pending_ prefix")
        let fid = forkId ?? ""
        let mirrorMeta = metadataStore.getMetadata(fileId: fid)
        try expect(mirrorMeta != nil && mirrorMeta?.remotePath == nil && mirrorMeta?.syncStatus == .pendingUpload,
                   "d208-T7b: encrypted fork metadata has no remote path and is pendingUpload")
        try expect(try d208ScalarText(svcHandle, "SELECT target_path FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='\(fid)';") == "",
                   "d208-T7c: encrypted fork WAL keeps the empty target-path placeholder")
        let mirrorItems = try queue.itemsForFilePersistent(fileId: fid)
        try expect(mirrorItems.contains { if case .encryptedUpload = $0.operation { return true } else { return false } },
                   "d208-T7d: the fork mirror is an encryptedUpload create")

        try metadataStore.updateMetadataPersistent(FileMetadata(
            fileId: "file_encneg", name: "neg.txt", parentId: "ROOT", isDirectory: false,
            syncStatus: .pendingUpload, localPath: payloadURL.path, remotePath: nil,
            size: 512, localModifiedAt: Date()))
        let rowsBefore = try d208ScalarInt64(svcHandle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile';")
        let skipped = try service.conflictResolver.forkForAsyncCreate(
            originalOperationId: "enc-neg-op", originalObjectId: "file_encneg",
            currentObjectId: "file_encneg", originalGenerationId: nil,
            payloadPath: payloadURL.path, originalTargetPath: "", payloadSize: 512,
            isEncrypted: true, coordinator: coordinator)
        try expect(skipped == nil, "d208-T7e: a non-conflict object is never forked")
        try expect(try d208ScalarInt64(svcHandle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile';") == rowsBefore,
                   "d208-T7f: the negative gate writes no WAL row")
    }

    // ════════════════════════════════════════════════════════════════════════
    // T8: legacy-track 412 forks a mirror the legacy track uploads
    // ════════════════════════════════════════════════════════════════════════
    do {
        let vault = newVault("t8")
        let (client, tokenDB) = try makeBaiduClient(vault)
        defer { try? FileManager.default.removeItem(at: tokenDB) }
        let box = D208Box()
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            let ok = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            if url.contains("method=meta") || url.contains("method=search") || url.contains("method=list") {
                return (ok, "{\"errno\":-9,\"errmsg\":\"file not found\"}".data(using: .utf8)!)
            }
            if url.contains("method=precreate") {
                return (ok, "{\"errno\":0,\"uploadid\":\"mock_up_d208t8\",\"return_type\":1,\"block_list\":[0]}".data(using: .utf8)!)
            }
            if url.contains("method=locateupload") {
                return (ok, "{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}".data(using: .utf8)!)
            }
            if url.contains("superfile2") {
                return (ok, "{\"errno\":0,\"md5\":\"mock_slice_d208t8\"}".data(using: .utf8)!)
            }
            if url.contains("method=create") {
                let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                if bodyStr.contains("isdir=0") {
                    var reqPath = ""
                    for part in bodyStr.components(separatedBy: "&") {
                        let kv = part.components(separatedBy: "=")
                        if kv.count == 2 && kv[0] == "path" { reqPath = kv[1].removingPercentEncoding ?? kv[1] }
                    }
                    box.lock.lock()
                    box.createCount += 1
                    let seq = box.createCount
                    box.createPaths.append(reqPath)
                    box.lock.unlock()
                    if seq == 1 {
                        let json = "{\"errno\":0,\"fs_id\":88008,\"path\":\"/apps/CloudDrive/d208-t8-tampered.txt\",\"size\":256,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                        return (ok, json)
                    }
                    let json = "{\"errno\":0,\"fs_id\":88009,\"path\":\"\(reqPath)\",\"size\":256,\"mtime\":1700000000,\"isdir\":0}".data(using: .utf8)!
                    return (ok, json)
                }
            }
            return (ok, "{\"errno\":0}".data(using: .utf8)!)
        }
        let metadataStore = SyncMetadataStore(
            metadataURL: temporaryRoot.appendingPathComponent("t8-meta-\(UUID().uuidString).db"), vaultId: vault)
        let queue = OfflineSyncQueue(queueURL: temporaryRoot.appendingPathComponent("t8-queue-\(UUID().uuidString).db"))
        let service = SyncService(vaultId: vault, metadataStore: metadataStore, queue: queue,
            networkMonitor: D208StubNetwork(), automaticallyProcessesQueue: false, notifiesFileProvider: false)
        let vaultStub = D208VaultStub(vaultId: vault)
        service.configure(storageClient: client, vfs: vaultStub)
        guard let svcDb = service.syncDatabase else {
            throw SyncCreateForkFailure(description: "d208-T8: service.syncDatabase == nil")
        }
        let svcHandle = try svcDb.getHandle()
        let payloadURL = temporaryRoot.appendingPathComponent("t8-payload-\(UUID().uuidString).bin")
        try Data(repeating: 0x38, count: 256).write(to: payloadURL)
        try metadataStore.updateMetadataPersistent(FileMetadata(
            fileId: "/d208/t8.txt", name: "t8.txt", parentId: "ROOT", isDirectory: false,
            syncStatus: .pendingUpload, localPath: payloadURL.path, remotePath: "/d208-t8.txt",
            size: 256, localModifiedAt: Date()))
        try queue.enqueuePersistent(
            .upload(fileId: "/d208/t8.txt", localPath: payloadURL.path, remotePath: "/d208-t8.txt"),
            expectedETag: nil, vaultId: vault)

        _ = await service.processQueueAsync()

        let forkCount = try d208ScalarInt64(svcHandle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile';")
        let forkPhase = try d208ScalarText(svcHandle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile';")
        // The legacy track owns the forked upload and is exactly linked to the fork's
        // created WAL row. Legacy-first completion must also retire that twin
        // (schema: legacy-first exact-link completion); leaving it committed would
        // let a later WAL drain PUT the same fork bytes again.
        try expect(forkCount == 1 && forkPhase == "succeeded",
                   "d208-T8a: legacy-track 412 registers exactly one fork WAL row completed by its exact twin (count=\(forkCount), phase=\(forkPhase))")
        try expect(metadataStore.getMetadata(fileId: "/d208/t8.txt")?.syncStatus == .conflict,
                   "d208-T8a2: the legacy track marks the original object conflict")
        box.lock.lock()
        let captured = box.createPaths
        box.lock.unlock()
        try expect(captured.count == 2 && (captured.last?.contains("与远端冲突的副本") == true),
                   "d208-T8b: the forked mirror is actually uploaded with the spec name (\(captured))")
        let forkObjectId = try d208ScalarText(svcHandle, "SELECT object_id FROM sync_operations_wal WHERE vault_id='\(vault)' AND operation_type='createFile';")
        try expect(metadataStore.getMetadata(fileId: forkObjectId)?.syncStatus == .synced,
                   "d208-T8c: the forked mirror completes through the legacy track")
    }

    // ════════════════════════════════════════════════════════════════════════
    // T12: WAL prepare failure window (journal + VFS survive, retry reuses IDs)
    // ════════════════════════════════════════════════════════════════════════
    do {
        let vault = newVault("t12")
        let metadataStore = SyncMetadataStore(
            metadataURL: temporaryRoot.appendingPathComponent("t12-meta-\(UUID().uuidString).db"), vaultId: vault)
        let queue = OfflineSyncQueue(queueURL: temporaryRoot.appendingPathComponent("t12-queue-\(UUID().uuidString).db"))
        let service = SyncService(vaultId: vault, metadataStore: metadataStore, queue: queue,
            networkMonitor: D208StubNetwork(), automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let syncDB = service.syncDatabase else {
            throw SyncCreateForkFailure(description: "d208-T12: service.syncDatabase == nil")
        }
        let handle = try syncDB.getHandle()
        let stub = D208VaultStub(vaultId: vault)
        service.activeVFS = stub
        let coordinator = try service.createAcceptanceCoordinator(vfs: stub)
        let payloadURL = temporaryRoot.appendingPathComponent("t12-payload-\(UUID().uuidString).bin")
        try Data(repeating: 0x12, count: 384).write(to: payloadURL)
        let acceptedAt = Date(timeIntervalSince1970: 1_700_000_012)
        try metadataStore.updateMetadataPersistent(FileMetadata(
            fileId: "file_t12_original", name: "recover.txt", parentId: "ROOT", isDirectory: false,
            syncStatus: .conflict, localPath: payloadURL.path, remotePath: "/recover.txt",
            size: 384, localModifiedAt: acceptedAt))

        let trigger = try SQLiteStatement(db: handle, sql: """
            CREATE TRIGGER d208_t12_fail_wal BEFORE INSERT ON sync_operations_wal
            WHEN NEW.vault_id='\(vault)' AND NEW.create_acceptance_id IS NOT NULL
            BEGIN SELECT RAISE(ABORT, 'd208 injected WAL failure'); END;
            """)
        guard trigger.step() == SQLITE_DONE else {
            throw SyncCreateForkFailure(description: "d208-T12: cannot create fault trigger")
        }
        func attempt() throws -> String? {
            try service.conflictResolver.forkForAsyncCreate(
                originalOperationId: "t12-origin-op", originalObjectId: "file_t12_original",
                currentObjectId: "file_t12_original", originalGenerationId: "t12-origin-gen",
                payloadPath: payloadURL.path, originalTargetPath: "/recover.txt",
                payloadSize: 384, acceptedModifiedAt: acceptedAt,
                isEncrypted: false, coordinator: coordinator)
        }
        var failed = false
        do { _ = try attempt() } catch { failed = true }
        try expect(failed, "d208-T12a: the injected WAL failure is visible")
        guard let pending = try queue.pendingCommitEntries().first?.createAcceptance else {
            throw SyncCreateForkFailure(description: "d208-T12: missing pending acceptance journal")
        }
        try expect(stub.registrations[pending.metadata.fileId]?.stableId == pending.stableId
            && (try d208ScalarInt64(handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)';")) == 0
            && (try queue.itemsForFilePersistent(fileId: pending.metadata.fileId)).isEmpty,
                   "d208-T12b: failure leaves one accepted VFS row, zero WAL and zero legacy mirrors")
        let drop = try SQLiteStatement(db: handle, sql: "DROP TRIGGER d208_t12_fail_wal;")
        guard drop.step() == SQLITE_DONE else {
            throw SyncCreateForkFailure(description: "d208-T12: cannot drop fault trigger")
        }
        let recoveredId = try attempt()
        try expect(recoveredId == pending.metadata.fileId,
                   "d208-T12c: retry reuses the exact accepted fork object id")
        let walOperationId = try d208ScalarText(handle,
            "SELECT operation_id FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='\(pending.metadata.fileId)';")
        let walStableId = try d208ScalarOptText(handle,
            "SELECT source_stable_id FROM sync_operations_wal WHERE operation_id='\(walOperationId)';")
        let mirrors = try queue.itemsForFilePersistent(fileId: pending.metadata.fileId)
        try expect(walStableId == pending.stableId && mirrors.count == 1
            && mirrors.first?.sourceStableId == pending.stableId
            && (try queue.legacyItemId(forWALOperation: walOperationId)) == mirrors.first?.id,
                   "d208-T12d: WAL and legacy share the accepted identity and exact link")
        let repeatedId = try attempt()
        try expect(repeatedId == pending.metadata.fileId
            && (try d208ScalarInt64(handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)';")) == 1
            && (try queue.itemsForFilePersistent(fileId: pending.metadata.fileId)).count == 1
            && stub.registrations.count == 1,
                   "d208-T12e: completed retries add no VFS/WAL/legacy rows")
    }

    // ════════════════════════════════════════════════════════════════════════
    // T13: legacy mirror failure window (WAL stays prepared until both tracks)
    // ════════════════════════════════════════════════════════════════════════
    do {
        let vault = newVault("t13")
        let metadataStore = SyncMetadataStore(
            metadataURL: temporaryRoot.appendingPathComponent("t13-meta-\(UUID().uuidString).db"), vaultId: vault)
        let queue = OfflineSyncQueue(queueURL: temporaryRoot.appendingPathComponent("t13-queue-\(UUID().uuidString).db"))
        let service = SyncService(vaultId: vault, metadataStore: metadataStore, queue: queue,
            networkMonitor: D208StubNetwork(), automaticallyProcessesQueue: false, notifiesFileProvider: false)
        guard let syncDB = service.syncDatabase else {
            throw SyncCreateForkFailure(description: "d208-T13: service.syncDatabase == nil")
        }
        let handle = try syncDB.getHandle()
        let stub = D208VaultStub(vaultId: vault)
        service.activeVFS = stub
        let coordinator = try service.createAcceptanceCoordinator(vfs: stub)
        let payloadURL = temporaryRoot.appendingPathComponent("t13-payload-\(UUID().uuidString).bin")
        try Data(repeating: 0x13, count: 320).write(to: payloadURL)
        let acceptedAt = Date(timeIntervalSince1970: 1_700_000_013)
        try metadataStore.updateMetadataPersistent(FileMetadata(
            fileId: "file_t13_original", name: "mirror.txt", parentId: "ROOT", isDirectory: false,
            syncStatus: .conflict, localPath: payloadURL.path, remotePath: "/mirror.txt",
            size: 320, localModifiedAt: acceptedAt))

        try queue.checkMigrationIfNeeded()
        let legacyHandle = try queue.conn.getHandle()
        let legacyTrigger = try SQLiteStatement(db: legacyHandle, sql: """
            CREATE TRIGGER d208_t13_fail_mirror BEFORE INSERT ON sync_queue
            WHEN NEW.create_acceptance_id IS NOT NULL
            BEGIN SELECT RAISE(ABORT, 'd208 injected mirror failure'); END;
            """)
        guard legacyTrigger.step() == SQLITE_DONE else {
            throw SyncCreateForkFailure(description: "d208-T13: cannot create legacy fault trigger")
        }
        func attempt() throws -> String? {
            try service.conflictResolver.forkForAsyncCreate(
                originalOperationId: "t13-origin-op", originalObjectId: "file_t13_original",
                currentObjectId: "file_t13_original", originalGenerationId: "t13-origin-gen",
                payloadPath: payloadURL.path, originalTargetPath: "/mirror.txt",
                payloadSize: 320, acceptedModifiedAt: acceptedAt,
                isEncrypted: false, coordinator: coordinator)
        }
        var failed = false
        do { _ = try attempt() } catch { failed = true }
        try expect(failed, "d208-T13a: the injected legacy mirror failure is visible")
        guard let pending = try queue.pendingCommitEntries().first?.createAcceptance else {
            throw SyncCreateForkFailure(description: "d208-T13: missing pending acceptance journal")
        }
        let preparedPhase = try d208ScalarText(handle, "SELECT phase FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='\(pending.metadata.fileId)';")
        try expect(preparedPhase == "prepared"
            && (try queue.itemsForFilePersistent(fileId: pending.metadata.fileId)).isEmpty,
                   "d208-T13b: WAL cannot become committed before the gated legacy mirror exists")
        let walQueue = SyncOperationsWALQueue(syncDatabase: syncDB, vaultId: vault, legacyQueue: queue)
        try expect(try walQueue.nextReadyWAL() == nil && (try queue.nextReadyItem()) == nil,
                   "d208-T13c: neither track is schedulable in the failure window")
        let drop = try SQLiteStatement(db: legacyHandle, sql: "DROP TRIGGER d208_t13_fail_mirror;")
        guard drop.step() == SQLITE_DONE else {
            throw SyncCreateForkFailure(description: "d208-T13: cannot drop legacy fault trigger")
        }
        let recoveredId = try attempt()
        let operationId = try d208ScalarText(handle, "SELECT operation_id FROM sync_operations_wal WHERE vault_id='\(vault)' AND object_id='\(pending.metadata.fileId)';")
        let mirrors = try queue.itemsForFilePersistent(fileId: pending.metadata.fileId)
        try expect(recoveredId == pending.metadata.fileId && mirrors.count == 1
            && (try queue.legacyItemId(forWALOperation: operationId)) == mirrors.first?.id
            && (try d208ScalarInt64(handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)';")) == 1,
                   "d208-T13d: retry rebuilds exactly one mirror with the real operation_id link")
        let repeatedId = try attempt()
        try expect(repeatedId == pending.metadata.fileId
            && (try queue.itemsForFilePersistent(fileId: pending.metadata.fileId)).count == 1
            && (try d208ScalarInt64(handle, "SELECT COUNT(*) FROM sync_operations_wal WHERE vault_id='\(vault)';")) == 1,
                   "d208-T13e: repeated recovery is idempotent across both tracks")
    }

    print("[SyncCreateFork] All \(checks) checks passed (journal-first)")
}
