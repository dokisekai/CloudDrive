import Foundation

// DEF-246 / AD-307 ④ — 通知通道明文秘密整改回归套件（DEF-084 姊妹车道，同罪同批闭环）
//
// 背景：DistributedNotificationCenter 无访问控制，同用户任意进程可 addObserver 嗅探 userInfo——
//   AppState+UnlockVault/AppState+Refresh 生产侧曾明文投递 baiduToken/vaultPassword/storagePassword
//   （+webdavPassword 第四键），FileProviderExtension.handleVaultUnlocked 消费侧三分支接收并经
//   CredentialStore.saveBaiduPanToken/saveVaultPassword/saveStoragePassword 向加密 db 回种——
//   只修域通道（DEF-084）不修本通道=秘密经通知重新注入，修复无效化（AD-307 ④ 同批闭环依据）。
//   整改=生产方降级 vaultId-only + 消费方删三明文分支（保留 vaultId 过滤与 handleVaultUnlockedSignal 收尾），
//   appex 唤醒后由 DomainConfiguration.resolve → 组容器加密 db（CredentialsDB）自读凭据。
//
// 任务定位：验证型套件（静态文本锚 T-1~T-6，既有 DomainSecretChannelRegression 范式）。
//   AppState×2 属 CloudDriveApp target（本环境不可编译，learnings #35/#83 盲区）——
//   静态锚正是为该盲区设计的车道内机器可验防线（人工静态审查节见 impl-notes §7）。
// 仓库根由 #filePath 推导；T-3/T-4 正向锚兼任防空读恒真锚（文件读空则 T-3/T-4 必 FAIL，
//   T-1/T-2 负向锚不给空读假绿机会——与 DEF-084 套件 T-3 兼任设计同型）。

private enum NotificationSecretChannelFailure: Error { case regression(String) }

func runNotificationSecretChannelRegression() async throws {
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

    let unlockText = readSource("Sources/CloudDrive/Application/AppState+UnlockVault.swift")
    let refreshText = readSource("Sources/CloudDrive/Application/AppState+Refresh.swift")
    let fpeText = readSource("Sources/CloudDriveFileProvider/FileProviderExtension.swift")

    // ──────────────────────────────────────────────────────────────
    // T-1：生产侧四秘密键注入点全灭（AD-307 ④ 验收核心，负向锚 ×4，双文件同查）
    //   防恒真推演：若 AppState 秘密注入复活（任一 unlockUserInfo["<key>"] 回归），
    //   对应子锚 contains==true → 该子锚必 FAIL。
    // ──────────────────────────────────────────────────────────────
    let t1a = !unlockText.contains("unlockUserInfo[\"baiduToken\"]") && !refreshText.contains("unlockUserInfo[\"baiduToken\"]")
    let t1b = !unlockText.contains("unlockUserInfo[\"vaultPassword\"]") && !refreshText.contains("unlockUserInfo[\"vaultPassword\"]")
    let t1c = !unlockText.contains("unlockUserInfo[\"storagePassword\"]") && !refreshText.contains("unlockUserInfo[\"storagePassword\"]")
    let t1d = !unlockText.contains("unlockUserInfo[\"webdavPassword\"]") && !refreshText.contains("unlockUserInfo[\"webdavPassword\"]")
    verify("T-1a", t1a, "生产侧无 unlockUserInfo[\"baiduToken\"] 注入（UnlockVault+Refresh 双文件）")
    verify("T-1b", t1b, "生产侧无 unlockUserInfo[\"vaultPassword\"] 注入（双文件）")
    verify("T-1c", t1c, "生产侧无 unlockUserInfo[\"storagePassword\"] 注入（双文件）")
    verify("T-1d", t1d, "生产侧无 unlockUserInfo[\"webdavPassword\"] 注入（第四键，双文件）")

    // ──────────────────────────────────────────────────────────────
    // T-2：消费侧三明文分支全灭（负向锚 ×4）+ 死 setter 随删锚
    //   防恒真推演：若 FPE 消费分支复活，note.userInfo?["<key>"] 形态必复现 → 子锚 FAIL。
    // ──────────────────────────────────────────────────────────────
    let t2a = !fpeText.contains("note.userInfo?[\"baiduToken\"]")
    let t2b = !fpeText.contains("note.userInfo?[\"vaultPassword\"]")
    let t2c = !fpeText.contains("note.userInfo?[\"storagePassword\"]") && !fpeText.contains("note.userInfo?[\"webdavPassword\"]")
    let t2d = !fpeText.contains("setVaultPasswordFromUserInfo") && !fpeText.contains("setWebdavPasswordFromUserInfo")
    verify("T-2a", t2a, "消费侧无 note.userInfo?[\"baiduToken\"] 分支")
    verify("T-2b", t2b, "消费侧无 note.userInfo?[\"vaultPassword\"] 分支")
    verify("T-2c", t2c, "消费侧无 note.userInfo?[\"storagePassword\"]/[\"webdavPassword\"] 分支（含回退形态）")
    verify("T-2d", t2d, "零调用点死 setter 随删（setVaultPasswordFromUserInfo/setWebdavPasswordFromUserInfo 零残留）")

    // ──────────────────────────────────────────────────────────────
    // T-3：vaultId-only 正向锚（防过度切除致扩展收不到解锁信号；兼任源文件防空读恒真锚）
    // ──────────────────────────────────────────────────────────────
    let t3a = unlockText.contains("[\"vaultId\": vaultId]")
        && unlockText.contains("postNotificationName(")
        && unlockText.contains("net.aabg.CloudDrive.vaultUnlocked")
    let t3b = refreshText.contains("[\"vaultId\": vault.id]")
        && refreshText.contains("postNotificationName(")
        && refreshText.contains("net.aabg.CloudDrive.vaultUnlocked")
    verify("T-3a", t3a, "UnlockVault 保留 vaultId 键+通知 post 调用（vaultId=\(unlockText.contains("[\"vaultId\": vaultId]")), post=\(unlockText.contains("postNotificationName(")))")
    verify("T-3b", t3b, "Refresh 保留 vaultId 键+通知 post 调用（vaultId=\(refreshText.contains("[\"vaultId\": vault.id]")), post=\(refreshText.contains("postNotificationName(")))")

    // ──────────────────────────────────────────────────────────────
    // T-4：FPE 收尾链有序锚——handleVaultUnlocked 净身=vaultId 过滤+handleVaultUnlockedSignal() 收尾
    //   （函数签名 → vaultId 过滤 → signal 收尾调用 → 函数收尾，四锚点有序；兼任 FPE 防空读恒真锚）
    // ──────────────────────────────────────────────────────────────
    let sigIdx = fpeText.range(of: "func handleVaultUnlocked(_ note: Notification) {")?.lowerBound
    let filterIdx = sigIdx.flatMap { fpeText.range(of: "note.userInfo?[\"vaultId\"] as? String", range: $0..<fpeText.endIndex)?.lowerBound }
    let signalIdx = filterIdx.flatMap { fpeText.range(of: "handleVaultUnlockedSignal()", range: $0..<fpeText.endIndex)?.lowerBound }
    let closeIdx = signalIdx.flatMap { fpeText.range(of: "\n    }", range: $0..<fpeText.endIndex)?.lowerBound }
    verify("T-4", sigIdx != nil && filterIdx != nil && signalIdx != nil && closeIdx != nil,
           "handleVaultUnlocked 净身链有序（签名=\(sigIdx != nil), vaultId过滤=\(filterIdx != nil), signal收尾=\(signalIdx != nil), 函数收尾=\(closeIdx != nil)）")

    // ──────────────────────────────────────────────────────────────
    // T-5：B5-F23 通知侧消解验证——FPE needsReauth 恒 false 硬编码归零（带/不带空格双形态）
    // ──────────────────────────────────────────────────────────────
    let t5 = !fpeText.contains("needsReauth: false") && !fpeText.contains("needsReauth:false")
    verify("T-5", t5, "needsReauth 恒 false 硬编码通知侧归零（带空格=\(!fpeText.contains("needsReauth: false")), 不带空格=\(!fpeText.contains("needsReauth:false"))）")

    // ──────────────────────────────────────────────────────────────
    // T-6：回种链死锚——通知不再向 db 回种秘密（handleVaultUnlocked 五族回种调用全灭）
    //   范围=FileProviderExtension.swift 全文件（app 侧 saveVaultPassword 等合法 db 正道不受影响）
    // ──────────────────────────────────────────────────────────────
    let t6 = !fpeText.contains("saveBaiduPanToken")
        && !fpeText.contains("saveVaultPassword(")
        && !fpeText.contains("saveStoragePassword(")
        && !fpeText.contains("setInMemoryToken")
        && !fpeText.contains("saveAuthorized")
    verify("T-6", t6, "回种链全灭（saveBaiduPanToken=\(!fpeText.contains("saveBaiduPanToken")), saveVaultPassword=\(!fpeText.contains("saveVaultPassword(")), saveStoragePassword=\(!fpeText.contains("saveStoragePassword(")), setInMemoryToken=\(!fpeText.contains("setInMemoryToken")), saveAuthorized=\(!fpeText.contains("saveAuthorized"))）")

    // ──────────────────────────────────────────────────────────────
    // 汇总
    // ──────────────────────────────────────────────────────────────
    let total = passed + failed
    print("📋 NotificationSecretChannelRegression: \(passed)/\(total) checks passed（T-1a~d + T-2a~d + T-3a/b + T-4 + T-5 + T-6 静态锚）")
    if failed > 0 {
        print("❌ 失败项: \(failureMessages.joined(separator: "; "))")
        throw NotificationSecretChannelFailure.regression("\(failed) check(s) failed")
    }
    print("✅ NotificationSecretChannelRegression 全部通过（DEF-246 / AD-307 ④ 同罪裁定）")
}
