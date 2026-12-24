//
//  EncryptedVFSProvider.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  加密 VFS 驱动 (基于 Cryptomator Format 7/8, AES-SIV / AES-GCM)
//

import Foundation
import Darwin
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
import CloudDriveCrypto
import CloudDriveVaultFormat
import CloudDriveSync
import CloudDriveCache
import CloudDriveSystem

/// 加密 VFS 驱动实现
public final class EncryptedVFSProvider: VFSProvider, @unchecked Sendable {
    public let vaultId: String
    public var isEncrypted: Bool { true }
    public let rootId: String = "ROOT"
    
    public let cryptomatorFormat: CryptomatorFormat
    public let database: VFSDatabase
    public let storageClient: StorageClient
    public var storageCapabilities: StorageCapabilities { storageClient.capabilities }
    private let syncManager: SyncManager
    private let cacheManager: CacheManager
    private let operationManager: FileOperationTracker
    
    private var directoryCacheTimestamps: [String: Date] = [:]
    private let directoryCacheLock = NSLock()
    private let directoryCacheTTL: TimeInterval = 45.0
    /// 记录因 412 自动分叉而静默回填的远端胜出 ETag：在调用方真正重新读取/下载该版本前，
    /// 同一会话的连续盲写继续自动分叉为冲突副本，避免二次陈旧写静默覆盖远端胜出版本（W1）。
    private var recentlyForkedETags: [String: String] = [:]
    private let recentForkLock = NSLock()
    
    public init(
        vaultId: String,
        cryptomatorFormat: CryptomatorFormat,
        storageClient: StorageClient,
        database: VFSDatabase,
        syncManager: SyncManager = SyncManager.shared,
        cacheManager: CacheManager = CacheManager.shared,
        operationManager: FileOperationTracker = FileOperationTracker.shared
    ) {
        self.vaultId = vaultId
        self.cryptomatorFormat = cryptomatorFormat
        // DEF-220（AD-185 R-4b）：接线 CryptomatorFormat 旧 .c9s 孤儿清理墓碑桥→syncManager.recordTombstone
        //（同 DEF-043 B0-F06 先例）。fail-open：墓碑写失败 Logger.error 不阻断清理 DELETE 主流程。
        cryptomatorFormat.legacyPaddingCleanupTombstoneHook = { objectId, name, remotePath, remoteConfirmed in
            do {
                try syncManager.recordTombstone(objectId: objectId, name: name, remotePath: remotePath,
                                                baseEtag: nil, remoteConfirmed: remoteConfirmed)
            } catch {
                Logger.shared.error(.sync, "DEF-220 legacy .c9s orphan tombstone write failed (fail-open): vaultId=\(vaultId) objectId=\(objectId) \(error.localizedDescription)")
            }
        }
        self.storageClient = storageClient
        self.database = database
        self.syncManager = syncManager
        self.cacheManager = cacheManager
        self.operationManager = operationManager
    }
    
    /// Interactive caller must consult this provider's actual vault queue,
    /// not another registry-created manager with the same vault key.
    @discardableResult
    public func requireInteractiveMutationWritable(_ id:String) throws -> FileMetadata? {
        guard syncManager.vaultId==vaultId else {throw VFSError.vaultLocked}
        try syncManager.requireTransferWritable(id)
        // The authoritative VFS parent chain is also checked: an omitted
        // metadata row must not let a grandchild bypass the ancestor lock.
        // Inspect the actual known VFS parent chain for MOVE only. Do not
        // impose deletion-namespace admission rules or synthesize identities.
        // The existing caller verifies visibility, namespace and ownership.
        var cursor=id
        var seen=Set<String>()
        while cursor != rootId,cursor != "/",!cursor.isEmpty {
            guard seen.insert(cursor).inserted else {throw CocoaError(.fileWriteNoPermission)}
            let parent:String
            if let f=try database.getFile(id:cursor){parent=f.parentId}
            else if let d=try database.getDirectory(id:cursor){parent=d.parentId ?? rootId}
            else {break} // metadata chain is already checked above
            try syncManager.requireTransferWritable(parent,addingChild:true)
            cursor=parent
        }
        return try syncManager.getMetadataPersistent(fileId:id)
    }

    /// Guard the logical slot (both file and folder encoding), not the whole
    /// parent directory. Call inside the namespace lease before journaling.
    public func requireInteractiveMoveSlotWritable(parentId:String,name:String) throws {
        _=try requireInteractiveMutationWritable(parentId)
        let parent=cryptomatorFormat.dirIdData(from:parentId)
        let file=try cryptomatorFormat.getFileRemotePath(name:name,parentDirId:parent).remotePath
        let directory=try cryptomatorFormat.getDirectoryRemotePath(name:name,parentDirId:parent).remotePath
        guard try !database.hasPendingDirectoryMoveAtSlot(parentId:parentId,name:name,path:directory) else {throw CocoaError(.fileWriteNoPermission)}
        try syncManager.requireMoveSlotsWritable(paths:[file,directory],parentId:parentId,name:name)
    }

    // MARK: - 查询项
    
    public func getItem(id: String) throws -> VirtualFileItem? {
        if try database.isHiddenFileOwner(id) { return nil }
        // DEF-111：try?→try 裸传播（AD-18 round-31 判例，fail-closed 上抛不吞）；移除原 do/catch 吞错。
        // nil 回退=ID 格式兼容链语义保留（真不存在仍逐变体回退），仅消除真实 DB 错误伪装「不存在」。
        // （DEF-112 注释随吞错行为消除一并移除——本函数已非 fail-open 点位。）
        var dirRecord = try database.getDirectory(id: id)
        if dirRecord == nil && !id.hasPrefix("/") {
            dirRecord = try database.getDirectory(id: "/\(id)")
        } else if dirRecord == nil && id.hasPrefix("/") {
            dirRecord = try database.getDirectory(id: String(id.dropFirst()))
        }
        if let dir = dirRecord {
            if try database.isHiddenDirectoryDeleteEntry(dir.id) { return nil }
            return VirtualFileItem(
                id: dir.id,
                name: dir.name,
                isDirectory: true,
                size: 0,
                modifiedAt: dir.modifiedAt,
                parentId: dir.parentId ?? rootId,
                syncStatus: syncManager.getMetadata(fileId: dir.id)?.syncStatus ?? .synced,
                remotePath: dir.remotePath.isEmpty ? dir.id : dir.remotePath
            )
        }

        var fileRecord = try database.getFile(id: id)
        if fileRecord == nil && !id.hasPrefix("file_") {
            fileRecord = try database.getFile(id: "file_\(id)")
        }
        if fileRecord == nil && !id.hasPrefix("/") {
            fileRecord = try database.getFile(id: "/\(id)")
        } else if fileRecord == nil && id.hasPrefix("/") {
            fileRecord = try database.getFile(id: String(id.dropFirst()))
        }
        if let file = fileRecord {
            if try database.isHiddenFileOwner(file.id) { return nil }
            let isCached = cacheManager.isCached(fileId: file.id)
            let meta = syncManager.getMetadata(fileId: file.id)
            let effectiveStatus: SyncStatus
            if let meta = meta {
                // 缓存被清理或驱逐后，物理字节已不在本地，不能继续上报 .synced
                effectiveStatus = (meta.syncStatus == .synced && !isCached) ? .cloudOnly : meta.syncStatus
            } else {
                effectiveStatus = isCached ? .synced : .cloudOnly
            }
            return VirtualFileItem(
                id: file.id,
                name: file.name,
                isDirectory: false,
                size: file.size,
                modifiedAt: file.modifiedAt,
                parentId: file.parentId,
                syncStatus: effectiveStatus,
                localPath: isCached ? cacheManager.localPath(for: file.id).path : (effectiveStatus == .cloudOnly ? nil : meta?.localPath),
                remotePath: file.remotePath.isEmpty ? file.id : file.remotePath,
                etag: meta?.etag
            )
        }
        return nil
    }
    
    /// Only namespace-relevant fields participate in chain equality. A listing
    /// may refresh a directory's timestamps without changing its identity.
    private struct NamespaceDirectory: Equatable {
        let id: String
        let parentId: String
        let name: String
        let remotePath: String
        let stableIdentity: String
        let metadataOnly: Bool
    }

    private func namespaceChain(from startingId: String, allowDeletionAncestors: Bool = false) throws -> [NamespaceDirectory] {
        guard !startingId.isEmpty else { throw StorageError.invalidOperation }
        var id = startingId
        var chain: [NamespaceDirectory] = []
        var seen = Set<String>()
        while id != rootId && id != "/" {
            guard seen.insert(id).inserted else { throw StorageError.invalidOperation }
            if let row = try database.getDirectory(id: id) {
                let parent = row.parentId ?? rootId
                chain.append(NamespaceDirectory(id: id, parentId: parent, name: row.name, remotePath: row.remotePath,
                    stableIdentity: try database.stableItemIdentifier(for: id), metadataOnly: false))
                id = parent
            } else if allowDeletionAncestors, let row = try syncManager.getMetadataPersistent(fileId: id),
                      row.isDirectory, row.syncStatus != .localOnly, let remote = row.remotePath,
                      remote.hasPrefix("/"), !row.parentId.isEmpty {
                // Only the exact, accepted delete intent may traverse retained
                // ancestor tombstones after VFS rows have already been retired.
                chain.append(NamespaceDirectory(id: id, parentId: row.parentId, name: row.name, remotePath: remote,
                    stableIdentity: "retained:" + id, metadataOnly: true))
                id = row.parentId
            } else {
                throw StorageError.serverError(statusCode: 423, message: "Directory namespace parent missing; wait for proof or recovery")
            }
        }
        return chain
    }

    private func verifyNamespaceChains(_ chains: [String: [NamespaceDirectory]], allowDeletionAncestors: Bool = false,
                                       requireRemoteParents: Bool = false, permittedPendingDeleteAncestors: Set<String> = [],
                                       allowProjectedMoveAncestors: Bool = false, permittedPendingMoveAncestors:Set<String> = []) throws {
        for (parent, captured) in chains {
            guard try namespaceChain(from: parent, allowDeletionAncestors: allowDeletionAncestors) == captured else {
                throw StorageError.serverError(statusCode: 423, message: "Directory namespace ancestry changed; retry")
            }
            for ancestor in captured {
                let status = try syncManager.getMetadataPersistent(fileId: ancestor.id)?.syncStatus
                let projectedMove = try status == .pendingMove && allowProjectedMoveAncestors && database.hasExactDirectoryMoveProjection(
                    objectId:ancestor.id,stableId:ancestor.stableIdentity,parentId:ancestor.parentId,name:ancestor.name,path:ancestor.remotePath)
                guard (allowDeletionAncestors || status != .pendingDelete || permittedPendingDeleteAncestors.contains(ancestor.id)),
                      status != .pendingMove || projectedMove || permittedPendingMoveAncestors.contains(ancestor.id),
                      !requireRemoteParents || (status != .pendingUpload && status != .localOnly) else {
                    throw StorageError.serverError(statusCode: 423, message: "Directory namespace ancestor has an unresolved mutation")
                }
            }
        }
    }

    private func acquireNamespaceLease(parents: Set<String>, exclusiveDirectories: Set<String> = [],
                                       slots: Set<DirectoryNamespaceMutationLease.Slot> = [], remotePaths: Set<String> = [],
                                       allowDeletionAncestors: Bool = false, requireRemoteParents: Bool = false,
                                       includeLocalSlots: Bool = true, includeNetworkSlots: Bool = true,
                                       includeLocalTree: Bool = true, includeNetworkTree: Bool = true,
                                       permittedPendingDeleteAncestors: Set<String> = [], allowProjectedMoveAncestors: Bool = false,
                                       permittedPendingMoveAncestors:Set<String> = []) throws
        -> (DirectoryNamespaceMutationLease, [String: [NamespaceDirectory]]) {
        var chains: [String: [NamespaceDirectory]] = [:]
        var shared = Set([rootId])
        for id in parents {
            let chain = try namespaceChain(from: id, allowDeletionAncestors: allowDeletionAncestors)
            chains[id] = chain
            shared.formUnion(chain.map(\.id))
        }
        let directory = CloudDrivePaths.vaultDirectory(for: vaultId).appendingPathComponent("NamespaceMutationLeases", isDirectory: true)
        let lease = try DirectoryNamespaceMutationLease.acquire(directory: directory, sharedDirectories: includeNetworkTree ? shared : [],
            exclusiveDirectories: includeNetworkTree ? exclusiveDirectories : [], slots: includeNetworkSlots ? slots : [],
            remotePaths: includeNetworkSlots ? remotePaths : [], localSlots: includeLocalSlots ? slots : [],
            localSharedDirectories: includeLocalTree ? shared : [], localExclusiveDirectories: includeLocalTree ? exclusiveDirectories : [])
        do { try verifyNamespaceChains(chains, allowDeletionAncestors: allowDeletionAncestors, requireRemoteParents: requireRemoteParents,
                                        permittedPendingDeleteAncestors: permittedPendingDeleteAncestors,
                                        allowProjectedMoveAncestors:allowProjectedMoveAncestors,permittedPendingMoveAncestors:permittedPendingMoveAncestors) }
        catch { lease.release(); throw error }
        return (lease, chains)
    }

    /// Keep only the local acceptance commit inside the lease. Callers must
    /// start the asynchronous sync worker after returning; never hold this
    /// admission while asking the worker to acquire its own namespace lease.
    public func withNamespaceCreateAcceptance<T>(parentId:String,name:String,isDirectory:Bool,protectPendingMoves:Bool=false,
                                                 _ body: () throws -> T) throws -> T {
        let parent = cryptomatorFormat.dirIdData(from: parentId)
        let path = isDirectory ? try cryptomatorFormat.getDirectoryRemotePath(name: name, parentDirId: parent).remotePath
            : try cryptomatorFormat.getFileRemotePath(name: name, parentDirId: parent).remotePath
        let timeline = FileSlotTimelineFeature.isEnabled(forVaultId: vaultId, qualifiedEncryptedStorage: storageClient.supportsProductionVaultTrash)
        let (lease, _) = try acquireNamespaceLease(parents: [parentId], slots: [.init(parentId: parentId, name: name)], remotePaths: [path],
            includeNetworkSlots:isDirectory && !timeline,includeNetworkTree:!timeline,allowProjectedMoveAncestors:timeline)
        defer { lease.release() }
        if protectPendingMoves {try requireInteractiveMoveSlotWritable(parentId:parentId,name:name)}
        guard try !database.hasPendingDirectoryDeleteAtSlot(parentId:parentId,name:name,path:path),
              try !database.hasPendingDirectoryMoveAtSlot(parentId:parentId,name:name,path:path) else {
            throw StorageError.serverError(statusCode: 423, message: "Directory deletion still owns this destination")
        }
        return try body()
    }

    /// Experimental metadata-only mkdir admission. The prior delete may
    /// hold a network slot for this name; no network mutation occurs here.
    public func withFileTimelineDeleteAdmission<T>(parentId: String, name: String,
        _ body: (SyncManager) throws -> T) throws -> T {
        try withNamespaceCreateAcceptance(parentId:parentId,name:name,isDirectory:false) {
            try body(syncManager)
        }
    }

    public func withDirectoryTimelineCreateAdmission<T>(parentId: String, name: String,
        _ body: (SyncManager) throws -> T) throws -> T {
        let (lease, _) = try acquireNamespaceLease(parents: [parentId], slots: [.init(parentId: parentId, name: name)],
            includeNetworkSlots: false, includeNetworkTree: false,allowProjectedMoveAncestors:true)
        defer { lease.release() }
        return try body(syncManager)
    }

    /// Holds the actual cross-process namespace admission while the caller
    /// captures and journals a version-pinned settled directory snapshot.
    public func withSettledDirectoryDeleteAdmission<T>(_ snapshot: VirtualFileItem,
        _ body: (VirtualFileItem, SyncManager) async throws -> T) async throws -> T {
        guard snapshot.isDirectory, snapshot.id != rootId, snapshot.id != "/",
              let path = snapshot.remotePath else { throw StorageError.invalidOperation }
        let (lease, chains) = try acquireNamespaceLease(parents: [snapshot.parentId], exclusiveDirectories: [snapshot.id],
            slots: [.init(parentId: snapshot.parentId, name: snapshot.name)], remotePaths: [path], requireRemoteParents: false,
            includeNetworkSlots: false, includeNetworkTree: false)
        defer { lease.release() }
        // A nested, never-dispatched mkdir is allowed to accept its ordered
        // DELETE while its own parent is still pending. The root's exact
        // creation predecessor already depends on the parent chain; unknown
        // or local-only ancestry may not use this exception.
        for ancestor in chains[snapshot.parentId] ?? [] {
            let status=try syncManager.getMetadataPersistent(fileId:ancestor.id)?.syncStatus
            if status == .localOnly {throw StorageError.serverError(statusCode:423,message:"Local-only directory deletion ancestor")}
            if status == .pendingUpload {
                guard FileSlotTimelineFeature.isEnabled(forVaultId:vaultId, qualifiedEncryptedStorage: storageClient.supportsProductionVaultTrash),
                      try syncManager.getMetadataPersistent(fileId:snapshot.id)?.syncStatus == .pendingUpload,
                      try syncManager.directoryDeletionPredecessor(objectId:snapshot.id,stableId:database.stableItemIdentifier(for:snapshot.id),entryPath:path,isDirectory:true) != nil,
                      try syncManager.directoryDeletionPredecessor(objectId:ancestor.id,stableId:ancestor.stableIdentity,entryPath:ancestor.remotePath,isDirectory:true) != nil else {
                    throw StorageError.serverError(statusCode:423,message:"Pending directory deletion ancestor lacks exact mkdir authority")
                }
            }
        }
        guard let current = try getItem(id: snapshot.id), current.isDirectory,
              current.parentId == snapshot.parentId, current.name == snapshot.name, current.remotePath == path else {
            throw StorageError.serverError(statusCode: 412, message: "Directory changed before accepting deletion")
        }
        return try await body(current, syncManager)
    }

    private final class QueuedNamespaceAdmission: SyncNamespaceAdmission {
        private let lease: DirectoryNamespaceMutationLease
        let vault: String
        let create: (id: String, parent: String, name: String)?
        let validate: () throws -> Void
        let retainsHiddenOwner: Bool
        private(set) var released = false
        init(lease: DirectoryNamespaceMutationLease, vault: String, create: (String, String, String)?, retainsHiddenOwner: Bool = false, validate: @escaping () throws -> Void) {
            self.lease = lease; self.vault = vault; self.create = create; self.validate = validate
            self.retainsHiddenOwner = retainsHiddenOwner
        }
        func release() { guard !released else { return }; released = true; lease.release() }
        deinit { release() }
    }

    /// Resolve the parent of a captured encrypted move path. Ciphertext names
    /// cannot safely be interpreted as cleartext names or guessed as ROOT.
    private func namespaceParentForQueuedPath(_ path: String, hint: String?) throws -> String {
        guard path.hasPrefix("/") else { throw StorageError.invalidOperation }
        var folder = (path as NSString).deletingLastPathComponent
        if folder.hasSuffix(".c9s") { folder = (folder as NSString).deletingLastPathComponent }
        if let hint, try cryptomatorFormat.getDirPath(dirId: cryptomatorFormat.dirIdData(from: hint)) == folder {
            return hint
        }
        if try cryptomatorFormat.getDirPath(dirId: cryptomatorFormat.dirIdData(from: rootId)) == folder { return rootId }
        let metadata = try syncManager.getAllMetadataPersistent().filter(\.isDirectory)
        var matches = Set<String>()
        for directory in metadata where directory.fileId != rootId {
            if try cryptomatorFormat.getDirPath(dirId: cryptomatorFormat.dirIdData(from: directory.fileId)) == folder {
                matches.insert(directory.fileId)
            }
        }
        guard matches.count == 1, let parent = matches.first else {
            throw StorageError.serverError(statusCode: 423, message: "Queued move parent cannot be proven; retain intent")
        }
        return parent
    }

    public func acquireQueuedNamespaceAdmission(operation: SyncOperation, sourceStableId: String?) throws -> (any SyncNamespaceAdmission)? {
        try acquireQueuedNamespaceAdmission(operation: operation, sourceStableId: sourceStableId, permittedPendingDeleteAncestors: [], permit: nil)
    }

    public func acquireDirectoryPredecessorAdmission(operation: SyncOperation, sourceStableId: String,
        permit: DirectoryDeletionPredecessorPermit) throws -> (any SyncNamespaceAdmission)? {
        let plan = permit.snapshot
        guard plan.vaultId == vaultId, sourceStableId == permit.stableId,
              UUID(uuidString: permit.operationId) != nil, UUID(uuidString: permit.generationId) != nil,
              UUID(uuidString: permit.directoryDeleteOperationId) != nil,
              try !database.validateHiddenDirectoryDeleteTree(plan, token: permit.acceptanceToken) else {
            throw StorageError.indeterminateMutation("Directory predecessor no longer owns its exact snapshot member")
        }
        let member: AcceptedDirectoryDeleteEntry
        if let old=permit.excludedOwner {
            try validateDirectoryPredecessorExcludedOwner(permit)
            member=AcceptedDirectoryDeleteEntry(objectId:old.objectId,stableId:old.stableId,parentId:old.parentId,name:old.name,
                isDirectory:false,entryPath:old.entryPath,contentDirectoryPath:nil,acceptedETag:nil)
        } else {
            guard let exact=plan.entries.first(where: {$0.objectId==permit.objectId}),
                  exact.stableId==permit.stableId,exact.entryPath==(permit.acceptedMemberPath ?? permit.targetPath) else {
                throw StorageError.indeterminateMutation("Directory predecessor no longer owns its exact snapshot member")
            }
            member=exact
        }
        let usesPriorPath=member.entryPath != permit.targetPath
        if usesPriorPath {
            guard !member.isDirectory,let prior=permit.priorMoveOperationId,UUID(uuidString:prior) != nil,
                  try database.hasManagedFilePriorPath(objectId:member.objectId,stableId:member.stableId,path:permit.targetPath) else {
                throw StorageError.indeterminateMutation("Directory predecessor prior file path is unverified")
            }
        }
        switch operation {
        case .encryptedUpload(let id, let name, let parent, _, let vault):
            guard !member.isDirectory, id==member.objectId,vault==vaultId,
                  (usesPriorPath || (name==member.name && parent==member.parentId)),
                  try cryptomatorFormat.getFileRemotePath(name:name,parentDirId:cryptomatorFormat.dirIdData(from:parent)).remotePath == permit.targetPath else {
                throw StorageError.indeterminateMutation("Directory predecessor upload scope changed")
            }
        case .encryptedCreateDirectory(let id, let name, let parent, let path, let vault):
            guard member.isDirectory, id==member.objectId, name==member.name, parent==member.parentId, path==member.entryPath, vault==vaultId else {
                throw StorageError.indeterminateMutation("Directory predecessor mkdir scope changed")
            }
        default: throw StorageError.notSupported("Operation cannot use a directory predecessor permit")
        }
        var allowed = Set<String>()
        if member.objectId != plan.root.objectId {
            let members = Dictionary(uniqueKeysWithValues:plan.entries.map { ($0.objectId,$0) })
            var parent=member.parentId
            while true {
                guard let ancestor=members[parent], ancestor.isDirectory, allowed.insert(parent).inserted else {
                    throw StorageError.indeterminateMutation("Directory predecessor ancestor scope changed")
                }
                if parent==plan.root.objectId { break }
                parent=ancestor.parentId
            }
        }
        allowed.formUnion(try validateEnclosingDirectoryDeletePermits(permit))
        return try acquireQueuedNamespaceAdmission(operation:operation,sourceStableId:sourceStableId,
            permittedPendingDeleteAncestors:allowed,permit:permit)
    }

    private func validateEnclosingDirectoryDeletePermits(_ permit:DirectoryDeletionPredecessorPermit) throws -> Set<String> {
        var prior=permit.snapshot,priorToken=permit.acceptanceToken,priorOperation=permit.directoryDeleteOperationId
        var allowed=Set<String>(),seen=Set([priorOperation])
        for outer in permit.enclosingDeletes {
            let old=outer.excludedRoot,child=prior.root
            guard outer.snapshot.vaultId==vaultId,UUID(uuidString:outer.operationId) != nil,seen.insert(outer.operationId).inserted,
                  old.isDirectory,old.objectId==child.objectId,old.stableId==child.stableId,
                  old.parentId==child.parentId,old.name==child.name,old.entryPath==child.entryPath,
                  old.priorDeleteOperationId==priorOperation,old.priorDeleteToken==priorToken,
                  old.priorDeleteRootId==child.objectId,old.priorDeleteRootStableId==child.stableId,old.priorDeleteRootPath==child.entryPath,
                  outer.snapshot.excludedOwners?.contains(old)==true,
                  try !database.validateHiddenDirectoryDeleteTree(prior,token:priorToken),
                  try !database.validateHiddenDirectoryDeleteTree(outer.snapshot,token:outer.acceptanceToken) else {
                throw StorageError.indeterminateMutation("Enclosing directory predecessor scope changed")
            }
            let members=Dictionary(uniqueKeysWithValues:outer.snapshot.entries.map{($0.objectId,$0)})
            var parent=child.parentId
            while true {
                guard let entry=members[parent],entry.isDirectory,allowed.insert(parent).inserted else {
                    throw StorageError.indeterminateMutation("Enclosing directory predecessor ancestor changed")
                }
                if parent==outer.snapshot.root.objectId{break}
                parent=entry.parentId
            }
            prior=outer.snapshot;priorToken=outer.acceptanceToken;priorOperation=outer.operationId
        }
        return allowed
    }

    private func validateDirectoryPredecessorExcludedOwner(_ permit:DirectoryDeletionPredecessorPermit) throws {
        guard let old=permit.excludedOwner,!old.isDirectory,
              permit.snapshot.excludedOwners?.contains(old)==true,
              old.objectId==permit.objectId,old.stableId==permit.stableId,old.entryPath==permit.targetPath,
              permit.priorMoveOperationId==nil,
              old.priorDeleteRootId==old.objectId,old.priorDeleteRootStableId==old.stableId,old.priorDeleteRootPath==old.entryPath,
              try !database.excludedDirectoryDeleteOwnerRetired(objectId:old.objectId,stableId:old.stableId,
                parentId:old.parentId,name:old.name,entryPath:old.entryPath,token:old.priorDeleteToken,priorRootId:old.priorDeleteRootId) else {
            throw StorageError.indeterminateMutation("Excluded predecessor no longer owns its earlier exact file-delete token")
        }
    }

    private func permittedDirectoryMOVEDeletionAncestors(_ permit:DirectoryNamespaceMovePermit) throws -> Set<String> {
        let snapshot=permit.snapshot
        let directories=Set(snapshot.entries.filter(\.isDirectory).map(\.objectId))
        guard snapshot.vaultId==vaultId,UUID(uuidString:permit.deleteOperationId) != nil,
              UUID(uuidString:permit.moveOperationId) != nil,UUID(uuidString:permit.generationId) != nil,
              permit.sourcePath != permit.targetPath,
              directories.contains(permit.oldParentId) || directories.contains(permit.newParentId),
              try !database.validateHiddenDirectoryDeleteTree(snapshot,token:permit.acceptanceToken),
              try database.stableItemIdentifier(for:permit.objectId)==permit.stableId else {
            throw StorageError.indeterminateMutation("Directory MOVE no longer owns its exact delete-delta permission")
        }
        if let incoming=snapshot.entries.first(where:{$0.objectId==permit.objectId}) {
            guard incoming.stableId==permit.stableId,incoming.entryPath==permit.targetPath,incoming.parentId==permit.newParentId else {
                throw StorageError.indeterminateMutation("Incoming MOVE target is not the captured deletion member")
            }
        } else {
            guard directories.contains(permit.oldParentId),!directories.contains(permit.newParentId) else {
                throw StorageError.indeterminateMutation("Uncaptured MOVE is not an exact source-out delta")
            }
        }
        return directories
    }

    public func acquireDirectoryDeletionMoveAdmission(operation:SyncOperation,sourceStableId:String,
        permit:DirectoryNamespaceMovePermit) throws -> (any SyncNamespaceAdmission)? {
        guard case .move(let id,let source,let target)=operation,id==permit.objectId,source==permit.sourcePath,target==permit.targetPath,
              sourceStableId==permit.stableId,try namespaceParentForQueuedPath(source,hint:permit.oldParentId)==permit.oldParentId,
              try namespaceParentForQueuedPath(target,hint:permit.newParentId)==permit.newParentId,
              let live=try database.getFile(id:id),live.remotePath==target,live.parentId==permit.newParentId else {
            throw StorageError.indeterminateMutation("File MOVE delete-delta permit does not match exact current file")
        }
        let allowed=try permittedDirectoryMOVEDeletionAncestors(permit)
        return try acquireQueuedNamespaceAdmission(operation:operation,sourceStableId:sourceStableId,
            permittedPendingDeleteAncestors:allowed,permit:nil)
    }

    public func acquireDirectoryMoveAdmission(_ p:AcceptedDirectoryMoveProjection,deletePermit:DirectoryNamespaceMovePermit?=nil) throws -> (any SyncNamespaceAdmission)? {
        guard p.vaultId==vaultId,try database.stableItemIdentifier(for:p.objectId)==p.stableId else {throw StorageError.invalidOperation}
        let allowed:Set<String>
        if let permit=deletePermit {
            guard permit.objectId==p.objectId,permit.stableId==p.stableId,permit.sourcePath==p.sourcePath,
                  permit.targetPath==p.targetPath,permit.oldParentId==p.oldParentId,permit.newParentId==p.newParentId else {
                throw StorageError.indeterminateMutation("Folder MOVE delete-delta permit does not match original projection")
            }
            allowed=try permittedDirectoryMOVEDeletionAncestors(permit)
        } else {allowed=[]}
        let (lease,chains)=try acquireNamespaceLease(parents:[p.oldParentId,p.newParentId],exclusiveDirectories:[p.objectId],
            slots:[.init(parentId:p.oldParentId,name:p.oldName),.init(parentId:p.newParentId,name:p.newName)],
            remotePaths:[p.sourcePath,p.targetPath],requireRemoteParents:true,includeLocalSlots:false,includeLocalTree:false,
            permittedPendingDeleteAncestors:allowed)
        return QueuedNamespaceAdmission(lease:lease,vault:vaultId,create:nil) { [self] in
            if let permit=deletePermit { _=try permittedDirectoryMOVEDeletionAncestors(permit) }
            try verifyNamespaceChains(chains,requireRemoteParents:true,permittedPendingDeleteAncestors:allowed)
        }
    }

    public func acquireDirectoryMovePredecessorAdmission(operation:SyncOperation,sourceStableId:String,
        permit:DirectoryMovePredecessorPermit) throws -> (any SyncNamespaceAdmission)? {
        let p=permit.projection
        guard p.vaultId==vaultId,sourceStableId==permit.stableId,UUID(uuidString:permit.operationId) != nil,
              UUID(uuidString:permit.generationId) != nil,
              let entry=p.descendants.first(where:{$0.objectId==permit.objectId}),
              entry.stableId==permit.stableId,entry.entryPath==permit.targetPath else {
            throw StorageError.indeterminateMutation("Directory MOVE predecessor scope changed")
        }
        switch operation {
        case .encryptedUpload(let id,let name,let parent,_,let vault):
            guard !entry.isDirectory,id==entry.objectId,name==entry.name,parent==entry.parentId,vault==vaultId,
                  try cryptomatorFormat.getFileRemotePath(name:name,parentDirId:cryptomatorFormat.dirIdData(from:parent)).remotePath==entry.entryPath else {
                throw StorageError.indeterminateMutation("Directory MOVE predecessor upload scope changed")
            }
        case .encryptedCreateDirectory(let id,let name,let parent,let path,let vault):
            guard entry.isDirectory,id==entry.objectId,name==entry.name,parent==entry.parentId,path==entry.entryPath,vault==vaultId else {
                throw StorageError.indeterminateMutation("Directory MOVE predecessor mkdir scope changed")
            }
        default:throw StorageError.notSupported("Operation cannot use a directory MOVE predecessor permit")
        }
        return try acquireQueuedNamespaceAdmission(operation:operation,sourceStableId:sourceStableId,
            permittedPendingDeleteAncestors:[],permit:nil,permittedPendingMoveAncestors:[p.objectId])
    }

    private func acquireQueuedNamespaceAdmission(operation: SyncOperation, sourceStableId: String?,
        permittedPendingDeleteAncestors: Set<String>, permit: DirectoryDeletionPredecessorPermit?,
        permittedPendingMoveAncestors:Set<String> = []) throws -> (any SyncNamespaceAdmission)? {
        var parents = Set<String>(), exclusive = Set<String>(), slots = Set<DirectoryNamespaceMutationLease.Slot>(), paths = Set<String>()
        var create: (String, String, String)? = nil
        var deletion = false
        switch operation {
        case .download: return nil
        case .encryptedUpload(_, let name, let parent, _, let vault):
            guard vault == vaultId else { throw StorageError.invalidOperation }
            parents.insert(parent); slots.insert(.init(parentId: parent, name: name))
            paths.insert(try cryptomatorFormat.getFileRemotePath(name: name, parentDirId: cryptomatorFormat.dirIdData(from: parent)).remotePath)
        case .encryptedCreateDirectory(let id, let name, let parent, let path, let vault):
            guard vault == vaultId, path == (try cryptomatorFormat.getDirectoryRemotePath(name: name, parentDirId: cryptomatorFormat.dirIdData(from: parent)).remotePath) else {
                throw StorageError.indeterminateMutation("Queued directory target no longer matches accepted identity")
            }
            parents.insert(parent); exclusive.insert(id); slots.insert(.init(parentId: parent, name: name)); paths.insert(path)
            create = (id, parent, name)
        case .createDirectory(let id, let name, let parent, let path):
            guard path == (try cryptomatorFormat.getDirectoryRemotePath(name: name, parentDirId: cryptomatorFormat.dirIdData(from: parent)).remotePath) else {
                throw StorageError.indeterminateMutation("Legacy queued directory lacks exact target proof")
            }
            parents.insert(parent); exclusive.insert(id); slots.insert(.init(parentId: parent, name: name)); paths.insert(path)
            create = (id, parent, name)
        case .delete(let id, let path), .deleteItem(let id, let path, _, _, _):
            // A retired VFS row is normal after durable acceptance. The retained
            // tombstone owns the captured path; never substitute a newer row.
            guard let metadata = try syncManager.getMetadataPersistent(fileId: id),
                  metadata.remotePath == path, metadata.syncStatus == .pendingDelete else {
                throw StorageError.indeterminateMutation("Queued deletion needs exact retained tombstone proof")
            }
            if let sourceStableId, let liveId = try? database.resolveItemIdentifier(sourceStableId), liveId != id {
                throw StorageError.indeterminateMutation("Queued delete stable identity now resolves elsewhere")
            }
            deletion = true; parents.insert(metadata.parentId); slots.insert(.init(parentId: metadata.parentId, name: metadata.name)); paths.insert(path)
            if metadata.isDirectory { exclusive.insert(id) }
        case .move(let id, let source, let target):
            let metadata = try syncManager.getMetadataPersistent(fileId: id)
            let targetParent = try namespaceParentForQueuedPath(target, hint: metadata?.parentId)
            let sourceParent = try namespaceParentForQueuedPath(source, hint: targetParent)
            parents.formUnion([sourceParent, targetParent]); paths.formUnion([source, target])
            if let metadata, metadata.remotePath == target { slots.insert(.init(parentId: targetParent, name: metadata.name)) }
        case .upload(let id, _, let path):
            // Legacy ciphertext uploads must retain their exact accepted path;
            // metadata from a newer occupant cannot authorize old writes.
            guard let metadata = try syncManager.getMetadataPersistent(fileId: id), metadata.remotePath == path else {
                throw StorageError.indeterminateMutation("Queued encrypted upload lacks exact parent/path proof")
            }
            parents.insert(metadata.parentId); slots.insert(.init(parentId: metadata.parentId, name: metadata.name)); paths.insert(path)
        }
        let requireRemoteParents = !deletion
        let (lease, chains) = try acquireNamespaceLease(parents: parents, exclusiveDirectories: exclusive, slots: slots, remotePaths: paths,
            allowDeletionAncestors: deletion, requireRemoteParents: requireRemoteParents, includeLocalSlots: false, includeLocalTree: false,
            permittedPendingDeleteAncestors: permittedPendingDeleteAncestors,permittedPendingMoveAncestors:permittedPendingMoveAncestors)
        return QueuedNamespaceAdmission(lease: lease, vault: vaultId, create: create, retainsHiddenOwner: permit != nil) { [self] in
            if let permit {
                guard try !database.validateHiddenDirectoryDeleteTree(permit.snapshot, token: permit.acceptanceToken) else {
                    throw StorageError.indeterminateMutation("Directory predecessor snapshot was retired")
                }
                if permit.excludedOwner != nil {try validateDirectoryPredecessorExcludedOwner(permit)}
                _ = try validateEnclosingDirectoryDeletePermits(permit)
            }
            try verifyNamespaceChains(chains, allowDeletionAncestors: deletion, requireRemoteParents: requireRemoteParents,
                permittedPendingDeleteAncestors: permittedPendingDeleteAncestors,permittedPendingMoveAncestors:permittedPendingMoveAncestors)
        }
    }

    public func createDirectoryForSync(name: String, parentId: String, directoryId: String,
                                       namespaceAdmission: (any SyncNamespaceAdmission)?) async throws -> VirtualFileItem {
        guard let admission = namespaceAdmission else {
            return try await createDirectory(name: name, parentId: parentId, directoryId: directoryId)
        }
        guard let lease = admission as? QueuedNamespaceAdmission, !lease.released, lease.vault == vaultId,
              let create = lease.create, create.id == directoryId, create.parent == parentId, create.name == name else {
            throw StorageError.invalidOperation
        }
        try lease.validate()
        let item = try await cryptomatorFormat.createDirectory(name: name, parentDirId: cryptomatorFormat.dirIdData(from: parentId), directoryId: directoryId)
        do { try lease.validate() }
        catch { throw StorageError.indeterminateMutation("Remote mkdir confirmed but queued namespace changed; retain identity") }
        if !lease.retainsHiddenOwner { try insertItemIntoDatabase(item) }
        return item
    }

    private func verifyDirectoryNamespaceSource(_ original: VirtualDirectory) throws {
        guard let now = try database.getDirectory(id: original.id),
              now.name == original.name, now.parentId == original.parentId,
              now.remotePath == original.remotePath, now.encryptedId == original.encryptedId else {
            throw StorageError.serverError(statusCode: 412, message: "Directory namespace source changed; retry")
        }
    }

    /// Cross-process, vault-local source lease. Never unlink lock files (that
    /// would permit a second inode). No lock artifact is written to the vault.
    private func acquireDirectoryPointerLease(_ id: String) throws -> Int32? {
        let directory = CloudDrivePaths.vaultDirectory(for: vaultId).appendingPathComponent("DirectoryMoveLeases", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(ContentRevision.digest(id))
        let fd = open(url.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        guard flock(fd, LOCK_EX | LOCK_NB) == 0 else { close(fd); return nil }
        return fd
    }
    private func releaseDirectoryPointerLease(_ fd: Int32) {
        _ = flock(fd, LOCK_UN); close(fd)
    }

    private func recoverAbandonedPrePlanDirectoryMove(_ item: VirtualFileItem) async throws {
        guard item.isDirectory,
              try syncManager.getMetadataPersistent(fileId: item.id)?.syncStatus == .pendingMove,
              let path = item.remotePath else { return }
        // Recovery is a namespace mutation even when triggered by enumeration.
        // Skip on contention so normal reads never wait for an active writer.
        guard let (namespaceLease, _) = try? acquireNamespaceLease(parents: [item.parentId],
            exclusiveDirectories: [item.id], slots: [.init(parentId: item.parentId, name: item.name)], remotePaths: [path]) else { return }
        defer { namespaceLease.release() }
        guard let fd = try acquireDirectoryPointerLease(item.id) else { return }
        defer { releaseDirectoryPointerLease(fd) }
        guard let before = try syncManager.getMetadataPersistent(fileId: item.id), before.syncStatus == .pendingMove,
              before.name == item.name, before.parentId == item.parentId, before.remotePath == path,
              !syncManager.hasPendingOperation(fileId: item.id),
              !syncManager.hasUnresolvedWALOperation(objectIds: [item.id]),
              let local = try database.getDirectory(id: item.id), local.name == item.name, local.parentId == item.parentId, local.remotePath == path
              else { return }
        let identity = try database.stableItemIdentifier(for: item.id)
        guard try await cryptomatorFormat.verifyUnchangedDirectoryWithoutMovePlan(remotePath: path, directoryId: item.id) else { return }
        let recovered = try syncManager.withJournalCommit {
            guard try syncManager.getMetadataPersistent(fileId: item.id) == before,
                  !syncManager.hasPendingOperation(fileId: item.id),
                  !syncManager.hasUnresolvedWALOperation(objectIds: [item.id]),
                  try database.stableItemIdentifier(for: item.id) == identity,
                  let current = try database.getDirectory(id: item.id), current.name == item.name,
                  current.parentId == item.parentId, current.remotePath == path else { return false }
            var clean = before
            clean.syncStatus = .synced
            try syncManager.updateMetadataPersistent(clean)
            Logger.shared.info(.sync, "Recovered abandoned pre-plan directory move by exact remote pointer proof")
            return true
        }
        if recovered {
            // A status-only recovery is a real Finder presentation change.
            // Persist it before signaling the actual parent and working set.
            _ = try syncManager.recordFinderPresentationChange(objectId: item.id)
            syncManager.notifyFileChanged(vaultId: vaultId, fileId: item.id, parentId: item.parentId)
        }
    }

    // MARK: - 目录列举
    
    public func listDirectory(directoryId: String, forceRefresh: Bool = false) async throws -> [VirtualFileItem] {
        if forceRefresh {
            return try await listDirectoryFromRemoteAsync(directoryId: directoryId)
        }
        
        // DEF-112: 远端为准自愈——缓存枚举失败 nil→空数组兜底→走远端拉取，不影响远端语义（§6.2(b) 组3 枚举查询）
        let cachedItems = (try? database.listChildren(parentId: directoryId)) ?? []
        let isStale = directoryCacheLock.withLock {
            let lastFetch = directoryCacheTimestamps[directoryId]
            return lastFetch == nil || Date().timeIntervalSince(lastFetch!) > directoryCacheTTL
        }
        
        if !cachedItems.isEmpty {
            if isStale {
                Task { [weak self] in
                    _ = try? await self?.listDirectoryFromRemoteAsync(directoryId: directoryId)
                }
            }
            return cachedItems
        }
        
        return try await listDirectoryFromRemoteAsync(directoryId: directoryId)
    }
    
    public func listOnlineDirectory(directoryId: String) async throws -> [VirtualFileItem] {
        try await listDirectoryFromRemoteAsync(directoryId: directoryId, remoteOnly: true)
    }

    public func listVerifiedOnlineDirectory(directoryId: String) async throws -> [VirtualFileItem] {
        let listing = try await listDirectorySnapshot(directoryId: directoryId, remoteOnly: true)
        guard listing.isComplete else { throw StorageError.indeterminateMutation("Incomplete encrypted directory listing") }
        return listing.items
    }

    public func listDirectoryPresentation(directoryId: String) async throws -> DirectoryPresentationListing {
        try await listDirectorySnapshot(directoryId: directoryId, remoteOnly: false)
    }

    public func listDirectoryFromRemoteAsync(directoryId: String, remoteOnly: Bool = false) async throws -> [VirtualFileItem] {
        try await listDirectorySnapshot(directoryId: directoryId, remoteOnly: remoteOnly).items
    }

    private func listDirectorySnapshot(directoryId: String, remoteOnly: Bool) async throws -> DirectoryPresentationListing {
        let dirIdData = cryptomatorFormat.dirIdData(from: directoryId)
        // Capture the local namespace before I/O. A slow listing is not proof that
        // an item accepted or changed while that request was in flight disappeared.
        let listingStartedAt = Date()
        let (absenceBaseline, slotBaseline, retiredBaseline) = try syncManager.withJournalCommit {
            let children = try Dictionary(uniqueKeysWithValues: database.listChildren(parentId: directoryId).map { item in
                (item.id, (identity: try database.stableItemIdentifier(for: item.id),
                           metadata: try syncManager.getMetadataPersistent(fileId: item.id), item: item))
            })
            return (children, try database.fileSlotSnapshots(parentId: directoryId), try syncManager.retiredEnumerationKeys(parentId: directoryId))
        }
        let rawListing = try await cryptomatorFormat.listDirectoryPresentation(dirId: dirIdData)
        let rawItems = rawListing.items
        var feedComplete = true
        // A prior confirmed absence is not a permanent ban on a fresh remote
        // object. Only a complete listing begun after that retirement, exact
        // current remote presence, and a settled journal may reopen its key.
        // Do not reuse ordinary listing updates as new-admission proof.
        var verifiedRemoteReappearances = Set<String>()
        for raw in rawItems where retiredBaseline[raw.id] != nil {
            guard rawListing.isComplete, let path = raw.remotePath, retiredBaseline[raw.id] == path,
                  slotBaseline[path] == nil,
                  try syncManager.canReadmitConfirmedRetirement(objectId: raw.id, path: path) else { continue }
            do {
                guard let positive = try await storageClient.currentResource(path: path), positive.path == path,
                      positive.isDirectory == raw.isDirectory else { continue }
                if let listedTag = raw.etag, let observedTag = positive.etag,
                   listedTag != observedTag && !ContentRevision.sameStrongETag(listedTag, observedTag) { continue }
                verifiedRemoteReappearances.insert(raw.id)
            } catch { Logger.shared.warning(.sync, "External reappearance remains unverified: \(error.localizedDescription)") }
        }
        var verifiedVacantSlots: [String: VFSFileSlotSnapshot] = [:]
        if rawListing.isComplete {
            for raw in rawItems where !raw.isDirectory {
                guard let path = raw.remotePath, let slot = slotBaseline[path], slot.visibleOwner == nil,
                      slot.reservation == nil, slot.activeHiddenOwners == 0, raw.id == slot.canonicalId,
                      raw.parentId == slot.parentId, raw.name == slot.name,
                      try syncManager.isSettledEnumerationPath(objectId: raw.id, path: path) else { continue }
                do {
                    guard let positive = try await storageClient.currentResource(path: path), positive.path == path,
                          !positive.isDirectory else { continue }
                    if let listedTag = raw.etag, let observedTag = positive.etag,
                       listedTag != observedTag && !ContentRevision.sameStrongETag(listedTag, observedTag) { continue }
                    verifiedVacantSlots[path] = slot
                } catch { Logger.shared.warning(.sync, "Vacant slot external presence remains unverified: \(error.localizedDescription)") }
            }
        }
        // Recovery is read-only, confined to exact matching source entries.
        for item in rawItems where item.isDirectory {
            if (try? syncManager.getMetadataPersistent(fileId: item.id))?.syncStatus == .pendingMove {
                do { try await recoverAbandonedPrePlanDirectoryMove(item) }
                catch { Logger.shared.warning(.sync, "Directory move remains unresolved: \(error.localizedDescription)") }
            }
        }
        // REQ001-C.2.1.1 / FR-13 闸门：VFS 枚举侧接线 IgnoreRuleEngine（根因层过滤）。
        // 命中忽略规则的条目从 items 剔除，不落 database/syncManager，下游对账/展示自动洁净。
        // 步骤 0（AD-35 R-4）结论：VirtualFileItem.remotePath 在加密库场景为【密文路径】
        // （CryptomatorFormat.listDirectory L156/L202/L262/L284：itemPath = 密文 dirPath + 密文 ciphertext name），
        // 而 shouldIgnore 规则匹配的是【明文路径】（用户视角）。故 checkPath 必须用明文 name
        // + 明文 parentPath 拼接构造，禁用 item.remotePath（否则密文路径匹配明文规则=闸门静默失效，AD-27 同型）。
        let ignoreEngine = IgnoreRuleEngine.shared
        let parentPlaintextPath = plaintextParentPath(for: directoryId)
        let filteredItems = rawItems.filter { item in
            let checkPath = parentPlaintextPath.isEmpty ? item.name : "\(parentPlaintextPath)/\(item.name)"
            return !ignoreEngine.shouldIgnore(path: checkPath, name: item.name, isDirectory: item.isDirectory, vaultId: vaultId)
        }
        var items: [VirtualFileItem] = []
        var projectedSlots: [String: VFSFileSlotSnapshot] = [:]
        var heldSlotOwners = Set<String>()
        for raw in filteredItems {
            guard !raw.isDirectory, let path = raw.remotePath, let slot = try database.fileSlotSnapshot(remotePath: path) else {
                items.append(raw); continue
            }
            if let owner = slot.visibleOwner { heldSlotOwners.insert(owner) }
            if verifiedVacantSlots[path] == slot { items.append(raw); continue }
            // Only project a clean, stable slot that was already settled before
            // this network request. An A response arriving while B/C are accepted
            // is not their ETag/content; leave pending local presentation intact.
            guard slotBaseline[path] == slot, slot.activeHiddenOwners == 0, slot.reservation == nil,
                  let owner = slot.visibleOwner, let baseline = absenceBaseline[owner],
                  baseline.metadata?.syncStatus.protectsLocalChanges == false,
                  !syncManager.hasPendingOperation(fileId: owner),
                  !syncManager.hasUnresolvedWALOperation(objectIds: [owner]) else { continue }
            projectedSlots[path] = slot
            items.append(VirtualFileItem(id: owner, name: raw.name, isDirectory: false, size: raw.size,
                modifiedAt: raw.modifiedAt, parentId: raw.parentId, syncStatus: raw.syncStatus,
                remotePath: raw.remotePath, etag: raw.etag))
            heldSlotOwners.remove(owner)
        }
        
        // DEF-112: 远端为准自愈——旧子项枚举失败 nil→空集兜底→跳过差量删除，不影响远端语义（§6.2(b) 组3 枚举查询）
        let previousItems = (try? database.listChildren(parentId: directoryId)) ?? []
        let previousById = Dictionary(uniqueKeysWithValues: previousItems.map { ($0.id, $0) })
        let previousIds = Set(previousById.keys)
        var currentIds = Set(items.map { $0.id })
        let deletedIds = previousIds.subtracting(currentIds)
        // Serialize absence cleanup with create acceptance and upload receipts.
        // The authoritative queue/WAL and persisted metadata are rechecked inside
        // the same cross-process lease; missing proof means preserve the item.
        var retainedMissingIds = heldSlotOwners
        // A wrapper can be listed while its tiny dir.c9r pointer is temporarily
        // unreadable (e.g. delete/recreate overlap). Its omission is not proof
        // the settled directory is gone. Check the real wrapper outside the
        // commit lease; a verified different UUID from a fresh listing is the
        // only positive replacement evidence, never a path-only cache hit.
        var protectedDirectoryAbsence = Set<String>()
        let listedDirectoryPaths = Set(items.filter(\.isDirectory).compactMap(\.remotePath))
        for id in deletedIds {
            guard let old = absenceBaseline[id]?.item, old.isDirectory, let path = old.remotePath,
                  !listedDirectoryPaths.contains(path) else { continue }
            do {
                if try await storageClient.currentResource(path: path) != nil { protectedDirectoryAbsence.insert(id) }
            } catch StorageError.notFound { }
            catch StorageError.serverError(let code, _) where code == 404 { }
            catch { protectedDirectoryAbsence.insert(id) }
        }
        retainedMissingIds.formUnion(protectedDirectoryAbsence)
        var retiredForNotification = Set<String>()
        // A listing cannot prove absence of a new, pending, or already held
        // owner. Exclude these conservatively before taking the cross-process
        // commit lease; only genuinely settled candidates can be retired. This
        // avoids requerying thousands of accepted uploads under the write lock.
        let absenceCandidates = deletedIds.filter { id in
            guard rawListing.isComplete, !heldSlotOwners.contains(id), !protectedDirectoryAbsence.contains(id), let baseline = absenceBaseline[id],
                  baseline.metadata?.syncStatus.protectsLocalChanges != true else {
                retainedMissingIds.insert(id)
                return false
            }
            return true
        }
        if !absenceCandidates.isEmpty {
        try syncManager.withJournalCommit {
        let currentChildren = Dictionary(uniqueKeysWithValues: try database.listChildren(parentId: directoryId).map { ($0.id, $0) })
        for delId in absenceCandidates {
            if let old = absenceBaseline[delId]?.item, let path = old.remotePath,
               let currentSlot = try database.fileSlotSnapshot(remotePath: path) {
                // A missing entry cannot retire a newly reserved/pending owner or
                // a slot that changed while the listing was in flight.
                guard slotBaseline[path] == currentSlot, currentSlot.visibleOwner == delId,
                      currentSlot.activeHiddenOwners == 0, currentSlot.reservation == nil,
                      absenceBaseline[delId]?.metadata?.syncStatus.protectsLocalChanges == false,
                      !heldSlotOwners.contains(delId) else { retainedMissingIds.insert(delId); continue }
            }
            guard let baseline = absenceBaseline[delId],
                  let current = currentChildren[delId],
                  try database.stableItemIdentifier(for: delId) == baseline.identity,
                  current.name == baseline.item.name, current.parentId == baseline.item.parentId,
                  current.modifiedAt == baseline.item.modifiedAt, current.size == baseline.item.size,
                  current.remotePath == baseline.item.remotePath,
                  try syncManager.getMetadataPersistent(fileId: delId) == baseline.metadata
            else { retainedMissingIds.insert(delId); continue }
            let subtree = Set(try database.subtreeItemIds(directoryId: delId)).union([delId])
            if syncManager.hasUnresolvedWALOperation(objectIds: subtree) ||
                subtree.contains(where: { syncManager.hasPendingOperation(fileId: $0) }) {
                retainedMissingIds.insert(delId)
                continue
            }
            // A child may have completed a mutation after the parent listing
            // started, even if the parent row itself did not change.
            if try subtree.contains(where: { id in
                guard let metadata = try syncManager.getMetadataPersistent(fileId: id) else { return false }
                return (metadata.lastSyncTime.map { $0 >= listingStartedAt } ?? false)
                    || (metadata.localModifiedAt.map { $0 >= listingStartedAt } ?? false)
            }) {
                retainedMissingIds.insert(delId)
                continue
            }
            if let meta = try syncManager.getMetadataPersistent(fileId: delId),
               meta.syncStatus.protectsLocalChanges {
                continue
            }
            // REQ001-C.2.1.1 / FR-13 deletedIds 对账豁免：被 shouldIgnore 命中的条目
            // 不得误判为「远端已删除」——防规则生效后重枚举误删此前（规则加载前）落库的应忽略条目。
            // 复用上方已构造的明文 parentPlaintextPath（previousItems 均为 directoryId 的子项）。
            // 被忽略条目保留在 DB 但不返回（非破坏性），D-09 补推走 reconciliation 既有语义清理（R-1α，不吸收）。
            if let prev = previousById[delId] {
                let prevCheckPath = parentPlaintextPath.isEmpty ? prev.name : "\(parentPlaintextPath)/\(prev.name)"
                if ignoreEngine.shouldIgnore(path: prevCheckPath, name: prev.name, isDirectory: prev.isDirectory, vaultId: vaultId) {
                    continue
                }
            }
            if try database.getAllDescendantFileIds(directoryId: delId).contains(where: { try syncManager.getMetadataPersistent(fileId: $0)?.syncStatus.protectsLocalChanges == true }) {
                var protected = syncManager.getMetadata(fileId: delId) ?? FileMetadata(fileId: delId, name: previousById[delId]?.name ?? delId, parentId: directoryId, isDirectory: true, syncStatus: .conflict)
                protected.syncStatus = .conflict
                syncManager.updateMetadata(protected)
                continue
            }
            // DEF-043 B0-F05：对账删除墓碑桥——物理清理前写 sync_v2.db sync_tombstones 最小防复活元数据
            //（spec §1.5）。remote_confirmed=true（进 deletedIds=远端已删）。do/catch+Logger fail-open
            //（同 recordEnumeratedItems :234 范式）：墓碑写失败不阻断对账清理（fail-open，下轮 reconciliation 补建）。
            // 偏离裁决：不移入 withJournalCommit（L194）——桥自开 syncDatabase.withTransaction 已闭合防复活，
            // 与 VFS DB 事务无嵌套（withJournalCommit 嵌套支持未验证，保守独立）。
            // remotePath/name/etag 优先取 syncManager.getMetadata，fallback previousItems（best-available）。
            let delMeta = syncManager.getMetadata(fileId: delId)
            let delPrev = previousById[delId]
            do {
                try syncManager.recordTombstone(objectId: delId,
                                                name: delMeta?.name ?? delPrev?.name ?? delId,
                                                remotePath: delMeta?.remotePath ?? delPrev?.remotePath ?? "",
                                                baseEtag: delMeta?.etag, remoteConfirmed: true)
            } catch {
                Logger.shared.error(.sync, "DEF-043 B0-F05 reconciliation deletion tombstone write failed (fail-open; retry in next reconciliation): vaultId=\(vaultId) objectId=\(delId) \(error.localizedDescription)")
            }
            let subtreeIds = (try? database.subtreeItemIds(directoryId: delId)) ?? []
            do {
                try database.deleteFile(id: delId)
                try database.deleteDirectory(id: delId)
                retiredForNotification.insert(delId)
            } catch {
                Logger.shared.error(.sync, "Reconciliation VFS row cleanup failed: vaultId=\(vaultId) objectId=\(delId) \(error.localizedDescription)")
            }
            let idsToMarkDeleted = subtreeIds.isEmpty ? [delId] : subtreeIds
            for targetId in idsToMarkDeleted {
                do {
                    try syncManager.confirmExactRemoteDeletion(objectId: targetId)
                } catch {
                    Logger.shared.error(.sync, "Reconciliation failed to mark sync_v2 row deleted: vaultId=\(vaultId) objectId=\(targetId) \(error.localizedDescription)")
                }
            }
            try? cacheManager.removeCachedFile(fileId: delId)
            cacheManager.removeDirectoryCache(forDirectoryPrefix: delId)
            syncManager.removeMetadata(fileId: delId)
            syncManager.removeDirectoryMetadata(forDirectoryPrefix: delId)
            ThumbnailManager.shared.invalidate(fileId: delId)
            DirectoryThumbnailCatalogManager.shared.removeThumbnail(directoryId: directoryId, fileId: delId)
        }
        }
        }
        // Only notify after the journal/VFS writes are committed. The VFS
        // retirement outbox is durable even if the signaling process exits.
        for retiredId in retiredForNotification {
            syncManager.notifyFileChanged(vaultId: vaultId, fileId: retiredId, parentId: directoryId)
        }
        
        // Fail-closed precompute:
        // - Never auto-clear directory `.error` from a parent listing: `.error` is written
        //   for permanent/auth/permission failures and FileMetadata lacks error provenance.
        // - Only auto-clear directory `.conflict` when the directory exists remotely and
        //   neither legacy `sync_queue`, v2 `sync_operations_wal`, nor subtree metadata
        //   retains any unresolved/protected state.
        var staleConflictDirectoryIds: Set<String> = []
        var conflictDirCandidates: [VirtualFileItem] = []
        for dir in items where dir.isDirectory {
            let status = (try? syncManager.getMetadataPersistent(fileId: dir.id))?.syncStatus ?? syncManager.getMetadata(fileId: dir.id)?.syncStatus
            if status == .error {
                Logger.shared.info(.sync, "ℹ️ Retaining directory .error state (parent listing does not confirm permission, authentication, or I/O recovery): vaultId=\(vaultId) dirId=\(dir.id)")
            } else if status == .conflict {
                conflictDirCandidates.append(dir)
            }
        }
        if !conflictDirCandidates.isEmpty, let allMeta = try? syncManager.getAllMetadataPersistent() {
            for dir in conflictDirCandidates {
                guard !syncManager.hasPendingOperation(fileId: dir.id),
                      let subtreeRows = try? database.subtreeItemIds(directoryId: dir.id) else { continue }
                var subtree = Set(subtreeRows)
                subtree.insert(dir.id)
                var walObjectIds = subtree
                for row in allMeta where subtree.contains(row.parentId) {
                    walObjectIds.insert(row.fileId)
                }
                let hasProtectedMeta = allMeta.contains { row in
                    row.fileId != dir.id
                        && (subtree.contains(row.fileId) || subtree.contains(row.parentId))
                        && (row.syncStatus.protectsLocalChanges || syncManager.hasPendingOperation(fileId: row.fileId))
                }
                let hasPendingSubtreeOp = subtree.contains { $0 != dir.id && syncManager.hasPendingOperation(fileId: $0) }
                let hasUnresolvedWAL = syncManager.hasUnresolvedWALOperation(objectIds: walObjectIds)
                if !hasProtectedMeta && !hasPendingSubtreeOp && !hasUnresolvedWAL {
                    staleConflictDirectoryIds.insert(dir.id)
                } else {
                    Logger.shared.info(.sync, "ℹ️ Retaining directory conflict state: vaultId=\(vaultId) dirId=\(dir.id) hasProtectedMeta=\(hasProtectedMeta) hasPendingSubtreeOp=\(hasPendingSubtreeOp) hasUnresolvedWAL=\(hasUnresolvedWAL)")
                }
            }
        }
        
        var acceptedListingItems: [VirtualFileItem] = []
        var verifiedReadmissions = Set<String>()
        var suppressedListingIds = Set<String>()
        try syncManager.withJournalCommit {
            let liveChildren = Dictionary(uniqueKeysWithValues: try database.listChildren(parentId: directoryId).map { ($0.id, $0) })
            var metadataToBatch: [FileMetadata] = []
            try database.connection.withTransaction {
                for listed in items {
                    var item = listed
                    if !item.isDirectory, let path = item.remotePath, let slot = try database.fileSlotSnapshot(remotePath: path) {
                        if verifiedVacantSlots[path] == slot {
                            guard try !database.hasPendingDirectoryDeleteAtPath(path),
                                  try syncManager.isSettledEnumerationPath(objectId: item.id, path: path) else {
                                suppressedListingIds.insert(item.id); feedComplete = false; continue
                            }
                            item = try database.admitVerifiedExternalFileInVacantSlot(item: item, expectedSlot: slot)
                            currentIds.insert(item.id)
                        } else {
                            // Recheck under the same VFS/metadata commit lease.
                            // Newly managed slots or retired deterministic IDs must
                            // never be upserted from a stale raw positive listing.
                            guard projectedSlots[path] == slot, slot.visibleOwner == item.id,
                                  slot.activeHiddenOwners == 0, slot.reservation == nil,
                                  !syncManager.hasPendingOperation(fileId: item.id),
                                  !syncManager.hasUnresolvedWALOperation(objectIds: [item.id]),
                                  try syncManager.getMetadataPersistent(fileId: item.id)?.syncStatus.protectsLocalChanges == false else {
                                suppressedListingIds.insert(item.id)
                                if let owner = slot.visibleOwner { retainedMissingIds.insert(owner) }
                                continue
                            }
                        }
                    }
                    // A positive entry from an older listing must not recreate
                    // or rename a row whose identity/namespace changed during I/O.
                    if let baseline = absenceBaseline[item.id] {
                        guard let live = liveChildren[item.id],
                              try database.stableItemIdentifier(for: item.id) == baseline.identity,
                              live.name == baseline.item.name, live.parentId == baseline.item.parentId,
                              live.remotePath == baseline.item.remotePath else {
                            suppressedListingIds.insert(item.id)
                            continue
                        }
                    } else if liveChildren[item.id] != nil {
                        suppressedListingIds.insert(item.id)
                        continue
                    }
                    if try database.isHiddenDirectoryDeleteEntry(item.id)
                        || database.hasPendingDirectoryDeleteAtPath(item.remotePath ?? "")
                        || (item.isDirectory && database.hasPendingDirectoryMoveAtSlot(parentId:item.parentId,name:item.name,path:item.remotePath ?? "")) {
                        suppressedListingIds.insert(item.id)
                        continue
                    }
                    let previous = try syncManager.getMetadataPersistent(fileId: item.id)
                    if previous?.syncStatus == .pendingDelete { continue }
                    if retiredBaseline[item.id] != nil {
                        guard let path = item.remotePath, verifiedRemoteReappearances.contains(item.id),
                              previous?.syncStatus.protectsLocalChanges != true,
                              try database.fileSlotSnapshot(remotePath: path) == nil,
                              try syncManager.canReadmitConfirmedRetirement(objectId: item.id, path: path) else {
                            suppressedListingIds.insert(item.id)
                            feedComplete = false
                            continue
                        }
                        // The previous build could already insert the VFS row
                        // while its v2 row stayed deleted. Allocate a fresh
                        // presentation identity even in that recovery case.
                        if liveChildren[item.id] != nil {
                            _ = try database.itemAliasRepo.registerItemIdentity(for: item.id, forceNew: true)
                        }
                        verifiedReadmissions.insert(item.id)
                    }
                    acceptedListingItems.append(item)
                    if var protected = previous, protected.syncStatus.protectsLocalChanges {
                        if item.isDirectory, try database.getDirectory(id: item.id) == nil {
                            try database.insertDirectory(id: item.id, name: item.name, parentId: item.parentId, encryptedId: item.id, remotePath: item.remotePath ?? "", modifiedAt: item.modifiedAt)
                        }
                        protected.remoteModifiedAt = item.modifiedAt
                        protected.remoteETag = item.etag
                        if item.isDirectory && protected.syncStatus == .conflict && staleConflictDirectoryIds.contains(item.id) {
                            protected.syncStatus = .synced
                            Logger.shared.info(.sync, "🧹 Cleared stale directory conflict warning: vaultId=\(vaultId) dirId=\(item.id)")
                        }
                        metadataToBatch.append(protected)
                        continue
                    }
                    if item.isDirectory {
                        try database.insertDirectory(id: item.id, name: item.name, parentId: item.parentId, encryptedId: item.id, remotePath: item.remotePath ?? "", modifiedAt: item.modifiedAt)
                    } else {
                        try database.insertFile(id: item.id, name: item.name, parentId: item.parentId, size: item.size, encryptedName: item.name, remotePath: item.remotePath ?? "", modifiedAt: item.modifiedAt)
                    }
                    let isCached = !item.isDirectory && cacheManager.isCached(fileId: item.id)
                    var metadata = previous ?? FileMetadata(fileId: item.id, name: item.name, parentId: item.parentId,
                        isDirectory: item.isDirectory, syncStatus: item.isDirectory ? .synced : .cloudOnly,
                        remotePath: item.remotePath, size: item.size, remoteModifiedAt: item.modifiedAt, remoteETag: item.etag)
                    metadata.remotePath = item.remotePath
                    metadata.remoteModifiedAt = item.modifiedAt
                    metadata.remoteETag = item.etag
                    // A listing can complete during fetchContents. Only a new revision
                    // may invalidate the in-flight download before its guarded commit.
                    let fetchingSameRevision = previous?.syncStatus == .downloading
                        && ContentRevision.sameStrongETag(previous?.remoteETag, item.etag) && previous?.remotePath == item.remotePath
                    if !item.isDirectory && !fetchingSameRevision {
                        let confirmed = isCached && ContentRevision.sameStrongETag(metadata.etag, item.etag)
                        metadata.syncStatus = confirmed ? .synced : .cloudOnly
                        metadata.downloadProgress = confirmed ? 1 : 0
                        if confirmed { metadata.localPath = cacheManager.localPath(for: item.id).path }
                        if !isCached { metadata.size = item.size }
                    }
                    metadataToBatch.append(metadata)
                }
            }
            if !metadataToBatch.isEmpty { try syncManager.updateMetadataBatchPersistent(metadataToBatch) }
            do { try syncManager.recordEnumeratedItems(acceptedListingItems, verifiedReappearances: verifiedReadmissions) }
            catch { feedComplete = false; Logger.shared.error(.sync, "Filtered directory enumeration persistence failed: \(error.localizedDescription)") }
        }

        // REQ001-C.2.1.3（G-B.3 数据面前置）：枚举落库块尾部追加 sync_v2.db 写入。
        // AD-69④：sync_v2 写失败 catch+Logger error 不阻断枚举展示（v2 并存期=增强不阻断，AD-34 R-2 精神）。
        // The filtered v2 feed was committed under the same journal lease.

        directoryCacheLock.withLock {
            directoryCacheTimestamps[directoryId] = Date()
        }
        
        if remoteOnly { return DirectoryPresentationListing(items: rawItems, isComplete: rawListing.isComplete) }
        var mergedItems = acceptedListingItems.compactMap { item -> VirtualFileItem? in
            if let meta = syncManager.getMetadata(fileId: item.id), meta.syncStatus == .pendingDelete {
                return nil
            }
            var localItem = (try? getItem(id: item.id)) ?? item
            if let metadata = syncManager.getMetadata(fileId: item.id) {
                localItem.syncStatus = metadata.syncStatus
                localItem.etag = metadata.etag
                localItem.localPath = metadata.localPath
            }
            return localItem
        }
        // Publish retained, concurrent local children to Finder rather than
        // letting a stale listing drop their icons. Online-only browsing has
        // already returned the unmodified remote snapshot above.
        for prev in try database.listChildren(parentId: directoryId) {
            if !currentIds.contains(prev.id) || suppressedListingIds.contains(prev.id) {
                if retainedMissingIds.contains(prev.id) || suppressedListingIds.contains(prev.id) || absenceBaseline[prev.id] == nil {
                    var retained = prev
                    if let meta = try syncManager.getMetadataPersistent(fileId: prev.id) {
                        if meta.syncStatus == .pendingDelete { continue }
                        retained.syncStatus = meta.syncStatus
                        retained.etag = meta.etag
                        retained.localPath = meta.localPath
                    }
                    mergedItems.append(retained)
                    continue
                }
                let path = parentPlaintextPath.isEmpty ? prev.name : "\(parentPlaintextPath)/\(prev.name)"
                if let meta = syncManager.getMetadata(fileId: prev.id),
                   meta.syncStatus.protectsLocalChanges || ignoreEngine.hasExactFileExclusion(vaultId: vaultId, path: path) {
                    var protected = prev
                    protected.syncStatus = meta.syncStatus
                    protected.etag = meta.etag
                    mergedItems.append(protected)
                }
            }
        }
        return DirectoryPresentationListing(items: mergedItems, isComplete: rawListing.isComplete && feedComplete)
    }
    
    /// 构造目录的明文相对路径（从 ROOT 起按明文目录名拼接），供 shouldIgnore 规则匹配。
    /// REQ001-C.2.1.1 步骤 0（AD-35 R-4）：VirtualFileItem.remotePath 在加密库场景为密文路径，
    /// 规则匹配基准必须是明文路径，故独立构造（数据库 directories.name 存的是解密后的明文）。
    /// ROOT 或未登记目录返回 ""（此时仅用 item.name 做匹配，覆盖多数 ignore 模式如 *.tmp / node_modules/）。
    private func plaintextParentPath(for directoryId: String) -> String {
        if directoryId == "ROOT" || directoryId.isEmpty {
            return ""
        }
        var components: [String] = []
        var currentId: String? = directoryId
        var visited = Set<String>()
        while let dirId = currentId, dirId != "ROOT", !dirId.isEmpty, !visited.contains(dirId) {
            visited.insert(dirId)
            // DEF-112: 远端为准自愈——目录存在性判定失败 nil→break 用已收集明文段兜底，不影响远端语义（§6.2(b) 组7 存在性）
            guard let dir = try? database.getDirectory(id: dirId) else { break }
            components.insert(dir.name, at: 0)
            currentId = dir.parentId
        }
        return components.joined(separator: "/")
    }
    
    // MARK: - 目录创建
    
    public func createDirectory(name: String, parentId: String) async throws -> VirtualFileItem {
        let remotePath = try cryptomatorFormat.getDirectoryRemotePath(name: name, parentDirId: cryptomatorFormat.dirIdData(from: parentId)).remotePath
        let (lease, chains) = try acquireNamespaceLease(parents: [parentId], slots: [.init(parentId: parentId, name: name)], remotePaths: [remotePath])
        defer { lease.release() }
        guard try !database.hasPendingDirectoryDeleteAtSlot(parentId:parentId,name:name,path:remotePath),
              try !database.hasPendingDirectoryMoveAtSlot(parentId:parentId,name:name,path:remotePath) else {
            throw StorageError.serverError(statusCode: 423, message: "Directory deletion still owns this destination")
        }
        let parentDirId = cryptomatorFormat.dirIdData(from: parentId)
        let item = try await cryptomatorFormat.createDirectory(name: name, parentDirId: parentDirId)
        do { try verifyNamespaceChains(chains) }
        catch { throw StorageError.indeterminateMutation("Remote directory created but local namespace changed; reconcile identity before retry") }
        try insertItemIntoDatabase(item)
        return item
    }
    
    /// Replays an offline mkdir without changing the parent IDs of its pending children.
    public func createDirectory(name: String, parentId: String, directoryId: String) async throws -> VirtualFileItem {
        let remotePath = try cryptomatorFormat.getDirectoryRemotePath(name: name, parentDirId: cryptomatorFormat.dirIdData(from: parentId)).remotePath
        let (lease, chains) = try acquireNamespaceLease(parents: [parentId], exclusiveDirectories: [directoryId],
            slots: [.init(parentId: parentId, name: name)], remotePaths: [remotePath])
        defer { lease.release() }
        guard try !database.hasPendingDirectoryDeleteAtSlot(parentId:parentId,name:name,path:remotePath),
              try !database.hasPendingDirectoryMoveAtSlot(parentId:parentId,name:name,path:remotePath) else {
            throw StorageError.serverError(statusCode: 423, message: "Directory deletion still owns this destination")
        }
        let item = try await cryptomatorFormat.createDirectory(name: name, parentDirId: cryptomatorFormat.dirIdData(from: parentId), directoryId: directoryId)
        do { try verifyNamespaceChains(chains) }
        catch { throw StorageError.indeterminateMutation("Remote directory created but local namespace changed; reconcile identity before retry") }
        try insertItemIntoDatabase(item)
        return item
    }

    // MARK: - 上传
    
    public func uploadFile(localURL: URL, name: String, parentId: String) async throws -> VirtualFileItem {
        try await uploadFile(localURL: localURL, name: name, parentId: parentId, mode: .createIfAbsent)
    }

    public func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?) async throws -> VirtualFileItem {
        try await uploadFile(localURL: localURL, name: name, parentId: parentId, expectedETag: expectedETag, progress: nil)
    }

    public func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        let mode: StorageWriteMode
        if let etag = expectedETag {
            mode = .replace(expectedETag: etag)
        } else {
            mode = .createIfAbsent
        }
        return try await uploadFile(localURL: localURL, name: name, parentId: parentId, mode: mode, progress: progress)
    }

    public func uploadFile(localURL: URL, name: String, parentId: String, mode: StorageWriteMode) async throws -> VirtualFileItem {
        try await uploadFile(localURL: localURL, name: name, parentId: parentId, mode: mode, progress: nil)
    }

    public func uploadFileForSync(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        let mode: StorageWriteMode = expectedETag.map { .replace(expectedETag: $0) } ?? .createIfAbsent
        return try await performUpload(localURL: localURL, name: name, parentId: parentId, mode: mode,
                                       progress: progress, materializeLocally: false)
    }

    /// Remote-only proof: never insert VFS rows, cache bytes, or metadata here.
    public func verifyUploadForSync(localURL: URL, name: String, parentId: String, acceptedSize: Int64, acceptedModifiedAt: Date) async throws -> VirtualFileItem? {
        try await cryptomatorFormat.verifyUploadForSync(
            localURL: localURL,
            name: name,
            parentDirId: cryptomatorFormat.dirIdData(from: parentId),
            acceptedSize: acceptedSize,
            acceptedModifiedAt: acceptedModifiedAt
        )
    }

    public func uploadFile(localURL: URL, name: String, parentId: String, mode: StorageWriteMode, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        try await performUpload(localURL: localURL, name: name, parentId: parentId, mode: mode,
                                progress: progress, materializeLocally: true)
    }

    private func performUpload(localURL: URL, name: String, parentId: String, mode: StorageWriteMode,
                               progress: ((Double) -> Void)?, materializeLocally: Bool) async throws -> VirtualFileItem {
        let parentDirId = cryptomatorFormat.dirIdData(from: parentId)
        if materializeLocally {
            let path = try cryptomatorFormat.getFileRemotePath(name: name, parentDirId: parentDirId).remotePath
            guard try !database.isManagedFileSlot(remotePath: path) else {
                throw StorageError.serverError(statusCode: 423, message: "Managed slot upload must use durable acceptance")
            }
        }
        let item: VirtualFileItem
        do {
            item = try await cryptomatorFormat.uploadFile(localURL: localURL, name: name, parentDirId: parentDirId, mode: mode, progress: progress)
        } catch {
            if (error as? StorageError)?.isPreconditionFailure == true {
                // Queue-owned uploads are remote-only until their durable completion
                // receipt is committed. A 412 must not create cache, metadata, VFS,
                // or auto-fork state under a path key whose owner may have changed.
                guard materializeLocally else { throw error }
                let (fileC9rPath, _, encName, _) = (try? cryptomatorFormat.getFileRemotePath(name: name, parentDirId: parentDirId)) ?? ("", false, "", nil)
                let fileId = "file_\(encName)"
                // DEF-042②：try?→do/catch+Logger；cacheFile 失败 localPath=nil（不指向虚构路径）
                do {
                    try cacheManager.cacheFile(fileId: fileId, from: localURL)
                } catch {
                    Logger.shared.warning(.sync, "createIfAbsent cacheFile(412) failed: \(fileId): \(error)")
                }
                let cachePath = cacheManager.localPath(for: fileId).path
                let cachedOK = cacheManager.isCached(fileId: fileId)
                let attrs = (try? FileManager.default.attributesOfItem(atPath: localURL.path)) ?? [:]
                let fileSize = attrs[.size] as? Int64 ?? 0
                syncManager.updateMetadata(FileMetadata(
                    fileId: fileId,
                    name: name,
                    parentId: parentId,
                    isDirectory: false,
                    syncStatus: .conflict,
                    localPath: cachedOK ? cachePath : nil,
                    remotePath: fileC9rPath,
                    size: fileSize,
                    localModifiedAt: Date()
                ))
                // REQ001-C.4.2 / AD-20 O-1：412 自动分叉（sync-spec §4.2 四步，加密分支）
                // 范围门限：C.4.2=modifyContent(.replace)；createIfAbsent 的 412=「文件已存在」属 C.4.1（AD-20 O-4），
                // 仅保留冲突标记+throw，不分叉。
                // R1 返修：do/catch 替代 try?。成功→返回分叉后原对象（不再 rethrow 412）；
                // 失败→rethrow 原 412（download-first 保证零副作用，Execution 保留重试幂等分叉）。
                if case .replace = mode {
                    let uploadError = error
                    let resolver = SyncConflictResolver()
                    do {
                        let forkedETag = try await resolver.autoForkOnPreconditionFailure(
                            fileId: fileId,
                            storageClient: storageClient,
                            isEncrypted: true,
                            vaultId: vaultId,
                            downloadConflict: { [cryptomatorFormat] _, remotePath, dest in
                                return try await cryptomatorFormat.downloadFile(remotePath: remotePath, to: dest, expectedETag: nil)
                            },
                            syncManager: syncManager,
                            cacheManager: cacheManager)
                        let forkedMeta = syncManager.getMetadata(fileId: fileId)
                        // DEF-118（C.4.2 评审 🟢4）：try? 自愈镜像——分叉后原对象已转 .synced（persistRestored 落元数据），
                        // 此处 best-effort 把 VirtualFileItem 同步进 DB；失败时 DB 与 metadata 轻微不一致，
                        // 下次枚举自愈（不阻断分叉成功路径，WAL/元数据为权威事实源）。
                        // DEF-112: 远端为准自愈——冲突分叉后本地登记失败→下次枚举对账补登，不影响远端语义（§6.2(b) 组5 写入记录）
                        try? insertItemIntoDatabase(VirtualFileItem(
                            id: fileId, name: name, isDirectory: false, size: fileSize,
                            modifiedAt: forkedMeta?.localModifiedAt ?? Date(),
                            parentId: parentId, syncStatus: .synced,
                            localPath: cachePath, remotePath: fileC9rPath,
                            etag: forkedETag ?? forkedMeta?.etag))
                        // DEF-118（C.4.2 🟢3）：下行 return 的 size=本地新内容大小（fileSize，非远端版本大小）；
                        // 语义可接受——persistRestored 已把远端字节发布到 cachePath，size 沿用本地待上传副本大小。
                        return VirtualFileItem(
                            id: fileId, name: name, isDirectory: false, size: fileSize,
                            modifiedAt: forkedMeta?.localModifiedAt ?? Date(),
                            parentId: parentId, syncStatus: .synced,
                            localPath: cachePath, remotePath: fileC9rPath,
                            etag: forkedETag ?? forkedMeta?.etag)
                    } catch {
                        // 分叉失败（download-first 保证零副作用）：保留 .conflict 标记，rethrow 原 412
                        throw uploadError
                    }
                }
            }
            throw error
        }
        // 队列上传只返回远端确认项，不在这里物化任何 VFS/cache/metadata。
        // 这样 alias 检查与写入之间不存在 TOCTOU；持久 completion receipt 在
        // 本地提交点按上传前捕获的稳定身份统一协调，包括 T==S 与来源键复用。
        guard materializeLocally else { return item }
        try insertItemIntoDatabase(item)

        // The caller still owns the input. When Finder manages materialization,
        // a successful direct upload must not create a permanent plaintext copy.
        if !cacheManager.systemManagedStorage {
            do {
                try cacheManager.cacheFile(fileId: item.id, from: localURL)
            } catch {
                Logger.shared.warning(.sync, "createIfAbsent cacheFile failed: \(item.id): \(error)")
            }
        }
        let cachePath = cacheManager.localPath(for: item.id).path
        let cachedOK = !cacheManager.systemManagedStorage && cacheManager.isCached(fileId: item.id)
        let committedStatus: SyncStatus = cacheManager.systemManagedStorage ? .cloudOnly : .synced
        syncManager.updateMetadata(FileMetadata(
            fileId: item.id,
            name: item.name,
            parentId: item.parentId,
            isDirectory: false,
            syncStatus: committedStatus,
            localPath: cachedOK ? cachePath : nil,
            remotePath: item.remotePath ?? "",
            size: item.size,
            localModifiedAt: item.modifiedAt,
            remoteModifiedAt: item.modifiedAt,
            etag: item.etag,
            remoteETag: item.etag,
            lastSyncTime: Date()
        ))
        var presentation = item
        presentation.syncStatus = committedStatus
        presentation.localPath = cachedOK ? cachePath : nil
        return presentation
    }
    
    // MARK: - 下载
    
    public func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)? = nil) async throws {
        _ = try await downloadFile(fileId: fileId, to: destinationURL, expectedETag: nil, progress: progress)
    }

    public func downloadFile(fileId: String, to destinationURL: URL, expectedETag: String?, progress: ((Double) -> Void)? = nil) async throws -> String? {
        // DEF-112: 远端为准自愈——文件存在性判定失败 nil→throw fileNotFound 走远端兜底（§6.2(b) 组7 存在性）
        var file = try? database.getFile(id: fileId)
        if file == nil && !fileId.hasPrefix("file_") {
            // DEF-112: 远端为准自愈——文件存在性回退查询失败 nil→throw fileNotFound（§6.2(b) 组7 存在性）
            file = try? database.getFile(id: "file_\(fileId)")
        }
        guard let file = file else {
            throw VFSError.fileNotFound
        }
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let temporary = destinationURL.deletingLastPathComponent().appendingPathComponent("download-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temporary) }
        let deliveredETag = try await cryptomatorFormat.downloadFile(remotePath: file.remotePath, to: temporary, expectedETag: expectedETag, progress: progress)
        try syncManager.withJournalCommit {
            var metadata = try syncManager.getMetadataPersistent(fileId: file.id) ?? FileMetadata(fileId: file.id, name: file.name, parentId: file.parentId, isDirectory: false, syncStatus: .synced)
            let pending = try syncManager.queue.itemsForFilePersistent(fileId: file.id)
            let protectsEdit = metadata.syncStatus.protectsLocalChanges || !pending.isEmpty
            if protectsEdit && (metadata.localPath == destinationURL.path || cacheManager.localPath(for: file.id).standardizedFileURL == destinationURL.standardizedFileURL) {
                throw SyncError.operationFailed("A newer local edit arrived during download")
            }
            guard rename(temporary.path, destinationURL.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if !protectsEdit {
                metadata.etag = deliveredETag
                metadata.remoteETag = deliveredETag
                metadata.remotePath = file.remotePath
                metadata.syncStatus = .synced
                metadata.localPath = destinationURL.path
                metadata.lastSyncTime = Date()
                try syncManager.updateMetadataPersistent(metadata)
                _ = recentForkLock.withLock { recentlyForkedETags.removeValue(forKey: file.id) }
            }
        }
        return deliveredETag
    }

    public func readRange(fileId: String, range: ClosedRange<Int64>) async throws -> Data {
        try await readRange(fileId: fileId, range: range, expectedETag: nil)
    }

    public func readRange(fileId: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        // DEF-112: 远端为准自愈——文件存在性判定失败 nil→throw fileNotFound 走远端兜底（§6.2(b) 组7 存在性）
        var file = try? database.getFile(id: fileId)
        if file == nil && !fileId.hasPrefix("file_") {
            // DEF-112: 远端为准自愈——文件存在性回退查询失败 nil→throw fileNotFound（§6.2(b) 组7 存在性）
            file = try? database.getFile(id: "file_\(fileId)")
        }
        guard let file = file else {
            throw VFSError.fileNotFound
        }
        let totalCipherSize = CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: file.size)
        return try await cryptomatorFormat.readCleartextRange(
            remotePath: file.remotePath,
            cleartextRange: range,
            totalCiphertextSize: totalCipherSize, expectedETag: expectedETag
        )
    }
    
    // MARK: - 删除
    
    public func delete(itemId: String) async throws {
        try await delete(itemId: itemId, validate: { _ in })
    }

    /// A settled recursive delete must not use a cold or incomplete local index
    /// as authority for the remote subtree.  Capture canonical directory
    /// pointers, physical membership and file revisions *before* hiding the
    /// root. This performs reads only under the caller's exclusive namespace
    /// lease. Unknown layout, conflicting revisions, or an inaccessible
    /// server leaves the original namespace visible and no delete is accepted.
    private func completeSettledDirectoryDeletionIndex(root: VirtualFileItem,
        previous: [FileMetadata]) async throws {
        let settled: (SyncStatus) -> Bool = { $0 == .synced || $0 == .cloudOnly }
        var priorByPath: [String: FileMetadata] = [:]
        for old in previous {
            guard let path = old.remotePath, !path.isEmpty,
                  priorByPath.updateValue(old, forKey: path) == nil else {
                throw StorageError.indeterminateMutation("Directory deletion index has ambiguous membership")
            }
        }
        guard let rootPath = root.remotePath else { throw StorageError.invalidOperation }
        var stack: [(SingleWriterDeleteNode, Int)] = [
            (.init(name: root.name, parentId: root.parentId, entryPath: rootPath, directoryId: root.id), 0)
        ]
        var seenDirectories = Set<String>()
        var seenPaths = Set<String>()
        var observed: [String: FileMetadata] = [:]
        while let (node, depth) = stack.popLast() {
            try Task.checkCancellation()
            guard depth <= 128, seenPaths.count < 100_000,
                  let directoryId = node.directoryId, seenDirectories.insert(directoryId).inserted,
                  seenPaths.insert(node.entryPath).inserted else {
                throw StorageError.indeterminateMutation("Directory deletion tree is cyclic or exceeds the verification bound")
            }
            let frame = try await cryptomatorFormat.prepareSingleWriterDeleteFrame(node: node)
            // An absent root or an absent child is not permission to adopt a
            // new occupant, even when the old logical name still exists.
            guard !frame.actions.isEmpty else {
                throw StorageError.indeterminateMutation("Directory deletion owner is absent during admission")
            }
            let listing = try await listDirectorySnapshot(directoryId: directoryId, remoteOnly: false)
            guard listing.isComplete, listing.items.count == frame.children.count else {
                throw StorageError.indeterminateMutation("Directory deletion cannot capture complete physical membership")
            }
            var byPath: [String: VirtualFileItem] = [:]
            for item in listing.items {
                guard let path = item.remotePath, byPath.updateValue(item, forKey: path) == nil else {
                    throw StorageError.indeterminateMutation("Directory deletion listing has ambiguous paths")
                }
            }
            for child in frame.children {
                guard let item = byPath[child.entryPath], item.name == child.name,
                      item.parentId == directoryId, item.isDirectory == (child.directoryId != nil),
                      item.isDirectory == false || item.id == child.directoryId,
                      var meta = try syncManager.getMetadataPersistent(fileId: item.id),
                      meta.name == item.name, meta.parentId == directoryId, meta.remotePath == child.entryPath,
                      meta.isDirectory == item.isDirectory, settled(meta.syncStatus),
                      !syncManager.hasPendingOperation(fileId: item.id),
                      !syncManager.hasUnresolvedWALOperation(objectIds: [item.id]) else {
                    throw StorageError.indeterminateMutation("Directory deletion cannot prove the exact settled child owner")
                }
                if let prior = priorByPath[child.entryPath] {
                    guard prior.fileId == meta.fileId, prior.parentId == meta.parentId,
                          prior.name == meta.name, prior.isDirectory == meta.isDirectory else {
                        throw StorageError.indeterminateMutation("Directory deletion child ownership changed")
                    }
                }
                if item.isDirectory {
                    stack.append((child, depth + 1))
                } else {
                    guard seenPaths.insert(child.entryPath).inserted, seenPaths.count <= 100_000,
                          let resource = try await storageClient.currentResource(path: child.entryPath),
                          !resource.isDirectory, resource.path == child.entryPath,
                          let tag = ContentRevision.canonicalStrongETag(resource.etag), tag != "\"*\"" else {
                        throw StorageError.indeterminateMutation("Directory deletion requires an exact file revision")
                    }
                    // A newly discovered file may acquire a baseline; an
                    // already known file may not advance its previous baseline
                    // just because the fresh listing saw a different version.
                    let old = priorByPath[child.entryPath]
                    for baseline in [old?.etag, old?.remoteETag, meta.etag, meta.remoteETag].compactMap({$0}) {
                        guard ContentRevision.sameStrongETag(baseline, tag) else {
                            throw StorageError.serverError(statusCode: 412, message: "Directory deletion child revision changed")
                        }
                    }
                    meta.remoteETag = tag
                }
                guard observed.updateValue(meta, forKey: meta.fileId) == nil else {
                    throw StorageError.indeterminateMutation("Directory deletion repeats a child identity")
                }
            }
        }
        // Never leave a stale metadata descendant in the accepted subtree, or
        // silently omit an item from the physical proof. Recheck under the
        // same namespace admission before committing the exact revisions.
        let indexed = try syncManager.directoryDescendantsPersistent(forDirectoryId: root.id)
        let rootNode = SingleWriterDeleteNode(name: root.name, parentId: root.parentId, entryPath: rootPath, directoryId: root.id)
        let currentFrame = try await cryptomatorFormat.prepareSingleWriterDeleteFrame(node: rootNode)
        let directPaths = Set(indexed.filter {$0.parentId == root.id}.compactMap(\.remotePath))
        guard Set(indexed.map(\.fileId)) == Set(observed.keys),
              !currentFrame.actions.isEmpty, Set(currentFrame.children.map(\.entryPath)) == directPaths,
              try cryptomatorFormat.getDirectoryRemotePath(name: root.name,
                parentDirId: cryptomatorFormat.dirIdData(from: root.parentId)).remotePath == rootPath else {
            throw StorageError.indeterminateMutation("Directory deletion membership or root identity changed")
        }
        try syncManager.withJournalCommit {
            let latest = try syncManager.directoryDescendantsPersistent(forDirectoryId: root.id)
            guard Set(latest.map(\.fileId)) == Set(observed.keys) else {
                throw StorageError.indeterminateMutation("Directory deletion index changed during admission")
            }
            for current in latest {
                guard let expected = observed[current.fileId], current.name == expected.name,
                      current.parentId == expected.parentId, current.remotePath == expected.remotePath,
                      current.isDirectory == expected.isDirectory, settled(current.syncStatus),
                      current.etag == expected.etag,
                      !syncManager.hasPendingOperation(fileId: current.fileId),
                      !syncManager.hasUnresolvedWALOperation(objectIds: [current.fileId]) else {
                    throw StorageError.indeterminateMutation("Directory deletion child changed during admission")
                }
                if !current.isDirectory, let revision = current.remoteETag {
                    guard ContentRevision.sameStrongETag(revision, expected.remoteETag) else {
                        throw StorageError.indeterminateMutation("Directory deletion observed revision changed")
                    }
                }
            }
            // Preserve current local cache/transfer bookkeeping; only bind
            // strong remote file revisions to the independently verified paths.
            let updates = latest.compactMap { row -> FileMetadata? in
                guard !row.isDirectory, let revision = observed[row.fileId]?.remoteETag else { return nil }
                var exact = row
                exact.remoteETag = revision
                return exact
            }
            try syncManager.updateMetadataBatchPersistent(updates)
        }
    }

    /// Compatibility execution under the exact same namespace lease as the
    /// final caller-version validation; the logical operation entry owns policy.
    public func delete(itemId: String, validate: (VirtualFileItem) throws -> Void) async throws {
        let remotePath: String
        let isDir: Bool
        let itemName: String
        let itemParentId: String
        if let f = try database.getFile(id: itemId) {
            remotePath = f.remotePath
            isDir = false
            itemName = f.name
            itemParentId = f.parentId
        } else if let d = try database.getDirectory(id: itemId) {
            remotePath = d.remotePath
            isDir = true
            itemName = d.name
            itemParentId = d.parentId ?? rootId
        } else if let meta = syncManager.getMetadata(fileId: itemId), let mPath = meta.remotePath, !mPath.isEmpty {
            remotePath = mPath
            isDir = meta.isDirectory
            itemName = meta.name
            itemParentId = meta.parentId
        } else {
            Logger.shared.error(.sync, "delete: Cannot resolve real remote path for \(itemId), aborting")
            throw VFSError.fileNotFound
        }

        let stableBefore = try database.stableItemIdentifier(for: itemId)
        let (namespaceLease, namespaceChains) = try acquireNamespaceLease(parents: [itemParentId],
            exclusiveDirectories: isDir ? [itemId] : [], slots: [.init(parentId: itemParentId, name: itemName)], remotePaths: [remotePath])
        defer { namespaceLease.release() }
        // Re-resolve after admission; do not accept a stale source/path under a
        // different object identity. The metadata-only historical fallback stays fail-closed.
        guard try database.stableItemIdentifier(for: itemId) == stableBefore,
              let current = try getItem(id: itemId), current.isDirectory == isDir,
              current.parentId == itemParentId, current.name == itemName, current.remotePath == remotePath else {
            throw StorageError.serverError(statusCode: 412, message: "Deletion namespace source changed; retry")
        }
        try validate(current)
        let deletionMetadata = try syncManager.getMetadataPersistent(fileId: itemId)
        if isDir && deletionMetadata?.syncStatus == .pendingMove {
            throw StorageError.serverError(statusCode: 423, message: "Directory deletion waits for unresolved pointer move")
        }
        if !isDir,
           let currentETag = deletionMetadata?.etag,
           recentForkLock.withLock({ recentlyForkedETags[itemId] == currentETag }) {
            throw StorageError.serverError(
                statusCode: 412,
                message: "Auto-fork guard: remote winner has not been read since previous conflict fork; refusing stale delete"
            )
        }
        let isLocalOnly = deletionMetadata?.syncStatus == .localOnly
        var descendants = isDir ? try syncManager.directoryDescendantsPersistent(forDirectoryId: itemId) : []
        // The typed experimental path has its own journal and proofs. The
        // ordinary version-aware backend must also safely handle unopened
        // directories. Preserve the established cancellation/dependency path
        // for unfinished local uploads; only settled trees enter this proof.
        if isDir, storageClient.requiresVerifiedDirectoryDeleteAdmission,
           !FileSlotTimelineFeature.isEnabled(forVaultId: vaultId, qualifiedEncryptedStorage: storageClient.supportsProductionVaultTrash),
           deletionMetadata?.syncStatus == .synced || deletionMetadata?.syncStatus == .cloudOnly,
           descendants.allSatisfy({$0.syncStatus == .synced || $0.syncStatus == .cloudOnly}),
           !syncManager.hasUnresolvedWALOperation(objectIds: Set(descendants.map(\.fileId)).union([itemId])),
           !([itemId] + descendants.map(\.fileId)).contains(where: { syncManager.hasPendingOperation(fileId: $0) }) {
            try await completeSettledDirectoryDeletionIndex(root: current, previous: descendants)
            try verifyNamespaceChains(namespaceChains)
            guard try database.stableItemIdentifier(for: itemId) == stableBefore,
                  let latest = try getItem(id: itemId), latest.parentId == itemParentId,
                  latest.name == itemName, latest.remotePath == remotePath, latest.isDirectory else {
                throw StorageError.indeterminateMutation("Directory deletion owner changed after full verification")
            }
            try validate(latest)
            descendants = try syncManager.directoryDescendantsPersistent(forDirectoryId: itemId)
        }
        var originalMutations: [SyncQueueItem] = []
        for affectedId in [itemId] + descendants.map(\.fileId) {
            originalMutations.append(contentsOf: try syncManager.queue.itemsForFilePersistent(fileId: affectedId).filter {
                $0.operation.fileId == affectedId
            })
        }

        // Only never-dispatched create/upload intents may be superseded by
        // this compatibility path. Backoff clears startedAt, not uncertainty.
        func pristineCancellable(_ items: [SyncQueueItem]) throws -> [SyncQueueItem] {
            try items.filter { queued in
                switch queued.operation {
                case .download:
                    return false
                case .move, .deleteItem:
                    throw StorageError.serverError(statusCode: 423, message: "Deletion waits for an earlier move or deletion")
                default:
                    guard queued.startedAt == nil, queued.retryCount == 0, queued.lastError == nil else {
                        throw StorageError.serverError(statusCode: 423, message: "Deletion waits for an earlier mutation with an uncertain result")
                    }
                    return true
                }
            }
        }
        let originalCancellable = try pristineCancellable(originalMutations)
        let originalLinked = try syncManager.verifyLegacyDeleteCancellation(items: originalCancellable, afterCommit: false)
        guard !isLocalOnly || !originalLinked else {
            throw StorageError.serverError(statusCode: 423, message: "Local deletion waits for a linked upload")
        }

        // Explicit deletion is not eviction: pending/conflict bytes may be
        // deleted only after all barriers and durable acceptance succeed. The
        // cache API holds every exact flock across this closure, so a newly active
        // access cannot slip between the preflight and the physical removal.
        let cacheIds = descendants.filter { !$0.isDirectory }.map(\.fileId) + (isDir ? [] : [itemId])
        var shouldProcessDelete = false
        try cacheManager.removeCachedFilesForExplicitDelete(fileIds: cacheIds) {
            try verifyNamespaceChains(namespaceChains)
            // Capture the same verified stable owner under the exact namespace
            // lease before retiring its local identity. Directory compatibility
            // keeps its existing subtree mechanism; this change is file-only.
            let acceptedDeleteStableId: String? = isDir ? nil : stableBefore
            guard try database.stableItemIdentifier(for:itemId)==stableBefore,
                  try database.resolveItemIdentifier(stableBefore)==itemId else {
                throw StorageError.indeterminateMutation("Deletion owner changed before durable acceptance")
            }
            if isDir {
                let currentDescendants = try syncManager.directoryDescendantsPersistent(forDirectoryId: itemId)
                guard currentDescendants.sorted(by: { $0.fileId < $1.fileId }) == descendants.sorted(by: { $0.fileId < $1.fileId }) else {
                    throw StorageError.serverError(statusCode: 423, message: "Directory subtree changed during delete admission; retry")
                }
            }
            // Work may have been accepted by a legacy entry point or claimed by
            // the queue since the first snapshot. Treat any drift as a retry,
            // not permission to cancel a newer generation or discard its bytes.
            var currentMutations: [SyncQueueItem] = []
            for affectedId in [itemId] + descendants.map(\.fileId) {
                currentMutations.append(contentsOf: try syncManager.queue.itemsForFilePersistent(fileId: affectedId).filter {
                    $0.operation.fileId == affectedId
                })
            }
            let cancellable = try pristineCancellable(currentMutations)
            guard Set(cancellable.map(\.id)) == Set(originalCancellable.map(\.id)) else {
                throw StorageError.serverError(statusCode: 423, message: "Mutation queue changed during delete admission; retry")
            }
            let linked = try syncManager.verifyLegacyDeleteCancellation(items: cancellable, afterCommit: false)
            guard linked == originalLinked, !isLocalOnly || !linked else {
                throw StorageError.serverError(statusCode: 423, message: "Mutation ownership changed during delete admission; retry")
            }

            if !isLocalOnly {
                // Accept offline without a preflight network request. The worker
                // resolves a strong current revision if no confirmed baseline exists;
                // a newer observed remoteETag never replaces the confirmed etag base.
                let baseline = deletionMetadata?.etag ?? deletionMetadata?.remoteETag
                var deletionReceipt: CommitReceipt?
                do {
                    deletionReceipt = try syncManager.commitDelete(objectId: itemId,
                        parentId: itemParentId == rootId ? nil : itemParentId,
                        name: deletionMetadata?.name ?? itemName, isDirectory: isDir,
                        remotePath: remotePath, expectedBaseETag: baseline, sourceStableId: acceptedDeleteStableId)
                } catch let error as DeleteBlockedByPendingMoveError {
                    // The v2 transaction rolls back before legacy metadata or any
                    // cached byte is touched. Never bypass this barrier.
                    throw error
                } catch {
                    if linked || acceptedDeleteStableId != nil { throw error }
                    Logger.shared.warning(.sync, "Provider commitDelete failed; durable legacy deletion remains authoritative: \(error.localizedDescription)")
                }
                if acceptedDeleteStableId != nil, deletionReceipt == nil {
                    // A newly verified stable owner cannot be retired with a
                    // legacy-only receipt: recovery would lack exact authority.
                    throw StorageError.indeterminateMutation("Deletion authority unavailable; local file retained")
                }
                if linked {
                    guard try syncManager.verifyLegacyDeleteCancellation(items: cancellable, afterCommit: true) else {
                        throw StorageError.serverError(statusCode: 423, message: "Earlier mutation cancellation could not be verified")
                    }
                }
                var tombstone = deletionMetadata ?? FileMetadata(fileId: itemId, name: itemName,
                    parentId: itemParentId, isDirectory: isDir, syncStatus: .pendingDelete,
                    remotePath: remotePath)
                tombstone.syncStatus = .pendingDelete
                try syncManager.enqueuePersistent(.deleteItem(fileId: itemId, remotePath: remotePath,
                    isDirectory: isDir, directoryId: isDir ? itemId : nil, vaultId: vaultId),
                    startProcessing: false, expectedETag: baseline, sourceStableId: acceptedDeleteStableId, deletionReceipt: deletionReceipt, deletionMetadata: tombstone)

                do {
                    try syncManager.recordTombstone(objectId: itemId, name: deletionMetadata?.name ?? itemName,
                                                    remotePath: remotePath, baseEtag: deletionMetadata?.etag,
                                                    remoteConfirmed: false)
                } catch {
                    Logger.shared.error(.sync, "Top-level deletion tombstone write failed (persistent queue retained for retry): vaultId=\(vaultId) \(error.localizedDescription)")
                }
                for child in descendants {
                    do {
                        try syncManager.recordTombstone(objectId: child.fileId, name: child.name,
                                                        remotePath: child.remotePath ?? "", baseEtag: child.etag,
                                                        remoteConfirmed: false)
                    } catch {
                        Logger.shared.error(.sync, "Descendant deletion tombstone write failed (persistent queue retained for retry): vaultId=\(vaultId) \(error.localizedDescription)")
                    }
                    ThumbnailManager.shared.invalidate(fileId: child.fileId)
                }
                if isDir { try database.deleteDirectory(id: itemId) }
                else { try database.deleteFile(id: itemId) }
                ThumbnailManager.shared.invalidate(fileId: itemId)
                // Cancellation is the last fallible queue/VFS step. Once it and
                // durable acceptance succeed, cache I/O errors cannot roll back
                // the delete or strand a falsely refused, writer-less dirty item.
                try syncManager.queue.removeUnstartedItemsPersistent(ids: cancellable.map(\.id))
                shouldProcessDelete = true
            } else {
                do {
                    try syncManager.recordTombstone(objectId: itemId, name: deletionMetadata?.name ?? itemName,
                                                   remotePath: remotePath, baseEtag: deletionMetadata?.etag,
                                                   remoteConfirmed: false)
                } catch {
                    Logger.shared.error(.sync, "localOnly deletion tombstone write failed: vaultId=\(vaultId) \(error.localizedDescription)")
                }
                if isDir {
                    let childFileIds = try database.getAllDescendantFileIds(directoryId: itemId)
                    for childId in childFileIds {
                        syncManager.removeMetadata(fileId: childId)
                        ThumbnailManager.shared.invalidate(fileId: childId)
                    }
                    try database.deleteDirectory(id: itemId)
                    syncManager.removeDirectoryMetadata(forDirectoryPrefix: itemId)
                } else {
                    try database.deleteFile(id: itemId)
                    ThumbnailManager.shared.invalidate(fileId: itemId)
                }
                syncManager.removeMetadata(fileId: itemId)
                try syncManager.queue.removeUnstartedItemsPersistent(ids: cancellable.map(\.id))
            }
        }
        if shouldProcessDelete { syncManager.processSyncQueue() }
        // Keep every legacy metadata row until queue completion. Directory
        // cleanup consumes this same exact recursive snapshot exactly once.
    }
    
    // MARK: - 移动与重命名
    
    public func moveItem(itemId: String, newParentId: String, newName: String? = nil) async throws -> VirtualFileItem {
        try await moveItem(itemId:itemId,newParentId:newParentId,newName:newName,validateDirectory:nil)
    }

    public func moveItem(itemId: String, newParentId: String, newName: String?,
        validateDirectory: ((VirtualFileItem) throws -> Void)?) async throws -> VirtualFileItem {
        // DEF-112: 远端为准自愈——文件存在性判定失败 nil→走目录分支，不影响远端语义（§6.2(b) 组7 存在性）
        var fileRecord = try? database.getFile(id: itemId)
        if fileRecord == nil && !itemId.hasPrefix("file_") {
            // DEF-112: 远端为准自愈——文件存在性回退查询失败 nil→走目录分支（§6.2(b) 组7 存在性）
            fileRecord = try? database.getFile(id: "file_\(itemId)")
        }
        
        if let file = fileRecord {
            let finalName = newName ?? file.name
            let newParentDirId = cryptomatorFormat.dirIdData(from: newParentId)
            let (newRemotePath, isShortened, newEncName, shortenedDirPath) = try cryptomatorFormat.getFileRemotePath(name: finalName, parentDirId: newParentDirId)
            let newFileId = "file_\(newEncName)"
            
            if newRemotePath == file.remotePath {
                guard let unchanged = try getItem(id: file.id) else { throw VFSError.itemNotFound }
                return unchanged
            }
            let sourceStable = try database.stableItemIdentifier(for: file.id)
            let sourceLayout = try cryptomatorFormat.managedFileMoveLayout(name: file.name, parentId: file.parentId)
            let targetLayout = try cryptomatorFormat.managedFileMoveLayout(name: finalName, parentId: newParentId)
            let sourceHasSlot = try database.isManagedFileSlot(remotePath: file.remotePath)
            let targetHasSlot = try database.isManagedFileSlot(remotePath: newRemotePath)
            let longMove = sourceLayout.wrapperPath != nil || targetLayout.wrapperPath != nil
            let sourceMetadata = try syncManager.getMetadataPersistent(fileId: file.id)
            let hasPendingContent = syncManager.hasPendingUpload(fileId:file.id)
                || sourceMetadata.map { [.pendingUpload,.uploading,.partialUpload].contains($0.syncStatus) } == true
            // Enroll a classic exact canonical file in the managed timeline
            // only by replaying the already-durable acceptance, not before.
            // A pending ordinary upload also needs an ordered MOVE successor:
            // never require the vault-wide consumer lease while an unrelated
            // request is in flight. Existing local-only files have no remote
            // ciphertext to migrate. Exact predecessor validation stays in Sync.
            if sourceHasSlot || (FileSlotTimelineFeature.isEnabled(forVaultId: vaultId, qualifiedEncryptedStorage: storageClient.supportsProductionVaultTrash) && (validateDirectory != nil || longMove || targetHasSlot || hasPendingContent) && sourceMetadata?.syncStatus != .localOnly) {
                guard FileSlotTimelineFeature.isEnabled(forVaultId: vaultId, qualifiedEncryptedStorage: storageClient.supportsProductionVaultTrash),
                      sourceLayout.contentPath == file.remotePath, targetLayout.contentPath == newRemotePath,
                      targetLayout.canonicalId == newFileId,
                      sourceHasSlot || sourceLayout.canonicalId == file.id,
                      !longMove || storageClient.supportsManagedFileMovePhases else {
                    throw StorageError.serverError(statusCode: 423, message: "Managed file relocation lacks canonical owner or verified driver support")
                }
                // Local admission needs both parent chains and local name slots,
                // not the worker's network slot. The durable successor owns
                // the actual conditional MOVE after its exact PUT predecessor.
                let (localLease, _) = try acquireNamespaceLease(parents: [file.parentId, newParentId], slots: [
                    .init(parentId: file.parentId, name: file.name), .init(parentId: newParentId, name: finalName)],
                    includeNetworkSlots: false)
                do {
                    defer { localLease.release() }
                    guard try database.stableItemIdentifier(for: file.id) == sourceStable,
                          let current = try database.getFile(id: file.id), current.remotePath == file.remotePath,
                          current.parentId == file.parentId, current.name == file.name else {
                        throw StorageError.serverError(statusCode: 412, message: "Managed file move source changed")
                    }
                    if let validateDirectory {
                        guard let latest=try getItem(id:file.id) else {throw VFSError.itemNotFound}
                        try validateDirectory(latest)
                    }
                    if let slot = try database.fileSlotSnapshot(remotePath: file.remotePath) {
                        guard slot.visibleOwner == file.id, slot.reservation == nil,
                              slot.canonicalId == sourceLayout.canonicalId, slot.parentId == file.parentId, slot.name == file.name else {
                            throw StorageError.serverError(statusCode: 412, message: "Managed move source slot changed")
                        }
                    } else {
                        guard !sourceHasSlot, sourceLayout.canonicalId == file.id,
                              try !database.isManagedFileOwner(file.id) else {
                            throw StorageError.serverError(statusCode: 412, message: "Managed move initial owner changed")
                        }
                    }
                    guard try !database.listChildren(parentId: newParentId).contains(where: {
                        $0.id != file.id && $0.name.localizedCaseInsensitiveCompare(finalName) == .orderedSame
                    }) else { throw StorageError.serverError(statusCode: 409, message: "Managed move destination exists") }
                    if let target = try database.fileSlotSnapshot(remotePath: newRemotePath) {
                        guard target.canonicalId == newFileId, target.parentId == newParentId, target.name == finalName,
                              target.visibleOwner == nil, target.reservation == nil else {
                            throw StorageError.serverError(statusCode: 423, message: "Managed move destination has a visible or reserved owner")
                        }
                        // Exact hidden tokens and move-out release authority
                        // are captured by Sync under this local slot lease,
                        // before journal acceptance. No target remote I/O here.
                        _ = try database.hiddenFileSlotOwners(remotePath:newRemotePath)
                    }
                    let metadata = try syncManager.getMetadataPersistent(fileId: file.id)
                    _ = try syncManager.acceptQueuedFileMove(objectId: file.id, stableId: sourceStable,
                        oldParentId: file.parentId, oldName: file.name, sourcePath: file.remotePath,
                        newCanonicalId: newFileId, newParentId: newParentId, newName: finalName,
                        targetPath: newRemotePath, baseETag: metadata?.etag ?? metadata?.remoteETag)
                }
                guard let accepted = try getItem(id: file.id) else { throw VFSError.itemNotFound }
                syncManager.processSyncQueue()
                return accepted
            }
            let (namespaceLease, namespaceChains) = try acquireNamespaceLease(parents: [file.parentId, newParentId], slots: [
                .init(parentId: file.parentId, name: file.name), .init(parentId: newParentId, name: finalName)], remotePaths: [file.remotePath, newRemotePath])
            defer { namespaceLease.release() }
            guard try database.stableItemIdentifier(for: file.id) == sourceStable,
                  let current = try database.getFile(id: file.id), current.parentId == file.parentId,
                  current.name == file.name, current.remotePath == file.remotePath else {
                throw StorageError.serverError(statusCode: 412, message: "File move namespace source changed; retry")
            }
            guard try !database.isManagedFileSlot(remotePath: file.remotePath),
                  try !database.isManagedFileSlot(remotePath: newRemotePath) else {
                throw StorageError.serverError(statusCode: 423, message: "Managed file slot relocation requires ordered owner replay; retry after slot support")
            }
            if let validateDirectory {
                guard let latest=try getItem(id:file.id) else {throw VFSError.itemNotFound}
                try validateDirectory(latest)
            }
            var queuedMove = false
            var movedRevision: String? = nil
            var moveExpectedETag: String? = nil  // REQ001-C.4.3: hoist 供 commitMove expectedBaseETag
            let oldMeta = try syncManager.getMetadataPersistent(fileId: file.id)
            let acceptedSourceStableId = try? database.stableItemIdentifier(for: file.id)
            // DEF-042①：移除 .nosync 后缀检查——显式 MOVE 应让远端跟随路径变更（同 DirectMapping）。
            let isLocalOnly = (oldMeta?.syncStatus == .localOnly)
            let isPending = syncManager.hasPendingUpload(fileId: file.id) || file.id.hasPrefix("pending_") || (oldMeta?.syncStatus == .pendingUpload)
            if isLocalOnly {
                Logger.shared.info(.sync, "EncryptedVFS moveItem: Item is localOnly, skipping remote storageClient.move")
            } else if isPending {
                // Unstarted uploads are relocated as one acceptance (legacy row,
                // exactly linked WAL operation/generation, sync_v2 mirror, VFS key).
                // A coherent in-flight upload keeps S and receives a move successor.
                switch try syncManager.relocatePendingUploadForRename(
                    oldObjectId: file.id, newObjectId: newFileId,
                    oldRemotePath: file.remotePath, newParentId: newParentId,
                    newName: finalName, newRemotePath: newRemotePath, isEncrypted: true) {
                case .relocated(let relocated):
                    return relocated
                case .claimedInFlight, .notApplicable:
                    syncManager.updatePendingOperation(oldFileId: file.id, newFileId: newFileId, newRemotePath: newRemotePath, newName: finalName, newParentId: newParentId, sourceRemotePath: file.remotePath)
                }
            } else {
                do {
                    var baseline = oldMeta?.etag ?? oldMeta?.remoteETag
                    if baseline == nil && storageClient.requiresETagForUpdate { baseline = try await storageClient.currentResource(path: file.remotePath)?.etag }
                    let revision = try StorageContentVerification.mutationETag(baseline, required: storageClient.requiresETagForUpdate)
                    moveExpectedETag = revision
                    
                    if isShortened, let sDir = shortenedDirPath {
                        if (try? await storageClient.exists(path: sDir)) != true {
                            try await storageClient.createDirectory(path: sDir)
                        }
                        let tempNameURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                        defer { try? FileManager.default.removeItem(at: tempNameURL) }
                        if let encData = newEncName.data(using: .utf8) {
                            try encData.write(to: tempNameURL)
                            _ = try await storageClient.uploadFile(localURL: tempNameURL, to: "\(sDir)/name.c9s", mode: .createIfAbsent) { _ in }
                            try? FileManager.default.removeItem(at: tempNameURL)
                        }
                        movedRevision = try await storageClient.moveWithRevision(from: file.remotePath, to: newRemotePath, expectedETag: revision)
                    } else {
                        let newParentDirPath = try cryptomatorFormat.getDirPath(dirId: newParentDirId)
                        if (try? await storageClient.exists(path: newParentDirPath)) != true {
                            try await storageClient.createDirectory(path: newParentDirPath)
                        }
                        movedRevision = try await storageClient.moveWithRevision(from: file.remotePath, to: newRemotePath, expectedETag: revision)
                    }
            } catch {
                guard VFSOperationErrorPolicy.permitsOfflineRetry(error) else { throw error }
                // AD-49 R-2A：抑制 enqueuePersistent(.move)——D.2.1 执行器已覆盖 move 重试
                queuedMove = true
            }
            }
            
            do { try verifyNamespaceChains(namespaceChains) }
            catch { throw StorageError.indeterminateMutation("File move namespace changed before local publication; reconcile before retry") }
            // VFS 换键与稳定标识必须同生共死；否则重启后旧 FP ID 会失去解析目标。
            try database.connection.withTransaction {
                let targetRowAlreadyExists = try database.getFile(id: newFileId) != nil
                try database.deleteFile(id: file.id, preservingIdentityForRekey: true)
                try database.insertFile(
                    id: newFileId,
                    name: finalName,
                    parentId: newParentId,
                    size: file.size,
                    encryptedName: finalName,
                    remotePath: newRemotePath
                )
                // 仅新目标行的身份是本次插入的未发布临时身份；已有目标身份必须退役保留。
                try database.recordItemAlias(from: file.id, to: newFileId, discardTargetIdentity: !targetRowAlreadyExists)
            }
            
            let wasCached = cacheManager.isCached(fileId: file.id)
            var cacheMoved = false
            if wasCached {
                do {
                    try cacheManager.moveCache(from: file.id, to: newFileId)
                    cacheMoved = true
                } catch {
                    Logger.shared.warning(.sync, "moveItem moveCache failed: \(file.id) → \(newFileId): \(error)")
                }
            }
            
            let targetSyncStatus: SyncStatus = isLocalOnly ? .localOnly : (queuedMove ? .pendingMove : (isPending ? .pendingUpload : (wasCached ? .synced : (oldMeta?.syncStatus ?? .cloudOnly))))
            syncManager.moveMetadata(
                from: file.id,
                to: newFileId,
                newParentId: newParentId,
                newName: finalName,
                newRemotePath: newRemotePath,
                fallbackStatus: targetSyncStatus
            )
                if var metadata = try syncManager.getMetadataPersistent(fileId: newFileId) {
                    let oldCachePath = cacheManager.localPath(for: file.id).path
                    if metadata.localPath == oldCachePath {
                        // DEF-042②：moveCache 失败→localPath=nil（不保留 oldCachePath 悬空）
                        metadata.localPath = cacheMoved ? cacheManager.localPath(for: newFileId).path : nil
                    }
                    if let tag = try? StorageContentVerification.mutationETag(movedRevision, required: true) {
                        metadata.remoteETag = tag
                        if oldMeta?.syncStatus == .synced && oldMeta?.etag == (oldMeta?.remoteETag ?? oldMeta?.etag) { metadata.etag = tag }
                    }
                    try syncManager.updateMetadataPersistent(metadata)
                }
            // REQ001-C.4.3: WAL move 行登记（AD-50 同事务安全换键）——失败容忍=log 不 throw
            // AD-67 R-5：裸 try? 改 do/catch+Logger（commitMove 失败=WAL 登记丢失必须可观测）
            if isLocalOnly {
                do {
                    try syncManager.relocateLocalOnlyCreatePayload(
                        oldObjectId: file.id, newObjectId: newFileId,
                        newName: finalName, newParentId: newParentId,
                        newTargetPath: newRemotePath)
                } catch {
                    Logger.shared.warning(.sync, "moveItem local-only payload owner relocation failed: \(file.id) → \(newFileId): \(error)")
                }
                // AD-67 R-3：isLocalOnly=纯本地改名——换键+pending 重写照做，但不写 WAL move 行（远端无此物=毒行）
                do {
                    _ = try syncManager.commitMove(oldObjectId: file.id, newObjectId: newFileId, parentId: newParentId,
                                                   name: finalName, isDirectory: false, sourcePath: file.remotePath,
                                                   targetPath: newRemotePath, expectedBaseETag: oldMeta?.remoteETag ?? oldMeta?.etag,
                                                   confirmed: false, suppressMoveOperation: true,
                                                   previousParentId: oldMeta?.parentId ?? file.parentId)
                } catch {
                    Logger.shared.warning(.sync, "🟥 moveItem commitMove(isLocalOnly) failed: \(file.id) → \(newFileId): \(error)")
                }
            } else if isPending {
                do {
                    try syncManager.recordPendingMovePresentation(
                        oldObjectId: file.id, oldParentId: oldMeta?.parentId ?? file.parentId,
                        newParentId: newParentId, sourceStableId: acceptedSourceStableId)
                } catch {
                    Logger.shared.warning(.sync, "🟥 moveItem pending presentation failed: \(file.id) → \(newFileId): \(error)")
                }
            } else if queuedMove {
                do {
                    _ = try syncManager.commitMove(oldObjectId: file.id, newObjectId: newFileId, parentId: newParentId,
                                                   name: finalName, isDirectory: false, sourcePath: file.remotePath,
                                                   targetPath: newRemotePath, expectedBaseETag: oldMeta?.remoteETag ?? oldMeta?.etag,
                                                   confirmed: false,
                                                   previousParentId: oldMeta?.parentId ?? file.parentId)
                } catch {
                    Logger.shared.warning(.sync, "🟥 moveItem commitMove(queuedMove) failed: \(file.id) → \(newFileId): \(error)")
                }
            } else {
                do {
                    // AD-67 R-2：在线 move 成功→透传远端新 ETag（清洗后）刷新 sync_items.etag
                    let movedCleanETag = (try? StorageContentVerification.mutationETag(movedRevision, required: true)) ?? nil
                    _ = try syncManager.commitMove(oldObjectId: file.id, newObjectId: newFileId, parentId: newParentId,
                                                   name: finalName, isDirectory: false, sourcePath: file.remotePath,
                                                   targetPath: newRemotePath, expectedBaseETag: moveExpectedETag,
                                                   confirmed: true, resultETag: movedCleanETag,
                                                   previousParentId: oldMeta?.parentId ?? file.parentId,
                                                   confirmedSourceStableId: sourceStable)
                } catch {
                    Logger.shared.warning(.sync, "🟥 moveItem commitMove(online confirmed) failed: \(file.id) → \(newFileId): \(error)")
                }
            }
            if queuedMove { syncManager.processSyncQueue() }
            
            return VirtualFileItem(
                id: newFileId,
                name: finalName,
                isDirectory: false,
                size: file.size,
                modifiedAt: Date(),
                parentId: newParentId,
                syncStatus: targetSyncStatus,
                remotePath: newRemotePath
            )
        // DEF-112: 远端为准自愈——目录存在性判定失败 nil→走兜底 throw itemNotFound，不影响远端语义（§6.2(b) 组7 存在性）
        } else if let dir = try database.getDirectory(id: itemId) {
            let finalName = newName ?? dir.name
            let oldParent = dir.parentId ?? "ROOT"
            if oldParent == newParentId && finalName == dir.name {
                guard let unchanged = try getItem(id: dir.id) else { throw VFSError.itemNotFound }
                return unchanged
            }
            // The source subtree is exclusive, both parent chains are shared.
            // Opposing moves and ancestor deletion cannot concurrently traverse
            // stale paths; disjoint siblings retain their separate name slots.
            let sourceIdentity = try database.stableItemIdentifier(for: dir.id)
            let targetPath = try cryptomatorFormat.getDirectoryRemotePath(name: finalName, parentDirId: cryptomatorFormat.dirIdData(from: newParentId)).remotePath
            if DirectoryMoveFeature.isEnabled(forVaultId: vaultId, qualifiedEncryptedStorage: storageClient.supportsProductionVaultTrash) {
                let projected: VirtualFileItem
                do {
                    let (localLease, localChains) = try acquireNamespaceLease(parents: [oldParent, newParentId], exclusiveDirectories: [dir.id],
                        slots: [.init(parentId:oldParent,name:dir.name),.init(parentId:newParentId,name:finalName)],
                        includeNetworkSlots:false,includeNetworkTree:false)
                    defer {localLease.release()}
                    guard newParentId != dir.id,!(localChains[newParentId] ?? []).contains(where:{$0.id==dir.id}) else {
                        throw StorageError.invalidOperation
                    }
                    guard try !database.isHiddenDirectoryDeleteEntry(dir.id),
                          try database.stableItemIdentifier(for:dir.id)==sourceIdentity else {
                        throw StorageError.indeterminateMutation("Directory MOVE cannot capture exact source and target ancestry")
                    }
                    try verifyDirectoryNamespaceSource(dir)
                    guard let current=try getItem(id:dir.id) else {throw VFSError.itemNotFound}
                    try validateDirectory?(current)
                    // One indexed namespace snapshot; do not probe each
                    // descendant's cache or UI state while Finder awaits us.
                    let captureStarted=Date()
                    let children=try database.directoryMoveMembers(directoryId:dir.id)
                    Logger.shared.info(.sync,"Directory MOVE VFS membership captured: count=\(children.count) seconds=\(Date().timeIntervalSince(captureStarted))")
                    try Task.checkCancellation()
                    _ = try await syncManager.acceptQueuedDirectoryMove(objectId:dir.id,stableId:sourceIdentity,oldParentId:oldParent,
                        oldName:dir.name,sourcePath:dir.remotePath,newParentId:newParentId,newName:finalName,targetPath:targetPath,
                        contentDirectoryPath:cryptomatorFormat.getDirPath(dirId:cryptomatorFormat.dirIdData(from:dir.id)),descendants:children)
                    guard let accepted=try getItem(id:dir.id),accepted.parentId==newParentId,accepted.name==finalName,
                          accepted.remotePath==targetPath else {throw StorageError.indeterminateMutation("Directory MOVE projection is not visible")}
                    projected=accepted
                }
                directoryCacheLock.withLock {
                    directoryCacheTimestamps.removeValue(forKey:oldParent)
                    directoryCacheTimestamps.removeValue(forKey:newParentId)
                }
                syncManager.processSyncQueue()
                return projected
            }
            let (namespaceLease, namespaceChains) = try acquireNamespaceLease(parents: [oldParent, newParentId],
                exclusiveDirectories: [dir.id], slots: [.init(parentId: oldParent, name: dir.name),
                    .init(parentId: newParentId, name: finalName)], remotePaths: [dir.remotePath, targetPath])
            defer { namespaceLease.release() }
            guard try !database.isHiddenDirectoryDeleteEntry(dir.id),
                  try !database.hasPendingDirectoryDeleteAtSlot(parentId:newParentId,name:finalName,path:targetPath),
                  try !database.hasPendingDirectoryMoveAtSlot(parentId:newParentId,name:finalName,path:targetPath) else {
                throw StorageError.serverError(statusCode:423,message:"Directory move intersects a retained deletion slot")
            }
            guard newParentId != dir.id, !(namespaceChains[newParentId] ?? []).contains(where: { $0.id == dir.id }) else {
                throw StorageError.invalidOperation
            }
            try verifyDirectoryNamespaceSource(dir)
            guard try database.stableItemIdentifier(for: dir.id) == sourceIdentity else {
                throw StorageError.serverError(statusCode: 412, message: "Directory move stable identity changed; retry")
            }
            if let validateDirectory {
                guard let latest=try getItem(id:dir.id) else {throw VFSError.itemNotFound}
                try validateDirectory(latest)
            }
            guard let pointerLease = try acquireDirectoryPointerLease(dir.id) else {
                throw StorageError.serverError(statusCode: 423, message: "Directory pointer operation already active")
            }
            defer { releaseDirectoryPointerLease(pointerLease) }
            let oldIdentity = try database.stableItemIdentifier(for: dir.id)
            let before = try syncManager.getMetadataPersistent(fileId: dir.id)
            guard before?.syncStatus != .pendingDelete && before?.syncStatus != .localOnly &&
                    before?.syncStatus != .pendingUpload else {
                throw StorageError.serverError(statusCode: 409, message: "Directory must be remotely present before moving")
            }
            // Preserve the source identity during directory enumerations while
            // the pointer transaction is in flight. The original VFS row is
            // kept until the remote source/destination checks succeed.
            try syncManager.withJournalCommit {
                var pending = before ?? FileMetadata(fileId: dir.id, name: dir.name,
                    parentId: oldParent, isDirectory: true, syncStatus: .pendingMove,
                    remotePath: dir.remotePath, localModifiedAt: dir.modifiedAt)
                pending.syncStatus = .pendingMove
                try syncManager.updateMetadataPersistent(pending)
            }
            let moved: VirtualFileItem
            do {
                moved = try await cryptomatorFormat.moveDirectoryEntry(
                    directoryId: dir.id, oldName: dir.name, oldParentId: oldParent,
                    oldRemotePath: dir.remotePath, newName: finalName, newParentId: newParentId)
            } catch {
                // A pointer MOVE might already have executed. Restore the
                // clean source presentation only after a fresh exact identity
                // proof and proof that the target is not a second link to it.
                let targetPath = try cryptomatorFormat.getDirectoryRemotePath(name: finalName,
                    parentDirId: cryptomatorFormat.dirIdData(from: newParentId)).remotePath
                if (try? await cryptomatorFormat.verifyDirectoryEntryIdentity(remotePath: dir.remotePath, directoryId: dir.id)) == true,
                   (try? await cryptomatorFormat.verifyDirectoryEntryIdentity(remotePath: targetPath, directoryId: dir.id)) == false {
                    try syncManager.withJournalCommit {
                        if let current = try database.getDirectory(id: dir.id), current.remotePath == dir.remotePath {
                            let original = before ?? FileMetadata(fileId: dir.id, name: dir.name,
                                parentId: oldParent, isDirectory: true, syncStatus: .synced,
                                remotePath: dir.remotePath, localModifiedAt: dir.modifiedAt)
                            try syncManager.updateMetadataPersistent(original)
                        }
                    }
                }
                throw error
            }
            guard let target = moved.remotePath else { throw VFSError.invalidPath }
            do { try verifyNamespaceChains(namespaceChains) }
            catch { throw StorageError.indeterminateMutation("Directory move confirmed remotely but local ancestry changed; reconcile before retry") }
            try syncManager.withJournalCommit {
                guard try database.resolveItemIdentifier(oldIdentity) == dir.id,
                      let current = try database.getDirectory(id: dir.id),
                      current.remotePath == dir.remotePath || current.remotePath == target else {
                    throw StorageError.indeterminateMutation("Directory identity changed during confirmed move")
                }
                try database.insertDirectory(id: dir.id, name: finalName, parentId: newParentId,
                    encryptedId: dir.encryptedId, remotePath: target, modifiedAt: moved.modifiedAt)
                let metadata = FileMetadata(fileId: dir.id, name: finalName, parentId: newParentId,
                    isDirectory: true, syncStatus: .synced, remotePath: target,
                    localModifiedAt: before?.localModifiedAt, remoteModifiedAt: moved.modifiedAt,
                    lastSyncTime: Date())
                try syncManager.updateMetadataPersistent(metadata)
                _ = try syncManager.commitMove(oldObjectId: dir.id, newObjectId: dir.id,
                    parentId: newParentId, name: finalName, isDirectory: true,
                    sourcePath: dir.remotePath, targetPath: target, expectedBaseETag: nil,
                    confirmed: true, previousParentId: oldParent)
            }
            directoryCacheLock.withLock {
                directoryCacheTimestamps.removeValue(forKey: oldParent)
                directoryCacheTimestamps.removeValue(forKey: newParentId)
            }
            return moved
        } else {
            throw VFSError.itemNotFound
        }
    }
    
    // MARK: - 复制
    
    public func copyItem(itemId: String, newParentId: String, newName: String? = nil) async throws -> VirtualFileItem {
        try await copyItemInternal(itemId: itemId, newParentId: newParentId, newName: newName, cachedContentOverride: nil, expectedSourceETag: nil)
    }
    public func copyItem(itemId: String, newParentId: String, newName: String?, cachedContentOverride: String, expectedSourceETag: String) async throws -> VirtualFileItem {
        try await copyItemInternal(itemId: itemId, newParentId: newParentId, newName: newName, cachedContentOverride: cachedContentOverride, expectedSourceETag: expectedSourceETag)
    }
    private func copyItemInternal(itemId: String, newParentId: String, newName: String?, cachedContentOverride: String?, expectedSourceETag: String?) async throws -> VirtualFileItem {
        // DEF-112: 远端为准自愈——文件存在性判定失败 nil→走目录分支，不影响远端语义（§6.2(b) 组7 存在性）
        var fileRecord = try? database.getFile(id: itemId)
        if fileRecord == nil && !itemId.hasPrefix("file_") {
            // DEF-112: 远端为准自愈——文件存在性回退查询失败 nil→走目录分支（§6.2(b) 组7 存在性）
            fileRecord = try? database.getFile(id: "file_\(itemId)")
        }
        
        if let file = fileRecord {
            let finalName = newName ?? file.name
            let newParentDirId = cryptomatorFormat.dirIdData(from: newParentId)
            let (newRemotePath, isShortened, newEncName, shortenedDirPath) = try cryptomatorFormat.getFileRemotePath(name: finalName, parentDirId: newParentDirId)
            let newFileId = "file_\(newEncName)"
            guard newRemotePath != file.remotePath else { throw StorageError.serverError(statusCode: 400, message: "Cannot copy an item onto itself") }
            guard try !database.isManagedFileSlot(remotePath: file.remotePath),
                  try !database.isManagedFileSlot(remotePath: newRemotePath) else {
                throw StorageError.serverError(statusCode: 423, message: "Managed file slot copy requires ordered owner replay")
            }
            let sourceMetadata = try syncManager.getMetadataPersistent(fileId: file.id)
            if let expectedSourceETag {
                guard sourceMetadata?.syncStatus == .synced,
                      sourceMetadata?.etag == expectedSourceETag,
                      (sourceMetadata?.remoteETag ?? sourceMetadata?.etag) == expectedSourceETag,
                      !syncManager.hasPendingOperation(fileId: file.id) else {
                    throw StorageError.serverError(statusCode: 412, message: "Cached COPY source revision changed")
                }
            }
            if sourceMetadata?.syncStatus.protectsLocalChanges == true || syncManager.hasPendingOperation(fileId: file.id) {
                let local = try VFSLocalCopy.prepare(sourceId: file.id, targetId: newFileId, name: finalName, parentId: newParentId,
                    remotePath: newRemotePath, encrypted: true, vaultId: vaultId, sync: syncManager, cache: cacheManager, database: database)
                return local
            }
            var baseline = sourceMetadata?.etag ?? sourceMetadata?.remoteETag
            if baseline == nil && storageClient.requiresETagForUpdate { baseline = try await storageClient.currentResource(path: file.remotePath)?.etag }
            let revision = try StorageContentVerification.mutationETag(baseline, required: storageClient.requiresETagForUpdate)
            try syncManager.withJournalCommit {
                guard try syncManager.getMetadataPersistent(fileId: newFileId) == nil,
                      !syncManager.hasPendingOperation(fileId: newFileId),
                      !cacheManager.isCached(fileId: newFileId) else {
                    throw StorageError.serverError(statusCode: 412, message: "COPY destination has local state")
                }
            }
            try await storageClient.createDirectory(path: cryptomatorFormat.getDirPath(dirId: newParentDirId))
            if isShortened, let directory = shortenedDirPath {
                try await storageClient.createDirectory(path: directory)
                let nameURL = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: nameURL) }
                try Data(newEncName.utf8).write(to: nameURL)
                _ = try await storageClient.uploadFile(localURL: nameURL, to: directory + "/name.c9s", mode: .createIfAbsent) { _ in }
            }
            let returnedETag = try await storageClient.copyVerifiedSource(from: file.remotePath, to: newRemotePath, sourceETag: revision)
            let committedETag = try? StorageContentVerification.mutationETag(returnedETag, required: true)
            
            return try syncManager.withJournalCommit {
                guard try syncManager.getMetadataPersistent(fileId: newFileId) == nil,
                      !syncManager.hasPendingOperation(fileId: newFileId),
                          !cacheManager.isCached(fileId: newFileId) else {
                    throw StorageError.serverError(statusCode: 412, message: "COPY destination changed during the request")
                }
                let currentSource = try syncManager.getMetadataPersistent(fileId: file.id)
                let sourceUnchanged = currentSource?.syncStatus == sourceMetadata?.syncStatus
                    && currentSource?.etag == sourceMetadata?.etag && currentSource?.remoteETag == sourceMetadata?.remoteETag
                    && currentSource?.localModifiedAt == sourceMetadata?.localModifiedAt && currentSource?.localPath == sourceMetadata?.localPath
                    && !syncManager.hasPendingOperation(fileId: file.id)
                try database.insertFile(
                    id: newFileId,
                    name: finalName,
                    parentId: newParentId,
                    size: file.size,
                    encryptedName: finalName,
                    remotePath: newRemotePath
                )
                
                let wasCached = (cachedContentOverride != nil || sourceUnchanged) && committedETag != nil && sourceMetadata?.syncStatus == .synced && (cachedContentOverride != nil || sourceMetadata?.lastSyncTime != nil) && sourceMetadata?.etag == revision && cacheManager.isCached(fileId: cachedContentOverride ?? file.id)
                var cacheCloned = false
                if wasCached {
                    do {
                        try cacheManager.cloneCache(from: cachedContentOverride ?? file.id, to: newFileId, confirmedETag: committedETag)
                        cacheCloned = true
                    } catch { cacheCloned = false }
                }
                let targetSyncStatus: SyncStatus = cacheCloned ? .synced : .cloudOnly
                try syncManager.updateMetadataPersistent(FileMetadata(
                    fileId: newFileId,
                    name: finalName,
                    parentId: newParentId,
                    isDirectory: false,
                    syncStatus: targetSyncStatus,
                    localPath: cacheCloned ? cacheManager.localPath(for: newFileId).path : nil,
                    remotePath: newRemotePath,
                    size: file.size,
                    localModifiedAt: Date(),
                    remoteModifiedAt: Date(), etag: committedETag, remoteETag: committedETag,
                    downloadProgress: cacheCloned ? 1 : 0, lastSyncTime: cacheCloned ? Date() : nil
                ))
                
                return VirtualFileItem(
                    id: newFileId,
                    name: finalName,
                    isDirectory: false,
                    size: file.size,
                    modifiedAt: Date(),
                    parentId: newParentId,
                    syncStatus: targetSyncStatus,
                    remotePath: newRemotePath
                )
            }
        // DEF-112: 远端为准自愈——目录存在性判定失败 nil→走兜底 throw itemNotFound，不影响远端语义（§6.2(b) 组7 存在性）
        } else if let dir = try? database.getDirectory(id: itemId) {
            guard try !database.isHiddenDirectoryDeleteEntry(dir.id) else { throw VFSError.itemNotFound }
            var ancestor = newParentId
            var visited = Set<String>()
            while visited.insert(ancestor).inserted {
                guard ancestor != itemId else { throw StorageError.serverError(statusCode: 400, message: "Cannot copy a directory into itself") }
                guard let parent = try database.getDirectory(id: ancestor), let nextParent = parent.parentId, nextParent != ancestor else { break }
                ancestor = nextParent
            }
            for id in [itemId] + (try database.getAllDescendantFileIds(directoryId: itemId)) {
                if (try syncManager.getMetadataPersistent(fileId: id))?.syncStatus.protectsLocalChanges == true || syncManager.hasPendingOperation(fileId: id) {
                    throw StorageError.notSupported("Synchronize pending directory edits before copying the directory")
                }
            }
            // Snapshot before creating the destination so enumeration cannot recurse
            // into a newly created child of the source.
            let children = try await listDirectoryFromRemoteAsync(directoryId: itemId)
            let finalName = newName ?? dir.name
            // The generic VFS create enforces the same pending path barrier
            // and namespace lease. A direct format create would bypass both.
            let newDirItem = try await createDirectory(name: finalName, parentId: newParentId)

            syncManager.updateMetadata(FileMetadata(
                fileId: newDirItem.id,
                name: finalName,
                parentId: newParentId,
                isDirectory: true,
                syncStatus: .synced,
                remotePath: newDirItem.remotePath ?? "",
                localModifiedAt: Date(),
                remoteModifiedAt: Date()
            ))
            
            for child in children {
                _ = try await copyItem(itemId: child.id, newParentId: newDirItem.id, newName: child.name)
            }
            
            return VirtualFileItem(
                id: newDirItem.id,
                name: finalName,
                isDirectory: true,
                size: 0,
                modifiedAt: Date(),
                parentId: newParentId,
                syncStatus: .synced,
                remotePath: newDirItem.remotePath
            )
        } else {
            throw VFSError.itemNotFound
        }
    }
    
    // MARK: - 修改
    
    public func modifyFile(fileId: String, newContent: URL) async throws -> VirtualFileItem {
        let file = try database.getFile(id: fileId) ?? (fileId.hasPrefix("file_") ? nil : database.getFile(id: "file_" + fileId))
        guard let file = file else { throw VFSError.fileNotFound }
        guard try !database.isManagedFileSlot(remotePath: file.remotePath) else {
            throw StorageError.serverError(statusCode: 423, message: "Managed slot modify must use durable acceptance")
        }
        var metadata = syncManager.getMetadata(fileId: file.id) ?? FileMetadata(fileId: file.id, name: file.name, parentId: file.parentId, isDirectory: false, syncStatus: .pendingUpload)
        metadata.syncStatus = .pendingUpload
        metadata.localPath = cacheManager.localPath(for: file.id).path
        metadata.localModifiedAt = Date()
        metadata.remotePath = file.remotePath
        metadata.size = (try FileManager.default.attributesOfItem(atPath: newContent.path)[.size] as? NSNumber)?.int64Value ?? 0
        syncManager.updateMetadata(metadata)
        try cacheManager.cacheFile(fileId: file.id, from: newContent)
        do {
            if storageClient.requiresETagForUpdate && metadata.etag == nil {
                throw StorageError.notSupported("Download the current revision before replacing a WebDAV file without a saved ETag")
            }
            if let currentETag = metadata.etag,
               recentForkLock.withLock({ recentlyForkedETags[file.id] == currentETag }) {
                let forkName = Self.makeUniqueForkName(for: file.name)
                let forkItem = try await cryptomatorFormat.uploadFile(
                    localURL: cacheManager.localPath(for: file.id),
                    name: forkName,
                    parentDirId: cryptomatorFormat.dirIdData(from: file.parentId),
                    mode: .createIfAbsent
                )
                try insertItemIntoDatabase(forkItem)
                // 原文件继续保留远端胜出 ETag，不覆盖远端胜出版本（待用户重新读取后再允许覆盖写）
                metadata.etag = currentETag
                metadata.remoteETag = currentETag
                metadata.syncStatus = .synced
                syncManager.updateMetadata(metadata)
                return forkItem
            }
            let item = try await cryptomatorFormat.uploadFile(localURL: cacheManager.localPath(for: file.id), name: file.name, parentDirId: cryptomatorFormat.dirIdData(from: file.parentId), mode: metadata.etag.map { .replace(expectedETag: $0) } ?? .createIfAbsent)
            try insertItemIntoDatabase(item)
            metadata.etag = item.etag
            metadata.remoteETag = item.etag
            metadata.remoteModifiedAt = item.modifiedAt
            metadata.syncStatus = .synced
            metadata.lastSyncTime = Date()
            syncManager.updateMetadata(metadata)
            _ = recentForkLock.withLock { recentlyForkedETags.removeValue(forKey: file.id) }
            return item
        } catch {
            if (error as? StorageError)?.isPreconditionFailure == true {
                metadata.syncStatus = .conflict
                syncManager.updateMetadata(metadata)
                // REQ001-C.4.2 / AD-20 O-1：412 自动分叉（sync-spec §4.2 四步，加密分支）
                // 范围门限：modifyFile 用 metadata.etag.map { .replace } ?? .createIfAbsent——etag!=nil 即 .replace（C.4.2 范围）；
                // etag==nil 走 createIfAbsent，412=文件已存在属 C.4.1（AD-20 O-4），仅标记+throw。
                // R1 返修：do/catch 替代 try?。成功→返回分叉后原对象（不再 rethrow 412）；
                // 失败→rethrow 原 412（download-first 保证零副作用，Execution 保留重试幂等分叉）。
                if metadata.etag != nil {
                    let uploadError = error
                    let resolver = SyncConflictResolver()
                    do {
                        let forkedETag = try await resolver.autoForkOnPreconditionFailure(
                            fileId: file.id,
                            storageClient: storageClient,
                            isEncrypted: true,
                            vaultId: vaultId,
                            downloadConflict: { [cryptomatorFormat] _, remotePath, dest in
                                return try await cryptomatorFormat.downloadFile(remotePath: remotePath, to: dest, expectedETag: nil)
                            },
                            syncManager: syncManager,
                            cacheManager: cacheManager)
                        let forkedMeta = syncManager.getMetadata(fileId: file.id)
                        if let resolvedETag = forkedETag ?? forkedMeta?.etag {
                            recentForkLock.withLock { recentlyForkedETags[file.id] = resolvedETag }
                        }
                        // DEF-118（C.4.2 🟢3）：下行 return 的 size=本地新内容大小（metadata.size 已置为 newContent 大小，非远端版本大小）；
                        // 语义可接受——persistRestored 已把远端字节发布到缓存，size 沿用本地待上传副本大小。
                        return VirtualFileItem(
                            id: file.id, name: file.name, isDirectory: false,
                            size: metadata.size,
                            modifiedAt: forkedMeta?.localModifiedAt ?? metadata.localModifiedAt ?? Date(),
                            parentId: file.parentId, syncStatus: .synced,
                            localPath: metadata.localPath, remotePath: file.remotePath,
                            etag: forkedETag ?? forkedMeta?.etag)
                    } catch {
                        // 分叉失败（download-first 保证零副作用）：保留 .conflict 标记，rethrow 原 412
                        throw uploadError
                    }
                }
            }
            throw error
        }
    }

    private static func makeUniqueForkName(for originalName: String) -> String {
        let ns = originalName as NSString
        let ext = ns.pathExtension
        let base = ns.deletingPathExtension
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HHmmss"
        let ts = formatter.string(from: Date())
        let suffix = String(UUID().uuidString.prefix(8))
        if ext.isEmpty {
            return "\(base) (与远端冲突的副本 \(ts)-\(suffix))"
        }
        return "\(base) (与远端冲突的副本 \(ts)-\(suffix)).\(ext)"
    }

    public func invalidateDirectoryCache(directoryId: String?) {
        directoryCacheLock.lock()
        if let dirId = directoryId {
            directoryCacheTimestamps.removeValue(forKey: dirId)
        } else {
            directoryCacheTimestamps.removeAll()
        }
        directoryCacheLock.unlock()
    }
    
    private func insertItemIntoDatabase(_ item: VirtualFileItem) throws {
        if item.isDirectory {
            try database.insertDirectory(id: item.id, name: item.name, parentId: item.parentId, encryptedId: item.id, remotePath: item.remotePath ?? "", modifiedAt: item.modifiedAt)
        } else {
            try database.insertFile(id: item.id, name: item.name, parentId: item.parentId, size: item.size, encryptedName: item.name, remotePath: item.remotePath ?? "", modifiedAt: item.modifiedAt)
        }
        let isCached = !item.isDirectory && cacheManager.isCached(fileId: item.id)
        var metadata = syncManager.getMetadata(fileId: item.id) ?? FileMetadata(
            fileId: item.id,
            name: item.name,
            parentId: item.parentId,
            isDirectory: item.isDirectory,
            syncStatus: (item.isDirectory || isCached) ? .synced : .cloudOnly,
            localPath: isCached ? cacheManager.localPath(for: item.id).path : nil,
            remotePath: item.remotePath,
            size: item.size,
            localModifiedAt: item.modifiedAt,
            remoteModifiedAt: item.modifiedAt,
            etag: item.etag,
            downloadProgress: (item.isDirectory || isCached) ? 1.0 : 0.0,
            lastSyncTime: isCached ? Date() : nil
        )
        metadata.remotePath = item.remotePath
        metadata.remoteModifiedAt = item.modifiedAt
        if isCached && metadata.syncStatus == .cloudOnly {
            metadata.syncStatus = .synced
            metadata.downloadProgress = 1.0
            if metadata.localPath == nil {
                metadata.localPath = cacheManager.localPath(for: item.id).path
            }
        } else if !item.isDirectory && !isCached && metadata.syncStatus == .synced {
            // 清理缓存或外部驱逐后远端刷新对账：本地字节已不在，回退为 .cloudOnly
            metadata.syncStatus = .cloudOnly
            metadata.localPath = nil
            metadata.downloadProgress = 0.0
        }
        if !isCached && !metadata.syncStatus.protectsLocalChanges {
            metadata.etag = item.etag
            metadata.remoteETag = item.etag
            metadata.size = item.size
        }
        syncManager.updateMetadata(metadata)
    }
}
