import Foundation
import CryptoKit
import CloudDriveContracts
import CloudDriveSupport

/// Read-only preflight and explicit phases for a durable file migration.
/// The caller MUST persist each intent and receipt before the next network
/// phase. This is not a multi-object atomic transaction.
public extension CryptomatorFormat {
    func managedFileMoveLayout(name: String, parentId: String) throws -> ManagedFileMoveLayout {
        let parent = dirIdData(from: parentId)
        let info = try getFileRemotePath(name: name, parentDirId: parent)
        return ManagedFileMoveLayout(parentId: parentId, name: name, parentPath: try getDirPath(dirId: parent),
            canonicalId: "file_" + info.encName, contentPath: info.remotePath,
            wrapperPath: info.shortenedDirPath,
            namePath: info.shortenedDirPath.map { $0 + "/name.c9s" },
            expectedNameBytes: info.isShortened ? Data(info.encName.utf8) : nil)
    }

    /// Derive paths from the same vault format, never from an opaque object ID.
    /// The expected source path and strong revision must come from the exact
    /// accepted generation. Hashing full source ciphertext is the conservative
    /// fallback for future ambiguous MOVE outcomes; do not infer target identity
    /// by its name, size, timestamp, or a newly observed target ETag alone.
    func captureManagedFileMoveProof(oldName: String, oldParentId: String,
        expectedSourcePath: String, expectedSourceETag: String, newName: String, newParentId: String, retainedCiphertextURL: URL? = nil) async throws -> ManagedFileMoveProof {
        let storage = managedMoveProofStorage
        let source = try managedFileMoveLayout(name: oldName, parentId: oldParentId)
        let target = try managedFileMoveLayout(name: newName, parentId: newParentId)
        guard source.contentPath == expectedSourcePath, source.contentPath != target.contentPath,
              (source.wrapperPath == nil || source.wrapperPath != target.wrapperPath),
              let expected = ContentRevision.canonicalStrongETag(expectedSourceETag) else {
            throw StorageError.serverError(statusCode: 412, message: "Invalid accepted file move layout or revision")
        }
        guard let content = try await storage.currentResource(path: source.contentPath), !content.isDirectory,
              content.contentLength >= 0, ContentRevision.sameStrongETag(content.etag, expected) else {
            throw StorageError.serverError(statusCode: 412, message: "Accepted file move source revision changed")
        }
        let nameTag = try await verifyManagedFileMoveName(storage: storage, layout: source)
        try await verifyManagedFileMoveTargetAbsent(storage: storage, target: target)
        var retainedTemp:URL?
        var existingRetained:ManagedMoveCiphertextSnapshot?
        let cipher:String
        defer { if let retainedTemp { try? FileManager.default.removeItem(at:retainedTemp) } }
        if let retained=retainedCiphertextURL {
            let directory=retained.deletingLastPathComponent()
            try ManagedMovePayloadFile.checkDirectory(directory)
            // Crash after exclusive local publication but before the move
            // journal commits: recover only an exact private existing file
            // by re-reading the original accepted remote revision below.
            if try ManagedMovePayloadFile.exists(retained) {
                existingRetained=try ManagedMovePayloadFile.witness(retained,expectedSize:content.contentLength)
            }
            let free=DiskSpaceHelper.currentDiskSpace(at:directory).availableBytes
            guard ManagedMovePayloadFile.canAllocate(size:content.contentLength,available:free) else {
                throw StorageError.serverError(statusCode:507,message:"Insufficient disk space for immutable managed MOVE ciphertext")
            }
            let temp=directory.appendingPathComponent(".capturing-"+UUID().uuidString)
            retainedTemp=temp
            let tag=try await storage.downloadFile(path:source.contentPath,to:temp,expectedETag:expected,maximumBytes:content.contentLength){_ in}
            guard ContentRevision.sameStrongETag(tag,expected) else {throw StorageError.serverError(statusCode:412,message:"Managed move ciphertext revision changed")}
            try ManagedMovePayloadFile.secureTemporary(temp)
            cipher=try ManagedMovePayloadFile.witness(temp,expectedSize:content.contentLength).sha256
            if let existingRetained,existingRetained.sha256 != cipher {
                throw StorageError.serverError(statusCode:412,message:"Existing managed MOVE ciphertext differs from the accepted pinned source")
            }
        } else {
            cipher=try await moveProofSHA256(storage:storage,path:source.contentPath,revision:expected,size:content.contentLength)
        }
        // Check the source layout again after potentially slow content read.
        // A matching snapshot is evidence, not an atomic lock across backends.
        guard let final = try await storage.currentResource(path: source.contentPath), !final.isDirectory,
              final.contentLength == content.contentLength, ContentRevision.sameStrongETag(final.etag, expected),
              try await verifyManagedFileMoveName(storage: storage, layout: source) == nameTag else {
            throw StorageError.serverError(statusCode: 412, message: "File move source changed during proof")
        }
        try await verifyManagedFileMoveTargetAbsent(storage: storage, target: target)
        var retainedSnapshot:ManagedMoveCiphertextSnapshot?
        if let existingRetained {
            guard try ManagedMovePayloadFile.verify(existingRetained) else {
                throw StorageError.fileSystemError("Existing managed MOVE ciphertext changed during recovery")
            }
            retainedSnapshot=existingRetained
        } else if let retained=retainedCiphertextURL,let temp=retainedTemp {
            retainedSnapshot=try ManagedMovePayloadFile.publish(temp,to:retained,size:content.contentLength,sha:cipher)
        }
        return ManagedFileMoveProof(source: source, target: target, contentETag: expected,
            contentSize: content.contentLength, sourceNameETag: nameTag, ciphertextSHA256: cipher, externalStageUnused: storage.externalCleanupStageUnused,
            retainedCiphertextSnapshot:retainedSnapshot)
    }

    private func verifyManagedFileMoveTargetAbsent(storage: StorageClient, target: ManagedFileMoveLayout) async throws {
        guard let parent = try await storage.currentResource(path: target.parentPath), parent.isDirectory else {
            throw StorageError.serverError(statusCode: 412, message: "File move target parent missing")
        }
        // Even a wrapper containing only name.c9s is not proof of ownership:
        // another client may be halfway through creating the target.
        let targetEntry = target.wrapperPath ?? target.contentPath
        guard try await storage.currentResource(path: targetEntry) == nil else {
            throw StorageError.serverError(statusCode: 412, message: "File move target already exists")
        }
    }

    private func verifyManagedFileMoveName(storage: StorageClient, layout: ManagedFileMoveLayout) async throws -> String? {
        guard let wrapper = layout.wrapperPath, let namePath = layout.namePath,
              let expected = layout.expectedNameBytes else { return nil }
        let entries = try await storage.listDirectoryPhysicalMetadata(path: wrapper)
        guard entries.count == 2, Set(entries.map(\.displayName)) == Set(["contents.c9r", "name.c9s"]),
              entries.allSatisfy({ !$0.isDirectory }),
              let name = try await storage.currentResource(path: namePath), !name.isDirectory,
              Int64(expected.count) == name.contentLength, expected.count <= 8192,
              let revision = ContentRevision.canonicalStrongETag(name.etag) else {
            throw StorageError.serverError(statusCode: 412, message: "Shortened file wrapper has missing, unrelated, or unversioned entries")
        }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("managed-move-name-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let delivered = try await storage.downloadFile(path: namePath, to: temp, expectedETag: revision,
            maximumBytes: Int64(expected.count)) { _ in }
        guard ContentRevision.sameStrongETag(delivered, revision), try Data(contentsOf: temp) == expected else {
            throw StorageError.serverError(statusCode: 412, message: "Shortened filename proof differs from accepted name")
        }
        return revision
    }

    private func moveProofSHA256(storage: StorageClient, path: String, revision: String, size: Int64) async throws -> String {
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("managed-move-proof-" + UUID().uuidString)
        guard ManagedMovePayloadFile.canAllocate(size:size,available:DiskSpaceHelper.currentDiskSpace(at:temp.deletingLastPathComponent()).availableBytes) else {
            throw StorageError.serverError(statusCode:507,message:"Insufficient disk space for managed MOVE verification")
        }
        defer { try? FileManager.default.removeItem(at: temp) }
        let delivered = try await storage.downloadFile(path: path, to: temp, expectedETag: revision, maximumBytes: size) { _ in }
        guard ContentRevision.sameStrongETag(delivered, revision) else {
            throw StorageError.serverError(statusCode: 412, message: "File move proof delivered wrong revision")
        }
        return try hashManagedMoveFile(temp, size: size)
    }

    private func hashManagedMoveFile(_ url: URL, size: Int64) throws -> String {
        let reader = try FileHandle(forReadingFrom: url)
        defer { try? reader.close() }
        var digest = SHA256(), count: Int64 = 0
        while true {
            try Task.checkCancellation()
            let bytes = try reader.read(upToCount: 1024 * 1024) ?? Data()
            if bytes.isEmpty { break }
            guard Int64(bytes.count) <= size - count else { throw StorageError.invalidOperation }
            count += Int64(bytes.count)
            digest.update(data: bytes)
        }
        guard count == size else { throw StorageError.invalidOperation }
        return digest.finalize().map { String(format: "%02x", $0) }.joined()
    }
}

public extension CryptomatorFormat {
    func makeManagedFileMovePlan(operationId:String, proof:ManagedFileMoveProof) throws -> ManagedFileMovePlan {
        let base=managedMoveProofBasePath
        guard UUID(uuidString:operationId) != nil, base != "/",
              try managedFileMoveLayout(name:proof.source.name,parentId:proof.source.parentId)==proof.source,
              try managedFileMoveLayout(name:proof.target.name,parentId:proof.target.parentId)==proof.target,
              proof.source.contentPath != proof.target.contentPath,
              proof.source.wrapperPath == nil || proof.source.wrapperPath != proof.target.wrapperPath,
              proof.contentSize >= 0, ContentRevision.canonicalStrongETag(proof.contentETag)==proof.contentETag,
              proof.ciphertextSHA256.count==64, proof.ciphertextSHA256.allSatisfy({$0.isHexDigit}),
              (proof.source.wrapperPath == nil && proof.sourceNameETag == nil) ||
                (proof.source.wrapperPath != nil && ContentRevision.canonicalStrongETag(proof.sourceNameETag) != nil) else {
            throw StorageError.invalidOperation
        }
        if let snapshot=proof.retainedCiphertextSnapshot {
            guard snapshot.size==proof.contentSize,snapshot.sha256==proof.ciphertextSHA256,
                  (snapshot.path as NSString).lastPathComponent=="ciphertext",
                  ((snapshot.path as NSString).deletingLastPathComponent as NSString).lastPathComponent==operationId else {
                throw StorageError.invalidOperation
            }
        }
        let parent=(base as NSString).deletingLastPathComponent
        let path=(parent=="/" ? "" : parent)+"/.clouddrive-transactions/"+ContentRevision.digest(base)
            + "/managed-file-move-"+ContentRevision.digest(proof.source.contentPath)
        return ManagedFileMovePlan(operationId:operationId,proof:proof,transactionPath:path)
    }

    private func managedPlanPayload(_ plan:ManagedFileMovePlan) throws -> Data {
        guard try makeManagedFileMovePlan(operationId:plan.operationId,proof:plan.proof)==plan else { throw StorageError.invalidOperation }
        let p=plan.proof
        // Do not place plaintext filenames or local identities in remote markers.
        return try JSONEncoder().encode(["managed-file-move-v1",plan.operationId,p.source.contentPath,p.target.contentPath,
            p.contentETag,String(p.contentSize),p.ciphertextSHA256,p.source.namePath ?? "",p.sourceNameETag ?? "",
            p.target.namePath ?? "",p.target.expectedNameBytes?.base64EncodedString() ?? "",
            p.source.expectedNameBytes?.base64EncodedString() ?? "",p.externalStageUnused == true ? "native-rmdir" : "verify-stage"])
    }

    private func requireManagedPlan(_ receipt:ManagedMovePlanReceipt) async throws {
        let storage=managedMoveProofStorage
        guard storage.supportsManagedFileMovePhases,
              ContentRevision.canonicalStrongETag(receipt.planETag)==receipt.planETag,
              try await storage.verifyManagedFileMovePlan(path:receipt.plan.transactionPath,
                contents:managedPlanPayload(receipt.plan),expectedETag:receipt.planETag) else {
            throw StorageError.indeterminateMutation("Managed file move external ownership proof missing")
        }
    }

    /// First durable remote phase. Identical operation-specific remote marker
    /// bytes permit recovery of a lost marker response, unlike generic content.
    func reserveManagedFileMovePlan(_ plan:ManagedFileMovePlan) async throws -> ManagedMovePlanReceipt {
        let storage=managedMoveProofStorage
        guard storage.supportsManagedFileMovePhases else { throw StorageError.notSupported("Managed move phases unavailable") }
        let payload=try managedPlanPayload(plan)
        try await verifyManagedFileMoveTargetAbsent(storage:storage,target:plan.proof.target)
        let tag=try await storage.reserveManagedFileMovePlan(path:plan.transactionPath,contents:payload)
        guard let canonical=ContentRevision.canonicalStrongETag(tag),
              try await storage.verifyManagedFileMovePlan(path:plan.transactionPath,contents:payload,expectedETag:canonical) else {
            throw StorageError.indeterminateMutation("Managed file move external plan reservation unverified")
        }
        return ManagedMovePlanReceipt(plan:plan,planETag:canonical)
    }

    /// Execute only after the worker persisted reservationAttempted. Existing
    /// wrapper after a lost MKCOL/MKD receipt cannot be treated as owned.
    func reserveManagedMoveTargetWrapper(_ receipt:ManagedMovePlanReceipt) async throws {
        try await requireManagedPlan(receipt)
        let target=receipt.plan.proof.target, storage=managedMoveProofStorage
        try await verifyManagedFileMoveTargetAbsent(storage:storage,target:target)
        if let wrapper=target.wrapperPath {
            try await storage.createManagedMoveWrapperIfAbsent(path:wrapper)
            guard let entry=try await storage.currentResource(path:wrapper),entry.isDirectory,
                  try await storage.listDirectoryPhysicalMetadata(path:wrapper).isEmpty else {
                throw StorageError.indeterminateMutation("Managed move target wrapper creation not confirmed empty")
            }
        }
    }

    /// Target name publication uses the exact format-derived encrypted bytes.
    /// Only a returned strong receipt authorizes subsequent content creation.
    func publishManagedMoveTargetName(_ receipt:ManagedMovePlanReceipt) async throws -> String? {
        try await requireManagedPlan(receipt)
        let target=receipt.plan.proof.target, storage=managedMoveProofStorage
        guard let wrapper=target.wrapperPath, let path=target.namePath, let bytes=target.expectedNameBytes else { return nil }
        guard let entry=try await storage.currentResource(path:wrapper),entry.isDirectory,
              try await storage.listDirectoryPhysicalMetadata(path:wrapper).isEmpty,
              try await storage.currentResource(path:path)==nil else {
            throw StorageError.serverError(statusCode:412,message:"Managed move target wrapper is occupied")
        }
        let temp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at:temp) }
        try bytes.write(to:temp)
        let result=try await storage.uploadFile(localURL:temp,to:path,mode:.createIfAbsent){_ in}
        guard let tag=ContentRevision.canonicalStrongETag(result),
              try await verifyTargetSidecarOnly(target,tag:tag) else {
            throw StorageError.indeterminateMutation("Managed move target sidecar receipt unavailable")
        }
        return tag
    }

    private func verifyTargetSidecarOnly(_ layout:ManagedFileMoveLayout,tag:String) async throws -> Bool {
        let storage=managedMoveProofStorage
        guard let wrapper=layout.wrapperPath,let name=layout.namePath,let bytes=layout.expectedNameBytes,
              let entry=try await storage.currentResource(path:wrapper),entry.isDirectory else{return false}
        let listing=try await storage.listDirectoryPhysicalMetadata(path:wrapper)
        guard listing.count==1,listing[0].displayName=="name.c9s",!listing[0].isDirectory,
              let object=try await storage.currentResource(path:name),!object.isDirectory,
              object.contentLength==Int64(bytes.count),ContentRevision.sameStrongETag(object.etag,tag) else{return false}
        let temp=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer {try? FileManager.default.removeItem(at:temp)}
        let actual=try await storage.downloadFile(path:name,to:temp,expectedETag:tag,maximumBytes:Int64(bytes.count)){_ in}
        let delivered=try Data(contentsOf:temp)
        return ContentRevision.sameStrongETag(actual,tag)&&delivered==bytes
    }

    /// A recoverable independent ciphertext publication. Source contents are
    /// never removed here, even when publication response is lost.
    func publishManagedMoveTargetContent(_ receipt:ManagedMovePlanReceipt,targetNameETag:String?) async throws -> String {
        try await requireManagedPlan(receipt)
        let p=receipt.plan.proof,storage=managedMoveProofStorage
        if p.target.wrapperPath != nil {
            guard let nameTag=ContentRevision.canonicalStrongETag(targetNameETag),
                  try await verifyTargetSidecarOnly(p.target,tag:nameTag) else {
                throw StorageError.serverError(statusCode:412,message:"Managed move target sidecar reservation changed")
            }
        } else {
            guard targetNameETag==nil else{throw StorageError.invalidOperation}
            try await verifyManagedFileMoveTargetAbsent(storage:storage,target:p.target)
        }
        guard try await storage.currentResource(path:p.target.contentPath)==nil else {
            throw StorageError.serverError(statusCode:412,message:"Managed move target contents already exist")
        }
        if p.source.wrapperPath != nil {
            guard try await verifyManagedFileMoveName(storage:storage,layout:p.source)==p.sourceNameETag else {
                throw StorageError.serverError(statusCode:412,message:"Managed move source name changed")
            }
        }
        let temp:URL
        let retained=p.retainedCiphertextSnapshot
        if let retained {
            guard try ManagedMovePayloadFile.verify(retained),
                  let original=try await storage.currentResource(path:p.source.contentPath),!original.isDirectory,
                  original.contentLength==p.contentSize,ContentRevision.sameStrongETag(original.etag,p.contentETag) else {
                throw StorageError.serverError(statusCode:412,message:"Managed move retained payload or source changed")
            }
            temp=URL(fileURLWithPath:retained.path)
        } else {
            let url=FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            do {
                let actual=try await storage.downloadFile(path:p.source.contentPath,to:url,expectedETag:p.contentETag,
                    maximumBytes:p.contentSize){_ in}
                guard ContentRevision.sameStrongETag(actual,p.contentETag),
                      try hashManagedMoveFile(url,size:p.contentSize)==p.ciphertextSHA256 else {
                    throw StorageError.serverError(statusCode:412,message:"Managed move source contents changed")
                }
            } catch {try? FileManager.default.removeItem(at:url);throw error}
            temp=url
        }
        defer {if retained==nil{try? FileManager.default.removeItem(at:temp)}}
        let result=try await storage.uploadFile(localURL:temp,to:p.target.contentPath,mode:.createIfAbsent){_ in}
        if let retained,try !ManagedMovePayloadFile.verify(retained){throw StorageError.indeterminateMutation("Managed move retained payload changed during publication")}
        guard let receiptTag=ContentRevision.canonicalStrongETag(result),
              let verified=try await storage.verifyUploadedContent(localURL:temp,remotePath:p.target.contentPath),
              ContentRevision.sameStrongETag(receiptTag,verified) else {
            throw StorageError.indeterminateMutation("Managed move target publication receipt unavailable")
        }
        // The exact returned target tag must be persisted before source DELETE.
        return receiptTag
    }

    /// Read-only verification of an already recorded target content receipt.
    /// Comparing hash alone cannot adopt a different external occupant.
    func verifyManagedMoveTarget(_ receipt:ManagedMovePlanReceipt,targetNameETag:String?,targetContentETag:String) async throws -> Bool {
        try await requireManagedPlan(receipt)
        return try await verifyRecordedManagedTarget(receipt.plan.proof,targetNameETag:targetNameETag,targetContentETag:targetContentETag)
    }

    private func verifyRecordedManagedTarget(_ p:ManagedFileMoveProof,targetNameETag:String?,targetContentETag:String) async throws -> Bool {
        let storage=managedMoveProofStorage
        guard let expected=ContentRevision.canonicalStrongETag(targetContentETag),
              let content=try await storage.currentResource(path:p.target.contentPath),!content.isDirectory,
              content.contentLength==p.contentSize,ContentRevision.sameStrongETag(content.etag,expected) else{return false}
        if p.target.wrapperPath != nil {
            guard let captured=ContentRevision.canonicalStrongETag(targetNameETag),
                  try await verifyManagedFileMoveName(storage:storage,layout:p.target)==captured else{return false}
        } else if targetNameETag != nil {return false}
        return try await moveProofSHA256(storage:storage,path:p.target.contentPath,revision:expected,size:p.contentSize)==p.ciphertextSHA256
    }

    /// Called only after the target receipt is durably committed. A cold
    /// unknown source-delete phase may inspect absence, never blindly reissue.
    func deleteManagedMoveSourceContents(_ receipt:ManagedMovePlanReceipt,targetNameETag:String?,targetContentETag:String) async throws {
        guard try await verifyManagedMoveTarget(receipt,targetNameETag:targetNameETag,targetContentETag:targetContentETag) else {
            throw StorageError.indeterminateMutation("Managed move target receipt changed; source retained")
        }
        let p=receipt.plan.proof,storage=managedMoveProofStorage
        if let retained=p.retainedCiphertextSnapshot {
            guard try ManagedMovePayloadFile.verify(retained) else {
                throw StorageError.indeterminateMutation("Managed move retained payload unavailable; source preserved")
            }
        }
        guard let source=try await storage.currentResource(path:p.source.contentPath) else{return}
        guard !source.isDirectory,source.contentLength==p.contentSize,
              ContentRevision.sameStrongETag(source.etag,p.contentETag) else {
            throw StorageError.serverError(statusCode:412,message:"Managed move accepted source changed; retained")
        }
        if p.source.wrapperPath != nil {
            guard try await verifyManagedFileMoveName(storage:storage,layout:p.source)==p.sourceNameETag else {
                throw StorageError.serverError(statusCode:412,message:"Managed move source sidecar changed; retained")
            }
        }
        try await storage.delete(path:p.source.contentPath,expectedETag:p.contentETag)
    }

    private func managedMoveSourceCleanupProof(_ p:ManagedFileMoveProof) throws -> ShortenedDeletionProof? {
        guard let wrapper=p.source.wrapperPath,let namePath=p.source.namePath,let bytes=p.source.expectedNameBytes,
              let nameETag=p.sourceNameETag else{return nil}
        return ShortenedDeletionProof(contentsPath:p.source.contentPath,contentETag:p.contentETag,
            contentSize:p.contentSize,wrapperPath:wrapper,namePath:namePath,nameETag:nameETag,nameBytes:bytes,
            stagePath:try shortenedDeletionStagePath(contentsPath:p.source.contentPath,expectedETag:p.contentETag),
            externalStageUnused:p.externalStageUnused)
    }

    /// Exact absence normalization for a removed shortened parent. Some
    /// providers return nil and others report a definitive not-found/404
    /// after wrapper removal; no permission or transport error is absence.
    private func managedMoveExactAbsent(_ path:String) async throws -> Bool {
        do {return try await managedMoveProofStorage.currentResource(path:path)==nil}
        catch StorageError.notFound {return true}
        catch StorageError.serverError(let status,_) where status==404 {return true}
    }

    func cleanupManagedMoveSource(_ receipt:ManagedMovePlanReceipt,allowSidecarDelete:Bool) async throws {
        try await requireManagedPlan(receipt)
        let p=receipt.plan.proof
        guard try await managedMoveExactAbsent(p.source.contentPath) else {
            throw StorageError.indeterminateMutation("Managed move source still exists; wrapper retained")
        }
        if let proof=try managedMoveSourceCleanupProof(p) {
            try await cleanupShortenedDeletion(proof:proof,allowSidecarDelete:allowSidecarDelete)
        }
    }

    /// Finish only after the caller has durably confirmed source removal.
    /// An exact operation-specific plan permits conditional retirement; no user
    /// object is deleted in this final phase.
    func finishManagedMovePlan(_ receipt:ManagedMovePlanReceipt,targetNameETag:String?,targetContentETag:String) async throws {
        let p=receipt.plan.proof,storage=managedMoveProofStorage
        guard try await verifyRecordedManagedTarget(p,targetNameETag:targetNameETag,targetContentETag:targetContentETag),
              try await managedMoveExactAbsent(p.source.contentPath) else {
            throw StorageError.indeterminateMutation("Managed move final content proof incomplete")
        }
        if let original=try managedMoveSourceCleanupProof(p) {
            guard try await managedMoveExactAbsent(original.wrapperPath),
                  try await storage.isExternalCleanupStageClear(path:original.stagePath,knownUnusedByAcceptedDriver:original.externalStageUnused==true) else {
                throw StorageError.indeterminateMutation("Managed move original wrapper cleanup not confirmed")
            }
        }
        try await storage.releaseManagedFileMovePlan(path:receipt.plan.transactionPath,
            contents:managedPlanPayload(receipt.plan),expectedETag:receipt.planETag)
    }
}
