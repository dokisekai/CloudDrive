import Foundation
import FileProvider
import UniformTypeIdentifiers
@testable import CloudDriveFileProvider
@testable import CloudDriveCore
@testable import CloudDriveSync
import CloudDriveVFS
import CloudDriveContracts
import CloudDrivePersistence

private enum ActualDirectoryAcceptanceFailure: Error {
    case assertion(String)
    case staleValidation
}

/// Uses the real VFS, journal and legacy worker installed in the disposable
/// fixture. The adapter supplies the very same admission called by App/Finder.
func runActualDirectoryAcceptanceRegression(
    app: VirtualFileSystem,
    provider: EncryptedVFSProvider,
    database: VFSDatabase,
    sync: SyncManager,
    service: SyncService,
    storage: StorageClient,
    format: CryptomatorFormat,
    physicalRoot: String,
    fixtureRoot: URL,
    preserveParent: String,
    acceptDeletion: (VirtualFileItem, @escaping (VirtualFileItem) throws -> Void) async throws -> Bool
) async throws {
    func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw ActualDirectoryAcceptanceFailure.assertion(message) }
    }
    func directory(_ name: String, under parent: String) async throws -> VirtualFileItem {
        let item = try await provider.createDirectory(name: name, parentId: parent)
        try sync.updateMetadataPersistent(FileMetadata(fileId: item.id, name: item.name, parentId: parent,
            isDirectory: true, syncStatus: .synced, remotePath: item.remotePath))
        return item
    }
    let source = fixtureRoot.appendingPathComponent("directory-child-accepted-" + UUID().uuidString)
    let cleartext = Data("real accepted directory child payload".utf8)
    try cleartext.write(to: source)
    func file(_ name: String, under parent: String) throws -> CreatedFileAcceptance {
        let path = try app.resolveFileDestination(name: name, parentId: parent, rootStoragePath: physicalRoot)
        return try app.withNamespaceCreateAcceptance(parentId: parent, name: name, isDirectory: false) {
            try sync.withJournalCommit {
                let owner = try database.selectFileCreateKey(canonicalId: path.fileId, parentId: parent, name: name, remotePath: path.remotePath)
                return try sync.acceptCreatedFile(payloadURL: source, objectId: owner, parentId: parent, name: name,
                    remotePath: path.remotePath, size: Int64(cleartext.count), acceptedModifiedAt: Date(), isExcluded: false)
            }
        }
    }
    let top = try await directory("settled-tree", under: preserveParent)
    let nested = try await directory("nested-level", under: top.id)
    let deep = try await directory("deeper-level", under: nested.id)
    let child = try file("child.bin", under: deep.id)
    let mixedFile = try file("selected-beside-tree.bin", under: preserveParent)
    guard let topEntry = top.remotePath, let nestedEntry = nested.remotePath, let deepEntry = deep.remotePath,
          let childPath = child.metadata.remotePath, let mixedPath = mixedFile.metadata.remotePath else {
        throw ActualDirectoryAcceptanceFailure.assertion("Directory fixture lacks physical addresses")
    }
    let topStable = try database.stableItemIdentifier(for: top.id)
    guard let exactPending = try sync.queue.itemsForFilePersistent(fileId: child.metadata.fileId).first else {
        throw ActualDirectoryAcceptanceFailure.assertion("Missing unclaimed nested upload")
    }
    let pendingPayload = try Data(contentsOf: URL(fileURLWithPath: child.metadata.localPath!))
    var declinedPendingChild = false
    do { _ = try await acceptDeletion(top) { _ in throw ActualDirectoryAcceptanceFailure.staleValidation } }
    catch ActualDirectoryAcceptanceFailure.staleValidation { declinedPendingChild = true }
    let stillPending = try sync.queue.itemsForFilePersistent(fileId: child.metadata.fileId).first
    try require(declinedPendingChild && stillPending?.id == exactPending.id
                && (try database.getDirectory(id: top.id)) != nil
                && (try Data(contentsOf: URL(fileURLWithPath: child.metadata.localPath!))) == pendingPayload
                && (try sync.queue.itemsForFilePersistent(fileId: top.id)).isEmpty,
                "A stale parent delete must not cancel, rewrite or hide a pending child")
    _ = await service.processQueueAsync()
    _ = try await provider.listDirectory(directoryId: preserveParent, forceRefresh: true)
    for item in [top, nested, deep] { _ = try await provider.listDirectory(directoryId: item.id, forceRefresh: true) }
    guard let current = try provider.getItem(id: top.id),
          let mixed = try provider.getItem(id: mixedFile.metadata.fileId) else {
        throw ActualDirectoryAcceptanceFailure.assertion("Settled tree and selected file must be live before admission")
    }
    var requiredRecursive = false
    do { _ = try await app.tryAcceptSettledDirectoryDeletion(current, recursive: false) { _ in } }
    catch is DirectoryDeleteRequiresRecursive { requiredRecursive = true }
    try require(requiredRecursive && (try sync.queue.itemsForFilePersistent(fileId: top.id)).isEmpty,
                "A nonrecursive directory callback must not enqueue a nonempty tree")
    var rejectedStale = false
    do { _ = try await acceptDeletion(current) { _ in throw ActualDirectoryAcceptanceFailure.staleValidation } }
    catch ActualDirectoryAcceptanceFailure.staleValidation { rejectedStale = true }
    try require(rejectedStale && (try sync.queue.itemsForFilePersistent(fileId: top.id)).isEmpty
                && (try database.stableItemIdentifier(for: top.id)) == topStable,
                "The real entry's stale version validation must run before any durable admission")
    // Diagnostic assertions are based on the actual generated layout, not
    // an idealized in-memory backend pretending all entries are present.
    let physicalChildren = [top.id:nestedEntry, nested.id:deepEntry, deep.id:childPath]
    for node in [top, nested, deep] {
        guard let wrapper = node.remotePath, let child = physicalChildren[node.id] else {
            throw ActualDirectoryAcceptanceFailure.assertion("fixture missing expected exact directory member")
        }
        let parentContent = try format.getDirPath(dirId: format.dirIdData(from: node.parentId))
        let content = try format.getDirPath(dirId: format.dirIdData(from: node.id))
        let canonical = try format.getDirectoryRemotePath(name: node.name, parentDirId: format.dirIdData(from: node.parentId))
        let physical = try await storage.listDirectoryPhysicalMetadata(path: content)
        let wrapperContents = try await storage.listDirectoryPhysicalMetadata(path: wrapper)
        try require(canonical.remotePath == wrapper && (wrapper as NSString).deletingLastPathComponent == parentContent
                    && Set(physical.map(\.path)) == Set([content + "/dirid.c9r", child])
                    && Set(wrapperContents.map(\.path)) == Set([wrapper + "/dir.c9r"]),
                    "Actual fixture's \(node.name) physical membership/layout mismatch: content actual=\(physical.map(\.path)) expected=\([content + "/dirid.c9r", child]), wrapper actual=\(wrapperContents.map(\.path)) expected=\(wrapper + "/dir.c9r")")
        let plain = fixtureRoot.appendingPathComponent("diag-dirid-" + UUID().uuidString)
        let backupPath = content + "/dirid.c9r"
        guard let backupRevision = try await storage.currentResource(path: backupPath)?.etag else {
            throw ActualDirectoryAcceptanceFailure.assertion("Actual fixture has no exact dirid backup revision for \(node.name)")
        }
        let delivered = try await format.downloadFile(remotePath: backupPath, to: plain, expectedETag: backupRevision)
        try require(ContentRevision.sameStrongETag(delivered, backupRevision)
                    && (try Data(contentsOf: plain)) == format.dirIdData(from: node.id),
                    "Actual fixture's encrypted dirid backup/revision failed for \(node.name)")
        let ptr = fixtureRoot.appendingPathComponent("diag-pointer-" + UUID().uuidString)
        let ptrPath = wrapper + "/dir.c9r"
        guard let ptrTag = try await storage.currentResource(path: ptrPath)?.etag else {
            throw ActualDirectoryAcceptanceFailure.assertion("Actual fixture has no exact pointer revision for \(node.name)")
        }
        let ptrDelivered = try await storage.downloadFile(path: ptrPath, to: ptr, expectedETag: ptrTag) { _ in }
        try require(ContentRevision.sameStrongETag(ptrDelivered, ptrTag) && (try Data(contentsOf: ptr)) == format.dirIdData(from: node.id),
                    "Actual fixture's raw pointer/revision failed for \(node.name)")
    }
    let confirmedMeta = try sync.getMetadataPersistent(fileId: child.metadata.fileId)
    let confirmedRemote = try await storage.currentResource(path: childPath)
    try require(ContentRevision.sameStrongETag(confirmedRemote?.etag, confirmedMeta?.etag ?? confirmedMeta?.remoteETag),
                "Actual fixture's nested child current revision differs from its accepted baseline")
    print("LEGACY DIRECTORY PROOF CONTROL PASS actual canonical layouts, exact memberships, raw pointers, encrypted backups and accepted child revision")
    let accepted = try await acceptDeletion(current) { exact in
        guard exact.id == top.id, exact.remotePath == topEntry, exact.parentId == preserveParent, exact.name == top.name else {
            throw ActualDirectoryAcceptanceFailure.staleValidation
        }
    }
    try require(accepted
                && (try !database.listChildren(parentId: preserveParent).contains { $0.id == top.id })
                && (try database.listChildren(parentId: preserveParent).contains { $0.id == mixed.id }),
                "Accepted snapshot hides exactly the directory selection, not the independent file selection")
    let queued = try sync.queue.itemsForFilePersistent(fileId: top.id)
    try require(queued.count == 1 && queued.first?.sourceStableId == topStable,
                "Directory deletion is durably queued with exact stable owner before returning")
    var refusedPrematureRecreate = false
    do { _ = try await provider.createDirectory(name: top.name, parentId: preserveParent) }
    catch let error as StorageError { refusedPrematureRecreate = error.statusCode == 423 }
    try require(refusedPrematureRecreate, "A direct remote mkdir cannot bypass the pending deletion's canonical path barrier")
    try await app.delete(itemId: mixed.id) // One independent selected item, not atomic with directory acceptance.
    let topStillBeforeWorker = try await storage.exists(path: topEntry)
    try require(topStillBeforeWorker, "Local acceptance must not claim remote physical deletion")
    _ = await service.processQueueAsync()
    let contentPaths = try [top, nested, deep].map { try format.getDirPath(dirId: format.dirIdData(from: $0.id)) }
    for path in [topEntry, nestedEntry, deepEntry, childPath, mixedPath] + contentPaths {
        let exists = try await storage.exists(path: path)
        try require(!exists, "Accepted directory workflow must confirm remote physical absence: \(path)")
    }
    try require((try sync.queue.itemsForFilePersistent(fileId: top.id)).isEmpty
                && (try sync.queue.itemsForFilePersistent(fileId: mixed.id)).isEmpty,
                "Independent mixed selections both reach exact confirmation")
    let recreated = try await directory(top.name, under: preserveParent)
    let newStable = try database.stableItemIdentifier(for: recreated.id)
    try require(recreated.remotePath == topEntry && recreated.id != top.id && newStable != topStable,
                "Same-name recreation can reuse canonical path, never directory ID or stable identity")
    let newChild = try file("new-after-recreate.bin", under: recreated.id)
    _ = await service.processQueueAsync()
    guard let newPath = newChild.metadata.remotePath else { throw ActualDirectoryAcceptanceFailure.assertion("Missing recreation path") }
    let output = fixtureRoot.appendingPathComponent("new-directory-child-verified")
    _ = try await format.downloadFile(remotePath: newPath, to: output, expectedETag: nil)
    try require(try Data(contentsOf: output) == cleartext, "Replacement directory's distinct child remains usable after old proof retired")
    print("LEGACY DIRECTORY PASS settled root+two levels, pending child preserved, stale snapshot rejected, mixed items confirmed, recreated same name with distinct ID")
}

/// An already-claimed PUT calls the supplied hook after entering transport but
/// before its response. The actual journal, not a manually inserted row,
/// permits both that predecessor and a nested queued mkdir under the old root.
func runActualPendingDirectoryAcceptanceRegression(
    app: VirtualFileSystem, provider: EncryptedVFSProvider, database: VFSDatabase,
    sync: SyncManager, service: SyncService, storage: StorageClient, format: CryptomatorFormat,
    physicalRoot: String, fixtureRoot: URL, preserveParent: String,
    observeDispatchedPut: (String, @escaping () async throws -> Void) -> Void
) async throws {
    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw ActualDirectoryAcceptanceFailure.assertion(message) }
    }
    let name = "pending-tree-recreate"
    let old = try await provider.createDirectory(name:name,parentId:preserveParent)
    try sync.updateMetadataPersistent(FileMetadata(fileId:old.id,name:name,parentId:preserveParent,isDirectory:true,syncStatus:.synced,remotePath:old.remotePath))
    guard let oldEntry=old.remotePath else { throw ActualDirectoryAcceptanceFailure.assertion("Missing old root entry") }
    let oldHash=try format.getDirPath(dirId:format.dirIdData(from:old.id))
    let oldStable=try database.stableItemIdentifier(for:old.id)
    func acceptFile(_ name:String,parent:String,data:Data) throws -> CreatedFileAcceptance {
        let src=fixtureRoot.appendingPathComponent("directory-volatile-" + UUID().uuidString)
        try data.write(to:src)
        let dest=try app.resolveFileDestination(name:name,parentId:parent,rootStoragePath:physicalRoot)
        return try app.withNamespaceCreateAcceptance(parentId:parent,name:name,isDirectory:false) {
            try sync.withJournalCommit {
                let id=try database.selectFileCreateKey(canonicalId:dest.fileId,parentId:parent,name:name,remotePath:dest.remotePath)
                return try sync.acceptCreatedFile(payloadURL:src,objectId:id,parentId:parent,name:name,remotePath:dest.remotePath,
                    size:Int64(data.count),acceptedModifiedAt:Date(),isExcluded:false)
            }
        }
    }
    let oldPayload=Data("prior directory's accepted active input".utf8)
    let oldChild=try acceptFile("old-in-flight.bin",parent:old.id,data:oldPayload)
    guard let oldChildPath=oldChild.metadata.remotePath,
          let oldNested=try app.tryAcceptDirectoryTimelineCreate(name:"old-pending-mkdir",parentId:old.id),
          let oldNestedPath=oldNested.remotePath else {throw ActualDirectoryAcceptanceFailure.assertion("Missing exact pending child or nested mkdir")}
    let nestedHash=try format.getDirPath(dirId:format.dirIdData(from:oldNested.id))
    let oldNestedFile=try acceptFile("under-pending-mkdir.bin",parent:oldNested.id,data:oldPayload)
    guard let oldNestedFilePath=oldNestedFile.metadata.remotePath else {throw ActualDirectoryAcceptanceFailure.assertion("Missing pending grandchild path")}
    let replacementBytes=Data("independent same-name root's retained child".utf8)
    var replacement:VirtualFileItem?
    var replacementChild:CreatedFileAcceptance?
    observeDispatchedPut(oldChildPath) {
        let claimed=try sync.queue.itemsForFilePersistent(fileId:oldChild.metadata.fileId)
        try require(claimed.contains {$0.id==oldChild.legacyItemId && $0.startedAt != nil},
                    "Old directory child was not actually claimed when user accepted deletion")
        guard let current=try provider.getItem(id:old.id) else { throw ActualDirectoryAcceptanceFailure.assertion("Old root vanished before admission") }
        let accepted=try await app.tryAcceptSettledDirectoryDeletion(current,recursive:true) { item in
            guard item.id==old.id,item.remotePath==oldEntry else {throw ActualDirectoryAcceptanceFailure.staleValidation}
        }
        try require(accepted && (try database.isHiddenDirectoryDeleteEntry(old.id))
                    && (try database.isHiddenDirectoryDeleteEntry(oldChild.metadata.fileId))
                    && (try database.isHiddenDirectoryDeleteEntry(oldNested.id))
                    && (try database.isHiddenDirectoryDeleteEntry(oldNestedFile.metadata.fileId)),
                    "Accepted delete must hide every exact old projected member")
        guard let next=try app.tryAcceptDirectoryTimelineCreate(name:name,parentId:preserveParent),
              let nextPath=next.remotePath else {throw ActualDirectoryAcceptanceFailure.assertion("New same-name root did not accept before old receipt")}
        let newStable=try database.stableItemIdentifier(for:next.id)
        try require(nextPath==oldEntry && next.id != old.id && newStable != oldStable,
                    "Tentative replacement may share only the canonical path, never the old identity")
        let retry=try app.tryAcceptDirectoryTimelineCreate(name:name,parentId:preserveParent,requestedStableId:newStable)
        try require(retry?.id==next.id && (try sync.queue.itemsForFilePersistent(fileId:next.id)).count==1,
                    "Exact pending mkdir retry must preserve the same accepted UUID and op")
        let nextChild=try acceptFile("new-root-child.bin",parent:next.id,data:replacementBytes)
        let currentPointer=try Data(contentsOf:URL(fileURLWithPath:oldEntry+"/dir.c9r"))
        let newChildPremature=try await storage.exists(path:nextChild.metadata.remotePath ?? "")
        try require(currentPointer==format.dirIdData(from:old.id) && !newChildPremature
                    && (try database.listChildren(parentId:preserveParent).filter {$0.name==name}.map(\.id)) == [next.id],
                    "Old remote pointer must remain while only the independent new local root is visible")
        replacement=next;replacementChild=nextChild
    }
    _=await service.processQueueAsync()
    guard let replacement,let replacementChild,let replacementPath=replacementChild.metadata.remotePath else {
        throw ActualDirectoryAcceptanceFailure.assertion("Actual predecessor dispatch did not reach durable directory acceptance")
    }
    let ids=[old.id,oldChild.metadata.fileId,oldNested.id,oldNestedFile.metadata.fileId,replacement.id,replacementChild.metadata.fileId]
    for id in ids {
        let remaining=try sync.queue.itemsForFilePersistent(fileId:id)
        try require(remaining.isEmpty,"Directory timeline did not converge; pending=\(remaining.map {$0.lastError ?? "none"})")
    }
    for path in [oldHash,oldChildPath,oldNestedPath,nestedHash,oldNestedFilePath] {
        let exists=try await storage.exists(path:path)
        try require(!exists,"Old directory/member physical address remains after confirmed retirement")
    }
    let finalPointer=try Data(contentsOf:URL(fileURLWithPath:oldEntry+"/dir.c9r"))
    let output=fixtureRoot.appendingPathComponent("pending-directory-replacement-clear")
    _=try await format.downloadFile(remotePath:replacementPath,to:output,expectedETag:nil)
    try require(finalPointer==format.dirIdData(from:replacement.id) && (try Data(contentsOf:output))==replacementBytes
                && (try database.getDirectory(id:old.id))==nil,
                "New root pointer and plaintext must survive final predecessor/delete receipts, with old owner gone")
    // Real rmdir path: a newly accepted nested mkdir can be deleted while
    // its own parent is pending and its last visible file is already hidden
    // by an exact earlier accepted DELETE. Keep that prior authority intact.
    let blocker=try acceptFile("nested-rmdir-blocker.bin",parent:preserveParent,data:Data("claimed blocker".utf8))
    guard let blockerPath=blocker.metadata.remotePath,
          let pendingParent=try app.tryAcceptDirectoryTimelineCreate(name:"pending-rmdir-parent",parentId:preserveParent),
          let pendingDir=try app.tryAcceptDirectoryTimelineCreate(name:"pending-rmdir-child",parentId:pendingParent.id),
          let dirPath=pendingDir.remotePath,
          let pendingLeaf=try app.tryAcceptDirectoryTimelineCreate(name:"pending-rmdir-leaf",parentId:pendingDir.id),
          let leafPath=pendingLeaf.remotePath else {throw ActualDirectoryAcceptanceFailure.assertion("Missing nested pending mkdir fixture")}
    let pendingFile=try acceptFile("pending-rmdir-file.bin",parent:pendingLeaf.id,data:Data("retire exactly this child".utf8))
    guard let filePath=pendingFile.metadata.remotePath else {throw ActualDirectoryAcceptanceFailure.assertion("Missing nested pending file path")}
    var nestedAccepted=false
    observeDispatchedPut(blockerPath) {
        guard let child=try provider.getItem(id:pendingFile.metadata.fileId),let directory=try provider.getItem(id:pendingDir.id),
              let leaf=try provider.getItem(id:pendingLeaf.id) else {throw ActualDirectoryAcceptanceFailure.assertion("Pending nested rmdir fixture vanished")}
        try require(try app.tryAcceptOverlappingFileDelete(child){_ in},"File delete must be accepted before logical rmdir")
        let leafAccepted=try await app.tryAcceptSettledDirectoryDeletion(leaf,recursive:false){_ in}
        try require(leafAccepted,"Inner rmdir must be accepted before enclosing rmdir")
        nestedAccepted=try await app.tryAcceptSettledDirectoryDeletion(directory,recursive:false){_ in}
        try require(nestedAccepted && (try database.isHiddenDirectoryDeleteEntry(pendingDir.id)),"Pending nested rmdir with only a hidden child must be durably accepted without waiting for parent upload")
    }
    _=await service.processQueueAsync()
    let directoryExists=try await storage.exists(path:dirPath),fileExists=try await storage.exists(path:filePath)
    let parentExists=try await storage.exists(path:pendingParent.remotePath ?? ""),leafExists=try await storage.exists(path:leafPath)
    try require(nestedAccepted && !directoryExists && !fileExists && !leafExists && parentExists && (try sync.queue.itemsForFilePersistent(fileId:pendingDir.id)).isEmpty,"Exact pending nested directory deletion must retire child and directory while preserving parent")
    print("LEGACY PENDING DIRECTORY PASS claimed old child + queued nested mkdir, hidden exact permits, same-name replacement queued before receipt, exact old absence and new bytes")
}

/// Actual transport-backed directory MOVE: a queued child edit survives its
/// ancestor's journal-first relocation, and a later child remains under the
/// same hashed content address. The independent plain file selection is not
/// bundled into a fake atomic folder operation.
func runActualDirectoryMoveRegression(
    app: VirtualFileSystem, provider: EncryptedVFSProvider, database: VFSDatabase,
    sync: SyncManager, service: SyncService, storage: StorageClient, format: CryptomatorFormat,
    physicalRoot: String, fixtureRoot: URL, origin: String, destination: String,
    observeDispatchedPut: (String, @escaping () async throws -> Void) -> Void,
    omitMoveReceiptForPath:(String)->Void,
    stageReplacement: (VirtualFileItem, String, String) throws -> Void
) async throws {
    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw ActualDirectoryAcceptanceFailure.assertion(message) }
    }
    func directory(_ name: String, _ parent: String) async throws -> VirtualFileItem {
        let item=try await provider.createDirectory(name:name,parentId:parent)
        try sync.updateMetadataPersistent(FileMetadata(fileId:item.id,name:item.name,parentId:parent,isDirectory:true,syncStatus:.synced,remotePath:item.remotePath))
        return item
    }
    func acceptFile(_ name:String, _ parent:String, _ data:String) throws -> CreatedFileAcceptance {
        let payload=fixtureRoot.appendingPathComponent("move-child-"+UUID().uuidString)
        try Data(data.utf8).write(to:payload)
        let target=try app.resolveFileDestination(name:name,parentId:parent,rootStoragePath:physicalRoot)
        return try app.withNamespaceCreateAcceptance(parentId:parent,name:name,isDirectory:false) {
            try sync.withJournalCommit {
                try sync.acceptCreatedFile(payloadURL:payload,objectId:target.fileId,parentId:parent,name:name,
                    remotePath:target.remotePath,size:Int64(data.utf8.count),acceptedModifiedAt:Date(),isExcluded:false)
            }
        }
    }
    let folder=try await directory("move-origin-folder",origin)
    let nested=try await directory("nested-content",folder.id)
    let original=try acceptFile("editable-child.bin",nested.id,"original child")
    let unrelated=try acceptFile("other-selected-file.bin",origin,"independent file selection")
    _=await service.processQueueAsync()
    guard let oldEntry=folder.remotePath,let nestedEntry=nested.remotePath,
          let originalEntry=original.metadata.remotePath,let unrelatedEntry=unrelated.metadata.remotePath,
          let child=try provider.getItem(id:original.metadata.fileId) else {
        throw ActualDirectoryAcceptanceFailure.assertion("Missing exact settled MOVE fixture members")
    }
    let rootID=try database.stableItemIdentifier(for:folder.id)
    let nestedID=try database.stableItemIdentifier(for:nested.id)
    let childID=try database.stableItemIdentifier(for:child.id)
    let contentAddress=try format.getDirPath(dirId:format.dirIdData(from:folder.id))
    let nestedAddress=try format.getDirPath(dirId:format.dirIdData(from:nested.id))
    try stageReplacement(child,originalEntry,"older edit before directory MOVE")
    let earlier=try sync.queue.itemsForFilePersistent(fileId:child.id)
    try require(earlier.count==1 && earlier.first?.startedAt==nil,"Fixture requires an earlier queued immutable edit")
    var staleMoveRefused=false
    do {
        _=try await app.moveItemValidatingDirectory(itemId:folder.id,newParentId:destination,newName:"invalid-stale-rename") { _ in
            throw ActualDirectoryAcceptanceFailure.staleValidation
        }
    } catch ActualDirectoryAcceptanceFailure.staleValidation {staleMoveRefused=true}
    try require(staleMoveRefused && (try sync.queue.itemsForFilePersistent(fileId:folder.id)).isEmpty
                && (try database.getDirectory(id:folder.id))?.remotePath==oldEntry,
                "Stale Finder/App directory version must be rejected under the lease before projecting or queuing")
    let projected=try await app.moveItem(itemId:folder.id,newParentId:destination,newName:"move-destination-folder")
    let rootQueue=try sync.queue.itemsForFilePersistent(fileId:folder.id)
    let intent=try rootQueue.first.flatMap {try service.acceptedDirectoryMove(item:$0)}
    try require(rootQueue.count==1 && intent?.deferredSourceProof==true && intent?.sourceBaseline==nil && intent?.sourcePredecessor==nil,
                "Settled directory MOVE must be durably accepted before remote physical proof")
    // A storage-only host must defer this exact accepted directory MOVE
    // before it claims or consumes retry budget, not starve the unlocked
    // extension with an ineligible lease.
    if let queued=rootQueue.first {
        let saved=service.activeVFS
        service.activeVFS=nil
        var deferred=false
        do { _=try service.queuedNamespaceAdmission(queued) }
        catch {deferred=true}
        service.activeVFS=saved
        try require(deferred,"Host without the encrypted VFS must defer the accepted directory MOVE before claim")
        let unchanged=try sync.queue.itemsForFilePersistent(fileId:folder.id)
        try require(unchanged.count==1 && unchanged[0].startedAt==nil && unchanged[0].retryCount==queued.retryCount,
                    "Ineligible consumer must not consume directory MOVE retry budget")
    }
    guard let targetEntry=projected.remotePath else {throw ActualDirectoryAcceptanceFailure.assertion("Missing pending MOVE destination")}
    let oldPointerBefore=try Data(contentsOf:URL(fileURLWithPath:oldEntry+"/dir.c9r"))
    let targetPremature=try await storage.exists(path:targetEntry)
    try require(projected.id==folder.id && projected.syncStatus == .pendingMove && projected.parentId==destination
                && oldPointerBefore==format.dirIdData(from:folder.id) && !targetPremature
                && (try database.stableItemIdentifier(for:folder.id))==rootID,
                "Queued MOVE projects the same stable root before remote pointer transport")
    try require((try database.getDirectory(id:nested.id))?.remotePath==nestedEntry
                && (try database.getFile(id:child.id))?.remotePath==originalEntry,
                "Root projection must not alter descendant paths or UUIDs")
    var blockedOldSlot=false
    do { _=try await provider.createDirectory(name:folder.name,parentId:origin) }
    catch let e as StorageError {blockedOldSlot=e.statusCode==423}
    try require(blockedOldSlot,"A transport-level create cannot bypass the old root's retained MOVE slot")
    let oldList=try await provider.listDirectory(directoryId:origin,forceRefresh:true)
    let newList=try await provider.listDirectory(directoryId:destination,forceRefresh:true)
    try require(!oldList.contains(where:{$0.id==folder.id})
                && newList.filter({$0.id==folder.id}).first?.syncStatus == .pendingMove,
                "Stale remote listing must not resurrect old icon or promote the new directory before confirmation")
    let newChild=try acceptFile("child-after-projection.bin",folder.id,"new edit after directory MOVE")
    let fileMove=try await app.moveItem(itemId:unrelated.metadata.fileId,newParentId:destination,newName:"independent-moved-file.bin")
    guard let newChildEntry=newChild.metadata.remotePath,let fileMoveEntry=fileMove.remotePath else {
        throw ActualDirectoryAcceptanceFailure.assertion("Missing separate mixed selection target paths")
    }
    _=await service.processQueueAsync()
    let stableRootAfter=try database.stableItemIdentifier(for:folder.id)
    let stableNestedAfter=try database.stableItemIdentifier(for:nested.id)
    let stableChildAfter=try database.stableItemIdentifier(for:child.id)
    try require(stableRootAfter==rootID && stableNestedAfter==nestedID && stableChildAfter==childID,
                "Directory MOVE must preserve every accepted stable identity")
    let oldPresent=try await storage.exists(path:oldEntry)
    let independentOldPresent=try await storage.exists(path:unrelatedEntry)
    let contentPresent=try await storage.exists(path:contentAddress)
    let nestedPresent=try await storage.exists(path:nestedAddress)
    try require(!oldPresent && !independentOldPresent && contentPresent && nestedPresent
                && (try Data(contentsOf:URL(fileURLWithPath:targetEntry+"/dir.c9r")))==format.dirIdData(from:folder.id),
                "Only exact source pointer wrappers disappear, while both hashed directories and the destination UUID survive")
    for (remote,expected) in [(originalEntry,"older edit before directory MOVE"),
                              (newChildEntry,"new edit after directory MOVE"),(fileMoveEntry,"independent file selection")] {
        let out=fixtureRoot.appendingPathComponent("move-decrypted-"+UUID().uuidString)
        _=try await format.downloadFile(remotePath:remote,to:out,expectedETag:nil)
        try require((try Data(contentsOf:out))==Data(expected.utf8),"Directory MOVE/independent selection must preserve accepted bytes")
    }
    for id in [folder.id,child.id,newChild.metadata.fileId,unrelated.metadata.fileId] {
        let pending=try sync.queue.itemsForFilePersistent(fileId:id)
        try require(pending.isEmpty,"Directory MOVE test queue did not drain: \(pending.map {$0.lastError ?? "none"})")
    }
    let recreated=try await provider.createDirectory(name:folder.name,parentId:origin)
    try require(recreated.remotePath==oldEntry && recreated.id != folder.id,
                "Old folder slot can be recreated only after the pointer move is proven")
    // Same-name replacement at an actively retained source-out slot must
    // queue behind the actual MOVE receipt, not poll for a free spelling.
    let moveOut=try await directory("pending-move-out-source-name",origin)
    guard let retainedSlot=moveOut.remotePath else {throw ActualDirectoryAcceptanceFailure.assertion("Missing old MOVE-out slot")}
    let firstChild=try acceptFile("kept-in-moved-owner.bin",moveOut.id,"old moving owner")
    _=await service.processQueueAsync()
    let moveOutProjected=try await app.moveItem(itemId:moveOut.id,newParentId:destination,newName:"actual-move-out-destination")
    guard let newOwner=try app.tryAcceptDirectoryTimelineCreate(name:moveOut.name,parentId:origin),
          let retainedChildPath=firstChild.metadata.remotePath,let destinationPath=moveOutProjected.remotePath else {
        throw ActualDirectoryAcceptanceFailure.assertion("Missing exact MOVE-out successor admission")
    }
    let newSlotChild=try acceptFile("same-name-new-owner.bin",newOwner.id,"new source-slot owner")
    let held=try Data(contentsOf:URL(fileURLWithPath:retainedSlot+"/dir.c9r"))
    try require(newOwner.id != moveOut.id && newOwner.remotePath==retainedSlot && held==format.dirIdData(from:moveOut.id),
                "Successor may be locally accepted at a pending MOVE-out slot and must leave the original remote pointer untouched")
    _=await service.processQueueAsync()
    guard let newSlotChildPath=newSlotChild.metadata.remotePath else {throw ActualDirectoryAcceptanceFailure.assertion("Missing successor child path")}
    let movedPointer=try Data(contentsOf:URL(fileURLWithPath:destinationPath+"/dir.c9r"))
    let replacedPointer=try Data(contentsOf:URL(fileURLWithPath:retainedSlot+"/dir.c9r"))
    try require(movedPointer==format.dirIdData(from:moveOut.id) && replacedPointer==format.dirIdData(from:newOwner.id),
                "Only the exact MOVE-out receipt may release its old canonical slot to the independently accepted new UUID")
    for (path,expected) in [(retainedChildPath,"old moving owner"),(newSlotChildPath,"new source-slot owner")] {
        let out=fixtureRoot.appendingPathComponent("source-slot-bytes-"+UUID().uuidString)
        _=try await format.downloadFile(remotePath:path,to:out,expectedETag:nil)
        try require((try Data(contentsOf:out))==Data(expected.utf8),"Same-name MOVE-out successor must not mix old and new content addresses")
    }
    let returning=try await directory("return-to-first-slot",origin)
    let returnStable=try database.stableItemIdentifier(for:returning.id)
    let deeper=try await directory("nested-move-protection",returning.id)
    let deepest=try await directory("level-three",deeper.id)
    let returnChild=try acceptFile("survives-repeated-move.bin",deepest.id,"same root across two pending moves")
    let independent=try acceptFile("independent-mixed-source.bin",origin,"independent item")
    _=await service.processQueueAsync()
    guard let pathA=returning.remotePath,let returnChildPath=returnChild.metadata.remotePath else {
        throw ActualDirectoryAcceptanceFailure.assertion("Missing return MOVE original path")
    }
    let thirdParent=try await directory("relocation-third-parent",origin)
    let previewCaps:NSFileProviderItemCapabilities=[.allowsReading,.allowsContentEnumerating,.allowsAddingSubItems,
        .allowsWriting,.allowsRenaming,.allowsReparenting,.allowsDeleting,.allowsTrashing]
    let writes:NSFileProviderItemCapabilities=[.allowsWriting,.allowsAddingSubItems,.allowsRenaming,.allowsReparenting,.allowsDeleting,.allowsTrashing]
    func deny(_ description:String,_ operation:()async throws->Void) async throws {
        do {
            try await operation()
            throw ActualDirectoryAcceptanceFailure.assertion(description)
        } catch CocoaError.fileWriteNoPermission {}
    }
    func interaction(_ id:String,_ parent:String,_ name:String?)async throws->VirtualFileItem {
        try await app.moveItemValidatingDirectory(itemId:id,newParentId:parent,newName:name){current in
            try require(current.id==id,"Interactive MOVE must preserve owner under the admission lease")
        }
    }
    func presentation(_ item:VirtualFileItem)throws->FileProviderItem {
        FileProviderItem(identifier:NSFileProviderItemIdentifier(try database.stableItemIdentifier(for:item.id)),
            parentIdentifier:NSFileProviderItemIdentifier(item.parentId),filename:item.name,
            contentType:item.isDirectory ? .folder:.data,capabilities:previewCaps,isEncrypted:true,
            cacheManager:app.cacheManager,syncManager:sync,resolvedFileId:item.id)
    }
    var previous=returning
    let moves=[(destination,"temporary-slot-B"),(origin,returning.name),(thirdParent.id,"temporary-slot-C"),
               (destination,"temporary-slot-B"),(thirdParent.id,"temporary-slot-C"),(origin,returning.name),
               (destination,"temporary-slot-B"),(origin,returning.name)]
    for (index,next) in moves.enumerated() {
        let current=try await interaction(returning.id,next.0,next.1)
        guard let pendingRow=try sync.queue.itemsForFilePersistent(fileId:returning.id).first,let path=current.remotePath else {
            throw ActualDirectoryAcceptanceFailure.assertion("Missing durable directory MOVE")
        }
        try require(current.id==returning.id && current.syncStatus == .pendingMove &&
                    (try database.stableItemIdentifier(for:current.id))==returnStable,
                    "Each repeated directory MOVE must preserve identity")
        let lockedRoot=try presentation(current)
        try require(lockedRoot.capabilities.contains(.allowsReading) && lockedRoot.capabilities.intersection(writes).isEmpty &&
                    lockedRoot.userInfo?["transferProtected.inherited"] as? Bool == true,
                    "Moving root must be strictly read-only, including rename/reparent")
        for id in [deeper.id,deepest.id,returnChild.metadata.fileId] {
            guard let member=try app.getItem(id:id) else {throw ActualDirectoryAcceptanceFailure.assertion("Missing nested member")}
            let locked=try presentation(member)
            try require(locked.capabilities.contains(.allowsReading) && locked.capabilities.intersection(writes).isEmpty,
                        "Every descendant inherits the root's read-only capabilities")
            try await deny("Descendant writable during MOVE"){_=try provider.requireInteractiveMutationWritable(id)}
        }
        try await deny("Second root move was accepted before confirmation"){_=try await interaction(returning.id,previous.parentId,previous.name)}
        try await deny("Child moved twice when selected with root"){_=try await interaction(deeper.id,destination,"blocked-child")}
        try await deny("Nested file moved out"){_=try await interaction(returnChild.metadata.fileId,origin,"blocked-leaf")}
        try await deny("Root deletion bypassed lock"){_=try await app.acceptVaultDeletion(current,recursive:true){_ in}}
        try await deny("New child admitted under moving root"){_=try app.tryAcceptDirectoryTimelineCreate(name:"blocked-finder-child",parentId:deepest.id,protectPendingMoves:true)}
        try await deny("Old source slot reused before confirmation"){try provider.requireInteractiveMoveSlotWritable(parentId:previous.parentId,name:previous.name)}
        try await deny("Destination slot reused before confirmation"){try provider.requireInteractiveMoveSlotWritable(parentId:current.parentId,name:current.name)}
        try await deny("Case-equivalent old source slot reused"){try provider.requireInteractiveMoveSlotWritable(parentId:previous.parentId,name:previous.name.uppercased())}
        try provider.requireInteractiveMoveSlotWritable(parentId:origin,name:"independent-unrelated-slot")
        if index==0 {
            // Mixed selection: a separate file is an independent transaction.
            let mixed=try await interaction(independent.metadata.fileId,destination,"independent-mixed-target.bin")
            try require(mixed.syncStatus == .pendingMove && (try sync.queue.itemsForFilePersistent(fileId:independent.metadata.fileId)).count==1,
                        "Independent mixed file must accept its own MOVE while folder is locked")
            sync.queue.updateItem(id:pendingRow.id,retryCount:1,lastError:"Indeterminate test response")
            try await deny("Unknown outcome unlocked root"){_=try await interaction(returning.id,origin,returning.name)}
            sync.queue.updateItem(id:pendingRow.id,retryCount:0,lastError:nil)
        }
        _=await service.processQueueAsync()
        try require((try sync.queue.itemsForFilePersistent(fileId:returning.id)).isEmpty,"Exact directory receipt must clear queue")
        _=try provider.requireInteractiveMutationWritable(returning.id)
        _=try provider.requireInteractiveMutationWritable(returnChild.metadata.fileId)
        try provider.requireInteractiveMoveSlotWritable(parentId:previous.parentId,name:previous.name)
        guard let settled=try app.getItem(id:returning.id),let priorPath=previous.remotePath else {throw ActualDirectoryAcceptanceFailure.assertion("Missing confirmed owner")}
        let unlocked=try presentation(settled)
        try require(unlocked.capabilities.contains(.allowsWriting) && unlocked.capabilities.contains(.allowsRenaming)
                    && unlocked.itemVersion.metadataVersion != lockedRoot.itemVersion.metadataVersion,
                    "Confirmation must refresh root permissions")
        guard let child=try app.getItem(id:returnChild.metadata.fileId) else {throw ActualDirectoryAcceptanceFailure.assertion("Missing confirmed child")}
        try require((try presentation(child)).capabilities.contains(.allowsWriting),"Confirmation must unlock nested file")
        let pointer=try Data(contentsOf:URL(fileURLWithPath:path+"/dir.c9r"))
        let oldAbsent=try await !storage.exists(path:priorPath)
        try require(pointer==format.dirIdData(from:returning.id) && oldAbsent,
                    "Exactly correct destination pointer and absent old entrance")
        previous=settled
    }
    let returnOutput=fixtureRoot.appendingPathComponent("repeat-move-child-decrypted")
    _=try await format.downloadFile(remotePath:returnChildPath,to:returnOutput,expectedETag:nil)
    try require(previous.remotePath==pathA && (try Data(contentsOf:returnOutput))==Data("same root across two pending moves".utf8),
                "Eight confirmed moves must keep unchanged deep descendant content")
    print("STRICT DIRECTORY MOVE PASS eight confirmed moves, root and three-level subtree read-only, old/new slots protected, mixed independent file")
    // A file's actual queue must keep Finder read-only until its MOVE is
    // remotely confirmed. Then repeated moves must preserve one identity and bytes.
    let file=try acceptFile("repeat-file-A.bin",origin,"stable bytes through repeated file moves")
    let owner=file.metadata.fileId
    let ownerStable=try database.stableItemIdentifier(for:owner)
    var previousPath=file.metadata.remotePath!
    for (parent,name) in [(destination,"repeat-file-B.bin"),(thirdParent.id,"repeat-file-C.bin"),(origin,"repeat-file-A.bin"),(destination,"repeat-file-B.bin")] {
        guard let prior=try app.getItem(id:owner) else {throw ActualDirectoryAcceptanceFailure.assertion("Missing repeated file owner")}
        let current=try await interaction(owner,parent,name)
        guard let path=current.remotePath else {throw ActualDirectoryAcceptanceFailure.assertion("Missing file move destination")}
        try require(current.id==owner && current.syncStatus == .pendingMove && (try database.stableItemIdentifier(for:owner))==ownerStable,
                    "Accepted repeated file MOVE must preserve exact stable owner")
        do {
            try sync.requireTransferWritable(owner)
            throw ActualDirectoryAcceptanceFailure.assertion("In-flight file MOVE allowed an interactive write")
        } catch CocoaError.fileWriteNoPermission {}
        do {
            _=try await app.acceptVaultDeletion(current,recursive:false){_ in}
            throw ActualDirectoryAcceptanceFailure.assertion("Finder file delete bypassed pending MOVE protection")
        } catch CocoaError.fileWriteNoPermission {}
        if var stale=try sync.getMetadataPersistent(fileId:owner) {
            let exact=stale
            stale.syncStatus = .synced
            try sync.updateMetadataPersistent(stale)
            defer {try? sync.updateMetadataPersistent(exact)}
            do {
                try sync.requireTransferWritable(owner)
                throw ActualDirectoryAcceptanceFailure.assertion("Stale synced status bypassed durable MOVE protection")
            } catch CocoaError.fileWriteNoPermission {}
        }
        try await deny("Second file MOVE before confirmation"){_=try await interaction(owner,prior.parentId,prior.name)}
        try await deny("Old file slot reused before confirmation"){try provider.requireInteractiveMoveSlotWritable(parentId:prior.parentId,name:prior.name)}
        try await deny("Case-equivalent source file slot reused"){try provider.requireInteractiveMoveSlotWritable(parentId:prior.parentId,name:prior.name.uppercased())}
        try await deny("Target file slot reused before confirmation"){try provider.requireInteractiveMoveSlotWritable(parentId:parent,name:name)}
        let lockedFile=FileProviderItem(identifier:NSFileProviderItemIdentifier(ownerStable),parentIdentifier:NSFileProviderItemIdentifier(parent),
            filename:name,contentType:.data,capabilities:previewCaps,isEncrypted:true,cacheManager:app.cacheManager,syncManager:sync,resolvedFileId:owner)
        try require(lockedFile.capabilities.contains(.allowsReading) && !lockedFile.capabilities.contains(.allowsWriting) &&
                    !lockedFile.capabilities.contains(.allowsDeleting) && !lockedFile.capabilities.contains(.allowsRenaming) &&
                    !lockedFile.capabilities.contains(.allowsReparenting),"Finder must lock the moving file until the receipt")
        _=await service.processQueueAsync()
        try sync.requireTransferWritable(owner)
        let output=fixtureRoot.appendingPathComponent("repeat-file-"+UUID().uuidString)
        _=try await format.downloadFile(remotePath:path,to:output,expectedETag:nil)
        try require((try Data(contentsOf:output))==Data("stable bytes through repeated file moves".utf8) &&
                    (try sync.queue.itemsForFilePersistent(fileId:owner)).isEmpty,"Confirmed file MOVE must preserve bytes and release its lock")
        if previousPath != path {try require(try await !storage.exists(path:previousPath),"Confirmed old file path must be absent")}
        previousPath=path
    }
    print("REPEATED FILE MOVE PASS four sequential confirmed moves, stable identity, Finder lock and decrypted contents")
    // Native mixed selection is delivered per item. Two disjoint directories
    // and two independent files can accept concurrently; a delayed one must
    // not hold the other roots' permissions or mutate its children twice.
    let batchOne=try await directory("batch-folder-one",origin)
    let batchTwo=try await directory("batch-folder-two",origin)
    let batchNested=try await directory("batch-nested",batchTwo.id)
    let batchChild=try acceptFile("batch-child.bin",batchNested.id,"batch child content")
    let batchFileOne=try acceptFile("batch-file-one.bin",origin,"one")
    let batchFileTwo=try acceptFile("batch-file-two.bin",origin,"two")
    _=await service.processQueueAsync()
    let batchItems=[batchOne.id,batchTwo.id,batchFileOne.metadata.fileId,batchFileTwo.metadata.fileId]
    var batchSources=[String:String]()
    var batchTargets=[String:String]()
    var batchStable=[String:String]()
    for id in batchItems {
        guard let before=try app.getItem(id:id),let source=before.remotePath else {throw ActualDirectoryAcceptanceFailure.assertion("Missing mixed batch source")}
        batchSources[id]=source;batchStable[id]=try database.stableItemIdentifier(for:id)
        let after=try await interaction(id,destination,before.name)
        guard let path=after.remotePath else {throw ActualDirectoryAcceptanceFailure.assertion("Missing mixed batch target")}
        batchTargets[id]=path
        try await deny("Batch member must be read-only before confirmation"){_=try provider.requireInteractiveMutationWritable(id)}
    }
    guard let held=try sync.queue.itemsForFilePersistent(fileId:batchTwo.id).first else {throw ActualDirectoryAcceptanceFailure.assertion("Missing independent delayed MOVE")}
    try sync.queue.recordFailure(id:held.id,message:"Fixture pre-dispatch delay",conflict:false,nextAttemptAt:Date().addingTimeInterval(3600))
    _=await service.processQueueAsync()
    for id in batchItems where id != batchTwo.id {
        try require((try sync.queue.itemsForFilePersistent(fileId:id)).isEmpty,"Delayed batch peer cannot hold unrelated operations")
        _=try provider.requireInteractiveMutationWritable(id)
        guard let source=batchSources[id],let target=batchTargets[id] else {throw ActualDirectoryAcceptanceFailure.assertion("Missing batch path evidence")}
        let sourceAbsent=try await !storage.exists(path:source),targetPresent=try await storage.exists(path:target)
        try require(sourceAbsent && targetPresent && (try database.stableItemIdentifier(for:id))==batchStable[id],
                    "Each confirmed batch peer has exact remote source absence and matching owner")
    }
    try await deny("Delayed root must remain locked"){_=try provider.requireInteractiveMutationWritable(batchTwo.id)}
    try await deny("Delayed descendant must remain locked"){_=try provider.requireInteractiveMutationWritable(batchChild.metadata.fileId)}
    sync.queue.retryFailedOperations()
    _=await service.processQueueAsync()
    _=try provider.requireInteractiveMutationWritable(batchTwo.id)
    _=try provider.requireInteractiveMutationWritable(batchChild.metadata.fileId)
    guard let heldSource=batchSources[batchTwo.id],let heldTarget=batchTargets[batchTwo.id],let childPath=batchChild.metadata.remotePath else {
        throw ActualDirectoryAcceptanceFailure.assertion("Missing delayed batch proof")
    }
    let heldSourceAbsent=try await !storage.exists(path:heldSource),heldTargetPresent=try await storage.exists(path:heldTarget)
    let childOutput=fixtureRoot.appendingPathComponent("batch-delayed-child-decrypted")
    _=try await format.downloadFile(remotePath:childPath,to:childOutput,expectedETag:nil)
    try require(heldSourceAbsent && heldTargetPresent && (try Data(contentsOf:childOutput))==Data("batch child content".utf8)
                && (try sync.queue.itemsForFilePersistent(fileId:batchTwo.id)).isEmpty,
                "Delayed MOVE unlocks only after its own exact remote confirmation; child unchanged")
    print("STRICT MIXED MOVE PASS two folders and two files; one delayed, three independently confirmed and unlocked")
    // Positive counterpart to the artificial foreground-lock negative:
    // hold an actual claimed child request on its network lane, while the
    // independent local acceptance lane captures it as an exact predecessor.
    let activeFolder=try await directory("move-while-child-put-claimed",origin)
    let activeChild=try acceptFile("genuinely-claimed-child.bin",activeFolder.id,"claimed PUT bytes survive folder move")
    guard let activePath=activeChild.metadata.remotePath,let activeSource=activeFolder.remotePath else {
        throw ActualDirectoryAcceptanceFailure.assertion("Missing physical path for claimed-transfer MOVE")
    }
    var duringTransport:VirtualFileItem?
    observeDispatchedPut(activePath) {
        let queue=try sync.queue.itemsForFilePersistent(fileId:activeChild.metadata.fileId)
        try require(queue.contains{$0.id==activeChild.legacyItemId && $0.startedAt != nil},"Child PUT must actually be claimed at folder MOVE time")
        let accepted=try await app.moveItem(itemId:activeFolder.id,newParentId:destination,newName:"claimed-child-moved-root")
        guard let acceptedTarget=accepted.remotePath else {throw ActualDirectoryAcceptanceFailure.assertion("Missing queued destination during claimed request")}
        let targetExists=try await storage.exists(path:acceptedTarget)
        let sourceExists=try await storage.exists(path:activeSource)
        try require(accepted.syncStatus == .pendingMove && !targetExists && sourceExists,
                    "Worker-only lock must allow exact local folder acceptance but cannot bypass the earlier request")
        duringTransport=accepted
    }
    _=await service.processQueueAsync()
    guard let activeMoved=duringTransport,let activeMovedPath=activeMoved.remotePath else {
        throw ActualDirectoryAcceptanceFailure.assertion("Folder MOVE never accepted during actual in-flight child PUT")
    }
    let activeOldPresent=try await storage.exists(path:activeSource)
    let activeOutput=fixtureRoot.appendingPathComponent("claimed-child-after-folder-move")
    _=try await format.downloadFile(remotePath:activePath,to:activeOutput,expectedETag:nil)
    try require(!activeOldPresent && (try Data(contentsOf:URL(fileURLWithPath:activeMovedPath+"/dir.c9r")))==format.dirIdData(from:activeFolder.id)
                && (try Data(contentsOf:activeOutput))==Data("claimed PUT bytes survive folder move".utf8)
                && (try sync.queue.itemsForFilePersistent(fileId:activeFolder.id)).isEmpty,
                "Actual claimed predecessor must finish, then MOVE commits exact original UUID without changing child bytes")
    // A normal short canonical file created before its first PUT must also
    // accept a rename while an unrelated worker owns the consumer lease.
    let blocker=try acceptFile("unrelated-worker-blocker.bin",origin,"independent claimed upload")
    let shortPending=try acceptFile("pending-ordinary-rename.bin",origin,"queued ordinary rename payload")
    guard let blockerPath=blocker.metadata.remotePath,let shortSource=shortPending.metadata.remotePath else {
        throw ActualDirectoryAcceptanceFailure.assertion("Missing ordinary rename test paths")
    }
    let shortID=shortPending.metadata.fileId
    let shortStable=try database.stableItemIdentifier(for:shortID)
    omitMoveReceiptForPath(shortSource)
    var shortMoved:VirtualFileItem?
    observeDispatchedPut(blockerPath) {
        let blockerQueue=try sync.queue.itemsForFilePersistent(fileId:blocker.metadata.fileId)
        let pendingQueue=try sync.queue.itemsForFilePersistent(fileId:shortID)
        try require(blockerQueue.contains{$0.startedAt != nil} && pendingQueue.contains{$0.id==shortPending.legacyItemId && $0.startedAt==nil},"Require actual unrelated claim and not-yet-sent short upload")
        let moved=try await app.moveItem(itemId:shortID,newParentId:origin,newName:"pending-ordinary-renamed.bin")
        try require(moved.id==shortID && moved.syncStatus == .pendingMove && (try database.stableItemIdentifier(for:moved.id))==shortStable,"Ordinary queued rename must retain stable owner without a vault-wide consumer lease")
        shortMoved=moved
    }
    _=await service.processQueueAsync()
    guard let shortTarget=shortMoved?.remotePath else {throw ActualDirectoryAcceptanceFailure.assertion("Pending ordinary rename was not accepted under unrelated claim")}
    let shortOutput=fixtureRoot.appendingPathComponent("pending-ordinary-rename-decrypted")
    let shortSourceExists=try await storage.exists(path:shortSource)
    _=try await format.downloadFile(remotePath:shortTarget,to:shortOutput,expectedETag:nil)
    try require(!shortSourceExists && (try Data(contentsOf:shortOutput))==Data("queued ordinary rename payload".utf8) && (try sync.queue.itemsForFilePersistent(fileId:shortID)).isEmpty,"Ordinary pre-dispatch rename with missing MOVE ETag must converge by exact predecessor hash and retire its old path")
    guard let currentTag=try await storage.currentResource(path:shortTarget)?.etag else {throw ActualDirectoryAcceptanceFailure.assertion("MOVE target revision unavailable")}
    let clear="queued ordinary rename payload"
    let correctDigest=try await format.verifyCleartextDigest(remotePath:shortTarget,expectedETag:currentTag,cleartextSize:Int64(clear.utf8.count),sha256:ContentRevision.digest(clear))
    let wrongDigest=try await format.verifyCleartextDigest(remotePath:shortTarget,expectedETag:currentTag,cleartextSize:Int64(clear.utf8.count),sha256:ContentRevision.digest("unrelated content"))
    try require(correctDigest && !wrongDigest,"Pinned remote decryption must match the exact SHA-256, not merely ETag or size")
    print("LEGACY DIRECTORY MOVE PASS pending nested replace, later child, mixed independent file, unchanged UUID/hash, exact pointer confirmation, same-name successor after MOVE-out receipt, eight confirmed strict-lock moves across three parents, acceptance during actual claimed child PUT")
}

/// Queued folder MOVE-in/out during a subsequent parent delete. No mock
/// deletion receipts: all checks observe actual conditional backend changes.
func runActualDirectoryMoveDeltaRegression(
    app: VirtualFileSystem, provider: EncryptedVFSProvider, database: VFSDatabase,
    sync: SyncManager, service: SyncService, storage: StorageClient, format: CryptomatorFormat,
    physicalRoot: String, fixtureRoot: URL, origin: String, destination: String
) async throws {
    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw ActualDirectoryAcceptanceFailure.assertion(message) }
    }
    func directory(_ name:String,_ parent:String) async throws -> VirtualFileItem {
        let item=try await provider.createDirectory(name:name,parentId:parent)
        try sync.updateMetadataPersistent(FileMetadata(fileId:item.id,name:item.name,parentId:parent,isDirectory:true,syncStatus:.synced,remotePath:item.remotePath))
        return item
    }
    func file(_ name:String,_ parent:String,_ body:String) throws -> CreatedFileAcceptance {
        let payload=fixtureRoot.appendingPathComponent("delta-child-"+UUID().uuidString)
        try Data(body.utf8).write(to:payload)
        let target=try app.resolveFileDestination(name:name,parentId:parent,rootStoragePath:physicalRoot)
        return try app.withNamespaceCreateAcceptance(parentId:parent,name:name,isDirectory:false) {
            try sync.withJournalCommit {
                try sync.acceptCreatedFile(payloadURL:payload,objectId:target.fileId,parentId:parent,name:name,
                    remotePath:target.remotePath,size:Int64(body.utf8.count),acceptedModifiedAt:Date(),isExcluded:false)
            }
        }
    }
    let deletingOldParent=try await directory("parent-deleted-after-move-out",origin)
    let movingOut=try await directory("move-out-from-deleted-parent",deletingOldParent.id)
    let movedOutLeaf=try file("payload-survives-parent-deletion.bin",movingOut.id,"moved out payload stays")
    let unrelated=try file("outside-unrelated.bin",destination,"independent outside bytes")
    _=await service.processQueueAsync()
    let escapingStable=try database.stableItemIdentifier(for:movingOut.id)
    let projectedOut=try await app.moveItem(itemId:movingOut.id,newParentId:destination,newName:"outside-approved-target")
    guard let outPath=projectedOut.remotePath,let oldOutPath=movingOut.remotePath,
          let oldParentPath=deletingOldParent.remotePath,let outLeafPath=movedOutLeaf.metadata.remotePath,
          let independentPath=unrelated.metadata.remotePath else {
        throw ActualDirectoryAcceptanceFailure.assertion("Missing exact MOVE-out fixture addresses")
    }
    let oldParentContent=try format.getDirPath(dirId:format.dirIdData(from:deletingOldParent.id))
    let escapedContent=try format.getDirPath(dirId:format.dirIdData(from:movingOut.id))
    let oldParentAccepted=try await app.tryAcceptSettledDirectoryDeletion(deletingOldParent,recursive:true) { _ in }
    try require(oldParentAccepted && (try database.isHiddenDirectoryDeleteEntry(deletingOldParent.id))
                && (try !database.isHiddenDirectoryDeleteEntry(movingOut.id)),
                "Parent DELETE captures known MOVE-out as an exact dependency, never as a member to hide or delete")
    let sourceStillBeforeReceipt=try await storage.exists(path:oldOutPath)
    try require(sourceStillBeforeReceipt,"Parent DELETE admission does not claim source MOVE or delete completed remotely")
    _=await service.processQueueAsync()
    let oldRootPresent=try await storage.exists(path:oldParentPath)
    let oldRootHashPresent=try await storage.exists(path:oldParentContent)
    let oldMovedSourcePresent=try await storage.exists(path:oldOutPath)
    let movedContentPresent=try await storage.exists(path:escapedContent)
    try require(!oldRootPresent && !oldRootHashPresent && !oldMovedSourcePresent && movedContentPresent
                && (try database.stableItemIdentifier(for:movingOut.id))==escapingStable
                && (try Data(contentsOf:URL(fileURLWithPath:outPath+"/dir.c9r")))==format.dirIdData(from:movingOut.id),
                "Move-out exact receipt must preserve destination UUID and content while removing old parent and pointer")

    let receiving=try await directory("parent-deleted-after-move-in",destination)
    let movingIn=try await directory("root-that-moves-into-deletion",origin)
    let movedInLeaf=try file("dest-delete-after-inbound.bin",movingIn.id,"incoming payload belongs to selected tree")
    _=await service.processQueueAsync()
    let projectedIn=try await app.moveItem(itemId:movingIn.id,newParentId:receiving.id,newName:"accepted-inbound-name")
    guard let inPath=projectedIn.remotePath,let oldInPath=movingIn.remotePath,
          let receivingPath=receiving.remotePath,let inLeafPath=movedInLeaf.metadata.remotePath else {
        throw ActualDirectoryAcceptanceFailure.assertion("Missing exact MOVE-in fixture addresses")
    }
    let receivingContent=try format.getDirPath(dirId:format.dirIdData(from:receiving.id))
    let inContent=try format.getDirPath(dirId:format.dirIdData(from:movingIn.id))
    let receivingAccepted=try await app.tryAcceptSettledDirectoryDeletion(receiving,recursive:true) { _ in }
    try require(receivingAccepted && (try database.isHiddenDirectoryDeleteEntry(movingIn.id))
                && (try database.isHiddenDirectoryDeleteEntry(movedInLeaf.metadata.fileId)),
                "Parent DELETE captures exact incoming projected ownership rather than canceling its earlier MOVE")
    _=await service.processQueueAsync()
    for path in [inPath,oldInPath,receivingPath,inLeafPath,receivingContent,inContent] {
        let exists=try await storage.exists(path:path)
        try require(!exists,"MOVE-in must settle its exact destination before the accepted parent DELETE proves absence")
    }
    for (path,text) in [(outLeafPath,"moved out payload stays"),(independentPath,"independent outside bytes")] {
        let out=fixtureRoot.appendingPathComponent("delta-proof-"+UUID().uuidString)
        _=try await format.downloadFile(remotePath:path,to:out,expectedETag:nil)
        try require((try Data(contentsOf:out))==Data(text.utf8),"MOVE delta receipts must not mutate independent retained bytes")
    }
    for id in [deletingOldParent.id,movingOut.id,receiving.id,movingIn.id] {
        let pending=try sync.queue.itemsForFilePersistent(fileId:id)
        try require(pending.isEmpty,"Pending MOVE delta directory timeline has not converged: \(pending.map {$0.lastError ?? "none"})")
    }
    print("LEGACY DIRECTORY MOVE DELTA PASS exact MOVE-out excludes escaped subtree; exact MOVE-in destination receipt precedes tree delete; outside bytes survive")
}

/// An already accepted delete is a predecessor, never another physical
/// member of a later recursive delete. Tests the actual VFS admission and
/// actual legacy worker with a gated, filesystem-backed encrypted fixture.
func runActualDirectoryExcludedOwnerRegression(
    app: VirtualFileSystem, provider: EncryptedVFSProvider, database: VFSDatabase,
    sync: SyncManager, service: SyncService, storage: StorageClient, format: CryptomatorFormat,
    physicalRoot: String, fixtureRoot: URL, origin: String, destination: String,
    observeDispatchedPut: @escaping (String, @escaping () async throws -> Void) -> Void,
    replace: @escaping (VirtualFileItem, Data) throws -> Void
) async throws {
    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw ActualDirectoryAcceptanceFailure.assertion(message) }
    }
    func directory(_ name: String, under parent: String) async throws -> VirtualFileItem {
        let item = try await provider.createDirectory(name: name, parentId: parent)
        try sync.updateMetadataPersistent(FileMetadata(fileId:item.id,name:name,parentId:parent,
            isDirectory:true,syncStatus:.synced,remotePath:item.remotePath))
        return item
    }
    func file(_ name: String, under parent: String, _ body: String) throws -> CreatedFileAcceptance {
        let payload = fixtureRoot.appendingPathComponent("excluded-owner-" + UUID().uuidString)
        try Data(body.utf8).write(to: payload)
        let target = try app.resolveFileDestination(name:name,parentId:parent,rootStoragePath:physicalRoot)
        return try app.withNamespaceCreateAcceptance(parentId:parent,name:name,isDirectory:false) {
            try sync.withJournalCommit {
                let id = try database.selectFileCreateKey(canonicalId:target.fileId,parentId:parent,name:name,remotePath:target.remotePath)
                return try sync.acceptCreatedFile(payloadURL:payload,objectId:id,parentId:parent,name:name,
                    remotePath:target.remotePath,size:Int64(body.utf8.count),acceptedModifiedAt:Date(),isExcluded:false)
            }
        }
    }
    let root = try await directory("parent-of-independent-deletes", under: origin)
    let mixedRoot = try await directory("another-selected-root", under: destination)
    let oldDirectory = try await directory("same-nested-slot", under: root.id)
    let oldNestedLeaf = try file("old-nested.bin",under:oldDirectory.id,"prior hidden subtree payload")
    let otherSelected = try file("mixed-root.bin",under:mixedRoot.id,"other selected root payload")
    let independent = try file("independent-D.bin",under:destination,"independent D remains")
    _ = await service.processQueueAsync()
    let oldNestedOwner = try database.resolveItemIdentifier(oldNestedLeaf.sourceStableId)
    guard try database.getFile(id:oldNestedOwner) != nil,
          try database.stableItemIdentifier(for:oldNestedOwner) == oldNestedLeaf.sourceStableId else {
        throw ActualDirectoryAcceptanceFailure.assertion("Missing exact stable prior nested file")
    }
    let oldA = try file("same-file.bin",under:root.id,"first A")
    guard let aPath = oldA.metadata.remotePath, let nestedPath = oldDirectory.remotePath,
          let independentPath = independent.metadata.remotePath,
          let oldNestedPath = oldNestedLeaf.metadata.remotePath,
          let otherSelectedPath = otherSelected.metadata.remotePath,
          let rootPath = root.remotePath, let mixedPath = mixedRoot.remotePath else {
        throw ActualDirectoryAcceptanceFailure.assertion("Missing exact excluded-owner fixture paths")
    }
    var acceptedIDs: [String] = []
    var acceptedPaths: [String] = []
    var observedBDispatchAfterA = false
    var observedBReplacementAfterFirstGeneration = false
    var admissionFailure: Error?
    var stage = "A claim"
    observeDispatchedPut(aPath) {
        do {
        let claimed = try sync.queue.itemsForFilePersistent(fileId:oldA.metadata.fileId)
        try require(claimed.contains { $0.id == oldA.legacyItemId && $0.startedAt != nil }, "A is not actually in flight")
        guard let a = try provider.getItem(id:oldA.metadata.fileId) else {
            throw ActualDirectoryAcceptanceFailure.assertion("Missing visible A during durable delete")
        }
        stage = "A DELETE"
        let acceptedA = try app.tryAcceptOverlappingFileDelete(a) { latest in
            guard latest.id == a.id else { throw ActualDirectoryAcceptanceFailure.staleValidation }
        }
        try require(acceptedA && (try database.isHiddenFileOwner(a.id)), "Claimed A was not independently accepted and hidden")
        stage = "old subtree DELETE"
        let acceptedDirectory = try await app.tryAcceptSettledDirectoryDeletion(oldDirectory,recursive:true) { _ in }
        try require(acceptedDirectory && (try database.isHiddenDirectoryDeleteEntry(oldNestedOwner)),
                    "Previously accepted directory did not hide its exact stable nested owner")
        stage = "B create"
        let b = try file("same-file.bin",under:root.id,"new B original")
        stage = "new subtree create"
        guard let bItem = try provider.getItem(id:b.metadata.fileId),
              let newDirectory = try app.tryAcceptDirectoryTimelineCreate(name:oldDirectory.name,parentId:root.id) else {
            throw ActualDirectoryAcceptanceFailure.assertion("Missing separate same-slot descendants")
        }
        try require(b.metadata.remotePath == aPath && b.metadata.fileId != a.id && b.sourceStableId != oldA.sourceStableId
                    && newDirectory.remotePath == nestedPath && newDirectory.id != oldDirectory.id,
                    "Same name may reuse the physical slot, but must allocate new logical ownership")
        stage = "B replacement"
        try replace(bItem,Data("new B later immutable generation".utf8))
        stage = "new subtree leaf create"
        let nextLeaf = try file("new-nested.bin",under:newDirectory.id,"replacement subtree payload")
        stage = "outer root DELETE"
        let rootAccepted = try await app.tryAcceptSettledDirectoryDeletion(root,recursive:true) { _ in }
        stage = "second root DELETE"
        let mixedAccepted = try await app.tryAcceptSettledDirectoryDeletion(mixedRoot,recursive:true) { _ in }
        try require(rootAccepted && mixedAccepted
                    && (try database.isHiddenDirectoryDeleteEntry(b.metadata.fileId))
                    && (try database.isHiddenDirectoryDeleteEntry(nextLeaf.metadata.fileId))
                    && (try !database.isHiddenFileOwner(independent.metadata.fileId)),
                    "Recursive delete must accept only visible new members and preserve independent D")
        let stillOldPointer = try Data(contentsOf:URL(fileURLWithPath:nestedPath+"/dir.c9r"))
        try require(stillOldPointer == format.dirIdData(from:oldDirectory.id),
                    "Local acceptance must not claim remote prior directory retirement")
        // The old and new files share a physical slot, so final absence
        // alone does not prove which owner the earlier DELETE targeted.
        observeDispatchedPut(aPath) {
            let slotWasAbsent = try await !storage.exists(path:aPath)
            let oldRows = try sync.queue.itemsForFilePersistent(fileId:oldA.metadata.fileId)
            try require(slotWasAbsent && oldRows.isEmpty && (try database.getFile(id:a.id)) == nil,
                        "First B PUT reached the shared slot before the exact old A delete receipt")
            observedBDispatchAfterA = true
            observeDispatchedPut(aPath) {
                let previous = fixtureRoot.appendingPathComponent("excluded-owner-first-B")
                _ = try await format.downloadFile(remotePath:aPath,to:previous,expectedETag:nil)
                try require((try Data(contentsOf:previous)) == Data("new B original".utf8),
                            "B replacement did not start from B's preceding immutable payload")
                observedBReplacementAfterFirstGeneration = true
            }
        }
        acceptedIDs = [b.metadata.fileId,newDirectory.id,nextLeaf.metadata.fileId]
        if let path = nextLeaf.metadata.remotePath { acceptedPaths = [path] }
        } catch {
            admissionFailure = error
            throw error
        }
    }
    _ = await service.processQueueAsync()
    if let admissionFailure {
        throw ActualDirectoryAcceptanceFailure.assertion("Excluded owner fixture stage \(stage): \(admissionFailure)")
    }
    try require(acceptedIDs.count == 3 && acceptedPaths.count == 1
                && observedBDispatchAfterA && observedBReplacementAfterFirstGeneration,
                "Actual A and B PUT ordering was not observed through nested acceptance")
    for id in [root.id,mixedRoot.id,oldDirectory.id,oldA.metadata.fileId,oldNestedLeaf.metadata.fileId,
               otherSelected.metadata.fileId] + acceptedIDs {
        let pending = try sync.queue.itemsForFilePersistent(fileId:id)
        try require(pending.isEmpty,"Excluded-owner timeline did not settle: \(pending.map {$0.lastError ?? "none"})")
    }
    for path in [rootPath,mixedPath,aPath,nestedPath,oldNestedPath,otherSelectedPath] + acceptedPaths {
        let exists = try await storage.exists(path:path)
        try require(!exists,"An exact selected prior or successor path survived recursive deletion")
    }
    let clear = fixtureRoot.appendingPathComponent("excluded-owner-independent-D")
    _ = try await format.downloadFile(remotePath:independentPath,to:clear,expectedETag:nil)
    try require((try Data(contentsOf:clear)) == Data("independent D remains".utf8), "Independent D was changed")
    print("LEGACY DIRECTORY EXCLUDED OWNER PASS claimed A→DELETE→same-name B edit→parent DELETE, prior nested delete and recreation, mixed roots, independent D")
}
