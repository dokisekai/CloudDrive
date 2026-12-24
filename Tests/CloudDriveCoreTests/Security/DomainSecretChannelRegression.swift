import Foundation
import CloudDriveCore
import CloudDriveSystem

// DEF-084 / AD-307 方案 C — 域 userInfo 明文秘密通道移除回归套件
//
// 注：既有 DomainRegistrationRegression T-5/T-6/T-10 原断言「注入链/回写链/len 打印」存在
// （REQ001-C.1.1 时代钉死 AD-02 行为），DEF-084 移除缺陷本体后已同步翻转为负向锚（见该文件注释）。
//
// 任务定位：验证型套件（静态文本锚 T-1~T-7 + 纯函数运行时锚 T-8）。
// 覆盖：五秘密键负向锚 / vaultConfig 脱敏锚 / 非秘密键正向锚 / 消费侧负向锚 /
//       F-D-02 吞错消除锚 / B5-F23 needsReauth 归零锚 / DEF-168 裸插值负向锚（吸收）/
//       makeDomainUserInfoPayload 纯函数运行时断言。
// 断言策略：读 Sources/ 源文本做静态存在性断言（既有 DomainRegistrationRegression 范式）
//   + 直接调用 CloudDriveSystem 纯函数做运行时断言（runner 闭包含 CloudDriveSystem，
//   Package.swift CloudDriveTestsRunner dependencies 实证，不受教训 #83 盲区限制）。
// 仓库根由 #filePath 推导；T-3 正向锚兼任防空读恒真锚（文件读空则 T-3 必 FAIL）。

private enum DomainSecretChannelFailure: Error { case regression(String) }

func runDomainSecretChannelRegression() async throws {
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

    let dsText = readSource("Sources/CloudDriveSystem/Vault/Domain/FileProviderDomainService.swift")
    let dcText = readSource("Sources/CloudDriveFileProvider/Domain/DomainConfiguration.swift")

    // ──────────────────────────────────────────────────────────────
    // T-1：生产侧五秘密键注入点全灭（方案 C 验收核心，负向锚 ×5）
    //   防恒真推演：若删键不完整留任一键，对应锚 contains==true → 该子锚必 FAIL
    // ──────────────────────────────────────────────────────────────
    let t1a = !dsText.contains("userInfo[\"webdavPassword\"]")
    let t1b = !dsText.contains("userInfo[\"storagePassword\"]")
    let t1c = !dsText.contains("userInfo[\"vaultPassword\"]")
    let t1d = !dsText.contains("userInfo[\"clientSecret\"]")
    let t1e = !dsText.contains("userInfo[\"baiduToken\"]")
    verify("T-1a", t1a, "生产侧无 userInfo[\"webdavPassword\"] 注入")
    verify("T-1b", t1b, "生产侧无 userInfo[\"storagePassword\"] 注入")
    verify("T-1c", t1c, "生产侧无 userInfo[\"vaultPassword\"] 注入")
    verify("T-1d", t1d, "生产侧无 userInfo[\"clientSecret\"] 注入")
    verify("T-1e", t1e, "生产侧无 userInfo[\"baiduToken\"] 注入")

    // ──────────────────────────────────────────────────────────────
    // T-2：vaultConfig 脱敏锚（N-1 放大面闭合）——withoutSecrets 存在且先于编码
    // ──────────────────────────────────────────────────────────────
    let sanitizeIdx = dsText.range(of: "sanitizedVault.storageConfig = vault.storageConfig?.withoutSecrets")?.lowerBound
    let encodeIdx = dsText.range(of: "userInfo[\"vaultConfig\"]")?.lowerBound
    verify("T-2", sanitizeIdx != nil && encodeIdx != nil && sanitizeIdx! < encodeIdx!,
           "vaultConfig 编码前脱敏（withoutSecrets 存在=\(sanitizeIdx != nil), 先于编码=\(sanitizeIdx != nil && encodeIdx != nil && sanitizeIdx! < encodeIdx!)）")

    // ──────────────────────────────────────────────────────────────
    // T-3：非秘密键正向锚（防过度切除致扩展丢配置；兼任源文件防空读恒真锚）
    // ──────────────────────────────────────────────────────────────
    verify("T-3", dsText.contains("userInfo[\"vaultConfig\"]") && dsText.contains("userInfo[\"bookmarkData\"]"),
           "非秘密键保留（vaultConfig=\(dsText.contains("userInfo[\"vaultConfig\"]")), bookmarkData=\(dsText.contains("userInfo[\"bookmarkData\"]"))）")

    // ──────────────────────────────────────────────────────────────
    // T-4：消费侧五秘密键回读/回写块全灭（负向锚 ×5）
    // ──────────────────────────────────────────────────────────────
    let t4a = !dcText.contains("info[\"vaultPassword\"]")
    let t4b = !dcText.contains("info[\"baiduToken\"]")
    let t4c = !dcText.contains("info[\"storagePassword\"]")
    let t4d = !dcText.contains("info[\"webdavPassword\"]")
    let t4e = !dcText.contains("info[\"clientSecret\"]")
    verify("T-4", t4a && t4b && t4c && t4d && t4e,
           "消费侧无秘密键回读（vaultPassword=\(t4a), baiduToken=\(t4b), storagePassword=\(t4c), webdavPassword=\(t4d), clientSecret=\(t4e)）")

    // ──────────────────────────────────────────────────────────────
    // T-5：F-D-02 吞错点消除（516 重注册 remove 不再 try? 吞错）
    // ──────────────────────────────────────────────────────────────
    verify("T-5", !dsText.contains("try? await NSFileProviderManager.remove"),
           "F-D-02：516 重注册 remove 吞错点消除（do/catch 记错误并抛出）")

    // ──────────────────────────────────────────────────────────────
    // T-6：B5-F23 域侧消解验证——两涉事文件 needsReauth: false 硬编码归零
    // ──────────────────────────────────────────────────────────────
    verify("T-6", !dsText.contains("needsReauth: false") && !dcText.contains("needsReauth: false"),
           "needsReauth: false 硬编码归零（DomainService=\(!dsText.contains("needsReauth: false")), DomainConfiguration=\(!dcText.contains("needsReauth: false"))）")

    // ──────────────────────────────────────────────────────────────
    // T-7：DEF-168 吸收——无裸 accessToken 插值（不带 .count 收尾的日志明文防线）
    // ──────────────────────────────────────────────────────────────
    let t7a = !dsText.contains("\\(record.accessToken)")
    let t7b = !dcText.contains("\\(payload.accessToken)")
    verify("T-7", t7a && t7b,
           "DEF-168：无裸 accessToken 日志插值（DomainService=\(t7a), DomainConfiguration=\(t7b)）")

    // ──────────────────────────────────────────────────────────────
    // T-8：makeDomainUserInfoPayload 纯函数运行时断言
    //   ① 返回键集合 ⊆ 白名单 {vaultConfig, bookmarkData}（无秘密键）
    //   ② vaultConfig JSON 解码后 storageConfig 已脱敏（webdav password 清空）
    //   ③ baidupan 全秘密字段（clientSecret/refreshToken/accessToken/expiresAt）清空
    //   ④ 非秘密键 bookmarkData 保留
    // ──────────────────────────────────────────────────────────────
    let webdavSecret = "t8-webdav-secret-DEF084"
    let webdavVault = VaultInfo(
        id: "def084-t8-webdav", name: "T8WebDAV", storagePath: "/t8", createdAt: Date(),
        storageType: .webdav,
        storageConfig: .webdav(WebDAVStorageConfig(baseURL: "https://t8.example/dav", username: "t8", password: webdavSecret)),
        bookmarkData: Data("t8-bookmark".utf8)
    )
    let payloadWebDAV = FileProviderDomainService.makeDomainUserInfoPayload(vault: webdavVault)
    let payloadKeys = Set(payloadWebDAV.keys.compactMap { $0 as? String })
    verify("T-8a", payloadKeys.isSubset(of: ["vaultConfig", "bookmarkData"]) && !payloadKeys.isEmpty,
           "纯函数键白名单（实际=\(payloadKeys.sorted())）")

    var t8bOK = false
    if let json = payloadWebDAV["vaultConfig"] as? String, let data = json.data(using: .utf8),
       let decoded = try? JSONDecoder().decode(VaultInfo.self, from: data) {
        let secretCleared = (decoded.storageConfig?.secret ?? "") == ""
        let rawFree = !json.contains(webdavSecret)
        t8bOK = secretCleared && rawFree
    }
    verify("T-8b", t8bOK, "vaultConfig 脱敏运行时判据（webdav password 清空+明文不出现）")

    let baiduVault = VaultInfo(
        id: "def084-t8-baidu", name: "T8Baidu", storagePath: "/t8b", createdAt: Date(),
        storageType: .baidupan,
        storageConfig: .baidupan(BaiduPanStorageConfig(
            clientSecret: "t8-client-secret-DEF084", refreshToken: "t8-refresh-token-DEF084",
            accessToken: "t8-access-token-DEF084", expiresAt: Date().addingTimeInterval(3600)))
    )
    let payloadBaidu = FileProviderDomainService.makeDomainUserInfoPayload(vault: baiduVault)
    var t8cOK = false
    if let json = payloadBaidu["vaultConfig"] as? String, let data = json.data(using: .utf8),
       let decoded = try? JSONDecoder().decode(VaultInfo.self, from: data),
       case .baidupan(let pan) = decoded.storageConfig {
        t8cOK = pan.clientSecret.isEmpty && pan.refreshToken.isEmpty && pan.accessToken.isEmpty && pan.expiresAt == nil
            && !json.contains("t8-client-secret-DEF084") && !json.contains("t8-refresh-token-DEF084") && !json.contains("t8-access-token-DEF084")
    }
    verify("T-8c", t8cOK, "baidupan 全秘密字段脱敏（clientSecret/refreshToken/accessToken/expiresAt 清空+明文不出现）")

    verify("T-8d", (payloadWebDAV["bookmarkData"] as? String) == Data("t8-bookmark".utf8).base64EncodedString(),
           "非秘密键 bookmarkData 原样保留")

    // ──────────────────────────────────────────────────────────────
    // 汇总
    // ──────────────────────────────────────────────────────────────
    let total = passed + failed
    print("📋 DomainSecretChannelRegression: \(passed)/\(total) checks passed（T-1a~e + T-2~T-7 静态锚 + T-8a~d 纯函数运行时）")
    if failed > 0 {
        print("❌ 失败项: \(failureMessages.joined(separator: "; "))")
        throw DomainSecretChannelFailure.regression("\(failed) check(s) failed")
    }
    print("✅ DomainSecretChannelRegression 全部通过（DEF-084 / AD-307 方案 C）")
}
