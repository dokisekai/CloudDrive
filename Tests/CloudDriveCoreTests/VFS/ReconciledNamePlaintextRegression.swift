import Foundation
import SQLite3
@testable import CloudDriveSync
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence

// ══════════════════════════════════════════════════════════════════════════════
// DEF-183 接力——补测试套件：reconciled name 明文双形态匹配回归
// ══════════════════════════════════════════════════════════════════════════════
// 被测源码：SyncService+DirectoryReconciliation.swift :243 matcher 双形态匹配
//   ①密文态 row.name（sync_v2.db 原值）—— matcher(row.remotePath, row.name, ...)
//   ②明文态 metadataStore.getMetadataPersistent(fileId:).name —— matcher(row.remotePath, plaintextName, ...)
//   任一命中即豁免删除（continue 跳过 exists 二次确认+墓碑）。
//   明文源缺失/同名→退回密文态单匹配=现状行为，不劣化（fail-safe）。
//
// 形态选择：T-1~T-3 全运行时。
// 理由：前棒已落双形态 matcher（:243-256），夹具成本可控——SyncMetadataStore /
// SQLiteStatement / SyncDatabaseSchema / CloudDrivePaths.vaultDirectory 均公开 API，
// 自建 stub+DB helper ~150 行（同 DirectoryReconciliationRegression c22 范式，但
// c22 helpers file-private 不可复用，故独立自建）。运行时三例覆盖：
//   T-1 双形态命中（密文 row.name 不匹配 + 明文 metadataStore.name 匹配→豁免）
//   T-2 非加密路径直接命中（明文 row.name 一次匹配→豁免，回归守卫）
//   T-3 双形态均不匹配→删除+墓碑（防 matcher 过度匹配）
// 回归价值优于静态锚（行为级而非文本级），夹具纪律对齐 learnings #60（vaultId
// `def183_` 前缀键空间隔离 / 真 sync_v2.db / defer 清理）。
// ══════════════════════════════════════════════════════════════════════════════

private enum Def183Failure: Error { case assertion(String) }

/// 网络监听 stub（同 ReconciliationNetwork 范式，file-private 独立实例）。
private final class Def183Network: NetworkMonitorServiceProtocol, @unchecked Sendable {
    let currentStatus: NetworkStatus = .online
    let isOnline = true
    func startMonitoring() {}
    func stopMonitoring() {}
    func onStatusChanged(_ handler: @escaping @Sendable (NetworkStatus) -> Void) {}
}

/// 可编程 storage stub（detect-only：listDirectory + exists；远程写零触碰红线）。
/// 生产对账链路仅调用 listDirectory(path:) 与 exists(path:)（learnings #136 实证）。
private final class Def183Storage: StorageClient, @unchecked Sendable {
    var listResponses: [String: [StorageResource]] = [:]
    var existsResponses: [String: Bool] = [:]

    func listDirectory(path: String) async throws -> [StorageResource] {
        listResponses[path] ?? []
    }
    func exists(path: String) async throws -> Bool {
        existsResponses[path] ?? false
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        throw Def183Failure.assertion("Unexpected download（detect-only 违例）")
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        throw Def183Failure.assertion("Unexpected upload（远程写零触碰红线）")
    }
    func createDirectory(path: String) async throws {
        throw Def183Failure.assertion("Unexpected createDirectory（远程写零触碰红线）")
    }
    func delete(path: String) async throws {
        throw Def183Failure.assertion("Unexpected delete（远程写零触碰红线）")
    }
    func move(from sourcePath: String, to destinationPath: String) async throws {
        throw Def183Failure.assertion("Unexpected move（远程写零触碰红线）")
    }
}

// ── DB 夹具 helper（file-private，c22 helpers 不可复用故独立自建）──────────────

private struct Def183Item {
    let objectId: String
    let name: String
    let syncStatus: String
}

private struct Def183Tombstone {
    let objectId: String
    let remoteConfirmed: Int64
}

/// 真 sync_v2.db 夹具（CloudDrivePaths.vaultDirectory 形态=SyncService init openSyncDatabase
/// 同路径，c22OpenDb / MoveWALRegression:347 范式；ensure 幂等保证 schema）。
private func def183OpenDb(vault: String) throws -> SQLiteConnection {
    let url = CloudDrivePaths.vaultDirectory(for: vault).appendingPathComponent("sync_v2.db")
    let conn = try SyncDatabaseOpener.openSyncDatabase(at: url)
    try SyncDatabaseSchema.ensure(on: conn)
    return conn
}

/// vault-scoped SyncService（metadataStore 注入=matcher :252 同实例消费源；
/// automaticallyProcessesQueue=false / notifiesFileProvider=false 隔离副作用）。
private func def183Service(vault: String, tmpRoot: URL) -> SyncService {
    let store = SyncMetadataStore(metadataURL: tmpRoot.appendingPathComponent("def183_meta_\(vault).json"), vaultId: vault)
    let queue = OfflineSyncQueue(queueURL: tmpRoot.appendingPathComponent("def183_queue_\(vault).db"))
    return SyncService(vaultId: vault, metadataStore: store, queue: queue,
                       networkMonitor: Def183Network(),
                       automaticallyProcessesQueue: false, notifiesFileProvider: false)
}

private func def183InsertItem(conn: SQLiteConnection, vault: String, objectId: String, parentId: String?,
                              name: String, isDirectory: Bool, remotePath: String,
                              size: Int64, etag: String?, syncStatus: String, now: Double) throws {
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
    stmt.bindNull(at: 10)                              // remote_modified_at=NULL
    stmt.bindText(syncStatus, at: 11)
    stmt.bindText("automatic", at: 12)
    stmt.bindNull(at: 13)                              // current_generation=NULL
    stmt.bindDouble(now, at: 14)
    stmt.bindDouble(now, at: 15)
    guard stmt.step() == SQLITE_DONE else {
        throw Def183Failure.assertion("def183InsertItem step failed for \(objectId)")
    }
}

private func def183FetchItem(conn: SQLiteConnection, vault: String, objectId: String) throws -> Def183Item? {
    let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
        SELECT object_id, name, sync_status FROM sync_items
        WHERE vault_id = ? AND object_id = ? LIMIT 1;
        """)
    stmt.bindText(vault, at: 1)
    stmt.bindText(objectId, at: 2)
    guard stmt.step() == SQLITE_ROW else { return nil }
    return Def183Item(objectId: stmt.columnText(at: 0),
                      name: stmt.columnText(at: 1),
                      syncStatus: stmt.columnText(at: 2))
}

private func def183Tombstones(conn: SQLiteConnection, vault: String) throws -> [Def183Tombstone] {
    let stmt = try SQLiteStatement(db: try conn.getHandle(), sql: """
        SELECT object_id, remote_confirmed FROM sync_tombstones
        WHERE vault_id = ? ORDER BY tombstone_id;
        """)
    stmt.bindText(vault, at: 1)
    var rows: [Def183Tombstone] = []
    while stmt.step() == SQLITE_ROW {
        rows.append(Def183Tombstone(objectId: stmt.columnText(at: 0),
                                    remoteConfirmed: stmt.columnInt64(at: 1)))
    }
    return rows
}

// ══════════════════════════════════════════════════════════════════════════════
// 测试入口（不注册 main.swift——编排者统一插行）
// ══════════════════════════════════════════════════════════════════════════════

func runReconciledNamePlaintextRegressionTests() async throws {
    func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw Def183Failure.assertion(message) }
    }

    let tmpRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("def183-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: tmpRoot) }
    try FileManager.default.createDirectory(at: tmpRoot, withIntermediateDirectories: true)

    // 🟡-3 竞态免疫（AD-108⑥）：epoch=Date()+301——init Task 若在 configure 后被调度会以
    // 真实 Date() 执行并污染 lastReconciledAt；+301 保证 now-last>=301 确定性穿透 300s 节流。
    let epoch = Date().addingTimeInterval(301)

    // ── T-1：密文 sync_items.name + 明文 metadataStore.name 匹配忽略规则 → 无墓碑、保持 synced ──
    // 加密 vault 主链场景：sync_items.name=密文态（对账链路无 CryptomatorFormat 实例，child.displayName
    // 密文透传落库），明文 ignore 规则匹配不到密文名→第一形态 matcher 不命中；
    // metadataStore.name=明文态（VFS 枚举侧 cryptomatorFormat 解密后落 legacy 元数据存储）→第二形态命中→豁免。
    let t1Vault = "def183_t1"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t1Vault)) }
    let t1Conn = try def183OpenDb(vault: t1Vault)
    defer { t1Conn.close() }
    try def183InsertItem(conn: t1Conn, vault: t1Vault, objectId: "t1_root", parentId: nil,
                         name: "root", isDirectory: true, remotePath: "/t1_root",
                         size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    // 密文态 name（模拟 Cryptomator 密文文件名，不含明文 "secret.tmp" 子串→第一形态不命中）
    try def183InsertItem(conn: t1Conn, vault: t1Vault, objectId: "t1_file", parentId: "t1_root",
                         name: "A7B9C3D4E5F6ciphername", isDirectory: false,
                         remotePath: "/t1_root/A7B9C3D4E5F6ciphername",
                         size: 10, etag: "\"t1-e\"", syncStatus: "synced", now: 999_000)
    let t1Service = def183Service(vault: t1Vault, tmpRoot: tmpRoot)
    // 明文态 metadataStore 注入：fileId=object_id（matcher :252 getMetadataPersistent(fileId: row.objectId) 消费源）
    try t1Service.metadataStore.updateMetadataPersistent(
        FileMetadata(fileId: "t1_file", name: "secret.tmp", parentId: "t1_root",
                     isDirectory: false, syncStatus: .synced))
    // matcher 注入点（T-12 范式：前置先于 configure，防 init Task 调度窗口 matcher==nil）
    t1Service.ignoreRuleMatcher = { _, name, _, _ in name == "secret.tmp" }
    let t1Storage = Def183Storage()
    t1Storage.listResponses["/t1_root"] = []  // 列表缺口 → t1_file 为删除候选
    t1Service.configure(storageClient: t1Storage)
    await t1Service.reconcileRemoteDirectory(now: epoch)
    try require(try def183Tombstones(conn: t1Conn, vault: t1Vault).isEmpty,
                "[T-1] 双形态命中（密文不匹配+明文匹配）→ 零墓碑（豁免删除）")
    try require(try def183FetchItem(conn: t1Conn, vault: t1Vault, objectId: "t1_file")?.syncStatus == "synced",
                "[T-1] 行保持 synced（豁免不误伤）")
    print("✅ [T-1] 密文 row.name + 明文 metadataStore.name 双形态命中→豁免删除")

    // ── T-2：明文 sync_items.name 直接匹配忽略规则（非加密路径回归守卫）──
    // 非加密后端场景：sync_items.name=明文态，第一形态 matcher 一次命中即豁免（continue），
    // 第二形态不触发（plaintextName==row.name 守卫短路 / 或 metadataStore 无条目→nil）。
    let t2Vault = "def183_t2"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t2Vault)) }
    let t2Conn = try def183OpenDb(vault: t2Vault)
    defer { t2Conn.close() }
    try def183InsertItem(conn: t2Conn, vault: t2Vault, objectId: "t2_root", parentId: nil,
                         name: "root", isDirectory: true, remotePath: "/t2_root",
                         size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    // 明文态 name 直接匹配忽略规则（非加密路径）
    try def183InsertItem(conn: t2Conn, vault: t2Vault, objectId: "t2_file", parentId: "t2_root",
                         name: "secret.tmp", isDirectory: false,
                         remotePath: "/t2_root/secret.tmp",
                         size: 10, etag: "\"t2-e\"", syncStatus: "synced", now: 999_000)
    let t2Service = def183Service(vault: t2Vault, tmpRoot: tmpRoot)
    // 故意不注入 metadataStore 明文条目→验证第一形态独立命中（回归守卫：非加密路径不依赖第二形态）
    t2Service.ignoreRuleMatcher = { _, name, _, _ in name == "secret.tmp" }
    let t2Storage = Def183Storage()
    t2Storage.listResponses["/t2_root"] = []  // 列表缺口 → t2_file 为删除候选
    t2Service.configure(storageClient: t2Storage)
    await t2Service.reconcileRemoteDirectory(now: epoch)
    try require(try def183Tombstones(conn: t2Conn, vault: t2Vault).isEmpty,
                "[T-2] 明文 row.name 第一形态直接命中→零墓碑（非加密路径回归守卫）")
    try require(try def183FetchItem(conn: t2Conn, vault: t2Vault, objectId: "t2_file")?.syncStatus == "synced",
                "[T-2] 行保持 synced")
    print("✅ [T-2] 明文 sync_items.name 直接匹配忽略规则（非加密路径回归守卫）")

    // ── T-3：双形态均不匹配 → 文件删除+墓碑（防 matcher 过度匹配）──
    // 密文 row.name 不匹配 + 明文 metadataStore.name 也不匹配 → 两形态 matcher 均返回 false →
    // 不豁免 → exists 二次确认（false=远端已删）→ 删除落库+墓碑。
    // 守卫 matcher 不会因「有 metadataStore 条目」就过度豁免（防 false-positive）。
    let t3Vault = "def183_t3"
    defer { try? FileManager.default.removeItem(at: CloudDrivePaths.vaultDirectory(for: t3Vault)) }
    let t3Conn = try def183OpenDb(vault: t3Vault)
    defer { t3Conn.close() }
    try def183InsertItem(conn: t3Conn, vault: t3Vault, objectId: "t3_root", parentId: nil,
                         name: "root", isDirectory: true, remotePath: "/t3_root",
                         size: 0, etag: nil, syncStatus: "synced", now: 999_000)
    // 密文态 name（不匹配 ignore 规则 "secret.tmp"）
    try def183InsertItem(conn: t3Conn, vault: t3Vault, objectId: "t3_file", parentId: "t3_root",
                         name: "X9Y8Z7cipherblob", isDirectory: false,
                         remotePath: "/t3_root/X9Y8Z7cipherblob",
                         size: 10, etag: "\"t3-e\"", syncStatus: "synced", now: 999_000)
    let t3Service = def183Service(vault: t3Vault, tmpRoot: tmpRoot)
    // 明文态 metadataStore 注入（plaintextName != row.name → 第二形态被触发，但也不匹配→不豁免）
    try t3Service.metadataStore.updateMetadataPersistent(
        FileMetadata(fileId: "t3_file", name: "normal_plain.dat", parentId: "t3_root",
                     isDirectory: false, syncStatus: .synced))
    t3Service.ignoreRuleMatcher = { _, name, _, _ in name == "secret.tmp" }  // 只匹配 secret.tmp
    let t3Storage = Def183Storage()
    t3Storage.listResponses["/t3_root"] = []  // 列表缺口 → t3_file 为删除候选
    // exists 默认 false → 确认远端已删 → 删除落库
    t3Service.configure(storageClient: t3Storage)
    await t3Service.reconcileRemoteDirectory(now: epoch)
    let t3Tombs = try def183Tombstones(conn: t3Conn, vault: t3Vault)
    try require(t3Tombs.count == 1 && t3Tombs[0].objectId == "t3_file",
                "[T-3] 双形态均不匹配→墓碑恰 1 条且 objectId 匹配（防 matcher 过度匹配）")
    try require(try def183FetchItem(conn: t3Conn, vault: t3Vault, objectId: "t3_file")?.syncStatus == "deleted",
                "[T-3] 行→deleted 终态（远端确认删除）")
    print("✅ [T-3] 双形态均不匹配→文件删除+墓碑（防 matcher 过度匹配）")

    print("📊 [DEF-183] ReconciledNamePlaintext 横幅：T-1~T-3 共 3 组断言全绿")
}
