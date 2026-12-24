//
//  WebDAVDiagnostics.swift
//  CloudDriveStorage
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  WebDAV 故障诊断的脱敏日志辅助（DEF-188）
//
//  动机：访达报「你的设备未能连接服务器」时，既有日志只能看到 `http=500` 这个结果，
//  看不到是哪个请求、服务端为何 500。审计行里 file/path/remote 全为 "-"，
//  而 WebDAVError.serverError(Int) 只携带状态码、把响应体丢弃在源头。
//
//  隐私红线（与 FileProviderErrorMapper.swift:17/40 同源，不得放宽）：
//    - 不记录明文文件名：远端名在本项目为密文态（.c9r），按路径「形状」而非原文记录。
//    - 不记录请求 URL 全文：仅记 host（排查 DNS/反代必需）与路径段数。
//    - 不记录响应体原文：仅记结构化摘要（长度 + 提取的标签/键名），并按敏感键掩码。
//
//  设计原则：本文件只做「形状/摘要」提取，绝不透传原始值；任何提取失败都退化为
//  保守占位符，绝不因日志失败影响请求本身（fail-safe）。
//

import Foundation
import CloudDriveSupport

enum WebDAVDiagnostics {

    /// 路径形状指纹：段数 + 各段长度，不泄露段内容。
    /// 例：`/a/bc9rfile.c9r` → `segments=2 lens=[1,15]`。
    /// 密文文件名长度可直接用于比对「远端路径是否被截断/拼接错误」，
    /// 而长度本身不构成明文泄露。
    static func pathShape(_ path: String) -> String {
        let segments = path.split(separator: "/", omittingEmptySubsequences: true)
        guard !segments.isEmpty else { return "segments=0" }
        let lens = segments.map { String($0.count) }
        // 上限 6 段：超长路径（深层目录）只记前 6 段 + 余量计数，避免日志膨胀。
        let head = lens.prefix(6).joined(separator: ",")
        let tail = segments.count > 6 ? "+\(segments.count - 6)" : ""
        return "segments=\(segments.count) lens=[\(head)\(tail)]"
    }

    /// URL 的 host + 端口（排查 DNS 解析失败 / 反代指向错误的最小必要信息）。
    /// 绝不返回 path、query 或 userinfo（basic auth 可能内嵌于 URL）。
    static func hostFingerprint(_ url: URL) -> String {
        guard let host = url.host, !host.isEmpty else { return "host=?" }
        if let port = url.port { return "host=\(host):\(port)" }
        return "host=\(host)"
    }

    /// HTTP 方法（区分 PROPFIND/GET/PUT 等——不同方法失败根因不同）。
    static func method(_ request: URLRequest) -> String {
        request.httpMethod ?? "?"
    }

    /// 5xx 响应体的**白名单分类**摘要：只输出固定枚举分类 + 长度，绝不输出
    /// 响应体的任何原文成分（键名、标签名、值、链接均不得入日志）。
    ///
    /// 审查红线（2026-12-21）：早期实现提取任意 JSON 顶层键名 / XML 标签名，
    /// 但键名与标签名本身可能是令牌、账户或个人路径（如 `"sk-***":...`、
    /// `<sk-***>`、`<user@example.com>`），不属于白名单。现收紧为仅固定分类：
    ///   - `empty`  空体（反代直接吐 5xx 无 body 的关键信号）
    ///   - `html`   HTML 错误页（反代/网关错误页，判定先于 XML）
    ///   - `xml`    XML（WebDAV/DAV 错误体）
    ///   - `json`   JSON 对象或数组
    ///   - `text`   其它 UTF-8 文本
    ///   - `binary` 非 UTF-8
    /// 分类判定只看首字符/字节形态，不解析、不回显任何内容成分。
    static func bodySummary(_ data: Data?) -> String {
        guard let data = data, !data.isEmpty else { return "body=empty" }
        let size = data.count
        guard let raw = String(data: data, encoding: .utf8) else {
            return "body=binary len=\(size)"
        }

        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let lowered = trimmed.lowercased()
        // HTML 判定必须先于 XML：反代/网关错误页以 "<!doctype html>" 或 "<html" 开头，
        // 同样以 "<" 起始，若先走 XML 分支会被误判为 DAV 错误体，
        // 掩盖「这是网关错误页而非上游驱动错误」这一关键区分。
        if lowered.hasPrefix("<!doctype") || lowered.hasPrefix("<html") {
            return "body=html len=\(size)"
        }
        if trimmed.hasPrefix("<") {
            return "body=xml len=\(size)"
        }
        if trimmed.hasPrefix("{") || trimmed.hasPrefix("[") {
            return "body=json len=\(size)"
        }
        return "body=text len=\(size)"
    }

    /// 组装一行可直接比对的结构化诊断串（供 Logger 输出）。
    /// 例：`method=GET host=alist.example.invalid segments=3 lens=[4,10,44] status=500 body=xml len=210`
    static func describe(request: URLRequest, response: HTTPURLResponse?, body: Data?) -> String {
        let methodText = method(request)
        let hostText = request.url.map { hostFingerprint($0) } ?? "host=?"
        let pathText = request.url.map { pathShape($0.path) } ?? "segments=0"
        let statusText = response.map { "status=\($0.statusCode)" } ?? "status=?"
        let bodyText = bodySummary(body)
        return "\(methodText) \(hostText) \(pathText) \(statusText) \(bodyText)"
    }
}
