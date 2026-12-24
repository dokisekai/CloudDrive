import Foundation
import CloudDrivePersistence
import CloudDriveSupport
import CloudDriveSystem

/// Only the process that owns a transfer writes its snapshot. No queue state or
/// credentials are involved, and Darwin notifications carry no file information.
final class TransferSnapshotDatabase {
    private let connection: SQLiteConnection
    private var prepared = false
    static let lifetime: TimeInterval = 30

    init(url: URL) { connection = SQLiteConnection(dbPath: url) }

    private func statement(_ sql: String) throws -> SQLiteStatement {
        if !prepared {
            try connection.execute(sql: """
                CREATE TABLE IF NOT EXISTS live_progress(
                    owner TEXT PRIMARY KEY, updated REAL NOT NULL, envelope TEXT NOT NULL
                );
                """)
            prepared = true
        }
        return try SQLiteStatement(db: connection.getHandle(), sql: sql)
    }

    func replace(owner: String, items: [ActiveTransferInfo], now: Date) throws {
        let write: SQLiteStatement
        if items.isEmpty {
            write = try statement("DELETE FROM live_progress WHERE owner=?")
        } else {
            guard let encrypted = SecureEnvelope.encrypt(try JSONEncoder().encode(items)) else {
                throw SyncError.operationFailed("Transfer snapshot encryption unavailable")
            }
            write = try statement("INSERT OR REPLACE INTO live_progress VALUES(?,?,?)")
            write.bindDouble(now.timeIntervalSince1970, at: 2)
            write.bindText(encrypted.base64EncodedString(), at: 3)
        }
        write.bindText(owner, at: 1)
        guard write.step() == SQLiteStatement.doneCode else {
            throw SyncError.operationFailed("Cannot save transfer snapshot")
        }
    }

    func read(excluding owner: String, now: Date) throws -> [ActiveTransferInfo] {
        let oldest = now.timeIntervalSince1970 - Self.lifetime
        let cleanup = try statement("DELETE FROM live_progress WHERE updated < ? OR updated > ?")
        cleanup.bindDouble(oldest, at: 1)
        cleanup.bindDouble(now.timeIntervalSince1970 + Self.lifetime, at: 2)
        _ = cleanup.step()
        let rows = try statement("SELECT envelope FROM live_progress WHERE owner <> ? AND updated >= ?")
        rows.bindText(owner, at: 1)
        rows.bindDouble(oldest, at: 2)
        var result: [ActiveTransferInfo] = []
        while true {
            switch rows.step() {
            case SQLiteStatement.rowCode:
                guard let encrypted = Data(base64Encoded: rows.columnText(at: 0)),
                      let data = SecureEnvelope.decrypt(encrypted),
                      let items = try? JSONDecoder().decode([ActiveTransferInfo].self, from: data) else { continue }
                result += items
            case SQLiteStatement.doneCode: return result
            default: throw SyncError.operationFailed("Cannot read transfer snapshot")
            }
        }
    }
}

public final class LiveTransferStore: @unchecked Sendable {
    public static let shared = LiveTransferStore()
    private static let event = "net.aabg.CloudDrive.liveTransferChanged"
    private let owner = UUID().uuidString
    private let io = DispatchQueue(label: "net.aabg.CloudDrive.liveTransfer", qos: .utility)
    private lazy var database = TransferSnapshotDatabase(
        url: CloudDrivePaths.sharedDirectory.appendingPathComponent("live_transfers.db"))
    private var scheduled = false
    private var heartbeat: DispatchWorkItem?
    private var expiry: DispatchWorkItem?
    private var observer: UUID?
    private let cacheLock = NSLock()
    private var remote: [ActiveTransferInfo] = []
    private var observationRequested = false
    private init() {}

    // Called under the publisher lock. Always take the snapshot asynchronously.
    func changed() {
        io.async {
            guard !self.scheduled else { return }
            self.scheduled = true
            self.io.asyncAfter(deadline: .now() + 0.25) {
                self.scheduled = false
                self.flush()
            }
        }
    }

    private func flush() {
        heartbeat?.cancel()
        let items = FileProgressPublisher.shared.getActiveTransfers()
        do {
            try database.replace(owner: owner, items: items, now: Date())
            DarwinEventNotifier.post(Self.event)
        } catch {
            Logger.shared.warning(.sync, "Cannot publish encrypted transfer progress")
        }
        guard !items.isEmpty else { return }
        let work = DispatchWorkItem { [weak self] in self?.flush() }
        heartbeat = work
        io.asyncAfter(deadline: .now() + 10, execute: work)
    }

    // Both the app and Finder presentation may consume the small cached snapshot.
    // A large directory enumeration must not schedule one IO task per pending file.
    private func ensureObservation() {
        let needed = cacheLock.withLock {
            if observationRequested { return false }
            observationRequested = true
            return true
        }
        guard needed else { return }
        io.async {
            self.observer = DarwinEventNotifier.observe(Self.event) { [weak self] in
                guard let self else { return }
                self.io.async { self.reload() }
            }
            self.reload()
        }
    }

    public func getActiveTransfers() -> [ActiveTransferInfo] {
        ensureObservation()
        let local = FileProgressPublisher.shared.getActiveTransfers()
        return (local + cacheLock.withLock { remote }).sorted { $0.startedAt < $1.startedAt }
    }

    /// Candidates only: callers must prove current durable operation identity.
    /// The in-memory list is bounded by actual concurrent transfers, not queue size.
    func activeUploadOperationIDs(vaultId: String, fileId: String) -> Set<String> {
        ensureObservation()
        let candidates = FileProgressPublisher.shared.getActiveTransfers() + cacheLock.withLock { remote }
        return Set(candidates.compactMap { transfer in
            guard transfer.vaultId == vaultId, transfer.fileId == fileId,
                  transfer.kind == .uploading, !transfer.isPaused else { return nil }
            return transfer.operationId
        })
    }

    private func reload() {
        expiry?.cancel()
        let items: [ActiveTransferInfo]
        do {
            items = try database.read(excluding: owner, now: Date())
        } catch {
            Logger.shared.warning(.sync, "Cannot read encrypted transfer progress")
            scheduleReload(after: 5)
            return
        }
        if !items.isEmpty { scheduleReload(after: 5) }
        let changed = cacheLock.withLock {
            guard items != remote else { return false }
            remote = items
            return true
        }
        if changed {
            DispatchQueue.main.async {
                NotificationCenter.default.post(name: FileProgressPublisher.transferDidUpdateNotification, object: nil)
            }
        }
    }

    private func scheduleReload(after delay: TimeInterval) {
        let work = DispatchWorkItem { [weak self] in self?.reload() }
        expiry = work
        io.asyncAfter(deadline: .now() + delay, execute: work)
    }
}

/// One attempt per sync operation or Finder request. A retry can never finish
/// another attempt, including concurrent reads of the same file.
public final class LiveTransfer: @unchecked Sendable {
    private let key = UUID().uuidString
    private let presentationVault: String?
    private let presentationAncestors: [String]
    private let presentationObject: String
    private let presentationStableId: String?
    private let presentationAncestorOwners: [String: String]
    private let finishLock = NSLock()
    private var finished = false
    public init(fileId: String, fileName: String, relativePath: String? = nil,
                vaultId: String?, totalBytes: Int64, kind: Progress.FileOperationKind,
                operationId: String? = nil, stableId: String? = nil) {
        let manager = vaultId.flatMap { SyncManager.existingForDiagnostics($0) }
        let ancestors = manager?.transferAncestorIDs(fileId: fileId) ?? []
        presentationVault = stableId == nil ? nil : vaultId
        presentationAncestors = ancestors
        presentationObject = fileId
        presentationStableId = stableId
        presentationAncestorOwners = vaultId.map { vault in
            Dictionary(uniqueKeysWithValues: ancestors.compactMap { id in
                FileProviderSync.shared.currentStableIdentifier(vaultId: vault, internalId: id).map { (id, $0) }
            })
        } ?? [:]
        FileProgressPublisher.shared.startProgress(
            fileId: key, fileName: fileName, relativePath: relativePath, vaultId: vaultId,
            totalBytes: totalBytes, kind: kind, sourceFileId: fileId, operationId: operationId,
            stableId: stableId, publishNative: false, onChange: { LiveTransferStore.shared.changed() })
        if let vaultId, let stableId {
            // Do not block create/fetch, a worker, or a namespace lease on Finder.
            // OS URL lookup may complete after the transport; binding is attempt-scoped.
            let attemptKey = key
            Task {
                if let urls = await FileProviderSync.shared.resolveNativeTransferURLs(vaultId: vaultId,
                    internalId: fileId, stableId: stableId) {
                    if kind == .uploading {
                        guard let manager, let metadata = try? manager.getMetadataPersistent(fileId: fileId),
                              manager.isCurrentUploadActiveForPresentation(metadata: metadata, stableId: stableId) else { return }
                    }
                    if FileProgressPublisher.shared.bindNativeProgress(fileId: attemptKey,
                        fileURL: urls.file, mountRootURL: urls.root, publishFile: operationId != nil) {
                        Logger.shared.info(.sync, "Finder native transfer progress bound: kind=\(kind.rawValue) ancestorCount=\(ancestors.count)")
                    }
                }
            }
            signalPresentation()
        }
    }

    private func signalPresentation() {
        guard let vault = presentationVault else { return }
        let ancestors = presentationAncestors
        let ancestorOwners = presentationAncestorOwners
        let object = presentationObject
        let stableId = presentationStableId
        Task {
            // Allow the encrypted cross-process snapshot to flush first.
            try? await Task.sleep(nanoseconds: 350_000_000)
            guard let manager = SyncManager.existingForDiagnostics(vault) else { return }
            var ids = Set(ancestorOwners.compactMap { id, owner in
                FileProviderSync.shared.currentStableIdentifier(vaultId: vault, internalId: id) == owner ? id : nil
            })
            // A stale attempt cannot publish an update for a reused slot.
            if let stableId, FileProviderSync.shared.currentStableIdentifier(vaultId: vault, internalId: object) == stableId {
                ids.insert(object)
                ids.formUnion(manager.transferAncestorIDs(fileId: object))
            }
            do {
                // Merely signalling an enumerator is not enough: the durable
                // v2 revision feed would return no update for a live status-only
                // transition. Add bounded presentation events, not WAL writes.
                _ = try manager.recordFinderPresentationChanges(objectIds: ids)
            } catch {
                Logger.shared.warning(.sync, "Cannot record live Finder presentation transition")
            }
            await FileProviderSync.shared.signalTransferPresentation(vaultId: vault, ancestorIds: ancestors + Array(ids.filter { $0 != object }))
        }
    }

    public func update(_ bytes: Int64) {
        FileProgressPublisher.shared.updateProgress(fileId: key, completedBytes: bytes)
    }

    public func finish(succeeded: Bool) {
        let first = finishLock.withLock { if finished { return false }; finished = true; return true }
        guard first else { return }
        FileProgressPublisher.shared.finishProgress(fileId: key, succeeded: succeeded && !Task.isCancelled)
        signalPresentation()
    }

    deinit { finish(succeeded: false) }
}

// The live producer reports WAL identity but the App presents a legacy queue
// snapshot. Resolve through the durable same-vault link, never by file path.
public extension SyncManager {
    func transferQueueItemId(for operationId: String) -> String? {
        try? queue.legacyItemId(forWALOperation: operationId)
    }
}
