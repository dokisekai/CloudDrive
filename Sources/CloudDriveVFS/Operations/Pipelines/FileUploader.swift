//
//  FileUploader.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  文件上传操作流水线
//

import Foundation

/// 文件上传流水线执行器
public final class FileUploader: @unchecked Sendable {
    private let context: FileOperationContext
    private let fileManager = FileManager.default
    
    public init(context: FileOperationContext) {
        self.context = context
    }
    
    /// 执行上传
    public func upload(
        localURL: URL,
        remotePath: String,
        fileId: String,
        onProgress: (@Sendable (Double) -> Void)? = nil
    ) async throws {
        guard let storageClient = context.storageClient else {
            throw SyncError.storageNotConfigured
        }
        
        let fileName = localURL.lastPathComponent
        let opId = context.tracker.addOperation(
            type: .upload,
            fileName: fileName,
            filePath: remotePath
        )
        
        context.tracker.updatePhase(id: opId, phase: .transferring(progress: 0.0, transferredBytes: 0, totalBytes: 0))
        
        do {
            // DEF-050 B1-F05①：元数据读取前移取 etag 基线（条件写前提；DirectMappingVFSProvider:961 生产范式）
            let existingMeta = self.context.syncService.getMetadata(fileId: fileId)
            let baseETag = existingMeta?.etag

            // DEF-050 B1-F05②：条件写 mode 重载——有基线→If-Match，无基线→If-None-Match:*；杜绝盲重载 nil→forceOverwrite 无条件 PUT（红线）
            let newETag = try await storageClient.uploadFile(
                localURL: localURL,
                to: remotePath,
                mode: baseETag.map { .replace(expectedETag: $0) } ?? .createIfAbsent
            ) { progress in
                self.context.tracker.updateProgress(id: opId, progress: progress)
                onProgress?(progress)
            }

            // DEF-050 B1-F05③：响应 etag 为 nil 时经 currentResource 探测补取（WebDAVClient+Transfers:159 先例）；仍 nil 保持旧值+留痕
            var confirmedETag = newETag
            if confirmedETag == nil {
                confirmedETag = try? await storageClient.currentResource(path: remotePath)?.etag
                if confirmedETag == nil {
                    logWarning(.sync, "DEF-050: Upload response and probe returned no ETag; retaining the existing baseline: \(remotePath)")
                }
            }

            // 写入本地缓存（DEF-050 B1-F06：do/catch 降级 cloudOnly 不抛错——R-2A：与 createIfAbsent 组合避免「重试→412 伪分叉」；spec §2.2 状态诚实；confirmedETag 透传闭合 contentIndex 版本记录）
            context.tracker.updatePhase(id: opId, phase: .committingCache)
            var cacheFailed = false
            do {
                try self.context.cacheService.cacheFile(fileId: fileId, from: localURL, policy: .automatic, confirmedETag: confirmedETag)
            } catch {
                cacheFailed = true
                logWarning(.sync, "DEF-050: Cache write failed; falling back to cloudOnly (confirmed remote write is not rolled back): fileId=\(fileId) \(error.localizedDescription)")
            }

            // 更新元数据
            context.tracker.updatePhase(id: opId, phase: .updatingDatabase)
            var meta = existingMeta ?? FileMetadata(
                fileId: fileId,
                name: fileName,
                parentId: (remotePath as NSString).deletingLastPathComponent,
                isDirectory: false,
                syncStatus: .synced
            )
            meta.syncStatus = cacheFailed ? .cloudOnly : .synced
            meta.remotePath = remotePath
            meta.localPath = cacheFailed ? nil : self.context.cacheService.localPath(for: fileId).path
            meta.remoteModifiedAt = Date()
            meta.lastSyncTime = Date()
            // DEF-050 B1-F05④：etag 落库双写（remoteETag 供原 FileDeleter 先例（已随 DEF-133 删除）的删除基线优先消费）；nil 不覆写既有值
            if let confirmedETag {
                meta.etag = confirmedETag
                meta.remoteETag = confirmedETag
            }
            // DEF-050 B1-F07：抛出版直调（原 FileDeleter 先例（已随 DEF-133 删除）），DB 写失败显式上抛进 catch 标 .failed
            try self.context.syncService.metadataStore.updateMetadataPersistent(meta)

            context.tracker.updatePhase(id: opId, phase: .completed(duration: 0))
        } catch {
            context.tracker.updatePhase(id: opId, phase: .failed(error: error.localizedDescription, retryCount: 0))
            throw error
        }
    }
}
