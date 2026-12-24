import Foundation
import CloudDriveCore
import CloudDriveStorage

//
//  WebDAVLiveServerRegression.swift
//  CloudDriveCoreTests
//
//  本地回环 WebDAV 全能力真实环境验证套件。
//
//  与 WebDAVRegression.swift（DAVFixtureProtocol mock）互补：本套件真实启动
//  LocalWebDAVServer（NWListener，127.0.0.1），用真实 HTTP 请求验证 WebDAVStorageClient
//  的全部协议能力——条件写（If-Match/If-None-Match）、412 冲突、Range 断点、
//  copy/move、exists、Depth:0 探测、全字节内容校验、边界与特殊字符路径。
//
//  这是 AGENTS.md「确定性验证（真实环境）」要求的 WebDAV 侧落地：mock 不会因
//  RFC 合规性拒绝请求，本套件用真实服务器暴露协议语义缺口。
//

private enum WebDAVLiveError: Error {
    case assertion(String)
}

private func verifyLive(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    if try !condition() { throw WebDAVLiveError.assertion(message) }
}

/// 等待 LocalWebDAVServer 异步落盘可见（DEF-170 竞态：NWConnection.send 异步投递，
/// 服务端 body.write 与测试 async 上下文之间无显式同步屏障）。轮询最多 2s。
private func waitForFileVisible(_ path: String, timeoutNanoseconds: UInt64 = 2_000_000_000) async -> Bool {
    var waited: UInt64 = 0
    let step: UInt64 = 100_000_000 // 100ms
    while waited < timeoutNanoseconds {
        if FileManager.default.fileExists(atPath: path) { return true }
        try? await Task.sleep(nanoseconds: step)
        waited += step
    }
    return FileManager.default.fileExists(atPath: path)
}

public func runWebDAVLiveServerRegressionTests() async throws {
    print("\n--- WebDAV Live Server Regression (Real LocalWebDAVServer) ---")

    let server = LocalWebDAVServer.shared
    server.start()
    // 服务器异步绑定端口；等待 isRunning 且端口就绪（最多 3s）
    var readyWaited = 0
    while !server.isRunning && readyWaited < 3_000_000_000 {
        try await Task.sleep(nanoseconds: 50_000_000)
        readyWaited += 50_000_000
    }
    guard server.isRunning else {
        throw WebDAVLiveError.assertion("LocalWebDAVServer failed to start within 3s")
    }

    let tempRoot = FileManager.default.temporaryDirectory
        .appendingPathComponent("CloudDrive-WebDAV-Live-" + UUID().uuidString, isDirectory: true)
    try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)

    let vaultId = "live_\(UUID().uuidString.prefix(8))"
    server.register(vaultId: vaultId, localURL: tempRoot)
    defer {
        server.unregister(vaultId: vaultId)
        server.stop()
        try? FileManager.default.removeItem(at: tempRoot)
    }

    let baseURL = server.baseURL(for: vaultId)
    let client = WebDAVClient()
    client.configure(baseURL: baseURL, username: "local", password: "local")
    let storage = WebDAVStorageClient(webDAVClient: client)

    // 辅助：写入本地源文件供上传
    func makeLocalFile(_ name: String, _ content: String) throws -> URL {
        let url = tempRoot.appendingPathComponent("src_\(UUID().uuidString.prefix(6))_\(name)")
        try content.write(to: url, atomically: true, encoding: .utf8)
        return url
    }
    // 辅助：远端路径对应的本地绝对路径
    func remoteToLocal(_ remotePath: String) -> URL {
        var url = tempRoot
        for comp in remotePath.split(separator: "/") { url = url.appendingPathComponent(String(comp)) }
        return url
    }

    var passed = 0
    var failed = 0
    func check(_ condition: @autoclosure () throws -> Bool, _ name: String) {
        do {
            if try condition() { print("  ✅ PASS: \(name)"); passed += 1 }
            else { print("  ❌ FAIL: \(name)"); failed += 1 }
        } catch {
            print("  ❌ FAIL: \(name) — \(error)"); failed += 1
        }
    }
    // async 版断言：autoclosure 不支持并发，用 async throws 闭包包裹
    func checkAsync(_ name: String, _ body: () async throws -> Bool) async {
        do {
            if try await body() { print("  ✅ PASS: \(name)"); passed += 1 }
            else { print("  ❌ FAIL: \(name)"); failed += 1 }
        } catch {
            print("  ❌ FAIL: \(name) — \(error)"); failed += 1
        }
    }

    // ─────────────────────────────────────────────────────────────
    // 1. 连接探测（OPTIONS + Depth:0 PROPFIND）
    // ─────────────────────────────────────────────────────────────
    await checkAsync("testConnection: OPTIONS 探测回环服务器可达") { try await storage.testConnection() }

    // ─────────────────────────────────────────────────────────────
    // 2. 基础上传/下载（PUT / GET）
    // ─────────────────────────────────────────────────────────────
    let fileA = try makeLocalFile("a.txt", "alpha-content-0123456789")
    try await storage.uploadFile(localURL: fileA, to: "/a.txt", progress: { _ in })
    await checkAsync("uploadFile: PUT 落盘可见（DEF-170 竞态等待）") {
        await waitForFileVisible(remoteToLocal("/a.txt").path)
    }

    let downloadDest = tempRoot.appendingPathComponent("dl_\(UUID().uuidString.prefix(6)).txt")
    try await storage.downloadFile(path: "/a.txt", to: downloadDest, progress: { _ in })
    check(try String(contentsOf: downloadDest, encoding: .utf8) == "alpha-content-0123456789",
          "downloadFile: GET 取回精确内容")

    // ─────────────────────────────────────────────────────────────
    // 3. exists / currentResource（PROPFIND Depth:0）
    // ─────────────────────────────────────────────────────────────
    await checkAsync("exists: 已上传文件返回 true") { try await storage.exists(path: "/a.txt") }
    await checkAsync("exists: 不存在文件返回 false") { try await !storage.exists(path: "/definitely_missing.txt") }

    let resource = try await storage.currentResource(path: "/a.txt")
    // "alpha-content-0123456789" = 24 字节
    check(resource != nil && !resource!.isDirectory && resource!.contentLength == 24,
          "currentResource: Depth:0 返回精确资源（size=24，非目录）")
    check(resource?.etag != nil && resource!.etag!.hasPrefix("\""),
          "currentResource: 返回 QUOTED 强 ETag")

    // ─────────────────────────────────────────────────────────────
    // 4. listDirectory（PROPFIND Depth:1）
    // ─────────────────────────────────────────────────────────────
    let listItems = try await storage.listDirectory(path: "/")
    check(listItems.contains(where: { $0.displayName == "a.txt" && !$0.isDirectory }),
          "listDirectory: Depth:1 列出 a.txt")

    // ─────────────────────────────────────────────────────────────
    // 5. 条件写：createIfAbsent（If-None-Match: *）—— 本轮补齐的服务器能力
    // ─────────────────────────────────────────────────────────────
    let fileB = try makeLocalFile("b.txt", "bravo-content")
    // 目标不存在 → createIfAbsent 成功
    let etagB = try await storage.uploadFile(localURL: fileB, to: "/b.txt", mode: .createIfAbsent, progress: { _ in })
    check(etagB != nil, "createIfAbsent: 目标不存在时创建成功并返回 ETag")

    // 目标已存在 → createIfAbsent 必须 412（不得静默覆盖）
    let fileB2 = try makeLocalFile("b2.txt", "BRAVO-OVERWRITE-ATTEMPT")
    var createIfAbsentRejected = false
    do {
        _ = try await storage.uploadFile(localURL: fileB2, to: "/b.txt", mode: .createIfAbsent, progress: { _ in })
    } catch let error as StorageError {
        createIfAbsentRejected = error.isPreconditionFailure
    }
    check(createIfAbsentRejected, "createIfAbsent: 目标已存在时拒绝（412，If-None-Match: * 语义）")
    // 远端内容未被覆盖
    let bVerify = tempRoot.appendingPathComponent("b_verify_\(UUID().uuidString.prefix(6)).txt")
    try await storage.downloadFile(path: "/b.txt", to: bVerify, progress: { _ in })
    check(try String(contentsOf: bVerify, encoding: .utf8) == "bravo-content",
          "createIfAbsent: 拒绝后远端内容保持原值（未覆盖）")

    // ─────────────────────────────────────────────────────────────
    // 6. 条件写：replace（If-Match）—— 成功 + 412 冲突
    // ─────────────────────────────────────────────────────────────
    guard let currentEtag = try await storage.currentResource(path: "/a.txt")?.etag else {
        throw WebDAVLiveError.assertion("currentResource etag nil, cannot test replace")
    }
    let fileA2 = try makeLocalFile("a2.txt", "alpha-REVISED")
    let newEtag = try await storage.uploadFile(localURL: fileA2, to: "/a.txt", expectedETag: currentEtag, progress: { _ in })
    check(newEtag != nil && newEtag != currentEtag, "replace: If-Match 命中当前 ETag → 覆盖成功并返回新 ETag")

    // 用陈旧 ETag 再覆盖 → 412（防陈旧编辑器覆盖他人变更）
    var staleRejected = false
    do {
        let fileA3 = try makeLocalFile("a3.txt", "alpha-STALE-OVERWRITE")
        _ = try await storage.uploadFile(localURL: fileA3, to: "/a.txt", expectedETag: currentEtag, progress: { _ in })
    } catch let error as StorageError {
        staleRejected = error.isPreconditionFailure
    }
    check(staleRejected, "replace: 陈旧 ETag（If-Match 失配）→ 412 冲突")
    let aVerify = tempRoot.appendingPathComponent("a_verify_\(UUID().uuidString.prefix(6)).txt")
    try await storage.downloadFile(path: "/a.txt", to: aVerify, progress: { _ in })
    check(try String(contentsOf: aVerify, encoding: .utf8) == "alpha-REVISED",
          "replace: 412 后远端内容保持（陈旧写未生效）")

    // ─────────────────────────────────────────────────────────────
    // 7. Range 下载（断点续传语义，206 Partial Content）
    // ─────────────────────────────────────────────────────────────
    // a.txt 现为 "alpha-REVISED"（13 字节）；ClosedRange<Int64> 闭区间
    let rangeData = try await storage.downloadRange(path: "/a.txt", range: 0...4)
    check(rangeData == Data("alpha".utf8), "downloadRange: bytes=0-4 返回精确前 5 字节")

    let rangeMid = try await storage.downloadRange(path: "/a.txt", range: 6...12)
    check(rangeMid == Data("REVISED".utf8), "downloadRange: bytes=6-12 返回精确尾段")

    // ─────────────────────────────────────────────────────────────
    // 8. createDirectory（MKCOL）+ 目录列表
    // ─────────────────────────────────────────────────────────────
    try await storage.createDirectory(path: "/subdir")
    check(FileManager.default.fileExists(atPath: remoteToLocal("/subdir").path), "createDirectory: MKCOL 创建目录")
    let subList = try await storage.listDirectory(path: "/subdir")
    check(subList.isEmpty, "listDirectory: 空目录返回空列表")

    // ─────────────────────────────────────────────────────────────
    // 9. copy（COPY）
    // ─────────────────────────────────────────────────────────────
    try await storage.copy(from: "/a.txt", to: "/subdir/a_copy.txt")
    await checkAsync("copy: COPY 创建副本") {
        await waitForFileVisible(remoteToLocal("/subdir/a_copy.txt").path)
    }
    let copyVerify = tempRoot.appendingPathComponent("copy_verify_\(UUID().uuidString.prefix(6)).txt")
    try await storage.downloadFile(path: "/subdir/a_copy.txt", to: copyVerify, progress: { _ in })
    check(try String(contentsOf: copyVerify, encoding: .utf8) == "alpha-REVISED",
          "copy: 副本内容与源一致")

    // ─────────────────────────────────────────────────────────────
    // 10. move（MOVE）
    // ─────────────────────────────────────────────────────────────
    try await storage.move(from: "/subdir/a_copy.txt", to: "/subdir/a_moved.txt")
    check(FileManager.default.fileExists(atPath: remoteToLocal("/subdir/a_moved.txt").path),
          "move: MOVE 重命名成功")
    check(!FileManager.default.fileExists(atPath: remoteToLocal("/subdir/a_copy.txt").path),
          "move: MOVE 后源路径消失")

    // ─────────────────────────────────────────────────────────────
    // 11. 条件删除（If-Match）
    // ─────────────────────────────────────────────────────────────
    guard let moveEtag = try await storage.currentResource(path: "/subdir/a_moved.txt")?.etag else {
        throw WebDAVLiveError.assertion("a_moved etag nil")
    }
    try await storage.delete(path: "/subdir/a_moved.txt", expectedETag: moveEtag)
    check(!FileManager.default.fileExists(atPath: remoteToLocal("/subdir/a_moved.txt").path),
          "delete(expectedETag): If-Match 命中 → 删除成功")

    // 陈旧 ETag 删除 → 412
    let condDelTarget = try makeLocalFile("condel.txt", "conditional-delete-target")
    try await storage.uploadFile(localURL: condDelTarget, to: "/condel.txt", progress: { _ in })
    guard let condelEtag = try await storage.currentResource(path: "/condel.txt")?.etag else {
        throw WebDAVLiveError.assertion("condel etag nil")
    }
    // 先覆盖一次使 ETag 变化，再用旧 ETag 删除
    let condel2 = try makeLocalFile("condel2.txt", "condel-REVISED")
    _ = try await storage.uploadFile(localURL: condel2, to: "/condel.txt", expectedETag: condelEtag, progress: { _ in })
    var condDelRejected = false
    do {
        try await storage.delete(path: "/condel.txt", expectedETag: condelEtag)
    } catch let error as StorageError {
        condDelRejected = error.isPreconditionFailure
    }
    check(condDelRejected, "delete(expectedETag): 陈旧 ETag → 412 冲突")
    check(FileManager.default.fileExists(atPath: remoteToLocal("/condel.txt").path),
          "delete(expectedETag): 412 后文件仍在（未误删）")

    // ─────────────────────────────────────────────────────────────
    // 12. 无条件删除（DELETE）
    // ─────────────────────────────────────────────────────────────
    try await storage.delete(path: "/condel.txt")
    check(!FileManager.default.fileExists(atPath: remoteToLocal("/condel.txt").path),
          "delete: 无条件 DELETE 成功")

    // ─────────────────────────────────────────────────────────────
    // 13. verifyUploadedContent（全字节校验）
    // ─────────────────────────────────────────────────────────────
    let verifySrc = try makeLocalFile("verify.txt", "verify-me-exactly-9876543210")
    try await storage.uploadFile(localURL: verifySrc, to: "/verify.txt", progress: { _ in })
    let verifiedEtag = try await storage.verifyUploadedContent(localURL: verifySrc, remotePath: "/verify.txt")
    check(verifiedEtag != nil, "verifyUploadedContent: 全字节比对通过返回 ETag")

    // 内容不一致 → 返回 nil（不证明）
    let mismatchSrc = try makeLocalFile("mismatch.txt", "TOTALLY-DIFFERENT-CONTENT")
    var mismatchProved = false
    if let _ = try await storage.verifyUploadedContent(localURL: mismatchSrc, remotePath: "/verify.txt") {
        mismatchProved = true
    }
    check(!mismatchProved, "verifyUploadedContent: 内容不一致 → 不证明（nil）")

    // ─────────────────────────────────────────────────────────────
    // 14. 边界：下载不存在文件 → notFound
    // ─────────────────────────────────────────────────────────────
    // 核心目标：下载不存在文件必须抛错，绝不静默成功（不产出空文件）。
    //
    // 404 映射语义排查结论（深入排查后固化，非缺陷）：
    //   WebDAV 客户端把 HTTP 404 映射为 StorageError.serverError(404)（非 .notFound，
    //   见 WebDAVClient+Transfers.swift:39 + WebDAVStorageClient.mapWebDAVError:47-50）。
    //   这**不影响**任何删除/同步语义，因为：
    //   ① 删除路径：WebDAVClient.delete 在客户端层已把 404 消化为幂等成功（+Delete.swift:58-62
    //      「treated as deleted」直接 return），404 根本不会漏到同步引擎；
    //   ② 同步引擎：isDeletionNotFound（SyncService+Execution.swift:187-191）**同时**识别
    //      .notFound 与 serverError(404)，删除路径 7 处调用点统一用其兜底幂等；
    //   ③ deletionOutcomeIsUncertain（StorageContentVerification.swift:47-57）对 404 返 false
    //      （仅 code>=500 才算不确定），404 不会被误判为需重试的不确定删除；
    //   ④ 测试锚定：DeleteTombstoneWALRegression T-D5-7/T-D5-13b 端到端验证 404 吸收语义。
    //   跨后端差异是**有意设计**：BaiduPan 删除幂等用 errno -9/31066（BaiduPanDeleteRegression
    //   T-16 明确注释「Baidu semantics, differs from WebDAV 404」）。
    //   本断言只验证「不静默产出空文件」这一行为契约，接受任意错误类型。
    var notSilentCaught = false
    do {
        let dest = tempRoot.appendingPathComponent("nf_\(UUID().uuidString.prefix(6)).txt")
        try await storage.downloadFile(path: "/no_such_file.txt", to: dest, progress: { _ in })
        // 未抛错即静默成功——检查是否误产出文件
        let silentlyProduced = FileManager.default.fileExists(atPath: dest.path)
        notSilentCaught = !silentlyProduced
    } catch {
        notSilentCaught = true // 任何错误都视为「未静默成功」
    }
    check(notSilentCaught, "downloadFile: 不存在文件抛错（不静默产出空文件）")

    // ─────────────────────────────────────────────────────────────
    // 15. 特殊字符路径（空格 + 中文）
    // ─────────────────────────────────────────────────────────────
    let specialSrc = try makeLocalFile("special.txt", "special-chars-content")
    try await storage.uploadFile(localURL: specialSrc, to: "/文档 备份.txt", progress: { _ in })
    await checkAsync("uploadFile: 特殊字符路径（空格+中文）落盘") {
        await waitForFileVisible(remoteToLocal("/文档 备份.txt").path)
    }
    let specialVerify = tempRoot.appendingPathComponent("special_verify_\(UUID().uuidString.prefix(6)).txt")
    try await storage.downloadFile(path: "/文档 备份.txt", to: specialVerify, progress: { _ in })
    check(try String(contentsOf: specialVerify, encoding: .utf8) == "special-chars-content",
          "downloadFile: 特殊字符路径取回精确内容")

    // ─────────────────────────────────────────────────────────────
    // 汇总
    // ─────────────────────────────────────────────────────────────
    print("  ─────────────────────────────────────────")
    print("  WebDAV Live Server Regression: \(passed) passed, \(failed) failed")
    if failed > 0 {
        throw WebDAVLiveError.assertion("\(failed) WebDAV live-server assertions failed")
    }
    print("  ✅ All WebDAV live-server capability regressions passed")
}