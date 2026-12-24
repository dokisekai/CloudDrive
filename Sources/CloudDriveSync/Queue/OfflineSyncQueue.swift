import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDrivePersistence

/// High-performance SQLite-backed durable operation queue.
/// Each mutation executes an ACID row transaction with WAL concurrency,
/// completely avoiding full-file JSON serialization and write amplification.
public final class OfflineSyncQueue: @unchecked Sendable {
    let conn: SQLiteConnection
    let queueURL: URL
    let dbURL: URL
    let migrationLock = NSLock()
    var hasCheckedMigration = false
    var schemaError: Error?

    /// Remote-confirmed operations whose first durable receipt is still being
    /// written. This process-local guard closes reset/unlock races; the receipt
    /// itself remains in SyncService so replay uses the original QueueResult.
    let confirmedCompletionLock = NSLock()
    var volatileConfirmedCompletionIDs: Set<String> = []

    public var persistenceURL: URL { dbURL }

    init(diagnosticCopy: URL) throws {
        queueURL = diagnosticCopy
        dbURL = diagnosticCopy
        conn = SQLiteConnection(dbPath: diagnosticCopy)
        try conn.openExisting(readOnly: true)
        hasCheckedMigration = true
    }

    public init(queueURL: URL = CloudDrivePaths.sharedDirectory.appendingPathComponent("sync_queue.json")) {
        self.queueURL = queueURL
        if queueURL.pathExtension == "db" {
            self.dbURL = queueURL
        } else {
            self.dbURL = queueURL.deletingPathExtension().appendingPathExtension("db")
        }
        self.conn = SQLiteConnection(dbPath: dbURL)
        ensureSchema()
    }



}
