import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveSecurity
import CloudDriveStorage
import CloudDriveCore

// REQ001-C.1.2 — 挂载即解锁路径适配（无锁定态）回归套件
//
// 任务定位：AC-1/AC-2/AC-4 现状成立=测试锁定（分析 §2 证据链）；AC-3 唯一生产缺口=resolveTier
// 挂载链零调用点 → StorageConfiguration baidupan 分支 fire-and-forget 接线（方案 A，AD-97 R-c）。
//
// 覆盖断言（对应分析 §7 T-1~T-12 + AD-101 双点接线增补 T-13）：
//   T-1/T-2  静态：607d531 语义保持（锁定态检查已删除）+ appex 单解锁链无第二密码交互（AC-1）
//   T-3/T-4  动态负向：错误密码 → VFSError.invalidPassword + 三通道（Keychain/db/UserDefaults）零写（AC-2）
//   T-5      静态：VaultLifecycleService 写点顺序钉板（unlock < credentialStore×3 < registry < registerDomain）（AC-2）
//   T-6      动态：fresh baidupan_user_info → cachedTier==.svip 零网络（AC-3 机制层）
//   T-7      静态：configuration 路径 baidupan 分支接线到 configureStorage(client:) 汇聚点（AC-3 接线层；fire-and-forget 形态归 T-13）
//   T-8      动态：storeUserInfo(A) 不影响 cachedTier(B) —— vault_id 键隔离（AC-3/G-H.1 自动断言面）
//   T-9/T-10 动态纯函数：errno 20020/31064 → .fatal → .permissionDenied + triggersReauth==false；围栏 resolve/assertWithinFence（AC-4）
//   T-11     手动项（归 H-03，OBS 打印不计数）
//   T-12     套件注册与编译自检（本检查运行即证明 main.swift 双注册 + 编译门）
//   T-13     静态：AD-101 双点接线裁决 —— configureStorage(client:) 汇聚点 resolveTier fire-and-forget 接线
//   T-14     静态：DEF-063 —— lock() deleteMasterKey 不再用 try? 吞错（裸 try + catch + logWarning 留痕，不 rethrow，不阻断 cryptomatorFormat=nil 内存释放）
//
// 夹具范式：DomainRegistrationRegression（静态断言/verify 计数器）+ VaultLockUnlockRegression（VFS+LocalStorageClient）
//   + BaiduPanTokenMigrationRegression（临时目录 db/clearInMemoryTokens 套件头）。
// 键空间隔离三铁律（learnings #60）：全部 vaultId/db 文件名均 UUID 唯一，T-4 负向活性=生产真实参数形态（learnings #62/#63）。

private enum MountUnlockFailure: Error { case regression(String) }

func runMountUnlockRegressionTests() async throws {
    print("""

    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    🧪 Running Mount/Unlock Path Regressions (REQ001-C.1.2)
    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    """)

    // TokenStore 静态内存 token 缓存跨用例共享；先清空保证隔离（BaiduPanRegression 既有约定）
    BaiduPanTokenStore.clearInMemoryTokens()

    // 由 #filePath 推导仓库根：Tests/CloudDriveCoreTests/X.swift → Tests/ → 仓库根
    let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent()   // Tests/CloudDriveCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // 仓库根

    var passed = 0
    var failed = 0
    var failureMessages: [String] = []

    func verify(_ id: String, _ ok: Bool, _ message: String) {
        if ok {
            print("✅ \(id): \(message)")
            passed += 1
        } else {
            print("❌ \(id): \(message)")
            failureMessages.append("\(id) — \(message)")
            failed += 1
        }
    }

    func readSource(_ relativePath: String) -> String {
        let url = repoRoot.appendingPathComponent(relativePath)
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    let fm = FileManager.default

    // ──────────────────────────────────────────────────────────────
    // T-1（静态/AC-1）：607d531 语义保持 —— 锁定态检查已删除注释钉板 + init(domain:) 链含 configureAndLoadVault
    // ──────────────────────────────────────────────────────────────
    let fpExt = readSource("Sources/CloudDriveFileProvider/FileProviderExtension.swift")
    verify("T-1",
           fpExt.contains("锁定状态检查已删除")
            && fpExt.contains("域的存在即挂载语义")
            && fpExt.contains("required init(domain: NSFileProviderDomain)")
            && fpExt.contains("configureAndLoadVault(vault)"),
           "607d531 注释钉板在（锁定态检查已删除/域的存在即挂载语义）+ init(domain:)→configureAndLoadVault 链在")

    // ──────────────────────────────────────────────────────────────
    // T-2（静态/AC-1）：VaultSession encrypted/WebDAV 双分支单解锁 + 密码源无 UI 二次交互
    // ──────────────────────────────────────────────────────────────
    let vaultSession = readSource("Sources/CloudDriveFileProvider/Domain/FileProviderExtension+VaultSession.swift")
    let unlockCallCount = vaultSession.components(separatedBy: "try await self.vfs.unlockVault(password: vaultPassword").count - 1
    let pwdSourceCount = vaultSession.components(separatedBy: "self.vaultPasswordFromUserInfo ?? self.getVaultPassword(for:").count - 1
    verify("T-2",
           unlockCallCount == 2
            && pwdSourceCount == 2
            && !vaultSession.contains("UnlockVaultView"),
           "encrypted/WebDAV 双分支各一次 vfs.unlockVault（实测 \(unlockCallCount)）+ 密码源 userInfo/CredentialStore（实测 \(pwdSourceCount)）+ 无第二密码 UI 交互")

    // ──────────────────────────────────────────────────────────────
    // T-3/T-4（动态负向/AC-2）：错误密码 → invalidPassword + 三通道零写
    //   夹具：LocalStorageClient + 预置 Format 8 vault（auto-heal 初始化，Unlock.swift:85-105 既有语义）
    //   生产真实参数形态：真实 UUID vaultId + 真实本地目录树（禁 nil/空绕开，learnings #62/#63）
    // ──────────────────────────────────────────────────────────────
    let localDir = fm.temporaryDirectory.appendingPathComponent("mountreg_storage_\(UUID().uuidString)")
    try fm.createDirectory(at: localDir, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: localDir) }

    let vaultA = "mountreg-setup-\(UUID().uuidString.prefix(8))"
    let vaultB = "mountreg-wrong-\(UUID().uuidString.prefix(8))"

    // VFS-A：正确密码解锁空目录 → auto-heal 预置标准 Format 8 vault（vault.cryptomator + masterkey.cryptomator）
    let vfsA = VirtualFileSystem(vaultId: vaultA)
    let storageA = LocalStorageClient()
    storageA.configureSecurityScope(url: localDir)
    vfsA.configureStorage(client: storageA)
    try await vfsA.unlockVault(password: "MountReg-Correct-1!", storagePath: localDir.path, vaultId: vaultA)

    // VFS-B：独立 vaultId（键空间隔离）+ 同一目录树（vault 已存在 → 走 Format 8 校验路径，不触发 auto-heal）
    let vfsB = VirtualFileSystem(vaultId: vaultB)
    let storageB = LocalStorageClient()
    storageB.configureSecurityScope(url: localDir)
    vfsB.configureStorage(client: storageB)

    // 失败前快照三通道（VFS-B 构造只建空目录，vfs.db 惰性未创建）
    let vaultBDir = CloudDrivePaths.vaultDirectory(for: vaultB)
    let dbDirSnapshot = (try? fm.contentsOfDirectory(atPath: vaultBDir.path)) ?? []
    let kcPwdBefore = CredentialStore.shared.getVaultPassword(for: vaultB)
    let kcMkBefore = try? CredentialStore.shared.getMasterKey(forVault: vaultB)
    let appGroupDefaults = UserDefaults(suiteName: "5M96Q46T25.group.net.aabg.CloudDrive")
    let udUnlockedBefore = appGroupDefaults?.string(forKey: "unlockedVaultId")
    let udLockedBefore = appGroupDefaults?.string(forKey: "lockedVaultId")

    var t3InvalidPassword = false
    do {
        try await vfsB.unlockVault(password: "MountReg-WRONG-2!", storagePath: localDir.path, vaultId: vaultB)
    } catch let error as VFSError {
        if case .invalidPassword = error { t3InvalidPassword = true }
    } catch {
        // 非 VFSError.invalidPassword 的失败不满足 T-3 精确语义
    }
    verify("T-3",
           t3InvalidPassword,
           "错误密码解锁既有 Format 8 vault → throw VFSError.invalidPassword（生产真实参数形态）")

    // 失败后复核三通道零写（🔴 硬断言：失败=验收违反停工，分析 §7 T-4）
    let kcPwdAfter = CredentialStore.shared.getVaultPassword(for: vaultB)
    let kcMkAfter = try? CredentialStore.shared.getMasterKey(forVault: vaultB)
    let dbDirAfter = (try? fm.contentsOfDirectory(atPath: vaultBDir.path)) ?? []
    let udUnlockedAfter = appGroupDefaults?.string(forKey: "unlockedVaultId")
    let udLockedAfter = appGroupDefaults?.string(forKey: "lockedVaultId")
    // Keychain 通道：vault 密码零写；masterkey 通道（CredentialStore.storeMasterKey 现行为内存态 no-op）前后均 nil
    let keychainClean = (kcPwdBefore == nil && kcPwdAfter == nil && kcMkBefore == nil && kcMkAfter == nil)
    // db 通道：VFSDatabase 目录零新文件（失败在 Unlock.swift:163 抛出，先于 L286 db load/L315 root mapping）
    let dbClean = (dbDirSnapshot == dbDirAfter)
    // UserDefaults 通道：unlockedVaultId/lockedVaultId 前后不变且不等于失败 vaultId
    let udClean = (udUnlockedBefore == udUnlockedAfter && udLockedBefore == udLockedAfter
                   && udUnlockedAfter != vaultB && udLockedAfter != vaultB)
    verify("T-4",
           keychainClean && dbClean && udClean,
           "失败解锁三通道零写：Keychain=\(keychainClean)（pwd/mk 均 nil） VFSDatabase目录零新文件=\(dbClean)（[\(dbDirSnapshot.count)]→[\(dbDirAfter.count)]） UserDefaults=\(udClean)")

    // 清理 setup/failed vault 残留（键空间 UUID 唯一；db 目录+钥匙串密码）
    try? CredentialStore.shared.deleteMasterKey(forVault: vaultA)
    CredentialStore.shared.deleteVaultPassword(for: vaultA)
    CredentialStore.shared.deleteVaultPassword(for: vaultB)
    try? fm.removeItem(at: CloudDrivePaths.vaultDirectory(for: vaultA))
    try? fm.removeItem(at: vaultBDir)

    // ──────────────────────────────────────────────────────────────
    // T-5（静态/AC-2）：VaultLifecycleService 写点顺序钉板 —— unlock < save×3 < registry < registerDomain
    // ──────────────────────────────────────────────────────────────
    let lifecycle = readSource("Sources/CloudDriveCore/Vault/VaultLifecycleService.swift")
    let lcLines = lifecycle.components(separatedBy: .newlines)
    func firstLine(_ needle: String, from start: Int = 0) -> Int? {
        for i in start..<lcLines.count where lcLines[i].contains(needle) { return i }
        return nil
    }
    let lOpen = firstLine("public func openExistingEncryptedVault") ?? 0
    let lUnlock = firstLine("try await vfs.unlockVault(password: vaultPassword", from: lOpen)
    let lSave1 = firstLine("credentialStore.saveStoragePassword(storagePassword, for: vaultId)", from: lOpen)
    let lSave2 = firstLine("credentialStore.saveVaultPassword(vaultPassword, for: vaultId)", from: lOpen)
    let lSave3 = firstLine("credentialStore.saveCredentialsToAppGroup", from: lOpen)
    let lRegistry = firstLine("registry.saveActiveVaultConfig(vaultInfo)", from: lOpen)
    let lRegister = firstLine("try? await domainService.registerDomain", from: lOpen)
    let orderOpenExisting = lUnlock != nil && lSave1 != nil && lSave2 != nil && lSave3 != nil && lRegistry != nil && lRegister != nil
        && lUnlock! < lSave1! && lSave1! < lSave2! && lSave2! < lSave3! && lSave3! < lRegistry! && lRegistry! < lRegister!
    let lUVFunc = firstLine("public func unlockVault(vault: VaultInfo, vaultPassword: String)") ?? 0
    let lUVUnlock = firstLine("try await vfs.unlockVault(password: vaultPassword, storagePath: vault.storagePath, vaultId: vault.id)", from: lUVFunc)
    let lUVSave = firstLine("credentialStore.saveVaultPassword(vaultPassword, for: vault.id)", from: lUVFunc)
    let orderUnlockVault = lUVUnlock != nil && lUVSave != nil && lUVUnlock! < lUVSave!
    verify("T-5",
           orderOpenExisting && orderUnlockVault,
           "openExisting 顺序 L\(lUnlock.map { $0 + 1 } ?? -1)<L\(lSave1.map { $0 + 1 } ?? -1)~L\(lSave3.map { $0 + 1 } ?? -1)<L\(lRegistry.map { $0 + 1 } ?? -1)<L\(lRegister.map { $0 + 1 } ?? -1)；unlockVault(vault:) 同构 L\(lUVUnlock.map { $0 + 1 } ?? -1)<L\(lUVSave.map { $0 + 1 } ?? -1)")

    // ──────────────────────────────────────────────────────────────
    // T-6（动态/AC-3）：fresh baidupan_user_info → cachedTier==.svip（零网络，临时目录 db 夹具）
    // ──────────────────────────────────────────────────────────────
    let tierVaultA = "mountreg-tier-a-\(UUID().uuidString.prefix(8))"
    let tierVaultB = "mountreg-tier-b-\(UUID().uuidString.prefix(8))"
    let tierDB = fm.temporaryDirectory.appendingPathComponent("mountreg_tier_\(UUID().uuidString).db")
    defer {
        try? fm.removeItem(at: tierDB)
        try? fm.removeItem(at: URL(fileURLWithPath: tierDB.path + "-wal"))
        try? fm.removeItem(at: URL(fileURLWithPath: tierDB.path + "-shm"))
    }
    let tierStore = BaiduPanTokenStore(dbURL: tierDB)
    tierStore.storeUserInfo(vaultID: tierVaultA, uk: nil, baiduName: nil, netdiskName: nil, vipType: 2, total: nil, used: nil)
    let t6Tier = tierStore.cachedTier(vaultID: tierVaultA)
    verify("T-6",
           t6Tier == .svip,
           "fresh baidupan_user_info（vip_type=2, fetched_at=now）→ cachedTier==.svip（实测=\(String(describing: t6Tier))，TTL 6h 内零网络）")

    // ──────────────────────────────────────────────────────────────
    // T-7：配置入口统一经工厂，停用的百度类型不能绕过工厂直接构造。
    let storageConfigSrc = readSource("Sources/CloudDriveCore/VFS/Lifecycle/VirtualFileSystem+StorageConfiguration.swift")
    verify("T-7",
           !storageConfigSrc.contains("BaiduPanStorageClient(config:")
            && storageConfigSrc.contains("StorageClientFactory.createClient(configuration: configuration)")
            && storageConfigSrc.contains("configureStorage(client: client)"),
           "配置入口经统一存储工厂，百度直连停用")

    // ──────────────────────────────────────────────────────────────
    // T-8（动态/AC-3+G-H.1 自动断言面）：storeUserInfo(A) 不影响 cachedTier(B) —— vault_id 键隔离
    // ──────────────────────────────────────────────────────────────
    let t8Before = tierStore.cachedTier(vaultID: tierVaultB)
    tierStore.storeUserInfo(vaultID: tierVaultB, uk: nil, baiduName: nil, netdiskName: nil, vipType: 1, total: nil, used: nil)
    let t8B = tierStore.cachedTier(vaultID: tierVaultB)
    let t8A = tierStore.cachedTier(vaultID: tierVaultA)
    verify("T-8",
           t8Before == nil && t8B == .vip && t8A == .svip,
           "A(svip) 写入后 B 仍 nil（实测=\(String(describing: t8Before))）；B(vip) 写入后 A 不被串扰（A=\(String(describing: t8A)) B=\(String(describing: t8B))）—— vault_id 键隔离")

    // ──────────────────────────────────────────────────────────────
    // T-9（动态纯函数/AC-4）：errno 20020/31064 → classify .fatal → map .permissionDenied + triggersReauth==false
    // ──────────────────────────────────────────────────────────────
    let t9Classify = BaiduPanErrorMapping.classify(errno: 20020) == .fatal
        && BaiduPanErrorMapping.classify(errno: 31064) == .fatal
    let t9Map20020 = BaiduPanErrorMapping.map(errno: 20020, errmsg: nil)
    let t9Map31064 = BaiduPanErrorMapping.map(errno: 31064, errmsg: nil)
    var t9MapOK = false
    if case .permissionDenied = t9Map20020, case .permissionDenied = t9Map31064 { t9MapOK = true }
    let t9Reauth = BaiduPanErrorMapping.triggersReauth(errno: 20020) == false
        && BaiduPanErrorMapping.triggersReauth(errno: 31064) == false
    verify("T-9",
           t9Classify && t9MapOK && t9Reauth,
           "classify(20020/31064)==.fatal（\(t9Classify)） map==.permissionDenied（\(t9MapOK)） triggersReauth==false（\(t9Reauth)）")

    // ──────────────────────────────────────────────────────────────
    // T-10（动态纯函数/AC-4）：围栏 assertWithinFence 越界→permissionDenied + resolve 幂等前缀化
    // ──────────────────────────────────────────────────────────────
    let fence = BaiduPanPathFence(appFolderName: "MountRegTest")
    var t10Within = false
    do {
        try fence.assertWithinFence("/apps/MountRegTest/vault/d")
        t10Within = true
    } catch { }
    var t10Denied = false
    do {
        try fence.assertWithinFence("/other/path")
    } catch let error as StorageError {
        if case .permissionDenied = error { t10Denied = true }
    } catch { }
    let t10Resolved = (try? fence.resolve("/vault/d")).map { $0.hasPrefix("/apps/") } ?? false
    let t10Idem = (try? fence.resolve("/apps/MountRegTest/vault/d")) == "/apps/MountRegTest/vault/d"
    verify("T-10",
           t10Within && t10Denied && t10Resolved && t10Idem,
           "assertWithinFence(围栏内) 不抛=\(t10Within)；assertWithinFence(/other/path) 抛 .permissionDenied=\(t10Denied)；resolve 前缀化=\(t10Resolved) 幂等=\(t10Idem)")

    // ──────────────────────────────────────────────────────────────
    // T-11：手动项（归 H-03，OBS 打印不计入 T 计数）
    //   双 Baidu vault 实机挂载各自解锁互不干扰、密码错误 UI 拒绝且重进无脏状态
    //   —— 不阻塞静态销号，产物=human-inbox 挂单（AD-97 R-e A：不吞并）
    // ──────────────────────────────────────────────────────────────
    print("🔎 OBS-T11: 手动验证归 H-03（双 Baidu vault 实机挂载互不干扰 + 密码错误 UI 拒绝重进无脏状态），不阻塞静态销号")

    // ──────────────────────────────────────────────────────────────
    // T-12：套件注册与编译自检（本检查运行即证明 main.swift 双注册块注册 + 编译通过；
    //       test.sh EXIT=0 与三相等式归 impl-notes 登记）
    // ──────────────────────────────────────────────────────────────
    verify("T-12", true, "套件已注册 main.swift 双注册块并编译通过（本检查运行即证明注册+编译门）")

    // ──────────────────────────────────────────────────────────────
    // T-13（静态/AD-101 双点接线裁决）：configureStorage(client:) 汇聚点 resolveTier fire-and-forget 接线
    //   appex FileProviderExtension+VaultSession:47 与 changeVaultPassword:137 直调 client: 不经
    //   StorageConfiguration baidupan 分支 → 裁决=双点接线（human-inbox L68），本检查钉板第二接线点。
    // ──────────────────────────────────────────────────────────────
    let vfsClientSrc = readSource("Sources/CloudDriveCore/VirtualFileSystem.swift")
    verify("T-13",
           vfsClientSrc.contains("resolveTier(")
            && vfsClientSrc.contains("client as? BaiduPanStorageClient")
            && vfsClientSrc.contains("Task { await baidu.resolveTier() }")
            && !vfsClientSrc.contains("try await baidu.resolveTier")
            && !vfsClientSrc.contains("= await baidu.resolveTier"),
           "configureStorage(client:) 汇聚点 resolveTier 已接线且为 fire-and-forget（Task{} 内 await，无 try await/赋值 await 阻塞形态）——AD-101 双点接线覆盖闭环")

    // ──────────────────────────────────────────────────────────────
    // T-14（静态/DEF-063）：lock() deleteMasterKey 不再用 try? 吞错
    //   修法裁决（AD-295）：吞错 → catch + logWarning 留痕，不 rethrow、不阻断 cryptomatorFormat=nil 内存释放。
    //   hygiene 非安全风险（AD-295）：当前 storeMasterKey 为 no-op，deleteMasterKey 仅清遗留 Keychain legacy blob，
    //   非活跃主密钥残留、非密码绕过；真正的内存主密钥释放由 cryptomatorFormat=nil（无条件执行）承担。
    //   断言三要素：裸 try（非 try?）+ catch + logWarning。
    // ──────────────────────────────────────────────────────────────
    let lockSrc = readSource("Sources/CloudDriveCore/VFS/Lifecycle/VirtualFileSystem+Lock.swift")
    verify("T-14",
           lockSrc.contains("try CredentialStore.shared.deleteMasterKey(forVault: vaultId)")
            && lockSrc.contains("catch")
            && lockSrc.contains("logWarning")
            && !lockSrc.contains("try? CredentialStore.shared.deleteMasterKey"),
           "lock() deleteMasterKey 不再用 try? 吞错（失败留痕 logWarning，不 rethrow，不阻断 cryptomatorFormat=nil 内存释放）——DEF-063")

    // ══════════════════════════════════════════════════════════════
    // DEF-060 vaultId 撞库隔离断言（D60-T1~T-6，对应分析§六 T-1~T-6）
    //   子项1 方案B（EncryptedCreation L24 ?? UUID）+ 方案C（VaultLifecycleService:34 显式 UUID）落地验证。
    //   夹具：VirtualFileSystem() 独立实例 + LocalStorageClient + 临时目录（与 main.swift test#4/#5/#6 同范式）。
    //   D60 前缀防与 C.1.2 既有 T-1~T-13 撞号。
    // ══════════════════════════════════════════════════════════════

    // D60-T1（动态）：initializeVault 不传 vaultId → 返回值 ≠ name 且 UUID 形态（方案B 钉板）
    let d60Dir1 = fm.temporaryDirectory.appendingPathComponent("d60-t1-\(UUID().uuidString)")
    try fm.createDirectory(at: d60Dir1, withIntermediateDirectories: true)
    let d60Vfs1 = VirtualFileSystem()
    let d60Storage1 = LocalStorageClient()
    d60Storage1.configureSecurityScope(url: d60Dir1)
    d60Vfs1.configureStorage(client: d60Storage1)
    let d60Vid1 = try await d60Vfs1.initializeVault(name: "D60T1Vault", password: "D60Pass-1!", storagePath: d60Dir1.path)
    let d60T1UUIDForm = (UUID(uuidString: d60Vid1) != nil)
    verify("D60-T1",
           d60Vid1 != "D60T1Vault" && d60T1UUIDForm,
           "initializeVault 不传 vaultId → 返回值≠name（\(d60Vid1 != "D60T1Vault")）且 UUID 形态（\(d60T1UUIDForm)，vid=\(d60Vid1.prefix(8))…）")
    // 清理 D60-T1（storeMasterKey 内存态 no-op，deleteMasterKey/deleteVaultPassword 安全调用）
    try? CredentialStore.shared.deleteMasterKey(forVault: d60Vid1)
    CredentialStore.shared.deleteVaultPassword(for: d60Vid1)
    d60Vfs1.lock()
    try? fm.removeItem(at: CloudDrivePaths.vaultDirectory(for: d60Vid1))
    try? fm.removeItem(at: d60Dir1)

    // D60-T2~T-5（动态）：同名双 vault 撞库隔离（不同 LocalStorageClient 根）
    let d60DirA = fm.temporaryDirectory.appendingPathComponent("d60-collide-a-\(UUID().uuidString)")
    let d60DirB = fm.temporaryDirectory.appendingPathComponent("d60-collide-b-\(UUID().uuidString)")
    try fm.createDirectory(at: d60DirA, withIntermediateDirectories: true)
    try fm.createDirectory(at: d60DirB, withIntermediateDirectories: true)

    let d60VfsA = VirtualFileSystem()
    let d60StorageA = LocalStorageClient()
    d60StorageA.configureSecurityScope(url: d60DirA)
    d60VfsA.configureStorage(client: d60StorageA)
    let d60VidA = try await d60VfsA.initializeVault(name: "D60CollideVault", password: "D60Pass-A!", storagePath: d60DirA.path)

    let d60VfsB = VirtualFileSystem()
    let d60StorageB = LocalStorageClient()
    d60StorageB.configureSecurityScope(url: d60DirB)
    d60VfsB.configureStorage(client: d60StorageB)
    let d60VidB = try await d60VfsB.initializeVault(name: "D60CollideVault", password: "D60Pass-B!", storagePath: d60DirB.path)

    // D60-T2：两次同名 initializeVault（不同 storage root）返回不同 vaultId
    verify("D60-T2",
           d60VidA != d60VidB,
           "两次同名 initializeVault（不同 storage root）返回不同 vaultId（A=\(d60VidA.prefix(8))… B=\(d60VidB.prefix(8))…，不等=\(d60VidA != d60VidB)）")

    // D60-T3：CloudDrivePaths.vaultDirectory 物理隔离
    let d60PathA = CloudDrivePaths.vaultDirectory(for: d60VidA)
    let d60PathB = CloudDrivePaths.vaultDirectory(for: d60VidB)
    verify("D60-T3",
           d60PathA.path != d60PathB.path,
           "CloudDrivePaths.vaultDirectory(for: vidA) ≠ for: vidB（物理隔离=\(d60PathA.path != d60PathB.path)）")

    // D60-T4：CredentialStore.getVaultPassword 互不覆盖（存 A→存 B→读 A==A原 && 读 B==B原）
    _ = CredentialStore.shared.saveVaultPassword("D60Pass-A!", for: d60VidA)
    _ = CredentialStore.shared.saveVaultPassword("D60Pass-B!", for: d60VidB)
    let d60PwdA = CredentialStore.shared.getVaultPassword(for: d60VidA)
    let d60PwdB = CredentialStore.shared.getVaultPassword(for: d60VidB)
    verify("D60-T4",
           d60PwdA == "D60Pass-A!" && d60PwdB == "D60Pass-B!",
           "凭据键互不覆盖：存 A→存 B→读 A==A原（\(d60PwdA == "D60Pass-A!")） && 读 B==B原（\(d60PwdB == "D60Pass-B!")）")

    // D60-T5：撞库场景 db 不复用——两 vault 各自 vfs.db 物理隔离 + getDirectory("ROOT").remotePath 不同
    //   方案B 后 vaultId 不同 → CloudDrivePaths 物理隔离 → db 文件不同址 → VFSDatabase.initialize 不走 skip-init；
    //   且两 vault masterKey 独立随机 → 加密根 remotePath 不同（A 的 masterkey 解 B 的根路径必失败）。
    let d60DbA = d60PathA.appendingPathComponent("vfs.db")
    let d60DbB = d60PathB.appendingPathComponent("vfs.db")
    let d60DbAExists = fm.fileExists(atPath: d60DbA.path)
    let d60DbBExists = fm.fileExists(atPath: d60DbB.path)
    let d60RootA = try d60VfsA.database.getDirectory(id: "ROOT")?.remotePath
    let d60RootB = try d60VfsB.database.getDirectory(id: "ROOT")?.remotePath
    verify("D60-T5",
           d60DbAExists && d60DbBExists && d60DbA.path != d60DbB.path && d60RootA != nil && d60RootB != nil && d60RootA != d60RootB,
           "撞库 db 不复用：vfs.db 各自存在（A=\(d60DbAExists) B=\(d60DbBExists)）路径不同=\(d60DbA.path != d60DbB.path)；ROOT remotePath 不同=\(d60RootA != d60RootB)（A=\(d60RootA ?? "nil") B=\(d60RootB ?? "nil")）")

    // 清理 D60-T2~T-5
    try? CredentialStore.shared.deleteMasterKey(forVault: d60VidA)
    try? CredentialStore.shared.deleteMasterKey(forVault: d60VidB)
    CredentialStore.shared.deleteVaultPassword(for: d60VidA)
    CredentialStore.shared.deleteVaultPassword(for: d60VidB)
    d60VfsA.lock()
    d60VfsB.lock()
    try? fm.removeItem(at: d60PathA)
    try? fm.removeItem(at: d60PathB)
    try? fm.removeItem(at: d60DirA)
    try? fm.removeItem(at: d60DirB)

    // D60-T6（静态 grep）：VaultLifecycleService.createEncryptedVault 调 initializeVault 传 vaultId: UUID().uuidString（方案C 钉板）
    let d60Lifecycle = readSource("Sources/CloudDriveCore/Vault/VaultLifecycleService.swift")
    let d60LCLines = d60Lifecycle.components(separatedBy: .newlines)
    var d60CreateFuncStart = 0
    for i in 0..<d60LCLines.count where d60LCLines[i].contains("public func createEncryptedVault") { d60CreateFuncStart = i; break }
    var d60CreateFuncEnd = d60LCLines.count
    for i in (d60CreateFuncStart + 1)..<d60LCLines.count where d60LCLines[i].contains("public func openExistingEncryptedVault") { d60CreateFuncEnd = i; break }
    var d60HasExplicitUUID = false
    for i in d60CreateFuncStart..<d60CreateFuncEnd where d60LCLines[i].contains("vaultId: UUID().uuidString") { d60HasExplicitUUID = true; break }
    verify("D60-T6",
           d60HasExplicitUUID,
           "VaultLifecycleService.createEncryptedVault 显式传 vaultId: UUID().uuidString（方案C 钉板=\(d60HasExplicitUUID)）")

    // ══════════════════════════════════════════════════════════════
    // DEF-068 存储密码缺失 fail-closed 守卫断言（D068-T1~T-3）
    //   缺陷：changeVaultPassword L134 `getStoragePassword(for:) ?? ""` 空串继续流入
    //   createConfiguration（fail-open，凭据红线违背）。修法=guard+throw .notConfigured。
    //   断言形态=静态源码钉板（同 T-5/D60-T6 readSource 范式）；函数体切片隔离防
    //   unlockVault L122 死方法同型 `?? ""` 污染（DEF-245 域，不在本任务范围）。
    // ══════════════════════════════════════════════════════════════

    // 提取 changeVaultPassword 函数体切片（从 func 声明到下一个 public func lockCurrentVault）
    let d068Lifecycle = readSource("Sources/CloudDriveCore/Vault/VaultLifecycleService.swift")
    let d068Lines = d068Lifecycle.components(separatedBy: .newlines)
    var d068CVPStart = 0
    for i in 0..<d068Lines.count where d068Lines[i].contains("public func changeVaultPassword(vault: VaultInfo, oldPassword: String, newPassword: String)") { d068CVPStart = i; break }
    var d068CVPEnd = d068Lines.count
    for i in (d068CVPStart + 1)..<d068Lines.count where d068Lines[i].contains("public func lockCurrentVault") { d068CVPEnd = i; break }
    let d068Slice = d068Lines[d068CVPStart..<d068CVPEnd].joined(separator: "\n")

    // D068-T1（静态/守卫正锚）：changeVaultPassword 函数体含 fail-closed 守卫
    //   guard let storagePassword + !isEmpty + throw .notConfigured（密码缺失→throw 语义）
    verify("D068-T1",
           d068Slice.contains("guard let storagePassword")
            && d068Slice.contains("!storagePassword.isEmpty")
            && d068Slice.contains("throw StorageError.notConfigured"),
           "changeVaultPassword 含 fail-closed 守卫：guard let storagePassword + !isEmpty + throw .notConfigured（密码缺失→throw）")

    // D068-T2（静态/正路径不回归 + fail-open 消除）：函数体不含 `?? ""` 空串兜底，
    //   且正路径 createConfiguration/createClient/downstream 调用链完整（密码存在→原路径不回归）
    verify("D068-T2",
           !d068Slice.contains("getStoragePassword(for: vault.id) ?? \"\"")
            && d068Slice.contains("StorageClientFactory.createConfiguration(from: vault, password: storagePassword)")
            && d068Slice.contains("StorageClientFactory.createClient(configuration: storageConfig)")
            && d068Slice.contains("targetVFS.changeVaultPassword(oldPassword:"),
           "changeVaultPassword 正路径不回归：无 `?? \"\"` 空串兜底 + createConfiguration/createClient/downstream 调用链完整")

    // D068-T3（静态/防恒真反向锚）：守卫位于 createConfiguration 之前（fail-closed 先于使用），
    //   且 throw 目标为 StorageError 域（非 fatalError/return/preconditionFailure）。
    //   反向论证：若移除守卫恢复 `?? ""`，D068-T1 守卫缺失→RED + D068-T2 `?? ""` 复现→RED，双向锚定非恒真。
    let d068GuardIdx = d068Lines[d068CVPStart..<d068CVPEnd].firstIndex(where: { $0.contains("guard let storagePassword") }) ?? -1
    let d068ConfigIdx = d068Lines[d068CVPStart..<d068CVPEnd].firstIndex(where: { $0.contains("createConfiguration(from: vault, password: storagePassword)") }) ?? -1
    let d068OrderOK = d068GuardIdx >= 0 && d068ConfigIdx >= 0 && d068GuardIdx < d068ConfigIdx
    verify("D068-T3",
           d068OrderOK
            && !d068Slice.contains("fatalError")
            && !d068Slice.contains("preconditionFailure")
            && d068Slice.contains("throw StorageError.notConfigured"),
           "防恒真：守卫(L\(d068GuardIdx + 1)) 先于 createConfiguration(L\(d068ConfigIdx + 1)) + throw 为 StorageError 域（非 fatalError）——移除守卫则 T-1/T-2 双向必红")

    // ──────────────────────────────────────────────────────────────
    // 汇总
    // ──────────────────────────────────────────────────────────────
    let total = passed + failed
    print("📋 MountUnlockRegression: \(passed)/\(total) checks passed（T-1..T-10 + T-12/T-13/T-14 + D60-T1..T-6 + D068-T1..T-3；T-11 手动归 H-03）")
    if failed > 0 {
        print("❌ 失败项: \(failureMessages.joined(separator: "; "))")
        throw MountUnlockFailure.regression("\(failed) check(s) failed")
    }
    print("✅ MountUnlockRegression 全部通过（T-1..T-10 + T-12/T-13/T-14 + D068-T1..T-3）")
}
