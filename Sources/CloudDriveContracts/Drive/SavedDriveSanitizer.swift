//
//  SavedDriveSanitizer.swift
//  CloudDriveContracts
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-092 / AD-14 R-6 / AD-306：历史落盘 drives.json 残留秘密清洗（纯函数层）。
//
//  背景：DEF-006 修复（AD-14 R-1 方案 C）只防「未来写入」；修复前版本
//  `withoutSecrets` 只清 clientSecret 而放跑 refreshToken/accessToken/expiresAt，
//  用户既有 drives.json 可能已含明文残留。本类型提供检测 + 清洗纯函数，
//  由 DriveStore.load() 启动路径内联调用（命中即 .atomic 重写清洁副本，幂等）。
//
//  范式注释（防漂移）：检测判据结构性锚定 `replacingSecret` —— 它是唯一秘密变换入口
//  （StorageConfiguration.swift L88-89 范式注释），所有分支对称清理全部秘密字段。
//  因此「config 与其脱敏态不等」⟺「config 含残留秘密」，未来新增后端分支只需维护
//  replacingSecret 一处，本判据零维护自动保持对称（T-6 不变量锁定）。
//
//  日志红线（AGENTS.md 安全红线）：消费方（DriveStore）日志只允许打印 changedCount
//  计数；严禁打印任何秘密值、drive id、字段名或文件内容。
//

import Foundation

public enum SavedDriveSanitizer {

    /// 检测配置是否含残留秘密（脏行判定）。
    /// 判据 = 与自身脱敏态的结构性不等（Hashable 合成等值，天然全字段对称）；
    /// 注意不能用 `config.secret` 非空作判据——getter 有盲区
    /// （accessToken-only / expiresAt-only 残留时返回 ""，见 DEF-092-analysis 锚 6 / T-7）。
    public static func containsResidualSecret(_ config: StorageConfiguration) -> Bool {
        config != config.withoutSecrets
    }

    /// 清洗整组连接：脏行 config 替换为 withoutSecrets 并计数；干净行原样透传（引用等值不变）。
    /// 纯函数、幂等（清洁态再清洗 = 零变更），无 IO、无日志副作用。
    public static func sanitize(_ drives: [SavedDrive]) -> (cleaned: [SavedDrive], changedCount: Int) {
        var changed = 0
        let cleaned = drives.map { drive -> SavedDrive in
            guard containsResidualSecret(drive.config) else { return drive }
            var d = drive
            d.config = d.config.withoutSecrets
            changed += 1
            return d
        }
        return (cleaned, changed)
    }
}
