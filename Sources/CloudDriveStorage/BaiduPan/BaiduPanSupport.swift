//
//  BaiduPanSupport.swift
//  CloudDriveStorage
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  百度网盘支撑组件：会员档位 (Tier)、路径围栏 (Fence)、限流器 (RateLimiter)、错误码映射 (ErrorMapping)
//

import Foundation
import CloudDriveContracts
import CloudDriveSupport

// MARK: - 会员档位 (Tier)

/// 用户 VIP 档位，决定单文件上传上限与分片大小
public enum BaiduPanTier: Int, Sendable, Codable, Equatable {
    case standard = 0
    case vip = 1
    case svip = 2

    public init(vipType: Int) {
        self = BaiduPanTier(rawValue: vipType) ?? .standard
    }

    /// 单个分片上传大小（普通 4MB，会员 16MB，超级会员 32MB）
    public var sliceSize: Int64 {
        switch self {
        case .standard: return 4 * 1024 * 1024
        case .vip:      return 16 * 1024 * 1024
        case .svip:     return 32 * 1024 * 1024
        }
    }

    /// 单文件上传大小硬上限（普通 4GB，会员 10GB，超级会员 20GB）
    public var maxFileSize: Int64 {
        switch self {
        case .standard: return 4 * 1024 * 1024 * 1024
        case .vip:      return 10 * 1024 * 1024 * 1024
        case .svip:     return 20 * 1024 * 1024 * 1024
        }
    }

    /// 远端回收站保留天数（NFR-7：普通/普通会员 10 天，SVIP 180 天；vip_type=1 按普通用户，N-06）
    public var recycleBinRetentionDays: Int {
        switch self {
        case .standard, .vip: return 10
        case .svip:           return 180
        }
    }

    public var displayName: String {
        switch self {
        case .standard: return "普通用户"
        case .vip:      return "普通会员"
        case .svip:     return "超级会员 (SVIP)"
        }
    }
}

// MARK: - 路径围栏 (Fence)

/// 百度网盘第三方应用目录围栏 `/apps/{appFolderName}`
public struct BaiduPanPathFence: Sendable {
    public let appFolderName: String

    public init(appFolderName: String) {
        let clean = appFolderName.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        self.appFolderName = clean.isEmpty ? "CloudDrive" : clean
    }

    public var prefix: String {
        "/apps/\(appFolderName)"
    }

    /// 将逻辑路径（如 `/vault/data.c9r`）转换为百度网盘远程物理路径（幂等安全，防重复前缀）
    public func resolve(_ logicalPath: String) throws -> String {
        let trimmed = logicalPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed.isEmpty {
            return prefix
        }
        let cleanPrefix = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        if trimmed == cleanPrefix {
            return prefix
        }
        if trimmed.hasPrefix(cleanPrefix + "/") {
            return "/" + trimmed
        }
        return "\(prefix)/\(trimmed)"
    }

    /// 将百度网盘物理路径转换为逻辑路径（安全清理所有围栏前缀）
    public func toLogicalPath(_ remotePath: String) -> String {
        var current = remotePath
        let cleanPrefix = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        while true {
            let trimmed = current.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            if trimmed == cleanPrefix || trimmed.isEmpty {
                return "/"
            }
            if trimmed.hasPrefix(cleanPrefix + "/") {
                let sub = String(trimmed.dropFirst(cleanPrefix.count))
                current = sub.hasPrefix("/") ? sub : "/" + sub
            } else {
                return current.hasPrefix("/") ? current : "/" + current
            }
        }
    }

    /// 校验远程路径是否在围栏内
    public func assertWithinFence(_ remotePath: String) throws {
        let trimmed = remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let cleanPrefix = prefix.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        guard trimmed == cleanPrefix || trimmed.hasPrefix(cleanPrefix + "/") else {
            throw StorageError.permissionDenied
        }
    }

    /// 文件名有效性检测（禁止包含 `/\:*?"<>|` 等非法字符）
    public static func isValidFileName(_ name: String) -> Bool {
        guard !name.isEmpty, name != ".", name != ".." else { return false }
        let illegal = CharacterSet(charactersIn: "/\\:*?\"<>|")
        return name.rangeOfCharacter(from: illegal) == nil
    }
}

// MARK: - 限流器 (RateLimiter)

/// Cross-process start gate. The private file is only an eight-byte monotonic
/// timestamp, not an account identifier, URL, or persistent request log.
struct BaiduPanSharedStartGate: Sendable {
    let directory: URL
    let fileName: String
    let interval: UInt64

    /// Returns the wait in nanoseconds, zero for a reserved start, or nil on
    /// unavailable shared storage (the caller still has a per-process gate).
    func reserveOrWait(at now: UInt64? = nil) -> UInt64? {
        let path = directory.appendingPathComponent(fileName).path
        let fd = path.withCString { open($0, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600) }
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var result: Int32
        repeat { result = flock(fd, LOCK_EX) } while result != 0 && errno == EINTR
        guard result == 0 else { return nil }
        defer { _ = flock(fd, LOCK_UN) }
        let width = MemoryLayout<UInt64>.size
        var lastStart: UInt64 = 0
        // Capture production time after acquiring the lock; an earlier value
        // might predate a start reserved by a different process.
        let current = now ?? DispatchTime.now().uptimeNanoseconds
        if pread(fd, &lastStart, width, 0) == width {
            if current >= lastStart, current - lastStart < interval {
                return interval - (current - lastStart)
            }
            if lastStart > current, lastStart - current <= interval {
                return interval
            }
        }
        var reserved = current
        return pwrite(fd, &reserved, width, 0) == width ? 0 : nil
    }
}

/// 客户端请求频率保护器，防止触发 31034 / 20012 / -55 频控，并向统一抽象层上报限流快照；
/// 同时在 App 与 FileProvider 扩展之间共享短暂服务端频控冷却窗口，避免双进程并发重试风暴拉长百度封控时间。
public final class BaiduPanRateLimiter: @unchecked Sendable {
    private let maxRequestsPerMinute: Int
    private let maxRequestsPerDay: Int
    private let vaultID: String?
    private var minuteTimestamps: [Date] = []
    private var dayTimestamps: [Date] = []
    private var cooldownUntil: Date?
    private var lastKind: StorageRateLimitKind = .unknown
    private var lastErrorMessage: String?
    private let lock = NSLock()

    // Only non-secret scheduling metadata is shared. Lock a separate stable inode
    // so atomic state replacement is visible immediately to both app and appex.
    private struct SharedCooldown: Codable {
        let until: Date
        let streak: Int
        let errno: Int
    }
    private static let defaultStateDirectory = CloudDrivePaths.sharedDirectory
    private let stateDirectory: URL?
    private var localServerCooldown: SharedCooldown?

    public init(maxRequestsPerMinute: Int = 600, maxRequestsPerDay: Int = 50_000,
                vaultID: String? = nil, stateDirectory: URL? = nil) {
        self.maxRequestsPerMinute = maxRequestsPerMinute
        self.maxRequestsPerDay = maxRequestsPerDay
        self.vaultID = vaultID
        self.stateDirectory = stateDirectory ?? (ProcessInfo.processInfo.processName == "CloudDriveTestsRunner" ? nil : Self.defaultStateDirectory)
    }

    private func withSharedCooldown<T>(_ operation: (URL, SharedCooldown?) -> T) -> T? {
        guard let stateDirectory else { return nil }
        let lockURL = stateDirectory.appendingPathComponent("baidu-cooldown.lock")
        let fd = lockURL.path.withCString { open($0, O_CREAT | O_RDWR | O_NOFOLLOW, 0o600) }
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var result: Int32
        repeat { result = flock(fd, LOCK_EX) } while result != 0 && errno == EINTR
        guard result == 0 else { return nil }
        defer { _ = flock(fd, LOCK_UN) }
        let url = stateDirectory.appendingPathComponent("baidu-cooldown.json")
        let stored = (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode(SharedCooldown.self, from: $0) }
        return operation(url, stored)
    }

    private func serverCooldownLocked() -> SharedCooldown? {
        let shared = withSharedCooldown { _, stored in stored } ?? nil
        return [shared, localServerCooldown].compactMap { $0 }.max { $0.until < $1.until }
    }

    private func waitError(until: Date, now: Date) -> StorageError {
        let remaining = max(1, Int(until.timeIntervalSince(now).rounded(.up)))
        return .serverError(statusCode: 429, message: "触发接口频控限制: 服务端冷却退避中，约 \(remaining)s 后恢复请求")
    }

    /// With a cached download URL the control API is skipped, but cooldown still applies.
    func checkServerCooldown(now: Date = Date()) throws {
        lock.lock()
        defer { lock.unlock() }
        if let server = serverCooldownLocked(), server.until > now {
            throw waitError(until: server.until, now: now)
        }
    }

    public func consume(now: Date = Date()) throws {
        lock.lock()
        defer { lock.unlock() }

        pruneLocked(now: now)
        if let server = serverCooldownLocked(), server.until > now {
            throw waitError(until: server.until, now: now)
        }
        if minuteTimestamps.count >= maxRequestsPerMinute {
            lastKind = .localQuotaExceeded
            lastErrorMessage = "已达本地每分钟请求上限（\(maxRequestsPerMinute) 次/分钟）"
            cooldownUntil = minuteTimestamps.first?.addingTimeInterval(60)
            throw StorageError.serverError(statusCode: 429, message: "BaiduPan per-minute rate limit exceeded")
        }
        if dayTimestamps.count >= maxRequestsPerDay {
            lastKind = .localQuotaExceeded
            lastErrorMessage = "已达本地每日请求上限（\(maxRequestsPerDay) 次/天）"
            cooldownUntil = dayTimestamps.first?.addingTimeInterval(86400)
            throw StorageError.serverError(statusCode: 429, message: "BaiduPan daily rate limit exceeded")
        }
        minuteTimestamps.append(now)
        dayTimestamps.append(now)
    }

    /// One in-flight success, an expired local timer, or a manual retry must not
    /// clear a newer server cooldown. The streak decays after ten quiet minutes.
    public func recordServerRateLimit(errno: Int, message: String?, retryAfter: TimeInterval? = nil,
                                      now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }

        func next(_ stored: SharedCooldown?) -> SharedCooldown {
            let prior = [stored, localServerCooldown].compactMap { $0 }.max { $0.until < $1.until }
            let streak = min(3, ((prior?.until ?? .distantPast).addingTimeInterval(600) > now ? (prior?.streak ?? 0) : 0) + 1)
            let base = [20.0, 45.0, 90.0][streak - 1]
            let serverMinimum = retryAfter.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil } ?? 0
            let proposed = now.addingTimeInterval(max(base * Double.random(in: 1.0...1.2), serverMinimum))
            if let prior, prior.until > proposed {
                return SharedCooldown(until: prior.until, streak: streak, errno: prior.errno)
            }
            return SharedCooldown(until: proposed, streak: streak, errno: errno)
        }
        localServerCooldown = withSharedCooldown { url, stored in
            let state = next(stored)
            if let data = try? JSONEncoder().encode(state) {
                try? data.write(to: url, options: .atomic)
            }
            return state
        } ?? next(nil)
        _ = message // Never persist remote messages; they can include private paths.
    }

    /// 导出统一抽象层限流快照
    public func snapshot(now: Date = Date()) -> StorageRateLimitInfo {
        lock.lock()
        defer { lock.unlock() }

        pruneLocked(now: now)
        let server = serverCooldownLocked().flatMap { $0.until > now ? $0 : nil }
        let local = cooldownUntil.flatMap { $0 > now ? $0 : nil }
        let useServer = server.map { $0.until >= (local ?? .distantPast) } ?? false
        return StorageRateLimitInfo(
            kind: useServer ? (server?.errno == 6 ? .serverCooldown : .serverFrequencyLimit)
                : (local == nil ? .unknown : lastKind),
            retryAt: useServer ? server?.until : local,
            detail: useServer ? nil : (local == nil ? nil : lastErrorMessage),
            errorCode: useServer ? server.map { String($0.errno) } : nil,
            usedPerMinute: minuteTimestamps.count,
            maxPerMinute: maxRequestsPerMinute,
            usedPerDay: dayTimestamps.count,
            maxPerDay: maxRequestsPerDay
        )
    }

    private func pruneLocked(now: Date) {
        minuteTimestamps.removeAll { now.timeIntervalSince($0) > 60 }
        dayTimestamps.removeAll { now.timeIntervalSince($0) > 86400 }
        if let existing = cooldownUntil, existing <= now {
            cooldownUntil = nil
        }
    }
}

// MARK: - 错误码映射 (ErrorMapping)

public enum BaiduPanErrorMapping {
    public static let dlinkExpiredCode = 31360

    /// Retry-After can be a delay in seconds or an HTTP date.
    public static func httpRetryAfter(_ value: String?, now: Date = Date()) -> TimeInterval? {
        guard let value else { return nil }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if let seconds = Int32(trimmed), seconds >= 0 { return TimeInterval(seconds) }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: trimmed).map { max(0, $0.timeIntervalSince(now)) }
    }

    /// 是否为 Token 过期或鉴权失效，需要自动刷新 Token
    public static func shouldRefreshToken(errno: Int) -> Bool {
        switch errno {
        case -6:    // 身份验证失败 (Invalid Bduss / access_token 失效)
            return true
        case 20016: // access_token 已过期
            return true
        case 20017: // access_token 无效
            return true
        case 31045: // access_token 验证未通过
            return true
        default:
            return false
        }
    }

    // MARK: - 错误 taxonomy 分类（REQ001-A.2.9 / design §4.2+§4.4 / AD-54）

    /// 百度网盘端点错误字段白名单种类（R-08 / AD-54 R-5A 四-kind 白名单）。
    /// - `.standard`: errno/errmsg/show_msg 三字段（xpan/file、nas、quota、superfile2、dlink 等主流端点，在用✅）
    /// - `.locateUpload`: error_code/error_msg 二字段（d.pcs.baidu.com locateupload，在用✅）
    /// - `.iot`: error_no/newno 字段（iotqueryuinfo，未用❌——命中即 fatal 断言防静默吞错）
    /// - `.unisearch`: error_no/newno 字段（unisearch，未用❌——同 .iot）
    public enum BaiduPanEndpointKind: Sendable {
        case standard
        case locateUpload
        case iot
        case unisearch
    }

    /// 错误四级分类 + Unknown 桶（design §4.4 L273 行可执行化 / AD-54 R-1A）。
    /// - `.fatal`: 鉴权/权限/围栏/配置错误——暂停 vault 队列+通知（DR1-01：31326 表面 Fatal 但不触发重认证）
    /// - `.conflict412`: errno 驱动 412 通道（-8/31061），与 D-02/D-03 合成 ETag 通道共存
    /// - `.transient`: 频控/异步/DRM/可重试——退避不删除（退避数学=A.2.8 冻结区）
    /// - `.notFound`: 文件不存在——删除幂等链自动获益
    /// - `.unknown`: 官方表外码（含 legacy 例外渲染码）——按 Transient 处置+留痕+Logger.error 响亮上报
    public enum BaiduPanErrorCategory: Sendable, Equatable {
        case fatal
        case conflict412
        case transient
        case notFound
        case unknown
    }

    /// errno → 四级分类单表（design §4.4 四集合+Unknown 桶；AD-54 R-2A：官方 api-ref §11.3 54 码=分类权威）。
    /// 此函数是 errno→category 的**唯一事实源**；`map()` 渲染委托此表（AD-54 R-1A 防双表漂移）。
    public static func classify(errno: Int) -> BaiduPanErrorCategory {
        switch errno {
        // Fatal 集（12 码）：token 四码 + 应用权限三码 + 权限/围栏 + 配置错误(31326)
        case -6, 20016, 20017, 31045,          // token 类（triggersReauth=true）
             20011, 20013, 20015,              // 应用权限类（G-1 闭合：原 default→500 永续重试，现 .fatal→.permissionDenied 挂起）
             31024, 20020, 31064, -7,          // 权限/围栏类
             31326:                             // DR1-01：防盗链=配置错误（Static Header UA），表面 Fatal 通知但不触发重认证
            return .fatal
        // Conflict 集（2 码）：errno 驱动 412 通道（与 D-02/D-03 合成 ETag 412 通道共存）
        case -8, 31061:
            return .conflict412
        // Transient 集：频控/异步/DRM/可重试
        case 31034, 20012, -55,                // 频控（A.2.8 已闭环 429 渲染；-55 = hit frequency ctrl）
             111,                               // 异步任务（A.2.6 已闭环 503 渲染）
             6,                                 // DRM 限制（A.2.8 已闭环 503+[errno:6] 渲染，retryAfter≥600s）
             133, 42211, 42212, 42214, 42905,  // 可重试错误（G-2 闭合：原 default→500，现 .transient→503+[errno:N]）
             31360:                              // dlink 过期（下载链自处理 410 渲染；classify=.transient 但 isTransient(410)=false 双层语义注记）
            return .transient
        // NotFound 集（5 码）：文件不存在
        case -3,                                // 文件不存在（G-2 闭合：原 default→500，现 .notFound）
             -9, 31066,                         // 文件或目录不存在/文件名不存在（既有 .notFound）
             31190,                             // 文件不存在/分片 size 不一致（G-2 闭合：原 .invalidOperation，现 .notFound）
             31649:                              // 字幕不存在（G-2 闭合：原 default→500，现 .notFound）
            return .notFound
        default:
            // Unknown 桶：官方表外码（含 legacy 例外渲染码 -10/2/31023/31355/31363/31362/31364/31365/0）
            // + 合成 -1（畸形响应 fail-closed，与真实 -1 权益过期碰撞但同落 Unknown 安全）
            // + 42213（官方标注不可重试，与 Unknown→Transient 规则张力——逐码注记，AD-54 R-7B 不提级）
            // Unknown → 按 Transient 处置 + [errno:N] 硬令牌留痕 + Logger.error 响亮上报（map() default 分支）
            return .unknown
        }
    }

    /// DR1-01 可执行化：Fatal 子类是否触发重认证流程。
    /// - true: token 四码（-6/20016/20017/31045）——进 OAuth refresh/重认证链
    /// - false: 配置/权限/围栏类 Fatal（20011/20013/20015/31024/20020/31064/-7/31326）——人工修复，不进重认证
    /// 31326 注记：防盗链=Static Header UA 配置错误（api-ref §11.5），表面 Fatal 级通知需人工修复 UA，triggersReauth=false（DR1-01）
    public static func triggersReauth(errno: Int) -> Bool {
        switch errno {
        case -6, 20016, 20017, 31045:
            return true
        default:
            return false
        }
    }

    /// 三套错误字段白名单解析器（design §4.2 / R-08 / AD-54 R-5A 四-kind 白名单）。
    /// 防静默吞错：非 .standard 端点（.iot/.unisearch）使用 error_no/newno 字段，
    /// 若误用通用 errno 解析器会因字段缺失而静默返 nil（当作成功）——R-08 红线。
    /// - Parameters:
    ///   - body: 原始 JSON 响应体
    ///   - endpoint: 端点种类（决定字段解析白名单）
    /// - Returns: `(code, message)` 错误码与消息；`nil` 表示成功（errno/error_code==0 或缺失）
    /// - Throws: `.iot`/`.unisearch` → `StorageError.invalidOperation`（防静默吞错）；畸形 JSON → `DecodingError`（不吞）
    public static func extractErrno(body: Data, endpoint: BaiduPanEndpointKind) throws -> (code: Int, message: String?)? {
        let decoder = JSONDecoder()
        switch endpoint {
        case .standard:
            // errno/errmsg/show_msg 三字段（+show_msg 兜底）；errno==0/nil → nil（成功）
            let resp = try decoder.decode(BaiduPanResponse.self, from: body)
            guard let errno = resp.errno, errno != 0 else { return nil }
            return (code: errno, message: resp.errmsg ?? resp.show_msg)
        case .locateUpload:
            // error_code/error_msg 二字段（locateupload 端点在用✅）；error_code==0/nil → nil（成功）
            let resp = try decoder.decode(BaiduPanLocateUploadResponse.self, from: body)
            guard let code = resp.error_code, code != 0 else { return nil }
            return (code: code, message: resp.error_msg)
        case .iot, .unisearch:
            // error_no/newno 字段（iotqueryuinfo/unisearch 未用❌）——命中即 fatal 断言防静默吞错（R-08）。
            // AD-54 R-6B：assertionFailure(DEBUG 陷阱) + throw（release 不崩，禁 fatalError/preconditionFailure）。
            // 注意：此分支绝不 return nil——非白名单端点不可静默当成功。
            assertionFailure("非白名单端点 \(endpoint) 命中 extractErrno：该端点使用 error_no/newno 字段，通用 errno 解析器会静默吞错（R-08）")
            throw StorageError.invalidOperation
        }
    }

    /// 将官方 errno 映射为体系统一的 StorageError。
    /// REQ001-A.2.9 重构：classify(errno:) 单表为 errno→category 唯一事实源（AD-54 R-1A），
    /// map() 委托 classify 渲染（防双表漂移）。T-PIN 钉板锁定 17 组既有渲染零漂移。
    public static func map(errno: Int, errmsg: String?) -> StorageError {
        let msg = errmsg ?? "errno: \(errno)"
        switch classify(errno: errno) {
        case .fatal:
            // 渲染双通道：token 四码→authenticationFailed（triggersReauth=true）；
            // 权限/围栏/配置→permissionDenied（triggersReauth=false，含 31326 DR1-01 配置错误、
            // 20011/20013/20015 G-1 闭合=原 default→500 永续重试→现 .permissionDenied 挂起）。
            if triggersReauth(errno: errno) {
                return .authenticationFailed
            }
            return .permissionDenied
        case .conflict412:
            // errno 驱动 412 通道（-8/31061）——load-bearing 文案「文件或目录已存在」逐字保持
            // （StorageClient createDirectory 幂等捕获契约 hasPrefix 判定依据，T-3b pinning）。
            return .serverError(statusCode: 412, message: "文件或目录已存在 (\(msg))")
        case .transient:
            switch errno {
            case 20012, 31034, -55:
                return .serverError(statusCode: 429, message: "触发接口频控限制: \(msg)")
            case 111:
                return .serverError(statusCode: 503, message: "有其他异步任务正在执行，请稍后重试")
            case 6:
                // A.2.8（AD-43 R-2 硬化变体）：DRM 限制，官方要求 10 分钟后重试（DR1-02）。
                // `[errno:6]` 是机器可读硬令牌（retryAfter 判定唯一依据），errmsg 非空也必须保留令牌。
                return .serverError(statusCode: 503, message: "百度网盘 DRM 限制 [errno:6]: \(msg)")
            case 31360:
                // dlink 过期（下载链自处理 410 渲染；classify=.transient 但 isTransient(410)=false 双层语义注记）
                return .serverError(statusCode: 410, message: "下载链接已过期 (dlink expired)")
            case 133, 42211, 42212, 42214, 42905:
                // G-2 闭合：原 default→500 永续重试，现 .transient→503+[errno:N] 硬令牌（isTransient(503)=true 获类型化瞬态）。
                // 硬令牌格式对齐 AD-43 R-2（retryAfter 查 [errno:6] 不含此 5 码→nil→默认退避）。
                return .serverError(statusCode: 503, message: "百度网盘可重试错误 [errno:\(errno)]: \(msg)")
            default:
                // classify=.transient 但无显式渲染分支——不应到达（classify 表与渲染表同步维护）。
                // 兜底=Unknown 渲染（防漏渲染静默成功）。
                Logger.shared.error(.system, "❌ [BaiduPan] Transient errno \(errno) has no explicit mapping; handling as Unknown: \(msg)")
                return .serverError(statusCode: 500, message: "百度网盘错误 [errno:\(errno)]: \(msg)")
            }
        case .notFound:
            // -9/31066 既有 .notFound；-3/31190/31649 G-2 闭合（原 500/invalidOperation/500→.notFound）。
            // 删除幂等链自动获益（Execution catch notFound 吞掉=删不存在成功，对齐 AD-38 R-3α）。
            return .notFound
        case .unknown:
            // legacy 例外渲染表（classify=.unknown 但保留既有特殊渲染，AD-54 R-7B 不提级）：
            switch errno {
            case 0:
                // 防御死码（throwIfFailed 已拦 errno==0，map(0) 不可达）
                return .invalidOperation
            case -10:
                // 云端空间不足（design 未列→Unknown；渲染保留，配额满重试半无效但无害）
                return .fileSystemError("云端空间不足 (\(msg))")
            case 2, 31023:
                // 参数错误族（DEF-138 族：重试无用但永续重试，渲染保留+逐码注记）
                return .invalidOperation
            case 31362:
                // 签名错误（§2.3=查重编码；400 permanent 碰巧合理，渲染保留+逐码注记）
                return .serverError(statusCode: 400, message: "下载签名错误 (signature error)")
            case 31355, 31363:
                // uploadid 异常/分片缺失（参数错误族同上，渲染保留）
                return .invalidOperation
            case 31364:
                // 超分片大小限制（R-05 preflight 前置防发生，渲染保留）
                return .notSupported("超出分片大小限制: \(msg)")
            case 31365:
                // 文件总大小超限（+Upload preflight 前置防发生，渲染保留）
                return .notSupported("单文件总大小超限: \(msg)")
            default:
                // 真正的 Unknown→Transient 处置 + [errno:N] 硬令牌留痕 + Logger.error 响亮上报（G-7 闭合 / AC-3c）。
                // last_error/last_error_message 自动携带机器可提取 errno（正则 `\[errno:(-?\d+)\]`）。
                Logger.shared.error(.system, "❌ [BaiduPan] Unknown errno \(errno) mapped from Unknown to Transient: \(msg)")
                return .serverError(statusCode: 500, message: "百度网盘错误 [errno:\(errno)]: \(msg)")
            }
        }
    }

    // MARK: - 限流退避判定（REQ001-A.2.8 / AD-43）

    /// 瞬态错误判定（AD-43 R-1）：仅 429（频控 31034/20012）与 503（111 异步任务 / errno=6 DRM）
    /// 可退避；**不含 500**（default Unknown errno）——Unknown→Transient+留痕归 A.2.9，
    /// 500 由 Sync 层 isPermanentError 的 retryCount>=10 既有兜底防无限退避。
    public static func isTransient(_ error: StorageError) -> Bool {
        guard case .serverError(let statusCode, _) = error else { return false }
        return statusCode == 429 || statusCode == 503
    }

    /// DR1-02 最小退避下限（AD-43 R-2 硬化变体）：errno=6 DRM 限制 → 600s。
    /// 判定唯一依据 = `map()` 单点生成的机器可读硬令牌 `[errno:6]`（errmsg 非空也保留令牌）；
    /// 不做通用 errno 提取，其余错误返回 nil（走 Sync 层默认 min(300,2^n) 序列）。
    public static func retryAfter(_ error: StorageError) -> TimeInterval? {
        guard case .serverError(let statusCode, let message) = error,
              statusCode == 503,
              message.contains("[errno:6]") else { return nil }
        return 600
    }

    /// 判定错误是否为瞬态可重试（AD-38 R-5β：类型化判定，避免 message 前缀匹配脆弱性）。
    /// - 503 = errno 111（异步任务在执行，服务端忙碌）唯一映射来源
    /// - 429 = errno 20012/31034（接口频控）同一瞬态类
    /// 非瞬态错误（notFound / permissionDenied / authenticationFailed / 412 / 410 / 400）返 false，由调用方/Sync 层 RetryWait 接手。
    public static func isTransient(_ error: Error) -> Bool {
        guard let se = error as? StorageError else { return false }
        if case .serverError(let statusCode, _) = se {
            return statusCode == 503 || statusCode == 429
        }
        return false
    }

    // MARK: - 降档错误判定（REQ001-A.2.3.5 / AD-93）

    /// 31364/31365 降档错误判定（AD-93 R-b/R-f）。
    /// 查询函数（非 classify 扩表，同 isTransient 先例）：判定 `.notSupported` 且 message 含 errno 码 31364/31365。
    /// map L343-348 固定渲染 "超出分片大小限制: errno: 31364" / "单文件总大小超限: errno: 31365"
    /// （uploadSlice L287 调 map(errno:errmsg:nil) → msg="errno: \(errno)" 固定格式）。
    public static func isTierDowngradeError(_ error: Error) -> Bool {
        guard let se = error as? StorageError else { return false }
        guard case .notSupported(let message) = se else { return false }
        return message.contains("31364") || message.contains("31365")
    }

    // MARK: - 设备流 OAuth 错误串映射（OAuth 2.0 Device Flow / 百度私有 grant）

    /// 设备流 OAuth 错误串 → 用户可操作中文文案。
    /// 返回空串表示「继续轮询」（`authorization_pending` / `slow_down`），调用方据此 continue 而非报错。
    /// 其余串为终止性错误，文案含具体动作词（重新获取 / 重新授权 / 检查配置）。
    public static func oauthErrorMessage(for error: String, description: String?) -> String {
        switch error {
        case "authorization_pending", "slow_down":
            return ""
        case "expired_token":
            return "设备码已过期，请重新获取授权码"
        case "access_denied", "authorization_declined":
            return "授权被拒绝，请确认后重新发起授权"
        case "invalid_client":
            return "应用凭据（AppKey/AppSecret）错误，请在「高级」中检查配置"
        case "invalid_grant":
            return "授权码无效或已使用，请重新授权"
        default:
            return "授权失败：\(description ?? error)"
        }
    }

    /// 设备流 OAuth 错误串 → 统一 StorageError（供编程化错误分类）。
    public static func mapOAuthError(_ error: String, description: String?) -> StorageError {
        switch error {
        case "expired_token", "invalid_grant":
            return .authenticationFailed
        case "access_denied", "authorization_declined":
            return .permissionDenied
        case "invalid_client":
            return .notConfigured
        default:
            return .authenticationFailed
        }
    }
}

// MARK: - 合成 ETag (SyntheticETag)

/// 百度网盘合成 ETag（REQ001-A.2.10 / design §4.2 / AD-20 O-2 / AD-109 全采纳推荐）。
///
/// 百度网盘不提供 HTTP 强 ETag；用不变标识 `fs_id` + `size` + `server_mtime` 合成，
/// **仅用于乐观并发检测，不可用于内容校验**（D-01 铁律：md5 绝不参与 ETag，AD-92 G-4 双重锁定）。
///
/// 格式（AD-20 O-5 / AD-109 R-6A：按生产实际 dash+引号，非 design 草案冒号文本）：
/// `"bp-<fs_id>-<size>-<server_mtime>"`（首尾引号满足 StorageContentVerification.mutationETag 强 ETag 校验）。
///
/// 三写入点统一经本 struct.stringValue 产出（AD-109 R-1B/R-2A）：
/// 枚举落库（BaiduPanFileItem.synthesizedETag 委托）/ 上传回写（createFile 直接调）/ meta 预探测（同枚举委托）。
///
/// 目录 ETag（`"bp-dir-<fs_id>"`）不入本 struct（AD-109 R-7A）：解析器遇目录格式返回 nil，
/// 目录特例保留在 synthesizedETag() 的 isDirectory 分支。
public struct BaiduPanSyntheticETag: Sendable, Equatable {
    public let fsID: UInt64
    public let size: Int64
    public let serverMtime: Int64

    /// 合成 ETag 字符串值（QUOTED dash 三段，对齐生产现状与 AD-20 O-5）。
    public var stringValue: String {
        "\"bp-\(fsID)-\(size)-\(serverMtime)\""
    }

    /// 从 sync_items.etag 反序列化（AD-109 R-6A：剥引号→split("-")→三段全齐且解析成功否则 nil）。
    /// 目录格式 `"bp-dir-<fs_id>"` 无 size/mtime 段 → 返回 nil（R-7A）。
    public init?(string: String) {
        let tag = string.trimmingCharacters(in: .whitespacesAndNewlines)
        guard tag.count >= 2, tag.first == "\"", tag.last == "\"" else { return nil }
        let inner = String(tag.dropFirst().dropLast())
        guard inner.hasPrefix("bp-") else { return nil }
        let parts = inner.dropFirst(3).split(separator: "-")
        guard parts.count == 3,
              let fs = UInt64(parts[0]),
              let sz = Int64(parts[1]),
              let mt = Int64(parts[2]) else { return nil }
        self.fsID = fs
        self.size = sz
        self.serverMtime = mt
    }

    public init(fsID: UInt64, size: Int64, serverMtime: Int64) {
        self.fsID = fsID
        self.size = size
        self.serverMtime = serverMtime
    }

    /// DEF-187：合成 ETag 乐观比对的引号归一化。
    ///
    /// 背景：AD-109（GAP-1）已统一三写入点产出 QUOTED（`"bp-..."`），但**历史存量** sync_items.etag
    /// 行可能仍是 UNQUOTED（`bp-...`）。`.replace` 路径用字符串全等比对 `current == expectedETag`，
    /// QUOTED vs UNQUOTED 不等 → 误抛 412 一次性冲突分叉（零数据丢失，但产生多余分叉副本）。
    ///
    /// 修法：比对前提双方归一化——剥首尾空白 + 剥一层首尾引号（仅当首尾确为引号时）。
    /// 归一化后 QUOTED 与 UNQUOTED 的同一版本 inner 相等，消除格式差异导致的假性失配。
    /// 目录 ETag（`bp-dir-...`）同口径归一化。
    ///
    /// 边界：仅剥**一层**首尾引号（RFC 9110 entity-tag 不允许内嵌引号，无需递归）；
    /// 空串/nil 原样返回；不解析三段语义（归一化只做格式对齐，版本判定仍靠 inner 全等）。
    static func normalizedForComparison(_ etag: String?) -> String? {
        guard let etag else { return nil }
        var tag = etag.trimmingCharacters(in: .whitespacesAndNewlines)
        if tag.count >= 2, tag.first == "\"", tag.last == "\"" {
            tag = String(tag.dropFirst().dropLast())
        }
        return tag
    }

    /// DEF-187：合成 ETag 乐观比对的语义相等判定。
    /// 先做引号归一化（normalizedForComparison），再全等比对。
    /// 双方均为 nil 视为相等（都未知版本）；一方 nil 一方非 nil 视为不等。
    static func revisionMatches(_ lhs: String?, _ rhs: String?) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil): return true
        case (nil, _), (_, nil): return false
        case (let l?, let r?):
            return normalizedForComparison(l) == normalizedForComparison(r)
        }
    }
}
