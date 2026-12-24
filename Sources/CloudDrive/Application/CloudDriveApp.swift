//
//  CloudDriveApp.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//

import SwiftUI
import CloudDriveCore
import CloudDrivePersistence
import UserNotifications
import CloudDriveSupport
import FileProvider
import CryptoKit

final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        let center = UNUserNotificationCenter.current()
        center.delegate = self
        center.requestAuthorization(options: [.alert, .sound]) { _, _ in }
        
        DistributedNotificationCenter.default().addObserver(
            forName: NSNotification.Name("net.aabg.CloudDrive.userNotice"),
            object: nil,
            queue: .main
        ) { note in
            guard AppSettings.shared.showNotifications else { return }
            let title = note.userInfo?["title"] as? String ?? "CloudDrive"
            let message = note.userInfo?["message"] as? String ?? ""
            
            let content = UNMutableNotificationContent()
            content.title = title
            content.body = message
            content.sound = .default
            
            let request = UNNotificationRequest(identifier: UUID().uuidString, content: content, trigger: nil)
            UNUserNotificationCenter.current().add(request)
        }
    }

    func userNotificationCenter(_ center: UNUserNotificationCenter, willPresent notification: UNNotification, withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void) {
        completionHandler([.banner, .sound])
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        sender.activate(ignoringOtherApps: true)
        for window in sender.windows {
            if window.canBecomeMain || window.title.contains("CloudDrive") {
                window.makeKeyAndOrderFront(nil)
                return true
            }
        }
        return true
    }
}

/// Dispatch maintenance operations before constructing any SwiftUI App,
/// AppState, Logger or database singleton.
@main
enum CloudDriveEntryPoint {
    private static func readUpgradeDomainIDs() async throws -> [String] {
        return try await withCheckedThrowingContinuation { continuation in
            NSFileProviderManager.getDomainsWithCompletionHandler { domains, error in
                if error != nil { continuation.resume(throwing: UpgradeReadinessInspector.Refusal.storeUnreadable) }
                else { continuation.resume(returning: domains.map { $0.identifier.rawValue }.sorted()) }
            }
        }
    }

    @MainActor private static func runLegacyImportCommand(_ command: String, args: [String]) async -> Never {
        do {
            if command == "--legacy-plan-v0.1.1", args.count == 1 {
                let plan = try LegacyConfigurationImport.plan(LegacyConfigurationImport.readStandardInput())
                print("CLOUDDRIVE_LEGACY_PLAN_OK count=" + String(plan.count))
                exit(0)
            }
            guard command == "--legacy-import-v0.1.1", args.count == 4, args[1] == "--confirm-import",
                  let owner = Int32(args[3]), UUID(uuidString: args[2]) != nil else {
                throw LegacyConfigurationImport.Refusal.invalidArguments
            }
            let plan = try LegacyConfigurationImport.plan(LegacyConfigurationImport.readStandardInput())
            guard UpgradeMaintenanceGate.isOwned(token: args[2], ownerPID: owner) else {
                throw LegacyConfigurationImport.Refusal.ownership
            }
            guard try await readUpgradeDomainIDs().isEmpty else { throw LegacyConfigurationImport.Refusal.activeDomain }
            if let bundleID = Bundle.main.bundleIdentifier,
               NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).contains(where: { $0.processIdentifier != getpid() && !$0.isTerminated }) {
                throw LegacyConfigurationImport.Refusal.activeApplication
            }
            guard let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "5M96Q46T25.group.net.aabg.CloudDrive") else {
                throw LegacyConfigurationImport.Refusal.targetUnavailable
            }
            let group = container.appendingPathComponent(".CloudDrive", isDirectory: true)
            try LegacyConfigurationImport.requireCleanTarget(at: group)
            // Startup merges these shared defaults with the registered list.
            // Existing prefs must not silently add unreviewed registrations.
            guard let defaults = UserDefaults(suiteName: "5M96Q46T25.group.net.aabg.CloudDrive"),
                  defaults.object(forKey: "saved_vaults") == nil else {
                throw LegacyConfigurationImport.Refusal.targetNotEmpty
            }
            guard try await readUpgradeDomainIDs().isEmpty else { throw LegacyConfigurationImport.Refusal.activeDomain }
            guard UpgradeMaintenanceGate.isOwned(token: args[2], ownerPID: owner) else {
                throw LegacyConfigurationImport.Refusal.ownership
            }
            try RegistryDB.importLegacyConfigurations(plan, groupDirectory: group)
            print("CLOUDDRIVE_LEGACY_IMPORT_OK count=" + String(plan.count))
            exit(0)
        } catch {
            let reason = (error as? LegacyConfigurationImport.Refusal)?.rawValue ?? "legacy-import-refused"
            FileHandle.standardError.write(Data(("CLOUDDRIVE_LEGACY_REFUSED: " + reason + "\n").utf8))
            exit(1)
        }
    }

    @MainActor static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        // The migration script can ask LaunchServices to launch this exact
        // signed executable normally. Do not initialize AppState, old
        // defaults, databases, domains, or network while proving the launch.
        if args.first == "--legacy-launch-probe" {
            guard args.count == 2, UUID(uuidString: args[1]) != nil else { exit(1) }
            try? await Task.sleep(nanoseconds: 12_000_000_000)
            exit(0)
        }
        if let command = args.first, command.hasPrefix("--legacy-") {
            await runLegacyImportCommand(command, args: args)
        }
        if let command = args.first, command.hasPrefix("--upgrade-") {
            do {
                switch command {
                case "--upgrade-preflight", "--upgrade-health-check", "--upgrade-recover":
                    guard args.count == 1,
                          let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "5M96Q46T25.group.net.aabg.CloudDrive") else {
                        throw UpgradeReadinessInspector.Refusal.missingEvidence
                    }
                    let group = container.appendingPathComponent(".CloudDrive", isDirectory: true)
                    let domains = try await readUpgradeDomainIDs()
                    try UpgradeReadinessInspector.validate(groupDirectory: group, schemaVersion: SyncDatabaseSchema.schemaVersion, domainIDs: domains,
                        validateRegistry: { plaintext, isList in
                            let bytes = Data(plaintext.utf8)
                            if isList { return (try? JSONDecoder().decode([VaultInfo].self, from: bytes)) != nil }
                            return (try? JSONDecoder().decode(VaultInfo.self, from: bytes)) != nil
                        }, decryptRegistry: { encoded in
                            SecureEnvelope.decryptExistingRegistryForUpgrade(encoded, groupDirectory: group)
                        })
                    if command == "--upgrade-recover" {
                        // The launcher checks the installed signature; recovery
                        // requires the same nonmutating data/Keychain health
                        // check and proof that the marker owner is abandoned.
                        try UpgradeMaintenanceGate.recoverAbandoned()
                        print("CLOUDDRIVE_UPGRADE_RECOVER_OK")
                    } else {
                        print(command == "--upgrade-preflight" ? "CLOUDDRIVE_UPGRADE_PREFLIGHT_OK" : "CLOUDDRIVE_UPGRADE_HEALTH_OK")
                    }
                case "--upgrade-domain-snapshot":
                    guard args.count == 1 else { throw UpgradeReadinessInspector.Refusal.missingEvidence }
                    // Read the actual system registry, not the app's cached
                    // vault model. Hash only sorted stable identifiers so
                    // installation scripts never see vault labels or paths.
                    let ids = try await readUpgradeDomainIDs()
                    let data = try JSONEncoder().encode(ids)
                    let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
                    print("CLOUDDRIVE_UPGRADE_DOMAINS_SHA256=" + digest)
                case "--upgrade-acquire", "--upgrade-release":
                    guard args.count == 3, let pid = Int32(args[2]), pid > 1 else {
                        throw UpgradeReadinessInspector.Refusal.missingEvidence
                    }
                    if command == "--upgrade-acquire" {
                        try UpgradeMaintenanceGate.acquire(token: args[1], ownerPID: pid)
                        print("CLOUDDRIVE_UPGRADE_ACQUIRE_OK")
                    } else {
                        try UpgradeMaintenanceGate.release(token: args[1], ownerPID: pid)
                        print("CLOUDDRIVE_UPGRADE_RELEASE_OK")
                    }
                default:
                    throw UpgradeReadinessInspector.Refusal.missingEvidence
                }
                exit(0)
            } catch {
                let reason = (error as? UpgradeReadinessInspector.Refusal)?.rawValue ??
                    (error as? UpgradeMaintenanceGate.GateError)?.localizedDescription ?? "maintenance-refused"
                FileHandle.standardError.write(Data(("CLOUDDRIVE_UPGRADE_REFUSED: " + reason + "\n").utf8))
                exit(1)
            }
        }
        guard !UpgradeMaintenanceGate.isActive else {
            FileHandle.standardError.write(Data("CLOUDDRIVE_UPGRADE_IN_PROGRESS\n".utf8))
            exit(1)
        }
        CloudDriveApp.main()
    }
}

struct CloudDriveApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var appState = AppState()
    @StateObject private var router = AppRouter.shared
    @ObservedObject private var localization = LocalizationManager.shared
    @StateObject private var statusBarManager = StatusBarManager.shared
    
    init() {
        _ = Logger.shared
        AuditEventStore.shared.installAsDefaultSink()
        MetricDiagnosticsMonitor.shared.start()
        NetworkReachabilityMonitor.shared.subscribe { previous, current in
            if !previous.isOnline && current.isOnline {
                logInfo(.system, "🌐 Network restored online — resetting circuit breakers")
                StorageCircuitBreaker.shared.resetAll()
            }
        }
        logInfo(.system, "CloudDrive application launched")
        if let logPath = Logger.shared.getLogFilePath(for: .system) {
            logInfo(.system, "System log directory: \(logPath)")
        }
    }
    
    var body: some Scene {
        WindowGroup {
            ContentView()
                .environmentObject(appState)
                .environmentObject(router)
                .environmentObject(localization)
                .environment(\.locale, localization.locale)
                .environment(\.layoutDirection, localization.layoutDirection)
                .onAppear {
                    logInfo(.system, "ContentView appeared")
                    statusBarManager.configure(with: appState)
                    
                    if !AppSettings.shared.showMainWindowOnLaunch {
                        DispatchQueue.main.async {
                            NSApplication.shared.windows.first?.orderOut(nil)
                        }
                    } else {
                        DispatchQueue.main.async {
                            NSApplication.shared.windows.first?.makeKeyAndOrderFront(nil)
                            NSApp.activate(ignoringOtherApps: true)
                        }
                    }
                    
                    // 自动挂载已在 AppState.init 中执行，此处不再重复调用
                    statusBarManager.updateStatusIcon()
                }
                .onChange(of: appState.vaults) { _, _ in
                    statusBarManager.updateStatusIcon()
                }
        }
        .windowToolbarStyle(.unifiedCompact(showsTitle: false))
        .defaultSize(width: 960, height: 640)
        .commands {
            // 偏好设置快捷键（原生 Settings 窗口）
            CommandGroup(replacing: .appSettings) {
                Button(L("toolbar_settings_tooltip") + "...") {
                    router.openSettingsWindow()
                }
                .keyboardShortcut(",", modifiers: .command)
            }
            
            // 文件菜单项：前往网盘管理新建或导入加密库
            CommandGroup(replacing: .newItem) {
                Button(L("toolbar_new_encrypted_vault") + "...") {
                    router.destination = .drives
                    router.bringMainWindowToFront()
                }
                .keyboardShortcut("n", modifiers: .command)
                
                Button(L("toolbar_open_existing_vault") + "...") {
                    router.destination = .drives
                    router.bringMainWindowToFront()
                }
                .keyboardShortcut("o", modifiers: .command)
            }
            
            // 视图菜单项：刷新
            CommandGroup(after: .toolbar) {
                Button(L("toolbar_refresh_tooltip")) {
                    Task {
                        appState.refreshMountedDomains()
                        await appState.refreshAllMountedVaults()
                        StatusBarManager.shared.updateStatusIcon()
                    }
                }
                .keyboardShortcut("r", modifiers: .command)
            }
            
            // 帮助与诊断菜单项
            CommandGroup(replacing: .help) {
                Button(L("menu_open_log_directory")) {
                    let logDir = FileManager.default.homeDirectoryForCurrentUser
                        .appendingPathComponent(".CloudDrive")
                        .appendingPathComponent("Logs")
                    NSWorkspace.shared.open(logDir)
                }
                Button(L("menu_open_system_log")) {
                    if let logPath = Logger.shared.getLogFilePath(for: .system) {
                        NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
                    }
                }
                Button(L("menu_open_file_ops_log")) {
                    if let logPath = Logger.shared.getLogFilePath(for: .fileOps) {
                        NSWorkspace.shared.open(URL(fileURLWithPath: logPath))
                    }
                }
            }
        }

        Settings {
            SettingsView()
                .environmentObject(appState)
                .environmentObject(localization)
                .environment(\.locale, localization.locale)
                .environment(\.layoutDirection, localization.layoutDirection)
        }
    }
}