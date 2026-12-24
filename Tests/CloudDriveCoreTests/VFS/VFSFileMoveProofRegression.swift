import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDriveCore

private enum MoveProofFailure: Error { case assertion(String) }

/// Deterministic revision-aware read-only fixture. No actual server is used.
/// Any attempted write is an assertion, not a successful mock response.
private final class MoveProofStorage: StorageClient {
    struct Node {
        var data: Data?
        var tag: String?
        var isDir: Bool { data == nil }
    }
    var nodes = [String: Node]()
    var onRead: ((String) -> Void)?
    var forceWrongDelivery = false
    var resourceFailures: [String: StorageError] = [:]
    var mutationAttempts = 0
    var permitFixtureDelete = false
    var permitMovePhases = false
    var supportsManagedFileMovePhases: Bool { permitMovePhases }
    var onUpload: ((String) throws -> Void)?
    var onWrapper: ((String) throws -> Void)?
    // The recorded tag is the exact authority: either accepted conditional
    // tag or verified preflight for the supported single-writer DELETE.
    var deleteRequests: [(String,String?)] = []
    var basicDeletePaths:[String]=[]
    private var deletionProbeTags:[String:String]=[:]
    var onDelete: ((String) throws -> Void)?
    var failCleanup = false
    var requiresETagForUpdate: Bool { true }
    func directory(_ path: String) { nodes[path] = Node(data:nil,tag:nil) }
    func file(_ path: String, _ data: Data, tag: String? = nil) {
        nodes[path] = Node(data:data,tag:tag ?? "\""+SHA256.hash(data:data).map { String(format:"%02x",$0) }.joined()+"\"")
    }
    func currentResource(path: String) async throws -> StorageResource? {
        if let failure=resourceFailures[path] {throw failure}
        guard let n=nodes[path] else { deletionProbeTags.removeValue(forKey:path);return nil }
        if let tag=ContentRevision.canonicalStrongETag(n.tag),!n.isDir {deletionProbeTags[path]=tag}
        else {deletionProbeTags.removeValue(forKey:path)}
        return StorageResource(path:path,displayName:(path as NSString).lastPathComponent,
            isDirectory:n.isDir,contentLength:Int64(n.data?.count ?? 0),etag:n.tag)
    }
    func listDirectory(path: String) async throws -> [StorageResource] {
        guard nodes[path]?.isDir == true else { throw StorageError.notFound }
        return nodes.filter{ ($0.key as NSString).deletingLastPathComponent == path }.map{ path,n in
            StorageResource(path:path,displayName:(path as NSString).lastPathComponent,
                isDirectory:n.isDir,contentLength:Int64(n.data?.count ?? 0),etag:n.tag)
        }
    }
    // SMB/NFS/FTP/FTPS metadata-only enumeration does not promise
    // content validators. The exact resource query supplies them.
    func listDirectoryMetadata(path: String) async throws -> [StorageResource] {
        guard nodes[path]?.isDir == true else { return [] } // object-storage empty prefix semantics
        return try await listDirectory(path:path).map {
            StorageResource(path:$0.path,displayName:$0.displayName,isDirectory:$0.isDirectory,
                contentLength:$0.contentLength,etag:nil)
        }
    }
    func downloadFile(path: String,to url: URL,progress:@escaping(Double)->Void) async throws {
        throw MoveProofFailure.assertion("Unpinned read")
    }
    func downloadFile(path: String,to url: URL,expectedETag:String?,maximumBytes:Int64,
        progress:@escaping(Double)->Void) async throws -> String? {
        guard let n=nodes[path], let data=n.data, Int64(data.count)<=maximumBytes,
              ContentRevision.sameStrongETag(n.tag,expectedETag) else { throw StorageError.serverError(statusCode:412,message:"Fixture version or limit mismatch") }
        try data.write(to:url)
        let tag=forceWrongDelivery ? "\"wrong\"" : n.tag
        onRead?(path)
        progress(1)
        return tag
    }
    func uploadFile(localURL:URL,to remotePath:String,progress:@escaping(Double)->Void) async throws { mutationAttempts+=1;throw MoveProofFailure.assertion("Unconditional write attempted") }
    func uploadFile(localURL:URL,to remotePath:String,mode:StorageWriteMode,progress:@escaping(Double)->Void) async throws -> String? {
        mutationAttempts+=1
        guard permitMovePhases, case .createIfAbsent=mode, nodes[remotePath]==nil else {
            throw StorageError.serverError(statusCode:412,message:"Fixture conditional publication rejected")
        }
        file(remotePath,try Data(contentsOf:localURL));try onUpload?(remotePath)
        progress(1);return nodes[remotePath]?.tag
    }
    func verifyUploadedContent(localURL: URL,remotePath:String) async throws -> String? {
        guard let current=nodes[remotePath],let bytes=current.data,try Data(contentsOf:localURL)==bytes else{return nil}
        return current.tag
    }
    func createDirectory(path:String) async throws {
        mutationAttempts+=1
        guard permitMovePhases else{throw MoveProofFailure.assertion("Mkdir attempted")}
        if nodes[path]==nil{directory(path)}
    }
    func createManagedMoveWrapperIfAbsent(path:String) async throws {
        mutationAttempts+=1
        guard permitMovePhases,nodes[path]==nil else{throw StorageError.serverError(statusCode:412,message:"Wrapper target exists")}
        directory(path);try onWrapper?(path)
    }
    func delete(path:String) async throws {
        // Model the actual guarded basic DELETE contract without claiming it
        // was an If-Match request. Missing or changed exact probe is a failure.
        mutationAttempts+=1
        guard permitFixtureDelete,let node=nodes[path],!node.isDir,
              let proof=deletionProbeTags.removeValue(forKey:path),
              ContentRevision.sameStrongETag(node.tag,proof) else {
            throw MoveProofFailure.assertion("Basic DELETE attempted without exact preflight")
        }
        basicDeletePaths.append(path);deleteRequests.append((path,proof))
        nodes.removeValue(forKey:path)
        try onDelete?(path)
    }
    func delete(path:String,expectedETag:String?) async throws {
        mutationAttempts+=1
        guard permitFixtureDelete, let node=nodes[path], !node.isDir,
              ContentRevision.sameStrongETag(node.tag,expectedETag) else {
            throw StorageError.serverError(statusCode:412,message:"Rejected fixture deletion")
        }
        deleteRequests.append((path,expectedETag))
        nodes.removeValue(forKey:path)
        try onDelete?(path)
    }
    func removeEmptyDirectory(path:String,stagingPath:String) async throws {
        mutationAttempts+=1
        guard permitFixtureDelete, !failCleanup, nodes[path]?.isDir == true,
              try await listDirectory(path:path).isEmpty else {
            throw StorageError.indeterminateMutation("Fixture wrapper cleanup interrupted")
        }
        nodes.removeValue(forKey:path)
    }
    func move(from:String,to:String) async throws { mutationAttempts+=1;throw MoveProofFailure.assertion("Move attempted") }
    func exists(path:String) async throws -> Bool { nodes[path] != nil }
}

func runVFSFileMoveProofRegression() async throws {
    func check(_ condition: Bool,_ reason:String)throws { if !condition { throw MoveProofFailure.assertion(reason) } }
    func reject(_ reason:String,_ action:()async throws->Void)async throws {
        var rejected=false
        do { try await action() } catch { rejected=true }
        try check(rejected,reason)
    }
    let backend=MoveProofStorage()
    let format=CryptomatorFormat(masterkey:try VFSEncryption().generateMasterKey().0,
        storageClient:backend,basePath:"/fixture")
    let longA=String(repeating:"甲",count:80), longB=String(repeating:"乙",count:80)
    let short="short.txt", shortB="other.txt", parent="ROOT"
    let data=Data((0..<4096).map{ UInt8($0%251) })
    let digest=SHA256.hash(data:data).map{ String(format:"%02x",$0) }.joined()
    for (old,new) in [(short,shortB),(short,longA),(longA,short),(longA,longB)] {
        backend.nodes.removeAll()
        let source=try format.managedFileMoveLayout(name:old,parentId:parent)
        let target=try format.managedFileMoveLayout(name:new,parentId:parent)
        try check((source.wrapperPath != nil) == (old == longA),"Expected Format 8 shortened source")
        try check((target.wrapperPath != nil) == (new == longA || new == longB),"Expected Format 8 shortened target")
        backend.directory(source.parentPath)
        if let wrapper=source.wrapperPath,let name=source.namePath,let expected=source.expectedNameBytes {
            backend.directory(wrapper);backend.file(name,expected)
        }
        backend.file(source.contentPath,data,tag:"\"source\"")
        func capture() async throws -> ManagedFileMoveProof {
            try await format.captureManagedFileMoveProof(oldName:old,oldParentId:parent,
                expectedSourcePath:source.contentPath,expectedSourceETag:"\"source\"",
                newName:new,newParentId:parent)
        }
        let proof=try await capture()
        try check(proof.source==source && proof.target==target && proof.contentSize==Int64(data.count) &&
            proof.ciphertextSHA256==digest && proof.contentETag=="\"source\"" &&
            (proof.sourceNameETag != nil)==(source.namePath != nil),"Pinned source/sidecar proof")
        let recovered=try JSONDecoder().decode(ManagedFileMoveProof.self,from:JSONEncoder().encode(proof))
        try check(recovered==proof,"Move proof must be persistable before transfer")
        if let wrapper=target.wrapperPath { backend.directory(wrapper) }
        else { backend.file(target.contentPath,Data("unrelated".utf8)) }
        try await reject("Occupied target, including name-only or empty wrapper, must never be treated as ours") { _=try await capture() }
        backend.nodes.removeValue(forKey:target.wrapperPath ?? target.contentPath)
        backend.forceWrongDelivery=true
        try await reject("Wrong delivered strong tag") { _=try await capture() }
        backend.forceWrongDelivery=false
        backend.onRead={ path in if path==source.contentPath { backend.file(path,Data("changed".utf8),tag:"\"changed\"") } }
        try await reject("Source changed during pinned capture") { _=try await capture() }
        backend.onRead=nil
        backend.file(source.contentPath,data,tag:"\"source\"")
        if let wrapper=source.wrapperPath,let name=source.namePath,let expected=source.expectedNameBytes {
            backend.file(wrapper+"/foreign",Data([0]))
            try await reject("Wrapper with foreign entry") { _=try await capture() }
            backend.nodes.removeValue(forKey:wrapper+"/foreign")
            backend.nodes.removeValue(forKey:name)
            try await reject("Missing sidecar") { _=try await capture() }
            backend.file(name,Data(repeating:0,count:expected.count))
            try await reject("Wrong sidecar bytes even with equal size") { _=try await capture() }
            backend.file(name,expected,tag:"W/\"weak\"")
            try await reject("Weak sidecar ETag") { _=try await capture() }
        }
    }
    try check(backend.mutationAttempts==0,"Preflight must not mutate any source or target")
    print("FILE MOVE PROOF PASS ordinary/shortened combinations, pinned source/name/content hash, target conflict, stale revision, layout rejection, no writes")
    // Historical shortened delete must honor the caller's original contents
    // version and must not issue ANY deletion until both members are proven.
    backend.permitFixtureDelete=true
    let layout=try format.managedFileMoveLayout(name:longA,parentId:parent)
    guard let wrapper=layout.wrapperPath, let namePath=layout.namePath, let nameBytes=layout.expectedNameBytes else {
        throw MoveProofFailure.assertion("Fixture missing shortened layout")
    }
    let path=layout.contentPath
    func reset() {
        backend.nodes.removeAll();backend.directory(layout.parentPath);backend.directory(wrapper)
        backend.file(path,data,tag:"\"source\"");backend.file(namePath,nameBytes,tag:"\"name-v1\"")
        backend.deleteRequests.removeAll();backend.basicDeletePaths.removeAll();backend.onDelete=nil;backend.failCleanup=false;backend.mutationAttempts=0
    }
    func delete(_ revision:String?) async throws {
        try await format.deleteItem(remotePath:path,dirIdData:nil,expectedETag:revision)
    }
    reset()
    try await reject("Stale accepted content revision must not remove either member") { try await delete("\"stale\"") }
    try check(backend.mutationAttempts==0 && backend.nodes[path]?.data==data && backend.nodes[namePath]?.data==nameBytes,
        "No stale deletion or sidecar mutation")
    try await reject("An unversioned delete must not fetch a new validator") { try await delete(nil) }
    try check(backend.mutationAttempts==0,"Missing accepted revision must not mutate")
    backend.file(namePath,Data(repeating:0,count:nameBytes.count))
    try await reject("Wrong sidecar must reject even with current contents ETag") { try await delete("\"source\"") }
    try check(backend.mutationAttempts==0,"Wrong sidecar cannot authorize mutation")
    reset();backend.file(wrapper+"/foreign",Data([1]))
    try await reject("Unexpected wrapper member rejects before any DELETE") { try await delete("\"source\"") }
    try check(backend.mutationAttempts==0,"Foreign entry retained")
    reset()
    try await delete("\"source\"")
    try check(backend.deleteRequests.count==2 && backend.deleteRequests[0].0==path &&
              backend.deleteRequests[0].1=="\"source\"" && backend.deleteRequests[1].0==namePath &&
              backend.deleteRequests[1].1=="\"name-v1\"" && backend.basicDeletePaths==[path,namePath] && backend.nodes[wrapper]==nil,
              "Correct accepted revisions are verified before basic DELETE of contents, name, then empty wrapper")
    reset()
    backend.onDelete={ received in if received==path { throw URLError(.networkConnectionLost) } }
    try await reject("Lost content DELETE response must remain unverified") { try await delete("\"source\"") }
    try check(backend.deleteRequests.count==1 && backend.nodes[path]==nil && backend.nodes[namePath]?.data==nameBytes,
              "Unknown content outcome preserves sidecar and avoids further writes")
    backend.onDelete=nil
    try await reject("Replay with contents absent must not guess sidecar ownership") { try await delete("\"source\"") }
    try check(backend.deleteRequests.count==1,"Unknown replay must remain read-only")
    reset()
    backend.onDelete={ received in if received==path { backend.file(path,Data("new bytes".utf8),tag:"\"new\"") } }
    try await reject("Concurrent new contents must prevent sidecar cleanup") { try await delete("\"source\"") }
    try check(backend.deleteRequests.count==1 && backend.nodes[path]?.data==Data("new bytes".utf8) && backend.nodes[namePath]?.data==nameBytes,
        "New occupant retained with name")
    reset();backend.failCleanup=true
    try await reject("Wrapper cleanup failure remains unverified") { try await delete("\"source\"") }
    try check(backend.deleteRequests.count==2 && backend.nodes[wrapper] != nil,"Cleanup failure preserves wrapper, no recursive delete")
    print("SHORTENED DELETE PASS stale/nil revision, bad sidecar, foreign entry, ordered conditional success, lost response, replay, concurrent new occupant, incomplete cleanup")
    reset()
    let proof=try await format.prepareShortenedDeletionProof(contentsPath:path,expectedETag:"\"source\"")
    try check(backend.mutationAttempts==0,"Persistable proof preparation cannot write")
    let durable=try JSONDecoder().decode(ShortenedDeletionProof.self,from:JSONEncoder().encode(proof))
    backend.file(path,Data(repeating:1,count:data.count),tag:"\"new-same-size\"")
    try await reject("Changed contents with same size and metadata-only nil tag must still reject on conditional DELETE") {
        try await format.deleteShortenedContents(proof:durable)
    }
    try check(backend.deleteRequests.isEmpty && backend.nodes[path]?.tag=="\"new-same-size\"" &&
        backend.nodes[namePath]?.data==nameBytes,"Final conditional revision check cannot be replaced by size")
    reset()
    backend.onDelete={ received in if received==path { throw URLError(.networkConnectionLost) } }
    try await reject("Lost contents response after durable proof") { try await format.deleteShortenedContents(proof:durable) }
    backend.onDelete=nil
    // On reopen, exact old proof may establish contents absence without
    // another DELETE, then release original sidecar and wrapper.
    try await format.deleteShortenedContents(proof:durable)
    try check(backend.deleteRequests.count==1,"Recovered contents absence must not issue duplicate DELETE")
    try await format.cleanupShortenedDeletion(proof:durable,allowSidecarDelete:true)
    try check(backend.deleteRequests.count==2 && backend.nodes[wrapper]==nil,"Durable original proof permits sidecar cleanup")
    reset()
    try await format.deleteShortenedContents(proof:durable)
    backend.file(namePath,nameBytes,tag:"\"new-name-version\"")
    try await reject("Cleanup must never adopt newly observed sidecar tag") { try await format.cleanupShortenedDeletion(proof:durable,allowSidecarDelete:true) }
    try check(backend.deleteRequests.count==1 && backend.nodes[namePath]?.tag=="\"new-name-version\"","Revised sidecar retained")
    reset()
    try await format.deleteShortenedContents(proof:durable)
    backend.file(path,Data("new occupant".utf8),tag:"\"new-content\"")
    try await reject("New occupant after previous contents confirmation cannot be cleaned") { try await format.cleanupShortenedDeletion(proof:durable,allowSidecarDelete:true) }
    try check(backend.deleteRequests.count==1 && backend.nodes[path]?.data==Data("new occupant".utf8),"New content retained")
    reset()
    try await format.deleteShortenedContents(proof:durable)
    backend.failCleanup=true
    try await reject("Empty wrapper cleanup failure preserves recovery proof") { try await format.cleanupShortenedDeletion(proof:durable,allowSidecarDelete:true) }
    backend.failCleanup=false
    try await format.cleanupShortenedDeletion(proof:durable,allowSidecarDelete:false)
    try check(backend.deleteRequests.count==2 && backend.nodes[wrapper]==nil,"Reopened cleanup retries only previously empty wrapper")
    reset()
    try await format.deleteShortenedContents(proof:durable)
    try await reject("Unknown prior sidecar DELETE must not repeat even if identical tag remains") {
        try await format.cleanupShortenedDeletion(proof:durable,allowSidecarDelete:false)
    }
    try check(backend.deleteRequests.count==1 && backend.nodes[namePath]?.data==nameBytes,
        "Cold cleanup cannot replay an unknown sidecar DELETE")
    print("SHORTENED DURABLE PHASE PASS persisted proof recovery, no duplicate DELETE, changed sidecar/new occupant protected, interrupted empty-wrapper cleanup")

    backend.permitMovePhases=true
    let anotherParent=UUID().uuidString
    for (old,new,from,to) in [(short,shortB,parent,parent),(short,longA,parent,parent),
        (longA,short,parent,parent),(longA,longB,parent,anotherParent)] {
        backend.nodes.removeAll();backend.deleteRequests.removeAll();backend.onDelete=nil;backend.onUpload=nil;backend.onWrapper=nil
        let source=try format.managedFileMoveLayout(name:old,parentId:from)
        let target=try format.managedFileMoveLayout(name:new,parentId:to)
        backend.directory(source.parentPath);backend.directory(target.parentPath)
        if let wrapper=source.wrapperPath,let sidecar=source.namePath,let bytes=source.expectedNameBytes {
            backend.directory(wrapper);backend.file(sidecar,bytes)
        }
        backend.file(source.contentPath,data,tag:"\"accepted-source\"")
        let proof=try await format.captureManagedFileMoveProof(oldName:old,oldParentId:from,
            expectedSourcePath:source.contentPath,expectedSourceETag:"\"accepted-source\"",newName:new,newParentId:to)
        let plan=try format.makeManagedFileMovePlan(operationId:UUID().uuidString,proof:proof)
        // Fault-inject the plan publication response; exact operation-specific
        // remote marker is recoverable without adopting generic file bytes.
        backend.onUpload={path in if path==plan.transactionPath{throw URLError(.networkConnectionLost)}}
        let acquired=try await format.reserveManagedFileMovePlan(plan)
        backend.onUpload=nil
        let receipt=try JSONDecoder().decode(ManagedMovePlanReceipt.self,from:JSONEncoder().encode(acquired))
        try await format.reserveManagedMoveTargetWrapper(receipt)
        let nameTag=try await format.publishManagedMoveTargetName(receipt)
        let contentTag=try await format.publishManagedMoveTargetContent(receipt,targetNameETag:nameTag)
        try check(backend.nodes[source.contentPath]?.data==data && backend.nodes[target.contentPath]?.data==data,
            "Source must remain until durable exact target receipt")
        try check(try await format.verifyManagedMoveTarget(receipt,targetNameETag:nameTag,targetContentETag:contentTag),"Verified target receipt")
        // Size-equivalent replacement must fail the exact revision/hash check.
        let targetNode=backend.nodes[target.contentPath]
        backend.file(target.contentPath,Data(repeating:1,count:data.count),tag:"\"external\"")
        try await reject("Changed target must retain original source") {
            try await format.deleteManagedMoveSourceContents(receipt,targetNameETag:nameTag,targetContentETag:contentTag)
        }
        try check(backend.nodes[source.contentPath]?.data==data,"No source delete on changed target")
        backend.nodes[target.contentPath]=targetNode
        try await format.deleteManagedMoveSourceContents(receipt,targetNameETag:nameTag,targetContentETag:contentTag)
        try check(backend.nodes[source.contentPath]==nil,"Conditional accepted source removal")
        try await format.cleanupManagedMoveSource(receipt,allowSidecarDelete:true)
        // Providers differ in how exact absence is reported after parent
        // wrapper removal. Permission/network errors are never absence.
        backend.resourceFailures[source.contentPath] = .permissionDenied
        try await reject("Permission failure must not confirm source absence") {
            try await format.finishManagedMovePlan(receipt,targetNameETag:nameTag,targetContentETag:contentTag)
        }
        backend.resourceFailures[source.contentPath] = .networkError("Fixture absence probe offline")
        try await reject("Network failure must retain transaction marker") {
            try await format.finishManagedMovePlan(receipt,targetNameETag:nameTag,targetContentETag:contentTag)
        }
        try check(backend.nodes[plan.transactionPath] != nil && backend.nodes[target.contentPath]?.data==data,
                  "Unknown absence may not retire operation proof or delete target")
        backend.resourceFailures[source.contentPath] = .notFound
        if let wrapper=source.wrapperPath {backend.resourceFailures[wrapper] = .serverError(statusCode:404,message:"Exact wrapper missing")}
        try await format.cleanupManagedMoveSource(receipt,allowSidecarDelete:false)
        try await format.finishManagedMovePlan(receipt,targetNameETag:nameTag,targetContentETag:contentTag)
        backend.resourceFailures.removeAll()
        try check(backend.nodes[target.contentPath]?.data==data && backend.nodes[plan.transactionPath]==nil &&
            (source.wrapperPath==nil || backend.nodes[source.wrapperPath!]==nil),"Clean source wrapper and external plan, exact target bytes retained")
        if let name=target.namePath {try check(backend.nodes[name]?.data==target.expectedNameBytes,"Target sidecar exact")}
    }
    // Unknown destination publication cannot authorize source removal.
    reset()
    backend.permitMovePhases=true
    let target=try format.managedFileMoveLayout(name:short,parentId:parent)
    let payloadRoot=FileManager.default.temporaryDirectory.appendingPathComponent("managed-move-payload-test-"+UUID().uuidString,isDirectory:true)
    defer {try? FileManager.default.removeItem(at:payloadRoot)}
    let op2=UUID().uuidString
    let retainedURL=try CryptomatorFormat.prepareManagedMoveCiphertextDirectory(root:payloadRoot,operationId:op2)
    let proof2=try await format.captureManagedFileMoveProof(oldName:longA,oldParentId:parent,
        expectedSourcePath:path,expectedSourceETag:"\"source\"",newName:short,newParentId:parent,retainedCiphertextURL:retainedURL)
    guard let retained=proof2.retainedCiphertextSnapshot else{throw MoveProofFailure.assertion("Missing immutable ciphertext")}
    try check(try format.verifyManagedMoveCiphertextSnapshot(retained),"Retained ciphertext identity and hash")
    let plan2=try format.makeManagedFileMovePlan(operationId:op2,proof:proof2)
    let receipt2=try await format.reserveManagedFileMovePlan(plan2)
    try await format.reserveManagedMoveTargetWrapper(receipt2)
    backend.onUpload={received in if received==target.contentPath {throw URLError(.networkConnectionLost)}}
    try await reject("Destination response lost: retain both and exact plan; do not infer receipt by byte equality") {
        _=try await format.publishManagedMoveTargetContent(receipt2,targetNameETag:nil)
    }
    backend.onUpload=nil
    try await reject("Unknown occupied destination cannot be republished") {
        _=try await format.publishManagedMoveTargetContent(receipt2,targetNameETag:nil)
    }
    try check(backend.nodes[path]?.data==data && backend.nodes[target.contentPath]?.data==data &&
        backend.nodes[plan2.transactionPath] != nil && backend.deleteRequests.isEmpty,"Unknown destination retained both versions and plan")
    try check(try format.verifyManagedMoveCiphertextSnapshot(retained),"Unknown destination retains operation-owned ciphertext")
    try check(FileManager.default.fileExists(atPath:retained.path),"Unknown phase must not auto-remove payload")
    try check(CryptomatorFormat.canAllocateManagedMoveCiphertext(size:4096,availableBytes:4096+32*1024*1024) &&
        !CryptomatorFormat.canAllocateManagedMoveCiphertext(size:4096,availableBytes:4095+32*1024*1024),"Exact disk budget boundary")
    // A fully confirmed operation can release only its own exact immutable file.
    reset();backend.permitMovePhases=true
    let op3=UUID().uuidString,retained3=try CryptomatorFormat.prepareManagedMoveCiphertextDirectory(root:payloadRoot,operationId:op3)
    let proof3=try await format.captureManagedFileMoveProof(oldName:longA,oldParentId:parent,expectedSourcePath:path,
        expectedSourceETag:"\"source\"",newName:short,newParentId:parent,retainedCiphertextURL:retained3)
    guard let snapshot3=proof3.retainedCiphertextSnapshot else{throw MoveProofFailure.assertion("Missing confirmed payload")}
    // Crash between atomic publication and SQL proof insertion: existing
    // operation payload may be reused only after re-reading the pinned source.
    let recovered3=try await format.captureManagedFileMoveProof(oldName:longA,oldParentId:parent,expectedSourcePath:path,
        expectedSourceETag:"\"source\"",newName:short,newParentId:parent,retainedCiphertextURL:retained3)
    try check(recovered3.retainedCiphertextSnapshot==snapshot3,"Exact local ciphertext reused without rewriting its inode")
    let wrong=try CryptomatorFormat.prepareManagedMoveCiphertextDirectory(root:payloadRoot,operationId:UUID().uuidString)
    try Data(repeating:99,count:data.count).write(to:wrong)
    try FileManager.default.setAttributes([.posixPermissions:0o600],ofItemAtPath:wrong.path)
    try await reject("Different existing payload must never be adopted or overwritten") {
        _=try await format.captureManagedFileMoveProof(oldName:longA,oldParentId:parent,expectedSourcePath:path,
            expectedSourceETag:"\"source\"",newName:short,newParentId:parent,retainedCiphertextURL:wrong)
    }
    try check(try Data(contentsOf:wrong)==Data(repeating:99,count:data.count),"Foreign bytes remain untouched")
    let r3=try await format.reserveManagedFileMovePlan(format.makeManagedFileMovePlan(operationId:op3,proof:proof3))
    try await format.reserveManagedMoveTargetWrapper(r3)
    let t3=try await format.publishManagedMoveTargetContent(r3,targetNameETag:nil)
    try await format.deleteManagedMoveSourceContents(r3,targetNameETag:nil,targetContentETag:t3)
    try await format.cleanupManagedMoveSource(r3,allowSidecarDelete:true)
    try await format.finishManagedMovePlan(r3,targetNameETag:nil,targetContentETag:t3)
    try check(try format.verifyManagedMoveCiphertextSnapshot(snapshot3),"Snapshot still exists after remote finish; local receipt must commit first")
    try format.releaseManagedMoveCiphertextSnapshot(snapshot3)
    try format.releaseManagedMoveCiphertextSnapshot(snapshot3)
    try check(!FileManager.default.fileExists(atPath:snapshot3.path),"Exact release idempotent")
    // Mutating an old retained fixture invalidates both publication and cleanup
    // authority; the file remains available for diagnosis, not auto-unlinked.
    try Data(repeating:17,count:Int(retained.size)).write(to:retainedURL)
    try await reject("Changed ciphertext witness cannot be cleaned") {try format.releaseManagedMoveCiphertextSnapshot(retained)}
    try check(FileManager.default.fileExists(atPath:retained.path),"Changed local file preserved")
    print("MANAGED MOVE RETAINED PAYLOAD PASS immutable hash/stat, existing-file refusal, unknown retained, exact post-finish release, tamper and disk-budget protection")
    print("MANAGED FILE MOVE PHASE PASS four layouts, cross-parent, lost plan response, exact receipt, target conflict, content-first source cleanup, unknown destination retains both")



}
