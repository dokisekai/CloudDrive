import Foundation
import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore

extension FileProviderExtension {
    func handleCreateContentFile(itemTemplate: NSFileProviderItem, actualParentId: String, url: URL, progress: Progress, completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) async throws {
        try Task.checkCancellation()
        let staged = try PendingContentStager(vaultId: currentVaultIdentifier).stage(url, filename: itemTemplate.filename)
        // Finder copy supplies the selected bytes. Always accept its own
        // immutable destination; byte equality must not choose a cloud COPY.
        let item = try acceptCreatedFile(itemTemplate: itemTemplate, parentId: actualParentId, staged: staged)
        progress.completedUnitCount = 100
        signalEnumeratorAfterCommittedChange(parentId: actualParentId)
        signalEnumeratorDebounced(for: .workingSet)
        completionHandler(item, [], false, nil)
    }
}
