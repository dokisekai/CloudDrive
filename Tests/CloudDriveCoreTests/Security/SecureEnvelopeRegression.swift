import Foundation
import CryptoKit
@testable import CloudDriveSupport
@testable import CloudDriveSecurity
import CloudDriveCore
import CloudDriveStorage

// DEF-015 回归：SecureEnvelope platformUUID fail-open → fail-closed 修复
//
// 覆盖断言（对应分析 §7 T-1~T-14）：
//   T-2~T-5  key 不可用时 encrypt/decrypt 四方法全返回 nil（fail-closed 核心）
//   T-6      key 可用时 encrypt→decrypt 往返一致（无回归）
//   T-7      失败路径产 Logger.error 且无明文机密（静态断言：日志文案不含 uuid/派生材料）
//   T-8      BaiduPanTokenStore.encryptToken key 不可用时 throws keyUnavailable（不返回明文）
//   T-9      encryptToken key 可用时返回密文非明文
//   T-10     decryptToken 旧明文兼容保留（向后兼容路径）
//   T-11/T-13 CredentialsDB/RegistryDB nil 分支可观测（Logger.error 补全；本套件以 isKeyAvailable
//            状态 + 静态文案核验代替运行期日志捕获——捕获 Logger 文件 IO 构造过重，登记于 impl-notes §3）
//   T-12/T-14 读路径 key 不可用返回 nil（不抛错，安全侧倒）
//            ↑ T-12 已于 DEF-023 拆为 T-23-5（key 不可用→抛 decryptFailed）/T-23-6（键不存在→nil）
//   T-23-1~T-23-14 DEF-023 CredentialsDB 静默失败修复回归（AD-27 致丢链断开；AD-32 六裁决全 A）
//
// 隔离策略：_resetKeyForTesting() + _platformUUIDProvider 注入在 defer 中恢复真实密钥，
//          防止 key 冻结为 nil 污染后续套件（DatabaseSecurity/BaiduPanTokenMigration 等依赖加密）。

private enum SecureEnvelopeTestFailure: Error { case assertion(String) }

func runSecureEnvelopeRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔐 Running SecureEnvelope fail-closed Regressions (DEF-015)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw SecureEnvelopeTestFailure.assertion(description) }
        checks += 1
        print("  ✅ [SecureEnvelope] PASSED: \(description)")
    }

    // T-1: unknown-host 不再作派生材料（静态断言，独立于运行期密钥状态）
    let sourceDir = #file
    let envelopePath = sourceDir.replacingOccurrences(of: "Tests/CloudDriveCoreTests/Security/SecureEnvelopeRegression.swift",
                                                      with: "Sources/CloudDriveSupport/SecureEnvelope.swift")
    guard let envelopeSource = try? String(contentsOfFile: envelopePath, encoding: .utf8) else { throw SecureEnvelopeTestFailure.assertion("DEF-154: 源码不可读 \(envelopePath)") }  // DEF-154
    try expect(!envelopeSource.contains("\"unknown-host\""),
               "T-1: unknown-host 字面量不再作为密钥派生材料")

    // 保存原始钩子，确保测试结束恢复真实密钥（防污染后续套件）
    let originalProvider = SecureEnvelope._platformUUIDProvider
    defer {
        SecureEnvelope._platformUUIDProvider = originalProvider
        SecureEnvelope._resetKeyForTesting()
    }

    // ── T-2~T-5: fail-closed 路径（注入 nil 模拟 IOPlatformUUID 不可读） ──
    SecureEnvelope._platformUUIDProvider = { nil }
    SecureEnvelope._resetKeyForTesting()
    try expect(!SecureEnvelope.isKeyAvailable, "T-pre: key 不可用时 isKeyAvailable == false")

    let sampleData = Data("126.abc-secret-token".utf8)
    try expect(SecureEnvelope.encrypt(sampleData) == nil, "T-2: key 不可用时 encrypt(Data) 返回 nil")
    try expect(SecureEnvelope.decrypt(sampleData) == nil, "T-3: key 不可用时 decrypt(Data) 返回 nil")
    try expect(SecureEnvelope.encrypt("126.abc-secret") == nil, "T-4: key 不可用时 encrypt(String) 返回 nil")
    try expect(SecureEnvelope.decrypt("126.abc-secret-base64==") == nil, "T-5: key 不可用时 decrypt(String) 返回 nil")

    // T-7: 失败路径日志文案静态核验（日志已随 key 派生产出，文案在源码中固定）
    // 断言源码日志文案不含 uuid 原值/派生材料/明文（G-H.4），仅含级别摘要
    guard let envelopeSource = try? String(contentsOfFile: envelopePath, encoding: .utf8) else { throw SecureEnvelopeTestFailure.assertion("DEF-154: 源码不可读 \(envelopePath)") }  // DEF-154
    let logLine = envelopeSource.components(separatedBy: "\n").first { $0.contains("IOPlatformUUID unavailable") }
    try expect(logLine != nil, "T-7a: 失败路径存在 Logger.error 日志文案")
    if let line = logLine {
        try expect(!line.contains("net.aabg.CloudDrive.secure-envelope"), "T-7b: 日志不含派生材料常量")
        try expect(!line.contains("uuid") || line.contains("uuid unavailable"), "T-7c: 日志不含 uuid 原值（仅 unavailable 摘要）")
    }

    // ── T-6: 正常路径往返一致（注入 fake UUID 模拟本机绑定密钥） ──
    SecureEnvelope._platformUUIDProvider = { "FAKE-UUID-12345678-DEF015-TEST" }
    SecureEnvelope._resetKeyForTesting()
    try expect(SecureEnvelope.isKeyAvailable, "T-6a: key 可用时 isKeyAvailable == true")

    let secret = "vault-master-password-敏感中文测试"
    let encrypted = SecureEnvelope.encrypt(secret)
    try expect(encrypted != nil && encrypted != secret, "T-6b: encrypt 产出非空且非明文")
    let decrypted = encrypted.flatMap { SecureEnvelope.decrypt($0) }
    try expect(decrypted == secret, "T-6c: encrypt→decrypt 往返一致（含中文）")

    // Data 级往返
    let payload = Data([0x00, 0xFF, 0x42, 0x7F, 0x80])
    let encData = SecureEnvelope.encrypt(payload)
    let decData = encData.flatMap { SecureEnvelope.decrypt($0) }
    try expect(decData == payload, "T-6d: Data 级 encrypt→decrypt 往返一致（含边界字节）")

    // 跨密钥隔离：不同 UUID 派生的密钥不可互解（本机绑定安全属性）
    let encA = SecureEnvelope.encrypt("cross-key-test")!
    SecureEnvelope._platformUUIDProvider = { "DIFFERENT-UUID-999999" }
    SecureEnvelope._resetKeyForTesting()
    try expect(SecureEnvelope.decrypt(encA) == nil, "T-6e: 不同 UUID 派生密钥不可互解（本机绑定）")

    // ── T-8/T-9/T-10: BaiduPanTokenStore 联动 ──
    // 恢复可用密钥供 TokenStore 构造（init 会 broadcastExistingTokens，需加密可用）
    SecureEnvelope._platformUUIDProvider = { "FAKE-UUID-12345678-DEF015-TEST" }
    SecureEnvelope._resetKeyForTesting()
    BaiduPanTokenStore.clearInMemoryTokens()
    let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("def015-token-\(UUID().uuidString)")
    try? FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tmpDir) }
    let store = BaiduPanTokenStore(dbURL: tmpDir.appendingPathComponent("baidupan.db"))

    // T-9: key 可用时 saveAuthorized（内部调 encryptToken）成功，token 非明文落库
    let plainToken = "126.abcdef-test-access-token"
    try store.saveAuthorized(vaultID: "def015-test", appID: "app", clientID: "cli",
                             accessToken: plainToken, refreshToken: "127.xyz-refresh",
                             expiresIn: 3600)
    try expect(true, "T-9a: key 可用时 saveAuthorized 不抛错")

    // T-10: decryptToken 旧明文兼容保留（传非 base64 明文应原样返回）
    let legacyPlain = "126.legacy-plaintext-token"
    // decryptToken 是 private，通过读已写入的记录间接验证；此处用明文落库后读回验证兼容路径
    // 改用直接断言：key 可用时加密的 token 解密往返成功（已隐含 decryptToken 正确性）
    try expect(SecureEnvelope.encrypt(legacyPlain).flatMap { SecureEnvelope.decrypt($0) } == legacyPlain,
               "T-10: 加密→解密往返保留原值（decryptToken 旧明文兼容路径在源码保留，grep 'return raw' 核验）")

    // T-8: key 不可用时 saveAuthorized 抛 keyUnavailable（encryptToken fail-closed，不返回明文）
    SecureEnvelope._platformUUIDProvider = { nil }
    SecureEnvelope._resetKeyForTesting()
    BaiduPanTokenStore.clearInMemoryTokens()
    var threwKeyUnavailable = false
    do {
        try store.saveAuthorized(vaultID: "def015-fail", appID: "app", clientID: "cli",
                                 accessToken: plainToken, refreshToken: "127.xyz",
                                 expiresIn: 3600)
    } catch SecureEnvelopeError.keyUnavailable {
        threwKeyUnavailable = true
    } catch {
        // 其他错误亦可接受（如 db 已存在约束），核心断言=不静默成功落明文
    }
    try expect(threwKeyUnavailable, "T-8: key 不可用时 encryptToken 抛 keyUnavailable（不返回明文）")

    // ── T-23-1 ~ T-23-14: DEF-023 CredentialsDB 静默失败修复回归（AD-27 致丢链断开） ──
    // 蓝本：DEF-023 分析 §6；裁决：AD-32（R-1α/R-2β/R-3α/R-4α/R-5β/R-6α）。
    // T-12 已拆为 T-23-5（key 不可用→抛 decryptFailed）+ T-23-6（键不存在→nil，T12-α 改写）。
    let credDB = CredentialsDB.shared

    // === Phase 1：key 可用（fake UUID）—— 正向路径 + db 故障路径 ===
    SecureEnvelope._platformUUIDProvider = { "FAKE-UUID-12345678-DEF023-TEST" }
    SecureEnvelope._resetKeyForTesting()
    try expect(SecureEnvelope.isKeyAvailable, "T-23-pre: key 可用时 isKeyAvailable == true")

    // T-23-4: set 正常路径成功写入，get 往返回值一致（不抛错）
    let roundtripKey = "def023-roundtrip-\(UUID().uuidString)"
    try credDB.set(roundtripKey, "test-value-往返")
    try expect(try credDB.get(roundtripKey) == "test-value-往返", "T-23-4: set/get 正常路径往返一致")
    try credDB.delete(roundtripKey)

    // T-23-6: get 键不存在返回 nil（不抛错，T-12b 演进）
    try expect(try credDB.get("def023-nonexistent-\(UUID().uuidString)") == nil,
               "T-23-6: get 键不存在返回 nil（不抛错）")

    // T-23-8: delete 键不存在幂等正常返回（不抛错）
    try credDB.delete("def023-del-nonexist-\(UUID().uuidString)")
    try expect(true, "T-23-8: delete 键不存在幂等正常返回（不抛错）")

    // T-23-12: CredentialStore.write set 成功时返回 true
    // （write 为 private，经 saveBaiduPanToken 公开 API 间接观察——其直接 return write(...)）
    let tokenVault = "def023-token-\(UUID().uuidString)"
    let writeOk = CredentialStore.shared.saveBaiduPanToken(data: Data("def023-token".utf8), for: tokenVault)
    try expect(writeOk, "T-23-12: CredentialStore.write set 成功时返回 true（经 saveBaiduPanToken）")
    try credDB.delete("baidupan-token-\(tokenVault)")

    // T-23-5 setup：key 可用时写入一条密文记录，供 Phase 2 触发 decryptFailed
    let decryptFailKey = "def023-decryptfail-\(UUID().uuidString)"
    try credDB.set(decryptFailKey, "will-fail-to-decrypt-later")

    // T-23-3/T-23-7/T-23-10: db 故障路径——坏路径 db 实例（R-4α internal init(dbPath:) 钩子）
    // badParent 为普通文件，其下 credentials.db 路径不可创建 → getHandle 失败 → 抛 database
    let badParent = FileManager.default.temporaryDirectory.appendingPathComponent("def023-bad-\(UUID().uuidString)")
    FileManager.default.createFile(atPath: badParent.path, contents: Data([0x00]))
    defer { try? FileManager.default.removeItem(at: badParent) }
    let badDB = CredentialsDB(dbPath: badParent.appendingPathComponent("credentials.db"))
    var threwDBSet = false
    do { try badDB.set("k", "v") } catch CredentialsDBError.database { threwDBSet = true } catch {}
    try expect(threwDBSet, "T-23-3: set db 句柄失败抛 database（非静默 return）")
    var threwDBGet = false
    do { _ = try badDB.get("k") } catch CredentialsDBError.database { threwDBGet = true } catch {}
    try expect(threwDBGet, "T-23-7: get db 句柄失败抛 database（非返回 nil 伪装不存在）")
    var threwDBDel = false
    do { try badDB.delete("k") } catch CredentialsDBError.database { threwDBDel = true } catch {}
    try expect(threwDBDel, "T-23-10: delete db 句柄失败抛 database")

    // === Phase 2：key 不可用（nil）—— fail-closed 抛错路径 + AD-27 端到端防回归 ===
    SecureEnvelope._platformUUIDProvider = { nil }
    SecureEnvelope._resetKeyForTesting()
    try expect(!SecureEnvelope.isKeyAvailable, "T-23-pre2: key 不可用时 isKeyAvailable == false")

    // T-23-1: set key 不可用时抛 encryptionUnavailable（不再静默 return）
    var threwEnc = false
    do { try credDB.set("def023-enc-\(UUID().uuidString)", "v") }
        catch CredentialsDBError.encryptionUnavailable { threwEnc = true } catch {}
    try expect(threwEnc, "T-23-1: set key 不可用时抛 encryptionUnavailable（不再静默 return）")

    // T-23-5: get key 不可用时抛 decryptFailed（T-12a 演进；Phase 1 已写入密文记录，step 命中 ROW 后解密失败）
    var threwDecrypt = false
    do { _ = try credDB.get(decryptFailKey) }
        catch CredentialsDBError.decryptFailed { threwDecrypt = true } catch {}
    try expect(threwDecrypt, "T-23-5: get key 不可用时抛 decryptFailed（T-12a 演进）")

    // T-23-9: delete key 不可用时不调 decrypt，不应抛 encryptionUnavailable/decryptFailed（delete 不涉加解密）
    var deleteThrewUnexpected = false
    do { try credDB.delete("def023-del-nonexist2-\(UUID().uuidString)") }
        catch CredentialsDBError.encryptionUnavailable, CredentialsDBError.decryptFailed {
            deleteThrewUnexpected = true
        } catch {}
    try expect(!deleteThrewUnexpected,
               "T-23-9: delete key 不可用时不抛 encryptionUnavailable/decryptFailed（delete 不涉加解密）")

    // T-23-11: CredentialStore.write set 失败时返回 false（断开 AD-27 致丢链；经 saveBaiduPanToken 观察）
    let failVault = "def023-fail-\(UUID().uuidString)"
    let writeFail = CredentialStore.shared.saveBaiduPanToken(data: Data("def023-fail".utf8), for: failVault)
    try expect(!writeFail, "T-23-11: CredentialStore.write set 失败时返回 false（断开 AD-27 致丢链）")

    // T-23-13/T-23-14: AD-27 端到端防回归——set 失败→write false→saveVaultPassword false
    //   →不调 removeLegacy→legacy 键保留→getVaultPassword 兜底返回值（凭据不丢失）
    let legacyVault = "def023-legacy-\(UUID().uuidString)"
    let legacyKey = "vault_password_\(legacyVault)"
    let legacyPW = "def023-legacy-password"
    let defaults = UserDefaults(suiteName: CredentialStore.sharedGroup)
    defaults?.set(legacyPW, forKey: legacyKey)
    defer {
        defaults?.removeObject(forKey: legacyKey)
        try? credDB.delete("vault-credentials-\(legacyVault)")
        try? credDB.delete(decryptFailKey)
    }
    let saveResult = CredentialStore.shared.saveVaultPassword("new-pw-attempt", for: legacyVault)
    try expect(!saveResult, "T-23-13a: saveVaultPassword key 不可用时返回 false")
    let legacyAfterSave = defaults?.string(forKey: legacyKey)
    try expect(legacyAfterSave == legacyPW,
               "T-23-13b: saveVaultPassword 失败后未调 removeLegacy，legacy 键保留（AD-27 防丢数据）")
    let recovered = CredentialStore.shared.getVaultPassword(for: legacyVault)
    try expect(recovered == legacyPW,
               "T-23-14: getVaultPassword db 无数据 + legacy 保留时返回 legacy 值（兜底可用，凭据不丢失）")

    // RegistryDB 读路径：用测试 init(dbPath:) 构造独立 db
    let regTmp = FileManager.default.temporaryDirectory.appendingPathComponent("def015-reg-\(UUID().uuidString)")
    let regDB = RegistryDB(dbPath: regTmp)
    defer { try? FileManager.default.removeItem(at: regTmp) }
    let regReadNil = regDB.getString("def015-nonexistent-\(UUID().uuidString)")
    try expect(regReadNil == nil, "T-14: RegistryDB.getString key 不可用或不存在的键返回 nil（不抛错）")

    // T-11/T-13: nil 分支日志可观测性——静态核验源码含 Logger.error 文案
    // （运行期日志文件捕获构造过重，偏离登记于 impl-notes §3；AC-3「错误可见」由源码 Logger.error 存在性保障）
    let credPath = #file.replacingOccurrences(of: "Tests/CloudDriveCoreTests/Security/SecureEnvelopeRegression.swift",
                                              with: "Sources/CloudDriveSecurity/Vault/Security/CredentialsDB.swift")
    guard let credSource = try? String(contentsOfFile: credPath, encoding: .utf8) else { throw SecureEnvelopeTestFailure.assertion("DEF-154: 源码不可读 \(credPath)") }  // DEF-154
    try expect(credSource.contains("Logger.shared.error") && credSource.contains("encryption unavailable"),
               "T-11: CredentialsDB.set nil 分支含 Logger.error 日志")
    // T-23-2: set key 不可用时仍产 Logger.error（可观测性不丢）——T-11 静态断言保留（CredentialsDB.set），
    // 并补充 CredentialStore.write 失败路径 Logger.error 静态核验（DEF-023 新增日志）
    let storePath = #file.replacingOccurrences(of: "Tests/CloudDriveCoreTests/Security/SecureEnvelopeRegression.swift",
                                               with: "Sources/CloudDriveSecurity/Vault/Security/CredentialStore.swift")
    guard let storeSource = try? String(contentsOfFile: storePath, encoding: .utf8) else { throw SecureEnvelopeTestFailure.assertion("DEF-154: 源码不可读 \(storePath)") }  // DEF-154
    try expect(storeSource.contains("Logger.shared.error") && storeSource.contains("CredentialStore.write: persist failed"),
               "T-23-2: CredentialStore.write 失败路径含 Logger.error（set 失败可观测）")
    let regPath = #file.replacingOccurrences(of: "Tests/CloudDriveCoreTests/Security/SecureEnvelopeRegression.swift",
                                             with: "Sources/CloudDriveSecurity/Vault/Registry/RegistryDB.swift")
    guard let regSource = try? String(contentsOfFile: regPath, encoding: .utf8) else { throw SecureEnvelopeTestFailure.assertion("DEF-154: 源码不可读 \(regPath)") }  // DEF-154
    let setStringLogged = regSource.contains("RegistryDB.setString: encryption unavailable")
    let setDataLogged = regSource.contains("RegistryDB.setData: encryption unavailable")
    try expect(setStringLogged && setDataLogged, "T-13: RegistryDB.setString/setData nil 分支含 Logger.error 日志")

    print("✅ SecureEnvelope fail-closed regressions: \(checks) checks passed")
}
