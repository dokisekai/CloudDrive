import SwiftUI
import AppKit
import CloudDriveContracts
import CloudDriveSupport

struct SyncActivityView: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    @ObservedObject var store: SyncActivityStore = .shared
    var vaults: [(id: String, name: String)] = []
    var onOpenConflicts: (() -> Void)? = nil
    var onOpenLogs: (() -> Void)? = nil
    var onRetryItem: ((SyncActivityItem) -> Void)? = nil
    var onDismissItem: ((SyncActivityItem) -> Void)? = nil
    var onRevealItem: ((SyncActivityItem) -> Void)? = nil
    @State private var showingConsistency = false
    @State private var showAttentionQueue = false
    @State private var showDeadLetters = false

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                CDPageHeading(title: L("ui.activity_log.3cc3b357ca"), subtitle: "", icon: "list.bullet.rectangle", tint: .teal)
                actionToolbar
            }
            topToolbar
            filterBar
            if let traceId = store.selectedTraceId {
                HStack(spacing: 8) {
                    Label(L("ui.trace_1.44ca49935e", "\(traceId)"), systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                        .font(.caption.weight(.medium)).lineLimit(1)
                    Spacer()
                    Button(L("ui.exit_trace_view.c7be5e11dc")) { store.clearTraceFilter() }.controlSize(.small)
                }
                .padding(10).background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: CDRadius.md))
            }
            if !store.attentionQueueItems.isEmpty {
                DisclosureGroup(isExpanded: $showAttentionQueue) {
                    attentionQueueSection
                } label: {
                    Label(L("ui.current_issues_1.bddc2a86ce", "\(store.attentionQueueItems.count)"), systemImage: "exclamationmark.triangle.fill")
                        .font(.callout.weight(.semibold)).foregroundStyle(Color.orange)
                }
                .padding(10).cdCard(cornerRadius: CDRadius.md, borderColor: Color.orange.opacity(0.28))
            }
            if !store.filteredDeadLetters.isEmpty {
                DisclosureGroup(isExpanded: $showDeadLetters) {
                    deadLetterSection
                } label: {
                    Label(L("ui.blocked_operations_1.525bbb484d", "\(store.filteredDeadLetters.count)"), systemImage: "exclamationmark.octagon")
                        .font(.callout.weight(.semibold)).foregroundStyle(Color.orange)
                }
                .padding(10).cdCard(cornerRadius: CDRadius.md, borderColor: Color.orange.opacity(0.28))
            }
            GeometryReader { geometry in
                if geometry.size.width < 780, let entry = store.selectedEntry {
                    VSplitView {
                        auditHistorySection.frame(minHeight: 140, maxHeight: .infinity)
                            .cdCard(cornerRadius: CDRadius.md)
                        auditInspector(entry).frame(minHeight: 160, idealHeight: 225, maxHeight: 380)
                            .cdCard(cornerRadius: CDRadius.md)
                    }
                } else {
                    HSplitView {
                        auditHistorySection.frame(minWidth: 360, maxWidth: .infinity, maxHeight: .infinity)
                            .cdCard(cornerRadius: CDRadius.md)
                        if let entry = store.selectedEntry {
                            auditInspector(entry).frame(minWidth: 260, idealWidth: 320, maxWidth: 400, maxHeight: .infinity)
                                .cdCard(cornerRadius: CDRadius.md)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(.horizontal, 18).padding(.top, 10).padding(.bottom, 12)
        .onAppear { store.startWatching(.activity) }
        .onDisappear { store.stopWatching(.activity) }
        .sheet(isPresented: $showingConsistency) {
            StoreConsistencyView(vaults: vaults)
        }
    }

    private func auditInspector(_ entry: OperationAuditEntry) -> some View {
        AuditEntryDetailPane(entry: entry, protocolName: entry.vaultId.flatMap { store.vaultProtocolsById[$0] },
            vaultName: entry.vaultId.flatMap { store.vaultNamesById[$0] },
            onFocusTrace: { store.focusTrace(entry.traceId) }, onClose: { store.selectedEntry = nil })
    }

    // MARK: - 顶部概览与操作栏

    private var actionToolbar: some View {
        HStack(spacing: 8) {
            Button { store.refreshNow() } label: { Label(L("refresh"), systemImage: "arrow.clockwise") }
                .controlSize(.small)
            if !vaults.isEmpty {
                Button { showingConsistency = true } label: { Label(L("ui.consistency.5da885224c"), systemImage: "stethoscope") }
                    .controlSize(.small)
                    .help(L("ui.scan_and_safely_repair_inconsistent_local_records.4244dbc21d"))
            }
            Menu {
                if store.isFilteredByClear {
                    Button { store.restoreHistory() } label: { Label(L("ui.restore_history.58b8964a29"), systemImage: "clock.arrow.circlepath") }
                }
                Button { store.clearVisibleHistory() } label: { Label(L("ui.hide_history.74096f2142"), systemImage: "clock") }
                    .help(L("ui.hide_visible_entries_without_deleting_raw_logs.be25f23664"))
                if let onOpenLogs {
                    Button(action: onOpenLogs) { Label(L("ui.full_log.b7f86ed40d"), systemImage: "doc.text.magnifyingglass") }
                }
            } label: { Label(L("ui.more.a7420f9669"), systemImage: "ellipsis.circle") }
                .menuStyle(.borderlessButton)
                .fixedSize()
        }
    }

    private var topToolbar: some View {
        HStack(spacing: 8) {
            kpiPill(label: L("ui.running.db90792ce0"), value: store.currentRunningCount, icon: "arrow.triangle.2.circlepath", tint: .accentColor)
            kpiPill(label: L("ui.pending.ff1f5b13d3"), value: store.currentPendingCount, icon: "clock", tint: .secondary)
            kpiPill(label: L("ui.conflicts.d41976a3ea"), value: store.currentConflictCount, icon: "exclamationmark.triangle", tint: .orange)
            kpiPill(label: L("ui.current_failures.fbc50e566e"), value: store.currentFailedCount, icon: "xmark.circle", tint: .red)
            Spacer(minLength: 4)
            Text(store.auditHistoryAvailable ? L("ui.1_total_records.ef97202944", "\(store.auditTotal)") : L("ui.history_temporarily_unavailable_retrying.74338afcc6"))
                .font(.caption).foregroundStyle(.secondary).monospacedDigit()
        }
        .padding(.vertical, 2)
    }

    private func kpiPill(label: String, value: Int, icon: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Image(systemName: icon).foregroundStyle(value == 0 ? Color.secondary : tint).accessibilityHidden(true)
            Text(label).foregroundStyle(.secondary)
            Text("\(value)").fontWeight(.semibold).monospacedDigit().foregroundStyle(value == 0 ? Color.secondary : tint)
        }
        .font(.caption)
        .padding(.horizontal, 8).padding(.vertical, 4)
        .background(CDColor.Surface.elevated, in: RoundedRectangle(cornerRadius: CDRadius.sm))
        .accessibilityElement(children: .combine)
    }

    // MARK: - 筛选栏

    private var filterBar: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                HStack(spacing: 7) {
                    Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                    TextField(L("ui.search_names_paths_or_log_details.b59d9a7d86"), text: $store.searchText).textFieldStyle(.plain)
                    if !store.searchText.isEmpty {
                        Button { store.searchText = "" } label: { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                            .buttonStyle(.plain).help(L("ui.clear_search.4d75e7c6cf"))
                    }
                }
                .padding(6).background(CDColor.Surface.card, in: RoundedRectangle(cornerRadius: CDRadius.sm))
                .overlay(RoundedRectangle(cornerRadius: CDRadius.sm).strokeBorder(CDColor.Border.subtle))
                Toggle(isOn: $store.collapseRepeatedLists) {
                    Text(L("ui.collapse_duplicates.d22cfbd292")).font(.caption)
                }
                .toggleStyle(.checkbox)
                .help(L("ui.collapse_consecutive_directory_and_cache_refresh_rec.690a851bf2"))
            }
            HStack(spacing: 8) {
                Picker(L("ui.operation.c3b94a71fa"), selection: $store.selectedFilter) {
                    ForEach(SyncActivityFilter.allCases) { filter in Text(filter.title).tag(filter) }
                }.pickerStyle(.menu).controlSize(.small).frame(maxWidth: 190)
                Picker(L("ui.source.fcdba0f2a4"), selection: $store.selectedSourceFilter) {
                    ForEach(AuditSourceFilter.allCases) { source in Text(source.title).tag(source) }
                }.pickerStyle(.menu).controlSize(.small).frame(maxWidth: 190)
                Picker(L("ui.vault.3d62f29555"), selection: $store.selectedVaultId) {
                    Text(L("ui.all_libraries.a2e102f61b")).tag(String?.none)
                    ForEach(store.sortedVaults, id: \.id) { vault in Text(vault.name).tag(Optional(vault.id)) }
                }.pickerStyle(.menu).controlSize(.small).frame(maxWidth: 245)
                Spacer(minLength: 0)
                Button(L("ui.reset.24745fdfb2")) {
                    store.searchText = ""
                    store.selectedFilter = .all
                    store.selectedVaultId = nil
                    store.selectedSourceFilter = .all
                    store.clearTraceFilter()
                }.controlSize(.small)
            }
            .font(.caption)
        }
        .padding(7)
        .background(CDColor.Surface.elevated, in: RoundedRectangle(cornerRadius: CDRadius.md))
    }

    // MARK: - 活跃同步队列（仅在有条目时显示）

    private var activeQueueSection: some View {
        let queueItems = store.activeQueueItems
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "arrow.triangle.2.circlepath")
                    .font(.caption)
                    .foregroundColor(.accentColor)
                Text(L("ui.in_progress_pending.1cc88aef15"))
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                Spacer()
                Text(L("cache_pinned_items_unit", queueItems.count))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundColor(.secondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 5)
            .background(Color.accentColor.opacity(0.06))

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(queueItems) { item in
                        SyncActivityRow(
                            item: item,
                            onOpenConflicts: onOpenConflicts,
                            onOpenLogs: onOpenLogs,
                            onRetry: { onRetryItem?(item) },
                            onDismiss: { onDismissItem?(item) },
                            onReveal: { onRevealItem?(item) }
                        )
                        .padding(.horizontal, 16)
                        .padding(.vertical, 5)
                        Divider()
                            .padding(.leading, 52)
                    }
                }
            }
            .frame(maxHeight: 160)
        }
    }

    private var attentionQueueSection: some View {
        let attentionItems = store.attentionQueueItems
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundColor(.red)
                Text(L("ui.needs_attention_unsafe_writes_paused_to_protect_data.c6ee6dd23a"))
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.red)
                Spacer()
                Text(L("cache_pinned_items_unit", attentionItems.count))
                    .font(.caption2.weight(.semibold))
                    .monospacedDigit()
                    .foregroundColor(.red)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 5)
            .background(Color.red.opacity(0.07))

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(attentionItems) { item in
                        SyncActivityRow(
                            item: item,
                            onOpenConflicts: onOpenConflicts,
                            onOpenLogs: onOpenLogs,
                            onRetry: { onRetryItem?(item) },
                            onDismiss: { onDismissItem?(item) },
                            onReveal: { onRevealItem?(item) }
                        )
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        Divider()
                            .padding(.leading, 52)
                    }
                }
            }
            .frame(maxHeight: 110)
        }
    }

    private var deadLetterSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.octagon.fill")
                    .font(.caption)
                    .foregroundColor(.red)
                Text(L("ui.terminal_blocked_operations_manual_attention.e8d2ffddc7"))
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.secondary)
                Spacer()
                Text(L("cache_pinned_items_unit", store.filteredDeadLetters.count))
                    .font(.caption2)
                    .monospacedDigit()
                    .foregroundColor(.red)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 5)
            .background(Color.red.opacity(0.06))

            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(store.filteredDeadLetters) { dl in
                        HStack(spacing: 10) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundColor(.red)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(localizedDeadLetterOperation(dl.operationType))
                                        .font(.caption.weight(.semibold))
                                    Text(dl.vaultName)
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                        .padding(.horizontal, 5)
                                        .padding(.vertical, 1)
                                        .background(Capsule().fill(Color.secondary.opacity(0.12)))
                                    if let reason = dl.reason, !reason.isEmpty {
                                        Text(localizedDeadLetterReason(reason))
                                            .font(.caption2)
                                            .foregroundColor(.orange)
                                    }
                                    Text(L("ui.retried_1_times.87afd1c4c9", "\(dl.retryCount)"))
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }
                                Text(dl.errorMessage ?? dl.objectId)
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .lineLimit(1)
                                    .truncationMode(.middle)
                            }
                            Spacer()
                            HStack(spacing: 6) {
                                Button(L("ui.requeue.aa345e0308")) {
                                    store.retryDeadLetter(dl)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                                Button(L("ui.dismiss.0a9e4cffb0")) {
                                    store.dismissDeadLetter(dl)
                                }
                                .buttonStyle(.borderless)
                                .controlSize(.small)
                                .foregroundColor(.secondary)
                                .help(L("ui.remove_only_the_local_blocked_task_no_remote_files_a.e9ed3b3c72"))
                            }
                        }
                        .padding(.horizontal, 16)
                        .padding(.vertical, 6)
                        Divider()
                    }
                }
            }
            .frame(maxHeight: 130)
        }
    }

    // MARK: - 全量操作历史表

    private var auditHistorySection: some View {
        let entries = store.collapsedAuditEntries
        return VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 10) {
                Text(L("ui.time_source.5ac5428fea")).frame(width: 68, alignment: .leading)
                Text(L("ui.operation.c3b94a71fa")).frame(width: 88, alignment: .leading)
                Text(L("ui.file_vault.f0e2b94cfe")).frame(maxWidth: .infinity, alignment: .leading)
                Text(L("ui.result.d6b21bc2f2")).frame(width: 70, alignment: .trailing)
                Text(L("ui.time.caa588b266")).frame(width: 54, alignment: .trailing)
            }
            .font(.caption.weight(.semibold))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 12).padding(.vertical, 10)
            .background(CDColor.Surface.elevated)

            Divider()

            if entries.isEmpty {
                emptyHistoryState
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(entries.enumerated()), id: \.element.id) { index, collapsed in
                            let entry = collapsed.entry
                            Button {
                                store.selectedEntry = store.selectedEntry?.id == entry.id ? nil : entry
                            } label: {
                                AuditEntryRow(
                                entry: entry,
                                repeatCount: collapsed.repeatCount,
                                vaultName: entry.vaultId.flatMap { store.vaultNamesById[$0] },
                                protocolName: entry.vaultId.flatMap { store.vaultProtocolsById[$0] },
                                isEven: index.isMultiple(of: 2),
                                isSelected: store.selectedEntry?.id == entry.id
                            )
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityAddTraits(store.selectedEntry?.id == entry.id ? .isSelected : [])
                            Divider()
                                .opacity(0.5)
                        }
                    }
                }
            }
            Divider()
            CDPageFooter(page: store.auditPage, total: store.auditTotal, pageSize: SyncActivityStore.pageSize,
                         visibleCount: entries.count, onPage: store.goToAuditPage)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var emptyHistoryState: some View {
        VStack(spacing: 10) {
            Image(systemName: store.isFilteredByClear ? "sparkles" : "clock.arrow.circlepath")
                .font(.system(size: 28))
                .foregroundColor(.secondary.opacity(0.8))

            Text(store.isFilteredByClear ? L("ui.older_entries_hidden_waiting_for_new_activity.0cedcde8e7") : L("ui.no_matching_activity.aabfef8346"))
                .font(.headline)
                .foregroundColor(.secondary)

            Text(
                store.isFilteredByClear
                    ? L("ui.browse_fetch_upload_download_move_or_delete_in_finde.dbff2dba60")
                    : L("ui.finder_listing_fetching_uploading_downloading_moving.90a9c66fbc")
            )
            .font(.caption)
            .foregroundColor(.secondary)
            .multilineTextAlignment(.center)
            .frame(maxWidth: 420)

            if store.isFilteredByClear {
                Button(L("ui.restore_visible_history.bd799c403d")) {
                    store.restoreHistory()
                }
                .controlSize(.small)
                .padding(.top, 2)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding()
    }
}

// MARK: - 单行操作记录

private struct AuditEntryRow: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    let entry: OperationAuditEntry
    let repeatCount: Int
    let vaultName: String?
    let protocolName: String?
    let isEven: Bool
    let isSelected: Bool

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            VStack(alignment: .leading, spacing: 4) {
                Text(localizedAuditTimestamp(entry, includeDate: false)).font(.system(size: 11, design: .monospaced)).foregroundStyle(.secondary)
                Text(localizedAuditSource(entry.source)).font(.caption2.weight(.medium)).foregroundStyle(sourceColor)
            }.frame(width: 68, alignment: .leading)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Image(systemName: entry.opSymbolName).font(.caption).foregroundStyle(opColor)
                    Text(auditActionLabel(entry)).font(.caption.weight(.semibold)).lineLimit(1)
                }
                Text(locationInfo.label).font(.caption2).foregroundStyle(locationInfo.color).lineLimit(1)
            }.frame(width: 88, alignment: .leading)

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(primaryTitle).font(.callout.weight(.medium)).lineLimit(1).truncationMode(.middle)
                    if repeatCount > 1 { Text("×\(repeatCount)").font(.caption2.weight(.medium)).foregroundStyle(.secondary) }
                }
                HStack(spacing: 5) {
                    if let vaultName, !vaultName.isEmpty { Text(vaultName).lineLimit(1) }
                    if let protocolName { Text(protocolName).lineLimit(1) }
                    if let size = localizedAuditSize(entry) { Text(size).monospacedDigit().lineLimit(1) }
                }.font(.caption2).foregroundStyle(.secondary)
                if entry.isHistoryAttention {
                    Text(auditFailureSummary(entry)).font(.caption2).foregroundStyle(Color.orange).lineLimit(1)
                }
            }.frame(maxWidth: .infinity, alignment: .leading)

            resultBadge.frame(width: 70, alignment: .trailing)
            Text(durationText).font(.system(size: 11, design: .monospaced)).foregroundStyle(durationColor)
                .frame(width: 54, alignment: .trailing)
        }
        .padding(.horizontal, 12).padding(.vertical, 9)
        .background(rowBackground)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    @ViewBuilder
    private var pathFlowView: some View {
        let flow = resolvedFlow
        HStack(spacing: 4) {
            if let fromText = flow.from {
                Text(fromText)
                    .font(.caption2)
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let toText = flow.to {
                Image(systemName: "arrow.forward")
                    .font(.system(size: 8, weight: .semibold))
                    .foregroundColor(.secondary.opacity(0.7))
                Text(toText)
                    .font(.caption2)
                    .foregroundColor(.primary.opacity(0.75))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            if let note = flow.note {
                Text(note)
                    .font(.caption2)
                    .foregroundColor(.secondary.opacity(0.8))
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
    }

    private var resolvedFlow: (from: String?, to: String?, note: String?) {
        let localPath = (entry.path != "-" && entry.path != primaryTitle) ? entry.path : nil
        let remotePath = entry.remote != "-" ? entry.remote : nil
        let detail = entry.detail != "-" ? entry.detail : nil
        switch entry.op {
        case "UPLOAD":
            return (localPath.map { L("ui.local_1.65ce1cc904", "\($0)") } ?? L("vault_status_local"), remotePath.map { L("ui.remote_1.5c8cb856c2", "\($0)") } ?? L("ui.remote.0552ebb4ee"), detail)
        case "DOWNLOAD":
            if entry.cache == "HIT" { return (L("ui.existing_local_content.68c8e5b0f8"), nil, nil) }
            if entry.isPreviewRead { return (L("ui.preview_read.deaf8d86e0"), nil, nil) }
            if !entry.isNetworkRead { return (L("ui.historical_read.d7bd1b97c2"), nil, detail) }
            return (remotePath.map { L("ui.remote_1.5c8cb856c2", "\($0)") } ?? L("ui.remote.0552ebb4ee"), L("ui.system_delivery.76107831e5"), nil)
        case "MOVE":
            if let localPath, let remotePath {
                return (localPath, remotePath, detail)
            }
            return (localPath ?? remotePath, detail, nil)
        case "DELETE":
            return (localPath ?? remotePath, L("ui.deleted.e8250ae78f"), detail)
        case "MKDIR":
            return (nil, remotePath ?? localPath, detail)
        default:
            if let localPath, let remotePath {
                return (localPath, remotePath, detail)
            }
            return (localPath ?? remotePath, nil, detail)
        }
    }

    private var locationBadge: some View {
        let info = locationInfo
        return HStack(spacing: 3) {
            Image(systemName: info.symbol)
                .font(.system(size: 9))
            Text(info.label)
                .font(.caption2.weight(.medium))
        }
        .foregroundColor(info.color)
        .padding(.horizontal, 5)
        .padding(.vertical, 2)
        .background(RoundedRectangle(cornerRadius: 4).fill(info.color.opacity(0.12)))
    }

    private var locationInfo: (label: String, symbol: String, color: Color) {
        if entry.isHistoryAttention { return (L("file_op_filter_failed"), "exclamationmark.circle", .orange) }
        if entry.isSkipped { return (L("ui.skipped.0b3a03ee85"), "minus.circle", .secondary) }
        if entry.op == "UPLOAD" {
            return entry.result == "OK" ? (L("ui.confirmed.5b53965342"), "icloud.and.arrow.up", .green)
                : (L("ui.queued.d9d52c4169"), "clock", .orange)
        }
        if entry.op == "DOWNLOAD" {
            if entry.isPreviewRead { return (L("ui.preview.68dd3b5daf"), "eye", .secondary) }
            if entry.cache == "HIT" { return (L("ui.local_read.584fe56cde"), "internaldrive", .secondary) }
            if entry.isRangeRead { return (L("ui.range_read.eed0e0e579"), "arrow.down.circle", .teal) }
            if entry.isCompletedNetworkTransfer { return (L("ui.delivered.349c02281f"), "icloud.and.arrow.down", .teal) }
            return (L("ui.read_event.18a057402a"), "doc.text", .secondary)
        }
        return (L("ui.diagnostic.bd14f3b98c"), "doc.text", .secondary)
    }

    private var durationText: String {
        guard let ms = entry.durationMs else { return "-" }
        if ms >= 1000 {
            return L("ui.duration_seconds", localizedNumber(Double(ms) / 1000.0, digits: 1))
        }
        return "\(ms)ms"
    }

    private var durationColor: Color {
        if entry.isFailure { return .red }
        if entry.isConflict { return .orange }
        return .secondary
    }

    private var rowBackground: Color {
        if isSelected {
            return Color.accentColor.opacity(0.13)
        }
        if entry.isFailure {
            return Color.red.opacity(0.05)
        }
        if entry.isConflict {
            return Color.orange.opacity(0.06)
        }
        return isEven ? Color.clear : Color(nsColor: .controlBackgroundColor).opacity(0.35)
    }

    private var primaryTitle: String {
        entry.file == "-" ? entry.path : entry.file
    }

    private var secondaryLine: String {
        var parts: [String] = []
        if entry.path != "-" && entry.path != primaryTitle {
            parts.append(L("ui.path_1.0e23dbb2b6", "\(entry.path)"))
        }
        if entry.remote != "-" {
            parts.append(L("ui.remote_1.fd149dc95b", "\(entry.remote)"))
        }
        if entry.detail != "-" {
            parts.append(entry.detail)
        }
        return parts.isEmpty ? "-" : parts.joined(separator: "  ·  ")
    }

    private var cacheBadge: some View {
        let color: Color = {
            switch entry.cache {
            case "HIT":      return .green
            case "MISS":     return .blue
            case "FALLBACK": return .orange
            default:         return .secondary
            }
        }()
        return Text(entry.cache)
            .font(.caption2.weight(.medium))
            .foregroundColor(color)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(entry.cache == "-" ? .clear : color.opacity(0.12)))
    }

    private var cryptoBadge: some View {
        let isEnc = entry.crypto.contains("ENCRYPTED")
        let label: String = {
            if entry.crypto == "ENCRYPTED(.c9s)" { return L("ui.encrypted_c9s.b5c44f29c6") }
            if entry.crypto == "ENCRYPTED" { return L("ui.encrypted.f5d511d7d6") }
            if entry.crypto == "PLAIN" { return L("ui.plaintext.8adbb6bc83") }
            return entry.crypto
        }()
        let color: Color = isEnc ? .indigo : .secondary
        return Text(label)
            .font(.caption2)
            .foregroundColor(color)
            .lineLimit(1)
            .padding(.horizontal, 5)
            .padding(.vertical, 1)
            .background(RoundedRectangle(cornerRadius: 4).fill(isEnc ? color.opacity(0.12) : .clear))
    }

    private var resultBadge: some View {
        let color: Color = {
            if entry.isFailure { return .red }
            if entry.isConflict { return .orange }
            if entry.isSkipped { return .secondary }
            return .green
        }()
        let label: String = {
            if entry.isFailure { return L("file_op_filter_failed") }
            if entry.isConflict { return L("ui.conflict.95f1298583") }
            if entry.isSkipped { return L("ui.skipped.0b3a03ee85") }
            if entry.result == "OK" { return L("success") }
            if entry.result == "QUEUED" { return L("ui.queued.d9d52c4169") }
            return entry.result
        }()
        return Text(label)
            .font(.caption2.weight(.semibold))
            .foregroundColor(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.14)))
    }

    private var sourceColor: Color {
        switch entry.source {
        case "访达": return .blue
        case "应用": return .purple
        case "云端": return .teal
        case "缓存": return .gray
        default:     return .secondary
        }
    }

    private var opColor: Color {
        if entry.isFailure { return .red }
        if entry.isConflict { return .orange }
        switch entry.op {
        case "UPLOAD":   return .blue
        case "DOWNLOAD": return .teal
        case "DELETE":   return .red
        case "MOVE":     return .indigo
        case "MKDIR":    return .green
        default:         return .secondary
        }
    }
}

// MARK: - 底部详情面板

private struct AuditEntryDetailPane: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    let entry: OperationAuditEntry
    let protocolName: String?
    let vaultName: String?
    let onFocusTrace: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Label(L("ui.log_details.4a835c34a0"), systemImage: "doc.text.magnifyingglass").font(.headline)
                Spacer()
                Button(action: onClose) { Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary) }
                    .buttonStyle(.plain).help(L("ui.close_details.a7c9d17e46"))
            }
            .padding(14)
            Divider()
            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Label(auditActionLabel(entry), systemImage: entry.opSymbolName)
                        .font(.subheadline.weight(.semibold)).foregroundStyle(entry.isFailure ? Color.red : (entry.isConflict ? Color.orange : Color.accentColor))
                    Text(entry.file == "-" ? entry.path : entry.file)
                        .font(.headline).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        if entry.traceId != "-" {
                            Button(action: onFocusTrace) { Label(L("ui.trace.02257c7a67"), systemImage: "point.topleft.down.curvedto.point.bottomright.up") }.controlSize(.small)
                        }
                        Button(L("ui.copy_log.1b7f3b310d")) {
                            NSPasteboard.general.clearContents()
                            NSPasteboard.general.setString(entry.rawLine, forType: .string)
                        }.controlSize(.small)
                    }
                    Divider()
                    detailRow(L("ui.time.10fb4d2699"), localizedAuditTimestamp(entry, includeDate: true))
                    detailRow(L("ui.source.fcdba0f2a4"), localizedAuditSource(entry.source))
                    detailRow(L("ui.vault_protocol.80b350f069"), [vaultName, protocolName].compactMap { $0 }.joined(separator: " · "))
                    detailRow(L("ui.result.d6b21bc2f2"), entry.result)
                    detailRow(L("ui.status_time.eaa51734c8"), httpAndDurationText)
                    detailRow(L("ui.cache_encryption.47b7d4ab78"), "\(entry.cache) · \(entry.crypto)")
                    if entry.isHistoryAttention { detailRow(L("ui.failure_reason.79e7b92efc"), auditFailureSummary(entry)) }
                    if let value = entry.detailField("remoteReadMs"), let ms = Int(value) { detailRow(L("ui.remote_read_and_decryption.61fc0cefae"), L("ui.duration_seconds", localizedNumber(Double(ms) / 1000, digits: 2))) }
                    Divider()
                    Text(L("ui.technical_details.106f857e34")).font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    detailRow("Trace ID", entry.traceId)
                    detailRow(L("ui.local_folder_path.85dcd41485"), entry.path)
                    detailRow(L("ui.remote_encrypted_path.6fca389ac8"), entry.remote)
                    detailRow(L("ui.additional_details.add8dc56c8"), entry.detail)
                    Text(entry.rawLine).font(.system(size: 10.5, design: .monospaced)).foregroundStyle(.secondary)
                        .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                        .padding(10).frame(maxWidth: .infinity, alignment: .leading)
                        .background(CDColor.Surface.elevated, in: RoundedRectangle(cornerRadius: CDRadius.sm))
                }
                .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            }
        }
        .background(CDColor.Surface.card)
    }

    private var httpAndDurationText: String {
        let http = entry.httpStatus.map(String.init) ?? "-"
        let dur = entry.durationMs.map { "\($0)ms" } ?? "-"
        let size = localizedAuditSize(entry).map { " · \($0)" } ?? ""
        return "\(http) / \(dur)\(size)"
    }

    private func detailCell(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(label)
                .font(.caption2)
                .foregroundColor(.secondary)
            Text(value)
                .font(.caption)
                .textSelection(.enabled)
                .lineLimit(1)
        }
    }

    private func detailRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label)
                .font(.caption2)
                .foregroundColor(.secondary)
                .frame(width: 82, alignment: .leading)
            Text(value)
                .font(.caption)
                .textSelection(.enabled)
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

// MARK: - 活跃队列行

private struct SyncActivityRow: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    let item: SyncActivityItem
    let onOpenConflicts: (() -> Void)?
    let onOpenLogs: (() -> Void)?
    let onRetry: () -> Void
    let onDismiss: () -> Void
    let onReveal: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            Image(systemName: item.kind.symbolName)
                .font(.title3)
                .foregroundColor(iconColor)
                .frame(width: 24)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(item.displayName)
                        .font(.callout.weight(.medium))
                        .lineLimit(1)
                    Text(item.vaultName)
                        .font(.caption2)
                        .foregroundColor(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Capsule().fill(Color.secondary.opacity(0.12)))
                    if !item.relativePath.isEmpty {
                        Text(item.relativePath)
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                }
                statusDetail
            }

            Spacer()

            HStack(spacing: 6) {
                if item.phase == .conflict, let onOpenConflicts {
                    Button(L("ui.conflict_center.6a61ca8f33"), action: onOpenConflicts)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                if item.canRetry {
                    Button(L("vault_card_retry"), action: onRetry)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                }
                if item.canDismiss {
                    Button(L("ui.dismiss.0a9e4cffb0"), action: onDismiss)
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .help(L("ui.remove_only_the_blocked_queue_task_no_remote_files_a.51e8c1164f"))
                }
                if item.phase == .failed, let onOpenLogs {
                    Button(L("tab_logs"), action: onOpenLogs)
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
                if item.canRevealInFinder {
                    Button(L("ui.show.520bd3e959"), action: onReveal)
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                }
            }
        }
    }

    @ViewBuilder
    private var statusDetail: some View {
        switch item.phase {
        case .running:
            if let progress = item.progress {
                ProgressView(value: progress)
                    .frame(maxWidth: 220)
            } else {
                Text(L("ui.1_in_progress.caa4d927d4", "\(item.kind.localizedTitle)"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
        case .retryWait:
            let seconds = max(0, Int((item.nextAttemptAt?.timeIntervalSinceNow ?? 0).rounded()))
            let suffix = item.lastErrorMessage.map { " · \($0)" } ?? ""
            Text(L("ui.retry_in_1_s_attempt_2_3.abeeacd026", "\(seconds)", "\(item.retryCount)", "\(suffix)"))
                .font(.caption)
                .foregroundColor(.orange)
                .lineLimit(2)
        case .conflict:
            Text(item.lastErrorMessage == "Remote revision changed; conflict awaits resolution" || item.lastErrorMessage == "远端版本已变更，待处理冲突" ? L("ui.remote_revision_changed_conflict_awaits_resolution.8ffc677e46") : (item.lastErrorMessage ?? L("ui.remote_version_conflict.5d861db751")))
                .font(.caption)
                .foregroundColor(.orange)
        case .failed:
            if item.isDeletionProofRequired {
                VStack(alignment: .leading, spacing: 2) {
                    Text(L("ui.delete_awaiting_verification.bb78e5b649"))
                        .font(.caption.weight(.semibold))
                    Text(L("ui.read_only_verification_deletion_intent_is_retained_a.d4f802d1b1"))
                        .font(.caption2)
                }
                .foregroundColor(.orange)
            } else {
            let raw = item.lastErrorMessage ?? L("ui.sync_failed.58879d004c")
            let display = raw.contains("outside the persisted deletion snapshot")
                ? L("ui.deletion_blocked_remote_folder_contains_items_outsid.d11b4fdbc1")
                : raw
            Text(display)
                .font(.caption)
                .foregroundColor(.red)
                .lineLimit(2)
            }
        case .queued:
            Text(L("ui.waiting_for_1.c0fb195db4", "\(item.kind.localizedTitle)"))
                .font(.caption)
                .foregroundColor(.secondary)
        case .completed:
            Text(L("ui.1_completed.6afd2ab30b", "\(item.kind.localizedTitle)"))
                .font(.caption)
                .foregroundColor(.green)
        }
    }

    private var iconColor: Color {
        switch item.phase {
        case .running:   return .accentColor
        case .conflict:  return .orange
        case .failed:    return item.isDeletionProofRequired ? .orange : .red
        case .retryWait: return .orange
        case .queued:    return .secondary
        case .completed: return .green
        }
    }
}

// Source keys are persisted and used for filtering. Translate only their presentation.
private func localizedAuditSource(_ source: String) -> String {
    switch source {
    case "访达": return L("ui.finder.6fffcff66a")
    case "云端": return L("ui.remote.0552ebb4ee")
    case "缓存": return L("cat_cache")
    case "应用": return L("ui.app.6d46de03fc")
    case "系统": return L("cat_system")
    default: return source
    }
}

private func auditActionLabel(_ entry: OperationAuditEntry) -> String {
    if entry.op == "DOWNLOAD" {
        if entry.isPreviewRead { return L("ui.preview.68dd3b5daf") }
        if entry.cache == "HIT" && !entry.isFailure { return L("ui.local_read.584fe56cde") }
        if entry.isRangeRead { return L("ui.range_read.37349934e1") }
        return L("file_op_type_download")
    }
    if entry.op == "UPLOAD" { return entry.result == "QUEUED" ? L("ui.upload_queued.573cfd32e3") : L("file_op_type_upload") }
    switch entry.op {
    case "LIST": return L("ui.folder_check.a5cf293216")
    case "RESOLVE": return L("ui.path_diagnostics.21e440c367")
    case "MOVE": return L("file_op_type_move")
    case "DELETE": return L("file_op_type_delete")
    case "MKDIR": return L("ui.new_folder.a535b11a79")
    default: return entry.op
    }
}
private func auditFailureSummary(_ entry: OperationAuditEntry) -> String {
    let phase = entry.detailField("phase") ?? "-"
    let reason = entry.detailField("reason") ?? "-"
    let phaseName: String
    switch phase {
    case "prepare", "localLookup": phaseName = L("ui.preparation_lookup.2a35343d38")
    case "localRead": phaseName = L("ui.local_read.584fe56cde")
    case "remoteRead": phaseName = L("ui.remote_read.b1c78cc68d")
    case "handoff": phaseName = L("ui.system_handoff.333c8413b5")
    case "execute": phaseName = L("ui.background_execution.1dbf0bf9b8")
    case "uploadPipeline": phaseName = L("ui.upload_processing.0591548acd")
    case "downloadPipeline": phaseName = L("ui.download_processing.de16851d4f")
    default: phaseName = phase == "-" ? L("ui.stage_not_recorded.7d1846a172") : phase
    }
    let reasonName: String
    switch reason {
    case "revision": reasonName = L("ui.revision_changed.c55a0d5f0e")
    case "authentication": reasonName = L("ui.authentication_failed.db238e8cca")
    case "permission": reasonName = L("ui.permission_denied.4bd9abd8f1")
    case "rateLimited": reasonName = L("ui.rate_limited.4d214914e2")
    case "timedOut", "timeout": reasonName = L("ui.timed_out.afc9448eda")
    case "network": reasonName = L("ui.network_error.d589103397")
    case "localIO": reasonName = L("ui.local_i_o.70999655b8")
    case "serverError": reasonName = L("ui.server_error.c16d820137")
    case "cancelled": reasonName = L("file_op_status_cancelled")
    case "-", "unknown", "operationFailed": reasonName = L("ui.cause_not_recorded_inspect_details.082b5b9152")
    default: reasonName = reason
    }
    return [phaseName, reasonName, entry.httpStatus.map { "HTTP \($0)" }, entry.detailField("finderCode").map { "Finder \($0)" }]
        .compactMap { $0 }.joined(separator: " · ")
}

/// Human-readable labels for existing WAL code values. Never change the persisted values.
func localizedDeadLetterOperation(_ value: String) -> String {
    switch value.lowercased() {
    case "upload", "createfile": return L("file_op_type_upload")
    case "download": return L("file_op_type_download")
    case "delete", "deletefile", "deletedirectory": return L("file_op_type_delete")
    case "move", "movefile", "movedirectory": return L("file_op_type_move")
    case "rename": return L("file_op_type_rename")
    case "modify", "modifycontent": return L("file_op_type_modify")
    case "createdir", "createdirectory", "mkdir": return L("ui.create_folder.345a331cfe")
    case "copy": return L("file_op_type_copy")
    default: return value
    }
}
private func localizedDeadLetterReason(_ value: String) -> String {
    switch value {
    case "permanent-failure": return L("ui.permanent_failure.c7cc67fe97")
    case "auth-required": return L("ui.authorization_required.3bf6c52aa6")
    default: return value
    }
}
