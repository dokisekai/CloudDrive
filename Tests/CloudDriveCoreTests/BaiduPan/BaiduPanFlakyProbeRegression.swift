//
//  BaiduPanFlakyProbeRegression.swift
//  CloudDriveCoreTests
//
//  CDQA-20261210 R2 清理真机观测回归：百度 search/list 对密文名条目间歇性假 404
//  （errno=0 且 list=[]，秒级翻转；对象实际存在、fs_id 稳定——同一对象 search 结果
//  14:08/14:31/14:49 三轮翻转、probe diag 5/6 命中实证）。单次探测 nil 的下游危害：
//  ① currentETag→nil→delete(path:expectedETag:) 比对 nil≠expected→误抛 412
//    （fail-closed 但语义错：探测失败被误归版本冲突，任务挂起等决议）；
//  ② currentResource→nil→deletionRevision alreadyAbsent→删除静默跳过
//    （fail-open：远端对象残留、墓碑/legacy 不登记）。
//  修复：metaWithProbeRetry（0/300ms/600ms ×3 退避）+ currentResource 重写（同节奏退避）。
//
//  用例：
//   T-1  search/list 首次全空、第二次命中 → delete(path:expectedETag:) 成功（修复前 412）
//   T-2  永远空 → 412 fail-closed 保持（绝不降级为无条件删除）
//   T-3  currentResource 首次 list 空、第二次命中 → 返回资源（修复前 nil→静默跳过）
//   T-4  永远空 → currentResource 返回 nil（真不存在语义不变）
//
//  夹具：MockBaiduPanURLProtocol（BaiduPanRegression.swift L24，internal 同 target 可见）
//        + makeMockSession 本地副本 + saveAuthorized 播种（对齐 BaiduPanCopyRegression）。
//

import Foundation
import CloudDriveCore
import CloudDriveStorage

private struct BaiduPanFlakyProbeFailure: Error, CustomStringConvertible {
    let message: String
    var description: String { message }
    init(_ message: String) { self.message = message }
}

private func makeFlakyMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

private func flakyResp(_ request: URLRequest, _ body: String) -> (HTTPURLResponse, Data) {
    let response = HTTPURLResponse(
        url: request.url!,
        statusCode: 200,
        httpVersion: nil,
        headerFields: nil
    )!
    return (response, body.data(using: .utf8)!)
}

private func flakyListBody(entries: [String]) -> String {
    "{\"errno\":0,\"list\":[" + entries.joined(separator: ",") + "]}"
}

private func flakyEmptyList() -> String {
    "{\"errno\":0,\"list\":[],\"request_id\":1}"
}

/// post-delete 探测阶段的「真不存在」响应（errno=-9=file does not exist）
private func flakyNotFound() -> String {
    "{\"errno\":-9,\"errmsg\":\"file does not exist\"}"
}

private func flakyItem(
    fsID: UInt64,
    path: String,
    name: String,
    isDir: Bool,
    size: UInt64 = 42,
    mtime: UInt64 = 1_796_910_492
) -> String {
    "{\"fs_id\":\(fsID),\"path\":\"\(path)\",\"server_filename\":\"\(name)\",\"filename\":\"\(name)\",\"isdir\":\(isDir ? 1 : 0),\"size\":\(size),\"server_mtime\":\(mtime),\"category\":6}"
}

private func makeFlakyClient(vaultID: String, session: URLSession) throws -> (BaiduPanStorageClient, URL) {
    let tempDB = FileManager.default.temporaryDirectory
        .appendingPathComponent("bp_flaky_\(vaultID)_\(UUID().uuidString).db")
    let store = BaiduPanTokenStore(dbURL: tempDB)
    try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)
    let config = BaiduPanStorageConfig(
        appID: "app_1",
        appKey: "key_1",
        clientSecret: "secret_1",
        appFolderName: "CloudDrive"
    )
    return (BaiduPanStorageClient(config: config, vaultID: vaultID, session: session, tokenStore: store), tempDB)
}

public func runBaiduPanFlakyProbeRegression() async throws {
    print("  —— BaiduPan 间歇性假 404 探测回归（CDQA-20261210 R2 真机观测）——")

    func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw BaiduPanFlakyProbeFailure(message) }
    }

    // ── T-1：首探全空 / 再探命中 → delete(path:expectedETag:) 成功（修复前误 412）──
    // 修复路径：currentETag → metaWithProbeRetry 首轮 search+list 全空、第二轮 search 命中
    // → etag 与基线一致 → 条件删除放行 → filemanager 删除 → post-delete exists 探测确认。
    do {
        print("  ▶ T-1: probe flap recovers on retry — delete(path:expectedETag:) succeeds (pre-fix: 412)")
        let (client, tempDB) = try makeFlakyClient(vaultID: "flaky_t1", session: makeFlakyMockSession())
        defer { try? FileManager.default.removeItem(at: tempDB) }

        // Phase A：正常列举拿基线 etag（合成 etag 由 fs_id/size/server_mtime 决定，两轮必须同值）
        let listBody = flakyListBody(entries: [
            flakyItem(fsID: 4101, path: "/apps/CloudDrive/sub/flap.txt", name: "flap.txt", isDir: false),
        ])
        MockBaiduPanURLProtocol.requestHandler = { request in
            flakyResp(request, listBody)
        }
        let resources = try await client.listDirectory(path: "/sub")
        try require(resources.count == 1, "T-1 phase A list returned \(resources.count) items, expected 1")
        guard let expected = resources[0].etag else {
            throw BaiduPanFlakyProbeFailure("T-1 phase A resource has no etag")
        }

        // Phase B：首轮 search+list 全空（假 404 窗口），第二轮起命中；
        // filemanager 删除后全部端点转 errno=-9（post-delete exists 探测走「真不存在」分支）。
        var searchCalls = 0
        var listCalls = 0
        var deleted = false
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if deleted { return flakyResp(request, flakyNotFound()) }
            if url.contains("method=filemanager") {
                deleted = true
                return flakyResp(request, "{\"errno\":0,\"info\":[{\"errno\":0,\"path\":\"/apps/CloudDrive/sub/flap.txt\"}]}")
            }
            if url.contains("method=search") {
                searchCalls += 1
                return searchCalls == 1 ? flakyResp(request, flakyEmptyList()) : flakyResp(request, listBody)
            }
            if url.contains("method=list") {
                listCalls += 1
                return listCalls == 1 ? flakyResp(request, flakyEmptyList()) : flakyResp(request, listBody)
            }
            // legacy method=meta 兼容查询：恒空
            return flakyResp(request, flakyEmptyList())
        }
        try await client.delete(path: "/sub/flap.txt", expectedETag: expected)
        try require(deleted, "T-1 filemanager delete not reached")
        try require(searchCalls >= 2, "T-1 probe did not retry (searchCalls=\(searchCalls))")
        print("  ✅ PASS: T-1 delete succeeds after probe retry (searchCalls=\(searchCalls), listCalls=\(listCalls))")
    }

    // ── T-2：永远空 → 412 fail-closed 保持（绝不降级为无条件删除）──
    // 对齐真机观测的 last_error：`服务器返回错误 (状态码 412): BaiduPan revision changed`。
    do {
        print("  ▶ T-2: persistent probe empty — delete(path:expectedETag:) still fails closed with 412")
        let (client, tempDB) = try makeFlakyClient(vaultID: "flaky_t2", session: makeFlakyMockSession())
        defer { try? FileManager.default.removeItem(at: tempDB) }
        MockBaiduPanURLProtocol.requestHandler = { request in
            flakyResp(request, flakyEmptyList())
        }
        var saw412 = false
        do {
            try await client.delete(path: "/sub/ghost.txt", expectedETag: "\"bp-stale\"")
        } catch let error as StorageError {
            if case .serverError(let code, let message) = error {
                saw412 = code == 412 && message.contains("revision changed")
            }
        }
        try require(saw412, "T-2 expected 412 'BaiduPan revision changed'")
        print("  ✅ PASS: T-2 persistent empty probe keeps 412 fail-closed")
    }

    // ── T-3：currentResource 首空 / 再命中 → 非 nil（修复前 nil → alreadyAbsent 静默跳过）──
    do {
        print("  ▶ T-3: currentResource flap recovers on retry — returns resource (pre-fix: nil → silent skip)")
        let (client, tempDB) = try makeFlakyClient(vaultID: "flaky_t3", session: makeFlakyMockSession())
        defer { try? FileManager.default.removeItem(at: tempDB) }
        var listCalls = 0
        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            guard url.contains("method=list") else { return flakyResp(request, flakyEmptyList()) }
            listCalls += 1
            if listCalls == 1 { return flakyResp(request, flakyEmptyList()) }
            return flakyResp(request, flakyListBody(entries: [
                flakyItem(fsID: 5201, path: "/apps/CloudDrive/sub/flap.txt", name: "flap.txt", isDir: false),
            ]))
        }
        let resource = try await client.currentResource(path: "/sub/flap.txt")
        try require(listCalls >= 2, "T-3 currentResource did not retry (listCalls=\(listCalls))")
        try require(resource?.displayName == "flap.txt", "T-3 unexpected resource: \(String(describing: resource?.displayName))")
        try require(resource?.etag != nil, "T-3 resource has no etag")
        print("  ✅ PASS: T-3 currentResource returns resource after retry (listCalls=\(listCalls))")
    }

    // ── T-4：永远空 → currentResource 返回 nil（真不存在语义不变）──
    // 连续 3 轮全空才定论 nil，alreadyAbsent 分支仅在确认不存在后触发。
    do {
        print("  ▶ T-4: persistent empty — currentResource returns nil (true-absent semantics unchanged)")
        let (client, tempDB) = try makeFlakyClient(vaultID: "flaky_t4", session: makeFlakyMockSession())
        defer { try? FileManager.default.removeItem(at: tempDB) }
        MockBaiduPanURLProtocol.requestHandler = { request in
            flakyResp(request, flakyEmptyList())
        }
        let resource = try await client.currentResource(path: "/sub/ghost.txt")
        try require(resource == nil, "T-4 expected nil for persistently absent object")
        print("  ✅ PASS: T-4 persistent empty keeps nil semantics")
    }

    print("  —— BaiduPan 间歇性假 404 探测回归全部通过 ——")
}
