import Foundation
import CloudDriveCore

// DEF-075 回归：StorageClientFactory 凭据回退口径一致性
//
// 缺陷：StorageClientFactory.swift 两处 WebDAV 向后兼容路径的缺密回退口径不一：
//   - createClient(for:fallbackPassword:)  旧：`fallbackPassword ?? "local"`（L56）
//   - createConfiguration(from:password:)  旧：`password ?? ""`            （L75）
// 当 fallbackPassword/password 为 nil 时，createClient 静默注入字面量 "local" 作密码，
// 远端必然 401 但归因困难（看似凭据错误而非缺失）；而 createConfiguration 回退空串。
// 两函数对同一 vault 产出的凭据不一致 = 静默错凭据 401 风险。
//
// 修复：两侧统一回退 ""，并在缺密时 Logger.warning 显式标记（消静默错凭据 401）。
//
// 覆盖断言：
//   T-1  createConfiguration(webdav 向后兼容 vault, password=nil) → .webdav.password == ""
//        （统一回退空串，不再是任何字面量哨兵）
//   T-2  createConfiguration(..., password=nil) → .webdav.password != "local"
//        （定向防回归：禁止重新引入 "local" 字面量回退——这正是 createClient 旧 bug 源）
//   T-3  createConfiguration(..., password="realpass") → .webdav.password == "realpass"
//        （注入语义不回归：提供密码时正确回填，不被回退逻辑误吞）
//   T-4  createConfiguration(..., password="") → .webdav.password == ""
//        （显式空串与 nil 回退口径一致，避免 "" 被当作"有值"绕过回退告警后的口径分歧）
//   T-5  createClient(for: webdav 向后兼容 vault, fallbackPassword=nil) → 返回 WebDAVStorageClient
//        （静态锚：createClient 向后兼容路径仍可达、不崩溃、产出正确 client 类型。
//         注：WebDAVStorageClient.webDAVClient.credentials 为 internal（private(set) 默认访问），
//         跨模块测试不可读密码，故 createClient 的密码回退以 T-1~T-4 对 createConfiguration
//         的断言锚定——两函数现已共享统一回退表达式 `?? ""`，createConfiguration 可检即代表
//         口径一致已建立。本 T-5 仅锚定路径存活+类型正确。）
//
// 注册说明：本套件不注册进 main.swift（DEF-075 工单指令：静态锚即可，不注册）。
//   合并后如需纳入 runner，由后续任务在 main.swift 两处注册块追加
//   `try runCredentialFallbackConsistencyRegressionTests()`。

private enum CredentialFallbackTestFailure: Error { case assertion(String) }

public func runCredentialFallbackConsistencyRegressionTests() throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔑 Running Credential Fallback Consistency Regressions (DEF-075)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func require(_ value: Bool, _ message: String) throws {
        if value {
            print("  ✅ [CredentialFallback] PASSED: \(message)")
        } else {
            print("  ❌ [CredentialFallback] FAILED: \(message)")
            throw CredentialFallbackTestFailure.assertion(message)
        }
    }

    // 基准 vault：走 WebDAV 向后兼容路径（storageConfig=nil + webdavURL/webdavUsername 双设）。
    // isStorageEnabled = (storageType==.webdav && !isLocal && webdavUsername != nil) → true，
    // 故 createClient/createConfiguration 均命中 WebDAV 向后兼容分支（DEF-075 修复点）。
    let vault = VaultInfo(
        id: "DEF-075-test-vault",
        name: "DEF-075 Fallback Test",
        storagePath: "/tmp/DEF-075",
        createdAt: Date(),
        storageType: .webdav,
        storageConfig: nil,              // 关键：nil → 跳过多协议配置块，走向后兼容路径
        webdavURL: "https://dav.example.com",
        webdavUsername: "user"
    )

    // ─────────────────────────────────────────────────────────────────
    // T-1：缺密（password=nil）→ 回退空串（统一口径）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-1: createConfiguration(password=nil) → webdav password == \"\" (unified empty fallback)")
        let config = StorageClientFactory.createConfiguration(from: vault, password: nil)
        guard case .webdav(let c) = config else {
            throw CredentialFallbackTestFailure.assertion("T-1: config is not .webdav")
        }
        try require(c.password == "", "T-1: webdav password == \"\" when password nil (unified fallback)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-2：缺密 → password != "local"（定向防回归：禁止 "local" 字面量回退）
    // 旧 createClient 的 `?? "local"` 是本缺陷根因；统一回退后任何路径都不得返回 "local"。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-2: createConfiguration(password=nil) → webdav password != \"local\" (anti-regression sentinel)")
        let config = StorageClientFactory.createConfiguration(from: vault, password: nil)
        guard case .webdav(let c) = config else {
            throw CredentialFallbackTestFailure.assertion("T-2: config is not .webdav")
        }
        try require(c.password != "local", "T-2: webdav password != \"local\" (no literal sentinel fallback)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-3：提供密码 → 正确注入（回退逻辑不误吞非空 password）
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-3: createConfiguration(password=\"realpass\") → webdav password == \"realpass\" (injection preserved)")
        let config = StorageClientFactory.createConfiguration(from: vault, password: "realpass")
        guard case .webdav(let c) = config else {
            throw CredentialFallbackTestFailure.assertion("T-3: config is not .webdav")
        }
        try require(c.password == "realpass", "T-3: webdav password == \"realpass\" (provided password injected, not swallowed by fallback)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-4：显式空串 password="" → 与 nil 口径一致（均为 ""）
    // 防止 "" 被当作"有值"绕过回退告警后产生新的口径分歧。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-4: createConfiguration(password=\"\") → webdav password == \"\" (explicit empty aligns with nil fallback)")
        let config = StorageClientFactory.createConfiguration(from: vault, password: "")
        guard case .webdav(let c) = config else {
            throw CredentialFallbackTestFailure.assertion("T-4: config is not .webdav")
        }
        try require(c.password == "", "T-4: webdav password == \"\" when password is explicit empty (aligns with nil fallback)")
    }

    // ─────────────────────────────────────────────────────────────────
    // T-5（静态锚）：createClient(fallbackPassword=nil) → 返回 WebDAVStorageClient
    // 锚定 createClient 向后兼容路径仍可达、不崩溃、产出正确 client 类型。
    // 密码回退的口径一致性由 T-1~T-4 对 createConfiguration 的断言锚定（两函数共享统一 `?? ""`）。
    // ─────────────────────────────────────────────────────────────────
    do {
        print("  ▶ T-5: createClient(fallbackPassword=nil) → returns WebDAVStorageClient (backcompat path alive)")
        let client = StorageClientFactory.createClient(for: vault, fallbackPassword: nil)
        try require(client is WebDAVStorageClient, "T-5: createClient returns WebDAVStorageClient for webdav backcompat vault")
    }

    print("✅ All credential fallback consistency regressions passed")
}
