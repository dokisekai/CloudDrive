import SwiftUI
import CloudDriveStorage
import CloudDriveContracts

/// Independent read-only qualification entry. OAuth success alone is not
/// admission to the encrypted namespace/Finder write pipeline.
struct CloudOAuthConnectionView: View {
    let provider: CloudOAuthProvider
    @Binding var isBusy: Bool
    @State private var running = false
    @State private var result: String?
    @State private var task: Task<Void, Never>?
    @State private var succeeded = false
    @State private var activeClient: (any StorageClient)?
    @State private var fixtureProgress: String?
    @State private var confirmFixture = false

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            VStack(alignment: .leading, spacing: 12) {
                Label(L("ui.authorize_your_account.4c5c63b041"), systemImage: "person.badge.key")
                    .font(.headline)
                Text(L("ui.sign_in_with_your_own_account_in_your_browser_no_app.5194b58343"))
                    .font(.subheadline).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if CloudOAuthRegistrationCatalog.qualificationRegistration(for: provider) == nil {
                    Label(L("ui.provider_registration_is_not_yet_available.58709d7d6c"), systemImage: "clock")
                        .font(.caption).foregroundStyle(.secondary)
                }
                HStack(spacing: 12) {
                    Button { start() } label: {
                        Label(running ? L("ui.working.c6c96d3860") : L("ui.sign_in_and_authorize.f2c36bfa55"),
                              systemImage: "arrow.up.right.square")
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(running || CloudOAuthRegistrationCatalog.qualificationRegistration(for: provider) == nil)
                    if running {
                        ProgressView().controlSize(.small)
                        Button(L("cancel")) { task?.cancel() }
                    }
                }
            }
            .padding(18)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CDColor.Surface.card, in: RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).strokeBorder(CDColor.Border.subtle))
            CDInfoBanner(text: L("ui.connection_preview_only_vault_creation_finder_mounti.29c5f5429a"),
                         icon: "info.circle", tint: .blue)
            if succeeded, provider != .oneDrive, activeClient != nil {
                DisclosureGroup(L("ui.developer_qualification.c1c7fa8a46")) {
                    Button { confirmFixture = true } label: {
                        Label(L("ui.isolated_read_write_qualification.77a6a80e8a"), systemImage: "checklist")
                    }
                    .disabled(running)
                }
            }
            if let fixtureProgress {
                Text(fixtureProgress).font(.caption).foregroundStyle(.secondary)
                    .textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if let result {
                Label(result, systemImage: succeeded ? "checkmark.circle.fill" : "info.circle")
                    .font(.caption).foregroundStyle(succeeded ? Color.green : Color.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .onChange(of: running) { value in isBusy = value }
        .onDisappear { task?.cancel(); activeClient = nil; isBusy = false }
        .alert(L("ui.run_isolated_cloud_read_write_test.a295a7f90e"), isPresented: $confirmFixture) {
            Button(L("cancel"), role: .cancel) {}
            Button(L("ui.start_test.9e3b06700b")) { runFixture() }
        } message: {
            Text(L("ui.create_synthetic_samples_in_a_new_randomly_named_fol.fcd9b496d7"))
        }
    }
    @MainActor private func start() {
        guard !running, let registration = CloudOAuthRegistrationCatalog.qualificationRegistration(for: provider) else { return }
        running = true; succeeded = false; result = nil; activeClient = nil; fixtureProgress = nil
        let selected = provider, id = registration.clientID, secret = registration.desktopClientCredential
        task = Task { @MainActor in
            defer { running = false; task = nil }
            var connectionReadStarted = false
            do {
                let cleanID = id.trimmingCharacters(in: .whitespacesAndNewlines)
                let tokens: CloudOAuthTokens
                if selected == .oneDrive {
                    tokens = try await OneDriveMSALAuthorization.authorize(clientID: cleanID)
                } else {
                    let attempt = try CloudOAuthAuthorization(provider: selected, clientID: cleanID)
                    tokens = try await CloudOAuthLoopback(authorization: attempt).authorize(desktopClientSecret: secret)
                }
                let session = CloudOAuthTokenSession(provider: selected, clientID: cleanID,
                                                     desktopClientSecret: secret, tokens: tokens)
                let access: @Sendable () async throws -> String = { try await session.accessToken() }
                let client: any StorageClient
                switch selected {
                case .oneDrive: client = OneDriveStorageClient(accessToken: access)
                case .dropbox: client = DropboxStorageClient(accessToken: access)
                case .googleDrive: client = GoogleDriveStorageClient(accessToken: access)
                }
                connectionReadStarted = true
                guard try await client.testConnection() else { throw StorageError.authenticationFailed }
                try Task.checkCancellation()
                activeClient = client
                succeeded = true
                result = L("ui.authorization_and_read_only_connection_verified_encr.5bfa5a8e61")
            } catch let rejection as CloudOAuthTokenRejection {
                if rejection.clientCredentialRequired {
                    result = L("ui.google_desktop_registration_credential_is_missing_or.c19c85f69d")
                } else {
                    result = L("ui.token_exchange_failed_http_1_2.84c3f31276", "\(rejection.statusCode)", "\(rejection.category)")
                }
            } catch OneDriveMSALAuthorizationError.cacheCleanupFailed {
                result = L("ui.msal_temporary_cache_cleanup_could_not_be_confirmed_.6888180342")
            } catch OneDriveMSALAuthorizationError.existingAccountCache {
                result = L("ui.existing_msal_account_cache_detected_verification_st.d322ced8f9")
            } catch is CancellationError {
                result = L("ui.authorization_cancelled.e587783d75")
            } catch {
                // Never show response bodies, signed URLs, codes or tokens.
                if connectionReadStarted {
                    result = L("ui.the_authorization_token_was_obtained_but_sdk_read_ve.655bf1aa8b")
                } else {
                    result = L("ui.browser_authorization_or_local_token_exchange_failed.ceeefcb187")
                }
            }
        }
    }
    @MainActor private func runFixture() {
        guard !running, let client = activeClient, provider != .oneDrive else { return }
        running = true
        fixtureProgress = L("ui.running_isolated_test.d94b7dc15f")
        let selected = provider
        task = Task { @MainActor in
            defer { running = false; task = nil }
            let report = await CloudOAuthFixtureRunner.run(provider: selected, client: client) { step in
                Task { @MainActor in if running { fixtureProgress = step } }
            }
            var summary = [L("ui.fixture.09e677e82a") + report.fixtureName]
            summary.append(L("ui.passed.882d650e63") + report.completed.joined(separator: " · "))
            if let failure = report.failedStage { summary.append(L("ui.failed.55ccdc4e1d") + failure) }
            if !report.blockers.isEmpty { summary.append(L("ui.not_qualified.a4ba6bb97e") + report.blockers.joined(separator: " · ")) }
            summary.append(report.cleanedUp ? L("ui.fixture_cleaned.f5cdb75f30") : L("ui.fixture_retained_to_avoid_unverified_recursive_clean.b1609dbfde"))
            fixtureProgress = summary.joined(separator: "\n")
        }
    }

}
