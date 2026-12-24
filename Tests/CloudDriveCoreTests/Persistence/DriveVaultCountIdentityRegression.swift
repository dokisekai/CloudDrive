import Foundation
import CloudDriveContracts

/// 网盘卡片加密库计数只能比较非秘密的源身份，不能把凭据轮换误判为不同连接。
///
/// 这是纯 Contracts 层离线回归：不读取 DriveStore/VaultRegistry，不访问凭据、
/// 网络或用户目录，也不改变连接去重、库绑定或迁移逻辑。
public func runDriveVaultCountIdentityRegressionTests() throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔢 Running Drive Vault Count Identity Regressions")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func require(_ value: Bool, _ message: String) throws {
        if value {
            print("  ✅ [DriveVaultCountIdentity] PASSED: \(message)")
        } else {
            throw DriveVaultCountIdentityFailure(message: message)
        }
    }

    func webdav(_ url: String, _ username: String, _ password: String) -> StorageConfiguration {
        .webdav(WebDAVStorageConfig(baseURL: url, username: username, password: password))
    }

    func matches(_ vaultConfig: StorageConfiguration?, _ driveConfig: StorageConfiguration, encrypted: Bool) -> Bool {
        // 与 DrivesView.vaultCount 的计数判据保持一致；withoutSecrets 仅去除凭据，
        // URL、路径、端口和用户名均参与合成等值比较。
        encrypted && vaultConfig?.withoutSecrets == driveConfig.withoutSecrets
    }

    let drive = webdav("https://dav.example.com/root/", "alice", "drive-password")
    let vaultSameSourceRotatedPassword = webdav("https://dav.example.com/root/", "alice", "vault-password")
    try require(matches(vaultSameSourceRotatedPassword, drive, encrypted: true),
                "同源但密码不同仍计入（withoutSecrets 对两侧归一）")

    let differentURL = webdav("https://other.example.com/root/", "alice", "same-password")
    try require(!matches(differentURL, drive, encrypted: true), "不同 host 不计入")

    let differentPath = webdav("https://dav.example.com/Root/", "alice", "same-password")
    try require(!matches(differentPath, drive, encrypted: true), "URL 路径大小写不同不计入")

    let differentPort = webdav("https://dav.example.com:8443/root/", "alice", "same-password")
    try require(!matches(differentPort, drive, encrypted: true), "不同端口不计入")

    let differentUsername = webdav("https://dav.example.com/root/", "bob", "same-password")
    try require(!matches(differentUsername, drive, encrypted: true), "不同用户名不计入")

    let usernameCase = webdav("https://dav.example.com/root/", "Alice", "same-password")
    try require(!matches(usernameCase, drive, encrypted: true), "用户名大小写不同不计入")

    let emptyPathSegment = webdav("https://dav.example.com//root/", "alice", "same-password")
    try require(!matches(emptyPathSegment, drive, encrypted: true), "内部空路径段不同不计入")

    let percentEncoding = webdav("https://dav.example.com/a%2Fb/", "alice", "same-password")
    try require(!matches(percentEncoding, drive, encrypted: true), "URL 编码不同不计入")

    let query = webdav("https://dav.example.com/root/?folder=demo", "alice", "same-password")
    try require(!matches(query, drive, encrypted: true), "URL query 不同不计入")

    let userinfo = webdav("https://alice@dav.example.com/root/", "alice", "same-password")
    try require(!matches(userinfo, drive, encrypted: true), "URL userinfo 不同不计入")

    let unencrypted = webdav("https://dav.example.com/root/", "alice", "vault-password")
    try require(!matches(unencrypted, drive, encrypted: false), "未加密库不计入加密库数量")

    try require(webdav("https://dav.example.com/root/", "alice", "a").withoutSecrets
                == webdav("https://dav.example.com/root/", "alice", "b").withoutSecrets,
                "withoutSecrets 仅清密码且保留完整 WebDAV 源身份")
    if case .webdav(let cleanedConfig) = webdav("https://dav.example.com/root/", "alice", "a").withoutSecrets {
        try require(cleanedConfig.password == "", "withoutSecrets 返回非可选配置且密码为空")
    } else {
        try require(false, "withoutSecrets 应保留 WebDAV 配置类型")
    }

    let vaultWithoutConfig: StorageConfiguration? = nil
    try require(!matches(vaultWithoutConfig, drive, encrypted: true),
                "缺少 storageConfig 的旧记录不计入，避免 nil 与任意配置错配")

    var provider = SavedDrive(id: "alias-drive", name: "old", storageType: .webdav, config: drive.withoutSecrets)
    let originalProvider = provider
    provider.name = "家庭网盘"
    try require(provider.id == originalProvider.id && provider.identity == originalProvider.identity
                && provider.config == originalProvider.config && provider.createdAt == originalProvider.createdAt,
                "网盘别名不改变连接身份、配置或关联 ID")

    let vault = VaultInfo(id: "alias-vault", name: "old", storagePath: "/real-cloud-folder",
                          createdAt: Date(), storageType: .webdav, storageConfig: drive.withoutSecrets,
                          webdavURL: "https://dav.example.com/root/", webdavUsername: "alice",
                          isMounted: true, isEncrypted: true, isUnlocked: true, bookmarkData: Data([1]), isAutoMount: false)
    let renamed = vault.withDisplayName("工作资料")
    try require(renamed.name == "工作资料" && renamed.id == vault.id && renamed.storagePath == vault.storagePath
                && renamed.storageConfig == vault.storageConfig && renamed.storageType == vault.storageType
                && renamed.webdavURL == vault.webdavURL && renamed.webdavUsername == vault.webdavUsername
                && renamed.createdAt == vault.createdAt && renamed.isMounted == vault.isMounted
                && renamed.isUnlocked == vault.isUnlocked && renamed.isEncrypted == vault.isEncrypted
                && renamed.bookmarkData == vault.bookmarkData && renamed.isAutoMount == vault.isAutoMount,
                "库别名仅更改名称，保留全部连接、路径、身份与挂载状态")

    print("✅ All drive vault count identity regressions passed")
}

private struct DriveVaultCountIdentityFailure: Error {
    let message: String
}
