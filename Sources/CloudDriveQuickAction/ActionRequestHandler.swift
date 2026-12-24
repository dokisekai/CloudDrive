import Foundation
import AppKit
import FileProvider
import UniformTypeIdentifiers

@objc(CloudDriveQuickSyncXPC) protocol QuickSyncXPC {
    func toggleSync(reply: @escaping (NSError?) -> Void)
}

/// Finder supplies only the selected file URL. The system resolves the service
/// to the provider owning that URL; no credentials, file content or cloud
/// requests are handled by the Quick Action process.
class ActionRequestHandler: NSObject, NSExtensionRequestHandling {
    override init() {
        super.init()
        NSLog("[CloudDriveQuickAction] Principal initialized")
    }

    private var connection: NSXPCConnection?
    private let finishLock = NSLock()
    private var finished = false

    func beginRequest(with context: NSExtensionContext) {
        NSLog("[CloudDriveQuickAction] Request started")
        DispatchQueue.global().asyncAfter(deadline: .now() + 30) { [weak self] in
            self?.finish(context, error: CocoaError(.fileReadUnknown, userInfo: [NSLocalizedDescriptionKey: NSLocalizedString("Sync action did not return in time. Check CloudDrive before retrying.", comment: "Quick Action timeout")]))
        }
        let providers = context.inputItems.compactMap { $0 as? NSExtensionItem }.flatMap { $0.attachments ?? [] }
        guard providers.count == 1, let selected = providers.first,
              selected.hasItemConformingToTypeIdentifier(UTType.fileURL.identifier) else {
            finish(context, error: CocoaError(.featureUnsupported))
            return
        }
        selected.loadItem(forTypeIdentifier: UTType.fileURL.identifier, options: nil) { [weak self] value, error in
            guard let self else { return }
            let url: URL?
            if let value = value as? URL { url = value }
            else if let data = value as? Data { url = URL(dataRepresentation: data, relativeTo: nil) }
            else { url = nil }
            guard error == nil, let url, url.isFileURL else {
                self.finish(context, error: error ?? CocoaError(.fileReadUnsupportedScheme)); return
            }
            NSLog("[CloudDriveQuickAction] Selected URL resolved")
            let scoped = url.startAccessingSecurityScopedResource()
            FileManager.default.getFileProviderServicesForItem(at: url) { [weak self] services, error in
                if scoped { url.stopAccessingSecurityScopedResource() }
                guard let self else { return }
                NSLog("[CloudDriveQuickAction] Provider services returned")
                guard let service = services?[NSFileProviderServiceName("net.aabg.CloudDrive.quickSync")] else {
                    self.finish(context, error: error ?? CocoaError(.featureUnsupported)); return
                }
                service.getFileProviderConnection { [weak self] connection, error in
                    guard let self else { return }
                    guard let connection else { self.finish(context, error: error ?? CocoaError(.fileReadUnknown)); return }
                    self.connection = connection
                    NSLog("[CloudDriveQuickAction] Provider connection returned")
                    connection.interruptionHandler = { [weak self] in self?.finish(context, error: CocoaError(.fileReadUnknown)) }
                    connection.invalidationHandler = { [weak self] in self?.finish(context, error: CocoaError(.fileReadUnknown)) }
                    connection.setCodeSigningRequirement("anchor apple generic and identifier \"net.aabg.CloudDrive.CloudDriveFileProvider\" and certificate leaf[subject.OU] = \"5M96Q46T25\"")
                    connection.remoteObjectInterface = NSXPCInterface(with: QuickSyncXPC.self)
                    connection.resume()
                    guard let proxy = connection.remoteObjectProxyWithErrorHandler({ [weak self] error in self?.finish(context, error: error) }) as? QuickSyncXPC else {
                        self.finish(context, error: CocoaError(.fileReadUnknown)); return
                    }
                    proxy.toggleSync { [weak self] error in self?.finish(context, error: error) }
                }
            }
        }
    }

    private func finish(_ context: NSExtensionContext, error: Error?) {
        finishLock.lock()
        guard !finished else { finishLock.unlock(); return }
        finished = true
        finishLock.unlock()
        NSLog("[CloudDriveQuickAction] Request finished, success=%@", error == nil ? "true" : "false")
        connection?.invalidate()
        if let error { context.cancelRequest(withError: error) }
        else { context.completeRequest(returningItems: context.inputItems, completionHandler: nil) }
    }
}
