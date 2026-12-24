//
//  DirectoryThumbnailCatalogManager.swift
//  CloudDrivePreview
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  目录级单一清单包 (.thumbnails.catalog) 内存缓存与云端同步管理器
//

import Foundation
import CloudDriveContracts

/// Legacy directory catalog compatibility. No access to local catalog files,
/// remote catalog objects, or delegate methods is permitted in minimal mode.
public final class DirectoryThumbnailCatalogManager: @unchecked Sendable {
    public static let shared = DirectoryThumbnailCatalogManager()
    private init() {}

    public func getThumbnailData(directoryId: String, fileId: String, minTimestamp: Int64? = nil) -> Data? { nil }
    public func getThumbnailData(directoryId: String, filename: String, minTimestamp: Int64? = nil) -> Data? { nil }

    public func ensureCatalogLoaded(directoryId: String, syncDelegate: (any ThumbnailRemoteSyncDelegate)? = nil) async -> ThumbnailCatalog {
        ThumbnailCatalog()
    }

    public func recordThumbnail(
        directoryId: String,
        filename: String,
        fileId: String,
        imageData: Data,
        timestamp: Int64,
        width: Int,
        height: Int,
        syncDelegate: (any ThumbnailRemoteSyncDelegate)? = nil
    ) {}

    public func removeThumbnail(
        directoryId: String,
        filename: String? = nil,
        fileId: String? = nil,
        syncDelegate: (any ThumbnailRemoteSyncDelegate)? = nil
    ) {}

    // MARK: - Backward-compatible overloads with `vfs` parameter
    
    public func ensureCatalogLoaded(directoryId: String, vfs: (any ThumbnailRemoteSyncDelegate)?) async -> ThumbnailCatalog {
        return await ensureCatalogLoaded(directoryId: directoryId, syncDelegate: vfs)
    }

    public func recordThumbnail(
        directoryId: String,
        filename: String,
        fileId: String,
        imageData: Data,
        timestamp: Int64,
        width: Int,
        height: Int,
        vfs: (any ThumbnailRemoteSyncDelegate)?
    ) {
        recordThumbnail(
            directoryId: directoryId,
            filename: filename,
            fileId: fileId,
            imageData: imageData,
            timestamp: timestamp,
            width: width,
            height: height,
            syncDelegate: vfs
        )
    }

    public func removeThumbnail(
        directoryId: String,
        filename: String? = nil,
        fileId: String? = nil,
        vfs: (any ThumbnailRemoteSyncDelegate)?
    ) {
        removeThumbnail(
            directoryId: directoryId,
            filename: filename,
            fileId: fileId,
            syncDelegate: vfs
        )
    }
    
    public func clearAll() {}
}
