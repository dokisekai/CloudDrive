import Foundation
import SQLite3
@testable import CloudDriveSync
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence

private enum ReconciliationFailure: Error { case assertion(String) }
private final class ReconciliationNetwork: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}
private final class ReconciliationStorage: StorageClient {
    var resources: [StorageResource] = []
    func listDirectory(path: String) async throws -> [StorageResource] { resources }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws { throw ReconciliationFailure.assertion("Unexpected download") }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws { throw ReconciliationFailure.assertion("Queue ran before explicit processing") }
    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws {}
    func move(from sourcePath: String, to destinationPath: String) async throws {}
    func exists(path: String) async throws -> Bool { false }
}

func runDirectoryReconciliationRegressionTests() async throws {
    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw ReconciliationFailure.assertion(message) }
    }
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("reconciliation-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let local = root.appendingPathComponent("local")
    try FileManager.default.createDirectory(at: local, withIntermediateDirectories: true)
    let source = local.appendingPathComponent("new.txt")
    try Data("accepted snapshot".utf8).write(to: source)
    let queue = OfflineSyncQueue(queueURL: root.appendingPathComponent("queue.db"))
    let store = SyncMetadataStore(metadataURL: root.appendingPathComponent("metadata.db"), vaultId: "test")
    let service = SyncService(vaultId: "test", metadataStore: store, queue: queue, networkMonitor: ReconciliationNetwork(), automaticallyProcessesQueue: false, notifiesFileProvider: false)
    let storage = ReconciliationStorage()
    service.configure(storageClient: storage)
    let first = try await service.syncDirectory(directoryId: "/", localPath: local.path, remotePath: "/")
    try require(first.count == 1 && first[0].fileId == "/new.txt" && first[0].syncStatus == .pendingUpload, "Metadata must be committed as pending before execution")
    guard let queued = try queue.allItemsPersistent().first, case .upload(_, let staged, _) = queued.operation else { throw ReconciliationFailure.assertion("Missing immutable queued upload") }
    try Data("later edit".utf8).write(to: source)
    let accepted = try Data(contentsOf: URL(fileURLWithPath: staged))
    try require(accepted == Data("accepted snapshot".utf8), "Queued upload must not refer to mutable source bytes")
    try FileManager.default.removeItem(at: source)
    storage.resources = [StorageResource(path: "/new.txt", displayName: "new.txt", isDirectory: false, contentLength: 20, etag: "\"other\"")]
    _ = try await service.syncDirectory(directoryId: "/", localPath: local.path, remotePath: "/")
    try require(service.getMetadata(fileId: "/new.txt")?.localPath == staged && service.getMetadata(fileId: "/new.txt")?.syncStatus == .pendingUpload, "Cloud-only observation must preserve pending local edit")
    let excluded = local.appendingPathComponent("excluded.txt")
    try Data("keep local".utf8).write(to: excluded)
    try store.updateMetadataPersistent(FileMetadata(fileId: "/excluded.txt", name: "excluded.txt", parentId: "/", isDirectory: false, syncStatus: .localOnly, localPath: excluded.path, size: 10))
    _ = try await service.syncDirectory(directoryId: "/", localPath: local.path, remotePath: "/")
    try require(!queue.hasPendingOperation(fileId: "/excluded.txt") && service.getMetadata(fileId: "/excluded.txt")?.syncStatus == .localOnly, "An explicitly local-only file must not be uploaded")
    let baselineTime = Date(timeIntervalSince1970: 100)
    let edited = FileMetadata(fileId: "/old.txt", name: "old.txt", parentId: "/", isDirectory: false, syncStatus: .synced, size: 10, localModifiedAt: baselineTime.addingTimeInterval(10), etag: "\"old\"", lastSyncTime: baselineTime)
    let remote = StorageResource(path: "/old.txt", displayName: "old.txt", isDirectory: false, contentLength: 10, lastModified: baselineTime.addingTimeInterval(-10), etag: "\"new\"")
    try require(SyncService.reconciledStatus(local: edited, remote: remote) == .conflict, "ETag mismatch must detect concurrent change regardless of server clock")
    print("✅ Directory reconciliation: immutable uploads, pending preservation and ETag baseline passed")

    // ══════════════════════════════════════════════════════════════════════════
    // REQ001-C.2.2 远端对账 pass 回归扩展（T-1~T-15，AD-104 全 A 定型）
    // 夹具纪律（learnings #60/#62）：vaultId `c22_` 前缀键空间隔离；真 sync_v2.db
    //（CloudDrivePaths.vaultDirectory 形态，MoveWALRegression:347 范式，defer 清理）；
    // parent_id NULL=ROOT 哨兵归一 ≥1 例（T-1）；加密 dirId 哈希路径形态 ≥1 例（T-2），禁全同形态。
    // t15AssertionCount=三相等式左臂（源码断言数==impl-notes §4==日志实测横幅，T-15 打印登记）。
    // ══════════════════════════════════════════════════════════════════════════
    var t15AssertionCount = 0
    func requireT(_ condition: Bool, _ message: String) throws {
        t15AssertionCount += 1
        if !condition { throw ReconciliationFailure.assertion(message) }
    }
    // 🟡-3 竞态免疫（AD-108⑥）：c22Epoch=Date()+301——init Task 若在 configure 后被调度会以真实 Date()
    // 执行并污染 lastReconciledAt≈1.78e9；原 1e6 纪元值 timeIntervalSince(last) 负值<300 必被节流阻断→响亮失败。
    // Date()+301 保证 now-last>=301 确定性穿透节流（T-11 同款免疫），残余 Case-B 微秒窗口 impl-notes §7 登记。
    let c22Epoch = Date().addingTimeInterval(301)

    // ── T-1：新增检测 15 列字段完整性正向（T-1a 明文形态）+ sidecar 守卫 + change_log 'added' ──
    let t1Vault = "c22_t1"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t1Vault)) }
    let t1Conn = try c22OpenDb(vault: t1Vault)
    defer { t1Conn.close() }
    // 预置：根目录行（parent_id NULL=ROOT 哨兵归一语义，learnings #62 哨兵例）
    try c22InsertItem(conn: t1Conn, vault: t1Vault, objectId: "t1_root", parentId: nil,
                      name: "root", isDirectory: true, remotePath: "/t1_root",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    let t1Service = await c22Service(vault: t1Vault, tmpRoot: root)
    let t1Storage = ReconciliationStorageV2()
    t1Storage.listResponses["/t1_root"] = [
        StorageResource(path: "/t1_root/new.txt", displayName: "new.txt", isDirectory: false,
                        contentLength: 42, lastModified: Date(timeIntervalSince1970: 999_999), etag: "\"t1-etag\""),
        // sidecar 混入：守卫复刻 CryptomatorFormat:150，应跳过不入库
        StorageResource(path: "/t1_root/.DS_Store", displayName: ".DS_Store", isDirectory: false, contentLength: 1),
        StorageResource(path: "/t1_root/._new.txt", displayName: "._new.txt", isDirectory: false, contentLength: 2),
    ]
    t1Service.configure(storageClient: t1Storage)
    await t1Service.reconcileRemoteDirectory(now: c22Epoch)
    guard let t1Item = try c22FetchItemByRemotePath(conn: t1Conn, vault: t1Vault, remotePath: "/t1_root/new.txt") else {
        throw ReconciliationFailure.assertion("[T-1] new.txt 未落库")
    }
    try requireT(t1Item.objectId.hasPrefix("c22_") == false && !t1Item.objectId.isEmpty && t1Item.objectId != "t1_root", "[T-1] object_id=新 UUID")
    try requireT(t1Item.parentId == "t1_root", "[T-1] parent_id=父目录 object_id（树链接）")
    try requireT(t1Item.name == "new.txt", "[T-1] name=displayName 原样")
    try requireT(!t1Item.isDirectory, "[T-1] is_directory=0")
    try requireT(t1Item.size == 42, "[T-1] size=contentLength")
    try requireT(t1Item.etag == "\"t1-etag\"", "[T-1] etag 原样透传（AD-69①）")
    try requireT(t1Item.remotePath == "/t1_root/new.txt", "[T-1] remote_path=child.path")
    // DEF-240：亚毫秒精确等值（==）改 epsilon 容忍，消 --regression-only tamper 载体亚秒漂移导致的非确定性 abort
    try requireT(t1Item.localModifiedAt.map { abs($0 - c22Epoch.timeIntervalSince1970) < 0.5 } ?? false, "[T-1] local_modified_at=now（Writer:170 同语义）")
    try requireT(t1Item.remoteModifiedAt == 999_999, "[T-1] remote_modified_at=server_mtime")
    try requireT(t1Item.syncStatus == "cloudOnly", "[T-1] 文件→cloudOnly（AD-69③）")
    try requireT(t1Item.pinPolicy == "automatic", "[T-1] pin_policy='automatic' 字面量")
    try requireT(t1Item.currentGeneration == nil, "[T-1] current_generation=NULL（无代次）")
    try requireT(t1Item.createdAt == c22Epoch.timeIntervalSince1970 && t1Item.updatedAt == c22Epoch.timeIntervalSince1970, "[T-1] created/updated_at=now")
    let t1Logs = try c22ChangeLogs(conn: t1Conn, vault: t1Vault, objectId: t1Item.objectId)
    try requireT(t1Logs.count == 1 && t1Logs[0].changeType == "added", "[T-1] change_log 'added' 恰 1 条")
    try requireT(try c22ItemCount(conn: t1Conn, vault: t1Vault) == 2, "[T-1] sidecar 守卫跳过 .DS_Store/._*（root+new.txt=2 行）")
    print("✅ [T-1] 新增检测 15 列字段完整性 + sidecar 守卫 + change_log 'added'")

    // ── T-2：新增目录行形态（is_directory=1 → 'synced'，AD-69③；T-1b 加密 dirId 哈希路径形态例）──
    let t2Vault = "c22_t2"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t2Vault)) }
    let t2Conn = try c22OpenDb(vault: t2Vault)
    defer { t2Conn.close() }
    // 加密 dirId 哈希两级路径形态（learnings #62：禁全明文形态）
    try c22InsertItem(conn: t2Conn, vault: t2Vault, objectId: "t2_rootdir", parentId: nil,
                      name: "encRoot", isDirectory: true, remotePath: "/AbCdEfGh1234567890Hh",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    let t2Service = await c22Service(vault: t2Vault, tmpRoot: root)
    let t2Storage = ReconciliationStorageV2()
    t2Storage.listResponses["/AbCdEfGh1234567890Hh"] = [
        StorageResource(path: "/AbCdEfGh1234567890Hh/9876543210ZzYyXxWw", displayName: "encChildDir.c9r",
                        isDirectory: true, contentLength: 0, lastModified: nil, etag: nil),
    ]
    t2Service.configure(storageClient: t2Storage)
    await t2Service.reconcileRemoteDirectory(now: c22Epoch)
    guard let t2Item = try c22FetchItemByRemotePath(conn: t2Conn, vault: t2Vault, remotePath: "/AbCdEfGh1234567890Hh/9876543210ZzYyXxWw") else {
        throw ReconciliationFailure.assertion("[T-2] 加密目录子行未落库")
    }
    try requireT(t2Item.isDirectory, "[T-2] is_directory=1")
    try requireT(t2Item.syncStatus == "synced", "[T-2] 目录→synced（AD-69③）")
    try requireT(t2Item.remoteModifiedAt == nil, "[T-2] remote_modified_at nil→NULL 绑定")
    let t2Logs = try c22ChangeLogs(conn: t2Conn, vault: t2Vault, objectId: t2Item.objectId)
    try requireT(t2Logs.count == 1 && t2Logs[0].changeType == "added", "[T-2] change_log 'added'")
    print("✅ [T-2] 新增目录行形态（dir→synced）+ 加密 dirId 哈希路径")

    // ── T-3：幂等重对账（节流过期后二次执行不重复行、不重复 change_log）──
    let t3Vault = "c22_t3"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t3Vault)) }
    let t3Conn = try c22OpenDb(vault: t3Vault)
    defer { t3Conn.close() }
    try c22InsertItem(conn: t3Conn, vault: t3Vault, objectId: "t3_root", parentId: nil,
                      name: "root", isDirectory: true, remotePath: "/t3_root",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    let t3Service = await c22Service(vault: t3Vault, tmpRoot: root)
    let t3Storage = ReconciliationStorageV2()
    t3Storage.listResponses["/t3_root"] = [
        StorageResource(path: "/t3_root/a.txt", displayName: "a.txt", isDirectory: false,
                        contentLength: 1, lastModified: Date(timeIntervalSince1970: 999_999), etag: "\"a\""),
    ]
    t3Service.configure(storageClient: t3Storage)
    await t3Service.reconcileRemoteDirectory(now: c22Epoch)
    let t3CountAfterFirst = try c22ItemCount(conn: t3Conn, vault: t3Vault)
    let t3LogsAfterFirst = try c22ChangeLogs(conn: t3Conn, vault: t3Vault).count
    // 二次执行（节流过期 t0+301s）：child 已在 sync_items → reconciliationRowExists 命中 → 零写入
    await t3Service.reconcileRemoteDirectory(now: c22Epoch.addingTimeInterval(301))
    try requireT(t3CountAfterFirst == 2, "[T-3] 首次执行 root+a.txt=2 行")
    try requireT(try c22ItemCount(conn: t3Conn, vault: t3Vault) == t3CountAfterFirst, "[T-3] 二次执行行数不变（幂等）")
    try requireT(try c22ChangeLogs(conn: t3Conn, vault: t3Vault).count == t3LogsAfterFirst, "[T-3] change_log 无重复条目（幂等）")
    print("✅ [T-3] 幂等重对账")

    // ── T-4：dirty 保护（R-7A）——localCommitted 行不被修改检测迁移/不被删除检测触碰 ──
    let t4Vault = "c22_t4"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t4Vault)) }
    let t4Conn = try c22OpenDb(vault: t4Vault)
    defer { t4Conn.close() }
    try c22InsertItem(conn: t4Conn, vault: t4Vault, objectId: "t4_root", parentId: nil,
                      name: "root", isDirectory: true, remotePath: "/t4_root",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    try c22InsertItem(conn: t4Conn, vault: t4Vault, objectId: "t4_dirty", parentId: "t4_root",
                      name: "dirty.txt", isDirectory: false, remotePath: "/t4_root/dirty.txt",
                      size: 10, etag: "\"old\"", syncStatus: "localCommitted", now: 999_000,
                      currentGeneration: "gen-c22-t4")
    let t4Service = await c22Service(vault: t4Vault, tmpRoot: root)
    let t4Storage = ReconciliationStorageV2()
    // 远端同 path 但 etag 不同——修改检测候选谓词排除 dirty 行
    t4Storage.listResponses["/t4_root"] = [
        StorageResource(path: "/t4_root/dirty.txt", displayName: "dirty.txt", isDirectory: false,
                        contentLength: 20, lastModified: Date(timeIntervalSince1970: 999_999), etag: "\"new\""),
    ]
    t4Service.configure(storageClient: t4Storage)
    await t4Service.reconcileRemoteDirectory(now: c22Epoch)
    let t4Row = try c22FetchItem(conn: t4Conn, vault: t4Vault, objectId: "t4_dirty")
    try requireT(t4Row?.syncStatus == "localCommitted", "[T-4] dirty 行 sync_status 不被迁移（protectsLocalChanges 复刻）")
    try requireT(t4Row?.etag == "\"old\"", "[T-4] dirty 行 etag 不被远端值覆盖")
    try requireT(t4Row?.currentGeneration == "gen-c22-t4", "[T-4] dirty 行 current_generation 保留")
    try requireT(try c22ChangeLogs(conn: t4Conn, vault: t4Vault, objectId: "t4_dirty").isEmpty, "[T-4] dirty 行无 'updated' change_log")
    print("✅ [T-4] dirty 保护（localCommitted 零触碰）")

    // ── T-5：删除检测墓碑最小集 10 列（R-2bA remote_confirmed=1）+ deleted 终态（🔴-1 返修）+ change_log 'deleted' ──
    let t5Vault = "c22_t5"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t5Vault)) }
    let t5Conn = try c22OpenDb(vault: t5Vault)
    defer { t5Conn.close() }
    // 🟡-3 竞态免疫（AD-108⑥）：t5Now=Date()+301.timeIntervalSince1970（同 c22Epoch 免疫理由）。
    let t5Now = Date().addingTimeInterval(301).timeIntervalSince1970
    try c22InsertItem(conn: t5Conn, vault: t5Vault, objectId: "t5_root", parentId: nil,
                      name: "root", isDirectory: true, remotePath: "/t5_root",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    try c22InsertItem(conn: t5Conn, vault: t5Vault, objectId: "t5_gone", parentId: "t5_root",
                      name: "gone.txt", isDirectory: false, remotePath: "/t5_root/gone.txt",
                      size: 7, etag: "\"old-etag\"", syncStatus: "synced", now: 999_000)
    let t5Service = await c22Service(vault: t5Vault, tmpRoot: root)
    let t5Storage = ReconciliationStorageV2()
    t5Storage.listResponses["/t5_root"] = []  // 远端列表缺口 → 删除候选；exists 默认 false=确认删除
    t5Service.configure(storageClient: t5Storage)
    await t5Service.reconcileRemoteDirectory(now: Date(timeIntervalSince1970: t5Now))
    let t5Row = try c22FetchItem(conn: t5Conn, vault: t5Vault, objectId: "t5_gone")
    try requireT(t5Row?.syncStatus == "deleted", "[T-5] sync_items→deleted 终态（🔴-1 返修：远端已删=终态，非 pendingDelete）")
    let t5Tombs = try c22Tombstones(conn: t5Conn, vault: t5Vault)
    try requireT(t5Tombs.count == 1, "[T-5] 墓碑恰 1 条（R-2bA 直接确认）")
    let t5Tomb = t5Tombs[0]
    try requireT(!t5Tomb.tombstoneId.isEmpty, "[T-5] tombstone_id 非空")
    try requireT(t5Tomb.vaultId == t5Vault, "[T-5] vault_id")
    try requireT(t5Tomb.objectId == "t5_gone", "[T-5] object_id")
    try requireT(t5Tomb.lastKnownName == "gone.txt", "[T-5] last_known_name")
    try requireT(t5Tomb.remotePath == "/t5_root/gone.txt", "[T-5] remote_path")
    try requireT(t5Tomb.baseEtag == "\"old-etag\"", "[T-5] base_etag=行 etag")
    try requireT(t5Tomb.deletedAt == t5Now, "[T-5] deleted_at=对账 now")
    try requireT(t5Tomb.remoteConfirmed == 1, "[T-5] remote_confirmed=1（R-2bA：远端缺失经列表缺口+exists 二次确认）")
    try requireT(t5Tomb.recoveryPayloadId == nil, "[T-5] recovery_payload_id=NULL（O-07 无恢复副本）")
    try requireT(t5Tomb.retentionUntil == t5Now, "[T-5] retention_until=deleted_at（零窗口=O-07，可被 D.5.2 archive 消费）")
    let t5Logs = try c22ChangeLogs(conn: t5Conn, vault: t5Vault, objectId: "t5_gone")
    try requireT(t5Logs.count == 1 && t5Logs[0].changeType == "deleted", "[T-5] change_log 'deleted' 恰 1 条")
    print("✅ [T-5] 墓碑最小集 10 列 + deleted 终态 + change_log 'deleted'")

    // ── T-6：exists=true 误伤防护（R-2cA）——列表缺口但远端实际仍在 → 零墓碑 ──
    let t6Vault = "c22_t6"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t6Vault)) }
    let t6Conn = try c22OpenDb(vault: t6Vault)
    defer { t6Conn.close() }
    try c22InsertItem(conn: t6Conn, vault: t6Vault, objectId: "t6_root", parentId: nil,
                      name: "root", isDirectory: true, remotePath: "/t6_root",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    try c22InsertItem(conn: t6Conn, vault: t6Vault, objectId: "t6_stay", parentId: "t6_root",
                      name: "stay.txt", isDirectory: false, remotePath: "/t6_root/stay.txt",
                      size: 5, etag: "\"e\"", syncStatus: "synced", now: 999_000)
    let t6Service = await c22Service(vault: t6Vault, tmpRoot: root)
    let t6Storage = ReconciliationStorageV2()
    t6Storage.listResponses["/t6_root"] = []                    // 列表缺口（后端最终一致性窗口模拟）
    t6Storage.existsResponses["/t6_root/stay.txt"] = true       // exists 二次确认=远端仍在
    t6Service.configure(storageClient: t6Storage)
    await t6Service.reconcileRemoteDirectory(now: c22Epoch)
    try requireT(try c22Tombstones(conn: t6Conn, vault: t6Vault).isEmpty, "[T-6] exists=true → 零墓碑（误伤防护）")
    try requireT(try c22FetchItem(conn: t6Conn, vault: t6Vault, objectId: "t6_stay")?.syncStatus == "synced", "[T-6] 行保持 synced")
    try requireT(try c22ChangeLogs(conn: t6Conn, vault: t6Vault).isEmpty, "[T-6] 零 change_log")
    print("✅ [T-6] exists=true 误伤防护")

    // ── T-7：目录级联——清洁子孙 deleted 终态（🔴-1 返修）+墓碑+change_log；dirty 子孙豁免（R-7A）──
    let t7Vault = "c22_t7"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t7Vault)) }
    let t7Conn = try c22OpenDb(vault: t7Vault)
    defer { t7Conn.close() }
    try c22InsertItem(conn: t7Conn, vault: t7Vault, objectId: "t7_root", parentId: nil,
                      name: "root", isDirectory: true, remotePath: "/t7_root",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    try c22InsertItem(conn: t7Conn, vault: t7Vault, objectId: "t7_subdir", parentId: "t7_root",
                      name: "subdir", isDirectory: true, remotePath: "/t7_root/subdir",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    try c22InsertItem(conn: t7Conn, vault: t7Vault, objectId: "t7_child1", parentId: "t7_subdir",
                      name: "a.txt", isDirectory: false, remotePath: "/t7_root/subdir/a.txt",
                      size: 1, etag: "\"a\"", syncStatus: "synced", now: 999_000)
    try c22InsertItem(conn: t7Conn, vault: t7Vault, objectId: "t7_child2", parentId: "t7_child1",
                      name: "b.txt", isDirectory: false, remotePath: "/t7_root/subdir/deep/b.txt",
                      size: 2, etag: "\"b\"", syncStatus: "synced", now: 999_000)
    try c22InsertItem(conn: t7Conn, vault: t7Vault, objectId: "t7_child3", parentId: "t7_subdir",
                      name: "dirty.txt", isDirectory: false, remotePath: "/t7_root/subdir/dirty.txt",
                      size: 3, etag: "\"c\"", syncStatus: "localCommitted", now: 999_000,
                      currentGeneration: "gen-c22-t7")
    let t7Service = await c22Service(vault: t7Vault, tmpRoot: root)
    let t7Storage = ReconciliationStorageV2()
    t7Storage.listResponses["/t7_root"] = []           // root 列表空 → subdir 缺失=删除候选
    t7Storage.listResponses["/t7_root/subdir"] = []    // subdir 已被级联后再列表=幂等无害
    t7Service.configure(storageClient: t7Storage)
    await t7Service.reconcileRemoteDirectory(now: c22Epoch)
    try requireT(try c22FetchItem(conn: t7Conn, vault: t7Vault, objectId: "t7_subdir")?.syncStatus == "deleted", "[T-7] 目录→deleted 终态（🔴-1 返修）")
    try requireT(try c22FetchItem(conn: t7Conn, vault: t7Vault, objectId: "t7_child1")?.syncStatus == "deleted", "[T-7] 清洁子孙 child1 级联 deleted 终态（🔴-1 返修）")
    try requireT(try c22FetchItem(conn: t7Conn, vault: t7Vault, objectId: "t7_child2")?.syncStatus == "deleted", "[T-7] 深度 2 子孙 child2 级联 deleted（LIKE 前缀命中）")
    try requireT(try c22FetchItem(conn: t7Conn, vault: t7Vault, objectId: "t7_child3")?.syncStatus == "localCommitted", "[T-7] dirty 子孙豁免（R-7A 保护本地修改）")
    let t7Tombs = try c22Tombstones(conn: t7Conn, vault: t7Vault)
    try requireT(t7Tombs.count == 3 && t7Tombs.allSatisfy { $0.remoteConfirmed == 1 }, "[T-7] 墓碑恰 3 条（dir+2 清洁子孙）且 remote_confirmed=1")
    let t7Deleted = try c22ChangeLogs(conn: t7Conn, vault: t7Vault).filter { $0.changeType == "deleted" }
    try requireT(t7Deleted.count == 3, "[T-7] change_log 'deleted' 恰 3 条（级联批量）")
    print("✅ [T-7] 目录级联（清洁子孙级联 + dirty 子孙豁免）")

    // ── T-8：修改检测（R-3A）——etag 不等 → 'cloudOnly' + 远端元数据更新 + change_log 'updated' ──
    let t8Vault = "c22_t8"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t8Vault)) }
    let t8Conn = try c22OpenDb(vault: t8Vault)
    defer { t8Conn.close() }
    try c22InsertItem(conn: t8Conn, vault: t8Vault, objectId: "t8_root", parentId: nil,
                      name: "root", isDirectory: true, remotePath: "/t8_root",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    try c22InsertItem(conn: t8Conn, vault: t8Vault, objectId: "t8_file", parentId: "t8_root",
                      name: "mod.txt", isDirectory: false, remotePath: "/t8_root/mod.txt",
                      size: 10, etag: "\"old\"", syncStatus: "synced", now: 999_000,
                      remoteModifiedAt: 100)
    let t8Service = await c22Service(vault: t8Vault, tmpRoot: root)
    let t8Storage = ReconciliationStorageV2()
    t8Storage.listResponses["/t8_root"] = [
        StorageResource(path: "/t8_root/mod.txt", displayName: "mod.txt", isDirectory: false,
                        contentLength: 20, lastModified: Date(timeIntervalSince1970: 200), etag: "\"new\""),
    ]
    t8Service.configure(storageClient: t8Storage)
    await t8Service.reconcileRemoteDirectory(now: c22Epoch)
    let t8Row = try c22FetchItem(conn: t8Conn, vault: t8Vault, objectId: "t8_file")
    try requireT(t8Row?.syncStatus == "cloudOnly", "[T-8] etag 不等→'cloudOnly'（本地缓存 stale 标记，R-3A）")
    try requireT(t8Row?.etag == "\"new\"", "[T-8] etag 更新为远端新值")
    try requireT(t8Row?.size == 20, "[T-8] size 更新为远端值")
    try requireT(t8Row?.remoteModifiedAt == 200, "[T-8] remote_modified_at 更新")
    let t8Logs = try c22ChangeLogs(conn: t8Conn, vault: t8Vault, objectId: "t8_file")
    try requireT(t8Logs.count == 1 && t8Logs[0].changeType == "updated", "[T-8] change_log 'updated' 恰 1 条")
    try requireT(try c22Tombstones(conn: t8Conn, vault: t8Vault).isEmpty, "[T-8] 修改不建墓碑")
    print("✅ [T-8] 修改检测 etag→cloudOnly + change_log 'updated'")

    // ── T-9a：list throw → 整 pass 零副作用（fail-closed）且节流不更新 ──
    let t9aVault = "c22_t9a"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t9aVault)) }
    let t9aConn = try c22OpenDb(vault: t9aVault)
    defer { t9aConn.close() }
    try c22InsertItem(conn: t9aConn, vault: t9aVault, objectId: "t9a_root", parentId: nil,
                      name: "root", isDirectory: true, remotePath: "/t9a_root",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    let t9aService = await c22Service(vault: t9aVault, tmpRoot: root)
    let t9aStorage = ReconciliationStorageV2()
    t9aStorage.listErrorPaths.insert("/t9a_root")   // listDirectory throw（列表不可用 ≠ 空目录）
    t9aService.configure(storageClient: t9aStorage)
    await t9aService.reconcileRemoteDirectory(now: c22Epoch)
    try requireT(try c22ItemCount(conn: t9aConn, vault: t9aVault) == 1, "[T-9a] list throw → sync_items 零变更")
    try requireT(try c22Tombstones(conn: t9aConn, vault: t9aVault).isEmpty && (try c22ChangeLogs(conn: t9aConn, vault: t9aVault).isEmpty), "[T-9a] 零墓碑零 change_log（整 pass 作废）")
    try requireT(t9aService.lastReconciledAt == nil, "[T-9a] 失败后节流时间戳不更新（fail-closed 不消费配额）")
    // 失败恢复后立即重试（now 同值仍可执行——节流未被失败消费）
    t9aStorage.listErrorPaths.removeAll()
    t9aStorage.listResponses["/t9a_root"] = [
        StorageResource(path: "/t9a_root/recover.txt", displayName: "recover.txt", isDirectory: false, contentLength: 1),
    ]
    await t9aService.reconcileRemoteDirectory(now: c22Epoch)
    try requireT(try c22FetchItemByRemotePath(conn: t9aConn, vault: t9aVault, remotePath: "/t9a_root/recover.txt") != nil, "[T-9a] 恢复后同 now 值重试正常执行（节流未误伤）")
    print("✅ [T-9a] list throw fail-closed 整 pass 作废 + 节流不更新")

    // ── T-9b：exists throw → per-row 跳过（其余检测照常）──
    let t9bVault = "c22_t9b"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t9bVault)) }
    let t9bConn = try c22OpenDb(vault: t9bVault)
    defer { t9bConn.close() }
    try c22InsertItem(conn: t9bConn, vault: t9bVault, objectId: "t9b_root", parentId: nil,
                      name: "root", isDirectory: true, remotePath: "/t9b_root",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    try c22InsertItem(conn: t9bConn, vault: t9bVault, objectId: "t9b_stay", parentId: "t9b_root",
                      name: "stay.txt", isDirectory: false, remotePath: "/t9b_root/stay.txt",
                      size: 5, etag: "\"e\"", syncStatus: "synced", now: 999_000)
    let t9bService = await c22Service(vault: t9bVault, tmpRoot: root)
    let t9bStorage = ReconciliationStorageV2()
    t9bStorage.listResponses["/t9b_root"] = [
        StorageResource(path: "/t9b_root/new.txt", displayName: "new.txt", isDirectory: false, contentLength: 1),
    ]
    t9bStorage.existsErrorPaths.insert("/t9b_root/stay.txt")   // exists throw → per-row 跳过
    t9bService.configure(storageClient: t9bStorage)
    await t9bService.reconcileRemoteDirectory(now: c22Epoch)
    try requireT(try c22Tombstones(conn: t9bConn, vault: t9bVault).isEmpty, "[T-9b] exists throw → 零墓碑（per-row fail-closed）")
    try requireT(try c22FetchItem(conn: t9bConn, vault: t9bVault, objectId: "t9b_stay")?.syncStatus == "synced", "[T-9b] 候选行保持 synced（跳过不误伤）")
    try requireT(try c22FetchItemByRemotePath(conn: t9bConn, vault: t9bVault, remotePath: "/t9b_root/new.txt") != nil, "[T-9b] 新增检测照常（per-row 跳过不影响其他检测）")
    print("✅ [T-9b] exists throw per-row 跳过")

    // ── T-10：shared singleton（vaultId=nil）空转不抛错（偏差②口径=调用不抛错，AD-34 降级先例）──
    let t10Service = await c22Service(vault: nil, tmpRoot: root)
    t10Service.configure(storageClient: ReconciliationStorageV2())
    await t10Service.reconcileRemoteDirectory(now: c22Epoch)
    try requireT(t10Service.lastReconciledAt == nil, "[T-10] shared singleton 空转不抛错且不消费节流（守卫①）")
    print("✅ [T-10] shared singleton no-op")

    // ── T-11：节流三分支（时钟参数注入，无 test-only 后门）──
    let t11Vault = "c22_t11"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t11Vault)) }
    let t11Conn = try c22OpenDb(vault: t11Vault)
    defer { t11Conn.close() }
    try c22InsertItem(conn: t11Conn, vault: t11Vault, objectId: "t11_root", parentId: nil,
                      name: "root", isDirectory: true, remotePath: "/t11_root",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    let t11Service = await c22Service(vault: t11Vault, tmpRoot: root)
    let t11Storage = ReconciliationStorageV2()
    t11Storage.listResponses["/t11_root"] = [
        StorageResource(path: "/t11_root/a.txt", displayName: "a.txt", isDirectory: false, contentLength: 1),
    ]
    t11Service.configure(storageClient: t11Storage)
    // 分支1 时钟注入用「真实时间+301s」：穿透 init 触发 Task 潜在的节流污染
    //（init Task 若在 configure 后跑会消费 last≈真实时间；t0=Date()+301 保证 now-last>=301 确定性执行）。
    let t0 = Date().addingTimeInterval(301)
    // init 一次性对账 Task（SyncService init :177-181）与测试分支的调度顺序不确定：configure 之后才被
    // 调度的 init Task 会实质执行对账（storageClient 已就位）并以真实时钟覆写 lastReconciledAt
    //（AD-104 R-4A 已豁免的良性竞态，DirectoryReconciliation:156-164——最坏=重复 API+时间戳覆写）。
    // 收敛等待让 init Task 先于分支1 完成：其后无论 init Task 空转（last=nil）还是实质执行
    //（last=真实时钟，a.txt 幂等落库），分支1 的 now-last>=301 均确定性执行并把节流记录为 t0。
    try await Task.sleep(nanoseconds: 500_000_000)
    // 分支1：首次执行（last=nil → 不节流）
    await t11Service.reconcileRemoteDirectory(now: t0)
    try requireT(try c22FetchItemByRemotePath(conn: t11Conn, vault: t11Vault, remotePath: "/t11_root/a.txt") != nil
                 && t11Service.lastReconciledAt == t0, "[T-11] 分支1 首次执行+节流记录")
    // 分支2：t0+10s（<300s）→ 空转，新增 childB 不落库
    t11Storage.listResponses["/t11_root"] = [
        StorageResource(path: "/t11_root/a.txt", displayName: "a.txt", isDirectory: false, contentLength: 1),
        StorageResource(path: "/t11_root/b.txt", displayName: "b.txt", isDirectory: false, contentLength: 2),
    ]
    await t11Service.reconcileRemoteDirectory(now: t0.addingTimeInterval(10))
    try requireT(try c22FetchItemByRemotePath(conn: t11Conn, vault: t11Vault, remotePath: "/t11_root/b.txt") == nil, "[T-11] 分支2 <300s 节流空转")
    // 分支3：t0+301s（>=300s）→ 执行，childB 落库
    await t11Service.reconcileRemoteDirectory(now: t0.addingTimeInterval(301))
    try requireT(try c22FetchItemByRemotePath(conn: t11Conn, vault: t11Vault, remotePath: "/t11_root/b.txt") != nil
                 && t11Service.lastReconciledAt == t0.addingTimeInterval(301), "[T-11] 分支3 过期时间戳执行")
    print("✅ [T-11] 节流三分支（300s 对齐 scheduleRetryLocked 上限）")

    // ── T-12：shouldIgnore 豁免（R-7A）——命中规则的删除候选不建墓碑 ──
    let t12Vault = "c22_t12"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t12Vault)) }
    let t12Conn = try c22OpenDb(vault: t12Vault)
    defer { t12Conn.close() }
    try c22InsertItem(conn: t12Conn, vault: t12Vault, objectId: "t12_root", parentId: nil,
                      name: "root", isDirectory: true, remotePath: "/t12_root",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    try c22InsertItem(conn: t12Conn, vault: t12Vault, objectId: "t12_ignored", parentId: "t12_root",
                      name: "ignored.tmp", isDirectory: false, remotePath: "/t12_root/ignored.tmp",
                      size: 3, etag: "\"i\"", syncStatus: "synced", now: 999_000)
    let t12Service = await c22Service(vault: t12Vault, tmpRoot: root)
    let t12Storage = ReconciliationStorageV2()
    t12Storage.listResponses["/t12_root"] = []   // 列表缺口 → ignored.tmp 为删除候选
    // 接力③竞修：matcher 前置先于 configure（D.6.1.2 同签名注入，不依赖 storage 零副作用）——
    // init 一次性对账 Task 若在 configure 后、matcher 设置前的调度窗口跑完，matcher==nil 时
    // ignored.tmp 不豁免被建墓碑 → T-12 挂。
    t12Service.ignoreRuleMatcher = { _, name, _, _ in name == "ignored.tmp" }
    t12Service.configure(storageClient: t12Storage)
    await t12Service.reconcileRemoteDirectory(now: c22Epoch)
    try requireT(try c22Tombstones(conn: t12Conn, vault: t12Vault).isEmpty, "[T-12] shouldIgnore 命中 → 零墓碑")
    try requireT(try c22FetchItem(conn: t12Conn, vault: t12Vault, objectId: "t12_ignored")?.syncStatus == "synced", "[T-12] 行保持 synced（豁免不误伤）")
    print("✅ [T-12] shouldIgnore 豁免")

    // ── T-13：change_log revision 严格递增 + idx 谓词可读（enumerateChanges 消费形态）──
    let t13Vault = "c22_t13"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t13Vault)) }
    let t13Conn = try c22OpenDb(vault: t13Vault)
    defer { t13Conn.close() }
    try c22InsertItem(conn: t13Conn, vault: t13Vault, objectId: "t13_root", parentId: nil,
                      name: "root", isDirectory: true, remotePath: "/t13_root",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    for i in 1...3 {
        try c22InsertItem(conn: t13Conn, vault: t13Vault, objectId: "t13_f\(i)", parentId: "t13_root",
                          name: "f\(i).txt", isDirectory: false, remotePath: "/t13_root/f\(i).txt",
                          size: Int64(i), etag: "\"e\(i)\"", syncStatus: "synced", now: 999_000)
    }
    let t13Service = await c22Service(vault: t13Vault, tmpRoot: root)
    let t13Storage = ReconciliationStorageV2()
    t13Storage.listResponses["/t13_root"] = []   // 3 删除
    t13Service.configure(storageClient: t13Storage)
    await t13Service.reconcileRemoteDirectory(now: c22Epoch)
    let t13Logs = try c22ChangeLogs(conn: t13Conn, vault: t13Vault).sorted { $0.revision < $1.revision }
    try requireT(t13Logs.count == 3 && t13Logs.allSatisfy { $0.changeType == "deleted" }, "[T-13] change_log 'deleted' 恰 3 条")
    try requireT(zip(t13Logs, t13Logs.dropFirst()).allSatisfy { $0.revision < $1.revision }, "[T-13] revision 严格递增（AUTOINCREMENT）")
    // idx_change_log_rev 消费谓词（vault_id + revision>anchor）可读=enumerateChanges 回放形态
    let anchorConsumed = try c22ChangeLogsAfterRevision(conn: t13Conn, vault: t13Vault, afterRevision: t13Logs[0].revision - 1)
    try requireT(anchorConsumed.count == 3, "[T-13] idx 谓词 vault_id+revision>anchor 可读（回放形态）")
    print("✅ [T-13] change_log revision 严格递增 + idx 谓词可读")

    // ── T-14：静态锚——挂点恰 1 处×2 + 主声明锚 + 禁碰区零 diff ──
    let cwd = FileManager.default.currentDirectoryPath
    func sourceText(_ rel: String) throws -> String {
        try String(contentsOf: URL(fileURLWithPath: cwd).appendingPathComponent(rel), encoding: .utf8)
    }
    let schedSrc = try sourceText("Sources/CloudDriveSync/SyncService+Scheduling.swift")
    try requireT(schedSrc.components(separatedBy: "await reconcileRemoteDirectory()").count - 1 == 1, "[T-14] Scheduling 挂点恰 1 处（drain flag 无关兜底）")
    let walSrc = try sourceText("Sources/CloudDriveSync/SyncService+WALExecution.swift")
    try requireT(walSrc.components(separatedBy: "await reconcileRemoteDirectory()").count - 1 == 1, "[T-14] WALExecution 挂点恰 1 处（flag=true 轨）")
    let svcSrc = try sourceText("Sources/CloudDriveSync/SyncService.swift")
    try requireT(svcSrc.contains("var lastReconciledAt") && !svcSrc.contains("await self?.reconcileRemoteDirectory()"), "[T-14] 主声明节流属性，禁止init竞争抢占已受理写")
    let replaySource=try sourceText("Sources/CloudDriveSync/SyncService+Replay.swift")
    let drainAnchor = schedSrc.range(of: "retryAt = await (useSyncV2Scheduling ? processWALQueueAsync() : processQueueAsync())")
    let reconcileAnchor = schedSrc.range(of: "if !Task.isCancelled, !UpgradeMaintenanceGate.isActive { await reconcileRemoteDirectory() }")
    let ordered = drainAnchor.flatMap { drain in reconcileAnchor.map { drain.lowerBound < $0.lowerBound } } ?? false
    try require(replaySource.contains("reconciliationBudget.didClaim()") && replaySource.contains("reconciliationBudget.takeIfDue()") &&
        walSrc.contains("reconciliationBudget.didClaim()") && walSrc.contains("reconciliationBudget.takeIfDue()") && ordered,
        "Both consumers grant accepted work priority; common drain reconciles after work only when not cancelled or upgrading")
    try await runAcceptedWorkPriorityRegression()
    // 禁碰区零 diff（git diff --name-only HEAD -- 禁碰区清单 → 空输出）
    // D-3（AD-111 追认 + AD-112 主仓同步）：BaiduPanModels.swift / main.swift 从 C.2.2 禁碰区清单移除——
    // AD-109 W-3/W-7 授权 A.2.10 修改（synthesizedETag 委托 struct / 新套件双注册）使旧清单必假红；
    // main.swift=共享只加注册区，旧清单使全部后续 worktree 门与合流门（learnings #171 stage 前版）必假红。
    // D-3b（2026-12-09 DEF-043 授权追认）：EncryptedVFSProvider.swift 从禁碰区移除——DEF-043 授权任务本体
    // 即 B0-F05/F06 删除路径墓碑接桥（O-07 语义，对账域内改动），旧清单必假红；SyncDatabaseSchema.swift
    // 保留（DEF-043 复用既有 10 列墓碑模板零 schema 改动）。
    // D-3c：JournalRecovery.swift 移出禁碰区——DEF-227/228 授权修改（archive changes==1 guard+confirm sync_status 谓词+fetchStale remote_path 过滤），2026-12-09
    // D-3d（2026-12-10 DEF-204 授权追认）：SyncOperationsWALQueue.swift 从禁碰区移除——DEF-204 红线修复本体
    // 即 revertCancelledSyncStatus UPDATE 追加 current_generation = NULL（spec §3 一致性，对账/队列域内改动），
    // 旧清单必假红；DEF-204 登记行 + WALGenerationNullingRegression 套件在案。
    // D-3e（2026-12-10 DEF-177 授权追认）：SyncEnumerationWriter.swift 从禁碰区移除——DEF-177 修复本体
    // 即 orphan parent_id 回填（变化检测集追加 parent_id 维度，枚举再扫描时 existing.parentId(nil)
    // != resolvedParentId(真实值) → UPDATE 回填），旧清单必假红；ParentIdBackfillRegression 套件在案。
    // D-3f（2026-12-10 DEL-01/DEL-02 授权）：SyncGenerationCommitter.swift 从禁碰区移除——
    // 本次删除返修本体即 parent_id recursive CTE 级联、全类型 pending WAL 防复活与 move 预检，
    // 旧清单与明确授权直接冲突；其余 FileProvider/schema 禁区继续保持零 diff。
    // D-3g（2026-12-11 稳定 itemIdentifier 缺陷修复授权）：FileProviderEnumerator.swift 从禁碰区移除——
    // 换键前后 change_log 必须折叠为同一稳定 FP 项并过滤同项冗余删除；旧清单与修复本体直接冲突。
    // D-3h（2026-12-11 稳定 itemIdentifier 缺陷修复授权）：FileProviderStateStore.swift 同步移除——
    // materializedIds 必须上抛持久状态读取错误，不能折叠为空集后交付部分 workingSet；旧清单与修复本体冲突。
    // D-3i（2026-12-11 稳定 itemIdentifier 缺陷修复授权）：SyncDatabaseSchema.swift 同步移除——
    // WAL v2 必须追加 nullable source_stable_id，旧行保持 NULL；真实 v1→v2 迁移由 SyncDatabaseSchemaRegression 锁定。
    let git = Process()
    git.executableURL = URL(fileURLWithPath: "/usr/bin/git")
    git.arguments = ["diff", "--name-only", "HEAD", "--",
        "Sources/CloudDriveFileProvider/FileProviderExtension+Enumeration.swift"]
    let pipe = Pipe()
    git.standardOutput = pipe
    try git.run()
    git.waitUntilExit()
    let diffOut = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
        .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    try requireT(diffOut.isEmpty, "[T-14] 禁碰区零 diff（实际=\(diffOut.isEmpty ? "∅" : diffOut)）")
    print("✅ [T-14] 静态锚（3 挂点计数 + 禁碰区零 diff）")

    // ── T-16：archive 闭环——deleted 终态行+墓碑→archiveConfirmedTombstones 协同物理清理（🔴-1 防回归）──
    // 夹具盲区根因（review 🔴-1）：原套件只调 reconcileRemoteDirectory 从不跑 archive，断链不可见。
    // doctor 注记：archive 用真实时钟不可注入，O-07 零窗口使 retention_until=now1=未来时刻（T-5 已独立锁定
    // 零窗口语义）→archive SELECT 谓词 retention_until<=now 不命中；直接 SQL doctor 到过去模拟过期。
    let t16Vault = "c22_t16"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t16Vault)) }
    let t16Conn = try c22OpenDb(vault: t16Vault)
    defer { t16Conn.close() }
    let t16Now = Date().addingTimeInterval(301).timeIntervalSince1970   // 🟡-3 同款免疫
    try c22InsertItem(conn: t16Conn, vault: t16Vault, objectId: "t16_root", parentId: nil,
                      name: "root", isDirectory: true, remotePath: "/t16_root",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    try c22InsertItem(conn: t16Conn, vault: t16Vault, objectId: "t16_gone", parentId: "t16_root",
                      name: "gone.txt", isDirectory: false, remotePath: "/t16_root/gone.txt",
                      size: 7, etag: "\"old-etag\"", syncStatus: "synced", now: 999_000)
    let t16Service = await c22Service(vault: t16Vault, tmpRoot: root)
    let t16Storage = ReconciliationStorageV2()
    t16Storage.listResponses["/t16_root"] = []  // 列表缺口 → 删除候选；exists 默认 false=确认删除
    t16Service.configure(storageClient: t16Storage)
    await t16Service.reconcileRemoteDirectory(now: Date(timeIntervalSince1970: t16Now))
    // 断言 1：gone.txt → deleted 终态（🔴-1 返修核心）
    try requireT(try c22FetchItem(conn: t16Conn, vault: t16Vault, objectId: "t16_gone")?.syncStatus == "deleted", "[T-16] 删除检测→deleted 终态（🔴-1）")
    // 断言 2：墓碑恰 1 条（remote_confirmed=1）
    let t16Tombs = try c22Tombstones(conn: t16Conn, vault: t16Vault)
    try requireT(t16Tombs.count == 1 && t16Tombs[0].remoteConfirmed == 1, "[T-16] 墓碑恰 1 条且 remote_confirmed=1（archive SELECT 谓词命中形态）")
    // 断言 3：change_log 'deleted' 恰 1 条
    let t16Logs = try c22ChangeLogs(conn: t16Conn, vault: t16Vault, objectId: "t16_gone")
    try requireT(t16Logs.count == 1 && t16Logs[0].changeType == "deleted", "[T-16] change_log 'deleted' 恰 1 条")
    // doctor：retention_until 到过去（模拟过期，archive 真实时钟 SELECT 可命中）
    let t16Doctor = try SQLiteStatement(db: try t16Conn.getHandle(), sql:
        "UPDATE sync_tombstones SET retention_until = ? WHERE vault_id = ?;")
    t16Doctor.bindDouble(t16Now - 3600, at: 1)   // 过去 1 小时
    t16Doctor.bindText(t16Vault, at: 2)
    guard t16Doctor.step() == SQLITE_DONE else {
        throw ReconciliationFailure.assertion("[T-16] doctor retention_until step failed")
    }
    // archive 闭环
    t16Service.archiveConfirmedTombstones()
    // 断言 4：墓碑物理 DELETE（协同清理闭环）
    try requireT(try c22Tombstones(conn: t16Conn, vault: t16Vault).isEmpty, "[T-16] archive→墓碑物理 DELETE（生命周期闭合）")
    // 断言 5：sync_items 行物理 DELETE（archive DELETE 守卫 sync_status='deleted' 命中）
    try requireT(try c22FetchItem(conn: t16Conn, vault: t16Vault, objectId: "t16_gone") == nil, "[T-16] archive→sync_items 行物理 DELETE（🔴-1 断链修复证明）")
    // 远端重建同路径：listResponses 补 gone.txt + now1+301 节流穿透再对账
    t16Storage.listResponses["/t16_root"] = [
        StorageResource(path: "/t16_root/gone.txt", displayName: "gone.txt", isDirectory: false,
                        contentLength: 7, lastModified: Date(timeIntervalSince1970: t16Now + 3600), etag: "\"new-etag\""),
    ]
    await t16Service.reconcileRemoteDirectory(now: Date(timeIntervalSince1970: t16Now + 301))
    // 断言 6：远端重建→重新入库（新 UUID≠t16_gone=行已物理 DELETE 证明，非幂等跳）
    let t16NewRow = try c22FetchItemByRemotePath(conn: t16Conn, vault: t16Vault, remotePath: "/t16_root/gone.txt")
    try requireT(t16NewRow != nil && t16NewRow!.objectId != "t16_gone", "[T-16] 远端重建→重新入库新 UUID（reconciliationRowExists 不命中=物理清理到位）")
    // 断言 7：新行 cloudOnly（AD-69③）
    try requireT(t16NewRow?.syncStatus == "cloudOnly", "[T-16] 重建行→cloudOnly（AD-69③）")
    // 断言 8：change_log 'added' 恰 1 条（重建新增事件）
    let t16NewLogs = try c22ChangeLogs(conn: t16Conn, vault: t16Vault, objectId: t16NewRow!.objectId)
    try requireT(t16NewLogs.count == 1 && t16NewLogs[0].changeType == "added", "[T-16] 重建→change_log 'added' 恰 1 条")
    print("✅ [T-16] archive 闭环（deleted 终态行+墓碑协同物理清理+远端重建重新入库）")

    // ── T-17：对抗排序楔死防护——ORDER BY 父先子后+per-dir do-catch 继续（🔴-2 防回归）──
    // 夹具盲区根因（review 🔴-2）：原 T-7 object_id 字母序恰好父先掩盖，stub 无法表达「已删目录列表 throw」。
    // 对抗排序构造：object_id "t17_a_subdir"（子目录）< "t17_z_root"（父目录）倒逼索引顺序——
    // 无 ORDER BY 时子目录先 throw→父目录永不处理→楔死；ORDER BY length(remote_path) ASC 父先子后契约化。
    let t17Vault = "c22_t17"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t17Vault)) }
    let t17Conn = try c22OpenDb(vault: t17Vault)
    defer { t17Conn.close() }
    let t17Now = Date().addingTimeInterval(301).timeIntervalSince1970   // 🟡-3 同款免疫
    try c22InsertItem(conn: t17Conn, vault: t17Vault, objectId: "t17_z_root", parentId: nil,
                      name: "root", isDirectory: true, remotePath: "/t17_z_root",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    try c22InsertItem(conn: t17Conn, vault: t17Vault, objectId: "t17_a_subdir", parentId: "t17_z_root",
                      name: "subdir", isDirectory: true, remotePath: "/t17_z_root/subdir",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    try c22InsertItem(conn: t17Conn, vault: t17Vault, objectId: "t17_b_longer", parentId: "t17_z_root",
                      name: "longer_dir", isDirectory: true, remotePath: "/t17_z_root/longer_dir",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    let t17Service = await c22Service(vault: t17Vault, tmpRoot: root)
    let t17Storage = ReconciliationStorageV2()
    t17Storage.listResponses["/t17_z_root"] = [
        // 父目录列表只有 longer_dir→subdir 缺失=删除候选；longer_dir 在列表=不删
        StorageResource(path: "/t17_z_root/longer_dir", displayName: "longer_dir", isDirectory: true,
                        contentLength: 0, lastModified: nil, etag: nil),
    ]
    t17Storage.listErrorPaths.insert("/t17_z_root/subdir")   // 子目录已删→listDirectory throw（stub 表达）
    t17Storage.listResponses["/t17_z_root/longer_dir"] = [
        // longer_dir 列表有新增 new.txt→证明 per-dir do-catch 继续不阻断后续目录处理
        StorageResource(path: "/t17_z_root/longer_dir/new.txt", displayName: "new.txt", isDirectory: false,
                        contentLength: 1, lastModified: nil, etag: nil),
    ]
    t17Service.configure(storageClient: t17Storage)
    await t17Service.reconcileRemoteDirectory(now: Date(timeIntervalSince1970: t17Now))
    // 断言 1：源码静态锚 ORDER BY length(remote_path) ASC（fetchCleanDirectories 契约化在位证明）
    let t17Src = try String(contentsOf: URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
        .appendingPathComponent("Sources/CloudDriveSync/SyncService+DirectoryReconciliation.swift"), encoding: .utf8)
    try requireT(t17Src.contains("ORDER BY length(remote_path) ASC"), "[T-17] fetchCleanDirectories ORDER BY 父先子后契约化在位")
    // 断言 2：subdir → deleted 终态（父先处理落墓碑，对抗排序证明无楔死）
    try requireT(try c22FetchItem(conn: t17Conn, vault: t17Vault, objectId: "t17_a_subdir")?.syncStatus == "deleted", "[T-17] 对抗排序下父先子后：subdir→deleted 终态落墓碑（无楔死）")
    // 断言 3：墓碑恰 1 条（subdir）
    let t17Tombs = try c22Tombstones(conn: t17Conn, vault: t17Vault)
    try requireT(t17Tombs.count == 1 && t17Tombs[0].objectId == "t17_a_subdir", "[T-17] 墓碑恰 1 条且为 subdir（父目录 pass 产出）")
    // 断言 4：change_log 'deleted' 恰 1 条（subdir）
    let t17DeletedLogs = try c22ChangeLogs(conn: t17Conn, vault: t17Vault).filter { $0.changeType == "deleted" }
    try requireT(t17DeletedLogs.count == 1 && t17DeletedLogs[0].objectId == "t17_a_subdir", "[T-17] change_log 'deleted' 恰 1 条（subdir）")
    // 断言 5：longer_dir 行保持 synced（在父目录列表中=不删）
    try requireT(try c22FetchItem(conn: t17Conn, vault: t17Vault, objectId: "t17_b_longer")?.syncStatus == "synced", "[T-17] longer_dir 在父目录列表中=保持 synced 不删")
    // 断言 6：new.txt 落库（per-dir do-catch 继续不阻断后续目录处理证明）
    let t17NewRow = try c22FetchItemByRemotePath(conn: t17Conn, vault: t17Vault, remotePath: "/t17_z_root/longer_dir/new.txt")
    try requireT(t17NewRow != nil, "[T-17] subdir throw 后 longer_dir 正常处理：new.txt 落库（per-dir 继续不阻断）")
    // 断言 7：new.txt cloudOnly
    try requireT(t17NewRow?.syncStatus == "cloudOnly", "[T-17] new.txt→cloudOnly")
    // 断言 8：lastReconciledAt 更新（successCount=2≥1→节流更新，非全失败作废）
    try requireT(t17Service.lastReconciledAt == Date(timeIntervalSince1970: t17Now), "[T-17] ≥1 目录成功→节流更新（非全失败作废）")
    print("✅ [T-17] 对抗排序楔死防护（ORDER BY 父先子后+per-dir do-catch 继续）")

    // ── T-18：同键第二代目录子孙删除仍写 deleted；同代重复对账不重复写 ──
    // 第一代旧 deleted 不得成为全历史过滤器，否则第二代删除连 syncAnchorExpired 兜底都无法触发。
    let t18Vault = "c22_t18"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t18Vault)) }
    let t18Conn = try c22OpenDb(vault: t18Vault)
    defer { t18Conn.close() }
    let t18Now = Date().addingTimeInterval(301).timeIntervalSince1970
    try c22InsertItem(conn: t18Conn, vault: t18Vault, objectId: "t18_root", parentId: nil,
                      name: "root", isDirectory: true, remotePath: "/t18_root",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    try c22InsertItem(conn: t18Conn, vault: t18Vault, objectId: "t18_subdir", parentId: "t18_root",
                      name: "subdir", isDirectory: true, remotePath: "/t18_root/subdir",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    try c22InsertItem(conn: t18Conn, vault: t18Vault, objectId: "t18_child", parentId: "t18_subdir",
                      name: "child.txt", isDirectory: false, remotePath: "/t18_root/subdir/child.txt",
                      size: 4, etag: "\"e\"", syncStatus: "synced", now: 999_000)
    let t18Service = await c22Service(vault: t18Vault, tmpRoot: root)
    let t18Storage = ReconciliationStorageV2()
    t18Storage.listResponses["/t18_root"] = []
    t18Storage.listResponses["/t18_root/subdir"] = []
    t18Service.configure(storageClient: t18Storage)
    await t18Service.reconcileRemoteDirectory(now: Date(timeIntervalSince1970: t18Now))
    let t18First = try c22ChangeLogs(conn: t18Conn, vault: t18Vault, objectId: "t18_child")
    try requireT(t18First.count == 1 && t18First[0].changeType == "deleted",
                 "[T-18] 第一代目录子孙删除写一条 deleted")

    // Direct 同键重建可没有 added；恢复 clean 行但保留全部历史日志，模拟第二代对象。
    let recreate = try SQLiteStatement(db: try t18Conn.getHandle(), sql: """
        UPDATE sync_items SET sync_status='synced'
        WHERE vault_id=? AND object_id IN ('t18_subdir','t18_child');
        """)
    recreate.bindText(t18Vault, at: 1)
    guard recreate.step() == SQLITE_DONE else {
        throw ReconciliationFailure.assertion("[T-18] recreate fixture UPDATE failed")
    }
    await t18Service.reconcileRemoteDirectory(now: Date(timeIntervalSince1970: t18Now + 301))
    let t18Second = try c22ChangeLogs(conn: t18Conn, vault: t18Vault, objectId: "t18_child")
    try requireT(t18Second.count == 2 && t18Second.allSatisfy { $0.changeType == "deleted" }
                 && t18Second[0].revision < t18Second[1].revision,
                 "[T-18] 同键第二代删除产生新的 deleted revision，不受第一代历史抑制")

    await t18Service.reconcileRemoteDirectory(now: Date(timeIntervalSince1970: t18Now + 602))
    let t18Repeated = try c22ChangeLogs(conn: t18Conn, vault: t18Vault, objectId: "t18_child")
    try requireT(t18Repeated.map(\.revision) == t18Second.map(\.revision),
                 "[T-18] 同一代重复对账零新增删除日志（按实际 clean→deleted 迁移幂等）")
    print("✅ [T-18] 同键多代目录子孙删除可恢复且同代幂等")

    // ── T-15：三相等式横幅（源码断言数==日志实测横幅；历史 impl-notes 的 91 为 T-17 基线）──
    // 本条断言采样值=T-1~T-14+T-16+T-17 的 90 条 + T-18 的 3 条；通过自增后=94。
    try requireT(t15AssertionCount == 93, "[T-15] 计数：既有 90 + T-18 新增 3 == 93（+本条=94==横幅）")
    print("📊 [T-15] REQ001-C.2.2 DirectoryReconciliation 横幅：T-1~T-18 共 \(t15AssertionCount) 条断言")

    // ── T-19：reconcileRemoteDirectory 变更时主动触发 vaultReconciledNotifier，无变更时静默 ──
    let t19Vault = "c22_t19_notify"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t19Vault)) }
    let t19Conn = try c22OpenDb(vault: t19Vault)
    defer { t19Conn.close() }
    try c22InsertItem(conn: t19Conn, vault: t19Vault, objectId: "t19_root", parentId: nil,
                      name: "root", isDirectory: true, remotePath: "/t19_root",
                      size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    let t19Service = await c22Service(vault: t19Vault, tmpRoot: root)
    var t19Notified: [String] = []
    t19Service.vaultReconciledNotifier = { t19Notified.append($0) }
    let t19Storage = ReconciliationStorageV2()
    t19Storage.listResponses["/t19_root"] = [
        StorageResource(path: "/t19_root/new.txt", displayName: "new.txt", isDirectory: false,
                        contentLength: 42, lastModified: Date(timeIntervalSince1970: 1_000), etag: "\"v1\"")
    ]
    t19Service.configure(storageClient: t19Storage)
    let t19Epoch = Date().addingTimeInterval(301)
    await t19Service.reconcileRemoteDirectory(now: t19Epoch)
    try require(t19Notified == [t19Vault], "[T-19] 远端对账发现新增项时必须调用 vaultReconciledNotifier 刷新访达")
    await t19Service.reconcileRemoteDirectory(now: t19Epoch.addingTimeInterval(301))
    try require(t19Notified.count == 1, "[T-19] 远端无新增/修改/删除变更时不得重复刷新访达")
    print("✅ [T-19] 远端对账变更自动触发访达刷新，无变更幂等静默")

    // ── T-20：beginRemoteReconciliation 单飞互斥与节流守卫 ──
    let t20Service = await c22Service(vault: "c22_t20_singleflight", tmpRoot: root)
    defer {
        t20Service.syncDatabase?.close()
        try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: "c22_t20_singleflight"))
    }
    let t20Now = Date(timeIntervalSince1970: 2_000_000)
    try require(t20Service.beginRemoteReconciliation(now: t20Now, throttleSeconds: 300),
                "[T-20] 首次进入远端对账应成功获取单飞锁")
    try require(!t20Service.beginRemoteReconciliation(now: t20Now.addingTimeInterval(600), throttleSeconds: 300),
                "[T-20] 对账进行中必须拒绝并发重入（即使超过节流窗口）")
    t20Service.endRemoteReconciliation(successAt: nil)
    try require(t20Service.beginRemoteReconciliation(now: t20Now.addingTimeInterval(600), throttleSeconds: 300),
                "[T-20] 失败/未成功结束释放锁后，允许重试")
    t20Service.endRemoteReconciliation(successAt: t20Now.addingTimeInterval(600))
    try require(!t20Service.beginRemoteReconciliation(now: t20Now.addingTimeInterval(700), throttleSeconds: 300),
                "[T-20] 成功后 300s 节流窗口内应拒绝再次执行")
    print("✅ [T-20] 远端对账单飞互斥与节流守卫通过")
}

// ══════════════════════════════════════════════════════════════════════════════
// REQ001-C.2.2 夹具集（文件级 private）——T-1~T-15 专用，legacy ReconciliationStorage 保留不动
// ══════════════════════════════════════════════════════════════════════════════

/// 可编程 storage stub（learnings #136：mock 方法=生产实际调用点 grep 实证——
/// 生产调用 listDirectory(path:) 与 exists(path:)；不触碰 remoteFileProbe/delete/move 等远程写）。
private final class ReconciliationStorageV2: StorageClient, @unchecked Sendable {
    var listResponses: [String: [StorageResource]] = [:]
    var listErrorPaths: Set<String> = []
    var existsResponses: [String: Bool] = [:]
    var existsErrorPaths: Set<String> = []

    func listDirectory(path: String) async throws -> [StorageResource] {
        if listErrorPaths.contains(path) { throw ReconciliationFailure.assertion("stub listDirectory throw") }
        return listResponses[path] ?? []
    }
    func exists(path: String) async throws -> Bool {
        if existsErrorPaths.contains(path) { throw ReconciliationFailure.assertion("stub exists throw") }
        return existsResponses[path] ?? false
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        throw ReconciliationFailure.assertion("Unexpected download（detect-only 违例）")
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        throw ReconciliationFailure.assertion("Unexpected upload（远程写零触碰红线）")
    }
    func createDirectory(path: String) async throws {
        throw ReconciliationFailure.assertion("Unexpected createDirectory（远程写零触碰红线）")
    }
    func delete(path: String) async throws {
        throw ReconciliationFailure.assertion("Unexpected delete（远程写零触碰红线）")
    }
    func move(from sourcePath: String, to destinationPath: String) async throws {
        throw ReconciliationFailure.assertion("Unexpected move（远程写零触碰红线）")
    }
}

private struct C22Item {
    let objectId: String
    let parentId: String?
    let name: String
    let isDirectory: Bool
    let size: Int64
    let etag: String?
    let remotePath: String
    let localModifiedAt: Double?
    let remoteModifiedAt: Double?
    let syncStatus: String
    let pinPolicy: String
    let currentGeneration: String?
    let createdAt: Double?
    let updatedAt: Double?
}

private struct C22Tombstone {
    let tombstoneId: String
    let vaultId: String
    let objectId: String
    let lastKnownName: String
    let remotePath: String
    let baseEtag: String?
    let deletedAt: Double
    let remoteConfirmed: Int64
    let recoveryPayloadId: String?
    let retentionUntil: Double
}

private struct C22ChangeLog {
    let revision: Int64
    let objectId: String
    let changeType: String
    let changedAt: Double
}

/// 真 sync_v2.db 夹具（CloudDrivePaths.vaultDirectory 形态=SyncService init openSyncDatabase 同路径，
/// MoveWALRegression:347 范式；ensure 幂等保证 schema）。
private func c22OpenDb(vault: String) throws -> SQLiteConnection {
    let url = CloudDrivePaths.vaultDirectory(for: vault).appendingPathComponent("sync_v2.db")
    let conn = try SyncDatabaseOpener.openSyncDatabase(at: url)
    try SyncDatabaseSchema.ensure(on: conn)
    return conn
}

/// Lets the init-time remote reconciliation task observe the still-unconfigured
/// storage (storageClient == nil → no-op). Without this yield the fire-and-forget
/// init task can race the explicit `reconcileRemoteDirectory(now:)` call and write
/// tombstones with the wall clock instead of the injected reconciliation time.
private func c22Service(vault: String?, tmpRoot: URL) async -> SyncService {
    let label = vault ?? "shared"
    let store = SyncMetadataStore(metadataURL: tmpRoot.appendingPathComponent("c22_meta_\(label).json"), vaultId: vault)
    let queue = OfflineSyncQueue(queueURL: tmpRoot.appendingPathComponent("c22_queue_\(label).db"))
    let service = SyncService(vaultId: vault, metadataStore: store, queue: queue,
                              networkMonitor: ReconciliationNetwork(),
                              automaticallyProcessesQueue: false, notifiesFileProvider: false)
    try? await Task.sleep(nanoseconds: 20_000_000)
    return service
}

private func c22InsertItem(conn: SQLiteConnection, vault: String, objectId: String, parentId: String?,
                           name: String, isDirectory: Bool, remotePath: String,
                           size: Int64, etag: String?, syncStatus: String, now: Double,
                           remoteModifiedAt: Double? = nil, currentGeneration: String? = nil) throws {
    let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
        INSERT INTO sync_items(
            vault_id, object_id, parent_id, name, is_directory, size, etag, remote_path,
            local_modified_at, remote_modified_at, sync_status, pin_policy,
            current_generation, created_at, updated_at)
        VALUES (?,?,?,?,?,?,?,?,?,?,?,?,?,?,?);
        """)
    stmt.bindText(vault, at: 1)
    stmt.bindText(objectId, at: 2)
    stmt.bindOptionalText(parentId, at: 3)
    stmt.bindText(name, at: 4)
    stmt.bindBool(isDirectory, at: 5)
    stmt.bindInt64(size, at: 6)
    stmt.bindOptionalText(etag, at: 7)
    stmt.bindText(remotePath, at: 8)
    stmt.bindDouble(now, at: 9)
    stmt.bindOptionalDouble(remoteModifiedAt, at: 10)
    stmt.bindText(syncStatus, at: 11)
    stmt.bindText("automatic", at: 12)
    stmt.bindOptionalText(currentGeneration, at: 13)
    stmt.bindDouble(now, at: 14)
    stmt.bindDouble(now, at: 15)
    guard stmt.step() == SQLITE_DONE else {
        throw ReconciliationFailure.assertion("c22InsertItem step failed for \(objectId)")
    }
}

private func c22Row(from stmt: SQLiteStatement) -> C22Item {
    C22Item(
        objectId: stmt.columnText(at: 0),
        parentId: stmt.columnOptionalText(at: 1),
        name: stmt.columnText(at: 2),
        isDirectory: stmt.columnInt64(at: 3) != 0,
        size: stmt.columnInt64(at: 4),
        etag: stmt.columnOptionalText(at: 5),
        remotePath: stmt.columnText(at: 6),
        localModifiedAt: stmt.columnOptionalDouble(at: 7),
        remoteModifiedAt: stmt.columnOptionalDouble(at: 8),
        syncStatus: stmt.columnText(at: 9),
        pinPolicy: stmt.columnText(at: 10),
        currentGeneration: stmt.columnOptionalText(at: 11),
        createdAt: stmt.columnOptionalDouble(at: 12),
        updatedAt: stmt.columnOptionalDouble(at: 13)
    )
}

private let c22SelectColumns = """
    object_id, parent_id, name, is_directory, size, etag, remote_path,
    local_modified_at, remote_modified_at, sync_status, pin_policy,
    current_generation, created_at, updated_at
    """

private func c22FetchItem(conn: SQLiteConnection, vault: String, objectId: String) throws -> C22Item? {
    let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
        SELECT \(c22SelectColumns) FROM sync_items
        WHERE vault_id = ? AND object_id = ? LIMIT 1;
        """)
    stmt.bindText(vault, at: 1)
    stmt.bindText(objectId, at: 2)
    guard stmt.step() == SQLITE_ROW else { return nil }
    return c22Row(from: stmt)
}

private func c22FetchItemByRemotePath(conn: SQLiteConnection, vault: String, remotePath: String) throws -> C22Item? {
    let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
        SELECT \(c22SelectColumns) FROM sync_items
        WHERE vault_id = ? AND remote_path = ? LIMIT 1;
        """)
    stmt.bindText(vault, at: 1)
    stmt.bindText(remotePath, at: 2)
    guard stmt.step() == SQLITE_ROW else { return nil }
    return c22Row(from: stmt)
}

private func c22ItemCount(conn: SQLiteConnection, vault: String) throws -> Int {
    let stmt = try SQLiteStatement(db: try conn.getHandle(), sql:
        "SELECT COUNT(*) FROM sync_items WHERE vault_id = ?;")
    stmt.bindText(vault, at: 1)
    guard stmt.step() == SQLITE_ROW else { return 0 }
    return Int(stmt.columnInt64(at: 0))
}

private func c22Tombstones(conn: SQLiteConnection, vault: String) throws -> [C22Tombstone] {
    let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
        SELECT tombstone_id, vault_id, object_id, last_known_name, remote_path,
               base_etag, deleted_at, remote_confirmed, recovery_payload_id, retention_until
        FROM sync_tombstones WHERE vault_id = ? ORDER BY tombstone_id;
        """)
    stmt.bindText(vault, at: 1)
    var rows: [C22Tombstone] = []
    while stmt.step() == SQLITE_ROW {
        rows.append(C22Tombstone(
            tombstoneId: stmt.columnText(at: 0),
            vaultId: stmt.columnText(at: 1),
            objectId: stmt.columnText(at: 2),
            lastKnownName: stmt.columnText(at: 3),
            remotePath: stmt.columnText(at: 4),
            baseEtag: stmt.columnOptionalText(at: 5),
            deletedAt: stmt.columnOptionalDouble(at: 6) ?? 0,
            remoteConfirmed: stmt.columnInt64(at: 7),
            recoveryPayloadId: stmt.columnOptionalText(at: 8),
            retentionUntil: stmt.columnOptionalDouble(at: 9) ?? 0
        ))
    }
    return rows
}

private func c22ChangeLogs(conn: SQLiteConnection, vault: String, objectId: String? = nil) throws -> [C22ChangeLog] {
    let sql: String
    if objectId != nil {
        sql = """
            SELECT revision, object_id, change_type, changed_at FROM sync_change_log
            WHERE vault_id = ? AND object_id = ? ORDER BY revision;
            """
    } else {
        sql = """
            SELECT revision, object_id, change_type, changed_at FROM sync_change_log
            WHERE vault_id = ? ORDER BY revision;
            """
    }
    let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: sql)
    stmt.bindText(vault, at: 1)
    if let objectId { stmt.bindText(objectId, at: 2) }
    var rows: [C22ChangeLog] = []
    while stmt.step() == SQLITE_ROW {
        rows.append(C22ChangeLog(
            revision: stmt.columnInt64(at: 0),
            objectId: stmt.columnText(at: 1),
            changeType: stmt.columnText(at: 2),
            changedAt: stmt.columnOptionalDouble(at: 3) ?? 0
        ))
    }
    return rows
}

/// idx_change_log_rev 消费谓词形态（vault_id + revision > anchor）——enumerateChanges 回放依据。
private func c22ChangeLogsAfterRevision(conn: SQLiteConnection, vault: String, afterRevision: Int64) throws -> [C22ChangeLog] {
    let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
        SELECT revision, object_id, change_type, changed_at FROM sync_change_log
        WHERE vault_id = ? AND revision > ? ORDER BY revision;
        """)
    stmt.bindText(vault, at: 1)
    stmt.bindInt64(afterRevision, at: 2)
    var rows: [C22ChangeLog] = []
    while stmt.step() == SQLITE_ROW {
        rows.append(C22ChangeLog(
            revision: stmt.columnInt64(at: 0),
            objectId: stmt.columnText(at: 1),
            changeType: stmt.columnText(at: 2),
            changedAt: stmt.columnOptionalDouble(at: 3) ?? 0
        ))
    }
    return rows
}


// Actual scheduler test: first accepted mkdir must complete before optional
// remote enumeration; a canceled short session must not suppress another
// vault, and a continuous batch must not indefinitely starve maintenance.
private final class WorkPriorityStorage: StorageClient,@unchecked Sendable {
    private let guardLock=NSLock()
    private var recorded:[String]=[]
    let blockEnumeration:Bool
    init(blockEnumeration:Bool=false){self.blockEnumeration=blockEnumeration}
    private func record(_ e:String){guardLock.withLock{recorded.append(e)}}
    func events()->[String]{guardLock.withLock{recorded}}
    func listDirectory(path:String) async throws -> [StorageResource] {
        record("scan:"+path)
        if blockEnumeration { try await Task.sleep(nanoseconds:60_000_000_000) }
        return []
    }
    func createDirectory(path:String) async throws {record("write:"+path)}
    func uploadFile(localURL:URL,to remotePath:String,progress:@escaping (Double)->Void) async throws {throw ReconciliationFailure.assertion("Unexpected upload")}
    func downloadFile(path:String,to destinationURL:URL,progress:@escaping (Double)->Void) async throws {throw ReconciliationFailure.assertion("Unexpected download")}
    func delete(path:String) async throws {throw ReconciliationFailure.assertion("Unexpected delete")}
    func move(from sourcePath:String,to destinationPath:String) async throws {throw ReconciliationFailure.assertion("Unexpected MOVE")}
    func exists(path:String) async throws -> Bool {true}
}

private func runAcceptedWorkPriorityRegression() async throws {
    func expect(_ p:Bool,_ message:String)throws{if !p{throw ReconciliationFailure.assertion(message)}}
    let root=FileManager.default.temporaryDirectory.appendingPathComponent("work-first-"+UUID().uuidString)
    try FileManager.default.createDirectory(at:root,withIntermediateDirectories:true)
    defer{try? FileManager.default.removeItem(at:root)}
    func fixture(_ label:String,count:Int,block:Bool) async throws -> (SyncService,WorkPriorityStorage,String) {
        let vid="work-priority-"+label+"-"+UUID().uuidString
        let db=try c22OpenDb(vault:vid)
        defer{db.close()}
        try c22InsertItem(conn:db,vault:vid,objectId:"scan-root",parentId:nil,name:"scan",isDirectory:true,
                          remotePath:"/scan",size:0,etag:nil,syncStatus:"synced",now:Date().timeIntervalSince1970)
        let service=await c22Service(vault:vid,tmpRoot:root)
        let storage=WorkPriorityStorage(blockEnumeration:block)
        service.configure(storageClient:storage)
        for i in 0..<count {
            try service.enqueuePersistent(.createDirectory(directoryId:"dir-"+String(i),name:"dir-"+String(i),
                parentId:"ROOT",remotePath:"/new-"+String(i)),startProcessing:false)
        }
        return(service,storage,vid)
    }
    // Production entry with a short-lived session whose scan stalls. The
    // sole accepted write must already be confirmed when enumeration starts.
    let (a,sa,va)=try await fixture("short",count:1,block:true)
    defer{a.pauseSyncQueue();try? FileManager.default.removeItem(at:CloudDrivePaths.vaultDirectory(for:va))}
    let work=Task{await a.processPendingOperations()}
    for _ in 0..<100 {
        if sa.events().contains("scan:/scan"){break}
        try await Task.sleep(nanoseconds:50_000_000)
    }
    try expect(sa.events().first=="write:/new-0" && sa.events().contains("scan:/scan") && a.queue.getCount()==0,
        "Accepted write must be durably confirmed before a stalled optional scan")
    // Independent vault cannot be starved by an earlier vault's blocked scan.
    let (b,sb,vb)=try await fixture("other",count:6,block:false)
    defer{b.pauseSyncQueue();try? FileManager.default.removeItem(at:CloudDrivePaths.vaultDirectory(for:vb))}
    await b.processPendingOperations()
    let events=sb.events()
    let writes=events.filter{$0.hasPrefix("write:")}
    guard let scan=events.firstIndex(of:"scan:/scan"), let lastWrite=events.lastIndex(where:{$0.hasPrefix("write:")}) else{
        a.pauseSyncQueue();throw ReconciliationFailure.assertion("Continuous writes must yield to bounded reconciliation")
    }
    try expect(events.first?.hasPrefix("write:")==true && scan<lastWrite && writes.count==6 && b.queue.getCount()==0,
        "Bounded write-first batch must run maintenance before final continuous write; other vault remains independent")
    a.pauseSyncQueue()
    await work.value
    try expect(a.queue.getCount()==0 && sa.events().filter{$0.hasPrefix("write:")}.count==1 && a.lastReconciledAt==nil,
        "Cancellation of optional maintenance cannot replay prior confirmed write or claim scan success")
    print("✅ Accepted work priority: first durable write before optional scan, short-session cancellation, independent vault and bounded reconciliation passed")
}
