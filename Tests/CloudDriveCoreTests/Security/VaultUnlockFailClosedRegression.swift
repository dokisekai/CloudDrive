//
//  VaultUnlockFailClosedRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-067「unlockVault fail-open 探测链」修复回归套件（红线邻域档：主密钥写路径）
//
//  蓝本：DEF-067 分析 §7（T-1~T-10）+ AD-186 六裁
//  （R-1B 严格传播不设 notFound 特判 / R-2B 自愈保留+fail-closed 化 / R-3A 删调试 LIST /
//   R-4A-minimal NSLock 重入防护 / R-5B AppState 切出 DEF-226 / R-6A storeMasterKey 仅登记）。
//
//  覆盖断言（每 T 一 verify，恰 10 checks）：
//   T-1  动态：exists 抛传输错误（WebDAV 型）→ 抛错且非 vaultNotFound；突变计数全 0
//   T-2  动态（Baidu 型双层 fail-open 模拟）：exists 恒 false + listDirectory 抛错
//        → auto-init 闸门阻断抛错；createDirectory/uploadFile/delete 全 0 次（核心 fail-closed 证据）
//   T-3  动态正向控制：已存在空目录 + LIST 成功（LocalStorageClient）→ auto-heal 初始化仍发生且解锁成功
//   T-4  动态：预置 Format 8 vault + 探测抛错 → 非 vaultNotFound/非 invalidPassword；fixture 字节零改动
//   T-5  动态：失败解锁后 currentVaultId==nil / isEncrypted==false / activeProvider==nil（子缺陷 2 零残留）
//   T-6  静态：Unlock.swift 零命中 `(try? await storageClient.exists` / `(try? await storageClient.listDirectory`
//   T-7  静态：升级块两处 uploadFile 均带 mode: .createIfAbsent；零命中 `try? await storageClient.uploadFile`
//   T-8  静态兼容钉板：`version <= 7`/`.sivCtrMac`/`.sivGcm`/`== "SIV_CTRMAC"` 在、无 `== 9`/`format 9`、
//        invalidPassword 恰 4 抛点（BaiduVaultFormatRWRegression.swift:446-455 耦合面）
//   T-9  动态并发：两并发 unlockVault（同实例）→ 恰一者抛 "in progress" 且 winner 持锁推进
//        （AD-191：断言目标=重入防护语义；winner 成功路径归 T-3 正向控制）
//   T-10 动态：masterkey 下载失败 → 抛出 VFSError 类型（子缺陷 7 契约断言）
//
//  夹具范式：UnlockFailClosedStubStorage（内存 dict + 注入矩阵 + NSLock 计数器，
//   对齐 VaultEnqueueGateRegression stub 先例）+ LocalStorageClient 正向控制（MountUnlockRegression:107 先例）。
//  键空间隔离（learnings #60）：vaultId/临时目录均 d067_ 前缀 + UUID。
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveCrypto
import CloudDriveStorage
import CloudDriveCore
import CryptomatorCryptoLib

private enum VaultUnlockFailClosedFailure: Error { case regression(String) }

// MARK: - 注入式 stub（DEF-067 专用）

/// 内存 StorageClient stub：注入传输错误/fail-open 行为矩阵，NSLock 保护突变计数器。
/// 只实现 7 个协议核心方法（listDirectory/downloadFile/uploadFile三参/createDirectory/delete/move/exists），
/// uploadFile(mode:) 由 StorageClient+Defaults 默认实现提供（exists 检查+三参上传）→ 自动支持 .createIfAbsent。
private final class UnlockFailClosedStubStorage: StorageClient, @unchecked Sendable {
    struct InjectedTransportError: Error, CustomStringConvertible {
        let what: String
        var description: String { "injected transport error: \(what)" }
    }

    // 内存文件/目录夹具（counterLock 保护）
    private var files: [String: Data] = [:]
    private var dirs: Set<String> = ["/"]

    // 注入行为矩阵
    var existsThrows = false                 // WebDAV 型：exists 抛传输错误
    var existsAlwaysFalse = false            // BaiduPan 型：exists 内部 fail-open 恒 false
    var listThrows = false                   // LIST 抛传输错误
    var downloadThrowsPaths: Set<String> = [] // downloadFile 抛错路径集
    var listSleepNanos: UInt64 = 0           // LIST 入睡时长（T-9 确定性窗口）

    // NSLock 计数器
    private let counterLock = NSLock()
    private var _createDirectoryHits = 0
    private var _uploadFileHits = 0
    private var _deleteHits = 0
    private var _listEntered = 0

    var createDirectoryHits: Int { counterLock.lock(); defer { counterLock.unlock() }; return _createDirectoryHits }
    var uploadFileHits: Int { counterLock.lock(); defer { counterLock.unlock() }; return _uploadFileHits }
    var deleteHits: Int { counterLock.lock(); defer { counterLock.unlock() }; return _deleteHits }
    var listEntered: Int { counterLock.lock(); defer { counterLock.unlock() }; return _listEntered }

    // 夹具读写（测试侧）
    func setFile(_ path: String, data: Data) { counterLock.lock(); defer { counterLock.unlock() }; files[path] = data }
    func fileData(_ path: String) -> Data? { counterLock.lock(); defer { counterLock.unlock() }; return files[path] }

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
        counterLock.lock()
        _listEntered += 1
        let sleep = listSleepNanos
        let shouldThrow = listThrows
        counterLock.unlock()
        if sleep > 0 { try? await Task.sleep(nanoseconds: sleep) }
        if shouldThrow { throw InjectedTransportError(what: "listDirectory(\(path))") }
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
        if downloadThrowsPaths.contains(path) { throw InjectedTransportError(what: "downloadFile(\(path))") }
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

func runVaultUnlockFailClosedRegressionTests() async throws {
    print("""

    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    🧪 Running Vault Unlock Fail-Closed Regressions (DEF-067)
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

    func isVaultNotFound(_ error: Error?) -> Bool {
        guard let e = error as? VFSError else { return false }
        if case .vaultNotFound = e { return true }
        return false
    }

    func isInvalidPassword(_ error: Error?) -> Bool {
        guard let e = error as? VFSError else { return false }
        if case .invalidPassword = e { return true }
        return false
    }

    let fm = FileManager.default

    // ──────────────────────────────────────────────────────────────
    // T-1（动态/WebDAV 型）：exists 抛传输错误 → unlockVault 抛错且非 vaultNotFound；突变计数全 0
    //   链路：resolveVaultPath（DEF-059 区 try? 全吞）返回 cleanStorage → L45 严格探测抛错（fail-closed）
    // ──────────────────────────────────────────────────────────────
    let stub1 = UnlockFailClosedStubStorage()
    stub1.existsThrows = true
    let vfs1 = VirtualFileSystem()
    vfs1.configureStorage(client: stub1)
    var t1Error: Error? = nil
    do {
        try await vfs1.unlockVault(password: "D067-pw-1!", storagePath: "/", vaultId: "d067_t1_\(UUID().uuidString.prefix(8))")
    } catch {
        t1Error = error
    }
    verify("T-1",
           t1Error != nil
            && !isVaultNotFound(t1Error)
            && stub1.createDirectoryHits == 0
            && stub1.uploadFileHits == 0
            && stub1.deleteHits == 0,
           "exists 传输错误 → 抛错（非 vaultNotFound 误诊，实测 \(String(describing: t1Error))）+ createDirectory/uploadFile/delete 全 0 次")

    // ──────────────────────────────────────────────────────────────
    // T-2（动态/Baidu 型双层 fail-open 模拟）：exists 恒 false + listDirectory 抛错
    //   → 自动初始化闸门被阻断（LIST 无正面证据=拒绝初始化），抛错；突变计数全 0
    // ──────────────────────────────────────────────────────────────
    let stub2 = UnlockFailClosedStubStorage()
    stub2.existsAlwaysFalse = true
    stub2.listThrows = true
    let vfs2 = VirtualFileSystem()
    vfs2.configureStorage(client: stub2)
    var t2Error: Error? = nil
    do {
        try await vfs2.unlockVault(password: "D067-pw-2!", storagePath: "/", vaultId: "d067_t2_\(UUID().uuidString.prefix(8))")
    } catch {
        t2Error = error
    }
    verify("T-2",
           t2Error != nil
            && !isVaultNotFound(t2Error)
            && stub2.createDirectoryHits == 0
            && stub2.uploadFileHits == 0
            && stub2.deleteHits == 0,
           "exists 恒 false + LIST 抛错 → auto-init 闸门阻断抛错（实测 \(String(describing: t2Error))）+ createDirectory/uploadFile/delete 全 0 次（fail-closed 核心证据）")

    // ──────────────────────────────────────────────────────────────
    // T-3（动态正向控制）：已存在空目录 + LIST 成功（LocalStorageClient 绝对路径语义）
    //   → auto-heal 初始化仍发生且解锁成功（pinned 特性不破，对齐 MountUnlockRegression T-3 setup 语义）
    // ──────────────────────────────────────────────────────────────
    let localDir3 = fm.temporaryDirectory.appendingPathComponent("d067_t3_\(UUID().uuidString)")
    try fm.createDirectory(at: localDir3, withIntermediateDirectories: true)
    defer { try? fm.removeItem(at: localDir3) }
    let vfs3 = VirtualFileSystem()
    let storage3 = LocalStorageClient()
    storage3.configureSecurityScope(url: localDir3)
    vfs3.configureStorage(client: storage3)
    let vaultId3 = "d067_t3_\(UUID().uuidString.prefix(8))"
    var t3Error: Error? = nil
    do {
        try await vfs3.unlockVault(password: "D067-pw-3!", storagePath: localDir3.path, vaultId: vaultId3)
    } catch {
        t3Error = error
    }
    let t3ConfigOnDisk = fm.fileExists(atPath: localDir3.appendingPathComponent("vault.cryptomator").path)
    let t3MKOnDisk = fm.fileExists(atPath: localDir3.appendingPathComponent("masterkey.cryptomator").path)
    verify("T-3",
           t3Error == nil
            && t3ConfigOnDisk && t3MKOnDisk
            && vfs3.currentVaultId == vaultId3
            && vfs3.isEncrypted
            && vfs3.activeProvider != nil,
           "空目录 LIST 成功 → auto-heal 初始化仍发生（vault.cryptomator/masterkey.cryptomator 落盘）且解锁成功（pinned 特性不破；错误=\(String(describing: t3Error))）")

    // ──────────────────────────────────────────────────────────────
    // T-4（动态）：预置 Format 8 vault + 探测抛错 → 非 vaultNotFound/非 invalidPassword；fixture 字节零改动
    //   夹具：storagePath "/" + 预置 "/vault.cryptomator"+"/masterkey.cryptomator"
    //   （VFSEncryption().generateMasterKey() + MasterkeyFile.lock(vaultVersion:8) + CryptomatorVaultConfig.create）
    // ──────────────────────────────────────────────────────────────
    let stub4 = UnlockFailClosedStubStorage()
    let pw4 = "D067-pw-4!"
    let mk4 = try VFSEncryption().generateMasterKey().key
    let mkData4 = try MasterkeyFile.lock(masterkey: mk4, vaultVersion: 8, passphrase: pw4)
    let (_, jwtData4) = try CryptomatorVaultConfig.create(masterKey: mk4)
    stub4.setFile("/vault.cryptomator", data: jwtData4)
    stub4.setFile("/masterkey.cryptomator", data: mkData4)
    let configBefore4 = stub4.fileData("/vault.cryptomator")
    let mkBefore4 = stub4.fileData("/masterkey.cryptomator")
    stub4.existsThrows = true
    let vfs4 = VirtualFileSystem()
    vfs4.configureStorage(client: stub4)
    var t4Error: Error? = nil
    do {
        try await vfs4.unlockVault(password: pw4, storagePath: "/", vaultId: "d067_t4_\(UUID().uuidString.prefix(8))")
    } catch {
        t4Error = error
    }
    verify("T-4",
           t4Error != nil
            && !isVaultNotFound(t4Error)
            && !isInvalidPassword(t4Error)
            && stub4.fileData("/vault.cryptomator") == configBefore4
            && stub4.fileData("/masterkey.cryptomator") == mkBefore4
            && stub4.createDirectoryHits == 0
            && stub4.uploadFileHits == 0
            && stub4.deleteHits == 0,
           "预置 Format 8 vault + 探测抛错 → 非 vaultNotFound/非 invalidPassword（实测 \(String(describing: t4Error))）+ fixture 字节零改动（readback 相等）")

    // ──────────────────────────────────────────────────────────────
    // T-5（动态/子缺陷 2）：失败解锁后状态零残留
    //   无参构造（init(vaultId:) 有参形态 init 即写 currentVaultId，故 T-5 必须无参构造）
    //   失败路径走「探测链抛错」（L45 前），不经 auto-init（initializeVault 内部 :112/:158 写 currentVaultId=禁碰区）
    // ──────────────────────────────────────────────────────────────
    let stub5 = UnlockFailClosedStubStorage()
    stub5.existsThrows = true
    let vfs5 = VirtualFileSystem()
    vfs5.configureStorage(client: stub5)
    var t5Error: Error? = nil
    do {
        try await vfs5.unlockVault(password: "D067-pw-5!", storagePath: "/", vaultId: "d067_t5_\(UUID().uuidString.prefix(8))")
    } catch {
        t5Error = error
    }
    verify("T-5",
           t5Error != nil
            && vfs5.currentVaultId == nil
            && vfs5.isEncrypted == false
            && vfs5.activeProvider == nil,
           "失败解锁后 currentVaultId==nil / isEncrypted==false / activeProvider==nil（入口提前写已移除，失败路径零残留）")

    // ──────────────────────────────────────────────────────────────
    // T-6（静态）：Unlock.swift 零命中 fail-open 探测形态
    // ──────────────────────────────────────────────────────────────
    let unlockSrc = readSource("Sources/CloudDriveCore/VFS/Lifecycle/VirtualFileSystem+Unlock.swift")
    verify("T-6",
           !unlockSrc.isEmpty
            && !unlockSrc.contains("(try? await storageClient.exists")
            && !unlockSrc.contains("(try? await storageClient.listDirectory"),
           "Unlock.swift 零命中 `(try? await storageClient.exists` / `(try? await storageClient.listDirectory`（探测链 fail-closed 化钉板）")

    // ──────────────────────────────────────────────────────────────
    // T-7（静态）：升级块两处 uploadFile 均带 mode: .createIfAbsent；零命中 try? 静默上传
    // ──────────────────────────────────────────────────────────────
    let createIfAbsentCount = unlockSrc.components(separatedBy: "mode: .createIfAbsent").count - 1
    verify("T-7",
           createIfAbsentCount >= 2
            && !unlockSrc.contains("try? await storageClient.uploadFile"),
           "升级块 uploadFile 带 mode: .createIfAbsent（实测 \(createIfAbsentCount) 处 ≥2）+ 零命中 `try? await storageClient.uploadFile`（条件写+不吞错）")

    // ──────────────────────────────────────────────────────────────
    // T-8（静态兼容钉板）：BaiduVaultFormatRWRegression.swift:446-455 耦合面
    //   version <= 7/.sivCtrMac/.sivGcm/== "SIV_CTRMAC" 在；无 `== 9`/`format 9`（含注释）；invalidPassword 恰 4 抛点
    // ──────────────────────────────────────────────────────────────
    let invalidPasswordCount = unlockSrc.components(separatedBy: "throw VFSError.invalidPassword").count - 1
    verify("T-8",
           unlockSrc.contains("version <= 7")
            && unlockSrc.contains(".sivCtrMac")
            && unlockSrc.contains(".sivGcm")
            && unlockSrc.contains("== \"SIV_CTRMAC\"")
            && !unlockSrc.contains("== 9")
            && !unlockSrc.contains("format 9")
            && invalidPasswordCount == 4,
           "BVRW 钉板：version<=7/.sivCtrMac/.sivGcm/SIV_CTRMAC 分支在 + 无 `== 9`/`format 9` 字面 + invalidPassword 恰 4 抛点（实测 \(invalidPasswordCount)）")

    // ──────────────────────────────────────────────────────────────
    // T-9（动态并发/子缺陷 8b）：两个并发 unlockVault（同 vfs 实例）
    //   确定性：winner LIST 睡 300ms（持重入守卫），主测 poll listEntered≥1 才放 loser
    //   断言（AD-191 精确化）：恰一错含 "in progress" + winner 不含 "in progress"（持锁推进，
    //   允许 vaultNotFound 等夹具形态错误；成功终态断言归 T-3 正向控制组）
    // ──────────────────────────────────────────────────────────────
    let stub9 = UnlockFailClosedStubStorage()
    stub9.listSleepNanos = 300_000_000 // 300ms
    let vfs9 = VirtualFileSystem()
    vfs9.configureStorage(client: stub9)
    let vaultId9 = "d067_t9_\(UUID().uuidString.prefix(8))"

    let winnerTask = Task { () -> Error? in
        do {
            try await vfs9.unlockVault(password: "D067-pw-9!", storagePath: "/", vaultId: vaultId9)
            return nil
        } catch {
            return error
        }
    }
    // poll 至 winner 进入 LIST（此时已持守卫，300ms 睡眠窗口内 loser 进入必被拒）
    var spins9 = 0
    while stub9.listEntered == 0 && spins9 < 300 {
        try await Task.sleep(nanoseconds: 10_000_000) // 10ms
        spins9 += 1
    }
    var loserError9: Error? = nil
    do {
        try await vfs9.unlockVault(password: "D067-pw-9!", storagePath: "/", vaultId: vaultId9)
    } catch {
        loserError9 = error
    }
    let winnerError9 = await winnerTask.value
    let errors9 = [winnerError9, loserError9].compactMap { $0 }
    let inProgressCount = errors9.filter { error in
        guard let vfsError = error as? VFSError, case .fileOperationFailed(let msg) = vfsError else { return false }
        return msg.contains("in progress")
    }.count
    let winnerInProgress9: Bool = {
        guard let vfsError = winnerError9 as? VFSError, case .fileOperationFailed(let msg) = vfsError else { return false }
        return msg.contains("in progress")
    }()
    // AD-191：T-9 验证重入防护语义（恰一推进）；winner 成功路径归 T-3 正向控制（夹具不持久化 auto-heal 产物，winner 可抛 vaultNotFound=夹具假象非防护失效）
    verify("T-9",
           spins9 < 300
            && inProgressCount == 1
            && !winnerInProgress9,
           "并发重入被拒：恰一错含 \"in progress\"（实测 \(inProgressCount)）+ winner 持锁推进（winner 错误=\(String(describing: winnerError9)) 不含 \"in progress\"，允许 vaultNotFound 等夹具形态错误；loser 错误=\(String(describing: loserError9))）")

    // ──────────────────────────────────────────────────────────────
    // T-10（动态/子缺陷 7）：masterkey 下载失败路径 → 抛出错误为 VFSError 类型（契约断言）
    //   夹具同 T-4（预置 Format 8 双文件），downloadThrowsPaths 只扎 masterkey 路径
    // ──────────────────────────────────────────────────────────────
    let stub10 = UnlockFailClosedStubStorage()
    let pw10 = "D067-pw-10!"
    let mk10 = try VFSEncryption().generateMasterKey().key
    let mkData10 = try MasterkeyFile.lock(masterkey: mk10, vaultVersion: 8, passphrase: pw10)
    let (_, jwtData10) = try CryptomatorVaultConfig.create(masterKey: mk10)
    stub10.setFile("/vault.cryptomator", data: jwtData10)
    stub10.setFile("/masterkey.cryptomator", data: mkData10)
    stub10.downloadThrowsPaths = ["/masterkey.cryptomator"]
    let vfs10 = VirtualFileSystem()
    vfs10.configureStorage(client: stub10)
    var t10Error: Error? = nil
    do {
        try await vfs10.unlockVault(password: pw10, storagePath: "/", vaultId: "d067_t10_\(UUID().uuidString.prefix(8))")
    } catch {
        t10Error = error
    }
    verify("T-10",
           t10Error != nil && t10Error is VFSError,
           "masterkey 下载失败 → 抛出 VFSError 类型（实测 \(String(describing: t10Error))；统一错误契约，调用方按 VFSError 分类归因）")

    // ──────────────────────────────────────────────────────────────
    // 汇总
    // ──────────────────────────────────────────────────────────────
    let total = passed + failed
    print("📋 VaultUnlockFailClosedRegression: \(passed)/\(total) checks passed（T-1..T-10）")
    if failed > 0 {
        print("❌ 失败项: \(failureMessages.joined(separator: "; "))")
        throw VaultUnlockFailClosedFailure.regression("\(failed) check(s) failed")
    }
    print("✅ VaultUnlockFailClosedRegression 全部通过（T-1..T-10）")
}
