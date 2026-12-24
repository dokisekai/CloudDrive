import Foundation
import Network
import CloudDriveCore

/// Owns timer and network-monitor lifetime. Mount state and UI updates stay with AppState.
@MainActor
final class AppRefreshScheduler {
    private var autoRefreshTimer: Timer?
    private var networkMonitor: NWPathMonitor?
    private var wasOnline: Bool?
    private var generation = UUID()
    private var refreshTickCounter = 0
    private let networkQueue = DispatchQueue(label: "net.aabg.CloudDrive.networkMonitor")

    func start(
        mountedVaults: @escaping () -> [VaultInfo],
        refreshVault: @escaping (String) async -> Void,
        isBaiduCoolingDown: @escaping () -> Bool
    ) {
        stop()
        let currentGeneration = generation
        let monitor = NWPathMonitor()
        networkMonitor = monitor

        // The timer checks the local write queue. Do not signal Baidu's Finder
        // enumerators here: successful writes already publish their changes.
        autoRefreshTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self, self.generation == currentGeneration else { return }
                self.refreshTickCounter = (self.refreshTickCounter + 1) % 2
                let refreshIdle = self.refreshTickCounter == 0
                for vault in mountedVaults() where vault.isStorageEnabled {
                    guard self.generation == currentGeneration else { return }
                    let isBaidu = vault.storageType == .baidupan
                    if isBaidu && isBaiduCoolingDown() { continue }
                    let manager = SyncManager.forVault(vault.id)
                    let hasQueuedWrites = manager.getSyncQueueCount() > 0
                    if hasQueuedWrites { manager.processSyncQueue() }
                    if !isBaidu && (hasQueuedWrites || refreshIdle) {
                        await refreshVault(vault.id)
                    }
                }
            }
        }

        // The initial status callback establishes a baseline, and multiple
        // satisfied updates (e.g. interface changes) aren't reconnects.
        monitor.pathUpdateHandler = { [weak self] path in
            let online = path.status == .satisfied
            Task { @MainActor [weak self] in
                guard let self, self.generation == currentGeneration else { return }
                let reconnected = self.wasOnline == false && online
                self.wasOnline = online
                guard reconnected else { return }
                for vault in mountedVaults() where vault.isStorageEnabled {
                    guard self.generation == currentGeneration, self.wasOnline == true else { return }
                    let isBaidu = vault.storageType == .baidupan
                    if isBaidu && isBaiduCoolingDown() { continue }
                    let manager = SyncManager.forVault(vault.id)
                    if !isBaidu || manager.getSyncQueueCount() > 0 { manager.processSyncQueue() }
                    if !isBaidu { await refreshVault(vault.id) }
                }
            }
        }
        monitor.start(queue: networkQueue)
    }

    func stop() {
        generation = UUID()
        autoRefreshTimer?.invalidate()
        autoRefreshTimer = nil
        networkMonitor?.cancel()
        networkMonitor = nil
        wasOnline = nil
        refreshTickCounter = 0
    }
}
