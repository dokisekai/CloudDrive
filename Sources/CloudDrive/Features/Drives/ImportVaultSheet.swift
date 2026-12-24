//
//  ImportVaultSheet.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  从网盘载入已有加密库：浏览网盘目录，自动识别加密库文件夹，
//  点「导入」后输入库密码即完成打开。
//

import SwiftUI
import CloudDriveCore
import CloudDriveContracts

struct ImportVaultSheet: View {
    let drive: SavedDrive
    var directOnly = false

    @Environment(\.dismiss) var dismiss
    @EnvironmentObject var appState: AppState
    @ObservedObject private var localization = LocalizationManager.shared

    @State private var currentPath = "/"
    @State private var currentIsVault = true
    @State private var isMountingDirect = false
    @State private var isLoading = false
    @State private var errorMessage: String?
    @State private var folders: [RemoteFolderItem] = []

    // 导入流程状态
    @State private var importTarget: RemoteFolderItem?
    @State private var importPassword = ""
    @State private var isImporting = false
    @State private var importError: String?

    var body: some View {
        VStack(spacing: 0) {
            // 标题栏
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(directOnly ? L("ui.direct_mount_ordinary_folder.0a90659676") : L("import_vault_title"))
                        .font(.headline)
                    Text(drive.name + " · " + drive.localizedSummary)
                        .font(.caption)
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                }
                Spacer()
                Button(L("close")) { dismiss() }.disabled(isMountingDirect)
            }
            .padding()

            Divider()

            // 路径导航栏
            HStack(spacing: 8) {
                Button(action: { navigateTo("/") }) {
                    Image(systemName: "house.fill")
                }
                .buttonStyle(.bordered)

                if currentPath != "/" {
                    Button(action: navigateUp) {
                        Image(systemName: "arrow.up")
                    }
                    .buttonStyle(.bordered)
                }

                Text(currentPath)
                    .font(.system(.body, design: .monospaced))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.secondary.opacity(0.1))
                    .cornerRadius(6)
                    .frame(maxWidth: .infinity, alignment: .leading)

                Button(action: { loadPath(currentPath) }) {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.bordered)
            }
            .padding(.horizontal)
            .padding(.vertical, 8)

            Divider()

            if directOnly {
            HStack {
                Text(L("ui.direct_mount_leaves_remote_files_unencrypted.7ecdff812d"))
                    .font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button(L("ui.mount_current_folder_directly.31813af123")) { mountDirect() }
                    .buttonStyle(.borderedProminent)
                    .disabled(isLoading || isMountingDirect || errorMessage != nil || currentIsVault || folders.contains(where: { $0.isVault }))
            }
            .padding(.horizontal).padding(.vertical, 8)
            }

            // 内容区
            ZStack {
                if isLoading {
                    VStack(spacing: 12) {
                        ProgressView().scaleEffect(1.2)
                        Text(L("picker_loading"))
                            .font(.callout)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if let err = errorMessage {
                    VStack(spacing: 12) {
                        Image(systemName: "exclamationmark.triangle")
                            .font(.largeTitle)
                            .foregroundColor(.red)
                        Text(err)
                            .font(.callout)
                            .foregroundColor(.red)
                            .multilineTextAlignment(.center)
                        Button(L("picker_retry")) { loadPath(currentPath) }
                            .buttonStyle(.bordered)
                    }
                    .padding()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if folders.isEmpty {
                    VStack(spacing: 12) {
                        Image(systemName: "folder")
                            .font(.system(size: 48))
                            .foregroundColor(.secondary)
                        Text(directOnly ? L("ui.no_subfolders_mount_this_folder_directly.2698c3cab6") : L("import_vault_no_vaults_here"))
                            .font(.callout)
                            .foregroundColor(.secondary)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    List {
                        ForEach(folders) { item in
                            let alreadyLoadedVault = item.isVault ? existingVault(for: item) : nil
                            HStack {
                                Image(systemName: item.isVault ? "lock.shield.fill" : "folder.fill")
                                    .foregroundColor(alreadyLoadedVault != nil ? .green : (item.isVault ? .orange : .blue))
                                    .font(.title3)

                                VStack(alignment: .leading, spacing: 2) {
                                    HStack(spacing: 6) {
                                        Text(item.name)
                                            .font(.body)
                                            .fontWeight(item.isVault ? .semibold : .regular)
                                            .lineLimit(1).truncationMode(.middle).help(item.name)
                                        if item.isVault && alreadyLoadedVault == nil {
                                            Text(L("picker_encrypted_vault_badge"))
                                                .font(.caption2)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.orange.opacity(0.2))
                                                .foregroundColor(.orange)
                                                .cornerRadius(4)
                                        }
                                        if let existing = alreadyLoadedVault {
                                            Text(existing.isMounted ? L("sidebar_mounted") : L("ui.loaded.afbd611d0c"))
                                                .font(.caption2)
                                                .padding(.horizontal, 6)
                                                .padding(.vertical, 2)
                                                .background(Color.green.opacity(0.18))
                                                .foregroundColor(.green)
                                                .cornerRadius(4)
                                        }
                                    }
                                    Text(item.path)
                                        .lineLimit(1).truncationMode(.middle).help(item.path)
                                        .font(.caption2)
                                        .foregroundColor(.secondary)
                                }

                                Spacer()

                                if item.isVault && directOnly {
                                    Label(L("ui.encrypted_vault.ba87533671"), systemImage: "lock")
                                        .font(.caption).foregroundStyle(.secondary)
                                } else if item.isVault {
                                    if let existing = alreadyLoadedVault {
                                        Image(systemName: "checkmark.circle.fill")
                                            .foregroundStyle(Color.green)
                                            .help(existing.isMounted ? L("ui.mounted_no_need_to_import_again.a4a7677273") : L("ui.loaded.afbd611d0c"))
                                    } else {
                                        Button(L("import_vault_import_button")) {
                                            importTarget = item
                                            importPassword = ""
                                            importError = nil
                                        }
                                        .buttonStyle(.borderedProminent)
                                    }
                                } else {
                                    Button(L("picker_enter")) {
                                        navigateTo(item.path)
                                    }
                                    .buttonStyle(.bordered)
                                }
                            }
                            .padding(.vertical, 4)
                        }
                    }
                    .listStyle(.inset)
                }
            }
            .frame(maxHeight: .infinity)
        }
        .frame(width: 580, height: 480)
        .onAppear { loadPath(currentPath) }
        // 密码输入弹窗
        .sheet(item: $importTarget) { target in
            passwordSheet(for: target)
        }
    }

    // MARK: - 密码输入弹窗

    private func passwordSheet(for target: RemoteFolderItem) -> some View {
        VStack(spacing: 16) {
            HStack {
                Image(systemName: "lock.shield.fill")
                    .font(.title2)
                    .foregroundColor(.orange)
                Text(L("import_vault_password_title", target.name))
                    .font(.headline)
                Spacer()
            }

            SecureInputField(
                placeholder: L("vault_password_placeholder"),
                text: $importPassword,
                icon: "lock.fill",
                disabled: isImporting,
                onSubmit: { if !importPassword.isEmpty && !isImporting { runImport(target) } }
            )

            if let err = importError {
                Text(err)
                    .font(.caption)
                    .foregroundColor(.red)
                    .frame(maxWidth: .infinity, alignment: .leading)
            }

            HStack {
                Spacer()
                Button(L("cancel")) {
                    importTarget = nil
                }
                .keyboardShortcut(.cancelAction)
                .disabled(isImporting)

                Button(action: { runImport(target) }) {
                    HStack(spacing: 6) {
                        if isImporting {
                            ProgressView()
                                .scaleEffect(0.7)
                                .frame(width: 14, height: 14)
                        }
                        Text(isImporting ? L("btn_connecting") : L("import_vault_import_button"))
                    }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(isImporting || importPassword.isEmpty)
            }
        }
        .padding(20)
        .frame(width: 380)
    }

    // MARK: - 浏览与导入

    private func existingVault(for item: RemoteFolderItem) -> VaultInfo? {
        let config = DriveStore.shared.configWithSecret(for: drive)
        var webdavURL: String? = nil
        var webdavUser: String? = nil
        if case .webdav(let wc) = config {
            webdavURL = wc.baseURL
            webdavUser = wc.username
        }
        return appState.findExistingVault(
            storageType: config.type,
            configuration: config,
            webdavURL: webdavURL,
            webdavUsername: webdavUser,
            remotePath: item.path,
            isEncrypted: true
        )
    }

    private func navigateTo(_ path: String) {
        guard !isMountingDirect else { return }
        currentPath = path
        loadPath(path)
    }

    private func navigateUp() {
        guard currentPath != "/" else { return }
        var components = currentPath.split(separator: "/").map(String.init)
        if !components.isEmpty { components.removeLast() }
        let parent = components.isEmpty ? "/" : "/" + components.joined(separator: "/")
        navigateTo(parent)
    }

    private func loadPath(_ path: String) {
        guard drive.config.isEnabled else { errorMessage = L("baidu_direct_disabled"); return }
        isLoading = true
        currentIsVault = true
        errorMessage = nil
        let config = DriveStore.shared.configWithSecret(for: drive)
        Task {
            do {
                let result = try await appState.browseDriveDirectory(config: config, path: path)
                await MainActor.run {
                    guard self.currentPath == path else { return }
                    self.currentIsVault = result.currentIsVault
                    self.folders = result.folders
                    self.isLoading = false
                }
            } catch {
                await MainActor.run {
                    self.errorMessage = UIError(error)
                    self.isLoading = false
                }
            }
        }
    }

    private func mountDirect() {
        guard !isLoading, !isMountingDirect, !currentIsVault else { return }
        let path = currentPath
        let name = path == "/" ? drive.name : (path.split(separator: "/").last.map(String.init) ?? drive.name)
        let config = DriveStore.shared.configWithSecret(for: drive)
        isMountingDirect = true
        Task {
            do {
                try await appState.connectUnifiedStorage(name: name, mode: .directWebDAV,
                    configuration: config, remotePath: path, vaultPassword: nil, isAutoMount: true)
                await MainActor.run { dismiss() }
            } catch {
                await MainActor.run { errorMessage = UIError(error); isMountingDirect = false }
            }
        }
    }

    private func runImport(_ target: RemoteFolderItem) {
        guard drive.config.isEnabled else { errorMessage = L("baidu_direct_disabled"); return }
        isImporting = true
        importError = nil
        let config = DriveStore.shared.configWithSecret(for: drive)
        let password = importPassword
        Task {
            do {
                try await appState.connectUnifiedStorage(
                    name: target.name,
                    mode: .openExisting,
                    configuration: config,
                    remotePath: target.path,
                    vaultPassword: password,
                    isAutoMount: true,
                    bookmarkData: nil
                )
                await MainActor.run {
                    importTarget = nil
                    dismiss()
                }
            } catch {
                await MainActor.run {
                    importError = UIError(error)
                    isImporting = false
                }
            }
        }
    }
}
