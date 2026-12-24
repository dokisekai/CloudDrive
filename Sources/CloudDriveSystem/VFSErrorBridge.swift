import CloudDriveContracts
import CloudDriveSupport
import CloudDriveSecurity
//
//  VFSErrorBridge.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  VFS 错误桥接 - 将 VFSError 转换为 Foundation 错误
//

import Foundation

/// VFS 错误桥接器 - 确保错误域兼容性
public class VFSErrorBridge {
    
    /// 将 VFSError 转换为 NSError（使用 NSCocoaErrorDomain）
    public static func convertToNSError(_ vfsError: VFSError, preferredLanguages: [String] = Locale.preferredLanguages) -> NSError {
        // Foundation errors exposed to the host follow its system language. Keep domains and codes stable.
        let language = LocalizationCatalog.shared.systemLanguage(preferredLanguages)
        func localized(_ key: String, _ arguments: CVarArg...) -> String {
            LocalizationCatalog.shared.text(key, language: language, arguments: arguments)
        }
        let domain = NSCocoaErrorDomain
        let code: Int
        let userInfo: [String: Any]
        
        switch vfsError {
        case .vaultLocked:
            code = NSFileReadNoPermissionError
            userInfo = [
                NSLocalizedDescriptionKey: localized("ui.vault_is_locked.e1d749bff1"),
                NSLocalizedFailureReasonErrorKey: localized("ui.unlock_the_vault_before_accessing_it.a8129a7f5d")
            ]
            
        case .parentNotFound:
            code = NSFileNoSuchFileError
            userInfo = [
                NSLocalizedDescriptionKey: localized("ui.parent_folder_not_found.04f125b111"),
                NSLocalizedFailureReasonErrorKey: localized("ui.could_not_find_the_specified_parent_folder.1111b32208")
            ]
            
        case .fileNotFound:
            code = NSFileNoSuchFileError
            userInfo = [
                NSLocalizedDescriptionKey: localized("ui.file_not_found.d6da8b056c"),
                NSLocalizedFailureReasonErrorKey: localized("ui.could_not_find_the_specified_file.5a9f3c2571")
            ]
            
        case .itemNotFound:
            code = NSFileNoSuchFileError
            userInfo = [
                NSLocalizedDescriptionKey: localized("ui.item_not_found.76456cd112"),
                NSLocalizedFailureReasonErrorKey: localized("ui.could_not_find_the_specified_item.d6fea251d4")
            ]
            
        case .encryptionFailed:
            code = NSFileWriteUnknownError
            userInfo = [
                NSLocalizedDescriptionKey: localized("ui.encryption_failed.8250efb786"),
                NSLocalizedFailureReasonErrorKey: localized("ui.could_not_encrypt_data.afee04400b")
            ]
            
        case .decryptionFailed:
            code = NSFileReadUnknownError
            userInfo = [
                NSLocalizedDescriptionKey: localized("ui.decryption_failed.b79bb8d3c8"),
                NSLocalizedFailureReasonErrorKey: localized("ui.could_not_decrypt_data.1920d2cb21")
            ]
            
        case .invalidPassword:
            code = NSFileReadNoPermissionError
            userInfo = [
                NSLocalizedDescriptionKey: localized("ui.incorrect_vault_password.a536b91f2d"),
                NSLocalizedFailureReasonErrorKey: localized("ui.the_password_is_incorrect.add23ac879")
            ]
            
        case .vaultNotFound(let path):
            code = NSFileNoSuchFileError
            userInfo = [
                NSLocalizedDescriptionKey: localized("ui.vault_files_not_found.a9bcea804d"),
                NSLocalizedFailureReasonErrorKey: localized("ui.no_valid_encrypted_vault_files_masterkey_cryptomator.81d2e57ede", "\(path)")
            ]
            
        case .databaseError(let detail):
            code = NSFileReadUnknownError
            userInfo = [
                NSLocalizedDescriptionKey: localized("ui.database_error.1481c12294"),
                NSLocalizedFailureReasonErrorKey: detail
            ]
            
        case .invalidPath:
            code = NSFileNoSuchFileError
            userInfo = [
                NSLocalizedDescriptionKey: localized("ui.invalid_path.6c2ae6378b"),
                NSLocalizedFailureReasonErrorKey: localized("ui.the_path_format_is_invalid.8094603631")
            ]
            
        case .networkError:
            code = NSURLErrorCannotConnectToHost
            userInfo = [
                NSLocalizedDescriptionKey: localized("ui.network_error.32ea15cb46"),
                NSLocalizedFailureReasonErrorKey: localized("ui.could_not_reach_the_remote_server.285b67859d")
            ]
            
        case .authenticationFailed:
            code = NSURLErrorUserAuthenticationRequired
            userInfo = [
                NSLocalizedDescriptionKey: localized("ui.authentication_failed.e4df0f070d"),
                NSLocalizedFailureReasonErrorKey: localized("ui.incorrect_username_or_password.8a0eb571be")
            ]
            
        case .storageNotConfigured:
            code = NSFileReadUnknownError
            userInfo = [
                NSLocalizedDescriptionKey: localized("ui.storage_is_not_configured.402ced5dc8"),
                NSLocalizedFailureReasonErrorKey: localized("ui.configure_storage_first.413d593382")
            ]
            
        case .directoryCreationFailed(let detail):
            code = NSFileWriteUnknownError
            userInfo = [
                NSLocalizedDescriptionKey: localized("ui.directory_creation_failed.ac40bcceda"),
                NSLocalizedFailureReasonErrorKey: detail
            ]
            
        case .fileOperationFailed(let detail):
            code = NSFileWriteUnknownError
            userInfo = [
                NSLocalizedDescriptionKey: localized("ui.file_operation_failed.eed9fb9106"),
                NSLocalizedFailureReasonErrorKey: detail
            ]
            
        case .vaultAlreadyExists(let path):
            code = NSFileWriteFileExistsError
            userInfo = [
                NSLocalizedDescriptionKey: localized("ui.vault_already_exists.220741e188"),
                NSLocalizedFailureReasonErrorKey: localized("ui.path_1_already_contains_vault_files_or_data_refusing.0264b81a78", "\(path)")
            ]
        }
        
        return NSError(domain: domain, code: code, userInfo: userInfo)
    }
    
    /// 执行可能抛出 VFSError 的操作，并将错误转换为 NSError
    public static func execute<T>(_ operation: () throws -> T) throws -> T {
        do {
            return try operation()
        } catch let vfsError as VFSError {
            throw convertToNSError(vfsError)
        } catch {
            // 其他错误直接抛出
            throw error
        }
    }
    
    /// 执行可能抛出 VFSError 的异步操作，并将错误转换为 NSError
    public static func executeAsync<T>(_ operation: () async throws -> T) async throws -> T {
        do {
            return try await operation()
        } catch let vfsError as VFSError {
            throw convertToNSError(vfsError)
        } catch {
            // 其他错误直接抛出
            throw error
        }
    }
}