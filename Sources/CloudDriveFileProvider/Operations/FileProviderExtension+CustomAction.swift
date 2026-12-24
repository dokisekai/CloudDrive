//
//  FileProviderExtension+CustomAction.swift
//  CloudDriveFileProvider
//
//  NSFileProviderCustomAction 实现 - 访达右键加密专属动作
//

import AppKit
import Foundation
import FileProvider
import CloudDriveCore
import CloudDriveSupport

/// Edit only the selected exact rule, preserving unrelated bytes and terminal
/// newline style. Repeated exclude/resume must not grow blank lines.
enum FinderIgnoreDocumentEdit {
    static func contains(_ rule: String, in content: String) -> Bool {
        content.components(separatedBy: "\n").contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == rule }
    }
    static func update(_ content: String, rule: String, excluding: Bool) -> String {
        var lines = content.components(separatedBy: "\n")
        let crlf = content.contains("\r\n")
        let endsWithNewline = content.hasSuffix("\n")
        lines.removeAll { $0.trimmingCharacters(in: .whitespacesAndNewlines) == rule }
        if excluding {
            let line = crlf ? rule + "\r" : rule
            if endsWithNewline && lines.last == "" { lines.insert(line, at: lines.count - 1) }
            else if lines == [""] { lines = [rule] }
            else { lines.append(rule) }
        }
        return lines.joined(separator: "\n")
    }
}

extension FileProviderExtension {

    public static let actionPermanentDelete = NSFileProviderExtensionActionIdentifier("net.aabg.CloudDrive.action.permanentDelete")
    public static let actionOpenForDeletion = NSFileProviderExtensionActionIdentifier("net.aabg.CloudDrive.action.openForDeletion")
    public static let actionSecureEvict = NSFileProviderExtensionActionIdentifier("net.aabg.CloudDrive.action.secureEvict")
    public static let actionSanitizeVault = NSFileProviderExtensionActionIdentifier("net.aabg.CloudDrive.action.sanitizeVault")
    public static let actionSyncNow = NSFileProviderExtensionActionIdentifier("net.aabg.CloudDrive.action.syncNow")
    public static let actionExcludeFromSync = NSFileProviderExtensionActionIdentifier("net.aabg.CloudDrive.action.excludeFromSync")
    public static let actionResumeSync = NSFileProviderExtensionActionIdentifier("net.aabg.CloudDrive.action.resumeSync")
    public static let actionPin = NSFileProviderExtensionActionIdentifier("net.aabg.CloudDrive.action.pin")
    public static let actionUnpin = NSFileProviderExtensionActionIdentifier("net.aabg.CloudDrive.action.unpin")

    public func performAction(
        identifier actionIdentifier: NSFileProviderExtensionActionIdentifier,
        onItemsWithIdentifiers itemIdentifiers: [NSFileProviderItemIdentifier],
        completionHandler: @escaping (Error?) -> Void
    ) -> Progress {
        let progress = Progress(totalUnitCount: Int64(max(1, itemIdentifiers.count)))

        let task = Task { [weak self] in
            guard let self = self else {
                completionHandler(NSFileProviderError(.serverUnreachable))
                return
            }

            defer { self.resumeRetentionDelivery(force: true) }
            do {
                try Task.checkCancellation()
                try await self.ensureVaultUnlocked()

                // Four expressly admitted actions; never resurrect legacy
                // destructive or duplicate sync/eviction actions.
                _ = try self.verifiedNamespaceAdmissionVaultId()
                switch actionIdentifier {
                case Self.actionPin, Self.actionUnpin:
                    let targets = try self.validateRetentionSelection(itemIdentifiers)
                    if actionIdentifier == Self.actionPin {
                        try await self.performPin(itemIdentifiers: targets, progress: progress)
                    } else {
                        try await self.performUnpin(itemIdentifiers: targets, progress: progress)
                    }
                case Self.actionExcludeFromSync:
                    try await self.performExcludeFromSync(itemIdentifiers: itemIdentifiers, progress: progress)
                case Self.actionResumeSync:
                    try await self.performResumeSync(itemIdentifiers: itemIdentifiers, progress: progress)
                default:
                    throw CocoaError(.featureUnsupported)
                }
                progress.completedUnitCount = progress.totalUnitCount
                completionHandler(nil)
            } catch {
                if error is CancellationError || (error as? CocoaError)?.code == .userCancelled {
                    completionHandler(CocoaError(.userCancelled))
                } else if let error = error as? NSFileProviderError {
                    completionHandler(error)
                } else if let error = error as? CocoaError {
                    completionHandler(error)
                } else {
                    completionHandler(mapToFileProviderError(error))
                }
            }
        }

        progress.cancellationHandler = {
            task.cancel()
        }

        return progress
    }

    // MARK: - 1. 释放本地空间并抹除明文缓存 (Secure Evict / Free Space)
    private func performSecureEvict(
        itemIdentifiers: [NSFileProviderItemIdentifier],
        progress: Progress
    ) async throws {
        logInfo(.fileOps, "🛡️ Performing Secure Evict / Free Space for \(itemIdentifiers.count) items")
        guard let manager = NSFileProviderManager(for: self.domain) else {
            throw NSFileProviderError(.providerNotFound)
        }

        func evictSingleFile(fileId: String, itemIdentifier: NSFileProviderItemIdentifier) async throws {
            // CacheService performs the authoritative protection check while
            // holding the eviction lease, then persists cloudOnly only after
            // the physical cache is gone. Never unpin or damage bytes here.
            try self.cacheManager.secureEvictFile(fileId: fileId)

            // A cache-level success is not a successful custom action until the
            // File Provider has accepted the corresponding eviction request.
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                manager.evictItem(identifier: itemIdentifier) { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume(returning: ())
                    }
                }
            }
        }

        for identifier in itemIdentifiers {
            try Task.checkCancellation()
            let item = try self.findItem(identifier: identifier.rawValue)

            if item.isDirectory {
                let children = try self.vfs.listDirectory(directoryId: item.id)
                for child in children where !child.isDirectory {
                    try await evictSingleFile(fileId: child.id, itemIdentifier: try self.fileProviderIdentifier(for: child.id))
                }
            } else {
                try await evictSingleFile(fileId: item.id, itemIdentifier: try self.fileProviderIdentifier(for: item.id))
            }

            self.signalEnumeratorAfterCommittedChange(parentId: item.parentId)
            progress.completedUnitCount += 1
        }

        self.signalEnumeratorDebounced(for: .workingSet)
    }

    // MARK: - 3. 保险库完整性体检 (Sanitize Vault)
    private func performSanitizeVault(itemIdentifiers: [NSFileProviderItemIdentifier]) async throws {
        logInfo(.system, "🩺 Starting Cryptomator Vault integrity check")
        // 遍历选定目录或根目录，验证 dir.c9r 与文件加密有效性
        let targetId: String
        if let identifier = itemIdentifiers.first, identifier != .rootContainer {
            targetId = try self.findItem(identifier: identifier.rawValue).id
        } else {
            targetId = "ROOT"
        }
        _ = try await self.vfs.listDirectoryFromWebDAVAsync(directoryId: targetId)
        logSuccess(.system, "✅ Cryptomator Vault integrity check completed without errors")
    }

    // MARK: - 4. 立即与云端同步 (Sync Now)
    private func performSyncNow(
        itemIdentifiers: [NSFileProviderItemIdentifier],
        progress: Progress
    ) async throws {
        logInfo(.sync, "🔄 Performing Sync Now for \(itemIdentifiers.count) items")
        
        // 1. 处理后台待同步任务
        self.syncManager.processSyncQueue()
        
        // 2. 收集需要刷新的容器
        var containersToSignal = Set<NSFileProviderItemIdentifier>()
        containersToSignal.insert(.workingSet)
        containersToSignal.insert(.rootContainer)
        
        for identifier in itemIdentifiers {
            try Task.checkCancellation()
            let fileId = identifier.rawValue
            if let item = try? self.findItem(identifier: fileId) {
                if item.isDirectory {
                    _ = try? await self.vfs.listDirectoryFromWebDAVAsync(directoryId: item.id)
                    containersToSignal.insert(identifier)
                } else {
                    let parentId = item.parentId
                    _ = try? await self.vfs.listDirectoryFromWebDAVAsync(directoryId: parentId)
                    containersToSignal.insert(try self.fileProviderParentIdentifier(for: parentId))
                }
            }
            progress.completedUnitCount += 1
        }
        
        // 3. 立即绕过防抖，广播系统 Enumerator 刷新
        for container in containersToSignal {
            await EnumeratorSignaler.shared.signalImmediately(for: self.domain, containerItemIdentifiers: [container])
        }
        logSuccess(.sync, "✅ Sync Now completed")
    }

    /// Validate the current item from its authenticated stable identity, not
    /// an old Finder menu or a raw-path lookup. Quick Action is a compatibility
    /// entry point only and must obey the same rules as explicit Finder actions.
    private func ignoreActionItem(_ identifier: NSFileProviderItemIdentifier) throws -> (VirtualFileItem, FileProviderItem) {
        _ = try verifiedNamespaceAdmissionVaultId()
        guard vfs.isEncrypted, identifier != .rootContainer,
              identifier != .workingSet, identifier != .trashContainer else {
            throw CocoaError(.featureUnsupported)
        }
        let item = try retentionItem(identifier: identifier)
        guard !item.isDirectory, try !vfs.isManagedSystemItem(item) else {
            throw CocoaError(.fileWriteNoPermission)
        }
        try syncManager.requireTransferWritable(item.id)
        return (item, try makeItem(vfsItem: item, isEncrypted: true))
    }

    func toggleSyncForQuickAction(identifier: NSFileProviderItemIdentifier) async throws {
        try await ensureVaultUnlocked()
        let (_, presentation) = try ignoreActionItem(identifier)
        let excluding: Bool
        if presentation.userInfo?["ignore.canExclude"] as? Bool == true {
            excluding = true
        } else if presentation.userInfo?["ignore.canResume"] as? Bool == true {
            excluding = false
        } else {
            // A globally ignored, busy, directory or stale item cannot be
            // "toggled" into an ambiguous or misleading state.
            let bundle = Bundle.main
            let format = bundle.localizedString(forKey: "quick_sync_toggle_unavailable", value: "Sync exclusion cannot be changed for this item right now. Check the global ignore rules and transfer status, or use Finder’s “%1$@” or “%2$@” action.", table: "Localizable")
            let ignoreAction = bundle.localizedString(forKey: "Ignore Sync", value: "Ignore Sync", table: "Localizable")
            let resumeAction = bundle.localizedString(forKey: "Resume Sync", value: "Resume Sync", table: "Localizable")
            let message = String(format: format, locale: Locale.current, arguments: [ignoreAction, resumeAction])
            throw NSError(domain: NSCocoaErrorDomain, code: CocoaError.featureUnsupported.rawValue,
                          userInfo: [NSLocalizedDescriptionKey: message])
        }
        try await performExcludeFromSync(itemIdentifiers: [identifier],
            progress: Progress(totalUnitCount: 1), excluding: excluding)
    }

    // A native ExcludeFromSync request is indistinguishable from deleteItem.
    // Use one explicit action instead; it changes only the existing ignore
    // document and never changes the selected remote object or its name.
    func exactIgnorePath(name: String, parentId: String) throws -> String {
        var components = [name]
        var parent = parentId
        var seen = Set<String>()
        while parent != "ROOT" && parent != "/" && !parent.isEmpty {
            guard seen.insert(parent).inserted,
                  let directory = try vfs.getItem(id: parent), directory.isDirectory else {
                throw NSFileProviderError(.noSuchItem)
            }
            components.insert(directory.name, at: 0)
            parent = directory.parentId
        }
        return components.joined(separator: "/")
    }

    private func performExcludeFromSync(
        itemIdentifiers: [NSFileProviderItemIdentifier],
        progress: Progress, excluding: Bool = true
    ) async throws {
        guard itemIdentifiers.count == 1, vfs.isEncrypted else { throw CocoaError(.featureUnsupported) }
        let vaultID = currentVaultIdentifier
        let protectedNames: Set<String> = [".clouddriveignore", "masterkey.cryptomator", "masterkey.bkup", "vault.cryptomator", "dirid.c9r"]
        var selections: [(id: String, parent: String, path: String, rule: String, metadata: FileMetadata)] = []
        for identifier in Set(itemIdentifiers) {
            try Task.checkCancellation()
            let (item, presentation) = try ignoreActionItem(identifier)
            let actionKey = excluding ? "ignore.canExclude" : "ignore.canResume"
            guard presentation.userInfo?[actionKey] as? Bool == true else { throw CocoaError(.fileWriteNoPermission) }
            // Directory exclusion requires separate subtree/materialization
            // safety, not a broad name/glob rule. Do not silently apply it.
            guard !item.isDirectory, !protectedNames.contains(item.name.lowercased()),
                  !syncManager.hasPendingOperation(fileId: item.id),
                  !syncManager.hasUnresolvedWALOperation(objectIds: [item.id]),
                  let metadata = try syncManager.getMetadataPersistent(fileId: item.id),
                  [.cloudOnly, .synced, .localOnly].contains(metadata.syncStatus) else {
                throw CocoaError(.fileWriteNoPermission)
            }
            let path = try exactIgnorePath(name: item.name, parentId: item.parentId)
            guard let rule = IgnoreRuleEngine.exactFileRule(path: path) else {
                throw CocoaError(.fileWriteInvalidFileName)
            }
            selections.append((item.id, item.parentId, path, rule, metadata))
        }
        // Read the current remote ignore document, never overwrite a stale
        // local settings snapshot or create a second ignore file.
        let entries = try await vfs.listOnlineDirectory(directoryId: "ROOT")
        let matches = entries.filter { $0.name == VaultIgnoreManager.ignoreFileName }
        guard matches.count <= 1 else { throw NSFileProviderError(.filenameCollision) }
        let local = FileManager.default.temporaryDirectory.appendingPathComponent("ignore-\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: local) }
        var content = "# CloudDrive Vault Ignore Rules\n"
        var expectedETag: String?
        if let item = matches.first {
            guard !item.isDirectory, item.size <= 2 * 1024 * 1024,
                  let remote = item.remotePath, !remote.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            let delivered = try await vfs.downloadConflictContent(fileId: item.id, remotePath: remote, to: local,
                                                                 expectedETag: ContentRevision.canonicalStrongETag(item.etag))
            guard let revision = ContentRevision.canonicalStrongETag(delivered),
                  item.etag == nil || ContentRevision.sameStrongETag(item.etag, revision) else {
                throw NSFileProviderError(.versionNoLongerAvailable)
            }
            expectedETag = revision
            content = try String(contentsOf: local, encoding: .utf8)
        }
        var updated = content
        for selection in selections {
            // Preview the *current remote document*, not the cached version
            // used by the menu. Never claim recovery when another rule still
            // ignores the file, and never edit unrelated rules to force it.
            if IgnoreRuleEngine.shared.wouldIgnoreAfterRemovingExactFileRule(path: selection.path,
                    name: selection.metadata.name, vaultId: vaultID, vaultRuleContent: content) {
                throw CocoaError(.fileWriteNoPermission)
            }
            if !excluding && !FinderIgnoreDocumentEdit.contains(selection.rule, in: updated) && selection.metadata.syncStatus != .localOnly {
                throw NSFileProviderError(.versionNoLongerAvailable)
            }
            // Make the precise rule the final matching rule, overriding a
            // previous negation; preserve every unrelated line and comment.
            updated = FinderIgnoreDocumentEdit.update(updated, rule: selection.rule, excluding: excluding)
        }
        try updated.write(to: local, atomically: true, encoding: .utf8)
        try Task.checkCancellation()
        guard try verifiedNamespaceAdmissionVaultId() == vaultID else { throw NSFileProviderError(.deletionRejected) }
        // Re-check after remote I/O. A Finder selection can be renamed,
        // transfer-locked, replaced, or modified while the document is read.
        for identifier in itemIdentifiers {
            let (item, presentation) = try ignoreActionItem(identifier)
            let actionKey = excluding ? "ignore.canExclude" : "ignore.canResume"
            guard let selection = selections.first, item.id == selection.id,
                  try exactIgnorePath(name: item.name, parentId: item.parentId) == selection.path,
                  presentation.userInfo?[actionKey] as? Bool == true,
                  let current = try syncManager.getMetadataPersistent(fileId: item.id),
                  current.syncStatus == selection.metadata.syncStatus,
                  current.localModifiedAt == selection.metadata.localModifiedAt,
                  current.localPath == selection.metadata.localPath,
                  current.size == selection.metadata.size,
                  current.etag == selection.metadata.etag,
                  current.remoteETag == selection.metadata.remoteETag else {
                throw NSFileProviderError(.versionNoLongerAvailable)
            }
        }
        // This is the only remote write in the action; conditional create or
        // replace refuses a concurrently modified rule file. An interrupted
        // resume whose exact line is already gone still needs local recovery.
        if updated != content {
            _ = try await vfs.uploadFileForSync(localURL: local, name: VaultIgnoreManager.ignoreFileName,
                                                parentId: "ROOT", expectedETag: expectedETag, progress: nil)
        }
        try VaultIgnoreManager.shared.applyLocalRulesEdit(vaultId: vaultID, content: updated)
        syncManager.notifyIgnoreRulesChanged(vaultId: vaultID)
        for selection in selections {
            if !excluding {
                guard !IgnoreRuleEngine.shared.shouldIgnore(path: selection.path, name: selection.metadata.name,
                      isDirectory: false, vaultId: vaultID) else { throw CocoaError(.fileWriteNoPermission) }
                if selection.metadata.syncStatus == .localOnly {
                    try queueResumedLocalFile(selection.metadata, vaultID: vaultID)
                }
            }
            // Ignore membership only affects presentation, not the file's
            // content revision. Explicitly publish an updated item to Finder.
            do {
                if try !syncManager.recordFinderPresentationChange(objectId: selection.id) {
                    let container = try fileProviderParentIdentifier(for: selection.parent)
                    try stateStore.requestPolicyRefresh(container: container.rawValue)
                    try stateStore.requestPolicyRefresh(container: NSFileProviderItemIdentifier.workingSet.rawValue)
                }
            } catch {
                // Durable ignore rules succeeded; failed decoration delivery
                // must not pretend the content mutation failed or retry it.
                if let container = try? fileProviderParentIdentifier(for: selection.parent) {
                    try? stateStore.requestPolicyRefresh(container: container.rawValue)
                }
                logWarning(.fileOps, "Ignore policy changed; Finder presentation refresh deferred")
            }
            signalEnumeratorAfterCommittedChange(parentId: selection.parent)
            progress.completedUnitCount += 1
        }
        if !excluding { syncManager.processSyncQueue() }
        signalEnumeratorDebounced(for: .workingSet)
        logInfo(.sync, "Explicit ignore rules updated; selected remote files unchanged")
    }

    // MARK: - 6. 恢复同步 (Resume Sync)
    private func performResumeSync(itemIdentifiers: [NSFileProviderItemIdentifier], progress: Progress) async throws {
        try await performExcludeFromSync(itemIdentifiers: itemIdentifiers, progress: progress, excluding: false)
    }

    private func queueResumedLocalFile(_ baseline: FileMetadata, vaultID: String) throws {
        try syncManager.withJournalCommit {
            guard let current = try syncManager.getMetadataPersistent(fileId: baseline.fileId),
                  current.syncStatus == .localOnly, current.localModifiedAt == baseline.localModifiedAt,
                  current.localPath == baseline.localPath, current.size == baseline.size,
                  let remotePath = current.remotePath, !remotePath.isEmpty,
                  !syncManager.hasPendingOperation(fileId: current.fileId) else {
                throw NSFileProviderError(.versionNoLongerAvailable)
            }
            let etag = ContentRevision.canonicalStrongETag(current.etag)
            if current.etag != nil && etag == nil { throw NSFileProviderError(.versionNoLongerAvailable) }
            guard let staged = try withAcceptedLocalRead(fileID: current.fileId, metadata: current, pending: [], { source in
                try PendingContentStager(vaultId: vaultID).stage(source, filename: current.name)
            }) else { throw CocoaError(.fileReadCorruptFile) }
            var accepted = current
            accepted.syncStatus = .pendingUpload
            accepted.localPath = staged.path
            let operation = SyncOperation.encryptedUpload(fileId: current.fileId, fileName: current.name,
                parentId: current.parentId, localPath: staged.path, vaultId: vaultID)
            let sourceID = try syncManager.uploadSourceStableIdentifier(for: operation)
            _ = try syncManager.commitGeneration(payloadURL: staged, objectId: current.fileId,
                parentId: current.parentId, name: current.name, isDirectory: false,
                remotePath: remotePath, operationType: etag == nil ? "createFile" : "modifyContent",
                expectedBaseETag: etag, currentETag: etag, size: current.size,
                sourceStableId: sourceID, localModifiedAt: current.localModifiedAt)
            try syncManager.acceptSavePersistent(metadata: accepted, operation: operation,
                expectedETag: etag, sourceStableId: sourceID) {}
        }
    }

    // MARK: - 7. 始终保留在此 Mac 上 (Pin)
    /// Resolve the complete selection before writing any local policy. Reject
    /// virtual roots, retired aliases and non-syncing/system items, and preserve
    /// transfer protection. No raw-ID fallback or arbitrary caller paths.
    private func validateRetentionSelection(_ selections: [NSFileProviderItemIdentifier]) throws -> [NSFileProviderItemIdentifier] {
        guard !selections.isEmpty else { throw CocoaError(.featureUnsupported) }
        let targets = Array(Set(selections)).sorted { $0.rawValue < $1.rawValue }
        for identifier in targets {
            try Task.checkCancellation()
            guard identifier != .rootContainer, identifier != .workingSet, identifier != .trashContainer else {
                throw CocoaError(.featureUnsupported)
            }
            let item = try retentionItem(identifier: identifier)
            guard try fileProviderIdentifier(for: item.id) == identifier else { throw NSFileProviderError(.noSuchItem) }
            try syncManager.requireTransferWritable(item.id)
            let presentation = try makeItem(vfsItem: item, isEncrypted: vfs.isEncrypted)
            guard presentation.userInfo?["retention.allowed"] as? Bool == true else { throw CocoaError(.fileWriteNoPermission) }
        }
        return targets
    }

    // Retention is a local metadata operation. Do not fall back to remote
    // enumeration/recursive searches from a Finder click.
    private func retentionItem(identifier: NSFileProviderItemIdentifier) throws -> VirtualFileItem {
        let resolved = try vfs.resolveItemIdentifier(identifier.rawValue)
        guard let item = try vfs.getItem(id: resolved),
              try fileProviderIdentifier(for: item.id) == identifier else {
            throw NSFileProviderError(.serverUnreachable)
        }
        return item
    }

    // A durable delivery marker is written before changing the local policy.
    // If the extension dies between the two commits, recovery compares the
    // actual policy and never applies a policy that did not commit.
    func acceptRetention(identifier: NSFileProviderItemIdentifier, fileId: String,
                         pinned: Bool, requestNativeDownload: Bool) throws {
        _ = try verifiedNamespaceAdmissionVaultId()
        try retentionDeliveryLock.withLock {
            guard !retentionDeliveryInvalidated else { throw NSFileProviderError(.serverUnreachable) }
            let store = stateStore
            // Native callbacks may repeat an already committed policy while
            // enumerators refresh; do not turn that into a notification loop.
            if !requestNativeDownload,
               try cacheManager.isDirectlyPinnedPersistent(fileId: fileId) == pinned,
               try store.pendingRetentionDeliveries()[identifier.rawValue] == nil { return }
            let prepared = try store.prepareRetentionDelivery(identifier: identifier.rawValue,
                pinned: pinned, requestNativeDownload: requestNativeDownload)
            let committed = pinned
                ? cacheManager.pinFile(fileId: fileId, publishPresentation: false)
                : cacheManager.unpinFile(fileId: fileId, publishPresentation: false)
            guard committed else {
                try? store.finishRetentionDelivery(identifier: identifier.rawValue,
                    token: prepared.current.token, restore: prepared.previous)
                throw CocoaError(.fileWriteUnknown)
            }
        }
    }

    // Restartable, per-vault background delivery. The system owns hydration;
    // the journal holds only identifiers and policy intent, never file bytes.
    func resumeRetentionDelivery(force: Bool = false) {
        retentionDeliveryLock.withLock {
            guard !retentionDeliveryInvalidated, retentionDeliveryTask == nil,
                  force || !retentionRecoveryChecked,
                  let vaultId = try? verifiedNamespaceAdmissionVaultId() else { return }
            let store = stateStore
            guard let pending = try? store.pendingRetentionDeliveries() else { return }
            retentionRecoveryChecked = true
            guard !pending.isEmpty else { return }
            retentionDeliveryTask = Task(priority: .utility) { [weak self] in
                guard let self else { return }
                await self.deliverRetention(vaultId: vaultId, store: store)
            }
        }
    }

    private func deliverRetention(vaultId: String, store: FileProviderStateStore) async {
        while !Task.isCancelled {
            let pending: [String: FileProviderStateStore.RetentionDelivery]
            do {
                pending = try retentionDeliveryLock.withLock {
                    guard !retentionDeliveryInvalidated, (try? verifiedNamespaceAdmissionVaultId()) == vaultId else {
                        retentionDeliveryTask = nil
                        return [:]
                    }
                    let work = try store.pendingRetentionDeliveries()
                    if work.isEmpty { retentionDeliveryTask = nil }
                    return work
                }
            } catch {
                logWarning(.fileOps, "Retention delivery journal unavailable: \(error.localizedDescription)")
                retentionDeliveryLock.withLock { retentionRecoveryChecked = false }
                break
            }
            if pending.isEmpty { return }
            var failed = false
            for (raw, work) in pending.sorted(by: { $0.key < $1.key }) {
                guard !Task.isCancelled, (try? verifiedNamespaceAdmissionVaultId()) == vaultId else { break }
                do {
                    let identifier = NSFileProviderItemIdentifier(rawValue: raw)
                    let item = try retentionItem(identifier: identifier)
                    // A newer unpin/repin wins. An uncommitted policy is never
                    // enacted during recovery, and no path alias is trusted.
                    let current = try retentionDeliveryLock.withLock {
                        try store.pendingRetentionDeliveries()[raw]?.token == work.token
                            && cacheManager.isDirectlyPinnedPersistent(fileId: item.id) == work.pinned
                    }
                    if current {
                        cacheManager.refreshRetentionPresentation(fileId: item.id)
                        signalEnumeratorAfterCommittedChange(parentId: item.parentId)
                        signalEnumeratorDebounced(for: .workingSet)
                        if work.requestNativeDownload {
                            let stillPinned = try retentionDeliveryLock.withLock {
                                try store.pendingRetentionDeliveries()[raw]?.token == work.token
                                    && cacheManager.isDirectlyPinnedPersistent(fileId: item.id)
                            }
                            if stillPinned {
                                guard let manager = NSFileProviderManager(for: domain) else {
                                    throw NSFileProviderError(.providerNotFound)
                                }
                                try await manager.requestDownloadForItem(withIdentifier: identifier)
                            }
                        }
                    }
                    try store.finishRetentionDelivery(identifier: raw, token: work.token)
                } catch ItemIdentityError.retired {
                    // Only a proved retired stable identity may drop its request;
                    // an unavailable lookup or system request is retried.
                    try? store.finishRetentionDelivery(identifier: raw, token: work.token)
                } catch {
                    failed = true
                    logWarning(.fileOps, "Retention delivery deferred: \(error.localizedDescription)")
                }
            }
            if failed {
                // Keep the marker across failures/restarts; avoid a tight loop.
                do { try await Task.sleep(nanoseconds: 15_000_000_000) } catch { break }
            }
        }
        retentionDeliveryLock.withLock { retentionDeliveryTask = nil }
    }

    private func performPin(
        itemIdentifiers: [NSFileProviderItemIdentifier],
        progress: Progress
    ) async throws {
        logInfo(.fileOps, "Performing Pin (Keep Local) for \(itemIdentifiers.count) items")
        guard NSFileProviderManager(for: domain) != nil else { throw NSFileProviderError(.providerNotFound) }
        for identifier in itemIdentifiers {
            try Task.checkCancellation()
            let item = try retentionItem(identifier: identifier)
            try acceptRetention(identifier: identifier, fileId: item.id, pinned: true, requestNativeDownload: true)
            progress.completedUnitCount += 1
        }
        logSuccess(.fileOps, "Pin policy committed; native hydration queued")
    }

    // MARK: - 8. 取消始终保留在此 Mac 上 (Unpin)
    private func performUnpin(
        itemIdentifiers: [NSFileProviderItemIdentifier],
        progress: Progress
    ) async throws {
        logInfo(.fileOps, "📍 Performing Unpin for \(itemIdentifiers.count) items")

        for identifier in itemIdentifiers {
            try Task.checkCancellation()
            let item = try retentionItem(identifier: identifier)
            try acceptRetention(identifier: identifier, fileId: item.id, pinned: false, requestNativeDownload: false)
            progress.completedUnitCount += 1
        }

        self.signalEnumeratorDebounced(for: .workingSet)
        logSuccess(.fileOps, "✅ Unpin completed")
    }
}
