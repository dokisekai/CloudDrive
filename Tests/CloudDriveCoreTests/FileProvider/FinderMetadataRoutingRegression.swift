import Foundation
import FileProvider
import UniformTypeIdentifiers
import CloudDriveCore
@testable import CloudDriveFileProvider

private enum FinderMetadataRoutingFailure: Error {
    case assertion(String)
}

func runFinderMetadataRoutingRegressionTests() throws {
    func require(_ result: Bool, _ description: String) throws {
        if !result { throw FinderMetadataRoutingFailure.assertion(description) }
    }

    func create(_ type: UTType?, _ hasContents: Bool = false, reimport: Bool = false, size: Int64? = nil) -> FinderCreateRoute {
        FinderCreateRoute.classify(contentType: type, hasContents: hasContents, mayAlreadyExist: reimport, advertisedSize: size)
    }
    try require(create(.folder) == .directory && create(.package) == .directory && create(.package, reimport: true) == .directory,
                "Folder and package create share the directory namespace")
    try require(create(.package, true) == .unsupported && create(.folder, true) == .unsupported,
                "Do not acknowledge directory bytes as an empty directory")
    try require(create(.data, true) == .fileContents && create(.aliasFile, true) == .fileContents && create(.data, size: 0) == .emptyFile,
                "Regular files and aliases use bytes; a genuine empty file can be staged")
    try require(create(.data, size: 1) == .unsupported && create(.symbolicLink) == .unsupported && create(.symbolicLink, true) == .unsupported && create(nil) == .unsupported,
                "Do not manufacture empty data or follow symbolic links")
    try require(create(.data, reimport: true, size: 4096) == .reimportDataless && create(.data, true, reimport: true) == .fileContents,
                "Nil-URL reimport can only resolve an existing dataless file")
    let sample = VirtualFileItem(id: "test-file", name: "file.txt", isDirectory: false, size: 4, modifiedAt: Date(), parentId: "ROOT")
    let folder = VirtualFileItem(id: "test-folder", name: "file.txt", isDirectory: true, size: 0, modifiedAt: Date(), parentId: "ROOT")
    var retired = sample; retired.syncStatus = .pendingDelete
    try require(FinderCreateRoute.exactReimportMatch(name: "file.txt", directory: false, candidates: [sample, folder])?.id == sample.id
                && FinderCreateRoute.exactReimportMatch(name: "file.txt", directory: true, candidates: [sample, folder])?.id == folder.id,
                "Exact type and name are required for matching")
    try require(FinderCreateRoute.exactReimportMatch(name: "FILE.txt", directory: false, candidates: [sample]) == nil
                && FinderCreateRoute.exactReimportMatch(name: "file.txt", directory: false, candidates: [retired]) == nil
                && FinderCreateRoute.exactReimportMatch(name: "file.txt", directory: false, candidates: [sample, sample]) == nil
                && FinderCreateRoute.exactReimportMatch(name: "file.txt", directory: false, candidates: []) == nil,
                "No stale, ambiguous, wrong-case or invented reimport identity")
    // Check the actual staging boundary before it can create any vault paths.
    let fixture = FileManager.default.temporaryDirectory.appendingPathComponent("fp-create-types-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: fixture, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: fixture) }
    let local = fixture.appendingPathComponent("data.bin")
    try Data([1]).write(to: local)
    let link = fixture.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: local)
    for source in [fixture, link] {
        do {
            _ = try PendingContentStager(vaultId: "test-rejected-" + UUID().uuidString).stage(source, filename: "unsafe.bin")
            throw FinderMetadataRoutingFailure.assertion("Nonregular input must not stage")
        } catch let error as CocoaError {
            try require(error.code == .featureUnsupported, "Input rejection must be explicit")
        }
    }

    for status in [SyncStatus.cloudOnly, .synced, .downloading, .partialDownload] {
        try require(SyncManager.canPresentLiveDownload(status: status), "Actual clean range read can be presented without changing metadata")
    }
    for status in [SyncStatus.pendingUpload, .uploading, .localOnly, .partialUpload, .pendingDelete, .pendingMove, .conflict, .error] {
        try require(!SyncManager.canPresentLiveDownload(status: status), "Cannot roll up a superseded or dirty generation as downloading")
    }

    for original in ["", "# note", "# note\n", "# note\n\n", "# note\r\n/other\r\n"] {
        let added = FinderIgnoreDocumentEdit.update(original, rule: "/selected", excluding: true)
        try require(FinderIgnoreDocumentEdit.contains("/selected", in: added), "Exact exclusion was applied")
        let repeated = FinderIgnoreDocumentEdit.update(added, rule: "/selected", excluding: true)
        try require(repeated == added, "Repeated exclusion is idempotent")
        try require(FinderIgnoreDocumentEdit.update(added, rule: "/selected", excluding: false) == original,
            "Restoring sync preserves unrelated rule bytes and original newlines")
    }

    func route(_ fields: NSFileProviderItemFields, _ hasContents: Bool = false, directory: Bool = false) -> FinderModifyRoute {
        FinderModifyRoute.classify(fields: fields, hasContents: hasContents, isDirectory: directory)
    }

    try require(route([]) == .localPolicy, "An empty policy-only callback may use a stale content version")
    try require(route(.lastUsedDate) == .localAccess, "Access-only callback cannot mutate file content or location")
    try require(route(.filename) == .versionedMutation, "Rename requires version validation even if name already equals current")
    try require(route(.parentItemIdentifier) == .versionedMutation, "Move/trash requires version validation")
    try require(route([.filename, .lastUsedDate]) == .versionedMutation, "A rename mixed with local access still requires version validation")
    try require(route([.parentItemIdentifier, .lastUsedDate]) == .versionedMutation, "Trash/move mixed with local access still requires version validation")
    try require(route(.contents, true) == .versionedMutation, "New bytes always require version validation")
    try require(route([.contents, .filename, .parentItemIdentifier, .contentModificationDate, .lastUsedDate], true) == .versionedMutation,
                "Combined rename/move/save/access is strictly versioned")
    try require(route(.contents) == .unsupported, "Contents flag without bytes cannot be acknowledged")
    try require(route([], true) == .unsupported, "Bytes on empty field callback cannot bypass version checks")
    try require(route(.lastUsedDate, true) == .unsupported, "Access flags with unadvertised bytes must never authorize writing")
    try require(route(.contentModificationDate) == .unsupported, "Stand-alone timestamp change is unsupported")
    try require(route([.parentItemIdentifier, .contentModificationDate], directory: true) == .versionedMutation,
                "Native folder reparent with mtime and no contents remains exactly versioned")
    try require(route([.filename, .lastUsedDate, .contentModificationDate], directory: true) == .versionedMutation,
                "Native folder rename may carry mtime and access metadata without authorizing an extra write")
    try require(route([.filename, .parentItemIdentifier, .contentModificationDate], directory: true) == .versionedMutation,
                "Combined folder relocation accepts only the advertised structure")
    try require(route(.contentModificationDate, directory: true) == .unsupported
                && route([.lastUsedDate, .contentModificationDate], directory: true) == .unsupported,
                "Folder timestamps without a structural change are unsupported")
    try require(route([.parentItemIdentifier, .contentModificationDate]) == .unsupported
                && route([.filename, .contentModificationDate]) == .unsupported,
                "A normal file relocation with accompanying mtime but no bytes remains unsupported")
    try require(route([.parentItemIdentifier, .contentModificationDate, .contents], directory: true) == .unsupported
                && route([.filename, .contentModificationDate, NSFileProviderItemFields(rawValue: 1 << 30)], directory: true) == .unsupported
                && route([.filename, .contentModificationDate], true, directory: true) == .unsupported,
                "Folder relocation cannot authorize missing, unadvertised or unknown content mutations")

    try require(route(.tagData) == .unsupported && route(.fileSystemFlags) == .unsupported, "Other metadata is not implicitly local policy")
    try require(route([.filename, .tagData]) == .versionedMutation && route([.contents, .extendedAttributes], true) == .versionedMutation,
                "Known local-only companion metadata cannot block a versioned rename or data save")
    let textEditFields = NSFileProviderItemFields(rawValue: 649)
    try require(route(textEditFields, true) == .versionedMutation && textEditFields.intersection(FinderModifyRoute.deferredMetadata) == .extendedAttributes,
                "Actual TextEdit save callback accepts content while deferring only extended attributes")
    try require(route([.contents, .extendedAttributes], false) == .unsupported && route(.extendedAttributes, true) == .unsupported,
                "Companion metadata cannot authorize missing or unadvertised bytes")
    try require(route([.filename, NSFileProviderItemFields(rawValue: 1 << 30)]) == .unsupported && route([.contents, NSFileProviderItemFields(rawValue: 1 << 30)], true) == .unsupported,
                "Unknown future fields still fail closed for all mutations")
    try require(route(NSFileProviderItemFields(rawValue: 1 << 30)) == .unsupported, "Future field flags default closed")

    // Call-site anchors complement the pure classification matrix: the
    // production entry point resolves the authenticated stable identity first,
    // exits the local-only branch before checking content, and leaves the
    // existing remote mutation barriers in place.
    let root = URL(fileURLWithPath: #file).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    let source = try String(contentsOf: root.appendingPathComponent(
        "Sources/CloudDriveFileProvider/Operations/FileProviderExtension+ModifyItem.swift"), encoding: .utf8)
    func position(_ anchor: String) throws -> String.Index {
        guard let value = source.range(of: anchor)?.lowerBound else {
            throw FinderMetadataRoutingFailure.assertion("Missing modifyItem entry-point anchor: " + anchor)
        }
        return value
    }
    let authorization = try position("try await self.ensureVaultUnlocked()")
    let boundVault = try position("let namespaceVaultId = try self.verifiedNamespaceAdmissionVaultId()")
    let lookup = try position("try self.findItem(identifier: requestedFileId)")
    let classify = try position("let route = FinderModifyRoute.classify")
    let classifierUsesActualDirectory = try position("isDirectory: originalVfsItem.isDirectory)")
    try require(classify < classifierUsesActualDirectory,
                "Folder timestamp compatibility is based on resolved vault item type, not caller template type")
    let localUpdate = try position("self.cacheManager.updateLastAccessed(fileId: fileId)")
    let localComplete = try position("completionHandler(updated, [], false, nil)")
    let verify = try position("try self.validateBaseVersion(version, item: originalVfsItem")
    let parent = try position("changedFields.contains(.parentItemIdentifier) || item.parentItemIdentifier == oldParentIdentifier")
    let trashFlag = try position("let isTrashRequest = item.parentItemIdentifier == .trashContainer")
    let earlyTrash = try position("if isTrashRequest {")
    let resumeTrash = try position("if existingTrash == nil, let receipt = try await self.resumeProviderDeletion(identifier: item.itemIdentifier, version: version)")
    guard let liveTrash = source.range(of: "if isTrashRequest {", range: lookup..<classify)?.lowerBound else {
        throw FinderMetadataRoutingFailure.assertion("Missing live-identity native Trash route")
    }
    let recoverableGate = try position("guard !self.recoverableTrashConfigured || self.usesRecoverableTrash else")
    let recoverableTrash = try position("try await self.acceptRecoverableTrash(")
    let nativeTrash = try position("try await self.acceptNativeTrash(")
    try require(trashFlag < earlyTrash && authorization < boundVault && boundVault < earlyTrash
                && earlyTrash < resumeTrash && resumeTrash < lookup && lookup < liveTrash
                && liveTrash < recoverableGate && recoverableGate < recoverableTrash && recoverableTrash < nativeTrash && nativeTrash < classify,
                "Only exact native Trash receipt recovery can precede lookup; fresh Trash requires live identity")
    let deleteSource = try String(contentsOf: root.appendingPathComponent("Sources/CloudDriveFileProvider/Operations/FileProviderExtension+DeleteItem.swift"), encoding: .utf8)
    guard let resumeStart = deleteSource.range(of: "func resumeProviderDeletion(identifier: NSFileProviderItemIdentifier,"),
          let resumeEnd = deleteSource.range(of: "private func confirmProviderDeletionIfQueued", range: resumeStart.upperBound..<deleteSource.endIndex) else {
        throw FinderMetadataRoutingFailure.assertion("Missing durable deletion receipt recovery")
    }
    let resumeBody = deleteSource[resumeStart.lowerBound..<resumeEnd.lowerBound]
    try require(resumeBody.contains("guard vfs.isEncrypted, vfs.vaultId == currentVaultIdentifier, syncManager.vaultId == currentVaultIdentifier")
                && resumeBody.contains("identifier != .rootContainer")
                && resumeBody.contains("!version.contentVersion.isEmpty")
                && resumeBody.contains("version.contentVersion != NSFileProviderItemVersion.beforeFirstSyncComponent")
                && resumeBody.contains("syncManager.providerDeletionReceipt(stableId: identifier.rawValue)")
                && resumeBody.contains("try await awaitProviderDeletion(receipt, identifier: identifier)"),
                "Early Trash recovery requires a valid version and exact durable stable-ID receipt; not a generic lookup bypass")
    let remoteMove = try position("try await self.vfs.moveItemValidatingDirectory(")
    let moveProjectedIdentity = try position("guard current.id==originalVfsItem.id,current.parentId==originalVfsItem.parentId")
    let moveProjectedVersion = try position("try self.validateBaseVersion(version,item:current, allowDirectDirectoryRelocation: pureDirectoryRelocation)")
    let moveReturn = try position("currentVfsItem = movedItem")
    let unsupported = try position("case .unsupported:")
    let strictRoute = try position("case .versionedMutation:")
    try require(classify < unsupported && unsupported < strictRoute,
                "Unsupported callbacks must branch before the versioned writer")
    let unsupportedBody = source[unsupported..<strictRoute]
    guard let metadataOnly = unsupportedBody.range(of: "if newContents == nil && !changedFields.contains(.contents)"),
          let noRenameOrMove = unsupportedBody.range(of: "&& !changedFields.contains(.filename) && !changedFields.contains(.parentItemIdentifier)"),
          let acknowledge = unsupportedBody.range(of: "completionHandler(unchanged, changedFields, false, nil)"),
          let safeReturn = unsupportedBody.range(of: "return", range: acknowledge.upperBound..<unsupportedBody.endIndex),
          let reject = unsupportedBody.range(of: "throw CocoaError(.featureUnsupported)") else {
        throw FinderMetadataRoutingFailure.assertion("Unsupported callback lacks exact non-mutating acknowledgement or rejection")
    }
    try require(metadataOnly.lowerBound < noRenameOrMove.lowerBound && noRenameOrMove.lowerBound < acknowledge.lowerBound
                && acknowledge.lowerBound < safeReturn.lowerBound && safeReturn.lowerBound < reject.lowerBound
                && !unsupportedBody.contains("moveItemValidatingDirectory") && !unsupportedBody.contains("PendingContentStager"),
                "Unknown or invalid callbacks fail closed without invoking a writer")
    try require(remoteMove < moveProjectedIdentity && moveProjectedIdentity < moveProjectedVersion && moveProjectedVersion < moveReturn,
                "Typed directory relocation rechecks exact identity, current namespace and version before returning")
    let remoteSave = try position("try PendingContentStager(vaultId: currentVaultIdentifier).stage(newContents")
    let pendingMetadata = try position("let pendingLocalMetadata = changedFields.intersection(FinderModifyRoute.deferredMetadata)")
    let finalCompletion = try position("completionHandler(finalItem, pendingLocalMetadata, false, nil)")
    try require(pendingMetadata < verify && verify < remoteSave && remoteSave < finalCompletion,
                "Known companion fields are deferred only after exact versioned acceptance")
    try require(authorization < boundVault && boundVault < lookup && lookup < liveTrash && liveTrash < classify, "Local callback still requires live domain and stable identity")
    try require(classify < localUpdate && localUpdate < localComplete && localComplete < verify, "Local-only path returns without stale content check")
    try require(verify < parent && parent < remoteMove && parent < remoteSave, "All remote mutation paths remain gated")
    try require(source.contains("forVaultId: namespaceVaultId"), "Experimental routing uses the verified active vault")
    let unchanged = try position("self.acknowledgeRevertedLegacyDirectoryRelocation")
    try require(classify < unchanged && unchanged < verify, "Only pure relocation takes the no-change acknowledgement")
    let trashSource = try String(contentsOf: root.appendingPathComponent("Sources/CloudDriveFileProvider/Operations/FileProviderExtension+SystemTrash.swift"), encoding: .utf8)
    try require(trashSource.contains("refreshNativeTrashSubtreePresentation(current, inTrash: true)")
        && trashSource.contains("refreshNativeTrashSubtreePresentation(current, inTrash: false)"),
        "Move into and out of Trash must refresh exact subtree presentation, not only working set")
    let validation = try String(contentsOf: root.appendingPathComponent("Sources/CloudDriveFileProvider/Validation/FileProviderExtension+Validation.swift"), encoding: .utf8)
    try require(validation.contains("allowDirectDirectoryRelocation: Bool = false")
        && validation.contains("allowDirectDirectoryRelocation, !vfs.isEncrypted, item.isDirectory, contents == nil")
        && validation.contains("presentation.matchesDirectDirectoryRelocation(version)")
        && !deleteSource.contains("allowDirectDirectoryRelocation:" )
        && !trashSource.contains("allowDirectDirectoryRelocation:"),
        "Direct directory namespace proof is relocation-only; no weaker DELETE or content-save verification")

    try require(validation.contains("requestedName == item.name") && validation.contains("requestedParent == (try fileProviderParentIdentifier(for: item.parentId))") && validation.contains("vfs.listOnlineDirectory(directoryId: item.parentId)") && validation.contains("$0.remotePath == path") && validation.contains("try fileProviderIdentifier(for: latest.id) == identity") && validation.contains("return try makeItem(vfsItem: latest, isEncrypted: vfs.isEncrypted)"), "Reverted legacy directory in both providers uses fresh remote listing, exact namespace and stable identity proof")
}
