import Foundation
import FileProvider
import CloudDriveCore
import Darwin

/// Lightweight system presentation state. Durable sync changes and identity
/// retirement events live in the existing SQLite logs, not duplicated JSON trees.
final class FileProviderStateStore {
    struct Snapshot: Codable { var sequence: UInt64; var versions: [String: Data] }
    struct Container: Codable { var current = Snapshot(sequence: 0, versions: [:]); var history: [Snapshot] = [] }
    struct RetentionDelivery: Codable, Equatable {
        let token: UUID
        let pinned: Bool
        let requestNativeDownload: Bool
    }
    struct State: Codable { var retentionDeliveries: [String: RetentionDelivery]? = nil; var containers: [String: Container] = [:]; var materialized: Set<String> = []; var permanentTrashDeletions: Set<String>? = nil; var presentationBuilds: [String: Int]? = nil; var presentationSignalBuild: Int? = nil; var pendingPolicyRefresh: Set<String>? = nil; var recentPresentationDirectories: [String: Date]? = nil }
    private let url: URL
    init(vaultId: String) { url = CloudDrivePaths.vaultDirectory(for: vaultId).appendingPathComponent("FileProvider/state.json") }

    private func transaction<T>(writeBack: Bool = true, _ body: (inout State) throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let fd = open(url.appendingPathExtension("lock").path, O_CREAT | O_RDWR, 0o600)
        guard fd >= 0 else { throw CocoaError(.fileWriteUnknown) }
        defer { _ = flock(fd, LOCK_UN); close(fd) }
        guard flock(fd, writeBack ? LOCK_EX : LOCK_SH) == 0 else { throw CocoaError(.fileWriteUnknown) }
        var state = State()
        if FileManager.default.fileExists(atPath: url.path) { state = try JSONDecoder().decode(State.self, from: Data(contentsOf: url)) }
        let result = try body(&state)
        if writeBack { try JSONEncoder().encode(state).write(to: url, options: .atomic) }
        return result
    }
    func record(container: String, items: [FileProviderItem]) throws {
        _ = try changes(container: container, from: nil, items: items)
    }
    func changes(container: String, from: NSFileProviderSyncAnchor?, items: [FileProviderItem]) throws -> (updated: [FileProviderItem], deleted: [NSFileProviderItemIdentifier], anchor: NSFileProviderSyncAnchor) {
        try transaction { state in
            var record = state.containers[container] ?? Container()
            let sequence: UInt64
            if let from {
                guard let string = String(data: from.rawValue, encoding: .utf8), string.hasPrefix("v1:"), let parsed = UInt64(string.dropFirst(3)) else { throw NSFileProviderError(.syncAnchorExpired) }
                sequence = parsed
            } else { sequence = record.current.sequence }
            let baseline: Snapshot
            if sequence == record.current.sequence { baseline = record.current }
            else if let old = record.history.first(where: { $0.sequence == sequence }) { baseline = old }
            else if sequence == 0 && record.history.count < 64 { baseline = Snapshot(sequence: 0, versions: [:]) }
            else { throw NSFileProviderError(.syncAnchorExpired) }
            let versions = Dictionary(items.map { ($0.itemIdentifier.rawValue, fingerprint($0)) }, uniquingKeysWith: { _, value in value })
            if versions != record.current.versions {
                record.history.append(record.current)
                record.history = Array(record.history.suffix(64))
                record.current = Snapshot(sequence: record.current.sequence + 1, versions: versions)
                state.containers[container] = record
            }
            let updates = items.filter { baseline.versions[$0.itemIdentifier.rawValue] != versions[$0.itemIdentifier.rawValue] }
            let deleted = baseline.versions.keys.filter { versions[$0] == nil }.map { NSFileProviderItemIdentifier($0) }
            return (updates, deleted, anchor(record.current.sequence))
        }
    }
    private func fingerprint(_ item: FileProviderItem) -> Data {
        var data = item.itemVersion.contentVersion
        data.append(item.itemVersion.metadataVersion)
        data.append(Data("|\(item.filename)|\(item.parentItemIdentifier.rawValue)|\(item.isUploaded)|\(item.isDownloaded)|\(item.isUploading)|\(item.isDownloading)|\(item.downloadProgress)|\(String(describing: item.contentPolicy))|\(item.capabilities.rawValue)|\(item.parentItemIdentifier == .trashContainer)".utf8))
        return data
    }
    private func anchor(_ sequence: UInt64) -> NSFileProviderSyncAnchor { NSFileProviderSyncAnchor(Data("v1:\(sequence)".utf8)) }
    /// REQ001-C.2.1.4（AD-106 R-1）：v2 anchor 发射点——sync_change_log revision MAX 轴持久化
    /// （格式单一源=SyncChangeLogFeed.makeAnchorData；禁倒退不变量由 feed newAnchor=max(after,vaultMax) 保证）。
    func anchorV2(_ revision: Int64) -> NSFileProviderSyncAnchor { NSFileProviderSyncAnchor(SyncChangeLogFeed.makeAnchorData(revision)) }
    // Finder caches capabilities even when the remote revision is unchanged.
    // Expire only the presentation anchor once per container after an upgrade.
    func shouldSignalPresentationUpdate(build: Int) throws -> Bool {
        try transaction { state in
            guard state.presentationSignalBuild != build else { return false }
            state.presentationSignalBuild = build
            return true
        }
    }
    // An optional field keeps previous state files readable. The token keeps
    // late hydration acknowledgments from clearing a newer pin/unpin intent.
    func prepareRetentionDelivery(identifier: String, pinned: Bool, requestNativeDownload: Bool)
        throws -> (current: RetentionDelivery, previous: RetentionDelivery?) {
        try transaction { state in
            let prior = state.retentionDeliveries?[identifier]
            let current = RetentionDelivery(token: UUID(), pinned: pinned,
                requestNativeDownload: pinned && (requestNativeDownload || prior?.requestNativeDownload == true))
            state.retentionDeliveries = (state.retentionDeliveries ?? [:]).merging([identifier: current]) { _, new in new }
            return (current, prior)
        }
    }

    func pendingRetentionDeliveries() throws -> [String: RetentionDelivery] {
        try transaction(writeBack: false) { $0.retentionDeliveries ?? [:] }
    }

    func finishRetentionDelivery(identifier: String, token: UUID, restore: RetentionDelivery? = nil) throws {
        try transaction { state in
            guard state.retentionDeliveries?[identifier]?.token == token else { return }
            state.retentionDeliveries?[identifier] = restore
        }
    }

    func requestPolicyRefresh(container: String) throws {
        try transaction { state in state.pendingPolicyRefresh = (state.pendingPolicyRefresh ?? []).union([container]) }
    }
    func claimPresentationUpdate(container: String, build: Int) throws -> Bool {
        try transaction { state in
            if state.pendingPolicyRefresh?.remove(container) != nil { return true }
            guard state.presentationSignalBuild == build, state.presentationBuilds?[container] != build else { return false }
            state.presentationBuilds = (state.presentationBuilds ?? [:]).merging([container: build]) { _, new in new }
            // Fresh containers have no old Finder presentation to invalidate.
            return state.containers[container] != nil
        }
    }
    func recordPresentationUpdate(container: String, build: Int) throws {
        try transaction { state in
            state.presentationBuilds = (state.presentationBuilds ?? [:]).merging([container: build]) { _, new in new }
            // v2/v3 anchors use the durable sync change log and retirement outbox.
            // A full enumeration needs only a presentation marker, not 64 copies
            // of its directory contents. Compact this visited legacy container;
            // keep unrelated state, materialization and pending policy events.
            state.containers[container] = Container()
        }
    }

    // File Provider can retire an enumerator while the same folder is still
    // visible in Finder. Persist a bounded, expiring access hint, not contents.
    // Only genuine presentation/namespace activity renews a hint; background
    // polling must never turn cold directories into permanently hot ones.
    private static let recentDirectoryLimit = 8
    private static let recentDirectoryLifetime: TimeInterval = 600
    func rememberRecentPresentationDirectory(_ container: String, now: Date = Date()) throws {
        guard !container.isEmpty, container != NSFileProviderItemIdentifier.workingSet.rawValue,
              container != NSFileProviderItemIdentifier.trashContainer.rawValue else { return }
        try transaction { state in
            var recent = (state.recentPresentationDirectories ?? [:]).filter {
                let age = now.timeIntervalSince($0.value)
                return age >= 0 && age < Self.recentDirectoryLifetime
            }
            recent[container] = now
            let newest = recent.sorted { lhs, rhs in
                lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value
            }.prefix(Self.recentDirectoryLimit)
            state.recentPresentationDirectories = Dictionary(uniqueKeysWithValues: newest.map { ($0.key, $0.value) })
        }
    }
    func recentPresentationDirectoryIDs(now: Date = Date()) throws -> [String] {
        try transaction(writeBack: false) { state in
            (state.recentPresentationDirectories ?? [:]).filter {
                let age = now.timeIntervalSince($0.value)
                return age >= 0 && age < Self.recentDirectoryLifetime
            }.sorted { lhs, rhs in
                lhs.value == rhs.value ? lhs.key < rhs.key : lhs.value > rhs.value
            }.prefix(Self.recentDirectoryLimit).map(\.key)
        }
    }

    func rememberPermanentTrashDeletion(_ stableID: String) throws {
        try transaction { state in state.permanentTrashDeletions = (state.permanentTrashDeletions ?? []).union([stableID]) }
    }
    func takePermanentTrashDeletions() throws -> [NSFileProviderItemIdentifier] {
        try transaction { state in
            let ids = (state.permanentTrashDeletions ?? []).sorted().map(NSFileProviderItemIdentifier.init(rawValue:))
            state.permanentTrashDeletions = []
            return ids
        }
    }
    func materializedIds() throws -> Set<String> { try transaction(writeBack: false) { $0.materialized } }
    func setMaterializedIds(_ ids: Set<String>) throws { try transaction { $0.materialized = ids } }
}

final class MaterializedSetObserver: NSObject, NSFileProviderEnumerationObserver {
    private let enumerator: NSFileProviderEnumerator
    private let completion: (Set<String>?) -> Void
    private var ids = Set<String>()
    private var keepAlive: MaterializedSetObserver?
    init(enumerator: NSFileProviderEnumerator, completion: @escaping (Set<String>?) -> Void) { self.enumerator = enumerator; self.completion = completion }
    func start() { keepAlive = self; enumerator.enumerateItems(for: self, startingAt: NSFileProviderPage(NSFileProviderPage.initialPageSortedByName as Data)) }
    func didEnumerate(_ updatedItems: [NSFileProviderItem]) { for item in updatedItems { ids.insert(item.itemIdentifier.rawValue) } }
    func finishEnumerating(upTo nextPage: NSFileProviderPage?) {
        if let nextPage { enumerator.enumerateItems(for: self, startingAt: nextPage) }
        else { completion(ids); enumerator.invalidate(); keepAlive = nil }
    }
    func finishEnumeratingWithError(_ error: Error) { completion(nil); enumerator.invalidate(); keepAlive = nil }
}
