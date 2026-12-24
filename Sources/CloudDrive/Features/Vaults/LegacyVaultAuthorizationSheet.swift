import SwiftUI
import CloudDriveCore
import CloudDriveStorage
import CloudDriveSupport

/// A configuration-only import intentionally does not reuse credentials from
/// a different historical signing identity. The first mount asks for them
/// explicitly and never changes a Cryptomator masterkey/password remotely.
struct LegacyVaultAuthorizationSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var localization = LocalizationManager.shared
    let vault: VaultInfo
    @ObservedObject var appState: AppState

    @State private var storagePassword = ""
    @State private var vaultPassword = ""
    @State private var submitting = false
    @State private var failure: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text(L("import_vault_password_title", vault.name))
                .font(.headline)
            Text(vault.storageType.localizedName)
                .foregroundStyle(.secondary)
            SecureField(L("field_password"), text: $storagePassword)
            if vault.isEncrypted {
                SecureField(L("vault_password_placeholder"), text: $vaultPassword)
            }
            if let failure {
                Text(failure)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .textSelection(.enabled)
            }
            HStack {
                Spacer()
                Button(L("cancel")) { dismiss() }
                    .disabled(submitting)
                Button {
                    submitting = true
                    failure = nil
                    Task { @MainActor in
                        defer { submitting = false }
                        do {
                            try await appState.authorizeImportedLegacyVault(vaultID: vault.id,
                                storagePassword: storagePassword, vaultPassword: vaultPassword)
                            storagePassword = ""
                            vaultPassword = ""
                            dismiss()
                        } catch {
                            failure = UIError(error)
                        }
                    }
                } label: {
                    if submitting { ProgressView().controlSize(.small) }
                    else { Text(L("btn_connect_and_mount")) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(submitting || (vault.isEncrypted && vaultPassword.isEmpty) || !vault.isStorageEnabled)
            }
        }
        .padding(24)
        .frame(width: 430)
        .interactiveDismissDisabled(submitting)
    }
}
