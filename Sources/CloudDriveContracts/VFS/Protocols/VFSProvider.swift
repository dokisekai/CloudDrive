//
//  VFSProvider.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  虚拟文件系统驱动协议 (抽象驱动层)
//

import Foundation

/// These are retryable presentation failures, never logical item absence.
public enum DirectoryPresentationReadError: Error, Sendable {
    case busy
    case unconfirmedMembership
}

/// A presentation snapshot is cache-eligible only when the driver confirms the
/// full listing was read and reconciled. It is never proof for a destructive write.
public struct DirectoryPresentationListing: Sendable {
    public let items: [VirtualFileItem]
    public let isComplete: Bool
    public init(items: [VirtualFileItem], isComplete: Bool) {
        self.items = items
        self.isComplete = isComplete
    }
}

/// 虚拟文件系统抽象驱动协议
public protocol VFSProvider: AnyObject, Sendable {
    var vaultId: String { get }
    var isEncrypted: Bool { get }
    var rootId: String { get }
    var storageCapabilities: StorageCapabilities { get }
    
    func getItem(id: String) throws -> VirtualFileItem?
    func listDirectory(directoryId: String, forceRefresh: Bool) async throws -> [VirtualFileItem]
    func listDirectoryPresentation(directoryId: String) async throws -> DirectoryPresentationListing
    /// Fresh remote entries only; no local queue overlay or cache fallback.
    func listOnlineDirectory(directoryId: String) async throws -> [VirtualFileItem]
    func createDirectory(name: String, parentId: String) async throws -> VirtualFileItem
    func uploadFile(localURL: URL, name: String, parentId: String) async throws -> VirtualFileItem
    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem
    func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws
    func downloadFile(fileId: String, to destinationURL: URL, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> String?
    func delete(itemId: String) async throws
    func moveItem(itemId: String, newParentId: String, newName: String?) async throws -> VirtualFileItem
    func copyItem(itemId: String, newParentId: String, newName: String?) async throws -> VirtualFileItem
    func copyItem(itemId: String, newParentId: String, newName: String?, cachedContentOverride: String, expectedSourceETag: String) async throws -> VirtualFileItem
    func modifyFile(fileId: String, newContent: URL) async throws -> VirtualFileItem
    func invalidateDirectoryCache(directoryId: String?)
    func readRange(fileId: String, range: ClosedRange<Int64>) async throws -> Data
    func readRange(fileId: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data
}

public extension VFSProvider {
    func listDirectoryPresentation(directoryId: String) async throws -> DirectoryPresentationListing {
        DirectoryPresentationListing(items: try await listDirectory(directoryId: directoryId, forceRefresh: true), isComplete: false)
    }
    func listOnlineDirectory(directoryId: String) async throws -> [VirtualFileItem] {
        throw StorageError.notSupported("Live remote-only listing unavailable")
    }
    func copyItem(itemId: String, newParentId: String, newName: String?, cachedContentOverride: String, expectedSourceETag: String) async throws -> VirtualFileItem {
        throw StorageError.notSupported("Verified cached-content copies are unavailable")
    }

    var storageCapabilities: StorageCapabilities {
        StorageCapabilities()
    }
    
    func uploadFile(localURL: URL, name: String, parentId: String, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> VirtualFileItem {
        try await uploadFile(localURL: localURL, name: name, parentId: parentId)
    }
    
    func downloadFile(fileId: String, to destinationURL: URL, expectedETag: String?, progress: ((Double) -> Void)?) async throws -> String? {
        guard expectedETag == nil else { throw StorageError.notSupported("Revision-bound VFS downloads are unavailable") }
        try await downloadFile(fileId: fileId, to: destinationURL, progress: progress)
        return nil
    }

    func readRange(fileId: String, range: ClosedRange<Int64>, expectedETag: String?) async throws -> Data {
        guard expectedETag == nil else { throw StorageError.notSupported("Revision-bound VFS range reads are unavailable") }
        return try await readRange(fileId: fileId, range: range)
    }

    func readRange(fileId: String, range: ClosedRange<Int64>) async throws -> Data {
        let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent("vfs_range_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempURL) }
        try await downloadFile(fileId: fileId, to: tempURL, progress: nil)
        guard let handle = try? FileHandle(forReadingFrom: tempURL) else {
            return Data()
        }
        defer { try? handle.close() }
        // DEF-002: clamp 前置 + UInt64 域 span 计算，规避负数 UInt64 转换与 Int64.max+1 溢出 trap
        let clampedLower = Swift.max(0, range.lowerBound)
        let start = UInt64(clampedLower)
        try handle.seek(toOffset: start)
        let upper = UInt64(Swift.max(0, range.upperBound))
        let span = upper >= start ? (upper &- start) &+ 1 : 0
        let count = Int(clamping: span)
        return (try handle.read(upToCount: count)) ?? Data()
    }
}

/// A direct mount is a namespace, not permission to address the entire drive.
/// Do not use URL standardization: an encoded or dot component must not be
/// reinterpreted as a different path by a protocol.
public enum DirectMappingBoundary {
    public static func canonical(_ path: String) throws -> String {
        let parts = path.split(separator: "/").map(String.init)
        guard parts.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("\\") && !$0.contains("\0") }) else {
            throw StorageError.invalidOperation
        }
        return "/" + parts.joined(separator: "/")
    }
    public static func validateName(_ name: String) throws {
        guard !name.isEmpty, !name.contains("/"), try canonical(name) == "/" + name else { throw StorageError.invalidOperation }
        try validateProtectedName(name)
    }
    private static func validateProtectedName(_ name: String) throws {
        let n = name.lowercased()
        guard !["masterkey.cryptomator", "vault.cryptomator", ".clouddrive-transactions", ".clouddrive-system"].contains(n),
              !n.hasSuffix(".cryptomator.bkup") else { throw StorageError.notSupported("Protected storage metadata is not a direct mount target") }
    }
    public static func validate(_ path: String, root: String, allowRoot: Bool = false) throws {
        let base = try canonical(root), target = try canonical(path)
        guard target == base ? allowRoot : (base == "/" ? target != "/" : target.hasPrefix(base + "/")) else {
            throw StorageError.invalidOperation
        }
        let relative = target.dropFirst(base == "/" ? 1 : base.count)
        for component in relative.split(separator: "/") { try validateProtectedName(String(component)) }
    }
    public static func overlaps(_ lhs: String, _ rhs: String) throws -> Bool {
        let a = try canonical(lhs), b = try canonical(rhs)
        return a == b || a == "/" || b == "/" || a.hasPrefix(b + "/") || b.hasPrefix(a + "/")
    }
}
