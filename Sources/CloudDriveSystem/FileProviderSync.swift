import CloudDriveContracts
import CloudDriveSupport
import CloudDriveSecurity
//
//  FileProviderSync.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  File Provider 和主应用之间的同步机制
//

import Foundation
import FileProvider

/// File Provider 同步管理器
public class FileProviderSync {
    public typealias StableItemIdentifierResolver = (String) throws -> String

    public static let shared = FileProviderSync()
    
    private let userDefaults = UserDefaults(suiteName: "5M96Q46T25.group.net.aabg.CloudDrive")
    private let notificationCenter = CFNotificationCenterGetDistributedCenter()
    private let registeredDomainsLock = NSLock()
    private var registeredDomains: [String: NSFileProviderDomain] = [:]
    private let stableItemIdentifierResolversLock = NSLock()
    private var stableItemIdentifierResolvers: [String: (token: UUID, resolver: StableItemIdentifierResolver)] = [:]
    
    // 通知名称
    private let fileChangedNotification = "net.aabg.CloudDrive.fileChanged" as CFString
    private let vaultUnlockedNotification = "net.aabg.CloudDrive.vaultUnlocked" as CFString
    
    private init() {
        setupNotificationObservers()
    }
    
    // MARK: - Notification Setup
    
    private func setupNotificationObservers() {
        // 监听文件变化通知
        CFNotificationCenterAddObserver(
            notificationCenter,
            Unmanaged.passUnretained(self).toOpaque(),
            { (center, observer, name, object, userInfo) in
                guard let observer = observer else { return }
                let sync = Unmanaged<FileProviderSync>.fromOpaque(observer).takeUnretainedValue()
                sync.handleFileChanged()
            },
            fileChangedNotification,
            nil,
            .deliverImmediately
        )
        
        // 监听保险库解锁通知
        CFNotificationCenterAddObserver(
            notificationCenter,
            Unmanaged.passUnretained(self).toOpaque(),
            { (center, observer, name, object, userInfo) in
                guard let observer = observer else { return }
                let sync = Unmanaged<FileProviderSync>.fromOpaque(observer).takeUnretainedValue()
                sync.handleVaultUnlocked()
            },
            vaultUnlockedNotification,
            nil,
            .deliverImmediately
        )
        
        NSLog("✅ FileProviderSync: Notification observers setup complete")
        print("FileProviderSync: Notification observers setup complete")
    }
    
    // MARK: - Notification Handlers
    
    private func handleFileChanged() {
        NSLog("📢 FileProviderSync: Received file changed notification")
        print("FileProviderSync: Received file changed notification")
        // 通知主应用刷新界面
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .fileProviderDidChangeFiles, object: nil)
        }
    }
    
    private func handleVaultUnlocked() {
        NSLog("📢 FileProviderSync: Received vault unlocked notification")
        print("FileProviderSync: Received vault unlocked notification")
        DispatchQueue.main.async {
            NotificationCenter.default.post(name: .vaultDidUnlock, object: nil)
        }
    }
    
    // MARK: - Send Notifications
    
    /// 通知文件已变化（从 File Provider Extension 调用）
    /// 父目录必须随完成通知一起刷新：仅 root/workingSet 不会让 Finder 重新读取嵌套目录中的 item 快照。
    public func notifyFileChanged(vaultId: String, fileId: String, parentId: String? = nil, oldParentId: String? = nil) {
        NSLog("📤 FileProviderSync: Notifying file changed - vault: \(vaultId), file: \(fileId)")
        print("FileProviderSync: Notifying file changed - vault: \(vaultId), file: \(fileId)")
        
        // 保存到共享 UserDefaults（兼容旧版读取；可靠追平由 sync_change_log v2 revision anchor 保证）
        userDefaults?.set(fileId, forKey: "lastChangedFile")
        userDefaults?.set(Date().timeIntervalSince1970, forKey: "lastChangeTime")

        // 发布进程内结构化领域事件（副作用消费者可独立订阅，不阻塞主链路）
        DomainEventBus.shared.publish(.itemChanged(vaultId: vaultId, fileId: fileId, parentId: parentId, oldParentId: oldParentId))
        
        // 发送 Darwin 通知（跨进程）
        CFNotificationCenterPostNotification(
            notificationCenter,
            CFNotificationName(fileChangedNotification),
            nil,
            nil,
            true
        )
        
        // 通知 File Provider Manager 刷新
        Task {
            await signalEnumeratorForVault(vaultId: vaultId, parentId: parentId, oldParentId: oldParentId)
        }
    }
    
    /// 通知保险库已解锁（从主应用调用）
    public func notifyVaultUnlocked(vaultId: String) {
        NSLog("📤 FileProviderSync: Notifying vault unlocked - vault: \(vaultId)")
        print("FileProviderSync: Notifying vault unlocked - vault: \(vaultId)")
        
        userDefaults?.set(vaultId, forKey: "unlockedVaultId")
        userDefaults?.set(Date().timeIntervalSince1970, forKey: "unlockTime")
        
        CFNotificationCenterPostNotification(
            notificationCenter,
            CFNotificationName(vaultUnlockedNotification),
            nil,
            nil,
            true
        )
        
        // 通知 File Provider 解除 auth 退避并刷新
        Task {
            await signalAuthResolvedAndRefresh(vaultId: vaultId)
        }
    }

    /// Report actual resolution to the exact File Provider domain. This wakes
    /// system-throttled requests; it never acknowledges a deletion itself.
    public func signalDeletionErrorResolved(vaultId: String, code: String) async -> Bool {
        let error: NSFileProviderError
        switch code {
        case "serverUnreachable": error = NSFileProviderError(.serverUnreachable)
        case "notAuthenticated": error = NSFileProviderError(.notAuthenticated)
        case "cannotSynchronize": error = NSFileProviderError(.cannotSynchronize)
        default: return false
        }
        do {
            let domain: NSFileProviderDomain?
            if let registered = registeredDomain(forVaultId: vaultId) { domain = registered }
            else { domain = try await NSFileProviderManager.domains().first { Self.vaultIdentifier(for: $0) == vaultId } }
            guard let domain, let manager = NSFileProviderManager(for: domain) else { return false }
            try await manager.signalErrorResolved(error)
            Logger.shared.info(.sync, "Finder deletion error resolved: vault=\(vaultId) code=\(code)")
            await EnumeratorSignaler.shared.signalImmediately(for: domain, containerItemIdentifiers: [.workingSet, .rootContainer, .trashContainer])
            return true
        } catch {
            Logger.shared.warning(.sync, "Finder deletion recovery notification deferred: code=\(code) \(error.localizedDescription)")
            return false
        }
    }

    private func signalAuthResolvedAndRefresh(vaultId: String) async {
        if let domain = registeredDomain(forVaultId: vaultId) {
            await EnumeratorSignaler.shared.signalAuthResolved(for: domain)
            await EnumeratorSignaler.shared.signalImmediately(for: domain)
            return
        }
        do {
            let domains = try await NSFileProviderManager.domains()
            for domain in domains where Self.vaultIdentifier(for: domain) == vaultId {
                await EnumeratorSignaler.shared.signalAuthResolved(for: domain)
                await EnumeratorSignaler.shared.signalImmediately(for: domain)
                break
            }
        } catch {
            print("⚠️ FileProviderSync: Failed to signal auth resolved for vault \(vaultId): \(error)")
        }
    }

    /// 远端对账或三库自动自愈发现变化后，通知 File Provider 刷新根目录与 workingSet，
    /// 让访达自动重新枚举并清理过期缓存状态。
    public func notifyVaultReconciled(vaultId: String) {
        DomainEventBus.shared.publish(.itemChanged(vaultId: vaultId, fileId: "ROOT", parentId: "ROOT", oldParentId: nil))
        CFNotificationCenterPostNotification(
            notificationCenter,
            CFNotificationName(fileChangedNotification),
            nil,
            nil,
            true
        )
        Task {
            await signalEnumeratorForVault(vaultId: vaultId)
        }
    }

    /// 跨进程广播忽略规则变更（单一通知出口，由 VaultIgnoreManager 等调用）。
    public func postIgnoreRulesChanged(vaultId: String?, scope: String) {
        DomainEventBus.shared.publish(.ignoreRulesChanged(vaultId: vaultId, scope: scope))
        var userInfo: [String: Any] = [
            IgnoreRuleEvent.scopeKey: scope,
            IgnoreRuleEvent.revisionKey: Date().timeIntervalSince1970
        ]
        if let vaultId {
            userInfo[IgnoreRuleEvent.vaultIdKey] = vaultId
        }
        DistributedNotificationCenter.default().postNotificationName(
            NSNotification.Name(IgnoreRuleEvent.distributedNotificationName),
            object: nil,
            userInfo: userInfo,
            deliverImmediately: true
        )
    }
    
    // MARK: - File Provider Manager Integration

    /// An extension already owns its domain and is entitled to construct its manager.
    /// Keep that identity in this process instead of rediscovering it through
    /// NSFileProviderManager.domains(), which can reject provider enumeration inside appex.
    public func register(domain: NSFileProviderDomain) {
        let vaultId = Self.vaultIdentifier(for: domain)
        registeredDomainsLock.lock()
        registeredDomains[vaultId] = domain
        registeredDomainsLock.unlock()
    }

    func registeredDomain(forVaultId vaultId: String) -> NSFileProviderDomain? {
        registeredDomainsLock.lock()
        defer { registeredDomainsLock.unlock() }
        return registeredDomains[vaultId]
    }

    private static func vaultIdentifier(for domain: NSFileProviderDomain) -> String {
        let raw = domain.identifier.rawValue
        return raw.hasPrefix("vault-") ? String(raw.dropFirst(6)) : raw
    }

    /// 注册 vault 私有的内部键→稳定外部标识解析器。token 防止旧 VFS 销毁时
    /// 误清理同 vault 的新注册；解析器由 VFS 以弱引用闭包提供，避免持有环。
    @discardableResult
    public func registerStableItemIdentifierResolver(forVaultId vaultId: String,
                                                      resolver: @escaping StableItemIdentifierResolver) -> UUID {
        let token = UUID()
        stableItemIdentifierResolversLock.lock()
        stableItemIdentifierResolvers[vaultId] = (token, resolver)
        stableItemIdentifierResolversLock.unlock()
        return token
    }

    public func unregisterStableItemIdentifierResolver(forVaultId vaultId: String, token: UUID) {
        stableItemIdentifierResolversLock.lock()
        if stableItemIdentifierResolvers[vaultId]?.token == token {
            stableItemIdentifierResolvers.removeValue(forKey: vaultId)
        }
        stableItemIdentifierResolversLock.unlock()
    }

    private func stableItemIdentifierResolver(forVaultId vaultId: String) -> StableItemIdentifierResolver? {
        stableItemIdentifierResolversLock.lock()
        defer { stableItemIdentifierResolversLock.unlock() }
        return stableItemIdentifierResolvers[vaultId]?.resolver
    }
    
    /// Never guess a mount from display name, filesystem scan, or relative path.
    public func currentStableIdentifier(vaultId: String, internalId: String) -> String? {
        guard let resolver = stableItemIdentifierResolver(forVaultId: vaultId),
              let stable = try? resolver(internalId), !stable.isEmpty else { return nil }
        return stable
    }

    private func exactDomain(for vaultId: String) async -> NSFileProviderDomain? {
        if let domain = registeredDomain(forVaultId: vaultId) { return domain }
        return (try? await NSFileProviderManager.domains())?.first { Self.vaultIdentifier(for: $0) == vaultId }
    }

    public func resolveNativeTransferURLs(vaultId: String, internalId: String,
                                          stableId: String) async -> (file: URL, root: URL)? {
        guard currentStableIdentifier(vaultId: vaultId, internalId: internalId) == stableId,
              let domain = await exactDomain(for: vaultId),
              let manager = NSFileProviderManager(for: domain) else { return nil }
        do {
            let root = try await manager.getUserVisibleURL(for: .rootContainer)
            let file = try await manager.getUserVisibleURL(for: NSFileProviderItemIdentifier(stableId))
            guard currentStableIdentifier(vaultId: vaultId, internalId: internalId) == stableId else { return nil }
            return (file, root)
        } catch { return nil }
    }

    /// Presentation-only refresh for each actual ancestor and its container.
    /// No sync change log, no data mutation and no raw internal IDs sent to Finder.
    public func signalTransferPresentation(vaultId: String, ancestorIds: [String]) async {
        guard let domain = await exactDomain(for: vaultId) else { return }
        var containers: Set<NSFileProviderItemIdentifier> = [.rootContainer, .workingSet]
        for id in ancestorIds {
            if let stable = currentStableIdentifier(vaultId: vaultId, internalId: id) {
                containers.insert(NSFileProviderItemIdentifier(stable))
            }
        }
        await EnumeratorSignaler.shared.signal(for: domain, containerItemIdentifiers: Array(containers))
    }

    /// 通知 File Provider 刷新指定保险库
    private func signalEnumeratorForVault(vaultId: String) async {
        await signalEnumeratorForVault(vaultId: vaultId, containerItemIdentifiers: [.rootContainer, .workingSet])
    }

    /// 文件状态变化除全局 working set 外，还必须刷新其当前及旧父容器。
    private func signalEnumeratorForVault(vaultId: String, parentId: String?, oldParentId: String?) async {
        let containers = enumeratorContainers(forVaultId: vaultId, parentId: parentId, oldParentId: oldParentId)
        await signalEnumeratorForVault(vaultId: vaultId, containerItemIdentifiers: containers)
    }

    /// 只使用目标 vault 的持久稳定映射。未注册或映射失败时仅刷新全局容器，
    /// 绝不能把非根内部键原样交给 File Provider。
    func enumeratorContainers(forVaultId vaultId: String, parentId: String?, oldParentId: String?) -> [NSFileProviderItemIdentifier] {
        guard let resolver = stableItemIdentifierResolver(forVaultId: vaultId) else {
            return [.rootContainer, .workingSet]
        }
        return Self.enumeratorContainers(parentId: parentId, oldParentId: oldParentId, stableItemIdentifier: resolver)
    }

    /// 兼容既有以稳定外部 ID 为输入的测试/调用；生产通知不得用此入口处理内部键。
    static func enumeratorContainers(parentId: String?, oldParentId: String?) -> [NSFileProviderItemIdentifier] {
        enumeratorContainers(parentId: parentId, oldParentId: oldParentId, stableItemIdentifier: { $0 })
    }

    /// 将持久层 parentId 经稳定映射转换为 File Provider 容器；ROOT、/ 与空串均表示根目录。
    /// 返回顺序固定，便于调用方与回归测试核对；Set 负责 move 同目录等场景去重。
    static func enumeratorContainers(parentId: String?, oldParentId: String?,
                                     stableItemIdentifier resolver: StableItemIdentifierResolver) -> [NSFileProviderItemIdentifier] {
        var nestedContainers: Set<NSFileProviderItemIdentifier> = []
        for parentId in [parentId, oldParentId] {
            guard let parentId, !parentId.isEmpty, parentId != "ROOT", parentId != "/" else { continue }
            do {
                let stableId = try resolver(parentId)
                guard !stableId.isEmpty else { return [.rootContainer, .workingSet] }
                nestedContainers.insert(NSFileProviderItemIdentifier(stableId))
            } catch {
                // move 通知必须同时覆盖新旧父容器。任一映射失败时只保留全局
                // 刷新，不能只发布已成功解析的一侧而漏掉另一侧。
                return [.rootContainer, .workingSet]
            }
        }
        let additional = nestedContainers.sorted { $0.rawValue < $1.rawValue }
        return [.rootContainer, .workingSet] + additional
    }

    private func signalEnumeratorForVault(vaultId: String, containerItemIdentifiers: [NSFileProviderItemIdentifier]) async {
        if let domain = registeredDomain(forVaultId: vaultId) {
            await EnumeratorSignaler.shared.signal(for: domain, containerItemIdentifiers: containerItemIdentifiers)
            return
        }
        do {
            // The app has no extension-owned domain instance, so retain domain discovery as its fallback.
            let domains = try await NSFileProviderManager.domains()
            for domain in domains {
                let domainVaultId = Self.vaultIdentifier(for: domain)
                if domainVaultId == vaultId {
                    await EnumeratorSignaler.shared.signal(for: domain, containerItemIdentifiers: containerItemIdentifiers)
                    print("✅ FileProviderSync: Notified File Provider enumerator for vault: \(vaultId), containers: \(containerItemIdentifiers.map(\.rawValue))")
                    break
                }
            }
        } catch {
            print("⚠️ FileProviderSync: Failed to signal File Provider enumerator: \(error)")
        }
    }
    
    /// 获取最后变化的文件信息
    public func getLastChangedFile() -> (fileId: String, timestamp: TimeInterval)? {
        guard let fileId = userDefaults?.string(forKey: "lastChangedFile"),
              let timestamp = userDefaults?.double(forKey: "lastChangeTime") else {
            return nil
        }
        return (fileId, timestamp)
    }
}

// MARK: - Notification Names

public extension Notification.Name {
    /// File Provider 文件变化通知
    static let fileProviderDidChangeFiles = Notification.Name("fileProviderDidChangeFiles")
    
    /// 保险库解锁通知
    static let vaultDidUnlock = Notification.Name("vaultDidUnlock")
}
