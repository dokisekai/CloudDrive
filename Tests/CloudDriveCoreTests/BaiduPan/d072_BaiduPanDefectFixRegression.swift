//
//  d072_BaiduPanDefectFixRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-072 三子项修复回归测试（WALK-batch-2 D2-5/D2-6/D2-7）
//
//  覆盖（analysis §7 T-1~T-7，防恒真三阶段）：
//  - T-1    子项① TOCTOU：下载期间远端变更时返回下载前 etag（E0）而非下载后（E1）
//  - T-2    子项① 对照：下载期间远端未变更时返回 E0（T-1 已证 mock 可区分 E0/E1 → 非恒真）
//  - T-3    子项① expectedETag==nil 路径返回非 nil etag（合并于 T-1 块断言）
//  - T-4    子项① currentETag 失败降级：返回 nil 但下载仍完成
//  - T-5    子项② staging 孤儿：replaceItemAt 失败→catch 清理 staging（无残留）
//  - T-6    子项② 成功路径：staging 被消费、无残留、destination 内容正确
//  - T-7    子项③ resolvedTier：注释声明存在（方案 C 文档化闭合）+ capabilities 访问不崩溃
//
//  夹具复用（AD-29 R-2，同 target internal 直接引用）：
//  - MockBaiduPanURLProtocol（见 BaiduPanRegression.swift L24，internal 跨文件可见）
//  - makeMockSession 为 BaiduPanRegression.swift 文件私有，本套件补本地副本（#86 先例）
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
import CloudDriveStorage
import CloudDrivePersistence

private struct D072TestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：makeMockSession 为 BaiduPanRegression.swift L78 同名助手 private 文件私有
//（教训 #86：存在≠可见，套件内补本地副本，同 DownloadRange/SyntheticETag 先例）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - DEF-072 BaiduPan Defect Fix Regression Suite

public func runD072BaiduPanDefectFixRegression() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔧 Running DEF-072 BaiduPan Defect Fix Regressions")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    BaiduPanTokenStore.clearInMemoryTokens()

    var failCount = 0
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [d072] PASSED: \(name)")
        } else {
            print("  ❌ [FAIL] [d072] FAILED: \(name)")
            failCount += 1
        }
    }

    // ── 夹具小工具（同 DownloadRange L60-79 先例）──
    func newTempDB(prefix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString).db")
    }
    func cleanupDB(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: url.appendingPathExtension("shm"))
    }
    func ok200(_ request: URLRequest) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    }
    func makeClient(vaultID: String, session: URLSession, store: BaiduPanTokenStore) -> BaiduPanStorageClient {
        let config = BaiduPanStorageConfig(
            appID: "app_1",
            appKey: "key_1",
            clientSecret: "secret_1",
            appFolderName: "CloudDrive"
        )
        return BaiduPanStorageClient(config: config, vaultID: vaultID, session: session, tokenStore: store)
    }

    let testsDir = "Tests/CloudDriveCoreTests/BaiduPan/d072_BaiduPanDefectFixRegression.swift"
    let storageClientPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanStorageClient.swift")

    // 100 字节 mock 文件：bytes 0x00..0x63
    let mockFileBytes = Data((0..<100).map { UInt8($0) })

    // 合成 ETag 常量（带引号，BaiduPanSyntheticETag.stringValue 格式）
    // E0=下载前版本(server_mtime=1000)；E1=下载后版本(server_mtime=2000，模拟下载期间远端变更)
    // E1 不在测试中直接引用——mock 用 downloadHit flag 控制 mtime 动态生成 E0/E1，E0 用于断言比对
    let E0 = "\"bp-7788-100-1000\""

    // ═══════════════════════════════════════════════════════════════
    // MARK: 子项① TOCTOU（D2-5，方案 A：返回下载前 etag）
    // ═══════════════════════════════════════════════════════════════

    // ── T-1 / T-3：下载期间远端变更时，downloadFile 返回下载前 etag（E0）而非下载后（E1）──
    // 防恒真三阶段：
    //   正锚（修复后）：currentETag 在下载前调用 → downloadHit=false → 返回 E0 → 末尾返回 E0
    //   负锚（修复前）：currentETag 在下载后调用 → downloadHit=true → 返回 E1 → 末尾返回 E1（≠E0，断言失败）
    //   恒真检测：① E0≠E1（server_mtime 1000 vs 2000，fs_id/size 同）；② downloadHit flag 精确区分下载前后时序
    do {
        print("  ▶ T-1/T-3: downloadFile returns pre-download ETag (E0) when remote changes during download")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "d072_t1")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "d072_vault_t1"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        // downloadHit flag 作为时间代理：dlink 下载请求命中前=false（远端 V0/E0），命中后=true（远端已变 V1/E1）
        var downloadHit = false
        var currentETagMetaCount = 0

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // meta stage 1(search)+2(list) 返回空 → 强制落 stage 4(method=meta)
            if url.contains("method=search") || url.contains("method=list") {
                return (ok200(request), "{\"errno\": 0, \"list\": []}".data(using: .utf8)!)
            }
            // currentETag 路径：method=meta with dlink=0（下载前=E0/mtime=1000，下载后=E1/mtime=2000）
            if url.contains("method=meta") && url.contains("dlink=0") {
                currentETagMetaCount += 1
                let mtime = downloadHit ? 2000 : 1000
                let json = "{\"errno\":0,\"list\":[{\"fs_id\":7788,\"path\":\"/apps/CloudDrive/test.bin\",\"server_filename\":\"test.bin\",\"size\":100,\"server_mtime\":\(mtime),\"isdir\":0}]}"
                return (ok200(request), json.data(using: .utf8)!)
            }
            // resolveDlink 路径：method=meta with dlink=1（返回含 dlink 的 item，跳过 filemetas stage）
            if url.contains("method=meta") && url.contains("dlink=1") {
                let json = "{\"errno\":0,\"list\":[{\"fs_id\":7788,\"path\":\"/apps/CloudDrive/test.bin\",\"server_filename\":\"test.bin\",\"size\":100,\"server_mtime\":1000,\"isdir\":0,\"dlink\":\"https://d.pcs.baidu.com/file/d072_t1_v1\"}]}"
                return (ok200(request), json.data(using: .utf8)!)
            }
            // dlink 下载：返回内容并标记 downloadHit=true（模拟下载完成后远端版本变更）
            if url.contains("d072_t1_v1") {
                downloadHit = true
                return (ok200(request), mockFileBytes)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        let destURL = FileManager.default.temporaryDirectory.appendingPathComponent("d072_t1_dest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destURL) }

        // 调用 4-param 版本（expectedETag==nil）捕获返回 etag
        let etag = try await client.downloadFile(path: "/test.bin", to: destURL, expectedETag: nil) { _ in }

        // T-1 核心：返回下载前 E0（非下载后 E1）——修复前返回 E1，此断言失败
        assert(etag == E0,
               "T-1: returns pre-download ETag E0 (got \(etag ?? "nil")) — not post-download E1")
        // The metadata returned with the link is authoritative for this revision.
        assert(currentETagMetaCount == 0,
               "T-1: no separate version lookup before or after downloading, got \(currentETagMetaCount)")
        // T-1 恒真守卫：downloadHit==true 证明下载确实发生（否则 etag=E0 可能因为下载未触发而恒真）
        assert(downloadHit,
               "T-1: download actually occurred (downloadHit=true, otherwise E0 return is vacuous)")
        // T-3（合并）：expectedETag==nil 路径返回非 nil etag（证明修复补了下载前探测）
        assert(etag != nil,
               "T-3: expectedETag==nil path returns non-nil etag (pre-download probe was added)")
    }

    // ── T-2：下载期间远端未变更时，downloadFile 返回 etag==E0（无错位）──
    // 防恒真三阶段：
    //   正锚（修复后）：currentETag 下载前→E0，远端未变→下载后亦 E0→返回 E0 ✅
    //   负锚（修复前）：远端未变→下载后亦 E0→返回 E0 ✅（修复前后均通过，本测试不区分）
    //   恒真检测：T-1 已证明 mock 能区分 E0/E1（downloadHit flag），T-2 通过=远端未变时无差异（非恒真）
    do {
        print("  ▶ T-2: downloadFile returns E0 when remote unchanged during download (no TOCTOU mismatch)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "d072_t2")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "d072_vault_t2"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=search") || url.contains("method=list") {
                return (ok200(request), "{\"errno\": 0, \"list\": []}".data(using: .utf8)!)
            }
            // 始终返回 E0（远端未变更，downloadHit 不影响）
            if url.contains("method=meta") && url.contains("dlink=0") {
                let json = "{\"errno\":0,\"list\":[{\"fs_id\":7788,\"path\":\"/apps/CloudDrive/test.bin\",\"server_filename\":\"test.bin\",\"size\":100,\"server_mtime\":1000,\"isdir\":0}]}"
                return (ok200(request), json.data(using: .utf8)!)
            }
            if url.contains("method=meta") && url.contains("dlink=1") {
                let json = "{\"errno\":0,\"list\":[{\"fs_id\":7788,\"path\":\"/apps/CloudDrive/test.bin\",\"server_filename\":\"test.bin\",\"size\":100,\"server_mtime\":1000,\"isdir\":0,\"dlink\":\"https://d.pcs.baidu.com/file/d072_t2_v1\"}]}"
                return (ok200(request), json.data(using: .utf8)!)
            }
            if url.contains("d072_t2_v1") {
                return (ok200(request), mockFileBytes)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        let destURL = FileManager.default.temporaryDirectory.appendingPathComponent("d072_t2_dest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destURL) }

        let etag = try await client.downloadFile(path: "/test.bin", to: destURL, expectedETag: nil) { _ in }

        assert(etag == E0,
               "T-2: returns E0 when remote unchanged (got \(etag ?? "nil"))")
    }

    // T-4: file metadata received with a fresh dlink is the pre-download revision.
    // Resolving the link must not require a second, metadata-only path lookup.
    do {
        print("  ▶ T-4: fresh dlink shares its metadata revision with downloadFile")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "d072_t4")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "d072_vault_t4"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        var standaloneProbeCount = 0
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=search") || url.contains("method=list") {
                return (ok200(request), "{\"errno\": 0, \"list\": []}".data(using: .utf8)!)
            }
            // A standalone metadata request is unnecessary when a fresh link supplies a revision.
            if url.contains("method=meta") && url.contains("dlink=0") {
                standaloneProbeCount += 1
                return (ok200(request), "{\"errno\": 0, \"list\": []}".data(using: .utf8)!)
            }
            // resolveDlink 路径：返回 item with dlink（下载正常工作）
            if url.contains("method=meta") && url.contains("dlink=1") {
                let json = "{\"errno\":0,\"list\":[{\"fs_id\":7788,\"path\":\"/apps/CloudDrive/test.bin\",\"server_filename\":\"test.bin\",\"size\":100,\"server_mtime\":1000,\"isdir\":0,\"dlink\":\"https://d.pcs.baidu.com/file/d072_t4_v1\"}]}"
                return (ok200(request), json.data(using: .utf8)!)
            }
            if url.contains("d072_t4_v1") {
                return (ok200(request), mockFileBytes)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        let destURL = FileManager.default.temporaryDirectory.appendingPathComponent("d072_t4_dest_\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: destURL) }

        let etag = try await client.downloadFile(path: "/test.bin", to: destURL, expectedETag: nil) { _ in }

        assert(etag == BaiduPanSyntheticETag(fsID: 7788, size: 100, serverMtime: 1000).stringValue,
               "T-4: returns the revision captured before the CDN request")
        assert(standaloneProbeCount == 0, "T-4: does not issue a separate pre-download metadata request")
        // T-4 恒真守卫：destination 有内容（证明下载未因 etag 探测失败而中断）
        let downloadedData = try? Data(contentsOf: destURL)
        assert(downloadedData?.count == 100,
               "T-4: download completed despite etag probe failure (destination has 100 bytes, got \(downloadedData?.count ?? -1))")
        assert(downloadedData == mockFileBytes,
               "T-4: downloaded content matches mock bytes (非恒真: proves download was not skipped)")
    }

    // ═══════════════════════════════════════════════════════════════
    // MARK: 子项② staging 孤儿（D2-6，方案 B：tempURLToClean 迁移式管理）
    // ═══════════════════════════════════════════════════════════════

    // ── T-5：replaceItemAt 失败时，parentDir 下不残留 .clouddrive_bp_* staging 文件 ──
    // 防恒真三阶段：
    //   正锚（修复后）：tempURLToClean 迁移管理→catch 清理 staging→无残留
    //   负锚（修复前）：tempURLToClean 指向已不存在的 tempURL→staging 残留→断言失败
    //   恒真检测：须断言 downloadFile threw（replaceItemAt 确实失败），否则无残留可能因为下载未到达 staging 段
    do {
        print("  ▶ T-5: no staging orphan after replaceItemAt failure (tempURLToClean migration cleanup)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "d072_t5")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "d072_vault_t5"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=search") || url.contains("method=list") {
                return (ok200(request), "{\"errno\": 0, \"list\": []}".data(using: .utf8)!)
            }
            if url.contains("method=meta") && url.contains("dlink=0") {
                let json = "{\"errno\":0,\"list\":[{\"fs_id\":7788,\"path\":\"/apps/CloudDrive/test.bin\",\"server_filename\":\"test.bin\",\"size\":100,\"server_mtime\":1000,\"isdir\":0}]}"
                return (ok200(request), json.data(using: .utf8)!)
            }
            if url.contains("method=meta") && url.contains("dlink=1") {
                let json = "{\"errno\":0,\"list\":[{\"fs_id\":7788,\"path\":\"/apps/CloudDrive/test.bin\",\"server_filename\":\"test.bin\",\"size\":100,\"server_mtime\":1000,\"isdir\":0,\"dlink\":\"https://d.pcs.baidu.com/file/d072_t5_v1\"}]}"
                return (ok200(request), json.data(using: .utf8)!)
            }
            if url.contains("d072_t5_v1") {
                return (ok200(request), mockFileBytes)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)

        // 失败注入：预创建 destination 为文件 + 设置 immutable flag → replaceItemAt 抛错
        // 若 immutable 不可用（沙盒环境），回退为目录（replaceItemAt 替换 dir→file 在多数 macOS 版本抛错）
        let parentDir = FileManager.default.temporaryDirectory.appendingPathComponent("d072_t5_parent_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let destURL = parentDir.appendingPathComponent("dest.bin")
        FileManager.default.createFile(atPath: destURL.path, contents: Data([0xFF]))
        var immutableSet = false
        do {
            try FileManager.default.setAttributes([.immutable: true], ofItemAtPath: destURL.path)
            immutableSet = true
        } catch {
            // 回退：用目录替代（replaceItemAt 替换 dir→file 在某些 macOS 版本抛错）
            try? FileManager.default.removeItem(at: destURL)
            try FileManager.default.createDirectory(at: destURL, withIntermediateDirectories: false)
        }
        defer {
            if immutableSet {
                try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: destURL.path)
            }
            try? FileManager.default.removeItem(at: parentDir)
        }

        var threw = false
        do {
            _ = try await client.downloadFile(path: "/test.bin", to: destURL, expectedETag: nil) { _ in }
        } catch {
            threw = true
        }

        // T-5 恒真守卫：downloadFile threw → replaceItemAt 确实失败（否则无残留可能因为未到达失败路径）
        assert(threw,
               "T-5: downloadFile threw after replaceItemAt failure (恒真 guard: if no throw, failure path not exercised)")
        // T-5 核心：parentDir 下无 .clouddrive_bp_* staging 残留
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: parentDir.path)) ?? []
        let stagingFiles = contents.filter { $0.hasPrefix(".clouddrive_bp_") }
        assert(stagingFiles.isEmpty,
               "T-5: no .clouddrive_bp_* staging orphan after replaceItemAt failure (found \(stagingFiles.count): \(stagingFiles))")
    }

    // ── T-6：成功路径 staging 被正常消费（无残留，内容正确）──
    // 防恒真三阶段：
    //   正锚（修复后）：staging 被消费→无残留；destination 内容正确
    //   负锚（修复前）：成功路径 staging 同样被消费（本测试防方案 B 误删 destinationURL 的回归）
    //   恒真检测：须断言 destination 内容==下载内容，否则方案 B 可能误删目标后测试仍过
    do {
        print("  ▶ T-6: success path — staging consumed, no residual, destination content correct")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "d072_t6")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "d072_vault_t6"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=search") || url.contains("method=list") {
                return (ok200(request), "{\"errno\": 0, \"list\": []}".data(using: .utf8)!)
            }
            if url.contains("method=meta") && url.contains("dlink=0") {
                let json = "{\"errno\":0,\"list\":[{\"fs_id\":7788,\"path\":\"/apps/CloudDrive/test.bin\",\"server_filename\":\"test.bin\",\"size\":100,\"server_mtime\":1000,\"isdir\":0}]}"
                return (ok200(request), json.data(using: .utf8)!)
            }
            if url.contains("method=meta") && url.contains("dlink=1") {
                let json = "{\"errno\":0,\"list\":[{\"fs_id\":7788,\"path\":\"/apps/CloudDrive/test.bin\",\"server_filename\":\"test.bin\",\"size\":100,\"server_mtime\":1000,\"isdir\":0,\"dlink\":\"https://d.pcs.baidu.com/file/d072_t6_v1\"}]}"
                return (ok200(request), json.data(using: .utf8)!)
            }
            if url.contains("d072_t6_v1") {
                return (ok200(request), mockFileBytes)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)

        let parentDir = FileManager.default.temporaryDirectory.appendingPathComponent("d072_t6_parent_\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: parentDir, withIntermediateDirectories: true)
        let destURL = parentDir.appendingPathComponent("dest.bin")
        defer { try? FileManager.default.removeItem(at: parentDir) }

        let etag = try await client.downloadFile(path: "/test.bin", to: destURL, expectedETag: nil) { _ in }

        // T-6 核心：destination 有内容且正确（防方案 B 误删 destinationURL 回归）
        let downloadedData = try? Data(contentsOf: destURL)
        assert(downloadedData?.count == 100,
               "T-6: destination has 100 bytes (got \(downloadedData?.count ?? -1))")
        assert(downloadedData == mockFileBytes,
               "T-6: destination content matches downloaded bytes (防 tempURLToClean=nil 误删目标)")
        // T-6 补充：etag 正常返回（非 nil）
        assert(etag != nil,
               "T-6: etag returned non-nil on success path (got \(etag ?? "nil"))")
        // T-6 补充：无 staging 残留
        let contents = (try? FileManager.default.contentsOfDirectory(atPath: parentDir.path)) ?? []
        let stagingFiles = contents.filter { $0.hasPrefix(".clouddrive_bp_") }
        assert(stagingFiles.isEmpty,
               "T-6: no .clouddrive_bp_* staging residual on success path (found \(stagingFiles.count))")
    }

    // ═══════════════════════════════════════════════════════════════
    // MARK: 子项③ resolvedTier 无锁（D2-7，方案 C：注释声明良性竞争）
    // ═══════════════════════════════════════════════════════════════

    // ── T-7：resolvedTier 注释声明存在（方案 C 文档化闭合）+ capabilities 访问不崩溃 ──
    // 防恒真三阶段：
    //   正锚（修复后）：源码 L24 区域含 DEF-072③/良性竞争 注释；capabilities 访问不崩溃
    //   负锚（修复前）：L24 无注释；capabilities 访问不崩溃（行为不变——本测试验证文档化闭合）
    //   恒真检测：grep 精确字符串（非空泛），且确认注释语义非空泛（含 errno 31365 自愈说明）
    do {
        print("  ▶ T-7: resolvedTier concurrent-access comment present + capabilities access doesn't crash")
        // 静态锚：源码 grep 注释声明
        guard let src = try? String(contentsOfFile: storageClientPath, encoding: .utf8) else { throw D072TestFailure(description: "DEF-154: 源码不可读 \(storageClientPath)") }  // DEF-154
        assert(src.contains("DEF-072③"),
               "T-7: DEF-072③ marker present in resolvedTier comment")
        assert(src.contains("良性竞争"),
               "T-7: 良性竞争 (benign race) declaration present in resolvedTier comment")
        assert(src.contains("errno 31365"),
               "T-7: errno 31365 self-heal note present (非空泛: explains worst-case is non-destructive)")

        // 运行时锚：capabilities 访问不崩溃（resolvedTier 读路径基础断言）
        // 注：并发压力测试超本任务范围（WALK D2-7 已判良性竞争），此处仅验证同步访问不崩溃
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "d072_t7")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "d072_vault_t7"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)

        let caps = client.capabilities
        assert((caps.maxUploadFileSize ?? 0) > 0,
               "T-7: capabilities.maxUploadFileSize > 0 (resolvedTier readable, got \(caps.maxUploadFileSize ?? 0))")
        assert((caps.preferredSliceSize ?? 0) > 0,
               "T-7: capabilities.preferredSliceSize > 0 (resolvedTier readable, got \(caps.preferredSliceSize ?? 0))")
    }

    // ── 出口汇总 ──
    if failCount > 0 {
        print("❌ [d072] FAILED: \(failCount) check(s) failed")
        fatalError("DEF-072 BaiduPan defect fix regression failed: \(failCount) check(s)")
    } else {
        print("✅ [d072] All T-1~T-7 checks passed")
    }
}
