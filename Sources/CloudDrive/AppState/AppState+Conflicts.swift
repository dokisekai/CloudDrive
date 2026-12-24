//
//  AppState+Conflicts.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-F.3.1「同步冲突中心（分叉副本提示）」App 聚合层（G-C.2 / R-1 实现型 / R-4A pull 最小案）。
//  跨已解锁 vault 聚合 `syncStatus == .conflict` 的文件（SyncManager.forVault(vid).conflictItems()），
//  按 vaultId 分桶为 @Published 字典 + 总计数。刷新=popover 打开时 pull + 决议完成后手动 refresh，
//  不引 Darwin 推送、不引后台轮询（复刻 StatusBarManager :121-145 togglePopover 打开即更新模式）。
//
//  偏差登记（impl-notes §7 偏差 2）：分析 §4 步骤 2.1 假定在 `extension AppState` 内挂 `@Published` 属性。
//  Swift 不允许扩展内存储属性，且 AppState.swift 不在本任务 9 资产范围锁内——故新建独立
//  ObservableObject（ConflictCenterStore）承担冲突聚合状态，与 AppState 同 @MainActor、单例可达。
//

import SwiftUI
import CloudDriveCore
import CloudDriveContracts

/// REQ001-F.3.1 冲突中心聚合状态。@MainActor 单例，跨 vault 聚合 `.conflict` 文件。
/// 数据源= legacy 镜像即时态（R-3 裁 A：决议作用面=legacy 镜像，UI 读的面=决议写的面才闭环）。
@MainActor
final class ConflictCenterStore: ObservableObject {
    static let shared = ConflictCenterStore()

    /// 按 vaultId 分桶的冲突文件列表（G-C.2「UI 展示冲突文件对」数据源）。
    @Published var conflictItems: [String: [FileMetadata]] = [:]
    /// 跨 vault 冲突总数（菜单栏横幅计数用，单值而非全列表渲染——风险 3 性能缓解）。
    @Published var conflictCount: Int = 0

    private init() {}

    /// R-4A pull 最小案：遍历传入 vaults（调用方=AppState.vaults 全集）→ SyncManager.forVault(vid).conflictItems() → 聚合分桶 + 计数。
    /// conflictItems() 非 throws（legacy 镜像读取失败=空数组），无需容错分支；锁定/未配置 vault=空聚合自然不显示。
    /// vault 过滤=isEncrypted || baidupan || webdav 类型谓词（:41）；isMounted 不作过滤，未挂载 vault 仍可读 legacy 镜像计数。
    func refreshConflictState(vaults: [VaultInfo]) {
        var bucketed: [String: [FileMetadata]] = [:]
        var total = 0
        for vault in vaults where vault.isEncrypted || vault.storageType == .baidupan || vault.storageType == .webdav {
            let manager = SyncManager.forVault(vault.id)
            // conflictItems() 内部 getAllMetadata().filter { $0.syncStatus == .conflict }（SyncManager 门面）
            let items = manager.conflictItems()
            if !items.isEmpty {
                bucketed[vault.id] = items
                total += items.count
            }
        }
        conflictItems = bucketed
        conflictCount = total
    }
}
