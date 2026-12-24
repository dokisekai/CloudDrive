import SwiftUI
import AppKit
import UniformTypeIdentifiers
import CloudDriveContracts
import CloudDriveCore

/// Online vault browser; Finder owns materialization and offline retention.
///
/// 严格分层：所有文件操作通过宿主注入的 VFS 闭包执行，不直接 import SQLite3 或 CloudDriveStorage。
struct VaultFileBrowserView: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    let vaultId: String
    let vaultName: String
    let isEncrypted: Bool
    let isBaiduVault: Bool

    var onPrepareVault: (() async throws -> Void)? = nil
    var onListDirectory: (String, Bool) async throws -> [VirtualFileItem]
    var onListAllDirectories: () throws -> [(id: String, path: String)]
    var onInspectItem: (String) throws -> VaultFileDiagnostic
    var onPreviewItem: (VirtualFileItem) async throws -> Void
    var onUploadFiles: ([URL], String) async throws -> Void
    var onReplaceFileContent: (VirtualFileItem, URL) async throws -> Void
    var onCreateFolder: (String, String) async throws -> Void
    var onRenameItem: (VirtualFileItem, String) async throws -> Void
    var onMoveItem: (VirtualFileItem, String) async throws -> Void
    var onDeleteItem: (VirtualFileItem) async throws -> Void
    var onDownloadItem: (VirtualFileItem) async throws -> Void
    var onRevealInFinder: (VirtualFileItem) -> Void
    var onClose: (() -> Void)? = nil

    @State private var pathStack: [(id: String, name: String)] = [("ROOT", "")]
    @State private var items: [VirtualFileItem] = []
    @State private var selectedItemIds: Set<String> = []
    @State private var diagnostic: VaultFileDiagnostic? = nil
    @State private var showInspector: Bool = false
    @State private var showConsistencyScan = false
    @State private var hoveredItemId: String? = nil
    @State private var isLoading: Bool = false
    @State private var lastRemoteCheck: Date? = nil
    @State private var listingGeneration = UUID()
    @State private var loadFailureMessage: String? = nil
    @State private var loadRetryAt: Date? = nil
    @State private var errorMessage: String? = nil
    @State private var lastActionLog: String? = nil
    @State private var isGridView: Bool = false
    @State private var deleteTargets: [VirtualFileItem] = []

    @State private var showNewFolderSheet: Bool = false
    @State private var newFolderName: String = ""

    @State private var renameTarget: VirtualFileItem? = nil
    @State private var showRenameSheet: Bool = false
    @State private var renameText: String = ""

    @State private var moveTarget: VirtualFileItem? = nil
    @State private var showMoveSheet: Bool = false
    @State private var availableDirectories: [(id: String, path: String)] = []
    @State private var selectedMoveDestId: String = "ROOT"

    @State private var searchText: String = ""
    @State private var isDropTargeted: Bool = false
    // Only a signed fixture build and an exact dedicated test vault may expose
    // the old app-side test actions. The diagnostic browser always opens read-only.
    @State private var testFileActionsEnabled = false
    private var mayExposeTestFileActions: Bool {
        FileSlotTimelineFeature.isLiveFixtureAdmissionCompiled && FileSlotTimelineFeature.isLiveFixtureVault(vaultId)
    }
    private var allowsTestFileActions: Bool { mayExposeTestFileActions && testFileActionsEnabled }

    private enum SortField: String {
        case name, size
    }
    @State private var sortField: SortField = .name
    @State private var sortAscending: Bool = true


    private var currentDir: (id: String, name: String) {
        let entry = pathStack.last ?? ("ROOT", "")
        return (entry.id, breadcrumbName(entry))
    }

    private func breadcrumbName(_ entry: (id: String, name: String)) -> String {
        entry.id == "ROOT" ? L("ui.root.ff4177844e") : entry.name
    }

    private var filteredItems: [VirtualFileItem] {
        let q = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let base = q.isEmpty ? items : items.filter { $0.name.localizedCaseInsensitiveContains(q) }
        return base.sorted { a, b in
            if a.isDirectory != b.isDirectory { return a.isDirectory }
            let cmp: ComparisonResult
            switch sortField {
            case .name:
                cmp = a.name.localizedStandardCompare(b.name)
            case .size:
                if a.size == b.size { cmp = a.name.localizedStandardCompare(b.name) }
                else { cmp = a.size < b.size ? .orderedAscending : .orderedDescending }
            }
            return sortAscending ? (cmp == .orderedAscending) : (cmp == .orderedDescending)
        }
    }

    private var selectedItem: VirtualFileItem? {
        guard let id = selectedItemIds.first else { return nil }
        return items.first { $0.id == id }
    }

    private var selectedItems: [VirtualFileItem] {
        items.filter { selectedItemIds.contains($0.id) }
    }

    private var totalFilteredBytes: Int64 {
        filteredItems.reduce(0) { $0 + ($1.isDirectory ? 0 : $1.size) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 12) {
                CDPageHeading(title: vaultName,
                              subtitle: "",
                              icon: "folder.badge.gearshape", tint: .accentColor)
                Spacer(minLength: 8)
                Label(allowsTestFileActions ? L("ui.test_actions.17582f44de") : L("ui.read_only.d1992997cf"),
                      systemImage: allowsTestFileActions ? "flask" : "lock")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(allowsTestFileActions ? Color.orange : Color.secondary)
                if mayExposeTestFileActions {
                    Toggle(L("ui.enable_test_actions.631b3cd6f7"), isOn: $testFileActionsEnabled)
                        .toggleStyle(.switch).controlSize(.small)
                }
            }
            .padding(.horizontal, 18).padding(.top, 10).padding(.bottom, 6)
            toolbarBar
            GeometryReader { geometry in
                if showInspector && geometry.size.width < 780 {
                    VSplitView {
                        fileTablePane.frame(minHeight: 140, maxHeight: .infinity)
                        diagnosticInspectorPane.frame(minHeight: 150, idealHeight: 220, maxHeight: 340)
                    }
                } else {
                    HSplitView {
                        fileTablePane.frame(minWidth: 350, maxWidth: .infinity, maxHeight: .infinity)
                        if showInspector {
                            diagnosticInspectorPane.frame(minWidth: 240, idealWidth: 300, maxWidth: 380)
                        }
                    }
                }
            }
            .background(CDColor.Surface.card, in: RoundedRectangle(cornerRadius: CDRadius.md))
            .overlay(RoundedRectangle(cornerRadius: CDRadius.md).strokeBorder(CDColor.Border.subtle))
            .clipShape(RoundedRectangle(cornerRadius: CDRadius.md))
            .padding(.horizontal, 22)
            .padding(.top, 4)
            statusFooterBar
                .padding(.horizontal, 8)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .task(id: vaultId) {
            testFileActionsEnabled = false
            pathStack = [("ROOT", "")]
            selectedItemIds.removeAll()
            diagnostic = nil
            await prepareAndLoad()
        }
        .onChange(of: currentDir.id) { _, _ in
            // Search is scoped to the current folder, and old selection IDs cannot follow navigation.
            searchText = ""
            selectedItemIds.removeAll()
            diagnostic = nil
        }
        .onChange(of: searchText) { _, _ in
            selectedItemIds.formIntersection(Set(filteredItems.map(\.id)))
            refreshDiagnostic(for: selectedItemIds.first)
        }
        .sheet(isPresented: $showConsistencyScan) {
            StoreConsistencyView(vaults: [(id: vaultId, name: vaultName)], initialVaultId: vaultId, startsInRemoteMode: true)
                .id(vaultId)
        }
        .onChange(of: testFileActionsEnabled) { _, enabled in
            if !enabled {
                showNewFolderSheet = false
                showRenameSheet = false
                showMoveSheet = false
                deleteTargets.removeAll()
                isDropTargeted = false
            }
        }
        .sheet(isPresented: $showNewFolderSheet) {
            newFolderSheet
        }
        .sheet(isPresented: $showRenameSheet) {
            if let target = renameTarget {
                renameSheet(for: target)
            }
        }
        .sheet(isPresented: $showMoveSheet) {
            if let target = moveTarget {
                moveSheet(for: target)
            }
        }
        .alert(L("ui.operation_failed.eb0fbf31ef"), isPresented: Binding(
            get: { errorMessage != nil },
            set: { if !$0 { errorMessage = nil } }
        )) {
            Button(L("ui.ok.3215dae8cc"), role: .cancel) { errorMessage = nil }
        } message: {
            Text(errorMessage ?? "")
        }
        .alert(L("ui.confirm_permanent_deletion.7b2b4f9dbd"), isPresented: Binding(
            get: { allowsTestFileActions && !deleteTargets.isEmpty },
            set: { if !$0 { deleteTargets.removeAll() } }
        )) {
            Button(L("cancel"), role: .cancel) { deleteTargets.removeAll() }
            Button(L("ui.delete_permanently.77b500bb1c"), role: .destructive) {
                guard allowsTestFileActions else { return }
                let targets = deleteTargets
                deleteTargets.removeAll()
                Task {
                    await perform(actionName: targets.count == 1 ? L("ui.delete_1.be0c4853a9", "\(targets[0].name)") : L("ui.delete_1_items.3d31f77b7d", "\(targets.count)")) {
                        var succeeded: [String] = []
                        var failures: [String] = []
                        for target in targets {
                            try Task.checkCancellation()
                            do {
                                try await onDeleteItem(target)
                                succeeded.append(target.id)
                            } catch is CancellationError {
                                throw CancellationError()
                            } catch {
                                // Independent selections retain their own exact
                                // version checks. A stale item should not abort
                                // deletion of every remaining confirmed target.
                                failures.append("\(isolatedConfirmationName(target.name)): \(UIError(error))")
                            }
                        }
                        selectedItemIds.subtract(succeeded)
                        await reloadDirectory()
                        if !failures.isEmpty {
                            throw NSError(domain: "CloudDrive.BatchDelete", code: 1, userInfo: [NSLocalizedDescriptionKey: L("ui.1_items_could_not_be_deleted.deff9371a8", "\(failures.count)") + failures.prefix(5).joined(separator: "\n")])
                        }
                    }
                }
            }
        } message: {
            if deleteTargets.count == 1, let target = deleteTargets.first {
                Text(L("ui.permanently_delete_1_its_remote_data_will_be_deleted.7e19ff931e", isolatedConfirmationName(target.name)))
            } else {
                Text(L("ui.permanently_delete_the_1_selected_items_remote_data_.ac743140ed", localizedInteger(deleteTargets.count)))
            }
        }
        .overlay {
            if allowsTestFileActions && isDropTargeted {
                ZStack {
                    RoundedRectangle(cornerRadius: 12)
                        .fill(Color.accentColor.opacity(0.08))
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(style: StrokeStyle(lineWidth: 2, dash: [6, 4]))
                                .foregroundColor(.accentColor)
                        )
                        .padding(8)
                    VStack(spacing: 8) {
                        Image(systemName: "arrow.up.doc.fill")
                            .font(.system(size: 32))
                            .foregroundColor(.accentColor)
                        Text(L("ui.release_to_upload_into_1.7751b8fb42", "\(currentDir.name)"))
                            .font(.headline)
                            .foregroundColor(.accentColor)
                    }
                }
                .allowsHitTesting(false)
            }
        }
        .onDrop(of: [.fileURL], isTargeted: $isDropTargeted) { providers in
            handleDroppedFiles(providers)
        }
        .background {
            Group {
                Button("") {
                    Task { await prepareAndLoad(forceRefresh: true) }
                }
                .keyboardShortcut("r", modifiers: .command)

                if allowsTestFileActions {
                    Button("") {
                        newFolderName = ""
                        showNewFolderSheet = true
                    }
                    .keyboardShortcut("n", modifiers: [.command, .shift])

                    Button("") {
                        pickAndUploadFiles()
                    }
                    .keyboardShortcut("u", modifiers: .command)

                    Button("") {
                        let targets = selectedItems
                        if !targets.isEmpty {
                            deleteTargets = targets
                        }
                    }
                    .keyboardShortcut(.delete, modifiers: .command)

                }

                Button("") {
                    selectedItemIds = Set(filteredItems.map(\.id))
                }
                .keyboardShortcut("a", modifiers: .command)

                Button("") {
                    showInspector.toggle()
                }
                .keyboardShortcut("i", modifiers: .command)

                Button("") {
                    guard pathStack.count > 1 else { return }
                    pathStack.removeLast()
                    selectedItemIds.removeAll()
                    Task { await reloadDirectory() }
                }
                .keyboardShortcut(.upArrow, modifiers: .command)

                Button("") {
                    if let target = selectedItem {
                        if target.isDirectory {
                            pathStack.append((target.id, target.name))
                            selectedItemIds.removeAll()
                            Task { await reloadDirectory() }
                        } else if allowsTestFileActions {
                            Task { await perform(actionName: L("ui.view_1.d161816d5a", "\(target.name)")) { try await onPreviewItem(target) } }
                        } else {
                            onRevealInFinder(target)
                        }
                    }
                }
                .keyboardShortcut(.return, modifiers: [])

                Button("") {
                    if let target = selectedItem, !target.isDirectory {
                        if allowsTestFileActions {
                            Task { await perform(actionName: L("ui.view_1.d161816d5a", "\(target.name)")) { try await onPreviewItem(target) } }
                        } else { onRevealInFinder(target) }
                    }
                }
                .keyboardShortcut(.space, modifiers: [])
            }
            .opacity(0)
            .allowsHitTesting(false)
        }
    }

    private func handleDroppedFiles(_ providers: [NSItemProvider]) -> Bool {
        guard allowsTestFileActions, loadFailureMessage == nil, !providers.isEmpty else { return false }
        let targetDirId = currentDir.id
        let group = DispatchGroup()
        let urlLock = NSLock()
        var urls: [URL] = []

        for provider in providers where provider.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) {
            group.enter()
            provider.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { item, _ in
                defer { group.leave() }
                if let data = item as? Data,
                   let url = URL(dataRepresentation: data, relativeTo: nil) {
                    urlLock.withLock { urls.append(url) }
                } else if let url = item as? URL {
                    urlLock.withLock { urls.append(url) }
                }
            }
        }
        group.notify(queue: .main) {
            guard !urls.isEmpty else { return }
            Task {
                await perform(actionName: L("ui.upload_1_dragged_items.76bd615524", "\(urls.count)")) {
                    try await onUploadFiles(urls, targetDirId)
                    await reloadDirectory(forceRefresh: false)
                }
            }
        }
        return true
    }

    private func toggleSort(_ field: SortField) {
        if sortField == field {
            sortAscending.toggle()
        } else {
            sortField = field
            sortAscending = true
        }
    }

    private func sortHeaderButton(_ title: String, field: SortField, alignment: Alignment) -> some View {
        Button {
            toggleSort(field)
        } label: {
            HStack(spacing: 3) {
                Text(title)
                if sortField == field {
                    Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8, weight: .bold))
                }
            }
            .frame(maxWidth: .infinity, alignment: alignment)
        }
        .buttonStyle(.plain)
    }

    private var toolbarBar: some View {
        VStack(spacing: 9) {
        HStack(spacing: 10) {
            if let onClose {
                Button(action: onClose) {
                    Image(systemName: "chevron.backward")
                        .help(L("ui.back_to_overview.d076765d35"))
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
            }

            Button {
                guard pathStack.count > 1 else { return }
                pathStack.removeLast()
                Task { await reloadDirectory() }
            } label: {
                Image(systemName: "arrow.up")
            }
            .disabled(pathStack.count <= 1)
            .help(L("ui.go_to_parent_folder.9809487a44"))

            HStack(spacing: 5) {
                if pathStack.count > 2 {
                    Menu {
                        ForEach(Array(pathStack.dropLast().enumerated()), id: \.offset) { index, crumb in
                            Button(breadcrumbName(crumb)) {
                                pathStack = Array(pathStack.prefix(index + 1))
                                Task { await reloadDirectory() }
                            }
                        }
                    } label: { Label(L("ui.ancestors.d7ec9da048"), systemImage: "ellipsis") }
                    .fixedSize()
                    Image(systemName: "chevron.forward").font(.caption2).foregroundStyle(.secondary)
                } else if pathStack.count == 2 {
                    Button(breadcrumbName(pathStack[0])) {
                        pathStack = Array(pathStack.prefix(1))
                        Task { await reloadDirectory() }
                    }.buttonStyle(.plain).font(.callout)
                    Image(systemName: "chevron.forward").font(.caption2).foregroundStyle(.secondary)
                }
                Text(currentDir.name).font(.callout.weight(.semibold))
                    .lineLimit(1).truncationMode(.middle)
            }
            .help(pathStack.map { breadcrumbName($0) }.joined(separator: " / "))
            Spacer(minLength: 0)
        }
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(L("ui.search_this_folder.ba804588c6"), text: $searchText).textFieldStyle(.plain)
            }
            .padding(7)
            .background(CDColor.Surface.card, in: RoundedRectangle(cornerRadius: CDRadius.sm))
            .overlay(RoundedRectangle(cornerRadius: CDRadius.sm).strokeBorder(CDColor.Border.subtle))
            .frame(maxWidth: 230)
            if !searchText.isEmpty {
                Button { searchText = "" } label: { Image(systemName: "xmark.circle.fill") }
                    .buttonStyle(.plain).help(L("ui.clear_search.4d75e7c6cf"))
            }
            Spacer(minLength: 0)

            Picker(L("ui.view.b34e721c2f"), selection: $isGridView) {
                Image(systemName: "list.bullet").tag(false)
                Image(systemName: "square.grid.2x2").tag(true)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .controlSize(.small)
            .frame(width: 64)
            .help(L("ui.switch_between_list_and_icon_views.da80a40a0f"))

            if allowsTestFileActions {
                Button {
                    pickAndUploadFiles()
                } label: {
                    Label(L("file_op_type_upload"), systemImage: "arrow.up.doc")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .disabled(isLoading || loadFailureMessage != nil)

                Button {
                    newFolderName = ""
                    showNewFolderSheet = true
                } label: {
                    Image(systemName: "folder.badge.plus")
                }
                .controlSize(.small)
                .help(L("ui.new_folder.49091a39e4"))
                .disabled(isLoading || loadFailureMessage != nil)

            }

            Button {
                Task { await prepareAndLoad(forceRefresh: true) }
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .controlSize(.small)
            .help(L("ui.reconnect_and_force_refresh_remote_folder.5e1177876a"))

            if let item = selectedItem {
                Button { onRevealInFinder(item) } label: {
                    Label(L("ui.finder.6fffcff66a"), systemImage: "folder")
                }
                .controlSize(.small)
            }
            Menu {
                Button { showInspector.toggle() } label: {
                    Label(showInspector ? L("ui.hide_details.a321bdc62a") : L("ui.show_details.b50bac3d4b"), systemImage: "info.circle")
                }
                Button { showConsistencyScan = true } label: {
                    Label(L("ui.consistency_scan.30fb52b147"), systemImage: "stethoscope")
                }.disabled(isLoading)
            } label: { Image(systemName: "ellipsis.circle") }
            .menuStyle(.borderlessButton).fixedSize()
            .help(L("ui.more_viewing_options.fb3aa5daa9"))
        }
        }
        .padding(.horizontal, 18)
        .padding(.vertical, 12)
    }

    @ViewBuilder
    private var fileTablePane: some View {
        if isLoading {
            VStack(spacing: 10) {
                ProgressView()
                Text(L("ui.connecting_and_decrypting_1.71dbc3f68f", "\(vaultName)"))
                    .font(.callout)
                    .foregroundColor(.secondary)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if let failure = loadFailureMessage {
            VStack(spacing: 12) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .font(.system(size: 36))
                    .foregroundColor(.orange)
                Text(L("ui.unable_to_open_file_manager.a0ed1994e8"))
                    .font(.headline)
                Text(failure)
                    .font(.callout)
                    .foregroundColor(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 460)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let seconds = max(0, Int((loadRetryAt?.timeIntervalSince(context.date) ?? 0).rounded(.up)))
                    Button(seconds > 0 ? L("ui.cooldown_1_s.1409d0a6df", localizedInteger(seconds)) : L("ui.retry_now.79d2fa9c2f")) {
                        Task { await prepareAndLoad() }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(seconds > 0)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if filteredItems.isEmpty {
            VStack(spacing: 8) {
                Image(systemName: "folder")
                    .font(.system(size: 38))
                    .foregroundColor(.secondary.opacity(0.6))
                Text(searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? L("ui.this_folder_is_empty.643fe67c4d") : L("ui.no_matching_files.94c9421988"))
                    .font(.headline)
                    .foregroundColor(.secondary)
                if !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    Button(L("ui.clear_search.4d75e7c6cf")) { searchText = "" }.buttonStyle(.bordered)
                } else {
                    Text(allowsTestFileActions ? L("ui.use_test_upload_or_new_folder.8ca5f870f8") : L("ui.create_or_upload_files_in_finder.3575ad4b97"))
                        .font(.caption).foregroundColor(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if isGridView {
            ScrollView {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 112, maximum: 140), spacing: 14)], spacing: 16) {
                    ForEach(filteredItems, id: \.id) { item in
                        let isSelected = selectedItemIds.contains(item.id)
                        let iconInfo = fileIcon(for: item)
                        VStack(spacing: 6) {
                            ZStack(alignment: .topTrailing) {
                                Image(systemName: iconInfo.name)
                                    .font(.system(size: 40, weight: .regular))
                                    .foregroundColor(iconInfo.color)
                                    .frame(width: 64, height: 52)
                            }
                            Text(item.name)
                                .font(.caption)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .truncationMode(.middle)
                            if !item.isDirectory {
                                Text(ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                                    .font(.system(size: 9.5))
                                    .foregroundColor(.secondary)
                            }
                        }
                        .padding(8)
                        .frame(maxWidth: .infinity, minHeight: 108, alignment: .top)
                        .background(
                            RoundedRectangle(cornerRadius: 10)
                                .fill(isSelected ? Color.accentColor.opacity(0.16) : Color.clear)
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 10)
                                .stroke(isSelected ? Color.accentColor.opacity(0.45) : Color.clear, lineWidth: 1)
                        )
                        .contentShape(Rectangle())
                        .onTapGesture(count: 2) {
                            if item.isDirectory {
                                pathStack.append((item.id, item.name))
                                selectedItemIds.removeAll()
                                Task { await reloadDirectory() }
                            } else if allowsTestFileActions {
                                Task { await perform(actionName: L("ui.view_1.d161816d5a", "\(item.name)")) { try await onPreviewItem(item) } }
                            } else {
                                onRevealInFinder(item)
                            }
                        }
                        .onTapGesture {
                            if NSEvent.modifierFlags.contains(.command) {
                                if isSelected { selectedItemIds.remove(item.id) } else { selectedItemIds.insert(item.id) }
                            } else {
                                selectedItemIds = [item.id]
                            }
                            refreshDiagnostic(for: selectedItemIds.first)
                        }
                        .contextMenu {
                            itemContextMenu(for: item)
                        }
                    }
                }
                .padding(18)
            }
        } else {
            VStack(spacing: 0) {
                // 可点击排序列头
                HStack(spacing: 10) {
                    sortHeaderButton(L("ui.name.dd4dc4c5a9"), field: .name, alignment: .leading)
                    if allowsTestFileActions {
                        Text(L("ui.actions.49d15d1b91"))
                            .frame(width: 58, alignment: .center)
                    }
                    sortHeaderButton(L("ui.size.0e196b481a"), field: .size, alignment: .trailing)
                        .frame(width: 82)
                }
                .font(.caption.weight(.semibold))
                .foregroundColor(.secondary)
                .padding(.horizontal, 18)
                .padding(.vertical, 6)
                .background(Color(nsColor: .controlBackgroundColor).opacity(0.6))
                Divider()

                List(filteredItems, id: \.id, selection: $selectedItemIds) { item in
                    let isHovered = hoveredItemId == item.id
                    HStack(spacing: 10) {
                        Image(nsImage: NSWorkspace.shared.icon(for: item.isDirectory ? .folder : (UTType(filenameExtension: (item.name as NSString).pathExtension) ?? .data)))
                            .resizable().scaledToFit().frame(width: 24, height: 24)
                            .accessibilityHidden(true)
                        Text(item.name)
                            .font(.body)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()

                        // Test-only quick actions; production uses Finder/context menu.
                        if allowsTestFileActions {
                        HStack(spacing: 4) {
                            if allowsTestFileActions && !item.isDirectory {
                                Button {
                                    Task { await perform(actionName: L("ui.view_1.d161816d5a", "\(item.name)")) { try await onPreviewItem(item) } }
                                } label: {
                                    Image(systemName: "eye")
                                        .font(.caption)
                                }
                                .buttonStyle(.borderless)
                                .help(L("ui.decrypted_preview.b076e0aa79"))
                            }
                            Button {
                                onRevealInFinder(item)
                            } label: {
                                Image(systemName: "folder")
                                    .font(.caption)
                            }
                            .buttonStyle(.borderless)
                            .help(L("ui.show_in_finder.219b5444e5"))
                        }
                        .opacity(isHovered || selectedItemIds.contains(item.id) ? 1.0 : 0.5)
                        .frame(width: 58, alignment: .center)
                        }

                        Text(item.isDirectory ? "—" : ByteCountFormatter.string(fromByteCount: item.size, countStyle: .file))
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundColor(.secondary)
                            .frame(width: 82, alignment: .trailing)

                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                    .onHover { hovering in
                        if hovering {
                            hoveredItemId = item.id
                        } else if hoveredItemId == item.id {
                            hoveredItemId = nil
                        }
                    }
                    .onTapGesture(count: 2) {
                        if item.isDirectory {
                            pathStack.append((item.id, item.name))
                            Task { await reloadDirectory() }
                        } else if allowsTestFileActions {
                            Task { await perform(actionName: L("ui.view_1.d161816d5a", "\(item.name)")) { try await onPreviewItem(item) } }
                        } else {
                            onRevealInFinder(item)
                        }
                    }
                    .contextMenu {
                        itemContextMenu(for: item)
                    }
                }
                .listStyle(.inset)
                .alternatingRowBackgrounds()
                .onChange(of: selectedItemIds) { newIds in
                    refreshDiagnostic(for: newIds.first)
                }
            }
        }
    }

    @ViewBuilder
    private func itemContextMenu(for item: VirtualFileItem) -> some View {
        let multiCount = selectedItemIds.contains(item.id) ? selectedItemIds.count : 1
        if !allowsTestFileActions {
            if item.isDirectory {
                Button(L("ui.open_folder.67ff46deef")) {
                    pathStack.append((item.id, item.name))
                    selectedItemIds.removeAll()
                    Task { await reloadDirectory() }
                }
            }
            Button(L("ui.copy_name.7146fe12d7")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.name, forType: .string)
            }
            Button(L("ui.open_vault_in_finder.c88c85c0d7")) { onRevealInFinder(item) }
        } else if multiCount > 1 {
            Button(L("ui.download_1_items.0459459f7a", "\(multiCount)")) {
                let targets = selectedItems.filter { !$0.isDirectory }
                Task {
                    await perform(actionName: L("ui.download_1_items.b0a2c1760d", "\(targets.count)")) {
                        for t in targets { try await onDownloadItem(t) }
                    }
                }
            }
            Divider()
            Button(L("ui.delete_1_selected_items.065a2edab4", "\(multiCount)"), role: .destructive) {
                deleteTargets = selectedItems
            }
        } else {
            if item.isDirectory {
                Button(L("ui.open_folder.67ff46deef")) {
                    pathStack.append((item.id, item.name))
                    selectedItemIds.removeAll()
                    Task { await reloadDirectory() }
                }
            } else {
                Button(L("ui.view_decrypted_preview.b277c8c52e")) {
                    Task { await perform(actionName: L("ui.view_1.d161816d5a", "\(item.name)")) { try await onPreviewItem(item) } }
                }
                Button(L("ui.download_locally.42a32e400a")) {
                    Task { await perform(actionName: L("ui.download_1.d55cac3d0e", "\(item.name)")) { try await onDownloadItem(item) } }
                }
                Button(L("ui.replace_file_contents.58aaa5b7d1")) {
                    pickAndReplaceContent(for: item)
                }
            }
            Divider()
            Button(L("ui.rename.65b53b238d")) {
                renameText = item.name
                renameTarget = item
                showRenameSheet = true
            }
            Button(L("ui.move_to.9bd02fc3ea")) {
                prepareMoveSheet(for: item)
            }
            Button(L("ui.copy_name.bd2fdd93fb")) {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(item.name, forType: .string)
                lastActionLog = L("ui.copied_name_1.57fb07c968", "\(item.name)")
            }
            Button(L("ui.show_in_finder.219b5444e5")) {
                onRevealInFinder(item)
            }
            Divider()
            Button(L("file_op_type_delete"), role: .destructive) {
                deleteTargets = [item]
            }
        }
    }

    private func fileIcon(for item: VirtualFileItem) -> (name: String, color: Color) {
        if item.isDirectory { return ("folder.fill", .accentColor) }
        let ext = (item.name as NSString).pathExtension.lowercased()
        switch ext {
        case "png", "jpg", "jpeg", "gif", "webp", "heic", "svg":
            return ("photo.fill", .indigo)
        case "mp4", "mov", "mkv", "avi", "webm":
            return ("film.fill", .purple)
        case "mp3", "wav", "flac", "m4a", "aac":
            return ("waveform", .pink)
        case "pdf":
            return ("doc.richtext.fill", .red)
        case "md", "txt", "rtf", "log", "textclipping":
            return ("doc.text.fill", .blue)
        case "zip", "tar", "gz", "7z", "rar", "vsix", "dmg":
            return ("archivebox.fill", .brown)
        case "sh", "command", "bat", "py", "js", "ts", "swift", "json", "yaml", "yml":
            return ("terminal.fill", .orange)
        default:
            return ("doc.fill", .secondary)
        }
    }

    private var diagnosticInspectorPane: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label(L("ui.path_and_encryption_diagnostics.f820ca218e"), systemImage: isEncrypted ? "lock.shield" : "doc.text.magnifyingglass")
                    .font(.headline)
                Spacer()
            }
            Divider()

            if let diag = diagnostic {
                let item = items.first { $0.id == diag.fileId }
                ScrollView {
                    VStack(alignment: .leading, spacing: 10) {
                        if allowsTestFileActions, let item, !item.isDirectory {
                            HStack(spacing: 6) {
                                Button(L("conflict_banner_open")) {
                                    Task { await perform(actionName: L("ui.view_1.d161816d5a", "\(item.name)")) { try await onPreviewItem(item) } }
                                }
                                Button(L("file_op_type_download")) {
                                    Task { await perform(actionName: L("ui.download_1.d55cac3d0e", "\(item.name)")) { try await onDownloadItem(item) } }
                                }
                                Button(L("file_op_type_move")) {
                                    prepareMoveSheet(for: item)
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            Divider()
                        }
                        diagRow(L("ui.name.dd4dc4c5a9"), item?.name ?? diag.displayName)
                        diagRow(L("ui.type.61721962e9"), diag.isDirectory ? L("ui.folder.8497977f45") : L("ui.file.9588151a85"))
                        diagRow(L("ui.vault_mode.05588ed32c"), diag.isEncryptedVault ? L("ui.encrypted_vault_cryptomator.618f78829f") : L("ui.plaintext_passthrough.ecd91478ab"))
                        diagRow(L("ui.plaintext_logical_path.d8ac983bc6"), diag.cleartextPath, monospaced: true)
                        diagRow(L("ui.remote_encrypted_path.6fca389ac8"), item?.remotePath ?? L("ui.unassigned.965162be36"), monospaced: true)
                        diagRow(L("ui.shortened_long_name_c9s.304b71f3e8"), diag.isShortenedName ? L("ui.yes.4e00e01840") : L("ui.no.739dd5875e"))
                        diagRow(L("ui.size.0e196b481a"), diag.isDirectory ? "—" : ByteCountFormatter.string(fromByteCount: item?.size ?? diag.size, countStyle: .file))
                        diagRow("ETag", item?.etag ?? L("ui.none.2d0077683b"), monospaced: true)
                        if let err = diag.lastErrorMessage, !err.isEmpty {
                            diagRow(L("ui.recent_errors.229671aed3"), err)
                        }
                        if let cipher = item?.remotePath {
                            Button {
                                NSPasteboard.general.clearContents()
                                NSPasteboard.general.setString(cipher, forType: .string)
                                lastActionLog = L("ui.copied_encrypted_remote_path.4fde4fcffc")
                            } label: {
                                Label(L("ui.copy_remote_path.6712460f15"), systemImage: "doc.on.doc")
                            }
                            .controlSize(.small)
                            .padding(.top, 4)
                        }
                    }
                }
            } else {
                Text(L("ui.select_a_file_for_details.b5a2982750"))
                    .font(.caption)
                    .foregroundColor(.secondary)
                Spacer()
            }
        }
        .padding(14)
        .background(Color(nsColor: .controlBackgroundColor))
    }

    private var statusFooterBar: some View {
        HStack(spacing: 12) {
            let sizeText = totalFilteredBytes > 0 ? " · \(ByteCountFormatter.string(fromByteCount: totalFilteredBytes, countStyle: .file))" : ""
            if !selectedItemIds.isEmpty {
                Text(L("ui.1_of_2_items_selected_3.cf3492bfdf", "\(selectedItemIds.count)", "\(filteredItems.count)", "\(sizeText)"))
                    .font(.caption.weight(.medium))
                    .foregroundColor(.primary)
            } else {
                Text(L("ui.1_2_items_3.d4dce050c9", "\(vaultName)", "\(filteredItems.count)", "\(sizeText)"))
                    .font(.caption)
                    .foregroundColor(.secondary)
            }
            if let lastActionLog {
                Divider().frame(height: 12)
                Text(lastActionLog)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if isLoading {
                Label(L("ui.checking_remote.9b74a0c54d"), systemImage: "arrow.triangle.2.circlepath")
                    .foregroundStyle(.secondary)
            } else if loadFailureMessage != nil {
                Label(L("ui.remote_read_failed.41eafe890c"), systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
            } else if let lastRemoteCheck {
                Label(L("ui.remote_read_succeeded.b5a1cf4fe9"), systemImage: "checkmark.circle")
                    .foregroundStyle(CDColor.Status.mounted)
                Text(lastRemoteCheck, style: .time).foregroundStyle(.secondary)
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 6)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    private func diagRow(_ title: String, _ value: String, monospaced: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.caption)
                .foregroundColor(.secondary)
            Text(value)
                .font(monospaced ? .system(.caption, design: .monospaced) : .callout)
                .textSelection(.enabled)
        }
    }

    private var newFolderSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("ui.new_folder.49091a39e4"))
                .font(.headline)
            TextField(L("ui.enter_a_folder_name.a4dd87a06c"), text: $newFolderName)
                .textFieldStyle(.roundedBorder)
                .frame(width: 320)
            HStack {
                Spacer()
                Button(L("cancel")) { showNewFolderSheet = false }
                Button(L("file_op_type_create")) {
                    let name = newFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !name.isEmpty else { return }
                    showNewFolderSheet = false
                    Task {
                        await perform(actionName: L("ui.create_folder_1.4bea863bb0", "\(name)")) {
                            try await onCreateFolder(name, currentDir.id)
                            await reloadDirectory()
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
    }

    private func renameSheet(for target: VirtualFileItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("ui.rename_1.01d55d1dd5", "\(target.name)"))
                .font(.headline)
            TextField(L("ui.enter_a_new_name.ea1032208b"), text: $renameText)
                .textFieldStyle(.roundedBorder)
                .frame(width: 320)
            HStack {
                Spacer()
                Button(L("cancel")) { showRenameSheet = false; renameTarget = nil }
                Button(L("ui.ok.3215dae8cc")) {
                    let trimmed = renameText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty, trimmed != target.name else { showRenameSheet = false; renameTarget = nil; return }
                    showRenameSheet = false
                    renameTarget = nil
                    Task {
                        await perform(actionName: L("ui.rename_1_2.b4532d1f5e", "\(target.name)", "\(trimmed)")) {
                            try await onRenameItem(target, trimmed)
                            await reloadDirectory()
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
    }

    private func moveSheet(for target: VirtualFileItem) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L("ui.move_1_to.f874bfef1e", "\(target.name)"))
                .font(.headline)
            Picker(L("ui.destination_folder.f00874c088"), selection: $selectedMoveDestId) {
                ForEach(availableDirectories, id: \.id) { dir in
                    Text(dir.path).tag(dir.id)
                }
            }
            .frame(width: 380)
            HStack {
                Spacer()
                Button(L("cancel")) { showMoveSheet = false; moveTarget = nil }
                Button(L("file_op_type_move")) {
                    let destId = selectedMoveDestId
                    showMoveSheet = false
                    moveTarget = nil
                    guard destId != target.parentId else { return }
                    Task {
                        await perform(actionName: L("ui.move_1.56e84c2a27", "\(target.name)")) {
                            try await onMoveItem(target, destId)
                            await reloadDirectory()
                        }
                    }
                }
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
    }

    private func prepareMoveSheet(for target: VirtualFileItem) {
        guard allowsTestFileActions else { return }
        do {
            var dirs = try onListAllDirectories()
                .filter { $0.id != target.id }
            if !dirs.contains(where: { $0.id == "ROOT" }) {
                dirs.insert(("ROOT", L("ui.root.7b9fab1755")), at: 0)
            }
            availableDirectories = dirs
            selectedMoveDestId = dirs.first(where: { $0.id != target.parentId })?.id ?? "ROOT"
            moveTarget = target
            showMoveSheet = true
        } catch {
            errorMessage = UIError(error)
        }
    }

    private func pickAndUploadFiles() {
        guard allowsTestFileActions else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = true
        if panel.runModal() == .OK {
            let urls = panel.urls
            Task {
                await perform(actionName: L("ui.upload_1_files.6cab5f6f2a", "\(urls.count)")) {
                    try await onUploadFiles(urls, currentDir.id)
                    await reloadDirectory()
                }
            }
        }
    }

    private func pickAndReplaceContent(for item: VirtualFileItem) {
        guard allowsTestFileActions else { return }
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.prompt = L("ui.replace_content.a5dd1c0ef1")
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                await perform(actionName: L("ui.modify_1.778b9b3f3a", "\(item.name)")) {
                    try await onReplaceFileContent(item, url)
                    await reloadDirectory()
                }
            }
        }
    }

    private func isRateLimitError(_ error: Error) -> Bool {
        if let storage = error as? StorageError {
            return storage.isRateLimited
        }
        let ns = error as NSError
        if ns.domain == WebDAVError.errorDomain { return ns.code == 429 }
        let description = error.localizedDescription.lowercased()
        return description.contains("状态码 429") || description.contains("statuscode: 429")
            || description.contains("触发接口频控限制")
    }

    private func storageFailureMessage(_ error: Error) -> String {
        if isRateLimitError(error) {
            return isBaiduVault
                ? L("ui.baidu_netdisk_has_rate_limited_requests_please_retry.ecca705f1d")
                : L("ui.webdav_returned_http_429_retry_only_when_allowed_by_.52f317600f")
        }
        if !isBaiduVault {
            let ns = error as NSError
            let status = (error as? StorageError)?.statusCode ?? (ns.domain == WebDAVError.errorDomain ? ns.code : nil)
            switch status {
            case 404: return L("ui.webdav_path_not_found_check_the_mount_directory_and_.3c45705360")
            case 500, 502, 503, 504: return L("ui.webdav_server_or_upstream_read_failed_http_1_baidu_r.e596d283fd", "\(status ?? 500)")
            default: break
            }
        }
        return UIError(error)
    }

    private func prepareAndLoad(forceRefresh: Bool = false) async {
        isLoading = true
        loadFailureMessage = nil
        lastRemoteCheck = nil
        loadRetryAt = nil
        defer { isLoading = false }
        do {
            if let onPrepareVault { try await onPrepareVault() }
            await reloadDirectory(forceRefresh: forceRefresh)
        } catch {
            items = []
            selectedItemIds.removeAll()
            diagnostic = nil
            if let deadline = cooldownDeadline(for: error) {
                showCooldown(until: deadline)
            } else {
                let message = storageFailureMessage(error)
                loadFailureMessage = message
                lastActionLog = L("ui.connection_failed_1.c9b147b758", "\(message)")
            }
        }
    }

    private func cooldownDeadline(for error: Error) -> Date? {
        guard isBaiduVault, isRateLimitError(error) else { return nil }
        return AppState.baiduServerCooldown()?.retryAt
    }

    private func showCooldown(until deadline: Date) {
        loadRetryAt = deadline
        loadFailureMessage = L("ui.baidu_netdisk_has_temporarily_limited_requests_wait_.26c13ab396")
        lastActionLog = L("ui.rate_limited_waiting_for_server_cooldown.7043799c82")
    }

    private func reloadDirectory(forceRefresh: Bool = false) async {
        let generation = UUID()
        listingGeneration = generation
        let directory = currentDir
        isLoading = true
        lastRemoteCheck = nil
        defer { if listingGeneration == generation { isLoading = false } }
        do {
            let result = try await onListDirectory(directory.id, true)
            guard listingGeneration == generation, currentDir.id == directory.id else { return }
            lastRemoteCheck = Date()
            loadFailureMessage = nil
            loadRetryAt = nil
            items = result.sorted { lhs, rhs in
                if lhs.isDirectory != rhs.isDirectory { return lhs.isDirectory }
                return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
            }
            selectedItemIds.formIntersection(Set(filteredItems.map(\.id)))
            lastActionLog = L("ui.remote_folder_1_2_items.331164be3e", "\(directory.name)", "\(items.count)")
            if let firstSelected = selectedItemIds.first {
                refreshDiagnostic(for: firstSelected)
            }
        } catch {
            guard listingGeneration == generation, currentDir.id == directory.id else { return }
            items = []
            selectedItemIds.removeAll()
            diagnostic = nil
            if let deadline = cooldownDeadline(for: error) {
                showCooldown(until: deadline)
                return
            }
            let message = storageFailureMessage(error)
            loadFailureMessage = message
            loadRetryAt = nil
            lastActionLog = L("ui.directory_read_failed_1.ab9f2bfe61", "\(message)")
        }
    }

    private func refreshDiagnostic(for itemId: String?) {
        guard let itemId else {
            diagnostic = nil
            return
        }
        do {
            diagnostic = try onInspectItem(itemId)
        } catch {
            diagnostic = nil
            errorMessage = UIError(error)
        }
    }

    private func perform(actionName: String, _ action: () async throws -> Void) async {
        guard allowsTestFileActions else { return }
        do {
            try await action()
            lastActionLog = L("ui.success_1.7ed42aaea6", "\(actionName)")
        } catch {
            lastActionLog = L("ui.failed_1_2.27c4e5a632", "\(actionName)", "\(UIError(error))")
            errorMessage = UIError(error)
        }
    }

}
