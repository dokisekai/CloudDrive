//
//  DiscoveryFailClosedRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-059「Discovery 探测链 fail-open」修复回归套件（走查 W1：B9-F19/F20/F21）
//
//  蓝本：DEF-059 分析 §5（T-1~T-11）
//   B9-F19：16 处 `(try? await storageClient.exists(...)) ?? false` 把传输错误折叠为「不存在」
//           → probeExists 辅助函数（catch StorageError.notFound→false / 其他→throw VFSError）
//   B9-F20：checkExistingVault 单 hasD 弱判据误判标准 vault → 删除该分支
//   B9-F21：auto-heal 日志 print+logInfo 双通道 → 删 print 保留 logInfo
//
//  覆盖断言（每 T 一 verify，恰 11 checks）：
//   T-1  动态：stub exists 抛传输错误（非 notFound）→ resolveVaultPath 抛 VFSError（非返回原路径）；突变计数全 0
//   T-2  动态：stub exists 抛 StorageError.notFound → resolveVaultPath 不抛错，候选跳过返回原路径
//   T-3  动态正向控制：LocalStorageClient 空目录 → resolveVaultPath 返回原路径（auto-heal 兼容钉板）
//   T-4  静态：Discovery.swift 零命中 `try? await storageClient.exists`（16 处全消）
//   T-5  静态：resolveVaultPath / checkExistingVault 签名均含 throws
//   T-6  静态：Sources/ 内 `try await resolveVaultPath` == 3（Unlock.swift + Password.swift 调用方适配
//        + Discovery.swift checkExistingVault 内部调用；蓝图 T-6 写 ==2 漏算内部调用，见 impl-notes §3）
//   T-7  静态：Discovery.swift 零命中 `if hasD {`（弱判据分支已删；resolveVaultPath 定位用 `|| hasD` 保留）
//   T-8  静态：Discovery.swift 零命中 `print(`（B9-F21 stdout 通道已删）
//   T-9  动态：stub exists 抛错 → checkExistingVault 抛 VFSError（非返回 (false,false,...)）
//   T-10 动态：仅含 d 子目录（无 masterkey/config/salt）→ checkExistingVault 返回 (false, false, ...)
//   T-11 静态兼容：unlockVault / changeVaultPassword 签名仍含 throws（调用链未破坏）
//
//  夹具范式：DiscoveryFailClosedStubStorage（内存 dict + 注入矩阵 + NSLock 计数器，
//   对齐 VaultUnlockFailClosedRegression UnlockFailClosedStubStorage 先例）+ LocalStorageClient 正向控制
//   （MountUnlockRegression.swift:107 先例）。键空间隔离（learnings #60）：vaultId/临时目录均 d059_ 前缀 + UUID。
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveStorage
import CloudDriveCore

private enum DiscoveryFailClosedFailure: Error { case regression(String) }

// MARK: - 注入式 stub（DEF-059 专用）

/// 内存 StorageClient stub：注入 exists 传输错误 / notFound / 恒 false 行为矩阵，NSLock 保护突变计数器。
/// 只实现 7 个协议核心方法（listDirectory/downloadFile/uploadFile三参/createDirectory/delete/move/exists），
/// 其余由 StorageClient+Defaults 默认实现提供（同 UnlockFailClosedStubStorage 先例）。
private final class DiscoveryFailClosedStubStorage: StorageClient, @unchecked Sendable {
    struct InjectedTransportError: Error, CustomStringConvertible {
        let what: String
        var description: String { "injected transport error: \(what)" }
    }

    // 内存文件/目录夹具（counterLock 保护）
    private var files: [String: Data] = [:]
    private var dirs: Set<String> = ["/"]

    // 注入行为矩阵
    var existsThrows = false                 // WebDAV 型：exists 抛传输错误
    var existsNotFound = false               // exists 抛 StorageError.notFound（合理「不存在」）
    var existsAlwaysFalse = false            // exists 恒 false（不抛错）

    // NSLock 计数器（resolveVaultPath/checkExistingVault 为纯探测函数，计数应恒 0——钉板断言）
    private let counterLock = NSLock()
    private var _createDirectoryHits = 0
    private var _uploadFileHits = 0
    private var _deleteHits = 0

    var createDirectoryHits: Int { counterLock.lock(); defer { counterLock.unlock() }; return _createDirectoryHits }
    var uploadFileHits: Int { counterLock.lock(); defer { counterLock.unlock() }; return _uploadFileHits }
    var deleteHits: Int { counterLock.lock(); defer { counterLock.unlock() }; return _deleteHits }

    // 夹具读写（测试侧）
    func setFile(_ path: String, data: Data) { counterLock.lock(); defer { counterLock.unlock() }; files[path] = data }
    func setDir(_ path: String) { counterLock.lock(); defer { counterLock.unlock() }; dirs.insert(path) }

    private func parentPath(of p: String) -> String {
        let trimmed = p.hasSuffix("/") ? String(p.dropLast()) : p
        guard let idx = trimmed.lastIndex(of: "/") else { return "/" }
        let parent = String(trimmed[..<idx])
        return parent.isEmpty ? "/" : parent
    }

    // MARK: StorageClient 核心 7 方法

    func exists(path: String) async throws -> Bool {
        if existsThrows { throw InjectedTransportError(what: "exists(\(path))") }
        if existsNotFound { throw StorageError.notFound }
        if existsAlwaysFalse { return false }
        counterLock.lock(); defer { counterLock.unlock() }
        return files[path] != nil || dirs.contains(path)
    }

    func listDirectory(path: String) async throws -> [StorageResource] {
        let norm = path.isEmpty ? "/" : (path.hasSuffix("/") ? String(path.dropLast()) : path)
        counterLock.lock()
        var items: [StorageResource] = []
        for (p, data) in files where parentPath(of: p) == norm {
            items.append(StorageResource(path: p, displayName: (p as NSString).lastPathComponent, isDirectory: false, contentLength: Int64(data.count)))
        }
        for d in dirs where d != "/" && parentPath(of: d) == norm {
            items.append(StorageResource(path: d, displayName: (d as NSString).lastPathComponent, isDirectory: true, contentLength: 0))
        }
        counterLock.unlock()
        return items
    }

    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        counterLock.lock(); let data = files[path]; counterLock.unlock()
        guard let data else { throw StorageError.notFound }
        try data.write(to: destinationURL)
        progress(1.0)
    }

    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        let data = try Data(contentsOf: localURL)
        counterLock.lock()
        _uploadFileHits += 1
        files[remotePath] = data
        counterLock.unlock()
        progress(1.0)
    }

    func createDirectory(path: String) async throws {
        counterLock.lock()
        _createDirectoryHits += 1
        dirs.insert(path)
        counterLock.unlock()
    }

    func delete(path: String) async throws {
        counterLock.lock()
        _deleteHits += 1
        files.removeValue(forKey: path)
        dirs.remove(path)
        counterLock.unlock()
    }

    func move(from sourcePath: String, to destinationPath: String) async throws {
        counterLock.lock()
        if let data = files.removeValue(forKey: sourcePath) { files[destinationPath] = data }
        if dirs.remove(sourcePath) != nil { dirs.insert(destinationPath) }
        counterLock.unlock()
    }
}

// MARK: - 套件入口

func runDiscoveryFailClosedRegressionTests() async throws {
    print("""

    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    🧪 Running Discovery Fail-Closed Regressions (DEF-059)
    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    """)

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

    func isVFSError(_ error: Error?) -> Bool { error is VFSError }

    func isVaultNotFound(_ error: Error?) -> Bool {
        guard let e = error as? VFSError else { return false }
        if case .vaultNotFound = e { return true }
        return false
    }

    let fm = FileManager.default

    // ──────────────────────────────────────────────────────────────
    // T-1（动态/WebDAV 型）：stub exists 抛传输错误（非 notFound）
    //   → resolveVaultPath 首个探测即抛 VFSError（fail-closed，非返回原路径）；突变计数全 0
    // ──────────────────────────────────────────────────────────────
    let stub1 = DiscoveryFailClosedStubStorage()
    stub1.existsThrows = true
    let vfs1 = VirtualFileSystem()
    vfs1.configureStorage(client: stub1)
    var t1Error: Error? = nil
    var t1Result: String? = nil
    do {
        t1Result = try await vfs1.resolveVaultPath(storagePath: "/", vaultId: "d059_t1_\(UUID().uuidString.prefix(8))")
    } catch {
        t1Error = error
    }
    var t1IsResolutionFailure = false
    if case .fileOperationFailed(let msg) = t1Error as? VFSError {
        t1IsResolutionFailure = msg.contains("Vault path resolution failed")
    }
    verify("T-1",
           t1Error != nil
            && t1Result == nil
            && isVFSError(t1Error)
            && !isVaultNotFound(t1Error)
            && t1IsResolutionFailure
            && stub1.createDirectoryHits == 0
            && stub1.uploadFileHits == 0
            && stub1.deleteHits == 0,
           "exists 传输错误 → resolveVaultPath 抛 VFSError.fileOperationFailed(\"Vault path resolution failed…\")（实测 \(String(describing: t1Error))），非返回原路径；createDirectory/uploadFile/delete 全 0 次")

    // ──────────────────────────────────────────────────────────────
    // T-2（动态）：stub exists 抛 StorageError.notFound
    //   → probeExists 折叠为 false（合理「不存在」，不上抛），候选逐一跳过，返回原路径不抛错
    // ──────────────────────────────────────────────────────────────
    let stub2 = DiscoveryFailClosedStubStorage()
    stub2.existsNotFound = true
    let vfs2 = VirtualFileSystem()
    vfs2.configureStorage(client: stub2)
    var t2Error: Error? = nil
    var t2Result: String? = nil
    do {
        t2Result = try await vfs2.resolveVaultPath(storagePath: "/", vaultId: "d059_t2_\(UUID().uuidString.prefix(8))")
    } catch {
        t2Error = error
    }
    verify("T-2",
           t2Error == nil && t2Result == "/",
           "exists 抛 StorageError.notFound → 不抛错（notFound=合理不存在），候选跳过返回原路径（实测 result=\(String(describing: t2Result)) error=\(String(describing: t2Error))）")

    // ──────────────────────────────────────────────────────────────
    // T-3（动态正向控制）：LocalStorageClient 空目录（fileExists 不抛网络错）
    //   → resolveVaultPath 返回原路径（auto-heal 兼容钉板，对齐 MountUnlockRegression T-3 setup 语义）
    // ──────────────────────────────────────────────────────────────
    let localDir3 = fm.temporaryDirectory.appendingPathComponent("d059_t3_\(UUID().uuidString)")
    try fm.createDirectory(at: localDir3, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: localDir3) }
    let storage3 = LocalStorageClient()
    storage3.configureSecurityScope(url: localDir3)
    let vfs3 = VirtualFileSystem()
    vfs3.configureStorage(client: storage3)
    var t3Error: Error? = nil
    var t3Result: String? = nil
    do {
        t3Result = try await vfs3.resolveVaultPath(storagePath: localDir3.path, vaultId: "d059_t3_\(UUID().uuidString.prefix(8))")
    } catch {
        t3Error = error
    }
    verify("T-3",
           t3Error == nil && t3Result == localDir3.path,
           "LocalStorageClient 空目录 → 返回原路径（实测 result=\(String(describing: t3Result)) == \(localDir3.path)；error=\(String(describing: t3Error))）——auto-heal 兼容不破")

    // ──────────────────────────────────────────────────────────────
    // T-4（静态/B9-F19 钉板）：Discovery.swift 零命中 `try? await storageClient.exists`（16 处全消）
    // ──────────────────────────────────────────────────────────────
    let discoverySrc = readSource("Sources/CloudDriveCore/VFS/Lifecycle/VirtualFileSystem+Discovery.swift")
    let tryExistsCount = discoverySrc.components(separatedBy: "try? await storageClient.exists").count - 1
    verify("T-4",
           !discoverySrc.isEmpty && tryExistsCount == 0,
           "Discovery.swift 零命中 `try? await storageClient.exists`（实测 \(tryExistsCount)，16 处 fail-open 全消）")

    // ──────────────────────────────────────────────────────────────
    // T-5（静态）：resolveVaultPath / checkExistingVault 签名均含 throws
    // ──────────────────────────────────────────────────────────────
    verify("T-5",
           discoverySrc.contains("func resolveVaultPath(storagePath: String, vaultId: String) async throws -> String")
            && discoverySrc.contains("func checkExistingVault(storagePath: String) async throws ->"),
           "resolveVaultPath / checkExistingVault 签名均含 throws（fail-closed 上抛契约）")

    // ──────────────────────────────────────────────────────────────
    // T-6（静态）：Sources/ 内 `try await resolveVaultPath` == 3
    //   = Unlock.swift 调用方适配 1 + Password.swift 调用方适配 1 + Discovery.swift checkExistingVault 内部调用 1
    //   （蓝图 T-6 写 ==2，漏算 §5 1.2.2 自身要求的 Discovery 内部调用——实测正确值=3，见 impl-notes §3）
    // ──────────────────────────────────────────────────────────────
    var tryAwaitResolveTotal = 0
    var tryAwaitResolvePerFile: [String: Int] = [:]
    if let enumerator = fm.enumerator(at: repoRoot.appendingPathComponent("Sources"), includingPropertiesForKeys: nil) {
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            if let content = try? String(contentsOf: fileURL, encoding: .utf8) {
                let hits = content.components(separatedBy: "try await resolveVaultPath").count - 1
                if hits > 0 { tryAwaitResolvePerFile[fileURL.lastPathComponent] = hits }
                tryAwaitResolveTotal += hits
            }
        }
    }
    verify("T-6",
           tryAwaitResolveTotal == 3
            && tryAwaitResolvePerFile["VirtualFileSystem+Unlock.swift"] == 1
            && tryAwaitResolvePerFile["VirtualFileSystem+Password.swift"] == 1
            && tryAwaitResolvePerFile["VirtualFileSystem+Discovery.swift"] == 1,
           "Sources/ 内 `try await resolveVaultPath` == 3（实测 \(tryAwaitResolveTotal)，分布=\(tryAwaitResolvePerFile)——Unlock/Password 调用方各 1 + Discovery 内部 checkExistingVault 调用 1）")

    // ──────────────────────────────────────────────────────────────
    // T-7（静态/B9-F20 钉板）：Discovery.swift 零命中 `if hasD {`（checkExistingVault 弱判据分支已删；
    //   resolveVaultPath 候选判定中的 `|| hasD1/2/3` 定位用途保留，非 `if hasD {` 形态）
    // ──────────────────────────────────────────────────────────────
    verify("T-7",
           !discoverySrc.contains("if hasD {"),
           "Discovery.swift 零命中 `if hasD {`（单 hasD 弱判据已删；resolveVaultPath 定位用 `|| hasD` 保留不动）")

    // ──────────────────────────────────────────────────────────────
    // T-8（静态/B9-F21 钉板）：Discovery.swift 零命中 `print(`（stdout 通道已删，仅保留 logInfo Logger 管线）
    // ──────────────────────────────────────────────────────────────
    let printCount = discoverySrc.components(separatedBy: "print(").count - 1
    verify("T-8",
           printCount == 0 && discoverySrc.contains("logInfo(.system, \"🔄 [VFS] Auto-healing"),
           "Discovery.swift 零命中 `print(`（实测 \(printCount)）+ auto-heal logInfo 保留（Logger 脱敏管线统一通道）")

    // ──────────────────────────────────────────────────────────────
    // T-9（动态）：stub exists 抛传输错误 → checkExistingVault 抛 VFSError（非返回 (false,false,...)）
    // ──────────────────────────────────────────────────────────────
    let stub9 = DiscoveryFailClosedStubStorage()
    stub9.existsThrows = true
    let vfs9 = VirtualFileSystem()
    vfs9.configureStorage(client: stub9)
    var t9Error: Error? = nil
    var t9Result: (exists: Bool, isStandardCryptomator: Bool, resolvedPath: String)? = nil
    do {
        t9Result = try await vfs9.checkExistingVault(storagePath: "/")
    } catch {
        t9Error = error
    }
    verify("T-9",
           t9Error != nil
            && t9Result == nil
            && isVFSError(t9Error)
            && !isVaultNotFound(t9Error),
           "exists 传输错误 → checkExistingVault 抛 VFSError（实测 \(String(describing: t9Error))），非折叠返回 (false,false,…)")

    // ──────────────────────────────────────────────────────────────
    // T-10（动态/B9-F20）：预置仅有 d 子目录（无 masterkey/config/salt）的普通文件夹
    //   → checkExistingVault 返回 (exists: false, isStandardCryptomator: false)（弱判据删除后正确判定非 vault）
    // ──────────────────────────────────────────────────────────────
    let stub10 = DiscoveryFailClosedStubStorage()
    stub10.setDir("/d059_plain")
    stub10.setDir("/d059_plain/d")
    let vfs10 = VirtualFileSystem()
    vfs10.configureStorage(client: stub10)
    var t10Error: Error? = nil
    var t10Result: (exists: Bool, isStandardCryptomator: Bool, resolvedPath: String)? = nil
    do {
        t10Result = try await vfs10.checkExistingVault(storagePath: "/d059_plain")
    } catch {
        t10Error = error
    }
    let t10Correct = t10Result.map { $0.exists == false && $0.isStandardCryptomator == false && $0.resolvedPath == "/d059_plain" } ?? false
    verify("T-10",
           t10Error == nil && t10Result != nil && t10Correct,
           "仅 d 子目录的普通文件夹 → (exists:false, isStandard:false)（实测=\(String(describing: t10Result))，error=\(String(describing: t10Error))）——不再误判标准 vault")

    // ──────────────────────────────────────────────────────────────
    // T-11（静态兼容钉板）：unlockVault / changeVaultPassword 签名仍含 throws（调用链适配未破坏）
    // ──────────────────────────────────────────────────────────────
    let unlockSrc = readSource("Sources/CloudDriveCore/VFS/Lifecycle/VirtualFileSystem+Unlock.swift")
    let passwordSrc = readSource("Sources/CloudDriveCore/VFS/Lifecycle/VirtualFileSystem+Password.swift")
    verify("T-11",
           unlockSrc.contains("func unlockVault(password: String, storagePath: String, vaultId: String) async throws")
            && passwordSrc.contains("func changeVaultPassword(oldPassword: String, newPassword: String, storagePath: String, vaultId: String) async throws"),
           "unlockVault / changeVaultPassword 签名仍含 throws（调用方 try 适配后契约不变）")

    // ──────────────────────────────────────────────────────────────
    // 汇总
    // ──────────────────────────────────────────────────────────────
    let total = passed + failed
    print("📋 DiscoveryFailClosedRegression: \(passed)/\(total) checks passed（T-1..T-11）")
    if failed > 0 {
        print("❌ 失败项: \(failureMessages.joined(separator: "; "))")
        throw DiscoveryFailClosedFailure.regression("\(failed) check(s) failed")
    }
    print("✅ DiscoveryFailClosedRegression 全部通过（T-1..T-11）")
}
