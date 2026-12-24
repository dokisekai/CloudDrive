import Foundation
import FileProvider
import CloudDriveSupport

@objc(CloudDriveQuickSyncXPC) protocol QuickSyncXPC {
    func toggleSync(reply: @escaping (NSError?) -> Void)
}

/// A short-lived, one-shot per-item endpoint. The OS supplies the item identity;
/// the caller cannot choose a path, vault, operation, or a deletion.
final class QuickSyncServiceSource: NSObject, NSFileProviderServiceSource, NSXPCListenerDelegate, QuickSyncXPC {
    let serviceName = NSFileProviderServiceName("net.aabg.CloudDrive.quickSync")
    private let listener = NSXPCListener.anonymous()
    private weak var provider: FileProviderExtension?
    private let item: NSFileProviderItemIdentifier
    private let lock = NSLock()
    private var used = false
    let created = Date()

    init(provider: FileProviderExtension, item: NSFileProviderItemIdentifier) {
        self.provider = provider
        self.item = item
        super.init()
        listener.delegate = self
        // Reject unrelated clients before the exported object can receive a call.
        listener.setConnectionCodeSigningRequirement("anchor apple generic and identifier \"net.aabg.CloudDrive.QuickAction\" and certificate leaf[subject.OU] = \"5M96Q46T25\"")
        listener.resume()
    }

    func makeListenerEndpoint() throws -> NSXPCListenerEndpoint { listener.endpoint }

    func listener(_ listener: NSXPCListener, shouldAcceptNewConnection connection: NSXPCConnection) -> Bool {
        guard Date().timeIntervalSince(created) < 60 else { return false }
        connection.exportedInterface = NSXPCInterface(with: QuickSyncXPC.self)
        connection.exportedObject = self
        connection.resume()
        return true
    }

    func toggleSync(reply: @escaping (NSError?) -> Void) {
        lock.lock()
        let available = !used && Date().timeIntervalSince(created) < 60
        used = true
        lock.unlock()
        guard available, let provider else { reply(NSFileProviderError(.noSuchItem) as NSError); return }
        Task {
            do { try await provider.toggleSyncForQuickAction(identifier: item); reply(nil) }
            catch { reply(error as NSError) }
        }
    }

    deinit { listener.invalidate() }
}

final class QuickSyncSourceStore {
    private let lock = NSLock()
    private var sources: [QuickSyncServiceSource] = []
    func keep(_ source: QuickSyncServiceSource) {
        lock.lock()
        defer { lock.unlock() }
        sources.removeAll { Date().timeIntervalSince($0.created) > 60 }
        sources.append(source)
    }
}

extension FileProviderExtension {
    func supportedServiceSources(for itemIdentifier: NSFileProviderItemIdentifier,
                                 completionHandler: @escaping ([NSFileProviderServiceSource]?, Error?) -> Void) -> Progress {
        let progress = Progress(totalUnitCount: 1)
        guard !UpgradeMaintenanceGate.isActive else {
            completionHandler(nil, NSFileProviderError(.serverUnreachable))
            progress.completedUnitCount = 1
            return progress
        }
        guard itemIdentifier != .rootContainer, itemIdentifier != .workingSet, itemIdentifier != .trashContainer else {
            completionHandler([], nil)
            progress.completedUnitCount = 1
            return progress
        }
        let source = QuickSyncServiceSource(provider: self, item: itemIdentifier)
        quickSyncSources.keep(source)
        completionHandler([source], nil)
        progress.completedUnitCount = 1
        return progress
    }
}
