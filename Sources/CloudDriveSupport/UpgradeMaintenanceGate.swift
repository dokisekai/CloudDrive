import Foundation
import Darwin

/// Shared, fail-closed maintenance marker. No registry/DB singleton is opened.
/// An installer owns the marker by UUID and live PID. Existing operations may
/// finish durably; all new operation admissions are refused until its release.
/// The installer must still prove process quiescence and clean queues.
public enum UpgradeMaintenanceGate {
    private static let groupID = "5M96Q46T25.group.net.aabg.CloudDrive"
    private static let markerName = "upgrade-maintenance-v1.json"

    private struct Marker: Codable {
        let protocolVersion: Int
        let token: String
        let ownerPID: Int32
        let createdAt: Date
    }

    public enum GateError: Error, LocalizedError {
        case unavailable, invalidOwner, alreadyActive, invalidMarker, ownerStillRunning, ownershipMismatch, io
        public var errorDescription: String? {
            switch self {
            case .unavailable: return "Upgrade maintenance container unavailable"
            case .invalidOwner: return "Invalid maintenance owner"
            case .alreadyActive: return "An upgrade may already be in progress"
            case .invalidMarker: return "Invalid or unreadable upgrade marker; maintenance remains active"
            case .ownerStillRunning: return "Upgrade owner is still running; maintenance remains active"
            case .ownershipMismatch: return "Upgrade maintenance ownership mismatch"
            case .io: return "Upgrade maintenance marker I/O failed"
            }
        }
    }

    private static let markerURL: URL? = {
        guard ProcessInfo.processInfo.processName != "CloudDriveTestsRunner",
              let container = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: groupID) else { return nil }
        return container.appendingPathComponent(".CloudDrive", isDirectory: true)
            .appendingPathComponent(markerName)
    }()

    /// Check presence only. An invalid or unreadable marker is never treated as
    /// inactive. Absence in a fresh installation is normal.
    public static var isActive: Bool {
        guard let url = markerURL else { return false }
        return isActive(at: url)
    }

    /// The extension has stored properties which initialize DB/sync services.
    /// Call before the first such initialization; fileproviderd may retry
    /// normally once maintenance ends.
    public static func exitIfActive() {
        if isActive { Darwin.exit(75) }
    }

    public static func isActive(at url: URL) -> Bool {
        var st = stat()
        if lstat(url.path, &st) == 0 { return true }
        return errno != ENOENT
    }

    public static func acquire(token: String, ownerPID: Int32) throws {
        guard let url = markerURL else { throw GateError.unavailable }
        // A first-install legacy importer may not have initialized .CloudDrive.
        // Create only this exact private App Group directory, never a fallback
        // location or intermediate hierarchy. Existing/ordinary upgrades have
        // already passed the read-only registry preflight.
        let root = url.deletingLastPathComponent()
        var rootStat = stat()
        if lstat(root.path, &rootStat) != 0 {
            guard errno == ENOENT else { throw GateError.unavailable }
            var parentStat = stat()
            guard lstat(root.deletingLastPathComponent().path, &parentStat) == 0,
                  (parentStat.st_mode & S_IFMT) == S_IFDIR else { throw GateError.unavailable }
            do {
                try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
            } catch {
                // A concurrent creator may have created the same safe directory.
                guard lstat(root.path, &rootStat) == 0, (rootStat.st_mode & S_IFMT) == S_IFDIR,
                      rootStat.st_uid == getuid() else { throw GateError.unavailable }
            }
        }
        try acquire(at: url, token: token, ownerPID: ownerPID)
    }

    /// Only the process that holds the exact marker may request a protected
    /// import or upgrade mutation. Merely having a marker present is insufficient.
    public static func isOwned(token: String, ownerPID: Int32) -> Bool {
        guard let url = markerURL else { return false }
        return isOwned(at: url, token: token, ownerPID: ownerPID)
    }

    // A sandboxed app cannot signal its installer shell, even when both
    // have the same UID: kill(pid, 0) returns EPERM on a real live owner.
    // Query the public short BSD process record instead. Require a genuine
    // live PID belonging to this account; missing/unreadable/foreign owners
    // fail closed. Recovery still requires ESRCH and never treats EPERM as
    // a dead process.
    private static func isLiveOwnProcess(_ pid: Int32) -> Bool {
        guard pid > 1 else { return false }
        var info = proc_bsdshortinfo()
        let expected = Int32(MemoryLayout<proc_bsdshortinfo>.size)
        let result = proc_pidinfo(pid, PROC_PIDT_SHORTBSDINFO, 0, &info, expected)
        return result == expected && info.pbsi_pid == UInt32(pid) && info.pbsi_uid == getuid()
    }

    public static func isOwned(at url: URL, token: String, ownerPID: Int32) -> Bool {
        guard isLiveOwnProcess(ownerPID), let marker = try? read(at: url) else { return false }
        return marker.token == token && marker.ownerPID == ownerPID
    }

    public static func release(token: String, ownerPID: Int32) throws {
        guard let url = markerURL else { throw GateError.unavailable }
        try release(at: url, token: token, ownerPID: ownerPID)
    }

    /// A stale marker is never released automatically. A separately authorized
    /// recovery command must first verify the installed app and read-only data
    /// health, and only then release an abandoned owner.
    public static func recoverAbandoned() throws {
        guard let url = markerURL else { throw GateError.unavailable }
        try recoverAbandoned(at: url)
    }

    public static func acquire(at url: URL, token: String, ownerPID: Int32) throws {
        guard UUID(uuidString: token) != nil, isLiveOwnProcess(ownerPID) else {
            throw GateError.invalidOwner
        }
        let parent = url.deletingLastPathComponent()
        var st = stat()
        guard lstat(parent.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFDIR else {
            throw GateError.unavailable
        }
        // Create fully written, owner-only file then atomically link at the
        // fixed name; a partial write can never look like a released lock.
        let pending = parent.appendingPathComponent(".upgrade-marker-" + UUID().uuidString)
        let fd = open(pending.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw GateError.io }
        defer { _ = unlink(pending.path) }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        do {
            let data = try JSONEncoder().encode(Marker(protocolVersion: 1, token: token, ownerPID: ownerPID, createdAt: Date()))
            try handle.write(contentsOf: data)
            try handle.synchronize()
            try handle.close()
        } catch {
            try? handle.close()
            throw GateError.io
        }
        if link(pending.path, url.path) != 0 {
            throw errno == EEXIST ? GateError.alreadyActive : GateError.io
        }
    }

    public static func release(at url: URL, token: String, ownerPID: Int32) throws {
        let marker = try read(at: url)
        guard marker.token == token, marker.ownerPID == ownerPID else { throw GateError.ownershipMismatch }
        guard isLiveOwnProcess(ownerPID) else { throw GateError.invalidOwner }
        guard unlink(url.path) == 0 else { throw GateError.io }
    }

    public static func recoverAbandoned(at url: URL) throws {
        let marker = try read(at: url)
        guard kill(marker.ownerPID, 0) != 0, errno == ESRCH else { throw GateError.ownerStillRunning }
        guard unlink(url.path) == 0 else { throw GateError.io }
    }

    private static func read(at url: URL) throws -> Marker {
        var st = stat()
        guard lstat(url.path, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_uid == getuid(), st.st_size > 0, st.st_size <= 4096 else { throw GateError.invalidMarker }
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw GateError.invalidMarker }
        let handle = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? handle.close() }
        guard let data = try? handle.read(upToCount: 4097), data.count <= 4096,
              let marker = try? JSONDecoder().decode(Marker.self, from: data),
              marker.protocolVersion == 1, UUID(uuidString: marker.token) != nil, marker.ownerPID > 1 else {
            throw GateError.invalidMarker
        }
        return marker
    }
}
