import Foundation
import SwiftUI
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveSupport
import CloudDriveSync
import CloudDriveSystem

struct DeadLetterDisplayItem: Identifiable, Sendable, Equatable {
    let id: String
    let vaultId: String
    let vaultName: String
    let operationId: String
    let objectId: String
    let operationType: String
    let phase: String
    let reason: String?
    let errorMessage: String?
    let retryCount: Int
}

@MainActor
final class SyncActivityStore: ObservableObject {
    static let shared = SyncActivityStore()

    @Published private(set) var snapshot: SyncActivitySnapshot = .empty
    @Published private(set) var transferRootGroups: [SyncTransferRootGroup] = []
    static let pageSize = 50
    @Published private(set) var auditPage = 0
    @Published private(set) var auditTotal = 0
    @Published private(set) var auditHistoryAvailable = true
    @Published private(set) var transferHistoryAvailable = true
    @Published private(set) var completedPage = 0
    @Published private(set) var completedTotal = 0
    @Published private(set) var readPage = 0
    @Published private(set) var readTotal = 0
    private var auditAnchor: Int64?
    private var completedAnchor: Int64?
    private var readAnchor: Int64?

    func goToAuditPage(_ page: Int) {
        auditPage = max(0, page)
        if auditPage == 0 { auditAnchor = nil }
        selectedEntry = nil
        refreshNow()
    }
    func goToCompletedPage(_ page: Int) {
        completedPage = max(0, page)
        if completedPage == 0 { completedAnchor = nil }
        refreshNow()
    }
    func goToReadPage(_ page: Int) {
        readPage = max(0, page)
        if readPage == 0 { readAnchor = nil }
        refreshNow()
    }
    private func resetAuditPage() { auditPage = 0; auditAnchor = nil; selectedEntry = nil }

    @Published private(set) var auditEntries: [OperationAuditEntry] = []
    @Published private(set) var deadLetterItems: [DeadLetterDisplayItem] = []
    @Published private(set) var isFilteredByClear: Bool = false
    @Published var selectedTraceId: String? = nil
    @Published var selectedFilter: SyncActivityFilter = .all { didSet { if selectedFilter != oldValue { resetAuditPage(); scheduleRefresh() } } }
    @Published var selectedSourceFilter: AuditSourceFilter = .all { didSet { if selectedSourceFilter != oldValue { resetAuditPage(); scheduleRefresh() } } }
    @Published var selectedVaultId: String? = nil {
        didSet {
            guard selectedVaultId != oldValue else { return }
            resetAuditPage()
            scheduleRefresh()
        }
    }
    @Published var transferVaultId: String? = nil {
        didSet {
            if transferVaultId != oldValue { completedPage = 0; readPage = 0; completedAnchor = nil; readAnchor = nil; scheduleRefresh() }
        }
    }
    @Published private(set) var completedTransfers: [OperationAuditEntry] = []
    @Published private(set) var failedFinderReads: [OperationAuditEntry] = []
    @Published private(set) var transferHistoryHidden = false
    @Published var collapseRepeatedLists: Bool = true
    @Published private(set) var vaultNamesById: [String: String] = [:]
    @Published private(set) var vaultProtocolsById: [String: String] = [:]
    @Published var searchText: String = "" {
        didSet {
            guard searchText != oldValue else { return }
            resetAuditPage()
            scheduleRefresh()
        }
    }
    @Published var selectedEntry: OperationAuditEntry? = nil

    private var eventToken: UUID?
    private var darwinAuditToken: UUID?
    private var liveTransferToken: NSObjectProtocol?
    private var debounceTask: Task<Void, Never>?
    private var tickerTask: Task<Void, Never>?
    enum WatchScope: Hashable { case transfers, activity }
    private var watchScopes: Set<WatchScope> = []
    private var watchTask: Task<Void, Never>?
    private var auditLoadTask: Task<Void, Never>?

    /// 用户点击「清空」时记录的 `sync_audit_events.event_id` 游标；
    /// 仅影响界面展示，不删毁磁盘审计记录，不受日志轮转影响，可随时一键恢复。
    private let clearEventIdKey = "SyncActivityStore.clearedEventId"
    private let transferClearEventIdKey = "SyncActivityStore.hiddenCompletedTransfersEventId"
    private var transferClearEventId: Int64 = 0 {
        didSet {
            UserDefaults.standard.set(Int(transferClearEventId), forKey: transferClearEventIdKey)
            transferHistoryHidden = transferClearEventId > 0
        }
    }
    private var clearedEventId: Int64 = 0 {
        didSet {
            UserDefaults.standard.set(Int(clearedEventId), forKey: clearEventIdKey)
            isFilteredByClear = clearedEventId > 0
        }
    }

    private var vaultNameProvider: () -> [String: String] = { [:] }
    private var vaultProtocolProvider: () -> [String: String] = { [:] }
    private var snapshotLoader: ([String: String]) -> SyncActivitySnapshot = { _ in .empty }

    private init() {
        let saved = Int64(UserDefaults.standard.integer(forKey: clearEventIdKey))
        if saved > 0 {
            clearedEventId = saved
            isFilteredByClear = true
        }
        transferClearEventId = Int64(UserDefaults.standard.integer(forKey: transferClearEventIdKey))
        transferHistoryHidden = transferClearEventId > 0
        eventToken = DomainEventBus.shared.subscribe { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.scheduleRefresh()
            }
        }
        darwinAuditToken = DarwinEventNotifier.observe(DarwinEventNotifier.auditEventName) { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleRefresh()
            }
        }
        liveTransferToken = NotificationCenter.default.addObserver(
            forName: FileProgressPublisher.transferDidUpdateNotification, object: nil, queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                // 即使 watchTask 为 nil，进度更新也应该触发刷新
                self.scheduleRefresh()
            }
        }
    }

    deinit {
        if let eventToken {
            DomainEventBus.shared.unsubscribe(eventToken)
        }
        if let darwinAuditToken {
            DarwinEventNotifier.removeObserver(darwinAuditToken)
        }
        if let liveTransferToken {
            NotificationCenter.default.removeObserver(liveTransferToken)
        }
        debounceTask?.cancel()
        tickerTask?.cancel()
        watchTask?.cancel()
        auditLoadTask?.cancel()
    }

    func startWatching(_ scope: WatchScope) {
        watchScopes.insert(scope)
        refreshNow()
        guard watchTask == nil else { return }
        // 主刷新由跨进程 Darwin Notification 毫秒级驱动；此处仅保留 15s 低频兜底心跳。
        watchTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 15_000_000_000)
                guard !Task.isCancelled else { break }
                self?.refreshNow()
            }
        }
    }

    func stopWatching(_ scope: WatchScope) {
        watchScopes.remove(scope)
        guard watchScopes.isEmpty else { return }
        watchTask?.cancel()
        watchTask = nil
    }

    /// 清空当前界面展示的历史记录（移动 `event_id` 游标到最新位置，不删除 SQLite 原始数据）。
    func clearVisibleHistory() {
        clearedEventId = AuditEventStore.shared.latestEventId()
        selectedTraceId = nil
        resetAuditPage()
        auditEntries = []
        selectedEntry = nil
        refreshNow()
    }

    /// Hide completed transfers only; this never moves the activity-log cursor.
    func hideCompletedTransfers() {
        transferClearEventId = AuditEventStore.shared.latestEventId()
        completedTransfers = []
        completedPage = 0; completedAnchor = nil
        refreshNow()
    }

    func restoreCompletedTransfers() {
        transferClearEventId = 0
        completedPage = 0; completedAnchor = nil
        refreshNow()
    }

    /// 恢复显示最近历史记录（重置游标与链路过滤）。
    func restoreHistory() {
        clearedEventId = 0
        selectedTraceId = nil
        resetAuditPage()
        refreshNow()
    }

    func focusTrace(_ traceId: String) {
        guard !traceId.isEmpty, traceId != "-" else { return }
        selectedTraceId = traceId
        resetAuditPage()
        refreshNow()
    }

    func clearTraceFilter() {
        selectedTraceId = nil
        resetAuditPage()
        refreshNow()
    }

    func retryDeadLetter(_ item: DeadLetterDisplayItem) {
        _ = SyncManager.forVault(item.vaultId).retryDeadLetterOperation(operationId: item.operationId)
        refreshNow()
    }

    func dismissDeadLetter(_ item: DeadLetterDisplayItem) {
        _ = SyncManager.forVault(item.vaultId).dismissDeadLetterOperation(operationId: item.operationId)
        refreshNow()
    }

    /// 由 AppState 在启动时注入保险库名称映射与只读快照拉取闭包，避免 Store 反向持有 AppState。
    func configure(
        vaultNames: @escaping () -> [String: String],
        vaultProtocols: @escaping () -> [String: String] = { [:] },
        loader: @escaping ([String: String]) -> SyncActivitySnapshot
    ) {
        self.vaultNameProvider = vaultNames
        self.vaultProtocolProvider = vaultProtocols
        self.snapshotLoader = loader
        refreshNow()
    }

    func scheduleRefresh() {
        debounceTask?.cancel()
        debounceTask = Task { [weak self] in
            // 减少防抖延迟，使进度更新更及时（从 200ms 降至 100ms）
            try? await Task.sleep(nanoseconds: 100_000_000)
            guard !Task.isCancelled else { return }
            self?.refreshNow()
        }
    }

    func refreshNow() {
        let names = vaultNameProvider()
        if vaultNamesById != names { vaultNamesById = names }
        let protocols = vaultProtocolProvider()
        if vaultProtocolsById != protocols { vaultProtocolsById = protocols }
        if let selectedVaultId, names[selectedVaultId] == nil { self.selectedVaultId = nil }
        if let transferVaultId, names[transferVaultId] == nil { self.transferVaultId = nil }
        let next = snapshotLoader(names)
        self.snapshot = next
        // Read only when transfer center is visible. A missing/old acceptance graph
        // falls back to the original exact queue rows, never guessed path groups.
        if watchScopes.contains(.transfers) {
            let eligible = Dictionary(grouping: next.items.filter {
                $0.phase != .completed && ($0.kind == .upload || $0.kind == .createDirectory)
            }, by: \.vaultId)
            let groups = eligible.flatMap { vaultId, items in
                (try? SyncManager.forVault(vaultId).transferRootGroups(
                    vaultName: names[vaultId] ?? vaultId, activityItems: items)) ?? []
            }
            if transferRootGroups != groups { transferRootGroups = groups }
        }
        updateTicker(needsTicker: next.summary.runningCount > 0 || next.summary.retryWaitCount > 0)

        var collectedDeadLetters: [DeadLetterDisplayItem] = []
        for (vid, vname) in names {
            let manager = SyncManager.forVault(vid)
            var rows = manager.fetchDeadLetterOperations(limit: 500)
            var offset = rows.count
            while offset > 0 && offset.isMultiple(of: 500) {
                let next = manager.fetchDeadLetterOperations(limit: 500, offset: offset)
                rows.append(contentsOf: next)
                offset += next.count
                if next.count < 500 { break }
            }
            for row in rows {
                collectedDeadLetters.append(
                    DeadLetterDisplayItem(
                        id: "\(vid)|\(row.operationId)",
                        vaultId: vid,
                        vaultName: vname,
                        operationId: row.operationId,
                        objectId: row.objectId,
                        operationType: row.operationType,
                        phase: row.phase,
                        reason: row.reason,
                        errorMessage: row.errorMessage,
                        retryCount: row.retryCount
                    )
                )
            }
        }
        self.deadLetterItems = collectedDeadLetters

        auditLoadTask?.cancel()
        let minEventId = clearedEventId
        let activeTrace = selectedTraceId
        let activeFilter = selectedFilter
        let scope: AuditHistoryScope = activeTrace == nil ? activeFilter.historyScope : .all
        let activeVault = selectedVaultId
        let activeQuery = searchText
        let transferVault = transferVaultId
        let minTransferEventId = transferClearEventId
        let activeSource = selectedSourceFilter
        let requestedAuditPage = auditPage
        let requestedCompletedPage = completedPage
        let requestedReadPage = readPage
        let aAnchor = requestedAuditPage == 0 ? nil : auditAnchor
        let cAnchor = requestedCompletedPage == 0 ? nil : completedAnchor
        let rAnchor = requestedReadPage == 0 ? nil : readAnchor
        let pageSize = Self.pageSize
        auditLoadTask = Task.detached(priority: .utility) { [weak self] in
            let entries = AuditEventStore.shared.fetchPage(
                afterEventId: activeTrace == nil ? minEventId : 0,
                traceId: activeTrace, vaultId: activeVault, query: activeQuery,
                page: requestedAuditPage, pageSize: pageSize, anchor: aAnchor,
                scope: scope, source: activeSource.databaseFilter,
                mutationsOnly: activeTrace == nil && activeFilter == .mutations
            )
            guard !Task.isCancelled else { return }
            let transfers = AuditEventStore.shared.fetchPage(
                afterEventId: minTransferEventId, vaultId: transferVault, page: requestedCompletedPage,
                pageSize: pageSize, anchor: cAnchor, completedTransfersOnly: true
            )
            guard !Task.isCancelled else { return }
            let failedReads = AuditEventStore.shared.fetchPage(vaultId: transferVault, page: requestedReadPage,
                pageSize: pageSize, anchor: rAnchor, failedFinderReadsOnly: true)
            guard !Task.isCancelled else { return }
            await MainActor.run { [weak self] in
                guard let self, !Task.isCancelled else { return }
                if self.selectedVaultId == activeVault, self.selectedTraceId == activeTrace,
                   self.searchText == activeQuery, self.clearedEventId == minEventId, self.selectedFilter == activeFilter,
                   self.selectedSourceFilter == activeSource, self.auditPage == requestedAuditPage {
                    self.auditHistoryAvailable = entries.isAvailable
                    if entries.isAvailable {
                        self.auditEntries = entries.entries
                        self.auditTotal = entries.total
                        self.auditAnchor = entries.anchor
                        self.auditPage = entries.index
                        if let current = self.selectedEntry, !entries.entries.contains(where: { $0.id == current.id }) { self.selectedEntry = nil }
                    }
                }
                if self.transferVaultId == transferVault, self.transferClearEventId == minTransferEventId {
                    self.transferHistoryAvailable = transfers.isAvailable && failedReads.isAvailable
                    if transfers.isAvailable && self.completedPage == requestedCompletedPage {
                        self.completedTransfers = transfers.entries
                        self.completedTotal = transfers.total
                        self.completedAnchor = transfers.anchor
                        self.completedPage = transfers.index
                    }
                    if failedReads.isAvailable && self.readPage == requestedReadPage {
                        self.failedFinderReads = failedReads.entries
                        self.readTotal = failedReads.total
                        self.readAnchor = failedReads.anchor
                        self.readPage = failedReads.index
                    }
                }
            }
        }
    }

    private func updateTicker(needsTicker: Bool) {
        if needsTicker {
            guard tickerTask == nil else { return }
            tickerTask = Task { [weak self] in
                while !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 1_000_000_000)
                    guard !Task.isCancelled else { break }
                    self?.refreshNow()
                }
            }
        } else {
            tickerTask?.cancel()
            tickerTask = nil
        }
    }

    var filteredItems: [SyncActivityItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return snapshot.items.filter { item in
            if let selectedVaultId, item.vaultId != selectedVaultId { return false }
            if !query.isEmpty && !item.displayName.localizedCaseInsensitiveContains(query) && !item.relativePath.localizedCaseInsensitiveContains(query) {
                return false
            }
            switch selectedFilter {
            case .all, .allRecords:
                return true
            case .uploads:
                return item.kind == .upload
            case .downloads:
                return item.kind == .download
            case .lists:
                return false
            case .mutations:
                return item.kind == .delete || item.kind == .move || item.kind == .createDirectory
            case .attention:
                return item.phase == .conflict || item.phase == .failed || item.phase == .retryWait
            }
        }
    }

    // All search/source/operation filters run before SQL LIMIT; totals and rows agree.
    var filteredAuditEntries: [OperationAuditEntry] { auditEntries }

    var sortedVaults: [(id: String, name: String)] {
        vaultNamesById.map { (id: $0.key, name: $0.value) }.sorted {
            let order = $0.name.localizedStandardCompare($1.name)
            return order == .orderedSame ? $0.id < $1.id : order == .orderedAscending
        }
    }

    var filteredDeadLetters: [DeadLetterDisplayItem] {
        deadLetterItems.filter { selectedVaultId == nil || $0.vaultId == selectedVaultId }
    }

    /// 仅包含真正处于执行中/排队/重试等待的队列任务。
    var activeQueueItems: [SyncActivityItem] {
        filteredItems.filter { $0.phase == .running || $0.phase == .queued || $0.phase == .retryWait }
    }

    /// 异常阻塞或冲突状态的队列任务（含删除快照不一致等需人工关注项），与进行中队列严格分离。
    var attentionQueueItems: [SyncActivityItem] {
        scopedQueue.filter { $0.phase == .failed || $0.phase == .conflict }
    }

    var collapsedAuditEntries: [CollapsedAuditEntry] {
        let raw = filteredAuditEntries
        guard collapseRepeatedLists else {
            return raw.map { CollapsedAuditEntry(entry: $0, repeatCount: 1) }
        }
        var result: [CollapsedAuditEntry] = []
        result.reserveCapacity(raw.count)
        for entry in raw {
            if let last = result.last,
               entry.op == "LIST",
               last.entry.op == "LIST",
               last.entry.source == entry.source,
               last.entry.vaultId == entry.vaultId,
               last.entry.file == entry.file,
               last.entry.path == entry.path,
               last.entry.result == entry.result,
               last.entry.cache == entry.cache,
               last.entry.detail == entry.detail {
                result[result.count - 1].repeatCount += 1
            } else {
                result.append(CollapsedAuditEntry(entry: entry, repeatCount: 1))
            }
        }
        return result
    }

    var scopedQueue: [SyncActivityItem] {
        snapshot.items.filter { selectedVaultId == nil || $0.vaultId == selectedVaultId }
    }
    var currentRunningCount: Int { scopedQueue.filter { $0.phase == .running }.count }
    var currentPendingCount: Int { scopedQueue.filter { $0.phase == .queued || $0.phase == .retryWait }.count }
    var currentConflictCount: Int { scopedQueue.filter { $0.phase == .conflict }.count }
    var currentFailedCount: Int { scopedQueue.filter { $0.phase == .failed }.count }

}

struct CollapsedAuditEntry: Identifiable, Sendable {
    var id: String { entry.id }
    let entry: OperationAuditEntry
    var repeatCount: Int
}

enum SyncActivityFilter: String, CaseIterable, Identifiable, Sendable {
    case all
    case uploads
    case downloads
    case lists
    case mutations
    case attention
    case allRecords

    var id: String { rawValue }

    var historyScope: AuditHistoryScope {
        switch self {
        case .all: return .important
        case .uploads: return .uploads
        case .downloads: return .downloads
        case .attention: return .errors
        case .lists: return .diagnostics
        case .mutations, .allRecords: return .all
        }
    }

    var title: String {
        switch self {
        case .all:       return L("ui.key_activity.e282eee0f5")
        case .uploads:   return L("file_op_type_upload")
        case .downloads: return L("file_op_type_download")
        case .lists:     return L("ui.diagnostics.2feef27236")
        case .mutations: return L("ui.move_delete.e75073b0d9")
        case .attention: return L("ui.past_errors.7d438d41ce")
        case .allRecords: return L("ui.all_logs.c4352818d5")
        }
    }
}

enum AuditSourceFilter: String, CaseIterable, Identifiable, Sendable {
    nonisolated var databaseFilter: AuditEventStore.SourceFilter {
        switch self {
        case .all: return .all
        case .finder: return .finder
        case .app: return .app
        case .remoteOrCache: return .remoteOrCache
        }
    }

    case all
    case finder
    case app
    case remoteOrCache

    var id: String { rawValue }

    var title: String {
        switch self {
        case .all:           return L("ui.all_sources.6cb8f3a67a")
        case .finder:        return L("ui.finder.6fffcff66a")
        case .app:           return L("ui.app.6d46de03fc")
        case .remoteOrCache: return L("ui.remote_cache.35cdf100de")
        }
    }
}
