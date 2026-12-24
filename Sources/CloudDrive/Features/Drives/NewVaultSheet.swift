//
//  NewVaultSheet.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  在指定网盘上新建加密库：仅需输入库名与密码，
//  库目录创建在网盘根目录下（/<库名>）。
//

import SwiftUI
import CloudDriveCore
import CloudDriveContracts

struct NewVaultSheet: View {
    let drive: SavedDrive

    @Environment(\.dismiss) var dismiss
    @EnvironmentObject var appState: AppState
    @ObservedObject private var localization = LocalizationManager.shared

    @State private var vaultName = ""
    @State private var password = ""
    @State private var confirmPassword = ""
    @State private var isCreating = false
    @State private var errorMessage: String?

    var body: some View {
        SheetContainer(
            title: L("new_vault_title"),
            subtitle: drive.name,
            errorMessage: errorMessage,
            onClose: { if !isCreating { dismiss() } }
        ) {
            Form {
                // 目标网盘（只读显示）
                Section(L("ui.destination_provider_read_only.7dada4994e")) {
                    HStack(spacing: 8) {
                        Image(systemName: drive.storageType == .baidupan ? "cloud.fill" : "network")
                            .foregroundColor(drive.storageType == .baidupan ? .blue : .teal)
                        Text(drive.name)
                            .font(.system(size: 12, weight: .medium))
                        Text(drive.localizedSummary)
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .lineLimit(1)
                    }
                }

                // 库名
                Section(L("ui.vault_name.ef91bee0c2")) {
                    TextField(L("vault_name_placeholder"), text: $vaultName)
                        .disabled(isCreating)
                    Text(L("new_vault_location_hint", vaultName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? L("vault_name_placeholder") : vaultName.trimmingCharacters(in: .whitespacesAndNewlines)))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }

                // 密码
                Section(L("ui.encryption_password_at_least_8_characters.814014e375")) {
                    SecureInputField(
                        placeholder: L("vault_password_placeholder"),
                        text: $password,
                        icon: "lock.fill",
                        disabled: isCreating
                    )

                    SecureInputField(
                        placeholder: L("vault_password_confirm_placeholder"),
                        text: $confirmPassword,
                        icon: "lock.rotation",
                        disabled: isCreating,
                        onSubmit: { if isFormValid && !isCreating { create() } }
                    )

                    if !password.isEmpty && password.count < 8 {
                        Text(L("create_vault_pwd_min_hint"))
                            .font(.caption)
                            .foregroundColor(.orange)
                    }
                    if !password.isEmpty && !confirmPassword.isEmpty && password != confirmPassword {
                        Text(L("vault_password_mismatch"))
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }
            }
            .formStyle(.grouped)
        } footerActions: {
            Button(L("cancel")) { dismiss() }
                .disabled(isCreating)
            Button(action: create) {
                HStack(spacing: 6) {
                    if isCreating {
                        ProgressView()
                            .scaleEffect(0.7)
                            .frame(width: 14, height: 14)
                    }
                    Text(isCreating ? L("btn_creating") : L("btn_create_and_mount"))
                }
            }
            .keyboardShortcut(.defaultAction)
            .buttonStyle(.borderedProminent)
            .disabled(isCreating || !isFormValid)
        }
        .frame(minWidth: 510, idealWidth: 550, minHeight: 555, idealHeight: 600)
    }

    private var isFormValid: Bool {
        let name = vaultName.trimmingCharacters(in: .whitespacesAndNewlines)
        return drive.config.isEnabled && !name.isEmpty && password.count >= 8 && password == confirmPassword
    }

    private func create() {
        guard drive.config.isEnabled else { errorMessage = L("baidu_direct_disabled"); return }
        isCreating = true
        errorMessage = nil
        let name = vaultName.trimmingCharacters(in: .whitespacesAndNewlines)
        let config = DriveStore.shared.configWithSecret(for: drive)
        Task {
            do {
                try await appState.connectUnifiedStorage(
                    name: name,
                    mode: .createEncrypted,
                    configuration: config,
                    remotePath: "/",
                    vaultPassword: password,
                    isAutoMount: true,
                    bookmarkData: nil
                )
                await MainActor.run { dismiss() }
            } catch {
                await MainActor.run {
                    errorMessage = UIError(error)
                    isCreating = false
                }
            }
        }
    }
}
