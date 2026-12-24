//
//  CacheReconciler.swift
//  CloudDriveCache
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  磁盘物理文件与元数据对账器
//

import Foundation
import CloudDriveContracts

/// 磁盘与元数据一致性对账器
public final class CacheReconciler: Sendable {
    private let storage: CacheDiskStorageProtocol
    private let metadataStore: CacheMetadataStoreProtocol
    
    public init(
        storage: CacheDiskStorageProtocol,
        metadataStore: CacheMetadataStoreProtocol
    ) {
        self.storage = storage
        self.metadataStore = metadataStore
    }
    
    /// 执行磁盘与元数据对账
    public func reconcile() {
        let diskFiles = storage.listAllDiskFiles()
        let currentMetadata = metadataStore.getAllMetadata()
        var updated = false
        var knownDiskPaths: Set<String> = []

        // 1. 清除元数据中存在但物理磁盘文件已丢失的假元数据（先通过 storage.exists 兼容超长 fileId 的 SHA-256 折叠路径）
        for (key, meta) in currentMetadata {
            if storage.exists(fileId: key) {
                knownDiskPaths.insert(storage.localPath(for: key).standardizedFileURL.path)
            } else if meta.policy != .pinned {
                let cleanKey = key.hasPrefix("/") ? String(key.dropFirst()) : key
                _ = metadataStore.remove(for: key)
                _ = metadataStore.remove(for: cleanKey)
                updated = true
            }
        }

        // 2. 扫描磁盘上存在但元数据中缺失的文件：补齐元数据
        for fileId in diskFiles {
            let cleanId = fileId.hasPrefix("/") ? String(fileId.dropFirst()) : fileId
            let diskPath = storage.localPath(for: cleanId).standardizedFileURL.path
            if knownDiskPaths.contains(diskPath) {
                continue
            }
            if currentMetadata[cleanId] == nil && currentMetadata["/\(cleanId)"] == nil {
                let size = storage.fileSize(for: fileId)
                let now = Date()
                metadataStore.set(CacheMetadata(
                    fileId: cleanId,
                    size: size,
                    downloadedAt: now,
                    lastAccessedAt: now,
                    policy: .automatic
                ))
                updated = true
            }
        }

        if updated {
            metadataStore.save(immediate: true)
        }
    }
}
