import Foundation
import CloudDriveContracts

/// Exact configuration-only bridge for the public unsigned v0.1.1 release.
/// The old bytes are never persisted; the sanitized records are new objects.
public enum LegacyConfigurationImport {
    public enum Refusal: String, Error {
        case invalidArguments = "invalid-arguments"
        case malformed = "malformed-legacy-config"
        case unsupportedStorage = "unsupported-legacy-storage"
        case duplicateID = "duplicate-legacy-id"
        case targetNotEmpty = "target-not-empty"
        case targetUnavailable = "target-unavailable"
        case ownership = "maintenance-owner-mismatch"
        case activeDomain = "active-file-provider-domain"
        case activeApplication = "active-cloud-drive"
        case transaction = "registry-transaction-failed"
        case encryption = "registry-encryption-failed"
    }

    private struct Record: Decodable {
        let id: String
        let name: String
        let storagePath: String
        let createdAt: Date
        let storageType: StorageType
        let storageConfig: StorageConfiguration?
        let webdavURL: String?
        let webdavUsername: String?
        let isEncrypted: Bool
        let bookmarkData: Data?
        let isAutoMount: Bool?
    }

    public static func readStandardInput() throws -> Data {
        var result = Data()
        let handle = FileHandle.standardInput
        let limit = 16 * 1024 * 1024
        while let chunk = try handle.read(upToCount: min(64 * 1024, limit + 1 - result.count)), !chunk.isEmpty {
            result.append(chunk)
            guard result.count <= limit else { throw Refusal.malformed }
        }
        return result
    }

    private static func validEndpoint(_ text: String) -> Bool {
        guard let url = URLComponents(string: text), let scheme = url.scheme?.lowercased(),
              ["http", "https"].contains(scheme), let host = url.host, !host.isEmpty,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else { return false }
        return true
    }

    public static func plan(_ input: Data) throws -> [VaultInfo] {
        guard input.count <= 16 * 1024 * 1024,
              let raw = try? JSONSerialization.jsonObject(with: input) as? [[String: Any]],
              !raw.isEmpty, raw.count <= 10_000 else { throw Refusal.malformed }
        let accepted = Set(["webdav", "s3", "smb", "ftp", "pan123", "local", "baidupan"])
        let knownFields = Set(["id", "name", "storagePath", "createdAt", "storageType", "storageConfig",
            "webdavURL", "webdavUsername", "isEncrypted", "bookmarkData", "isAutoMount"])
        for entry in raw {
            guard Set(entry.keys).isSubset(of: knownFields) else { throw Refusal.malformed }
            guard let type = entry["storageType"] as? String, accepted.contains(type) else { throw Refusal.unsupportedStorage }
            if let config = entry["storageConfig"], !(config is NSNull) {
                guard let object = config as? [String: Any], object.count == 1,
                      let nested = object[type] as? [String: Any], Set(nested.keys) == ["_0"],
                      nested["_0"] is [String: Any] else { throw Refusal.unsupportedStorage }
            }
        }
        guard let decoded = try? JSONDecoder().decode([Record].self, from: input), decoded.count == raw.count else {
            throw Refusal.malformed
        }
        var ids: Set<String> = []
        var result: [VaultInfo] = []
        for old in decoded {
            // Existing public release creates UUID IDs. Restrict paths/IDs
            // that could escape app-defined registry keys or Finder IDs.
            guard UUID(uuidString: old.id) != nil,
                  !old.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                  !old.storagePath.isEmpty, !old.storagePath.contains("\0"),
                  old.createdAt.timeIntervalSinceReferenceDate.isFinite else { throw Refusal.malformed }
            guard ids.insert(old.id.lowercased()).inserted else { throw Refusal.duplicateID }
            if let url = old.webdavURL, !validEndpoint(url) { throw Refusal.malformed }
            var configuration = old.storageConfig?.withoutSecrets
            if let config = configuration {
                guard config.type == old.storageType else { throw Refusal.unsupportedStorage }
                switch config {
                case .local(var c): c.bookmarkData = nil; configuration = .local(c)
                case .s3(var c):
                    guard validEndpoint(c.endpoint) else { throw Refusal.malformed }
                    c.qualifiedProtocol = nil; configuration = .s3(c)
                case .smb(var c):
                    c.qualifiedProtocol = nil; c.cooperatingNamespace = nil; configuration = .smb(c)
                case .ftp(var c):
                    c.qualifiedProtocol = nil; c.cooperatingNamespace = nil; configuration = .ftp(c)
                case .webdav(let c):
                    guard validEndpoint(c.baseURL) else { throw Refusal.malformed }
                case .baidupan(let c):
                    guard c.authServiceURL.isEmpty || validEndpoint(c.authServiceURL) else { throw Refusal.malformed }
                case .pan123: break
                default: throw Refusal.unsupportedStorage
                }
            } else if old.storageType == .webdav {
                guard let url = old.webdavURL else { throw Refusal.malformed }
                // Convert the legacy URL/username fields to the typed config
                // so first authorization works for both anonymous and
                // authenticated WebDAV without relying on old credentials.
                configuration = .webdav(WebDAVStorageConfig(baseURL: url,
                    username: old.webdavUsername ?? "", password: ""))
            } else if old.storageType == .local {
                guard old.storagePath.hasPrefix("/") else { throw Refusal.malformed }
            } else { throw Refusal.unsupportedStorage }
            result.append(VaultInfo(id: old.id, name: old.name, storagePath: old.storagePath,
                createdAt: old.createdAt, storageType: old.storageType, storageConfig: configuration,
                webdavURL: old.webdavURL, webdavUsername: old.webdavUsername, isMounted: false,
                isEncrypted: old.isEncrypted, isUnlocked: false, bookmarkData: nil, isAutoMount: false))
        }
        return result
    }

    /// Reject all business state in the new target group, including unknown
    /// legacy queues and credential DBs; do not inspect or move their contents.
    /// The maintenance marker is held by the same caller for the whole import.
    public static func requireCleanTarget(at directory: URL) throws {
        let fm = FileManager.default
        guard (try fm.attributesOfItem(atPath: directory.path)[.type]) as? FileAttributeType == .typeDirectory else {
            throw Refusal.targetUnavailable
        }
        let allowed = Set(["upgrade-maintenance-v1.json", "registry.db", "registry.db-wal", "registry.db-shm",
                           "envelope-v2-key.initialized"])
        let contents = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        for url in contents {
            guard allowed.contains(url.lastPathComponent),
                  (try fm.attributesOfItem(atPath: url.path)[.type]) as? FileAttributeType == .typeRegular else {
                throw Refusal.targetNotEmpty
            }
        }
        // No orphan journal can be mistaken for fresh target state.
        if !fm.fileExists(atPath: directory.appendingPathComponent("registry.db").path),
           contents.contains(where: { $0.lastPathComponent.hasPrefix("registry.db-") }) {
            throw Refusal.targetNotEmpty
        }
    }
}
