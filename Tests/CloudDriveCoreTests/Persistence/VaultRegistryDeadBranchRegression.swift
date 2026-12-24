//
//  VaultRegistryDeadBranchRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-025 残留修复回归：F6-02（loadVaults 迁移 if/else 死分支简化）
//  + F6-03（saveVaults 静默整表丢弃→日志化，保留 fail-closed 语义）。
//  F6-01 已随 Q 批打包终审闭环销号，不在本套件范围。
//
//  教训 #34：测试目录=Tests/CloudDriveCoreTests、命名=*Regression.swift、入口=main.swift 双注册块。
//

import Foundation
import CloudDriveCore
import CloudDriveStorage

private struct DeadBranchFailure: Error, CustomStringConvertible {
    let description: String
}

/// DEF-025 VaultRegistry 死分支+静默丢弃回归入口（由 main.swift 双注册块调用）。
public func runVaultRegistryDeadBranchRegression() async throws {
    var checks = 0
    func expect(_ value: Bool, _ description: String) throws {
        guard value else { throw DeadBranchFailure(description: description) }
        checks += 1
    }

    let root = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-def025-deadbranch-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }

    // ── F6-02: loadVaults 旧 UserDefaults 迁移路径（死分支简化后仍正确持久化）──
    // 原代码 L89-91 if/else 两分支均调 saveVaults(hydrated)，简化为单次调用。
    // 本用例验证：简化后迁移语义完整（registryDB 持久化 + 明文不落盘）。
    do {
        let dbURL = root.appendingPathComponent("registry-mig-\(UUID().uuidString).db")
        let registryDB = RegistryDB(dbPath: dbURL)
        let suiteName = "def025-mig-\(UUID().uuidString)"
        let userDefaults = UserDefaults(suiteName: suiteName)!
        defer { userDefaults.removePersistentDomain(forName: suiteName) }

        let secretPass = "DEF025-MigrationSecret-123!"
        let vaultId = "vault-def025-mig-\(UUID().uuidString.prefix(6))"
        let config = StorageConfiguration.webdav(WebDAVStorageConfig(
            baseURL: "https://webdav.def025-mig.example",
            username: "mig_user",
            password: secretPass
        ))
        let vault = VaultInfo(
            id: vaultId,
            name: "MigVault",
            storagePath: "/mig",
            createdAt: Date(),
            storageType: .webdav,
            storageConfig: config,
            isEncrypted: false
        )

        // 写入旧 UserDefaults 明文副本（模拟迁移前状态：registryDB 空、userDefaults 有旧数据）
        let encoded = try JSONEncoder().encode([vault])
        userDefaults.set(encoded, forKey: "saved_vaults")

        let registry = VaultRegistry(
            userDefaults: userDefaults,
            sharedDefaults: nil,
            registryDB: registryDB
        )

        // 迁移前 registryDB 应无 saved_vaults（确保走迁移分支而非主通道）
        try expect(registryDB.getData("saved_vaults") == nil,
                   "F6-02: 迁移前 registryDB 无 saved_vaults（走迁移分支）")

        let loaded = registry.loadVaults()
        try expect(loaded.count == 1, "F6-02: loadVaults 迁移返回 1 个 vault")
        try expect(loaded.first?.id == vaultId, "F6-02: 迁移返回正确 vaultId")

        // 迁移后 registryDB 应已持久化（死分支简化后 saveVaults 仍被调用一次）
        try expect(registryDB.getData("saved_vaults") != nil,
                   "F6-02: 迁移后 registryDB 已持久化 saved_vaults（死分支简化未丢失迁移语义）")

        // 持久化内容不得含明文 secret（withoutSecrets 脱敏）
        if let persisted = registryDB.getData("saved_vaults"),
           let str = String(data: persisted, encoding: .utf8) {
            try expect(!str.contains(secretPass),
                       "F6-02: 持久化内容不含明文 secret（withoutSecrets 脱敏）")
        } else {
            throw DeadBranchFailure(description: "F6-02: 持久化数据读取失败")
        }

        // 旧 UserDefaults 明文副本应被清理（迁移收尾）
        try expect(userDefaults.data(forKey: "saved_vaults") == nil,
                   "F6-02: 迁移后旧 UserDefaults 明文副本已清理")

        // 清理 Keychain
        CredentialStore.shared.deleteStoragePassword(for: vaultId)
        print("  ✅ [F6-02] loadVaults 迁移死分支简化后迁移语义完整（checks=\(checks)）")
    }

    // ── F6-03: saveVaults 正常路径（persistSecrets 成功→写库，无静默丢弃）──
    do {
        let dbURL = root.appendingPathComponent("registry-save-\(UUID().uuidString).db")
        let registryDB = RegistryDB(dbPath: dbURL)
        let suiteName = "def025-save-\(UUID().uuidString)"
        let userDefaults = UserDefaults(suiteName: suiteName)!
        defer { userDefaults.removePersistentDomain(forName: suiteName) }

        let secretPass = "DEF025-SaveSecret-456!"
        let vaultId = "vault-def025-save-\(UUID().uuidString.prefix(6))"
        let config = StorageConfiguration.webdav(WebDAVStorageConfig(
            baseURL: "https://webdav.def025-save.example",
            username: "save_user",
            password: secretPass
        ))
        let vault = VaultInfo(
            id: vaultId,
            name: "SaveVault",
            storagePath: "/save",
            createdAt: Date(),
            storageType: .webdav,
            storageConfig: config,
            isEncrypted: false
        )

        let registry = VaultRegistry(
            userDefaults: userDefaults,
            sharedDefaults: nil,
            registryDB: registryDB
        )

        registry.saveVaults([vault])

        // persistSecrets 成功→应已写库（非静默丢弃）
        try expect(registryDB.getData("saved_vaults") != nil,
                   "F6-03: saveVaults persistSecrets 成功后已写库（非静默丢弃）")
        try expect(registryDB.getData("vault_config_\(vaultId)") != nil,
                   "F6-03: saveVaults 已写单库配置键 vault_config_<id>")

        // 持久化内容不得含明文 secret
        if let persisted = registryDB.getData("saved_vaults"),
           let str = String(data: persisted, encoding: .utf8) {
            try expect(!str.contains(secretPass),
                       "F6-03: 持久化内容不含明文 secret（withoutSecrets 脱敏）")
        } else {
            throw DeadBranchFailure(description: "F6-03: 持久化数据读取失败")
        }

        // 旧 UserDefaults 明文副本应被清理（saveVaults 收尾）
        try expect(userDefaults.data(forKey: "saved_vaults") == nil,
                   "F6-03: saveVaults 后旧 UserDefaults 明文副本已清理")

        // 清理 Keychain + registryDB 残留
        CredentialStore.shared.deleteStoragePassword(for: vaultId)
        registryDB.delete("saved_vaults")
        registryDB.delete("vault_config_\(vaultId)")
        print("  ✅ [F6-03] saveVaults 正常路径写库+脱敏+清理旧副本完整（checks=\(checks)）")
    }

    // ── F6-03 失败路径（persistSecrets 失败→静默丢弃改日志化）属静态+运行时保证 ──
    // 静态保证（grep 可验）：
    //   ① 日志模板存在：grep "VaultRegistry.saveVaults: aborted" 命中一处
    //   ② 日志仅含 vault.id+数量，禁含 secret（G-H.4）
    //   ③ fail-closed 语义：persistSecrets 失败=failedIds 非空→return，无 setData 调用
    // 运行时模拟 Keychain 失败需 CredentialStore 注入（当前 VaultRegistry 无 DI），
    // 由 ProtocolSecurityRegression Test 4 覆盖「明文不落盘」正向不变量，此处不构造不可靠的 Keychain 失败夹具。

    print("━━━ DEF-025 VaultRegistry 死分支+静默丢弃回归完成（total checks=\(checks)）━━━")
}
