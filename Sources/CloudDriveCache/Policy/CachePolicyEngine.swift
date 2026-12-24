//
//  CachePolicyEngine.swift
//  CloudDriveCache
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  缓存淘汰评分与策略计算引擎
//

import Foundation
import CloudDriveContracts

/// 纯算法缓存淘汰策略引擎
public final class CachePolicyEngine: CachePolicyEngineProtocol, Sendable {
    public init() {}

    /// 协议要求的淘汰候选选择入口。
    ///
    /// ⚠️ sync-spec §1.3 红线注记（DEF-041）：`CacheMetadata` 仅携带 `policy` 字段，
    /// **不含**活跃租约（cache_leases）与脏代次（is_dirty / 未确认远端）信息。本入口在无
    /// 保护判定时仅按 `policy != .pinned` 过滤，**不能**单独保证「LRU 驱逐绝对禁止清理持有
    /// 活跃租约或未确认远端代次的文件」红线。调用方须满足以下任一条件：
    ///   ① 传入 store 前已排除活跃租约 / 脏代次项；或
    ///   ② 驱逐执行器侧复用 `CacheService.isProtected` / `withEvictionLease` 做二次闸门
    ///     （生产链路 `CacheService+Eviction.cleanupIfNeeded` 已落实该消费方兜底）；或
    ///   ③ 直接调用下方 `isProtected:` 重载，由引擎层一次性排除红线项。
    public func selectCandidatesForEviction(
        from store: [String: CacheMetadata],
        currentTotalSize: Int64,
        maxAllowedSize: Int64,
        targetSize: Int64
    ) -> [CacheMetadata] {
        selectCandidatesForEviction(
            from: store,
            currentTotalSize: currentTotalSize,
            maxAllowedSize: maxAllowedSize,
            targetSize: targetSize,
            isProtected: { _ in false }
        )
    }

    /// 租约/脏代次感知的淘汰候选选择（sync-spec §1.3 红线强化入口，DEF-041）。
    ///
    /// - Parameter isProtected: 保护判定闭包；返回 true 的 fileId 对应元数据**绝不**进入候选，
    ///   语义等价于 `CacheService.isProtected`——活跃访问计数、pinned 父链、pending 上传/操作、
    ///   非 `.synced`·`.cloudOnly` 的脏态。调用方传入 `cacheService.isProtected` 即可在引擎层
    ///   一次性排除全部红线项，无需依赖驱逐执行器逐项兜底。
    public func selectCandidatesForEviction(
        from store: [String: CacheMetadata],
        currentTotalSize: Int64,
        maxAllowedSize: Int64,
        targetSize: Int64,
        isProtected: (String) -> Bool
    ) -> [CacheMetadata] {
        guard currentTotalSize > maxAllowedSize else { return [] }

        // 1. 过滤掉所有被固定的文件 (.pinned) 及受活跃租约/脏代次保护的文件，绝对不参与淘汰
        // 2. 优先清理临时文件 (.temporary)，然后是自动管理文件 (.automatic)
        // 3. 按照最后访问时间升序排列 (最久未被访问的排在最前)
        let candidates = store.values
            .filter { $0.policy != .pinned && !isProtected($0.fileId) }
            .sorted { (lhs, rhs) -> Bool in
                if lhs.policy == .temporary && rhs.policy != .temporary {
                    return true
                }
                if lhs.policy != .temporary && rhs.policy == .temporary {
                    return false
                }
                return lhs.lastAccessedAt < rhs.lastAccessedAt
            }

        var selected: [CacheMetadata] = []
        var runningSize = currentTotalSize

        for item in candidates {
            if runningSize <= targetSize {
                break
            }
            selected.append(item)
            runningSize -= item.size
        }

        return selected
    }
}
