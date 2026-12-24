//
//  TransferListView.swift
//  CloudDrive
//
//  面向日常使用的文件操作队列：展示上传/下载以及待处理删除和异常；删除意图不得从此处丢弃。
//  技术级操作流水（LIST/RESOLVE/密文路径/Trace ID）已分离至「活动日志」。
//

import SwiftUI
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveSync

private enum TransferTab: String, CaseIterable, Identifiable {
    case active
    case completed
    case failed
    case readHistory

    var id: String { rawValue }
}

private enum TransferDisplayRow: Identifiable {
    case item(SyncActivityItem)
    case root(SyncTransferRootGroup)

    var id: String {
        switch self {
        case .item(let item): return "item:" + item.scopedTransferId
        case .root(let root): return "root:" + root.id
        }
    }
}

struct TransferListView: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    @ObservedObject var store: SyncActivityStore = .shared
    var onOpenConflicts: (() -> Void)? = nil
    var onOpenActivityLog: (() -> Void)? = nil

    @State private var selectedTab: TransferTab = .active
    @State private var activePage = 0
    @State private var failedPage = 0
    private let pageSize = SyncActivityStore.pageSize
    @State private var showAllOperations = false
    @State private var expandedRoots: Set<String> = []
    private var activeDisplayRows: [TransferDisplayRow] { displayRows(for: activeItems) }
    private var failedDisplayRows: [TransferDisplayRow] { displayRows(for: failedQueueItems) }
    private var effectiveActivePage: Int { min(activePage, max(0, (activeDisplayRows.count - 1) / pageSize)) }
    private var activePageItems: [TransferDisplayRow] { Array(activeDisplayRows.dropFirst(effectiveActivePage * pageSize).prefix(pageSize)) }

    private func displayRows(for items: [SyncActivityItem]) -> [TransferDisplayRow] {
        guard !showAllOperations else { return items.map(TransferDisplayRow.item) }
        var byItem: [String: SyncTransferRootGroup] = [:]
        for group in store.transferRootGroups where matchesVault(group.vaultId) {
            for member in group.members {
                guard let item = member.activity else { continue }
                // The query permits just one causal parent per accepted generation.
                byItem[item.scopedTransferId] = group
            }
        }
        var emitted = Set<String>()
        return items.compactMap { item in
            guard let group = byItem[item.scopedTransferId] else { return .item(item) }
            return emitted.insert(group.id).inserted ? .root(group) : nil
        }
    }


    private func matchesVault(_ vaultId: String?) -> Bool {
        store.transferVaultId == nil || store.transferVaultId == vaultId
    }

    private var activeItems: [SyncActivityItem] {
        store.snapshot.items.filter {
            matchesVault($0.vaultId) && $0.kind != .conflict
                && ($0.phase == .running || $0.phase == .queued || $0.phase == .retryWait)
        }
    }

    private var completedItems: [OperationAuditEntry] {
        store.completedTransfers.filter { matchesVault($0.vaultId) }
    }

    private var failedQueueItems: [SyncActivityItem] {
        store.snapshot.items.filter {
            matchesVault($0.vaultId) && $0.kind != .conflict
                && ($0.phase == .failed || $0.phase == .conflict)
        }
    }

    private var deadLetterItems: [DeadLetterDisplayItem] {
        store.deadLetterItems.filter {
            matchesVault($0.vaultId) && ["createFile", "modifyContent", "upload", "download"].contains($0.operationType)
        }
    }

    private var failedFinderReads: [OperationAuditEntry] {
        store.failedFinderReads.filter { matchesVault($0.vaultId) }
    }

    private var totalFailedCount: Int {
        failedQueueItems.count + deadLetterItems.count
    }

    private var failedDisplayCount: Int { failedDisplayRows.count + deadLetterItems.count }
    private var effectiveFailedPage: Int { min(failedPage, max(0, (failedDisplayCount - 1) / pageSize)) }
    private var failedPageStart: Int { effectiveFailedPage * pageSize }
    private var visibleFailures: [TransferDisplayRow] { Array(failedDisplayRows.dropFirst(failedPageStart).prefix(pageSize)) }
    private var visibleDeadLetters: [DeadLetterDisplayItem] {
        Array(deadLetterItems.dropFirst(max(0, failedPageStart - failedDisplayRows.count)).prefix(pageSize - visibleFailures.count))
    }

    private var runningCount: Int {
        activeItems.filter { $0.phase == .running }.count
    }

    var body: some View {
        VStack(spacing: 0) {
            summaryHeader
            tabBar
            if !store.transferHistoryAvailable {
                Label(L("ui.history_temporarily_unavailable_retrying.74338afcc6"), systemImage: "exclamationmark.circle")
                    .font(.caption).foregroundStyle(.orange).padding(.top, 6)
            }
            VStack(spacing: 0) {
                contentArea
                Divider()
                switch selectedTab {
                case .active:
                    CDPageFooter(page: effectiveActivePage, total: activeDisplayRows.count, pageSize: pageSize, visibleCount: activePageItems.count) { activePage = $0 }
                case .completed:
                    CDPageFooter(page: store.completedPage, total: store.completedTotal, pageSize: pageSize, visibleCount: completedItems.count, onPage: store.goToCompletedPage)
                case .readHistory:
                    CDPageFooter(page: store.readPage, total: store.readTotal, pageSize: pageSize, visibleCount: failedFinderReads.count, onPage: store.goToReadPage)
                case .failed:
                    CDPageFooter(page: effectiveFailedPage, total: failedDisplayCount, pageSize: pageSize, visibleCount: visibleFailures.count + visibleDeadLetters.count) { failedPage = $0 }
                }
            }
                .padding(.top, 4)
                .background(CDColor.Surface.card, in: RoundedRectangle(cornerRadius: CDRadius.lg))
                .overlay(RoundedRectangle(cornerRadius: CDRadius.lg).strokeBorder(CDColor.Border.subtle))
                .padding(.horizontal, 24)
                .padding(.top, 10)
                .padding(.bottom, 20)
        }
        .background(Color(nsColor: .windowBackgroundColor))
        .onAppear {
            store.startWatching(.transfers)
            if activeItems.isEmpty && totalFailedCount > 0 {
                selectedTab = .failed
            }
        }
        .onDisappear { store.stopWatching(.transfers) }
        .onChange(of: store.transferVaultId) { _, _ in activePage = 0; failedPage = 0; expandedRoots.removeAll() }
        .onChange(of: showAllOperations) { _, _ in activePage = 0; failedPage = 0; expandedRoots.removeAll() }
    }

    // MARK: - 顶部一句话状态与全局操作

    private var summaryHeading: some View {
        CDPageHeading(title: L("ui.transfer_center.21c342dc95"),
                      subtitle: summaryTitle,
                      icon: "arrow.up.arrow.down.circle", tint: totalFailedCount > 0 ? .orange : .accentColor)
    }

    private var summaryHeader: some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 12) {
                summaryHeading.fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 12)
                HStack(spacing: 8) { summaryActions }
                    .fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 8) {
                summaryHeading
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: 8) { summaryActions }
                        .fixedSize(horizontal: true, vertical: false)
                    VStack(alignment: .leading, spacing: 6) { summaryActions }
                }
            }
        }
        .padding(.horizontal, 24)
        .padding(.top, 10)
        .padding(.bottom, 8)
    }

    @ViewBuilder
    private var summaryActions: some View {
        if selectedTab == .failed && (failedQueueItems.contains(where: { $0.canRetry && !$0.isNamespaceTask }) || !deadLetterItems.isEmpty) {
            Button {
                retryAllFailed()
            } label: {
                Label(L("ui.retry_all.41e3c0064d"), systemImage: "arrow.clockwise.circle")
            }
            .controlSize(.small)
            .buttonStyle(.borderedProminent)
        }

        if selectedTab == .completed, store.transferVaultId == nil {
            if store.transferHistoryHidden {
                Button(L("ui.restore_completed.4dc38eab85"), action: store.restoreCompletedTransfers)
                    .controlSize(.small)
            } else if !completedItems.isEmpty {
                Button(L("ui.hide_completed.3ebec2429d"), action: store.hideCompletedTransfers)
                    .controlSize(.small)
                    .help(L("ui.hide_completed_transfers_without_deleting_logs_or_fi.356512aef6"))
            }
        }

        if let onOpenActivityLog {
            Button(action: onOpenActivityLog) {
                Label(L("ui.detailed_log.70e1b5fd8e"), systemImage: "doc.text.magnifyingglass")
            }
            .controlSize(.small)
            .help(L("ui.view_all_activity_encrypted_paths_and_trace_links.832ddd6eaa"))
        }
    }

    @ViewBuilder
    private var statusIcon: some View {
        if runningCount > 0 {
            ProgressView()
                .controlSize(.small)
                .frame(width: 24, height: 24)
        } else if totalFailedCount > 0 {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.title3)
                .foregroundColor(.orange)
                .frame(width: 24, height: 24)
        } else if !activeItems.isEmpty {
            Image(systemName: "clock.fill")
                .font(.title3)
                .foregroundColor(.accentColor)
                .frame(width: 24, height: 24)
        } else {
            Image(systemName: "checkmark.circle.fill")
                .font(.title3)
                .foregroundColor(.green)
                .frame(width: 24, height: 24)
        }
    }

    private var summaryTitle: String {
        if runningCount > 0 {
            let roots = displayRows(for: activeItems.filter { $0.phase == .running }).count
            return L("ui.processing_1_tasks_2_operations.a5cc5f6bce", "\(roots)", "\(activeItems.count)")
        }
        if !activeItems.isEmpty {
            return L("ui.1_tasks_2_operations_pending.940805fb64", "\(activeDisplayRows.count)", "\(activeItems.count)")
        }
        if totalFailedCount > 0 {
            return L("ui.1_tasks_need_attention.99166c49c4", "\(totalFailedCount)")
        }
        return L("ui.no_active_transfers.58f0fa8559")
    }

    private var summarySubtitle: String {
        var parts: [String] = []
        if runningCount > 0 { parts.append(L("ui.transferring_1.05b1ee5e38", "\(runningCount)")) }
        let waiting = activeItems.count - runningCount
        if waiting > 0 { parts.append(L("ui.pending_1.722d97c7eb", "\(waiting)")) }
        if totalFailedCount > 0 { parts.append(L("ui.failed_1.b1421d651a", "\(totalFailedCount)")) }
        if store.readTotal > 0 { parts.append(L("ui.past_read_failures_1.4a6ee6bc04", "\(store.readTotal)")) }
        if store.completedTotal > 0 { parts.append(L("ui.completed_1.00379d84bd", "\(store.completedTotal)")) }
        return parts.isEmpty ? L("ui.file_operations_from_finder_appear_here.d4b20c9668") : parts.joined(separator: " · ")
    }

    // MARK: - 3 个清爽 Tab：正在传输 / 已完成 / 异常

    private var tabBar: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                CDCountTile(title: L("ui.active.651d93f503"), value: activeDisplayRows.count, icon: "arrow.up.arrow.down", tint: .accentColor, selected: selectedTab == .active) { selectedTab = .active }
                CDCountTile(title: L("ui.completed_transfers.3f35a82636"), value: store.completedTotal, icon: "checkmark.circle", tint: .green, selected: selectedTab == .completed) { selectedTab = .completed }
                CDCountTile(title: L("ui.current_issues.cc7b13be61"), value: failedDisplayCount, icon: "exclamationmark.triangle", tint: .orange, selected: selectedTab == .failed) { selectedTab = .failed }
                CDCountTile(title: L("ui.past_read_errors.4e721f0718"), value: store.readTotal, icon: "clock.arrow.circlepath", tint: .secondary, selected: selectedTab == .readHistory) { selectedTab = .readHistory }
            }
            HStack {
                Text(selectedTab == .active ? L("ui.operations_in_progress.ca4e2de613") : selectedTab == .completed ? L("ui.completed_transfer_history.0ae6ad1006") : selectedTab == .failed ? L("ui.issues_requiring_attention.caeaf936c3") : L("ui.finder_read_error_history_not_queued_retries.23ea3f1387"))
                    .font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                if selectedTab == .active || selectedTab == .failed {
                    Picker(L("ui.view.c71e2e2751"), selection: $showAllOperations) {
                        Text(L("ui.root_tasks.00894060ca")).tag(false)
                        Text(L("ui.all_operations.445216ab57")).tag(true)
                    }
                    .pickerStyle(.segmented).labelsHidden().controlSize(.small)
                    .fixedSize()
                    .help(L("ui.group_by_proven_operation_roots_or_show_individual_o.b6fb112b35"))
                }
                Picker(L("ui.vault.3d62f29555"), selection: $store.transferVaultId) {
                    Text(L("ui.all_libraries.a2e102f61b")).tag(String?.none)
                    ForEach(store.sortedVaults, id: \.id) { vault in Text(vault.name).tag(Optional(vault.id)) }
                }
                .pickerStyle(.menu).controlSize(.small).frame(maxWidth: 240)
            }
        }
        .padding(.horizontal, 24)
    }

    // MARK: - 列表主体

    @ViewBuilder
    private var contentArea: some View {
        switch selectedTab {
        case .active:
            if activeItems.isEmpty {
                emptyState(
                    icon: "checkmark.icloud",
                    title: L("ui.no_transfers_in_progress.1f97c7a899"),
                    subtitle: L("ui.progress_appears_here_when_files_are_dropped_in_find.0111501f84")
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(activePageItems) { row in
                            transferDisplayRow(row, failedTab: false)
                            Divider().padding(.leading, 56)
                        }
                    }
                }
            }

        case .completed:
            if completedItems.isEmpty {
                emptyState(
                    icon: "clock.arrow.circlepath",
                    title: L("ui.no_completed_tasks.e246f245b2"),
                    subtitle: L("ui.completed_transfers_remain_here_after_restarting_the.be34a91836")
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(completedItems) { entry in
                            CompletedTransferRow(
                                entry: entry,
                                vaultName: entry.vaultId
                                    .map { store.vaultNamesById[$0] ?? L("ui.removed_vault.06520d1302") }
                                    ?? L("ui.unassigned_vault.10484cddcf")
                            )
                            Divider().padding(.leading, 56)
                        }
                    }
                }
            }

        case .failed:
            if totalFailedCount == 0 {
                emptyState(
                    icon: "checkmark.shield",
                    title: L("ui.no_failed_or_blocked_tasks.4c7d55cbf8"),
                    subtitle: L("ui.all_transfers_are_running_normally.b21227be39")
                )
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(visibleFailures) { row in
                            transferDisplayRow(row, failedTab: true)
                            Divider().padding(.leading, 56)
                        }
                        ForEach(visibleDeadLetters) { dl in
                            FailedDeadLetterRow(
                                item: dl,
                                onRetry: { store.retryDeadLetter(dl) },
                                onDismiss: { store.dismissDeadLetter(dl) }
                            )
                            Divider().padding(.leading, 56)
                        }
                    }
                }
            }
        case .readHistory:
            if failedFinderReads.isEmpty {
                emptyState(icon: "clock.arrow.circlepath", title: L("ui.no_finder_read_errors.19181a8bf5"), subtitle: L("ui.historical_read_errors_are_not_active_transfer_tasks.d8a6d962a5"))
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(failedFinderReads) { entry in
                            HStack(alignment: .top, spacing: 12) {
                                Image(systemName: "exclamationmark.circle.fill").foregroundColor(.orange)
                                    .font(.title2).frame(width: 28)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(entry.file).font(.callout.weight(.medium)).lineLimit(1)
                                    Text(L("ui.finder_read_failed_historical.dc448aa69a"))
                                        .font(.caption).foregroundColor(.orange)
                                    Text(L("ui.open_the_file_again_in_finder_see_the_log_for_detail.017289b704")).font(.caption).foregroundColor(.secondary)
                                    Text(Self.localizedTimestamp(entry.timestamp)).font(.caption2).foregroundColor(.secondary)
                                }
                                Spacer()
                                if let onOpenActivityLog {
                                    Button(L("ui.view_log.ef554f8b0a")) {
                                        store.searchText = ""
                                        store.selectedVaultId = entry.vaultId
                                        store.selectedSourceFilter = .all
                                        store.selectedFilter = .attention
                                        store.focusTrace(entry.traceId)
                                        onOpenActivityLog()
                                    }
                                        .buttonStyle(.bordered).controlSize(.small)
                                }
                            }.padding(.horizontal, 18).padding(.vertical, 10)
                            Divider().padding(.leading, 56)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func transferDisplayRow(_ row: TransferDisplayRow, failedTab: Bool) -> some View {
        switch row {
        case .item(let item):
            individualRow(item, failedTab: failedTab)
        case .root(let root):
            VStack(spacing: 0) {
                TransferRootRow(root: root, expanded: expandedRoots.contains(root.id)) {
                    if !expandedRoots.insert(root.id).inserted { expandedRoots.remove(root.id) }
                }
                if expandedRoots.contains(root.id) {
                    ForEach(root.members) { member in
                        Divider().padding(.leading, 58)
                        if let item = member.activity, item.phase != .completed {
                            individualRow(item, failedTab: item.phase == .failed || item.phase == .conflict)
                                .padding(.leading, CGFloat(min(member.depth, 4)) * 14 + 24)
                        } else {
                            HStack(spacing: 10) {
                                Image(systemName: member.kind == .createDirectory ? "folder" : "doc")
                                    .foregroundStyle(.secondary)
                                Text(member.name.isEmpty ? L("ui.file.9588151a85") : member.name).lineLimit(1)
                                Spacer()
                                Text(member.phase.localizedTitle)
                                    .foregroundStyle(member.phase == .completed ? Color.green : member.phase == .failed ? Color.orange : Color.secondary)
                            }
                            .font(.caption)
                            .padding(.leading, CGFloat(min(member.depth, 4)) * 14 + 58)
                            .padding(.trailing, 18).padding(.vertical, 8)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func individualRow(_ item: SyncActivityItem, failedTab: Bool) -> some View {
        if failedTab {
            FailedQueueRow(item: item, onOpenConflicts: onOpenConflicts,
                onRetry: { SyncManager.forVault(item.vaultId).processSyncQueue(); store.scheduleRefresh() },
                onDismiss: { SyncManager.forVault(item.vaultId).removeItem(id: item.id); store.refreshNow() })
        } else {
            ActiveTransferRow(item: item,
                onRetry: { SyncManager.forVault(item.vaultId).processSyncQueue(); store.scheduleRefresh() },
                onDismiss: { SyncManager.forVault(item.vaultId).removeItem(id: item.id); store.refreshNow() })
        }
    }

    private static func localizedTimestamp(_ timestamp: String) -> String {
        let standard = ISO8601DateFormatter()
        var parsed = standard.date(from: timestamp)
        if parsed == nil {
            standard.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            parsed = standard.date(from: timestamp)
        }
        guard let date = parsed else { return timestamp }
        return localizedDateTime(date)
    }

    private func retryAllFailed() {
        var vaultIds = Set(failedQueueItems.filter { $0.canRetry && !$0.isNamespaceTask }.map(\.vaultId))
        for dl in deadLetterItems {
            store.retryDeadLetter(dl)
            vaultIds.insert(dl.vaultId)
        }
        for vid in vaultIds {
            SyncManager.forVault(vid).processSyncQueue()
        }
        store.refreshNow()
    }

    private func emptyState(icon: String, title: String, subtitle: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: icon)
                .font(.system(size: 32, weight: .light))
                .foregroundStyle(Color.secondary)
                .frame(width: 70, height: 70)
                .background(CDColor.Surface.elevated, in: RoundedRectangle(cornerRadius: 20))
            Text(title)
                .font(.headline)
                .foregroundColor(.secondary)
            Text(subtitle)
                .font(.caption)
                .foregroundColor(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

// MARK: - 行组件

private extension SyncActivityItem {
    var isNamespaceTask: Bool { kind == .move || kind == .createDirectory }
    var operationTitle: String {
        switch kind {
        case .upload: return L("file_op_type_upload")
        case .download: return L("file_op_type_download")
        case .delete: return L("file_op_type_delete")
        case .move: return L("ui.move_rename.0dec9297ad")
        case .createDirectory: return L("ui.create_folder.f86d64ec1e")
        case .conflict: return L("ui.conflict.95f1298583")
        }
    }
    var scopedTransferId: String { "\(vaultId.count):\(vaultId)\(id)" }
}

private struct TransferRootRow: View {
    let root: SyncTransferRootGroup
    let expanded: Bool
    let toggle: () -> Void

    var body: some View {
        Button(action: toggle) {
            HStack(alignment: .center, spacing: 12) {
                Image(systemName: expanded ? "chevron.down" : "chevron.forward")
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary).frame(width: 12)
                Image(systemName: "folder.fill")
                    .font(.title2).foregroundStyle(.blue).frame(width: 30)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(root.name).font(.callout.weight(.semibold)).lineLimit(1).truncationMode(.middle)
                        Text(root.vaultName).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    HStack(spacing: 8) {
                        Text(L("ui.completed_1_2_accepted.2d68c41c1c", "\(root.completedCount)", "\(root.members.count)"))
                        if let total = root.totalBytes, let done = root.completedBytes, total > 0 {
                            Text(localizedFileSize(done) + " / " + localizedFileSize(total))
                        }
                        if root.failedCount > 0 {
                            Label(L("ui.1_issues.5d4d2971db", "\(root.failedCount)"), systemImage: "exclamationmark.circle")
                                .foregroundStyle(.orange)
                        }
                    }.font(.caption).foregroundStyle(.secondary).monospacedDigit()
                    if let fraction = root.progress {
                        ProgressView(value: fraction).tint(root.failedCount > 0 ? .orange : .blue)
                    } else if root.runningCount > 0 {
                        ProgressView().progressViewStyle(.linear).controlSize(.small)
                    }
                }
                Spacer(minLength: 10)
                VStack(alignment: .trailing, spacing: 5) {
                    Text(root.runningCount > 0 ? L("ui.processing.97d1ec252b") : root.failedCount > 0 ? L("ui.needs_attention.f50f34d90c") : L("ui.waiting.e1413137cf"))
                        .font(.caption.weight(.medium)).foregroundStyle(root.failedCount > 0 ? Color.orange : Color.secondary)
                    if let fraction = root.progress {
                        Text("\(Int((fraction * 100).rounded(.down)))%").font(.caption).monospacedDigit().foregroundStyle(.secondary)
                    }
                }
            }
            .padding(.horizontal, 18).padding(.vertical, 12).contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(root.name + " · " + L("ui.completed_1_2_items.ec92d605ec", "\(root.completedCount)", "\(root.members.count)"))
        .help(L("ui.expand_or_collapse_accepted_operation_members_not_th.7a115960ea"))
    }
}

private struct ActiveTransferRow: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    let item: SyncActivityItem
    let onRetry: () -> Void
    let onDismiss: () -> Void

    /// 若任务处于 running 但超过 2 分钟无进度且无更新，通常为重启/中断后遗留的待核对在途记录。
    private var isStaleInterrupted: Bool {
        item.phase == .running
            && item.progress == nil
            && Date().timeIntervalSince(item.updatedAt) > 120
    }

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: item.kind.symbolName)
                .font(.title2)
                .foregroundColor((item.phase == .retryWait || isStaleInterrupted) ? .orange : (item.kind == .upload ? .blue : .teal))
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(item.displayName)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    vaultTag(item.operationTitle)
                    Spacer(minLength: 4)
                }

                HStack(spacing: 6) {
                    Text(item.vaultName).lineLimit(1)
                    if let sizeText = sizeSummary { Text("· " + sizeText).monospacedDigit() }
                }.font(.caption).foregroundStyle(.secondary)
                if item.phase == .running, let progress = item.progress {
                    ProgressView(value: progress).tint(item.kind == .upload ? .blue : .teal)
                        .frame(maxWidth: .infinity)
                } else if item.phase == .running && !isStaleInterrupted && (item.kind == .upload || item.kind == .download) {
                    ProgressView().progressViewStyle(.linear).controlSize(.small)
                } else if item.phase == .retryWait || isStaleInterrupted {
                    statusText
                }
            }

            Spacer(minLength: 12)

            if item.isNamespaceTask {
                Text(item.phase == .retryWait ? L("ui.retry_pending.6ce568b166") : item.phase == .queued ? L("ui.waiting.e1413137cf") : L("ui.background_processing.1a4e6e74c6"))
                    .font(.caption).foregroundStyle(.secondary)
            } else if isStaleInterrupted {
                HStack(spacing: 6) {
                    Button(L("ui.verify_again.fd160485b4"), action: onRetry)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    if item.kind != .delete {
                        Button(L("ui.dismiss.0a9e4cffb0"), action: onDismiss)
                            .buttonStyle(.borderless)
                            .controlSize(.small)
                            .foregroundColor(.secondary)
                            .help(L("ui.remove_only_the_local_verification_record_no_remote_.f4a09003be"))
                    }
                }
            } else if item.phase == .retryWait {
                Button(L("ui.retry_now.79d2fa9c2f"), action: onRetry)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
            } else if item.phase == .running {
                Text(item.progress.map { localizedPercent($0, digits: 0) } ?? L("ui.processing.97d1ec252b"))
                    .font(.caption.weight(.medium))
                    .monospacedDigit()
                    .foregroundColor(.secondary)
            } else {
                Text(L("ui.waiting.e1413137cf"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 10)
    }

    private var sizeSummary: String? {
        guard let total = item.totalBytes, total > 0 else { return nil }
        if item.phase == .running, let done = item.completedBytes, done > 0 {
            return "\(localizedFileSize(done)) / \(localizedFileSize(total))"
        }
        return localizedFileSize(total)
    }

    @ViewBuilder
    private var statusText: some View {
        switch item.phase {
        case .running:
            if isStaleInterrupted {
                Text(item.kind == .delete ? L("ui.interrupted_deletion_awaiting_remote_verification.adae119672") : L("ui.interrupted_transfer_awaiting_remote_verification_to.46995871ce"))
                    .font(.caption)
                    .foregroundColor(.orange)
            } else {
                Text(L("ui.processing.d23d7a3d70") + item.operationTitle)
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        case .retryWait:
            let seconds = max(0, Int((item.nextAttemptAt?.timeIntervalSinceNow ?? 0).rounded()))
            let suffix = item.lastErrorMessage.map { " · \($0)" } ?? ""
            Text(L("ui.retry_in_1_s_attempt_2_3.abeeacd026", "\(seconds)", "\(item.retryCount)", "\(suffix)"))
                .font(.caption)
                .foregroundColor(.orange)
                .lineLimit(1)
                .truncationMode(.tail)
        default:
            Text(L("ui.waiting.516e11e37a") + item.operationTitle)
                .font(.caption)
                .foregroundColor(.secondary)
        }
    }
}

private struct CompletedTransferRow: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    let entry: OperationAuditEntry
    let vaultName: String?

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: entry.op == "UPLOAD" ? "arrow.up.circle.fill" : "arrow.down.circle.fill")
                .font(.title2)
                .foregroundColor(entry.op == "UPLOAD" ? .green : .teal)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(entry.file == "-" ? entry.path : entry.file)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let vaultName, !vaultName.isEmpty {
                        vaultTag(vaultName)
                    }
                    if let size = localizedAuditSize(entry) {
                        Text(size)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .monospacedDigit()
                    }
                }
                Text(entry.op == "UPLOAD" ? L("ui.remote_upload_confirmed.b7930bdadd") : L("ui.network_download_delivered.10b20c6670"))
                    .font(.caption2)
                    .foregroundColor(.secondary)
            }

            Spacer()

            VStack(alignment: .trailing, spacing: 2) {
                Text(localizedAuditTimestamp(entry, includeDate: false)).font(.system(size: 11, design: .monospaced))
                if let ms = entry.durationMs {
                    Text(L("ui.total_time.8519b13060") + " " + L("ui.duration_seconds", localizedNumber(Double(ms) / 1000, digits: 2)))
                        .font(.caption2).monospacedDigit()
                }
            }
            .foregroundColor(.secondary)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 8)
    }
}

private struct FailedQueueRow: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    let item: SyncActivityItem
    let onOpenConflicts: (() -> Void)?
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 12) {
            Image(systemName: item.phase == .conflict ? "exclamationmark.triangle.fill" : "xmark.circle.fill")
                .font(.title2)
                .foregroundColor(item.phase == .conflict ? .orange : .red)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.displayName)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    vaultTag(item.vaultName)
                    vaultTag(item.operationTitle)
                }
                Text(item.kind == .delete && item.phase == .conflict
                     ? L("ui.delete_conflict_remote_revision_changed_deletion_pau.cf6ec5f535")
                     : item.kind == .delete && SingleWriterDeletionFailure.isStructureMessage(item.lastErrorMessage)
                     ? L("ui.encrypted_directory_structure_could_not_be_verified_.b949454259")
                     : friendlyError(item.lastErrorMessage))
                    .font(.caption)
                    .foregroundColor(item.phase == .conflict ? .orange : .red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            }
            CDAdaptiveActions {
                if item.kind != .delete, item.phase == .conflict, let onOpenConflicts {
                    Button(L("ui.conflict_center.6a61ca8f33"), action: onOpenConflicts)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                if item.canRetry && !item.isNamespaceTask {
                    Button(L("vault_card_retry"), action: onRetry)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                if item.kind != .delete && !item.isNamespaceTask {
                    Button(L("ui.dismiss.0a9e4cffb0"), action: onDismiss)
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                        .foregroundColor(.secondary)
                        .help(L("ui.remove_only_from_the_local_queue_no_remote_files_are.c0ff5648a2"))
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
    }
}

private struct FailedDeadLetterRow: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    let item: DeadLetterDisplayItem
    let onRetry: () -> Void
    let onDismiss: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 12) {
            Image(systemName: "exclamationmark.octagon.fill")
                .font(.title2)
                .foregroundColor(.red)
                .frame(width: 28)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(localizedDeadLetterOperation(item.operationType))
                        .font(.callout.weight(.medium))
                    vaultTag(item.vaultName)
                    Text(L("ui.retried_1_times.87afd1c4c9", "\(item.retryCount)"))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                Text(friendlyError(item.errorMessage))
                    .font(.caption)
                    .foregroundColor(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }

            }
            CDAdaptiveActions {
                Button(L("ui.requeue.aa345e0308"), action: onRetry)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                Button(L("ui.dismiss.0a9e4cffb0"), action: onDismiss)
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                    .foregroundColor(.secondary)
                    .help(L("ui.remove_only_from_the_local_queue_no_remote_files_are.c0ff5648a2"))
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 9)
    }
}

private func vaultTag(_ name: String) -> some View {
    Text(name)
        .font(.caption2)
        .foregroundColor(.secondary)
        .padding(.horizontal, 5)
        .padding(.vertical, 1)
        .background(Capsule().fill(Color.secondary.opacity(0.12)))
}

private func friendlyError(_ raw: String?) -> String {
    guard let raw, !raw.isEmpty else { return L("ui.sync_failed_retry_or_check_activity.8013062499") }
    if raw.hasPrefix("[delete-proof-required]") {
        return L("ui.deletion_awaits_verification_the_original_intent_is_.461933b3e7")
    }
    if raw == "远端版本已变更，待处理冲突" || raw == "Remote revision changed; conflict awaits resolution" {
        return L("ui.remote_revision_changed_conflict_awaits_resolution.8ffc677e46")
    }
    if raw.contains("outside the persisted deletion snapshot") {
        return L("ui.deletion_blocked_remote_folder_contains_items_outsid.1b95f58102")
    }
    return raw
}
