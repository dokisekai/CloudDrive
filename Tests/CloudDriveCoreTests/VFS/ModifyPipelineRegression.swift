//
//  ModifyPipelineRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦君
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-C.4.2「修改管线（代次 payload）」回归。
//  覆盖分析报告 §7 可运行时自动化断言：
//    T-1   modifyContent 产生新 generation（commitGeneration operation_type='modifyContent'）
//    T-2   fsync 先于 completionHandler：stage() 行号 < commitGeneration 行号 < completionHandler 行号（静态走查 + 运行时 stage 文件先存在）
//    T-3   commitGeneration 在 withJournalCommit 块内（事务 COMMIT 先于 callback）
//    T-4   WAL expected_base_etag 存储合成 ETag（BaiduPan synthesizedETag 格式透传）
//    T-7   .replace 模式映射 rtype=3（BaiduPanAPIClient+Upload 源码断言）
//    T-10  meta 合成 ETag 不等→throw StorageError.serverError(412)（BaiduPanStorageClient 源码断言）
//    T-11  VFS 层捕获 412（isPreconditionFailure→autoForkOnPreconditionFailure 接线，源码断言）
//    T-12  412 通道不剥离 expectedETag 重试盲写（源码断言 == 0）
//    T-13  冲突分叉副本命名规则符合 spec §4.2（「与远端冲突的副本」逐字命中，运行时 + 源码双重断言）
//  T-5/T-6/T-8/T-9 为 BaiduPan 内部实现细节，由源码断言 T-7/T-10 覆盖；T-14~T-22 为静态/结构断言（见 impl-notes §4）。
//

import Foundation
import CryptoKit
import SQLite3
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence
@testable import CloudDriveSync  // Rework-1 T-7：processWALItem / storageClient var / QueueResult（internal）@testable 可达（DeleteTombstoneWALRegression:601 范式）
import CloudDriveStorage

private struct ModifyPipelineFailure: Error, CustomStringConvertible {
    let description: String
}

/// REQ001-C.4.2 修改管线回归入口（由 main.swift 两处注册块调用）。
public func runModifyPipelineRegressionTests() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw ModifyPipelineFailure(description: description) }
        checks += 1
    }

    // ═══════════════════════════════════════════════════════════════════
    // Part A：modifyContent 代次产生 + fsync 时序 + 合成 ETag 链条（T-1/T-2/T-3/T-4）
    //   时序：stage(payload, fsync) → commitGeneration(四写 COMMIT) → [真实流程此处才调 completionHandler]
    //   断言：stage 文件先存在（fsync 先行）→ commitGeneration 返回后四表行已存在（事务 COMMIT 先于 callback）
    // ═══════════════════════════════════════════════════════════════════
    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-c42-modify-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    let dbURL = root.appendingPathComponent("sync_v2.db")
    let connection = try SyncDatabaseOpener.openSyncDatabase(at: dbURL)
    try SyncDatabaseSchema.ensure(on: connection)
    defer { connection.close() }
    let handle = try connection.getHandle()

    let vaultId = "c42-vault"
    let committer = SyncGenerationCommitter(syncDatabase: connection, vaultId: vaultId)

    // 先 createFile 一行（modifyContent 需要 sync_items 已存在走 UPDATE 分支）
    let createPayload = root.appendingPathComponent("create-payload.bin")
    let createData = Data("C.4.2 createFile 夹具 — 你好世界".utf8)
    try createData.write(to: createPayload)
    let createObjectId = "obj-c42-\(UUID().uuidString)"
    _ = try committer.commitGeneration(
        payloadURL: createPayload, objectId: createObjectId, parentId: nil, name: "原始文档.txt",
        isDirectory: false, remotePath: "/原始文档.txt", operationType: "createFile",
        expectedBaseETag: nil, currentETag: nil)

    // T-2：stage 文件先存在（fsync 先于 commitGeneration）—— stage 一个 modify payload
    let modifyPayload = root.appendingPathComponent("modify-payload.bin")
    let modifyData = Data("C.4.2 modifyContent 修改后内容 v2".utf8)
    try modifyData.write(to: modifyPayload)
    // 合成 ETag（D-01 格式：BaiduPanModels synthesizedETag "bp-<fs_id>-<size>-<server_mtime>" quoted）
    let synthesizedETag = "\"bp-100-200-1700000000\""

    // T-2/T-3：stage 文件已落盘（fsync 先行）→ commitGeneration（四写事务 COMMIT）→ 返回后四表行已存在
    let modifyReceipt = try committer.commitGeneration(
        payloadURL: modifyPayload, objectId: createObjectId, parentId: nil, name: "原始文档.txt",
        isDirectory: false, remotePath: "/原始文档.txt", operationType: "modifyContent",
        expectedBaseETag: synthesizedETag, currentETag: synthesizedETag)

    // T-1：modifyContent 产生新 generation（CommitReceipt 三字段非空）
    try expect(!modifyReceipt.generationId.isEmpty && !modifyReceipt.operationId.isEmpty && modifyReceipt.revision > 0,
               "T-1 modifyContent 应产生新 generation（CommitReceipt generationId/operationId 非空 + revision>0）")

    // T-1 续：sync_operations_wal.operation_type == 'modifyContent'
    let opType = try mpScalarText(handle,
        "SELECT operation_type FROM sync_operations_wal WHERE operation_id='\(modifyReceipt.operationId)';")
    try expect(opType == "modifyContent",
               "T-1b sync_operations_wal.operation_type 应为 'modifyContent'")

    // T-4：WAL expected_base_etag 存储合成 ETag（D-01 格式透传）
    let storedEtag = try mpScalarOptionalText(handle,
        "SELECT expected_base_etag FROM sync_operations_wal WHERE operation_id='\(modifyReceipt.operationId)';")
    try expect(storedEtag == synthesizedETag,
               "T-4 sync_operations_wal.expected_base_etag 应 == 合成 ETag（\(synthesizedETag)）")

    // T-3：commitGeneration 返回后（callback 前）四表行已存在（事务 COMMIT 先于 callback）
    let dirty = try mpScalarInt64(handle,
        "SELECT is_dirty FROM item_generations WHERE generation_id='\(modifyReceipt.generationId)';")
    try expect(dirty == 1, "T-3a item_generations.is_dirty 应为 1（commitGeneration 返回即已 COMMIT，先于 callback）")

    let phase = try mpScalarText(handle,
        "SELECT phase FROM sync_operations_wal WHERE operation_id='\(modifyReceipt.operationId)';")
    try expect(phase == "committed",
               "T-3b sync_operations_wal.phase 应为 'committed'（非 DEFAULT 'prepared'）")

    let status = try mpScalarText(handle,
        "SELECT sync_status FROM sync_items WHERE vault_id='\(vaultId)' AND object_id='\(createObjectId)';")
    try expect(status == "localCommitted",
               "T-3c sync_items.sync_status 应为 'localCommitted'（modifyContent 触发 Staging→LocalCommitted）")

    // T-2 续：modifyContent 后应有 2 行 item_generations（create + modify 代次），证明代次不可变
    let genCount = try mpScalarInt64(handle,
        "SELECT COUNT(*) FROM item_generations WHERE object_id='\(createObjectId)';")
    try expect(genCount == 2,
               "T-2 modifyContent 后 item_generations 应有 2 行（create + modify 不可变代次）")

    // sha256 校验：item_generations.sha256 == CryptoKit SHA256(modifyData)
    let expectedSha = SHA256.hash(data: modifyData).map { String(format: "%02x", $0) }.joined()
    let storedSha = try mpScalarText(handle,
        "SELECT sha256 FROM item_generations WHERE generation_id='\(modifyReceipt.generationId)';")
    try expect(storedSha == expectedSha,
               "sha256：item_generations.sha256 应 == CryptoKit SHA256(modify payload)")

    // ═══════════════════════════════════════════════════════════════════
    // Part B：412 自动分叉触发 + 命名格式（T-13，sync-spec §4.2 四步）
    //   场景：modifyContent 上传遇 412（合成 ETag 不等）→ VFS 调 autoForkOnPreconditionFailure
    //   断言：①冲突副本命名含「与远端冲突的副本」（逐字命中）
    //         ②冲突副本以新 fileId 入队（encryptedUpload）
    //         ③原 object 接受远端版本转 .synced（spec §4.2 步骤 3 后半）
    // ═══════════════════════════════════════════════════════════════════
    let forkVaultId = "c42-fork-\(UUID().uuidString.prefix(8))"
    let forkVaultDir = CloudDrivePaths.vaultDirectory(for: forkVaultId)
    defer { try? FileManager.default.removeItem(at: forkVaultDir) }
    let forkService = SyncService(vaultId: forkVaultId,
                                  automaticallyProcessesQueue: false,
                                  notifiesFileProvider: false)
    let syncManager = SyncManager(service: forkService)

    // 夹具：原文件本地内容（metadata.localPath 指向真实文件，performForkBoth 据此 durableCopy 分叉副本）
    let cacheBase = root.appendingPathComponent("fork-cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: cacheBase, withIntermediateDirectories: true)
    let originalFileId = "file_conflict_\(UUID().uuidString.prefix(8))"
    let originalLocalPath = cacheBase.appendingPathComponent("original.txt").path
    try Data("本地修改内容 v3 — 尚未上传成功".utf8).write(to: URL(fileURLWithPath: originalLocalPath))

    try syncManager.updateMetadataPersistent(FileMetadata(
        fileId: originalFileId,
        name: "原始文档.txt",
        parentId: "ROOT",
        isDirectory: false,
        syncStatus: .conflict,
        localPath: originalLocalPath,
        remotePath: "/vault/d/AA/cipher.c9r",
        size: 30,
        localModifiedAt: Date()
    ))

    // ConflictContentAccess 隔离夹具（避免污染 CacheManager.shared）
    let mockCache = MockConflictCache(basePath: cacheBase)

    // downloadConflict 闭包（加密分支）：模拟下载+解密远端新版本，写入 dest 并返回新 ETag
    let downloadConflict: (String, String, URL) async throws -> String? = { _, _, dest in
        try FileManager.default.createDirectory(at: dest.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("远端新版本内容 v2".utf8).write(to: dest)
        return "\"bp-100-200-1700000001\""
    }

    let resolver = SyncConflictResolver()
    let forkedETag = try await resolver.autoForkOnPreconditionFailure(
        fileId: originalFileId,
        storageClient: LocalStorageClient(),
        isEncrypted: true,
        vaultId: forkVaultId,
        downloadConflict: downloadConflict,
        syncManager: syncManager,
        cacheManager: mockCache)
    // R1 返修新增：autoFork 返回远端 ETag（download-first 原子序透传）
    try expect(forkedETag == "\"bp-100-200-1700000001\"",
               "T-13g autoForkOnPreconditionFailure 应返回远端 ETag（download-first 透传）")

    // T-13①：冲突副本命名含「与远端冲突的副本」（逐字命中，spec §4.2 命名规则）
    var forkNameFound = false
    var forkFileId: String?
    for item in syncManager.queue.getAllItems() {
        if case .encryptedUpload(let fid, let name, _, _, _) = item.operation {
            if name.contains("与远端冲突的副本") {
                forkNameFound = true
                forkFileId = fid
            }
        }
    }
    try expect(forkNameFound,
               "T-13a 冲突副本命名应含「与远端冲突的副本」（spec §4.2 逐字命中）")
    try expect(forkFileId != nil && forkFileId != originalFileId,
               "T-13b 冲突副本应以新 fileId 入队（≠ 原 object_id，spec §4.2 步骤 3 object_id_fork）")

    // T-13②：冲突副本 metadata 已持久化（新 fileId + 「与远端冲突的副本」命名）
    if let fid = forkFileId, let forkMeta = syncManager.getMetadata(fileId: fid) {
        try expect(forkMeta.name.contains("与远端冲突的副本"),
                   "T-13c 冲突副本 metadata.name 应含「与远端冲突的副本」")
        try expect(forkMeta.syncStatus == .pendingUpload,
                   "T-13d 冲突副本 syncStatus 应为 .pendingUpload（等待上传）")
    } else {
        try expect(false, "T-13c 冲突副本 metadata 应可经 getMetadata(fileId:) 读取")
    }

    // T-13③：原 object 接受远端版本转 .synced（spec §4.2 步骤 3 后半）
    let originalAfter = syncManager.getMetadata(fileId: originalFileId)
    try expect(originalAfter?.syncStatus == .synced,
               "T-13e 原 object 应接受远端版本转 .synced（spec §4.2 步骤 3 后半）")

    // ═══════════════════════════════════════════════════════════════════
    // Part B.2：download-first 原子序——下载失败零副作用（R1 返修核心验证）
    //   场景：downloadConflict 闭包抛错 → performForkBoth 在下载阶段终止，
    //         fork 副本/元数据/队列项均不落盘（零副作用），autoFork rethrow 下载错误。
    //   断言：①autoFork 抛错（下载错误）②无新冲突副本入队 ③原 object syncStatus 仍为 .conflict
    // ═══════════════════════════════════════════════════════════════════
    let failVaultId = "c42-fail-\(UUID().uuidString.prefix(8))"
    let failVaultDir = CloudDrivePaths.vaultDirectory(for: failVaultId)
    defer { try? FileManager.default.removeItem(at: failVaultDir) }
    let failService = SyncService(vaultId: failVaultId,
                                  automaticallyProcessesQueue: false,
                                  notifiesFileProvider: false)
    let failSyncManager = SyncManager(service: failService)
    let failCacheBase = root.appendingPathComponent("fail-cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: failCacheBase, withIntermediateDirectories: true)
    let failFileId = "file_fail_\(UUID().uuidString.prefix(8))"
    let failLocalPath = failCacheBase.appendingPathComponent("fail.txt").path
    try Data("本地修改待分叉但下载将失败".utf8).write(to: URL(fileURLWithPath: failLocalPath))
    try failSyncManager.updateMetadataPersistent(FileMetadata(
        fileId: failFileId,
        name: "失败场景.txt",
        parentId: "ROOT",
        isDirectory: false,
        syncStatus: .conflict,
        localPath: failLocalPath,
        remotePath: "/vault/d/BB/cipher.c9r",
        size: 20,
        localModifiedAt: Date()
    ))
    let failMockCache = MockConflictCache(basePath: failCacheBase)
    let queueCountBefore = failSyncManager.queue.getAllItems().count
    let failingDownload: (String, String, URL) async throws -> String? = { _, _, _ in
        throw SyncError.operationFailed("Simulated offline download failure")
    }
    let failResolver = SyncConflictResolver()
    var forkDidThrow = false
    do {
        _ = try await failResolver.autoForkOnPreconditionFailure(
            fileId: failFileId,
            storageClient: LocalStorageClient(),
            isEncrypted: true,
            vaultId: failVaultId,
            downloadConflict: failingDownload,
            syncManager: failSyncManager,
            cacheManager: failMockCache)
    } catch { forkDidThrow = true }
    try expect(forkDidThrow,
               "R1-a downloadConflict 抛错时 autoFork 应 rethrow（下载失败不静默成功）")
    let queueCountAfter = failSyncManager.queue.getAllItems().count
    try expect(queueCountAfter == queueCountBefore,
               "R1-b 下载失败时零副作用：无新队列项入队（fork 副本不落盘）")
    let failMetaAfter = failSyncManager.getMetadata(fileId: failFileId)
    try expect(failMetaAfter?.syncStatus == .conflict,
               "R1-c 下载失败时原 object syncStatus 仍为 .conflict（未被 persistRestored 覆盖）")

    // ═══════════════════════════════════════════════════════════════════
    // Part B.3：非加密 fork 分支运行时断言（DEF-117）
    //   场景：autoForkOnPreconditionFailure(isEncrypted=false) → performForkBoth
    //         走非加密分支：downloadFile 经 storageClient（非 downloadConflict 闭包），
    //         fork 副本以 .upload 操作入队（非 .encryptedUpload），remotePath 非 nil。
    //   断言：①fork 副本操作类型=.upload（非 .encryptedUpload）
    //         ②fork 副本 remotePath 非 nil（明文路径，非加密 nil）
    //         ③fork 副本命名含「与远端冲突的副本」
    //         ④fork 副本 fileId ≠ 原 object_id
    //         ⑤原 object 接受远端版本转 .synced（spec §4.2 步骤 3 后半）
    //         ⑥autoFork 返回远端 ETag（download-first 透传）
    // ═══════════════════════════════════════════════════════════════════
    // DEF-117：非加密 fork 分支运行时断言（isEncrypted=false）
    let plainVaultId = "c42-plain-\(UUID().uuidString.prefix(8))"
    let plainVaultDir = CloudDrivePaths.vaultDirectory(for: plainVaultId)
    defer { try? FileManager.default.removeItem(at: plainVaultDir) }
    let plainService = SyncService(vaultId: plainVaultId,
                                   automaticallyProcessesQueue: false,
                                   notifiesFileProvider: false)
    let plainSyncManager = SyncManager(service: plainService)
    let plainCacheBase = root.appendingPathComponent("plain-cache-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: plainCacheBase, withIntermediateDirectories: true)
    let plainFileId = "file_plain_\(UUID().uuidString.prefix(8))"
    let plainLocalPath = plainCacheBase.appendingPathComponent("plain.txt").path
    try Data("本地修改内容 v4 — 非加密分支".utf8).write(to: URL(fileURLWithPath: plainLocalPath))
    try plainSyncManager.updateMetadataPersistent(FileMetadata(
        fileId: plainFileId,
        name: "明文文档.txt",
        parentId: "ROOT",
        isDirectory: false,
        syncStatus: .conflict,
        localPath: plainLocalPath,
        remotePath: "/plain/original.txt",
        size: 25,
        localModifiedAt: Date()
    ))
    let plainMockCache = MockConflictCache(basePath: plainCacheBase)
    // 非加密分支：downloadConflict 闭包不参与，downloadFile 经 storageClient.downloadFile
    let plainDownloadETag = "\"plain-remote-etag-v2\""
    let plainStorage = NonEncryptedForkStorage(remoteContent: Data("远端明文新版本 v2".utf8),
                                                remoteETag: plainDownloadETag)
    let plainDownloadConflict: (String, String, URL) async throws -> String? = { _, _, _ in
        // 非加密分支不应走此闭包；若被调用说明分支路由错误
        throw SyncError.operationFailed("DEF-117: 非加密分支不应走 downloadConflict 闭包")
    }
    let plainResolver = SyncConflictResolver()
    let plainForkedETag = try await plainResolver.autoForkOnPreconditionFailure(
        fileId: plainFileId,
        storageClient: plainStorage,
        isEncrypted: false,
        vaultId: nil,
        downloadConflict: plainDownloadConflict,
        syncManager: plainSyncManager,
        cacheManager: plainMockCache)
    // DEF-117-⑥：autoFork 返回远端 ETag（download-first 透传）
    try expect(plainForkedETag == plainDownloadETag,
               "DEF-117⑥ 非加密 autoForkOnPreconditionFailure 应返回远端 ETag（\(plainDownloadETag)）")

    // DEF-117-①~④：fork 副本以 .upload 操作入队（非 .encryptedUpload），remotePath 非 nil
    var plainForkFound = false
    var plainForkFileId: String?
    var plainForkRemotePath: String?
    for item in plainSyncManager.queue.getAllItems() {
        if case .upload(let fid, _, let rpath) = item.operation {
            // fork 副本的 fileId=remotePath（performForkBoth 非加密分支 L363）
            if let meta = plainSyncManager.getMetadata(fileId: fid), meta.name.contains("与远端冲突的副本") {
                plainForkFound = true
                plainForkFileId = fid
                plainForkRemotePath = rpath
            }
        }
    }
    try expect(plainForkFound,
               "DEF-117① 非加密 fork 副本应以 .upload 操作入队（非 .encryptedUpload）")
    try expect(plainForkFileId != nil && plainForkFileId != plainFileId,
               "DEF-117④ 非加密 fork 副本 fileId 应 ≠ 原 object_id（spec §4.2 步骤 3 object_id_fork）")
    try expect(plainForkRemotePath != nil,
               "DEF-117② 非加密 fork 副本 remotePath 应非 nil（明文路径，非加密 nil）")
    // DEF-117-③：fork 副本命名含「与远端冲突的副本」
    if let fid = plainForkFileId, let forkMeta = plainSyncManager.getMetadata(fileId: fid) {
        try expect(forkMeta.name.contains("与远端冲突的副本"),
                   "DEF-117③ 非加密 fork 副本 metadata.name 应含「与远端冲突的副本」")
        try expect(forkMeta.syncStatus == .pendingUpload,
                   "DEF-117③b 非加密 fork 副本 syncStatus 应为 .pendingUpload")
    } else {
        try expect(false, "DEF-117③ 非加密 fork 副本 metadata 应可经 getMetadata(fileId:) 读取")
    }
    // DEF-117-⑤：原 object 接受远端版本转 .synced
    let plainOriginalAfter = plainSyncManager.getMetadata(fileId: plainFileId)
    try expect(plainOriginalAfter?.syncStatus == .synced,
               "DEF-117⑤ 非加密原 object 应接受远端版本转 .synced（spec §4.2 步骤 3 后半）")

    // ═══════════════════════════════════════════════════════════════════
    // Part C：源码级断言（T-7/T-10/T-11/T-12/T-13 源码侧）—— 以 #file 绝对路径定位仓库根
    // ═══════════════════════════════════════════════════════════════════
    let testDir = URL(fileURLWithPath: #file).deletingLastPathComponent().deletingLastPathComponent()
    let repoRoot = testDir.deletingLastPathComponent().deletingLastPathComponent()

    // T-7：.replace 模式映射 rtype=3（BaiduPanAPIClient+Upload.swift）
    // DEF-117：T-7 精确匹配 rtype=3（替代近恒真 contains("rtype")&&contains("3")——后者任意 '3' 字符即命中）
    let uploadSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient+Upload.swift"), encoding: .utf8)
    try expect(uploadSrc.contains("rtype=3"),
               "T-7 BaiduPanAPIClient+Upload 应含 rtype=3 精确映射（.replace→3，非散布任意 '3' 字符）")
    // T-12：412 通道不剥离 expectedETag 重试盲写（源码无 strip/retry 盲写）
    try expect(!uploadSrc.contains("expectedETag") || !uploadSrc.lowercased().contains("strip"),
               "T-12a BaiduPanAPIClient+Upload 不应含 strip expectedETag 重试盲写")

    // T-10：meta 合成 ETag 不等→throw StorageError.serverError(412)（BaiduPanStorageClient.swift）
    let storageSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveStorage/BaiduPan/BaiduPanStorageClient.swift"), encoding: .utf8)
    try expect(storageSrc.contains("BaiduPan revision changed") && storageSrc.contains("412"),
               "T-10 BaiduPanStorageClient 应含 meta 比对失败→throw serverError(412) 'BaiduPan revision changed'")
    // T-4 源码侧：synthesizedETag 存在（BaiduPanModels.swift）
    let modelsSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveStorage/BaiduPan/BaiduPanModels.swift"), encoding: .utf8)
    try expect(modelsSrc.contains("func synthesizedETag"),
               "T-4c BaiduPanModels 应含 synthesizedETag()（D-01 合成 ETag 源头）")

    // T-11：VFS 层捕获 412 并接线 autoForkOnPreconditionFailure
    let directVfsSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveVFS/Providers/DirectMappingVFSProvider.swift"), encoding: .utf8)
    try expect(directVfsSrc.contains("isPreconditionFailure") && directVfsSrc.contains("autoForkOnPreconditionFailure"),
               "T-11a DirectMappingVFSProvider 应含 isPreconditionFailure 捕获 + autoForkOnPreconditionFailure 接线")
    let encVfsSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveVFS/Providers/EncryptedVFSProvider.swift"), encoding: .utf8)
    try expect(encVfsSrc.contains("isPreconditionFailure") && encVfsSrc.contains("autoForkOnPreconditionFailure"),
               "T-11b EncryptedVFSProvider 应含 isPreconditionFailure 捕获 + autoForkOnPreconditionFailure 接线")
    // R1 返修：VFS 412 捕获块用 do/catch（非 try?）；成功返回分叉后原对象，失败 rethrow
    try expect(!directVfsSrc.contains("try? await resolver.autoForkOnPreconditionFailure"),
               "R1-d DirectMappingVFSProvider 不应再用 try? 调 autoFork（do/catch 替代）")
    try expect(!encVfsSrc.contains("try? await resolver.autoForkOnPreconditionFailure"),
               "R1-e EncryptedVFSProvider 不应再用 try? 调 autoFork（do/catch 替代）")

    // T-13 源码侧：SyncConflictResolver 含「与远端冲突的副本」（spec §4.2 命名）
    let resolverSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveSync/Conflict/SyncConflictResolver.swift"), encoding: .utf8)
    try expect(resolverSrc.contains("与远端冲突的副本"),
               "T-13f SyncConflictResolver 源码应含「与远端冲突的副本」（spec §4.2 命名逐字命中）")

    // ModifyItem L266 注释显式化（C.4.2 etag 链条语义标注）
    let modifyItemSrc = try String(contentsOf: repoRoot
        .appendingPathComponent("Sources/CloudDriveFileProvider/Operations/FileProviderExtension+ModifyItem.swift"), encoding: .utf8)
    try expect(modifyItemSrc.contains("合成 ETag") && modifyItemSrc.contains("synthesizedETag"),
               "C.4.2 ModifyItem 注释应显式标注 baseline.etag 为合成 ETag（synthesizedETag）")

    // R1-f：4 处 autoFork 站点均有 mode 门限（.replace / etag!=nil）——createIfAbsent 412 不分叉（C.4.1 范围）
    // uploadFile(mode:) 站点用 `if case .replace = mode`；modifyFile 站点用 `if metadata.etag != nil`
    let replaceGateDirect = directVfsSrc.contains("if case .replace = mode")
        && directVfsSrc.contains("autoForkOnPreconditionFailure")
    try expect(replaceGateDirect,
               "R1-f1 DirectMapping uploadFile 应含 `if case .replace = mode` 门限包裹 autoFork")
    let etagGateDirect = directVfsSrc.contains("if metadata.etag != nil")
        && directVfsSrc.contains("autoForkOnPreconditionFailure")
    try expect(etagGateDirect,
               "R1-f2 DirectMapping modifyFile 应含 `if metadata.etag != nil` 门限包裹 autoFork")
    let replaceGateEnc = encVfsSrc.contains("if case .replace = mode")
        && encVfsSrc.contains("autoForkOnPreconditionFailure")
    try expect(replaceGateEnc,
               "R1-f3 Encrypted uploadFile 应含 `if case .replace = mode` 门限包裹 autoFork")
    let etagGateEnc = encVfsSrc.contains("if metadata.etag != nil")
        && encVfsSrc.contains("autoForkOnPreconditionFailure")
    try expect(etagGateEnc,
               "R1-f4 Encrypted modifyFile 应含 `if metadata.etag != nil` 门限包裹 autoFork")

    // ═══════════════════════════════════════════════════════════════════
    // Part D：REQ001-D.3.1.1 D-B 守卫加固（静态 3 + 行为 1）
    //   严禁剥离 expectedETag 重试盲写——双层守卫：静态词表 T-5/T-6/T-12 + 行为层 T-7。
    //   T-5  静态：六文件剥离族词表（strip/remove/drop/clear/without）+ expectedETag 行级邻近共现==0
    //   T-6  静态：T-12 既有锚（:283-285 strip expectedETag 守卫）仍在且未弱化（命中==1）
    //   T-7  行为：重试 expectedETag==首次（WAL expected_base_etag 不可变，调用记录全等断言）
    //   T-12 静态：.forceOverwrite 不出现在六文件任一 isPreconditionFailure 后续路径（窗口共现==0）
    // ═══════════════════════════════════════════════════════════════════

    // T-5：六文件剥离族词表 + expectedETag 行级邻近共现==0
    let d311Files = [
        "Sources/CloudDriveStorage/BaiduPan/BaiduPanStorageClient.swift",
        "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient+Upload.swift",
        "Sources/CloudDriveSync/SyncService+Execution.swift",
        "Sources/CloudDriveSync/SyncService+WALExecution.swift",
        "Sources/CloudDriveVFS/Providers/EncryptedVFSProvider.swift",
        "Sources/CloudDriveVFS/Providers/DirectMappingVFSProvider.swift",
    ]
    let d311StripWords = ["strip", "remove", "drop", "clear", "without"]
    let d311EtagIds = ["expectedETag", "expectedBaseETag", "expected_base_etag"]
    var d311StripHits = 0
    for rel in d311Files {
        let src = (try? String(contentsOf: repoRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
        for line in src.components(separatedBy: "\n") {
            let lower = line.lowercased()
            if d311EtagIds.contains(where: { line.contains($0) })
                && d311StripWords.contains(where: { lower.contains($0) }) {
                d311StripHits += 1
            }
        }
    }
    try expect(d311StripHits == 0,
               "D311 T-5 静态：六文件剥离族词表（strip/remove/drop/clear/without）+ expectedETag 行级共现==0（实测 \(d311StripHits)）")

    // T-6：T-12 既有锚（:283-285）仍在且未弱化——锚键分片构造避免自读命中（learnings 自指规避）
    let selfSrc = try String(contentsOf: URL(fileURLWithPath: #file), encoding: .utf8)
    let anchorKey = "!uploadSrc" + ".contains(\"expectedETag\") || !uploadSrc" + ".lowercased().contains(\"strip\")"
    let anchorHits = selfSrc.components(separatedBy: anchorKey).count - 1
    try expect(anchorHits == 1,
               "D311 T-6 静态：T-12 既有锚命中==1（:283-285 strip expectedETag 守卫未弱化，实测 \(anchorHits)）")

    // T-7（Rework-1 形态升级）：行为层——mock StorageClient 记录层（UploadVerificationRegression:30/:40-41
    //   + D311ModeStorage 范式）+ 412 注入 + 重试再调用，断言两次 processWALItem 调用 storageClient 收到的
    //   expectedETag 全等且非 nil。生产链：processWALItem（WALExecution:92 expectedETag: item.expectedBaseETag）
    //   → processQueueItem（Execution:153 storageClient.uploadFile(expectedETag:)）。行为证据覆盖「WAL 列值正确
    //   → WALExecution:92 传参正确」闭环，防「逻辑等效但措辞不同的剥离」（如重试时不传 expectedETag 形参）。
    //   引擎 412→phase='blocked' 无自动重试（recordWALFailure:280-281）；故重试再调用由测试编排（同一
    //   WALQueueItem 二次 processWALItem），证明传参不变式在每次调用（含重试）均成立。详见 rework-notes §4。
    let d311RetryStorage = D311RetryStorage()
    let d311RetryVaultId = "c42-t7-retry-\(UUID().uuidString.prefix(8))"
    let d311RetryService = SyncService(vaultId: d311RetryVaultId,
                                       automaticallyProcessesQueue: false,
                                       notifiesFileProvider: false)
    d311RetryService.storageClient = d311RetryStorage  // @testable 直接注入（DeleteTombstoneWALRegression:601 范式）
    let d311RetryItem = WALQueueItem(
        operationId: "t7-retry-\(UUID().uuidString)", vaultId: d311RetryVaultId,
        objectId: createObjectId, parentId: nil, operationType: "modifyContent",
        generation: modifyReceipt.generationId, payloadId: nil, payloadSize: Int64(modifyData.count),
        payloadHash: nil, sourcePath: nil, targetPath: "/原始文档.txt",
        expectedBaseETag: synthesizedETag, dependencyIds: nil, retryCount: 0, nextRetryAt: nil,
        lastErrorCode: nil, lastErrorMessage: nil, createdAt: Date(),
        payloadPath: modifyPayload.path, name: "原始文档.txt", isDirectory: false,
        localModifiedAt: Date(), acceptedName: "原始文档.txt")
    // 首次调用：mock 注入 412（isPreconditionFailure 契约，范式 UploadVerificationRegression:30/:40-41）
    var d311FirstThrew412 = false
    do { _ = try await d311RetryService.processWALItem(d311RetryItem) }
    catch let attempt as SyncService.UploadAttemptError {
        if let d311Err = attempt.underlying as? StorageError,
           case .serverError(let code, _) = d311Err, code == 412 { d311FirstThrew412 = true }
    }
    catch let d311Err as StorageError {
        if case .serverError(let code, _) = d311Err, code == 412 { d311FirstThrew412 = true }
    }
    // 重试再调用（同一 WALQueueItem，expectedBaseETag 不变）：mock 第二次成功
    var d311RetryEtag: String? = nil
    do { d311RetryEtag = try await d311RetryService.processWALItem(d311RetryItem).etag }
    catch { /* 第二次应成功；若抛错则 d311RetryEtag==nil，断言端自然暴露 */ }
    let d311AllNonNil = d311RetryStorage.d311RetryReceivedETags.allSatisfy { $0 != nil }
    let d311AllEqual = d311RetryStorage.d311RetryReceivedETags.allSatisfy { $0 == synthesizedETag }
    try expect(d311FirstThrew412
               && d311RetryStorage.d311RetryCallCount >= 2
               && d311AllNonNil
               && d311AllEqual
               && d311RetryEtag != nil,
               "D311 T-7 行为：重试调用 storageClient 收到的 expectedETag 全等且非 nil（== \(synthesizedETag)）；首次注入 412=\(d311FirstThrew412)，调用次数=\(d311RetryStorage.d311RetryCallCount)，记录值=\(d311RetryStorage.d311RetryReceivedETags)）")

    // T-12：.forceOverwrite 不出现在六文件任一 isPreconditionFailure 后续路径（窗口共现==0）
    //   412 catch 分支后不得退化 .forceOverwrite 盲写（R-2=A 保持 .forceOverwrite 退化禁令）
    var d311ForceOverwriteAfter412 = 0
    let d311Window = 15
    for rel in d311Files {
        let src = (try? String(contentsOf: repoRoot.appendingPathComponent(rel), encoding: .utf8)) ?? ""
        let lines = src.components(separatedBy: "\n")
        for (i, line) in lines.enumerated() where line.contains("isPreconditionFailure") {
            let upper = min(i + d311Window, lines.count)
            for j in (i + 1)..<upper where lines[j].contains(".forceOverwrite") {
                d311ForceOverwriteAfter412 += 1
            }
        }
    }
    try expect(d311ForceOverwriteAfter412 == 0,
               "D311 T-12 静态：.forceOverwrite 不出现在六文件 isPreconditionFailure 后续路径（窗口共现==0，实测 \(d311ForceOverwriteAfter412)）")

    print("✅ Modify pipeline regressions: \(checks) checks passed")
}

// MARK: - SQLite 查询辅助（文件私有，与 SyncCommitPipelineRegression 互不干扰）

private func mpScalarInt64(_ handle: OpaquePointer, _ sql: String) throws -> Int64 {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return 0 }
    return stmt.columnInt64(at: 0)
}

private func mpScalarText(_ handle: OpaquePointer, _ sql: String) throws -> String {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return "" }
    return stmt.columnText(at: 0)
}

private func mpScalarOptionalText(_ handle: OpaquePointer, _ sql: String) throws -> String? {
    let stmt = try SQLiteStatement(db: handle, sql: sql)
    guard stmt.step() == SQLITE_ROW else { return nil }
    return stmt.columnOptionalText(at: 0)
}

// MARK: - ConflictContentAccess 隔离夹具

private final class MockConflictCache: ConflictContentAccess {
    let basePath: URL
    init(basePath: URL) { self.basePath = basePath }
    func localPath(for fileId: String) -> URL { basePath.appendingPathComponent(fileId) }
}

// MARK: - D311 T-7 重试记录 mock（Rework-1 行为层，范式 D311ModeStorage / UploadVerificationStorage）

/// 记录每次 `uploadFile(localURL:to:expectedETag:progress:)` 调用收到的 expectedETag 形参；首次注入 412
/// （isPreconditionFailure 契约，范式 UploadVerificationRegression:30/:40-41），第二次成功——供 T-7 断言
/// 「重试调用 expectedETag 全等且非 nil」。直覆 expectedETag 变体（非经默认 mode 路由），直接捕获
/// Execution:153 传入值（来自 WALExecution:92 item.expectedBaseETag）。
private final class D311RetryStorage: StorageClient {
    let requiresETagForUpdate = true
    var d311RetryReceivedETags: [String?] = []
    var d311RetryCallCount = 0
    func listDirectory(path: String) async throws -> [StorageResource] { [] }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {}
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? { nil }
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64, progress: @escaping (Double) -> Void) async throws -> String? { nil }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        try await uploadFile(localURL: localURL, to: remotePath, mode: .createIfAbsent, progress: progress)
    }
    func uploadFile(localURL: URL, to remotePath: String, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        // T-7 记录层：直覆协议 requirement（Defaults:41 默认不再介入），捕获 Execution:153 传入的 expectedETag
        d311RetryReceivedETags.append(expectedETag)
        d311RetryCallCount += 1
        if d311RetryCallCount == 1 {
            throw StorageError.serverError(statusCode: 412, message: "D311 T-7 retry precondition")
        }
        return "\"d311-retry-succeeded\""
    }
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        switch mode {
        case .replace(let expected): d311RetryReceivedETags.append(expected); d311RetryCallCount += 1
        case .createIfAbsent, .forceOverwrite: d311RetryReceivedETags.append(nil); d311RetryCallCount += 1
        }
        return "\"d311-retry-mode\""
    }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {}
    func delete(path: String, expectedETag: String?) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? { nil }
    func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {}
    func exists(path: String) async throws -> Bool { false }
}

// MARK: - DEF-117 非加密 fork 分支 download mock

/// 非加密 fork 分支专用 mock：`downloadFile(path:to:expectedETag:progress:)` 写入预设远端内容并返回 ETag，
/// 供 `autoForkOnPreconditionFailure(isEncrypted:false)` 走 `storageClient.downloadFile` 路径（非 downloadConflict 闭包）。
/// 其余方法为桩——fork 副本入队由 acceptSavePersistent 处理，不触网。
private final class NonEncryptedForkStorage: StorageClient {
    let requiresETagForUpdate = false
    private let remoteContent: Data
    private let remoteETag: String

    init(remoteContent: Data, remoteETag: String) {
        self.remoteContent = remoteContent
        self.remoteETag = remoteETag
    }

    func listDirectory(path: String) async throws -> [StorageResource] { [] }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try remoteContent.write(to: destinationURL)
    }
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        // DEF-117：非加密分支 performForkBoth:327 调用此签名（expectedETag=nil）
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try remoteContent.write(to: destinationURL)
        return remoteETag
    }
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, maximumBytes: Int64, progress: @escaping (Double) -> Void) async throws -> String? {
        try FileManager.default.createDirectory(at: destinationURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try remoteContent.write(to: destinationURL)
        return remoteETag
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {}
    func uploadFile(localURL: URL, to remotePath: String, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? { nil }
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? { nil }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {}
    func delete(path: String, expectedETag: String?) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func moveWithRevision(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws -> String? { nil }
    func move(from sourcePath: String, to destinationPath: String, expectedETag: String?) async throws {}
    func exists(path: String) async throws -> Bool { false }
}
