//
//  LocalStorageHardeningRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-085「PlainCreation 吞错族 + print 族」四项加固回归套件（走查 W1 重跑调和：F-PC-01/02/03/04）
//
//  蓝本：DEF-085 缺陷登记 + 任务卡（见本套件 F-PC 注记）
//   F-PC-01：`(try? await storageClient.exists(...)) ?? false` 把传输/存储错误折叠为「不存在」→ exists 严格传播
//            （config 上传的 .createIfAbsent 412 兜底已在 catch 捕获真实并发冲突，探测不重复设特判）
//   F-PC-02：`vaultId = name` 直接用用户输入未净化 → 拒空名 / 含 "/" / 含 ".."
//   F-PC-03：全程 print 而非 Logger → print → Logger.shared（经 CloudDriveSupport 全局 log* helper）
//   F-PC-04：currentVaultId/database 在 initialize 成功前先行赋值 → 移到 initialize 成功后防半初始化残留
//
//  注：本任务权威定位 = Sources/CloudDriveCore/VFS/Lifecycle/VirtualFileSystem+PlainCreation.swift
//      （DEF-085 实证；早期分派提示词误标 Sources/CloudDriveStorage/Local/，
//       该目录 grep currentVaultId/database/initialize/print/vaultId=name 零命中）。
//      套件命名沿用 chief 指定（LocalStorageHardening = 非加密本地式 vault 创建路径加固）。
//
//  覆盖断言（每 T 一 verify，恰 10 checks）：
//   T-1  静态/B9-F29 钉板：PlainCreation.swift 零命中 `try? await storageClient.exists`（fail-open 折叠已消）
//   T-2  静态：exists 探测置于 do/catch 并上抛 VFSError.fileOperationFailed（严格传播契约）
//   T-3  静态：vaultId 净化 guard 在场（拒 empty / "/" / ".." → VFSError.invalidPath）
//   T-4  动态：name="a/b" → 抛 VFSError.invalidPath；createDirectory/uploadFile 零突变
//   T-5  动态：name=".." → 抛 VFSError.invalidPath；零突变
//   T-6  动态：name="" → 抛 VFSError.invalidPath；零突变
//   T-7  静态：PlainCreation.swift 零命中 `print(`（stdout 通道已删，统一走 Logger.shared）
//   T-8  静态：PlainCreation.swift 使用 logInfo/logError/logSuccess(.system, ...)（Logger 管线在位）
//   T-9  动态：stub exists 抛传输错误 → 抛 VFSError.fileOperationFailed（非 vaultAlreadyExists 误判）；零突变
//   T-10 静态：currentVaultId/database 赋值移到 initialize 成功之后——
//         局部 `let db = VFSDatabase(vaultId: vaultId)` + `try db.initialize` + `self.database = db` 在场，
//         旧 `self.database = VFSDatabase(vaultId: vaultId)` 先行赋值模式缺席（防半初始化残留）
//
//  夹具范式：LocalHardeningStubStorage（内存 dict + 注入矩阵 + NSLock 计数器，
//   对齐 DiscoveryFailClosedRegression DiscoveryFailClosedStubStorage 先例）。键空间隔离（learnings #60）：
//   vaultId/路径均 d085_ 前缀。本套件按 chief 指令【不注册】进 main.swift runTests()，仅编译态就位待激活。
//

import Foundation
import CloudDriveContracts
import CloudDriveCore

private enum LocalStorageHardeningFailure: Error { case regression(String) }

// MARK: - 注入式 stub（DEF-085 专用）

/// 内存 StorageClient stub：注入 exists 传输错误 / 恒 false 行为矩阵，NSLock 保护突变计数器。
/// 只实现 7 个协议核心方法（exists/listDirectory/downloadFile/uploadFile三参/createDirectory/delete/move），
/// 其余由 StorageClient+Defaults 默认实现提供（同 DiscoveryFailClosedStubStorage 先例）。
private final class LocalHardeningStubStorage: StorageClient, @unchecked Sendable {
    struct InjectedTransportError: Error, CustomStringConvertible {
        let what: String
        var description: String { "injected transport error: \(what)" }
    }

    // 内存文件/目录夹具（counterLock 保护）
    private var files: [String: Data] = [:]
    private var dirs: Set<String> = ["/"]

    // 注入行为矩阵
    var existsThrows = false                 // WebDAV 型：exists 抛传输错误
    var existsAlwaysFalse = false            // exists 恒 false（不抛错）

    // NSLock 计数器（fail-closed 钉板：探测错误路径不应有任何写突变）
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

// MARK: - 套件入口（按 chief 指令【不注册】进 main.swift runTests()）

func runLocalStorageHardeningRegressionTests() async throws {
    print("""

    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    🧪 Running LocalStorage Hardening Regressions (DEF-085)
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

    func isInvalidPath(_ error: Error?) -> Bool {
        guard let e = error as? VFSError else { return false }
        if case .invalidPath = e { return true }
        return false
    }

    func isFileOperationFailed(_ error: Error?) -> Bool {
        guard let e = error as? VFSError else { return false }
        if case .fileOperationFailed = e { return true }
        return false
    }

    func isVaultAlreadyExists(_ error: Error?) -> Bool {
        guard let e = error as? VFSError else { return false }
        if case .vaultAlreadyExists = e { return true }
        return false
    }

    let plainSrc = readSource("Sources/CloudDriveCore/VFS/Lifecycle/VirtualFileSystem+PlainCreation.swift")

    // ──────────────────────────────────────────────────────────────
    // T-1（静态/F-PC-01 钉板）：PlainCreation.swift 零命中 `try? await storageClient.exists`
    //   （(try? await exists) ?? false fail-open 折叠已消）
    // ──────────────────────────────────────────────────────────────
    let tryExistsCount = plainSrc.components(separatedBy: "try? await storageClient.exists").count - 1
    verify("T-1",
           !plainSrc.isEmpty && tryExistsCount == 0,
           "PlainCreation.swift 零命中 `try? await storageClient.exists`（实测 \(tryExistsCount)，fail-open 折叠已消）")

    // ──────────────────────────────────────────────────────────────
    // T-2（静态/F-PC-01）：exists 探测置于 do/catch 并上抛 VFSError.fileOperationFailed（严格传播契约）
    // ──────────────────────────────────────────────────────────────
    verify("T-2",
           plainSrc.contains("try await storageClient.exists(path: configPath)")
            && plainSrc.contains("throw VFSError.fileOperationFailed(\"Failed to probe existing vault files existence"),
           "exists 探测 do/catch 上抛 VFSError.fileOperationFailed（严格传播契约在位）")

    // ──────────────────────────────────────────────────────────────
    // T-3（静态/F-PC-02）：vaultId 净化 guard 在场（拒 empty / "/" / ".." → VFSError.invalidPath）
    // ──────────────────────────────────────────────────────────────
    verify("T-3",
           plainSrc.contains("!vaultId.isEmpty")
            && plainSrc.contains("!vaultId.contains(\"/\")")
            && plainSrc.contains("!vaultId.contains(\"..\")")
            && plainSrc.contains("throw VFSError.invalidPath"),
           "vaultId 净化 guard 在场：拒 empty / 含 \"/\" / 含 \"..\" → VFSError.invalidPath")

    // ──────────────────────────────────────────────────────────────
    // T-4（动态/F-PC-02）：name="a/b" → 抛 VFSError.invalidPath；createDirectory/uploadFile 零突变
    // ──────────────────────────────────────────────────────────────
    let stub4 = LocalHardeningStubStorage()
    let vfs4 = VirtualFileSystem()
    vfs4.configureStorage(client: stub4)
    var t4Error: Error? = nil
    do {
        _ = try await vfs4.initializeVaultWithoutEncryption(name: "d085_t4_a/b", storagePath: "/")
    } catch {
        t4Error = error
    }
    verify("T-4",
           t4Error != nil && isInvalidPath(t4Error)
            && stub4.createDirectoryHits == 0
            && stub4.uploadFileHits == 0,
           "name=\"a/b\" → 抛 VFSError.invalidPath（实测 \(String(describing: t4Error))）；createDirectory/uploadFile 零突变（净化在写前拦截）")

    // ──────────────────────────────────────────────────────────────
    // T-5（动态/F-PC-02）：name=".." → 抛 VFSError.invalidPath；零突变
    // ──────────────────────────────────────────────────────────────
    let stub5 = LocalHardeningStubStorage()
    let vfs5 = VirtualFileSystem()
    vfs5.configureStorage(client: stub5)
    var t5Error: Error? = nil
    do {
        _ = try await vfs5.initializeVaultWithoutEncryption(name: "..", storagePath: "/")
    } catch {
        t5Error = error
    }
    verify("T-5",
           t5Error != nil && isInvalidPath(t5Error)
            && stub5.createDirectoryHits == 0
            && stub5.uploadFileHits == 0,
           "name=\"..\" → 抛 VFSError.invalidPath（实测 \(String(describing: t5Error))）；零突变（目录穿越被拒）")

    // ──────────────────────────────────────────────────────────────
    // T-6（动态/F-PC-02）：name="" → 抛 VFSError.invalidPath；零突变
    // ──────────────────────────────────────────────────────────────
    let stub6 = LocalHardeningStubStorage()
    let vfs6 = VirtualFileSystem()
    vfs6.configureStorage(client: stub6)
    var t6Error: Error? = nil
    do {
        _ = try await vfs6.initializeVaultWithoutEncryption(name: "", storagePath: "/")
    } catch {
        t6Error = error
    }
    verify("T-6",
           t6Error != nil && isInvalidPath(t6Error)
            && stub6.createDirectoryHits == 0
            && stub6.uploadFileHits == 0,
           "name=\"\" → 抛 VFSError.invalidPath（实测 \(String(describing: t6Error))）；零突变（空名被拒）")

    // ──────────────────────────────────────────────────────────────
    // T-7（静态/F-PC-03 钉板）：PlainCreation.swift 零命中 `print(`（stdout 通道已删，统一走 Logger.shared）
    // ──────────────────────────────────────────────────────────────
    let printCount = plainSrc.components(separatedBy: "print(").count - 1
    verify("T-7",
           printCount == 0,
           "PlainCreation.swift 零命中 `print(`（实测 \(printCount)，stdout 通道已删，统一走 Logger.shared）")

    // ──────────────────────────────────────────────────────────────
    // T-8（静态/F-PC-03）：PlainCreation.swift 使用 logInfo/logError/logSuccess(.system, ...)（Logger 管线在位）
    // ──────────────────────────────────────────────────────────────
    verify("T-8",
           plainSrc.contains("logInfo(.system,") && plainSrc.contains("logError(.system,") && plainSrc.contains("logSuccess(.system,"),
           "PlainCreation.swift 使用 logInfo/logError/logSuccess(.system, ...)（Logger.shared 管线在位）")

    // ──────────────────────────────────────────────────────────────
    // T-9（动态/F-PC-01）：stub exists 抛传输错误 → 抛 VFSError.fileOperationFailed（非 vaultAlreadyExists 误判）；零突变
    // ──────────────────────────────────────────────────────────────
    let stub9 = LocalHardeningStubStorage()
    stub9.existsThrows = true
    let vfs9 = VirtualFileSystem()
    vfs9.configureStorage(client: stub9)
    var t9Error: Error? = nil
    do {
        _ = try await vfs9.initializeVaultWithoutEncryption(name: "d085_t9_\(UUID().uuidString.prefix(8))", storagePath: "/")
    } catch {
        t9Error = error
    }
    verify("T-9",
           t9Error != nil
            && isVFSError(t9Error)
            && isFileOperationFailed(t9Error)
            && !isVaultAlreadyExists(t9Error)
            && stub9.createDirectoryHits == 0
            && stub9.uploadFileHits == 0,
           "exists 传输错误 → 抛 VFSError.fileOperationFailed（实测 \(String(describing: t9Error))），非 vaultAlreadyExists 误判；createDirectory/uploadFile 零突变（fail-closed）")

    // ──────────────────────────────────────────────────────────────
    // T-10（静态/F-PC-04）：currentVaultId/database 赋值移到 initialize 成功之后——
    //   局部 `let db = VFSDatabase(vaultId: vaultId)` + `try db.initialize` + `self.database = db` 在场，
    //   旧 `self.database = VFSDatabase(vaultId: vaultId)` 先行赋值模式缺席（防半初始化残留）
    // ──────────────────────────────────────────────────────────────
    let oldPreAssignCount = plainSrc.components(separatedBy: "self.database = VFSDatabase(vaultId: vaultId)").count - 1
    verify("T-10",
           plainSrc.contains("let db = VFSDatabase(vaultId: vaultId)")
            && plainSrc.contains("try db.initialize(vaultId: vaultId, basePath: vaultPath)")
            && plainSrc.contains("self.database = db")
            && oldPreAssignCount == 0,
           "currentVaultId/database 赋值移到 initialize 成功之后（局部 db + try db.initialize + self.database = db 在场；旧 self.database = VFSDatabase(vaultId:) 先行赋值缺席，实测 \(oldPreAssignCount)）——防半初始化残留")

    // ──────────────────────────────────────────────────────────────
    // 汇总
    // ──────────────────────────────────────────────────────────────
    let total = passed + failed
    print("📋 LocalStorageHardeningRegression: \(passed)/\(total) checks passed（T-1..T-10）")
    if failed > 0 {
        print("❌ 失败项: \(failureMessages.joined(separator: "; "))")
        throw LocalStorageHardeningFailure.regression("\(failed) check(s) failed")
    }
    print("✅ LocalStorageHardeningRegression 全部通过（T-1..T-10）")
}
