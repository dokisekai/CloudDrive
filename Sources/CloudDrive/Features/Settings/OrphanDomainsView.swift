import SwiftUI
import FileProvider
import CloudDriveCore
import CloudDriveSupport

/// 系统 File Provider 残留（孤儿）域管理面板。
///
/// 扫描 macOS `fileproviderd` 中已注册、但已不在当前软件保险库列表里的域（如旧版本残留的 `CloudDrive-iphone`），
/// 允许用户安全移除，无需手工操作终端。
struct OrphanDomainsView: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    @EnvironmentObject var appState: AppState
    @Environment(\.dismiss) private var dismiss

    @State private var orphans: [NSFileProviderDomain] = []
    @State private var isLoading = false
    @State private var isRemoving = false
    @State private var statusMessage: String?
    @State private var scanError: String?
    @State private var pendingRemove: NSFileProviderDomain?
    @State private var showRemoveAllConfirm = false

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                CDPageHeading(title: L("ui.orphaned_domain_cleanup.fa2a2f6234"), subtitle: L("ui.inspect_finder_registrations_remote_files_are_not_de.a3a98f72d2"), icon: "trash.slash", tint: .secondary)
                Spacer()
                Button {
                    Task { await scanOrphans() }
                } label: {
                    Label(L("ui.rescan.ba089ea5dc"), systemImage: "arrow.clockwise")
                }
                .disabled(isLoading || isRemoving)

                if !orphans.isEmpty && scanError == nil && !isLoading {
                    Button(role: .destructive) {
                        showRemoveAllConfirm = true
                    } label: {
                        Text(L("ui.remove_all_1.ace9abbe06", localizedInteger(orphans.count)))
                    }
                    .disabled(isLoading || isRemoving)
                }

                Button(L("log_btn_close")) { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 12)

            Divider()

            if isLoading {
                ProgressView(L("ui.scanning_system_file_provider_domains.da14441cd1"))
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if let scanError {
                VStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill").font(.system(size: 28)).foregroundStyle(Color.orange)
                    Text(L("ui.unable_to_verify_system_registrations.dca93692de")).font(.headline)
                    Text(scanError).font(.callout).foregroundStyle(.secondary).multilineTextAlignment(.center)
                    Button(L("ui.rescan.ba089ea5dc")) { Task { await scanOrphans() } }.buttonStyle(.borderedProminent)
                }.padding(24).frame(maxWidth: .infinity, maxHeight: .infinity)
            } else if orphans.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 36))
                        .foregroundColor(.green)
                    Text(L("ui.no_orphaned_domains_found.98f1b1db56"))
                        .font(.headline)
                    Text(L("ui.registered_finder_drives_match_the_application_list.52a4485445"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                List(orphans, id: \.identifier.rawValue) { domain in
                    HStack(spacing: 12) {
                        Image(systemName: "externaldrive.badge.xmark")
                            .font(.title3)
                            .foregroundColor(.orange)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(domain.displayName)
                                .font(.body.weight(.medium))
                            Text(domain.identifier.rawValue)
                                .font(.system(.caption, design: .monospaced))
                                .foregroundColor(.secondary)
                        }
                        Spacer()
                        Button(L("remove"), role: .destructive) {
                            pendingRemove = domain
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .disabled(isRemoving)
                    }
                    .padding(.vertical, 4)
                }
                .listStyle(.inset)
            }

            if let statusMessage {
                Divider()
                HStack {
                    Text(statusMessage)
                        .font(.caption)
                        .foregroundColor(.secondary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 8)
            }
        }
        .frame(width: 680, height: 420)
        .task { await scanOrphans() }
        .alert(L("ui.confirm_orphan_domain_removal.5f84f73dd6"), isPresented: Binding(
            get: { pendingRemove != nil },
            set: { if !$0 { pendingRemove = nil } }
        )) {
            Button(L("cancel"), role: .cancel) { pendingRemove = nil }
            Button(L("remove"), role: .destructive) {
                if let target = pendingRemove {
                    pendingRemove = nil
                    Task { await removeDomain(target) }
                }
            }
        } message: {
            Text(L("ui.remove_1_from_macos_finder_and_fileproviderd_cloud_d.4648e611fd", isolatedConfirmationName(pendingRemove?.displayName ?? "")))
        }
        .alert(L("ui.remove_all_1_orphaned_domains.4653814023", localizedInteger(orphans.count)), isPresented: $showRemoveAllConfirm) {
            Button(L("cancel"), role: .cancel) {}
            Button(L("ui.clean_all.059acfc683"), role: .destructive) {
                Task { await removeAllOrphans() }
            }
        } message: {
            Text(L("ui.remove_only_orphaned_system_domains_active_vaults_an.46211dc70f"))
        }
    }

    private func scanOrphans() async {
        isLoading = true
        scanError = nil
        statusMessage = nil
        defer { isLoading = false }
        let knownIds = Set(appState.vaults.map(\.id))
        do {
            let domains = try await NSFileProviderManager.domains()
            orphans = domains.filter { domain in
                let raw = domain.identifier.rawValue
                let vaultId = raw.hasPrefix("vault-") ? String(raw.dropFirst(6)) : raw
                return !knownIds.contains(vaultId)
            }
            statusMessage = L("ui.scanned_1_system_domains_2_are_orphaned.caebf130d9", "\(domains.count)", "\(orphans.count)")
        } catch {
            scanError = UIError(error)
            orphans = []
        }
    }

    private func removeDomain(_ domain: NSFileProviderDomain) async {
        isRemoving = true
        defer { isRemoving = false }
        do {
            try await NSFileProviderManager.remove(domain)
            OperationAuditLog.record(op: .delete, file: domain.displayName, path: domain.identifier.rawValue, crypto: "-", result: .ok, detail: "orphanDomainRemoved")
            statusMessage = L("ui.removed_orphaned_domain_1.7a0e046cbc", "\(domain.displayName)")
            await scanOrphans()
        } catch {
            OperationAuditLog.record(op: .delete, file: domain.displayName, path: domain.identifier.rawValue, crypto: "-", result: .fail, detail: "orphanDomainRemoveErr=\(error.localizedDescription)")
            statusMessage = L("ui.removal_failed.83af483c77") + UIError(error)
        }
    }

    private func removeAllOrphans() async {
        let targets = orphans
        for domain in targets {
            await removeDomain(domain)
        }
    }
}
