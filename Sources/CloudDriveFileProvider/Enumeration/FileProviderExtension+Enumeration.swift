import Foundation
import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore
import CloudDriveSupport

extension FileProviderExtension {
    func enumerator(for containerItemIdentifier: NSFileProviderItemIdentifier,
                   request: NSFileProviderRequest) throws -> NSFileProviderEnumerator {
        guard !UpgradeMaintenanceGate.isActive else { throw NSFileProviderError(.serverUnreachable) }
        logInfo(.fileOps, "📁 FileProvider: Creating enumerator")
        logInfo(.fileOps, "Container item ID: \(containerItemIdentifier.rawValue)")
        return FileProviderEnumerator(
            enumeratedItemIdentifier: containerItemIdentifier,
            vfs: vfs,
            extensionRef: self
        )
    }
}
