//
//  BaiduPanMoveRenameRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-A.2.4「移动/重命名」回归测试套件（AD-40：测试硬化，生产代码零改动）
//
//  锁定 BaiduPanAPIClient.fileManager(opera:"move"/"rename") 契约 + StorageClient move 三层链：
//  - async=0 / opera=move·rename / ondup=fail 三参数逐字断言（AC 核心）
//  - 顶层 errno=0 + 子项 errno≠0 必抛错（AC 核心负向：不静默成功，对齐 WebDAV 207 陷阱）
//  - 子项失败 .serverError 路径含 [path] 上下文（L624/L630 拼接）
//  - 顶层 errno≠0 必抛错（throwIfFailed 正向）
//  - moveWithRevision 返回非 nil 合成 ETag（元数据一致·currentETag 后移合成 D-01）
//  - 远端路径变更生效（move 跨目录 / rename 同目录改名）
//  - expectedETag 不匹配抛 412（条件写前置校验，move 不执行）
//  - 既有正向套件不回归（Gap-3 guard 已落地 + 正常 info:[{errno:0}] 路径不误伤）
//
//  夹具复用（AD-29 R-2，同 target internal 直接引用，同 CopyRegression 先例）：
//  - MockBaiduPanURLProtocol（BaiduPanRegression.swift L24，final class 同 target 可见）
//  - makeMockSession() 本地 private 副本（BaiduPanRegression.swift L78 同名助手跨文件不可见）
//
//  AD-40 R-1β：自带 mini-mock（MoveRenameMock），仅 move/rename 两 opera 请求捕获 + vfs 路径迁移 +
//  可注入 filemanager 响应（success / 子项失败 / 顶层失败）+ search(meta) 项注入。
//  R-2α：currentETag try? 优雅降级不改（契约稳定）；R-3α：Gap-3 注释前提已灭失不加；
//  R-4α：同步引擎 move 不联动（C.4.3 车道）；R-5α：批量 move 不支持（单条目语义完备）。
//

import Foundation
import CloudDriveContracts
import CloudDriveCore
import CloudDriveStorage
import CloudDrivePersistence

private struct MoveRenameTestFailure: Error, CustomStringConvertible {
    let description: String
}

// 本文件 private 副本：BaiduPanRegression.swift L78 同名助手为 private 文件私有、跨文件不可见
//（AD-29 R-2「internal 直接引用」假设经 ListPagination/Copy 套件证伪；chief 合并调和就地补齐）
private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - 请求解析小工具（同 CopyRegression 先例，文件私有）

private func bodyParams(of request: URLRequest) -> [String: String] {
    let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
    var params: [String: String] = [:]
    for pair in bodyStr.components(separatedBy: "&") {
        let kv = pair.components(separatedBy: "=")
        if kv.count == 2 {
            params[kv[0]] = kv[1].removingPercentEncoding ?? kv[1]
        }
    }
    return params
}

private func queryParam(of url: String, name: String) -> String {
    guard let comp = URLComponents(string: url),
          let v = comp.queryItems?.first(where: { $0.name == name })?.value else { return "" }
    return v
}

// MARK: - Mini-mock（仅 move/rename 两 opera，AD-40 R-1β）

/// 精简 mock：维护 vfs 路径集合 + 捕获 filemanager 请求参数 + 可注入响应模式 + search(meta) 项注入。
/// 不处理 create/upload/download/list/delete 等其它 opera（AD-40 R-1β：仅 move/rename）。
private final class MoveRenameMock: @unchecked Sendable {
    /// vfs 路径集合（仅跟踪存在性/迁移，不跟踪内容）
    var vfs: Set<String> = []
    /// 最近一次 filemanager 请求捕获（opera 在 URL query，async/ondup/filelist 在 body）
    var capturedOpera: String = ""
    var capturedBody: [String: String] = [:]
    var filemanagerHits = 0
    var searchHits = 0
    let lock = NSLock()

    /// filemanager 响应模式注入
    enum FMResponse {
        case success                                              // 顶层 errno=0 + info:[{errno:0}]
        case itemFail(errno: Int, path: String)                   // 顶层 errno=0 + 子项 errno≠0
        case topFail(errno: Int, errmsg: String)                  // 顶层 errno≠0
    }
    var fm: FMResponse = .success

    /// meta/search 响应注入：remotePath → (fs_id, size, server_mtime)，供 currentETag 合成 ETag（D-01）
    var meta: [String: (UInt64, Int64, Int64)] = [:]

    private func ok200(_ request: URLRequest) -> HTTPURLResponse {
        HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    }

    func handle(_ request: URLRequest) throws -> (HTTPURLResponse, Data) {
        let url = request.url?.absoluteString ?? ""

        // filemanager（move / rename / delete——本套件只触发 move·rename）
        if url.contains("method=filemanager") {
            let opera = queryParam(of: url, name: "opera")
            let body = bodyParams(of: request)
            lock.lock()
            filemanagerHits += 1
            capturedOpera = opera
            capturedBody = body
            lock.unlock()
            // 仅 success 模式才真正迁移 vfs（失败=服务端拒绝，路径不变）
            if case .success = fm {
                applyMoveRename(opera: opera, body: body)
            }
            return (ok200(request), fmJSON())
        }

        // search（meta 链路第一步，currentETag 经此合成 ETag）
        if url.contains("method=search") {
            lock.lock(); searchHits += 1; lock.unlock()
            let dir = queryParam(of: url, name: "dir")
            let key = queryParam(of: url, name: "key")
            let remote = "\(dir)/\(key)"
            if let (fsid, size, mtime) = meta[remote] {
                let json = "{\"errno\":0,\"list\":[{\"fs_id\":\(fsid),\"path\":\"\(remote)\",\"server_filename\":\"\(key)\",\"size\":\(size),\"isdir\":0,\"server_mtime\":\(mtime)}]}"
                return (ok200(request), json.data(using: .utf8)!)
            }
            return (ok200(request), Data("{\"errno\":0,\"list\":[]}".utf8))
        }

        throw MoveRenameTestFailure(description: "unexpected url: \(url)")
    }

    /// 把 filemanager 请求的 filelist 应用到 vfs（move 跨目录 / rename 同目录改名）。
    private func applyMoveRename(opera: String, body: [String: String]) {
        let filelistJson = body["filelist"] ?? ""
        guard let data = filelistJson.data(using: .utf8),
              let array = try? JSONSerialization.jsonObject(with: data) as? [[String: String]] else { return }
        for item in array {
            let path = item["path"] ?? ""
            if opera == "move" {
                let dest = item["dest"] ?? ""
                let newname = item["newname"] ?? (path as NSString).lastPathComponent
                let target = "\(dest)/\(newname)"
                lock.lock(); vfs.remove(path); vfs.insert(target); lock.unlock()
            } else if opera == "rename" {
                // rename：dest=nil，目标=源父目录 + 新名（与既有 BaiduPanRegression mock 的 move 分支对称）
                let newname = item["newname"] ?? ""
                let dir = (path as NSString).deletingLastPathComponent
                let target = "\(dir)/\(newname)"
                lock.lock(); vfs.remove(path); vfs.insert(target); lock.unlock()
            }
        }
    }

    private func fmJSON() -> Data {
        switch fm {
        case .success:
            return Data("{\"errno\":0,\"info\":[{\"errno\":0}]}".utf8)
        case .itemFail(let e, let p):
            return Data("{\"errno\":0,\"info\":[{\"errno\":\(e),\"path\":\"\(p)\"}]}".utf8)
        case .topFail(let e, let msg):
            return Data("{\"errno\":\(e),\"errmsg\":\"\(msg)\"}".utf8)
        }
    }
}

// MARK: - REQ001-A.2.4 Move/Rename Regression Suite

public func runBaiduPanMoveRenameRegression() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("📄 Running BaiduPan Move/Rename Regressions (REQ001-A.2.4)")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；先清空保证本套件测试隔离（对齐既有套件惯例）
    BaiduPanTokenStore.clearInMemoryTokens()

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [BaiduPan-MoveRename] PASSED: \(name)")
        } else {
            print("  ❌ [BaiduPan-MoveRename] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    // ── 夹具小工具 ──────────────────────────────────────────────────────
    func newTempDB(prefix: String) -> URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)_\(UUID().uuidString).db")
    }
    func cleanupDB(_ url: URL) {
        try? FileManager.default.removeItem(at: url)
        try? FileManager.default.removeItem(at: url.appendingPathExtension("wal"))
        try? FileManager.default.removeItem(at: url.appendingPathExtension("shm"))
    }
    func makeClient(vaultID: String, session: URLSession, store: BaiduPanTokenStore) -> BaiduPanStorageClient {
        let config = BaiduPanStorageConfig(
            appID: "app_1", appKey: "key_1", clientSecret: "secret_1", appFolderName: "CloudDrive"
        )
        return BaiduPanStorageClient(config: config, vaultID: vaultID, session: session, tokenStore: store)
    }
    func seedToken(store: BaiduPanTokenStore, vaultID: String) throws {
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k",
                                 accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
    }

    // ── T-1/T-2/T-9：async=0 / opera=move·rename / ondup=fail 三参数逐字断言（AC 核心）──
    do {
        print("  ▶ T-1/T-2/T-9: async=0 / opera=move·rename / ondup=fail literal params (acceptance ①②)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_mr_params")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "mr_params"
        try seedToken(store: store, vaultID: vaultID)

        let mock = MoveRenameMock()
        mock.vfs = ["/apps/CloudDrive/src.txt", "/apps/CloudDrive/old.txt"]
        mock.fm = .success
        MockBaiduPanURLProtocol.requestHandler = { try mock.handle($0) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)

        // move（StorageClient.move → api.move opera=move）
        try await client.move(from: "/src.txt", to: "/dst.txt")
        let moveOpera = mock.capturedOpera
        let moveBody = mock.capturedBody
        assert(moveOpera == "move", "T-2a: move query opera=move（实际 \(moveOpera)）")
        assert(moveBody["async"] == "0", "T-1a: move body async=0（实际 \(moveBody["async"] ?? "nil")）")
        assert(moveBody["ondup"] == "fail", "T-9a: move body ondup=fail（实际 \(moveBody["ondup"] ?? "nil")）")

        // rename（api.rename 直测 opera=rename；StorageClient 不暴露 rename，仅 APIClient 有）
        try await client.api.rename(path: "/apps/CloudDrive/old.txt", newname: "new.txt")
        let renameOpera = mock.capturedOpera
        let renameBody = mock.capturedBody
        assert(renameOpera == "rename", "T-2b: rename query opera=rename（实际 \(renameOpera)）")
        assert(renameBody["async"] == "0", "T-1b: rename body async=0（实际 \(renameBody["async"] ?? "nil")）")
        assert(renameBody["ondup"] == "fail", "T-9b: rename body ondup=fail（实际 \(renameBody["ondup"] ?? "nil")）")
    }

    // ── T-3：顶层 errno=0 + 子项 errno≠0 必抛错（AC 核心负向：不静默成功）──
    do {
        print("  ▶ T-3: per-item info[].errno≠0 (top errno=0) → throws, no silent success (AC core negative)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_mr_t3")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "mr_t3"
        try seedToken(store: store, vaultID: vaultID)

        let mock = MoveRenameMock()
        mock.vfs = ["/apps/CloudDrive/src.txt"]
        MockBaiduPanURLProtocol.requestHandler = { try mock.handle($0) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)

        // T-3a/b：errno=-9（非刷新型，shouldRefreshToken 仅 -6）→ .notFound，不静默成功
        mock.fm = .itemFail(errno: -9, path: "/apps/CloudDrive/src.txt")
        var caught: Error?
        do { try await client.move(from: "/src.txt", to: "/dst.txt") } catch { caught = error }
        assert(caught != nil, "T-3a: 顶层 errno=0 但子项 -9 → throw（不静默成功）")

        var notFound = false
        if let se = caught as? StorageError, case .notFound = se { notFound = true }
        assert(notFound, "T-3b: throw 为 StorageError.notFound（-9 映射，BaiduPanSupport L181）")

        // T-3c：errno=-8 → .serverError(412)，且 message 含 [path] 上下文（L624/L630 拼接）
        mock.fm = .itemFail(errno: -8, path: "/apps/CloudDrive/src.txt")
        mock.vfs = ["/apps/CloudDrive/src.txt"]
        var caught2: Error?
        do { try await client.move(from: "/src.txt", to: "/dst.txt") } catch { caught2 = error }
        // DEF-132: 解构补绑 code，断言 errno=-8 → .serverError(412)（复用同文件 T-8a serverError(code==412) 范式）
        var got412 = false
        var pathContext = false
        if let se = caught2 as? StorageError, case .serverError(let code, let msg) = se, code == 412 {
            got412 = true
            if msg.contains("/apps/CloudDrive/src.txt") { pathContext = true }
        }
        assert(got412, "T-3c: 子项 errno=-8 → StorageError.serverError(412)（-8→412 映射，BaiduPanSupport L221/L302）")
        assert(pathContext, "T-3c: 子项 .serverError 路径含 [path] 上下文（-8→412 message 拼接源路径）")
    }

    // ── T-4：顶层 errno≠0 必抛错（throwIfFailed 正向）──
    do {
        print("  ▶ T-4: top errno=-3 → throws via throwIfFailed")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_mr_t4")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "mr_t4"
        try seedToken(store: store, vaultID: vaultID)

        let mock = MoveRenameMock()
        mock.vfs = ["/apps/CloudDrive/src.txt"]
        // -3=非法路径，非刷新型（shouldRefreshToken 仅 -6）→ throwIfFailed L105 抛出
        mock.fm = .topFail(errno: -3, errmsg: "illegal path")
        MockBaiduPanURLProtocol.requestHandler = { try mock.handle($0) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var caught: Error?
        do { try await client.move(from: "/src.txt", to: "/dst.txt") } catch { caught = error }
        assert(caught != nil, "T-4a: 顶层 errno=-3 → throw（throwIfFailed 顶层校验）")
    }

    // ── T-5：moveWithRevision 返回非 nil 合成 ETag（元数据一致·AC 核心）──
    do {
        print("  ▶ T-5: moveWithRevision returns non-nil synthetic ETag (currentETag post-move, D-01)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_mr_t5")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "mr_t5"
        try seedToken(store: store, vaultID: vaultID)

        let mock = MoveRenameMock()
        mock.vfs = ["/apps/CloudDrive/src.txt"]
        mock.fm = .success
        // 目的路径 meta（currentETag(destinationPath) 经 search 命中）→ 合成 ETag bp-2002-2048-mtime
        mock.meta["/apps/CloudDrive/dst.txt"] = (2002, 2048, 1700000001)
        MockBaiduPanURLProtocol.requestHandler = { try mock.handle($0) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        // expectedETag=nil → 跳过 source currentETag 前置校验 → 直接 move → 后读 dest currentETag
        let rev = try await client.moveWithRevision(from: "/src.txt", to: "/dst.txt", expectedETag: nil)
        assert(rev != nil && !(rev?.isEmpty ?? true),
               "T-5a: moveWithRevision 返回非 nil 非空 ETag（实际 \(rev ?? "nil")）")
        // DEF-132: contains("2002")→全等，锁 fs_id/size/mtime 三段（D-01 QUOTED bp-fs_id-size-mtime）
        assert((rev ?? "") == "\"bp-2002-2048-1700000001\"",
               "T-5b: 合成 ETag 全等 \"bp-2002-2048-1700000001\"（D-01 bp-fs_id-size-mtime 三段精确，实际 \(rev ?? "nil")）")
    }

    // ── T-6：远端路径变更生效（move 跨目录，AC 核心·正向）──
    do {
        print("  ▶ T-6: move remote path migration — source gone, dest present")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_mr_t6")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "mr_t6"
        try seedToken(store: store, vaultID: vaultID)

        let mock = MoveRenameMock()
        mock.vfs = ["/apps/CloudDrive/src.txt"]
        mock.fm = .success
        MockBaiduPanURLProtocol.requestHandler = { try mock.handle($0) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        // move 跨目录：/src.txt → /sub/dst.txt
        // filelist: path=/apps/CloudDrive/src.txt, dest=/apps/CloudDrive/sub, newname=dst.txt
        // target = /apps/CloudDrive/sub/dst.txt
        try await client.move(from: "/src.txt", to: "/sub/dst.txt")
        assert(!mock.vfs.contains("/apps/CloudDrive/src.txt"),
               "T-6a: 源路径 /apps/CloudDrive/src.txt 已消失")
        assert(mock.vfs.contains("/apps/CloudDrive/sub/dst.txt"),
               "T-6b: 目的路径 /apps/CloudDrive/sub/dst.txt 已出现（远端路径变更生效）")
    }

    // ── T-7：rename 路径不变只改名（AC 正向·补充）──
    do {
        print("  ▶ T-7: rename — same directory, only name changes")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_mr_t7")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "mr_t7"
        try seedToken(store: store, vaultID: vaultID)

        let mock = MoveRenameMock()
        mock.vfs = ["/apps/CloudDrive/dir/old.txt"]
        mock.fm = .success
        MockBaiduPanURLProtocol.requestHandler = { try mock.handle($0) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        // rename：filelist path=/apps/CloudDrive/dir/old.txt, dest=nil, newname=new.txt
        // target = /apps/CloudDrive/dir/new.txt（源父目录 + 新名）
        try await client.api.rename(path: "/apps/CloudDrive/dir/old.txt", newname: "new.txt")
        assert(!mock.vfs.contains("/apps/CloudDrive/dir/old.txt"),
               "T-7a: 旧名 /apps/CloudDrive/dir/old.txt 已消失")
        assert(mock.vfs.contains("/apps/CloudDrive/dir/new.txt"),
               "T-7b: 新名 /apps/CloudDrive/dir/new.txt 已出现（rename 改名生效）")
    }

    // ── T-8：expectedETag 不匹配抛 412（条件写前置校验，move 不执行）──
    do {
        print("  ▶ T-8: expectedETag mismatch → 412, move not executed (conditional write)")
        let mockSession = makeMockSession()
        let tempDB = newTempDB(prefix: "bp_mr_t8")
        defer { cleanupDB(tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "mr_t8"
        try seedToken(store: store, vaultID: vaultID)

        let mock = MoveRenameMock()
        mock.vfs = ["/apps/CloudDrive/src.txt"]
        mock.fm = .success
        // currentETag(source) 经 search 返回 fresh fs_id=2001 → 合成 ETag != stale-revision
        mock.meta["/apps/CloudDrive/src.txt"] = (2001, 1024, 1700000000)
        MockBaiduPanURLProtocol.requestHandler = { try mock.handle($0) }

        let client = makeClient(vaultID: vaultID, session: mockSession, store: store)
        var caught: Error?
        do { try await client.move(from: "/src.txt", to: "/dst.txt", expectedETag: "stale-revision") } catch { caught = error }

        var got412 = false
        if let se = caught as? StorageError, case .serverError(let code, _) = se, code == 412 { got412 = true }
        assert(got412, "T-8a: expectedETag 不匹配 → StorageError.serverError(412)（BaiduPan revision changed）")
        // 412 在 move 前置校验抛出，filemanager 零命中（move 未执行）
        assert(mock.filemanagerHits == 0,
               "T-8b: 412 抛出后 move 未执行（filemanager 零命中，实际 \(mock.filemanagerHits)）")
    }

    // ── T-10：既有正向套件不回归（Gap-3 guard 已落地 + 正常 info:[{errno:0}] 路径不误伤）──
    // Gap-3 加固为 A.2.5 资产（主目录已合并），本任务只读引用；静态确认 guard 在位 + 正常路径不误伤。
    // 运行时回归由 runBaiduPanRegressions() 操作 5+6（BaiduPanRegression.swift L964-975）在同 test.sh 运行保证。
    do {
        print("  ▶ T-10: Gap-3 guard landed + normal info:[{errno:0}] path not harmed (regression guard)")
        let apiPath = #file.replacingOccurrences(
            of: "Tests/CloudDriveCoreTests/BaiduPan/BaiduPanMoveRenameRegression.swift",
            with: "Sources/CloudDriveStorage/BaiduPan/BaiduPanAPIClient.swift")
        guard let src = try? String(contentsOfFile: apiPath, encoding: .utf8) else { throw MoveRenameTestFailure(description: "DEF-154: 源码不可读 \(apiPath)") }  // DEF-154
        assert(src.contains("guard let info = resp.info, !info.isEmpty else"),
               "T-10a: Gap-3 guard-else-throw 已落地（fileManager 共享体，A.2.5 资产）")
        assert(!src.contains("resp.info ?? []"),
               "T-10b: `resp.info ?? []` 静默降级已彻底消除（零残留）")
        assert(src.contains("for item in info"),
               "T-10c: 逐项校验循环体保留（for item in info，正常 info:[{errno:0}] 不误伤）")
        print("    ℹ️ T-10d: 既有 BaiduPanRegression move/rename 正向操作（操作 5+6）由 test.sh 同轮运行覆盖")
    }

    print("✅ [BaiduPan-MoveRename] All T-1~T-10 checks passed")
}
