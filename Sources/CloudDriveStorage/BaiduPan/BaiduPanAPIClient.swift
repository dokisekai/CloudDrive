//
//  BaiduPanAPIClient.swift
//  CloudDriveStorage
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  百度网盘开放平台 REST 网关
//  官方文档: https://pan.baidu.com/union/doc/
//
//  全局硬性要求：
//  1. 所有请求必须携带 `User-Agent: pan.baidu.com`（否则下载命中防盗链 31326）
//  2. 业务错误码 errno 装在 HTTP 200 响应体里，**不是** HTTP 状态码
//  3. 所有路径必须落在 `/apps/{appname}` 围栏内
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport

// One pacing budget per process, shared across vaults. Do not hold a network
// connection while waiting; each waiter rechecks the service cooldown at send time.
actor BaiduPanGETPacer {
    private let clock = ContinuousClock()
    private let interval: Duration
    private var nextStart: ContinuousClock.Instant?

    init(interval: Duration) { self.interval = interval }

    func waitForTurn() async throws {
        while let nextStart, nextStart > clock.now {
            try await clock.sleep(until: nextStart)
        }
        try Task.checkCancellation()
        nextStart = clock.now.advanced(by: interval)
    }
}

public final class BaiduPanAPIClient: @unchecked Sendable {

    // MARK: - 常量

    public static let userAgent = "pan.baidu.com"
    private static let runsInTests = ProcessInfo.processInfo.processName == "CloudDriveTestsRunner"
    private static let controlPacer = BaiduPanGETPacer(interval: .milliseconds(500))
    private static let transferPacer = BaiduPanGETPacer(interval: .milliseconds(150))
    private static let sharedPacingDirectory = CloudDrivePaths.appGroupSharedDirectory
    static let apiBase = "https://pan.baidu.com/rest/2.0"
    static let multimediaBase = "https://pan.baidu.com/rest/2.0/xpan/multimedia"
    static let locateUploadBase = "https://d.pcs.baidu.com/rest/2.0/pcs/file"
    static let quotaBase = "https://pan.baidu.com/api/quota"
    static let oauthBase = "https://openapi.baidu.com/oauth/2.0"

    public let config: BaiduPanStorageConfig
    public let fence: BaiduPanPathFence
    let session: URLSession
    let limiter: BaiduPanRateLimiter
    let tokenStore: BaiduPanTokenStore
    let vaultID: String

    public init(
        config: BaiduPanStorageConfig,
        vaultID: String,
        session: URLSession = .shared,
        tokenStore: BaiduPanTokenStore = BaiduPanTokenStore(),
        baseRetryDelay: TimeInterval = 0.5,
        maxRetryCount: Int = 3
    ) {
        self.config = config
        self.fence = BaiduPanPathFence(appFolderName: config.appFolderName)
        self.session = session
        self.tokenStore = tokenStore
        self.vaultID = vaultID
        self.limiter = BaiduPanRateLimiter(
            maxRequestsPerMinute: config.maxRequestsPerMinute,
            maxRequestsPerDay: config.maxRequestsPerDay,
            vaultID: vaultID
        )
        if !config.accessToken.isEmpty {
            // 若该 vault 已持有可用凭据（例如刷新轮换后的新 token），
            // 禁止用配置里的旧 access_token 覆盖——旧 refresh_token 是一次性消耗品，
            // 覆盖后刷新必然 invalid_grant，用户被强制重新授权。
            if tokenStore.ownUsableRecordPublic(vaultID) == nil {
                // DEF-071（R-3A/B0-F21）：原 try? 静默吞 Keychain/db 落库失败 → init 返回「成功」
                // 但凭据未落库，后续首次请求才暴露 authenticationFailed，归因困难。改 Logger.error 留痕
                // （保守：保留 init 同步签名，不波及 StorageClientFactory 构造链，对齐 L215/L253 范式）。
                do {
                    try tokenStore.saveAuthorized(
                        vaultID: vaultID,
                        appID: config.appID,
                        clientID: config.appKey,
                        accessToken: config.accessToken,
                        refreshToken: config.refreshToken,
                        expiresIn: 25 * 86400
                    )
                } catch {
                    Logger.shared.error(.system, "❌ [BaiduPan] init saveAuthorized failed: \(error)")
                }
            }
        } else if !config.refreshToken.isEmpty {
            // DEF-071（R-3A/B0-F21）：同上，bootstrap 落库失败留痕不静默。
            do {
                try tokenStore.bootstrap(
                    vaultID: vaultID,
                    appID: config.appID,
                    clientID: config.appKey,
                    refreshToken: config.refreshToken
                )
            } catch {
                Logger.shared.error(.system, "❌ [BaiduPan] init bootstrap failed: \(error)")
            }
        }
    }

    // MARK: - 请求基础设施

    /// Client-side pacing, not a claimed Baidu API quota. OAuth has its own
    /// policy; only data-plane requests should consume this shared budget.
    func prepareDriveRequest(transfer: Bool = false) async throws {
        try limiter.checkServerCooldown()
        if !Self.runsInTests {
            try await (transfer ? Self.transferPacer : Self.controlPacer).waitForTurn()
            if let directory = Self.sharedPacingDirectory {
                let gate = BaiduPanSharedStartGate(directory: directory,
                                                   fileName: transfer ? "baidu-transfer-start.lock" : "baidu-control-start.lock",
                                                   interval: transfer ? 150_000_000 : 500_000_000)
                while true {
                    try Task.checkCancellation()
                    try limiter.checkServerCooldown()
                    guard let wait = gate.reserveOrWait(), wait != 0 else { break }
                    try await Task.sleep(nanoseconds: wait)
                }
            }
        }
        try Task.checkCancellation()
        try limiter.consume()
    }

    func makeRequest(_ url: URL) -> URLRequest {
        var req = URLRequest(url: url)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        req.timeoutInterval = 60
        return req
    }

    /// 解包统一响应体并按 errno 分类。
    func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch let err as DecodingError {
            // DEF-071（R-1A+A1）：原 decode 失败直落完整响应体原文到 stdout，绕过 bodyPreviewForLog
            // 的 dlink 掩码；且 BaiduPanTokenResponse decode 失败时响应体含 access_token/
            // refresh_token 明文（B0-F16 红线家族残余通道，f3d91c5 未覆盖 print 路径）。
            // 改 Logger.shared.error 统一通道；TokenResponse 特判只打 accessLen/refreshLen
            // 长度摘要（对齐 L237/L274 既有范式），其余复用 bodyPreviewForLog（dlink→***，512 截断）。
            if T.self == BaiduPanTokenResponse.self {
                var accessLen = -1
                var refreshLen = -1
                if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    accessLen = (obj["access_token"] as? String)?.count ?? 0
                    refreshLen = (obj["refresh_token"] as? String)?.count ?? 0
                }
                Logger.shared.error(.system, "❌ [BaiduPan] JSON Decoding error for \(type): \(err) (accessLen=\(accessLen), refreshLen=\(refreshLen), bodyBytes=\(data.count))")
            } else {
                Logger.shared.error(.system, "❌ [BaiduPan] JSON Decoding error for \(type): \(err) Response body: \(bodyPreviewForLog(data))")
            }
            throw err
        }
    }

    /// 判定响应体是否为错误响应并映射为 StorageError。
    /// REQ001-A.2.9 R-9A：改走 extractErrno(.standard) 解析（防死代码，三套字段白名单分流）。
    /// 行为等价：extractErrno 返回 nil（errno==0/缺失）→ 成功跳过；返回 (code,msg) → log+throw。
    /// try? 保留旧 try?-decode 的「畸形 JSON→跳过」语义（extractErrno 直接 throw 归 T-4e 单测覆盖）。
    func throwIfFailed(_ data: Data, operation: String = "other", http: HTTPURLResponse? = nil) throws {
        // extractErrno 解析三套字段白名单（.standard）；nil=成功（errno==0/缺失）。
        // do-catch 保留旧 try?-decode 的「畸形 JSON→skip」语义（extractErrno throw 归 T-4e 单测覆盖）。
        let result: (code: Int, message: String?)?
        do {
            result = try BaiduPanErrorMapping.extractErrno(body: data, endpoint: .standard)
        } catch {
            return
        }
        guard let (errno, errmsg) = result else { return }
        throw mapServerError(errno: errno, message: errmsg, operation: operation, requestID: Self.requestID(in: data),
                             retryAfter: BaiduPanErrorMapping.httpRetryAfter(http?.value(forHTTPHeaderField: "Retry-After")))
    }

    // The official request identifier is an unsigned integer, not an OAuth token.
    // Decode integers without going through Double (Baidu IDs can exceed 2^53).
    static func requestID(in data: Data) -> UInt64? {
        struct Trace: Decodable {
            let request_id: UInt64?
            enum CodingKeys: String, CodingKey { case request_id }
            init(from decoder: Decoder) throws {
                let box = try decoder.container(keyedBy: CodingKeys.self)
                if let number = try? box.decode(UInt64.self, forKey: .request_id) {
                    request_id = number
                } else if let text = try? box.decode(String.self, forKey: .request_id),
                          text.utf8.count <= 20, text.utf8.allSatisfy({ (48...57).contains($0) }) {
                    request_id = UInt64(text)
                } else {
                    request_id = nil
                }
            }
        }
        return (try? JSONDecoder().decode(Trace.self, from: data))?.request_id
    }

    func mapServerError(errno: Int, message errmsg: String?, operation: String = "other", requestID: UInt64? = nil, retryAfter: TimeInterval? = nil) -> StorageError {
        let trace = requestID.map { " request_id=\($0)" } ?? ""
        Logger.shared.error(.system, "❌ [BaiduPan response] operation=\(operation) errno=\(errno)\(trace)")
        let mapped = BaiduPanErrorMapping.map(errno: errno, errmsg: errmsg)
        if mapped.isRateLimited || BaiduPanErrorMapping.retryAfter(mapped) != nil {
            limiter.recordServerRateLimit(
                errno: errno,
                message: errmsg ?? mapped.localizedDescription,
                retryAfter: [retryAfter, BaiduPanErrorMapping.retryAfter(mapped)].compactMap { $0 }.max()
            )
        }
        return mapped
    }

    func validateHTTP(_ response: URLResponse, operation: String = "other") throws -> HTTPURLResponse {
        guard let http = response as? HTTPURLResponse else {
            throw StorageError.networkError("Invalid response")
        }
        if http.statusCode == 429 {
            Logger.shared.warning(.system, "⚠️ [BaiduPan response] operation=\(operation) HTTP 429")
            let retryAfter = BaiduPanErrorMapping.httpRetryAfter(http.value(forHTTPHeaderField: "Retry-After"))
            limiter.recordServerRateLimit(errno: 429, message: nil, retryAfter: retryAfter)
            // Use the same user-visible countdown as a request blocked locally.
            try limiter.checkServerCooldown()
        }
        guard (200...299).contains(http.statusCode) else {
            throw StorageError.serverError(statusCode: http.statusCode, message: "HTTP \(http.statusCode)")
        }
        return http
    }

    /// 带令牌与限流的 GET。自动在 token 过期时刷新并重试一次。
    func authenticatedGET<T: Decodable>(
        url: URL,
        as type: T.Type,
        retryOnTokenExpiry: Bool = true
    ) async throws -> T {
        try await performGET(url: url, as: type, retryOnTokenExpiry: retryOnTokenExpiry)
    }

    func replaceTokenInURL(_ url: URL, with newToken: String) -> URL {
        guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else { return url }
        var items = components.queryItems ?? []
        items.removeAll { $0.name == "access_token" }
        items.append(URLQueryItem(name: "access_token", value: newToken))
        components.queryItems = items
        return components.url ?? url
    }

    func performGET<T: Decodable>(
        url: URL,
        as type: T.Type,
        retryOnTokenExpiry: Bool
    ) async throws -> T where T: Decodable {
        try limiter.checkServerCooldown()
        let req = makeRequest(url)
        let requestedMethod = URLComponents(url: url, resolvingAgainstBaseURL: false)?
            .queryItems?.first(where: { $0.name == "method" })?.value
        let safeMethods: Set<String> = ["list", "listall", "search", "filemetas", "meta", "uinfo", "quota"]
        let operation = requestedMethod.flatMap { safeMethods.contains($0) ? $0 : nil } ?? "query"
        let (data, http) = try await AsyncConcurrencyLimiter.baiduPanDefault.withPermit {
            // Check queued GETs again at send time; learn HTTP and JSON rate limits
            // before releasing the permit to another scheduled request.
            try await self.prepareDriveRequest()
            let (data, response) = try await self.session.data(for: req)
            let http = try self.validateHTTP(response, operation: operation)
            if let failure = try? BaiduPanErrorMapping.extractErrno(body: data, endpoint: .standard),
               !BaiduPanErrorMapping.shouldRefreshToken(errno: failure.code) {
                throw self.mapServerError(errno: failure.code, message: failure.message, operation: operation,
                                          requestID: Self.requestID(in: data),
                                          retryAfter: BaiduPanErrorMapping.httpRetryAfter(http.value(forHTTPHeaderField: "Retry-After")))
            }
            return (data, http)
        }
        Logger.shared.info(.system, "📡 [BaiduPan GET] URL: \(redactedURLForLog(url)), Status: \(http.statusCode), Body: \(bodyPreviewForLog(data))")
        let body = (try? decode(BaiduPanResponse.self, from: data))
        if retryOnTokenExpiry, let errno = body?.errno, BaiduPanErrorMapping.shouldRefreshToken(errno: errno) {
            Logger.shared.warning(.system, "⚠️ [BaiduPan] Token expired (errno \(errno)), refreshing and retrying GET...")
            try await forceRefresh()
            let freshToken = try await accessToken()
            let updatedURL = replaceTokenInURL(url, with: freshToken)
            return try await performGET(url: updatedURL, as: type, retryOnTokenExpiry: false)
        }
        try throwIfFailed(data, operation: operation, http: http)
        return try decode(type, from: data)
    }

    /// 表单 POST
    func formPOST<T: Decodable>(
        url: URL,
        body: [String: String],
        as type: T.Type,
        retryOnTokenExpiry: Bool = true
    ) async throws -> T {
        try await performFormPOST(url: url, body: body, as: type, retryOnTokenExpiry: retryOnTokenExpiry)
    }

    func performFormPOST<T: Decodable>(
        url: URL,
        body: [String: String],
        as type: T.Type,
        retryOnTokenExpiry: Bool
    ) async throws -> T where T: Decodable {
        try limiter.checkServerCooldown()
        var req = makeRequest(url)
        var components = URLComponents()
        components.queryItems = body.map { URLQueryItem(name: $0.key, value: $0.value) }
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.httpBody = components.percentEncodedQuery?.data(using: .utf8)

        try await prepareDriveRequest()
        let (data, response) = try await session.data(for: req)
        let http = try validateHTTP(response, operation: "form")
        Logger.shared.info(.system, "📡 [BaiduPan POST] URL: \(redactedURLForLog(url)), Status: \(http.statusCode), Body: \(bodyPreviewForLog(data))")
        let envelope = (try? decode(BaiduPanResponse.self, from: data))
        if retryOnTokenExpiry, let errno = envelope?.errno, BaiduPanErrorMapping.shouldRefreshToken(errno: errno) {
            Logger.shared.warning(.system, "⚠️ [BaiduPan] Token expired (errno \(errno)), refreshing and retrying POST...")
            try await forceRefresh()
            let freshToken = try await accessToken()
            let updatedURL = replaceTokenInURL(url, with: freshToken)
            return try await performFormPOST(url: updatedURL, body: body, as: type, retryOnTokenExpiry: false)
        }
        try throwIfFailed(data, operation: "form", http: http)
        return try decode(type, from: data)
    }

    // MARK: - 令牌

    // OAuth quotas (especially a configured authorization proxy) are independent
    // of Baidu file-operation quotas. Do not write these into the drive cooldown.
    private final class OAuthCooldown: @unchecked Sendable {
        private let lock = NSLock()
        private var deadlines: [String: Date] = [:]

        func check(_ endpoint: String, now: Date = Date()) throws {
            lock.lock()
            defer { lock.unlock() }
            deadlines = deadlines.filter { $0.value > now }
            guard let deadline = deadlines[endpoint] else { return }
            let seconds = max(1, Int(ceil(deadline.timeIntervalSince(now))))
            throw StorageError.serverError(statusCode: 429, message: "百度授权接口限流，约 \(seconds) 秒后再试")
        }

        func record(_ endpoint: String, retryAfter: TimeInterval?, now: Date = Date()) {
            lock.lock()
            defer { lock.unlock() }
            let deadline = now.addingTimeInterval(max(5, retryAfter ?? 20))
            deadlines[endpoint] = max(deadline, deadlines[endpoint] ?? .distantPast)
        }
    }

    private static let oauthCooldown = OAuthCooldown()

    private func sendOAuth<T: Decodable>(
        _ request: URLRequest, as type: T.Type, returnsTokenEnvelope: Bool = false
    ) async throws -> T {
        guard let url = request.url,
              let origin = URLComponents(url: url, resolvingAgainstBaseURL: false)?.host else {
            throw StorageError.notConfigured
        }
        let endpoint = origin + ":" + String(url.port ?? (url.scheme == "http" ? 80 : 443))
        try Self.oauthCooldown.check(endpoint)
        try Task.checkCancellation()
        var timedRequest = request
        // A refresh request should finish before the TokenStore's 30 s lease expires.
        timedRequest.timeoutInterval = 20
        let (data, response) = try await session.data(for: timedRequest)
        guard let http = response as? HTTPURLResponse else {
            throw StorageError.serverError(statusCode: 502, message: "Invalid OAuth response")
        }
        if http.statusCode == 429 {
            Self.oauthCooldown.record(endpoint, retryAfter: BaiduPanErrorMapping.httpRetryAfter(http.value(forHTTPHeaderField: "Retry-After")))
            try Self.oauthCooldown.check(endpoint)
            throw StorageError.serverError(statusCode: 429, message: "百度授权接口限流")
        }

        // The proxy can report deployment/transport errors. Only recognized OAuth
        // grant errors reach the refresh classifier; never treat an arbitrary HTTP
        // 401/403 response or gateway JSON as revocation of a user's refresh token.
        let envelope = try? JSONDecoder().decode(BaiduPanTokenResponse.self, from: data)
        if http.statusCode == 503, envelope?.error == "not_configured" {
            throw StorageError.notConfigured
        }
        if http.statusCode >= 500 || http.statusCode == 408 {
            throw StorageError.serverError(statusCode: http.statusCode, message: "OAuth service temporarily unavailable")
        }
        if !(200...299).contains(http.statusCode) {
            if returnsTokenEnvelope, (400...403).contains(http.statusCode),
               let code = envelope?.error, !code.isEmpty,
               !["unauthorized", "forbidden_host", "app_id_mismatch"].contains(code),
               let envelope = envelope as? T { return envelope }
            if [401, 403, 404].contains(http.statusCode) {
                throw StorageError.notConfigured
            }
            throw StorageError.serverError(statusCode: http.statusCode, message: "OAuth request rejected")
        }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            // Never emit response bodies: even malformed OAuth responses may contain credentials.
            throw StorageError.serverError(statusCode: 502, message: "Malformed OAuth response")
        }
    }

    private func postAuthService<T: Decodable>(
        path: String,
        body: [String: String],
        as type: T.Type,
        returnsTokenEnvelope: Bool = false
    ) async throws -> T {
        guard let baseURL = BaiduPanStorageConfig.validatedAuthServiceBaseURL(config.authServiceURL),
              var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else {
            Logger.shared.error(.system, "❌ [BaiduPan] Rejected invalid or non-HTTPS authServiceURL (only loopback allows HTTP)")
            throw StorageError.invalidOperation
        }
        components.path = components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")).isEmpty
            ? path
            : "/" + components.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")) + path
        guard let url = components.url else {
            throw StorageError.invalidOperation
        }
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if !config.appID.isEmpty {
            req.setValue(config.appID, forHTTPHeaderField: "X-App-ID")
        }
        var payload = body
        if !config.appID.isEmpty {
            payload["appId"] = config.appID
        }
        req.httpBody = try JSONEncoder().encode(payload)
        return try await sendOAuth(req, as: type, returnsTokenEnvelope: returnsTokenEnvelope)
    }

    private func performTokenRefresh(refreshToken: String, context: String) async throws -> (String, String, Int) {
        let payload: BaiduPanTokenResponse
        if config.usesAuthService {
            payload = try await postAuthService(
                path: "/v1/baidu/auth/refresh",
                body: ["refresh_token": refreshToken],
                as: BaiduPanTokenResponse.self,
                returnsTokenEnvelope: true
            )
        } else {
            guard !config.clientSecret.isEmpty else {
                Logger.shared.error(.system, "❌ [BaiduPan] \(context) failed: neither authServiceURL nor clientSecret is configured!")
                throw StorageError.notConfigured
            }
            guard var c = URLComponents(string: "\(Self.oauthBase)/token") else {
                throw StorageError.invalidOperation
            }
            c.queryItems = [
                URLQueryItem(name: "grant_type", value: "refresh_token"),
                URLQueryItem(name: "refresh_token", value: refreshToken),
                URLQueryItem(name: "client_id", value: config.appKey),
                URLQueryItem(name: "client_secret", value: config.clientSecret),
            ]
            guard let tokenURL = c.url else {
                throw StorageError.invalidOperation
            }
            var req = URLRequest(url: tokenURL)
            req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
            payload = try await sendOAuth(req, as: BaiduPanTokenResponse.self, returnsTokenEnvelope: true)
        }
        if let err = payload.error, !err.isEmpty {
            switch err {
            case "invalid_grant", "expired_token":
                // TokenStore rechecks the persisted generation before committing reauth.
                throw StorageError.authenticationFailed
            case "invalid_request" where ["invalid refresh", "invalid refresh token"].contains(payload.error_description?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""):
                throw StorageError.authenticationFailed
            case "invalid_client", "unauthorized_client", "unsupported_grant_type", "invalid_scope",
                 "not_configured", "unauthorized", "forbidden_host", "app_id_mismatch":
                throw StorageError.notConfigured
            case "temporarily_unavailable", "server_busy", "server_error":
                throw StorageError.serverError(statusCode: 503, message: "OAuth service temporarily unavailable")
            default:
                throw StorageError.serverError(statusCode: 502, message: "Unexpected OAuth refresh error")
            }
        }
        guard let newAccess = payload.access_token, !newAccess.isEmpty,
              let newRefresh = payload.refresh_token, !newRefresh.isEmpty,
              let expiresIn = payload.expires_in, expiresIn > 0 else {
            throw StorageError.serverError(statusCode: 502, message: "Incomplete OAuth refresh response")
        }
        Logger.shared.info(.system, "✅ [BaiduPan] OAuth \(context) succeeded")
        return (newAccess, newRefresh, expiresIn)
    }

    func accessToken() async throws -> String {
        let token = try await tokenStore.validAccessToken(vaultID: vaultID) { [weak self] refreshToken in
            guard let self else { throw StorageError.invalidOperation }
            return try await self.performTokenRefresh(refreshToken: refreshToken, context: "refresh")
        }
        Logger.shared.info(.system, "🔑 [BaiduPanAPIClient] Acquired valid accessToken (len: \(token.count)) for vault \(vaultID)")
        return token
    }

    /// 强制刷新（收到 token 失效错误码时调用；也供定期轮换策略主动提前轮换）
    public func forceRefresh() async throws {
        Logger.shared.info(.system, "🔄 [BaiduPan] forceRefresh called for vaultID: \(vaultID)")
        tokenStore.forceInvalidateToken(vaultID: vaultID)
        _ = try await tokenStore.validAccessToken(vaultID: vaultID) { [weak self] refreshToken in
            guard let self else { throw StorageError.invalidOperation }
            return try await self.performTokenRefresh(refreshToken: refreshToken, context: "forceRefresh")
        }
    }

    /// 是否需要用户重新扫码授权
    public var requiresReauthorization: Bool { tokenStore.needsReauth(vaultID: vaultID) }

    /// 当前有效 access_token（必要时自动刷新）
    public func currentAccessToken() async throws -> String {
        try await accessToken()
    }

    // Old path-only rows are intentionally never reused; they may belong to another vault.
    static func scopedVaultPathKey(vaultID: String, path: String) -> String {
        "v2:\(vaultID.utf8.count):\(vaultID):\(path)"
    }

    private func dlinkKey(_ path: String) -> String {
        Self.scopedVaultPathKey(vaultID: vaultID, path: path)
    }

    /// 使指定路径的 dlink 缓存失效（收到 errno 31360 时调用）
    public func invalidateDlink(path: String) {
        tokenStore.invalidateDlink(path: dlinkKey(path))
    }

    /// 上传检查点存储（供 StorageClient 复用）
    var checkpoints: BaiduPanTokenStore { tokenStore }

    func apiURL(_ path: String, _ items: [URLQueryItem]) throws -> URL {
        guard let base = URL(string: path) else { throw StorageError.invalidOperation }
        guard var c = URLComponents(url: base, resolvingAgainstBaseURL: false) else {
            throw StorageError.invalidOperation
        }
        c.queryItems = items
        guard let url = c.url else { throw StorageError.invalidOperation }
        return url
    }

    func tokenItem() async throws -> URLQueryItem {
        URLQueryItem(name: "access_token", value: try await accessToken())
    }

    /// 构造已注入 access_token 的请求 URL。
    /// （`await` 不能出现在数组字面量元素中，故统一走这个 async helper。）
    func buildAuthURL(_ path: String, _ items: [URLQueryItem]) async throws -> URL {
        var all = items
        all.append(URLQueryItem(name: "access_token", value: try await accessToken()))
        return try apiURL(path, all)
    }

    // MARK: - 设备码授权

    /// 第一步：申请设备码与用户码
    public func requestDeviceCode() async throws -> BaiduPanDeviceCodeResponse {
        if config.usesAuthService {
            return try await postAuthService(
                path: "/v1/baidu/auth/device",
                body: ["scope": "basic,netdisk"],
                as: BaiduPanDeviceCodeResponse.self
            )
        }
        guard !config.appKey.isEmpty else { throw StorageError.notConfigured }
        guard var c = URLComponents(string: "\(Self.oauthBase)/device/code") else {
            throw StorageError.invalidOperation
        }
        c.queryItems = [
            URLQueryItem(name: "response_type", value: "device_code"),
            URLQueryItem(name: "client_id", value: config.appKey),
            URLQueryItem(name: "scope", value: "basic,netdisk"),
        ]
        guard let requestURL = c.url else {
            throw StorageError.invalidOperation
        }
        var req = URLRequest(url: requestURL)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        return try await sendOAuth(req, as: BaiduPanDeviceCodeResponse.self)
    }

    /// 第三步：用设备码轮询换取 access_token
    public func exchangeDeviceCode(_ deviceCode: String) async throws -> BaiduPanTokenResponse {
        if config.usesAuthService {
            return try await postAuthService(
                path: "/v1/baidu/auth/token",
                body: ["device_code": deviceCode],
                as: BaiduPanTokenResponse.self,
                returnsTokenEnvelope: true
            )
        }
        guard !config.clientSecret.isEmpty else { throw StorageError.notConfigured }
        guard var c = URLComponents(string: "\(Self.oauthBase)/token") else {
            throw StorageError.invalidOperation
        }
        c.queryItems = [
            URLQueryItem(name: "grant_type", value: "device_token"),
            URLQueryItem(name: "code", value: deviceCode),
            URLQueryItem(name: "client_id", value: config.appKey),
            URLQueryItem(name: "client_secret", value: config.clientSecret),
        ]
        guard let requestURL = c.url else {
            throw StorageError.invalidOperation
        }
        var req = URLRequest(url: requestURL)
        req.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        return try await sendOAuth(req, as: BaiduPanTokenResponse.self, returnsTokenEnvelope: true)
    }

    /// 授权成功后落库（仅写凭据，不拉取会员信息）。
    /// - 抛 `authenticationFailed`：授权响应缺少 access_token/refresh_token。
    /// - 注意：appex 凭据克隆/域创建路径请直接调用 `tokenStore.saveAuthorized`，不经过本方法。
    public func persistAuthorized(_ token: BaiduPanTokenResponse) throws {
        guard let access = token.access_token, !access.isEmpty,
              let refresh = token.refresh_token, !refresh.isEmpty else {
            // 仅打印字段缺失布尔，禁止输出 token 明文
            Logger.shared.error(.system, "❌ [BaiduPan] persistAuthorized rejected: access_token empty=\(token.access_token?.isEmpty ?? true), refresh_token empty=\(token.refresh_token?.isEmpty ?? true)")
            throw StorageError.authenticationFailed
        }
        try tokenStore.saveAuthorized(
            vaultID: vaultID,
            appID: config.appID,
            clientID: config.appKey,
            accessToken: access,
            refreshToken: refresh,
            expiresIn: token.expires_in ?? 2592000
        )
    }

    /// 授权完成封装（App 用户授权路径专用）。
    /// 顺序：① `persistAuthorized` 同步落凭据入加密 db（baidupan_tokens）；
    ///       ② `userInfo()` 拉 vip_type 入 baidupan_user_info（D-08 授权触发，单源经 `storeUserInfo`）。
    /// - persistAuthorized 失败（缺 access/refresh）→ 抛 `authenticationFailed`，凭据未落库。
    /// - userInfo 失败 → 凭据已落库，**不回滚**（凭据有效，vip_type 挂载时由 `BaiduPanStorageClient` 自动补取）；
    ///   记日志后 rethrow，供调用方提示「授权成功，会员信息稍后刷新」。
    /// - appex 凭据克隆路径维持直接调用 `tokenStore.saveAuthorized`，不走本封装（避免 6 处同步调用点改 async）。
    public func completeAuthorization(_ token: BaiduPanTokenResponse) async throws {
        // 1. 先落凭据（同步，可能抛 authenticationFailed）
        try persistAuthorized(token)
        // 2. 再拉会员信息取 vip_type（复用既有 userInfo()，含 quota 往返；单源写 baidupan_user_info）
        do {
            _ = try await userInfo()
        } catch {
            Logger.shared.warning(.system, "⚠️ [BaiduPan] membership lookup failed after authorization (credentials persisted; retry on mount): \(error.localizedDescription)")
            throw error
        }
    }

    // MARK: - 列举

    /// A connectivity probe needs only one item, not a full traversal.
    func probeRootDirectory() async throws {
        let root = try fence.resolve("/")
        let url = try await buildAuthURL("\(Self.apiBase)/xpan/file", [
            URLQueryItem(name: "method", value: "list"),
            URLQueryItem(name: "dir", value: root),
            URLQueryItem(name: "start", value: "0"),
            URLQueryItem(name: "limit", value: "1"),
            URLQueryItem(name: "folder", value: "0"),
        ])
        let response = try await authenticatedGET(url: url, as: BaiduPanListResponse.self)
        guard response.list != nil else {
            throw StorageError.serverError(statusCode: 502, message: "BaiduPan root probe response missing list")
        }
    }

    /// `method=list`，按 start/limit 循环分页。
    /// ⚠️ 中途失败必须抛错——返回部分结果会让同步引擎把未列出的本地记录误判为"远端已删除"。
    public func listDirectory(_ logicalPath: String) async throws -> [BaiduPanFileItem] {
        let remote = try fence.resolve(logicalPath)
        var results: [BaiduPanFileItem] = []
        var start = 0
        let pageSize = 1000

        while true {
            let url = try await buildAuthURL("\(Self.apiBase)/xpan/file", [
                URLQueryItem(name: "method", value: "list"),
                URLQueryItem(name: "dir", value: remote),
                URLQueryItem(name: "order", value: "name"),
                URLQueryItem(name: "start", value: String(start)),
                URLQueryItem(name: "limit", value: String(pageSize)),
                URLQueryItem(name: "web", value: "0"),
                URLQueryItem(name: "folder", value: "0"),
            ])
            let resp: BaiduPanListResponse = try await authenticatedGET(url: url, as: BaiduPanListResponse.self)
            // 方案 A 加固（REQ001-A.2.1）：errno==0 但 list 字段缺失=服务端契约违反的畸形响应，
            // 此前 `?? []` 会造出空页被下方判终 break → 静默部分返回。显式 fail-closed：
            // map(errno:-1) 落 BaiduPanErrorMapping.map default 分支 → .serverError(500)。
            guard let page = resp.list else {
                throw BaiduPanErrorMapping.map(errno: -1, errmsg: "malformed list response: errno=0 but list missing")
            }
            results.append(contentsOf: page)

            if page.count < pageSize { break }
            start += pageSize
            if start > 1_000_000 { throw StorageError.networkError("BaiduPan listing did not terminate") }
        }
        return results
    }

    // MARK: - 元信息 / dlink

    /// 查询文件元信息与 dlink（通过 search / listDirectory / filemetas 官方组合协议实现）
    public func meta(remotePath: String, withDlink: Bool) async throws -> BaiduPanFileItem? {
        try fence.assertWithinFence(remotePath)
        
        // 1. 应用根目录自身始终视为存在并返回虚拟条目
        if remotePath == fence.prefix {
            return BaiduPanFileItem(
                fs_id: 0,
                path: fence.prefix,
                server_filename: fence.appFolderName,
                filename: nil,
                size: 0,
                isdir: 1,
                md5: nil,
                server_ctime: 0,
                server_mtime: 0,
                local_ctime: 0,
                local_mtime: 0,
                category: 6,
                dlink: nil,
                errno: 0
            )
        }

        let parentRemote = (remotePath as NSString).deletingLastPathComponent
        let targetName = (remotePath as NSString).lastPathComponent
        guard !targetName.isEmpty else { return nil }

        var item: BaiduPanFileItem? = nil

        // 2. 尝试利用 search 快速单项检索
        if parentRemote.hasPrefix(fence.prefix) {
            let searchURL = try await buildAuthURL("\(Self.apiBase)/xpan/file", [
                URLQueryItem(name: "method", value: "search"),
                URLQueryItem(name: "dir", value: parentRemote),
                URLQueryItem(name: "key", value: targetName),
                URLQueryItem(name: "recursion", value: "0"),
                URLQueryItem(name: "web", value: "0"),
            ])
            // DEF-071（R-2A）：try?→try await 透传——网络/鉴权/5xx 不再降级为 nil（fail-closed，
            // 对齐 L395 listDirectory 自证原则 + DEF-019/098/110 先例）。search 返回空命中（errno 0
            // 但 list 为空）仍落 item=nil 继续后续阶段；仅「全部探测成功但未命中」才 return nil。
            let resp = try await authenticatedGET(url: searchURL, as: BaiduPanListResponse.self)
            item = resp.list?.first(where: { ($0.server_filename ?? $0.filename) == targetName || $0.path == remotePath })
        }

        // 3. 兜底回退：若 search 未命中，通过列举父目录子项查找
        if item == nil && parentRemote.hasPrefix(fence.prefix) {
            let parentLogical = fence.toLogicalPath(parentRemote)
            // DEF-071（R-2A）：listDirectory 本身已 fail-closed（L395 自证），其 throw 现透传不再吞。
            let list = try await listDirectory(parentLogical)
            item = list.first(where: { $0.name == targetName || $0.path == remotePath })
        }

        // 4. 若上述均未命中（如在只拦截 method=meta 的 Mock 环境下），尝试兼容查询
        if item == nil {
            let legacyURL = try await buildAuthURL("\(Self.apiBase)/xpan/file", [
                URLQueryItem(name: "method", value: "meta"),
                URLQueryItem(name: "path", value: remotePath),
                URLQueryItem(name: "dlink", value: withDlink ? "1" : "0"),
            ])
            // DEF-071（R-2A）：method=meta 兼容查询错误现透传（不再 try? 吞为 nil）。
            let legacyResp = try await authenticatedGET(url: legacyURL, as: BaiduPanMetaResponse.self)
            item = legacyResp.list?.first
        }

        guard let foundItem = item else { return nil }

        // 5. 若需要 dlink 且当前尚未包含 dlink (且非目录)
        if withDlink && !foundItem.isDirectory && (foundItem.dlink ?? "").isEmpty {
            if let fsID = foundItem.fs_id {
                let metasURL = try await buildAuthURL("\(Self.multimediaBase)", [
                    URLQueryItem(name: "method", value: "filemetas"),
                    URLQueryItem(name: "fsids", value: "[\(fsID)]"),
                    URLQueryItem(name: "dlink", value: "1"),
                ])
                // DEF-071（R-2A）：filemetas 取 dlink 错误现透传——网络故障不应降级为「无 dlink」
                // （否则 resolveDlink L531 误判 notFound）。保留 if let detailed/dl 对真可选绑定命中判断。
                let metaResp = try await authenticatedGET(url: metasURL, as: BaiduPanMetaResponse.self)
                if let detailed = metaResp.list?.first,
                   let dl = detailed.dlink, !dl.isEmpty {
                    return detailed
                }
            }
            // 兼容降级：若 filemetas 未返回 dlink，尝试从 legacy meta 获取
            let legacyURL = try await buildAuthURL("\(Self.apiBase)/xpan/file", [
                URLQueryItem(name: "method", value: "meta"),
                URLQueryItem(name: "path", value: remotePath),
                URLQueryItem(name: "dlink", value: "1"),
            ])
            // DEF-071（R-2A）：legacy meta 降级取 dlink 错误现透传（同 filemetas 理由）。
            let legacyResp = try await authenticatedGET(url: legacyURL, as: BaiduPanMetaResponse.self)
            if let detailed = legacyResp.list?.first,
               let dl = detailed.dlink, !dl.isEmpty {
                return detailed
            }
        }

        return foundItem
    }

    /// 获取并缓存 dlink（8 小时有效，提前 5 分钟失效）
    public func resolveDlink(remotePath: String) async throws -> String {
        try await resolveDlinkWithItem(remotePath: remotePath).dlink
    }

    /// 获取 dlink 并返回未命中缓存时顺带查询到的文件元信息（单次 meta 往返兼得 ETag，避免调用方重复 search）。
    public func resolveDlinkWithItem(remotePath: String) async throws -> (dlink: String, etag: String?) {
        if let cached = tokenStore.cachedDlink(path: dlinkKey(remotePath)) {
            return (cached.dlink, nil)
        }
        guard let item = try await meta(remotePath: remotePath, withDlink: true),
              let dlink = item.dlink, !dlink.isEmpty else {
            throw StorageError.notFound
        }
        tokenStore.storeDlink(path: dlinkKey(remotePath), dlink: dlink, fsID: item.fs_id ?? 0)
        return (dlink, item.synthesizedETag())
    }

    // MARK: - 创建 / 检查目录

    /// 检查指定远程物理路径是否为有效存在的目录
    public func checkDirectoryExists(remotePath: String) async throws -> Bool {
        try fence.assertWithinFence(remotePath)
        if remotePath == fence.prefix { return true }
        let url = try await buildAuthURL("\(Self.apiBase)/xpan/file", [
            URLQueryItem(name: "method", value: "list"),
            URLQueryItem(name: "dir", value: remotePath),
            URLQueryItem(name: "limit", value: "1"),
            URLQueryItem(name: "folder", value: "0"),
        ])
        do {
            let resp: BaiduPanListResponse = try await authenticatedGET(url: url, as: BaiduPanListResponse.self)
            return (resp.errno ?? 0) == 0
        } catch StorageError.notFound {
            return false
        } catch {
            // DEF-071（B0-F20）：catch-all 把网络/鉴权/429/5xx 吞为 false → 调用方误判目录不存在。
            // 改透传非 notFound 错误（fail-closed）；notFound→false 保留（目录不存在语义正确）。
            throw error
        }
    }

    @discardableResult
    // D-04a：rtype 默认 1→0（官方语义=冲突时失败，让 errno=-8 冒泡为 412「已存在」，而非 rtype=1 静默重命名）
    // D-04e：显式 mode=1（AD-30 R-3，声明手动创建来源，对齐官方示例 api-reference L1043）
    public func createFolder(remotePath: String, rtype: Int = 0) async throws -> UInt64? {
        try fence.assertWithinFence(remotePath)
        let url = try await buildAuthURL("\(Self.apiBase)/xpan/file", [
            URLQueryItem(name: "method", value: "create"),
            ])
        let resp: BaiduPanCreateResponse = try await formPOST(url: url, body: [
            "path": remotePath,
            "isdir": "1",
            "rtype": String(rtype),
            "mode": "1",
        ], as: BaiduPanCreateResponse.self)
        return resp.fs_id
    }

    // MARK: - 文件管理（复制 / 移动 / 重命名 / 删除）

    struct FileManagerEntry: Encodable {
        let path: String
        let dest: String?
        let newname: String?
    }

    /// 单条操作强制同步（async=0），以便直接拿到 `info[].errno`。
    /// ⚠️ 与 WebDAV 207 同样的陷阱：顶层 errno == 0 **不代表**全部成功，必须逐项校验。
    /// DEF-128：新增 `retryOnTokenExpiry` 闸门参数（默认 true，递归时传 false）——与 performGET /
    /// performFormPOST 的 retryOnTokenExpiry 范式对称，堵死原无计数尾递归的无限循环。
    func fileManager(opera: String, entries: [FileManagerEntry], ondup: String?, retryOnTokenExpiry: Bool = true) async throws {
        try limiter.checkServerCooldown()
        var filelist: [[String: String]] = []
        for e in entries {
            var dict: [String: String] = ["path": e.path]
            if let dest = e.dest { dict["dest"] = dest }
            if let newname = e.newname { dict["newname"] = newname }
            filelist.append(dict)
        }
        guard let jsonData = try? JSONSerialization.data(withJSONObject: filelist),
              let json = String(data: jsonData, encoding: .utf8) else {
            throw StorageError.invalidOperation
        }

        let url = try await buildAuthURL("\(Self.apiBase)/xpan/file", [
            URLQueryItem(name: "method", value: "filemanager"),
            URLQueryItem(name: "opera", value: opera),
        ])
        var req = makeRequest(url)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var body: [String: String] = ["async": "0", "filelist": json]
        if let ondup { body["ondup"] = ondup }
        var components = URLComponents()
        components.queryItems = body.map { URLQueryItem(name: $0.key, value: $0.value) }
        req.httpBody = components.percentEncodedQuery?.data(using: .utf8)

        try await prepareDriveRequest()
        let (data, response) = try await session.data(for: req)
        let http = try validateHTTP(response, operation: "filemanager")
        let envelope = try decode(BaiduPanResponse.self, from: data)
        // DEF-128：尾递归闸门——原实现 forceRefresh 后无计数尾递归 return fileManager(...)，
        // errno 持续失效时无限循环打满 API 叠加限流。补布尔闸（已刷新过一次则不再递归直接抛），
        // 与 performGET:185 / performFormPOST:229 的 retryOnTokenExpiry:false 递归范式对称。
        if let errno = envelope.errno, errno != 0, BaiduPanErrorMapping.shouldRefreshToken(errno: errno) {
            guard retryOnTokenExpiry else {
                Logger.shared.error(.system, "❌ [BaiduPan] fileManager token-refresh gate tripped (errno \(errno) persists after one refresh), aborting to avoid infinite recursion")
                throw StorageError.authenticationFailed
            }
            try await forceRefresh()
            return try await fileManager(opera: opera, entries: entries, ondup: ondup, retryOnTokenExpiry: false)
        }
        try throwIfFailed(data, operation: "filemanager", http: http)

        let resp = try decode(BaiduPanFileManagerResponse.self, from: data)
        // Gap-3 加固（REQ001-A.2.5）：info==nil/[]（含 taskid 异步泄漏）时 `?? []` 会静默成功，
        // 顶层 errno==0 不代表逐项确认。显式 fail-closed（对齐 A.2.1 L404 先例）：
        // map(errno:-1) 落 BaiduPanErrorMapping.map default 分支 → .serverError(500)。
        guard let info = resp.info, !info.isEmpty else {
            throw BaiduPanErrorMapping.map(errno: -1, errmsg: "filemanager \(opera) returned no per-item info (possibly async taskid leak)")
        }
        for item in info {
            if let e = item.errno, e != 0 {
                // 逐项失败：映射为对应错误，保留该路径信息
                var mapped = BaiduPanErrorMapping.map(errno: e, errmsg: envelope.errmsg)
                if case .serverError(let code, let message) = mapped {
                    mapped = .serverError(statusCode: code, message: "\(message) [\(item.path ?? "?")]")
                }
                throw mapped
            }
        }
    }

    public func move(from source: String, to dest: String, newname: String?) async throws {
        try await fileManager(opera: "move", entries: [.init(path: source, dest: dest, newname: newname)], ondup: "fail")
    }

    public func copy(from source: String, to dest: String, newname: String?) async throws {
        try await fileManager(opera: "copy", entries: [.init(path: source, dest: dest, newname: newname)], ondup: "fail")
    }

    public func rename(path: String, newname: String) async throws {
        try await fileManager(opera: "rename", entries: [.init(path: path, dest: nil, newname: newname)], ondup: "fail")
    }

    public func delete(remotePath: String) async throws {
        // 111 退避循环（AD-38 R-1α：对齐 WebDAVRetryPolicy 节奏=3 次/1s→2s→4s）
        // 111=服务端忙碌（"有其他异步任务正在执行"），退避后重发同一删除请求幂等安全（async=0 同步执行）。
        let maxRetries = 3
        var retries = 0
        var backoff: UInt64 = 1_000_000_000 // 1秒，对齐 WebDAVRetryPolicy
        // DEF-128 同款单次闸门：token 过期刷新一次后，若再次遇到 token 过期 errno 直接抛错，
        // 不再递归 forceRefresh。否则「token 过期 + 无 refreshToken」（bootstrap 手填 access token
        // 场景）时，forceRefresh 会返回过期 token → 重发 → 再过期 → 无限循环打满 API。
        // 与 fileManager L731-737 / performGET L194 / performFormPOST L238 的 retryOnTokenExpiry:false
        // 单次重试范式对称。抛出的 authenticationFailed 交 Sync 层 RetryWait 接手（AD-38 R-6α）。
        var tokenRefreshed = false
        while true {
            do {
                try fence.assertWithinFence(remotePath)
                try limiter.checkServerCooldown()
                let encoded = try JSONSerialization.data(withJSONObject: [remotePath])
                guard let json = String(data: encoded, encoding: .utf8) else { throw StorageError.invalidOperation }
                let url = try await buildAuthURL("\(Self.apiBase)/xpan/file", [
                    URLQueryItem(name: "method", value: "filemanager"),
                    URLQueryItem(name: "opera", value: "delete"),
                ])
                var req = makeRequest(url)
                req.httpMethod = "POST"
                req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
                var components = URLComponents()
                components.queryItems = [
                    URLQueryItem(name: "async", value: "0"),
                    URLQueryItem(name: "filelist", value: json),
                ]
                req.httpBody = components.percentEncodedQuery?.data(using: .utf8)
                try await prepareDriveRequest()
                let (data, response) = try await session.data(for: req)
                let http = try validateHTTP(response, operation: "delete")
                let envelope = try decode(BaiduPanResponse.self, from: data)
                if let errno = envelope.errno, errno != 0, BaiduPanErrorMapping.shouldRefreshToken(errno: errno) {
                    // DEF-128 同款闸门：已刷新过一次仍过期 → 抛错，避免「过期 token + 无 refreshToken」无限循环。
                    guard !tokenRefreshed else {
                        Logger.shared.error(.system, "❌ [BaiduPan] delete token-refresh gate tripped (errno \(errno) persists after one refresh), aborting to avoid infinite loop")
                        throw StorageError.authenticationFailed
                    }
                    tokenRefreshed = true
                    Logger.shared.warning(.system, "⚠️ [BaiduPan] Token expired during delete (errno \(errno)), refreshing and retrying...")
                    try await forceRefresh()
                    // AD-38 R-7α：Token 刷新优先且不重置退避计数——continue 同一循环，retries/backoff 保持。
                    continue
                }
                try throwIfFailed(data, operation: "delete", http: http)
                let resp = try decode(BaiduPanFileManagerResponse.self, from: data)
                // Gap-3 加固（同族，REQ001-A.2.5）：delete 路径同样对 info==nil/[] fail-closed。
                guard let info = resp.info, !info.isEmpty else {
                    throw BaiduPanErrorMapping.map(errno: -1, errmsg: "filemanager delete returned no per-item info (possibly async taskid leak)")
                }
                for item in info {
                    if let e = item.errno, e != 0 {
                        // AD-38 R-3α：百度删除幂等——notFound（-9/31066）视为已删除成功（删不存在不抛错）。
                        if e == -9 || e == 31066 { continue }
                        throw BaiduPanErrorMapping.map(errno: e, errmsg: envelope.errmsg)
                    }
                }
                return // 成功，退出退避循环
            } catch {
                // T-8：取消优先，立即中止不继续退避。
                if Task.isCancelled { throw CancellationError() }
                // AD-38 R-1α：仅 111→503 退避（R-5β isTransient 工具含 429，但本循环仅对 111 退避；频控 429 留 Sync 层 RetryWait）。
                // errno 111 是 BaiduPanErrorMapping 中映射到 503 的唯一来源，statusCode==503 即等价于「111 来源」类型化判定。
                if let se = error as? StorageError, case .serverError(let statusCode, _) = se, statusCode == 503, retries < maxRetries {
                    retries += 1
                    Logger.shared.warning(.system, "⚠️ [BaiduPan] delete received transient errno 111; retrying after backoff \(retries)/\(maxRetries)...")
                    try await Task.sleep(nanoseconds: backoff)
                    backoff *= 2
                    continue
                }
                // 非瞬态或退避达上限，向上抛出（Sync 层 RetryWait 接手，AD-38 R-6α 交叉引用不吸收）。
                throw error
            }
        }
    }

    // MARK: - 用户信息

    public func userInfo() async throws -> BaiduPanUserInfoResponse {
        let url = try await buildAuthURL("\(Self.apiBase)/xpan/nas", [
            URLQueryItem(name: "method", value: "uinfo"),
            URLQueryItem(name: "vip_version", value: "v2"),
        ])
        let resp = try await authenticatedGET(url: url, as: BaiduPanUserInfoResponse.self)
        let tier = BaiduPanTier(vipType: resp.vip_type ?? 0)
        let quota = try? await quota()
        tokenStore.storeUserInfo(
            vaultID: vaultID,
            uk: resp.uk,
            baiduName: resp.baidu_name,
            netdiskName: resp.netdisk_name,
            vipType: tier.rawValue,
            total: quota?.total,
            used: quota?.used
        )
        return resp
    }

    /// 容量查询走 `/api/quota`，**不带** method 参数
    public func quota() async throws -> BaiduPanQuotaResponse {
        let url = try await buildAuthURL(Self.quotaBase, [])
        return try await authenticatedGET(url: url, as: BaiduPanQuotaResponse.self)
    }

    public func cachedTier() -> BaiduPanTier? { tokenStore.cachedTier(vaultID: vaultID) }

    /// REQ001-A.2.7：容量缓存读取器便利门面（TTL 15min / 0 值 nil 化，语义见 BaiduPanTokenStore.cachedQuota）
    public func cachedQuota() -> (total: Int64, used: Int64)? { tokenStore.cachedQuota(vaultID: vaultID) }
}

// MARK: - 日志脱敏（DEF-153）

/// 日志 URL 脱敏：query 中敏感参数（access_token / refresh_token / client_secret / code）的值
/// 替换为 `***len<N>` 掩码（AD-63 R-1=B 案：留参名+长度调试信号，对齐本文件既有 accessLen= 脱敏范式），
/// 其余参数原样保留。fail-closed：URLComponents 解析失败只返回 `url.path`，绝不回退完整 URL 串。
/// 红线：access_token 明文落日志违反 AGENTS.md「日志不得输出明文机密」。
func redactedURLForLog(_ url: URL) -> String {
    guard var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
        return url.path
    }
    let sensitiveNames: Set<String> = ["access_token", "refresh_token", "client_secret", "code"]
    guard let items = components.queryItems else {
        return components.string ?? url.path
    }
    var hasSensitive = false
    let maskedItems = items.map { item -> URLQueryItem in
        guard sensitiveNames.contains(item.name.lowercased()) else { return item }
        hasSensitive = true
        return URLQueryItem(name: item.name, value: "***len\(item.value?.count ?? 0)")
    }
    guard hasSensitive else {
        return components.string ?? url.path
    }
    components.queryItems = maskedItems
    return components.string ?? url.path
}

/// 日志 Body 预览：非 UTF-8 保留 `<non-utf8 N bytes>` 兜底语义；
/// UTF-8 → 前缀截断（默认 512 字符，AD-63 R-2 裁决）+ `"dlink"` JSON 值掩码（dlink=带签名下载 URL，
/// 等同数据访问凭据；简单字符串替换，不引入 JSON 重序列化）+ 总长标注 `(total N bytes)` 保调试。
func bodyPreviewForLog(_ data: Data, limit: Int = 512) -> String {
    guard let raw = String(data: data, encoding: .utf8) else {
        return "<non-utf8 \(data.count) bytes>"
    }
    let preview = raw.count > limit ? String(raw.prefix(limit)) : raw
    // dlink 值掩码："dlink":"<值>" → "dlink":"***"
    let key = #""dlink"\s*:\s*""#
    var masked = ""
    var cursor = preview.startIndex
    while let range = preview.range(of: key, options: .regularExpression, range: cursor..<preview.endIndex) {
        masked += String(preview[cursor..<range.upperBound])
        let valueStart = range.upperBound
        if let endQuote = preview[valueStart...].firstIndex(of: "\"") {
            masked += "***"
            cursor = endQuote
        } else {
            // 截断 Body 中无收尾引号：掩到尾
            masked += "***"
            cursor = preview.endIndex
        }
    }
    masked += String(preview[cursor...])
    return masked + " (total \(data.count) bytes)"
}