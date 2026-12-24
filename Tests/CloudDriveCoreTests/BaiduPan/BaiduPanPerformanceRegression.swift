//
//  BaiduPanPerformanceRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-G.4.1「性能测试：千文件枚举 / 大文件分片」回归测试套件（纯 Tests 基建，零生产改动）
//
//  定型依据：REQ001-G.4.1 分析 §6 R-1~R-6 + §7 T-x 蓝图 + §8 实施步骤；
//  AD-102 六裁：
//  ① R-1 首字节语义=全链墙钟 ≤3.0s 如实断言，超标即 FAIL 并触发 AD-98 R-d 升级路径登记，
//    禁放宽阈值/禁改生产/禁测单段（诚实未达标优于假声明，AD-31 口径）；
//  ② R-2 枚举计时=双轨：逻辑断言（数据页==1+limit=1000+count==1000）承担真值 +
//    墙钟宽松断言满足字面（learnings #106 恒真断言禁入防护）；
//    测量层级裁决=StorageClient/APIClient 密文 list 层（NFR-3「不含解密」逐字口径——
//    生产 CryptomatorFormat.listDirectory 内嵌文件名解密，不入本计时窗）；
//  ③ R-3 夹具=MockBaiduPanURLProtocol 千条响应生成（mock 零延迟失真=规格定义非缺陷，
//    requirements/REQ-001-baidupan-vfs.md L49 mock 口径明文豁免真实延迟）；
//  ④ R-4 flaky 防护=裕度≥10×预期（mock 下实测预期 ms 级 vs 上限秒级）+3 次取中位数；
//  ⑤ R-5 套件归属=本独立套件 + main.swift 双注册只加行；
//  ⑥ R-6 G-H.5 翻转证据形态=字面阈值常量内嵌断言 + test.log 归档实测行。
//
//  §4.2 计时起点偏移声明（诚实声明，gatekeeper 审验依据）：
//  任务卡/NFR-3 写「从 FetchContents 调用起计时」，但 NSFileProviderReplicatedExtension
//  不可在测试 runner 实例化；经 AD-98 R-a=①「FP→facade→format→cacheFile 四层静态闭合」论证，
//  可执行计时起点=CryptomatorFormat.downloadFile 调用（FetchContents 语义等价终点），
//  终点=明文落盘可读（首字节可读）。偏移量≈FP 层 IPC 微秒级，不计入本套件测量。
//
//  T-11 真解密锁定：10MB 密文种子=真 cryptor.encryptContent 产物（经
//  CryptomatorFormat.uploadFile 生产加密路径生成，未手搓伪密文）；下载侧解密调用=
//  CryptomatorFormat.downloadFile 内部 CryptoLib cryptor.decryptContent 真身
//  （Sources/CloudDriveVaultFormat/CryptomatorFormat.swift L540 一次性整文件解密现状），
//  本套件未 stub/替换任何解密路径。
//
//  D-1 偏差预告（详见 impl-notes §6）：分析 §7 T-2 字面「list 请求计数==1」与生产分页判终
//  条件（BaiduPanAPIClient.swift L421 `if page.count < pageSize { break }`）冲突——
//  首页满载 1000 条时生产循环必然追加 start=1000 的判终请求（空页 break）。
//  故 T-2 落码形态=数据页==1 + 判终页==1 + 总 list 请求==2 + 零 meta/filemetas/listall，
//  保真抗 N+1 语义不变（回退单页→逐文件 meta 时立即红）。
//

import Foundation
import CloudDriveContracts
import CloudDriveCrypto
import CloudDriveVaultFormat
import CloudDriveStorage
import CloudDrivePersistence
import CryptomatorCryptoLib

private struct G41PerfFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：BaiduPanRegression.swift L78 同名助手为 private 文件私有、跨文件不可见
//（先例：BaiduPanListPaginationRegression.swift L31-37 / BaiduVaultFormatRWRegression.swift L33-39）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - G.4.1 字面阈值常量（T-1 静态锚点：禁止动态放宽，AD-31/R-6 字面证据形态）

/// NFR-3 字面阈值（requirements/REQ-001-baidupan-vfs.md L49 逐字）：
/// 千文件目录首次枚举全量返回 ≤ 10.0 秒；10MB 文件打开首解密明文字节 ≤ 3.0 秒。
private enum G41Threshold {
    static let enumerationSecondsLimit: Double = 10.0
    static let firstByteSecondsLimit: Double = 3.0
    static let measurementRuns = 3   // AD-102④ 中位数测量（3 次取中位）
}

// MARK: - 捕获箱（T-2 逻辑断言 / T-5 分段归因的证据载体）

private final class G41CaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    /// list 请求的 start 参数序列（枚举计时用）
    private(set) var listStarts: [Int] = []
    /// list 请求的完整 URL（limit=1000 参数核对用）
    private(set) var listURLs: [String] = []
    /// 非 list 请求 URL（meta/filemetas/listall/search 等，反 N+1 零计数断言用）
    private(set) var nonListURLs: [String] = []
    /// method=search 命中时间戳（T-5 meta 段归因：第 1 次=resolveDlink，第 2 次=currentETag）
    private(set) var searchHits: [Date] = []
    /// dlink 下载命中时间戳（T-5 下载段归因）
    private(set) var downloadHits: [Date] = []

    func recordList(start: Int, url: String) {
        lock.lock(); listStarts.append(start); listURLs.append(url); lock.unlock()
    }
    func recordNonList(url: String) {
        lock.lock(); nonListURLs.append(url); lock.unlock()
    }
    func recordSearch() {
        lock.lock(); searchHits.append(Date()); lock.unlock()
    }
    func recordDownload() {
        lock.lock(); downloadHits.append(Date()); lock.unlock()
    }
}

// MARK: - REQ001-G.4.1 BaiduPan Performance Regression Suite

public func runBaiduPanPerformanceRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("⏱ Running BaiduPan Performance Regressions (REQ001-G.4.1, AD-102)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件测试隔离（对齐既有 BaiduPan 套件惯例）
    BaiduPanTokenStore.clearInMemoryTokens()

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [BaiduPan-Perf] PASSED: \(name)")
        } else {
            print("  ❌ [BaiduPan-Perf] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    // ── 夹具小工具（learnings #60 夹具三铁律：tmpRoot UUID + defer 清理 + g41_ 键空间前缀）──

    func newTempDB(prefix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString).db")
    }
    func cleanupDB(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: url.appendingPathExtension("shm"))
    }
    func newTempDir(prefix: String) -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString)")
        try? FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }
    func ok200(_ request: URLRequest) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    }
    func startParam(of url: String) -> Int {
        guard let comp = URLComponents(string: url),
              let v = comp.queryItems?.first(where: { $0.name == "start" })?.value else { return 0 }
        return Int(v) ?? 0
    }
    func median(of values: [Double]) -> Double {
        values.sorted()[values.count / 2]
    }

    func makeBaiduClient(vaultID: String, session: URLSession, store: BaiduPanTokenStore) -> BaiduPanStorageClient {
        let config = BaiduPanStorageConfig(
            appID: "app_g41",
            appKey: "key_g41",
            clientSecret: "secret_g41",
            appFolderName: "CloudDrive"
        )
        return BaiduPanStorageClient(config: config, vaultID: vaultID, session: session, tokenStore: store)
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // 枚举块 T-2/T-3/T-4（R-2 双轨：逻辑断言承担真值 + 墙钟宽松断言满足字面）
    // 测量层级=StorageClient 密文 list 层（不含解密，NFR-3 逐字口径）；
    // mock 零延迟失真=规格定义（requirements L49），失真有防护=逻辑断言。
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-2/T-3/T-4: 千文件枚举——单页 1000 一次性返回，逻辑断言+墙钟<10.0s（中位数3次）")

        // 计时窗外预生成 1000 项 list 响应（R-3：生成成本不污染计时窗口；
        // errno=0+list 字段完整防误触 BaiduPanAPIClient L417 fail-closed）
        let pageItems = (1...1000).map { i -> String in
            let name = String(format: "g41f_%04d", i)
            return "{\"fs_id\":\(i),\"path\":\"/apps/CloudDrive/g41_enum/\(name)\",\"server_filename\":\"\(name)\",\"size\":\(i),\"isdir\":0,\"server_mtime\":1700000000}"
        }.joined(separator: ",")
        let page1000Data = "{\"errno\":0,\"list\":[\(pageItems)]}".data(using: .utf8)!
        let emptyPageData = "{\"errno\":0,\"list\":[]}".data(using: .utf8)!

        let enumBox = G41CaptureBox()
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            guard url.contains("method=list") else {
                enumBox.recordNonList(url: url)
                throw G41PerfFailure(description: "T-2 unexpected non-list request: \(url)")
            }
            let start = startParam(of: url)
            enumBox.recordList(start: start, url: url)
            // 单页语义：start=0 一次性返回 1000 条；start=1000 判终空页（生产 L421 break 条件）
            return (ok200(request), start == 0 ? page1000Data : emptyPageData)
        }

        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "g41_enum_db")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "g41_enum_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_g41", clientID: "k", accessToken: "tok_g41", refreshToken: "ref_g41", expiresIn: 3600)
        let client = makeBaiduClient(vaultID: vaultID, session: mockSession, store: store)

        // 3 次测量取中位数（AD-102④）；每次独立打点，重复执行结果一致性入 T-4
        var runElapsed: [Double] = []
        var runCounts: [Int] = []
        for run in 1...G41Threshold.measurementRuns {
            let t0 = Date()
            let items = try await client.listDirectory(path: "/g41_enum")
            let elapsed = Date().timeIntervalSince(t0)
            runElapsed.append(elapsed)
            runCounts.append(items.count)
            print("  ⏱ [BaiduPan-Perf] T-3 enum run\(run): \(String(format: "%.1f", elapsed * 1000))ms (count=\(items.count))")
        }
        let medianElapsed = median(of: runElapsed)
        print("  ⏱ [BaiduPan-Perf] T-3 enum median: \(String(format: "%.1f", medianElapsed * 1000))ms vs threshold \(Int(G41Threshold.enumerationSecondsLimit * 1000))ms (literal 10.0s)")

        // T-2 逻辑断言（承担真值，可失败：回退单页→N+1 时立即红）
        let dataPages = enumBox.listStarts.filter { $0 == 0 }.count
        let terminatorPages = enumBox.listStarts.filter { $0 == 1000 }.count
        assert(dataPages == G41Threshold.measurementRuns,
               "T-2a: 数据页计数==3（每轮 start=0 单页 1000 一次性返回，实际 \(dataPages)）")
        assert(terminatorPages == G41Threshold.measurementRuns,
               "T-2b: 判终页计数==3（满载后生产 L421 追加 start=1000 空页 break，D-1 偏差登记，实际 \(terminatorPages)）")
        assert(enumBox.listStarts.count == 2 * G41Threshold.measurementRuns && enumBox.nonListURLs.isEmpty,
               "T-2c: 总 list 请求==6 且零 meta/filemetas/listall/search 非 list 请求（实际 list=\(enumBox.listStarts.count) nonList=\(enumBox.nonListURLs.count)）")
        assert(enumBox.listURLs.allSatisfy { $0.contains("method=list") && $0.contains("limit=1000") },
               "T-2d: 全部 list 请求 query 含 method=list + limit=1000（单页 1000 参数命中）")

        // T-3 墙钟宽松断言（字面阈值常量，禁止动态放宽；实测值落日志=AD-31 时间戳证据行）
        assert(medianElapsed < G41Threshold.enumerationSecondsLimit,
               "T-3: 千文件枚举中位数墙钟 \(String(format: "%.3f", medianElapsed))s < 10.0s（NFR-3 字面，mock 零延迟裕度≥10×）")

        // T-4 完整性断言（防 mock 生成缺陷/分页截断假绿；重复执行一致性=T-9 动态面）
        assert(runCounts == [1000, 1000, 1000],
               "T-4: 三次重复执行返回数组 count 全==1000（实际 \(runCounts)）")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // 首字节块 T-5/T-6（R-1 A：全链墙钟如实断言，禁放宽/禁改生产/禁测单段）
    // 链=mock search(resolveDlink)→GET dlink→format.downloadFile 全量解密→原子发布→明文可读
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-5/T-6: 10MB 首字节——mock 下载+真 AES-GCM 解密全链墙钟<3.0s（中位数3次）+字节正确性")

        // 公共夹具：masterkey（VFSEncryption 生产口径先例：BaiduVaultFormatRWRegression L194）
        let masterKey = try VFSEncryption().generateMasterKey().key

        // ── 10MB 密文种子（计时窗外，真 cryptor.encryptContent 产物，T-11 口径）──
        let seedDir = newTempDir(prefix: "g41_seed")
        defer { try? FileManager.default.removeItem(at: seedDir) }
        // 种子前缀确定性构造恰 64B（"G41-PERF-SEED-PREFIX"=20B + 序号 20..<64=44B），供 T-6b 字节比对
        let seedPrefix = Data("G41-PERF-SEED-PREFIX".utf8) + Data((20..<64).map { UInt8($0) })
        let tenMB = 10 * 1024 * 1024
        var plain = seedPrefix
        plain.reserveCapacity(tenMB)
        while plain.count < tenMB { plain.append(UInt8((plain.count &* 31 &+ 7) & 0xFF)) }
        let plainFile = FileManager.default.temporaryDirectory.appendingPathComponent("g41_seed_plain_\(UUID().uuidString).bin")
        try plain.write(to: plainFile)
        defer { try? FileManager.default.removeItem(at: plainFile) }

        // 种子生成走生产加密路径（LocalStorageClient 本地树上传=cryptor.encryptContent 真身产物）
        let seedFormat = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: seedDir.path)
        let (seedLocalPath, _, _, _) = try seedFormat.getFileRemotePath(name: "g41_seed.bin", parentDirId: Data())
        _ = try await seedFormat.uploadFile(localURL: plainFile, name: "g41_seed.bin", parentDirId: Data(), mode: .forceOverwrite)
        let cipherData = try Data(contentsOf: URL(fileURLWithPath: seedLocalPath))

        // T-6a：种子密文尺寸==密文尺寸公式（真 encryptContent 产物尺寸锁定，防手搓伪密文）
        let expectedCipherSize = CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: Int64(tenMB))
        assert(Int64(cipherData.count) == expectedCipherSize,
               "T-6a: 10MB 种子密文 \(cipherData.count)B == calculateCiphertextSize(10MB)=\(expectedCipherSize)（真 encryptContent 产物）")

        // 下载侧远端路径：同一 masterkey+name+parentDirId → 加密路径确定性一致（仅 basePath 前缀不同）
        let outDir = newTempDir(prefix: "g41_out")
        defer { try? FileManager.default.removeItem(at: outDir) }

        // mock 下载端响应（search 直接带 dlink=最短生产链：resolveDlink→GET→currentETag 两跳 search）
        func makeSearchJSON(resolvedRemote: String, targetName: String, cipherSize: Int) -> Data {
            let dlink = "https://d.pcs.baidu.com/g41dl?path=\(resolvedRemote.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? resolvedRemote)"
            return ("{\"errno\":0,\"list\":[{\"fs_id\":100001,\"path\":\"\(resolvedRemote)\",\"server_filename\":\"\(targetName)\",\"size\":\(cipherSize),\"isdir\":0,\"server_mtime\":1700000000,\"dlink\":\"\(dlink)\"}]}").data(using: .utf8)!
        }

        // 3 次测量取中位数（AD-102④）；每轮全新 session+store=dlink 冷链（8h 缓存首轮必 miss）
        var runElapsed: [Double] = []
        var runSegments: [String] = []
        var runPrefixOK: [Bool] = []
        var runChain: [(search: Int, download: Int, other: Int)] = []

        for run in 1...G41Threshold.measurementRuns {
            BaiduPanTokenStore.clearInMemoryTokens()
            let mockSession = makeMockSession()
            let tempDB = newTempDB(prefix: "g41_dl_db")
            defer { cleanupDB(tempDB) }
            let store = BaiduPanTokenStore(dbURL: tempDB)
            let vaultID = "g41_dl_vault_r\(run)"
            try store.saveAuthorized(vaultID: vaultID, appID: "app_g41", clientID: "k", accessToken: "tok_g41", refreshToken: "ref_g41", expiresIn: 3600)
            let client = makeBaiduClient(vaultID: vaultID, session: mockSession, store: store)
            let format = CryptomatorFormat(masterkey: masterKey, storageClient: client, basePath: "/vault")
            let (baiduRemotePath, _, encName, _) = try format.getFileRemotePath(name: "g41_seed.bin", parentDirId: Data())
            let resolvedRemote = "/apps/CloudDrive" + baiduRemotePath   // fence.prefix=/apps/CloudDrive + resolve 幂等拼接
            let searchJSON = makeSearchJSON(resolvedRemote: resolvedRemote, targetName: encName, cipherSize: cipherData.count)

            let box = G41CaptureBox()
            MockBaiduPanURLProtocol.requestHandler = { request in
                let url = request.url?.absoluteString ?? ""
                if url.contains("d.pcs.baidu.com") {
                    box.recordDownload()
                    return (ok200(request), cipherData)
                }
                if url.contains("method=search") {
                    box.recordSearch()
                    return (ok200(request), searchJSON)
                }
                // 链形偏差哨兵：search 命中后 filemetas/legacy meta/list 均不应出现
                box.recordNonList(url: url)
                return (ok200(request), "{\"errno\":0,\"list\":[]}".data(using: .utf8)!)
            }

            // §4.2 声明：计时起点=CryptomatorFormat.downloadFile（FetchContents 语义等价终点），
            // 终点=明文落盘可读（首字节可读）；偏移≈FP 层 IPC 微秒级不计入。
            let outFile = outDir.appendingPathComponent("g41_out_run\(run).bin")
            let t0 = Date()
            _ = try await format.downloadFile(remotePath: baiduRemotePath, to: outFile)
            let t1 = Date()
            let elapsed = t1.timeIntervalSince(t0)
            runElapsed.append(elapsed)

            // 分段归因（R-1 A：meta 段/dlink+下载段/解密+发布+尾段ETag 各打点）
            let metaSeg = (box.searchHits.first ?? t0).timeIntervalSince(t0)
            let dlSeg = (box.downloadHits.first ?? t1).timeIntervalSince(box.searchHits.first ?? t0)
            let tailSeg = t1.timeIntervalSince(box.downloadHits.first ?? t1)
            runSegments.append("run\(run): total=\(String(format: "%.1f", elapsed * 1000))ms meta=\(String(format: "%.1f", metaSeg * 1000))ms download=\(String(format: "%.1f", dlSeg * 1000))ms decrypt+publish+tailMeta=\(String(format: "%.1f", tailSeg * 1000))ms")
            print("  ⏱ [BaiduPan-Perf] T-5 \(runSegments.last!)")

            // T-6b 逐轮字节正确性（防「快但错」假绿）
            let outData = try Data(contentsOf: outFile)
            runPrefixOK.append(outData.prefix(64) == seedPrefix)
            runChain.append((box.searchHits.count, box.downloadHits.count, box.nonListURLs.count))
        }
        let medianElapsed = median(of: runElapsed)
        print("  ⏱ [BaiduPan-Perf] T-5 first-byte median: \(String(format: "%.1f", medianElapsed * 1000))ms vs threshold \(Int(G41Threshold.firstByteSecondsLimit * 1000))ms (literal 3.0s)")

        // T-5 链形逻辑断言（承担真值：每轮恰 1 search+1 download+0 旁路）
        // 链形演进（对齐 e42c07a「Reduce redundant Baidu requests」）：原链形为 2 search
        // （resolveDlink 一次 + 下载前 currentETag 预探一次）；现 resolveDlinkWithItem 单次
        // meta(withDlink:true) 同时带回 dlink 与修订（synthesizedETag），预探 currentETag 已删除，
        // 故 search 由 2 降为 1。旁路计数仍须为 0（filemetas/legacy meta/list 零出现=反 N+1 核心）。
        assert(runChain.allSatisfy { $0.search == 1 && $0.download == 1 && $0.other == 0 },
               "T-5a: 三轮链形全==1 search+1 download+0 旁路（实际 \(runChain)）")

        // T-5 全链墙钟如实断言（R-1 A：字面阈值常量禁止放宽；超标即如实 FAIL 触发 AD-98 R-d 升级登记）
        assert(medianElapsed < G41Threshold.firstByteSecondsLimit,
               "T-5: 10MB 全链中位数墙钟 \(String(format: "%.3f", medianElapsed))s < 3.0s（NFR-3 字面，mock 下载+真解密全链，超标即 FAIL 升级）")

        // T-6b 字节正确性（三轮全中：解密输出明文前 64 字节==夹具预植入种子前缀）
        assert(runPrefixOK.allSatisfy { $0 },
               "T-6b: 三轮解密输出前 64B 全==种子前缀（实际 \(runPrefixOK)）")
    }

    print("  [BaiduPan-Perf] suite done (T-2/T-3/T-4 枚举双轨 + T-5/T-6 首字节全链)")
}
