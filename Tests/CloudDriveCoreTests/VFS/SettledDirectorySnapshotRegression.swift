// Real queue/SQLite/receipt recovery with a disposable physical storage and a
// format-aware VFS fixture. The fixture never enumerates a later remote tree to
// expand the accepted snapshot; the shared layer verifies each accepted revision using only CRUD.
import Foundation
import CryptoKit
import Darwin
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport
@testable import CloudDriveSync

private struct SettledDirectoryFailure: Error, CustomStringConvertible {
    let description: String
}

private func settledRequire(_ ok: @autoclosure () throws -> Bool, _ label: String) throws {
    guard try ok() else { throw SettledDirectoryFailure(description: label) }
}

private final class SettledDirectoryStorage: StorageClient {
    enum Fault: Equatable { case beforeCommit, afterCommit }
    struct Mutation: Equatable {
        let path: String
        let observedRevision: String?
        let directory: Bool
    }
    let root: URL
    var faults: [String: Fault] = [:]
    var mutations: [Mutation] = []
    var requiresETagForUpdate: Bool { true }
    var hasPathIndependentStrongContentRevision: Bool { true }
    var externalCleanupStageUnused: Bool { true }

    init(root: URL) throws {
        self.root = root
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    private func url(_ path: String) throws -> URL {
        let pieces = path.split(separator: "/")
        guard !pieces.isEmpty, pieces.allSatisfy({ $0 != "." && $0 != ".." }) else {
            throw SettledDirectoryFailure(description: "Invalid fixture path: " + path)
        }
        return pieces.reduce(root) { $0.appendingPathComponent(String($1)) }
    }

    func write(_ path: String, data: Data) throws {
        let destination = try url(path)
        try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: destination, options: .atomic)
    }

    func bytes(_ path: String) throws -> Data? {
        let location = try url(path)
        guard FileManager.default.fileExists(atPath: location.path) else { return nil }
        return try Data(contentsOf: location)
    }

    func resource(_ path: String) throws -> StorageResource? {
        let location = try url(path)
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: location.path, isDirectory: &isDirectory) else { return nil }
        let data = isDirectory.boolValue ? Data() : try Data(contentsOf: location)
        let tag = isDirectory.boolValue ? nil : "\"sha256-" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + "\""
        return StorageResource(path: path, displayName: location.lastPathComponent, isDirectory: isDirectory.boolValue,
                               contentLength: Int64(data.count), etag: tag)
    }

    func currentResource(path: String) async throws -> StorageResource? { try resource(path) }
    func exists(path: String) async throws -> Bool { try resource(path) != nil }
    func listDirectory(path: String) async throws -> [StorageResource] {
        guard let existing = try resource(path), existing.isDirectory else { throw StorageError.notFound }
        let children = try FileManager.default.contentsOfDirectory(atPath: url(path).path).sorted()
        return try children.compactMap { try resource(path + "/" + $0) }
    }
    func createDirectory(path: String) async throws { try FileManager.default.createDirectory(at: url(path), withIntermediateDirectories: true) }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        guard let data = try bytes(path) else { throw StorageError.notFound }
        try data.write(to: destinationURL)
        progress(1)
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        throw SettledDirectoryFailure(description: "Snapshot unexpectedly attempted upload")
    }
    func move(from sourcePath: String, to destinationPath: String) async throws {
        throw SettledDirectoryFailure(description: "Snapshot unexpectedly attempted move")
    }
    func delete(path: String) async throws {
        guard let item = try resource(path) else { throw StorageError.notFound }
        mutations.append(Mutation(path: path, observedRevision: item.etag, directory: item.isDirectory))
        let fault = faults.removeValue(forKey: path)
        if fault == .beforeCommit { throw URLError(.networkConnectionLost) }
        if item.isDirectory {
            let location = try url(path)
            let result = location.path.withCString { Darwin.rmdir($0) }
            guard result == 0 else {
                if errno == ENOTEMPTY { throw StorageError.serverError(statusCode: 409, message: "Fixture directory retains foreign members") }
                if errno == ENOENT { throw StorageError.notFound }
                throw StorageError.fileSystemError("Fixture rmdir errno=\(errno)")
            }
        } else {
            try FileManager.default.removeItem(at: url(path))
        }
        if fault == .afterCommit { throw URLError(.networkConnectionLost) }
    }

    func delete(path: String, expectedETag: String?) async throws {
        throw SettledDirectoryFailure(description: "Special provider conditional delete is not required by vault CRUD: " + path)
    }

    func removeEmptyDirectory(path: String, stagingPath: String) async throws {
        throw SettledDirectoryFailure(description: "Special provider move/cleanup is not required by new vault CRUD: " + path)
    }

    func isExternalCleanupStageClear(path: String, knownUnusedByAcceptedDriver: Bool) async throws -> Bool {
        // This native rmdir implementation never moves into the synthetic stage.
        knownUnusedByAcceptedDriver && externalCleanupStageUnused
    }

    func mutationCount(_ path: String) -> Int { mutations.filter { $0.path == path }.count }
}

private final class SettledDirectoryVault: SingleWriterDirectoryTraversalVaultAccess {
    let vaultId: String?
    let isEncrypted = true
    let storage: SettledDirectoryStorage
    private(set) var known: [String: AcceptedDirectoryDeleteEntry] = [:]
    private(set) var hidden: [String: String] = [:]
    private(set) var retired = Set<String>()
    private var retiredTokens: [String: String] = [:]
    private(set) var proofs: [String: AcceptedDirectoryPhysicalDeleteProof] = [:]
    var allowedSnapshots: [String: AcceptedDirectoryDeleteSnapshot] = [:]
    var useFPStableIDs = false
    var releasedRestorations = Set<String>()

    init(vaultId: String, storage: SettledDirectoryStorage) {
        self.vaultId = vaultId; self.storage = storage
    }

    private func content(_ label: String) -> Data { Data(("fixture-owned-" + label + "-\(UUID().uuidString)").utf8) }

    func installTree(_ label: String) throws -> AcceptedDirectoryDeleteSnapshot {
        let rootEntry = "/vault/d/AA/\(label).c9r"
        let rootContent = "/vault/d/RR/\(label)-content"
        let childEntry = rootContent + "/child.c9r"
        let childContent = "/vault/d/CC/\(label)-child-content"
        let rootFilePath = rootContent + "/file.c9r"
        let childFilePath = childContent + "/nested.c9r"
        try storage.write(rootEntry + "/dir.c9r", data: content(label + "-root-pointer"))
        try storage.write(rootContent + "/dirid.c9r", data: content(label + "-root-directory-id"))
        try storage.write(childEntry + "/dir.c9r", data: content(label + "-child-pointer"))
        try storage.write(childContent + "/dirid.c9r", data: content(label + "-child-directory-id"))
        try storage.write(rootFilePath, data: content(label + "-file"))
        try storage.write(childFilePath, data: content(label + "-nested"))

        func entry(_ id: String, _ parent: String, _ name: String, _ path: String, contentDirectory: String? = nil) throws -> AcceptedDirectoryDeleteEntry {
            let resource = try storage.resource(path)
            return AcceptedDirectoryDeleteEntry(objectId: id, stableId: useFPStableIDs ? "fp_" + UUID().uuidString : "stable-" + id, parentId: parent, name: name,
                                                isDirectory: contentDirectory != nil, entryPath: path,
                                                contentDirectoryPath: contentDirectory, acceptedETag: resource?.etag)
        }
        let root = try entry(label + "-root", "ROOT", label, rootEntry, contentDirectory: rootContent)
        let file = try entry(label + "-file", root.objectId, "file", rootFilePath)
        let child = try entry(label + "-child", root.objectId, "child", childEntry, contentDirectory: childContent)
        let nested = try entry(label + "-nested", child.objectId, "nested", childFilePath)
        let snapshot = AcceptedDirectoryDeleteSnapshot(vaultId: vaultId!, root: root, children: [file, child, nested], snapshotComplete: true)

        func member(_ path: String, _ role: String) throws -> AcceptedDirectoryPhysicalDeleteAction {
            guard let tag = try storage.resource(path)?.etag else { throw StorageError.invalidOperation }
            return AcceptedDirectoryPhysicalDeleteAction(kind: .member, path: path, etag: tag, role: role)
        }
        func empty(_ path: String, _ role: String) -> AcceptedDirectoryPhysicalDeleteAction {
            AcceptedDirectoryPhysicalDeleteAction(kind: .emptyCollection, path: path,
                                                   stagePath: "/vault/.clouddrive-transactions/fixture-unused-stages/" + UUID().uuidString,
                                                   externalStageUnused: true, role: role)
        }
        for e in snapshot.entries {
            known[e.objectId] = e
            let actions: [AcceptedDirectoryPhysicalDeleteAction]
            if let directory = e.contentDirectoryPath {
                actions = [try member(directory + "/dirid.c9r", "directoryId"),
                           empty(directory, "contentDirectory"),
                           try member(e.entryPath + "/dir.c9r", "directoryPointer"),
                           empty(e.entryPath, "entryWrapper")]
            } else {
                actions = [try member(e.entryPath, "contents")]
            }
            proofs[e.objectId] = AcceptedDirectoryPhysicalDeleteProof(objectId: e.objectId, stableId: e.stableId, actions: actions)
        }
        allowedSnapshots[root.objectId] = snapshot
        return snapshot
    }

    func validateSettledDirectoryDeleteSnapshot(_ snapshot: AcceptedDirectoryDeleteSnapshot) throws {
        try settledRequire(allowedSnapshots[snapshot.root.objectId] == snapshot, "VFS complete settled snapshot does not match exact pre-admission tree")
        try settledRequire(snapshot.entries.allSatisfy { hidden[$0.objectId] == nil && !retired.contains($0.objectId) }, "Snapshot ownership not settled")
    }
    func hideAcceptedDirectoryDeletion(snapshot: AcceptedDirectoryDeleteSnapshot, acceptanceToken: String) throws {
        try settledRequire(allowedSnapshots[snapshot.root.objectId] == snapshot && !acceptanceToken.isEmpty, "Hide snapshot mismatch")
        for entry in snapshot.entries {
            try settledRequire(hidden[entry.objectId] == nil || hidden[entry.objectId] == acceptanceToken, "A second token claimed an existing owner")
            hidden[entry.objectId] = acceptanceToken
        }
    }
    func validateHiddenDirectoryDeletion(snapshot: AcceptedDirectoryDeleteSnapshot, acceptanceToken: String) throws {
        try settledRequire(allowedSnapshots[snapshot.root.objectId] == snapshot
            && snapshot.entries.allSatisfy { hidden[$0.objectId] == acceptanceToken || retiredTokens[$0.objectId] == acceptanceToken }, "Hidden snapshot/identity mismatch")
    }
    func retireAcceptedDirectoryDeletion(snapshot: AcceptedDirectoryDeleteSnapshot, acceptanceToken: String) throws {
        try validateHiddenDirectoryDeletion(snapshot: snapshot, acceptanceToken: acceptanceToken)
        for entry in snapshot.entries { retired.insert(entry.objectId); retiredTokens[entry.objectId] = acceptanceToken; hidden.removeValue(forKey: entry.objectId) }
    }
    func prepareAcceptedDirectoryPhysicalDeleteProof(entry: AcceptedDirectoryDeleteEntry, operationId: String) async throws -> AcceptedDirectoryPhysicalDeleteProof {
        guard known[entry.objectId] == entry, let proof = proofs[entry.objectId], !operationId.isEmpty else {
            throw StorageError.invalidOperation
        }
        // Frozen member revisions captured by this fixture; in particular do not
        // accept a changed remote tag or incorporate an unknown later member.
        return proof
    }
    func prepareSingleWriterDeleteFrame(node: SingleWriterDeleteNode, allowedLegacyParents: Set<String>, requireBackup: Bool) async throws -> SingleWriterDeleteFrame {
        guard let e = known.values.first(where: { $0.entryPath == node.entryPath }),
              let proof = proofs[e.objectId], e.name == node.name, e.parentId == node.parentId else { throw StorageError.invalidOperation }
        let children = known.values.filter { $0.parentId == e.objectId }.map { SingleWriterDeleteNode(name: $0.name, parentId: $0.parentId, entryPath: $0.entryPath, directoryId: $0.isDirectory ? $0.objectId : nil) }
        var actions = [SingleWriterDeleteAction]()
        for a in proof.actions {
            guard let r = try await storage.currentResource(path: a.path) else { throw SingleWriterDeletionFailure.structureError }
            actions.append(.init(path: a.path, isDirectory: r.isDirectory, observedRevision: r.etag))
        }
        return .init(node: node, children: children, actions: actions)
    }
    func releaseRestoredDirectoryDeletion(snapshot: AcceptedDirectoryDeleteSnapshot, acceptanceToken: String) throws {
        guard snapshot.entries.allSatisfy({ retired.contains($0.objectId) && retiredTokens[$0.objectId] == acceptanceToken }) else { throw StorageError.invalidOperation }
        releasedRestorations.insert(acceptanceToken)
    }
    func resolveItemIdentifier(_ id: String) throws -> String {
        guard let entry = known.values.first(where: { $0.stableId == id }) else { throw StorageError.notFound }
        return entry.objectId
    }
    func uploadSourceStableIdentifier(for id: String) throws -> String? { known[id]?.stableId }
    func recoveryUploadTarget(name: String, parentId: String) throws -> String? {
        known.values.first(where: { $0.name == name && $0.parentId == parentId })?.entryPath
    }
    func encryptedDirectoryContentPath(directoryId: String) throws -> String? { known[directoryId]?.contentDirectoryPath }
    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem { throw StorageError.invalidOperation }
    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws { throw SettledDirectoryFailure(description: "Unsafe legacy recursive delete used") }
    func deleteRemoteItem(remotePath: String, directoryId: String?, expectedETag: String?) async throws { throw SettledDirectoryFailure(description: "Unsafe legacy directory deletion used") }
    func deleteFromLocalDatabaseOnly(itemId: String) {}
    func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws { throw StorageError.invalidOperation }
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem { throw StorageError.invalidOperation }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws { throw StorageError.invalidOperation }
}

private func runAbortedDirectoryCreateAuthorityRegression() throws {
    let folder=FileManager.default.temporaryDirectory.appendingPathComponent("aborted-directory-authority-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    defer {try? FileManager.default.removeItem(at:folder)}
    let vaultId="aborted-authority-"+UUID().uuidString
    defer {try? FileManager.default.removeItem(at:CloudDrivePaths.vaultDirectory(for:vaultId))}
    let service=SyncService(vaultId:vaultId,metadataStore:SyncMetadataStore(metadataURL:folder.appendingPathComponent("metadata.db"),vaultId:vaultId),queue:OfflineSyncQueue(queueURL:folder.appendingPathComponent("queue.db")),automaticallyProcessesQueue:false,notifiesFileProvider:false)
    guard let db=service.syncDatabase else {throw SettledDirectoryFailure(description:"Missing isolated sync database")}
    let root=AcceptedDirectoryDeleteEntry(objectId:"root-id",stableId:"root-stable",parentId:"ROOT",name:"root",isDirectory:true,entryPath:"/d/root.c9r",contentDirectoryPath:"/d/root-content",acceptedETag:nil)
    let leaf=AcceptedDirectoryDeleteEntry(objectId:"leaf-id",stableId:"leaf-stable",parentId:root.objectId,name:"leaf",isDirectory:false,entryPath:"/d/root-content/leaf.c9r",contentDirectoryPath:nil,acceptedETag:nil,predecessorOperationId:"create-op")
    let queued=try service.queue.enqueuePersistent(.encryptedUpload(fileId:leaf.objectId,fileName:leaf.name,parentId:leaf.parentId,localPath:folder.appendingPathComponent("payload").path,vaultId:vaultId),vaultId:vaultId,sourceStableId:leaf.stableId)
    let h=try db.getHandle()
    let authority=try SQLiteStatement(db:h,sql:"INSERT INTO sync_namespace_acceptances(sequence,vault_id,operation_id,object_id,source_stable_id,accepted_parent_id,operation_type,accepted_target_path,current_target_path,state,attempted,legacy_item_id) VALUES(1,?,?,?,?,?,'createFile',?,?,'cancelled',1,?);")
    for (idx,value) in [vaultId,"create-op",leaf.objectId,leaf.stableId,leaf.parentId,leaf.entryPath,leaf.entryPath,queued.id].enumerated(){authority.bindText(value,at:Int32(idx+1))}
    try settledRequire(authority.step()==SQLiteStatement.doneCode,"Install exact cancelled attempted authority")
    let predecessor=DirectoryDeletePredecessor(operationId:"create-op",generationId:"gen",sequence:1,objectId:leaf.objectId,stableId:leaf.stableId,targetPath:leaf.entryPath,kind:"createFile")
    let intent=SyncDirectoryDeleteAcceptance(acceptanceId:"delete-token",operationId:"delete-op",generationId:"delete-gen",legacyItemId:"delete-legacy",snapshot:AcceptedDirectoryDeleteSnapshot(vaultId:vaultId,root:root,children:[leaf],snapshotComplete:true),physicalProofs:[],deferredPredecessors:[predecessor],moveDeltas:nil,createdAt:Date(),deferAllPhysicalProof:true)
    func rejected() -> Bool { do { _=try service.resolveDirectoryFinalSnapshot(intent);return false } catch {return true} }
    try settledRequire(rejected(),"Attempted cancellation without durable exact observation must not unblock deletion")
    let observed=AbortedUploadObservation(etag:"\"partial-revision\"",ciphertextSize:1081344)
    let payload=String(decoding:try JSONEncoder().encode(observed),as:UTF8.self)
    let prior="\"original-base\""
    try settledRequire(SyncService.validInterruptedUploadDeletionObservation(base:prior,observation:observed),"Fresh authenticated partial observation is valid even if stale remote listing differs")
    let baseObservation=AbortedUploadObservation(etag:prior,ciphertextSize:1081344,retainedBaseRevision:true)
    try settledRequire(SyncService.validInterruptedUploadDeletionObservation(base:prior,observation:baseObservation),"Original confirmed base can be deleted when retained")
    try settledRequire(!SyncService.validInterruptedUploadDeletionObservation(base:prior,observation:AbortedUploadObservation(etag:"\"unrelated\"",ciphertextSize:1081344,retainedBaseRevision:true)),"A fresh unverified different revision must not be called the retained base")
    try settledRequire(SyncService.validInterruptedUploadDeletionObservation(base:prior,observation:AbortedUploadObservation(etag:nil,ciphertextSize:nil)),"Fresh canonical absence is valid independent of stale cache")
    let proof=try SQLiteStatement(db:h,sql:"INSERT INTO sync_interrupted_upload_deletions(operation_id,legacy_item_id,deletion_operation_id,vault_id,object_id,stable_id,generation_id,target_path,acceptance_token,proof_json) VALUES(?,?,?,?,?,?,?,?,?,?);")
    for (idx,value) in ["create-op",queued.id,"other-root",vaultId,leaf.objectId,leaf.stableId,"gen",leaf.entryPath,"delete-token",payload].enumerated(){proof.bindText(value,at:Int32(idx+1))}
    try settledRequire(proof.step()==SQLiteStatement.doneCode,"Store observation bound to wrong root")
    try settledRequire(rejected(),"Unrelated root cannot borrow interrupted create proof")
    try db.execute(sql:"UPDATE sync_interrupted_upload_deletions SET deletion_operation_id='delete-op';")
    try settledRequire(rejected(),"Crash after WAL cancellation and before mirror removal must not yet enable physical deletion")
    try service.queue.removeItemsPersistent(ids:[queued.id])
    let (resolved,_)=try service.resolveDirectoryFinalSnapshot(intent)
    let partial=resolved.entries.first(where:{$0.objectId==leaf.objectId})
    try settledRequire(partial?.acceptedETag==observed.etag && partial?.localOnly==false && partial?.predecessorOperationId==nil,"Partial revision must enter normal recursive deletion without hallucinated upload success")
    let absence=try SQLiteStatement(db:h,sql:"UPDATE sync_interrupted_upload_deletions SET proof_json=?;")
    absence.bindText(String(decoding:try JSONEncoder().encode(AbortedUploadObservation(etag:nil,ciphertextSize:nil)),as:UTF8.self),at:1)
    try settledRequire(absence.step()==SQLiteStatement.doneCode,"Store exact absent observation")
    let (absent,_)=try service.resolveDirectoryFinalSnapshot(intent)
    let missing=absent.entries.first(where:{$0.objectId==leaf.objectId})
    try settledRequire(missing?.localOnly==true && missing?.acceptedETag==nil,"Absent create can resolve with canonical absence, never new PUT")
    // Same cancelled predecessor must be explicitly bound to an independent
    // accepted FILE delete before its proof can authorize that deletion.
    let direct=SyncFileDeleteAcceptance(acceptanceId:"file-delete-token",vaultId:vaultId,objectId:leaf.objectId,stableId:leaf.stableId,parentId:leaf.parentId,name:leaf.name,targetPath:leaf.entryPath,baseETag:nil,predecessorOperationId:"create-op",operationId:"file-delete",generationId:"file-delete-gen",legacyItemId:"file-delete-mirror",createdAt:Date())
    try settledRequire(try service.interruptedUploadObservationForFileDelete(direct)==nil,"File delete cannot borrow directory-scoped evidence")
    let directProof=try SQLiteStatement(db:h,sql:"UPDATE sync_interrupted_upload_deletions SET deletion_kind='file',deletion_operation_id='file-delete',acceptance_token='file-delete-token',proof_json=?;")
    directProof.bindText(payload,at:1);try settledRequire(directProof.step()==SQLiteStatement.doneCode,"Set exact file delete scope")
    try settledRequire(try service.exactAcceptedDeletionRevision(direct)==observed.etag,"Single-file deletion receives actual interrupted revision")
    try settledRequire(rejected(),"Directory hierarchy cannot consume file-scoped evidence")
    let directAbsent=try SQLiteStatement(db:h,sql:"UPDATE sync_interrupted_upload_deletions SET proof_json=?;")
    directAbsent.bindText(String(decoding:try JSONEncoder().encode(AbortedUploadObservation(etag:nil,ciphertextSize:nil)),as:UTF8.self),at:1)
    try settledRequire(directAbsent.step()==SQLiteStatement.doneCode,"Set precise absent file observation")
    try settledRequire(try service.interruptedUploadObservationForFileDelete(direct)?.etag==nil,"Absent file observation retained")
    var requiredAbsence=false;do{_ = try service.exactAcceptedDeletionRevision(direct)}catch{requiredAbsence=true}
    try settledRequire(requiredAbsence,"Absent interrupted upload cannot fabricate a deletion validator")
    print("ABORTED CREATE AUTHORITY PASS: exact directory and file scopes, mirror crash boundary, partial revision and absence")
}

func runSettledDirectorySnapshotRegression() async throws {
    try settledRequire(FileSlotTimelineFeature.isEnabled, "Settled directory regression requires CLOUDDRIVE_TEST_FILE_SLOT_TIMELINE=1")
    try runAbortedDirectoryCreateAuthorityRegression()
    let work = FileManager.default.temporaryDirectory.appendingPathComponent("accepted-directory-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: work, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: work) }

    for scenario in ["normal", "member-committed-response-lost", "member-unknown", "collection-committed-response-lost",
                     "foreign-member", "changed-child", "independent-branches", "invalid-plan"] {
        let folder = work.appendingPathComponent(scenario)
        let vaultId = "settled-directory-" + UUID().uuidString
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let backend = try SettledDirectoryStorage(root: folder.appendingPathComponent("physical"))
        let vault = SettledDirectoryVault(vaultId: vaultId, storage: backend)
        let snapshot = try vault.installTree("root")
        let all = scenario == "independent-branches" ? [snapshot, try vault.installTree("independent")] : [snapshot]
        let nested = snapshot.children.first(where: { $0.name == "nested" })!
        let rootContent = snapshot.root.contentDirectoryPath!
        let file = snapshot.children.first(where: { $0.name == "file" })!

        func service() -> SyncService {
            let s = SyncService(vaultId: vaultId,
                                metadataStore: SyncMetadataStore(metadataURL: folder.appendingPathComponent("metadata.db"), vaultId: vaultId),
                                queue: OfflineSyncQueue(queueURL: folder.appendingPathComponent("queue.db")),
                                automaticallyProcessesQueue: false, notifiesFileProvider: false)
            s.configure(storageClient: backend, vfs: vault)
            return s
        }
        let s = service()
        let manager = SyncManager(service: s)
        for tree in all {
            for entry in tree.entries {
                try s.metadataStore.updateMetadataPersistent(FileMetadata(fileId: entry.objectId, name: entry.name,
                    parentId: entry.parentId, isDirectory: entry.isDirectory, syncStatus: .synced,
                    remotePath: entry.entryPath, etag: entry.acceptedETag, remoteETag: entry.acceptedETag))
            }
        }

        if scenario == "invalid-plan" {
            let badParent = AcceptedDirectoryDeleteEntry(objectId: nested.objectId, stableId: nested.stableId, parentId: "outside",
                name: nested.name, isDirectory: false, entryPath: nested.entryPath, contentDirectoryPath: nil, acceptedETag: nested.acceptedETag)
            let invalid = [
                AcceptedDirectoryDeleteSnapshot(vaultId: vaultId, root: snapshot.root, children: snapshot.children, snapshotComplete: false),
                AcceptedDirectoryDeleteSnapshot(vaultId: vaultId, root: snapshot.root, children: snapshot.children + [nested], snapshotComplete: true),
                AcceptedDirectoryDeleteSnapshot(vaultId: vaultId, root: snapshot.root, children: snapshot.children.filter { $0.objectId != nested.objectId } + [badParent], snapshotComplete: true),
                AcceptedDirectoryDeleteSnapshot(vaultId: vaultId, root: snapshot.root, children: snapshot.children.filter { $0.objectId != nested.objectId }, snapshotComplete: true),
            ]
            for candidate in invalid {
                var rejected = false
                do { _ = try await manager.acceptDirectoryDeletion(snapshot: candidate) } catch { rejected = true }
                try settledRequire(rejected, "Invalid snapshot admitted")
            }
            try settledRequire(try s.queue.allItemsPersistent().isEmpty && vault.hidden.isEmpty && backend.mutations.isEmpty,
                               "Malformed/partial snapshot created queue or mutated storage")
            print("DIRECTORY SNAPSHOT PASS invalid-plan incomplete duplicate wrong-parent omitted accepted entry fail closed")
            continue
        }

        let token = try await manager.acceptDirectoryDeletion(snapshot: snapshot)
        try settledRequire(!token.isEmpty && vault.hidden.count == snapshot.entries.count && backend.mutations.isEmpty,
                           "Local exact-owner hide must precede all remote requests")
        let duplicateToken = try await manager.acceptDirectoryDeletion(snapshot: snapshot)
        try settledRequire(try duplicateToken == token && s.queue.allItemsPersistent().count == 1,
                           "Repeated acceptance changed immutable token or duplicated queue")
        for entry in snapshot.entries {
            try settledRequire(try s.metadataStore.getMetadataPersistent(fileId: entry.objectId)?.syncStatus == .pendingDelete,
                               "Accepted metadata not marked per exact owner: " + entry.objectId)
        }
        if let independent = all.dropFirst().first {
            _ = try await manager.acceptDirectoryDeletion(snapshot: independent)
        }

        func storedPlan(_ service: SyncService) throws -> SyncDirectoryDeleteAcceptance {
            guard let db = service.syncDatabase else { throw StorageError.notConfigured }
            let query = try SQLiteStatement(db: db.getHandle(), sql: "SELECT intent_json FROM sync_directory_delete_plans WHERE vault_id=? AND root_stable_id=?;")
            query.bindText(vaultId, at: 1); query.bindText(snapshot.root.stableId, at: 2)
            try settledRequire(query.step() == SQLiteStatement.rowCode, "Accepted directory snapshot missing durable intent")
            let value = try JSONDecoder().decode(SyncDirectoryDeleteAcceptance.self, from: Data(query.columnText(at: 0).utf8))
            try settledRequire(query.step() == SQLiteStatement.doneCode, "More than one durable plan for exact root")
            return value
        }
        let plan = try storedPlan(s)
        try settledRequire(plan.snapshot == snapshot && plan.acceptanceId == token,
                           "Durable plan altered accepted stable identities or child membership")
        guard let planDB = s.syncDatabase else { throw StorageError.notConfigured }
        // Inspect retry policy on the exact isolated intent without executing an
        // artificial mode. Restore its original proof plan within the same DB
        // transaction before the real compatibility regression proceeds.
        let uncertain = StorageError.indeterminateMutation("Delete outcome unverified; absence proof required")
        try settledRequire(s.deletionProofDelay(for: uncertain, operationId: plan.operationId) == 300,
                           "Compatibility proof keeps conservative cooldown")
        try planDB.withTransaction {
            func update(_ plan: SyncDirectoryDeleteAcceptance) throws {
                let q = try SQLiteStatement(db: planDB.getHandle(), sql: "UPDATE sync_directory_delete_plans SET intent_json=? WHERE operation_id=?;")
                q.bindText(String(decoding: try JSONEncoder().encode(plan), as: UTF8.self), at: 1); q.bindText(plan.operationId, at: 2)
                try settledRequire(q.step() == SQLiteStatement.doneCode, "Update isolated test plan")
            }
            var typed = plan; typed.singleWriterTraversal = true
            try update(typed)
            try settledRequire(s.deletionProofDelay(for: uncertain, operationId: plan.operationId) == 8
                && s.deletionProofDelay(for: uncertain, operationId: plan.legacyItemId) == 8
                && s.deletionProofDelay(for: uncertain, operationId: "unrelated") == 300
                && s.deletionProofDelay(for: SingleWriterDeletionFailure.structureError, operationId: plan.operationId) == 300,
                "Only exact incremental traversal transport proof gets short retry; structure and unknown stay conservative")
            try update(plan)
        }
        let persisted = try SQLiteStatement(db: planDB.getHandle(),
            sql: "SELECT object_id,proof_json FROM sync_directory_delete_entries WHERE operation_id=?;")
        persisted.bindText(plan.operationId, at: 1)
        var savedProofs = [String: AcceptedDirectoryPhysicalDeleteProof]()
        while true {
            let code = persisted.step()
            if code == SQLiteStatement.doneCode { break }
            try settledRequire(code == SQLiteStatement.rowCode, "Cannot inspect pre-dispatch directory proof")
            guard let json = persisted.columnOptionalText(at: 1) else { throw SettledDirectoryFailure(description: "Missing pre-dispatch physical proof") }
            let proof = try JSONDecoder().decode(AcceptedDirectoryPhysicalDeleteProof.self, from: Data(json.utf8))
            savedProofs[persisted.columnText(at: 0)] = proof
        }
        try settledRequire(savedProofs.count == snapshot.entries.count
            && snapshot.entries.allSatisfy { savedProofs[$0.objectId] == vault.proofs[$0.objectId] },
            "Physical proof changed or was not durable before first network mutation")
        let actionCount = try SQLiteStatement(db: planDB.getHandle(),
            sql: "SELECT COUNT(*) FROM sync_directory_delete_actions WHERE operation_id=? AND phase='planned';")
        actionCount.bindText(plan.operationId, at: 1)
        try settledRequire(actionCount.step() == SQLiteStatement.rowCode
            && actionCount.columnInt64(at: 0) == Int64(savedProofs.values.reduce(0) { $0 + $1.actions.count }),
            "Missing accepted action journal before first mutation")
        let originalBackup = try backend.bytes(rootContent + "/dirid.c9r")

        let externalPath = rootContent + "/new-external.c9r"
        let externalBytes = Data("foreign member written after local acceptance".utf8)
        let changedBytes = Data("file remotely changed after accepted snapshot".utf8)
        switch scenario {
        case "member-committed-response-lost": backend.faults[nested.entryPath] = .afterCommit
        case "member-unknown", "independent-branches": backend.faults[nested.entryPath] = .beforeCommit
        case "collection-committed-response-lost": backend.faults[rootContent] = .afterCommit
        case "foreign-member": try backend.write(externalPath, data: externalBytes)
        case "changed-child": try backend.write(file.entryPath, data: changedBytes)
        default: break
        }

        _ = await s.processQueueAsync()
        if scenario == "member-committed-response-lost" || scenario == "member-unknown" || scenario == "independent-branches" {
            try settledRequire(backend.mutationCount(nested.entryPath) == 1, "Interrupted member was not attempted exactly once")
        }
        if scenario == "collection-committed-response-lost" {
            try settledRequire(backend.mutationCount(rootContent) == 1 && (try backend.resource(rootContent)) == nil, "Interrupted rmdir did not commit exactly once")
        }

        // Close/reopen queue+metadata workers from the SAME durable disk paths
        // and explicit synthetic backend. Only reset retry scheduling clock;
        // never mutate immutable proof rows or remove task failure states.
        let reopened = service()
        let reset = try SQLiteStatement(db: reopened.queue.conn.getHandle(), sql: "UPDATE sync_queue SET next_attempt_at=NULL;")
        try settledRequire(reset.step() == SQLiteStatement.doneCode, "Cannot advance retry clock")
        _ = await reopened.processQueueAsync()
        let recoveredPlan = try storedPlan(reopened)
        try settledRequire(recoveredPlan == plan, "Reopened receipt changed immutable plan")

        func actionPhase(_ path: String) throws -> String? {
            guard let db = reopened.syncDatabase else { throw StorageError.notConfigured }
            let query = try SQLiteStatement(db: db.getHandle(), sql: "SELECT action_json,phase FROM sync_directory_delete_actions WHERE operation_id=?;")
            query.bindText(plan.operationId, at: 1)
            var match: String?
            while true {
                let code = query.step()
                if code == SQLiteStatement.doneCode { break }
                try settledRequire(code == SQLiteStatement.rowCode, "Cannot inspect durable physical phases")
                let action = try JSONDecoder().decode(AcceptedDirectoryPhysicalDeleteAction.self, from: Data(query.columnText(at: 0).utf8))
                if action.path == path {
                    try settledRequire(match == nil, "Duplicate durable action for exact physical path")
                    match = query.columnText(at: 1)
                }
            }
            return match
        }

        let complete = scenario == "normal" || scenario == "member-committed-response-lost" || scenario == "collection-committed-response-lost"
        if complete {
            try settledRequire(try reopened.queue.allItemsPersistent().isEmpty, "Confirmed directory snapshot did not retire its queue")
            for entry in snapshot.entries {
                try settledRequire(try backend.resource(entry.entryPath) == nil && vault.retired.contains(entry.objectId),
                                   "Accepted object remains despite proven complete snapshot: " + entry.objectId)
                try settledRequire(try reopened.metadataStore.getMetadataPersistent(fileId: entry.objectId) == nil,
                                   "Exact completed metadata still visible")
                if let path = entry.contentDirectoryPath {
                    try settledRequire(try backend.resource(path) == nil, "Accepted content directory remains: " + path)
                }
            }
            let expected = snapshot.entries.flatMap { vault.proofs[$0.objectId]!.actions.map(\.path) }
            try settledRequire(Set(expected) == Set(backend.mutations.map(\.path))
                && expected.allSatisfy { backend.mutationCount($0) == 1 }, "Confirmed physical action replayed or missing")
            for path in expected {
                try settledRequire(try actionPhase(path) == "confirmed", "Durable confirmed action missing after reopen: " + path)
            }
            let paths = backend.mutations.map(\.path)
            try settledRequire(paths.firstIndex(of: nested.entryPath)! < paths.firstIndex(of: snapshot.root.entryPath)!,
                               "Root retired before nested child")
            let count = backend.mutations.count
            let afterReceipt = service()
            _ = await afterReceipt.processQueueAsync()
            try settledRequire(backend.mutations.count == count, "Reopening confirmed receipt replayed remote actions")
        } else {
            try settledRequire(!vault.retired.contains(snapshot.root.objectId) && (try reopened.queue.allItemsPersistent().count) >= 1,
                               "Unproven branch was retired")
        }
        if scenario == "member-unknown" || scenario == "independent-branches" {
            try settledRequire(backend.mutationCount(nested.entryPath) == 1 && (try backend.resource(nested.entryPath)) != nil,
                               "Unknown attempted member was blindly replayed")
            try settledRequire(try actionPhase(nested.entryPath) == "attempted", "Unknown attempted evidence lost on reopen")
        }
        if scenario == "foreign-member" {
            try settledRequire(try backend.bytes(externalPath) == externalBytes && backend.mutationCount(externalPath) == 0,
                               "Foreign post-admission member was deleted")
            try settledRequire(originalBackup != nil && (try backend.bytes(rootContent + "/dirid.c9r")) == originalBackup
                && backend.mutationCount(rootContent + "/dirid.c9r") == 0,
                "Foreign content lost its accepted directory ID backup")
        }
        if scenario == "changed-child" {
            try settledRequire(try backend.bytes(file.entryPath) == changedBytes,
                               "New remote revision of accepted old child was deleted")
            try settledRequire(backend.mutationCount(file.entryPath) == 0,
                               "Changed child must be refused before basic DELETE")
        }
        if let independent = all.dropFirst().first {
            try settledRequire(independent.entries.allSatisfy { vault.retired.contains($0.objectId) },
                               "Unknown first branch blocked independent accepted tree")
            for entry in independent.entries {
                try settledRequire(try backend.resource(entry.entryPath) == nil, "Independent branch still exists")
            }
        }
        print("DIRECTORY SNAPSHOT PASS \(scenario) physicalActions=\(backend.mutations.count)")
    }
}


func runUndispatchedDirectoryConflictRestoreRegression() async throws {
    let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("directory-conflict-restore-"+UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: tmp) }
    for scenario in ["changed", "partial", "malformed", "unchanged"] {
        let folder = tmp.appendingPathComponent(scenario)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let vaultId = "directory-conflict-"+UUID().uuidString
        defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: vaultId)) }
        let storage = try SettledDirectoryStorage(root: folder.appendingPathComponent("physical"))
        let vault = SettledDirectoryVault(vaultId: vaultId, storage: storage)
        vault.useFPStableIDs = true
        let snapshot = try vault.installTree("root")
        let s = SyncService(vaultId: vaultId, metadataStore: SyncMetadataStore(metadataURL: folder.appendingPathComponent("metadata.db"), vaultId: vaultId),
            queue: OfflineSyncQueue(queueURL: folder.appendingPathComponent("queue.db")), automaticallyProcessesQueue: false, notifiesFileProvider: false)
        s.configure(storageClient: storage, vfs: vault)
        for entry in snapshot.entries { try s.metadataStore.updateMetadataPersistent(FileMetadata(fileId: entry.objectId, name: entry.name, parentId: entry.parentId,
            isDirectory: entry.isDirectory, syncStatus: .synced, remotePath: entry.entryPath, etag: entry.acceptedETag, remoteETag: entry.acceptedETag)) }
        _ = try await SyncManager(service: s).acceptDirectoryDeletion(snapshot: snapshot)
        guard let item = try s.queue.allItemsPersistent().first, let intent = try s.acceptedDirectoryDeletion(item: item), let db = s.syncDatabase else { throw StorageError.invalidOperation }
        let leaf = snapshot.children.first(where: { !$0.isDirectory })!
        if scenario != "unchanged" { try storage.write(leaf.entryPath, data: Data("new-version".utf8)) }
        if scenario == "malformed" { try await storage.delete(path: snapshot.root.entryPath+"/dir.c9r") }
        if scenario == "partial" {
            let q = try SQLiteStatement(db: db.getHandle(), sql: "UPDATE sync_directory_delete_actions SET phase='attempted' WHERE operation_id=? AND object_id=?;")
            q.bindText(intent.operationId, at: 1); q.bindText(leaf.objectId, at: 2)
            try settledRequire(q.step() == SQLiteStatement.doneCode, "Inject exact isolated prior attempted action evidence")
        }
        let before = storage.mutations.count
        let error = StorageError.indeterminateMutation("Directory physical member strong revision differs from accepted version")
        var restored = false
        do { restored = try await s.recoverUndispatchedDirectoryRevisionConflict(item, error: error) }
        catch { if scenario == "changed" { throw error } }
        try settledRequire(restored == (scenario == "changed") && storage.mutations.count == before, "Restore must preserve all current ciphertext and reject partial/malformed/unchanged trees")
        if restored {
            let receipt = try s.providerDeletionReceipt(stableId: snapshot.root.stableId, operationId: intent.operationId)
            try settledRequire(receipt?.state == "cancelled" && receipt?.errorCode == "delete-conflict-restored"
                && vault.releasedRestorations.contains(intent.acceptanceId) && vault.retired.count == snapshot.entries.count
                && (try s.queue.allItemsPersistent()).isEmpty, "Old directory receipt must be cancelled, not successful, before release")
        } else {
            try settledRequire(vault.releasedRestorations.isEmpty && !vault.hidden.isEmpty, "Unsafe directory restoration must retain paused hidden intent")
        }
    }
    print("DIRECTORY CONFLICT RESTORE PASS unchanged, changed, malformed and already-attempted trees")
}
