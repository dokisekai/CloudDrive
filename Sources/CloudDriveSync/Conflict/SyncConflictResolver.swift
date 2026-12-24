//
//  SyncConflictResolver.swift
//  CloudDriveSync
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  双向修改冲突检测与决议算法
//

import Foundation
import Darwin
import CloudDriveContracts
import CloudDriveSystem
import CloudDrivePersistence
import CloudDriveSupport
import CryptoKit

/// 冲突决议器
public final class SyncConflictResolver: Sendable {
    public init() {}
    
    /// 检测冲突
    public func detectConflict(local: FileMetadata, remote: StorageResource) -> SyncConflictType {
        guard let localMod = local.localModifiedAt,
              let remoteMod = remote.lastModified else {
            return .none
        }
        
        if let lastSync = local.lastSyncTime {
            // 本地与远端都在上次同步之后发生过修改
            if localMod > lastSync && remoteMod > lastSync {
                return .bothModified(localMod: localMod, remoteMod: remoteMod)
            }
        } else {
            // 没有上次同步记录，如果 ETag 或大小不同，判定为双向修改冲突
            if let remoteETag = remote.etag, let localETag = local.etag, !ContentRevision.sameStrongETag(remoteETag, localETag) && remoteETag != localETag {
                return .bothModified(localMod: localMod, remoteMod: remoteMod)
            }
            if local.size != remote.contentLength {
                return .bothModified(localMod: localMod, remoteMod: remoteMod)
            }
        }
        return .none
    }
    
    /// spec §4.2 步骤 3 分叉副本命名规则：
    /// `<原文件名> (与远端冲突的副本 <格式化日期时间>).<扩展名>`
    /// 「与远端冲突的副本」字样逐字出现（sync-spec §4.2 权威命名）；时间格式 yyyy-MM-dd HHmmss，
    /// 追加短 UUID 防同秒撞名（REQ001-C.4.2 / AD-20 O-1 命名对齐）。
    /// DEF-118（C.4.2 评审 🟢1）：`-<uuid8>` 后缀为 spec §4.2 命名格式之外的防同秒撞名扩展
    /// （规格字面仅含「格式化日期时间」），偏离已登记于 REQ001-C.4.2-impl-notes §DEF-118（语义可接受，不修改）。
    private static func conflictForkFileName(forOriginalName name: String) -> String {
        let ext = (name as NSString).pathExtension
        let baseName = (name as NSString).deletingPathExtension
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HHmmss"
        // DEF-118（C.4.2 评审 🟢2）：固定 POSIX locale，防用户极端区域设置下时间格式漂移
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let dateStr = formatter.string(from: Date())
        let suffix = " (与远端冲突的副本 \(dateStr)-\(UUID().uuidString.prefix(8)))"
        return ext.isEmpty ? "\(baseName)\(suffix)" : "\(baseName)\(suffix).\(ext)"
    }

    /// DEF-116：分叉副本命名的稳定前缀（不含时间戳/UUID 后缀），用于幂等去重。
    /// `conflictForkFileName` 每次生成带新 UUID 后缀，重试时无法精确匹配；
    /// 取 `<baseName> (与远端冲突的副本 ` 作前缀，扫描同 parentId 的 .pendingUpload
    /// 元数据即可判定分叉副本是否已落盘（中途崩溃重试不产生第二副本）。
    private static func conflictForkPrefix(forOriginalName name: String) -> String {
        let baseName = (name as NSString).deletingPathExtension
        return "\(baseName) (与远端冲突的副本 "
    }
    
    /// 执行冲突解决策略
    public func resolveConflict(
        fileId: String,
        strategy: SyncConflictStrategy,
        storageClient: StorageClient,
        vfs: (any SyncVaultAccess)?,
        syncManager: SyncManager,
        cacheManager: any ConflictContentAccess
    ) async throws {
        let (metadata, originalUploadIds) = try syncManager.withJournalCommit {
            guard let metadata = syncManager.getMetadata(fileId: fileId) else {
                throw SyncError.operationFailed("File metadata not found for conflict resolution: \(fileId)")
            }
            let uploads = try syncManager.queue.itemsForFilePersistent(fileId: fileId).filter {
                switch $0.operation { case .upload, .encryptedUpload: return true; default: return false }
            }
            // Do not cancel or replace a payload while its network transfer can
            // still commit after this resolution. Resolve only suspended work.
            if strategy != .promptUser, uploads.contains(where: {
                $0.startedAt != nil || !($0.blockedByConflict == true || $0.isPermanentFailure == true || $0.isAuthFailure == true)
            }) {
                throw SyncError.operationFailed("Wait for the active sync operation to finish before resolving its conflict")
            }
            return (metadata, uploads.map(\.id))
        }
        func persistRestored(_ restored: FileMetadata, downloaded: URL, publishTo target: URL) throws {
            try syncManager.withJournalCommit {
                let newerOperations = try syncManager.queue.itemsForFilePersistent(fileId: fileId).contains {
                    $0.operation.fileId == fileId && !originalUploadIds.contains($0.id)
                }
                let current = syncManager.getMetadata(fileId: fileId)
                let metadataUnchanged = current?.localPath == metadata.localPath && current?.localModifiedAt == metadata.localModifiedAt
                if !newerOperations && metadataUnchanged {
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    guard rename(downloaded.path, target.path) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    try syncManager.updateMetadataPersistent(restored)
                }
                try syncManager.queue.removeItemsPersistent(ids: originalUploadIds)
            }
        }
        func durableCopy(_ source: String, to destination: URL) throws {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if copyfile(source, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE)) != 0 {
                try FileManager.default.copyItem(at: URL(fileURLWithPath: source), to: destination)
            }
            let copied = try FileHandle(forWritingTo: destination)
            defer { try? copied.close() }
            try copied.synchronize()
            let fd = open(destination.deletingLastPathComponent().path, O_RDONLY)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        switch strategy {
        case .localWins:
            // 本地胜出：以当前远端版本为条件上传，避免覆盖后续编辑
            var updated = metadata
            updated.syncStatus = .pendingUpload
            guard let localPath = metadata.localPath, FileManager.default.fileExists(atPath: localPath) else {
                throw SyncError.operationFailed("Conflict content is missing; original operation retained")
            }
            guard let remotePath = metadata.remotePath else {
                throw SyncError.operationFailed("Conflict remote path is missing")
            }
            let parent = (remotePath as NSString).deletingLastPathComponent
            let remote = try await storageClient.listDirectory(path: parent.isEmpty ? "/" : parent)
            guard let revision = remote.first(where: { $0.path == remotePath })?.etag, !revision.isEmpty else {
                throw SyncError.operationFailed("Cannot safely replace a remote file without its current ETag")
            }
            let staged = syncManager.queue.persistenceURL.deletingLastPathComponent().appendingPathComponent("pending_uploads").appendingPathComponent(UUID().uuidString)
            try durableCopy(localPath, to: staged)
            updated.localPath = staged.path
            updated.etag = revision
            try syncManager.withJournalCommit {
                let newer = try syncManager.queue.itemsForFilePersistent(fileId: fileId).contains {
                    $0.operation.fileId == fileId && !originalUploadIds.contains($0.id)
                }
                guard !newer,
                      syncManager.getMetadata(fileId: fileId)?.localPath == metadata.localPath,
                      syncManager.getMetadata(fileId: fileId)?.localModifiedAt == metadata.localModifiedAt else {
                    throw SyncError.operationFailed("A newer local edit arrived during conflict resolution")
                }
                try syncManager.updateMetadataPersistent(updated)
                let operation: SyncOperation
                if let vfs, vfs.isEncrypted, let vaultId = vfs.vaultId {
                    operation = .encryptedUpload(fileId: fileId, fileName: metadata.name, parentId: metadata.parentId, localPath: staged.path, vaultId: vaultId)
                } else {
                    operation = .upload(fileId: fileId, localPath: staged.path, remotePath: remotePath)
                }
                _ = try syncManager.queue.enqueuePersistent(operation, expectedETag: revision, vaultId: syncManager.vaultId)
                try syncManager.queue.removeItemsPersistent(ids: originalUploadIds)
            }
            syncManager.processSyncQueue()
            
        case .remoteWins:
            // 远端胜出：丢弃本地修改，重新拉取远端文件
            let targetURL = cacheManager.localPath(for: fileId)
            try FileManager.default.createDirectory(at: targetURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            let downloadedURL = targetURL.deletingLastPathComponent().appendingPathComponent("restore-" + UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: downloadedURL) }
            if let vfs = vfs, vfs.isEncrypted {
                guard let remotePath = metadata.remotePath else { throw SyncError.operationFailed("Conflict remote path is missing") }
                let downloadedETag = try await vfs.downloadConflictContent(fileId: fileId, remotePath: remotePath, to: downloadedURL)
                var updated = metadata
                updated.etag = downloadedETag
                updated.localPath = targetURL.path
                updated.syncStatus = .synced
                updated.lastSyncTime = Date()
                try persistRestored(updated, downloaded: downloadedURL, publishTo: targetURL)
            } else if let remotePath = metadata.remotePath {
                let downloadedETag = try await storageClient.downloadFile(path: remotePath, to: downloadedURL, expectedETag: nil) { _ in }
                var updated = metadata
                updated.etag = downloadedETag
                updated.localPath = targetURL.path
                updated.syncStatus = .synced
                updated.lastSyncTime = Date()
                try persistRestored(updated, downloaded: downloadedURL, publishTo: targetURL)
            }
            guard vfs?.isEncrypted == true || metadata.remotePath != nil else {
                throw SyncError.operationFailed("Conflict remote path is missing")
            }
            try syncManager.queue.removeItemsPersistent(ids: originalUploadIds)
            
        case .forkBothWithSuffix:
            // 分叉保留两份：保留云端版本，将本地版本另存为冲突副本并上传（sync-spec §4.2 四步）
            // fork 体抽取至 performForkBoth，取 isEncrypted/vaultId/downloadConflict 原语，
            // 避免要求调用方完整实现 SyncVaultAccess（VFSProvider 不直符该协议）。
            let downloadClosure: (String, String, URL) async throws -> String? = { fid, remotePath, dest in
                guard let vfs else {
                    throw SyncError.operationFailed("Conflict fork requires a vault accessor to download the remote revision")
                }
                return try await vfs.downloadConflictContent(fileId: fid, remotePath: remotePath, to: dest)
            }
            try await performForkBoth(
                metadata: metadata, fileId: fileId, originalUploadIds: originalUploadIds,
                storageClient: storageClient,
                isEncrypted: vfs?.isEncrypted ?? false,
                vaultId: vfs?.vaultId,
                downloadConflict: downloadClosure,
                syncManager: syncManager, cacheManager: cacheManager)
            // resolveConflict 忽略 performForkBoth 返回的 downloadedETag（用户手动策略路径，
            // 不需向调用方回传分叉后的原对象 ETag）
            syncManager.processSyncQueue()
            
        case .promptUser:
            // 保持冲突状态，等待用户在界面或访达中选择处理策略
            var updated = metadata
            updated.syncStatus = .conflict
            try syncManager.updateMetadataPersistent(updated)
            if let vaultId = vfs?.vaultId ?? syncManager.vaultId {
                syncManager.notifyFileChanged(vaultId: vaultId, fileId: fileId, parentId: metadata.parentId)
            }
        }
    }

    /// REQ001-C.4.2 / AD-20 O-1：412 自动分叉便捷入口（sync-spec §4.2）。
    ///
    /// VFS 层捕获 `isPreconditionFailure`（HTTP 412 / 合成 ETag 不等）后调用，使 spec §4.2 四步真实发生：
    /// ①禁止盲覆盖（412 已抛出，不剥离 expectedETag 重试）；
    /// ②下载远端新版本（downloadConflict 闭包，加密走 cryptomatorFormat 解密下载）；
    /// ③本地修改存为冲突副本（新 fileId + ` (与远端冲突的副本 <时间>)` 命名 + upload/encryptedUpload 入队）；
    /// ④原 object 接受远端版本转 .synced。
    ///
    /// 与 `resolveConflict(strategy:.forkBothWithSuffix)` 的区别：**跳过「等待活跃操作」守卫**——
    /// 调用点已确认上传因 412 终止（网络传输已结束，仅队列 startedAt 尚未清理，resolveConflict 守卫会误拦）。
    /// isEncrypted/vaultId/downloadConflict 由调用方直接供给，避免要求 VFSProvider 完整实现 SyncVaultAccess。
    public func autoForkOnPreconditionFailure(
        fileId: String,
        storageClient: StorageClient,
        isEncrypted: Bool,
        vaultId: String?,
        downloadConflict: @escaping (String, String, URL) async throws -> String?,
        syncManager: SyncManager,
        cacheManager: any ConflictContentAccess
    ) async throws -> String? {
        // 采集 metadata + 在途上传操作 id（不施加「等待活跃操作」守卫——
        // 412 调用点已确认上传终止，startedAt 尚未清理是预期状态而非活跃传输）
        let (metadata, originalUploadIds) = try syncManager.withJournalCommit {
            guard let metadata = syncManager.getMetadata(fileId: fileId) else {
                throw SyncError.operationFailed("File metadata not found for auto-fork: \(fileId)")
            }
            let uploads = try syncManager.queue.itemsForFilePersistent(fileId: fileId).filter {
                switch $0.operation { case .upload, .encryptedUpload: return true; default: return false }
            }
            return (metadata, uploads.map(\.id))
        }
        let downloadedETag = try await performForkBoth(
            metadata: metadata, fileId: fileId, originalUploadIds: originalUploadIds,
            storageClient: storageClient, isEncrypted: isEncrypted, vaultId: vaultId,
            downloadConflict: downloadConflict, syncManager: syncManager, cacheManager: cacheManager)
        syncManager.processSyncQueue()
        return downloadedETag
    }

    /// 分叉保留两份的共享实现（sync-spec §4.2 步骤 2-4）。
    /// resolveConflict(.forkBothWithSuffix) 与 autoForkOnPreconditionFailure 均调此方法，
    /// 确保命名格式与分叉语义单一来源。
    ///
    /// **download-first 原子序（R1 返修 2026-12-08）**：先下载远端版本到临时路径，再 fork 本地副本，
    /// 最后 persistRestored 原对象。下载抛错时**零副作用**（fork 副本/元数据/队列项均不落盘），
    /// 调用方可安全 rethrow 让 Execution 保留原 op 重试（重试时再分叉幂等成功）。
    /// 返回远端 ETag（供调用方构造分叉后的原对象 VirtualFileItem）。
    // MARK: - Modify-conflict fork (DEF-116 heuristic — NOT exact-lineage covered)

    /// Modify-conflict (`modifyContent` 412 / manual "keep both") fork remains on the
    /// legacy heuristic: it dedupes only by `conflictFileName` prefix + parent +
    /// `.pendingUpload`, never by an origin operation/generation identity, and it
    /// re-enters the queue through `acceptSavePersistent` rather than the
    /// journal-first create-acceptance pipeline.
    ///
    /// REPORTED AS UNRESOLVED: this path is deliberately not migrated to
    /// `forkForAsyncCreate` exact lineage, so it provides no exact idempotency,
    /// lineage or fork-of-fork suppression guarantees. Do not claim full
    /// auto-fork coverage for modify conflicts until an exact-origin lineage
    /// design for modify is accepted.
    private func performForkBoth(
        metadata: FileMetadata,
        fileId: String,
        originalUploadIds: [String],
        storageClient: StorageClient,
        isEncrypted: Bool,
        vaultId: String?,
        downloadConflict: (String, String, URL) async throws -> String?,
        syncManager: SyncManager,
        cacheManager: any ConflictContentAccess
    ) async throws -> String? {
        func persistRestored(_ restored: FileMetadata, downloaded: URL, publishTo target: URL) throws {
            try syncManager.withJournalCommit {
                let newerOperations = try syncManager.queue.itemsForFilePersistent(fileId: fileId).contains {
                    $0.operation.fileId == fileId && !originalUploadIds.contains($0.id)
                }
                let current = syncManager.getMetadata(fileId: fileId)
                let metadataUnchanged = current?.localPath == metadata.localPath && current?.localModifiedAt == metadata.localModifiedAt
                if !newerOperations && metadataUnchanged {
                    try FileManager.default.createDirectory(at: target.deletingLastPathComponent(), withIntermediateDirectories: true)
                    guard rename(downloaded.path, target.path) == 0 else {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                    try syncManager.updateMetadataPersistent(restored)
                }
                try syncManager.queue.removeItemsPersistent(ids: originalUploadIds)
            }
        }
        func durableCopy(_ source: String, to destination: URL) throws {
            try FileManager.default.createDirectory(at: destination.deletingLastPathComponent(), withIntermediateDirectories: true)
            if copyfile(source, destination.path, nil, copyfile_flags_t(COPYFILE_CLONE)) != 0 {
                try FileManager.default.copyItem(at: URL(fileURLWithPath: source), to: destination)
            }
            let copied = try FileHandle(forWritingTo: destination)
            defer { try? copied.close() }
            try copied.synchronize()
            let fd = open(destination.deletingLastPathComponent().path, O_RDONLY)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            guard fsync(fd) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        // spec §4.2 步骤 3：分叉副本命名（「与远端冲突的副本」逐字出现）
        let conflictFileName = Self.conflictForkFileName(forOriginalName: metadata.name)

        // 前置校验：本地修改内容必须存在才能分叉（spec §4.2 步骤 3 前提）
        guard let currentLocal = metadata.localPath, FileManager.default.fileExists(atPath: currentLocal) else {
            throw SyncError.operationFailed("Conflict content is missing; original operation retained")
        }

        // ── download-first 原子序（R1 返修）：下载失败 = 零副作用（fork 副本不落盘）──
        // spec §4.2 步骤 2：下载远端新版本到临时路径（加密走 downloadConflict 闭包 / 非加密走 storageClient）
        let originalCacheURL = cacheManager.localPath(for: fileId)
        try FileManager.default.createDirectory(at: originalCacheURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        let downloadedURL = originalCacheURL.deletingLastPathComponent().appendingPathComponent("restore-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: downloadedURL) }

        let downloadedETag: String?
        if isEncrypted {
            guard let remotePath = metadata.remotePath else { throw SyncError.operationFailed("Conflict remote path is missing") }
            downloadedETag = try await downloadConflict(fileId, remotePath, downloadedURL)
        } else if let remotePath = metadata.remotePath {
            downloadedETag = try await storageClient.downloadFile(path: remotePath, to: downloadedURL, expectedETag: nil) { _ in }
        } else {
            throw SyncError.operationFailed("Conflict remote path is missing")
        }
        // 到此：远端版本已下载到 downloadedURL（临时）。以下 fork + persist 为本地写，不再触网。

        // DEF-116：幂等去重——fork（acceptSavePersistent）与 persistRestored 各自独立 withJournalCommit
        // 事务，fork 落盘后、persistRestored 执行前崩溃 → 重试时 conflictFileName 每次生成带新 UUID
        // 后缀，产生第二份分叉副本。按 conflictFileName 稳定前缀查询同 parentId 的 .pendingUpload
        // 元数据，命中即跳过 fork 创建直接 persistRestored，消除中途崩溃重试双分叉窗口（DEF-032 残余）。
        let forkPrefix = Self.conflictForkPrefix(forOriginalName: metadata.name)
        let forkAlreadyExists = syncManager.getAllMetadata().contains { existing in
            existing.fileId != fileId
                && existing.parentId == metadata.parentId
                && existing.syncStatus == .pendingUpload
                && existing.name.hasPrefix(forkPrefix)
        }

        // spec §4.2 步骤 3：保留本地修改为冲突副本（新 fileId + createFile 语义入队）
        // DEF-116：forkAlreadyExists 时跳过 fork 创建（幂等去重），直接 persistRestored
        if !forkAlreadyExists {
            if isEncrypted, let vaultId = vaultId {
                let conflictFileId = "pending_\(UUID().uuidString)"
                let conflictLocalURL = syncManager.queue.persistenceURL.deletingLastPathComponent().appendingPathComponent("pending_uploads").appendingPathComponent(UUID().uuidString)
                try durableCopy(currentLocal, to: conflictLocalURL)
                let conflictMeta = FileMetadata(
                    fileId: conflictFileId,
                    name: conflictFileName,
                    parentId: metadata.parentId,
                    isDirectory: metadata.isDirectory,
                    syncStatus: .pendingUpload,
                    localPath: conflictLocalURL.path,
                    remotePath: nil,
                    size: metadata.size,
                    localModifiedAt: Date(),
                    lastSyncTime: nil
                )
                // DEF-032（AD-189 R-1=B）：acceptSavePersistent 意图优先——commit journal 意图先于元数据
                // 落盘（SyncService+Enqueue :65→:68），崩溃经 recoverJournalCommits 精确快照回滚
                // （新建 fileId previous=nil → 删除），关闭裸写对 W1/W2 孤儿元数据窗口。
                try syncManager.acceptSavePersistent(metadata: conflictMeta, operation: .encryptedUpload(
                    fileId: conflictFileId,
                    fileName: conflictFileName,
                    parentId: metadata.parentId,
                    localPath: conflictLocalURL.path,
                    vaultId: vaultId
                ), expectedETag: nil) {}
            } else {
                let parentDir = metadata.remotePath.map { ($0 as NSString).deletingLastPathComponent } ?? "/"
                let conflictRemotePath = parentDir == "/" ? "/\(conflictFileName)" : "\(parentDir)/\(conflictFileName)"
                let conflictFileId = conflictRemotePath
                let conflictLocalURL = syncManager.queue.persistenceURL.deletingLastPathComponent().appendingPathComponent("pending_uploads").appendingPathComponent(UUID().uuidString)
                try durableCopy(currentLocal, to: conflictLocalURL)
                let conflictMeta = FileMetadata(
                    fileId: conflictFileId,
                    name: conflictFileName,
                    parentId: metadata.parentId,
                    isDirectory: metadata.isDirectory,
                    syncStatus: .pendingUpload,
                    localPath: conflictLocalURL.path,
                    remotePath: conflictRemotePath,
                    size: metadata.size,
                    localModifiedAt: Date(),
                    lastSyncTime: nil
                )
                // DEF-032（AD-189 R-1=B）：明文分支同构——意图优先替代裸写对
                // （expectedETag=nil 保持 create/If-None-Match:* 语义，spec §4.2 步骤 3）。
                try syncManager.acceptSavePersistent(metadata: conflictMeta, operation: .upload(fileId: conflictFileId, localPath: conflictLocalURL.path, remotePath: conflictRemotePath), expectedETag: nil) {}
            }
        }

        // spec §4.2 步骤 3 后半：原 object 接受远端版本（发布远端字节到缓存、转 .synced）
        var originalMeta = metadata
        originalMeta.etag = downloadedETag
        originalMeta.localPath = originalCacheURL.path
        originalMeta.syncStatus = .synced
        originalMeta.lastSyncTime = Date()
        try persistRestored(originalMeta, downloaded: downloadedURL, publishTo: originalCacheURL)

        // spec §4.2 步骤 3 收尾：清理旧冲突上传队列项，避免原文件与远端再次产生冲突
        try syncManager.queue.removeItemsPersistent(ids: originalUploadIds)
        return downloadedETag
    }

    // MARK: - DEF-208 create 路径 412 异步分叉副本（AD-187，sync-spec §4.2 步骤 3 create 变体）

    /// Create-412 preserves the blocked original and accepts exactly one new
    /// create through the same journal-first pipeline as Finder creation.
    /// Idempotency and fork-of-fork suppression use durable operation lineage;
    /// payload bytes are never treated as proof of object ownership.
    @discardableResult
    func forkForAsyncCreate(
        originalOperationId: String,
        originalObjectId: String,
        currentObjectId: String,
        originalGenerationId: String?,
        payloadPath: String,
        originalTargetPath: String,
        payloadSize: Int64?,
        acceptedModifiedAt: Date? = nil,
        isEncrypted: Bool,
        coordinator: CreateAcceptanceCoordinator,
        originalSourceStableId: String? = nil
    ) throws -> String? {
        let queue = coordinator.queue
        let origin = SyncCreateForkOrigin(
            operationId: originalOperationId, objectId: originalObjectId,
            generationId: originalGenerationId, sourceStableId: originalSourceStableId)

        // A fork is already a new logical object. Its own 412 must not create an
        // unbounded chain, including after the acceptance journal retired or the
        // transient WAL↔legacy link disappeared.
        let isForkOperation = try queue.createLineage(forForkOperationId: originalOperationId) != nil
        let isForkObject = try queue.createLineage(forForkObjectId: originalObjectId) != nil
        let isCurrentForkObject = try queue.createLineage(forForkObjectId: currentObjectId) != nil
        if isForkOperation || isForkObject || isCurrentForkObject { return nil }

        let pending = try queue.createAcceptanceEntry(
            forOriginOperationId: originalOperationId)?.createAcceptance
        if let pending {
            // The origin operation id is the immutable ownership key. Derived
            // object/generation values may legitimately change between attempts
            // (rename, source-key reuse, link loss), so they never hard-fail here.
            let replacement = payloadPath.isEmpty ? nil : URL(fileURLWithPath: payloadPath)
            return try coordinator.execute(
                pending, persistIfMissing: false,
                replacementSourceURL: replacement).fileId
        }
        if let lineage = try queue.createLineage(forOriginOperationId: originalOperationId) {
            // Journal retirement is the final activation step. A retired journal
            // with exact lineage is complete even if the original 412 is retried.
            return lineage.forkObjectId
        }
        // Recovery fallback for a lost link: the accepted source identity is
        // immutable, so the exact lineage can still be reused. Ambiguity fails
        // closed rather than allocating a second fork.
        if let sourceStableId = originalSourceStableId,
           let lineage = try queue.createLineage(
                forOriginObjectId: originalObjectId,
                sourceStableId: sourceStableId) {
            return lineage.forkObjectId
        }

        // No fork intent exists yet. Only the real, still-current conflict may
        // allocate one; an unrelated or stale metadata row is not an origin.
        guard let original = try coordinator.metadataStore.getMetadataPersistent(
            fileId: currentObjectId), original.syncStatus == .conflict else {
            return nil
        }

        let forkObjectId = UUID().uuidString
        let objectId = isEncrypted ? "pending_\(forkObjectId)" : forkObjectId
        let forkName = Self.conflictForkFileName(forOriginalName: original.name)
        let forkRemotePath: String
        if isEncrypted {
            forkRemotePath = ""
        } else {
            let parentDir = (originalTargetPath as NSString).deletingLastPathComponent
            forkRemotePath = (parentDir.isEmpty || parentDir == "/")
                ? "/\(forkName)" : "\(parentDir)/\(forkName)"
        }
        let acceptance = try CreateAcceptanceCoordinator.makeAcceptance(
            vaultId: coordinator.vaultId, objectId: objectId,
            parentId: original.parentId, name: forkName,
            size: payloadSize ?? original.size,
            acceptedModifiedAt: acceptedModifiedAt ?? original.localModifiedAt ?? Date(),
            sourceURL: URL(fileURLWithPath: payloadPath),
            targetPath: forkRemotePath,
            vfsRemotePath: isEncrypted ? objectId : forkRemotePath,
            metadataRemotePath: isEncrypted ? nil : forkRemotePath,
            isEncrypted: isEncrypted, isExcluded: false, origin: origin)
        return try coordinator.execute(acceptance, persistIfMissing: true).fileId
    }
}
