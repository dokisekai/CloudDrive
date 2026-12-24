//
// AddDriveSheet.swift
// CloudDrive — standard protocol connection editor
//
import SwiftUI
import Darwin
import CloudDriveCore
import CloudDriveContracts
import CloudDriveStorage

struct AddDriveSheet: View {
    @Environment(\.dismiss) var dismiss
    @EnvironmentObject var appState: AppState
    @ObservedObject private var localization = LocalizationManager.shared
    var editingDrive: SavedDrive? = nil
    var onSaved: (() -> Void)? = nil

    @State private var selectedProtocol: StorageType = .webdav
    @State private var selectedCloud: CloudOAuthProvider?
    @State private var oauthBusy = false
    @State private var loaded = false
    @State private var displayAlias = ""
    @State private var endpoint = ""
    @State private var host = ""
    @State private var port = "443"
    @State private var username = ""
    @State private var password = ""
    @State private var rootPath = "/"
    @State private var share = ""
    @State private var domain = ""
    @State private var bucket = ""
    @State private var region = "us-east-1"
    @State private var pathStyle = true
    @State private var useTLS = true
    @State private var implicitTLS = false
    @State private var tlsCAPEM = ""
    @State private var export = ""
    @State private var mountPort = "0"
    @State private var uid = String(getuid())
    @State private var gid = String(getgid())
    @State private var dedicated = false
    @State private var isTesting = false
    @State private var testedConfig: StorageConfiguration?
    @State private var testMessage: String?
    @State private var errorMessage: String?

    private var oauthProviders: [CloudOAuthProvider] {
        guard editingDrive == nil, CloudOAuthRegistrationCatalog.isQualification else { return [] }
        return [.googleDrive, .dropbox].filter {
            CloudOAuthRegistrationCatalog.qualificationRegistration(for: $0) != nil
        }
    }

    var body: some View {
        SheetContainer(title: editingDrive == nil ? L("add_drive_title") : L("ui.edit_storage_connection.b53f3321d7"),
                       errorMessage: errorMessage, onClose: { dismiss() }) {
            HStack(spacing: 0) {
                if editingDrive == nil {
                    providerSidebar
                        .frame(width: 224)
                    Divider()
                }
                VStack(spacing: 0) {
                    connectionHeader
                    Divider()
                    if let provider = selectedCloud {
                        ScrollView {
                            CloudOAuthConnectionView(provider: provider, isBusy: $oauthBusy)
                                .id(provider)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(24)
                        }
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                    } else {
                        Form {
                            protocolFields
                            if editingDrive == nil {
                                Section(L("ui.connection_name.c6216ece8a")) {
                                    TextField(L("ui.alias_optional.b04eab0ffa"), text: $displayAlias,
                                              prompt: Text(L("ui.e_g_home_storage.a9fe67e41b")))
                                }
                            }
                            Section(L("ui.connection_verification.4eaf2365a8")) {
                                verificationPanel
                            }
                        }
                        .formStyle(.grouped)
                        .disabled(isTesting)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
            .onAppear { loadEditingDrive() }
        } footerActions: {
            if selectedCloud != nil {
                Button(L("done")) { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .disabled(oauthBusy)
            } else {
                Button(L("cancel")) { dismiss() }
                Button(L("add_drive_save")) { saveDrive() }
                    .keyboardShortcut(.defaultAction).buttonStyle(.borderedProminent)
                    .disabled(configuration == nil || isTesting || testedConfig != configuration)
            }
        }
        .frame(minWidth: editingDrive == nil ? 780 : 550,
               idealWidth: editingDrive == nil ? 840 : 620,
               minHeight: 560, idealHeight: 640)
    }

    private var providerSidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 5) {
                Text(L("ui.storage_protocols.96cc160f7c"))
                    .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                    .padding(.horizontal, 9).padding(.bottom, 4)
                ForEach(StorageType.allCases.filter(\.isAvailable), id: \.self) { type in
                    ProtocolSelectionCard(type: type, isSelected: selectedCloud == nil && selectedProtocol == type) {
                        selectProtocol(type)
                    }
                }
                if !oauthProviders.isEmpty {
                    Divider().padding(.vertical, 10)
                    HStack {
                        Text(L("ui.cloud_services.50719a0efc"))
                            .font(.caption.weight(.semibold)).foregroundStyle(.secondary)
                        Spacer()
                        Text(L("ui.preview.0e714e07c4"))
                            .font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary)
                    }
                    .padding(.horizontal, 9).padding(.bottom, 4)
                    ForEach(oauthProviders) { provider in
                        DriveProviderRow(title: provider.displayName,
                                         subtitle: L("ui.account_sign_in.cc35c69b16"),
                                         symbol: provider.connectionIcon, tint: provider.connectionTint,
                                         isSelected: selectedCloud == provider) {
                            selectedCloud = provider
                            errorMessage = nil
                        }
                    }
                }
            }
            .padding(12)
        }
        .background(CDColor.Surface.card.opacity(0.45))
        .disabled(isTesting || oauthBusy)
    }

    private var connectionHeader: some View {
        HStack(spacing: 12) {
            let color = selectedCloud?.connectionTint ?? selectedProtocol.themeColor
            Image(systemName: selectedCloud?.connectionIcon ?? selectedProtocol.iconName)
                .font(.system(size: 21, weight: .medium))
                .foregroundStyle(color)
                .frame(width: 48, height: 48)
                .background(color.opacity(0.10), in: RoundedRectangle(cornerRadius: 12))
            VStack(alignment: .leading, spacing: 4) {
                Text(selectedCloud?.displayName ?? ProtocolSelectionCard.title(selectedProtocol))
                    .font(.title3.weight(.semibold))
                Text(selectedCloud != nil
                     ? L("ui.sign_in_with_your_own_account.335c353abb")
                     : ProtocolSelectionCard.subtitle(selectedProtocol))
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if selectedCloud != nil {
                Text(L("ui.connection_preview.20e0a7558b"))
                    .font(.caption.weight(.medium))
                    .padding(.horizontal, 9).padding(.vertical, 5)
                    .background(Color.orange.opacity(0.1), in: Capsule())
                    .foregroundStyle(.orange)
            }
        }
        .padding(.horizontal, 24).padding(.vertical, 18)
    }

    private func selectProtocol(_ type: StorageType) {
        guard !isTesting, !oauthBusy else { return }
        selectedCloud = nil
        guard selectedProtocol != type else { return }
        // Shared form fields must not accidentally carry credentials or a
        // qualified directory from one provider into a different provider.
        selectedProtocol = type
        displayAlias = ""; endpoint = ""; host = ""; port = String(type.defaultPort)
        username = ""; password = ""; rootPath = "/"; share = ""; domain = ""
        bucket = ""; region = "us-east-1"; pathStyle = true
        useTLS = true; implicitTLS = false; tlsCAPEM = ""; export = ""; mountPort = "0"
        uid = String(getuid()); gid = String(getgid()); dedicated = false
        testedConfig = nil; testMessage = nil; errorMessage = nil
    }

    @ViewBuilder private var protocolFields: some View {
        Section(L("ui.connection_details.43552d0563")) {
            switch selectedProtocol {
            case .webdav:
                technicalField(L("ui.server_url.2a70c9bde5"), text: $endpoint, prompt: "https://example.com/dav")
                TextField(L("ui.username.a599555b81"), text: $username)
                SecureField(L("field_password"), text: $password)
            case .s3:
                technicalField(L("ui.endpoint.d1ed4d2f33"), text: $endpoint, prompt: "https://s3.example.com")
                technicalField(L("ui.bucket.e5b6429140"), text: $bucket)
                technicalField(L("ui.access_key_id.b5d9e2abef"), text: $username)
                SecureField(L("ui.secret_access_key.fcb0d31869"), text: $password)
                DisclosureGroup(L("baidu_oauth_advanced")) {
                    technicalField(L("ui.region.26b33d6496"), text: $region)
                    TextField(L("ui.root_prefix_optional.1adff93413"), text: $rootPath)
                    Toggle(L("ui.path_style_s3_compatible_servers.10250199bd"), isOn: $pathStyle)
                }
            case .smb:
                hostAndPort
                TextField(L("ui.share.65fa44f66c"), text: $share)
                TextField(L("ui.username.a599555b81"), text: $username)
                SecureField(L("field_password"), text: $password)
                TextField(L("ui.path_within_share.317da3ef58"), text: $rootPath)
                DisclosureGroup(L("baidu_oauth_advanced")) {
                    TextField(L("ui.domain_optional.3118f26953"), text: $domain)
                }
                dedicatedToggle
            case .ftp:
                hostAndPort
                TextField(L("ui.username.a599555b81"), text: $username)
                SecureField(L("field_password"), text: $password)
                TextField(L("ui.remote_path.e5f43d6647"), text: $rootPath)
                Toggle(L("ui.ftps_encrypted_transport.ffa20c29d4"), isOn: $useTLS)
                if useTLS {
                    DisclosureGroup(L("ui.server_certificate.144cc8a62a")) {
                        TextField(L("ui.connection_specific_ca_pem_optional.62d40adcff"), text: $tlsCAPEM, axis: .vertical)
                            .lineLimit(2...5)
                        Text(L("ui.private_certificate_applies_to_this_connection_hostn.bd9e5d8ebc"))
                            .font(.caption).foregroundStyle(.secondary)
                    }
                } else {
                    Label(L("ui.plaintext_ftp_trusted_private_networks_only.47094419d2"), systemImage: "exclamationmark.shield")
                        .font(.caption).foregroundStyle(.orange)
                }
                dedicatedToggle
            case .nfs:
                hostAndPort
                TextField(L("ui.nfs_export.99daf9bd18"), text: $export)
                TextField(L("ui.path_within_export.b5a8448858"), text: $rootPath)
                DisclosureGroup(L("baidu_oauth_advanced")) {
                    technicalField(L("ui.mount_port_0_auto.e0200e2469"), text: $mountPort)
                    technicalField("UID", text: $uid)
                    technicalField("GID", text: $gid)
                }
                dedicatedToggle
            default:
                Label(L("ui.this_legacy_protocol_is_disabled.43e39cd633"), systemImage: "info.circle")
            }
        }
    }

    private var verificationPanel: some View {
        VStack(alignment: .leading, spacing: 10) {
            if let testMessage {
                if testedConfig != nil && testedConfig != configuration {
                    CDInfoBanner(text: L("ui.connection_details_changed_verify_again_before_savin.c617ad8a7e"), icon: "info.circle", tint: .orange)
                } else {
                    CDInfoBanner(text: testMessage, icon: testedConfig == nil ? "exclamationmark.triangle" : "checkmark.circle.fill",
                                 tint: testedConfig == nil ? .orange : .green)
                }
            }
            HStack {
                Button(action: testConnection) {
                    Label(isTesting ? L("ui.verifying.f5d42ff7ac") : (testedConfig != nil && testedConfig == configuration ? L("ui.connection_verified.1bcbb18fb3") : L("ui.verify_connection.6647c7b4e8")),
                          systemImage: testedConfig != nil && testedConfig == configuration ? "checkmark.circle.fill" : "checkmark.shield")
                }
                .disabled(configuration == nil || isTesting)
                if isTesting { ProgressView().controlSize(.small) }
                Spacer()
                if configuration == nil {
                    Text(L("ui.complete_required_fields.af160f8b1a"))
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Text(selectedProtocol == .webdav || selectedProtocol == .s3
                 ? L("ui.verification_reads_connection_information_only_use_h.6c6e8452aa")
                 : L("ui.a_non_root_data_directory_and_separate_transaction_a.fa0db283ab"))
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    /// Keep structured protocol values in natural LTR reading order while the
    /// surrounding Form and its translated labels retain the chosen direction.
    private func technicalField(_ title: String, text: Binding<String>, prompt: String? = nil) -> some View {
        LabeledContent(title) {
            TextField("", text: text, prompt: prompt.map { Text($0) })
                .labelsHidden()
                .accessibilityLabel(title)
                .environment(\.layoutDirection, .leftToRight)
                .multilineTextAlignment(.leading)
        }
    }

    private var hostAndPort: some View {
        Group { technicalField(L("ui.host.e732aabf49"), text: $host); technicalField(L("ui.port.8128f6a138"), text: $port) }
    }
    private var dedicatedToggle: some View {
        VStack(alignment: .leading, spacing: 4) {
            Toggle(L("ui.only_cooperating_clouddrive_clients_write_this_direc.b69e48232d"), isOn: $dedicated)
            Text(L("ui.use_a_non_root_data_directory_locks_and_temporary_fi.0f9b43cae4")).font(.caption).foregroundStyle(.secondary)
        }
    }
    private func clean(_ value: String) -> String { value.trimmingCharacters(in: .whitespacesAndNewlines) }
    private func authorize(_ candidate: StorageConfiguration) -> StorageConfiguration? {
        if !password.isEmpty { return candidate.replacingSecret(password) }
        guard let editingDrive, candidate.connectionIdentity == editingDrive.config.connectionIdentity,
              let secret = DriveStore.shared.configWithSecret(for: editingDrive).secret, !secret.isEmpty else { return nil }
        return candidate.replacingSecret(secret)
    }
    private var configuration: StorageConfiguration? {
        guard selectedCloud == nil, selectedProtocol.isAvailable else { return nil }
        let address = clean(endpoint), host = clean(host), login = clean(username), secret = password
        let parsedPort = Int(port)
        func validEndpoint(_ value: String) -> Bool {
            guard let c = URLComponents(string: value), ["http","https"].contains(c.scheme?.lowercased() ?? ""), !(c.host ?? "").isEmpty,
                  c.user == nil, c.password == nil, c.fragment == nil, c.query == nil else { return false }
            return true
        }
        switch selectedProtocol {
        case .webdav:
            guard validEndpoint(address), !login.isEmpty else { return nil }
            return authorize(.webdav(WebDAVStorageConfig(baseURL: address, username: login, password: secret)))
        case .s3:
            guard validEndpoint(address), !clean(bucket).isEmpty, !login.isEmpty else { return nil }
            return authorize(.s3(S3StorageConfig(endpoint: address, region: clean(region), bucket: clean(bucket), accessKey: login, secretKey: secret, usePathStyle: pathStyle, rootPrefix: rootPath, qualifiedProtocol: true)))
        case .smb:
            guard let p = parsedPort, (1...65535).contains(p), !host.isEmpty, !clean(share).isEmpty, !login.isEmpty, dedicated else { return nil }
            return authorize(.smb(SMBStorageConfig(host: host, share: clean(share), path: rootPath, username: login, password: secret, domain: clean(domain).isEmpty ? nil : clean(domain), port: p, qualifiedProtocol: true, cooperatingNamespace: true)))
        case .ftp:
            guard let p = parsedPort, (1...65535).contains(p), !host.isEmpty, !login.isEmpty, dedicated else { return nil }
            return authorize(.ftp(FTPStorageConfig(host: host, port: p, username: login, password: secret, path: rootPath, useTLS: useTLS, qualifiedProtocol: true, cooperatingNamespace: true, implicitTLS: false, tlsCAPEM: useTLS && !clean(tlsCAPEM).isEmpty ? clean(tlsCAPEM) : nil)))
        case .nfs:
            guard let p = Int32(port), (1...65535).contains(p), let mp = Int32(mountPort), (0...65535).contains(mp),
                  let u = UInt32(uid), let g = UInt32(gid), !host.isEmpty, clean(export).hasPrefix("/"), dedicated else { return nil }
            return .nfs(NFSStorageConfig(host: host, export: clean(export), path: rootPath, port: p, mountPort: mp, uid: u, gid: g, qualifiedProtocol: true, cooperatingNamespace: true))
        default: return nil
        }
    }
    private func loadEditingDrive() {
        guard !loaded, let editingDrive else { return }
        loaded = true; selectedProtocol = editingDrive.storageType
        switch editingDrive.config {
        case .webdav(let c): endpoint=c.baseURL; username=c.username
        case .s3(let c): endpoint=c.endpoint; bucket=c.bucket; region=c.region; username=c.accessKey; pathStyle=c.usePathStyle; rootPath=c.rootPrefix
        case .smb(let c): host=c.host; port=String(c.port); share=c.share; username=c.username; domain=c.domain ?? ""; rootPath=c.path; dedicated=c.cooperatingNamespace == true
        case .ftp(let c): host=c.host; port=String(c.port); username=c.username; rootPath=c.path; useTLS=c.useTLS; implicitTLS=c.implicitTLS == true; tlsCAPEM=c.tlsCAPEM ?? ""; dedicated=c.cooperatingNamespace == true
        case .nfs(let c): host=c.host; port=String(c.port); export=c.export; rootPath=c.path; mountPort=String(c.mountPort); uid=String(c.uid); gid=String(c.gid); dedicated=c.cooperatingNamespace == true
        default: break
        }
    }

    private func testConnection() {
        guard let config = configuration else { return }
        isTesting=true; testMessage=nil; testedConfig=nil
        Task {
            do {
                let ok = try await appState.testStorageConnection(configuration: config)
                isTesting=false
                testedConfig=ok ? config : nil
                testMessage=ok ? L("test_conn_success") : L("test_conn_failed")
            } catch {
                isTesting=false; testedConfig=nil; testMessage=UIError(error)
            }
        }
    }
    private func saveDrive() {
        guard let config = configuration, testedConfig == config else {
            errorMessage = L("ui.verify_the_current_connection_first.35e7a2ba6c"); return
        }
        let name: String
        switch config {
        case .s3(let c): name = c.bucket
        case .smb(let c): name = c.host + "/" + c.share
        case .nfs(let c): name = c.host + ":" + c.export
        case .ftp(let c): name = c.host
        case .webdav(let c): name = URL(string: c.baseURL)?.host ?? c.baseURL
        default: return
        }
        let saved: SavedDrive?
        if let editingDrive {
            saved = DriveStore.shared.update(id: editingDrive.id, name: editingDrive.name, config: config, secret: config.secret)
        } else {
            let alias = clean(displayAlias)
            saved = DriveStore.shared.add(name: alias.isEmpty ? name : alias, config: config, secret: config.secret, preserveExistingName: alias.isEmpty)
        }
        guard saved != nil else { errorMessage = L("ui.could_not_save_the_connection_or_credentials_the_pre.605c21788e"); return }
        NotificationCenter.default.post(name: Notification.Name("DriveStoreDidChange"), object: nil)
        onSaved?(); dismiss()
    }
}
