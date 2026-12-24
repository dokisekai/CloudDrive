//
//  SyncMetadataScaleRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-223 / DEF-037: SyncMetadataStore.moveDirectoryMetadata 规模与级联回归。
//  生产修复（B1-F03）：原实现 getAllMetadataPersistent 全量加载后内存过滤前缀，
//  万级文件库下内存爆炸。改为 SQL 前缀查询（instr(file_id,?)=1 OR parent_id=?），
//  仅载入本目录后代。本套件验证：万级前缀性能、非前缀直系级联、损坏行事务回滚、
//  五层嵌套目录级联命中。
//

import Foundation
import CloudDriveSync
import CloudDriveContracts
import CloudDrivePersistence

private struct ScaleRegressionFailure: Error, CustomStringConvertible {
    let description: String
}

/// DEF-223 / DEF-037: SyncMetadataStore moveDirectoryMetadata 规模级联回归入口。
/// 不注册 main.swift——编译期防回退守卫，待 D 阶段接线时挂入 runner。
public func runSyncMetadataScaleRegressionTests() throws {
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📊 DEF-037: SyncMetadataStore moveDirectoryMetadata Scale Regression")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-def037-scale-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw ScaleRegressionFailure(description: message) }
    }

    // ── T-scale-1: 万级条目 moveDirectoryMetadata 前缀性能（10k insert+move）──
    do {
        let dbURL = root.appendingPathComponent("scale1.db")
        let store = SyncMetadataStore(metadataURL: dbURL)

        // 批量插入：1 目录 + 10000 文件（file_id 共享前缀 "/scale1/"）
        var entries: [FileMetadata] = []
        entries.append(FileMetadata(fileId: "/scale1", name: "scale1", parentId: "/",
                                    isDirectory: true, syncStatus: .synced, remotePath: "/scale1"))
        for i in 1...10000 {
            let num = String(format: "%05d", i)
            let fid = "/scale1/file_\(num)"
            entries.append(FileMetadata(fileId: fid, name: "file_\(num)", parentId: "/scale1",
                                        isDirectory: false, syncStatus: .synced, remotePath: fid))
        }
        try store.updateMetadataBatch(entries)

        // moveDirectoryMetadata：SQL 前缀查询级联（B1-F03 修复后不全量加载）
        store.moveDirectoryMetadata(from: "/scale1", to: "/moved1",
                                    newParentId: "/", newName: "moved1", newRemotePath: "/moved1")

        // 断言完成 + 抽查命中数
        try require(try store.getMetadataPersistent(fileId: "/moved1") != nil,
                    "T-scale-1: 目录已移动至 /moved1")
        try require(try store.getMetadataPersistent(fileId: "/moved1/file_00001") != nil,
                    "T-scale-1: 首个子文件已移动")
        try require(try store.getMetadataPersistent(fileId: "/moved1/file_05000") != nil,
                    "T-scale-1: 中间子文件已移动")
        try require(try store.getMetadataPersistent(fileId: "/moved1/file_10000") != nil,
                    "T-scale-1: 末尾子文件已移动")
        try require(try store.getMetadataPersistent(fileId: "/scale1") == nil,
                    "T-scale-1: 旧目录键已删除")
        try require(try store.getMetadataPersistent(fileId: "/scale1/file_00001") == nil,
                    "T-scale-1: 旧首子键已删除")

        // 命中数：全部 10001 条（1 目录 + 10000 文件）均迁移至 /moved1 前缀
        let movedCount = store.getAllMetadata().filter { $0.fileId.hasPrefix("/moved1") }.count
        try require(movedCount == 10001,
                    "T-scale-1: 全部 10001 条迁移至 /moved1 前缀（实际 \(movedCount)）")

        print("  ✅ [DEF-037 T-scale-1] 10k entries moveDirectoryMetadata 前缀级联完成（\(movedCount) 条命中）")
    }

    // ── T-scale-2: 非前缀直系（parent_id 匹配但 file_id 无前缀）亦被级联 ──
    do {
        let dbURL = root.appendingPathComponent("scale2.db")
        let store = SyncMetadataStore(metadataURL: dbURL)

        try store.updateMetadataBatch([
            FileMetadata(fileId: "/scale2", name: "scale2", parentId: "/",
                         isDirectory: true, syncStatus: .synced, remotePath: "/scale2"),
            FileMetadata(fileId: "/scale2/prefixed_child", name: "prefixed_child", parentId: "/scale2",
                         isDirectory: false, syncStatus: .synced, remotePath: "/scale2/prefixed_child"),
            // 非前缀直系孤儿：parent_id 匹配 "/scale2" 但 file_id 无 "/scale2/" 前缀
            FileMetadata(fileId: "scale2_orphan", name: "scale2_orphan", parentId: "/scale2",
                         isDirectory: false, syncStatus: .synced, remotePath: "scale2_orphan"),
        ])

        store.moveDirectoryMetadata(from: "/scale2", to: "/moved2",
                                    newParentId: "/", newName: "moved2", newRemotePath: "/moved2")

        // 前缀子项移动
        try require(try store.getMetadataPersistent(fileId: "/moved2/prefixed_child") != nil,
                    "T-scale-2: 前缀子项已移动至 /moved2/prefixed_child")
        try require(try store.getMetadataPersistent(fileId: "/scale2/prefixed_child") == nil,
                    "T-scale-2: 旧前缀子项键已删除")

        // 非前缀孤儿亦被级联：file_id 不变但 parent_id 从 "/scale2" 更新为 "/moved2"
        let orphan = try store.getMetadataPersistent(fileId: "scale2_orphan")
        try require(orphan != nil,
                    "T-scale-2: 非前缀直系孤儿仍存在（parent_id 匹配命中级联）")
        try require(orphan?.parentId == "/moved2",
                    "T-scale-2: 非前缀孤儿 parent_id 已更新为 /moved2（实际 \(orphan?.parentId ?? "nil")）")

        print("  ✅ [DEF-037 T-scale-2] 非前缀直系（parent_id 匹配）亦被级联")
    }

    // ── T-scale-3: 损坏行（raw SQL INSERT 非法 sync_status）→ moveDirectoryMetadata 事务回滚 ──
    do {
        let dbURL = root.appendingPathComponent("scale3.db")
        let store = SyncMetadataStore(metadataURL: dbURL)

        // 插入有效目录 + 子项
        try store.updateMetadataBatch([
            FileMetadata(fileId: "/scale3", name: "scale3", parentId: "/",
                         isDirectory: true, syncStatus: .synced, remotePath: "/scale3"),
            FileMetadata(fileId: "/scale3/child1", name: "child1", parentId: "/scale3",
                         isDirectory: false, syncStatus: .synced, remotePath: "/scale3/child1"),
            FileMetadata(fileId: "/scale3/child2", name: "child2", parentId: "/scale3",
                         isDirectory: false, syncStatus: .synced, remotePath: "/scale3/child2"),
        ])

        // 原生 SQL 注入损坏行：file_id 匹配前缀查询但 sync_status 非法
        // → parseMetadata 返回 nil → throw SyncError.operationFailed → 事务回滚
        let rawConn = SQLiteConnection(dbPath: dbURL)
        try rawConn.execute(sql: """
        INSERT INTO sync_metadata(file_id, vault_id, name, parent_id, is_directory, sync_status, size, download_progress, upload_progress)
        VALUES('/scale3/corrupted', 'scale-test', 'corrupted', '/scale3', 0, 'BOGUS_INVALID_STATUS', 0, 0, 0);
        """)
        rawConn.close()

        // 新建 store 确保连接看到损坏行（WAL 跨连接可见性）
        let store2 = SyncMetadataStore(metadataURL: dbURL)

        // moveDirectoryMetadata 遇损坏行 → 事务回滚（catch { log(error) } 不抛出）
        store2.moveDirectoryMetadata(from: "/scale3", to: "/moved3",
                                     newParentId: "/", newName: "moved3", newRemotePath: "/moved3")

        // 断言回滚：目录与子项仍在原位，新键不存在
        try require(try store2.getMetadataPersistent(fileId: "/scale3") != nil,
                    "T-scale-3: /scale3 仍存在（事务回滚）")
        try require(try store2.getMetadataPersistent(fileId: "/scale3/child1") != nil,
                    "T-scale-3: /scale3/child1 仍存在（事务回滚）")
        try require(try store2.getMetadataPersistent(fileId: "/scale3/child2") != nil,
                    "T-scale-3: /scale3/child2 仍存在（事务回滚）")
        try require(try store2.getMetadataPersistent(fileId: "/moved3") == nil,
                    "T-scale-3: /moved3 不存在（事务回滚）")
        try require(try store2.getMetadataPersistent(fileId: "/moved3/child1") == nil,
                    "T-scale-3: /moved3/child1 不存在（事务回滚）")

        print("  ✅ [DEF-037 T-scale-3] 损坏行 → moveDirectoryMetadata 事务回滚断言通过")
    }

    // ── T-scale-4: 五层嵌套目录级联命中 ──
    do {
        let dbURL = root.appendingPathComponent("scale4.db")
        let store = SyncMetadataStore(metadataURL: dbURL)

        // 插入 5 层嵌套目录 + 叶子文件
        try store.updateMetadataBatch([
            FileMetadata(fileId: "/d1", name: "d1", parentId: "/",
                         isDirectory: true, syncStatus: .synced, remotePath: "/d1"),
            FileMetadata(fileId: "/d1/d2", name: "d2", parentId: "/d1",
                         isDirectory: true, syncStatus: .synced, remotePath: "/d1/d2"),
            FileMetadata(fileId: "/d1/d2/d3", name: "d3", parentId: "/d1/d2",
                         isDirectory: true, syncStatus: .synced, remotePath: "/d1/d2/d3"),
            FileMetadata(fileId: "/d1/d2/d3/d4", name: "d4", parentId: "/d1/d2/d3",
                         isDirectory: true, syncStatus: .synced, remotePath: "/d1/d2/d3/d4"),
            FileMetadata(fileId: "/d1/d2/d3/d4/d5", name: "d5", parentId: "/d1/d2/d3/d4",
                         isDirectory: true, syncStatus: .synced, remotePath: "/d1/d2/d3/d4/d5"),
            FileMetadata(fileId: "/d1/d2/d3/d4/d5/file.txt", name: "file.txt",
                         parentId: "/d1/d2/d3/d4/d5",
                         isDirectory: false, syncStatus: .synced,
                         remotePath: "/d1/d2/d3/d4/d5/file.txt"),
        ])

        // 移动顶层目录 → 全部后代级联
        store.moveDirectoryMetadata(from: "/d1", to: "/newd1",
                                    newParentId: "/", newName: "newd1", newRemotePath: "/newd1")

        // 逐层断言迁移命中
        try require(try store.getMetadataPersistent(fileId: "/newd1") != nil,
                    "T-scale-4: L1 /newd1 命中")
        try require(try store.getMetadataPersistent(fileId: "/newd1/d2") != nil,
                    "T-scale-4: L2 /newd1/d2 命中")
        try require(try store.getMetadataPersistent(fileId: "/newd1/d2/d3") != nil,
                    "T-scale-4: L3 /newd1/d2/d3 命中")
        try require(try store.getMetadataPersistent(fileId: "/newd1/d2/d3/d4") != nil,
                    "T-scale-4: L4 /newd1/d2/d3/d4 命中")
        try require(try store.getMetadataPersistent(fileId: "/newd1/d2/d3/d4/d5") != nil,
                    "T-scale-4: L5 /newd1/d2/d3/d4/d5 命中")
        try require(try store.getMetadataPersistent(fileId: "/newd1/d2/d3/d4/d5/file.txt") != nil,
                    "T-scale-4: 叶子 /newd1/d2/d3/d4/d5/file.txt 命中")

        // 旧键已删除
        try require(try store.getMetadataPersistent(fileId: "/d1") == nil,
                    "T-scale-4: 旧 /d1 已删除")
        try require(try store.getMetadataPersistent(fileId: "/d1/d2/d3/d4/d5/file.txt") == nil,
                    "T-scale-4: 旧叶子路径已删除")

        print("  ✅ [DEF-037 T-scale-4] 五层嵌套目录级联全部命中")
    }

    print("━━━ DEF-037 SyncMetadataStore moveDirectoryMetadata Scale Regression 完成 ━━━\n")
}
