import CloudDriveContracts
import CloudDriveSupport
import CloudDriveSecurity
//
//  FileProviderDomainService.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  NSFileProviderManager 域管理服务 (负责 Domain 注册、注销、凭据封装及信号通知)
//

import Foundation
import FileProvider

public final class FileProviderDomainService: @unchecked Sendable {
    public static let shared = FileProviderDomainService()

    private init() {}

    public func makeDomainIdentifier(for vaultId: String) -> NSFileProviderDomainIdentifier {
        return NSFileProviderDomainIdentifier(rawValue: "vault-\(vaultId)")
    }

    public func makeDomain(for vault: VaultInfo) -> NSFileProviderDomain {
        let domainIdentifier = makeDomainIdentifier(for: vault.id)
        return NSFileProviderDomain(identifier: domainIdentifier, displayName: vault.name)
    }

    public func getManager(for vault: VaultInfo) -> NSFileProviderManager? {
        let domain = makeDomain(for: vault)
        return NSFileProviderManager(for: domain)
    }

    /// 组装域 userInfo 载荷（纯函数，零系统副作用，供 DEF-084 T-8 运行时断言直接调用）。
    ///
    /// DEF-084 / AD-307 方案 C：凭据主通道=组容器加密 db（CredentialsDB / RegistryDB / baidupan.db，
    /// appex 每次 DomainConfiguration.resolve 已在读），userInfo 仅携带非秘密配置
    /// （脱敏 vaultConfig + bookmarkData）。userInfo 由系统 fileproviderd 明文持久化，
    /// 置入秘密即违反 AGENTS.md 红线（ded7b34「持久层统一加密 db，禁止明文 plist/JSON 通道存机密」）。
    /// 已知代价（AD-307 声明式接受）：CredentialsDB/RegistryDB/baidupan.db/Keychain 救生圈
    /// 四副本同损的灾难恢复场景（S3）失去 userInfo 第五回种副本，用户需在 app 重输凭据一次
    /// （可恢复，非数据丢失）。
    public static func makeDomainUserInfoPayload(vault: VaultInfo) -> [AnyHashable: Any] {
        var userInfo = [AnyHashable: Any]()
        // vaultConfig 编码前脱敏（对齐 VaultRegistry.saveVaultConfig 的 withoutSecrets 标准动作；
        // VaultInfo.encode(to:) 已内置 storageConfig?.withoutSecrets，此处显式再脱敏=纵深防御幂等）
        var sanitizedVault = vault
        sanitizedVault.storageConfig = vault.storageConfig?.withoutSecrets
        if let data = try? JSONEncoder().encode(sanitizedVault), let jsonStr = String(data: data, encoding: .utf8) {
            userInfo["vaultConfig"] = jsonStr
        }
        if let bookmark = vault.bookmarkData {
            userInfo["bookmarkData"] = bookmark.base64EncodedString()
        }
        return userInfo
    }

    /// 注册 File Provider Domain。共享配置不包含凭据（DEF-084：秘密一律走组容器加密 db）。
    public func registerDomain(
        for vault: VaultInfo,
        storagePassword: String? = nil,
        vaultPassword: String? = nil
    ) async throws {
        guard vault.isStorageEnabled else { throw StorageError.notSupported("Only WebDAV is enabled") }
        let domainIdentifier = makeDomainIdentifier(for: vault.id)
        let domain = NSFileProviderDomain(identifier: domainIdentifier, displayName: vault.name)

        let userInfo = Self.makeDomainUserInfoPayload(vault: vault)

        // 安全副本读取：仅用于下方加密 db 回写（唯一秘密持久化通道），不再置入 userInfo
        let sp = storagePassword ?? CredentialStore.shared.getStoragePassword(for: vault.id)
        let vp = vaultPassword ?? CredentialStore.shared.getVaultPassword(for: vault.id)

        #if os(macOS)
        if #available(macOS 15.0, *) {
            domain.userInfo = userInfo
        }
        #endif

        if let sp = sp {
            guard CredentialStore.shared.saveStoragePassword(sp, for: vault.id) else { throw StorageError.fileSystemError("Cannot persist storage credential") }
        }
        if let vp = vp {
            guard CredentialStore.shared.saveVaultPassword(vp, for: vault.id) else { throw StorageError.fileSystemError("Cannot persist vault credential") }
        }

        // B5-F24（裁定：有意顺序，注释钉死，禁止反序）：registry 必须先于 add ——
        // appex 冷启动 init(domain:) → DomainConfiguration.resolve 首读 VaultRegistry，
        // registry 未落地即 add 会让系统拉起的扩展读不到配置。反序才是一次性缺陷。
        VaultRegistry.shared.saveVaultConfig(vault)
        VaultRegistry.shared.saveActiveVaultConfig(vault)
        guard let persisted = VaultRegistry.shared.loadVaultConfig(for: vault.id), persisted.id == vault.id, persisted.storagePath == vault.storagePath, persisted.storageType == vault.storageType else { throw StorageError.fileSystemError("Cannot confirm shared vault configuration") }
        Logger.shared.info(.system, "FileProviderDomainService: Registering domain \(domainIdentifier.rawValue)")

        do {
            try await NSFileProviderManager.add(domain)
            Logger.shared.info(.system, "FileProviderDomainService: Domain registered successfully")
        } catch let error as NSError where error.code == 516 {
            guard let existing = try await NSFileProviderManager.domains().first(where: { $0.identifier == domainIdentifier }) else { throw error }
            Logger.shared.info(.system, "FileProviderDomainService: Existing domain retained; refreshed configuration")
            await EnumeratorSignaler.shared.signalImmediately(for: existing)
        } catch {
            Logger.shared.error(.system, "FileProviderDomainService: Failed to register domain: \(error)")
            throw error
        }
    }

    /// 移除已注销的 Domain（优先匹配系统实际已注册对象，确保卸载真实生效）
    public func unregisterDomain(for vault: VaultInfo) async throws {
        FileProgressPublisher.shared.cancelTransfers(for: vault.id)
        let targetIdentifier = "vault-\(vault.id)"
        let registeredDomains = (try? await NSFileProviderManager.domains()) ?? []
        let matched = registeredDomains.filter { $0.identifier.rawValue == targetIdentifier }
        if !matched.isEmpty {
            for existing in matched {
                try await NSFileProviderManager.remove(existing)
                Logger.shared.info(.system, "FileProviderDomainService: Domain removed (matched): \(existing.identifier.rawValue)")
            }
            return
        }
        let domain = makeDomain(for: vault)
        do {
            try await NSFileProviderManager.remove(domain)
            Logger.shared.info(.system, "FileProviderDomainService: Domain removed (constructed): \(domain.identifier.rawValue)")
        } catch let error as NSError where error.code == NSFileProviderError.providerNotFound.rawValue || error.code == 4 || error.code == -2001 {
            Logger.shared.info(.system, "FileProviderDomainService: Domain already absent: \(domain.identifier.rawValue)")
        }
    }

    /// 触发刷新信号
    public func signalRefresh(for vault: VaultInfo, immediate: Bool = false) async {
        let domain = makeDomain(for: vault)
        if immediate {
            await EnumeratorSignaler.shared.signalImmediately(for: domain)
        } else {
            await EnumeratorSignaler.shared.signal(for: domain)
        }
    }
}
