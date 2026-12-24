//
//  EditVaultSheet.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  编辑保险库信息与配置弹窗 (名称、自动挂载、服务器连接与凭据)
//

import SwiftUI
import CloudDriveCore
import CloudDriveSupport

struct EditVaultSheet: View {
    @ObservedObject private var uiLanguage = LocalizationManager.shared
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appState: AppState
    
    let vault: VaultInfo
    
    @State private var vaultName: String

    // 库专属忽略规则 (.clouddriveignore)
    @State private var vaultIgnoreText: String
    private let originalIgnoreText: String
    @State private var showVaultRules = false
    
    @State private var saveErrorMessage: String?
    @State private var showingRemountAlert = false
    
    init(vault: VaultInfo) {
        self.vault = vault
        _vaultName = State(initialValue: vault.name)

        // DEF-110（AD-21 ②）：门面已改 throws，SwiftUI init 不能继续传播，do/catch 捕获后记录可见日志并回退默认模板。
        let initialIgnoreText: String
        do {
            initialIgnoreText = try VFSDatabase(vaultId: vault.id).getIgnoreRules() ?? VaultIgnoreManager.defaultContent
        } catch {
            Logger.shared.warning(.sync, "EditVaultSheet: Failed to load cached ignore rules for vault \(vault.id): \(error.localizedDescription)")
            initialIgnoreText = VaultIgnoreManager.defaultContent
        }
        originalIgnoreText = initialIgnoreText
        _vaultIgnoreText = State(initialValue: initialIgnoreText)
    }
    
    var body: some View {
        VStack(spacing: 0) {
            // 顶栏
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(vault.isEncrypted ? L("ui.edit_encrypted_vault.0e8faa33a8") : L("ui.edit_direct_mount.14100df0db"))
                        .font(.title2)
                        .fontWeight(.semibold)
                    Text(vault.name)
                        .font(.caption)
                        .foregroundColor(.secondary)
                }
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.title3)
                        .foregroundColor(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
            
            Divider()
            
            // 内容表单
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    // 基本配置
                    VStack(alignment: .leading, spacing: 10) {
                        Text(L("section_basic_info"))
                            .font(.headline)
                        
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L("ui.display_alias.62920c9ce1"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                            TextField(L("ui.display_alias.62920c9ce1"), text: $vaultName)
                                .textFieldStyle(.roundedBorder)
                            Text(L("ui.changes_the_app_name_and_finder_name_on_next_mount_n.ca11a0c053"))
                                .font(.caption).foregroundStyle(.secondary)
                            LabeledContent(L("ui.actual_remote_path.89160c448b")) {
                                Text(vault.storagePath).font(.caption).textSelection(.enabled)
                                    .lineLimit(2).truncationMode(.middle).help(vault.storagePath)
                            }.font(.caption)
                        }
                        
                    }
                    .padding(16)
                    .background(Color(NSColor.controlBackgroundColor))
                    .cornerRadius(10)
                    
                    // 所属存储源（只读摘要；连接凭据统一在「网盘管理」中编辑）
                    if vault.isStorageEnabled {
                        HStack(spacing: 12) {
                            Image(systemName: vault.storageType == .baidupan ? "cloud.fill" : "network")
                                .font(.title3)
                                .foregroundColor(vault.storageType == .baidupan ? .blue : .teal)
                                .frame(width: 28)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(vault.storageType.localizedName)
                                    .font(.subheadline.weight(.medium))
                                Text(L("ui.to_change_the_server_account_or_credentials_right_cl.4ddc51d5bb"))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }
                            Spacer()
                        }
                        .padding(14)
                        .background(Color(NSColor.controlBackgroundColor))
                        .cornerRadius(10)
                    }
                    
                    // Advanced rule editing remains available without dominating the name form.
                    DisclosureGroup(isExpanded: $showVaultRules) {
                        VStack(alignment: .leading, spacing: 10) {
                            Text(L("ignore_vault_desc")).font(.caption).foregroundStyle(.secondary)
                            TextEditor(text: $vaultIgnoreText)
                                .font(.system(.body, design: .monospaced))
                                .frame(height: 160)
                                .padding(4)
                                .background(Color(NSColor.textBackgroundColor))
                                .overlay(RoundedRectangle(cornerRadius: 6).stroke(Color.secondary.opacity(0.2)))
                            Button(L("ignore_preset_title")) {
                                vaultIgnoreText = VaultIgnoreManager.defaultContent
                            }.buttonStyle(.bordered).controlSize(.small)
                            Text(L("ui.matching_files_stay_local_and_are_not_uploaded.5ffcce1217"))
                                .font(.caption).foregroundStyle(.secondary)
                        }.padding(.top, 8)
                    } label: {
                        Label(L("ignore_tab_vault"), systemImage: "line.3.crossed.swirl").font(.headline)
                    }
                    .padding(16)
                    .background(Color(NSColor.controlBackgroundColor), in: RoundedRectangle(cornerRadius: 10))

                    // 挂载提示信息
                    if vault.isMounted {
                        HStack(alignment: .top, spacing: 10) {
                            Image(systemName: "info.circle")
                                .foregroundColor(.blue)
                                .font(.title3)
                            Text(L("ui.the_alias_updates_in_the_app_immediately_finder_upda.50c7f103a7"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(12)
                        .background(Color.blue.opacity(0.08))
                        .cornerRadius(8)
                    }
                    
                    if let err = saveErrorMessage {
                        Text(err)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }
                .padding(24)
            }
            
            Divider()
            
            // 底部操作按钮
            HStack {
                Button(L("cancel")) {
                    dismiss()
                }
                .keyboardShortcut(.cancelAction)
                
                Spacer()
                
                Button(L("vault_edit_save")) {
                    saveChanges()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(vaultName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 16)
        }
        .frame(minWidth: 500, maxWidth: 580, minHeight: 460, maxHeight: 620)

        .alert(L("ui.alias_saved.37c98d32cd"), isPresented: $showingRemountAlert) {
            Button(L("vault_edit_remount_now")) {
                Task {
                    guard let updated = appState.vaults.first(where: { $0.id == vault.id }) else { return }
                    do {
                        try await appState.remountVault(updated, force: true)
                        dismiss()
                    } catch {
                        saveErrorMessage = UIError(error)
                    }
                }
            }
            .keyboardShortcut(.defaultAction)
            Button(L("vault_edit_remount_later"), role: .cancel) {
                dismiss()
            }
        } message: {
            Text(L("ui.the_app_name_was_updated_remount_to_update_finder_no.6a47fcb48f"))
        }
    }
    
    private func saveChanges() {
        let trimmedName = vaultName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedName.isEmpty else { return }
        

        guard let current = appState.vaults.first(where: { $0.id == vault.id }) else {
            saveErrorMessage = L("ui.this_vault_no_longer_exists.19b40886df")
            return
        }

        // Saving an alias must not write unchanged remote rules or reconstruct storage credentials.
        if vaultIgnoreText != originalIgnoreText {
            do {
                try VaultIgnoreManager.shared.applyLocalRulesEdit(vaultId: current.id, content: vaultIgnoreText)
            } catch {
                Logger.shared.error(.sync, "EditVaultSheet: failed to persist vault-specific ignore rules")
                saveErrorMessage = L("ui.unable_to_save_ignore_rules.ae831f3dae") + UIError(error)
                return
            }
        }
        let displayName = appState.resolveUniqueDisplayName(
            baseName: trimmedName, storageType: current.storageType,
            configuration: current.storageConfig, webdavURL: current.webdavURL,
            excludingVaultId: current.id
        )
        guard displayName != current.name else { dismiss(); return }
        do {
            try appState.updateVault(current.withDisplayName(displayName))
        } catch {
            saveErrorMessage = UIError(error)
            return
        }
        if current.isMounted { showingRemountAlert = true }
        else { dismiss() }
    }
}
