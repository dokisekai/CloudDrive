import Foundation
import FileProvider
import CloudDriveCore
import CloudDriveContracts
import CloudDriveSystem
import CloudDrivePersistence

private enum MinimalNativePreviewFailure: Error {
    case assertion(String)
}

private actor PreviewTransportSpy: ThumbnailRemoteSyncDelegate {
    private(set) var calls = 0

    func listDirectoryForThumbnails(directoryId: String) async throws -> [VirtualFileItem] {
        calls += 1
        return []
    }

    func downloadThumbnailFile(fileId: String, to destinationURL: URL) async throws {
        calls += 1
    }

    func uploadThumbnailFile(localURL: URL, name: String, parentId: String) async throws {
        calls += 1
    }
}

func runMinimalNativePreviewRegressionTests() async throws {
    func require(_ condition: Bool, _ detail: String) throws {
        if !condition { throw MinimalNativePreviewFailure.assertion(detail) }
    }

    let english = VFSErrorBridge.convertToNSError(.vaultLocked, preferredLanguages: ["en-US", "zh-Hans"])
    let chinese = VFSErrorBridge.convertToNSError(.vaultLocked, preferredLanguages: ["zh-Hans", "en-US"])
    let japanese = VFSErrorBridge.convertToNSError(.vaultLocked, preferredLanguages: ["ja-JP"])
    // qaa is reserved for local use and is intentionally not a product locale.
    let fallback = VFSErrorBridge.convertToNSError(.vaultLocked, preferredLanguages: ["qaa"])
    try require([chinese, japanese, fallback].allSatisfy { $0.domain == english.domain && $0.code == english.code },
                "Localized native errors preserve the same NSError identity")
    try require(english.localizedDescription == "Vault is locked" && chinese.localizedDescription == "保险库已锁定" &&
                japanese.localizedDescription == "保管庫はロックされています" && fallback.localizedDescription == english.localizedDescription,
                "Native VFS errors follow English, Chinese, supported Japanese, and unsupported-language English fallback preferences")
    try require(DatabaseError.notOpened.localizedDescription == "Database is not open",
                "Database diagnostics always use English")
    let manager = ThumbnailManager.shared
    let catalog = DirectoryThumbnailCatalogManager.shared
    let fileId = "minimal-preview-" + UUID().uuidString
    let missingFile = FileManager.default.temporaryDirectory.appendingPathComponent(fileId + ".jpg")
    let size = CGSize(width: 100, height: 100)
    let bytes = Data("not a thumbnail".utf8)
    try require(ThumbnailManager.maxAutoDownloadSizeForThumbnail == 0, "No proactive transfer allowance")
    try require(!ThumbnailManager.isSupported(extension: "jpg"), "No proactive decoder advertised")
    try require(manager.generateThumbnail(from: missingFile, fileId: fileId, size: size) == nil, "No app-generated thumbnail")
    try require(manager.generateImageThumbnail(from: missingFile, size: size) == nil, "No image decode")
    try require(manager.generatePDFThumbnail(from: missingFile, size: size) == nil, "No PDF decode")
    try require(manager.generateVideoThumbnail(from: missingFile, size: size) == nil, "No video decode")
    manager.saveThumbnailToCache(data: bytes, fileId: fileId, size: size)
    try require(manager.cachedThumbnailURL(fileId: fileId, size: size) == nil, "No local write or thumbnail advertisement")
    try require(manager.getCachedThumbnailData(fileId: fileId, size: size) == nil, "No legacy thumbnail read")

    let spy = PreviewTransportSpy()
    catalog.recordThumbnail(directoryId: "root", filename: "example.jpg", fileId: fileId,
                            imageData: bytes, timestamp: 1, width: 100, height: 100, syncDelegate: spy)
    catalog.removeThumbnail(directoryId: "root", fileId: fileId, syncDelegate: spy)
    let empty = await catalog.ensureCatalogLoaded(directoryId: "root", syncDelegate: spy)
    let calls = await spy.calls
    try require(empty.count == 0 && calls == 0, "Legacy catalog operations never touch any network delegate")
    try require(catalog.getThumbnailData(directoryId: "root", fileId: fileId) == nil, "No persisted or served catalog")

    let root = URL(fileURLWithPath: #file).deletingLastPathComponent().deletingLastPathComponent()
        .deletingLastPathComponent().deletingLastPathComponent()
    func source(_ path: String) throws -> String {
        try String(contentsOf: root.appendingPathComponent(path), encoding: .utf8)
    }
    let appPreview = try source("Sources/CloudDrive/Presentation/ContentView.swift")
    try require(appPreview.contains("manager.getUserVisibleURL(for: NSFileProviderItemIdentifier(stableID))")
                && appPreview.contains("systemURL.startAccessingSecurityScopedResource()")
                && appPreview.contains("nativePreviewURL = systemURL")
                && appPreview.contains(".quickLookPreview($nativePreviewURL)")
                && appPreview.contains("nativePreviewScope?.stopAccessingSecurityScopedResource()")
                && appPreview.contains("try vfs.resolveItemIdentifier(stableID) == item.id"),
                "Mounted app previews must use the stable native File Provider URL plus scoped access")
    try require(appPreview.contains("if let temporary = nativePreviewTemporary")
                && appPreview.contains("try? FileManager.default.removeItem(at: temporary)")
                && !appPreview.contains("removeItem(at: systemURL)"),
                "Only temporary previews are removed, never the native file")
    let item = try source("Sources/CloudDriveFileProvider/Items/FileProviderItem.swift")
    let extensionSource = try source("Sources/CloudDriveFileProvider/FileProviderExtension.swift")
    let thumbnail = try source("Sources/CloudDriveFileProvider/Thumbnailing/FileProviderExtension+Thumbnailing.swift")
    let managerSource = try source("Sources/CloudDrivePreview/ThumbnailManager.swift")
    let catalogSource = try source("Sources/CloudDrivePreview/DirectoryThumbnailCatalogManager.swift")
    try require(!item.contains("var thumbnailURL"), "Item presentation does not point Finder at legacy cache")
    try require(!extensionSource.contains("NSFileProviderThumbnailing"), "File Provider does not advertise proactive thumbnail support")
    try require(thumbnail.contains("perThumbnailCompletionHandler(identifier, nil, nil)")
                && !thumbnail.contains("download") && !thumbnail.contains("generateThumbnail"),
                "Compatibility callback serves no content or network requests")
    for code in [managerSource, catalogSource] {
        try require(!code.contains("createDirectory(") && !code.contains("removeItem(")
                    && !code.contains(".write(to:") && !code.contains("Data(contentsOf:"),
                    "Legacy manager cannot create, delete, write, or read thumbnail cache objects")
    }
    try require(item.contains("effectiveCapabilities.remove(.allowsTrashing)")
                && item.contains("effectiveCapabilities.insert(.allowsTrashing)")
                && item.contains(".allowsDeleting"), "Finder publishes native trash with explicit permanent-deletion warning")
    let infoURL = root.appendingPathComponent("Sources/CloudDriveFileProvider/Info.plist")
    let info = try PropertyListSerialization.propertyList(from: Data(contentsOf: infoURL), options: [], format: nil)
    let dict = info as? [String: Any]
    let rules = dict?["NSFileProviderUserInteractions"] as? [[String: Any]] ?? []
    try require(rules.count == 4, "Transfer, critical, native Delete, and native Trash have separate warnings")
    for rule in rules {
        let alert = rule["Alert"] as? [String: Any]
        let options = alert?["RecoveryOptions"] as? [String: Any]
        let labels = alert?["LocalizedRecoveryOptions"] as? [String: String]
        let trash = (rule["ActivationRule"] as? String)?.hasPrefix("action == 'Trash'") == true
        try require(trash ? (options?["Continue"] as? Bool == true && options?["Destructive"] as? Bool == true) : (options?["Continue"] as? Bool == false && labels?["Continue"] == nil),
                    "Only the clearly labeled system permanent Trash action may continue")
    }
    let predicateTexts = rules.compactMap { $0["ActivationRule"] as? String }
    let predicates = predicateTexts.map { NSPredicate(format: $0) }
    let protectedItem = ["resolvedUserInfo": ["transferProtected.inherited": true]]
    for action in ["Move", "MoveOut", "Rename", "Delete", "Trash"] {
        try require(predicates[0].evaluate(with: ["action": action, "sourceItem": protectedItem]), "Moving source must reject "+action)
    }
    for action in ["Move", "MoveIn", "Copy", "CopyIn", "Create"] {
        try require(predicates[0].evaluate(with: ["action": action, "destinationItem": protectedItem]), "Moving destination must reject "+action)
    }
    try require(!predicates[0].evaluate(with: ["action": "CopyOut", "sourceItem": protectedItem]), "Read-only export remains available")
    let relocationOnlyItem = ["resolvedUserInfo": ["transferProtected.relocationOnly.inherited": true]]
    for action in ["Move", "Rename"] {
        try require(predicates[0].evaluate(with: ["action": action, "sourceItem": relocationOnlyItem]),
                    "Even cached legacy soft-lock roots must reject MOVE/rename: "+action)
    }
    for action in ["MoveOut", "Delete", "Trash"] {
        try require(predicates[0].evaluate(with: ["action": action, "sourceItem": relocationOnlyItem]),
                    "Relocation-only protection retains destructive/cross-vault guard: "+action)
    }
    for action in ["Move", "MoveIn", "Copy", "CopyIn", "Create"] {
        try require(predicates[0].evaluate(with: ["action": action, "destinationItem": relocationOnlyItem]),
                    "Relocation-only protection still prohibits writing into the tree: "+action)
    }
    func matchingWarnings(action: String, filename: String) -> [Int] {
        predicates.enumerated().compactMap {
            $0.element.evaluate(with: ["action": action, "sourceItem": ["filename": filename]]) ? $0.offset : nil
        }
    }
    try require(matchingWarnings(action: "Delete", filename: "synthetic.txt").isEmpty
                && matchingWarnings(action: "ExcludeFromSync", filename: "synthetic.txt") == [2]
                && matchingWarnings(action: "Trash", filename: "synthetic.txt") == [3]
                && matchingWarnings(action: "Delete", filename: "masterkey.cryptomator") == [1]
                && matchingWarnings(action: "Trash", filename: "directory.c9r") == [1]
                && matchingWarnings(action: "Rename", filename: "synthetic.txt").isEmpty,
                "Exactly one appropriate warning per deletion action; Rename unaffected")
    let recoverableItem: [String: Any] = ["filename": "synthetic.txt", "resolvedUserInfo": ["trash.recoverable": true]]
    try require(!predicates[3].evaluate(with: ["action": "Trash", "sourceItem": recoverableItem]), "Only an explicitly gated recoverable item suppresses the legacy permanent-delete warning")
    try require(!VaultTrashFeature.isEnabled(forVaultId: UUID().uuidString), "Arbitrary real vaults never activate the isolated preview")
}
