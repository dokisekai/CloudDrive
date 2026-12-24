//
//  CloudDrivePaths.swift
//  CloudDriveCore
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  Unified Shared Path Resolver
//

import Foundation
import CryptoKit

public enum CloudDrivePaths {
    /// POSIX 0700 (rwx------) 仅限当前用户读写执行的安全目录权限
    public static let secureDirectoryAttributes: [FileAttributeKey: Any] = [
        .posixPermissions: 0o700
    ]
    
    public static func secureDirectory(at url: URL) {
        // 注意：本函数在 Logger 启动引导期间被 sharedDirectory 调用
        // （Logger.init → CloudDrivePaths.sharedDirectory → secureDirectory），
        // 此时 Logger.shared 尚未完成初始化，若改用 Logger.shared 会触发
        // static let 重入死锁，故此处沿用 NSLog（与同文件 L51/54/57/65 一致）。// DEF-221 行号勘误（DEF-013 edit 插行致漂移，原 L36/39/42/50）
        if !FileManager.default.fileExists(atPath: url.path) {
            do {
                try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true, attributes: secureDirectoryAttributes)
            } catch {
                // 安全属性 fail-open：0700 创建失败时目录可能以默认宽松权限存在，
                // 必须落日志可观测。降级保留（调用点均为非 throwing 路径解析器，
                // 目录内容已由 Cryptomator 加密落盘，结构可继续使用）。
                NSLog("⚠️ [CloudDrivePaths] Failed to create secure directory (0700) at %@: %@ — directory may exist with default permissions", url.path, (error as NSError).localizedDescription)
            }
        } else {
            do {
                try FileManager.default.setAttributes(secureDirectoryAttributes, ofItemAtPath: url.path)
            } catch {
                NSLog("⚠️ [CloudDrivePaths] Failed to apply 0700 permissions to existing directory at %@: %@ — permissions may remain more permissive", url.path, (error as NSError).localizedDescription)
            }
        }
    }

    /// 测试进程隔离根：仅 CloudDriveTestsRunner 生效，App/appex 即使继承同名环境变量也忽略。
    /// test.sh 为每次运行传入独立目录；直接 `swift run CloudDriveTestsRunner` 时退回
    /// 进程级临时目录，避免测试日志、Vault DB 与清理逻辑触碰生产组容器。
    private static let testRunnerSharedDirectory: URL? = {
        guard ProcessInfo.processInfo.processName == "CloudDriveTestsRunner" else { return nil }
        let chosen: URL
        if let configured = ProcessInfo.processInfo.environment["CLOUDDRIVE_TEST_SHARED_DIRECTORY"], configured.hasPrefix("/") {
            chosen = URL(fileURLWithPath: configured, isDirectory: true).standardizedFileURL
        } else {
            chosen = FileManager.default.temporaryDirectory
                .appendingPathComponent("CloudDriveTests-\(getpid())", isDirectory: true)
        }
        secureDirectory(at: chosen)
        NSLog("[CloudDrivePaths] Isolated test directory initialized")
        return chosen
    }()

    public static var sharedDirectory: URL {
        if let testRunnerSharedDirectory {
            return testRunnerSharedDirectory
        }
        if let directory = appGroupSharedDirectory { return directory }

        return fallbackSharedDirectory
    }

    private static let fallbackSharedDirectory: URL = {
        // Fallback is fixed for this process; do not repeatedly touch disk.
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        let fallback = appSupport.appendingPathComponent(".CloudDrive", isDirectory: true)
        secureDirectory(at: fallback)
        NSLog("[CloudDrivePaths] Fallback sandbox shared directory initialized")
        return fallback
    }()
    
    /// This is nil when the OS will not let this process share state with its extension.
    public static var appGroupSharedDirectory: URL? { resolvedAppGroupSharedDirectory }

    private static let resolvedAppGroupSharedDirectory: URL? = {
        guard ProcessInfo.processInfo.processName != "CloudDriveTestsRunner" else { return nil }
        guard let groupURL = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "5M96Q46T25.group.net.aabg.CloudDrive") else {
            NSLog("⚠️ [CloudDrivePaths] App Group URL unavailable")
            return nil
        }
        let appDir = groupURL.appendingPathComponent(".CloudDrive", isDirectory: true)
        secureDirectory(at: appDir)
        let testFile = appDir.appendingPathComponent(".probe_\(UUID().uuidString)")
        do {
            try "probe".write(to: testFile, atomically: true, encoding: .utf8)
            try? FileManager.default.removeItem(at: testFile)
            NSLog("📁 [CloudDrivePaths] Resolved Group Container sharedDirectory")
            return appDir
        } catch {
            let failure = error as NSError
            NSLog("⚠️ [CloudDrivePaths] App Group write probe failed: %@ (%ld)", failure.domain, failure.code)
            return nil
        }
    }()


    /// Stable namespace; never infer ownership of old global cache entries.
    public static func vaultDirectory(for vaultId: String) -> URL {
        let digest = SHA256.hash(data: Data(vaultId.utf8)).map { String(format: "%02x", $0) }.joined()
        let directory = sharedDirectory.appendingPathComponent("Vaults", isDirectory: true)
            .appendingPathComponent(digest, isDirectory: true)
        secureDirectory(at: directory)
        return directory
    }

    /// Persistent thumbnail cache directory
    public static var thumbnailsDirectory: URL {
        let dir = sharedDirectory.appendingPathComponent("thumbnails", isDirectory: true)
        secureDirectory(at: dir)
        return dir
    }

    /// Real user home directory (escaping sandbox container home)
    public static var realUserHomeDirectory: URL {
        if let pw = getpwuid(getuid()), let home = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: home), isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    /// Real user ~/Library/CloudStorage directory
    public static var cloudStorageDirectory: URL {
        return realUserHomeDirectory.appendingPathComponent("Library/CloudStorage", isDirectory: true)
    }
}
