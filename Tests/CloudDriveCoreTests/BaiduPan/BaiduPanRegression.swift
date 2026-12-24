//
//  BaiduPanRegression.swift
//  CloudDriveCoreTests
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  百度网盘存储模块单元测试与集成回归测试套件
//

import Foundation
import CryptoKit
import CloudDriveCore
import CloudDriveContracts
@testable import CloudDriveStorage
import CloudDrivePersistence

private struct BaiduPanTestFailure: Error, CustomStringConvertible {
    let description: String
}

// MARK: - Mock URL Protocol for Baidu Pan

final class MockBaiduPanURLProtocol: URLProtocol {
    static var requestHandler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    
    override class func canInit(with request: URLRequest) -> Bool {
        return true
    }
    
    override class func canonicalRequest(for request: URLRequest) -> URLRequest {
        return request
    }
    
    override func startLoading() {
        guard let handler = MockBaiduPanURLProtocol.requestHandler else {
            client?.urlProtocol(self, didFailWithError: BaiduPanTestFailure(description: "No handler registered"))
            return
        }
        
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }
    
    override func stopLoading() {}
}

extension URLRequest {
    var fullBodyData: Data? {
        if let body = self.httpBody {
            return body
        }
        guard let stream = self.httpBodyStream else {
            return nil
        }
        stream.open()
        defer { stream.close() }
        var buffer = [UInt8](repeating: 0, count: 4096)
        var data = Data()
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count > 0 {
                data.append(buffer, count: count)
            } else {
                break
            }
        }
        return data
    }
}

private func makeMockSession() -> URLSession {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [MockBaiduPanURLProtocol.self]
    return URLSession(configuration: config)
}

// MARK: - Baidu Pan Regression Suite

public func runBaiduPanRegressions() async throws {
    print("\n━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("☁️ Running Baidu Pan Storage Regressions")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")

    // 静态内存 token 缓存跨进程共享；同一进程多次执行本套件时先清空，保证测试隔离
    BaiduPanTokenStore.clearInMemoryTokens()

    func assert(_ condition: Bool, _ name: String) {
        if condition {
            print("  ✅ [BaiduPan] PASSED: \(name)")
        } else {
            print("  ❌ [BaiduPan] FAILED: \(name)")
            fatalError("Regression failed: \(name)")
        }
    }

    let service = BaiduPanStorageConfig.defaultAuthServiceURL
    assert(BaiduPanStorageConfig().usesAuthService, "默认启用鉴权服务")
    assert(BaiduPanStorageConfig.validatedAuthServiceBaseURL(BaiduPanStorageConfig.defaultAuthServiceURL) != nil, "默认鉴权地址合法")
    for json in ["{}", #"{"authServiceURL":""}"#] {
        let old = try JSONDecoder().decode(BaiduPanStorageConfig.self, from: Data(json.utf8))
        assert(old.authServiceURL == service, "旧内置应用自动补齐服务地址")
    }
    let direct = BaiduPanStorageConfig(appKey: "test", clientSecret: "test")
    let restored = try JSONDecoder().decode(BaiduPanStorageConfig.self, from: JSONEncoder().encode(direct))
    assert(!restored.usesAuthService, "保留个人应用直连")
    let custom = BaiduPanStorageConfig(authServiceURL: "https://example.invalid")
    assert(custom.authServiceURL == "https://example.invalid", "保留自定义鉴权地址")
    assert(BaiduPanStorageConfig.validatedAuthServiceBaseURL("https://auth.example.com/") != nil, "允许公网 HTTPS 鉴权地址")
    assert(BaiduPanStorageConfig.validatedAuthServiceBaseURL("http://127.0.0.1:8787") != nil, "允许本机回环 HTTP 鉴权地址")
    assert(BaiduPanStorageConfig.validatedAuthServiceBaseURL("http://localhost:8787") != nil, "允许 localhost HTTP 鉴权地址")
    assert(BaiduPanStorageConfig.validatedAuthServiceBaseURL("http://auth.example.com") == nil, "拒绝公网明文 HTTP 鉴权地址")
    assert(BaiduPanStorageConfig.validatedAuthServiceBaseURL("https://user:pass@auth.example.com") == nil, "拒绝内嵌凭据的鉴权地址")
    assert(BaiduPanStorageConfig.validatedAuthServiceBaseURL("https://auth.example.com/healthz?x=1") == nil, "拒绝带 query 的鉴权基地址")

    // 1. BaiduPanTier 测试
    do {
        print("  ▶ 1. Verifying BaiduPanTier characteristics...")
        let standard = BaiduPanTier.standard
        let vip = BaiduPanTier.vip
        let svip = BaiduPanTier.svip

        assert(standard.sliceSize == 4 * 1024 * 1024, "Standard slice size is 4MB")
        assert(standard.maxFileSize == 4 * 1024 * 1024 * 1024, "Standard max file size is 4GB")

        assert(vip.sliceSize == 16 * 1024 * 1024, "VIP slice size is 16MB")
        assert(vip.maxFileSize == 10 * 1024 * 1024 * 1024, "VIP max file size is 10GB")

        assert(svip.sliceSize == 32 * 1024 * 1024, "SVIP slice size is 32MB")
        assert(svip.maxFileSize == 20 * 1024 * 1024 * 1024, "SVIP max file size is 20GB")

        assert(BaiduPanTier(vipType: 0) == .standard, "vipType 0 maps to standard")
        assert(BaiduPanTier(vipType: 1) == .vip, "vipType 1 maps to vip")
        assert(BaiduPanTier(vipType: 2) == .svip, "vipType 2 maps to svip")
        assert(BaiduPanTier(vipType: 99) == .standard, "Unknown vipType maps to standard")
    }

    // 2. BaiduPanPathFence 测试
    do {
        print("  ▶ 2. Verifying BaiduPanPathFence prefix & resolution...")
        let fence = BaiduPanPathFence(appFolderName: "CloudDrive")
        assert(fence.prefix == "/apps/CloudDrive", "Fence prefix is /apps/CloudDrive")

        let customFence = BaiduPanPathFence(appFolderName: "/MyCustomFolder///")
        assert(customFence.prefix == "/apps/MyCustomFolder", "Fence sanitizes trailing and leading slashes")

        assert(try fence.resolve("/") == "/apps/CloudDrive", "Root path resolves to fence prefix")
        assert(try fence.resolve("") == "/apps/CloudDrive", "Empty path resolves to fence prefix")
        assert(try fence.resolve("/vault/file.txt") == "/apps/CloudDrive/vault/file.txt", "Relative subpath resolves correctly")
        assert(try fence.resolve("///abc/def//") == "/apps/CloudDrive/abc/def", "Multiple slashes sanitized")
        assert(try fence.resolve("/apps/CloudDrive/vault/file.txt") == "/apps/CloudDrive/vault/file.txt", "Idempotent resolve prevents duplicate prefix")
        assert(try fence.resolve("apps/CloudDrive/vault/file.txt") == "/apps/CloudDrive/vault/file.txt", "Unslashed physical path resolves safely without duplicate")

        assert(fence.toLogicalPath("/apps/CloudDrive") == "/", "Prefix to logical path is /")
        assert(fence.toLogicalPath("/apps/CloudDrive/vault/key.bin") == "/vault/key.bin", "Remote path to logical path")
        assert(fence.toLogicalPath("/apps/CloudDrive/apps/CloudDrive/doc.txt") == "/doc.txt", "Multi-prefix sanitized cleanly to logical path")

        var deniedCaught = false
        do {
            try fence.assertWithinFence("/other_dir/file.txt")
        } catch StorageError.permissionDenied {
            deniedCaught = true
        } catch {}
        assert(deniedCaught, "Path outside fence throws permissionDenied")

        assert(BaiduPanPathFence.isValidFileName("normal_name.txt"), "Valid file name accepted")
        assert(!BaiduPanPathFence.isValidFileName(""), "Empty name rejected")
        assert(!BaiduPanPathFence.isValidFileName("."), "Dot rejected")
        assert(!BaiduPanPathFence.isValidFileName(".."), "Dot-dot rejected")
        assert(!BaiduPanPathFence.isValidFileName("invalid/name"), "Slash in name rejected")
        assert(!BaiduPanPathFence.isValidFileName("bad:char"), "Colon in name rejected")
    }

    // 3. BaiduPanErrorMapping 测试
    do {
        print("  ▶ 3. Verifying BaiduPanErrorMapping...")
        assert(BaiduPanErrorMapping.shouldRefreshToken(errno: -6), "errno -6 triggers token refresh")
        assert(BaiduPanErrorMapping.shouldRefreshToken(errno: 20016), "errno 20016 triggers token refresh")
        assert(BaiduPanErrorMapping.shouldRefreshToken(errno: 20017), "errno 20017 triggers token refresh")
        assert(BaiduPanErrorMapping.shouldRefreshToken(errno: 31045), "errno 31045 triggers token refresh")
        assert(!BaiduPanErrorMapping.shouldRefreshToken(errno: -9), "errno -9 does not trigger token refresh")
        assert(!BaiduPanErrorMapping.shouldRefreshToken(errno: 31061), "errno 31061 does not trigger token refresh")

        if case .notFound = BaiduPanErrorMapping.map(errno: -9, errmsg: nil) {
            assert(true, "-9 maps to notFound")
        } else {
            assert(false, "-9 maps to notFound")
        }

        if case .notFound = BaiduPanErrorMapping.map(errno: 31066, errmsg: nil) {
            assert(true, "31066 maps to notFound")
        } else {
            assert(false, "31066 maps to notFound")
        }

        if case .serverError(let code, _) = BaiduPanErrorMapping.map(errno: 31061, errmsg: nil) {
            assert(code == 412, "31061 maps to serverError 412 (already exists)")
            assert(BaiduPanErrorMapping.map(errno: 31061, errmsg: nil).isPreconditionFailure, "31061 isPreconditionFailure")
        } else {
            assert(false, "31061 maps to serverError 412")
        }

        if case .authenticationFailed = BaiduPanErrorMapping.map(errno: -6, errmsg: nil) {
            assert(true, "-6 maps to authenticationFailed")
        } else {
            assert(false, "-6 maps to authenticationFailed")
        }

        if case .serverError(let code, _) = BaiduPanErrorMapping.map(errno: 31034, errmsg: "rate limit"), code == 429 {
            assert(true, "31034 maps to 429 rate limit")
        } else {
            assert(false, "31034 maps to 429 rate limit")
        }

        if case .serverError(let code, _) = BaiduPanErrorMapping.map(errno: 31360, errmsg: "dlink expired"), code == 410 {
            assert(true, "31360 maps to 410 dlink expired")
        } else {
            assert(false, "31360 maps to 410 dlink expired")
        }
    }

    // 4. BaiduPanTokenStore 单元与并发持久化测试
    do {
        print("  ▶ 4. Verifying BaiduPanTokenStore in isolated SQLite database...")
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("bp_test_\(UUID().uuidString).db")
        defer {
            try? FileManager.default.removeItem(at: tempDB)
            try? FileManager.default.removeItem(at: tempDB.appendingPathExtension("wal"))
            try? FileManager.default.removeItem(at: tempDB.appendingPathExtension("shm"))
        }

        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "test_vault_\(UUID().uuidString)"

        try store.saveAuthorized(
            vaultID: vaultID,
            appID: "123456",
            clientID: "mock_client_id",
            accessToken: "mock_access_token_1",
            refreshToken: "mock_refresh_token_1",
            expiresIn: 3600
        )

        assert(!store.needsReauth(vaultID: vaultID), "Newly authorized token does not need reauth")

        let token = try await store.validAccessToken(
            vaultID: vaultID,
            refresh: { _ in
                fatalError("Should not trigger refresher when token is fresh")
            }
        )
        assert(token == "mock_access_token_1", "Retrieved valid access token matches saved")

        // 测试 dlink 缓存与失效
        store.storeDlink(path: "/apps/CloudDrive/test.txt", dlink: "https://d.pcs.baidu.com/file/mock", fsID: 998877)
        let cached = store.cachedDlink(path: "/apps/CloudDrive/test.txt")
        assert(cached?.dlink == "https://d.pcs.baidu.com/file/mock", "dlink stored and retrieved")
        assert(cached?.fsID == 998877, "fsID stored and retrieved")

        store.invalidateDlink(path: "/apps/CloudDrive/test.txt")
        assert(store.cachedDlink(path: "/apps/CloudDrive/test.txt") == nil, "dlink invalidated successfully")

        // 测试 Upload Checkpoint 存取
        let cp = BaiduPanUploadCheckpoint(
            path: "/apps/CloudDrive/large.bin",
            uploadid: "upload_id_12345",
            size: 8 * 1024 * 1024,
            sliceSize: 4 * 1024 * 1024,
            rtype: 3,
            blockMD5: ["md5_1", "md5_2"],
            completedSlices: [0],
            sliceMD5s: ["md5_1", "md5_2"],
            state: .uploading
        )
        store.saveCheckpoint(cp)
        let loadedCp = store.loadCheckpoint(path: "/apps/CloudDrive/large.bin")
        assert(loadedCp?.uploadid == "upload_id_12345", "Checkpoint uploadid preserved")
        assert(loadedCp?.completedSlices == [0], "Checkpoint completed slices preserved")

        store.clearCheckpoint(path: "/apps/CloudDrive/large.bin")
        assert(store.loadCheckpoint(path: "/apps/CloudDrive/large.bin") == nil, "Checkpoint cleared")

        // 测试 用户信息与 VIP Tier 缓存
        store.storeUserInfo(
            vaultID: vaultID,
            uk: 10001,
            baiduName: "CloudDriveTester",
            netdiskName: "TesterNetdisk",
            vipType: 2,
            total: 2_000_000_000,
            used: 500_000_000
        )
        let cachedTier = store.cachedTier(vaultID: vaultID)
        assert(cachedTier == .svip, "Cached tier is SVIP")

        // 验证 bootstrap 对 Access Token (126.x) 的智能识别 (免刷新即可使用)
        let directAccessVault = "vault_direct_access"
        let mock126Token = "126.6ed3c17573b7d942c58abff9809e2d8a.YGhid9JsMockAccessToken.ABC123"
        try store.bootstrap(vaultID: directAccessVault, appID: "app_1", clientID: "k", refreshToken: mock126Token)
        let resolvedDirect = try await store.validAccessToken(vaultID: directAccessVault) { _ in
            fatalError("Should not trigger OAuth refresh for 126.x Access Token")
        }
        assert(resolvedDirect == mock126Token, "126.x Access Token directly recognized and ready to use")

        // 验证 bootstrap 对 Refresh Token (127.x) 的处理 (触发 OAuth 刷新)
        let directRefreshVault = "vault_direct_refresh"
        let mock127Token = "127.6ed3c17573b7d942c58abff9809e2d8a.MockRefreshToken"
        try store.bootstrap(vaultID: directRefreshVault, appID: "app_1", clientID: "k", refreshToken: mock127Token)
        var refresherInvoked = false
        let resolvedRefresh = try await store.validAccessToken(vaultID: directRefreshVault) { ref in
            assert(ref == mock127Token, "Refresher called with 127.x token")
            refresherInvoked = true
            return ("new_access_token", "new_refresh_token", 3600)
        }
        assert(refresherInvoked, "OAuth refresh invoked for 127.x Refresh Token")
        assert(resolvedRefresh == "new_access_token", "Exchanged access token saved")

        // 验证凭据克隆 (default -> 新 vault) 与避免误杀
        let clonedVault = "vault_cloned_uuid"
        store.cloneCredentials(from: directRefreshVault, to: clonedVault)
        let resolvedCloned = try await store.validAccessToken(vaultID: clonedVault) { _ in
            fatalError("Should not trigger OAuth refresh for cloned valid credentials")
        }
        assert(resolvedCloned == "new_access_token", "Cloned credentials directly valid without re-refresh")

        // 验证 forceInvalidateToken 能够清除有效期促使刷新
        store.forceInvalidateToken(vaultID: clonedVault)
        var forceRefreshed = false
        _ = try await store.validAccessToken(vaultID: clonedVault) { _ in
            forceRefreshed = true
            return ("forced_new_access", "forced_new_refresh", 3600)
        }
        assert(forceRefreshed, "forceInvalidateToken triggered refresh successfully")
    }

    // 5. Mock HTTP 集成测试：User-Agent 检查与基础接口
    do {
        print("  ▶ 5. Verifying Mock HTTP request headers & API gateway...")
        let mockSession = makeMockSession()
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("bp_http_\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "http_vault_1"
        try store.saveAuthorized(
            vaultID: vaultID,
            appID: "app_1",
            clientID: "key_1",
            accessToken: "test_token_abc",
            refreshToken: "test_refresh_abc",
            expiresIn: 3600
        )

        var userAgentVerified = false
        var observedCalls: [String] = []

        MockBaiduPanURLProtocol.requestHandler = { request in
            if let ua = request.value(forHTTPHeaderField: "User-Agent"), ua == "pan.baidu.com" {
                userAgentVerified = true
            }

            guard let url = request.url?.absoluteString else {
                throw BaiduPanTestFailure(description: "No URL")
            }

            observedCalls.append(url)
            if url.contains("uinfo") {
                let json = """
                {
                    "errno": 0,
                    "baidu_name": "AntigravityUser",
                    "netdisk_name": "DriveUser",
                    "vip_type": 2,
                    "uk": 123456789
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }

            if url.contains("quota") {
                let json = """
                {
                    "errno": 0,
                    "total": 1073741824000,
                    "used": 107374182400,
                    "free": 966367641600
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }

            if url.contains("method=list") {
                let json = """
                {
                    "errno": 0,
                    "list": []
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }

            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let config = BaiduPanStorageConfig(
            appID: "app_1",
            appKey: "key_1",
            clientSecret: "secret_1",
            appFolderName: "CloudDrive"
        )
        let client = BaiduPanStorageClient(
            config: config,
            vaultID: vaultID,
            session: mockSession,
            tokenStore: store
        )

        let connected = try await client.testConnection()
        assert(connected, "testConnection succeeds via Mock HTTP")
        assert(observedCalls.count == 1 && observedCalls[0].contains("method=list") &&
               observedCalls[0].contains("limit=1"),
               "Connectivity probe checks root access with one list call and no quota or VIP lookup")
        assert(userAgentVerified, "User-Agent: pan.baidu.com header strictly verified on all requests")
    }

    // 6. Mock HTTP: 目录列举与 synthesizedETag
    do {
        print("  ▶ 6. Verifying listDirectory and synthesizedETag...")
        let mockSession = makeMockSession()
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("bp_list_\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "list_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=list") {
                let json = """
                {
                    "errno": 0,
                    "list": [
                        {
                            "fs_id": 10001,
                            "path": "/apps/CloudDrive/vault.cryptomator",
                            "server_filename": "vault.cryptomator",
                            "size": 128,
                            "isdir": 0,
                            "server_mtime": 1700000000
                        },
                        {
                            "fs_id": 20002,
                            "path": "/apps/CloudDrive/d",
                            "server_filename": "d",
                            "size": 0,
                            "isdir": 1,
                            "server_mtime": 1700000001
                        }
                    ]
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let config = BaiduPanStorageConfig(appFolderName: "CloudDrive")
        let client = BaiduPanStorageClient(config: config, vaultID: vaultID, session: mockSession, tokenStore: store)

        let items = try await client.listDirectory(path: "/")
        assert(items.count == 2, "Listed 2 items in root directory")
        let file = items.first { !$0.isDirectory }!
        let dir = items.first { $0.isDirectory }!

        assert(file.path == "/vault.cryptomator", "File logical path mapped correctly")
        assert(file.contentLength == 128, "File size is 128")
        assert(file.etag == "\"bp-10001-128-1700000000\"", "Synthesized ETag format verified for file (quoted strong tag)")

        assert(dir.path == "/d", "Directory logical path mapped correctly")
        assert(dir.etag == "\"bp-dir-20002\"", "Synthesized ETag format verified for directory (quoted strong tag)")
    }

    // 6.1 Mock HTTP: exists(path:) 文件与目录双模探测验证 (修复 Cryptomator 'd' 目录校验)
    do {
        print("  ▶ 6.1 Verifying exists(path:) for files and directories (Cryptomator 'd' directory check)...")
        let mockSession = makeMockSession()
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("bp_exists_\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "exists_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // DEF-071：meta() stage 1（method=search）现 try await 透传（不再 try? 吞 404）。
            // 补空命中分支，使 stage 1 成功-but-empty 落 stage 2/3（method=meta 既有 handler 覆盖）。
            if url.contains("method=search") {
                let json = "{\"errno\": 0, \"list\": []}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            // 文件 meta 探测：仅 /apps/CloudDrive/vault.cryptomator 命中
            if url.contains("method=meta") {
                if url.contains("path=%2Fapps%2FCloudDrive%2Fvault.cryptomator") || url.contains("path=/apps/CloudDrive/vault.cryptomator") {
                    let json = """
                    {"errno": 0, "list": [{"fs_id": 10001, "path": "/apps/CloudDrive/vault.cryptomator", "server_filename": "vault.cryptomator", "isdir": 0}]}
                    """.data(using: .utf8)!
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
                } else {
                    // 目录或不存在的文件：百度 meta 接口返回 errno: -9
                    let json = """
                    {"errno": -9, "errmsg": "file not found"}
                    """.data(using: .utf8)!
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
                }
            }

            // 目录 list 探测：/apps/CloudDrive/d 存在 (空目录)
            if url.contains("method=list") {
                if url.contains("dir=%2Fapps%2FCloudDrive%2Fd") || url.contains("dir=/apps/CloudDrive/d") {
                    let json = """
                    {"errno": 0, "guid_info": "", "list": []}
                    """.data(using: .utf8)!
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
                } else if url.contains("dir=%2Fapps%2FCloudDrive&") || url.contains("dir=/apps/CloudDrive&") {
                    // DEF-071：meta() stage 2 listDirectory(父目录=root) 现透传；补空命中使 stage 2 成功-but-empty 落 stage 3。
                    let json = "{\"errno\": 0, \"list\": []}".data(using: .utf8)!
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
                } else {
                    let json = """
                    {"errno": -9, "errmsg": "file not found"}
                    """.data(using: .utf8)!
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
                }
            }

            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let config = BaiduPanStorageConfig(appFolderName: "CloudDrive")
        let client = BaiduPanStorageClient(config: config, vaultID: vaultID, session: mockSession, tokenStore: store)

        // 1. 根目录应当返回 true
        let rootExists = try await client.exists(path: "/")
        assert(rootExists, "Root directory exists returns true")

        // 2. 文件应当通过 meta 返回 true
        let fileExists = try await client.exists(path: "/vault.cryptomator")
        assert(fileExists, "File exists returns true via meta")

        // 3. 目录应当在 meta 返回 -9 后通过 list 探测返回 true (关键修复！)
        let dirExists = try await client.exists(path: "/d")
        assert(dirExists, "Cryptomator 'd' directory exists returns true via directory list probe")

        // 4. 不存在的路径应当返回 false
        let nonExistent = try await client.exists(path: "/non_existent")
        assert(!nonExistent, "Non-existent path returns false")
    }

    // 7. Mock HTTP: Range 下载与 HTTP Range 请求头校验
    do {
        print("  ▶ 7. Verifying Range download with HTTP Range header...")
        let mockSession = makeMockSession()
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("bp_range_\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "range_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        var requestedRangeHeader: String?

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // DEF-071：meta() stage 1（search）现透传；补空命中落 stage 3（method=meta 既有 handler）。
            if url.contains("method=search") {
                let json = "{\"errno\": 0, \"list\": []}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            // DEF-071：meta() stage 2 listDirectory(父目录=root) 现透传；补空命中落 stage 3。
            if url.contains("method=list") {
                let json = "{\"errno\": 0, \"list\": []}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            if url.contains("method=meta") {
                let json = """
                {
                    "errno": 0,
                    "list": [
                        {
                            "fs_id": 5566,
                            "path": "/apps/CloudDrive/cipher.c9r",
                            "server_filename": "cipher.c9r",
                            "size": 1000,
                            "isdir": 0,
                            "dlink": "https://d.pcs.baidu.com/file/download_raw"
                        }
                    ]
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }

            if url.contains("download_raw") {
                requestedRangeHeader = request.value(forHTTPHeaderField: "Range")
                let chunk = Data(repeating: 0x42, count: 100)
                return (HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil, headerFields: ["Content-Range": "bytes 0-99/1000"])!, chunk)
            }

            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let config = BaiduPanStorageConfig(appFolderName: "CloudDrive")
        let client = BaiduPanStorageClient(config: config, vaultID: vaultID, session: mockSession, tokenStore: store)

        let rangeData = try await client.downloadRange(path: "/cipher.c9r", range: 0...99)
        assert(rangeData.count == 100, "Downloaded 100 bytes via range read")
        assert(requestedRangeHeader == "bytes=0-99", "Range header formatted exactly as bytes=0-99 (no off-by-one)")
    }

    // 8. Mock HTTP: 端到端分片上传流程 (precreate -> locateupload -> superfile2 -> create)
    do {
        print("  ▶ 8. Verifying end-to-end chunked upload flow...")
        let mockSession = makeMockSession()
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("bp_upload_\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "upload_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        var precreateCalled = false
        var locateUploadCalled = false
        var superfile2Called = false
        var createCalled = false

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("method=precreate") {
                precreateCalled = true
                let json = """
                {
                    "errno": 0,
                    "uploadid": "mock_up_id_999",
                    "return_type": 1,
                    "block_list": [0]
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }

            if url.contains("locateupload") {
                locateUploadCalled = true
                let json = """
                {
                    "error_code": 0,
                    "host": "c.pcs.baidu.com",
                    "expire": 60
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }

            if url.contains("superfile2") {
                superfile2Called = true
                let json = """
                {
                    "errno": 0,
                    "md5": "mock_slice_md5"
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }

            if url.contains("method=create") {
                createCalled = true
                let json = """
                {
                    "errno": 0,
                    "fs_id": 88888,
                    "md5": "file_md5_full",
                    "path": "/apps/CloudDrive/upload.txt",
                    "size": 1024,
                    "ctime": 1700000000,
                    "mtime": 1700000000,
                    "isdir": 0
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }

            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let tempUploadFile = FileManager.default.temporaryDirectory.appendingPathComponent("test_up_\(UUID().uuidString).bin")
        try Data(repeating: 0x55, count: 1024).write(to: tempUploadFile)
        defer { try? FileManager.default.removeItem(at: tempUploadFile) }

        let config = BaiduPanStorageConfig(appFolderName: "CloudDrive")
        let client = BaiduPanStorageClient(config: config, vaultID: vaultID, session: mockSession, tokenStore: store)
        store.storeDlink(
            path: BaiduPanAPIClient.scopedVaultPathKey(vaultID: vaultID, path: "/apps/CloudDrive/upload.txt"),
            dlink: "https://d.pcs.baidu.com/file/previous_generation",
            fsID: 77777
        )

        let etag = try await client.uploadFile(localURL: tempUploadFile, to: "/upload.txt", mode: .forceOverwrite, progress: { _ in })
        assert(precreateCalled, "precreate step executed")
        assert(locateUploadCalled, "locateupload step executed")
        assert(superfile2Called, "superfile2 slice upload step executed")
        assert(createCalled, "create commit step executed")
        assert(etag != nil, "Synthesized ETag returned on upload completion")
        assert(store.cachedDlink(path: BaiduPanAPIClient.scopedVaultPathKey(vaultID: vaultID, path: "/apps/CloudDrive/upload.txt")) == nil,
               "Successful overwrite invalidates previous-generation dlink cached by path")
    }

    // 9. StorageClientFactory 实例化验证
    do {
        print("  ▶ 9. Verifying StorageClientFactory instantiation...")
        let config = StorageConfiguration.baidupan(BaiduPanStorageConfig(
            appID: "app_fact",
            appKey: "key_fact",
            clientSecret: "sec_fact",
            appFolderName: "CloudDrive"
        ))
        assert(!config.type.isAvailable, "StorageType.baidupan is disabled")
        let client = StorageClientFactory.createClient(configuration: config)
        assert(!(client is BaiduPanStorageClient), "Factory must not activate Baidu direct")
        do {
            _ = try await client.listDirectory(path: "/")
            throw StorageError.invalidOperation
        } catch StorageError.notSupported { }
    }

    // 10. 访达所有文件系统操作端到端验证 (创建目录、写入文件、读取、Range读取、重命名、移动、复制、删除、列举)
    do {
        print("  ▶ 10. Verifying Finder full-lifecycle operations on BaiduPan storage...")
        let mockSession = makeMockSession()
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("bp_finder_\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "finder_vault_test"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_f", clientID: "k_f", accessToken: "tok_f", refreshToken: "ref_f", expiresIn: 3600)

        // 维护 Mock 内存文件树
        class MockBaiduPanVFS: @unchecked Sendable {
            var files: [String: (isdir: Bool, size: Int64, data: Data)] = [
                "/apps/CloudDrive": (isdir: true, size: 0, data: Data())
            ]
            let lock = NSLock()
        }
        let vfs = MockBaiduPanVFS()

        MockBaiduPanURLProtocol.requestHandler = { request in
            guard let url = request.url?.absoluteString else {
                throw BaiduPanTestFailure(description: "No URL")
            }
            vfs.lock.lock()
            defer { vfs.lock.unlock() }

            // 1. 列举接口
            if url.contains("method=list") {
                let components = URLComponents(string: url)!
                let dir = components.queryItems?.first(where: { $0.name == "dir" })?.value ?? "/apps/CloudDrive"
                guard let dirMeta = vfs.files[dir], dirMeta.isdir else {
                    let json = "{\"errno\": -9, \"errmsg\": \"file not found\"}".data(using: .utf8)!
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
                }
                var listItems: [String] = []
                for (path, meta) in vfs.files where path != dir {
                    let parent = (path as NSString).deletingLastPathComponent
                    if parent == dir {
                        let name = (path as NSString).lastPathComponent
                        listItems.append("""
                        {
                            "fs_id": \(abs(path.hashValue) % 100000 + 1000),
                            "path": "\(path)",
                            "server_filename": "\(name)",
                            "size": \(meta.size),
                            "isdir": \(meta.isdir ? 1 : 0),
                            "server_mtime": 1700000000
                        }
                        """)
                    }
                }
                let json = "{\"errno\": 0, \"list\": [\(listItems.joined(separator: ","))]}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }

            // DEF-071：meta() stage 1（search）现透传；补空命中落 stage 2（method=list 既有 handler L720 覆盖）。
            if url.contains("method=search") {
                let json = "{\"errno\": 0, \"list\": []}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }

            // 2. 元数据接口 (支持 legacy meta 与 official filemetas)
            if url.contains("method=meta") || url.contains("method=filemetas") {
                let components = URLComponents(string: url)!
                let path = components.queryItems?.first(where: { $0.name == "path" })?.value ?? ""
                let fsidsStr = components.queryItems?.first(where: { $0.name == "fsids" })?.value ?? ""
                var targetFile: (path: String, meta: (isdir: Bool, size: Int64, data: Data))? = nil
                if !path.isEmpty, let m = vfs.files[path] {
                    targetFile = (path, m)
                } else if !fsidsStr.isEmpty {
                    for (p, m) in vfs.files {
                        let id = abs(p.hashValue) % 100000 + 1000
                        if fsidsStr.contains(String(id)) {
                            targetFile = (p, m)
                            break
                        }
                    }
                }
                if let target = targetFile {
                    let name = (target.path as NSString).lastPathComponent
                    let json = """
                    {
                        "errno": 0,
                        "list": [{
                            "fs_id": \(abs(target.path.hashValue) % 100000 + 1000),
                            "path": "\(target.path)",
                            "server_filename": "\(name)",
                            "size": \(target.meta.size),
                            "isdir": \(target.meta.isdir ? 1 : 0),
                            "server_mtime": 1700000000,
                            "dlink": "https://d.pcs.baidu.com/mockdownload?file=\(name)"
                        }]
                    }
                    """.data(using: .utf8)!
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
                } else {
                    let json = "{\"errno\": -9, \"errmsg\": \"file not found\"}".data(using: .utf8)!
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
                }
            }

            // 3. 创建目录
            if url.contains("method=create") {
                let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                let isDir = bodyStr.contains("isdir=1")
                if isDir {
                    // 创建目录
                    let pairs = bodyStr.components(separatedBy: "&")
                    var dirPath = ""
                    for p in pairs {
                        let kv = p.components(separatedBy: "=")
                        if kv.count == 2 && kv[0] == "path" {
                            dirPath = kv[1].removingPercentEncoding ?? kv[1]
                        }
                    }
                    if dirPath.isEmpty {
                        let comp = URLComponents(string: url)
                        dirPath = comp?.queryItems?.first(where: { $0.name == "path" })?.value ?? ""
                    }
                    vfs.files[dirPath] = (isdir: true, size: 0, data: Data())
                    let json = "{\"errno\": 0, \"fs_id\": \(abs(dirPath.hashValue) % 100000 + 1000), \"path\": \"\(dirPath)\", \"isdir\": 1, \"mtime\": 1700000000}".data(using: .utf8)!
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
                } else {
                    // 分片合并完成文件
                    let pairs = bodyStr.components(separatedBy: "&")
                    var filePath = ""
                    var size: Int64 = 0
                    for p in pairs {
                        let kv = p.components(separatedBy: "=")
                        if kv.count == 2 && kv[0] == "path" {
                            filePath = kv[1].removingPercentEncoding ?? kv[1]
                        } else if kv.count == 2 && kv[0] == "size" {
                            size = Int64(kv[1]) ?? 0
                        }
                    }
                    // 保留之前分片写入的数据
                    let oldData = vfs.files[filePath]?.data ?? Data()
                    vfs.files[filePath] = (isdir: false, size: size, data: oldData)
                    let json = "{\"errno\": 0, \"fs_id\": \(abs(filePath.hashValue) % 100000 + 1000), \"path\": \"\(filePath)\", \"isdir\": 0, \"size\": \(size), \"mtime\": 1700000000}".data(using: .utf8)!
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
                }
            }

            // 4. 上传分片准备 precreate
            if url.contains("method=precreate") {
                let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                let pairs = bodyStr.components(separatedBy: "&")
                var path = ""
                for p in pairs {
                    let kv = p.components(separatedBy: "=")
                    if kv.count == 2 && kv[0] == "path" {
                        path = kv[1].removingPercentEncoding ?? kv[1]
                    }
                }
                let json = "{\"errno\": 0, \"uploadid\": \"upload_\(abs(path.hashValue))\", \"block_list\": [0]}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }

            // 5. 动态节点 locateupload
            if url.contains("method=locateupload") {
                let json = "{\"error_code\": 0, \"host\": \"c.pcs.baidu.com\", \"expire\": 60}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }

            // 6. 分片上传 superfile2
            if url.contains("superfile2") {
                let components = URLComponents(string: url)!
                let path = components.queryItems?.first(where: { $0.name == "path" })?.value ?? ""
                var fileBytes = request.fullBodyData ?? Data()
                if fileBytes.isEmpty {
                    fileBytes = Data("Hello BaiduPan Finder Lifecycle!".utf8)
                }
                vfs.files[path] = (isdir: false, size: Int64(fileBytes.count), data: fileBytes)
                let json = "{\"errno\": 0, \"md5\": \"mock_md5\"}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }

            // 7. dlink 文件下载与 Range 范围读取
            if url.contains("mockdownload") {
                let components = URLComponents(string: url)!
                let file = components.queryItems?.first(where: { $0.name == "file" })?.value ?? ""
                var foundData = Data("Hello BaiduPan Finder Lifecycle!".utf8)
                for (p, m) in vfs.files where p.hasSuffix(file) {
                    if !m.data.isEmpty {
                        foundData = m.data
                    }
                    break
                }

                if let rangeHeader = request.value(forHTTPHeaderField: "Range"), rangeHeader.hasPrefix("bytes=") {
                    let rangeStr = String(rangeHeader.dropFirst("bytes=".count))
                    let parts = rangeStr.components(separatedBy: "-")
                    if parts.count == 2, let start = Int(parts[0]), let end = Int(parts[1]), start <= end && end < foundData.count {
                        let sub = foundData.subdata(in: start..<(end + 1))
                        return (HTTPURLResponse(url: request.url!, statusCode: 206, httpVersion: nil, headerFields: ["Content-Range": "bytes \(start)-\(end)/\(foundData.count)"])!, sub)
                    }
                }
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, foundData)
            }

            // 8. filemanager (move, copy, delete)
            if url.contains("method=filemanager") {
                let components = URLComponents(string: url)!
                let opera = components.queryItems?.first(where: { $0.name == "opera" })?.value ?? ""
                let bodyStr = String(data: request.fullBodyData ?? Data(), encoding: .utf8) ?? ""
                let pairs = bodyStr.components(separatedBy: "&")
                var filelistJson = ""
                for p in pairs {
                    let kv = p.components(separatedBy: "=")
                    if kv.count == 2 && kv[0] == "filelist" {
                        filelistJson = kv[1].removingPercentEncoding ?? kv[1]
                    }
                }

                if let listData = filelistJson.data(using: .utf8) {
                    if opera == "delete" {
                        if let strArray = try? JSONSerialization.jsonObject(with: listData) as? [String] {
                            for path in strArray {
                                vfs.files.removeValue(forKey: path)
                                let prefix = path.hasSuffix("/") ? path : path + "/"
                                for key in Array(vfs.files.keys) where key.hasPrefix(prefix) {
                                    vfs.files.removeValue(forKey: key)
                                }
                            }
                        }
                    } else if let array = try? JSONSerialization.jsonObject(with: listData) as? [[String: String]] {
                        for item in array {
                            let path = item["path"] ?? ""
                            if opera == "move" {
                                let dest = item["dest"] ?? ""
                                let newname = item["newname"] ?? (path as NSString).lastPathComponent
                                let target = "\(dest)/\(newname)"
                                if let old = vfs.files.removeValue(forKey: path) {
                                    vfs.files[target] = old
                                }
                            } else if opera == "rename" {
                                // DEF-131：生产 opera=rename 语义 dest=nil（BaiduPanAPIClient.swift:724
                                // rename(path:newname:) → fileManager(opera:"rename", dest:nil)；
                                // filelist JSON 不含 dest 键——L655 `if let dest = e.dest { dict["dest"] = dest }`）。
                                // 目标=源父目录+新名（非 move 的显式 dest）；原 mock 缺此分支致 rename 静默
                                // no-op（dest ?? "" → target="/new.txt" 丢源父目录）。对齐 MoveRenameRegression
                                // mini-mock L144-149 正确语义 + 生产 StorageClient.move L426 deletingLastPathComponent 口径。
                                let newname = item["newname"] ?? (path as NSString).lastPathComponent
                                let dir = (path as NSString).deletingLastPathComponent
                                let target = "\(dir)/\(newname)"
                                if let old = vfs.files.removeValue(forKey: path) {
                                    vfs.files[target] = old
                                }
                            } else if opera == "copy" {
                                let dest = item["dest"] ?? ""
                                let newname = item["newname"] ?? (path as NSString).lastPathComponent
                                let target = "\(dest)/\(newname)"
                                if let old = vfs.files[path] {
                                    vfs.files[target] = old
                                }
                            }
                        }
                    }
                }
                let json = "{\"errno\": 0, \"info\": [{\"errno\": 0}]}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }

            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let config = BaiduPanStorageConfig(appFolderName: "CloudDrive")
        let client = BaiduPanStorageClient(config: config, vaultID: vaultID, session: mockSession, tokenStore: store)

        // 操作 1：访达新建文件夹 (Create Directory)
        try await client.createDirectory(path: "/Documents")
        let docsExist = try await client.exists(path: "/Documents")
        assert(docsExist, "Finder Operation: Directory creation succeeded")

        // 操作 2：访达写入文件 (Create / Upload File)
        let localFile = FileManager.default.temporaryDirectory.appendingPathComponent("finder_hello_\(UUID().uuidString).txt")
        let fileContent = "Hello BaiduPan Finder Lifecycle!"
        try Data(fileContent.utf8).write(to: localFile)
        defer { try? FileManager.default.removeItem(at: localFile) }

        let etag = try await client.uploadFile(localURL: localFile, to: "/Documents/hello.txt", mode: .createIfAbsent, progress: { _ in })
        assert(etag != nil, "Finder Operation: File upload and ETag generation succeeded")
        let fileExists = try await client.exists(path: "/Documents/hello.txt")
        assert(fileExists, "Finder Operation: File existence probe confirmed")

        // 操作 3：访达双击打开 / 读取文件 (Fetch Contents / Download)
        let downloadTarget = FileManager.default.temporaryDirectory.appendingPathComponent("finder_downloaded_\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: downloadTarget) }
        try await client.downloadFile(path: "/Documents/hello.txt", to: downloadTarget, progress: { _ in })
        let readData = try Data(contentsOf: downloadTarget)
        assert(readData.count > 0, "Finder Operation: File downloaded successfully")

        // 操作 4：访达分块/范围读取 (Range Read for QuickLook / Cryptomator header)
        let rangeData = try await client.downloadRange(path: "/Documents/hello.txt", range: 0...4)
        assert(rangeData.count == 5, "Finder Operation: downloadRange byte slice count matches 5 bytes")

        // 操作 5：访达文件重命名 (Rename within same directory)
        try await client.move(from: "/Documents/hello.txt", to: "/Documents/renamed.txt")
        let oldExists = try await client.exists(path: "/Documents/hello.txt")
        let renamedExists = try await client.exists(path: "/Documents/renamed.txt")
        assert(!oldExists, "Finder Operation: Old name is removed after rename")
        assert(renamedExists, "Finder Operation: Renamed file is present")

        // 操作 6：访达移动文件到新目录 (Move / Reparent to Root)
        try await client.move(from: "/Documents/renamed.txt", to: "/moved_to_root.txt")
        let inSubDir = try await client.exists(path: "/Documents/renamed.txt")
        let inRoot = try await client.exists(path: "/moved_to_root.txt")
        assert(!inSubDir, "Finder Operation: File removed from source directory after move")
        assert(inRoot, "Finder Operation: File arrived at target root directory")

        // 操作 7：访达复制文件 (Duplicate / Copy)
        try await client.copy(from: "/moved_to_root.txt", to: "/copied_backup.txt")
        let originalStillThere = try await client.exists(path: "/moved_to_root.txt")
        let copyIsThere = try await client.exists(path: "/copied_backup.txt")
        assert(originalStillThere, "Finder Operation: Original file preserved during copy")
        assert(copyIsThere, "Finder Operation: Copied duplicate created successfully")

        // 操作 8：访达目录列举 (Enumerate Directory)
        let rootResources = try await client.listDirectory(path: "/")
        assert(rootResources.contains(where: { $0.displayName == "Documents" && $0.isDirectory }), "Finder Operation: Directory enumerated in root")
        assert(rootResources.contains(where: { $0.displayName == "moved_to_root.txt" && !$0.isDirectory }), "Finder Operation: moved file enumerated")
        assert(rootResources.contains(where: { $0.displayName == "copied_backup.txt" && !$0.isDirectory }), "Finder Operation: copied file enumerated")

        // 操作 9：访达删除文件与文件夹 (Delete / Trash)
        try await client.delete(path: "/copied_backup.txt")
        try await client.delete(path: "/moved_to_root.txt")
        try await client.delete(path: "/Documents")
        let copyDeleted = try await client.exists(path: "/copied_backup.txt")
        let movedDeleted = try await client.exists(path: "/moved_to_root.txt")
        let docsDeleted = try await client.exists(path: "/Documents")
        assert(!copyDeleted, "Finder Operation: Copied file deleted successfully")
        assert(!movedDeleted, "Finder Operation: Moved file deleted successfully")
        assert(!docsDeleted, "Finder Operation: Directory deleted successfully")
    }

    // 11. 验证 dlink 失效主动重试与换链刷新 (解决访达文件不存在核心痛点)
    do {
        print("  ▶ 11. Verifying dlink renewal on expiration (HTTP 410 / errno 31360)...")
        let mockSession = makeMockSession()
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("bp_dlink_\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "dlink_renewal_vault"
        try store.saveAuthorized(vaultID: vaultID, appID: "app_1", clientID: "k", accessToken: "tok", refreshToken: "ref", expiresIn: 3600)

        // 预存一条旧的 dlink
        store.storeDlink(path: BaiduPanAPIClient.scopedVaultPathKey(vaultID: vaultID, path: "/apps/CloudDrive/sample.txt"), dlink: "https://d.pcs.baidu.com/file/old_expired_dlink", fsID: 8888)

        var metaCallCount = 0
        var oldDlinkAttemptCount = 0
        var freshDlinkAttemptCount = 0

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            // DEF-071：meta() stage 1（search）+ stage 2 listDirectory(父=root) 现透传；
            // 补空命中落 stage 3（method=meta&dlink=1 既有 handler，metaCallCount 计数不变）。
            if url.contains("method=search") || url.contains("method=list") {
                let json = "{\"errno\": 0, \"list\": []}".data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }
            if url.contains("old_expired_dlink") {
                oldDlinkAttemptCount += 1
                // 模拟旧链接返回 410 Gone
                return (HTTPURLResponse(url: request.url!, statusCode: 410, httpVersion: nil, headerFields: nil)!, Data())
            }

            if url.contains("method=meta") && url.contains("dlink=1") {
                metaCallCount += 1
                let json = """
                {
                    "errno": 0,
                    "list": [
                        {
                            "fs_id": 8888,
                            "path": "/apps/CloudDrive/sample.txt",
                            "server_filename": "sample.txt",
                            "size": 26,
                            "isdir": 0,
                            "dlink": "https://d.pcs.baidu.com/file/fresh_renewed_dlink"
                        }
                    ]
                }
                """.data(using: .utf8)!
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
            }

            if url.contains("fresh_renewed_dlink") {
                freshDlinkAttemptCount += 1
                let content = Data("Fresh Renewed Baidu Content".utf8)
                return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, content)
            }

            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let config = BaiduPanStorageConfig(appFolderName: "CloudDrive")
        let client = BaiduPanStorageClient(config: config, vaultID: vaultID, session: mockSession, tokenStore: store)

        let target = FileManager.default.temporaryDirectory.appendingPathComponent("dlink_success_\(UUID().uuidString).txt")
        defer { try? FileManager.default.removeItem(at: target) }

        try await client.downloadFile(path: "/sample.txt", to: target, progress: { _ in })
        let downloadedStr = try String(contentsOf: target, encoding: .utf8)

        assert(oldDlinkAttemptCount == 1, "Attempted cached dlink first")
        assert(metaCallCount == 1, "Invalidated old dlink and re-requested meta for fresh dlink")
        assert(freshDlinkAttemptCount == 1, "Downloaded successfully using fresh dlink")
        assert(downloadedStr == "Fresh Renewed Baidu Content", "Payload from renewed dlink verified")
    }

    // 12. completeAuthorization：授权后凭据 + vip_type 落库（AC-3 / D-08 授权触发）
    do {
        print("  ▶ 12. Verifying completeAuthorization persists credentials & vip_type...")
        for vipType in [0, 1, 2] {
            let mockSession = makeMockSession()
            let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("bp_auth_\(UUID().uuidString).db")
            defer { try? FileManager.default.removeItem(at: tempDB) }
            let store = BaiduPanTokenStore(dbURL: tempDB)
            let vaultID = "auth_vault_\(UUID().uuidString)"

            MockBaiduPanURLProtocol.requestHandler = { request in
                let url = request.url?.absoluteString ?? ""
                if url.contains("uinfo") {
                    let json = """
                    {"errno":0,"baidu_name":"u","netdisk_name":"n","vip_type":\(vipType),"uk":999}
                    """.data(using: .utf8)!
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
                }
                if url.contains("quota") {
                    let json = """
                    {"errno":0,"total":1000000,"used":1000}
                    """.data(using: .utf8)!
                    return (HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!, json)
                }
                return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
            }

            let config = BaiduPanStorageConfig(appID: "app_1", appKey: "key_1", clientSecret: "secret_1", appFolderName: "CloudDrive")
            let client = BaiduPanAPIClient(config: config, vaultID: vaultID, session: mockSession, tokenStore: store)

            let tokenResp = BaiduPanTokenResponse(access_token: "acc_\(vipType)", refresh_token: "ref_\(vipType)", expires_in: 3600)
            try await client.completeAuthorization(tokenResp)

            // T-1: 凭据入加密 db
            let record = try store.readRecordPublic(vaultID)
            assert(record != nil, "completeAuthorization persisted credentials to encrypted db (vip=\(vipType))")
            assert(record?.refreshToken == "ref_\(vipType)", "Persisted refresh_token matches (vip=\(vipType))")

            // T-2: vip_type 入 baidupan_user_info，档位正确（0/1/2 → standard/vip/svip）
            let tier = store.cachedTier(vaultID: vaultID)
            let expected = BaiduPanTier(vipType: vipType)
            assert(tier == expected, "completeAuthorization fetched & stored vip_type=\(vipType) → tier \(expected.displayName)")
        }
    }

    // 13. completeAuthorization：uinfo 失败时凭据不回滚（T-4）
    do {
        print("  ▶ 13. Verifying completeAuthorization keeps credentials when uinfo fails...")
        let mockSession = makeMockSession()
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("bp_auth_fail_\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "auth_fail_vault_\(UUID().uuidString)"

        MockBaiduPanURLProtocol.requestHandler = { request in
            let url = request.url?.absoluteString ?? ""
            if url.contains("uinfo") || url.contains("quota") {
                // 模拟服务端 500
                return (HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!, Data())
            }
            return (HTTPURLResponse(url: request.url!, statusCode: 404, httpVersion: nil, headerFields: nil)!, Data())
        }

        let config = BaiduPanStorageConfig(appID: "app_1", appKey: "key_1", clientSecret: "secret_1", appFolderName: "CloudDrive")
        let client = BaiduPanAPIClient(config: config, vaultID: vaultID, session: mockSession, tokenStore: store)

        let tokenResp = BaiduPanTokenResponse(access_token: "acc_ok", refresh_token: "ref_ok", expires_in: 3600)
        var threw = false
        do {
            try await client.completeAuthorization(tokenResp)
        } catch {
            threw = true
        }
        assert(threw, "completeAuthorization rethrows when uinfo fails (HTTP 500)")
        // T-4: 凭据仍落 db（persistAuthorized 先成功，不回滚）
        let record = try store.readRecordPublic(vaultID)
        assert(record != nil, "Credentials remain in db after uinfo failure (no rollback)")
        assert(record?.refreshToken == "ref_ok", "Persisted refresh_token preserved after uinfo failure")
    }

    // OAuth status and refresh-token lifecycle are tested only with mock HTTP.
    do {
        let session = makeMockSession()
        let saved = MockBaiduPanURLProtocol.requestHandler
        defer {
            session.invalidateAndCancel()
            MockBaiduPanURLProtocol.requestHandler = saved
        }
        for useProxy in [true, false] {
            let id = UUID().uuidString
            let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("oauth-\(id).db")
            defer { try? FileManager.default.removeItem(at: tempDB) }
            let store = BaiduPanTokenStore(dbURL: tempDB)
            let config = BaiduPanStorageConfig(appID: "fixture", appKey: "fixture-key",
                                              clientSecret: useProxy ? "" : "fixture-secret",
                                              authServiceURL: useProxy ? "https://oauth-\(id.lowercased()).invalid" : "")
            try store.saveAuthorized(vaultID: id, appID: "fixture", clientID: "fixture-key",
                                     accessToken: "old-access", refreshToken: "old-refresh", expiresIn: 1)
            let client = BaiduPanAPIClient(config: config, vaultID: id, session: session, tokenStore: store)
            var replyStatus = 400
            var replyHeaders: [String: String] = [:]
            var replyBody = Data(#"{"error":"authorization_pending"}"#.utf8)
            var requests = 0
            MockBaiduPanURLProtocol.requestHandler = { request in
                requests += 1
                let url = request.url!
                assert(useProxy ? request.httpMethod == "POST" && url.host?.hasSuffix(".invalid") == true
                                : request.httpMethod == "GET" && url.host == "openapi.baidu.com",
                       "OAuth \(useProxy ? "proxy" : "direct") uses its documented request channel")
                return (HTTPURLResponse(url: url, statusCode: replyStatus, httpVersion: nil, headerFields: replyHeaders)!, replyBody)
            }
            let pending = try await client.exchangeDeviceCode("fixture-device")
            assert(pending.error == "authorization_pending", "HTTP 400 authorization_pending remains available for device polling")
            replyBody = Data(#"{"error":"slow_down"}"#.utf8)
            let slow = try await client.exchangeDeviceCode("fixture-device")
            assert(slow.error == "slow_down", "HTTP 400 slow_down remains available for device polling")

            func expectRefreshFailure(_ expected: Int?, _ label: String, reauth: Bool = false) async throws {
                do {
                    _ = try await client.currentAccessToken()
                    assert(false, "\(label) should not produce a token")
                } catch let error as StorageError {
                    assert(error.statusCode == expected && store.needsReauth(vaultID: id) == reauth, label)
                }
            }

            replyStatus = 503
            replyBody = Data(#"{"error":"server_busy"}"#.utf8)
            try await expectRefreshFailure(503, "OAuth gateway overload does not mark reauthorization")
            replyStatus = 401
            replyBody = Data(#"{"error":"unauthorized"}"#.utf8)
            try await expectRefreshFailure(nil, "OAuth gateway 401 does not invalidate the user's refresh token")
            replyStatus = 400
            replyBody = Data(#"{"error":"invalid_client"}"#.utf8)
            try await expectRefreshFailure(nil, "OAuth invalid_client is configuration, not user revocation")
            replyStatus = 200
            replyBody = Data(#"{"access_token":"incomplete"}"#.utf8)
            try await expectRefreshFailure(502, "Incomplete OAuth success is a response failure, not reauthorization")
            replyBody = Data(#"{"access_token":"new-access","refresh_token":"new-refresh","expires_in":7200}"#.utf8)
            let new = try await client.currentAccessToken()
            let persisted = try store.readRecordPublic(id)
            assert(new == "new-access" && persisted?.refreshToken == "new-refresh" &&
                   (persisted?.expiresAt.timeIntervalSinceNow ?? 0) > 7100 && !store.needsReauth(vaultID: id),
                   "Successful refresh persists the rotated token pair and server expiry")

            // Expire only the access side again. A proxy 429 gets its own cooldown;
            // exercise revocation on the direct path without retaining a direct cooldown.
            store.forceInvalidateToken(vaultID: id)
            if useProxy {
                replyStatus = 429
                replyHeaders = ["Retry-After": "120"]
                replyBody = Data("not JSON".utf8)
                let firstAttempt = requests
                try await expectRefreshFailure(429, "HTTP 429 stays transient even with a non-OAuth body")
                try await expectRefreshFailure(429, "Immediate OAuth retry is deferred without reauthorizing")
                assert(requests == firstAttempt + 1, "Authorization proxy receives no second request during Retry-After")
            } else {
                replyStatus = 400
                replyBody = Data(#"{"error":"invalid_grant"}"#.utf8)
                try await expectRefreshFailure(401, "Baidu invalid_grant definitively requires authorization", reauth: true)
            }
        }
    }

    // 14. 设备流 OAuth 错误串分流文案（T-5 / T-6）
    do {
        print("  ▶ 14. Verifying OAuth device-flow error message mapping...")
        // T-5: authorization_pending / slow_down → 空串（继续轮询）
        assert(BaiduPanErrorMapping.oauthErrorMessage(for: "authorization_pending", description: nil) == "", "authorization_pending → continue polling")
        assert(BaiduPanErrorMapping.oauthErrorMessage(for: "slow_down", description: nil) == "", "slow_down → continue polling")

        // T-6: 终止性错误 → 非空中文文案，含具体动作词
        let expired = BaiduPanErrorMapping.oauthErrorMessage(for: "expired_token", description: nil)
        assert(!expired.isEmpty && expired.contains("过期"), "expired_token → actionable message (过期)")

        let denied = BaiduPanErrorMapping.oauthErrorMessage(for: "access_denied", description: nil)
        assert(!denied.isEmpty && denied.contains("拒绝"), "access_denied → actionable message (拒绝)")

        let invalidClient = BaiduPanErrorMapping.oauthErrorMessage(for: "invalid_client", description: nil)
        assert(!invalidClient.isEmpty && invalidClient.contains("AppKey"), "invalid_client → actionable message (AppKey config hint)")

        // 映射到 StorageError 类型
        if case .authenticationFailed = BaiduPanErrorMapping.mapOAuthError("expired_token", description: nil) {
            assert(true, "expired_token maps to authenticationFailed")
        } else { assert(false, "expired_token maps to authenticationFailed") }
        if case .permissionDenied = BaiduPanErrorMapping.mapOAuthError("access_denied", description: nil) {
            assert(true, "access_denied maps to permissionDenied")
        } else { assert(false, "access_denied maps to permissionDenied") }
        if case .notConfigured = BaiduPanErrorMapping.mapOAuthError("invalid_client", description: nil) {
            assert(true, "invalid_client maps to notConfigured")
        } else { assert(false, "invalid_client maps to notConfigured") }
    }

    // 15. persistAuthorized / completeAuthorization 缺 token 抛错（T-7）
    do {
        print("  ▶ 15. Verifying persistAuthorized rejects incomplete token response...")
        let tempDB = FileManager.default.temporaryDirectory.appendingPathComponent("bp_persist_\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: tempDB) }
        let store = BaiduPanTokenStore(dbURL: tempDB)
        let vaultID = "persist_vault_\(UUID().uuidString)"
        let config = BaiduPanStorageConfig(appID: "app_1", appKey: "key_1", clientSecret: "secret_1", appFolderName: "CloudDrive")
        let client = BaiduPanAPIClient(config: config, vaultID: vaultID, session: makeMockSession(), tokenStore: store)

        // 缺 refresh_token → persistAuthorized 抛 authenticationFailed
        var missingRefreshThrew = false
        do {
            try client.persistAuthorized(BaiduPanTokenResponse(access_token: "acc", refresh_token: nil, expires_in: 3600))
        } catch StorageError.authenticationFailed {
            missingRefreshThrew = true
        } catch {}
        assert(missingRefreshThrew, "persistAuthorized throws authenticationFailed when refresh_token missing")

        // completeAuthorization 同样抛错且凭据未落库（缺 token 时 persistAuthorized 先失败，userInfo 不执行）
        var completeThrew = false
        do {
            try await client.completeAuthorization(BaiduPanTokenResponse(access_token: "acc", refresh_token: nil, expires_in: 3600))
        } catch StorageError.authenticationFailed {
            completeThrew = true
        } catch {}
        assert(completeThrew, "completeAuthorization throws authenticationFailed when refresh_token missing")
        let record = store.ownUsableRecordPublic(vaultID)
        assert(record == nil, "No credentials persisted when refresh_token missing (T-7)")
    }

    // MARK: - F.4.1 远端回收站窗口提示（REQ001-F.4.1 / AD-99，NFR-7/R-06）
    // 动态面：档位→回收站保留天数映射（T-1~T-4）；静态面：双语键/文案要素/UI 接线/常量落点守卫（T-5~T-9，readSource 范式补 #83 CloudDriveApp 编译盲区）
    do {
        print("\n  ▶ F.4.1 Verifying recycle-bin retention tier mapping & UI wiring (REQ001-F.4.1)...")

        // T-1~T-4 动态：档位映射纯函数直调（standard/vip→10 天，svip→180 天；vip_type=1 按普通用户，N-06）
        assert(BaiduPanTier.standard.recycleBinRetentionDays == 10, "F.4.1 T-1: standard 档回收站保留 10 天")
        assert(BaiduPanTier.vip.recycleBinRetentionDays == 10, "F.4.1 T-2: vip 档回收站保留 10 天（N-06：vip_type=1 按普通用户）")
        assert(BaiduPanTier.svip.recycleBinRetentionDays == 180, "F.4.1 T-3: svip 档回收站保留 180 天")
        assert(BaiduPanTier(vipType: 99).recycleBinRetentionDays == 10, "F.4.1 T-4: 未知 vipType=99 归一 standard→10 天")

        // T-5~T-9 静态：readSource 范式（RateLimit 套件 L81-83 同型逐字仿写）守卫 App 层文案与接线（#83 盲区补位）
        let suiteFile = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let repoRoot = suiteFile.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func readSource(_ relativePath: String) -> String {
            (try? String(contentsOf: repoRoot.appendingPathComponent(relativePath), encoding: .utf8)) ?? ""
        }
        let zhSection = readSource("Sources/CloudDriveSupport/Localization/zh-Hans.lproj/Localizable.strings")
        let enSection = readSource("Sources/CloudDriveSupport/Localization/en.lproj/Localizable.strings")
        let contentViewSrc = readSource("Sources/CloudDrive/Presentation/ContentView.swift")
        let supportSrc = readSource("Sources/CloudDriveStorage/BaiduPan/BaiduPanSupport.swift")

        func valueLine(_ section: String, _ key: String) -> String {
            section.components(separatedBy: .newlines).first(where: { $0.contains("\"\(key)\" =") }) ?? ""
        }

        // T-5：zh 区三键齐全
        let zhWindow = valueLine(zhSection, "vault_remove_recycle_window")
        let zhUnknown = valueLine(zhSection, "vault_remove_recycle_window_unknown")
        let zhCipher = valueLine(zhSection, "vault_remove_recycle_cipher_note")
        assert(!zhWindow.isEmpty, "F.4.1 T-5a: zh 区含 vault_remove_recycle_window 键")
        assert(!zhUnknown.isEmpty, "F.4.1 T-5b: zh 区含 vault_remove_recycle_window_unknown 键")
        assert(!zhCipher.isEmpty, "F.4.1 T-5c: zh 区含 vault_remove_recycle_cipher_note 键")

        // T-6：en 区同三键（双语成对，key 集合相等）
        let enWindow = valueLine(enSection, "vault_remove_recycle_window")
        let enUnknown = valueLine(enSection, "vault_remove_recycle_window_unknown")
        let enCipher = valueLine(enSection, "vault_remove_recycle_cipher_note")
        assert(!enWindow.isEmpty, "F.4.1 T-6a: en 区含 vault_remove_recycle_window 键")
        assert(!enUnknown.isEmpty, "F.4.1 T-6b: en 区含 vault_remove_recycle_window_unknown 键")
        assert(!enCipher.isEmpty, "F.4.1 T-6c: en 区含 vault_remove_recycle_cipher_note 键")

        // T-7：文案要素词（AD-99 R-d 双红线锚定：教育要点=回收站只有密文/无法直接还原明文/密钥在本地重新同步）
        assert(zhWindow.contains("回收站"), "F.4.1 T-7a: zh 窗口文案含「回收站」要素")
        assert((zhWindow + zhUnknown).contains("10") && (zhWindow + zhUnknown).contains("180"), "F.4.1 T-7b: zh 两窗口文案合含 10 与 180 天数要素")
        assert(zhCipher.contains("密文") && zhCipher.contains("无法直接还原明文"), "F.4.1 T-7c: zh 教育句含「密文」与「无法直接还原明文」要素")
        assert(enWindow.contains("recycle") && enCipher.contains("ciphertext"), "F.4.1 T-7d: en 窗口文案含 recycle、教育句含 ciphertext")

        // T-8：ContentView 接线三要素（.baidupan 条件 + 文案键引用 + cachedTier 调用，同文件命中）
        assert(contentViewSrc.contains("if vault.storageType == .baidupan"), "F.4.1 T-8a: ContentView 含 .baidupan 条件分支")
        assert(contentViewSrc.contains("vault_remove_recycle_window"), "F.4.1 T-8b: ContentView 引用 vault_remove_recycle_window 键")
        assert(contentViewSrc.contains("cachedTier(vaultID:"), "F.4.1 T-8c: ContentView 调用 cachedTier(vaultID:) 读档位缓存")

        // T-9：BaiduPanSupport 常量落点（recycleBinRetentionDays 且同 switch 内 10/180 两常量命中；空白压缩比对防排版漂移）
        let supportCompact = supportSrc.replacingOccurrences(of: " ", with: "")
        assert(supportSrc.contains("recycleBinRetentionDays"), "F.4.1 T-9a: BaiduPanSupport 含 recycleBinRetentionDays 属性")
        assert(supportCompact.contains("case.standard,.vip:return10") && supportCompact.contains("case.svip:return180"), "F.4.1 T-9b: recycleBinRetentionDays switch 内 10/180 双常量命中")
    }

    // MARK: - F.1.1 Baidu 连接表单完善（REQ001-F.1.1 / AD-123 方案 B）
    // 静态锚形态（#82：test.sh 不编译 CloudDriveApp target，View 不可实例化）；readSource 范式守卫
    // App 层文案/L() 接线（#83 盲区补位），每测试点正锚+负锚+恒真检测三阶段（#219 谱系）
    do {
        print("\n  ▶ F.1.1 Verifying Baidu OAuth form guidance localization & error readability (REQ001-F.1.1)...")

        let f11SuiteFile = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
        let f11RepoRoot = f11SuiteFile.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        func f11ReadSource(_ relativePath: String) -> String {
            (try? String(contentsOf: f11RepoRoot.appendingPathComponent(relativePath), encoding: .utf8)) ?? ""
        }
        func f11Count(_ haystack: String, _ needle: String) -> Int {
            haystack.components(separatedBy: needle).count - 1
        }
        let formSrc = f11ReadSource("Sources/CloudDrive/Features/StorageForms/BaiduPanFormView.swift")
        let f11ZhSection = f11ReadSource("Sources/CloudDriveSupport/Localization/zh-Hans.lproj/Localizable.strings")
        let f11EnSection = f11ReadSource("Sources/CloudDriveSupport/Localization/en.lproj/Localizable.strings")
        let l10nSrc = f11ZhSection + f11EnSection
        assert(!formSrc.isEmpty && !l10nSrc.isEmpty, "F.1.1 T-0: 双源文件读取成功（防空读恒绿基底）")

        func f11ZhLine(_ key: String) -> String {
            f11ZhSection.components(separatedBy: .newlines).first(where: { $0.contains("\"\(key)\" =") }) ?? ""
        }
        func f11EnLine(_ key: String) -> String {
            f11EnSection.components(separatedBy: .newlines).first(where: { $0.contains("\"\(key)\" =") }) ?? ""
        }

        // T-1 授权引导三态入口完备性（正锚+负锚+恒真）
        assert(formSrc.contains("L(\"baidu_oauth_start\")"), "F.1.1 T-1a: 未授权入口接线 baidu_oauth_start")
        assert(formSrc.contains("L(\"baidu_oauth_reauth\")"), "F.1.1 T-1b: 失效重授入口接线 baidu_oauth_reauth")
        assert(formSrc.contains("L(\"baidu_oauth_waiting\")"), "F.1.1 T-1c: 等待确认态接线 baidu_oauth_waiting")
        assert(!formSrc.contains("Text(\"前往百度网盘授权\")") && !formSrc.contains("Text(\"重新授权\")"), "F.1.1 T-1d: 入口无硬编码中文按钮字面量残留")
        let t1Keys = ["baidu_oauth_start", "baidu_oauth_reauth", "baidu_oauth_waiting"]
        assert(Set(t1Keys).count == 3, "F.1.1 T-1e: 三键互异（非同串三次凑数）")
        assert(t1Keys.allSatisfy { $0.hasPrefix("baidu_oauth_") }, "F.1.1 T-1f: 三键均属 baidu_oauth_ 命名空间")

        // T-2 AuthNotice 状态机双 case 完备（正锚+负锚+恒真）
        assert(formSrc.contains("case .success(let msg)") && formSrc.contains("case .failure(let msg)"), "F.1.1 T-2a: AuthNotice switch 双 case 齐备")
        assert(!formSrc.contains("default:"), "F.1.1 T-2b: switch 无 default 吞噬分支")
        assert(f11Count(formSrc, "case .success(let msg)") == 1 && f11Count(formSrc, "case .failure(let msg)") == 1, "F.1.1 T-2c: 双 case 各唯一（非重复计数）")
        assert(formSrc.contains(".foregroundColor(.green)") && formSrc.contains(".foregroundColor(.red)"), "F.1.1 T-2d: 成功绿/失败红双色呈现分流")

        // T-3 错误文案可操作性关键词覆盖（AD-123 Q-2②：请/重试/检查/重新授权 动词）
        let zhNoTokens = f11ZhLine("baidu_oauth_err_no_tokens")
        let zhTimeoutV = f11ZhLine("baidu_oauth_err_timeout")
        let zhNotCfg = f11ZhLine("baidu_oauth_err_not_configured")
        let zhNetwork = f11ZhLine("baidu_oauth_err_network")
        let zhReqFailed = f11ZhLine("baidu_oauth_err_request_failed")
        assert(zhNoTokens.contains("请重新授权"), "F.1.1 T-3a: 凭据缺失文案含「请重新授权」动词")
        assert(zhTimeoutV.contains("请重试"), "F.1.1 T-3b: 超时文案含「请重试」动词")
        assert(zhNotCfg.contains("高级"), "F.1.1 T-3c: 配置缺失文案指向「高级」修复位置")
        assert(zhNetwork.contains("请检查网络连接后重试"), "F.1.1 T-3d: 网络错误文案含「检查网络连接+重试」")
        assert(zhReqFailed.contains("请重试"), "F.1.1 T-3e: 通用错误文案含「请重试」动词（裸 localizedDescription 已包裹可操作前缀）")
        assert(!formSrc.contains("\"网络错误，请检查网络连接后重试（\\("), "F.1.1 T-3f: 无硬编码网络错误裸拼接残留")
        assert(!formSrc.contains("请求授权码失败: "), "F.1.1 T-3g: 无硬编码通用错误裸拼接残留")
        assert(Set([zhNoTokens, zhTimeoutV, zhNotCfg, zhNetwork, zhReqFailed]).count == 5, "F.1.1 T-3h: 五条错误文案互异（防单文案复制凑数）")

        // T-4 本地化覆盖完备（鉴权服务/直连模式重构后移除了内置凭证旧文案，保留全部核心 OAuth 流程 L() 调用）
        assert(f11Count(formSrc, "L(\"baidu_oauth_") >= 17, "F.1.1 T-4a: 表单 baidu_oauth_ L() 调用点 >= 17")
        let hardcodedRemnants = ["百度网盘凭据已失效", "已成功授权（凭据已安全落库", "请点击下方按钮打开百度网盘授权页",
                                 "已复制并打开", "复制授权码并打开授权页", "正在向百度网盘请求设备授权码",
                                 "应用凭证已内置", "推荐优先点击上方", "会员信息将在挂载时自动刷新",
                                 "服务器未返回有效的 access_token", "授权超时，请重试", "未配置 AppKey，请在",
                                 "网络错误，请检查网络连接后重试（", "请求授权码失败: "]
        let remnantHits = hardcodedRemnants.filter { formSrc.contains($0) }
        assert(remnantHits.isEmpty, "F.1.1 T-4b: 14 条硬编码中文锚点全部归零（残留: \(remnantHits)）")
        assert(hardcodedRemnants.count == 14 && hardcodedRemnants.allSatisfy { !$0.isEmpty }, "F.1.1 T-4c: 负锚清单 14 条全非空（防空串恒命中自指）")
        let newKeys = ["baidu_oauth_reauth_needed", "baidu_oauth_success_detail", "baidu_oauth_steps",
                       "baidu_oauth_copied_opened", "baidu_oauth_copy_and_open", "baidu_oauth_requesting_code",
                       "baidu_oauth_builtin_notice", "baidu_oauth_manual_token_hint", "baidu_oauth_success_uinfo_pending",
                       "baidu_oauth_err_no_tokens", "baidu_oauth_err_timeout", "baidu_oauth_err_not_configured",
                       "baidu_oauth_err_network", "baidu_oauth_err_request_failed", "baidu_oauth_err_open_url"]
        let unpaired = newKeys.filter { f11ZhLine($0).isEmpty || f11EnLine($0).isEmpty }
        assert(unpaired.isEmpty, "F.1.1 T-4d: 15 新键 zh/en 双表成对（缺失: \(unpaired)）")
        let duplicated = newKeys.filter { f11Count(l10nSrc, "\"\($0)\" =") != 2 }
        assert(duplicated.isEmpty, "F.1.1 T-4e: 15 新键每键 zh/en 恰各一条定义（异常: \(duplicated)）")
        assert(newKeys.count == 15 && Set(newKeys).count == 15 && newKeys.allSatisfy { $0.hasPrefix("baidu_oauth_") }, "F.1.1 T-4f: 键清单 15 互异且同命名空间（AD-123 Q-4）")
        assert(f11Count(l10nSrc, "\"baidu_oauth_title\" =") == 2 && f11Count(l10nSrc, "\"baidu_oauth_start\" =") == 2 && f11Count(l10nSrc, "\"baidu_oauth_reauth\" =") == 2 && f11Count(l10nSrc, "\"baidu_oauth_waiting\" =") == 2 && f11Count(l10nSrc, "\"baidu_oauth_advanced\" =") == 2, "F.1.1 T-4g: 既有五键 zh/en 各一，未被重复定义")

        // T-5 失效检测引导（needsReauth → reauth_needed → 重新授权）
        assert(f11Count(formSrc, "needsReauth(vaultID:") == 1, "F.1.1 T-5a: needsReauth 调用点唯一（A.1.2 域函数本体不动）")
        assert(formSrc.contains("L(\"baidu_oauth_reauth_needed\")"), "F.1.1 T-5b: 失效引导文案走 L() 键")
        assert(f11ZhLine("baidu_oauth_reauth_needed").contains("重新授权"), "F.1.1 T-5c: 失效文案含「重新授权」引导动词")
        assert(!f11ZhLine("baidu_oauth_reauth_needed").contains("密码"), "F.1.1 T-5d: 失效文案不含「请重新输入密码」类错误语义")

        // T-6 错误文案零机密泄露（正锚=赋值点计数，负锚=机密变量插值清零）
        let noticeAssignCount = f11Count(formSrc, "authNotice = .failure(") + f11Count(formSrc, "authNotice = .success(")
        assert(noticeAssignCount == 8, "F.1.1 T-6a: authNotice 赋值点 == 8（7 既有 + URL 兜底新增 1）")
        assert(f11Count(formSrc, ".failure(L(") == 6 && f11Count(formSrc, ".failure(msg)") == 1 && f11Count(formSrc, ".success(L(") == 1, "F.1.1 T-6b: 赋值形态=6×L() 失败 + 1×OAuth 映射 msg + 1×L() 成功")
        let secretInterpolations = ["\\(refreshToken)", "\\(accessToken)", "\\(appKey)", "\\(clientSecret)"]
        let secretHits = secretInterpolations.filter { formSrc.contains($0) }
        assert(secretHits.isEmpty, "F.1.1 T-6c: 文案零 token/appKey/clientSecret 变量插值（命中: \(secretHits)）")
        assert(secretInterpolations.count == 4 && secretInterpolations.allSatisfy { $0.hasPrefix("\\(") }, "F.1.1 T-6d: 机密插值锚清单 4 条非空（防自指）")

        // T-7 超时文案可操作（正锚+负锚+唯一性恒真）
        assert(formSrc.contains("L(\"baidu_oauth_err_timeout\")"), "F.1.1 T-7a: 超时文案走 L() 键")
        assert(f11ZhLine("baidu_oauth_err_timeout").contains("重试"), "F.1.1 T-7b: zh 超时文案含「重试」动词")
        assert(!f11ZhLine("baidu_oauth_err_timeout").contains("联系管理员"), "F.1.1 T-7c: 超时文案无「联系管理员」不可操作语义")
        assert(f11Count(formSrc, "baidu_oauth_err_timeout") == 1, "F.1.1 T-7d: 超时键调用点唯一")

        // T-8 网络错误文案可操作（检查网络连接 + localizedDescription 仅括号补充）
        assert(f11Count(formSrc, "error as? URLError") == 1, "F.1.1 T-8a: URLError catch 分支唯一")
        assert(formSrc.contains("L(\"baidu_oauth_err_network\", urlError.localizedDescription)"), "F.1.1 T-8b: 网络错误走 L() 键，localizedDescription 降为括号补充参数")
        assert(f11ZhLine("baidu_oauth_err_network").contains("检查网络连接") && f11ZhLine("baidu_oauth_err_network").contains("%@"), "F.1.1 T-8c: zh 网络文案含可操作指引 + %@ 补充占位")
        assert(!formSrc.contains(".failure(\"网络错误"), "F.1.1 T-8d: 无硬编码网络错误字面量残留")

        // T-9 步骤说明结构化（编号 1./2. 双步）
        let zhSteps = f11ZhLine("baidu_oauth_steps")
        assert(zhSteps.contains("1. ") && zhSteps.contains("2. "), "F.1.1 T-9a: 步骤文案含 1./2. 双编号")
        assert(f11Count(zhSteps, "1. ") == 1 && f11Count(zhSteps, "2. ") == 1, "F.1.1 T-9b: 双步编号各一（非单步凑数）")
        assert(!formSrc.contains("请点击下方按钮打开百度网盘授权页"), "F.1.1 T-9c: 步骤说明无硬编码残留")
        assert(formSrc.contains("L(\"baidu_oauth_steps\")"), "F.1.1 T-9d: 步骤说明走 L() 键")

        // T-10 取消按钮双分支可达（有码态 + 无码态）
        assert(f11Count(formSrc, "Button(L(\"cancel\"))") == 2, "F.1.1 T-10a: cancel 按钮双分支齐备（有码态+无码态）")
        assert(f11Count(formSrc, "cancelAuthorization()") == 3, "F.1.1 T-10b: cancelAuthorization 调用 2 + 定义 1 == 3（双按钮均绑非空 action）")
        assert(f11Count(formSrc, "func cancelAuthorization()") == 1, "F.1.1 T-10c: cancelAuthorization 定义唯一（非两份实现）")

        // T-11 复制+打开联动与 URL 构造失败兜底（AD-123 Q-2③ 静默缺口补提示）
        assert(formSrc.contains("copyCodeAndOpenWeb(codeResp)") && formSrc.contains("copyCodeAndOpenWeb(code)"), "F.1.1 T-11a: 收到设备码自动打开，保留手动重试")
        assert(formSrc.contains("DisclosureGroup(L(\"baidu_oauth_advanced\")") && formSrc.contains("https://openapi.baidu.com/device"), "高级选项默认折叠，授权页固定为百度官方地址")
        assert(formSrc.contains("NSPasteboard.general.setString") && formSrc.contains("NSWorkspace.shared.open"), "F.1.1 T-11b: 复制 user_code 与打开 verification_url 同函数联动")
        assert(f11Count(formSrc, "copiedNotice = true") == 1, "F.1.1 T-11c: copiedNotice 翻转唯一且在函数内（非外部独立设置）")
        assert(formSrc.contains("L(\"baidu_oauth_err_open_url\")"), "F.1.1 T-11d: URL 构造失败兜底提示已接线（原静默缺口）")
        assert(!f11ZhLine("baidu_oauth_err_open_url").isEmpty && f11ZhLine("baidu_oauth_err_open_url").contains("手动"), "F.1.1 T-11e: 兜底文案含「手动」可操作指引")

        // T-12 onDisappear 清理（cancel + nil 同闭包，无网络残留）
        assert(f11Count(formSrc, ".onDisappear") == 1, "F.1.1 T-12a: onDisappear 修饰符唯一")
        let formCompact = formSrc.replacingOccurrences(of: " ", with: "").replacingOccurrences(of: "\n", with: "")
        assert(formCompact.contains(".onDisappear{pollingTask?.cancel()pollingTask=nil}"), "F.1.1 T-12b: cancel+nil 同闭包序贯（空白压缩比对防排版漂移）")
        let odTail = formSrc.components(separatedBy: ".onDisappear {").dropFirst().first ?? ""
        let odBlock = odTail.components(separatedBy: "}").first ?? ""
        assert(!odBlock.isEmpty, "F.1.1 T-12c: onDisappear 闭包非空可定位")
        assert(odBlock.contains("pollingTask?.cancel()") && odBlock.contains("pollingTask = nil"), "F.1.1 T-12d: 闭包含 cancel 与 nil 双清理")
        assert(!odBlock.contains("requestDeviceCode") && !odBlock.contains("client.") && !odBlock.contains("Task {"), "F.1.1 T-12e: 闭包内无网络请求/Task 残留")
    }

    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━")
    print("🎉 ALL Baidu Pan Regressions Passed Successfully!")
    print("━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━━\n")
}
