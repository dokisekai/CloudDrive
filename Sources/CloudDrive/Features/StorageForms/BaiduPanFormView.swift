//
//  BaiduPanFormView.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  百度网盘开放平台配置表单组件（含设备码 OAuth 授权流）
//

import SwiftUI
import AppKit
import CloudDriveStorage
import CloudDriveContracts

struct BaiduPanFormView: View {
    // REQ001-A.1.4：经 SwiftUI EnvironmentObject 接入 AppState（AddDriveSheet 已注入，
    // 环境对象自动向子视图传播；completeAuthorization 成功后即时聚合翻转掉线态，闭环 B-2）
    @EnvironmentObject var appState: AppState

    @Binding var appID: String
    @Binding var appKey: String
    @Binding var clientSecret: String
    @Binding var authServiceURL: String
    @Binding var appFolderName: String
    @Binding var rootPath: String
    @Binding var refreshToken: String
    @Binding var accessToken: String
    let isConnecting: Bool
    
    private enum AuthMode: String, CaseIterable, Identifiable {
        case service = "鉴权服务（推荐）"
        case direct = "直连百度开放平台"
        var id: String { rawValue }
    }

    @State private var authMode: AuthMode = .service
    @State private var showSecret = false
    @State private var isCheckingHealth = false
    @State private var healthNotice: (ok: Bool, text: String)?
    
    // OAuth 授权状态
    // 单一状态变量承载成功/失败提示，消除双状态同步 footgun（DEF-086）
    private enum AuthNotice: Equatable {
        case success(String)
        case failure(String)
    }
    @State private var isAuthorizing = false
    @State private var authNotice: AuthNotice?
    @State private var deviceCodeResponse: BaiduPanDeviceCodeResponse?
    @State private var pollingTask: Task<Void, Never>?
    @State private var copiedNotice = false
    
    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            // MARK: - OAuth 授权绑定区块
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Image(systemName: "person.crop.circle.badge.checkmark")
                        .foregroundColor(refreshToken.isEmpty ? .secondary : .green)
                    Text(L("baidu_oauth_title"))
                        .font(.subheadline)
                        .fontWeight(.medium)
                    Spacer()
                    if !refreshToken.isEmpty && !isAuthorizing {
                        Button(L("baidu_oauth_reauth")) {
                            startDeviceCodeAuthorization()
                        }
                        .font(.caption)
                        .buttonStyle(.borderless)
                        .foregroundColor(.blue)
                    }
                }

                if !refreshToken.isEmpty && !isAuthorizing {
                    if BaiduPanTokenStore().needsReauth(vaultID: "default") {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundColor(.orange)
                            Text(L("baidu_oauth_reauth_needed"))
                                .font(.caption)
                                .foregroundColor(.orange)
                        }
                        .padding(8)
                        .background(Color.orange.opacity(0.08))
                        .cornerRadius(6)
                    } else {
                        HStack(spacing: 6) {
                            Image(systemName: "checkmark.circle.fill")
                                .foregroundColor(.green)
                            Text(L("baidu_oauth_success_detail"))
                                .font(.caption)
                                .foregroundColor(.secondary)
                        }
                        .padding(8)
                        .background(Color.green.opacity(0.08))
                        .cornerRadius(6)
                    }
                } else if isAuthorizing {
                    VStack(alignment: .leading, spacing: 8) {
                        if let code = deviceCodeResponse {
                            Text(L("baidu_oauth_steps"))
                                .font(.caption)
                                .foregroundColor(.secondary)

                            HStack(spacing: 12) {
                                Text(code.user_code)
                                    .font(.system(.title3, design: .monospaced))
                                    .fontWeight(.bold)
                                    .foregroundColor(.blue)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(Color.blue.opacity(0.1))
                                    .cornerRadius(6)

                                Button {
                                    copyCodeAndOpenWeb(code)
                                } label: {
                                    Label(copiedNotice ? L("baidu_oauth_copied_opened") : L("baidu_oauth_copy_and_open"), systemImage: "arrow.up.right.square")
                                }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                            }

                            HStack(spacing: 8) {
                                ProgressView()
                                    .scaleEffect(0.7)
                                    .frame(width: 16, height: 16)
                                Text(L("baidu_oauth_waiting"))
                                    .font(.caption2)
                                    .foregroundColor(.secondary)
                                Spacer()
                                Button(L("cancel")) {
                                    cancelAuthorization()
                                }
                                .font(.caption)
                                .buttonStyle(.borderless)
                                .foregroundColor(.red)
                            }
                            .padding(.top, 4)
                        } else {
                            HStack(spacing: 8) {
                                ProgressView()
                                    .scaleEffect(0.7)
                                    .frame(width: 16, height: 16)
                                Text(L("baidu_oauth_requesting_code"))
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                                Spacer()
                                Button(L("cancel")) {
                                    cancelAuthorization()
                                }
                                .font(.caption)
                                .buttonStyle(.borderless)
                            }
                        }
                    }
                    .padding(10)
                    .background(Color.primary.opacity(0.04))
                    .cornerRadius(8)
                } else {
                    Button {
                        startDeviceCodeAuthorization()
                    } label: {
                        HStack(spacing: 6) {
                            Image(systemName: "qrcode")
                            Text(L("baidu_oauth_start"))
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isAuthButtonDisabled)
                    Text(L("baidu_oauth_desc"))
                        .font(.caption)
                        .foregroundColor(.secondary)
                }

                if let notice = authNotice {
                    switch notice {
                    case .success(let msg):
                        Text(msg)
                            .font(.caption)
                            .foregroundColor(.green)
                    case .failure(let msg):
                        Text(msg)
                            .font(.caption)
                            .foregroundColor(.red)
                    }
                }
            }

            DisclosureGroup(L("baidu_oauth_advanced")) {
                advancedSettings
            }
            .disabled(isConnecting || isAuthorizing)
        }
        .onAppear {
            if authServiceURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !appKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
                !clientSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                authMode = .direct
            }
        }

        .onChange(of: authMode) { mode in
            if mode == .direct {
                authServiceURL = ""
            } else if authServiceURL.isEmpty {
                authServiceURL = BaiduPanStorageConfig.defaultAuthServiceURL
            }
        }
        .onDisappear {
            pollingTask?.cancel()
            pollingTask = nil
        }
    }

    @ViewBuilder
    private var advancedSettings: some View {
        VStack(alignment: .leading, spacing: 12) {
            Picker(L("ui.authentication_method.d797af268e"), selection: $authMode) {
                ForEach(AuthMode.allCases) { mode in
                    Text(mode == .service ? L("ui.authentication_service_recommended.8c5227847e") : L("ui.direct_baidu_open_platform.4008197cb8")).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            if authMode == .service {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Image(systemName: "server.rack")
                            .foregroundColor(.accentColor)
                        Text(L("ui.standalone_authentication_service.5b4c652c15"))
                            .font(.subheadline.weight(.medium))
                        Spacer()
                        Button {
                            checkAuthServiceHealth()
                        } label: {
                            if isCheckingHealth {
                                ProgressView().controlSize(.mini)
                            } else {
                                Text(L("ui.check_connection.65a6fe9a58"))
                            }
                        }
                        .controlSize(.small)
                        .disabled(authServiceURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isCheckingHealth)
                    }

                    TextField(L("ui.authentication_service_url.376ad7e837"), text: $authServiceURL)
                        .textFieldStyle(.roundedBorder)
                        .disabled(isConnecting || isAuthorizing)

                    HStack(spacing: 8) {
                        TextField(L("ui.app_id_same_as_server.463d9c36ac"), text: $appID)
                            .textFieldStyle(.roundedBorder)
                            .disabled(isConnecting || isAuthorizing)
                        TextField(L("ui.application_folder_name.aefac6f627"), text: $appFolderName)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 140)
                            .disabled(isConnecting || isAuthorizing)
                    }

                    if let healthNotice {
                        HStack(spacing: 5) {
                            Image(systemName: healthNotice.ok ? "checkmark.circle.fill" : "exclamationmark.triangle.fill")
                                .foregroundColor(healthNotice.ok ? .green : .orange)
                            Text(healthNotice.text)
                                .font(.caption2)
                                .foregroundColor(healthNotice.ok ? .green : .orange)
                        }
                    } else {
                        Text(L("ui.the_client_does_not_store_appkey_or_secretkey_your_d.b33e528d47"))
                            .font(.caption2)
                            .foregroundColor(.secondary)
                    }
                }
                .padding(10)
                .background(Color.primary.opacity(0.035))
                .cornerRadius(8)
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    TextField(L("ui.appkey_client_id.129c2f2dd3"), text: $appKey)
                        .textFieldStyle(.roundedBorder)
                        .disabled(isConnecting || isAuthorizing)

                    HStack(spacing: 6) {
                        if showSecret {
                            TextField(L("ui.secretkey_client_secret.29e6fb0c0e"), text: $clientSecret)
                                .textFieldStyle(.roundedBorder)
                                .disabled(isConnecting || isAuthorizing)
                        } else {
                            SecureField(L("ui.secretkey_client_secret.29e6fb0c0e"), text: $clientSecret)
                                .textFieldStyle(.roundedBorder)
                                .disabled(isConnecting || isAuthorizing)
                        }
                        Button {
                            showSecret.toggle()
                        } label: {
                            Image(systemName: showSecret ? "eye.slash" : "eye")
                                .foregroundColor(.secondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel(showSecret ? L("ui.hide_secret.b6c80016ea") : L("ui.show_secret.280b09957a"))
                        .help(showSecret ? L("ui.hide_secret.b6c80016ea") : L("ui.show_secret.280b09957a"))
                    }

                    HStack(spacing: 8) {
                        TextField(L("ui.app_id_optional.42613d9e92"), text: $appID)
                            .textFieldStyle(.roundedBorder)
                            .disabled(isConnecting || isAuthorizing)
                        TextField(L("ui.application_folder_name.aefac6f627"), text: $appFolderName)
                            .textFieldStyle(.roundedBorder)
                            .frame(width: 140)
                            .disabled(isConnecting || isAuthorizing)
                    }

                    SecureField(L("ui.manual_token_optional_access_or_refresh_token.f1f0b6731d"), text: $refreshToken)
                        .textFieldStyle(.roundedBorder)
                        .disabled(isConnecting || isAuthorizing)
                    Text(L("ui.direct_mode_calls_baidu_s_official_oauth_api_and_req.f8fcad8b73"))
                        .font(.caption2)
                        .foregroundColor(.secondary)
                }
                .padding(10)
                .background(Color.primary.opacity(0.035))
                .cornerRadius(8)
            }
        }
    }

    private var isAuthButtonDisabled: Bool {
        if isConnecting { return true }
        if authMode == .service {
            return authServiceURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
        return appKey.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || clientSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    // MARK: - OAuth 授权逻辑
    
    private func checkAuthServiceHealth() {
        guard StorageType.baidupan.isAvailable else { return }
        guard let baseURL = BaiduPanStorageConfig.validatedAuthServiceBaseURL(authServiceURL),
              let url = URL(string: baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + "/healthz") else {
            healthNotice = (false, L("ui.invalid_url_public_services_require_https_http_is_al.cb2a93e1cb"))
            return
        }
        isCheckingHealth = true
        healthNotice = nil
        Task {
            do {
                let (data, response) = try await URLSession.shared.data(from: url)
                let status = (response as? HTTPURLResponse)?.statusCode ?? 0
                struct HealthResp: Decodable { let status: String?; let configured: Bool?; let appId: String? }
                let decoded = try? JSONDecoder().decode(HealthResp.self, from: data)
                await MainActor.run {
                    isCheckingHealth = false
                    guard status == 200, decoded?.status == "ok" else {
                        healthNotice = (false, L("ui.service_error_http_1.15724b3f5d", "\(status)"))
                        return
                    }
                    if decoded?.configured == true {
                        let idText = (decoded?.appId?.isEmpty == false) ? "（AppID: \(decoded!.appId!)）" : ""
                        healthNotice = (true, L("ui.connected_server_credentials_are_ready_1.ce8377d70f", "\(idText)"))
                    } else {
                        healthNotice = (false, L("ui.service_is_online_but_baidu_app_key_baidu_client_sec.51d446c2ad"))
                    }
                }
            } catch {
                await MainActor.run {
                    isCheckingHealth = false
                    healthNotice = (false, L("ui.connection_failed.a20a41393e") + UIError(error))
                }
            }
        }
    }

    private func startDeviceCodeAuthorization() {
        guard StorageType.baidupan.isAvailable else { return }
        authNotice = nil
        isAuthorizing = true
        deviceCodeResponse = nil
        copiedNotice = false
        
        let config = BaiduPanStorageConfig(
            appID: appID.trimmingCharacters(in: .whitespacesAndNewlines),
            appKey: authMode == .direct ? appKey.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            clientSecret: authMode == .direct ? clientSecret.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            authServiceURL: authMode == .service ? authServiceURL.trimmingCharacters(in: .whitespacesAndNewlines) : "",
            appFolderName: appFolderName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? BaiduPanStorageConfig.builtInAppFolderName : appFolderName.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        
        let client = BaiduPanAPIClient(config: config, vaultID: "default")
        
        pollingTask?.cancel()
        pollingTask = Task {
            do {
                let codeResp = try await client.requestDeviceCode()
                await MainActor.run {
                    guard !Task.isCancelled else { return }
                    self.deviceCodeResponse = codeResp
                    copyCodeAndOpenWeb(codeResp)
                }
                
                // The Baidu device flow supplies a minimum interval and a deadline.
                // A monotonic clock avoids continuing polls after a wall-clock adjustment.
                let clock = ContinuousClock()
                var interval = Duration.seconds(max(5, codeResp.interval))
                let deadline = clock.now.advanced(by: .seconds(max(0, codeResp.expires_in)))

                while clock.now < deadline {
                    let nextPoll = clock.now.advanced(by: interval)
                    guard nextPoll < deadline else { break }
                    try await clock.sleep(until: nextPoll)
                    try Task.checkCancellation()
                    guard clock.now < deadline else { break }
                    
                    do {
                        let tokenResp = try await client.exchangeDeviceCode(codeResp.device_code)
                        if let error = tokenResp.error, !error.isEmpty {
                            // 设备流 OAuth 错误串分流：authorization_pending/slow_down 继续轮询；其余终止
                            let msg = BaiduPanErrorMapping.oauthErrorMessage(for: error, description: nil)
                            if msg.isEmpty {
                                if error == "slow_down" { interval += .seconds(5) }
                                continue
                            } else {
                                await MainActor.run {
                                    self.authNotice = .failure(msg)
                                    self.isAuthorizing = false
                                }
                                return
                            }
                        }
                        
                        // 授权成功：落凭据 + 拉 vip_type（completeAuthorization 封装 D-08 授权触发）
                        do {
                            try await client.completeAuthorization(tokenResp)
                            await MainActor.run {
                                self.refreshToken = tokenResp.refresh_token ?? ""
                                self.accessToken = tokenResp.access_token ?? ""
                                self.isAuthorizing = false
                                self.authNotice = nil
                                self.deviceCodeResponse = nil
                                // REQ001-A.1.4（AD-35 R-2/R-4）：重连成功后即时聚合翻转
                                //（saveAuthorized 落库已清 needs_reauth=0；此处调 refreshBaiduOfflineState
                                // 即时 isBaiduOffline→false + 复位 auth 队列项 + 唤醒 SyncService，闭环 B-2/AC-3）
                                self.appState.refreshBaiduOfflineState()
                            }
                            return
                        } catch {
                            // completeAuthorization 抛错：
                            // ① persistAuthorized 失败（缺 access/refresh）→ 凭据未落库；
                            // ② userInfo 失败 → 凭据已落库，不回滚（vip_type 挂载时由 BaiduPanStorageClient 补取）。
                            let credsLikelyLanded = (tokenResp.access_token?.isEmpty == false) && (tokenResp.refresh_token?.isEmpty == false)
                            await MainActor.run {
                                if credsLikelyLanded {
                                    self.refreshToken = tokenResp.refresh_token ?? ""
                                    self.accessToken = tokenResp.access_token ?? ""
                                    self.authNotice = .success(L("baidu_oauth_success_uinfo_pending"))
                                    self.isAuthorizing = false
                                    self.deviceCodeResponse = nil
                                    // REQ001-A.1.4：凭据已落库（userInfo 失败不回滚），同样即时聚合
                                    self.appState.refreshBaiduOfflineState()
                                } else {
                                    self.authNotice = .failure(L("baidu_oauth_err_no_tokens"))
                                    self.isAuthorizing = false
                                }
                            }
                            return
                        }
                    } catch is CancellationError {
                        return
                    } catch let error as StorageError {
                        if error.statusCode == 429 {
                            interval += .seconds(5)
                            continue
                        }
                        if error.statusCode == 408 || error.statusCode.map({ $0 >= 500 }) == true {
                            continue
                        }
                        throw error
                    } catch let error as URLError where error.code == .cancelled {
                        return
                    } catch is URLError {
                        // A transient transport failure must not shorten the poll interval.
                        continue
                    }
                }
                
                await MainActor.run {
                    self.authNotice = .failure(L("baidu_oauth_err_timeout"))
                    self.isAuthorizing = false
                    self.deviceCodeResponse = nil
                }
            } catch {
                guard !Task.isCancelled else { return }
                await MainActor.run {
                    // 区分未配置（appKey 空）vs 网络错误 vs 其他
                    if case StorageError.notConfigured = error {
                        self.authNotice = .failure(L("baidu_oauth_err_not_configured"))
                    } else if let urlError = error as? URLError {
                        // REQ001-F.1.1（AD-123 Q-2②）：可操作前缀包裹，localizedDescription 仅作括号补充
                        self.authNotice = .failure(L("baidu_oauth_err_network", urlError.localizedDescription))
                    } else {
                        self.authNotice = .failure(L("baidu_oauth_err_request_failed", UIError(error)))
                    }
                    self.isAuthorizing = false
                    self.deviceCodeResponse = nil
                }
            }
        }
    }
    
    private func copyCodeAndOpenWeb(_ code: BaiduPanDeviceCodeResponse) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(code.user_code, forType: .string)
        // 授权服务地址可自定义，浏览器只打开百度官方设备授权页。
        if let url = URL(string: "https://openapi.baidu.com/device"), NSWorkspace.shared.open(url) {
            copiedNotice = true
            authNotice = nil
        } else {
            // REQ001-F.1.1（AD-123 Q-2③）：URL 构造失败兜底提示（原静默缺口）；
            // 授权码已复制到剪贴板，引导用户手动打开授权页粘贴
            authNotice = .failure(L("baidu_oauth_err_open_url"))
        }
    }
    
    private func cancelAuthorization() {
        pollingTask?.cancel()
        pollingTask = nil
        isAuthorizing = false
        deviceCodeResponse = nil
        authNotice = nil
    }
}
