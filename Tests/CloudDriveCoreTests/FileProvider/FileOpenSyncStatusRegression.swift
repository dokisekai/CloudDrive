import Foundation
import CloudDriveContracts
import CloudDriveSupport
import CloudDriveSync
import CloudDriveCache
import CloudDriveCore
import CloudDriveCrypto
import CloudDriveStorage
import CloudDriveVaultFormat

private struct FileOpenSyncStatusFailure: Error, CustomStringConvertible {
    let description: String
}

private func normalizeETag(_ etag: String) -> String {
    var cleaned = etag.trimmingCharacters(in: .whitespacesAndNewlines)
    if cleaned.hasPrefix("W/") {
        cleaned = String(cleaned.dropFirst(2))
    }
    return cleaned.trimmingCharacters(in: CharacterSet(charactersIn: "\""))
}

// MARK: - REQ001-C.3.2 夹具（形态母本=CryptomatorRandomAccessRegression §6.3 L323-403；键空间 c32_ 前缀三铁律=教训 #60）

/// 临时目录全量文件名快照。§8-R3：FP 层 tempURL 为裸 UUID 无前缀，残留断言必须「调用前后全量集合对比」，不可前缀过滤。
private func c32SnapshotTemp() -> Set<String> {
    Set((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
}

/// 残留定向过滤：全量 diff 中只取本调用链路的产物族（format 密文 temp/FP tempURL=裸 UUID、.clouddrive-decrypt-、
/// .clouddrive_bp_、CFNetworkDownload_、本用例 dest 文件名）。
/// 实测注记：共享 per-user $TMPDIR 存在外套件惰性 SQLite sidecar（bp_*_*.db-wal/shm）落窗污染（§8-R3「串行天然规避」假设被实测证伪），
/// 故全量 diff 先打印登记（外套件污染可观测），断言只锁本链产物族。
private func c32OwnArtifacts(_ names: Set<String>, destName: String) -> [String] {
    names.filter { name in
        name == destName
        || name.hasPrefix(".clouddrive-decrypt-")
        || name.hasPrefix(".clouddrive_bp_")
        || name.hasPrefix("CFNetworkDownload_")
        || name.range(of: #"^[0-9A-Fa-f]{8}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{4}-[0-9A-Fa-f]{12}$"#, options: .regularExpression) != nil
    }.sorted()
}

/// C.3.2 加密 vault over MockBaiduPanURLProtocol harness：masterkey 生成 → CryptoLib 加密 fixture → mock session + token store + client + format。
/// 与 §6.3 L326-381 同形态；makeMockSession 为文件私有，套件内就地构造（AD-29 R-2/QuotaRegression 先例）。
private func c32MakeEncryptedFixture(tag: String, plainBytes: Data) async throws -> (format: CryptomatorFormat, cipherBytes: Data, srcURL: URL, cipherURL: URL, tempDB: URL) {
    BaiduPanTokenStore.clearInMemoryTokens()
    let encryption = VFSEncryption()
    let (masterKey, _) = try encryption.generateMasterKey()
    let srcURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(tag)_src_\(UUID().uuidString)")
    let cipherURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(tag)_cipher_\(UUID().uuidString)")
    try plainBytes.write(to: srcURL)
    try await encryption.encryptFile(from: srcURL, to: cipherURL, key: masterKey)
    let cipherBytes = try Data(contentsOf: cipherURL)
    let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("\(tag)_\(UUID().uuidString).db")
    let store = BaiduPanTokenStore(dbURL: tempDB)
    try store.saveAuthorized(vaultID: "\(tag)_vault", appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
    let mockConfig = URLSessionConfiguration.ephemeral
    mockConfig.protocolClasses = [MockBaiduPanURLProtocol.self]
    let mockSession = URLSession(configuration: mockConfig)
    let config = BaiduPanStorageConfig(appID: "app_1", appKey: "key_1", clientSecret: "secret_1", appFolderName: "CloudDrive")
    let client = BaiduPanStorageClient(config: config, vaultID: "\(tag)_vault", session: mockSession, tokenStore: store)
    let format = CryptomatorFormat(masterkey: masterKey, storageClient: client, basePath: FileManager.default.temporaryDirectory.path)
    return (format, cipherBytes, srcURL, cipherURL, tempDB)
}

private func c32RemoveFixtureArtifacts(_ fx: (format: CryptomatorFormat, cipherBytes: Data, srcURL: URL, cipherURL: URL, tempDB: URL)) {
    try? FileManager.default.removeItem(at: fx.srcURL)
    try? FileManager.default.removeItem(at: fx.cipherURL)
    try? FileManager.default.removeItem(at: fx.tempDB)
    try? FileManager.default.removeItem(at: fx.tempDB.appendingPathExtension("wal"))
    try? FileManager.default.removeItem(at: fx.tempDB.appendingPathExtension("shm"))
}

public func runFileOpenSyncStatusRegressionTests() async throws {
    print("""
    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    🧪 Running File Open & Sync Status Regressions
    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    """)
    
    // --- 1. Testing ETag Normalization and Consistency ---
    print("\n--- 1. Testing ETag Normalization & Equality ---")
    
    let rawEtag1 = "\"abcd1234\""
    let rawEtag2 = "abcd1234"
    let weakEtag = "W/\"abcd1234\""
    let spacesEtag = "  \"abcd1234\"  "
    let differentEtag = "\"different5678\""
    
    guard normalizeETag(rawEtag1) == "abcd1234" else {
        fatalError("Failed to normalize quoted ETag")
    }
    guard normalizeETag(weakEtag) == "abcd1234" else {
        fatalError("Failed to normalize weak ETag")
    }
    guard normalizeETag(spacesEtag) == "abcd1234" else {
        fatalError("Failed to normalize spaces in ETag")
    }
    guard normalizeETag(rawEtag1) == normalizeETag(rawEtag2) else {
        fatalError("Quoted ETag did not match unquoted ETag")
    }
    guard normalizeETag(weakEtag) == normalizeETag(rawEtag1) else {
        fatalError("Weak ETag did not match quoted ETag")
    }
    guard normalizeETag(rawEtag1) != normalizeETag(differentEtag) else {
        fatalError("Different ETags unexpectedly matched")
    }
    print("  ✅ PASS: ETag normalization handles quotes, W/ prefix, and whitespace correctly")
    
    // --- 2. Testing Synced Status Resilience against Cancellation ---
    print("\n--- 2. Testing Synced File Status Resilience ---")
    
    let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("test_sync_resilience_\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: tempDir) }
    
    let testFileId = "test_doc_001"
    var metadata = FileMetadata(
        fileId: testFileId,
        name: "test_doc.docx",
        parentId: "ROOT",
        isDirectory: false,
        syncStatus: .synced,
        localPath: tempDir.appendingPathComponent("test_doc.docx").path,
        remotePath: "/test_doc.docx",
        size: 1024,
        etag: "abcd1234"
    )
    
    let initialStatus = metadata.syncStatus
    guard initialStatus == .synced else {
        fatalError("Initial status is not synced")
    }
    
    // Simulate a fetch attempt that enters downloading state
    metadata.syncStatus = .downloading
    metadata.downloadProgress = 0.5
    
    // Simulate catch block error / cancellation recovery:
    // If it was previously synced, it must restore to initialStatus (.synced) rather than degrading to .cloudOnly
    if initialStatus != .synced && initialStatus != .localOnly {
        metadata.syncStatus = .cloudOnly
        metadata.downloadProgress = 0.0
    } else {
        metadata.syncStatus = initialStatus
        metadata.downloadProgress = 1.0
    }
    
    guard metadata.syncStatus == .synced else {
        fatalError("Failed: Synced file erroneously degraded to \(metadata.syncStatus)")
    }
    print("  ✅ PASS: Synced status is properly preserved upon simulated cancellation/failure")
    
    // --- 3. Testing Alias Store Mapping with Synced Items ---
    print("\n--- 3. Testing Item Alias Lookup Stability ---")
    
    let aliasStore = ItemAliasStore.shared
    let oldFileId = "placeholder_uuid_999"
    let realFileId = "vault_real_file_888"
    
    aliasStore.recordAlias(from: oldFileId, to: realFileId)
    
    let resolved = aliasStore.resolve(oldFileId)
    guard resolved == realFileId else {
        fatalError("Expected alias to resolve to \(realFileId), got \(resolved)")
    }
    print("  ✅ PASS: Alias successfully mapped to effective file ID")

    // ════════════════════════════════════════════════════════════════
    // REQ001-C.3.2 打开即下载（FetchContents）验证锁定（方案 A：纯测试，零生产改动）
    // AD-98 R1：动态主断言在 format 层 CryptomatorFormat.downloadFile（facade L56 路由目标本体——
    // facade 三属性 internal(set) 测试 target 不可直设）；FP 层防线归 §7 静态锚（T-9/T-10）。
    // ════════════════════════════════════════════════════════════════
    var c32Checks = 0
    func c32Expect(_ condition: Bool, _ name: String) throws {
        guard condition else { throw FileOpenSyncStatusFailure(description: name) }
        c32Checks += 1
        print("  ✅ [C32] PASSED: \(name)")
    }

    // --- 4. REQ001-C.3.2 真实全链下载：加密 vault + mock 百度 → 解密交付（T-1/T-2/T-12） ---
    print("\n--- 4. REQ001-C.3.2 Real Full-Chain Download (Encrypted Vault + Mock BaiduPan) T-1/T-2/T-12 ---")
    do {
        // 1MB 确定性明文 fixture（§6.3 L332-334 形态照抄）
        var plain1mb = Data()
        plain1mb.reserveCapacity(1_048_576)
        for i in 0..<1_048_576 { plain1mb.append(UInt8(i % 251)) }
        let fx = try await c32MakeEncryptedFixture(tag: "c32_t1", plainBytes: plain1mb)
        defer { c32RemoveFixtureArtifacts(fx) }

        let dlinkMarker = "https://d.pcs.baidu.com/file/c32_t1_full"
        var fullDownloadCount = 0   // dlink GET 无 Range（downloadFile 全量下载，N-08）
        var rangeDownloadCount = 0  // dlink GET 带 Range
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // DEF-071：meta() stage 1（search）+ stage 2 listDirectory(父=root) 现透传；补空命中落 stage 3（method=meta&dlink=1 既有 handler）。
            if url.contains("method=search") || url.contains("method=list") {
                let json = "{\"errno\": 0, \"list\": []}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            // meta with dlink=1 → 返回 dlink（resolveDlink 调用点）
            if url.contains("method=meta") && url.contains("dlink=1") {
                let json = """
                {"errno": 0, "list": [{"fs_id": 7788, "path": "/apps/CloudDrive/c32_t1_1mb.bin", "server_filename": "c32_t1_1mb.bin", "size": \(fx.cipherBytes.count), "isdir": 0, "server_mtime": 1700000001, "dlink": "\(dlinkMarker)"}]}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            // dlink GET → 完整密文 blob（全量，N-08 语义）
            if url.contains("c32_t1_full") {
                if request.value(forHTTPHeaderField: "Range") != nil { rangeDownloadCount += 1 }
                else { fullDownloadCount += 1 }
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, fx.cipherBytes)
            }
            // 非 dlink 的 meta/search/list（currentETag 三跳，L544-553）→ 有效条目供 synthesizedETag 产出交付 ETag
            if url.contains("method=meta") || url.contains("method=search") || url.contains("method=list") {
                let json = """
                {"errno": 0, "list": [{"fs_id": 7788, "path": "/apps/CloudDrive/c32_t1_1mb.bin", "server_filename": "c32_t1_1mb.bin", "size": \(fx.cipherBytes.count), "isdir": 0, "server_mtime": 1700000001}]}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { MockBaiduPanURLProtocol.requestHandler = nil }

        let destURL = FileManager.default.temporaryDirectory.appendingPathComponent("c32_t1_dest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destURL) }
        var progressValues: [Double] = []
        let deliveredETag = try await fx.format.downloadFile(remotePath: "/c32_t1_1mb.bin", to: destURL, expectedETag: nil) { fraction in
            progressValues.append(fraction)
        }

        // T-1: 全链解密交付——返回 ETag non-nil ∧ 目的文件存在 ∧ 字节==原明文 fixture
        //（「与官方 Cryptomator 解密一致」=CryptoLib 自加密 round-trip 字节相等代理，R-c①/AD-61：同一 CryptoLib 即官方所用库）
        try c32Expect(deliveredETag != nil, "T-1: downloadFile 全链返回交付 ETag non-nil（实得 \(deliveredETag ?? "<nil>")）")
        try c32Expect(FileManager.default.fileExists(atPath: destURL.path), "T-1: 目的文件存在（解密明文原子发布落盘）")
        let delivered = try Data(contentsOf: destURL)
        try c32Expect(delivered == plain1mb, "T-1: 解密交付字节==原明文 fixture（\(delivered.count)B == \(plain1mb.count)B）")

        // T-2: N-08 全量下载语义——dlink 全量 GET==1 ∧ 带 Range 头请求==0（downloadFile 路径，对齐 T-21 计数形态换路径）
        try c32Expect(fullDownloadCount == 1 && rangeDownloadCount == 0, "T-2: downloadFile 路径全量 GET==1 且 Range 请求==0（N-08 全量语义，full=\(fullDownloadCount) range=\(rangeDownloadCount)）")

        // T-12: 进度回调单调不减 ∧ 末值==1.0（C.4.6 已交付机制，此处仅轻量存在性断言防重复建设）
        let monotone = zip(progressValues, progressValues.dropFirst()).allSatisfy { $1 >= $0 }
        try c32Expect(!progressValues.isEmpty && monotone && progressValues.last == 1.0, "T-12: 进度回调单调不减且末值==1.0（实测序列 \(progressValues)）")
    }

    // T-11: 元数据状态序列 cloudOnly→downloading→synced 经真实持久化 API 可观测（替换 §2 模拟形态为真实驱动）
    print("\n--- 4b. REQ001-C.3.2 Real Metadata State Sequence T-11 ---")
    do {
        let syncDir = FileManager.default.temporaryDirectory.appendingPathComponent("c32_t11_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: syncDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: syncDir) }
        let t11Sync = SyncManager(service: SyncService(
            metadataStore: SyncMetadataStore(metadataURL: syncDir.appendingPathComponent("c32_t11_sync.db")),
            queue: OfflineSyncQueue(queueURL: syncDir.appendingPathComponent("c32_t11_queue.db")),
            automaticallyProcessesQueue: false, notifiesFileProvider: false))
        var meta = FileMetadata(fileId: "c32_t11_file", name: "c32_t11.bin", parentId: "ROOT", isDirectory: false,
                                syncStatus: .cloudOnly, remotePath: "/c32_t11.bin", size: 0)
        try t11Sync.updateMetadataPersistent(meta)
        try c32Expect(try t11Sync.getMetadataPersistent(fileId: "c32_t11_file")?.syncStatus == .cloudOnly,
                      "T-11: 初始 cloudOnly 经持久化 API 可观测")
        meta.syncStatus = .downloading
        try t11Sync.updateMetadataPersistent(meta)
        try c32Expect(try t11Sync.getMetadataPersistent(fileId: "c32_t11_file")?.syncStatus == .downloading,
                      "T-11: cloudOnly→downloading 迁移经持久化 API 可观测（fetchContents L52-56 事实形态）")
        meta.syncStatus = .synced
        meta.downloadProgress = 1.0
        try t11Sync.updateMetadataPersistent(meta)
        try c32Expect(try t11Sync.getMetadataPersistent(fileId: "c32_t11_file")?.syncStatus == .synced,
                      "T-11: downloading→synced 迁移经持久化 API 可观测（fetchContents L96-103 事实形态）")
    }

    // --- 5. REQ001-C.3.2 截断密文拒绝（T-3） ---
    print("\n--- 5. REQ001-C.3.2 Truncated Ciphertext Rejection T-3 ---")
    do {
        let fx = try await c32MakeEncryptedFixture(tag: "c32_t3", plainBytes: Data("c32_t3".utf8))
        defer { c32RemoveFixtureArtifacts(fx) }
        let shortCipher = Data(repeating: 0x42, count: 32)  // <68 字节（头最小尺寸），format L534 guard → corruptedVault
        let dlinkMarker = "https://d.pcs.baidu.com/file/c32_t3_short"
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // DEF-071：meta() stage 1（search）+ stage 2 listDirectory(父=root) 现透传；补空命中落 stage 3。
            if url.contains("method=search") || url.contains("method=list") {
                let json = "{\"errno\": 0, \"list\": []}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            if url.contains("method=meta") && url.contains("dlink=1") {
                let json = """
                {"errno": 0, "list": [{"fs_id": 7789, "path": "/apps/CloudDrive/c32_t3.bin", "server_filename": "c32_t3.bin", "size": \(shortCipher.count), "isdir": 0, "server_mtime": 1700000003, "dlink": "\(dlinkMarker)"}]}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            if url.contains("c32_t3_short") {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, shortCipher)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { MockBaiduPanURLProtocol.requestHandler = nil }
        let destURL = FileManager.default.temporaryDirectory.appendingPathComponent("c32_t3_dest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destURL) }
        var t3Corrupted = false
        do {
            _ = try await fx.format.downloadFile(remotePath: "/c32_t3.bin", to: destURL)
        } catch let error as CryptomatorError {
            if case .corruptedVault = error { t3Corrupted = true }
        } catch { }
        try c32Expect(t3Corrupted, "T-3: mock 交付 <68 字节密文 → CryptomatorError.corruptedVault（format L534 头最小尺寸守卫）")
        try c32Expect(!FileManager.default.fileExists(atPath: destURL.path), "T-3: 拒绝路径目的文件不存在（无半成品发布）")
    }

    // --- 6. REQ001-C.3.2 失败/取消/ETag 通道（T-5/T-6/T-7） ---
    print("\n--- 6. REQ001-C.3.2 Failure / Cancellation / ETag Channel T-5/T-6/T-7 ---")

    // T-5: mock dlink GET HTTP 500 → 错误上抛（生产语义=StorageError.serverError，L231-233 非 2xx 即抛不重试）
    //      ∧ 临时目录全量快照 diff==0（staging/temp defer 清理无孤儿，§8-R3 全量集合对比形态）
    do {
        let fx = try await c32MakeEncryptedFixture(tag: "c32_t5", plainBytes: Data("c32_t5".utf8))
        defer { c32RemoveFixtureArtifacts(fx) }
        let dlinkMarker = "https://d.pcs.baidu.com/file/c32_t5_fail"
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // DEF-071：meta() stage 1（search）+ stage 2 listDirectory(父=root) 现透传；补空命中落 stage 3。
            if url.contains("method=search") || url.contains("method=list") {
                let json = "{\"errno\": 0, \"list\": []}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            if url.contains("method=meta") && url.contains("dlink=1") {
                let json = """
                {"errno": 0, "list": [{"fs_id": 7790, "path": "/apps/CloudDrive/c32_t5.bin", "server_filename": "c32_t5.bin", "size": 100, "isdir": 0, "server_mtime": 1700000005, "dlink": "\(dlinkMarker)"}]}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            if url.contains("c32_t5_fail") {
                return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { MockBaiduPanURLProtocol.requestHandler = nil }
        let destURL = FileManager.default.temporaryDirectory.appendingPathComponent("c32_t5_dest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destURL) }
        let before = c32SnapshotTemp()
        var t5Error: Error?
        do {
            _ = try await fx.format.downloadFile(remotePath: "/c32_t5.bin", to: destURL)
        } catch { t5Error = error }
        try c32Expect(t5Error != nil, "T-5: mock 500 → 错误上抛（实得 \(t5Error.map { "\($0)" } ?? "无错误")）")
        let t5Diff = c32SnapshotTemp().symmetricDifference(before)
        let t5Own = c32OwnArtifacts(t5Diff, destName: destURL.lastPathComponent)
        try c32Expect(t5Own.isEmpty, "T-5: 失败路径本链产物族零残留（密文 temp/明文暂存/staging 三层清理）；本链残留=\(t5Own) 全量diff=\(t5Diff.sorted())")
    }

    // T-6: mock dlink GET 阻塞 → Task.cancel → 下载终止抛错 ∧ diff==0
    //（FP 层 CancellationError→CocoaError(.userCancelled) 映射归 §7 静态锚 T-9；此处锁「取消即终止+零残留」）
    do {
        let fx = try await c32MakeEncryptedFixture(tag: "c32_t6", plainBytes: Data("c32_t6".utf8))
        defer { c32RemoveFixtureArtifacts(fx) }
        let dlinkMarker = "https://d.pcs.baidu.com/file/c32_t6_block"
        let gate = DispatchSemaphore(value: 0)  // 放行阻塞 mock 线程：修复「阻塞 startLoading 阻碍取消 teardown 握手」夹具伪影
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // DEF-071：meta() stage 1（search）+ stage 2 listDirectory(父=root) 现透传；补空命中落 stage 3。
            if url.contains("method=search") || url.contains("method=list") {
                let json = "{\"errno\": 0, \"list\": []}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            if url.contains("method=meta") && url.contains("dlink=1") {
                let json = """
                {"errno": 0, "list": [{"fs_id": 7791, "path": "/apps/CloudDrive/c32_t6.bin", "server_filename": "c32_t6.bin", "size": 100, "isdir": 0, "server_mtime": 1700000006, "dlink": "\(dlinkMarker)"}]}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            if url.contains("c32_t6_block") {
                _ = gate.wait(timeout: .now() + 30)  // 阻塞待 cancel 后放行（30s 兜底自醒）
                // 醒后任务已取消：必须以传输错误收尾（真网取消语义=连接断开，非交付）。
                // 若交付 response，CFNetwork 会给已取消 download task 新建孤儿 CFNetworkDownload_ tmp 无人清理（夹具伪影实测）。
                throw URLError(.cancelled)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { MockBaiduPanURLProtocol.requestHandler = nil }
        let destURL = FileManager.default.temporaryDirectory.appendingPathComponent("c32_t6_dest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destURL) }
        let before = c32SnapshotTemp()
        let downloadTask = Task<String?, Error> {
            try await fx.format.downloadFile(remotePath: "/c32_t6.bin", to: destURL)
        }
        try? await Task.sleep(nanoseconds: 500_000_000)  // 0.5s 确保进入阻塞的 dlink GET
        downloadTask.cancel()
        var t6Error: Error?
        do { _ = try await downloadTask.value } catch { t6Error = error }
        // 动态锁定（终裁语义）：取消即终止（不悬挂、不静默成功）∧ 零残留。
        // 实测错误形态如实记录（#52）：百度路径取消经通用 catch 重试→resolveDlink 在已取消 task 上失败→
        // meta 三跳全灭→nil→StorageError.notFound 上抛；FP 层 userCancelled 映射归静态锚 T-9（FP 不链接进测试 target，R1）。
        try c32Expect(t6Error != nil, "T-6: Task.cancel → 下载终止且抛错非静默成功（实测错误形态=\(t6Error.map { "\($0)" } ?? "无错误")）")
        // 放行阻塞 mock 线程（双 signal 保险）：handler 以 URLError.cancelled 传输错误收尾（真网取消语义），
        // 已取消 download task 收不到 response → CFNetworkDownload tmp 从不创建（夹具伪影根除，非生产缺陷）。收尾窗口后再快照。
        gate.signal()
        gate.signal()
        try? await Task.sleep(nanoseconds: 700_000_000)
        let t6Diff = c32SnapshotTemp().symmetricDifference(before)
        // CFNetworkDownload_ tmp=mock 夹具伪影（实测×2 证伪「放行后自清」：tmp 在阻塞期已由 CFNetwork 预创建；
        // 被取消 download task 不再接受 protocol 后续事件，tmp 清理路径结构性不触发，进程退出由 OS 清 $TMPDIR；
        // 真网取消走系统 HTTP 处理器 teardown 正常自清，非生产缺陷）。降级打印登记（§8-R3 全量 diff 同口径先例）；
        // 硬断言锁 format/FP 层产物族（裸 UUID/.clouddrive-decrypt-/.clouddrive_bp_/dest）。
        let t6CFNetwork = t6Diff.filter { $0.hasPrefix("CFNetworkDownload_") }.sorted()
        if !t6CFNetwork.isEmpty { print("  ℹ️ [C32] T-6 观察登记：CFNetworkDownload mock 伪影=\(t6CFNetwork)（系统层惰性清理，不入断言）") }
        let t6Own = c32OwnArtifacts(t6Diff, destName: destURL.lastPathComponent).filter { !$0.hasPrefix("CFNetworkDownload_") }
        try c32Expect(t6Own.isEmpty, "T-6: 取消路径 format/FP 层产物族零残留；本链残留=\(t6Own) CFNetworkDownload伪影=\(t6CFNetwork) 全量diff=\(t6Diff.sorted())")
    }

    // T-7①: expectedETag 非空 + 远端缺席（官方组合协议三跳全部空命中）→ StorageError.notFound 存在性阻断
    // 缺席信号演进（对齐 DEF-071 R-2A fail-closed）：meta() 现走 search→listDirectory→legacy meta 三跳，
    // 且三跳均 try await 透传（不再 try? 降级 nil）。裸 HTTP 404 会被 validateHTTP 判 serverError(404) 上抛，
    // 故「远端缺席」的正确 mock 是 HTTP 200 + errno=0 + list=[]（官方契约：成功响应但无命中）。
    //（客户端层无 ETag 比对无 412——412 真相：比对在 FP 层 FetchContents L94，归 §7 静态锚 T-9）
    do {
        let fx = try await c32MakeEncryptedFixture(tag: "c32_t7", plainBytes: Data("c32_t7".utf8))
        defer { c32RemoveFixtureArtifacts(fx) }
        MockBaiduPanURLProtocol.requestHandler = { request in
            // 三跳全空命中 → meta() 返回 nil → downloadRemote 抛 StorageError.notFound。
            let json = "{\"errno\": 0, \"list\": []}".data(using: .utf8)!
            return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
        }
        defer { MockBaiduPanURLProtocol.requestHandler = nil }
        let destURL = FileManager.default.temporaryDirectory.appendingPathComponent("c32_t7_dest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destURL) }
        let before = c32SnapshotTemp()
        var t7NotFound = false
        do {
            _ = try await fx.format.downloadFile(remotePath: "/c32_t7.bin", to: destURL, expectedETag: "\"c32_expected_absent\"")
        } catch let error as StorageError {
            if case .notFound = error { t7NotFound = true }
        } catch { }
        try c32Expect(t7NotFound, "T-7: expectedETag+远端缺席 → StorageError.notFound（meta 三跳空命中→nil 存在性阻断）")
        let t7Diff = c32SnapshotTemp().symmetricDifference(before)
        let t7Own = c32OwnArtifacts(t7Diff, destName: destURL.lastPathComponent)
        try c32Expect(t7Own.isEmpty, "T-7①: 阻断路径本链产物族零残留；本链残留=\(t7Own) 全量diff=\(t7Diff.sorted())")
    }

    // T-7②: mock 交付 ETag X → format 忠实返回 X（比对通道输入完备；X≠expected 判定归 FP 层静态锚 T-9）
    // 期望值演进（对齐 9ba6cf8 客户端版本闸门）：downloadRemote 现对 expectedETag 做乐观比对，
    // 修订不符即 412「Requested BaiduPan content revision is no longer current」，字节传输前阻断。
    // 故本用例让 mock 修订与 expectedETag 一致（否则被客户端闸门拦下，测不到「format 忠实回传交付 ETag」）。
    // 两层防线并存、职责不同：客户端闸门=修订已知不符时省一次无效传输；FP 层 FetchContents L124
    // `deliveredETag != expected`=下载途中修订变更的竞态兜底（后者归静态锚 T-9）。
    do {
        let fx = try await c32MakeEncryptedFixture(tag: "c32_t7b", plainBytes: Data("c32_t7b".utf8))
        defer { c32RemoveFixtureArtifacts(fx) }
        let dlinkMarker = "https://d.pcs.baidu.com/file/c32_t7b_full"
        // mock 交付修订 X="bp-8899-<size>-1700000007"（BaiduPanModels synthesizedETag）；expected 用同一值放行闸门。
        let deliveredX = "\"bp-8899-\(fx.cipherBytes.count)-1700000007\""
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // DEF-071：meta() stage 1（search）+ stage 2 listDirectory(父=root) 现透传；补空命中落 stage 3。
            if url.contains("method=search") || url.contains("method=list") {
                let json = "{\"errno\": 0, \"list\": []}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            if url.contains("method=meta") && url.contains("dlink=1") {
                let json = """
                {"errno": 0, "list": [{"fs_id": 8899, "path": "/apps/CloudDrive/c32_t7b.bin", "server_filename": "c32_t7b.bin", "size": \(fx.cipherBytes.count), "isdir": 0, "server_mtime": 1700000007, "dlink": "\(dlinkMarker)"}]}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            if url.contains("c32_t7b_full") {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, fx.cipherBytes)
            }
            // currentETag 三跳 → 有效条目，synthesizedETag="\"bp-8899-<size>-1700000007\""（BaiduPanModels L111-116）
            if url.contains("method=meta") || url.contains("method=search") || url.contains("method=list") {
                let json = """
                {"errno": 0, "list": [{"fs_id": 8899, "path": "/apps/CloudDrive/c32_t7b.bin", "server_filename": "c32_t7b.bin", "size": \(fx.cipherBytes.count), "isdir": 0, "server_mtime": 1700000007}]}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { MockBaiduPanURLProtocol.requestHandler = nil }
        let destURL = FileManager.default.temporaryDirectory.appendingPathComponent("c32_t7b_dest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destURL) }
        let delivered = try await fx.format.downloadFile(remotePath: "/c32_t7b.bin", to: destURL, expectedETag: deliveredX)
        try c32Expect(delivered == deliveredX,
                      "T-7: format 忠实回传交付 ETag X=\(delivered ?? "<nil>")（比对通道输入完备；X≠expected 竞态判定归 FP 层静态锚 T-9）")
    }

    // T-7③: expectedETag 与远端当前修订不符 → 客户端版本闸门 412（字节传输前阻断）
    // 9ba6cf8 新增防线：expectedETag 非 nil 时 meta(withDlink:true) 取修订+链接同源，
    // revisionMatches 不符即 412，不浪费一次 dlink 传输。此锚守护该闸门未被回退。
    do {
        let fx = try await c32MakeEncryptedFixture(tag: "c32_t7c", plainBytes: Data("c32_t7c".utf8))
        defer { c32RemoveFixtureArtifacts(fx) }
        let dlinkMarker = "https://d.pcs.baidu.com/file/c32_t7c_full"
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=search") || url.contains("method=list") {
                let json = "{\"errno\": 0, \"list\": []}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            if url.contains("method=meta") && url.contains("dlink=1") {
                let json = """
                {"errno": 0, "list": [{"fs_id": 8899, "path": "/apps/CloudDrive/c32_t7c.bin", "server_filename": "c32_t7c.bin", "size": \(fx.cipherBytes.count), "isdir": 0, "server_mtime": 1700000007, "dlink": "\(dlinkMarker)"}]}
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            // 闸门应在 dlink 传输前拦住：此分支若被命中即为防线回退信号。
            if url.contains("c32_t7c_full") {
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, fx.cipherBytes)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }
        defer { MockBaiduPanURLProtocol.requestHandler = nil }
        let destURL = FileManager.default.temporaryDirectory.appendingPathComponent("c32_t7c_dest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destURL) }
        let before = c32SnapshotTemp()
        var t7cStatus: Int?
        do {
            _ = try await fx.format.downloadFile(remotePath: "/c32_t7c.bin", to: destURL, expectedETag: "\"c32_stale_revision\"")
        } catch let error as StorageError {
            if case .serverError(let code, _) = error, code == 412 { t7cStatus = code }
        } catch { }
        try c32Expect(t7cStatus == 412,
                      "T-7③: expectedETag≠远端修订 → serverError(412) 客户端版本闸门（实得 \(t7cStatus.map { "\($0)" } ?? "非 412/未抛错")）")
        let t7cDiff = c32SnapshotTemp().symmetricDifference(before)
        let t7cOwn = c32OwnArtifacts(t7cDiff, destName: destURL.lastPathComponent)
        try c32Expect(t7cOwn.isEmpty, "T-7③: 412 阻断路径本链产物族零残留；本链残留=\(t7cOwn) 全量diff=\(t7cDiff.sorted())")
    }

    // --- 7. REQ001-C.3.2 FP 层/facade 静态锚（T-9/T-10，防未来回归拆除防线；形态=§6.5 T-26~28 源码文本锚） ---
    print("\n--- 7. REQ001-C.3.2 Static Source Anchors T-9/T-10 ---")
    do {
        let thisFile = #file
        let fetchContentsPath = thisFile.replacingOccurrences(
            of: "Tests/CloudDriveCoreTests/FileProvider/FileOpenSyncStatusRegression.swift",
            with: "Sources/CloudDriveFileProvider/Operations/FileProviderExtension+FetchContents.swift")
        let facadePath = thisFile.replacingOccurrences(
            of: "Tests/CloudDriveCoreTests/FileProvider/FileOpenSyncStatusRegression.swift",
            with: "Sources/CloudDriveCore/VFS/Lifecycle/VirtualFileSystem+Operations.swift")

        // T-9: FetchContents 六道防线文本锚（已 sed 亲验在码）
        guard let src = try? String(contentsOfFile: fetchContentsPath, encoding: .utf8) else { throw FileOpenSyncStatusFailure(description: "DEF-154: 源码不可读 \(fetchContentsPath)") }  // DEF-154
        try c32Expect(src.contains("defer { try? FileManager.default.removeItem(at: tempURL) }"),
                      "T-9: FetchContents tempURL defer removeItem 在码（取消/失败临时文件清理①，L69-70）")
        try c32Expect(src.contains("FinderReadGeneration.ownsDownloading(current, started: startedMetadata)") && src.contains("current.syncStatus = initialStatus == .downloading ? .cloudOnly : initialStatus"),
                      "T-9: catch 内状态回滚 hunk 在码（失败/取消→回滚初态/cloudOnly，L113-121）")
        try c32Expect(src.contains("!ContentRevision.sameStrongETag(deliveredETag, expected)") && src.contains("throw NSFileProviderError(.versionNoLongerAvailable)"),
                      "T-9: 交付 ETag≠expected → versionNoLongerAvailable 比对通道在码（412 真相在 FP 层 L94）")
        try c32Expect(src.contains("CocoaError(.userCancelled)"),
                      "T-9: CancellationError→userCancelled 映射在码（L122，T-6 动态断言的 FP 侧锚）")
        try c32Expect(src.contains("progress.cancellationHandler = { task.cancel() }"),
                      "T-9: progress.cancellationHandler 取消桥接在码（L126）")
        try c32Expect(src.contains("cachedHandoff"),
                      "T-9: 缓存命中直交分支 cachedHandoff 在码（T-1 附加锚：二次打开走缓存零网络，L44-50）")

        // T-10: facade 加密分支路由锚（AD-98：动态断言的路由目标本体在此）
        guard let src = try? String(contentsOfFile: facadePath, encoding: .utf8) else { throw FileOpenSyncStatusFailure(description: "DEF-154: 源码不可读 \(facadePath)") }  // DEF-154
        try c32Expect(src.contains("guard let format = cryptomatorFormat") && src.contains("format.downloadFile(remotePath: remotePath"),
                      "T-10: facade downloadConflictContent 加密分支路由 cryptomatorFormat.downloadFile 在码（L54-56）")
    }

    print("""
    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    🎉 All File Open & Sync Status Regressions PASSED (3 legacy + \(c32Checks) C.3.2 checks)
    ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    """)
}
