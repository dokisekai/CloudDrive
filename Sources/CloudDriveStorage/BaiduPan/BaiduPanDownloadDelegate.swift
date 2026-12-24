//
//  BaiduPanDownloadDelegate.swift
//  CloudDriveStorage
//
//  Copyright (c) 2026 李彦军
//  https://github.com/dokisekai/CloudDrive
//
//  REQ001-A.2.2「下载 + Range 读取」—— BaiduPan 专属下载 delegate
//
//  背景：百度 CDN dlink 下载通常 302 重定向到实际 CDN 节点。URLSession 无 redirect delegate
//  时按默认行为跟随 302，默认行为不携带原始请求自定义头（UA/Range 被丢弃）——UA 丢失将
//  命中防盗链 31326，Range 丢失将返回整文件而非字节区间。
//
//  本类独立实现全套 URLSessionDownloadDelegate 方法 + `willPerformHTTPRedirection`，
//  不继承/不改共享类 `AsyncDownloadProgressDelegate`（CloudDriveSupport，S3 共用——禁碰区）。
//  302 重定向只保留**最小集头**（AD-36 R-2β：UA=pan.baidu.com 字面量 + Range 闭区间原值），
//  其余头按 URLSession 默认重建，避免向重定向目标域泄漏多余头（防泄漏原则）。
//

import Foundation
import CloudDriveSupport

/// BaiduPan 专属下载 delegate：进度回调 + 302 重定向头保留。
///
/// - 注意：`@unchecked Sendable` 与既有 `AsyncDownloadProgressDelegate` 同型惯例（AD-36 R-5α）。
///   delegate 由 `session.download(for:delegate:)` 临时持有，下载完成即释放，无循环引用。
public final class BaiduPanDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {

    private let onProgress: (Double) -> Void
    private let userAgent: String
    private let rangeHeader: String?

    /// - Parameters:
    ///   - onProgress: 进度回调（0.0 ~ 1.0）。
    ///   - userAgent: 302 重定向后需保留的 User-Agent 头值（AD-36 R-2β：字面量 "pan.baidu.com"）。
    ///   - rangeHeader: 302 重定向后需保留的 Range 头值（闭区间原值 "bytes=lower-upper"）；整文件下载时为 nil。
    public init(onProgress: @escaping (Double) -> Void,
                userAgent: String,
                rangeHeader: String?) {
        self.onProgress = onProgress
        self.userAgent = userAgent
        self.rangeHeader = rangeHeader
    }

    // MARK: - URLSessionDownloadDelegate（进度逻辑复制 AsyncDownloadProgressDelegate 范式）

    public func urlSession(_ session: URLSession,
                           downloadTask: URLSessionDownloadTask,
                           didWriteData bytesWritten: Int64,
                           totalBytesWritten: Int64,
                           totalBytesExpectedToWrite: Int64) {
        if totalBytesExpectedToWrite > 0 {
            let pct = Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)
            onProgress(min(max(pct, 0.0), 1.0))
        }
    }

    public func urlSession(_ session: URLSession,
                           downloadTask: URLSessionDownloadTask,
                           didFinishDownloadingTo location: URL) {
        // 实际落盘由 session.download(for:) 返回的临时 URL 处理，这里空实现满足协议要求
    }

    // MARK: - URLSessionTaskDelegate（302 重定向头保留，AD-36 R-2β 最小集）

    public func urlSession(_ session: URLSession,
                           task: URLSessionTask,
                           willPerformHTTPRedirection response: HTTPURLResponse,
                           newRequest request: URLRequest,
                           completionHandler: @escaping (URLRequest?) -> Void) {
        // newRequest 已含 Location 解析后的 URL，但不携带原始请求自定义头。
        // 只显式设定最小集（UA + 分段 Range/identity），不转发额外认证头。
        var modified = request
        modified.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        if let rangeHeader {
            modified.setValue(rangeHeader, forHTTPHeaderField: "Range")
            modified.setValue("identity", forHTTPHeaderField: "Accept-Encoding")
        } else {
            // 整文件下载场景：重定向后不应携带 Range 头（原始请求也未设）
            modified.setValue(nil, forHTTPHeaderField: "Range")
        }
        completionHandler(modified)
    }
}
