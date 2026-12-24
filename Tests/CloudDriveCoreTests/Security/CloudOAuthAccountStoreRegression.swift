import Foundation
import Darwin
import SQLite3
@testable import CloudDriveStorage
@testable import CloudDriveSecurity
@testable import CloudDriveSupport

private struct OAuthAccountRegressionFailure: Error, CustomStringConvertible {
    let description: String
}

private func oauthAccountCheck(_ value: Bool, _ text: String) throws {
    guard value else { throw OAuthAccountRegressionFailure(description: text) }
}

private func oauthAccountExpect(_ expected: CloudOAuthAccountStoreError,
                                _ body: () async throws -> Void) async throws {
    do {
        try await body()
        throw OAuthAccountRegressionFailure(description: "expected \(expected)")
    } catch let error as CloudOAuthAccountStoreError {
        try oauthAccountCheck(error == expected, "wrong account-store error")
    }
}

private actor OAuthAccountExchangeCounter {
    var calls = 0
    func tick() { calls += 1 }
}

private final class OAuthAccountWriteFault: @unchecked Sendable {
    private let lock = NSLock()
    private var failActiveWrite = false
    func arm() { lock.withLock { failActiveWrite = true } }
    func check(_ value: String) throws {
        let json = try JSONSerialization.jsonObject(with: Data(value.utf8)) as? [String: Any]
        let shouldFail = lock.withLock {
            guard failActiveWrite, json?["phase"] as? String == "active" else { return false }
            failActiveWrite = false
            return true
        }
        if shouldFail { throw OAuthAccountRegressionFailure(description: "injected encrypted write failure") }
    }
}

/// Synthetic credentials only. This test refuses to instantiate the real
/// secure-envelope key or production CredentialsDB in an arbitrary process.
public func runCloudOAuthAccountStoreRegression() async throws {
    guard ProcessInfo.processInfo.processName == "CloudDriveTestsRunner" else {
        throw OAuthAccountRegressionFailure(description: "run through isolated CloudDriveTestsRunner")
    }
    let oldProvider = SecureEnvelope._platformUUIDProvider
    SecureEnvelope._platformUUIDProvider = { "oauth-account-v1-synthetic-fixture" }
    SecureEnvelope._resetKeyForTesting()
    defer { SecureEnvelope._platformUUIDProvider = oldProvider; SecureEnvelope._resetKeyForTesting() }

    let sandbox = FileManager.default.temporaryDirectory.appendingPathComponent("oauth-account-fixture-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: sandbox, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
    defer { try? FileManager.default.removeItem(at: sandbox) }
    let dbURL = sandbox.appendingPathComponent("credentials.db")
    let lockDirectory = sandbox.appendingPathComponent("locks")
    let db = CredentialsDB(dbPath: dbURL)
    let fault = OAuthAccountWriteFault()
    let backend = CloudOAuthAccountStore.Backend(get: { try db.get($0) }, set: { key, value in
        try fault.check(value)
        try db.set(key, value)
    })
    func store(wait: TimeInterval = 1) throws -> CloudOAuthAccountStore {
        try CloudOAuthAccountStore(backend: backend, lockDirectory: lockDirectory, lockWaitSeconds: wait)
    }
    let account = try CloudOAuthAccountIdentity(provider: .dropbox, clientID: "fixture-client",
        accountID: "fixture-stable-account", rootNamespaceID: "fixture-namespace", rootItemID: "fixture-root")
    let otherRoot = try CloudOAuthAccountIdentity(provider: .dropbox, clientID: "fixture-client",
        accountID: "fixture-stable-account", rootNamespaceID: "fixture-other-namespace", rootItemID: "fixture-root")
    let otherAccount = try CloudOAuthAccountIdentity(provider: .dropbox, clientID: "fixture-client",
        accountID: "fixture-other-account", rootNamespaceID: "fixture-namespace", rootItemID: "fixture-root")
    let otherProvider = try CloudOAuthAccountIdentity(provider: .googleDrive, clientID: "fixture-client",
        accountID: account.accountID, rootNamespaceID: account.rootNamespaceID, rootItemID: account.rootItemID)
    let otherClient = try CloudOAuthAccountIdentity(provider: .dropbox, clientID: "fixture-other-client",
        accountID: account.accountID, rootNamespaceID: account.rootNamespaceID, rootItemID: account.rootItemID)
    let composed = try CloudOAuthAccountIdentity(provider: .dropbox, clientID: "fixture-client",
        accountID: "\u{00e9}", rootNamespaceID: "ns", rootItemID: "root")
    let decomposed = try CloudOAuthAccountIdentity(provider: .dropbox, clientID: "fixture-client",
        accountID: "e\u{0301}", rootNamespaceID: "ns", rootItemID: "root")
    try oauthAccountCheck(account.accountKey == otherRoot.accountKey && account != otherRoot &&
        account.accountKey != otherAccount.accountKey && account.accountKey != otherProvider.accountKey &&
        account.accountKey != otherClient.accountKey && composed != decomposed &&
        composed.accountKey != decomposed.accountKey &&
        !account.accountKey.contains(account.accountID), "exact identity and key derivation")
    @Sendable func verified(_ identity: CloudOAuthAccountIdentity, access: String, refresh: String?) -> CloudOAuthVerifiedAuthorization {
        .init(identity: identity, tokens: CloudOAuthTokens(accessToken: access, refreshToken: refresh,
            expiresAt: Date().addingTimeInterval(600)))
    }
    let never: CloudOAuthAccountStore.RefreshExchange = { _, _ in
        throw OAuthAccountRegressionFailure(description: "refresh must not be invoked")
    }
    let one = try store()
    try await oauthAccountExpect(.identityMismatch) {
        try await one.installAuthorization(expected: account,
            verified: verified(otherAccount, access: "wrong-access-fixture", refresh: "wrong-refresh-fixture"))
    }
    try await oauthAccountExpect(.invalidAuthorization) {
        try await one.installAuthorization(expected: account, verified: verified(account, access: "fixture-access", refresh: nil))
    }
    try await one.installAuthorization(expected: account,
        verified: verified(account, access: "fixture-access", refresh: "fixture-refresh"))
    try await oauthAccountExpect(.alreadyAuthorized) {
        try await one.installAuthorization(expected: account,
            verified: verified(account, access: "unrequested-new-access", refresh: "unrequested-new-refresh"))
    }
    try await oauthAccountExpect(.identityMismatch) {
        _ = try await one.accessToken(for: otherRoot, refresh: never)
    }
    try await oauthAccountExpect(.missingAuthorization) {
        _ = try await one.accessToken(for: otherAccount, refresh: never)
    }
    let initial = try await one.accessToken(for: account, refresh: never)
    try oauthAccountCheck(initial == "fixture-access", "persisted initial authorization")

    // Inspect only our synthetic isolated SQLite row. A raw SQLite reader must
    // see a hash key and a v2 authenticated ciphertext, never account IDs/tokens.
    var handle: OpaquePointer?
    guard sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else {
        throw OAuthAccountRegressionFailure(description: "fixture database open failed")
    }
    defer { sqlite3_close(handle) }
    var statement: OpaquePointer?
    guard sqlite3_prepare_v2(handle, "SELECT key,encrypted_value FROM credentials", -1, &statement, nil) == SQLITE_OK,
          let statement else { throw OAuthAccountRegressionFailure(description: "fixture query failed") }
    guard sqlite3_step(statement) == SQLITE_ROW,
          let rawKey = sqlite3_column_text(statement, 0), let rawCipher = sqlite3_column_text(statement, 1) else {
        sqlite3_finalize(statement)
        throw OAuthAccountRegressionFailure(description: "fixture ciphertext missing")
    }
    let key = String(cString: rawKey), cipher = String(cString: rawCipher)
    sqlite3_finalize(statement)
    try oauthAccountCheck(key == account.accountKey && SecureEnvelope.isVersion2(cipher) &&
        !cipher.contains("fixture-access") && !cipher.contains("fixture-refresh") &&
        !cipher.contains(account.accountID) &&
        SecureEnvelope.decrypt(cipher, context: "credentials:wrong-account-key") == nil,
        "authenticated encryption and row binding")
    print("OAuth account PASS exact identity, encrypted DB and no plaintext credentials")

    let counter = OAuthAccountExchangeCounter()
    let refresh: CloudOAuthAccountStore.RefreshExchange = { expected, old in
        await counter.tick()
        try oauthAccountCheck(expected == account && old == "fixture-refresh", "refresh identity and previous token")
        try await Task.sleep(nanoseconds: 125_000_000)
        return verified(account, access: "rotated-access", refresh: "rotated-refresh")
    }
    let two = try store()
    async let a = one.accessToken(for: account, rejectedAccessToken: "fixture-access", refresh: refresh)
    async let b = two.accessToken(for: account, rejectedAccessToken: "fixture-access", refresh: refresh)
    let both = try await [a, b]
    let count = await counter.calls
    try oauthAccountCheck(both == ["rotated-access", "rotated-access"] && count == 1, "cross-instance refresh single flight")
    let reopened = try store()
    let afterRestart = try await reopened.accessToken(for: account, refresh: never)
    try oauthAccountCheck(afterRestart == "rotated-access", "restart uses committed refresh")
    let omitted = try await reopened.accessToken(for: account, rejectedAccessToken: "rotated-access") { identity, old in
        try oauthAccountCheck(old == "rotated-refresh", "rotated token persisted")
        return verified(identity, access: "omitted-rotation-access", refresh: nil)
    }
    try oauthAccountCheck(omitted == "omitted-rotation-access", "omitted rotation success")
    print("OAuth account PASS serialized refresh, 401 generation check, rotated token restart")

    // Force a successful exchange followed by a failed final commit. There
    // must be no return of its new access token and no replay of the old token.
    fault.arm()
    try await oauthAccountExpect(.storageUnavailable) {
        _ = try await reopened.accessToken(for: account, rejectedAccessToken: "omitted-rotation-access") { identity, old in
            try oauthAccountCheck(old == "rotated-refresh", "unchanged refresh retained")
            return verified(identity, access: "must-not-return", refresh: "must-not-replay")
        }
    }
    let restarted = try store()
    try await oauthAccountExpect(.reauthorizationRequired) {
        _ = try await restarted.accessToken(for: account, refresh: never)
    }
    let pending = try db.get(account.accountKey) ?? ""
    try oauthAccountCheck(!pending.contains("rotated-refresh") && !pending.contains("must-not-replay") &&
        pending.contains("refreshPending"), "failed commit leaves token-free encrypted tombstone")
    try await oauthAccountExpect(.identityMismatch) {
        try await restarted.reauthorizeExisting(expected: account) { _ in
            verified(otherRoot, access: "wrong-root-access", refresh: "wrong-root-refresh")
        }
    }
    try await oauthAccountExpect(.reauthorizationRequired) {
        _ = try await restarted.accessToken(for: account, refresh: never)
    }
    try await restarted.reauthorizeExisting(expected: account) { expected in
        verified(expected, access: "reauthorized-access", refresh: "reauthorized-refresh")
    }
    try await oauthAccountExpect(.reauthorizationRequired) {
        _ = try await restarted.accessToken(for: account, rejectedAccessToken: "reauthorized-access") { _, _ in
            throw CloudOAuthTokenRejection(statusCode: 400, category: "invalid_grant", clientCredentialRequired: false)
        }
    }
    try await oauthAccountExpect(.reauthorizationRequired) {
        _ = try await restarted.accessToken(for: account, refresh: never)
    }
    print("OAuth account PASS persistence failure, tombstone, wrong-root reauthorization, invalid_grant")

    try await restarted.reauthorizeExisting(expected: account) { expected in
        verified(expected, access: "cancel-before-access", refresh: "cancel-before-refresh")
    }
    let path = lockDirectory.appendingPathComponent(account.accountKey + ".lock")
    let fd = open(path.path, O_RDWR | O_NOFOLLOW | O_CLOEXEC)
    guard fd >= 0, flock(fd, LOCK_EX | LOCK_NB) == 0 else {
        if fd >= 0 { close(fd) }
        throw OAuthAccountRegressionFailure(description: "fixture kernel lock unavailable")
    }
    do {
        let shortWait = try store(wait: 0.10)
        try await oauthAccountExpect(.lockBusy) {
            _ = try await shortWait.accessToken(for: account, refresh: never)
        }
        let waitTask = Task { try await restarted.accessToken(for: account, refresh: never) }
        try await Task.sleep(nanoseconds: 50_000_000)
        waitTask.cancel()
        do {
            _ = try await waitTask.value
            throw OAuthAccountRegressionFailure(description: "canceled lock waiter returned")
        } catch is CancellationError {}
    } catch {
        _ = flock(fd, LOCK_UN); close(fd)
        throw error
    }
    _ = flock(fd, LOCK_UN); close(fd)
    let mode = try FileManager.default.attributesOfItem(atPath: path.path)
    try oauthAccountCheck((mode[.size] as? NSNumber)?.int64Value == 0 &&
                          (mode[.posixPermissions] as? NSNumber)?.intValue == 0o600,
                          "private empty persistent lock file")

    // A cancellation racing a known successful provider response must save
    // the rotated token before returning cancellation to the caller.
    let entered = OAuthAccountExchangeCounter()
    let cancelled = Task {
        try await restarted.accessToken(for: account, rejectedAccessToken: "cancel-before-access") { expected, _ in
            await entered.tick()
            // Simulate a provider reporting a committed response just as the
            // client canceled. Its response must be preserved, not discarded.
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            return verified(expected, access: "cancel-committed-access", refresh: "cancel-committed-refresh")
        }
    }
    for _ in 0..<100 {
        if await entered.calls == 1 { break }
        try await Task.sleep(nanoseconds: 10_000_000)
    }
    let didEnter = await entered.calls
    try oauthAccountCheck(didEnter == 1, "cancellation fixture entered exchange")
    cancelled.cancel()
    do {
        _ = try await cancelled.value
        throw OAuthAccountRegressionFailure(description: "canceled refresh returned a token")
    } catch is CancellationError {}
    let preserved = try await restarted.accessToken(for: account, refresh: never)
    try oauthAccountCheck(preserved == "cancel-committed-access", "known rotated reply persisted on cancellation")
    print("OAuth account PASS lock timeout/cancellation, successful rotation surviving cancellation")
}
