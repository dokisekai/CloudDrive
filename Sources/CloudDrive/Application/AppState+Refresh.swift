import SwiftUI
import CloudDriveCore
import CloudDriveSupport
import CloudDriveStorage
import FileProvider
import Network

extension AppState {
    func startAutoRefreshEngine() {
        refreshScheduler.start(
            mountedVaults: { [weak self] in self?.vaults.filter { $0.isMounted && $0.isStorageEnabled } ?? [] },
            refreshVault: { [weak self] id in await self?.signalFileProviderRefresh(for: id) },
            isBaiduCoolingDown: { Self.baiduServerCooldown() != nil }
        )
    }

    func stopAutoRefreshEngine() {
        refreshScheduler.stop()
    }

    func signalFileProviderRefresh(for vaultId: String) async {
        guard !UpgradeMaintenanceGate.isActive else { return }
        let domainIdentifier = NSFileProviderDomainIdentifier(rawValue: "vault-\(vaultId)")
        guard let targetVault = vaults.first(where: { $0.id == vaultId && $0.isStorageEnabled }) else { return }
        let domain = NSFileProviderDomain(identifier: domainIdentifier, displayName: targetVault.name)
        await EnumeratorSignaler.shared.signal(for: domain, containerItemIdentifiers: [.rootContainer, .workingSet])
    }

    func refreshAllMountedVaults() async {
        for vault in vaults where vault.isMounted && vault.isStorageEnabled {
            await signalFileProviderRefresh(for: vault.id)
        }
    }

    func syncFilesToFileProvider(vaultId: String) async {
        print("📡 AppState: Signaling File Provider to refresh vault file list: \(vaultId)")
        await signalFileProviderRefresh(for: vaultId)
        print("✅ AppState: File Provider refresh signal sent")
    }

    func registerFileProviderDomain(for vault: VaultInfo) async throws {
        try await FileProviderDomainService.shared.registerDomain(for: vault)
    }

    func refreshMountedDomains() {
        guard !UpgradeMaintenanceGate.isActive else { return }
        NSFileProviderManager.getDomainsWithCompletionHandler { [weak self] domains, error in
            guard !UpgradeMaintenanceGate.isActive, let self = self, error == nil else { return }
            Task { @MainActor in
                let activeDomainVaultIds = Set(domains.compactMap { d -> String? in
                    let raw = d.identifier.rawValue
                    if raw.hasPrefix("vault-") {
                        return String(raw.dropFirst(6))
                    }
                    return nil
                })
                
                var changed = false
                for i in 0..<self.vaults.count {
                    let isRegistered = activeDomainVaultIds.contains(self.vaults[i].id)
                    if self.vaults[i].isMounted != isRegistered {
                        self.vaults[i].isMounted = isRegistered
                        changed = true
                    }
                    if isRegistered && self.vaults[i].isAutoMount && self.vaults[i].isStorageEnabled {
                        let vault = self.vaults[i]
                        // 已注册的域不再调用 registerFileProviderDomain（否则触发 516 → remove+add 重建并全量重枚举）。
                        // 仅刷新共享库配置并发送 vaultId-only 解锁通知，保持现有挂载会话秒开不断开。
                        VaultRegistry.shared.saveVaultConfig(vault)
                        let unlockUserInfo: [AnyHashable: Any] = ["vaultId": vault.id]
                        DistributedNotificationCenter.default().postNotificationName(
                            NSNotification.Name("net.aabg.CloudDrive.vaultUnlocked"),
                            object: nil,
                            userInfo: unlockUserInfo,
                            deliverImmediately: true
                        )
                    }
                }
                if changed {
                    self.saveVaults()
                }
            }
        }
    }
}
