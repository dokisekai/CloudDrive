//
//  VaultIgnoreVFSDelegate.swift
//  CloudDriveContracts
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  忽略规则文件同步代理契约
//

import Foundation

public protocol VaultIgnoreVFSDelegate: AnyObject, Sendable {
    func listDirectoryFromWebDAVAsync(directoryId: String) async throws -> [VirtualFileItem]
    func downloadConflictContent(fileId: String, remotePath: String, to destinationURL: URL) async throws -> String?
    func uploadFile(localURL: URL, name: String, parentId: String) async throws -> VirtualFileItem
}
