//
//  ChangeVaultPasswordSheet.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  修改加密保险库主密码弹窗 (安全重新加密云端 masterkey 文件并更新本地钥匙串)
//

import SwiftUI
import CloudDriveCore

struct ChangeVaultPasswordSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var appState: AppState
    
    let vault: VaultInfo
    
    @State private var oldPassword: String = ""
    @State private var newPassword: String = ""
    @State private var confirmPassword: String = ""
    
    @State private var isSubmitting: Bool = false
    @State private var errorMessage: String? = nil
    @State private var showingSuccessAlert: Bool = false
    
    var body: some View {
        SheetContainer(
            title: L("change_pwd_title"),
            subtitle: vault.name,
            errorMessage: errorMessage,
            onClose: { if !isSubmitting { dismiss() } }
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: CDSpacing.lg) {
                    // 原理解释卡片
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "lock.shield.fill")
                            .foregroundColor(.accentColor)
                            .font(.title3)
                        Text(L("ui.after_verifying_the_current_password_clouddrive_upda.d0e746b89b"))
                            .font(.caption)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(CDSpacing.md)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.accentColor.opacity(0.08))
                    .cornerRadius(CDRadius.md)

                    // 表单输入
                    VStack(alignment: .leading, spacing: 14) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text(L("change_pwd_current"))
                                .font(.caption)
                                .fontWeight(.medium)
                                .foregroundColor(.secondary)
                            SecureInputField(
                                placeholder: L("change_pwd_current_placeholder"),
                                text: $oldPassword,
                                icon: "key.fill",
                                disabled: isSubmitting
                            )
                        }

                        Divider().padding(.vertical, 2)

                        VStack(alignment: .leading, spacing: 6) {
                            Text(L("change_pwd_new"))
                                .font(.caption)
                                .fontWeight(.medium)
                                .foregroundColor(.secondary)
                            SecureInputField(
                                placeholder: L("change_pwd_new_placeholder"),
                                text: $newPassword,
                                icon: "lock.fill",
                                disabled: isSubmitting
                            )
                            if !newPassword.isEmpty && newPassword.count < 8 {
                                Text(L("change_pwd_err_length"))
                                    .font(.caption2)
                                    .foregroundColor(.orange)
                            }
                        }

                        VStack(alignment: .leading, spacing: 6) {
                            Text(L("change_pwd_confirm"))
                                .font(.caption)
                                .fontWeight(.medium)
                                .foregroundColor(.secondary)
                            SecureInputField(
                                placeholder: L("change_pwd_confirm_placeholder"),
                                text: $confirmPassword,
                                icon: "lock.rotation",
                                disabled: isSubmitting,
                                onSubmit: { if !isSubmitting && isInputReady { performPasswordChange() } }
                            )
                            if !newPassword.isEmpty && !confirmPassword.isEmpty && newPassword != confirmPassword {
                                Text(L("change_pwd_err_mismatch"))
                                    .font(.caption2)
                                    .foregroundColor(.red)
                            }
                        }
                    }
                    .padding(CDSpacing.lg)
                    .cdCard(cornerRadius: CDRadius.md, shadowOpacity: 0)

                    // 安全提示说明
                    HStack(alignment: .top, spacing: 10) {
                        Image(systemName: "lightbulb.fill")
                            .foregroundColor(.orange)
                            .font(.body)
                        Text(L("ui.after_a_successful_change_use_the_new_password_on_ot.c9004a3330"))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.orange.opacity(0.07))
                    .cornerRadius(CDRadius.sm + 2)
                }
                .padding(CDSpacing.xl)
            }
        } footerActions: {
            Button(L("cancel")) {
                dismiss()
            }
            .disabled(isSubmitting)

            Button {
                performPasswordChange()
            } label: {
                if isSubmitting {
                    HStack(spacing: 6) {
                        ProgressView()
                            .scaleEffect(0.6)
                            .frame(width: 14, height: 14)
                        Text(L("change_pwd_submitting"))
                    }
                } else {
                    Text(L("change_pwd_submit"))
                }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut(.defaultAction)
            .disabled(isSubmitting || !isInputReady)
        }
        .frame(minWidth: 460, maxWidth: 520, minHeight: 460, maxHeight: 540)
        .alert(L("change_pwd_success"), isPresented: $showingSuccessAlert) {
            Button(L("confirm")) {
                dismiss()
            }
        }
    }

    private var isInputReady: Bool {
        !oldPassword.isEmpty && newPassword.count >= 8 && newPassword == confirmPassword
    }

    private func performPasswordChange() {
        guard !oldPassword.isEmpty else {
            errorMessage = L("change_pwd_current_placeholder")
            return
        }
        guard newPassword.count >= 8 else {
            errorMessage = L("change_pwd_err_length")
            return
        }
        guard newPassword == confirmPassword else {
            errorMessage = L("change_pwd_err_mismatch")
            return
        }
        guard newPassword != oldPassword else {
            errorMessage = L("change_pwd_err_same")
            return
        }

        isSubmitting = true
        errorMessage = nil

        Task {
            do {
                try await appState.changeVaultPassword(vault: vault, oldPassword: oldPassword, newPassword: newPassword)
                await MainActor.run {
                    isSubmitting = false
                    showingSuccessAlert = true
                }
            } catch let vfsError as VFSError {
                await MainActor.run {
                    isSubmitting = false
                    if case .invalidPassword = vfsError {
                        errorMessage = L("change_pwd_err_wrong_old")
                    } else {
                        errorMessage = UIError(vfsError)
                    }
                }
            } catch {
                await MainActor.run {
                    isSubmitting = false
                    errorMessage = UIError(error)
                }
            }
        }
    }
}
