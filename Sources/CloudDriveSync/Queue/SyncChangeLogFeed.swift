//
//  SyncChangeLogFeed.swift
//  CloudDriveSync
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-C.2.1.4「枚举 anchor 生成与变更对齐」——sync_change_log revision 消费 feed。
//  anchor=v2:<revision>，值域=sync_change_log MAX(revision) 轴（vault 作用域，AD-106 R-1/R-3）。
//  消费谓词 WHERE vault_id=? AND revision>? ORDER BY revision（命中 idx_change_log_rev，
//  AUTOINCREMENT 单调不复用，空洞免疫）。spec §3 表 6 DDL 唯一共享面（AD-106 R-6）。
//
//  AD-106 七裁锚点：
//  R-1 anchor 形态=v2:<revision> MAX 轴持久化（SQLite 天然连续性，state.json 轴退出 anchor 职责）。
//  R-2 一次性切换：v1/无法解析 anchor→parseAnchor nil→调用方抛 syncAnchorExpired（系统全量兜底）。
//      收编 C.2.1.3 gate 🟢-1：feed 不加 useSyncV2Scheduling 门控（FP 系统驱动回调无调度旗标语义）。
//  R-3「一致」=anchor 值域==MAX(revision) 轴+空洞免疫+禁倒退不变量（newAnchor=max(after,vaultMax)）。
//  R-4 删除身份保守失效：当前五列日志不含事件期 stable_id，同键删除重建/多代重建
//      及 Direct 未写 added 路径均无法安全反查旧 FP ID；原始扫描窗口出现 deleted 即抛
//      deletionIdentityUnavailable，由 Enumerator 映射 syncAnchorExpired 做系统全量恢复。
//

import Foundation
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport

/// sync_change_log revision feed 错误（v2 anchor 消费前置守卫）。
public enum SyncChangeLogFeedError: Error {
    /// v1/垃圾/负数 anchor——调用方（Enumerator）映射 syncAnchorExpired（T-7）。
    case invalidAnchor
    /// db 不可达/未配置 vault——禁静默伪造 revision（T-11）。
    case vaultUnconfigured
    /// 五列历史日志没有删除事件期 stable_id；禁止用当前同键对象身份反查旧删除。
    case deletionIdentityUnavailable
    /// added/updated 事件缺少 sync_items 权威行，无法证明容器归属与可交付性。
    case syncItemMissing
}

/// sync_change_log 消费 feed（vault-scoped，构造器接 syncDatabase/vaultId——SyncEnumerationWriter 同模式）。
/// 只读消费方：零 DDL 变更、零 WAL/payload/租约触碰（分析 §3 红线）。
public struct SyncChangeLogFeed {
    public let syncDatabase: SQLiteConnection
    public let vaultId: String

    public init(syncDatabase: SQLiteConnection, vaultId: String) {
        self.syncDatabase = syncDatabase
        self.vaultId = vaultId
    }

    // MARK: - 容器哨兵（AD-106 R-4 归属语义）

    /// 根容器哨兵：Enumerator rootContainer→"ROOT"（:65 先例）；sync_items.parent_id IS NULL 对应
    /// （SyncEnumerationWriter resolveParentId 归一先例）。
    public static let rootContainerSentinel = "ROOT"
    /// workingSet 哨兵：合成全 vault 视图，不做 parent 归属过滤（对齐旧 state.changes workingSet 行为）。
    public static let workingSetContainerSentinel = "WORKING_SET"

    // MARK: - v2 anchor 发射/解析（T-1 往返）

    /// 解析 v2:<revision> anchor。v1 旧格式/垃圾字节/负数→nil（fail-closed，T-7）。
    public static func parseAnchor(_ data: Data) -> Int64? {
        guard let string = String(data: data, encoding: .utf8), string.hasPrefix("v2:") else { return nil }
        guard let revision = Int64(string.dropFirst(3)), revision >= 0 else { return nil }
        return revision
    }

    /// v2 anchor 发射点（单一格式源——StateStore.anchorV2 经此生成，T-12 静态锚）。
    public static func makeAnchorData(_ revision: Int64) -> Data {
        Data("v2:\(revision)".utf8)
    }

    // MARK: - 消费批次

    public struct ChangeBatch {
        /// added/updated 合流 object_id（已折叠+容器归属过滤），排序确定性输出。
        public var updated: [String]
        /// 含跨父 move 在当前容器上的 move-out 投影；它不是对象级真实删除。
        /// 原始 deleted 仍使窗口 fail-closed，未来可在携带事件期稳定身份后精确交付。
        public var deleted: [String]
        /// 禁倒退不变量：newAnchor=max(after,vaultMax)（T-3）。
        public var newAnchor: Int64
    }

    /// MAX(revision) 轴读取（空表→0=T-8 起源 v2:0）。索引 idx_change_log_rev 命中，轻量非阻塞（appex DoD）。
    public func currentRevision() throws -> Int64 {
        try readCurrentRevision(handle: syncDatabase.getHandle())
    }

    private func readCurrentRevision(handle: OpaquePointer) throws -> Int64 {
        let stmt = try SQLiteStatement(db: handle, sql: """
            SELECT MAX(revision) FROM sync_change_log WHERE vault_id=?;
            """)
        stmt.bindText(vaultId, at: 1)
        let code = stmt.step()
        guard code == SQLiteStatement.rowCode else {
            throw SyncError.operationFailed("Change log MAX query failed (SQLite \(code))")
        }
        return stmt.columnOptionalInt64(at: 0) ?? 0
    }

    /// revision>after 区间消费（单读事务内含 MAX 查询=T-3 不变量）。
    ///
    /// 折叠：普通 added/updated 仍按 object_id 后写覆盖。任何原始 deleted 都在折叠、
    /// 容器过滤和 anchor 推进之前失效：删除后同键重建可能更换稳定身份，且部分 Direct
    /// 路径没有 added 事件，当前映射无法证明旧删除属于哪一代对象。
    /// 容器归属：added/updated 行缺失→syncItemMissing，整批失效由调用方重枚举。
    public func changes(container: String, after: Int64) throws -> ChangeBatch {
        try syncDatabase.withTransaction {
            let handle = try syncDatabase.getHandle()
            let stmt = try SQLiteStatement(db: handle, sql: """
                SELECT c.revision, c.object_id, c.change_type, c.old_parent_id,
                       s.parent_id, (s.object_id IS NOT NULL)
                FROM sync_change_log c
                LEFT JOIN sync_items s ON s.vault_id = c.vault_id AND s.object_id = c.object_id
                WHERE c.vault_id = ? AND c.revision > ?
                ORDER BY c.revision;
                """)
            stmt.bindText(vaultId, at: 1)
            stmt.bindInt64(after, at: 2)

            var folded: [String: (revision: Int64, type: String, parentId: String?, itemExists: Bool)] = [:]
            var moveOutParents: [String: Set<String>] = [:]
            var hasMissingUpdatedItem = false
            while true {
                let code = stmt.step()
                if code == SQLiteStatement.doneCode { break }
                guard code == SQLiteStatement.rowCode else {
                    throw SyncError.operationFailed("Change log scan failed (SQLite \(code))")
                }
                let revision = stmt.columnInt64(at: 0)
                let objectId = stmt.columnText(at: 1)
                let changeType = stmt.columnText(at: 2)
                let oldParentId = stmt.columnOptionalText(at: 3)
                let parentId = stmt.columnOptionalText(at: 4)
                let itemExists = stmt.columnBool(at: 5)
                if changeType == "deleted" {
                    throw SyncChangeLogFeedError.deletionIdentityUnavailable
                }
                if (changeType == "added" || changeType == "updated") && !itemExists {
                    hasMissingUpdatedItem = true
                }
                if let oldParentId, (changeType == "added" || changeType == "updated") {
                    moveOutParents[objectId, default: []].insert(oldParentId)
                }
                // 折叠：ORDER BY revision ASC 遍历，后写覆盖=max revision 语义（T-4）。
                // Move-out containers are accumulated independently: last-write-wins
                // must not erase A from an A→B→C sequence in the same anchor window.
                folded[objectId] = (revision: revision, type: changeType, parentId: parentId, itemExists: itemExists)
            }
            // 任意 added/updated 缺行都使整批失效；deleted 仍在扫描期优先保持专门语义。
            guard !hasMissingUpdatedItem else { throw SyncChangeLogFeedError.syncItemMissing }

            var updated: [String] = []
            var deleted: [String] = []
            for (objectId, row) in folded {
                switch row.type {
                case "added", "updated":
                    guard row.itemExists else { throw SyncChangeLogFeedError.syncItemMissing }
                    if container == SyncChangeLogFeed.workingSetContainerSentinel {
                        updated.append(objectId)
                    } else if SyncChangeLogFeed.matchesContainer(row.parentId, container: container) {
                        updated.append(objectId)
                    } else if moveOutParents[objectId]?.contains(container) == true {
                        // A container move-out is not an object deletion. It exists
                        // only in this projected batch and never enters the raw log.
                        deleted.append(objectId)
                    }
                case "deleted":
                    if !row.itemExists {
                        // 物理清理行超投全部活跃 container（didDelete 对未知 id 无害=系统忽略，R-4A）
                        deleted.append(objectId)
                    } else if container == SyncChangeLogFeed.workingSetContainerSentinel
                        || SyncChangeLogFeed.matchesContainer(row.parentId, container: container) {
                        deleted.append(objectId)
                    }
                default:
                    // 词表 fail-closed：未知 change_type 跳过+日志，其他行正常交付（T-10）
                    Logger.shared.warning(.sync, "change_log unknown change_type='\(row.type)' object=\(objectId) skipped (fail-closed)")
                }
            }

            // 禁倒退不变量：newAnchor=max(after,vaultMax)（T-3 单读事务一致性）
            let vaultMax = try readCurrentRevision(handle: handle)

            return ChangeBatch(
                updated: updated.sorted(),
                deleted: deleted.sorted(),
                newAnchor: max(after, vaultMax))
        }
    }

    /// ROOT 哨兵↔parent_id IS NULL；否则 parent_id==container（Writer resolveParentId 归一先例）。
    private static func matchesContainer(_ parentId: String?, container: String) -> Bool {
        if container == rootContainerSentinel { return parentId == nil }
        return parentId == container
    }
}
