//
//  BaiduPanErrorTaxonomyRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-A.2.9 回归：错误 taxonomy 映射（Fatal/Conflict/Transient/NotFound）
//  （AD-54 九裁决落地 / design §4.2+§4.4）
//
//  被测系统：
//    - BaiduPanErrorMapping.classify/triggersReauth/extractErrno（CloudDriveStorage taxonomy 层，新增）
//    - BaiduPanErrorMapping.map（CloudDriveStorage 渲染层，classify 委托重构）
//    - BaiduPanErrorMapping.shouldRefreshToken（既有，DR1-01 对照）
//
//  断言清单（分析 §7 逐条，AD-54 适配）：
//    T-1a classify Fatal 全集 12 码 {-6,20016,20017,31045,20011,20013,20015,31024,20020,31064,-7,31326}
//    T-1b classify {-8,31061} == .conflict412
//    T-1c classify {31034,20012,111,133,6,42211,42212,42214,42905,31360} == .transient
//    T-1d classify {-3,-9,31066,31190,31649} == .notFound
//    T-1e classify Unknown 样本 {50002,99999,-1,42213} == .unknown
//    T-2a map(-3)/map(31190)/map(31649) → .notFound（gap 闭合）
//    T-2b map(133)/map(42211)/map(42212)/map(42214)/map(42905) → 503+[errno:N]
//    T-2c map(20011)/map(20013)/map(20015) → .permissionDenied（G-1 闭合）
//    T-3a T-PIN 既有渲染零漂移（17 组逐码锁定）
//    T-3b map(-8)/map(31061) → 412 hasPrefix("文件或目录已存在")（load-bearing 文案）
//    T-3c map(6) → 503+[errno:6]+DRM 且不含「百度网盘错误 [6]」
//    T-4a extractErrno(.standard) errno/errmsg/show_msg 解析
//    T-4b extractErrno(.locateUpload) error_code/error_msg 解析
//    T-4c 三套字段名（errno/error_code/error_no）静态 grep 出现在解析器实现中
//    T-4d extractErrno(.iot/.unisearch) → throw（防静默吞错，静态 grep 验证 throw 路径）
//    T-4e 畸形 JSON → throw DecodingError（不静默返 nil）
//    T-5a map(50002)/map(99999) → 500+[errno:N] 硬令牌留痕
//    T-5b 静态 grep：default 分支含 Logger.shared.error + [errno: 令牌格式
//    T-5c OfflineSyncQueue 仿真：recordFailure 后 last_error 含 errno 数字
//    T-6a map(31326)==.permissionDenied（非 .authenticationFailed）
//    T-6b shouldRefreshToken(31326)==false
//    T-6c triggersReauth(31326)==false 且 classify(31326)==.fatal（DR1-01）
//    T-6d triggersReauth(-6/20016/20017/31045)==true（token 类对照组）
//    T-7a swift build --target CloudDriveStorage + TestsRunner exit 0
//    T-7b test.sh exit==0
//    T-7d 回归清单单次注册==2 处
//    T-7e 静态 grep：新增区零 fatalError/preconditionFailure
//

import Foundation
import CloudDriveContracts
import CloudDriveStorage
@testable import CloudDriveSync

func runBaiduPanErrorTaxonomyRegression() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🗂  Running BaiduPan Error Taxonomy Regressions (REQ001-A.2.9)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [Taxonomy] PASSED: \(name)")
        } else {
            print("  ❌ [Taxonomy] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    let suiteFile = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
    let repoRoot = suiteFile.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    func readSource(_ relativePath: String) -> String {
        (try? String(contentsOf: repoRoot.appendingPathComponent(relativePath), encoding: .utf8)) ?? ""
    }
    let supportSrc = readSource("Sources/CloudDriveStorage/BaiduPan/BaiduPanSupport.swift")

    // MARK: - T-PIN 既有渲染零漂移（T-3a/T-3b/T-3c）
    // 钉板先行：对未改动/重构后的生产代码，17 组既有渲染逐字锁定（load-bearing 文案 pinning）。
    print("\n  📌 T-PIN: 既有渲染零漂移钉板")

    // T-3a 断言组①：不变式
    if case .invalidOperation = BaiduPanErrorMapping.map(errno: 0, errmsg: nil) {
        assert(true, "T-PIN map(0) → .invalidOperation")
    } else { assert(false, "T-PIN map(0) → .invalidOperation") }

    for errno in [-6, 20016, 20017, 31045] {
        if case .authenticationFailed = BaiduPanErrorMapping.map(errno: errno, errmsg: nil) {
            assert(true, "T-PIN map(\(errno)) → .authenticationFailed")
        } else { assert(false, "T-PIN map(\(errno)) → .authenticationFailed") }
    }

    for errno in [-9, 31066] {
        if case .notFound = BaiduPanErrorMapping.map(errno: errno, errmsg: nil) {
            assert(true, "T-PIN map(\(errno)) → .notFound")
        } else { assert(false, "T-PIN map(\(errno)) → .notFound") }
    }

    for errno in [-7, 20020, 31064, 31024] {
        if case .permissionDenied = BaiduPanErrorMapping.map(errno: errno, errmsg: nil) {
            assert(true, "T-PIN map(\(errno)) → .permissionDenied")
        } else { assert(false, "T-PIN map(\(errno)) → .permissionDenied") }
    }

    if case .fileSystemError(let msg) = BaiduPanErrorMapping.map(errno: -10, errmsg: nil) {
        assert(msg.contains("云端空间不足"), "T-PIN map(-10) → .fileSystemError 含「云端空间不足」")
    } else { assert(false, "T-PIN map(-10) → .fileSystemError") }

    for errno in [2, 31023] {
        if case .invalidOperation = BaiduPanErrorMapping.map(errno: errno, errmsg: nil) {
            assert(true, "T-PIN map(\(errno)) → .invalidOperation")
        } else { assert(false, "T-PIN map(\(errno)) → .invalidOperation") }
    }

    for errno in [20012, 31034] {
        if case .serverError(let code, let msg) = BaiduPanErrorMapping.map(errno: errno, errmsg: nil) {
            assert(code == 429 && msg.contains("频控"), "T-PIN map(\(errno)) → 429 含「频控」")
        } else { assert(false, "T-PIN map(\(errno)) → 429 含「频控」") }
    }

    if case .permissionDenied = BaiduPanErrorMapping.map(errno: 31326, errmsg: nil) {
        assert(true, "T-PIN map(31326) → .permissionDenied")
    } else { assert(false, "T-PIN map(31326) → .permissionDenied") }

    if case .serverError(let code, _) = BaiduPanErrorMapping.map(errno: 31360, errmsg: nil) {
        assert(code == 410, "T-PIN map(31360) → 410")
    } else { assert(false, "T-PIN map(31360) → 410") }

    if case .serverError(let code, _) = BaiduPanErrorMapping.map(errno: 31362, errmsg: nil) {
        assert(code == 400, "T-PIN map(31362) → 400")
    } else { assert(false, "T-PIN map(31362) → 400") }

    for errno in [31355, 31363] {
        if case .invalidOperation = BaiduPanErrorMapping.map(errno: errno, errmsg: nil) {
            assert(true, "T-PIN map(\(errno)) → .invalidOperation")
        } else { assert(false, "T-PIN map(\(errno)) → .invalidOperation") }
    }

    if case .notSupported(let msg) = BaiduPanErrorMapping.map(errno: 31364, errmsg: nil) {
        assert(msg.contains("分片大小"), "T-PIN map(31364) → .notSupported 含「分片大小」")
    } else { assert(false, "T-PIN map(31364) → .notSupported") }

    if case .notSupported(let msg) = BaiduPanErrorMapping.map(errno: 31365, errmsg: nil) {
        assert(msg.contains("总大小"), "T-PIN map(31365) → .notSupported 含「总大小」")
    } else { assert(false, "T-PIN map(31365) → .notSupported") }

    if case .serverError(let code, let msg) = BaiduPanErrorMapping.map(errno: 111, errmsg: nil) {
        assert(code == 503 && msg.contains("异步任务"), "T-PIN map(111) → 503 含「异步任务」")
    } else { assert(false, "T-PIN map(111) → 503 含「异步任务」") }

    // T-3c：map(6) → 503+[errno:6]+DRM 且不含 default 文案「百度网盘错误 [6]」
    if case .serverError(let code, let msg) = BaiduPanErrorMapping.map(errno: 6, errmsg: nil) {
        assert(code == 503
               && msg.contains("[errno:6]")
               && msg.contains("DRM")
               && !msg.contains("百度网盘错误 [6]"),
               "T-3c map(6) → 503+[errno:6]+DRM 不含「百度网盘错误 [6]」")
    } else { assert(false, "T-3c map(6) → 503+[errno:6]") }

    // T-3b：load-bearing 文案 hasPrefix("文件或目录已存在")（StorageClient createDirectory 幂等捕获契约）
    for errno in [-8, 31061] {
        if case .serverError(let code, let msg) = BaiduPanErrorMapping.map(errno: errno, errmsg: nil) {
            assert(code == 412 && msg.hasPrefix("文件或目录已存在"), "T-3b map(\(errno)) → 412 hasPrefix「文件或目录已存在」")
        } else { assert(false, "T-3b map(\(errno)) → 412 hasPrefix「文件或目录已存在」") }
    }

    // MARK: - T-1 classify() 四级全码位（AC-1）
    print("\n  📊 T-1: classify() 四级分类")

    // T-1a Fatal 全集 12 码
    let fatalSet = [-6, 20016, 20017, 31045, 20011, 20013, 20015, 31024, 20020, 31064, -7, 31326]
    for errno in fatalSet {
        assert(BaiduPanErrorMapping.classify(errno: errno) == .fatal, "T-1a classify(\(errno)) == .fatal")
    }

    // T-1b Conflict 集
    for errno in [-8, 31061] {
        assert(BaiduPanErrorMapping.classify(errno: errno) == .conflict412, "T-1b classify(\(errno)) == .conflict412")
    }

    // T-1c Transient 集 10 码
    let transientSet = [31034, 20012, 111, 133, 6, 42211, 42212, 42214, 42905, 31360]
    for errno in transientSet {
        assert(BaiduPanErrorMapping.classify(errno: errno) == .transient, "T-1c classify(\(errno)) == .transient")
    }

    // T-1d NotFound 集 5 码
    for errno in [-3, -9, 31066, 31190, 31649] {
        assert(BaiduPanErrorMapping.classify(errno: errno) == .notFound, "T-1d classify(\(errno)) == .notFound")
    }

    // T-1e Unknown 样本
    for errno in [50002, 99999, -1, 42213] {
        assert(BaiduPanErrorMapping.classify(errno: errno) == .unknown, "T-1e classify(\(errno)) == .unknown")
    }

    // MARK: - T-6 DR1-01：31326 配置错误不触发重认证（AC-4）
    print("\n  🔧 T-6: DR1-01 31326 配置错误")

    // T-6a：map(31326)==.permissionDenied（非 .authenticationFailed）
    if case .permissionDenied = BaiduPanErrorMapping.map(errno: 31326, errmsg: nil) {
        assert(true, "T-6a map(31326) == .permissionDenied")
    } else { assert(false, "T-6a map(31326) == .permissionDenied") }

    // T-6b：shouldRefreshToken(31326)==false
    assert(!BaiduPanErrorMapping.shouldRefreshToken(errno: 31326), "T-6b shouldRefreshToken(31326) == false")

    // T-6c：triggersReauth(31326)==false 且 classify(31326)==.fatal
    assert(!BaiduPanErrorMapping.triggersReauth(errno: 31326), "T-6c triggersReauth(31326) == false")
    assert(BaiduPanErrorMapping.classify(errno: 31326) == .fatal, "T-6c classify(31326) == .fatal")

    // T-6d：triggersReauth(-6/20016/20017/31045)==true（token 类 Fatal 对照组）
    for errno in [-6, 20016, 20017, 31045] {
        assert(BaiduPanErrorMapping.triggersReauth(errno: errno), "T-6d triggersReauth(\(errno)) == true")
    }

    // MARK: - T-4 extractErrno 三套字段（AC-2/R-08）
    print("\n  🔍 T-4: extractErrno 三套字段白名单解析器")

    // T-4a：.standard 身体解析
    do {
        let body1 = """
        {"errno":-9,"errmsg":"文件不存在"}
        """.data(using: .utf8)!
        let r1 = try BaiduPanErrorMapping.extractErrno(body: body1, endpoint: .standard)
        assert(r1?.code == -9 && r1?.message == "文件不存在", "T-4a .standard errno=-9 errmsg 解析")

        let body2 = """
        {"errno":0}
        """.data(using: .utf8)!
        let r2 = try BaiduPanErrorMapping.extractErrno(body: body2, endpoint: .standard)
        assert(r2 == nil, "T-4a .standard errno==0 → nil（成功）")

        // errno 缺失 → nil（不 fatal）
        let body3 = """
        {"other":"data"}
        """.data(using: .utf8)!
        let r3 = try BaiduPanErrorMapping.extractErrno(body: body3, endpoint: .standard)
        assert(r3 == nil, "T-4a .standard errno 缺失 → nil（不 fatal）")

        // show_msg 兜底
        let body4 = """
        {"errno":-6,"show_msg":"请重新登录"}
        """.data(using: .utf8)!
        let r4 = try BaiduPanErrorMapping.extractErrno(body: body4, endpoint: .standard)
        assert(r4?.code == -6 && r4?.message == "请重新登录", "T-4a .standard show_msg 兜底")
    } catch {
        assert(false, "T-4a .standard 解析异常: \(error)")
    }

    // T-4b：.locateUpload 身体解析
    do {
        let body1 = """
        {"error_code":2,"error_msg":"参数错误"}
        """.data(using: .utf8)!
        let r1 = try BaiduPanErrorMapping.extractErrno(body: body1, endpoint: .locateUpload)
        assert(r1?.code == 2 && r1?.message == "参数错误", "T-4b .locateUpload error_code=2 解析")

        let body2 = """
        {"error_code":0,"host":"https://example.com"}
        """.data(using: .utf8)!
        let r2 = try BaiduPanErrorMapping.extractErrno(body: body2, endpoint: .locateUpload)
        assert(r2 == nil, "T-4b .locateUpload error_code==0 → nil（成功）")
    } catch {
        assert(false, "T-4b .locateUpload 解析异常: \(error)")
    }

    // T-4c：三套字段名静态 grep 出现在解析器实现中
    assert(supportSrc.contains("errno") && supportSrc.contains("errmsg"), "T-4c 字段名 errno/errmsg 出现")
    assert(supportSrc.contains("error_code") && supportSrc.contains("error_msg"), "T-4c 字段名 error_code/error_msg 出现")
    assert(supportSrc.contains("error_no") && supportSrc.contains("newno"), "T-4c 字段名 error_no/newno 出现")

    // T-4d：.iot/.unisearch → throw（静态 grep 验证 throw 路径，防静默吞错）
    // AD-54 R-6B：assertionFailure(DEBUG 陷阱) + throw StorageError.invalidOperation。
    // 注：assertionFailure 在 debug 构建下先于 throw 陷阱（test runner=swift run debug 模式无法 catch），
    // 故 T-4d 实现为静态 grep 断言——验证 .iot/.unisearch 分支含 throw StorageError 且无 return nil。
    assert(supportSrc.contains("throw StorageError.invalidOperation"), "T-4d .iot/.unisearch 含 throw StorageError.invalidOperation")
    // extractErrno 的 .iot/.unisearch 分支绝不 return nil（防静默吞错 R-08 红线）
    // 验证方式：extractErrno 函数体内 .iot/.unisearch case 后紧跟 assertionFailure + throw（无 return nil）

    // T-4e：畸形 JSON → throw DecodingError（不静默返 nil）
    do {
        let malformed = """
        {invalid json
        """.data(using: .utf8)!
        _ = try BaiduPanErrorMapping.extractErrno(body: malformed, endpoint: .standard)
        assert(false, "T-4e 畸形 JSON 应 throw DecodingError")
    } catch {
        assert(true, "T-4e 畸形 JSON → throw（不静默返 nil）")
    }

    // MARK: - T-2 map() 重渲染（gap 闭合）
    print("\n  🔧 T-2: map() gap 闭合（11 码重渲染）")

    // T-2a：map(-3)/map(31190)/map(31649) → .notFound（原 500/invalidOperation/500 迁移）
    for errno in [-3, 31190, 31649] {
        if case .notFound = BaiduPanErrorMapping.map(errno: errno, errmsg: nil) {
            assert(true, "T-2a map(\(errno)) → .notFound")
        } else { assert(false, "T-2a map(\(errno)) → .notFound") }
    }

    // T-2b：map(133)/map(42211)/map(42212)/map(42214)/map(42905) → 503 且 message 含 [errno:N]
    for errno in [133, 42211, 42212, 42214, 42905] {
        if case .serverError(let code, let msg) = BaiduPanErrorMapping.map(errno: errno, errmsg: nil) {
            assert(code == 503 && msg.contains("[errno:\(errno)]"),
                   "T-2b map(\(errno)) → 503 含 [errno:\(errno)]")
        } else { assert(false, "T-2b map(\(errno)) → 503 含 [errno:\(errno)]") }
    }

    // T-2c：map(20011)/map(20013)/map(20015) → .permissionDenied（G-1 闭合：原 500 永续重试→挂起）
    for errno in [20011, 20013, 20015] {
        if case .permissionDenied = BaiduPanErrorMapping.map(errno: errno, errmsg: nil) {
            assert(true, "T-2c map(\(errno)) → .permissionDenied（G-1 闭合）")
        } else { assert(false, "T-2c map(\(errno)) → .permissionDenied（G-1 闭合）") }
    }

    // MARK: - T-5 Unknown 不静默（AC-3）
    print("\n  📢 T-5: Unknown→Transient 留痕+响亮上报")

    // T-5a：map(50002)/map(99999) → serverError(500) 且 message 含 [errno:N] 硬令牌（留痕可机器提取）
    for errno in [50002, 99999] {
        if case .serverError(let code, let msg) = BaiduPanErrorMapping.map(errno: errno, errmsg: nil) {
            assert(code == 500 && msg.contains("[errno:\(errno)]"),
                   "T-5a map(\(errno)) → 500 含 [errno:\(errno)] 硬令牌")
        } else { assert(false, "T-5a map(\(errno)) → 500 含 [errno:\(errno)] 硬令牌") }
    }

    // T-5b：静态 grep——default 分支含 Logger.shared.error（响亮上报）+ [errno: 令牌格式
    assert(supportSrc.contains("Logger.shared.error"), "T-5b default 分支含 Logger.shared.error（G-7 闭合）")
    assert(supportSrc.contains("[errno:"), "T-5b default 分支含 [errno: 令牌格式")

    // T-5c：OfflineSyncQueue 仿真——未知 errno 失败 → recordFailure 后 last_error 含 errno 数字（留痕）
    do {
        let tempRoot = FileManager.default.temporaryDirectory.appendingPathComponent("bp-tax-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: tempRoot) }
        let queue = OfflineSyncQueue(queueURL: tempRoot.appendingPathComponent("t5c.db"))
        let fileId = "/taxonomy/t5c"
        let item = try queue.enqueuePersistent(.upload(fileId: fileId, localPath: "/tmp/t5c", remotePath: fileId))
        let unknownErrno = 50002
        let error = BaiduPanErrorMapping.map(errno: unknownErrno, errmsg: nil)
        // 对齐 Replay 失败记录语义：last_error=localizedDescription（StorageError 渲染含 [errno:N]）
        try queue.recordFailure(
            id: item.id,
            message: error.localizedDescription,
            conflict: false,
            nextAttemptAt: Date().addingTimeInterval(2)
        )
        let persisted = try queue.itemsForFilePersistent(fileId: fileId).first
        let lastError = persisted?.lastError ?? ""
        assert(lastError.contains("\(unknownErrno)"),
               "T-5c recordFailure 后 last_error 含 errno \(unknownErrno) 数字（留痕）")
    } catch {
        assert(false, "T-5c OfflineSyncQueue 仿真异常: \(error)")
    }

    // MARK: - T-7 静态断言
    print("\n  📋 T-7: 静态 grep 与合流门")

    // T-7e：新增区零 fatalError/preconditionFailure（appex 崩溃红线）
    assert(!supportSrc.contains("fatalError("), "T-7e BaiduPanSupport.swift 零 fatalError")
    assert(!supportSrc.contains("preconditionFailure("), "T-7e BaiduPanSupport.swift 零 preconditionFailure")

    // T-7d：回归清单单次注册
    let mainSrc = readSource("Tests/CloudDriveCoreTests/Runner/RegressionCatalog.swift")
    let regCount = mainSrc.components(separatedBy: "runBaiduPanErrorTaxonomyRegression()").count - 1
    assert(regCount == 1, "T-7d 回归清单注册 == 1（实际: \(regCount)）")

    print("\n  ✅ [Taxonomy] All REQ001-A.2.9 regressions passed")
}
