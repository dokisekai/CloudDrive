import Foundation

/// 简洁易读的结构化文件操作日志（仅供排查与审计，严禁记录密钥、口令或 token）。
///
/// 输出格式示例：
/// `[OPS] op=UPLOAD file="report.pdf" path="/工作/report.pdf" crypto=ENCRYPTED result=OK remote="/d/AB/...c9r" detail="-"`
public enum OperationAuditLog {
    public enum Op: String, Sendable {
        case upload = "UPLOAD"
        case download = "DOWNLOAD"
        case move = "MOVE"
        case delete = "DELETE"
        case mkdir = "MKDIR"
        case list = "LIST"
        case resolve = "RESOLVE"
    }

    public enum Result: String, Sendable {
        case ok = "OK"
        case queued = "QUEUED"
        case skip = "SKIP"
        case conflict = "CONFLICT(412)"
        case fail = "FAIL"
    }

    /// 缓存 ISO8601DateFormatter（macOS 10.15+ 线程安全），避免每次写日志重复分配 formatter。
    static let isoFormatter = ISO8601DateFormatter()

    /// 可选结构化事件下沉钩子（由 Layer 1 的 `AuditEventStore` 在启动时注册，保持 Layer 0 无反向依赖）。
    public static var eventSink: ((OperationAuditEntry) -> Void)?

    /// 生成短链路追踪 ID（用于串联访达入口 → 队列 → 加密 → 远端 HTTP → 冲突/完成）。
    public static func newTraceId() -> String {
        String(UUID().uuidString.replacingOccurrences(of: "-", with: "").prefix(12)).lowercased()
    }

    /// 格式化单行日志字符串（纯函数，便于单测断言与 grep 筛选）。
    public static func format(
        op: Op,
        file: String,
        path: String,
        crypto: String,
        result: Result,
        cache: String? = nil,
        remote: String? = nil,
        detail: String? = nil,
        traceId: String? = nil,
        httpStatus: Int? = nil,
        durationMs: Int? = nil
    ) -> String {
        let safeFile = sanitize(file)
        let safePath = sanitize(path)
        let safeCrypto = sanitize(crypto)
        let safeCache = sanitize(cache ?? "-")
        let safeRemote = sanitize(remote ?? "-")
        let safeDetail = sanitize(detail ?? "-")
        var line = "[OPS] op=\(op.rawValue) file=\"\(safeFile)\" path=\"\(safePath)\" crypto=\(safeCrypto) cache=\(safeCache) result=\(result.rawValue) remote=\"\(safeRemote)\" detail=\"\(safeDetail)\""
        if let traceId, !traceId.isEmpty {
            line += " trace=\(sanitize(traceId))"
        }
        if let httpStatus {
            line += " http=\(httpStatus)"
        }
        if let durationMs {
            line += " dur=\(durationMs)ms"
        }
        return line
    }

    /// 写入统一日志系统（`.fileOps` 类别）并可选同步写入结构化 SQLite 审计表。
    public static func record(
        op: Op,
        file: String,
        path: String,
        crypto: String,
        result: Result,
        cache: String? = nil,
        remote: String? = nil,
        detail: String? = nil,
        traceId: String? = nil,
        vaultId: String? = nil,
        httpStatus: Int? = nil,
        durationMs: Int? = nil
    ) {
        let effectiveTrace = traceId?.isEmpty == false ? traceId! : newTraceId()
        let line = format(
            op: op,
            file: file,
            path: path,
            crypto: crypto,
            result: result,
            cache: cache,
            remote: remote,
            detail: detail,
            traceId: effectiveTrace,
            httpStatus: httpStatus,
            durationMs: durationMs
        )
        let level: String
        switch result {
        case .ok, .skip, .queued:
            logInfo(.fileOps, line)
            level = "INFO"
        case .conflict:
            logWarning(.fileOps, line)
            level = "WARNING"
        case .fail:
            logError(.fileOps, line)
            level = "ERROR"
        }

        if let sink = eventSink {
            let safeCache = sanitize(cache ?? "-")
            let safeDetail = sanitize(detail ?? "-")
            let entry = OperationAuditEntry(
                id: effectiveTrace,
                eventId: nil,
                traceId: effectiveTrace,
                vaultId: vaultId,
                timestamp: Self.isoFormatter.string(from: Date()),
                level: level,
                op: op.rawValue,
                file: sanitize(file),
                path: sanitize(path),
                crypto: sanitize(crypto),
                cache: safeCache,
                result: result.rawValue,
                remote: sanitize(remote ?? "-"),
                detail: safeDetail,
                source: inferSource(detail: safeDetail, op: op.rawValue, cache: safeCache),
                sizeBytes: extractSizeBytes(from: safeDetail),
                httpStatus: httpStatus,
                durationMs: durationMs,
                rawLine: line
            )
            sink(entry)
        }
    }

    private static func sanitize(_ value: String) -> String {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "-" }
        return trimmed
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .replacingOccurrences(of: "\"", with: "'")
    }

    /// 将日志文件中的单行 `[OPS]` 文本解析为结构化审计条目，供同步活动界面展示与筛选。
    public static func parse(line: String, fallbackId: Int = 0) -> OperationAuditEntry? {
        guard let opsRange = line.range(of: "[OPS] ") else { return nil }
        let payload = String(line[opsRange.upperBound...])
        let prefix = String(line[..<opsRange.lowerBound])

        let timestamp = extractTimestamp(from: prefix)
        let level = extractLevel(from: prefix)

        let op = extractUnquotedField("op", in: payload) ?? "-"
        let file = extractQuotedField("file", in: payload) ?? "-"
        let path = extractQuotedField("path", in: payload) ?? "-"
        let crypto = extractUnquotedField("crypto", in: payload) ?? "-"
        let cache = extractUnquotedField("cache", in: payload) ?? "-"
        let result = extractUnquotedField("result", in: payload) ?? "-"
        let remote = extractQuotedField("remote", in: payload) ?? "-"
        let detail = extractQuotedField("detail", in: payload) ?? "-"
        let traceId = extractUnquotedField("trace", in: payload) ?? "-"
        let httpStatus = extractUnquotedField("http", in: payload).flatMap(Int.init)
        let durationMs = extractUnquotedField("dur", in: payload).flatMap { raw in
            Int(raw.replacingOccurrences(of: "ms", with: ""))
        }

        let source = inferSource(detail: detail, op: op, cache: cache)
        let sizeBytes = extractSizeBytes(from: detail)

        return OperationAuditEntry(
            id: "\(timestamp)|\(op)|\(file)|\(fallbackId)",
            eventId: nil,
            traceId: traceId,
            timestamp: timestamp,
            level: level,
            op: op,
            file: file,
            path: path,
            crypto: crypto,
            cache: cache,
            result: result,
            remote: remote,
            detail: detail,
            source: source,
            sizeBytes: sizeBytes,
            httpStatus: httpStatus,
            durationMs: durationMs,
            rawLine: line
        )
    }

    private static func extractTimestamp(from prefix: String) -> String {
        // 日志格式示例: [2026-12-12T09:35:23Z] [ℹ️ INFO]
        guard let start = prefix.firstIndex(of: "["),
              let end = prefix[prefix.index(after: start)...].firstIndex(of: "]") else {
            return "-"
        }
        let raw = String(prefix[prefix.index(after: start)..<end])
        if raw.contains("T"), raw.contains(":") {
            return raw
        }
        // 处理带 [SYSTEM] 前缀的情况：找下一个 [...]
        let rest = prefix[prefix.index(after: end)...]
        if let s2 = rest.firstIndex(of: "["),
           let e2 = rest[rest.index(after: s2)...].firstIndex(of: "]") {
            let r2 = String(rest[rest.index(after: s2)..<e2])
            if r2.contains("T"), r2.contains(":") {
                return r2
            }
        }
        return raw
    }

    private static func extractLevel(from prefix: String) -> String {
        if prefix.contains("ERROR") { return "ERROR" }
        if prefix.contains("WARN") { return "WARNING" }
        return "INFO"
    }

    private static func extractUnquotedField(_ key: String, in payload: String) -> String? {
        let token = "\(key)="
        guard let range = payload.range(of: token) else { return nil }
        let after = payload[range.upperBound...]
        let value = after.prefix(while: { $0 != " " && $0 != "\t" })
        return value.isEmpty ? nil : String(value)
    }

    private static func extractQuotedField(_ key: String, in payload: String) -> String? {
        let token = "\(key)=\""
        guard let range = payload.range(of: token) else { return nil }
        let after = payload[range.upperBound...]
        guard let endQuote = after.firstIndex(of: "\"") else { return String(after) }
        return String(after[..<endQuote])
    }

    private static func inferSource(detail: String, op: String, cache: String) -> String {
        if detail.contains("source=appex") { return "访达" }
        if detail.contains("source=remote") { return "云端" }
        if detail.contains("source=cache") { return "缓存" }
        if detail.contains("source=app") || detail.contains("mode=preview") || detail.contains("revealInFinder") || detail.contains("unmountDomain") || detail.contains("orphanDomain") {
            return "应用"
        }
        if op == "LIST", cache == "MISS" { return "云端" }
        return "系统"
    }

    private static func extractSizeBytes(from detail: String) -> Int64? {
        guard let range = detail.range(of: "size=") else { return nil }
        let after = detail[range.upperBound...]
        let digits = after.prefix(while: { $0.isNumber })
        return Int64(digits)
    }
}

/// 解析后的单条 `[OPS]` 操作历史记录（只含脱敏展示字段，不含密钥或凭据）。
public enum AuditHistoryScope: Sendable { case all, important, uploads, downloads, errors, diagnostics }

public struct OperationAuditEntry: Identifiable, Sendable, Equatable {
    public let id: String
    public let eventId: Int64?
    public let traceId: String
    public let vaultId: String?
    public let timestamp: String
    public let level: String
    public let op: String
    public let file: String
    public let path: String
    public let crypto: String
    public let cache: String
    public let result: String
    public let remote: String
    public let detail: String
    public let source: String
    public let sizeBytes: Int64?
    public let httpStatus: Int?
    public let durationMs: Int?
    public let rawLine: String

    public init(
        id: String,
        eventId: Int64? = nil,
        traceId: String = "-",
        vaultId: String? = nil,
        timestamp: String,
        level: String,
        op: String,
        file: String,
        path: String,
        crypto: String,
        cache: String,
        result: String,
        remote: String,
        detail: String,
        source: String,
        sizeBytes: Int64?,
        httpStatus: Int? = nil,
        durationMs: Int? = nil,
        rawLine: String
    ) {
        self.id = id
        self.eventId = eventId
        self.traceId = traceId
        self.vaultId = vaultId
        self.timestamp = timestamp
        self.level = level
        self.op = op
        self.file = file
        self.path = path
        self.crypto = crypto
        self.cache = cache
        self.result = result
        self.remote = remote
        self.detail = detail
        self.source = source
        self.sizeBytes = sizeBytes
        self.httpStatus = httpStatus
        self.durationMs = durationMs
        self.rawLine = rawLine
    }

    /// 缓存本地时区的 DateFormatter（线程安全，供展示层复用）
    private static let localTimeFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "HH:mm:ss"
        formatter.timeZone = TimeZone.current
        return formatter
    }()

    private static let localFullFormatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss"
        formatter.timeZone = TimeZone.current
        return formatter
    }()

    /// Expose the parsed timestamp for localized presentation; raw audit data and
    /// the existing chronological diagnostic accessors remain unchanged.
    public var parsedTimestamp: Date? { OperationAuditLog.isoFormatter.date(from: timestamp) }

    public var shortTime: String {
        // 2026-12-12T09:35:23Z -> 17:35:23（转换到本地时区）
        if let date = OperationAuditLog.isoFormatter.date(from: timestamp) {
            return Self.localTimeFormatter.string(from: date)
        }
        return timestamp
    }

    public var opDisplayTitle: String {
        switch op {
        case "UPLOAD":   return "上传/修改"
        case "DOWNLOAD": return "下载/读取"
        case "MOVE":     return "移动/重命名"
        case "DELETE":   return "删除"
        case "MKDIR":    return "新建目录"
        case "LIST":     return "列表/拉取"
        case "RESOLVE":  return "解析/状态"
        default:         return op
        }
    }

    public var opSymbolName: String {
        switch op {
        case "UPLOAD":   return "arrow.up.circle.fill"
        case "DOWNLOAD": return "arrow.down.circle.fill"
        case "MOVE":     return "arrow.left.arrow.right.circle.fill"
        case "DELETE":   return "trash.circle.fill"
        case "MKDIR":    return "folder.badge.plus"
        case "LIST":     return "list.bullet.rectangle"
        case "RESOLVE":  return "magnifyingglass.circle"
        default:         return "doc.text"
        }
    }

    public var formattedSize: String? {
        guard let sizeBytes else { return nil }
        return ByteCountFormatter.string(fromByteCount: sizeBytes, countStyle: .file)
    }

    public func detailField(_ key: String) -> String? {
        let prefix = key + "="
        return detail.split(separator: " ").first(where: { $0.hasPrefix(prefix) }).map { String($0.dropFirst(prefix.count)) }
    }
    public var isPreviewRead: Bool { op == "DOWNLOAD" && detailField("mode") == "preview" }
    public var isRangeRead: Bool { op == "DOWNLOAD" && detailField("mode") == "partial" }
    public var isNetworkRead: Bool {
        op == "DOWNLOAD" && result == "OK" && !isPreviewRead && (cache == "MISS" || detailField("mode") == "export")
    }
    public var isCompletedNetworkTransfer: Bool {
        result == "OK" && (op == "UPLOAD" || (isNetworkRead && !isRangeRead))
    }
    public var isHistoryAttention: Bool { isFailure || isConflict }
    public func matches(_ scope: AuditHistoryScope) -> Bool {
        switch scope {
        case .all: return true
        case .important: return isHistoryAttention || (op == "UPLOAD" && ["OK", "QUEUED"].contains(result)) || isNetworkRead
        case .uploads: return op == "UPLOAD" && (isHistoryAttention || ["OK", "QUEUED"].contains(result))
        case .downloads: return op == "DOWNLOAD" && (isHistoryAttention || isNetworkRead)
        case .errors: return isHistoryAttention
        case .diagnostics: return !matches(.important)
        }
    }

    public var isFailure: Bool { result.hasPrefix("FAIL") }
    public var isConflict: Bool { result.hasPrefix("CONFLICT") }
    public var isSkipped: Bool { result == "SKIP" }

    /// 格式化完整时间戳为本地时区的可读格式
    public var formattedTimestamp: String {
        if let date = OperationAuditLog.isoFormatter.date(from: timestamp) {
            return Self.localFullFormatter.string(from: date)
        }
        return timestamp
    }
}

// The Finder extension and the App are separate processes. This is a short-lived
// user-facing snapshot, not a queue or a recovery signal. Never share raw error
// text, paths, account data, item identifiers, or URLs through this channel.
public struct FinderDownloadIncident: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case rateLimited, timedOut, authentication, permission, vaultLocked, network, revision, unknown
    }

    public let kind: Kind
    public let occurredAt: Date

    private static let lock = NSLock()
    private static let sharedURL = CloudDrivePaths.sharedDirectory.appendingPathComponent("finder-download-incident.json")
    private static let maxAge: TimeInterval = 600

    public static func record(_ kind: Kind, at now: Date = Date(), fileURL: URL? = nil) {
        let url = fileURL ?? sharedURL
        lock.lock()
        defer { lock.unlock() }
        if let previous = latest(at: now, fileURL: url), previous.kind == kind,
           now.timeIntervalSince(previous.occurredAt) < 5 {
            return // System readers can fail concurrently during a single outage.
        }
        let incident = FinderDownloadIncident(kind: kind, occurredAt: now)
        guard let data = try? JSONEncoder().encode(incident) else { return }
        try? data.write(to: url, options: .atomic)
    }

    public static func latest(at now: Date = Date(), fileURL: URL? = nil) -> FinderDownloadIncident? {
        let url = fileURL ?? sharedURL
        guard let data = try? Data(contentsOf: url),
              let incident = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        let age = now.timeIntervalSince(incident.occurredAt)
        return age >= 0 && age < maxAge ? incident : nil
    }

    public func userHint(cooldownActive: Bool, language: AppLanguage = .system) -> String {
        let key: String
        switch kind {
        case .rateLimited: key = cooldownActive ? "download_rate_wait" : "download_rate_retry"
        case .timedOut: key = "download_timed_out"
        case .authentication: key = "download_authentication"
        case .permission: key = "download_permission"
        case .vaultLocked: key = "download_vault_locked"
        case .network: key = "download_network"
        case .revision: key = "download_revision"
        case .unknown: key = "download_unknown"
        }
        return LocalizationCatalog.shared.text(key, language: language)
    }
}
