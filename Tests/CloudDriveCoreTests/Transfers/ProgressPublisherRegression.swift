//
//  ProgressPublisherRegression.swift
//  CloudDriveTestsRunner
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  原生进度发布器与文件夹层级进度聚合器 (iCloud 体验) 回归测试
//

import Foundation
import CloudDriveCore
import CloudDriveContracts
import CloudDriveSystem
import CloudDriveSync
import CloudDriveSupport
import CloudDriveStorage

func runProgressPublisherRegressionTests() async throws {
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🧪 Running Finder Progress & Folder Roll-Up Regressions")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    
    var passed = 0
    var failed = 0
    
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ PASS: \(name)")
            passed += 1
        } else {
            print("  ❌ FAIL: \(name)")
            failed += 1
        }
    }
    
    // ----------------------------------------------------
    // 1. DirectMapping & Encrypted 相对路径解析测试
    // ----------------------------------------------------
    print("\n--- 1. Testing Relative Path Resolution ---")
    do {
        // Direct mapping
        let syncService = SyncService(vaultId: "test-direct-vault")
        let rootPath = syncService.resolveRelativePath(fileId: "f0", name: "photo.jpg", parentId: "ROOT")
        assert(rootPath == "photo.jpg", "Root directory file resolves to filename only")
        
        let subPath = syncService.resolveRelativePath(fileId: "f1", name: "doc.pdf", parentId: "/Documents/Work")
        assert(subPath == "Documents/Work/doc.pdf", "Direct mapping nested parentId resolves to 'Documents/Work/doc.pdf'")
        
        let remotePathResolved = syncService.resolveRelativePath(fileId: "f2", name: "archive.zip", remotePath: "/Backup/2026/archive.zip")
        assert(remotePathResolved == "Backup/2026/archive.zip", "Remote path strips leading slash and resolves full relative path")
        
        // Encrypted VFS walking
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("progress_vfs_test_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        
        let vfs = VirtualFileSystem()
        vfs.configureStorage(client: LocalStorageClient())
        _ = try await vfs.initializeVault(name: "EncProgressVault", password: "Password123!", storagePath: tempDir.path)
        
        // Setup hierarchy in database: ROOT -> dirA (Photos) -> dirB (2026) -> file (summer.jpg)
        try vfs.database.directoryRepo.insertDirectory(id: "dirA", name: "Photos", parentId: "ROOT", encryptedId: "encA", remotePath: "/encA")
        try vfs.database.directoryRepo.insertDirectory(id: "dirB", name: "2026", parentId: "dirA", encryptedId: "encB", remotePath: "/encB")
        
        let resolvedEncPath = vfs.resolveRelativePath(name: "summer.jpg", parentId: "dirB")
        assert(resolvedEncPath == "Photos/2026/summer.jpg", "Encrypted VFS recursively walks database to produce 'Photos/2026/summer.jpg'")
        
        let rootEncPath = vfs.resolveRelativePath(name: "root.txt", parentId: "ROOT")
        assert(rootEncPath == "root.txt", "Encrypted VFS root file produces 'root.txt'")
    }
    
    // ----------------------------------------------------
    // 2. FolderProgressAggregator 祖先目录层级聚合测试
    // ----------------------------------------------------
    print("\n--- 2. Testing FolderProgressAggregator Hierarchical Roll-Up ---")
    do {
        let aggregator = FolderProgressAggregator.shared
        aggregator.reset()
        
        let mockMountRoot = URL(fileURLWithPath: "/tmp/MockCloudStorage/CloudDrive-Vault")
        let folderA = mockMountRoot.appendingPathComponent("FolderA")
        let folderB = folderA.appendingPathComponent("FolderB")
        let file1URL = folderB.appendingPathComponent("file1.dat")
        let file2URL = folderB.appendingPathComponent("file2.dat")
        let file3URL = folderA.appendingPathComponent("file3.dat")
        
        // File 1 starts (1000 bytes)
        aggregator.fileDidStart(
            fileId: "f1",
            fileURL: file1URL,
            mountRootURL: mockMountRoot,
            totalBytes: 1000,
            kind: .uploading
        )
        
        let activePathsAfterF1 = aggregator.getActiveFolderPaths()
        assert(activePathsAfterF1.contains(folderA.standardizedFileURL.path.precomposedStringWithCanonicalMapping), "FolderA is activated on nested file start")
        assert(activePathsAfterF1.contains(folderB.standardizedFileURL.path.precomposedStringWithCanonicalMapping), "FolderB is activated on nested file start")
        assert(!activePathsAfterF1.contains(mockMountRoot.standardizedFileURL.path.precomposedStringWithCanonicalMapping), "Mount root itself is excluded from folder roll-up (handled by sidebar)")
        
        if let progB = aggregator.getFolderProgress(for: folderB.path) {
            assert(progB.totalBytes == 1000 && progB.completedBytes == 0, "FolderB initial progress is 0/1000")
        } else {
            assert(false, "FolderB progress exists")
        }
        
        // File 2 starts (2000 bytes) in FolderB
        aggregator.fileDidStart(
            fileId: "f2",
            fileURL: file2URL,
            mountRootURL: mockMountRoot,
            totalBytes: 2000,
            kind: .uploading
        )
        
        if let progB = aggregator.getFolderProgress(for: folderB.path) {
            assert(progB.totalBytes == 3000 && progB.completedBytes == 0, "FolderB aggregates total across File1 and File2 (3000 bytes)")
        }
        
        // File 3 starts (5000 bytes) in FolderA directly
        aggregator.fileDidStart(
            fileId: "f3",
            fileURL: file3URL,
            mountRootURL: mockMountRoot,
            totalBytes: 5000,
            kind: .uploading
        )
        
        if let progA = aggregator.getFolderProgress(for: folderA.path) {
            assert(progA.totalBytes == 8000, "FolderA aggregates all children (1000 + 2000 + 5000 = 8000 bytes)")
        }
        
        // Update progress on File 1 (500 bytes)
        aggregator.fileDidUpdate(fileId: "f1", completedBytes: 500)
        if let progB = aggregator.getFolderProgress(for: folderB.path) {
            assert(progB.completedBytes == 500, "FolderB completedBytes advances to 500")
        }
        if let progA = aggregator.getFolderProgress(for: folderA.path) {
            assert(progA.completedBytes == 500, "FolderA completedBytes advances to 500")
        }
        
        // Update progress on File 2 (2000 bytes completed)
        aggregator.fileDidUpdate(fileId: "f2", completedBytes: 2000)
        if let progB = aggregator.getFolderProgress(for: folderB.path) {
            assert(progB.completedBytes == 2499, "Unconfirmed child stays one unit below completion")
        }
        
        // Finish File 1 (1000 bytes)
        aggregator.fileDidFinish(fileId: "f1")
        if let progB = aggregator.getFolderProgress(for: folderB.path) {
            assert(progB.completedBytes >= 2499, "FolderB progress is monotonic after File 1 finishes")
        }
        
        // Finish File 2
        aggregator.fileDidFinish(fileId: "f2")
        // FolderB now has zero active items, but enters debounce window
        if let progB = aggregator.getFolderProgress(for: folderB.path) {
            assert(progB.completedBytes == progB.totalBytes, "FolderB reaches 100% on completion before debounce unpublish")
        }
        
        // Finish File 3
        aggregator.fileDidFinish(fileId: "f3")
        
        // Wait for debounce unpublish (300ms + buffer)
        try await Task.sleep(nanoseconds: 450_000_000)
        
        let remainingPaths = aggregator.getActiveFolderPaths()
        assert(remainingPaths.isEmpty, "All ancestor folders safely unpublished after debounce window (no orphaned progress)")
    }
    
    // ----------------------------------------------------
    // 3. FileProgressPublisher 端到端发布与联动测试
    // ----------------------------------------------------
    print("\n--- 3. Testing FileProgressPublisher End-to-End Pipeline ---")
    do {
        let publisher = FileProgressPublisher.shared
        let aggregator = FolderProgressAggregator.shared
        aggregator.reset()
        
        let mockRoot = URL(fileURLWithPath: "/tmp/MockCloudStorage/CloudDrive-E2E")
        let subURL = mockRoot.appendingPathComponent("Reports/Q3")
        let fileURL = subURL.appendingPathComponent("financial.xlsx")
        
        // Start progress
        publisher.startProgress(
            fileId: "report-q3",
            fileName: "financial.xlsx",
            relativePath: "Reports/Q3/financial.xlsx",
            vaultId: "e2e-vault",
            userVisibleURL: fileURL,
            totalBytes: 50_000,
            kind: .uploading
        )
        
        let activeTransfers = publisher.getActiveTransfers()
        assert(activeTransfers.contains(where: { $0.id == "report-q3" }), "ActiveTransferInfo tracked in FileProgressPublisher")
        
        let folderPaths = aggregator.getActiveFolderPaths()
        assert(folderPaths.contains(subURL.standardizedFileURL.path.precomposedStringWithCanonicalMapping), "Subfolder Reports/Q3 has active NSProgress")
        assert(folderPaths.contains(subURL.deletingLastPathComponent().standardizedFileURL.path.precomposedStringWithCanonicalMapping), "Parent folder Reports has active NSProgress")
        
        // Update progress
        publisher.updateProgress(fileId: "report-q3", completedBytes: 25_000)
        if let updatedInfo = publisher.getActiveTransfers().first(where: { $0.id == "report-q3" }) {
            assert(updatedInfo.completedBytes == 25_000, "Active transfer completedBytes updated to 25000")
            assert(updatedInfo.progressFraction == 0.5, "Active transfer fraction is exactly 0.5")
        }
        
        // Finish progress
        publisher.finishProgress(fileId: "report-q3")
        assert(!publisher.getActiveTransfers().contains(where: { $0.id == "report-q3" }), "Active transfer removed after finishProgress")
        
        let failed = publisher.startProgress(fileId: "failed-upload", fileName: "financial.xlsx",
                                             userVisibleURL: fileURL, totalBytes: 100, kind: .uploading)
        publisher.updateProgress(fileId: "failed-upload", completedBytes: 25)
        publisher.finishProgress(fileId: "failed-upload", succeeded: false)
        assert(failed.completedUnitCount == 25, "Failed upload must not jump to 100%")
        assert(!publisher.getActiveTransfers().contains { $0.id == "failed-upload" }, "Failed upload removed")

        // Verify aggregator unpublishes after debounce
        try await Task.sleep(nanoseconds: 450_000_000)
        assert(aggregator.getActiveFolderPaths().isEmpty, "Aggregator cleaned up all folders after transfer completed")

        // Verify partial failure does not report fake 100% completion when remaining sibling finishes
        aggregator.reset()
        let batchRoot = URL(fileURLWithPath: "/tmp/MockCloudStorage/CloudDrive-PartialFail")
        let batchDir = batchRoot.appendingPathComponent("Batch")
        aggregator.fileDidStart(fileId: "pf-a", fileURL: batchDir.appendingPathComponent("a.bin"), mountRootURL: batchRoot, totalBytes: 500, kind: .uploading)
        aggregator.fileDidStart(fileId: "pf-b", fileURL: batchDir.appendingPathComponent("b.bin"), mountRootURL: batchRoot, totalBytes: 500, kind: .uploading)
        aggregator.fileDidUpdate(fileId: "pf-a", completedBytes: 400, speedBytesPerSec: 100)
        aggregator.fileDidFinish(fileId: "pf-a", succeeded: false)
        assert(!aggregator.getActiveFolderPaths().isEmpty, "Sibling transfer keeps folder progress active after one fails")
        aggregator.fileDidFinish(fileId: "pf-b", succeeded: true)
        assert(aggregator.getActiveFolderPaths().isEmpty, "Folder progress unpublishes immediately without fake 100% when any sibling failed")

        // Verify concurrent LiveTransfer attempts for the same fileId remain isolated and preserve fileId
        let t1 = LiveTransfer(fileId: "shared-doc", fileName: "doc.pdf", vaultId: "v-test", totalBytes: 100, kind: .downloading)
        let t2 = LiveTransfer(fileId: "shared-doc", fileName: "doc.pdf", vaultId: "v-test", totalBytes: 100, kind: .downloading)
        let activeShared = publisher.getActiveTransfers().filter { $0.fileId == "shared-doc" }
        assert(activeShared.count == 2 && activeShared[0].id != activeShared[1].id, "Concurrent LiveTransfer attempts have distinct ids and share fileId")
        t1.finish(succeeded: false)
        let remainingShared = publisher.getActiveTransfers().filter { $0.fileId == "shared-doc" }
        assert(remainingShared.count == 1, "Finishing one LiveTransfer must not terminate concurrent attempt on same fileId")
        t2.finish(succeeded: true)
        assert(publisher.getActiveTransfers().filter { $0.fileId == "shared-doc" }.isEmpty, "All concurrent LiveTransfer attempts cleaned up")
    }
    
    // Native URL resolution is asynchronous; bind only a live attempt, and
    // preserve independent upload/download folder progress for the same folder.
    do {
        let publisher = FileProgressPublisher.shared
        let aggregator = FolderProgressAggregator.shared
        aggregator.reset()
        let root = URL(fileURLWithPath: "/tmp/MockCloudStorage/ProgressLate")
        let folder = root.appendingPathComponent("folder")
        let file = folder.appendingPathComponent("file.bin")
        let sibling = URL(fileURLWithPath: "/tmp/MockCloudStorage/ProgressLateSibling/folder/file.bin")
        publisher.startProgress(fileId: "late-upload", fileName: "file.bin", totalBytes: 1000, kind: .uploading, publishNative: false)
        publisher.updateProgress(fileId: "late-upload", completedBytes: 300)
        assert(aggregator.getActiveFolderPaths().isEmpty, "Unknown native URL publishes no guessed folder progress")
        assert(!publisher.bindNativeProgress(fileId: "late-upload", fileURL: sibling, mountRootURL: root, publishFile: true), "Sibling domain URL rejected")
        assert(publisher.bindNativeProgress(fileId: "late-upload", fileURL: file, mountRootURL: root, publishFile: true), "Live upload binds exact verified URL")
        assert(aggregator.getFolderProgress(for: folder.path, kind: .uploading)?.completedBytes == 300, "Late URL binding restores existing byte progress")
        publisher.startProgress(fileId: "late-download", fileName: "b.bin", totalBytes: 2000, kind: .downloading, publishNative: false)
        assert(publisher.bindNativeProgress(fileId: "late-download", fileURL: folder.appendingPathComponent("b.bin"), mountRootURL: root, publishFile: false), "Download binds only ancestor progress")
        publisher.updateProgress(fileId: "late-download", completedBytes: 900)
        assert(aggregator.getFolderProgress(for: folder.path, kind: .downloading)?.totalBytes == 2000, "Download direction independent")
        assert(aggregator.getFolderProgress(for: folder.path, kind: .uploading)?.totalBytes == 1000, "Upload direction independent")
        publisher.finishProgress(fileId: "late-upload")
        assert(!publisher.bindNativeProgress(fileId: "late-upload", fileURL: file, mountRootURL: root, publishFile: true), "Late callback cannot resurrect completed attempt")
        publisher.finishProgress(fileId: "late-download", succeeded: false)
        try await Task.sleep(nanoseconds: 450_000_000)
        assert(aggregator.getActiveFolderPaths().isEmpty, "Both directional aggregates cleanly retire")
    }

    // ----------------------------------------------------
    // 4. Unicode 多语言与特殊符号路径规范化验证
    // ----------------------------------------------------
    print("\n--- 4. Testing Unicode & CJK Path Normalization ---")
    do {
        let aggregator = FolderProgressAggregator.shared
        aggregator.reset()
        
        let mockRoot = URL(fileURLWithPath: "/tmp/MockCloudStorage/CloudDrive-Unicode")
        let cjkFolder = mockRoot.appendingPathComponent("财务报表 (2026年)")
        let cjkSubFolder = cjkFolder.appendingPathComponent("第三季度·核心数据")
        let cjkFileURL = cjkSubFolder.appendingPathComponent("收入明细_ü_é.xlsx")
        
        aggregator.fileDidStart(
            fileId: "cjk-file-1",
            fileURL: cjkFileURL,
            mountRootURL: mockRoot,
            totalBytes: 88_888,
            kind: .uploading
        )
        
        let active = aggregator.getActiveFolderPaths()
        let canonicalSub = cjkSubFolder.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        let canonicalParent = cjkFolder.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        
        assert(active.contains(canonicalSub), "CJK and accented subfolder correctly activated")
        assert(active.contains(canonicalParent), "CJK parent folder correctly activated")
        
        aggregator.fileDidFinish(fileId: "cjk-file-1")
        try await Task.sleep(nanoseconds: 450_000_000)
        assert(aggregator.getActiveFolderPaths().isEmpty, "CJK folders cleanly unpublished after transfer")
    }
    
    // ----------------------------------------------------
    // 5. 幂等性防护与重复启动检测 (Idempotent Retry Safety)
    // ----------------------------------------------------
    print("\n--- 5. Testing Idempotent fileDidStart Retry Safety ---")
    do {
        let aggregator = FolderProgressAggregator.shared
        aggregator.reset()
        
        let mockRoot = URL(fileURLWithPath: "/tmp/MockCloudStorage/CloudDrive-Retry")
        let folder = mockRoot.appendingPathComponent("AutoRetry")
        let fileURL = folder.appendingPathComponent("data.bin")
        
        // First start (1000 bytes)
        aggregator.fileDidStart(fileId: "retry-1", fileURL: fileURL, mountRootURL: mockRoot, totalBytes: 1000, kind: .uploading)
        if let prog = aggregator.getFolderProgress(for: folder.path) {
            assert(prog.totalBytes == 1000, "Initial retry test total is 1000")
        }
        
        // Simulated network failure & immediate retry without finishing (e.g. queue re-attempt with adjusted size 1500)
        aggregator.fileDidStart(fileId: "retry-1", fileURL: fileURL, mountRootURL: mockRoot, totalBytes: 1500, kind: .uploading)
        if let prog = aggregator.getFolderProgress(for: folder.path) {
            assert(prog.totalBytes == 1500, "Idempotent restart replaces old total without double-counting (1500, not 2500)")
        }
        
        aggregator.fileDidFinish(fileId: "retry-1")
        try await Task.sleep(nanoseconds: 450_000_000)
        assert(aggregator.getActiveFolderPaths().isEmpty, "Cleaned up retry folders completely")
    }
    
    // ----------------------------------------------------
    // 6. 生命周期管理与指定 Vault 批量强制清理验证
    // ----------------------------------------------------
    print("\n--- 6. Testing Vault-Scoped Lifecycle Cancellation ---")
    do {
        let publisher = FileProgressPublisher.shared
        let aggregator = FolderProgressAggregator.shared
        aggregator.reset()
        
        let rootA = URL(fileURLWithPath: "/tmp/MockCloudStorage/CloudDrive-VaultA")
        let rootB = URL(fileURLWithPath: "/tmp/MockCloudStorage/CloudDrive-VaultB")
        
        let fileA = rootA.appendingPathComponent("FolderA/itemA.txt")
        let fileB = rootB.appendingPathComponent("FolderB/itemB.txt")
        
        publisher.startProgress(fileId: "vA-1", fileName: "itemA.txt", relativePath: "FolderA/itemA.txt", vaultId: "vault-A", userVisibleURL: fileA, totalBytes: 2000, kind: .uploading)
        publisher.startProgress(fileId: "vB-1", fileName: "itemB.txt", relativePath: "FolderB/itemB.txt", vaultId: "vault-B", userVisibleURL: fileB, totalBytes: 3000, kind: .uploading)
        
        assert(publisher.getActiveTransfers().count == 2, "Two concurrent transfers across VaultA and VaultB")
        
        // Cancel Vault A (simulating vault lock or domain unmount of Vault A)
        publisher.cancelTransfers(for: "vault-A")
        aggregator.unpublishAll(under: rootA)
        
        let remainingTransfers = publisher.getActiveTransfers()
        assert(remainingTransfers.count == 1 && remainingTransfers.first?.id == "vB-1", "VaultA transfers cancelled, VaultB retained")
        
        // Clean up remaining
        publisher.cancelTransfers()
        aggregator.reset()
        assert(publisher.getActiveTransfers().isEmpty, "All transfers completely purged")
    }
    
    // ----------------------------------------------------
    // 7. 0 字节空文件极端边界防护测试
    // ----------------------------------------------------
    print("\n--- 7. Testing 0-Byte Empty File Handling ---")
    do {
        let publisher = FileProgressPublisher.shared
        let aggregator = FolderProgressAggregator.shared
        aggregator.reset()
        
        let root = URL(fileURLWithPath: "/tmp/MockCloudStorage/CloudDrive-ZeroByte")
        let fileURL = root.appendingPathComponent("EmptyFolder/empty.txt")
        
        let prog = publisher.startProgress(fileId: "zero-file", fileName: "empty.txt", relativePath: "EmptyFolder/empty.txt", vaultId: "zb-vault", userVisibleURL: fileURL, totalBytes: 0, kind: .uploading)
        assert(prog.totalUnitCount == 100, "0-byte file defaults to 100 base units safely")
        
        publisher.updateProgress(fileId: "zero-file", completedBytes: 0)
        assert(prog.completedUnitCount == 0, "0-byte file completed unit is 0 initially")
        
        publisher.finishProgress(fileId: "zero-file")
        try await Task.sleep(nanoseconds: 450_000_000)
        assert(aggregator.getActiveFolderPaths().isEmpty, "0-byte file finished and cleaned up without exceptions")
    }
    
    // ----------------------------------------------------
    // 8. 前缀兄弟挂载根边界对抗测试 (Prefix-Sibling Mount Root Boundary, DEF-057)
    //    复现条件：rootShort="/tmp/MockCloudStorage/CD-Vault" 与 rootSibling="/tmp/MockCloudStorage/CD-VaultB"
    //    满足 "CD-VaultB".hasPrefix("CD-Vault") == true（兄弟前缀碰撞）。
    //    夹具键空间隔离（learnings #60）：§8 mock 根不与 §1-§7 CloudDrive-* 复用；起手 reset() 清单例残留。
    // ----------------------------------------------------
    print("\n--- 8. Testing Prefix-Sibling Mount Root Boundary (DEF-057) ---")
    do {
        let aggregator = FolderProgressAggregator.shared
        aggregator.reset()
        
        // 构造前缀兄弟挂载根：rootShort 是 rootSibling 的字面前缀
        let rootShort = URL(fileURLWithPath: "/tmp/MockCloudStorage/CD-Vault")
        let rootSibling = URL(fileURLWithPath: "/tmp/MockCloudStorage/CD-VaultB")
        // 复现条件自验：兄弟路径字面前缀命中
        let siblingCanonical = rootSibling.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        let shortPrefix = rootShort.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        assert(siblingCanonical.hasPrefix(shortPrefix), "Prefix-sibling reproduction precondition: CD-VaultB hasPrefix CD-Vault == true")
        
        let folderA = rootShort.appendingPathComponent("Folder")
        let folderB = rootSibling.appendingPathComponent("Folder")
        let fileA = folderA.appendingPathComponent("fileA.dat")
        let fileB = folderB.appendingPathComponent("fileB.dat")
        let canonicalFolderA = folderA.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        let canonicalFolderB = folderB.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        let canonicalRootShort = rootShort.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        let canonicalRootSibling = rootSibling.standardizedFileURL.path.precomposedStringWithCanonicalMapping
        
        // T-2: 两前缀兄弟 vault 同时 fileDidStart（各自正确 mountRoot），活跃路径互不含对方
        aggregator.fileDidStart(
            fileId: "sib-A",
            fileURL: fileA,
            mountRootURL: rootShort,
            totalBytes: 1000,
            kind: .uploading
        )
        // A 域单独断言：A 的祖先仅含 rootShort/Folder，不含兄弟根 rootSibling，不含 rootShort 自身（mount 根排除）
        let activeAfterA = aggregator.getActiveFolderPaths()
        assert(activeAfterA.contains(canonicalFolderA), "T-2: A domain activated rootShort/Folder")
        assert(!activeAfterA.contains(canonicalRootSibling), "T-2: A domain did NOT pull in sibling root rootSibling as ancestor (prefix boundary holds)")
        assert(!activeAfterA.contains(canonicalRootShort), "T-2: A domain did NOT activate mount root rootShort itself (excluded by fileDidStart)")
        
        aggregator.fileDidStart(
            fileId: "sib-B",
            fileURL: fileB,
            mountRootURL: rootSibling,
            totalBytes: 2000,
            kind: .uploading
        )
        let activeAfterB = aggregator.getActiveFolderPaths()
        assert(activeAfterB.contains(canonicalFolderA), "T-2: A domain rootShort/Folder still active after B starts")
        assert(activeAfterB.contains(canonicalFolderB), "T-2: B domain activated rootSibling/Folder")
        assert(!activeAfterB.contains(canonicalRootSibling), "T-2: B domain did NOT activate sibling mount root rootSibling itself")
        assert(!activeAfterB.contains(canonicalRootShort), "T-2: B domain did NOT cross-contaminate A mount root rootShort")
        
        // T-3: 两域进度独立、数值不串扰
        if let progA = aggregator.getFolderProgress(for: folderA.path) {
            assert(progA.totalBytes == 1000, "T-3: rootShort/Folder totalBytes == 1000 (A domain independent, no B leak)")
        } else {
            assert(false, "T-3: rootShort/Folder progress exists")
        }
        if let progB = aggregator.getFolderProgress(for: folderB.path) {
            assert(progB.totalBytes == 2000, "T-3: rootSibling/Folder totalBytes == 2000 (B domain independent, no A leak)")
        } else {
            assert(false, "T-3: rootSibling/Folder progress exists")
        }
        
        // T-4: unpublishAll(under: rootShort) 后兄弟域 rootSibling/Folder 仍活跃（未误清）
        aggregator.unpublishAll(under: rootShort)
        let activeAfterUnpublishA = aggregator.getActiveFolderPaths()
        assert(!activeAfterUnpublishA.contains(canonicalFolderA), "T-4: rootShort/Folder cleared by unpublishAll(under: rootShort)")
        assert(!activeAfterUnpublishA.contains(canonicalRootShort), "T-4: rootShort mount root not activated/cleared")
        assert(activeAfterUnpublishA.contains(canonicalFolderB), "T-4: rootSibling/Folder SURVIVED unpublishAll(under: rootShort) (no cross-domain clearing)")
        
        // T-1 + T-5: 误配 mount（fileURL 在 rootSibling 下、mountRootURL=rootShort）→ resolveAncestorDirectoryURLs
        //         在兄弟处 break，不发布幽灵圈。旧缺陷：hasPrefix(rootShort) 命中 rootSibling → append 兄弟根=幽灵圈。
        aggregator.reset()
        let fileC = folderB.appendingPathComponent("fileC.dat") // fileURL 在 rootSibling 下
        aggregator.fileDidStart(
            fileId: "sib-mis",
            fileURL: fileC,
            mountRootURL: rootShort,      // 故意误配：mountRoot 指向兄弟短根
            totalBytes: 500,
            kind: .uploading
        )
        let activeAfterMis = aggregator.getActiveFolderPaths()
        // 修后：currentPath=rootSibling/Folder 不 hasPrefix(rootShort+"/") → break → ancestors 空 → fileDidStart 早退
        assert(!activeAfterMis.contains(canonicalRootSibling), "T-5: misconfigured mount did NOT ghost-circle sibling root rootSibling (L269 breaks at sibling boundary)")
        assert(!activeAfterMis.contains(canonicalFolderB), "T-1: misconfigured mount did NOT activate rootSibling/Folder (ancestors empty under strict descendant check)")
        assert(!activeAfterMis.contains(canonicalRootShort), "T-1: misconfigured mount did NOT activate rootShort either (fileURL not under rootShort)")
        assert(activeAfterMis.isEmpty, "T-1: misconfigured mount activates NO folders (resolveAncestorDirectoryURLs returns empty under prefix-boundary fix)")
        
        // 清理
        aggregator.reset()
    }
    
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    if failed == 0 {
        print("🎉 ALL Finder Progress & Folder Roll-Up Regressions Passed (\(passed) passed)")
    } else {
        print("❌ Finder Progress Regressions FAILED (\(passed) passed, \(failed) failed)")
        exit(1)
    }
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
}
