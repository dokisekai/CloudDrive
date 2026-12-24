import Foundation
import FileProvider
import CloudDriveCore

extension FileProviderExtension {
    /// Only the independently approved release or isolated WebDAV fixture enters this workflow.
    /// Never fall back from a failed recoverable Trash request to permanent delete.
    var usesRecoverableTrash: Bool {
        productionQualifiedEncryptedAdmission && VaultTrashFeature.isEnabled(forVaultId: currentVaultIdentifier, qualifiedEncryptedStorage: true)
    }

    func acceptRecoverableTrash(item: VirtualFileItem, identifier: NSFileProviderItemIdentifier,
                                version: NSFileProviderItemVersion) async throws -> FileProviderItem {
        guard usesRecoverableTrash, !version.contentVersion.isEmpty,
              version.contentVersion != NSFileProviderItemVersion.beforeFirstSyncComponent,
              try vfs.resolveItemIdentifier(identifier.rawValue) == item.id else { throw NSFileProviderError(.deletionRejected) }
        var intent = try vfs.trashIntent(stableID: identifier.rawValue)
        if let terminal = intent, terminal.phase == .restored {
            try await vfs.retireSystemTrashRecord(stableID: identifier.rawValue, entryID: terminal.record.entryID)
            intent = nil
        }
        if intent == nil {
            try validateBaseVersion(version, item: item, allowLegacyDirectoryRelocation: item.isDirectory)
            let settled = try await vfs.awaitSettledSystemTrashSource(item, stableID: identifier.rawValue) { current in
                try self.validateBaseVersion(version, item: current, allowLegacyDirectoryRelocation: current.isDirectory)
            }
            _ = try await vfs.prepareSystemTrash(settled, stableID: identifier.rawValue)
        }
        let confirmed = try await vfs.movePreparedSystemTrash(stableID: identifier.rawValue) { current in
            try self.validateBaseVersion(version, item: current, allowLegacyDirectoryRelocation: current.isDirectory)
        }
        guard let current = try vfs.getItem(id: vfs.resolveItemIdentifier(identifier.rawValue)),
              let projection = try vfs.systemTrashPresentation(for: current), projection.isTopLevel else {
            throw NSFileProviderError(.cannotSynchronize)
        }
        let result = try makeItem(vfsItem: current, isEncrypted: true)
        do { try refreshNativeTrashSubtreePresentation(current, inTrash: true) }
        catch { logWarning(.fileOps, "Trash subtree presentation refresh deferred") }
        signalNativeTrashCompletion(parentId: confirmed.record.originalParentID)
        return result
    }

    func restoreRecoverableTrash(item: VirtualFileItem, template: NSFileProviderItem,
                                 version: NSFileProviderItemVersion, changedFields: NSFileProviderItemFields) async throws -> FileProviderItem {
        guard usesRecoverableTrash, let intent = try vfs.trashIntent(stableID: template.itemIdentifier.rawValue),
              [.trashed, .restoring].contains(intent.phase),
              changedFields.contains(.parentItemIdentifier), template.parentItemIdentifier != .trashContainer,
              changedFields.subtracting([.parentItemIdentifier, .filename, .lastUsedDate, .contentModificationDate]).isEmpty else {
            throw NSFileProviderError(.deletionRejected)
        }
        if intent.phase == .trashed {
            guard let projection = try vfs.systemTrashPresentation(for: item), projection.isTopLevel else { throw NSFileProviderError(.deletionRejected) }
            try validateBaseVersion(version, item: item, allowLegacyDirectoryRelocation: item.isDirectory)
        }
        let destination = template.parentItemIdentifier == .rootContainer ? "ROOT" : try vfs.resolveItemIdentifier(template.parentItemIdentifier.rawValue)
        let name = changedFields.contains(.filename) ? template.filename : intent.record.originalName
        let restored = try await vfs.restorePreparedSystemTrash(stableID: template.itemIdentifier.rawValue, parentID: destination, name: name)
        guard let current = try vfs.getItem(id: vfs.resolveItemIdentifier(template.itemIdentifier.rawValue)) else { throw NSFileProviderError(.cannotSynchronize) }
        // A confirmed restore stays restored even if retiring the independent
        // recovery metadata needs a retry; the durable terminal phase remains.
        do { try await vfs.retireSystemTrashRecord(stableID: restored.stableID, entryID: restored.record.entryID) }
        catch { logWarning(.fileOps, "Restored trash record retirement deferred") }
        // Same item identity is now in its normal parent. Refresh Trash
        // membership without emitting a global permanent-deletion event.
        try? stateStore.requestPolicyRefresh(container: NSFileProviderItemIdentifier.trashContainer.rawValue)
        do { try refreshNativeTrashSubtreePresentation(current, inTrash: false) }
        catch { logWarning(.fileOps, "Restored subtree presentation refresh deferred") }
        signalNativeTrashCompletion(parentId: destination)
        return try makeItem(vfsItem: current, isEncrypted: true)
    }

    func purgeRecoverableTrash(identifier: NSFileProviderItemIdentifier, version: NSFileProviderItemVersion) async throws -> Bool {
        guard usesRecoverableTrash, let intent = try vfs.trashIntent(stableID: identifier.rawValue) else { return false }
        if intent.phase == .restored {
            try await vfs.retireSystemTrashRecord(stableID: intent.stableID, entryID: intent.record.entryID)
            return false
        }
        guard [.trashed, .purging, .purged].contains(intent.phase) else { throw NSFileProviderError(.cannotSynchronize) }
        if intent.phase == .trashed {
            guard let current = try vfs.getItem(id: vfs.resolveItemIdentifier(identifier.rawValue)),
                  let presentation = try vfs.systemTrashPresentation(for: current), presentation.isTopLevel else { throw NSFileProviderError(.deletionRejected) }
            try validateBaseVersion(version, item: current, allowLegacyDirectoryRelocation: current.isDirectory)
        }
        let done = try await vfs.purgePreparedSystemTrash(stableID: identifier.rawValue)
        do { try await vfs.retireSystemTrashRecord(stableID: done.stableID, entryID: done.record.entryID) }
        catch { logWarning(.fileOps, "Purged trash record retirement deferred") }
        rememberNativeTrashDeletion(identifier)
        signalNativeTrashCompletion(parentId: intent.record.originalParentID)
        return true
    }
}
