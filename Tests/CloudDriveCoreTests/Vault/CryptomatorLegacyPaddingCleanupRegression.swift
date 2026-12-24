//
//  CryptomatorLegacyPaddingCleanupRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-220「官方 vault 长名 .c9s 双孤儿写侧清理」回归（AD-185 R-4b）。
//    T-1  uploadFile 写新 28 字符 .c9s 成功后检出旧 27 字符无 `=` padding 孤儿→条件 DELETE+墓碑
//    T-2  无旧孤儿→零 DELETE 零墓碑（主写成功不受影响）
//    T-3  DELETE 412（旧目录被他人改动）→放弃清理留痕，主写仍成功（清理失败≠写失败）
//    T-4  currentResource 检出失败（listDirectory throw）→不阻断主写
//    T-5  createDirectory 写新 .c9s 成功后触发旧孤儿清理
//    T-6  双形态共存（旧 27 字符 + 新 28 字符）→旧删新留
//
//  范式照 EncryptedNameMappingRegression（真实 Masterkey + CryptomatorFormat + 内存 StorageClient mock）；
//  墓碑桥经 legacyPaddingCleanupTombstoneHook 注入捕获闭包（不依赖 sync_v2.db 全栈）。
//

import Foundation
import CloudDriveContracts
import CloudDriveCrypto
import CloudDriveVaultFormat
import CryptomatorCryptoLib

private struct LegacyCleanupFailure: Error, CustomStringConvertible {
    let description: String
    init(_ m: String) { self.description = m }
}

// MARK: - mock StorageClient

/// 内存型 StorageClient：支持 currentResource（列父目录命中）、条件 DELETE 记录 + 412 模拟。
/// 仅实现 base 方法 + 重载 delete(path:expectedETag:)；其余走 StorageClient+Defaults 协议扩展默认实现。
private final class LegacyCleanupStorage: StorageClient, @unchecked Sendable {
    var resourcesByPath: [String: [StorageResource]] = [:]
    var fileData: [String: Data] = [:]
    var deletedPaths: [String] = []
    var deletedTags: [String?] = []
    /// 命中即抛 412（模拟旧目录被他人改动）。
    var failDelete412OnPath: Set<String> = []
    /// listDirectory 抛错路径集合（模拟检出失败）。
    var failListOnPath: Set<String> = []

    func listDirectory(path: String) async throws -> [StorageResource] {
        if failListOnPath.contains(path) {
            throw StorageError.serverError(statusCode: 503, message: "Simulated listing failure")
        }
        return resourcesByPath[path] ?? []
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        guard let data = fileData[path] else { throw StorageError.notFound }
        try data.write(to: destinationURL)
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        fileData[remotePath] = (try? Data(contentsOf: localURL)) ?? Data()
    }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {
        deletedPaths.append(path); deletedTags.append(nil)
        removeFromResources(path: path)
    }
    /// 重载条件删除：记录 path+ETag；命中 failDelete412OnPath 抛 412。
    func delete(path: String, expectedETag: String?) async throws {
        if failDelete412OnPath.contains(path) {
            throw StorageError.serverError(statusCode: 412, message: "Precondition Failed: legacy orphan modified")
        }
        deletedPaths.append(path); deletedTags.append(expectedETag)
        removeFromResources(path: path)
    }
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func exists(path: String) async throws -> Bool { fileData[path] != nil || resourcesByPath[path] != nil }

    private func removeFromResources(path: String) {
        let parent = (path as NSString).deletingLastPathComponent
        let name = (path as NSString).lastPathComponent
        if var res = resourcesByPath[parent] {
            res.removeAll { $0.displayName == name }
            resourcesByPath[parent] = res
        }
        fileData.removeValue(forKey: path)
    }
}

// MARK: - 夹具

/// 真实 CryptomatorFormat（真实 AES-SIV 加解密）+ 内存 mock + 墓碑捕获闭包。每用例独立实例（DEF-019 夹具铁律②）。
private final class LegacyCleanupFixture {
    let format: CryptomatorFormat
    let storage: LegacyCleanupStorage
    let rootDirIdData: Data
    let rootDirPath: String

    /// 墓碑捕获：记录 hook 调用 (objectId, name, remotePath, remoteConfirmed)。
    var tombstoneCalls: [(objectId: String, name: String, remotePath: String, remoteConfirmed: Bool)] = []

    init() throws {
        let key = try VFSEncryption().generateMasterKey().0
        let storage = LegacyCleanupStorage()
        let format = CryptomatorFormat(masterkey: key, storageClient: storage, basePath: "/vault", scheme: .sivGcm)
        self.format = format
        self.storage = storage
        self.rootDirIdData = format.dirIdData(from: "ROOT")
        self.rootDirPath = try format.getDirPath(dirId: rootDirIdData)
        // 注入墓碑捕获闭包（模拟 EncryptedVFSProvider 接线 syncManager.recordTombstone）
        // 注：[weak self] 捕获要求 self 全部存储属性初始化完成，故置于 init 末尾
        format.legacyPaddingCleanupTombstoneHook = { [weak self] objectId, name, remotePath, remoteConfirmed in
            self?.tombstoneCalls.append((objectId, name, remotePath, remoteConfirmed))
        }
    }

    /// 植入旧 27 字符无 `=` padding 的 .c9s 孤儿目录到根目录（模拟 DEF-152 修复前本地写入产物）。
    /// 返回 (legacyDirPath, legacyDisplayName)。
    @discardableResult
    func plantLegacyOrphan(forName longName: String, etag: String? = "\"legacy-etag\"") -> (path: String, displayName: String) {
        let encName = try! format.getEncryptedFileName(name: longName, parentDirId: rootDirIdData)
        let deflatedBase = format.sha1Base64Url(encName)
        let legacyBase = deflatedBase.replacingOccurrences(of: "=", with: "")
        let displayName = "\(legacyBase).c9s"
        let dirPath = "\(rootDirPath)/\(displayName)"
        var res = storage.resourcesByPath[rootDirPath] ?? []
        res.append(StorageResource(
            path: dirPath, displayName: displayName, isDirectory: true,
            contentLength: 0, lastModified: Date(), etag: etag))
        storage.resourcesByPath[rootDirPath] = res
        return (dirPath, displayName)
    }

    /// 植入新 28 字符含 `=` padding 的 .c9s 目录到根目录（模拟 DEF-152 修复后 / 官方 cryptofs 写入产物）。
    @discardableResult
    func plantNewFormC9s(forName longName: String) -> (path: String, displayName: String) {
        let (_, _, encName, shortenedDirPath) = try! format.getFileRemotePath(name: longName, parentDirId: rootDirIdData)
        let deflatedBase = format.sha1Base64Url(encName)
        let displayName = "\(deflatedBase).c9s"
        let dirPath = shortenedDirPath!
        var res = storage.resourcesByPath[rootDirPath] ?? []
        res.append(StorageResource(
            path: dirPath, displayName: displayName, isDirectory: true,
            contentLength: 0, lastModified: Date(), etag: "\"new-etag\""))
        storage.resourcesByPath[rootDirPath] = res
        return (dirPath, displayName)
    }

    /// 写本地临时文件供 uploadFile 使用。
    func makeLocalFile(content: String = "test content for DEF-220") throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("def220-\(UUID().uuidString)")
        try content.data(using: .utf8)!.write(to: url)
        return url
    }
}

// MARK: - DEF-220 Cryptomator Legacy Padding Cleanup Regression Suite

public func runCryptomatorLegacyPaddingCleanupRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running Cryptomator Legacy Padding Cleanup Regressions (DEF-220 / AD-185 R-4b)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func require(_ condition: Bool, _ name: String) throws {
        if condition {
            print("  ✅ [DEF-220] PASSED: \(name)")
        } else {
            print("  ❌ [DEF-220] FAILED: \(name)")
            throw LegacyCleanupFailure("Regression failed: \(name)")
        }
    }

    let longName = String(repeating: "longname_segment_", count: 15) + ".txt"  // >220 字符

    // ── T-1 uploadFile 写新 .c9s 成功后检出旧孤儿→条件 DELETE+墓碑 ──
    do {
        let fix = try LegacyCleanupFixture()
        let legacy = fix.plantLegacyOrphan(forName: longName)
        let localFile = try fix.makeLocalFile()
        defer { try? FileManager.default.removeItem(at: localFile) }

        let item = try await fix.format.uploadFile(localURL: localFile, name: longName, parentDirId: fix.rootDirIdData)

        // 主写成功
        try require(item.name == longName, "T-1 主写成功返回正确名")
        // 旧孤儿被 DELETE
        try require(fix.storage.deletedPaths.contains(legacy.path), "T-1 旧孤儿 .c9s 目录被 DELETE")
        // DELETE 带 ETag（条件写，非无条件）
        if let idx = fix.storage.deletedPaths.firstIndex(of: legacy.path) {
            try require(fix.storage.deletedTags[idx] != nil, "T-1 DELETE 携带 ETag（条件写红线）")
        }
        // 墓碑 hook 被调用
        try require(fix.tombstoneCalls.count == 1, "T-1 墓碑 hook 调用 1 次")
        try require(fix.tombstoneCalls[0].remotePath == legacy.path, "T-1 墓碑 remotePath = 旧孤儿路径")
        try require(fix.tombstoneCalls[0].remoteConfirmed == true, "T-1 墓碑 remoteConfirmed=true（远端 DELETE 成功）")
        let expectedEncName = try fix.format.getEncryptedFileName(name: longName, parentDirId: fix.rootDirIdData)
        try require(fix.tombstoneCalls[0].objectId == "file_\(expectedEncName)",
                    "T-1 墓碑 objectId = file_<encName>")
    }

    // ── T-2 无旧孤儿→零 DELETE 零墓碑 ──
    do {
        let fix = try LegacyCleanupFixture()
        let localFile = try fix.makeLocalFile()
        defer { try? FileManager.default.removeItem(at: localFile) }

        let item = try await fix.format.uploadFile(localURL: localFile, name: longName, parentDirId: fix.rootDirIdData)

        try require(item.name == longName, "T-2 主写成功返回正确名")
        try require(fix.storage.deletedPaths.isEmpty, "T-2 无旧孤儿→零 DELETE")
        try require(fix.tombstoneCalls.isEmpty, "T-2 无旧孤儿→零墓碑")
    }

    // ── T-3 DELETE 412→放弃清理留痕，主写仍成功 ──
    do {
        let fix = try LegacyCleanupFixture()
        let legacy = fix.plantLegacyOrphan(forName: longName)
        fix.storage.failDelete412OnPath.insert(legacy.path)  // 模拟旧目录被他人改动
        let localFile = try fix.makeLocalFile()
        defer { try? FileManager.default.removeItem(at: localFile) }

        let item = try await fix.format.uploadFile(localURL: localFile, name: longName, parentDirId: fix.rootDirIdData)

        // 主写成功（清理失败≠写失败）
        try require(item.name == longName, "T-3 主写成功（清理 412 不阻断主流程）")
        // DELETE 尝试了但 412
        try require(fix.storage.deletedPaths.isEmpty, "T-3 412 致 DELETE 未生效（deletedPaths 空）")
        // 墓碑未写（清理放弃）
        try require(fix.tombstoneCalls.isEmpty, "T-3 412 放弃清理→零墓碑")
    }

    // ── T-4 currentResource 检出失败（listDirectory throw）→不阻断主写 ──
    do {
        let fix = try LegacyCleanupFixture()
        let legacy = fix.plantLegacyOrphan(forName: longName)
        fix.storage.failListOnPath.insert(fix.rootDirPath)  // 列父目录失败→currentResource throw
        let localFile = try fix.makeLocalFile()
        defer { try? FileManager.default.removeItem(at: localFile) }

        let item = try await fix.format.uploadFile(localURL: localFile, name: longName, parentDirId: fix.rootDirIdData)

        try require(item.name == longName, "T-4 检出失败不阻断主写")
        try require(!fix.storage.deletedPaths.contains(legacy.path), "T-4 检出失败→旧孤儿未被 DELETE")
        try require(fix.tombstoneCalls.isEmpty, "T-4 检出失败→零墓碑")
    }

    // ── T-5 createDirectory 写新 .c9s 成功后触发旧孤儿清理 ──
    do {
        let fix = try LegacyCleanupFixture()
        let longDirName = String(repeating: "verylongdirname_", count: 15)  // >220 字符
        let legacy = fix.plantLegacyOrphan(forName: longDirName)
        let dirId = UUID().uuidString

        let item = try await fix.format.createDirectory(name: longDirName, parentDirId: fix.rootDirIdData, directoryId: dirId)

        try require(item.name == longDirName, "T-5 主创建成功返回正确名")
        try require(fix.storage.deletedPaths.contains(legacy.path), "T-5 旧孤儿 .c9s 目录被 DELETE")
        try require(fix.tombstoneCalls.count == 1, "T-5 墓碑 hook 调用 1 次")
        try require(fix.tombstoneCalls[0].remotePath == legacy.path, "T-5 墓碑 remotePath = 旧孤儿路径")
        try require(fix.tombstoneCalls[0].objectId == dirId, "T-5 墓碑 objectId = dirId")
        try require(fix.tombstoneCalls[0].remoteConfirmed == true, "T-5 墓碑 remoteConfirmed=true")
    }

    // ── T-6 双形态共存（旧 27 字符 + 新 28 字符）→旧删新留 ──
    do {
        let fix = try LegacyCleanupFixture()
        let legacy = fix.plantLegacyOrphan(forName: longName)
        let newForm = fix.plantNewFormC9s(forName: longName)
        let localFile = try fix.makeLocalFile()
        defer { try? FileManager.default.removeItem(at: localFile) }

        _ = try await fix.format.uploadFile(localURL: localFile, name: longName, parentDirId: fix.rootDirIdData)

        // 旧形态被 DELETE
        try require(fix.storage.deletedPaths.contains(legacy.path), "T-6 旧 27 字符 .c9s 被 DELETE")
        // 新形态未被 DELETE（新留）
        try require(!fix.storage.deletedPaths.contains(newForm.path), "T-6 新 28 字符 .c9s 未被 DELETE（新留）")
        // 墓碑仅旧路径
        try require(fix.tombstoneCalls.count == 1, "T-6 墓碑仅 1 条（旧路径）")
        try require(fix.tombstoneCalls[0].remotePath == legacy.path, "T-6 墓碑 remotePath = 旧路径（非新路径）")
    }

    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("✅ DEF-220 Cryptomator Legacy Padding Cleanup Regressions: ALL PASSED")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
}
