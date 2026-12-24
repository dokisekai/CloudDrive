import SwiftUI
import CloudDriveCore
import CloudDriveSync
import CloudDrivePersistence
import CloudDriveContracts

struct StoreConsistencyView: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    let vaults: [(id: String, name: String)]
    @Environment(\.dismiss) private var dismiss

    @State private var selectedVaultId: String = ""
    @State private var report: StoreConsistencyReport?
    @State private var isBusy = false
    @State private var notice: String?
    @State private var errorMessage: String?
    @State private var activeRequestId = UUID()
    @State private var remoteTab = false
    @State private var remoteReport: VaultConsistencyScanReport?
    @State private var remoteError: String?
    @State private var remoteTask: Task<Void, Never>?
    @State private var remoteRequestId = UUID()

    /// Browser entry passes its exact vault and opens remote mode immediately.
    /// No vault opening, connection preparation, or scan is triggered by this initializer.
    init(vaults: [(id: String, name: String)], initialVaultId: String? = nil, startsInRemoteMode: Bool = false) {
        self.vaults = vaults
        let selected = initialVaultId.flatMap { requested in vaults.first(where: { $0.id == requested })?.id } ?? vaults.first?.id ?? ""
        _selectedVaultId = State(initialValue: selected)
        _remoteTab = State(initialValue: startsInRemoteMode)
    }


    var body: some View {
        VStack(spacing: 0) {
            HStack {
                CDPageHeading(title: L("ui.consistency_diagnostics.23f6fedaab"), subtitle: L("ui.compare_local_records_with_cloud_directories.5284b04a0d"), icon: "stethoscope", tint: .teal)
                Spacer()
                if !vaults.isEmpty {
                    Picker(L("vault_default_suffix_vault"), selection: $selectedVaultId) {
                        ForEach(vaults, id: \.id) { vault in
                            Text(vault.name).tag(vault.id)
                        }
                    }
                    .frame(maxWidth: 220)
                }
                Button(L("log_btn_close")) { cancelRemoteScan(); dismiss() }
            }
            .padding()
            Divider()
            Picker(L("ui.diagnostic_scope.c6055b338b"), selection: $remoteTab) {
                Text(L("ui.local_records.dc93509f1e")).tag(false)
                Text(L("ui.remote_consistency.95a3ab1cea")).tag(true)
            }.pickerStyle(.segmented).padding(.horizontal).padding(.vertical, 6)
            Divider()
            if remoteTab {
                remotePanel
            } else {
            if report != nil, let errorMessage {
                Text(errorMessage)
                    .font(.caption)
                    .foregroundColor(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.top, 8)
            }
            if let notice {
                Text(notice)
                    .font(.caption)
                    .foregroundColor(.green)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal)
                    .padding(.top, 8)
            }

            if vaults.isEmpty {
                Spacer()
                Text(L("ui.no_vaults_available_for_diagnostics.3eecc17a16"))
                    .foregroundColor(.secondary)
                Spacer()
            } else if isBusy && report == nil {
                Spacer()
                ProgressView(L("ui.scanning.6ccf9e0ebe"))
                    .controlSize(.small)
                Spacer()
            } else if let report {
                HStack(spacing: 12) {
                    Text(L("ui.issues_found_1.f61ecbcba8", "\(report.issues.count)"))
                    Text(L("ui.safe_to_repair_1.8b8d5143ec", "\(report.repairableCount)"))
                        .foregroundColor(.green)
                    Text(L("ui.manual_review_1.e6986ca804", "\(report.manualReviewCount)"))
                        .foregroundColor(.orange)
                    if isBusy {
                        ProgressView()
                            .controlSize(.small)
                    }
                    Spacer()
                }
                .font(.caption)
                .padding(.horizontal)
                .padding(.vertical, 8)

                Divider()

                if report.issues.isEmpty {
                    Spacer()
                    Label(L("ui.no_identifiable_inconsistencies_found.b9df7114bc"), systemImage: "checkmark.seal.fill")
                        .foregroundColor(.green)
                    Spacer()
                } else {
                    List(report.issues) { issue in
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: issue.safeToRepair ? "wrench.and.screwdriver" : "exclamationmark.triangle.fill")
                                .foregroundColor(issue.safeToRepair ? .blue : .orange)
                                .padding(.top, 2)
                            VStack(alignment: .leading, spacing: 3) {
                                Text("\(issue.kind.localizedTitle)\(issue.name.map { " · \($0)" } ?? "")")
                                    .font(.subheadline.weight(.medium))
                                Text(L("ui.object_id_1.a69045d9c4", "\(issue.objectId)"))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                    .textSelection(.enabled)
                                Text(issue.localizedDetail)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                    .textSelection(.enabled)
                            }
                            Spacer()
                            if issue.kind == .quarantinedJournal, let entryId = issue.entryId,
                               entryId.hasPrefix("createAcceptance:"), !issue.safeToRepair {
                                Button(L("ui.back_up_and_remove.2de32a459b")) {
                                    removeJournal(entryId: entryId)
                                }
                                .controlSize(.small)
                                .disabled(isBusy)
                            }
                        }
                        .padding(.vertical, 4)
                    }
                }
            } else if let errorMessage {
                Spacer()
                VStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.title2)
                        .foregroundColor(.orange)
                    Text(errorMessage)
                        .font(.callout)
                        .foregroundColor(.secondary)
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 28)
                        .textSelection(.enabled)
                }
                Spacer()
            } else {
                Spacer()
                Text(L("ui.choose_rescan_to_start.796afebe88"))
                    .foregroundColor(.secondary)
                Spacer()
            }

            Divider()
            HStack {
                Button {
                    runScan()
                } label: {
                    Label(L("ui.rescan.ba089ea5dc"), systemImage: "arrow.clockwise")
                }
                .disabled(isBusy || selectedVaultId.isEmpty)

                Spacer()

                Button {
                    runSafeRepair()
                } label: {
                    Label(L("ui.back_up_and_apply_safe_repairs.23c8d03f65"), systemImage: "checkmark.shield")
                }
                .buttonStyle(.borderedProminent)
                .disabled(isBusy || errorMessage != nil || (report?.repairableCount ?? 0) == 0)
            }
            .padding()
            }
        }
        .frame(width: 760, height: 590)
        .onAppear {
            if !remoteTab && !selectedVaultId.isEmpty { runScan() }
        }
        .onChange(of: selectedVaultId) { _ in
            cancelRemoteScan()
            activeRequestId = UUID()
            isBusy = false
            remoteReport = nil
            remoteError = nil
            report = nil
            notice = nil
            errorMessage = nil
            if !remoteTab && !selectedVaultId.isEmpty { runScan() }
        }
        .onChange(of: remoteTab) { isRemote in
            if !isRemote {
                cancelRemoteScan()
                if report == nil && !isBusy && !selectedVaultId.isEmpty { runScan() }
            }
        }
        .onDisappear { cancelRemoteScan() }
    }

    private var remotePanel: some View {
        VStack(alignment: .leading, spacing: 8) {
            CDInfoBanner(text: L("ui.read_only_comparison_of_local_vfs_sync_records_and_r.3e9024a61d"), icon: "checkmark.shield", tint: .blue)
            Text(L("ui.finder_placeholders_filesystem_errors_and_local_plai.998364519c"))
                .font(.caption).foregroundColor(.secondary)
            Text(L("ui.changed_directory_scans_cover_locally_known_changes_.769355dfba"))
                .font(.caption).foregroundColor(.secondary)
            HStack {
                Button(L("ui.full_vault_scan.e917e35fcf")) { runRemoteScan(.full) }
                    .disabled(remoteTask != nil || selectedVaultId.isEmpty || isBusy)
                Button(L("ui.changed_directories_scan.31b6a00eac")) { runRemoteScan(.recent) }
                    .disabled(remoteTask != nil || selectedVaultId.isEmpty || isBusy)
                if remoteTask != nil {
                    ProgressView().controlSize(.small)
                    Button(L("cancel")) { cancelRemoteScan() }
                }
                Spacer()
            }
            if let remoteError { Text(remoteError).font(.caption).foregroundColor(.orange) }
            if let result = remoteReport {
                Text(L("ui.directories_scanned_1_strong_revisions_matched_2.9eb6f4ced6", localizedInteger(result.scannedDirectories), localizedInteger(result.verifiedRevisions)))
                    .font(.headline)
                Text(L("ui.started.2a0c6fa69d") + localizedDateTime(result.startedAt) + L("ui.finished.01338de84a") + localizedDateTime(result.finishedAt)).font(.caption).foregroundColor(.secondary)
                if result.fellBackToFull { Text(L("ui.full_scan_used_because_the_previous_checkpoint_or_sc.aabab2fd02")).font(.caption) }
                if result.incomplete {
                    Text(L("ui.scan_incomplete_or_data_changed_during_scan_checkpoi.ff3f69cc78")).font(.caption).foregroundColor(.orange)
                } else if result.checkpointAdvanced {
                    Text(L("ui.saved_checkpoint_revision_1_scope_completed_full_fil.28bab381c1", "\(result.checkpointRevision ?? 0)")).font(.caption).foregroundColor(.secondary)
                }
                if result.mode == .recent && result.requestedDirectories == 0 {
                    Text(L("ui.no_known_local_changes_since_the_previous_checkpoint.b6b5170b27")).font(.caption).foregroundColor(.secondary)
                }
                if result.findings.isEmpty {
                    Text(L("ui.no_identifiable_vfs_sync_record_differences_from_rem.a5f72b4a4d")).foregroundColor(.secondary).font(.callout)
                    Spacer()
                } else {
                    List(result.findings) { finding in
                        HStack { Text(findingLabel(finding.kind)).font(.caption.weight(.medium)); Text(finding.path).font(.caption).textSelection(.enabled); Spacer() }
                    }
                }
            } else {
                Spacer()
                VStack(spacing: 8) {
                    Image(systemName: "stethoscope").font(.system(size: 30, weight: .light)).foregroundStyle(.secondary)
                    Text(L("ui.remote_check_not_started.0e083e121e")).font(.headline)
                    Text(L("ui.choose_a_full_or_changed_directory_scan_to_begin.2d3d1cd797")).font(.caption).foregroundStyle(.secondary)
                }.frame(maxWidth: .infinity)
                Spacer()
            }
        }.padding()
    }

    private func findingLabel(_ kind: VaultConsistencyFindingKind) -> String {
        switch kind {
        case .remoteOnly: return L("ui.remote_only.5b720c4d96")
        case .remoteMissing: return L("ui.missing_remotely.650a3dd1e9")
        case .identityMismatch: return L("ui.identity_path_mismatch.ca68302b5f")
        case .revisionMismatch: return L("ui.revision_mismatch.da3c4f5223")
        case .pending: return L("ui.pending_local_changes.d1c08bf226")
        case .conflict: return L("ui.conflict.ee4c652085")
        case .ignored: return L("ui.excluded.5fdbef1b74")
        case .unavailable: return L("ui.unavailable.16cafc27ac")
        case .noBaseline: return L("ui.no_comparable_revision.f59de2701e")
        case .changedDuringScan: return L("ui.changed_during_scan.728ab4fa7e")
        }
    }

    private func cancelRemoteScan() {
        remoteRequestId = UUID()
        remoteTask?.cancel()
        remoteTask = nil
    }

    private func runRemoteScan(_ mode: VaultConsistencyMode) {
        let vaultId = selectedVaultId
        guard !vaultId.isEmpty, remoteTask == nil else { return }
        let requestId = UUID()
        remoteRequestId = requestId
        remoteReport = nil
        remoteError = nil
        remoteTask = Task.detached(priority: .userInitiated) {
            do {
                guard let manager = SyncManager.existingForDiagnostics(vaultId), let vfs = manager.activeVFS as? VirtualFileSystem, vfs.vaultId == vaultId else { throw StorageError.notConfigured }
                let result = try await vfs.scanVaultConsistency(mode: mode)
                await MainActor.run {
                    guard remoteRequestId == requestId, selectedVaultId == vaultId else { return }
                    remoteReport = result; remoteTask = nil
                }
            } catch {
                await MainActor.run {
                    guard remoteRequestId == requestId, selectedVaultId == vaultId else { return }
                    remoteError = L("ui.scan_did_not_complete_open_and_unlock_this_vault_in_.7c65929206")
                    remoteTask = nil
                }
            }
        }
    }

    private func runScan() {
        let vaultId = selectedVaultId
        guard !vaultId.isEmpty else { return }
        let requestId = UUID()
        activeRequestId = requestId
        isBusy = true
        errorMessage = nil
        notice = nil
        Task.detached(priority: .userInitiated) {
            do {
                guard let syncManager = SyncManager.existingForDiagnostics(vaultId),
                      let directory = syncManager.diagnosticVFSDirectory else {
                    throw StoreConsistencyDiagnosticError.vfsNotInitialized(vaultId: vaultId)
                }
                let vfsDB = VFSDatabase(directory: directory)
                let scanned = try StoreConsistencyDiagnostic.scan(vaultId: vaultId, syncManager: syncManager, vfsDatabase: vfsDB)
                await MainActor.run {
                    guard activeRequestId == requestId, selectedVaultId == vaultId else { return }
                    report = scanned
                    isBusy = false
                }
            } catch {
                await MainActor.run {
                    guard activeRequestId == requestId, selectedVaultId == vaultId else { return }
                    report = nil
                    errorMessage = L("ui.scan_failed.2f17999225") + UIError(error)
                    isBusy = false
                }
            }
        }
    }

    private func runSafeRepair() {
        let vaultId = selectedVaultId
        guard !vaultId.isEmpty else { return }
        let requestId = UUID()
        activeRequestId = requestId
        isBusy = true
        errorMessage = nil
        notice = nil
        Task.detached(priority: .userInitiated) {
            do {
                guard let syncManager = SyncManager.existingForDiagnostics(vaultId),
                      let directory = syncManager.diagnosticVFSDirectory else {
                    throw StoreConsistencyDiagnosticError.vfsNotInitialized(vaultId: vaultId)
                }
                let vfsDB = VFSDatabase(directory: directory)
                let result = try StoreConsistencyDiagnostic.repairSafeIssues(vaultId: vaultId, syncManager: syncManager, vfsDatabase: vfsDB)
                let refreshed = try StoreConsistencyDiagnostic.scan(vaultId: vaultId, syncManager: syncManager, vfsDatabase: vfsDB)
                await MainActor.run {
                    guard activeRequestId == requestId, selectedVaultId == vaultId else { return }
                    report = refreshed
                    if result.errors.isEmpty {
                        notice = L("ui.backed_up_to_1_repaired_2_items.d2d2dd7eb1", "\(result.backupDirectory.lastPathComponent)", "\(result.totalRepaired)")
                    } else {
                        notice = L("ui.backed_up_to_1_repaired_2_items_with_failures_3.74fccb5276", "\(result.backupDirectory.lastPathComponent)", "\(result.totalRepaired)", "\(result.errors.joined(separator: L("list_separator")))")
                    }
                    isBusy = false
                }
            } catch {
                await MainActor.run {
                    guard activeRequestId == requestId, selectedVaultId == vaultId else { return }
                    report = nil
                    errorMessage = L("ui.repair_or_verification_failed_rescan_the_current_sta.0423192552") + UIError(error)
                    isBusy = false
                }
            }
        }
    }

    private func removeJournal(entryId: String) {
        let vaultId = selectedVaultId
        guard !vaultId.isEmpty else { return }
        let requestId = UUID()
        activeRequestId = requestId
        isBusy = true
        errorMessage = nil
        notice = nil
        Task.detached(priority: .userInitiated) {
            do {
                guard let syncManager = SyncManager.existingForDiagnostics(vaultId),
                      let directory = syncManager.diagnosticVFSDirectory else {
                    throw StoreConsistencyDiagnosticError.vfsNotInitialized(vaultId: vaultId)
                }
                let vfsDB = VFSDatabase(directory: directory)
                let backup = try StoreConsistencyDiagnostic.retireQuarantinedJournal(entryId: entryId, vaultId: vaultId, syncManager: syncManager, vfsDatabase: vfsDB)
                let refreshed = try StoreConsistencyDiagnostic.scan(vaultId: vaultId, syncManager: syncManager, vfsDatabase: vfsDB)
                await MainActor.run {
                    guard activeRequestId == requestId, selectedVaultId == vaultId else { return }
                    report = refreshed
                    notice = L("ui.backed_up_to_1_and_removed_quarantined_logs.45d3533e36", "\(backup.lastPathComponent)")
                    isBusy = false
                }
            } catch {
                await MainActor.run {
                    guard activeRequestId == requestId, selectedVaultId == vaultId else { return }
                    errorMessage = L("ui.removal_failed.83af483c77") + UIError(error)
                    isBusy = false
                }
            }
        }
    }
}
