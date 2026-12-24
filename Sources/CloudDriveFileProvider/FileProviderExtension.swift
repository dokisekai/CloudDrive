//
//  FileProviderExtension.swift
//  CloudDriveFileProvider
//
//  File Provider Extension Core Implementation
//

import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore
import CloudDriveSupport
// DEF-246：通知消费三分支移除后，本文件不再直接使用 CloudDriveSecurity（CredentialStore）
// 与 CloudDriveStorage（BaiduPanTokenStore）符号——两条死 import 随块删除（DEF-084 同型先例）。


// Conforms to NSObject and protocol rather than subclassing
class FileProviderExtension: NSObject, NSFileProviderReplicatedExtension, NSFileProviderPartialContentFetching, NSFileProviderCustomAction, NSFileProviderServicing {
    
    // Evaluated before VFS/SyncManager or any domain persistence is initialized.
    private let startupMaintenanceAdmission: Void = UpgradeMaintenanceGate.exitIfActive()
    let quickSyncSources = QuickSyncSourceStore()
    var vfs = VirtualFileSystem()
    var cacheManager: CacheManager { vfs.cacheManager }
    var webdavPasswordFromUserInfo: String?
    var vaultPasswordFromUserInfo: String?
    var bookmarkDataFromUserInfo: Data?

    /// 保护凭据字段写入的互斥锁。
    /// FileProvider 的 item(for:)/enumerate 回调会在多个后台线程并发触发
    /// ensureVaultUnlocked()，并发写 Optional<String> 字段会导致重复释放
    /// （EXC_BAD_ACCESS in _swift_release_dealloc）。
    private let credentialsLock = NSLock()

    private func applyResolvedCredentials(vault: VaultInfo, from resolved: ResolvedDomainConfig) {
        credentialsLock.lock()
        self.vaultInfo = vault
        self.webdavPasswordFromUserInfo = resolved.webdavPassword
        self.vaultPasswordFromUserInfo = resolved.vaultPassword
        self.bookmarkDataFromUserInfo = resolved.bookmarkData
        credentialsLock.unlock()
    }

    // DEF-246：原 userInfo 凭据双 setter 随通知消费分支移除成为零调用点死代码，一并删除
    // （凭据字段写入面收敛为 applyResolvedCredentials 唯一入口，resolve→加密 db 正道）。

    let sync = FileProviderSync.shared
    var syncManager: SyncManager { vfs.syncManager }
    let operationManager = FileOperationManager.shared
    
    // This scheduler belongs to the domain extension, not a single short-lived
    // NSFileProviderEnumerator. App root/working-set signals also resume it
    // after an extension restart. Only at most eight recently accessed folders
    // are eligible for ten minutes; no recursive walk or Finder callback wait.
    private let recentPresentationLock = NSLock()
    private var recentPresentationTask: Task<Void, Never>?
    private var recentPresentationToken: UUID?
    private var recentPresentationMarks: [String: Date] = [:]
    private var recentPresentationInvalidated = false

    func rememberRecentPresentationDirectory(_ identifier: NSFileProviderItemIdentifier) {
        guard identifier != .workingSet, identifier != .trashContainer else { return }
        let now = Date()
        let shouldRemember = recentPresentationLock.withLock {
            guard !recentPresentationInvalidated else { return false }
            if let last = recentPresentationMarks[identifier.rawValue] {
                let age = now.timeIntervalSince(last)
                if age >= 0 && age < 20 { return false }
            }
            recentPresentationMarks[identifier.rawValue] = now
            if recentPresentationMarks.count > 64,
               let oldest = recentPresentationMarks.min(by: { $0.value < $1.value })?.key {
                recentPresentationMarks.removeValue(forKey: oldest)
            }
            return true
        }
        guard shouldRemember else { return }
        Task { [weak self] in
            guard let self, let vaultId = self.vfs.vaultId, vaultId == self.currentVaultIdentifier,
                  !self.vfs.usesBaiduDirectoryListing else { return }
            do {
                try FileProviderStateStore(vaultId: vaultId).rememberRecentPresentationDirectory(identifier.rawValue)
                self.resumeRecentPresentationRefresh()
            } catch { logWarning(.fileOps, "Recent directory hint not persisted: \(error.localizedDescription)") }
        }
    }

    func resumeRecentPresentationRefresh() {
        recentPresentationLock.withLock {
            guard !recentPresentationInvalidated, recentPresentationTask == nil,
                  let vaultId = vfs.vaultId, vaultId == currentVaultIdentifier,
                  !vfs.usesBaiduDirectoryListing else { return }
            let token = UUID()
            recentPresentationToken = token
            let scopedVFS = vfs
            let domain = self.domain
            recentPresentationTask = Task { [weak self, scopedVFS] in
                defer {
                    self?.recentPresentationLock.withLock {
                        if self?.recentPresentationToken == token {
                            self?.recentPresentationTask = nil
                            self?.recentPresentationToken = nil
                        }
                    }
                }
                while !Task.isCancelled {
                    do { try await Task.sleep(nanoseconds: 30_000_000_000) }
                    catch { return }
                    guard self?.vfs === scopedVFS, scopedVFS.vaultId == vaultId else { return }
                    let ids: [String]
                    do { ids = try FileProviderStateStore(vaultId: vaultId).recentPresentationDirectoryIDs() }
                    catch { logWarning(.fileOps, "Recent directory hints unavailable: \(error.localizedDescription)"); return }
                    guard !ids.isEmpty else { return }
                    // Sequential within the bounded hot set; existing VFS
                    // singleflight and global per-vault cap still apply.
                    for raw in ids {
                        guard !Task.isCancelled, self?.vfs === scopedVFS, scopedVFS.vaultId == vaultId else { return }
                        let container = NSFileProviderItemIdentifier(rawValue: raw)
                        do {
                            let directory = container == .rootContainer ? "ROOT" : try scopedVFS.resolveItemIdentifier(raw)
                            if directory != "ROOT" {
                                guard try scopedVFS.getItem(id: directory)?.isDirectory == true else { continue }
                            }
                            if try await scopedVFS.refreshDirectoryPresentationInBackground(directoryId: directory) {
                                logInfo(.fileOps, "Recent directory refresh completed: \(raw)")
                                guard !Task.isCancelled, self?.vfs === scopedVFS, scopedVFS.vaultId == vaultId else { return }
                                // Do not renew access hints on a polling signal.
                                await EnumeratorSignaler.shared.signal(for: domain, containerItemIdentifiers: [container, .workingSet])
                            }
                        } catch is CancellationError { return }
                        catch { logWarning(.fileOps, "Recent directory refresh deferred: \(error.localizedDescription)") }
                    }
                }
            }
        }
    }

    func signalEnumeratorDebounced(for identifier: NSFileProviderItemIdentifier, renewRecentHint: Bool = true) {
        if renewRecentHint, identifier != .rootContainer && identifier != .workingSet && identifier != .trashContainer {
            rememberRecentPresentationDirectory(identifier)
        }
        Task {
            await EnumeratorSignaler.shared.signal(domain: self.domain, for: identifier)
        }
    }

    static func postCommitEnumeratorContainers(
        parentId: String,
        parentIdentifier resolver: (String) throws -> NSFileProviderItemIdentifier
    ) -> [NSFileProviderItemIdentifier] {
        do {
            return [try resolver(parentId)]
        } catch {
            return [.rootContainer, .workingSet]
        }
    }

    /// 已提交业务后的通知不允许反向失败；映射不可用时仅做全局刷新，绝不发布内部 raw ID。
    func signalEnumeratorAfterCommittedChange(parentId: String) {
        let parents = [parentId] + syncManager.transferAncestorIDs(fileId: parentId)
        for parent in Set(parents) {
            let containers = Self.postCommitEnumeratorContainers(parentId: parent) {
                try fileProviderParentIdentifier(for: $0)
            }
            for container in containers { signalEnumeratorDebounced(for: container) }
        }
        signalEnumeratorDebounced(for: .rootContainer)
    }
    // The lock covers only durable admission and worker bookkeeping, not the
    // expensive directory walk or native File Provider request.
    let retentionDeliveryLock = NSLock()
    var retentionDeliveryTask: Task<Void, Never>?
    var retentionDeliveryInvalidated = false
    var retentionRecoveryChecked = false

    let domain: NSFileProviderDomain
    var vaultInfo: VaultInfo?
    var unlockTask: Task<Void, Error>?
    
    public var currentVaultIdentifier: String {
        if let id = vaultInfo?.id, !id.isEmpty { return id }
        let raw = domain.identifier.rawValue
        return raw.hasPrefix("vault-") ? String(raw.dropFirst(6)) : raw
    }
    
    /// A File Provider domain must use its own mounted VFS before any
    /// experimental gate or compatibility fallback can select a mutation.
    func verifiedNamespaceAdmissionVaultId() throws -> String {
        guard !UpgradeMaintenanceGate.isActive else { throw NSFileProviderError(.serverUnreachable) }
        let id = currentVaultIdentifier
        guard !id.isEmpty, vfs.vaultId == id,
              vfs.activeProvider?.vaultId == id else {
            throw VFSError.vaultLocked
        }
        return id
    }

    /// Ensures vault is fully unlocked or configured before proceeding with operations
    /// Ensures vault is fully unlocked or configured before proceeding with operations
    func ensureVaultUnlocked() async throws {
        guard !UpgradeMaintenanceGate.isActive else { throw NSFileProviderError(.serverUnreachable) }
        defer { resumeRetentionDelivery() }
        // 1. If vault is configured and already in ready/unlocked state, fast return
        if let vault = vaultInfo {
            if vault.isEncrypted {
                if vfs.isEncrypted {
                    return
                }
            } else if vfs.isDirectMapping || vfs.activeProvider != nil {
                return
            }
        }
        
        // 2. If an unlock task is in progress, await it
        if let task = unlockTask {
            do {
                try await task.value
                if vaultInfo?.isEncrypted == true && !vfs.isEncrypted {
                    self.unlockTask = nil
                    throw VFSError.vaultLocked
                }
                return
            } catch {
                self.unlockTask = nil
                throw error
            }
        }
        
        // 3. Resolve domain configuration fresh
        // 锁定状态检查已删除：系统无锁定态，域的存在即挂载语义；
        // 卸载通过移除域实现（系统终止扩展），不存在「域在但锁定」状态。
        let resolved = DomainConfiguration.resolve(domain: self.domain)
        guard let vault = resolved.vault else {
            throw VFSError.vaultNotFound("Vault configuration not found")
        }
        applyResolvedCredentials(vault: vault, from: resolved)
        
        if vault.isEncrypted {
            guard let pwd = resolved.vaultPassword, !pwd.isEmpty else {
                throw VFSError.vaultLocked
            }
        }
        
        self.configureAndLoadVault(vault)
        if let task = self.unlockTask {
            do {
                try await task.value
            } catch {
                self.unlockTask = nil
                throw error
            }
        }
    }
    
    required init(domain: NSFileProviderDomain) {
        NSLog("🔧 FileProvider: Initializing extension for domain: \(domain.identifier.rawValue)")
        AuditEventStore.shared.installAsDefaultSink()
        logInfo(.system, "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        logInfo(.system, "FileProvider Extension initializing")
        logInfo(.system, "Domain: \(domain.identifier.rawValue)")
        logInfo(.system, "━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
        self.domain = domain
        super.init()
        sync.register(domain: domain)
        
        let resolved = DomainConfiguration.resolve(domain: domain)
        if let vault = resolved.vault {
            applyResolvedCredentials(vault: vault, from: resolved)
            configureAndLoadVault(vault)
        } else {
            logError(.system, "❌ Failed to get vault config (Domain: \(domain.identifier.rawValue))")
        }
        
        setupNotificationObservers()
        if (try? stateStore.shouldSignalPresentationUpdate(build: presentationEpoch)) == true {
            signalEnumeratorDebounced(for: .rootContainer)
            signalEnumeratorDebounced(for: .workingSet)
            if recoverableTrashConfigured {
                Task { [weak self] in
                    guard let self else { return }
                    do {
                        try await self.ensureVaultUnlocked()
                        try await self.refreshRecoveredTrashPresentation()
                    } catch { logWarning(.fileOps, "Trash presentation migration deferred: \(error.localizedDescription)") }
                }
            }
        }

        logSuccess(.system, "✅ Extension initialized successfully")
    }
    
    private var cacheObserver: NSObjectProtocol?
    private var vaultUnlockedObserver: NSObjectProtocol?
    private var ignoreRulesObserver: NSObjectProtocol?
    var stateStore: FileProviderStateStore { FileProviderStateStore(vaultId: vaultInfo?.id ?? domain.identifier.rawValue) }
    // A failed native deletion must be reconciled with Finder's optimistic
    // local removal. Refresh WebDAV's presentation anchor once for this fix,
    // without changing remote data, stable identities or content revisions.
    // The asynchronous vault unlock may not have completed during init.
    // The epoch is scoped by authenticated configuration rather than VFS readiness.
    var productionQualifiedEncryptedAdmission: Bool {
        vaultInfo?.isQualifiedEncryptedStorage == true
            && vfs.isEncrypted && vfs.vaultId == currentVaultIdentifier
            && syncManager.vaultId == currentVaultIdentifier
            && syncManager.getStorageClient()?.supportsProductionVaultTrash == true
    }

    var recoverableTrashConfigured: Bool {
        vaultInfo?.isQualifiedEncryptedStorage == true
            && VaultTrashFeature.isEnabled(forVaultId: currentVaultIdentifier, qualifiedEncryptedStorage: true)
    }
    var presentationEpoch: Int { recoverableTrashConfigured ? 32 : (vaultInfo?.storageType == .webdav && vaultInfo?.isEncrypted == true ? 28 : 27) }

    /// Refresh only verified Trash projections; the working set deliberately
    /// does not include descendants of trashed folders. Existing materialized
    /// directories must have their own native enumeration invalidated so
    /// macOS removes stale read-only/locked bits after a presentation upgrade.
    func refreshRecoveredTrashPresentation() async throws {
        guard usesRecoverableTrash else { return }
        try stateStore.requestPolicyRefresh(container: NSFileProviderItemIdentifier.trashContainer.rawValue)
        signalEnumeratorDebounced(for: .trashContainer, renewRecentHint: false)
        for item in try await vfs.systemTrashItems() where item.isDirectory {
            try refreshNativeTrashSubtreePresentation(item, inTrash: true)
        }
    }

    /// A directory's writable/delete presentation changes when its ancestor
    /// enters or exits Trash even though descendant ciphertext and stable IDs
    /// do not change. The working set alone omits trash descendants. Invalidate
    /// exact directory containers on both transitions; no content is fetched.
    func refreshNativeTrashSubtreePresentation(_ root: VirtualFileItem, inTrash: Bool) throws {
        guard usesRecoverableTrash, root.isDirectory,
              (try vfs.systemTrashPresentation(for: root) != nil) == inTrash else { return }
        var containers: Set<NSFileProviderItemIdentifier> = [try fileProviderIdentifier(for: root.id)]
        for directory in try syncManager.directoryDescendantsPersistent(forDirectoryId: root.id)
            where directory.isDirectory && directory.syncStatus != .pendingDelete {
            if let nested = try vfs.getItem(id: directory.fileId),
               (try vfs.systemTrashPresentation(for: nested) != nil) == inTrash {
                containers.insert(try fileProviderIdentifier(for: nested.id))
            }
        }
        for identifier in containers {
            try stateStore.requestPolicyRefresh(container: identifier.rawValue)
            signalEnumeratorDebounced(for: identifier, renewRecentHint: false)
        }
    }

    private func setupNotificationObservers() {
        let center = DistributedNotificationCenter.default()
        cacheObserver = center.addObserver(forName: NSNotification.Name("net.aabg.CloudDrive.cacheChanged"), object: nil, queue: nil) { [weak self] note in
            self?.handleCacheChange(note)
        }
        vaultUnlockedObserver = center.addObserver(forName: NSNotification.Name("net.aabg.CloudDrive.vaultUnlocked"), object: nil, queue: nil) { [weak self] note in
            self?.handleVaultUnlocked(note)
        }
        // REQ001-D.6.1.1（AD-55 R-4① 跨进程层）：规则变更分布式观察。
        // app 侧 3 保存点收口发射 → appex 收到后回灌引擎 + 转发 SyncService 钩子。
        ignoreRulesObserver = center.addObserver(
            forName: NSNotification.Name(IgnoreRuleEvent.distributedNotificationName),
            object: nil,
            queue: nil
        ) { [weak self] note in
            self?.handleIgnoreRulesChanged(note)
        }
    }

    func handleVaultUnlockedSignal() {
        let sharedDefaults = UserDefaults(suiteName: "5M96Q46T25.group.net.aabg.CloudDrive")
        let unlockedId = RegistryDB.shared.getString("unlockedVaultId")
            ?? sharedDefaults?.string(forKey: "unlockedVaultId")
        if let unlockedId, !unlockedId.isEmpty, unlockedId != currentVaultIdentifier {
            return
        }
        RegistryDB.shared.delete("lockedVaultId")
        sharedDefaults?.removeObject(forKey: "lockedVaultId")
        logInfo(.system, "🔓 FileProviderExtension: Received vaultUnlocked signal for vault: \(currentVaultIdentifier)")
        
        let alreadyReady: Bool
        if let vault = vaultInfo {
            alreadyReady = vault.isEncrypted ? vfs.isEncrypted : (vfs.isDirectMapping || vfs.activeProvider != nil)
        } else {
            alreadyReady = false
        }
        if alreadyReady {
            // 不要替换已就绪的 VFS 实例，避免打断并发操作并引发瞬态 vaultLocked。
            Task { [weak self] in
                guard let self else { return }
                _ = self.syncManager.autoHealConsistencyIfNeeded()
                await EnumeratorSignaler.shared.signalAuthResolved(for: self.domain)
                await EnumeratorSignaler.shared.signalImmediately(for: self.domain)
            }
            return
        }
        if unlockTask != nil {
            // 已有解锁任务进行中，避免重复建 VFS 覆盖；其完成后会自行 signalAuthResolved + signalImmediately。
            return
        }
        let resolved = DomainConfiguration.resolve(domain: self.domain)
        if let vault = resolved.vault {
            applyResolvedCredentials(vault: vault, from: resolved)
            self.configureAndLoadVault(vault)
        }
        self.signalEnumeratorDebounced(for: .rootContainer)
        self.signalEnumeratorDebounced(for: .workingSet)
    }

    /// DEF-246（AD-307 ④ 同罪裁定）：通知通道消费侧净身=vaultId 过滤+解锁信号收尾。
    /// 原 baiduToken/vaultPassword/storagePassword(含 webdavPassword 回退) 三明文消费分支整体移除——
    /// ① 明文接收=红线违反（DistributedNotificationCenter 无访问控制，同用户任意进程可嗅探）；
    /// ② 分支内三族凭据保存调用会把通知明文回种加密 db，只修域通道（DEF-084）不修本通道
    ///    =秘密经通知重新注入，修复无效化（两 DEF 同批闭环依据）；
    /// ③ B5-F23 通知侧 needsReauth 恒 false 硬编码两点随 baiduToken 分支移除消解。
    /// 解锁后凭据由 DomainConfiguration.resolve → 组容器加密 db（CredentialsDB）读取获得。
    func handleVaultUnlocked(_ note: Notification) {
        if let noteVaultId = note.userInfo?["vaultId"] as? String, noteVaultId != currentVaultIdentifier {
            return
        }
        handleVaultUnlockedSignal()
    }

    /// REQ001-D.6.1.1（AD-55 方案 A）：规则变更分布式通知处理（跨进程回灌 + 免回声）。
    ///
    /// scope=vault：按 currentVaultIdentifier 过滤 → reloadRulesFromDatabase（非发射回灌）
    ///   → notifyIgnoreRulesChanged（SyncService 钩子，D.6.1.2 接线点）。
    /// scope=global：重读共享 settings.json（DEF-161 方案 B：loadGlobalRulesFromSettings(emitting: false)
    ///   非发射变体断裂第 1 次触发，下方显式 notifyIgnoreRulesChanged(vaultId: nil) 为唯一触发点，T-12 计数==1）。
    func handleIgnoreRulesChanged(_ note: Notification) {
        // REQ001-D.6.1.2（AD-86 R-1① + D-3）：重评估闭包注入（幂等接线，见 helper 注释）。
        wireIgnoreRuleReevaluationIfNeeded()
        let scope = note.userInfo?[IgnoreRuleEvent.scopeKey] as? String
        if scope == IgnoreRuleEvent.scopeVault {
            // 仅处理本域的库级事件（多 vault 隔离）
            if let noteVaultId = note.userInfo?[IgnoreRuleEvent.vaultIdKey] as? String,
               noteVaultId != currentVaultIdentifier {
                return
            }
            VaultIgnoreManager.shared.reloadRulesFromDatabase(vaultId: currentVaultIdentifier)
            syncManager.notifyIgnoreRulesChanged(vaultId: currentVaultIdentifier)
            Logger.shared.info(.system, "📌 [FileProviderExtension] Ignore rules reloaded for vault \(currentVaultIdentifier)")
        } else {
            // global scope：重读共享 settings.json（DEF-161 方案 B 非发射变体，显式 notify=唯一触发点）
            IgnoreRuleEngine.shared.loadGlobalRulesFromSettings(emitting: false)
            syncManager.notifyIgnoreRulesChanged(vaultId: nil)
            Logger.shared.info(.system, "📌 [FileProviderExtension] Global ignore rules reloaded")
        }
    }

    /// REQ001-D.6.1.2（AD-86 R-1① + D-3）：重评估闭包注入（幂等接线）。
    /// Sync L2 不可 import VFS L3（层级硬约束），matcher/handler 由本层（L4）注入。
    /// 接线目标=syncManager 解析实例（VirtualFileSystem.swift:31=SyncManager.forVault 注册表稳定实例，
    /// 接线不随 vfs 重建丢失）；幂等——matcher 已接线时跳过（事件风暴下不重复赋值）。
    private func wireIgnoreRuleReevaluationIfNeeded() {
        let manager = syncManager
        guard manager.ignoreRuleMatcher == nil else { return }
        manager.ignoreRuleMatcher = { path, name, isDirectory, vaultId in
            IgnoreRuleEngine.shared.shouldIgnore(path: path, name: name, isDirectory: isDirectory, vaultId: vaultId)
        }
        manager.ignoreRulesChangedHandler = { [weak manager] scope in
            manager?.scheduleIgnoreRuleReevaluation(scope: scope)
        }
    }

    func handleCacheChange(_ note: Notification) {
        guard note.userInfo?["vaultId"] as? String == vaultInfo?.id else { return }
        let kind = note.userInfo?["kind"] as? String
        let manager = NSFileProviderManager(for: domain)
        if let fileId = note.userInfo?["fileId"] as? String {
            do {
                let resolvedId = try vfs.resolveCurrentItemIdentifier(fileId)
                if kind == "eviction" {
                    let identifier = try fileProviderIdentifier(for: resolvedId)
                    manager?.evictItem(identifier: identifier) { _ in }
                }
                guard let item = try vfs.getItem(id: resolvedId) else {
                    throw NSFileProviderError(.noSuchItem)
                }
                let parent = try fileProviderParentIdentifier(for: item.parentId)
                if kind == "policy" {
                    // CacheService already recorded the exact durable, local-only
                    // presentation events. Signal each affected existing folder,
                    // not merely the selected item's parent: descendant items now
                    // inherit the policy by their actual opaque parent IDs.
                    var containers: Set<NSFileProviderItemIdentifier> = [parent, .workingSet]
                    if item.isDirectory {
                        containers.insert(try fileProviderIdentifier(for: item.id))
                        let children = try syncManager.directoryDescendantsPersistent(forDirectoryId: item.id)
                        for directory in children where directory.isDirectory && directory.syncStatus != .pendingDelete {
                            if let stableID = sync.currentStableIdentifier(vaultId: currentVaultIdentifier, internalId: directory.fileId) {
                                containers.insert(NSFileProviderItemIdentifier(stableID))
                            }
                        }
                    }
                    for container in containers {
                        if note.userInfo?["needsFullRefresh"] as? String == "true" {
                            try? stateStore.requestPolicyRefresh(container: container.rawValue)
                        }
                        signalEnumeratorDebounced(for: container)
                    }
                } else {
                    signalEnumeratorDebounced(for: parent)
                }
            } catch {
                if kind == "policy", note.userInfo?["needsFullRefresh"] as? String == "true" {
                    try? stateStore.requestPolicyRefresh(container: NSFileProviderItemIdentifier.rootContainer.rawValue)
                    try? stateStore.requestPolicyRefresh(container: NSFileProviderItemIdentifier.workingSet.rawValue)
                }
                // 当前键、物化或父容器任一读取失败都只做全局刷新，禁止猜测 raw ID。
                logError(.fileOps, "Unable to map cache change notification: \(error.localizedDescription)")
                signalEnumeratorDebounced(for: .rootContainer)
            }
        } else if kind == "eviction" {
            do {
                for stableId in try stateStore.materializedIds() {
                    do {
                        let resolvedId = try vfs.resolveItemIdentifier(stableId)
                        let metadata = try syncManager.getMetadataPersistent(fileId: resolvedId)
                        if !cacheManager.isCached(fileId: resolvedId) && metadata?.syncStatus == .cloudOnly {
                            manager?.evictItem(identifier: NSFileProviderItemIdentifier(stableId)) { _ in }
                        }
                    } catch {
                        // 单项缺少可证明的稳定映射时跳过驱逐，不影响其余通知或全局恢复。
                        logError(.fileOps, "Unable to map materialized cache eviction: \(error.localizedDescription)")
                        signalEnumeratorDebounced(for: .rootContainer)
                    }
                }
            } catch {
                // 持久物化集合不可读时不能按空集处理，更不能猜 ID；仅全局刷新。
                logError(.fileOps, "Unable to read materialized identifiers after cache change: \(error.localizedDescription)")
                signalEnumeratorDebounced(for: .rootContainer)
            }
        }
        signalEnumeratorDebounced(for: .workingSet)
    }

    func fileProviderIdentifier(for internalId: String) throws -> NSFileProviderItemIdentifier {
        NSFileProviderItemIdentifier(try vfs.stableItemIdentifier(for: internalId))
    }

    func fileProviderParentIdentifier(for internalParentId: String) throws -> NSFileProviderItemIdentifier {
        if internalParentId == "ROOT" || internalParentId == "/" || internalParentId.isEmpty { return .rootContainer }
        return try fileProviderIdentifier(for: internalParentId)
    }

    func makeItem(vfsItem: VirtualFileItem, isEncrypted: Bool = false) throws -> FileProviderItem {
        let trash = try usesRecoverableTrash && vfs.isManagedSystemItem(vfsItem) ? vfs.systemTrashPresentation(for: vfsItem) : nil
        let parent = trash?.isTopLevel == true ? NSFileProviderItemIdentifier.trashContainer : try fileProviderParentIdentifier(for: vfsItem.parentId)
        return FileProviderItem(vfsItem: vfsItem,
                         isEncrypted: isEncrypted,
                         cacheManager: cacheManager,
                         syncManager: syncManager,
                         itemIdentifier: try fileProviderIdentifier(for: vfsItem.id),
                         parentItemIdentifier: parent,
                         trashPresentation: trash)
    }
    func makeItem(identifier: NSFileProviderItemIdentifier, parentIdentifier: NSFileProviderItemIdentifier,
                  filename: String, contentType: UTType, capabilities: NSFileProviderItemCapabilities,
                  documentSize: Int64? = nil, contentModificationDate: Date? = nil, creationDate: Date? = nil,
                  isEncrypted: Bool = false, resolvedFileId: String) -> FileProviderItem {
        FileProviderItem(identifier: identifier, parentIdentifier: parentIdentifier, filename: filename,
                         contentType: contentType, capabilities: capabilities, documentSize: documentSize,
                         contentModificationDate: contentModificationDate, creationDate: creationDate,
                         isEncrypted: isEncrypted, cacheManager: cacheManager, syncManager: syncManager,
                         resolvedFileId: resolvedFileId)
    }

    func materializedItemsDidChange(completionHandler: @escaping () -> Void) {
        guard !UpgradeMaintenanceGate.isActive else { completionHandler(); return }
        guard let manager = NSFileProviderManager(for: domain) else { completionHandler(); return }
        let enumerator = manager.enumeratorForMaterializedItems()
        let observer = MaterializedSetObserver(enumerator: enumerator) { [weak self] ids in
            guard let self = self else { completionHandler(); return }
            if !UpgradeMaintenanceGate.isActive, let ids = ids {
                do {
                    try self.stateStore.setMaterializedIds(ids)
                } catch {
                    logError(.system, "Failed to persist materialized item IDs: \(error.localizedDescription)")
                }
            }
            completionHandler()
        }
        observer.start()
    }

    // MARK: - NSFileProviderReplicatedExtension Required Methods
    func invalidate() {
        logInfo(.system, "🔄 FileProvider: Extension invalidated")
        recentPresentationLock.withLock {
            recentPresentationInvalidated = true
            recentPresentationTask?.cancel()
            recentPresentationTask = nil
            recentPresentationToken = nil
            recentPresentationMarks.removeAll()
        }
        
        retentionDeliveryLock.withLock {
            retentionDeliveryInvalidated = true
            retentionDeliveryTask?.cancel()
            retentionDeliveryTask = nil
        }

        // Clean up resources to prevent reuse after failure
        self.vaultInfo = nil
        
        // Reset current instance VFS state
        self.vfs.lock()
        
        if let cacheObserver { DistributedNotificationCenter.default().removeObserver(cacheObserver) }
        cacheObserver = nil
        if let vaultUnlockedObserver { DistributedNotificationCenter.default().removeObserver(vaultUnlockedObserver) }
        vaultUnlockedObserver = nil
        if let ignoreRulesObserver { DistributedNotificationCenter.default().removeObserver(ignoreRulesObserver) }
        ignoreRulesObserver = nil
        
        let cfCenter = CFNotificationCenterGetDistributedCenter()
        CFNotificationCenterRemoveEveryObserver(cfCenter, Unmanaged.passUnretained(self).toOpaque())
        
        logSuccess(.system, "✅ FileProvider: Resource cleanup completed")
    }
    
}
