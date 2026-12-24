//
//  ConflictCenterView.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-F.3.1「同步冲突中心（分叉副本提示）」UI 面板（G-C.2 / R-01 手动比对入口 / N-10 文案）。
//  列出 syncStatus == .conflict 的文件对（本地副本 vs 远端副本），三按钮映射 SyncConflictStrategy
//  (:14-18 逐字)：保留本地→.localWins / 接受远端→.remoteWins / 保留双方→.forkBothWithSuffix；
//  promptUser 不暴露为按钮（其语义=暂停待决=当前态本身）。
//  N-10（requirements :116 / design :159）：UI 文案明示「同秒并发可能漏检」，提供手动比对入口。
//

import SwiftUI
import AppKit
import CloudDriveCore
import CloudDriveContracts

/// REQ001-F.3.1 同步冲突中心面板。
struct ConflictCenterView: View {
    @EnvironmentObject private var appState: AppState
    @ObservedObject private var store = ConflictCenterStore.shared
    @ObservedObject private var localization = LocalizationManager.shared

    /// 风险 2 缓解：决议进行中的 fileId 集合，防重复点击（Resolver :79 既有守卫作 fail-closed 兜底）。
    @State private var resolvingIds: Set<String> = []
    /// 决议错误温和文案（Resolver :79 throw 捕获后映射，不裸露原始 throw 描述）。
    @State private var lastError: String?

    private let maxRenderedRows = 200

    var body: some View {
        VStack(spacing: 0) {
            header
            Divider()
            n10Notice
            // M-1 返修：决议失败渲染点（:29 声明 / :272/:277 赋值，此前零渲染=静默吞错）
            if let lastError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.circle.fill")
                        .foregroundColor(.red)
                        .font(.system(size: 12))
                        .padding(.top, 1)
                    Text(lastError)
                        .font(.system(size: 11))
                        .foregroundColor(.red)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
                .background(Color.red.opacity(0.05))
            }
            Divider()
            if store.conflictCount == 0 {
                emptyState
            } else {
                conflictList
            }
        }
        .frame(minWidth: 560, minHeight: 420)
        .background(Color(NSColor.windowBackgroundColor))
        .onAppear {
            store.refreshConflictState(vaults: appState.vaults)
        }
    }

    // MARK: - Header

    private var header: some View {
        HStack(spacing: 10) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundColor(.orange)
                .font(.system(size: 16))
            Text(L("conflict_center_title"))
                .font(.headline)
                .fontWeight(.semibold)
            Spacer()
            if store.conflictCount > 0 {
                Text(L("conflict_count_summary", store.conflictCount))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            Button {
                store.refreshConflictState(vaults: appState.vaults)
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12))
            }
            .buttonStyle(.plain)
            .help(L("conflict_refresh"))
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    // MARK: - N-10 文案（requirements :116 / design :159 逐字覆盖）

    private var n10Notice: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "clock.badge.exclamationmark")
                .foregroundColor(.blue)
                .font(.system(size: 12))
                .padding(.top, 1)
            Text(L("conflict_n10_notice"))
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            Spacer()
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.blue.opacity(0.05))
    }

    // MARK: - 空态

    private var emptyState: some View {
        VStack(spacing: 8) {
            Spacer()
            Image(systemName: "checkmark.seal.fill")
                .foregroundColor(.green)
                .font(.system(size: 32))
            Text(L("conflict_empty"))
                .font(.system(size: 13))
                .foregroundColor(.secondary)
            Spacer()
        }
        .frame(maxWidth: .infinity)
    }

    // MARK: - 冲突列表（风险 3：LazyVStack 懒渲染 + 200 条上限截断）

    private var conflictList: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 10) {
                let pairs = flattenedConflictPairs()
                ForEach(pairs.prefix(maxRenderedRows), id: \.id) { pair in
                    conflictRow(pair)
                }
                if pairs.count > maxRenderedRows {
                    Text(L("conflict_more_truncated", pairs.count - maxRenderedRows))
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                }
            }
            .padding(.vertical, 10)
        }
    }

    private struct ConflictPair: Identifiable {
        let id: String
        let vaultId: String
        let vaultName: String
        let metadata: FileMetadata
        let vfsMounted: Bool
        let storageConfigured: Bool
    }

    private func flattenedConflictPairs() -> [ConflictPair] {
        var pairs: [ConflictPair] = []
        for (vaultId, items) in store.conflictItems {
            let vaultName = appState.vaults.first(where: { $0.id == vaultId })?.name ?? vaultId
            // vfs 挂载判定：remoteWins/forkBoth 加密分流必需 vfs（Resolver :162），nil 时按钮禁用。
            let vfsMounted = SyncManager.forVault(vaultId).activeVFS != nil
            // storage 配置判定：facade（SyncManager :170-172）对 storageClient nil 全策略抛错（localWins 也需，Resolver :125 listDirectory）。
            let storageConfigured = SyncManager.forVault(vaultId).getStorageClient() != nil
            for meta in items {
                pairs.append(ConflictPair(id: "\(vaultId)|\(meta.fileId)", vaultId: vaultId, vaultName: vaultName, metadata: meta, vfsMounted: vfsMounted, storageConfigured: storageConfigured))
            }
        }
        return pairs.sorted { $0.metadata.name < $1.metadata.name }
    }

    // MARK: - 冲突行卡

    private func conflictRow(_ pair: ConflictPair) -> some View {
        let meta = pair.metadata
        let isResolving = resolvingIds.contains(pair.id)
        // localWins 不依赖下载（Resolver :114-152）但需 storageClient（facade :170 全策略抛错）；remoteWins/forkBoth 另需 vfs（Resolver :162 加密分流）。
        let localWinsEnabled = !isResolving && pair.storageConfigured
        let remoteWinsEnabled = !isResolving && pair.storageConfigured && pair.vfsMounted
        let forkBothEnabled = !isResolving && pair.storageConfigured && pair.vfsMounted

        return VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: meta.isDirectory ? "folder.badge.exclamationmark" : "doc.badge.exclamationmark")
                    .foregroundColor(.orange)
                    .font(.system(size: 16))
                    .padding(.top, 2)
                VStack(alignment: .leading, spacing: 3) {
                    Text(meta.name)
                        .font(.system(size: 13, weight: .medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .help(meta.name)
                    Text(pair.vaultName)
                        .font(.system(size: 10))
                        .foregroundColor(.secondary)
                    HStack(spacing: 12) {
                        Label {
                            Text(localDateString(meta.localModifiedAt))
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                        } icon: {
                            Image(systemName: "arrow.up.square")
                                .font(.system(size: 9))
                        }
                        Label {
                            Text(remoteDateString(meta))
                                .font(.system(size: 10))
                                .foregroundColor(.secondary)
                        } icon: {
                            Image(systemName: "arrow.down.square")
                                .font(.system(size: 9))
                        }
                    }
                }
                Spacer()
                // 状态徽标
                Text("⚠️")
                    .font(.system(size: 12))
                    .help(L("conflict_status_badge"))
            }

            // 三按钮映射 SyncConflictStrategy (:14-18 逐字)，promptUser 不暴露
            HStack(spacing: 8) {
                Button(L("conflict_keep_local")) {
                    Task { await resolve(pair: pair, strategy: .localWins) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!localWinsEnabled)

                Button(L("conflict_accept_remote")) {
                    Task { await resolve(pair: pair, strategy: .remoteWins) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!remoteWinsEnabled)
                .help(remoteWinsEnabled ? "" : L("conflict_mount_required"))

                Button(L("conflict_keep_both")) {
                    Task { await resolve(pair: pair, strategy: .forkBothWithSuffix) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!forkBothEnabled)
                .help(forkBothEnabled ? "" : L("conflict_mount_required"))

                // R-01 手动比对入口（design :310）：NSWorkspace 打开本地缓存文件，最小语义不内建 diff
                Button(L("conflict_compare_button")) {
                    revealLocalInFinder(meta)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if isResolving {
                    ProgressView()
                        .controlSize(.small)
                }
            }

            if !pair.storageConfigured {
                Text(L("conflict_storage_required"))
                    .font(.system(size: 10))
                    .foregroundColor(.orange)
            } else if !pair.vfsMounted {
                Text(L("conflict_mount_required"))
                    .font(.system(size: 10))
                    .foregroundColor(.orange)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(Color.orange.opacity(0.05))
        .cornerRadius(8)
        .padding(.horizontal, 12)
    }

    // MARK: - 决议执行（门面委托 + 错误温和映射）

    private func resolve(pair: ConflictPair, strategy: SyncConflictStrategy) async {
        resolvingIds.insert(pair.id)
        defer { resolvingIds.remove(pair.id) }
        do {
            // 门面三参：cacheManager=CacheManager.shared（App 层经伞模块可见），strategy 映射枚举逐字
            try await SyncManager.forVault(pair.vaultId).resolveConflict(
                fileId: pair.metadata.fileId,
                strategy: strategy,
                cacheManager: CacheManager.shared
            )
            lastError = nil
            // R-4A：决议完成后手动 refresh 重新聚合（Finder 侧刷新由 Resolver 内部 notifyFileChanged 负责）
            store.refreshConflictState(vaults: appState.vaults)
        } catch {
            // Resolver :79 throw 捕获 → 温和文案（风险 2 缓解③），不裸露原始 throw 描述
            lastError = L("conflict_resolve_failed")
        }
    }

    // MARK: - R-01 比对入口（NSWorkspace reveal 本地缓存文件）

    private func revealLocalInFinder(_ meta: FileMetadata) {
        guard let localPath = meta.localPath else { return }
        let url = URL(fileURLWithPath: localPath)
        NSWorkspace.shared.activateFileViewerSelecting([url])
    }

    // MARK: - 时间格式化（风险 5：断网可展示，落库字段）

    private func localDateString(_ date: Date?) -> String {
        guard let date else { return L("conflict_time_unknown") }
        return localizedDateTime(date, dateStyle: .short, timeStyle: .medium)
    }

    private func remoteDateString(_ meta: FileMetadata) -> String {
        // remoteModifiedAt 为 nil 时（.conflict 进入侧未记录远端时间）降级文案
        if let remote = meta.remoteModifiedAt {
            return localizedDateTime(remote, dateStyle: .short, timeStyle: .medium)
        }
        return L("conflict_time_unknown")
    }
}
