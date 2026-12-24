import Foundation
import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore

extension FileProviderExtension {
    func handleCreateEmptyFile(itemTemplate: NSFileProviderItem, actualParentId: String, progress: Progress, completionHandler: @escaping (NSFileProviderItem?, NSFileProviderItemFields, Bool, Error?) -> Void) async throws {
        let staged = try PendingContentStager(vaultId: currentVaultIdentifier).stageEmpty(filename: itemTemplate.filename)
        let item = try acceptCreatedFile(itemTemplate: itemTemplate, parentId: actualParentId, staged: staged)
        progress.completedUnitCount = 100
        signalEnumeratorAfterCommittedChange(parentId: actualParentId)
        signalEnumeratorDebounced(for: .workingSet)
        completionHandler(item, [], false, nil)
    }
}
