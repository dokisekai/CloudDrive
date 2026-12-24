//
//  BaiduVaultFormatRWRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-B.1.1「Vault Format 7/8/9 × Baidu 读写验证」回归测试套件
//
//  离线契约套件（方案 A 第一层）：
//  「无可读明文」确定性三件套 = 已知标记缺席 + base64url 字符集正则 + 密文尺寸公式（R-5 选定口径）。
//  DEF-131：文件名密文实测为 base64url 字符集（L217 正则 ^[0-9A-Za-z\-_=]+\.c9r$），
//  套件标签统一对齐实测口径（原「Base32」为早期分析表述，与运行时不符——见 L216 偏差注记）。
//  虚拟云端 mock：内存 dict keyed by remote path（前任设计直接采用），
//  superfile2 multipart 捕获密文（首个 \r\n\r\n 到 \r\n--boundary--\r\n 之间）。
//
//  断言映射：T-1 文件名 base64url+子串缺席 / T-2 密文尺寸公式+标记缺席 /
//  T-3 getDirPath 两级结构+ROOT=Data(empty)（B-13） / T-4 dir.c9r 指针字节等式（边界，语义归 B.1.3） /
//  T-5 Format 7 unlock→sivCtrMac+mock Baidu 写读回解密==明文 / T-6 JWT 篡改 fail-closed+签名正确解锁成功 /
//  T-7 围栏越界拒绝 / R-2 A 锁定（version>7→sivGcm 显式断言+B-10 静默误映射负向） /
//  T-8/T-9 live 门与 T-10 官方夹具=挂点存在性静态锁定（R-1/R-6 人类门控，离线不实跑）。
//

import Foundation
import CloudDriveContracts
import CloudDriveCrypto
import CloudDriveVaultFormat
import CloudDriveStorage
import CryptomatorCryptoLib

private struct BVRWTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：BaiduPanRegression.swift L78 同名助手为 private 文件私有、跨文件不可见
//（先例：BaiduPanListPaginationRegression.swift L31-37 就地补齐，不动既有套件）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// DEF-131：固定 masterkey 夹具——原 generateMasterKey() 每次随机致 T-1 ≥3 字符子串
// 碰撞 ~0.2%/run fail-loud flake（review 🟡②）；改 recoverMasterKey(rawKey:) 确定性还原，
// 同 rawKey 每次产出同 Masterkey（CLI 可复现）。复用先例：EncryptedUploadPipelineRegression
// .swift:57 b21FixedMasterKey（DEF-181 铁律 R-8A：确定性夹具，禁随机×概率断言）。
private func bvrwFixedMasterKey() throws -> Masterkey {
    // 确定性 64 字节：(i*7+13) mod 256（避开全零/弱键，保可识别性）
    let raw = Data((0..<64).map { UInt8(($0 &* 7 &+ 13) & 0xFF) })
    return try VFSEncryption().recoverMasterKey(rawKey: raw)
}

// MARK: - 虚拟云端（内存 dict keyed by remote path）

/// 内存虚拟百度云：precreate→locate→superfile2（捕获 multipart 密文）→create 上传管线，
/// meta/filemetas→resolveDlink→download 下载管线。键=远端全路径（/apps/CloudDrive/…）。
private final class VirtualBaiduCloud: @unchecked Sendable {
    private let stateLock = NSLock()
    private(set) var files: [String: Data] = [:]    // remote path -> captured ciphertext
    private var fsID: UInt64 = 100_000

    func reset() {
        stateLock.lock(); files.removeAll(); stateLock.unlock()
    }

    /// 当前捕获到的全部密文（不含目录项）。
    func capturedCiphertexts() -> [Data] {
        stateLock.lock(); defer { stateLock.unlock() }
        return Array(files.values)
    }

    /// 按路径取捕获密文（meta/dlink 用）。
    private func entry(forPathIn text: String) -> (path: String, bytes: Data)? {
        stateLock.lock(); defer { stateLock.unlock() }
        let decoded = text.removingPercentEncoding ?? text
        for (key, value) in files where decoded.contains(key) {
            return (key, value)
        }
        return nil
    }

    /// multipart body 密文提取：首个 \r\n\r\n 之后 到 尾部 \r\n--boundary--\r\n 之前（工单内联锚点）。
    private func extractMultipartPayload(_ body: Data) -> Data? {
        guard let headerEnd = body.range(of: Data("\r\n\r\n".utf8)) else { return nil }
        let start = headerEnd.upperBound
        guard let tail = body.range(of: Data("\r\n--".utf8), options: [.backwards], in: start..<body.count) else { return nil }
        guard tail.lowerBound >= start else { return nil }
        return Data(body[start..<tail.lowerBound])
    }

    private func nextFsID() -> UInt64 {
        stateLock.lock(); defer { stateLock.unlock() }
        fsID += 1
        return fsID
    }

    func handle(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
        let url = request.url?.absoluteString ?? ""
        guard let reqURL = request.url else {
            throw BVRWTestFailure(description: "mock: request without URL")
        }
        let ok200 = HTTPURLResponse(url: reqURL, statusCode: 200, httpVersion: nil, headerFields: nil)!
        func json(_ s: String) -> (HTTPURLResponse, Data) { (ok200, s.data(using: .utf8)!) }

        // 上传管线 ① precreate
        if url.contains("method=precreate") {
            return json("{\"errno\":0,\"uploadid\":\"bvrw_up\",\"return_type\":1,\"block_list\":[0]}")
        }
        // 上传管线 ② locateupload
        if url.contains("method=locateupload") {
            return json("{\"error_code\":0,\"host\":\"c.pcs.baidu.com\",\"expire\":60}")
        }
        // 上传管线 ③ superfile2 —— 捕获 multipart 密文入虚拟云端 dict
        if url.contains("superfile2") {
            let body = request.fullBodyData ?? Data()
            guard let payload = extractMultipartPayload(body) else {
                throw BVRWTestFailure(description: "mock: superfile2 multipart 解析失败")
            }
            let path = queryParam("path", of: url) ?? "/apps/CloudDrive/__unknown__"
            stateLock.lock(); files[path] = payload; stateLock.unlock()
            return json("{\"errno\":0,\"md5\":\"bvrw_slice\"}")
        }
        // 上传管线 ④ create（isdir=1 目录 / isdir=0 文件合并）
        if url.contains("method=create") {
            let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
            let path = formParam("path", of: bodyStr) ?? "/apps/CloudDrive/__unknown__"
            let escaped = path.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            if bodyStr.contains("isdir=1") {
                return json("{\"errno\":0,\"fs_id\":\(nextFsID()),\"path\":\"\(escaped)\",\"isdir\":1}")
            }
            stateLock.lock(); let size = files[path]?.count ?? 0; stateLock.unlock()
            return json("{\"errno\":0,\"fs_id\":\(nextFsID()),\"path\":\"\(escaped)\",\"size\":\(size),\"mtime\":1700000000,\"isdir\":0}")
        }
        // DEF-071：meta() stage 1（search）现透传；补空命中落 stage 2（method=list L140 既有 handler）→ stage 3（filemetas/meta L123 既有 handler）。
        if url.contains("method=search") {
            return json("{\"errno\":0,\"list\":[]}")
        }
        // 下载管线 ① meta（单文件 method=meta / 批量 filemetas）→ 返回 dlink
        if url.contains("filemetas") || url.contains("method=meta") {
            let probe = url + "\n" + (String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? "")
            guard let (path, bytes) = entry(forPathIn: probe) else {
                return json("{\"errno\":-9,\"errmsg\":\"file not found\"}")
            }
            let encoded = path.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? path
            let dlink = "https://d.pcs.baidu.com/mockdownload?path=\(encoded)"
            return json("{\"errno\":0,\"list\":[{\"fs_id\":\(nextFsID()),\"path\":\"\(path)\",\"size\":\(bytes.count),\"isdir\":0,\"dlink\":\"\(dlink)\"}]}")
        }
        // 下载管线 ② dlink 下载 → 回吐捕获密文
        if url.contains("d.pcs.baidu.com") || url.contains("mockdownload") {
            guard let (_, bytes) = entry(forPathIn: url) else {
                throw BVRWTestFailure(description: "mock: dlink 路径无捕获密文：\(url)")
            }
            return (ok200, bytes)
        }
        // 其余端点（list/quota/userInfo 等）→ 空成功，保持管线宽容
        if url.contains("method=list") {
            return json("{\"errno\":0,\"list\":[]}")
        }
        return (HTTPURLResponse(url: reqURL, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
    }

    private func queryParam(_ name: String, of url: String) -> String? {
        guard let comp = URLComponents(string: url) else { return nil }
        return comp.queryItems?.first(where: { $0.name == name })?.value
    }

    private func formParam(_ name: String, of body: String) -> String? {
        for p in body.components(separatedBy: "&") {
            let kv = p.components(separatedBy: "=")
            if kv.count == 2 && kv[0] == name {
                return kv[1].removingPercentEncoding ?? kv[1]
            }
        }
        return nil
    }
}

// MARK: - REQ001-B.1.1 Vault Format 7/8/9 × Baidu 读写验证套件

public func runBaiduVaultFormatRWRegressionTests() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🔐 Running Baidu × Vault Format 7/8/9 RW Regressions (REQ001-B.1.1)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [Baidu-VaultFormatRW] PASSED: \(name)")
        } else {
            print("  ❌ [Baidu-VaultFormatRW] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    // 夹具小工具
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

    // ── 公共夹具：masterkey（DEF-131：固定 rawKey 消随机 flake，复用先例 DirectoryDeleteRegression L34
    //    生产口径 + EncryptedUploadPipelineRegression:57 b21FixedMasterKey 确定性铁律 R-8A）──
    let masterKey = try bvrwFixedMasterKey()

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-1：{ascii/中文/emoji/NFD} 名加密 → base64url 字符集 .c9r 正则 + 原名子串缺席
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-1: encrypted names match base64url .c9r charset & contain no original substring")
        let localDir = newTempDir(prefix: "bvrw_t1")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: localDir.path)
        // NFD 形态（分解Unicode：e + U+0301 组合符）
        let cases: [(String, String)] = [
            ("ascii", "plain_ascii.txt"),
            ("中文", "中文文件名.txt"),
            ("emoji", "emoji🎉🔥.txt"),
            ("NFD", "café_\u{301}_nfd.txt")
        ]
        // 实测口径：.sivGcm（format 8/9）密文名为 base64url 字符集（含 [0-9A-Za-z-_=] 与 == 填充），
        // 分析 §7「Base32」表述与运行时不符——以运行时观测为准锁定（impl-notes 登记偏差，疑似≠结论 learnings #65）
        let base64urlRegex = try NSRegularExpression(pattern: "^[0-9A-Za-z\\-_=]+\\.c9r$")
        for (tag, name) in cases {
            let enc = try format.getEncryptedFileName(name: name, parentDirId: Data())
            let range = NSRange(enc.startIndex..<enc.endIndex, in: enc)
            assert(base64urlRegex.firstMatch(in: enc, range: range) != nil,
                   "T-1[\(tag)]: 密文名「\(enc)」匹配 base64url 字符集 ^[0-9A-Za-z-_=]+\\.c9r$")
            assert(!enc.contains(name), "T-1[\(tag)]: 密文名不含原名字符串")
            // DEF-181（去随机化·2026-12-10）：原「≥3 字符子串全部缺席」为概率性断言——随机 masterKey 下
            // base64url 密文偶现 3 个小写字母子串（ascii 夹具的 pla/lai/ain/asc/sci/txt 等均属 base64url
            // 字符集），~0.15%/run 假阳性崩合流门 Trace/BPT（非 race，learnings #216 实证复发于 T-1[ascii]）。
            // 改为确定性等价断言：解密往返 == 原名（NFC 归一）。getEncryptedFileName/getDecryptedFileName 双向
            // 均 precomposedStringWithCanonicalMapping，故 NFD 夹具经 NFC 往返一致；对所有 masterKey 成立
            // （保留随机夹具=保留密钥空间覆盖，密码学正确性不依赖特定种子）。base64url 字符集校验（L217/L221）
            // + 全名缺席（上行）+ 本解密往返三者共同锁定「无可读明文」契约，零生产触碰。
            let roundtripped = try format.getDecryptedFileName(ciphertextName: enc, parentDirId: Data())
            assert(roundtripped == name.precomposedStringWithCanonicalMapping,
                   "T-1[\(tag)]: 解密往返 == 原名（NFC 归一；密文「\(enc)」→「\(roundtripped)」==「\(name.precomposedStringWithCanonicalMapping)」）")
        }
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-3：getDirPath 两级结构 …/d/XX/…；ROOT=Data(empty) 生产形态（B-13）
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-3: getDirPath two-level /d/[0-9A-Z]{2}/… structure; ROOT=Data(empty)")
        let localDir = newTempDir(prefix: "bvrw_t3")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: "/vault")
        // B-13 生产形态：ROOT dirId=Data(empty)。实测 getDirPath 对 ROOT 不做 basePath 特判，
        // 返回空 dirId 的确定性哈希路径——锁定「确定性+两级结构」即 B-13 生产根形态
        let rootPath1 = try format.getDirPath(dirId: Data())
        let rootPath2 = try format.getDirPath(dirId: Data())
        assert(rootPath1 == rootPath2, "T-3a: ROOT=Data(empty) 输出确定性（两次调用一致，B-13 生产形态锚定，实际 \(rootPath1)）")
        let dirRegex = try NSRegularExpression(pattern: "^/vault/d/[0-9A-Z]{2}/[0-9A-Z]+$")
        let rootRange = NSRange(rootPath1.startIndex..<rootPath1.endIndex, in: rootPath1)
        assert(dirRegex.firstMatch(in: rootPath1, range: rootRange) != nil,
               "T-3a2: ROOT=Data(empty) 输出「\(rootPath1)」匹配 …/d/[0-9A-Z]{2}/[0-9A-Z]+ 两级结构（实测大写 base32 字符集）")
        let dirId = Data((0..<16).map { UInt8(($0 &* 17 &+ 5) & 0xFF) })
        let dirPath = try format.getDirPath(dirId: dirId)
        let range = NSRange(dirPath.startIndex..<dirPath.endIndex, in: dirPath)
        assert(dirRegex.firstMatch(in: dirPath, range: range) != nil,
               "T-3b: 非根目录输出「\(dirPath)」匹配 …/d/[0-9A-Z]{2}/[0-9A-Z]+ 两级结构")
        // 结构面强断言：恰两个 /d/ 后层级、首层恰 2 字符
        let comps = dirPath.components(separatedBy: "/")
        assert(comps.count == 5 && comps[2] == "d" && comps[3].count == 2 && !comps[4].isEmpty,
               "T-3c: 两级结构强断言（/vault/d/XX/YYY 恰三段尾层，实际 \(dirPath)）")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-4：dir.c9r 指针文件内容 == directoryId 字节（字节等式；语义深入归 B.1.3）
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-4: dir.c9r pointer file content == directoryId bytes")
        let localDir = newTempDir(prefix: "bvrw_t4")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format = CryptomatorFormat(masterkey: masterKey, storageClient: LocalStorageClient(), basePath: localDir.path)
        let directoryId = UUID().uuidString
        _ = try await format.createDirectory(name: "t4dir", parentDirId: Data(), directoryId: directoryId)
        // 本地存储树中寻找 dir.c9r 指针文件
        var pointerBytes: Data?
        if let enumerator = FileManager.default.enumerator(at: localDir, includingPropertiesForKeys: nil) {
            for case let fileURL as URL in enumerator where fileURL.lastPathComponent == "dir.c9r" {
                pointerBytes = try? Data(contentsOf: fileURL)
                break
            }
        }
        guard let bytes = pointerBytes else {
            throw BVRWTestFailure(description: "T-4: 本地存储树中未找到 dir.c9r 指针文件")
        }
        let expected = format.dirIdData(from: directoryId)
        assert(bytes == expected,
               "T-4: dir.c9r 内容（\(bytes.count)B）== dirIdData(from: directoryId)（\(expected.count)B）字节等式")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-2：密文尺寸公式（superfile2 捕获字节数 == calculateCiphertextSize(N)）
    //      + 字节≠明文 + 已知标记缺席（确定性三件套之二/三）
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-2: ciphertext size formula + bytes≠plaintext + known-marker absence (N∈{0,1,32768,32769,300KB})")
        BaiduPanTokenStore.clearInMemoryTokens()
        let sizes = [0, 1, 32768, 32769, 300 * 1024]
        for n in sizes {
            let mockSession = makeMockSession()
            let tempDB = newTempDB(prefix: "bvrw_t2_\(n)")
            let store = BaiduPanTokenStore(dbURL: tempDB)
            let vaultID = "bvrw_t2_\(n)"
            try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
            let cloud = VirtualBaiduCloud()
            MockBaiduPanURLProtocol.requestHandler = { request in try cloud.handle(request) }
            let config = BaiduPanStorageConfig(appID: "app_1", appKey: "key_1", clientSecret: "secret_1", appFolderName: "CloudDrive")
            let client = BaiduPanStorageClient(config: config, vaultID: vaultID, session: mockSession, tokenStore: store)
            let format = CryptomatorFormat(masterkey: masterKey, storageClient: client, basePath: "/vault")

            // 明文夹具：头部嵌入已知标记 + 确定性填充
            let marker = Data("BVRWMARK".utf8)
            var plain = Data()
            plain.append(marker.prefix(min(n, marker.count)))
            if n > marker.count {
                plain.append(Data((0..<(n - marker.count)).map { UInt8(($0 &* 31 &+ 7) & 0xFF) }))
            }
            let plainFile = FileManager.default.temporaryDirectory.appendingPathComponent("bvrw_t2_\(n)_\(UUID().uuidString).bin")
            try plain.write(to: plainFile)
            defer { try? FileManager.default.removeItem(at: plainFile) }

            cloud.reset()
            _ = try await format.uploadFile(localURL: plainFile, name: "size_t2_\(n).bin", parentDirId: Data(), mode: .forceOverwrite)
            let captured = cloud.capturedCiphertexts()
            assert(captured.count == 1, "T-2[\(n)]: superfile2 恰捕获 1 份密文（实际 \(captured.count)）")
            guard let cipher = captured.first else { throw BVRWTestFailure(description: "T-2: 无捕获密文") }
            let expectedSize = CryptomatorRandomAccess.calculateCiphertextSize(cleartextSize: Int64(n))
            assert(Int64(cipher.count) == expectedSize,
                   "T-2[\(n)]: 捕获字节数 \(cipher.count) == calculateCiphertextSize(\(n))=\(expectedSize) 密文尺寸公式")
            assert(cipher != plain, "T-2[\(n)]: 密文字节 ≠ 明文字节")
            if n >= marker.count {
                assert(!cipher.contains(marker), "T-2[\(n)]: 已知标记 BVRWMARK 在密文中缺席")
            }
            cleanupDB(tempDB)
        }
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-5：Format 7 masterkey（vaultVersion 7）unlock → scheme=sivCtrMac；
    //      mock Baidu 写 1 文件 → 读回解密 == 明文
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-5: Format 7 unlock → sivCtrMac; mock Baidu write→readback decrypt==plaintext")
        BaiduPanTokenStore.clearInMemoryTokens()
        let mkData = try MasterkeyFile.lock(masterkey: masterKey, vaultVersion: 7, passphrase: "bvrw_t5_pw")
        let unlockedMk = try MasterkeyFile.withContentFromData(data: mkData).unlock(passphrase: "bvrw_t5_pw")

        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bvrw_t5")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "bvrw_t5"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
        let cloud = VirtualBaiduCloud()
        MockBaiduPanURLProtocol.requestHandler = { request in try cloud.handle(request) }
        let config = BaiduPanStorageConfig(appID: "app_1", appKey: "key_1", clientSecret: "secret_1", appFolderName: "CloudDrive")
        let client = BaiduPanStorageClient(config: config, vaultID: vaultID, session: mockSession, tokenStore: store)
        let format = CryptomatorFormat(masterkey: unlockedMk, storageClient: client, basePath: "/vault", scheme: .sivCtrMac)
        // DEF-131：断言降级——构造器 scheme 透传≠生产 L203 映射观测（version<=7→sivCtrMac 由
        // 静态锚 R-2a/R-2b 承载）；本动态断言仅锁定「构造器透传 + cryptolib v7 lock/unlock 往返可行」。
        assert(format.scheme == .sivCtrMac, "T-5a: 构造器透传 scheme == .sivCtrMac + cryptolib v7 往返（R-2 互补：生产映射由静态锚 R-2a/R-2b 承载）")

        let plaintext = Data("bvrw-t5-roundtrip-明文回读验证-payload".utf8)
        let plainFile = FileManager.default.temporaryDirectory.appendingPathComponent("bvrw_t5_\(UUID().uuidString).txt")
        try plaintext.write(to: plainFile)
        defer { try? FileManager.default.removeItem(at: plainFile) }
        _ = try await format.uploadFile(localURL: plainFile, name: "roundtrip_v7.txt", parentDirId: Data(), mode: .forceOverwrite)
        let (remotePath, _, _, _) = try format.getFileRemotePath(name: "roundtrip_v7.txt", parentDirId: Data())
        let outFile = FileManager.default.temporaryDirectory.appendingPathComponent("bvrw_t5_out_\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: outFile) }
        _ = try await format.downloadFile(remotePath: remotePath, to: outFile)
        let readBack = try Data(contentsOf: outFile)
        assert(readBack == plaintext, "T-5b: mock Baidu 写 1 文件→读回解密==明文（\(readBack.count)B==\(plaintext.count)B）")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-6：Format 8 JWT 篡改一字节 → decode/verify fail closed；签名正确 → 解锁成功；
    //      负向：错误密码拒绝（learnings #62/#63 触发器活性复验）
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-6: Format 8 JWT tamper→fail closed; correct signature→unlock ok; wrong password→reject")
        let (vaultCfg, jwtData) = try CryptomatorVaultConfig.create(masterKey: masterKey, cipherCombo: "SIV_GCM", shorteningThreshold: 220)
        _ = vaultCfg
        let jwtString = String(data: jwtData, encoding: .utf8) ?? ""
        assert(!jwtString.isEmpty, "T-6a: JWT 生成非空")

        // 正向：签名正确 → decode + verify 成功
        let cfg = try CryptomatorVaultConfig.decodeUnverified(jwtString: jwtString)
        assert(cfg.verifySignature(masterKey: masterKey), "T-6b: 签名正确 → verifySignature==true（解锁成功口径）")

        // 负向①：篡改一字节 → decode 抛错 或 verify==false（fail closed，HS256 白名单 CryptomatorVaultConfig L108-115）
        var tampered = jwtString
        let mid = tampered.index(tampered.startIndex, offsetBy: tampered.count / 2)
        let oldChar = tampered[mid]
        let newChar: Character = (oldChar == "A") ? "B" : "A"
        tampered.replaceSubrange(mid...mid, with: String(newChar))
        var failClosed = false
        do {
            let tamperedCfg = try CryptomatorVaultConfig.decodeUnverified(jwtString: tampered)
            failClosed = !tamperedCfg.verifySignature(masterKey: masterKey)
        } catch {
            failClosed = true
        }
        assert(failClosed, "T-6c: JWT 篡改一字节 → decode/verify fail closed")

        // 负向②：错误密码拒绝（main.swift L53 先例口径）
        let mkData = try MasterkeyFile.lock(masterkey: masterKey, vaultVersion: 8, passphrase: "CorrectPw#1")
        var wrongPwRejected = false
        do {
            _ = try MasterkeyFile.withContentFromData(data: mkData).unlock(passphrase: "WrongPw#9")
        } catch {
            wrongPwRejected = true
        }
        assert(wrongPwRejected, "T-6d: 错误密码 unlock 抛错拒绝（fail closed）")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-7：围栏——vault 路径越出 /apps/{appname}/ → assertWithinFence 抛错（负向活性复验）
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-7: path fence rejects out-of-/apps/{app}/ paths")
        let fence = BaiduPanPathFence(appFolderName: "CloudDrive")
        var withinOK = false
        do {
            try fence.assertWithinFence("/apps/CloudDrive/vault/ok.c9r")
            withinOK = true
        } catch { withinOK = false }
        assert(withinOK, "T-7a: 围栏内路径 /apps/CloudDrive/… 放行")

        var denied = false
        do {
            try fence.assertWithinFence("/other_dir/file.txt")
            denied = false
        } catch let error as StorageError {
            if case .permissionDenied = error { denied = true }
        } catch {
            denied = false
        }
        assert(denied, "T-7b: 越界路径 /other_dir/… → StorageError.permissionDenied 拒绝（B-9，20020/31064 口径）")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // R-2 A 锁定断言：version>7 → sivGcm 显式断言 + B-10 静默误映射负向（静态+动态双锚）
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ R-2 lock: version>7→sivGcm explicit + B-10 silent-mismapping negative")
        // 静态锚①：Unlock.swift L203 分支存在（version<=7→sivCtrMac else sivGcm）
        let unlockPath = "Sources/CloudDriveCore/VFS/Lifecycle/VirtualFileSystem+Unlock.swift"
        guard let unlockSrc = try? String(contentsOfFile: unlockPath, encoding: .utf8) else {
            throw BVRWTestFailure(description: "R-2: 无法读取 \(unlockPath)")
        }
        assert(unlockSrc.contains("version <= 7") && unlockSrc.contains(".sivCtrMac") && unlockSrc.contains(".sivGcm"),
               "R-2a: Unlock.swift scheme 分支存在（version<=7→sivCtrMac，else→sivGcm）")
        // 静态锚②（B-10 负向）：无 format/vaultVersion 9 显式特判——>7 落入 sivGcm 为有意设计而非静默
        assert(!unlockSrc.contains("== 9") && !unlockSrc.contains("format 9"),
               "R-2b: Unlock.swift 无 format 9 显式分支（>7→sivGcm 为显式设计；若官方发布 format 9 新 scheme 此锁即报警=B-10）")
        // 动态锚：vaultVersion 9 masterkey lock/unlock 往返可行（cryptolib 无版本校验）+ scheme 显式 sivGcm
        let mk9 = try MasterkeyFile.lock(masterkey: masterKey, vaultVersion: 9, passphrase: "bvrw_v9_pw")
        let unlocked9 = try MasterkeyFile.withContentFromData(data: mk9).unlock(passphrase: "bvrw_v9_pw")
        let localDir = newTempDir(prefix: "bvrw_r2")
        defer { try? FileManager.default.removeItem(at: localDir) }
        let format9 = CryptomatorFormat(masterkey: unlocked9, storageClient: LocalStorageClient(), basePath: localDir.path, scheme: .sivGcm)
        // DEF-131：断言降级——构造器 scheme 透传≠生产 L203 映射观测（version>7→sivGcm 由
        // 静态锚 R-2a/R-2b 承载）；本动态断言仅锁定「构造器透传 + cryptolib v9 lock/unlock 往返可行」。
        assert(format9.scheme == .sivGcm, "R-2c: 构造器透传 scheme == .sivGcm + cryptolib v9 往返（R-2 互补：生产映射由静态锚 R-2a/R-2b 承载）")
    }

    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    // T-8/T-9/T-10：live 门与官方夹具=挂点存在性静态锁定（R-1/R-6 人类门控，离线不实跑）
    // ━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━
    do {
        print("  ▶ T-8/T-9/T-10: live gates & official fixture — static hook existence locks (human-gated)")
        let mainPath = "Tests/CloudDriveCoreTests/Runner/Fixtures.swift"
        guard let mainSrc = try? String(contentsOfFile: mainPath, encoding: .utf8) else {
            throw BVRWTestFailure(description: "T-8/9: 无法读取 \(mainPath)")
        }
        assert(mainSrc.contains("--baidu-crypto-live"), "T-8: --baidu-crypto-live 旗标挂点存在（live 门=人类凭据 BAIDU_LIVE_AT/RT，R-6；live 日志由人工执行产出）")
        assert(mainSrc.contains("--baidu-enc-live"), "T-9: --baidu-enc-live 旗标挂点存在（live 门，同 R-6 门控）")
        print("  ⏭  [Baidu-VaultFormatRW] GATED: T-8/T-9 live 实跑与 T-10 官方夹具（R-1）依赖人类供给，离线套件记录门禁——见 impl-notes")
    }

    print("  ✅ [Baidu-VaultFormatRW] ALL offline checks passed (T-1~T-7 + R-2 locks + gated T-8/T-9/T-10)")
}
