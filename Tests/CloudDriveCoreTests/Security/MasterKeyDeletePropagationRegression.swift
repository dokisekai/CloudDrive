import Foundation

// DEF-238 + DEF-239 合并棒 — masterkey 删除吞错激活回归套件
//
// 任务定位：fail-open 吞错族（masterkey 删除，DEF-063 激活链）。
//   DEF-238 CredentialStore.deleteMasterKey :196 `try? KeychainService.deleteMasterKey` → 去 try? 改 throws 透传，
//     激活 DEF-063 lock.swift catch 留痕链路（上游吞错消除后 catch 块可触发）；
//     连带 storeMasterKey no-op / getMasterKey 恒返 nil = Keychain 主密钥通道整体 legacy 残壳，仅登记注释不删除。
//   DEF-239 AppState+RemoveVault :38 `try? CredentialStore.shared.deleteMasterKey` → catch + Logger 留痕不 rethrow。
//
// 测试形态裁决（无可注入点 → 静态钉板）：
//   CredentialStore.deleteMasterKey 经 KeychainService.deleteMasterKey（static func，硬编码 SecItemDelete），
//   CredentialStore.shared 单例无构造注入点。要 mock KeychainService 删除失败须抽协议 + 构造注入，
//   超本任务 2 文件范围锁（CredentialStore.swift + AppState+RemoveVault.swift），按范围锁定纪律不扩大。
//   故采用静态钉板（readSource grep 源文本，DEF-063 T-14 既定范式），不注册 main.swift（编译验证形态）。
//
// 覆盖断言：
//   MK-T1（DEF-238 吞错消除）：CredentialStore.deleteMasterKey 含裸 `try KeychainService.deleteMasterKey`，不含 `try? KeychainService.deleteMasterKey`
//   MK-T2（DEF-238 legacy 残壳登记）：storeMasterKey/getMasterKey 区含 `// DEF-238: legacy 残壳` 注释
//   MK-T3（DEF-239 外层吞错消除）：AppState+RemoveVault 不含 `try? CredentialStore.shared.deleteMasterKey`，含 do/catch + Logger
//   MK-T4（DEF-063 激活链前向兼容）：lock.swift catch 块仍可激活（DEF-238 去 try? 后 KeychainService 真抛错路径可达）
//
// 红线：日志/断言均不含明文机密（vault.id 是逻辑 ID 非机密，源文本断言仅检结构子串）。

func runMasterKeyDeletePropagationRegressionTests() {
    print("""

    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    🧪 Running MasterKey Delete Propagation Regressions (DEF-238+239)
    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    """)

    // 由 #filePath 推导仓库根：Tests/CloudDriveCoreTests/X.swift → Tests/ → 仓库根
    let repoRoot = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent()   // Tests/CloudDriveCoreTests
        .deletingLastPathComponent()   // Tests
        .deletingLastPathComponent()   // 仓库根

    var passed = 0
    var failed = 0

    func verify(_ id: String, _ ok: Bool, _ message: String) {
        if ok {
            print("✅ \(id): \(message)")
            passed += 1
        } else {
            print("❌ \(id): \(message)")
            failed += 1
        }
    }

    func readSource(_ relativePath: String) -> String {
        let url = repoRoot.appendingPathComponent(relativePath)
        return (try? String(contentsOf: url, encoding: .utf8)) ?? ""
    }

    // ──────────────────────────────────────────────────────────────
    // MK-T1（静态/DEF-238 吞错消除）：CredentialStore.deleteMasterKey 去 try? 改 throws 透传
    //   KeychainService.deleteMasterKey（KeychainService.swift:55-62）已排除 errSecItemNotFound，
    //   仅在 SecItemDelete 真正失败时 throw NSError。去 try? 后 CredentialStore.deleteMasterKey
    //   标注 throws 且实际会抛——激活 DEF-063 lock.swift catch 留痕链路。
    //   断言四要素：裸 try（非 try?）+ KeychainService.deleteMasterKey 子串 + !try?KeychainService.deleteMasterKey
    // ──────────────────────────────────────────────────────────────
    let credSrc = readSource("Sources/CloudDriveSecurity/Vault/Security/CredentialStore.swift")
    verify("MK-T1",
           credSrc.contains("try KeychainService.deleteMasterKey(forVault:")
            && !credSrc.contains("try? KeychainService.deleteMasterKey"),
           "CredentialStore.deleteMasterKey 去 try? 改 throws 透传（裸 try，激活 DEF-063 catch 链路）——DEF-238")

    // ──────────────────────────────────────────────────────────────
    // MK-T2（静态/DEF-238 legacy 残壳登记）：storeMasterKey/getMasterKey legacy 注释在位
    //   storeMasterKey no-op（内存态，当前主密钥不入 Keychain）+ getMasterKey 恒返 nil
    //   = Keychain 主密钥通道整体 legacy 残壳。仅登记注释待整体移除裁决，不删除（防范围蔓延）。
    // ──────────────────────────────────────────────────────────────
    verify("MK-T2",
           credSrc.contains("// DEF-238: legacy 残壳，待整体移除裁决（storeMasterKey no-op")
            && credSrc.contains("// DEF-238: legacy 残壳，待整体移除裁决（getMasterKey 恒返 nil"),
           "storeMasterKey no-op / getMasterKey 恒返 nil legacy 残壳注释登记在位（不删除，待整体移除裁决）——DEF-238")

    // ──────────────────────────────────────────────────────────────
    // MK-T3（静态/DEF-239 外层吞错消除）：AppState+RemoveVault 去 try? 改 catch + Logger 留痕不 rethrow
    //   外层 UI 删除路径不中断，但零静默（对齐 DEF-063 lock.swift 修法）。
    //   真身路径 Sources/CloudDrive/Application/AppState+RemoveVault.swift（工单 App/ 笔误，以真身为准）。
    //   断言四要素：!try?CredentialStore.shared.deleteMasterKey + do + try CredentialStore.shared.deleteMasterKey + catch + Logger
    // ──────────────────────────────────────────────────────────────
    let rmSrc = readSource("Sources/CloudDrive/Application/AppState+RemoveVault.swift")
    verify("MK-T3",
           !rmSrc.contains("try? CredentialStore.shared.deleteMasterKey")
            && rmSrc.contains("do {")
            && rmSrc.contains("try CredentialStore.shared.deleteMasterKey(forVault: vault.id)")
            && rmSrc.contains("catch")
            && rmSrc.contains("Logger.shared.error"),
           "AppState+RemoveVault deleteMasterKey 去 try? 改 catch + Logger 留痕不 rethrow（外层 UI 不中断，零静默）——DEF-239")

    // ──────────────────────────────────────────────────────────────
    // MK-T4（静态/DEF-063 激活链前向兼容）：lock.swift catch 块结构保持（DEF-063 修复在位）
    //   DEF-238 去 try? 后，KeychainService 真抛错路径经 CredentialStore.deleteMasterKey throws 透传
    //   到 lock.swift :16 裸 try → :17 catch → :18 logWarning 留痕，catch 块从「前向兼容占位」转为可激活。
    //   本钉板复验 DEF-063 T-14 四要素仍在位（防御回归）。
    // ──────────────────────────────────────────────────────────────
    let lockSrc = readSource("Sources/CloudDriveCore/VFS/Lifecycle/VirtualFileSystem+Lock.swift")
    verify("MK-T4",
           lockSrc.contains("try CredentialStore.shared.deleteMasterKey(forVault: vaultId)")
            && lockSrc.contains("catch")
            && lockSrc.contains("logWarning")
            && !lockSrc.contains("try? CredentialStore.shared.deleteMasterKey"),
           "lock() deleteMasterKey DEF-063 catch 留痕结构保持（DEF-238 激活后 catch 块可触发）——激活链闭环")

    // ══════════════════════════════════════════════════════════════
    print("""

    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    📋 MasterKeyDeletePropagationRegression: \(passed)/\(passed + failed) checks passed（MK-T1..MK-T4）
    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    """)
    if failed > 0 {
        print("❌ MasterKeyDeletePropagationRegression 有 \(failed) 项失败")
    }
}
