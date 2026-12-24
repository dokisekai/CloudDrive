import Foundation
import FileProvider
import CloudDriveCore
@testable import CloudDriveFileProvider

private actor AdmissionCounter {
    private var entered = 0
    func increment() { entered += 1 }
    func count() -> Int { entered }
}

private enum AdmissionFailure: Error { case invalid(String) }

func runFinderReadAdmissionRegressionTests() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("FinderReadAdmissionTests-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let counter = AdmissionCounter()
    var leader: FinderReadAdmission? = try await FinderReadAdmission.acquire(in: root, fileID: "same-object")
    let cancelled = Task {
        let lease = try await FinderReadAdmission.acquire(in: root, fileID: "same-object")
        defer { withExtendedLifetime(lease) {} }
        await counter.increment()
    }
    let follower = Task {
        let lease = try await FinderReadAdmission.acquire(in: root, fileID: "same-object")
        defer { withExtendedLifetime(lease) {} }
        await counter.increment()
    }
    defer { cancelled.cancel(); follower.cancel(); leader = nil }
    try await Task.sleep(nanoseconds: 150_000_000)
    guard await counter.count() == 0 else { throw AdmissionFailure.invalid("Simultaneous reads entered the same file") }
    cancelled.cancel()
    do {
        try await cancelled.value
        throw AdmissionFailure.invalid("Cancelled waiter acquired the read admission")
    } catch is CancellationError {}
    // Other shards and vaults need not wait for this file.
    let differentID = (0..<32).map { "different-\($0)" }.first {
        FinderReadAdmission.shard(for: $0) != FinderReadAdmission.shard(for: "same-object")
    }!
    let parallel = try await FinderReadAdmission.acquire(in: root, fileID: differentID)
    let otherVault = try await FinderReadAdmission.acquire(in: root.appendingPathComponent("another-vault"), fileID: "same-object")
    withExtendedLifetime(parallel) {}
    withExtendedLifetime(otherVault) {}
    guard leader != nil else { throw AdmissionFailure.invalid("Leader unexpectedly released") }
    leader = nil
    try await follower.value
    guard await counter.count() == 1 else { throw AdmissionFailure.invalid("Follower did not acquire independently") }

    let base = FileMetadata(fileId: "id", name: "file", parentId: "/", isDirectory: false,
                            syncStatus: .downloading, localPath: "/staging/a", remotePath: "/file",
                            size: 42, localModifiedAt: Date(timeIntervalSince1970: 10),
                            etag: "old", remoteETag: "\"new\"")
    guard FinderReadGeneration.ownsDownloading(base, started: base) else { throw AdmissionFailure.invalid("Matching generation rejected") }
    var modified = base
    modified.remoteETag = "new"
    guard FinderReadGeneration.ownsDownloading(modified, started: base) else { throw AdmissionFailure.invalid("Quote-only change rejected") }
    modified.remoteETag = "newer"
    guard !FinderReadGeneration.ownsDownloading(modified, started: base) else { throw AdmissionFailure.invalid("Changed remote revision accepted") }
    modified = base; modified.localModifiedAt = Date(timeIntervalSince1970: 20)
    guard !FinderReadGeneration.ownsDownloading(modified, started: base) else { throw AdmissionFailure.invalid("New local edit accepted") }
    modified = base; modified.syncStatus = .pendingUpload
    guard !FinderReadGeneration.ownsDownloading(modified, started: base) else { throw AdmissionFailure.invalid("Dirty successor accepted") }
    modified = base; modified.remotePath = "/renamed"
    guard !FinderReadGeneration.ownsDownloading(modified, started: base) else { throw AdmissionFailure.invalid("Changed target accepted") }
    let provisional = NSFileProviderItemVersion(contentVersion: Data("unverified:100:42".utf8), metadataVersion: Data())
    let staleStrong = NSFileProviderItemVersion(contentVersion: Data("etag:old".utf8), metadataVersion: Data())
    guard FileProviderExtension.isProvisionalReadVersion(provisional, observedETag: nil),
          !FileProviderExtension.isProvisionalReadVersion(provisional, observedETag: "confirmed"),
          !FileProviderExtension.isProvisionalReadVersion(staleStrong, observedETag: nil) else {
        throw AdmissionFailure.invalid("Provisional read must not override confirmed version")
    }
    guard ContentRevision.thumbnailRevisionKey("etag:\"a\"") != ContentRevision.thumbnailRevisionKey("etag:\"b\""),
          ContentRevision.thumbnailRevisionKey("etag:\"a\"") > 0 else {
        throw AdmissionFailure.invalid("Thumbnail key must include immutable content revision")
    }
    let repository = URL(fileURLWithPath: #file).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    let thumbnailSource = try String(contentsOf: repository.appendingPathComponent("Sources/CloudDriveFileProvider/Thumbnailing/FileProviderExtension+Thumbnailing.swift"), encoding: .utf8)
    let ignoreSource = try String(contentsOf: repository.appendingPathComponent("Sources/CloudDriveVFS/Rules/VaultIgnoreManager.swift"), encoding: .utf8)
    guard !thumbnailSource.contains("vfs.downloadConflictContent("), !thumbnailSource.contains("vfs.downloadFile("),
          ignoreSource.contains("vfs.downloadConflictContent("), !ignoreSource.contains("vfs.downloadFile(") else {
        throw AdmissionFailure.invalid("Read-only preview or ignore-rule load changes sync metadata")
    }
    // Repeated ranges are cached only by exact vault/object/revision/range;
    // bounds and short expiry prevent unbounded plaintext retention/reuse.
    let rangeCache = FinderReadRangeCache(maxBytes: 8, maxEntries: 2, ttl: 1)
    let now = Date()
    let key = FinderReadRangeCache.Key(vaultID: "a", objectID: "x", revision: "r", lower: 0, upper: 3)
    let otherVersion = FinderReadRangeCache.Key(vaultID: "a", objectID: "x", revision: "s", lower: 0, upper: 3)
    let otherVaultKey = FinderReadRangeCache.Key(vaultID: "b", objectID: "x", revision: "r", lower: 0, upper: 3)
    await rangeCache.put(Data([1,2,3,4]), key: key, now: now)
    guard await rangeCache.get(key, now: now) == Data([1,2,3,4]),
          await rangeCache.get(otherVersion, now: now) == nil,
          await rangeCache.get(otherVaultKey, now: now) == nil else { throw AdmissionFailure.invalid("Range identity was not isolated") }
    await rangeCache.put(Data([5,6,7,8]), key: otherVersion, now: now.addingTimeInterval(0.1))
    await rangeCache.put(Data([9,0,1,2]), key: otherVaultKey, now: now.addingTimeInterval(0.2))
    guard await rangeCache.get(key, now: now.addingTimeInterval(0.3)) == nil,
          await rangeCache.get(otherVaultKey, now: now.addingTimeInterval(1.3)) == nil else { throw AdmissionFailure.invalid("Range cache limit or TTL not enforced") }
    print("✅ Finder admission: same-file exclusion, cancellation, other-vault concurrency, and generation CAS passed")
}
