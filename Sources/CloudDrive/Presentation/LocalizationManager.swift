//
//  LocalizationManager.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  多语言国际化管理 (支持运行时中文与英文动态切换)
//

import SwiftUI
import Combine
import CloudDriveCore
import CloudDriveStorage
import CloudDriveSync
import CloudDriveSupport
import CloudDriveContracts
import CloudDrivePersistence
import CloudDriveCrypto
import CloudDriveSecurity


extension AppLanguage {
    public var displayName: String {
        if self == .system { return L("language_system") }
        return Locale(identifier: rawValue).localizedString(forIdentifier: rawValue) ?? rawValue
    }
}

public final class LocalizationManager: ObservableObject {
    public static let shared = LocalizationManager()
    public static let languageDidChangeNotification = Notification.Name("CloudDriveLanguageDidChangeNotification")
    private let userDefaultsKey = "CloudDrive_AppLanguage"
    private var localeChanges: AnyCancellable?
    @Published public private(set) var selectedLanguage: AppLanguage

    private init() {
        if let saved = UserDefaults.standard.string(forKey: userDefaultsKey),
           let language = AppLanguage(rawValue: saved) {
            selectedLanguage = language == .system ? .system :
                (AppLanguage.matchingLanguage(language.rawValue, available: LocalizationCatalog.shared.availableLanguages) ?? .system)
        } else {
            selectedLanguage = .system
        }
        localeChanges = NotificationCenter.default.publisher(for: NSLocale.currentLocaleDidChangeNotification)
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                guard let self, self.selectedLanguage == .system else { return }
                self.objectWillChange.send()
                NotificationCenter.default.post(name: Self.languageDidChangeNotification, object: AppLanguage.system)
            }
    }

    public var currentEffectiveLanguage: AppLanguage {
        selectedLanguage == .system ? LocalizationCatalog.shared.systemLanguage() : selectedLanguage
    }
    public var locale: Locale { currentEffectiveLanguage.locale }
    public var layoutDirection: LayoutDirection { currentEffectiveLanguage.isRightToLeft ? .rightToLeft : .leftToRight }
    public func setLanguage(_ language: AppLanguage) {
        guard AppLanguage.allCases.contains(language) else { return }
        selectedLanguage = language
        UserDefaults.standard.set(language.rawValue, forKey: userDefaultsKey)
        NotificationCenter.default.post(name: Self.languageDidChangeNotification, object: language)
    }
    public func text(_ key: String, arguments: [CVarArg] = []) -> String {
        LocalizationCatalog.shared.text(key, language: currentEffectiveLanguage, arguments: arguments)
    }
    public func tr(_ key: String, _ arguments: CVarArg...) -> String {
        text(key, arguments: arguments)
    }
}

/// Stable translatable key and optional format arguments; no inline language switch.
public func L(_ key: String, _ arguments: CVarArg...) -> String {
    LocalizationManager.shared.text(key, arguments: arguments)
}

/// Application-produced errors retain their Foundation domain/code. The diagnostic
/// description is English; the app renders the bilingual text at presentation time.
func appPresentationError(_ key: String, code: Int = -1, arguments: [String] = []) -> NSError {
    NSError(domain: "CloudDrive", code: code, userInfo: [
        NSLocalizedDescriptionKey: LocalizationCatalog.shared.text(key, language: .english, arguments: arguments.map { $0 as CVarArg }),
        "CloudDriveMessageKey": key,
        "CloudDriveMessageArguments": arguments
    ])
}

/// UI descriptions are localized at display time; diagnostic error descriptions
/// remain English and stable in logs and persisted records.
public func UIError(_ error: Error) -> String {
    let appError = error as NSError
    if appError.domain == "CloudDrive", let key = appError.userInfo["CloudDriveMessageKey"] as? String {
        let arguments = (appError.userInfo["CloudDriveMessageArguments"] as? [String] ?? []).map { $0 as CVarArg }
        return LocalizationManager.shared.text(key, arguments: arguments)
    }
    if let value = error as? StoreConsistencyDiagnosticError {
        switch value {
        case .vfsNotInitialized: return L("ui.the_vfs_database_has_not_been_initialized_files_dire.b313721b81")
        case .vfsVaultMismatch: return L("ui.the_vfs_database_belongs_to_a_different_vault_the_sc.7672aba65e")
        case .vfsAppearsEmptyOrRebuilt(_, let syncItems, let metadata):
            return L("ui.the_vfs_database_is_empty_but_sync_records_remain_sy.f4655a13ad", "\(syncItems)", "\(metadata)")
        }
    }
    if let value = error as? DatabaseError {
        switch value {
        case .notOpened: return L("ui.database_is_not_open.81fe9e1446")
        case .connectionFailed(_, let code, _): return L("ui.database_connection_failed_1.4d3623671e", "\(code)")
        case .prepareFailed(_, let code, _): return L("ui.sql_preparation_failed_1.3120a5e6ef", "\(code)")
        case .stepFailed(_, let code, _): return L("ui.sql_execution_failed_1.19b8cd651d", "\(code)")
        case .recordNotFound: return L("ui.database_record_not_found.bd5c6f4d2c")
        case .corrupted(_, let backup): return L("ui.database_is_corrupted_backup_1.410cb7a8e8", "\(backup ?? L("generic_none_lowercase"))")
        }
    }
    if error is DirectoryDeleteRequiresRecursive {
        return L("ui.the_directory_is_not_empty_recursive_deletion_must_b.d8e9599305")
    }
    if let value = error as? VaultTrashError {
        switch value {
        case .invalidRecord: return L("ui.invalid_trash_record.ff77850145")
        case .conflictingIntent: return L("ui.a_conflicting_operation_is_still_pending.3f924b6fc5")
        case .uncertainObject: return L("ui.the_remote_item_has_not_been_verified_try_again_late.72e2bf1be9")
        case .invalidTransition: return L("ui.this_action_is_not_allowed_in_the_current_trash_stat.87ef450366")
        case .destinationConflict: return L("ui.the_restore_destination_conflicts_with_another_item_.0b86d7efec")
        case .relocationProof: return L("ui.relocation_could_not_be_verified_data_has_been_retai.10fd998ef4")
        }
    }
    if let value = error as? VaultSystemAreaError {
        switch value {
        case .collision: return L("ui.vault_management_area_name_conflicts_no_files_were_o.cc9019d35b")
        case .invalidMarker, .unexpectedIdentity: return L("ui.vault_management_area_identity_could_not_be_verified.2ca4738640")
        case .missingManagedEntry: return L("ui.a_vault_management_item_is_unavailable.b26d3d6eb9")
        case .planChanged, .vaultChanged: return L("ui.vault_state_changed_refresh_and_retry.29c4dbf133")
        case .incompleteListing: return L("ui.remote_directory_listing_is_incomplete_retry_later.47ab022014")
        }
    }
    if let value = error as? DirectoryPresentationReadError {
        switch value {
        case .busy: return L("ui.the_folder_is_being_updated_retry_later.9edc6ca7ee")
        case .unconfirmedMembership: return L("ui.the_directory_listing_has_not_been_confirmed_refresh.471bbe7e4f")
        }
    }
    if let value = error as? CryptomatorError {
        switch value {
        case .invalidDirId: return L("ui.invalid_encrypted_directory_identity.11eb0b5a04")
        case .invalidCiphertextName: return L("ui.invalid_encrypted_filename.c0ef3f60a4")
        case .networkError(let underlying): return L("ui.network_error_1.08945a6bf5", "\(UIError(underlying))")
        case .notFound: return L("ui.encrypted_item_not_found.3e6f1a6c0a")
        case .corruptedVault: return L("ui.vault_structure_is_corrupted_or_cannot_be_verified.76d39ed54d")
        }
    }
    if let value = error as? CredentialsDBError {
        switch value {
        case .encryptionUnavailable: return L("ui.credential_encryption_is_unavailable.324987a04a")
        case .decryptFailed: return L("ui.credential_decryption_failed.63b3e55949")
        case .database: return L("ui.credential_database_is_unavailable_check_system_stat.baeb1b7a83")
        }
    }
    if let value = error as? WebDAVError {
        switch value {
        case .notConfigured: return L("ui.webdav_client_is_not_configured.331294813f")
        case .invalidResponse: return L("ui.invalid_webdav_response.0bd221e186")
        case .serverError(let status): return L("ui.server_error_1.a25804c97a", "\(status)")
        case .parseError: return L("ui.failed_to_parse_webdav_response.4e6eda5f8e")
        case .authenticationFailed: return L("ui.webdav_authentication_failed.7041e383f3")
        case .fileNotFound: return L("ui.file_not_found.d6da8b056c")
        case .notConnectedToInternet: return L("ui.no_network_connection.dd28e8396a")
        case .timeout: return L("ui.request_timed_out.55b16b05fb")
        case .invalidPath: return L("ui.invalid_webdav_path.433af09de9")
        }
    }
    if let value = error as? CloudOAuthAccountStoreError {
        switch value {
        case .invalidIdentity: return L("ui.invalid_cloud_account_identity.65337ff87e")
        case .identityMismatch: return L("ui.cloud_account_or_storage_root_identity_changed.fda6b5976a")
        case .invalidAuthorization: return L("ui.invalid_cloud_authorization.2bcadf7738")
        case .missingAuthorization: return L("ui.cloud_account_authorization_is_missing.fa9fd0b077")
        case .alreadyAuthorized: return L("ui.cloud_account_already_has_an_authorization_record.908c7e73ff")
        case .reauthorizationRequired: return L("ui.cloud_account_requires_authorization_again.b91bbdc5ed")
        case .storageUnavailable: return L("ui.protected_authorization_storage_is_unavailable.9b7ae26a3d")
        case .lockBusy: return L("ui.cloud_account_authorization_is_busy_retry_shortly.1db5e053b9")
        }
    }
    if let value=error as? StorageError {
        switch value {
        case .notConfigured: return L("ui.storage_is_not_configured.402ced5dc8")
        case .notFound: return L("ui.file_or_folder_not_found.3d729a277a")
        case .invalidOperation: return L("ui.invalid_operation.7981ee5405")
        case .fileSystemError(let detail): return L("ui.file_system_error_1.437b0409cc", "\(detail)")
        case .permissionDenied: return L("ui.permission_denied.4f5d35d99d")
        case .authenticationFailed: return L("ui.authentication_failed_check_credentials.121a841945")
        case .networkError(let detail): return L("ui.network_error_1.08945a6bf5", "\(detail)")
        case .serverError(let code,let detail): return L("ui.server_error_1_2.f07d4906c1", "\(code)", "\(detail)")
        case .notSupported(let detail): return L("ui.operation_unsupported_1.4cc9be2c07", "\(detail)")
        case .indeterminateMutation(let detail): return L("ui.operation_outcome_requires_verification_1.7eb43e9dc7", "\(detail)")
        }
    }
    if let value=error as? VFSError {
        switch value {
        case .vaultLocked: return L("ui.vault_is_locked.e1d749bff1")
        case .parentNotFound: return L("ui.parent_folder_not_found.19c61f11f4")
        case .fileNotFound,.itemNotFound: return L("ui.file_or_item_not_found.10bf377ea1")
        case .encryptionFailed: return L("ui.encryption_failed.8250efb786")
        case .decryptionFailed: return L("ui.decryption_failed.b79bb8d3c8")
        case .invalidPassword: return L("ui.invalid_vault_password.4ff500868e")
        case .vaultNotFound(let path): return L("ui.valid_vault_not_found_1.61a34cbb62", "\(path)")
        case .vaultAlreadyExists(let path): return L("ui.vault_already_exists_refusing_overwrite_1.620ffda12a", "\(path)")
        case .databaseError(let detail): return L("ui.database_error_1.2f03794e46", "\(SyncDatabaseOpener.localizedRecoveryMessage(detail, language: LocalizationManager.shared.currentEffectiveLanguage))")
        case .invalidPath: return L("ui.invalid_path.9f425b75d5")
        case .networkError: return L("ui.network_error.32ea15cb46")
        case .authenticationFailed: return L("ui.authentication_failed.3646a8b586")
        case .storageNotConfigured: return L("ui.storage_is_not_configured.402ced5dc8")
        case .directoryCreationFailed(let detail): return L("ui.directory_creation_failed_1.73b0bf0e73", "\(detail)")
        case .fileOperationFailed(let detail):
            if detail == LocalizationCatalog.shared.text("err_switch_storage", language: .english) { return L("err_switch_storage") }
            return L("ui.file_operation_failed_1.60dd91f7c7", "\(detail)")
        }
    }
    if let value=error as? SyncError {
        switch value {
        case .storageNotConfigured:return L("ui.storage_is_not_configured.402ced5dc8")
        case .networkUnavailable:return L("ui.network_unavailable.395a7047a8")
        case .conflictDetected:return L("ui.conflict_detected.f8b18604e4")
        case .operationFailed(let detail):return L("ui.operation_failed_1.e42ceb9eb0", "\(detail)")
        }
    }
    return error.localizedDescription
}

// MARK: - 存储类型国际化扩展
extension StorageType {
    public var localizedName: String {
        switch self {
        case .webdav: return L("protocol_name_webdav")
        case .s3: return L("protocol_name_s3")
        case .baidupan: return L("drive_baidu_default_name")
        case .smb: return L("protocol_name_smb")
        case .ftp: return L("protocol_name_ftp")
        case .nfs: return "NFS"
        case .pan123: return L("protocol_name_pan123")
        case .local: return L("protocol_name_local")
        }
    }
}

// MARK: - 文件操作类型国际化扩展
extension FileOperationType {
    public var localizedDisplayName: String {
        switch self {
        case .create: return L("file_op_type_create")
        case .delete: return L("file_op_type_delete")
        case .move: return L("file_op_type_move")
        case .copy: return L("file_op_type_copy")
        case .upload: return L("file_op_type_upload")
        case .download: return L("file_op_type_download")
        case .modify: return L("file_op_type_modify")
        case .rename: return L("file_op_type_rename")
        }
    }
}


// Presentation-only adapters: never change Codable/raw values, diagnostic logs or queue state.
extension SyncActivityKind {
    var localizedTitle: String {
        switch self {
        case .upload: return L("file_op_type_upload")
        case .download: return L("file_op_type_download")
        case .delete: return L("file_op_type_delete")
        case .move: return L("file_op_type_move")
        case .createDirectory: return L("ui.create_folder.345a331cfe")
        case .conflict: return L("ui.conflict.95f1298583")
        }
    }
}
extension SyncActivityPhase {
    var localizedTitle: String {
        switch self {
        case .queued: return L("ui.queued.3aeed44cc5")
        case .running: return L("ui.running.db90792ce0")
        case .retryWait: return L("ui.waiting_to_retry.92e497b447")
        case .conflict: return L("ui.conflict.95f1298583")
        case .failed: return L("file_op_filter_failed")
        case .completed: return L("file_op_status_completed")
        }
    }
}
extension StoreConsistencyIssueKind {
    var localizedTitle: String {
        switch self {
        case .orphanedVFSIdentity: return L("ui.orphaned_vfs_identity.723de82cfd")
        case .orphanedAcceptanceToken: return L("ui.orphaned_creation_token.31b16e7f6c")
        case .syncItemMissingVFS: return L("ui.missing_vfs_record_for_sync_v2_item.436c9f3bf3")
        case .quarantinedJournal: return L("ui.quarantined_creation_journal.7363ec036e")
        case .orphanMetadataWithoutVFS: return L("ui.orphaned_legacy_metadata.b82fc4e1d2")
        }
    }
}
extension StorageRateLimitInfo {
    var localizedTitle: String {
        switch kind {
        case .serverFrequencyLimit: return L("ui.server_rate_limit_backing_off.c494fea4ac")
        case .serverCooldown: return L("ui.server_cooldown.86b969d29b")
        case .localQuotaExceeded: return L("ui.local_request_limit_reached.6afc389508")
        case .transientBusy: return L("ui.server_busy_waiting_to_retry.0860ee82b4")
        case .unknown: return L("ui.waiting_to_retry_sync.1eea3d9529")
        }
    }
    var localizedHint: String {
        switch kind {
        case .serverFrequencyLimit: return L("ui.the_server_did_not_specify_a_recovery_time_retrying_.860be7269c")
        case .serverCooldown: return L("ui.the_server_requested_a_cooldown_sync_will_retry_afte.31a1f78aaf")
        case .localQuotaExceeded: return L("ui.the_local_request_limit_prevents_further_high_freque.15a7d9f371")
        case .transientBusy: return L("ui.the_server_is_busy_with_other_tasks_retrying_automat.5770c17771")
        case .unknown: return L("ui.waiting_for_the_next_automatic_retry.090dc14428")
        }
    }
}
extension FinderDownloadIncident {
    func localizedUserHint(cooldownActive: Bool) -> String {
        userHint(cooldownActive: cooldownActive, language: LocalizationManager.shared.currentEffectiveLanguage)
    }
}
extension StoreConsistencyIssue {
    var localizedDetail: String {
        // Normalize older diagnostic fragments to their English form, then render the current language.
        let keys = ["diagnostic.detail.1", "diagnostic.detail.2", "diagnostic.detail.3", "diagnostic.detail.4", "diagnostic.detail.5", "diagnostic.detail.6", "diagnostic.detail.7", "diagnostic.detail.8"]
        let catalog = LocalizationCatalog.shared
        return keys.reduce(detail) { value, key in
            let english = catalog.text(key, language: .english)
            let historic = catalog.text(key, language: .chinese)
            return value.replacingOccurrences(of: historic, with: english)
                        .replacingOccurrences(of: english, with: L(key))
        }
    }
}
extension SavedDrive {
    var localizedSummary: String {
        switch config {
        case .baidupan(let c): return L("ui.my_application_data_1.c01ad93617", "\(c.appFolderName)")
        case .pan123: return L("protocol_name_pan123")
        case .local: return L("protocol_name_local")
        default: return summary
        }
    }
}
extension BaiduPanTier {
    var localizedName: String {
        switch self {
        case .standard: return L("ui.standard.232314ad4d")
        case .vip: return L("ui.vip.9f01400ec9")
        case .svip: return L("ui.super_vip_svip.f99f8445cf")
        }
    }
}

/// Built-in ignore-rule translations do not change rule patterns or saved category keys.
func localizedBuiltinRuleComment(_ pattern: String, fallback: String) -> String {
    switch pattern {
    case ".DS_Store": return L("ui.macos_folder_metadata.ec84cc5b75")
    case "._*": return L("ui.macos_resource_fork_files.b27c94054b")
    case ".AppleDouble": return L("ui.appledouble_folder.e6a9de1fdc")
    case ".Trashes": return L("ui.macos_trash.8e6606eb2b")
    case ".Spotlight-V100": return L("ui.spotlight_index.ff672415b5")
    case ".fseventsd": return L("ui.fsevents_event_stream.47c6691339")
    case "Thumbs.db": return L("ui.windows_thumbnail_database.fd0610c95a")
    case "desktop.ini": return L("ui.windows_folder_settings.4d095af2ea")
    case "ehthumbs.db": return L("ui.windows_media_thumbnails.bcb42c8fe6")
    case "$RECYCLE.BIN/": return L("ui.windows_recycle_bin.feee07ad5d")
    case "~$*": return L("ui.microsoft_office_temporary_lock_file.c7ddc7defa")
    case "*.nosync": return L("ui.files_excluded_from_sync_icloud_convention.b1a946e479")
    case "*.nosync/": return L("ui.folders_excluded_from_sync_icloud_convention.b658eae03a")
    case ".nosync": return L("ui.sync_exclusion_marker.29b870dfdb")
    default: return fallback
    }
}
func localizedDeveloperPreset(_ category: String) -> String {
    switch category {
    case "IDE 配置": return L("ui.ide_settings.fbbd2889a8")
    case "版本控制 (VCS)": return L("ui.version_control_vcs.9fe3c6da98")
    case "通用缓存与日志": return L("ui.general_cache_and_logs.9b39a264ce")
    default: return category
    }
}

/// SwiftUI roots created by AppKit receive the same locale and writing direction.
struct LocalizedHost<Content: View>: View {
    @ObservedObject private var language = LocalizationManager.shared
    let content: Content
    var body: some View {
        content.environment(\.locale, language.locale)
            .environment(\.layoutDirection, language.layoutDirection)
    }
}
func localizedNumber(_ value: Double, digits: Int = 1) -> String {
    LocalizationCatalog.shared.decimal(value, digits: digits, language: LocalizationManager.shared.currentEffectiveLanguage)
}
func localizedPercent(_ fraction: Double, digits: Int = 1) -> String {
    LocalizationCatalog.shared.percent(fraction, digits: digits, language: LocalizationManager.shared.currentEffectiveLanguage)
}
func localizedDateTime(_ value: Date) -> String {
    LocalizationCatalog.shared.dateTime(value, language: LocalizationManager.shared.currentEffectiveLanguage)
}
func localizedTime(_ value: Date) -> String {
    LocalizationCatalog.shared.time(value, language: LocalizationManager.shared.currentEffectiveLanguage)
}

func localizedInteger(_ value: Int) -> String {
    LocalizationCatalog.shared.integer(value, language: LocalizationManager.shared.currentEffectiveLanguage)
}
func localizedDateTime(_ value: Date, dateStyle: DateFormatter.Style, timeStyle: DateFormatter.Style) -> String {
    LocalizationCatalog.shared.formattedDate(value, language: LocalizationManager.shared.currentEffectiveLanguage, dateStyle: dateStyle, timeStyle: timeStyle)
}
func localizedFileSize(_ bytes: Int64, allowedUnits: ByteCountFormatStyle.Units = .all) -> String {
    LocalizationCatalog.shared.fileSize(bytes, language: LocalizationManager.shared.currentEffectiveLanguage, allowedUnits: allowedUnits)
}
func localizedAuditTimestamp(_ entry: OperationAuditEntry, includeDate: Bool) -> String {
    guard let date = entry.parsedTimestamp else { return entry.timestamp }
    return localizedDateTime(date, dateStyle: includeDate ? .medium : .none, timeStyle: .medium)
}
func localizedAuditSize(_ entry: OperationAuditEntry) -> String? { entry.sizeBytes.map { localizedFileSize($0) } }
func localizedNameList(_ names: [String]) -> String {
    names.formatted(.list(type: .and, width: .standard).locale(LocalizationManager.shared.locale))
}
func isolatedConfirmationName(_ name: String) -> String { LocalizationCatalog.isolatedConfirmationName(name) }
