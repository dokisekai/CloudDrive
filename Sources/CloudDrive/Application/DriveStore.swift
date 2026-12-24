//
//  DriveStore.swift
//  CloudDrive
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  网盘连接的持久化管理：JSON 落盘（不含密钥），密钥存 macOS 钥匙串。
//  同一网盘只连接一次——按连接身份标识去重，重复添加时更新原记录。
//

import Foundation
import CloudDriveCore
import CloudDriveStorage

public final class DriveStore: @unchecked Sendable {
    public static let shared = DriveStore()

    private var drives: [SavedDrive] = []
    private let lock = NSRecursiveLock()

    private var storeFile: URL {
        CloudDrivePaths.sharedDirectory.appendingPathComponent("drives.json")
    }

    private init() {
        load()
    }

    // MARK: - 持久化

    private func load() {
        lock.lock()
        defer { lock.unlock() }
        guard let data = try? Data(contentsOf: storeFile),
              let decoded = try? JSONDecoder().decode([SavedDrive].self, from: data) else {
            drives = []
            return
        }
        // DEF-092 / AD-306 R-1：启动内联迁移——检测历史存档残留秘密，命中即重新脱敏 .atomic 落盘。
        // 干净库 changedCount == 0 → 零 IO 零日志；迁移幂等（二次启动零变更）。
        // persist() 重入安全：lock 为 NSRecursiveLock（L20）；失败静默、下轮启动重试（既定语义）。
        let migration = SavedDriveSanitizer.sanitize(decoded)
        drives = migration.cleaned
        if migration.changedCount > 0 {
            persist()
            // 日志红线：只计数，严禁打印秘密值/drive id/字段名（AGENTS.md）
            print("🧹 [DriveStore] Sanitized legacy drives.json: \(migration.changedCount) row(s) had residual secrets (DEF-092)")
        }
    }

    @discardableResult
    private func persist() -> Bool {
        lock.lock()
        let snapshot = drives
        lock.unlock()
        do {
            let data = try JSONEncoder().encode(snapshot)
            try data.write(to: storeFile, options: .atomic)
            return true
        } catch { Logger.shared.error(.database, "DriveStore: configuration persistence failed"); return false }
    }

    // MARK: - 查询

    public func list() -> [SavedDrive] {
        lock.lock()
        defer { lock.unlock() }
        return drives
    }

    public func drive(id: String) -> SavedDrive? {
        lock.lock()
        defer { lock.unlock() }
        return drives.first { $0.id == id }
    }

    // MARK: - 添加（按身份标识去重：重复添加同一网盘时更新原记录）

    @discardableResult
    public func add(name: String, config: StorageConfiguration, secret: String?, preserveExistingName: Bool = false) -> SavedDrive? {
        lock.lock(); defer { lock.unlock() }
        if let existing = drives.first(where: { $0.identity == config.connectionIdentity }) {
            return update(id: existing.id, name: preserveExistingName ? existing.name : name, config: config, secret: secret)
        }
        guard !drives.contains(where: { config.overlapsCooperatingNamespace(with: $0.config) }) else { return nil }
        let drive = SavedDrive(id: UUID().uuidString, name: name, storageType: config.type, config: config.withoutSecrets)
        if let secret, !secret.isEmpty, !CredentialStore.shared.saveStoragePassword(secret, for: drive.id) { return nil }
        drives.append(drive)
        guard persist() else {
            drives.removeAll { $0.id == drive.id }
            CredentialStore.shared.deleteStoragePassword(for: drive.id)
            return nil
        }
        return drive
    }

    @discardableResult
    public func update(id: String, name: String, config: StorageConfiguration, secret: String?) -> SavedDrive? {
        lock.lock(); defer { lock.unlock() }
        guard let index = drives.firstIndex(where: {$0.id == id}),
              !drives.contains(where: {$0.id != id && ($0.identity == config.connectionIdentity || config.overlapsCooperatingNamespace(with: $0.config))}) else { return nil }
        let old = drives[index], oldSecret = CredentialStore.shared.getStoragePassword(for: id)
        if old.config.connectionIdentity != config.connectionIdentity && config.secret != nil && (secret?.isEmpty ?? true) { return nil }
        if let secret, !secret.isEmpty, !CredentialStore.shared.saveStoragePassword(secret, for:id) { return nil }
        var updated = old; updated.name = name; updated.config = config.withoutSecrets
        drives[index] = updated
        guard persist() else {
            drives[index] = old
            if let oldSecret { _ = CredentialStore.shared.saveStoragePassword(oldSecret, for:id) }
            else { CredentialStore.shared.deleteStoragePassword(for:id) }
            return nil
        }
        return updated
    }

    /// Rename the local display label only, with rollback if persistence fails.
    @discardableResult
    public func rename(id: String, name: String) -> Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        lock.lock(); defer { lock.unlock() }
        guard let index = drives.firstIndex(where: { $0.id == id }) else { return false }
        let old = drives[index]
        guard old.name != trimmed else { return true }
        drives[index].name = trimmed
        guard persist() else { drives[index] = old; return false }
        return true
    }

    // MARK: - 删除（加密库自带完整配置副本，删除网盘不影响已有库）

    public func remove(id: String) {
        lock.lock()
        drives.removeAll { $0.id == id }
        lock.unlock()
        persist()
        CredentialStore.shared.deleteStoragePassword(for: id)
    }

    /// 带密钥的完整配置（密钥从钥匙串回填）
    public func configWithSecret(for drive: SavedDrive) -> StorageConfiguration {
        let secret = CredentialStore.shared.getStoragePassword(for: drive.id) ?? ""
        guard !secret.isEmpty, (drive.config.secret ?? "").isEmpty else {
            return drive.config
        }
        return drive.config.replacingSecret(secret)
    }
}
