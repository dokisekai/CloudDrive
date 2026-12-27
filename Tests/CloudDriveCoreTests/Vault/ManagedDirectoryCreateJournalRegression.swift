import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveVaultFormat
import CloudDriveCore
import CloudDriveSupport
@testable import CloudDriveSync

private struct DirectoryCreateFixtureFailure: Error, CustomStringConvertible {
    let description: String
}

/// Deterministic conditional transport. Actual CryptomatorFormat directory phases,
/// physical ownership and SyncService SQLite phase machine are under test.
private final class DirectoryCreateJournalBackend: StorageClient {
    struct Node: Equatable {
        let data: Data?
        let tag: String?
    }
    var nodes: [String: Node] = [:]
    var requests: [String] = []
    var failBefore: String?
    var failAfter: String?
    var onCommit: ((String) -> Void)?
    /// Paths behaving like Apache mod_dav: PUT returns no ETag and the first
    /// reads report a weak one. Value is the number of weak reads left.
    var weakReadsAfterPut: [String: Int] = [:]
    private func observedTag(_ path: String) -> String? {
        guard let tag = nodes[path]?.tag else { return nil }
        guard let remaining = weakReadsAfterPut[path], remaining > 0 else { return tag }
        weakReadsAfterPut[path] = remaining - 1
        return "W/" + tag
    }
    var supportsManagedFileMovePhases: Bool { true }
    var hasPathIndependentStrongContentRevision: Bool { true }
    var externalCleanupStageUnused: Bool { true }
    var requiresETagForUpdate: Bool { true }
    func directory(_ path: String) { nodes[path] = Node(data: nil, tag: nil) }
    func file(_ path: String, data: Data, tag: String? = nil) {
        let value = tag ?? "\"sha256-" + SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined() + "\""
        nodes[path] = Node(data: data, tag: value)
    }
    func attempt(_ key: String, commit: () throws -> Void) throws {
        requests.append(key)
        if failBefore == key { failBefore = nil; throw URLError(.networkConnectionLost) }
        try commit()
        onCommit?(key)
        if failAfter == key { failAfter = nil; throw URLError(.networkConnectionLost) }
    }
    func currentResource(path: String) async throws -> StorageResource? {
        guard let node = nodes[path] else { return nil }
        return StorageResource(path: path, displayName: (path as NSString).lastPathComponent,
            isDirectory: node.data == nil, contentLength: Int64(node.data?.count ?? 0), etag: observedTag(path))
    }
    func listDirectory(path: String) async throws -> [StorageResource] {
        guard let node = nodes[path], node.data == nil else { throw StorageError.notFound }
        return nodes.filter { ($0.key as NSString).deletingLastPathComponent == path }.map { path, n in
            StorageResource(path: path, displayName: (path as NSString).lastPathComponent,
                isDirectory: n.data == nil, contentLength: Int64(n.data?.count ?? 0), etag: n.tag)
        }
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        throw DirectoryCreateFixtureFailure(description: "Unconditional download")
    }
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64,
                      progress: @escaping (Double) -> Void) async throws -> String? {
        guard let node = nodes[path], let bytes = node.data, Int64(bytes.count) <= maximumBytes,
              ContentRevision.sameStrongETag(observedTag(path), expectedETag) else {
            throw StorageError.serverError(statusCode: 412, message: "Pinned read changed")
        }
        try bytes.write(to: destinationURL, options: .withoutOverwriting)
        progress(1); return node.tag
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        throw DirectoryCreateFixtureFailure(description: "Unconditional upload")
    }
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        guard case .createIfAbsent = mode else { throw DirectoryCreateFixtureFailure(description: "Overwrite attempted") }
        try attempt("PUT " + remotePath) {
            guard nodes[(remotePath as NSString).deletingLastPathComponent]?.data == nil, nodes[(remotePath as NSString).deletingLastPathComponent] != nil, nodes[remotePath] == nil else { throw StorageError.serverError(statusCode: 412, message: "Occupied fixture path") }
            file(remotePath, data: try Data(contentsOf: localURL))
        }
        progress(1); return weakReadsAfterPut[remotePath] == nil ? nodes[remotePath]?.tag : nil
    }
    func verifyUploadedContent(localURL: URL, remotePath: String) async throws -> String? {
        guard let node = nodes[remotePath], let bytes = node.data, try Data(contentsOf: localURL) == bytes else { return nil }
        return ContentRevision.canonicalStrongETag(observedTag(remotePath))
    }
    func createDirectory(path: String) async throws {
        if nodes[path] == nil { directory(path) }
    }
    func createManagedMoveWrapperIfAbsent(path: String) async throws {
        try attempt("WRAPPER " + path) {
            guard nodes[path] == nil else { throw StorageError.serverError(statusCode: 412, message: "Existing wrapper") }
            directory(path)
        }
    }
    func delete(path: String) async throws { throw DirectoryCreateFixtureFailure(description: "Unconditional delete") }
    func delete(path: String, expectedETag: String?) async throws {
        try attempt("DELETE " + path) {
            guard let node = nodes[path], node.data != nil, ContentRevision.sameStrongETag(node.tag, expectedETag) else {
                throw StorageError.serverError(statusCode: 412, message: "Conditional delete refused")
            }
            nodes.removeValue(forKey: path)
        }
    }
    func removeEmptyDirectory(path: String, stagingPath: String) async throws {
        try attempt("RMDIR " + path) {
            guard let node = nodes[path], node.data == nil,
                  !nodes.keys.contains(where: { $0.hasPrefix(path + "/") }) else {
                throw StorageError.indeterminateMutation("Nonempty wrapper preserved")
            }
            nodes.removeValue(forKey: path)
        }
    }
    func move(from sourcePath: String, to destinationPath: String) async throws {
        throw DirectoryCreateFixtureFailure(description: "Raw MOVE attempted")
    }
    func exists(path: String) async throws -> Bool { nodes[path] != nil }
}

/// Thin adapter; acceptance and journal are exercised against the real
/// SyncService, and every physical action calls real CryptomatorFormat.
private final class DirectoryCreateJournalVault: DirectoryTimelineVaultAccess {
    let vaultId: String?
    let isEncrypted = true
    let format: CryptomatorFormat
    let stableId: String
    let objectId: String
    init(vaultId: String, format: CryptomatorFormat, stableId: String, objectId: String) {
        self.vaultId = vaultId; self.format = format; self.stableId = stableId; self.objectId = objectId
    }
    func resolveItemIdentifier(_ id: String) throws -> String {
        guard id == stableId else { throw StorageError.invalidOperation }; return objectId
    }
    func uploadSourceStableIdentifier(for id: String) throws -> String? { id == objectId ? stableId : nil }
    func canonicalDirectoryEntryPath(name: String, parentId: String) throws -> String? {
        try format.getDirectoryRemotePath(name:name, parentDirId:format.dirIdData(from:parentId)).remotePath
    }
    func encryptedDirectoryContentPath(directoryId: String) throws -> String? {
        try format.getDirPath(dirId:format.dirIdData(from:directoryId))
    }
    func makeDirectoryCreationPlan(name: String, parentId: String, directoryId: String) throws -> DirectoryCreationPlan {
        try format.makeDirectoryCreationPlan(name:name,parentDirectoryId:parentId,directoryId:directoryId)
    }
    func reserveDirectoryCreationContent(_ plan: DirectoryCreationPlan) async throws { try await format.reserveDirectoryCreationContent(plan) }
    func publishDirectoryCreationBackup(_ plan: DirectoryCreationPlan) async throws -> String { try await format.publishDirectoryCreationBackup(plan) }
    func recoverDirectoryCreationBackup(_ plan: DirectoryCreationPlan) async throws -> String { try await format.recoverDirectoryCreationBackup(plan) }
    func reserveDirectoryCreationWrapper(_ plan: DirectoryCreationPlan) async throws { try await format.reserveDirectoryCreationWrapper(plan) }
    func publishDirectoryCreationName(_ plan: DirectoryCreationPlan) async throws -> String? { try await format.publishDirectoryCreationName(plan) }
    func publishDirectoryCreationPointer(_ plan: DirectoryCreationPlan, backupETag: String, nameETag: String?) async throws -> String {
        try await format.publishDirectoryCreationPointer(plan,backupETag:backupETag,nameETag:nameETag)
    }
    func captureDirectoryCreationPhysicalReceipt(name: String, parentId: String, directoryId: String) async throws -> DirectoryCreationPhysicalReceipt {
        try await format.completeDirectoryCreationPhysicalReceipt(name:name,parentDirectoryId:parentId,directoryId:directoryId)
    }
    func registerDirectoryCreateAcceptance(metadata: FileMetadata, expectedStableId: String, acceptanceToken:String, priorDeleteToken:String?) throws -> String {
        guard metadata.fileId == objectId, expectedStableId == stableId else { throw StorageError.invalidOperation }; return stableId
    }
    func acquireDirectoryPredecessorAdmission(operation: SyncOperation, sourceStableId:String, permit:DirectoryDeletionPredecessorPermit) throws -> (any SyncNamespaceAdmission)? {
        throw StorageError.invalidOperation
    }
    func prepareDirectoryDeletePhysicalProofs(snapshot:AcceptedDirectoryDeleteSnapshot,operationId:String,deferredObjectIDs:Set<String>,directoryCreationReceipts:[String:DirectoryCreationPhysicalReceipt]) async throws -> [AcceptedDirectoryPhysicalDeleteProof] {
        throw StorageError.invalidOperation
    }
    func validateSettledDirectoryDeleteSnapshot(_ snapshot:AcceptedDirectoryDeleteSnapshot) throws { throw StorageError.invalidOperation }
    func hideAcceptedDirectoryDeletion(snapshot:AcceptedDirectoryDeleteSnapshot,acceptanceToken:String) throws { throw StorageError.invalidOperation }
    func validateHiddenDirectoryDeletion(snapshot:AcceptedDirectoryDeleteSnapshot,acceptanceToken:String) throws { throw StorageError.invalidOperation }
    func retireAcceptedDirectoryDeletion(snapshot:AcceptedDirectoryDeleteSnapshot,acceptanceToken:String) throws { throw StorageError.invalidOperation }
    func prepareAcceptedDirectoryPhysicalDeleteProof(entry:AcceptedDirectoryDeleteEntry,operationId:String) async throws -> AcceptedDirectoryPhysicalDeleteProof { throw StorageError.invalidOperation }
    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem { throw StorageError.invalidOperation }
    func deleteRemoteItem(remotePath: String, directoryId: String?) async throws { throw StorageError.invalidOperation }
    func deleteFromLocalDatabaseOnly(itemId: String) {}
    func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws { throw StorageError.invalidOperation }
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem { throw DirectoryCreateFixtureFailure(description:"Legacy generic mkdir forbidden") }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws { throw StorageError.invalidOperation }
}

func runManagedDirectoryCreateJournalRegression() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("managed-directory-create-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let scenarios = ["normal", "normal-shortened", "normal-delayed-revision", "backup-foreign-identity", "backup-foreign-member", "foreign-empty", "foreign-member", "foreign-pointer",
                     "content-response-lost", "backup-response-lost", "wrapper-response-lost", "name-response-lost", "wrapper-competing", "pointer-absent", "pointer-response-lost", "pointer-changed"]
    for scenario in scenarios {
        let vaultId = "mkdir-" + UUID().uuidString, stable = UUID().uuidString, object = UUID().uuidString
        let folder = root.appendingPathComponent(scenario)
        try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
        let backend = DirectoryCreateJournalBackend()
        let format = CryptomatorFormat(masterkey:try VFSEncryption().generateMasterKey().0,storageClient:backend,basePath:"/fixture")
        let name = scenario == "normal" ? "typed-directory" : String(repeating:"甲",count:80)
        let owner = DirectoryCreateJournalVault(vaultId:vaultId,format:format,stableId:stable,objectId:object)
        let plan = try owner.makeDirectoryCreationPlan(name:name,parentId:"ROOT",directoryId:object)
        let content = plan.contentDirectoryPath, entry = plan.entryPath, pointer = entry + "/dir.c9r", backup = content + "/dirid.c9r"
        let parent = (entry as NSString).deletingLastPathComponent
        func createFixtureParents(_ path: String) {
            var prefix = ""
            for component in path.split(separator:"/") { prefix += "/" + component; if backend.nodes[prefix] == nil { backend.directory(prefix) } }
        }
        createFixtureParents(parent)
        createFixtureParents((content as NSString).deletingLastPathComponent)
        let independent = parent + "/independent.c9r"
        backend.file(independent,data:Data("D must survive".utf8),tag:"\"D-version\"")
        let d = backend.nodes[independent]
        let m = SyncDirectoryCreateAcceptance(acceptanceId:UUID().uuidString,operationId:UUID().uuidString,generationId:UUID().uuidString,
            legacyItemId:UUID().uuidString,vaultId:vaultId,objectId:object,stableId:stable,parentId:"ROOT",name:name,targetPath:entry,
            priorDeleteOperationId:nil,priorDeleteToken:nil,createdAt:Date())
        func service() -> SyncService {
            let svc=SyncService(vaultId:vaultId,metadataStore:SyncMetadataStore(metadataURL:folder.appendingPathComponent("metadata.db"),vaultId:vaultId),
                queue:OfflineSyncQueue(queueURL:folder.appendingPathComponent("queue.db")),automaticallyProcessesQueue:false,notifiesFileProvider:false)
            svc.configure(storageClient:backend,vfs:owner);return svc
        }
        func check(_ condition: Bool, _ reason: String) throws {
            guard condition else { throw DirectoryCreateFixtureFailure(description:"MANAGED MKDIR \(scenario): \(reason), requests=\(backend.requests)") }
        }
        func count(_ key:String) -> Int { backend.requests.filter{$0==key}.count }
        func phase(_ service:SyncService) throws -> String {
            guard let db=service.syncDatabase else { throw StorageError.invalidOperation }
            let stmt=try SQLiteStatement(db:db.getHandle(),sql:"SELECT creation_state_json FROM sync_namespace_directory_creates WHERE operation_id=? AND vault_id=? AND generation_id=? AND stable_id=?;")
            stmt.bindText(m.operationId,at:1);stmt.bindText(m.vaultId,at:2);stmt.bindText(m.generationId,at:3);stmt.bindText(m.stableId,at:4)
            guard stmt.step()==SQLiteStatement.rowCode,let json=stmt.columnOptionalText(at:0),
                  let state=try JSONSerialization.jsonObject(with:Data(json.utf8)) as? [String:Any],
                  let phase=state["phase"] as? String else {throw DirectoryCreateFixtureFailure(description:"Missing durable creation state")}
            return phase
        }
        let svc=service()
        guard let db=svc.syncDatabase else { throw StorageError.invalidOperation }
        let committer=SyncGenerationCommitter(syncDatabase:db,vaultId:vaultId)
        try committer.prepareDirectoryCreateAcceptance(m)
        try committer.activateDirectoryCreateAcceptance(m)
        try svc.metadataStore.updateMetadataPersistent(m.metadata)
        // A valid backup of the same vault that names a different directory.
        var foreignBackup = Data()
        if scenario == "backup-foreign-identity" {
            let other = try owner.makeDirectoryCreationPlan(name:name,parentId:"ROOT",directoryId:UUID().uuidString)
            createFixtureParents((other.contentDirectoryPath as NSString).deletingLastPathComponent)
            try await owner.reserveDirectoryCreationContent(other)
            _ = try await owner.publishDirectoryCreationBackup(other)
            foreignBackup = backend.nodes[other.backupPath]?.data ?? Data()
        }
        switch scenario {
        case "normal-delayed-revision": backend.weakReadsAfterPut=[backup:2,plan.namePath!:2,pointer:2]
        case "foreign-empty","foreign-member","foreign-pointer":
            backend.directory(entry)
            if scenario == "foreign-member" { backend.file(entry+"/foreign-member",data:Data("stranger".utf8)) }
            if scenario == "foreign-pointer" { backend.file(pointer,data:format.dirIdData(from:UUID().uuidString)) }
        case "content-response-lost": backend.failAfter="WRAPPER "+content
        case "backup-response-lost","backup-foreign-identity","backup-foreign-member": backend.failAfter="PUT "+backup
        case "wrapper-response-lost": backend.failAfter="WRAPPER "+entry
        case "name-response-lost":
            guard let sidecar=plan.namePath else {throw StorageError.invalidOperation};backend.failAfter="PUT "+sidecar
        case "wrapper-competing":
            backend.onCommit={key in
                if key=="PUT "+backup {
                    backend.directory(entry)
                    backend.file(entry+"/foreign-member",data:Data("competing D".utf8))
                }
            }
        case "pointer-absent": backend.failBefore="PUT "+pointer
        case "pointer-response-lost","pointer-changed": backend.failAfter="PUT "+pointer
        default: break
        }
        let initialEntry=backend.nodes.filter{$0.key==entry || $0.key.hasPrefix(entry+"/")}
        var first:DirectoryCreationPhysicalReceipt?
        do { first=try await svc.executeManagedDirectoryCreate(m,vfs:owner,storage:backend) }
        catch is DirectoryCreateFixtureFailure { throw DirectoryCreateFixtureFailure(description:"Fixture adapter or unsafe generic request \(scenario)") }
        catch { print("MANAGED MKDIR expected candidate fault \(scenario): \(error)") }
        let healthy=scenario.hasPrefix("normal")
        let attemptedPhase:[String:String] = ["foreign-empty":"prepared","foreign-member":"prepared","foreign-pointer":"prepared",
            "content-response-lost":"contentAttempted","backup-response-lost":"backupAttempted","backup-foreign-identity":"backupAttempted","backup-foreign-member":"backupAttempted","wrapper-response-lost":"wrapperAttempted",
            "name-response-lost":"nameAttempted","wrapper-competing":"backupReady","pointer-absent":"pointerAttempted",
            "pointer-response-lost":"pointerAttempted","pointer-changed":"pointerAttempted"]
        if healthy { try check(first != nil && phase(svc)=="finished","healthy exclusive create must return exact proof") }
        else {try check(first==nil && phase(svc)==attemptedPhase[scenario],"fault must retain exact attempted phase")}
        backend.onCommit=nil
        if scenario=="pointer-changed" {
            backend.file(pointer,data:format.dirIdData(from:UUID().uuidString),tag:"\"foreign-pointer\"")
        }
        if scenario=="backup-foreign-identity" { backend.file(backup,data:foreignBackup) }
        if scenario=="backup-foreign-member" { backend.file(content+"/foreign-member",data:Data("stranger".utf8)) }
        let beforeReopen=backend.nodes
        let reopened=service()
        var final=first
        if final == nil {
            do { final=try await reopened.executeManagedDirectoryCreate(m,vfs:owner,storage:backend) }
            catch is DirectoryCreateFixtureFailure { throw DirectoryCreateFixtureFailure(description:"Unsafe generic request after restart \(scenario)") }
            catch { print("MANAGED MKDIR expected restart candidate fault \(scenario): \(error)") }
        }
        let canFinish=healthy || scenario=="backup-response-lost" || scenario=="pointer-response-lost" || scenario=="pointer-absent"
        try check((final != nil)==canFinish,"only exclusive create or exact backup/pointer proof can complete")
        try check(backend.nodes[independent]==d,"independent D must remain unchanged")
        if scenario.hasPrefix("foreign") {
            try check(backend.nodes.filter{$0.key==entry || $0.key.hasPrefix(entry+"/")}==initialEntry,"foreign wrapper members preserved exactly")
            try check(count("PUT "+pointer)==0,"foreign wrapper must never acquire accepted UUID pointer")
        }
        if ["content-response-lost","backup-foreign-identity","backup-foreign-member","wrapper-response-lost","name-response-lost","wrapper-competing","pointer-changed"].contains(scenario) {
            try check(backend.nodes==beforeReopen,"uncertain occupied path must not be mutated on restart")
        }
        try check(try phase(reopened)==(canFinish ? "finished":attemptedPhase[scenario]),"exact phase survives reopen")
        if scenario=="backup-response-lost" {try check(count("PUT "+backup)==1,"authenticated own backup must be adopted, never rewritten")}
        if ["backup-foreign-identity","backup-foreign-member"].contains(scenario) {try check(count("PUT "+backup)==1 && count("WRAPPER "+entry)==0 && backend.nodes[pointer]==nil,"foreign backup or occupant may not be adopted")}
        if scenario=="name-response-lost" {try check(count("PUT "+plan.namePath!)==1 && backend.nodes[pointer]==nil,"unknown sidecar may not be adopted")}
        if scenario=="wrapper-competing" {try check(backend.nodes[entry+"/foreign-member"]?.data==Data("competing D".utf8) && count("WRAPPER "+entry)==0 && count("PUT "+pointer)==0,"concurrent foreign wrapper retained")}
        if scenario == "content-response-lost" { try check(count("WRAPPER "+content)==1 && backend.nodes[pointer]==nil,"unknown content reservation never adopted") }
        if scenario == "wrapper-response-lost" { try check(count("WRAPPER "+entry)==1 && backend.nodes[pointer]==nil,"unknown wrapper reservation never adopted") }
        if scenario == "pointer-changed" { try check(backend.nodes[pointer]?.tag=="\"foreign-pointer\"","changed pointer preserved") }
        if let proof=final {
            try check(proof.directoryId==object && proof.entryPath==entry && proof.contentDirectoryPath==content &&
                ContentRevision.sameStrongETag(proof.pointerETag,backend.nodes[pointer]?.tag) &&
                ContentRevision.sameStrongETag(proof.backupETag,backend.nodes[backup]?.tag) &&
                backend.nodes[pointer]?.data==format.dirIdData(from:object),"receipt must identify exact independent UUID and revisions")
            try check(count("PUT "+pointer)==(scenario=="pointer-absent" ? 2:1),"pointer publication retried only on exact absence")
            let before=backend.requests
            let again=try await reopened.executeManagedDirectoryCreate(m,vfs:owner,storage:backend)
            try check(again==proof && before==backend.requests,"finished receipt replay performs no writes")
        }
        print("MANAGED DIRECTORY CREATE JOURNAL PASS \(scenario)")
    }
}
