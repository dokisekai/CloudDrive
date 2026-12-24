//
//  StorageClientDefaultsConditionalWriteRegression.swift
//  CloudDriveTestsRunner
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-076: StorageClient+Defaults 条件写族回归（红线·条件写）。
//  蓝本：DEF-076 工单 4 项修复（readRange 溢出 / copy 透传 expectedETag / TOCTOU / catch 吞错）。
//  覆盖：
//   T-1..T-5  downloadRange 边界不溢出（负数 lowerBound / Int64.max span / 正常切片 / 空文件）
//   T-6/T-7   copy(from:to:expectedETag:) 条件头透传（nil→createIfAbsent / non-nil→replace）
//   T-8       copy TOCTOU 移除——目标 exists 预检查缺席（仅检查源）
//   T-9       412 语义不动——copy 到已存在目标抛 412（向上抛供上层 fork）
//   T-10/T-11 静态源码锚（fix 在位 + bug 模式缺席 + catch 留痕）
//  夹具：StubConditionalWriteStorageClient 仅 override 原语方法 + uploadFile(mode:) 记录条件头，
//  **不** override copy/downloadRange 以走 StorageClient+Defaults.swift 默认实现（本任务修复对象）。
//  learnings #34：测试目录=Tests/CloudDriveCoreTests、入口=main.swift 双注册、runner=CloudDriveTestsRunner。
//

import Foundation
import CloudDriveContracts

// MARK: - Stub 夹具

/// 服务于默认条件写/范围读验证的 stub conformer。
/// 只 override 原语方法（listDirectory/downloadFile/uploadFile/exists/createDirectory/delete/move）
/// 与 uploadFile(mode:)（记录条件头）；**故意不** override copy/downloadRange，使二者落入
/// StorageClient+Defaults.swift extension 默认实现（本任务修复对象）。
private final class StubConditionalWriteStorageClient: StorageClient {
    /// files[path] = 内容（供 download/upload/exists）
    var files: [String: Data] = [:]
    /// 已创建目录集合
    var directories: Set<String> = []
    /// 最近一次 uploadFile(mode:) 调用的写入模式（条件头透传断言）
    var lastUploadMode: StorageWriteMode?
    /// exists(path:) 调用路径记录（TOCTOU 断言：copy 不应预检查目标）
    var existsPaths: [String] = []
    var realisticListing = false
    var revisions: [String: String] = [:]
    var primitiveDeletes: [String] = []
    var requiresETagForUpdate = false
    var requiresVersionedFileDelete = false
    var conditionalDeleteRevision: String?
    var conditionalDeleteCalls = 0

    // Model an endpoint advertising revision-aware writes but ignoring a DELETE condition.
    func delete(path: String, expectedETag: String?) async throws {
        conditionalDeleteCalls += 1
        conditionalDeleteRevision = expectedETag
        if requiresVersionedFileDelete {
            guard let expectedETag, revisions[path] == expectedETag else {
                throw StorageError.serverError(statusCode: 412, message: "Driver rejects unverified revision")
            }
        }
        try await delete(path: path)
    }

    func listDirectory(path: String) async throws -> [StorageResource] {
        // 仅目录可列举；文件路径抛 notFound（触发 copy 文件复制分支）
        guard directories.contains(path) else { throw StorageError.notFound }
        guard realisticListing else { return [] }
        let children = files.keys.filter { ($0 as NSString).deletingLastPathComponent == path }.map {
            StorageResource(path: $0, displayName: ($0 as NSString).lastPathComponent,
                            isDirectory: false, contentLength: Int64(files[$0]?.count ?? 0), etag: revisions[$0])
        }
        let folders = directories.filter { ($0 as NSString).deletingLastPathComponent == path && $0 != path }.map {
            StorageResource(path: $0, displayName: ($0 as NSString).lastPathComponent, isDirectory: true, contentLength: 0)
        }
        return children + folders
    }

    func downloadFile(path: String, to destinationURL: URL, progress: @escaping (Double) -> Void) async throws {
        guard let data = files[path] else { throw StorageError.notFound }
        try data.write(to: destinationURL, options: .atomic)
    }

    func uploadFile(localURL: URL, to remotePath: String, progress: @escaping (Double) -> Void) async throws {
        // 原始无条件上传（兜底，被 uploadFile(mode:) 默认的 forceOverwrite/createIfAbsent 兜底调用）
        files[remotePath] = try Data(contentsOf: localURL)
    }

    @discardableResult
    func uploadFile(localURL: URL, to remotePath: String, mode: StorageWriteMode, progress: @escaping (Double) -> Void) async throws -> String? {
        lastUploadMode = mode
        switch mode {
        case .createIfAbsent:
            if files[remotePath] != nil || directories.contains(remotePath) {
                throw StorageError.serverError(statusCode: 412, message: "Target already exists")
            }
        case .replace:
            // 模拟 If-Match 条件替换：目标不存在则 412（版本不匹配）
            guard files[remotePath] != nil || directories.contains(remotePath) else {
                throw StorageError.serverError(statusCode: 412, message: "Precondition Failed")
            }
        case .forceOverwrite:
            break
        }
        files[remotePath] = try Data(contentsOf: localURL)
        return nil
    }

    func createDirectory(path: String) async throws { directories.insert(path) }
    func delete(path: String) async throws { primitiveDeletes.append(path); files.removeValue(forKey: path); directories.remove(path) }
    func move(from sourcePath: String, to destinationPath: String) async throws {
        if let data = files.removeValue(forKey: sourcePath) { files[destinationPath] = data }
        if directories.remove(sourcePath) != nil { directories.insert(destinationPath) }
    }
    func exists(path: String) async throws -> Bool {
        existsPaths.append(path)
        return files[path] != nil || directories.contains(path)
    }
}

// MARK: - 回归入口（由 main.swift 双注册块调用）

/// DEF-076 StorageClient+Defaults 条件写族回归入口。
public func runStorageClientDefaultsConditionalWriteRegressionTests() async throws {
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🧪 Running DEF-076 StorageClient+Defaults Conditional Write Regressions")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    var passed = 0
    var failed = 0

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ PASS: \(name)")
            passed += 1
        } else {
            print("  ❌ FAIL: \(name)")
            failed += 1
        }
    }

    let stub = StubConditionalWriteStorageClient()
    let tenBytes = Data((0..<10).map { UInt8($0) })  // [0x00..0x09]

    // ────────────────────────────────────────────────────────────────
    // T-1：downloadRange = (-1)...5 → 负数 lowerBound 不 trap，clamp 到 0 后读 6 字节
    //   修复前 L19 `max(0, UInt64(range.lowerBound))` = `UInt64(-1)` 先 trap（max 来不及 clamp）；
    //   修复后 clamp 前置：clampedLower=0，upper=5，span=6，返回字节 [0x00..0x05]。
    // ────────────────────────────────────────────────────────────────
    do {
        print("\n--- T-1: negative lowerBound (-1)...5 does not trap ---")
        stub.files = ["ten": tenBytes]
        let data = try await stub.downloadRange(path: "ten", range: (-1)...5)
        assert(data.count == 6, "T-1: (-1)...5 returns 6 bytes (clamped to 0...5), got \(data.count)")
        assert(data == tenBytes.prefix(6), "T-1: (-1)...5 returns bytes [0x00..0x05]")
    } catch {
        assert(false, "T-1: (-1)...5 threw unexpectedly: \(error)")
    }

    // ────────────────────────────────────────────────────────────────
    // T-2：downloadRange = 0...Int64.max → span 溢出第一型不 trap，返回文件全部内容
    //   修复前 L21 `Int64.max - 0 + 1` 在 Int64 域溢出 trap；
    //   修复后 UInt64 域 wrapping：span=2^63，Int(clamping:)=Int.max，read 读至 EOF。
    // ────────────────────────────────────────────────────────────────
    do {
        print("\n--- T-2: 0...Int64.max does not trap (span overflow type 1) ---")
        stub.files = ["ten": tenBytes]
        let data = try await stub.downloadRange(path: "ten", range: 0...Int64.max)
        assert(data.count == 10, "T-2: 0...Int64.max returns full 10 bytes (clamped to EOF), got \(data.count)")
    } catch {
        assert(false, "T-2: 0...Int64.max threw unexpectedly: \(error)")
    }

    // ────────────────────────────────────────────────────────────────
    // T-3：downloadRange = (-1)...(Int64.max-1) → span 溢出第二型不 trap
    //   修复前 (Int64.max-1) - (-1) = Int64.max，+1 → trap；
    //   修复后 clamp 到 [0, Int64.max-1]，span=Int64.max，Int(clamping:) 读至 EOF。
    // ────────────────────────────────────────────────────────────────
    do {
        print("\n--- T-3: (-1)...(Int64.max-1) does not trap (span overflow type 2) ---")
        stub.files = ["ten": tenBytes]
        let data = try await stub.downloadRange(path: "ten", range: (-1)...(Int64.max - 1))
        assert(data.count == 10, "T-3: (-1)...(Int64.max-1) returns full 10 bytes, got \(data.count)")
    } catch {
        assert(false, "T-3: (-1)...(Int64.max-1) threw unexpectedly: \(error)")
    }

    // ────────────────────────────────────────────────────────────────
    // T-4：downloadRange = 2...5 读 10 字节文件 → 正常路径回归，返回字节 [0x02..0x05] 共 4 字节
    // ────────────────────────────────────────────────────────────────
    do {
        print("\n--- T-4: normal slice 2...5 returns bytes [0x02..0x05] ---")
        stub.files = ["ten": tenBytes]
        let data = try await stub.downloadRange(path: "ten", range: 2...5)
        assert(data.count == 4, "T-4: 2...5 returns 4 bytes, got \(data.count)")
        assert(data == Data([2, 3, 4, 5]), "T-4: 2...5 returns bytes [0x02..0x05]")
    } catch {
        assert(false, "T-4: 2...5 threw unexpectedly: \(error)")
    }

    // ────────────────────────────────────────────────────────────────
    // T-5：空文件 + 任意 range → 不 trap，返回 Data()
    //   子例 a: 0...5（常规范围）；子例 b: (-1)...Int64.max（双缺陷型边界）
    // ────────────────────────────────────────────────────────────────
    do {
        print("\n--- T-5: empty file + any range returns Data() without trap ---")
        stub.files = ["empty": Data()]
        let dataA = try await stub.downloadRange(path: "empty", range: 0...5)
        assert(dataA.isEmpty, "T-5a: empty file + 0...5 returns Data()")
        let dataB = try await stub.downloadRange(path: "empty", range: (-1)...Int64.max)
        assert(dataB.isEmpty, "T-5b: empty file + (-1)...Int64.max returns Data() (both defect boundaries)")
    } catch {
        assert(false, "T-5: empty file range read threw unexpectedly: \(error)")
    }

    // ────────────────────────────────────────────────────────────────
    // T-6：copy(from:to:expectedETag: nil) → 透传 .createIfAbsent（If-None-Match 新建语义）
    //   修复前 copy(from:to:expectedETag:) 静默丢弃 expectedETag，调用无模式 copy；
    //   修复后 expectedETag==nil 映射 .createIfAbsent，经 uploadFile(mode:) 可观测。
    // ────────────────────────────────────────────────────────────────
    do {
        print("\n--- T-6: copy(expectedETag: nil) passes .createIfAbsent mode ---")
        stub.files = ["src": Data([0xAA, 0xBB, 0xCC])]
        stub.lastUploadMode = nil
        stub.existsPaths.removeAll()
        _ = try await stub.copy(from: "src", to: "dst-create", expectedETag: nil)
        assert(stub.lastUploadMode == .createIfAbsent, "T-6: copy(expectedETag: nil) delegates .createIfAbsent (got \(String(describing: stub.lastUploadMode)))")
        assert(stub.files["dst-create"] == Data([0xAA, 0xBB, 0xCC]), "T-6: copy wrote source bytes to destination")
    } catch {
        assert(false, "T-6: copy(expectedETag: nil) threw unexpectedly: \(error)")
    }

    // ────────────────────────────────────────────────────────────────
    // T-7：copy(from:to:expectedETag: "etag-xyz") → 透传 .replace(expectedETag:)（If-Match 替换语义）
    //   修复前 expectedETag 被丢弃；修复后映射 .replace(expectedETag:)，条件头抵达 uploadFile(mode:)。
    //   预置目标已存在（replace 要求目标存在），否则 stub 抛 412。
    // ────────────────────────────────────────────────────────────────
    do {
        print("\n--- T-7: copy(expectedETag: \"etag-xyz\") passes .replace(expectedETag:) mode ---")
        stub.files = ["src": Data([0x01, 0x02]), "dst-replace": Data([0xFF])]
        stub.lastUploadMode = nil
        _ = try await stub.copy(from: "src", to: "dst-replace", expectedETag: "etag-xyz")
        assert(stub.lastUploadMode == .replace(expectedETag: "etag-xyz"), "T-7: copy(expectedETag: non-nil) delegates .replace(expectedETag:) (got \(String(describing: stub.lastUploadMode)))")
        assert(stub.files["dst-replace"] == Data([0x01, 0x02]), "T-7: copy overwrote destination with source bytes")
    } catch {
        assert(false, "T-7: copy(expectedETag: non-nil) threw unexpectedly: \(error)")
    }

    // ────────────────────────────────────────────────────────────────
    // T-8：copy 不预检查目标 exists（TOCTOU 移除）——仅检查源
    //   修复前 copy(from:to:) 先 `exists(destinationPath)` 预检查再写入（TOCTOU 窗口）；
    //   修复后移除目标预检查，存在性由 uploadFile(mode:) 条件写单一守卫。
    //   断言：T-6 的 copy 期间 existsPaths 含 "src"（源检查）但不含 "dst-create"（目标预检查缺席）。
    // ────────────────────────────────────────────────────────────────
    do {
        print("\n--- T-8: copy does not pre-check destination exists (TOCTOU removed) ---")
        stub.files = ["src2": Data([0x10, 0x20])]
        stub.existsPaths.removeAll()
        _ = try await stub.copy(from: "src2", to: "dst2")
        assert(stub.existsPaths.contains("src2"), "T-8a: copy checked source exists (src2)")
        assert(!stub.existsPaths.contains("dst2"), "T-8b: copy did NOT pre-check destination exists (dst2) — TOCTOU removed")
    } catch {
        assert(false, "T-8: copy threw unexpectedly: \(error)")
    }

    // ────────────────────────────────────────────────────────────────
    // T-9：copy 到已存在目标（expectedETag:nil → createIfAbsent）抛 412——412 语义不动
    //   修复后条件写守卫：createIfAbsent 检测目标已存在抛 412，向上抛供上层 fork 冲突副本。
    // ────────────────────────────────────────────────────────────────
    print("\n--- T-9: copy onto existing target throws 412 (412 semantics preserved) ---")
    stub.files = ["src3": Data([0x30]), "dst3": Data([0x99])]
    var threw412 = false
    do {
        _ = try await stub.copy(from: "src3", to: "dst3", expectedETag: nil)
    } catch StorageError.serverError(let code, _) {
        threw412 = (code == 412)
    } catch {
        // 非 412 不算语义保持（412 语义不动：仅 serverError(412) 计入）
    }
    assert(threw412, "T-9: copy onto existing target throws StorageError.serverError(412) (412 preserved for upper-layer fork)")

    // ────────────────────────────────────────────────────────────────
    // T-10：静态源码锚——fix 在位（溢出范式 + 条件头透传 + 条件写内核）
    //   用 #file 相对路径读 StorageClient+Defaults.swift 源文本（同 DEF-002 §T-11 范式）。
    // ────────────────────────────────────────────────────────────────
    do {
        print("\n--- T-10: static source anchors (fix patterns present) ---")
        let testsDir = "Tests/CloudDriveCoreTests/Storage/StorageClientDefaultsConditionalWriteRegression.swift"
        let defaultsPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveContracts/Storage/StorageClient+Defaults.swift")
        guard let src = try? String(contentsOfFile: defaultsPath, encoding: .utf8) else { throw NSError(domain: "StorageClientDefaultsConditionalWriteRegression", code: 1, userInfo: nil) }  // DEF-154

        // 溢出修复（DEF-002 范式复用）
        assert(src.contains("let clampedLower = Swift.max(0, range.lowerBound)"), "T-10a: clamp-first 'let clampedLower = Swift.max(0, range.lowerBound)' present")
        assert(src.contains("let start = UInt64(clampedLower)"), "T-10b: safe conversion 'let start = UInt64(clampedLower)' present")
        assert(src.contains("(upper &- start) &+ 1"), "T-10c: UInt64-domain wrapping span '(upper &- start) &+ 1' present")
        assert(src.contains("Int(clamping: span)"), "T-10d: 'Int(clamping: span)' present")

        // 条件头透传（copy 不再丢弃 expectedETag）
        assert(src.contains("expectedETag.map { .replace(expectedETag: $0) } ?? .createIfAbsent"), "T-10e: expectedETag→writeMode mapping present (pass-through)")
        assert(src.contains("destinationWriteMode: StorageWriteMode"), "T-10f: mode-aware copy kernel present")

        // ────────────────────────────────────────────────────────────────
        // T-11：静态源码锚——bug 模式缺席 + catch 留痕
        // ────────────────────────────────────────────────────────────────
        print("\n--- T-11: static source anchors (bug patterns absent + error logging) ---")
        // 负向：溢出 bug 模式缺席
        assert(!src.contains("UInt64(range.lowerBound)"), "T-11a: bare 'UInt64(range.lowerBound)' trap conversion removed")
        assert(!src.contains("range.upperBound - range.lowerBound + 1"), "T-11b: non-wrapping 'range.upperBound - range.lowerBound + 1' overflow removed")
        // 负向：copy 目标 exists 预检查（TOCTOU）缺席
        assert(!src.contains("if try await exists(path: destinationPath)"), "T-11c: destination exists pre-check (TOCTOU) removed from copy")
        // 负向：旧 catch 空 swallow 注释缺席
        assert(!src.contains("// 非目录或无法列举，按单文件下载上传处理"), "T-11d: old empty-catch comment removed")
        // 正向：catch 留痕（Logger.error）
        assert(src.contains("storageDefaultsLogger.error"), "T-11e: catch block logs via storageDefaultsLogger.error (no silent swallow)")
        // 正向：不 rethrow 理由注释在位
        assert(src.contains("不 rethrow"), "T-11f: catch block documents no-rethrow rationale")
    }

    // T-12: common single-writer delete requires no lock, conditional
    // delete override, MOVE, or other provider-specific capability.
    let crud = StubConditionalWriteStorageClient()
    crud.realisticListing = true
    crud.directories = ["/vault", "/vault/nonempty", "/vault/empty"]
    crud.files = ["/vault/changed": Data([1]), "/vault/plain": Data([2]), "/vault/nonempty/keep": Data([3])]
    crud.revisions = ["/vault/changed": "\"new\""]
    do {
        try await StorageContentVerification.deleteSingleWriterResource(storage: crud, path: "/vault/changed",
                                                                          expectedETag: "\"old\"", isDirectory: false)
        assert(false, "T-12a: observed changed revision must not be deleted")
    } catch StorageError.serverError(let code, _) {
        assert(code == 412 && crud.files["/vault/changed"] != nil && crud.primitiveDeletes.isEmpty,
               "T-12a: stale revision is preserved without any DELETE")
    }
    try await StorageContentVerification.deleteSingleWriterResource(storage: crud, path: "/vault/plain",
                                                                      expectedETag: nil, isDirectory: false)
    assert(crud.files["/vault/plain"] == nil && crud.primitiveDeletes == ["/vault/plain"],
           "T-12b: a CRUD-only backend can delete without an ETag or conditional operation")
    do {
        try await StorageContentVerification.deleteSingleWriterResource(storage: crud, path: "/vault/nonempty",
                                                                          expectedETag: nil, isDirectory: true)
        assert(false, "T-12c: nonempty collection must be retained")
    } catch {
        assert(crud.files["/vault/nonempty/keep"] != nil && !crud.primitiveDeletes.contains("/vault/nonempty"),
               "T-12c: nonempty collection remains intact")
    }
    try await StorageContentVerification.deleteSingleWriterResource(storage: crud, path: "/vault/empty",
                                                                      expectedETag: nil, isDirectory: true)
    assert(!crud.directories.contains("/vault/empty") && crud.primitiveDeletes.last == "/vault/empty",
           "T-12d: proved empty collection uses the same basic deletion primitive")
    // T-13: version-aware update capability does not prove conditional DELETE.
    let advertised = StubConditionalWriteStorageClient()
    advertised.requiresETagForUpdate = true
    advertised.realisticListing = true
    advertised.directories = ["/vault"]
    advertised.files = ["/vault/replaced": Data([9]), "/vault/current": Data([8])]
    advertised.revisions = ["/vault/replaced": "\"new\"", "/vault/current": "\"same\""]
    do {
        try await StorageContentVerification.deleteSingleWriterResource(storage: advertised, path: "/vault/replaced",
                                                                          expectedETag: "\"old\"", isDirectory: false)
        assert(false, "T-13a: changed revision must never dispatch DELETE on an advertised version-aware backend")
    } catch StorageError.serverError(let code, let message) {
        assert(code == 412 && message == "Accepted deletion revision changed" &&
               advertised.files["/vault/replaced"] == Data([9]) &&
               advertised.primitiveDeletes.isEmpty && advertised.conditionalDeleteCalls == 0,
               "T-13a: actual revision mismatch keeps newer bytes and uses no DELETE")
    } catch {
        assert(false, "T-13a: unexpected conflict error: \(error)")
    }
    try await StorageContentVerification.deleteSingleWriterResource(storage: advertised, path: "/vault/current",
                                                                      expectedETag: "\"same\"", isDirectory: false)
    assert(advertised.files["/vault/current"] == nil && advertised.primitiveDeletes == ["/vault/current"] &&
           advertised.conditionalDeleteCalls == 0,
           "T-13b: unchanged version uses verified basic DELETE even if provider advertises conditions")
    // T-14: a driver explicitly requiring a revision must receive the
    // accepted file revision, not a fresh observation or a basic DELETE.
    let versioned = StubConditionalWriteStorageClient()
    versioned.realisticListing = true
    versioned.requiresVersionedFileDelete = true
    versioned.directories = ["/vault", "/vault/empty"]
    versioned.files = ["/vault/current": Data([8]), "/vault/other": Data([9])]
    versioned.revisions = ["/vault/current": "\"same\"", "/vault/other": "\"new\""]
    for revision in [nil, "\"old\""] as [String?] {
        do {
            try await StorageContentVerification.deleteSingleWriterResource(storage: versioned, path: "/vault/other",
                expectedETag: revision, isDirectory: false)
            assert(false, "T-14a: missing or stale revision must reject")
        } catch StorageError.serverError(let code, _) {
            assert(code == 412 && versioned.conditionalDeleteCalls == 0 && versioned.primitiveDeletes.isEmpty &&
                   versioned.files["/vault/other"] == Data([9]), "T-14a: no write on missing or stale revision")
        }
    }
    try await StorageContentVerification.deleteSingleWriterResource(storage: versioned, path: "/vault/current",
        expectedETag: "\"same\"", isDirectory: false)
    assert(versioned.conditionalDeleteCalls == 1 && versioned.conditionalDeleteRevision == "\"same\"" &&
           versioned.files["/vault/current"] == nil, "T-14b: explicit versioned driver gets exact accepted revision")
    try await StorageContentVerification.deleteSingleWriterResource(storage: versioned, path: "/vault/current",
        expectedETag: "\"same\"", isDirectory: false)
    assert(versioned.conditionalDeleteCalls == 1, "T-14c: verified absence never repeats DELETE")
    try await StorageContentVerification.deleteSingleWriterResource(storage: versioned, path: "/vault/empty",
        expectedETag: nil, isDirectory: true)
    assert(versioned.conditionalDeleteCalls == 1 && !versioned.directories.contains("/vault/empty"),
           "T-14d: proved empty collection still uses the basic primitive")
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    if failed == 0 {
        print("🎉 All DEF-076 StorageClient+Defaults Conditional Write Regressions PASSED (\(passed) passed)")
    } else {
        print("❌ DEF-076 StorageClient+Defaults Conditional Write Regressions FAILED (\(passed) passed, \(failed) failed)")
        throw NSError(domain: "StorageClientDefaultsConditionalWriteRegression", code: 1, userInfo: nil)
    }
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
}
