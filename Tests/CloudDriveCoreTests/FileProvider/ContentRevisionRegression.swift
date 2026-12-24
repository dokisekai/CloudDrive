import Foundation
import CloudDriveCore

func runContentRevisionRegressionTests() throws {
    var metadata = FileMetadata(fileId: "/file", name: "file", parentId: "/", isDirectory: false, syncStatus: .pendingUpload, localPath: "/pending/generation-a", size: 4, localModifiedAt: Date(timeIntervalSince1970: 100.1), etag: "\"baseline\"")
    func token() -> String { ContentRevision.token(metadata: metadata, remoteETag: "\"baseline\"", modifiedAt: Date(timeIntervalSince1970: 100), size: 4) }
    let first = token()
    metadata.localModifiedAt = Date(timeIntervalSince1970: 100.2)
    let second = token()
    metadata.localPath = "/pending/generation-b"
    let third = token()
    guard first.hasPrefix("local:"), first != second, second != third else { throw StorageError.invalidOperation }
    metadata.syncStatus = .synced
    metadata.etag = "\"confirmed\""
    metadata.remoteETag = "\"confirmed\""
    guard token() == "etag:\"confirmed\"" else { throw StorageError.invalidOperation }
    metadata.syncStatus = .pendingMove
    guard token() == "etag:\"confirmed\"" else { throw StorageError.invalidOperation }
    metadata.syncStatus = .pendingUpload
    metadata.localPath = String(repeating: "long-generation-path/", count: 100)
    guard token().utf8.count <= 128 else { throw StorageError.invalidOperation }
    metadata.syncStatus = .synced
    metadata.remoteETag = "\"" + String(repeating: "a", count: 300) + "\""
    guard token().utf8.count <= 128 && token().hasPrefix("etag-sha256:") else { throw StorageError.invalidOperation }
    // 上传翻转场景（2026-12-10 删除卡死根因回归）：pendingUpload 的 local: token 必须能在
    // 翻转 synced（etag 基座）后用 localGenerationToken 从同一份元数据精确重放——
    // FP validateBaseVersion/validateRequestedContentVersion 据此接受系统持有的创建期版本；
    // 公式一旦漂移，删除/编辑/移动会被 -2009 永久钉死重试。
    metadata.syncStatus = .pendingUpload
    metadata.localPath = "/pending/generation-b"
    metadata.localModifiedAt = Date(timeIntervalSince1970: 100.2)
    metadata.etag = "\"confirmed\""
    metadata.remoteETag = "\"confirmed\""
    let dirtyToken = token()
    guard dirtyToken.hasPrefix("local:") else { throw StorageError.invalidOperation }
    metadata.syncStatus = .synced
    guard token() == "etag:\"confirmed\"", token() != dirtyToken else { throw StorageError.invalidOperation }
    guard ContentRevision.localGenerationToken(metadata: metadata, fallbackModifiedAt: nil) == dirtyToken else { throw StorageError.invalidOperation }
    metadata.localModifiedAt = Date(timeIntervalSince1970: 100.3)
    guard ContentRevision.localGenerationToken(metadata: metadata, fallbackModifiedAt: nil) != dirtyToken else { throw StorageError.invalidOperation }
    metadata.localModifiedAt = Date(timeIntervalSince1970: 100.2)
    metadata.localPath = nil
    guard ContentRevision.localGenerationToken(metadata: metadata, fallbackModifiedAt: nil) != dirtyToken else { throw StorageError.invalidOperation }
    // All six drivers pass through the same Finder version contract. Quote
    // representation changes are not a content change; weak/absent tags never
    // prove local bytes are current. Real conflicts remain rejected.
    let opaque = "0123456789abcdef0123456789abcdef"
    let quoted = "\""+opaque+"\""
    guard ContentRevision.tokenForETag(opaque) == ContentRevision.tokenForETag(quoted),
          ContentRevision.sameStrongETag(opaque, quoted),
          !ContentRevision.sameStrongETag(opaque, "W/"+quoted),
          !ContentRevision.sameStrongETag(nil,nil),
          !ContentRevision.sameStrongETag("A","a"),
          !ContentRevision.sameStrongETag("bad tag","bad tag"),
          !ContentRevision.sameStrongETag("W/"+quoted,"W/"+quoted),
          ContentRevision.sameVersion(Data(("etag:"+opaque).utf8), Data(("etag:"+quoted).utf8)),
          !ContentRevision.sameVersion(Data(("etag:"+opaque).utf8), Data("etag:other".utf8)),
          !ContentRevision.sameVersion(Data("local:old".utf8), Data(("etag:"+quoted).utf8)) else { throw StorageError.invalidOperation }
    // Live demo regression: legacy accepted bare ETag shadows the same
    // quoted remote observation. Only the identical verified wire token
    // authorizes the move; a newer/weak/missing observation cannot do so.
    guard StorageContentVerification.managedMoveBaseline(accepted: opaque, observed: quoted) == quoted,
          StorageContentVerification.managedMoveBaseline(accepted: opaque, observed: "\"different\"") == nil,
          StorageContentVerification.managedMoveBaseline(accepted: opaque, observed: nil) == nil,
          StorageContentVerification.managedMoveBaseline(accepted: opaque, observed: opaque) == nil,
          StorageContentVerification.managedMoveBaseline(accepted: "W/"+quoted, observed: quoted) == nil,
          StorageContentVerification.managedMoveBaseline(accepted: quoted, observed: "\"different\"") == quoted,
          StorageContentVerification.managedMoveBaseline(accepted: nil, observed: quoted) == nil else { throw StorageError.invalidOperation }
    let longBare = String(repeating: "a", count: 200)
    let longQuoted = "\""+longBare+"\""
    let oldHash = "etag-sha256:"+ContentRevision.digest(longBare)
    guard ContentRevision.sameVersion(Data(oldHash.utf8), Data(ContentRevision.tokenForETag(longQuoted).utf8), observedETags:[longQuoted]),
          !ContentRevision.sameVersion(Data(oldHash.utf8), Data(ContentRevision.tokenForETag(longQuoted+"x").utf8), observedETags:[longQuoted]) else { throw StorageError.invalidOperation }
    metadata.syncStatus = .synced
    metadata.etag = opaque
    metadata.remoteETag = quoted
    func cloud() -> FileCloudState {
        FileCloudState(metadata: metadata, remoteETag: nil, hasLocalBytes: true, isDirectory: false, isExcluded: false)
    }
    guard cloud().isMostRecentVersionDownloaded else { throw StorageError.invalidOperation }
    metadata.remoteETag = nil
    guard !cloud().isMostRecentVersionDownloaded else { throw StorageError.invalidOperation }
    metadata.remoteETag = "W/"+quoted
    guard !cloud().isMostRecentVersionDownloaded else { throw StorageError.invalidOperation }
    metadata.remoteETag = "other"
    guard !cloud().isMostRecentVersionDownloaded else { throw StorageError.invalidOperation }
    let folderRevision = ContentRevision.encryptedDirectoryNamespaceToken(stableId: "dir-A", parentId: "P", name: "folder")
    guard folderRevision == ContentRevision.encryptedDirectoryNamespaceToken(stableId: "dir-A", parentId: "P", name: "folder"),
          folderRevision != ContentRevision.encryptedDirectoryNamespaceToken(stableId: "dir-B", parentId: "P", name: "folder"),
          folderRevision != ContentRevision.encryptedDirectoryNamespaceToken(stableId: "dir-A", parentId: "Q", name: "folder"),
          folderRevision != ContentRevision.encryptedDirectoryNamespaceToken(stableId: "dir-A", parentId: "P", name: "renamed"),
          ContentRevision.encryptedDirectoryNamespaceToken(stableId: "1", parentId: "2:3", name: "4") != ContentRevision.encryptedDirectoryNamespaceToken(stableId: "1", parentId: "2", name: "3:4"),
          ContentRevision.isLegacyUnverifiedDirectoryToken(Data("unverified:123:0".utf8)),
          !ContentRevision.isLegacyUnverifiedDirectoryToken(Data("unverified:123:1".utf8)),
          !ContentRevision.isLegacyUnverifiedDirectoryToken(Data("unverified:bad:0".utf8)),
          !ContentRevision.isLegacyUnverifiedDirectoryToken(Data("etag:123".utf8)) else { throw StorageError.invalidOperation }
    print("✅ Encrypted namespace revisions independent of observation timestamps; strict legacy token parsing")
    let directProof = ContentRevision.directDirectoryRelocationProof(stableId: "direct-A", parentId: "P", name: "folder")
    let oldPresentation = Data(repeating: 8, count: 32)
    let newPresentation = Data(repeating: 9, count: 32)
    let directVersion = ContentRevision.directDirectoryMetadataVersion(proof: directProof, presentation: oldPresentation)
    let changedStatus = ContentRevision.directDirectoryMetadataVersion(proof: directProof, presentation: newPresentation)
    guard directVersion != changedStatus,
          ContentRevision.matchesDirectDirectoryRelocationProof(directVersion, proof: directProof),
          ContentRevision.matchesDirectDirectoryRelocationProof(changedStatus, proof: directProof),
          !ContentRevision.matchesDirectDirectoryRelocationProof(directVersion, proof: ContentRevision.directDirectoryRelocationProof(stableId: "direct-B", parentId: "P", name: "folder")),
          !ContentRevision.matchesDirectDirectoryRelocationProof(directVersion, proof: ContentRevision.directDirectoryRelocationProof(stableId: "direct-A", parentId: "other", name: "folder")),
          !ContentRevision.matchesDirectDirectoryRelocationProof(directVersion, proof: ContentRevision.directDirectoryRelocationProof(stableId: "direct-A", parentId: "P", name: "renamed")),
          !ContentRevision.matchesDirectDirectoryRelocationProof(oldPresentation, proof: directProof),
          !ContentRevision.matchesDirectDirectoryRelocationProof(directVersion + Data([0]), proof: directProof),
          !ContentRevision.sameVersion(Data("unverified:1:0".utf8), Data("unverified:2:0".utf8)) else { throw StorageError.invalidOperation }
    print("✅ Direct directory relocation proof binds identity and namespace, not status; content versions stay strict")

    print("✅ Strong revision normalization and legacy token compatibility passed")
    let aligned = try AlignedReadRange.calculate(location: 7, length: 4, alignment: 4, fileSize: 10)
    guard aligned.start == 4, aligned.end == 10 else { throw StorageError.invalidOperation }
    let empty = try AlignedReadRange.calculate(location: 30, length: 0, alignment: 4, fileSize: 10)
    guard empty.start == 10, empty.length == 0 else { throw StorageError.invalidOperation }
    for invalid in [(Int.max, 1), (-1, 4), (0, -1)] {
        do {
            _ = try AlignedReadRange.calculate(location: invalid.0, length: invalid.1, alignment: 4, fileSize: 10)
            throw ContentRangeRegressionFailure.acceptedInvalidRange
        } catch StorageError.invalidOperation { }
    }
    let hugeAlignment = try AlignedReadRange.calculate(location: 0, length: 10, alignment: Int.max, fileSize: 10)
    guard hugeAlignment.start == 0, hugeAlignment.end == 10 else { throw StorageError.invalidOperation }
    print("✅ Local edit versions distinguish generations and subsecond edits from remote baseline")
}

private enum ContentRangeRegressionFailure: Error { case acceptedInvalidRange }
