import Foundation
import CryptoKit
import Darwin
import CloudDriveContracts
import CloudDriveSecurity
import CloudDriveSupport

/// Stable provider-issued identifiers, never a display name, e-mail address,
/// mutable folder path or an assumed "root" alias. The root descriptor binds
/// the account's actual storage namespace to its stable root item.
public struct CloudOAuthAccountIdentity: Sendable, Equatable {
    public let provider: CloudOAuthProvider
    public let clientID: String
    public let accountID: String
    public let rootNamespaceID: String
    public let rootItemID: String

    public init(provider: CloudOAuthProvider, clientID: String, accountID: String,
                rootNamespaceID: String, rootItemID: String) throws {
        let fields = [clientID, accountID, rootNamespaceID, rootItemID]
        guard fields.allSatisfy(Self.isValidIdentifier) else {
            throw CloudOAuthAccountStoreError.invalidIdentity
        }
        self.provider = provider
        self.clientID = clientID
        self.accountID = accountID
        self.rootNamespaceID = rootNamespaceID
        self.rootItemID = rootItemID
    }

    private static func isValidIdentifier(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 4096 &&
        value.utf8.elementsEqual(value.trimmingCharacters(in: .whitespacesAndNewlines).utf8) &&
        !value.unicodeScalars.contains(where: { CharacterSet.controlCharacters.contains($0) })
    }

    /// The row/lock key covers the exact account, provider and application.
    /// Root changes must be detected by validating the encrypted payload rather
    /// than silently creating a second credential row for the same account.
    public var accountKey: String {
        var input = Data("CloudDrive OAuth account v1:".utf8)
        for field in [provider.rawValue, clientID, accountID] {
            input.append(contentsOf: String(field.utf8.count).utf8)
            input.append(0x3a)
            input.append(contentsOf: field.utf8)
        }
        return "cloud-oauth-v1-" + SHA256.hash(data: input).map { String(format: "%02x", $0) }.joined()
    }

    /// Swift String equality permits canonical Unicode equivalence. Provider
    /// identifiers are opaque, so compare their exact UTF-8 byte sequences.
    public static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.provider == rhs.provider &&
        lhs.clientID.utf8.elementsEqual(rhs.clientID.utf8) &&
        lhs.accountID.utf8.elementsEqual(rhs.accountID.utf8) &&
        lhs.rootNamespaceID.utf8.elementsEqual(rhs.rootNamespaceID.utf8) &&
        lhs.rootItemID.utf8.elementsEqual(rhs.rootItemID.utf8)
    }
}

/// The caller must independently retrieve and verify the account/root IDs
/// through the provider with this access token. Copying the prior identity
/// into this result without a fresh proof defeats the authorization boundary.
public struct CloudOAuthVerifiedAuthorization: Sendable {
    public let identity: CloudOAuthAccountIdentity
    public let tokens: CloudOAuthTokens

    public init(identity: CloudOAuthAccountIdentity, tokens: CloudOAuthTokens) {
        self.identity = identity
        self.tokens = tokens
    }
}

public enum CloudOAuthAccountStoreError: Error, LocalizedError, Equatable, Sendable {
    case invalidIdentity
    case identityMismatch
    case invalidAuthorization
    case missingAuthorization
    case alreadyAuthorized
    case reauthorizationRequired
    case storageUnavailable
    case lockBusy

    public var errorDescription: String? {
        switch self {
        case .invalidIdentity: return "Invalid cloud account identity"
        case .identityMismatch: return "Cloud account or storage root identity changed"
        case .invalidAuthorization: return "Invalid cloud authorization"
        case .missingAuthorization: return "Cloud account authorization is missing"
        case .alreadyAuthorized: return "Cloud account already has an authorization record"
        case .reauthorizationRequired: return "Cloud account requires authorization again"
        case .storageUnavailable: return "Protected cloud authorization storage is unavailable"
        case .lockBusy: return "Cloud account authorization is busy"
        }
    }
}

/// Encrypted account credential persistence shared by the signed host and
/// extension. A per-account durable inode serializes participating processes.
/// The database contains all account IDs and tokens only inside its encrypted
/// value; only a digest of the account identity is visible as a row/lock key.
///
/// This is infrastructure, not provider qualification. An SDK that does not
/// expose a refresh token (e.g. MSAL) needs its own approved token broker.
public final class CloudOAuthAccountStore: Sendable {
    public typealias RefreshExchange = @Sendable (CloudOAuthAccountIdentity, String) async throws -> CloudOAuthVerifiedAuthorization
    public typealias ReauthorizationExchange = @Sendable (CloudOAuthAccountIdentity) async throws -> CloudOAuthVerifiedAuthorization

    /// Test-only injection lets regressions use an isolated encrypted DB and
    /// inject persistence failures, without opening the real App Group DB.
    struct Backend: Sendable {
        let get: @Sendable (String) throws -> String?
        let set: @Sendable (String, String) throws -> Void
    }

    private let backend: Backend
    private let lockDirectory: URL
    private let waitNanoseconds: UInt64

    public convenience init() throws {
        // Do not use CloudDrivePaths.sharedDirectory's sandbox fallback: host
        // and extension might otherwise use different credential/lock files.
        guard let shared = CloudDrivePaths.appGroupSharedDirectory else {
            throw CloudOAuthAccountStoreError.storageUnavailable
        }
        let database = CredentialsDB.shared
        try self.init(
            backend: Backend(get: { try database.get($0) }, set: { try database.set($0, $1) }),
            lockDirectory: shared.appendingPathComponent("OAuthAccountLocks", isDirectory: true))
    }

    init(backend: Backend, lockDirectory: URL, lockWaitSeconds: TimeInterval = 15) throws {
        guard lockDirectory.isFileURL, lockWaitSeconds.isFinite,
              lockWaitSeconds >= 0, lockWaitSeconds <= 120 else {
            throw CloudOAuthAccountStoreError.storageUnavailable
        }
        self.backend = backend
        self.lockDirectory = lockDirectory
        self.waitNanoseconds = UInt64(lockWaitSeconds * 1_000_000_000)
    }

    private struct IdentityRecord: Codable {
        let provider: String
        let clientID: String
        let accountID: String
        let rootNamespaceID: String
        let rootItemID: String

        init(_ identity: CloudOAuthAccountIdentity) {
            provider = identity.provider.rawValue
            clientID = identity.clientID
            accountID = identity.accountID
            rootNamespaceID = identity.rootNamespaceID
            rootItemID = identity.rootItemID
        }

        func validated() throws -> CloudOAuthAccountIdentity {
            guard let provider = CloudOAuthProvider(rawValue: provider) else {
                throw CloudOAuthAccountStoreError.invalidIdentity
            }
            return try CloudOAuthAccountIdentity(provider: provider, clientID: clientID,
                accountID: accountID, rootNamespaceID: rootNamespaceID, rootItemID: rootItemID)
        }
    }

    private enum Phase: String, Codable {
        case active
        // Persist BEFORE dispatching a refresh or reauthorization. This sealed,
        // token-free record survives process termination and prevents replay of
        // a refresh token whose rotation outcome is unknown.
        case refreshPending
        case reauthorizationRequired
    }

    private struct Record: Codable {
        let version: Int
        let identity: IdentityRecord
        let phase: Phase
        let accessToken: String?
        let refreshToken: String?
        let expiresAt: Date?

        init(identity: CloudOAuthAccountIdentity, phase: Phase, tokens: CloudOAuthTokens? = nil) {
            version = 1
            self.identity = IdentityRecord(identity)
            self.phase = phase
            accessToken = phase == .active ? tokens?.accessToken : nil
            refreshToken = phase == .active ? tokens?.refreshToken : nil
            expiresAt = phase == .active ? tokens?.expiresAt : nil
        }

        var tokens: CloudOAuthTokens? {
            guard phase == .active, let accessToken, let refreshToken, let expiresAt else { return nil }
            return CloudOAuthTokens(accessToken: accessToken, refreshToken: refreshToken, expiresAt: expiresAt)
        }
    }

    private static func validToken(_ value: String) -> Bool {
        !value.isEmpty && value.utf8.count <= 128 * 1024 &&
        value.utf8.allSatisfy { $0 >= 0x21 && $0 <= 0x7e }
    }

    private static func activeTokens(_ tokens: CloudOAuthTokens, previousRefresh: String? = nil,
                                     requireFresh: Bool) throws -> CloudOAuthTokens {
        let expiration = tokens.expiresAt
        guard validToken(tokens.accessToken), let refresh = tokens.refreshToken ?? previousRefresh,
              validToken(refresh), expiration.timeIntervalSinceReferenceDate.isFinite,
              !requireFresh || expiration.timeIntervalSinceNow > 60 else {
            throw CloudOAuthAccountStoreError.invalidAuthorization
        }
        return CloudOAuthTokens(accessToken: tokens.accessToken, refreshToken: refresh, expiresAt: expiration)
    }

    private func read(_ identity: CloudOAuthAccountIdentity) throws -> Record? {
        let encoded: String?
        do { encoded = try backend.get(identity.accountKey) }
        catch { throw CloudOAuthAccountStoreError.storageUnavailable }
        guard let encoded else { return nil }
        guard encoded.utf8.count <= 1024 * 1024,
              let record = try? JSONDecoder().decode(Record.self, from: Data(encoded.utf8)),
              record.version == 1, let recorded = try? record.identity.validated() else {
            throw CloudOAuthAccountStoreError.storageUnavailable
        }
        guard recorded == identity else { throw CloudOAuthAccountStoreError.identityMismatch }
        if record.phase == .active {
            guard let tokens = record.tokens, (try? Self.activeTokens(tokens, requireFresh: false)) != nil else {
                throw CloudOAuthAccountStoreError.storageUnavailable
            }
        } else if record.accessToken != nil || record.refreshToken != nil || record.expiresAt != nil {
            throw CloudOAuthAccountStoreError.storageUnavailable
        }
        return record
    }

    private func persist(_ record: Record, for identity: CloudOAuthAccountIdentity) throws {
        let encoded: String
        do {
            encoded = String(decoding: try JSONEncoder().encode(record), as: UTF8.self)
            try backend.set(identity.accountKey, encoded)
            // Confirm the exact write through the encrypted channel while the
            // account lock is still held. No new token is returned on failure.
            guard let actual = try backend.get(identity.accountKey),
                  actual.utf8.elementsEqual(encoded.utf8) else {
                throw CloudOAuthAccountStoreError.storageUnavailable
            }
        } catch {
            throw CloudOAuthAccountStoreError.storageUnavailable
        }
    }

    /// First enrollment is create-only. For an existing account, including a
    /// revoked/pending record, use reauthorizeExisting with the *expected*
    /// identity from the existing connection.
    public func installAuthorization(expected: CloudOAuthAccountIdentity,
                                     verified: CloudOAuthVerifiedAuthorization) async throws {
        guard verified.identity == expected else { throw CloudOAuthAccountStoreError.identityMismatch }
        let tokens = try Self.activeTokens(verified.tokens, requireFresh: true)
        let lease = try await acquire(for: expected)
        defer { lease.release() }
        try Task.checkCancellation()
        guard try read(expected) == nil else { throw CloudOAuthAccountStoreError.alreadyAuthorized }
        try persist(Record(identity: expected, phase: .active, tokens: tokens), for: expected)
    }

    /// Reauthorization must prove exactly the previously selected account and
    /// root, not merely a successful OAuth login. Hold the per-account lock
    /// across the exchange so an old background refresh cannot race this grant.
    public func reauthorizeExisting(expected: CloudOAuthAccountIdentity,
                                    authorize: ReauthorizationExchange) async throws {
        let lease = try await acquire(for: expected)
        defer { lease.release() }
        try Task.checkCancellation()
        guard try read(expected) != nil else { throw CloudOAuthAccountStoreError.missingAuthorization }
        try persist(Record(identity: expected, phase: .refreshPending), for: expected)
        let verified: CloudOAuthVerifiedAuthorization
        do {
            try Task.checkCancellation()
            verified = try await authorize(expected)
        } catch {
            try finishRejectedExchange(error, identity: expected)
        }
        guard verified.identity == expected else {
            try requireReauthorization(expected)
            throw CloudOAuthAccountStoreError.identityMismatch
        }
        let next: CloudOAuthTokens
        do { next = try Self.activeTokens(verified.tokens, requireFresh: true) }
        catch {
            try requireReauthorization(expected)
            throw CloudOAuthAccountStoreError.invalidAuthorization
        }
        // A successful exchange may have changed the provider grant even when
        // cancellation raced its response. Persist the validated result first.
        try persist(Record(identity: expected, phase: .active, tokens: next), for: expected)
        try Task.checkCancellation()
    }

    /// Return a sufficiently fresh token, or exclusively refresh using the
    /// injected provider's exchange + identity-proof adapter. The closure must
    /// implement its own bounded request timeout and avoid logging credentials.
    public func accessToken(for identity: CloudOAuthAccountIdentity,
                            rejectedAccessToken: String? = nil,
                            refresh: RefreshExchange) async throws -> String {
        let lease = try await acquire(for: identity)
        defer { lease.release() }
        try Task.checkCancellation()
        guard let record = try read(identity) else { throw CloudOAuthAccountStoreError.missingAuthorization }
        guard record.phase == .active, let current = record.tokens, let previous = current.refreshToken else {
            throw CloudOAuthAccountStoreError.reauthorizationRequired
        }
        // A provider can reject an access token before its advertised expiry.
        // Refresh only if the rejected generation is still current; another
        // process may already have rotated it while this request was in flight.
        let rejectedCurrent = rejectedAccessToken.map { current.accessToken.utf8.elementsEqual($0.utf8) } ?? false
        if current.expiresAt.timeIntervalSinceNow > 60 && !rejectedCurrent { return current.accessToken }

        // Clear the old durable token before dispatch. If the process stops,
        // a timeout occurs, or persistence of a rotated token fails, another
        // process sees the tombstone and will not replay a possibly spent token.
        try persist(Record(identity: identity, phase: .refreshPending), for: identity)
        let verified: CloudOAuthVerifiedAuthorization
        do {
            try Task.checkCancellation()
            verified = try await refresh(identity, previous)
        } catch {
            try finishRejectedExchange(error, identity: identity)
        }
        guard verified.identity == identity else {
            try requireReauthorization(identity)
            throw CloudOAuthAccountStoreError.identityMismatch
        }
        let next: CloudOAuthTokens
        do { next = try Self.activeTokens(verified.tokens, previousRefresh: previous, requireFresh: true) }
        catch {
            try requireReauthorization(identity)
            throw CloudOAuthAccountStoreError.invalidAuthorization
        }
        // Providers may omit a new refresh token when there is no rotation.
        // If they supply one, persist it together with the access token and
        // expiry before allowing any caller to use the new access token.
        try persist(Record(identity: identity, phase: .active, tokens: next), for: identity)
        try Task.checkCancellation()
        return next.accessToken
    }

    private func requireReauthorization(_ identity: CloudOAuthAccountIdentity) throws {
        try persist(Record(identity: identity, phase: .reauthorizationRequired), for: identity)
    }

    private func finishRejectedExchange(_ error: Error, identity: CloudOAuthAccountIdentity) throws -> Never {
        // A definitive invalid_grant, uncertain transport failure or cancellation
        // may leave the prior token unusable. No automatic retry from this
        // record, and never propagate arbitrary endpoint error descriptions.
        try requireReauthorization(identity)
        if Task.isCancelled || error is CancellationError { throw CancellationError() }
        throw CloudOAuthAccountStoreError.reauthorizationRequired
    }

    private final class Lease: @unchecked Sendable {
        private let fd: Int32
        private var released = false
        init(_ fd: Int32) { self.fd = fd }
        func release() {
            guard !released else { return }
            released = true
            _ = flock(fd, LOCK_UN)
            close(fd)
        }
        deinit { release() }
    }

    private func acquire(for identity: CloudOAuthAccountIdentity) async throws -> Lease {
        try Task.checkCancellation()
        do {
            try FileManager.default.createDirectory(at: lockDirectory, withIntermediateDirectories: true,
                                                    attributes: [.posixPermissions: 0o700])
        } catch {
            throw CloudOAuthAccountStoreError.storageUnavailable
        }
        let directory = open(lockDirectory.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        guard directory >= 0 else { throw CloudOAuthAccountStoreError.storageUnavailable }
        defer { close(directory) }
        var dirInfo = stat()
        guard fstat(directory, &dirInfo) == 0, (dirInfo.st_mode & S_IFMT) == S_IFDIR,
              dirInfo.st_uid == getuid(), dirInfo.st_mode & 0o077 == 0 else {
            throw CloudOAuthAccountStoreError.storageUnavailable
        }
        // Stable inode, no plaintext contents. Never truncate/unlink it on
        // release; unlink would let separate processes lock different inodes.
        let file = identity.accountKey + ".lock"
        let fd = file.withCString { openat(directory, $0, O_CREAT | O_RDWR | O_NOFOLLOW | O_CLOEXEC, mode_t(0o600)) }
        guard fd >= 0 else { throw CloudOAuthAccountStoreError.storageUnavailable }
        var acquired = false
        defer { if !acquired { close(fd) } }
        var info = stat()
        guard fstat(fd, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG, info.st_uid == getuid(),
              info.st_nlink == 1, info.st_mode & 0o077 == 0, info.st_size == 0 else {
            throw CloudOAuthAccountStoreError.storageUnavailable
        }
        let started = DispatchTime.now().uptimeNanoseconds
        while true {
            try Task.checkCancellation()
            if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                try Task.checkCancellation()
                acquired = true
                return Lease(fd)
            }
            let failure = errno
            guard failure == EINTR || failure == EWOULDBLOCK || failure == EAGAIN else {
                throw CloudOAuthAccountStoreError.storageUnavailable
            }
            let elapsed = DispatchTime.now().uptimeNanoseconds - started
            guard elapsed < waitNanoseconds else { throw CloudOAuthAccountStoreError.lockBusy }
            // Bounded and asynchronous, never block a cooperative Swift worker
            // on a remote response held by another process.
            if failure != EINTR {
                try await Task.sleep(nanoseconds: min(25_000_000, waitNanoseconds - elapsed))
            }
        }
    }
}
