//
//  PasswordErrorMappingRegression.swift
//  CloudDriveCoreTests
//
//  DEF-065：changeVaultPassword 错误映射 fail-closed 回归套件
//  锚点：Sources/CloudDriveCore/VFS/Lifecycle/VirtualFileSystem+Password.swift（172 行）
//
//  F-P-01：exists/download 传输错误不得折叠为 vaultNotFound/invalidPassword 误报（fail-closed）
//  F-P-02：masterkey 条件写携带 ETag 走 .replace，412 拒覆盖（绝不静默覆盖核心机密载体）
//  DEF-241：masterkey 上传成功后 config exists 探测失败降级 logWarning 不中断（部分成功 UX 边缘）
//
//  断言蓝本 T-1~T-9：
//  - T-1：exists(masterkey) 传输错误不折叠为 vaultNotFound/invalidPassword
//  - T-2：exists 抛错时 downloadCallPaths 为空（else 分支不进）
//  - T-3：masterkey download 失败 → fileOperationFailed（非 invalidPassword）
//  - T-4：unlock 失败（密码错）→ invalidPassword
//  - T-5：config download 失败 → fileOperationFailed（非 invalidPassword，非静默跳过）
//  - T-6：masterkey 上传 412 → 拒覆盖（fileOperationFailed + 零 forceOverwrite）
//  - T-7：download ETag 透传 → upload mode=.replace(expectedETag:)
//  - T-8：happy path 完整改密成功（bkup 创建 + 新 masterkey 可用新密码解锁）
//  - T-9：DEF-241 masterkey 上传成功后 config exists 探测失败降级 logWarning 不中断（密码实已改）
//
//  T-7 要点：stub 须实现 downloadFile(path:to:expectedETag:progress:) 返回真 ETag 字符串
//  （协议默认实现 StorageClient+Defaults.swift:81-86 返回 nil，会破 .replace 模式分支）
//
//  stub 范式参考 UploadPipelineETagRegression.swift D050StubStorage（错误注入+mode 追踪+ETag 返回）
//  masterkey 真数据经 Masterkey.createNew + MasterkeyFile.lock 生成（cryptolib 原生，红线合规）
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
import CryptomatorCryptoLib

private enum DEF065Failure: Error { case assertion(String) }

/// DEF-065 stub 远端：注入面（existsThrows/downloadThrowPaths/upload412Paths）+ 追踪面（callPaths/uploadModes）。
/// T-7 要点：downloadFile(path:to:expectedETag:progress:) 返回真 ETag（覆盖默认 nil）。
private final class PasswordErrorStubStorage: StorageClient, @unchecked Sendable {
    let requiresETagForUpdate = true

    // 注入面
    var existsThrows: Set<String> = []
    // DEF-241 注入面：路径在此集合中时，exists 第 2 次及以后调用抛错（模拟 masterkey 上传成功后 config 探测失败）
    // 默认空集合→对既有 T-1~T-8 零影响（向后兼容）
    var existsThrowsAfterFirstCall: Set<String> = []
    // DEF-241 T-9 修正（编排者 2026-12-10）：resolveVaultPath（changeVaultPassword L11）候选1
    // 会抢先探测 vault.cryptomator 1 次（hasMK1=true 即 return），故 L148 的探测实为第 3 次
    // 调用而非棒设计假设的第 2 次。AfterFirstCall 语义会在 L56（第 2 次，F-P-01 fail-closed
    // 无 catch）提前爆炸，永远打不到 DEF-241 降级路径。精确第 N 次锚定修复此错位。
    var existsThrowsOnExactCall: [String: Int] = [:]
    var downloadThrowPaths: Set<String> = []
    var upload412Paths: Set<String> = []
    var files: [String: Data] = [:]
    var downloadETagToReturn: String? = "\"def065_v1\""

    // 追踪面
    var existsCallPaths: [String] = []
    var existsCallCounts: [String: Int] = [:]
    var downloadCallPaths: [String] = []
    var uploadModesByPath: [String: [StorageWriteMode]] = [:]

    func listDirectory(path: String) async throws -> [StorageResource] { return [] }

    func exists(path: String) async throws -> Bool {
        existsCallPaths.append(path)
        let count = (existsCallCounts[path] ?? 0) + 1
        existsCallCounts[path] = count
        if existsThrows.contains(path) {
            throw StorageError.serverError(statusCode: 503, message: "DEF-065 injected exists transport error")
        }
        if existsThrowsAfterFirstCall.contains(path) && count > 1 {
            throw StorageError.serverError(statusCode: 503, message: "DEF-241 injected exists transport error (post-upload config probe)")
        }
        if let exactN = existsThrowsOnExactCall[path], count == exactN {
            throw StorageError.serverError(statusCode: 503, message: "DEF-241 injected exists transport error (exact call #\(exactN))")
        }
        return files[path] != nil
    }

    // Void 下载重载（生产码 L61 config download 用）— 委托给 expectedETag 重载
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        _ = try await downloadFile(path: path, to: destinationURL, expectedETag: nil, progress: progress)
    }

    // T-7 要点：返回真 ETag 字符串（覆盖默认 nil，否则 masterkeyETag=nil → mode=.forceOverwrite 破 .replace 分支）
    @discardableResult
    func downloadFile(path: String, to destinationURL: URL, expectedETag: String?, progress: @escaping (Double) -> Void) async throws -> String? {
        downloadCallPaths.append(path)
        if downloadThrowPaths.contains(path) {
            throw StorageError.serverError(statusCode: 503, message: "DEF-065 injected download failure")
        }
        guard let data = files[path] else {
            throw StorageError.notFound
        }
        try data.write(to: destinationURL)
        progress(1.0)
        return downloadETagToReturn
    }

    // Void 上传重载 — 委托给 mode 重载（追踪）
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        _ = try await uploadFile(localURL: localURL, to: remotePath, mode: .forceOverwrite, progress: progress)
    }

    // mode 重载 — 追踪 mode + 412 注入（仅 .replace 触发 412）
    @discardableResult
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        uploadModesByPath[remotePath, default: []].append(mode)
        if upload412Paths.contains(remotePath) {
            if case .replace = mode {
                throw StorageError.serverError(statusCode: 412, message: "DEF-065 concurrent modification")
            }
        }
        let data = (try? Data(contentsOf: localURL)) ?? Data()
        files[remotePath] = data
        progress(1.0)
        return "\"def065_\(UUID().uuidString.prefix(8))\""
    }

    func createDirectory(path: String) async throws {}
    func delete(path: String) async throws { files.removeValue(forKey: path) }
    func move(from sourcePath: String, to destinationPath: String) async throws {
        if let data = files.removeValue(forKey: sourcePath) {
            files[destinationPath] = data
        }
    }
}

func runPasswordErrorMappingRegressionTests() async throws {
    func require(_ value: Bool, _ message: String) throws {
        if !value { throw DEF065Failure.assertion(message) }
    }

    let vaultRoot = "/vault065"
    let masterkeyPath = "\(vaultRoot)/masterkey.cryptomator"
    let configPath = "\(vaultRoot)/vault.cryptomator"
    let bkupPath = "\(vaultRoot)/masterkey.cryptomator.bkup"
    let oldPassword = "DEF065_OldPw#1"
    let newPassword = "DEF065_NewPw#2"

    // 公共 masterkey 真数据（cryptolib 原生构造，红线合规）
    let masterKey = try Masterkey.createNew()
    let masterkeyData = try MasterkeyFile.lock(masterkey: masterKey, vaultVersion: 8, passphrase: oldPassword)

    print("\n🔐 [DEF-065] changeVaultPassword 错误映射 fail-closed 回归套件启动")

    // ── T-1：exists(masterkey) 传输错误不折叠为 vaultNotFound/invalidPassword（F-P-01 fail-closed）──
    // 生产码 L26 `try await storageClient.exists(path: masterkeyPath)` 直抛 StorageError（非 VFSError 包裹）
    // 断言精化（§7 偏离）：analysis 蓝图 fileOperationFailed 期望对 L26 不精确——L26 直抛 StorageError，
    // 断言「非 .invalidPassword 且非 .vaultNotFound」即可
    do {
        print("  ▶ T-1: exists transport error not folded into vaultNotFound/invalidPassword")
        let storage = PasswordErrorStubStorage()
        storage.existsThrows = [masterkeyPath]
        let vfs = VirtualFileSystem()
        vfs.configureStorage(client: storage)

        var threw = false
        var badMapping = false
        do {
            try await vfs.changeVaultPassword(oldPassword: oldPassword, newPassword: newPassword, storagePath: vaultRoot, vaultId: "def065_t1")
        } catch {
            threw = true
            if let vfsErr = error as? VFSError {
                if case .invalidPassword = vfsErr { badMapping = true }
                if case .vaultNotFound = vfsErr { badMapping = true }
            }
        }
        try require(threw, "T-1a: exists 抛错必须上抛（不静默成功）")
        try require(!badMapping, "T-1b: exists 传输错误不得误映射为 invalidPassword/vaultNotFound（F-P-01 fail-closed）")
    }

    // ── T-2：exists 抛错时不进入下载分支（downloadCallPaths 为空）──
    do {
        print("  ▶ T-2: exists error short-circuits before download")
        let storage = PasswordErrorStubStorage()
        storage.existsThrows = [masterkeyPath]
        let vfs = VirtualFileSystem()
        vfs.configureStorage(client: storage)
        do { try await vfs.changeVaultPassword(oldPassword: oldPassword, newPassword: newPassword, storagePath: vaultRoot, vaultId: "def065_t2") } catch {}
        try require(storage.downloadCallPaths.isEmpty, "T-2: exists 抛错时 downloadCallPaths 必须为空（实测 \(storage.downloadCallPaths)）")
    }

    // ── T-3：masterkey download 失败映射 fileOperationFailed（非 invalidPassword）──
    // 生产码 L32-41：下载 do/catch → throw VFSError.fileOperationFailed
    do {
        print("  ▶ T-3: masterkey download failure maps to fileOperationFailed")
        let storage = PasswordErrorStubStorage()
        storage.files[masterkeyPath] = masterkeyData
        storage.downloadThrowPaths = [masterkeyPath]
        let vfs = VirtualFileSystem()
        vfs.configureStorage(client: storage)
        var threw = false
        var mappedToInvalidPassword = false
        do {
            try await vfs.changeVaultPassword(oldPassword: oldPassword, newPassword: newPassword, storagePath: vaultRoot, vaultId: "def065_t3")
        } catch let err as VFSError {
            threw = true
            if case .invalidPassword = err { mappedToInvalidPassword = true }
        } catch { threw = true }
        try require(threw, "T-3a: masterkey download 失败必须上抛")
        try require(!mappedToInvalidPassword, "T-3b: download 失败不得映射为 invalidPassword（应 fileOperationFailed）")
    }

    // ── T-4：unlock 失败（密码错）映射 invalidPassword ──
    // 生产码 L47-53：unlock do/catch → throw VFSError.invalidPassword
    do {
        print("  ▶ T-4: wrong old password maps to invalidPassword")
        let storage = PasswordErrorStubStorage()
        storage.files[masterkeyPath] = masterkeyData
        let vfs = VirtualFileSystem()
        vfs.configureStorage(client: storage)
        var invalidPasswordCaught = false
        do {
            try await vfs.changeVaultPassword(oldPassword: "WrongPassword!", newPassword: newPassword, storagePath: vaultRoot, vaultId: "def065_t4")
        } catch let err as VFSError {
            if case .invalidPassword = err { invalidPasswordCaught = true }
        }
        try require(invalidPasswordCaught, "T-4: 密码错必须映射 invalidPassword（实测未捕获）")
    }

    // ── T-5：config download 失败映射 fileOperationFailed（非 invalidPassword，非静默跳过签名校验）──
    // 生产码 L60-66：config 下载 do/catch → throw VFSError.fileOperationFailed
    do {
        print("  ▶ T-5: config download failure maps to fileOperationFailed")
        let storage = PasswordErrorStubStorage()
        storage.files[masterkeyPath] = masterkeyData
        storage.files[configPath] = Data("not-a-jwt".utf8)  // 占位：download 先抛错，decodeUnverified 不可达
        storage.downloadThrowPaths = [configPath]
        let vfs = VirtualFileSystem()
        vfs.configureStorage(client: storage)
        var threw = false
        var mappedToInvalidPassword = false
        do {
            try await vfs.changeVaultPassword(oldPassword: oldPassword, newPassword: newPassword, storagePath: vaultRoot, vaultId: "def065_t5")
        } catch let err as VFSError {
            threw = true
            if case .invalidPassword = err { mappedToInvalidPassword = true }
        } catch { threw = true }
        try require(threw, "T-5a: config download 失败必须上抛（不静默跳过签名校验）")
        try require(!mappedToInvalidPassword, "T-5b: config download 失败不得映射为 invalidPassword（应 fileOperationFailed）")
    }

    // ── T-6：masterkey 上传 412 拒覆盖（F-P-02 条件写）──
    // 生产码 L130-136：mode=.replace(expectedETag:) + 412 catch → throw VFSError.fileOperationFailed("...concurrently...")
    do {
        print("  ▶ T-6: 412 on masterkey replace refuses overwrite")
        let storage = PasswordErrorStubStorage()
        storage.files[masterkeyPath] = masterkeyData
        storage.files[configPath] = Data("not-a-jwt".utf8)  // decodeUnverified 失败→跳过 verify（L67-77 else 分支）
        storage.upload412Paths = [masterkeyPath]
        let vfs = VirtualFileSystem()
        vfs.configureStorage(client: storage)
        var threw = false
        var concurrentlyMsg = false
        do {
            try await vfs.changeVaultPassword(oldPassword: oldPassword, newPassword: newPassword, storagePath: vaultRoot, vaultId: "def065_t6")
        } catch let err as VFSError {
            threw = true
            if case .fileOperationFailed(let msg) = err, msg.contains("concurrently") { concurrentlyMsg = true }
        }
        try require(threw, "T-6a: 412 必须上抛（绝不静默覆盖核心机密载体）")
        try require(concurrentlyMsg, "T-6b: 412 上抛 fileOperationFailed 须含 concurrently 语义")
        let mkModes = storage.uploadModesByPath[masterkeyPath] ?? []
        try require(mkModes.contains(where: { if case .replace = $0 { return true }; return false }), "T-6c: masterkey 上传须走 .replace 条件写（实测 \(mkModes)）")
        try require(!mkModes.contains(.forceOverwrite), "T-6d: 412 后 masterkey .forceOverwrite 零调用（绝不盲覆盖，实测 \(mkModes)）")
    }

    // ── T-7：ETag 透传 → masterkey 上传 mode=.replace(expectedETag:) ──
    // T-7 要点：stub downloadFile(path:to:expectedETag:progress:) 返回真 ETag（默认 nil 会破 .replace 分支）
    do {
        print("  ▶ T-7: download ETag propagates to .replace(expectedETag:) upload mode")
        let storage = PasswordErrorStubStorage()
        storage.files[masterkeyPath] = masterkeyData
        storage.files[configPath] = Data("not-a-jwt".utf8)
        let vfs = VirtualFileSystem()
        vfs.configureStorage(client: storage)
        try await vfs.changeVaultPassword(oldPassword: oldPassword, newPassword: newPassword, storagePath: vaultRoot, vaultId: "def065_t7")
        let mkModes = storage.uploadModesByPath[masterkeyPath] ?? []
        try require(mkModes.contains(.replace(expectedETag: "\"def065_v1\"")), "T-7: masterkey 上传 mode 须 .replace(expectedETag: \"def065_v1\")（实测 \(mkModes)）")
    }

    // ── T-8：happy path 完整改密成功（bkup 创建 + 新 masterkey 可用新密码解锁 + 旧密码失效）──
    do {
        print("  ▶ T-8: happy path password change succeeds end-to-end")
        let storage = PasswordErrorStubStorage()
        storage.files[masterkeyPath] = masterkeyData
        storage.files[configPath] = Data("not-a-jwt".utf8)
        let vfs = VirtualFileSystem()
        vfs.configureStorage(client: storage)
        try await vfs.changeVaultPassword(oldPassword: oldPassword, newPassword: newPassword, storagePath: vaultRoot, vaultId: "def065_t8")

        // bkup 创建 + 内容 == 原 masterkey
        try require(storage.files[bkupPath] != nil, "T-8a: masterkey.cryptomator.bkup 须创建")
        try require(storage.files[bkupPath] == masterkeyData, "T-8b: bkup 内容须 == 原 masterkey 数据")

        // 新 masterkey 可用 newPassword unlock；旧密码失效
        guard let newMKData = storage.files[masterkeyPath] else {
            throw DEF065Failure.assertion("T-8c: 新 masterkey.cryptomator 须上传（实测 nil）")
        }
        let unlocked = try MasterkeyFile.withContentFromData(data: newMKData).unlock(passphrase: newPassword)
        try require(unlocked.rawKey == masterKey.rawKey, "T-8d: 新密码须能解锁新 masterkey（rawKey 一致）")
        var oldPwStillWorks = false
        do { _ = try MasterkeyFile.withContentFromData(data: newMKData).unlock(passphrase: oldPassword); oldPwStillWorks = true } catch {}
        try require(!oldPwStillWorks, "T-8e: 旧密码不得解锁新 masterkey")

        // masterkey 上传走 .replace（条件写）
        let mkModes = storage.uploadModesByPath[masterkeyPath] ?? []
        try require(mkModes.contains(where: { if case .replace = $0 { return true }; return false }), "T-8f: masterkey 上传走 .replace 条件写（实测 \(mkModes)）")
    }

    // ── T-9：DEF-241 masterkey 上传成功后 config exists 探测失败降级 logWarning 不中断 ──
    // 生产码 L139-160：步骤 3 masterkey 上传成功后，步骤 4 config exists 探测失败时
    // 降级为 logWarning + hasConfig=false（best-effort 尝试创建），不抛错中断改密流程。
    // 缓解在场=.bkup 旧密码包裹态兜底；抛错会诱发用户用旧密码重试 → invalidPassword 误报族。
    // 注入：existsThrowsAfterFirstCall=[configPath] → config 第 1 次探测(L56 签名校验)成功，
    // 第 2 次探测(L140 上传后)抛 503，验证降级路径。
    do {
        print("  ▶ T-9: DEF-241 post-upload config probe failure degrades to logWarning (no interrupt)")
        let storage = PasswordErrorStubStorage()
        storage.files[masterkeyPath] = masterkeyData
        storage.files[configPath] = Data("not-a-jwt".utf8)  // L56 探测成功+下载成功+decodeUnverified 失败→跳过签名校验（L67-77 else）
        storage.existsThrowsOnExactCall = [configPath: 3]   // 调用序：resolveVaultPath 候选1(L35)→L56 签名校验→L148 上传后探测；第 3 次（=DEF-241 目标位）抛 503
        let vfs = VirtualFileSystem()
        vfs.configureStorage(client: storage)

        var threw = false
        do {
            try await vfs.changeVaultPassword(oldPassword: oldPassword, newPassword: newPassword, storagePath: vaultRoot, vaultId: "def241_t9")
        } catch {
            threw = true
        }
        // T-9a: 改密不得因 config 探测失败而中断（密码实已更改）
        try require(!threw, "T-9a: DEF-241 masterkey 上传成功后 config exists 探测失败须降级不中断（实测抛错 \(threw)）")

        // T-9b: config exists 对 configPath 调用 3 次（resolveVaultPath 候选1 + L56 签名校验 + L148 上传后探测），证实降级路径为 L148
        let configExistsCount = storage.existsCallCounts[configPath] ?? 0
        try require(configExistsCount == 3, "T-9b: config exists 须被调用 3 次（resolveVaultPath+L56+L148），实测 \(configExistsCount)")

        // T-9c: 密码实已更改——新 masterkey 用新密码可解锁，旧密码失效（证明改密核心成功）
        guard let newMKData = storage.files[masterkeyPath] else {
            throw DEF065Failure.assertion("T-9c: 新 masterkey.cryptomator 须上传（实测 nil）")
        }
        let unlocked = try MasterkeyFile.withContentFromData(data: newMKData).unlock(passphrase: newPassword)
        try require(unlocked.rawKey == masterKey.rawKey, "T-9d: 新密码须能解锁新 masterkey（rawKey 一致）")
        var oldPwStillWorks = false
        do { _ = try MasterkeyFile.withContentFromData(data: newMKData).unlock(passphrase: oldPassword); oldPwStillWorks = true } catch {}
        try require(!oldPwStillWorks, "T-9e: 旧密码不得解锁新 masterkey（密码实已更改）")
    }

    print("✅ DEF-065 password error mapping regression passed")
}
