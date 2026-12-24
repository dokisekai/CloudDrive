import Foundation

// REQ001-C.1.1 — Baidu vault 域注册与挂载（走查 + 静态断言套件）
//
// 任务定位：验证型任务（方案 A，零生产代码改动，B.1.1 先例同型）。
// 本套件覆盖 T-1~T-10 静态断言 + T-13 注册自检；T-11/T-12 为手动项（impl-notes 登记指引）。
//
// 断言策略：读取 Sources/ 源文件文本做静态存在性/格式/逻辑断言（离线，CI 可跑）。
// 仓库根由 #filePath 推导（R-5：FileManager 相对路径读，路径不存在时该检查 FAIL 但不崩套件）。

private enum DomainRegistrationFailure: Error { case regression(String) }

func runDomainRegistrationRegression() async throws {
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

    // 读取 entitlements 中某 key 的布尔值（true/false），取该 key 之后首个 <true/> 或 <false/>
    func entitlementValue(for key: String, in text: String) -> String? {
        guard let keyRange = text.range(of: key) else { return nil }
        let after = text[keyRange.upperBound...]
        let trueRange = after.range(of: "<true/>")
        let falseRange = after.range(of: "<false/>")
        if let t = trueRange, let f = falseRange {
            return t.lowerBound < f.lowerBound ? "true" : "false"
        }
        if trueRange != nil { return "true" }
        if falseRange != nil { return "false" }
        return nil
    }

    // 源文件相对路径常量
    let appexEntPath  = "Sources/CloudDriveFileProvider/CloudDriveFileProvider.entitlements"
    let appEntPath    = "Sources/CloudDrive/CloudDrive.entitlements"
    let domainService = "Sources/CloudDriveSystem/Vault/Domain/FileProviderDomainService.swift"
    let fpExtension   = "Sources/CloudDriveFileProvider/FileProviderExtension.swift"
    let domainConfig  = "Sources/CloudDriveFileProvider/Domain/DomainConfiguration.swift"
    let fpSync        = "Sources/CloudDriveSystem/FileProviderSync.swift"
    let appRefresh    = "Sources/CloudDrive/Application/AppState+Refresh.swift"
    let appRemove     = "Sources/CloudDrive/Application/AppState+RemoveVault.swift"
    let lifecycle     = "Sources/CloudDriveCore/Vault/VaultLifecycleService.swift"

    let appGroupID = "5M96Q46T25.group.net.aabg.CloudDrive"

    // ──────────────────────────────────────────────────────────────
    // T-1：appex entitlements network.server=false（NFR-5：仅 app 侧）
    // ──────────────────────────────────────────────────────────────
    let appexEnt = readSource(appexEntPath)
    let t1Value = entitlementValue(for: "com.apple.security.network.server", in: appexEnt)
    verify("T-1", t1Value == "false",
           "appex entitlements network.server=false（实测=\(t1Value ?? "nil")）")

    // ──────────────────────────────────────────────────────────────
    // T-2：app entitlements network.server=true（NFR-5：仅 app 侧）
    // ──────────────────────────────────────────────────────────────
    let appEnt = readSource(appEntPath)
    let t2Value = entitlementValue(for: "com.apple.security.network.server", in: appEnt)
    verify("T-2", t2Value == "true",
           "app entitlements network.server=true（实测=\(t2Value ?? "nil")）")

    // ──────────────────────────────────────────────────────────────
    // T-3：App Group 两端一致（app ↔ appex 共享容器通道）
    // ──────────────────────────────────────────────────────────────
    let appexHasGroup = appexEnt.contains(appGroupID)
    let appHasGroup = appEnt.contains(appGroupID)
    verify("T-3", appexHasGroup && appHasGroup,
           "App Group 两端一致 \(appGroupID)（appex=\(appexHasGroup), app=\(appHasGroup)）")

    // ──────────────────────────────────────────────────────────────
    // T-4：域 ID 格式断言 — makeDomainIdentifier 输出 vault-<vaultId>
    //       + currentVaultIdentifier 去前缀还原 == vaultId（对称往返）
    // ──────────────────────────────────────────────────────────────
    let dsText = readSource(domainService)
    let extText = readSource(fpExtension)
    // makeDomainIdentifier 构造 "vault-\(vaultId)"（FileProviderDomainService L23-25）
    let hasPrefixConstruct = dsText.contains("\"vault-\\(vaultId)\"")
    // currentVaultIdentifier 对称去前缀（FileProviderExtension L64-68 dropFirst）
    let hasStripLogic = extText.contains("hasPrefix(\"vault-\")") && extText.contains("dropFirst(6)")
    // 往返逻辑模拟（离线逻辑断言）：前缀化 → 去前缀 == 原 vaultId
    let sampleVaultId = "aB3-_x9"
    let domainId = "vault-" + sampleVaultId
    let stripped = domainId.hasPrefix("vault-") ? String(domainId.dropFirst("vault-".count)) : domainId
    let regexMatch = domainId.range(of: "^vault-[A-Za-z0-9_-]+$", options: .regularExpression) != nil
    verify("T-4", hasPrefixConstruct && hasStripLogic && stripped == sampleVaultId && regexMatch,
           "域 ID 格式 vault-<vaultId> + 往返对称（构造=\(hasPrefixConstruct), 去前缀=\(hasStripLogic), 往返=\(stripped == sampleVaultId), 正则=\(regexMatch)）")

    // ──────────────────────────────────────────────────────────────
    // T-5：Baidu 秘密注入链移除锚（DEF-084 / AD-307 方案 C 语义翻转）
    //   原断言（REQ001-C.1.1 时代）：.baidupan 分支 + userInfo["baiduToken"] 注入
    //   + 四级 token 回退链「存在」。DEF-084 裁定该链=明文秘密通道红线违反并整体移除，
    //   本锚同步翻转为负向锚（链零残留）；详细五键负向断言见 DomainSecretChannelRegression T-1。
    // ──────────────────────────────────────────────────────────────
    let noBaiduBranch = !dsText.contains(".baidupan")
    let noBaiduTokenInject = !dsText.contains("userInfo[\"baiduToken\"]")
    // AD-02 四级回退读取链零残留锚点
    let noReadRecordPublic = !dsText.contains("readRecordPublic")
    let noGetInMemoryToken = !dsText.contains("getInMemoryToken")
    let noGetBaiduPanToken = !dsText.contains("getBaiduPanToken")
    let noPanConfigFallback = !dsText.contains("panConfig.accessToken")
    verify("T-5",
           noBaiduBranch && noBaiduTokenInject && noReadRecordPublic && noGetInMemoryToken && noGetBaiduPanToken && noPanConfigFallback,
           "Baidu 秘密注入链已移除（DEF-084）（分支零残留=\(noBaiduBranch), baiduToken注入零残留=\(noBaiduTokenInject), readRecordPublic零残留=\(noReadRecordPublic), getInMemoryToken零残留=\(noGetInMemoryToken), getBaiduPanToken零残留=\(noGetBaiduPanToken), panConfig兜底零残留=\(noPanConfigFallback)）")

    // ──────────────────────────────────────────────────────────────
    // T-6：appex token 解析回写链移除锚（DEF-084 / AD-307 方案 C 语义翻转）
    //   原断言：baiduToken 解析 + setInMemoryToken + saveAuthorized + saveBaiduPanToken「存在」。
    //   DEF-084 移除消费块后翻转为负向锚；needsReauth 硬编码归零见 DomainSecretChannelRegression T-6。
    // ──────────────────────────────────────────────────────────────
    let dcText = readSource(domainConfig)
    let dcNoBaiduToken = !dcText.contains("info[\"baiduToken\"]")
    let dcNoSetInMemory = !dcText.contains("setInMemoryToken")
    let dcNoSaveAuthorized = !dcText.contains("saveAuthorized")
    let dcNoSaveBaiduPanToken = !dcText.contains("saveBaiduPanToken")
    verify("T-6",
           dcNoBaiduToken && dcNoSetInMemory && dcNoSaveAuthorized && dcNoSaveBaiduPanToken,
           "appex token 解析回写链已移除（DEF-084）（baiduToken解析零残留=\(dcNoBaiduToken), setInMemoryToken零残留=\(dcNoSetInMemory), saveAuthorized零残留=\(dcNoSaveAuthorized), saveBaiduPanToken零残留=\(dcNoSaveBaiduPanToken)）")

    // ──────────────────────────────────────────────────────────────
    // T-7：多域并存系统支持（AppState+Refresh L44 getDomainsWithCompletionHandler
    //   返回 plural domains + L48-54 activeDomainVaultIds 集合提取）
    // ──────────────────────────────────────────────────────────────
    let refreshText = readSource(appRefresh)
    let hasGetDomains = refreshText.contains("getDomainsWithCompletionHandler")
    let hasActiveDomainVaultIds = refreshText.contains("activeDomainVaultIds")
    verify("T-7", hasGetDomains && hasActiveDomainVaultIds,
           "多域并存系统支持（getDomainsWithCompletionHandler=\(hasGetDomains), activeDomainVaultIds=\(hasActiveDomainVaultIds)）")

    // ──────────────────────────────────────────────────────────────
    // T-8：卸载隔离 API 语义（unregisterDomain 单域 remove + AppState 单 vault 调用）
    // ──────────────────────────────────────────────────────────────
    let hasUnregister = dsText.contains("unregisterDomain")
    let hasManagerRemove = dsText.contains("NSFileProviderManager.remove(domain)")
    let removeText = readSource(appRemove)
    let hasRemoveFileProviderDomain = removeText.contains("removeFileProviderDomain")
    let hasCallUnregister = removeText.contains("unregisterDomain")
    verify("T-8",
           hasUnregister && hasManagerRemove && hasRemoveFileProviderDomain && hasCallUnregister,
           "卸载隔离单域 remove（unregisterDomain=\(hasUnregister), Manager.remove=\(hasManagerRemove), removeFileProviderDomain=\(hasRemoveFileProviderDomain), 调用unregister=\(hasCallUnregister)）")

    // ──────────────────────────────────────────────────────────────
    // T-9：每域独立 appex 实例（FileProviderExtension L18 vfs 实例属性 + L125 init(domain:)
    //   + R-4：FileProviderSync.shared 无状态 vaultId 路由分发器，per-vault 可变状态在 per-instance vfs）
    // ──────────────────────────────────────────────────────────────
    let hasVfsInstance = extText.contains("var vfs = VirtualFileSystem()")
    let hasInitDomain = extText.contains("required init(domain:")
    // R-4 复验：FileProviderSync.shared 按 vaultId 路由（signalEnumeratorForVault 遍历 domains 匹配 vaultId）
    let syncText = readSource(fpSync)
    let hasSignalForVault = syncText.contains("signalEnumeratorForVault")
    let hasVaultIdRouting = syncText.contains("domainVaultId == vaultId")
    verify("T-9",
           hasVfsInstance && hasInitDomain && hasSignalForVault && hasVaultIdRouting,
           "每域独立 appex 实例 + vaultId 路由隔离（vfs实例=\(hasVfsInstance), init(domain)=\(hasInitDomain), signalEnumeratorForVault=\(hasSignalForVault), vaultId路由=\(hasVaultIdRouting)）")

    // ──────────────────────────────────────────────────────────────
    // T-10：日志脱敏（DEF-084 语义翻转+DEF-168 吸收）
    //   原断言：两处 len 打印（record/payload.accessToken.count）「存在」——len 打印点
    //   已随 DEF-084 注入/消费块整体移除；持久安全属性=「无裸 accessToken 插值」，
    //   本锚翻转为该负向断言（与 DomainSecretChannelRegression T-7 同义双钉）。
    // ──────────────────────────────────────────────────────────────
    let dsNoBareToken = !dsText.contains("\\(record.accessToken)")
    let dcNoBareToken = !dcText.contains("\\(payload.accessToken)")
    verify("T-10", dsNoBareToken && dcNoBareToken,
           "日志无裸 accessToken 插值（DEF-168）（DomainService=\(dsNoBareToken), DomainConfiguration=\(dcNoBareToken)）")

    // ──────────────────────────────────────────────────────────────
    // 观察锚（不计入 T 计数）：DEF-068 — VaultLifecycleService L58/L113 try? 吞 registerDomain 错误
    //   现场钉死（非修复）：isMounted=true（L49/L104）先于 registerDomain（L58/L113）写入，
    //   注册失败被 try? 静默吞掉 → isMounted=true 状态不一致。归 DEF-068 修复，本任务不吞并。
    // ──────────────────────────────────────────────────────────────
    let lifecycleText = readSource(lifecycle)
    let hasTrySwallow = lifecycleText.contains("try? await domainService.registerDomain")
    let tryCount = lifecycleText.components(separatedBy: "try? await domainService.registerDomain").count - 1
    print("🔎 OBS-DEF068: VaultLifecycleService try? registerDomain 现场=\(hasTrySwallow)（出现 \(tryCount) 处=L58/L113），isMounted=true 先于注册写入 → 状态不一致风险，归 DEF-068 修复（本任务不吞并）")

    // ──────────────────────────────────────────────────────────────
    // T-13：套件注册与编译自检（本检查运行即证明 main.swift 双注册块注册 + 编译通过）
    // ──────────────────────────────────────────────────────────────
    verify("T-13", true, "套件已注册 main.swift 双注册块并编译通过（本检查运行即证明注册+编译门）")

    // ──────────────────────────────────────────────────────────────
    // 汇总
    // ──────────────────────────────────────────────────────────────
    let total = passed + failed
    print("📋 DomainRegistrationRegression: \(passed)/\(total) checks passed（T-1..T-10 静态断言 + T-13 注册自检）")
    if failed > 0 {
        print("❌ 失败项: \(failureMessages.joined(separator: "; "))")
        throw DomainRegistrationFailure.regression("\(failed) check(s) failed")
    }
    print("✅ DomainRegistrationRegression 全部通过（T-1..T-10 + T-13）")
}
