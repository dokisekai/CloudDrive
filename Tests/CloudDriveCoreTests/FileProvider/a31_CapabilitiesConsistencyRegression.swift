//
//  a31_CapabilitiesConsistencyRegression.swift
//  CloudDriveTestsRunner
//
//  REQ001-A.3.1（裁决 AD-121，选项 B：语义澄清+文档化，不增字段、不改值）
//  StorageCapabilities 声明与实际一致性回归套件。
//
//  覆盖（analysis §7 T-1~T-15）：
//  - T-1~T-5：StorageCapabilities 布尔五字段，Baidu/WebDAV/默认三 backend 对照（防单值恒真）
//  - T-6~T-7：maxUploadFileSize / preferredSliceSize 三档 tier 动态值（standard/vip/svip）
//  - T-8：requiresETagForUpdate 三 backend 对照（WebDAV=true 反证 false 非恒真）
//  - T-9~T-12：bp- 方言经 mutationETag 强 ETag 格式校验穿透（含负向无尾引号用例）
//  - T-13：StorageCapabilities.swift import 仅 Foundation（L0 红线静态锁）
//  - T-14：注释修正后源码命中新方言标记且不再命中旧误导文本（learnings #219 拼接锚串+防恒真演练）
//  - T-15：StorageCapabilities Codable 往返（七字段全等，回归保护）
//
//  夹具前缀 a31_；默认 backend 用本地 stub（仅依赖协议默认实现，report §2.1 零适配后端语义）。
//

import Foundation
import CloudDriveContracts
import CloudDriveStorage

// MARK: - 默认能力探针（report §2.1：零适配后端继承 StorageClient+Defaults.swift 默认）

/// 不覆写 `capabilities` / `requiresETagForUpdate`，继承协议默认（`StorageCapabilities()` / `false`）。
/// 运维方法全部抛 `.notSupported`——本套件只读声明属性，永不调用这些方法。
private final class A31DefaultCapabilitiesClient: StorageClient {
    func listDirectory(path: String) async throws -> [StorageResource] {
        throw StorageError.notSupported("A31 default stub")
    }
    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        throw StorageError.notSupported("A31 default stub")
    }
    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        throw StorageError.notSupported("A31 default stub")
    }
    func createDirectory(path: String) async throws {
        throw StorageError.notSupported("A31 default stub")
    }
    func delete(path: String) async throws {
        throw StorageError.notSupported("A31 default stub")
    }
    func move(from sourcePath: String, to destinationPath: String) async throws {
        throw StorageError.notSupported("A31 default stub")
    }
    func exists(path: String) async throws -> Bool {
        throw StorageError.notSupported("A31 default stub")
    }
}

// MARK: - REQ001-A.3.1 Capabilities Consistency Regression Suite

public func runA31CapabilitiesConsistencyRegression() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running A.3.1 CapabilitiesConsistency Regressions (REQ001-A.3.1, 15 checks)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    var failCount = 0
    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [A.3.1-Capabilities] PASSED: \(name)")
        } else {
            print("  ❌ [FAIL] [A.3.1-Capabilities] FAILED: \(name)")
            failCount += 1
        }
    }

    // ── 夹具：三 backend 客户端（capabilities / requiresETagForUpdate 为纯计算属性，构造无网络副作用）──
    let a31Config = BaiduPanStorageConfig(
        appID: "a31_app", appKey: "a31_key", clientSecret: "a31_secret", appFolderName: "CloudDrive"
    )
    func makeBaidu(tier: BaiduPanTier) -> BaiduPanStorageClient {
        BaiduPanStorageClient(
            config: a31Config, vaultID: "a31_vault",
            session: .shared, tokenStore: BaiduPanTokenStore(), cachedTier: tier
        )
    }
    let baiduStandard = makeBaidu(tier: .standard)
    let baiduVip = makeBaidu(tier: .vip)
    let baiduSvip = makeBaidu(tier: .svip)
    let baiduAny: BaiduPanStorageClient = baiduSvip   // 七字段通用断言取 svip 档（值非 nil）

    let webdav = WebDAVStorageClient(
        config: WebDAVStorageConfig(baseURL: "https://a31.dav.example.com", username: "u", password: "p")
    )
    let defaultClient: StorageClient = A31DefaultCapabilitiesClient()

    // ════════ T-1~T-7：StorageCapabilities 七字段一致性（三 backend 对照防恒真）════════

    // ── T-1：supportsResumableDownload（Baidu=true / WebDAV=true / 默认=false 三方区分）──
    do {
        print("  ▶ T-1: supportsResumableDownload — Baidu=true, WebDAV=true, default=false")
        assert(baiduAny.capabilities.supportsResumableDownload == true
               && webdav.capabilities.supportsResumableDownload == true
               && defaultClient.capabilities.supportsResumableDownload == false,
               "T-1: supportsResumableDownload 三 backend 对照（Baidu/WebDAV=true，默认=false）")
    }

    // ── T-2：supportsResumableUpload（Baidu=true / WebDAV=false / 默认=false）──
    do {
        print("  ▶ T-2: supportsResumableUpload — Baidu=true, WebDAV=false, default=false")
        assert(baiduAny.capabilities.supportsResumableUpload == true
               && webdav.capabilities.supportsResumableUpload == false
               && defaultClient.capabilities.supportsResumableUpload == false,
               "T-2: supportsResumableUpload 三 backend 对照（Baidu=true，WebDAV/默认=false）")
    }

    // ── T-3：supportsFastUpload（Baidu=true / WebDAV=false / 默认=false）──
    do {
        print("  ▶ T-3: supportsFastUpload — Baidu=true, WebDAV=false, default=false")
        assert(baiduAny.capabilities.supportsFastUpload == true
               && webdav.capabilities.supportsFastUpload == false
               && defaultClient.capabilities.supportsFastUpload == false,
               "T-3: supportsFastUpload 三 backend 对照（Baidu=true，WebDAV/默认=false）")
    }

    // ── T-4：supportsServerSideMove（Baidu=true / WebDAV=true / 默认=true；默认值非 false 防漏断）──
    do {
        print("  ▶ T-4: supportsServerSideMove — Baidu=true, WebDAV=true, default=true")
        assert(baiduAny.capabilities.supportsServerSideMove == true
               && webdav.capabilities.supportsServerSideMove == true
               && defaultClient.capabilities.supportsServerSideMove == true,
               "T-4: supportsServerSideMove 三 backend 均 true（默认值=true 非 false，防漏断）")
    }

    // ── T-5：supportsServerSideCopy（Baidu=true / WebDAV=true / 默认=false；默认 false 防「假性 true」）──
    do {
        print("  ▶ T-5: supportsServerSideCopy — Baidu=true, WebDAV=true, default=false")
        assert(baiduAny.capabilities.supportsServerSideCopy == true
               && webdav.capabilities.supportsServerSideCopy == true
               && defaultClient.capabilities.supportsServerSideCopy == false,
               "T-5: supportsServerSideCopy 三 backend 对照（Baidu/WebDAV=true，默认=false 防假性 true）")
    }

    // ── T-6：maxUploadFileSize 三档动态值（standard=4GB / vip=10GB / svip=20GB == tier.maxFileSize）──
    // D-1 偏差：分析报告 §7 T-6 称 vip=16GB/svip=32GB，实测 BaiduPanSupport.swift:39-41 为 10GB/20GB；
    // 依 learnings #137/#62 用实测值（生产参数形态），断言 == tier.maxFileSize 保证声明-实际一致而非误值。
    do {
        print("  ▶ T-6: maxUploadFileSize — three tiers dynamic (4GB/10GB/20GB == tier.maxFileSize)")
        let stdOK = baiduStandard.capabilities.maxUploadFileSize == BaiduPanTier.standard.maxFileSize
                    && baiduStandard.capabilities.maxUploadFileSize == 4 * 1024 * 1024 * 1024
        let vipOK = baiduVip.capabilities.maxUploadFileSize == BaiduPanTier.vip.maxFileSize
                    && baiduVip.capabilities.maxUploadFileSize == 10 * 1024 * 1024 * 1024
        let svipOK = baiduSvip.capabilities.maxUploadFileSize == BaiduPanTier.svip.maxFileSize
                     && baiduSvip.capabilities.maxUploadFileSize == 20 * 1024 * 1024 * 1024
        assert(stdOK && vipOK && svipOK,
               "T-6: maxUploadFileSize 三档（standard=4GB/vip=10GB/svip=20GB）== tier.maxFileSize（D-1 实测值）")
    }

    // ── T-7：preferredSliceSize 三档动态值（4MB/16MB/32MB == tier.sliceSize）──
    do {
        print("  ▶ T-7: preferredSliceSize — three tiers dynamic (4MB/16MB/32MB == tier.sliceSize)")
        let stdOK = baiduStandard.capabilities.preferredSliceSize == BaiduPanTier.standard.sliceSize
                    && baiduStandard.capabilities.preferredSliceSize == 4 * 1024 * 1024
        let vipOK = baiduVip.capabilities.preferredSliceSize == BaiduPanTier.vip.sliceSize
                    && baiduVip.capabilities.preferredSliceSize == 16 * 1024 * 1024
        let svipOK = baiduSvip.capabilities.preferredSliceSize == BaiduPanTier.svip.sliceSize
                     && baiduSvip.capabilities.preferredSliceSize == 32 * 1024 * 1024
        assert(stdOK && vipOK && svipOK,
               "T-7: preferredSliceSize 三档（4MB/16MB/32MB）== tier.sliceSize")
    }

    // ════════ T-8：requiresETagForUpdate 三 backend 对照 ════════

    // ── T-8：requiresETagForUpdate（Baidu=false / WebDAV=true / 默认=false；WebDAV=true 反证 false 非恒真）──
    do {
        print("  ▶ T-8: requiresETagForUpdate — Baidu=false, WebDAV=true, default=false")
        assert(baiduAny.requiresETagForUpdate == false
               && webdav.requiresETagForUpdate == true
               && defaultClient.requiresETagForUpdate == false,
               "T-8: requiresETagForUpdate 三 backend（Baidu/默认=false，WebDAV=true 反证非恒真）")
    }

    // ════════ T-9~T-12：bp- 方言与 mutationETag 强 ETag 格式校验 ════════

    let a31FsID: UInt64 = 693789892866840
    let a31Size: Int64 = 1024
    let a31Mtime: Int64 = 1700000000
    let a31Tag = BaiduPanSyntheticETag(fsID: a31FsID, size: a31Size, serverMtime: a31Mtime).stringValue

    // ── T-9：bp- stringValue 精确 + 通过 required=true 强 ETag 格式校验（不抛 412）──
    do {
        print("  ▶ T-9: bp- stringValue exact + passes mutationETag(required:true) strong-ETag check")
        let exact = a31Tag == "\"bp-\(a31FsID)-\(a31Size)-\(a31Mtime)\""
        var passedStrongCheck = false
        if let verified = try? StorageContentVerification.mutationETag(a31Tag, required: true),
           verified == a31Tag {
            passedStrongCheck = true
        }
        assert(exact && passedStrongCheck,
               "T-9: bp- stringValue 精确且 mutationETag(required:true) 不抛 412（required=true 通道验证格式合规）")
    }

    // ── T-10：mutationETag(nil, required:false) == nil（nil 容忍=requiresETagForUpdate=false 语义依据）──
    do {
        print("  ▶ T-10: mutationETag(nil, required:false) == nil (nil tolerance, fail-safe)")
        let nilResult = try StorageContentVerification.mutationETag(nil, required: false)
        var trueThrew = false
        do { _ = try StorageContentVerification.mutationETag(nil, required: true) }
        catch { trueThrew = true }
        assert(nilResult == nil && trueThrew,
               "T-10: mutationETag(nil, required:false)==nil；对照 required=true 抛 412（nil 容忍语义）")
    }

    // ── T-11：mutationETag(bp-tag, required:false) == bp-tag（格式校验在 required=false 时仍生效）──
    do {
        print("  ▶ T-11: mutationETag(bp-tag, required:false) == bp-tag (format check active even when not required)")
        let result = try StorageContentVerification.mutationETag(a31Tag, required: false)
        assert(result == a31Tag,
               "T-11: mutationETag(bp-tag, required:false)==bp-tag（required=false 不跳过格式校验，带引号才通过）")
    }

    // ── T-12：mutationETag(无尾引号, required:false) 抛 412（负向用例防「任何字符串都通过」恒真）──
    do {
        print("  ▶ T-12: mutationETag(unquoted-suffix, required:false) throws 412 (negative)")
        // 首引号无尾引号：first=="\"" 但 last!="\"" → 格式校验失败
        let unquotedSuffix = "\"bp-\(a31FsID)-\(a31Size)-\(a31Mtime)"
        var threw = false
        do { _ = try StorageContentVerification.mutationETag(unquotedSuffix, required: false) }
        catch { threw = true }
        assert(threw,
               "T-12: mutationETag(首引号无尾引号, required:false) 抛 412（格式校验活跃，负向防恒真）")
    }

    // ════════ T-13：StorageCapabilities.swift import 仅 Foundation（L0 红线静态锁）════════

    // ── T-13：StorageCapabilities.swift import 仅 Foundation（无 CloudDriveSync/Storage/Crypto 下层依赖）──
    do {
        print("  ▶ T-13: StorageCapabilities.swift imports only Foundation (L0 red line)")
        let selfSuffix = "Tests/CloudDriveCoreTests/FileProvider/a31_CapabilitiesConsistencyRegression.swift"
        let capsPath = #file.replacingOccurrences(
            of: selfSuffix, with: "Sources/CloudDriveContracts/Storage/StorageCapabilities.swift")
        var importsClean = false
        guard let source = try? String(contentsOfFile: capsPath, encoding: .utf8) else { fatalError("DEF-154: 源码不可读 \(capsPath)") }  // DEF-154
        let importLines = source.split(separator: "\n")
            .map { String($0).trimmingCharacters(in: .whitespaces) }
            .filter { $0.hasPrefix("import ") }
        // L0 红线：仅允许 import Foundation
        importsClean = !importLines.isEmpty
            && importLines.allSatisfy { $0 == "import Foundation" }
        assert(importsClean,
               "T-13: StorageCapabilities.swift import 仅 Foundation（L0 红线，无下层依赖）")
    }

    // ════════ T-14：注释文档断言（防回退）════════

    // ── T-14：注释修正后源码命中新方言标记且不再命中旧误导文本 ──
    // learnings #219 自指恒真防御：锚串经拼接构造（newMarker/oldMisleading），连续锚字面不出现在本文件；
    // 防恒真演练（临时改锚→FAILED→恢复→PASSED）证据见 impl-notes §4。
    do {
        print("  ▶ T-14: BaiduPanStorageClient.swift comment — new dialect marker present, old misleading text absent")
        let selfSuffix = "Tests/CloudDriveCoreTests/FileProvider/a31_CapabilitiesConsistencyRegression.swift"
        let baiduPath = #file.replacingOccurrences(
            of: selfSuffix, with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanStorageClient.swift")
        // 拼接锚串：连续字面不出现在本断言文件中（#219）
        let newMarker = "合成 " + "ETag"
        let oldMisleading = "也没有 " + "If-Match / If-None-Match 能力"
        var commentFixed = false
        guard let source = try? String(contentsOfFile: baiduPath, encoding: .utf8) else { fatalError("DEF-154: 源码不可读 \(baiduPath)") }  // DEF-154
        commentFixed = source.contains(newMarker) && !source.contains(oldMisleading)
        assert(commentFixed,
               "T-14: 注释含新方言标记且旧误导文本已移除（文档断言防回退）")
    }

    // ════════ T-15：StorageCapabilities Codable 往返 ════════

    // ── T-15：decode(encode(caps)) == caps（七字段全等，防编码对称性破坏）──
    do {
        print("  ▶ T-15: StorageCapabilities Codable roundtrip — decode(encode(caps)) == caps")
        let caps = StorageCapabilities(
            supportsResumableDownload: true,
            supportsResumableUpload: true,
            supportsFastUpload: true,
            supportsServerSideMove: true,
            supportsServerSideCopy: true,
            maxUploadFileSize: 20 * 1024 * 1024 * 1024,
            preferredSliceSize: 32 * 1024 * 1024
        )
        let encoded = try JSONEncoder().encode(caps)
        let decoded = try JSONDecoder().decode(StorageCapabilities.self, from: encoded)
        assert(decoded == caps,
               "T-15: decode(encode(StorageCapabilities)) == 原 caps（七字段全等，Codable 对称性回归保护）")
    }

    // ════════ 结论 ════════
    if failCount > 0 {
        print("❌ [A.3.1-Capabilities] FAILED: \(failCount) check(s) failed")
        fatalError("A.3.1 CapabilitiesConsistency regression failed: \(failCount) check(s)")
    } else {
        print("✅ [A.3.1-Capabilities] All T-1~T-15 checks passed (15 assertions)")
    }
}
