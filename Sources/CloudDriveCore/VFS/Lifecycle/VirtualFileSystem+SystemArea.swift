import Foundation
import Darwin
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveVFS

extension VirtualFileSystem {
    private static let systemAreaPlanKey = "clouddrive_system_area_v1"

    public func systemAreaPlan() throws -> VaultSystemAreaPlan? {
        guard isEncrypted else { return nil }
        guard let data = try database.vaultSettingsRepo.get(key: Self.systemAreaPlanKey)?.data(using: .utf8) else { return nil }
        let plan = try JSONDecoder().decode(VaultSystemAreaPlan.self, from: data)
        try plan.layout.validate()
        return plan
    }

    fileprivate func saveSystemAreaPlan(_ plan: VaultSystemAreaPlan, replacing previous: VaultSystemAreaPlan?) throws {
        try syncManager.withJournalCommit {
            let stored = try systemAreaPlan()
            if stored == plan { return }
            guard stored == previous else { throw VaultSystemAreaError.planChanged }
            try plan.layout.validate()
            let bytes = try JSONEncoder().encode(plan)
            try database.vaultSettingsRepo.set(key: Self.systemAreaPlanKey, value: String(decoding: bytes, as: UTF8.self))
        }
    }

    /// Explicit entry point for the future trash service. It is not invoked by
    /// mounting or browsing, so existing vaults remain untouched during P0.
    public func ensureSystemArea() async throws -> VaultSystemAreaLayout {
        guard isEncrypted, let id = vaultId,
              let provider = activeProvider as? EncryptedVFSProvider,
              provider.vaultId == id else { throw VFSError.vaultLocked }
        let backend = VFSSystemAreaBackend(vfs: self, vaultID: id, provider: provider)
        // Multiple native Trash callbacks can arrive concurrently before this
        // vault has any management area. Serialize only provisioning, across
        // app/extension processes as well as tasks. The winner's persisted IDs
        // must be reloaded by all followers; never provision a second root.
        // This local lease never touches the remote vault or the sync journal.
        let directory = CloudDrivePaths.vaultDirectory(for: id)
        let lock = directory.appendingPathComponent("system-area-provision.lock")
        let fd = open(lock.path, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        let deadline = ContinuousClock.now.advanced(by: .seconds(45))
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            let reason = errno
            guard reason == EWOULDBLOCK || reason == EAGAIN || reason == EINTR else {
                throw POSIXError(POSIXErrorCode(rawValue: reason) ?? .EIO)
            }
            try Task.checkCancellation()
            try backend.checkScope()
            guard ContinuousClock.now < deadline else { throw VaultSystemAreaError.planChanged }
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        defer { _ = flock(fd, LOCK_UN) }
        try Task.checkCancellation()
        try backend.checkScope()
        let layout = try await VaultSystemAreaProvisioner.ensure(backend)
        try backend.checkScope()
        return layout
    }

    /// The other read-only device can recognize an existing area without
    /// accidentally provisioning one or changing anything in cloud storage.
    public func discoverSystemArea() async throws -> VaultSystemAreaLayout? {
        guard isEncrypted, let id = vaultId,
              let provider = activeProvider as? EncryptedVFSProvider,
              provider.vaultId == id else { throw VFSError.vaultLocked }
        let backend = VFSSystemAreaBackend(vfs: self, vaultID: id, provider: provider)
        let layout = try await VaultSystemAreaProvisioner.discover(backend)
        try backend.checkScope()
        return layout
    }

    /// Only the authenticated, journalled root identity owns this private
    /// namespace. Never hide another user's same-named directory by basename.
    public func isManagedSystemItem(_ item: VirtualFileItem) throws -> Bool {
        try isManagedSystemItem(item, verifiedLayout: systemAreaPlan()?.layout)
    }

    /// Enumeration holds one scope snapshot per batch, not one SQLite query
    /// per file. The prepared root IDs also protect partial creation.
    public func isManagedSystemItem(_ item: VirtualFileItem, verifiedLayout layout: VaultSystemAreaLayout?) throws -> Bool {
        guard let layout else { return false }
        let protectedIDs = Set([layout.rootID, layout.trashID, layout.objectsID, layout.recordsID, layout.appDataID])
        if protectedIDs.contains(item.id) { return true }
        return try isManagedSystemAncestor(item.parentId, protectedIDs: protectedIDs, excluding: item.id)
    }

    public func isManagedSystemDirectory(_ directoryID: String) throws -> Bool {
        guard let plan = try systemAreaPlan() else { return false }
        let protectedIDs = Set([plan.layout.rootID, plan.layout.trashID, plan.layout.objectsID, plan.layout.recordsID, plan.layout.appDataID])
        return try isManagedSystemAncestor(directoryID, protectedIDs: protectedIDs, excluding: nil)
    }

    private func isManagedSystemAncestor(_ start: String, protectedIDs: Set<String>, excluding: String?) throws -> Bool {
        var cursor = start
        var seen = Set<String>()
        if let excluding { seen.insert(excluding) }
        while !VaultSystemAreaLayout.isRoot(cursor) {
            if protectedIDs.contains(cursor) { return true }
            guard seen.insert(cursor).inserted else { throw VaultSystemAreaError.unexpectedIdentity }
            if let row = try database.getDirectory(id: cursor) { cursor = row.parentId ?? "ROOT" }
            else if let metadata = try syncManager.getMetadataPersistent(fileId: cursor), metadata.isDirectory { cursor = metadata.parentId }
            else { throw VaultSystemAreaError.unexpectedIdentity }
        }
        return false
    }

    public func requireUserSystemAreaDestination(parentID: String, name: String) throws {
        guard isEncrypted else { return }
        guard !VaultSystemAreaLayout.isReservedRootName(name, parentID: parentID),
              try !isManagedSystemDirectory(parentID) else { throw CocoaError(.fileWriteNoPermission) }
    }
}

private struct VFSSystemAreaBackend: VaultSystemAreaBackend {
    let vfs: VirtualFileSystem
    let vaultID: String
    let provider: EncryptedVFSProvider

    func checkScope() throws {
        guard vfs.isEncrypted, vfs.vaultId == vaultID, vfs.activeProvider === provider, provider.vaultId == vaultID else {
            throw VaultSystemAreaError.vaultChanged
        }
    }

    func loadPlan() throws -> VaultSystemAreaPlan? { try checkScope(); return try vfs.systemAreaPlan() }
    func savePlan(_ next: VaultSystemAreaPlan, replacing expected: VaultSystemAreaPlan?) throws {
        try checkScope(); try vfs.saveSystemAreaPlan(next, replacing: expected); try checkScope()
    }
    func list(_ directoryID: String) async throws -> [VirtualFileItem] {
        try checkScope(); let items = try await provider.listVerifiedOnlineDirectory(directoryId: directoryID); try checkScope(); return items
    }
    func createDirectory(name: String, parentID: String, expectedID: String) async throws -> VirtualFileItem {
        try checkScope()
        // Explicit id makes replay safe: Cryptomator never overwrites an
        // existing different dir.c9r pointer at the target namespace slot.
        let item = try await provider.createDirectory(name: name, parentId: parentID, directoryId: expectedID)
        try checkScope(); return item
    }
    func readMarker(_ item: VirtualFileItem) async throws -> Data { try await readSmallDocument(item) }

    func readSmallDocument(_ item: VirtualFileItem) async throws -> Data {
        try checkScope()
        guard !item.isDirectory, item.size > 0, item.size <= 4096,
              let path = item.remotePath, let format = vfs.cryptomatorFormat else { throw VaultSystemAreaError.invalidMarker }
        let etag = ContentRevision.canonicalStrongETag(item.etag)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("cd-system-marker-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        let actual = try await format.downloadFile(remotePath: path, to: temp, expectedETag: etag, maximumCiphertextBytes: 8192)
        try checkScope()
        guard vfs.cryptomatorFormat === format,
              let size = try temp.resourceValues(forKeys: [.fileSizeKey]).fileSize,
              size <= 4096, Int64(size) == item.size else { throw VaultSystemAreaError.invalidMarker }
        // Immutable creation marker, not a baseline for conditional editing.
        // Older generic drivers may return no download revision. Reobserve the
        // exact object in a fresh complete listing; on a revision-aware driver
        // also require agreement with the returned revision if supplied.
        if let actual, let etag, !ContentRevision.sameStrongETag(actual, etag) { throw VaultSystemAreaError.invalidMarker }
        let matches = try await list(item.parentId).filter { $0.name == item.name }
        guard matches.count == 1, let observed = matches.first,
              observed.id == item.id, observed.remotePath == path, !observed.isDirectory,
              observed.size == item.size, observed.etag == item.etag else { throw VaultSystemAreaError.invalidMarker }
        return try Data(contentsOf: temp)
    }
    func writeMarker(_ data: Data, parentID: String) async throws {
        try await writeNewSmallDocument(data, name: VaultSystemAreaLayout.markerName, parentID: parentID)
    }

    func writeNewSmallDocument(_ data: Data, name: String, parentID: String) async throws {
        try checkScope()
        guard !data.isEmpty, data.count <= 4096 else { throw VaultSystemAreaError.invalidMarker }
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent("cd-system-marker-" + UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: temp) }
        try data.write(to: temp, options: .withoutOverwriting)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: temp.path)
        // createIfAbsent only; no app-owned persistent plaintext cache.
        _ = try await provider.uploadFileForSync(localURL: temp, name: name, parentId: parentID, expectedETag: nil, progress: nil)
        try checkScope()
    }
}

extension VirtualFileSystem {
    private static let trashIntentPrefix = "clouddrive_trash_intent_v1:"

    public func trashIntent(stableID: String) throws -> VaultTrashIntent? {
        guard let layout = try systemAreaPlan()?.layout else { return nil }
        guard let data = try database.vaultSettingsRepo.get(key: Self.trashIntentPrefix + stableID)?.data(using: .utf8) else { return nil }
        let intent = try JSONDecoder().decode(VaultTrashIntent.self, from: data)
        try intent.validate(in: layout)
        guard intent.stableID == stableID else { throw VaultTrashError.invalidRecord }
        return intent
    }

    fileprivate func saveTrashIntent(_ next: VaultTrashIntent, replacing expected: VaultTrashIntent?, in layout: VaultSystemAreaLayout) throws {
        try syncManager.withJournalCommit {
            guard try systemAreaPlan()?.layout == layout else { throw VaultTrashError.invalidRecord }
            try next.validate(in: layout)
            let existing = try trashIntent(stableID: next.stableID)
            if existing == next { return }
            guard existing == expected else { throw VaultTrashError.conflictingIntent }
            if let existing {
                guard existing.record == next.record, existing.phase.permits(next.phase) else { throw VaultTrashError.invalidTransition }
            }
            let bytes = try JSONEncoder().encode(next)
            try database.vaultSettingsRepo.set(key: Self.trashIntentPrefix + next.stableID, value: String(decoding: bytes, as: UTF8.self))
        }
    }

    /// Resolve an accepted upload through the existing queue before preparing
    /// a recoverable Trash record. Unlike permanent deletion, Trash must not
    /// cancel the only copy of local data. No extra upload is scheduled here.
    /// On timeout/uncertainty the source and its accepted generation stay
    /// intact, and Finder receives a retryable error rather than a false ack.
    public func awaitSettledSystemTrashSource(_ snapshot: VirtualFileItem, stableID: String,
                                             timeout: Duration = .seconds(20),
                                             validate: (VirtualFileItem) throws -> Void) async throws -> VirtualFileItem {
        guard isEncrypted, let vault = vaultId, let provider = activeProvider as? EncryptedVFSProvider,
              provider.vaultId == vault, try resolveItemIdentifier(stableID) == snapshot.id,
              try !isManagedSystemItem(snapshot) else { throw VaultTrashError.uncertainObject }
        let deadline = ContinuousClock.now.advanced(by: timeout)
        let initialModifiedAt = try syncManager.getMetadataPersistent(fileId: snapshot.id)?.localModifiedAt
        while true {
            try Task.checkCancellation()
            guard vaultId == vault, activeProvider === provider,
                  let current = try getItem(id: resolveItemIdentifier(stableID)),
                  current.name == snapshot.name, current.parentId == snapshot.parentId,
                  current.isDirectory == snapshot.isDirectory, current.size == snapshot.size,
                  try !isManagedSystemItem(current) else { throw VaultTrashError.uncertainObject }
            if !current.isDirectory, let initialModifiedAt,
               let currentModifiedAt = try syncManager.getMetadataPersistent(fileId: current.id)?.localModifiedAt,
               initialModifiedAt != currentModifiedAt { throw VaultTrashError.uncertainObject }
            let descendants = current.isDirectory ? try syncManager.directoryDescendantsPersistent(forDirectoryId: current.id) : []
            let statuses = [current.syncStatus] + descendants.map(\.syncStatus)
            // Local-only exclusion, conflicts and other outstanding namespace
            // mutations need different explicit semantics; never upload an
            // excluded object or race a prior move/delete to force Trash.
            let unsupported: Set<SyncStatus> = [.localOnly, .conflict, .error, .pendingMove, .pendingDelete]
            guard statuses.allSatisfy({ !unsupported.contains($0) }) else { throw VaultTrashError.conflictingIntent }
            let ids = Set([current.id] + descendants.map(\.fileId))
            let unsettled = statuses.contains(where: { $0.protectsLocalChanges })
                || ids.contains(where: { syncManager.hasPendingOperation(fileId: $0) })
                || syncManager.hasUnresolvedWALOperation(objectIds: ids)
            if !unsettled {
                try validate(current)
                return current
            }
            // A pending upload's accepted bytes remain owned by the existing
            // WAL. Revalidate the requested identity once the worker settles.
            guard ContinuousClock.now < deadline else { throw VaultTrashError.conflictingIntent }
            syncManager.processSyncQueue()
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// Prepare one immutable encrypted recovery record. This does not yet move
    /// or hide the data; the subsequent exact relocation must consume this
    /// durable intent. Never create a fresh entry on retry for the same object.
    public func prepareSystemTrash(_ source: VirtualFileItem, stableID: String) async throws -> VaultTrashIntent {
        guard isEncrypted, let id = vaultId, let provider = activeProvider as? EncryptedVFSProvider,
              provider.vaultId == id, try !isManagedSystemItem(source),
              try resolveItemIdentifier(stableID) == source.id,
              let current = try getItem(id: source.id), current.id == source.id,
              current.name == source.name, current.parentId == source.parentId, current.isDirectory == source.isDirectory else {
            throw VaultTrashError.uncertainObject
        }
        // Initial V1 admission is limited to settled data. Unclaimed and in-flight
        // upload handling will reuse the existing ordered move successor before
        // any Finder callback is switched to this workflow.
        guard !current.syncStatus.protectsLocalChanges, !syncManager.hasPendingOperation(fileId: current.id) else {
            throw VaultTrashError.conflictingIntent
        }
        if current.isDirectory {
            guard try !syncManager.directoryDescendantsPersistent(forDirectoryId: current.id).contains(where: { $0.syncStatus.protectsLocalChanges }) else {
                throw VaultTrashError.conflictingIntent
            }
        }
        let layout = try await ensureSystemArea()
        let backend = VFSSystemAreaBackend(vfs: self, vaultID: id, provider: provider)
        try backend.checkScope()
        guard let observed = try getItem(id: source.id), observed.name == source.name,
              observed.parentId == source.parentId, observed.isDirectory == source.isDirectory,
              observed.size == source.size, observed.etag == source.etag,
              try resolveItemIdentifier(stableID) == source.id else { throw VaultTrashError.uncertainObject }
        let intent: VaultTrashIntent
        if let previous = try trashIntent(stableID: stableID) {
            guard previous.phase == .prepared, previous.record.originalObjectID == source.id,
                  previous.record.originalName == source.name, previous.record.originalParentID == source.parentId,
                  previous.record.isDirectory == source.isDirectory, previous.record.originalSize == source.size,
                  previous.record.originalRevision == source.etag else {
                throw VaultTrashError.conflictingIntent
            }
            intent = previous
        } else {
            let record = VaultTrashRecord(layout: layout, source: source)
            intent = VaultTrashIntent(record: record, stableID: stableID)
            try saveTrashIntent(intent, replacing: nil, in: layout)
        }
        try await ensureSystemTrashRecord(intent.record, backend: backend, layout: layout)
        try backend.checkScope()
        return intent
    }

    private func ensureSystemTrashRecord(_ record: VaultTrashRecord, backend: VFSSystemAreaBackend, layout: VaultSystemAreaLayout) async throws {
        try record.validate(in: layout)
        func readExisting() async throws -> VaultTrashRecord? {
            let matches = try await backend.list(layout.recordsID).filter { $0.name.caseInsensitiveCompare(record.recordName) == .orderedSame }
            guard matches.count <= 1 else { throw VaultTrashError.invalidRecord }
            guard let item = matches.first else { return nil }
            guard item.name == record.recordName, item.parentId == layout.recordsID, !item.isDirectory else { throw VaultTrashError.invalidRecord }
            let value = try JSONDecoder().decode(VaultTrashRecord.self, from: await backend.readSmallDocument(item))
            try value.validate(in: layout)
            return value
        }
        if let existing = try await readExisting() {
            guard existing == record else { throw VaultTrashError.conflictingIntent }
            return
        }
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        try await backend.writeNewSmallDocument(try encoder.encode(record), name: record.recordName, parentID: layout.recordsID)
        guard try await readExisting() == record else { throw VaultTrashError.uncertainObject }
    }
}

extension VirtualFileSystem {
    private func requireSystemTrashBackend(_ layout: VaultSystemAreaLayout) throws -> VFSSystemAreaBackend {
        guard isEncrypted, let vaultID = vaultId,
              let provider = activeProvider as? EncryptedVFSProvider,
              provider.vaultId == vaultID, let plan = try systemAreaPlan(),
              plan.committed, plan.layout == layout else { throw VaultTrashError.invalidRecord }
        return VFSSystemAreaBackend(vfs: self, vaultID: vaultID, provider: provider)
    }

    private func currentTrashObject(_ intent: VaultTrashIntent) throws -> VirtualFileItem {
        let currentID = try resolveItemIdentifier(intent.stableID)
        guard let item = try getItem(id: currentID), item.isDirectory == intent.record.isDirectory else {
            throw VaultTrashError.uncertainObject
        }
        return item
    }

    /// This waits for the existing moving journal to settle and independently
    /// observes the exact logical target on the remote. A timeout is not an
    /// invitation to create another payload or retire the original identity.
    private func confirmTrashRelocation(_ intent: VaultTrashIntent, parent: String, name: String,
                                         backend: VFSSystemAreaBackend) async throws -> VirtualFileItem {
        let deadline = ContinuousClock.now.advanced(by: .seconds(25))
        while true {
            try Task.checkCancellation(); try backend.checkScope()
            let current = try currentTrashObject(intent)
            if current.parentId == parent, current.name == name, current.syncStatus != .pendingMove,
               try !syncManager.hasUnsettledMove(fileId: current.id) {
                let matches = try await backend.list(parent).filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
                guard matches.count == 1, let remote = matches.first, remote.name == name,
                      remote.parentId == parent || (VaultSystemAreaLayout.isRoot(parent) && VaultSystemAreaLayout.isRoot(remote.parentId)),
                      remote.isDirectory == current.isDirectory, let path = current.remotePath, remote.remotePath == path,
                      !current.isDirectory || remote.id == current.id else { throw VaultTrashError.relocationProof("remote-target") }
                let after = try currentTrashObject(intent)
                guard after.id == current.id, after.name == name, after.parentId == parent, after.remotePath == path else { throw VaultTrashError.relocationProof("post-list-stable-owner") }
                return after
            }
            guard ContinuousClock.now < deadline else { throw VaultTrashError.relocationProof("move-confirmation-timeout") }
            syncManager.processSyncQueue()
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    /// V1 core (not connected to native Trash yet). Convert a verified prepared
    /// record to the UUID payload using the same virtual filesystem move code.
    /// The original stable identity must survive; no re-encryption of contents.
    public func movePreparedSystemTrash(stableID: String,
                                        validate: @escaping (VirtualFileItem) throws -> Void = { _ in }) async throws -> VaultTrashIntent {
        guard let layout = try systemAreaPlan()?.layout, let old = try trashIntent(stableID: stableID),
              [.prepared, .movingToTrash, .trashed].contains(old.phase) else { throw VaultTrashError.invalidTransition }
        let backend = try requireSystemTrashBackend(layout)
        try await ensureSystemTrashRecord(old.record, backend: backend, layout: layout)
        if old.phase == .trashed { _ = try await confirmTrashRelocation(old, parent: layout.objectsID, name: old.record.payloadName, backend: backend); return old }
        let next = try old.transitioning(to: .movingToTrash, in: layout)
        try saveTrashIntent(next, replacing: old, in: layout)
        let item = try currentTrashObject(next)
        if item.parentId != layout.objectsID || item.name != old.record.payloadName {
            guard item.id == old.record.originalObjectID, item.parentId == old.record.originalParentID,
                  item.name == old.record.originalName, item.size == old.record.originalSize,
                  item.etag == old.record.originalRevision else { throw VaultTrashError.uncertainObject }
            if try !syncManager.hasUnsettledMove(fileId: item.id) {
                guard try await backend.list(layout.objectsID).allSatisfy({ $0.name.caseInsensitiveCompare(old.record.payloadName) != .orderedSame }) else { throw VaultTrashError.destinationConflict }
                _ = try await moveItemValidatingDirectory(itemId: item.id, newParentId: layout.objectsID, newName: old.record.payloadName) { current in
                    // The provider supplies its raw VFS record under the lease;
                    // compare the same persistent projection as Finder, including
                    // the authoritative listed remote revision of dataless files.
                    let projected = try self.applyingPersistentSyncState(current)
                    guard projected.id == item.id, projected.parentId == item.parentId, projected.name == item.name,
                          projected.etag == item.etag else { throw VaultTrashError.relocationProof("trash-source-revision") }
                    try validate(projected)
                }
            }
        }
        _ = try await confirmTrashRelocation(next, parent: layout.objectsID, name: old.record.payloadName, backend: backend)
        let done = try next.transitioning(to: .trashed, in: layout)
        try saveTrashIntent(done, replacing: next, in: layout)
        return done
    }

    /// Restoring uses the same immutable record and the same stable identity.
    /// A same-name destination never becomes permission to overwrite it.
    /// Record retirement remains a separate exact cleanup after proof.
    public func restorePreparedSystemTrash(stableID: String, parentID: String? = nil, name: String? = nil) async throws -> VaultTrashIntent {
        guard let layout = try systemAreaPlan()?.layout, let old = try trashIntent(stableID: stableID),
              [.trashed, .restoring, .restored].contains(old.phase) else { throw VaultTrashError.invalidTransition }
        let backend = try requireSystemTrashBackend(layout)
        if old.phase == .restored { return old }
        try await ensureSystemTrashRecord(old.record, backend: backend, layout: layout)
        let targetParent = parentID ?? old.restoreParentID ?? old.record.originalParentID
        let targetName = name ?? old.restoreName ?? old.record.originalName
        try requireUserSystemAreaDestination(parentID: targetParent, name: targetName)
        let next = try old.transitioning(to: .restoring, restoreParent: targetParent, restoreName: targetName, in: layout)
        let item = try currentTrashObject(next)
        if old.phase == .trashed {
            _ = try await confirmTrashRelocation(old, parent: layout.objectsID, name: old.record.payloadName, backend: backend)
            guard try await backend.list(targetParent).allSatisfy({ $0.name.caseInsensitiveCompare(targetName) != .orderedSame }) else {
                throw VaultTrashError.destinationConflict
            }
        }
        try saveTrashIntent(next, replacing: old, in: layout)
        if item.parentId != targetParent || item.name != targetName {
            guard item.parentId == layout.objectsID, item.name == old.record.payloadName else { throw VaultTrashError.uncertainObject }
            if try !syncManager.hasUnsettledMove(fileId: item.id) {
                guard try await backend.list(targetParent).allSatisfy({ $0.name.caseInsensitiveCompare(targetName) != .orderedSame }) else { throw VaultTrashError.destinationConflict }
                _ = try await moveItemValidatingDirectory(itemId: item.id, newParentId: targetParent, newName: targetName) { current in
                    let projected = try self.applyingPersistentSyncState(current)
                    guard projected.id == item.id, projected.parentId == item.parentId, projected.name == item.name,
                          projected.etag == item.etag else { throw VaultTrashError.relocationProof("restore-source-revision") }
                }
            }
        }
        _ = try await confirmTrashRelocation(next, parent: targetParent, name: targetName, backend: backend)
        let done = try next.transitioning(to: .restored, in: layout)
        try saveTrashIntent(done, replacing: next, in: layout)
        return done
    }
}

extension VirtualFileSystem {
    private func exactSystemChild(parentID: String, name: String, backend: VFSSystemAreaBackend) async throws -> VirtualFileItem? {
        let matches = try await backend.list(parentID).filter { $0.name.caseInsensitiveCompare(name) == .orderedSame }
        guard matches.count <= 1 else { throw VaultTrashError.uncertainObject }
        guard let item = matches.first else { return nil }
        guard item.name == name, item.parentId == parentID else { throw VaultTrashError.uncertainObject }
        return item
    }

    private func confirmSystemChildAbsent(parentID: String, name: String, stableID: String?, backend: VFSSystemAreaBackend) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(25))
        while true {
            try Task.checkCancellation(); try backend.checkScope()
            // During an accepted recursive deletion a protocol may remove
            // dir.c9r before cleaning its wrapper. That listing is necessarily
            // incomplete. First rejoin the exact durable worker; only a
            // confirmed receipt permits complete remote absence proof.
            let receipt = try stableID.flatMap { try syncManager.providerDeletionReceipt(stableId: $0) }
            if let receipt, receipt.parentId != parentID {
                throw VaultTrashError.uncertainObject
            }
            if receipt == nil || receipt?.confirmed == true {
                if try await exactSystemChild(parentID: parentID, name: name, backend: backend) == nil { return }
            }
            guard ContinuousClock.now < deadline else { throw VaultTrashError.relocationProof("permanent-delete-confirmation-timeout") }
            syncManager.processSyncQueue()
            try await Task.sleep(nanoseconds: 250_000_000)
        }
    }

    private func deleteVerifiedSystemChild(_ item: VirtualFileItem, stableID: String, recursive: Bool) async throws {
        _ = try await acceptVaultDeletionCore(item, recursive: recursive) { raw in
            let current = try self.applyingPersistentSyncState(raw)
            guard current.id == item.id, current.name == item.name, current.parentId == item.parentId,
                  current.remotePath == item.remotePath, current.etag == item.etag,
                  try self.resolveItemIdentifier(stableID) == current.id else { throw VaultTrashError.uncertainObject }
        }
    }

    /// Finder may delete descendants individually during a recursive purge.
    /// Never treat an ordinary hierarchy item or an unverified management
    /// entry as a Trash child. The enclosing immutable record remains until
    /// its top-level payload is independently and completely purged.
    public func purgeSystemTrashDescendant(_ snapshot: VirtualFileItem, stableID: String,
                                          recursive: Bool,
                                          validate: (VirtualFileItem) throws -> Void) async throws {
        guard let layout = try systemAreaPlan()?.layout,
              let projection = try systemTrashPresentation(for: snapshot),
              !projection.isTopLevel, projection.intent.phase == .trashed,
              try resolveItemIdentifier(stableID) == snapshot.id else { throw VaultTrashError.invalidTransition }
        let backend = try requireSystemTrashBackend(layout)
        let owner = projection.intent
        try await ensureSystemTrashRecord(owner.record, backend: backend, layout: layout)
        _ = try await confirmTrashRelocation(owner, parent: layout.objectsID, name: owner.record.payloadName, backend: backend)
        guard let remote = try await exactSystemChild(parentID: snapshot.parentId, name: snapshot.name, backend: backend),
              remote.remotePath == snapshot.remotePath, remote.isDirectory == snapshot.isDirectory,
              !snapshot.isDirectory || remote.id == snapshot.id else { throw VaultTrashError.uncertainObject }
        _ = try await acceptVaultDeletionCore(snapshot, recursive: recursive) { raw in
            let current = try self.applyingPersistentSyncState(raw)
            guard current.id == snapshot.id, current.parentId == snapshot.parentId,
                  current.name == snapshot.name, current.remotePath == snapshot.remotePath,
                  current.etag == snapshot.etag, try self.resolveItemIdentifier(stableID) == current.id,
                  let latest = try self.systemTrashPresentation(for: current),
                  !latest.isTopLevel, latest.intent == owner else { throw VaultTrashError.uncertainObject }
            try validate(current)
        }
        try await confirmSystemChildAbsent(parentID: snapshot.parentId, name: snapshot.name, stableID: stableID, backend: backend)
    }

    /// True purge (not the ordinary Finder Trash callback). Reuse the existing
    /// permanent recursive deletion only for a verified recorded UUID payload.
    public func purgePreparedSystemTrash(stableID: String) async throws -> VaultTrashIntent {
        guard let layout = try systemAreaPlan()?.layout, let old = try trashIntent(stableID: stableID),
              [.trashed, .purging, .purged].contains(old.phase) else { throw VaultTrashError.invalidTransition }
        let backend = try requireSystemTrashBackend(layout)
        if old.phase == .purged { return old }
        try await ensureSystemTrashRecord(old.record, backend: backend, layout: layout)
        if old.phase == .trashed {
            _ = try await confirmTrashRelocation(old, parent: layout.objectsID, name: old.record.payloadName, backend: backend)
        }
        let next = try old.transitioning(to: .purging, in: layout)
        try saveTrashIntent(next, replacing: old, in: layout)
        if let receipt = try syncManager.providerDeletionReceipt(stableId: stableID) {
            // An accepted purge may have partially removed the directory
            // wrapper. Never relist it to admit a second delete, and never
            // use a receipt belonging to a different original parent.
            guard receipt.parentId == layout.objectsID else { throw VaultTrashError.uncertainObject }
        } else if let remote = try await exactSystemChild(parentID: layout.objectsID, name: old.record.payloadName, backend: backend) {
            // Legacy deletion may already have hidden the local record. If
            // so do not infer a new owner from the ciphertext name.
            if let currentID = try? resolveItemIdentifier(stableID), let current = try getItem(id: currentID) {
                guard current.parentId == layout.objectsID, current.name == old.record.payloadName,
                      current.remotePath == remote.remotePath, current.isDirectory == remote.isDirectory,
                      !current.isDirectory || current.id == remote.id else { throw VaultTrashError.uncertainObject }
                try await deleteVerifiedSystemChild(current, stableID: stableID, recursive: true)
            }
        }
        try await confirmSystemChildAbsent(parentID: layout.objectsID, name: old.record.payloadName, stableID: stableID, backend: backend)
        let done = try next.transitioning(to: .purged, in: layout)
        try saveTrashIntent(done, replacing: next, in: layout)
        return done
    }

    /// Record retirement occurs only after proven restoration or purge. An
    /// old delayed completion cannot delete a subsequent record: UUID must match.
    public func retireSystemTrashRecord(stableID: String, entryID: String) async throws {
        guard let layout = try systemAreaPlan()?.layout else { throw VaultTrashError.invalidRecord }
        guard let intent = try trashIntent(stableID: stableID) else { return }
        guard intent.record.entryID == entryID, [.restored, .purged].contains(intent.phase) else { throw VaultTrashError.invalidTransition }
        let backend = try requireSystemTrashBackend(layout)
        // Do not clean the manifest while the corresponding trash payload is
        // still remotely present, even if a local phase says it is terminal.
        try await confirmSystemChildAbsent(parentID: layout.objectsID, name: intent.record.payloadName, stableID: nil, backend: backend)
        var recordStable: String?
        if let remote = try await exactSystemChild(parentID: layout.recordsID, name: intent.record.recordName, backend: backend) {
            guard !remote.isDirectory else { throw VaultTrashError.invalidRecord }
            let decoded = try JSONDecoder().decode(VaultTrashRecord.self, from: await backend.readSmallDocument(remote))
            try decoded.validate(in: layout)
            guard decoded == intent.record else { throw VaultTrashError.conflictingIntent }
            let currentID = try resolveCurrentItemIdentifier(remote.id)
            if let current = try getItem(id: currentID) {
                guard current.name == remote.name, current.parentId == layout.recordsID, current.remotePath == remote.remotePath,
                      !current.isDirectory else { throw VaultTrashError.uncertainObject }
                let stable = try stableItemIdentifier(for: current.id)
                recordStable = stable
                if let receipt = try syncManager.providerDeletionReceipt(stableId: stable), !receipt.confirmed { }
                else { try await deleteVerifiedSystemChild(current, stableID: stable, recursive: false) }
            }
        }
        try await confirmSystemChildAbsent(parentID: layout.recordsID, name: intent.record.recordName, stableID: recordStable, backend: backend)
        try syncManager.withJournalCommit {
            guard try trashIntent(stableID: stableID) == intent else { throw VaultTrashError.conflictingIntent }
            try database.vaultSettingsRepo.remove(key: Self.trashIntentPrefix + stableID)
        }
    }
}

public struct VaultTrashPresentation: Sendable {
    public let intent: VaultTrashIntent
    public let isTopLevel: Bool
}

extension VirtualFileSystem {
    /// The internal objects container is never published. Only a payload whose
    /// UUID and current stable owner agree with its durable trash intent can be
    /// projected into the native Finder Trash, including its exact descendants.
    public func systemTrashPresentation(for item: VirtualFileItem) throws -> VaultTrashPresentation? {
        guard isEncrypted, let plan = try systemAreaPlan(), plan.committed else { return nil }
        let layout = plan.layout
        var top = item
        var seen = Set<String>()
        while top.parentId != layout.objectsID {
            guard !VaultSystemAreaLayout.isRoot(top.parentId), seen.insert(top.id).inserted,
                  let parent = try getItem(id: top.parentId), parent.isDirectory else { return nil }
            top = parent
        }
        let stableID = try stableItemIdentifier(for: top.id)
        guard let intent = try trashIntent(stableID: stableID),
              [.movingToTrash, .trashed, .restoring].contains(intent.phase),
              intent.record.payloadName == top.name, intent.record.isDirectory == top.isDirectory else { return nil }
        return VaultTrashPresentation(intent: intent, isTopLevel: item.id == top.id)
    }

    public func systemTrashItems() async throws -> [VirtualFileItem] {
        guard isEncrypted, let plan = try systemAreaPlan(), plan.committed else { return [] }
        let layout = plan.layout
        let values = try database.vaultSettingsRepo.getValues(withPrefix: Self.trashIntentPrefix)
        var result: [VirtualFileItem] = []
        for (key, json) in values {
            let intent = try JSONDecoder().decode(VaultTrashIntent.self, from: Data(json.utf8))
            try intent.validate(in: layout)
            guard key == Self.trashIntentPrefix + intent.stableID else { throw VaultTrashError.invalidRecord }
            guard [.movingToTrash, .trashed, .restoring].contains(intent.phase) else { continue }
            let id = try resolveItemIdentifier(intent.stableID)
            guard let item = try getItem(id: id) else { throw VaultTrashError.uncertainObject }
            if item.parentId == layout.objectsID && item.name == intent.record.payloadName {
                result.append(item)
            } else if intent.phase == .trashed { throw VaultTrashError.uncertainObject }
        }
        return result.sorted { $0.id < $1.id }
    }
}
