import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveVaultFormat
import CloudDriveCore
import CloudDriveSupport
@testable import CloudDriveSync

private struct DirectoryMoveFixtureFailure: Error, CustomStringConvertible {
    let description: String
}

/// Deterministic conditional transport. Actual CryptomatorFormat directory phases,
/// physical ownership and SyncService SQLite phase machine are under test.
private final class DirectoryMoveJournalBackend: StorageClient {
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
        throw DirectoryMoveFixtureFailure(description: "Unconditional download")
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
        throw DirectoryMoveFixtureFailure(description: "Unconditional upload")
    }
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        guard case .createIfAbsent = mode else { throw DirectoryMoveFixtureFailure(description: "Overwrite attempted") }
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
    func delete(path: String) async throws { throw DirectoryMoveFixtureFailure(description: "Unconditional delete") }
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
        throw DirectoryMoveFixtureFailure(description: "Raw MOVE attempted")
    }
    func exists(path: String) async throws -> Bool { nodes[path] != nil }
}

/// Thin adapter; acceptance and journal are exercised against the real
/// SyncService, and every physical action calls real CryptomatorFormat.
private final class DirectoryMoveJournalVault: DirectoryMoveVaultAccess {
    let vaultId: String?
    let isEncrypted = true
    let format: CryptomatorFormat
    let stableId: String
    let objectId: String
    init(vaultId: String, format: CryptomatorFormat, stableId: String, objectId: String) {
        self.vaultId = vaultId; self.format = format; self.stableId = stableId; self.objectId = objectId
    }
    func projectDirectoryMove(_ projection:AcceptedDirectoryMoveProjection) throws { try validateDirectoryMoveProjection(projection) }
    func validateDirectoryMoveProjection(_ p:AcceptedDirectoryMoveProjection) throws {
        guard p.vaultId==vaultId,p.objectId==objectId,p.stableId==stableId else {throw StorageError.invalidOperation}
    }
    func releaseDirectoryMoveProjection(_ p:AcceptedDirectoryMoveProjection) throws {try validateDirectoryMoveProjection(p)}
    func acquireDirectoryMoveAdmission(_ projection:AcceptedDirectoryMoveProjection) throws -> (any SyncNamespaceAdmission)? {throw StorageError.invalidOperation}
    func acquireDirectoryMovePredecessorAdmission(operation:SyncOperation,sourceStableId:String,permit:DirectoryMovePredecessorPermit) throws -> (any SyncNamespaceAdmission)? {throw StorageError.invalidOperation}
    func prepareDirectoryPointerMovePlan(operationId:String,oldName:String,oldParentId:String,directoryId:String,sourcePointerETag:String,sourceBackupETag:String,sourceNameETag:String?,newName:String,newParentId:String) async throws -> DirectoryPointerMovePlan {
        try await format.prepareDirectoryPointerMovePlan(operationId:operationId,oldName:oldName,oldParentId:oldParentId,directoryId:directoryId,sourcePointerETag:sourcePointerETag,sourceBackupETag:sourceBackupETag,sourceNameETag:sourceNameETag,newName:newName,newParentId:newParentId)
    }
    func reserveDirectoryMoveMarker(_ plan:DirectoryPointerMovePlan) async throws -> DirectoryPointerMoveMarkerReceipt {try await format.reserveDirectoryMoveMarker(plan)}
    func reserveDirectoryMoveWrapper(_ receipt:DirectoryPointerMoveMarkerReceipt) async throws {try await format.reserveDirectoryMoveWrapper(receipt)}
    func publishDirectoryMoveName(_ receipt:DirectoryPointerMoveMarkerReceipt) async throws -> String? {try await format.publishDirectoryMoveName(receipt)}
    func publishDirectoryMoveTargetPointer(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?) async throws -> String {try await format.publishDirectoryMoveTargetPointer(receipt,targetNameETag:targetNameETag)}
    func verifyDirectoryMoveTarget(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String) async throws -> DirectoryCreationPhysicalReceipt {try await format.verifyDirectoryMoveTarget(receipt,targetNameETag:targetNameETag,targetPointerETag:targetPointerETag)}
    func deleteDirectoryMoveSourcePointer(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String) async throws {try await format.deleteDirectoryMoveSourcePointer(receipt,targetNameETag:targetNameETag,targetPointerETag:targetPointerETag)}
    func verifyDirectoryMoveSourcePointerAbsent(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String) async throws -> Bool {try await format.verifyDirectoryMoveSourcePointerAbsent(receipt,targetNameETag:targetNameETag,targetPointerETag:targetPointerETag)}
    func cleanupDirectoryMoveSourceName(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String,allowDelete:Bool) async throws {try await format.cleanupDirectoryMoveSourceName(receipt,targetNameETag:targetNameETag,targetPointerETag:targetPointerETag,allowDelete:allowDelete)}
    func cleanupDirectoryMoveSourceWrapper(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String,allowDelete:Bool) async throws {try await format.cleanupDirectoryMoveSourceWrapper(receipt,targetNameETag:targetNameETag,targetPointerETag:targetPointerETag,allowDelete:allowDelete)}
    func finishDirectoryMoveMarker(_ receipt:DirectoryPointerMoveMarkerReceipt,targetNameETag:String?,targetPointerETag:String) async throws {try await format.finishDirectoryMoveMarker(receipt,targetNameETag:targetNameETag,targetPointerETag:targetPointerETag)}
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
    func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem { throw DirectoryMoveFixtureFailure(description:"Legacy generic mkdir forbidden") }
    func reconcileOfflineItem(oldId: String, item: VirtualFileItem) throws { throw StorageError.invalidOperation }
}

/// Actual worker / SQLite journal and Format 8 physical phase code with a
/// deterministic in-memory conditional transport; no Finder or real NAS.
func runManagedDirectoryMoveJournalRegression() async throws {
    let folder=FileManager.default.temporaryDirectory.appendingPathComponent("managed-directory-move-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:folder,withIntermediateDirectories:true)
    defer {try? FileManager.default.removeItem(at:folder)}
    let scenarios=["normal-short-short","normal-short-long","normal-long-short","normal-long-long","normal-delayed-revision","marker-lost","wrapper-lost",
                   "name-lost","target-absent","target-lost","source-present","source-lost","source-name-lost",
                   "source-wrapper-lost","finish-lost","target-changed","foreign-wrapper","child-edit","deferred-normal","deferred-source-replaced"]
    for scenario in scenarios {
        let vault="dir-move-"+UUID().uuidString, object=UUID().uuidString, stable=UUID().uuidString
        let caseRoot=folder.appendingPathComponent(scenario)
        try FileManager.default.createDirectory(at:caseRoot,withIntermediateDirectories:true)
        let backend=DirectoryMoveJournalBackend()
        let format=CryptomatorFormat(masterkey:try VFSEncryption().generateMasterKey().0,storageClient:backend,basePath:"/fixture")
        let owner=DirectoryMoveJournalVault(vaultId:vault,format:format,stableId:stable,objectId:object)
        let sourceName=scenario.hasPrefix("normal-short") ? "source" : String(repeating:"甲",count:80)
        let targetName=scenario.hasSuffix("-short") ? "target" : String(repeating:"乙",count:80)
        let parentId = scenario=="normal-long-short" ? UUID().uuidString : "ROOT"
        let source=try owner.makeDirectoryCreationPlan(name:sourceName,parentId:"ROOT",directoryId:object)
        let target=try owner.makeDirectoryCreationPlan(name:targetName,parentId:parentId,directoryId:object)
        func seedParents(_ path:String) {
            var prefix=""
            for part in path.split(separator:"/") {prefix+="/"+part;if backend.nodes[prefix]==nil {backend.directory(prefix)}}
        }
        seedParents((source.entryPath as NSString).deletingLastPathComponent)
        seedParents((target.entryPath as NSString).deletingLastPathComponent)
        seedParents((source.contentDirectoryPath as NSString).deletingLastPathComponent)
        // Produce source pointer, authenticated encrypted backup and name
        // through actual strict creation primitives, not fixture-made receipts.
        try await owner.reserveDirectoryCreationContent(source)
        let backupTag=try await owner.publishDirectoryCreationBackup(source)
        try await owner.reserveDirectoryCreationWrapper(source)
        let nameTag=try await owner.publishDirectoryCreationName(source)
        _ = try await owner.publishDirectoryCreationPointer(source,backupETag:backupTag,nameETag:nameTag)
        let sourceProof=try await format.captureDirectoryCreationPhysicalReceipt(name:sourceName,parentDirectoryId:"ROOT",directoryId:object)
        let child=source.contentDirectoryPath+"/child.c9r"
        backend.file(child,data:Data("original child bytes".utf8),tag:"\"child-before\"")
        let d=(target.entryPath as NSString).deletingLastPathComponent+"/D.c9r"
        backend.file(d,data:Data("independent".utf8),tag:"\"D\"")
        let dBefore=backend.nodes[d],backupBefore=backend.nodes[source.backupPath]
        let childOwner=AcceptedDirectoryMoveMember(objectId:UUID().uuidString,stableId:UUID().uuidString,parentId:object,
            name:"child",isDirectory:false,entryPath:child)
        let projection=AcceptedDirectoryMoveProjection(vaultId:vault,objectId:object,stableId:stable,oldParentId:"ROOT",
            oldName:sourceName,sourcePath:source.entryPath,newParentId:parentId,newName:targetName,targetPath:target.entryPath,
            contentDirectoryPath:source.contentDirectoryPath,acceptanceToken:UUID().uuidString,priorDeleteToken:nil,descendants:[childOwner])
        let m=SyncDirectoryMoveAcceptance(operationId:UUID().uuidString,generationId:UUID().uuidString,legacyItemId:UUID().uuidString,
            projection:projection,sourceBaseline:scenario.hasPrefix("deferred-") ? nil:sourceProof,sourcePredecessor:nil,childPredecessors:[],targetPredecessorOperationId:nil,createdAt:Date(),deferredSourceProof:scenario.hasPrefix("deferred-") ? true:nil)
        let marker=try await owner.prepareDirectoryPointerMovePlan(operationId:m.operationId,oldName:sourceName,oldParentId:"ROOT",directoryId:object,
            sourcePointerETag:sourceProof.pointerETag,sourceBackupETag:sourceProof.backupETag,sourceNameETag:sourceProof.nameETag,
            newName:targetName,newParentId:parentId).markerPath
        backend.requests=[]
        func service() -> SyncService {
            let svc=SyncService(vaultId:vault,metadataStore:SyncMetadataStore(metadataURL:caseRoot.appendingPathComponent("metadata.db"),vaultId:vault),
                queue:OfflineSyncQueue(queueURL:caseRoot.appendingPathComponent("queue.db")),automaticallyProcessesQueue:false,notifiesFileProvider:false)
            svc.configure(storageClient:backend,vfs:owner);return svc
        }
        func check(_ condition:Bool,_ reason:String) throws {
            guard condition else {throw DirectoryMoveFixtureFailure(description:"DIRECTORY MOVE \(scenario): \(reason) requests=\(backend.requests)")}
        }
        func count(_ key:String)->Int {backend.requests.filter{$0==key}.count}
        func phase(_ svc:SyncService) throws -> String? {
            guard let db=svc.syncDatabase else{throw StorageError.invalidOperation}
            let stmt=try SQLiteStatement(db:db.getHandle(),sql:"SELECT state_json FROM sync_namespace_directory_moves WHERE operation_id=? AND generation_id=? AND stable_id=?;")
            stmt.bindText(m.operationId,at:1);stmt.bindText(m.generationId,at:2);stmt.bindText(stable,at:3)
            guard stmt.step()==SQLiteStatement.rowCode else{throw DirectoryMoveFixtureFailure(description:"missing acceptance")}
            guard let json=stmt.columnOptionalText(at:0),let value=try JSONSerialization.jsonObject(with:Data(json.utf8)) as? [String:Any] else{return nil}
            return value["phase"] as? String
        }
        let svc=service()
        guard let db=svc.syncDatabase else {throw StorageError.invalidOperation}
        let committer=SyncGenerationCommitter(syncDatabase:db,vaultId:vault)
        try committer.prepareDirectoryMoveAcceptance(m)
        let seedChild = try SQLiteStatement(db:db.getHandle(),sql:"INSERT INTO sync_items(vault_id,object_id,parent_id,name,remote_path,local_modified_at,sync_status,created_at,updated_at) VALUES(?,?,?,?,?,0,'synced',0,0)")
        for (i,value) in [vault,childOwner.objectId,object,childOwner.name,childOwner.entryPath].enumerated() {
            seedChild.bindText(value,at:Int32(i+1))
        }
        guard seedChild.step()==SQLiteStatement.doneCode else { throw DirectoryMoveFixtureFailure(description:"seed cached descendant") }
        try committer.activateDirectoryMoveAcceptance(m)
        try committer.activateDirectoryMoveAcceptance(m)
        let updates = try SQLiteStatement(db:db.getHandle(),sql:"SELECT count(*) FROM sync_change_log WHERE vault_id=? AND object_id=? AND change_type='updated'")
        updates.bindText(vault,at:1)
        updates.bindText(childOwner.objectId,at:2)
        guard updates.step()==SQLiteStatement.rowCode,updates.columnInt64(at:0)==1 else { throw DirectoryMoveFixtureFailure(description:"one descendant refresh per move phase") }
        updates.reset()
        try svc.metadataStore.updateMetadataPersistent(FileMetadata(fileId:object,name:targetName,parentId:parentId,isDirectory:true,syncStatus:.pendingMove,remotePath:target.entryPath))
        switch scenario {
        case "normal-delayed-revision":backend.weakReadsAfterPut=[marker:2,target.namePath!:2,target.pointerPath:2]
        case "marker-lost":backend.failAfter="PUT "+marker
        case "wrapper-lost":backend.failAfter="WRAPPER "+target.entryPath
        case "name-lost":backend.failAfter="PUT "+target.namePath!
        case "target-absent":backend.failBefore="PUT "+target.pointerPath
        case "target-lost":backend.failAfter="PUT "+target.pointerPath
        case "source-present":backend.failBefore="DELETE "+source.pointerPath
        case "source-lost","target-changed":backend.failAfter="DELETE "+source.pointerPath
        case "source-name-lost":backend.failAfter="DELETE "+source.namePath!
        case "source-wrapper-lost":backend.failAfter="RMDIR "+source.entryPath
        case "finish-lost":backend.failAfter="DELETE "+marker
        case "foreign-wrapper":backend.directory(target.entryPath);backend.file(target.entryPath+"/foreign",data:Data("foreign".utf8))
        case "deferred-source-replaced":backend.file(source.pointerPath,data:format.dirIdData(from:UUID().uuidString),tag:"\"foreign-source\"")
        case "child-edit":
            backend.onCommit={key in if key=="PUT "+target.pointerPath {backend.file(child,data:Data("accepted newer child bytes".utf8),tag:"\"child-after\"")}}
        default:break
        }
        let originalChild=backend.nodes[child]
        var proof:DirectoryCreationPhysicalReceipt?
        do {proof=try await svc.executeManagedDirectoryMove(m,vfs:owner,storage:backend)}
        catch is FileMoveRevisionPendingError {}
        let expectedPhase:[String:String] = ["wrapper-lost":"wrapperAttempted","name-lost":"nameAttempted","target-absent":"pointerAttempted",
            "target-lost":"pointerAttempted","source-present":"sourceDeleteAttempted","source-lost":"sourceDeleteAttempted",
            "source-name-lost":"nameCleanupAttempted","source-wrapper-lost":"wrapperCleanupAttempted","finish-lost":"finishAttempted","target-changed":"sourceDeleteAttempted"]
        if let expected=expectedPhase[scenario] {
            try check(proof==nil && phase(svc)==expected,"durable attempted phase before cold reopen")
        } else if scenario=="foreign-wrapper" || scenario=="deferred-source-replaced" {
            try check(proof==nil && phase(svc)==nil && backend.requests.isEmpty,"foreign identity rejected before marker or remote writes")
        } else if scenario=="marker-lost" {
            // Exact operation-specific marker payload may recover the lost
            // response in the same call; if transport fails before that,
            // prepared phase must recover on reopen.
            try check(proof != nil || phase(svc)=="prepared","marker recovery preserves exact plan")
        } else {try check(proof != nil && phase(svc)=="finished","healthy move completes")}
        if scenario=="target-changed" {backend.file(target.pointerPath,data:format.dirIdData(from:UUID().uuidString),tag:"\"foreign-replacement\"")}
        backend.onCommit=nil
        let reopened=service()
        if proof==nil {
            do {proof=try await reopened.executeManagedDirectoryMove(m,vfs:owner,storage:backend)}
            catch is FileMoveRevisionPendingError {}
        }
        let canFinish=scenario.hasPrefix("normal") || scenario=="deferred-normal" || ["marker-lost","target-absent","source-lost","source-name-lost","source-wrapper-lost","finish-lost","child-edit"].contains(scenario)
        try check((proof != nil)==canFinish,"only exact permitted phase recovery can complete")
        try check(backend.nodes[d]==dBefore && backend.nodes[source.backupPath]==backupBefore && backend.nodes[source.contentDirectoryPath] != nil,"independent D and unchanged hash/backup retained")
        try check(scenario=="child-edit" ? backend.nodes[child]?.data==Data("accepted newer child bytes".utf8):backend.nodes[child]==originalChild,"child content is not moved or overwritten")
        try check(count("DELETE "+source.pointerPath)<=1 && count("RMDIR "+source.entryPath)<=1,"no blind repeated source mutation")
        try check(!backend.requests.contains(where:{$0.contains(child) || $0.contains(source.backupPath)}),"worker performs no mutation to child or backup")
        if let proof {
            try check(proof.directoryId==object && proof.entryPath==target.entryPath && proof.contentDirectoryPath==source.contentDirectoryPath &&
                ContentRevision.sameStrongETag(proof.pointerETag,backend.nodes[target.pointerPath]?.tag) &&
                backend.nodes[source.entryPath]==nil && backend.nodes[marker]==nil,"confirmed exact target and old wrapper/marker absence")
            let before=backend.requests
            let same=try await reopened.executeManagedDirectoryMove(m,vfs:owner,storage:backend)
            try check(same==proof && before==backend.requests,"completed receipt replay zero remote mutations")
        } else if ["wrapper-lost","name-lost","target-lost","foreign-wrapper","source-present"].contains(scenario) {
            try check(backend.nodes[source.pointerPath]?.data==format.dirIdData(from:object),"uncertain target/pointer delete retains source")
        } else if scenario=="deferred-source-replaced" {
            try check(backend.nodes[source.pointerPath]?.tag=="\"foreign-source\"" && backend.nodes[target.pointerPath]==nil && backend.requests.isEmpty,"deferred proof never touches replacement source or destination")
        } else if scenario=="target-changed" {
            try check(backend.nodes[target.pointerPath]?.tag=="\"foreign-replacement\"" && backend.nodes[source.namePath!] != nil,"foreign target prevents old cleanup")
        }
        print("MANAGED DIRECTORY MOVE JOURNAL PASS \(scenario)")
    }
}
