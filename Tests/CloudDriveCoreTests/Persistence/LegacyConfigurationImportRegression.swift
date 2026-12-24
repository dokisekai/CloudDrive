import Foundation
import CloudDriveContracts
import CloudDriveSupport
import SQLite3
#if canImport(CloudDriveSecurity)
import CloudDriveSecurity
#endif

func runLegacyConfigurationImportRegressionTests() throws {
    struct Failure: Error {}
    let id = "E57A9B64-6290-4ECA-A63B-119A39D27D73"
    let localID = "9BFEF9CC-2CC7-4893-9A29-C198DB7B2F17"
    let raw = """
    [
      {"id":"\(id)","name":"Synthetic cloud","storagePath":"/remote","createdAt":12345,
       "storageType":"webdav","storageConfig":{"webdav":{"_0":{"baseURL":"https://example.invalid/dav","username":"test","password":"synthetic-old-password"}}},
       "isEncrypted":true,"isAutoMount":true,"bookmarkData":"YWJj"},
      {"id":"\(localID)","name":"Synthetic local","storagePath":"/synthetic","createdAt":23456,
       "storageType":"local","storageConfig":{"local":{"_0":{"path":"/synthetic","bookmarkData":"YWJj"}}},
       "isEncrypted":false,"isAutoMount":true,"bookmarkData":"YWJj"}
    ]
    """
    let input = Data(raw.utf8)
    let plan = try LegacyConfigurationImport.plan(input)
    guard plan.count == 2, plan[0].id == id, plan[0].name == "Synthetic cloud",
          plan[0].storagePath == "/remote", plan[0].createdAt.timeIntervalSinceReferenceDate == 12345,
          plan.allSatisfy({ !$0.isAutoMount && !$0.isMounted && !$0.isUnlocked && $0.bookmarkData == nil }),
          case .webdav(let web)? = plan[0].storageConfig, web.password.isEmpty,
          case .local(let local)? = plan[1].storageConfig, local.bookmarkData == nil else { throw Failure() }
    func reject(_ data: Data, _ reason: LegacyConfigurationImport.Refusal) throws {
        do { _ = try LegacyConfigurationImport.plan(data); throw Failure() }
        catch let actual as LegacyConfigurationImport.Refusal { guard actual == reason else { throw Failure() } }
    }
    try reject(Data(raw.replacingOccurrences(of: localID, with: id.lowercased()).utf8), .duplicateID)
    try reject(Data(raw.replacingOccurrences(of: "\"storageType\":\"local\"", with: "\"storageType\":\"future\"").utf8), .unsupportedStorage)
    try reject(Data(raw.replacingOccurrences(of: "https://example.invalid/dav", with: "https://user:pass@example.invalid/dav").utf8), .malformed)
    try reject(Data("[]".utf8), .malformed)
    try reject(Data("{".utf8), .malformed)

    let fm = FileManager.default
    let root = fm.temporaryDirectory.appendingPathComponent("LegacyConfigFixture-" + UUID().uuidString)
    try fm.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? fm.removeItem(at: root) }
    // An intentionally synthetic reversible envelope; production uses SecureEnvelope.
    let encode: (String) -> String? = { Data($0.utf8).base64EncodedString() }
    let decode: (String) -> String? = { Data(base64Encoded: $0).flatMap { String(data: $0, encoding: .utf8) } }
    var calls = 0
    do {
        try RegistryDB.writeLegacyConfigurations(plan, groupDirectory: root, encrypt: { value in
            calls += 1; return calls == 2 ? nil : encode(value)
        }, authenticate: decode)
        throw Failure()
    } catch LegacyConfigurationImport.Refusal.encryption {}
    // Retry after injected interruption must succeed: no partial rows committed.
    try RegistryDB.writeLegacyConfigurations(plan, groupDirectory: root, encrypt: encode, authenticate: decode)
    let dbURL = root.appendingPathComponent("registry.db")
    let registry = RegistryDB(dbPath: dbURL)
    guard !registry.allowsLegacyCredentialFallback(for: id),
          !registry.allowsLegacyCredentialFallback(for: localID),
          registry.allowsLegacyCredentialFallback(for: UUID().uuidString) else { throw Failure() }
    var handle: OpaquePointer?
    guard sqlite3_open_v2(dbURL.path, &handle, SQLITE_OPEN_READONLY, nil) == SQLITE_OK, let handle else { throw Failure() }
    defer { sqlite3_close(handle) }
    var stmt: OpaquePointer?
    guard sqlite3_prepare_v2(handle, "SELECT encrypted_value FROM kv WHERE key='saved_vaults';", -1, &stmt, nil) == SQLITE_OK,
          let stmt else { throw Failure() }
    defer { sqlite3_finalize(stmt) }
    guard sqlite3_step(stmt) == SQLITE_ROW, let value = sqlite3_column_text(stmt, 0),
          let json = decode(String(cString: value)),
          !json.contains("synthetic-old-password"), !json.contains("bookmarkData"),
          let saved = try? JSONDecoder().decode([VaultInfo].self, from: Data(json.utf8)),
          saved.map(\.id) == [id, localID], saved.allSatisfy({ !$0.isMounted && !$0.isAutoMount }) else { throw Failure() }
    guard sqlite3_step(stmt) == SQLITE_DONE else { throw Failure() }
    do {
        try RegistryDB.writeLegacyConfigurations(plan, groupDirectory: root, encrypt: encode, authenticate: decode)
        throw Failure()
    } catch LegacyConfigurationImport.Refusal.targetNotEmpty {}
    let dirty = root.appendingPathComponent("pending_uploads")
    try fm.createDirectory(at: dirty, withIntermediateDirectories: false)
    do { try LegacyConfigurationImport.requireCleanTarget(at: root); throw Failure() }
    catch LegacyConfigurationImport.Refusal.targetNotEmpty {}

    // Actual credential code path on the runner's dedicated test directory,
    // never access a real user Keychain or real shared defaults.
    if ProcessInfo.processInfo.processName == "CloudDriveTestsRunner" {
        let credentialID = UUID().uuidString
        let marker = "legacy_config_only_" + credentialID
        RegistryDB.shared.setString(marker, "1")
        defer {
            RegistryDB.shared.delete(marker)
            try? CredentialsDB.shared.delete("vault-credentials-" + credentialID)
        }
        guard !RegistryDB.shared.allowsLegacyCredentialFallback(for: credentialID),
              CredentialStore.shared.getStoragePassword(for: credentialID) == nil,
              CredentialStore.shared.getVaultPassword(for: credentialID) == nil else { throw Failure() }
        // Writing directly to the new synthetic credentials DB avoids calling
        // user-default cleanup from the save path in a standalone regression.
        try CredentialsDB.shared.set("vault-credentials-" + credentialID, "{\"storagePassword\":\"new-fixture\",\"vaultPassword\":\"new-vault-fixture\"}")
        guard CredentialStore.shared.getStoragePassword(for: credentialID) == "new-fixture",
              CredentialStore.shared.getVaultPassword(for: credentialID) == "new-vault-fixture" else { throw Failure() }
    }
    print("  ✅ LegacyConfigurationImport: identity, sanitization, unknown/duplicate, atomic rollback, existing target and credential isolation")
}
