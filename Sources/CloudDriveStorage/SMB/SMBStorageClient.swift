//
//  SMBStorageClient.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  SMB / CIFS / Windows 局域网共享存储客户端 (基于 macOS NetFS 原生内核挂载与 POSIX 文件系统)
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
import NetFS
import UniformTypeIdentifiers
import CryptoKit

/// SMB 协议存储客户端
public final class SMBStorageClient: MountedStorageClient {
    public let config: SMBStorageConfig
    private var cachedMountPath: String?
    private let mountLock = NSLock()

    public init(config: SMBStorageConfig, managedWrites: Bool = false) {
        self.config = config
        super.init(subpath: config.path, managedWrites: managedWrites)
    }

    // MARK: - Mount Management
    
    private func isVolumeMatching(url: URL, host: String, share: String) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.volumeURLForRemountingKey, .volumeNameKey]) else {
            return false
        }
        if let remountURL = values.volumeURLForRemounting {
            if let remountHost = remountURL.host,
               remountHost.caseInsensitiveCompare(host) == .orderedSame {
                let remountShare = remountURL.path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
                // Fail closed on unknown account/port. Never reuse another user's same-named share.
                if remountShare.caseInsensitiveCompare(share) == .orderedSame,
                   (remountURL.port ?? 445) == config.port,
                   !config.username.isEmpty,
                   let user = remountURL.user,
                   user.caseInsensitiveCompare(config.username) == .orderedSame {
                    return true
                }
            }
        }
        return false
    }

    private func findMountedVolume(host: String, share: String) -> String? {
        let volumesURL = URL(fileURLWithPath: "/Volumes")
        guard let items = try? fileManager.contentsOfDirectory(at: volumesURL, includingPropertiesForKeys: [.volumeURLForRemountingKey, .volumeNameKey], options: [.skipsHiddenFiles]) else {
            return nil
        }
        for item in items {
            if isVolumeMatching(url: item, host: host, share: share) {
                return item.path
            }
        }
        return nil
    }

    /// 确保 SMB 共享已被挂载，并返回挂载点本地绝对路径
    public override func ensureMounted() throws -> String {
        mountLock.lock(); defer { mountLock.unlock() }
        if let cached = cachedMountPath, isVolumeMatching(url: URL(fileURLWithPath: cached), host: config.host, share: config.share.trimmingCharacters(in: CharacterSet(charactersIn: "/"))) {
            return cached
        }
        
        let cleanShare = config.share.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        
        // 1. 优先通过系统已挂载卷列表检查是否已有匹配主机与共享名的挂载点
        if let matched = findMountedVolume(host: config.host, share: cleanShare) {
            self.cachedMountPath = matched
            return matched
        }
        
        // 2. 调用 macOS 原生 NetFSMountURLSync 挂载
        guard let smbURL = config.fullSMBURL else {
            throw StorageError.invalidOperation
        }
        
        let userCF = config.username.isEmpty ? nil : (config.username as CFString)
        let passCF = config.password.isEmpty ? nil : (config.password as CFString)
        
        var mountpoints: Unmanaged<CFArray>?
        let status = NetFSMountURLSync(
            smbURL as CFURL,
            nil,
            userCF,
            passCF,
            nil,
            nil,
            &mountpoints
        )
        
        // 0: 成功挂载
        if status == 0, let unmanagedArray = mountpoints {
            let array = unmanagedArray.takeRetainedValue() as? [String]
            if let firstMount = array?.first, isVolumeMatching(url: URL(fileURLWithPath: firstMount), host: config.host, share: cleanShare) {
                self.cachedMountPath = firstMount
                return firstMount
            }
        }
        
        // 17 (EEXIST) 或 16 (EBUSY): 已挂载，重新扫描确认
        if status == 17 || status == 16 || status == 0 {
            if let matched = findMountedVolume(host: config.host, share: cleanShare) {
                self.cachedMountPath = matched
                return matched
            }
            // No fallback to /Volumes/<share>; a regular directory or another
            // host/account's mount is not proof of the intended SMB connection.
        }

        // 如果返回权限错误
        if status == 13 || status == 80 { // EACCES or auth failure
            throw StorageError.authenticationFailed
        }
        
        throw StorageError.networkError("Unable to mount SMB share [\(config.displayURL)], error code: \(status)")
    }
    
    /// 将 VFS 逻辑路径映射为本地挂载点绝对 URL
}
