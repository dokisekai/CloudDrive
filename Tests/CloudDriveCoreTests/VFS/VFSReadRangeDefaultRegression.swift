//
//  VFSReadRangeDefaultRegression.swift
//  CloudDriveTestsRunner
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  DEF-002: VFSProvider 默认 readRange(fileId:range:) 数值边界回归。
//  蓝本：DEF-002 分析 §6 测试点断言清单（方案 B FIX）。
//  覆盖：T-1 负数 lowerBound 不 trap / T-2 0...Int64.max 不 trap / T-3 (-1)...(Int64.max-1)
//  span 溢出第二型不 trap / T-4 正常切片 / T-5 空文件 / T-11 静态源码锚（fix 在位 + bug 模式缺席）
//  / T-12 expectedETag != nil 仍 throw .notSupported（fail-closed 保持）。
//  夹具：StubRangeOnlyProvider 仅 override downloadFile 写入受控字节，**不** override
//  readRange(fileId:range:) / readRange(fileId:range:expectedETag:) 以走 VFSProvider.swift 默认。
//  learnings #34：测试目录=Tests/CloudDriveCoreTests、入口=main.swift 双注册、runner=CloudDriveTestsRunner。
//

import Foundation
import CloudDriveContracts

// MARK: - Stub 夹具

/// 仅服务于默认 readRange 切片验证的 stub conformer。
/// 只 override `downloadFile(fileId:to:progress:)` 按 fileId 写入受控字节；
/// **故意不** override `readRange(fileId:range:)` 与 `readRange(fileId:range:expectedETag:)`，
/// 使二者落入 VFSProvider.swift extension 默认实现（本任务修复对象 + fail-closed 重载）。
private final class StubRangeOnlyProvider: VFSProvider {
    let vaultId = "stub-range-vault"
    let isEncrypted = false
    let rootId = "ROOT"
    // storageCapabilities / uploadFile(expectedETag) / downloadFile(expectedETag) /
    // copyItem(cachedContentOverride) / readRange(range) / readRange(range,expectedETag)
    // 均走协议 extension 默认——本夹具的核心就是让默认 readRange 被真正调用。

    /// 按 fileId 决定写入 destinationURL 的内容，供默认 readRange 全量下载再切片。
    /// - "ten": 10 字节 0x00..0x09（供 T-1/T-2/T-3/T-4 切片断言）
    /// - "empty": 0 字节（供 T-5 空文件断言）
    /// - 其它: 抛 notSupported（夹具仅服务范围读，不做目录/上传等）
    func downloadFile(fileId: String, to destinationURL: URL, progress: ((Double) -> Void)?) async throws {
        let payload: Data
        switch fileId {
        case "ten":
            payload = Data((0..<10).map { UInt8($0) })  // [0x00, 0x01, ..., 0x09]
        case "empty":
            payload = Data()
        default:
            throw StorageError.notSupported("StubRangeOnlyProvider only serves fileId 'ten'/'empty'")
        }
        try payload.write(to: destinationURL, options: .atomic)
    }

    // 其余协议要求方法 stub 为 .notSupported（夹具不参与目录/上传/移动等操作）。
    func getItem(id: String) throws -> VirtualFileItem? { throw StorageError.notSupported("stub getItem") }
    func listDirectory(directoryId: String, forceRefresh: Bool) async throws -> [VirtualFileItem] {
        throw StorageError.notSupported("stub listDirectory")
    }
    func createDirectory(name: String, parentId: String) async throws -> VirtualFileItem {
        throw StorageError.notSupported("stub createDirectory")
    }
    func uploadFile(localURL: URL, name: String, parentId: String) async throws -> VirtualFileItem {
        throw StorageError.notSupported("stub uploadFile")
    }
    func delete(itemId: String) async throws { throw StorageError.notSupported("stub delete") }
    func moveItem(itemId: String, newParentId: String, newName: String?) async throws -> VirtualFileItem {
        throw StorageError.notSupported("stub moveItem")
    }
    func copyItem(itemId: String, newParentId: String, newName: String?) async throws -> VirtualFileItem {
        throw StorageError.notSupported("stub copyItem")
    }
    func modifyFile(fileId: String, newContent: URL) async throws -> VirtualFileItem {
        throw StorageError.notSupported("stub modifyFile")
    }
    func invalidateDirectoryCache(directoryId: String?) {}
}

// MARK: - 回归入口（由 main.swift 双注册块调用）

/// DEF-002 默认 readRange 数值边界回归入口。
public func runVFSReadRangeDefaultRegression() async throws {
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🧪 Running DEF-002 VFS Default readRange Boundary Regressions")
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

    let stub = StubRangeOnlyProvider()
    let tenBytes = Data((0..<10).map { UInt8($0) })

    // ────────────────────────────────────────────────────────────────
    // T-1：range = (-1)...5 → 负数 lowerBound 不 trap，clamp 到 0 后读 6 字节 [0..5]
    //   修复前 L69 `UInt64(range.lowerBound)` = UInt64(-1) → 运行时 trap；
    //   修复后 clamp 前置：clampedLower=0，upper=5，span=6，返回字节 [0x00..0x05]。
    // ────────────────────────────────────────────────────────────────
    do {
        print("\n--- T-1: negative lowerBound (-1)...5 does not trap ---")
        let data = try await stub.readRange(fileId: "ten", range: (-1)...5)
        assert(data.count == 6, "T-1: (-1)...5 returns 6 bytes (clamped to 0...5), got \(data.count)")
        assert(data == tenBytes.prefix(6), "T-1: (-1)...5 returns bytes [0x00..0x05]")
    } catch {
        assert(false, "T-1: (-1)...5 threw unexpectedly: \(error)")
    }

    // ────────────────────────────────────────────────────────────────
    // T-2：range = 0...Int64.max → Int64.max+1 溢出不 trap，返回文件全部内容
    //   修复前 L71 `Int64.max - 0 + 1` 在 Int64 域溢出 trap；
    //   修复后 UInt64 域 wrapping：span=2^63，Int(clamping:)=Int.max，read 读至 EOF。
    // ────────────────────────────────────────────────────────────────
    do {
        print("\n--- T-2: 0...Int64.max does not trap (span overflow type 1) ---")
        let data = try await stub.readRange(fileId: "ten", range: 0...Int64.max)
        assert(data.count == 10, "T-2: 0...Int64.max returns full 10 bytes (clamped to EOF), got \(data.count)")
    } catch {
        assert(false, "T-2: 0...Int64.max threw unexpectedly: \(error)")
    }

    // ────────────────────────────────────────────────────────────────
    // T-3：range = (-1)...(Int64.max-1) → span 溢出第二型不 trap
    //   修复前 (Int64.max-1) - (-1) = Int64.max，+1 → trap；
    //   修复后 clamp 到 [0, Int64.max-1]，span=Int64.max，Int(clamping:) 读至 EOF。
    // ────────────────────────────────────────────────────────────────
    do {
        print("\n--- T-3: (-1)...(Int64.max-1) does not trap (span overflow type 2) ---")
        let data = try await stub.readRange(fileId: "ten", range: (-1)...(Int64.max - 1))
        assert(data.count == 10, "T-3: (-1)...(Int64.max-1) returns full 10 bytes, got \(data.count)")
    } catch {
        assert(false, "T-3: (-1)...(Int64.max-1) threw unexpectedly: \(error)")
    }

    // ────────────────────────────────────────────────────────────────
    // T-4：range = 2...5 读 10 字节文件 → 正常路径回归，返回字节 [0x02..0x05] 共 4 字节
    // ────────────────────────────────────────────────────────────────
    do {
        print("\n--- T-4: normal slice 2...5 returns bytes [0x02..0x05] ---")
        let data = try await stub.readRange(fileId: "ten", range: 2...5)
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
        let dataA = try await stub.readRange(fileId: "empty", range: 0...5)
        assert(dataA.isEmpty, "T-5a: empty file + 0...5 returns Data()")
        let dataB = try await stub.readRange(fileId: "empty", range: (-1)...Int64.max)
        assert(dataB.isEmpty, "T-5b: empty file + (-1)...Int64.max returns Data() (both defect boundaries)")
    } catch {
        assert(false, "T-5: empty file range read threw unexpectedly: \(error)")
    }

    // ────────────────────────────────────────────────────────────────
    // T-11：静态源码锚（fix 在位 + bug 模式缺席）
    //   用 #file 相对路径读 VFSProvider.swift 源文本（同 CryptomatorRandomAccessRegression
    //   §7.3 范式 L579-583），避免 @testable import 触发跨 target 依赖漂移（learnings #34/#55）。
    //   正向：fix 关键行在位（clamp 前置 / UInt64 域 span / Int(clamping:)）。
    //   负向：bug 模式缺席（裸 UInt64(range.lowerBound) / range.upperBound - range.lowerBound + 1）。
    //   源文件缺失→空串→正向 contains false / 负向 !contains true→响亮失败（防恒真）。
    // ────────────────────────────────────────────────────────────────
    do {
        print("\n--- T-11: static source anchors (fix present + bug patterns absent) ---")
        let testsDir = "Tests/CloudDriveCoreTests/VFS/VFSReadRangeDefaultRegression.swift"
        let providerPath = #file.replacingOccurrences(of: testsDir, with: "Sources/CloudDriveContracts/VFS/Protocols/VFSProvider.swift")
        guard let src = try? String(contentsOfFile: providerPath, encoding: .utf8) else { throw NSError(domain: "VFSReadRangeDefaultRegression", code: 1, userInfo: nil) }  // DEF-154

        // 正向：fix 在位（4 项）
        assert(src.contains("let clampedLower = Swift.max(0, range.lowerBound)"), "T-11a: VFSProvider.swift contains clamp-first 'let clampedLower = Swift.max(0, range.lowerBound)'")
        assert(src.contains("let start = UInt64(clampedLower)"), "T-11b: VFSProvider.swift contains safe conversion 'let start = UInt64(clampedLower)'")
        assert(src.contains("(upper &- start) &+ 1"), "T-11c: VFSProvider.swift contains UInt64-domain wrapping span '(upper &- start) &+ 1'")
        assert(src.contains("Int(clamping: span)"), "T-11d: VFSProvider.swift contains 'Int(clamping: span)'")

        // 负向：bug 模式缺席（2 项）——修复后源码不得再含裸陷阱式转换与非 wrapping +1
        assert(!src.contains("UInt64(range.lowerBound)"), "T-11e: VFSProvider.swift no longer contains bare 'UInt64(range.lowerBound)' (trap conversion removed)")
        assert(!src.contains("range.upperBound - range.lowerBound + 1"), "T-11f: VFSProvider.swift no longer contains non-wrapping 'range.upperBound - range.lowerBound + 1' (overflow removed)")
    }

    // ────────────────────────────────────────────────────────────────
    // T-12：readRange(fileId:range:expectedETag:) 默认对 expectedETag != nil 仍 throw .notSupported
    //   修订版绑定读（expectedETag != nil）永不触达缺陷路径（L56-59 先 throw），保持 fail-closed。
    //   子例 a: expectedETag != nil → throw .notSupported；子例 b: expectedETag == nil → 委托默认 readRange 正常返回。
    // ────────────────────────────────────────────────────────────────
    do {
        print("\n--- T-12: expectedETag != nil still throws .notSupported (fail-closed) ---")
        var threwNotSupported = false
        do {
            _ = try await stub.readRange(fileId: "ten", range: 0...5, expectedETag: "etag-DEF002")
        } catch StorageError.notSupported {
            threwNotSupported = true
        } catch {
            // 其它错误不算 fail-closed 保持
        }
        assert(threwNotSupported, "T-12a: readRange(range, expectedETag: non-nil) throws .notSupported (fail-closed preserved)")

        let delegated = try await stub.readRange(fileId: "ten", range: 0...5, expectedETag: nil)
        assert(delegated.count == 6, "T-12b: readRange(range, expectedETag: nil) delegates to default readRange (returns 6 bytes), got \(delegated.count)")
    } catch {
        assert(false, "T-12: expectedETag path threw unexpectedly: \(error)")
    }

    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    if failed == 0 {
        print("🎉 All DEF-002 VFS Default readRange Boundary Regressions PASSED (\(passed) passed)")
    } else {
        print("❌ DEF-002 VFS Default readRange Regressions FAILED (\(passed) passed, \(failed) failed)")
        throw NSError(domain: "VFSReadRangeDefaultRegression", code: 1, userInfo: nil)
    }
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
}
